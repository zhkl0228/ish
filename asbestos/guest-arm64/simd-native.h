#ifndef ISH_ARM64_SIMD_NATIVE_H
#define ISH_ARM64_SIMD_NATIVE_H

#include <stdbool.h>
#include <stdint.h>

// VFPExpandImm: the unbiased exponent is the three-bit field with
// its top bit inverted, minus three. The fraction has four bits.
static inline uint64_t fp_imm_bits(uint8_t imm8, unsigned width) {
    unsigned frac = width == 16 ? 10 : width == 32 ? 23 : 52;
    unsigned bias = width == 16 ? 15 : width == 32 ? 127 : 1023;
    unsigned exp = bias - 3 + (((imm8 >> 4) & 7) ^ 4);
    return ((uint64_t)(imm8 >> 7) << (width - 1)) | ((uint64_t)exp << frac) |
           ((uint64_t)(imm8 & 15) << (frac - 4));
}

static inline uint8_t simd_imm8(uint32_t x) {
    return ((x >> 11) & 0xe0) | ((x >> 5) & 31);
}

// FP data processing (one source). Conversion to and from half is part
// of base Armv8.0, even without half-precision arithmetic.
static inline bool fp_one_source_valid(unsigned type, unsigned op) {
    if (type == 3)
        return op == 4 || op == 5; // FCVT S/D, H
    if (type > 1)
        return false;
    return op <= 3 || (op == 4 && type == 1) || (op == 5 && type == 0) || op == 7 ||
           (op >= 8 && op <= 15 && op != 13);
}

// The JIT keeps the size, lane and immediate bits and replaces only the
// register fields. Optional instructions have baseline AdvSIMD gadgets.
enum simd_feature {
    SIMD_BASE = 0,
    SIMD_DOTPROD = 1,
    SIMD_I8MM = 2,
    SIMD_RDM = 4,
    SIMD_FRINTTS = 8,
    SIMD_JSCVT = 16,
    SIMD_FCMA = 32,
    SIMD_FHM = 64,
    SIMD_FP16 = 128,
};
struct simd_native_op {
    void (*gadget)(void);
    uint16_t slot;
    uint8_t rm_mask;  // 0 for two registers, 15 for indexed H, 31 otherwise
    bool reads_rd;
    uint8_t feature;
};

// The scalar and vector forms share the same rounding operations.
// Form 0 is 4H, 1 is 8H, and 2 is a scalar.
static inline struct simd_native_op half_round(unsigned op, unsigned form) {
    extern void gadget_simd_half_round(void);
    return (struct simd_native_op){gadget_simd_half_round, op | (form << 3), 0, false, SIMD_FP16};
}

static inline struct simd_native_op half_minmax(unsigned op, unsigned form, unsigned pair) {
    extern void gadget_simd_half_minmax(void);
    unsigned slot = op | (form << 2) | (pair << 4);
    return (struct simd_native_op){gadget_simd_half_minmax, slot, 31, false, SIMD_FP16};
}

// Half-precision AdvSIMD after excluding scalar Q=0.
static inline struct simd_native_op simd_half_decode(uint32_t x) {
    unsigned q = (x >> 30) & 1;
    unsigned u = (x >> 29) & 1;
    if ((x & 0x9ffffc00) == 0x0ef8f800) {
        extern void gadget_simd_half_sign(void);
        return (struct simd_native_op){gadget_simd_half_sign, q | (u << 1), 0, false, SIMD_FP16};
    }
    // Scalar FP encodes the rounding mode differently from AdvSIMD.
    switch (x & 0xbffffc00) {
        case 0x0e798800: return half_round(0, q); // FRINTN
        case 0x0ef98800: return half_round(1, q); // FRINTP
        case 0x0e799800: return half_round(2, q); // FRINTM
        case 0x0ef99800: return half_round(3, q); // FRINTZ
        case 0x2e798800: return half_round(4, q); // FRINTA
        case 0x2e799800: return half_round(5, q); // FRINTX
        case 0x2ef99800: return half_round(6, q); // FRINTI
    }
    // Operation order: FMAX, FMIN, FMAXNM, FMINNM. U selects pairwise.
    unsigned is_min = (x >> 23) & 1;
    switch (x & 0x9f60fc00) {
        case 0x0e403400: return half_minmax(is_min, q, u);
        case 0x0e400400: return half_minmax(2 | is_min, q, u);
    }
    // Across 4H/8H, or scalar pairwise from 2H.
    unsigned form = (x & (1u << 28)) ? 2 : q;
    unsigned reduction = x & 0xaf7ffc00;
    if (reduction == 0x0e30f800 || reduction == 0x0e30c800) {
        extern void gadget_simd_half_reduce(void);
        unsigned slot = is_min | (reduction == 0x0e30c800 ? 2 : 0) | (form << 2);
        return (struct simd_native_op){gadget_simd_half_reduce, slot, 0, false, SIMD_FP16};
    }
    // Compare slots: operation, register form (4H, 8H, H), zero operand.
#define HALF_CMP(op, mask) do { \
        extern void gadget_simd_half_compare(void); \
        unsigned slot = (op) | (form << 3) | ((mask) ? 0 : 32); \
        return (struct simd_native_op){gadget_simd_half_compare, slot, mask, false, SIMD_FP16}; \
    } while (0)
    switch (x & 0xafe0fc00) {
        case 0x0e402400: HALF_CMP(0, 31); // FCMEQ
        case 0x2e402400: HALF_CMP(1, 31); // FCMGE
        case 0x2ec02400: HALF_CMP(2, 31); // FCMGT
        case 0x2e402c00: HALF_CMP(3, 31); // FACGE
        case 0x2ec02c00: HALF_CMP(4, 31); // FACGT
    }
    switch (x & 0xaffffc00) {
        case 0x0ef8d800: HALF_CMP(0, 0); // FCMEQ
        case 0x2ef8c800: HALF_CMP(1, 0); // FCMGE
        case 0x0ef8c800: HALF_CMP(2, 0); // FCMGT
        case 0x2ef8d800: HALF_CMP(5, 0); // FCMLE
        case 0x0ef8e800: HALF_CMP(6, 0); // FCMLT
    }
#undef HALF_CMP
    unsigned half = x & 0x8ffffc00;
    unsigned fixed = x & 0x8ff0fc00;
    if (half == 0x0e79d800 || fixed == 0x0f10e400) { // SCVTF/UCVTF H, .4H or .8H
        extern void gadget_simd_int16_to_half(void), gadget_simd_int16_to_half_vec(void);
        unsigned fbits = fixed == 0x0f10e400 ? 32 - ((x >> 16) & 31) : 0;
        unsigned slot = fbits | (u << 5);
        if (x & (1u << 28))
            return (struct simd_native_op){gadget_simd_int16_to_half, slot, 0, false, SIMD_FP16};
        return (struct simd_native_op){gadget_simd_int16_to_half_vec, slot | (q << 6), 0, false, SIMD_FP16};
    }
    // FCVT to 16-bit integers. Low four bits select the conversion
    // pair, followed by the register form (4H, 8H, H) and scale.
    unsigned cvt;
    switch (half) {
        case 0x0e79a800: cvt = 0; break; // nearest, ties to even
        case 0x0e79c800: cvt = 2; break; // nearest, ties away
        case 0x0e79b800: cvt = 4; break; // toward -infinity
        case 0x0ef9a800: cvt = 6; break; // toward +infinity
        case 0x0ef9b800: cvt = 8; break; // toward zero
        default:
            if (fixed != 0x0f10fc00)
                return (struct simd_native_op){0};
            cvt = 8 | ((32 - ((x >> 16) & 31)) << 6);
            break;
    }
    extern void gadget_simd_half_to_int16(void);
    return (struct simd_native_op){gadget_simd_half_to_int16, cvt | (form << 4) | u, 0, false, SIMD_FP16};
}

static inline struct simd_native_op simd_native_decode(uint32_t x) {
    const struct simd_native_op none = {0};
    // FMOV, FABS and FNEG on raw half bits.
    if ((x & 0xffe07c00) == 0x1ee04000 && ((x >> 15) & 63) <= 2) {
        extern void gadget_simd_half_bits(void);
        return (struct simd_native_op){gadget_simd_half_bits, (x >> 15) & 63, 0, false, SIMD_FP16};
    }
    if ((x & 0xfffc7c00) == 0x1ee44000) {
        unsigned op = (x >> 15) & 7;
        if (op == 5) return none; // reserved between FRINTA and FRINTX
        return half_round(op > 5 ? op - 1 : op, 2);
    }
    if ((x & 0xffe0cc00) == 0x1ee04800)
        return half_minmax((x >> 12) & 3, 2, 0);

    // FRINT32Z/X and FRINT64Z/X. Slot bits: current rounding (X),
    // 64-bit range, double precision, scalar, full vector.
    if ((x & 0xffbe7c00) == 0x1e284000 || (x & 0x9fbfec00) == 0x0e21e800) {
        extern void gadget_simd_frintts(void);
        unsigned d = (x >> 22) & 1, q = (x >> 30) & 1;
        unsigned slot;
        if (x & (1u << 28)) {
            slot = 8 | ((x >> 15) & 3);
        } else {
            if (d && !q) return none;
            slot = (q << 4) | ((x >> 11) & 2) | ((x >> 29) & 1);
        }
        return (struct simd_native_op){gadget_simd_frintts, slot | (d << 2), 0, false, SIMD_FRINTTS};
    }

    // AdvSIMD vector (0 Q U 0111x) or scalar (0 1 U 1111x).
    if ((x & 0x8e000000) != 0x0e000000 || (x & 0x50000000) == 0x10000000)
        return none;

    struct simd_native_op half = simd_half_decode(x);
    if (half.gadget)
        return half;

#define SIMD_OP(name, index, mask, accum) do { \
        extern void gadget_simd_##name(void); \
        return (struct simd_native_op){gadget_simd_##name, index, mask, accum, SIMD_BASE}; \
    } while (0)

    unsigned size = (x >> 22) & 3, q = (x >> 30) & 1;
    // FCMA: S/D vectors, or a complex pair from a 4S vector.
    // Slot bits: rotation in quarter turns, Q, D, add, indexed, pair.
    bool fcadd = (x & 0xbfa0ec00) == 0x2e80e400;
    bool fcmla = (x & 0xbfa0e400) == 0x2e80c400;
    bool pair = (x & 0xffe09400) == 0x6f801000;
    if (fcadd || fcmla || pair) {
        if (size == 3 && !q) return none;
        extern void gadget_simd_fcma(void);
        unsigned rot = (x >> (pair ? 13 : 11)) & 3;
        unsigned slot = rot | (q << 2) | ((size & 1) << 3);
        if (fcadd) slot |= 16 | 1; // only 90 and 270 degrees
        if (pair) slot |= 32 | (((x >> 11) & 1) << 6);
        return (struct simd_native_op){gadget_simd_fcma, slot, 31, !fcadd, SIMD_FCMA};
    }

    // Accumulator slot: 0 for a D vector, 1 for Q, 2 for a scalar.
    // An indexed source adds (lane + 1) << 2. Zero uses the whole source.
#define SIMD_ACC(name, form, mask, ext) do { \
        extern void gadget_simd_##name(void); \
        return (struct simd_native_op){gadget_simd_##name, form, mask, true, ext}; \
    } while (0)
    switch (x & 0xbfe0fc00) {
        case 0x0e809400: SIMD_ACC(sdot, q, 31, SIMD_DOTPROD);
        case 0x2e809400: SIMD_ACC(udot, q, 31, SIMD_DOTPROD);
        case 0x0e809c00: SIMD_ACC(usdot, q, 31, SIMD_I8MM);
    }
    switch (x & 0xffe0fc00) {
        case 0x4e80a400: SIMD_ACC(smmla, q, 31, SIMD_I8MM);
        case 0x6e80a400: SIMD_ACC(ummla, q, 31, SIMD_I8MM);
        case 0x4e80ac00: SIMD_ACC(usmmla, q, 31, SIMD_I8MM);
    }
    unsigned word = ((x >> 10) & 2) | ((x >> 21) & 1);
    unsigned indexed = q + 4 * (word + 1);
    switch (x & 0xbfc0f400) {
        case 0x0f80e000: SIMD_ACC(sdot, indexed, 31, SIMD_DOTPROD);
        case 0x2f80e000: SIMD_ACC(udot, indexed, 31, SIMD_DOTPROD);
        case 0x0f80f000: SIMD_ACC(usdot, indexed, 31, SIMD_I8MM);
        case 0x0f00f000: SIMD_ACC(sudot, indexed, 31, SIMD_I8MM);
    }

    // FMLAL/FMLSL and their upper-half forms. Bit 20 is part of
    // the lane for indexed operands, restricting Vm to V0..V15.
    unsigned vec = x & 0xbf60fc00, elem = x & 0xbfc0b400;
    bool fhm_indexed = elem == 0x0f800000 || elem == 0x2f808000;
    if (vec == 0x0e20ec00 || vec == 0x2e20cc00 || fhm_indexed) {
        unsigned form = q | ((x >> 28) & 2);
        unsigned mask = 31;
        if (fhm_indexed) {
            unsigned lane = 2 * word + ((x >> 20) & 1);
            form += 4 * (lane + 1);
            mask = 15;
        }
        if ((x >> (fhm_indexed ? 14 : 23)) & 1)
            SIMD_ACC(fmlsl, form, mask, SIMD_FHM);
        SIMD_ACC(fmlal, form, mask, SIMD_FHM);
    }

    // RDM: H or S, scalar or vector. In an indexed H instruction bit 20
    // belongs to the lane, so only the low sixteen registers are sources.
    bool rdm = (x & 0xaf20f400) == 0x2e008400;
    bool rdm_indexed = (x & 0xaf00d400) == 0x2f00d000;
    if ((size == 1 || size == 2) && (rdm || rdm_indexed)) {
        unsigned form = (x & (1u << 28)) ? 2 : q;
        unsigned mask = 31;
        bool sub = (x >> (rdm_indexed ? 13 : 11)) & 1;
        if (rdm_indexed) {
            unsigned lane = word;
            if (size == 1) {
                lane = 2 * word + ((x >> 20) & 1);
                mask = 15;
            }
            form += 4 * (lane + 1);
        }
        if (size == 1) {
            if (sub) SIMD_ACC(sqrdmlsh_h, form, mask, SIMD_RDM);
            SIMD_ACC(sqrdmlah_h, form, mask, SIMD_RDM);
        }
        if (sub) SIMD_ACC(sqrdmlsh_s, form, mask, SIMD_RDM);
        SIMD_ACC(sqrdmlah_s, form, mask, SIMD_RDM);
    }
#undef SIMD_ACC

    // Scalar two-register miscellaneous. Narrowing has no D destination.
    switch (x & 0xff3ffc00) {
        case 0x5e207800: SIMD_OP(sqabs, size, 0, false);
        case 0x7e207800: SIMD_OP(sqneg, size, 0, false);
        case 0x5e203800: SIMD_OP(suqadd, size, 0, true);
        case 0x7e203800: SIMD_OP(usqadd, size, 0, true);
    }
    if (size < 3) {
        switch (x & 0xff3ffc00) {
            case 0x5e214800: SIMD_OP(sqxtn, size, 0, false);
            case 0x7e214800: SIMD_OP(uqxtn, size, 0, false);
            case 0x7e212800: SIMD_OP(sqxtun, size, 0, false);
        }
    }

    // Integer estimates use S elements. Mixed saturating adds have no .1d.
    switch (x & 0xbffffc00) {
        case 0x0ea1c800: SIMD_OP(urecpe, q, 0, false);
        case 0x2ea1c800: SIMD_OP(ursqrte, q, 0, false);
    }
    if (q || size != 3) {
        switch (x & 0xbf3ffc00) {
            case 0x0e203800: SIMD_OP(suqadd_vec, 3 * q + size, 0, true);
            case 0x2e203800: SIMD_OP(usqadd_vec, 3 * q + size, 0, true);
        }
    }

    if ((x & 0xfffffc00) == 0x7e616800)
        SIMD_OP(fcvtxn, 0, 0, false);

    // Scalar FP: bit 22 selects S or D.
    unsigned sz = size & 1;
    switch (x & 0xffbffc00) {
        case 0x5ea1d800: SIMD_OP(frecpe, sz, 0, false);
        case 0x7ea1d800: SIMD_OP(frsqrte, sz, 0, false);
        case 0x5ea1f800: SIMD_OP(frecpx, sz, 0, false);
        case 0x5e21a800: SIMD_OP(fcvtns, sz, 0, false);
        case 0x7e21a800: SIMD_OP(fcvtnu, sz, 0, false);
        case 0x5e21c800: SIMD_OP(fcvtas, sz, 0, false);
        case 0x7e21c800: SIMD_OP(fcvtau, sz, 0, false);
        case 0x5ea1a800: SIMD_OP(fcvtps, sz, 0, false);
        case 0x7ea1a800: SIMD_OP(fcvtpu, sz, 0, false);
        case 0x5e21b800: SIMD_OP(fcvtms, sz, 0, false);
        case 0x7e21b800: SIMD_OP(fcvtmu, sz, 0, false);
    }
    switch (x & 0xffa0fc00) {
        case 0x5e20dc00: SIMD_OP(fmulx, sz, 31, false);
        case 0x5e20fc00: SIMD_OP(frecps, sz, 31, false);
        case 0x5ea0fc00: SIMD_OP(frsqrts, sz, 31, false);
        case 0x7e20ec00: SIMD_OP(facge, sz, 31, false);
        case 0x7ea0ec00: SIMD_OP(facgt, sz, 31, false);
    }
    if (q || !sz) {
        switch (x & 0xbfa0fc00) {
            case 0x2e20c400: SIMD_OP(fmaxnmp, q + sz, 31, false);
            case 0x2ea0c400: SIMD_OP(fminnmp, q + sz, 31, false);
        }
    }

    switch (x & 0xff20fc00) {
        case 0x5e204c00: SIMD_OP(sqshl, size, 31, false);
        case 0x7e204c00: SIMD_OP(uqshl, size, 31, false);
        case 0x5e205c00: SIMD_OP(sqrshl, size, 31, false);
        case 0x7e205c00: SIMD_OP(uqrshl, size, 31, false);
    }
    switch (x & 0xffe0fc00) {
        case 0x5ee08c00: SIMD_OP(cmtst, 0, 31, false);
        case 0x5ee05400: SIMD_OP(srshl, 0, 31, false);
        case 0x7ee05400: SIMD_OP(urshl, 0, 31, false);
    }

    if (size == 1 || size == 2) {
        // Signed doubling multiply: H or S. For the long vector forms
        // Q selects the lower or upper half of both inputs.
        switch (x & 0xff20fc00) {
            case 0x5e20b400: SIMD_OP(sqdmulh, size - 1, 31, false);
            case 0x7e20b400: SIMD_OP(sqrdmulh, size - 1, 31, false);
            case 0x5e20d000: SIMD_OP(sqdmull, size - 1, 31, false);
            case 0x5e209000: SIMD_OP(sqdmlal, size - 1, 31, true);
            case 0x5e20b000: SIMD_OP(sqdmlsl, size - 1, 31, true);
        }
        unsigned variant = 2 * q + size - 1;
        switch (x & 0xbf20fc00) {
            case 0x0e20d000: SIMD_OP(sqdmull_vec, variant, 31, false);
            case 0x0e209000: SIMD_OP(sqdmlal_vec, variant, 31, true);
            case 0x0e20b000: SIMD_OP(sqdmlsl_vec, variant, 31, true);
        }
        // Indexed scalar: H:L:M selects one of eight halfwords. For a
        // word M belongs to Rm instead, and the four word slots follow.
        unsigned h = (x >> 11) & 1;
        unsigned lane = size == 1 ? (h << 2) | ((x >> 20) & 3)
                                  : 8 | (h << 1) | ((x >> 21) & 1);
        unsigned mask = size == 1 ? 15 : 31;
        switch (x & 0xff00f400) {
            case 0x5f00c000: SIMD_OP(sqdmulh_elem, lane, mask, false);
            case 0x5f00d000: SIMD_OP(sqrdmulh_elem, lane, mask, false);
            case 0x5f00b000: SIMD_OP(sqdmull_elem, lane, mask, false);
            case 0x5f003000: SIMD_OP(sqdmlal_elem, lane, mask, true);
            case 0x5f007000: SIMD_OP(sqdmlsl_elem, lane, mask, true);
        }
    }

    // immh:immb encodes both element width and shift. immh=0 belongs
    // to modified immediates. Only D has non-saturating scalar shifts.
    unsigned imm = (x >> 16) & 127;
    if (imm < 8)
        return none;
    if ((x & 0xdf800400) == 0x5f000400) {
        if (imm < 64) {
            switch (x & 0xff80fc00) {
                case 0x5f009400: SIMD_OP(sqshrn, imm - 8, 0, false);
                case 0x7f009400: SIMD_OP(uqshrn, imm - 8, 0, false);
                case 0x7f008400: SIMD_OP(sqshrun, imm - 8, 0, false);
                case 0x5f009c00: SIMD_OP(sqrshrn, imm - 8, 0, false);
                case 0x7f009c00: SIMD_OP(uqrshrn, imm - 8, 0, false);
                case 0x7f008c00: SIMD_OP(sqrshrun, imm - 8, 0, false);
            }
        } else {
            switch (x & 0xff80fc00) {
                case 0x5f002400: SIMD_OP(srshr, imm - 64, 0, false);
                case 0x7f002400: SIMD_OP(urshr, imm - 64, 0, false);
                case 0x5f003400: SIMD_OP(srsra, imm - 64, 0, true);
                case 0x7f003400: SIMD_OP(ursra, imm - 64, 0, true);
                case 0x7f004400: SIMD_OP(sri, imm - 64, 0, true);
                case 0x7f005400: SIMD_OP(sli, imm - 64, 0, true);
            }
        }
    }
    // Saturating immediate shifts: 56 short vector, 120 full vector
    // and 120 scalar encodings per operation. No .1d vector form.
    if (!q && imm >= 64)
        return none;
    unsigned slot = (imm - 8) + ((x & (1u << 28)) ? 176 : q ? 56 : 0);
    switch (x & 0xaf80fc00) {
        case 0x0f007400: SIMD_OP(sqshl_imm, slot, 0, false);
        case 0x2f007400: SIMD_OP(uqshl_imm, slot, 0, false);
        case 0x2f006400: SIMD_OP(sqshlu_imm, slot, 0, false);
    }
    return none;
#undef SIMD_OP
}

#endif
