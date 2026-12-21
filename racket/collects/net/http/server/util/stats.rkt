#lang racket/base
;; A snapshot of a server's counters.

(provide (struct-out http-stats))

;; accepted: connections accepted; active: connections open now; rejected: connections closed at
;; accept because of a connection limit; handshake-failures: TLS handshakes that failed;
;; requests: request heads received; responses: responses started;
;; errors: immutable hasheq from a kind (bad-field, header-timeout, body-too-large, handler, ...) to
;; a count
(struct http-stats (accepted active rejected handshake-failures requests responses errors) #:transparent
  #:sealed)
