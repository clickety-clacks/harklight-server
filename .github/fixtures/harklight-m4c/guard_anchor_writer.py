"""Detached, UNEXECUTED local capture seam. No scheduler or trusted delivery.

Borrowed descriptors must be the original creation descriptors supplied through
separately authorized custody. This module cannot establish that provenance.
Returned dictionaries are local observations, never authenticated_inputs.
"""
import os
from pathlib import Path
import stat

import common
import guard_receipt_reader as reader


def identity(info):
    return info.st_dev, info.st_ino


def ledger_shape(anchor):
    reader.fields(anchor, ('path', 'device', 'inode'))
    reader.number(anchor['device'])
    reader.number(anchor['inode'], positive=True)
    common.require(type(anchor['path']) is str, 'capture_ledger_path')
    path = Path(anchor['path'])
    common.require(path.is_absolute() and str(path) == anchor['path']
                   and '..' not in path.parts and path.name != '', 'capture_ledger_path')
    return path


def verify_original_ledger(ledger_fd, parent_fd, anchor):
    """Borrow both FDs; never reopen the ledger to infer original identity.

    The caller must hold the actual original parent of the derived path. The
    local helper checks its type/protection and the named entry through that FD;
    it does not authenticate a pathname or the caller's creation provenance.
    """
    path = ledger_shape(anchor)
    parent = os.fstat(parent_fd)
    common.require(stat.S_ISDIR(parent.st_mode) and parent.st_uid == 0
                   and not parent.st_mode & 0o022, 'capture_parent_mode')
    original = os.fstat(ledger_fd)
    common.require(stat.S_ISDIR(original.st_mode)
                   and original.st_uid == original.st_gid == 0
                   and stat.S_IMODE(original.st_mode) == 0o700, 'capture_ledger_mode')
    expected = anchor['device'], anchor['inode']
    common.require(identity(original) == expected, 'capture_ledger_replaced')
    named = os.stat(path.name, dir_fd=parent_fd, follow_symlinks=False)
    common.require(stat.S_ISDIR(named.st_mode) and identity(named) == expected,
                   'capture_ledger_entry_replaced')


def capture_original_ledger(created_ledger_fd, original_parent_fd, derived_path):
    """Capture only from caller-held original creation descriptors.

    Caller retains ownership of both descriptors on success and failure. A
    failure yields no capture and grants no adoption/resync/re-entry authority.
    """
    common.require(os.geteuid() == 0, 'root_required')
    info = os.fstat(created_ledger_fd)
    anchor = {'path': derived_path, 'device': info.st_dev, 'inode': info.st_ino}
    verify_original_ledger(created_ledger_fd, original_parent_fd, anchor)
    os.fsync(created_ledger_fd)
    os.fsync(original_parent_fd)
    verify_original_ledger(created_ledger_fd, original_parent_fd, anchor)
    return anchor


def verify_original_leaf(fd, ledger_fd, leaf, original, expected_size):
    info = os.fstat(fd)
    common.require(stat.S_ISREG(info.st_mode) and info.st_uid == info.st_gid == 0
                   and stat.S_IMODE(info.st_mode) == 0o400, 'capture_record_mode')
    common.require(identity(info) == original, 'capture_record_replaced')
    common.require(info.st_size == expected_size, 'capture_record_size')
    named = os.stat(leaf, dir_fd=ledger_fd, follow_symlinks=False)
    common.require(stat.S_ISREG(named.st_mode) and identity(named) == original,
                   'capture_record_entry_replaced')
    return info


def publish_record_and_capture(held_original_ledger_fd, original_ledger, leaf,
                               independently_expected_canonical_bytes, *,
                               original_parent_fd):
    """Exclusive publication, raw-FD write/sync/readback, then directory sync.

    Narrow interface refinement from Notice621: borrow original_parent_fd too,
    to refuse replacement of the original ledger's named directory entry.
    Only the exclusive leaf FD is owned here. No fdopen ownership transfer and
    no buffering. Every post-open exit closes it once; close failure also
    prevents return. EEXIST, partial writes/syncs and replacement leave state
    untouched for authorized reconciliation, never overwrite/unlink/adoption.
    """
    common.require(os.geteuid() == 0, 'root_required')
    common.require(leaf in ('allocation.json', 'guard.json'), 'capture_record_leaf')
    raw = independently_expected_canonical_bytes
    common.require(type(raw) is bytes, 'capture_expected_bytes')
    reader.strict_record(raw)  # Canonical object bytes, not data learned from disk.
    verify_original_ledger(held_original_ledger_fd, original_parent_fd, original_ledger)
    fd = os.open(leaf, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_NONBLOCK,
                 0o400, dir_fd=held_original_ledger_fd)
    try:
        created = os.fstat(fd)
        common.require(stat.S_ISREG(created.st_mode) and created.st_size == 0,
                       'capture_new_regular_empty_leaf')
        original = identity(created)
        os.fchown(fd, 0, 0)
        os.fchmod(fd, 0o400)
        offset = 0
        while offset < len(raw):
            count = os.write(fd, raw[offset:])
            common.require(type(count) is int and 0 < count <= len(raw) - offset,
                           'capture_write_progress')
            offset += count
        os.fsync(fd)
        info = verify_original_leaf(fd, held_original_ledger_fd, leaf, original, len(raw))
        os.lseek(fd, 0, os.SEEK_SET)
        chunks = []
        remaining = len(raw) + 1
        while remaining:
            chunk = os.read(fd, remaining)
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        observed = b''.join(chunks)
        common.require(observed == raw, 'capture_record_readback')
        verify_original_leaf(fd, held_original_ledger_fd, leaf, original, len(raw))
        verify_original_ledger(held_original_ledger_fd, original_parent_fd, original_ledger)
        os.fsync(held_original_ledger_fd)
        verify_original_leaf(fd, held_original_ledger_fd, leaf, original, len(raw))
        verify_original_ledger(held_original_ledger_fd, original_parent_fd, original_ledger)
        captured = {'device': info.st_dev, 'inode': info.st_ino, 'size': len(raw),
                    'sha256': common.digest(observed)}
    finally:
        os.close(fd)
    return captured


def assemble_local_capture(allocation, ledger, allocation_record, guard_record):
    """Assemble plain local data after BOTH successful publications.

    No authenticated delivery, acceptance acknowledgement or effects follow.
    A lost result/handoff is not recoverable by adopting current files here.
    The reader's authenticated_inputs remains unconditionally refusing.
    """
    captured = {'allocation': allocation, 'ledger': ledger,
                'records': {'allocation': allocation_record, 'guard': guard_record}}
    reader.validate_expected(captured)
    # Copy the checked values; retaining caller dictionaries is not custody.
    return reader.strict_record(common.encoded(captured))


# No CLI, call sites, schedule, trusted writer, provider or delivery implementation.
