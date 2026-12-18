"""Notice615 source review cases, deliberately UNEXECUTED.

No real context, authenticated product state, host, manager or file is created.
Prior inert fixtures supply controlled values; all effects are mocked.
"""
import copy
from pathlib import Path
import unittest
from unittest.mock import patch

import common
import job_binding as binding
from job_binding_review_cases import cleanup_fixture, sample
from allocation_review_cases import allocation
from scope_descriptor_review_cases import fixture as scope_fixture
import layout
import stage
import teardown


def removed_receipt(state='published', length=None):
    expected = sample(); raw = common.encoded(expected['record'])
    if length is None: length = len(raw)
    return dict(state=state, uid_directory=expected['uid_directory'], record_file=expected['record_file'],
                observed_sha256=common.digest(raw[:length]), observed_bytes=length)


class JobBindingRevisionCases(unittest.TestCase):
    def test_main_reentry_reconciles_existing_receipts_then_reaches_unlink_resync(self):
        prior = removed_receipt()
        with cleanup_fixture(missing=True, removal=prior) as (context, p, _, _):
            sequence = []
            stopped = dict(manager={'synthetic': 'stopped'}, runtime={}, empty_groups=[],
                           uid_pids=[], bus_absent=True, workloads={'synthetic': 'owned-stop'})
            custody = dict(allocation=context['allocation'], verified=True, receipt='same-private-custody')
            durable = {'stopped.json': copy.deepcopy(stopped), 'custody.json': copy.deepcopy(custody)}
            def read(path): return common.encoded(durable[Path(path).name])
            def exclusive_event(paths, name, value):
                # The old entrypoint unconditionally hits this O_EXCL failure.
                if name + '.json' in durable: raise FileExistsError(name)
                durable[name + '.json'] = copy.deepcopy(value)
            def fresh_workloads(ctx):
                sequence.append('owned-workloads'); return stopped['workloads']
            def fresh_stop(ctx, paths):
                sequence.append('owned-manager')
                return {k: copy.deepcopy(v) for k,v in stopped.items() if k != 'workloads'}
            def fresh_custody(ctx, observed):
                self.assertEqual(observed, stopped)
                sequence.append('verified-custody'); return copy.deepcopy(custody)
            def removal_boundary(ctx, paths, observed):
                self.assertEqual(sequence, ['owned-workloads', 'owned-manager', 'verified-custody'])
                self.assertEqual(observed, stopped)
                checked = binding.removal_check(ctx, paths)
                self.assertEqual(checked['state'], 'removed')
                binding.remove(ctx, paths, checked)
                sequence.append('removal-reached')
            with patch.object(teardown.approval, 'job_context', return_value=context), \
                 patch.object(layout, 'paths', return_value=p), patch.object(Path, 'exists', return_value=True), \
                 patch.object(layout, 'check_ledger'), patch.object(common, 'protected_bytes', side_effect=read), \
                 patch.object(layout, 'event', side_effect=exclusive_event) as event, \
                 patch.object(teardown.approval, 'stop_workloads', side_effect=fresh_workloads), \
                 patch.object(teardown, 'stop_manager', side_effect=fresh_stop), \
                 patch.object(teardown.approval, 'preserved_custody', side_effect=fresh_custody), \
                 patch.object(teardown, 'remove', side_effect=removal_boundary), \
                 patch.object(binding.os, 'fsync', side_effect=lambda fd: sequence.append('bounded-resync')) as sync, \
                 patch.object(binding.os, 'unlink') as unlink:
                self.assertEqual(teardown.main(), 0)
                self.assertEqual(sequence, ['owned-workloads', 'owned-manager', 'verified-custody',
                                            'bounded-resync', 'removal-reached'])
                sync.assert_called_once_with(55); unlink.assert_not_called(); event.assert_not_called()
                self.assertEqual(durable, {'stopped.json': stopped, 'custody.json': custody})

    def test_main_does_not_reuse_mismatched_or_unreconciled_stop_custody(self):
        context = dict(allocation='a' * 16)
        p = dict(ledger=Path('/inert/ledger'))
        stopped = dict(workloads={'owned': True}, manager={'stopped': True})
        custody = dict(allocation=context['allocation'], verified=True)
        for failure in ('stopped-mismatch', 'custody-mismatch', 'fresh-stop', 'fresh-custody'):
            rows = {'stopped.json': copy.deepcopy(stopped), 'custody.json': copy.deepcopy(custody)}
            if failure == 'stopped-mismatch': rows['stopped.json']['manager'] = {'different': True}
            if failure == 'custody-mismatch': rows['custody.json']['extra'] = 'different'
            with patch.object(teardown.approval, 'job_context', return_value=context), \
                 patch.object(layout, 'paths', return_value=p), patch.object(Path, 'exists', return_value=True), \
                 patch.object(layout, 'check_ledger'), \
                 patch.object(common, 'protected_bytes', side_effect=lambda path: common.encoded(rows[Path(path).name])), \
                 patch.object(layout, 'event') as event, \
                 patch.object(teardown.approval, 'stop_workloads', return_value=stopped['workloads']), \
                 patch.object(teardown, 'stop_manager', return_value={'manager': {'stopped': True}},
                              side_effect=RuntimeError('fresh-stop-refused') if failure == 'fresh-stop' else None), \
                 patch.object(teardown.approval, 'preserved_custody', return_value=custody,
                              side_effect=RuntimeError('fresh-custody-refused') if failure == 'fresh-custody' else None), \
                 patch.object(teardown, 'remove') as remove:
                with self.assertRaises(RuntimeError): teardown.main()
                remove.assert_not_called(); event.assert_not_called()

    def test_absent_published_recovery_requires_exact_publication_and_digest(self):
        for defect in ('digest', 'missing-publication', 'publication-bytes', 'file-pair', 'missing-created',
                       'missing-intent', 'missing-removal', 'missing-length', 'wrong-length'):
            prior = removed_receipt()
            with cleanup_fixture(missing=True, removal=prior) as (context, p, _, rows):
                if defect == 'digest': rows['job-removal']['observed_sha256'] = 'd' * 64
                if defect == 'missing-publication': del rows['job-published']
                if defect == 'publication-bytes': rows['job-published']['sha256'] = 'd' * 64
                if defect == 'file-pair': rows['job-published']['record_file'] = [7, 999]
                if defect == 'missing-created': del rows['job-created']
                if defect == 'missing-intent': del rows['job-intent']
                if defect == 'missing-removal': del rows['job-removal']
                if defect == 'missing-length': del rows['job-removal']['observed_bytes']
                if defect == 'wrong-length': rows['job-removal']['observed_bytes'] -= 1
                with patch.object(binding.os, 'unlink') as unlink, patch.object(binding.os, 'fsync') as sync:
                    with self.assertRaises((RuntimeError, ValueError, FileNotFoundError)):
                        binding.removal_check(context, p)
                    unlink.assert_not_called(); sync.assert_not_called()
        with cleanup_fixture(missing=True, removal=removed_receipt()) as (context, p, _, _):
            self.assertEqual(binding.removal_check(context, p)['state'], 'removed')

    def test_absent_partial_recovery_reconstructs_only_intended_prefix(self):
        for length in (0, 3, len(common.encoded(sample()['record']))):
            with cleanup_fixture(missing=True, published=False,
                                 removal=removed_receipt('partial', length)) as (context, p, _, _):
                self.assertEqual(binding.removal_check(context, p)['state'], 'removed')
        for defect in ('digest', 'published-state', 'negative-length', 'excess-length', 'missing-length'):
            with cleanup_fixture(missing=True, published=False,
                                 removal=removed_receipt('partial', 3)) as (context, p, expected, rows):
                if defect == 'digest': rows['job-removal']['observed_sha256'] = 'd' * 64
                if defect == 'published-state': rows['job-published'] = expected
                if defect == 'negative-length': rows['job-removal']['observed_bytes'] = -1
                if defect == 'excess-length': rows['job-removal']['observed_bytes'] = 100000
                if defect == 'missing-length': del rows['job-removal']['observed_bytes']
                with self.assertRaises((RuntimeError, ValueError)):
                    binding.removal_check(context, p)

    def test_publish_retry_refuses_job_after_valid_original_scope_before_authority_or_write(self):
        # Use Notice611's actual inert original-allocation reader rather than
        # bypassing it. Use a shape-valid synthetic scope with the unchanged
        # real pure validator, never an authenticated public journal claim.
        envelope, _ = scope_fixture()
        envelope['descriptor']['principal'] = dict(uid=123, gid=123)
        envelope['descriptor']['location']['work'] = (
            '/var/lib/harklight-m4c-fixture/' + 'a' * 16 + '/home/original/migration/convert-operation')
        envelope['identity'] = stage.validator.identity(envelope['descriptor'])
        expected = {k: copy.deepcopy(envelope['descriptor'][k])
                    for k in ('job', 'principal', 'location', 'product')}
        with allocation(published_scope=envelope) as (context, p, scope, _, _):
            with patch.object(stage.validator, 'validate_scope', wraps=stage.validator.validate_scope) as validate, \
                 patch.object(binding, 'allocated', side_effect=RuntimeError('expected_job_refused')) as job, \
                 patch.object(stage.approval, 'authorized_retry') as authorize, \
                 patch.object(stage.validator, 'authorized_prior') as prior, \
                 patch.object(common, 'publish_new') as write:
                with self.assertRaisesRegex(RuntimeError, 'expected_job_refused'):
                    stage.publish_retry(context, p, scope, expected, 'prior')
                validate.assert_called_once_with(scope, expected)
                job.assert_called_once_with(context, p)
                authorize.assert_not_called(); prior.assert_not_called(); write.assert_not_called()

# Source-review specification only; no runner or test entrypoint invocation.
