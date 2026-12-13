#!/bin/sh
# Compile six independent crates used by ripgrep 14.1.1 with one rustc per crate.
set -eu
root=${SWIPTERM_BENCH_DIR:-/opt/swipterm-bench}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cd "$root"/cache/cargo/registry/src/*
pids=
for crate in cfg-if-1.0.0 itoa-1.0.11 log-0.4.22 lexopt-0.3.0 ryu-1.0.18 same-file-1.0.6; do
    edition=2018
    if [ "$crate" = log-0.4.22 ]; then edition=2021; fi
    rustc --crate-type lib --crate-name "$(echo "${crate%-*}" | tr - _)" --edition "$edition" \
        -C opt-level=3 "$crate/src/lib.rs" -o "$out/$crate.rlib" &
    pids="$pids $!"
done
for pid in $pids; do wait "$pid"; done
set -- "$out"/*.rlib
test "$#" = 6
for file in "$@"; do test -s "$file"; done
echo 'checked 6 crates'
