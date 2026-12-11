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
;;
;; The `partial` cases stop a read at many points, so that the object
;; being read is left unfinished: a vector without its elements, a
;; record without its fields or its type, a code object without its
;; relocations. The collector sweeps what the read registered, so every
;; such object must be well formed. These cases need no heap checker: a
;; collection that sweeps an unfinished object aborts or crashes. Before
;; the fix, `record-type` failed every time and `vector` about half the
;; time; `record` passed (the type of its records is read at once), and
;; `code` did not end where code is read through a buffer (macOS).

(require ffi/unsafe/vm
         racket/file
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

(module+ partial
  (define kind (string->symbol (vector-ref (current-command-line-arguments) 0)))
  ;; `old`: the oldest collected generation, whose registered objects
  ;; are dropped when it is collected; `static`: the generation that
  ;; startup reads into, whose registered objects are swept by every
  ;; collection
  (define gen-name (string->symbol (vector-ref (current-command-line-arguments) 1)))
  ;; the parent removes it, also when this process does not finish
  (define tmp (vector-ref (current-command-line-arguments) 2))
  (define set-fasl-gen
    (vm-eval '(foreign-procedure "(cs)s_set_fasl_gen" (iptr iptr) void)))
  (define to-fasl
    (vm-eval '(lambda (obj)
                (let-values ([(o get) (open-bytevector-output-port)])
                  (fasl-write obj o)
                  (get)))))
  ;; Reads every object (compiled code is one per form). The input is a
  ;; file: at the end of a bytevector, the reader gets -1 for each byte
  ;; instead of an error, and a truncated code object then makes it
  ;; loop over a relocation count of that kind.
  (define read-file
    (vm-eval '(lambda (path)
                (let ([p (open-file-input-port path)])
                  (let ([r (guard (c [#t 'error])
                             (let loop ()
                               (if (eof-object? (fasl-read p))
                                   'eof
                                   (loop))))])
                    (close-port p)
                    r)))))
  (define (from-fasl bstr)
    (call-with-output-file tmp #:exists 'truncate (lambda (o) (write-bytes bstr o)))
    (read-file tmp))
  (define maxg (vm-eval '(collect-maximum-generation)))
  (define gen (if (eq? gen-name 'static) (+ maxg 1) maxg))
  (define bv
    (case kind
      [(vector) (to-fasl (for/vector ([i 200]) (for/vector ([j 2000]) (cons i j))))]
      [(record)
       (let ([mk (vm-eval '(record-constructor
                            (make-record-type "pr" '((immutable a) (immutable b) (immutable c)
                                                     (immutable d) (immutable e) (immutable f)))))])
         (to-fasl (for/list ([i 20000])
                    (mk (cons i 1) (cons i 2) (cons i 3) (cons i 4) (cons i 5) (cons i 6)))))]
      [(record-type)
       ;; each element has its own record type, which is read after the
       ;; element's size
       (to-fasl
        (for/list ([i 2000])
          ((vm-eval `(record-constructor
                      (make-record-type ,(format "q~a" i) '((immutable a) (immutable b)))))
           (cons i 1) (cons i 2))))]
      [(code)
       ((vm-eval '(lambda (n)
                    (let-values ([(o get) (open-bytevector-output-port)])
                      ;; one form per procedure: a single form with all
                      ;; of them takes minutes to compile
                      (compile-to-port
                       (let loop ([i 0])
                         (if (= i n)
                             '()
                             (cons `(lambda (x)
                                      (list x ',(string->symbol (format "s~a" i)) ,i
                                            (lambda () (cons x ,i))))
                                   (loop (+ i 1)))))
                       o)
                      (get))))
        1500)]
      [else (error 'partial "unknown kind: ~a" kind)]))
  ;; older-generation memory that held pointers and was freed, so that
  ;; a word that the read does not write is not zero
  (let ([junk (for/list ([i 300]) (for/vector ([j 10000]) (cons i j)))])
    (for ([i (+ maxg 1)]) (collect-garbage))
    (set! junk #f)
    (collect-garbage))
  (define rounds 40)
  (for ([r rounds])
    (define cut (+ 100 (quotient (* (bytes-length bv) (+ r 1)) (+ rounds 2))))
    (set-fasl-gen gen -1)
    (define res (from-fasl (subbytes bv 0 cut)))
    (set-fasl-gen 0 0)
    (unless (eq? res 'error)
      (error 'partial "the truncated read did not fail"))
    (for ([i 30]) (make-vector 10000 (cons r i)))
    (collect-garbage 'minor))
  (collect-garbage)
  (collect-garbage)
  (printf "ok ~a ~a\n" kind gen-name))

(define (run-partial kind gen-name)
  (define tmp (make-temporary-file "fasl-gen-error-~a"))
  (define-values (p out in err)
    (subprocess #f #f #f (find-system-path 'exec-file)
                "-l" "racket/base"
                "-e" (format "(require (submod (file ~s) partial))"
                             (path->string (variable-reference->module-source
                                            (#%variable-reference))))
                (symbol->string kind) (symbol->string gen-name) (path->string tmp)))
  (close-output-port in)
  (define out-box (box ""))
  (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                        (thread (lambda () (port->string err)))))
  (unless (sync/timeout 120 p) (subprocess-kill p #t))
  (sync p)
  (for-each thread-wait readers)
  (close-input-port out)
  (close-input-port err)
  (delete-file tmp)
  (unless (and (eqv? (subprocess-status p) 0)
               (regexp-match? (format "ok ~a ~a\n" kind gen-name) (unbox out-box)))
    (error 'fasl-gen-error "partial ~a ~a: status ~a" kind gen-name (subprocess-status p)))
  (printf "fasl-gen-error partial ~a ~a: ok\n" kind gen-name))

(module+ test
  (when (eq? (system-type 'vm) 'chez-scheme)
    (for* ([kind (in-list '(vector record record-type code))]
           [gen-name (in-list '(old static))])
      (run-partial kind gen-name)))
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
