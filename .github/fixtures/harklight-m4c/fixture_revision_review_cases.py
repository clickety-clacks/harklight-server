"""Unexecuted synthetic source-review cases for Notice610; no admission proof.

All environment observations and effectful calls below are replaced with inert
values. This file has not been imported, parsed, compiled or run. It must remain
outside the product and CI trees until separately disposed.
"""
import copy
import json
from pathlib import Path
import stat
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import common
import entry
import layout
import protected_reader
import teardown


class ProtectedFile:
    def __init__(self, fd): self.fd = fd
    def fileno(self): return self.fd
    def read(self): return b'{}'
    def __enter__(self): return self
    def __exit__(self, *unused): return False


def inert_protected_read(mode_changes=None, gid_changes=None, ledger=False):
    modes, gids = mode_changes or {}, gid_changes or {}
    path = '/run/harklight-m4c-inputs/by-uid/123/key/scope.json'
    if ledger: path = '/run/harklight-m4c-jobs/allocation/manager.json'
    opened = {}
    def opening(name, flags, dir_fd=None):
        current = Path(name) if dir_fd is None else opened[dir_fd] / name
        fd = len(opened) + 10; opened[fd] = current
        return fd
    def metadata(fd):
        current = opened[fd]; leaf = str(current) == path
        private = current.name in ('123', 'key') and not ledger
        mode = (0o400 if ledger else 0o440) if leaf else (0o550 if private else 0o755)
        gid = 123 if (private or leaf) and not ledger else 0
        mode = modes.get(current.name, mode); gid = gids.get(current.name, gid)
        return SimpleNamespace(st_uid=0, st_gid=gid,
                               st_mode=(stat.S_IFREG if leaf else stat.S_IFDIR) | mode)
    with patch.object(common.os, 'open', side_effect=opening), \
         patch.object(common.os, 'fstat', side_effect=metadata), \
         patch.object(common.os, 'close'), \
         patch.object(common.os, 'fdopen', side_effect=lambda fd, mode: ProtectedFile(fd)):
        if ledger: return common.protected_bytes(path)
        return common.protected_bytes(path, locator_gid=123)


class RevisionCases(unittest.TestCase):
    def test_product_work_is_bound_only_after_inspection(self):
        context = dict(allocation='a' * 16, uid=123, gid=123,
                       product_tree='4783cd77a64bb0c5c024af133bfc1584de813e64')
        paths = layout.paths(context)
        self.assertNotIn('work', paths); self.assertNotIn('protected', paths)
        original = paths['home'] / 'original'
        work = original / 'migration' / ('convert-' + 'b' * 32)
        plan = dict(work=str(work), physical_work=str(work), binding=dict(
            setup=dict(uid=123, gid=123), migration=dict(backup=dict(
                root=str(original), operation_id='b' * 32))))
        # This is structural comparison only, not a fabricated authentic plan.
        with patch.object(Path, 'resolve', lambda path, strict=False: path):
            bound = layout.product_paths(context, paths, plan)
            self.assertEqual(bound['work'], work)
            self.assertEqual(bound['protected'].name, common.digest(str(work).encode()))
            wrong = copy.deepcopy(plan)
            wrong['work'] = wrong['physical_work'] = str(paths['root'] / 'work')
            with self.assertRaisesRegex(RuntimeError, 'genuine_work_binding'):
                layout.product_paths(context, paths, wrong)
            wrong = copy.deepcopy(plan); wrong['binding']['migration']['backup']['operation_id'] = 'c' * 32
            with self.assertRaisesRegex(RuntimeError, 'genuine_work_binding'):
                layout.product_paths(context, paths, wrong)

    def test_all_root_commands_disable_bytecode_and_isolate(self):
        source = Path(__file__).with_name('job.yml').read_text()
        commands = [row.strip() for row in source.splitlines() if 'run: sudo /usr/bin/python3' in row]
        self.assertEqual(len(commands), 3)
        self.assertTrue(all('python3 -B -I ' in row for row in commands))
        for isolated, bytecode in ((False, True), (True, False)):
            with patch.object(entry.sys, 'flags', SimpleNamespace(isolated=isolated)), \
                 patch.object(entry.sys, 'dont_write_bytecode', bytecode), \
                 patch.object(entry.importlib, 'import_module') as importing:
                with self.assertRaisesRegex(RuntimeError, 'isolated_no_bytecode_entry_required'):
                    entry.main()
                importing.assert_not_called()

    def test_exact_locator_private_modes_and_gid_are_separate_from_ledger(self):
        self.assertEqual(inert_protected_read(), b'{}')
        self.assertEqual(inert_protected_read(ledger=True), b'{}')
        for component in ('123', 'key'):
            for mode in (0o755, 0o750, 0o700):
                with self.subTest(component=component, mode=mode):
                    with self.assertRaisesRegex(RuntimeError, 'protected_locator_directory'):
                        inert_protected_read(mode_changes={component: mode})
            with self.assertRaisesRegex(RuntimeError, 'protected_locator_directory'):
                inert_protected_read(gid_changes={component: 999})
        for mode in (0o400, 0o444):
            with self.assertRaises(RuntimeError):
                inert_protected_read(mode_changes={'scope.json': mode})
        with self.assertRaisesRegex(RuntimeError, 'protected_locator_file'):
            inert_protected_read(gid_changes={'scope.json': 999})

    def test_present_retry_null_or_nonobject_is_not_absence(self):
        with patch.object(protected_reader, 'read_scope', return_value={'identity': {}}), \
             patch.object(protected_reader, 'location', return_value=Path('/inert')), \
             patch.object(protected_reader.validator, 'authorized_prior', return_value=None) as compare:
            for value in (None, [], 'text', 0, False):
                with patch.object(common, 'protected_bytes', return_value=json.dumps(value).encode()):
                    with self.assertRaisesRegex(RuntimeError, 'retry_instruction_object_required'):
                        protected_reader.parent_prior('/inert', {}, {}, [])
            compare.assert_not_called()
            with patch.object(common, 'protected_bytes', side_effect=FileNotFoundError):
                self.assertIsNone(protected_reader.parent_prior('/inert', {}, {}, []))
            compare.assert_called_once_with(None, {}, {}, None)

    def test_manager_zero_pid_transition_or_wrong_invocation_never_stops(self):
        properties = dict(Id='user@123.service', ActiveState='active', MainPID='501',
                          InvocationID='original', ControlGroup='/fixture/user',
                          FragmentPath='/distribution/user@.service', DropInPaths='/owned/override',
                          NetworkNamespacePath='/owned/anchor')
        saved = dict(properties=properties, process=dict(pid=501, start_ticks='900'))
        p = dict(manager='user@123.service', ledger=Path('/inert'))
        for state, invocation in (('activating', 'different'), ('activating', 'original'),
                                  ('deactivating', 'original'), ('inactive', 'different')):
            before = dict(properties, MainPID='0', ActiveState=state, InvocationID=invocation)
            with patch.object(common, 'protected_bytes', return_value=common.encoded(saved)), \
                 patch.object(common, 'properties', return_value=before), \
                 patch.object(common, 'call') as stop, patch.object(common, 'group_pids', return_value=[]):
                with self.assertRaisesRegex(RuntimeError, 'cleanup_manager_transition_unproven'):
                    teardown.stop_manager({}, p)
                stop.assert_not_called()
        with patch.object(common, 'group_pids', return_value=[]):
            teardown.verify_manager_before_stop(p, saved, dict(properties, MainPID='0',
                ActiveState='inactive', InvocationID='', ControlGroup=''))
        with patch.object(common, 'process', return_value=dict(pid=501, start_ticks='900')):
            teardown.verify_manager_before_stop(p, saved, properties)

    def test_group_already_removed_or_rebound_after_userdel(self):
        context, paths = dict(gid=123), dict(account='fixture')
        with patch.object(teardown.grp, 'getgrnam', side_effect=KeyError), \
             patch.object(teardown.grp, 'getgrgid', side_effect=KeyError), \
             patch.object(common, 'call') as delete:
            teardown.remove_group(context, paths)
            delete.assert_not_called()
        owned = SimpleNamespace(gr_name='fixture', gr_gid=123, gr_mem=[])
        with patch.object(teardown.grp, 'getgrnam', return_value=owned), \
             patch.object(teardown.grp, 'getgrgid', return_value=owned), \
             patch.object(common, 'call') as delete:
            teardown.remove_group(context, paths)
            delete.assert_called_once_with(['groupdel', 'fixture'])
        changed = SimpleNamespace(gr_name='different', gr_gid=123, gr_mem=[])
        for named, numbered in ((owned, changed), (None, changed), (changed, None)):
            with patch.object(teardown.grp, 'getgrnam', side_effect=KeyError if named is None else None,
                              return_value=named), \
                 patch.object(teardown.grp, 'getgrgid', side_effect=KeyError if numbered is None else None,
                              return_value=numbered), patch.object(common, 'call') as delete:
                with self.assertRaisesRegex(RuntimeError, 'cleanup_group_changed'):
                    teardown.remove_group(context, paths)
                delete.assert_not_called()

# Intentionally no execution here. Existing validator review cases are unchanged.
