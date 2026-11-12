// threads: N threads run connections concurrently over socketpairs, sharing one server context
// and one client context (ticket cache, counters). Built with ThreadSanitizer (make tsantest);
// any data race in rkttls makes TSan report it and the run exit non-zero (ROADMAP §2 #5).
// usage: threads server.crt server.key ca.crt [threads] [connections-per-thread]
#include "rkttls.h"
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static rkttls_ctx *sc, *cc;
static int per_thread = 20;

static int one_connection(void) {
    int fd[2]; if (socketpair(AF_UNIX, SOCK_STREAM, 0, fd)) return 0;
    for (int i = 0; i < 2; i++) {
        fcntl(fd[i], F_SETFL, fcntl(fd[i], F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
        int one = 1; setsockopt(fd[i], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    }
    rkttls *s = rkttls_new(sc, fd[0], NULL), *c = rkttls_new(cc, fd[1], "localhost");
    int ok = s && c;
    for (int k = 0; ok && k < 20000 && !(rkttls_handshake_done(c) && rkttls_handshake_done(s)); k++) {
        int rc = rkttls_handshake(c), rs = rkttls_handshake(s);
        if (rc == RKTTLS_ERROR || rs == RKTTLS_ERROR) { fprintf(stderr, "handshake: %s / %s\n", rkttls_error_string(c), rkttls_error_string(s)); ok = 0; }
        else if (rc != RKTTLS_OK && rs != RKTTLS_OK) { struct pollfd p[2] = { { fd[0], POLLIN, 0 }, { fd[1], POLLIN, 0 } }; poll(p, 2, 50); }
    }
    // one round trip, so the client also reads the server's NewSessionTicket into the shared cache
    uint8_t msg[256], got[256]; memset(msg, 'q', sizeof msg); size_t n = 0;
    if (ok && rkttls_write(c, msg, sizeof msg) != (long)sizeof msg) ok = 0;
    for (int k = 0; ok && k < 2000 && n < sizeof got; k++) { long r = rkttls_read(s, got + n, sizeof got - n); if (r > 0) n += (size_t)r; else if (r == RKTTLS_ERROR) ok = 0; else { struct pollfd p = { fd[0], POLLIN, 0 }; poll(&p, 1, 50); } }
    if (ok && rkttls_write(s, got, n) != (long)n) ok = 0;
    n = 0;
    for (int k = 0; ok && k < 2000 && n < sizeof got; k++) { long r = rkttls_read(c, got + n, sizeof got - n); if (r > 0) n += (size_t)r; else if (r == RKTTLS_ERROR) ok = 0; else { struct pollfd p = { fd[1], POLLIN, 0 }; poll(&p, 1, 50); } }
    ok = ok && n == sizeof msg && !memcmp(got, msg, n);
    rkttls_free(c); rkttls_free(s); close(fd[0]); close(fd[1]);
    return ok;
}
static void *worker(void *arg) {
    long *failed = arg;
    for (int i = 0; i < per_thread; i++) if (!one_connection()) (*failed)++;
    return NULL;
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: threads server.crt server.key ca.crt [threads] [connections]\n"); return 2; }
    int nthreads = argc > 4 ? atoi(argv[4]) : 8; if (argc > 5) per_thread = atoi(argv[5]);
    signal(SIGPIPE, SIG_IGN);
    sc = rkttls_ctx_new_server(argv[1], argv[2], "h1"); cc = rkttls_ctx_new_client(argv[3], 1, "h1");
    if (rkttls_ctx_error(sc) || rkttls_ctx_error(cc)) { fprintf(stderr, "ctx: %s %s\n", rkttls_ctx_error(sc), rkttls_ctx_error(cc)); return 2; }
    pthread_t th[64]; long failed[64] = { 0 }; if (nthreads > 64) nthreads = 64;
    for (int i = 0; i < nthreads; i++) pthread_create(&th[i], NULL, worker, &failed[i]);
    long bad = 0; for (int i = 0; i < nthreads; i++) { pthread_join(th[i], NULL); bad += failed[i]; }
    uint64_t cnt[6]; rkttls_counters(cnt);
    printf("threads: %d x %d connections, %ld failed; counters: sends=%llu recvs=%llu send_bytes=%llu recv_bytes=%llu\n",
           nthreads, per_thread, bad, (unsigned long long)cnt[0], (unsigned long long)cnt[2], (unsigned long long)cnt[5], (unsigned long long)cnt[4]);
    rkttls_ctx_free(sc); rkttls_ctx_free(cc);
    return bad ? 1 : 0;
}
