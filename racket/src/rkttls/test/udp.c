// UDP for QUIC (src/rkttls_udp.c) over loopback, IPv4 and IPv6: send and receive, the ECN codepoint
// seen by the receiver for each mark sent, don't-fragment set, would-block on an empty socket,
// truncation refused, name resolution. Run by `make udptest`.
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#define __APPLE_USE_RFC_3542
#include "rkttls.h"
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <poll.h>

static int failed = 0, passed = 0;
// loopback delivery is not instantaneous: wait up to a second for the datagram
static void wait_readable(int fd) { struct pollfd p = { fd, POLLIN, 0 }; poll(&p, 1, 1000); }
static void check(const char *what, int ok) { if (ok) passed++; else { failed++; printf("  FAIL %s\n", what); } }

static void family_test(int family) {
    uint8_t any[16] = { 0 }, lo[16] = { 0 };
    if (family == 4) { lo[0] = 127; lo[3] = 1; } else lo[15] = 1;
    int a = rkttls_udp_open(family, lo, 0), b = rkttls_udp_open(family, lo, 0);
    printf("IPv%d: sockets %d %d\n", family, a, b);
    check("open", a >= 0 && b >= 0);
    if (a < 0 || b < 0) return;
    uint8_t ip[16]; int port_b = 0;
    check("local address", rkttls_udp_local(b, ip, &port_b) == family && port_b > 0);
    uint8_t buf[2048]; int fam, port, ecn;
    check("nothing to read: would block", rkttls_udp_recv(a, buf, sizeof buf, ip, &fam, &port, &ecn) == RKTTLS_UDP_AGAIN);
    for (int mark = 0; mark < 4; mark++) {
        check("set ECN", rkttls_udp_set_ecn(a, family, mark) == 0);
        uint8_t msg[1200]; memset(msg, 'a' + mark, sizeof msg);
        check("send", rkttls_udp_send(a, family, lo, port_b, msg, sizeof msg) == (long)sizeof msg);
        wait_readable(b);
        ecn = -1;
        long n = rkttls_udp_recv(b, buf, sizeof buf, ip, &fam, &port, &ecn);
        char what[64]; snprintf(what, sizeof what, "receive with ECN codepoint %d", mark);
        check(what, n == (long)sizeof msg && fam == family && memcmp(buf, msg, sizeof msg) == 0 && ecn == mark);
        if (ecn != mark) printf("  (received %ld bytes, codepoint %d)\n", n, ecn);
    }
    // a datagram longer than the buffer is refused, not cut
    uint8_t big[1500]; memset(big, 'z', sizeof big);
    rkttls_udp_send(a, family, lo, port_b, big, sizeof big);
    wait_readable(b);
    check("truncation refused", rkttls_udp_recv(b, buf, 100, ip, &fam, &port, &ecn) == -EMSGSIZE);
    // don't-fragment
    int v = 0; socklen_t vl = sizeof v;
    if (family == 6) {
#ifdef IPV6_DONTFRAG
        check("IPV6_DONTFRAG set", getsockopt(a, IPPROTO_IPV6, IPV6_DONTFRAG, &v, &vl) == 0 && v == 1);
#endif
    } else {
#if defined(IP_MTU_DISCOVER) && defined(IP_PMTUDISC_PROBE)
        check("IP_MTU_DISCOVER = IP_PMTUDISC_PROBE", getsockopt(a, IPPROTO_IP, IP_MTU_DISCOVER, &v, &vl) == 0 && v == IP_PMTUDISC_PROBE);
#elif defined(IP_DONTFRAG)
        check("IP_DONTFRAG set", getsockopt(a, IPPROTO_IP, IP_DONTFRAG, &v, &vl) == 0 && v == 1);
#endif
    }
    check("bad family", rkttls_udp_open(5, any, 0) == -EAFNOSUPPORT);
    check("close", rkttls_udp_close(a) == 0 && rkttls_udp_close(b) == 0);
}

int main(void) {
    family_test(4);
    family_test(6);
    uint8_t ip[16]; int fam = 0;
    check("resolve localhost", rkttls_udp_resolve("localhost", 443, 4, ip, &fam) == 0 && fam == 4 && ip[0] == 127);
    int r = rkttls_udp_resolve("127.0.0.1", 443, 6, ip, &fam);   // an IPv4 literal as IPv6: no answer
    check("resolve failure is an EAI code", r != 0 && rkttls_udp_resolve_strerror(r) != NULL);
    printf("udp: %d passed, %d failed\n", passed, failed);
    return failed ? 1 : 0;
}
