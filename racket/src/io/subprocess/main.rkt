#lang racket/base
(require "../common/check.rkt"
         "../common/bytes-no-nuls.rkt"
         "../host/rktio.rkt"
         "../host/error.rkt"
         "../host/thread.rkt"
         "../host/place-local.rkt"
         "../path/path.rkt"
         "../path/parameter.rkt"
         "../port/output-port.rkt"
         "../port/input-port.rkt"
         "../port/fd-port.rkt"
         "../port/file-stream.rkt"
         "../port/check.rkt"
         "../port/insist-lock.rkt"
         "../file/host.rkt"
         "../string/convert.rkt"
         "../locale/string.rkt"
         "../envvar/main.rkt"
         "../sandman/main.rkt"
         "../error/message.rkt"
         "../error/value-string.rkt")

(provide (rename-out [do-subprocess subprocess])
         subprocess?
         subprocess-wait
         subprocess-status
         subprocess-kill
         subprocess-signal
         subprocess-pid
         subprocess-group?
         current-subprocess-custodian-mode
         subprocess-group-enabled
         current-subprocess-keep-file-descriptors
         current-subprocess-reset-signals
         current-subprocess-handshake-timeout
         shell-execute)

(struct subprocess ([process #:mutable] ; locked by atomic mode
                    [cust-ref #:mutable]
                    is-group?)
  #:constructor-name make-subprocess
  #:property
  prop:evt
  (poller (lambda (sp ctx) ; in atomic mode
            (define v (rktioly (rktio_poll_process_done rktio (subprocess-process sp))))
            (cond
              [(eqv? v 0)
               (sandman-poll-ctx-add-poll-set-adder!
                ctx
                ;; in atomic and in rktio-sleep-relevant (not rktio), must not start nested rktio
                (lambda (ps)
                  (rktio_poll_add_process rktio (subprocess-process sp) ps)))
               (values #f sp)]
              [else
               ;; Unregister from the custodian as soon as the process is known
               ;; to be stopped:
               (no-custodian! sp)
               (values (list sp) #f)]))))

(define do-subprocess
  (let ()
    (define/who (subprocess orig-stdout orig-stdin orig-stderr group/command . command/args)
      (check who
             (lambda (p) (or (not p) (and (output-port? p) (file-stream-port? p))))
             #:contract "(or/c (and/c output-port? file-stream-port?) #f)"
             orig-stdout)
      (check who
             (lambda (p) (or (not p) (and (input-port? p) (file-stream-port? p))))
             #:contract "(or/c (and/c input-port? file-stream-port?) #f)"
             orig-stdin)
      (check who
             (lambda (p) (or (not p) (eq? p 'stdout) (and (output-port? p) (file-stream-port? p))))
             #:contract "(or/c (and/c output-port? file-stream-port?) #f 'stdout)"
             orig-stderr)
      (define stdout (and orig-stdout (->core-output-port orig-stdout)))
      (define stdin (and orig-stdin (->core-input-port orig-stdin)))
      (define stderr (if (eq? orig-stderr 'stdout)
                         'stdout
                         (and orig-stderr (->core-output-port orig-stderr))))
      (define-values (group command exact/args)
        (cond
          [(path-string? group/command)
           (values (and (subprocess-group-enabled) 'new) group/command command/args)]
          [(null? command/args)
           (raise-argument-error who "path-string?" group/command)]
          [(or (not group/command)
               (eq? group/command 'new)
               (subprocess? group/command))
           (unless (pair? command/args)
             (raise-arguments-error who "missing command argument after group argument"))
           (define command (car command/args))
           (check who path-string? command)
           (when (subprocess? group/command)
             (unless (subprocess-is-group? group/command)
               (raise-arguments-error who "subprocess does not represent a new group"
                                      "subprocess" group/command)))
           (values group/command command (cdr command/args))]
          [else
           (raise-argument-error who "(or/c path-string? #f 'new subprocess?)" group/command)]))
      (define-values (exact? args)
        (cond
          [(and (pair? exact/args)
                (eq? 'exact (car exact/args))
                (pair? (cdr exact/args))
                (null? (cddr exact/args)))
           (values #t (cdr exact/args))]
          [else
           (values #f exact/args)]))
      (for ([arg (in-list args)]
            [i (in-naturals)])
        (check who
               (lambda (p) (or (path? p) (string-no-nuls? p) (bytes-no-nuls? p)))
               #:contract (if (and (not exact?)
                                   (= i 0)
                                   (= (length args) 2))
                              "(or/c path? string-no-nuls? bytes-no-nuls? 'exact)"
                              "(or/c path? string-no-nuls? bytes-no-nuls?)")
               arg))

      (when (and exact? (not (eq? 'windows (system-type))))
        (raise-arguments-error who "exact command line not supported on this platform"
                               "exact command" (car args)))

      (define cust-mode (current-subprocess-custodian-mode))
      (define handshake-timeout-msec
        (handshake-timeout->msec (current-subprocess-handshake-timeout)))
      (define env-vars (environment-variables-copy (current-environment-variables)))

      (let* ([flags (if (eq? stderr 'stdout)
                        RKTIO_PROCESS_STDOUT_AS_STDERR
                        0)]
             [flags (if exact?
                        (bitwise-ior flags RKTIO_PROCESS_WINDOWS_EXACT_CMDLINE)
                        flags)]
             [flags (if (eq? group 'new)
                        (bitwise-ior flags RKTIO_PROCESS_NEW_GROUP)
                        flags)]
             [flags (if (and (eq? cust-mode 'kill)
                             (positive? (bitwise-and (rktio_process_allowed_flags rktio)
                                                     RKTIO_PROCESS_WINDOWS_CHAIN_TERMINATION)))
                        (bitwise-ior flags RKTIO_PROCESS_WINDOWS_CHAIN_TERMINATION)
                        flags)]
             [flags (case (current-subprocess-keep-file-descriptors)
                      [(all) (bitwise-ior flags RKTIO_PROCESS_NO_CLOSE_FDS)]
                      [(inherited) flags]
                      [else (bitwise-ior flags RKTIO_PROCESS_NO_INHERIT_FDS)])]
             [flags (bitwise-ior flags
                                 (bitwise-and
                                  (reset-signals->flags (current-subprocess-reset-signals))
                                  (rktio_process_allowed_flags rktio)))])
        
        (define command-bstr (->host (->path command) who '(execute)))

        (define send-args-list (cons command-bstr
                                     (for/list ([arg (in-list args)])
                                       (cond
                                         [(string? arg)
                                          (string->bytes/locale arg (char->integer #\?))]
                                         [(path? arg)
                                          (path-bytes arg)]
                                         [else arg]))))

        ;; If `stdout` or `stderr` is a fifo with no read end open, wait for it:
        (define (maybe-wait port)
          (when (and port (port-waiting-peer? port))
            (sync port)))
        (maybe-wait stdout)
        (unless (eq? stderr 'stdout)
          (maybe-wait stderr))

        (when stdout (port-insist-atomic-lock stdout))
        (when stdin (port-insist-atomic-lock stdin))
        (when (and stderr (not (eq? stderr 'stdout))) (port-insist-atomic-lock stderr))

        (start-atomic)
        (when stdout (check-not-closed who stdout #:unlock end-atomic))
        (when stdin (check-not-closed who stdin #:unlock end-atomic))
        (when (and stderr (not (eq? stderr 'stdout))) (check-not-closed who stderr #:unlock end-atomic))
        (poll-subprocess-finalizations)
        (check-current-custodian who #:unlock end-atomic)
        (start-rktio)
        (define envvars (rktio_empty_envvars rktio))
        (for ([name (in-list (environment-variables-names env-vars))])
          (rktio_envvars_set rktio envvars name (environment-variables-ref env-vars name)))

        (define send-args (rktio_from_bytes_list send-args-list))

        (define r (rktio_process rktio command-bstr (add1 (length args)) send-args
                                 (and stdout (fd-port-fd stdout))
                                 (and stdin (fd-port-fd stdin))
                                 (and stderr (not (eq? stderr 'stdout)) (fd-port-fd stderr))
                                 (and (subprocess? group) (subprocess-process group))
                                 (->host (current-directory) #f null)
                                 envvars flags
                                 handshake-timeout-msec))

        (rktio_free_bytes_list send-args (length args))
        (when envvars
          (rktio_envvars_free rktio envvars))

        (when (rktio-error? r)
          (end-rktio)
          (end-atomic)
          (raise-rktio-error who r "process creation failed"))

        (define in (let ([fd (rktio_process_result_stdout_fd r)])
                     (and fd (open-input-fd fd 'subprocess-stdout))))
        (define out (let ([fd (rktio_process_result_stdin_fd r)])
                      (and fd (open-output-fd fd 'subprocess-stdin #:is-terminal? (rktio_fd_is_terminal rktio fd)))))
        (define err (let ([fd (rktio_process_result_stderr_fd r)])
                      (and fd (open-input-fd fd 'subprocess-stderr))))
        (define sp (make-subprocess (rktio_process_result_process r)
                                    #f
                                    (eq? group 'new)))

        (register-subprocess-finalizer sp)
        (when cust-mode
          (let ([close (case cust-mode
                         [(kill) kill-subprocess]
                         [(interrupt) interrupt-subprocess]
                         [else (let ([sig (signal-spec->signal cust-mode)])
                                 (lambda (sp) (signal-subprocess sp sig)))])])
            (set-subprocess-cust-ref! sp (unsafe-custodian-register (current-custodian)
                                                                    sp
                                                                    ;; in atomic mode
                                                                    (lambda (sp) (rktioly (close sp)))
                                                                    #t
                                                                    #f))))

        (rktio_free r)

        (end-rktio)
        (end-atomic)
        (values sp in out err)))
    subprocess))

;; ----------------------------------------

(define/who (subprocess-wait sp)
  (check who subprocess? sp)
  (void (sync sp)))

;; ----------------------------------------

(define/who (subprocess-status sp)
  (check who subprocess? sp)
  (start-atomic) ; because `no-custodian!`
  (start-rktio)
  (define r (rktio_process_status rktio (subprocess-process sp)))
  (cond
    [(rktio-error? r)
     (end-rktio)
     (end-atomic)
     (raise-rktio-error who r "status access failed")]
    [(rktio_status_running r)
     (rktio_free r)
     (end-rktio)
     (end-atomic)
     'running]
    [else
     (no-custodian! sp)
     (define v (rktio_status_result r))
     (rktio_free r)
     (end-rktio)
     (end-atomic)
     v]))
  
(define/who (subprocess-pid sp)
  (check who subprocess? sp)
  (rktioly
   (rktio_process_pid rktio (subprocess-process sp))))

(define/who (subprocess-group? sp)
  (check who subprocess? sp)
  (subprocess-is-group? sp))

;; ----------------------------------------

;; in rktio mode
(define (kill-subprocess sp)
  (define p (subprocess-process sp))
  (and p
       (rktio_process_kill rktio p)))

;; in rktio mode
(define (interrupt-subprocess sp)
  (define p (subprocess-process sp))
  (and p
       (rktio_process_interrupt rktio p)))

;; in rktio mode
(define (signal-subprocess sp sig)
  (define p (subprocess-process sp))
  (and p
       (rktio_process_signal rktio p sig)))

;; Maps a portable signal symbol or positive signal number to the
;; `rktio_process_signal` encoding, returning #f for anything else
(define (signal-spec->signal spec)
  (case spec
    [(hang-up) RKTIO_SIGNAL_HANGUP]
    [(interrupt) RKTIO_SIGNAL_INTERRUPT]
    [(quit) RKTIO_SIGNAL_QUIT]
    [(kill) RKTIO_SIGNAL_KILL]
    [(terminate) RKTIO_SIGNAL_TERMINATE]
    [else (and (exact-integer? spec)
               (<= 1 spec 255)
               spec)]))

(define signal-spec-contract
  "(or/c 'kill 'interrupt 'terminate 'hang-up 'quit (integer-in 1 255))")

;; A specifier of the right form can still name a signal that this
;; platform cannot send, such as a number at or above the OS's signal
;; count, or `'quit` on Windows
(define (check-signal-supported who spec sig)
  (unless (rktio_process_signal_supported rktio sig)
    (raise (exn:fail:unsupported
            (error-message->string
             who
             (string-append "signal not supported on this platform\n"
                            "  signal: " (error-value->string spec)))
            (current-continuation-marks)))))

;; As in Racket v9.3 and earlier: any true value kills
(define/who (subprocess-kill sp force?)
  (check who subprocess? sp)
  (define r (rktioly (if force?
                         (kill-subprocess sp)
                         (interrupt-subprocess sp))))
  (when (rktio-error? r)
    (raise-rktio-error who r "operation failed")))

(define/who (subprocess-signal sp spec)
  (check who subprocess? sp)
  (define sig (signal-spec->signal spec))
  (unless sig
    (raise-argument-error who signal-spec-contract spec))
  (check-signal-supported who spec sig)
  (define r (rktioly (signal-subprocess sp sig)))
  (when (rktio-error? r)
    (raise-rktio-error who r "operation failed")))

;; ----------------------------------------

;; in atomic mode
(define (no-custodian! sp)
  (when (subprocess-cust-ref sp)
    (unsafe-custodian-unregister sp (subprocess-cust-ref sp))
    (set-subprocess-cust-ref! sp #f)))

(define-place-local subprocess-will-executor (make-will-executor))

(define (subprocess-init!)
  (set! subprocess-will-executor (make-will-executor)))
(module+ init (provide subprocess-init!))

(define (register-subprocess-finalizer sp)
  (will-register subprocess-will-executor
                 sp
                 (lambda (sp)
                   (when (subprocess-process sp)
                     (rktioly (rktio_process_forget rktio (subprocess-process sp)))
                     (set-subprocess-process! sp #f))
                   (no-custodian! sp)
                   #t)))

(define (poll-subprocess-finalizations)
  (when (will-try-execute subprocess-will-executor)
    (poll-subprocess-finalizations)))

;; ----------------------------------------

(define/who current-subprocess-custodian-mode
  (make-parameter #f (lambda (v)
                       (define sig (and v (signal-spec->signal v)))
                       (unless (or (not v) sig)
                         (raise-argument-error
                          who
                          "(or/c #f 'kill 'interrupt 'terminate 'hang-up 'quit (integer-in 1 255))"
                          v))
                       (when sig
                         (check-signal-supported who v sig))
                       v)
                  'current-subprocess-custodian-mode))

(define subprocess-group-enabled
  (make-parameter #f (lambda (v) (and v #t)) 'subprocess-group-enabled))

(define/who current-subprocess-keep-file-descriptors
  (make-parameter 'inherited
                  (lambda (v)
                    (unless (or (null? v) (eq? v 'all) (eq? v 'inherited))
                      (raise-argument-error who "(or/c '() 'uninherited 'all)" v))
                    v)
                  'current-subprocess-keep-file-descriptors))

(define (reset-signals->flags l)
  (for/fold ([flags 0]) ([s (in-list l)])
    (bitwise-ior flags
                 (case s
                   [(interrupt) RKTIO_PROCESS_RESET_SIGINT]
                   [(quit) RKTIO_PROCESS_RESET_SIGQUIT]
                   [else RKTIO_PROCESS_RESET_SIGHUP]))))

(define/who current-subprocess-reset-signals
  (make-parameter '()
                  (lambda (v)
                    (unless (and (list? v)
                                 (andmap (lambda (s) (memq s '(interrupt quit hang-up))) v))
                      (raise-argument-error who "(listof (or/c 'interrupt 'quit 'hang-up))" v))
                    v)
                  'current-subprocess-reset-signals))

;; How long `subprocess` waits for a new process in a group or with
;; reset signal dispositions to report that it is set up; rktio takes
;; the limit from its caller on each call, so the default is here
(define/who current-subprocess-handshake-timeout
  (make-parameter 1.0
                  (lambda (v)
                    (unless (or (not v)
                                (and (real? v) (>= v 0)))
                      (raise-argument-error who "(or/c #f (>=/c 0))" v))
                    v)
                  'current-subprocess-handshake-timeout))

;; Converts to rktio's representation: milliseconds as a C `int`,
;; where a negative value means no limit
(define (handshake-timeout->msec v)
  (cond
    [(not v) -1]
    [(v . >= . 2147483.0) 2147483647]
    [else (inexact->exact (ceiling (* v 1000)))]))

;; ----------------------------------------

(define/who (shell-execute verb target parameters dir show-mode)
  (check who string? #:or-false verb)
  (check who string? target)
  (check who string? parameters)
  (check who path-string? dir)
  (define show_mode
    (case show-mode
      [(sw_hide SW_HIDE) RKTIO_SW_HIDE]
      [(sw_maximize SW_MAXIMIZE) RKTIO_SW_MAXIMIZE]
      [(sw_minimize SW_MINIMIZE) RKTIO_SW_MINIMIZE]
      [(sw_restore SW_RESTORE) RKTIO_SW_RESTORE]
      [(sw_show SW_SHOW) RKTIO_SW_SHOW]
      [(sw_showdefault SW_SHOWDEFAULT) RKTIO_SW_SHOWDEFAULT]
      [(sw_showmaximized SW_SHOWMAXIMIZED) RKTIO_SW_SHOWMAXIMIZED]
      [(sw_showminimized SW_SHOWMINIMIZED) RKTIO_SW_SHOWMINIMIZED]
      [(sw_showminnoactive SW_SHOWMINNOACTIVE) RKTIO_SW_SHOWMINNOACTIVE]
      [(sw_showna SW_SHOWNA) RKTIO_SW_SHOWNA]
      [(sw_shownoactivate SW_SHOWNOACTIVATE) RKTIO_SW_SHOWNOACTIVATE]
      [(sw_shownormal SW_SHOWNORMAL) RKTIO_SW_SHOWNORMAL]
      [else (raise-argument-error who "(or/c 'sw_hide ....)" show-mode)]))
  ;; Let `rktio_shell_execute` handle its own atomicity. That's because
  ;; it can yield to Windows events, and events need to be handled by callbacks
  ;; starting from a mode that's like a Racket foreign call.
  (define verb-bytes (and verb (string->bytes/utf-8 verb)))
  (define target-bytes (string->bytes/utf-8 target))
  (define param-bytes (string->bytes/utf-8 parameters))
  (define host-dir-path (->host (->path dir) who '(exists)))
  (define r (rktioly
             (rktio_shell_execute rktio
                                  verb-bytes
                                  target-bytes
                                  param-bytes
                                  host-dir-path
                                  show_mode)))
  (when (rktio-error? r) (raise-rktio-error who r "failed"))
  #f)

;; ----------------------------------------

(void
 (set-get-subprocesses-time!
  (lambda ()
    (rktioly
     (rktio_get_process_children_milliseconds rktio)))))
