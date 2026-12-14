"""Detached source-review draft; no trusted input source is implemented.

Arguments are already-decoded, inert values. A successful comparison grants no
authority: locating/authenticating backing, inspecting product state and reading
actual referenced bytes are separate, unresolved consumers. No product imports.
"""
import copy
import hashlib
import json
import re


class Refusal(ValueError):
    pass


def require(value, code):
    if not value:
        raise Refusal(code)


def encoded(value):
    # Same encoding as runtime-admission.encoded on the pinned base.
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode()


def fields(value, names):
    require(type(value) is dict and set(value) == set(names), 'scope_shape')


def text(value):
    require(type(value) is str and bool(value), 'scope_text')


def integer(value):
    require(type(value) is int and value >= 0, 'scope_integer')


def sha(value):
    require(type(value) is str and re.fullmatch('[0-9a-f]{64}', value), 'scope_digest')


def file_pin(value):
    fields(value, ('path', 'sha256'))
    text(value['path'])
    require(value['path'].startswith('/'), 'scope_absolute_reference')
    sha(value['sha256'])


def descriptor(value):
    """Check the proposed descriptor shape, without observing any environment."""
    fields(value, ('job', 'principal', 'location', 'product', 'client', 'verifier', 'trust'))
    job = value['job']
    fields(job, ('repository', 'workflow', 'job', 'run', 'attempt', 'custody'))
    for item in job.values():
        text(item)
    fields(value['principal'], ('uid', 'gid'))
    for item in value['principal'].values():
        integer(item)
    location = value['location']
    fields(location, ('boot', 'netns', 'work', 'operation_id'))
    for name in ('boot', 'work', 'operation_id'):
        text(location[name])
    require(location['work'].startswith('/'), 'scope_absolute_work')
    integer(location['netns'])
    product = value['product']
    fields(product, ('source_commit', 'source_tree', 'version', 'archive',
                     'inventory_sha256', 'schema_sha256', 'plan_sha256',
                     'policy_sha256', 'references'))
    for name in ('source_commit', 'source_tree', 'version'):
        text(product[name])
    file_pin(product['archive'])
    for name in ('inventory_sha256', 'schema_sha256', 'plan_sha256', 'policy_sha256'):
        sha(product[name])
    refs = product['references']
    fields(refs, ('migration', 'migration_intent', 'candidate_receipt', 'setup',
                  'publication_binding', 'import_receipt', 'validation',
                  'installed_receipt', 'prepared', 'activation'))
    for item in refs.values():
        file_pin(item)
    client = value['client']
    fields(client, ('executable', 'configuration', 'request', 'auth_profile',
                    'credentials', 'trust'))
    for name in ('executable', 'configuration', 'request'):
        file_pin(client[name])
    text(client['auth_profile'])
    for name in ('credentials', 'trust'):
        require(type(client[name]) is dict, 'scope_client_roles')
        for role, item in client[name].items():
            text(role)
            file_pin(item)
    verifier = value['verifier']
    fields(verifier, ('executable', 'configuration'))
    file_pin(verifier['executable'])
    file_pin(verifier['configuration'])
    fields(value['trust'], ('device', 'web'))
    for role in ('device', 'web'):
        trust = value['trust'][role]
        fields(trust, ('anchor', 'chains'))
        file_pin(trust['anchor'])
        require(type(trust['chains']) is list and len(trust['chains']) <= 1,
                'scope_chain_bundle')
        for item in trust['chains']:
            file_pin(item)
    return value


def identity(value):
    descriptor(value)
    return dict(contract_version=1,
                descriptor_sha256=hashlib.sha256(encoded(value)).hexdigest())


def identity_shape(value):
    fields(value, ('contract_version', 'descriptor_sha256'))
    require(type(value['contract_version']) is int and value['contract_version'] == 1,
            'scope_version')
    sha(value['descriptor_sha256'])


def validate_scope(envelope, expected_binding):
    """Pure comparison only. expected_binding is NOT authenticated by this draft.

    Later code must supply it from exact connected inspection and approved job
    custody, and verify every referenced file separately in each process.
    """
    fields(envelope, ('contract_version', 'descriptor', 'identity'))
    require(type(envelope['contract_version']) is int and envelope['contract_version'] == 1,
            'scope_version')
    value = descriptor(envelope['descriptor'])
    derived = identity(value)
    identity_shape(envelope['identity'])
    require(envelope['identity'] == derived, 'scope_identity_mismatch')
    fields(expected_binding, ('job', 'principal', 'location', 'product'))
    require(all(value[key] == expected_binding[key] for key in expected_binding),
            'scope_binding_mismatch')
    return dict(identity=derived, boot=value['location']['boot'],
                netns=value['location']['netns'],
                verifier=copy.deepcopy(value['verifier']['executable']),
                trust=copy.deepcopy(value['trust']))


def authorized_prior(instruction, scope_identity, expected_binding, latest_prior):
    """Compare a separately authenticated instruction; do not read/write history.

    latest_prior must come from the existing fully attributed state(), after
    inspected-plan and owned inactive/empty manager checks. This helper does not
    establish either prerequisite or consume a permission by itself.
    """
    identity_shape(scope_identity)
    fields(expected_binding, ('job', 'principal', 'location', 'product'))
    if latest_prior is None:
        require(instruction is None, 'retry_unexpected_instruction')
        return None
    require(type(latest_prior) is str and re.fullmatch('[0-9a-f]{32}', latest_prior),
            'retry_prior_shape')
    require(instruction is not None, 'retry_instruction_required')
    fields(instruction, ('contract_version', 'scope_identity', 'job', 'work',
                         'operation_id', 'plan_sha256', 'policy_sha256', 'prior_intent'))
    require(type(instruction['contract_version']) is int and instruction['contract_version'] == 1,
            'retry_version')
    identity_shape(instruction['scope_identity'])
    location, product = expected_binding['location'], expected_binding['product']
    expected = dict(contract_version=1, scope_identity=scope_identity,
                    job=expected_binding['job'], work=location['work'],
                    operation_id=location['operation_id'],
                    plan_sha256=product['plan_sha256'], policy_sha256=product['policy_sha256'],
                    prior_intent=latest_prior)
    require(instruction == expected, 'retry_instruction_mismatch')
    return latest_prior
