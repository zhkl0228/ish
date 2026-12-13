// Exercise register branches through the per-thread block cache.
// Build: aarch64-linux-musl-gcc -static -O1 -pthread -o regress_indirect regress_indirect.c
#define _GNU_SOURCE
#include <assert.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <unistd.h>

extern int tail_call(void *);
extern int call_lr(void *);
extern void spin(volatile sig_atomic_t *);

// BLR must read its target before replacing the link register. The loop
// has no direct branches, syscalls or other exits to check for interrupts.
__asm__(".text\n"
        ".global tail_call\n"
        "tail_call: br x0\n"
        ".global call_lr\n"
        "call_lr: stp x29, x30, [sp, #-16]!\n"
        " mov x30, x0\n"
        " blr x30\n"
        " ldp x29, x30, [sp], #16\n"
        " ret\n"
        ".global spin\n"
        "spin: adr x9, 1f\n"
        "1: ldr w10, [x0]\n"
        " cmp w10, #0\n"
        " csel x10, x30, x9, ne\n"
        " br x10\n");

static void install(uint32_t *code, int value) {
    code[0] = 0x52800000u | ((unsigned) value << 5); // mov w0, #value
    code[1] = 0xd65f03c0u;                           // ret
    __builtin___clear_cache((char *) code, (char *) (code + 2));
}

static volatile sig_atomic_t received;
static pthread_t waiting;

static void handle(int sig) {
    received = sig;
}

static void *wake(void *arg) {
    (void) arg;
    usleep(20000);
    assert(pthread_kill(waiting, SIGUSR1) == 0);
    return NULL;
}

int main(void) {
    const int page = 4096, size = 6 * page;
    char *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(p != MAP_FAILED);
    // Offset the second entry by the differing page-number bits so both
    // addresses have the same (pc ^ (pc >> 12)) & 4095. Always word aligned.
    uintptr_t first = (uintptr_t) p >> 12;
    uint32_t *a = (uint32_t *) p;
    uint32_t *b = (uint32_t *) (p + 4 * page + ((first ^ (first + 4)) & 4095));
    install(a, 42);
    install(b, 73);
    assert(mprotect(p, size, PROT_READ | PROT_EXEC) == 0);
    for (int i = 0; i < 1000; i++) {
        assert(tail_call(a) == 42);
        assert(call_lr(a) == 42);
        assert(call_lr(b) == 73);
        assert(tail_call(b) == 73);
    }
    assert(tail_call(a) == 42);
    assert(mprotect(p, page, PROT_READ | PROT_WRITE) == 0);
    install(a, 13);
    assert(mprotect(p, page, PROT_READ | PROT_EXEC) == 0);
    assert(call_lr(a) == 13);
    assert(mmap(p, page, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANONYMOUS, -1, 0) == p);
    install(a, 91);
    assert(mprotect(p, page, PROT_READ | PROT_EXEC) == 0);
    assert(tail_call(a) == 91);
    assert(munmap(p, size) == 0);

    struct sigaction sa = {.sa_handler = handle};
    assert(sigaction(SIGVTALRM, &sa, NULL) == 0);
    assert(sigaction(SIGUSR1, &sa, NULL) == 0);
    struct itimerval timer = {.it_value.tv_usec = 20000};
    assert(setitimer(ITIMER_VIRTUAL, &timer, NULL) == 0);
    spin(&received);
    assert(received == SIGVTALRM);

    received = 0;
    waiting = pthread_self();
    pthread_t worker;
    assert(pthread_create(&worker, NULL, wake, NULL) == 0);
    spin(&received);
    assert(pthread_join(worker, NULL) == 0);
    assert(received == SIGUSR1);
    puts("indirect branches passed");
    return 0;
}
