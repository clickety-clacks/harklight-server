"""Detached independent consumer; no product wiring or live authority source."""
import copy
import os
from pathlib import Path

import approval
import common
import job_binding
import scope_descriptor as validator

BASE = Path('/run/harklight-m4c-inputs/by-uid')


def location(work, plan):
    work = Path(work)
    common.require(work.is_absolute() and str(work) == str(work.resolve(strict=True))
                   and str(work) == plan['work'] == plan['physical_work'], 'reader_work')
    common.require(os.geteuid() == plan['binding']['setup']['uid']
                   and os.getegid() == plan['binding']['setup']['gid'], 'reader_setup_identity')
    key = common.digest(str(work).encode('utf-8'))
    return BASE / str(os.geteuid()) / key


def verify_references(value):
    # Pin hashing includes client/trust/verifier refs in each consumer. Product
    # material alias/mode semantics stay in the unchanged connected inspector.
    if type(value) is dict:
        if set(value) == {'path', 'sha256'}:
            common.require(common.digest(Path(value['path']).read_bytes()) == value['sha256'],
                           'reader_reference_changed')
        else:
            for item in value.values(): verify_references(item)
    elif type(value) is list:
        for item in value: verify_references(item)


def read_scope(work, plan, inspected_binding):
    # No caller job object authenticates itself. This source remains unbound.
    job = job_binding.read_current()
    expected = copy.deepcopy(inspected_binding)
    common.require(expected['job'] == job, 'reader_job_mismatch')
    common.require(expected['principal'] == dict(uid=os.geteuid(), gid=os.getegid()),
                   'reader_principal')
    common.require(expected['product']['plan_sha256'] == common.digest(validator.encoded(plan))
                   and expected['product']['policy_sha256'] == plan['listener_policy_sha256'],
                   'reader_plan_binding')
    path = location(work, plan) / 'scope.json'
    raw = common.protected_bytes(path, locator_gid=os.getegid()); envelope = common.decode(raw)
    value = validator.validate_scope(envelope, expected)
    common.require(expected['location']['work'] == str(work)
                   and expected['location']['operation_id'] == plan['binding']['migration']['backup']['operation_id'],
                   'reader_operation')
    common.require(value['boot'] == Path('/proc/sys/kernel/random/boot_id').read_text().strip()
                   and value['netns'] == os.stat('/proc/self/ns/net').st_ino, 'reader_correspondence')
    verify_references(envelope['descriptor'])
    common.require(common.protected_bytes(path, locator_gid=os.getegid()) == raw, 'reader_scope_changed')
    common.require(job_binding.read_current() == job, 'reader_job_changed')
    return value


def parent_prior(work, plan, inspected_binding, attributed_intents):
    # Caller must already have performed connected inspection and actual owned
    # inactive/empty manager checks. This adapter never probes or repairs them.
    scope = read_scope(work, plan, inspected_binding)
    path = location(work, plan) / 'retry.json'
    try:
        raw = common.protected_bytes(path, locator_gid=os.getegid())
    except FileNotFoundError:
        instruction = None
    else:
        instruction = common.decode(raw)
        common.require(type(instruction) is dict, 'retry_instruction_object_required')
    latest = attributed_intents[-1]['id'] if attributed_intents else None
    prior = validator.authorized_prior(instruction, scope['identity'], inspected_binding, latest)
    return prior

# No CLI or installer imports. Child uses read_scope, never parent_prior.
