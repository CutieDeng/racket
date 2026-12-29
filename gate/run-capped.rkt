#lang racket/base
;; run-capped.rkt: run a command with a time limit and a memory limit, and
;; leave no process of it running afterwards.
;;
;;   racket gate/run-capped.rkt [option ...] -- <program> <arg> ...
;;   racket gate/run-capped.rkt --reap-stale
;;
;; Options:
;;   --timeout <secs>    stop the command after this long (default 3600)
;;   --mem-gb <n>        stop it when its process group uses more (default 8,
;;                       or MEM_LIMIT_GB)
;;   --diag <file>       where to write diagnostics (default: standard error)
;;   --state-dir <dir>   where runs list the processes they follow (default:
;;                       the "run-capped" directory under the user's cache
;;                       directory)
;;
;; The command runs in its own process group, with the standard ports of
;; this process. Its descendants are followed as the gate follows a test (see
;; "procs.rkt"), also when they leave the group, as script(1) children do.
;; When the time or memory limit is reached, the running processes are
;; described (ps line, working directory, stack samples) and the group is
;; killed. When the command ends, followed processes that still run are
;; described and stopped with SIGTERM, then SIGKILL. If this program is
;; interrupted (SIGINT, SIGTERM, SIGHUP), it stops the command's processes
;; first. As with timeout(1) without --foreground, a command that reads
;; from the terminal is stopped (SIGTTIN), since its group is not the
;; terminal's foreground group; give it other input.
;;
;; Each run first stops the processes left by earlier runs whose
;; run-capped process is gone (for example, killed with SIGKILL);
;; `--reap-stale` does only that.
;;
;; Exit status: the command's, except 124 when the time limit was reached,
;; 125 when the memory limit was reached, 123 when the command exited with 0
;; but left processes running, 130, 143 or 129 when this program got
;; SIGINT, SIGTERM or SIGHUP, and 70 when following the processes failed (the
;; command's group is killed, and the next run stops what it left).
(require racket/cmdline racket/port racket/file
         "memcap.rkt" "procs.rkt")

(define timeout-secs 3600)
(define limit-kb mem-limit-kb)
(define diag-file #f)
(define state-dir (build-path (find-system-path 'cache-dir) "run-capped"))
(define reap-only? #f)

(define (positive-number flag s)
  (define n (string->number s))
  (unless (and (real? n) (positive? n))
    (eprintf "run-capped: ~a needs a positive number, given ~s\n" flag s)
    (exit 2))
  n)

(define command
  (command-line
   #:once-each
   [("--timeout") secs "Time limit in seconds" (set! timeout-secs (positive-number "--timeout" secs))]
   [("--mem-gb") gb "Memory limit of the process group in GiB" (set! limit-kb (* (positive-number "--mem-gb" gb) 1024 1024))]
   [("--diag") file "File for diagnostics" (set! diag-file file)]
   [("--state-dir") dir "Directory for the lists of followed processes" (set! state-dir (path->complete-path dir))]
   [("--reap-stale") "Only stop processes left by earlier runs" (set! reap-only? #t)]
   #:args cmd
   cmd))

(define diag (if diag-file (open-output-file diag-file #:exists 'append) (current-error-port)))

(make-directory* state-dir)
(let ([stale (stale-registry-leftovers state-dir "run-")])
  (unless (null? stale)
    (describe-processes stale diag #:why "run-capped: left running by an earlier run")
    (fprintf diag "run-capped: stopped ~a; still running after SIGKILL: ~a\n"
             (map proc-pid stale) (stop-processes! stale))))

(when reap-only? (exit 0))
(when (null? command)
  (eprintf "run-capped: no command; usage: racket run-capped.rkt [option ...] -- <program> <arg> ...\n")
  (exit 2))

(define program
  (let ([p (car command)])
    (or (if (regexp-match? #rx"/" p) (and (file-exists? p) p) (find-executable-path p))
        (begin (eprintf "run-capped: program not found: ~a\n" p) (exit 2)))))

(define registry-file* (registry-file state-dir "run-"))

(define (file-port-or-false p) (and (file-stream-port? p) p))

(define-values (proc out in err) (values #f #f #f #f))
(define tracker
 (with-handlers ([exn:fail?
                  (lambda (e)
                    ;; the command may have started; it is still the leader of
                    ;; its group, so `subprocess-kill` reaches the group
                    (fprintf diag "run-capped: following the processes failed: ~a\n" (exn-message e))
                    (when proc (subprocess-kill proc #t))
                    (flush-output diag)
                    (exit 70))])
  (make-tracker
   (lambda (tag)
     (define env (environment-variables-copy (current-environment-variables)))
     (environment-variables-set! env (string->bytes/utf-8 tag-variable) (string->bytes/utf-8 tag))
     (set!-values (proc out in err)
                  (parameterize ([subprocess-group-enabled #t] [current-environment-variables env])
                    (apply subprocess
                           (file-port-or-false (current-output-port))
                           (file-port-or-false (current-input-port))
                           (file-port-or-false (current-error-port))
                           program (cdr command))))
     (subprocess-pid proc))
   #:registry registry-file*)))
;; ports that are not file-stream ports are copied
(define copiers
  (filter values
          (list (and out (thread (lambda () (copy-port out (current-output-port)))))
                (and err (thread (lambda () (copy-port err (current-error-port)))))
                (and in (thread (lambda () (copy-port (current-input-port) in) (close-output-port in)))))))


(define (stop-leftovers! why)
  (define left (tracker-leftovers tracker))
  (unless (null? left)
    (describe-processes left diag #:why why)
    (fprintf diag "run-capped: stopped ~a; still running after SIGKILL: ~a\n"
             (map proc-pid left) (stop-processes! left)))
  left)

(define (finish status #:keep-registry? [keep-registry? #f])
  ;; copying ends at end-of-file; give it a moment, then stop it before
  ;; `exit` closes the ports under it
  (for ([t (in-list copiers)]) (sync/timeout 5 t) (kill-thread t))
  (when (and (not keep-registry?) (file-exists? registry-file*)) (delete-file registry-file*))
  (flush-output diag)
  (exit status))

;; when following the processes fails, they are killed, and the registry is
;; kept so that the next run stops any that survive
(define (follow-failed e)
  (fprintf diag "run-capped: following the processes failed: ~a\n" (exn-message e))
  (fprintf diag "run-capped: killed; still running: ~a\n" (tracker-kill! tracker)))

(with-handlers ([exn:fail?
                 (lambda (e)
                   (follow-failed e)
                   (finish 70 #:keep-registry? #t))]
                [exn:break?
                 (lambda (e)
                   ;; this handler runs outside the `with-handlers`, so it
                   ;; catches its own errors
                   (with-handlers ([exn:fail? void])
                     (describe-processes (tracker-running tracker) diag #:why "run-capped: interrupted"))
                   (subprocess-kill proc #t)
                   (define stopped?
                     (with-handlers ([exn:fail? (lambda (e) (follow-failed e) #f)])
                       (stop-leftovers! "run-capped: interrupted, still running")
                       #t))
                   (finish (cond [(exn:break:terminate? e) 143]
                                 [(exn:break:hang-up? e) 129]
                                 [else 130])
                           #:keep-registry? (not stopped?)))])
  (define-values (outcome peak-kb)
    (wait/cap proc timeout-secs limit-kb
              #:tick (lambda (snap) (tracker-tick! tracker snap))
              #:before-kill (lambda (why)
                              (define running (tracker-running tracker))
                              (pause-processes! running)
                              (describe-processes running diag
                                                  #:why (format "run-capped: ~a, before the kill" why)))))
  (define left (stop-leftovers! "run-capped: left running after the command"))
  (define status (subprocess-status proc))
  (case outcome
    [(timeout)
     (fprintf diag "run-capped: time limit of ~a s reached\n" timeout-secs)
     (finish 124)]
    [(memlimit)
     (fprintf diag "run-capped: memory limit of ~a KiB reached\n" limit-kb)
     (finish 125)]
    [else
     (finish (if (and (eqv? status 0) (pair? left)) 123 status))]))
