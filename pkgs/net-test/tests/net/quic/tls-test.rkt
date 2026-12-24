#lang racket/base
;; net/quic tls: the quic-tls interface (tls/util/interface.rkt) on the rkttls component, two sessions
;; in this process with the handshake bytes moved between them by the test. Checks the events, that
;; the secrets give packet keys that open each other's packets (crypto/util/protection.rkt), 0-RTT
;; accepted on a resumed connection, and failures as QUIC error codes (CRYPTO_ERROR + alert).
;; Certificates: copies of racket/src/rkttls/test/certs (CN=localhost, until 2036).

(require rackunit
         racket/runtime-path
         racket/string
         racket/file
         openssl/rkttls
         net/quic/wire/util/error
         net/quic/wire/util/packet
         net/quic/crypto/util/protection
         net/quic/crypto/component/rktcrypto
         net/quic/tls/util/interface
         net/quic/tls/component/rkttls)

(define-runtime-path certs "certs")
(define (cert f) (build-path certs f))

(define crypto (make-rktcrypto-quic-crypto))
(define client-tp #"\x01\x04\x80\x00\x75\x30")
(define server-tp #"\x01\x04\x80\x00\xea\x60\x03\x02\x45\xc0")

(struct side (s [events #:mutable] keep?))   ; events: newest first

;; move every event out of `from`; write-data goes to `to` at its level. #t when anything moved.
(define (drain! from to)
  (let loop ([moved? #f])
    (define ev ((tls-session-next-event (side-s from))))
    (cond
      [(not ev) moved?]
      [else
       (set-side-events! from (cons ev (side-events from)))
       (case (tls-event-kind ev)
         [(write-data) ((tls-session-input (side-s to)) (tls-event-level ev) (tls-event-data ev))]
         [(peer-transport-params)
          (when (side-keep? from) ((tls-session-set-session-data (side-s from)) (tls-event-data ev)))])
       (loop #t)])))

(define (pump! c s)
  (let loop ([n 0])
    (when (and (or (drain! c s) (drain! s c)) (< n 64)) (loop (add1 n)))))

(define (events-of sd kind) (filter (lambda (e) (eq? kind (tls-event-kind e))) (reverse (side-events sd))))
(define (secret sd kind level)
  (for/first ([e (in-list (events-of sd kind))] #:when (eq? level (tls-event-level e))) e))

(define (connect ctls stls #:early? [early? #f] #:server-name [sn "localhost"])
  (define c (side ((quic-tls-new-session ctls) #:server-name sn #:transport-params client-tp #:early-data? early?) '() early?))
  (define s (side ((quic-tls-new-session stls) #:transport-params server-tp #:early-data? early? #:early-data-context #"ctx") '() #f))
  ((tls-session-start (side-s c)))
  (pump! c s)
  (values c s))

(define sctx (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("h3")))
(define stls (make-rkttls-quic-tls sctx))
(define (client-tls) (make-rkttls-quic-tls (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("h3"))))

(test-case "handshake through the interface"
  (define ctls (client-tls))
  (check-eq? (quic-tls-role ctls) 'client)
  (check-eq? (quic-tls-role stls) 'server)
  (define-values (c s) (connect ctls stls))
  (check-equal? (length (events-of c 'handshake-done)) 1)
  (check-equal? (length (events-of s 'handshake-done)) 1)
  (check-equal? (map tls-event-data (events-of c 'peer-transport-params)) (list server-tp))
  (check-equal? (map tls-event-data (events-of s 'peer-transport-params)) (list client-tp))
  (check-equal? (map tls-event-level (events-of c 'write-secret)) '(handshake 1rtt))
  (check-equal? (map tls-event-level (events-of c 'read-secret)) '(handshake 1rtt))
  (for ([level '(handshake 1rtt)])
    (check-equal? (tls-event-data (secret c 'write-secret level)) (tls-event-data (secret s 'read-secret level)))
    (check-equal? (tls-event-data (secret s 'write-secret level)) (tls-event-data (secret c 'read-secret level))))
  (check-not-false (andmap (lambda (e) (memv (tls-event-suite e) '(#x1301 #x1302 #x1303))) (events-of c 'write-secret)))
  (check-false (tls-event-suite (car (events-of c 'handshake-done))))
  (define ci ((tls-session-info (side-s c))))
  (check-equal? (tls-info-alpn ci) "h3")
  (check-equal? (tls-info-suite ci) (tls-event-suite (secret c 'write-secret '1rtt)))
  (check-false (tls-info-resumed? ci))
  ;; the 1-RTT secrets as packet keys: the client protects, the server opens
  (define e (secret c 'write-secret '1rtt))
  (define suite (suite-by-id (tls-event-suite e)))
  (define ck (packet-keys-from-secret crypto suite (tls-event-data e)))
  (define sk (packet-keys-from-secret crypto suite (tls-event-data (secret s 'read-secret '1rtt))))
  (define-values (header pn-offset) (build-short-header #"\x01\x02\x03\x04" 0 1))
  (define pkt (protect-packet crypto ck header pn-offset 0 #"\x01\x00\x00\x00"))
  (define-values (first pn-len truncated) (unprotect-header crypto sk pkt 0 pn-offset (bytes-length pkt)))
  (check-equal? (open-payload crypto sk pkt 0 pn-offset (bytes-length pkt) first pn-len truncated) #"\x01\x00\x00\x00")
  ((tls-session-close (side-s c)))
  ((tls-session-close (side-s c)))   ; idempotent
  (check-exn #rx"closed" (lambda () ((tls-session-next-event (side-s c)))))
  ((tls-session-close (side-s s))))

(test-case "0-RTT on a resumed connection"
  (define ctls (client-tls))
  (define-values (c1 s1) (connect ctls stls #:early? #t))
  (check-equal? (events-of c1 'early-data) '() "no ticket yet")
  ((tls-session-close (side-s c1))) ((tls-session-close (side-s s1)))
  (define-values (c s) (connect ctls stls #:early? #t))
  (check-true (tls-info-resumed? ((tls-session-info (side-s c)))))
  (define ed (events-of c 'early-data))
  (check-equal? (map tls-event-data ed) (list server-tp) "session data: the server's transport parameters")
  (check-equal? (length (events-of c 'early-data-accepted)) 1)
  (check-equal? (length (events-of s 'early-data-accepted)) 1)
  (check-equal? (tls-event-data (secret c 'write-secret '0rtt)) (tls-event-data (secret s 'read-secret '0rtt)))
  ((tls-session-close (side-s c))) ((tls-session-close (side-s s))))

(test-case "0-RTT under another early-data context is rejected"
  (define ctls (client-tls))
  (define-values (c1 s1) (connect ctls stls #:early? #t))
  ((tls-session-close (side-s c1))) ((tls-session-close (side-s s1)))
  (define c (side ((quic-tls-new-session ctls) #:server-name "localhost" #:transport-params client-tp #:early-data? #t) '() #t))
  (define s (side ((quic-tls-new-session stls) #:transport-params server-tp #:early-data? #t #:early-data-context #"other") '() #f))
  ((tls-session-start (side-s c)))
  (pump! c s)
  (check-equal? (length (events-of c 'early-data)) 1)
  (check-equal? (length (events-of c 'early-data-rejected)) 1)
  (check-equal? (length (events-of c 'handshake-done)) 1 "the handshake still completes")
  ((tls-session-close (side-s c))) ((tls-session-close (side-s s))))

(define (handshake-failure ctls stls)
  (define c (side ((quic-tls-new-session ctls) #:server-name "localhost" #:transport-params client-tp) '() #f))
  (define s (side ((quic-tls-new-session stls) #:transport-params server-tp) '() #f))
  ((tls-session-start (side-s c)))
  (with-handlers ([exn:fail:quic? (lambda (e) e)])
    (pump! c s)
    #f))

(test-case "failures raise exn:fail:quic with CRYPTO_ERROR + alert"
  ;; no common ALPN: no_application_protocol (120), RFC 9001 8.1
  (define other (make-rkttls-quic-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("hq-interop"))))
  (define e1 (handshake-failure (client-tls) other))
  (check-pred exn:fail:quic? e1)
  (check-equal? (exn:fail:quic-code e1) (crypto-error-code 120))
  (check-equal? (exn:fail:quic-frame-type e1) #x06)
  ;; untrusted certificate: unknown_ca (48)
  (define untrusting (make-rkttls-quic-tls (rkttls-client-context #:trust '() #:alpn '("h3"))))
  (define e2 (handshake-failure untrusting stls))
  (check-pred exn:fail:quic? e2)
  (check-equal? (exn:fail:quic-code e2) (crypto-error-code 48))
  (check-regexp-match #rx"TLS: " (exn-message e2)))

(test-case "the C context lives as long as a session made from it"
  ;; nothing but the session refers to the client context; collections and finalizers run before
  ;; the handshake (a context freed early made the client reject the server's ALPN)
  (define c (side ((quic-tls-new-session (client-tls)) #:server-name "localhost" #:transport-params client-tp) '() #f))
  (for ([i 4]) (collect-garbage) (sleep 0.05))
  (define s (side ((quic-tls-new-session stls) #:transport-params server-tp) '() #f))
  ((tls-session-start (side-s c)))
  (pump! c s)
  (check-equal? (length (events-of c 'handshake-done)) 1)
  (check-equal? (tls-info-alpn ((tls-session-info (side-s c)))) "h3")
  ((tls-session-close (side-s c))) ((tls-session-close (side-s s))))

(test-case "argument checks"
  (check-exn exn:fail:contract? (lambda () (make-rkttls-quic-tls 'nope)))
  (define s ((quic-tls-new-session stls) #:transport-params server-tp))
  (check-exn exn:fail:contract? (lambda () ((tls-session-input s) 'app #"")))
  (check-exn exn:fail:contract? (lambda () ((tls-session-input s) 'initial "x")))
  ((tls-session-close s)))

;; The numbers of rkttls.h as Racket knows them, against the header of this source tree (skipped in
;; an installation without racket/src).
(define-runtime-path header "../../../../../racket/src/rkttls/include/rkttls.h")

;; name -> value for the QUIC enums (a value is given or one more than the last) and RKTTLS_UDP_AGAIN
(define (header-constants)
  (define text (regexp-replace* #rx"//[^\n]*" (file->string header) ""))
  (define h (make-hash))
  (for ([body (in-list (regexp-match* #rx"enum *{([^}]*)}" text #:match-select cadr))])
    (for/fold ([next 0]) ([item (in-list (string-split body ","))])
      (define m (regexp-match #px"^\\s*(\\w+)\\s*(?:=\\s*(-?[0-9]+))?\\s*$" item))
      (cond
        [m (define v (if (caddr m) (string->number (caddr m)) next))
           (hash-set! h (string->symbol (cadr m)) v)
           (add1 v)]
        [else next])))
  (hash-set! h 'RKTTLS_UDP_AGAIN (string->number (cadr (regexp-match #rx"#define +RKTTLS_UDP_AGAIN +[(](-?[0-9]+)[)]" text))))
  h)

(when (file-exists? header)
  (test-case "the constants of the C interface are those of rkttls.h"
    (define in-c (header-constants))
    (define ffi 'openssl/private/rkttls-ffi)
    (define names
      (sort (for/list ([(n v) (in-hash in-c)] #:when (regexp-match? #rx"^RKTTLS_(LEVEL|QEV)_" (symbol->string n))) n) symbol<?))
    (check-equal? (length names) 13)
    (for ([n (in-list names)])
      (check-equal? (dynamic-require ffi n (lambda () 'missing)) (hash-ref in-c n) (symbol->string n)))
    (dynamic-require 'net/quic/udp/component/ffi #f)
    (check-equal? (eval 'RKTTLS_UDP_AGAIN (module->namespace 'net/quic/udp/component/ffi)) (hash-ref in-c 'RKTTLS_UDP_AGAIN))
    ;; the component's tables cover every event and level, by the same numbers
    (define ns (module->namespace 'net/quic/tls/component/rkttls))
    (define (keys-of table) (sort (hash-keys (eval table ns)) <))
    (define (values-of rx)
      (sort (for/list ([n (in-list names)] #:when (regexp-match? rx (symbol->string n)) #:unless (eq? n 'RKTTLS_QEV_NONE)) (hash-ref in-c n)) <))
    (check-equal? (keys-of 'event-kinds) (values-of #rx"_QEV_"))
    (check-equal? (keys-of 'level-names) (values-of #rx"_LEVEL_"))))
