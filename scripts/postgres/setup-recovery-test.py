#!/usr/bin/env python3
"""Real disposable PostgreSQL setup cases; service observations are controlled."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest

TOOL, PG = Path(sys.argv.pop(1)).resolve(), Path(sys.argv.pop(1)).resolve()


class SetupRecoveryTest(unittest.TestCase):
    def setUp(self):
        self.base = Path(tempfile.mkdtemp(prefix="hl-setup-"))
        self.root = self.base / "root"
        (self.root / "state").mkdir(parents=True)
        self.units = self.base / "config/systemd/user"
        self.units.mkdir(parents=True)
        self.journal = self.root / "postgres-setup.json"
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        self.env = dict(os.environ, XDG_CONFIG_HOME=str(self.base / "config"))
        self.args = ["--root", str(self.root), "--pg-bin", str(PG),
                     "--port", str(self.port), "--min-free-mb", "1"]

    def tearDown(self):
        # All clusters, including preserved previous clusters, must be stopped
        # before removing fixture bytes. Preserve evidence if stop is unknown.
        for version in self.base.rglob("PG_VERSION"):
            data = version.parent
            subprocess.run([str(PG / "pg_ctl"), "-D", str(data), "-m", "immediate", "-w", "stop"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
            result = subprocess.run([str(PG / "pg_ctl"), "-D", str(data), "status"],
                                    capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 3, f"cluster stop unverified: {data}")
        shutil.rmtree(self.base)
        self.assertFalse(self.base.exists())

    def setup(self, tool=TOOL, resume=False, service=False, extra=(), success=True):
        args = [str(tool), "setup", *self.args]
        if not service:
            args.append("--no-service")
        if resume:
            args += ["--resume", str(self.journal)]
        result = subprocess.run([*args, *extra], env=self.env, capture_output=True, text=True, timeout=60)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        return result

    def phase(self, phase):
        value = json.loads(self.journal.read_text())
        value["phase"] = phase
        self.journal.write_text(json.dumps(value))

    def sql(self, sql, database="postgres"):
        return subprocess.check_output([str(PG / "psql"), "-XAt", "-v", "ON_ERROR_STOP=1",
                                        "-h", str(self.root / "postgres/run"), "-p", str(self.port),
                                        "-U", "harklight_admin", "-d", database, "-c", sql],
                                       env=self.env, text=True, stderr=subprocess.PIPE, timeout=15).strip()

    def start(self):
        subprocess.run([str(PG / "pg_ctl"), "-D", str(self.root / "postgres/data"),
                        "-l", str(self.base / "restart.log"), "-w", "start"],
                       check=True, capture_output=True, timeout=20)

    def fault_tool(self, old, new):
        source = TOOL.read_text()
        self.assertEqual(source.count(old), 1)
        path = self.base / "fault-tool"
        path.write_text(source.replace(old, new))
        path.chmod(0o700)
        return path

    def test_functions_and_large_objects_survive_refused_recovery(self):
        self.setup()
        identity = self.sql("select system_identifier from pg_control_system()")
        self.sql("create function public.keep_me() returns int language sql as 'select 42'", "harklight")
        self.phase("started")
        result = self.setup(resume=True, success=False)
        self.assertIn("contains application objects", result.stderr)
        self.start()
        self.assertEqual(self.sql("select public.keep_me()", "harklight"), "42")
        self.sql("drop function public.keep_me()", "harklight")
        oid = self.sql("select lo_from_bytea(0, decode('cafe', 'hex'))", "harklight")
        result = self.setup(resume=True, success=False)
        self.assertIn("contains application objects", result.stderr)
        self.start()
        self.assertEqual(self.sql(f"select encode(lo_get({oid}), 'hex')", "harklight"), "cafe")
        self.assertEqual(self.sql("select system_identifier from pg_control_system()"), identity)

    def test_database_inventory_error_refuses_without_recreation(self):
        self.setup()
        identity = self.sql("select system_identifier from pg_control_system()")
        self.phase("started")
        tool = self.fault_tool("exists=\"$(psql_admin postgres -c", "exists=\"$(false # injected database inventory failure\npsql_admin postgres -c")
        # Fail the actual existence query without changing its prior inventory
        # query or allowing the following SQL command to mask the failure.
        source = tool.read_text().replace("false # injected database inventory failure\npsql_admin postgres -c", "return 1 # injected database inventory failure\npsql_admin postgres -c")
        tool.write_text(source)
        result = self.setup(tool, resume=True, success=False)
        self.assertIn("database inventory is unreadable", result.stderr)
        self.start()
        self.assertEqual(self.sql("select system_identifier from pg_control_system()"), identity)

    def test_role_and_default_grants_without_relations_preserve_same_cluster(self):
        self.setup()
        identity = self.sql("select system_identifier from pg_control_system()")
        self.sql("create role pgapplication_login login")
        self.phase("started")
        result = self.setup(resume=True, success=False)
        self.assertIn("application roles", result.stderr)
        self.start()
        self.assertEqual(self.sql("select system_identifier from pg_control_system()"), identity)
        self.assertEqual(self.sql("select rolcanlogin from pg_roles where rolname='pgapplication_login'"), "t")
        self.sql("drop role pgapplication_login")
        self.sql("alter default privileges for role harklight_migrator grant select on tables to public", "harklight")
        grants = self.sql("select defaclrole, defaclnamespace, defaclobjtype, defaclacl from pg_default_acl", "harklight")
        self.assertTrue(grants)
        result = self.setup(resume=True, success=False)
        self.assertIn("contains application objects", result.stderr)
        self.start()
        self.assertEqual(self.sql("select system_identifier from pg_control_system()"), identity)
        self.assertEqual(self.sql("select defaclrole, defaclnamespace, defaclobjtype, defaclacl from pg_default_acl", "harklight"), grants)
        self.assertEqual(list(self.root.glob("postgres.previous-*")), [])

    def test_unreadable_application_database_refuses(self):
        self.setup()
        self.sql("alter database harklight allow_connections false")
        self.phase("started")
        result = self.setup(resume=True, success=False)
        self.assertIn("cannot be checked for application objects", result.stderr)
        self.start()
        self.assertEqual(self.sql("select datallowconn from pg_database where datname='harklight'"), "f")

    def test_completed_resume_rejects_other_local_destination(self):
        self.setup()
        original = self.root
        original_port = self.port
        original_args = self.args[:]
        other = self.base / "other"
        (other / "state").mkdir(parents=True)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            other_port = sock.getsockname()[1]
        self.root, self.port = other, other_port
        self.args = ["--root", str(other), "--pg-bin", str(PG), "--port", str(other_port), "--min-free-mb", "1"]
        self.setup()
        other_id = self.sql("select system_identifier from pg_control_system()")
        self.root, self.port, self.args = original, original_port, original_args
        local_id = self.sql("select system_identifier from pg_control_system()")
        for path in ("state/postgres.env", "postgres/migrator.env"):
            shutil.copyfile(other / path, original / path)
        result = self.setup(resume=True, success=False)
        self.assertIn("recorded local destination", result.stderr)
        self.assertEqual(self.sql("select system_identifier from pg_control_system()"), local_id)
        self.root, self.port = other, other_port
        self.assertEqual(self.sql("select system_identifier from pg_control_system()"), other_id)

    def test_no_service_ignores_other_install_unit_files(self):
        unit = self.units / "harklight-postgres.service"
        dropin = self.units / "harklight-server.service.d/postgres.conf"
        dropin.parent.mkdir()
        unit.write_text("other install unit")
        dropin.write_text("other install dependency")
        self.setup()
        self.setup(resume=True)
        self.assertEqual(unit.read_text(), "other install unit")
        self.assertEqual(dropin.read_text(), "other install dependency")

    def fake_manager(self):
        binary = self.base / "bin"
        binary.mkdir()
        control = binary / "systemctl"
        control.write_text('''#!/bin/sh
shift
case "$1" in
show-environment|daemon-reload|disable) exit 0 ;;
is-active) exit 3 ;;
show) case "$2" in *MainPID*) echo 0 ;; *ActiveState*) echo inactive ;; *LoadState*) echo loaded ;; esac ;;
enable) exec "$TEST_PG/pg_ctl" -D "$TEST_ROOT/postgres/data" -l "$TEST_ROOT/postgres/test.log" -w start ;;
stop) "$TEST_PG/pg_ctl" -D "$TEST_ROOT/postgres/data" -m fast -w stop >/dev/null 2>&1; exit 0 ;;
*) exit 1 ;;
esac
''')
        control.chmod(0o700)
        self.env.update(PATH=str(binary) + ":" + os.environ["PATH"], TEST_PG=str(PG), TEST_ROOT=str(self.root))

    def test_supervised_complete_requires_both_unit_files(self):
        self.fake_manager()
        self.setup(service=True)
        for file in (self.units / "harklight-postgres.service", self.units / "harklight-server.service.d/postgres.conf"):
            content = file.read_bytes()
            file.unlink()
            self.assertIn("identity check refused", self.setup(resume=True, service=True, success=False).stderr)
            file.write_bytes(content)
        self.setup(resume=True, service=True)

    def operation_only_supervised_setup(self):
        self.fake_manager()
        # Use the actual landed writer, not a current journal with a field
        # removed after the fact. Stop immediately after it writes both records.
        writer = (Path(__file__).parent / "fixtures/setup-record-operation-only.sh").read_text()
        source = TOOL.read_text()
        start = source.index("setup_record() {\n")
        end = source.index("setup_stop_proven() {\n", start)
        source = source[:start] + writer + "\n" + source[end:]
        boundary = "  setup_record owned\n"
        self.assertEqual(source.count(boundary), 1)
        path = self.base / "old-writer-tool"
        path.write_text(source.replace(boundary, boundary + "  exit 99 # old writer interrupted\n"))
        path.chmod(0o700)
        result = self.setup(path, service=True, success=False)
        self.assertEqual(result.returncode, 99)
        journal = json.loads(self.journal.read_text())
        marker = self.root / "postgres/.setup-owner.json"
        self.assertEqual(json.loads(marker.read_text()), journal)
        self.assertEqual(journal["phase"], "owned")
        self.assertEqual(journal["service"], 1)
        self.assertNotIn("attempt_id", journal)
        self.assertTrue(journal["operation_id"])
        self.assertEqual(list(self.units.rglob(".harklight-setup-*")), [])
        return journal, marker.read_bytes()

    def assert_operation_only_resume_and_repeat(self, original, marker_bytes):
        self.setup(resume=True, service=True)
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "complete")
        preserved = self.root / ("postgres.previous-" + original["operation_id"])
        self.assertEqual((preserved / ".setup-owner.json").read_bytes(), marker_bytes)
        self.assertEqual(list(self.root.glob("postgres.previous-*")), [preserved])
        identity = self.sql("select system_identifier from pg_control_system()")
        journal_bytes = self.journal.read_bytes()
        self.setup(resume=True, service=True)
        self.assertEqual(self.sql("select system_identifier from pg_control_system()"), identity)
        self.assertEqual(self.journal.read_bytes(), journal_bytes)
        self.assertEqual((preserved / ".setup-owner.json").read_bytes(), marker_bytes)

    def test_landed_operation_only_supervised_setup_resumes_and_repeats(self):
        original, marker = self.operation_only_supervised_setup()
        self.assert_operation_only_resume_and_repeat(original, marker)

    def test_operation_only_setup_refuses_unexpected_preservation_artifacts(self):
        original, marker = self.operation_only_supervised_setup()
        for name in ("publication-pending", "publication-dropin-pending.copy"):
            with self.subTest(name=name):
                unexpected = self.root / "postgres" / name
                unexpected.mkdir(mode=0o700)
                content = unexpected / "unrelated"
                content.write_bytes(b"must remain unchanged")
                result = self.setup(resume=True, service=True, success=False)
                self.assertIn("publication preservation differs", result.stderr)
                self.assertEqual(content.read_bytes(), b"must remain unchanged")
                self.assertEqual((self.root / "postgres/.setup-owner.json").read_bytes(), marker)
                self.assertEqual(json.loads(self.journal.read_text())["operation_id"], original["operation_id"])
                self.assertEqual(list(self.root.glob("postgres.previous-*")), [])
                shutil.rmtree(unexpected)
        self.assert_operation_only_resume_and_repeat(original, marker)

    def test_initdb_before_port_publication_can_resume(self):
        tool = self.fault_tool('  cat > "$data_dir/pg_hba.conf" <<EOF', '  exit 99 # interruption after real initdb\n  cat > "$data_dir/pg_hba.conf" <<EOF')
        self.setup(tool, success=False)
        self.assertTrue((self.root / "postgres/data/PG_VERSION").exists())
        self.assertFalse((self.root / "postgres/cluster.port").exists())
        self.setup(resume=True)
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "complete")
        self.assertEqual(len(list(self.root.glob("postgres.previous-*"))), 1)

    def test_unit_publication_before_phase_write_can_resume(self):
        self.fake_manager()
        tool = self.fault_tool("    setup_record unit-written", "    exit 99 # interruption after unit publication\n    setup_record unit-written")
        self.setup(tool, service=True, success=False)
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "unit-intent")
        self.assertTrue((self.units / "harklight-postgres.service").exists())
        self.setup(resume=True, service=True)
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "complete")

    def test_failed_recreation_preflight_preserves_original_resume(self):
        self.setup()
        self.phase("started")
        identity = self.sql("select system_identifier from pg_control_system()")
        result = self.setup(resume=True, extra=["--min-free-mb", "999999999"], success=False)
        self.assertIn("not enough free disk", result.stderr)
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "started")
        self.start()
        self.assertEqual(self.sql("select system_identifier from pg_control_system()"), identity)
        self.setup(resume=True)

    def test_unit_publication_refuses_unrecognized_contents(self):
        self.fake_manager()
        tool = self.fault_tool("    setup_record unit-written", "    exit 99\n    setup_record unit-written")
        self.setup(tool, service=True, success=False)
        unit = self.units / "harklight-postgres.service"
        unit.write_text("unrecognized unit contents")
        result = self.setup(resume=True, service=True, success=False)
        self.assertIn("identity check refused", result.stderr)
        self.assertEqual(unit.read_text(), "unrecognized unit contents")
        self.assertTrue((self.root / "postgres/data/PG_VERSION").exists())

    def test_preserved_cluster_before_successor_journal_can_resume(self):
        self.setup()
        self.phase("started")
        tool = self.fault_tool("  setup_record planned", "  exit 99 # interruption before successor journal\n  setup_record planned")
        self.setup(tool, resume=True, success=False)
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "recreating")
        previous = list(self.root.glob("postgres.previous-*"))
        self.assertEqual(len(previous), 1)
        self.assertTrue((previous[0] / "data/PG_VERSION").exists())
        journal_bytes = self.journal.read_bytes()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            different_port = sock.getsockname()[1]
        result = self.setup(extra=["--port", str(different_port)], success=False)
        self.assertIn("use setup --resume", result.stderr)
        self.assertEqual(self.journal.read_bytes(), journal_bytes)
        self.assertFalse((self.root / "postgres").exists())

        # Fresh remote setup must respect this same successor boundary even
        # without --resume. Observe its first database probe independently of
        # the expected refusal, and keep remote credentials outside the root.
        password = self.base / "remote-password"
        password.write_text("fixture-password\n")
        password.chmod(0o600)
        def preserved_inventory():
            return {str(p.relative_to(previous[0])): hashlib.sha256(p.read_bytes()).hexdigest()
                    for p in previous[0].rglob("*") if p.is_file()}
        preserved_bytes = preserved_inventory()
        probe = self.base / "remote-probe"
        self.env["TEST_REMOTE_PROBE"] = str(probe)
        first_probe = "  num=\"$(psql_mg -c 'show server_version_num')\""
        remote_tool = self.fault_tool(first_probe,
                                      '  touch "$TEST_REMOTE_PROBE"\n  exit 99 # remote probe reached\n' + first_probe)
        result = self.setup(remote_tool, extra=[
            "--remote-url", "postgres://harklight@127.0.0.1:1/harklight?sslmode=disable",
            "--password-file", str(password),
            "--migrator-url", "postgres://harklight_migrator@127.0.0.1:1/harklight?sslmode=disable",
            "--migrator-password-file", str(password)], success=False)
        self.assertIn("a local setup journal exists; use setup --resume", result.stderr)
        self.assertFalse(probe.exists())
        self.assertEqual(self.journal.read_bytes(), journal_bytes)
        self.assertFalse((self.root / "postgres").exists())
        self.assertFalse((self.root / "state/postgres.env").exists())
        self.assertEqual(preserved_inventory(), preserved_bytes)
        self.assertTrue((previous[0] / "data/PG_VERSION").exists())
        self.setup(resume=True)
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "complete")
        self.assertTrue((previous[0] / "data/PG_VERSION").exists())
        self.setup(resume=True)

    def test_resume_after_unit_unlinked_keeps_dropin_recoverable(self):
        self.fake_manager()
        self.setup(service=True)
        self.phase("started")
        tool = self.fault_tool('    rm -f -- "$unit_dir/$UNIT"',
                               '    rm -f -- "$unit_dir/$UNIT"\n    exit 99 # between owned unlinks')
        self.setup(tool, resume=True, service=True, success=False)
        self.assertFalse((self.units / "harklight-postgres.service").exists())
        self.assertTrue((self.units / "harklight-server.service.d/postgres.conf").exists())
        self.setup(resume=True, service=True)
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "complete")
        self.assertTrue((self.units / "harklight-postgres.service").exists())
        self.assertTrue((self.units / "harklight-server.service.d/postgres.conf").exists())
        self.setup(resume=True, service=True)

    def test_remote_options_cannot_bypass_local_resume(self):
        tool = self.fault_tool('  mkdir -m 700 -- "$pgroot"', '  exit 99 # interruption after planned journal\n  mkdir -m 700 -- "$pgroot"')
        self.setup(tool, success=False)
        before = self.journal.read_bytes()
        result = self.setup(resume=True, extra=["--remote-url", "postgres://harklight@127.0.0.1:1/harklight"], success=False)
        self.assertIn("remote options cannot change", result.stderr)
        self.assertEqual(self.journal.read_bytes(), before)
        self.assertFalse((self.root / "postgres").exists())
        self.setup(resume=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
