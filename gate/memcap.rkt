#lang racket/base
;; memcap.rkt: wait for a subprocess (started with subprocess-group-enabled #t)
;; while capping the memory of its whole process group.
;;
;; Memory per process:
;;   macOS: proc_pid_rusage phys_footprint (includes compressed pages; RSS does not)
;;   Linux: /proc/<pid>/status VmRSS + VmSwap
;; Limit: env MEM_LIMIT_GB (default 8). Sampling every 1 s.
(require ffi/unsafe racket/port racket/string racket/list racket/system racket/file)
(require "procs.rkt")
(provide wait/cap mem-limit-kb group-footprint-kb footprint-kb)

(define mem-limit-kb
  (* 1024 1024 (string->number (or (getenv "MEM_LIMIT_GB") "8"))))

(define macos? (eq? (system-type 'os) 'macosx))

;; int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer); flavor 0 = RUSAGE_INFO_V0
;; rusage_info_v0: uuid[16], then uint64 fields; ri_phys_footprint is the 8th (offset 16+7*8)
(define proc_pid_rusage
  (and macos? (get-ffi-obj "proc_pid_rusage" #f (_fun _int _int _pointer -> _int) (lambda () #f))))

;; Each call has its own buffer: several threads sample at once (the gate's
;; `raco test` workers), and a buffer shared by them could be filled for
;; another pid between the call and the read.
(define (footprint-kb pid)
  (cond
    [macos?
     (define buf (malloc 256 'atomic-interior))
     (if (and proc_pid_rusage (zero? (proc_pid_rusage pid 0 buf)))
         (quotient (ptr-ref buf _uint64 'abs 72) 1024)
         0)]
    [else
     (with-handlers ([exn:fail? (lambda (e) 0)])
       (for/sum ([l (file->lines (format "/proc/~a/status" pid))])
         (define m (regexp-match #rx"^(VmRSS|VmSwap):[ \t]+([0-9]+) kB" l))
         (if m (string->number (caddr m)) 0)))]))

;; pids whose process group is pgid
(define (group-pids pgid)
  (define out
    (with-output-to-string
      (lambda ()
        (parameterize ([current-error-port (open-output-nowhere)])
          (system* (find-executable-path "ps") "-A" "-o" "pid=,pgid=")))))
  (for*/list ([l (string-split out "\n")]
              [ws (in-value (string-split l))]
              #:when (and (= (length ws) 2) (equal? (string->number (second ws)) pgid)))
    (string->number (first ws))))

(define (group-footprint-kb pgid)
  (for/sum ([pid (group-pids pgid)]) (footprint-kb pid)))

;; -> (values outcome peak-kb), outcome is 'done, 'timeout, or 'memlimit;
;; on 'timeout and 'memlimit the whole group has been killed. Every
;; `tick-interval` seconds `tick` gets a process snapshot (see "procs.rkt");
;; the memory is checked once a second. `before-kill` is called with the
;; outcome before the group is killed, while the processes can still be
;; examined. An exception in a hook is reported on the current error port
;; and does not keep the group from being killed.
(define (wait/cap p timeout-secs [limit-kb mem-limit-kb]
                  #:tick [tick0 void]
                  #:before-kill [before-kill0 void])
  (define ((guarded who f) . args)
    (with-handlers ([exn:fail? (lambda (e) (eprintf "wait/cap: ~a: ~a\n" who (exn-message e)))])
      (apply f args)))
  (define tick (guarded "tick" tick0))
  (define before-kill (guarded "before-kill" before-kill0))
  (define pgid (subprocess-pid p))
  (define deadline (+ (current-inexact-milliseconds) (* 1000 timeout-secs)))
  (define ticks-per-check (max 1 (inexact->exact (round (/ 1 tick-interval)))))
  (let loop ([peak 0] [n 1])
    (define done (sync/timeout tick-interval p))
    (cond
      [done (values 'done peak)]
      [else
       (define snap (snapshot))
       (tick snap)
       (cond
         [(< n ticks-per-check) (loop peak (add1 n))]
         [else
          (define kb (for/sum ([pid (in-list (snapshot-group-pids snap pgid))]) (footprint-kb pid)))
          (define pk (max peak kb))
          (define (stop outcome)
            (before-kill outcome)
            (subprocess-kill p #t) (sync p) (values outcome pk))
          (cond
            [(> kb limit-kb) (stop 'memlimit)]
            [(> (current-inexact-milliseconds) deadline) (stop 'timeout)]
            [else (loop pk 1)])])])))
