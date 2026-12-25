#include "rktio.h"
#include "rktio_private.h"
#ifdef RKTIO_SYSTEM_UNIX
# include <errno.h>
#endif
#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
# include <stdio.h>
#endif
#ifdef HAVE_KQUEUE_SYSCALL
# include <unistd.h>
# include <sys/types.h>
# include <sys/event.h>
# include <sys/time.h>
#endif
#ifdef HAVE_POLL_SYSCALL
# include <unistd.h>
# include <poll.h>
#elif defined(RKTIO_SYSTEM_UNIX)
# include <sys/select.h>
#endif
#ifdef HAVE_EPOLL_SYSCALL
# include <sys/epoll.h>
# ifdef RKTIO_HAS_CLOEXEC
#  include <fcntl.h>
# endif
#endif
#include <stdlib.h>
#include <string.h>

#ifdef RKTIO_SYSTEM_UNIX
# define LTPS_USE_HASH_TABLE
#endif

#if defined(HAVE_KQUEUE_SYSCALL) && !defined(EV_OOBAND)
/* Only Mac OS has a flag for urgent data on a read event */
# define EV_OOBAND 0
#endif

/* Number of events to take from the OS with one system call: */
#define LTPS_EVENTS_COUNT 64

struct rktio_ltps_t {
#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
  int fd;
#else
  rktio_poll_set_t *fd_set;
#endif
  /* Number of handles in `fd_handles` pairs: */
  intptr_t waiting;
  /* List of pending signaled handles: */
  struct rktio_ltps_handle_t *signaled;
#ifdef LTPS_USE_HASH_TABLE
  /* Hash table mapping fds to handles */
  rktio_hash_t *fd_handles;
#endif
};

struct rktio_ltps_handle_t {
  int auto_mode;
  void *data; /* arbitrary data from client */
  struct rktio_ltps_handle_t *next; /* in signaled chain */
};

typedef struct rktio_ltps_handle_pair_t {
  rktio_ltps_handle_t *read_handle;
  rktio_ltps_handle_t *write_handle;
  /* Non-NULL => registered for `RKTIO_LTPS_CREATE_READ_KEPT`, so the pair
     and the edge-triggered registration stay until a remove, even
     without a handle: */
  rktio_fd_t *kept;
} rktio_ltps_handle_pair_t;

#ifdef LTPS_USE_HASH_TABLE
static rktio_ltps_handle_pair_t *ltps_hash_get(rktio_ltps_t *lt, intptr_t fd);
static void ltps_hash_set(rktio_ltps_t *lt, intptr_t fd, rktio_ltps_handle_pair_t *v);
static void ltps_hash_remove(rktio_ltps_t *lt, intptr_t fd);
static void ltps_hash_init(rktio_ltps_t *lt);
static void ltps_hash_free(rktio_ltps_t *lt);
#endif

/*========================================================================*/

rktio_ltps_handle_pair_t *make_ltps_handle_pair()
{
  rktio_ltps_handle_pair_t *v;
  v = malloc(sizeof(rktio_ltps_handle_pair_t));
  v->read_handle = NULL;
  v->write_handle = NULL;
  v->kept = NULL;
  return v;
}

rktio_ltps_handle_t *make_ltps_handle()
{
  rktio_ltps_handle_t *s;
  s = malloc(sizeof(rktio_ltps_handle_t));
  s->auto_mode = RKTIO_LTPS_HANDLE_NONE;
  s->data = NULL;
  s->next = NULL;
  return s;
}

void ltps_signal_handle(rktio_ltps_t *lt, rktio_ltps_handle_t *s)
{
  switch (s->auto_mode) {
  case RKTIO_LTPS_HANDLE_NONE:
    s->next = lt->signaled;
    lt->signaled = s;
    break;
  case RKTIO_LTPS_HANDLE_ZERO:
    s->data = NULL;
    break;
  case RKTIO_LTPS_HANDLE_FREE:
    free(s);
    break;
  }
}

static void ltps_signal_read(rktio_ltps_t *lt, rktio_ltps_handle_pair_t *v)
{
  rktio_ltps_handle_t *s = v->read_handle;
  if (s) {
    v->read_handle = NULL;
    --lt->waiting;
    ltps_signal_handle(lt, s);
  }
}

static void ltps_signal_write(rktio_ltps_t *lt, rktio_ltps_handle_pair_t *v)
{
  rktio_ltps_handle_t *s = v->write_handle;
  if (s) {
    v->write_handle = NULL;
    --lt->waiting;
    ltps_signal_handle(lt, s);
  }
}

void rktio_ltps_handle_set_data(rktio_t *rktio, rktio_ltps_handle_t *s, void *data)
{
  s->data = data;
}

void *rktio_ltps_handle_get_data(rktio_t *rktio, rktio_ltps_handle_t *s)
{
  return s->data;
}

void rktio_ltps_handle_set_auto(rktio_t *rktio, rktio_ltps_handle_t *s, int auto_mode)
{
  s->auto_mode = auto_mode;
}

/*========================================================================*/

rktio_ltps_t *rktio_ltps_open(rktio_t *rktio)
{
  rktio_ltps_t *lt;

  lt = malloc(sizeof(rktio_ltps_t));
#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
  lt->fd = -1;
#else
  lt->fd_set = rktio_make_poll_set(rktio);
#endif

  lt->signaled = NULL;
  lt->waiting = 0;

#ifdef LTPS_USE_HASH_TABLE
  ltps_hash_init(lt);
#endif
  
  return lt;
}

#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
int rktio_ltps_get_fd(rktio_ltps_t *lt)
{
  return lt->fd;
}

int rktio_ltps_has_waiting(rktio_ltps_t *lt)
{
  return (lt->waiting > 0);
}
#else
rktio_poll_set_t *rktio_ltps_get_fd_set(rktio_ltps_t *lt)
{
  return lt->fd_set;
}
#endif

void rktio_ltps_close(rktio_t *rktio, rktio_ltps_t *lt)
{
  rktio_ltps_handle_t *s;

  rktio_ltps_remove_all(rktio, lt);

  while ((s = rktio_ltps_get_signaled_handle(rktio, lt)))
    free(s);

#ifdef LTPS_USE_HASH_TABLE
  ltps_hash_free(lt);
#endif

#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
  if (lt->fd >= 0)
    rktio_reliably_close(lt->fd);
  free(lt);
#else
  rktio_poll_set_forget(rktio, lt->fd_set);
#endif
}

rktio_ltps_handle_t *rktio_ltps_get_signaled_handle(rktio_t *rktio, rktio_ltps_t *lt)
{
  rktio_ltps_handle_t *s;
  s = lt->signaled;
  if (s)
    lt->signaled = s->next;
  else
    set_racket_error(RKTIO_ERROR_LTPS_NOT_FOUND);
  return s;
}

#if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
static void log_kqueue_error(const char *action, int kr)
{
#if 0
  if (kr < 0) {
    fprintf(stderr, "ltps error at %s: %d\n",
            action, errno);
  }
#endif
}

static void log_kqueue_fd(int fd, int flags)
{
  /* ... "expected event %d %d" ... */
}
#endif

#ifdef HAVE_KQUEUE_SYSCALL
static void kqueue_change(rktio_ltps_t *lt, const char *action, struct kevent *kev, int count)
{
  struct timespec timeout = {0, 0};
  int kr;

  do {
    kr = kevent(lt->fd, kev, count, NULL, 0, &timeout);
  } while ((kr == -1) && (errno == EINTR));
  log_kqueue_error(action, kr);
}
#elif defined(HAVE_EPOLL_SYSCALL)
/* Makes the registration of `fd` match `v`. For a kept registration,
   this also makes the OS report the descriptor again if it is ready
   now. The result is 0 if the OS doesn't support `fd`. */
static int epoll_change(rktio_ltps_t *lt, const char *action, intptr_t fd, rktio_ltps_handle_pair_t *v,
                        int registered)
{
  struct epoll_event ev;
  int kr;

  memset(&ev, 0, sizeof(ev));
  ev.data.fd = fd;
  ev.events = (((v->read_handle || v->kept) ? EPOLLIN : 0)
               | (v->write_handle ? EPOLLOUT : 0)
               | (v->kept ? (EPOLLET | EPOLLRDHUP | EPOLLPRI) : 0));
  kr = epoll_ctl(lt->fd, (registered ? EPOLL_CTL_MOD : EPOLL_CTL_ADD), fd, &ev);
  if ((kr < 0) && (errno == EPERM))
    return 0;
  log_kqueue_error(action, kr);
  return 1;
}
#endif

rktio_ltps_handle_t *rktio_ltps_add(rktio_t *rktio, rktio_ltps_t *lt, rktio_fd_t *rfd, int mode)
{
#ifdef RKTIO_SYSTEM_WINDOWS
  set_racket_error(RKTIO_ERROR_UNSUPPORTED);
  return NULL;
#else
# if !defined(HAVE_KQUEUE_SYSCALL) && !defined(HAVE_EPOLL_SYSCALL)
  rktio_poll_set_t *r, *w, *e;
# endif
  rktio_ltps_handle_pair_t *v;
  rktio_ltps_handle_t *s;
  intptr_t fd;

#ifdef RKTIO_USE_PENDING_OPEN
  if (rktio_fd_is_pending_open(rktio, rfd)) {
    set_racket_error(RKTIO_ERROR_UNSUPPORTED);
    return NULL;
  }
#endif

  fd = rktio_fd_system_fd(rktio, rfd);

# ifdef HAVE_KQUEUE_SYSCALL
  if (!rktio_fd_is_socket(rktio, rfd)) {
    /* kqueue() might not work on devices, such as ttys; also, while
       Mac OS X kqueue() claims to work on FIFOs, there are problems:
       watching for reads on a FIFO sometimes disables watching for
       writes on the same FIFO with a different file descriptor */
    if (!rktio_fd_is_regular_file(rktio, rfd)
        && !rktio_fd_is_directory(rktio, rfd)) {
      set_racket_error(RKTIO_ERROR_UNSUPPORTED);
      return NULL;
    }
  }
  if (lt->fd < 0) {
    lt->fd = kqueue();
    if (lt->fd < 0) {
      get_posix_error();
      log_kqueue_error("create", lt->fd);
      return NULL;
    }
  }
# endif
# ifdef HAVE_EPOLL_SYSCALL
  if (lt->fd < 0) {
    rktio_cloexec_lock();
    lt->fd = epoll_create(5);
    if (lt->fd < 0) {
      get_posix_error();
      rktio_cloexec_unlock();
      log_kqueue_error("create", lt->fd);
      return NULL;
    } else {
      rktio_fd_cloexec(lt->fd);
      rktio_cloexec_unlock();
    }
  }
# endif

  v = ltps_hash_get(lt, fd);
  if (!v && ((mode == RKTIO_LTPS_CHECK_READ)
             || (mode == RKTIO_LTPS_CHECK_WRITE)
             || (mode == RKTIO_LTPS_CHECK_VNODE)
             || (mode == RKTIO_LTPS_REMOVE)
             || (mode == RKTIO_LTPS_REMOVE_VNODE))) {
    set_racket_error(RKTIO_ERROR_LTPS_NOT_FOUND);
    return NULL;
  }

  if (!v) {
    v = make_ltps_handle_pair();
    ltps_hash_set(lt, fd, v);
  }

# if !defined(HAVE_KQUEUE_SYSCALL) && !defined(HAVE_EPOLL_SYSCALL)
  r = RKTIO_GET_FDSET(lt->fd_set, 0);
  w = RKTIO_GET_FDSET(lt->fd_set, 1);
  e = RKTIO_GET_FDSET(lt->fd_set, 2);
# endif

  if ((mode == RKTIO_LTPS_REMOVE) || (mode == RKTIO_LTPS_REMOVE_VNODE)) {
# ifdef HAVE_KQUEUE_SYSCALL
    {
      struct kevent kev[2];
      int pos = 0;
      if (mode == RKTIO_LTPS_REMOVE_VNODE) {
        EV_SET(&kev[pos], fd, EVFILT_VNODE, EV_DELETE, 0, 0, NULL);
        pos++;
      } else {
        if (v->read_handle || v->kept) {
          EV_SET(&kev[pos], fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
          pos++;
        }
        if (v->write_handle) {
          EV_SET(&kev[pos], fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL);
          pos++;
        }
      }
      kqueue_change(lt, "remove", kev, pos);
    }
# elif defined(HAVE_EPOLL_SYSCALL)
    {
      int kr;
      kr = epoll_ctl(lt->fd, EPOLL_CTL_DEL, fd, NULL);
      log_kqueue_error("remove", kr);
    }
# else
    RKTIO_FD_CLR(fd, r);
    RKTIO_FD_CLR(fd, w);
    RKTIO_FD_CLR(fd, e);
# endif
# if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
    /* not necessarily `rfd`, which can be another record for `fd` */
    if (v->kept)
      rktio_fd_set_read_kept(v->kept, 0);
# endif
    ltps_signal_read(lt, v);
    ltps_signal_write(lt, v);
    ltps_hash_remove(lt, fd);
    free(v);
    s = NULL;
    set_racket_error(RKTIO_ERROR_LTPS_REMOVED); /* success, not failure */
  } else if ((mode == RKTIO_LTPS_CHECK_READ)
             || (mode == RKTIO_LTPS_CREATE_READ)
             || (mode == RKTIO_LTPS_CREATE_READ_KEPT)
             || (mode == RKTIO_LTPS_CHECK_VNODE)
             || (mode == RKTIO_LTPS_CREATE_VNODE)) {
    s = v->read_handle;
    if (!s) {
      if ((mode == RKTIO_LTPS_CREATE_READ)
          || (mode == RKTIO_LTPS_CREATE_READ_KEPT)
          || (mode == RKTIO_LTPS_CREATE_VNODE)) {
# if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
        int registered = (v->kept || v->write_handle);
        /* An event for a kept registration is reported once. If one
           was taken since the last read found nothing, or if we don't
           know that nothing is available, then register again, which
           reports the descriptor again if it's ready. */
        int change = !((mode == RKTIO_LTPS_CREATE_READ_KEPT)
                       && (v->kept == rfd)
                       && rktio_fd_is_read_empty(rfd));
        if (mode == RKTIO_LTPS_CREATE_READ_KEPT) {
          if (v->kept && (v->kept != rfd))
            rktio_fd_set_read_kept(v->kept, 0);
          v->kept = rfd;
          rktio_fd_set_read_kept(rfd, 1);
        }
# endif
        s = make_ltps_handle();
        v->read_handle = s;
        lt->waiting++;
# ifdef HAVE_KQUEUE_SYSCALL
        if (change) {
          struct kevent kev;
          (void)registered;
          if (mode == RKTIO_LTPS_CREATE_VNODE)
            EV_SET(&kev, fd, EVFILT_VNODE, EV_ADD | EV_ONESHOT, 
                   (NOTE_DELETE | NOTE_WRITE | NOTE_EXTEND 
                    | NOTE_RENAME | NOTE_ATTRIB),
                   0, NULL);
          else
            EV_SET(&kev, fd, EVFILT_READ, EV_ADD | (v->kept ? EV_CLEAR : EV_ONESHOT), 0, 0, NULL);
          kqueue_change(lt, "read", &kev, 1);
        }
# elif defined(HAVE_EPOLL_SYSCALL)
        if (change && !epoll_change(lt, "read", fd, v, registered)) {
          /* not supported on this fd */
          v->read_handle = NULL;
          if (v->kept)
            rktio_fd_set_read_kept(v->kept, 0);
          v->kept = NULL;
          --lt->waiting;
          if (!v->write_handle) {
            ltps_hash_remove(lt, fd);
            free(v);
          }
          free(s);
          s = NULL;
        }
# else
        RKTIO_FD_SET(fd, r);
        RKTIO_FD_SET(fd, e);
#endif
      } else
        s = NULL;
    }
  } else if ((mode == RKTIO_LTPS_CHECK_WRITE)
             || (mode == RKTIO_LTPS_CREATE_WRITE)) {
    s = v->write_handle;
    if (!s) {
      if (mode == RKTIO_LTPS_CREATE_WRITE) {
# if defined(HAVE_EPOLL_SYSCALL)
        int registered = (v->kept || v->read_handle);
# endif
        s = make_ltps_handle();
        v->write_handle = s;
        lt->waiting++;
# ifdef HAVE_KQUEUE_SYSCALL
        {
          struct kevent kev;
          EV_SET(&kev, fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, NULL);
          kqueue_change(lt, "write", &kev, 1);
        }
# elif defined(HAVE_EPOLL_SYSCALL)
        if (!epoll_change(lt, "write", fd, v, registered)) {
          /* not supported on this fd */
          v->write_handle = NULL;
          --lt->waiting;
          if (!v->read_handle && !v->kept) {
            ltps_hash_remove(lt, fd);
            free(v);
          }
          free(s);
          s = NULL;
        }
# else
        RKTIO_FD_SET(fd, w);
        RKTIO_FD_SET(fd, e);
#endif
      } else
        s = NULL;
    }
  } else
    s = NULL;

  return s;
#endif
}

int rktio_ltps_poll(rktio_t *rktio, rktio_ltps_t *lt)
{
#ifdef RKTIO_SYSTEM_WINDOWS
  return 0;
#elif defined(HAVE_KQUEUE_SYSCALL)
  rktio_ltps_handle_pair_t *v;
  int key, i;
  struct kevent kev[LTPS_EVENTS_COUNT];
  struct timespec timeout = {0, 0};
  int kr;
  intptr_t waiting = lt->waiting;

  if (lt->fd < 0)
    return 0;

  /* When no handle waits, nothing can be signaled, so skip the system
     call. The scheduler polls the shared ltps once per thread quantum,
     and a zero-timeout kevent() costs about 12 microseconds on macOS.
     An event of a kept registration stays with the OS meanwhile. */
  if (!waiting)
    return 0;

  do {
    do {
      kr = kevent(lt->fd, NULL, 0, kev, LTPS_EVENTS_COUNT, &timeout);
    } while ((kr == -1) && (errno == EINTR));
    log_kqueue_error("wait", kr);

    for (i = 0; i < kr; i++) {
      key = kev[i].ident;
      v = ltps_hash_get(lt, key);
      if (v) {
        if ((kev[i].filter == EVFILT_READ) || (kev[i].filter == EVFILT_VNODE)) {
          if (v->kept)
            rktio_fd_count_read_event(v->kept, (kev[i].flags & (EV_EOF | EV_ERROR | EV_OOBAND)) != 0,
                                      (kev[i].filter == EVFILT_READ) ? kev[i].data : 0);
          ltps_signal_read(lt, v);
        } else if (kev[i].filter == EVFILT_WRITE)
          ltps_signal_write(lt, v);
        if (!v->read_handle && !v->write_handle && !v->kept) {
          ltps_hash_remove(lt, key);
          free(v);
        }
      } else {
        log_kqueue_fd(kev[i].ident, kev[i].filter);
      }
    }
  } while (kr == LTPS_EVENTS_COUNT);

  return (lt->waiting != waiting);
#elif defined(HAVE_EPOLL_SYSCALL)
  rktio_ltps_handle_pair_t *v;
  int key, i;
  int kr;
  struct epoll_event ev[LTPS_EVENTS_COUNT];
  intptr_t waiting = lt->waiting;

  if (lt->fd < 0)
    return 0;

  /* When no handle waits, nothing can be signaled; an event of a kept
     registration stays with the OS meanwhile */
  if (!waiting)
    return 0;

  do {
    do {
      kr = epoll_wait(lt->fd, ev, LTPS_EVENTS_COUNT, 0);
    } while ((kr == -1) && (errno == EINTR));
    log_kqueue_error("wait", kr);

    for (i = 0; i < kr; i++) {
      key = ev[i].data.fd;
      v = ltps_hash_get(lt, key);
      if (v) {
        if (ev[i].events & (EPOLLIN | EPOLLHUP | EPOLLERR | EPOLLRDHUP | EPOLLPRI)) {
          if (v->kept)
            rktio_fd_count_read_event(v->kept,
                                      (ev[i].events & (EPOLLHUP | EPOLLERR | EPOLLRDHUP | EPOLLPRI)) != 0,
                                      0);
          ltps_signal_read(lt, v);
        }
        if (ev[i].events & (EPOLLOUT | EPOLLHUP | EPOLLERR))
          ltps_signal_write(lt, v);
        if (v->kept) {
          /* stays registered */
        } else if (!v->read_handle && !v->write_handle) {
          int cr;
          ltps_hash_remove(lt, key);
          free(v);
          cr = epoll_ctl(lt->fd, EPOLL_CTL_DEL, key, NULL);
          log_kqueue_error("remove*", cr);
        } else
          (void)epoll_change(lt, "update", key, v, 1);
      } else {
        log_kqueue_fd(key, ev[i].events);
      }
    }
  } while (kr == LTPS_EVENTS_COUNT);

  return (lt->waiting != waiting);
#elif defined(HAVE_POLL_SYSCALL)
  struct pollfd *pfd;
  intptr_t i, c;
  rktio_ltps_handle_pair_t *v;
  int key;
  int sr, hit = 0;

  if (rktio_hash_is_empty(lt->fd_handles))
    return 0;

  rktio_clean_fd_set(lt->fd_set);
  c = rktio_get_poll_count(lt->fd_set);
  pfd = rktio_get_poll_fd_array(lt->fd_set);

  do {
    sr = poll(pfd, c, 0);
  } while ((sr == -1) && (errno == EINTR));  

  if (sr > 0) {
    for (i = 0; i < c; i++) {
      if (pfd[i].revents) {
        key = pfd[i].fd;
        v = ltps_hash_get(lt, key);
        if (v) {
          if (pfd[i].revents & (POLLIN | POLLHUP | POLLERR)) {
            if (v->read_handle) {
              ltps_signal_read(lt, v);
              hit = 1;
            }
            pfd[i].events -= (pfd[i].events & POLLIN);
          }
          if (pfd[i].revents & (POLLOUT | POLLHUP | POLLERR)) {
            if (v->write_handle) {
              ltps_signal_write(lt, v);
              hit = 1;
            }
            pfd[i].events -= (pfd[i].events & POLLOUT);
          }
          if (!v->read_handle && !v->write_handle) {
            ltps_hash_remove(lt, key);
            free(v);
          }
        }
      }
    }
  }

  return hit;
#else
  rktio_poll_set_t *fds;
  struct timeval time = {0, 0};
  int i, actual_limit, r, w, e, sr, hit = 0;
  rktio_ltps_handle_pair_t *v;
  intptr_t key;

  DECL_FDSET(set, 3);
  rktio_poll_set_t *set1, *set2;

  INIT_DECL_FDSET(set, set1, set2);
  set1 = RKTIO_GET_FDSET(set, 1);
  set2 = RKTIO_GET_FDSET(set, 2);
  
  fds = set;
  RKTIO_FD_ZERO(set);
  RKTIO_FD_ZERO(set1);
  RKTIO_FD_ZERO(set2);

  if (rktio_hash_is_empty(lt->fd_handles))
    return 0;

  rktio_merge_fd_sets(fds, lt->fd_set);

  actual_limit = rktio_get_fd_limit(fds);

  do {
    sr = select(actual_limit, RKTIO_FDS(set), RKTIO_FDS(set1), RKTIO_FDS(set2), &time);
  } while ((sr == -1) && (errno == EINTR));

  if (sr > 0) {
    for (i = 0; i < actual_limit; i++) {
      r = RKTIO_FD_ISSET(i, set);
      w = RKTIO_FD_ISSET(i, set1);
      e = RKTIO_FD_ISSET(i, set2);
      if (r || w || e) {
        key = i;
        v = ltps_hash_get(lt, key);
        if (v) {
          if (r || e) {
            if (v->read_handle) {
              ltps_signal_read(lt, v);
              hit = 1;
            }
            RKTIO_FD_CLR(i, RKTIO_GET_FDSET(lt->fd_set, 0));
          }
          if (w || e) {
            if (v->write_handle) {
              ltps_signal_write(lt, v);
              hit = 1;
            }
            RKTIO_FD_CLR(i, RKTIO_GET_FDSET(lt->fd_set, 1));
          }
          if (!v->read_handle && !v->write_handle) {
            RKTIO_FD_CLR(i, RKTIO_GET_FDSET(lt->fd_set, 2));
            ltps_hash_remove(lt, key);
            free(v);
          }
        }
      }
    }
  }

  return hit;
#endif
}

/*========================================================================*/

#ifdef RKTIO_SYSTEM_UNIX

static rktio_ltps_handle_pair_t *ltps_hash_get(rktio_ltps_t *lt, intptr_t fd)
{
  return (rktio_ltps_handle_pair_t *)rktio_hash_get(lt->fd_handles, fd);
}

static void ltps_hash_set(rktio_ltps_t *lt, intptr_t fd, rktio_ltps_handle_pair_t *v)
{
  rktio_hash_set(lt->fd_handles, fd, v);
}

static void ltps_hash_remove(rktio_ltps_t *lt, intptr_t fd)
{
  rktio_hash_remove(lt->fd_handles, fd, 0);
}

static void ltps_hash_init(rktio_ltps_t *lt)
{
  lt->fd_handles = rktio_hash_new();
}

static void ltps_hash_free(rktio_ltps_t *lt)
{
  rktio_hash_free(lt->fd_handles, 1);
}

#endif

void rktio_ltps_remove_all(rktio_t *rktio, rktio_ltps_t *lt)
{
#ifdef RKTIO_SYSTEM_UNIX
  intptr_t sz, i;
  
  sz = rktio_hash_size(lt->fd_handles);
  for (i = 0; i < sz; i++) {
    intptr_t fd;
    fd = rktio_hash_get_key(lt->fd_handles, i);
    if (fd != -1) {
      rktio_ltps_handle_pair_t *v;
      v = ltps_hash_get(lt, fd);
      if (v) {
# if defined(HAVE_KQUEUE_SYSCALL) || defined(HAVE_EPOLL_SYSCALL)
        if (v->kept)
          rktio_fd_set_read_kept(v->kept, 0);
# endif
        ltps_signal_read(lt, v);
        ltps_signal_write(lt, v);
        rktio_hash_remove(lt->fd_handles, fd, 1);
        free(v);
      }
    }
  }
#endif
}
