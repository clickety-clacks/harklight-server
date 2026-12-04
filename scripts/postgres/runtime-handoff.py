#!/usr/bin/env python3
"""Private isolated-runtime handoff. No unit installation, start, or selection.

The supported launcher will call these operations before service admission and
on each invocation. They do not make the currently gated serving path ready.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(file))
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


driver = module('driver', 'serve-driver.py')
handoff = driver.handoff
package = module('package', 'stage-package.py')
require = handoff.require
UNIT = 'harklight-migration-candidate.service'


def sha(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def runtime_status(work, binding, runtime_config):
    # Read only the generated connection references, never password-file bytes.
    names = ['ATTENTION_SERVER_POSTGRES_' + key for key in ('URL', 'PASSWORD_FILE', 'CA_FILE')]
    script = 'source "$1" >/dev/null 2>&1; printf "%s\\0%s\\0%s" ' + ' '.join('"${' + n + ':-}"' for n in names)
    result = subprocess.run(['/bin/bash', '-e', '-c', script, 'runtime-config', str(runtime_config)],
        env={'PATH': os.environ['PATH']}, capture_output=True, timeout=30, check=False)
    require(result.returncode == 0, 'runtime_configuration_unreadable')
    values = result.stdout.decode().split('\0')
    require(len(values) == 3 and values[0] and values[1], 'runtime_configuration_incomplete')
    old = {key: os.environ.get(key) for key in names}
    try:
        os.environ.update(dict(zip(names, values)))
        return driver.invoke(work, Path(binding['package']) / 'bin/harklight-migration', 'runtime',
                             'serve-status', ['--receipt', str(work / 'receipt.json')])
    finally:
        for key, value in old.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def inspect(work):
    handoff.private(work, directory=True)
    binding = handoff.read(work / 'candidate.json')
    backup = binding['backup']
    actual = package.verify_receipt(binding['receipt'], backup['root'], backup['state'], backup['unit_dir'])
    require(actual == binding, 'runtime_candidate_changed')
    runtime_config = Path(backup['state']) / 'postgres.env'
    original_config = Path(backup['state']) / 'server.env'
    handoff.private(runtime_config)
    handoff.private(original_config)
    # This is the first database command; it cannot activate or prepare.
    status = runtime_status(work, binding, runtime_config)
    require(status.get('phase') == 'active', 'runtime_active_publication_required')
    expected = handoff.prepared(work)
    require(handoff.publication(work, status, {'serve-status'}, 'active') == expected,
            'runtime_active_publication_mismatch')
    require(handoff.publication(work, handoff.read(work / 'activation.json'),
                                {'activate', 'serve-status'}, 'active') == expected,
            'runtime_saved_activation_mismatch')
    driver.verify_installed(work)
    material = handoff.read(work / 'installed-material.json')
    require({'path': 'server.env', 'destination': str(original_config)} in material['files'],
            'runtime_original_config_binding')
    candidate = binding['candidate']
    require(set(candidate) == {'source_commit', 'version', 'archive_sha256'}, 'runtime_candidate_shape')
    cutoff = dict(contract_version=1, possibly_served=True, publication=expected, candidate=candidate)
    # Preserve original identity, origin and provider configuration. Core's
    # isolated supervision branch must omit all outbound workers before start.
    # The existing runtime-role settings override any old database selection.
    overlay = '\n'.join([
        'set -a', '. ' + shlex.quote(str(original_config)),
        '. ' + shlex.quote(str(runtime_config)),
        'unset HARKLIGHT_MIGRATOR_URL HARKLIGHT_MIGRATOR_PASSWORD_FILE HARKLIGHT_MIGRATOR_CA_FILE',
        'export ATTENTION_SERVER_ENABLE=1', 'export ATTENTION_SERVER_STORE_BACKEND=postgres',
        'export ATTENTION_SERVER_POSTGRES_SERVE_MODE=isolated',
        'export ATTENTION_SERVER_BIND=127.0.0.1',
        'export ATTENTION_SERVER_DASHBOARD_BIND=127.0.0.1',
        'export ATTENTION_SERVER_POSTGRES_IDENTITY_FILE=' + shlex.quote(str(work / 'serve-identity.json')),
        # READY_FILE is derived by the launcher from real INVOCATION_ID only.
        'unset ATTENTION_SERVER_POSTGRES_READY_FILE', '',
    ]).encode()
    plan = dict(contract_version=1, unit=UNIT, package=binding['package'],
                package_inventory_sha256=binding['package_inventory_sha256'],
                original_config=str(original_config), original_config_sha256=sha(original_config),
                runtime_config=str(runtime_config), runtime_config_sha256=sha(runtime_config),
                overlay_sha256=hashlib.sha256(overlay).hexdigest(), cutoff=cutoff)
    return plan, overlay


def write_overlay(path, content):
    fd, temp = tempfile.mkstemp(prefix='.runtime-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as out:
            os.fchmod(out.fileno(), 0o600)
            out.write(content); out.flush(); os.fsync(out.fileno())
        os.replace(temp, path)
        handoff.sync_existing(path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def verify_files(work, plan, overlay):
    require(handoff.read(work / 'runtime-config.json') == plan, 'runtime_config_changed')
    handoff.private(work / 'runtime.env')
    require((work / 'runtime.env').read_bytes() == overlay, 'runtime_overlay_changed')
    require(handoff.read(work / 'serve-identity.json') == plan['cutoff'], 'runtime_cutoff_changed')


def seal(work, inspector=inspect):
    plan, overlay = inspector(work)
    cutoff = work / 'serve-identity.json'
    if cutoff.exists():
        # Never recreate material/configuration after possible admission.
        verify_files(work, plan, overlay)
        handoff.sync_existing(cutoff)
        return plan
    config = work / 'runtime-config.json'
    if config.exists():
        require(handoff.read(config) == plan, 'runtime_config_changed')
        handoff.sync_existing(config)
    else:
        handoff.publish(config, plan)
    path = work / 'runtime.env'
    if path.exists():
        handoff.private(path)
        require(path.read_bytes() == overlay, 'runtime_overlay_changed')
        handoff.sync_existing(path)
    else:
        write_overlay(path, overlay)
    # This conservative cutoff precedes any future unit installation or start.
    handoff.publish(cutoff, plan['cutoff'])
    verify_files(work, plan, overlay)
    return plan


def verified(work, inspector=inspect):
    plan, overlay = inspector(work)
    verify_files(work, plan, overlay)
    return plan


def begin_invocation(work, inspector=inspect):
    verified(work, inspector)
    handoff.sync_existing(work / 'serve-identity.json')
    invocation = os.environ.get('INVOCATION_ID', '')
    require(re.fullmatch('[0-9a-f]{32}', invocation) is not None, 'runtime_systemd_invocation_required')
    directory = work
    for component in ('attempts', invocation):
        child = directory / component
        if not child.exists():
            child.mkdir(mode=0o700)
            handoff.sync_directory(child)
            handoff.sync_directory(directory)
        handoff.private(child, directory=True)
        directory = child
    ready = directory / 'ready.json'
    if ready.exists():
        handoff.private(ready)
        ready.unlink()
        handoff.sync_directory(directory)
    return str(ready)


def service_state():
    result = subprocess.run(['systemctl', '--user', 'show', UNIT,
        '--property=ActiveState,MainPID,InvocationID'], capture_output=True, text=True, timeout=30, check=False)
    require(result.returncode == 0, 'runtime_service_observation_failed')
    fields = dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)
    require(fields.get('ActiveState') == 'active' and fields.get('MainPID', '').isdigit()
            and int(fields['MainPID']) > 0 and re.fullmatch('[0-9a-f]{32}', fields.get('InvocationID', '')),
            'runtime_service_not_active')
    return fields


def accept_ready(work, inspector=inspect, observe=service_state, executable=None):
    plan = verified(work, inspector)
    current = observe()
    pid, invocation = int(current['MainPID']), current['InvocationID']
    ready_path = work / 'attempts' / invocation / 'ready.json'
    handoff.private(work / 'attempts', directory=True)
    handoff.private(ready_path.parent, directory=True)
    ready = handoff.read(ready_path)
    expected = dict(contract_version=1, backend='postgres', pid=pid, invocation_id=invocation,
                    publication=plan['cutoff']['publication'], candidate=plan['cutoff']['candidate'])
    require(type(ready.get('contract_version')) is int and type(ready.get('pid')) is int
            and ready == expected, 'runtime_ready_receipt_mismatch')
    actual_exe = Path(executable(pid) if executable else os.readlink('/proc/' + str(pid) + '/exe')).resolve(strict=True)
    candidate_path = Path(plan['package']).resolve(strict=True)
    require(candidate_path in actual_exe.parents and actual_exe.name == 'beam.smp', 'runtime_running_package_mismatch')
    require(observe() == current, 'runtime_invocation_changed')
    return {'result': 'ready', 'pid': pid, 'invocation_id': invocation, 'ready_file': str(ready_path)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=('seal', 'begin-invocation', 'accept-ready'))
    parser.add_argument('work')
    args = parser.parse_args()
    os.umask(0o077)
    try:
        work = Path(args.work)
        require(work.is_absolute(), 'runtime_work_directory_absolute')
        if args.operation == 'seal':
            seal(work)
            result = {'result': 'cutoff-recorded', 'possibly_served': True}
        elif args.operation == 'begin-invocation':
            result = {'ready_file': begin_invocation(work)}
        else:
            result = accept_ready(work)
        print(json.dumps(result, sort_keys=True))
        return 0
    except (handoff.Refusal, package.archive.Refusal) as error:
        code = str(error)
    except (OSError, ValueError, KeyError, TypeError, driver.CommandFailure, subprocess.TimeoutExpired):
        code = 'runtime_handoff_unavailable'
    sys.stderr.write('harklight-postgres: ' + code + '; preserve destination and cutoff for repair; no rollback authorized\n')
    return 2


if __name__ == '__main__':
    sys.exit(main())
