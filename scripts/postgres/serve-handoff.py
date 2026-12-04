#!/usr/bin/env python3
"""Private installer journal for the reviewed prepare/activate/status interface.

This module does not connect, activate, select a package, or start a service.
Callers must use the real packaged commands and verify their role/environment.
"""
import argparse
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

BASE = {'contract_version', 'import_id', 'source_sha256', 'schema_sha256', 'validation_sha256'}
PUBLICATION = BASE | {'schema_version', 'serve_validation_sha256', 'installed_material_sha256',
                      'server_identity_sha256', 'applicable_accounts', 'runtime_role', 'serve_mode'}
META = {'command', 'phase'}


class Refusal(Exception):
    pass


def require(value, code):
    if not value:
        raise Refusal(code)


def private(path, directory=False):
    value = Path(path).lstat()
    require((stat.S_ISDIR(value.st_mode) if directory else stat.S_ISREG(value.st_mode))
            and stat.S_IMODE(value.st_mode) == (0o700 if directory else 0o600)
            and (value.st_uid, value.st_gid) == (os.geteuid(), os.getegid()), 'handoff_file_metadata')


def read(path):
    private(path)
    with open(path) as stream:
        return json.load(stream)


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def sync_existing(path):
    # This also repairs the durability boundary after a crash between rename
    # and parent fsync; equality of JSON alone never authorizes activate.
    private(path)
    with open(path, 'rb') as stream:
        os.fsync(stream.fileno())
    parent = Path(path).parent
    while True:
        sync_directory(parent)
        if parent == parent.parent:
            break
        parent = parent.parent


def publish(path, value):
    fd, temporary = tempfile.mkstemp(prefix='.' + path.name + '-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(value, stream, sort_keys=True, separators=(',', ':'))
            stream.write('\n'); stream.flush()
            os.fchmod(stream.fileno(), 0o600); os.fsync(stream.fileno())
        os.replace(temporary, path)
        sync_existing(path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def base(work):
    private(work, directory=True)
    receipt = read(work / 'receipt.json')
    validation = read(work / 'validate.json')
    require(type(receipt.get('contract_version')) is int and type(validation.get('contract_version')) is int
            and receipt['contract_version'] == validation['contract_version'] == 1,
            'handoff_import_identity')
    require(validation.get('command') == 'validate' and validation.get('phase') == 'validated',
            'handoff_validation_missing')
    for key in ('import_id', 'source_sha256', 'schema_sha256'):
        require(receipt.get(key) == validation.get(key), 'handoff_import_identity')
    expected = {key: validation[key] for key in BASE}
    require(isinstance(expected['import_id'], str) and expected['import_id'], 'handoff_import_identity')
    for key in ('source_sha256', 'schema_sha256', 'validation_sha256'):
        require(isinstance(expected[key], str) and re.fullmatch('[0-9a-f]{64}', expected[key]),
                'handoff_import_identity')
    return expected


def publication(work, response, command, phase):
    require(isinstance(response, dict) and set(response) == PUBLICATION | META,
            'handoff_publication_shape')
    require(isinstance(response['command'], str) and response['command'] in command
            and response['phase'] == phase, 'handoff_response_phase')
    expected = base(work)
    require(all(response[key] == value for key, value in expected.items()), 'handoff_import_identity')
    require(type(response['contract_version']) is int and response['contract_version'] == 1
            and type(response['schema_version']) is int and response['schema_version'] == 7
            and type(response['applicable_accounts']) is int and response['applicable_accounts'] >= 0
            and response['runtime_role'] == 'harklight' and response['serve_mode'] == 'isolated',
            'handoff_publication_shape')
    for key in ('serve_validation_sha256', 'installed_material_sha256', 'server_identity_sha256'):
        require(isinstance(response[key], str) and re.fullmatch('[0-9a-f]{64}', response[key]),
                'handoff_publication_shape')
    require(response['serve_validation_sha256'] != expected['validation_sha256'], 'handoff_distinct_serve_digest')
    return {key: response[key] for key in PUBLICATION}


def prepared(work):
    path = work / 'prepare-serve.json'
    require(path.exists(), 'handoff_expected_publication_missing')
    result = publication(work, read(path), {'prepare-serve'}, 'validated')
    sync_existing(path)
    return result


def record_prepared(work, response):
    require(not (work / 'activation.json').exists() and not (work / 'serve-identity.json').exists(),
            'handoff_already_active_or_possibly_served')
    value = publication(work, response, {'prepare-serve'}, 'validated')
    material = read(work / 'installed-material.json')
    require(all(material.get(key) == val for key, val in base(work).items()), 'handoff_material_identity')
    require(material.get('material_manifest_sha256') == read(work / 'validate.json')['material']['manifest_sha256'],
            'handoff_material_identity')
    accounts = read(work / 'preparation-accounts.json')
    require(isinstance(accounts, list) and all(isinstance(a, str) for a in accounts)
            and len(accounts) == len(set(accounts)) == value['applicable_accounts'], 'handoff_account_coverage')
    path = work / 'prepare-serve.json'
    if path.exists():
        require(prepared(work) == value, 'handoff_expected_publication_changed')
    else:
        publish(path, response)
    # The returned digest is usable only after the entire expected result and
    # its directory entries are synced. Never derive it from active readback.
    return {'action': 'prepared', 'prepared_sha256': prepared(work)['serve_validation_sha256']}


def observe_status(work, response):
    expected = prepared(work)  # mandatory even if the DB reports active
    require(isinstance(response, dict) and response.get('command') == 'serve-status', 'handoff_status_shape')
    if response.get('phase') == 'validated':
        require(set(response) == BASE | META and all(response[k] == v for k, v in base(work).items()),
                'handoff_import_identity')
        require(not (work / 'activation.json').exists() and not (work / 'serve-identity.json').exists(),
                'handoff_active_publication_missing')
        return {'action': 'retry_activate', 'prepared_sha256': expected['serve_validation_sha256']}
    return record_active(work, response)


def record_active(work, response):
    expected = prepared(work)
    observed = publication(work, response, {'activate', 'serve-status'}, 'active')
    require(observed == expected, 'handoff_active_publication_mismatch')
    path = work / 'activation.json'
    if path.exists():
        require(publication(work, read(path), {'activate', 'serve-status'}, 'active') == expected,
                'handoff_saved_activation_mismatch')
        sync_existing(path)
    else:
        publish(path, response)
    return {'action': 'verify_active', 'publication': expected}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('record-prepared', 'observe-status', 'record-active'))
    parser.add_argument('work', type=Path)
    args = parser.parse_args()
    require(args.work.is_absolute(), 'handoff_work_path')
    operation = {'record-prepared': record_prepared, 'observe-status': observe_status, 'record-active': record_active}[args.action]
    print(json.dumps(operation(args.work, json.load(sys.stdin)), sort_keys=True))


if __name__ == '__main__':
    try:
        main()
    except (Refusal, OSError, ValueError, TypeError, KeyError) as error:
        code = str(error) if isinstance(error, Refusal) else 'handoff_io_or_document_error'
        sys.exit('harklight-postgres: ' + code + '; preserve the destination and journal')
