// loopback: rkttls client <-> rkttls server over TCP on 127.0.0.1, non-blocking, poll-driven.
#include "rkttls.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <time.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
static void nb(int fd) { fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK); }
static double now(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC_RAW, &ts); return ts.tv_sec + ts.tv_nsec * 1e-9; }
static int wait_fd(int fd, int w) { struct pollfd p = { fd, w ? POLLOUT : POLLIN, 0 }; return poll(&p, 1, 2000); }
static int drive_hs(rkttls *a, int fa, rkttls *b, int fb) {   // both sides until done
    int ra = RKTTLS_WANT_READ, rb = RKTTLS_WANT_READ, guard = 0;
    while ((!rkttls_handshake_done(a) || !rkttls_handshake_done(b)) && guard++ < 10000) {
        ra = rkttls_handshake(a); if (ra == RKTTLS_ERROR) { fprintf(stderr, "A: %s\n", rkttls_error_string(a)); return -1; }
        rb = rkttls_handshake(b); if (rb == RKTTLS_ERROR) { fprintf(stderr, "B: %s\n", rkttls_error_string(b)); return -1; }
        if (ra != RKTTLS_OK && rb != RKTTLS_OK) { struct pollfd p[2] = { { fa, ra == RKTTLS_WANT_WRITE ? POLLOUT : POLLIN, 0 }, { fb, rb == RKTTLS_WANT_WRITE ? POLLOUT : POLLIN, 0 } }; poll(p, 2, 2000); }
    }
    return 0;
}
int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: loopback server.crt server.key ca.crt\n"); return 2; }
    rkttls_ctx *sc = rkttls_ctx_new_server(argv[1], argv[2], "h1"); rkttls_ctx *cc = rkttls_ctx_new_client(argv[3], 1, "h1");
    if (rkttls_ctx_error(sc) || rkttls_ctx_error(cc)) { fprintf(stderr, "ctx: %s / %s\n", rkttls_ctx_error(sc), rkttls_ctx_error(cc)); return 1; }
    int lfd = socket(AF_INET, SOCK_STREAM, 0); int one = 1; setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in sa = { 0 }; sa.sin_family = AF_INET; sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK); sa.sin_port = 0;
    bind(lfd, (struct sockaddr *)&sa, sizeof sa); listen(lfd, 8); socklen_t sl = sizeof sa; getsockname(lfd, (struct sockaddr *)&sa, &sl);
    int cfd = socket(AF_INET, SOCK_STREAM, 0); connect(cfd, (struct sockaddr *)&sa, sizeof sa); int sfd = accept(lfd, NULL, NULL);
    nb(cfd); nb(sfd);
#ifdef SO_NOSIGPIPE   // macOS; elsewhere the library sends with MSG_NOSIGNAL
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one); setsockopt(sfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    rkttls *s = rkttls_new(sc, sfd, NULL), *c = rkttls_new(cc, cfd, "localhost");
    double t0 = now();
    if (drive_hs(c, cfd, s, sfd)) return 1;
    printf("handshake ok in %.2f ms: suite=%s group=%s alpn=%s/%s\n", (now() - t0) * 1e3, rkttls_cipher_name(c), rkttls_group_name(c), rkttls_alpn_selected(c), rkttls_alpn_selected(s));
    // data: client sends N bytes, server echoes, client verifies
    size_t N = 4u << 20; uint8_t *src = malloc(N), *got = malloc(N), tmp[65536]; for (size_t i = 0; i < N; i++) src[i] = (uint8_t)(i * 2654435761u >> 13);
    size_t sent = 0, recvd = 0, echoed = 0; size_t sbuf_n = 0; uint8_t *sbuf = malloc(N); int guard = 0; t0 = now();
    while (recvd < N && guard++ < 1000000) {
        int progress = 0;
        if (sent < N) { long w = rkttls_write(c, src + sent, N - sent); if (w > 0) { sent += (size_t)w; progress = 1; } else if (w == RKTTLS_ERROR) { fprintf(stderr, "cw: %s\n", rkttls_error_string(c)); return 1; } }
        long r = rkttls_read(s, tmp, sizeof tmp); if (r > 0) { memcpy(sbuf + sbuf_n, tmp, (size_t)r); sbuf_n += (size_t)r; progress = 1; } else if (r == RKTTLS_ERROR) { fprintf(stderr, "sr: %s\n", rkttls_error_string(s)); return 1; }
        if (echoed < sbuf_n) { long w = rkttls_write(s, sbuf + echoed, sbuf_n - echoed); if (w > 0) { echoed += (size_t)w; progress = 1; } else if (w == RKTTLS_ERROR) { fprintf(stderr, "sw: %s\n", rkttls_error_string(s)); return 1; } }
        r = rkttls_read(c, got + recvd, N - recvd); if (r > 0) { recvd += (size_t)r; progress = 1; } else if (r == RKTTLS_ERROR) { fprintf(stderr, "cr: %s\n", rkttls_error_string(c)); return 1; }
        if (!progress) { struct pollfd p[2] = { { cfd, POLLIN | POLLOUT, 0 }, { sfd, POLLIN | POLLOUT, 0 } }; poll(p, 2, 1000); }
    }
    double dt = now() - t0;
    printf("echo %zu bytes ok=%d in %.1f ms (%.0f MB/s one way, x2 encrypt + x2 decrypt), records c->s %llu\n", N, memcmp(src, got, N) == 0, dt * 1e3, N / dt / 1e6, (unsigned long long)rkttls_records_out(c));
    rkttls_shutdown(c); wait_fd(sfd, 0); uint8_t x[16]; long r = rkttls_read(s, x, 16); printf("server sees close_notify: %s\n", r == RKTTLS_CLOSED ? "yes" : "no");
    rkttls_free(c); rkttls_free(s); rkttls_ctx_free(sc); rkttls_ctx_free(cc);
    return memcmp(src, got, N) != 0;
}
