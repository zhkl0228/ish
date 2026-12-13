"""Read successful Codex workload logs from run.sh, one row per process."""
import csv
from pathlib import Path
import sys


def read_run(path):
    round_id, threshold = map(int, path.stem.split("-"))
    text = path.read_text()
    for marker in ("screen.py: until:Review complete", "of 64 MB used", "of 8 (8 MB each,",
                   "hot translation: after 8 runs", "0 went on at the access's TLB-miss exit, 0 elsewhere"):
        if marker not in text:
            raise ValueError(f"{path}: missing {marker}")
    summary = text.split("after eviction: ")[1].splitlines()[0]
    # The first sweep only tested thresholds at or below the initial one.
    runs, counts = summary.removeprefix("at most ").split(" runs, ")
    if int(runs) != threshold:
        raise ValueError(f"{path}: expected {threshold} runs, got {summary}")
    matches, native = counts.split(" matches, ")
    times = text.split("arena eviction time (including grace periods): ")[1]
    total, longest = times.split(" ms longest", 1)[0].split(" ms total, ")
    wall, _, user, _, system, _ = next(line for line in text.splitlines() if " real " in line).split()
    return dict(
        round=round_id, rehot=threshold,
        seconds=float(wall), user_seconds=float(user), system_seconds=float(system),
        matches=int(matches), native=int(native.split()[0]),
        emitted_bytes=int(text.split("code bytes including stubs: ")[1].splitlines()[0]),
        evictions=int(text.split("arenas evicted ")[1].split()[0]),
        total_ms=float(total), longest_ms=float(longest),
    )


def main():
    runs = [read_run(path) for path in sorted(Path(sys.argv[1]).glob("*.log"))]
    if not runs:
        raise SystemExit("No completed Codex runs")
    writer = csv.DictWriter(sys.stdout, fieldnames=runs[0], lineterminator="\n")
    writer.writeheader()
    writer.writerows(runs)


if __name__ == "__main__":
    main()
