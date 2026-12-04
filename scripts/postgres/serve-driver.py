#!/usr/bin/env python3
"""Invoke the packaged publication commands; never start or select the Server."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys

spec = importlib.util.spec_from_file_location('handoff', Path(__file__).with_name('serve-handoff.py'))
handoff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)


class CommandFailure(Exception):
    def __init__(self, retryable=False):
        self.retryable = retryable


def role_environment(role):
    # Neither role inherits the other role's connection configuration. The
    # values name private password files; this program never opens those files.
    prefixes = ('HARKLIGHT_MIGRATOR_', 'ATTENTION_SERVER_POSTGRES_')
    env = {k: v for k, v in os.environ.items() if not k.startswith(prefixes) and not k.startswith('PG')}
    prefix = prefixes[0 if role == 'migrator' else 1]
    for suffix in ('URL', 'PASSWORD_FILE', 'CA_FILE'):
        key = prefix + suffix
        if os.environ.get(key):
            env[key] = os.environ[key]
    env['ATTENTION_SERVER_ENABLE'] = '0'
    return env


def invoke(work, executable, role, command, args):
    # timeout owns the process group, including a packaged CLI's BEAM children.
    # Errors stay private and are not copied into operator output or evidence.
    error_path = work / (command + '.err')
    if error_path.exists():
        handoff.private(error_path)
    with error_path.open('wb') as errors:
        os.fchmod(errors.fileno(), 0o600)
        result = subprocess.run(['timeout', '--signal=TERM', '--kill-after=10s', '300s',
                                 str(executable), command, *args], env=role_environment(role),
                                stdout=subprocess.PIPE, stderr=errors, check=False)
    if result.returncode:
        raise CommandFailure(result.returncode == 75)
    try:
        return json.loads(result.stdout)
    except (ValueError, UnicodeError):
        raise CommandFailure() from None


def verify_installed(work):
    # Read-only verification on every path, including active recovery. Missing
    # material cannot cause publication resume to reinstall original files.
    report = subprocess.run([sys.executable, '-I', '-B',
        str(Path(__file__).with_name('validation-report.py')), str(work / 'validate.json')],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=300, check=False)
    handoff.require(report.returncode == 0, 'handoff_saved_comparison_mismatch')
    result = subprocess.run([sys.executable, '-I', '-B',
        str(Path(__file__).with_name('installed-material.py')), str(work / 'validate.json'),
        str(work / 'material-map.json'), str(work), 'verify-installed'],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=300, check=False)
    handoff.require(result.returncode == 0, 'handoff_installed_material_mismatch')


def run(work, call, verify_material):
    identity = handoff.base(work)
    receipt_args = ['--receipt', str(work / 'receipt.json')]
    # Always first: no import, validate, prepare, grant or material mutation can
    # precede the runtime role's observation of a possibly committed activate.
    status = call('runtime', 'serve-status', receipt_args)
    expected = work / 'prepare-serve.json'
    if expected.exists():
        outcome = handoff.observe_status(work, status)
        verify_material(work)
        if outcome['action'] == 'verify_active':
            return outcome
    else:
        handoff.require(not (work / 'activation.json').exists() and
                        not (work / 'serve-identity.json').exists(), 'handoff_expected_publication_missing')
        handoff.require(isinstance(status, dict) and set(status) == handoff.BASE | handoff.META
                        and status.get('command') == 'serve-status' and status.get('phase') == 'validated'
                        and all(status[k] == v for k, v in identity.items()), 'handoff_unprepared_status')
        verify_material(work)
        args = ['--bundle', str(work / 'bundle'), *receipt_args,
                '--validation-sha256', identity['validation_sha256'],
                '--installed-material-receipt', str(work / 'installed-material.json')]
        prospective = call('migrator', 'prepare-serve', args)
        handoff.record_prepared(work, prospective)
        # If this process died at any earlier point, the next run would take the
        # existing-expected branch. Recheck status before the first activate too.
        outcome = handoff.observe_status(work, call('runtime', 'serve-status', receipt_args))
        if outcome['action'] == 'verify_active':
            return outcome
    args = ['--bundle', str(work / 'bundle'), *receipt_args,
            '--validation-sha256', identity['validation_sha256'],
            '--installed-material-receipt', str(work / 'installed-material.json'),
            '--prepared-sha256', outcome['prepared_sha256']]
    active = call('migrator', 'activate', args)
    handoff.record_active(work, active)
    # Success includes runtime-role readback, not just a migrator response.
    return handoff.observe_status(work, call('runtime', 'serve-status', receipt_args))


def main():
    os.umask(0o077)
    try:
        work, executable = Path(sys.argv[1]), Path(sys.argv[2])
        result = run(work, lambda role, command, args: invoke(work, executable, role, command, args),
                     verify_installed)
        print(json.dumps(result, sort_keys=True))
        return 0
    except CommandFailure as error:
        code = 'publication_retryable' if error.retryable else 'publication_command_failed'
        status = 75 if error.retryable else 2
    except handoff.Refusal as error:
        code, status = str(error), 2
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired):
        code, status = 'publication_io_or_metadata_failed', 2
    sys.stderr.write('harklight-postgres: ' + code +
        '; publication may have committed. Keep the Server stopped and preserve the destination and journal. '
        'Retry the same publish --resume command; do not rerun import or preparation.\n')
    return status


if __name__ == '__main__':
    sys.exit(main())
