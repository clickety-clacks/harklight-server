"""Detached stop-before-removal proposal; unknown ownership preserves state."""
import grp
import os
from pathlib import Path
import pwd
import shutil

import approval
import common
import layout
import job_binding


def uid_processes(uid):
    found = []
    for path in Path('/proc').iterdir():
        if not path.name.isdecimal(): continue
        try:
            rows = (path / 'status').read_text().splitlines()
            actual = next(row for row in rows if row.startswith('Uid:')).split()[1:]
        except FileNotFoundError:
            continue
        if str(uid) in actual: found.append(int(path.name))
    return sorted(found)


def verify_manager_before_stop(p, saved, before):
    owner = saved['properties']
    common.require(owner['Id'] == p['manager'] and owner['InvocationID']
                   and owner['ControlGroup'] and int(owner['MainPID']) == saved['process']['pid'] > 0,
                   'cleanup_manager_unproven')
    common.require(all(before[key] == owner[key] for key in
                       ('Id', 'FragmentPath', 'DropInPaths', 'NetworkNamespacePath')),
                   'cleanup_manager_changed')
    pid = int(before['MainPID'])
    if pid > 0:
        common.require(before['ActiveState'] == 'active'
                       and before['InvocationID'] == owner['InvocationID']
                       and before['ControlGroup'] == owner['ControlGroup'],
                       'cleanup_manager_changed')
        actual = common.process(int(before['MainPID']))
        common.require(actual['pid'] == saved['process']['pid']
                       and actual['start_ticks'] == saved['process']['start_ticks'], 'cleanup_manager_changed')
    else:
        # PID0 is not an identity proof during activation/deactivation. Only an
        # attributable stopped state with no old/current processes can pass.
        common.require(before['ActiveState'] in ('inactive', 'failed')
                       and before['InvocationID'] in ('', owner['InvocationID'])
                       and before['ControlGroup'] in ('', owner['ControlGroup']),
                       'cleanup_manager_transition_unproven')
        common.require(not common.group_pids(owner['ControlGroup']), 'cleanup_manager_processes_remain')


def stop_manager(context, p):
    saved = common.decode(common.protected_bytes(p['ledger'] / 'manager.json'))
    before = common.properties(p['manager'])
    verify_manager_before_stop(p, saved, before)
    groups = {group for group in (before['ControlGroup'], saved['properties']['ControlGroup']) if group}
    common.call(['systemctl', 'stop', p['manager']], timeout=60)
    after = common.properties(p['manager'])
    common.require(after['MainPID'] == '0' and after['ActiveState'] in ('inactive', 'failed'),
                   'manager_stop_incomplete')
    common.require(all(not common.group_pids(group) for group in groups), 'manager_group_remains')
    common.call(['systemctl', 'stop', p['runtime']], timeout=60)
    runtime = common.properties(p['runtime'])
    common.require(runtime['MainPID'] == '0' and runtime['ActiveState'] in ('inactive', 'failed')
                   and not os.path.lexists(p['bus']) and not uid_processes(context['uid']),
                   'fixture_process_or_bus_remains')
    return dict(manager=after, runtime=runtime, empty_groups=sorted(groups), uid_pids=[], bus_absent=True)


def owned_group(context, p, allow_absent=False):
    try: named = grp.getgrnam(p['account'])
    except KeyError: named = None
    try: numbered = grp.getgrgid(context['gid'])
    except KeyError: numbered = None
    if named is None and numbered is None and allow_absent:
        return None
    common.require(named is not None and numbered is not None
                   and named.gr_name == numbered.gr_name == p['account']
                   and named.gr_gid == numbered.gr_gid == context['gid']
                   and not named.gr_mem and not numbered.gr_mem, 'cleanup_group_changed')
    return named


def remove_group(context, p):
    # userdel may already remove this exact empty group. A reused name or GID
    # is a mismatch, not permission to remove a different group.
    if owned_group(context, p, allow_absent=True) is not None:
        common.call(['groupdel', p['account']])


def verify_account(context, p):
    user = pwd.getpwnam(p['account']); group = owned_group(context, p)
    common.require(user.pw_uid == context['uid'] and user.pw_gid == context['gid']
                   and user.pw_dir == str(p['home']) and group.gr_gid == context['gid']
                   and not group.gr_mem, 'cleanup_account_changed')


def remove(context, p, stopped):
    # A later accepted operator must provide an exact partial-allocation adapter
    # and disarm/hand back the independently owned guard. No generalized rmtree
    # based on a missing completion receipt is attempted.
    receipt = approval.removal_admission(context, stopped)
    common.require(receipt['allocation'] == context['allocation']
                   and receipt['guard_handback'] is True, 'removal_not_admitted')
    common.require(not uid_processes(context['uid']), 'cleanup_uid_reappeared')
    verify_account(context, p)
    # This is after positive stop and verified private custody in main. Job
    # evidence is never a prerequisite to owned stop itself. Its complete or
    # attributable partial bytes are checked before ANY removal below.
    job_removal = job_binding.removal_check(context, p)
    allocated = common.decode(common.protected_bytes(p['ledger'] / 'directories.json'))
    names = ['root', 'uidroot', 'override']
    if os.path.lexists(p['ledger'] / 'work-binding.json'):
        p = layout.bound_paths(p)
        work_binding = common.decode(common.protected_bytes(p['ledger'] / 'work-binding.json'))
        allocated['protected'] = work_binding['directory']; names.append('protected')
        expected_entries = [p['protected'].name]
        if job_removal['state'] in ('partial', 'published'): expected_entries.append('job.json')
        common.require(sorted(x.name for x in p['uidroot'].iterdir()) == sorted(expected_entries),
                       'cleanup_unattributed_locator')
    else:
        expected_entries = ['job.json'] if job_removal['state'] in ('partial', 'published') else []
        common.require(sorted(x.name for x in p['uidroot'].iterdir()) == expected_entries,
                       'cleanup_unattributed_locator')
    for name in names:
        info = p[name].lstat()
        common.require(not p[name].is_symlink() and p[name].is_dir()
                       and [info.st_dev, info.st_ino] == allocated[name], 'cleanup_backing_changed')
    override = p['override'] / '50-harklight-m4c.conf'
    expected = common.decode(common.protected_bytes(p['ledger'] / 'override.json'))
    common.require(common.digest(override.read_bytes()) == expected['sha256'], 'override_changed')
    common.require(sorted(x.name for x in p['override'].iterdir()) == [override.name],
                   'additional_manager_configuration')
    namespace = common.decode(common.protected_bytes(p['ledger'] / 'namespace.json'))
    common.require(os.stat(p['anchor']).st_ino == namespace['inode'], 'namespace_replaced')
    # Private custody must already include all first outcomes, including refusals.
    # Root-owned ledger is retained for the final absence readback, never erased.
    job_binding.remove(context, p, job_removal)
    override.unlink(); p['override'].rmdir()
    common.call(['systemctl', 'daemon-reload'])
    common.call(['ip', 'netns', 'delete', p['namespace']])
    if 'protected' in names: shutil.rmtree(p['protected'])
    p['uidroot'].rmdir()
    shutil.rmtree(p['root'])
    common.call(['userdel', p['account']])
    remove_group(context, p)
    common.require(all(not os.path.lexists(p[name]) for name in
                       ('root', 'anchor', 'uidroot', 'override', 'bus')), 'cleanup_path_remains')
    for lookup, value in ((pwd.getpwnam, p['account']), (pwd.getpwuid, context['uid']),
                          (grp.getgrnam, p['account']), (grp.getgrgid, context['gid'])):
        try: lookup(value)
        except KeyError: continue
        raise RuntimeError('cleanup_account_remains')
    layout.event(p, 'removed', dict(allocation=context['allocation'], paths_absent=True,
                                    uid_absent=True, product_restore_claim=False))


def record_reconciled(p, name, fresh):
    # Only these two receipts are repeatable. Fresh owned stop/custody checks
    # happen in main before this comparison, even when durable bytes exist.
    common.require(name in ('stopped', 'custody'), 'cleanup_receipt_name')
    try:
        prior = common.decode(common.protected_bytes(p['ledger'] / (name + '.json')))
    except FileNotFoundError:
        layout.event(p, name, fresh)
    else:
        common.require(prior == fresh, 'cleanup_receipt_changed')
    # No overwrite or adoption of a different/partial receipt on re-entry.


def main():
    context = approval.job_context(); p = layout.paths(context)
    if not p['ledger'].exists():
        return 0  # No allocation began; this is not a fixture cleanup PASS.
    layout.check_ledger(p, context)
    # No dependency on scope/policy/material/DB/readiness for actual owned stop.
    # Exact workload adapter is unresolved; never replace it with a blanket kill.
    workloads = approval.stop_workloads(context)
    stopped = stop_manager(context, p)
    stopped['workloads'] = workloads
    record_reconciled(p, 'stopped', stopped)
    custody = approval.preserved_custody(context, stopped)
    common.require(custody['allocation'] == context['allocation'] and custody['verified'] is True,
                   'private_custody_unverified')
    record_reconciled(p, 'custody', custody)
    remove(context, p, stopped)
    return 0
