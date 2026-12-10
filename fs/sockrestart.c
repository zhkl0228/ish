#include <string.h>
#include <fcntl.h>
#include <poll.h>
#ifdef __APPLE__
#include <dispatch/dispatch.h>
#endif
#include "fs/poll.h"
#include "fs/sockrestart.h"
#include "fs/fd.h"
#include "fs/real.h"
#include "fs/sock.h"
#include "kernel/errno.h"
#include "util/list.h"
extern const struct fd_ops socket_fdops;

static lock_t sockrestart_lock = LOCK_INITIALIZER;
static struct list listen_fds = LIST_INITIALIZER(listen_fds);

#ifdef __APPLE__
struct listener_option {
    struct listener_option *next;
    int level, option;
    socklen_t length;
    char value[];
};

struct listener_address {
    struct sockaddr_storage name;
    socklen_t length;
    int backlog;
    bool queued;
    int last_error;
    unsigned generation;
    cond_t repaired;
};

static bool tcp_socket(struct fd *sock) {
    return sock->ops == &socket_fdops && sock->socket.type == SOCK_STREAM_ &&
        (sock->socket.domain == AF_INET_ || sock->socket.domain == AF_INET6_);
}
#endif

void sockrestart_begin_listen(struct fd *sock, int backlog) {
    if (sock->ops != &socket_fdops)
        return;
    lock(&sockrestart_lock);
#ifdef __APPLE__
    if (tcp_socket(sock)) {
        if (sock->sockrestart.address == NULL) {
            sock->sockrestart.address = calloc(1, sizeof(struct listener_address));
            if (sock->sockrestart.address != NULL)
                cond_init(&sock->sockrestart.address->repaired);
        }
        struct listener_address *address = sock->sockrestart.address;
        if (address != NULL) {
            address->length = sizeof(address->name);
            if (getsockname(sock->real_fd, (struct sockaddr *) &address->name, &address->length) < 0)
                address->length = 0;
            address->backlog = backlog;
        }
    }
#else
    (void) backlog;
#endif
    // listen() again (to change the backlog, which Linux allows) must not add
    // the socket twice: closing it would leave it on the list, freed.
    if (list_null(&sock->sockrestart.listen))
        list_add(&listen_fds, &sock->sockrestart.listen);
    unlock(&sockrestart_lock);
}

void sockrestart_end_listen(struct fd *sock) {
    if (sock->ops != &socket_fdops)
        return;
    lock(&sockrestart_lock);
    list_remove_safe(&sock->sockrestart.listen);
#ifdef __APPLE__
    if (sock->sockrestart.address != NULL) {
        cond_destroy(&sock->sockrestart.address->repaired);
        free(sock->sockrestart.address);
    }
    while (sock->sockrestart.options != NULL) {
        struct listener_option *option = sock->sockrestart.options;
        sock->sockrestart.options = option->next;
        free(option);
    }
#endif
    unlock(&sockrestart_lock);
}

bool sockrestart_listening(struct fd *sock) {
    lock(&sockrestart_lock);
    bool listening = !list_null(&sock->sockrestart.listen);
    unlock(&sockrestart_lock);
    return listening;
}

int sockrestart_setflags(struct fd *sock, dword_t flags) {
#ifdef __APPLE__
    if (tcp_socket(sock)) {
        lock(&sockrestart_lock);
        int result = realfs_setflags(sock, flags);
        unlock(&sockrestart_lock);
        return result;
    }
#endif
    return realfs_setflags(sock, flags);
}

int sockrestart_setsockopt(struct fd *sock, int level, int option, const void *value, socklen_t length) {
#ifdef __APPLE__
    // Options such as IPV6_V6ONLY are normally set before bind and listen.
    // Replay the actual host options, in order, before binding a replacement.
    if (tcp_socket(sock)) {
        struct listener_option *setting = malloc(sizeof(*setting) + length);
        if (setting == NULL) {
            errno = ENOMEM;
            return -1;
        }
        setting->level = level;
        setting->option = option;
        setting->length = length;
        memcpy(setting->value, value, length);
        lock(&sockrestart_lock);
        int result = setsockopt(sock->real_fd, level, option, value, length);
        int error = errno;
        if (result == 0) {
            struct listener_option **entry = &sock->sockrestart.options;
            while (*entry != NULL) {
                struct listener_option *old = *entry;
                if (old->level == level && old->option == option) {
                    *entry = old->next;
                    free(old);
                } else {
                    entry = &old->next;
                }
            }
            setting->next = NULL;
            *entry = setting;
        } else {
            free(setting);
        }
        unlock(&sockrestart_lock);
        errno = error;
        return result;
    }
#endif
    return setsockopt(sock->real_fd, level, option, value, length);
}

int sockrestart_shutdown(struct fd *sock, int how) {
#ifdef __APPLE__
    if (tcp_socket(sock)) {
        lock(&sockrestart_lock);
        int result = shutdown(sock->real_fd, how);
        int error = errno;
        if (result == 0 && sock->sockrestart.address != NULL)
            sock->sockrestart.address->length = 0;
        unlock(&sockrestart_lock);
        errno = error;
        return result;
    }
#endif
    return shutdown(sock->real_fd, how);
}

#ifdef __APPLE__
static bool hung_up(int fd) {
    // Darwin reports HUP on a defunct listener when polling for write.
    // A read-only probe can report no events on the very same socket.
    struct pollfd listener = {.fd = fd, .events = POLLIN | POLLOUT};
    return poll(&listener, 1, 0) == 1 && (listener.revents & POLLHUP);
}

// Publish the replacement only after it is listening at the original address.
// The guest descriptor, its duplicates and their epoll registrations survive.
static int restore_listener(struct fd *sock, struct listener_address *address) {
    int old = sock->real_fd;
    int fd = socket(address->name.ss_family, SOCK_STREAM, sock->socket.protocol);
    if (fd < 0)
        return errno;
    int error = 0;
    for (struct listener_option *opt = sock->sockrestart.options; opt != NULL; opt = opt->next) {
        if (setsockopt(fd, opt->level, opt->option, opt->value, opt->length) < 0) {
            error = errno;
            goto out;
        }
    }
    int flags = fcntl(old, F_GETFL);
    int fdflags = fcntl(old, F_GETFD);
    if (flags < 0 || fdflags < 0 || fcntl(fd, F_SETFL, flags) < 0 ||
            bind(fd, (struct sockaddr *) &address->name, address->length) < 0 ||
            listen(fd, address->backlog) < 0 || dup2(fd, old) < 0) {
        error = errno;
    } else if (fdflags != 0) {
        fcntl(old, F_SETFD, fdflags);
    }
out:
    close(fd);
    return error;
}

// The poller may hold a poll lock. Rebind and re-register on a worker, where
// the lock order is fd -> poll. Only one retry can be pending per listener.
static void repair_listener(void *context) {
    struct fd *sock = context;
    lock(&sockrestart_lock);
    struct listener_address *address = sock->sockrestart.address;
    if (sock->refcount > 1 && address->length != 0 && hung_up(sock->real_fd)) {
        int error = restore_listener(sock, address);
        if (error != 0) {
            if (error != address->last_error)
                printk("TCP listener %llu: cannot restore port %u: %s; retrying\n",
                       (unsigned long long) sock->stat.inode,
                       ntohs(((struct sockaddr_in *) &address->name)->sin_port), strerror(error));
            address->last_error = error;
            dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                             dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), sock, repair_listener);
            unlock(&sockrestart_lock);
            return;
        }
        address->last_error = 0;
        address->generation++;
    }
    address->queued = false;
    notify(&address->repaired);
    unlock(&sockrestart_lock);
    // A poller may have removed its stale filters even if a concurrent
    // shutdown canceled the repair. Restore its interests in either case.
    poll_rearm_fd(sock);
    fd_close(sock);
}

static bool queue_repair(struct fd *sock) {
    struct listener_address *address = sock->sockrestart.address;
    if (address == NULL || address->length == 0)
        return false;
    if (!address->queued) {
        // The last fd_close may already be waiting to unlink the listener.
        unsigned refs = atomic_load(&sock->refcount);
        do {
            if (refs == 0)
                return false;
        } while (!atomic_compare_exchange_weak(&sock->refcount, &refs, refs + 1));
        address->queued = true;
        dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), sock, repair_listener);
    }
    return true;
}
#endif

bool sockrestart_handle_hangup(struct fd *sock) {
#ifdef __APPLE__
    if (tcp_socket(sock)) {
        lock(&sockrestart_lock);
        bool repairing = queue_repair(sock);
        unlock(&sockrestart_lock);
        return repairing;
    }
#else
    (void) sock;
#endif
    return false;
}

void sockrestart_on_resume(void) {
#ifdef __APPLE__
    lock(&sockrestart_lock);
    struct fd *sock;
    list_for_each_entry(&listen_fds, sock, sockrestart.listen) {
        if (sock->sockrestart.address != NULL && hung_up(sock->real_fd))
            queue_repair(sock);
    }
    unlock(&sockrestart_lock);
#endif
}

// Darwin wakes a blocked accept with EBADF when it revokes the listener.
// The caller holds a reference through the syscall, so only the host socket
// can change underneath this wait.
int sockrestart_accept(struct fd *sock, struct sockaddr *peer, socklen_t *length) {
#ifdef __APPLE__
    if (tcp_socket(sock)) {
        socklen_t capacity = length != NULL ? *length : 0;
        lock(&sockrestart_lock);
        struct listener_address *address = sock->sockrestart.address;
        while (address != NULL && address->length != 0) {
            if (hung_up(sock->real_fd)) {
                queue_repair(sock);
                int error = EAGAIN;
                if (!(fcntl(sock->real_fd, F_GETFL) & O_NONBLOCK)) {
                    struct timeval receive_timeout = {};
                    socklen_t size = sizeof(receive_timeout);
                    getsockopt(sock->real_fd, SOL_SOCKET, SO_RCVTIMEO, &receive_timeout, &size);
                    struct timespec timeout = {receive_timeout.tv_sec, receive_timeout.tv_usec * 1000};
                    int result = wait_for(&address->repaired, &sockrestart_lock,
                            timeout.tv_sec || timeout.tv_nsec ? &timeout : NULL);
                    if (result == 0)
                        continue;
                    if (result == _EINTR)
                        error = EINTR;
                }
                unlock(&sockrestart_lock);
                errno = error;
                return -1;
            }
            unsigned generation = address->generation;
            unlock(&sockrestart_lock);
            if (length != NULL)
                *length = capacity;
            int client = accept(sock->real_fd, peer, length);
            if (client >= 0 || errno == EINTR)
                return client;
            int error = errno;
            lock(&sockrestart_lock);
            if (address->generation == generation && !(address->length && hung_up(sock->real_fd))) {
                unlock(&sockrestart_lock);
                errno = error;
                return -1;
            }
        }
        unlock(&sockrestart_lock);
    }
#endif
    return accept(sock->real_fd, peer, length);
}
