#!/usr/bin/env python3
"""Read GitHub's latest Zword release from stdin. Pin only releases tested in iSH."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from publish_app_images import PATCH, REPO, ROOTFS

FILES = Path(PATCH) / 'files'
PIN = FILES / 'usr/local/share/ish-install/zword'
JIT = Path(REPO) / 'build-arm64-jit'


def candidate(release, current):
    version, checksum = current.split()
    tag = release['tag_name']
    latest = tag.removeprefix('v')
    numbers = tuple(map(int, latest.split('.')))
    if numbers < tuple(map(int, version.split('.'))):
        print(f'Keeping newer Zword {version} over {tag}')
        return
    name = f'zword-v{latest}-aarch64-unknown-linux-gnu.tar.gz'
    asset, = (item for item in release['assets'] if item['name'] == name)
    algorithm, digest = asset['digest'].split(':')
    if algorithm != 'sha256':
        raise ValueError(f'Expected SHA-256 for {name}, got {asset["digest"]}')
    if latest == version:
        if digest != checksum:
            raise ValueError(f'{name} changed SHA-256 from {checksum} to {digest}')
        print(f'Zword {version} is current')
        return
    return f'{latest} {digest}\n'


def smoke_test(root, pin):
    subprocess.run([JIT / 'tools/fakefsify', ROOTFS, root], check=True)

    def guest(*args, data=None, capture=False):
        return subprocess.run([JIT / 'ish', '-f', root, *args], input=data, check=True,
                              stdout=subprocess.PIPE if capture else None, timeout=240).stdout

    def write(path, data):
        guest('/bin/sh', '-ec', 'mkdir -p "$(dirname "$1")"; cat > "$1"', 'sh', path, data=data)

    write('/etc/resolv.conf', Path('/etc/resolv.conf').read_bytes())
    write('/usr/local/share/ish-install/zword', pin.encode())
    installer = '/usr/local/bin/ish-install'
    write(installer, (FILES / installer[1:]).read_bytes())
    # Use the shipping installer for download, checksum, compatibility shim and versions.
    guest('/bin/sh', installer, 'zword')
    report = guest('/usr/local/bin/zword', 'inspect', '/bin/busybox', capture=True)
    image = json.loads(report)['image']
    if (image['format'], image['architecture']) != ('elf', 'aarch64'):
        raise ValueError(f'Unexpected BusyBox image: {report!r}')

    requests = [
        dict(jsonrpc='2.0', id=1, method='initialize', params=dict(
            protocolVersion='2024-11-05', capabilities={}, clientInfo=dict(name='smoke', version='0'))),
        dict(jsonrpc='2.0', method='notifications/initialized'),
        dict(jsonrpc='2.0', id=2, method='tools/list', params={}),
    ]
    messages = ''.join(json.dumps(request) + '\n' for request in requests)
    reply = guest('/usr/local/bin/zword-mcp', '--store', '/tmp/store', '--import-root', '/tmp',
                  '--tools', 'compact', '--jobs', '1', data=messages.encode(), capture=True)
    try:
        hello, listing = map(json.loads, reply.splitlines())
        server = hello['result']['serverInfo']
        tools = {tool['name'] for tool in listing['result']['tools']}
        if (hello['id'], listing['id'], server['name'], server['version'].split()[0]) != (
                1, 2, 'zword-mcp', pin.split()[0]) or not {'list_store', 'decompile'} <= tools:
            raise ValueError('Unexpected server or tool list')
    except (KeyError, ValueError, TypeError, IndexError) as error:
        raise ValueError(f'Zword MCP initialize/tools/list failed: {reply!r}') from error
    print(f'Zword MCP {server["version"]}: {len(tools)} tools')


def main():
    pin = candidate(json.load(sys.stdin), PIN.read_text())
    if pin:
        with tempfile.TemporaryDirectory() as tmp:
            smoke_test(Path(tmp) / 'root', pin)
        staged = PIN.with_suffix('.new')
        staged.write_text(pin)
        staged.replace(PIN)


if __name__ == '__main__':
    main()
