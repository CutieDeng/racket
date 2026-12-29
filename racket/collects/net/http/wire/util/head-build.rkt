#lang racket/base
;; One pass over a request head that builds it: the parser's way for a head that arrives whole and has
;; nothing unusual in it (parser.rkt; README, "H10" and "H24"). It shares the matchers of head-match.rkt with
;; scan.rkt, which only records offsets.
;;
;; (build-request-head bs i end limits) -> (values x next), where [i, next) is the head and x is
;;   an http-request-head: a plain head;
;;   a scanned-head: one that is not plain, with its parts, which the parser has still to judge;
;;   #f: the line-by-line parser must look at these bytes (not complete, unusual, or an error).
;; It accepts: a request line of a token, SP, a request target, SP and HTTP/1.x; field lines of a token, a
;; colon and a value of field-vchar, SP and HTAB; CRLF line ends; every limit respected; no empty line before
;; the request line. What it accepts the line-by-line parser accepts as the same head.
;;
;; A head is plain when it has none of the fields that change framing or the connection
;; (Transfer-Encoding, Content-Length, Upgrade, Expect, a Connection other than an HTTP/1.1 keep-alive) and
;; one Host of letters, digits, "-" and "." with an optional port: no content, and nothing left to check.

(require racket/fixnum
         "../../message/util/syntax.rkt"
         "../../message/util/headers.rkt"
         "../../message/util/message.rkt"
         "head-match.rkt"
         "limits.rkt")

;; Unchecked operations in this module, as in scan.rkt: build-request-head checks its arguments, and then
;; every index below is in [i, end] of bs, and read only where it is less than end.
(#%declare #:unsafe)

(provide build-request-head
         (struct-out scanned-head)
         common-methods)

;; fields: list of http-field, the last one first; count: how many; size: of their lines, with the line ends
(struct scanned-head (method target version fields count size)
  #:authentic #:sealed)

(define (build-request-head bs i end limits)
  (unless (and (bytes? bs) (fixnum? i) (fixnum? end) (http-limits? limits))
    (raise-arguments-error 'build-request-head "expected bytes, two indices and limits"
                           "bytes" bs "start" i "end" end "limits" limits))
  (unless (and (fx<= 0 i) (fx<= i end) (fx<= end (bytes-length bs)))
    (raise-arguments-error 'build-request-head "range outside the bytes" "start" i "end" end))
  (define sp1 (span 1 bs i end))
  (cond
    [(not (and (fx< i sp1) (fx< sp1 end) (fx= (bytes-ref bs sp1) 32))) (values #f i)]
    [else
     (define ts (fx+ sp1 1))
     (define te (span 4 bs ts end))
     (cond
       [(not (and (fx< ts te) (fx<= (fx+ te 11) end) (fx= (bytes-ref bs te) 32))) (values #f i)]
       [else
        (define v (fx+ te 1))
        (define version (version-at bs v))
        (cond
          [(not (and version (<= (fx- (fx+ v 8) i) (http-limits-request-line limits)))) (values #f i)]
          [else
           (define method (method-at bs i sp1))
           (define target (subbytes bs ts te))
           (if (or (and (fx= (bytes-ref bs ts) 47) (not (eq? method CONNECT)))
                   (request-target-form method target))
               (build-fields bs (fx+ v 10) end limits method target version)
               (values #f i))])])]))

;; ---- the method

(define CONNECT #"CONNECT")
(define common-methods (list #"GET" #"POST" #"PUT" #"DELETE" #"HEAD" #"OPTIONS" #"PATCH" CONNECT #"TRACE"))

;; one of common-methods itself, or new bytes
(define (method-at bs s e)
  (let loop ([ms common-methods])
    (cond
      [(null? ms) (subbytes bs s e)]
      [(same? bs s e (car ms)) (car ms)]
      [else (loop (cdr ms))])))

;; [s, e) of bs is the bytes of c
(define (same? bs s e c)
  (and (fx= (fx- e s) (bytes-length c))
       (let loop ([i s] [j 0])
         (or (fx= i e) (and (fx= (bytes-ref bs i) (bytes-ref c j)) (loop (fx+ i 1) (fx+ j 1)))))))

;; ---- the fields

;; The field lines from k0 to the empty line. host?: whether there was a Host; plain?: whether nothing yet
;; keeps the head from being plain
(define (build-fields bs k0 end limits method target version)
  (define line-limit (http-limits-field-line limits))
  (define size-limit (http-limits-header-bytes limits))
  (define count-limit (http-limits-field-count limits))
  (let loop ([k k0] [fields '()] [count 0] [host? #f] [plain? #t])
    (cond
      [(fx>= (fx+ k 1) end) (values #f k0)]
      [(fx= (bytes-ref bs k) 13)
       (cond
         [(not (fx= (bytes-ref bs (fx+ k 1)) 10)) (values #f k0)]
         [(and host? plain?)
          (values (http-request-head method target version (parsed-fields->http-headers (reverse fields))) (fx+ k 2))]
         [else (values (scanned-head method target version fields count (fx- k k0)) (fx+ k 2))])]
      [else
       (define colon (span 1 bs k end))
       (cond
         [(not (and (fx< k colon) (fx< colon end) (fx= (bytes-ref bs colon) 58))) (values #f k0)]
         [else
          (define known (known-field bs k colon))
          (define class (and known (known-class known)))
          (define vs (let skip ([j (fx+ colon 1)])
                       (if (and (fx< j end) (ows? (bytes-ref bs j))) (skip (fx+ j 1)) j)))
          ;; the end of the reg-name of a Host; its bytes are in the class of a field value
          (define he (if (eq? class 'host) (span 32 bs vs end) vs))
          (define ve0 (span 8 bs he end))
          (define next (fx+ ve0 2))
          (define count* (fx+ count 1))
          (cond
            [(not (and (fx<= next end)
                       (fx= (bytes-ref bs ve0) 13) (fx= (bytes-ref bs (fx+ ve0 1)) 10)
                       (<= (fx- ve0 k) line-limit)
                       (<= (fx- next k0) size-limit)
                       (<= count* count-limit)))
             (values #f k0)]
            [else
             (define ve (let trim ([e ve0]) (if (and (fx> e vs) (ows? (bytes-ref bs (fx- e 1)))) (trim (fx- e 1)) e)))
             (define value (subbytes bs vs ve))
             (define field
               (cond
                 [(not known) (let ([name (subbytes bs k colon)]) (http-field (ascii-downcase/shared name) name value))]
                 [(known-spelling? bs k known) (http-field (known-key known) (known-name known) value)]
                 [else (http-field (known-key known) (subbytes bs k colon) value)]))
             (loop next (cons field fields) count*
                   (or host? (eq? class 'host))
                   (and plain?
                        (case class
                          [(#f) #t]
                          [(host) (and (not host?) (plain-port? bs he ve))]
                          ;; it says what the version already means (README, "H12"); in HTTP/1.0 it makes the
                          ;; connection persist, which the parser works out
                          [(connection) (and (eq? version 'http/1.1) (fx= (fx- ve vs) 10)
                                             (ascii-ci-at? bs vs #"keep-alive"))]
                          [else #f])))])])])))

;; ---- known field names

;; key: the name in lower case; name: its usual spelling; class: as in field-classes, or #f
(struct known (key name class)
  #:authentic #:sealed)

;; for names of 1 to 31 bytes, by the length and the first letter: one entry in most slots, so a lookup
;; compares one name
(define (known-slot n b0) (fx+ (fx* n 32) (fxand b0 31)))

(define known-fields
  (let ([v (make-vector 1024 '())])
    (for ([name (in-list '(#"Host" #"User-Agent" #"Accept" #"Accept-Encoding" #"Accept-Language"
                           #"Connection" #"Content-Length" #"Content-Type" #"Transfer-Encoding" #"Cookie"
                           #"Authorization" #"Cache-Control" #"Upgrade" #"Origin" #"Referer" #"Expect"
                           #"If-None-Match" #"If-Modified-Since" #"Pragma" #"Range" #"TE" #"Keep-Alive"
                           #"Sec-WebSocket-Key" #"Sec-WebSocket-Version" #"Sec-WebSocket-Protocol"
                           #"Sec-WebSocket-Extensions" #"X-Forwarded-For" #"X-Request-Id"))])
      (define key (bytes->immutable-bytes (ascii-downcase name)))
      (define class (let ([c (assoc key field-classes)]) (and c (cdr c))))
      (define i (known-slot (bytes-length name) (bytes-ref name 0)))
      (vector-set! v i (cons (known key name class) (vector-ref v i))))
    v))

;; the known field whose name, in any spelling, is [s, e), or #f
(define (known-field bs s e)
  (define n (fx- e s))
  (and (fx< n 32)
       (let loop ([ks (vector-ref known-fields (known-slot n (bytes-ref bs s)))])
         (cond
           [(null? ks) #f]
           [(let ([key (known-key (car ks))])
              (and (fx= n (bytes-length key))
                   (let same ([i s] [j 0])
                     (or (fx= i e)
                         (let ([b (bytes-ref bs i)] [c (bytes-ref key j)])
                           (and (or (fx= b c) (fx= (if (and (fx<= 65 b) (fx<= b 90)) (fx+ b 32) b) c))
                                (same (fx+ i 1) (fx+ j 1))))))))
            (car ks)]
           [else (loop (cdr ks))]))))

;; whether the name at s, which is that of k in some spelling, has the usual one
(define (known-spelling? bs s k)
  (define name (known-name k))
  (define n (bytes-length name))
  (let loop ([j 0])
    (or (fx= j n) (and (fx= (bytes-ref bs (fx+ s j)) (bytes-ref name j)) (loop (fx+ j 1))))))
