"""Detached pure fixture-guard receipt proposal; UNEXECUTED and unwired.

Arguments must come from independently authenticated job/clock/platform/custody
adapters. This module does not supply any such source, schedule anything, stop
anything, observe a host or confer authority on caller-provided JSON.
"""
import hashlib
import json

RESOURCE_ROLES = frozenset(('candidate', 'postgres', 'client', 'wrappers', 'user_manager',
                            'runtime_directory', 'workload_cgroups', 'namespace', 'private_inputs', 'account'))
PRESERVABLE_ROLES = frozenset(('namespace', 'private_inputs', 'account'))
ABSENCE_ROLES = frozenset(('runtime_directory', 'workload_cgroups'))

def require(value, reason):
    if not value: raise ValueError(reason)


def encoded(value):
    # Established canonical JSON encoding; no product format changes.
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode()


def sha(value):
    return hashlib.sha256(encoded(value)).hexdigest()


def fields(value, names):
    require(type(value) is dict and set(value) == set(names), 'guard_shape')


def text(value):
    require(type(value) is str and bool(value), 'guard_text')


def digest(value):
    require(type(value) is str and len(value) == 64
            and all(c in '0123456789abcdef' for c in value), 'guard_digest')


def instant(value):
    require(type(value) is int and value >= 0, 'guard_monotonic_instant')


def validate_plan(plan, expected_allocation):
    """No default budgets, unit names, operator or authority from a product plan.

    expected_allocation is the existing trusted allocation.json contents and
    byte digest, independently read by the eventual adapter. It is not inferred
    from this plan or from ordinary fixture state. Numeric instants are all on
    one observed boot's monotonic clock, in microseconds.
    """
    fields(plan, ('version', 'allocation', 'boot', 'recipe', 'schedule', 'limits', 'timer', 'worker'))
    require(type(plan['version']) is int and plan['version'] == 1, 'guard_version')
    fields(plan['allocation'], ('context', 'paths', 'intent_sha256'))
    digest(plan['allocation']['intent_sha256'])
    require(type(plan['allocation']['context']) is dict and type(plan['allocation']['paths']) is dict,
            'guard_allocation_shape')
    require(plan['allocation']['intent_sha256'] == sha({key: plan['allocation'][key]
            for key in ('context', 'paths')}), 'guard_intent_digest_mismatch')
    require(plan['allocation'] == expected_allocation, 'guard_allocation_mismatch')
    text(plan['boot'])
    fields(plan['recipe'], ('operator', 'scheduler_sha256', 'worker_sha256',
                            'stop_adapter_sha256', 'observer_sha256'))
    text(plan['recipe']['operator'])
    for key in ('scheduler_sha256', 'worker_sha256', 'stop_adapter_sha256', 'observer_sha256'):
        digest(plan['recipe'][key])
    fields(plan['schedule'], ('arm_by_us', 'fire_at_us', 'stop_by_us', 'job_ends_us'))
    for value in plan['schedule'].values(): instant(value)
    arm, fire, stop, end = (plan['schedule'][key] for key in
                            ('arm_by_us', 'fire_at_us', 'stop_by_us', 'job_ends_us'))
    require(arm < fire < stop < end, 'guard_deadline_order')
    fields(plan['limits'], ('worker_runtime_us', 'stop_call_us'))
    runtime, stop_call = plan['limits']['worker_runtime_us'], plan['limits']['stop_call_us']
    require(type(runtime) is int and type(stop_call) is int
            and 0 < stop_call <= runtime <= stop - fire, 'guard_budget')
    # Actual supported timer/service identifiers are exact approved recipe
    # inputs. No default platform implementation is guessed by this module.
    text(plan['timer']); text(plan['worker'])
    require(plan['timer'] != plan['worker'], 'guard_control_identity')


def verify_armed(plan, expected_allocation, observed, now):
    validate_plan(plan, expected_allocation)
    fields(now, ('boot', 'monotonic_us')); instant(now['monotonic_us'])
    fields(observed, ('plan_sha256', 'boot', 'observed_us', 'timer', 'worker', 'recipe_sha256',
                      'fire_at_us', 'limits', 'independence', 'state', 'control_identity'))
    instant(observed['observed_us'])
    require(observed['plan_sha256'] == sha(plan) and observed['recipe_sha256'] == sha(plan['recipe']),
            'guard_recipe_mismatch')
    require(observed['boot'] == now['boot'] == plan['boot'], 'guard_clock_boot_mismatch')
    require(observed['timer'] == plan['timer'] and observed['worker'] == plan['worker'],
            'guard_target_mismatch')
    require(observed['fire_at_us'] == plan['schedule']['fire_at_us']
            and observed['limits'] == plan['limits'], 'guard_effective_deadline_mismatch')
    # These are normalized observation obligations, not self-attested booleans
    # usable as authority. Exact platform raw readback/translator is unresolved.
    require(observed['independence'] == dict(manager='system', effective_uid=0,
            outside_fixture_control=True, outside_workload_lifetime=True), 'guard_not_independent')
    require(observed['state'] == 'armed'
            and observed['observed_us'] <= now['monotonic_us'] <= plan['schedule']['arm_by_us'],
            'guard_not_armed_before_effects')
    require(type(observed['control_identity']) is dict and bool(observed['control_identity']),
            'guard_control_unattributed')
    return dict(plan_sha256=sha(plan), allocation_sha256=sha(expected_allocation),
                arm_sha256=sha(observed), boot=now['boot'], armed_at_us=observed['observed_us'],
                checked_at_us=now['monotonic_us'],
                control_identity=observed['control_identity'])


def assess_stop(plan, armed, outcome, attributed):
    """Classify exact fixture stop evidence, not product stop/restore success.

    attributed is an independently reconciled root-ledger resource inventory.
    Resource identity must include the existing PID/start/cgroup, unit invocation,
    socket/listener, or original backing appropriate to that resource. Unknown
    mutation windows are marked ambiguous, never inferred as never-created.
    """
    fields(armed, ('plan_sha256', 'allocation_sha256', 'arm_sha256', 'boot',
                   'armed_at_us', 'checked_at_us', 'control_identity'))
    instant(armed['armed_at_us']); instant(armed['checked_at_us'])
    require(armed['boot'] == plan['boot']
            and armed['armed_at_us'] <= armed['checked_at_us'] <= plan['schedule']['arm_by_us'],
            'guard_checked_clock')
    fields(outcome, ('plan_sha256', 'arm_sha256', 'allocation_sha256', 'guard_receipt_sha256', 'boot', 'mode', 'worker_identity',
                     'started_us', 'finished_us', 'terminal', 'resources', 'private_evidence_sha256'))
    require(outcome['plan_sha256'] == armed['plan_sha256'] == sha(plan)
            and outcome['arm_sha256'] == armed['arm_sha256']
            and outcome['guard_receipt_sha256'] == sha(armed)
            and outcome['allocation_sha256'] == armed['allocation_sha256'] == sha(plan['allocation']),
            'guard_stop_binding_mismatch')
    require(outcome['boot'] == plan['boot'], 'guard_clock_boot_mismatch')
    require(outcome['mode'] in ('normal-reconciliation', 'deadline-fired'), 'guard_stop_mode')
    for key in ('started_us', 'finished_us'): instant(outcome[key])
    require(armed['checked_at_us'] <= outcome['started_us'] <= outcome['finished_us'], 'guard_stop_clock_order')
    if outcome['mode'] == 'deadline-fired':
        require(outcome['started_us'] >= plan['schedule']['fire_at_us'], 'guard_early_fire')
        worker = outcome['worker_identity']
        fields(worker, ('unit', 'invocation_id', 'pid', 'start_ticks', 'cgroup', 'source_sha256'))
        require(worker['unit'] == plan['worker'] and worker['source_sha256'] == plan['recipe']['worker_sha256'],
                'guard_worker_mismatch')
        for key in ('invocation_id', 'start_ticks', 'cgroup'): text(worker[key])
        require(type(worker['pid']) is int and worker['pid'] > 0, 'guard_worker_identity')
    else:
        require(outcome['worker_identity'] is None, 'guard_unexpected_fire')
    require(outcome['terminal'] in ('completed', 'refused', 'failed', 'timed-out', 'unknown'),
            'guard_stop_terminal')
    digest(outcome['private_evidence_sha256'])
    require(type(attributed) is dict and set(attributed) == RESOURCE_ROLES
            and type(outcome['resources']) is dict and set(outcome['resources']) == set(attributed),
            'guard_resource_inventory')
    complete = (outcome['terminal'] == 'completed' and outcome['finished_us'] <= plan['schedule']['stop_by_us']
                and outcome['finished_us'] - outcome['started_us'] <= plan['limits']['worker_runtime_us'])
    for name, expected in attributed.items():
        fields(expected, ('attribution', 'identity', 'required_observation'))
        require(expected['attribution'] in ('owned', 'never-created', 'ambiguous'), 'guard_attribution')
        require(type(expected['identity']) is dict and bool(expected['identity']), 'guard_resource_identity')
        allowed = (('absent', 'preserved') if name in PRESERVABLE_ROLES else
                   ('absent',) if name in ABSENCE_ROLES else ('stopped', 'absent'))
        require(expected['required_observation'] in allowed, 'guard_resource_requirement')
        actual = outcome['resources'][name]
        fields(actual, ('identity', 'observation'))
        require(actual['identity'] == expected['identity'], 'guard_foreign_resource')
        require(actual['observation'] in ('stopped', 'absent', 'preserved', 'unknown'), 'guard_resource_observation')
        if expected['attribution'] == 'ambiguous' or actual['observation'] != expected['required_observation']:
            complete = False
        if expected['attribution'] == 'never-created':
            require(expected['required_observation'] == 'absent', 'guard_creation_attribution')
    return dict(status='stopped' if complete else 'incomplete', mode=outcome['mode'],
                first_terminal=outcome['terminal'], outcome_sha256=sha(outcome),
                guard_receipt_sha256=sha(armed), checked_at_us=armed['checked_at_us'],
                product_stop_claim=False, restore_claim=False, custody_claim=False)


def verify_handback(plan, expected_allocation, arm_observation, arm_time,
                    outcome, attributed, custody, control, *, original_guard_receipt):
    # original_guard_receipt must be independently read from the original
    # pre-effect root guard record (stage.bootstrap's guard event), not derived
    # here from the offered history. The authenticated reader remains unbound.
    reconstructed = verify_armed(plan, expected_allocation, arm_observation, arm_time)
    require(reconstructed == original_guard_receipt, 'guard_original_receipt_mismatch')
    armed = original_guard_receipt
    stopped = assess_stop(plan, armed, outcome, attributed)
    require(stopped['status'] == 'stopped', 'guard_stop_incomplete')
    fields(custody, ('allocation_sha256', 'outcome_sha256', 'private_evidence_sha256', 'verified'))
    require(custody == dict(allocation_sha256=sha(expected_allocation), outcome_sha256=sha(outcome),
            private_evidence_sha256=outcome['private_evidence_sha256'], verified=True), 'guard_custody_missing')
    fields(control, ('plan_sha256', 'arm_sha256', 'control_identity', 'boot', 'observed_us',
                     'timer', 'worker', 'worker_identity', 'timer_inactive', 'worker_inactive', 'owned_cgroup_empty'))
    require(control['plan_sha256'] == sha(plan) and control['arm_sha256'] == armed['arm_sha256']
            and control['control_identity'] == armed['control_identity']
            and control['worker_identity'] == outcome['worker_identity']
            and control['timer'] == plan['timer'] and control['worker'] == plan['worker'],
            'guard_handback_control_mismatch')
    instant(control['observed_us'])
    require(control['boot'] == plan['boot'] and outcome['finished_us'] <= control['observed_us']
            < plan['schedule']['job_ends_us'], 'guard_handback_clock')
    require(control['timer_inactive'] is True and control['worker_inactive'] is True
            and control['owned_cgroup_empty'] is True, 'guard_still_live')
    return dict(allocation=expected_allocation['context']['allocation'], guard_handback=True,
                plan_sha256=sha(plan), arm_sha256=armed['arm_sha256'], outcome_sha256=sha(outcome),
                control_sha256=sha(control), guard_receipt_sha256=sha(armed),
                checked_at_us=armed['checked_at_us'], product_stop_claim=False, restore_claim=False)

# No command line entry, platform import, file I/O, scheduling or provider wiring.
