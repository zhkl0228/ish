"""Exercise the app's root cache with a local file URL and no published AOT objects."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

FETCH = Path(__file__).resolve().parents[2] / 'app/fetch-aot.py'


def main(root):
    source = root / 'server/test/arm64-root.tar.gz'
    cached = root / 'deps/rootfs/arm64-root.tar.gz'
    lock = root / 'benchmark/aojit/app-images.lock.json'
    config = root / 'app/AOTImages.xcconfig'
    for path in (source, lock, config):
        path.parent.mkdir(parents=True)
    data = b'locked root'
    lock.write_text(json.dumps({
        'set': 'test', 'base_url': (root / 'server').as_uri(), 'images': {},
        'rootfs': {'file': source.name, 'size': len(data), 'sha256': hashlib.sha256(data).hexdigest()},
    }))
    config.write_text('ISH_AOT_SET = test\n')

    def fetch():
        return subprocess.run([sys.executable, str(FETCH)], env=dict(os.environ, SRCROOT=str(root)),
                              capture_output=True, text=True)

    source.write_bytes(data)
    for old in (None, b'old', b'x' * len(data)):
        if old is not None:
            cached.write_bytes(old)
        result = fetch()
        assert result.returncode == 0, result.stderr
        assert cached.read_bytes() == data

    # A valid cache works even when the server no longer has the file.
    source.unlink()
    result = fetch()
    assert result.returncode == 0, result.stderr

    # Reject a corrupt replacement without destroying the previous root.
    cached.write_bytes(b'previous')
    source.write_bytes(b'?' * len(data))
    result = fetch()
    assert result.returncode != 0 and 'has sha256' in result.stderr, result
    assert cached.read_bytes() == b'previous'
    print('Root cache replacement and verification passed')


if __name__ == '__main__':
    with TemporaryDirectory() as directory:
        main(Path(directory).resolve())
