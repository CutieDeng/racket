#lang racket/base
;; Where a message body ends (RFC 9112 §6). Requests are judged strictly, because a front end and
;; this server reading one request two ways is request smuggling (RFC 9112 §6.3, §11.2):
;;  - Transfer-Encoding together with Content-Length: 400 (RFC 9112 §6.1 allows rejecting);
;;  - Transfer-Encoding in an HTTP/1.0 request: 400 (§6.1: the framing is faulty);
;;  - chunked not the last coding, more than once, or with a parameter: 400 (§6.3 item 4, §7; §7.1
;;    defines none for it, and a peer that drops it would read another framing than one that does not);
;;  - a coding other than chunked: 501 (§6.1);
;;  - Content-Length not 1*DIGIT, or values that differ: 400; repeated equal values are one value
;;    (RFC 9110 §8.6).
;; Responses follow §6.3 for a client.

(require "../../message/util/syntax.rkt"
         "../../message/util/headers.rkt"
         "../../message/util/message.rkt"
         "../../message/util/status.rkt"
         "error.rkt")

(provide http1-request-framing
         http1-response-framing
         content-length)

;; 0 (no content), a Content-Length, or 'chunked; raises exn:fail:http
(define (http1-request-framing head)
  (define h (http-request-head-headers head))
  (define te (http-headers-ref* h #"transfer-encoding"))
  (define cl (content-length h))
  (cond
    [(pair? te)
     (when (eq? (http-request-head-version head) 'http/1.0)
       (raise-http-error 400 'bad-framing "Transfer-Encoding in an HTTP/1.0 request"))
     (when cl (raise-http-error 400 'bad-framing "both Transfer-Encoding and Content-Length"))
     (define codings (transfer-codings te))
     (unless (and (pair? codings) (bytes=? (car (reverse codings)) #"chunked"))
       (raise-http-error 400 'bad-framing "chunked is not the last transfer coding"))
     (unless (= 1 (for/sum ([c (in-list codings)]) (if (bytes=? c #"chunked") 1 0)))
       (raise-http-error 400 'bad-framing "chunked applied more than once"))
     (unless (null? (cdr codings))
       (raise-http-error 501 'unsupported-coding "transfer coding ~a" (car codings)))
     'chunked]
    [cl cl]
    [else 0]))

;; 'switch (the connection leaves HTTP after this head: 101, or 2xx to CONNECT), 0, a Content-Length,
;; 'chunked, or 'close (content until the connection closes); method: the request's
(define (http1-response-framing method head)
  (define status (http-response-head-status head))
  (define h (http-response-head-headers head))
  (cond
    [(http-status-switches? method status) 'switch]
    [(not (http-status-has-body? method status)) 0]
    [(pair? (http-headers-ref* h #"transfer-encoding"))
     (define codings (transfer-codings (http-headers-ref* h #"transfer-encoding")))
     (cond
       [(eq? (http-response-head-version head) 'http/1.0) 'close]
       [(and (pair? codings) (bytes=? (car (reverse codings)) #"chunked"))
        (unless (null? (cdr codings))
          (raise-http-error 501 'unsupported-coding "transfer coding ~a" (car codings)))
        'chunked]
       [else 'close])]
    [(content-length h)]
    [else 'close]))

;; transfer-coding names, lower-cased, parameters dropped; chunked has none
(define (transfer-codings values)
  (for*/list ([v (in-list values)] [e (in-list (http-list-elements v))])
    (define semi (for/first ([b (in-bytes e)] [i (in-naturals)] #:when (= b 59)) i))
    (define-values (s end) (trim-ows e 0 (or semi (bytes-length e))))
    (unless (token? e s end) (raise-http-error 400 'bad-framing "transfer coding ~s" e))
    (define name (ascii-downcase e s end))
    (when (and semi (bytes=? name #"chunked"))
      (raise-http-error 400 'bad-framing "transfer coding ~s: chunked has no parameters" e))
    name))

;; The Content-Length of a header table, #f when absent; raises exn:fail:http when a value is not
;; 1*DIGIT or the values differ. More than 18 digits is past any body limit: 413.
(define (content-length h)
  (define vs (http-headers-ref* h #"content-length"))
  (and (pair? vs)
       (let ([ns (for*/list ([v (in-list vs)]
                             [e (in-list (let ([es (http-list-elements v)])
                                           (if (null? es) (list v) es)))])
                   (cond
                     [(parse-decimal e) => values]
                     [(and (> (bytes-length e) 18) (for/and ([b (in-bytes e)]) (<= 48 b 57)))
                      (raise-http-error 413 'body-too-large "Content-Length ~a" e)]
                     [else (raise-http-error 400 'bad-framing "Content-Length ~s" e)]))])
         (unless (for/and ([n (in-list (cdr ns))]) (= n (car ns)))
           (raise-http-error 400 'bad-framing "Content-Length values differ: ~a" vs))
         (car ns))))
