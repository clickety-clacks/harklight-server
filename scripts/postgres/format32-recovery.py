#!/usr/bin/env python3
"""Installer backup/restore for an existing, stopped FORMAT32 installation."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import uuid

spec = importlib.util.spec_from_file_location("archive", Path(__file__).with_name("format32-backup.py"))
archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(archive)
require = archive.require
UNIT = "harklight-server.service"
HOLD = "99-harklight-migration-hold.conf"
HOLD_BYTES = b"[Service]\nExecCondition=/usr/bin/false\nRestart=no\n"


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
    require(not (root / "postgres").exists() and not (state / "postgres.env").exists(),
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
