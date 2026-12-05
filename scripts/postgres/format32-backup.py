#!/usr/bin/env python3
"""Internal archive primitive for the installer's stopped FORMAT32 recovery.

This does not stop services, choose rollback eligibility, or restore live paths.
The installer must establish those conditions before calling it. `stage` verifies
the whole archive before unpacking into a new private directory; publication of
those files belongs to the installer's recovery journal.
"""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import sys
import tarfile
import tempfile


class Refusal(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Refusal(reason)


def digest(stream):
    h = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        h.update(chunk)
    return h.hexdigest()


def file_digest(path):
    with open(path, "rb") as stream:
        return digest(stream)


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def json_bytes(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def capture_plan(plan):
    require(plan.get("contract_version") == 1, "backup_plan_version")
    require(isinstance(plan.get("operation_id"), str) and plan["operation_id"], "backup_operation_missing")
    captures = plan.get("captures")
    require(isinstance(captures, list) and captures, "backup_captures_missing")
    names, paths = set(), []
    for capture in captures:
        name, path = capture.get("name"), capture.get("path")
        require(isinstance(name, str) and name and name not in names, "backup_capture_name")
        require(isinstance(path, str) and os.path.isabs(path), "backup_capture_path")
        # A trailing separator must not turn the final symlink into a parent
        # to resolve. Preserve the caller's spelling in the plan itself.
        path = path.rstrip(os.sep) or os.sep
        require(os.path.lexists(path), "backup_capture_missing")
        # Resolve the parent, retaining a final symlink as a captured link.
        path = os.path.normpath(os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path)))
        require(path != "/", "backup_capture_root")
        require(all(os.path.commonpath([path, old]) not in (path, old) for old in paths), "backup_capture_overlap")
        names.add(name)
        paths.append(path)
    require({"state", "package"} <= names, "backup_state_or_package_missing")
    for capture, path in zip(captures, paths):
        if capture["name"] in ("state", "package"):
            require(stat.S_ISDIR(os.lstat(path).st_mode), "backup_state_or_package_not_directory")
    return paths


def inventory(paths):
    rows = []

    def visit(path, member):
        st = os.lstat(path)
        row = {"member": member, "mode": stat.S_IMODE(st.st_mode), "uid": st.st_uid, "gid": st.st_gid}
        if stat.S_ISREG(st.st_mode):
            row.update(kind="file", size=st.st_size, sha256=file_digest(path))
        elif stat.S_ISDIR(st.st_mode):
            row.update(kind="directory")
        elif stat.S_ISLNK(st.st_mode):
            row.update(kind="symlink", target=os.readlink(path))
        else:
            raise Refusal("backup_unsupported_file_type")
        rows.append(row)
        if row["kind"] == "directory":
            for name in sorted(os.listdir(path)):
                visit(os.path.join(path, name), member + "/" + name)

    for index, path in enumerate(paths):
        visit(path, "payload/" + str(index))
    return rows


def create(plan, archive):
    paths = capture_plan(plan)
    archive = Path(archive).absolute()
    require(not archive.exists(), "backup_already_exists")
    require(all(os.path.commonpath([os.path.realpath(archive), p]) != p for p in paths), "backup_inside_capture")
    rows = inventory(paths)
    require_restorable_ownership(rows)
    manifest = {"format": "harklight-format32-backup", "version": 1,
                "plan": plan, "resolved_capture_roots": paths, "inventory": rows}
    fd, partial = tempfile.mkstemp(prefix=".format32-backup-", dir=archive.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            with tarfile.open(fileobj=stream, mode="w", dereference=False) as tar:
                for row in rows:
                    _, index, *relative = row["member"].split("/")
                    path = os.path.join(paths[int(index)], *relative)
                    # Preserve hard-linked files as independent byte copies. The
                    # archive also preserves symbolic links without following them.
                    tar.inodes.clear()
                    info = tar.gettarinfo(path, arcname=row["member"])
                    if info.isfile():
                        with open(path, "rb") as source:
                            tar.addfile(info, source)
                    else:
                        tar.addfile(info)
                body = json_bytes(manifest)
                info = tarfile.TarInfo("MANIFEST.json")
                info.size, info.mode = len(body), 0o600
                tar.addfile(info, io.BytesIO(body))
            stream.flush()
            os.fsync(stream.fileno())
        require(inventory(paths) == rows, "backup_source_changed")
        sha = file_digest(partial)
        verify(partial, sha)
        # A completed archive is never overwritten, including a same-name retry.
        os.link(partial, archive)
        sync_dir(archive.parent)
        return {"archive_sha256": sha, "operation_id": plan["operation_id"], "entries": len(rows)}
    finally:
        os.unlink(partial)


def verify(archive, expected_sha256):
    require(file_digest(archive) == expected_sha256, "backup_checksum_mismatch")
    with tarfile.open(archive, "r:") as tar:
        members = tar.getmembers()
        names = [m.name for m in members]
        require(len(names) == len(set(names)) and "MANIFEST.json" in names, "backup_inventory_mismatch")
        manifest = json.load(tar.extractfile("MANIFEST.json"))
        require(manifest.get("format") == "harklight-format32-backup" and manifest.get("version") == 1,
                "backup_format_mismatch")
        rows = manifest["inventory"]
        expected = {row["member"] for row in rows}
        require(len(expected) == len(rows) and set(names) == expected | {"MANIFEST.json"}, "backup_inventory_mismatch")
        by_name = {row["member"]: row for row in rows}
        captures = manifest["plan"]["captures"]
        roots = manifest.get("resolved_capture_roots")
        require(isinstance(roots, list) and len(roots) == len(captures)
                and all(isinstance(p, str) and os.path.isabs(p) and p != "/"
                        and os.path.normpath(p) == p for p in roots), "backup_capture_roots_missing")
        require({"state", "package"} <= {c["name"] for c in captures}, "backup_state_or_package_missing")
        for row in rows:
            name = row["member"]
            parts = name.split("/")
            require(len(parts) >= 2 and parts[0] == "payload" and parts[1] in {str(i) for i in range(len(captures))}
                    and all(p not in ("", ".", "..") for p in parts), "backup_inventory_path")
            if len(parts) > 2:
                require(by_name.get(name.rsplit("/", 1)[0], {}).get("kind") == "directory", "backup_inventory_parent")
            member = tar.getmember(name)
            require((member.mode, member.uid, member.gid) == (row["mode"], row["uid"], row["gid"]), "backup_metadata_mismatch")
            kind = row["kind"]
            if kind == "file":
                require(member.isfile() and member.size == row["size"], "backup_file_mismatch")
                require(digest(tar.extractfile(member)) == row["sha256"], "backup_file_mismatch")
            elif kind == "directory":
                require(member.isdir(), "backup_directory_mismatch")
            elif kind == "symlink":
                require(member.issym() and member.linkname == row["target"], "backup_link_mismatch")
            else:
                raise Refusal("backup_inventory_kind")
        require(all("payload/" + str(i) in expected for i in range(len(captures))), "backup_capture_missing")
        return manifest


def require_restorable_ownership(rows):
    # This user-service recovery path supports the invoking owner's files and
    # groups only. Refuse unsupported captures before creating an archive, not
    # after the installer has begun replacing the original installation.
    groups = set(os.getgroups()) | {os.getegid()}
    require(all(row["uid"] == os.geteuid() and row["gid"] in groups for row in rows),
            "backup_ownership_not_restorable")


def stage(archive, expected_sha256, destination):
    manifest = verify(archive, expected_sha256)
    destination = Path(destination).absolute()
    require(not os.path.lexists(destination), "restore_stage_already_exists")
    # Captures may now be missing, so do not call capture_plan (which requires
    # them to exist). Compare both the recorded names and resolved parent aliases
    # before even creating the temporary staging directory.
    destinations = {os.path.abspath(destination), os.path.realpath(destination)}
    # Parent symlinks may have been retargeted since capture. The physical roots
    # used to read the archive must remain excluded even when today's aliases
    # resolve elsewhere. Keep the original spellings and today's aliases too.
    for capture, physical in zip(manifest["plan"]["captures"], manifest["resolved_capture_roots"]):
        paths = {physical, os.path.realpath(physical),
                 os.path.abspath(capture["path"]), os.path.realpath(capture["path"])}
        require(all(os.path.commonpath([target, source]) != source
                    for target in destinations for source in paths), "restore_stage_inside_capture")
    require_restorable_ownership(manifest["inventory"])
    scratch = Path(tempfile.mkdtemp(prefix=".format32-restore-", dir=destination.parent))
    try:
        with tarfile.open(archive, "r:") as tar:
            rows = manifest["inventory"]
            # Directories stay writable until children have been restored.
            for row in sorted(rows, key=lambda r: (r["member"].count("/"), r["member"])):
                path = scratch / row["member"]
                path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                if row["kind"] == "directory":
                    path.mkdir(mode=0o700)
                elif row["kind"] == "symlink":
                    path.symlink_to(row["target"])
                else:
                    with open(path, "xb") as out, tar.extractfile(row["member"]) as source:
                        shutil.copyfileobj(source, out, 1024 * 1024)
                        out.flush()
                        os.fsync(out.fileno())
            for row in reversed(rows):
                path = scratch / row["member"]
                os.chown(path, row["uid"], row["gid"], follow_symlinks=False)
                if row["kind"] != "symlink":
                    os.chmod(path, row["mode"])
                    if row["kind"] == "directory":
                        sync_dir(path)
                    else:
                        with open(path, "rb") as restored:
                            os.fsync(restored.fileno())
            with open(scratch / "MANIFEST.json", "xb") as out:
                os.chmod(out.name, 0o600)
                out.write(json_bytes(manifest))
                out.flush()
                os.fsync(out.fileno())
        # Re-read the extracted bytes before publishing the complete staging tree.
        paths = [scratch / "payload" / str(i) for i in range(len(manifest["plan"]["captures"]))]
        require(inventory(paths) == rows, "restore_stage_mismatch")
        sync_dir(scratch / "payload")
        sync_dir(scratch)
        os.rename(scratch, destination)
        sync_dir(destination.parent)
        return {"archive_sha256": expected_sha256, "operation_id": manifest["plan"]["operation_id"],
                "entries": len(rows)}
    finally:
        if scratch.exists():
            shutil.rmtree(scratch)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    create_args = commands.add_parser("create")
    create_args.add_argument("plan")
    create_args.add_argument("archive")
    for name in ("verify", "stage"):
        command = commands.add_parser(name)
        command.add_argument("archive")
        command.add_argument("sha256")
        if name == "stage":
            command.add_argument("destination")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.command == "create":
            with open(args.plan) as stream:
                result = create(json.load(stream), args.archive)
        elif args.command == "verify":
            manifest = verify(args.archive, args.sha256)
            result = {"archive_sha256": args.sha256, "operation_id": manifest["plan"]["operation_id"],
                      "entries": len(manifest["inventory"])}
        else:
            result = stage(args.archive, args.sha256, args.destination)
        print(json.dumps(result, sort_keys=True))
    except Refusal as error:
        sys.stderr.write("format32-backup: " + str(error) + "\n")
        return 2
    except (OSError, ValueError, KeyError, TypeError, tarfile.TarError):
        # Private files and configuration are never included in diagnostics.
        sys.stderr.write("format32-backup: archive_io_or_format_error\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
