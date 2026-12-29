#lang racket/base
;; One SSH connection of either side, without I/O: transport, authentication and channels put together.
;;
;; Use: conn-receive! with what came in; conn-next! until it returns #f, handling the events; then
;; conn-take-output! and send that. conn-next! returns the events of all three layers, except
;; transport-ready. After auth-success the channel operations of conn/util/mux.rkt work on (conn-mux c).
;;
;; An exn:fail:ssh from any of this ends the connection: call conn-disconnect! with its code, send the
;; output, close.

(require "mux.rkt"
         "../../auth/util/client.rkt"
         "../../auth/util/server.rkt"
         "../../auth/util/event.rkt"
         "../../transport/util/transport.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/message.rkt")

(provide make-client-conn
         make-server-conn
         conn?
         conn-transport
         conn-mux
         conn-authenticated?
         conn-receive!
         conn-full?
         conn-next!
         conn-accept-host-key!
         conn-auth-answer!
         conn-take-output!
         conn-queued
         conn-deadline
         conn-timeout!
         conn-disconnect!)

;; make-auth: session-id -> auth-client or auth-server, once there is a session; events: not yet returned
(struct conn (transport make-auth [auth #:mutable] mux [events #:mutable] [authenticated? #:mutable]))

;; mux-options: procedure output -> mux
(define (make-client-conn config crypto now user credentials [make-the-mux make-mux])
  (define t (make-transport 'client config crypto now))
  (define (signature-names)
    (define v (hash-ref (transport-peer-extensions t) "server-sig-algs" #f))
    (and v (regexp-split #rx"," (bytes->string/latin-1 v))))
  (conn t (lambda (id) (make-auth-client user id credentials signature-names)) #f
        (make-the-mux (lambda (payload) (transport-send! t payload))) '() #f))
(define (make-server-conn config crypto now identities policy [make-the-mux make-mux])
  (define t (make-transport 'server config crypto now #:identities identities #:signature-names (auth-policy-signature-names policy)))
  (conn t (lambda (id) (make-auth-server policy crypto id)) #f
        (make-the-mux (lambda (payload) (transport-send! t payload))) '() #f))

(define (client? c) (eq? 'client (transport-role (conn-transport c))))

(define (conn-receive! c bs [start 0] [end (bytes-length bs)]) (transport-receive! (conn-transport c) bs start end))
;; more input would only be stored: see transport-full?. held?: the caller does not call conn-next! for now
(define (conn-full? c #:held? [held? #f]) (transport-full? (conn-transport c) #:held? held?))

(define (conn-next! c now)
  (let loop ()
    (define l (conn-events c))
    (cond
      [(pair? l) (set-conn-events! c (cdr l)) (car l)]
      [else
       (define e (transport-next! (conn-transport c) now))
       (cond
         [(not e) #f]
         [(transport-ready? e)
          (set-conn-auth! c ((conn-make-auth c) (transport-session-id (conn-transport c))))
          (when (client? c) (auth-items! c (auth-client-start! (conn-auth c))))
          (loop)]
         [(bytes? e) (handle! c e) (loop)]
         [else e])])))

(define (handle! c payload)
  (define n (message-number payload))
  (cond
    [(not (conn-authenticated? c))
     (auth-items! c (if (client? c) (auth-client-receive! (conn-auth c) payload) (auth-server-receive! (conn-auth c) payload)))]
    [(>= n 80)
     (define events (mux-receive! (conn-mux c) payload))
     (if events (set-conn-events! c events) (transport-unimplemented! (conn-transport c)))]
    ;; RFC 4252 §5.3: requests after the success are ignored
    [(and (= n 50) (not (client? c))) (void)]
    [(= n 53) (when (client? c) (set-conn-events! c (list (auth-banner (bytes->string/utf-8 (msg:userauth-banner-text (decode-msg:userauth-banner payload)) #\uFFFD)))))]
    [else (transport-unimplemented! (conn-transport c))]))

;; sends the payloads and keeps the events, in order
(define (auth-items! c items)
  (define events
    (for*/list ([i (in-list items)]
                #:unless (and (bytes? i) (begin (transport-send! (conn-transport c) i) #t)))
      (when (auth-success? i)
        (set-conn-authenticated?! c #t)
        (transport-authenticated! (conn-transport c)))
      i))
  (set-conn-events! c (append (conn-events c) events)))

(define (conn-accept-host-key! c now) (transport-accept-host-key! (conn-transport c) now))
;; v: the result of the last auth-ask's procedure, or the exception it raised
(define (conn-auth-answer! c v)
  (auth-items! c (if (client? c) (auth-client-answer! (conn-auth c) v) (auth-server-answer! (conn-auth c) v))))

(define (conn-take-output! c) (transport-take-output! (conn-transport c)))
(define (conn-queued c) (transport-queued (conn-transport c)))
(define (conn-deadline c) (transport-deadline (conn-transport c)))
(define (conn-timeout! c now) (transport-timeout! (conn-transport c) now))
(define (conn-disconnect! c code description) (transport-disconnect! (conn-transport c) code description))
