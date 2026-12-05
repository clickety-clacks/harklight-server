#!/usr/bin/env python3
"""Real filesystem archive tests; no PostgreSQL or service doubles involved."""

import importlib.util
import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("backup", Path(__file__).with_name("format32-backup.py"))
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)


class Format32BackupTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.base = Path(self.scratch.name)
        self.root = self.base / "install"
        self.package = self.root / "releases" / "original"
        self.package.mkdir(parents=True)
        (self.package / "BUILD_INFO").write_text("version=fixture\nsource_commit=original\n")
        (self.package / "server").write_bytes(b"synthetic package executable\0")
        (self.package / "server").chmod(0o755)
        (self.package / "bin").mkdir()
        (self.package / "bin" / "server").symlink_to("../server")
        os.link(self.package / "server", self.package / "hardlink")
        self.state = self.base / "outside-root-state"
        self.state.mkdir(mode=0o700)
        (self.state / "relay.sqlite3").write_bytes(b"stopped synthetic store\0\xff")
        (self.state / "relay.sqlite3-wal").write_bytes(b"sealed sidecar")
        (self.state / "server.env").write_text("original configuration\n")
        (self.state / "server.env").chmod(0o600)
        self.external = self.base / "external"
        self.external.mkdir()
        (self.external / "provider.key").write_bytes(b"opaque synthetic private bytes\0")
        (self.external / "provider.key").chmod(0o600)
        (self.external / "scores").write_text("append-only output\n")
        (self.external / "scores").chmod(0o640)
        self.unit = self.base / "server.service"
        self.unit.write_text("synthetic original service configuration\n")
        self.plan = {"contract_version": 1, "operation_id": "fixture-operation",
                     "metadata": {"root": str(self.root), "state": str(self.state),
                                  "current": "releases/original", "service_enabled": True,
                                  "service_masked": False},
                     "captures": [{"name": name, "path": str(path)} for name, path in (
                         ("state", self.state), ("package", self.package),
                         ("provider-key", self.external / "provider.key"),
                         ("score-output", self.external / "scores"), ("service-unit", self.unit))]}
        self.archive = self.base / "original.tar"

    def create(self):
        return backup.create(self.plan, self.archive)["archive_sha256"]

    def test_round_trip_outside_state_package_external_output_and_service(self):
        original = backup.inventory(backup.capture_plan(self.plan))
        sha = self.create()
        self.assertEqual(self.archive.stat().st_mode & 0o777, 0o600)
        self.assertEqual(backup.verify(self.archive, sha)["plan"], self.plan)
        # Simulate later installer changes; staging must use the archive alone.
        (self.state / "relay.sqlite3").write_bytes(b"later destination data")
        (self.external / "scores").write_text("later output")
        (self.package / "server").unlink()
        self.unit.unlink()
        stage = self.base / "recovery-stage"
        backup.stage(self.archive, sha, stage)
        restored = [stage / "payload" / str(i) for i in range(5)]
        self.assertEqual(backup.inventory(restored), original)
        self.assertEqual((stage / "MANIFEST.json").stat().st_mode & 0o777, 0o600)
        self.assertEqual(stage.stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.state / "relay.sqlite3").read_bytes(), b"later destination data")
        self.assertEqual((self.external / "scores").read_text(), "later output")
        self.assertFalse(self.unit.exists())
        self.assertEqual(backup.verify(self.archive, sha)["inventory"], original)

    def test_directory_captures_with_trailing_slashes_round_trip(self):
        for capture in self.plan["captures"]:
            if capture["name"] in ("state", "package"):
                capture["path"] += "/"
        original = backup.inventory(backup.capture_plan(self.plan))
        sha = self.create()
        manifest = backup.verify(self.archive, sha)
        self.assertEqual(manifest["plan"], self.plan)
        self.assertTrue(manifest["plan"]["captures"][0]["path"].endswith("/"))
        self.assertEqual(manifest["resolved_capture_roots"][0], str(self.state))
        self.assertEqual(manifest["resolved_capture_roots"][1], str(self.package))
        destination = self.base / "recovery"
        backup.stage(self.archive, sha, destination)
        self.assertEqual(backup.inventory([destination / "payload" / str(i) for i in range(5)]), original)
        with patch.object(backup.tempfile, "mkdtemp") as mkdir:
            with self.assertRaisesRegex(backup.Refusal, "restore_stage_inside_capture"):
                backup.stage(self.archive, sha, self.state / "recovery")
            mkdir.assert_not_called()

    def test_final_symlink_state_or_package_refused_with_or_without_slashes(self):
        current = self.root / "current"
        current.symlink_to("releases/original", target_is_directory=True)
        for index in (0, 1):
            original = self.plan["captures"][index]["path"]
            for suffix in ("", "/", "///"):
                with self.subTest(capture=index, suffix=suffix):
                    self.plan["captures"][index]["path"] = str(current) + suffix
                    with patch.object(backup.tempfile, "mkstemp") as create_scratch:
                        with self.assertRaisesRegex(backup.Refusal, "backup_state_or_package_not_directory"):
                            self.create()
                        create_scratch.assert_not_called()
                    self.assertFalse(self.archive.exists())
            self.plan["captures"][index]["path"] = original

    def test_root_capture_still_refused_after_stripping_separators(self):
        for spelling in ("/", "///"):
            with self.subTest(spelling=spelling):
                self.plan["captures"][0]["path"] = spelling
                with patch.object(backup.tempfile, "mkstemp") as create_scratch:
                    with self.assertRaisesRegex(backup.Refusal, "backup_capture_root"):
                        self.create()
                    create_scratch.assert_not_called()

    def test_final_symlink_capture_keeps_link_type_with_or_without_slashes(self):
        current = self.root / "current"
        current.symlink_to("releases/original", target_is_directory=True)
        self.plan["captures"].append({"name": "current-link", "path": str(current)})
        for index, suffix in enumerate(("", "/", "///")):
            with self.subTest(suffix=suffix):
                spelling = str(current) + suffix
                self.plan["captures"][-1]["path"] = spelling
                self.archive = self.base / f"link-{index}.tar"
                sha = self.create()
                manifest = backup.verify(self.archive, sha)
                self.assertEqual(manifest["plan"]["captures"][-1]["path"], spelling)
                self.assertEqual(manifest["resolved_capture_roots"][-1], str(current))
                row = next(r for r in manifest["inventory"] if r["member"] == "payload/5")
                self.assertEqual(row["kind"], "symlink")
                self.assertEqual(row["target"], "releases/original")
                with tarfile.open(self.archive) as archive:
                    self.assertTrue(archive.getmember("payload/5").issym())
                    self.assertEqual(archive.getmember("payload/5").linkname, "releases/original")
                    self.assertFalse(any(m.name.startswith("payload/5/") for m in archive))
                destination = self.base / f"link-stage-{index}"
                backup.stage(self.archive, sha, destination)
                restored = destination / "payload/5"
                self.assertTrue(restored.is_symlink())
                self.assertEqual(os.readlink(restored), "releases/original")

    def test_existing_archive_and_stage_are_never_overwritten(self):
        sha = self.create()
        with self.assertRaisesRegex(backup.Refusal, "backup_already_exists"):
            self.create()
        self.assertEqual(backup.file_digest(self.archive), sha)
        destination = self.base / "stage"
        destination.mkdir()
        sentinel = destination / "keep"
        sentinel.write_text("preserve")
        with self.assertRaisesRegex(backup.Refusal, "restore_stage_already_exists"):
            backup.stage(self.archive, sha, destination)
        self.assertEqual(sentinel.read_text(), "preserve")

    def test_missing_external_capture_refuses_before_archive_publication(self):
        (self.external / "provider.key").unlink()
        with self.assertRaisesRegex(backup.Refusal, "backup_capture_missing"):
            self.create()
        self.assertFalse(self.archive.exists())
        self.assertEqual(list(self.base.glob(".format32-backup-*")), [])

    def test_payload_corruption_refuses_even_when_outer_hash_is_recomputed(self):
        sha = self.create()
        damaged = self.base / "damaged.tar"
        with tarfile.open(self.archive) as src, tarfile.open(damaged, "w") as dst:
            for member in src:
                if member.isfile():
                    data = src.extractfile(member).read()
                    if member.name == "payload/0/relay.sqlite3":
                        data = b"x" * len(data)
                    dst.addfile(member, io.BytesIO(data))
                else:
                    dst.addfile(member)
        with self.assertRaisesRegex(backup.Refusal, "backup_checksum_mismatch"):
            backup.verify(damaged, sha)
        destination = self.base / "never-stage"
        with self.assertRaisesRegex(backup.Refusal, "backup_file_mismatch"):
            backup.stage(damaged, backup.file_digest(damaged), destination)
        self.assertFalse(destination.exists())

    def test_source_change_during_archive_refuses_and_leaves_no_completed_backup(self):
        original_add = tarfile.TarFile.addfile
        changed = False

        def change_source(tar, info, fileobj=None):
            nonlocal changed
            result = original_add(tar, info, fileobj)
            if not changed and info.name == "payload/0/relay.sqlite3":
                changed = True
                (self.state / "relay.sqlite3").write_bytes(b"changed during backup")
            return result

        with patch.object(tarfile.TarFile, "addfile", change_source):
            with self.assertRaisesRegex(backup.Refusal, "backup_source_changed"):
                self.create()
        self.assertTrue(changed)
        self.assertFalse(self.archive.exists())
        self.assertEqual(list(self.base.glob(".format32-backup-*")), [])

    def test_archive_write_failure_preserves_source_and_can_retry(self):
        original = backup.inventory(backup.capture_plan(self.plan))
        with patch.object(tarfile.TarFile, "addfile", side_effect=OSError("synthetic disk failure")):
            with self.assertRaises(OSError):
                self.create()
        self.assertFalse(self.archive.exists())
        self.assertEqual(list(self.base.glob(".format32-backup-*")), [])
        self.assertEqual(backup.inventory(backup.capture_plan(self.plan)), original)
        backup.verify(self.archive, self.create())

    def test_capture_overlap_and_archive_inside_source_refused(self):
        self.plan["captures"].append({"name": "overlap", "path": str(self.state / "server.env")})
        with self.assertRaisesRegex(backup.Refusal, "backup_capture_overlap"):
            self.create()
        self.plan["captures"].pop()
        self.archive = self.state / "backup.tar"
        with self.assertRaisesRegex(backup.Refusal, "backup_inside_capture"):
            self.create()
        self.assertFalse(self.archive.exists())

    def test_stage_refuses_capture_descendants_and_parent_alias_before_mkdir(self):
        sha = self.create()
        alias = self.base / "state-alias"
        alias.symlink_to(self.state, target_is_directory=True)
        original = backup.inventory(backup.capture_plan(self.plan))
        for destination in (self.state / "stage", alias / "stage"):
            with self.subTest(destination=destination):
                with patch.object(backup.tempfile, "mkdtemp") as mkdir:
                    with self.assertRaisesRegex(backup.Refusal, "restore_stage_inside_capture"):
                        backup.stage(self.archive, sha, destination)
                    mkdir.assert_not_called()
                self.assertFalse(destination.exists())
        self.assertEqual(backup.inventory(backup.capture_plan(self.plan)), original)

    def test_stage_refuses_missing_original_capture_name_and_descendant(self):
        sha = self.create()
        shutil.rmtree(self.state)
        alias = self.base / "parent-alias"
        alias.symlink_to(self.base, target_is_directory=True)
        for destination in (self.state, self.state / "stage", alias / self.state.name):
            with self.subTest(destination=destination):
                with patch.object(backup.tempfile, "mkdtemp") as mkdir:
                    with self.assertRaisesRegex(backup.Refusal, "restore_stage_inside_capture"):
                        backup.stage(self.archive, sha, destination)
                    mkdir.assert_not_called()
                self.assertFalse(os.path.lexists(destination))

    def test_stage_refuses_original_physical_root_after_capture_parent_retargeted(self):
        disk_a, disk_b = self.base / "disk-a", self.base / "disk-b"
        disk_a.mkdir()
        disk_b.mkdir()
        physical = disk_a / "state"
        self.state.rename(physical)
        selected = self.base / "selected"
        selected.symlink_to(disk_a, target_is_directory=True)
        self.plan["captures"][0]["path"] = str(selected / "state")
        original = backup.inventory(backup.capture_plan(self.plan))
        sha = self.create()
        manifest = backup.verify(self.archive, sha)
        self.assertEqual(manifest["resolved_capture_roots"][0], str(physical))
        self.assertEqual(manifest["plan"]["captures"][0]["path"], str(selected / "state"))
        selected.unlink()
        selected.symlink_to(disk_b, target_is_directory=True)
        (disk_b / "state").mkdir()
        alias_a = self.base / "original-alias"
        alias_a.symlink_to(disk_a, target_is_directory=True)
        for destination in (physical / "recovery", alias_a / "state" / "recovery",
                            selected / "state" / "recovery", disk_b / "state" / "recovery"):
            with self.subTest(destination=destination):
                with patch.object(backup.tempfile, "mkdtemp") as mkdir:
                    with self.assertRaisesRegex(backup.Refusal, "restore_stage_inside_capture"):
                        backup.stage(self.archive, sha, destination)
                    mkdir.assert_not_called()
                self.assertFalse(os.path.lexists(destination))
        self.assertEqual(backup.inventory([Path(p) for p in manifest["resolved_capture_roots"]]), original)
        for parent in (physical, disk_b / "state"):
            self.assertEqual(list(parent.glob(".format32-restore-*")), [])
        backup.stage(self.archive, sha, self.base / "allowed-recovery")

    def test_mixed_ownership_refuses_before_archive_mutation_then_restores(self):
        # Canonical CI has passwordless sudo; no identity emulation is used.
        prefix = [] if os.geteuid() == 0 else ["sudo", "-n"]
        if prefix and (not shutil.which("sudo") or
                       subprocess.run(prefix + ["true"], timeout=10, capture_output=True).returncode):
            self.skipTest("ownership regression requires chown privilege")
        path = self.state / "server.env"
        uid, gid = path.stat().st_uid, path.stat().st_gid
        foreign = 65534 if uid != 65534 else 65533
        mode = path.stat().st_mode & 0o777
        # The regression is a readable capture whose ownership cannot be
        # reproduced by the restoring user, not a read-permission failure.
        path.chmod(0o644)
        subprocess.run(prefix + ["chown", str(foreign), str(path)], check=True, timeout=10)
        try:
            original = backup.inventory(backup.capture_plan(self.plan))
            with patch.object(backup.tempfile, "mkstemp") as mkstemp:
                with self.assertRaisesRegex(backup.Refusal, "backup_ownership_not_restorable"):
                    self.create()
                mkstemp.assert_not_called()
            self.assertFalse(self.archive.exists())
            self.assertEqual(backup.inventory(backup.capture_plan(self.plan)), original)
        finally:
            subprocess.run(prefix + ["chown", f"{uid}:{gid}", str(path)], check=True, timeout=10)
            path.chmod(mode)
        sha = self.create()
        backup.stage(self.archive, sha, self.base / "restored")


if __name__ == "__main__":
    unittest.main(verbosity=2)
