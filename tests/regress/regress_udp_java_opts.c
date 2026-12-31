// Regression test for Java UDP socket creation and disconnect.
//
// OpenJDK's DatagramChannel clears IP_MULTICAST_ALL (level 0, option 49) on
// an IPv4 socket; on an IPv6 one it passes the same number at the IPv6 level
// (Linux's IPV6_RECVPKTINFO), sets IPV6_MULTICAST_HOPS to 1 and clears
// IPV6_MULTICAST_ALL (option 29, JDK 25). iSH knew none
// of them and failed each with EINVAL, and Java gives up on the socket when
// any fails, so no DatagramSocket could be made: Gradle died at its start.
//
// Prints one line per case and "N passed, M failed". Natively passes.
//
// Build: aarch64-linux-musl-gcc -static -O0 -o regress_udp_java_opts regress_udp_java_opts.c

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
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

// set an int option as Java does, 0 meaning success
static void set_int(const char *name, int domain, int level, int option, int value) {
    char detail[200];
    int s = socket(domain, SOCK_DGRAM, 0);
    int rc = setsockopt(s, level, option, &value, sizeof(value));
    snprintf(detail, sizeof(detail), "setsockopt(%d, %d, %d) = %d (%s)", level, option, value, rc,
             rc < 0 ? strerror(errno) : "ok");
    check(name, rc == 0, detail);
    close(s);
}

// JDK 25 disconnect0 passes a zero sockaddr of the connected address's
// size. On Darwin the local address can change, so repairSocket also
// reads the multicast and fragmentation options before binding again.
static void check_option(int fd, int level, int option, socklen_t size, int expected) {
    int got = 0;
    socklen_t len = size;
    int rc = getsockopt(fd, level, option, &got, &len);
    char name[96], detail[96];
    snprintf(name, sizeof(name), "getsockopt(%d, %d) = %d", level, option, expected);
    snprintf(detail, sizeof(detail), "%s, got %d (%u bytes)", rc ? strerror(errno) : "ok", got, len);
    check(name, rc == 0 && len == size && got == expected, detail);
}

static void disconnect_udp(int family, const char *ip) {
    int fd = socket(family, SOCK_DGRAM, 0);
    int peer = socket(family, SOCK_DGRAM, IPPROTO_UDP);
    struct sockaddr_in v4 = {.sin_family = AF_INET};
    struct sockaddr_in6 v6 = {.sin6_family = AF_INET6};
    int ipv4 = family == AF_INET;
    struct sockaddr *addr = ipv4 ? (void *) &v4 : (void *) &v6;
    socklen_t size = ipv4 ? sizeof(v4) : sizeof(v6);
    inet_pton(family, ip, ipv4 ? (void *) &v4.sin_addr : (void *) &v6.sin6_addr);
    printf("UDP loopback %s\n", ip);
    if (bind(fd, addr, size) || bind(peer, addr, size) || getsockname(peer, addr, &size) ||
            connect(fd, addr, size)) {
        check("connect to loopback", 0, strerror(errno));
        goto done;
    }
    struct sockaddr_storage none = {.ss_family = AF_UNSPEC}, remote;
    socklen_t len = sizeof(remote);
    int rc = connect(fd, (void *) &none, size);
    check("disconnect", rc == 0, rc ? strerror(errno) : "");
    rc = getpeername(fd, (void *) &remote, &len);
    check("no peer after disconnect", rc < 0 && errno == ENOTCONN, rc ? strerror(errno) : "still connected");
    rc = connect(fd, (void *) &none, size);
    check("disconnect again", rc == 0, rc ? strerror(errno) : "");

    int level = ipv4 ? IPPROTO_IP : IPPROTO_IPV6;
    check_option(fd, level, ipv4 ? IP_MULTICAST_IF : IPV6_MULTICAST_IF, sizeof(int), 0);
    check_option(fd, level, ipv4 ? IP_MULTICAST_LOOP : IPV6_MULTICAST_LOOP, ipv4 ? 1 : sizeof(int), 1);
    if (ipv4)
        check_option(fd, level, IP_MULTICAST_TTL, 1, 1);
    int option = ipv4 ? IP_MTU_DISCOVER : IPV6_MTU_DISCOVER;
    int modes[] = {IP_PMTUDISC_DO, IP_PMTUDISC_DONT};
    for (int i = 0; i < 2; i++) {
        rc = setsockopt(fd, level, option, &modes[i], sizeof(int));
        check("set fragmentation mode", rc == 0, rc ? strerror(errno) : "");
        check_option(fd, level, option, sizeof(int), modes[i]);
    }

    char data;
    struct pollfd ready = {.fd = peer, .events = POLLIN};
    int ok = sendto(fd, "a", 1, 0, addr, size) == 1 && poll(&ready, 1, 1000) == 1 &&
             recv(peer, &data, 1, MSG_DONTWAIT) == 1 && data == 'a';
    check("sendto after disconnect", ok, "loopback datagram not delivered");
    rc = connect(fd, addr, size);
    check("reconnect", rc == 0, rc ? strerror(errno) : "");
done:
    close(peer);
    close(fd);
}

int main(void) {
    set_int("IPv4 UDP: IP_MULTICAST_ALL 0", AF_INET, IPPROTO_IP, IP_MULTICAST_ALL, 0);
    // IP_MULTICAST_ALL's number at the IPv6 level, as Java passes it
    set_int("IPv6 UDP: option 49 (IPV6_RECVPKTINFO) 0", AF_INET6, IPPROTO_IPV6, IPV6_RECVPKTINFO, 0);
    set_int("IPv6 UDP: IPV6_MULTICAST_HOPS 1", AF_INET6, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, 1);
    set_int("IPv6 UDP: IPV6_MULTICAST_ALL 0", AF_INET6, IPPROTO_IPV6, IPV6_MULTICAST_ALL, 0);

    // A hop limit other than the default reaches the socket and reads back.
    char detail[200];
    int s = socket(AF_INET6, SOCK_DGRAM, 0);
    int hops = 7, got = 0;
    socklen_t len = sizeof(got);
    int set = setsockopt(s, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &hops, sizeof(hops));
    int set_errno = errno;
    int get = getsockopt(s, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &got, &len);
    snprintf(detail, sizeof(detail), "set %d (%s), get %d, read back %d (%u bytes)", set,
             set < 0 ? strerror(set_errno) : "ok", get, got, len);
    check("IPv6 UDP: IPV6_MULTICAST_HOPS 7 reads back", set == 0 && get == 0 && got == 7 && len == sizeof(got),
          detail);
    close(s);

    disconnect_udp(AF_INET, "127.0.0.1");
    disconnect_udp(AF_INET6, "::ffff:127.0.0.1");
    disconnect_udp(AF_INET6, "::1");

    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}
