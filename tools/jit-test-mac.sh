#!/bin/bash
# The native JIT's tests, on the Apple arm64 host it needs (macOS).
#
#   tools/jit-test-mac.sh --prepare <rootfs dir>     on Linux, first
#   tools/jit-test-mac.sh [build dir]                on macOS
#
# macOS has no compiler for aarch64 Linux programs, so --prepare builds the
# guest tests on Linux (with $CC_GUEST, default clang, static) into
# build/jit-test/bin and copies a plain rootfs directory (ish -r) to
# build/jit-test/rootfs; a checkout shared with the Mac takes them over.
#
# On macOS it builds ish with -Djit=true in the build dir (default
# build-mac-jit), then runs under it:
#   - regress_jit_fault: a host fault at a guest access in native code goes on
#     at the access's TLB-miss exit (ISH_JIT_FAULT_TEST=resume), also after a
#     check of the last access's TLB entry and the full lookup out of line, and one
#     anywhere else kills the process with SIGSEGV and logs a sample
#     (ISH_JIT_FAULT_TEST=unknown);
#   - regress_jit_flush: a 1 MB code region (ISH_JIT_REGION_MB=1), flushed
#     as processes start and end, both with private and shared translations,
#     every result right; and a
#     4 MB one in arenas of 1 MB (ISH_JIT_ARENA_MB=1), its code placed in one
#     arena after another, each with its own stubs, the oldest evicted as the
#     one in use nears its end;
#   - regress_jit_arenas: PIC callers and callees spanning 64 arenas,
#     crossing the ring repeatedly while guest code changes, then
#     revisiting evicted code below the initial hot threshold;
#   - regress_jit_fp: scalar floating point, each instruction's results and
#     flags the gadgets' (ISH_JIT_PIC=1, as on iOS);
#   - regress_jit_insns: atomics, SIMD loads and stores, literal loads, dc
#     zva, barriers, msr fpcr, SIMD arithmetic, SHA and CRC32, multiply-adds
#     of unpinned registers, likewise;
#   - regress_jit_tlb_reuse: an access through the register of the last one
#     checks that one's TLB entry first, its full lookup out of line: every
#     result right, on the same page, the next, one not in the TLB, across a
#     page's end, and SIGSEGV where the page is read-only or PROT_NONE;
#   - regress_jit_chain_copy: block ends testing a copy of their chain slots
#     (b, cbz both ways, bl), the code they go to rewritten round after round:
#     every result the new code's;
#   - regress_jit_vcache: guest V registers held in host registers within a
#     segment, written back on eviction or exit: more than fit, the forms
#     on scratch registers, an exit at a TLB miss, a loop block, scalar FP;
#   - regress_jit_sp_entry: an sp access first in its segment checks the
#     last stack access's TLB entry: pushes and pops across pages, two
#     threads, SIGSEGV where the stack page is read-only or PROT_NONE;
#   - regress_jit_shadow: calls by a host bl, returns by a host ret through
#     the frame's shadow stack: recursion deeper than it, blr, a longjmp, a
#     return elsewhere, the code returned to rewritten, two threads;
#   - regression tests the JIT can break: instructions compared against
#     hardware, faults, signals, memory.
# Needs meson, ninja and timeout. Exits 1 if any test failed.

set -u
cd "$(dirname "$0")/.."
DIR=build/jit-test
TESTS="simd_insns ldpsw dc_zva null_fault fenv mmap_spin tlb_cross_thread stack_extent force_signal eintr process_signals sysv_shm"

if [ "${1:-}" = --prepare ]; then
    [ $# -eq 2 ] && [ -d "$2" ] || { echo "usage: $0 --prepare <rootfs dir>" >&2; exit 2; }
    CC_GUEST="${CC_GUEST:-clang}"
    rm -rf "$DIR"
    mkdir -p "$DIR/bin"
    build() {   # name, flags and sources
        local name=$1
        shift
        "$CC_GUEST" -static -Wall -o "$DIR/bin/regress_$name" "$@" || exit 1
    }
    build simd_insns -O1 tests/regress/regress_simd_insns.c tests/regress/regress_simd_insns.S
    build ldpsw -O0 tests/regress/regress_ldpsw.c
    build dc_zva -O0 tests/regress/regress_dc_zva.c
    build null_fault -O1 tests/regress/regress_null_fault.c
    build fenv -O0 tests/regress/regress_fenv.c -lm
    build jit_fault -O0 tests/regress/regress_jit_fault.c
    build jit_flush -O0 tests/regress/regress_jit_flush.c
    build jit_arenas -O2 benchmark/jit-arenas/pressure.c -pthread
    build jit_fp -O0 tests/regress/regress_jit_fp.c
    build jit_insns -O0 tests/regress/regress_jit_insns.c
    build jit_tlb_reuse -O0 tests/regress/regress_jit_tlb_reuse.c
    build jit_chain_copy -O0 tests/regress/regress_jit_chain_copy.c
    build jit_vcache -O0 tests/regress/regress_jit_vcache.c -lm
    build jit_sp_entry -O0 tests/regress/regress_jit_sp_entry.c -lpthread
    build jit_shadow -O0 tests/regress/regress_jit_shadow.c -lpthread
    build mmap_spin -O1 tests/regress/regress_mmap_spin.c
    build tlb_cross_thread -O1 tests/regress/regress_tlb_cross_thread.c
    build stack_extent -O0 tests/regress/regress_stack_extent.c
    build force_signal -O0 tests/regress/regress_force_signal.c
    build eintr -O0 tests/regress/regress_eintr.c
    build process_signals -O0 -pthread tests/regress/regress_process_signals.c
    build sysv_shm -O0 tests/regress/regress_sysv_shm.c
    cp -a "$2" "$DIR/rootfs"
    echo "prepared $DIR: $(ls "$DIR/bin" | wc -l | tr -d ' ') tests, rootfs from $2"
    exit 0
fi

BUILD=${1:-build-mac-jit}
if [ "$(uname -s)-$(uname -m)" != Darwin-arm64 ]; then
    echo "the native JIT needs an Apple arm64 host (macOS)" >&2
    exit 2
fi
if [ ! -d "$DIR/bin" ] || [ ! -d "$DIR/rootfs" ]; then
    echo "no $DIR: run $0 --prepare <rootfs dir> on Linux first" >&2
    exit 2
fi
if [ ! -f "$BUILD/build.ninja" ]; then
    meson setup "$BUILD" -Djit=true --buildtype=release || exit 1
fi
ninja -C "$BUILD" ish || exit 1
ISH=$BUILD/ish
ROOT=$DIR/rootfs
cp "$DIR"/bin/* "$ROOT/tmp/"

status=0
fail() {
    echo "FAIL $1"
    status=1
}

echo "== /proc/ish/jit"
timeout 60 "$ISH" -r "$ROOT" /bin/cat /proc/ish/jit | head -3

echo "== /proc/ish/jit thresholds"
out=$(unset ISH_JIT_HOT ISH_JIT_REHOT
    ISH_JIT_PIC=1 timeout 60 "$ISH" -r "$ROOT" /bin/sh -ec '
    cat /proc/ish/jit
    echo rehot 2 > /proc/ish/jit
    cat /proc/ish/jit
    echo rehot 0 > /proc/ish/jit
    echo hot 4 > /proc/ish/jit
    cat /proc/ish/jit
' 2>&1)
if [ $? != 0 ] || ! echo "$out" | grep -Fq 'after eviction: 64 runs,' ||
        ! echo "$out" | grep -Fq 'after eviction: 2 runs,' ||
        ! echo "$out" | grep -Fq 'after eviction: same threshold' ||
        ! echo "$out" | grep -Fq 'hot translation: after 8 runs' ||
        ! echo "$out" | grep -Fq 'hot translation: after 4 runs'; then
    echo "$out"
    fail "/proc/ish/jit thresholds"
fi

for mode in resume unknown; do
    echo "== regress_jit_fault $mode"
    start=$(date +%s)
    out=$(ISH_JIT_FAULT_TEST=$mode timeout 120 "$ISH" -r "$ROOT" /tmp/regress_jit_fault $mode 2>&1)
    rc=$?
    echo "$out"
    echo "(ish exited $rc after $(($(date +%s) - start)) s)"
    # a crash of ish itself leaves a report
    report=$(ls -t ~/Library/Logs/DiagnosticReports/ish-*.ips 2>/dev/null | head -1)
    if [ -n "$report" ] && [ "$(stat -f %m "$report")" -ge "$start" ]; then
        echo "ish crashed: $report"
        head -c 3000 "$report"
        echo
    fi
    # here the JIT is on: a skip means the fault was not made
    if [ $mode = resume ]; then
        echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_fault resume"
    # killed at the fault, with the sample iSH logs for it
    elif echo "$out" | grep -q '^FAIL' ||
            ! echo "$out" | grep -q 'host fault in native code, not at a guest access'; then
        fail "regress_jit_fault unknown: not killed with a sample in the log"
    fi
done

# a 1 MB code region, flushed over and over as processes start and end
echo "== regress_jit_flush"
out=$(ISH_JIT_REGION_MB=1 timeout 300 "$ISH" -r "$ROOT" /tmp/regress_jit_flush 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_flush"
# the same in four arenas of 1 MB: code placed in one arena after another,
# each branching to its own stubs, the oldest evicted as the one in use nears
# its end (not PIC: PIC translations are shared across processes, and this
# test's do not fill 4 MB)
echo "== regress_jit_flush, 4 arenas"
out=$(ISH_JIT_REGION_MB=4 ISH_JIT_ARENA_MB=1 timeout 300 "$ISH" -r "$ROOT" /tmp/regress_jit_flush 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_flush, 4 arenas"

# Separate processes can traverse the same registry bucket concurrently.
# Compile on first use so the shared BusyBox translations fill the region.
echo "== regress_jit_flush, shared PIC translations"
out=$(ISH_JIT_PIC=1 ISH_JIT_HOT=0 ISH_JIT_REGION_MB=1 \
    timeout 300 "$ISH" -r "$ROOT" /tmp/regress_jit_flush 2>&1)
if [ $? != 0 ] || ! echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$'; then
    echo "$out" | tail -20
    fail "regress_jit_flush, shared PIC translations"
fi

# The upper 32 bits of the arena mask must participate. Force compilation
# on the first call, then rewrite the newest callees and revisit old code.
for workers in 1 4; do
    echo "== regress_jit_arenas, $workers workers"
    out=$(ISH_JIT_PIC=1 ISH_JIT_HOT=0 ISH_JIT_REGION_MB=64 ISH_JIT_ARENA_MB=1 \
        timeout 120 "$ISH" -r "$ROOT" /tmp/regress_jit_arenas 4 "$workers" 1 2>&1)
    if [ $? != 0 ] || ! echo "$out" | grep -Fq "checked 131072 calls with $workers workers" ||
            ! echo "$out" | grep -Eq 'of 64 \(1 MB each,.*arenas evicted [1-9]' ||
            ! echo "$out" | grep -Eq ' [1-9][0-9]* links reset'; then
        echo "$out" | tail -35
        fail "regress_jit_arenas, $workers workers"
    fi
done

# The first pass is always eight visits. Even the callees get at most
# twice as many visits as the callers. Count only new promotions in the
# second pass: backward calls can already reheat code during the first.
test_reheat() {
    local threshold=$1 visits=$2
    local calls=$((4 * 8192 * 2 * (8 + visits)))
    echo "== regress_jit_arenas, reheat at $threshold, $visits visits"
    out=$(ISH_JIT_PIC=1 ISH_JIT_HOT=8 ISH_JIT_REHOT="$threshold" ISH_JIT_REGION_MB=16 ISH_JIT_ARENA_MB=2 \
        timeout 120 "$ISH" -r "$ROOT" /tmp/regress_jit_arenas 4 1 1 8 "$visits" 2>&1)
    if [ $? != 0 ] || ! echo "$out" | grep -Fq "checked $calls calls with 1 workers" ||
            ! echo "$out" | awk -v threshold="$threshold" -v visits="$visits" '
                /^after eviction:/ && $3 == threshold {
                    if (++n == 1) { matches = $5; native = $7 }
                    else { matches = $5 - matches; native = $7 - native }
                }
                END { exit !(n == 2 && matches > 10000 && (threshold <= visits ? native > 10000 : native < 1000)) }
            '; then
        echo "$out" | tail -45
        fail "regress_jit_arenas, reheat at $threshold, $visits visits"
    fi
}
test_reheat 8 2
test_reheat 2 2
test_reheat 8 8
test_reheat 64 8

# scalar FP: each instruction run as gadgets and run hot, the JIT's (PIC, as
# on iOS, where a block runs as gadgets till hot)
echo "== regress_jit_fp"
out=$(ISH_JIT_PIC=1 timeout 300 "$ISH" -r "$ROOT" /tmp/regress_jit_fp 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_fp"
echo "== regress_jit_insns"
out=$(ISH_JIT_PIC=1 timeout 300 "$ISH" -r "$ROOT" /tmp/regress_jit_insns 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_insns"
echo "== regress_jit_tlb_reuse"
out=$(ISH_JIT_PIC=1 timeout 120 "$ISH" -r "$ROOT" /tmp/regress_jit_tlb_reuse 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_tlb_reuse"
echo "== regress_jit_chain_copy"
out=$(ISH_JIT_PIC=1 timeout 120 "$ISH" -r "$ROOT" /tmp/regress_jit_chain_copy 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_chain_copy"
echo "== regress_jit_vcache"
out=$(ISH_JIT_PIC=1 timeout 120 "$ISH" -r "$ROOT" /tmp/regress_jit_vcache 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_vcache"
echo "== regress_jit_sp_entry"
out=$(ISH_JIT_PIC=1 timeout 120 "$ISH" -r "$ROOT" /tmp/regress_jit_sp_entry 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_sp_entry"
echo "== regress_jit_shadow"
out=$(ISH_JIT_PIC=1 timeout 120 "$ISH" -r "$ROOT" /tmp/regress_jit_shadow 2>&1)
echo "$out" | grep -v '^PASS' | tail -20
echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_jit_shadow"

for t in $TESTS; do
    echo "== regress_$t"
    out=$(timeout 300 "$ISH" -r "$ROOT" /tmp/regress_$t 2>&1)
    echo "$out" | grep -v '^PASS' | tail -20
    echo "$out" | grep -Eq '^[0-9]+ passed, 0 failed$' || fail "regress_$t"
done

[ $status = 0 ] && echo "all JIT tests passed" || echo "some JIT tests failed"
exit $status
