#lang racket/base
;; Bounds on what a peer controls (README §5): sizes and counts. Timeouts are in the connection
;; engine's configuration, WebSocket bounds in its own.

(require "define-config.rkt")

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
;; pending-output: bytes of finished responses that may wait to be sent together; at this size they are
;;   written before the next pipelined request is answered, so a connection holds less than this and
;;   one response more while its peer does not read
(define-config http-limits make-http-limits default-http-limits
  [request-line 8192 positive-integer]
  [field-line 8192 positive-integer]
  [header-bytes 65536 positive-integer]
  [field-count 100 positive-integer]
  [body (* 10 1024 1024) positive-integer]
  [chunk-line 1024 positive-integer]
  [pipeline 16 positive-integer]
  [connections 10000 positive-integer]
  [connections-per-address 256 positive-integer]
  [pending-output 65536 positive-integer])
