#!/usr/bin/env python3
"""Package staging mechanics; synthetic archives and controlled service observations."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tarfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


stage = load("stage", "stage-package.py")
fixture = load("fixture", "format32-recovery-test.py")
fixture.recovery = stage.recovery


class StageTest(unittest.TestCase):
    setUp = fixture.RecoveryTest.setUp
    systemctl = fixture.RecoveryTest.systemctl
    backup = fixture.RecoveryTest.backup
    commit = "a" * 40
    version = "0.2.39"

    def candidate(self, **overrides):
        directory = self.base / ("harklight-server-" + self.version + "-linux-x86_64")
        directory.mkdir(exist_ok=True)
        (directory / "bin").mkdir(exist_ok=True)
        values = dict(product="Harklight Server", source_commit=self.commit, version=self.version, source_status="")
        values.update(overrides)
        (directory / "BUILD_INFO").write_text("\n".join(k + "=" + v for k, v in values.items()) + "\n")
        (directory / "SELF_HOST.md").write_text("synthetic guide")
        for name in ("attention_server", "harklight", "harklight-migration", "harklight-postgres"):
            file = directory / "bin" / name
            file.write_text("#!/bin/sh\necho unexpected-execution >&2\nexit 97\n")
            file.chmod(0o755)
        link = directory / "bin" / "linked-harklight"
        if not link.is_symlink():
            link.symlink_to("harklight")
        self.candidate_file = self.base / "candidate.tar.gz"
        with tarfile.open(self.candidate_file, "w:gz") as tar:
            tar.add(directory, arcname=directory.name)
        self.digest = stage.archive.file_digest(self.candidate_file)

    def run_stage(self):
        return stage.stage(self.root, self.state, self.unit_dir, self.archive, self.candidate_file,
                           self.digest, self.commit, self.version)

    def test_stage_repeat_leaves_original_selected_and_source_unchanged(self):
        self.backup()
        self.candidate()
        source = stage.recovery.source_seal(self.state)
        original = stage.archive.inventory([self.package])
        first = self.run_stage()
        target = Path(first["package"])
        self.assertEqual(self.run_stage(), first)
        self.assertEqual(json.loads(Path(first["receipt"]).read_text())["candidate"], first["candidate"])
        self.assertEqual((target / "bin" / "linked-harklight").readlink(), Path("harklight"))
        self.assertEqual((target / "bin" / "harklight").stat().st_mode & 0o777, 0o755)
        self.assertEqual((self.root / "current").readlink(), Path("releases/original"))
        self.assertEqual(stage.recovery.source_seal(self.state), source)
        self.assertEqual(stage.archive.inventory([self.package]), original)
        self.assertEqual((self.dropins / stage.recovery.HOLD).read_bytes(), stage.recovery.HOLD_BYTES)
        self.assertFalse((self.root / "postgres").exists())
        self.assertFalse((target.parent / "unpublished").exists())

    def test_read_only_receipt_verification_refuses_drift_and_wrong_install(self):
        self.backup()
        self.candidate()
        first = self.run_stage()
        before = stage.archive.inventory([self.root])
        self.assertEqual(stage.verify_receipt(first["receipt"], self.root, self.state, self.unit_dir), first)
        self.assertEqual(stage.archive.inventory([self.root]), before)
        changed = Path(first["package"]) / "bin" / "harklight-migration"
        original = changed.read_bytes()
        changed.write_bytes(b"changed")
        with self.assertRaisesRegex(stage.archive.Refusal, "candidate_stage_changed"):
            stage.verify_receipt(first["receipt"], self.root, self.state, self.unit_dir)
        changed.write_bytes(original)
        self.assertEqual(stage.verify_receipt(first["receipt"], self.root, self.state, self.unit_dir), first)
        with self.assertRaisesRegex(stage.archive.Refusal, "candidate_receipt_destination_mismatch"):
            stage.verify_receipt(first["receipt"], self.base / "other", self.state, self.unit_dir)

    def test_lost_stage_reply_rechecks_published_candidate(self):
        self.backup()
        self.candidate()
        save = stage.recovery.save

        def lost(path, value):
            if Path(path).name == "candidate.json":
                raise OSError("synthetic lost stage reply")
            save(path, value)

        with patch.object(stage.recovery, "save", lost):
            with self.assertRaises(OSError):
                self.run_stage()
        result = self.run_stage()
        self.assertTrue(Path(result["receipt"]).is_file())

    def test_partial_extraction_is_rebuilt_and_published_drift_is_preserved(self):
        self.backup()
        self.candidate()

        def interrupted(tar, path, **kwargs):
            (Path(path) / "partial").write_bytes(b"partial")
            raise OSError("synthetic extraction interruption")

        with patch.object(tarfile.TarFile, "extractall", interrupted):
            with self.assertRaises(OSError):
                self.run_stage()
        partial = self.root / "migration" / ("candidate-" + self.digest) / "unpublished"
        partial.mkdir()
        (partial / "crash-remnant").write_bytes(b"partial")
        result = self.run_stage()
        changed = Path(result["package"]) / "bin" / "harklight"
        changed.write_bytes(b"changed candidate")
        with self.assertRaisesRegex(stage.archive.Refusal, "candidate_stage_changed"):
            self.run_stage()
        self.assertEqual(changed.read_bytes(), b"changed candidate")

    def test_missing_backup_and_wrong_archive_identity_refuse_before_staging(self):
        self.candidate()
        with self.assertRaises(OSError):
            self.run_stage()
        self.assertFalse((self.root / "migration").exists())
        self.backup()
        self.candidate_file.write_bytes(b"wrong archive")
        with self.assertRaisesRegex(stage.archive.Refusal, "candidate_archive_mismatch"):
            self.run_stage()
        self.assertFalse(any((self.root / "migration").glob("candidate-*")))

    def test_dirty_wrong_version_and_wrong_commit_refuse(self):
        self.backup()
        for values in ({"source_status": " M source"}, {"source_commit": "b" * 40}, {"version": "0.0.0"}):
            self.candidate(**values)
            with self.assertRaisesRegex(stage.archive.Refusal, "candidate_build_identity_mismatch"):
                self.run_stage()
            self.assertFalse((self.root / "migration" / ("candidate-" + self.digest) / "package").exists())
        self.assertEqual((self.root / "current").readlink(), Path("releases/original"))

    def test_installer_stage_command_never_executes_candidate(self):
        config = self.base / "config"
        target = config / "systemd" / "user"
        target.parent.mkdir(parents=True)
        self.unit_dir.rename(target)
        self.unit_dir = target
        self.unit = target / stage.recovery.UNIT
        self.dropins = target / (stage.recovery.UNIT + ".d")
        self.backup()
        self.candidate()
        fakebin = self.base / "fakebin"
        fakebin.mkdir()
        program = fakebin / "systemctl"
        program.write_text("#!/usr/bin/env python3\nimport os,sys\n"
                           "if 'show' in sys.argv:\n"
                           " print('LoadState=loaded\\nActiveState=inactive\\nMainPID=0\\nUnitFileState=enabled\\nFragmentPath=' + os.environ['TEST_UNIT'])\n")
        program.chmod(0o755)
        env = dict(os.environ, PATH=str(fakebin) + ":" + os.environ["PATH"],
                   XDG_CONFIG_HOME=str(config), TEST_UNIT=str(self.unit))
        tool = str(HERE.resolve().parent / "harklight-postgres.sh")
        result = subprocess.run([tool, "stage-package", str(self.candidate_file), "--root", str(self.root),
                                 "--state", str(self.state), "--backup", str(self.archive),
                                 "--sha256", self.digest, "--source-commit", self.commit, "--version", self.version],
                                env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["phase"], "staged")
        self.assertNotIn("unexpected-execution", result.stderr)
        self.assertEqual((self.root / "current").readlink(), Path("releases/original"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
