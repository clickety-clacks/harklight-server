#!/usr/bin/env python3
"""Real filesystem recovery with controlled service observations, not serve proof."""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import select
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
        self.enablement = "enabled"
        self.success_exit_status = ""
        self.mock = patch.object(recovery, "systemctl", self.systemctl)
        self.mock.start()
        self.addCleanup(self.mock.stop)

    def systemctl(self, *args):
        self.calls.append(args)
        if args[0] == "daemon-reload":
            if (self.dropins / recovery.HOLD).exists():
                self.assertEqual((self.dropins / recovery.HOLD).read_bytes(), recovery.HOLD_BYTES)
            return ""
        self.assertEqual(args[:2], ("show", recovery.UNIT))
        self.assertIn("SuccessExitStatus", args[2])
        masked = self.enablement == "masked"
        conditions = []
        # Evaluate resets in the ordered persistent files. This double supplies
        # observations only; it is not actual systemd inhibition evidence.
        for path in sorted(self.dropins.glob("*.conf")):
            for line in path.read_text().splitlines():
                if line == "ExecCondition=":
                    conditions = []
                elif line.startswith("ExecCondition="):
                    command = line.split("=", 1)[1]
                    conditions.append("{ path=" + command.lstrip("-") + "; argv[]=" + command.lstrip("-")
                                      + "; ignore_errors=" + ("yes" if command.startswith("-") else "no") + "; }")
        return "\n".join(["LoadState=" + ("masked" if masked else "loaded"),
                          "ActiveState=" + ("active" if self.active else "inactive"),
                          "MainPID=" + ("123" if self.active else "0"),
                          "FragmentPath=" + ("/dev/null" if masked else str(self.unit)),
                          "UnitFileState=" + self.enablement, "Transient=no",
                          "ExecCondition=" + " ".join(conditions),
                          "SuccessExitStatus=" + self.success_exit_status,
                          "DropInPaths=" + " ".join(str(p) for p in sorted(self.dropins.glob("*.conf")))])

    def backup(self):
        return recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(self.external)])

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

    def test_backup_admission_rechecks_effective_hold_without_repair(self):
        self.backup()
        archive_bytes = self.archive.read_bytes()
        for status, enablement, error in (("1", "enabled", "service_hold_ineffective"),
                                           ("", "disabled", "original_service_state_changed")):
            self.success_exit_status, self.enablement = status, enablement
            self.calls.clear()
            with self.assertRaisesRegex(recovery.archive.Refusal, error):
                recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive)
            self.assertNotIn(("daemon-reload",), self.calls)
            self.assertEqual(self.archive.read_bytes(), archive_bytes)
            self.assertFalse((self.root / "postgres").exists())
        self.success_exit_status, self.enablement = "TERM RTMIN+3", "enabled"
        recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive)

    def test_pre_export_checks_original_material_with_owned_setup_additions(self):
        self.backup()
        dependency = self.dropins / "postgres.conf"
        dependency.write_text("[Unit]\nRequires=harklight-postgres.service\n")
        (self.root / "postgres-setup.json").write_text(json.dumps({
            "root": str(self.root), "state": str(self.state), "unit_dir": str(self.unit_dir),
            "service": 1, "dropin_sha256": recovery.archive.file_digest(dependency)}))
        (self.state / "postgres.env").write_text("owned setup destination")
        self.calls.clear()
        recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive, pre_export=True)
        self.assertNotIn(("daemon-reload",), self.calls)
        for path in (self.external, self.state / "server.env", dependency):
            original = path.read_bytes(); path.write_bytes(b"changed")
            with self.assertRaises(recovery.archive.Refusal):
                recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive, pre_export=True)
            path.write_bytes(original)

    def test_admission_refuses_changed_disk_dropin_with_cached_manager(self):
        (self.dropins / "10-original.conf").rename(self.dropins / "zz-original.conf")
        self.backup()
        observed = recovery.stopped()
        path = self.dropins / "zz-original.conf"
        path.write_text("[Service]\nExecCondition=\n")
        self.calls.clear()
        with patch.object(recovery, "stopped", return_value=observed):
            with self.assertRaisesRegex(recovery.archive.Refusal, "original_package_or_unit_changed"):
                recovery.verify_backup(self.root, self.state, self.unit_dir, self.archive)
        self.assertEqual(path.read_text(), "[Service]\nExecCondition=\n")
        self.assertNotIn(("daemon-reload",), self.calls)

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
        (self.state / "relay.sqlite3").write_bytes(b"changed database")
        (self.package / "run").write_bytes(b"changed package")
        self.external.write_bytes(b"changed output")
        before = recovery.archive.inventory([self.state, self.package, self.external, self.unit_dir])
        entries = sorted(str(p) for p in self.base.rglob("*"))
        with self.assertRaisesRegex(recovery.archive.Refusal, "service_configuration_changed_preserve_for_repair"):
            self.restore()
        self.assertEqual(recovery.archive.inventory([self.state, self.package, self.external, self.unit_dir]), before)
        self.assertEqual(sorted(str(p) for p in self.base.rglob("*")), entries)
        self.assertTrue((self.dropins / recovery.HOLD).exists())
        self.assertEqual(unexpected.read_text(), "candidate configuration")

    def test_changed_original_dropin_restores_and_retries_preserving_previous_bytes(self):
        self.backup()
        dropin = self.dropins / "10-original.conf"
        dropin.write_text("changed override")
        real_replace = os.replace
        interrupted = False

        def interrupt(source, destination):
            nonlocal interrupted
            real_replace(source, destination)
            if Path(destination) == dropin and not interrupted:
                interrupted = True
                raise OSError("synthetic interruption after dropin publication")

        with patch.object(recovery.os, "replace", interrupt):
            with self.assertRaises(OSError):
                self.restore()
        self.assertTrue(interrupted)
        self.assertTrue((self.dropins / recovery.HOLD).exists())
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(dropin.read_text(), "original override")
        previous = list(self.dropins.glob("10-original.conf.pre-restore-*"))
        self.assertEqual(len(previous), 1)
        self.assertEqual(previous[0].read_text(), "changed override")
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertFalse((self.dropins / recovery.HOLD).exists())

    def test_retargeted_parent_refuses_before_touching_either_destination(self):
        original = self.state
        parent = self.base / "selected"
        disk_a = self.base / "disk-a"
        disk_b = self.base / "disk-b"
        disk_a.mkdir(); disk_b.mkdir()
        original.rename(disk_a / "state")
        parent.symlink_to(disk_a, target_is_directory=True)
        self.state = parent / "state"
        self.backup()
        (disk_a / "state" / "relay.sqlite3").write_bytes(b"A changed")
        (disk_b / "state").mkdir()
        (disk_b / "state" / "relay.sqlite3").write_bytes(b"B unrelated")
        parent.unlink(); parent.symlink_to(disk_b, target_is_directory=True)
        before = recovery.archive.inventory([disk_a, disk_b])
        entries = sorted(str(p) for p in self.base.rglob("*"))
        with self.assertRaisesRegex(recovery.archive.Refusal, "restore_destination_alias_changed"):
            self.restore()
        self.assertEqual(recovery.archive.inventory([disk_a, disk_b]), before)
        self.assertEqual(sorted(str(p) for p in self.base.rglob("*")), entries)

    def test_later_dropin_cannot_reset_or_ignore_the_persistent_hold(self):
        later = self.dropins / "zz-reset.conf"
        for content in ("ExecCondition=\n", "ExecCondition=\nExecCondition=-/usr/bin/false\n"):
            with self.subTest(content=content):
                later.write_text(content)
                with self.assertRaisesRegex(recovery.archive.Refusal, "service_hold_ineffective"):
                    recovery.hold(self.unit_dir)
                self.assertFalse(self.archive.exists())

    def test_runtime_dropin_does_not_count_as_persistent_inhibition(self):
        original = self.systemctl

        def runtime_override(*args):
            value = original(*args)
            if args[0] == "show":
                value += " /run/user/fixture/runtime.conf"
            return value

        with patch.object(recovery, "systemctl", runtime_override):
            with self.assertRaisesRegex(recovery.archive.Refusal, "persistent_service_configuration_unproved"):
                self.backup()
        self.assertFalse(self.archive.exists())

    def test_enabled_unit_success_exit_status_cannot_accept_false(self):
        before = recovery.archive.inventory([self.state, self.package, self.external])
        for statuses in ("1", "0 1 2 TERM RTMIN+3"):
            with self.subTest(statuses=statuses):
                self.success_exit_status = statuses
                with self.assertRaisesRegex(recovery.archive.Refusal, "service_hold_ineffective"):
                    self.backup()
                self.assertFalse(self.archive.exists())
                self.assertEqual(recovery.archive.inventory([self.state, self.package, self.external]), before)
                self.assertEqual(self.enablement, "enabled")
        self.success_exit_status = "0 2 TERM RTMIN+3 RTMAX-3"
        self.assertEqual(self.backup()["phase"], "backed-up")

    def test_systemctl_signal_spellings_allow_effective_hold_and_restore(self):
        # systemctl v255 prints signal_to_string(), without the SIG prefix.
        for statuses in ("TERM", "RTMIN+3", "RTMAX-3", "0 2 TERM RTMIN+3"):
            with self.subTest(statuses=statuses):
                self.success_exit_status = statuses
                recovery.hold(self.unit_dir)
        # Begin a fresh backup after inspecting the effective hold above.
        (self.dropins / recovery.HOLD).unlink()
        self.assertEqual(self.backup()["phase"], "backed-up")
        self.assertEqual(self.restore()["phase"], "restored")

    def test_missing_success_exit_status_observation_refuses(self):
        original = self.systemctl

        def missing_status(*args):
            return "\n".join(line for line in original(*args).splitlines()
                             if not line.startswith("SuccessExitStatus="))

        with patch.object(recovery, "systemctl", missing_status):
            with self.assertRaisesRegex(recovery.archive.Refusal, "service_success_status_unobservable"):
                self.backup()
        self.assertFalse(self.archive.exists())

    def test_changed_enablement_refuses_before_data_restore_and_keeps_hold(self):
        self.backup()
        (self.state / "relay.sqlite3").write_bytes(b"later state")
        self.enablement = "disabled"
        before = recovery.archive.inventory([self.state])
        with self.assertRaisesRegex(recovery.archive.Refusal, "original_service_state_changed"):
            self.restore()
        self.assertEqual(recovery.archive.inventory([self.state]), before)
        self.assertTrue((self.dropins / recovery.HOLD).exists())
        self.enablement = "enabled"
        self.assertEqual(self.restore()["phase"], "restored")

    def test_original_persistent_mask_is_preserved(self):
        self.unit.unlink(); self.unit.symlink_to("/dev/null")
        self.enablement = "masked"
        self.backup()
        self.external.write_bytes(b"changed")
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(os.readlink(self.unit), "/dev/null")
        self.assertEqual(self.enablement, "masked")
        self.assertEqual(self.external.read_bytes(), b"original score output")

    def test_first_journal_interruption_resumes_only_attributed_work(self):
        real_save = recovery.save

        def fail_first(path, value):
            if Path(path).name == "backup.json":
                Path(str(path) + ".partial").write_bytes(b"partial")
                raise OSError("first journal interruption")
            real_save(path, value)

        with patch.object(recovery, "save", fail_first):
            with self.assertRaises(OSError):
                self.backup()
        self.assertFalse((self.dropins / recovery.HOLD).exists())
        self.assertEqual(self.backup()["phase"], "backed-up")

    def test_interrupted_directory_creation_resumes_and_foreign_contents_refuse(self):
        work = recovery.work_directory(self.root, self.archive)
        real_mkdir = Path.mkdir

        def interrupted(path, *args, **kwargs):
            real_mkdir(path, *args, **kwargs)
            if path == work:
                raise OSError("interrupted immediately after mkdir")

        with patch.object(Path, "mkdir", interrupted):
            with self.assertRaises(OSError):
                self.backup()
        (work / "foreign").write_bytes(b"unrelated")
        with self.assertRaisesRegex(recovery.archive.Refusal, "backup_work_directory_unowned"):
            self.backup()
        self.assertEqual((work / "foreign").read_bytes(), b"unrelated")
        (work / "foreign").unlink()
        self.assertEqual(self.backup()["phase"], "backed-up")

    def test_unattributed_empty_work_directory_is_not_adopted(self):
        work = recovery.work_directory(self.root, self.archive)
        work.mkdir(parents=True)
        with self.assertRaisesRegex(recovery.archive.Refusal, "backup_work_directory_unowned"):
            self.backup()

    def test_same_inode_open_under_another_name_is_refused(self):
        link = self.base / "other-name"
        os.link(self.state / "relay.sqlite3", link)
        with open(link, "rb"):
            with self.assertRaisesRegex(recovery.archive.Refusal, "source_store_open"):
                self.backup()
        self.assertFalse(self.archive.exists())

    def test_real_nondumpable_source_owner_process_refuses_observation(self):
        # A real same-owner opener whose descriptors become unreadable, even
        # when Linux changes its proc directory owner after PR_SET_DUMPABLE.
        code = ("import ctypes,sys; f=open(sys.argv[1], 'rb'); "
                "assert ctypes.CDLL(None).prctl(4, 0, 0, 0, 0)==0; "
                "print('ready', flush=True); sys.stdin.buffer.read(1)")
        child = subprocess.Popen(["python3", "-I", "-c", code, str(self.state / "relay.sqlite3")],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            self.assertTrue(select.select([child.stdout], [], [], 5)[0], "child readiness timeout")
            self.assertEqual(child.stdout.readline(), b"ready\n")
            with self.assertRaisesRegex(recovery.archive.Refusal, "source_openers_unobservable"):
                self.backup()
            self.assertFalse(self.archive.exists())
        finally:
            child.kill()
            child.communicate(timeout=5)

    def test_incomplete_descriptor_observation_and_broad_file_access_refuse(self):
        proc = self.base / "proc"
        fds = proc / "123" / "fd"
        fds.mkdir(parents=True)
        (proc / "123" / "status").write_text("Uid:\t" + "\t".join([str(os.geteuid())] * 4) + "\n")
        fd = fds / "4"
        fd.symlink_to(self.state / "relay.sqlite3")
        names = [str(self.state / "relay.sqlite3")]
        real_iterdir, real_stat = Path.iterdir, Path.stat

        def inaccessible_directory(path):
            if path == fds:
                raise PermissionError("unobservable descriptor directory")
            return real_iterdir(path)

        def inaccessible_descriptor(path, *args, **kwargs):
            if path == fd:
                raise PermissionError("unobservable descriptor")
            return real_stat(path, *args, **kwargs)

        with patch.object(Path, "iterdir", inaccessible_directory):
            with self.assertRaisesRegex(recovery.archive.Refusal, "source_openers_unobservable"):
                recovery.source_openers(names, proc)
        with patch.object(Path, "stat", inaccessible_descriptor):
            with self.assertRaisesRegex(recovery.archive.Refusal, "source_openers_unobservable"):
                recovery.source_openers(names, proc)
        (self.state / "relay.sqlite3").chmod(0o644)
        with self.assertRaisesRegex(recovery.archive.Refusal, "source_observation_scope_unprovable"):
            recovery.source_openers(names, proc)

    def test_process_exit_while_reading_status_is_not_an_unreadable_live_process(self):
        proc = self.base / "proc"
        status = proc / "123" / "status"
        status.parent.mkdir(parents=True)
        status.write_text("unused")
        real_read = Path.read_text

        def exited(path, *args, **kwargs):
            if path == status:
                raise ProcessLookupError(3, "No such process")
            return real_read(path, *args, **kwargs)

        with patch.object(Path, "read_text", exited):
            recovery.source_openers([self.state / "relay.sqlite3"], proc)

        def denied(path, *args, **kwargs):
            if path == status:
                raise PermissionError("process still unobservable")
            return real_read(path, *args, **kwargs)

        with patch.object(Path, "read_text", denied):
            with self.assertRaisesRegex(recovery.archive.Refusal, "source_openers_unobservable"):
                recovery.source_openers([self.state / "relay.sqlite3"], proc)

    def test_configured_aliases_restore_every_name_and_shared_target(self):
        first, second = self.base / "alias-one", self.base / "alias-two"
        first.symlink_to(self.external); second.symlink_to(self.external)
        recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(first), str(second)])
        first.unlink(); second.unlink(); self.external.write_bytes(b"changed")
        self.restore()
        self.assertEqual(os.readlink(first), str(self.external))
        self.assertEqual(os.readlink(second), str(self.external))
        self.assertEqual(first.read_bytes(), b"original score output")
        self.assertEqual(second.read_bytes(), b"original score output")

    def test_configured_file_in_unselected_release_is_not_omitted(self):
        other = self.root / "releases" / "unselected"
        other.mkdir()
        configured = other / "provider-key"
        configured.write_bytes(b"synthetic configured bytes")
        recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(configured)])
        configured.unlink()
        self.restore()
        self.assertEqual(configured.read_bytes(), b"synthetic configured bytes")

    def test_external_chain_restores_retargeted_intermediate_links(self):
        first, middle = self.base / "configured-key", self.base / "active-key"
        other = self.base / "other-key"
        other.write_bytes(b"different bytes")
        first.symlink_to(middle.name)  # Relative then absolute targets.
        middle.symlink_to(self.external)
        result = recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(first)])
        manifest = recovery.archive.verify(self.archive, result["archive_sha256"])
        roots = manifest["resolved_capture_roots"]
        self.assertIn(str(middle), roots)
        index = roots.index(str(middle))
        row = next(r for r in manifest["inventory"] if r["member"] == "payload/" + str(index))
        self.assertEqual(row["kind"], "symlink")
        self.assertEqual(row["target"], str(self.external))
        middle.unlink(); middle.symlink_to(other)
        self.assertEqual(first.read_bytes(), b"different bytes")
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(os.readlink(first), middle.name)
        self.assertEqual(os.readlink(middle), str(self.external))
        self.assertEqual(first.read_bytes(), b"original score output")
        self.assertEqual(other.read_bytes(), b"different bytes")
        self.assertFalse((self.dropins / recovery.HOLD).exists())

    def test_external_chain_restores_missing_intermediate_links(self):
        first, middle = self.base / "configured-key", self.base / "active-key"
        first.symlink_to(middle.name)
        middle.symlink_to(self.external)
        recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(first)])
        middle.unlink()
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(first.read_bytes(), b"original score output")
        self.assertFalse((self.dropins / recovery.HOLD).exists())

    def test_external_chain_in_parent_components_is_captured(self):
        directory = self.state  # Its whole target tree is already captured.
        key = directory / "key"
        key.write_bytes(b"synthetic provider key")
        parent = self.base / "selected-keys"
        parent.symlink_to(directory)
        configured = self.base / "configured-key"
        configured.symlink_to(parent / "key")
        result = recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(configured)])
        manifest = recovery.archive.verify(self.archive, result["archive_sha256"])
        self.assertIn(str(parent), manifest["resolved_capture_roots"])
        state_index = manifest["resolved_capture_roots"].index(str(self.state))
        key_row = next(r for r in manifest["inventory"] if r["member"] == f"payload/{state_index}/key")
        self.assertEqual(key_row["kind"], "file")
        self.assertEqual(key_row["sha256"], recovery.archive.file_digest(key))
        parent.unlink()
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(os.readlink(parent), str(directory))
        self.assertEqual(configured.read_bytes(), b"synthetic provider key")

    def external_directory_selection(self):
        keys = self.base / "keys"
        original = keys / "v1"
        original.mkdir(parents=True)
        leaf = original / "key"
        leaf.write_bytes(b"selected original key")
        sibling = original / "unrelated"
        sibling.write_bytes(b"unselected bytes")
        link = keys / "current"
        link.symlink_to("v1")
        configured = link / "key"
        result = recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(configured)])
        manifest = recovery.archive.verify(self.archive, result["archive_sha256"])
        roots = manifest["resolved_capture_roots"]
        self.assertIn(str(link), roots)
        self.assertIn(str(leaf), roots)
        self.assertNotIn(str(original), roots)
        self.assertNotIn(str(sibling), roots)
        self.assertFalse(any(r.get("sha256") == recovery.archive.file_digest(sibling)
                             for r in manifest["inventory"]))
        self.assertIn(str(configured), [c.get("configured_path") for c in manifest["plan"]["captures"]])
        return link, leaf, sibling, configured

    def test_external_directory_alias_restores_selected_leaf_without_siblings(self):
        link, leaf, sibling, configured = self.external_directory_selection()
        link.unlink()
        leaf.write_bytes(b"changed selected file")
        sibling.write_bytes(b"later unrelated bytes")
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(os.readlink(link), "v1")
        self.assertEqual(configured.read_bytes(), b"selected original key")
        self.assertEqual(sibling.read_bytes(), b"later unrelated bytes")
        self.assertFalse((self.dropins / recovery.HOLD).exists())

    def test_directory_alias_with_external_symlink_leaf_restores_without_siblings(self):
        keys = self.base / "keys"
        original = keys / "v1"
        original.mkdir(parents=True)
        material = self.base / "material"
        material.mkdir()
        selected = material / "key-v1"
        selected.write_bytes(b"selected external key")
        sibling = original / "unrelated"
        sibling.write_bytes(b"unselected directory bytes")
        material_sibling = material / "unrelated"
        material_sibling.write_bytes(b"unselected material bytes")
        leaf = original / "key"
        leaf.symlink_to(selected)
        current = keys / "current"
        current.symlink_to("v1")
        outer = self.base / "selected-keys"
        outer.symlink_to(current)
        configured = outer / "key"

        result = recovery.backup(self.root, self.state, self.unit_dir, self.archive, [str(configured)])
        manifest = recovery.archive.verify(self.archive, result["archive_sha256"])
        roots = manifest["resolved_capture_roots"]
        for link in (outer, current, leaf):
            index = roots.index(str(link))
            row = next(r for r in manifest["inventory"] if r["member"] == f"payload/{index}")
            self.assertEqual(row["kind"], "symlink")
            self.assertEqual(row["target"], os.readlink(link))
        index = roots.index(str(selected))
        row = next(r for r in manifest["inventory"] if r["member"] == f"payload/{index}")
        self.assertEqual(row["kind"], "file")
        self.assertEqual(row["sha256"], recovery.archive.file_digest(selected))
        for unselected in (original, material, sibling, material_sibling):
            self.assertNotIn(str(unselected), roots)
        for unselected in (sibling, material_sibling):
            self.assertFalse(any(r.get("sha256") == recovery.archive.file_digest(unselected)
                                 for r in manifest["inventory"]))

        other = keys / "v2"
        other.mkdir()
        (other / "key").write_bytes(b"different directory key")
        current.unlink(); current.symlink_to("v2")
        leaf.unlink(); leaf.symlink_to(material_sibling)
        selected.write_bytes(b"changed selected bytes")
        sibling.write_bytes(b"later directory sibling")
        material_sibling.write_bytes(b"later material sibling")
        untouched = recovery.archive.inventory([other, sibling, material_sibling])
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(os.readlink(outer), str(current))
        self.assertEqual(os.readlink(current), "v1")
        self.assertEqual(os.readlink(leaf), str(selected))
        self.assertEqual(configured.read_bytes(), b"selected external key")
        self.assertEqual(recovery.archive.inventory([other, sibling, material_sibling]), untouched)
        self.assertFalse((self.dropins / recovery.HOLD).exists())
        self.assertEqual(self.restore()["phase"], "restored")

    def test_directory_symlink_replacement_resumes_after_preserving_previous_link(self):
        link, leaf, sibling, configured = self.external_directory_selection()
        other = link.parent / "v2"
        other.mkdir()
        (other / "key").write_bytes(b"different target key")
        link.unlink(); link.symlink_to("v2")
        before = recovery.archive.inventory([other, sibling])
        real_link = os.link
        interrupted = False

        def interrupt(source, destination, *args, **kwargs):
            nonlocal interrupted
            real_link(source, destination, *args, **kwargs)
            if Path(source) == link and not interrupted:
                interrupted = True
                self.assertFalse(kwargs["follow_symlinks"])
                self.assertTrue(Path(destination).is_symlink())
                raise OSError("synthetic interruption after previous symlink preserved")

        with patch.object(recovery.os, "link", interrupt):
            with self.assertRaisesRegex(OSError, "previous symlink preserved"):
                self.restore()
        self.assertTrue(interrupted)
        self.assertEqual(os.readlink(link), "v2")
        self.assertTrue((self.dropins / recovery.HOLD).exists())
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(configured.read_bytes(), b"selected original key")
        previous = list(link.parent.glob("current.pre-restore-*"))
        self.assertEqual(len(previous), 1)
        self.assertTrue(previous[0].is_symlink())
        self.assertEqual(os.readlink(previous[0]), "v2")
        self.assertEqual(recovery.archive.inventory([other, sibling]), before)
        self.assertEqual(self.restore()["phase"], "restored")

    def test_missing_original_dropin_can_be_restored(self):
        self.backup()
        original = self.dropins / "10-original.conf"
        original.unlink()
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual(original.read_text(), "original override")

    def test_missing_dropin_directory_recreates_hold_before_copy_and_resumes(self):
        self.backup()
        shutil.rmtree(self.dropins)
        (self.state / "relay.sqlite3").write_bytes(b"changed state")

        def interrupt_copy(*args):
            self.assertEqual((self.dropins / recovery.HOLD).read_bytes(), recovery.HOLD_BYTES)
            self.assertIn("ignore_errors=no", self.systemctl("show", recovery.UNIT, "--property=SuccessExitStatus"))
            raise OSError("synthetic interruption after recreated hold")

        with patch.object(recovery, "copy_capture", interrupt_copy):
            with self.assertRaisesRegex(OSError, "synthetic interruption after recreated hold"):
                self.restore()
        self.assertTrue((self.dropins / recovery.HOLD).exists())
        self.assertEqual((self.state / "relay.sqlite3").read_bytes(), b"changed state")
        self.assertEqual(self.restore()["phase"], "restored")
        self.assertEqual((self.dropins / "10-original.conf").read_text(), "original override")
        self.assertEqual((self.state / "relay.sqlite3").read_bytes(), b"synthetic stopped FORMAT32 store")
        self.assertFalse((self.dropins / recovery.HOLD).exists())

    def test_unobservable_dropin_directory_is_not_missing(self):
        self.backup()
        original = Path.iterdir

        def deny(path):
            if path == self.dropins:
                raise PermissionError("unobservable dropins")
            return original(path)

        before = recovery.archive.inventory([self.state, self.package, self.external])
        with patch.object(Path, "iterdir", deny):
            with self.assertRaises(PermissionError):
                self.restore()
        self.assertEqual(recovery.archive.inventory([self.state, self.package, self.external]), before)
        self.assertTrue((self.dropins / recovery.HOLD).exists())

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
        (self.root / "backups").mkdir()
        self.external.rename(self.root / "backups" / "score-output")
        self.external = self.root / "backups" / "score-output"
        key = self.state / "key"
        key.write_bytes(b"synthetic key")
        aliases = [self.base / "key-alias-one", self.base / "key-alias-two"]
        for alias in aliases:
            alias.symlink_to(key)
        (self.state / "server.env").write_text(
            "export ATTENTION_SERVER_JEV_SCORE_RECORD_PATH='" + str(self.external) + "'\n"
            + "export ATTENTION_SERVER_JEV_KEY_PATH='" + str(aliases[0]) + "'\n"
            + "export ATTENTION_SERVER_APNS_KEY_PATH='" + str(aliases[1]) + "'\n")
        fakebin = self.base / "fakebin"
        fakebin.mkdir()
        program = fakebin / "systemctl"
        program.write_text("#!/usr/bin/env python3\nimport os,sys\nfrom pathlib import Path\n"
                           "if 'show' in sys.argv:\n"
                           " unit = Path(os.environ['TEST_UNIT'])\n"
                           " dropins = sorted(Path(str(unit)+'.d').glob('*.conf'))\n"
                           " conditions = []\n"
                           " for path in dropins:\n"
                           "  for line in path.read_text().splitlines():\n"
                           "   if line == 'ExecCondition=': conditions = []\n"
                           "   elif line == 'ExecCondition=/usr/bin/false': conditions.append('{ path=/usr/bin/false ; argv[]=/usr/bin/false ; ignore_errors=no ; }')\n"
                           " print('LoadState=loaded\\nActiveState=inactive\\nMainPID=0\\nUnitFileState=enabled\\nTransient=no\\nFragmentPath=' + str(unit))\n"
                           " print('ExecCondition=' + ' '.join(conditions))\n"
                           " print('SuccessExitStatus=')\n"
                           " print('DropInPaths=' + ' '.join(str(p) for p in dropins))\n")
        program.chmod(0o755)
        env = dict(os.environ, PATH=str(fakebin) + ":" + os.environ["PATH"],
                   XDG_CONFIG_HOME=str(config), TEST_UNIT=str(self.unit))
        tool = str(Path(__file__).resolve().parents[1] / "harklight-postgres.sh")
        args = ["--root", str(self.root), "--state", str(self.state), "--pg-bin", str(self.base / "no-postgres")]
        for command, extra in (("backup", []), ("restore", ["--replace"])):
            if command == "restore":
                self.external.write_bytes(b"changed")
                key.write_bytes(b"changed key")
                for alias in aliases:
                    alias.unlink()
            result = subprocess.run(["bash", tool, command, str(self.archive), *args, *extra],
                                    env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.external.read_bytes(), b"original score output")
        for alias in aliases:
            self.assertEqual(os.readlink(alias), str(key))
            self.assertEqual(alias.read_bytes(), b"synthetic key")
        self.assertFalse((self.root / "postgres").exists())
        self.assertFalse((self.dropins / recovery.HOLD).exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
