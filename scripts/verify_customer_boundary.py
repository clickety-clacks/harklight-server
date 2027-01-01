#!/usr/bin/env python3
"""Bind Check A to the exact history-tested package and verify it at publish."""
import argparse
import json
from pathlib import Path

from customer_boundary import digest


def verify(root, version, commit):
    proof = json.loads((root / 'history-proof.json').read_text())
    receipt_path = root / 'customer-boundary-a.json'
    inventory_path = root / 'customer-boundary-inventory.json'
    receipt = json.loads(receipt_path.read_text())
    inventory = json.loads(inventory_path.read_text())
    archive = root / f'harklight-server-{version}-linux-x86_64.tar.gz'
    checksum = digest(archive)
    if proof['customer_boundary_a_sha256'] != digest(receipt_path):
        raise ValueError('Check A receipt differs from history proof')
    if not (receipt['check'] == 'A' and receipt['clean'] is True and
            receipt['version'] == version and receipt['source_commit'] == commit and
            receipt['package_sha256'] == checksum == proof['package_sha256'] and
            receipt['inventory_sha256'] == digest(inventory_path) and
            inventory['source_commit'] == commit and inventory['package_sha256'] == checksum):
        raise ValueError('Check A does not identify the clean exact candidate')
    if receipt.get('errors') or any(not row.get('allowlisted') for row in receipt['findings']):
        raise ValueError('Check A receipt has unresolved findings')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['check', 'bind', 'verify', 'notes'])
    parser.add_argument('--directory', type=Path, required=True)
    parser.add_argument('--version', required=True)
    parser.add_argument('--source-commit', required=True)
    parser.add_argument('--notes', type=Path, default=Path('RELEASE_NOTES.md'))
    parser.add_argument('--publication-notes', action='store_true',
                        help='Check the entire final publication notes, including generated compatibility text')
    args = parser.parse_args()
    root = args.directory
    if args.command == 'notes':
        sections = args.notes.read_text().split('# Harklight Server v')
        notes = next(section for section in sections if section.startswith(args.version + '\n'))
        (root / 'release-notes.md').write_text('# Harklight Server v' + notes)
        return
    if args.command == 'check':
        from customer_boundary import inventory, finish
        from check_customer_references import check
        archive = root / f'harklight-server-{args.version}-linux-x86_64.tar.gz'
        value = inventory(archive.resolve(), args.source_commit)
        notes = args.notes.read_text()
        if not args.publication_notes:
            sections = notes.split('# Harklight Server v')
            notes = '# Harklight Server v' + next(section for section in sections if section.startswith(args.version + '\n'))
        value['texts']['release/notes.md'] = notes
        path = root / 'customer-boundary-inventory.json'
        path.write_text(json.dumps(value, indent=2) + '\n')
        report = check(value)
        report.update(version=args.version, inventory_sha256=digest(path))
        raise SystemExit(finish(report, Path(__file__).resolve().parents[1] /
            'packaging/customer-boundary-allowlist.json', root / 'customer-boundary-a.json'))
    if args.command == 'bind':
        path = root / 'history-proof.json'
        proof = json.loads(path.read_text())
        proof['customer_boundary_a_sha256'] = digest(root / 'customer-boundary-a.json')
        path.write_text(json.dumps(proof, indent=2) + '\n')
    verify(root, args.version, args.source_commit)
    print('Exact-package Check A receipt verified')


if __name__ == '__main__':
    main()
