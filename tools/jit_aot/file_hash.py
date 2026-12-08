"""SHA-256 of a binary file for AOT image generation and verification."""
import hashlib


def sha256_file(path):
    with open(path, 'rb') as f:
        if hasattr(hashlib, 'file_digest'):
            return hashlib.file_digest(f, 'sha256')
        # Xcode ships Python 3.9. Reuse one buffer there as file_digest does.
        digest = hashlib.sha256()
        buf = memoryview(bytearray(256 * 1024))
        while size := f.readinto(buf):
            digest.update(buf[:size])
        return digest
