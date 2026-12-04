#!/usr/bin/env python3
"""Real filesystem recovery with controlled service observations, not serve proof."""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("recovery", Path(__file__).with_name("format32-recovery.py"))
recovery = importlib.util.module_from_spec(spec)
spec.loader.exec_module(recovery)


class RecoveryTest(unittest.TestCase):
    def setUp(self):
        previous_mask = os.umask(0o077)
        self.addCleanup(os.umask, previous_mask)
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.base = Path(self.scratch.name)
        self.root = self.base / "install"
        self.package = self.root / "releases" / "original"
        self.package.mkdir(parents=True)
        (self.package / "BUILD_INFO").write_text("source_commit=original\nversion=fixture\n")
        (self.package / "run").write_bytes(b"original executable")
        (self.package / "run").chmod(0o755)
        (self.root / "current").symlink_to("releases/original")
        (self.root / "bin").mkdir()
        (self.root / "bin" / "start-server").write_text("original launcher")
        self.state = self.base / "external-state"
        self.state.mkdir()
        (self.state / "relay.sqlite3").write_bytes(b"synthetic stopped FORMAT32 store")
        (self.state / "relay.sqlite3-wal").write_bytes(b"original wal")
        (self.state / "server.env").write_text("synthetic original config")
        self.external = self.base / "score-output"
        self.external.write_bytes(b"original score output")
        self.unit_dir = self.base / "units"
        self.unit_dir.mkdir()
        self.unit = self.unit_dir / recovery.UNIT
        self.unit.write_text("original unit")
        self.dropins = self.unit_dir / (recovery.UNIT + ".d")
        self.dropins.mkdir()
        (self.dropins / "10-original.conf").write_text("original override")
        self.archive = self.base / "backup.tar"
        self.calls = []
        self.active = False
        self.mock = patch.object(recovery, "systemctl", self.systemctl)
        self.mock.start()
        self.addCleanup(self.mock.stop)

    def systemctl(self, *args):
        self.calls.append(args)
        if args[0] == "daemon-reload":
            if (self.dropins / recovery.HOLD).exists():
                self.assertEqual((self.dropins / recovery.HOLD).read_bytes(), recovery.HOLD_BYTES)
            return ""
        if args[:2] == ('show', recovery.CANDIDATE_UNIT):
            return 'LoadState=not-found\nActiveState=inactive\nMainPID=0\nFragmentPath='
        self.assertEqual(args[:2], ("show", recovery.UNIT))
        return "\n".join(["LoadState=loaded", "ActiveState=" + ("active" if self.active else "inactive"),
                          "MainPID=" + ("123" if self.active else "0"), "FragmentPath=" + str(self.unit),
                          "UnitFileState=enabled"])

    def backup(self):
        return recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(self.external)])

    def publication_fixture(self):
        migration = self.base / 'publication'
        migration.mkdir()
        identity = dict(contract_version=1, import_id='synthetic', source_sha256='a' * 64,
                        schema_sha256='b' * 64, validation_sha256='c' * 64)
        recovery.save(migration / 'receipt.json', {k: v for k, v in identity.items() if k != 'validation_sha256'})
        recovery.save(migration / 'validate.json', dict(identity, command='validate', phase='validated'))
        prospective = dict(identity, command='prepare-serve', phase='validated', schema_version=7,
            serve_validation_sha256='d' * 64, installed_material_sha256='e' * 64,
            server_identity_sha256='f' * 64, applicable_accounts=0, runtime_role='harklight', serve_mode='isolated')
        recovery.save(migration / 'prepare-serve.json', prospective)
        return migration, prospective, dict(prospective, command='serve-status', phase='active')

    def test_active_restore_uses_expected_publication_even_when_activation_reply_was_lost(self):
        migration, prospective, active = self.publication_fixture()
        expected = {k: v for k, v in prospective.items() if k not in ('command', 'phase')}
        self.assertEqual(recovery.publication_expected(migration, active), expected)
        self.assertFalse((migration / 'activation.json').exists())
        recovery.save(migration / 'activation.json', dict(active, command='activate'))
        self.assertEqual(recovery.publication_expected(migration, active), expected)
        for key in expected:
            changed = dict(active)
            changed[key] = changed[key] + 1 if type(changed[key]) is int else changed[key] + 'x'
            with self.subTest(key=key), self.assertRaises(recovery.archive.Refusal):
                recovery.publication_expected(migration, changed)

    def test_missing_expected_and_validated_after_saved_activation_are_refused(self):
        migration, prospective, active = self.publication_fixture()
        (migration / 'prepare-serve.json').unlink()
        with self.assertRaises(recovery.archive.Refusal):
            recovery.publication_expected(migration, active)
        recovery.save(migration / 'prepare-serve.json', prospective)
        validated = {k: active[k] for k in ('contract_version', 'import_id', 'source_sha256', 'schema_sha256', 'validation_sha256')}
        validated.update(command='serve-status', phase='validated')
        recovery.publication_expected(migration, validated)
        recovery.save(migration / 'activation.json', active)
        with self.assertRaises(recovery.archive.Refusal):
            recovery.publication_expected(migration, validated)

    def test_any_candidate_unit_or_admission_evidence_blocks_restore(self):
        migration = self.base / 'candidate-check'
        migration.mkdir()
        recovery.candidate_unserved(self.unit_dir, migration)
        for name in ('serve-identity.json', 'attempts', 'ready.json'):
            path = migration / name
            path.write_text('synthetic admission evidence')
            with self.subTest(name=name), self.assertRaisesRegex(recovery.archive.Refusal, 'serve_attempt'):
                recovery.candidate_unserved(self.unit_dir, migration)
            path.unlink()
        unit = self.unit_dir / recovery.CANDIDATE_UNIT
        unit.write_text('even a stopped installed unit is ambiguous without cutoff')
        with self.assertRaisesRegex(recovery.archive.Refusal, 'candidate_service'):
            recovery.candidate_unserved(self.unit_dir, migration)
        unit.unlink()
        for observed in ('LoadState=loaded\nActiveState=inactive\nMainPID=0\nFragmentPath=',
                         'LoadState=not-found\nActiveState=inactive\nMainPID=123\nFragmentPath=',
                         'LoadState=not-found\nActiveState=active\nMainPID=0\nFragmentPath='):
            with patch.object(recovery, 'systemctl', return_value=observed), self.assertRaisesRegex(recovery.archive.Refusal, 'candidate_stop'):
                recovery.candidate_unserved(self.unit_dir, migration)

    def restore(self):
        return recovery.restore(self.root, self.state, self.unit_dir, self.archive, True)

    def test_backup_admission_binds_original_and_refuses_drift_without_writes(self):
        self.backup()
        admission = recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive)
        self.assertEqual(admission["archive"], str(self.archive))
        self.assertEqual(recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive, True), admission)
        old_config = (self.state / "server.env").read_bytes()
        (self.state / "server.env").write_bytes(b"changed config")
        with self.assertRaises(recovery.archive.Refusal):
            recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive, True)
        (self.state / "server.env").write_bytes(old_config)
        # The same admission remains usable after owned setup; it is not a new backup.
        (self.root / "postgres").mkdir()
        (self.state / "postgres.env").write_text("synthetic destination config")
        self.assertEqual(recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive), admission)
        before = self.archive.read_bytes()
        for path, error in ((self.state / "relay.sqlite3", "backup_source_changed"),
                            (self.package / "run", "original_package_or_unit_changed"),
                            (self.unit, "original_package_or_unit_changed"),
                            (self.dropins / recovery.HOLD, "service_hold_missing")):
            old = path.read_bytes()
            path.write_bytes(b"changed")
            with self.assertRaisesRegex(recovery.archive.Refusal, error):
                recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive)
            path.write_bytes(old)
            self.assertEqual(recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive), admission)
        self.assertEqual(self.archive.read_bytes(), before)

    def test_backup_and_restore_original_paths_without_postgres(self):
        result = self.backup()
        self.assertEqual(result["phase"], "backed-up")
        self.assertEqual((self.dropins / recovery.HOLD).read_bytes(), recovery.HOLD_BYTES)
        self.assertFalse((self.root / "postgres").exists())
        self.assertEqual(self.backup()["archive_sha256"], result["archive_sha256"])
        (self.state / "relay.sqlite3").write_bytes(b"damaged")
        (self.state / "extra").write_text("later file")
        self.external.write_text("changed output")
        (self.package / "run").write_text("changed executable")
        self.unit.write_text("changed unit")
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual((self.state / "relay.sqlite3").read_bytes(), b"synthetic stopped FORMAT32 store")
        self.assertFalse((self.state / "extra").exists())
        self.assertEqual(self.external.read_bytes(), b"original score output")
        self.assertEqual((self.package / "run").read_bytes(), b"original executable")
        self.assertEqual((self.package / "run").stat().st_mode & 0o777, 0o755)
        self.assertEqual(self.unit.read_text(), "original unit")
        self.assertFalse((self.dropins / recovery.HOLD).exists())
        self.assertFalse(any(call[0] in ("start", "restart", "enable") for call in self.calls))
        self.assertEqual(len(list(self.base.glob("external-state.pre-restore-*"))), 1)

    def test_archive_recovers_local_journal_without_another_backup(self):
        self.backup()
        shutil.rmtree(self.root / "migration")
        self.external.write_text("changed")
        self.restore()
        self.assertEqual(self.external.read_bytes(), b"original score output")

    def test_running_or_unobservable_service_refuses_before_hold(self):
        self.active = True
        with self.assertRaisesRegex(recovery.archive.Refusal, "server_must_be_stopped"):
            self.backup()
        self.assertFalse((self.root / "migration").exists())
        self.assertFalse((self.dropins / recovery.HOLD).exists())
        with patch.object(recovery, "systemctl", side_effect=recovery.archive.Refusal("unobservable")):
            with self.assertRaisesRegex(recovery.archive.Refusal, "unobservable"):
                self.backup()
        self.assertFalse(self.archive.exists())

    def test_lost_backup_response_reuses_exact_verified_archive(self):
        real_save = recovery.save

        def fail_result(path, value):
            if Path(path).name == "backup.json" and value.get("phase") == "backed-up":
                raise OSError("synthetic lost result")
            real_save(path, value)

        with patch.object(recovery, "save", fail_result):
            with self.assertRaises(OSError):
                self.backup()
        self.assertTrue(self.archive.exists())
        sha = recovery.archive.file_digest(self.archive)
        self.assertEqual(self.backup()["archive_sha256"], sha)

    def test_restore_resumes_after_old_state_moved_before_new_copy_published(self):
        self.backup()
        (self.state / "relay.sqlite3").write_bytes(b"damaged")
        real_rename = os.rename
        interrupted = False

        def interrupt(source, destination):
            nonlocal interrupted
            real_rename(source, destination)
            if Path(source) == self.state and not interrupted:
                interrupted = True
                raise OSError("synthetic interruption after rename")

        with patch.object(recovery.os, "rename", interrupt):
            with self.assertRaises(OSError):
                self.restore()
        self.assertTrue(interrupted)
        self.assertFalse(self.state.exists())
        self.assertTrue((self.dropins / recovery.HOLD).exists())
        self.restore()
        self.assertEqual((self.state / "relay.sqlite3").read_bytes(), b"synthetic stopped FORMAT32 store")

    def test_partial_unpublished_copy_is_rebuilt_on_resume(self):
        self.backup()
        (self.state / "relay.sqlite3").write_bytes(b"damaged")

        def partial(source, target, rows):
            target.mkdir()
            (target / "partial").write_text("partial copy")
            raise OSError("synthetic disk interruption")

        with patch.object(recovery, "copy_capture", partial):
            with self.assertRaises(OSError):
                self.restore()
        self.assertTrue((self.dropins / recovery.HOLD).exists())
        self.restore()
        self.assertFalse((self.state / "partial").exists())

    def test_possible_service_or_changed_package_blocks_restore(self):
        self.backup()
        marker = self.root / "migration" / "serve-identity.json"
        marker.write_text('{"possibly_served":true}')
        with self.assertRaisesRegex(recovery.archive.Refusal, "possibly_served_restore_refused"):
            self.restore()
        marker.unlink()
        (self.root / "current").unlink()
        (self.root / "current").symlink_to("releases/candidate")
        with self.assertRaisesRegex(recovery.archive.Refusal, "changed_package_preserve_for_repair"):
            self.restore()
        self.assertTrue((self.dropins / recovery.HOLD).exists())

    def test_unowned_postgres_setup_and_new_service_config_are_preserved(self):
        self.backup()
        (self.root / "postgres").mkdir()
        with self.assertRaisesRegex(recovery.archive.Refusal, "postgres_recovery_requires_migration_journal"):
            self.restore()
        (self.root / "postgres").rmdir()
        unexpected = self.dropins / "50-candidate.conf"
        unexpected.write_text("candidate configuration")
        with self.assertRaisesRegex(recovery.archive.Refusal, "service_configuration_changed_preserve_for_repair"):
            self.restore()
        self.assertTrue((self.dropins / recovery.HOLD).exists())
        self.assertEqual(unexpected.read_text(), "candidate configuration")

    def test_destination_stop_refuses_unproven_supervisor_or_postmaster(self):
        setup = {"service": 1, "pg_bin": "/synthetic/pg"}
        with patch.object(recovery, "systemctl", side_effect=["", "ActiveState=active\nMainPID=123"]), \
                patch.object(recovery.subprocess, "run") as run:
            with self.assertRaisesRegex(recovery.archive.Refusal, "postgres_stop_unproven"):
                recovery.destination_stop(setup, self.base / "data", self.unit_dir)
            run.assert_not_called()
        setup["service"] = 0
        (self.base / "data").mkdir()
        (self.base / "data" / "PG_VERSION").write_text("16")
        with patch.object(recovery.subprocess, "run", side_effect=[
                subprocess.CompletedProcess([], 0), subprocess.CompletedProcess([], 1)]):
            with self.assertRaisesRegex(recovery.archive.Refusal, "postgres_stop_unproven"):
                recovery.destination_stop(setup, self.base / "data", self.unit_dir)

    def test_partial_init_stop_never_assumes_a_missing_version_means_stopped(self):
        data = self.base / "data"
        data.mkdir()
        setup = {"service": 0, "pg_bin": "/unused"}
        (data / "postmaster.pid").write_text("123")
        with patch.object(recovery.subprocess, "run") as run:
            with self.assertRaisesRegex(recovery.archive.Refusal, "postgres_stop_unproven"):
                recovery.destination_stop(setup, data, self.unit_dir)
            run.assert_not_called()

    def partial_restore_case(self, initialized):
        # Real archive and restore, no database process or importer double.
        # A setup can stop before mkdir or partway through initdb.
        self.backup()
        original = recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive)
        migration = self.root / "migration" / ("convert-" + original["operation_id"])
        migration.mkdir()
        recovery.save(migration / "migration.json", original)
        options = {"pg_bin": "/unused", "port": "54321", "service": "0", "min_free_mb": "0"}
        recovery.save(migration / "setup-options.json", options)
        candidate_package = self.root / "migration" / "candidate-fixture" / "package"
        candidate_package.mkdir(parents=True)
        candidate = {"backup": original, "candidate": {"archive_sha256": "fixture"},
                     "package": str(candidate_package), "package_inventory_sha256":
                     recovery.hashlib.sha256(recovery.archive.json_bytes(
                         recovery.archive.inventory([candidate_package]))).hexdigest()}
        recovery.save(migration / "candidate.json", candidate)
        setup = dict(version=1, operation_id="setup-fixture", phase="owned" if initialized else "planned", root=str(self.root),
                     state=str(self.state), unit_dir=str(self.unit_dir), uid=os.getuid(), gid=os.getgid(),
                     pg_bin="/unused", port=54321, service=0)
        pgroot = self.root / "postgres"
        recovery.save(self.root / "postgres-setup.json", setup)
        if initialized:
            pgroot.mkdir()
            recovery.save(pgroot / ".setup-owner.json", setup)
            (pgroot / "data").mkdir()
            (pgroot / "data" / "partial-init").write_bytes(b"interrupted initdb")
            (pgroot / ".setup-owner.json").write_text(json.dumps(dict(setup, operation_id="other")))
            with self.assertRaisesRegex(recovery.archive.Refusal, "destination_setup_identity_mismatch"):
                self.restore()
            recovery.save(pgroot / ".setup-owner.json", setup)
        with patch.object(recovery.subprocess, "run") as run:
            self.restore()
            run.assert_not_called()
        self.assertFalse(pgroot.exists())
        preserved = list((self.root / "migration").glob("format32-*/destination-0/data/partial-init"))
        self.assertEqual(len(preserved), 1 if initialized else 0)
        if initialized:
            self.assertEqual(preserved[0].read_bytes(), b"interrupted initdb")
        self.assertFalse((self.root / "postgres-setup.json").exists())
        self.assertFalse((self.dropins / recovery.HOLD).exists())

    def test_partial_init_restore_preserves_owned_bytes(self):
        self.partial_restore_case(True)

    def test_planned_setup_restore_before_directory_creation(self):
        self.partial_restore_case(False)

    def test_installer_commands_select_format32_without_postgres_programs(self):
        # The real shell entrypoint and filesystem are used. This service
        # observation double does not establish systemd or rehearsal readiness.
        config = self.base / "config"
        target = config / "systemd" / "user"
        target.parent.mkdir(parents=True)
        self.unit_dir.rename(target)
        self.unit_dir = target
        self.unit = target / recovery.UNIT
        self.dropins = target / (recovery.UNIT + ".d")
        (self.state / "server.env").write_text("export ATTENTION_SERVER_JEV_SCORE_RECORD_PATH='" + str(self.external) + "'\n")
        fakebin = self.base / "fakebin"
        fakebin.mkdir()
        program = fakebin / "systemctl"
        program.write_text("#!/usr/bin/env python3\nimport os,sys\n"
                           "if 'show' in sys.argv:\n"
                           " print('LoadState=loaded\\nActiveState=inactive\\nMainPID=0\\nUnitFileState=enabled\\nFragmentPath=' + os.environ['TEST_UNIT'])\n")
        program.chmod(0o755)
        env = dict(os.environ, PATH=str(fakebin) + ":" + os.environ["PATH"],
                   XDG_CONFIG_HOME=str(config), TEST_UNIT=str(self.unit))
        tool = str(Path(__file__).resolve().parents[1] / "harklight-postgres.sh")
        args = ["--root", str(self.root), "--state", str(self.state), "--pg-bin", str(self.base / "no-postgres")]
        for command, extra in (("backup", []), ("restore", ["--replace"])):
            if command == "restore":
                self.external.write_bytes(b"changed")
            result = subprocess.run(["bash", tool, command, str(self.archive), *args, *extra],
                                    env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.external.read_bytes(), b"original score output")
        self.assertFalse((self.root / "postgres").exists())
        self.assertFalse((self.dropins / recovery.HOLD).exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
