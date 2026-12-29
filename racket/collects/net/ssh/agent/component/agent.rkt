#lang racket/base
;; Keys held by an ssh-agent, as signers; and passing the agent on to a server.

(require "../util/message.rkt"
         "../../key/util/public.rkt"
         "../../key/util/signer.rkt"
         "../../sock/util/interface.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt")

(provide agent-signers)

;; connect: -> ssh-stream to the agent: its Unix socket, or a channel to a client's agent. Each request uses a
;; connection of its own, so requests do not disturb each other, and one that is given up leaves nothing behind.
(define (ask connect request)
  (define s (connect))
  (dynamic-wind
   void
   (lambda ()
     (write-bytes (sstring request) (ssh-stream-out s))
     (flush-output (ssh-stream-out s))
     (define (need n) (define bs (read-bytes n (ssh-stream-in s)))
       (unless (and (bytes? bs) (= n (bytes-length bs))) (ssh-fail DISCONNECT-AUTH-CANCELLED "ssh-agent: it closed the connection")) bs)
     (define n (integer-bytes->integer (need 4) #f #t))
     (unless (<= 1 n MAX-AGENT-MESSAGE) (ssh-fail DISCONNECT-AUTH-CANCELLED "ssh-agent: answer of ~a bytes" n))
     (need n))
   (lambda () ((ssh-stream-abandon s)))))

;; -> list of ssh-signer, in the agent's order; keys of unsupported types are left out
(define (agent-signers connect)
  (for*/list ([k (in-list (agent-decode-identities (ask connect agent-request-identities)))]
              [pub (in-value (with-handlers ([exn:fail:ssh? (lambda (e) #f)]) (parse-public-blob (car k))))]
              #:when pub)
    (ssh-signer pub
                (lambda (algorithm data) (agent-decode-signature (ask connect (agent-sign-request (ssh-public-blob pub) data algorithm))))
                (cdr k))))
