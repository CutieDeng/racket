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
;;
;; The `truncated` cases read from a bytevector port, at every position
;; where the input can end. `fasl-read` takes an entry of a bytevector
;; port as a whole, so there are two ways for the input to end:
;;  - the port ends before the entry does, which `fasl-read` has to
;;    report itself; it used to pass the end-of-file object on as a
;;    fixnum or as the entry's bytevector, and the read ended with an
;;    invalid memory reference;
;;  - the entry is all there, but the object in it needs more bytes than
;;    the entry has. The reader reports that for any source; it used to
;;    do so only when the port's name was not 0, since it took that name
;;    for a missing path, and otherwise went on with -1 for each byte.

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
  ;; file, which is read as far as it goes, so that the object at the
  ;; end is left unfinished; from a bytevector port, an entry that the
  ;; port does not hold in full is rejected before any of it is read
  ;; (the `truncated` cases cover that source).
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

;; A reader that goes on past the end of its input can take a long time
;; over a count made of -1s; the cases below finish within a second.
(define truncated-timeout-seconds 60)

(module+ truncated
  (define kind (string->symbol (vector-ref (current-command-line-arguments) 0)))
  (define set-fasl-gen
    (vm-eval '(foreign-procedure "(cs)s_set_fasl_gen" (iptr iptr) void)))
  ;; uncompressed, so that an entry's bytes are the object's
  (define to-fasl
    (vm-eval '(lambda (obj)
                (let-values ([(o get) (open-bytevector-output-port)])
                  (parameterize ([fasl-compressed #f])
                    (fasl-write obj o))
                  (get)))))
  ;; Reads every object: the number of objects when the port ends
  ;; between two of them, otherwise the error's message. A `name` that
  ;; is not #f becomes the port's name.
  (define read-all
    (vm-eval '(lambda (bv name)
                (let ([p (open-bytevector-input-port bv)])
                  (when name (set-port-name! p name))
                  (guard (c [#t (call-with-string-output-port
                                 (lambda (o) (display-condition c o)))])
                    (let loop ([n 0])
                      (if (eof-object? (fasl-read p))
                          n
                          (loop (+ n 1)))))))))
  (define bv
    (case kind
      [(vector) (to-fasl (for/vector ([i 12]) (cons i (make-vector 3 i))))]
      [(string) (to-fasl (list (make-string 40 #\x) (make-string 40 (integer->char #x3bb))))]
      [(record)
       (let ([mk (vm-eval '(record-constructor
                            (make-record-type "tr" '((immutable a) (mutable b) (immutable c)))))])
         (to-fasl (for/list ([i 8]) (mk (cons i 1) (number->string i) i))))]
      [(code)
       ;; one entry per form; each has code bytes and relocations
       ((vm-eval '(lambda ()
                    (let-values ([(o get) (open-bytevector-output-port)])
                      (parameterize ([fasl-compressed #f])
                        (compile-to-port
                         (list '(lambda (x) (list x 'sym 10 "str" (lambda () (cons x 7))))
                               '(lambda (y) (vector y 'other (lambda (z) (list y z)))))
                         o))
                      (get)))))]
      [else (error 'truncated "unknown kind: ~a" kind)]))
  (define len (bytes-length bv))

  ;; a size as the fasl format writes it: 7 bits per byte, the most
  ;; significant first, the top bit set on every byte but the last
  (define (read-uptr pos)
    (let loop ([pos pos] [n 0])
      (define b (bytes-ref bv pos))
      (define n2 (bitwise-ior (arithmetic-shift n 7) (bitwise-and b 127)))
      (if (bitwise-bit-set? b 7)
          (loop (add1 pos) n2)
          (values n2 (add1 pos)))))
  (define (uptr->bytes n)
    (let loop ([n (arithmetic-shift n -7)] [acc (list (bitwise-and n 127))])
      (if (zero? n)
          (apply bytes acc)
          (loop (arithmetic-shift n -7)
                (cons (bitwise-ior 128 (bitwise-and n 127)) acc)))))
  ;; the header: 8 bytes, a version, a machine type, a parenthesized list
  (define header-end
    (let*-values ([(version pos) (read-uptr 8)]
                  [(machine pos) (read-uptr pos)])
      (let loop ([pos pos])
        (if (eqv? (bytes-ref bv pos) (char->integer #\)))
            (add1 pos)
            (loop (add1 pos))))))
  ;; the entries, each as (list start payload-start end): a situation
  ;; byte, the size of the rest, a compression byte, a kind byte, and
  ;; the object
  (define entries
    (let loop ([pos header-end])
      (if (= pos len)
          '()
          (let-values ([(size size-end) (read-uptr (add1 pos))])
            (cons (list pos (+ size-end 2) (+ size-end size))
                  (loop (+ size-end size)))))))
  (when (null? entries) (error 'truncated "no entries"))
  ;; where the input can end between two objects, with the number of
  ;; objects before that point
  (define boundaries
    (hash-set (for/hash ([e (in-list entries)] [i (in-naturals 1)])
                (values (caddr e) i))
              header-end 0))
  (define (check-eof-error who cut res)
    (unless (and (string? res) (regexp-match? #rx"unexpected eof in fasl file" res))
      (error 'truncated "~a ~a at ~a of ~a: ~s" kind who cut len res)))
  (define (churn i)
    (for ([j 10]) (make-vector 10000 (cons i j)))
    (collect-garbage 'minor))

  (define maxg (vm-eval '(collect-maximum-generation)))
  (for ([gen (in-list (list 0 (+ maxg 1)))])
    ;; the port ends before the entry does
    (for ([cut (in-range 0 (add1 len))])
      (set-fasl-gen gen -1)
      (define res (read-all (subbytes bv 0 cut) #f))
      (set-fasl-gen 0 0)
      (cond
        [(= cut 0) (unless (eqv? res 0) (error 'truncated "~a empty: ~s" kind res))]
        [(hash-ref boundaries cut #f)
         => (lambda (n) (unless (eqv? res n) (error 'truncated "~a end at ~a: ~s" kind cut res)))]
        [(< cut header-end)
         (unless (and (string? res) (not (regexp-match? #rx"invalid memory reference" res)))
           (error 'truncated "~a header at ~a: ~s" kind cut res))]
        [else (check-eof-error 'port cut res)])
      (when (zero? (modulo cut 50)) (churn cut)))
    ;; the entry ends before its object does: every entry in turn, cut
    ;; at each point, with its size adjusted and the entries before it
    ;; left as they are
    (for* ([e (in-list entries)]
           [name (in-list '(#f 0))]
           [cut (in-range (cadr e) (caddr e))])
      (define short
        (bytes-append (subbytes bv 0 (add1 (car e)))
                      (uptr->bytes (+ 2 (- cut (cadr e))))
                      (subbytes bv (- (cadr e) 2) cut)))
      (set-fasl-gen gen -1)
      (define res (read-all short name))
      (set-fasl-gen 0 0)
      (check-eof-error (if name 'entry/name-0 'entry) cut res)
      (when (zero? (modulo cut 50)) (churn cut)))
    (collect-garbage)
    (collect-garbage))
  ;; the whole input still reads
  (unless (eqv? (read-all bv 0) (length entries))
    (error 'truncated "~a: the whole input did not read" kind))
  (printf "ok truncated ~a\n" kind))

(define (run-truncated kind)
  (define-values (p out in err)
    (subprocess #f #f #f (find-system-path 'exec-file)
                "-l" "racket/base"
                "-e" (format "(require (submod (file ~s) truncated))"
                             (path->string (variable-reference->module-source
                                            (#%variable-reference))))
                (symbol->string kind)))
  (close-output-port in)
  (define out-box (box ""))
  (define err-box (box ""))
  (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                        (thread (lambda () (set-box! err-box (port->string err))))))
  (define timeout? (not (sync/timeout truncated-timeout-seconds p)))
  (when timeout? (subprocess-kill p #t))
  (sync p)
  (for-each thread-wait readers)
  (close-input-port out)
  (close-input-port err)
  (unless (and (eqv? (subprocess-status p) 0)
               (regexp-match? (format "ok truncated ~a\n" kind) (unbox out-box)))
    (error 'fasl-gen-error "truncated ~a: ~a\n~a" kind
           (if timeout? "timeout" (format "status ~a" (subprocess-status p)))
           (let ([e (unbox err-box)])
             (substring e 0 (min 2000 (string-length e))))))
  (printf "fasl-gen-error truncated ~a: ok\n" kind))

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
      (run-partial kind gen-name))
    (for ([kind (in-list '(vector string record code))])
      (run-truncated kind)))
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
