// Regression test: the offset argument of preadv/pwritev(2) on a 64-bit guest.
//
// i386 splits the offset into two 32-bit registers (pos_l, pos_h); arm64
// passes the whole 64-bit offset in pos_l and the kernel ignores pos_h. iSH
// declared both as 32-bit and rebuilt the offset from the two halves, so on the
// arm64 guest an offset of -1 ("use the current position", as readv/writev)
// became 0xffffffff, and pwritev2(fd, ..., -1, ...) on a pipe failed with
// ESPIPE. Bun writes stdout/stderr that way: everything a Bun program (Claude
// Code included) printed into a pipe was lost, e.g. `claude -p ... | cat`
// showed nothing. Offsets of 4 GB and more were truncated too.
//
// Checks:
//   1. pwritev2(pipe, offset -1) writes; preadv2(pipe, offset -1) reads it back.
//   2. pwritev/preadv at an offset above 4 GB use the full offset.
//   3. A short readv preserves the untouched tail, including at EOF.
//   4. Vector lists and payloads cross their inline thresholds independently.
//   5. A nonblocking writev can stop in the middle of a vector.
//   6. preadv after fork splits private pages on write.
//   7. A blocked writev allows another thread to unmap the source.
//
// Build: aarch64-linux-musl-gcc -static -O0 -pthread -o regress_preadv2 regress_preadv2.c
// Run:   ish -r <rootfs> /tmp/regress_preadv2

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

static int passed, failed;

static void check(int ok, const char *what) {
    if (ok) {
        passed++;
    } else {
        failed++;
        printf("FAIL %s\n", what);
    }
}

struct pipe_write {
    int fd;
    struct iovec parts[2];
    ssize_t written;
};

static void *write_and_close(void *arg) {
    struct pipe_write *writer = arg;
    writer->written = writev(writer->fd, writer->parts, 2);
    close(writer->fd);
    return NULL;
}

static size_t drain(int fd, char *buf, size_t n, size_t size) {
    ssize_t r;
    while ((r = read(fd, buf + n, size - n)) > 0)
        n += r;
    check(r == 0 && n < size, "pipe ends within the expected size");
    close(fd);
    return n;
}

int main(void) {
    char what[160];

    int p[2];
    pipe(p);
    char msg[] = "Invalid API key\n";
    struct iovec wv = {msg, sizeof(msg) - 1};
    // Raw syscalls: the point is the register layout, not the libc wrapper.
    long w = syscall(SYS_pwritev2, p[1], &wv, 1, -1L, 0L, 0);
    snprintf(what, sizeof(what), "pwritev2(pipe, -1): returned %ld (%s), want %zu",
             w, w < 0 ? strerror(errno) : "ok", sizeof(msg) - 1);
    check(w == (long) sizeof(msg) - 1, what);
    char got[64] = {0};
    struct iovec rv = {got, sizeof(got)};
    long r = syscall(SYS_preadv2, p[0], &rv, 1, -1L, 0L, 0);
    snprintf(what, sizeof(what), "preadv2(pipe, -1): returned %ld (%s), want the message back",
             r, r < 0 ? strerror(errno) : "ok");
    check(r == (long) sizeof(msg) - 1 && memcmp(got, msg, r) == 0, what);

    // A short read ends partway through the second nonempty vector. The
    // inaccessible tail must not be touched, even on a subsequent EOF.
    char first[2], second[] = "......";
    struct iovec short_vec[] = {
        {first, sizeof(first)}, {NULL, 0}, {second, 6}, {NULL, 8},
    };
    check(write(p[1], "abc", 3) == 3, "write short message");
    close(p[1]);
    r = readv(p[0], short_vec, 4);
    check(r == 3 && memcmp(first, "ab", 2) == 0 && !memcmp(second, "c.....", 6),
          "short readv leaves the rest of the vectors alone");
    check(readv(p[0], short_vec, 4) == 0 && !memcmp(second, "c.....", 6),
          "readv at EOF touches no destinations");
    close(p[0]);

    const char *path = "/tmp/regress_preadv2.dat";
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0644);
    long long off = (5LL << 30) + 16;  // 5 GB + 16, a sparse file
    char data[] = "beyond 4G";
    struct iovec fv = {data, sizeof(data)};
    w = syscall(SYS_pwritev, fd, &fv, 1, off, 0L);
    snprintf(what, sizeof(what), "pwritev(file, 5G+16): returned %ld (%s)", w, w < 0 ? strerror(errno) : "ok");
    check(w == (long) sizeof(data), what);
    struct stat st;
    fstat(fd, &st);
    snprintf(what, sizeof(what), "file size after pwritev at 5G+16: %lld, want %lld",
             (long long) st.st_size, off + (long long) sizeof(data));
    check(st.st_size == off + (long long) sizeof(data), what);
    char back[sizeof(data)] = {0};
    struct iovec bv = {back, sizeof(back)};
    r = syscall(SYS_preadv, fd, &bv, 1, off, 0L);
    snprintf(what, sizeof(what), "preadv(file, 5G+16): returned %ld, data %s", r,
             memcmp(back, data, sizeof(data)) == 0 ? "matches" : "differs");
    check(r == (long) sizeof(data) && memcmp(back, data, sizeof(data)) == 0, what);
    // Exercise both the inline vectors and the heap path.
    char large[9][1024];
    struct iovec many[9];
    for (int i = 0; i < 9; i++) {
        memset(large[i], 'a' + i, sizeof(large[i]));
        many[i] = (struct iovec) {large[i], sizeof(large[i])};
    }
    check(writev(fd, many, 9) == (ssize_t) sizeof(large), "large writev");
    memset(large, 0, sizeof(large));
    lseek(fd, 0, SEEK_SET);
    check(readv(fd, many, 9) == (ssize_t) sizeof(large), "large readv");
    check(large[0][0] == 'a' && large[8][1023] == 'i', "large vector contents");

    // Keep the payload at 4096 while the descriptors alone move to
    // the heap. Then move just the payload there with a single vector.
    char block[4097];
    memset(block, 'x', sizeof(block));
    struct iovec boundary[9] = {};
    for (int i = 0; i < 8; i++)
        boundary[i] = (struct iovec) {block + i * 512, 512};
    check(pwritev(fd, boundary, 8, 0) == 4096, "inline descriptors and payload");
    memset(block, 0, 4096);
    check(preadv(fd, boundary, 9, 0) == 4096 && block[4095] == 'x', "heap descriptors only");
    boundary[0].iov_len = sizeof(block);
    check(pwritev(fd, boundary, 1, 0) == sizeof(block), "heap payload only");

    // The child scatters into two private pages inherited from the parent.
    size_t page = sysconf(_SC_PAGESIZE);
    char *mapping = mmap(NULL, 2 * page, PROT_READ | PROT_WRITE,
            MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
    if (mapping == MAP_FAILED)
        return 1;
    char *edge = mapping + page - 2;
    memcpy(edge, "abcd", 4);
    pid_t child = fork();
    if (child == 0) {
        struct iovec dest[] = {{edge, 2}, {edge + 2, 2}};
        _exit(preadv(fd, dest, 2, 0) == 4 && !memcmp(edge, "xxxx", 4) ? 0 : 1);
    }
    int status;
    check(child > 0 && waitpid(child, &status, 0) == child &&
            WIFEXITED(status) && WEXITSTATUS(status) == 0, "preadv writes child pages");
    check(!memcmp(edge, "abcd", 4), "preadv preserves parent pages");
    munmap(mapping, 2 * page);
    close(fd);
    unlink(path);

    // An empty pipe can accept the prefix, but not this entire request.
    // Check exactly what the reader gets, independently of host capacity.
    static char payload[128 * 1024], drained[sizeof(payload) + 4];
    memset(payload, 'x', sizeof(payload));
    struct iovec parts[] = {{"abc", 3}, {payload, sizeof(payload)}};
    if (pipe2(p, O_NONBLOCK) < 0)
        return 1;
    w = writev(p[1], parts, 2);
    close(p[1]);
    size_t n = drain(p[0], drained, 0, sizeof(drained));
    check(w > 3 && w < (long) sizeof(payload) + 3, "short writev in second vector");
    check((long) n == w && n > 3 && !memcmp(drained, "abc", 3) &&
            !memcmp(drained + 3, payload, n - 3), "short writev returns the consumed prefix");

    // A byte in the pipe proves the writer entered writev. The remainder
    // exceeds pipe capacity, so the writer cannot finish before we drain it.
    mapping = mmap(NULL, sizeof(payload), PROT_READ | PROT_WRITE,
            MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
    if (mapping == MAP_FAILED || pipe(p) < 0)
        return 1;
    memcpy(mapping, payload, sizeof(payload));
    memset(drained, 0, sizeof(drained));
    struct pipe_write writer = {
        .fd = p[1], .parts = {{"abc", 3}, {mapping, sizeof(payload)}},
    };
    pthread_t thread;
    if (pthread_create(&thread, NULL, write_and_close, &writer))
        return 1;
    if (read(p[0], drained, 1) != 1)
        return 1;
    check(munmap(mapping, sizeof(payload)) == 0, "unmap while writev is blocked");
    n = drain(p[0], drained, 1, sizeof(drained));
    if (pthread_join(thread, NULL))
        return 1;
    // Linux may return a short count. iSH already gathered the full input.
    check((ssize_t) n == writer.written && n > 3 && !memcmp(drained, "abc", 3) &&
            !memcmp(drained + 3, payload, n - 3), "blocked writev preserves the reported prefix");

    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}
