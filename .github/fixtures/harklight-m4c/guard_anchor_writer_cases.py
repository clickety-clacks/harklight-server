"""UNEXECUTED inert source cases. Every descriptor operation below is mocked.

These synthetic creation descriptors establish no job/operator authority.
No main entrypoint; no actual filesystem, scheduler, service or root operation.
"""
import copy
import hashlib
import os
import stat
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import common
import layout
import guard_anchor_writer as writer
import guard_receipt_reader as reader


class InertDescriptors:
    O_RDWR = os.O_RDWR
    O_CREAT = os.O_CREAT
    O_EXCL = os.O_EXCL
    O_NOFOLLOW = os.O_NOFOLLOW
    O_NONBLOCK = os.O_NONBLOCK
    SEEK_SET = os.SEEK_SET

    def __init__(self):
        self.events = []; self.closed = []; self.data = b''; self.offset = 0
        self.exists = False; self.fail = None; self.hook = None
        self.ledger_inode = 7; self.named_ledger_inode = 7; self.named_leaf_inode = 8
        self.mode = 0o400; self.uid = self.gid = 0; self.chunk_size = 4
        self.zero_write = False; self.corrupt_read = False; self.nonregular = False

    def event(self, name):
        self.events.append(name)
        if self.hook is not None: self.hook(name, self)
        if self.fail == name: raise OSError('injected_' + name)

    def geteuid(self): return 0

    def info(self, inode, mode, size=0):
        return SimpleNamespace(st_dev=1, st_ino=inode, st_mode=mode, st_size=size,
                               st_uid=0, st_gid=0)

    def fstat(self, fd):
        self.event('fstat_' + str(fd))
        if fd == 9: return self.info(6, stat.S_IFDIR | 0o755)
        if fd == 10: return self.info(self.ledger_inode, stat.S_IFDIR | 0o700)
        if fd != 11: raise AssertionError('unknown descriptor')
        info = self.info(8, (stat.S_IFIFO if self.nonregular else stat.S_IFREG) | self.mode,
                         len(self.data))
        info.st_uid = self.uid; info.st_gid = self.gid
        return info

    def stat(self, name, *, dir_fd, follow_symlinks):
        assert follow_symlinks is False
        if dir_fd == 9:
            assert name == 'a' * 16
            self.event('stat_ledger')
            return self.info(self.named_ledger_inode, stat.S_IFDIR | 0o700)
        assert dir_fd == 10 and name in ('allocation.json', 'guard.json')
        self.event('stat_leaf')
        return self.info(self.named_leaf_inode, stat.S_IFREG | self.mode, len(self.data))

    def open(self, name, flags, mode, *, dir_fd):
        assert name in ('allocation.json', 'guard.json') and dir_fd == 10
        assert flags == self.O_RDWR | self.O_CREAT | self.O_EXCL | self.O_NOFOLLOW | self.O_NONBLOCK
        assert mode == 0o400
        self.event('open')
        if self.exists: raise FileExistsError('existing_leaf')
        self.exists = True
        return 11

    def fchown(self, fd, uid, gid):
        assert fd == 11 and uid == gid == 0
        self.event('chown'); self.uid = uid; self.gid = gid

    def fchmod(self, fd, mode):
        assert fd == 11 and mode == 0o400
        self.event('chmod'); self.mode = mode

    def write(self, fd, raw):
        assert fd == 11
        self.event('write')
        if self.zero_write: return 0
        count = min(self.chunk_size, len(raw)); self.data += raw[:count]
        return count

    def fsync(self, fd): self.event('sync_' + str(fd))

    def lseek(self, fd, offset, whence):
        assert fd == 11 and offset == 0 and whence == self.SEEK_SET
        self.event('seek'); self.offset = offset

    def read(self, fd, size):
        assert fd == 11
        self.event('read')
        data = self.data.replace(b'1', b'2') if self.corrupt_read else self.data
        result = data[self.offset:self.offset + min(size, 3)]
        self.offset += len(result)
        return result

    def close(self, fd):
        self.closed.append(fd); self.event('close_' + str(fd))


class SharedLedgerDescriptors(InertDescriptors):
    """One ledger, two distinct named leaves, and per-open original descriptors.

    The single-leaf fault-injection mock above remains unchanged. This mock
    exercises the full local assembly against independent fixture expectations.
    """
    def __init__(self):
        super().__init__()
        self.leaves = {
            'allocation.json': dict(fd=11, inode=60, data=b'', offset=0, exists=False),
            'guard.json': dict(fd=12, inode=61, data=b'', offset=0, exists=False),
        }
        self.open_calls = []; self.named_readbacks = []; self.descriptor_reads = []
        self.live = set()

    def leaf_for_fd(self, fd):
        assert fd in self.live
        return next(item for item in self.leaves.values() if item['fd'] == fd)

    def open(self, name, flags, mode, *, dir_fd):
        assert dir_fd == 10 and name in self.leaves
        self.open_calls.append((name, flags, mode, dir_fd))
        item = self.leaves[name]
        if item['exists']: raise FileExistsError('existing_leaf')
        assert flags == self.O_RDWR | self.O_CREAT | self.O_EXCL | self.O_NOFOLLOW | self.O_NONBLOCK
        assert mode == 0o400
        item['exists'] = True; self.live.add(item['fd'])
        return item['fd']

    def fstat(self, fd):
        if fd in (9, 10): return super().fstat(fd)
        item = self.leaf_for_fd(fd)
        return self.info(item['inode'], stat.S_IFREG | 0o400, len(item['data']))

    def stat(self, name, *, dir_fd, follow_symlinks):
        if dir_fd == 9:
            return super().stat(name, dir_fd=dir_fd, follow_symlinks=follow_symlinks)
        assert dir_fd == 10 and follow_symlinks is False
        item = self.leaves[name]
        if not item['exists']: raise FileNotFoundError(name)
        self.named_readbacks.append((name, dir_fd, follow_symlinks, item['inode']))
        return self.info(item['inode'], stat.S_IFREG | 0o400, len(item['data']))

    def fchown(self, fd, uid, gid):
        self.leaf_for_fd(fd); assert uid == gid == 0

    def fchmod(self, fd, mode):
        self.leaf_for_fd(fd); assert mode == 0o400

    def write(self, fd, raw):
        item = self.leaf_for_fd(fd); count = min(4, len(raw))
        self.event('write_' + str(fd)); item['data'] += raw[:count]
        return count

    def lseek(self, fd, offset, whence):
        assert offset == 0 and whence == self.SEEK_SET
        self.leaf_for_fd(fd)['offset'] = 0

    def read(self, fd, size):
        item = self.leaf_for_fd(fd)
        raw = item['data'][item['offset']:item['offset'] + min(size, 3)]
        item['offset'] += len(raw); self.descriptor_reads.append((fd, raw))
        return raw

    def close(self, fd):
        assert fd in self.live
        self.live.remove(fd); super().close(fd)


LEDGER = {'path': '/run/harklight-m4c-jobs/' + 'a' * 16, 'device': 1, 'inode': 7}
RAW = b'{"value":1}\n'


def publish(fs, raw=RAW, ledger=None):
    with patch.object(writer, 'os', fs):
        return writer.publish_record_and_capture(10, LEDGER if ledger is None else ledger,
                                                  'guard.json', raw, original_parent_fd=9)


class OriginalCaptureCases(unittest.TestCase):
    def test_original_ledger_syncs_self_then_parent_and_borrows_fds(self):
        fs = InertDescriptors()
        with patch.object(writer, 'os', fs):
            self.assertEqual(writer.capture_original_ledger(10, 9, LEDGER['path']), LEDGER)
        self.assertEqual([x for x in fs.events if x.startswith('sync_')], ['sync_10', 'sync_9'])
        self.assertEqual(fs.closed, [])

    def test_ledger_sync_failures_return_no_capture_and_preserve_borrowed_fds(self):
        for boundary in ('sync_10', 'sync_9'):
            with self.subTest(boundary=boundary):
                fs = InertDescriptors(); fs.fail = boundary
                with patch.object(writer, 'os', fs), self.assertRaises(OSError):
                    writer.capture_original_ledger(10, 9, LEDGER['path'])
                self.assertEqual(fs.closed, [])

    def test_ledger_entry_replaced_during_parent_sync_cannot_be_captured(self):
        fs = InertDescriptors()
        def replace(name, state):
            if name == 'sync_9': state.named_ledger_inode = 77
        fs.hook = replace
        with patch.object(writer, 'os', fs), self.assertRaisesRegex(RuntimeError, 'entry_replaced'):
            writer.capture_original_ledger(10, 9, LEDGER['path'])
        self.assertEqual(fs.closed, [])

    def test_exclusive_complete_write_readback_sync_and_close_order(self):
        fs = InertDescriptors(); result = publish(fs)
        self.assertEqual(result, dict(device=1, inode=8, size=len(RAW), sha256=common.digest(RAW)))
        self.assertEqual(fs.data, RAW)
        self.assertGreater(fs.events.count('write'), 1)
        self.assertGreater(fs.events.count('read'), 1)
        self.assertLess(fs.events.index('sync_11'), fs.events.index('read'))
        self.assertLess(max(i for i, e in enumerate(fs.events) if e == 'read'), fs.events.index('sync_10'))
        self.assertLess(fs.events.index('sync_10'), fs.events.index('close_11'))
        self.assertEqual(fs.closed, [11])

    def test_existing_matching_bytes_are_not_adopted_or_synced(self):
        fs = InertDescriptors(); fs.exists = True; fs.data = RAW
        with self.assertRaises(FileExistsError): publish(fs)
        self.assertEqual(fs.data, RAW); self.assertEqual(fs.closed, [])
        self.assertFalse(any(e.startswith('sync_') or e == 'read' for e in fs.events))

    def test_short_write_failure_leaves_partial_and_refuses_reentry(self):
        fs = InertDescriptors()
        def fail_second_write(name, state):
            if name == 'write' and state.data: raise OSError('partial_write')
        fs.hook = fail_second_write
        with self.assertRaisesRegex(OSError, 'partial_write'): publish(fs)
        self.assertEqual(fs.data, RAW[:4]); self.assertEqual(fs.closed, [11])
        self.assertNotIn('sync_10', fs.events)
        fs.hook = None
        with self.assertRaises(FileExistsError): publish(fs)
        self.assertEqual(fs.data, RAW[:4]); self.assertEqual(fs.closed, [11])

    def test_zero_progress_is_failure_and_closes_owned_leaf(self):
        fs = InertDescriptors(); fs.zero_write = True
        with self.assertRaisesRegex(RuntimeError, 'capture_write_progress'): publish(fs)
        self.assertEqual(fs.closed, [11]); self.assertNotIn('sync_11', fs.events)

    def test_each_post_open_failure_closes_once_without_success_or_adoption(self):
        for boundary in ('fstat_11', 'chown', 'chmod', 'sync_11', 'seek', 'read', 'sync_10', 'close_11'):
            with self.subTest(boundary=boundary):
                fs = InertDescriptors(); fs.fail = boundary
                with self.assertRaises(OSError): publish(fs)
                self.assertEqual(fs.closed, [11])
                self.assertTrue(fs.exists)
                if boundary in ('sync_11', 'seek', 'read'):
                    self.assertNotIn('sync_10', fs.events)

    def test_nonregular_original_leaf_refuses_before_write_or_read(self):
        fs = InertDescriptors(); fs.nonregular = True
        with self.assertRaisesRegex(RuntimeError, 'capture_new_regular_empty_leaf'): publish(fs)
        self.assertEqual(fs.closed, [11]); self.assertNotIn('write', fs.events)
        self.assertNotIn('read', fs.events)

    def test_readback_mismatch_has_no_directory_sync_or_capture(self):
        fs = InertDescriptors(); fs.corrupt_read = True
        with self.assertRaisesRegex(RuntimeError, 'capture_record_readback'): publish(fs)
        self.assertNotIn('sync_10', fs.events); self.assertEqual(fs.closed, [11])

    def test_replaced_ledger_descriptor_or_named_entry_refuses_before_open(self):
        for field in ('ledger_inode', 'named_ledger_inode'):
            with self.subTest(field=field):
                fs = InertDescriptors(); setattr(fs, field, 77)
                with self.assertRaisesRegex(RuntimeError, 'capture_ledger.*replaced'): publish(fs)
                self.assertNotIn('open', fs.events); self.assertEqual(fs.closed, [])

    def test_replaced_leaf_with_identical_bytes_refuses_original_identity(self):
        fs = InertDescriptors()
        def replace(name, state):
            if name == 'sync_11': state.named_leaf_inode = 88
        fs.hook = replace
        with self.assertRaisesRegex(RuntimeError, 'capture_record_entry_replaced'): publish(fs)
        self.assertEqual(fs.data, RAW); self.assertEqual(fs.closed, [11])
        self.assertNotIn('sync_10', fs.events)

    def test_replacement_during_directory_sync_does_not_return_capture(self):
        for field in ('named_ledger_inode', 'named_leaf_inode'):
            with self.subTest(field=field):
                fs = InertDescriptors()
                def replace(name, state):
                    if name == 'sync_10': setattr(state, field, 99)
                fs.hook = replace
                with self.assertRaisesRegex(RuntimeError, 'entry_replaced'): publish(fs)
                self.assertEqual(fs.data, RAW); self.assertEqual(fs.closed, [11])

    def test_noncanonical_or_wrong_typed_expected_bytes_refuse_before_io(self):
        for raw in (b'{"value": 1}\n', b'{"value":NaN}\n', b'[]\n', RAW.decode(), bytearray(RAW)):
            with self.subTest(raw=raw):
                fs = InertDescriptors()
                with self.assertRaises((RuntimeError, ValueError)): publish(fs, raw)
                self.assertEqual(fs.events, [])

    def test_local_assembly_partial_and_lost_handoff_do_not_create_authority(self):
        context = dict(allocation='a' * 16, uid=123, gid=456,
                       product_tree='4783cd77a64bb0c5c024af133bfc1584de813e64', job={'synthetic': 'job'})
        paths = {k: str(v) for k, v in layout.paths(context).items()}
        allocation_raw = common.encoded(dict(context=context, paths=paths))
        allocation = dict(context=context, paths=paths, intent_sha256=common.digest(allocation_raw))
        guard_raw = RAW
        # Expected anchors come from declared fixture bytes/identities, never
        # from the publisher return, mock readback or assembled result.
        expected = dict(allocation=copy.deepcopy(allocation), ledger=copy.deepcopy(LEDGER),
                        records=dict(
                            allocation=dict(device=1, inode=60, size=len(allocation_raw),
                                            sha256=hashlib.sha256(allocation_raw).hexdigest()),
                            guard=dict(device=1, inode=61, size=len(guard_raw),
                                       sha256=hashlib.sha256(guard_raw).hexdigest())))
        self.assertNotEqual(allocation_raw, guard_raw)
        fs = SharedLedgerDescriptors()
        with patch.object(writer, 'os', fs):
            ledger = writer.capture_original_ledger(10, 9, LEDGER['path'])
            allocation_record = writer.publish_record_and_capture(
                10, ledger, 'allocation.json', allocation_raw, original_parent_fd=9)
            guard_record = writer.publish_record_and_capture(
                10, ledger, 'guard.json', guard_raw, original_parent_fd=9)
        flags = os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_NONBLOCK
        self.assertEqual(fs.open_calls, [('allocation.json', flags, 0o400, 10),
                                         ('guard.json', flags, 0o400, 10)])
        self.assertEqual(fs.named_readbacks, [('allocation.json', 10, False, 60)] * 3
                         + [('guard.json', 10, False, 61)] * 3)
        self.assertEqual(b''.join(raw for fd, raw in fs.descriptor_reads if fd == 11), allocation_raw)
        self.assertEqual(b''.join(raw for fd, raw in fs.descriptor_reads if fd == 12), guard_raw)
        self.assertEqual(allocation_record, expected['records']['allocation'])
        self.assertEqual(guard_record, expected['records']['guard'])
        self.assertEqual(fs.closed, [11, 12]); self.assertEqual(fs.live, set())
        with self.assertRaisesRegex(RuntimeError, 'guard_reader_shape'):
            writer.assemble_local_capture(allocation, ledger, allocation_record, None)
        local = writer.assemble_local_capture(allocation, ledger, allocation_record, guard_record)
        self.assertEqual(local, expected)
        self.assertIsNot(local['allocation'], allocation)
        before = copy.deepcopy(local)
        with patch.object(reader.os, 'open', side_effect=AssertionError('no_authority_no_IO')):
            with self.assertRaisesRegex(RuntimeError, 'original_guard_writer_anchor_and_reader_authority_unbound'):
                reader.read_from_authority()
        self.assertEqual(local, before)
        # Lost handoff acknowledgement cannot authorize rewriting identical bytes.
        writes_before = [e for e in fs.events if e.startswith('write_')]
        names_before = list(fs.named_readbacks)
        for leaf, raw in (('allocation.json', allocation_raw), ('guard.json', guard_raw)):
            with self.subTest(leaf=leaf), patch.object(writer, 'os', fs), self.assertRaises(FileExistsError):
                writer.publish_record_and_capture(10, ledger, leaf, raw, original_parent_fd=9)
        self.assertEqual(fs.open_calls[2:], [('allocation.json', flags, 0o400, 10),
                                             ('guard.json', flags, 0o400, 10)])
        self.assertEqual([e for e in fs.events if e.startswith('write_')], writes_before)
        self.assertEqual(fs.named_readbacks, names_before)
        self.assertEqual(fs.leaves['allocation.json']['data'], allocation_raw)
        self.assertEqual(fs.leaves['guard.json']['data'], guard_raw)
        self.assertEqual(fs.closed, [11, 12]); self.assertEqual(fs.live, set())


# No unittest.main and no execution was authorized for this source packet.
