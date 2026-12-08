# Exercise both Python hash extensions and the file_digest readinto loop.
exec python3 - <<'PYTHON'
import hashlib
import tempfile

data = bytes(range(256)) * 4097
for make in (hashlib.sha256, hashlib.sha384, hashlib.sha512, hashlib.blake2b, hashlib.blake2s):
    for size in (0, 60, 64, 127, 128, 2047, 2048, 8193, len(data)):
        chunk = memoryview(data)[:size]
        expected = make(chunk).digest()
        for _ in range(10):
            h = make()
            h.update(chunk)
            assert h.digest() == expected
            assert h.copy().hexdigest() == expected.hex()
    with tempfile.TemporaryFile('w+b') as f:
        f.write(data)
        f.seek(0)
        assert hashlib.file_digest(f, make).digest() == make(data).digest()
for make in (hashlib.blake2b, hashlib.blake2s):
    h = make(key=b'test', digest_size=16)
    h.update(data)
    assert h.digest() == make(data, key=b'test', digest_size=16).digest()
PYTHON
