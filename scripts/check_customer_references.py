#!/usr/bin/env python3
"""Check A: resolve references in digest-bound native customer inventories."""
import argparse
import hashlib
import ipaddress
import json
from pathlib import Path
import re
import shlex
import urllib.request
from urllib.parse import quote as urlquote, urlsplit

from customer_boundary import digest, finish

RECORD = re.compile(r'\b(?:wi|asg|att|art|dr|s|w|proc|turn)_[0-9a-f]{8}(?:-[0-9a-f-]{27,})?\b')
FLAGS = re.compile(r'(?<![\w-])--[a-z][a-z0-9-]*')
URL = re.compile(r'''https?://(?:<[^>\s]+>|[^\s<>`"'\)\]\\,])+''')
PATH = re.compile(r'`((?:~/|/|\./|\.\./|skills/|docs/)[^`\n]+)`')
LINK = re.compile(r'\[[^\]]*\]\(([^\s)]+)\)')
NAME = re.compile(r'\b(skill|role|rule|bundle)\s+[`"]([a-z][\w.:-]*)[`"]')


def placeholder(value):
    return bool(re.search(r'<[^>]*>|\$[\w{]|\{[^}]+\}', value))


def map_strings(value):
    """Keep source text and every shipped sourcemap metadata string."""
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for key, child in value.items():
            yield key
            yield from map_strings(child)
    elif isinstance(value, list):
        for child in value:
            yield from map_strings(child)


def private_address(value):
    try:
        address = ipaddress.ip_address(value)
        return address.is_private or address.is_loopback or (address.version == 4 and
            address in ipaddress.ip_network('100.64.0.0/10'))
    except ValueError:
        return False


def check(inventory):
    report = {key: inventory[key] for key in ('package_file', 'package_sha256', 'source_commit')}
    report.update(check='A', digest_kind='archive', findings=[], errors=[],
                  files_read=list(inventory['texts']), skipped_files=inventory['skipped_files'],
                  runtime_references=[])
    texts = inventory['texts']
    helps = {}
    for name, content in texts.items():
        if name.endswith(' --help'):
            helps[name.removesuffix(' --help')] = content
        if name.startswith('bin/'):
            helps.setdefault(Path(name).name, content)
    definitions = inventory.get('command_definitions', {})
    helps['harklight'] = helps.get('harklight', '') + ' '.join(
        token for module, tokens in definitions.items() if '.Migration.' not in module for token in tokens)
    helps['harklight-migration'] = helps.get('harklight-migration', '') + ' '.join(
        token for module, tokens in definitions.items() if '.Migration.' in module for token in tokens)
    global_flags = set()
    files = {row['file'] for row in inventory['files']}
    # Erlang application versions use dotted numeric strings, which can also
    # parse as IP addresses. Resolve them from the package's own declarations.
    application_versions = {}
    for name, content in texts.items():
        if name.endswith('.app'):
            match = re.search(r'\{vsn,\s*"([^"]+)"\}', content)
            if match:
                application_versions[match[1]] = dict(file=name, application=Path(name).stem)
    urls = {}
    release_files = inventory.get('release_files', {})
    release_context = inventory.get('release_context', {})
    # Runtime paths resolve through package-owned instructions, rather than the
    # build runner's filesystem. Preserve the actual passage as evidence.
    runtime_paths = {}
    for paragraph in texts['SELF_HOST.md'].split('\n\n'):
        if re.search(r'installs|default|directory|reads|exists|hook|state', paragraph, re.I):
            for value in PATH.findall(paragraph):
                if value.startswith(('~/', 'skills/')):
                    runtime_paths[value] = paragraph


    def finding(name, quote, reason):
        row = dict(file=name, quote=quote, reason=reason)
        if row not in report['findings']:
            report['findings'].append(row)

    # SHA-256 of lowercase private host tokens; keep names out of public source.
    private_names = {
        '2c8c4f00dee0bb25cb5cda2ef243456e7fa9a11dbb37a24b159d3c35177a0393',
        '34831eccb70007e3ed06bb8ba0e2c80e661c440d09fb6513c96cd1fdeb5c57cc',
        '425f582e5c8a6b5a980f2cfe36b5f057b8052c7ba70ff2c9802c8f5ccf2178af',
        '833dc869548f1c4cf789a9fed733def2aae92697070cb31066b883ea6f91d4aa',
        '8b3d8d8d557b66d3a2524117171e1ad4cb6affb18b29f5ef2196755736d649ef',
        'b6ff9914366deb5d4d4a43d7d44c85ec462977d28600694816168ff707ade897',
        'c0d93ea09e20eb4c5ca5b8f26dead01bd67c5599fadc8ceb44ba7e24d48722fc',
        'c6c2307ac025abfed680cb646bc38ca3c3d6e02662a0f2faa143dcff22268a49',
        'c9bc5884fe86a6255d97633cb65e61d4a73f7eca69206fdfdc692d5bc6c6ec67',
        'd2f447346a412ee95872a46a3e2fa1348d08af52ff6ab3edd4dc48ed30c8660a',
        'e5f3fb38acf855bcada5710aad0bb6ef29e18a4a71e646df138d4e0fa88c66c2',
        'fe05771a3d1c86c1f2849cb099d8f5377f65e461ba999dbacf8337cdd501743e',
    }
    for name, content in texts.items():
        if name.endswith('.map'):
            sourcemap = json.loads(content)
            metadata = {key: value for key, value in sourcemap.items() if key != 'sourcesContent'}
            content = json.dumps(metadata, ensure_ascii=False) + '\n' + '\n'.join(
                map_strings(sourcemap.get('sourcesContent', [])))
        # URL addresses retain the complete URL quotation below. Independently
        # inspect bare addresses, including those in SSH/scp-style references.
        url_spans = [match.span() for match in URL.finditer(content)]
        address_pattern = r'(?<![\w.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![\w.])|(?<![\w:])(?:[0-9a-fA-F]{1,4}:)+[0-9a-fA-F:]*:[0-9a-fA-F:.]*(?![\w:])|(?<![\w:])::1(?![\w:])'
        for match in re.finditer(address_pattern, content):
            if any(start <= match.start() < end for start, end in url_spans):
                continue
            if private_address(match.group()):
                declaration = application_versions.get(match.group())
                if declaration and name.endswith(('.app', '.appup', '.rel', '.script')):
                    prefix = content[max(0, match.start() - 80):match.start()]
                    application = re.escape(declaration['application'])
                    version_field = re.search(r'\{vsn,\s*"$', prefix)
                    release_tuple = name.endswith('.rel') and re.search(r'\{' + application + r',\s*"$', prefix)
                    upgrade_tuple = name.endswith('.appup') and re.search(r'\{\s*"$', prefix)
                    library_path = name.endswith('.script') and prefix.endswith('/' + declaration['application'] + '-')
                    if version_field or release_tuple or upgrade_tuple or library_path:
                        report['runtime_references'].append(dict(file=name, quote=match.group(),
                            reason='Application version field or library path in Erlang release metadata',
                            evidence=declaration['file']))
                        continue
                finding(name, match.group(), 'Non-public address requires an accepted customer runtime passage')
        for token in re.findall(r'[A-Za-z]+', content):
            if hashlib.sha256(token.lower().encode()).hexdigest() in private_names:
                finding(name, token, 'Internal host name in shipped text')
        for match in re.finditer(r'(?<![\w-])tightbeam\s+[a-z][a-z-]+', content):
            finding(name, match.group(), 'Internal tool does not resolve in the Server archive')
        for match in re.finditer(r'''(?:/(?:home|Users)/[^\s"'`<>]+|/mnt/shared-workspace[^\s"'`<>]*|~/\.tightbeam[^\s"'`<>]*)''', content):
            finding(name, match.group(), 'Host-specific path does not resolve in the customer package')
        for match in RECORD.finditer(content):
            finding(name, match.group(), 'Internal record identifier in shipped text')
        for line in content.replace('\\\n', ' ').splitlines():
            for match in re.finditer(r'(?<![\w/-])(harklight(?:-[a-z-]+)?)\s+([^`\n]+)', line):
                quote = match.group()
                try:
                    tokens = shlex.split(match[2])
                except ValueError:
                    continue  # Wrapped prose; the reader also sees the complete file.
                if re.search(r'claude plugin install\s*$', line[:match.start()]):
                    continue  # Plugin argument, rather than the Server CLI.
                executable = match[1]
                if executable == 'harklight-agent':
                    public = inventory['public_agent']
                    agent_helps = public['helps']
                    command = []
                    index = 0
                    while index < len(tokens):
                        token = tokens[index]
                        if token in ('--account', '--remote', '--ca-file', '--identity-dir'):
                            index += 2
                            continue
                        if token.startswith('-') or placeholder(token):
                            break
                        candidate = ' '.join([*command, token])
                        if candidate in agent_helps:
                            command.append(token)
                            index += 1
                        else:
                            if re.fullmatch('[a-z][a-z0-9-]*', token):
                                finding(name, quote, 'Command absent from public Agent help')
                            break
                    help_text = agent_helps.get(' '.join(command), '') + agent_helps['']
                    for flag in FLAGS.findall(match[2]):
                        if flag not in FLAGS.findall(help_text):
                            finding(name, quote, f'Flag {flag} absent from public Agent command help')
                    report['runtime_references'].append(dict(file=name, quote=quote,
                        reason='Resolved against public Agent native help', url=public['url'], sha256=public['sha256']))
                    continue
                help_text = helps.get(executable)
                if help_text is None:
                    finding(name, quote, 'Command absent from archive')
                    continue
                if executable == 'harklight' and tokens:
                    family = tokens[0]
                    module = 'Elixir.AttentionServer.CLI.' + {'store': 'StoreConversion'}.get(family, family.title())
                    if module in definitions:
                        help_text = ' '.join(definitions[module])
                        if len(tokens) > 1 and re.fullmatch('[a-z][a-z0-9-]*', tokens[1]) and tokens[1] not in definitions[module]:
                            finding(name, quote, 'Subcommand absent from shipped command definitions')
                for flag in FLAGS.findall(match[2]):
                    if flag not in FLAGS.findall(help_text):
                        finding(name, quote, f'Flag {flag} absent from archive command help')
                if executable != 'harklight' and tokens and re.fullmatch('[a-z][a-z0-9-]*', tokens[0]):
                    if not re.search(r'(?<![a-z-])' + re.escape(tokens[0]) + r'(?![a-z-])', help_text):
                        finding(name, quote, 'Subcommand absent from archive command help')
            for named in NAME.finditer(line):
                kind, value = named.groups()
                if not placeholder(value) and not (kind == 'skill' and any(value in f for f in files if f.startswith('skills/'))):
                    finding(name, named.group(), f'{kind} does not resolve in this package')
            code = name.endswith(('.js', '.js.map'))
            strings = re.findall(r'''"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`''', line) if code else []
            paths = [value[1:-1] for value in strings if value[1:-1].startswith('/') and not re.search(r'\s', value[1:-1])] if code else PATH.findall(line)
            links = [] if code else [x for x in LINK.findall(line) if not re.match(r'[a-z]+:|#', x)]
            for value in paths + links:
                value = value.split('#')[0]
                if not value or placeholder(value):
                    continue
                relative = str(Path(name).parent / value).removeprefix('./')
                web_path = next((f for f in files if '/priv/static' + value in f), None)
                if value in files or relative in files or web_path:
                    continue
                if value in runtime_paths or value.startswith('/v2/'):
                    report['runtime_references'].append(dict(file=name, quote=value,
                        reason='Customer runtime surface documented by packaged README' if value in runtime_paths else 'Customer Server API route, not a local file',
                        evidence=runtime_paths.get(value, line)))
                    continue
                finding(name, value, 'Path is absent from archive; needs a public documented runtime resolution or rewrite')
            for value in URL.findall(line):
                value = value.rstrip('.,;:')
                if placeholder(value):
                    continue
                try:
                    host = urlsplit(value).hostname or ''
                except ValueError:
                    finding(name, value, 'URL literal requires an accepted template or a public resolution')
                    continue
                if host.endswith(('.example', '.test', '.invalid', '.example.com', '.example.org', '.example.net')) or host in ('example.com', 'example.org', 'example.net'):
                    report['runtime_references'].append(dict(file=name, quote=value, reason='Reserved documentation example domain'))
                    continue
                try:
                    address = ipaddress.ip_address(host)
                    example = address.is_private or address.is_loopback
                    if address.version == 4:
                        example = example or address in ipaddress.ip_network('100.64.0.0/10')
                except ValueError:
                    example = host == 'localhost'
                if example:
                    finding(name, value, 'Non-public address requires an accepted customer runtime passage')
                    continue
                archive_name = value.rsplit('/', 1)[-1]
                if value.startswith('https://github.com/clickety-clacks/harklight-agent/releases/download/') and archive_name in release_files:
                    report['runtime_references'].append(dict(file=name, quote=value,
                        reason='Resolves to exact prepared release asset', sha256=release_files[archive_name]))
                    continue
                resolved = value
                tag = release_context.get('tag')
                commit = release_context.get('source_commit')
                compare_prefix = 'https://github.com/clickety-clacks/harklight-agent/compare/'
                release_prefix = 'https://github.com/clickety-clacks/harklight-agent/releases/tag/'
                if name.startswith('release/') and tag and commit == inventory['source_commit']:
                    if value == release_prefix + urlquote(tag, safe=''):
                        report['runtime_references'].append(dict(file=name, quote=value,
                            reason='Candidate release page resolves to sealed release notes', source_commit=commit))
                        continue
                    if value.startswith(compare_prefix) and value.endswith('...' + urlquote(tag, safe='')):
                        resolved = value[:-len(urlquote(tag, safe=''))] + commit
                        report['runtime_references'].append(dict(file=name, quote=value,
                            reason='Candidate tag in compare URL resolves to prepared source commit', resolved_url=resolved))
                if value not in urls:
                    try:
                        request = urllib.request.Request(resolved, headers={'User-Agent': 'customer-package-check'})
                        with urllib.request.urlopen(request, timeout=30) as response:
                            urls[value] = ('Link redirects to sign-in' if re.search(r'/(login|signin|sign-in)(?:[/?]|$)', response.geturl()) else None)
                    except Exception as error:
                        urls[value] = f'Public link does not resolve without signing in: {error}'
                if urls[value]:
                    finding(name, value, urls[value])
    report['public_links_checked'] = len(urls)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inventory', type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--allowlist', type=Path, default=Path(__file__).resolve().parents[1] / 'packaging/customer-boundary-allowlist.json')
    args = parser.parse_args()
    report = check(json.loads(args.inventory.read_text()))
    report['inventory_sha256'] = digest(args.inventory)
    return finish(report, args.allowlist, args.output)


if __name__ == '__main__':
    raise SystemExit(main())
