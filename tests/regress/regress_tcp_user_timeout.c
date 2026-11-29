// Regression test for TCP_USER_TIMEOUT: how long sent data may go
// unacknowledged before the connection is dropped, in milliseconds.
//
// ipa-install (rustls over tokio) sets 30000 on its connections through the
// JIT's tunnel; iSH did not know the option and said ENOPROTOOPT
// (2026-11-29). Darwin's is TCP_RXT_CONNDROPTIME, in seconds.
//
// Cases: 30000 and 1500 (not whole seconds) accepted, 0 (the system's)
// accepted, -1 refused with EINVAL, as Linux refuses it. Prints one line per
// case and "N passed, M failed". Natively passes.
//
// Build: aarch64-linux-musl-gcc -static -O0 -o regress_tcp_user_timeout regress_tcp_user_timeout.c

#define _GNU_SOURCE
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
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

// setsockopt TCP_USER_TIMEOUT ms on a new TCP socket: the error expected, 0
// for none
static void set(const char *name, int ms, int expected) {
    int s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    int rc = setsockopt(s, IPPROTO_TCP, TCP_USER_TIMEOUT, &ms, sizeof(ms));
    int error = rc < 0 ? errno : 0;
    char detail[100];
    snprintf(detail, sizeof(detail), "%d (%s), expected %s", rc, rc < 0 ? strerror(error) : "ok",
             expected == 0 ? "ok" : strerror(expected));
    check(name, error == expected, detail);
    close(s);
}

int main(void) {
    set("TCP_USER_TIMEOUT 30000", 30000, 0);
    set("TCP_USER_TIMEOUT 1500", 1500, 0);
    set("TCP_USER_TIMEOUT 0", 0, 0);
    set("TCP_USER_TIMEOUT -1", -1, EINVAL);
    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}
