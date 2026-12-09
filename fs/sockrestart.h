// iOS can reclaim a TCP listener while iSH is suspended. Remember the
// guest's endpoint and restore it when the scene returns or poll sees HUP.
#ifndef FS_SOCKRESTART_H
#define FS_SOCKRESTART_H
#include <stdbool.h>
#include <sys/socket.h>
#include "util/list.h"
#include "misc.h"
struct fd;

void sockrestart_begin_listen(struct fd *sock, int backlog);
void sockrestart_end_listen(struct fd *sock);
// Whether listen() made sock listen, until it is closed: the list the two
// above keep is iSH's own word for it, of a socket of any family
// (SO_ACCEPTCONN, /proc/net/tcp), as Darwin's getsockopt does not know
// SO_ACCEPTCONN.
bool sockrestart_listening(struct fd *sock);
int sockrestart_accept(struct fd *sock, struct sockaddr *peer, socklen_t *length);
int sockrestart_setflags(struct fd *sock, dword_t flags);
bool sockrestart_handle_hangup(struct fd *sock);
int sockrestart_setsockopt(struct fd *sock, int level, int option, const void *value, socklen_t length);
int sockrestart_shutdown(struct fd *sock, int how);
void sockrestart_on_resume(void);

struct fd_sockrestart {
#ifdef __APPLE__
    struct listener_address *address;
    struct listener_option *options;
#endif
    struct list listen;
};

#endif
