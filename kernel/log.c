#include <stdio.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include <syslog.h>
#if LOG_HANDLER_NSLOG
#include <CoreFoundation/CoreFoundation.h>
#endif
#if LOG_HANDLER_OS_LOG
#include <os/log.h>
#endif
#include "kernel/calls.h"
#include "util/sync.h"
#include "util/fifo.h"
#include "kernel/task.h"
#include "misc.h"
#include "platform/platform.h"

#define LOG_BUF_SHIFT 20
static char log_buffer[1 << LOG_BUF_SHIFT];
static struct fifo log_buf = FIFO_INIT(log_buffer);
static size_t log_max_since_clear = 0;
static lock_t log_lock = LOCK_INITIALIZER;

#define SYSLOG_ACTION_CLOSE_ 0
#define SYSLOG_ACTION_OPEN_ 1
#define SYSLOG_ACTION_READ_ 2
#define SYSLOG_ACTION_READ_ALL_ 3
#define SYSLOG_ACTION_READ_CLEAR_ 4
#define SYSLOG_ACTION_CLEAR_ 5
#define SYSLOG_ACTION_CONSOLE_OFF_ 6
#define SYSLOG_ACTION_CONSOLE_ON_ 7
#define SYSLOG_ACTION_CONSOLE_LEVEL_ 8
#define SYSLOG_ACTION_SIZE_UNREAD_ 9
#define SYSLOG_ACTION_SIZE_BUFFER_ 10

static int syslog_read(addr_t buf_addr, int_t len, int flags) {
    if (len < 0)
        return _EINVAL;
    if (flags & FIFO_LAST) {
        if ((size_t) len > log_max_since_clear)
            len = log_max_since_clear;
    } else {
        if ((size_t) len > fifo_capacity(&log_buf))
            len = fifo_capacity(&log_buf);
    }
    char *buf = malloc(len);
    fifo_read(&log_buf, buf, len, flags);
    int fail = user_write(buf_addr, buf, len);
    free(buf);
    if (fail)
        return _EFAULT;
    return len;
}

static int do_syslog(int type, addr_t buf_addr, int_t len) {
    int res;
    switch (type) {
        case SYSLOG_ACTION_READ_:
            return syslog_read(buf_addr, len, 0);
        case SYSLOG_ACTION_READ_ALL_:
            return syslog_read(buf_addr, len, FIFO_LAST | FIFO_PEEK);

        case SYSLOG_ACTION_READ_CLEAR_:
            res = syslog_read(buf_addr, len, FIFO_LAST | FIFO_PEEK);
            if (res < 0)
                return res;
            fallthrough;
        case SYSLOG_ACTION_CLEAR_:
            log_max_since_clear = 0;
            return 0;

        case SYSLOG_ACTION_SIZE_UNREAD_:
            return fifo_size(&log_buf);
        case SYSLOG_ACTION_SIZE_BUFFER_:
            return fifo_capacity(&log_buf);

        case SYSLOG_ACTION_CLOSE_:
        case SYSLOG_ACTION_OPEN_:
        case SYSLOG_ACTION_CONSOLE_OFF_:
        case SYSLOG_ACTION_CONSOLE_ON_:
        case SYSLOG_ACTION_CONSOLE_LEVEL_:
            return 0;
        default:
            return _EINVAL;
    }
}
int_t sys_syslog(int_t type, addr_t buf_addr, int_t len) {
    lock(&log_lock);
    int retval = do_syslog(type, buf_addr, len);
    unlock(&log_lock);
    return retval;
}

// The log kept in a file too (log_keep()), for the next run to read
// (/proc/ish/dmesg_previous) however this one ends: an app crash, a JIT
// fault's kill, iOS's (2026-11-29: what the kernel said before a crash went
// with the process). The file is mapped shared and written as the ring is, so
// what was written is the file's, in the system's cache, as the process ends.
// A header, then a ring of KEEP_SIZE bytes, written at written % KEEP_SIZE.
#define KEEP_SIZE ((size_t) 1 << LOG_BUF_SHIFT)
#define KEEP_MAGIC 0x31706565676f6c69ull   // "ilogeep1"
struct log_keep_header {
    uint64_t magic;
    uint64_t written;
};
static struct log_keep_header *keep;   // log_lock
static char *keep_previous_path;

void log_keep(const char *path, const char *previous_path) {
    // the run before's, for this one to read
    if (rename(path, previous_path) < 0 && errno != ENOENT)
        printk("kernel log: %s not kept as %s: %s\n", path, previous_path, strerror(errno));
    keep_previous_path = strdup(previous_path);
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        printk("kernel log: %s not opened: %s\n", path, strerror(errno));
        return;
    }
    size_t size = sizeof(struct log_keep_header) + KEEP_SIZE;
    void *map = ftruncate(fd, (off_t) size) < 0 ? MAP_FAILED
                                               : mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    int error = errno;
    close(fd);
    if (map == MAP_FAILED) {
        printk("kernel log: %s not mapped: %s\n", path, strerror(error));
        return;
    }
    lock(&log_lock);
    keep = map;
    keep->magic = KEEP_MAGIC;
    keep->written = 0;
    unlock(&log_lock);
}

static void keep_append(const char *msg, size_t len) {
    if (keep == NULL)
        return;
    char *ring = (char *) (keep + 1);
    for (size_t done = 0; done < len;) {
        size_t at = (size_t) ((keep->written + done) % KEEP_SIZE);
        size_t n = len - done < KEEP_SIZE - at ? len - done : KEEP_SIZE - at;
        memcpy(ring + at, msg + done, n);
        done += n;
    }
    keep->written += len;
}

int log_previous(char **text, size_t *size) {
    if (keep_previous_path == NULL)
        return _ENODEV;
    int fd = open(keep_previous_path, O_RDONLY);
    if (fd < 0)
        return errno == ENOENT ? _ENOENT : _EIO;
    struct log_keep_header header;
    char *ring = malloc(KEEP_SIZE);
    int err = 0;
    if (read(fd, &header, sizeof(header)) != (ssize_t) sizeof(header) || header.magic != KEEP_MAGIC ||
            read(fd, ring, KEEP_SIZE) != (ssize_t) KEEP_SIZE)
        err = _EIO;
    close(fd);
    if (err < 0) {
        free(ring);
        return err;
    }
    // the oldest byte first: past the ring's end, where it is written next
    size_t length = header.written < KEEP_SIZE ? (size_t) header.written : KEEP_SIZE;
    size_t start = header.written < KEEP_SIZE ? 0 : (size_t) (header.written % KEEP_SIZE);
    *text = malloc(length);
    memcpy(*text, ring + start, length - start);
    memcpy(*text + length - start, ring, start);
    *size = length;
    free(ring);
    return 0;
}

static void log_buf_append(const char *msg) {
    keep_append(msg, strlen(msg));
    fifo_write(&log_buf, msg, strlen(msg), FIFO_OVERWRITE);
    log_max_since_clear += strlen(msg);
    if (log_max_since_clear > fifo_capacity(&log_buf))
        log_max_since_clear = fifo_capacity(&log_buf);
}
static void log_line(const char *line);
static void output_line(const char *line) {
    // send it to stdout or wherever
    log_line(line);
    // add it to the circular buffer
    log_buf_append(line);
    log_buf_append("\n");
}

void ish_vprintk(const char *msg, va_list args) {
    // format the message
    // I'm trusting you to not pass an absurdly long message
    static __thread char buf[16384] = "";
    static __thread size_t buf_size = 0;
    buf_size += vsprintf(buf + buf_size, msg, args);

    // output up to the last newline, leave the rest in the buffer
    lock(&log_lock);
    char *b = buf;
    char *p;
    while ((p = strchr(b, '\n')) != NULL) {
        *p = '\0';
        output_line(b);
        *p = '\n';
        buf_size -= p + 1 - b;
        b = p + 1;
    }
    unlock(&log_lock);
    memmove(buf, b, strlen(b) + 1);
}
void ish_printk(const char *msg, ...) {
    va_list args;
    va_start(args, msg);
    ish_vprintk(msg, args);
    va_end(args);
}

#if LOG_HANDLER_DPRINTF
#define NEWLINE "\r\n"
static void log_line(const char *line) {
    struct iovec output[2] = {{(void *) line, strlen(line)}, {"\n", 1}};
    writev(666, output, 2);
}
#elif LOG_HANDLER_NSLOG
static void log_line(const char *line) {
    extern void NSLog(CFStringRef msg, ...);
    NSLog(CFSTR("%s"), line);
}
#elif LOG_HANDLER_SYSLOG
static void log_line(const char *line) {
    syslog(LOG_DEBUG, "%s", line);
}
#elif LOG_HANDLER_OS_LOG
static void log_line(const char *line) {
    os_log_fault(OS_LOG_DEFAULT, "%s", line);
}
#elif LOG_HANDLER_STDERR
static void log_line(const char *line) {
    fprintf(stderr, "%s\n", line);
}
#endif

static void default_die_handler(const char *msg) {
    printk("%s\n", msg);
}
void (*die_handler)(const char *msg) = default_die_handler;
_Noreturn void die(const char *msg, ...);
void die(const char *msg, ...) {
    va_list args;
    va_start(args, msg);
    char buf[4096];
    vsprintf(buf, msg, args);
    die_handler(buf);
    abort();
    va_end(args);
}

// Out of host memory, nothing can be reported in a way that needs any: not
// printk (NSLog allocates), not die (the app's handler builds an NSException
// and its message frames). The numbers go in the registers of a trap, which
// the crash report keeps whatever the memory: x0 the bytes asked for, x1 what
// the OS still lets the app take (os_proc_available_memory: 0 is its limit
// met, 0 too where there is none), x2 the app's footprint, x3 its host
// mappings, x4 malloc's bytes in use, x5 what was being allocated (a string:
// the frame that called says it too), x6 errno (ENOMEM, 12, for both a limit
// met and no address space left). The same goes to stderr, for the CLI, from
// the stack.
void host_out_of_memory(const char *what, size_t size) {
    int error = errno;
    struct host_memory m = get_host_memory();
    char line[256];
    int n = snprintf(line, sizeof(line), "host out of memory: %zu bytes for %s (errno %d); the OS lets the app take "
                     "%llu more, footprint %llu, %llu mappings, malloc in use %llu\n", size, what, error,
                     (unsigned long long) m.available, (unsigned long long) m.footprint,
                     (unsigned long long) m.mappings, (unsigned long long) m.malloc_in_use);
    write(2, line, n < (int) sizeof(line) ? n : (int) sizeof(line) - 1);
#if defined(__aarch64__)
    register uint64_t x0 __asm__("x0") = size;
    register uint64_t x1 __asm__("x1") = m.available;
    register uint64_t x2 __asm__("x2") = m.footprint;
    register uint64_t x3 __asm__("x3") = m.mappings;
    register uint64_t x4 __asm__("x4") = m.malloc_in_use;
    register const char *x5 __asm__("x5") = what;
    register uint64_t x6 __asm__("x6") = (uint64_t) error;
    __asm__ volatile("brk #0x4f4d" :: "r"(x0), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5), "r"(x6));   // 'OM'
#endif
    abort();
}

// fun little utility function
int current_pid(void) {
    if (current)
        return current->pid;
    return -1;
}
