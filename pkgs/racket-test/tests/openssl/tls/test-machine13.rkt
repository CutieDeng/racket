#lang racket/base

;; The TLS 1.3 client and server machines connected in memory: no ports,
;; no threads. Full handshakes with ALPN, SNI selection, OCSP staple and
;; client certificates; tickets, resumption (twice with one ticket), an
;; expired ticket and a ticket under another key; the server's
;; HelloRetryRequest; post-handshake authentication; KeyUpdate; close in
;; both directions; the server's rejection and alpn failure; input split
;; into one-byte pieces; identical byte streams under injected randomness.

(require rackunit
         racket/file
         racket/runtime-path
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/tls/keysched
         openssl/private/tls/crypto
         openssl/private/rktcrypto-x509
         openssl/private/rktcrypto-verify)

(define-runtime-path fixtures "..")
(define (fixture n) (file->bytes (build-path fixtures n)))
(define ca-ders (pem->der-list (fixture "cacert.pem")))
(define server-ders (pem->der-list (fixture "server_crt.pem")))
(define server-key (pem->private-key (fixture "server_key.pem")))
(define ec-ders (pem->der-list (fixture "server_ec_crt.pem")))
(define ec-key (pem->private-key (fixture "server_ec_key.pem")))
(define client-ders (pem->der-list (fixture "client_crt.pem")))
(define client-key (pem->private-key (fixture "client_key.pem")))
(define server-identity (cons server-ders server-key))
(define client-identity (cons client-ders client-key))
(define ticket-key (make-bytes 32 9))

;; ---- shuttling bytes between two machines ----
;; feed `bs` to `m`, in pieces of `split` bytes when given
(define (feed m bs split)
  (cond
    [(or (not split) (<= (bytes-length bs) split)) (tls-step m (tls-input-bytes bs))]
    [else
     (let loop ([m m] [off 0] [out #""] [evs '()])
       (cond
         [(>= off (bytes-length bs)) (values m out evs)]
         [else
          (define end (min (bytes-length bs) (+ off split)))
          (define-values (m* o e) (tls-step m (tls-input-bytes (subbytes bs off end))))
          (loop m* end (bytes-append out o) (append evs e))]))]))
;; deliver c-in to the client and s-in to the server, then everything each
;; produces to the other, until neither produces anything; -> (values c s c-events s-events)
(define (run c s #:c-in [c-in #""] #:s-in [s-in #""] #:split [split #f])
  (let loop ([c c] [s s] [c-in c-in] [s-in s-in] [c-evs '()] [s-evs '()] [first? #t])
    (cond
      [(and (not first?) (zero? (bytes-length c-in)) (zero? (bytes-length s-in))) (values c s c-evs s-evs)]
      [else
       (define-values (c* c-out c-ev) (feed c c-in split))
       (define-values (s* s-out s-ev) (feed s (bytes-append s-in c-out) split))
       (loop c* s* s-out #"" (append c-evs c-ev) (append s-evs s-ev) #f)])))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (count-events pred evs) (for/sum ([e (in-list evs)]) (if (pred e) 1 0)))
(define (app-bytes evs) (apply bytes-append (map tls-app-data-bytes (filter tls-app-data? evs))))
(define (chain-ok? certs purpose) (with-handlers ([exn:fail? (lambda (e) #f)]) (verify-chain certs ca-ders #:purpose purpose) #t))

;; a whole handshake with both sides accepting; -> (values c s c-identity s-identity c-events s-events)
(define (handshake client server #:split [split #f] #:client-verified? [cv? #t] #:server-verified? [sv? #t] #:c-in [c-in #""])
  (define-values (c1 s1 c-evs1 s-evs1) (run client server #:split split #:c-in c-in))
  (check-equal? (machine-phase c1) 'awaiting-decision)
  (define c-id (find-event tls-peer-identity? c-evs1))
  (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept cv?))))
  (define-values (c3 s3 c-evs3 s-evs3) (run c2 s1 #:s-in c-out #:split split))
  (check-equal? (machine-phase s3) 'awaiting-decision)
  (define s-id (find-event tls-peer-identity? s-evs3))
  (define-values (s4 s-out s-evs4) (tls-step s3 (tls-input-decide (tls-accept sv?))))
  (define-values (c5 s5 c-evs5 s-evs5) (run c3 s4 #:c-in s-out #:split split))
  (check-equal? (machine-phase c5) 'open)
  (check-equal? (machine-phase s5) 'open)
  (values c5 s5 c-id s-id (append c-evs1 c-evs2 c-evs3 c-evs5) (append s-evs1 s-evs3 s-evs4 s-evs5)))

(define (client-config #:session [session #f] #:keylog? [keylog? #f] #:ocsp-request? [ocsp? #f]
                       #:identity [identity #f] #:suites13 [suites13 SUITES13] #:groups [groups ECDHE-GROUPS])
  (make-tls-config #:server-name "localhost" #:alpn (list #"h2" #"http/1.1") #:session session #:keylog? keylog?
                   #:ocsp-request? ocsp? #:identity identity #:suites13 suites13 #:groups groups))
(define (server-config #:keylog? [keylog? #f] #:ocsp-staple [staple #f] #:now [now current-inexact-milliseconds]
                       #:ticket-key [tkey ticket-key] #:sni-select [sni #f] #:suites13 [suites13 SUITES13]
                       #:groups [groups ECDHE-GROUPS] #:client-cert [client-cert #f] #:client-ca-names [ca-names '()]
                       #:alpn-required? [alpn-required? #f])
  (make-tls-config #:identity server-identity #:alpn (list #"http/1.1" #"h2") #:ticket-key tkey #:keylog? keylog?
                   #:ocsp-staple staple #:now now #:sni-select sni #:suites13 suites13 #:groups groups
                   #:client-cert client-cert #:client-ca-names ca-names #:alpn-required? alpn-required?))

;; =====================================================================
;; a full handshake and traffic
;; =====================================================================
(define saved-session #f)
(let ()
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-config #:keylog? #t #:ocsp-request? #t))
               (make-tls-server (server-config #:keylog? #t #:ocsp-staple #"staple"))))
  (check-equal? (tls-peer-identity-peer-certs c-id) server-ders)
  (check-equal? (tls-peer-identity-ocsp-staple c-id) #"staple")
  (check-false (tls-peer-identity-resumed? c-id))
  (check-equal? (tls-peer-identity-role s-id) 'server)
  (check-equal? (tls-peer-identity-peer-certs s-id) '())
  (check-equal? (tls-peer-identity-server-name s-id) "localhost")
  (check-equal? (tls-peer-identity-when s-id) 'handshake)
  (define c-est (find-event tls-established? c-evs))
  (define s-est (find-event tls-established? s-evs))
  (check-equal? (tls-established-alpn c-est) #"http/1.1")     ; the server's preference
  (check-equal? (tls-established-alpn s-est) #"http/1.1")
  (check-equal? (tls-established-suite s-est) #x1301)
  (check-equal? (tls-established-server-name s-est) "localhost")
  (check-equal? (tls-established-peer-certs s-est) '())
  (check-equal? (tls-binding-server-cert-der (tls-established-binding s-est)) (car server-ders))
  (check-equal? (tls-binding-exporter-master (tls-established-binding s-est))
                (tls-binding-exporter-master (tls-established-binding c-est)))
  ;; both key logs name the same secrets
  (check-equal? (map tls-keylog-line (filter tls-keylog? c-evs)) (map tls-keylog-line (filter tls-keylog? s-evs)))
  (check-equal? (length (filter tls-keylog? c-evs)) 5)
  ;; the ticket
  (define nst (find-event tls-session-ticket? c-evs))
  (check-true (tls-session-ticket? nst))
  (set! saved-session (tls-session-ticket-session nst))
  (check-equal? (tls-session13-server-name saved-session) "localhost")
  (check-equal? (tls-session13-alpn saved-session) #"http/1.1")
  ;; traffic both ways, large and small
  (let*-values ([(c1 c-out _) (tls-step c (tls-input-send (make-bytes 50000 1)))]
                [(c2 s2 c-evs s-evs) (run c1 s #:s-in c-out)])
    (check-equal? (app-bytes s-evs) (make-bytes 50000 1))
    (check-equal? (count-events tls-app-data? s-evs) 4)
    (let*-values ([(s3 s-out _) (tls-step s2 (tls-input-send #"reply"))]
                  [(c4 s4 c-evs s-evs) (run c2 s3 #:c-in s-out)])
      (check-equal? (app-bytes c-evs) #"reply")
      ;; KeyUpdate from each side, with and without a request
      (let*-values ([(c5 c-out _) (tls-step c4 (tls-input-key-update #t))]
                    [(c6 s6 c-evs s-evs) (run c5 s4 #:s-in c-out)])
        (check-equal? (count-events tls-key-updated? s-evs) 1)
        (check-equal? (count-events tls-key-updated? c-evs) 1)
        (let*-values ([(s7 s-out _) (tls-step s6 (tls-input-key-update #f))]
                      [(c8 s8 c-evs s-evs) (run c6 s7 #:c-in s-out)])
          (check-equal? (count-events tls-key-updated? c-evs) 1)
          (check-equal? (count-events tls-key-updated? s-evs) 0)
          (let*-values ([(c9 c-out _) (tls-step c8 (tls-input-send #"after"))]
                        [(s9 s-out _) (tls-step s8 (tls-input-send #"updates"))]
                        [(c10 s10 c-evs s-evs) (run c9 s9 #:c-in s-out #:s-in c-out)])
            (check-equal? (app-bytes s-evs) #"after")
            (check-equal? (app-bytes c-evs) #"updates")
            ;; close: client first, then server
            (let*-values ([(c11 c-out _) (tls-step c10 (tls-input-close))]
                          [(c12 s12 c-evs s-evs) (run c11 s10 #:s-in c-out)])
              (check-equal? s-evs (list (tls-peer-closed)))
              (check-true (machine-read-closed? s12))
              (check-true (machine-write-closed? c12))
              (let*-values ([(s13 s-out _) (tls-step s12 (tls-input-close))]
                            [(c14 s14 c-evs s-evs) (run c12 s13 #:c-in s-out)])
                (check-equal? c-evs (list (tls-peer-closed)))
                (check-true (machine-read-closed? c14))
                (check-true (machine-write-closed? s14))
                ;; nothing more flows; the old values still work
                (check-equal? (machine-phase c14) 'open)
                (check-equal? (machine-phase s14) 'open)
                (check-exn exn:fail:contract? (lambda () (tls-step c14 (tls-input-send #"x"))))))))))))   ; no sending after close_notify

;; =====================================================================
;; resumption: twice with one ticket; expired; another key
;; =====================================================================
(let ()
  (define (resume session server-cfg)
    (define-values (c s c-id s-id c-evs s-evs)
      (handshake (make-tls-client (client-config #:session session)) (make-tls-server server-cfg)))
    (values c-id s-id (find-event tls-established? c-evs) (find-event tls-session-ticket? c-evs)))
  (define-values (c-id s-id est nst) (resume saved-session (server-config)))
  (check-true (tls-peer-identity-resumed? c-id))
  (check-equal? (tls-peer-identity-peer-certs c-id) server-ders)
  (check-true (tls-peer-identity-resumed? s-id))
  (check-true (tls-established-resumed? est))
  (check-equal? (tls-established-alpn est) #"http/1.1")
  (check-true (tls-session-ticket? nst))                      ; a fresh ticket on resumption too
  ;; the same ticket again
  (define-values (c-id2 s-id2 est2 nst2) (resume saved-session (server-config)))
  (check-true (tls-established-resumed? est2))
  ;; the fresh ticket also works
  (define-values (c-id3 s-id3 est3 nst3) (resume (tls-session-ticket-session nst) (server-config)))
  (check-true (tls-established-resumed? est3))
  ;; expired on the server's clock: a full handshake instead
  (define later (+ (tls-session13-issued-ms saved-session) (* 1000 8000)))
  (define-values (c-id4 s-id4 est4 nst4) (resume saved-session (server-config #:now (lambda () later))))
  (check-false (tls-peer-identity-resumed? c-id4))
  (check-false (tls-established-resumed? est4))
  ;; a server with another ticket key: a full handshake
  (define-values (c-id5 s-id5 est5 nst5) (resume saved-session (server-config #:ticket-key (make-bytes 32 1))))
  (check-false (tls-established-resumed? est5))
  ;; a ticket issued under another server name, or under a name when the
  ;; ClientHello has none (RFC 6066 section 3): a full handshake, which shows
  ;; a certificate for the name asked for
  (for ([name (in-list (list "other" #f))])
    (define client
      (make-tls-client (make-tls-config #:server-name name
                                        #:session (struct-copy tls-session13 saved-session [server-name name]))))
    (define-values (c1 hello _) (tls-start client))
    (check-not-false (find-ext (client-hello-extensions (decode-client-hello (handshake-body (subbytes hello 5))))
                               EXT-PRE-SHARED-KEY))
    (define-values (s1 s-out s-evs1) (tls-step (make-tls-server (server-config)) (tls-input-bytes hello)))
    (define-values (c2 s2 c-id s-id c-evs s-evs) (handshake c1 s1 #:c-in s-out))
    (check-false (tls-peer-identity-resumed? c-id))
    (check-false (tls-peer-identity-resumed? s-id))
    (check-equal? (tls-peer-identity-server-name s-id) name)
    (check-equal? (tls-peer-identity-peer-certs c-id) server-ders))
  ;; no ticket key: no ticket
  (define-values (c-id6 s-id6 est6 nst6) (resume #f (server-config #:ticket-key #f)))
  (check-false nst6))

;; =====================================================================
;; SNI selection, suites, HelloRetryRequest
;; =====================================================================
(let ()
  (define (select name) (and (equal? name "ec.example") (cons ec-ders ec-key)))
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (make-tls-config #:server-name "ec.example"))
               (make-tls-server (server-config #:sni-select select))))
  (check-equal? (tls-peer-identity-peer-certs c-id) ec-ders)
  (check-equal? (tls-peer-identity-server-name s-id) "ec.example")
  (define-values (c2 s2 c-id2 s-id2 c-evs2 s-evs2)
    (handshake (make-tls-client (make-tls-config #:server-name "other.example"))
               (make-tls-server (server-config #:sni-select select))))
  (check-equal? (tls-peer-identity-peer-certs c-id2) server-ders))
(let ()
  ;; the server takes the client's first suite among its own
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-config #:suites13 (list #x1303 #x1302 #x1301)))
               (make-tls-server (server-config #:suites13 (list #x1301 #x1302)))))
  (check-equal? (tls-established-suite (find-event tls-established? c-evs)) #x1302))
(let ()
  ;; the server accepts only P-256 while the client shares X25519: a HelloRetryRequest
  (define client (make-tls-client (client-config)))
  (define states '())
  (define-values (c1 out1 evs1) (tls-start client))
  (define server (make-tls-server (server-config #:groups (list GROUP-P256))))
  (define-values (s1 s-out1 s-evs1) (tls-step server (tls-input-bytes out1)))
  (check-equal? (machine-state s1) 'wait-client-hello-2)
  (check-equal? (bytes-ref s-out1 0) CT-HANDSHAKE)
  (check-true (server-hello-hrr? (decode-server-hello (handshake-body (subbytes s-out1 5)))))
  (define-values (c s c-id s-id c-evs s-evs) (handshake c1 s1 #:c-in s-out1))   ; c1 has the HRR still to read
  (check-equal? (tls-established-suite (find-event tls-established? c-evs)) #x1301)
  (check-equal? (tls-peer-identity-peer-certs c-id) server-ders)
  ;; and resumption after a retry
  (define nst (find-event tls-session-ticket? c-evs))
  (define-values (c2 s2 c-id2 s-id2 c-evs2 s-evs2)
    (handshake (make-tls-client (client-config #:session (tls-session-ticket-session nst)))
               (make-tls-server (server-config #:groups (list GROUP-P256)))))
  (check-true (tls-established-resumed? (find-event tls-established? c-evs2))))
(let ()
  ;; no group in common at all
  (define-values (c1 out1 evs1) (tls-start (make-tls-client (client-config #:groups (list GROUP-X25519)))))
  (define-values (s1 s-out1 s-evs1) (tls-step (make-tls-server (server-config #:groups (list GROUP-P521))) (tls-input-bytes out1)))
  (check-equal? (map tls-fatal-alert (filter tls-fatal? s-evs1)) (list ALERT-HANDSHAKE-FAILURE))
  (define-values (c2 c-out2 c-evs2) (tls-step c1 (tls-input-bytes s-out1)))
  (check-equal? c-evs2 (list (tls-fatal ALERT-HANDSHAKE-FAILURE "received handshake_failure" #f))))

;; =====================================================================
;; client certificates: requested, required, post-handshake
;; =====================================================================
(let ()
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-config #:identity client-identity))
               (make-tls-server (server-config #:client-cert 'require #:client-ca-names (list #"ca")))))
  (check-equal? (tls-peer-identity-peer-certs s-id) client-ders)
  (check-true (chain-ok? (tls-peer-identity-peer-certs s-id) 'client))
  (check-equal? (tls-established-peer-certs (find-event tls-established? s-evs)) client-ders)
  ;; the ticket carries the client's identity into a resumed handshake
  (define nst (find-event tls-session-ticket? c-evs))
  (define-values (c2 s2 c-id2 s-id2 c-evs2 s-evs2)
    (handshake (make-tls-client (client-config #:identity client-identity #:session (tls-session-ticket-session nst)))
               (make-tls-server (server-config #:client-cert 'require))))
  (check-true (tls-peer-identity-resumed? s-id2))
  (check-equal? (tls-peer-identity-peer-certs s-id2) client-ders))
(let ()
  ;; requested but the client has none: the server's caller sees no certificates
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-config)) (make-tls-server (server-config #:client-cert 'request))))
  (check-equal? (tls-peer-identity-peer-certs s-id) '()))
(let ()
  ;; required but the client has none: certificate_required after its Finished
  (define-values (c1 s1 c-evs1 s-evs1) (run (make-tls-client (client-config)) (make-tls-server (server-config #:client-cert 'require))))
  (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
  (define-values (c3 s3 c-evs3 s-evs3) (run c2 s1 #:s-in c-out))
  (check-equal? (map tls-fatal-alert (filter tls-fatal? s-evs3)) (list ALERT-CERTIFICATE-REQUIRED))
  (check-equal? c-evs3 (list (tls-fatal ALERT-CERTIFICATE-REQUIRED "received certificate_required" #f)))
  (check-equal? (machine-phase c3) 'closed)
  (check-equal? (machine-phase s3) 'closed))
(let ()
  ;; post-handshake authentication: the server asks, the client answers,
  ;; the server's caller decides; application data keeps flowing meanwhile
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-config #:identity client-identity)) (make-tls-server (server-config))))
  (check-equal? (tls-peer-identity-peer-certs s-id) '())
  (define-values (s1 s-out s-evs1) (tls-step s (tls-input-request-client-auth #t)))
  (define-values (c1 c-out c-evs1) (tls-step c (tls-input-send #"meanwhile")))
  (define-values (c2 s2 c-evs2 s-evs2) (run c1 s1 #:c-in s-out #:s-in c-out))
  (check-equal? (machine-phase s2) 'awaiting-decision)
  (check-equal? (app-bytes s-evs2) #"meanwhile")
  (define pid (find-event tls-peer-identity? s-evs2))
  (check-equal? (tls-peer-identity-when pid) 'post-handshake)
  (check-equal? (tls-peer-identity-peer-certs pid) client-ders)
  (check-equal? (machine-phase c2) 'open)
  (define-values (s3 s-out3 s-evs3) (tls-step s2 (tls-input-decide (tls-accept #t))))
  (check-equal? (machine-phase s3) 'open)
  (check-equal? s-evs3 '())
  (let*-values ([(c4 c-out4 _) (tls-step c2 (tls-input-send #"after pha"))]
                [(c5 s5 c-evs5 s-evs5) (run c4 s3 #:s-in c-out4)])
    (check-equal? (app-bytes s-evs5) #"after pha"))
  ;; a second request works; a request while one is pending is an error
  (define-values (s6 s-out6 s-evs6) (tls-step s3 (tls-input-request-client-auth #f)))
  (check-exn exn:fail? (lambda () (tls-step s6 (tls-input-request-client-auth #f))))
  ;; the client has no identity and one is required
  (define-values (c7 s7 c-id7 s-id7 c-evs7 s-evs7)
    (handshake (make-tls-client (client-config)) (make-tls-server (server-config))))
  (define-values (s8 s-out8 _) (tls-step s7 (tls-input-request-client-auth #t)))
  (define-values (c9 s9 c-evs9 s-evs9) (run c7 s8 #:c-in s-out8))
  (check-equal? (map tls-fatal-alert (filter tls-fatal? s-evs9)) (list ALERT-CERTIFICATE-REQUIRED))
  (check-equal? (machine-phase c9) 'closed)
  ;; not required: the empty answer is handed out
  (define-values (c10 s10 c-id10 s-id10 c-evs10 s-evs10)
    (handshake (make-tls-client (client-config)) (make-tls-server (server-config))))
  (define-values (s11 s-out11 _2) (tls-step s10 (tls-input-request-client-auth #f)))
  (define-values (c12 s12 c-evs12 s-evs12) (run c10 s11 #:c-in s-out11))
  (check-equal? (tls-peer-identity-peer-certs (find-event tls-peer-identity? s-evs12)) '())
  (check-exn exn:fail:contract? (lambda () (tls-step c12 (tls-input-request-client-auth #t)))))

(let ()
  ;; the client signs for a limited number of requests on one connection; the
  ;; limit is the configuration's, and an answer without a certificate is not
  ;; counted
  (define (answers limit identity n)
    (define-values (c s c-id s-id c-evs s-evs)
      (handshake (make-tls-client (make-tls-config #:server-name "localhost" #:identity identity
                                                   #:client-auth-limit limit))
                 (make-tls-server (server-config))))
    (let loop ([c c] [s s] [i 0])
      (cond
        [(= i n) (list i '())]
        [else
         (define-values (s1 s-out _1) (tls-step s (tls-input-request-client-auth #f)))
         (define-values (c1 s2 c-evs1 s-evs1) (run c s1 #:c-in s-out))
         (cond
           [(eq? (machine-phase c1) 'closed)
            (list i (map tls-fatal-alert (filter tls-fatal? (append c-evs1 s-evs1))))]
           [else
            (check-equal? (tls-peer-identity-peer-certs (find-event tls-peer-identity? s-evs1))
                          (if identity (car identity) '()))
            (define-values (s3 _2 _3) (tls-step s2 (tls-input-decide (tls-accept #t))))
            (loop c1 s3 (add1 i))])])))
  (define refused (list ALERT-UNEXPECTED-MESSAGE ALERT-UNEXPECTED-MESSAGE))
  (check-equal? (answers 3 client-identity 5) (list 3 refused))
  (check-equal? (answers 0 client-identity 5) (list 0 refused))
  (check-equal? (answers +inf.0 client-identity 5) (list 5 '()))
  (check-equal? (answers 0 #f 5) (list 5 '()))
  (check-equal? (tls-config-client-auth-limit (make-tls-config)) 100))

;; =====================================================================
;; the longest handshake message accepted
;; =====================================================================
(let ()
  (define (fatal evs) (cond [(find-event tls-fatal? evs) => tls-fatal-alert] [else #f]))
  ;; the header of a handshake message, in a plaintext record
  (define (record-of type len)
    (bytes 22 3 3 0 4 type (arithmetic-shift len -16) (bitwise-and 255 (arithmetic-shift len -8)) (bitwise-and 255 len)))
  (define (server-alert len . kws)
    (define-values (s out evs)
      (tls-step (make-tls-server (keyword-apply make-tls-config '(#:handshake-limit #:identity) (append kws (list server-identity)) '()))
                (tls-input-bytes (record-of HS-CLIENT-HELLO len))))
    (fatal evs))
  ;; the header alone decides: nothing of the body is waited for
  (check-equal? (server-alert 1001 1000) ALERT-DECODE-ERROR)
  (check-false (server-alert 1000 1000))
  (check-false (server-alert #xFFFFFF +inf.0))
  (check-equal? (tls-config-handshake-limit (make-tls-config)) 131072)
  (check-equal? (server-alert 131073 131072) ALERT-DECODE-ERROR)
  ;; the client bounds the server's messages: the certificate chain is the
  ;; longest here
  (define chain-length (apply + 4 (map (lambda (d) (+ 5 (bytes-length d))) server-ders)))
  (define (client-alert limit)
    (define-values (c s c-evs s-evs)
      (run (make-tls-client (make-tls-config #:server-name "localhost" #:handshake-limit limit))
           (make-tls-server (server-config))))
    (fatal c-evs))
  (check-equal? (client-alert (- chain-length 1)) ALERT-DECODE-ERROR)
  (check-false (client-alert chain-length)))

;; =====================================================================
;; the server rejects; ALPN required; the client rejects
;; =====================================================================
(let ()
  (define-values (c1 s1 c-evs1 s-evs1) (run (make-tls-client (client-config)) (make-tls-server (server-config))))
  (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
  (define-values (c3 s3 c-evs3 s-evs3) (run c2 s1 #:s-in c-out))
  (define-values (s4 s-out s-evs4) (tls-step s3 (tls-input-decide (tls-reject ALERT-ACCESS-DENIED "not you"))))
  (check-equal? s-evs4 (list (tls-fatal ALERT-ACCESS-DENIED "not you" #t)))
  (define-values (c5 c-out5 c-evs5) (tls-step c3 (tls-input-bytes s-out)))
  (check-equal? c-evs5 (list (tls-fatal ALERT-ACCESS-DENIED "received access_denied" #f))))
(let ()
  (define-values (c1 s1 c-evs1 s-evs1)
    (run (make-tls-client (make-tls-config #:server-name "localhost" #:alpn (list #"x")))
         (make-tls-server (server-config #:alpn-required? #t))))
  (check-equal? (map tls-fatal-alert (filter tls-fatal? s-evs1)) (list ALERT-NO-APPLICATION-PROTOCOL))
  (check-equal? (filter tls-fatal? c-evs1) (list (tls-fatal ALERT-NO-APPLICATION-PROTOCOL "received no_application_protocol" #f))))
(let ()
  (define-values (c1 s1 c-evs1 s-evs1) (run (make-tls-client (client-config)) (make-tls-server (server-config))))
  (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-reject ALERT-UNKNOWN-CA "x"))))
  (define-values (s2 s-out s-evs2) (tls-step s1 (tls-input-bytes c-out)))
  (check-equal? s-evs2 (list (tls-fatal ALERT-UNKNOWN-CA "received unknown_ca" #f)))
  (check-equal? (machine-phase s2) 'closed))

;; =====================================================================
;; one-byte transport pieces; determinism
;; =====================================================================
(for ([split '(1 7 100)])
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-config #:identity client-identity #:session saved-session))
               (make-tls-server (server-config #:client-cert 'request)) #:split split))
  (check-true (tls-established-resumed? (find-event tls-established? c-evs)))
  (let*-values ([(c1 c-out _) (tls-step c (tls-input-send (make-bytes 20000 3)))]
                [(c2 s2 c-evs s-evs) (run c1 s #:s-in c-out #:split split)])
    (check-equal? (app-bytes s-evs) (make-bytes 20000 3))))
(let ()
  (define (counter-random)
    (define i 0)
    (lambda (n) (begin0 (make-bytes n (modulo (+ i 1) 256)) (set! i (add1 i)))))
  ;; deterministic signatures: Ed25519 on the server
  (define ed-ders (pem->der-list (fixture "server_ed25519_crt.pem")))
  (define ed-key (pem->private-key (fixture "server_ed25519_key.pem")))
  ;; every byte each side sends, plus the key log and what arrived
  (define (streams)
    (define c0 (make-tls-client (make-tls-config #:server-name "localhost" #:random-bytes (counter-random) #:now (lambda () 1000.0))))
    (define s0 (make-tls-server (make-tls-config #:identity (cons ed-ders ed-key) #:ticket-key ticket-key
                                                 #:random-bytes (counter-random) #:now (lambda () 2000.0))))
    (define-values (c1 s1 c-evs1 s-evs1) (run c0 s0))
    (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
    (define-values (c3 s3 c-evs3 s-evs3) (run c2 s1 #:s-in c-out))
    (define-values (s4 s-out s-evs4) (tls-step s3 (tls-input-decide (tls-accept #t))))
    (define-values (c5 c-out5 c-evs5) (tls-step c3 (tls-input-bytes s-out)))
    (define-values (c6 c-out6 _) (tls-step c5 (tls-input-send #"deterministic")))
    (define-values (s6 s-out6 s-evs6) (tls-step s4 (tls-input-bytes c-out6)))
    (list c-out c-out6 s-out (map tls-keylog-line (filter tls-keylog? c-evs1)) (app-bytes s-evs6)))
  (check-equal? (streams) (streams))
  (check-equal? (list-ref (streams) 4) #"deterministic"))

;; a server with only an sni-select (no default identity) answers an unknown
;; name with unrecognized_name, not a Racket exception
(let ()
  (define server (make-tls-server (make-tls-config #:sni-select (lambda (name) (and (equal? name "known") (cons server-ders server-key))))))
  (define client (make-tls-client (make-tls-config #:server-name "unknown")))
  (define-values (c1 ch evs) (tls-start client))
  (define-values (s1 out s-evs) (tls-step server (tls-input-bytes ch)))
  (check-equal? (machine-phase s1) 'closed)
  (check-equal? (tls-fatal-alert (find-event tls-fatal? s-evs)) ALERT-UNRECOGNIZED-NAME))
