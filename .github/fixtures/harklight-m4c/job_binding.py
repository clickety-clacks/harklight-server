"""Detached job-record/custody proposal. No authenticated provider is supplied.

The record is not authority for its own contents or original backing. Ordinary
readers require the independently supplied expected witness; root operations
use the original allocation ledger. No environment or scope-derived fallback.
"""
from contextlib import contextmanager
import copy
import os
from pathlib import Path
import re
import stat

import approval
import common
import layout
import scope_descriptor as validator

BASE = Path('/run/harklight-m4c-inputs/by-uid')


def record_shape(value):
    validator.fields(value, ('contract_version', 'allocation', 'principal', 'job',
                            'workflow', 'source_delivery', 'dispatch_principal', 'operator'))
    common.require(type(value['contract_version']) is int and value['contract_version'] == 1,
                   'job_record_version')
    validator.text(value['allocation'])
    validator.fields(value['principal'], ('uid', 'gid'))
    for item in value['principal'].values():
        common.require(type(item) is int and item > 0, 'job_record_principal')
    validator.fields(value['job'], ('repository', 'workflow', 'job', 'run', 'attempt', 'custody'))
    for item in value['job'].values(): validator.text(item)
    validator.fields(value['workflow'], ('commit', 'path', 'sha256'))
    validator.text(value['workflow']['commit']); validator.text(value['workflow']['path'])
    validator.sha(value['workflow']['sha256'])
    validator.fields(value['source_delivery'], ('commit', 'manifest_sha256', 'transport_sha256'))
    validator.text(value['source_delivery']['commit'])
    for key in ('manifest_sha256', 'transport_sha256'): validator.sha(value['source_delivery'][key])
    for key in ('dispatch_principal', 'operator'): validator.text(value[key])
    for commit in (value['workflow']['commit'], value['source_delivery']['commit']):
        common.require(re.fullmatch('[0-9a-f]{40}', commit), 'job_full_commit_required')
    return value


def pair(value):
    common.require(type(value) is list and len(value) == 2
                   and all(type(item) is int and item >= 0 for item in value), 'job_backing_shape')


def expected_shape(expected):
    validator.fields(expected, ('record', 'uid_directory', 'record_file', 'sha256'))
    record_shape(expected['record'])
    pair(expected['uid_directory']); pair(expected['record_file']); validator.sha(expected['sha256'])
    common.require(common.digest(common.encoded(expected['record'])) == expected['sha256'],
                   'job_expected_bytes')


@contextmanager
def uid_directory(path, gid, original):
    # Shared ancestry uses its established root/non-writable contract. Only the
    # private UID directory is root:fixture 0550; never treat by-uid as private.
    path = Path(path)
    common.require(path.is_absolute() and '..' not in path.parts, 'job_path')
    fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for component in path.parts[1:]:
            child = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd); fd = child
            info = os.fstat(fd)
            common.require(info.st_uid == 0 and not info.st_mode & 0o022, 'protected_ancestor')
        info = os.fstat(fd)
        common.require(info.st_gid == gid and stat.S_IMODE(info.st_mode) == 0o550,
                       'job_directory_mode')
        common.require([info.st_dev, info.st_ino] == original, 'job_directory_replaced')
        yield fd
    finally:
        os.close(fd)


def file_bytes(fd, gid, original):
    leaf = os.open('job.json', os.O_RDONLY | os.O_NOFOLLOW, dir_fd=fd)
    with os.fdopen(leaf, 'rb') as source:
        info = os.fstat(source.fileno())
        common.require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_gid == gid
                       and stat.S_IMODE(info.st_mode) == 0o440, 'job_file_mode')
        common.require([info.st_dev, info.st_ino] == original, 'job_file_replaced')
        return source.read()


def compare(raw, expected):
    expected_shape(expected)
    common.require(common.digest(raw) == expected['sha256'], 'original_job_bytes_changed')
    record = record_shape(common.decode(raw))
    common.require(record == expected['record'], 'expected_job_mismatch')
    return record


def read_current():
    # Called independently in parent and actual child. The provider must bind
    # these expectations from accepted job/allocation custody, not job.json,
    # scope.json, a parent argument, CLI value or ordinary process environment.
    expected = approval.expected_job()  # Still an unconditional refusal.
    expected_shape(expected)
    principal = expected['record']['principal']
    common.require(principal == dict(uid=os.geteuid(), gid=os.getegid()), 'job_reader_principal')
    with uid_directory(BASE / str(os.geteuid()), os.getegid(), expected['uid_directory']) as fd:
        raw = file_bytes(fd, os.getegid(), expected['record_file'])
        record = compare(raw, expected)
    return copy.deepcopy(record['job'])


def ledger(p, name):
    return common.decode(common.protected_bytes(p['ledger'] / (name + '.json')))


def check_allocation(context, p):
    base = layout.paths(context)
    common.require(all(p[key] == value for key, value in base.items()), 'job_allocation_path_changed')
    layout.check_ledger(base, context)


def intent(context, p):
    check_allocation(context, p)
    value = ledger(p, 'job-intent')
    record_shape(value['record'])
    common.require(value['record']['job'] == context['job']
                   and value['record']['allocation'] == context['allocation']
                   and value['record']['principal'] == dict(uid=context['uid'], gid=context['gid'])
                   and value['uid_directory'] == ledger(p, 'directories')['uidroot']
                   and value['sha256'] == common.digest(common.encoded(value['record'])),
                   'job_intent_changed')
    return value


def publish(context, p):
    # No job/context writer is implemented. This is the proposed mechanics
    # after independent approved context, never a caller-data staging route.
    record = approval.job_record(context)  # Refuses until exact authority exists.
    record_shape(record)
    check_allocation(context, p)
    common.require(record['job'] == context['job'] and record['allocation'] == context['allocation']
                   and record['principal'] == dict(uid=context['uid'], gid=context['gid']),
                   'job_context_mismatch')
    original = ledger(p, 'directories')['uidroot']
    raw = common.encoded(record)
    with uid_directory(p['uidroot'], context['gid'], original) as fd:
        layout.event(p, 'job-intent', dict(record=record, uid_directory=original, sha256=common.digest(raw)))
        leaf = os.open('job.json', os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o440, dir_fd=fd)
        with os.fdopen(leaf, 'wb') as target:
            os.fchown(target.fileno(), 0, context['gid']); os.fchmod(target.fileno(), 0o440)
            info = os.fstat(target.fileno()); allocated = [info.st_dev, info.st_ino]
            # Record ownership before data writes; a crash before this record
            # leaves an unknown file which cleanup must preserve, never adopt.
            layout.event(p, 'job-created', dict(record_file=allocated))
            target.write(raw); target.flush(); os.fsync(target.fileno())
        os.fsync(fd)
        common.require(file_bytes(fd, context['gid'], allocated) == raw, 'job_publication_readback')
        layout.event(p, 'job-published', dict(record=record, uid_directory=original,
                                             record_file=allocated, sha256=common.digest(raw)))


@contextmanager
def allocated(context, p):
    original = intent(context, p)
    expected = ledger(p, 'job-published')
    expected_shape(expected)
    common.require(all(expected[k] == original[k] for k in ('record', 'uid_directory', 'sha256'))
                   and expected['record_file'] == ledger(p, 'job-created')['record_file'],
                   'job_publication_changed')
    with uid_directory(p['uidroot'], context['gid'], expected['uid_directory']) as fd:
        compare(file_bytes(fd, context['gid'], expected['record_file']), expected)
        yield expected


def removal_publication(p, intended, created):
    try: published = ledger(p, 'job-published')
    except FileNotFoundError: return None
    expected_shape(published)
    common.require(published == dict(intended, record_file=created['record_file']),
                   'job_publication_changed')
    return published


def reconcile_removed(prior, intended, created, published):
    validator.fields(prior, ('state', 'uid_directory', 'record_file',
                             'observed_sha256', 'observed_bytes'))
    common.require(prior['uid_directory'] == intended['uid_directory']
                   and prior['record_file'] == created['record_file'], 'job_absence_unattributed')
    raw = common.encoded(intended['record'])
    length = prior['observed_bytes']
    common.require(type(length) is int and 0 <= length <= len(raw), 'job_removal_length')
    validator.sha(prior['observed_sha256'])
    if prior['state'] == 'published':
        common.require(published is not None and length == len(raw)
                       and prior['observed_sha256'] == published['sha256'] == intended['sha256'],
                       'job_removed_publication_mismatch')
    else:
        common.require(prior['state'] == 'partial' and published is None,
                       'job_removed_state_mismatch')
        common.require(common.digest(raw[:length]) == prior['observed_sha256'],
                       'job_removed_prefix_mismatch')


def removal_check(context, p):
    """Read-only complete/known-partial attribution, before ANY path removal.

    Stop and custody are separate prerequisites at the teardown call site.
    No intent+no file is the pre-publication case. A present file without its
    original creation receipt is ambiguous even if its bytes happen to match.
    """
    check_allocation(context, p)
    original = ledger(p, 'directories')['uidroot']
    with uid_directory(p['uidroot'], context['gid'], original) as fd:
        try: ledger(p, 'job-intent')
        except FileNotFoundError:
            common.require(not os.path.lexists(p['uidroot'] / 'job.json'), 'job_without_intent')
            common.require(not any(os.path.lexists(p['ledger'] / (name + '.json')) for name in
                                   ('job-created', 'job-published', 'job-removal')), 'job_custody_incomplete')
            return dict(state='absent', uid_directory=original)
        value = intent(context, p)
        try: created = ledger(p, 'job-created')
        except FileNotFoundError:
            common.require(not os.path.lexists(p['uidroot'] / 'job.json'), 'job_creation_unattributed')
            common.require(not any(os.path.lexists(p['ledger'] / (name + '.json')) for name in
                                   ('job-published', 'job-removal')), 'job_custody_incomplete')
            return dict(state='absent', uid_directory=original)
        # Reconcile even on absent-file recovery; current path absence cannot
        # excuse missing/contradictory publication or original intended bytes.
        published = removal_publication(p, value, created)
        try: raw = file_bytes(fd, context['gid'], created['record_file'])
        except FileNotFoundError:
            # Only a durable, previously verified removal intent can account for
            # unlink success followed by interrupted directory sync.
            prior = ledger(p, 'job-removal')
            reconcile_removed(prior, value, created, published)
            return dict(state='removed', uid_directory=original, prior=prior)
        expected_raw = common.encoded(value['record'])
        if published is None:
            common.require(expected_raw.startswith(raw), 'job_partial_bytes_changed')
            state = 'partial'
        else:
            compare(raw, published); state = 'published'
        return dict(state=state, uid_directory=original, record_file=created['record_file'],
                    observed_sha256=common.digest(raw), observed_bytes=len(raw))


def remove(context, p, checked):
    # Called only after existing stop/removal admission and durable private
    # custody. Recheck exact attributed bytes on the held original directory.
    common.require(removal_check(context, p) == checked, 'job_removal_changed')
    with uid_directory(p['uidroot'], context['gid'], checked['uid_directory']) as fd:
        if checked['state'] in ('partial', 'published'):
            raw = file_bytes(fd, context['gid'], checked['record_file'])
            common.require(common.digest(raw) == checked['observed_sha256'], 'job_removal_changed')
            try: prior = ledger(p, 'job-removal')
            except FileNotFoundError: layout.event(p, 'job-removal', checked)
            else: common.require(prior == checked, 'job_removal_intent_changed')
            os.unlink('job.json', dir_fd=fd)
        os.fsync(fd)
    common.require(not os.path.lexists(p['uidroot'] / 'job.json'), 'job_removal_incomplete')
