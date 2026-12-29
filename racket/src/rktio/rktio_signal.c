#include "rktio.h"
#include "rktio_private.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#if defined(RKTIO_SYSTEM_UNIX)
# include <signal.h>
#endif

static int handlers_installed = 0;
static rktio_t *signal_rktio = NULL;

/*========================================================================*/
/* Signal handlers                                                        */
/*========================================================================*/

/* Called by signal handlers: */
static void signal_received(int i)
{
  if (signal_rktio) {
    signal_rktio->pending_os_signals[i] = 1;
    rktio_signal_received(signal_rktio);
  }
}

#if defined(RKTIO_SYSTEM_WINDOWS)
static BOOL WINAPI ConsoleBreakHandler(DWORD op)
{
  rktio_console_ctl_c();
  signal_received(RKTIO_OS_SIGNAL_INT);
  return TRUE;
}

void rktio_set_console_handler(void)
{
  SetConsoleCtrlHandler(ConsoleBreakHandler, TRUE);
}
#endif

#if defined(RKTIO_SYSTEM_UNIX)
static void user_break_hit(int ignore) {
  signal_received(RKTIO_OS_SIGNAL_INT);
}

static void term_hit(int ignore)
{
  signal_received(RKTIO_OS_SIGNAL_TERM);
}

static void hup_hit(int ignore)
{
  signal_received(RKTIO_OS_SIGNAL_HUP);
}
#endif

/*========================================================================*/
/* Manage signal handlers                                                 */
/*========================================================================*/

void rktio_install_os_signal_handler(rktio_t *rktio)
{
  signal_rktio = rktio;
  if (handlers_installed)
    return;

  handlers_installed = 1;

#if defined(RKTIO_SYSTEM_UNIX)
  rktio_set_signal_handler(SIGINT, user_break_hit);
  rktio_set_signal_handler(SIGTERM, term_hit);
  {
    struct sigaction sa;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGHUP, NULL, &sa);
    if (sa.sa_handler != SIG_IGN)
      rktio_set_signal_handler(SIGHUP, hup_hit);
  }
#endif

#if defined(RKTIO_SYSTEM_WINDOWS)
  rktio_set_console_handler();
#endif
}

void rktio_forget_os_signal_handler(rktio_t *rktio)
{
  if (signal_rktio == rktio) {
    signal_rktio = NULL;
  }
}

int rktio_poll_os_signal(rktio_t *rktio)
{
  int i;
  for (i = 0; i < RKTIO_NUM_OS_SIGNALS; i++) {
    if (rktio->pending_os_signals[i]) {
      rktio->pending_os_signals[i] = 0;
      return i;
    }
  }

  return RKTIO_OS_SIGNAL_NONE;
}

#if defined(RKTIO_SYSTEM_UNIX)
void rktio_set_signal_handler(int sig_id, void (*proc)(int))
{
  struct sigaction sa;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = 0;
  sa.sa_handler = proc;
  rktio_will_modify_os_signal_handler(sig_id);
  sigaction(sig_id, &sa, NULL);
}
#endif

/*========================================================================*/
/* Signal handler original state                                          */
/*========================================================================*/

typedef struct signal_handler_saved_disposition {
  int sig_id;
  struct signal_handler_saved_disposition *next;
#if defined(RKTIO_SYSTEM_UNIX)
  struct sigaction sa;
#endif
} signal_handler_saved_disposition;

static signal_handler_saved_disposition *saved_dispositions;

#if defined(RKTIO_SYSTEM_UNIX) && (defined(__GNUC__) || defined(__clang__))
# define load_saved_dispositions() __atomic_load_n(&saved_dispositions, __ATOMIC_ACQUIRE)
# define store_saved_dispositions(v) __atomic_store_n(&saved_dispositions, v, __ATOMIC_RELEASE)
#else
# define load_saved_dispositions() saved_dispositions
# define store_saved_dispositions(v) (saved_dispositions = (v))
#endif

void rktio_will_modify_os_signal_handler(int sig_id) {
  signal_handler_saved_disposition *saved;

  for (saved = load_saved_dispositions(); saved; saved = saved->next)
    if (saved->sig_id == sig_id)
      return;

  /* fill in the node before it is reachable: a `fork` in another
     thread copies the list as it is at that moment, and the child
     uses `sa` from every node it finds */
  saved = malloc(sizeof(signal_handler_saved_disposition));
  saved->sig_id = sig_id;
#if defined(RKTIO_SYSTEM_UNIX)
  sigaction(sig_id, NULL, &saved->sa);
#endif
  saved->next = load_saved_dispositions();
  store_saved_dispositions(saved);
}

#ifdef RKTIO_SYSTEM_UNIX
/* called in a child process after `fork`: original dispositions only,
   except for the `n` signals in `skip`, which are left alone; the
   signal mask is left as it is */
void rktio_restore_modified_signal_dispositions_except(const int *skip, int n) {
  signal_handler_saved_disposition *saved;

  for (saved = load_saved_dispositions(); saved; saved = saved->next) {
    int i;
    for (i = 0; i < n; i++)
      if (skip[i] == saved->sig_id)
        break;
    if (i == n)
      sigaction(saved->sig_id, &saved->sa, NULL);
  }
}

/* called in a child process after `fork`, with all signals blocked:
   drops every pending signal, using only async-signal-safe calls;
   setting a pending signal's disposition to SIG_IGN discards it
   (POSIX, also when blocked), and the old disposition is put back */
void rktio_discard_pending_signals() {
  sigset_t pending;
  struct sigaction ign, old;
  int i;

  if (sigpending(&pending))
    return;

  sigemptyset(&ign.sa_mask);
  ign.sa_flags = 0;
  ign.sa_handler = SIG_IGN;

  for (i = 1; i < NSIG; i++) {
    if ((i != SIGKILL) && (i != SIGSTOP) && (sigismember(&pending, i) == 1)) {
      if (!sigaction(i, &ign, &old))
        sigaction(i, &old, NULL);
    }
  }
}

#endif
