// Check full AdvSIMD destinations and FPSR, including register aliases,
// saturation, unused lanes and the original Codex and Node words.
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>

#define IOC 1
#define OFC 4
#define UFC 8
#define IXC 16
#define QC (1u << 27)

static sigjmp_buf env;
static int passed, failed;

static void on_ill(int sig) {
    siglongjmp(env, sig);
}

// Mirror the inputs in v0/v1 and v31/v30 for the two sets of original words.
// A negative expected FPSR denotes a reserved instruction.
#define CHECK(insn, dst, a, b, c, d, lo, hi, flags) do {                          \
    const uint64_t input[] = {a, b, c, d};                                         \
    uint64_t output[2], fpsr;                                                      \
    if (sigsetjmp(env, 1)) {                                                       \
        if ((flags) == -1) {                                                       \
            passed++;                                                              \
        } else {                                                                   \
            printf("FAIL %s: SIGILL\n", insn);                                     \
            failed++;                                                              \
        }                                                                          \
        break;                                                                     \
    }                                                                              \
    __asm__ volatile("ldp q0, q1, [%1]\n\t"                                        \
                     "mov v31.16b, v0.16b\n\t"                                     \
                     "mov v30.16b, v1.16b\n\t"                                     \
                     "msr fpsr, xzr\n\t"                                           \
                     insn "\n\t"                                                   \
                     "str " #dst ", [%2]\n\t"                                      \
                     "mrs %0, fpsr"                                                \
                     : "=r"(fpsr) : "r"(input), "r"(output)                        \
                     : "x9", "v0", "v1", "v30", "v31", "cc", "memory");                  \
    if (fpsr == (uint64_t)(flags) && output[0] == (lo) && output[1] == (hi)) {      \
        passed++;                                                                  \
    } else {                                                                       \
        printf("FAIL %s: %016llx%016llx FPSR=%llx\n", insn,                         \
               (unsigned long long)output[1], (unsigned long long)output[0],        \
               (unsigned long long)fpsr);                                          \
        failed++;                                                                  \
    }                                                                              \
} while (0)

static void check_saturation_and_shifts(void) {
    CHECK("sqabs b0, b1", q0, ~0ULL, ~0ULL, 0x80, 0, 0x7f, 0, QC);
    CHECK("sqneg d0, d0", q0, 0x8000000000000000, ~0ULL, 0, 0, INT64_MAX, 0, QC);
    CHECK("suqadd b0, b1", q0, 0x7e, ~0ULL, 2, 0, 0x7f, 0, QC);
    CHECK("usqadd v0.8b, v1.8b", q0, 1, ~0ULL, 0xfe, 0, 0, 0, QC);

    // Inactive lanes must not set QC.
    CHECK("sqshl v0.8b, v0.8b, #1", q0, 1, 0x7f, 0, 0, 2, 0, 0);
    CHECK("sqshl v0.16b, v0.16b, #1", q0, 1, 0x7f, 0, 0, 2, 0x7f, QC);
    CHECK("uqshl d0, d0, #63", q0, 2, ~0ULL, 0, 0, UINT64_MAX, 0, QC);
    CHECK("sqshlu h0, h1, #0", q0, 1, ~0ULL, 0xffff, 0, 0, 0, QC);
    CHECK("sqrshrun b0, h1, #8", q0, 0, ~0ULL, 0x7fff, 0, 0x80, 0, 0);
    CHECK("sqxtun b0, h1", q0, 1, ~0ULL, 0xffff, 0, 0, 0, QC);
    CHECK("sri d0, d1, #64", q0, 2, ~0ULL, 1, 0, 2, 0, 0);
    CHECK("ursra d0, d1, #64", q0, 2, ~0ULL, ~0ULL, 0, 3, 0, 0);

    CHECK("sqdmull s0, h1, h1", q0, 0, ~0ULL, 0x8000, 0, INT32_MAX, 0, QC);
    CHECK("sqdmull2 v0.4s, v0.8h, v1.8h", q0, 1, 2, 1, 3, 12, 0, 0);
    // Bit 20 selects a lane for H but a register for S.
    CHECK("sqdmlal s0, h1, v1.h[7]", q0, 5, ~0ULL, 2, 3ULL << 48, 17, 0, 0);
    CHECK("sqdmlsl d0, s1, v30.s[3]", q0, 5, ~0ULL, 2, 3ULL << 32, UINT64_MAX - 6, 0, 0);

    CHECK(".inst 0x0f407400", q0, 0, 0, 0, 0, 0, 0, -1); // SQSHL .1d
    CHECK(".inst 0x0ee03800", q0, 0, 0, 0, 0, 0, 0, -1); // SUQADD .1d
    CHECK(".inst 0x5f409400", q0, 0, 0, 0, 0, 0, 0, -1); // SQSHRN to D
    CHECK(".inst 0x5ee14800", q0, 0, 0, 0, 0, 0, 0, -1); // SQXTN to D
    CHECK(".inst 0x5e20d000", q0, 0, 0, 0, 0, 0, 0, -1); // SQDMULL from B
}

static void check_scalar_conversions(void) {
    // Building the divisor in a W/X register lost the sign or wrapped
    // the shift at the register width.
    CHECK("scvtf s0, s1, #31", q0, ~0ULL, ~0ULL, 0x80000000, 0, 0xbf800000, 0, 0);
    CHECK("ucvtf s0, s0, #32", q0, 0x80000000, ~0ULL, 0, 0, 0x3f000000, 0, 0);
    CHECK("scvtf d0, d1, #64", q0, 0, ~0ULL, 1ULL << 63, 0, 0xbfe0000000000000, 0, 0);
    CHECK("fcvtzs s0, s1, #32", q0, 0, 0, 0xbe800000, 0, 0xc0000000, 0, 0);
    CHECK("fcvtzu d0, d0, #64", q0, 0x3fe0000000000000, ~0ULL, 0, 0, 1ULL << 63, 0, 0);

    // Conversion saturates with IOC alone. Multiplying by 2 first also
    // raised overflow and inexact on the largest finite input.
    CHECK("fcvtzs s0, s1, #1", q0, 0, 0, 0x7f7fffff, 0, INT32_MAX, 0, IOC);
    CHECK("fcvtzu d0, d1, #1", q0, 0, 0, 0x7fefffffffffffff, 0, UINT64_MAX, 0, IOC);
    CHECK("fcvtzs x9, d1, #64\n\tfmov d0, x9", q0, 0, 0, 0x7fefffffffffffff, 0, INT64_MAX, 0, IOC);
    CHECK("fcvtzu w9, d1, #32\n\tfmov d0, x9", q0, 0, 0, 0x7fefffffffffffff, 0, UINT32_MAX, 0, IOC);
    CHECK("fcvtzu xzr, d1, #1", q0, 1, 2, 0x7fefffffffffffff, 0, 1, 2, IOC);
    CHECK("scvtf d0, wzr, #32", q0, ~0ULL, ~0ULL, 0, 0, 0, 0, 0);
    // Just above the midpoint between 1.0f and its successor. Going
    // through double rounds to the midpoint and then down to 1.0f.
    CHECK("fmov x9, d1\n\tscvtf s0, x9, #62", q0, 0, 0, 0x4000004000000001, 0, 0x3f800001, 0, IXC);

    CHECK("fmov x9, d1\n\tscvtf s0, x9", q0, 0, 0, 0x4000004000000001, 0, 0x5e800001, 0, IXC);
    CHECK("fmov x9, d1\n\tucvtf s0, x9", q0, 0, 0, 0x8000008000000001, 0, 0x5f000001, 0, IXC);

    CHECK("fcvt s0, h1", q0, 0, ~0ULL, 0xbc00, ~0ULL, 0xbf800000, 0, 0);
    CHECK("fcvt d0, h0", q0, 0x3c00, ~0ULL, 0, 0, 0x3ff0000000000000, 0, 0);
    CHECK("fcvtxn s0, d1", q0, 0, ~0ULL, 0x3ff0000000000001, 0, 0x3f800001, 0, IXC);

    CHECK(".inst 0x1e187c29", q0, 0, 0, 0, 0, 0, 0, -1); // FCVTZS W, S, #33
    CHECK(".inst 0x5f08e420", q0, 0, 0, 0, 0, 0, 0, -1); // SCVTF immh=0001
    CHECK(".inst 0x1e224020", q0, 0, 0, 0, 0, 0, 0, -1); // FCVT S, S
}

static void check_half_conversions(void) {
    // Keep the guest assembler on baseline Armv8. Read back the entire
    // destination, including the discarded upper bits of the input.
    CHECK(".inst 0x1ee04020", q0, ~0ULL, ~0ULL, ~0ULL, 0, 0xffff, 0, 0); // fmov h0, h1
    CHECK(".inst 0x1ee0c020", q0, ~0ULL, ~0ULL, 0xfc01, 0, 0x7c01, 0, 0); // fabs h0, h1
    CHECK(".inst 0x1ee14020", q0, ~0ULL, ~0ULL, 0, 0, 0x8000, 0, 0); // fneg h0, h1
    CHECK(".inst 0x9ee703e0", q0, ~0ULL, ~0ULL, 0, 0, 0, 0, 0); // fmov h0, xzr

#define FROM_H(word, input, result, flags) \
    CHECK(".inst " #word "\n\tfmov d0, x9", q0, 0, 0, input, ~0ULL, result, 0, flags)
    FROM_H(0x9ee60029, 0xffffffff8000fc01, 0xfc01, 0); // fmov x9, h1
    FROM_H(0x1ee00029, 0xffff3e00, 2, IXC);           // fcvtns w9, h1
    FROM_H(0x9ee40029, 0xb800, UINT64_MAX, IXC);      // fcvtas x9, h1
    FROM_H(0x1ee90029, 1, 1, IXC);                   // fcvtpu w9, h1
    FROM_H(0x9ed90029, 0x3800, 1ULL << 63, 0);       // fcvtzu x9, h1, #64
    FROM_H(0x1ed88029, 0xbc00, 0x80000000, IOC);     // fcvtzs w9, h1, #32
#undef FROM_H
    CHECK(".inst 0x9ef8003f", q0, 1, 2, 0x7c01, 0, 1, 2, IOC); // fcvtzs xzr, h1

#define TO_H(word, input, result, flags) \
    CHECK("fmov x9, d1\n\t.inst " #word, q0, ~0ULL, ~0ULL, input, 0, result, 0, flags)
    TO_H(0x1ee70120, 0xffffffff8000fc01, 0xfc01, 0); // fmov h0, w9
    TO_H(0x1ee20120, 0xffffffff, 0xbc00, 0);          // scvtf h0, w9
    TO_H(0x9ee30120, 65520, 0x7c00, OFC | IXC);      // ucvtf h0, x9
    TO_H(0x1ec2a120, 1, 1, 0);                       // scvtf h0, w9, #24
    TO_H(0x9ec20120, UINT64_MAX, 0x8000, UFC | IXC); // scvtf h0, x9, #64
    // One integer above the midpoint. Rounding via D alone would lose the low bit.
    TO_H(0x9ec30120, 0x8010000000000001, 0x3801, IXC); // ucvtf h0, x9, #64
#undef TO_H

    CHECK(".inst 0x5e79dbff", q31, 0xffff, ~0ULL, 0, 0, 0xbc00, 0, 0); // GCC: scvtf h31, h31
    CHECK(".inst 0x7e79d820", q0, ~0ULL, ~0ULL, 65535, 0, 0x7c00, 0, OFC | IXC); // ucvtf h0, h1
    CHECK(".inst 0x5f10e420", q0, ~0ULL, ~0ULL, 0x8000, 0, 0xb800, 0, 0); // scvtf h0, h1, #16
    CHECK(".inst 0x7f1fe420", q0, ~0ULL, ~0ULL, 3, 0, 0x3e00, 0, 0); // ucvtf h0, h1, #1

    // Integer conversion ignores AHP but must preserve it for the next FCVT.
    // FZ16 flushes tiny outputs before rounding and tiny inputs before conversion.
    uint64_t saved;
    __asm__ volatile("mrs %0, fpcr\n\tmsr fpcr, %1" : "=&r"(saved) : "r"((1ULL << 26) | (1ULL << 19)));
    CHECK("fmov x9, d1\n\t.inst 0x9ee30120", q0, 0, 0, 65536, 0, 0x7c00, 0, OFC | IXC);
    CHECK("fcvt h0, d1", q0, 0, 0, 0x40f0000000000000, 0, 0x7c00, 0, 0);
    CHECK("fmov x9, d1\n\t.inst 0x9ec20120", q0, 0, 0, UINT64_MAX, 0, 0x8000, 0, UFC);
    CHECK(".inst 0x1ee90029\n\tfmov d0, x9", q0, 0, 0, 1, 0, 0, 0, 0);
    __asm__ volatile("msr fpcr, %0" : : "r"(saved));

    CHECK(".inst 0x1e660029", q0, 0, 0, 0, 0, 0, 0, -1); // FMOV W, D
    CHECK(".inst 0x9e270120", q0, 0, 0, 0, 0, 0, 0, -1); // FMOV S, X
    CHECK(".inst 0x1ea00029", q0, 0, 0, 0, 0, 0, 0, -1); // FCVTNS type 2
    CHECK(".inst 0x1ed87c29", q0, 0, 0, 0, 0, 0, 0, -1); // FCVTZS W, H, #33
}

static void check_simd_half_conversions(void) {
    // Scalar conversions ignore all but H[0], including signaling NaNs.
    CHECK(".inst 0x5e79a820", q0, ~0ULL, ~0ULL, 0x7c014100, ~0ULL, 2, 0, IXC); // fcvtns
    CHECK(".inst 0x7e79c820", q0, ~0ULL, ~0ULL, 0x4100, 0, 3, 0, IXC); // fcvtau
    CHECK(".inst 0x5e79b820", q0, 0, 0, 0xb800, 0, 0xffff, 0, IXC); // fcvtms
    CHECK(".inst 0x7ef9a820", q0, 0, 0, 1, 0, 1, 0, IXC); // fcvtpu
    CHECK(".inst 0x5f11fffe", q30, 0xbc00, ~0ULL, 0, 0, 0x8000, 0, 0); // GCC: fcvtzs h30, h31, #15

    // Saturation sets IOC, never QC. Preserve an existing QC across narrowing.
    CHECK(".inst 0x5ef9b820", q0, 0, 0, 0x7800, 0, 0x7fff, 0, IOC);
    CHECK("mov x9, #0x8000000\n\tmsr fpsr, x9\n\t.inst 0x0ef9b820", q0, 0, 0,
          0x7c01fbff78003e00, ~0ULL, 0x000080007fff0001, 0, QC | IOC | IXC);
    CHECK(".inst 0x2f10fc20", q0, 0, ~0ULL, 0xbc003c0038003400, ~0ULL, 0x0000ffff80004000, 0, IOC);
    CHECK(".inst 0x4e79a800", q0, 0x4100c1003800b800, 0x3e00be007c00fc00, 0, 0,
          0x0002fffe00000000, 0x0002fffe7fff8000, IOC | IXC); // fcvtns v0.8h, v0.8h

    CHECK(".inst 0x0e79d820", q0, ~0ULL, ~0ULL, 0x8000ffff00010000, ~0ULL, 0xf800bc003c000000, 0, 0);
    CHECK(".inst 0x2e79d820", q0, ~0ULL, ~0ULL, 0x0001000200030004, ~0ULL, 0x3c00400042004400, 0, 0);
    CHECK(".inst 0x4f10e420", q0, ~0ULL, ~0ULL, 0x00020001ffff8000, 0x4000c00000000004,
          0x020001008100b800, 0x3400b40000000400, 0);
    CHECK(".inst 0x0ef8f820", q0, ~0ULL, ~0ULL, 0xfc0180007e03bc00, ~0ULL, 0x7c0100007e033c00, 0, 0);
    CHECK(".inst 0x6ef8f800", q0, 0xfc0180007e03bc00, 0, 0, 0, 0x7c010000fe033c00, 0x8000800080008000, 0);

    uint64_t saved;
    __asm__ volatile("mrs %0, fpcr\n\tmsr fpcr, %1" : "=&r"(saved) : "r"((1ULL << 26) | (1ULL << 19)));
    CHECK(".inst 0x4f10e420", q0, 0, 0, 0x00020001ffff8000, 0x4000c00000000004,
          0x000000008000b800, 0x3400b40000000400, UFC);
    CHECK(".inst 0x2e79d820", q0, 0, 0, 65535, 0, 0x7c00, 0, OFC | IXC);
    CHECK(".inst 0x0ef9a820", q0, 0, 0, 0x7c010001, 0, 0, 0, IOC);
    CHECK("fcvt h0, d1", q0, 0, 0, 0x40f0000000000000, 0, 0x7c00, 0, 0);
    __asm__ volatile("msr fpcr, %0" : : "r"(saved));
}

static void check_half_comparisons(void) {
    // Compare H1 with H0 or zero, then read back the four condition flags.
#define FLAGS(insn, a, b, nzcv, fpsr) \
    CHECK(insn "\n\tmrs x9, nzcv\n\tlsr x9, x9, #28\n\tfmov d0, x9", \
          q0, a, ~0ULL, b, ~0ULL, nzcv, 0, fpsr)
    FLAGS(".inst 0x1ee02020", 0x3c00, 0xbc00, 8, 0); // fcmp h1, h0
    FLAGS(".inst 0x1ee02028", 0, 0x8000, 6, 0);      // fcmp h1, #0.0
    FLAGS(".inst 0x1ee02028", 0, 1, 2, 0);
    FLAGS(".inst 0x1ee02020", 0x7e01, 0, 3, 0);
    FLAGS(".inst 0x1ee02020", 0, 0x7c01, 3, IOC);
    FLAGS(".inst 0x1ee02030", 0x7e01, 0, 3, IOC);    // fcmpe h1, h0
    // FCCMPE supplies its immediate without raising IOC on the untaken path.
    FLAGS("msr nzcv, xzr\n\t.inst 0x1ee00435", 0, 0x7c01, 5, 0);
    FLAGS("cmp xzr, xzr\n\t.inst 0x1ee00435", 0, 0x7e01, 3, IOC);
    FLAGS("msr nzcv, xzr\n\t.inst 0x1ee0f424", 0, 0x3c00, 2, 0); // fccmp nv
    CHECK("cmp xzr, xzr\n\t.inst 0x1ee00c20", q0, 0, ~0ULL, 0x7c01, ~0ULL, 0x7c01, 0, 0);
    CHECK("msr nzcv, xzr\n\t.inst 0x1ee00c20", q0, 0x8000, ~0ULL, 0x7c01, ~0ULL, 0x8000, 0, 0);

    // Inactive lanes must neither raise IOC nor leave true mask bits.
    CHECK(".inst 0x5e402420", q0, 0x7c018000, ~0ULL, 0, ~0ULL, 0xffff, 0, 0);
    CHECK(".inst 0x7ec02c20", q0, 0x3c00, ~0ULL, 0xc000, ~0ULL, 0xffff, 0, 0); // facgt
    CHECK(".inst 0x0e402420", q0, 0x3c00bc007e010000, ~0ULL, 0x3c003c007e018000, 0x7c01,
          0xffff00000000ffff, 0, 0);
    CHECK(".inst 0x0ef8e820", q0, ~0ULL, ~0ULL, 0x800180000000bc00, ~0ULL, 0xffff00000000ffff, 0, 0);
    CHECK(".inst 0x6ef8d820", q0, 0, 0, 0x7e003c0080000000, 0xbc0000018001fc00,
          0x00000000ffffffff, 0xffff0000ffffffff, IOC);
    CHECK(".inst 0x6e402c20", q0, 0x3c00bc0000004000, 0x7c003c00c0004000,
          0xbc003c0080003c00, 0x3c0040004000c000, 0xffffffffffff0000, 0x0000ffffffffffff, 0);

    uint64_t saved;
    __asm__ volatile("mrs %0, fpcr\n\tmsr fpcr, %1" : "=&r"(saved) : "r"((1ULL << 26) | (1ULL << 19)));
    FLAGS(".inst 0x1ee02028", 0, 1, 6, 0);
    FLAGS(".inst 0x1ee02020", 0, 0x7e01, 3, 0);
    CHECK(".inst 0x0ef8d820", q0, 0, 0, 0x0400800100010000, 0, 0x0000ffffffffffff, 0, 0);
    CHECK(".inst 0x1ee0fc20", q0, 0, ~0ULL, 0x8001, ~0ULL, 0x8001, 0, 0); // fcsel nv
    __asm__ volatile("msr fpcr, %0" : : "r"(saved));
#undef FLAGS
    CHECK(".inst 0x1e222021", q0, 0, 0, 0, 0, 0, 0, -1); // reserved FCMP low bits
    CHECK(".inst 0x1e602024", q0, 0, 0, 0, 0, 0, 0, -1);
    CHECK(".inst 0x1ea02020", q0, 0, 0, 0, 0, 0, 0, -1); // reserved type
}

static void check_half_rounding_and_minmax(void) {
    // Ties to even vs ties away. Only FRINTX signals inexact.
    CHECK(".inst 0x1ee44020", q0, ~0ULL, ~0ULL, 0x7c014100, ~0ULL, 0x4000, 0, 0);
    CHECK(".inst 0x1ee64020", q0, 0, 0, 0x4100, 0, 0x4200, 0, 0);
    CHECK(".inst 0x1ee5c020", q0, 0, 0, 0xb800, 0, 0x8000, 0, 0);
    CHECK(".inst 0x1ee74020", q0, 0, 0, 0xbe00, 0, 0xc000, 0, IXC);
    CHECK(".inst 0x1ee7c020", q0, 0, 0, 0xbe00, 0, 0xc000, 0, 0);
    CHECK(".inst 0x0e798820", q0, 0, ~0ULL, 0x41003e00b8003800, 0x7c01, 0x4000400080000000, 0, 0);
    CHECK(".inst 0x6e799800", q0, 0x7c01, 0x3800be00, 0, 0, 0x7e01, 0xc000, IOC | IXC);

    // Signed zero and NaN priority. FMAXNM ignores a quiet NaN but
    // must quiet a signaling one, even with a numeric second operand.
    CHECK(".inst 0x1ee14800", q0, 0x8000, ~0ULL, 0, ~0ULL, 0, 0, 0);
    CHECK(".inst 0x1ee05820", q0, 0, ~0ULL, 0x8000, ~0ULL, 0x8000, 0, 0);
    CHECK(".inst 0x1ee06820", q0, 0x3c00, 0, 0xfe03, 0, 0x3c00, 0, 0);
    CHECK(".inst 0x1ee06820", q0, 0x3c00, 0, 0xfc03, 0, 0xfe03, 0, IOC);
    CHECK(".inst 0x1ee17800", q0, 0x7e01, 0, 0xfc02, 0, 0xfe02, 0, IOC);

    // Adjacent pairs in Vn precede those in Vm, even when Vd aliases Vn.
    const uint64_t low = 0x4400420040003c00, high = 0x4800470046004500; // 1..8
    CHECK(".inst 0x5e30f820", q0, ~0ULL, ~0ULL, 0x7c0140003c00, ~0ULL, 0x4000, 0, 0);
    CHECK(".inst 0x2e413400", q0, low, 0x7c01, high, 0x7c01, 0x4800460044004000, 0, 0);
    CHECK(".inst 0x6ec13400", q0, low, high, 0xc400c200c000bc00, 0xc800c700c600c500,
          0x4700450042003c00, 0xc800c600c400c000, 0);
    CHECK(".inst 0x0e30f820", q0, 0, ~0ULL, low, 0x7c01, 0x4400, 0, 0);
    CHECK(".inst 0x4eb0f820", q0, 0, ~0ULL, high, low, 0x3c00, 0, 0);
    // The first pair produces a quiet NaN; the next pair wins over it.
    CHECK(".inst 0x4e30c820", q0, 0, ~0ULL, 0x470046007c014800, low, 0x4700, 0, IOC);

    // AHP does not apply. FZ16 flushes half inputs before rounding.
    uint64_t saved;
    __asm__ volatile("mrs %0, fpcr\n\tmsr fpcr, %1" : "=&r"(saved) : "r"((1ULL << 26) | (1ULL << 19)));
    CHECK(".inst 0x1ee4c020", q0, 0, 0, 1, 0, 0, 0, 0);
    CHECK(".inst 0x1ee05820", q0, 0, 0, 0x8001, 0, 0x8000, 0, 0);
    CHECK(".inst 0x1ee06820", q0, 0x3c00, 0, 0x7c01, 0, 0x7e01, 0, IOC);
    CHECK("fcvt h0, d1", q0, 0, 0, 0x40f0000000000000, 0, 0x7c00, 0, 0);
    __asm__ volatile("msr fpcr, %0" : : "r"(saved));
}

static void check_indexed_multiply(void) {
    // FMULX defines zero times infinity as signed two, without IOC.
    CHECK("fmulx s0, s0, v30.s[3]", q0, 0, ~0ULL, 0, 0x7f80000000000000, 0x40000000, 0, 0);
    CHECK("fmulx d0, d1, v1.d[1]", q0, 0, ~0ULL, 0, 0xfff0000000000000, 0xc000000000000000, 0, 0);
    CHECK("fmulx v0.2s, v0.2s, v1.s[2]", q0, 0x8000000000000000, ~0ULL, 0, 0x7f800000,
          0xc000000040000000, 0, 0);
    CHECK("fmulx v0.2d, v1.2d, v0.d[1]", q0, 0, 0x7ff0000000000000, 0, 0,
          0x4000000000000000, 0x4000000000000000, 0);
    CHECK(".inst 0x7fe29020", q0, 0, 0, 0, 0, 0, 0, -1); // FMULX D, L=1
    CHECK(".inst 0x2fc29020", q0, 0, 0, 0, 0, 0, 0, -1); // FMULX .1d
}

// Raw encodings keep the guest compiler on the baseline ISA. Expected
// vectors and FPSR were obtained on hardware with DotProd, I8MM and RDM.
static void check_integer_accumulators(void) {
    // SDOT, UDOT (indexed), USDOT, SUDOT (indexed). Vm can alias Vd.
#define DOT(word, lo, hi) CHECK(".inst " #word, q0, 0x0101010101010101, ~0ULL, \
                                0x8080808080808080, 0x0202020202020202, lo, hi, 0)
    DOT(0x0e819420, 0x0102010101020101, 0);
    DOT(0x6fa0e820, 0x0102ff010102ff01, 0x000007f7000007f7);
    DOT(0x4e809c20, 0x0101030101010301, 0xfffffff7fffffff7);
    DOT(0x0f01f800, 0x0101010901010109, 0);

    // SMMLA, UMMLA and USMMLA. Distinct rows and columns check lane order.
    DOT(0x4e80a420, 0x010105010100fd01, 0xffffffef0000000f);
    DOT(0x6e80a420, 0x0104fd0101010501, 0x00000fef0000000f);
    DOT(0x4e80ac20, 0x0100fd0101010501, 0xffffffef0000000f);
#undef DOT

    // SQRDMLAH H: the product alone would saturate, the sum is zero.
    // Check SQRDMLSH S, indexed H/S, and QC from active lanes only.
    CHECK(".inst 0x7e418420", q0, 0x7fff8000, ~0ULL, 0x80008000, ~0ULL, 0, 0, 0);
    CHECK(".inst 0x7e818c20", q0, 0x80000000, 0, 0x80000000, 0, 0x80000000, 0, QC);
    CHECK(".inst 0x2f70d820", q0, 0x40000000, 0x80007fff7fff7fff, 0x80000000c0004000, 0x8000800080008000,
          0x7fff00007fffc000, 0, QC);
    CHECK(".inst 0x6fbef820", q0, 0x1234567812345678, ~0ULL, 0x8000000080000000, 0x40000000c0000000,
          0x5234567852345678, 0xdfffffff1fffffff, 0);
    CHECK(".inst 0x6e418420", q0, 0, 0x7fff000000000000, 0, 0x4000000000000000, 0, 0x7fff000000000000, QC);
    CHECK(".inst 0x2e818c20", q0, 0, 0x8000000080000000, 0x4000000040000000, 0x8000000080000000,
          0xe0000000e0000000, 0, 0);

    CHECK(".inst 0x0e80a420", q0, 0, 0, 0, 0, 0, 0, -1); // SMMLA with Q clear
    CHECK(".inst 0x2e018420", q0, 0, 0, 0, 0, 0, 0, -1); // RDM with byte elements
    CHECK(".inst 0x7fc1d020", q0, 0, 0, 0, 0, 0, 0, -1); // indexed RDM with D elements
}

static void check_fhm(void) {
    // V1 holds half values 1 through 8. FMLAL2 selects H[2:3] or H[4:7].
    const uint64_t lo = 0x4400420040003c00, hi = 0x4800470046004500;
    CHECK(".inst 0x0e21ec20", q0, 0, ~0ULL, lo, hi, 0x408000003f800000, 0, 0);
    CHECK(".inst 0x2e21cc20", q0, 0, ~0ULL, lo, hi, 0x4180000041100000, 0, 0);
    CHECK(".inst 0x4e21ec20", q0, 0, 0, lo, hi, 0x408000003f800000, 0x4180000041100000, 0);
    CHECK(".inst 0x6ea1cc20", q0, 0, 0, lo, hi, 0xc2100000c1c80000, 0xc2800000c2440000, 0);
    CHECK(".inst 0x6fb18820", q0, 0, 0, lo, hi, 0x4240000042200000, 0x4280000042600000, 0); // H[7]
    CHECK(".inst 0x0fb14020", q0, 0, ~0ULL, lo, hi, 0xc1000000c0800000, 0, 0); // H[3]
    // The indexed source aliases the destination. Its upper half is read before clearing.
    CHECK(".inst 0x0fa00820", q0, 0, lo, lo, hi, 0x40c0000040400000, 0, 0);
    CHECK(".inst 0x0e21ec20", q0, 0, 0, 0x7c017c0104000001, ~0ULL, 0x3180000027800000, 0, 0);
    // A signaling half NaN takes priority over a quiet accumulator NaN.
    CHECK(".inst 0x0e21ec20", q0, 0x7fc000017fc00002, 0, 0x7c017c02, 0,
          0x7fc020007fc04000, 0, IOC);
    CHECK(".inst 0x0e62ec20", q0, 0, 0, 0, 0, 0, 0, -1); // reserved size
    CHECK(".inst 0x2fc28020", q0, 0, 0, 0, 0, 0, 0, -1); // reserved indexed size
    CHECK(".inst 0x4f03fe1f", q31, ~0ULL, ~0ULL, 0, 0, // GCC: fmov v31.8h, #1.0
          0x3c003c003c003c00, 0x3c003c003c003c00, 0);
    CHECK(".inst 0x1ea01000", q0, 0, 0, 0, 0, 0, 0, -1); // FMOV type 2
    CHECK(".inst 0x6f00fc00", q0, 0, 0, 0, 0, 0, 0, -1); // FMOV op=1 and o2=1
}

static void check_fcma(void) {
    // The first pair is (1 + 2i, 3 + 4i), the second (5 + 6i, 7 + 8i).
    const uint64_t a = 0x400000003f800000, b = 0x4080000040400000;
    const uint64_t c = 0x40c0000040a00000, d = 0x4100000040e00000;
    CHECK(".inst 0x2e81e400", q0, a, ~0ULL, b, ~0ULL, 0x40a00000c0400000, 0, 0); // fcadd #90
    CHECK(".inst 0x6e81f400", q0, a, c, b, d, 0xbf80000040a00000, 0xbf80000041500000, 0); // #270
    CHECK(".inst 0x6ec1e400", q0, 0x3ff0000000000000, 0x4000000000000000,
          0x4008000000000000, 0x4010000000000000, 0xc008000000000000, 0x4014000000000000, 0);
    CHECK(".inst 0x2e81c400", q0, a, ~0ULL, b, ~0ULL, 0x40c0000040800000, 0, 0); // fcmla #0
    CHECK(".inst 0x2e81cc00", q0, a, ~0ULL, b, ~0ULL, 0x41000000c0e00000, 0, 0); // #90
    CHECK(".inst 0x2e81d400", q0, a, ~0ULL, b, ~0ULL, 0xc0000000c0000000, 0, 0); // #180
    CHECK(".inst 0x2e81dc00", q0, a, ~0ULL, b, ~0ULL, 0xc080000041100000, 0, 0); // #270
    CHECK(".inst 0x6ec1dc00", q0, 0x3ff0000000000000, 0x4000000000000000,
          0x4008000000000000, 0x4010000000000000, 0x4022000000000000, 0xc010000000000000, 0);
    CHECK(".inst 0x6f9e3800", q0, a, c, b, d, 0x41800000c1700000, 0x42400000c22c0000, 0); // v30.s[1]
    CHECK(".inst 0x6f815000", q0, a, c, b, d, 0xc0000000c0000000, 0xc1600000c1200000, 0); // v1.s[0]

    // The imaginary product (1 + 2^-23)(1 - 2^-23) - 1 must round only once.
    CHECK(".inst 0x2e81c420", q0, 0xbf800000bf800000, 0, 0x3f7ffffe3f800001, 0,
          0xa880000034800000, 0, IXC);
    // FCMLA #0 ignores the imaginary part of Vn. FCADD #90 negates it in Vm.
    CHECK(".inst 0x2e80c420", q0, a, ~0ULL, 0x7f80000140400000, ~0ULL, 0x4100000040800000, 0, 0);
    CHECK(".inst 0x2e81e400", q0, a, ~0ULL, 0x7f80000140400000, ~0ULL, 0x40a00000ffc00001, 0, IOC);
    CHECK(".inst 0x2ec2e420", q0, 0, 0, 0, 0, 0, 0, -1); // reserved .1d
    CHECK(".inst 0x2f821020", q0, 0, 0, 0, 0, 0, 0, -1); // indexed .2s
    CHECK(".inst 0x6fa21020", q0, 0, 0, 0, 0, 0, 0, -1); // indexed .4s with L set
}

static void check_frintts(void) {
    // 2147483647.5 fits after truncation, but not after rounding to nearest.
    CHECK(".inst 0x1e684020", q0, ~0ULL, ~0ULL, 0x41dfffffffe00000, ~0ULL,
          0x41dfffffffc00000, 0, IXC); // frint32z d0, d1
    CHECK(".inst 0x1e68c020", q0, ~0ULL, ~0ULL, 0x41dfffffffe00000, ~0ULL,
          0xc1e0000000000000, 0, IOC); // frint32x d0, d1
    CHECK(".inst 0x1e694020", q0, ~0ULL, ~0ULL, 0xbfe0000000000000, ~0ULL,
          0x8000000000000000, 0, IXC); // frint64z d0, d1
    CHECK(".inst 0x1e69c020", q0, ~0ULL, ~0ULL, 0x43e0000000000000, ~0ULL,
          0xc3e0000000000000, 0, IOC); // frint64x d0, d1
    CHECK(".inst 0x1e284000", q0, 0x7f8000013f800000, ~0ULL, 0, 0,
          0x3f800000, 0, 0); // frint32z s0, s0
    CHECK(".inst 0x0e21e820", q0, ~0ULL, ~0ULL, 0x7fc000003fc00000, ~0ULL,
          0xcf0000003f800000, 0, IOC | IXC); // frint32z v0.2s, v1.2s
    CHECK(".inst 0x6e61f820", q0, 0, 0, 0xc3e0000000000000, 0x3ff8000000000000,
          0xc3e0000000000000, 0x4000000000000000, IXC); // frint64x v0.2d, v1.2d
    CHECK(".inst 0x0e61e820", q0, 0, 0, 0, 0, 0, 0, -1); // reserved .1d
}

static void check_fjcvtzs(void) {
    static const struct {
        uint64_t input;
        uint32_t result, nzcv, fpsr;
    } cases[] = {
        {0, 0, 4, 0},
        {0x8000000000000000, 0, 0, 0}, // negative zero
        {0x3ff8000000000000, 1, 0, IXC},
        {0xc1e0000000000000, 0x80000000, 4, 0},
        {0xc1e0000000200000, 0x7fffffff, 0, IOC},
        {0x41f0000000100000, 1, 0, IOC},
        {0x43dfffffffffffff, 0xfffffc00, 0, IOC},
        {0x7ff0000000000000, 0, 0, IOC},
        {0x7ff8000000000000, 0, 0, IOC},
    };
    if (sigsetjmp(env, 1)) {
        printf("FAIL fjcvtzs: SIGILL\n");
        failed++;
        return;
    }
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        uint64_t result, nzcv, fpsr;
        __asm__ volatile("fmov d1, %3\n\t"
                         "msr fpsr, %4\n\t"
                         ".inst 0x1e7e0025\n\t" // fjcvtzs w5, d1
                         "mrs %0, nzcv\n\t"
                         "mrs %1, fpsr\n\t"
                         "mov %2, x5"
                         : "=r"(nzcv), "=r"(fpsr), "=r"(result)
                         : "r"(cases[i].input), "r"((uint64_t)QC)
                         : "x5", "v1", "cc");
        if (result == cases[i].result && nzcv == (cases[i].nzcv << 28) &&
            fpsr == (QC | cases[i].fpsr)) {
            passed++;
        } else {
            printf("FAIL fjcvtzs case %u: x5=%llx NZCV=%llx FPSR=%llx\n", i,
                   (unsigned long long)result, (unsigned long long)nzcv, (unsigned long long)fpsr);
            failed++;
        }
    }
}

int main(void) {
    struct sigaction sa = {.sa_handler = on_ill};
    sigemptyset(&sa.sa_mask);
    sigaction(SIGILL, &sa, NULL);

    check_fhm();
    check_fcma();
    check_frintts();
    check_fjcvtzs();
    check_integer_accumulators();
    check_saturation_and_shifts();
    check_scalar_conversions();
    check_half_conversions();
    check_simd_half_conversions();
    check_half_comparisons();
    check_half_rounding_and_minmax();
    check_indexed_multiply();

    CHECK("fcvtns s0, s1", q0, 0, ~0ULL, 0x40200000, 0, 2, 0, IXC);
    CHECK("fcvtau s0, s1", q0, 0, ~0ULL, 0x40200000, 0, 3, 0, IXC);
    CHECK("fmaxnmp v0.2s, v0.2s, v1.2s", q0, 0x400000003f800000, ~0ULL,
          0x4080000040400000, ~0ULL, 0x4080000040000000, 0, 0);
    CHECK(".inst 0x2e60c400", q0, 0, 0, 0, 0, 0, 0, -1); // FMAXNMP .1d

    // Codex: FCVTZS V0.4S,V0.4S,#13 and V1.4S,V1.4S,#13.
    CHECK(".inst 0x4f33fc00", q0, 0xbfc000003f000000, 0x000000003f800000, 0, 0,
          0xffffd00000001000, 0x0000000000002000, 0);
    CHECK(".inst 0x4f33fc21", q1, 0, 0, 0x7f800000ff800000, 0x7fc0000040000000,
          0x7fffffff80000000, 0x0000000000004000, IOC);
    // The unused lanes contain NaNs. They must not set IOC in a .2s conversion.
    CHECK("fcvtzs v0.2s, v1.2s, #1", q0, ~0ULL, ~0ULL, 0xbfe000003fe00000, ~0ULL,
          0xfffffffd00000003, 0, IXC);
    CHECK("fcvtzu v0.2s, v0.2s, #32", q0, 0x3f0000003e800000, ~0ULL, 0, 0,
          0x8000000040000000, 0, 0);
    CHECK("fcvtzu v1.4s, v0.4s, #1", q1, 0xbf8000003f800000, 0x7f80000040000000, 0, 0,
          2, 0xffffffff00000004, IOC);
    CHECK("fcvtzs v0.2d, v0.2d, #64", q0, 0xbfe0000000000000, 0x3fd0000000000000, 0, 0,
          0x8000000000000000, 0x4000000000000000, 0);
    CHECK("fcvtzu v0.2d, v1.2d, #1", q0, 0, 0, 0x3ffc000000000000, 0x4000000000000000,
          3, 4, IXC);
    CHECK(".inst 0x0f30e400", q0, 0x8000000080008080, ~0ULL, 0, 0, // Codex SCVTF #16
          0xc7000000c6fffeff, 0, 0);
    CHECK("ucvtf v0.2d, v0.2d, #64", q0, 0x8000000000000000, 0, 0, 0,
          0x3fe0000000000000, 0, 0);

    // Node: FCMEQ S31,S30,S31, FCMGE/FCMGT S31,S31,S30 and FCMGT D31,D31,D30.
    CHECK(".inst 0x5e3fe7df", q31, 0xffffffff80000000, ~0ULL, 0, 0, UINT32_MAX, 0, 0);
    CHECK(".inst 0x7e3ee7ff", q31, 0x3f800000, ~0ULL, 0x3f800000, 0, UINT32_MAX, 0, 0);
    CHECK(".inst 0x7ebee7ff", q31, 0x3f800000, ~0ULL, 0x3f800000, 0, 0, 0, 0);
    CHECK(".inst 0x7efee7ff", q31, 0x3ff0000000000000, ~0ULL, 0, 0, UINT64_MAX, 0, 0);
    CHECK("fcmeq d0, d0, d1", q0, 0x7ff8000000000000, ~0ULL, 0, 0, 0, 0, 0);
    CHECK("fcmge d1, d0, d1", q1, 0x7ff8000000000000, 0, 0, ~0ULL, 0, 0, IOC);

    CHECK(".inst 0x0f40fc00", q0, 0, 0, 0, 0, 0, 0, -1); // .1d
    CHECK(".inst 0x4f08fc00", q0, 0, 0, 0, 0, 0, 0, -1); // immh=0001
    CHECK(".inst 0x5ea0e400", q0, 0, 0, 0, 0, 0, 0, -1); // U=0, bit 23 set

    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}
