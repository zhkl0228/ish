#ifndef ISH_GEN_BUFFER_H
#define ISH_GEN_BUFFER_H

#include <assert.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

// While decoding, code points into initial or into a heap block for long
// streams. Only the latter needs freeing if decoding stops early.
static void gen_buffer_init(struct gen_state *state) {
    state->block = NULL;
    state->code = state->initial;
    state->capacity = sizeof(state->initial) / sizeof(state->initial[0]);
    state->size = 0;
    state->oom = false;
}

// A failed grow leaves size at capacity. Later emits for this instruction
// come back here without retrying the allocation. [T-ish-jit-oom-abort]
__attribute__((noinline)) static bool gen_buffer_grow(struct gen_state *state) {
    if (state->oom)
        return false;
    unsigned capacity = state->capacity * 2;
    bool first = !state->block;
    struct fiber_block *block = realloc(state->block, sizeof(*block) + capacity * sizeof(unsigned long));
    if (!block) {
        state->oom = true;
        return false;
    }
    if (first)
        memcpy(block->code, state->initial, sizeof(state->initial));
    state->block = block;
    state->code = block->code;
    state->capacity = capacity;
    return true;
}

static void gen(struct gen_state *state, unsigned long thing) {
    if (state->size == state->capacity && !gen_buffer_grow(state))
        return;
    assert(state->size < state->capacity);
    state->code[state->size++] = thing;
}

// Hand an owned block to the caller on success. Discard incomplete streams.
static bool gen_buffer_finish(struct gen_state *state) {
    if (state->oom) {
        free(state->block);
        return false;
    }
    // Allocate once for short blocks. Keep long blocks compact too: Darwin
    // realloc generally keeps the old allocation when shrinking by < 50%.
    if (!state->block || state->size < state->capacity) {
        size_t bytes = state->size * sizeof(unsigned long);
        struct fiber_block *fit = malloc(sizeof(*fit) + bytes);
        if (fit) {
            memcpy(fit->code, state->code, bytes);
            if (state->block)
                free(state->block);
            state->block = fit;
            state->code = fit->code;
            state->capacity = state->size;
        } else if (!state->block) {
            return false;
        }
    }
    return true;
}

#endif
