#lang racket/base
;; What the authentication engines return. Each of their operations returns a list whose elements are,
;; in order, payloads to send (bytes) and the events here.

(provide (struct-out auth-ask)
         (struct-out auth-banner)
         (struct-out auth-note)
         (struct-out auth-success)
         (struct-out auth-failure))

;; Call `run` (no arguments) somewhere it may block, and give the engine its result, or the exception it
;; raised, with auth-client-answer! or auth-server-answer!. Never two at a time.
(struct auth-ask (run))
;; text: a string from the peer; it may contain anything, so filter it before showing it on a terminal
(struct auth-banner (text) #:transparent)
;; why a credential was not used or an attempt failed, for a log
(struct auth-note (text) #:transparent)
;; info: on a server, what the policy returned for the last method; #f on a client. signature: on a
;; server, the signature-info of the public-key signature that let the user in, which for a security
;; key says whether it was touched and for a WebAuthn one says which origin the browser signed for;
;; #f when no public key was used and on a client.
(struct auth-success (user method info signature) #:transparent)
;; a client has nothing left to try. methods: what the server would still accept; tried: method names
(struct auth-failure (methods tried) #:transparent)
