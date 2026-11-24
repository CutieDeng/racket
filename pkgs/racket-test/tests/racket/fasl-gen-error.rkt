#lang racket/base
;; A fasl read can allocate directly into an older generation (the
;; startup GC window does that); those objects can refer to younger ones,
;; so they are registered for the collector when the read ends. A read
;; that stops with an error must not leave them unregistered: after a
;; collection, they would refer to moved objects.
;;
;; The check runs in its own process with the heap checker on, which
;; aborts on a bad pointer. The heap checker works on x86_64 only for now
;; (on AArch64, the GOT image's static code is not walkable).

(require ffi/unsafe/vm
         racket/port)

(module+ case
  (define set-fasl-gen
    (vm-eval '(foreign-procedure "(cs)s_set_fasl_gen" (iptr iptr) void)))
  (define enable-check-heap
    (vm-eval '(foreign-procedure "(cs)enable_check_heap" (boolean) void)))
  (define check-heap-errors
    (vm-eval '(foreign-procedure "(cs)check_heap_errors" () uptr)))
  (define to-fasl
    (vm-eval '(lambda (obj)
                (let-values ([(o get) (open-bytevector-output-port)])
                  (fasl-write obj o box?)
                  (get)))))
  (define from-fasl
    (vm-eval '(lambda (bv ext)
                (guard (c [#t 'error])
                  (fasl-read (open-bytevector-input-port bv) 'load ext)))))
  (define n 20000)
  ;; pairs that refer to externals, which the read takes from `ext`
  (define bv (to-fasl (for/list ([i n]) (cons (box i) i))))
  (define truncated (subbytes bv 0 (- (bytes-length bv) 64)))
  (define (read-truncated g)
    (define ext (for/vector ([i n]) (box i)))
    (set-fasl-gen g -1)
    (define r (from-fasl truncated ext))
    (set-fasl-gen 0 0)
    r)
  (unless (eq? (read-truncated (vm-eval '(collect-maximum-generation))) 'error)
    (error 'fasl-gen-error "the truncated read did not fail"))
  (enable-check-heap #t)
  (for ([i 50]) (make-vector 10000 'junk))
  (collect-garbage 'minor)
  (collect-garbage 'minor)
  (collect-garbage)
  (printf "check-heap errors: ~a\n" (check-heap-errors)))

(module+ test
  (cond
    [(not (and (eq? (system-type 'vm) 'chez-scheme)
               (eq? (system-type 'arch) 'x86_64)))
     (printf "fasl-gen-error: skipped on ~a ~a\n" (system-type 'vm) (system-type 'arch))]
    [else
     (define-values (p out in err)
       (subprocess #f #f #f (find-system-path 'exec-file)
                   "-e" (format "(require (submod (file ~s) case))"
                                (path->string (variable-reference->module-source
                                               (#%variable-reference))))))
     (close-output-port in)
     (define out-box (box ""))
     (define err-box (box ""))
     (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                           (thread (lambda () (set-box! err-box (port->string err))))))
     (unless (sync/timeout 300 p) (subprocess-kill p #t))
     (sync p)
     (for-each thread-wait readers)
     (close-input-port out)
     (close-input-port err)
     (unless (and (eqv? (subprocess-status p) 0)
                  (regexp-match? #rx"check-heap errors: 0\n" (unbox out-box)))
       (error 'fasl-gen-error "status ~a\n~a~a"
              (subprocess-status p) (unbox out-box)
              (let ([e (unbox err-box)])
                (substring e 0 (min 2000 (string-length e))))))
     (printf "fasl-gen-error: ok\n")]))
