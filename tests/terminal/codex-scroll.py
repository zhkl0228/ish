"""Measure a Codex redraw from an isolated guest's PTY. Run via codex/setup.sh."""

import csv
import os
import sys
import time

sys.path.insert(0, "/tmp/aojit/app")
from screen import COLS, ROWS, Terminal

tty = Terminal([sys.argv[1], "Raise the limit to 20"])
tty.until("Tests passed")
reply = len(tty.raw)

# Observe the existing screen driver's wheel events and reads without
# decoding the terminal stream or changing how often it polls.
read, write = os.read, os.write
steps = []


def write_event(fd, data):
    if fd == tty.fd:
        steps.append((time.monotonic_ns(), []))
    return write(fd, data)


def read_event(fd, size):
    data = read(fd, size)
    if fd == tty.fd and data:
        start, reads = steps[-1]
        reads.append(((time.monotonic_ns() - start) // 1000, len(data)))
    return data


os.write, os.read = write_event, read_event
try:
    tty.wheel("up", 12)
    up = len(tty.raw)
    tty.wheel("down", 12)
    down = len(tty.raw)
finally:
    os.write, os.read = write, read

tty.send("/quit")
tty.send("\r")
tty.end()
print(f"CODEXBYTES size={COLS}x{ROWS} start_reply={reply} up={up-reply} down={down-up} total={len(tty.raw)}",
      file=sys.stderr)

out = csv.writer(sys.stdout, lineterminator="\n")
for step, (_, reads) in enumerate(steps, 1):
    first, last = reads[0][0], reads[-1][0]
    out.writerow([sys.argv[2], step, len(reads), sum(n for _, n in reads), first, last, last-first])
