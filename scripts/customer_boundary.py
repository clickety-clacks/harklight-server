#!/usr/bin/env python3
"""Digest-bound customer text inventory from a native release archive."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import urllib.request
import io


def digest(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def inventory(archive, commit):
    report = dict(schema=1, package_file=archive.name, package_sha256=digest(archive),
                  source_commit=commit, files=[], texts={}, skipped_files=[])
    with tempfile.TemporaryDirectory(prefix='customer-package-') as temporary:
        room = Path(temporary)
        root = room / 'package'
        root.mkdir()
        with tarfile.open(archive) as source:
            members = source.getmembers()
            for member in members:
                path = Path(member.name)
                if path.is_absolute() or '..' in path.parts or not (member.isfile() or member.isdir()):
                    raise ValueError('Archive must contain only regular files and directories')
            source.extractall(root)
        roots = list(root.iterdir())
        if len(roots) != 1 or not roots[0].is_dir():
            raise ValueError('Archive must contain one package directory')
        root = roots[0]
        for path in sorted(root.rglob('*')):
            if not path.is_file():
                continue
            name = path.relative_to(root).as_posix()
            report['files'].append(dict(file=name, sha256=digest(path)))
            reason = None
            try:
                content = path.read_text(encoding='utf-8')
                if '\0' in content:
                    reason = 'Binary file (NUL bytes)'
                else:
                    report['texts'][name] = content
            except UnicodeError:
                reason = 'Not UTF-8 text'
            if reason:
                report['skipped_files'].append(dict(file=name, reason=reason))
        home = room / 'home'
        home.mkdir()
        env = dict(os.environ, HOME=str(home), ATTENTION_SERVER_ENABLE='0',
                   MIX_ENV='prod', LANG='C.UTF-8')
        # Only read-only help entry points. Other packaged wrappers expose their
        # usage in the inventoried script, but do not implement --help safely.
        for command in ('harklight', 'harklight-migration', 'harklight-check-store', 'harklight-postgres'):
            result = subprocess.run([str(root / 'bin' / command), '--help'],
                cwd=home, env=env, capture_output=True, text=True, timeout=60)
            report['texts'][command + ' --help'] = result.stdout + result.stderr
            if not report['texts'][command + ' --help'].strip():
                raise ValueError('Packaged command emitted no help: ' + command)
        # Literal tables survive release BEAM stripping and contain the parser's
        # actual command strings and strict option declarations.
        expression = r'''modules = [AttentionServer.CLI.Operator, AttentionServer.CLI.Enroll,
          AttentionServer.CLI.Owner, AttentionServer.CLI.Device,
          AttentionServer.CLI.StoreConversion, AttentionServer.Migration.CLI]
        Enum.each(modules, fn module ->
          {:ok, {_, [{'LitT', <<_size::32, compressed::binary>>}]}} =
            :beam_lib.chunks(:code.which(module), ['LitT'])
          <<_count::32, rows::binary>> = :zlib.uncompress(compressed)
          read = fn read, data, acc ->
            case data do
              <<>> -> acc
              <<size::32, value::binary-size(size), rest::binary>> ->
                read.(read, rest, [:erlang.binary_to_term(value) | acc])
            end
          end
          IO.puts(Atom.to_string(module) <> " " <> inspect({read.(read, rows, []), :beam_disasm.file(:code.which(module))}, limit: :infinity, printable_limit: :infinity))
        end)'''
        result = subprocess.run([str(root / 'bin/attention_server'), 'eval', expression],
            cwd=home, env=env, capture_output=True, text=True, check=True, timeout=60)
        definitions = {}
        for line in result.stdout.splitlines():
            module, _, body = line.partition(' ')
            literals = re.findall(r'''["']([a-z][a-z0-9-]*)["']''', body) + re.findall(r'''["'](--[a-z][a-z0-9-]*)["']''', body)
            options = re.findall(r'([a-z][a-z0-9_]*): (?::(?:string|integer|boolean|float|keep)|\[)', body)
            definitions[module] = sorted(set(literals + ['--' + option.replace('_', '-') for option in options if option != 'strict']))
        report['command_definitions'] = definitions
        # Agent commands are a public prerequisite, resolved from the public
        # native package rather than assumed valid from their spelling.
        release_url = 'https://github.com/clickety-clacks/harklight-agent/releases/latest'
        with urllib.request.urlopen(release_url, timeout=30) as response:
            tag = response.geturl().rstrip('/').rsplit('/', 1)[-1]
        asset_name = f'harklight-agent-{tag.removeprefix("v")}-x86_64-unknown-linux-gnu.tar.gz'
        asset = dict(browser_download_url=
            f'https://github.com/clickety-clacks/harklight-agent/releases/download/{tag}/{asset_name}')
        with urllib.request.urlopen(asset['browser_download_url'], timeout=60) as response:
            payload = response.read()
        binary = room / 'harklight-agent'
        with tarfile.open(fileobj=io.BytesIO(payload)) as external:
            member = next(m for m in external.getmembers() if Path(m.name).name == 'harklight-agent' and m.isfile())
            binary.write_bytes(external.extractfile(member).read())
        binary.chmod(0o700)
        external_help = {}
        def agent_help(commands):
            result = subprocess.run([str(binary), *commands, '--help'], cwd=home,
                env=env, capture_output=True, text=True, check=True, timeout=30)
            content = result.stdout + result.stderr
            external_help[' '.join(commands)] = content
            section = content.split('Commands:\n', 1)
            if len(section) > 1:
                for command in re.findall(r'^  ([a-z][a-z0-9-]*)\s', section[1].split('\nOptions:', 1)[0], re.M):
                    if command != 'help':
                        agent_help([*commands, command])
        agent_help([])
        report['public_agent'] = dict(url=asset['browser_download_url'],
            sha256=hashlib.sha256(payload).hexdigest(), helps=external_help)

    return report



def finish(report, allowlist, output):
    groups = json.loads(Path(allowlist).read_text())['entries']
    entries = [dict(file=name, quote=quote, reason=group['reason'], approved_by=group['approved_by'])
        for group in groups for name in group.get('files', []) for quote in group['quotes']]
    patterns = [group for group in groups if 'file_pattern' in group]
    for group in patterns:
        if not group.get('reason') or not group.get('approved_by') or not group.get('quotes'):
            raise ValueError('Pattern allowlist entries need exact quotes, reason and approved_by')
        re.compile(group['file_pattern'])
    for entry in entries:
        if not all(entry.get(key) for key in ('file', 'quote', 'reason', 'approved_by')):
            raise ValueError('Allowlist entries need file, quote, reason and approved_by')
    for finding in report['findings']:
        entry = next((entry for entry in entries if entry['file'] == finding['file']
                      and entry['quote'] == finding['quote']), None)
        if entry is None:
            group = next((group for group in patterns if re.fullmatch(group['file_pattern'], finding['file'])
                          and finding['quote'] in group['quotes']), None)
            if group:
                entry = dict(group, file=finding['file'], quote=finding['quote'])
        finding['allowlisted'] = entry is not None
        if entry:
            finding['approval'] = entry
    report['clean'] = not report.get('errors') and not any(
        not finding['allowlisted'] for finding in report['findings'])
    Path(output).parent.mkdir(parents=True, exist_ok=True)
    Path(output).write_text(json.dumps(report, indent=2) + '\n')
    print(f"Check {report['check']}: {'clean' if report['clean'] else 'blocked'}; report: {output}")
    return 0 if report['clean'] else 1

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('--source-commit', required=True)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    value = inventory(args.archive.resolve(), args.source_commit)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(value, indent=2) + '\n')
    print(f"Inventoried {len(value['texts'])} customer text surfaces: {args.archive.name}")


if __name__ == '__main__':
    main()
