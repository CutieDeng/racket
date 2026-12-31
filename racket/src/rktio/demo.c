#ifndef _GNU_SOURCE
# define _GNU_SOURCE /* for `RTLD_NEXT` */
#endif
#include "rktio.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef RKTIO_SYSTEM_UNIX
# include <dlfcn.h>
# include <fcntl.h>
# include <netdb.h>
# include <pthread.h>
# include <sys/socket.h>
# include <sys/uio.h>
# include <unistd.h>
#endif

static void do_check_valid(rktio_t *rktio, int ok, int where)
{
  /* Beware that a reported error is nonsense if the failure
     was an unexpected result insteda of an error result. */
  if (!ok) {
    printf(">> ERROR at %d: %d@%d = %s\n",
           where,
           rktio_get_last_error(rktio),
           rktio_get_last_error_kind(rktio),
           rktio_get_error_string(rktio,
                                  rktio_get_last_error_kind(rktio),
                                  rktio_get_last_error(rktio)));
  }
}

static void do_check_expected_error(rktio_t *rktio, int err, int where)
{
  if (!err) {
    printf(">> ERROR expected at %d\n",
           where);
  }
}

static void do_check_expected_racket_error(rktio_t *rktio, int err, int what, int where)
{
  if (!err) {
    printf(">> ERROR expected at %d\n",
           where);
  } else if ((what != rktio_get_last_error(rktio))
             || (RKTIO_ERROR_KIND_RACKET != rktio_get_last_error_kind(rktio))) {
    printf(">> WRONG ERROR at %d: %d@%d = %s\n",
           where,
           rktio_get_last_error(rktio),
           rktio_get_last_error_kind(rktio),
           rktio_get_error_string(rktio,
                                  rktio_get_last_error_kind(rktio),
                                  rktio_get_last_error(rktio)));
  }
}

#define check_valid(e) do_check_valid(rktio, ((e)?1:0), __LINE__)
#define check_expected_error(e) do_check_expected_error(rktio, e, __LINE__)
#define check_expected_racket_error(e, what) do_check_expected_racket_error(rktio, e, what, __LINE__)

static rktio_ltps_t *try_check_ltps(rktio_t *rktio,
                                    rktio_fd_t *fd, /* read mode */
                                    rktio_fd_t *fd2, /* write mode */
                                    rktio_ltps_handle_t **_h1, 
                                    rktio_ltps_handle_t **_h2)
{
  rktio_ltps_t *lt;
  rktio_ltps_handle_t *h1, *h2, *hx, *hy;

  lt = rktio_ltps_open(rktio);

  /* Add read handle for fd1 */
  h1 = rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_CHECK_READ);
  if (!h1
      && (rktio_get_last_error_kind(rktio) == RKTIO_ERROR_KIND_RACKET)
      && (rktio_get_last_error(rktio) == RKTIO_ERROR_UNSUPPORTED)) {
    rktio_ltps_close(rktio, lt);
    return NULL;
  }
  check_expected_racket_error(!h1, RKTIO_ERROR_LTPS_NOT_FOUND);
  h1 = rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_CREATE_READ);
  check_valid(h1);
  hx = rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_CREATE_READ);
  check_valid(hx == h1);
  hx = rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_CHECK_WRITE);
  check_expected_racket_error(!hx, RKTIO_ERROR_LTPS_NOT_FOUND);

  /* Add write handle for fd2 */
  h2 = rktio_ltps_add(rktio, lt, fd2, RKTIO_LTPS_CHECK_READ);
  check_expected_racket_error(!h2, RKTIO_ERROR_LTPS_NOT_FOUND);
  h2 = rktio_ltps_add(rktio, lt, fd2, RKTIO_LTPS_CHECK_WRITE);
  check_expected_racket_error(!h2, RKTIO_ERROR_LTPS_NOT_FOUND);
  h2 = rktio_ltps_add(rktio, lt, fd2, RKTIO_LTPS_CREATE_WRITE);
  check_valid(h2);
  hx = rktio_ltps_add(rktio, lt, fd2, RKTIO_LTPS_CREATE_READ);
  check_valid(hx);

  /* Removing `fd2` should signal the handles `h2` and `hx` */
  hy = rktio_ltps_add(rktio, lt, fd2, RKTIO_LTPS_REMOVE);
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_REMOVED);
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_valid((hy == h2) || (hy == hx));
  free(hy);
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_valid((hy == h2) || (hy == hx));
  free(hy);
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_NOT_FOUND);
  /* Add write handle for fd2 again: */
  h2 = rktio_ltps_add(rktio, lt, fd2, RKTIO_LTPS_CREATE_WRITE);
  check_valid(h2);

  *_h1 = h1;
  *_h2 = h2;

  return lt;
}

void check_ltps_write_ready(rktio_t *rktio, rktio_ltps_t *lt, rktio_ltps_handle_t *h2)
{
  rktio_ltps_handle_t *hy;

  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_NOT_FOUND);

  check_valid(rktio_ltps_poll(rktio, lt));
  
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_valid(hy == h2);
  rktio_free(hy);
  
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_NOT_FOUND);
}

void check_ltps_read_ready(rktio_t *rktio, rktio_ltps_t *lt, rktio_ltps_handle_t *h1)
{
  rktio_ltps_handle_t *hy;

  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_NOT_FOUND);
  
  check_valid(rktio_ltps_poll(rktio, lt));
  
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_valid(hy == h1);
  rktio_free(hy);
  
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_NOT_FOUND);
}

void check_ltps_read_and_write_ready(rktio_t *rktio, rktio_ltps_t *lt, rktio_ltps_handle_t *h1, rktio_ltps_handle_t *h2)
{
  rktio_ltps_handle_t *hy;

  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_NOT_FOUND);

  check_valid(rktio_ltps_poll(rktio, lt));
  
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  if (hy == h1) {
    rktio_free(hy);
    hy = rktio_ltps_get_signaled_handle(rktio, lt);
    check_valid(hy == h2);
  } else {
    check_valid(hy == h2);
    rktio_free(hy);
    hy = rktio_ltps_get_signaled_handle(rktio, lt);
    check_valid(hy == h1);
  }
  rktio_free(hy);

  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_NOT_FOUND);
}

static void check_hello_content(rktio_t *rktio, char *fn)
{
  rktio_fd_t *fd;
  intptr_t amt;
  char buffer[256];
  
  fd = rktio_open(rktio, fn, RKTIO_OPEN_READ);
  check_valid(fd);
  check_valid(rktio_poll_read_ready(rktio, fd) == RKTIO_POLL_READY);
  amt = rktio_read(rktio, fd, buffer, sizeof(buffer));
  check_valid(amt == 5);
  check_valid(!strncmp(buffer, "hello", 5));
  amt = rktio_read(rktio, fd, buffer, sizeof(buffer));
  check_valid(amt == RKTIO_READ_EOF);
  check_valid(rktio_close(rktio, fd));
}

static void wait_read(rktio_t *rktio, rktio_fd_t *fd)
{
  while (rktio_poll_read_ready(rktio, fd) == RKTIO_POLL_NOT_READY) {
    rktio_poll_set_t *ps;
    ps = rktio_make_poll_set(rktio);
    check_valid(ps);
    rktio_poll_add(rktio, fd, ps, RKTIO_POLL_READ);
    rktio_sleep(rktio, 0, ps, NULL);
    rktio_poll_set_forget(rktio, ps);
  }
}

/* On Unix, we expect writing to a pipe to make the bytes
   immediately available. On Windows, we expect a delay. */
#ifdef RKTIO_SYSTEM_UNIX
# define PIPE_IMMEDIATELY_READY 1
#else
# define PIPE_IMMEDIATELY_READY 0
#endif

static void check_read_write_pair(rktio_t *rktio, rktio_fd_t *fd, rktio_fd_t *fd2, int immediate_available)
{
  rktio_ltps_t *lt;
  rktio_ltps_handle_t *h1, *h2;
  intptr_t amt;
  char buffer[256];

  lt = try_check_ltps(rktio, fd, fd2, &h1, &h2);
  /* We expect `lt` to work everywhere exception Windows and with kqueue on non-sockets: */
#if !defined(RKTIO_SYSTEM_WINDOWS)
# if !defined(HAVE_KQUEUE_SYSCALL)
  check_valid(lt);
# else
  if (rktio_fd_is_socket(rktio, fd) && rktio_fd_is_socket(rktio, fd2))
    check_valid(lt);
# endif
#endif

  /* fd2 can write, fd cannot yet read */
  check_valid(!rktio_poll_read_ready(rktio, fd));
  if (lt)
    check_ltps_write_ready(rktio, lt, h2);

  /* Round-trip data through pipe: */
  if (rktio_fd_is_udp(rktio, fd2)) {
    amt = rktio_udp_sendto(rktio, fd2, NULL, "hola\n", 5);
  } else
    amt = rktio_write(rktio, fd2, "hola\n", 5);
  check_valid(amt == 5);
  
  if (!immediate_available) {
    /* Wait for read to be ready; should not block for long */
    wait_read(rktio, fd);
  }

  check_valid(rktio_poll_read_ready(rktio, fd) == RKTIO_POLL_READY);
  if (lt) {
    check_ltps_read_ready(rktio, lt, h1);
    rktio_ltps_close(rktio, lt);
  }

  if (rktio_fd_is_udp(rktio, fd)) {
    rktio_length_and_addrinfo_t *r;
    do {
      r = rktio_udp_recvfrom(rktio, fd, buffer, sizeof(buffer));
    } while (!r
             && (rktio_get_last_error_kind(rktio) == RKTIO_ERROR_KIND_RACKET)
             && (rktio_get_last_error(rktio) == RKTIO_ERROR_INFO_TRY_AGAIN));
    check_valid(r);
    amt = r->len;
    free(r->address[0]);
    free(r->address[1]);
    free(r->address);
    free(r);
  } else
    amt = rktio_read(rktio, fd, buffer, sizeof(buffer));
  check_valid(amt == 5);
  check_valid(!strncmp(buffer, "hola\n", 5));
  check_valid(!rktio_poll_read_ready(rktio, fd));

  /* Close pipe ends: */
  check_valid(rktio_close(rktio, fd2));

  if (!rktio_fd_is_udp(rktio, fd)) {
    if (!immediate_available) {
      /* Wait for EOF to be ready; should not block for long */
      wait_read(rktio, fd);
    }
    
    amt = rktio_read(rktio, fd, buffer, sizeof(buffer));
    check_valid(amt == RKTIO_READ_EOF);
  }
  
  check_valid(rktio_close(rktio, fd));
}

#define AMOUNT_TO_WRITE_AND_BLOCK 1000000
#define AMOUNT_FOR_UDP 1000

static void check_fill_write(rktio_t *rktio, rktio_fd_t *fd2, rktio_addrinfo_t *dest_addr, intptr_t limit, int verbose)
{
  intptr_t i, amt;
  
  if (!limit)
    limit = AMOUNT_TO_WRITE_AND_BLOCK;
  
  /* should eventually block, unless UDP: */
  for (i = 0; i < limit; i++) {
    if (dest_addr) {
      amt = rktio_udp_sendto(rktio, fd2, dest_addr, "hello", 5);
    } else
      amt = rktio_write(rktio, fd2, "hello", 5);
    check_valid(amt != RKTIO_WRITE_ERROR);
    if (!amt)
      break;
    if (amt == RKTIO_WRITE_ERROR)
      break;
  }
  check_valid(i > 0);
  if (!rktio_fd_is_udp(rktio, fd2))
    check_valid(i < limit);
  if (verbose)
    printf(" write full after %ld\n", (long)i);

#ifdef RKTIO_SYSTEM_WINDOWS
  if (rktio_fd_is_socket(rktio, fd2)) {
    check_valid(rktio_poll_write_flushed(rktio, fd2) == RKTIO_POLL_READY);
  } else {
    /* pipe needs reader to count as flushed */
    check_valid(rktio_poll_write_flushed(rktio, fd2) == RKTIO_POLL_NOT_READY);
    {
      /* Make sure that flushing doesn't claim to finish even if
	 we sleep for a while, because flushing on Windows means
	 data is received by the other end. */
      rktio_poll_set_t *ps;
      double start;
      ps = rktio_make_poll_set(rktio);
      check_valid(ps);
      rktio_poll_add(rktio, fd2, ps, RKTIO_POLL_FLUSH);
      start = rktio_get_inexact_milliseconds();
      rktio_sleep(rktio, 0.1, ps, NULL);
      check_valid(rktio_get_inexact_milliseconds() - start > 0.1);
      rktio_poll_set_forget(rktio, ps);
      check_valid(rktio_poll_write_flushed(rktio, fd2) == RKTIO_POLL_NOT_READY);
    }
  }
#else
  check_valid(rktio_poll_write_flushed(rktio, fd2) == RKTIO_POLL_READY);
#endif
}

static void check_drain_read(rktio_t *rktio, rktio_fd_t *fd2, intptr_t limit, int verbose)
{
  intptr_t i, amt;
  char buffer[256];

  if (!limit)
    limit = AMOUNT_TO_WRITE_AND_BLOCK;

  /* should eventually block: */
  for (i = 0; i < limit; i++) {
    amt = rktio_read(rktio, fd2, buffer, sizeof(buffer));
    check_valid(amt != RKTIO_READ_ERROR);
    check_valid(amt != RKTIO_READ_EOF);
    if (!amt)
      break;
  }
  check_valid(i > 0);
  check_valid(i < limit);
  if (verbose)
    printf(" read empty after %ld\n", (long)i);
}

#ifdef RKTIO_SYSTEM_UNIX

/* Checks that exactly `h` is signaled by a poll, or nothing if `h` is NULL */
static void check_ltps_signals(rktio_t *rktio, rktio_ltps_t *lt, rktio_ltps_handle_t *h)
{
  rktio_ltps_handle_t *hy;

  (void)rktio_ltps_poll(rktio, lt);
  hy = rktio_ltps_get_signaled_handle(rktio, lt);
  if (h) {
    check_valid(hy == h);
    rktio_free(hy);
    hy = rktio_ltps_get_signaled_handle(rktio, lt);
  }
  check_expected_racket_error(!hy, RKTIO_ERROR_LTPS_NOT_FOUND);
}

/* `fd` and `fd2` are the ends of a TCP connection, which this closes */
static void check_ltps_kept(rktio_t *rktio, rktio_fd_t *fd, rktio_fd_t *fd2)
{
  rktio_ltps_t *lt;
  rktio_ltps_handle_t *h, *hw;
  rktio_poll_set_t *ps;
  double start;
  char buffer[16];
  int i;

#define CREATE(m) rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_CREATE_ ## m)
#define SEND() do { check_valid(rktio_write(rktio, fd2, "hello", 5) == 5); wait_read(rktio, fd); } while (0)
#define DRAIN(n) do { \
    check_valid(rktio_read(rktio, fd, buffer, sizeof(buffer)) == n); \
    check_valid(rktio_read(rktio, fd, buffer, sizeof(buffer)) == 0); \
  } while (0)

  lt = rktio_ltps_open(rktio);

  /* Repeated waits after a read that finds nothing: */
  check_valid(rktio_read(rktio, fd, buffer, sizeof(buffer)) == 0);
  for (i = 0; i < 3; i++) {
    h = CREATE(READ_KEPT);
    check_valid(h);
    check_valid(CREATE(READ_KEPT) == h);
    check_ltps_signals(rktio, lt, NULL);
    SEND();
    check_ltps_signals(rktio, lt, h);
    DRAIN(5);
  }

  /* Input that was reported once and not read, or only partly read,
     is reported for a new handle: */
  h = CREATE(READ_KEPT);
  SEND();
  check_ltps_signals(rktio, lt, h);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, h);
  check_valid(rktio_read(rktio, fd, buffer, 2) == 2);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, h);
  h = CREATE(READ);
  check_ltps_signals(rktio, lt, h);
  DRAIN(3);

  /* An event that is taken between a read that finds nothing and the
     wait: */
  h = CREATE(READ_KEPT);
  check_valid(rktio_read(rktio, fd, buffer, sizeof(buffer)) == 0);
  SEND();
  check_ltps_signals(rktio, lt, h);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, h);
  DRAIN(5);

  /* An event while no handle waits doesn't end a sleep: */
  SEND();
  check_ltps_signals(rktio, lt, NULL);
  ps = rktio_make_poll_set(rktio);
  start = rktio_get_inexact_milliseconds();
  rktio_sleep(rktio, 0.1, ps, lt);
  check_valid(rktio_get_inexact_milliseconds() - start > 90);
  rktio_poll_set_forget(rktio, ps);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, h);
  DRAIN(5);

  /* ... but it does when a handle waits, also for an event from before
     the wait: */
  h = CREATE(READ_KEPT);
  SEND();
  ps = rktio_make_poll_set(rktio);
  start = rktio_get_inexact_milliseconds();
  rktio_sleep(rktio, 5.0, ps, lt);
  check_valid(rktio_get_inexact_milliseconds() - start < 4000);
  rktio_poll_set_forget(rktio, ps);
  check_ltps_signals(rktio, lt, h);
  DRAIN(5);

  /* Input that was read without a wait leaves no event behind: */
  SEND();
  DRAIN(5);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, NULL);

  /* A write handle on the same descriptor, once per wait: */
  for (i = 0; i < 2; i++) {
    hw = CREATE(WRITE);
    check_valid(hw);
    check_valid(hw != h);
    check_ltps_signals(rktio, lt, hw);
  }
  check_ltps_signals(rktio, lt, NULL);
  SEND();
  check_ltps_signals(rktio, lt, h);
  DRAIN(5);

  /* A write handle while no read handle waits, then a read handle: */
  hw = CREATE(WRITE);
  check_valid(hw);
  check_ltps_signals(rktio, lt, hw);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, NULL);
  SEND();
  check_ltps_signals(rktio, lt, h);
  DRAIN(5);

  /* A wait without keeping on a kept descriptor: */
  h = CREATE(READ);
  check_ltps_signals(rktio, lt, NULL);
  SEND();
  check_ltps_signals(rktio, lt, h);
  DRAIN(5);

  /* Remove signals the handle, and the descriptor can be added again: */
  for (i = 0; i < 2; i++) {
    h = CREATE(READ_KEPT);
    check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                                RKTIO_ERROR_LTPS_REMOVED);
    check_ltps_signals(rktio, lt, h);
  }
  h = CREATE(READ_KEPT);
  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  check_ltps_signals(rktio, lt, h);
  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_NOT_FOUND);

  /* Keeping a descriptor that already waits to write: */
  check_fill_write(rktio, fd, NULL, 0, 0);
  hw = CREATE(WRITE);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, NULL);
  SEND();
  check_ltps_signals(rktio, lt, h);
  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  check_ltps_signals(rktio, lt, hw);
  DRAIN(5);

  /* EOF: */
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, NULL);
  check_valid(rktio_socket_shutdown(rktio, fd2, RKTIO_SHUTDOWN_WRITE));
  wait_read(rktio, fd);
  check_ltps_signals(rktio, lt, h);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, h);
  check_valid(rktio_read(rktio, fd, buffer, sizeof(buffer)) == RKTIO_READ_EOF);

  /* The registration remains without a handle, but only where the OS
     supports keeping it */
#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
#else
  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_NOT_FOUND);
#endif
  rktio_ltps_close(rktio, lt);
  check_valid(rktio_close(rktio, fd));
  check_valid(rktio_close(rktio, fd2));

#undef CREATE
#undef SEND
#undef DRAIN
}

#endif

#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)

static rktio_fd_t *connect_loop(rktio_t *rktio, rktio_addrinfo_t *addr, rktio_addrinfo_t *local_addr);
static rktio_fd_t *accept_loop(rktio_t *rktio, rktio_listener_t *lnr);

/* lets written bytes arrive without asking the reading end anything */
static void pause_briefly(rktio_t *rktio)
{
  rktio_sleep(rktio, 0.05, NULL, NULL);
}

static intptr_t read_or_wait(rktio_t *rktio, rktio_fd_t *fd, char *buffer, intptr_t len)
{
  rktio_result_t *r = rktio_read_in_or_wait_r(rktio, fd, buffer, 0, len);
  check_valid(rktio_result_is_success(r));
  return rktio_result_integer(r);
}

/* A read that gets less than it asks for takes all there is, so the
   next `rktio_read_in_or_wait_r` skips the system call until an event
   reports more input, while any other read looks. The former doesn't
   skip after an event that reported urgent data or EOF (README of
   net/http, "H15"). Makes and closes two connections. */
static void check_ltps_short_read(rktio_t *rktio, rktio_addrinfo_t *addr, rktio_listener_t *lnr)
{
  rktio_ltps_t *lt;
  rktio_ltps_handle_t *h;
  rktio_fd_t *fd, *fd2;
  char buffer[16];
  intptr_t got, n;
  int i;

#define CREATE(m) rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_CREATE_ ## m)
#define PUT(s) do { check_valid(rktio_write(rktio, fd2, s, strlen(s)) == (intptr_t)strlen(s)); pause_briefly(rktio); } while (0)
#define READ(n) check_valid(read_or_wait(rktio, fd, buffer, sizeof(buffer)) == n)
#define LOOK(n) check_valid(rktio_read(rktio, fd, buffer, sizeof(buffer)) == n)

  lt = rktio_ltps_open(rktio);
  fd = connect_loop(rktio, addr, NULL);
  fd2 = accept_loop(rktio, lnr);
  /* the skip is the client's to ask for, per descriptor: these checks are
     about what a descriptor that asked does (`check_ltps_read_skip_per_fd`
     has one that asked and one that did not, side by side) */
  rktio_socket_set_read_skip(rktio, fd, 1);

  /* Without a kept registration, a short read leaves the next one to look: */
  PUT("hello");
  READ(5);
  PUT("hello");
  READ(5);

  /* With one, the read after a short read finds nothing, even with input
     there, until an event for that input is taken: */
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, NULL);
  PUT("hello");
  check_ltps_signals(rktio, lt, h);
  READ(5);
  PUT("hello");
  READ(0);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, h);
  READ(5);

  /* A read by a caller that doesn't wait finds that input at once,
     and input after that is still reported: */
  PUT("hello");
  READ(0);
  LOOK(5);
  LOOK(0);
  PUT("hello");
  READ(0);
  check_valid(rktio_read_in(rktio, fd, buffer, 0, sizeof(buffer)) == 5);
  PUT("hello");
  READ(0);
  check_valid(rktio_result_integer(rktio_read_in_r(rktio, fd, buffer, 0, sizeof(buffer))) == 5);
  READ(0);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, NULL);
  PUT("hello");
  check_ltps_signals(rktio, lt, h);
  READ(5);

  /* A read that fills its buffer leaves the next one to look: */
  h = CREATE(READ_KEPT);
  PUT("hello");
  check_ltps_signals(rktio, lt, h);
  check_valid(read_or_wait(rktio, fd, buffer, 5) == 5);
  PUT("hello");
  READ(5);

  /* A poll that finds input leaves the next read to look: */
  PUT("hello");
  check_valid(rktio_poll_read_ready(rktio, fd) == RKTIO_POLL_READY);
  READ(5);

  /* After the registration is removed, a short read leaves the next one
     to look: */
  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  PUT("hello");
  READ(5);
  PUT("hello");
  READ(5);

  /* The same, when it is removed through another record for the same
     descriptor, or when another record takes over the registration: */
  for (i = 0; i < 2; i++) {
    rktio_fd_t *fdx;
    h = CREATE(READ_KEPT);
    PUT("hello");
    check_ltps_signals(rktio, lt, h);
    READ(5);
    fdx = rktio_system_fd(rktio, rktio_fd_system_fd(rktio, fd), rktio_fd_modes(rktio, fd) & ~RKTIO_OPEN_OWN);
    if (i == 1) {
      h = rktio_ltps_add(rktio, lt, fdx, RKTIO_LTPS_CREATE_READ_KEPT);
      check_ltps_signals(rktio, lt, NULL);
    }
    check_expected_racket_error(!rktio_ltps_add(rktio, lt, fdx, RKTIO_LTPS_REMOVE),
                                RKTIO_ERROR_LTPS_REMOVED);
    check_ltps_signals(rktio, lt, (i == 1) ? h : NULL);
    rktio_forget(rktio, fdx);
    PUT("hello");
    READ(5);
  }

  /* Closing the ltps drops the registration, so a short read leaves the
     next one to look: */
  h = CREATE(READ_KEPT);
  PUT("hello");
  check_ltps_signals(rktio, lt, h);
  READ(5);
  rktio_ltps_close(rktio, lt);
  lt = rktio_ltps_open(rktio);
  PUT("hello");
  READ(5);

  /* Urgent data, reported by the same event as the input around it: a
     read stops before it, and the input after it is read without
     another event */
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, NULL);
  check_valid(rktio_write(rktio, fd2, "ab", 2) == 2);
  check_valid(send(rktio_fd_system_fd(rktio, fd2), "X", 1, MSG_OOB) == 1);
  check_valid(rktio_write(rktio, fd2, "cd", 2) == 2);
  pause_briefly(rktio);
  check_ltps_signals(rktio, lt, h);
  got = 0;
  for (i = 0; (i < 4) && (got < 4); i++) {
    n = read_or_wait(rktio, fd, buffer + got, sizeof(buffer) - got);
    check_valid(n > 0);
    if (n <= 0)
      break;
    got += n;
  }
  check_valid(got == 4);
  check_valid(!memcmp(buffer, "abcd", 4));

  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  check_valid(rktio_close(rktio, fd));
  check_valid(rktio_close(rktio, fd2));

  /* Input and EOF reported by one event: the read after the short read
     finds the EOF */
  fd = connect_loop(rktio, addr, NULL);
  fd2 = accept_loop(rktio, lnr);
  rktio_socket_set_read_skip(rktio, fd, 1);
  h = CREATE(READ_KEPT);
  check_ltps_signals(rktio, lt, NULL);
  check_valid(rktio_write(rktio, fd2, "hello", 5) == 5);
  check_valid(rktio_socket_shutdown(rktio, fd2, RKTIO_SHUTDOWN_WRITE));
  pause_briefly(rktio);
  check_ltps_signals(rktio, lt, h);
  READ(5);
  READ(RKTIO_READ_EOF);

  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  check_valid(rktio_close(rktio, fd));
  check_valid(rktio_close(rktio, fd2));

  /* An EOF whose event is not yet taken is found by a caller that
     doesn't wait, and ends the wait of one that does */
  fd = connect_loop(rktio, addr, NULL);
  fd2 = accept_loop(rktio, lnr);
  rktio_socket_set_read_skip(rktio, fd, 1);
  h = CREATE(READ_KEPT);
  PUT("hello");
  check_ltps_signals(rktio, lt, h);
  READ(5);
  check_valid(rktio_socket_shutdown(rktio, fd2, RKTIO_SHUTDOWN_WRITE));
  pause_briefly(rktio);
  READ(0);
  h = CREATE(READ_KEPT);
  LOOK(RKTIO_READ_EOF);
  check_ltps_signals(rktio, lt, h);
  READ(RKTIO_READ_EOF);

  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  rktio_ltps_close(rktio, lt);
  check_valid(rktio_close(rktio, fd));
  check_valid(rktio_close(rktio, fd2));

#undef CREATE
#undef PUT
#undef LOOK
#undef READ
}

/* The skip is asked for per descriptor, and a descriptor that was never
   asked does not skip. Two connections of one `rktio_t`, armed the same
   way --- a kept registration, an event taken for it, and then a read
   that gets less than it asks for --- with input waiting whose event has
   not been taken: the one that asked reports nothing, the one that did
   not reads the input. Makes and closes two connections. */
static void check_ltps_read_skip_per_fd(rktio_t *rktio, rktio_addrinfo_t *addr, rktio_listener_t *lnr)
{
  rktio_ltps_t *lt;
  rktio_ltps_handle_t *h;
  rktio_fd_t *fda, *fda2; /* a: asked for the skip */
  rktio_fd_t *fdn, *fdn2; /* n: never asked */
  char buffer[16];

  lt = rktio_ltps_open(rktio);
  check_valid(lt);

  fda = connect_loop(rktio, addr, NULL);
  fda2 = accept_loop(rktio, lnr);
  fdn = connect_loop(rktio, addr, NULL);
  fdn2 = accept_loop(rktio, lnr);

  /* what the setter records reads back, and only for the descriptor it
     was called on */
  check_valid(!rktio_socket_read_skip(rktio, fda));
  check_valid(!rktio_socket_read_skip(rktio, fdn));
  rktio_socket_set_read_skip(rktio, fda, 1);
  check_valid(rktio_socket_read_skip(rktio, fda));
  check_valid(!rktio_socket_read_skip(rktio, fdn));

  /* arm each in turn: an event taken for a kept registration, then a
     read that gets less than it asks for */
  h = rktio_ltps_add(rktio, lt, fda, RKTIO_LTPS_CREATE_READ_KEPT);
  check_valid(h);
  check_ltps_signals(rktio, lt, NULL);
  check_valid(rktio_write(rktio, fda2, "hello", 5) == 5);
  pause_briefly(rktio);
  check_ltps_signals(rktio, lt, h);
  check_valid(read_or_wait(rktio, fda, buffer, sizeof(buffer)) == 5);

  h = rktio_ltps_add(rktio, lt, fdn, RKTIO_LTPS_CREATE_READ_KEPT);
  check_valid(h);
  check_ltps_signals(rktio, lt, NULL);
  check_valid(rktio_write(rktio, fdn2, "hello", 5) == 5);
  pause_briefly(rktio);
  check_ltps_signals(rktio, lt, h);
  check_valid(read_or_wait(rktio, fdn, buffer, sizeof(buffer)) == 5);

  /* input for both, with no event taken for it */
  check_valid(rktio_write(rktio, fda2, "hello", 5) == 5);
  check_valid(rktio_write(rktio, fdn2, "hello", 5) == 5);
  pause_briefly(rktio);

  /* the descriptor that asked skips the system call, so it reports
     nothing until the event is taken */
  check_valid(read_or_wait(rktio, fda, buffer, sizeof(buffer)) == 0);
  /* the one that never asked makes the system call and finds the input;
     this is the check that fails if the skip stops being per descriptor */
  check_valid(read_or_wait(rktio, fdn, buffer, sizeof(buffer)) == 5);

  /* and the event is still there for the one that asked */
  h = rktio_ltps_add(rktio, lt, fda, RKTIO_LTPS_CREATE_READ_KEPT);
  check_valid(h);
  check_ltps_signals(rktio, lt, h);
  check_valid(read_or_wait(rktio, fda, buffer, sizeof(buffer)) == 5);

  /* asking for it again, and then asking for it no more, is the same as
     never having asked */
  rktio_socket_set_read_skip(rktio, fdn, 1);
  rktio_socket_set_read_skip(rktio, fdn, 0);
  check_valid(!rktio_socket_read_skip(rktio, fdn));
  h = rktio_ltps_add(rktio, lt, fdn, RKTIO_LTPS_CREATE_READ_KEPT);
  check_valid(h);
  check_ltps_signals(rktio, lt, NULL);
  check_valid(rktio_write(rktio, fdn2, "hello", 5) == 5);
  pause_briefly(rktio);
  check_ltps_signals(rktio, lt, h);
  check_valid(read_or_wait(rktio, fdn, buffer, sizeof(buffer)) == 5);
  check_valid(rktio_write(rktio, fdn2, "hello", 5) == 5);
  pause_briefly(rktio);
  check_valid(read_or_wait(rktio, fdn, buffer, sizeof(buffer)) == 5);

  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fda, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fdn, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  rktio_ltps_close(rktio, lt);
  check_valid(rktio_close(rktio, fda));
  check_valid(rktio_close(rktio, fda2));
  check_valid(rktio_close(rktio, fdn));
  check_valid(rktio_close(rktio, fdn2));
}

/* writes `s`, passing along a descriptor */
static void write_with_descriptor(rktio_t *rktio, int s, char *str)
{
  struct msghdr mh;
  struct iovec io;
  union {
    struct cmsghdr align;
    char buffer[CMSG_SPACE(sizeof(int))];
  } control;
  struct cmsghdr *cm;

  memset(&mh, 0, sizeof(mh));
  memset(&control, 0, sizeof(control));
  io.iov_base = str;
  io.iov_len = strlen(str);
  mh.msg_iov = &io;
  mh.msg_iovlen = 1;
  mh.msg_control = control.buffer;
  mh.msg_controllen = sizeof(control.buffer);
  cm = CMSG_FIRSTHDR(&mh);
  cm->cmsg_level = SOL_SOCKET;
  cm->cmsg_type = SCM_RIGHTS;
  cm->cmsg_len = CMSG_LEN(sizeof(int));
  memcpy(CMSG_DATA(cm), &s, sizeof(int));
  check_valid(sendmsg(s, &mh, 0) == (ssize_t)strlen(str));
}

/* On a socket other than a TCP socket, a read can get less than it asks
   for and still leave input that was reported by the same event: a
   read stops at the end of a message or after the bytes that a
   descriptor came with. */
static void check_ltps_message_read(rktio_t *rktio, int type, int with_descriptor)
{
  rktio_ltps_t *lt;
  rktio_ltps_handle_t *h;
  rktio_fd_t *fd;
  char buffer[16];
  int s[2], i;
  intptr_t got;

  if (socketpair(AF_UNIX, type, 0, s))
    return; /* not every OS has every type */

  fd = rktio_system_fd(rktio, s[0], (RKTIO_OPEN_SOCKET | RKTIO_OPEN_READ | RKTIO_OPEN_WRITE
                                     | RKTIO_OPEN_INIT | RKTIO_OPEN_OWN));
  lt = rktio_ltps_open(rktio);

  for (i = 0; i < 2; i++) {
    check_valid(read_or_wait(rktio, fd, buffer, sizeof(buffer)) == 0);
    h = rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_CREATE_READ_KEPT);
    check_valid(h);
    check_ltps_signals(rktio, lt, NULL);
    if (with_descriptor)
      write_with_descriptor(rktio, s[1], "abcd");
    else
      check_valid(write(s[1], "abcd", 4) == 4);
    check_valid(write(s[1], "ef", 2) == 2);
    pause_briefly(rktio);
    check_ltps_signals(rktio, lt, h);
    /* some OSes don't stop a read at a descriptor */
    got = read_or_wait(rktio, fd, buffer, sizeof(buffer));
    check_valid((got == 4) || (with_descriptor && (got == 6)));
    if (got == 4)
      check_valid(read_or_wait(rktio, fd, buffer, sizeof(buffer)) == 2);
  }

  check_expected_racket_error(!rktio_ltps_add(rktio, lt, fd, RKTIO_LTPS_REMOVE),
                              RKTIO_ERROR_LTPS_REMOVED);
  rktio_ltps_close(rktio, lt);
  check_valid(rktio_close(rktio, fd));
  check_valid(!close(s[1]));
}
#endif

rktio_addrinfo_t *lookup_loop(rktio_t *rktio,
                              const char *hostname, int portno,
                              int family, int passive, int tcp);

#ifdef RKTIO_SYSTEM_UNIX

/* These definitions are used by the rktio library instead of the ones
   of the C library. They hold up a lookup of "held" or "held-error"
   until `release_lookup` is called, and they count results. */

typedef int (*getaddrinfo_t)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
typedef void (*freeaddrinfo_t)(struct addrinfo *);

static pthread_mutex_t held_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t held_cond = PTHREAD_COND_INITIALIZER;
static int held_started, held_released, live_results;

int getaddrinfo(const char *name, const char *svc, const struct addrinfo *hints, struct addrinfo **res)
{
  int r, hold = (name && !strncmp(name, "held", 4));

  if (hold) {
    pthread_mutex_lock(&held_lock);
    held_started++;
    pthread_cond_broadcast(&held_cond);
    while (held_released < held_started)
      pthread_cond_wait(&held_cond, &held_lock);
    pthread_mutex_unlock(&held_lock);
  }

  if (hold && !strcmp(name, "held-error"))
    return EAI_NONAME;

  r = ((getaddrinfo_t)dlsym(RTLD_NEXT, "getaddrinfo"))(hold ? "127.0.0.1" : name, svc, hints, res);

  pthread_mutex_lock(&held_lock);
  if (!r)
    live_results++;
  pthread_mutex_unlock(&held_lock);

  return r;
}

void freeaddrinfo(struct addrinfo *a)
{
  pthread_mutex_lock(&held_lock);
  --live_results;
  pthread_mutex_unlock(&held_lock);
  ((freeaddrinfo_t)dlsym(RTLD_NEXT, "freeaddrinfo"))(a);
}

/* waits until the lookup thread has started on `n` lookups to hold up */
static void wait_held_lookup(int n)
{
  pthread_mutex_lock(&held_lock);
  while (held_started < n)
    pthread_cond_wait(&held_cond, &held_lock);
  pthread_mutex_unlock(&held_lock);
}

static void release_lookup()
{
  pthread_mutex_lock(&held_lock);
  held_released++;
  pthread_cond_broadcast(&held_cond);
  pthread_mutex_unlock(&held_lock);
}

static int count_open_fds()
{
  int i, n = 0;
  for (i = 0; i < 1024; i++)
    if (fcntl(i, F_GETFD) != -1)
      n++;
  return n;
}

static void wait_lookup_finished(rktio_t *rktio, rktio_addrinfo_lookup_t *lookup)
{
  rktio_poll_set_t *ps = rktio_make_poll_set(rktio);
  rktio_poll_add_addrinfo_lookup(rktio, lookup, ps);
  rktio_sleep(rktio, 0, ps, NULL);
  rktio_poll_set_forget(rktio, ps);
}

/* Stops a lookup in every state that it can have */
static void check_lookup_stop(rktio_t *rktio)
{
  rktio_addrinfo_lookup_t *lookup, *lookup2, *lookup3;
  rktio_addrinfo_t *addr;
  int fds, results, err, j;
  int others[8];

  /* Make sure that the lookup thread is running: */
  rktio_addrinfo_free(rktio, lookup_loop(rktio, "127.0.0.1", 50, -1, 0, 1));

  fds = count_open_fds();
  results = live_results;

#define START(name) rktio_start_addrinfo_lookup(rktio, name, 50, -1, 0, 1)
#define SYNC_THREAD() rktio_addrinfo_free(rktio, lookup_loop(rktio, "127.0.0.1", 50, -1, 0, 1))
#define CHECK_CLEAN() do { check_valid(count_open_fds() == fds); check_valid(live_results == results); } while (0)

  for (err = 0; err < 2; err++) {
    char *held = (err ? "held-error" : "held");

    /* The lookup thread is using it: */
    lookup = START(held);
    wait_held_lookup(held_released + 1);
    check_valid(rktio_poll_addrinfo_lookup_ready(rktio, lookup) == RKTIO_POLL_NOT_READY);
    rktio_addrinfo_lookup_stop(rktio, lookup);

    /* Waiting for the lookup thread, at each position in the list; the
       lookup must be gone before the lookup thread continues: */
    j = count_open_fds();
    lookup = START("127.0.0.1");
    lookup2 = START("127.0.0.1");
    lookup3 = START("127.0.0.1");
    rktio_addrinfo_lookup_stop(rktio, lookup2);
    rktio_addrinfo_lookup_stop(rktio, lookup);
    lookup = START("127.0.0.1");
    rktio_addrinfo_lookup_stop(rktio, lookup);
    check_valid(rktio_poll_addrinfo_lookup_ready(rktio, lookup3) == RKTIO_POLL_NOT_READY);
    rktio_addrinfo_lookup_stop(rktio, lookup3);
    check_valid(count_open_fds() == j);

    /* ... while another lookup stays in the list and gets a result: */
    lookup = START("127.0.0.1");
    lookup2 = START("127.0.0.1");
    rktio_addrinfo_lookup_stop(rktio, lookup);
    release_lookup();
    wait_lookup_finished(rktio, lookup2);
    check_valid(rktio_poll_addrinfo_lookup_ready(rktio, lookup2) == RKTIO_POLL_READY);
    addr = rktio_addrinfo_lookup_get(rktio, lookup2);
    check_valid(addr);
    rktio_addrinfo_free(rktio, addr);
    SYNC_THREAD();
    CHECK_CLEAN();

    /* Finished, but not polled: */
    lookup = START(held);
    wait_held_lookup(held_released + 1);
    release_lookup();
    wait_lookup_finished(rktio, lookup);
    rktio_addrinfo_lookup_stop(rktio, lookup);
    SYNC_THREAD();
    CHECK_CLEAN();

    /* Polled as ready, which releases a descriptor. Its number may be
       used for something else that `stop` must not close: */
    lookup = START(held);
    wait_held_lookup(held_released + 1);
    release_lookup();
    wait_lookup_finished(rktio, lookup);
    check_valid(rktio_poll_addrinfo_lookup_ready(rktio, lookup) == RKTIO_POLL_READY);
    check_valid(rktio_poll_addrinfo_lookup_ready(rktio, lookup) == RKTIO_POLL_READY);
    check_valid(count_open_fds() == fds);
    for (j = 0; j < 8; j++)
      others[j] = dup(0);
    rktio_addrinfo_lookup_stop(rktio, lookup);
    for (j = 0; j < 8; j++)
      check_valid(!close(others[j]));
    SYNC_THREAD();
    CHECK_CLEAN();

    /* Received, so there's nothing to stop: */
    lookup = START(held);
    wait_held_lookup(held_released + 1);
    release_lookup();
    wait_lookup_finished(rktio, lookup);
    check_valid(rktio_poll_addrinfo_lookup_ready(rktio, lookup) == RKTIO_POLL_READY);
    addr = rktio_addrinfo_lookup_get(rktio, lookup);
    check_valid(err ? !addr : (addr != NULL));
    if (addr)
      rktio_addrinfo_free(rktio, addr);
    CHECK_CLEAN();
  }

#undef START
#undef SYNC_THREAD
#undef CHECK_CLEAN
}

#endif

void check_many_lookup(rktio_t *rktio)
{
# define LOOKUPS_N 10
  int i, j;
  rktio_addrinfo_lookup_t *lookup[LOOKUPS_N];
  rktio_addrinfo_t *addr;
  rktio_poll_set_t *ps;

  for (i = 0; i < LOOKUPS_N; i++) {
    if (i & 1)
      lookup[i] = rktio_start_addrinfo_lookup(rktio, "localhost", 50+i, -1, 0, 1);
    else
      lookup[i] = rktio_start_addrinfo_lookup(rktio, "racket-lang.org", 50+i, -1, 0, 1);
    check_valid(lookup[i]);
  }

  for (j = 0; j < LOOKUPS_N; ) {
    ps = rktio_make_poll_set(rktio);
    check_valid(ps);

    for (i = 0; i < LOOKUPS_N; i++) {
      if (lookup[i])
        rktio_poll_add_addrinfo_lookup(rktio, lookup[i], ps);
    }

    rktio_sleep(rktio, 0, ps, NULL);
    rktio_poll_set_forget(rktio, ps);

    for (i = 0; i < LOOKUPS_N; i++) {
      if (lookup[i] && (rktio_poll_addrinfo_lookup_ready(rktio, lookup[i]) == RKTIO_POLL_READY)) {
	j++;
        if ((i % 3) == 2)
          rktio_addrinfo_lookup_stop(rktio, lookup[i]);
        else {
          addr = rktio_addrinfo_lookup_get(rktio, lookup[i]);
          check_valid(addr);
          rktio_addrinfo_free(rktio, addr);
        }
        lookup[i] = NULL;
      }
    }
  }
}

rktio_addrinfo_t *lookup_loop(rktio_t *rktio,
                              const char *hostname, int portno,
                              int family, int passive, int tcp)
{
  rktio_addrinfo_lookup_t *lookup;
  rktio_addrinfo_t *addr;

  lookup = rktio_start_addrinfo_lookup(rktio, hostname, portno, family, passive, tcp);
  check_valid(lookup);

  while (rktio_poll_addrinfo_lookup_ready(rktio, lookup) == RKTIO_POLL_NOT_READY) {
    rktio_poll_set_t *ps;
    ps = rktio_make_poll_set(rktio);
    check_valid(ps);

    rktio_poll_add_addrinfo_lookup(rktio, lookup, ps);
    rktio_sleep(rktio, 0, ps, NULL);
    rktio_poll_set_forget(rktio, ps);
  }
  
  check_valid(rktio_poll_addrinfo_lookup_ready(rktio, lookup) == RKTIO_POLL_READY);

  addr = rktio_addrinfo_lookup_get(rktio, lookup);
  check_valid(addr);

  return addr;
}

static intptr_t receive_datagram(rktio_t *rktio, rktio_fd_t *fd)
{
  rktio_length_and_addrinfo_t *r;
  char buffer[16];
  intptr_t len;

  r = rktio_udp_recvfrom(rktio, fd, buffer, sizeof(buffer));
  if (!r) {
    check_expected_racket_error(!r, RKTIO_ERROR_TRY_AGAIN);
    return -1;
  }

  len = r->len;
  free(r->address[0]);
  free(r->address[1]);
  free(r->address);
  free(r);

  return len;
}

/* Sending an empty datagram returns 0, and it sends one datagram */
static void check_empty_datagram(rktio_t *rktio)
{
  rktio_addrinfo_t *intf_addr, *addr;
  rktio_fd_t *fd, *fd2;
  int i;

  intf_addr = lookup_loop(rktio, "127.0.0.1", 0, -1, 1, 0);
  fd = rktio_udp_open(rktio, intf_addr, RKTIO_FAMILY_ANY);
  fd2 = rktio_udp_open(rktio, intf_addr, RKTIO_FAMILY_ANY);
  check_valid(fd);
  check_valid(fd2);
  rktio_addrinfo_free(rktio, intf_addr);

  addr = lookup_loop(rktio, "127.0.0.1", 4536, -1, 1, 0);
  check_valid(rktio_udp_bind(rktio, fd, addr, 1));

  for (i = 0; i < 2; i++) {
    if (i == 1)
      check_valid(rktio_udp_connect(rktio, fd2, addr));
    check_valid(rktio_udp_sendto(rktio, fd2, (i == 1) ? NULL : addr, "", 0) == 0);
    check_valid(rktio_udp_sendto_in(rktio, fd2, (i == 1) ? NULL : addr, "hello", 3, 5) == 2);
    check_valid(rktio_udp_sendto_in(rktio, fd2, (i == 1) ? NULL : addr, "hello", 3, 3) == 0);
    wait_read(rktio, fd);
    check_valid(receive_datagram(rktio, fd) == 0);
    wait_read(rktio, fd);
    check_valid(receive_datagram(rktio, fd) == 2);
    wait_read(rktio, fd);
    check_valid(receive_datagram(rktio, fd) == 0);
    check_valid(receive_datagram(rktio, fd) == -1);
  }

  rktio_addrinfo_free(rktio, addr);
  check_valid(rktio_close(rktio, fd));
  check_valid(rktio_close(rktio, fd2));

#ifdef RKTIO_SYSTEM_UNIX
  /* If sending would block, then the result is an error for an empty
     datagram, and 0 otherwise. Local sockets are the way to make it
     block without a network; not every OS reports a full one this way. */
  {
    int s[2];
    intptr_t r;

    check_valid(!socketpair(AF_UNIX, SOCK_DGRAM, 0, s));
    fd = rktio_system_fd(rktio, s[0], (RKTIO_OPEN_SOCKET | RKTIO_OPEN_READ | RKTIO_OPEN_WRITE
                                       | RKTIO_OPEN_UDP | RKTIO_OPEN_INIT | RKTIO_OPEN_OWN));
    for (i = 0; i < 100000; i++) {
      r = rktio_udp_sendto(rktio, fd, NULL, "hello", 5);
      if (r != 5)
        break;
    }
    if (r == 0) {
      r = rktio_udp_sendto(rktio, fd, NULL, "", 0);
      check_expected_racket_error(r == RKTIO_WRITE_ERROR, RKTIO_ERROR_TRY_AGAIN);
      check_valid(rktio_udp_sendto(rktio, fd, NULL, "hello", 5) == 0);
    }
    check_valid(rktio_close(rktio, fd));
    check_valid(!close(s[1]));
  }
#endif
}

static void pause_for_process(rktio_t *rktio, rktio_process_t *process, int dont_rely_on_sigchild)
{
  int done;
  
  do {
    rktio_poll_set_t *ps;
    ps = rktio_make_poll_set(rktio);
    check_valid(ps);
    rktio_poll_add_process(rktio, process, ps);
    if (dont_rely_on_sigchild) {
      do {
        rktio_sleep(rktio, 0.1, ps, NULL);
      } while (!rktio_poll_process_done(rktio, process));
    } else {
      rktio_sleep(rktio, 0, ps, NULL);
    }
    rktio_poll_set_forget(rktio, ps);
    done = rktio_poll_process_done(rktio, process);
    check_valid(done != RKTIO_PROCESS_ERROR);
  } while (!done);
}

static rktio_fd_t *connect_loop(rktio_t *rktio, rktio_addrinfo_t *addr, rktio_addrinfo_t *local_addr)
{
  rktio_connect_t *conn;
  rktio_poll_set_t *ps;
  rktio_fd_t *fd = NULL;

  conn = rktio_start_connect(rktio, addr, local_addr);
  check_valid(conn);

  while (!fd) {
    ps = rktio_make_poll_set(rktio);
    check_valid(ps);
    
    rktio_poll_add_connect(rktio, conn, ps);
    rktio_sleep(rktio, 0, ps, NULL);
    rktio_poll_set_forget(rktio, ps);
    check_valid(rktio_poll_connect_ready(rktio, conn) == RKTIO_POLL_READY);

    fd = rktio_connect_finish(rktio, conn);
    if (!fd) {
      if ((rktio_get_last_error_kind(rktio) == RKTIO_ERROR_KIND_RACKET)
          && (rktio_get_last_error(rktio) == RKTIO_ERROR_CONNECT_TRYING_NEXT)) {
        /* loop to try again */
      } else {
	/* report other error: */
        check_valid(fd);
      }
    }
  }

  return fd;
}

static rktio_fd_t *accept_loop(rktio_t *rktio, rktio_listener_t *lnr)
{
  rktio_fd_t *fd2;
  rktio_poll_set_t *ps;
  
  while (rktio_poll_accept_ready(rktio, lnr) == RKTIO_POLL_NOT_READY) {
    ps = rktio_make_poll_set(rktio);
    check_valid(ps);
    
    rktio_poll_add_accept(rktio, lnr, ps);
    rktio_sleep(rktio, 0, ps, NULL);
    rktio_poll_set_forget(rktio, ps);
  }

  check_valid(rktio_poll_accept_ready(rktio, lnr) == RKTIO_POLL_READY);
  
  fd2 = rktio_accept(rktio, lnr);
  check_valid(fd2);

  return fd2;
}

static char *month_name(rktio_t *rktio, int month)
{
  static char *months[] = {"JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"};
  check_valid((month >= 1) && (month <= 12));
  return months[month-1];
}

static char *week_day_name(rktio_t *rktio, int dow)
{
  static char *days[] = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};
  check_valid((dow >= 0) && (dow <= 6));
  return days[dow];
}

int main(int argc, char **argv)
{
  rktio_t *rktio;
  rktio_filesize_t *sz;
  rktio_fd_t *fd, *fd2;
  intptr_t amt, i, saw_file;
  int perms;
  char *s, *pwd;
  rktio_directory_list_t *ls;
  rktio_file_copy_t *cp;
  rktio_timestamp_t *ts1, *ts1a;
  int verbose = 0, dont_rely_on_sigchild = 0, stress = 0;

  for (i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "-v"))
      verbose = 1;
    else if (!strcmp(argv[i], "--stress"))
      stress = 1;
    else if (!strcmp(argv[i], "--sleep-blocks-sigchld")) {
      /* Seems useful for Valgrind on MacOS */
      dont_rely_on_sigchild = 1;
    } else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
      printf("Recognized flags:\n");
      printf(" -v : verbose\n");
      printf(" --sleep-blocks-sigchld : Valgrind workaround\n");
      printf(" -h, --help : this help\n");
      return 0;
    } else {
      printf(" unrecognized flag: %s\n", argv[i]);
      return 1;
    }
  }
  
  rktio = rktio_init();

  /* Basic file I/O */

  fd = rktio_open(rktio, "test1", RKTIO_OPEN_WRITE | RKTIO_OPEN_CAN_EXIST | RKTIO_OPEN_TRUNCATE);
  check_valid(fd);
  check_valid(rktio_poll_write_ready(rktio, fd) != RKTIO_POLL_ERROR);
  amt = rktio_write(rktio, fd, "hello", 5);
  check_valid(amt == 5);
  check_valid(rktio_close(rktio, fd));

  check_valid(rktio_file_exists(rktio, "test1"));
  check_valid(!rktio_directory_exists(rktio, "test1"));
  check_valid(rktio_is_regular_file(rktio, "test1"));

  s = rktio_get_current_directory(rktio);
  check_valid(s);
  check_valid(rktio_directory_exists(rktio, s));
  check_valid(!rktio_file_exists(rktio, s));
  check_valid(!rktio_is_regular_file(rktio, s));
  check_expected_racket_error(!rktio_open(rktio, s, RKTIO_OPEN_WRITE | RKTIO_OPEN_CAN_EXIST),
                              RKTIO_ERROR_IS_A_DIRECTORY);
  pwd = s;

  sz = rktio_file_size(rktio, "test1");
  check_valid(sz);
  check_valid(*sz == 5);
  free(sz);

  fd = rktio_open(rktio, "test2", RKTIO_OPEN_WRITE | RKTIO_OPEN_MUST_EXIST);
  check_expected_error(!fd);

  fd = rktio_open(rktio, "test1", RKTIO_OPEN_WRITE);
  check_expected_racket_error(!fd, RKTIO_ERROR_EXISTS);

  check_hello_content(rktio, "test1");

  /* Check text mode */

  {
    fd = rktio_open(rktio, "test1", RKTIO_OPEN_WRITE | RKTIO_OPEN_CAN_EXIST | RKTIO_OPEN_TEXT);
    check_valid(fd);
#if defined(RKTIO_SYSTEM_WINDOWS)
    check_valid(rktio_fd_is_text_converted(rktio, fd));
#else
    check_valid(!rktio_fd_is_text_converted(rktio, fd));
#endif
    
    if (rktio_fd_is_text_converted(rktio, fd)) {
      rktio_filesize_t *sz;
      char buffer[32], converted[32];
      intptr_t amt, more;
      
      check_valid(rktio_set_file_size(rktio, fd, 0));
      check_valid(rktio_write(rktio, fd, "hello\nthere\r", 12) == 12);
      check_valid(rktio_close(rktio, fd));
      
      sz = rktio_file_size(rktio, "test1");
      check_valid(sz);
      check_valid(*sz == 13);
      free(sz);

      fd = rktio_open(rktio, "test1", RKTIO_OPEN_READ);
      amt = rktio_read(rktio, fd, buffer, sizeof(buffer));
      check_valid(amt == 13);
      check_valid(!strncmp("hello\r\nthere\r", buffer, 13));

      fd = rktio_open(rktio, "test1", RKTIO_OPEN_READ | RKTIO_OPEN_TEXT);
      check_valid(rktio_fd_is_text_converted(rktio, fd));
      amt = rktio_read_converted(rktio, fd, buffer, sizeof(buffer), converted);
      check_valid((amt != RKTIO_READ_ERROR) && (amt != RKTIO_READ_EOF));
      /* trailing '\r' make be delayed */
      more = rktio_read_converted(rktio, fd, buffer+amt, sizeof(buffer)-amt, converted+amt);
      check_valid(more != RKTIO_READ_ERROR);
      if (more != RKTIO_READ_EOF)
	amt += more;
      check_valid(amt == 12);
      check_valid(!strncmp("hello\nthere\r", buffer, 12));
      for (i = 0; i < amt; i++) {
	check_valid(converted[i] == (i == 5));
      }
	    
      fd = rktio_open(rktio, "test1", RKTIO_OPEN_WRITE | RKTIO_OPEN_CAN_EXIST | RKTIO_OPEN_TEXT | RKTIO_OPEN_TRUNCATE);
      check_valid(rktio_write(rktio, fd, "hello", 5) == 5);
      check_valid(rktio_close(rktio, fd));
    } else {
      check_valid(rktio_close(rktio, fd));
    }
  }

  /* Copying, renaming, and deleting files */

  if (rktio_file_exists(rktio, "test1a"))
    check_valid(rktio_delete_file(rktio, "test1a", 1));
  if (rktio_file_exists(rktio, "test1b"))
    check_valid(rktio_delete_file(rktio, "test1b", 1));

  ts1 = rktio_get_file_modify_seconds(rktio, "test1a");
  check_expected_error(!ts1);
  perms = rktio_get_file_or_directory_permissions(rktio, "test1a", 1);
  check_expected_error(perms == -1);
  check_expected_error(!rktio_set_file_or_directory_permissions(rktio, "test1a", 511));

  ts1 = rktio_get_file_modify_seconds(rktio, "test1");
  perms = rktio_get_file_or_directory_permissions(rktio, "test1", 0);
  check_valid(perms != -1);
  check_valid(perms & RKTIO_PERMISSION_READ);
  check_valid(perms & RKTIO_PERMISSION_WRITE);
  perms = rktio_get_file_or_directory_permissions(rktio, "test1", 1);
  check_valid(perms != -1);
  check_valid(perms & (RKTIO_PERMISSION_READ << 6));
  check_valid(perms & (RKTIO_PERMISSION_WRITE << 6));
  {
    int ok;
    ok = rktio_set_file_or_directory_permissions(rktio, "test1", perms & (0x7 << 6));
    if (ok
	|| (RKTIO_ERROR_KIND_RACKET != rktio_get_last_error_kind(rktio))
	|| (RKTIO_ERROR_BAD_PERMISSION != rktio_get_last_error(rktio))) {
      check_valid(ok);
      check_valid((perms & (0x7 << 6)) == rktio_get_file_or_directory_permissions(rktio, "test1", 1));
      rktio_set_file_or_directory_permissions(rktio, "test1", perms);
    }
  }

  cp = rktio_copy_file_start(rktio, "test1a", "test1", 0);
  check_valid(cp);
  while (!rktio_copy_file_is_done(rktio, cp)) {
    check_valid(rktio_copy_file_step(rktio, cp));
  }
  rktio_copy_file_stop(rktio, cp);
  check_hello_content(rktio, "test1a");

  ts1a = rktio_get_file_modify_seconds(rktio, "test1a");
  check_valid(*ts1a >= *ts1);

  rktio_set_file_modify_seconds(rktio, "test1a", *ts1 - 10);
  free(ts1a);
  ts1a = rktio_get_file_modify_seconds(rktio, "test1a");
  check_valid(*ts1a == (*ts1 - 10));
  
  free(ts1);
  free(ts1a);

  check_valid(rktio_file_exists(rktio, "test1a"));
  cp = rktio_copy_file_start(rktio, "test1a", "test1", 0);
  check_expected_racket_error(!cp, RKTIO_ERROR_EXISTS);

  cp = rktio_copy_file_start(rktio, "test1a", "test1", 1);
  check_valid(cp);
  rktio_copy_file_stop(rktio, cp);

  check_valid(rktio_rename_file(rktio, "test1b", "test1a", 0));
  check_valid(rktio_file_exists(rktio, "test1b"));
  check_expected_racket_error(!rktio_rename_file(rktio, "test1b", "test1", 0),
                              RKTIO_ERROR_EXISTS);
  check_valid(rktio_file_exists(rktio, "test1"));
  check_valid(rktio_file_exists(rktio, "test1b"));
  check_valid(!rktio_file_exists(rktio, "test1a"));
  
  check_valid(rktio_delete_file(rktio, "test1b", 0));
  check_valid(!rktio_file_exists(rktio, "test1b"));

  /* Listing directory content */

  ls = rktio_directory_list_start(rktio, pwd);
  check_valid(ls);
  saw_file = 0;
  while (1) {
    s = rktio_directory_list_step(rktio, ls);
    check_valid(s);
    if (!*s) break;
    if (!strcmp(s, "test1"))
      saw_file = 1;
    check_valid(strcmp(s, "test1b"));
    free(s);
  }
  check_valid(saw_file);

  /* We expect `lt` to work on regular files except on Windows and epoll: */
#if !defined(RKTIO_SYSTEM_WINDOWS) && !defined(HAVE_EPOLL_SYSCALL)
  {
    rktio_ltps_handle_t *h1, *h2;
    rktio_ltps_t *lt;

    fd = rktio_open(rktio, "test1", RKTIO_OPEN_READ);
    check_valid(fd);
    fd2 = rktio_open(rktio, "test1", RKTIO_OPEN_WRITE | RKTIO_OPEN_CAN_EXIST);
    check_valid(fd2);
    lt = try_check_ltps(rktio, fd, fd2, &h1, &h2);
    check_valid(lt);
    check_ltps_read_and_write_ready(rktio, lt, h1, h2);
    rktio_ltps_close(rktio, lt);
    check_valid(rktio_close(rktio, fd));
    check_valid(rktio_close(rktio, fd2));
  }
#endif

  /* Pipes, non-blocking operations, and more long-term poll sets */

  if (verbose)
    printf("pipe\n");

  for (i = 0; i < (stress ? 100 : 1); i++) {
    rktio_fd_t **pipe_fds;

    if (stress && verbose)
      printf(" iter %d\n", (int)i);

    pipe_fds = rktio_make_pipe(rktio, 0);
    check_valid(pipe_fds);

    fd = pipe_fds[0];
    check_valid(fd);
    check_valid(!rktio_poll_read_ready(rktio, fd));
    fd2 = pipe_fds[1];
    check_valid(fd2);
    check_valid(!rktio_poll_read_ready(rktio, fd));

    free(pipe_fds);
  
    check_read_write_pair(rktio, fd, fd2, PIPE_IMMEDIATELY_READY);

    /* Open pipe ends again: */
    pipe_fds = rktio_make_pipe(rktio, 0);
    check_valid(pipe_fds);
    fd = pipe_fds[0];
    fd2 = pipe_fds[1];
    free(pipe_fds);
  
    check_fill_write(rktio, fd2, NULL, 0, verbose);
    if (!PIPE_IMMEDIATELY_READY)
      wait_read(rktio, fd);
    check_drain_read(rktio, fd, 0, verbose);

    while (rktio_poll_write_flushed(rktio, fd2) == RKTIO_POLL_NOT_READY) {
      rktio_poll_set_t *ps;
      ps = rktio_make_poll_set(rktio);
      check_valid(ps);
      rktio_poll_add(rktio, fd, ps, RKTIO_POLL_FLUSH);
      rktio_sleep(rktio, 0, ps, NULL);
      rktio_poll_set_forget(rktio, ps);
    }
    check_valid(rktio_poll_write_flushed(rktio, fd2) == RKTIO_POLL_READY);

    check_valid(rktio_close(rktio, fd));
    check_valid(rktio_close(rktio, fd2));
  }

  /* Networking */

#ifdef RKTIO_SYSTEM_UNIX
  if (verbose)
    printf("lookup\n");
  check_lookup_stop(rktio);
#endif

  if (verbose)
    printf("tcp\n");

  for (i = 0; i < (stress ? 100 : 1); i++) {
    rktio_addrinfo_t *addr;
    rktio_listener_t *lnr;

    if (stress && verbose)
      printf(" iter %d\n", (int)i);

    check_many_lookup(rktio);

    addr = lookup_loop(rktio, NULL, 4536, -1, 1, 1);

    lnr = rktio_listen(rktio, addr, 5, 1);
    check_valid(lnr);
    rktio_addrinfo_free(rktio, addr);

    check_valid(!rktio_poll_accept_ready(rktio, lnr));

    addr = lookup_loop(rktio, "localhost", 4536, -1, 0, 1);
    fd = connect_loop(rktio, addr, NULL);

    fd2 = accept_loop(rktio, lnr);
    check_valid(!rktio_poll_accept_ready(rktio, lnr));

    {
      /* Dup'ing and closing old should work as well as using directly */
      rktio_fd_t *fdx;
      
      fdx = rktio_dup(rktio, fd);
      check_valid(fdx);
      check_valid(rktio_close(rktio, fd));
      fd = fdx;
      
      fdx = rktio_dup(rktio, fd2);
      check_valid(fdx);
      check_valid(rktio_close(rktio, fd2));
      fd2 = fdx;
    }

    {
      char **strs;
      
      strs = rktio_socket_address(rktio, fd2);
      check_valid(strs);
      printf("client: %s %s\n", strs[0], strs[1]);
      free(strs[0]);
      free(strs[1]);
      free(strs);
      
      strs = rktio_socket_peer_address(rktio, fd2);
      check_valid(strs);
      printf("server: %s %s\n", strs[0], strs[1]);
      free(strs[0]);
      free(strs[1]);
      free(strs);
    }

    check_read_write_pair(rktio, fd, fd2, 0);

#ifdef RKTIO_SYSTEM_UNIX
    if (verbose)
      printf(" kept registration\n");
    fd = connect_loop(rktio, addr, NULL);
    fd2 = accept_loop(rktio, lnr);
    check_ltps_kept(rktio, fd, fd2);
#endif
#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
    if (verbose)
      printf(" short reads\n");
    check_ltps_short_read(rktio, addr, lnr);
    check_ltps_read_skip_per_fd(rktio, addr, lnr);
    check_ltps_message_read(rktio, SOCK_STREAM, 1);
    check_ltps_message_read(rktio, SOCK_DGRAM, 0);
    check_ltps_message_read(rktio, SOCK_SEQPACKET, 0);
#endif

    fd = connect_loop(rktio, addr, NULL);
    rktio_addrinfo_free(rktio, addr);
    
    fd2 = accept_loop(rktio, lnr);

    if (verbose)
      printf(" fill\n");
    check_fill_write(rktio, fd2, NULL, 0, verbose);
    if (verbose)
      printf(" drain\n");
    check_drain_read(rktio, fd, 0, verbose);

    check_valid(rktio_close(rktio, fd));
    check_valid(rktio_close(rktio, fd2));
    
    rktio_listen_stop(rktio, lnr);
  }

  /* UDP */

  if (verbose)
    printf("udp\n");
  
  {
    rktio_addrinfo_t *intf_addr, *addr;

    intf_addr = lookup_loop(rktio, "localhost", 0, -1, 1, 0);
    check_valid(intf_addr);
    
    fd = rktio_udp_open(rktio, intf_addr, RKTIO_FAMILY_ANY);
    check_valid(fd);
    
    addr = lookup_loop(rktio, NULL, 4536, -1, 1, 0);
    check_valid(addr);
    check_valid(rktio_udp_bind(rktio, fd, addr, 1));
    rktio_addrinfo_free(rktio, addr);

    fd2 = rktio_udp_open(rktio, intf_addr, RKTIO_FAMILY_ANY);
    check_valid(fd2);

    addr = lookup_loop(rktio, "localhost", 4536, -1, 0, 0);
    check_valid(addr);
    check_valid(rktio_udp_connect(rktio, fd2, addr));
    rktio_addrinfo_free(rktio, addr);

    check_read_write_pair(rktio, fd, fd2, 0);

    /* Again, this time to fill & drain: */

    fd = rktio_udp_open(rktio, intf_addr, RKTIO_FAMILY_ANY);

    fd2 = rktio_udp_open(rktio, intf_addr, RKTIO_FAMILY_ANY);
    check_valid(fd2);
    addr = lookup_loop(rktio, NULL, 4536, -1, 1, 0);
    check_valid(addr);
    check_valid(rktio_udp_bind(rktio, fd, addr, 1));
    rktio_addrinfo_free(rktio, addr);

    addr = lookup_loop(rktio, "localhost", 4536, -1, 0, 0);
    check_valid(addr);

    check_fill_write(rktio, fd2, addr, AMOUNT_FOR_UDP, verbose);
    check_drain_read(rktio, fd, AMOUNT_FOR_UDP+1, verbose);

    rktio_addrinfo_free(rktio, addr);
    rktio_addrinfo_free(rktio, intf_addr);

    check_valid(rktio_close(rktio, fd));
    check_valid(rktio_close(rktio, fd2));
  }

  if (verbose)
    printf(" empty\n");
  check_empty_datagram(rktio);

  /* Processes */

  if (verbose)
    printf("processes\n");

  {
    rktio_status_t *status;
    rktio_process_result_t *result;
#ifdef RKTIO_SYSTEM_UNIX
    char *argv[1] = { "/bin/cat" };
    int argc = 1;
#else
    char *argv[3] = { "c:\\windows\\system32\\bash.exe", "-c", "cat" };
    int argc = 3;
#endif
    rktio_envvars_t *envvars = rktio_envvars(rktio);
    rktio_fd_t *err_fd = rktio_std_fd(rktio, RKTIO_STDERR);
    int i;

    result = rktio_process(rktio, argv[0], argc, (rktio_const_string_t *)argv,
                           NULL, NULL, err_fd,
                           NULL,
                           pwd, envvars,
                           0,
                           -1);
    check_valid(result);
    check_valid(!result->stderr_rfd);

    status = rktio_process_status(rktio, result->process);
    check_valid(status);
    check_valid(status->running);
    free(status);

    check_valid(!rktio_poll_process_done(rktio, result->process));

    check_read_write_pair(rktio, result->stdout_rfd, result->stdin_rfd, 0);

    check_valid(rktio_poll_process_done(rktio, result->process) != RKTIO_PROCESS_ERROR);

    pause_for_process(rktio, result->process, dont_rely_on_sigchild);

    status = rktio_process_status(rktio, result->process);
    check_valid(status);
    check_valid(!status->running);
    check_valid(!status->result);
    free(status);

    rktio_process_forget(rktio, result->process);
    free(result);

#ifdef RKTIO_SYSTEM_UNIX
# define CAN_INTERRUPT_NON_GROUP 1
#else
# define CAN_INTERRUPT_NON_GROUP 0
#endif

    /* Run and then break or kill `cat` */
    for (i = (CAN_INTERRUPT_NON_GROUP ? 0 : 1); i < 2; i++) {
      result = rktio_process(rktio, argv[0], 1, (rktio_const_string_t *)argv,
                             NULL, NULL, err_fd,
                             NULL,
                             pwd, envvars,
                             0,
                             -1);
      check_valid(result);

      check_valid(!rktio_poll_process_done(rktio, result->process));
      rktio_sleep(rktio, 0.05, NULL, NULL);
      check_valid(!rktio_poll_process_done(rktio, result->process));

      switch (i) {
      case 0:
        if (verbose)
          printf(" interrupt\n");
        check_valid(rktio_process_interrupt(rktio, result->process));
        break;
      case 1:
        if (verbose)
          printf(" kill\n");
        check_valid(rktio_process_kill(rktio, result->process));
        break;
      }

      pause_for_process(rktio, result->process, dont_rely_on_sigchild);
      
      status = rktio_process_status(rktio, result->process);
      check_valid(status);
      check_valid(!status->running);
      check_valid(status->result);
      free(status);

      {
        char buffer[1];
        intptr_t amt;
	wait_read(rktio, result->stdout_rfd);
        amt = rktio_read(rktio, result->stdout_rfd, buffer, sizeof(buffer));
	check_valid(amt == RKTIO_READ_EOF);
      }
  
      check_valid(rktio_close(rktio, result->stdin_rfd));
      check_valid(rktio_close(rktio, result->stdout_rfd));
    
      rktio_process_forget(rktio, result->process);
      free(result);
    }

    {
#ifdef RKTIO_SYSTEM_UNIX
      char *argv[2] = { "/usr/bin/printenv", "RKTIO_EXAMPLE" };
      int argc = 2;
      int flags = 0;
      int expect_crlf = 0;
#else
      char *argv[2] = { "c:\\windows\\system32\\cmd.exe", "/c echo %RKTIO_EXAMPLE%" };
      int argc = 2;
      int flags = RKTIO_PROCESS_WINDOWS_EXACT_CMDLINE;
      int expect_crlf = 1;
#endif
      
      if (verbose)
        printf(" envvars\n");

      check_valid(!rktio_envvars_get(rktio, envvars, "RKTIO_EXAMPLE"));
      rktio_envvars_set(rktio, envvars, "RKTIO_EXAMPLE", "howdy");
      s = rktio_envvars_get(rktio, envvars, "RKTIO_EXAMPLE");
      check_valid(s);
      check_valid(!strcmp(s, "howdy"));
      free(s);

      result = rktio_process(rktio, argv[0], argc, (rktio_const_string_t *)argv,
                             NULL, NULL, err_fd,
                             NULL,
                             pwd, envvars,
                             flags,
                             -1);
      check_valid(result);

      /* Assume that a pipe can buffer the minimal output from `printenv`: */
      pause_for_process(rktio, result->process, dont_rely_on_sigchild);
      wait_read(rktio, result->stdout_rfd);

      {
        char buffer[32];
        intptr_t amt;
        amt = rktio_read(rktio, result->stdout_rfd, buffer, sizeof(buffer));
	if (expect_crlf) {
	  check_valid(amt == 7);
	  check_valid(!strncmp(buffer, "howdy\r\n", 7));
	} else {
	  check_valid(amt == 6);
	  check_valid(!strncmp(buffer, "howdy\n", 6));
	}
      }      

      check_valid(rktio_close(rktio, result->stdin_rfd));
      check_valid(rktio_close(rktio, result->stdout_rfd));

      rktio_process_forget(rktio, result->process);
      free(result);
    }
    
    rktio_envvars_free(rktio, envvars);

    rktio_forget(rktio, err_fd);
  }

  /* Filesystem-change events */

  if (rktio_fs_change_properties(rktio) & RKTIO_FS_CHANGE_SUPPORTED) {
#ifdef RKTIO_SYSTEM_UNIX
    char *path = strdup("test1");
#else
    char *path = rktio_get_current_directory(rktio);
#endif
    rktio_fs_change_t *fc;
    rktio_poll_set_t *ps;
    rktio_ltps_t *lt;
    double start;

    if (verbose)
      printf("fs change\n");

    if (rktio_fs_change_properties(rktio) & RKTIO_FS_CHANGE_NEED_LTPS)
      lt = rktio_ltps_open(rktio);
    else
      lt = NULL;

    fc = rktio_fs_change(rktio, path, lt);
    check_valid(fc);

    check_valid(!rktio_poll_fs_change_ready(rktio, fc));

    ps = rktio_make_poll_set(rktio);
    check_valid(ps);
    rktio_poll_add_fs_change(rktio, fc, ps);

    start = rktio_get_inexact_milliseconds();
    rktio_sleep(rktio, 0.1, ps, NULL);
    rktio_poll_set_forget(rktio, ps);
    check_valid(rktio_get_inexact_milliseconds() - start > 0.1);

    ps = rktio_make_poll_set(rktio);
    check_valid(ps);
    rktio_poll_add_fs_change(rktio, fc, ps);

    fd2 = rktio_open(rktio, "test1", RKTIO_OPEN_WRITE | RKTIO_OPEN_CAN_EXIST);
    check_valid(fd2);
    amt = rktio_write(rktio, fd2, "hola", 4);
    check_valid(amt == 4);

    rktio_close(rktio, fd2);

    rktio_sleep(rktio, 0, ps, NULL);
    
    while (rktio_poll_fs_change_ready(rktio, fc) == RKTIO_POLL_NOT_READY) {
      /* sleep woke up early - not what we want, but allowed by the spec */
      rktio_poll_set_forget(rktio, ps);
      ps = rktio_make_poll_set(rktio);
      check_valid(ps);
      rktio_poll_add_fs_change(rktio, fc, ps);
      rktio_sleep(rktio, 0, ps, NULL);
    }
    
    check_valid(rktio_poll_fs_change_ready(rktio, fc) == RKTIO_POLL_READY);
    check_valid(rktio_poll_fs_change_ready(rktio, fc) == RKTIO_POLL_READY);

    rktio_poll_set_forget(rktio, ps);
    
    rktio_fs_change_forget(rktio, fc);

    if (lt)
      rktio_ltps_close(rktio, lt);

    free(path);
  }

  if (verbose)
    printf("file lock\n");
  
  {
    int r;
    rktio_fd_t *fd3, *fd4;
    
    fd = rktio_open(rktio, "test1", RKTIO_OPEN_READ);
    check_valid(fd);
    r = rktio_file_lock_try(rktio, fd, 0);
    if (r == RKTIO_LOCK_ACQUIRED) {
      if (verbose)
        printf(" ... supported\n");

      check_valid(rktio_file_unlock(rktio, fd));

      fd2 = rktio_open(rktio, "test1", RKTIO_OPEN_WRITE | RKTIO_OPEN_CAN_EXIST);
      check_valid(fd2);
      fd3 = rktio_open(rktio, "test1", RKTIO_OPEN_WRITE | RKTIO_OPEN_CAN_EXIST);
      check_valid(fd3);
      fd4 = rktio_open(rktio, "test1", RKTIO_OPEN_READ);
      check_valid(fd4);

      check_valid(rktio_file_lock_try(rktio, fd, 0) == RKTIO_LOCK_ACQUIRED);
      
      /* Redundant lock acquire: */
      check_valid(rktio_file_lock_try(rktio, fd, 0) == RKTIO_LOCK_ACQUIRED);
#if defined(RKTIO_SYSTEM_WINDOWS)
      /* Balance unlocks (Windows only) */
      check_valid(rktio_file_unlock(rktio, fd));
#endif

      /* Ok to take another non-exclusive lock: */
      check_valid(rktio_file_lock_try(rktio, fd4, 0) == RKTIO_LOCK_ACQUIRED);
      check_valid(rktio_file_unlock(rktio, fd4));

      /* Can't take exlcusive lock right now: */
      check_valid(!rktio_file_lock_try(rktio, fd2, 1));

      check_valid(rktio_file_unlock(rktio, fd));

      /* Can take exlcusive lock now: */
      check_valid(rktio_file_lock_try(rktio, fd2, 1) == RKTIO_LOCK_ACQUIRED);

#if !defined(RKTIO_SYSTEM_WINDOWS)
      /* Redundant lock acquire (non-Windows) */
      check_valid(rktio_file_lock_try(rktio, fd2, 1) == RKTIO_LOCK_ACQUIRED);
#endif
      
      /* Can't take any lock now: */
      check_valid(!rktio_file_lock_try(rktio, fd, 0));
      check_valid(!rktio_file_lock_try(rktio, fd3, 1));

      check_valid(rktio_file_unlock(rktio, fd2));

      /* Shared lock ok again: */
      check_valid(rktio_file_lock_try(rktio, fd, 0) == RKTIO_LOCK_ACQUIRED);

      check_valid(rktio_file_unlock(rktio, fd));

      rktio_close(rktio, fd2);
      rktio_close(rktio, fd3);
      rktio_close(rktio, fd4);
    } else if ((r != RKTIO_LOCK_ERROR)
               || (rktio_get_last_error_kind(rktio) != RKTIO_ERROR_KIND_RACKET)
               || (rktio_get_last_error(rktio) != RKTIO_ERROR_UNSUPPORTED)) {
      check_valid(r == RKTIO_LOCK_ACQUIRED);
    }

    rktio_close(rktio, fd);
  }

  if (verbose)
    printf("time and date\n");
  
  {
    intptr_t now;
    rktio_date_t *today;
    int gmt;
    
    now = rktio_get_seconds(rktio);

    for (gmt = 0; gmt <= 1; gmt++) {
      today = rktio_seconds_to_date(rktio, now, 5000, gmt);
      check_valid(today);

      printf("%2.2d:%2.2d:%2.2d %s(%+d/%+d%s) on %s %d-%s-%ld [day %d of year]\n",
             today->hour, today->minute, today->second,
             today->zone_name ? today->zone_name : "",
             today->zone_offset, today->zone_offset / (60 * 60),
             (today->is_dst ? ";DST" : ""),
             week_day_name(rktio, today->day_of_week),
             today->day, month_name(rktio, today->month), (long)today->year,
             today->day_of_year);
      
      if (today->zone_name)
        free(today->zone_name);
      free(today);
    }
  }

  if (verbose)
    printf("done\n");

  free(pwd);
  rktio_destroy(rktio);
  
  return 0;
}
