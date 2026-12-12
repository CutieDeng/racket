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

;; A rebuild of an `equal?`-based table calls the hash procedure of
;; every key in it, and a hash procedure can change the same table. The
;; change must stand as if it was made before or after the rebuild: a
;; removed key stays removed, an added key stays, a cleared table stays
;; cleared, and the key whose insertion needed the rebuild is in the
;; table once. The hash procedure acts at its `at`th call on an existing
;; key within one `swisstable-set!`, so that the rebuild has moved some
;; entries by then and has others left. The pure-Racket implementation
;; is exercised directly, too.
;;
;; Twenty of these cases also passed before the rebuild was changed to
;; hash all keys first, and they stay for what they guard against:
;;  - `same` (16 cases): the old rebuild dropped the entry that the hash
;;    procedure added, and the insertion then added the key once. A
;;    rebuild that keeps the hash procedure's changes but does not make
;;    the insertion locate its key again would leave the key in the
;;    table twice; these cases fail for that.
;;  - `remove` on a weak table of the core implementation (4 cases):
;;    removal there clears the entry's cell, and the old rebuild skipped
;;    cleared cells, so the removed keys stayed removed. They keep a
;;    rebuild from carrying a cleared cell over as a live entry.
;; A rebuild first tries to copy while hashing, as long as the keys are
;; of types whose hashing runs no user code, and starts over in two
;; steps at the first other key. With `struct` keys that is the first
;; key; with `mixed` keys, strings alternate with structs, so the first
;; attempt is given up at different points.
(define rehash-program
  '(module rehash racket/base
     (require (prefix-in c: racket/swisstable)
              (prefix-in f: racket/private/swisstable))
     (define-values (backend weakness action at keys)
       (apply values (map (lambda (s) (read (open-input-string s)))
                          (vector->list (current-command-line-arguments)))))
     (define core? (eq? backend 'core))
     (define st (cond
                  [(not core?) (f:make-swisstable 'equal weakness 0)]
                  [(eq? weakness 'weak) (c:make-swisstable-weak)]
                  [else (c:make-swisstable)]))
     (define (st-set! k v) (if core? (c:swisstable-set! st k v) (f:swisstable-set! st k v)))
     (define (st-remove! k) (if core? (c:swisstable-remove! st k) (f:swisstable-remove! st k)))
     (define (st-clear!) (if core? (c:swisstable-clear! st) (f:swisstable-clear! st)))
     (define (st-ref k) (if core? (c:swisstable-ref st k 'none) (f:swisstable-ref st k 'none)))
     (define (st-count) (if core? (c:swisstable-count st) (f:swisstable-count st)))
     (define (st-entries)
       (let loop ([i (if core? (c:swisstable-iterate-first st) (f:swisstable-iterate-first st))] [n 0])
         (if i
             (loop (if core? (c:swisstable-iterate-next st i) (f:swisstable-iterate-next st i)) (add1 n))
             n)))
     (define inserting #f) ; the key of the `st-set!` in progress
     (define others 0)     ; hash calls on other keys within that `st-set!`
     (define fired 0)
     (define present '())  ; keys and values that must be in the table
     (define absent '())   ; keys that must not be
     (struct K (id)
       #:property prop:equal+hash
       (list (lambda (a b rec) (= (K-id a) (K-id b)))
             (lambda (a rec)
               (when (and inserting (not (eq? a inserting)))
                 (set! others (add1 others))
                 (when (= others at)
                   (define x inserting)
                   (set! inserting #f)
                   (set! fired (add1 fired))
                   (case action
                     [(remove)
                      (for ([p (in-list present)]) (st-remove! (car p)))
                      (set! absent (map car present))
                      (set! present '())]
                     [(clear)
                      (st-clear!)
                      (set! absent (map car present))
                      (set! present '())]
                     [(set)
                      (for ([i 50])
                        (define k (K (+ 1000 i)))
                        (st-set! k i)
                        (set! present (cons (cons k i) present)))]
                     [(same)
                      ;; the key being inserted, added by the hash procedure
                      (st-set! (if (K? x) (K (K-id x)) (string-copy x)) 'inner)])))
               (K-id a))
             (lambda (a rec) 1)))
     (for ([i 200])
       (define k (if (and (eq? keys 'mixed) (even? i))
                     (string-append "key-" (number->string i))
                     (K i)))
       (set! others 0)
       ;; one action is enough; the keys after it see a quiet table
       (set! inserting (and (zero? fired) k))
       (st-set! k i)
       (set! inserting #f)
       (set! present (cons (cons k i) present)))
     (write (list fired
                  (= (st-count) (length present))
                  (= (st-entries) (length present))
                  (for/and ([p (in-list present)]) (equal? (st-ref (car p)) (cdr p)))
                  (for/and ([k (in-list absent)]) (eq? (st-ref k) 'none))))
     (void present absent)))

(define (run-rehash dir backend weakness action at keys)
  (define file (build-path dir "rehash.rkt"))
  (unless (file-exists? file)
    (call-with-output-file file (lambda (o) (write rehash-program o))))
  (define-values (p out in err)
    (subprocess #f #f #f (find-exe) (path->string file)
                (format "~s" backend) (format "~s" weakness) (format "~s" action) (format "~s" at)
                (format "~s" keys)))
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
  (define rehash-failures
    (for*/sum ([backend '(core fallback)]
               [weakness '(strong weak)]
               [action '(remove clear set same)]
               [at '(1 5)]
               [keys '(struct mixed)])
      (define got (run-rehash dir backend weakness action at keys))
      (cond
        [(equal? got '(0 (1 #t #t #t #t) ""))
         (printf "rehash ~a ~a ~a ~a ~a: ok\n" backend weakness action at keys)
         0]
        [else
         (printf "rehash ~a ~a ~a ~a ~a: FAILED, got ~s\n" backend weakness action at keys got)
         1])))
  (delete-directory/files dir)
  (set! failures (+ failures readonly-failures rehash-failures))
  (unless (zero? failures)
    (error 'swisstable-reentry "~a case(s) failed" failures)))

(require racket/file)
