#!/usr/bin/env python3
"""Supported isolated candidate unit; never select or enable the original service."""
import argparse
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import json

spec = importlib.util.spec_from_file_location('runtime', Path(__file__).with_name('runtime-handoff.py'))
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)
require = runtime.require


def systemctl(*args):
    result = subprocess.run(['systemctl', '--user', *args], capture_output=True, text=True, timeout=45)
    require(result.returncode == 0, 'launcher_service_command_failed')
    return result.stdout


def unit_quote(value, command=False):
    require('\n' not in value and '\r' not in value and '\x00' not in value, 'launcher_path_invalid')
    value = value.replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%')
    if command:
        value = value.replace('$', '$$')
    return '"' + value + '"'


def unit_bytes(work, plan):
    helper = str(Path(plan['package']) / 'libexec/runtime-launcher.py')
    return ('[Unit]\nDescription=Harklight isolated migration candidate\n'
            '[Service]\nType=exec\nUMask=0077\nRestart=no\n'
            'RuntimeMaxSec=900\nTimeoutStartSec=90\nTimeoutStopSec=30\nKillMode=control-group\n'
            'WorkingDirectory=' + unit_quote(str(work)) + '\n'
            'ExecStart=/usr/bin/python3 -I -B ' + unit_quote(helper, command=True) + ' run ' + unit_quote(str(work), command=True) + '\n').encode()


def install(work):
    # All checks and the durable possibly-served cutoff precede unit creation.
    plan = runtime.seal(work)
    binding = runtime.handoff.read(work / 'candidate.json')
    unit_dir = Path(binding['backup']['unit_dir'])
    require(unit_dir.is_dir() and not unit_dir.is_symlink(), 'launcher_unit_directory_missing')
    path = unit_dir / runtime.UNIT
    require(not os.path.lexists(unit_dir / (runtime.UNIT + '.d')), 'launcher_unexpected_dropins')
    content = unit_bytes(work, plan)
    if path.exists() or path.is_symlink():
        runtime.handoff.private(path)
        require(path.read_bytes() == content, 'launcher_unit_changed')
        runtime.handoff.sync_existing(path)
    else:
        runtime.write_overlay(path, content)
    systemctl('daemon-reload')
    actual = dict(line.split('=', 1) for line in systemctl('show', runtime.UNIT,
                  '--property=FragmentPath,DropInPaths').splitlines() if '=' in line)
    require(actual.get('FragmentPath') == str(path) and actual.get('DropInPaths') == '',
            'launcher_loaded_unit_mismatch')
    return plan


def run(work):
    # Executed by systemd for every invocation. No shell sources migrator.env;
    # the clean environment carries only basic OS values and actual invocation.
    invocation = os.environ.get('INVOCATION_ID', '')
    require(re.fullmatch('[0-9a-f]{32}', invocation) is not None, 'launcher_systemd_invocation_required')
    ready = runtime.begin_invocation(work)
    plan = runtime.handoff.read(work / 'runtime-config.json')
    env = {key: os.environ[key] for key in ('PATH', 'HOME', 'LANG', 'LC_ALL', 'TMPDIR') if key in os.environ}
    env['INVOCATION_ID'] = invocation
    script = '''set -ae
source "$1"
export ATTENTION_SERVER_POSTGRES_READY_FILE="$3"
export INVOCATION_ID="$4"
exec "$2" start
'''
    os.execve('/bin/bash', ['bash', '--noprofile', '--norc', '-c', script, 'isolated-runtime',
        str(work / 'runtime.env'), str(Path(plan['package']) / 'bin/attention_server'), ready, invocation], env)


def stopped():
    state = dict(line.split('=', 1) for line in systemctl('show', runtime.UNIT,
                 '--property=ActiveState,MainPID').splitlines() if '=' in line)
    require(state.get('MainPID') == '0' and state.get('ActiveState') in ('inactive', 'failed'),
            'launcher_stop_unproven')
    return {'result': 'stopped', 'main_pid': 0, 'rollback': 'forbidden-after-cutoff'}


def start(work):
    install(work)
    try:
        state = dict(line.split('=', 1) for line in systemctl('show', runtime.UNIT,
                     '--property=ActiveState,MainPID').splitlines() if '=' in line)
        if state.get('ActiveState') in ('inactive', 'failed') and state.get('MainPID') == '0':
            systemctl('start', runtime.UNIT)
        else:
            require(state.get('ActiveState') in ('active', 'activating'), 'launcher_service_state_ambiguous')
        deadline = time.monotonic() + 90
        while True:
            current = runtime.service_state()
            ready = work / 'attempts' / current['InvocationID'] / 'ready.json'
            if ready.exists():
                return runtime.accept_ready(work)
            require(time.monotonic() < deadline, 'launcher_ready_timeout')
            time.sleep(0.5)
    except BaseException:
        # Stop the whole unit on failed acknowledgement, but never infer that it
        # was unserved. The cutoff and database remain for repair forward.
        systemctl('stop', runtime.UNIT)
        stopped()
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=('start', 'run', 'status', 'stop'))
    parser.add_argument('work', type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        require(args.work.is_absolute(), 'launcher_absolute_work_required')
        if args.operation == 'run':
            run(args.work)
            raise AssertionError('exec returned')
        if args.operation == 'start':
            result = start(args.work)
        elif args.operation == 'stop':
            # No database read is needed to stop a failed runtime. Require this
            # unit's exact previously recorded bytes before controlling it.
            plan = runtime.handoff.read(args.work / 'runtime-config.json')
            binding = runtime.handoff.read(args.work / 'candidate.json')
            path = Path(binding['backup']['unit_dir']) / runtime.UNIT
            runtime.handoff.private(path)
            require(path.read_bytes() == unit_bytes(args.work, plan), 'launcher_unit_changed')
            systemctl('stop', runtime.UNIT)
            result = stopped()
        else:
            result = runtime.accept_ready(args.work)
        print(json.dumps(result, sort_keys=True))
        return 0
    except (runtime.handoff.Refusal, runtime.package.archive.Refusal) as error:
        code = str(error)
    except (OSError, ValueError, KeyError, TypeError, runtime.driver.CommandFailure, subprocess.TimeoutExpired):
        code = 'launcher_unavailable'
    sys.stderr.write('harklight-postgres: ' + code + '; preserve destination and cutoff for repair; do not restore\n')
    return 2


if __name__ == '__main__':
    sys.exit(main())
