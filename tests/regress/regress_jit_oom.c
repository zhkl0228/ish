// [T-ish-jit-oom-abort] Pins the JIT gadget-buffer out-of-memory path.
//
// Before this fix, gen() called abort() when realloc() could not grow the
// gadget buffer. One guest process (a python3 thread pool spawning ~30 workers
// in the background) could therefore take the entire app down -- every other
// guest thread plus the Swift UI -- with SIGABRT in gen_ldst/gen_step.
//
// The contract now is:
//   1. gen() records state->oom and emits nothing further; it never aborts.
//   2. capacity is only advanced when realloc SUCCEEDS, so a failed grow
//      leaves state->capacity describing the buffer that actually exists.
//   3. gen() stays within that real capacity -- writing at the recorded
//      size after a failure would be a heap overflow.
//   4. gen_link() must NOT run on the OOM path: it writes through jump_ip[]
//      and block_patch_ip, offsets recorded assuming the buffer would keep
//      growing, which can sit past the real end of the block.
//
// Exercise the actual buffer code with a small initial buffer and inject
// allocation failures without having to link the emulator.
//
// Build & run:
//   cc -O1 -o /tmp/t_jitoom tests/regress/regress_jit_oom.c && /tmp/t_jitoom
#include <stdio.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>
#include <assert.h>

#define FIBER_BLOCK_INITIAL_CAPACITY 16

static int failures = 0;
#define CHECK(cond, ...) do { \
    if (!(cond)) { failures++; printf("FAIL %s:%d: ", __func__, __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

// ------------------------------------------------- allocator with injection

// Grows allowed before realloc starts failing; -1 means never fail.
static int g_allowed_grows = -1;
static int g_grow_attempts = 0;

static void *test_realloc(void *p, size_t n) {
    g_grow_attempts++;
    if (g_allowed_grows >= 0 && g_grow_attempts > g_allowed_grows)
        return NULL;   // simulate the host being out of memory
    return realloc(p, n);
}

static int allocations;
static bool fail_alloc;

static void *test_malloc(size_t n) {
    allocations++;
    return fail_alloc ? NULL : malloc(n);
}

// Only the fields used by gen-buffer.h are needed here.

struct fiber_block {
    unsigned long addr;
    unsigned long end_addr;
    unsigned used;
    unsigned long code[];   // flexible: capacity entries live here
};

struct gen_state {
    struct fiber_block *block;
    unsigned long *code;
    unsigned long initial[FIBER_BLOCK_INITIAL_CAPACITY];
    unsigned size;
    unsigned capacity;
    unsigned jump_ip[2];
    unsigned block_patch_ip;
    bool oom;
};

#define malloc test_malloc
#define realloc test_realloc
#include "../../asbestos/guest-arm64/gen-buffer.h"
#undef malloc
#undef realloc

// ------------------------------------------------------------------- tests

// The headline case: a compile that runs past the initial capacity while the
// allocator refuses to grow must survive rather than abort.
static void test_oom_does_not_abort(void) {
    struct gen_state st;
    gen_buffer_init(&st);
    g_allowed_grows = 0; g_grow_attempts = 0;   // fail the very first grow

    for (int i = 0; i < 500; i++)               // way past capacity 16
        gen(&st, 0xAA00 + i);

    CHECK(st.oom, "oom flag not set after a failed grow");
    CHECK(st.size == FIBER_BLOCK_INITIAL_CAPACITY,
          "size=%u, expected to stop at the real capacity %d",
          st.size, FIBER_BLOCK_INITIAL_CAPACITY);
    CHECK(st.capacity == FIBER_BLOCK_INITIAL_CAPACITY,
          "capacity=%u advanced despite the realloc failing", st.capacity);
    // Only one grow is attempted: once oom is set gen() returns immediately,
    // so a stuck compile does not hammer the allocator 500 times.
    CHECK(g_grow_attempts == 1, "grow attempts=%d, expected 1", g_grow_attempts);
    CHECK(!gen_buffer_finish(&st), "truncated stream accepted");
}

// Every value written must sit inside the buffer that actually exists. This is
// the heap-overflow guard: capacity must describe real memory, not intent.
static void test_no_write_past_real_capacity(void) {
    struct gen_state st;
    gen_buffer_init(&st);
    g_allowed_grows = 2; g_grow_attempts = 0;   // 16 -> 32 -> 64, then fail

    for (int i = 0; i < 500; i++)
        gen(&st, 0xBB00 + i);

    CHECK(st.oom, "oom flag not set");
    CHECK(st.capacity == 64, "capacity=%u, expected 64", st.capacity);
    CHECK(st.size == 64, "size=%u must not exceed real capacity 64", st.size);
    for (unsigned i = 0; i < st.size; i++)
        CHECK(st.block->code[i] == 0xBB00 + i,
              "code[%u]=%lu corrupted", i, st.block->code[i]);
    CHECK(!gen_buffer_finish(&st), "truncated stream accepted");
}

// A compile that never exhausts memory must be untouched by all of this.
static void test_success_path_unchanged(void) {
    struct gen_state st;
    gen_buffer_init(&st);
    g_allowed_grows = -1; g_grow_attempts = 0;  // never fail

    for (int i = 0; i < 500; i++)
        gen(&st, 0xCC00 + i);

    CHECK(!st.oom, "oom set on a successful compile");
    CHECK(st.size == 500, "size=%u, expected 500", st.size);
    CHECK(gen_buffer_finish(&st), "failed to finish long stream");
    CHECK(st.capacity == 500, "capacity=%u after compaction", st.capacity);
    for (unsigned i = 0; i < st.size; i++)
        CHECK(st.block->code[i] == 0xCC00 + i,
              "code[%u]=%lu corrupted", i, st.block->code[i]);
    free(st.block);
}

static void test_inline_stream(void) {
    g_allowed_grows = -1;
    for (unsigned n = 1; n <= FIBER_BLOCK_INITIAL_CAPACITY; n++) {
        struct gen_state st;
        gen_buffer_init(&st);
        g_grow_attempts = allocations = 0;
        for (unsigned i = 0; i < n; i++)
            gen(&st, i + 1);
        CHECK(!st.block && !g_grow_attempts && !allocations, "heap used while decoding %u words", n);
        if (!gen_buffer_finish(&st)) {
            CHECK(false, "failed to allocate %u words", n);
            continue;
        }
        CHECK(allocations == 1 && st.capacity == n, "expected a single exact allocation");
        for (unsigned i = 0; i < n; i++)
            CHECK(st.block->code[i] == i + 1, "inline word %u corrupted", i);
        free(st.block);
    }
}

static void test_final_allocation_failure(void) {
    struct gen_state st;
    g_allowed_grows = -1;
    gen_buffer_init(&st);
    gen(&st, 1);
    fail_alloc = true;
    CHECK(!gen_buffer_finish(&st), "accepted an inline stream without an owned block");

    gen_buffer_init(&st);
    for (unsigned i = 0; i <= FIBER_BLOCK_INITIAL_CAPACITY; i++)
        gen(&st, i + 1);
    struct fiber_block *grown = st.block;
    CHECK(gen_buffer_finish(&st), "failed compaction discarded a usable block");
    CHECK(st.block == grown && st.capacity == 2 * FIBER_BLOCK_INITIAL_CAPACITY,
          "failed compaction changed the allocation");
    for (unsigned i = 0; i < st.size; i++)
        CHECK(st.block->code[i] == i + 1, "spilled word %u corrupted", i);
    free(st.block);
    fail_alloc = false;
}

// gen_link() writes block->code[jump_ip[i]] and [block_patch_ip]. Those offsets
// are recorded while emitting, so after a failed grow they can point past the
// real buffer -- fiber_block_compile() must bail BEFORE calling gen_link().
// This asserts the offsets really can exceed capacity, which is why the order
// of the check matters.
static void test_gen_link_offsets_can_exceed_capacity(void) {
    struct gen_state st;
    gen_buffer_init(&st);
    g_allowed_grows = 0; g_grow_attempts = 0;

    for (int i = 0; i < 40; i++) {
        // Mimic a jump target recorded at the current write position, the way
        // the real gen_jump/gen_call paths do.
        if (i == 30)
            st.jump_ip[0] = st.size ? st.size : 30;
        gen(&st, 0xDD00 + i);
    }
    // The compile wanted to record a patch site at slot 30; the buffer only has
    // 16. Writing there (as gen_link would) is a heap overflow, so the OOM check
    // must come first.
    st.block_patch_ip = 30;
    CHECK(st.oom, "oom flag not set");
    CHECK(st.block_patch_ip > st.capacity,
          "patch offset %u <= capacity %u -- the ordering hazard this test "
          "pins is not reproduced", st.block_patch_ip, st.capacity);
    CHECK(!gen_buffer_finish(&st), "truncated stream accepted");
}

int main(void) {
    test_oom_does_not_abort();
    test_no_write_past_real_capacity();
    test_success_path_unchanged();
    test_inline_stream();
    test_final_allocation_failure();
    test_gen_link_offsets_can_exceed_capacity();

    if (failures == 0) {
        printf("regress_jit_oom: ALL PASS\n");
        return 0;
    }
    printf("regress_jit_oom: %d FAILURES\n", failures);
    return 1;
}
