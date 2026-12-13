// Included by fs.c only. Count completed vector copies, including bytes
// gathered before a short or failed write. A short read copies only its prefix.
#include <inttypes.h>
#include <stdio.h>
#include <time.h>
#include "fs/tty.h"

enum iov_operation { IOV_READ, IOV_WRITE, IOV_PREAD, IOV_PWRITE };
enum iov_kind { IOV_FILE, IOV_PIPE, IOV_SOCKET, IOV_TTY, IOV_OTHER, IOV_NO_FD };

static const char *const iov_ops[] = {"readv", "writev", "preadv", "pwritev"};
static const char *const iov_kinds[] = {"file", "pipe", "socket", "tty", "other", "no_fd"};
static const size_t iov_limits[] = {0, 256, IO_INLINE, 16384, 65536, IO_MAX_RW_COUNT};
struct iov_stats {
    uint64_t calls, requested, copied, transferred, segments, single, vec_allocs, buf_allocs, errors, copy_ns;
    int first_errno;
};

#define IOV_COUNT(a) (sizeof(a) / sizeof((a)[0]))
static struct iov_stats iov_counts[IOV_COUNT(iov_ops)][IOV_COUNT(iov_kinds)][IOV_COUNT(iov_limits)];
static lock_t iov_lock = LOCK_INITIALIZER;

static enum iov_kind iov_kind(const struct fd *fd) {
    if (!fd)
        return IOV_NO_FD;
    if (fd->ops == &tty_dev.fd)
        return IOV_TTY;
    if (S_ISFIFO(fd->type))
        return IOV_PIPE;
    // Anonymous sockets carry their mode in the ad-hoc stat.
    if (S_ISSOCK(fd->stat.mode) || S_ISSOCK(fd->type))
        return IOV_SOCKET;
    if (S_ISREG(fd->type) && fd->ops->read == realfs_fdops.read)
        return IOV_FILE;
    return IOV_OTHER;
}

static uint64_t iov_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t) ts.tv_sec * 1000000000 + ts.tv_nsec;
}

// Time only the guest memory access, never the host file operation.
#define iov_copy(io, bytes, expr) ({ \
    uint64_t start = iov_now(); \
    int fault = (expr); \
    (io)->copy_ns += iov_now() - start; \
    if (!fault) { \
        (io)->segments++; \
        (io)->copied += (bytes); \
    } \
    fault; \
})

#define iov_target(io, fd) ((io)->kind = iov_kind(fd))

static void iov_record(const struct io_vec *io, enum iov_operation op, ssize_t result) {
    size_t bin = 0;
    while (io->size > iov_limits[bin])
        bin++;
    struct iov_stats *s = &iov_counts[op][io->kind][bin];
    lock(&iov_lock);
    s->calls++;
    s->requested += io->size;
    s->copied += io->copied;
    s->copy_ns += io->copy_ns;
    s->transferred += result > 0 ? result : 0;
    s->segments += io->segments;
    s->single += io->segments == 1;
    s->vec_allocs += io->vec != io->local;
    s->buf_allocs += io->buf != io->small;
    if (result < 0) {
        if (!s->errors)
            s->first_errno = -result;
        s->errors++;
    }
    unlock(&iov_lock);
}

void dump_iov_trace(void) {
    // Snapshot all tasks together. Never hold the lock over host I/O.
    typeof(iov_counts) snapshot;
    lock(&iov_lock);
    memcpy(snapshot, iov_counts, sizeof(snapshot));
    unlock(&iov_lock);
    fprintf(stderr, "IOV trace: op,kind,max_bytes,calls,requested,copied,transferred,segments,single,vec_allocs,buf_allocs,errors,copy_ns\n");
    for (size_t op = 0; op < IOV_COUNT(iov_ops); op++)
        for (size_t kind = 0; kind < IOV_COUNT(iov_kinds); kind++)
            for (size_t bin = 0; bin < IOV_COUNT(iov_limits); bin++) {
                struct iov_stats *s = &snapshot[op][kind][bin];
                if (!s->calls)
                    continue;
                if (s->errors)
                    fprintf(stderr, "IOV error: %s %s max_bytes=%zu first_errno=%d\n",
                            iov_ops[op], iov_kinds[kind], iov_limits[bin], s->first_errno);
                fprintf(stderr, "IOV trace: %s,%s,%zu,%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64
                        ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 "\n",
                        iov_ops[op], iov_kinds[kind], iov_limits[bin], s->calls, s->requested,
                        s->copied, s->transferred, s->segments, s->single, s->vec_allocs, s->buf_allocs, s->errors, s->copy_ns);
            }
}
