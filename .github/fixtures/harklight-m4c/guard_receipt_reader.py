"""Detached unexecuted original guard reader. No provider or product wiring.

Expected anchors must arrive independently from authenticated original writer
custody. Current pathname/receipt/handback agreement cannot supply them.
"""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import stat

import common
import layout
import fixture_guard_contract as guard


def authenticated_inputs():
    # Still missing: exact writer anchor publication/custody and independent
    # reader delivery, approved allocation/recipe and actual clock observation.
    # Neither environment, argv, current ledger nor handback supplies authority.
    raise RuntimeError('original_guard_writer_anchor_and_reader_authority_unbound')


def fields(value, names):
    common.require(type(value) is dict and set(value) == set(names), 'guard_reader_shape')


def number(value, *, positive=False):
    common.require(type(value) is int and value >= (1 if positive else 0), 'guard_reader_integer')


def anchor(value):
    fields(value, ('device', 'inode', 'size', 'sha256'))
    number(value['device']); number(value['inode'], positive=True); number(value['size'], positive=True)
    guard.digest(value['sha256'])


def validate_expected(expected):
    fields(expected, ('allocation', 'ledger', 'records'))
    allocation = expected['allocation']
    fields(allocation, ('context', 'paths', 'intent_sha256'))
    p = layout.paths(allocation['context'])
    common.require(allocation['paths'] == {k: str(v) for k, v in p.items()}, 'guard_reader_paths')
    raw = common.encoded({k: allocation[k] for k in ('context', 'paths')})
    common.require(allocation['intent_sha256'] == common.digest(raw), 'guard_reader_allocation_digest')
    fields(expected['ledger'], ('path', 'device', 'inode'))
    common.require(expected['ledger']['path'] == str(p['ledger']), 'guard_reader_ledger_path')
    number(expected['ledger']['device']); number(expected['ledger']['inode'], positive=True)
    fields(expected['records'], ('allocation', 'guard'))
    for value in expected['records'].values(): anchor(value)
    common.require(expected['records']['allocation']['sha256'] == common.digest(raw)
                   and expected['records']['allocation']['size'] == len(raw), 'guard_reader_allocation_anchor')
    return p


@contextmanager
def held_ledger(expected):
    """Same protected ancestry rules, then hold the ORIGINAL root ledger FD.

    No alias following or mode repair; descendants are opened relative to this
    FD, not resolved again through a possibly replaced ledger pathname.
    """
    path = Path(expected['ledger']['path'])
    common.require(path.is_absolute() and '..' not in path.parts, 'guard_reader_path')
    fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in path.parts[1:]:
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd); fd = child
            info = os.fstat(fd)
            common.require(info.st_uid == 0 and not info.st_mode & 0o022, 'protected_ancestor')
        info = os.fstat(fd)
        common.require(stat.S_ISDIR(info.st_mode) and info.st_uid == info.st_gid == 0
                       and stat.S_IMODE(info.st_mode) == 0o700, 'guard_reader_ledger_mode')
        common.require((info.st_dev, info.st_ino) ==
                       (expected['ledger']['device'], expected['ledger']['inode']), 'guard_reader_ledger_replaced')
        yield fd
    finally:
        os.close(fd)


def read_record(fd, name, expected):
    common.require(name in ('allocation.json', 'guard.json'), 'guard_reader_leaf')
    child = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    try:
        # Refuse nonregular leaves before constructing a buffered reader. In
        # particular, no FIFO writer is needed for this nonblocking type check.
        info = os.fstat(child)
        common.require(stat.S_ISREG(info.st_mode) and info.st_uid == info.st_gid == 0
                       and stat.S_IMODE(info.st_mode) == 0o400, 'guard_reader_record_mode')
        common.require((info.st_dev, info.st_ino) == (expected['device'], expected['inode']),
                       'guard_reader_record_replaced')
        common.require(info.st_size == expected['size'], 'guard_reader_record_size')
        source = os.fdopen(child, 'rb')
        child = None  # Successful fdopen owns the descriptor from this point.
        with source:
            raw = source.read(expected['size'] + 1)
            common.require(len(raw) == expected['size'] and common.digest(raw) == expected['sha256'],
                           'guard_reader_record_changed')
    finally:
        if child is not None:
            os.close(child)
    return raw


def strict_record(raw):
    def nonfinite(value):
        raise ValueError('guard_reader_nonfinite_json')
    value = json.loads(raw.decode('utf-8'), object_pairs_hook=common.object_pairs, parse_constant=nonfinite)
    common.require(type(value) is dict and common.encoded(value) == raw, 'guard_reader_record_encoding')
    return value


def read_original_receipt(expected, plan, arm_observation, checked_time, observed_now):
    """Internal adapter seam; all expectation/clock arguments need real authority.

    No absent/partial record repair, scheduling, clock reset, rearm, write or
    stop. Exceptions preserve original state and require exact reconciliation.
    The authenticated size is original byte length, not a guessed size limit.
    """
    validate_expected(expected)
    reconstructed = guard.verify_armed(plan, expected['allocation'], arm_observation, checked_time)
    fields(observed_now, ('boot', 'monotonic_us'))
    number(observed_now['monotonic_us'])
    common.require(observed_now['boot'] == reconstructed['boot']
                   and observed_now['monotonic_us'] >= reconstructed['checked_at_us'], 'guard_reader_clock')
    with held_ledger(expected) as fd:
        allocation_raw = read_record(fd, 'allocation.json', expected['records']['allocation'])
        receipt_raw = read_record(fd, 'guard.json', expected['records']['guard'])
        allocation = strict_record(allocation_raw)
        receipt = strict_record(receipt_raw)
        common.require(allocation == {k: expected['allocation'][k] for k in ('context', 'paths')},
                       'guard_reader_allocation_changed')
        # Byte comparison preserves JSON types (90.0 and 90 are not the
        # same receipt), unlike Python numeric equality between decoded maps.
        common.require(receipt_raw == common.encoded(reconstructed), 'guard_reader_original_receipt_mismatch')
    # This is the independent original receipt for verify_handback's required
    # argument. It is not learned from the handback, which is never accepted here.
    return receipt


def read_from_authority():
    inputs = authenticated_inputs()  # Unconditional refusal before filesystem I/O.
    fields(inputs, ('expected', 'plan', 'arm_observation', 'checked_time', 'observed_now'))
    return read_original_receipt(**inputs)

# No entrypoint, imports by accepted source, writer, timer or cleanup adapter.
