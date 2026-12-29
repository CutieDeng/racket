#lang racket/base
(require racket/private/place-local
         ffi/unsafe/atomic
         "../common/performance.rkt"
         "../eval/parameter.rkt")

;; Startup pack: one file that carries the compiled forms of the
;; modules that a default REPL loads, with an index from source paths
;; to those compiled forms. When the pack applies, `load/use-compiled`
;; and the load handler take a member's bytes from the pack instead of
;; opening and scanning the individual file; everything after the bytes
;; are in hand (submodule lookup, module cache, declaration) is
;; unchanged. Collection references resolve as without the pack. See
;; "repl-startup-pack-dev-2026-10-26.md".
;;
;; The pack applies only in the configuration it was built for:
;; default compiled-file roots and modes, the default load handler, and
;; the security guard that was current at startup. Otherwise every
;; lookup says "not here" and the original paths run. The compiled-file
;; roots, modes and timestamp check are checked again on every use of a
;; member, since a `parameterize` (errortrace, coverage tools) can
;; change them for a while.
;;
;; A member stands for what `choose-file-to-load` picks plus the bytes
;; of that compiled file, so every use of a member is checked against
;; its files:
;;  - the member's compiled file has the length recorded in the index
;;    and is no newer than the pack, so it was not rewritten after the
;;    pack was built (a packager that copies files with their times in
;;    seconds, or clamps all times to one value, keeps that order);
;;  - the source is there, or no ".ss" file stands in for a missing
;;    ".rkt" one; under `modify-seconds`, the compiled file is at least
;;    as new as the source in seconds -- as `choose-file-to-load`
;;    decides.
;; A member that fails a check is dropped from the index for the rest of
;; the process, and its loads take the original path. A rewrite that
;; keeps the length and lands within the pack's time-stamp resolution
;; is not detected.

(provide startup-pack-init!
         startup-pack-place-init!
         pack-enabled?
         pack-params-ok?
         pack-zo-for-source
         call-with-pack-member)

(define MAGIC #"RKTPK5\n")

(define-place-local pack-on? #f)
(define-place-local pack-port #f)
(define-place-local pack-file #f)     ; complete path that `pack-port` was opened with
(define-place-local pack-identity #f) ; `port-file-identity` of `pack-port`
(define-place-local pack-owner #f)  ; (cons thread released-semaphore) while a thread reads the pack port, or #f
(define-place-local pack-guard #f)
;; The index tables are immutable: an operation on a mutable `equal?`
;; table holds a lock that a thread can be swapped out with, and a
;; thread killed there would leave it held, blocking every later load in
;; the place. Dropping a member replaces a table.
(define-place-local pack-by-src #f)  ; source path bytes -> compiled path bytes
(define-place-local pack-by-zo #f)   ; compiled path bytes -> (vector offset length kind table-bytes parsed-table source-path-bytes)
(define-place-local pack-mtime-ns #f) ; the pack file's modification time
(define-place-local pack-roots #f)    ; `current-compiled-file-roots` at startup
(define-place-local pack-modes #f)    ; `use-compiled-file-paths` at startup

(define (startup-pack-place-init!)
  (set! pack-on? #f)
  (set! pack-port #f)
  (set! pack-file #f)
  (set! pack-identity #f)
  (set! pack-owner #f)
  (set! pack-guard #f)
  (set! pack-by-src #f)
  (set! pack-by-zo #f)
  (set! pack-mtime-ns #f)
  (set! pack-roots #f)
  (set! pack-modes #f))

(define (pack-enabled?)
  (and pack-on?
       (eq? pack-guard (current-security-guard))))

;; The parameters that `choose-file-to-load` consults, as at startup
(define (pack-params-ok?)
  (and (let ([r (current-compiled-file-roots)])
         (or (eq? r pack-roots) (equal? r pack-roots)))
       (let ([m (use-compiled-file-paths)])
         (or (eq? m pack-modes) (equal? m pack-modes)))
       (memq (use-compiled-file-check) '(modify-seconds exists))
       #t))

;; ----------------------------------------

(define (getenv-bytes name)
  (environment-variables-ref (current-environment-variables) name))

(define (default-pack-path share-dir)
  ;; the installation's share directory is supplied by the caller
  ;; (see `find-share-dir` in "../eval/collection.rkt")
  (and (path? share-dir)
       (complete-path? share-dir)
       (build-path share-dir "startup.pack")))

(define (modes-string)
  (format "~s" (map path->string (use-compiled-file-paths))))

(define (read-u32 in)
  (let ([bstr (read-bytes 4 in)])
    (and (bytes? bstr)
         (= 4 (bytes-length bstr))
         (integer-bytes->integer bstr #f #f))))

(define (read-u16 in)
  (let ([bstr (read-bytes 2 in)])
    (and (bytes? bstr)
         (= 2 (bytes-length bstr))
         (integer-bytes->integer bstr #f #f))))

(define (read-sexp in len)
  (let ([bstr (and len (read-bytes len in))])
    (and (bytes? bstr)
         (= len (bytes-length bstr))
         (read (open-input-bytes bstr)))))

(define (header-ref header key)
  (let loop ([l header])
    (cond
      [(or (null? l) (null? (cdr l))) #f]
      [(eq? (car l) key) (cadr l)]
      [else (loop (cddr l))])))

(define pack-debug? (and (getenv-bytes #"PLT_STARTUP_PACK_DEBUG") #t))
(define (pack-debug fmt . args)
  (when pack-debug?
    (let ([e (current-error-port)])
      (write-string (apply format fmt args) e)
      (newline e))))

(define stat-prompt-tag (make-continuation-prompt-tag 'stat))

;; -> hash from `file-or-directory-stat`, or #f if the file is gone or
;; cannot be inspected
(define (stat-or-false p)
  (call-with-continuation-prompt
   (lambda ()
     (call-with-exception-handler
      (lambda (exn)
        (abort-current-continuation
         stat-prompt-tag
         (if (exn:fail:filesystem? exn)
             (lambda () #f)
             (lambda () (raise exn)))))
      (lambda ()
        (file-or-directory-stat p))))
   stat-prompt-tag))

;; `roots` is a vector of the installation directories that member
;; paths are stored relative to (format v5): index 0 the main collection
;; directory, index 1 the installation's package directory, each as the
;; resolver sees it; a member's root tag 255 means an absolute path (the
;; builder's fallback for files outside both, as in an in-place build).
;; Relative storage keeps a build-time prefix out of the pack, which
;; rpm's check-buildroot rejected, and lets a relocated installation
;; still use it.
(define (startup-pack-init! share-dir roots)
  (startup-pack-place-init!)
  (let* ([env (getenv-bytes #"PLT_STARTUP_PACK")]
         [pack-path (cond
                      ;; an empty value counts as unset
                      [(or (not env) (equal? env #"")) (default-pack-path share-dir)]
                      [(equal? env #"off") #f]
                      [else (bytes->path env)])])
    (pack-debug "startup-pack: path ~s roots ~s modes ~s check ~s"
           pack-path (current-compiled-file-roots) (use-compiled-file-paths) (use-compiled-file-check))
    (when (and pack-path
               (vector? roots)
               (equal? (current-compiled-file-roots) '(same))
               (let ([modes (use-compiled-file-paths)])
                 (and (pair? modes)
                      (null? (cdr modes))
                      (equal? (car modes) (string->path "compiled"))))
               (memq (use-compiled-file-check) '(modify-seconds exists))
               (file-exists? pack-path))
      (let* ([in (open-input-file pack-path)]
             ;; the time of the file that `in` reads: stat by path, then
             ;; make sure that the path still names that file
             [st (stat-or-false pack-path)]
             [identity (port-file-identity in)]
             [same-file? (and st
                              (eqv? identity
                                    (file-or-directory-identity pack-path #f)))])
        (let* ([magic (and same-file? (read-bytes (bytes-length MAGIC) in))]
               [header (and (equal? magic MAGIC) (read-sexp in (read-u32 in)))]
               [index-port (and (pair? header)
                                (let* ([len (read-u32 in)]
                                       [bstr (and len (read-bytes len in))])
                                  (and (bytes? bstr) (= len (bytes-length bstr))
                                       (open-input-bytes bstr))))])
          (pack-debug "startup-pack: same file ~s magic ~s header ~s index ~s"
                      same-file? (equal? magic MAGIC) (and (pair? header) #t) (and index-port #t))
          (when (pair? header)
            (pack-debug "startup-pack: version ~s vm ~s subpath ~s modes ~s"
                   (equal? (header-ref header 'version) (version))
                   (equal? (header-ref header 'vm) (symbol->string (system-type 'vm)))
                   (equal? (header-ref header 'library-subpath) (path->string (system-library-subpath #f)))
                   (equal? (header-ref header 'modes) (modes-string))))
          (cond
            [(and index-port
                  (equal? (header-ref header 'version) (version))
                  (equal? (header-ref header 'vm) (symbol->string (system-type 'vm)))
                  (equal? (header-ref header 'library-subpath) (path->string (system-library-subpath #f)))
                  (equal? (header-ref header 'modes) (modes-string)))
             (let ([n (read-u32 index-port)]
                   ;; directory form, so that root + relative bytes is
                   ;; exactly the path the resolver builds for the member
                   [root-bytes (let ([v (make-vector (vector-length roots) #f)])
                                 (let rloop ([j 0])
                                   (when (< j (vector-length roots))
                                     (let ([r (vector-ref roots j)])
                                       (when (and (path? r) (complete-path? r))
                                         (vector-set! v j (path->bytes (path->directory-path (simplify-path r #f))))))
                                     (rloop (add1 j))))
                                 v)])
               (let loop ([i 0] [by-src #hash()] [by-zo #hash()])
                 (cond
                  [(< i n)
                   (let* ([tag (read-byte index-port)]
                          [root (cond
                                  [(= tag 255) #""]
                                  [(< tag (vector-length root-bytes)) (vector-ref root-bytes tag)]
                                  [else #f])]
                          [src (let ([b (read-bytes (read-u16 index-port) index-port)]) (and root (bytes-append root b)))]
                          [zo (let ([b (read-bytes (read-u16 index-port) index-port)]) (and root (bytes-append root b)))]
                          [k (read-byte index-port)])
                     ;; collection keys, which this runtime does not use
                     (let kloop ([j 0])
                       (when (< j k)
                         (read-bytes (read-u16 index-port) index-port)
                         (kloop (add1 j))))
                     (let* ([off (read-u32 index-port)]
                            [len (read-u32 index-port)])
                       (read-bytes 20 index-port) ; sha1, for `--verify`
                       ;; the bundle table is kept as bytes and parsed
                       ;; when the member is first loaded
                       (let* ([kind (read-byte index-port)]
                              [tbytes (read-bytes (read-u16 index-port) index-port)])
                         ;; a member under an unknown root is skipped
                         (if src
                             (loop (add1 i)
                                   (hash-set by-src src zo)
                                   (hash-set by-zo zo (vector off len kind tbytes #f src)))
                             (loop (add1 i) by-src by-zo)))))]
                  [else
                   (set! pack-by-src by-src)
                   (set! pack-by-zo by-zo)]))
               (set! pack-port in)
               (set! pack-file (path->complete-path pack-path))
               (set! pack-identity identity)
               (set! pack-guard (current-security-guard))
               (set! pack-mtime-ns (hash-ref st 'modify-time-nanoseconds))
               (set! pack-roots (current-compiled-file-roots))
               (set! pack-modes (use-compiled-file-paths))
               (set! pack-on? #t)
               (pack-debug "startup-pack: enabled, ~a members" n))]
            [else
             (close-input-port in)]))))))

;; ----------------------------------------

(define (->bytes p)
  (cond
    [(path? p) (path->bytes p)]
    [(string? p) (path->bytes (string->path p))]
    [else #f]))

;; Whether the member `e` (compiled path bytes `zo`) still stands for
;; its files; drops it from the index otherwise. `check` is #f to check
;; the compiled file only, or the `use-compiled-file-check` mode for
;; also checking the source as `choose-file-to-load` does.
(define (member-usable? zo e check)
  (let ([st (stat-or-false (bytes->path zo))])
    (cond
      [(and st
            (eqv? (hash-ref st 'size #f) (vector-ref e 1))
            (<= (hash-ref st 'modify-time-nanoseconds) pack-mtime-ns)
            (or (not check)
                (source-allows? (vector-ref e 5) (hash-ref st 'modify-time-seconds) check)))
       #t]
      [else
       (pack-debug "startup-pack: ~a does not match the pack; dropped" zo)
       (set! pack-by-zo (hash-remove pack-by-zo zo))
       (set! pack-by-src (hash-remove pack-by-src (vector-ref e 5)))
       #f])))

;; As `choose-file-to-load` decides: with the source there, the compiled
;; file is taken under `exists`, and under `modify-seconds` when it is
;; at least as new as the source in seconds; with no source, it is taken
;; unless a ".ss" file stands in for a missing ".rkt" source, in which
;; case that file (or its compiled form) wins
(define (source-allows? src zo-seconds check)
  (let ([src-seconds (file-or-directory-modify-seconds (bytes->path src) #f (lambda () #f))])
    (cond
      [src-seconds (or (not (eq? check 'modify-seconds))
                       (>= zo-seconds src-seconds))]
      [else
       (let ([len (bytes-length src)])
         (not (and (>= len 4)
                   (bytes=? #".rkt" (subbytes src (- len 4)))
                   (file-exists? (bytes->path (bytes-append (subbytes src 0 (- len 4)) #".ss"))))))])))

;; source path -> compiled path, when the pack carries it and the member
;; still stands for its files; the caller has checked `pack-params-ok?`
(define (pack-zo-for-source path)
  (let* ([b (->bytes path)]
         [zo (and b (hash-ref pack-by-src b #f))]
         [e (and zo (hash-ref pack-by-zo zo #f))])
    (and e
         (member-usable? zo e (use-compiled-file-check))
         (bytes->path zo))))

;; A member's bundle table: list of (vector name-bytes offset length hash-code),
;; `offset` relative to the member, `hash-code` 20 bytes or #f. Parsed
;; from the index bytes on first use and cached in the member's entry.
(define (member-table e)
  (or (vector-ref e 4)
      (let* ([in (open-input-bytes (vector-ref e 3))]
             [n (read-u16 in)]
             [table (let loop ([i 0])
                      (if (= i n)
                          '()
                          (let* ([name (read-bytes (read-u16 in) in)]
                                 [off (read-u32 in)]
                                 [len (read-u32 in)]
                                 [sha (read-bytes 20 in)])
                            (cons (vector name off len (and (nonzero-bytes? sha) sha))
                                  (loop (add1 i))))))])
        (vector-set! e 4 table)
        table)))

(define (nonzero-bytes? bstr)
  (let loop ([i 0])
    (cond
      [(= i (bytes-length bstr)) #f]
      [(eq? 0 (bytes-ref bstr i)) (loop (add1 i))]
      [else #t])))

;; Load a member in place: `proc` receives the pack's port, the member's
;; offset in the pack, whether the member is a linklet directory, and
;; its bundle table; it seeks within the member and reads the compiled
;; code straight from the file (one copy, into the bundle's byte string,
;; exactly as from a .zo file). The port is shared by the place, so one
;; thread at a time owns it for the whole span; the span is reading
;; only, the module's evaluation happens after it returns. When the
;; owner is suspended, `proc` receives a port of its own on the same
;; file instead, or the result is #f if that file is no longer at the
;; pack's path. The caller chose `path`
;; (by `choose-file-to-load` or `pack-zo-for-source`), so only the
;; compiled file itself is checked here. -> (box result) or #f
(define (call-with-pack-member path proc)
  (let* ([b (->bytes path)]
         [e (and b (hash-ref pack-by-zo b #f))])
    (and e
         (member-usable? b e #f)
         (performance-region
          ['eval 'pack]
          ;; Breaks are disabled from taking ownership until its release
          ;; is registered, and during the read, which only reads and is
          ;; bounded; otherwise a break would leave a live thread as the
          ;; owner. Waiting for ownership stays breakable.
          (parameterize-break
           #f
           (let ([call (lambda (in)
                         (box (proc in (vector-ref e 0) (eqv? (vector-ref e 2) 68) (member-table e))))])
             (cond
               [(acquire-pack!)
                (dynamic-wind
                 void
                 (lambda () (call pack-port))
                 release-pack!)]
               [else
                (let ([in (open-pack-again)])
                  (and in
                       (dynamic-wind
                        void
                        (lambda () (call in))
                        (lambda () (close-input-port in)))))])))))))

;; Ownership of the pack port. `kill-thread` skips `dynamic-wind` post
;; actions, so an owner that is killed within the span never releases;
;; the next user then takes over from the dead owner (each read seeks
;; to its own position first). Ownership is taken in atomic mode, so
;; that a thread cannot be killed between winning and recording it.
;; Each owner has its own semaphore, posted on release, and waiters
;; wait for that owner's release or death; a semaphore shared by all
;; owners lost a wake-up when an owner was killed after taking over
;; from one that a waiter was still watching.
;;
;; An owner that is suspended keeps the port, since it may be in the
;; middle of a read that it continues when it is resumed. It may also
;; never be resumed: a thread made by `thread/suspend-to-kill` is only
;; suspended by `kill-thread` or a custodian shutdown, it never counts
;; as dead, and the two cases look the same from outside. So a user
;; does not wait for a suspended owner and does not take the port from
;; it either; the result is #f, and the user reads through a port of
;; its own (`open-pack-again`). After an owner is suspended for good,
;; every later read in the place goes that way.
;;
;; The owner can be the current thread: a read that fails raises its
;; exception before the port is released, and a handler that runs in
;; the context of the `raise` can load a member. Waiting would be for
;; the thread's own release, so that read uses a second port, too.
;;
;; With PLT_STARTUP_PACK_DEBUG, each outcome writes a line, which lets
;; a test tell a load that waits for the port from one that is blocked
;; elsewhere.
;; -> #t as the owner of `pack-port`, #f when its owner is suspended or
;; is the current thread
(define (acquire-pack!)
  (let loop ()
    (start-atomic)
    (let ([owner pack-owner])
      (cond
        [(or (not owner) (thread-dead? (car owner)))
         (set! pack-owner (cons (current-thread) (make-semaphore 0)))
         (end-atomic)
         (pack-debug "startup-pack: owns the port")
         #t]
        [(eq? (car owner) (current-thread))
         (end-atomic)
         (pack-debug "startup-pack: read within a read; reading through a second port")
         #f]
        [(not (thread-running? (car owner)))
         (end-atomic)
         (pack-debug "startup-pack: owner suspended; reading through a second port")
         #f]
        [else
         (end-atomic)
         (pack-debug "startup-pack: waiting for the owner")
         (sync/enable-break (semaphore-peek-evt (cdr owner))
                            (thread-dead-evt (car owner))
                            (thread-suspend-evt (car owner)))
         (loop)]))))

;; A second port on the pack, for one read while the owner of
;; `pack-port` is suspended. The path can name another file by now
;; (`raco setup` installs a new pack by renaming it into place) whose
;; offsets are not the ones in this place's index, so the port is used
;; only if it is on the file that `pack-port` reads; that file's
;; identity stays its own for as long as `pack-port` is open. The port
;; belongs to the current custodian and is closed by a post action,
;; like the port for a compiled file that is loaded without the pack;
;; so, as for that port, opening it raises an exception when the
;; current custodian has been shut down (the place's `pack-port` does
;; not depend on the current custodian, and a read through it works
;; then), and that exception is not turned into #f here.
;; -> port, or #f if the pack's file is not there, in which case the
;; caller loads the compiled file itself
(define (open-pack-again)
  (let ([in (call-with-continuation-prompt
             (lambda ()
               (call-with-exception-handler
                (lambda (exn)
                  (abort-current-continuation
                   stat-prompt-tag
                   (if (exn:fail:filesystem? exn)
                       (lambda () #f)
                       (lambda () (raise exn)))))
                (lambda ()
                  (open-input-file pack-file))))
             stat-prompt-tag)])
    (cond
      [(not in) #f]
      [(eqv? (port-file-identity in) pack-identity) in]
      [else
       (pack-debug "startup-pack: the pack's file was replaced; not read again")
       (close-input-port in)
       #f])))

(define (release-pack!)
  (start-atomic)
  (let ([owner pack-owner])
    (when (and owner (eq? (car owner) (current-thread)))
      (set! pack-owner #f)
      (semaphore-post (cdr owner))))
  (end-atomic))