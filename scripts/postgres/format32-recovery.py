#!/usr/bin/env python3
"""Installer backup/restore for an existing, stopped FORMAT32 installation."""

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import uuid

spec = importlib.util.spec_from_file_location("archive", Path(__file__).with_name("format32-backup.py"))
archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(archive)
require = archive.require
UNIT = "harklight-server.service"
HOLD = "99-harklight-migration-hold.conf"
HOLD_BYTES = b"[Service]\nExecCondition=/usr/bin/false\nRestart=no\n"
CANDIDATE_UNIT = "harklight-migration-candidate.service"


def save(path, value):
    path = Path(path)
    partial = path.with_name(path.name + ".partial")
    with open(partial, "wb") as out:
        os.chmod(partial, 0o600)
        out.write(archive.json_bytes(value))
        out.flush()
        os.fsync(out.fileno())
    os.replace(partial, path)
    archive.sync_dir(path.parent)


def read(path):
    with open(path) as source:
        return json.load(source)


def systemctl(*args):
    result = subprocess.run(["systemctl", "--user", *args], capture_output=True, text=True, timeout=30)
    require(result.returncode == 0, "service_observation_or_command_failed")
    return result.stdout.strip()


def stopped():
    fields = dict(line.split("=", 1) for line in systemctl(
        "show", UNIT, "--property=LoadState,ActiveState,MainPID,FragmentPath,UnitFileState").splitlines())
    require(fields.get("LoadState") == "loaded", "server_unit_unavailable")
    require(fields.get("ActiveState") in ("inactive", "failed") and fields.get("MainPID") == "0",
            "server_must_be_stopped")
    return fields


def source_seal(state, required=True):
    main = Path(state) / "relay.sqlite3"
    require(not required or main.is_file(), "format32_source_missing")
    names = [str(main) + suffix for suffix in ("", "-wal", "-shm", "-journal")]
    real = {os.path.realpath(n) for n in names}
    for process in Path("/proc").iterdir():
        if not process.name.isdigit() or process.name == str(os.getpid()):
            continue
        try:
            fds = list((process / "fd").iterdir())
        except (FileNotFoundError, PermissionError):
            continue
        for fd in fds:
            try:
                target = os.path.realpath(os.readlink(fd))
            except (FileNotFoundError, PermissionError):
                continue
            require(target not in real, "source_store_open")
    return {Path(n).name: {"size": os.path.getsize(n), "sha256": archive.file_digest(n)}
            if os.path.exists(n) else None for n in names}


def helper_state(root, state, unit_dir, restoring=False):
    root, state, unit_dir = (Path(p).absolute() for p in (root, state, unit_dir))
    require(root.is_dir() and (restoring or state.is_dir()), "installation_missing")
    require(restoring or (not (root / "postgres").exists() and not (state / "postgres.env").exists()),
            "postgres_recovery_requires_migration_journal")
    return root, state, unit_dir


def hold(unit_dir):
    directory = unit_dir / (UNIT + ".d")
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = directory / HOLD
    if path.exists():
        require(path.read_bytes() == HOLD_BYTES, "service_hold_conflict")
    else:
        with open(path, "xb") as out:
            out.write(HOLD_BYTES)
            out.flush()
            os.fsync(out.fileno())
        archive.sync_dir(directory)
        archive.sync_dir(unit_dir)
    systemctl("daemon-reload")
    stopped()


def work_directory(root, output):
    import hashlib
    key = hashlib.sha256(str(output).encode()).hexdigest()[:24]
    return root / "migration" / ("format32-" + key)


def capture_paths(root, state, package, unit_dir, output, externals):
    captures = [{"name": "state", "path": str(state)}, {"name": "package", "path": str(package)}]
    excluded = [state, root / "releases", root / "postgres", root / "migration", root / "backups"]

    def root_entry(path):
        if path in excluded or path == output or path.name in (".release-install.lock",):
            return
        if any(path in other.parents for other in excluded):
            for child in sorted(path.iterdir()):
                root_entry(child)
        else:
            captures.append({"name": "root-" + str(path.relative_to(root)), "path": str(path)})

    for path in sorted(root.iterdir()):
        root_entry(path)
    captures.append({"name": "service-unit", "path": str(unit_dir / UNIT)})
    dropins = unit_dir / (UNIT + ".d")
    for path in sorted(dropins.iterdir()):
        require(path.is_file() and not path.is_symlink(), "unsupported_service_dropin")
        captures.append({"name": "service-dropin-" + path.name, "path": str(path)})
    seen = {os.path.realpath(c["path"]) for c in captures}
    for path in externals:
        real = os.path.realpath(path)
        if real in seen:
            continue
        require(Path(real).is_file(), "external_file_missing")
        # Configured links need both the link and the original target bytes.
        if Path(path).is_symlink():
            captures.append({"name": "external-link-" + str(len(captures)), "path": path})
        captures.append({"name": "external-" + str(len(captures)), "path": real})
        seen.add(real)
    # A symlink is not a copy of its target. Refuse an otherwise incomplete
    # archive when a tree depends on bytes outside the explicitly captured set.
    roots = [Path(c["path"]) for c in captures]
    directories = [p for p in roots if p.is_dir() and not p.is_symlink()]
    files = {p.resolve() for p in roots if p.is_file() and not p.is_symlink()}
    for root_path in roots:
        candidates = [root_path]
        if root_path.is_dir() and not root_path.is_symlink():
            for parent, dirs, names in os.walk(root_path):
                candidates.extend(Path(parent) / name for name in dirs + names)
        for path in candidates:
            if path.is_symlink() and path.exists():
                target = path.resolve()
                require(target in files or any(target == d or d in target.parents for d in directories),
                        "backup_external_link_target_uncaptured")
    return captures


def backup(root, state, unit_dir, output, externals):
    root, state, unit_dir = helper_state(root, state, unit_dir)
    output = Path(output).absolute()
    work = work_directory(root, output)
    journal_path = work / "backup.json"
    if journal_path.exists():
        journal = read(journal_path)
        require(journal["root"] == str(root) and journal["state"] == str(state)
                and journal["archive"] == str(output) and journal["unit_dir"] == str(unit_dir),
                "backup_identity_mismatch")
        hold(unit_dir)
        require(source_seal(state) == journal["source_seal"], "backup_source_changed")
        if output.exists():
            # Publication may have committed before its result was journaled.
            sha = journal.get("archive_sha256", archive.file_digest(output))
            manifest = archive.verify(output, sha)
            require(manifest["plan"] == read(work / "plan.json"), "backup_identity_mismatch")
            journal.update(archive_sha256=sha, phase="backed-up")
            save(journal_path, journal)
            return {"archive_sha256": sha, "operation_id": journal["operation_id"], "phase": "backed-up"}
    else:
        require(not output.exists(), "backup_already_exists")
        observed = stopped()
        require(observed["FragmentPath"] == str(unit_dir / UNIT), "unsupported_server_unit_location")
        require(not (unit_dir / (UNIT + ".d") / HOLD).exists(), "service_already_held_by_another_operation")
        current = root / "current"
        require(current.is_symlink(), "original_package_selection_missing")
        package = current.resolve(strict=True)
        require(root / "releases" in package.parents and (package / "BUILD_INFO").is_file(), "original_package_missing")
        journal = {"version": 1, "operation_id": str(uuid.uuid4()), "root": str(root), "state": str(state),
                   "unit_dir": str(unit_dir), "archive": str(output), "package": str(package),
                   "current_link": os.readlink(current), "service": observed,
                   "source_seal": source_seal(state), "phase": "holding"}
        work.mkdir(mode=0o700, parents=True)
        archive.sync_dir(work.parent)
        archive.sync_dir(root)
        save(journal_path, journal)
        hold(unit_dir)
    package = Path(journal["package"])
    plan = {"contract_version": 1, "operation_id": journal["operation_id"],
            "metadata": journal, "captures": capture_paths(root, state, package, unit_dir, output, externals)}
    if (work / "plan.json").exists():
        require(read(work / "plan.json") == plan, "backup_plan_changed")
    else:
        save(work / "plan.json", plan)
    result = archive.create(plan, output)
    stopped()
    require(source_seal(state) == journal["source_seal"], "backup_source_changed")
    journal.update(archive_sha256=result["archive_sha256"], phase="backed-up")
    save(journal_path, journal)
    return {**result, "phase": "backed-up"}


def verify_backup(root, state, unit_dir, output, pristine=False):
    """Read-only admission, including after this migration created PostgreSQL."""
    root, state, unit_dir, output = (Path(p).absolute() for p in (root, state, unit_dir, output))
    work = work_directory(root, output)
    journal = read(work / "backup.json")
    require(journal["root"] == str(root) and journal["state"] == str(state)
            and journal["unit_dir"] == str(unit_dir) and journal["archive"] == str(output)
            and journal["phase"] == "backed-up", "backup_identity_mismatch")
    manifest = archive.verify(output, journal["archive_sha256"])
    require(manifest["plan"] == read(work / "plan.json")
            and manifest["plan"]["operation_id"] == journal["operation_id"], "backup_identity_mismatch")
    observed = stopped()
    require(observed["FragmentPath"] == journal["service"]["FragmentPath"], "server_unit_changed")
    require((unit_dir / (UNIT + ".d") / HOLD).read_bytes() == HOLD_BYTES, "service_hold_missing")
    require(source_seal(state) == journal["source_seal"], "backup_source_changed")
    require(os.readlink(root / "current") == journal["current_link"], "original_package_selection_changed")
    captures = manifest["plan"]["captures"]
    for index, capture in enumerate(captures):
        if not pristine and capture["name"] not in ("package", "service-unit"):
            continue
        prefix = "payload/" + str(index)
        rows = [r for r in manifest["inventory"] if r["member"] == prefix or r["member"].startswith(prefix + "/")]
        require(matches(Path(capture["path"]), rows), "original_package_or_unit_changed")
    return {"contract_version": 1, "operation_id": journal["operation_id"],
            "archive": str(output), "archive_sha256": journal["archive_sha256"],
            "root": str(root), "state": str(state), "unit_dir": str(unit_dir)}


def matches(path, rows):
    if not os.path.lexists(path):
        return False
    actual = archive.inventory([path])
    expected = []
    for row in rows:
        row = dict(row)
        row["member"] = "payload/0" + row["member"][len(rows[0]["member"]):]
        expected.append(row)
    return actual == expected


def sync_tree(path):
    if path.is_symlink():
        return
    if path.is_dir():
        for child in path.iterdir():
            sync_tree(child)
        archive.sync_dir(path)
    else:
        with open(path, "rb") as source:
            os.fsync(source.fileno())


def copy_capture(source, target, rows):
    if source.is_symlink():
        target.symlink_to(os.readlink(source))
    elif source.is_dir():
        shutil.copytree(source, target, symlinks=True)
    else:
        shutil.copy2(source, target)
    prefix = rows[0]["member"]
    for row in rows:
        suffix = row["member"][len(prefix):].lstrip("/")
        path = target / suffix if suffix else target
        os.chown(path, row["uid"], row["gid"], follow_symlinks=False)
    sync_tree(target)
    archive.sync_dir(target.parent)


def remove_copy(path):
    if path.is_symlink() or not path.is_dir():
        path.unlink()
    else:
        shutil.rmtree(path)


def destination_stop(setup, data, unit_dir):
    """Use the recorded toolchain and independently observe both supervisors."""
    if setup["service"]:
        systemctl("stop", "harklight-postgres.service")
        fields = dict(line.split("=", 1) for line in systemctl(
            "show", "harklight-postgres.service", "--property=ActiveState,MainPID").splitlines())
        require(fields.get("ActiveState") in ("inactive", "failed") and fields.get("MainPID") == "0",
                "postgres_stop_unproven")
    if not (data / "PG_VERSION").exists():
        require(not (data / "postmaster.pid").exists(), "postgres_stop_unproven")
        return
    ctl = str(Path(setup["pg_bin"]) / "pg_ctl")
    result = subprocess.run([ctl, "-D", str(data), "status"], capture_output=True, timeout=15)
    if result.returncode == 0:
        result = subprocess.run([ctl, "-D", str(data), "-m", "fast", "-w", "-t", "30", "stop"],
                                capture_output=True, timeout=40)
        require(result.returncode == 0, "postgres_stop_unproven")
    result = subprocess.run([ctl, "-D", str(data), "status"], capture_output=True, timeout=15)
    require(result.returncode == 3 and not (data / "postmaster.pid").exists(), "postgres_stop_unproven")


def destination_hold(unit_dir):
    path = unit_dir / "harklight-postgres.service.d" / HOLD
    path.parent.mkdir(mode=0o700, exist_ok=True)
    if path.exists():
        require(path.read_bytes() == HOLD_BYTES, "postgres_hold_conflict")
    else:
        with open(path, "xb") as out:
            out.write(HOLD_BYTES); out.flush(); os.fsync(out.fileno())
        archive.sync_dir(path.parent); archive.sync_dir(unit_dir)
    systemctl("daemon-reload")


def owned_storage(pgroot, setup):
    require(not pgroot.is_symlink(), "destination_setup_identity_mismatch")
    if not pgroot.exists():
        require(setup["phase"] == "planned", "destination_setup_identity_mismatch")
        return
    marker = pgroot / ".setup-owner.json"
    if marker.exists():
        require(read(marker).get("operation_id") == setup["operation_id"],
                "destination_setup_identity_mismatch")
    else:
        require(setup["phase"] in ("planned", "owned") and not list(pgroot.iterdir()),
                "destination_setup_identity_mismatch")
    # A partial local setup creates no tablespaces or links outside its root.
    for parent, dirs, files in os.walk(pgroot):
        for path in [Path(parent), *(Path(parent) / n for n in dirs + files)]:
            require(not path.is_symlink() and path.lstat().st_uid == setup["uid"],
                    "destination_setup_identity_mismatch")


def inspect_unclaimed_setup(pgroot, setup, unit_dir):
    """Bounded socket-only inspection; always stop before returning or refusing."""
    supervised = setup["service"] and (unit_dir / "harklight-postgres.service").exists()
    if supervised:
        destination_hold(unit_dir)
    stop_setup = dict(setup, service=supervised)
    data = pgroot / "data"
    destination_stop(stop_setup, data, unit_dir)
    if not (data / "PG_VERSION").exists():
        require(setup["phase"] in ("planned", "owned"), "partial_setup_state_inconsistent")
        return
    require((pgroot / "cluster.port").read_text().strip() == str(setup["port"]),
            "partial_setup_connection_mismatch")
    pg_bin = Path(setup["pg_bin"])
    socket = pgroot / "run"
    require(socket.is_dir(), "partial_setup_connection_mismatch")

    def query(db, sql):
        result = subprocess.run([str(pg_bin / "psql"), "--no-psqlrc", "-qtA", "-v", "ON_ERROR_STOP=1",
            "-h", str(socket), "-p", str(setup["port"]), "-U", "harklight_admin", "-d", db, "-c", sql],
            capture_output=True, text=True, timeout=15)
        require(result.returncode == 0, "partial_setup_inspection_failed")
        return result.stdout.strip()

    # The temporary postmaster has its own absolute lifetime even if this
    # restore process is killed. It never binds TCP or starts the Server.
    with open(pgroot / "restore-inspection.log", "ab") as log:
        process = subprocess.Popen(["timeout", "--signal=TERM", "--kill-after=5s", "90s",
            str(pg_bin / "postgres"), "-D", str(data), "-h", "", "-k", str(socket),
            "-p", str(setup["port"])], stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 30
            while True:
                ready = subprocess.run([str(pg_bin / "pg_isready"), "-h", str(socket),
                    "-p", str(setup["port"]), "-t", "1"], capture_output=True, timeout=3)
                if ready.returncode == 0:
                    break
                require(process.poll() is None and time.monotonic() < deadline,
                        "partial_setup_inspection_failed")
                time.sleep(0.1)
            require(query("postgres", "show data_directory") == str(data), "partial_setup_connection_mismatch")
            databases = query("postgres", "select datname from pg_database order by datname").splitlines()
            require(set(databases) <= {"template0", "template1", "postgres", "harklight"},
                    "partial_setup_contains_application_data")
            for db in ("postgres", "harklight"):
                if db in databases:
                    count = query(db, """select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
                        where n.nspname not in ('pg_catalog','information_schema') and n.nspname not like 'pg_toast%'
                        and c.relkind in ('r','p','v','m','S','f')""")
                    require(count == "0", "partial_setup_contains_application_data")
        finally:
            try:
                destination_stop(stop_setup, data, unit_dir)
            finally:
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.terminate()
                    process.wait(timeout=10)
            destination_stop(stop_setup, data, unit_dir)


def candidate_unserved(unit_dir, migration):
    """A missing cutoff cannot make a previously startable unit safe to restore."""
    require(not os.path.lexists(unit_dir / CANDIDATE_UNIT)
            and not os.path.lexists(unit_dir / (CANDIDATE_UNIT + '.d')),
            'candidate_service_preserve_for_repair')
    require(not any((migration / name).exists() for name in
                    ('serve-identity.json', 'attempts', 'ready.json', 'activate.json', 'done.activate')),
            'serve_attempt_preserve_for_repair')
    fields = dict(line.split('=', 1) for line in systemctl('show', CANDIDATE_UNIT,
                  '--property=LoadState,ActiveState,MainPID,FragmentPath').splitlines())
    require(fields.get('LoadState') == 'not-found' and fields.get('ActiveState') == 'inactive'
            and fields.get('MainPID') == '0' and fields.get('FragmentPath') == '',
            'candidate_stop_unproven_preserve_for_repair')


def publication_expected(migration, status):
    spec = importlib.util.spec_from_file_location('restore_handoff', Path(__file__).with_name('serve-handoff.py'))
    handoff = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(handoff)
    try:
        expected = handoff.prepared(migration)
        if status.get('phase') == 'active':
            require(handoff.publication(migration, status, {'serve-status'}, 'active') == expected,
                    'destination_active_publication_mismatch')
            if (migration / 'activation.json').exists():
                require(handoff.publication(migration, handoff.read(migration / 'activation.json'),
                                             {'activate', 'serve-status'}, 'active') == expected,
                        'destination_saved_activation_mismatch')
        else:
            require(status.get('phase') == 'validated' and status.get('command') == 'serve-status'
                    and set(status) == handoff.BASE | handoff.META
                    and all(status[k] == v for k, v in handoff.base(migration).items())
                    and not (migration / 'activation.json').exists(),
                    'destination_publication_missing_preserve_for_repair')
        return expected
    except handoff.Refusal:
        raise archive.Refusal('destination_publication_identity_mismatch') from None


def runtime_publication_status(migration, package, state, setup):
    # Use the real runtime-role command before any other database observation
    # when activation might have committed. Check the generated local target;
    # neither password bytes nor connection configuration are printed.
    script = '''set -ae
source "$1"
python3 -c 'import os,sys,urllib.parse
u=urllib.parse.urlsplit(os.environ["ATTENTION_SERVER_POSTGRES_URL"])
assert u.hostname in ("localhost","127.0.0.1") and u.port==int(sys.argv[1])
assert u.username=="harklight" and u.path=="/harklight" and u.password is None' "$4"
exec timeout --signal=TERM --kill-after=10s 60s "$2" serve-status --receipt "$3"
'''
    env = {k: v for k, v in os.environ.items() if not k.startswith(
        ('HARKLIGHT_MIGRATOR_', 'ATTENTION_SERVER_POSTGRES_', 'PG'))}
    result = subprocess.run(['bash', '--noprofile', '--norc', '-c', script, 'restore-serve-status',
        str(state / 'postgres.env'), str(package / 'bin/harklight-migration'),
        str(migration / 'receipt.json'), str(setup['port'])],
        env=env, capture_output=True, text=True, timeout=75)
    require(result.returncode == 0, 'destination_runtime_status_unavailable')
    status = json.loads(result.stdout)
    expected = publication_expected(migration, status)
    return status, expected


def retire_destination(root, state, unit_dir, original, work):
    """Quarantine owned unserved import or unclaimed setup; never discard bytes.

    Active publication requires its previously pinned prospective identity and
    positive absence of candidate admission, independently of a lost reply.
    """
    pgroot = root / "postgres"
    record = work / "destination-restore.json"
    if not (pgroot.exists() or (root / "postgres-setup.json").exists()
            or (state / "postgres.env").exists() or record.exists()):
        return
    require((unit_dir / (UNIT + ".d") / HOLD).read_bytes() == HOLD_BYTES, "service_hold_missing")
    migration = root / "migration" / ("convert-" + original["operation_id"])
    require((migration / "migration.json").is_file(), "postgres_recovery_requires_migration_journal")
    candidate_unserved(unit_dir, migration)
    binding = read(migration / "migration.json")
    require(all(binding.get(k) == original[k] for k in
                ("operation_id", "archive", "archive_sha256", "root", "state", "unit_dir")),
            "destination_backup_identity_mismatch")
    observed = stopped()
    require(observed["FragmentPath"] == str(unit_dir / UNIT), "server_unit_changed")
    manifest = archive.verify(original["archive"], original["archive_sha256"])
    for i, capture in enumerate(manifest["plan"]["captures"]):
        if capture["name"] == "service-unit":
            prefix = "payload/" + str(i)
            require(matches(Path(capture["path"]), [r for r in manifest["inventory"]
                    if r["member"] == prefix or r["member"].startswith(prefix + "/")]),
                    "changed_service_preserve_for_repair")
    if record.exists():
        saved = read(record)
        require(saved["backup"] == binding, "destination_backup_identity_mismatch")
        setup = saved["setup"]
        require(saved["status"].get("phase") != "active" or saved.get("publication") is not None,
                "destination_saved_publication_missing")
        if saved.get('publication') is not None:
            require(publication_expected(migration, saved['status']) == saved['publication'],
                    'destination_saved_publication_mismatch')
    else:
        setup = read(root / "postgres-setup.json")
        completed = (migration / "setup.json").is_file()
        if completed:
            require(setup == read(migration / "setup.json") and setup["phase"] == "complete",
                    "destination_setup_identity_mismatch")
        else:
            options = read(migration / "setup-options.json")
            require(setup["phase"] in ("planned", "owned", "unit-written", "started", "complete")
                    and setup["pg_bin"] == os.path.realpath(options["pg_bin"])
                    and all(setup[k] == int(options[k]) for k in ("port", "service")),
                    "destination_setup_identity_mismatch")
        require(setup["root"] == str(root) and setup["state"] == str(state)
                and setup["unit_dir"] == str(unit_dir) and setup["uid"] == os.getuid()
                and setup["gid"] == os.getgid(), "destination_setup_identity_mismatch")
        owned_storage(pgroot, setup)
        candidate = read(migration / "candidate.json")
        require(candidate["backup"] == binding, "destination_candidate_identity_mismatch")
        package = root / "migration" / ("candidate-" + candidate["candidate"]["archive_sha256"]) / "package"
        require(candidate["package"] == str(package) and
                hashlib.sha256(archive.json_bytes(archive.inventory([package]))).hexdigest()
                == candidate["package_inventory_sha256"], "candidate_stage_changed")
        paths = [p for p in (pgroot, root / "postgres-setup.json") if p.exists()]
        for path, field in ((unit_dir / "harklight-postgres.service", "unit_sha256"),
                            (unit_dir / (UNIT + ".d") / "postgres.conf", "dropin_sha256")):
            if path.exists():
                require(setup["service"] and archive.file_digest(path) == setup.get(field),
                        "postgres_service_changed")
                paths.append(path)
            elif completed and setup["service"]:
                require(False, "postgres_service_changed")
        publication = None
        if completed:
            receipt = read(migration / "receipt.json")
            # This is the genuine packaged read-only command with the setup's
            # generated migrator environment, not SQL or a caller-supplied status.
            if any((migration / name).exists() for name in ('prepare-serve.json', 'activation.json', 'runtime.env', 'runtime-config.json')):
                status, publication = runtime_publication_status(migration, package, state, setup)
            else:
                result = subprocess.run(["bash", "--noprofile", "--norc", "-c",
                    'set -a; source "$1"; exec timeout --signal=TERM --kill-after=10s 60s "$2" status --receipt "$3"', "restore-status",
                    str(pgroot / "migrator.env"), str(package / "bin" / "harklight-migration"),
                    str(migration / "receipt.json")], capture_output=True, text=True, timeout=75)
                require(result.returncode == 0, "destination_status_unavailable")
                status = json.loads(result.stdout)
                require(status.get("contract_version") == 1 and status.get("command") == "status"
                        and status.get("phase") in ("loading", "validated")
                        and all(status.get(k) == receipt[k] for k in ("import_id", "source_sha256", "schema_sha256")),
                        "active_or_foreign_destination_preserve_for_repair")
            # Prove that the status belongs to this owned cluster, independently of
            # the TCP connection settings. The local admin is peer-authenticated.
            query = """SELECT json_build_object('data',current_setting('data_directory'),
              'import',(SELECT json_build_object('import_id',import_id,'phase',phase,
              'source_sha256',encode(source_sha256,'hex'),'schema_sha256',encode(schema_sha256,'hex'),
              'validation_sha256',encode(manifest_sha256,'hex')) FROM harklight.import_state WHERE singleton))"""
            result = subprocess.run([str(Path(setup["pg_bin"]) / "psql"), "--no-psqlrc", "-qtA",
                "-v", "ON_ERROR_STOP=1", "-h", str(pgroot / "run"), "-p", str(setup["port"]),
                "-U", "harklight_admin", "-d", "harklight", "-c", query],
                capture_output=True, text=True, timeout=30)
            require(result.returncode == 0, "destination_local_status_unavailable")
            local = json.loads(result.stdout)
            require(local["data"] == str(pgroot / "data") and isinstance(local["import"], dict)
                    and local["import"] == {k: status.get(k) for k in local["import"]},
                    "destination_local_status_mismatch")
            if status['phase'] == 'active':
                proof_query = """SELECT json_build_object('schema_version',schema_version,
                  'serve_validation_sha256',encode(serve_validation_sha256,'hex'),
                  'installed_material_sha256',encode(installed_material_sha256,'hex'),
                  'server_identity_sha256',encode(server_identity_sha256,'hex'),
                  'applicable_accounts',applicable_accounts,'runtime_role',runtime_role,'serve_mode',serve_mode)
                  FROM harklight.serve_publication"""
                result = subprocess.run([str(Path(setup['pg_bin']) / 'psql'), '--no-psqlrc', '-qtA',
                    '-v', 'ON_ERROR_STOP=1', '-h', str(pgroot / 'run'), '-p', str(setup['port']),
                    '-U', 'harklight_admin', '-d', 'harklight', '-c', proof_query],
                    capture_output=True, text=True, timeout=30)
                require(result.returncode == 0, 'destination_local_publication_unavailable')
                proof = json.loads(result.stdout)
                keys = {'schema_version', 'serve_validation_sha256', 'installed_material_sha256',
                        'server_identity_sha256', 'applicable_accounts', 'runtime_role', 'serve_mode'}
                require(isinstance(proof, dict) and set(proof) == keys
                        and proof == {k: publication[k] for k in keys}, 'destination_local_publication_mismatch')
        else:
            inspect_unclaimed_setup(pgroot, setup, unit_dir)
            status = {"phase": "unclaimed-setup"}
        saved = {"backup": binding, "setup": setup, "status": status, "publication": publication, "phase": "stopping",
                 "paths": [{"path": str(p), "saved": str(work / ("destination-" + str(i)))}
                           for i, p in enumerate(paths)]}
        save(record, saved)
    if setup["service"]:
        for path, field in ((unit_dir / "harklight-postgres.service", "unit_sha256"),
                            (unit_dir / (UNIT + ".d") / "postgres.conf", "dropin_sha256")):
            if path.exists():
                require(archive.file_digest(path) == setup[field], "postgres_service_changed")
    # Persist a separate inhibition before stopping an automatically restarted
    # PostgreSQL service. It stays through any interrupted quarantine.
    pg_hold = unit_dir / "harklight-postgres.service.d" / HOLD
    if setup["service"] and saved["phase"] != "retired":
        destination_hold(unit_dir)
    storage_paths = [p for p in saved["paths"] if p["path"] == str(pgroot)]
    storage = pgroot if pgroot.exists() else (Path(storage_paths[0]["saved"]) if storage_paths else pgroot)
    owned_storage(storage, setup)
    # After the unit has been removed, pg_ctl still independently proves the
    # quarantined data directory has no postmaster.
    stop_setup = dict(setup, service=setup["service"] and (unit_dir / "harklight-postgres.service").exists())
    destination_stop(stop_setup, storage / "data", unit_dir)
    stopped()
    candidate_unserved(unit_dir, migration)
    if setup["service"] and (unit_dir / "harklight-postgres.service").exists():
        systemctl("disable", "harklight-postgres.service")
    for item in saved["paths"]:
        source, target = Path(item["path"]), Path(item["saved"])
        require(not (source.exists() and target.exists()), "destination_quarantine_ambiguous")
        if source.exists():
            os.rename(source, target)
            archive.sync_dir(source.parent); archive.sync_dir(target.parent)
        require(target.exists(), "destination_quarantine_missing")
    if setup["service"] and pg_hold.exists():
        require(pg_hold.read_bytes() == HOLD_BYTES, "postgres_hold_conflict")
        pg_hold.unlink(); archive.sync_dir(pg_hold.parent)
        systemctl("daemon-reload")
    saved["phase"] = "retired"
    save(record, saved)


def restore(root, state, unit_dir, output, replace):
    root, state, unit_dir = helper_state(root, state, unit_dir, restoring=True)
    output = Path(output).absolute()
    work = work_directory(root, output)
    journal_path = work / "restore.json"
    if (work / "backup.json").exists():
        original = read(work / "backup.json")
        require(original.get("phase") == "backed-up", "backup_not_completed")
        manifest = archive.verify(output, original["archive_sha256"])
        require(manifest["plan"] == read(work / "plan.json"), "restore_identity_mismatch")
    else:
        # The single archive contains the original recovery metadata. It can
        # reconstruct a lost local journal after the same offline checks below;
        # no active destination supplies its own expected identity.
        sha = archive.file_digest(output)
        manifest = archive.verify(output, sha)
        original = dict(manifest["plan"]["metadata"])
        original.update(archive_sha256=sha, phase="backed-up")
    require(original["root"] == str(root) and original["state"] == str(state)
            and original["unit_dir"] == str(unit_dir), "restore_identity_mismatch")
    require(not list((root / "migration").glob("**/serve-identity.json")), "possibly_served_restore_refused")
    require((root / "current").is_symlink() and os.readlink(root / "current") == original["current_link"],
            "changed_package_preserve_for_repair")
    stopped()
    if not (work / "backup.json").exists():
        work.mkdir(mode=0o700, parents=True, exist_ok=True)
        archive.sync_dir(work.parent)
        archive.sync_dir(root)
        save(work / "plan.json", manifest["plan"])
        save(work / "backup.json", original)
    captures = manifest["plan"]["captures"]
    if journal_path.exists():
        journal = read(journal_path)
        require(journal["archive_sha256"] == original["archive_sha256"], "restore_identity_mismatch")
    else:
        require(replace, "restore_requires_replace")
        journal = {"operation_id": original["operation_id"], "archive_sha256": original["archive_sha256"],
                   "phase": "restoring", "installed": [], "copying": []}
        save(journal_path, journal)
    hold(unit_dir)
    source_seal(state, required=False)
    stage = work / "restore-stage"
    if not stage.exists():
        archive.stage(output, original["archive_sha256"], stage)
    require(read(stage / "MANIFEST.json") == manifest, "restore_stage_mismatch")
    retire_destination(root, state, unit_dir, original, work)
    for index, capture in enumerate(captures):
        path = Path(capture["path"])
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        prefix = "payload/" + str(index)
        rows = [r for r in manifest["inventory"] if r["member"] == prefix or r["member"].startswith(prefix + "/")]
        source = stage / prefix
        require(matches(source, rows), "restore_stage_mismatch")
        if not matches(path, rows):
            require(index not in journal["installed"], "restored_path_changed_preserve_for_repair")
            temp = path.with_name(path.name + ".restore-" + original["operation_id"])
            previous = path.with_name(path.name + ".pre-restore-" + original["operation_id"])
            if index not in journal["copying"]:
                require(not os.path.lexists(temp), "restore_copy_path_occupied")
                journal["copying"].append(index)
                save(journal_path, journal)
            elif os.path.lexists(temp) and not matches(temp, rows):
                # Only this journal's unpublished copy can be rebuilt. Existing
                # destinations and previous copies are never discarded.
                remove_copy(temp)
            if not os.path.lexists(temp):
                copy_capture(source, temp, rows)
            require(matches(temp, rows), "restore_copy_mismatch")
            if os.path.lexists(path):
                if os.path.lexists(previous):
                    require(not path.is_dir() and archive.inventory([path]) == archive.inventory([previous]),
                            "restore_destination_ambiguous")
                elif path.is_dir() and not path.is_symlink():
                    os.rename(path, previous)
                else:
                    # Keep unit files and launchers present throughout recovery.
                    # A crash after this link can retry the atomic replacement.
                    os.link(path, previous, follow_symlinks=False)
                archive.sync_dir(path.parent)
            os.replace(temp, path)
            archive.sync_dir(path.parent)
        if index not in journal["installed"]:
            journal["installed"].append(index)
            save(journal_path, journal)
    # A later setup may have added drop-ins. This first integration deliberately
    # refuses any unrecorded service configuration instead of silently enabling it.
    expected_dropins = {Path(c["path"]).name for c in captures if c["name"].startswith("service-dropin-")}
    actual_dropins = {p.name for p in (unit_dir / (UNIT + ".d")).iterdir()}
    require(actual_dropins == expected_dropins, "service_configuration_changed_preserve_for_repair")
    require(source_seal(state) == original["source_seal"], "restored_source_mismatch")
    journal["phase"] = "restored"
    save(journal_path, journal)
    # The service remains stopped. Remove only this operation's inhibition after
    # every capture is restored and the completed restore is durable.
    hold_file = unit_dir / (UNIT + ".d") / HOLD
    require(hold_file.read_bytes() == HOLD_BYTES, "service_hold_conflict")
    hold_file.unlink()
    archive.sync_dir(hold_file.parent)
    systemctl("daemon-reload")
    stopped()
    return {"operation_id": original["operation_id"], "phase": "restored",
            "archive_sha256": original["archive_sha256"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("backup", "restore", "verify-backup"))
    parser.add_argument("archive")
    parser.add_argument("--root", required=True)
    parser.add_argument("--state", required=True)
    parser.add_argument("--unit-dir", required=True)
    parser.add_argument("--replace", action="store_true")
    parser.add_argument("--pristine", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.command == "backup":
            externals = json.load(sys.stdin)
            require(isinstance(externals, list) and all(isinstance(p, str) and os.path.isabs(p) for p in externals),
                    "external_file_list_invalid")
            result = backup(args.root, args.state, args.unit_dir, args.archive, externals)
        elif args.command == "verify-backup":
            result = verify_backup(args.root, args.state, args.unit_dir, args.archive, args.pristine)
        else:
            result = restore(args.root, args.state, args.unit_dir, args.archive, args.replace)
        print(json.dumps(result, sort_keys=True))
    except archive.Refusal as error:
        sys.stderr.write("format32-recovery: " + str(error) + "; keep the service stopped and preserve the journal\n")
        return 2
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        sys.stderr.write("format32-recovery: recovery_io_or_observation_failed; keep the service stopped and preserve the journal\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
