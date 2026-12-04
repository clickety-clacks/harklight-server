#!/usr/bin/env python3
"""Real packaged publication commands on the private CI staged-import fixture.

This is component integration, not installer, systemd, or client-rehearsal proof.
It neither changes the capability refusal nor starts a Server.
"""
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
from urllib.parse import urlparse

os.umask(0o077)
package, work = (Path(p).resolve(strict=True) for p in sys.argv[1:3])
url = urlparse(os.environ['HARKLIGHT_MIGRATOR_URL'])
assert url.hostname in ('localhost', '127.0.0.1') and url.path == '/migration_package'
validated = json.loads((work / 'validate.stdout').read_bytes().splitlines()[-1])
prepared = json.loads((work / 'prepare-bulk-seen.stdout').read_bytes().splitlines()[-1])
(work / 'validate.json').write_text(json.dumps(validated))
(work / 'preparation-accounts.json').write_text(json.dumps(
    sorted(row['account'] for row in prepared['report']['bulk_seen_preparation'])))


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


def run(name, args, expected=0):
    result = subprocess.run([str(a) for a in args], capture_output=True, timeout=360, check=False)
    (work / (name + '.stdout')).write_bytes(result.stdout)
    (work / (name + '.stderr')).write_bytes(result.stderr)
    assert result.returncode == expected, name + ': private command failed; raw log retained privately'
    return result.stdout


# This fixture's database is provided by CI, not installer setup. Exercise the
# supported grant commands but do not count this configuration as installer proof.
config = work / 'publication-component-config'
(config / 'state').mkdir(parents=True, mode=0o700)
(config / 'postgres').mkdir(mode=0o700)
password = config / 'runtime-password'
password.write_text('synthetic-runtime-password')
runtime_env = {'ATTENTION_SERVER_POSTGRES_URL': f'postgres://harklight@127.0.0.1:{url.port}/migration_package',
               'ATTENTION_SERVER_POSTGRES_PASSWORD_FILE': str(password)}
os.environ.update(runtime_env)
for path, values in [(config / 'state/postgres.env', runtime_env), (config / 'postgres/migrator.env',
    {key: os.environ[key] for key in ('HARKLIGHT_MIGRATOR_URL', 'HARKLIGHT_MIGRATOR_PASSWORD_FILE')})]:
    path.write_text(''.join('export ' + key + '=' + shlex.quote(value) + '\n' for key, value in values.items()))
for command in ('apply-grants', 'verify-roles'):
    run(command, [package / 'bin/harklight-postgres', command, '--root', config])
run('install-publication-material', [sys.executable, '-I', '-B', package / 'libexec/installed-material.py',
    work / 'validate.json', work / 'material-map.json', work, 'install'])

driver = module('publication_driver', package / 'libexec/serve-driver.py')
cli = package / 'bin/harklight-migration'
calls = []


def lose_commit_reply(role, command, args):
    calls.append((role, command))
    response = driver.invoke(work, cli, role, command, args)
    if command == 'activate':
        # The real command committed. Simulate death before the installer can
        # save that response; no SQL or fake backend response establishes active.
        raise driver.CommandFailure()
    return response


try:
    driver.run(work, lose_commit_reply, driver.verify_installed)
    raise AssertionError('expected interrupted activation reply')
except driver.CommandFailure:
    pass
assert calls == [('runtime', 'serve-status'), ('migrator', 'prepare-serve'),
                 ('runtime', 'serve-status'), ('migrator', 'activate')]
assert not (work / 'activation.json').exists()
expected = (work / 'prepare-serve.json').read_bytes()
recovered = json.loads(run('publication-recovery', [sys.executable, '-I', '-B',
    package / 'libexec/serve-driver.py', work, cli]))
assert recovered['action'] == 'verify_active'
assert (work / 'prepare-serve.json').read_bytes() == expected
assert recovered['publication']['validation_sha256'] == validated['validation_sha256']
assert recovered['publication']['serve_validation_sha256'] != validated['validation_sha256']

restore = module('publication_restore', package / 'libexec/format32-recovery.py')
active = json.loads((work / 'activation.json').read_text())
assert restore.publication_expected(work, active) == recovered['publication']
changed = json.loads(expected)
changed['serve_validation_sha256'] = '0' * 64
(work / 'prepare-serve.json').write_text(json.dumps(changed))
run('publication-mismatch', [sys.executable, '-I', '-B', package / 'libexec/serve-driver.py', work, cli], 2)
try:
    restore.publication_expected(work, active)
    raise AssertionError('restore must reject changed prospective publication')
except restore.archive.Refusal:
    pass
(work / 'prepare-serve.json').write_bytes(expected)
assert json.loads(run('publication-repeat', [sys.executable, '-I', '-B',
    package / 'libexec/serve-driver.py', work, cli])) == recovered
assert not (work / 'serve-identity.json').exists()
report = dict(result='pass', scope='packaged-publication-component', phase='active',
              lost_reply_recovered=True, changed_expected_refused=True, server_started=False,
              installer_rehearsal=False, capability_override=False)
(work / 'publication-component-report.json').write_text(json.dumps(report) + '\n')
print(json.dumps(report))
