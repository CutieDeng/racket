// sigpipe: writing to a connection whose peer has closed must return RKTTLS_ERROR, not kill the
// process with SIGPIPE (ROADMAP §2 #6). The caller sets neither SO_NOSIGPIPE nor SIG_IGN here.
// The write runs in a child process; the parent checks how the child ended.
// usage: sigpipe server.crt server.key ca.crt
#include "rkttls.h"
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static int child(const char *crt, const char *key, const char *ca) {
    signal(SIGPIPE, SIG_DFL);
    rkttls_ctx *sc = rkttls_ctx_new_server(crt, key, NULL), *cc = rkttls_ctx_new_client(ca, 1, NULL);
    if (rkttls_ctx_error(sc) || rkttls_ctx_error(cc)) return 2;
    int fd[2]; if (socketpair(AF_UNIX, SOCK_STREAM, 0, fd)) return 2;
    for (int i = 0; i < 2; i++) fcntl(fd[i], F_SETFL, fcntl(fd[i], F_GETFL) | O_NONBLOCK);
    rkttls *s = rkttls_new(sc, fd[0], NULL), *c = rkttls_new(cc, fd[1], "localhost");
    for (int k = 0; k < 20000 && !(rkttls_handshake_done(c) && rkttls_handshake_done(s)); k++) {
        int rc = rkttls_handshake(c), rs = rkttls_handshake(s);
        if (rc == RKTTLS_ERROR || rs == RKTTLS_ERROR) return 3;
        if (rc != RKTTLS_OK && rs != RKTTLS_OK) { struct pollfd p[2] = { { fd[0], POLLIN, 0 }, { fd[1], POLLIN, 0 } }; poll(p, 2, 50); }
    }
    rkttls_free(s); close(fd[0]);          // the server side goes away
    char buf[4096]; memset(buf, 'z', sizeof buf);
    for (int i = 0; i < 64; i++) {         // the first write may still be buffered; later ones hit EPIPE
        long w = rkttls_write(c, buf, sizeof buf);
        if (w == RKTTLS_ERROR) { printf("sigpipe: write after peer close -> RKTTLS_ERROR (%s)\n", rkttls_error_string(c)); fflush(stdout); return 0; }
    }
    return 4;
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: sigpipe server.crt server.key ca.crt\n"); return 2; }
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) _exit(child(argv[1], argv[2], argv[3]));
    int st = 0; waitpid(pid, &st, 0);
    if (WIFSIGNALED(st)) { printf("sigpipe: FAIL, child killed by signal %d%s\n", WTERMSIG(st), WTERMSIG(st) == SIGPIPE ? " (SIGPIPE)" : ""); return 1; }
    if (WEXITSTATUS(st)) { printf("sigpipe: FAIL, child exit %d\n", WEXITSTATUS(st)); return 1; }
    printf("sigpipe: ok\n");
    return 0;
}
