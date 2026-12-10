#!/usr/bin/env python3
"""Migration journal boundary cases with real private PostgreSQL and service observations."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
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
import os,sys
from pathlib import Path
args=sys.argv[1:]
if 'daemon-reload' in args: sys.exit(0)
u=Path(os.environ['XDG_CONFIG_HOME'])/'systemd/user/harklight-server.service'
d=Path(str(u)+'.d')
masked=u.is_symlink() and os.readlink(u)=='/dev/null'
v=dict(LoadState='masked' if masked else 'loaded',ActiveState='inactive',MainPID='0',
       FragmentPath='/dev/null' if masked else str(u),UnitFileState='masked' if masked else 'enabled',
       Transient='no',SuccessExitStatus='',DropInPaths=' '.join(str(p) for p in sorted(d.glob('*.conf'))),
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
                        FAKE_DIR=str(self.fake_dir), FAKE_PSQL=str(PG / "psql"), FAKE_FAIL_AT="export")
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
        args = [str(tool), "migrate", *self.args, "--no-service", "--backup", str(self.archive),
                "--migration-bin", str(self.fake)]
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


if __name__ == '__main__':
    unittest.main(verbosity=2)
