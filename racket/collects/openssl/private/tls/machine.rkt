#lang racket/base

;; The step function: one input in, the new machine, the bytes to send and
;; the events out. No I/O, no threads, no parameters. Protocol failures
;; raised as tls-failure anywhere below are caught here, once, and become
;; the alert record plus a tls-fatal event; a failure in a handler is
;; applied to the machine as it was when that handler started.

(require "codec.rkt"
         "record.rkt"
         "core.rkt"
         "conn13.rkt"
         "conn12.rkt"
         "client13.rkt"
         "server13.rkt"
         "server12.rkt")

(provide tls-step
         tls-start
         make-tls-client
         make-tls-server
         (all-from-out "core.rkt"))

(define (make-tls-client config)
  (when (null? (tls-config-versions config)) (error 'make-tls-client "no TLS version enabled"))
  ;; the first flight always offers through the 1.3 ClientHello builder, which
  ;; carries the 1.2 suites too; client13-start dispatches on the ServerHello
  (make-machine config 'client #f (make-reader (if (memq 'tls13 (tls-config-versions config)) 'tls13 'tls12))
                client13-start))

(define (make-tls-server config)
  (when (null? (tls-config-versions config)) (error 'make-tls-server "no TLS version enabled"))
  (unless (or (tls-config-identity config) (tls-config-sni-select config))
    (error 'make-tls-server "a server needs an identity"))
  (let ([k (tls-config-ticket-key config)])
    (when (and k (not (= (bytes-length k) 32)))
      (error 'make-tls-server "the ticket key must be 32 bytes")))
  (make-machine config 'server #f (make-reader (if (memq 'tls13 (tls-config-versions config)) 'tls13 'tls12))
                server13-start))

;; (values machine* out events)
(define (tls-step m input)
  (define m1 (if (eq? (machine-phase m) 'start) (guard m (machine-on-start m)) m))
  (drain (handle-input m1 input)))

;; produce the first flight without other input
(define (tls-start m) (tls-step m (tls-input-bytes #"")))

;; run `f` on `m`; a protocol failure closes the machine as of `m`
(define (guard m f)
  (with-handlers ([tls-failure? (lambda (e) (fail-with m (tls-failure-alert e) (tls-failure-message e)))])
    (f m)))

(define (handle-input m input)
  (cond
    [(and (eq? (machine-phase m) 'closed) (or (tls-input-bytes? input) (tls-input-close? input))) m]
    [(tls-input-bytes? input)
     (define m1 (pump (struct-copy machine m [reader (reader-feed (machine-reader m) (tls-input-bytes-bytes input))])))
     (if (and (eq? (machine-phase m1) 'handshake) (null? (machine-events m1)))
         (emit m1 (tls-need-input))
         m1)]
    [(tls-input-decide? input)
     (unless (eq? (machine-phase m) 'awaiting-decision)
       (raise-arguments-error 'tls-step "no decision is pending" "phase" (machine-phase m)))
     (pump (guard m (lambda (m) ((machine-on-decision m) m (tls-input-decide-decision input)))))]
    [(tls-input-send? input)
     (case (machine-phase m)
       [(open)
        (when (machine-write-closed? m) (raise-arguments-error 'tls-step "the write direction is closed"))
        (guard m (lambda (m) (send-app-data m (tls-input-send-bytes input))))]
       [(closed) (raise-arguments-error 'tls-step "the connection is closed")]
       [else (struct-copy machine m [app-queue (cons (tls-input-send-bytes input) (machine-app-queue m))])])]
    [(tls-input-close? input)
     (cond
       [(or (machine-write-closed? m) (eq? (machine-phase m) 'closed)) m]
       [else (struct-copy machine (send-record m CT-ALERT (encode-alert ALERT-LEVEL-WARNING ALERT-CLOSE-NOTIFY))
                          [write-closed? #t])])]
    [(tls-input-key-update? input)
     (unless (and (eq? (machine-phase m) 'open) (eq? (machine-version m) 'tls13))
       (raise-arguments-error 'tls-step "KeyUpdate needs an open TLS 1.3 connection" "phase" (machine-phase m)))
     (guard m (lambda (m) (conn13-send-key-update m (tls-input-key-update-request-peer? input))))]
    [(tls-input-request-client-auth? input)
     ;; TLS 1.3: post-handshake authentication; TLS 1.2: a renegotiation
     (unless (and (eq? (machine-phase m) 'open) (eq? (machine-role m) 'server))
       (raise-arguments-error 'tls-step "a client authentication request needs an open server connection" "phase" (machine-phase m)))
     (when (eq? (machine-state m) 'reneg-wait-client-hello)
       (raise-arguments-error 'tls-step "a renegotiation is already in progress"))
     (when (machine-write-closed? m) (raise-arguments-error 'tls-step "the write direction is closed"))
     (define require? (tls-input-request-client-auth-require? input))
     (guard m (lambda (m)
                (if (eq? (machine-version m) 'tls13)
                    (conn13-request-client-auth m require?)
                    (server12-request-client-auth m require?))))]
    [(tls-input-abort? input)
     (if (eq? (machine-phase m) 'closed)
         m
         (fail-with m (tls-input-abort-alert input) (tls-input-abort-message input)))]
    [else (raise-argument-error 'tls-step "tls-input?" input)]))

;; Consume buffered handshake messages and records until nothing more can
;; be done: the machine waits for a decision, closed, or needs input.
(define (pump m)
  (let loop ([m m])
    (cond
      [(or (memq (machine-phase m) '(closed awaiting-decision)) (machine-read-closed? m)) m]
      [else
       (define-values (m* progressed?) (pump-once m))
       (if progressed? (loop m*) m*)])))

;; -> (values machine* progressed?)
(define (pump-once m)
  (with-handlers ([tls-failure? (lambda (e) (values (fail-with m (tls-failure-alert e) (tls-failure-message e)) #f))])
    (define-values (raw end)
      (next-handshake-message (machine-hs-buf m) #:limit (tls-config-handshake-limit (machine-config m))))
    (cond
      [raw
       (values ((machine-on-message m) (struct-copy machine m [hs-buf (subbytes (machine-hs-buf m) end)]) raw) #t)]
      [else
       (define-values (rec r*) (reader-next (machine-reader m)))
       (cond
         [rec (values (handle-record (struct-copy machine m [reader r*]) rec) #t)]
         [else (values m #f)])])))

(define (handle-record m rec)
  (define type (record-type rec))
  (define payload (record-payload rec))
  (cond
    [(= type CT-HANDSHAKE)
     ;; RFC 8446 §5.1: no zero-length handshake fragments; the reassembly
     ;; buffer is bounded by the largest message plus one record
     (when (zero? (bytes-length payload)) (tls-fail ALERT-DECODE-ERROR "empty handshake record"))
     (define buf (bytes-append (machine-hs-buf m) payload))
     (when (> (bytes-length buf) (+ (tls-config-handshake-limit (machine-config m)) 4 MAX-PLAINTEXT))
       (tls-fail ALERT-DECODE-ERROR "handshake message too large"))
     (struct-copy machine m [hs-buf buf])]
    [(= type CT-APPLICATION-DATA)
     ;; during a TLS 1.2 renegotiation the connection is still open under the
     ;; current keys, so application data keeps arriving (RFC 5246 §7.4.1.1)
     (unless (or (eq? (machine-phase m) 'open) (conn12-renegotiating? m))
       (tls-fail ALERT-UNEXPECTED-MESSAGE "application data before the handshake completed"))
     (if (zero? (bytes-length payload)) m (emit m (tls-app-data payload)))]
    [(= type CT-ALERT) (handle-alert m payload)]
    [(= type CT-CHANGE-CIPHER-SPEC)
     (cond
       ;; TLS 1.2: the peer switched to its negotiated cipher; install the read
       ;; cipher the handshake armed for exactly this point
       [(machine-ccs-read-cipher m)
        (unless (equal? payload CCS-BODY) (tls-fail ALERT-UNEXPECTED-MESSAGE "malformed ChangeCipherSpec"))
        ;; in a renegotiation the peer's new epoch starts here: nothing but
        ;; its Finished may follow (RFC 5246 §7.4.9), so the open connection's
        ;; allowance for application data ends with the old keys
        (struct-copy machine (set-read-cipher m (machine-ccs-read-cipher m))
                     [ccs-read-cipher #f]
                     [conn (if (conn12-renegotiating? m) #f (machine-conn m))])]
       ;; TLS 1.3: a middlebox-compatibility record, ignored during the handshake
       [(and (equal? payload CCS-BODY) (not (eq? (machine-phase m) 'open)) (not (eq? (machine-version m) 'tls12))) m]
       [else (tls-fail ALERT-UNEXPECTED-MESSAGE "unexpected ChangeCipherSpec")])]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "unexpected record type ~a" type))]))

;; RFC 8446 §6: close_notify and user_canceled are closure alerts; every
;; other alert ends the connection whatever its level. The one TLS 1.2
;; exception is a no_renegotiation warning (RFC 5746 §4.2): a client's
;; answer to our HelloRequest, or noise otherwise.
(define (handle-alert m payload)
  (define-values (level description) (decode-alert payload))
  (cond
    [(= description ALERT-CLOSE-NOTIFY)
     (emit (struct-copy machine m [read-closed? #t]) (tls-peer-closed))]
    [(= description ALERT-USER-CANCELED) m]
    [(and (= level ALERT-LEVEL-WARNING) (eq? (machine-version m) 'tls12))
     ;; TLS 1.2 (RFC 5246 §7.2.2): a warning other than close_notify may be
     ;; ignored; OpenSSL servers send warning unrecognized_name (RFC 6066 §3)
     ;; and continue. A no_renegotiation answers our HelloRequest.
     (if (and (= description ALERT-NO-RENEGOTIATION) (eq? (machine-state m) 'reneg-wait-client-hello))
         (server12-renegotiation-declined m)
         m)]
    [else (peer-fatal m description)]))
