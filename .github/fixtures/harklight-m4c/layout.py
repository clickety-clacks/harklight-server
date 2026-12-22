"""Exact derived allocation names; context can only come from approval seam."""
import os
from contextlib import contextmanager
from pathlib import Path
import re

import common


def paths(context):
    token = context['allocation']
    common.require(type(token) is str and re.fullmatch('[0-9a-f]{16}', token), 'allocation_id')
    uid, gid = context['uid'], context['gid']
    common.require(type(uid) is int and uid > 0 and type(gid) is int and gid > 0,
                   'ordinary_fixture_identity')
    root = Path('/var/lib/harklight-m4c-fixture') / token
    result = dict(root=root, home=root / 'home',
                  namespace='hkm4c-' + token, account='hkm4c_' + token,
                  ledger=Path('/run/harklight-m4c-jobs') / token,
                  uidroot=Path('/run/harklight-m4c-inputs/by-uid') / str(uid),
                  override=Path('/run/systemd/system') / ('user@%d.service.d' % uid),
                  manager='user@%d.service' % uid, runtime='user-runtime-dir@%d.service' % uid,
                  bus=Path('/run/user') / str(uid) / 'bus')
    result['anchor'] = Path('/run/netns') / result['namespace']
    common.require(context['product_tree'] == '4783cd77a64bb0c5c024af133bfc1584de813e64',
                   'held_source_changed')
    return result


def product_paths(context, p, plan):
    """Bind only an existing product-created WORK from connected inspection.

    The caller is the refusing genuine_scope provider, not request JSON. This
    structural comparison is not itself authentication or a product inspector.
    """
    work = Path(plan['work'])
    backup = plan['binding']['migration']['backup']
    expected = Path(backup['root']) / 'migration' / ('convert-' + backup['operation_id'])
    common.require(work.is_absolute() and work == expected
                   and str(work.resolve(strict=True)) == str(work) == plan['physical_work'],
                   'genuine_work_binding')
    common.require(work.is_relative_to(p['root']), 'work_outside_owned_allocation')
    setup = plan['binding']['setup']
    common.require((setup['uid'], setup['gid']) == (context['uid'], context['gid']),
                   'genuine_work_owner')
    key = common.digest(str(work).encode('utf-8'))
    return dict(p, work=work, protected=p['uidroot'] / key)


def bound_paths(p, record=None):
    # Allocation cleanup/observer readback uses its own root ledger. It must not
    # re-read policy/material/DB to discover the scope path or authorize stop.
    if record is None:
        record = common.decode(common.protected_bytes(p['ledger'] / 'work-binding.json'))
    work = Path(record['work'])
    common.require(work.is_absolute() and '..' not in work.parts
                   and work.is_relative_to(p['root']), 'recorded_work_binding')
    protected = p['uidroot'] / common.digest(str(work).encode('utf-8'))
    common.require(record['protected'] == str(protected), 'recorded_locator_binding')
    return dict(p, work=work, protected=protected)


@contextmanager
def allocated_scope(context, supplied_paths):
    """Original allocation and published bytes, held for this entire operation."""
    base = paths(context)
    common.require(all(supplied_paths[key] == value for key, value in base.items()),
                   'allocation_path_changed')
    check_ledger(base, context)
    directories = common.decode(common.protected_bytes(base['ledger'] / 'directories.json'))
    work = common.decode(common.protected_bytes(base['ledger'] / 'work-binding.json'))
    publication = common.decode(common.protected_bytes(base['ledger'] / 'scope.json'))
    bound = bound_paths(base, work)
    identities = dict(uidroot=directories['uidroot'], protected=work['directory'])
    with common.allocated_locator(bound['protected'], context['gid'], identities) as fd:
        raw = common.locator_file(fd, 'scope.json', context['gid'])
        common.require(common.digest(raw) == publication['sha256'], 'allocated_scope_changed')
        scope = common.decode(raw)
        common.require(scope['identity'] == publication['identity']
                       and scope['descriptor']['product']['plan_sha256'] == work['plan_sha256'],
                       'allocated_scope_binding_changed')
        yield bound, fd, scope, identities


def directory(path, mode, uid, gid):
    path.mkdir(mode=mode)  # Never adopt an existing allocation.
    os.chown(path, uid, gid); os.chmod(path, mode)
    common.sync_directory(path); common.sync_directory(path.parent)


def event(p, name, value):
    common.require(re.fullmatch('[a-z0-9-]+', name), 'event_name')
    common.publish_new(p['ledger'] / (name + '.json'), value, 0, 0o400)


def initial(p, context):
    common.require(os.geteuid() == 0, 'trusted_writer_required')
    # Shared parents must be provisioned by exact job source delivery; this
    # draft never changes pre-existing parent owner/mode or follows aliases.
    for parent in (p['root'].parent, p['ledger'].parent,
                   p['uidroot'].parent, p['override'].parent):
        info = parent.lstat()
        common.require(parent.is_dir() and not parent.is_symlink()
                       and info.st_uid == 0 and not info.st_mode & 0o022, 'base_unbound')
    directory(p['ledger'], 0o700, 0, 0)
    event(p, 'allocation', dict(context=context, paths={k: str(v) for k,v in p.items()}))


def check_ledger(p, context):
    value = common.decode(common.protected_bytes(p['ledger'] / 'allocation.json'))
    common.require(value == dict(context=context, paths={k: str(v) for k,v in p.items()}),
                   'allocation_changed')
    return value
