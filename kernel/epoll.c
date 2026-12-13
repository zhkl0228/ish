#include <sys/stat.h>
#include "kernel/calls.h"
#include "fs/poll.h"

static struct fd_ops epoll_ops;

fd_t sys_epoll_create(int_t flags) {
    STRACE("epoll_create(%#x)", flags);
    if (flags & ~(O_CLOEXEC_))
        return _EINVAL;

    struct fd *fd = adhoc_fd_create(&epoll_ops);
    if (fd == NULL)
        return _ENOMEM;
    struct poll *poll = poll_create();
    if (IS_ERR(poll))
        return PTR_ERR(poll);
    fd->epollfd.poll = poll;
    fd->real_fd = poll->real.fd;
    poll->epoll_fd = fd;
    return f_install(fd, flags);
}
fd_t sys_epoll_create0(void) {
    return sys_epoll_create(0);
}

struct epoll_event_ {
    uint32_t events;
    uint32_t __pad;
    uint64_t data;
}
;

#define EPOLL_CTL_ADD_ 1
#define EPOLL_CTL_DEL_ 2
#define EPOLL_CTL_MOD_ 3
#define EPOLLET_ (1 << 31)
#define EPOLLONESHOT_ (1 << 30)

static int epoll_ctl_held(struct fd *epoll, int_t op, struct fd *fd, fd_t f, addr_t event_addr);

int_t sys_epoll_ctl(fd_t epoll_f, int_t op, fd_t f, addr_t event_addr) {
    STRACE("epoll_ctl(%d, %d, %d, %#x)", epoll_f, op, f, event_addr);
    // [T-ish-poll-member-race] Both fds are held for the whole call: a
    // concurrent close() of either number used to free the epoll set (or the
    // member) while this call was adding to it.
    struct fd *epoll = f_get_retained(epoll_f);
    if (epoll == NULL)
        return _EBADF;
    if (epoll->ops != &epoll_ops) {
        fd_close(epoll);
        return _EINVAL;
    }
    struct fd *fd = f_get_retained(f);
    if (fd == NULL) {
        fd_close(epoll);
        return _EBADF;
    }
    int err = epoll_ctl_held(epoll, op, fd, f, event_addr);
    fd_close(fd);
    fd_close(epoll);
    return err;
}

// Serialize links between epolls so two simultaneous ADDs cannot both
// pass the cycle check. Removing a link can only shorten a path.
static lock_t nesting_lock = LOCK_INITIALIZER;
#define EPOLL_MAX_DEPTH 5 // Four links between epoll fds.

// Count epoll fds along the longest path. Downward, each set lock pins
// its members until poll_cleanup_fd. Upward, each fd's poll_lock pins
// its parents until poll_destroy. Never mix the two walks' locks.
static int epoll_depth(struct fd *fd, struct fd *target, bool up) {
    if (fd == target)
        return EPOLL_MAX_DEPTH;
    struct poll *poll = fd->epollfd.poll;
    lock_t *guard = up ? &fd->poll_lock : &poll->lock;
    lock(guard);
    int depth = 1;
    struct poll_fd *pfd;
    if (up) {
        list_for_each_entry(&fd->poll_fds, pfd, polls) {
            struct fd *parent = pfd->poll->epoll_fd;
            if (parent) {
                int path = 1 + epoll_depth(parent, target, true);
                if (path > depth)
                    depth = path;
            }
        }
    } else {
        list_for_each_entry(&poll->poll_fds, pfd, fds) {
            if (pfd->fd->ops == &epoll_ops) {
                int path = 1 + epoll_depth(pfd->fd, target, false);
                if (path > depth)
                    depth = path;
            }
        }
    }
    unlock(guard);
    return depth;
}

static int epoll_ctl_held(struct fd *epoll, int_t op, struct fd *fd, fd_t f, addr_t event_addr) {
    if (epoll == fd)
        return _EINVAL;
    // Regular files (and directories) are not pollable: they are always
    // "ready", so Linux rejects adding them to an epoll set with EPERM. iSH
    // used to accept them, which makes bun's fs.WriteStream take its polling
    // path (instead of the EPERM fallback) and then throw EEXIST on the second
    // registration of the same fd. Match Linux and reject with EPERM.
    if (op == EPOLL_CTL_ADD_ && (S_ISREG(fd->type) || S_ISDIR(fd->type)))
        return _EPERM;

    if (op == EPOLL_CTL_DEL_)
        return poll_del_fd(epoll->epollfd.poll, fd, f);

    struct epoll_event_ event;
    if (user_get(event_addr, event))
        return _EFAULT;
    STRACE(" {events: %#x, data: %#x}", event.events, event.data);

    struct poll *poll = epoll->epollfd.poll;
    union poll_fd_info info = {.num = event.data};
    if (op != EPOLL_CTL_ADD_)
        return poll_mod_fd(poll, fd, f, event.events, info);
    if (fd->ops != &epoll_ops)
        return poll_add_fd(poll, fd, f, event.events, info);

    lock(&nesting_lock);
    int depth = epoll_depth(fd, epoll, false) + epoll_depth(epoll, NULL, true);
    int err = depth > EPOLL_MAX_DEPTH ? _ELOOP : poll_add_fd(poll, fd, f, event.events, info);
    unlock(&nesting_lock);
    return err;
}

struct epoll_context {
    struct epoll_event_ *events;
    int n;
    int max_events;
};

static int epoll_callback(void *context, int types, union poll_fd_info info) {
    struct epoll_context *c = context;
    if (c->n >= c->max_events)
        return 0;
    c->events[c->n++] = (struct epoll_event_) {.events = types, .data = info.num};
    return 1;
}

static int epoll_wait_held(struct fd *epoll, addr_t events_addr, int_t max_events, int_t timeout);

int_t sys_epoll_wait(fd_t epoll_f, addr_t events_addr, int_t max_events, int_t timeout) {
    STRACE("epoll_wait(%d, %#x, %d, %d)", epoll_f, events_addr, max_events, timeout);
    // [T-ish-poll-member-race] Held across the wait: poll_wait() drops
    // poll->lock while it sleeps, and a close(epfd) from another thread then
    // freed the set under the sleeper, which woke up writing into it.
    struct fd *epoll = f_get_retained(epoll_f);
    if (epoll == NULL)
        return _EBADF;
    int res = epoll->ops == &epoll_ops
        ? epoll_wait_held(epoll, events_addr, max_events, timeout)
        : _EINVAL;
    fd_close(epoll);
    return res;
}

static int epoll_wait_held(struct fd *epoll, addr_t events_addr, int_t max_events, int_t timeout) {
    struct timespec timeout_ts;
    if (timeout >= 0) {
        timeout_ts.tv_sec = timeout / 1000;
        timeout_ts.tv_nsec = (timeout % 1000) * 1000000;
    }
    if (max_events <= 0)
        return _EINVAL;
    struct epoll_event_ events[max_events];

    struct epoll_context context = {.events = events, .n = 0, .max_events = max_events};
    STRACE("...\n");
    { extern char *getenv(const char *);
      static addr_t wa = 1;
      if (wa == 1) { const char *e = getenv("ISH_EPOLL_WATCH_MUTEX"); wa = e ? strtoull(e,NULL,16) : 0; }
      if (wa) {
          dword_t mv = 0; dword_t *vp = mem_ptr(current->mem, wa, MEM_READ); if (vp) mv = *vp;
          if (mv != 0) {  // only log when the watched mutex is held
              fprintf(stderr, "[epoll] pid=%d enters epoll_wait timeout=%d while mutex 0x%llx = 0x%x; members:\n",
                      current->pid, timeout, (unsigned long long)wa, mv);
              extern void poll_dump_members(struct poll *p);
              poll_dump_members(epoll->epollfd.poll);
          }
      } }
    int res = poll_wait(epoll->epollfd.poll, epoll_callback, &context, timeout < 0 ? NULL : &timeout_ts);
    STRACE("%d end epoll_wait", current->pid);
    if (res >= 0) {
        for (int i = 0; i < res; i++) {
            STRACE(" {events: %#x, data: %#x}", events[i].events, events[i].data);
        }
        if (user_write(events_addr, events, sizeof(struct epoll_event_) * res))
            return _EFAULT;
    } else if (res != _EINTR) {
        // Host-level errors from kqueue/kevent should not propagate to the guest
        // as unexpected errnos. libuv asserts that epoll_pwait only fails with
        // EINTR; anything else (EBADF from kqueue race, etc.) crashes the guest.
        // Convert to EINTR so the guest's event loop retries gracefully.
        printk("epoll_wait: converting error %d to EINTR (pid=%d)\n", res, current->pid);
        res = _EINTR;
    }
    return res;
}

int_t sys_epoll_pwait(fd_t epoll_f, addr_t events_addr, int_t max_events, int_t timeout, addr_t sigmask_addr, dword_t sigsetsize) {
    sigset_t_ mask;
    if (sigmask_addr != 0) {
        int err = user_get_sigset(sigmask_addr, sigsetsize, &mask);
        if (err)
            return err;
        sigmask_set_temp(mask);
    }

    return sys_epoll_wait(epoll_f, events_addr, max_events, timeout);
}

static int epoll_close(struct fd *fd) {
    poll_destroy(fd->epollfd.poll);
    return 0;
}

static struct fd_ops epoll_ops = {
    .poll = poll_epoll,
    .close = epoll_close,
};
