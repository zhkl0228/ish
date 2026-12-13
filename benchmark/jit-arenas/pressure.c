// Linux/arm64 guest. Generate pairs of functions in groups. Run all the
// callees first, so newly compiled callers link backwards across arenas.
// Revisiting a group checks that previously linked sites survive address
// reuse and that an evicted target can be translated and linked again.
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

enum { WORDS = 32, PAIRS = 8192 };
typedef uint32_t block[WORDS];
typedef uint64_t (*function)(uint64_t, const uint64_t *);
static block *code;
static unsigned groups, threads, rewrite;
static unsigned repeats[2] = {1, 1};
static pthread_barrier_t checkpoint;

static void stats(void) {
    FILE *f = fopen("/proc/ish/jit", "r");
    if (!f) {
        perror("/proc/ish/jit");
        exit(1);
    }
    char line[1024];
    while (fgets(line, sizeof(line), f))
        fputs(line, stdout);
    fclose(f);
}

static void generate(void) {
    size_t size = (size_t) groups * PAIRS * 2 * sizeof(block);
    code = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (code == MAP_FAILED) {
        perror("mmap");
        exit(1);
    }
    for (unsigned n = 0; n < groups * PAIRS * 2; n++) {
        uint32_t *p = code[n];
        for (int i = 0; i < WORDS - 2; i += 2) {
            p[i] = 0xf9400022; // ldr x2, [x1]
            p[i + 1] = 0x8b020000; // add x0, x0, x2
        }
        p[WORDS - 2] = 0x91000000 | ((n * 37 + n / PAIRS) & 4095) << 10; // add x0, x0, #imm
        p[WORDS - 1] = n / PAIRS % 2 == 0 ? 0xd65f03c0 : // ret
                0x14000000 | ((-(PAIRS * WORDS + WORDS - 1)) & 0x3ffffff); // b callee
    }
    if (mprotect(code, size, PROT_READ | PROT_EXEC) != 0) {
        perror("mprotect");
        exit(1);
    }
}

// With the other workers at the barrier, change the callees in the newest
// group. Leave their callers untouched, including any direct branches.
static void rewrite_callees(void) {
    block *page = code + (groups - 1) * PAIRS * 2;
    size_t size = PAIRS * sizeof(block);
    if (mprotect(page, size, PROT_READ | PROT_WRITE) != 0) {
        perror("mprotect writable");
        exit(1);
    }
    for (unsigned i = 0; i < PAIRS; i++)
        page[i][1] = 0x8b1f0000; // add x0, x0, xzr
    if (mprotect(page, size, PROT_READ | PROT_EXEC) != 0) {
        perror("mprotect executable");
        exit(1);
    }
}

static void *run(void *arg) {
    unsigned id = (uintptr_t) arg;
    for (unsigned pass = 0; pass < 2; pass++) {
        if (pass) {
            // Snapshot the translation counters before any worker revisits code.
            pthread_barrier_wait(&checkpoint);
            if (id == 0) {
                puts("FIRST PASS");
                stats();
                if (rewrite)
                    rewrite_callees();
            }
            pthread_barrier_wait(&checkpoint);
        }
        for (unsigned g = id; g < groups; g += threads) {
            unsigned group = pass ? groups - 1 - g : g;
            unsigned start = group * PAIRS * 2;
            for (unsigned n = start; n < start + PAIRS * 2; n++) {
                // Give the kernel a scheduling point before filling even a small arena.
                if (n % 64 == 0)
                    getpid();
                uint64_t value = 1 + pass + n;
                uint64_t want = n + 15 * value + ((n * 37 + n / PAIRS) & 4095);
                if (n >= start + PAIRS) {
                    unsigned target = n - PAIRS;
                    want += 15 * value + ((target * 37 + target / PAIRS) & 4095);
                }
                if (pass && rewrite && group == groups - 1)
                    want -= value;
                for (unsigned visit = 0; visit < repeats[pass]; visit++) {
                    uint64_t got = ((function) code[n])(n, &value);
                    if (got != want) {
                        fprintf(stderr, "pass %u function %u visit %u: expected %llu, got %llu\n",
                                pass, n, visit, (unsigned long long) want, (unsigned long long) got);
                        exit(1);
                    }
                }
            }
        }
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 3 && argc != 4 && argc != 6) {
        fprintf(stderr, "usage: pressure GROUPS THREADS [REWRITE [FIRST SECOND]]\n");
        return 2;
    }
    groups = atoi(argv[1]);
    threads = atoi(argv[2]);
    rewrite = argc >= 4 && atoi(argv[3]);
    if (argc == 6) {
        repeats[0] = atoi(argv[4]);
        repeats[1] = atoi(argv[5]);
    }
    if (!groups || groups > 128 || !threads || threads > groups || !repeats[0] || !repeats[1])
        return 2;
    if (pthread_barrier_init(&checkpoint, NULL, threads))
        return 1;
    generate();
    pthread_t workers[128];
    for (unsigned i = 1; i < threads; i++)
        if (pthread_create(&workers[i], NULL, run, (void *) (uintptr_t) i))
            return 1;
    run(NULL);
    for (unsigned i = 1; i < threads; i++)
        if (pthread_join(workers[i], NULL))
            return 1;

    unsigned long long calls = groups * PAIRS * 2ULL * (repeats[0] + (unsigned long long) repeats[1]);
    printf("checked %llu calls with %u workers\n", calls, threads);
    stats();
    return 0;
}
