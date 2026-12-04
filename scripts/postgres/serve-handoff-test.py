#!/usr/bin/env python3
"""Journal fault/recovery tests; synthetic responses are not database proof."""
import copy
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('handoff', Path(__file__).with_name('serve-handoff.py'))
handoff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)


class HandoffTest(unittest.TestCase):
    def setUp(self):
        old = os.umask(0o077)
        self.addCleanup(os.umask, old)
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)
        self.identity = dict(contract_version=1, import_id='synthetic-import', source_sha256='a' * 64,
                             schema_sha256='b' * 64, validation_sha256='c' * 64)
        self.write('receipt.json', {k: v for k, v in self.identity.items() if k != 'validation_sha256'})
        self.write('validate.json', dict(self.identity, command='validate', phase='validated',
            material={'manifest_sha256': 'd' * 64}))
        self.write('installed-material.json', dict(self.identity, material_manifest_sha256='d' * 64, files=[]))
        self.write('preparation-accounts.json', ['person'])
        self.prospective = dict(self.identity, command='prepare-serve', phase='validated', schema_version=7,
            serve_validation_sha256='e' * 64, installed_material_sha256='f' * 64,
            server_identity_sha256='0' * 64, applicable_accounts=1, runtime_role='harklight', serve_mode='isolated')
        self.active = dict(self.prospective, command='serve-status', phase='active')
        self.validated = dict(self.identity, command='serve-status', phase='validated')

    def write(self, name, value):
        (self.work / name).write_text(json.dumps(value))

    def prepare(self):
        return handoff.record_prepared(self.work, self.prospective)

    def test_prepare_syncs_complete_expected_tuple_before_returning_digest(self):
        synced = []
        fsync = os.fsync

        def trace(fd):
            synced.append(os.readlink('/proc/self/fd/' + str(fd)))
            return fsync(fd)

        with patch.object(handoff.os, 'fsync', trace):
            self.assertEqual(self.prepare(), {'action': 'prepared', 'prepared_sha256': 'e' * 64})
        self.assertEqual(handoff.read(self.work / 'prepare-serve.json'), self.prospective)
        self.assertIn(str(self.work / 'prepare-serve.json'), synced)
        path = self.work
        while True:
            self.assertIn(str(path), synced)
            if path == path.parent:
                break
            path = path.parent
        self.assertEqual((self.work / 'prepare-serve.json').stat().st_mode & 0o777, 0o600)

    def test_lost_activation_reply_accepts_only_exact_previously_pinned_active_tuple(self):
        self.prepare()
        before = (self.work / 'prepare-serve.json').read_bytes()
        result = handoff.observe_status(self.work, self.active)
        self.assertEqual(result['action'], 'verify_active')
        self.assertEqual(result['publication'], {k: self.prospective[k] for k in handoff.PUBLICATION})
        self.assertEqual((self.work / 'prepare-serve.json').read_bytes(), before)
        stored = (self.work / 'activation.json').read_bytes()
        handoff.record_active(self.work, dict(self.active, command='activate'))
        self.assertEqual((self.work / 'activation.json').read_bytes(), stored)

    def test_every_publication_field_is_compared_after_lost_reply(self):
        self.prepare()
        for field in handoff.PUBLICATION:
            response = copy.deepcopy(self.active)
            value = response[field]
            response[field] = value + 1 if type(value) is int else ('1' * 64 if field.endswith('sha256') else value + '-other')
            with self.subTest(field=field), self.assertRaises(handoff.Refusal):
                handoff.observe_status(self.work, response)
            self.assertFalse((self.work / 'activation.json').exists())

    def test_missing_expected_evidence_never_adopts_active_as_its_own_expectation(self):
        with self.assertRaisesRegex(handoff.Refusal, 'expected_publication_missing'):
            handoff.observe_status(self.work, self.active)
        self.assertFalse((self.work / 'prepare-serve.json').exists())
        self.assertFalse((self.work / 'activation.json').exists())

    def test_validated_retry_returns_same_digest_and_cannot_follow_active_or_cutoff(self):
        self.prepare()
        self.assertEqual(handoff.observe_status(self.work, self.validated),
                         {'action': 'retry_activate', 'prepared_sha256': 'e' * 64})
        self.write('serve-identity.json', {'possibly_served': True})
        with self.assertRaisesRegex(handoff.Refusal, 'active_publication_missing'):
            handoff.observe_status(self.work, self.validated)
        (self.work / 'serve-identity.json').unlink()
        handoff.observe_status(self.work, self.active)
        with self.assertRaisesRegex(handoff.Refusal, 'active_publication_missing'):
            handoff.observe_status(self.work, self.validated)
        with self.assertRaisesRegex(handoff.Refusal, 'already_active_or_possibly_served'):
            self.prepare()

    def test_new_prepared_tuple_cannot_replace_saved_expectation(self):
        self.prepare()
        before = (self.work / 'prepare-serve.json').read_bytes()
        changed = dict(self.prospective, serve_validation_sha256='1' * 64)
        with self.assertRaisesRegex(handoff.Refusal, 'expected_publication_changed'):
            handoff.record_prepared(self.work, changed)
        self.assertEqual((self.work / 'prepare-serve.json').read_bytes(), before)

    def test_interrupted_directory_sync_returns_no_digest_and_retry_syncs_existing_file(self):
        sync_directory = handoff.sync_directory
        with patch.object(handoff, 'sync_directory', side_effect=OSError('synthetic fsync failure')):
            with self.assertRaises(OSError):
                self.prepare()
        self.assertTrue((self.work / 'prepare-serve.json').exists())
        seen = []

        def record(path):
            seen.append(path)
            return sync_directory(path)

        with patch.object(handoff, 'sync_directory', record):
            self.assertEqual(self.prepare()['prepared_sha256'], 'e' * 64)
        self.assertIn(self.work, seen)

    def test_changed_saved_active_document_is_not_overwritten(self):
        self.prepare()
        handoff.record_active(self.work, self.active)
        changed = dict(self.active, installed_material_sha256='1' * 64)
        self.write('activation.json', changed)
        with self.assertRaisesRegex(handoff.Refusal, 'saved_activation_mismatch'):
            handoff.observe_status(self.work, self.active)
        self.assertEqual(handoff.read(self.work / 'activation.json'), changed)

    def test_incomplete_shape_count_or_material_identity_refuses_before_publication(self):
        for field in self.prospective:
            response = dict(self.prospective)
            del response[field]
            with self.subTest(missing=field), self.assertRaises(handoff.Refusal):
                handoff.record_prepared(self.work, response)
            self.assertFalse((self.work / 'prepare-serve.json').exists())
        for changed in (dict(self.prospective, applicable_accounts=0),
                        dict(self.prospective, applicable_accounts=True),
                        dict(self.prospective, serve_validation_sha256='c' * 64)):
            with self.assertRaises(handoff.Refusal):
                handoff.record_prepared(self.work, changed)
        self.write('installed-material.json', dict(self.identity, material_manifest_sha256='1' * 64))
        with self.assertRaisesRegex(handoff.Refusal, 'material_identity'):
            self.prepare()

    def test_explicit_empty_account_set_and_unknown_status_refusal(self):
        self.write('preparation-accounts.json', [])
        self.prospective['applicable_accounts'] = 0
        self.prepare()
        for phase in ('loading', 'missing', None):
            with self.subTest(phase=phase), self.assertRaises(handoff.Refusal):
                handoff.observe_status(self.work, dict(self.validated, phase=phase))


if __name__ == '__main__':
    unittest.main(verbosity=2)
