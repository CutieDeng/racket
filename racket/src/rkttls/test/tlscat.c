// tlscat host port [sni] [ca.pem|-k] [alpn-list] [-2]  -- HTTP GET over TLS 1.3; -2 = connect twice (second should resume)
// env RKTTLS_PQ=1 sends the X25519MLKEM768 share eagerly.
#include "rkttls.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <netdb.h>
#include <sys/socket.h>
static int one_round(rkttls_ctx *ctx, struct addrinfo *res, const char *sni, int show) {
    int fd = socket(AF_INET, SOCK_STREAM, 0); if (connect(fd, res->ai_addr, res->ai_addrlen) < 0) { perror("connect"); return 1; }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE   // macOS; elsewhere the library sends with MSG_NOSIGNAL
    int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    rkttls *t = rkttls_new(ctx, fd, sni);
    int r; while ((r = rkttls_handshake(t)) != RKTTLS_OK) { if (r == RKTTLS_ERROR) { fprintf(stderr, "handshake: %s\n", rkttls_error_string(t)); return 1; } struct pollfd p = { fd, r == RKTTLS_WANT_WRITE ? POLLOUT : POLLIN, 0 }; poll(&p, 1, 5000); }
    printf("handshake ok: suite=%s group=%s alpn=%s hrr=%d resumed=%d\n", rkttls_cipher_name(t), rkttls_group_name(t), rkttls_alpn_selected(t), rkttls_hrr(t), rkttls_resumed(t));
    char req[512]; int n = snprintf(req, sizeof req, "GET / HTTP/1.1\r\nHost: %s\r\nUser-Agent: rkttls/0.2\r\nConnection: close\r\n\r\n", sni);
    long w; while ((w = rkttls_write(t, req, (size_t)n)) == RKTTLS_WANT_WRITE) { struct pollfd p = { fd, POLLOUT, 0 }; poll(&p, 1, 5000); }
    if (w < 0) { fprintf(stderr, "write: %s\n", rkttls_error_string(t)); return 1; }
    char buf[65536]; size_t total = 0; int shown = !show;
    for (;;) {
        long rr = rkttls_read(t, buf, sizeof buf);
        if (rr > 0) { total += (size_t)rr; if (!shown) { fwrite(buf, 1, (size_t)(rr < 300 ? rr : 300), stdout); printf("%s\n", rr > 300 ? "\n..." : ""); shown = 1; } continue; }
        if (rr == RKTTLS_WANT_READ) { struct pollfd p = { fd, POLLIN, 0 }; if (poll(&p, 1, 5000) <= 0) { fprintf(stderr, "timeout\n"); break; } continue; }
        if (rr == RKTTLS_CLOSED || rr == RKTTLS_EOF) { printf("end: %s\n", rr == RKTTLS_CLOSED ? "close_notify" : "transport EOF without close_notify"); break; }
        fprintf(stderr, "read: %s\n", rkttls_error_string(t)); return 1;
    }
    printf("received %zu bytes, records in=%llu out=%llu\n", total, (unsigned long long)rkttls_records_in(t), (unsigned long long)rkttls_records_out(t));
    rkttls_shutdown(t); rkttls_free(t); close(fd); return 0;
}
int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: tlscat host port [sni] [ca.pem|-k] [alpn] [-2]\n"); return 2; }
    const char *host = argv[1], *port = argv[2], *sni = argc > 3 ? argv[3] : host, *ca = argc > 4 ? argv[4] : "-k", *alpn = argc > 5 && strcmp(argv[5], "-2") ? argv[5] : NULL;
    int twice = (argc > 5 && !strcmp(argv[5], "-2")) || (argc > 6 && !strcmp(argv[6], "-2"));
    int insecure = !strcmp(ca, "-k");
    rkttls_ctx *ctx = rkttls_ctx_new_client(insecure ? NULL : ca, !insecure, alpn);
    if (rkttls_ctx_error(ctx)) { fprintf(stderr, "ctx: %s\n", rkttls_ctx_error(ctx)); return 1; }
    if (getenv("RKTTLS_PQ")) rkttls_ctx_set_pq_eager(ctx, 1);
    struct addrinfo h = { 0 }, *res; h.ai_family = AF_INET; h.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, port, &h, &res)) { fprintf(stderr, "resolve failed\n"); return 1; }
    int rc = one_round(ctx, res, sni, 1);
    if (!rc && twice) { usleep(100000); rc = one_round(ctx, res, sni, 0); }
    rkttls_ctx_free(ctx); return rc;
}
