#lang racket/base
;; A key comparison that changes the same swisstable must not make the
;; operation that called it write to a slot of the old layout. For weak
;; tables such a write damaged the heap (a later collection aborted the
;; process), so each case runs in its own process.

(require racket/port
         compiler/find-exe)

(define program
  '(module reentry racket/base
     (require racket/swisstable)
     (define-values (weakness op n) (apply values (map (lambda (s) (read (open-input-string s)))
                                                        (vector->list (current-command-line-arguments)))))
     (define st (if (eq? weakness 'weak) (make-swisstable-weak) (make-swisstable)))
     (define armed #f)
     (define hold '())
     (struct K (id)
       #:property prop:equal+hash
       (list (lambda (a b rec)
               (when armed
                 (set! armed #f)
                 (if (eqv? n 0)
                     (swisstable-clear! st)
                     (for ([i n])
                       (define k (K (+ 1000 i)))
                       (set! hold (cons k hold))
                       (swisstable-set! st k i))))
               (= (K-id a) (K-id b)))
             (lambda (a rec) (if (< (K-id a) 1000) 7 (K-id a)))
             (lambda (a rec) 1)))
     (define A (K 1))
     (define B (K 2))
     ;; with `clear!`, B alone, so that the comparison that clears is
     ;; the one that finds B
     (unless (eqv? n 0) (swisstable-set! st A 'a))
     (swisstable-set! st B 'b)
     ;; kept live, so that a weak table keeps the entry
     (define B2 (K 2))
     (set! armed #t)
     (void (if (eq? op 'set)
               (swisstable-set! st B2 'new)
               (swisstable-remove! st B2)))
     (collect-garbage)
     (collect-garbage)
     (write (list (swisstable-count st)
                  (length (swisstable->list st))
                  (swisstable-ref st B 'none)
                  (for/and ([k (in-list hold)])
                    (equal? (swisstable-ref st k #f) (- (K-id k) 1000)))))
     (void (list A B B2))))

;; A comparison that only reads the table (its count, an iteration, or
;; a collection first) does not change its layout, so the lookup that
;; called it finishes; a read of a weak table can sweep it, and a
;; sweep that clears nothing is not a change
(define readonly-program
  '(module readonly racket/base
     (require racket/swisstable)
     (define-values (mode weakness) (apply values (map (lambda (s) (read (open-input-string s)))
                                                       (vector->list (current-command-line-arguments)))))
     (define t #f)
     (define calls 0)
     (struct k (n)
       #:property prop:equal+hash
       (list (lambda (a b rec)
               (set! calls (add1 calls))
               (when (> calls 200) (display "loop") (exit 0))
               (case mode
                 [(count) (swisstable-count t)]
                 [(iter) (for ([(a b) (in-swisstable t)]) (void))]
                 [(gc) (collect-garbage 'minor) (swisstable-count t)])
               (= (k-n a) (k-n b)))
             (lambda (a rec) 1)
             (lambda (a rec) 1)))
     (set! t (if (eq? weakness 'weak) (make-swisstable-weak) (make-swisstable-ephemeron)))
     (define keys (for/list ([i 3]) (k i)))
     (for ([x (in-list keys)]) (swisstable-set! t x 'v))
     (display (swisstable-ref t (k 2) #f))
     (void keys)))

(define (run-readonly dir mode weakness)
  (define file (build-path dir "readonly.rkt"))
  (unless (file-exists? file)
    (call-with-output-file file (lambda (o) (write readonly-program o))))
  (define-values (p out in err)
    (subprocess #f #f #f (find-exe) (path->string file) (format "~s" mode) (format "~s" weakness)))
  (close-output-port in)
  (define out-box (box ""))
  (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                        (thread (lambda () (port->string err)))))
  (unless (sync/timeout 120 p) (subprocess-kill p #t))
  (sync p)
  (for-each thread-wait readers)
  (close-input-port out)
  (close-input-port err)
  (list (subprocess-status p) (unbox out-box)))

(define (run dir weakness op n)
  (define file (build-path dir "reentry.rkt"))
  (unless (file-exists? file)
    (call-with-output-file file (lambda (o) (write program o))))
  (define-values (p out in err)
    (subprocess #f #f #f (find-exe) (path->string file)
                (format "~s" weakness) (format "~s" op) (format "~s" n)))
  (close-output-port in)
  (define out-box (box ""))
  (define err-box (box ""))
  (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                        (thread (lambda () (set-box! err-box (port->string err))))))
  (unless (sync/timeout 120 p) (subprocess-kill p #t))
  (sync p)
  (for-each thread-wait readers)
  (close-input-port out)
  (close-input-port err)
  (list (subprocess-status p)
        (with-handlers ([exn:fail? (lambda (e) (unbox out-box))])
          (read (open-input-string (unbox out-box))))
        (let ([e (unbox err-box)]) (substring e 0 (min 300 (string-length e))))))

(module+ test
  (define dir (make-temporary-directory "swisstable-reentry-~a"))
  (define failures
    (for*/sum ([weakness '(strong weak)]
               [op '(set remove)]
               [n '(0 2000)])
      (define got (run dir weakness op n))
      (define expect
        (list 0
              (case (list op n)
                [((set 0)) '(1 1 new #t)]  ; B alone, cleared, then B2 added
                [((remove 0)) '(0 0 none #t)]
                [((set 2000)) '(2002 2002 new #t)]
                [else '(2001 2001 none #t)])
              ""))
      (cond
        [(equal? got expect) (printf "~a ~a ~a: ok\n" weakness op n) 0]
        [else (printf "~a ~a ~a: FAILED, got ~s\n" weakness op n got) 1])))
  (define readonly-failures
    (for*/sum ([mode '(count iter gc)]
               [weakness '(weak ephemeron)])
      (define got (run-readonly dir mode weakness))
      (cond
        [(equal? got '(0 "v")) (printf "read-only ~a ~a: ok\n" mode weakness) 0]
        [else (printf "read-only ~a ~a: FAILED, got ~s\n" mode weakness got) 1])))
  (delete-directory/files dir)
  (set! failures (+ failures readonly-failures))
  (unless (zero? failures)
    (error 'swisstable-reentry "~a case(s) failed" failures)))

(require racket/file)
