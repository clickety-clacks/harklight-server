"""UNEXECUTED inert review cases. Mock descriptors/bytes, never real files/root.

Synthetic anchors are test expectations only, not an authenticated producer.
"""
import copy
import io
import json
from pathlib import Path
import stat
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import common
import layout
import guard_receipt_reader as reader
import fixture_guard_contract as guard
from fixture_guard_review_cases import fixture


class ReadBuffer(io.BytesIO):
    def __init__(self, raw, fd):
        super().__init__(raw); self.fd = fd
    def fileno(self): return self.fd


class InertFiles:
    def __init__(self, expected, allocation_raw, guard_raw):
        self.nodes = {}; self.fds = {}; self.calls = []; self.closed = []; self.wrapped = []
        ledger = Path(expected['ledger']['path'])
        for index, path in enumerate([Path('/')] + list(reversed(ledger.parents))[1:] + [ledger]):
            fd = 10 + index
            info = SimpleNamespace(st_uid=0, st_gid=0, st_mode=stat.S_IFDIR | 0o755,
                                   st_dev=1, st_ino=1000 + index, st_size=0)
            if path == ledger:
                info.st_mode = stat.S_IFDIR | 0o700
                info.st_dev = expected['ledger']['device']; info.st_ino = expected['ledger']['inode']
            self.nodes[str(path)] = (fd, info, None); self.fds[fd] = str(path)
        for index, (name, raw) in enumerate((('allocation', allocation_raw), ('guard', guard_raw))):
            a = expected['records'][name]; fd = 100 + index; path = str(ledger / (name + '.json'))
            info = SimpleNamespace(st_uid=0, st_gid=0, st_mode=stat.S_IFREG | 0o400,
                                   st_dev=a['device'], st_ino=a['inode'], st_size=len(raw))
            self.nodes[path] = (fd, info, raw); self.fds[fd] = path

    def open(self, path, flags, *, dir_fd=None):
        path = str(path)
        full = path if dir_fd is None else str(Path(self.fds[dir_fd]) / path)
        self.calls.append((full, flags, dir_fd))
        if flags & (reader.os.O_WRONLY | reader.os.O_RDWR | reader.os.O_CREAT):
            raise AssertionError('unexpected writer')
        if full not in self.nodes: raise FileNotFoundError(full)
        if stat.S_ISFIFO(self.nodes[full][1].st_mode) and not flags & reader.os.O_NONBLOCK:
            raise AssertionError('blocking_fifo_open')
        return self.nodes[full][0]

    def close(self, fd): self.closed.append(fd)
    def fstat(self, fd): return self.nodes[self.fds[fd]][1]
    def fdopen(self, fd, mode):
        if mode != 'rb': raise AssertionError('unexpected writer')
        self.wrapped.append(fd)
        return ReadBuffer(self.nodes[self.fds[fd]][2], fd)

    def replace_raw(self, path, raw):
        fd, info, _ = self.nodes[path]; info.st_size = len(raw)
        self.nodes[path] = (fd, info, raw)

    def patched(self):
        return patch.multiple(reader.os, open=self.open, close=self.close,
                              fstat=self.fstat, fdopen=self.fdopen)


def inputs():
    plan, _, arm, checked, _, _, _, _, _ = fixture()
    context = dict(allocation='a' * 16, uid=123, gid=456,
                   product_tree='4783cd77a64bb0c5c024af133bfc1584de813e64', job={'synthetic': 'job'})
    paths = {k: str(v) for k, v in layout.paths(context).items()}
    allocation_raw = common.encoded(dict(context=context, paths=paths))
    allocation = dict(context=context, paths=paths, intent_sha256=common.digest(allocation_raw))
    plan['allocation'] = allocation; arm['plan_sha256'] = guard.sha(plan)
    receipt = guard.verify_armed(plan, allocation, arm, checked)
    raw = common.encoded(receipt)
    def record(data, inode):
        return dict(device=1, inode=inode, size=len(data), sha256=common.digest(data))
    expected = dict(allocation=allocation, ledger=dict(path=paths['ledger'], device=1, inode=50),
                    records=dict(allocation=record(allocation_raw, 60), guard=record(raw, 61)))
    args = dict(expected=expected, plan=plan, arm_observation=arm, checked_time=checked,
                observed_now=dict(boot=plan['boot'], monotonic_us=100))
    return args, receipt, InertFiles(expected, allocation_raw, raw)


class OriginalGuardReaderCases(unittest.TestCase):
    def test_original_and_unchanged_repeat_hold_original_ledger_and_exact_leaves(self):
        args, receipt, fs = inputs()
        with fs.patched():
            self.assertEqual(reader.read_original_receipt(**args), receipt)
            self.assertEqual(reader.read_original_receipt(**args), receipt)
        file_calls = [row for row in fs.calls if row[0].endswith('.json')]
        self.assertEqual(len(file_calls), 4)
        self.assertTrue(all(row[2] == fs.nodes[args['expected']['ledger']['path']][0] for row in file_calls))
        self.assertTrue(all(row[1] & reader.os.O_NOFOLLOW for row in file_calls))
        self.assertTrue(all(row[1] & reader.os.O_NONBLOCK for row in file_calls))
        self.assertTrue(fs.closed)

    def test_same_length_changed_guard_bytes_refuse_original_hash(self):
        args, _, fs = inputs(); path = args['expected']['ledger']['path'] + '/guard.json'
        raw = fs.nodes[path][2]; changed = raw.replace(b'original-timer', b'replaced-timer')
        self.assertEqual(len(raw), len(changed)); self.assertNotEqual(raw, changed)
        fs.replace_raw(path, changed)
        with fs.patched(), self.assertRaisesRegex(RuntimeError, 'guard_reader_record_changed'):
            reader.read_original_receipt(**args)

    def test_replaced_ledger_or_each_record_refuses_identical_bytes(self):
        for leaf, error in (('', 'guard_reader_ledger_replaced'),
                            ('/allocation.json', 'guard_reader_record_replaced'),
                            ('/guard.json', 'guard_reader_record_replaced')):
            args, _, fs = inputs(); path = args['expected']['ledger']['path'] + leaf
            fs.nodes[path][1].st_ino += 1
            with fs.patched(), self.assertRaisesRegex(RuntimeError, error):
                reader.read_original_receipt(**args)

    def test_absent_or_partial_records_refuse_and_never_write_or_rearm(self):
        for leaf in ('allocation.json', 'guard.json'):
            args, _, fs = inputs(); path = args['expected']['ledger']['path'] + '/' + leaf
            del fs.nodes[path]
            with fs.patched(), self.assertRaises(FileNotFoundError):
                reader.read_original_receipt(**args)
            for size in (0, 1):
                args, _, fs = inputs(); path = args['expected']['ledger']['path'] + '/' + leaf
                fs.replace_raw(path, fs.nodes[path][2][:size])
                with fs.patched(), self.assertRaisesRegex(RuntimeError, 'guard_reader_record_size'):
                    reader.read_original_receipt(**args)

    def test_strict_duplicate_nonobject_nonfinite_trailing_and_noncanonical_decoding(self):
        for raw in (b'{"a":1,"a":2}\n', b'null\n', b'[]\n', b'{"a":NaN}\n',
                    b'{} garbage\n', b'{ }\n', b'\xff'):
            with self.assertRaises((ValueError, RuntimeError, UnicodeError)):
                reader.strict_record(raw)
        self.assertEqual(reader.strict_record(b'{"a":1}\n'), {'a': 1})

    def test_current_clock_and_offered_check_time_cannot_replace_original(self):
        for now in (dict(boot='other', monotonic_us=100), dict(boot='synthetic-boot', monotonic_us=89)):
            args, _, fs = inputs(); args['observed_now'] = now
            with fs.patched(), self.assertRaisesRegex(RuntimeError, 'guard_reader_clock'):
                reader.read_original_receipt(**args)
        args, _, fs = inputs(); args['checked_time']['monotonic_us'] = 91
        with fs.patched(), self.assertRaisesRegex(RuntimeError, 'guard_reader_original_receipt_mismatch'):
            reader.read_original_receipt(**args)

    def test_second_coherent_arm_is_not_original_guard_record(self):
        args, _, fs = inputs(); plan = args['plan']; arm = args['arm_observation']
        plan['schedule'].update(fire_at_us=210, stop_by_us=310)
        arm.update(plan_sha256=guard.sha(plan), fire_at_us=210,
                   control_identity={'synthetic': 'replacement-timer'})
        with fs.patched(), self.assertRaisesRegex(RuntimeError, 'guard_reader_original_receipt_mismatch'):
            reader.read_original_receipt(**args)

    def test_original_allocation_and_record_permissions_are_required(self):
        for leaf in ('', '/allocation.json', '/guard.json'):
            args, _, fs = inputs(); info = fs.nodes[args['expected']['ledger']['path'] + leaf][1]
            info.st_mode |= 0o020
            with fs.patched(), self.assertRaises(RuntimeError): reader.read_original_receipt(**args)
        args, _, fs = inputs()
        args['expected']['allocation']['context']['uid'] += 1
        with fs.patched(), self.assertRaisesRegex(RuntimeError, 'guard_reader_paths'):
            reader.read_original_receipt(**args)
        self.assertEqual(fs.calls, [])

    def test_provider_refuses_before_reader_or_filesystem_observation(self):
        with patch.object(reader, 'read_original_receipt') as read, patch.object(reader.os, 'open') as opened:
            with self.assertRaisesRegex(RuntimeError, 'original_guard_writer_anchor_and_reader_authority_unbound'):
                reader.read_from_authority()
            read.assert_not_called(); opened.assert_not_called()


    def test_anchored_float_time_refuses_independent_integer_receipt(self):
        args, original, fs = inputs()
        wrong = copy.deepcopy(original); wrong['checked_at_us'] = 90.0
        self.assertEqual(wrong, original)  # Demonstrate why map equality is insufficient.
        self.assertIs(type(original['checked_at_us']), int)
        self.assertIs(type(wrong['checked_at_us']), float)
        raw = common.encoded(wrong)
        args['expected']['records']['guard'].update(size=len(raw), sha256=common.digest(raw))
        fs.replace_raw(args['expected']['ledger']['path'] + '/guard.json', raw)
        # Original backing, size and hash all match these wrong-type bytes.
        # Only comparison to the independently reconstructed encoding refuses.
        with fs.patched(), self.assertRaisesRegex(RuntimeError, 'guard_reader_original_receipt_mismatch'):
            reader.read_original_receipt(**args)
        args, original, fs = inputs()
        with fs.patched(): self.assertEqual(reader.read_original_receipt(**args), original)

    def test_nonregular_leaf_nonblocking_type_check_closes_without_wrap_or_read(self):
        for leaf in ('allocation.json', 'guard.json'):
            args, _, fs = inputs()
            ledger = args['expected']['ledger']['path']; path = ledger + '/' + leaf
            fd, info, _ = fs.nodes[path]
            info.st_mode = stat.S_IFIFO | 0o400
            with fs.patched(), self.assertRaisesRegex(RuntimeError, 'guard_reader_record_mode'):
                reader.read_original_receipt(**args)
            self.assertNotIn(fd, fs.wrapped)  # No buffered reader and hence no read.
            self.assertEqual(fs.closed.count(fd), 1)
            opened = [row for row in fs.calls if row[0] == path]
            self.assertEqual(len(opened), 1)
            self.assertTrue(opened[0][1] & reader.os.O_NONBLOCK)
            self.assertTrue(opened[0][1] & reader.os.O_NOFOLLOW)
            self.assertEqual(opened[0][2], fs.nodes[ledger][0])

# Text only: no imports, test collection, execution, root or filesystem effects performed.
