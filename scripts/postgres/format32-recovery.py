#!/usr/bin/env python3
"""Installer backup/restore for an existing, stopped FORMAT32 installation."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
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
        "show", UNIT, "--property=LoadState,ActiveState,MainPID,FragmentPath,UnitFileState,ExecCondition,SuccessExitStatus,DropInPaths,Transient").splitlines())
    require(fields.get("LoadState") in ("loaded", "masked"), "server_unit_unavailable")
    require(fields.get("ActiveState") in ("inactive", "failed") and fields.get("MainPID") == "0",
            "server_must_be_stopped")
    return fields


def service_identity(fields, unit_dir):
    require(fields.get("Transient") == "no", "persistent_server_unit_required")
    require(fields.get("UnitFileState") in ("enabled", "disabled", "static", "indirect", "masked"),
            "unsupported_server_enablement")
    unit = unit_dir / UNIT
    if fields["UnitFileState"] == "masked":
        require(unit.is_symlink() and os.readlink(unit) == "/dev/null"
                and fields["LoadState"] == "masked" and fields["FragmentPath"] in (str(unit), "/dev/null"),
                "persistent_server_mask_required")
    else:
        require(fields["LoadState"] == "loaded" and fields["FragmentPath"] == str(unit),
                "unsupported_server_unit_location")


def original_service(fields, original, unit_dir):
    service_identity(fields, unit_dir)
    require(all(fields.get(key) == original.get(key) for key in ("FragmentPath", "UnitFileState")),
            "original_service_state_changed")


def source_openers(names, proc=Path("/proc")):
    # A user-service install observes all processes with the source owner's uid.
    # Require private owner-only store files so another unprivileged uid cannot
    # open them. Administrative/root activity must also be stopped by the operator.
    identities = set()
    for name in names:
        try:
            st = os.stat(name)
        except FileNotFoundError:
            continue
        require(st.st_uid == os.geteuid() and stat.S_ISREG(st.st_mode) and not st.st_mode & 0o077,
                "source_observation_scope_unprovable")
        identities.add((st.st_dev, st.st_ino))
    for process in proc.iterdir():
        if not process.name.isdigit():
            continue
        try:
            # /proc/PID ownership can change for a non-dumpable same-user
            # process. Its recorded UIDs, not the directory owner, set scope.
            uid_rows = [line.split()[1:] for line in (process / "status").read_text().splitlines()
                        if line.startswith("Uid:")]
            require(len(uid_rows) == 1 and len(uid_rows[0]) == 4
                    and all(value.isdecimal() for value in uid_rows[0]), "source_openers_unobservable")
            if str(os.geteuid()) not in uid_rows[0] and os.geteuid() != 0:
                continue
            fds = list((process / "fd").iterdir())
        except (FileNotFoundError, ProcessLookupError):
            continue  # The process exited; permission failures are not exits.
        except PermissionError:
            raise archive.Refusal("source_openers_unobservable")
        for fd in fds:
            try:
                st = fd.stat()
            except FileNotFoundError:
                continue  # A descriptor closed during observation.
            except PermissionError:
                raise archive.Refusal("source_openers_unobservable")
            require((st.st_dev, st.st_ino) not in identities, "source_store_open")


def source_seal(state, required=True):
    main = Path(state) / "relay.sqlite3"
    require(not required or main.is_file(), "format32_source_missing")
    names = [str(main) + suffix for suffix in ("", "-wal", "-shm", "-journal")]
    source_openers(names)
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
    observed = stopped()
    verify_hold(unit_dir, observed)


def verify_hold(unit_dir, observed, pending_dependency=False):
    """Check the persistent hold without installing or reloading anything."""
    directory = unit_dir / (UNIT + ".d")
    require((directory / HOLD).read_bytes() == HOLD_BYTES, "service_hold_missing")
    service_identity(observed, unit_dir)
    if observed["UnitFileState"] != "masked":
        # Check the loaded command, including failure handling, not just our
        # drop-in's bytes. A later drop-in can reset ExecCondition.
        require(re.search(r"\{\s*path=/usr/bin/false\s*;[^}]*ignore_errors=no\s*;", observed.get("ExecCondition", "")),
                "service_hold_ineffective")
        # ExecCondition also accepts SuccessExitStatus. systemctl show renders
        # numeric exit codes and signal names; false exits with code 1.
        statuses = observed.get("SuccessExitStatus")
        signal_names = {name.removeprefix("SIG") for name in signal.Signals.__members__}
        require(statuses is not None and all(
            (s.isdecimal() and 0 <= int(s) <= 255) or s in signal_names
            or re.fullmatch(r"RT(?:MIN\+|MAX-)\d+", s)
            for s in statuses.split()), "service_success_status_unobservable")
        require(not any(s.isdecimal() and int(s) == 1 for s in statuses.split()),
                "service_hold_ineffective")
        # No runtime drop-in may be the reason this persistent hold appears to
        # work now but disappears at reboot. Unusual escaped paths refuse.
        expected = {str(p) for p in directory.glob("*.conf")}
        loaded = set(observed.get("DropInPaths", "").split())
        allowed = {str(directory / "postgres.conf")} if pending_dependency else set()
        require((loaded ^ expected) <= allowed, "persistent_service_configuration_unproved")


def physical_root(path):
    path = str(path).rstrip(os.sep) or os.sep
    return os.path.normpath(os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path)))


def make_directory(path):
    if path.exists():
        require(path.is_dir() and not path.is_symlink(), "recovery_directory_conflict")
        return
    make_directory(path.parent)
    path.mkdir(mode=0o700)
    archive.sync_dir(path.parent)


def work_directory(root, output):
    import hashlib
    key = hashlib.sha256(str(output).encode()).hexdigest()[:24]
    return root / "migration" / ("format32-" + key)


def link_chain(path):
    """Return every physical link traversed, including parent links, and target."""
    require(os.path.isabs(path), "backup_capture_path")
    pending = str(path).split("/")
    current, links = Path("/"), []
    while pending:
        part = pending.pop(0)
        if part in ("", "."):
            continue
        if part == "..":
            current = current.parent
            continue
        current = current / part
        if stat.S_ISLNK(current.lstat().st_mode):
            links.append(current)
            require(len(links) <= 40, "external_link_chain_unresolvable")
            target = os.readlink(current)
            current = Path("/") if os.path.isabs(target) else current.parent
            pending = target.split("/") + pending
    return links, current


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
    def covered(path):
        physical = Path(physical_root(path))
        for capture in captures:
            existing = Path(physical_root(capture["path"]))
            if physical == existing or (existing.is_dir() and not existing.is_symlink()
                                        and existing in physical.parents):
                return True
        return False

    selected_paths = {}
    for path in externals:
        require(Path(path).is_file(), "external_file_missing")
        links, real = link_chain(path)
        require(real.is_file(), "external_file_missing")
        # Coverage of a configured spelling and coverage of its bytes are
        # separate: two aliases need two links even when their target is shared.
        if not covered(path):
            # Publish the selected leaf at its captured physical location, not
            # through a parent link that this same archive may need to repair.
            captures.append({"name": "external-path-" + str(len(captures)),
                             "path": physical_root(path), "configured_path": path})
        for link in links:
            selected_paths.setdefault(link, set()).add((tuple(links), real))
        for dependency in [*links, real]:
            if not covered(dependency):
                captures.append({"name": "external-target-" + str(len(captures)), "path": str(dependency)})
    # A symlink is not a copy of its target. Refuse an otherwise incomplete
    # archive when a tree depends on bytes outside the explicitly captured set.
    roots = [Path(c["path"]) for c in captures]
    for root_path in roots:
        candidates = [root_path]
        if root_path.is_dir() and not root_path.is_symlink():
            for parent, dirs, names in os.walk(root_path):
                candidates.extend(Path(parent) / name for name in dirs + names)
        for path in candidates:
            if path.is_symlink() and path.exists():
                if path == unit_dir / UNIT and os.readlink(path) == "/dev/null":
                    continue  # A persistent original systemd mask, not file data.
                links, target = link_chain(path)
                # A directory alias used to select a configured file requires
                # its links and that leaf, not unrelated directory siblings.
                # The leaf may leave this directory through another symlink.
                # Membership in the recorded traversal proves selection; final
                # filesystem ancestry does not. Require the entire selected
                # chain and its bytes to be captured.
                selected_directory = target.is_dir() and any(
                    all(covered(link) for link in chain) and covered(leaf)
                    for chain, leaf in selected_paths.get(Path(physical_root(path)), set()))
                require(all(covered(p) for p in links) and (covered(target) or selected_directory),
                        "backup_external_link_target_uncaptured")
    return captures


def backup(root, state, unit_dir, output, externals):
    root, state, unit_dir = helper_state(root, state, unit_dir)
    output = Path(output).absolute()
    work = work_directory(root, output)
    journal_path = work / "backup.json"
    intent_path = work.with_name(work.name + ".intent.json")
    if journal_path.exists():
        journal = read(journal_path)
        require(journal["root"] == str(root) and journal["state"] == str(state)
                and journal["archive"] == str(output) and journal["unit_dir"] == str(unit_dir),
                "backup_identity_mismatch")
        original_service(stopped(), journal["service"], unit_dir)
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
        service_identity(observed, unit_dir)
        require(not (unit_dir / (UNIT + ".d") / HOLD).exists(), "service_already_held_by_another_operation")
        current = root / "current"
        require(current.is_symlink(), "original_package_selection_missing")
        package = current.resolve(strict=True)
        require(root / "releases" in package.parents and (package / "BUILD_INFO").is_file(), "original_package_missing")
        journal = {"version": 1, "operation_id": str(uuid.uuid4()), "root": str(root), "state": str(state),
                   "unit_dir": str(unit_dir), "archive": str(output), "package": str(package),
                   "current_link": os.readlink(current), "service": observed,
                   "source_seal": source_seal(state), "phase": "holding"}
        # Attribute the work directory BEFORE creating it. A failed first
        # backup.json write can then retry without adopting unrelated contents.
        make_directory(work.parent)
        if intent_path.exists():
            intent = read(intent_path)
            require(all(intent.get(k) == journal[k] for k in journal if k != "operation_id"),
                    "backup_intent_changed")
            journal = intent
            if work.exists():
                require(not work.is_symlink() and work.is_dir()
                        and work.stat().st_uid == os.geteuid()
                        and not work.stat().st_mode & 0o077
                        and {p.name for p in work.iterdir()} <= {"backup.json.partial"},
                        "backup_work_directory_unowned")
        else:
            require(not os.path.lexists(work), "backup_work_directory_unowned")
            save(intent_path, journal)
        make_directory(work)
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


def verify_setup_publication(root, unit_dir, setup):
    from pathlib import Path
    import hashlib, json, os, stat
    attempt = setup.get('attempt_id') or setup.get('operation_id')
    if not attempt: return
    for parent, name, source, digest in [
            (Path(unit_dir), 'harklight-postgres.service.partial', 'intended-unit', 'unit_sha256'),
            (Path(unit_dir) / 'harklight-server.service.d', 'postgres.conf.partial', 'intended-dropin', 'dropin_sha256')]:
        stage = parent / ('.harklight-setup-' + attempt)
        if not os.path.lexists(stage): continue
        st = stage.lstat()
        if (not stat.S_ISDIR(st.st_mode) or st.st_uid != setup['uid']
                or stat.S_IMODE(st.st_mode) & 0o077 or setup['phase'] == 'complete'):
            raise ValueError('unowned publication stage')
        names = {p.name for p in stage.iterdir()}
        owner = stage / '.owner.json'
        identity = {k: setup[k] for k in ('operation_id', 'attempt_id', 'uid')}
        if not os.path.lexists(owner):
            if setup['phase'] not in ('unit-intent', 'recreating') or not names <= {'.owner.json.partial'}:
                raise ValueError('publication ownership missing')
            partial = stage / '.owner.json.partial'
            if os.path.lexists(partial):
                st = partial.lstat()
                if (not stat.S_ISREG(st.st_mode) or st.st_uid != setup['uid']
                        or stat.S_IMODE(st.st_mode) & 0o077
                        or not json.dumps(identity).encode().startswith(partial.read_bytes())):
                    raise ValueError('publication ownership partial differs')
            continue
        if owner.is_symlink() or json.loads(owner.read_text()) != identity:
            raise ValueError('publication ownership differs')
        if not names <= {'.owner.json', name}: raise ValueError('unknown publication file')
        pending = stage / name
        if not os.path.lexists(pending): continue
        st = pending.lstat()
        intended = (Path(root) / 'postgres' / source).read_bytes()
        if (not stat.S_ISREG(st.st_mode) or st.st_uid != setup['uid'] or stat.S_IMODE(st.st_mode) & 0o077
                or hashlib.sha256(intended).hexdigest() != setup.get(digest)
                or not intended.startswith(pending.read_bytes())):
            raise ValueError('publication partial differs from owned intent')

def verify_backup(root, state, unit_dir, output, pristine=False, pre_export=False, material_map=None):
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
    original_service(observed, journal["service"], unit_dir)
    require(source_seal(state) == journal["source_seal"], "backup_source_changed")
    require(os.readlink(root / "current") == journal["current_link"], "original_package_selection_changed")
    captures = manifest["plan"]["captures"]
    # Loaded manager observations cannot prove what the next boot will read.
    # Original drop-ins must still match the archive, and the only extra file
    # permitted here is the digest-pinned local setup dependency.
    dropins = unit_dir / (UNIT + ".d")
    expected_dropins = {Path(c["path"]).name for c in captures
                        if c["name"].startswith("service-dropin-")}
    observed_dropins = {p.name for p in dropins.iterdir()}
    setup = None
    if (root / "postgres-setup.json").exists():
        setup = read(root / "postgres-setup.json")
        require(setup.get("root") == str(root) and setup.get("state") == str(state)
                and setup.get("unit_dir") == str(unit_dir), "setup_identity_mismatch")
    # Pending publication is attributable only to the migration's durable
    # intent and its owned setup attempt, never merely to a familiar filename.
    bound = False
    if setup is not None and setup.get("migration_operation_id"):
        intent = read(root / "migration" / ("convert-" + journal["operation_id"] + ".intent.json"))
        bound = (intent["backup"]["archive_sha256"] == journal["archive_sha256"]
                 and intent["setup_operation_id"] == setup["operation_id"] == setup["migration_operation_id"]
                 and intent["setup_options"]["port"] == str(setup["port"])
                 and intent["setup_options"]["service"] == str(setup["service"]))
        require(bound, "setup_identity_mismatch")
        marker = root / "postgres/.setup-owner.json"
        if setup["phase"] != "complete" and marker.exists():
            owner = read(marker)
            require(owner["operation_id"] == setup["operation_id"]
                    and owner.get("attempt_id") == setup.get("attempt_id"), "setup_identity_mismatch")
    if setup is not None:
        try:
            verify_setup_publication(root, unit_dir, setup)
        except ValueError:
            raise archive.Refusal("setup_service_dropin_changed")
    pending = bound and setup["phase"] != "complete"
    pending_dependency = False
    if pending and setup.get("dropin_sha256"):
        intended = root / "postgres/intended-dropin"
        if intended.exists():
            require(archive.file_digest(intended) == setup["dropin_sha256"], "setup_service_dropin_changed")
            # Only the setup dependency directives can explain a cached path
            # difference. They cannot reset the original service hold.
            require(intended.read_text() == "[Unit]\nWants=harklight-postgres.service\nAfter=harklight-postgres.service\n",
                    "setup_service_dropin_changed")
            pending_dependency = True
    if pending and setup.get("service") == 1:
        # The per-destination stage has just passed ownership/content checks.
        observed_dropins.discard(".harklight-setup-" + setup["attempt_id"])
    extra = observed_dropins - expected_dropins
    allowed = {"postgres.conf"} if setup is not None and setup.get("service") == 1 else set()
    if pending_dependency:
        allowed.add("postgres.conf.partial")
    require(extra <= allowed, "unexpected_service_dropin")
    for name in extra:
        path = dropins / name
        require(not path.is_symlink() and archive.file_digest(path) == setup.get("dropin_sha256"),
                "setup_service_dropin_changed")
    verify_hold(unit_dir, observed, pending_dependency)
    require(expected_dropins <= observed_dropins, "original_service_dropin_missing")
    for index, capture in enumerate(captures):
        if not (pristine or pre_export) and capture["name"] not in ("package", "service-unit") \
                and not capture["name"].startswith("service-dropin-"):
            continue
        prefix = "payload/" + str(index)
        rows = [r for r in manifest["inventory"] if r["member"] == prefix or r["member"].startswith(prefix + "/")]
        allowed_extra = ()
        if pre_export and capture["name"] == "state" and setup is not None:
            allowed_extra = ("payload/0/postgres.env",)
            temporary = state / "postgres.env.tmp"
            if pending and setup["phase"] in ("env-intent", "recreating") and temporary.exists():
                st = temporary.lstat()
                require(stat.S_ISREG(st.st_mode) and st.st_uid == setup["uid"]
                        and not stat.S_IMODE(st.st_mode) & 0o077, "setup_environment_partial_unowned")
                allowed_extra += ("payload/0/postgres.env.tmp",)
        require(matches(Path(capture["path"]), rows, allowed_extra), "original_package_or_unit_changed")
    if material_map is not None:
        require(pre_export, "material_check_requires_pre_export")
        selected = read(material_map)
        require(isinstance(selected, dict), "material_map_invalid")
        archived_entries = {}
        for row in manifest["inventory"]:
            _, index, *suffix = row["member"].split("/")
            location = Path(manifest["resolved_capture_roots"][int(index)]).joinpath(*suffix)
            archived_entries[str(location)] = row
        for name, path in selected.items():
            require(isinstance(path, str) and os.path.isabs(path), "material_map_invalid")
            builtin = name in ("server.env", "person-id") or name.startswith(("tls/", "owner/"))
            if builtin:
                require(path == str(state / name) and ".." not in Path(name).parts, "material_map_invalid")
                state_index = next(i for i, c in enumerate(captures) if c["name"] == "state")
                captured_state = manifest["resolved_capture_roots"][state_index]
                require(physical_root(state) == captured_state, "state_capture_route_changed")
                # Parent aliases above the verified state capture belong to its
                # deployment location; traverse built-ins from that anchor.
                links, target = link_chain(str(Path(captured_state) / name))
            else:
                links, target = link_chain(path)
            for link in links:
                recorded = archived_entries.get(str(link))
                require(recorded is not None and recorded["kind"] == "symlink"
                        and os.readlink(link) == recorded["target"], "selected_material_path_not_in_backup")
            original = archived_entries.get(str(target))
            require(original is not None and original["kind"] == "file"
                    and os.path.getsize(path) == original["size"]
                    and archive.file_digest(path) == original["sha256"], "selected_material_not_in_backup")
    return {"contract_version": 1, "operation_id": journal["operation_id"],
            "archive": str(output), "archive_sha256": journal["archive_sha256"],
            "root": str(root), "state": str(state), "unit_dir": str(unit_dir)}


def matches(path, rows, allowed_extra=()):
    if not os.path.lexists(path):
        return False
    actual = archive.inventory([path])
    expected = []
    for row in rows:
        row = dict(row)
        row["member"] = "payload/0" + row["member"][len(rows[0]["member"]):]
        expected.append(row)
    original_members = {r["member"] for r in expected}
    actual = [r for r in actual if r["member"] not in allowed_extra or r["member"] in original_members]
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


def restore_destinations(manifest):
    captures = manifest["plan"]["captures"]
    roots = manifest["resolved_capture_roots"]
    require(len(roots) == len(captures), "restore_capture_roots_missing")
    require(all(physical_root(c["path"]) == p for c, p in zip(captures, roots)),
            "restore_destination_alias_changed")


def restore_service_configuration(unit_dir, captures, journal, operation_id):
    expected = {Path(c["path"]).name for c in captures if c["name"].startswith("service-dropin-")}
    # Completed restore retries may have already removed our hold. Only names
    # authorized by the pinned copy journal are recovery-owned; none ends .conf.
    permitted = set(expected)
    for index in journal.get("copying", []):
        capture = captures[index]
        if capture["name"].startswith("service-dropin-"):
            name = Path(capture["path"]).name
            permitted.update({name + ".restore-" + operation_id, name + ".pre-restore-" + operation_id})
    directory = unit_dir / (UNIT + ".d")
    try:
        actual = {p.name for p in directory.iterdir()}
    except FileNotFoundError:
        # Known absence is recoverable; a dangling alias or an unreadable
        # directory is not evidence of an empty configuration.
        require(not os.path.lexists(directory), "service_dropins_unobservable")
        actual = set()
    require(actual <= permitted,
            "service_configuration_changed_preserve_for_repair")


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
    original_service(stopped(), original["service"], unit_dir)
    captures = manifest["plan"]["captures"]
    journal = read(journal_path) if journal_path.exists() else {}
    if journal:
        require(journal.get("archive_sha256") == original["archive_sha256"]
                and journal.get("operation_id") == original["operation_id"], "restore_identity_mismatch")
    # Refusals must precede any replacement, including a resume. Neither the
    # destination nor a retargeted alias is allowed to supply its own expected
    # service configuration or physical location.
    restore_destinations(manifest)
    restore_service_configuration(unit_dir, captures, journal, original["operation_id"])
    source_seal(state, required=False)
    if not (work / "backup.json").exists():
        work.mkdir(mode=0o700, parents=True, exist_ok=True)
        archive.sync_dir(work.parent)
        archive.sync_dir(root)
        save(work / "plan.json", manifest["plan"])
        save(work / "backup.json", original)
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
        restore_destinations(manifest)
        path = Path(manifest["resolved_capture_roots"][index])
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
                    require((not path.is_dir() or path.is_symlink())
                            and archive.inventory([path]) == archive.inventory([previous]),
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
    restore_service_configuration(unit_dir, captures, journal, original["operation_id"])
    require(source_seal(state) == original["source_seal"], "restored_source_mismatch")
    journal["phase"] = "restored"
    save(journal_path, journal)
    # The service remains stopped. Remove only this operation's inhibition after
    # every capture is restored and the completed restore is durable.
    hold_file = unit_dir / (UNIT + ".d") / HOLD
    hold(unit_dir)
    original_service(stopped(), original["service"], unit_dir)
    require(hold_file.read_bytes() == HOLD_BYTES, "service_hold_conflict")
    hold_file.unlink()
    archive.sync_dir(hold_file.parent)
    systemctl("daemon-reload")
    original_service(stopped(), original["service"], unit_dir)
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
    parser.add_argument("--pre-export", action="store_true")
    parser.add_argument("--material-map")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.command == "backup":
            externals = json.load(sys.stdin)
            require(isinstance(externals, list) and all(isinstance(p, str) and os.path.isabs(p) for p in externals),
                    "external_file_list_invalid")
            result = backup(args.root, args.state, args.unit_dir, args.archive, externals)
        elif args.command == "verify-backup":
            result = verify_backup(args.root, args.state, args.unit_dir, args.archive, args.pristine, args.pre_export, args.material_map)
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
