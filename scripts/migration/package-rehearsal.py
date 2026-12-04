#!/usr/bin/env python3
"""Private synthetic CI package smoke; emits counts/timings, never source values."""
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import time
from urllib.parse import urlparse

package = Path(sys.argv[1]).resolve(strict=True)
root = Path(sys.argv[2]).resolve()
assert not root.exists(), 'requires fresh scratch'
url = urlparse(os.environ['HARKLIGHT_MIGRATOR_URL'])
assert url.hostname in ('127.0.0.1', 'localhost') and url.path == '/migration_package'
root.mkdir(mode=0o700)
os.umask(0o077)
env = dict(os.environ, ATTENTION_SERVER_ENABLE='0', ERL_FLAGS='+S 2:2')
timings = {}


def command(name, args):
    start = time.monotonic()
    result = subprocess.run([str(a) for a in args], env=env, capture_output=True, timeout=600)
    timings[name] = round((time.monotonic() - start) * 1000)
    # Raw diagnostics stay private, including on failure.
    (root / (name + '.stdout')).write_bytes(result.stdout)
    (root / (name + '.stderr')).write_bytes(result.stderr)
    if result.returncode:
        # The CLI deliberately emits a redacted atom, not database diagnostics.
        # Publish only that exact bounded line shape; never forward raw stderr.
        codes = re.findall(rb'^Migration refused: ([a-z][a-z0-9_]{0,95})\r?$',
                           result.stderr, re.MULTILINE)
        code = codes[-1].decode('ascii') if codes else 'unclassified'
        raise RuntimeError(f'{name} failed with exit {result.returncode}; code={code}; private log retained')
    return json.loads(result.stdout.splitlines()[-1])


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def inventory(path):
    return {str(p.relative_to(path)): (p.stat().st_size, digest(p))
            for p in path.rglob('*') if p.is_file()}


def size(path):
    return sum(p.stat().st_size for p in path.rglob('*') if p.is_file())


source = root / 'source'
compatibility = package / 'fixtures/compatibility/run.sh'
env['HARKLIGHT_FIXTURE_DIR'] = str(source)
env['HARKLIGHT_FIXTURE_CODE'] = str(package / 'fixtures/compatibility')
env['HARKLIGHT_REHEARSAL_SEED'] = str(Path(__file__).resolve().with_name('seed-history.exs'))
env['HARKLIGHT_REHEARSAL_MESSAGES'] = '300'
seed = command('seed', [package / 'bin/attention_server', 'eval',
    'Code.require_file(System.fetch_env!("HARKLIGHT_REHEARSAL_SEED"))'])
assert seed['result'] == 'pass' and seed['additional_messages'] == 300
baseline = json.loads((source / 'manifest.json').read_text())
assert baseline['schema'] == 2
certs = source / 'certs'
(source / 'person-id').write_text(baseline['people'][0] + '\n')
(source / 'server.env').write_text('\n'.join(
    f"ATTENTION_SERVER_{key}='{certs / filename}'"
    for key, filename in [('CERTFILE', 'server.pem'), ('KEYFILE', 'server.key'), ('CACERTFILE', 'ca.pem')]))
material = {'server.env': str(source / 'server.env'), 'person-id': str(source / 'person-id'),
            'owner/identity.pem': str(certs / 'expired.pem'), 'owner/identity.key': str(certs / 'expired.key')}
material.update({f'tls/{name}': str(certs / name) for name in ('server.pem', 'server.key', 'ca.pem', 'ca.key')})
for destination in material.values():
    Path(destination).chmod(0o600)
material_file = root / 'material-map.json'
material_file.write_text(json.dumps(material))
backup = root / 'backup'
shutil.copytree(source, backup)
original = inventory(backup)
cli = package / 'bin/harklight-migration'
bundle = root / 'bundle'
receipt = root / 'receipt.json'
assert command('capabilities', [cli, 'capabilities'])['migration_ready'] is False
assert command('export', [cli, 'export', '--source', source / 'relay.sqlite3', '--output', bundle,
    '--supervisor', 'synthetic CI fixture', '--stopped-evidence', 'fixture process exited',
    '--material-map', material_file])['bundle_version'] == 2
assert command('verify', [cli, 'verify', bundle])['bundle_version'] == 2
args = ['--bundle', bundle, '--receipt', receipt]
# Prepare the same empty destination through the package's explicit schema API.
# The test-only trigger pauses the first people batch after raw facts committed.
env['HARKLIGHT_REHEARSAL_BUNDLE'] = str(bundle)
env['HARKLIGHT_REHEARSAL_RECEIPT'] = str(receipt)
prepare = '''
Application.ensure_all_started(:crypto)
Application.ensure_all_started(:postgrex)
{:ok, identity} = AttentionServer.Migration.ImportReceipt.open(
  System.fetch_env!("HARKLIGHT_REHEARSAL_RECEIPT"), System.fetch_env!("HARKLIGHT_REHEARSAL_BUNDLE"))
{:ok, options} = AttentionServer.Migration.Connection.options(System.get_env())
{:ok, _} = AttentionServer.Migration.PrepareSchema.run(options, identity)
IO.puts(AttentionServer.JSON.encode!(%{"result" => "prepared"}))
'''
assert command('prepare-interruption', [package / 'bin/attention_server', 'eval', prepare])['result'] == 'prepared'
container = os.environ['HARKLIGHT_REHEARSAL_PG_CONTAINER']
assert re.fullmatch(r'[a-f0-9]{12,64}', container)


def sql(statement, *, user='harklight_migrator'):
    result = subprocess.run(['docker', 'exec', container, 'psql', '-X', '-At', '-v',
        'ON_ERROR_STOP=1', '-U', user, '-d', 'migration_package', '-c', statement],
        capture_output=True, timeout=20)
    if result.returncode:
        (root / 'interruption-sql.stderr').write_bytes(result.stderr)
        raise RuntimeError('private interruption SQL failed')
    return result.stdout.decode().strip()


sql('''CREATE FUNCTION public.migration_rehearsal_pause() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF (SELECT count(*) FROM harklight.people) <> 1 OR
     NOT EXISTS (SELECT 1 FROM harklight.people WHERE id = NEW.id) THEN
    RAISE EXCEPTION 'rehearsal expected one transaction-local inserted person';
  END IF;
  PERFORM pg_sleep(12);
  RETURN NEW;
END $$;
CREATE TRIGGER migration_rehearsal_pause AFTER INSERT ON harklight.people
FOR EACH ROW EXECUTE FUNCTION public.migration_rehearsal_pause();''')
with (root / 'interrupted.stdout').open('wb') as out, (root / 'interrupted.stderr').open('wb') as err:
    process = subprocess.Popen([str(cli), 'import', *map(str, args)], env=env,
                               stdout=out, stderr=err, start_new_session=True)
    try:
        deadline = time.monotonic() + 120
        while True:
            if process.poll() is not None:
                raise RuntimeError('import exited before the controlled interruption')
            if sql("SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND pid<>pg_backend_pid() AND wait_event='PgSleep'") == '1':
                break
            if time.monotonic() >= deadline:
                raise RuntimeError('import did not reach the bounded interruption point')
            time.sleep(0.1)
        # PgSleep is reached only after the AFTER INSERT trigger has asserted
        # the importing transaction sees its newly written row. Other sessions
        # must still see zero, both here and after the killed batch rolls back.
        committed = int(sql("SELECT last_ordinal FROM harklight.import_checkpoints WHERE family='records'"))
        assert committed > 0
        assert sql('SELECT count(*) FROM harklight.people') == '0'
        os.killpg(process.pid, signal.SIGKILL)
        process.wait(timeout=15)
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=15)
# Wait only for this killed test process's server transaction to roll back.
deadline = time.monotonic() + 20
while sql('SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND pid<>pg_backend_pid()') != '0':
    if time.monotonic() >= deadline:
        raise RuntimeError('interrupted transaction did not disconnect')
    time.sleep(0.1)
assert int(sql("SELECT last_ordinal FROM harklight.import_checkpoints WHERE family='records'")) == committed
assert sql('SELECT count(*) FROM harklight.people') == '0'
assert sql("SELECT phase || ':' || (manifest_sha256 IS NULL)::text FROM harklight.import_state") == 'loading:true'
sql('DROP TRIGGER migration_rehearsal_pause ON harklight.people; DROP FUNCTION public.migration_rehearsal_pause();')
loaded = command('import', [cli, 'import', *args])
assert loaded['phase'] == 'loading' and loaded['validation_sha256'] is None
assert command('import-repeat', [cli, 'import', *args]) == loaded
validated = command('validate', [cli, 'validate', *args])
assert validated['phase'] == 'validated' and len(validated['validation_sha256']) == 64
assert command('validate-repeat', [cli, 'validate', *args]) == validated
resumed = command('lost-response-retry', [cli, 'import', *args])
assert resumed['phase'] == 'validated' and resumed['validation_sha256'] == validated['validation_sha256']
assert command('status', [cli, 'status', '--receipt', receipt])['phase'] == 'validated'
prepared = command('prepare-bulk-seen', [cli, 'prepare-bulk-seen', *args])
assert prepared['phase'] == 'validated' and prepared['validation_sha256'] == validated['validation_sha256']
accounts = prepared['report']['bulk_seen_preparation']
assert any(row['account'] == baseline['people'][0] and row['outcome'] in ('verified', 'reconciled')
           for row in accounts)
assert command('prepare-bulk-seen-repeat', [cli, 'prepare-bulk-seen', *args]) == prepared
assert inventory(source) == original and inventory(backup) == original
# Reopen only a new restored copy, keeping the backup and captured source intact.
restored = root / 'restored'
shutil.copytree(backup, restored)
assert command('rollback-history', [compatibility, package, restored, 'verify'])['result'] == 'pass'
assert inventory(backup) == original
build = (package / 'BUILD_INFO').read_text()
commit = next(line.split('=', 1)[1] for line in build.splitlines() if line.startswith('source_commit='))
assert 'source_status=\n' in build
report = {'result': 'pass', 'scope': 'packaged-staged-import-and-format32-rollback',
          'source_commit': commit, 'manifest_schema': 2,
          'source_observations': len(baseline['observations']), 'phase': 'validated',
          'workload': {'additional_messages': seed['additional_messages'],
                       'text_bytes_per_message': seed['text_bytes_per_message']},
          'activation': False, 'timings_ms': timings,
          'interruption': {'signal': 'SIGKILL', 'committed_source_records': committed,
                           'people_inside_transaction': 1, 'people_after_rollback': 0, 'resumed': True},
          'file_bytes': {'source': size(source), 'backup': size(backup), 'bundle': size(bundle),
                         'material': size(Path(str(receipt) + '.material'))},
          'limits': ['synthetic 300-message measurement, not a capacity forecast',
                     'PostgreSQL client-history parity is a separate gate']}
(root / 'safe-report.json').write_text(json.dumps(report, indent=2) + '\n')
print(json.dumps(report))

# Separate packaged startup smoke on the disposable, already-prepared target.
# The invocation IDs are synthetic. This does not exercise the installer unit
# or replace the actual three-client rehearsal.
runtime_password = root / 'runtime-password'
runtime_password.write_text('synthetic-runtime-password')
env.update(ATTENTION_SERVER_STORE_BACKEND='postgres',
           ATTENTION_SERVER_POSTGRES_URL=f'postgres://harklight@127.0.0.1:{url.port}/migration_package',
           ATTENTION_SERVER_POSTGRES_PASSWORD_FILE=str(runtime_password))
sql('''GRANT USAGE ON SCHEMA harklight TO harklight;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA harklight TO harklight;
REVOKE INSERT, UPDATE, DELETE ON harklight.schema_migrations, harklight.import_state,
  harklight.server_identity, harklight.serve_publication FROM harklight;''')


def durable_json(path, value):
    temporary = path.with_suffix('.new')
    with temporary.open('x') as f:
        json.dump(value, f)
        f.flush()
        os.fsync(f.fileno())
    temporary.replace(path)
    directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


material_receipt = root / 'installed-material.json'
material_identity = {key: validated[key] for key in
                     ['contract_version', 'import_id', 'source_sha256', 'schema_sha256', 'validation_sha256']}
durable_json(material_receipt, dict(material_identity,
    material_manifest_sha256=validated['material']['manifest_sha256'],
    files=[{'path': path, 'destination': destination} for path, destination in sorted(material.items())]))
serve_args = [*args, '--validation-sha256', validated['validation_sha256'],
              '--installed-material-receipt', material_receipt]
prospective = command('prepare-serve', [cli, 'prepare-serve', *serve_args])
assert prospective['phase'] == 'validated'
durable_json(root / 'prepare-serve.json', prospective)
command('activate', [cli, 'activate', *serve_args, '--prepared-sha256', prospective['serve_validation_sha256']])
active = command('serve-status', [cli, 'serve-status', '--receipt', receipt])
assert active['phase'] == 'active'
publication = {key: value for key, value in active.items() if key not in ('command', 'phase')}
assert publication == {key: value for key, value in prospective.items() if key not in ('command', 'phase')}

candidate = {'source_commit': commit, 'version': next(line.split('=', 1)[1] for line in build.splitlines()
              if line.startswith('version=')), 'archive_sha256': digest(Path(sys.argv[3]))}
identity_file = root / 'serve-identity.json'
identity = {'contract_version': 1, 'possibly_served': True, 'publication': publication, 'candidate': candidate}
durable_json(identity_file, identity)
ready_file = root / 'ready.json'


def replace_fixture_publication_digest(previous, replacement):
    assert all(re.fullmatch(r'[a-f0-9]{64}', value) for value in (previous, replacement))
    # A restored fixture can have a different immutable publication. Model
    # that replacement in one transaction with the named trigger restored
    # before any runtime connection can observe the different digest.
    updated = sql(f"""BEGIN;
        SET LOCAL lock_timeout = '5s';
        ALTER TABLE harklight.serve_publication DISABLE TRIGGER serve_publication_transition;
        UPDATE harklight.serve_publication
        SET serve_validation_sha256 = decode('{replacement}', 'hex')
        WHERE singleton AND serve_validation_sha256 = decode('{previous}', 'hex')
        RETURNING encode(serve_validation_sha256, 'hex');
        ALTER TABLE harklight.serve_publication ENABLE TRIGGER serve_publication_transition;
        COMMIT;""")
    assert replacement in updated.splitlines(), 'expected one fixture publication replacement'


def startup(invocation_id, cutoff, *, verify_reconnect=False):
    durable_json(identity_file, cutoff)
    with socket.socket() as device, socket.socket() as web:
        device.bind(('127.0.0.1', 0))
        web.bind(('127.0.0.1', 0))
        device_port = device.getsockname()[1]
        web_port = web.getsockname()[1]
    runtime = {key: value for key, value in env.items() if not key.startswith('HARKLIGHT_MIGRATOR_')}
    runtime.update(ATTENTION_SERVER_ENABLE='1', ATTENTION_SERVER_POSTGRES_SERVE_MODE='isolated',
                   ATTENTION_SERVER_POSTGRES_IDENTITY_FILE=str(identity_file),
                   ATTENTION_SERVER_POSTGRES_READY_FILE=str(ready_file), INVOCATION_ID=invocation_id,
                   ATTENTION_SERVER_PORT=str(device_port), ATTENTION_SERVER_DASHBOARD_PORT=str(web_port),
                   ATTENTION_SERVER_CERTFILE=material['tls/server.pem'],
                   ATTENTION_SERVER_KEYFILE=material['tls/server.key'],
                   ATTENTION_SERVER_CACERTFILE=material['tls/ca.pem'],
                   ATTENTION_SERVER_PUBLIC_BASE_URL=f'https://relay.test:{web_port}',
                   ATTENTION_SERVER_APNS_KEY_PATH=str(root / 'unused-provider-key'),
                   ATTENTION_SERVER_APNS_KEY_ID='synthetic-key',
                   ATTENTION_SERVER_APNS_TEAM_ID='synthetic-team',
                   ATTENTION_SERVER_PUSH_RELAY_URL='https://127.0.0.1:9')

    def check(port, expected, client=False):
        certificate = ['--cert', str(certs / 'a2.pem'), '--key', str(certs / 'a2.key')] if client else []
        result = subprocess.run(['curl', '--silent', '--show-error', '--noproxy', '*', '--max-time', '10',
            '--resolve', f'relay.test:{port}:127.0.0.1', '--cacert', material['tls/ca.pem'],
            *certificate, '--output', os.devnull, '--write-out', '%{http_code}',
            f'https://relay.test:{port}/v2/me'], capture_output=True, timeout=12)
        assert result.returncode == 0 and result.stdout == str(expected).encode(), 'packaged TLS request failed'

    with (root / f'serve-{invocation_id}.log').open('wb') as log:
        server = subprocess.Popen([str(package / 'bin/attention_server'), 'start'], env=runtime,
                                  stdout=log, stderr=log, start_new_session=True)
        try:
            if cutoff != identity:
                assert server.wait(timeout=30) != 0
                assert not ready_file.exists()
                return

            deadline = time.monotonic() + 45
            expected = {'contract_version': 1, 'backend': 'postgres', 'pid': server.pid,
                        'invocation_id': invocation_id, 'publication': publication, 'candidate': candidate}
            while True:
                assert server.poll() is None, 'packaged Server exited before readiness'
                if ready_file.exists() and json.loads(ready_file.read_text()) == expected:
                    break
                assert time.monotonic() < deadline, 'packaged Server readiness timed out'
                time.sleep(0.1)
            check(device_port, 200, client=True)
            check(web_port, 401)
            if verify_reconnect:
                # Simulate a different restored publication before recycling
                # every runtime socket. The old server must withdraw readiness.
                original_digest = publication['serve_validation_sha256']
                different_digest = ('0' if original_digest[0] != '0' else '1') + original_digest[1:]
                replace_fixture_publication_digest(original_digest, different_digest)
                try:
                    closed = sql("""SELECT pg_terminate_backend(pid, 5000)
                        FROM pg_stat_activity
                        WHERE datname = current_database() AND usename = 'harklight'""", user='fixture')
                    assert closed.splitlines() and all(row == 't' for row in closed.splitlines())
                    server.wait(timeout=30)
                    assert not ready_file.exists()
                    for port in (device_port, web_port):
                        with socket.socket() as probe:
                            probe.settimeout(1)
                            assert probe.connect_ex(('127.0.0.1', port)) != 0
                finally:
                    replace_fixture_publication_digest(different_digest, original_digest)
        finally:
            if server.poll() is None:
                os.killpg(server.pid, signal.SIGTERM)
                try:
                    server.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    os.killpg(server.pid, signal.SIGKILL)
                    server.wait(timeout=15)


ready_file.write_text(json.dumps({'invocation_id': '0' * 32}))
startup('1' * 32, dict(identity, candidate=dict(candidate, source_commit='0' * 40)))
ready_file.write_text(json.dumps({'invocation_id': '0' * 32}))
startup('4' * 32, dict(identity, publication=dict(publication, serve_validation_sha256='0' * 64)))
startup('2' * 32, identity)
ready_file.write_text(json.dumps({'invocation_id': '2' * 32}))
startup('3' * 32, identity, verify_reconnect=True)
assert inventory(source) == original and inventory(backup) == original
print(json.dumps({'result': 'pass', 'scope': 'packaged-postgres-startup-and-restart',
                  'source_commit': commit, 'device_me': 200, 'unsigned_web_me': 401,
                  'mismatched_reconnect_refused': True, 'synthetic_systemd_invocations': True}))
