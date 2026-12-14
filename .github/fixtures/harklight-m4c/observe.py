"""Detached source for independent actual-process/backing readback."""
import os
from pathlib import Path
import stat

import approval
import common
import layout
import job_binding


def backing(pid, path):
    # Inspect the actual process mount view without entering it or reading raw
    # credential content. Different mount namespace IDs are permitted only when
    # these exact backing objects correspond.
    target = Path('/proc') / str(pid) / 'root' / str(path).lstrip('/')
    info = target.stat()
    return dict(device=info.st_dev, inode=info.st_ino, mode=stat.S_IMODE(info.st_mode),
                uid=info.st_uid, gid=info.st_gid, kind=stat.S_IFMT(info.st_mode))


def current_user_unit(context, p):
    # Connect to the actual per-UID manager bus. ip netns exec puts the command
    # in the same network namespace; bus and file mount correspondence is
    # independently checked below, not inferred from this command.
    fields = ('Id', 'LoadState', 'ActiveState', 'InvocationID', 'MainPID',
              'FragmentPath', 'DropInPaths', 'ControlGroup')
    prefix = ['ip', 'netns', 'exec', p['namespace'], 'runuser', '-u', p['account'], '--',
              'env', '-i', 'PATH=/usr/bin:/bin', 'HOME=' + str(p['home']),
              'XDG_RUNTIME_DIR=/run/user/%d' % context['uid'],
              'DBUS_SESSION_BUS_ADDRESS=unix:path=' + str(p['bus']), 'LANG=C']
    raw = common.call(prefix + ['systemctl', '--user', 'show',
                               'harklight-migration-candidate.service',
                               '--property=' + ','.join(fields)])
    unit = dict(row.split('=', 1) for row in raw.splitlines())
    common.require(set(unit) == set(fields), 'user_unit_properties')
    unitpath = common.call(prefix + ['systemctl', '--user', 'show', '--property=UnitPath'])
    return dict(unit=unit, unit_path=unitpath.strip())


def observed_processes(context, p, evidence):
    with layout.allocated_scope(context, p) as (bound, _, scope, identities):
        return observe_allocated(context, bound, evidence, scope, identities)


def observe_allocated(context, p, evidence, published, identities):
    with job_binding.allocated(context, p) as expected_job:
        return observe_with_job(context, p, evidence, published, identities, expected_job)


def observe_with_job(context, p, evidence, published, identities, expected_job):
    # Evidence is supplied by unresolved trusted observation, never job inputs.
    # A PID typed by the workload is not evidence that it is the intended role.
    manager = common.properties(p['manager'])
    current = current_user_unit(context, p)
    unit = current['unit']
    common.require(unit['LoadState'] == 'loaded' and unit['DropInPaths'] == ''
                   and unit['FragmentPath'] == evidence['candidate_fragment']
                   and unit['InvocationID'] == evidence['child_invocation']
                   and int(unit['MainPID']) == evidence['roles']['child']['pid'],
                   'actual_candidate_mismatch')
    roles = dict(evidence['roles'])
    common.require(set(roles) == {'parent', 'child', 'postmaster', 'client'}, 'role_inventory')
    saved = common.decode(common.protected_bytes(p['ledger'] / 'manager.json'))
    common.require(manager['InvocationID'] == saved['properties']['InvocationID']
                   and manager['MainPID'] == saved['properties']['MainPID'], 'manager_replaced')
    roles['manager'] = saved['process']
    scope = p['protected'] / 'scope.json'
    expected_backing = {str(path): backing(os.getpid(), path)
                        for path in (p['uidroot'], p['uidroot'] / 'job.json',
                                     p['protected'], scope, p['work'], p['bus'])}
    for role in ('uidroot', 'protected'):
        view = expected_backing[str(p[role])]
        common.require([view['device'], view['inode']] == identities[role],
                       'observed_allocation_changed')
    job_view = expected_backing[str(p['uidroot'] / 'job.json')]
    common.require([job_view['device'], job_view['inode']] == expected_job['record_file'],
                   'observed_job_replaced')
    common.require(identities['uidroot'] == expected_job['uid_directory'],
                   'observed_job_allocation_changed')
    result = {}
    for role, expected in roles.items():
        actual = common.process(expected['pid'])
        common.require(actual['start_ticks'] == expected['start_ticks']
                       and actual['netns'] == os.stat(p['anchor']).st_ino
                       and actual['uid'] == [str(context['uid'])] * 4
                       and actual['gid'] == [str(context['gid'])] * 4
                       and actual['groups'] == [str(context['gid'])]
                       and int(actual['capabilities'], 16) == 0, 'actual_role_identity')
        views = {path: backing(actual['pid'], path) for path in expected_backing}
        common.require(views == expected_backing, 'mount_backing_mismatch')
        result[role] = dict(process=actual, backing=views)
    common.require('0:' + ':' + unit['ControlGroup'] in result['child']['process']['cgroup'],
                   'candidate_cgroup_mismatch')
    # Independent in-process reader receipts still require exact instrumentation
    # and an authentic admitted scope. Root observation does not manufacture them.
    common.require(evidence['parent_scope_identity'] == evidence['child_scope_identity']
                   == published['identity'], 'consumer_identity_mismatch')
    common.require(evidence['parent_job_sha256'] == evidence['child_job_sha256']
                   == expected_job['sha256'], 'consumer_job_mismatch')
    with job_binding.allocated(context, p) as final_job:
        common.require(final_job == expected_job, 'observed_job_changed')
    return dict(roles=result, user_manager=current,
                peer_tcp=evidence['same_postmaster_observation'],
                access=evidence['effective_access_observation'])


def main():
    context = approval.job_context(); p = layout.paths(context)
    layout.check_ledger(p, context)
    evidence = approval.fixture_observation(context)
    result = observed_processes(context, p, evidence)
    layout.event(p, 'observation', result)  # Private, no stdout or raw command log.
    return 0
