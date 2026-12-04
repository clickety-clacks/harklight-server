#!/usr/bin/env python3
"""Filesystem tests for restoration and its receipt; no serve readiness claim."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('material', Path(__file__).with_name('installed-material.py'))
material = importlib.util.module_from_spec(spec)
spec.loader.exec_module(material)


class InstalledMaterialTest(unittest.TestCase):
    def setUp(self):
        old = os.umask(0o077)
        self.addCleanup(os.umask, old)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.work = self.base / 'work'
        self.stage = self.work / 'staging' / 'root'
        self.stage.mkdir(parents=True)
        self.destination = self.base / 'original'
        self.destination.mkdir()
        self.mapping = {}
        files = []
        for name in ('server.env', 'person-id'):
            content = b'synthetic private fixture\n'
            (self.stage / name).write_bytes(content)
            files.append(dict(path=name, size=len(content), sha256=hashlib.sha256(content).hexdigest()))
            self.mapping[name] = str(self.destination / name)
        self.identity = dict(contract_version=1, import_id='fixture', source_sha256='a' * 64,
                             schema_sha256='b' * 64, validation_sha256='c' * 64)
        marker = dict(self.identity, files=files)
        data = json.dumps(marker).encode()
        (self.stage.parent / 'COMPLETE.json').write_bytes(data)
        self.validation = dict(self.identity, material=dict(root=str(self.stage), files=files,
            manifest_sha256=hashlib.sha256(data).hexdigest()))
        self.write('validate.json', self.validation)
        self.write('material-map.json', self.mapping)

    def write(self, name, value):
        (self.work / name).write_text(json.dumps(value))

    def run_material(self, mode='install'):
        with patch.object(material.sys, 'argv', ['installed-material.py', str(self.work / 'validate.json'),
                str(self.work / 'material-map.json'), str(self.work), mode]), contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            material.main()

    def test_exact_receipt_and_repeat_leave_original_configuration_unchanged(self):
        self.run_material('verify-only')
        self.assertFalse((self.work / 'installed-material.json').exists())
        self.run_material()
        receipt_path = self.work / 'installed-material.json'
        receipt = json.loads(receipt_path.read_bytes())
        self.assertEqual(receipt, dict(self.identity,
            material_manifest_sha256=self.validation['material']['manifest_sha256'],
            files=[dict(path=name, destination=self.mapping[name]) for name in sorted(self.mapping)]))
        before = receipt_path.read_bytes(), receipt_path.stat().st_mtime_ns
        self.run_material()
        self.assertEqual(before, (receipt_path.read_bytes(), receipt_path.stat().st_mtime_ns))
        for path in [receipt_path, *(Path(p) for p in self.mapping.values())]:
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual((path.stat().st_uid, path.stat().st_gid), (os.geteuid(), os.getegid()))
        self.assertEqual((self.destination / 'server.env').read_bytes(), (self.stage / 'server.env').read_bytes())

    def test_missing_installed_file_is_not_silently_reinstalled(self):
        self.run_material()
        path = self.destination / 'server.env'
        path.unlink()
        with self.assertRaises(SystemExit):
            self.run_material()
        self.assertFalse(path.exists())

    def test_verify_installed_is_read_only_and_requires_existing_receipt(self):
        with self.assertRaises(SystemExit):
            self.run_material('verify-installed')
        self.run_material()
        with patch.object(material.os, 'fsync', side_effect=AssertionError('read-only verification wrote')):
            self.run_material('verify-installed')
        (self.work / 'installed-material.json').unlink()
        with self.assertRaises(SystemExit):
            self.run_material('verify-installed')

    def test_receipt_change_and_mapping_change_refuse_without_writes(self):
        self.run_material()
        path = self.work / 'installed-material.json'
        original = path.read_bytes()
        receipt = json.loads(original)
        receipt['validation_sha256'] = 'd' * 64
        self.write(path.name, receipt)
        with self.assertRaises(SystemExit):
            self.run_material()
        path.write_bytes(original)
        mapping = dict(self.mapping, **{'server.env': str(self.destination / 'other')})
        self.write('material-map.json', mapping)
        with self.assertRaises(SystemExit):
            self.run_material()
        self.assertFalse((self.destination / 'other').exists())

    def test_aliases_and_existing_file_metadata_refuse_before_any_copy(self):
        self.mapping['person-id'] = self.mapping['server.env']
        self.write('material-map.json', self.mapping)
        with self.assertRaises(SystemExit):
            self.run_material()
        self.assertEqual(list(self.destination.iterdir()), [])
        self.mapping['person-id'] = str(self.destination / 'person-id')
        self.write('material-map.json', self.mapping)
        target = self.destination / 'server.env'
        target.write_bytes((self.stage / 'server.env').read_bytes())
        target.chmod(0o644)
        with self.assertRaises(SystemExit):
            self.run_material()
        self.assertFalse((self.destination / 'person-id').exists())
        target.chmod(0o600)
        os.link(target, self.destination / 'person-id')
        with self.assertRaises(SystemExit):
            self.run_material()
        self.assertFalse((self.work / 'installed-material.json').exists())

    def test_foreign_uid_or_gid_refuses_without_repair_then_restores(self):
        prefix = [] if os.geteuid() == 0 else ['sudo', '-n']
        if prefix and (not shutil.which('sudo') or
                       subprocess.run(prefix + ['true'], timeout=10, capture_output=True).returncode):
            self.skipTest('ownership regression requires chown privilege')
        target = self.destination / 'server.env'
        target.write_bytes((self.stage / 'server.env').read_bytes())
        uid, gid = target.stat().st_uid, target.stat().st_gid
        for owner in (f'{65534 if uid != 65534 else 65533}:{gid}',
                      f'{uid}:{65534 if gid != 65534 else 65533}'):
            subprocess.run(prefix + ['chown', owner, str(target)], check=True, timeout=10)
            try:
                with self.assertRaises(SystemExit):
                    self.run_material()
                self.assertFalse((self.destination / 'person-id').exists())
                self.assertFalse((self.work / 'installed-material.json').exists())
            finally:
                subprocess.run(prefix + ['chown', f'{uid}:{gid}', str(target)], check=True, timeout=10)
        self.run_material()
        self.assertTrue((self.work / 'installed-material.json').exists())

    def test_parent_alias_and_symlink_destination_refuse(self):
        alias = self.base / 'alias'
        alias.symlink_to(self.destination, target_is_directory=True)
        self.mapping['person-id'] = str(alias / 'server.env')
        self.write('material-map.json', self.mapping)
        with self.assertRaises(SystemExit):
            self.run_material()
        self.assertEqual(list(self.destination.iterdir()), [])
        self.mapping['person-id'] = str(self.destination / 'person-id')
        self.write('material-map.json', self.mapping)
        (self.destination / 'server.env').symlink_to(self.stage / 'server.env')
        with self.assertRaises(SystemExit):
            self.run_material()
        self.assertFalse((self.destination / 'person-id').exists())

    def test_lost_receipt_publication_reuses_identical_files_after_sync(self):
        real_replace = material.os.replace
        syncs = []
        copies = {}
        real_fsync = material.os.fsync

        def fsync(fd):
            syncs.append(os.readlink('/proc/self/fd/' + str(fd)))
            return real_fsync(fd)

        def interrupt(source, target):
            if str(target).endswith('/installed-material.json'):
                self.assertEqual(set(copies), set(self.mapping.values()))
                self.assertTrue(all(source in syncs for source in copies.values()))
                self.assertIn(str(source), syncs) # receipt bytes synced before publication
                self.assertIn(str(self.destination), syncs)
                raise OSError('synthetic lost receipt publication')
            copies[str(target)] = str(source)
            return real_replace(source, target)

        with patch.object(material.os, 'replace', interrupt), patch.object(material.os, 'fsync', fsync):
            with self.assertRaises(OSError):
                self.run_material()
        self.assertFalse((self.work / 'installed-material.json').exists())
        before = {name: Path(path).stat().st_ino for name, path in self.mapping.items()}
        self.run_material()
        self.assertEqual(before, {name: Path(path).stat().st_ino for name, path in self.mapping.items()})

    def test_cutoff_without_receipt_preserves_missing_files(self):
        self.write('serve-identity.json', {'possibly_served': True})
        with self.assertRaises(SystemExit):
            self.run_material()
        self.assertEqual(list(self.destination.iterdir()), [])


if __name__ == '__main__':
    unittest.main(verbosity=2)
