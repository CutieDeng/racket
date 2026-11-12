#lang racket/base
;; Every rktcrypto entry point that collects/openssl binds through the
;; in-process FFI (`define-rkt` in openssl/private/rktcrypto-ffi.rkt) must be
;; in the keep table rktcrypto.inc, generated from rktcrypto.h: its
;; Sforeign_symbol entries keep the defining archive members linked and
;; register the names. A name missing there resolves only where the
;; executable takes the whole archive (the macOS framework is linked with
;; -all_load); on Linux the member is dropped and the binding fails with
;; "implementation not found" when called. So the first check reads the
;; files and fails on every platform; the second resolves each name in this
;; process.
;; usage: racket test-ffi-linked.rkt [KEEP-TABLE]   (default: ../rktcrypto.inc)
(require racket/runtime-path racket/port racket/list ffi/unsafe)
(define-runtime-path default-keep-table "../rktcrypto.inc")
(define-runtime-path ffi-bindings "../../../collects/openssl/private/rktcrypto-ffi.rkt")
(define keep-table
  (let ([v (current-command-line-arguments)])
    (if (> (vector-length v) 0) (vector-ref v 0) default-keep-table)))

(define failures 0)
(define (check! name ok?) (printf "  ~a: ~a\n" (if ok? "ok" "FAIL") name) (unless ok? (set! failures (add1 failures))))

(define (names rx file)
  (remove-duplicates (regexp-match* rx (call-with-input-file file port->string) #:match-select cadr)))
(define bound (sort (names #px"\\(define-rkt\\s+(rktcrypto_[a-z0-9_]+)" ffi-bindings) string<?))
(define kept (names #px"Sforeign_symbol\\(\"(rktcrypto_[a-z0-9_]+)\"" keep-table))

(printf "ffi linked: ~a names bound in rktcrypto-ffi.rkt, ~a in the keep table\n" (length bound) (length kept))
(check! "rktcrypto-ffi.rkt binds names" (pair? bound))
(define not-kept (filter (lambda (n) (not (member n kept))) bound))
(for ([n (in-list not-kept)])
  (check! (format "~a is in the keep table (declare it in rktcrypto.h, regenerate rktcrypto.inc)" n) #f))
(when (null? not-kept)
  (check! "every bound name is in the keep table" #t))

(define self (ffi-lib #f))
(define unresolved (filter (lambda (n) (not (get-ffi-obj n self _fpointer (lambda () #f)))) bound))
(for ([n (in-list unresolved)])
  (check! (format "~a resolves in this process" n) #f))
(when (null? unresolved)
  (check! "every bound name resolves in this process" #t))

(printf "ffi linked: ~a failure(s)\n" failures)
(when (> failures 0) (error 'test-ffi-linked "~a check(s) failed" failures))
