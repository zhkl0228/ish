// Regression test: mincore answers as Linux's: ENOMEM where a page of the
// range is not mapped, EINVAL off a page, and a page touched is in memory.
//
// iSH's said every page of every range was in memory. gnulib's stack probing
// (c-stack, which GNU grep uses) walks page by page until mincore fails: on
// the phone a grep spun at 99% CPU for 35 minutes in mincore of
// 0x1992f45bfe000, past the end of the address space (2026-11-30).
//
// Build: aarch64-linux-musl-gcc -static -O0 -o regress_mincore regress_mincore.c

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static int passed, failed;
static char detail[200];

static void check(const char *name, int ok) {
    if (ok) {
        passed++;
        printf("PASS %s\n", name);
    } else {
        failed++;
        printf("FAIL %s: %s\n", name, detail);
    }
    fflush(stdout);
}

int main(void) {
    long page = sysconf(_SC_PAGESIZE);
    // a byte for each page of the largest range asked of (4MB), which a
    // mincore that answered every range would write
    unsigned char vec[1024];

    char *p = mmap(NULL, 4 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    p[0] = 1;
    memset(vec, 0xff, sizeof(vec));
    int r = mincore(p, page, vec);
    snprintf(detail, sizeof(detail), "returned %d (errno %d), vec[0] %#x", r, r ? errno : 0, vec[0]);
    check("a page touched: in memory", r == 0 && (vec[0] & 1) == 1);

    errno = 0;
    r = mincore(p + 1, page, vec);
    snprintf(detail, sizeof(detail), "returned %d, errno %d", r, errno);
    check("an address off a page: EINVAL", r == -1 && errno == EINVAL);

    munmap(p + 2 * page, 2 * page);
    errno = 0;
    r = mincore(p + 2 * page, page, vec);
    snprintf(detail, sizeof(detail), "returned %d, errno %d", r, errno);
    check("a page unmapped: ENOMEM", r == -1 && errno == ENOMEM);

    errno = 0;
    r = mincore(p, 3 * page, vec);
    snprintf(detail, sizeof(detail), "returned %d, errno %d", r, errno);
    check("a range part unmapped: ENOMEM", r == -1 && errno == ENOMEM);

    errno = 0;
    r = mincore((void *) 0x1992f45bfe000ull, 0x400000, vec);
    snprintf(detail, sizeof(detail), "returned %d, errno %d", r, errno);
    check("past the address space: ENOMEM", r == -1 && errno == ENOMEM);

    // From the stack's page up, page by page, as gnulib probes it: it ends
    uintptr_t at = ((uintptr_t) &r) & ~(uintptr_t) (page - 1);
    long steps = 0;
    while (steps < 1000000 && mincore((void *) at, page, vec) == 0) {
        at += page;
        steps++;
    }
    snprintf(detail, sizeof(detail), "%ld pages mapped above the stack's", steps);
    check("probing up from the stack ends where the mapping does", steps < 1000000 && errno == ENOMEM);

    munmap(p, 2 * page);
    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}
