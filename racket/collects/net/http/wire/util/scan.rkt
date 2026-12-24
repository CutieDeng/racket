#lang racket/base
;; PROTOTYPE (fast lane): an allocation-free scan of one HTTP/1.x request head. It accepts the
;; heads that the parser's fast path takes as plain (parser.rkt, fast-request-head) with an
;; origin-form target, and also a Connection of close, or of keep-alive in HTTP/1.0: no
;; Transfer-Encoding, Content-Length, Upgrade or Expect, a method other than CONNECT (whose target is
;; never origin-form), one Host of a plain reg-name, every limit
;; respected, the same byte classes and line ends. It records offsets
;; into the caller's bytes in a reusable view instead of building a head: no bytes, fields or
;; events are allocated.
;;
;; (scan-request-head! v bs i end limits) returns
;;   an index: [i, index) is a plain head, and v describes it;
;;   'more: the bytes so far are a prefix of a head that may still be plain;
;;   'other: not a plain head (unusual, a body, or an error); the full parser must look at it.

(require (for-syntax racket/base)
         racket/fixnum
         "../../message/util/syntax.rkt"
         "head-match.rkt"
         "limits.rkt")

;; Unchecked fixnum, bytes and struct operations in this module: scan-request-head! checks its
;; arguments, and then every index below is in [i0, end] of bs, and read only where it is less than
;; end. What the operations cost: README, "H18".
(#%declare #:unsafe)

(provide (struct-out rview)
         make-rview
         scan-request-head!)

;; bs: the bytes; method [ms, me); target [ts, te); path [ts, pe) (the target up to "?")
(struct rview ([bs #:mutable] [ms #:mutable] [me #:mutable] [ts #:mutable] [te #:mutable]
               [pe #:mutable] [version #:mutable] [keep-alive? #:mutable])
  #:authentic #:sealed)

(define (make-rview) (rview #"" 0 0 0 0 0 'http/1.1 #t))

(define (scan-request-head! v bs i0 end limits)
  (unless (and (rview? v) (bytes? bs) (fixnum? i0) (fixnum? end) (http-limits? limits))
    (raise-arguments-error 'scan-request-head! "expected a view, bytes, two indices and limits"
                           "view" v "bytes" bs "start" i0 "end" end "limits" limits))
  (unless (and (fx<= 0 i0) (fx<= i0 end) (fx<= end (bytes-length bs)))
    (raise-arguments-error 'scan-request-head! "range outside the bytes" "start" i0 "end" end))
  ;; empty lines before the request line are skipped (RFC 9112 §2.2), as the parser does
  (define i (let skip ([i i0])
              (if (and (fx< (fx+ i 1) end) (fx= (bytes-ref bs i) 13) (fx= (bytes-ref bs (fx+ i 1)) 10))
                  (skip (fx+ i 2))
                  i)))
  (define sp1 (span 1 bs i end))
  (define ts (fx+ sp1 1))
  (cond
    [(fx= sp1 end) 'more]
    [(not (and (fx> sp1 i) (fx= (bytes-ref bs sp1) 32))) 'other]
    [(and (fx= (fx- sp1 i) 7) (connect? bs i)) 'other]
    [else
     (define pe (span 16 bs ts end))
     (define sp2 (if (and (fx< pe end) (fx= (bytes-ref bs pe) 63)) (span 4 bs pe end) pe))
     (cond
       [(fx= sp2 end) 'more]
       [(not (and (fx> sp2 ts) (fx= (bytes-ref bs sp2) 32) (fx= (bytes-ref bs ts) 47))) 'other]
       [(fx> (fx+ sp2 11) end) 'more]
       [else
        (define v0 (fx+ sp2 1))
        (define version (version-at bs v0))
        (cond
          [(not version) 'other]
          [(> (fx- (fx+ v0 8) i) (http-limits-request-line limits)) 'other]
          [else
           ;; a store of a pointer costs a record for the collector; these two rarely change
           (unless (eq? bs (rview-bs v)) (set-rview-bs! v bs))
           (unless (eq? version (rview-version v)) (set-rview-version! v version))
           (set-rview-ms! v i) (set-rview-me! v sp1)
           (set-rview-ts! v ts) (set-rview-te! v sp2) (set-rview-pe! v pe)
           (scan-fields v bs (fx+ v0 10) end limits)])])]))

;; the seven bytes at i are CONNECT
(define (connect? bs i)
  (and (fx= (bytes-ref bs i) 67) (fx= (bytes-ref bs (fx+ i 1)) 79) (fx= (bytes-ref bs (fx+ i 2)) 78)
       (fx= (bytes-ref bs (fx+ i 3)) 78) (fx= (bytes-ref bs (fx+ i 4)) 69) (fx= (bytes-ref bs (fx+ i 5)) 67)
       (fx= (bytes-ref bs (fx+ i 6)) 84)))

;; The field lines from k0 to the empty line. Most requests have Host and Connection: keep-alive, so
;; those are compared first and the class span goes on behind them: it need not read them again,
;; because their bytes are in the class.
(define (scan-fields v bs k0 end limits)
  (define line-limit (http-limits-field-line limits))
  ;; hc, he: in the value of the last Host, the end of the reg-name and of the value;
  ;; conn: 0 none, 1 keep-alive, 2 close
  (let loop ([k k0] [count 0] [hosts 0] [hc 0] [he 0] [conn 0])
    (cond
      [(fx>= (fx+ k 1) end) 'more]
      [(fx= (bytes-ref bs k) 13)
       (cond
         [(not (fx= (bytes-ref bs (fx+ k 1)) 10)) 'other]
         [(and (fx= hosts 1) (plain-port? bs hc he))
          (set-rview-keep-alive?! v (if (eq? (rview-version v) 'http/1.1) (not (fx= conn 2)) (fx= conn 1)))
          (fx+ k 2)]
         [else 'other])]
      [else
       (define name-end (cond
                          [(at? bs k end #"host") (fx+ k 4)]
                          [(at? bs k end #"connection") (fx+ k 10)]
                          [else k]))
       (define colon (span 1 bs name-end end))
       (cond
         [(fx= colon end) 'more]
         [(not (and (fx> colon k) (fx= (bytes-ref bs colon) 58))) 'other]
         [else
          (define class (cond
                          [(or (fx= name-end k) (not (fx= colon name-end))) (field-class bs k colon)]
                          [(fx= (fx- colon k) 4) 'host]
                          [else 'connection]))
          (define vs (let skip ([j (fx+ colon 1)])
                       (if (and (fx< j end) (ows? (bytes-ref bs j))) (skip (fx+ j 1)) j)))
          ;; the end of the part of the value that is known already
          (define known (cond
                          [(eq? class 'host) (span 32 bs vs end)]
                          [(and (eq? class 'connection) (at? bs vs end #"keep-alive")) (fx+ vs 10)]
                          [else vs]))
          (define ve0 (span 8 bs known end))
          (define next (fx+ ve0 2))
          (define count* (fx+ count 1))
          (cond
            [(fx> next end) 'more]
            [(not (and (fx= (bytes-ref bs ve0) 13) (fx= (bytes-ref bs (fx+ ve0 1)) 10))) 'other]
            [(not (and (<= (fx- ve0 k) line-limit)
                       ;; the field lines so far, with their line ends
                       (<= (fx- next k0) (http-limits-header-bytes limits))
                       (<= count* (http-limits-field-count limits))))
             'other]
            [(not class) (loop next count* hosts hc he conn)]
            [else
             (define ve (let trim ([e ve0]) (if (and (fx> e vs) (ows? (bytes-ref bs (fx- e 1)))) (trim (fx- e 1)) e)))
             (cond
               [(eq? class 'host) (loop next count* (fx+ hosts 1) known ve conn)]
               [(eq? class 'connection)
                (define c (cond
                            [(and (fx> known vs) (fx= known ve)) 1]
                            [(and (fx= (fx- ve vs) 5) (ascii-ci-at? bs vs #"close")) 2]
                            [else 0]))
                ;; another Connection value (a list, an option) goes to the full parser
                (if (and (not (fx= c 0)) (or (fx= conn 0) (fx= conn c)))
                    (loop next count* hosts hc he c)
                    'other)]
               [else 'other])])])])))

;; lit, ignoring case, is at s and ends by end
(define-syntax (at? stx)
  (syntax-case stx ()
    [(_ bs s end lit)
     #`(and (fx<= (fx+ s #,(bytes-length (syntax-e #'lit))) end) (ascii-ci-at? bs s lit))]))

(define-syntax-rule (ows? e) (let ([b e]) (or (fx= b 32) (fx= b 9))))

;; [colon, e) of bs, behind the reg-name of a Host value, is empty, or ":" and a port of 1 to 5
;; digits, up to 65535; with the reg-name it is what the parser's plain-host? takes
(define (plain-port? bs colon e)
  (or (fx= colon e)
      (and (fx= (bytes-ref bs colon) 58)
           (fx<= 2 (fx- e colon))
           (fx<= (fx- e colon) 6)
           (let loop ([i (fx+ colon 1)] [n 0])
             (if (fx= i e)
                 (fx<= n 65535)
                 (let ([d (fx- (bytes-ref bs i) 48)])
                   (and (fx<= 0 d) (fx<= d 9) (loop (fx+ i 1) (fx+ (fx* n 10) d)))))))))
