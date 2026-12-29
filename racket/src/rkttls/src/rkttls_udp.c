// UDP datagram sockets for QUIC (collects/net/quic, udp/component): what Racket's udp ports cannot do,
// namely ECN marks on sending and receiving (RFC 9000 13.4) and the IPv4 don't-fragment bit for path
// MTU discovery (RFC 9000 14). Plain POSIX sockets, non-blocking; Racket waits for readability with
// unsafe-fd->evt. Contract in include/rkttls.h.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE              // Linux: IP_MTU_DISCOVER, IP_PMTUDISC_PROBE
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE         // macOS: IP_RECVTOS, IP_DONTFRAG
#endif
#ifndef __APPLE_USE_RFC_3542
#define __APPLE_USE_RFC_3542     // macOS: IPV6_RECVTCLASS, IPV6_TCLASS, IPV6_DONTFRAG
#endif
#include "rkttls.h"
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <arpa/inet.h>

static int fill_addr(int family, const uint8_t *ip, int port, struct sockaddr_storage *ss, socklen_t *len) {
    memset(ss, 0, sizeof *ss);
    if (family == 4) {
        struct sockaddr_in *a = (struct sockaddr_in *)ss;
#ifdef __APPLE__
        a->sin_len = sizeof *a;
#endif
        a->sin_family = AF_INET; a->sin_port = htons((uint16_t)port); memcpy(&a->sin_addr, ip, 4);
        *len = sizeof *a;
        return 1;
    } else if (family == 6) {
        struct sockaddr_in6 *a = (struct sockaddr_in6 *)ss;
#ifdef __APPLE__
        a->sin6_len = sizeof *a;
#endif
        a->sin6_family = AF_INET6; a->sin6_port = htons((uint16_t)port); memcpy(&a->sin6_addr, ip, 16);
        *len = sizeof *a;
        return 1;
    }
    return 0;
}

static int read_addr(const struct sockaddr_storage *ss, uint8_t *ip, int *port) {
    if (ss->ss_family == AF_INET) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)ss;
        memcpy(ip, &a->sin_addr, 4); *port = ntohs(a->sin_port); return 4;
    }
    if (ss->ss_family == AF_INET6) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)ss;
        memcpy(ip, &a->sin6_addr, 16); *port = ntohs(a->sin6_port); return 6;
    }
    return 0;
}

static int set_int(int fd, int level, int name, int v) { return setsockopt(fd, level, name, &v, sizeof v); }

int rkttls_udp_open(int family, const uint8_t *ip, int port) {
    struct sockaddr_storage ss; socklen_t len;
    if (!fill_addr(family, ip, port, &ss, &len)) return -EAFNOSUPPORT;
    int fd = socket(family == 6 ? AF_INET6 : AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -errno;
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) goto fail;
    if (family == 6) {
        if (set_int(fd, IPPROTO_IPV6, IPV6_V6ONLY, 1) < 0) goto fail;
        if (set_int(fd, IPPROTO_IPV6, IPV6_RECVTCLASS, 1) < 0) goto fail;
#ifdef IPV6_DONTFRAG
        if (set_int(fd, IPPROTO_IPV6, IPV6_DONTFRAG, 1) < 0) goto fail;
#endif
    } else {
        if (set_int(fd, IPPROTO_IP, IP_RECVTOS, 1) < 0) goto fail;
#if defined(IP_MTU_DISCOVER) && defined(IP_PMTUDISC_PROBE)
        // DF set, and the kernel's path MTU cache not applied: QUIC finds the size itself
        if (set_int(fd, IPPROTO_IP, IP_MTU_DISCOVER, IP_PMTUDISC_PROBE) < 0) goto fail;
#elif defined(IP_DONTFRAG)
        if (set_int(fd, IPPROTO_IP, IP_DONTFRAG, 1) < 0) goto fail;
#endif
    }
    if (bind(fd, (struct sockaddr *)&ss, len) < 0) goto fail;
    return fd;
fail:;
    int e = errno;
    close(fd);
    return -e;
}

int rkttls_udp_local(int fd, uint8_t *ip, int *port) {
    struct sockaddr_storage ss; socklen_t len = sizeof ss;
    if (getsockname(fd, (struct sockaddr *)&ss, &len) < 0) return -errno;
    return read_addr(&ss, ip, port);
}

int rkttls_udp_set_ecn(int fd, int family, int ecn) {
    int r = family == 6 ? set_int(fd, IPPROTO_IPV6, IPV6_TCLASS, ecn & 3) : set_int(fd, IPPROTO_IP, IP_TOS, ecn & 3);
    return r < 0 ? -errno : 0;
}

long rkttls_udp_send(int fd, int family, const uint8_t *ip, int port, const uint8_t *data, size_t n) {
    struct sockaddr_storage ss; socklen_t len;
    if (!fill_addr(family, ip, port, &ss, &len)) return -EAFNOSUPPORT;
    ssize_t r = sendto(fd, data, n, 0, (struct sockaddr *)&ss, len);
    if (r >= 0) return (long)r;
    if (errno == EAGAIN || errno == EWOULDBLOCK) return RKTTLS_UDP_AGAIN;
    return -errno;
}

long rkttls_udp_recv(int fd, uint8_t *data, size_t cap, uint8_t *ip, int *family, int *port, int *ecn) {
    struct sockaddr_storage ss;
    struct iovec iov = { data, cap };
    union { struct cmsghdr align; char buf[CMSG_SPACE(sizeof(int)) * 2]; } control;
    struct msghdr m;
    memset(&m, 0, sizeof m);
    m.msg_name = &ss; m.msg_namelen = sizeof ss;
    m.msg_iov = &iov; m.msg_iovlen = 1;
    m.msg_control = control.buf; m.msg_controllen = sizeof control.buf;
    ssize_t r = recvmsg(fd, &m, 0);
    if (r < 0) return (errno == EAGAIN || errno == EWOULDBLOCK) ? RKTTLS_UDP_AGAIN : -errno;
    if (m.msg_flags & MSG_TRUNC) return -EMSGSIZE;
    *family = read_addr(&ss, ip, port);
    *ecn = 0;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c)) {
        const unsigned char *d = CMSG_DATA(c);
        size_t dl = c->cmsg_len - (size_t)((const char *)d - (const char *)c);
        int v = -1;
        if (dl >= sizeof(int)) memcpy(&v, d, sizeof v);
        else if (dl >= 1) v = d[0];
        if (c->cmsg_level == IPPROTO_IP && (c->cmsg_type == IP_TOS
#ifdef IP_RECVTOS
                                            || c->cmsg_type == IP_RECVTOS
#endif
                                            ) && v >= 0) {
            // the TOS arrives in one byte (macOS IP_RECVTOS, Linux IP_TOS)
            *ecn = (dl >= 1 ? d[0] : v) & 3;
        } else if (c->cmsg_level == IPPROTO_IPV6 && c->cmsg_type == IPV6_TCLASS && v >= 0) {
            *ecn = v & 3;
        }
    }
    return (long)r;
}

int rkttls_udp_close(int fd) { return close(fd) < 0 ? -errno : 0; }

int rkttls_udp_resolve(const char *host, int port, int family, uint8_t *ip, int *out_family) {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = family == 4 ? AF_INET : family == 6 ? AF_INET6 : AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_flags = AI_ADDRCONFIG;
    char portstr[8];
    snprintf(portstr, sizeof portstr, "%d", port);
    int r = getaddrinfo(host, portstr, &hints, &res);
    if (r != 0) return r;
    int p;
    *out_family = 0;
    for (struct addrinfo *a = res; a && !*out_family; a = a->ai_next)
        *out_family = read_addr((const struct sockaddr_storage *)a->ai_addr, ip, &p);
    freeaddrinfo(res);
    return *out_family ? 0 : EAI_FAMILY;
}

const char *rkttls_udp_strerror(long code) {
    if (code == RKTTLS_UDP_AGAIN) return "would block";
    return code < 0 ? strerror((int)-code) : "no error";
}

const char *rkttls_udp_resolve_strerror(int code) { return gai_strerror(code); }
