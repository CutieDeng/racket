#lang racket/base
;; What a handler receives and returns.
;;
;; A handler is (http-request -> result) where result is
;;  - an http-response: content as bytes, a string (UTF-8), an input port (read to its end and
;;    closed), a procedure (send -> any) that calls (send bytes [start end]) as it produces content
;;    (each call waits until the peer can take more, within the write timeout), or #f for none;
;;  - an http-upgrade: the server answers 101 (or 2xx to CONNECT) with its headers and hands the
;;    connection to its procedure;
;;  - or it raises: 500 (the status of an exn:fail:http, e.g. 413 from reading content past its
;;    bound), and the exception goes to the log.

(require "../../message/util/headers.rkt"
         "../../message/util/message.rkt")

(provide http-request
         http-request?
         http-request-id
         http-request-message-head
         http-request-peer-host
         http-request-peer-port
         http-request-tls
         http-request-body
         http-request-method
         http-request-target
         http-request-version
         http-request-headers
         http-request-header
         http-request-path
         http-request-query
         http-response
         http-response?
         http-response-status
         http-response-reason
         http-response-headers
         http-response-body
         http-response-length
         http-upgrade
         http-upgrade?
         http-upgrade-status
         http-upgrade-headers
         http-upgrade-proc)

;; id: the request's number on its connection; message-head: its http-request-head; peer-host,
;; peer-port, tls: from the transport; body: an input port of the content (at its end at once when
;; there is none). The server gives #f for a request without content, and http-request-body makes
;; the empty port on first use: most handlers never read it (README, "H10").
(struct http-request (id message-head peer-host peer-port tls [body* #:mutable]))

(define (http-request-body r)
  (or (http-request-body* r)
      (let ([p (open-input-bytes #"")])
        (set-http-request-body*! r p)
        p)))

(define (http-request-method r) (http-request-head-method (http-request-message-head r)))
(define (http-request-target r) (http-request-head-target (http-request-message-head r)))
(define (http-request-version r) (http-request-head-version (http-request-message-head r)))
(define (http-request-headers r) (http-request-head-headers (http-request-message-head r)))
(define (http-request-header r name [default #f]) (http-headers-ref (http-request-headers r) name default))
(define (http-request-path r) (http-request-head-path (http-request-message-head r)))
(define (http-request-query r) (http-request-head-query (http-request-message-head r)))

(struct http-response (status reason headers body length)
  #:name http-response-struct #:constructor-name make-response)

;; headers: http-headers or a list of (cons name value); they may not set Content-Length or
;; Transfer-Encoding (the server frames the content: give #:length for a port or procedure body whose
;; size is known, otherwise HTTP/1.1 gets chunked). A response without content to HEAD, or a 304 or
;; 204, has body #f; #:length then gives the Content-Length of the content a GET or 200 would have,
;; or none is sent.
(define (http-response status [headers '()] [body #""] #:reason [reason #f] #:length [len #f])
  (define who 'http-response)
  (unless (and (exact-integer? status) (<= 200 status 999))
    (raise-argument-error who "status in 200-999" status))
  (define h (if (http-headers? headers) headers (make-http-headers headers)))
  (when (or (http-headers-has? h #"content-length") (http-headers-has? h #"transfer-encoding"))
    (raise-arguments-error who "Content-Length and Transfer-Encoding are set by the server; use #:length"))
  (define b (cond
              [(string? body) (string->bytes/utf-8 body)]
              [(or (not body) (bytes? body) (input-port? body)
                   (and (procedure? body) (procedure-arity-includes? body 1)))
               body]
              [else (raise-argument-error who "(or/c bytes? string? input-port? (-> procedure? any) #f)" body)]))
  (unless (or (not len) (exact-nonnegative-integer? len))
    (raise-argument-error who "(or/c #f exact-nonnegative-integer?)" len))
  (when (and len (bytes? b) (not (= len (bytes-length b))))
    (raise-arguments-error who "#:length differs from the body's length" "length" len "body" (bytes-length b)))
  (make-response status reason h b len))

(struct http-upgrade (status headers proc)
  #:name http-upgrade-struct #:constructor-name make-upgrade)

;; proc: (http-transport leftover-bytes [stop-evt]) -> any, run in the connection's thread; leftover:
;; bytes the peer sent after the request, which belong to the new protocol; stop-evt (passed when proc
;; accepts a third argument): ready when the server is stopping. The connection is closed when proc
;; returns.
(define (http-upgrade proc #:headers [headers '()] #:status [status 101])
  (unless (procedure-arity-includes? proc 2) (raise-argument-error 'http-upgrade "(-> http-transport? bytes? any)" proc))
  (unless (or (= status 101) (<= 200 status 299)) (raise-argument-error 'http-upgrade "101 or 2xx (CONNECT)" status))
  (make-upgrade status (if (http-headers? headers) headers (make-http-headers headers)) proc))
