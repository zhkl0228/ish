#ifndef EMU_GEN_H
#define EMU_GEN_H

#include <stdbool.h>
#include <stdint.h>

#include "asbestos/asbestos.h"
#include "emu/tlb.h"

struct gen_state {
    addr_t start_ip, ip;
    addr_t orig_ip;
    unsigned long orig_ip_extra;
    struct fiber_block *block;
    unsigned long *code;
    unsigned size;
    unsigned capacity;
    unsigned jump_ip[2];
    unsigned block_patch_ip; // for call/call_indir gadgets
    uint32_t last_insn, fused_insn; // words consumed by the current ARM64 decode step
    struct tlb *tlb; // for peephole optimization (peek at next instruction)
    unsigned b_follow_depth; // how many unconditional B's we've followed inline
    // After a failed grow, gen() stops emitting and gen_end() rejects the
    // incomplete block. The run loop raises INT_GPF for the guest.
    bool oom;
    // The JIT turns this block's gadgets into units of at most two
    // instructions (jit_step_end()): no peephole may fuse more than that.
    bool units;
    bool inline_branches; // allow short forward guards outside single stepping
    // Short streams stay on the stack until their final size is known.
    unsigned long initial[64];
};

void gen_start(addr_t addr, struct gen_state *state);
void gen_exit(struct gen_state *state);
// On success the caller owns state->block. On failure there is nothing to free.
bool gen_end(struct gen_state *state);
// Bind the jump targets and self pointer of a decoded or restored stream.
void gen_link(struct fiber_block *block, addr_t ip, const unsigned jump_ip[2], unsigned self);

int gen_step(struct gen_state *state, struct tlb *tlb);

// Emit a single "prebuilt gadget" for a whole registered function: replaces the
// normal gadget stream with [gadget_prebuilt_entry][spec_fn]. spec_fn is a native
// void(*)(cpu, tlb) that reproduces the guest function; the block resumes at
// guest LR (ret). See kernel/native_offload_prebuilt.
void gen_prebuilt_block(struct gen_state *state, void *spec_fn);

#endif
