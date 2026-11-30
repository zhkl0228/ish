// Regression test: /proc/<pid>/io, what a process read and wrote.
//
// iSH had no /proc/<pid>/io: which process wrote what into files, which iOS
// counts against the app (a report of 17.18GB dirtied in 2.8 hours,
// 2026-11-29), could not be read. As Linux's: rchar and wchar, the bytes the
// read and write calls moved, from and to any file; syscr and syscw, those
// calls; write_bytes, in iSH the bytes written into host files (realfs,
// fakefs). /proc/<pid>/task/<tid>/io has the thread's own; the process's has
// its threads' that exited and its reaped children's too.
//
// Build: aarch64-linux-musl-gcc -static -O0 -o regress_proc_io regress_proc_io.c -lpthread

#define _GNU_SOURCE
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sendfile.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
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

struct io {
    unsigned long long rchar, wchar, syscr, syscw, read_bytes, write_bytes, cancelled_write_bytes;
    ssize_t size; // the file's bytes, the read that took them counted in the next one
};

// The file's seven lines, in Linux's order; -1 for anything else
static int read_io(const char *path, struct io *io) {
    static const char *const keys[] = {"rchar", "wchar", "syscr", "syscw", "read_bytes", "write_bytes",
                                       "cancelled_write_bytes"};
    unsigned long long *values[] = {&io->rchar, &io->wchar, &io->syscr, &io->syscw, &io->read_bytes,
                                    &io->write_bytes, &io->cancelled_write_bytes};
    char text[512];
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return -1;
    ssize_t n = read(fd, text, sizeof(text) - 1);
    close(fd);
    if (n <= 0)
        return -1;
    text[n] = '\0';
    io->size = n;
    char *line = text;
    for (int i = 0; i < 7; i++) {
        char *end = strchr(line, '\n');
        if (end == NULL)
            return -1;
        *end = '\0';
        size_t length = strlen(keys[i]);
        if (strncmp(line, keys[i], length) != 0 || strncmp(line + length, ": ", 2) != 0)
            return -1;
        *values[i] = strtoull(line + length + 2, NULL, 10);
        line = end + 1;
    }
    return *line == '\0' ? 0 : -1;
}

static void self_io(struct io *io) {
    if (read_io("/proc/self/io", io) != 0) {
        printf("FAIL /proc/self/io unreadable\n");
        exit(1);
    }
}

static void tid_io(pid_t tid, struct io *io) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/self/task/%d/io", tid);
    if (read_io(path, io) != 0) {
        printf("FAIL %s unreadable\n", path);
        exit(1);
    }
}

static char data[100000];
static pthread_barrier_t barrier;
static pid_t thread_tid;

static void *writer(void *arg) {
    int fd = *(int *) arg;
    thread_tid = syscall(SYS_gettid);
    write(fd, data, 4000);
    pthread_barrier_wait(&barrier); // written
    pthread_barrier_wait(&barrier); // its io read
    return NULL;
}

int main(void) {
    char detail[256];
    int ish = access("/proc/ish", F_OK) == 0;
    struct io a, b;
    memset(data, 'x', sizeof(data));

    self_io(&a);
    check("seven lines in Linux's order", 1, "");
    check("read_bytes and cancelled_write_bytes are 0", a.read_bytes == 0 && a.cancelled_write_bytes == 0, "");

    // writes into a file: write (a small one, iSH's fast path on realfs, and
    // a large one), pwrite and writev
    int fd = open("/tmp/regress_proc_io.dat", O_CREAT | O_TRUNC | O_RDWR, 0644);
    struct iovec iov[2] = {{data, 300}, {data, 200}};
    self_io(&a);
    write(fd, data, 1000);
    write(fd, data, 100000);
    pwrite(fd, data, 500, 0);
    writev(fd, iov, 2);
    self_io(&b);
    snprintf(detail, sizeof(detail), "wchar +%llu syscw +%llu write_bytes +%llu", b.wchar - a.wchar,
             b.syscw - a.syscw, b.write_bytes - a.write_bytes);
    check("a file's writes: wchar and syscw", b.wchar - a.wchar == 102000 && b.syscw - a.syscw == 4, detail);
    if (ish)
        check("a file's writes: write_bytes", b.write_bytes - a.write_bytes == 102000, detail);

    // a pipe's: no file's
    int p[2];
    pipe(p);
    self_io(&a);
    write(p[1], data, 777);
    self_io(&b);
    snprintf(detail, sizeof(detail), "wchar +%llu syscw +%llu write_bytes +%llu", b.wchar - a.wchar,
             b.syscw - a.syscw, b.write_bytes - a.write_bytes);
    check("a pipe's write: wchar and syscw, no write_bytes",
          b.wchar - a.wchar == 777 && b.syscw - a.syscw == 1 && b.write_bytes == a.write_bytes, detail);
    close(p[0]);
    close(p[1]);

    // reads: rchar and syscr, the read of a's file among them
    self_io(&a);
    ssize_t n1 = pread(fd, data, 1000, 0);
    lseek(fd, 0, SEEK_SET);
    ssize_t n2 = read(fd, data, sizeof(data));
    self_io(&b);
    snprintf(detail, sizeof(detail), "rchar +%llu (%zd + %zd + %zd) syscr +%llu", b.rchar - a.rchar, n1, n2, a.size,
             b.syscr - a.syscr);
    check("reads: rchar and syscr",
          b.rchar - a.rchar == (unsigned long long) (n1 + n2 + a.size) && b.syscr - a.syscr == 3, detail);

    // sendfile: a read and a write call
    int out = open("/tmp/regress_proc_io.out", O_CREAT | O_TRUNC | O_WRONLY, 0644);
    off_t offset = 0;
    self_io(&a);
    ssize_t sent = sendfile(out, fd, &offset, 5000);
    self_io(&b);
    snprintf(detail, sizeof(detail), "sent %zd: rchar +%llu wchar +%llu syscr +%llu syscw +%llu write_bytes +%llu",
             sent, b.rchar - a.rchar, b.wchar - a.wchar, b.syscr - a.syscr, b.syscw - a.syscw,
             b.write_bytes - a.write_bytes);
    check("sendfile: both ways", sent == 5000 && b.rchar - a.rchar == (unsigned long long) (5000 + a.size) &&
          b.wchar - a.wchar == 5000 && b.syscr - a.syscr == 2 && b.syscw - a.syscw == 1, detail);
    if (ish)
        check("sendfile: write_bytes", b.write_bytes - a.write_bytes == 5000, detail);

    // a thread's own in task/<tid>/io; the process's once it exited
    pid_t main_tid = syscall(SYS_gettid);
    struct io main_io, process;
    pthread_barrier_init(&barrier, NULL, 2);
    pthread_t thread;
    self_io(&a);
    pthread_create(&thread, NULL, writer, &out);
    pthread_barrier_wait(&barrier);
    struct io thread_io;
    tid_io(thread_tid, &thread_io);
    pthread_barrier_wait(&barrier);
    pthread_join(thread, NULL);
    self_io(&b);
    snprintf(detail, sizeof(detail), "the thread's wchar %llu syscw %llu", thread_io.wchar, thread_io.syscw);
    check("task/<tid>/io: the thread's own", thread_io.wchar == 4000 && thread_io.syscw == 1, detail);
    snprintf(detail, sizeof(detail), "wchar +%llu", b.wchar - a.wchar);
    check("an exited thread's writes the process's", b.wchar - a.wchar == 4000, detail);
    tid_io(main_tid, &main_io);
    self_io(&process);
    snprintf(detail, sizeof(detail), "process %llu, main thread %llu", process.wchar, main_io.wchar);
    check("the main thread's own without it", process.wchar - main_io.wchar == 4000, detail);

    // a child's: its own from 0, its parent's once reaped
    int ready[2], go[2];
    pipe(ready);
    pipe(go);
    self_io(&a);
    pid_t child = fork();
    if (child == 0) {
        char c = 0;
        write(out, data, 3000);
        write(ready[1], &c, 1);
        read(go[0], &c, 1);
        _exit(0);
    }
    char c;
    read(ready[0], &c, 1);
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/io", child);
    struct io child_io;
    int readable = read_io(path, &child_io) == 0;
    write(go[1], &c, 1);
    waitpid(child, NULL, 0);
    self_io(&b);
    snprintf(detail, sizeof(detail), "readable %d, wchar %llu syscw %llu rchar %llu write_bytes %llu", readable,
             child_io.wchar, child_io.syscw, child_io.rchar, child_io.write_bytes);
    check("a child's own, from 0",
          readable && child_io.wchar == 3001 && child_io.syscw == 2 && child_io.rchar == 0, detail);
    if (ish)
        check("a child's write_bytes", child_io.write_bytes == 3000, detail);
    // its 3001, and the go byte
    snprintf(detail, sizeof(detail), "wchar +%llu write_bytes +%llu", b.wchar - a.wchar,
             b.write_bytes - a.write_bytes);
    check("a reaped child's writes its parent's", b.wchar - a.wchar == 3002, detail);
    if (ish)
        check("a reaped child's write_bytes its parent's", b.write_bytes - a.write_bytes == 3000, detail);

    close(fd);
    close(out);
    unlink("/tmp/regress_proc_io.dat");
    unlink("/tmp/regress_proc_io.out");
    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}
