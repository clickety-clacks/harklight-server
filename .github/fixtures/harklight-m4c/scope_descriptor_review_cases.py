"""Synthetic review cases only; not run. No filesystem/product/manager fixture.

All pins below are arbitrary synthetic strings, not authentic admission inputs.
This file is detached from product tests and package inventory.
"""
import copy
import unittest

import scope_descriptor as subject


def pin(name, digest='a'):
    return dict(path='/synthetic/' + name, sha256=digest * 64)


def fixture():
    value = dict(
        job=dict(repository='synthetic/repository', workflow='synthetic-workflow',
                 job='fixture', run='1', attempt='1', custody='synthetic-disposition'),
        principal=dict(uid=1001, gid=1001),
        location=dict(boot='synthetic-boot', netns=123, work='/synthetic/work', operation_id='operation'),
        product=dict(source_commit='1' * 40, source_tree='2' * 40, version='synthetic',
                     archive=pin('archive'), inventory_sha256='b' * 64, schema_sha256='c' * 64,
                     plan_sha256='d' * 64, policy_sha256='e' * 64,
                     references={name: pin(name) for name in (
                         'migration', 'migration_intent', 'candidate_receipt', 'setup',
                         'publication_binding', 'import_receipt', 'validation',
                         'installed_receipt', 'prepared', 'activation')}),
        client=dict(executable=pin('client'), configuration=pin('client-config'),
                    request=pin('request'), auth_profile='synthetic-mtls',
                    credentials={'device': pin('private-credential-reference')},
                    trust={'web': pin('client-web-anchor')}),
        verifier=dict(executable=pin('verifier'), configuration=pin('verifier-config')),
        trust={role: dict(anchor=pin(role + '-anchor'), chains=[])
               for role in ('device', 'web')})
    expected = {key: copy.deepcopy(value[key]) for key in ('job', 'principal', 'location', 'product')}
    envelope = dict(contract_version=1, descriptor=value, identity=subject.identity(value))
    return envelope, expected


def instruction(envelope, expected, prior):
    return dict(contract_version=1, scope_identity=copy.deepcopy(envelope['identity']),
                job=copy.deepcopy(expected['job']), work=expected['location']['work'],
                operation_id=expected['location']['operation_id'],
                plan_sha256=expected['product']['plan_sha256'],
                policy_sha256=expected['product']['policy_sha256'], prior_intent=prior)


class ScopeReviewCases(unittest.TestCase):
    def test_existing_encoding_and_dictionary_order(self):
        self.assertEqual(subject.encoded({'b': 2, 'a': 1}), b'{"a":1,"b":2}\n')
        envelope, expected = fixture()
        reordered = copy.deepcopy(envelope)
        reordered['descriptor'] = dict(reversed(list(envelope['descriptor'].items())))
        self.assertEqual(subject.validate_scope(envelope, expected), subject.validate_scope(reordered, expected))

    def test_parent_and_child_pure_results_equal_without_mutation(self):
        envelope, expected = fixture(); before = copy.deepcopy((envelope, expected))
        parent = subject.validate_scope(envelope, expected)
        child = subject.validate_scope(copy.deepcopy(envelope), copy.deepcopy(expected))
        self.assertEqual(parent, child)
        self.assertIs(type(child['identity']), dict)
        self.assertEqual((envelope, expected), before)
        child['trust']['web']['anchor']['path'] = '/synthetic/changed'
        self.assertEqual((envelope, expected), before)

    def test_changed_descriptors_with_old_identity_refuse(self):
        paths = [('client', 'executable'), ('client', 'configuration'),
                 ('client', 'request'), ('client', 'credentials', 'device'),
                 ('client', 'trust', 'web'), ('verifier', 'executable'),
                 ('verifier', 'configuration'), ('trust', 'device', 'anchor'),
                 ('trust', 'web', 'anchor')]
        for path in paths:
            with self.subTest(path=path):
                envelope, expected = fixture(); changed = envelope['descriptor']
                for key in path: changed = changed[key]
                changed['sha256'] = 'f' * 64
                for observed in (envelope, copy.deepcopy(envelope)):
                    with self.assertRaisesRegex(subject.Refusal, 'scope_identity_mismatch'):
                        subject.validate_scope(observed, expected)
        envelope, expected = fixture()
        envelope['descriptor']['trust']['web']['chains'] = [pin('chain')]
        with self.assertRaisesRegex(subject.Refusal, 'scope_identity_mismatch'):
            subject.validate_scope(envelope, expected)

    def test_rederived_identity_changes_are_visible_to_existing_claim_comparison(self):
        envelope, expected = fixture(); parent = subject.validate_scope(envelope, expected)
        envelope['descriptor']['client']['auth_profile'] = 'changed-profile'
        envelope['identity'] = subject.identity(envelope['descriptor'])
        child = subject.validate_scope(envelope, expected)
        self.assertNotEqual(parent['identity'], child['identity'])
        # The real claim rejects this inequality; this case does not invoke it.

    def test_expected_plan_or_principal_mismatch_refuses(self):
        for section, key, replacement in [('principal', 'uid', 1002),
                ('location', 'work', '/synthetic/other'), ('location', 'operation_id', 'other'),
                ('product', 'plan_sha256', 'f' * 64)]:
            with self.subTest(section=section, key=key):
                envelope, expected = fixture()
                envelope['descriptor'][section][key] = replacement
                envelope['identity'] = subject.identity(envelope['descriptor'])
                with self.assertRaisesRegex(subject.Refusal, 'scope_binding_mismatch'):
                    subject.validate_scope(envelope, expected)

    def test_boolean_uid_and_list_identity_are_not_established_types(self):
        envelope, expected = fixture(); envelope['descriptor']['principal']['uid'] = True
        with self.assertRaisesRegex(subject.Refusal, 'scope_integer'):
            subject.validate_scope(envelope, expected)
        envelope, expected = fixture(); envelope['identity'] = []
        with self.assertRaisesRegex(subject.Refusal, 'scope_shape'):
            subject.validate_scope(envelope, expected)

    def test_exact_prior_is_pure_and_does_not_change_common_identity(self):
        envelope, expected = fixture(); prior = '1' * 32
        value = instruction(envelope, expected, prior); before = copy.deepcopy((envelope, expected, value))
        self.assertEqual(subject.authorized_prior(value, envelope['identity'], expected, prior), prior)
        self.assertEqual((envelope, expected, value), before)
        self.assertEqual(subject.validate_scope(envelope, expected)['identity'], envelope['identity'])

    def test_first_missing_wrong_and_stale_prior(self):
        envelope, expected = fixture(); identity = envelope['identity']; prior = '1' * 32
        self.assertIsNone(subject.authorized_prior(None, identity, expected, None))
        with self.assertRaisesRegex(subject.Refusal, 'retry_instruction_required'):
            subject.authorized_prior(None, identity, expected, prior)
        exact = instruction(envelope, expected, prior)
        with self.assertRaisesRegex(subject.Refusal, 'retry_unexpected_instruction'):
            subject.authorized_prior(exact, identity, expected, None)
        for field, replacement in [('prior_intent', '2' * 32), ('work', '/synthetic/other'),
                ('operation_id', 'other'), ('plan_sha256', 'f' * 64), ('policy_sha256', 'f' * 64),
                ('scope_identity', dict(contract_version=1, descriptor_sha256='f' * 64)),
                ('job', dict(expected['job'], attempt='2'))]:
            with self.subTest(field=field):
                changed = copy.deepcopy(exact); changed[field] = replacement
                with self.assertRaisesRegex(subject.Refusal, 'retry_instruction_mismatch'):
                    subject.authorized_prior(changed, identity, expected, prior)
        # Synthetic representation of an appended intent: old authority is stale.
        with self.assertRaisesRegex(subject.Refusal, 'retry_instruction_mismatch'):
            subject.authorized_prior(exact, identity, expected, '2' * 32)


# Deliberately no test runner entrypoint. Review only under this disposition.
