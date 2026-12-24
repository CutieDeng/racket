#lang racket/base
;; Request and response heads, and the fields whose meaning the server needs: the request target
;; and its four forms (RFC 9112 §3.2), Connection and persistence (RFC 9112 §9.3), Expect
;; (RFC 9110 §10.1.1), Upgrade (RFC 9110 §7.8), Host (RFC 9110 §7.2), Content-Type (RFC 9110 §8.3).

(require racket/fixnum
         "syntax.rkt"
         "headers.rkt")

(provide (struct-out http-request-head)
         (struct-out http-response-head)
         http-version?
         request-target-form
         http-request-head-path
         http-request-head-path/shared
         http-request-head-query
         http-request-head-host
         http-keep-alive?
         http-connection-tokens
         http-expectations
         http-expect-continue?
         http-upgrade-protocols
         (struct-out media-type)
         parse-media-type
         http-content-type
         parse-host)

;; method: bytes (a token); target: bytes; version: 'http/1.0 or 'http/1.1; headers: http-headers
(struct http-request-head (method target version headers) #:transparent
  #:sealed)

;; status: 100-999; reason: bytes
(struct http-response-head (version status reason headers) #:transparent
  #:sealed)

(define (http-version? v) (or (eq? v 'http/1.1) (eq? v 'http/1.0)))

;; 'origin, 'absolute, 'authority or 'asterisk, or #f when target fits none of the forms the method
;; allows: CONNECT takes authority-form only, "*" only with OPTIONS (RFC 9112 §3.2.3, §3.2.4)
(define (request-target-form method target)
  (define n (bytes-length target))
  (cond
    [(fx= n 0) #f]
    [(bytes=? method #"CONNECT") (and (authority-form? target) 'authority)]
    [(fx= (bytes-ref target 0) 47) 'origin]
    [(bytes=? target #"*") (and (bytes=? method #"OPTIONS") 'asterisk)]
    [(absolute-form? target) 'absolute]
    [else #f]))

;; host ":" port, no userinfo, nothing after the port
(define (authority-form? target)
  (define-values (host port) (parse-host target))
  (and host port #t))

;; scheme ":" ... with scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )
(define (absolute-form? target)
  (define n (bytes-length target))
  (define (alpha? b) (or (fx<= 65 b 90) (fx<= 97 b 122)))
  (and (alpha? (bytes-ref target 0))
       (let loop ([i 1])
         (and (fx< i n)
              (let ([b (bytes-ref target i)])
                (cond
                  [(fx= b 58) (fx> i 0)]
                  [(or (alpha? b) (fx<= 48 b 57) (fx= b 43) (fx= b 45) (fx= b 46)) (loop (fx+ i 1))]
                  [else #f]))))))

;; The path of an origin-form or absolute-form target, still percent-encoded: the part before "?"
;; ("/" when an absolute-form target has none); the target itself for the other forms.
(define (http-request-head-path head)
  (define t (http-request-head-target head))
  (case (request-target-form (http-request-head-method head) t)
    [(origin) (subbytes t 0 (or (index-of t 63 0) (bytes-length t)))]
    [(absolute)
     (define-values (authority path-start) (absolute-form-authority t))
     (define path-end (or (index-of t 63 path-start) (bytes-length t)))
     (if (fx= path-start path-end) #"/" (subbytes t path-start path-end))]
    [else t]))

;; Of an absolute-form target, still encoded: (values authority path-start). authority: the bytes
;; between "//" and the path, the query or the end, or #f when there is no "//"; path-start: the index
;; where the path, the query or nothing follows
(define (absolute-form-authority t)
  (define after-scheme (fx+ (index-of t 58 0) 1))
  (cond
    [(and (fx<= (fx+ after-scheme 2) (bytes-length t))
          (fx= (bytes-ref t after-scheme) 47) (fx= (bytes-ref t (fx+ after-scheme 1)) 47))
     (define s (fx+ after-scheme 2))
     (define e (or (index-of-any t s '(47 63)) (bytes-length t)))
     (values (subbytes t s e) e)]
    [else (values #f after-scheme)]))

;; http-request-head-path without the copy when an origin-form target has no query: the result may
;; be the target itself, so the caller must not mutate it (the router and the WebSocket dispatch;
;; README, "H12")
(define (http-request-head-path/shared head)
  (define t (http-request-head-target head))
  (if (and (fx> (bytes-length t) 0) (fx= (bytes-ref t 0) 47) (not (index-of t 63 0)))
      t
      (http-request-head-path head)))

;; the query (after the first "?", without it), or #f
(define (http-request-head-query head)
  (define t (http-request-head-target head))
  (case (request-target-form (http-request-head-method head) t)
    [(origin absolute)
     (define q (index-of t 63 0))
     (and q (subbytes t (fx+ q 1)))]
    [else #f]))

;; (values host port) that the request is for, or (values #f #f) when absent or not valid: from the
;; target when it has them (absolute-form and authority-form), which then counts and not the Host field
;; (RFC 9112 §3.2.2), otherwise from the Host field. An authority with userinfo is not valid.
(define (http-request-head-host head)
  (define t (http-request-head-target head))
  (define v (case (request-target-form (http-request-head-method head) t)
              [(absolute) (let-values ([(authority path-start) (absolute-form-authority t)]) authority)]
              [(authority) t]
              [else (http-headers-ref (http-request-head-headers head) #"host")]))
  (if v (parse-host v) (values #f #f)))

(define (index-of bs b start)
  (let loop ([i start])
    (cond
      [(fx= i (bytes-length bs)) #f]
      [(fx= (bytes-ref bs i) b) i]
      [else (loop (fx+ i 1))])))

(define (index-of-any bs start choices)
  (let loop ([i start])
    (cond
      [(fx= i (bytes-length bs)) #f]
      [(memv (bytes-ref bs i) choices) i]
      [else (loop (fx+ i 1))])))

;; ---- Connection, persistence, Expect, Upgrade

(define (head-version head)
  (if (http-request-head? head) (http-request-head-version head) (http-response-head-version head)))

(define (head-headers head)
  (if (http-request-head? head) (http-request-head-headers head) (http-response-head-headers head)))

;; connection options, lower-cased
(define (http-connection-tokens headers) (http-headers-tokens headers #"connection"))

;; Whether the connection persists after this message as far as the message says (RFC 9112 §9.3):
;; HTTP/1.1 unless Connection has "close"; HTTP/1.0 only with "keep-alive" and without "close".
(define (http-keep-alive? head)
  (define opts (http-connection-tokens (head-headers head)))
  (and (not (member #"close" opts))
       (or (eq? (head-version head) 'http/1.1) (and (member #"keep-alive" opts) #t))))

;; the expectations of a request, lower-cased (RFC 9110 §10.1.1)
(define (http-expectations head) (http-headers-tokens (http-request-head-headers head) #"expect"))

;; an HTTP/1.1 request that expects 100-continue; a server ignores it in HTTP/1.0 (RFC 9110 §10.1.1)
(define (http-expect-continue? head)
  (and (eq? (http-request-head-version head) 'http/1.1)
       (member #"100-continue" (http-expectations head))
       #t))

;; the protocols of Upgrade, lower-cased (RFC 9110 §7.8 compares protocol names without case)
(define (http-upgrade-protocols headers) (http-headers-tokens headers #"upgrade"))

;; ---- Content-Type

;; type, subtype: lower-case bytes; params: list of (cons name value), names lower-cased, values with
;; quoting undone
(struct media-type (type subtype params) #:transparent
  #:sealed)

;; media-type = type "/" subtype parameters (RFC 9110 §8.3.1, §5.6.6), or #f
(define (parse-media-type bs)
  (define end (bytes-length bs))
  (define (token-end i) (if (and (fx< i end) (tchar? (bytes-ref bs i))) (token-end (fx+ i 1)) i))
  (define s (skip-ows bs 0 end))
  (define te (token-end s))
  (and (fx> te s) (fx< te end) (fx= (bytes-ref bs te) 47)
       (let* ([ss (fx+ te 1)] [se (token-end ss)])
         (and (fx> se ss)
              (let ([params (parse-parameters bs se end token-end)])
                (and params
                     (media-type (ascii-downcase bs s te) (ascii-downcase bs ss se) params)))))))

;; parameters = *( OWS ";" OWS [ parameter ] ); parameter = name "=" ( token / quoted-string )
(define (parse-parameters bs i end token-end)
  (let loop ([i i] [acc '()])
    (define j (skip-ows bs i end))
    (cond
      [(fx= j end) (reverse acc)]
      [(not (fx= (bytes-ref bs j) 59)) #f]
      [else
       (define ns (skip-ows bs (fx+ j 1) end))
       (define ne (token-end ns))
       (cond
         [(fx= ne ns) (loop ns acc)]
         [(not (and (fx< ne end) (fx= (bytes-ref bs ne) 61))) #f]
         [else
          (define vs (fx+ ne 1))
          (define-values (q qnext) (parse-quoted-string bs vs end))
          (cond
            [q (loop qnext (cons (cons (ascii-downcase bs ns ne) q) acc))]
            [else
             (define ve (token-end vs))
             (and (fx> ve vs) (loop ve (cons (cons (ascii-downcase bs ns ne) (subbytes bs vs ve)) acc)))])])])))

(define (http-content-type headers)
  (define v (http-headers-ref headers #"content-type"))
  (and v (parse-media-type v)))

;; ---- Host

;; Host = uri-host [ ":" port ] (RFC 9110 §7.2, RFC 3986 §3.2.2). (values host port): host as given
;; (an IPv6 literal keeps its brackets), port an integer up to 65535 or #f when absent; (values #f #f)
;; when bs is not valid. An empty host is valid in the grammar.
(define (parse-host bs)
  (define n (bytes-length bs))
  (define (port-at i)
    (cond
      [(fx= i n) (values #t #f)]
      [(fx= (bytes-ref bs i) 58)
       (define p (parse-decimal bs (fx+ i 1) n #:max-digits 5))
       (if (and p (<= p 65535)) (values #t p) (values #f #f))]
      [else (values #f #f)]))
  (cond
    [(and (fx> n 0) (fx= (bytes-ref bs 0) 91))
     (define close (index-of bs 93 1))
     (cond
       [(and close (for/and ([b (in-bytes bs 1 close)]) (ip-literal-byte? b)) (fx> close 1))
        (define-values (ok? port) (port-at (fx+ close 1)))
        (if ok? (values (subbytes bs 0 (fx+ close 1)) port) (values #f #f))]
       [else (values #f #f)])]
    [else
     (define colon (or (index-of bs 58 0) n))
     (cond
       [(for/and ([b (in-bytes bs 0 colon)]) (reg-name-byte? b))
        (define-values (ok? port) (port-at colon))
        (if ok? (values (subbytes bs 0 colon) port) (values #f #f))]
       [else (values #f #f)])]))

;; unreserved / pct-encoded / sub-delims (the "%" of pct-encoded is let through without checking the
;; two hex digits that follow)
(define (reg-name-byte? b)
  (or (fx<= 97 b 122) (fx<= 65 b 90) (fx<= 48 b 57)
      (memv b '(45 46 95 126 37 33 36 38 39 40 41 42 43 44 59 61))
      #f))

;; IPv6address / IPvFuture characters inside brackets
(define (ip-literal-byte? b)
  (or (reg-name-byte? b) (fx= b 58)))
