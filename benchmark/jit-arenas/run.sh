#!/bin/bash
# Run on macOS/arm64. ROOT is a plain Alpine root with /tmp/pressure installed.
set -euo pipefail
ish=${1:?usage: run.sh ISH ROOT OUTPUT}
root=${2:?missing guest root}
out=${3:?missing output directory}
mkdir -p "$out"
export ISH_JIT_PIC=1 ISH_JIT_DUALMAP=1 ISH_JIT_HOT=0 ISH_JIT_REGION_MB=512 ISH_JIT_STATS=1

run() {
    local binary=$1 variant=$2 arena=$3 workers=$4 round=$5
    local log="$out/$variant-$workers-$round.log"
    echo "Running $variant, $workers worker(s), round $round"
    ISH_JIT_ARENA_MB="$arena" /usr/bin/time -l gtimeout 120 "$binary" -r "$root" \
        /tmp/pressure 32 "$workers" > "$log" 2>&1
    grep -Fx "checked 1048576 calls with $workers workers" "$log"
    grep -F "of 512 MB used" "$log" | tail -1
    grep -F "JIT(dual-map, PIC)" "$log" >/dev/null
    grep -F "arena eviction time" "$log" | tail -1
}

for round in 1 2 3; do
    order="128 32 16 8"
    if [ "$round" = 2 ]; then order="8 16 32 128"; fi
    for workers in 1 4; do
        if [ -n "${BASELINE_ISH:-}" ]; then
            run "$BASELINE_ISH" old 128 "$workers" "$round"
        fi
        for arena in $order; do
            run "$ish" "$arena" "$arena" "$workers" "$round"
        done
    done
done
