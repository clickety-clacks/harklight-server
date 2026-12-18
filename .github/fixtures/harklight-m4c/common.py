"""Detached fixture mechanics. No effects at import; no product dependency."""
import hashlib
from contextlib import contextmanager
import json
import os
from pathlib import Path
import stat
import subprocess


def require(ok, error):
    if not ok:
        raise RuntimeError(error)


def encoded(value):
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode()


def digest(value):
    return hashlib.sha256(value).hexdigest()


def object_pairs(rows):
    value = {}
    for key, item in rows:
        require(key not in value, 'duplicate_json_key')
        value[key] = item
    return value


def decode(raw):
    return json.loads(raw, object_pairs_hook=object_pairs)


def protected_bytes(path, *, locator_gid=None):
    """Open protected ancestry without following aliases; never repair modes.

    Actual ACL/namespace/delegation separation is an independent admission proof.
    This metadata check alone cannot authenticate the CI job.
    """
    path = Path(path)
    require(path.is_absolute() and '..' not in path.parts, 'protected_path')
    descriptor = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for index, component in enumerate(path.parts[1:-1], start=1):
            child = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                            dir_fd=descriptor)
            os.close(descriptor); descriptor = child
            info = os.fstat(descriptor)
            require(info.st_uid == 0 and not info.st_mode & 0o022, 'protected_ancestor')
            # Only the private UID and work-key directories have the fixture
            # group/exact 0550 contract. Shared ancestors and root ledger differ.
            if locator_gid is not None and index >= len(path.parts) - 3:
                require(info.st_gid == locator_gid and stat.S_IMODE(info.st_mode) == 0o550,
                        'protected_locator_directory')
        child = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=descriptor)
        with os.fdopen(child, 'rb') as source:
            info = os.fstat(source.fileno())
            require(stat.S_ISREG(info.st_mode) and info.st_uid == 0
                    and stat.S_IMODE(info.st_mode) in (0o400, 0o440), 'protected_file')
            if locator_gid is not None:
                require(info.st_gid == locator_gid and stat.S_IMODE(info.st_mode) == 0o440,
                        'protected_locator_file')
            raw = source.read()
        return raw
    finally:
        os.close(descriptor)


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


@contextmanager
def allocated_locator(path, gid, identities):
    """Hold the original private key directory for reads and retry publication.

    identities is the trusted ledger's UID/key device+inode pair, not metadata
    inferred from the current pathname. Shared ancestry keeps its prior rules.
    """
    path = Path(path)
    require(path.is_absolute() and '..' not in path.parts, 'protected_path')
    descriptor = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for index, component in enumerate(path.parts[1:], start=1):
            child = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                            dir_fd=descriptor)
            os.close(descriptor); descriptor = child
            info = os.fstat(descriptor)
            require(info.st_uid == 0 and not info.st_mode & 0o022, 'protected_ancestor')
            if index >= len(path.parts) - 2:
                role = 'uidroot' if index == len(path.parts) - 2 else 'protected'
                require(info.st_gid == gid and stat.S_IMODE(info.st_mode) == 0o550,
                        'protected_locator_directory')
                require([info.st_dev, info.st_ino] == identities[role],
                        'allocated_locator_changed')
        yield descriptor
    finally:
        os.close(descriptor)


def locator_file(directory_fd, name, gid):
    require(name in ('scope.json', 'retry.json'), 'locator_leaf')
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory_fd)
    with os.fdopen(fd, 'rb') as source:
        info = os.fstat(source.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_gid == gid
                and stat.S_IMODE(info.st_mode) == 0o440, 'protected_locator_file')
        return source.read()


def publish_new(path, value, gid, mode=0o440, *, directory_fd=None):
    """Root-only initial publication. Existing bytes are never overwritten."""
    require(os.geteuid() == 0, 'trusted_writer_required')
    path = Path(path); raw = encoded(value)
    if directory_fd is not None:
        require(str(path) == path.name and path.name not in ('.', '..'), 'publication_leaf')
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode,
                 dir_fd=directory_fd)
    with os.fdopen(fd, 'wb') as target:
        os.fchown(target.fileno(), 0, gid); os.fchmod(target.fileno(), mode)
        target.write(raw); target.flush(); os.fsync(target.fileno())
    if directory_fd is None:
        sync_directory(path.parent)
    else:
        os.fsync(directory_fd)


def call(argv, timeout=30):
    # Raw outputs remain in the calling process; no argv/password dump.
    result = subprocess.run(argv, capture_output=True, timeout=timeout, check=False,
                            env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LANG': 'C'})
    require(result.returncode == 0, 'fixture_command_failed')
    return result.stdout.decode()


def properties(unit):
    fields = ('Id', 'ActiveState', 'MainPID', 'InvocationID', 'ControlGroup',
              'FragmentPath', 'DropInPaths', 'NetworkNamespacePath')
    output = call(['systemctl', 'show', unit, '--property=' + ','.join(fields)])
    result = {}
    for row in output.splitlines():
        key, value = row.split('=', 1)
        require(key not in result, 'manager_duplicate_property'); result[key] = value
    require(set(result) == set(fields), 'manager_missing_property')
    return result


def process(pid):
    root = Path('/proc') / str(pid)
    raw = (root / 'stat').read_text()
    # comm may contain spaces or parentheses; fields after final ')' start at 3.
    start = raw.rsplit(')', 1)[1].split()[19]
    status = (root / 'status').read_text().splitlines()
    fields = dict(row.split(':', 1) for row in status if ':' in row)
    return dict(pid=pid, start_ticks=start, netns=os.stat(root / 'ns/net').st_ino,
                mountns=os.stat(root / 'ns/mnt').st_ino,
                uid=fields['Uid'].split(), gid=fields['Gid'].split(),
                groups=fields['Groups'].split(), capabilities=fields['CapEff'].strip(),
                cgroup=(root / 'cgroup').read_text().splitlines(),
                executable=os.readlink(root / 'exe'))


def group_pids(group):
    require(group.startswith('/') and '..' not in Path(group).parts, 'cgroup_path')
    root = Path('/sys/fs/cgroup' + group)
    if not root.exists():
        return []
    found = set()
    for directory, _, _ in os.walk(root, onerror=lambda error: (_ for _ in ()).throw(error)):
        found.update(int(pid) for pid in (Path(directory) / 'cgroup.procs').read_text().split())
    return sorted(found)
