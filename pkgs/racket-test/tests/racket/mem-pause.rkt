#lang racket/base
;; Custodian memory limits: what is charged, how late a limit is noticed,
;; and what happens to threads and custodian boxes when it is. Seeded
;; from the probe used to write the feat-mem-pause design (E-items);
;; the T-items assert the feat-mem-pause behavior as it lands.
;;
;; Runs in its own process and peaks around 1.2 GB:
;;   racket mem-pause.rkt --baseline     report every E-item once
;;   racket mem-pause.rkt --e8 N         E8 N times per combination, with distribution
;;   racket mem-pause.rkt --e8-host-heap MB ...  E8 while the host retains MB
;;   racket mem-pause.rkt --only ID ...  report only the named E-items
;; Each item gives up after 20 s; past the 1.2 GB safety valve the item
;; is reclaimed and reported as `safety-valve`.

(require racket/list
         racket/string)

(define MB (* 1024 1024))
(define SAFETY (* 1200 MB))
(define MAX-S 20)

(define (gc!) (collect-garbage) (collect-garbage) (collect-garbage))
(define (mb n) (quotient n MB))

(define (row id what . kvs)
  (printf "~a  ~a\n    ~a\n" id what
          (string-join (let loop ([kvs kvs])
                         (if (null? kvs)
                             null
                             (cons (format "~a=~a" (car kvs) (cadr kvs)) (loop (cddr kvs)))))
                       "  "))
  (flush-output))

;; Waits until `c` is shut down, `t` is dead, the time limit, or the
;; safety valve; returns (values outcome ms peak-bytes)
(define (watch c t)
  (define t0 (current-inexact-milliseconds))
  (let loop ([peak 0])
    (define m (current-memory-use))
    (define pk (max peak m))
    (define (done how) (values how (round (- (current-inexact-milliseconds) t0)) pk))
    (cond
      [(custodian-shut-down? c) (done 'limit-shutdown)]
      [(thread-dead? t) (done 'thread-ended)]
      [(> m SAFETY) (custodian-shutdown-all c) (kill-thread t) (done 'safety-valve)]
      [(> (- (current-inexact-milliseconds) t0) (* 1000 MAX-S))
       (custodian-shutdown-all c) (kill-thread t) (done 'timeout)]
      [else (sync/timeout 0.005 never-evt) (loop pk)])))

(define (limited-custodian limit-mb)
  (define c (make-custodian))
  (custodian-limit-memory c (* limit-mb MB) c)
  c)

(define (in-custodian c make-thread thunk)
  (parameterize ([current-custodian c])
    (make-thread thunk)))

(define (grow! b) (set-box! b (cons (make-bytes 100000) (unbox b))))

;; ----------------------------------------
;; E-items (current behavior)

;; E1: allocations reachable only from the limited thread
(define (e1)
  (gc!)
  (define base (current-memory-use))
  (define c (limited-custodian 64))
  (define t (in-custodian c thread (lambda () (let loop ([acc '()]) (loop (cons (make-bytes 100000) acc))))))
  (define-values (how ms peak) (watch c t))
  (row "E1" "allocations reachable only from the limited thread, limit 64 MB"
       'outcome how 'ms ms 'peak-over-base-MB (mb (- peak base)) 'thread-dead (thread-dead? t)))

;; E2: allocations stored in a plain box that the host holds
(define (e2)
  (gc!)
  (define store (box '()))
  (define base (current-memory-use))
  (define c (limited-custodian 64))
  (define t (in-custodian c thread (lambda () (let loop () (grow! store) (loop)))))
  (define-values (how ms peak) (watch c t))
  (row "E2" "allocations stored in a plain box the host holds, limit 64 MB"
       'outcome how 'ms ms 'peak-over-base-MB (mb (- peak base)))
  (set-box! store '()))

;; E3: `thread/suspend-to-kill` under a limit, then resumed with a new custodian
(define (e3)
  (gc!)
  (define c (limited-custodian 64))
  (define result (make-channel))
  (define t (in-custodian c thread/suspend-to-kill
                          (lambda ()
                            (let loop ([acc '()] [n 0])
                              (if (< n 3000)
                                  (loop (cons (make-bytes 100000) acc) (add1 n))
                                  (channel-put result (list 'done (length acc))))))))
  (define-values (how ms peak) (watch c t))
  (row "E3a" "thread/suspend-to-kill under limit 64 MB"
       'outcome how 'ms ms 'thread-dead (thread-dead? t) 'thread-running (thread-running? t))
  (define c2 (limited-custodian 768))
  (thread-resume t c2)
  (row "E3b" "same thread resumed with a new custodian (limit 768 MB)"
       'result (sync/timeout MAX-S result) 'new-custodian-shut-down (custodian-shut-down? c2))
  (custodian-shutdown-all c2))

;; E6: allocations stored in a custodian box of the limited custodian,
;; held strongly by the host
(define (e6)
  (gc!)
  (define c (limited-custodian 64))
  (define cb (make-custodian-box c (box '())))
  (define t (in-custodian c thread
                          (lambda ()
                            (let loop ()
                              (define b (custodian-box-value cb))
                              (when b (grow! b))
                              (loop)))))
  (define-values (how ms peak) (watch c t))
  (row "E6" "allocations stored in a custodian box of the limited custodian, held by the host"
       'outcome how 'ms ms))

;; E7: E6 + `thread/suspend-to-kill`: the shutdown clears the box
(define (e7)
  (gc!)
  (define c (limited-custodian 64))
  (define cb (make-custodian-box c (box '())))
  (define done (make-channel))
  (define t (in-custodian c thread/suspend-to-kill
                          (lambda ()
                            (let loop ([n 0])
                              (cond
                                [(>= n 9000) (channel-put done (list 'done n))]
                                [(custodian-box-value cb)
                                 => (lambda (b) (grow! b) (loop (add1 n)))]
                                [else (channel-put done (list 'page-data-gone-after n))])))))
  (define-values (how ms peak) (watch c t))
  (row "E7a" "E6 + thread/suspend-to-kill, after the limit"
       'outcome how 'thread-dead (thread-dead? t)
       'box-value (if (custodian-box-value cb) 'present 'cleared))
  (define c2 (make-custodian))
  (thread-resume t c2)
  (row "E7b" "the thread resumed with a new custodian sees" 'result (sync/timeout MAX-S done))
  (custodian-shutdown-all c2))

;; E16: a running limited thread whose data is reachable only through
;; its own continuation marks; E16a (local variable) is the control
(define p (make-parameter #f))
(define e16-trials
  (list (list "E16a" "data in a local variable"
              (lambda ()
                (define b (box '()))
                (let loop () (grow! b) (loop) (void (unbox b)))))
        (list "E16b" "data only in a continuation mark"
              (lambda ()
                (with-continuation-mark 'k (box '())
                  (let loop () (grow! (continuation-mark-set-first #f 'k)) (loop) (void)))))
        (list "E16c" "data only through parameterize"
              (lambda ()
                (parameterize ([p (box '())])
                  (let loop () (grow! (p)) (loop) (void)))))))

(define (e16 [ids '("E16a" "E16b" "E16c")])
  (for ([trial (in-list e16-trials)]
        #:when (member (car trial) ids))
    (gc!)
    (define c (limited-custodian 64))
    (define t (in-custodian c thread (caddr trial)))
    (define-values (how ms peak) (watch c t))
    (row (car trial) (format "running limited thread, limit 64 MB: ~a" (cadr trial))
         'outcome how 'ms ms)))

;; E8: retained at detection, relative to the limit
(define (e8-once lim obj)
  (gc!)
  (define c (limited-custodian lim))
  (define count (box 0))
  (define cap (quotient (* 1000 MB) obj))
  (define t (in-custodian c thread/suspend-to-kill
                          (lambda ()
                            (let loop ([acc '()] [n 0])
                              (set-box! count n)
                              (when (< n cap)
                                (loop (cons (make-bytes obj) acc) (add1 n)))))))
  (define-values (how ms peak) (watch c t))
  (define retained (* (unbox count) obj))
  (kill-thread t)
  (values how ms retained))

(define e8-combinations '((64 100000) (64 1000) (256 100000) (256 1000)))

(define (ratio retained lim) (/ (round (* 100 (/ retained (* lim MB)))) 100.0))

(define (e8)
  (for ([combo (in-list e8-combinations)])
    (define-values (how ms retained) (apply e8-once combo))
    (row "E8" (format "retained at detection, limit ~a MB, objects of ~a B" (car combo) (cadr combo))
         'outcome how 'ms ms 'retained-MB (mb retained) 'ratio-to-limit (ratio retained (car combo)))))

(define (e8-distribution n)
  (for ([combo (in-list e8-combinations)])
    (define lim (car combo))
    (define runs (for/list ([i (in-range n)])
                   (define-values (how ms retained) (apply e8-once combo))
                   (list how ms (ratio retained lim))))
    (define ratios (sort (map caddr runs) <))
    (define mss (sort (map cadr runs) <))
    (define outcomes (remove-duplicates (map car runs)))
    (define (median l) (list-ref l (quotient (length l) 2)))
    (row "E8" (format "~a runs, limit ~a MB, objects of ~a B" n lim (cadr combo))
         'outcomes outcomes
         'ratio-min (first ratios) 'ratio-median (median ratios) 'ratio-max (last ratios)
         'ms-median (median mss) 'ms-max (last mss)
         'ratios ratios)))

;; E8 against the host's own live heap: the next major GC (where limits
;; are checked) is scheduled relative to the live size, so the overshoot
;; depends on how much the host retains, not on the limit
(define (e8-host-heap ballast-mbs)
  (for ([ballast-mb (in-list ballast-mbs)])
    (define ballast (for/list ([i (in-range (* 10 ballast-mb))]) (make-bytes 100000)))
    (gc!)
    (for ([combo (in-list e8-combinations)])
      (define-values (how ms retained) (apply e8-once combo))
      (row "E8h" (format "host retains ~a MB, limit ~a MB, objects of ~a B" ballast-mb (car combo) (cadr combo))
           'outcome how 'ms ms 'retained-MB (mb retained) 'ratio-to-limit (ratio retained (car combo))))
    (void (length ballast))))

;; ----------------------------------------

(define e-items
  (list (cons "E1" e1) (cons "E2" e2) (cons "E3" e3) (cons "E6" e6) (cons "E7" e7)
        (cons "E16a" (lambda () (e16 '("E16a"))))
        (cons "E16b" (lambda () (e16 '("E16b"))))
        (cons "E16c" (lambda () (e16 '("E16c"))))
        (cons "E8" e8)))

(module+ main
  (define args (vector->list (current-command-line-arguments)))
  (printf "Racket ~a [~a], ~a\n" (version) (system-type 'vm) (system-type 'machine))
  (cond
    [(member "--e8" args)
     => (lambda (l) (e8-distribution (string->number (cadr l))))]
    [(member "--e8-host-heap" args)
     => (lambda (l) (e8-host-heap (map string->number (cdr l))))]
    [(member "--only" args)
     => (lambda (l)
          (for ([id (in-list (cdr l))])
            ((cdr (or (assoc id e-items) (error 'mem-pause "unknown item: ~a" id))))))]
    [else
     (for ([item (in-list e-items)])
       ((cdr item)))]))
