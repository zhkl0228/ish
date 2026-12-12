// A PTY master polled by epoll while another thread writes a control
// character used to deadlock in tty_poll and the slave's echo wakeup.
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <termios.h>
#include <unistd.h>

enum { rounds = 128 };
static int epfd;
static atomic_bool probing, done;

static void *probe_master(void *unused) {
    (void) unused;
    struct epoll_event event;
    do {
        assert(epoll_wait(epfd, &event, 1, 0) >= 0);
        atomic_store(&probing, 1);
    } while (!atomic_load(&done));
    return NULL;
}

static void *poll_master(void *unused) {
    (void) unused;
    struct epoll_event event;
    const char echo[] = "a^C\b \b\b \bb\b \b\b \bz\r\n";
    for (int i = 0; i < rounds; i++) {
        for (size_t pos = 0; pos < sizeof(echo) - 1;) {
            assert(epoll_wait(epfd, &event, 1, 5000) == 1);
            char buf[sizeof(echo)];
            ssize_t n = read(event.data.fd, buf, sizeof(echo) - 1 - pos);
            assert(n > 0 && memcmp(buf, echo + pos, n) == 0);
            pos += n;
        }
    }
    return NULL;
}

int main(void) {
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    assert(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0);
    int slave = open(ptsname(master), O_RDWR | O_NOCTTY);
    assert(slave >= 0);
    struct termios t;
    assert(tcgetattr(slave, &t) == 0);
    t.c_lflag |= ICANON | ECHO | ECHOCTL | ECHOE | ECHOK | ECHOKE;
    t.c_lflag &= ~ISIG;
    t.c_cc[VERASE] = '\177';
    t.c_cc[VKILL] = '\025';
    assert(tcsetattr(slave, TCSANOW, &t) == 0);

    epfd = epoll_create1(0);
    struct epoll_event event = {.events = EPOLLIN, .data.fd = master};
    assert(epfd >= 0 && epoll_ctl(epfd, EPOLL_CTL_ADD, master, &event) == 0);
    pthread_t reader, probe;
    assert(pthread_create(&reader, NULL, poll_master, NULL) == 0);
    assert(pthread_create(&probe, NULL, probe_master, NULL) == 0);
    while (!atomic_load(&probing))
        sched_yield();
    for (int i = 0; i < rounds; i++) {
        assert(write(master, "a\003\177b\025z\n", 7) == 7);
        char line[2];
        assert(read(slave, line, sizeof(line)) == 2 && memcmp(line, "z\n", 2) == 0);
    }
    assert(pthread_join(reader, NULL) == 0);
    atomic_store(&done, 1);
    assert(pthread_join(probe, NULL) == 0);
    puts("PASS concurrent PTY echo and epoll");

    // A short-lived command can close the slave before the master runs.
    // Even a nonblocking reader must get all the output before EIO.
    const char output[] = "limit = 10";
    char buf[sizeof(output)];
    assert(fcntl(master, F_SETFL, O_NONBLOCK) == 0);
    assert(write(slave, output, sizeof(output) - 1) == sizeof(output) - 1);
    assert(close(slave) == 0);
    assert(read(master, buf, 3) == 3);
    assert(read(master, buf + 3, sizeof(buf) - 3) == sizeof(output) - 1 - 3);
    assert(memcmp(buf, output, sizeof(output) - 1) == 0);
    assert(read(master, buf, sizeof(buf)) == -1 && errno == EIO);
    puts("PASS PTY master drains output after slave close");
    return 0;
}
