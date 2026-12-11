#!/usr/bin/env python3
"""Migration journal boundary cases with real private PostgreSQL and service observations."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest

# Reuse the canonical real-cluster fixture, without inheriting its test methods.
spec = importlib.util.spec_from_file_location("setup_fixture", Path(__file__).with_name("setup-recovery-test.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
TOOL, PG = fixture.TOOL, fixture.PG


class MigrationBindingTest(unittest.TestCase):
    setup = fixture.SetupRecoveryTest.setup
    sql = fixture.SetupRecoveryTest.sql
    tearDown = fixture.SetupRecoveryTest.tearDown

    def setUp(self):
        old_mask = os.umask(0o077)
        self.addCleanup(os.umask, old_mask)
        fixture.SetupRecoveryTest.setUp(self)
        self.service = False
        self.state = self.root / "state"
        (self.state / "relay.sqlite3").write_bytes(b"synthetic stopped source")
        self.key = self.base / "external.key"
        self.key.write_text("original key")
        (self.state / "server.env").write_text("export ATTENTION_SERVER_KEYFILE=" + str(self.key) + "\n")
        package = self.root / "releases/original"
        package.mkdir(parents=True)
        (package / "BUILD_INFO").write_text("source_commit=original\n")
        (self.root / "current").symlink_to("releases/original")
        self.unit = self.units / "harklight-server.service"
        self.unit.write_text("original unit")
        self.dropins = self.units / "harklight-server.service.d"
        self.dropins.mkdir()
        (self.dropins / "zz-original.conf").write_text("# original override\n")
        binary = self.base / "bin"
        binary.mkdir()
        manager = binary / "systemctl"
        manager.write_text('''#!/usr/bin/env python3
import json,os,sys,subprocess
from pathlib import Path
args=sys.argv[1:]
u=Path(os.environ['XDG_CONFIG_HOME'])/'systemd/user/harklight-server.service'
d=Path(str(u)+'.d')
masked=u.is_symlink() and os.readlink(u)=='/dev/null'
cache=Path(os.environ['TEST_CACHE'])
paths=' '.join(str(p) for p in sorted(d.glob('*.conf')))
if 'daemon-reload' in args:
 cache.write_text(json.dumps(paths)); sys.exit(0)
if 'enable' in args:
 sys.exit(subprocess.call([os.environ['TEST_PG']+'/pg_ctl','-D',os.environ['TEST_ROOT']+'/postgres/data','-l',os.environ['TEST_ROOT']+'/postgres/test.log','-w','start'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL))
if 'stop' in args:
 subprocess.call([os.environ['TEST_PG']+'/pg_ctl','-D',os.environ['TEST_ROOT']+'/postgres/data','-m','fast','-w','stop'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL); sys.exit(0)
v=dict(LoadState='masked' if masked else 'loaded',ActiveState='inactive',MainPID='0',
       FragmentPath='/dev/null' if masked else str(u),UnitFileState='masked' if masked else 'enabled',
       Transient='no',SuccessExitStatus='',DropInPaths=json.loads(cache.read_text()) if cache.exists() else paths,
       ExecCondition='{ path=/usr/bin/false ; argv[]=/usr/bin/false ; ignore_errors=no ; }' if (d/'99-harklight-migration-hold.conf').exists() else '')
# These are deliberately cached observations: changing the original file does
# not simulate a reload. Admission must inspect the on-disk bytes independently.
prop=next((x.split('=',1)[1] for x in args if x.startswith('--property=')),None)
if prop:
 print(v.get(prop,'') if '--value' in args else '\\n'.join(k+'='+v[k] for k in prop.split(',')))
 sys.exit(0)
if 'is-active' in args: sys.exit(3)
sys.exit(0)
''')
        manager.chmod(0o700)
        self.fake_dir = self.base / "fake"
        self.fake_dir.mkdir()
        self.fake = TOOL.parent / "postgres/fake-migration.sh"
        self.env.update(PATH=str(binary) + ":" + os.environ["PATH"],
                        FAKE_DIR=str(self.fake_dir), FAKE_PSQL=str(PG / "psql"), FAKE_FAIL_AT="export",
                        TEST_ROOT=str(self.root), TEST_PG=str(PG), TEST_CACHE=str(self.base / "loaded.json"))
        self.archive = self.base / "original.tar"

    def backup(self):
        result = subprocess.run([str(TOOL), "backup", str(self.archive), *self.args, "--no-service"],
                                env=self.env, text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)

    def fault_tool(self, old, new):
        source = TOOL.read_text()
        self.assertEqual(source.count(old), 1, old)
        directory = self.base / "tool"
        directory.mkdir(exist_ok=True)
        helpers = directory / "postgres"
        if not helpers.exists(): helpers.symlink_to(TOOL.parent / "postgres")
        tool = directory / "harklight-postgres"
        tool.write_text(source.replace(old, new)); tool.chmod(0o700)
        return tool

    def work(self):
        records = list((self.root / "migration").glob("convert-*.intent.json"))
        self.assertEqual(len(records), 1)
        return Path(str(records[0]).removesuffix(".intent.json"))

    def migrate(self, tool=TOOL, resume=False):
        args = [str(tool), "migrate", *self.args, "--backup", str(self.archive),
                "--migration-bin", str(self.fake)]
        if not self.service: args += ["--no-service"]
        if resume: args += ["--resume", str(self.work())]
        result = subprocess.run(args, env=self.env, text=True, capture_output=True, timeout=60)
        self.assertNotEqual(result.returncode, 0, "export fault should prevent completion")
        return result

    def reaches_export(self, resume):
        (self.fake_dir / "failed.export").unlink(missing_ok=True)
        result = self.migrate(resume=resume)
        self.assertIn('migration step "export" failed', result.stderr)
        self.assertIn("fake_injected_failure", (self.work() / "export.err").read_text())
        self.assertTrue((self.fake_dir / "failed.export").exists())
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "complete")

    def initial_boundary(self, anchor):
        self.backup()
        tool = self.fault_tool(anchor, anchor + "\n    raise SystemExit('initial publication interruption')")
        self.assertIn("initial publication interruption", self.migrate(tool).stderr)
        binding = json.loads(Path(str(self.work()) + ".intent.json").read_text())
        self.reaches_export(resume=True)
        self.assertEqual(json.loads(self.journal.read_text())["operation_id"], binding["setup_operation_id"])
        self.reaches_export(resume=True)

    def test_intent_before_directory_can_resume(self):
        self.initial_boundary("    save(intent, binding)")

    def test_directory_before_binding_can_resume(self):
        self.initial_boundary("    work.mkdir(mode=0o700); sync(work); sync(parent)")

    def test_binding_before_source_manifest_can_resume(self):
        self.initial_boundary("    save(record, binding)")

    def test_unrelated_completed_setup_is_not_adopted(self):
        self.backup()
        anchor = '  if [[ ! -f "$setup_journal" ]]; then'
        tool = self.fault_tool(anchor, '  exit 99 # before migration setup intent\n' + anchor)
        self.migrate(tool)
        self.setup()
        original = self.journal.read_bytes()
        result = self.migrate(resume=True)
        self.assertIn("destination setup identity differs", result.stderr)
        self.assertEqual(self.journal.read_bytes(), original)
        self.assertFalse((self.work() / "setup.json").exists())

    def test_existing_receipt_survives_missing_done_marker(self):
        self.backup(); self.reaches_export(resume=False)
        receipt = self.work() / "setup.json"
        original = receipt.read_bytes()
        (self.work() / "done.setup").unlink()
        value = json.loads(original); value['operation_id'] = 'different-setup'
        receipt.write_text(json.dumps(value))
        changed = receipt.read_bytes()
        result = self.migrate(resume=True)
        self.assertIn("destination setup identity differs", result.stderr)
        self.assertEqual(receipt.read_bytes(), changed)
        receipt.write_bytes(original)
        self.reaches_export(resume=True)

    def test_completed_migration_rejects_other_local_endpoints(self):
        self.backup(); self.reaches_export(resume=False)
        original_root, original_port, original_args = self.root, self.port, self.args[:]
        other = self.base / "other"
        (other / "state").mkdir(parents=True)
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0)); other_port = sock.getsockname()[1]
        self.root, self.port = other, other_port
        self.args = ['--root',str(other),'--pg-bin',str(PG),'--port',str(other_port),'--min-free-mb','1']
        self.setup()
        other_id = self.sql('select system_identifier from pg_control_system()')
        self.root,self.port,self.args = original_root,original_port,original_args
        local_id = self.sql('select system_identifier from pg_control_system()')
        for name in ('state/postgres.env','postgres/migrator.env'):
            shutil.copyfile(other / name, self.root / name)
        (self.fake_dir / 'calls.log').write_text('')
        result=self.migrate(resume=True)
        self.assertIn('recorded local destination',result.stderr)
        self.assertNotIn('export', (self.fake_dir/'calls.log').read_text())
        self.assertEqual(self.sql('select system_identifier from pg_control_system()'),local_id)
        self.root,self.port=other,other_port
        self.assertEqual(self.sql('select system_identifier from pg_control_system()'),other_id)

    def test_changed_inputs_before_export_refuse(self):
        self.backup(); self.reaches_export(resume=False)
        for path in (self.key,self.state/'server.env'):
            with self.subTest(path=path.name):
                original=path.read_bytes();path.write_bytes(b'changed input')
                (self.fake_dir/'calls.log').write_text('')
                result=self.migrate(resume=True)
                self.assertIn('original_package_or_unit_changed',result.stderr)
                self.assertNotIn('export',(self.fake_dir/'calls.log').read_text())
                path.write_bytes(original)
        self.reaches_export(resume=True)

    def test_persistent_mask_reaches_migration_setup(self):
        self.unit.unlink();self.unit.symlink_to('/dev/null')
        self.backup();self.reaches_export(resume=False);self.reaches_export(resume=True)
        self.assertEqual(os.readlink(self.unit),'/dev/null')

    def test_changed_dropin_on_disk_refuses_cached_loaded_hold(self):
        self.backup();self.reaches_export(resume=False)
        changed=self.dropins/'zz-original.conf';changed.write_text('[Service]\nExecCondition=\n')
        (self.fake_dir/'calls.log').write_text('')
        result=self.migrate(resume=True)
        self.assertIn('original_package_or_unit_changed',result.stderr)
        self.assertNotIn('export',(self.fake_dir/'calls.log').read_text())
        self.assertEqual(changed.read_text(),'[Service]\nExecCondition=\n')


    def test_newly_present_selected_key_refuses_before_first_export(self):
        self.key.unlink()
        self.backup()
        self.key.write_text("key absent from rollback")
        result = self.migrate()
        self.assertIn("selected_material_not_in_backup", result.stderr)
        self.assertNotIn("export", (self.fake_dir / "calls.log").read_text())
        self.assertEqual(self.key.read_text(), "key absent from rollback")
        # Restoring the original absence permits the original selection again.
        self.key.unlink()
        self.reaches_export(resume=True)

    def test_pending_environment_publication_resumes(self):
        self.backup()
        anchor = '  mv -- "$env_file.tmp" "$env_file"'
        tool = self.fault_tool(anchor, '  exit 99 # after environment temporary write\n' + anchor)
        self.migrate(tool)
        temporary = self.state / "postgres.env.tmp"
        before = temporary.read_bytes()
        self.assertEqual(json.loads(self.journal.read_text())["phase"], "env-intent")
        self.reaches_export(resume=True)
        self.assertFalse(temporary.exists())
        preserved = list(self.root.glob("postgres.previous-*/previous-postgres.env.tmp"))
        self.assertEqual(len(preserved), 1)
        self.assertEqual(preserved[0].read_bytes(), before)
        self.reaches_export(resume=True)

    def pending_dependency(self, before_rename):
        self.service = True
        self.backup()
        anchor = "    os.replace(pending, dest)"
        if before_rename:
            replacement = "    if dest.name == 'postgres.conf': raise SystemExit('dependency pending')\n" + anchor
        else:
            replacement = anchor + "\n    if dest.name == 'postgres.conf': raise SystemExit('dependency published before reload')"
        tool = self.fault_tool(anchor, replacement)
        self.migrate(tool)
        stage = self.dropins / (".harklight-setup-" + json.loads(self.journal.read_text())["attempt_id"])
        path = stage / "postgres.conf.partial" if before_rename else self.dropins / "postgres.conf"
        self.assertTrue(path.exists())
        self.assertNotIn(str(self.dropins / "postgres.conf"), json.loads((self.base / "loaded.json").read_text()))
        original = path.read_bytes()
        # Unknown pending bytes cannot be used as an excuse to trust cached state.
        path.write_text("[Service]\nExecCondition=\n")
        refused = self.migrate(resume=True)
        self.assertIn("setup_service_dropin_changed", refused.stderr)
        self.assertEqual(path.read_text(), "[Service]\nExecCondition=\n")
        path.write_bytes(original)
        self.reaches_export(resume=True)
        self.assertFalse(stage.exists())
        self.assertFalse((self.dropins / "postgres.conf.partial").exists())
        self.reaches_export(resume=True)

    def test_pending_dependency_file_resumes_with_cached_manager(self):
        self.pending_dependency(True)

    def test_published_dependency_resumes_before_manager_reload(self):
        self.pending_dependency(False)

    def test_repeated_owned_recreation_preserves_both_attempts(self):
        self.backup()
        anchor = '  cat > "$data_dir/pg_hba.conf" <<EOF'
        tool = self.fault_tool(anchor, '  exit 99 # after initdb before config\n' + anchor)
        self.migrate(tool)
        first = json.loads(self.journal.read_text())
        def cluster_identity(directory):
            result = subprocess.check_output([str(PG / "pg_controldata"), str(directory / "data")], text=True)
            return next(line.split(":", 1)[1].strip() for line in result.splitlines()
                        if line.startswith("Database system identifier:"))
        first_id = cluster_identity(self.root / "postgres")
        (self.root / "postgres/attempt-evidence").write_text("first attempt")
        self.assertTrue((self.root / "postgres/data/PG_VERSION").exists())
        self.migrate(tool, resume=True)
        second = json.loads(self.journal.read_text())
        self.assertEqual(first["operation_id"], second["operation_id"])
        self.assertNotEqual(first["attempt_id"], second["attempt_id"])
        second_id = cluster_identity(self.root / "postgres")
        (self.root / "postgres/attempt-evidence").write_text("second attempt")
        previous = self.root / ("postgres.previous-" + first["attempt_id"])
        self.assertEqual(cluster_identity(previous), first_id)
        self.assertEqual((previous / "attempt-evidence").read_text(), "first attempt")
        def inventory(directory):
            return {str(p.relative_to(directory)): hashlib.sha256(p.read_bytes()).hexdigest()
                    for p in directory.rglob("*") if p.is_file()}
        first_bytes = inventory(previous)
        self.assertTrue(first_bytes)
        self.reaches_export(resume=True)
        self.assertEqual(inventory(previous), first_bytes)
        other = self.root / ("postgres.previous-" + second["attempt_id"])
        self.assertTrue((other / "data/PG_VERSION").exists())
        self.assertEqual(cluster_identity(other), second_id)
        self.assertEqual((other / "attempt-evidence").read_text(), "second attempt")
        self.assertEqual(json.loads((other / ".setup-owner.json").read_text())["attempt_id"], second["attempt_id"])
        self.assertEqual(len(list(self.root.glob("postgres.previous-*"))), 2)
        both = {str(p): inventory(p) for p in (previous, other)}
        self.reaches_export(resume=True)
        self.assertEqual({str(p): inventory(p) for p in (previous, other)}, both)



    def configure_alias(self, present):
        keys = self.base / "keys"
        (keys / "v1").mkdir(parents=True)
        key = keys / "v1/key"
        key.write_text("independently archived key")
        alias = keys / "current"
        (self.state / "server.env").write_text(
            "export ATTENTION_SERVER_KEYFILE=" + str(key) + "\n"
            "export ATTENTION_SERVER_SECOND_KEYFILE=" + str(alias / "key") + "\n")
        if present: alias.symlink_to("v1")
        return key, alias

    def test_new_parent_alias_to_archived_key_refuses(self):
        key, alias = self.configure_alias(False)
        self.backup()
        alias.symlink_to("v1")
        result = self.migrate()
        self.assertIn("selected_material_path_not_in_backup", result.stderr)
        self.assertNotIn("export", (self.fake_dir / "calls.log").read_text())
        self.assertEqual(key.read_text(), "independently archived key")
        self.assertEqual(os.readlink(alias), "v1")
        alias.unlink()
        self.reaches_export(resume=True)

    def test_original_parent_alias_and_key_are_accepted(self):
        self.configure_alias(True)
        self.backup()
        self.reaches_export(resume=False)
        self.reaches_export(resume=True)

    def partial_publication(self, filename, short):
        self.service = True
        self.backup()
        anchor = "    with pending.open('xb') as f:"
        fault = anchor + "\n        if dest.name == " + repr(filename) + ":\n"
        if short:
            fault += "            f.write(source.read_bytes()[:7]); f.flush(); os.fsync(f.fileno())\n"
        fault += "            raise SystemExit('incomplete publication')"
        tool = self.fault_tool(anchor, fault)
        self.assertIn("incomplete publication", self.migrate(tool).stderr)
        journal = json.loads(self.journal.read_text())
        stage = (self.units if filename.endswith(".service") else self.dropins) / (".harklight-setup-" + journal["attempt_id"])
        pending = stage / (filename + ".partial")
        original = pending.read_bytes()
        self.assertEqual(len(original), 7 if short else 0)
        self.assertFalse((self.units / filename if filename.endswith('.service') else self.dropins / filename).exists())
        self.assertEqual(json.loads((stage / ".owner.json").read_text())["attempt_id"], journal["attempt_id"])
        # An unknown file in this directory, or a partial which is not a prefix
        # of its recorded intent, is refused and retained.
        unknown = stage / "unrelated"
        unknown.write_text("keep me")
        self.assertIn("setup_service_dropin_changed", self.migrate(resume=True).stderr)
        self.assertEqual(unknown.read_text(), "keep me")
        unknown.unlink()
        pending.write_bytes(b"changed publication")
        self.assertIn("setup_service_dropin_changed", self.migrate(resume=True).stderr)
        self.assertEqual(pending.read_bytes(), b"changed publication")
        pending.write_bytes(original)
        self.reaches_export(resume=True)
        self.assertFalse(stage.exists())
        preserved = self.root / ("postgres.previous-" + journal["attempt_id"]) / ("publication-pending" if filename.endswith(".service") else "publication-dropin-pending")
        self.assertEqual((preserved / pending.name).read_bytes(), original)
        self.reaches_export(resume=True)
        self.assertEqual((preserved / pending.name).read_bytes(), original)

    def test_empty_unit_publication_resumes(self):
        self.partial_publication("harklight-postgres.service", False)

    def test_short_unit_publication_resumes(self):
        self.partial_publication("harklight-postgres.service", True)

    def test_empty_dependency_publication_resumes(self):
        self.partial_publication("postgres.conf", False)

    def test_short_dependency_publication_resumes(self):
        self.partial_publication("postgres.conf", True)


    def test_builtin_material_anchors_to_state_with_original_parent_alias(self):
        physical = self.base / "data/state"
        physical.parent.mkdir()
        self.state.rename(physical)
        alias = self.base / "data-alias"
        alias.symlink_to("data")
        self.state = alias / "state"
        self.args += ["--state", str(self.state)]
        (physical / "person-id").write_text("original person")
        (physical / "tls").mkdir()
        (physical / "tls/key").write_text("original built-in material")
        self.backup()
        self.reaches_export(resume=False)
        self.reaches_export(resume=True)
        self.assertEqual(os.readlink(alias), "data")
        self.assertEqual((physical / "tls/key").read_text(), "original built-in material")

    def separate_dropin_filesystem(self):
        self.service = True
        mount = Path(tempfile.mkdtemp(prefix="hl-dropin-", dir="/dev/shm"))
        self.addCleanup(shutil.rmtree, mount)
        self.assertNotEqual(mount.stat().st_dev, self.units.stat().st_dev,
                            "fixture must exercise different mounted filesystems")
        for item in self.dropins.iterdir(): shutil.move(str(item), mount / item.name)
        self.dropins.rmdir()
        self.dropins.symlink_to(mount, target_is_directory=True)
        return mount

    def test_dependency_publication_uses_its_own_filesystem(self):
        mount = self.separate_dropin_filesystem()
        self.backup()
        observed = self.base / "publication-devices"
        anchor = "    os.replace(pending, dest)"
        tool = self.fault_tool(anchor,
            "    assert pending.stat().st_dev == dest.parent.stat().st_dev\n"
            "    with open(" + repr(str(observed)) + ", 'a') as trace: trace.write(dest.name + '\\n')\n" + anchor)
        self.assertIn('migration step "export" failed', self.migrate(tool).stderr)
        self.assertEqual(observed.read_text().splitlines(), ["harklight-postgres.service", "postgres.conf"])
        self.assertEqual((self.dropins / "postgres.conf").read_bytes(), (self.root / "postgres/intended-dropin").read_bytes())
        self.assertEqual(list(mount.glob(".harklight-setup-*")), [])
        self.reaches_export(resume=True)

    def preowner_recovery(self, filename, owner_partial):
        self.service = True
        self.backup()
        anchor = ("    os.replace(stage / '.owner.json.partial', owner)" if owner_partial
                  else "    stage.mkdir(mode=0o700)")
        fault = "    if dest.name == " + repr(filename) + ": raise SystemExit('before owner publication')"
        replacement = fault + "\n" + anchor if owner_partial else anchor + "\n" + fault
        tool = self.fault_tool(anchor, replacement)
        self.assertIn("before owner publication", self.migrate(tool).stderr)
        journal = json.loads(self.journal.read_text())
        parent = self.units if filename.endswith(".service") else self.dropins
        stage = parent / (".harklight-setup-" + journal["attempt_id"])
        self.assertFalse((stage / ".owner.json").exists())
        original = {p.name: p.read_bytes() for p in stage.iterdir()}
        self.assertEqual(set(original), {".owner.json.partial"} if owner_partial else set())
        anchor = '  setup_record recreating'
        tool = self.fault_tool(anchor, anchor + "\n  exit 99 # interrupt before stage preservation")
        for _ in range(2):
            self.migrate(tool, resume=True)
            self.assertEqual(json.loads(self.journal.read_text())["phase"], "recreating")
            self.assertEqual({p.name: p.read_bytes() for p in stage.iterdir()}, original)
        unknown = stage / "unrelated"
        unknown.write_text("keep me")
        self.assertIn("setup_service_dropin_changed", self.migrate(resume=True).stderr)
        self.assertEqual(unknown.read_text(), "keep me")
        unknown.unlink()
        if owner_partial:
            partial = stage / ".owner.json.partial"
            partial.write_text("unrelated owner")
            self.assertIn("setup_service_dropin_changed", self.migrate(resume=True).stderr)
            self.assertEqual(partial.read_text(), "unrelated owner")
            partial.write_bytes(original[partial.name])
        self.reaches_export(resume=True)
        self.assertFalse(stage.exists())
        preserved = self.root / ("postgres.previous-" + journal["attempt_id"]) / ("publication-pending" if filename.endswith(".service") else "publication-dropin-pending")
        self.assertEqual({p.name: p.read_bytes() for p in preserved.iterdir()}, original)
        self.reaches_export(resume=True)
        self.assertEqual({p.name: p.read_bytes() for p in preserved.iterdir()}, original)

    def test_empty_unit_stage_survives_repeated_recovery_interruption(self):
        self.preowner_recovery("harklight-postgres.service", False)

    def test_partial_unit_owner_survives_repeated_recovery_interruption(self):
        self.preowner_recovery("harklight-postgres.service", True)

    def test_empty_dependency_stage_survives_repeated_recovery_interruption(self):
        self.preowner_recovery("postgres.conf", False)

    def test_partial_dependency_owner_survives_repeated_recovery_interruption(self):
        self.preowner_recovery("postgres.conf", True)

    def interrupted_cross_filesystem_preservation(self, partial):
        mount = self.separate_dropin_filesystem()
        self.backup()
        anchor = "    os.replace(stage / '.owner.json.partial', owner)"
        tool = self.fault_tool(anchor,
            "    if dest.name == 'postgres.conf': raise SystemExit('stop before owner publication')\n" + anchor)
        self.assertIn("stop before owner publication", self.migrate(tool).stderr)
        journal = json.loads(self.journal.read_text())
        stage = self.dropins / (".harklight-setup-" + journal["attempt_id"])
        destination = self.root / "postgres/publication-dropin-pending"
        temporary = destination.with_name(destination.name + ".copy")
        self.assertNotEqual(stage.stat().st_dev, destination.parent.stat().st_dev)
        def inventory(directory):
            return {str(p.relative_to(directory)): ("directory",) if p.is_dir() else
                    ("file", p.stat().st_mode & 0o777, p.read_bytes())
                    for p in directory.rglob("*")}
        original = inventory(stage)
        self.assertEqual(set(original), {".owner.json.partial"})
        if partial:
            anchor = "        with copy_path.open('wb') as out:"
            replacement = anchor + "\n            out.write((source / name).read_bytes()[:7]); out.flush(); os.fsync(out.fileno())\n            raise SystemExit('interrupt preservation copy')"
        else:
            anchor = "        temporary.mkdir(mode=0o700)"
            replacement = anchor + "\n        raise SystemExit('interrupt preservation copy')"
        tool = self.fault_tool(anchor, replacement)
        self.assertIn("interrupt preservation copy", self.migrate(tool, resume=True).stderr)
        self.assertEqual(inventory(stage), original)
        self.assertFalse(destination.exists())
        self.assertTrue(temporary.is_dir())
        if partial:
            self.assertEqual((temporary / ".owner.json.partial").read_bytes(), original[".owner.json.partial"][2][:7])
        else:
            self.assertEqual(inventory(temporary), {})
        # An unrecognized copy entry is refused without removing the source.
        unknown = temporary / "unrelated"
        unknown.write_text("keep me")
        self.assertIn("publication preservation differs", self.migrate(resume=True).stderr)
        self.assertEqual(inventory(stage), original)
        self.assertEqual(unknown.read_text(), "keep me")
        unknown.unlink()
        self.reaches_export(resume=True)
        previous = self.root / ("postgres.previous-" + journal["attempt_id"])
        preserved = previous / "publication-dropin-pending"
        self.assertEqual(inventory(preserved), original)
        self.assertFalse((previous / "publication-dropin-pending.copy").exists())
        self.assertFalse(stage.exists())
        receipt = json.loads((previous / "publication-dropin-pending.inventory.json").read_text())
        self.assertEqual(receipt["phase"], "published")
        self.assertEqual(set(receipt["inventory"]), set(original))
        for name, entry in receipt["inventory"].items():
            self.assertEqual(entry["sha256"], hashlib.sha256(original[name][2]).hexdigest())
        self.reaches_export(resume=True)
        self.assertEqual(inventory(preserved), original)
        self.assertEqual(list(mount.glob(".harklight-setup-*")), [])

    def test_cross_filesystem_preservation_directory_interruption_resumes(self):
        self.interrupted_cross_filesystem_preservation(False)

    def test_cross_filesystem_preservation_partial_copy_interruption_resumes(self):
        self.interrupted_cross_filesystem_preservation(True)

if __name__ == '__main__':
    unittest.main(verbosity=2)
