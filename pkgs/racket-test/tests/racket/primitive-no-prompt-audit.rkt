#lang racket/base
;; Audit of the primitive tables in "racket/src/cs/primitive": a
;; primitive whose class is `known-procedure/no-prompt` or a subclass
;; (folding, succeeds, pure, ...) is declared not to call arbitrary
;; code, not even through a chaperone's interposition procedure.
;; schemify relies on that, so a wrong class miscompiles callers. This
;; audit calls each such primitive with arguments that run code of
;; this module when they are compared, hashed, applied, printed,
;; synchronized on, or accessed through a chaperone, and reports each
;; primitive during whose call that code ran.
;;
;; A report is a wrong class. No report is not a proof: the search
;; over arguments is bounded.
;;
;;   racket primitive-no-prompt-audit.rkt            ; all tables
;;   racket primitive-no-prompt-audit.rkt --names a,b ; these, whatever their class
;;   raco test primitive-no-prompt-audit.rkt         ; all tables; fails on a report
;;
;; As a test, a report or a crash fails. A primitive that does not
;; return within the time limit fails unless it is listed in
;; `known-blocking`. The test does nothing when the tables are not
;; next to the installation (they are part of the source tree only).
;;
;; Each primitive runs in its own process, in its own empty directory,
;; with a time limit, since arbitrary arguments can block or change
;; process state.

(require racket/list
         racket/file
         racket/port
         racket/string
         compiler/find-exe)

;; ----------------------------------------
;; Tables

(define family
  '(known-procedure/no-prompt
    known-procedure/no-prompt/multi
    known-procedure/no-prompt-up-to
    known-procedure/folding
    known-procedure/folding/limited
    known-procedure/succeeds
    known-procedure/then-pure
    known-procedure/then-pure/folding-unsafe
    known-procedure/allocates
    known-procedure/pure
    known-procedure/pure/folding
    known-procedure/has-unsafe
    known-procedure/has-unsafe/folding
    known-procedure/has-unsafe/folding/limited))

;; only tables of safe primitives: an unsafe primitive may crash on
;; the arguments used here
(define tables '(("kernel.ss" . #%kernel)
                 ("flfxnum.ss" . #%flfxnum)
                 ("extfl.ss" . #%extfl)))

(define (primitive-dir)
  (define collects (find-system-path 'collects-dir))
  (define exe-dir (let-values ([(base name dir?) (split-path (find-exe))]) base))
  (define d (simplify-path (build-path (path->complete-path collects exe-dir) 'up "src" "cs" "primitive")))
  (and (directory-exists? d) d))

;; -> (list (list module-name primitive-name class) ...)
(define (read-table dir file mod)
  (define form (call-with-input-file (build-path dir file) read))
  (for/list ([e (in-list (cddr form))]
             #:when (and (pair? e) (symbol? (car e)) (pair? (cdr e)) (pair? (cadr e))))
    (list mod (car e) (car (cadr e)))))

;; ----------------------------------------
;; Arguments that report when code of this module runs

(define hits '())
(define (hit! k) (set! hits (cons k hits)))

;; immutable, so that `equal-always?` and its hashing use the
;; `prop:equal+hash` procedures, too
(struct trap (v)
  #:property prop:equal+hash (list (lambda (a b r) (hit! 'equal-proc) #t)
                                   (lambda (a r) (hit! 'hash-proc) 1)
                                   (lambda (a r) (hit! 'hash2-proc) 1))
  #:property prop:procedure (lambda (self . args) (hit! 'applicable-struct) 0)
  #:property prop:custom-write (lambda (self port mode) (hit! 'custom-write) (void))
  #:property prop:evt (lambda (self) (hit! 'evt-proc) always-evt)
  #:property prop:object-name (lambda (self) (hit! 'object-name-proc) 'trap))

(struct trap-of (v)
  #:property prop:impersonator-of (lambda (self) (hit! 'impersonator-of-proc) #f))

(struct cell (v) #:mutable #:transparent)

(define kernel-ref
  (lambda (name) (dynamic-require ''#%kernel name (lambda () #f))))

(define (make-intmap t)
  (define empty (kernel-ref 'core-intmap-empty))
  (define set (kernel-ref 'core-intmap-set))
  (and empty set (set (empty) 1 t)))

(define (make-pvector t)
  (define pv (with-handlers ([void (lambda (e) #f)]) (dynamic-require 'racket/pvector 'pvector)))
  (and pv (pv t 0)))

(define labels
  '#(trap trap-of
     chaperoned-vector impersonated-vector chaperoned-box
     chaperoned-hash equal-hash immutable-equal-hash
     chaperoned-procedure callback chaperoned-struct
     chaperoned-evt wrapped-evt chaperoned-channel
     chaperoned-mark-key chaperoned-prompt-tag
     guarded-parameter
     input-port output-port
     list-of-traps alist-of-traps vector-of-trap box-of-trap
     intmap pvector
     semaphore
     zero one false symbol string new-file-name bytes flonum char null))

;; the names of a file that exists in the worker's directory and of
;; one that does not, so that primitives that open or create a file
;; get past that step
(define existing-file "a")
(define new-file "b")

;; fresh values for each call, since a call can change them
(define (make-pool)
  (define t (trap 0))
  (unless (file-exists? existing-file)
    (call-with-output-file existing-file void))
  (when (file-exists? new-file)
    (delete-file new-file))
  (vector
   t
   (trap-of 0)
   (chaperone-vector (vector t 0)
                     (lambda (v i x) (hit! 'chaperone-vector-ref) x)
                     (lambda (v i x) (hit! 'chaperone-vector-set) x))
   (impersonate-vector (vector t 0)
                       (lambda (v i x) (hit! 'impersonator-vector-ref) x)
                       (lambda (v i x) (hit! 'impersonator-vector-set) x))
   (chaperone-box (box t)
                  (lambda (b x) (hit! 'chaperone-unbox) x)
                  (lambda (b x) (hit! 'chaperone-set-box) x))
   (chaperone-hash (make-hasheq (list (cons 0 1)))
                   (lambda (h k) (hit! 'chaperone-hash-ref) (values k (lambda (h k v) v)))
                   (lambda (h k v) (hit! 'chaperone-hash-set) (values k v))
                   (lambda (h k) (hit! 'chaperone-hash-remove) k)
                   (lambda (h k) (hit! 'chaperone-hash-key) k))
   (make-hash (list (cons t 1)))
   (hash t 1)
   (chaperone-procedure (lambda args 0)
                        (lambda args (hit! 'chaperone-procedure) (apply values args)))
   (lambda args (hit! 'callback) 0)
   (chaperone-struct (cell t) cell-v (lambda (s v) (hit! 'chaperone-struct-ref) v))
   (chaperone-evt always-evt (lambda (e) (hit! 'chaperone-evt) (values e (lambda (v) v))))
   (wrap-evt always-evt (lambda (v) (hit! 'wrap-evt-proc) v))
   (chaperone-channel (make-channel)
                      (lambda (c) (hit! 'chaperone-channel-get) (values c (lambda (v) v)))
                      (lambda (c v) (hit! 'chaperone-channel-put) v))
   (chaperone-continuation-mark-key (make-continuation-mark-key)
                                    (lambda (v) (hit! 'chaperone-mark-key-get) v)
                                    (lambda (v) (hit! 'chaperone-mark-key-set) v))
   (chaperone-prompt-tag (make-continuation-prompt-tag)
                         (lambda args (hit! 'chaperone-prompt-tag-handle) (apply values args))
                         (lambda args (hit! 'chaperone-prompt-tag-abort) (apply values args)))
   (make-parameter 0 (lambda (v) (hit! 'parameter-guard) v))
   (make-input-port 'trap
                    (lambda (bs) (hit! 'port-read) eof)
                    #f
                    (lambda () (hit! 'port-close) (void)))
   (make-output-port 'trap
                     always-evt
                     (lambda (bs s e non-block? breakable?) (hit! 'port-write) (- e s))
                     (lambda () (hit! 'port-close) (void)))
   (list t t)
   (list (cons t 1))
   (vector t)
   (box t)
   (make-intmap t)
   (make-pvector t)
   (make-semaphore 1)
   0 1 #f 'a (string-copy existing-file) (string-copy new-file) (bytes 97) 1.5 #\a '()))

(define pool-size (vector-length labels))

;; ----------------------------------------
;; One primitive, in this process

;; The position that a contract error blames, counting from 0, or #f
(define (blamed-position e)
  (and (exn:fail:contract? e)
       (let ([m (or (regexp-match #rx"argument position: ([0-9]+)" (exn-message e))
                    (regexp-match #rx"as ([0-9]+)(?:st|nd|rd|th) argument" (exn-message e)))])
         (and m (sub1 (string->number (cadr m)))))))

;; Calls `proc` on the pool items at `idxs`; returns the kinds of code
;; of this module that ran, and the blamed position if the call raised
(define (try proc idxs)
  (define pool (make-pool))
  (define args (for/list ([i (in-list idxs)]) (vector-ref pool i)))
  (set! hits '())
  (define blamed
    (call-with-continuation-prompt
     (lambda ()
       (with-handlers ([(lambda (e) #t) blamed-position])
         ;; an error message prints the offending value; keep that from
         ;; running a custom printer, so that only the primitive's own
         ;; work is observed
         (parameterize ([error-value->string-handler (lambda (v len) "?")])
           (apply proc args))
         #f))
     (default-continuation-prompt-tag)
     (lambda args #f)))
  (values (remove-duplicates hits) blamed))

(define time-limit-ms 12000)
(define calls-per-arity 40000)

(define (audit-one mod name)
  (define proc (dynamic-require (list 'quote mod) name (lambda () #f)))
  (define start (current-inexact-milliseconds))
  (define (time-left?) (< (- (current-inexact-milliseconds) start) time-limit-ms))
  (define found '()) ; (list arity labels kinds)
  (define calls 0)
  (define (run! idxs)
    (set! calls (add1 calls))
    (define-values (kinds blamed) (try proc idxs))
    (when (and (pair? kinds) (< (length found) 4))
      (set! found (cons (list (length idxs)
                              (for/list ([i (in-list idxs)]) (vector-ref labels i))
                              kinds)
                        found)))
    blamed)
  (cond
    [(not (procedure? proc)) (list name 'not-a-procedure '() 0)]
    [else
     (define mask (procedure-arity-mask proc))
     (for ([n (in-range 0 6)]
           #:when (and (bitwise-bit-set? mask n) (time-left?) (null? found)))
       (cond
         [(eqv? n 0) (run! '())]
         [else
          ;; items that some call accepts at each position: an item is
          ;; dropped from a position when every call tried with it
          ;; there blames that position
          (define accepted
            (for/list ([p (in-range n)])
              (for/list ([i (in-range pool-size)]
                         #:when (for/or ([r (in-range 12)])
                                  (define idxs (for/list ([q (in-range n)])
                                                 (if (eqv? q p) i (random pool-size))))
                                  (not (eqv? p (run! idxs)))))
                i)))
          (define total (for/product ([a (in-list accepted)]) (length a)))
          (cond
            [(zero? total) (void)]
            [(<= total calls-per-arity)
             (let loop ([as accepted] [idxs '()])
               (cond
                 [(not (and (time-left?) (null? found))) (void)]
                 [(null? as) (run! (reverse idxs))]
                 [else (for ([i (in-list (car as))])
                         (loop (cdr as) (cons i idxs)))]))]
            [else
             (for ([k (in-range calls-per-arity)]
                   #:when (and (time-left?) (null? found)))
               (run! (for/list ([a (in-list accepted)])
                       (list-ref a (random (length a))))))])]))
     (list name
           (cond [(pair? found) 'ran-code] [(time-left?) 'clean] [else 'clean-partial])
           (reverse found)
           calls)]))

;; ----------------------------------------
;; All primitives, one process each

(define (run-worker self mod name)
  (define dir (make-temporary-directory "prim-audit-~a"))
  (define-values (p out in err)
    (parameterize ([current-directory dir])
      (subprocess #f #f #f (find-exe) (path->string self)
                  "--one" (symbol->string mod) (symbol->string name))))
  (close-output-port in)
  (define out-box (box ""))
  (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                        (thread (lambda () (port->string err)))))
  (define finished? (sync/timeout 40 p))
  (unless finished? (subprocess-kill p #t))
  (sync p)
  (for-each sync readers)
  (close-input-port out)
  (close-input-port err)
  ;; the worker's directory holds only what the primitive created there
  (delete-directory/files dir #:must-exist? #f)
  (define m (regexp-match #rx"RESULT ([^\n]*)" (unbox out-box)))
  (cond
    [m (read (open-input-string (cadr m)))]
    [(not finished?) (list name 'timeout '() 0)]
    [else (list name (list 'exited (subprocess-status p)) '() 0)]))

(define (audit-all self entries jobs)
  (define ch (make-channel))
  (define queue (box entries))
  (define lock (make-semaphore 1))
  (define (next!)
    (call-with-semaphore lock
                         (lambda ()
                           (define l (unbox queue))
                           (and (pair? l) (begin (set-box! queue (cdr l)) (car l))))))
  (define workers
    (for/list ([j (in-range jobs)])
      (thread (lambda ()
                (let loop ()
                  (define e (next!))
                  (when e
                    (channel-put ch (cons e (run-worker self (car e) (cadr e))))
                    (loop)))))))
  (for/list ([e (in-list entries)]) (channel-get ch)))

;; Primitives that wait for something that never arrives here; a
;; time-out of one of these is not a failure
(define known-blocking '(thread-receive))

(define self
  (let ([src (variable-reference->module-source (#%variable-reference))])
    (and (path? src) src)))

;; Audits the primitives named by `names`, or the whole family when
;; `names` is #f; prints each result that is not clean and a summary.
;; Returns the number of failures, or #f when the tables are missing.
(define (run-audit names)
  (define dir (primitive-dir))
  (cond
    [(not (and dir self)) #f]
    [else
     (define all (append* (for/list ([t (in-list tables)]) (read-table dir (car t) (cdr t)))))
     (define entries
       (if names
           (for/list ([e (in-list all)] #:when (memq (cadr e) names)) e)
           (for/list ([e (in-list all)] #:when (memq (caddr e) family)) e)))
     (define results (audit-all self entries 8))
     (define (status r) (cadr (cdr r)))
     (define (name r) (cadr (car r)))
     (define (failure? r)
       (case (status r)
         [(clean clean-partial) #f]
         [(timeout) (not (memq (name r) known-blocking))]
         [else #t]))
     (define sorted (sort results symbol<? #:key name))
     (for ([r (in-list sorted)])
       (unless (eq? (status r) 'clean)
         (printf "~s\n" (list (name r) (caddr (car r)) (cdr (cdr r))))))
     (printf "audited ~a primitives: ~a clean, ~a ran code, ~a other\n"
             (length results)
             (count (lambda (r) (eq? (status r) 'clean)) results)
             (count (lambda (r) (eq? (status r) 'ran-code)) results)
             (count (lambda (r) (not (memq (status r) '(clean ran-code)))) results))
     (count failure? results)]))

(define (main args)
  (cond
    [(and (pair? args) (equal? (car args) "--one"))
     (define r (audit-one (string->symbol (cadr args)) (string->symbol (caddr args))))
     (printf "RESULT ~s\n" r)]
    [else
     (define failures
       (run-audit (and (pair? args) (equal? (car args) "--names")
                       (map string->symbol (string-split (cadr args) ",")))))
     (unless failures
       (error 'audit "cannot find racket/src/cs/primitive next to the installation"))]))

(module+ main
  (main (vector->list (current-command-line-arguments))))

(module+ test
  (define failures (run-audit #f))
  (cond
    [(not failures)
     (printf "skipped: no primitive tables next to the installation\n")]
    [(positive? failures)
     (eprintf "~a primitives fail the audit\n" failures)
     (exit 1)])

  (module config info
    (define timeout 3600)))
