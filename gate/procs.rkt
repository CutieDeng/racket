#lang racket/base
;; procs.rkt: find, describe and stop the processes that a test leaves behind.
;;
;; A test may start processes that outlive it: a child that the test does not
;; wait for, or one that leaves the test's process group, as script(1) does
;; when it starts a command on a new pty. Such a process can keep running,
;; and spinning, for days after the test is over.
;;
;; A tracker follows the descendants of one subprocess. `tracker-tick!` takes a
;; snapshot of all processes and adds every process that descends from one
;; already followed, or that is in the subprocess's process group. The
;; snapshot is taken inside this process (libproc on macOS, /proc on Linux),
;; in about a millisecond, so callers tick often (`tick-interval`).
;;
;; How descent is seen:
;;  - macOS: every process has a 64-bit unique id that is never reused, and
;;    records the unique id of the process that started it; that record stays
;;    when the process is orphaned and reparented. A process is followed when
;;    its starter was followed. Missed: a process whose starter itself
;;    started and ended between two ticks.
;;  - Linux: a process is known by its pid and start time, and followed when
;;    its current parent is followed; reparenting loses that, so the tracker
;;    also gives its subprocess an environment variable (`tag-variable`,
;;    inherited by every descendant that does not clear its environment) and,
;;    when asked for leftovers, adds the processes that carry it.
;;
;; When the subprocess is done, `tracker-leftovers` are the followed processes
;; that are still running. `describe-processes` writes what is known about
;; them (ps line, working directory, stack samples) and `stop-processes!`
;; sends SIGTERM and then SIGKILL.
;;
;; The followed processes are also written to a registry file as they are
;; found, so that a later run can stop the leftovers of a run that was itself
;; killed before it could clean up (`stale-registry-leftovers`).
(require ffi/unsafe racket/port racket/string racket/list racket/file racket/math racket/path)
(provide snapshot snapshot-group-pids
         tick-interval tag-variable
         make-tracker tracker-tick! tracker-leftovers tracker-running tracker-kill!
         describe-processes
         stop-processes! pause-processes!
         stale-registry-leftovers registry-file
         proc-pid)

(define macos? (eq? (system-type 'os) 'macosx))
(define linux? (eq? (system-type 'os*) 'linux))

;; seconds between tracker ticks
(define tick-interval 0.1)
(define tag-variable "GATE_PROC_TAG")

;; a process: pid, parent pid, process group, an identity that is not reused
;; while the machine runs, the identity of the process that started it
;; (macOS) or #f, and the boot time, so that an identity from an earlier boot
;; does not match. Zombies are left out of snapshots.
(struct proc (pid ppid pgid id starter boot) #:prefab)

;; ----------------------------------------
;; Snapshots

(define proc_pidinfo
  (and macos? (get-ffi-obj "proc_pidinfo" #f (_fun _int _int _uint64 _pointer _int -> _int) (lambda () #f))))
(define proc_listallpids
  (and macos? (get-ffi-obj "proc_listallpids" #f (_fun _pointer _int -> _int) (lambda () #f))))
(define PROC_PIDTBSDINFO 3)              ; struct proc_bsdinfo, 136 bytes
(define PROC_PIDUNIQIDENTIFIERINFO 17)   ; struct proc_uniqidentifierinfo, 56 bytes

;; seconds since the epoch when the machine booted, or 0 if not known
(define boot-time-cache #f)
(define (boot-time)
  (unless boot-time-cache (set! boot-time-cache (compute-boot-time)))
  boot-time-cache)
(define (compute-boot-time)
  (cond
    [macos?
     (define m (regexp-match #rx"sec = ([0-9]+)" (output-of* 10 "sysctl" "-n" "kern.boottime")))
     (if m (string->number (cadr m)) 0)]
    [linux?
     (with-handlers ([exn:fail? (lambda (e) 0)])
       (define m (regexp-match #rx"(?m:^btime ([0-9]+))" (file->string "/proc/stat")))
       (if m (string->number (cadr m)) 0))]
    [else 0]))

;; PROC_PIDUNIQIDENTIFIERINFO is not in the public headers; its layout, from
;; xnu's sys/proc_info.h: uint8_t p_uuid[16]; uint64_t p_uniqueid;
;; uint64_t p_puniqueid (the starter's p_uniqueid, kept when the process is
;; reparented); ... -- checked against children of known processes
(define (macos-proc pid buf)
  (and (= 136 (proc_pidinfo pid PROC_PIDTBSDINFO 0 buf 136))
       (let ([ppid (ptr-ref buf _uint32 'abs 16)]     ; pbi_ppid
             [pgid (ptr-ref buf _uint32 'abs 100)])   ; pbi_pgid
         (and (= 56 (proc_pidinfo pid PROC_PIDUNIQIDENTIFIERINFO 0 buf 56))
              (proc pid ppid pgid
                    (ptr-ref buf _uint64 'abs 16)       ; p_uniqueid
                    (ptr-ref buf _uint64 'abs 24)       ; p_puniqueid
                    (boot-time))))))

(define (macos-snapshot)
  (define n (proc_listallpids #f 0))
  (define size (* 4 (+ n 256)))
  (define pids (malloc size 'raw))
  (define buf (malloc 136 'raw))
  (define m (proc_listallpids pids size))
  (begin0
    (for*/hash ([i (in-range (max m 0))]
                [p (in-value (macos-proc (ptr-ref pids _int i) buf))]
                #:when p)
      (values (proc-pid p) p))
    (free pids)
    (free buf)))

;; /proc/<pid>/stat: pid (comm) state ppid pgrp ...; field 22 is the start time
(define (linux-proc pid)
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (define s (file->string (format "/proc/~a/stat" pid)))
    (define close (let loop ([i (sub1 (string-length s))])
                    (if (char=? (string-ref s i) #\)) i (loop (sub1 i)))))
    ;; fields from 3 (state) on
    (define rest (string-split (substring s (add1 close))))
    (and (not (member (car rest) '("Z" "X")))
         (proc pid (string->number (list-ref rest 1)) (string->number (list-ref rest 2))
               (cons pid (string->number (list-ref rest 19)))
               #f
               (boot-time)))))

(define (proc-dir-pids)
  (for*/list ([d (in-list (directory-list "/proc"))]
              [pid (in-value (string->number (path->string d)))]
              #:when (exact-nonnegative-integer? pid))
    pid))

(define (linux-snapshot)
  (for*/hash ([pid (in-list (proc-dir-pids))]
              [p (in-value (linux-proc pid))]
              #:when p)
    (values pid p)))

(define (ps-snapshot)
  (for*/hash ([l (in-list (string-split (output-of 20 "ps" "-A" "-o" "pid=,ppid=,pgid=,lstart=") "\n"))]
              [ws (in-value (string-split l))]
              #:when (and (>= (length ws) 4) (string->number (first ws))))
    (define pid (string->number (first ws)))
    (values pid (proc pid (string->number (second ws)) (string->number (third ws))
                      (cons pid (string-join (cdddr ws) " ")) #f (boot-time)))))

;; pid -> proc for every process
(define (snapshot)
  (cond
    [(and proc_pidinfo proc_listallpids) (macos-snapshot)]
    [linux? (linux-snapshot)]
    [else (ps-snapshot)]))

(define (snapshot-group-pids snap pgid)
  (for/list ([(pid p) (in-hash snap)] #:when (eqv? (proc-pgid p) pgid)) pid))

(define (same-process? snap p)
  (define q (hash-ref snap (proc-pid p) #f))
  (and q (equal? (proc-id q) (proc-id p)) (equal? (proc-boot q) (proc-boot p))))

;; ----------------------------------------
;; Trackers

;; known: id -> proc
(struct tracker (root tag [known #:mutable] registry))

(define getpid* (get-ffi-obj "getpid" #f (_fun -> _int)))
(define tag-counter 0)
(define tag-lock (make-semaphore 1))
(define (new-tag)
  (call-with-semaphore tag-lock
    (lambda ()
      (set! tag-counter (add1 tag-counter))
      (format "~a.~a.~a" (getpid*) (current-milliseconds) tag-counter))))

;; `start` gets a value for `tag-variable` to put in the environment of the
;; subprocess that it starts, and returns the subprocess's pid. -> tracker.
;; registry: a file to append followed processes to, or #f
(define (make-tracker start #:registry [registry #f])
  (define tag (new-tag))
  (define root (start tag))
  (define snap (snapshot))
  (define r (hash-ref snap root #f))
  (define t (tracker root tag (hash) registry))
  (tracker-tick! t snap #:seed r)
  t)

(define registry-lock (make-semaphore 1))

;; seed: a process to follow in addition (the root, on the first tick)
(define (tracker-tick! t [snap (snapshot)] #:seed [seed #f])
  (define root-pgid (tracker-root t))
  (define known
    (let loop ([known (if seed (hash-set (tracker-known t) (proc-id seed) seed) (tracker-known t))])
      (define more
        (for/hash ([(pid p) (in-hash snap)]
                   #:unless (hash-ref known (proc-id p) #f)
                   #:when (or (and (proc-starter p) (hash-ref known (proc-starter p) #f))
                              (let ([parent (hash-ref snap (proc-ppid p) #f)])
                                (and parent (hash-ref known (proc-id parent) #f)))
                              (eqv? (proc-pgid p) root-pgid)))
          (values (proc-id p) p)))
      (if (zero? (hash-count more))
          known
          (loop (for/fold ([k known]) ([(id p) (in-hash more)]) (hash-set k id p))))))
  (when (tracker-registry t)
    (define new (for/list ([(id p) (in-hash known)] #:unless (hash-ref (tracker-known t) id #f)) p))
    (unless (null? new)
      (call-with-semaphore registry-lock
        (lambda ()
          (with-output-to-file (tracker-registry t) #:exists 'append
            (lambda () (for ([p (in-list new)]) (write p) (newline))))))))
  (set-tracker-known! t known))

;; Linux: processes that carry the tracker's tag
(define (tagged-pids t)
  (cond
    [linux?
     ;; environ is NAME=value entries, each ended by a NUL byte
     (define entry (string->bytes/utf-8 (format "~a=~a" tag-variable (tracker-tag t))))
     (for/list ([pid (in-list (proc-dir-pids))]
                #:when (with-handlers ([exn:fail? (lambda (e) #f)])
                         (member entry (regexp-split #rx#"\0" (file->bytes (format "/proc/~a/environ" pid))))))
       pid)]
    [else '()]))

;; Linux: running processes that carry the tag, as procs
(define (tagged-procs t snap)
  (for*/list ([pid (in-list (tagged-pids t))]
              [p (in-value (hash-ref snap pid #f))]
              #:when p)
    p))

;; followed processes that are running, the root included, as procs; a
;; process found by its tag is followed (and registered) from then on
(define (tracker-running t [snap (snapshot)])
  (tracker-tick! t snap)
  (for ([p (in-list (tagged-procs t snap))]
        #:unless (hash-ref (tracker-known t) (proc-id p) #f))
    (tracker-tick! t snap #:seed p))
  (define followed
    (for/list ([(id p) (in-hash (tracker-known t))] #:when (same-process? snap p)) p))
  (sort followed < #:key proc-pid))

;; For when following the processes failed: sends SIGKILL to the root's
;; process group, while a followed process is still in it, and to every
;; followed or tagged process that is still running. Never raises.
;; -> pids still running
(define (tracker-kill! t)
  (define (try thunk default)
    (with-handlers ([exn:fail? (lambda (e) default)]) (thunk)))
  (define snap (try snapshot #f))
  (define ps (append (hash-values (tracker-known t))
                     (if snap (try (lambda () (tagged-procs t snap)) '()) '())))
  (define pgid (tracker-root t))
  (define own-pgid (and snap (let ([me (hash-ref snap (getpid*) #f)]) (and me (proc-pgid me)))))
  (when (and snap (> pgid 1) own-pgid (not (= pgid own-pgid))
             (for/or ([p (in-list ps)])
               (and (same-process? snap p)
                    (eqv? pgid (proc-pgid (hash-ref snap (proc-pid p)))))))
    (try (lambda () (kill-fn (- pgid) SIGKILL)) (void)))
  (try (lambda () (signal-procs! ps SIGKILL)) (void))
  (sleep 0.2)
  (try (lambda () (map proc-pid (running ps))) '()))

;; followed processes other than the root that are still running, as procs.
;; A process that is about to exit when the root is done (signalled, say)
;; is given `settle` seconds before it counts.
(define (tracker-leftovers t #:settle [settle 0.5])
  (define (now) (filter (lambda (p) (not (= (proc-pid p) (tracker-root t)))) (tracker-running t)))
  (define first (now))
  (cond
    [(null? first) '()]
    [else (sleep settle) (now)]))

;; Registry files are named <prefix><host>-<owner pid>.rktd, one per run,
;; and list the processes that the run followed (`registry-file`). For each
;; such file of this host in `dir` whose owner is no longer running, -> the
;; listed processes that still run, as procs; the file is removed. Files of
;; running owners are left alone, so two runs in one tree do not stop each
;; other's processes; files of other hosts are left alone.
(define host-cache #f)
(define (host)
  (unless host-cache
    (set! host-cache (regexp-replace* #rx"[^A-Za-z0-9_.]" (output-of* 10 "hostname") "")))
  host-cache)
(define (registry-file dir prefix)
  (build-path dir (format "~a~a-~a.rktd" prefix (host) (getpid*))))
(define (stale-registry-leftovers dir prefix)
  (define snap (snapshot))
  (define rx (regexp (string-append "^" (regexp-quote prefix) (regexp-quote (host)) "-([0-9]+)[.]rktd$")))
  (define found
    (append*
     (for*/list ([f (in-list (if (directory-exists? dir) (directory-list dir #:build? #t) '()))]
                 [m (in-value (regexp-match rx (path->string (file-name-from-path f))))]
                 #:when m)
       (define owner (string->number (cadr m)))
       (cond
         [(hash-ref snap owner #f) '()]
         [else
          (define ps (with-handlers ([exn:fail? (lambda (e) '())])
                       (call-with-input-file f
                         (lambda (in) (for/list ([v (in-port read in)] #:when (proc? v)) v)))))
          (delete-file f)
          (for/list ([p (in-list ps)] #:when (same-process? snap p)) p)]))))
  (sort (remove-duplicates found (lambda (a b) (= (proc-pid a) (proc-pid b)))) < #:key proc-pid))

;; ----------------------------------------
;; Describing and stopping

;; run a program with a time limit; -> output string, or "" if it fails or
;; takes longer than `secs`
(define (output-of secs exe . args) (apply output-of* secs exe args))
(define (output-of* secs exe . args)
  (define path (if (path? exe) exe (find-executable-path exe)))
  (cond
    [(not path) ""]
    [else
     (define-values (p out in err) (apply subprocess #f #f #f path args))
     (close-output-port in)
     (define text (box ""))
     (define reader (thread (lambda () (set-box! text (port->string out)))))
     (define drain (thread (lambda () (copy-port err (open-output-nowhere)))))
     (unless (sync/timeout secs p)
       (subprocess-kill p #t))
     (sync/timeout 2 reader)
     (kill-thread reader) (kill-thread drain)
     (close-input-port out) (close-input-port err)
     (unbox text)]))

(define (cwd-of pid)
  (if macos?
      (let ([m (regexp-match #rx"(?m:^n(.*)$)" (output-of 10 "lsof" "-a" "-p" (number->string pid) "-d" "cwd" "-Fn"))])
        (if m (cadr m) "?"))
      (with-handlers ([exn:fail? (lambda (e) "?")])
        (path->string (resolve-path (format "/proc/~a/cwd" pid))))))

(define (take-up-to l n) (if (> (length l) n) (take l n) l))

;; the first lines of a stack sample of every thread, or "" if no tool is there
(define (stack-of pid)
  (cond
    [macos?
     (define f (make-temporary-file "procs-sample-~a.txt"))
     (output-of 20 "sample" (number->string pid) "1" "-mayDie" "-file" (path->string f))
     (define text (if (file-exists? f) (file->string f) ""))
     (when (file-exists? f) (delete-file f))
     (define m (regexp-match #rx"Call graph:.*?(?=\nTotal number|$)" text))
     (if m (string-join (take-up-to (string-split (car m) "\n") 60) "\n") "")]
    [(find-executable-path "gdb")
     (output-of 30 "gdb" "-batch" "-p" (number->string pid) "-ex" "thread apply all bt 30")]
    [else
     (with-handlers ([exn:fail? (lambda (e) "")])
       (string-append "wchan: " (file->string (format "/proc/~a/wchan" pid))))]))

;; write a description of each process (a proc or a pid) to `o`
(define (describe-processes ps o #:why why)
  (define pids (for/list ([p (in-list ps)]) (if (proc? p) (proc-pid p) p)))
  (unless (null? pids)
    (fprintf o "\n==== ~a: ~a process~a ====\n" why (length pids) (if (= 1 (length pids)) "" "es"))
    (for ([pid (in-list pids)])
      (fprintf o "\n-- pid ~a\n" pid)
      (write-string (output-of 10 "ps" "-o" "pid,ppid,pgid,stat,pcpu,etime,tty,command" "-ww" "-p" (number->string pid)) o)
      (fprintf o "cwd: ~a\n" (cwd-of pid))
      (define st (stack-of pid))
      (unless (equal? st "")
        (fprintf o "stack:\n~a\n" st)))))

(define kill-fn (get-ffi-obj "kill" #f (_fun _int _int -> _int)))
(define SIGKILL 9)
(define SIGTERM 15)
(define SIGSTOP* (if macos? 17 19))
(define SIGCONT* (if macos? 19 18))

;; send `sig` to each proc that is still that same process, never to pid 1
;; or lower or to this process; the check is made right before each signal
(define (signal-procs! ps sig)
  (define snap (snapshot))
  (for ([p (in-list ps)]
        #:when (and (> (proc-pid p) 1) (not (= (proc-pid p) (getpid*)))
                    (same-process? snap p)))
    (kill-fn (proc-pid p) sig)))

(define (running ps)
  (define snap (snapshot))
  (filter (lambda (p) (same-process? snap p)) ps))

;; stop the processes in place (SIGSTOP), so that they can be described
;; without going on, for example allocating past a memory limit
(define (pause-processes! ps) (signal-procs! ps SIGSTOP*))

;; SIGTERM (and SIGCONT, in case they were paused), up to `grace` seconds to
;; exit, then SIGKILL; -> pids that were still running after SIGKILL.
;; Zombies are not in snapshots, so they count as gone.
(define (stop-processes! ps #:grace [grace 2])
  (signal-procs! ps SIGTERM)
  (signal-procs! ps SIGCONT*)
  (let loop ([n (exact-ceiling (* 10 grace))])
    (when (and (positive? n) (pair? (running ps)))
      (sleep 0.1)
      (loop (sub1 n))))
  (signal-procs! (running ps) SIGKILL)
  (sleep 0.2)
  (map proc-pid (running ps)))
