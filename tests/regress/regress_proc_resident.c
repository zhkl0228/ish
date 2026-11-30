// Regression test: a process's resident memory is the pages the host has in
// memory, not every page it maps.
//
// iSH counted every guest page with bytes behind it as resident: top's RES
// was its VIRT for every process (Claude Code's 996300 kB both, the phone's
// screenshot, 2026-11-29), though the host had never touched some of them.
// Now the host is asked (mincore) of the bytes behind each page: memory
// mapped and not touched adds nothing to /proc/<pid>/statm's resident (nor
// to status's VmRSS and stat's rss), touched it adds its pages, unmapped it
// takes them away; as on Linux. iSH's /proc takes a count up to a second old
// (asking the host takes it a while), so the test waits that long before each.
//
// Build: aarch64-linux-musl-gcc -static -O0 -o regress_proc_resident regress_proc_resident.c

#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static int passed, failed;

static void check(const char *name, int ok, const char *detail) {
    if (ok) {
        passed++;
        printf("PASS %s\n", name);
    } else {
        failed++;
        printf("FAIL %s: %s\n", name, detail);
    }
    fflush(stdout);
}

// statm's resident, in pages, counted after the one before (a second old at
// most in iSH)
static long resident(void) {
    struct timespec counted = {1, 100 * 1000 * 1000};
    nanosleep(&counted, NULL);
    long size, rss;
    FILE *f = fopen("/proc/self/statm", "r");
    if (f == NULL || fscanf(f, "%ld %ld", &size, &rss) != 2) {
        printf("FAIL /proc/self/statm unreadable\n");
        _exit(1);
    }
    fclose(f);
    return rss;
}

// status's VmRSS, in kB
static long vm_rss(void) {
    char line[256];
    long kb = -1;
    FILE *f = fopen("/proc/self/status", "r");
    while (f != NULL && fgets(line, sizeof(line), f) != NULL)
        if (sscanf(line, "VmRSS: %ld kB", &kb) == 1)
            break;
    if (f != NULL)
        fclose(f);
    return kb;
}

#define MB (1024 * 1024)
#define SLACK 256 // pages: what else the process touches meanwhile, and the host's pages' rounding

int main(void) {
    char detail[200];
    long page = sysconf(_SC_PAGESIZE);
    long r0 = resident();

    char *p = mmap(NULL, 64 * MB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) {
        printf("FAIL mmap\n");
        return 1;
    }
    long r1 = resident();
    snprintf(detail, sizeof(detail), "resident %ld pages, then %ld", r0, r1);
    check("64MB mapped, not touched: not resident", r1 - r0 < SLACK, detail);

    for (long i = 0; i < 32 * MB; i += page)
        p[i] = 1;
    long r2 = resident();
    long touched = 32 * MB / page;
    snprintf(detail, sizeof(detail), "%ld pages touched, resident %ld more", touched, r2 - r1);
    check("32MB of it touched: those pages resident", r2 - r1 >= touched && r2 - r1 < touched + SLACK, detail);

    long kb = vm_rss();
    snprintf(detail, sizeof(detail), "VmRSS %ld kB, statm %ld pages", kb, r2);
    check("status's VmRSS is statm's", kb / (page / 1024) - r2 < SLACK && r2 - kb / (page / 1024) < SLACK, detail);

    munmap(p, 64 * MB);
    long r3 = resident();
    snprintf(detail, sizeof(detail), "resident %ld pages at first, %ld after", r0, r3);
    check("unmapped: no longer resident", r3 - r0 < SLACK, detail);

    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}
