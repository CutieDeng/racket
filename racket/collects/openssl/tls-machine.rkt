#lang racket/base

;; The sans-IO TLS machine, for callers that run their own event loop and
;; move bytes themselves: no ports, no threads, no trust decisions. A machine
;; is an immutable value; `tls-step` takes a machine and one input and
;; returns the next machine, the bytes to send and the events that happened.
;; The peer's identity is handed out as an event and the handshake waits for
;; the caller's decision. This module is the contracted face of
;; private/tls/machine.rkt; the port-based `openssl` API is a driver on top
;; of the same machine.

(require racket/contract/base
         "private/tls/machine.rkt")

(define decision/c (or/c tls-accept? tls-reject?))
(define phase/c (or/c 'start 'handshake 'awaiting-decision 'open 'closed))
(define identity/c (or/c (cons/c (listof bytes?) any/c) #f))

(provide
 (contract-out
  [make-tls-config (->* ()
                        (#:versions (listof (or/c 'tls13 'tls12))
                         #:server-name (or/c string? #f)
                         #:alpn (listof bytes?)
                         #:alpn-required? any/c
                         #:identity identity/c
                         #:sni-select (or/c (-> string? identity/c) #f)
                         #:session (or/c tls-session13? tls-session12? #f)
                         #:ticket-key (or/c (and/c bytes? (lambda (b) (= 32 (bytes-length b)))) #f)
                         #:ocsp-request? any/c
                         #:ocsp-staple (or/c bytes? #f)
                         #:client-cert (or/c #f 'request 'require)
                         #:client-ca-names (listof bytes?)
                         #:client-auth-limit (or/c exact-nonnegative-integer? +inf.0)
                         #:handshake-limit (or/c exact-positive-integer? +inf.0)
                         #:keylog? any/c
                         #:random-bytes (-> exact-nonnegative-integer? bytes?)
                         #:now (-> real?)
                         #:sign (-> any/c exact-nonnegative-integer? bytes? bytes?)
                         #:dh-generate (-> any/c (values bytes? bytes?))
                         #:suites13 (listof exact-nonnegative-integer?)
                         #:suites12 (listof exact-nonnegative-integer?)
                         #:groups (listof exact-nonnegative-integer?)
                         #:sig-schemes (listof exact-nonnegative-integer?))
                        tls-config?)]
  [tls-config? (-> any/c boolean?)]
  [make-tls-client (-> tls-config? tls-machine?)]
  [make-tls-server (-> tls-config? tls-machine?)]
  [tls-machine? (-> any/c boolean?)]
  [tls-step (-> tls-machine? tls-input? (values tls-machine? bytes? (listof tls-event?)))]
  [tls-start (-> tls-machine? (values tls-machine? bytes? (listof tls-event?)))]
  [machine-phase (-> tls-machine? phase/c)]
  [machine-state (-> tls-machine? symbol?)]
  [machine-pending (-> tls-machine? (or/c tls-peer-identity? #f))]
  ;; inputs
  [tls-input? (-> any/c boolean?)]
  [tls-input-bytes (-> bytes? tls-input?)]
  [tls-input-decide (-> decision/c tls-input?)]
  [tls-input-send (-> bytes? tls-input?)]
  [tls-input-close (-> tls-input?)]
  [tls-input-key-update (-> any/c tls-input?)]
  [tls-input-request-client-auth (-> any/c tls-input?)]
  [tls-input-bytes? (-> any/c boolean?)]
  [tls-input-decide? (-> any/c boolean?)]
  [tls-input-send? (-> any/c boolean?)]
  [tls-input-close? (-> any/c boolean?)]
  [tls-input-key-update? (-> any/c boolean?)]
  [tls-input-request-client-auth? (-> any/c boolean?)]
  ;; decisions
  [tls-accept (-> any/c tls-accept?)]
  [tls-accept? (-> any/c boolean?)]
  [tls-accept-verified? (-> tls-accept? any/c)]
  [tls-reject (-> (integer-in 0 255) string? tls-reject?)]
  [tls-reject? (-> any/c boolean?)]
  [tls-reject-alert (-> tls-reject? (integer-in 0 255))]
  [tls-reject-message (-> tls-reject? string?)])
 ;; events (predicates and accessors), the binding material and sessions
 tls-event?
 (struct-out tls-need-input)
 (struct-out tls-peer-identity)
 (struct-out tls-established)
 (struct-out tls-app-data)
 (struct-out tls-session-ticket)
 (struct-out tls-key-updated)
 (struct-out tls-peer-closed)
 (struct-out tls-fatal)
 (struct-out tls-keylog)
 (struct-out tls-renegotiation-declined)
 (struct-out tls-binding)
 (struct-out tls-session13)
 (struct-out tls-session12))

(define tls-machine? machine?)
