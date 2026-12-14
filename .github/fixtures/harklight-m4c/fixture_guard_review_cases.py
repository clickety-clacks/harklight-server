"""UNEXECUTED pure source cases. Synthetic values are NOT proposed job pins,
approved budgets, live observations or an authenticated allocation.
"""
import copy
import unittest

import fixture_guard_contract as guard


def fixture():
    allocation = dict(context=dict(allocation='a' * 16, uid=123, gid=456,
                      job={'synthetic': 'same-run'}), paths={'ledger': '/synthetic/ledger'},
                      intent_sha256='a' * 64)
    allocation['intent_sha256'] = guard.sha({key: allocation[key] for key in ('context', 'paths')})
    plan = dict(version=1, allocation=allocation, boot='synthetic-boot',
                recipe=dict(operator='synthetic-operator', scheduler_sha256='1' * 64,
                            worker_sha256='2' * 64, stop_adapter_sha256='3' * 64, observer_sha256='4' * 64),
                schedule=dict(arm_by_us=100, fire_at_us=200, stop_by_us=300, job_ends_us=400),
                limits=dict(worker_runtime_us=80, stop_call_us=20), timer='synthetic.timer', worker='synthetic.service')
    now = dict(boot=plan['boot'], monotonic_us=90)
    arm = dict(plan_sha256=guard.sha(plan), boot=plan['boot'], observed_us=80,
               timer=plan['timer'], worker=plan['worker'], recipe_sha256=guard.sha(plan['recipe']),
               fire_at_us=200, limits=copy.deepcopy(plan['limits']),
               independence=dict(manager='system', effective_uid=0,
                                 outside_fixture_control=True, outside_workload_lifetime=True),
               state='armed', control_identity={'synthetic': 'original-timer-definition'})
    armed = guard.verify_armed(plan, allocation, arm, now)
    attributed = {role: dict(attribution='owned', identity={'allocation': 'a' * 16, 'role': role},
                  required_observation='preserved' if role in ('namespace', 'private_inputs', 'account')
                  else 'absent' if role in ('workload_cgroups', 'runtime_directory') else 'stopped')
                  for role in guard.RESOURCE_ROLES}
    outcome = dict(plan_sha256=guard.sha(plan), arm_sha256=armed['arm_sha256'],
                   allocation_sha256=guard.sha(allocation), guard_receipt_sha256=guard.sha(armed),
                   boot=plan['boot'], mode='deadline-fired',
                   worker_identity=dict(unit=plan['worker'], invocation_id='synthetic-invocation', pid=321,
                                        start_ticks='12345', cgroup='/synthetic/guard',
                                        source_sha256=plan['recipe']['worker_sha256']),
                   started_us=200, finished_us=250, terminal='completed',
                   resources={role: dict(identity=copy.deepcopy(value['identity']),
                                         observation=value['required_observation']) for role,value in attributed.items()},
                   private_evidence_sha256='f' * 64)
    custody = dict(allocation_sha256=guard.sha(allocation), outcome_sha256=guard.sha(outcome),
                   private_evidence_sha256=outcome['private_evidence_sha256'], verified=True)
    control = dict(plan_sha256=guard.sha(plan), arm_sha256=armed['arm_sha256'],
                   control_identity=copy.deepcopy(arm['control_identity']), boot=plan['boot'], observed_us=260,
                   timer=plan['timer'], worker=plan['worker'], timer_inactive=True,
                   worker_identity=copy.deepcopy(outcome['worker_identity']),
                   worker_inactive=True, owned_cgroup_empty=True)
    return plan, allocation, arm, now, armed, attributed, outcome, custody, control


class GuardReviewCases(unittest.TestCase):
    def test_wrong_allocation_reused_job_label_is_not_original_guard(self):
        plan, allocation, arm, now, *_ = fixture()
        for key, value in (('intent_sha256', 'b' * 64), ('paths', {'ledger': '/synthetic/other'})):
            expected = copy.deepcopy(allocation); expected[key] = value
            with self.assertRaisesRegex(ValueError, 'guard_allocation_mismatch'):
                guard.verify_armed(plan, expected, arm, now)

    def test_live_effective_absolute_deadline_same_boot_and_independence(self):
        plan, allocation, arm, now, *_ = fixture()
        for field, value in (('fire_at_us', 201), ('state', 'queued'), ('boot', 'other-boot'),
                             ('worker', 'foreign.service'), ('recipe_sha256', 'f' * 64),
                             ('independence', dict(manager='user', effective_uid=123,
                                outside_fixture_control=False, outside_workload_lifetime=False))):
            wrong = copy.deepcopy(arm); wrong[field] = value
            with self.assertRaises(ValueError): guard.verify_armed(plan, allocation, wrong, now)
        with self.assertRaisesRegex(ValueError, 'guard_not_armed_before_effects'):
            guard.verify_armed(plan, allocation, arm, dict(now, monotonic_us=101))
        for value in (None, 0, 101):
            wrong = copy.deepcopy(plan); wrong['limits']['worker_runtime_us'] = value
            with self.assertRaises(ValueError): guard.validate_plan(wrong, allocation)

    def test_partial_staging_requires_positive_never_created_or_owned_attribution(self):
        plan, _, _, _, armed, attributed, outcome, *_ = fixture()
        attributed['candidate'] = dict(attribution='never-created', identity={'synthetic': 'pre-creation-proof'},
                                       required_observation='absent')
        outcome['resources']['candidate'] = dict(identity=attributed['candidate']['identity'], observation='absent')
        self.assertEqual(guard.assess_stop(plan, armed, outcome, attributed)['status'], 'stopped')
        attributed['candidate']['attribution'] = 'ambiguous'
        self.assertEqual(guard.assess_stop(plan, armed, outcome, attributed)['status'], 'incomplete')
        del outcome['resources']['postgres']
        with self.assertRaisesRegex(ValueError, 'guard_resource_inventory'):
            guard.assess_stop(plan, armed, outcome, attributed)

    def test_refusal_error_timeout_unknown_and_late_completion_remain_incomplete(self):
        plan, _, _, _, armed, attributed, outcome, *_ = fixture()
        for terminal in ('refused', 'failed', 'timed-out', 'unknown'):
            result = guard.assess_stop(plan, armed, dict(outcome, terminal=terminal), attributed)
            self.assertEqual(result['status'], 'incomplete'); self.assertEqual(result['first_terminal'], terminal)
        wrong = copy.deepcopy(outcome); wrong['resources']['postgres']['identity'] = {'synthetic': 'reused-pid'}
        with self.assertRaisesRegex(ValueError, 'guard_foreign_resource'):
            guard.assess_stop(plan, armed, wrong, attributed)

    def test_handback_requires_separate_custody_and_exact_inactive_control(self):
        plan, allocation, arm, now, armed, attributed, outcome, custody, control = fixture()
        for key, value in (('verified', False), ('outcome_sha256', 'a' * 64), ('private_evidence_sha256', 'b' * 64)):
            wrong = dict(custody); wrong[key] = value
            with self.assertRaisesRegex(ValueError, 'guard_custody_missing'):
                guard.verify_handback(plan, allocation, arm, now, outcome, attributed, wrong, control, original_guard_receipt=armed)
        for key, value in (('timer_inactive', False), ('worker_inactive', False), ('owned_cgroup_empty', False),
                           ('control_identity', {'synthetic': 'replacement-control'}), ('boot', 'other-boot')):
            wrong = dict(control); wrong[key] = value
            with self.assertRaises(ValueError):
                guard.verify_handback(plan, allocation, arm, now, outcome, attributed, custody, wrong, original_guard_receipt=armed)

    def test_matching_guard_handback_is_never_product_stop_or_restore_credit(self):
        plan, allocation, arm, now, armed, attributed, outcome, custody, control = fixture()
        result = guard.assess_stop(plan, armed, outcome, attributed)
        self.assertFalse(result['product_stop_claim']); self.assertFalse(result['restore_claim'])
        self.assertFalse(result['custody_claim'])
        result = guard.verify_handback(plan, allocation, arm, now, outcome, attributed, custody, control, original_guard_receipt=armed)
        self.assertTrue(result['guard_handback']); self.assertEqual(result['allocation'], 'a' * 16)
        self.assertFalse(result['product_stop_claim']); self.assertFalse(result['restore_claim'])

    def test_normal_handback_does_not_silently_absorb_a_fired_worker(self):
        plan, allocation, arm, now, armed, attributed, outcome, custody, control = fixture()
        outcome.update(mode='normal-reconciliation', started_us=100, finished_us=150, worker_identity=None)
        custody['outcome_sha256'] = guard.sha(outcome)
        control.update(observed_us=160, worker_identity=None)
        result = guard.verify_handback(plan, allocation, arm, now, outcome, attributed, custody, control, original_guard_receipt=armed)
        self.assertTrue(result['guard_handback'])
        control['worker_identity'] = {'synthetic': 'unexpected-worker'}
        with self.assertRaisesRegex(ValueError, 'guard_handback_control_mismatch'):
            guard.verify_handback(plan, allocation, arm, now, outcome, attributed, custody, control, original_guard_receipt=armed)


    def test_second_coherent_arm_cannot_replace_original_pre_effect_receipt(self):
        plan, allocation, arm, now, original, attributed, outcome, custody, control = fixture()
        plan['schedule'].update(fire_at_us=210, stop_by_us=310)
        arm.update(plan_sha256=guard.sha(plan), fire_at_us=210, observed_us=85,
                   control_identity={'synthetic': 'replacement-timer-definition'})
        now['monotonic_us'] = 95
        second = guard.verify_armed(plan, allocation, arm, now)
        outcome.update(plan_sha256=guard.sha(plan), arm_sha256=second['arm_sha256'],
                       guard_receipt_sha256=guard.sha(second), started_us=210, finished_us=260)
        custody['outcome_sha256'] = guard.sha(outcome)
        control.update(plan_sha256=guard.sha(plan), arm_sha256=second['arm_sha256'],
                       control_identity=copy.deepcopy(second['control_identity']), observed_us=270)
        # Entire offered history is coherent, and the allocation is unchanged.
        # Only the independently supplied original record distinguishes it.
        self.assertTrue(guard.verify_handback(plan, allocation, arm, now, outcome, attributed,
                        custody, control, original_guard_receipt=second)['guard_handback'])
        with self.assertRaisesRegex(ValueError, 'guard_original_receipt_mismatch'):
            guard.verify_handback(plan, allocation, arm, now, outcome, attributed,
                                  custody, control, original_guard_receipt=original)

    def test_each_original_receipt_field_is_bound_not_only_allocation(self):
        plan, allocation, arm, now, original, attributed, outcome, custody, control = fixture()
        for field, value in (('plan_sha256', 'a' * 64), ('arm_sha256', 'b' * 64),
                             ('control_identity', {'synthetic': 'different-control'}),
                             ('checked_at_us', 91)):
            saved = copy.deepcopy(original); saved[field] = value
            with self.assertRaisesRegex(ValueError, 'guard_original_receipt_mismatch'):
                guard.verify_handback(plan, allocation, arm, now, outcome, attributed,
                                      custody, control, original_guard_receipt=saved)
        result = guard.verify_handback(plan, allocation, arm, now, outcome, attributed,
                                       custody, control, original_guard_receipt=original)
        self.assertEqual(result['checked_at_us'], 90)
        self.assertEqual(result['guard_receipt_sha256'], guard.sha(original))

    def test_workload_preservation_cannot_satisfy_stop_even_with_matching_custody(self):
        for role in guard.RESOURCE_ROLES - guard.PRESERVABLE_ROLES:
            plan, allocation, arm, now, armed, attributed, outcome, custody, control = fixture()
            attributed[role]['required_observation'] = 'preserved'
            outcome['resources'][role]['observation'] = 'preserved'
            custody['outcome_sha256'] = guard.sha(outcome)
            with self.assertRaisesRegex(ValueError, 'guard_resource_requirement'):
                guard.verify_handback(plan, allocation, arm, now, outcome, attributed,
                                      custody, control, original_guard_receipt=armed)
        for role in ('runtime_directory', 'workload_cgroups'):
            plan, _, _, _, armed, attributed, outcome, *_ = fixture()
            attributed[role]['required_observation'] = 'stopped'
            outcome['resources'][role]['observation'] = 'stopped'
            with self.assertRaisesRegex(ValueError, 'guard_resource_requirement'):
                guard.assess_stop(plan, armed, outcome, attributed)

    def test_backing_preservation_never_created_absence_and_ambiguity(self):
        plan, _, _, _, armed, attributed, outcome, *_ = fixture()
        for role in guard.PRESERVABLE_ROLES:
            self.assertEqual(attributed[role]['required_observation'], 'preserved')
        self.assertEqual(guard.assess_stop(plan, armed, outcome, attributed)['status'], 'stopped')
        for role in guard.RESOURCE_ROLES:
            expected = copy.deepcopy(attributed); actual = copy.deepcopy(outcome)
            expected[role].update(attribution='never-created', required_observation='absent')
            actual['resources'][role]['observation'] = 'absent'
            self.assertEqual(guard.assess_stop(plan, armed, actual, expected)['status'], 'stopped')
            expected[role]['attribution'] = 'ambiguous'
            self.assertEqual(guard.assess_stop(plan, armed, actual, expected)['status'], 'incomplete')
        attributed['private_inputs']['attribution'] = 'never-created'
        with self.assertRaisesRegex(ValueError, 'guard_creation_attribution'):
            guard.assess_stop(plan, armed, outcome, attributed)

    def test_stop_and_handback_cannot_precede_original_check_time(self):
        plan, allocation, arm, now, armed, attributed, outcome, custody, control = fixture()
        outcome.update(mode='normal-reconciliation', worker_identity=None, started_us=81, finished_us=85)
        custody['outcome_sha256'] = guard.sha(outcome)
        control.update(worker_identity=None, observed_us=89)
        # Original observation was 80, but the independent check completed at 90.
        with self.assertRaisesRegex(ValueError, 'guard_stop_clock_order'):
            guard.verify_handback(plan, allocation, arm, now, outcome, attributed,
                                  custody, control, original_guard_receipt=armed)
        outcome.update(started_us=90, finished_us=95)
        custody['outcome_sha256'] = guard.sha(outcome)
        with self.assertRaisesRegex(ValueError, 'guard_handback_clock'):
            guard.verify_handback(plan, allocation, arm, now, outcome, attributed,
                                  custody, control, original_guard_receipt=armed)
        control['observed_us'] = 95
        self.assertTrue(guard.verify_handback(plan, allocation, arm, now, outcome, attributed,
                        custody, control, original_guard_receipt=armed)['guard_handback'])
        wrong = dict(outcome, guard_receipt_sha256='0' * 64)
        with self.assertRaisesRegex(ValueError, 'guard_stop_binding_mismatch'):
            guard.assess_stop(plan, armed, wrong, attributed)

    def test_absolute_stop_deadline_independently_of_worker_duration(self):
        plan, _, _, _, armed, attributed, outcome, *_ = fixture()
        # 51 <= 80 duration; only the absolute 300 deadline is exceeded.
        outcome.update(started_us=250, finished_us=301)
        self.assertEqual(guard.assess_stop(plan, armed, outcome, attributed)['status'], 'incomplete')
        outcome['finished_us'] = 300
        self.assertEqual(guard.assess_stop(plan, armed, outcome, attributed)['status'], 'stopped')

    def test_worker_duration_independently_of_absolute_stop_deadline(self):
        plan, _, _, _, armed, attributed, outcome, *_ = fixture()
        # 281 <= 300 deadline; only the 80 duration allowance is exceeded.
        outcome.update(started_us=200, finished_us=281)
        self.assertEqual(guard.assess_stop(plan, armed, outcome, attributed)['status'], 'incomplete')
        outcome['finished_us'] = 280
        self.assertEqual(guard.assess_stop(plan, armed, outcome, attributed)['status'], 'stopped')

# No runner, module import, test collection or test execution performed.
