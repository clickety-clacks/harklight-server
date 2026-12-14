"""Detached proposed bootstrap and protected publication; never product start."""
import grp
import os
from pathlib import Path
import pwd

import approval
import common
import layout
import job_binding
import protected_reader
import scope_descriptor as validator


def no_account(p, context):
    for lookup, value in ((pwd.getpwnam, p['account']), (pwd.getpwuid, context['uid']),
                          (grp.getgrnam, p['account']), (grp.getgrgid, context['gid'])):
        try: lookup(value)
        except KeyError: continue
        raise RuntimeError('fixture_identity_already_exists')


def bootstrap(context, p):
    no_account(p, context)
    common.require(all(not path.exists() and not path.is_symlink() for path in
                       (p['root'], p['anchor'], p['uidroot'], p['override'])), 'allocation_exists')
    for unit in (p['manager'], p['runtime']):
        value = common.properties(unit)
        common.require(value['MainPID'] == '0' and value['ActiveState'] == 'inactive',
                       'prior_manager_or_runtime')
    layout.initial(p, context)  # Intent before first namespace/account mutation.
    guard = approval.guard(context)  # Unbound: no allocation effect past this line.
    layout.event(p, 'guard', guard)
    common.call(['ip', 'netns', 'add', p['namespace']])
    common.call(['ip', '-n', p['namespace'], 'link', 'set', 'lo', 'up'])
    layout.event(p, 'namespace', dict(inode=os.stat(p['anchor']).st_ino))
    common.call(['groupadd', '--gid', str(context['gid']), p['account']])
    common.call(['useradd', '--uid', str(context['uid']), '--gid', str(context['gid']),
                 '--no-create-home', '--home-dir', str(p['home']), '--shell', '/usr/sbin/nologin',
                 '--no-log-init', p['account']])
    layout.event(p, 'account', dict(uid=context['uid'], gid=context['gid'], name=p['account']))
    layout.directory(p['root'], 0o755, 0, 0)
    layout.directory(p['home'], 0o700, context['uid'], context['gid'])
    layout.directory(p['uidroot'], 0o550, 0, context['gid'])
    layout.directory(p['override'], 0o755, 0, 0)
    body = '[Service]\nNetworkNamespacePath=%s\n' % p['anchor']
    override = p['override'] / '50-harklight-m4c.conf'
    fd = os.open(override, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
    with os.fdopen(fd, 'w') as target:
        os.fchmod(target.fileno(), 0o644)
        target.write(body); target.flush(); os.fsync(target.fileno())
    common.sync_directory(p['override'])
    layout.event(p, 'override', dict(path=str(override), sha256=common.digest(body.encode())))
    layout.event(p, 'directories', {name: [p[name].stat().st_dev, p[name].stat().st_ino]
                                   for name in ('root', 'uidroot', 'override')})
    common.call(['systemctl', 'daemon-reload'])
    # Normal system-side unit retains distribution PAM/runtime-dir/dependencies;
    # this is not a hand-spawned user manager and no product unit is installed.
    common.call(['systemctl', 'start', p['manager']])
    manager = common.properties(p['manager'])
    common.require(manager['ActiveState'] == 'active' and int(manager['MainPID']) > 0
                   and manager['NetworkNamespacePath'] == str(p['anchor']), 'manager_placement')
    proc = common.process(int(manager['MainPID']))
    common.require(proc['netns'] == os.stat(p['anchor']).st_ino
                   and proc['uid'] == [str(context['uid'])] * 4, 'manager_identity')
    layout.event(p, 'manager', dict(properties=manager, process=proc))
    # Before any product scope, after manager custody exists so an interrupted
    # job publication has the existing independently stoppable allocation.
    job_binding.publish(context, p)


def publish_scope(context, p):
    # This has no CLI dispatch. A later authorized supported product path must
    # supply authentic state; bootstrap alone cannot produce a scope document.
    with job_binding.allocated(context, p):
        pass
    descriptor, expected, plan = approval.genuine_scope(context)
    p = layout.product_paths(context, p, plan)
    validator.descriptor(descriptor)
    common.require(descriptor['job'] == context['job']
                   and descriptor['principal'] == dict(uid=context['uid'], gid=context['gid'])
                   and descriptor['location']['work'] == str(p['work'])
                   and descriptor['location']['operation_id'] == plan['binding']['migration']['backup']['operation_id']
                   and descriptor['product']['plan_sha256'] == common.digest(validator.encoded(plan))
                   and descriptor['product']['policy_sha256'] == plan['listener_policy_sha256']
                   and descriptor['location']['netns'] == os.stat(p['anchor']).st_ino
                   and descriptor['location']['boot'] == Path('/proc/sys/kernel/random/boot_id').read_text().strip(),
                   'observed_scope_binding')
    value = dict(contract_version=1, descriptor=descriptor, identity=validator.identity(descriptor))
    validator.validate_scope(value, expected)
    protected_reader.verify_references(descriptor)
    # Create no product WORK. Only the protected locator is new after inspection.
    layout.directory(p['protected'], 0o550, 0, context['gid'])
    info = p['protected'].stat()
    layout.event(p, 'work-binding', dict(work=str(p['work']), protected=str(p['protected']),
                                       directory=[info.st_dev, info.st_ino],
                                       plan_sha256=descriptor['product']['plan_sha256']))
    common.publish_new(p['protected'] / 'scope.json', value, context['gid'])
    common.require(common.protected_bytes(p['protected'] / 'scope.json', locator_gid=context['gid']) == common.encoded(value),
                   'scope_publication_readback')
    layout.event(p, 'scope', dict(identity=value['identity'], sha256=common.digest(common.encoded(value))))


def publish_retry(context, p, scope, expected, attributed_latest):
    with layout.allocated_scope(context, p) as (bound, fd, published, _):
        common.require(scope['identity'] == published['identity'], 'retry_scope_changed')
        validator.validate_scope(published, expected)
        with job_binding.allocated(context, p):
            pass
        instruction = approval.authorized_retry(context)  # A distinct authorization.
        validator.authorized_prior(instruction, published['identity'], expected, attributed_latest)
        common.require(instruction is not None, 'no_retry_instruction')
        common.publish_new('retry.json', instruction, context['gid'], directory_fd=fd)
    # One exact instruction only; no overwrite/rotation to bless a later intent.
    # Existing product transition consumes it by creating a different latest ID.


def main():
    context = approval.job_context()  # First call; no env/argv-selected authority.
    p = layout.paths(context)
    bootstrap(context, p)
    # Stop at bootstrap source boundary. Never invent a plan, call publication,
    # install a candidate unit, or invoke public serve to fill missing evidence.
    layout.event(p, 'bootstrap-boundary', dict(product_started=False, scope_published=False))
    return 0
