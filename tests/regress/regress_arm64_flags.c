// FlagM/FlagM2, NZCV and the exclusive monitor. Use raw instructions so
// that the guest compiler does not need to target a newer architecture.
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>

static unsigned passed, failed;

static void check(const char *name, unsigned initial, uint64_t value,
                  uint64_t actual, unsigned expected) {
    uint64_t want = (uint64_t) expected << 28;
    if (actual == want) {
        passed++;
    } else if (failed++ < 10) {
        printf("FAIL %s NZCV=%x input=%" PRIx64 " got=%" PRIx64 " want=%" PRIx64 "\n",
                name, initial, value, actual, want);
    }
}

#define CHECK(name, instruction, flags, input, expected) do { \
    uint64_t got, source = (input); \
    uint64_t nzcv = ((uint64_t) (flags) << 28) | UINT64_C(0xffffffff0fffffff); \
    __asm__ volatile("msr nzcv, %1\n mov x1, %2\n " instruction "\n mrs %0, nzcv" \
                     : "=r"(got) : "r"(nzcv), "r"(source) : "x1", "cc"); \
    check(name, flags, source, got, expected); \
} while (0)

static void test_flags(void) {
    static const unsigned axflag[] = {0, 4, 2, 4, 4, 4, 6, 4};
    static const unsigned xaflag[] = {8, 8, 2, 2, 3, 3, 6, 6};
    uint64_t x = UINT64_C(0x8000000000050003);
    for (unsigned f = 0; f < 16; f++) {
        CHECK("NZCV", "", f, 0, f);
        CHECK("MSR XZR", "msr nzcv, xzr", f, 0, 0);
        CHECK("CFINV", ".inst 0xd500401f", f, 0, f ^ 2);
        CHECK("AXFLAG", ".inst 0xd500405f", f, 0, axflag[f & 7]);
        CHECK("XAFLAG", ".inst 0xd500403f", f, 0, xaflag[f & 7]);
        CHECK("RMIF #16,#5", ".inst 0xba080425", f, x, (f & 10) | 5);
        CHECK("RMIF #63,#15", ".inst 0xba1f842f", f, x, 7);
        CHECK("RMIF XZR", ".inst 0xba0007ef", f, x, 0);
        CHECK("SETF8 WZR", ".inst 0x3a000bed", f, x, (f & 2) | 4);
    }

    // Exhaust the narrow result and its extra sign bit for both carry inputs.
    for (unsigned bits = 8; bits <= 16; bits += 8) {
        unsigned limit = 1u << bits;
        for (unsigned v = 0; v < 2 * limit; v++) {
            unsigned result = v % limit;
            unsigned n = result >= limit / 2;
            unsigned z = result == 0;
            unsigned overflow = n ^ (v >= limit);
            for (unsigned f = 0; f <= 2; f += 2) {
                unsigned want = (n << 3) | (z << 2) | f | overflow;
                if (bits == 8)
                    CHECK("SETF8", ".inst 0x3a00082d", f, v, want);
                else
                    CHECK("SETF16", ".inst 0x3a00482d", f, v, want);
            }
        }
    }
}

static void test_clrex(void) {
    for (unsigned i = 0; i < 128; i++) {
        _Alignas(16) uint64_t data[] = {1, 2};
        unsigned single, pair;
        __asm__ volatile("ldxr x3, [%1]\n clrex\n stxr %w0, %2, [%1]"
                         : "=&r"(single) : "r"(data), "r"(3ULL) : "x3", "memory");
        __asm__ volatile("ldaxp x3, x4, [%1]\n clrex #0\n stlxp %w0, %2, %3, [%1]"
                         : "=&r"(pair) : "r"(data), "r"(4ULL), "r"(5ULL)
                         : "x3", "x4", "memory");
        if (single == 1 && pair == 1 && data[0] == 1 && data[1] == 2) {
            passed++;
        } else if (failed++ < 10) {
            printf("FAIL CLREX stxr=%u stlxp=%u memory=%" PRIu64 ",%" PRIu64 "\n",
                    single, pair, data[0], data[1]);
        }
    }
}

// CSSC leaves NZCV unchanged, even when lowered to CMP and CSEL.
// Read all 64 bits of X0 to catch W writes that leave stale high bits.
#define CSSC(word, a, b, expected) do { \
    uint64_t result, flags, want = (expected); \
    __asm__ volatile("mov x0, #-1\n mov x1, %2\n mov x2, %3\n msr nzcv, %4\n" \
                     ".inst " #word "\n mrs %0, nzcv\n mov %1, x0" \
                     : "=r"(flags), "=r"(result) \
                     : "r"((uint64_t)(a)), "r"((uint64_t)(b)), "r"((uint64_t)f << 28) \
                     : "x0", "x1", "x2", "cc"); \
    check(#word, f, (a), flags, f); \
    if (result == want) passed++; \
    else if (failed++ < 10) \
        printf("FAIL CSSC " #word " got=%" PRIx64 " want=%" PRIx64 "\n", result, want); \
} while (0)

static void test_cssc(void) {
    for (unsigned f = 0; f < 16; f++) {
        CSSC(0x5ac01820, 1ULL << 40, 0, 32);           // ctz w0, w1
        CSSC(0xdac01820, 1ULL << 40, 0, 40);           // ctz x0, x1
        CSSC(0xdac01be0, 0, 0, 64);                   // ctz x0, xzr
        CSSC(0x5ac01c20, UINT64_MAX, 0, 32);          // cnt w0, w1
        CSSC(0xdac01c20, UINT64_MAX, 0, 64);          // cnt x0, x1
        CSSC(0x5ac02020, INT32_MIN, 0, 1ULL << 31);   // abs w0, w1
        CSSC(0xdac02020, INT64_MIN, 0, 1ULL << 63);   // abs x0, x1
        CSSC(0xdac02020, -15, 0, 15);
        CSSC(0x1ac26020, -1, 2, 2);                   // smax w0, w1, w2
        CSSC(0x9ac26420, -1, 2, UINT64_MAX);          // umax x0, x1, x2
        CSSC(0x9ac26820, -2, 1, UINT64_MAX - 1);      // smin x0, x1, x2
        CSSC(0x1ac26c20, -1, 2, 2);                   // umin w0, w1, w2
        CSSC(0x91c20020, -129, 0, -128);              // smax x0, x1, #-128
        CSSC(0x11cbfc20, 0, 0, UINT32_MAX);           // smin w0, w1, #-1
        CSSC(0x11c7fc20, 1, 0, 255);                  // umax w0, w1, #255
        CSSC(0x91ce0020, -1, 0, 128);                 // umin x0, x1, #128
        CSSC(0x9ac16be0, 1, 0, 0);                    // smin x0, xzr, x1
        CSSC(0x9adf6c20, 1, 0, 0);                    // umin x0, x1, xzr
    }
}

int main(void) {
    test_cssc();
    test_flags();
    test_clrex();
    printf("%u passed, %u failed\n", passed, failed);
    return failed != 0;
}
