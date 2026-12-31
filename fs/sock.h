#ifndef SYS_SOCK_H
#define SYS_SOCK_H

#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include "kernel/errno.h"
#include "fs/fd.h"
#include "misc.h"
#include "debug.h"

int_t sys_socketcall(dword_t call_num, addr_t args_addr);

int_t sys_socket(dword_t domain, dword_t type, dword_t protocol);
int_t sys_bind(fd_t sock_fd, addr_t sockaddr_addr, uint_t sockaddr_len);
int_t sys_connect(fd_t sock_fd, addr_t sockaddr_addr, uint_t sockaddr_len);
int_t sys_listen(fd_t sock_fd, int_t backlog);
int_t sys_accept(fd_t sock_fd, addr_t sockaddr_addr, addr_t sockaddr_len_addr);
int_t sys_accept4(fd_t sock_fd, addr_t sockaddr_addr, addr_t sockaddr_len_addr, int_t flags);
int_t sys_getsockname(fd_t sock_fd, addr_t sockaddr_addr, addr_t sockaddr_len_addr);
int_t sys_getpeername(fd_t sock_fd, addr_t sockaddr_addr, addr_t sockaddr_len_addr);
int_t sys_socketpair(dword_t domain, dword_t type, dword_t protocol, addr_t sockets_addr);
int_t sys_sendto(fd_t sock_fd, addr_t buffer_addr, dword_t len, dword_t flags, addr_t sockaddr_addr, dword_t sockaddr_len);
int_t sys_recvfrom(fd_t sock_fd, addr_t buffer_addr, dword_t len, dword_t flags, addr_t sockaddr_addr, addr_t sockaddr_len_addr);
int_t sys_shutdown(fd_t sock_fd, dword_t how);
int_t sys_setsockopt(fd_t sock_fd, dword_t level, dword_t option, addr_t value_addr, dword_t value_len);
int_t sys_getsockopt(fd_t sock_fd, dword_t level, dword_t option, addr_t value_addr, addr_t len_addr);
int_t sys_sendmsg(fd_t sock_fd, addr_t msghdr_addr, int_t flags);
int_t sys_recvmsg(fd_t sock_fd, addr_t msghdr_addr, int_t flags);
int_t sys_sendmmsg(fd_t sock_fd, addr_t msgvec_addr, uint_t msgvec_len, int_t flags);
int_t sys_recvmmsg(fd_t sock_fd, addr_t msg_vec, uint_t vec_len, int_t flags, addr_t timeout_addr);

#define SOCKADDR_DATA_MAX 108

struct sockaddr_ {
    uint16_t family;
    char data[14];
};
struct sockaddr_max_ {
    uint16_t family;
    char data[SOCKADDR_DATA_MAX];
};

size_t sockaddr_size(void *p);
// result comes from malloc
struct sockaddr *sockaddr_to_real(void *p);

struct msghdr_ {
    addr_t msg_name;
    uint_t msg_namelen;
    addr_t msg_iov;
    uint_t msg_iovlen;
    addr_t msg_control;
    uint_t msg_controllen;
    int_t msg_flags;
};

// ARM64 Linux uses 64-bit pointers and size_t in msghdr
struct msghdr64_ {
    uint64_t msg_name;       // void *
    uint32_t msg_namelen;    // socklen_t
    uint32_t _pad0;
    uint64_t msg_iov;        // struct iovec *
    uint64_t msg_iovlen;     // size_t
    uint64_t msg_control;    // void *
    uint64_t msg_controllen; // size_t
    int32_t  msg_flags;
    int32_t  _pad1;
};

// A control message header as the guest lays it out. cmsg_len is a size_t:
// 4 bytes on x86, 8 on arm64, where the data then starts at offset 16. Each
// message is aligned to its size, as musl's CMSG_NXTHDR aligns to a long.
typedef uint64_t cmsg_len_t_;
struct cmsghdr_ {
    cmsg_len_t_ len;
    int_t level;
    int_t type;
    uint8_t data[];
};
#define SCM_RIGHTS_ 1
// copied and ported from musl
#define CMSG_ALIGN_(len) (((len) + sizeof(cmsg_len_t_) - 1) & ~(sizeof(cmsg_len_t_) - 1))
#define CMSG_SPACE_(len) (sizeof(struct cmsghdr_) + CMSG_ALIGN_(len))
#define CMSG_LEN_(cmsg) CMSG_ALIGN_((cmsg)->len)
#define CMSG_NEXT_(cmsg) ((uint8_t *)(cmsg) + CMSG_LEN_(cmsg))
#define CMSG_NXTHDR_(cmsg, mhdr_end) ((cmsg)->len < sizeof (struct cmsghdr_) || \
        CMSG_LEN_(cmsg) + sizeof(struct cmsghdr_) >= (size_t) (mhdr_end - (uint8_t *)(cmsg)) \
        ? NULL : (struct cmsghdr_ *)CMSG_NEXT_(cmsg))

struct scm {
    struct list queue;
    unsigned num_fds;
    struct fd *fds[];
};

#define PF_LOCAL_ 1
#define PF_INET_ 2
#define PF_INET6_ 10
#define PF_PACKET_ 17
#define AF_UNSPEC_ 0
#define AF_LOCAL_ PF_LOCAL_
#define AF_INET_ PF_INET_
#define AF_INET6_ PF_INET6_
#define AF_PACKET_ PF_PACKET_

// The interface ioctls (SIOCGIFINDEX and the others libpcap and ifconfig
// ask), on any socket: fs/sock.c
ssize_t netif_ioctl_size(int cmd);
int netif_ioctl(int cmd, void *arg);
static inline int sock_family_to_real(int fake) {
    switch (fake) {
        case PF_LOCAL_: return PF_LOCAL;
        case PF_INET_: return PF_INET;
        case PF_INET6_: return PF_INET6;
    }
    return -1;
}
static inline int sock_family_from_real(int fake) {
    switch (fake) {
        case PF_LOCAL: return PF_LOCAL_;
        case PF_INET: return PF_INET_;
        case PF_INET6: return PF_INET6_;
    }
    return -1;
}

#define SOCK_STREAM_ 1
#define SOCK_DGRAM_ 2
#define SOCK_RAW_ 3
#define SOCK_SEQPACKET_ 5
#define SOCK_NONBLOCK_ 0x800
#define SOCK_CLOEXEC_ 0x80000

// The host's type, or the guest's error, as Linux's: a protocol the type
// does not have is EPROTONOSUPPORT (inet_create), a type there is not EINVAL.
// It was EINVAL for both: CPython's test_socket, which probes UDP-Lite at
// import and takes only EPROTONOSUPPORT for "none", could not be imported.
static inline int sock_type_to_real(int type, int protocol) {
    switch (type & 0xff) {
        case SOCK_STREAM_:
            if (protocol != 0 && protocol != IPPROTO_TCP)
                return _EPROTONOSUPPORT;
            return SOCK_STREAM;
        case SOCK_DGRAM_:
            switch (protocol) {
                default:
                    return _EPROTONOSUPPORT;
                case 0:
                case IPPROTO_UDP:
                case IPPROTO_ICMP:
                case IPPROTO_ICMPV6:
                    break;
            }
            return SOCK_DGRAM;
        case SOCK_RAW_:
            switch (protocol) {
                default:
                    return _EPROTONOSUPPORT;
                case IPPROTO_RAW:
                case IPPROTO_UDP:
                case IPPROTO_ICMP:
                case IPPROTO_ICMPV6:
                    break;
            }
            return SOCK_DGRAM;
        case SOCK_SEQPACKET_:
            // macOS doesn't support SOCK_SEQPACKET; for AF_UNIX,
            // SOCK_STREAM is functionally equivalent (reliable, ordered,
            // bidirectional). Rust std uses SOCK_SEQPACKET for spawn pipes.
            if (protocol != 0)
                return _EPROTONOSUPPORT;
            return SOCK_STREAM;
    }
    return _EINVAL;
}

#define MSG_OOB_ 0x1
#define MSG_PEEK_ 0x2
#define MSG_CTRUNC_  0x8
#define MSG_TRUNC_  0x20
#define MSG_DONTWAIT_ 0x40
#define MSG_EOR_    0x80
#define MSG_WAITALL_ 0x100
#define MSG_ERRQUEUE_ 0x2000
#define MSG_CMSG_CLOEXEC_ 0x40000000

static inline int sock_flags_to_real(int fake) {
    int real = 0;
    if (fake & MSG_OOB_) real |= MSG_OOB;
    if (fake & MSG_PEEK_) real |= MSG_PEEK;
    if (fake & MSG_CTRUNC_) real |= MSG_CTRUNC;
    if (fake & MSG_TRUNC_) real |= MSG_TRUNC;
    if (fake & MSG_DONTWAIT_) real |= MSG_DONTWAIT;
    if (fake & MSG_EOR_) real |= MSG_EOR;
    if (fake & MSG_WAITALL_) real |= MSG_WAITALL;
    if (fake & ~(MSG_OOB_|MSG_PEEK_|MSG_CTRUNC_|MSG_TRUNC_|MSG_DONTWAIT_|MSG_EOR_|MSG_WAITALL_))
        TRACE("unimplemented socket flags %d\n", fake);
    return real;
}
static inline int sock_flags_from_real(int real) {
    int fake = 0;
    if (real & MSG_OOB) fake |= MSG_OOB_;
    if (real & MSG_PEEK) fake |= MSG_PEEK_;
    if (real & MSG_CTRUNC) fake |= MSG_CTRUNC_;
    if (real & MSG_TRUNC) fake |= MSG_TRUNC_;
    if (real & MSG_DONTWAIT) fake |= MSG_DONTWAIT_;
    if (real & MSG_EOR) fake |= MSG_EOR_;
    if (real & MSG_WAITALL) fake |= MSG_WAITALL_;
    if (real & ~(MSG_OOB|MSG_PEEK|MSG_CTRUNC|MSG_TRUNC|MSG_DONTWAIT|MSG_EOR|MSG_WAITALL))
        TRACE("unimplemented socket flags %d\n", real);
    return fake;
}

#define SOL_SOCKET_ 1

#define SO_REUSEADDR_ 2
#define SO_TYPE_ 3
#define SO_ERROR_ 4
#define SO_BROADCAST_ 6
#define SO_SNDBUF_ 7
#define SO_RCVBUF_ 8
#define SO_KEEPALIVE_ 9
#define SO_OOBINLINE_ 10
#define SO_LINGER_ 13
#define SO_REUSEPORT_ 15
#define SO_PEERCRED_ 17
#define SO_BINDTODEVICE_ 25
#define SO_TIMESTAMP_ 29
#define SO_ACCEPTCONN_ 30
#define SO_PROTOCOL_ 38
#define SO_DOMAIN_ 39
#define SO_RCVTIMEO_OLD_ 20
#define SO_SNDTIMEO_OLD_ 21
#define SO_RCVTIMEO_ 66
#define SO_SNDTIMEO_ 67
#define IP_TOS_ 1
#define IP_TTL_ 2
#define IP_HDRINCL_ 3
#define IP_RETOPTS_ 7
#define IP_MTU_DISCOVER_ 10
#define IP_RECVERR_ 11
#define IP_RECVTTL_ 12
#define IP_RECVTOS_ 13
#define IP_MULTICAST_IF_ 32
#define IP_MULTICAST_TTL_ 33
#define IP_MULTICAST_LOOP_ 34
#define IP_MULTICAST_ALL_ 49
#define IP_PMTUDISC_DONT_ 0
#define IP_PMTUDISC_DO_ 2
#define TCP_NODELAY_ 1
#define TCP_CORK_ 3
#define TCP_KEEPIDLE_ 4
#define TCP_KEEPINTVL_ 5
#define TCP_KEEPCNT_ 6
#define TCP_DEFER_ACCEPT_ 9
#define TCP_INFO_ 11
#define TCP_CONGESTION_ 13
#define TCP_USER_TIMEOUT_ 18
#define IPV6_UNICAST_HOPS_ 16
#define IPV6_MULTICAST_IF_ 17
#define IPV6_MULTICAST_HOPS_ 18
#define IPV6_MULTICAST_LOOP_ 19
#define IPV6_MTU_DISCOVER_ 23
#define IPV6_RECVERR_ 25
#define IPV6_V6ONLY_ 26
#define IPV6_MULTICAST_ALL_ 29
#define IPV6_RECVPKTINFO_ 49
#define IPV6_PKTINFO_ 50
#define IPV6_RECVHOPLIMIT_ 51
#define IPV6_HOPLIMIT_ 52
#define IPV6_RECVTCLASS_ 66
#define IPV6_TCLASS_ 67
#define IP_PKTINFO_ 8

// RFC 3542's IPv6 options and control messages, by the host's numbers.
// XNU's netinet6/in6.h defines them only with __APPLE_USE_RFC_3542 (and
// RFC 2292's otherwise, which mean other things); its kernel takes both.
#if defined(__APPLE__)
#define HOST_IPV6_DONTFRAG 62
#define HOST_IPV6_RECVPKTINFO 61
#define HOST_IPV6_RECVHOPLIMIT 37
#define HOST_IPV6_RECVTCLASS 35
#define HOST_IPV6_PKTINFO 46
#define HOST_IPV6_HOPLIMIT 47
#define HOST_IPV6_TCLASS 36
#else
#define HOST_IPV6_RECVPKTINFO IPV6_RECVPKTINFO
#define HOST_IPV6_RECVHOPLIMIT IPV6_RECVHOPLIMIT
#define HOST_IPV6_RECVTCLASS IPV6_RECVTCLASS
#define HOST_IPV6_PKTINFO IPV6_PKTINFO
#define HOST_IPV6_HOPLIMIT IPV6_HOPLIMIT
#define HOST_IPV6_TCLASS IPV6_TCLASS
#endif
#define ICMP6_FILTER_ 1

static inline int sock_opt_to_real(int fake, int level) {
    switch (level) {
        case SOL_SOCKET_: switch (fake) {
            case SO_REUSEADDR_: return SO_REUSEADDR;
            case SO_TYPE_: return SO_TYPE;
            case SO_ERROR_: return SO_ERROR;
            case SO_BROADCAST_: return SO_BROADCAST;
            case SO_KEEPALIVE_: return SO_KEEPALIVE;
            case SO_OOBINLINE_: return SO_OOBINLINE; // telnet sets it
            case SO_LINGER_: return SO_LINGER;
            case SO_SNDBUF_: return SO_SNDBUF;
            case SO_RCVBUF_: return SO_RCVBUF;
            case SO_TIMESTAMP_: return SO_TIMESTAMP;
            case SO_RCVTIMEO_: return SO_RCVTIMEO;
            case SO_SNDTIMEO_: return SO_SNDTIMEO;
            // What a 64-bit guest's libc calls SO_RCVTIMEO and SO_SNDTIMEO
            // (musl's and glibc's): Linux's _OLD ones, of the same 64-bit
            // timeval there as 66 and 67. They failed with EINVAL: iputils'
            // ping said so on each run, and a receive timeout never came.
            case SO_RCVTIMEO_OLD_: return SO_RCVTIMEO;
            case SO_SNDTIMEO_OLD_: return SO_SNDTIMEO;
            case SO_REUSEPORT_: return SO_REUSEPORT;
        } break;
        case IPPROTO_TCP: switch (fake) {
            case TCP_NODELAY_: return TCP_NODELAY;
            // apk (libfetch) corks its requests. Darwin's TCP_NOPUSH is not
            // sure to send what it held back when cleared, so there corking
            // is accepted and does nothing: the data only goes out sooner.
#if defined(__APPLE__)
            case TCP_CORK_: return 0;
#else
            case TCP_CORK_: return TCP_CORK;
#endif
#if defined(__APPLE__)
            case TCP_KEEPIDLE_: return TCP_KEEPALIVE; // macOS equivalent
#else
            case TCP_KEEPIDLE_: return TCP_KEEPIDLE;
#endif
            case TCP_KEEPINTVL_: return TCP_KEEPINTVL;
            case TCP_KEEPCNT_: return TCP_KEEPCNT;
            case TCP_DEFER_ACCEPT_: return 0; // unimplemented
#if defined(__linux__)
            case TCP_INFO_: return TCP_INFO;
            case TCP_CONGESTION_: return TCP_CONGESTION;
            case TCP_USER_TIMEOUT_: return TCP_USER_TIMEOUT;
#endif
        } break;
        case IPPROTO_IP: switch (fake) {
            case IP_TOS_: return IP_TOS;
            case IP_TTL_: return IP_TTL;
            case IP_MULTICAST_IF_: return IP_MULTICAST_IF;
            case IP_MULTICAST_TTL_: return IP_MULTICAST_TTL;
            case IP_MULTICAST_LOOP_: return IP_MULTICAST_LOOP;
#ifdef __linux__
            case IP_MTU_DISCOVER_: return IP_MTU_DISCOVER;
#endif
            case IP_HDRINCL_: return IP_HDRINCL;
            case IP_RETOPTS_: return IP_RETOPTS;
            case IP_RECVTTL_: return IP_RECVTTL;
            case IP_RECVTOS_: return IP_RECVTOS;
            case IP_PKTINFO_: return IP_PKTINFO; // its control message is translated (recvmsg)
        } break;
        case IPPROTO_IPV6: switch (fake) {
            case IPV6_UNICAST_HOPS_: return IPV6_UNICAST_HOPS;
            case IPV6_MULTICAST_IF_: return IPV6_MULTICAST_IF;
            case IPV6_MULTICAST_LOOP_: return IPV6_MULTICAST_LOOP;
#ifdef __linux__
            case IPV6_MTU_DISCOVER_: return IPV6_MTU_DISCOVER;
#endif
            case IPV6_MULTICAST_HOPS_: return IPV6_MULTICAST_HOPS; // Java sets 1 on every UDP socket
            case IPV6_TCLASS_: return IPV6_TCLASS;
            case IPV6_V6ONLY_: return IPV6_V6ONLY;
            // what they ask for comes as control messages, translated
            // (recvmsg): they were ENOPROTOOPT (CPython's test_socket, its
            // RFC 3542 tests)
            case IPV6_RECVPKTINFO_: return HOST_IPV6_RECVPKTINFO;
            case IPV6_RECVHOPLIMIT_: return HOST_IPV6_RECVHOPLIMIT;
            case IPV6_RECVTCLASS_: return HOST_IPV6_RECVTCLASS;
        } break;
    }
    return -1;
}

static inline int sock_level_to_real(int fake) {
    if (fake == SOL_SOCKET_)
        return SOL_SOCKET;
    return fake;
}

extern const char *sock_tmp_prefix;

struct tcp_info_ {
    uint8_t state;
    uint8_t ca_state;
    uint8_t retransmits;
    uint8_t probes;
    uint8_t backoff;
    uint8_t options;
    uint8_t snd_wscale:4, rcv_wscale:4;

    uint32_t rto;
    uint32_t ato;
    uint32_t snd_mss;
    uint32_t rcv_mss;

    uint32_t unacked;
    uint32_t sacked;
    uint32_t lost;
    uint32_t retrans;
    uint32_t fackets;

    uint32_t last_data_sent;
    uint32_t last_ack_sent;
    uint32_t last_data_recv;
    uint32_t last_ack_recv;

    uint32_t pmtu;
    uint32_t rcv_ssthresh;
    uint32_t rtt;
    uint32_t rttvar;
    uint32_t snd_ssthresh;
    uint32_t snd_cwnd;
    uint32_t advmss;
    uint32_t reordering;

    uint32_t rcv_rtt;
    uint32_t rcv_space;

    uint32_t total_retrans;
};

// One open IPv4 or IPv6 socket, for /proc/net/tcp, tcp6, udp and udp6.
struct sock_inet_entry {
    uint8_t local[16], remote[16]; // network byte order; IPv4 uses the first 4
    uint16_t local_port, remote_port;
    int state; // Linux's TCP_* number: 1 ESTABLISHED ... 10 LISTEN, 11 CLOSING
    unsigned tx_queue, rx_queue;
    uid_t_ uid; // effective uid of a process that has it open
    unsigned long inode;
};
// The open sockets of family (AF_INET_, AF_INET6_) and type (SOCK_STREAM_,
// SOCK_DGRAM_, SOCK_RAW_), each once however many descriptors share it.
// Returns how many (free() *entries) or a negative errno. A raw socket's local
// port is its protocol and its remote port 0, as Linux shows them.
int sock_inet_list(int family, int type, struct sock_inet_entry **entries);

// One open AF_UNIX socket, for /proc/net/unix.
struct sock_unix_entry {
    int type; // SOCK_STREAM_, SOCK_DGRAM_, SOCK_SEQPACKET_
    bool listening, connected;
    unsigned long inode;
    // The address bound, or for an accepted socket its listener's, as given
    // to bind (an abstract one starts with a NUL); name_len 0 if none.
    uint8_t name_len;
    char name[108];
};
// The open AF_UNIX sockets, each once. Returns how many (free() *entries) or
// a negative errno.
int sock_unix_list(struct sock_unix_entry **entries);

#endif
