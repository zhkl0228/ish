#!/bin/sh
# Run in a dedicated guest with its zsh and musl AOT images linked.
set -eu

hits() {
    sed -n 's/^zsh AOT blocks restored: \([0-9]*\),.*/\1/p' /proc/ish/jit
}
run_zsh() {
    /bin/zsh -fc 'twice() { print -r -- $((2 * $1)); }; [[ $(twice 21) == 42 ]]'
}

grep -q '^AOT: on ' /proc/ish/jit
before=$(hits)
for i in 1 2 3 4; do run_zsh; done
warm=$(hits)
test "$warm" -gt "$before"

trap 'echo on > /proc/ish/jit' EXIT
echo off > /proc/ish/jit
run_zsh
test "$(hits)" -eq "$warm"
echo on > /proc/ish/jit

run_zsh & first=$!
run_zsh & second=$!
wait "$first"
wait "$second"
test "$(hits)" -gt "$warm"
echo 'zsh AOT reuse, disable and concurrent exec passed'
