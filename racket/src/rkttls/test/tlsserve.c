// tlsserve port cert key [count] [--alpn list] [--cert pem --key pem]...  -- minimal HTTPS server; SNI selects among certs
#include "rkttls.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <netinet/in.h>
int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: tlsserve port cert key [count] [--alpn list] [--cert pem --key pem]...\n"); return 2; }
    int count = argc > 4 && argv[4][0] != '-' ? atoi(argv[4]) : 1; const char *alpn = "http/1.1";
    for (int i = 4; i < argc; i++) if (!strcmp(argv[i], "--alpn") && i + 1 < argc) alpn = argv[++i];
    rkttls_ctx *ctx = rkttls_ctx_new_server(argv[2], argv[3], alpn); if (rkttls_ctx_error(ctx)) { fprintf(stderr, "ctx: %s\n", rkttls_ctx_error(ctx)); return 1; }
    for (int i = 4; i < argc; i++) if (!strcmp(argv[i], "--cert") && i + 3 < argc && !strcmp(argv[i + 2], "--key")) { if (!rkttls_ctx_add_cert(ctx, argv[i + 1], argv[i + 3])) { fprintf(stderr, "add cert: %s\n", rkttls_ctx_error(ctx)); return 1; } i += 3; }
    int lfd = socket(AF_INET, SOCK_STREAM, 0), one = 1; setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in sa = { 0 }; sa.sin_family = AF_INET; sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK); sa.sin_port = htons((uint16_t)atoi(argv[1]));
    if (bind(lfd, (struct sockaddr *)&sa, sizeof sa) < 0) { perror("bind"); return 1; } listen(lfd, 16);
    fprintf(stderr, "tlsserve listening on %s\n", argv[1]);
    for (int k = 0; k < count; k++) {
        int fd = accept(lfd, NULL, NULL); if (fd < 0) continue;
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE   // macOS; elsewhere the library sends with MSG_NOSIGNAL
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
        rkttls *t = rkttls_new(ctx, fd, NULL); int r, ok = 1;
        while ((r = rkttls_handshake(t)) != RKTTLS_OK) { if (r == RKTTLS_ERROR) { fprintf(stderr, "conn %d handshake: %s\n", k, rkttls_error_string(t)); ok = 0; break; } struct pollfd p = { fd, r == RKTTLS_WANT_WRITE ? POLLOUT : POLLIN, 0 }; if (poll(&p, 1, 5000) <= 0) { fprintf(stderr, "conn %d: handshake timeout\n", k); ok = 0; break; } }
        if (ok) {
            fprintf(stderr, "conn %d: suite=%s group=%s alpn=%s sni=%s hrr=%d resumed=%d\n", k, rkttls_cipher_name(t), rkttls_group_name(t), rkttls_alpn_selected(t), rkttls_sni(t), rkttls_hrr(t), rkttls_resumed(t));
            char buf[8192]; size_t n = 0; long rr;
            for (;;) { rr = rkttls_read(t, buf + n, sizeof buf - n - 1); if (rr > 0) { n += (size_t)rr; buf[n] = 0; if (strstr(buf, "\r\n\r\n")) break; continue; } if (rr == RKTTLS_WANT_READ) { struct pollfd p = { fd, POLLIN, 0 }; if (poll(&p, 1, 5000) <= 0) break; continue; } break; }
            if (n) { static const char resp[] = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 13\r\nConnection: close\r\n\r\nhello rkttls\n";
                     long w; while ((w = rkttls_write(t, resp, sizeof resp - 1)) == RKTTLS_WANT_WRITE) { struct pollfd p = { fd, POLLOUT, 0 }; poll(&p, 1, 5000); } }
            rkttls_shutdown(t);
        }
        rkttls_free(t); close(fd);
    }
    rkttls_ctx_free(ctx); return 0;
}
