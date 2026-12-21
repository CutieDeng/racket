#lang racket/base
;; Bounds on what a peer controls (README §5): sizes and counts. Timeouts are in the connection
;; engine's configuration, WebSocket bounds in its own.

(provide (struct-out http-limits)
         make-http-limits
         default-http-limits)

;; request-line: bytes of the request line (or status line), CRLF excluded -> 414
;; field-line: bytes of one field line, CRLF excluded -> 431
;; header-bytes: bytes of all field lines of a message, header and trailer sections together, CRLFs
;;   included -> 431
;; field-count: field lines of a message, header and trailer sections together -> 431
;; body: bytes of content, Content-Length or chunked total -> 413
;; chunk-line: bytes of a chunk-size line with its extensions, CRLF excluded -> 400
;; pipeline: requests received and not yet answered on a connection; past it the server stops reading
;; connections, connections-per-address: open connections in all and per peer address
(struct http-limits (request-line field-line header-bytes field-count body chunk-line pipeline
                                  connections connections-per-address)
  #:transparent
  #:sealed)

(define (make-http-limits #:request-line [request-line 8192]
                          #:field-line [field-line 8192]
                          #:header-bytes [header-bytes 65536]
                          #:field-count [field-count 100]
                          #:body [body (* 10 1024 1024)]
                          #:chunk-line [chunk-line 1024]
                          #:pipeline [pipeline 16]
                          #:connections [connections 10000]
                          #:connections-per-address [connections-per-address 256])
  (for ([v (list request-line field-line header-bytes field-count body chunk-line pipeline
                 connections connections-per-address)]
        [n '(request-line field-line header-bytes field-count body chunk-line pipeline
             connections connections-per-address)])
    (unless (exact-positive-integer? v) (raise-argument-error 'make-http-limits (format "~a: exact-positive-integer?" n) v)))
  (http-limits request-line field-line header-bytes field-count body chunk-line pipeline
               connections connections-per-address))

(define default-http-limits (make-http-limits))
