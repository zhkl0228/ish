#include "kernel/inotify.h"
#include "debug.h"
#include <string.h>
#include <sys/stat.h>
#include "kernel/calls.h"
#include "kernel/errno.h"
#include "kernel/task.h"
#include "kernel/fs.h"
#include "fs/fd.h"
#include "fs/poll.h"
#include "fs/path.h"
#include "fs/dev.h"
#include "fs/real.h"

// The directory a *at() call resolves path from. An absolute path ignores the
// directory, as on Linux, so it can be any number: MariaDB walks down from "/"
// with openat(-1, "/", O_PATH | O_NOFOLLOW), and an EBADF there left it unable
// to open its tables.
static struct fd *at_fd(fd_t f, const char *path) {
    if (f == AT_FDCWD_ || path[0] == '/')
        return AT_PWD;
    return f_get(f);
}

static void apply_umask(mode_t_ *mode) {
    struct fs_info *fs = current->fs;
    lock(&fs->lock);
    *mode &= ~fs->umask;
    unlock(&fs->lock);
}

int access_check(struct statbuf *stat, int check) {
    if (check == 0) return 0;
    // As Linux's CAP_DAC_OVERRIDE (generic_permission): root may read and
    // write anything and search any directory, but execute a file only if
    // one of its execute bits is set, as exec itself requires.
    if (superuser()) {
        if (!(check & AC_X) || S_ISDIR(stat->mode) || (stat->mode & 0111))
            return 0;
        return _EACCES;
    }
    // Align check with the correct bits in mode
    if (current->euid == stat->uid) {
        check <<= 6;
    } else if (current->egid == stat->gid) {
        check <<= 3;
    }
    if (!(stat->mode & check))
        return _EACCES;
    return 0;
}

// TODO ENAMETOOLONG

#define AT_EACCESS_ 0x200
dword_t sys_access(addr_t path_addr, dword_t mode) {
    return sys_faccessat(AT_FDCWD_, path_addr, mode, 0);
}
dword_t sys_faccessat(fd_t at_f, addr_t path_addr, mode_t_ mode, dword_t flags) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;
    STRACE("faccessat(%d, \"%s\", 0x%x, %d)", at_f, path, mode, flags);

    if (flags & AT_EACCESS_)
        return generic_accessat(at, path, mode);

    uid_t_ uid_tmp = current->euid;
    uid_t_ gid_tmp = current->egid;
    current->euid = current->uid;
    current->egid = current->gid;
    int err = generic_accessat(at, path, mode);
    current->euid = uid_tmp;
    current->egid = gid_tmp;
    return err;
}

fd_t sys_openat(fd_t at_f, addr_t path_addr, dword_t flags, mode_t_ mode) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("openat(%d, \"%s\", 0x%x, 0x%x)", at_f, path, flags, mode);

    if (flags & O_PATH_)
        flags &= O_PATH_ | O_DIRECTORY_ | O_NOFOLLOW_ | O_CLOEXEC_;
    if (flags & O_CREAT_)
        apply_umask(&mode);

    struct fd *at = at_fd(at_f, path);
    if (at == NULL) {
        return _EBADF;
    }
    struct fd *fd = generic_openat(at, path, flags, mode);
    if (IS_ERR(fd)) {
        return PTR_ERR(fd);
    }
    return f_install(fd, flags);
}

struct open_how_ {
    uint64_t flags;
    uint64_t mode;
    uint64_t resolve;
};

#define O_DSYNC_ (1 << 12)
#define O_ASYNC_ (1 << 13)
#define O_SYNC_ (1 << 20)
#define O_TMPFILE_BIT_ (1 << 22)

fd_t sys_openat2(fd_t at_f, addr_t path_addr, addr_t how_addr, qword_t size) {
    struct open_how_ how;
    if (size < sizeof(how))
        return _EINVAL;
    if (size > PAGE_SIZE)
        return _E2BIG;
    if (user_get(how_addr, how))
        return _EFAULT;
    // Newer callers may append fields only when all their bytes are zero.
    if (size > sizeof(how)) {
        unsigned char extra[PAGE_SIZE - sizeof(how)];
        size_t n = size - sizeof(how);
        if (user_read(how_addr + sizeof(how), extra, n))
            return _EFAULT;
        for (size_t i = 0; i < n; i++)
            if (extra[i])
                return _E2BIG;
    }

    const uint64_t valid_flags = O_ACCMODE_ | O_CREAT_ | O_EXCL_ | O_NOCTTY_ | O_TRUNC_ | O_APPEND_ |
            O_NONBLOCK_ | O_DSYNC_ | O_ASYNC_ | O_DIRECTORY_ | O_NOFOLLOW_ | O_DIRECT_ | O_LARGEFILE_ |
            O_NOATIME_ | O_CLOEXEC_ | O_SYNC_ | O_PATH_ | O_TMPFILE_BIT_;
    const uint64_t valid_resolve = RESOLVE_NO_XDEV_ | RESOLVE_NO_MAGICLINKS_ | RESOLVE_NO_SYMLINKS_ |
            RESOLVE_BENEATH_ | RESOLVE_IN_ROOT_ | RESOLVE_CACHED_;
    if ((how.flags & ~valid_flags) || (how.resolve & ~valid_resolve))
        return _EINVAL;
    unsigned resolve = how.resolve;
    int flags = how.flags;
    if ((resolve & RESOLVE_BENEATH_) && (resolve & RESOLVE_IN_ROOT_))
        return _EINVAL;
    if ((flags & O_PATH_) && (flags & ~(O_PATH_ | O_DIRECTORY_ | O_NOFOLLOW_ | O_CLOEXEC_)))
        return _EINVAL;
    uint64_t allowed_mode = flags & (O_CREAT_ | O_TMPFILE_BIT_) ? 07777 : 0;
    if (how.mode & ~allowed_mode)
        return _EINVAL;
    if ((flags & O_CREAT_) && (flags & O_DIRECTORY_))
        return _EINVAL;
    if (flags & O_TMPFILE_BIT_) {
        if (!(flags & O_DIRECTORY_) || !(flags & O_ACCMODE_))
            return _EINVAL;
        return _EOPNOTSUPP;
    }
    // iSH caches normalized names, not the final filesystem lookup.
    if (resolve & RESOLVE_CACHED_)
        return _EAGAIN;

    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    if (!memchr(path, '\0', sizeof(path)))
        return _ENAMETOOLONG;
    STRACE("openat2(%d, \"%s\", flags=%#x, mode=%#o, resolve=%#x)", at_f, path, flags, (unsigned) how.mode, resolve);
    if (path[0] == '/' && (resolve & RESOLVE_BENEATH_))
        return _EXDEV;
    bool absolute = path[0] == '/' && !(resolve & RESOLVE_IN_ROOT_);
    struct fd *at;
    if (absolute || at_f == AT_FDCWD_) {
        lock(&current->fs->lock);
        at = fd_retain(absolute ? current->fs->root : current->fs->pwd);
        unlock(&current->fs->lock);
    } else {
        at = f_get_retained(at_f);
        if (!at)
            return _EBADF;
    }
    mode_t_ mode = how.mode;
    if (flags & O_CREAT_)
        apply_umask(&mode);
    struct fd *fd = generic_openat_resolve(at, path, flags, mode, resolve);
    fd_close(at);
    return IS_ERR(fd) ? PTR_ERR(fd) : f_install(fd, flags);
}

fd_t sys_open(addr_t path_addr, dword_t flags, mode_t_ mode) {
    return sys_openat(AT_FDCWD_, path_addr, flags, mode);
}

dword_t sys_readlinkat(fd_t at_f, addr_t path_addr, addr_t buf_addr, dword_t bufsize) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("readlinkat(%d, \"%s\", %#x, %#x)", at_f, path, buf_addr, bufsize);
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;
    char buf[bufsize];
    ssize_t size = generic_readlinkat(at, path, buf, bufsize);
    if (size >= 0) {
        STRACE(" \"%.*s\"", size, buf);
        if (user_write(buf_addr, buf, size))
            return _EFAULT;
    }
    return size;
}

dword_t sys_readlink(addr_t path_addr, addr_t buf_addr, dword_t bufsize) {
    return sys_readlinkat(AT_FDCWD_, path_addr, buf_addr, bufsize);
}

// Its flags were never read: AT_SYMLINK_FOLLOW, which links what a symlink
// points to (CPython's os.link, by default), linked the symlink. With
// AT_EMPTY_PATH an empty path is the fd's own file, named as execveat names
// one (by its path, as /proc/self/fd/<fd>).
dword_t sys_linkat(fd_t src_at_f, addr_t src_addr, fd_t dst_at_f, addr_t dst_addr, int_t flags) {
    char src[MAX_PATH];
    if (user_read_string(src_addr, src, sizeof(src)))
        return _EFAULT;
    char dst[MAX_PATH];
    if (user_read_string(dst_addr, dst, sizeof(dst)))
        return _EFAULT;
    STRACE("linkat(%d, \"%s\", %d, \"%s\", %#x)", src_at_f, src, dst_at_f, dst, flags);
    if (flags & ~(AT_SYMLINK_FOLLOW_ | AT_EMPTY_PATH_))
        return _EINVAL;
    struct fd *src_at;
    if (src[0] == '\0' && flags & AT_EMPTY_PATH_) {
        struct fd *fd = f_get(src_at_f);
        if (fd == NULL)
            return _EBADF;
        if (S_ISDIR(fd->type))
            return _EPERM;
        if (fd->ops != &realfs_fdops || is_adhoc_fd(fd))
            return _ENOENT; // no file of a filesystem: nothing to link
        int err = generic_getpath(fd, src);
        if (err < 0)
            return err;
        src_at = AT_PWD;
    } else {
        src_at = at_fd(src_at_f, src);
        if (src_at == NULL)
            return _EBADF;
    }
    struct fd *dst_at = at_fd(dst_at_f, dst);
    if (dst_at == NULL)
        return _EBADF;
    return generic_linkat(src_at, src, dst_at, dst, flags & AT_SYMLINK_FOLLOW_);
}

// as Linux's link: the symlink itself
dword_t sys_link(addr_t src_addr, addr_t dst_addr) {
    return sys_linkat(AT_FDCWD_, src_addr, AT_FDCWD_, dst_addr, 0);
}

#define AT_REMOVEDIR_ 0x200
dword_t sys_unlinkat(fd_t at_f, addr_t path_addr, int_t flags) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("unlinkat(%d, \"%s\", %d)", at_f, path, flags);
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;
    if (flags & AT_REMOVEDIR_)
        return generic_rmdirat(at, path);
    else
        return generic_unlinkat(at, path);
}

dword_t sys_unlink(addr_t path_addr) {
    return sys_unlinkat(AT_FDCWD_, path_addr, 0);
}

dword_t sys_renameat2(fd_t src_at_f, addr_t src_addr, fd_t dst_at_f, addr_t dst_addr, int_t flags) {
    if (flags != 0)
        return _EINVAL;
    char src[MAX_PATH];
    if (user_read_string(src_addr, src, sizeof(src)))
        return _EFAULT;
    char dst[MAX_PATH];
    if (user_read_string(dst_addr, dst, sizeof(dst)))
        return _EFAULT;
    STRACE("renameat(%d, \"%s\", %d, \"%s\")", src_at_f, src, dst_at_f, dst);
    struct fd *src_at = at_fd(src_at_f, src);
    if (src_at == NULL)
        return _EBADF;
    struct fd *dst_at = at_fd(dst_at_f, dst);
    if (dst_at == NULL)
        return _EBADF;
    return generic_renameat(src_at, src, dst_at, dst);
}

dword_t sys_renameat(fd_t src_at_f, addr_t src_addr, fd_t dst_at_f, addr_t dst_addr) {
    return sys_renameat2(src_at_f, src_addr, dst_at_f, dst_addr, 0);
}

dword_t sys_rename(addr_t src_addr, addr_t dst_addr) {
    return sys_renameat2(AT_FDCWD_, src_addr, AT_FDCWD_, dst_addr, 0);
}

dword_t sys_symlinkat(addr_t target_addr, fd_t at_f, addr_t link_addr) {
    char target[MAX_PATH];
    if (user_read_string(target_addr, target, sizeof(target)))
        return _EFAULT;
    char link[MAX_PATH];
    if (user_read_string(link_addr, link, sizeof(link)))
        return _EFAULT;
    STRACE("symlinkat(\"%s\", %d, \"%s\")", target, at_f, link);
    struct fd *at = at_fd(at_f, link);
    if (at == NULL)
        return _EBADF;
    return generic_symlinkat(target, at, link);
}

dword_t sys_symlink(addr_t target_addr, addr_t link_addr) {
    return sys_symlinkat(target_addr, AT_FDCWD_, link_addr);
}

dword_t sys_mknodat(fd_t at_f, addr_t path_addr, mode_t_ mode, dev_t_ dev) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("mknodat(%d, \"%s\", %#x, %#x)", at_f, path, mode, dev);
    apply_umask(&mode);
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;
    return generic_mknodat(at, path, mode, dev);
}

dword_t sys_mknod(addr_t path_addr, mode_t_ mode, dev_t_ dev) {
    return sys_mknodat(AT_FDCWD_, path_addr, mode, dev);
}

static ssize_t sys_read_buf(struct fd *fd, void *buf, size_t size) {
    if (fd == NULL || (fd->flags & O_PATH_))
        return _EBADF;
    if (S_ISDIR(fd->type))
        return _EISDIR;

    ssize_t res;
    if (fd->ops->read) {
        res = fd->ops->read(fd, buf, size);
    } else if (fd->ops->pread) {
        res = fd->ops->pread(fd, buf, size, fd->offset);
        if (res > 0) {
            fd->ops->lseek(fd, res, LSEEK_CUR);
        }
    } else {
        return _EBADF;
    }
    task_io_read_call(res);

    if (res > 0)
        inotify_fd(fd, IN_ACCESS_);
    if (res >= 0) {
        size_t print_size = res;
        if (print_size > 100) print_size = 100;
        STRACE(" \"%.*s\"", print_size, buf);
    }
    return res;
}

// Keep small transfers on the syscall's stack. Guest pages can move while
// the host blocks, so the driver still gets its own contiguous buffer.
enum { IO_INLINE = 4096, IOV_INLINE = 8, IOV_LIMIT = 1024, IO_MAX_RW_COUNT = 0x7ffff000u };

dword_t sys_read(fd_t fd_no, addr_t buf_addr, dword_t size) {
    STRACE("read(%d, 0x%x, %d)", fd_no, buf_addr, size);
    _Alignas(16) char small[IO_INLINE];
    char *buf = size <= sizeof(small) ? small : malloc(size);
    if (buf == NULL)
        return _ENOMEM;
    int_t res = sys_read_buf(f_get(fd_no), buf, size);
    if (res >= 0) {
        if (user_write(buf_addr, buf, res))
            res = _EFAULT;
    }
    if (buf != small)
        free(buf);
    return res;
}

// Consumes the retained reference, including on error.
static ssize_t sys_write_buf(struct fd *fd, void *buf, size_t size) {
    if (fd == NULL)
        return _EBADF;

    ssize_t res;
    if (fd->flags & O_PATH_) {
        fd_close(fd);
        return _EBADF;
    }
    if (fd->ops->write) {
        res = fd->ops->write(fd, buf, size);
    } else if (fd->ops->pwrite) {
        res = fd->ops->pwrite(fd, buf, size, fd->offset);
        if (res > 0) {
            fd->ops->lseek(fd, res, LSEEK_CUR);
        }
    } else {
        fd_close(fd);
        return _EBADF;
    }
    task_io_write_call(res);
    if (res > 0)
        inotify_fd(fd, IN_MODIFY_);
    fd_close(fd);
    return res;
}

dword_t sys_write(fd_t fd_no, addr_t buf_addr, dword_t size) {
    _Alignas(16) char small[IO_INLINE];
    char *buf = size <= sizeof(small) ? small : malloc(size);
    if (buf == NULL)
        return _ENOMEM;
    dword_t res = _EFAULT;
    if (user_read(buf_addr, buf, size))
        goto out;

    size_t print_size = size;
    if (print_size > 100) print_size = 100;
    STRACE("write(%d, \"%.*s\", %d)", fd_no, print_size, buf, size);

    res = sys_write_buf(f_get_retained(fd_no), buf, size);

out:
    if (buf != small)
        free(buf);
    return res;
}

// The guest ABI is ARM64. Read its vectors once, keeping the usual short
// lists inline. The descriptor and payload have independent lifetimes.
struct io_vec {
    struct iovec64_ local[IOV_INLINE];
    struct iovec64_ *vec;
    unsigned count;
    size_t size;
    _Alignas(16) char small[IO_INLINE];
    char *buf;
#ifdef ISH_IOV_TRACE
    unsigned kind, segments;
    size_t copied;
    uint64_t copy_ns;
#endif
};

#ifdef ISH_IOV_TRACE
#include "kernel/iov-trace.h"
#else
#define iov_target(io, fd) ((void) 0)
#define iov_copy(io, bytes, expr) (expr)
#define iov_record(io, op, res) ((void) 0)
#endif

static void io_vec_free(struct io_vec *io) {
    if (io->buf != io->small)
        free(io->buf);
    if (io->vec != io->local)
        free(io->vec);
}

static int io_vec_init(struct io_vec *io, addr_t addr, unsigned count) {
    if (count > IOV_LIMIT)
        return _EINVAL;
    size_t bytes = count * sizeof(*io->vec);
    io->vec = count <= IOV_INLINE ? io->local : malloc(bytes);
    if (!io->vec)
        return _ENOMEM;
    io->count = count;
#ifdef ISH_IOV_TRACE
    io->kind = IOV_NO_FD;
    io->segments = io->copied = 0;
    io->copy_ns = 0;
#endif
    io->buf = NULL;
    if (bytes && user_read(addr, io->vec, bytes)) {
        io_vec_free(io);
        return _EFAULT;
    }
    // Linux limits the total transfer to MAX_RW_COUNT.
    io->size = 0;
    for (unsigned i = 0; i < count; i++) {
        size_t left = IO_MAX_RW_COUNT - io->size;
        if (io->vec[i].len > INT64_MAX) {
            io_vec_free(io);
            return _EINVAL;
        }
        if (io->vec[i].len > left)
            io->vec[i].len = left;
        io->size += io->vec[i].len;
    }
    io->buf = io->size <= sizeof(io->small) ? io->small : malloc(io->size);
    if (!io->buf) {
        io_vec_free(io);
        return _ENOMEM;
    }
    return 0;
}

// Only scatter the bytes actually read, including a partial last vector.
static ssize_t io_scatter(struct io_vec *io, ssize_t res) {
    if (res <= 0)
        return res;
    size_t offset = 0;
    for (unsigned i = 0; i < io->count && offset < (size_t) res; i++) {
        size_t n = io->vec[i].len;
        if (n > (size_t) res - offset)
            n = res - offset;
        if (n && iov_copy(io, n, user_write(io->vec[i].base, io->buf + offset, n)))
            return _EFAULT;
        offset += n;
    }
    return res;
}

static int io_gather(struct io_vec *io) {
    size_t offset = 0;
    for (unsigned i = 0; i < io->count && offset < io->size; i++) {
        size_t n = io->vec[i].len;
        if (n && iov_copy(io, n, user_read(io->vec[i].base, io->buf + offset, n)))
            return _EFAULT;
        offset += n;
    }
    return 0;
}

dword_t sys_readv(fd_t fd_no, addr_t iovec_addr, dword_t iovec_count) {
    STRACE("readv(%d, %#x, %d)", fd_no, iovec_addr, iovec_count);
    struct io_vec io;
    int err = io_vec_init(&io, iovec_addr, iovec_count);
    if (err)
        return err;
    struct fd *fd = f_get(fd_no);
    iov_target(&io, fd);
    ssize_t res = io_scatter(&io, sys_read_buf(fd, io.buf, io.size));
    iov_record(&io, IOV_READ, res);
    io_vec_free(&io);
    return res;
}

dword_t sys_writev(fd_t fd_no, addr_t iovec_addr, dword_t iovec_count) {
    STRACE("writev(%d, %#x, %d)", fd_no, iovec_addr, iovec_count);
    struct io_vec io;
    int err = io_vec_init(&io, iovec_addr, iovec_count);
    if (err)
        return err;
    ssize_t res = io_gather(&io);
    if (!res) {
        struct fd *fd = f_get_retained(fd_no);
        iov_target(&io, fd);
        res = sys_write_buf(fd, io.buf, io.size);
    }
    iov_record(&io, IOV_WRITE, res);
    io_vec_free(&io);
    return res;
}

// lseek on an fd. Moving a directory's position drops the entry getdents kept
// back (see fd->dirent_pending); lseek(fd, 0, SEEK_CUR) only reads the
// position and keeps it. Called with fd->lock held.
static off_t_ fd_lseek(struct fd *fd, off_t_ off, dword_t whence) {
    off_t_ res = fd->ops->lseek(fd, off, whence);
    if (res >= 0 && S_ISDIR(fd->type) && !(whence == LSEEK_CUR && off == 0))
        fd->dirent_pending.valid = false;
    return res;
}

dword_t sys__llseek(fd_t f, dword_t off_high, dword_t off_low, addr_t res_addr, dword_t whence) {
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    if (!fd->ops->lseek)
        return _ESPIPE;
    lock(&fd->lock);
    off_t_ off = ((qword_t) off_high << 32) | off_low;
    STRACE("llseek(%d, %lu, %#x, %d)", f, off, res_addr, whence);
    off_t_ res = fd_lseek(fd, off, whence);
    STRACE(" -> %lu", res);
    unlock(&fd->lock);
    if (res < 0)
        return res;
    if (user_put(res_addr, res))
        return _EFAULT;
    return 0;
}

dword_t sys_lseek(fd_t f, dword_t off, dword_t whence) {
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    if (!fd->ops->lseek)
        return _ESPIPE;
    lock(&fd->lock);
    off_t res = fd_lseek(fd, off, whence);
    unlock(&fd->lock);
    if ((dword_t) res != res)
        return _EOVERFLOW;
    return res;
}

// 64-bit lseek for ARM64
// Returns the new file position directly (not via pointer like _llseek)
qword_t sys_lseek64(fd_t f, sqword_t off, dword_t whence) {
    struct fd *fd = f_get(f);
    if (fd == NULL || (fd->flags & O_PATH_))
        return _EBADF;
    if (!fd->ops->lseek)
        return _ESPIPE;
    lock(&fd->lock);
    STRACE("lseek64(%d, %lld, %d)", f, (long long)off, whence);
    off_t_ res = fd_lseek(fd, off, whence);
    STRACE(" -> %lld", (long long)res);
    unlock(&fd->lock);
    return res;
}

dword_t sys_pread(fd_t f, addr_t buf_addr, dword_t size, off_t_ off) {
    STRACE("pread(%d, 0x%x, %d, %d)", f, buf_addr, size, off);
    struct fd *fd = f_get(f);
    if (fd == NULL || (fd->flags & O_PATH_))
        return _EBADF;
    _Alignas(16) char small[IO_INLINE];
    char *buf = size <= sizeof(small) ? small : malloc(size);
    if (buf == NULL)
        return _ENOMEM;
    lock(&fd->lock);
    ssize_t res;
    if (fd->ops->pread) {
        res = fd->ops->pread(fd, buf, size, off);
    } else {
        off_t_ saved_off = fd->ops->lseek(fd, 0, LSEEK_CUR);
        if ((res = fd->ops->lseek(fd, off, LSEEK_SET)) < 0) {
            goto out;
        }
        res = fd->ops->read(fd, buf, size);
        // This really shouldn't fail. The lseek man page lists these reasons:
        // EBADF, ESPIPE: can't happen because the last lseek wouldn't have succeeded.
        // EOVERFLOW: can't happen for LSEEK_SET.
        // EINVAL: can't happen other than typoing LSEEK_SET, because we know saved_off is not negative.
        off_t_ lseek_res = fd->ops->lseek(fd, saved_off, LSEEK_SET);
        assert(lseek_res >= 0);
    }
    task_io_read_call(res);
    if (res >= 0) {
        STRACE(" \"%.*s\"", (int) (res < 99 ? res : 99), buf);
        if (user_write(buf_addr, buf, res))
            res = _EFAULT;
    }
out:
    unlock(&fd->lock);
    if (res > 0)
        inotify_fd(fd, IN_ACCESS_);
    if (buf != small)
        free(buf);
    return res;
}

dword_t sys_pwrite(fd_t f, addr_t buf_addr, dword_t size, off_t_ off) {
    STRACE("pwrite(%d, 0x%x, %d, %d)", f, buf_addr, size, off);
    struct fd *fd = f_get(f);
    if (fd == NULL || (fd->flags & O_PATH_))
        return _EBADF;
    _Alignas(16) char small[IO_INLINE];
    char *buf = size <= sizeof(small) ? small : malloc(size);
    if (buf == NULL)
        return _ENOMEM;
    if (user_read(buf_addr, buf, size)) {
        if (buf != small)
            free(buf);
        return _EFAULT;
    }
    lock(&fd->lock);
    ssize_t res;
    if (fd->ops->pwrite) {
        res = fd->ops->pwrite(fd, buf, size, off);
        task_io_write_call(res);
    } else {
        off_t_ saved_off = fd->ops->lseek(fd, 0, LSEEK_CUR);
        if ((res = fd->ops->lseek(fd, off, LSEEK_SET)) >= 0) {
            res = fd->ops->write(fd, buf, size);
            task_io_write_call(res);
            // This really shouldn't fail. The lseek man page lists these reasons:
            // EBADF, ESPIPE: can't happen because the last lseek wouldn't have succeeded.
            // EOVERFLOW: can't happen for LSEEK_SET.
            // EINVAL: can't happen other than typoing LSEEK_SET, because we know saved_off is not negative.
            off_t_ lseek_res = fd->ops->lseek(fd, saved_off, LSEEK_SET);
            assert(lseek_res >= 0);
        }
    }
    unlock(&fd->lock);
    if (res > 0)
        inotify_fd(fd, IN_MODIFY_);
    if (buf != small)
        free(buf);
    return res;
}

// ARM64 passes the entire offset in pos_l, including the -1 stream marker.
static off_t_ rw_pos(pos_arg_t pos_l, pos_arg_t pos_h) {
    (void) pos_h;
    return (off_t_) pos_l;
}

dword_t sys_preadv(fd_t fd_no, addr_t iovec_addr, dword_t iovec_count,
                   pos_arg_t pos_l, pos_arg_t pos_h) {
    off_t_ off = rw_pos(pos_l, pos_h);
    STRACE("preadv(%d, %#x, %d, %lld)", fd_no, iovec_addr, iovec_count, (long long)off);
    struct fd *fd = f_get(fd_no);
    if (fd == NULL || (fd->flags & O_PATH_))
        return _EBADF;
    struct io_vec io;
    int err = io_vec_init(&io, iovec_addr, iovec_count);
    if (err)
        return err;
    iov_target(&io, fd);
    lock(&fd->lock);
    ssize_t res;
    if (fd->ops->pread) {
        res = fd->ops->pread(fd, io.buf, io.size, off);
        task_io_read_call(res);
    } else if (fd->ops->lseek && fd->ops->read) {
        off_t_ saved_off = fd->ops->lseek(fd, 0, LSEEK_CUR);
        if ((res = fd->ops->lseek(fd, off, LSEEK_SET)) >= 0) {
            res = fd->ops->read(fd, io.buf, io.size);
            task_io_read_call(res);
            off_t_ lseek_res = fd->ops->lseek(fd, saved_off, LSEEK_SET);
            assert(lseek_res >= 0);
        }
    } else {
        res = _ESPIPE;
    }
    unlock(&fd->lock);
    if (res > 0)
        inotify_fd(fd, IN_ACCESS_);
    res = io_scatter(&io, res);
    iov_record(&io, IOV_PREAD, res);
    io_vec_free(&io);
    return res;
}

dword_t sys_pwritev(fd_t fd_no, addr_t iovec_addr, dword_t iovec_count,
                    pos_arg_t pos_l, pos_arg_t pos_h) {
    off_t_ off = rw_pos(pos_l, pos_h);
    STRACE("pwritev(%d, %#x, %d, %lld)", fd_no, iovec_addr, iovec_count, (long long)off);
    struct fd *fd = f_get(fd_no);
    if (fd == NULL || (fd->flags & O_PATH_))
        return _EBADF;
    struct io_vec io;
    int err = io_vec_init(&io, iovec_addr, iovec_count);
    if (err)
        return err;
    iov_target(&io, fd);
    if (io_gather(&io)) {
        iov_record(&io, IOV_PWRITE, _EFAULT);
        io_vec_free(&io);
        return _EFAULT;
    }
    ssize_t res;
    lock(&fd->lock);
    if (fd->ops->pwrite) {
        res = fd->ops->pwrite(fd, io.buf, io.size, off);
        task_io_write_call(res);
    } else if (fd->ops->lseek && fd->ops->write) {
        off_t_ saved_off = fd->ops->lseek(fd, 0, LSEEK_CUR);
        if ((res = fd->ops->lseek(fd, off, LSEEK_SET)) >= 0) {
            res = fd->ops->write(fd, io.buf, io.size);
            task_io_write_call(res);
            off_t_ lseek_res = fd->ops->lseek(fd, saved_off, LSEEK_SET);
            assert(lseek_res >= 0);
        }
    } else {
        res = _ESPIPE;
    }
    unlock(&fd->lock);
    if (res > 0)
        inotify_fd(fd, IN_MODIFY_);
    iov_record(&io, IOV_PWRITE, res);
    io_vec_free(&io);
    return res;
}

// preadv2/pwritev2 — preadv/pwritev plus a per-call flags word. pos == -1
// means "use the current file position" (stream form: same as readv/writev).
// Bun reads tty/pipe stdin through preadv2(fd, iov, n, -1, 0) and treats a
// raw ENOSYS as a dead stream — it tears down stdin and Claude Code's UI
// stops seeing keys — so these must exist even though the flags they add are
// mostly hints for us.
#define RWF_HIPRI_  0x1
#define RWF_DSYNC_  0x2
#define RWF_SYNC_   0x4
#define RWF_NOWAIT_ 0x8
#define RWF_APPEND_ 0x10

dword_t sys_preadv2(fd_t fd_no, addr_t iovec_addr, dword_t iovec_count,
                    pos_arg_t pos_l, pos_arg_t pos_h, dword_t flags) {
    off_t_ off = rw_pos(pos_l, pos_h);
    STRACE("preadv2(%d, %#x, %d, %lld, %#x)", fd_no, iovec_addr, iovec_count, (long long)off, flags);
    if (flags & ~(RWF_HIPRI_|RWF_NOWAIT_))
        return _EOPNOTSUPP;
    if (flags & RWF_NOWAIT_) {
        // Don't block: if no data is ready right now, fail with EAGAIN the
        // way Linux does for a NOWAIT read that would sleep.
        struct fd *fd = f_get(fd_no);
        if (fd == NULL)
            return _EBADF;
        if (fd->ops->poll && !(fd->ops->poll(fd) & POLL_READ))
            return _EAGAIN;
    }
    if (off == -1)
        return sys_readv(fd_no, iovec_addr, iovec_count);
    return sys_preadv(fd_no, iovec_addr, iovec_count, pos_l, pos_h);
}

dword_t sys_pwritev2(fd_t fd_no, addr_t iovec_addr, dword_t iovec_count,
                     pos_arg_t pos_l, pos_arg_t pos_h, dword_t flags) {
    off_t_ off = rw_pos(pos_l, pos_h);
    STRACE("pwritev2(%d, %#x, %d, %lld, %#x)", fd_no, iovec_addr, iovec_count, (long long)off, flags);
    // DSYNC/SYNC are stronger durability than we provide anywhere else and
    // HIPRI is a hint; treat them all as best-effort. APPEND with an explicit
    // offset changes semantics, so refuse it rather than silently mis-write.
    if ((flags & RWF_APPEND_) && off != -1)
        return _EOPNOTSUPP;
    if (off == -1)
        return sys_writev(fd_no, iovec_addr, iovec_count);
    return sys_pwritev(fd_no, iovec_addr, iovec_count, pos_l, pos_h);
}

static int fd_ioctl(struct fd *fd, dword_t cmd, addr_t arg) {
    ssize_t size = -1;
    if (fd->ops->ioctl_size)
        size = fd->ops->ioctl_size(cmd);
    if (size < 0)
        return _ENOTTY;
    if (size == 0)
        return fd->ops->ioctl(fd, cmd, (void *) (long) arg);

    // praying that this won't break
    char buf[size];
    if (user_read(arg, buf, size))
        return _EFAULT;
    int res = fd->ops->ioctl(fd, cmd, buf);
    if (res < 0)
        return res;
    if (user_write(arg, buf, size))
        return _EFAULT;
    return res;
}

static int set_nonblock(struct fd *fd, addr_t nb_addr) {
    dword_t nonblock;
    if (user_get(nb_addr, nonblock))
        return _EFAULT;
    int flags = fd_getflags(fd);
    if (nonblock)
        flags |= O_NONBLOCK_;
    else
        flags &= ~O_NONBLOCK_;
    return fd_setflags(fd, flags);
}

#define FICLONE_ 0x40049409
#define FICLONERANGE_ 0x4020940d
#define FIDEDUPERANGE_ 0xc0189436

dword_t sys_ioctl(fd_t f, dword_t cmd, addr_t arg) {
    STRACE("ioctl(%d, 0x%x, 0x%llx)", f, cmd, (unsigned long long)arg);
    struct fd *fd = f_get_retained(f);
    if (fd == NULL)
        return _EBADF;

    dword_t res = 0;
    switch (cmd) {
        case FIONBIO_:
            res = set_nonblock(fd, arg);
            break;
        case FIOCLEX_:
            bit_set(f, current->files->cloexec);
            break;
        case FIONCLEX_:
            bit_clear(f, current->files->cloexec);
            break;
        // A clone or dedupe of a file's range: Linux's VFS takes them
        // (ioctl_file_clone), and a filesystem without reflinks says
        // EOPNOTSUPP, as ext4 does; iSH's have none. They were ENOTTY, which
        // CPython 3.14's Path.copy, trying FICLONE first, takes for an error
        // and fails with (test_pathlib's copy tests): from EOPNOTSUPP it
        // copies the bytes, as cp --reflink=auto does.
        case FICLONE_:
        case FICLONERANGE_:
        case FIDEDUPERANGE_:
            res = _EOPNOTSUPP;
            break;
        default:
            res = fd_ioctl(fd, cmd, arg);
            break;
    }
    fd_close(fd);
    return res;
}

dword_t sys_getcwd(addr_t buf_addr, dword_t size) {
    STRACE("getcwd(%#x, %#x)", buf_addr, size);
    lock(&current->fs->lock);
    struct fd *wd = current->fs->pwd;
    char pwd[MAX_PATH + 1];
    int err = generic_getpath(wd, pwd);
    unlock(&current->fs->lock);
    if (err < 0)
        return err;

    if (strlen(pwd) + 1 > size)
        return _ERANGE;
    size = strlen(pwd) + 1;
    char *buf = malloc(size);
    if (buf == NULL)
        return _ENOMEM;
    strcpy(buf, pwd);
    STRACE(" \"%.*s\"", size, buf);
    dword_t res = size;
    if (user_write(buf_addr, buf, size))
        res = _EFAULT;
    free(buf);
    return res;
}

static struct fd *open_dir(const char *path) {
    struct statbuf stat;
    int err = generic_statat(AT_PWD, path, &stat, true);
    if (err < 0)
        return ERR_PTR(err);
    if (!(stat.mode & S_IFDIR))
        return ERR_PTR(_ENOTDIR);

    return generic_open(path, O_RDONLY_, 0);
}

void fs_chdir(struct fs_info *fs, struct fd *fd) {
    lock(&fs->lock);
    fd_close(fs->pwd);
    fs->pwd = fd;
    unlock(&fs->lock);
}

dword_t sys_chdir(addr_t path_addr) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("chdir(\"%s\")", path);

    struct fd *dir = open_dir(path);
    if (IS_ERR(dir))
        return PTR_ERR(dir);
    fs_chdir(current->fs, dir);
    return 0;
}

dword_t sys_fchdir(fd_t f) {
    STRACE("fchdir(%d)", f);
    struct fd *dir = f_get(f);
    if (dir == NULL)
        return _EBADF;
    dir->refcount++;
    fs_chdir(current->fs, dir);
    return 0;
}

dword_t sys_chroot(addr_t path_addr) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("chroot(\"%s\")", path);

    struct fd *dir = open_dir(path);
    if (IS_ERR(dir))
        return PTR_ERR(dir);
    lock(&current->fs->lock);
    fd_close(current->fs->root);
    current->fs->root = dir;
    unlock(&current->fs->lock);
    return 0;
}

dword_t sys_umask(dword_t mask) {
    STRACE("umask(0%o)", mask);
    struct fs_info *fs = current->fs;
    lock(&fs->lock);
    mode_t_ old_umask = fs->umask;
    fs->umask = ((mode_t_) mask) & 0777;
    unlock(&fs->lock);
    return old_umask;
}

static int mount_statfs(struct mount *mount, struct statfsbuf *stat) {
    int err = 0;
    if (mount->fs->statfs)
        err = mount->fs->statfs(mount, stat);
    if (stat->type == 0)
        stat->type = mount->fs->magic;
    return err;
}

static int_t statfs_mount(struct mount *mount, addr_t buf_addr) {
    struct statfsbuf buf = {};
    int err = mount_statfs(mount, &buf);
    if (err < 0)
        return err;
    struct statfs_ out_buf = {
        .type = buf.type,
        .bsize = buf.bsize,
        .blocks = buf.blocks,
        .bfree = buf.bfree,
        .bavail = buf.bavail,
        .files = buf.files,
        .ffree = buf.ffree,
        .fsid = buf.fsid,
        .namelen = buf.namelen,
        .frsize = buf.frsize,
        .flags = buf.flags,
    };
    if (user_put(buf_addr, out_buf))
        return _EFAULT;
    return 0;
}

static int_t statfs64_mount(struct mount *mount, addr_t buf_addr) {
    struct statfsbuf buf = {};
    int err = mount_statfs(mount, &buf);
    if (err < 0)
        return err;
    struct statfs64_ out_buf = {
        .type = buf.type,
        .bsize = buf.bsize,
        .blocks = buf.blocks,
        .bfree = buf.bfree,
        .bavail = buf.bavail,
        .files = buf.files,
        .ffree = buf.ffree,
        .fsid = buf.fsid,
        .namelen = buf.namelen,
        .frsize = buf.frsize,
        .flags = buf.flags,
    };
    if (user_put(buf_addr, out_buf))
        return _EFAULT;
    return 0;
}

dword_t sys_statfs(addr_t path_addr, addr_t buf_addr) {
    char path_raw[MAX_PATH];
    if (user_read_string(path_addr, path_raw, sizeof(path_raw)))
        return _EFAULT;
    STRACE("statfs(\"%s\", %#x)", path_raw, buf_addr);
    char path[MAX_PATH];
    int err = path_normalize(AT_PWD, path_raw, path, N_SYMLINK_NOFOLLOW);
    if (err < 0)
        return err;
    struct mount *mount = mount_find(path);
    err = statfs_mount(mount, buf_addr);
    mount_release(mount);
    return err;
}

dword_t sys_statfs64(addr_t path_addr, dword_t buf_size, addr_t buf_addr) {
    char path_raw[MAX_PATH];
    if (user_read_string(path_addr, path_raw, sizeof(path_raw)))
        return _EFAULT;
    STRACE("statfs64(\"%s\", %d, %#x)", path_raw, buf_size, buf_addr);
    if (buf_size != sizeof(struct statfs64_))
        return _EINVAL;
    char path[MAX_PATH];
    int err = path_normalize(AT_PWD, path_raw, path, N_SYMLINK_NOFOLLOW);
    if (err < 0)
        return err;
    struct mount *mount = mount_find(path);
    err = statfs64_mount(mount, buf_addr);
    mount_release(mount);
    return err;
}

dword_t sys_fstatfs(fd_t f, addr_t buf_addr) {
    return statfs_mount(f_get(f)->mount, buf_addr);
}

dword_t sys_fstatfs64(fd_t f, addr_t buf_addr) {
    return statfs64_mount(f_get(f)->mount, buf_addr);
}

// ARM64 uses statfs (not statfs64) with a different structure layout
// The structure uses 64-bit fields throughout (LP64 ABI)
static int_t statfs_arm64_mount(struct mount *mount, addr_t buf_addr) {
    struct statfsbuf buf = {};
    int err = mount_statfs(mount, &buf);
    if (err < 0)
        return err;
    struct statfs_arm64_ out_buf = {
        .type = buf.type,
        .bsize = buf.bsize,
        .blocks = buf.blocks,
        .bfree = buf.bfree,
        .bavail = buf.bavail,
        .files = buf.files,
        .ffree = buf.ffree,
        .fsid = {buf.fsid & 0xFFFFFFFF, buf.fsid >> 32},
        .namelen = buf.namelen,
        .frsize = buf.frsize,
        .flags = buf.flags,
    };
    if (user_put(buf_addr, out_buf))
        return _EFAULT;
    return 0;
}

dword_t sys_statfs_arm64(addr_t path_addr, addr_t buf_addr) {
    char path_raw[MAX_PATH];
    if (user_read_string(path_addr, path_raw, sizeof(path_raw)))
        return _EFAULT;
    STRACE("statfs(\"%s\", %#llx)", path_raw, (unsigned long long)buf_addr);
    char path[MAX_PATH];
    int err = path_normalize(AT_PWD, path_raw, path, N_SYMLINK_NOFOLLOW);
    if (err < 0)
        return err;
    struct mount *mount = mount_find(path);
    err = statfs_arm64_mount(mount, buf_addr);
    mount_release(mount);
    return err;
}

dword_t sys_fstatfs_arm64(fd_t f, addr_t buf_addr) {
    STRACE("fstatfs(%d, %#llx)", f, (unsigned long long)buf_addr);
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    return statfs_arm64_mount(fd->mount, buf_addr);
}

dword_t sys_flock(fd_t f, dword_t operation) {
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    // TODO: POSIX doesn't allow flock to fail in this way. The check is here
    // because a segfault is worse.
    if (fd->mount->fs->flock == NULL)
        return _EBADF;
    return fd->mount->fs->flock(fd, operation);
}

static dword_t sys_utime_common(fd_t at_f, addr_t path_addr, struct timespec atime, struct timespec mtime, dword_t flags) {
    char path[MAX_PATH];
    if (path_addr != 0)
        if (user_read_string(path_addr, path, sizeof(path)))
            return _EFAULT;
    STRACE("utimensat(%d, %s, {{%lld, %lld}, {%lld, %lld}}, %d)", at_f, path,
            (long long)atime.tv_sec, (long long)atime.tv_nsec,
            (long long)mtime.tv_sec, (long long)mtime.tv_nsec, flags);
    // No path (futimens, utimensat(fd, NULL)): the fd's own file, as Linux's
    // do_futimes, any file. It was "." from the fd, which named a regular
    // file only by its path through it: ENOTDIR, now that a path from an fd
    // of no directory is (CPython's test_utime_with_fd).
    if (path_addr == 0) {
        if (at_f == AT_FDCWD_)
            return _EFAULT;
        struct fd *fd = f_get(at_f);
        if (fd == NULL)
            return _EBADF;
        return generic_futime(fd, atime, mtime);
    }
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;

    bool follow_links = flags & AT_SYMLINK_NOFOLLOW_ ? false : true;
    return generic_utime(at, path, atime, mtime, follow_links);
}

dword_t sys_utimensat(fd_t at_f, addr_t path_addr, addr_t times_addr, dword_t flags) {
    struct timespec atime;
    struct timespec mtime;
    if (times_addr == 0) {
        atime = mtime = timespec_now(CLOCK_REALTIME);
    } else {
        struct timespec_ times[2];
        if (user_get(times_addr, times))
            return _EFAULT;
        atime = convert_timespec(times[0]);
        mtime = convert_timespec(times[1]);
    }
    return sys_utime_common(at_f, path_addr, atime, mtime, flags);
}

dword_t sys_utimes(addr_t path_addr, addr_t times_addr) {
    struct timespec atime;
    struct timespec mtime;
    if (times_addr == 0) {
        atime = mtime = timespec_now(CLOCK_REALTIME);
    } else {
        struct timeval_ times[2];
        if (user_get(times_addr, times))
            return _EFAULT;
        atime = convert_timeval(times[0]);
        mtime = convert_timeval(times[1]);
    }
    return sys_utime_common(AT_FDCWD_, path_addr, atime, mtime, 0);
}

dword_t sys_utime(addr_t path_addr, addr_t times_addr) {
    struct timespec atime;
    struct timespec mtime;
    if (times_addr == 0) {
        atime = mtime = timespec_now(CLOCK_REALTIME);
    } else {
        struct utimbuf_ {
            time_t_ actime;
            time_t_ modtime;
        } times;
        if (user_get(times_addr, times))
            return _EFAULT;
        atime.tv_sec = times.actime;
        atime.tv_nsec = 0;
        mtime.tv_sec = times.modtime;
        mtime.tv_nsec = 0;
    }
    return sys_utime_common(AT_FDCWD_, path_addr, atime, mtime, 0);
}

static int generic_fsetattr(struct fd *fd, struct attr attr) {
    if (fd->mount->fs->fsetattr == NULL)
        return _EPERM;
    int err = fd->mount->fs->fsetattr(fd, attr);
    if (err >= 0)
        inotify_fd(fd, attr.type == attr_size ? IN_MODIFY_ : IN_ATTRIB_);
    return err;
}

dword_t sys_fchmod(fd_t f, dword_t mode) {
    STRACE("fchmod(%d, %o)", f, mode);
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    mode &= ~S_IFMT;
    return generic_fsetattr(fd, make_attr(mode, mode));
}

dword_t sys_fchmodat(fd_t at_f, addr_t path_addr, dword_t mode) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("fchmodat(%d, \"%s\", %o)", at_f, path, mode);
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;
    mode &= ~S_IFMT;
    return generic_setattrat(at, path, make_attr(mode, mode), true);
}

// fchmodat with flags (Linux 6.6): musl and apk try it first, and fall back
// on fchmodat when it is missing.
dword_t sys_fchmodat2(fd_t at_f, addr_t path_addr, dword_t mode, int_t flags) {
    if (flags & ~(AT_SYMLINK_NOFOLLOW_ | AT_EMPTY_PATH_))
        return _EINVAL;
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("fchmodat2(%d, \"%s\", %o, %#x)", at_f, path, mode, flags);
    if ((flags & AT_EMPTY_PATH_) && path[0] == '\0') {
        if (at_f != AT_FDCWD_)
            return sys_fchmod(at_f, mode);
        strcpy(path, ".");
    }
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;
    mode &= ~S_IFMT;
    bool follow_links = !(flags & AT_SYMLINK_NOFOLLOW_);
    if (!follow_links) {
        // As Linux: a symlink has no mode of its own to change.
        struct statbuf stat;
        int err = generic_statat(at, path, &stat, false);
        if (err < 0)
            return err;
        if (S_ISLNK(stat.mode))
            return _EOPNOTSUPP;
    }
    return generic_setattrat(at, path, make_attr(mode, mode), follow_links);
}

dword_t sys_chmod(addr_t path_addr, dword_t mode) {
    return sys_fchmodat(AT_FDCWD_, path_addr, mode);
}

dword_t sys_fchown32(fd_t f, uid_t_ owner, uid_t_ group) {
    STRACE("fchown(%d, %d, %d)", f, owner, group);
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    // a realfs file is asked as any (sys_fchownat)
    int err;
    if (owner != (uid_t) -1) {
        err = generic_fsetattr(fd, make_attr(uid, owner));
        if (err < 0)
            return err;
    }
    if (group != (uid_t) -1) {
        err = generic_fsetattr(fd, make_attr(gid, group));
        if (err < 0)
            return err;
    }
    return 0;
}

dword_t sys_fchownat(fd_t at_f, addr_t path_addr, dword_t owner, dword_t group, int flags) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("fchownat(%d, \"%s\", %d, %d, %d)", at_f, path, owner, group, flags);
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;
    // realfs is asked as any filesystem: its setattr takes the host's EPERM
    // for success, where it may not chown, and a host that may (iSH's Linux
    // CLI as root) chowns. It returned at once from a realfs directory fd
    // (and not from the cwd), and fchown of a realfs file did nothing.
    int err;
    bool follow_links = flags & AT_SYMLINK_NOFOLLOW_ ? false : true;
    // with nothing to change the path is still looked up, as Linux's
    // chown: a file that is not was success (CPython's test_chown)
    if (owner == (uid_t) -1 && group == (uid_t) -1) {
        struct statbuf stat;
        return generic_statat(at, path, &stat, follow_links);
    }
    if (owner != (uid_t) -1) {
        err = generic_setattrat(at, path, make_attr(uid, owner), follow_links);
        if (err < 0)
            return err;
    }
    if (group != (uid_t) -1) {
        err = generic_setattrat(at, path, make_attr(gid, group), follow_links);
        if (err < 0)
            return err;
    }
    return 0;
}

dword_t sys_chown32(addr_t path_addr, uid_t_ owner, uid_t_ group) {
    return sys_fchownat(AT_FDCWD_, path_addr, owner, group, 0);
}

dword_t sys_lchown(addr_t path_addr, uid_t_ owner, uid_t_ group) {
    return sys_fchownat(AT_FDCWD_, path_addr, owner, group, AT_SYMLINK_NOFOLLOW_);
}

// ARM64: 64-bit values passed in single registers
dword_t sys_truncate64(addr_t path_addr, off_t_ size) {
    STRACE("truncate64(%#x, %lld [0x%llx])", path_addr, (long long)size, (unsigned long long)size);
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    // relative to the cwd: NULL failed path_normalize's assert, and iSH
    // aborted on every truncate(2) of a path (CPython's test_posix)
    return generic_setattrat(AT_PWD, path, make_attr(size, size), true);
}

dword_t sys_ftruncate64(fd_t f, off_t_ size) {
    STRACE("ftruncate64(%d, %lld [0x%llx])", f, (long long)size, (unsigned long long)size);
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    return generic_fsetattr(fd, make_attr(size, size));
}

dword_t sys_fallocate(fd_t f, dword_t UNUSED(mode), off_t_ offset, off_t_ len) {
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    struct statbuf statbuf;
    int err = fd->mount->fs->fstat(fd, &statbuf);
    if (err < 0)
        return err;
    if ((uint64_t) offset + (uint64_t) len > statbuf.size)
        return generic_fsetattr(fd, make_attr(size, offset + len));
    return 0;
}

dword_t sys_mkdirat(fd_t at_f, addr_t path_addr, mode_t_ mode) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("mkdirat(%d, %s, 0%o)", at_f, path, mode);
    struct fd *at = at_fd(at_f, path);
    if (at == NULL)
        return _EBADF;
    apply_umask(&mode);
    mode &= 0777;
    return generic_mkdirat(at, path, mode);
}

dword_t sys_mkdir(addr_t path_addr, mode_t_ mode) {
    return sys_mkdirat(AT_FDCWD_, path_addr, mode);
}

dword_t sys_rmdir(addr_t path_addr) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("rmdir(%s)", path);
    return generic_rmdirat(AT_PWD, path);
}

dword_t sys_fsync(fd_t f) {
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;
    int err = 0;
    if (fd->ops->fsync)
        err = fd->ops->fsync(fd);
    return err;
}

// a few stubs
dword_t sys_sendfile(fd_t out_fd, fd_t in_fd, addr_t offset_addr, dword_t count) {
    return sys_sendfile64(out_fd, in_fd, offset_addr, count);
}
// What a copy between files read and wrote, for inotify
static void inotify_copy(fd_t in_fd, fd_t out_fd) {
    struct fd *in = f_get(in_fd);
    struct fd *out = f_get(out_fd);
    if (in != NULL)
        inotify_fd(in, IN_ACCESS_);
    if (out != NULL)
        inotify_fd(out, IN_MODIFY_);
}

static dword_t sendfile_copy(fd_t out_fd, fd_t in_fd, addr_t offset_addr, dword_t count);
dword_t sys_sendfile64(fd_t out_fd, fd_t in_fd, addr_t offset_addr, dword_t count) {
    dword_t res = sendfile_copy(out_fd, in_fd, offset_addr, count);
    if ((int_t) res > 0)
        inotify_copy(in_fd, out_fd);
    // a read call and a write call, as Linux's do_sendfile counts it
    task_io_read_call((int_t) res);
    task_io_write_call((int_t) res);
    return res;
}
static dword_t sendfile_copy(fd_t out_fd, fd_t in_fd, addr_t offset_addr, dword_t count) {
    STRACE("sendfile64(%d, %d, 0x%x, %d)", out_fd, in_fd, offset_addr, count);
    struct fd *in = f_get(in_fd);
    if (in == NULL)
        return _EBADF;
    struct fd *out = f_get(out_fd);
    if (out == NULL)
        return _EBADF;
    if (!in->ops->read && !in->ops->pread)
        return _EINVAL;
    if (!out->ops->write)
        return _EINVAL;

    off_t_ offset = -1;
    if (offset_addr != 0) {
        if (user_get(offset_addr, offset))
            return _EFAULT;
    }

    size_t remaining = count;
    size_t total = 0;
    char buf[4096];
    while (remaining > 0) {
        size_t chunk = remaining < sizeof(buf) ? remaining : sizeof(buf);
        ssize_t nread;
        if (offset_addr != 0) {
            if (!in->ops->pread)
                return _EINVAL;
            nread = in->ops->pread(in, buf, chunk, offset);
        } else {
            if (in->ops->read) {
                nread = in->ops->read(in, buf, chunk);
            } else {
                nread = in->ops->pread(in, buf, chunk, in->offset);
                if (nread > 0)
                    in->offset += nread;
            }
        }
        if (nread < 0)
            return total > 0 ? (dword_t) total : (dword_t) nread;
        if (nread == 0)
            break;

        ssize_t nwritten = out->ops->write(out, buf, nread);
        if (nwritten < 0)
            return total > 0 ? (dword_t) total : (dword_t) nwritten;

        total += nwritten;
        remaining -= nwritten;
        if (offset_addr != 0)
            offset += nwritten;

        if (nwritten < nread)
            break;
    }

    if (offset_addr != 0) {
        if (user_put(offset_addr, offset))
            return _EFAULT;
    }
    return total;
}
// splice, as Linux's, by a copy through a buffer (there are no pipe buffers
// to move): up to count bytes, at most 64KB, from in to out, one of them a
// pipe (else EINVAL). An offset given is a file's (a pipe's is ESPIPE): read
// or written at, and moved on, the fd's own position kept. With
// SPLICE_F_NONBLOCK a pipe end not ready is EAGAIN. What is read from a file
// and not written is not taken: its position goes back by it. It was EINVAL
// of anything (CPython's test_os, test_splice and its offsets; Go copies
// between a socket and a pipe with it).
#define SPLICE_F_NONBLOCK_ 0x2
dword_t sys_splice(fd_t in_fd, addr_t in_off_addr, fd_t out_fd, addr_t out_off_addr, dword_t count, dword_t flags) {
    STRACE("splice(%d, %#x, %d, %#x, %u, %#x)", in_fd, in_off_addr, out_fd, out_off_addr, count, flags);
    struct fd *in = f_get(in_fd);
    struct fd *out = f_get(out_fd);
    if (in == NULL || out == NULL)
        return _EBADF;
    bool in_pipe = S_ISFIFO(in->type), out_pipe = S_ISFIFO(out->type);
    if (!in_pipe && !out_pipe)
        return _EINVAL;
    if ((in_pipe && in_off_addr != 0) || (out_pipe && out_off_addr != 0))
        return _ESPIPE;
    off_t_ in_off = 0, out_off = 0;
    if (in_off_addr != 0 && user_get(in_off_addr, in_off))
        return _EFAULT;
    if (out_off_addr != 0 && user_get(out_off_addr, out_off))
        return _EFAULT;
    if (in_off < 0 || out_off < 0)
        return _EINVAL;
    if (count == 0)
        return 0;
    if (flags & SPLICE_F_NONBLOCK_) {
        if (in_pipe && in->ops->poll != NULL && !(in->ops->poll(in) & POLL_READ))
            return _EAGAIN;
        if (out_pipe && out->ops->poll != NULL && !(out->ops->poll(out) & POLL_WRITE))
            return _EAGAIN;
    }

    size_t chunk = count < 65536 ? count : 65536;
    char *buf = malloc(chunk);
    if (buf == NULL)
        return _ENOMEM;
    ssize_t nread;
    if (in_off_addr != 0)
        nread = in->ops->pread != NULL ? in->ops->pread(in, buf, chunk, in_off) : _ESPIPE;
    else
        nread = in->ops->read != NULL ? in->ops->read(in, buf, chunk) : _EINVAL;
    if (nread <= 0) {
        free(buf);
        return nread;
    }
    ssize_t written = 0;
    while (written < nread) {
        ssize_t n;
        if (out_off_addr != 0)
            n = out->ops->pwrite != NULL ? out->ops->pwrite(out, buf + written, nread - written, out_off + written) : _ESPIPE;
        else
            n = out->ops->write != NULL ? out->ops->write(out, buf + written, nread - written) : _EINVAL;
        if (n <= 0) {
            if (written == 0) {
                free(buf);
                // nothing taken from a file read at its own position
                if (!in_pipe && in_off_addr == 0 && in->ops->lseek != NULL)
                    in->ops->lseek(in, -nread, LSEEK_CUR);
                return n < 0 ? n : _EIO;
            }
            break;
        }
        written += n;
    }
    free(buf);
    if (!in_pipe && in_off_addr == 0 && written < nread && in->ops->lseek != NULL)
        in->ops->lseek(in, written - nread, LSEEK_CUR);
    if (in_off_addr != 0) {
        in_off += written;
        if (user_put(in_off_addr, in_off))
            return _EFAULT;
    }
    if (out_off_addr != 0) {
        out_off += written;
        if (user_put(out_off_addr, out_off))
            return _EFAULT;
    }
    return written;
}
static dword_t copy_file_range_copy(fd_t in_fd, addr_t in_off_addr, fd_t out_fd,
        addr_t out_off_addr, dword_t len, uint_t flags);
dword_t sys_copy_file_range(fd_t in_fd, addr_t in_off_addr, fd_t out_fd,
        addr_t out_off_addr, dword_t len, uint_t flags) {
    dword_t res = copy_file_range_copy(in_fd, in_off_addr, out_fd, out_off_addr, len, flags);
    if ((int_t) res > 0)
        inotify_copy(in_fd, out_fd);
    // as Linux's vfs_copy_file_range counts it
    task_io_read_call((int_t) res);
    task_io_write_call((int_t) res);
    return res;
}
static dword_t copy_file_range_copy(fd_t in_fd, addr_t in_off_addr, fd_t out_fd,
        addr_t out_off_addr, dword_t len, uint_t flags) {
    STRACE("copy_file_range(%d, 0x%x, %d, 0x%x, %d, %d)", in_fd, in_off_addr, out_fd, out_off_addr, len, flags);
    if (flags != 0)
        return _EINVAL;
    struct fd *in = f_get(in_fd);
    if (in == NULL)
        return _EBADF;
    struct fd *out = f_get(out_fd);
    if (out == NULL)
        return _EBADF;
    if (!in->ops->read && !in->ops->pread)
        return _EINVAL;
    if (!out->ops->write && !out->ops->pwrite)
        return _EINVAL;

    off_t_ in_off = -1, out_off = -1;
    if (in_off_addr != 0) {
        if (user_get(in_off_addr, in_off))
            return _EFAULT;
    }
    if (out_off_addr != 0) {
        if (user_get(out_off_addr, out_off))
            return _EFAULT;
    }

    char buf[4096];
    dword_t remaining = len, total = 0;
    while (remaining > 0) {
        size_t chunk = remaining < sizeof(buf) ? remaining : sizeof(buf);
        ssize_t nread;
        if (in_off >= 0) {
            if (in->ops->pread) {
                do { nread = in->ops->pread(in, buf, chunk, in_off); } while (nread == _EINTR);
            } else {
                do { nread = in->ops->read(in, buf, chunk); } while (nread == _EINTR);
            }
            if (nread > 0) in_off += nread;
        } else {
            if (in->ops->read) {
                do { nread = in->ops->read(in, buf, chunk); } while (nread == _EINTR);
            } else {
                do { nread = in->ops->pread(in, buf, chunk, in->offset); } while (nread == _EINTR);
                if (nread > 0) in->offset += nread;
            }
        }
        if (nread <= 0) {
            if (nread < 0 && total == 0) return nread;
            break;
        }

        ssize_t nwritten;
        if (out_off >= 0) {
            if (out->ops->pwrite) {
                do { nwritten = out->ops->pwrite(out, buf, nread, out_off); } while (nwritten == _EINTR);
            } else {
                do { nwritten = out->ops->write(out, buf, nread); } while (nwritten == _EINTR);
            }
            if (nwritten > 0) out_off += nwritten;
        } else {
            if (out->ops->write) {
                do { nwritten = out->ops->write(out, buf, nread); } while (nwritten == _EINTR);
            } else {
                do { nwritten = out->ops->pwrite(out, buf, nread, out->offset); } while (nwritten == _EINTR);
                if (nwritten > 0) out->offset += nwritten;
            }
        }
        if (nwritten <= 0) {
            if (nwritten < 0 && total == 0) return nwritten;
            break;
        }
        total += nwritten;
        remaining -= nwritten;
        if (nwritten < nread)
            break;
    }

    if (in_off_addr != 0) {
        if (user_put(in_off_addr, in_off))
            return _EFAULT;
    }
    if (out_off_addr != 0) {
        if (user_put(out_off_addr, out_off))
            return _EFAULT;
    }
    return total;
}

dword_t sys_xattr_stub(addr_t UNUSED(path_addr), addr_t UNUSED(name_addr),
        addr_t UNUSED(value_addr), dword_t UNUSED(size), dword_t UNUSED(flags)) {
    return _ENOTSUP;
}

// ARM64: posix_fadvise64 (syscall 223)
// Advises the kernel about file access patterns.
// Since we don't do kernel I/O optimization, we can safely ignore these hints.
dword_t sys_fadvise64(fd_t f, uint64_t offset, uint64_t len, dword_t advice) {
    STRACE("fadvise64(%d, %llu, %llu, %d)", f, offset, len, advice);

    // Validate file descriptor
    struct fd *fd = f_get(f);
    if (fd == NULL)
        return _EBADF;

    // All advice values are valid hints that we simply ignore
    // POSIX_FADV_NORMAL, POSIX_FADV_SEQUENTIAL, POSIX_FADV_RANDOM,
    // POSIX_FADV_NOREUSE, POSIX_FADV_WILLNEED, POSIX_FADV_DONTNEED

    return 0;  // Success - hint acknowledged (and ignored)
}

// ARM64: mincore (syscall 232): which pages of [addr, addr + length) are in
// memory, as Linux's: those with bytes behind them, not a lazy reservation's
// untouched page; EINVAL for addr off a page, ENOMEM where a page is not
// mapped or past the address space (whose high bits PT_INDEX would drop). It
// said every page of every range was there: gnulib's stack probing (c-stack,
// in GNU grep), which goes page by page until mincore fails, went on and on,
// a grep at 99% CPU for 35 minutes in mincore of 0x1992f45bfe000
// (2026-11-30).
dword_t sys_mincore(addr_t addr, dword_t length, addr_t vec_addr) {
    STRACE("mincore(%#llx, %u, %#llx)", (unsigned long long) addr, length, (unsigned long long) vec_addr);
    if (PGOFFSET(addr) != 0)
        return _EINVAL;
    pages_t pages = PAGE_ROUND_UP(length);
    if (pages == 0)
        return 0;
    if (PAGE(addr) > USER_ADDR_MAX_PAGE || pages > USER_ADDR_MAX_PAGE + 1 - PAGE(addr))
        return _ENOMEM;
    unsigned char *vec = malloc(pages);
    if (vec == NULL)
        return _ENOMEM;
    struct mem *mem = current->mem;
    read_wrlock(&mem->lock);
    for (pages_t i = 0; i < pages; i++) {
        struct pt_entry *pt = mem_pt(mem, PAGE(addr) + i);
        if (pt == NULL && mem_find_reservation(mem, PAGE(addr) + i) == NULL) {
            read_wrunlock(&mem->lock);
            free(vec);
            return _ENOMEM;
        }
        vec[i] = pt != NULL && pt->data != NULL;
    }
    read_wrunlock(&mem->lock);
    int err = user_write(vec_addr, vec, pages) ? _EFAULT : 0;
    free(vec);
    return err;
}
