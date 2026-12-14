"""UNEXECUTED synthetic source cases; no authority or real fixture evidence.

All I/O and authority seams used here are replaced with inert observations.
No importing, test collection or execution is authorized by this packet.
"""
from contextlib import contextmanager, ExitStack
import copy
from pathlib import Path
import stat
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import common
import job_binding as binding
import layout
import observe
import stage
import teardown


def sample():
    record = dict(contract_version=1, allocation='a' * 16, principal=dict(uid=123, gid=456),
                  job=dict(repository='synthetic/server', workflow='fixture@reviewed',
                           job='fixture', run='test-run', attempt='1', custody='test-custody'),
                  workflow=dict(commit='a' * 40, path='.github/workflows/fixture.yml', sha256='a' * 64),
                  source_delivery=dict(commit='b' * 40, manifest_sha256='b' * 64, transport_sha256='c' * 64),
                  dispatch_principal='synthetic-actor', operator='synthetic-operator')
    raw = common.encoded(record)
    return dict(record=record, uid_directory=[7, 100], record_file=[7, 200], sha256=common.digest(raw))


class InertFile:
    def __init__(self, fd, raw): self.fd, self.raw = fd, raw
    def fileno(self): return self.fd
    def read(self): return self.raw
    def __enter__(self): return self
    def __exit__(self, *unused): return False


@contextmanager
def reader_fixture(expected=None, raw=None, replace=None, mode=None, gid=None):
    expected = sample() if expected is None else expected
    raw = common.encoded(expected['record']) if raw is None else raw
    opened = {}
    uidroot = binding.BASE / '123'
    def opening(name, flags, dir_fd=None):
        path = Path(name) if dir_fd is None else opened[dir_fd] / name
        fd = len(opened) + 10; opened[fd] = path
        return fd
    def metadata(fd):
        path = opened[fd]
        role = 'uid' if path == uidroot else 'file' if path == uidroot / 'job.json' else 'shared'
        pair = expected['uid_directory'] if role == 'uid' else expected['record_file']
        device, inode = pair if role != 'shared' else (7, fd)
        if role == replace: inode += 1000
        actual_mode = 0o550 if role == 'uid' else 0o440 if role == 'file' else 0o755
        actual_gid = 456 if role != 'shared' else 0
        if mode is not None and mode[0] == role: actual_mode = mode[1]
        if gid is not None and gid[0] == role: actual_gid = gid[1]
        return SimpleNamespace(st_uid=0, st_gid=actual_gid, st_dev=device, st_ino=inode,
                               st_mode=(stat.S_IFREG if role == 'file' else stat.S_IFDIR) | actual_mode)
    with ExitStack() as stack:
        provider = stack.enter_context(patch.object(binding.approval, 'expected_job', return_value=expected))
        stack.enter_context(patch.object(binding.os, 'geteuid', return_value=123))
        stack.enter_context(patch.object(binding.os, 'getegid', return_value=456))
        stack.enter_context(patch.object(binding.os, 'open', side_effect=opening))
        stack.enter_context(patch.object(binding.os, 'fstat', side_effect=metadata))
        stack.enter_context(patch.object(binding.os, 'close'))
        stack.enter_context(patch.object(binding.os, 'fdopen', side_effect=lambda fd, mode: InertFile(fd, raw)))
        yield provider, opened


@contextmanager
def cleanup_fixture(raw=None, published=True, created=True, removal=None, missing=False):
    expected = sample()
    context = dict(allocation='a' * 16, uid=123, gid=456, job=expected['record']['job'],
                   product_tree='4783cd77a64bb0c5c024af133bfc1584de813e64')
    p = layout.paths(context)
    original = {k: expected[k] for k in ('record', 'uid_directory', 'sha256')}
    rows = {'directories': dict(uidroot=expected['uid_directory']), 'job-intent': original}
    if created: rows['job-created'] = dict(record_file=expected['record_file'])
    if published: rows['job-published'] = expected
    if removal is not None: rows['job-removal'] = removal
    if raw is None: raw = common.encoded(expected['record'])
    def read_ledger(p, name):
        if name not in rows: raise FileNotFoundError(name)
        return rows[name]
    @contextmanager
    def directory(*args): yield 55
    with ExitStack() as stack:
        stack.enter_context(patch.object(binding, 'check_allocation'))
        stack.enter_context(patch.object(binding, 'ledger', side_effect=read_ledger))
        stack.enter_context(patch.object(binding, 'uid_directory', side_effect=directory))
        stack.enter_context(patch.object(binding, 'file_bytes',
            side_effect=FileNotFoundError if missing else None, return_value=raw))
        stack.enter_context(patch.object(binding.os.path, 'lexists', side_effect=lambda path:
            not missing if Path(path).name == 'job.json' else Path(path).stem in rows))
        yield context, p, expected, rows


class JobBindingCases(unittest.TestCase):
    def test_parent_and_child_obtain_expected_context_independently(self):
        with reader_fixture() as (provider, opened):
            parent = binding.read_current()
            child = binding.read_current()
            self.assertEqual(parent, child)
            self.assertEqual(provider.call_count, 2)
            self.assertEqual(list(opened.values()).count(binding.BASE / '123/job.json'), 2)

    def test_same_job_label_with_changed_delivery_or_operator_refuses(self):
        expected = sample()
        for section, key in (('source_delivery', 'commit'), ('workflow', 'sha256')):
            changed = copy.deepcopy(expected['record'])
            changed[section][key] = 'd' * len(changed[section][key])
            with reader_fixture(expected, common.encoded(changed)):
                with self.assertRaisesRegex(RuntimeError, 'original_job_bytes_changed'):
                    binding.read_current()
        changed = copy.deepcopy(expected['record']); changed['operator'] = 'another-operator'
        with reader_fixture(expected, common.encoded(changed)):
            with self.assertRaisesRegex(RuntimeError, 'original_job_bytes_changed'):
                binding.read_current()

    def test_identical_bytes_on_replaced_uid_directory_or_file_refuse(self):
        for role, error in (('uid', 'job_directory_replaced'), ('file', 'job_file_replaced')):
            with reader_fixture(replace=role):
                with self.assertRaisesRegex(RuntimeError, error): binding.read_current()

    def test_exact_private_modes_and_separate_fixture_gid(self):
        for role, bad in (('uid', 0o755), ('file', 0o444)):
            with reader_fixture(mode=(role, bad)):
                with self.assertRaises(RuntimeError): binding.read_current()
            with reader_fixture(gid=(role, 123)):
                with self.assertRaises(RuntimeError): binding.read_current()

    def test_missing_authentication_refuses_before_read_or_write(self):
        with patch.object(binding.os, 'open') as opening:
            with self.assertRaisesRegex(RuntimeError, 'approved_job_binding_source_unbound'):
                binding.read_current()
            with self.assertRaisesRegex(RuntimeError, 'authenticated_job_record_writer_unbound'):
                binding.publish({}, {})
            opening.assert_not_called()

    def test_wrong_context_record_shape_and_non_full_commit_refuse(self):
        for value in (None, [], {}, dict(sample()['record'], extra=True)):
            with self.assertRaises((ValueError, RuntimeError)): binding.record_shape(value)
        value = copy.deepcopy(sample()['record']); value['source_delivery']['commit'] = 'main'
        with self.assertRaisesRegex(RuntimeError, 'job_full_commit_required'): binding.record_shape(value)

    def test_known_partial_and_published_cleanup_readback(self):
        for raw, published, state in ((b'', False, 'partial'), (b'{"allocation":', False, 'partial'),
                                       (None, True, 'published')):
            with cleanup_fixture(raw=raw, published=published) as (context, p, _, _):
                checked = binding.removal_check(context, p)
                self.assertEqual(checked['state'], state)
        with cleanup_fixture(raw=b'not-original', published=False) as (context, p, _, _):
            with self.assertRaisesRegex(RuntimeError, 'job_partial_bytes_changed'):
                binding.removal_check(context, p)

    def test_present_file_without_creation_custody_is_preserved(self):
        with cleanup_fixture(created=False, published=False) as (context, p, _, _), \
             patch.object(binding.os, 'unlink') as unlink:
            with self.assertRaisesRegex(RuntimeError, 'job_creation_unattributed'):
                binding.removal_check(context, p)
            unlink.assert_not_called()

    def test_unlink_then_sync_interruption_keeps_original_custody(self):
        expected = sample()
        prior = dict(state='published', uid_directory=expected['uid_directory'],
                     record_file=expected['record_file'], observed_sha256=expected['sha256'],
                     observed_bytes=len(common.encoded(expected['record'])))
        with cleanup_fixture(missing=True, removal=prior) as (context, p, _, _):
            checked = binding.removal_check(context, p)
            self.assertEqual(checked['state'], 'removed')
            with patch.object(binding.os, 'fsync') as sync, patch.object(binding.os, 'unlink') as unlink:
                binding.remove(context, p, checked)
                unlink.assert_not_called(); sync.assert_called_once_with(55)
        with cleanup_fixture(missing=True) as (context, p, _, _):
            with self.assertRaises(FileNotFoundError): binding.removal_check(context, p)

    def test_cleanup_refuses_before_removal_when_admission_is_unbound(self):
        with patch.object(binding, 'removal_check') as reading, patch.object(binding, 'remove') as removing:
            with self.assertRaisesRegex(RuntimeError, 'partial_allocation_removal_and_guard_handback_unbound'):
                teardown.remove({}, {}, {})
            reading.assert_not_called(); removing.assert_not_called()

    def test_scope_and_retry_cannot_bypass_original_job_check(self):
        with patch.object(binding, 'allocated', side_effect=RuntimeError('job_directory_replaced')), \
             patch.object(stage.approval, 'genuine_scope') as genuine:
            with self.assertRaisesRegex(RuntimeError, 'job_directory_replaced'):
                stage.publish_scope({}, {})
            genuine.assert_not_called()
        # Existing Notice611 allocation cases retain the retry/scope ordering;
        # their matching control stubs only this newly required independent job.

    def test_actual_mount_views_must_share_original_job_allocation(self):
        expected = sample()
        context = dict(uid=123, gid=456)
        p = dict(manager='user@123.service', ledger=Path('/inert/ledger'),
                 uidroot=Path('/inert/123'), protected=Path('/inert/123/key'),
                 work=Path('/inert/work'), bus=Path('/inert/bus'), anchor=Path('/inert/anchor'))
        properties = dict(InvocationID='manager-invocation', MainPID='5')
        roles = {name: dict(pid=index, start_ticks='10') for index, name in
                 enumerate(('parent', 'child', 'postmaster', 'client'), 1)}
        evidence = dict(roles=roles, candidate_fragment='/inert/candidate.service', child_invocation='child',
                        parent_scope_identity={}, child_scope_identity={}, parent_job_sha256=expected['sha256'],
                        child_job_sha256=expected['sha256'], same_postmaster_observation={},
                        effective_access_observation={})
        unit = dict(LoadState='loaded', DropInPaths='', FragmentPath=evidence['candidate_fragment'],
                    InvocationID='child', MainPID='2', ControlGroup='/inert/cgroup')
        saved = dict(properties=properties, process=dict(pid=5, start_ticks='10'))
        def process(pid):
            return dict(pid=pid, start_ticks='10', netns=900, uid=['123'] * 4, gid=['456'] * 4,
                        groups=['456'], capabilities='0', cgroup=['0::/inert/cgroup'])
        for wrong in (None, 1, 2, 3, 4, 5):
            def backing(pid, path):
                inode = 100 if Path(path) == p['uidroot'] else 300 if Path(path) == p['protected'] else 400
                if Path(path) == p['uidroot'] / 'job.json': inode = 201 if pid == wrong else 200
                return dict(device=7, inode=inode, mode=0o440, uid=0, gid=456, kind=stat.S_IFREG)
            with patch.object(common, 'properties', return_value=properties), \
                 patch.object(observe, 'current_user_unit', return_value=dict(unit=unit)), \
                 patch.object(common, 'protected_bytes', return_value=common.encoded(saved)), \
                 patch.object(common, 'process', side_effect=process), \
                 patch.object(observe, 'backing', side_effect=backing), \
                 patch.object(observe.os, 'getpid', return_value=999), \
                 patch.object(observe.os, 'stat', return_value=SimpleNamespace(st_ino=900)), \
                 patch.object(binding, 'allocated') as final:
                final.return_value.__enter__.return_value = expected
                args = (context, p, evidence, {'identity': {}},
                        dict(uidroot=[7, 100], protected=[7, 300]), expected)
                if wrong is None:
                    self.assertEqual(set(observe.observe_with_job(*args)['roles']),
                                     {'parent', 'child', 'postmaster', 'client', 'manager'})
                else:
                    with self.assertRaisesRegex(RuntimeError, 'mount_backing_mismatch'):
                        observe.observe_with_job(*args)
                    final.assert_not_called()

# Additional actual mount-view/read receipts remain source-only provider seams;
# the observer compares job.json backing in every existing role and original
# publication digest, without deriving expected context from consumer agreement.
