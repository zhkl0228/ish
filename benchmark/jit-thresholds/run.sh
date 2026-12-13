#!/bin/bash
# Run the Codex fixture with a deliberately small PIC region on Apple silicon.
set -euo pipefail
ish=${1:?usage: run.sh ISH FAKEFS OUTPUT}
root=${2:?missing Codex benchmark root}
out=${3:?missing output directory}
mkdir "$out"
status=0
export ISH_JIT=1 ISH_JIT_PIC=1 ISH_JIT_DUALMAP=1 ISH_JIT_REGION_MB=64
export ISH_JIT_ARENA_MB=8 ISH_JIT_HOT=8

for round in 1 2 3 4 5 6; do
    case "$round" in
        1) order="8 2 4 1" ;;
        2) order="1 4 2 8" ;;
        3) order="2 8 1 4" ;;
        4) order="8 16 64" ;;
        5) order="64 8 16" ;;
        6) order="16 64 8" ;;
    esac
    for runs in $order; do
        log="$out/$round-$runs.log"
        echo "Round $round, reheat at $runs"
        if ISH_JIT_REHOT="$runs" /usr/bin/time -l gtimeout 240 "$ish" -f "$root" /bin/sh -ec \
                'sh /tmp/aojit/codex/codex_train.sh; cat /proc/ish/jit' > "$log" 2>&1; then
            grep -F 'after eviction:' "$log"
        else
            mv "$log" "$log.failed"
            echo "Failed run, see $log.failed" >&2
            status=1
        fi
    done
done
python3 "$(dirname "$0")/report.py" "$out" > "$out/runs.csv"
exit "$status"
