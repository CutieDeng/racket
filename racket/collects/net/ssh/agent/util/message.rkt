#lang racket/base
;; Messages of the agent protocol (draft-ietf-sshm-ssh-agent), without the length in front.

(require "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt")

(provide MAX-AGENT-MESSAGE
         agent-request-identities
         agent-sign-request
         agent-decode-identities
         agent-decode-signature)

(define MAX-AGENT-MESSAGE 262144)
(define (fail fmt . args) (apply ssh-fail DISCONNECT-AUTH-CANCELLED (string-append "ssh-agent: " fmt) args))

(define agent-request-identities (u8 11))
;; algorithm: the signature algorithm; it matters for RSA only
(define (agent-sign-request blob data algorithm)
  (define flags (cond [(regexp-match? #rx"^rsa-sha2-256" algorithm) 2] [(regexp-match? #rx"^rsa-sha2-512" algorithm) 4] [else 0]))
  (bytes-append (u8 13) (sstring blob) (sstring data) (u32 flags)))

(define (answer bs type what)
  (define r (make-reader bs))
  (define t (rd-u8 r))
  (when (memv t '(5 28)) (fail "it refused to ~a" what))
  (unless (= t type) (fail "unexpected answer ~a" t))
  r)
;; -> list of (cons key-blob comment)
(define (agent-decode-identities bs)
  (define r (answer bs 12 "list its keys"))
  (define n (rd-u32 r))
  ;; each takes at least 8 bytes
  (when (> n (quotient (reader-left r) 8)) (fail "malformed answer"))
  (define l (for/list ([i n]) (define blob (rd-string r)) (cons blob (bytes->string/utf-8 (rd-string r) #\uFFFD))))
  (rd-end r)
  l)
(define (agent-decode-signature bs)
  (define r (answer bs 14 "sign"))
  (define s (rd-string r))
  (rd-end r)
  s)
