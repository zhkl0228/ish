#!/bin/sh
# Run in a dedicated guest with its zsh and musl AOT images linked.
set -eu

hits() {
    while IFS= read -r line; do
        case "$line" in
            'AOT blocks restored across execs: '*)
                count=${line#*: }
                printf '%s\n' "${count%%,*}"
                return
                ;;
        esac
    done < /proc/ish/jit
    return 1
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

if command -v python3 >/dev/null && grep -q '^  ok .*libpython' /proc/ish/jit; then
    run_python() {
        python3 -c 'import json; assert json.loads("[20, 22]") == [20, 22]'
    }
    before=$(hits)
    for i in 1 2 3 4; do run_python; done
    warm=$(hits)
    test "$warm" -gt "$before"
    echo off > /proc/ish/jit
    run_python
    test "$(hits)" -eq "$warm"
    echo on > /proc/ish/jit
    run_python & first=$!
    run_zsh & second=$!
    wait "$first"
    wait "$second"
    test "$(hits)" -gt "$warm"
    echo 'Python AOT reuse, disable and concurrent exec passed'
fi
