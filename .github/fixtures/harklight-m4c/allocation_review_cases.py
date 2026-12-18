"""Unexecuted inert source cases for Notice611, not an authenticated fixture.

No actual directory, scope, job, process or retry is created. Existing pure
authorization is mocked only to isolate allocation ordering and FD binding.
"""
from contextlib import contextmanager, ExitStack
from pathlib import Path
import stat
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import common
import layout
import observe
import stage


class ReadOnlyFile:
    def __init__(self, fd, raw): self.fd, self.raw = fd, raw
    def fileno(self): return self.fd
    def read(self): return self.raw
    def __enter__(self): return self
    def __exit__(self, *unused): return False


@contextmanager
def allocation(replaced=None, changed_scope=False, published_scope=None):
    context = dict(allocation='a' * 16, uid=123, gid=123,
                   product_tree='4783cd77a64bb0c5c024af133bfc1584de813e64')
    p = layout.paths(context)
    work = p['root'] / 'home/original/migration/convert-operation'
    key = p['uidroot'] / common.digest(str(work).encode())
    scope = published_scope if published_scope is not None else dict(
        identity={'synthetic': 'same'}, descriptor={'product': {'plan_sha256': 'plan'}})
    original_raw = common.encoded(scope)
    raw = original_raw + b'\n' if changed_scope else original_raw
    recorded = dict(uidroot=[1, 100], protected=[1, 200])
    rows = {
        'allocation.json': dict(context=context, paths={k: str(v) for k,v in p.items()}),
        'directories.json': dict(uidroot=recorded['uidroot']),
        'work-binding.json': dict(work=str(work), protected=str(key),
                                  directory=recorded['protected'],
                                  plan_sha256=scope['descriptor']['product']['plan_sha256']),
        'scope.json': dict(identity=scope['identity'], sha256=common.digest(original_raw)),
    }
    opened = {}
    def opening(name, flags, dir_fd=None):
        path = Path(name) if dir_fd is None else opened[dir_fd] / name
        fd = len(opened) + 20; opened[fd] = path
        return fd
    def metadata(fd):
        path = opened[fd]
        role = 'uidroot' if path == p['uidroot'] else 'protected' if path == key else None
        leaf = path == key / 'scope.json'
        device, inode = recorded[role] if role else (1, fd)
        if replaced == role and role is not None: inode += 1000
        return SimpleNamespace(st_uid=0, st_gid=123 if role or leaf else 0,
                               st_dev=device, st_ino=inode,
                               st_mode=(stat.S_IFREG | 0o440) if leaf else
                                       (stat.S_IFDIR | (0o550 if role else 0o755)))
    with ExitStack() as stack:
        stack.enter_context(patch.object(common, 'protected_bytes',
            side_effect=lambda path: common.encoded(rows[Path(path).name])))
        stack.enter_context(patch.object(common.os, 'open', side_effect=opening))
        stack.enter_context(patch.object(common.os, 'close'))
        stack.enter_context(patch.object(common.os, 'fstat', side_effect=metadata))
        stack.enter_context(patch.object(common.os, 'fdopen',
            side_effect=lambda fd, mode: ReadOnlyFile(fd, raw)))
        yield context, p, scope, key, opened


class AllocationCases(unittest.TestCase):
    def test_identical_scope_on_replaced_uid_or_key_refuses_retry_and_observation(self):
        for role in ('uidroot', 'protected'):
            with self.subTest(role=role), allocation(replaced=role) as (context, p, scope, _, _):
                with patch.object(stage.approval, 'authorized_retry') as authorize, \
                     patch.object(common, 'publish_new') as write, \
                     patch.object(observe, 'observe_allocated') as actual_observation:
                    with self.assertRaisesRegex(RuntimeError, 'allocated_locator_changed'):
                        stage.publish_retry(context, p, scope, {}, 'prior')
                    with self.assertRaisesRegex(RuntimeError, 'allocated_locator_changed'):
                        observe.observed_processes(context, p, {})
                    authorize.assert_not_called(); write.assert_not_called()
                    actual_observation.assert_not_called()

    def test_original_directories_but_changed_scope_bytes_refuse(self):
        # Same decoded identity, even just added whitespace, cannot replace the
        # exact originally published bytes in the allocation's custody receipt.
        with allocation(changed_scope=True) as (context, p, scope, _, _):
            with patch.object(stage.approval, 'authorized_retry') as authorize, \
                 patch.object(common, 'publish_new') as write, \
                 patch.object(observe, 'observe_allocated') as actual_observation:
                with self.assertRaisesRegex(RuntimeError, 'allocated_scope_changed'):
                    stage.publish_retry(context, p, scope, {}, 'prior')
                with self.assertRaisesRegex(RuntimeError, 'allocated_scope_changed'):
                    observe.observed_processes(context, p, {})
                authorize.assert_not_called(); write.assert_not_called()
                actual_observation.assert_not_called()

    def test_matching_original_control_keeps_retry_write_on_validated_directory_fd(self):
        with allocation() as (context, p, scope, key, opened):
            instruction = {'synthetic': 'exact-prior'}
            expected = {'synthetic': 'expected-binding'}
            with patch.object(stage.validator, 'validate_scope') as validate, \
                 patch.object(stage.validator, 'authorized_prior') as prior, \
                 patch.object(stage.approval, 'authorized_retry', return_value=instruction), \
                 patch.object(stage.job_binding, 'allocated'), \
                 patch.object(common, 'publish_new') as write:
                stage.publish_retry(context, p, scope, expected, 'prior')
                validate.assert_called_once_with(scope, expected)
                prior.assert_called_once_with(instruction, scope['identity'], expected, 'prior')
                args, kwargs = write.call_args
                self.assertEqual(args, ('retry.json', instruction, 123))
                self.assertEqual(opened[kwargs['directory_fd']], key)
            with patch.object(observe, 'observe_allocated', return_value={'synthetic': 'observation'}) as read:
                result = observe.observed_processes(context, p, {'synthetic': 'roles'})
                self.assertEqual(result, {'synthetic': 'observation'})
                args = read.call_args.args
                self.assertEqual(args[1]['protected'], key)
                self.assertEqual(args[3], scope)
                self.assertEqual(args[4], dict(uidroot=[1, 100], protected=[1, 200]))

# Source for review only. No test entrypoint or execution in this disposition.
