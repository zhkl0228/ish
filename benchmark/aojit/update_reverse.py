#!/usr/bin/env python3
"""Pin a GitHub release only after testing the reverse group in a fresh iSH guest."""
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import zipfile

from publish_app_images import PATCH, REPO, ROOTFS

FILES = Path(PATCH) / 'files'
PINS = FILES / 'usr/local/share/ish-install'
JIT = Path(REPO) / 'build-arm64-jit'
ASSETS = {
    'zword': 'zword-v{}-aarch64-unknown-linux-gnu.tar.gz',
    'rust-asc': 'rust_ASC-linux-aarch64-musl',
}


def version_key(version):
    # rust_ASC publishes follow-up builds such as v0.1.2-post1.
    base, _, post = version.partition('-post')
    return tuple(map(int, base.split('.'))), int(post or '0')


def candidate(tool, release, current):
    version, checksum = current.split()
    tag = release['tag_name']
    latest = tag.removeprefix('v')
    if version_key(latest) < version_key(version):
        print(f'Keeping newer {tool} {version} over {tag}')
        return
    name = ASSETS[tool].format(latest)
    asset, = (item for item in release['assets'] if item['name'] == name)
    algorithm, digest = asset['digest'].split(':')
    if algorithm != 'sha256':
        raise ValueError(f'Expected SHA-256 for {name}, got {asset["digest"]}')
    if latest == version:
        if digest != checksum:
            raise ValueError(f'{name} changed SHA-256 from {checksum} to {digest}')
        print(f'{tool} {version} is current')
        return
    return f'{latest} {digest}\n'


def test_apk():
    # The 552-byte Androguard test fixture contains Test.aTestMethod(int).
    url = ('https://raw.githubusercontent.com/androguard/androguard/'
           '581f7a3251545a97f66ee92b674dd810ee380a00/tests/data/APK/Test.dex')
    dex = subprocess.check_output(['curl', '-fsSL', '--retry', '3', url], timeout=60)
    digest = hashlib.sha256(dex).hexdigest()
    if digest != '0e1aa10d9ecfb1cb3781a3f885195f61505e0a4557026a07bd07bf5bd876c951':
        raise ValueError(f'Unexpected Test.dex SHA-256: {digest}')
    apk = io.BytesIO()
    with zipfile.ZipFile(apk, 'w') as archive:
        archive.writestr('classes.dex', dex)
    return apk.getvalue()


def configured_commands(guest):
    # Check all four clients on a fresh root. Start the MCP probe with the
    # command and arguments the clients actually received.
    def read(path):
        return guest('/bin/cat', '/root/' + path, capture=True).decode()

    def commands(servers):
        return {name: [servers[name]['command'], *servers[name]['args']] for name in ('zword', 'rust_asc')}

    expected = commands(tomllib.loads(read('.codex/config.toml'))['mcp_servers'])
    for path in ('.kimi-code/mcp.json', '.gemini/config/mcp_config.json', '.claude.json'):
        actual = commands(json.loads(read(path))['mcpServers'])
        if actual != expected:
            raise ValueError(f'{path} disagrees with Codex: {actual!r} vs {expected!r}')
    return expected


def check_mcp(guest, command, name, required, version=None):
    requests = [
        dict(jsonrpc='2.0', id=1, method='initialize', params=dict(
            protocolVersion='2024-11-05', capabilities={}, clientInfo=dict(name='smoke', version='0'))),
        dict(jsonrpc='2.0', method='notifications/initialized'),
        dict(jsonrpc='2.0', id=2, method='tools/list', params={}),
    ]
    messages = ''.join(json.dumps(request) + '\n' for request in requests)
    reply = guest(*command, data=messages.encode(), capture=True)
    try:
        hello, listing = map(json.loads, reply.splitlines())
        server = hello['result']['serverInfo']
        tools = {tool['name'] for tool in listing['result']['tools']}
        if (hello['id'], listing['id'], server['name']) != (1, 2, name) or not required <= tools:
            raise ValueError('Unexpected server or tool list')
        if version and server['version'].split()[0] != version:
            raise ValueError(f'Expected {version}, got {server["version"]}')
    except (KeyError, ValueError, TypeError, IndexError) as error:
        raise ValueError(f'{name} MCP initialize/tools/list failed: {reply!r}') from error
    print(f'{name} MCP {server["version"]}: {len(tools)} tools')


def smoke_test(root, tool, pin):
    subprocess.run([JIT / 'tools/fakefsify', ROOTFS, root], check=True)

    def guest(*args, data=None, capture=False):
        return subprocess.run([JIT / 'ish', '-f', root, *args], input=data, check=True,
                              stdout=subprocess.PIPE if capture else None, timeout=240).stdout

    def write(path, data):
        guest('/bin/sh', '-ec', 'mkdir -p "$(dirname "$1")"; cat > "$1"', 'sh', path, data=data)

    write('/etc/resolv.conf', Path('/etc/resolv.conf').read_bytes())
    for item in ASSETS:
        write('/usr/local/share/ish-install/' + item, pin.encode() if item == tool else (PINS / item).read_bytes())
    for path in ('/usr/local/bin/ish-install', '/usr/libexec/ish-reverse-mcp'):
        write(path, (FILES / path[1:]).read_bytes())
    guest('/bin/sh', '-ec', 'chmod 755 /usr/libexec/ish-reverse-mcp; '
          'HOME=/root /bin/sh /usr/local/bin/ish-install reverse')
    commands = configured_commands(guest)
    if tool == 'zword':
        report = guest('/usr/local/bin/zword', 'inspect', '/bin/busybox', capture=True)
        image = json.loads(report)['image']
        if (image['format'], image['architecture']) != ('elf', 'aarch64'):
            raise ValueError(f'Unexpected BusyBox image: {report!r}')
        check_mcp(guest, commands['zword'], 'zword-mcp', {'list_store', 'decompile'}, pin.split()[0])
    else:
        write('/tmp/test.apk', test_apk())
        code = guest('/usr/local/bin/rust_ASC', 'getclass', '/tmp/test.apk', 'Test', '--thread', '1', capture=True)
        if b'aTestMethod(' not in code:
            raise ValueError(f'Unexpected Test class: {code!r}')
        # The server reports the crate version, not the release tag.
        check_mcp(guest, commands['rust_asc'], 'rust_ASC',
                  {'getmanifest', 'listclass', 'listmethod', 'liststring', 'getclass', 'findrefs'})


def main():
    tool = sys.argv[1]
    path = PINS / tool
    pin = candidate(tool, json.load(sys.stdin), path.read_text())
    if pin:
        with tempfile.TemporaryDirectory() as tmp:
            smoke_test(Path(tmp) / 'root', tool, pin)
        staged = path.with_suffix('.new')
        staged.write_text(pin)
        staged.replace(path)


if __name__ == '__main__':
    main()
