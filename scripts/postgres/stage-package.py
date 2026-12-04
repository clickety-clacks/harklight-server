#!/usr/bin/env python3
"""Stage verified migration package bytes while the original installation is held."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tarfile

spec = importlib.util.spec_from_file_location("recovery", Path(__file__).with_name("format32-recovery.py"))
recovery = importlib.util.module_from_spec(spec)
spec.loader.exec_module(recovery)
archive = recovery.archive
require = archive.require


def metadata(path, version, commit):
    values = {}
    for line in (path / "BUILD_INFO").read_text().splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            values[key] = value
    require(values.get("product") == "Harklight Server" and values.get("version") == version
            and values.get("source_commit") == commit and values.get("source_status") == "",
            "candidate_build_identity_mismatch")
    for name in ("attention_server", "harklight", "harklight-migration", "harklight-postgres"):
        file = path / "bin" / name
        require(file.is_file() and os.access(file, os.X_OK), "candidate_program_missing")
    require((path / "SELF_HOST.md").is_file(), "candidate_guide_missing")


def stage(root, state, unit_dir, backup, package, sha256, commit, version):
    require(re.fullmatch(r"[0-9a-f]{64}", sha256) is not None
            and re.fullmatch(r"[0-9a-f]{40}", commit) is not None
            and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?", version) is not None,
            "candidate_identity_invalid")
    package = Path(package).absolute()
    require(package.is_file() and archive.file_digest(package) == sha256, "candidate_archive_mismatch")
    admission = recovery.verify_backup(root, state, unit_dir, backup)
    root = Path(root).absolute()
    work = root / "migration" / ("candidate-" + sha256)
    intent = {"contract_version": 1, "backup": admission, "archive": str(package),
              "candidate": {"source_commit": commit, "version": version, "archive_sha256": sha256}}
    if work.exists():
        require(recovery.read(work / "intent.json") == intent, "candidate_stage_identity_mismatch")
    else:
        work.mkdir(mode=0o700)
        archive.sync_dir(work.parent)
        recovery.save(work / "intent.json", intent)
    partial = work / "unpublished"
    target = work / "package"
    # Only this recorded operation's unpublished extraction is disposable.
    if partial.exists():
        shutil.rmtree(partial)
    partial.mkdir(mode=0o700)
    try:
        with tarfile.open(package, "r:gz") as tar:
            members = tar.getmembers()
            prefix = "harklight-server-" + version + "-linux-x86_64"
            require(members and all(m.name == prefix or m.name.startswith(prefix + "/") for m in members),
                    "candidate_archive_layout")
            # The release package is verified first; data extraction preserves normal
            # files and internal links without writing outside this temporary tree.
            tar.extractall(partial, filter="data")
        extracted = partial / prefix
        metadata(extracted, version, commit)
        expected = archive.inventory([extracted])
        require(archive.file_digest(package) == sha256, "candidate_archive_changed")
        # Do not switch or repair a published candidate that drifted.
        if target.exists():
            metadata(target, version, commit)
            require(archive.inventory([target]) == expected, "candidate_stage_changed")
        else:
            recovery.sync_tree(extracted)
            os.replace(extracted, target)
            archive.sync_dir(work)
        recovery.verify_backup(root, state, unit_dir, backup)
        result = {**intent, "phase": "staged", "package": str(target)}
        recovery.save(work / "candidate.json", result)
        return {**result, "receipt": str(work / "candidate.json")}
    finally:
        shutil.rmtree(partial)
        archive.sync_dir(work)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("root", "state", "unit-dir", "backup", "package", "sha256", "source-commit", "version"):
        parser.add_argument("--" + name, required=True)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        result = stage(args.root, args.state, args.unit_dir, args.backup, args.package,
                       args.sha256, args.source_commit, args.version)
        print(json.dumps(result, sort_keys=True))
    except archive.Refusal as error:
        sys.stderr.write("stage-package: " + str(error) + "; original installation remains selected and held\n")
        return 2
    except (OSError, ValueError, KeyError, TypeError, tarfile.TarError):
        sys.stderr.write("stage-package: candidate_io_or_metadata_failed; preserve the original and stage journal\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
