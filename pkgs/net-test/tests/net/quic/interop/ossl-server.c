// A QUIC echo server on OpenSSL's QUIC server API (OpenSSL 3.5 and later), the peer for
// interop/openssl.rkt: accepts connections with ALPN h3 on 127.0.0.1:PORT, echoes every
// bidirectional stream back (data, then FIN), and serves until killed. One connection at a time.
// Build: cc ossl-server.c -I$OSSL/include -L$OSSL/lib -lssl -lcrypto -o ossl-server
// usage: ossl-server PORT CERT KEY
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/quic.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int alpn_select(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                       const unsigned char *in, unsigned int inlen, void *arg) {
    static const unsigned char h3[] = "h3";
    for (unsigned int i = 0; i < inlen; i += 1 + in[i])
        if (in[i] == 2 && i + 3 <= inlen && memcmp(in + i + 1, h3, 2) == 0) { *out = in + i + 1; *outlen = 2; return SSL_TLSEXT_ERR_OK; }
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

static void echo_stream(SSL *stream) {
    unsigned char buf[16384];
    size_t n, total = 0;
    for (;;) {
        if (SSL_read_ex(stream, buf, sizeof buf, &n)) {
            size_t w;
            if (!SSL_write_ex(stream, buf, n, &w) || w != n) { fprintf(stderr, "write failed\n"); break; }
            total += n;
            continue;
        }
        int e = SSL_get_error(stream, 0);
        if (e == SSL_ERROR_ZERO_RETURN) { SSL_stream_conclude(stream, 0); break; }   // FIN: echo done
        fprintf(stderr, "read error %d\n", e); ERR_print_errors_fp(stderr); break;
    }
    fprintf(stderr, "ossl-server: echoed %zu bytes\n", total);
}

int main(int argc, char **argv) {
    if (argc != 4) { fprintf(stderr, "usage: ossl-server PORT CERT KEY\n"); return 2; }
    SSL_CTX *ctx = SSL_CTX_new(OSSL_QUIC_server_method());
    if (!ctx || SSL_CTX_use_certificate_chain_file(ctx, argv[2]) <= 0
        || SSL_CTX_use_PrivateKey_file(ctx, argv[3], SSL_FILETYPE_PEM) <= 0) { ERR_print_errors_fp(stderr); return 1; }
    SSL_CTX_set_alpn_select_cb(ctx, alpn_select, NULL);
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_port = htons((uint16_t)atoi(argv[1])); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) < 0) { perror("bind"); return 1; }
    SSL *listener = SSL_new_listener(ctx, 0);
    if (!listener || !SSL_set_fd(listener, fd) || !SSL_listen(listener)) { ERR_print_errors_fp(stderr); return 1; }
    fprintf(stderr, "ossl-server: listening on %s\n", argv[1]);
    for (;;) {
        SSL *conn = SSL_accept_connection(listener, 0);
        if (!conn) { ERR_print_errors_fp(stderr); continue; }
        SSL_set_incoming_stream_policy(conn, SSL_INCOMING_STREAM_POLICY_ACCEPT, 0);
        SSL_set_default_stream_mode(conn, SSL_DEFAULT_STREAM_MODE_NONE);
        fprintf(stderr, "ossl-server: connection, %s\n", SSL_get_cipher(conn));
        SSL *stream;
        while ((stream = SSL_accept_stream(conn, 0)) != NULL) {
            echo_stream(stream);
            SSL_free(stream);
        }
        while (SSL_shutdown(conn) != 1) { }
        SSL_free(conn);
    }
}
