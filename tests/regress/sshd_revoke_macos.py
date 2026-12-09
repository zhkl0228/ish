#!/usr/bin/env python3
"""Run on macOS with an iSH CLI binary and an OpenSSH-enabled fakefs image."""

import argparse
import ctypes
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time


def check_host_key(server, port, expected):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if server.poll() is not None:
            raise RuntimeError(f"sshd exited with status {server.returncode}")
        scan = subprocess.run(
            ["ssh-keyscan", "-T", "2", "-t", "ed25519", "-p", str(port), "127.0.0.1"],
            capture_output=True, text=True, timeout=5,
        )
        for line in scan.stdout.splitlines():
            if line.split()[1:] == expected:
                return
        time.sleep(0.1)
    raise RuntimeError(f"sshd did not serve its host key on port {port}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ish", type=Path)
    parser.add_argument("fakefs", type=Path)
    args = parser.parse_args()
    revoke = ctypes.CDLL(None, use_errno=True).pid_shutdown_sockets
    revoke.argtypes = [ctypes.c_int, ctypes.c_int]
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch) / "root"
        subprocess.run(["cp", "-cR", args.fakefs.resolve(), root], check=True)
        guest = [args.ish.resolve(), "-f", root]
        # Use a test key in the clone so another listener cannot pass the check.
        key = "/run/sshd/revoke-test-key"
        setup = f"mkdir -p /var/empty /run/sshd && ssh-keygen -q -t ed25519 -N '' -f {key} && ssh-keygen -y -f {key}"
        public_key = subprocess.check_output(
            guest + ["/bin/sh", "-c", setup], stdin=subprocess.DEVNULL, text=True, timeout=30,
        ).split()[:2]
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        server = subprocess.Popen(
            guest + ["/usr/sbin/sshd", "-D", "-e", "-f", "/dev/null", "-h", key, "-p", str(port),
                     "-o", "ListenAddress=127.0.0.1", "-o", "PasswordAuthentication=no"],
            stdin=subprocess.DEVNULL,
        )
        try:
            check_host_key(server, port, public_key)
            for _ in range(2):
                # XNU's level 2 puts this test process's sockets into the same
                # defunct state as listeners reclaimed during iOS suspension.
                if revoke(server.pid, 2) < 0:
                    error = ctypes.get_errno()
                    raise OSError(error, os.strerror(error))
                check_host_key(server, port, public_key)
        finally:
            server.terminate()
            try:
                server.wait(timeout=3)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
    print("PASS OpenSSH served its original host key after two listener revocations")


if __name__ == "__main__":
    main()
