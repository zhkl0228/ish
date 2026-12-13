#!/usr/bin/env python3
"""Compare iSH executables on the same prepared fakefs. Keep every run's log."""
import argparse
import csv
import os
from pathlib import Path
import subprocess
import time

CASES = ("lua", "git", "ninja", "sing-box", "ripgrep")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", nargs=3, action="append", required=True,
                        metavar=("LABEL", "PATH", "MODE"), help="MODE is jit or interpreter")
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--timeout", type=int, default=1800, help="seconds per run, including setup and verification")
    parser.add_argument("--cases", nargs="+", choices=CASES, default=CASES)
    args = parser.parse_args()
    if args.rounds < 1 or args.timeout < 1:
        parser.error("rounds and timeout must be positive")
    if any(mode not in ("jit", "interpreter") for _, _, mode in args.binary):
        parser.error("MODE must be jit or interpreter")
    if len({label for label, _, _ in args.binary}) != len(args.binary):
        parser.error("use a unique label for each binary and mode")
    args.output.mkdir(parents=True)
    errors = 0
    with (args.output / "runs.csv").open("x", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(["round", "case", "build", "mode", "status", "guest_seconds", "host_seconds", "log"])
        for rep in range(args.rounds):
            for case in args.cases:
                binaries = args.binary if rep % 2 == 0 else list(reversed(args.binary))
                for index, (label, binary, mode) in enumerate(binaries):
                    path = args.output / f"{rep + 1}-{case}-{index}.log"
                    env = dict(os.environ, ISH_JIT=str(int(mode == "jit")), ISH_JIT_PIC="1")
                    cmd = [str(Path(binary).resolve()), "-f", str(args.root.resolve()),
                           "/bin/sh", "/opt/swipterm-bench/run.sh", case]
                    print(f"START {rep + 1} {case} {label} {mode}", flush=True)
                    start = time.monotonic()
                    with path.open("xb") as log:
                        try:
                            status = subprocess.run(cmd, env=env, stdout=log, stderr=subprocess.STDOUT,
                                                    timeout=args.timeout).returncode
                        except subprocess.TimeoutExpired:
                            status = "timeout"
                    wall = round(time.monotonic() - start, 2)
                    seconds = ""
                    if status == 0:
                        prefix = f"RESULT {case} "
                        with path.open(errors="replace") as log:
                            results = [line[len(prefix):].strip() for line in log if line.startswith(prefix)]
                        if len(results) == 1:
                            seconds = float(results[0])
                        else:
                            status = "missing result"
                    errors += status != 0
                    row = [rep + 1, case, label, mode, status, seconds, wall, path.name]
                    writer.writerow(row)
                    stream.flush()
                    print(*row, flush=True)
    return int(errors != 0)


if __name__ == "__main__":
    raise SystemExit(main())
