"""Summarize the macOS dual-map runs, keeping one row per process."""
import csv
from pathlib import Path
import sys


def timing(text, name):
    total, longest = text.split(name, 1)[1].split(" ms longest", 1)[0].split(" ms total, ")
    return float(total), float(longest)


def emitted(text):
    return int(text.split("native segments emitted: ")[1].split(",")[0])


def read_log(path):
    variant, workers, run = path.stem.split("-")
    before, after = path.read_text().split(f"checked 1048576 calls with {workers} workers\n")
    region = after.split("code region: ")[1].splitlines()[0]
    arena = 128 if variant == "old" else int(variant)
    if "of 512 MB used, in arena " not in region or f"of {512 // arena} ({arena} MB each," not in region:
        raise ValueError(f"{path}: unexpected region: {region}")
    faults = after.split("host faults in native code: ")[1].splitlines()[0]
    if not faults.startswith("0 went on at the access's TLB-miss exit, 0 elsewhere"):
        raise ValueError(f"{path}: native faults: {faults}")
    total, longest = timing(after, "arena eviction time (including grace periods): ")
    row = dict(
        version="baseline" if variant == "old" else "working_tree",
        arena_mib=arena, workers=int(workers), run=int(run),
        seconds=float(after.split(" real ")[0].splitlines()[-1]),
        max_rss_bytes=int(after.split("  maximum resident set size")[0].splitlines()[-1]),
        evictions=int(region.split("arenas evicted ")[1].split()[0]),
        flushes=int(region.split("flushed ")[1].split()[0]),
        total_ms=total, longest_ms=longest,
        segments=int(after.split("JIT(dual-map, PIC): ")[1].split(", segments ")[1].split(",")[0]),
        abi=after.split(" rejected (abi ")[1].split(")")[0],
    )
    if variant != "old":
        row["revisit_segments"] = emitted(after) - emitted(before)
        for key, name in (("grace", "arena grace periods"),
                          ("reclaim", "arena reclaim (excluding grace periods)"),
                          ("registry", "arena registry cleanup")):
            row[key + "_ms"], row[key + "_max_ms"] = timing(after, name + ": ")
        row["buckets"] = int(after.split(" buckets,")[0].split()[-1])
        row["links_reset"] = int(after.split(" links reset")[0].split()[-1])
    return row


def main(directory):
    rows = [read_log(p) for p in sorted(directory.glob("*.log"))]
    rows.sort(key=lambda r: (r["workers"], r["version"], -r["arena_mib"], r["run"]))
    fields = dict.fromkeys(field for row in rows for field in row)
    writer = csv.DictWriter(sys.stdout, fieldnames=fields, lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
