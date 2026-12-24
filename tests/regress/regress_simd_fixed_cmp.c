// Vector fixed-point conversion and scalar comparisons previously raised SIGILL
// in the ARM64 guest. Check the full destination and FPSR, including aliases
// in the original Codex and Node words.
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>

#define IOC 1
#define IXC 16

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
                     : "v0", "v1", "v30", "v31", "memory");                        \
    if (fpsr == (uint64_t)(flags) && output[0] == (lo) && output[1] == (hi)) {      \
        passed++;                                                                  \
    } else {                                                                       \
        printf("FAIL %s: %016llx%016llx FPSR=%llx\n", insn,                         \
               (unsigned long long)output[1], (unsigned long long)output[0],        \
               (unsigned long long)fpsr);                                          \
        failed++;                                                                  \
    }                                                                              \
} while (0)

int main(void) {
    struct sigaction sa = {.sa_handler = on_ill};
    sigemptyset(&sa.sa_mask);
    sigaction(SIGILL, &sa, NULL);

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
