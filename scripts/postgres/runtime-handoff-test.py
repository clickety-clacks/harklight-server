#!/usr/bin/env python3
"""Filesystem/receipt tests with controlled runtime and systemd observations."""
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('runtime', Path(__file__).with_name('runtime-handoff.py'))
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


class RuntimeHandoffTest(unittest.TestCase):
    def setUp(self):
        self.addCleanup(os.umask, os.umask(0o077))
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)
        self.package = self.work / 'candidate'
        (self.package / 'erts/bin').mkdir(parents=True)
        self.beam = self.package / 'erts/bin/beam.smp'
        self.beam.write_bytes(b'synthetic executable')
        self.overlay = b'export ATTENTION_SERVER_POSTGRES_SERVE_MODE=isolated\n'
        self.cutoff = dict(contract_version=1, possibly_served=True,
            publication={'import_id': 'synthetic', 'serve_validation_sha256': 'a' * 64},
            candidate={'source_commit': 'b' * 40, 'version': '0.0.0', 'archive_sha256': 'c' * 64})
        self.plan = dict(contract_version=1, unit=runtime.UNIT, package=str(self.package),
            package_inventory_sha256='d' * 64, original_config='/synthetic/server.env',
            original_config_sha256='e' * 64, runtime_config='/synthetic/postgres.env',
            runtime_config_sha256='f' * 64, overlay_sha256=hashlib.sha256(self.overlay).hexdigest(), cutoff=self.cutoff)
        self.invocation = '1' * 32
        self.state = {'ActiveState': 'active', 'MainPID': '123', 'InvocationID': self.invocation}

    def inspect(self, work):
        self.assertEqual(work, self.work)
        return copy.deepcopy(self.plan), self.overlay

    def seal(self):
        return runtime.seal(self.work, self.inspect)

    def begin(self, invocation=None):
        with patch.dict(os.environ, {'INVOCATION_ID': invocation or self.invocation}):
            return Path(runtime.begin_invocation(self.work, self.inspect))

    def receipt(self, path):
        value = dict(contract_version=1, backend='postgres', pid=123, invocation_id=self.invocation,
                     publication=self.cutoff['publication'], candidate=self.cutoff['candidate'])
        path.write_text(json.dumps(value))
        return value

    def accept(self, observe=None, executable=None):
        return runtime.accept_ready(self.work, self.inspect, observe or (lambda: dict(self.state)),
                                    executable or (lambda pid: str(self.beam)))

    def test_cutoff_is_synced_after_complete_overlay_and_plan(self):
        synced = []
        original = os.fsync
        def trace(fd):
            synced.append(os.readlink('/proc/self/fd/' + str(fd)))
            return original(fd)
        with patch.object(runtime.os, 'fsync', trace):
            self.seal()
        paths = [str(self.work / name) for name in ('runtime-config.json', 'runtime.env', 'serve-identity.json')]
        self.assertLess(synced.index(paths[0]), synced.index(paths[2]))
        self.assertLess(synced.index(paths[1]), synced.index(paths[2]))
        self.assertIn(str(self.work), synced[synced.index(paths[2]):])
        self.assertEqual(json.loads((self.work / 'serve-identity.json').read_text()), self.cutoff)
        for path in paths:
            self.assertEqual(Path(path).stat().st_mode & 0o777, 0o600)

    def test_interrupted_cutoff_sync_resumes_identical_bytes_without_resetting_overlay(self):
        original = runtime.handoff.sync_existing
        def fail_cutoff(path):
            if path.name == 'serve-identity.json':
                raise OSError('synthetic fsync interruption')
            return original(path)
        with patch.object(runtime.handoff, 'sync_existing', fail_cutoff), self.assertRaises(OSError):
            self.seal()
        before = {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in self.work.glob('*') if p.is_file()}
        self.seal()
        self.assertEqual(before, {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in self.work.glob('*') if p.is_file()})

    def test_missing_or_changed_overlay_after_cutoff_is_never_recreated(self):
        self.seal()
        path = self.work / 'runtime.env'
        path.unlink()
        with self.assertRaises(OSError):
            self.seal()
        self.assertFalse(path.exists())
        path.write_bytes(b'changed')
        with self.assertRaisesRegex(runtime.handoff.Refusal, 'overlay_changed'):
            self.seal()
        self.assertEqual(path.read_bytes(), b'changed')

    def test_every_configuration_binding_change_refuses_after_cutoff(self):
        self.seal()
        for key in ('package_inventory_sha256', 'original_config_sha256', 'runtime_config_sha256'):
            original = self.plan[key]
            self.plan[key] = '0' * 64
            with self.subTest(key=key), self.assertRaisesRegex(runtime.handoff.Refusal, 'config_changed'):
                self.seal()
            self.plan[key] = original
        self.plan['cutoff']['publication']['serve_validation_sha256'] = '0' * 64
        with self.assertRaises(runtime.handoff.Refusal):
            self.seal()

    def test_systemd_invocation_is_mandatory_and_each_restart_gets_a_new_path(self):
        self.seal()
        with patch.dict(os.environ, {'INVOCATION_ID': ''}), self.assertRaises(runtime.handoff.Refusal):
            runtime.begin_invocation(self.work, self.inspect)
        first = self.begin()
        self.receipt(first)
        second = self.begin('2' * 32)
        self.assertNotEqual(first, second)
        self.assertTrue(first.exists())
        self.assertFalse(second.exists())
        self.begin()  # same invocation pre-start must invalidate its own stale receipt
        self.assertFalse(first.exists())

    def test_ready_requires_current_pid_invocation_and_exact_publication_and_candidate(self):
        self.seal()
        path = self.begin()
        value = self.receipt(path)
        self.assertEqual(self.accept()['result'], 'ready')
        for key, changed in [('pid', 124), ('invocation_id', '2' * 32), ('backend', 'format32'),
                             ('publication', {}), ('candidate', {})]:
            path.write_text(json.dumps(dict(value, **{key: changed})))
            with self.subTest(key=key), self.assertRaisesRegex(runtime.handoff.Refusal, 'receipt_mismatch'):
                self.accept()
        path.write_text(json.dumps(value))
        self.state['InvocationID'] = '2' * 32
        with self.assertRaises(OSError):
            self.accept()

    def test_wrong_running_package_and_restart_during_observation_refuse(self):
        self.seal()
        self.receipt(self.begin())
        other = self.work / 'beam.smp'
        other.write_bytes(b'other package')
        with self.assertRaisesRegex(runtime.handoff.Refusal, 'package_mismatch'):
            self.accept(executable=lambda pid: str(other))
        states = iter([self.state, dict(self.state, InvocationID='2' * 32)])
        with self.assertRaisesRegex(runtime.handoff.Refusal, 'invocation_changed'):
            self.accept(observe=lambda: next(states))

    def test_changed_cutoff_and_private_metadata_refuse(self):
        self.seal()
        path = self.work / 'serve-identity.json'
        path.write_text(json.dumps(dict(self.cutoff, possibly_served=False)))
        with self.assertRaisesRegex(runtime.handoff.Refusal, 'cutoff_changed'):
            self.begin()
        path.write_text(json.dumps(self.cutoff))
        path.chmod(0o644)
        with self.assertRaisesRegex(runtime.handoff.Refusal, 'metadata'):
            self.begin()


if __name__ == '__main__':
    unittest.main()
