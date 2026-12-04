#!/usr/bin/env python3
"""Controlled launcher boundary tests; not actual systemd acceptance."""
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('launcher', Path(__file__).with_name('runtime-launcher.py'))
launcher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(launcher)


class LauncherTest(unittest.TestCase):
    def setUp(self):
        self.addCleanup(os.umask, os.umask(0o077))
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)
        self.unitdir = self.work / 'units'
        self.unitdir.mkdir()
        self.plan = {'package': str(self.work / 'candidate')}
        (self.work / 'candidate.json').write_text(json.dumps({'backup': {'unit_dir': str(self.unitdir)}}))
        (self.work / 'runtime-config.json').write_text(json.dumps(self.plan))
        self.unit = self.unitdir / launcher.runtime.UNIT

    def systemctl(self, *args):
        self.assertTrue((self.work / 'serve-identity.json').exists())
        return 'FragmentPath=' + str(self.unit) + '\nDropInPaths=\n' if args[0] == 'show' else ''

    def seal(self, work):
        self.assertFalse(self.unit.exists())
        (work / 'serve-identity.json').write_text('{}')
        return self.plan

    def test_cutoff_precedes_unit_creation_and_reload_and_unit_is_bounded(self):
        with patch.object(launcher.runtime, 'seal', self.seal), patch.object(launcher, 'systemctl', self.systemctl):
            launcher.install(self.work)
        text = self.unit.read_text()
        for value in ('Type=exec', 'RuntimeMaxSec=900', 'Restart=no', 'KillMode=control-group',
                      'TimeoutStopSec=30', 'runtime-launcher.py" run '):
            self.assertIn(value, text)
        self.assertNotIn('[Install]', text)
        self.assertNotIn('migrator', text)
        self.assertEqual(self.unit.stat().st_mode & 0o777, 0o600)

    def test_failed_cutoff_writes_no_unit_and_calls_no_service(self):
        with patch.object(launcher.runtime, 'seal', side_effect=OSError('sync failed')), \
             patch.object(launcher, 'systemctl') as control, self.assertRaises(OSError):
            launcher.install(self.work)
        control.assert_not_called()
        self.assertFalse(self.unit.exists())

    def test_changed_unit_or_dropin_is_never_overwritten(self):
        self.unit.write_text('other unit')
        with patch.object(launcher.runtime, 'seal', return_value=self.plan), \
             patch.object(launcher, 'systemctl') as control:
            with self.assertRaisesRegex(launcher.runtime.handoff.Refusal, 'unit_changed'):
                launcher.install(self.work)
            self.assertEqual(self.unit.read_text(), 'other unit')
            self.unit.unlink()
            self.unit.with_name(self.unit.name + '.d').mkdir()
            with self.assertRaisesRegex(launcher.runtime.handoff.Refusal, 'dropins'):
                launcher.install(self.work)
            control.assert_not_called()

    def test_run_uses_real_invocation_and_execs_foreground_without_migrator_environment(self):
        invocation = 'a' * 32
        ready = str(self.work / 'attempts' / invocation / 'ready.json')
        class Executed(Exception): pass
        def execute(file, args, env):
            self.assertEqual(file, '/bin/bash')
            self.assertIn('exec "$2" start', args[4])
            self.assertEqual(args[-3:], [self.plan['package'] + '/bin/attention_server', ready, invocation])
            self.assertEqual(env['INVOCATION_ID'], invocation)
            self.assertFalse(any(k.startswith(('HARKLIGHT_MIGRATOR_', 'PG')) for k in env))
            raise Executed()
        with patch.dict(os.environ, {'INVOCATION_ID': invocation, 'HARKLIGHT_MIGRATOR_URL': 'synthetic', 'PGPASSWORD': 'synthetic'}), \
             patch.object(launcher.runtime, 'begin_invocation', return_value=ready) as begin, \
             patch.object(launcher.os, 'execve', execute), self.assertRaises(Executed):
            launcher.run(self.work)
        begin.assert_called_once_with(self.work)
        with patch.dict(os.environ, {'INVOCATION_ID': ''}), self.assertRaises(launcher.runtime.handoff.Refusal):
            launcher.run(self.work)

    def test_ready_failure_stops_but_retains_cutoff(self):
        cutoff = self.work / 'serve-identity.json'
        cutoff.write_text('{}')
        calls = []
        def control(*args):
            calls.append(args)
            return 'ActiveState=inactive\nMainPID=0\n' if args[0] == 'show' else ''
        with patch.object(launcher, 'install', return_value=self.plan), \
             patch.object(launcher, 'systemctl', control), \
             patch.object(launcher.runtime, 'service_state', side_effect=launcher.runtime.handoff.Refusal('not ready')), \
             self.assertRaisesRegex(launcher.runtime.handoff.Refusal, 'not ready'):
            launcher.start(self.work)
        self.assertIn(('start', launcher.runtime.UNIT), calls)
        self.assertIn(('stop', launcher.runtime.UNIT), calls)
        self.assertTrue(cutoff.exists())

    def test_existing_active_unit_is_checked_without_restart(self):
        invocation = 'b' * 32
        directory = self.work / 'attempts' / invocation
        directory.mkdir(parents=True)
        (directory / 'ready.json').write_text('{}')
        with patch.object(launcher, 'install', return_value=self.plan), \
             patch.object(launcher, 'systemctl', return_value='ActiveState=active\nMainPID=42\n') as control, \
             patch.object(launcher.runtime, 'service_state', return_value={'InvocationID': invocation}), \
             patch.object(launcher.runtime, 'accept_ready', return_value={'result': 'ready'}) as accept:
            self.assertEqual(launcher.start(self.work), {'result': 'ready'})
        self.assertEqual(control.call_count, 1)
        accept.assert_called_once_with(self.work)


if __name__ == '__main__':
    unittest.main()
