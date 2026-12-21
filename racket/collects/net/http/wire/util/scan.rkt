#lang racket/base
;; PROTOTYPE (fast lane): an allocation-free scan of one HTTP/1.x request head. It accepts the
;; heads that the parser's fast path takes as plain (parser.rkt, fast-request-head) with an
;; origin-form target, and also a Connection of close, or of keep-alive in HTTP/1.0: no
;; Transfer-Encoding, Content-Length, Upgrade or Expect, one Host of a plain reg-name, every limit
;; respected, the same byte classes and line ends. It records offsets
;; into the caller's bytes in a reusable view instead of building a head: no bytes, fields or
;; events are allocated.
;;
;; (scan-request-head! v bs i end limits) returns
;;   an index: [i, index) is a plain head, and v describes it;
;;   'more: the bytes so far are a prefix of a head that may still be plain;
;;   'other: not a plain head (unusual, a body, or an error); the full parser must look at it.

(require racket/fixnum
         (only-in racket/unsafe/ops unsafe-bytes-ref unsafe-fx< unsafe-fx+ unsafe-fx= unsafe-fxand)
         "../../message/util/syntax.rkt"
         "limits.rkt"
         (submod "parser.rkt" fast))

(provide (struct-out rview)
         make-rview
         scan-request-head!)

;; bs: the bytes; method [ms, me); target [ts, te); path [ts, pe) (the target up to "?")
(struct rview ([bs #:mutable] [ms #:mutable] [me #:mutable] [ts #:mutable] [te #:mutable]
               [pe #:mutable] [version #:mutable] [keep-alive? #:mutable])
  #:authentic #:sealed)

(define (make-rview) (rview #"" 0 0 0 0 0 'http/1.1 #t))

(define (scan-request-head! v bs i0 end limits)
  (unless (and (fx<= 0 i0) (fx<= i0 end) (fx<= end (bytes-length bs)))
    (raise-arguments-error 'scan-request-head! "range outside the bytes" "start" i0 "end" end))
  ;; every index below is in [i0, end] of bs (checked above), and a byte indexes the 256 classes
  (define (run bit j)
    (let loop ([j j])
      (if (and (unsafe-fx< j end)
               (unsafe-fx= bit (unsafe-fxand bit (unsafe-bytes-ref byte-classes (unsafe-bytes-ref bs j)))))
          (loop (unsafe-fx+ j 1))
          j)))
  ;; empty lines before the request line are skipped (RFC 9112 §2.2), as the parser does
  (define i (let skip ([i i0])
              (if (and (fx< (fx+ i 1) end) (fx= (bytes-ref bs i) 13) (fx= (bytes-ref bs (fx+ i 1)) 10))
                  (skip (fx+ i 2))
                  i)))
  (define sp1 (run 1 i))
  (cond
    [(fx= sp1 end) 'more]
    [(not (and (fx> sp1 i) (fx= (bytes-ref bs sp1) 32))) 'other]
    [else
     (define sp2 (run 4 (fx+ sp1 1)))
     (cond
       [(fx= sp2 end) 'more]
       [(not (and (fx> sp2 (fx+ sp1 1)) (fx= (bytes-ref bs sp2) 32) (fx= (bytes-ref bs (fx+ sp1 1)) 47))) 'other]
       [(fx> (fx+ sp2 11) end) 'more]
       [else
        (define v0 (fx+ sp2 1))
        (define version (version-at bs v0))
        (cond
          [(not version) 'other]
          [(> (fx- (fx+ v0 8) i) (http-limits-request-line limits)) 'other]
          [else
           (set-rview-bs! v bs)
           (set-rview-ms! v i) (set-rview-me! v sp1)
           (set-rview-ts! v (fx+ sp1 1)) (set-rview-te! v sp2)
           (set-rview-pe! v (let q ([j (fx+ sp1 1)]) (if (or (fx= j sp2) (fx= (bytes-ref bs j) 63)) j (q (fx+ j 1)))))
           (set-rview-version! v version)
           (scan-fields v bs (fx+ v0 10) end run limits version)])])]))

;; the field lines from k to the empty line
(define (scan-fields v bs k end run limits version)
  (define line-limit (http-limits-field-line limits))
  (define bytes-limit (http-limits-header-bytes limits))
  (define count-limit (http-limits-field-count limits))
  ;; conn: 0 none, 1 keep-alive, 2 close
  (let loop ([k k] [count 0] [total 0] [hosts 0] [hs 0] [he 0] [conn 0])
    (cond
      [(fx>= (fx+ k 1) end) 'more]
      [(fx= (bytes-ref bs k) 13)
       (cond
         [(not (fx= (bytes-ref bs (fx+ k 1)) 10)) 'other]
         [(and (fx= hosts 1) (plain-host? bs hs he))
          (set-rview-keep-alive?! v (if (eq? version 'http/1.1) (not (fx= conn 2)) (fx= conn 1)))
          (fx+ k 2)]
         [else 'other])]
      [else
       (define colon (run 1 k))
       (cond
         [(fx= colon end) 'more]
         [(not (and (fx> colon k) (fx= (bytes-ref bs colon) 58))) 'other]
         [else
          (define vs (let skip ([j (fx+ colon 1)])
                       (if (and (fx< j end) (ows-byte? (bytes-ref bs j))) (skip (fx+ j 1)) j)))
          (define ve0 (run 8 vs))
          (cond
            [(fx>= (fx+ ve0 1) end) 'more]
            [(not (and (fx= (bytes-ref bs ve0) 13) (fx= (bytes-ref bs (fx+ ve0 1)) 10))) 'other]
            [else
             (define ve (let trim ([e ve0]) (if (and (fx> e vs) (ows-byte? (bytes-ref bs (fx- e 1)))) (trim (fx- e 1)) e)))
             (define len (fx- ve0 k))
             (define total* (fx+ total (fx+ len 2)))
             (define count* (fx+ count 1))
             (define class (let ([kn (known-field bs k colon)]) (and kn (known-class kn))))
             (cond
               [(not (and (fx<= len line-limit) (fx<= total* bytes-limit) (fx<= count* count-limit))) 'other]
               [(eq? class 'special) 'other]
               [(eq? class 'host) (loop (fx+ ve0 2) count* total* (fx+ hosts 1) vs ve conn)]
               [(eq? class 'connection)
                (define c (cond
                            [(range-ci=? bs vs ve #"keep-alive") 1]
                            [(range-ci=? bs vs ve #"close") 2]
                            [else #f]))
                ;; another Connection value (a list, an option) goes to the full parser
                (if (and c (or (fx= conn 0) (fx= conn c)))
                    (loop (fx+ ve0 2) count* total* hosts hs he c)
                    'other)]
               [else (loop (fx+ ve0 2) count* total* hosts hs he conn)])])])])))

;; [s, e) of bs is the lowercase ASCII bytes c, ignoring case
(define (range-ci=? bs s e c)
  (and (fx= (fx- e s) (bytes-length c))
       (let loop ([i s] [j 0])
         (or (fx= i e)
             (let ([b (bytes-ref bs i)])
               (and (fx= (if (fx<= 65 b 90) (fx+ b 32) b) (bytes-ref c j)) (loop (fx+ i 1) (fx+ j 1))))))))
