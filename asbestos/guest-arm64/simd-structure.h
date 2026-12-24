#ifndef ISH_ARM64_SIMD_STRUCTURE_H
#define ISH_ARM64_SIMD_STRUCTURE_H

#include <stdbool.h>
#include <stdint.h>

// AdvSIMD structure loads and stores. Both backends must reject reserved
// words before accessing memory or emitting a host instruction.
struct simd_structure {
    enum { SIMD_CONTIGUOUS, SIMD_INTERLEAVED, SIMD_LANE, SIMD_REPLICATE } kind;
    unsigned regs;
    unsigned bytes_per_reg;
    unsigned lane_offset;
};

static inline bool simd_structure_decode(uint32_t x, struct simd_structure *op) {
    unsigned q = (x >> 30) & 1, r = (x >> 21) & 1, size = (x >> 10) & 3;
    if (!(x & (1u << 23)) && ((x >> 16) & 31))
        return false; // Rm is zero without post-indexing.

    if (!(x & (1u << 24))) {
        // Multiple structures: LD1/ST1 take one to four consecutive
        // registers. LD2..4/ST2..4 interleave the elements.
        if (r)
            return false;
        unsigned opcode = (x >> 12) & 15;
        static const uint8_t regs[16] = {4, 0, 4, 0, 3, 0, 3, 1, 2, 0, 2};
        op->regs = regs[opcode];
        op->kind = (opcode & 3) ? SIMD_CONTIGUOUS : SIMD_INTERLEAVED;
        op->bytes_per_reg = q ? 16 : 8;
        return op->regs && !(op->kind == SIMD_INTERLEAVED && !q && size == 3);
    }

    // Single structure: opcode<0>:R encodes the register count minus one.
    unsigned opcode = (x >> 13) & 7, s = (x >> 12) & 1;
    op->regs = (((opcode & 1) << 1) | r) + 1;
    unsigned scale = opcode >> 1;
    if (scale == 3) {
        op->kind = SIMD_REPLICATE;
        op->bytes_per_reg = 1u << size;
        return !s && (x & (1u << 22)); // LD1R..LD4R only
    }

    // Q:S:size gives the byte offset for B, with low bits repurposed
    // for H, S and D. A D lane is selected by Q alone.
    if (scale == 1 && (size & 1))
        return false;
    if (scale == 2) {
        if (size > 1 || (size == 1 && s))
            return false;
        scale += size;
    }
    op->kind = SIMD_LANE;
    op->bytes_per_reg = 1u << scale;
    op->lane_offset = (q << 3 | s << 2 | size) & ~(op->bytes_per_reg - 1);
    return true;
}

#endif
