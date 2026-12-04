#!/usr/bin/env python3
"""Controlled command-response tests, not installer or PostgreSQL proof."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('driver', Path(__file__).with_name('serve-driver.py'))
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)
handoff = driver.handoff


class DriverTest(unittest.TestCase):
    def setUp(self):
        self.addCleanup(os.umask, os.umask(0o077))
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)
        self.identity = dict(contract_version=1, import_id='fixture', source_sha256='a' * 64,
                             schema_sha256='b' * 64, validation_sha256='c' * 64)
        self.write('receipt.json', {k: v for k, v in self.identity.items() if k != 'validation_sha256'})
        self.write('validate.json', dict(self.identity, command='validate', phase='validated',
                                        material={'manifest_sha256': 'd' * 64}))
        self.write('installed-material.json', dict(self.identity, material_manifest_sha256='d' * 64, files=[]))
        self.write('preparation-accounts.json', ['person'])
        self.validated = dict(self.identity, command='serve-status', phase='validated')
        self.prospective = dict(self.identity, command='prepare-serve', phase='validated', schema_version=7,
            serve_validation_sha256='e' * 64, installed_material_sha256='f' * 64,
            server_identity_sha256='0' * 64, applicable_accounts=1, runtime_role='harklight', serve_mode='isolated')
        self.active = dict(self.prospective, command='serve-status', phase='active')
        self.events = []
        self.phase = 'validated'

    def write(self, name, document):
        (self.work / name).write_text(json.dumps(document))

    def material(self, work):
        self.events.append('verify-material')

    def call(self, role, command, args):
        self.events.append((role, command))
        self.assertIn(str(self.work / 'receipt.json'), args)
        if command == 'serve-status':
            self.assertEqual(role, 'runtime')
            return self.active if self.phase == 'active' else self.validated
        self.assertEqual(role, 'migrator')
        self.assertIn(str(self.work / 'bundle'), args)
        self.assertIn(str(self.work / 'installed-material.json'), args)
        if command == 'prepare-serve':
            return self.prospective
        self.assertEqual(command, 'activate')
        self.assertEqual(args[-2:], ['--prepared-sha256', 'e' * 64])
        self.assertEqual(handoff.read(self.work / 'prepare-serve.json'), self.prospective)
        self.phase = 'active'
        return dict(self.active, command='activate')

    def run_driver(self, call=None):
        return driver.run(self.work, call or self.call, self.material)

    def test_fresh_publication_order_and_runtime_readback(self):
        self.assertEqual(self.run_driver()['action'], 'verify_active')
        self.assertEqual(self.events, [('runtime', 'serve-status'), 'verify-material',
            ('migrator', 'prepare-serve'), ('runtime', 'serve-status'),
            ('migrator', 'activate'), ('runtime', 'serve-status')])

    def test_commit_before_lost_reply_recovers_without_any_migrator_command(self):
        def lose_reply(role, command, args):
            value = self.call(role, command, args)
            if command == 'activate':
                raise driver.CommandFailure()
            return value
        with self.assertRaises(driver.CommandFailure):
            self.run_driver(lose_reply)
        self.assertFalse((self.work / 'activation.json').exists())
        expected = (self.work / 'prepare-serve.json').read_bytes()
        self.events.clear()
        self.assertEqual(self.run_driver()['action'], 'verify_active')
        self.assertEqual(self.events, [('runtime', 'serve-status'), 'verify-material'])
        self.assertEqual((self.work / 'prepare-serve.json').read_bytes(), expected)

    def test_validated_resume_retries_pinned_digest_without_preparing_again(self):
        handoff.record_prepared(self.work, self.prospective)
        self.run_driver()
        self.assertEqual(self.events, [('runtime', 'serve-status'), 'verify-material',
                                      ('migrator', 'activate'), ('runtime', 'serve-status')])

    def test_active_without_expectation_and_mismatched_active_are_refused(self):
        self.phase = 'active'
        with self.assertRaises(handoff.Refusal):
            self.run_driver()
        self.assertEqual(self.events, [('runtime', 'serve-status')])
        self.events.clear()
        handoff.record_prepared(self.work, self.prospective)
        self.active['serve_validation_sha256'] = '1' * 64
        with self.assertRaisesRegex(handoff.Refusal, 'publication_mismatch'):
            self.run_driver()
        self.assertEqual(self.events, [('runtime', 'serve-status')])
        self.assertFalse((self.work / 'activation.json').exists())

    def test_no_activation_when_prospective_directory_sync_fails(self):
        with patch.object(handoff, 'sync_directory', side_effect=OSError('synthetic fsync failure')):
            with self.assertRaises(OSError):
                self.run_driver()
        self.assertNotIn(('migrator', 'activate'), self.events)
        self.events.clear()
        self.run_driver()
        self.assertNotIn(('migrator', 'prepare-serve'), self.events)

    def test_failed_status_cannot_repeat_material_or_preparation(self):
        def fail_status(role, command, args):
            self.assertEqual((role, command), ('runtime', 'serve-status'))
            raise driver.CommandFailure(True)
        with self.assertRaises(driver.CommandFailure):
            self.run_driver(fail_status)
        self.assertEqual(self.events, [])

    def test_missing_material_after_status_never_restores_or_activates(self):
        def missing(work):
            raise handoff.Refusal('handoff_installed_material_mismatch')
        with self.assertRaises(handoff.Refusal):
            driver.run(self.work, self.call, missing)
        self.assertEqual(self.events, [('runtime', 'serve-status')])

    def test_each_process_gets_only_its_role_and_bounded_timeout(self):
        env = dict(HARKLIGHT_MIGRATOR_URL='migrator', HARKLIGHT_MIGRATOR_PASSWORD_FILE='/private/mg',
                   ATTENTION_SERVER_POSTGRES_URL='runtime', ATTENTION_SERVER_POSTGRES_PASSWORD_FILE='/private/rt',
                   HARKLIGHT_MIGRATOR_CA_FILE='/private/ca', PGUSER='unrelated', ATTENTION_SERVER_ENABLE='1')
        with patch.dict(os.environ, env):
            for role, allowed, forbidden in [('runtime', 'ATTENTION_SERVER_POSTGRES_', 'HARKLIGHT_MIGRATOR_'),
                                             ('migrator', 'HARKLIGHT_MIGRATOR_', 'ATTENTION_SERVER_POSTGRES_')]:
                with patch.object(driver.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, b'{}')) as run:
                    driver.invoke(self.work, Path('/synthetic/bin/harklight-migration'), role, 'serve-status', [])
                argv = run.call_args.args[0]
                self.assertEqual(argv[:4], ['timeout', '--signal=TERM', '--kill-after=10s', '300s'])
                actual = run.call_args.kwargs['env']
                self.assertIn(allowed + 'URL', actual)
                self.assertFalse(any(k.startswith(forbidden) or k.startswith('PG') for k in actual))
                self.assertEqual(actual['ATTENTION_SERVER_ENABLE'], '0')
        self.assertEqual((self.work / 'serve-status.err').stat().st_mode & 0o777, 0o600)


if __name__ == '__main__':
    unittest.main()
