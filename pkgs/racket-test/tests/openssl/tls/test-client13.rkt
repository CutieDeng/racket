#lang racket/base

;; The TLS 1.3 client machine against the previous engine's server over
;; in-process pipes: full handshake with ALPN, SNI, key log and channel
;; binding material; the caller's decision; echo traffic; NewSessionTicket
;; and resumption; KeyUpdate; close_notify; client certificates; a
;; stapled OCSP response; one-byte-at-a-time input; hand-built
;; ServerHello / HelloRetryRequest / alert records; determinism under an
;; injected random source.

(require rackunit
         racket/file
         racket/runtime-path
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/tls/record
         openssl/private/tls/keysched
         openssl/private/rktcrypto-x509
         openssl/private/rktcrypto-verify
         openssl/private/rktcrypto-ffi
         (only-in openssl/private/rktcrypto-tls13
                  tls13-accept tls-conn-read-bytes tls-conn-write-bytes tls-conn-close-notify
                  tls-conn-peer-certs tls-conn-verified tls-conn-alpn tls-conn-request-key-update))

(define-runtime-path fixtures "..")
(define (fixture n) (file->bytes (build-path fixtures n)))
(define ca-ders (pem->der-list (fixture "cacert.pem")))
(define server-ders (pem->der-list (fixture "server_crt.pem")))
(define server-key (pem->private-key (fixture "server_key.pem")))
(define client-ders (pem->der-list (fixture "client_crt.pem")))
(define client-key (pem->private-key (fixture "client_key.pem")))

;; ---- the old server in a thread, echoing application data ----
(define base-opts
  (hash 'cert-ders server-ders 'key server-key 'alpn (list #"h2" #"http/1.1")
        'tls12-only? #f 'alpn-allow-no-match? #t 'client-ca-anchors ca-ders))
;; -> (values client-in client-out result-channel); the channel yields the
;; server's tls-conn once its handshake is done, or the exception it raised
(define (start-old-server [extra (hash)])
  (define-values (c-in s-out) (make-pipe))
  (define-values (s-in c-out) (make-pipe))
  (define result (make-channel))
  (define opts (for/fold ([h base-opts]) ([(k v) (in-hash extra)]) (hash-set h k v)))
  (thread
   (lambda ()
     (define conn (with-handlers ([exn:fail? (lambda (e) (channel-put result e) #f)])
                    (tls13-accept s-in s-out opts)))
     (when conn
       (channel-put result conn)
       (with-handlers ([exn:fail? void])
         (let loop ()
           (define bs (tls-conn-read-bytes conn 4096))
           (cond
             [(eof-object? bs) (tls-conn-close-notify conn)]
             [else (tls-conn-write-bytes conn bs) (loop)]))))))
  (values c-in c-out result))

;; ---- a blocking driver for the client machine ----
(struct driver (box in out) #:mutable)
(define (make-driver m in out) (driver (box m) in out))
(define (driver-m d) (unbox (driver-box d)))
(define (step! d input)
  (define-values (m out evs) (tls-step (driver-m d) input))
  (set-box! (driver-box d) m)
  (write-bytes out (driver-out d))
  (flush-output (driver-out d))
  evs)
;; one transport read (at most `n` bytes) fed to the machine
(define (read-step! d [n 4096])
  (define buf (make-bytes n))
  (define got (read-bytes-avail! buf (driver-in d)))
  (if (eof-object? got) 'eof (step! d (tls-input-bytes (subbytes buf 0 got)))))
;; read and step until `stop?` holds of the machine and the events so far
(define (run-until! d stop? #:read-size [n 4096])
  (let loop ([acc '()])
    (cond
      [(stop? (driver-m d) acc) acc]
      [else
       (define evs (read-step! d n))
       (when (eq? evs 'eof) (error 'run-until! "transport EOF; events so far: ~a" acc))
       (loop (append acc evs))])))
(define (phase? p) (lambda (m acc) (eq? (machine-phase m) p)))
(define (event? pred) (lambda (m acc) (ormap pred acc)))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (count-events pred evs) (for/sum ([e (in-list evs)]) (if (pred e) 1 0)))

(define (chain-ok? certs) (with-handlers ([exn:fail? (lambda (e) #f)]) (verify-chain certs ca-ders #:purpose 'server) #t))

;; =====================================================================
;; full handshake, traffic, ticket, key update, close
;; =====================================================================
(define captured-session #f)
(let ()
  (define-values (in out result) (start-old-server (hash 'ticket-store (make-hash))))
  (define d (make-driver (make-tls-client (make-tls-config #:server-name "localhost" #:alpn (list #"http/1.1" #"h2") #:keylog? #t))
                         in out))
  (define evs0 (step! d (tls-input-bytes #"")))      ; the first flight
  (check-equal? evs0 (list (tls-need-input)))
  (check-equal? (machine-phase (driver-m d)) 'handshake)
  (check-equal? (machine-state (driver-m d)) 'wait-server-hello)
  (define evs1 (run-until! d (phase? 'awaiting-decision)))
  (define id (find-event tls-peer-identity? evs1))
  (check-true (tls-peer-identity? id))
  (check-equal? (tls-peer-identity-role id) 'client)
  (check-equal? (tls-peer-identity-version id) 'tls13)
  (check-equal? (tls-peer-identity-peer-certs id) server-ders)
  (check-false (tls-peer-identity-resumed? id))
  (check-equal? (tls-peer-identity-server-name id) "localhost")
  (check-false (tls-peer-identity-ocsp-staple id))
  (check-equal? (tls-peer-identity-when id) 'handshake)
  (check-true (chain-ok? (tls-peer-identity-peer-certs id)))
  ;; key log: the two handshake lines before the identity, the three application lines after
  (define klog (filter tls-keylog? evs1))
  (check-equal? (map (lambda (e) (car (regexp-match #rx"^[A-Z_0-9]+" (tls-keylog-line e)))) klog)
                '("CLIENT_HANDSHAKE_TRAFFIC_SECRET" "SERVER_HANDSHAKE_TRAFFIC_SECRET"
                  "CLIENT_TRAFFIC_SECRET_0" "SERVER_TRAFFIC_SECRET_0" "EXPORTER_SECRET"))
  (check-false (find-event tls-established? evs1))
  ;; application data given now is held until the handshake completes
  (check-equal? (step! d (tls-input-send #"early ")) '())
  ;; accept
  (define evs2 (step! d (tls-input-decide (tls-accept #t))))
  (define est (find-event tls-established? evs2))
  (check-true (tls-established? est))
  (check-equal? (tls-established-version est) 'tls13)
  (check-equal? (tls-established-suite est) #x1301)
  (check-equal? (tls-established-alpn est) #"h2")        ; the server's preference among ours
  (check-equal? (tls-established-server-name est) "localhost")
  (check-false (tls-established-resumed? est))
  (check-true (tls-established-verified? est))
  (check-equal? (tls-established-peer-certs est) server-ders)
  (define b (tls-established-binding est))
  (check-equal? (tls-binding-alg b) SHA256)
  (check-equal? (bytes-length (tls-binding-exporter-master b)) 32)
  (check-equal? (tls-binding-server-cert-der b) (car server-ders))
  (check-false (tls-binding-tls-unique b))
  (check-equal? (machine-phase (driver-m d)) 'open)
  (define conn (channel-get result))
  (check-false (exn? conn))
  (check-equal? (tls-conn-alpn conn) #"h2")
  ;; echo: the queued "early " and more
  (step! d (tls-input-send #"hello"))
  (define evs3 (run-until! d (lambda (m acc) (equal? (apply bytes-append (map tls-app-data-bytes (filter tls-app-data? acc))) #"early hello"))))
  ;; the ticket arrived with the echo or before it
  (define nst (find-event tls-session-ticket? evs3))
  (check-true (tls-session-ticket? nst))
  (define s (tls-session-ticket-session nst))
  (check-equal? (tls-session13-suite s) #x1301)
  (check-equal? (bytes-length (tls-session13-psk s)) 32)
  (check-equal? (tls-session13-alpn s) #"h2")
  (check-equal? (tls-session13-server-name s) "localhost")
  (check-equal? (tls-session13-peer-certs s) server-ders)
  (check-equal? (tls-session13-lifetime s) 7200)
  (set! captured-session s)
  ;; KeyUpdate requested from the peer: it answers with its own, both directions keep working
  (step! d (tls-input-key-update #t))
  (step! d (tls-input-send #"after update"))
  (define evs4 (run-until! d (event? tls-app-data?)))
  (check-equal? (count-events tls-key-updated? evs4) 1)
  (check-equal? (tls-app-data-bytes (find-event tls-app-data? evs4)) #"after update")
  ;; a KeyUpdate from the server (not requesting one back)
  (tls-conn-request-key-update conn)
  (tls-conn-write-bytes conn #"server side")
  (define evs5 (run-until! d (event? tls-app-data?)))
  (check-equal? (count-events tls-key-updated? evs5) 1)
  (check-equal? (tls-app-data-bytes (find-event tls-app-data? evs5)) #"server side")
  (step! d (tls-input-send #"still fine"))
  (check-equal? (tls-app-data-bytes (find-event tls-app-data? (run-until! d (event? tls-app-data?)))) #"still fine")
  ;; the server closes first (the old engine answers no close_notify once the
  ;; peer has closed): its close_notify arrives as peer-closed, then ours goes out
  (tls-conn-close-notify conn)
  (define evs6 (run-until! d (event? tls-peer-closed?)))
  (check-true (machine-read-closed? (driver-m d)))
  (check-false (machine-write-closed? (driver-m d)))
  (check-equal? (machine-phase (driver-m d)) 'open)
  (check-equal? (step! d (tls-input-close)) '())
  (check-true (machine-write-closed? (driver-m d)))
  (check-equal? (step! d (tls-input-close)) '())
  (close-output-port out)
  (check-exn exn:fail:contract? (lambda () (tls-step (driver-m d) (tls-input-decide (tls-accept #t))))))

;; =====================================================================
;; resumption
;; =====================================================================
(let ()
  (define store (make-hash))
  ;; a first connection to fill the server's ticket store, then a second one offering the ticket
  (define (connect session)
    (define-values (in out result) (start-old-server (hash 'ticket-store store)))
    (define d (make-driver (make-tls-client (make-tls-config #:server-name "localhost" #:alpn (list #"h2") #:session session)) in out))
    (step! d (tls-input-bytes #""))
    (define evs (run-until! d (phase? 'awaiting-decision)))
    (define id (find-event tls-peer-identity? evs))
    (define evs2 (step! d (tls-input-decide (tls-accept #t))))
    (define est (find-event tls-established? evs2))
    (define conn (channel-get result))
    (step! d (tls-input-send #"ping"))
    (define evs3 (run-until! d (event? tls-app-data?)))
    (values id est (find-event tls-session-ticket? (append evs evs2 evs3)) conn d out))
  (define-values (id1 est1 nst1 conn1 d1 out1) (connect #f))
  (check-false (tls-peer-identity-resumed? id1))
  (check-true (tls-session-ticket? nst1))
  (define-values (id2 est2 nst2 conn2 d2 out2) (connect (tls-session-ticket-session nst1)))
  (check-true (tls-peer-identity-resumed? id2))
  (check-equal? (tls-peer-identity-peer-certs id2) server-ders)
  (check-true (tls-established-resumed? est2))
  (check-equal? (tls-established-suite est2) #x1301)
  (check-equal? (tls-established-alpn est2) #"h2")
  (check-equal? (tls-established-peer-certs est2) server-ders)
  (check-equal? (tls-conn-alpn conn2) #"h2")
  (step! d1 (tls-input-close)) (step! d2 (tls-input-close))
  (close-output-port out1) (close-output-port out2))

;; =====================================================================
;; the caller rejects
;; =====================================================================
(let ()
  (define-values (in out result) (start-old-server))
  (define d (make-driver (make-tls-client (make-tls-config #:server-name "localhost")) in out))
  (step! d (tls-input-bytes #""))
  (run-until! d (phase? 'awaiting-decision))
  (define-values (m out-bs evs) (tls-step (driver-m d) (tls-input-decide (tls-reject ALERT-UNKNOWN-CA "no anchor"))))
  (check-equal? evs (list (tls-fatal ALERT-UNKNOWN-CA "no anchor" #t)))
  (check-equal? (machine-phase m) 'closed)
  ;; one protected alert record went out
  (check-equal? (bytes-ref out-bs 0) CT-APPLICATION-DATA)
  (check-equal? (bytes-length out-bs) (+ 5 2 1 16))
  (write-bytes out-bs out) (flush-output out)
  (define r (channel-get result))
  (check-true (exn? r))
  (check-regexp-match #rx"unknown_ca" (exn-message r))
  ;; nothing more is accepted
  (check-exn exn:fail:contract? (lambda () (tls-step m (tls-input-send #"x"))))
  (let-values ([(m2 o2 e2) (tls-step m (tls-input-bytes #"garbage"))])
    (check-equal? e2 '()) (check-equal? o2 #"")))

;; =====================================================================
;; client certificates: requested and sent; required and missing
;; =====================================================================
(let ()
  (define-values (in out result) (start-old-server (hash 'request-client-cert #t 'require-client-cert #t)))
  (define d (make-driver (make-tls-client (make-tls-config #:server-name "localhost" #:identity (cons client-ders client-key))) in out))
  (step! d (tls-input-bytes #""))
  (run-until! d (phase? 'awaiting-decision))
  (define evs (step! d (tls-input-decide (tls-accept #t))))
  (check-true (tls-established? (find-event tls-established? evs)))
  (define conn (channel-get result))
  (check-false (exn? conn))
  (check-equal? (tls-conn-peer-certs conn) client-ders)
  (check-true (tls-conn-verified conn))
  (step! d (tls-input-send #"authenticated"))
  (check-equal? (tls-app-data-bytes (find-event tls-app-data? (run-until! d (event? tls-app-data?)))) #"authenticated")
  (step! d (tls-input-close)) (close-output-port out))
(let ()
  ;; no identity configured: an empty Certificate goes out and the server
  ;; answers with certificate_required
  (define-values (in out result) (start-old-server (hash 'request-client-cert #t 'require-client-cert #t)))
  (define d (make-driver (make-tls-client (make-tls-config #:server-name "localhost")) in out))
  (step! d (tls-input-bytes #""))
  (run-until! d (phase? 'awaiting-decision))
  (define evs (step! d (tls-input-decide (tls-accept #t))))
  (check-true (tls-established? (find-event tls-established? evs)))
  (define evs2 (run-until! d (phase? 'closed)))
  (check-equal? (find-event tls-fatal? evs2) (tls-fatal ALERT-CERTIFICATE-REQUIRED "received certificate_required" #f))
  (check-true (exn? (channel-get result)))
  (close-output-port out))

;; =====================================================================
;; OCSP staple, one-byte reads, ec server certificate
;; =====================================================================
(let ()
  (define-values (in out result) (start-old-server (hash 'ocsp-staple #"not really an OCSP response")))
  (define d (make-driver (make-tls-client (make-tls-config #:server-name "localhost" #:ocsp-request? #t)) in out))
  (step! d (tls-input-bytes #""))
  (define evs (run-until! d (phase? 'awaiting-decision) #:read-size 1))
  (define id (find-event tls-peer-identity? evs))
  (check-equal? (tls-peer-identity-ocsp-staple id) #"not really an OCSP response")
  ;; one byte per step: every step but the last reports need-input and nothing else
  (check-true (> (count-events tls-need-input? evs) 100))
  (define evs2 (step! d (tls-input-decide (tls-accept #f))))
  (check-false (tls-established-verified? (find-event tls-established? evs2)))
  (check-false (exn? (channel-get result)))
  (step! d (tls-input-send #"bytewise"))
  (check-equal? (tls-app-data-bytes (find-event tls-app-data? (run-until! d (event? tls-app-data?) #:read-size 1))) #"bytewise")
  (step! d (tls-input-close)) (close-output-port out))
(let ()
  (define ec-ders (pem->der-list (fixture "server_ec_crt.pem")))
  (define ec-key (pem->private-key (fixture "server_ec_key.pem")))
  (define-values (in out result) (start-old-server (hash 'cert-ders ec-ders 'key ec-key)))
  (define d (make-driver (make-tls-client (make-tls-config #:server-name "localhost" #:suites13 (list #x1303 #x1302))) in out))
  (step! d (tls-input-bytes #""))
  (define id (find-event tls-peer-identity? (run-until! d (phase? 'awaiting-decision))))
  (check-equal? (tls-peer-identity-peer-certs id) ec-ders)
  (define est (find-event tls-established? (step! d (tls-input-decide (tls-accept #t)))))
  (check-equal? (tls-established-suite est) #x1303)
  (check-false (exn? (channel-get result)))
  (step! d (tls-input-close)) (close-output-port out))

;; =====================================================================
;; hand-built server records
;; =====================================================================
(define (fresh-client [cfg (make-tls-config #:server-name "h")])
  (define m (make-tls-client cfg))
  (define-values (m1 out evs) (tls-start m))
  (define ch (decode-client-hello (handshake-body (subbytes out 5))))
  (values m1 ch))
(define (sh-record random suite exts #:sid sid #:version [version VERSION-TLS12])
  (plaintext-record CT-HANDSHAKE (encode-server-hello (server-hello version random sid suite 0 exts))))
(define (alert-of out) (and (>= (bytes-length out) 7) (= (bytes-ref out 0) CT-ALERT) (bytes-ref out 6)))
(let-values ([(m ch) (fresh-client)])
  (define sid (client-hello-session-id ch))
  (define sv (make-ext-supported-versions/server VERSION-TLS13))
  (define share (let ([ks (parse-key-share/client (find-ext (client-hello-extensions ch) EXT-KEY-SHARE))])
                  (make-ext-key-share/server (car (car ks)) (cdr (car ks)))))
  ;; legacy_version
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (make-bytes 32 1) #x1301 (list sv share) #:sid sid #:version #x0302)))])
    (check-equal? (alert-of out) ALERT-ILLEGAL-PARAMETER)
    (check-equal? (map tls-fatal-alert (filter tls-fatal? evs)) (list ALERT-ILLEGAL-PARAMETER))
    (check-equal? (machine-phase m2) 'closed))
  ;; a suite we did not offer
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (make-bytes 32 1) #xC02F (list sv share) #:sid sid)))])
    (check-equal? (alert-of out) ALERT-ILLEGAL-PARAMETER))
  ;; session id not echoed
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (make-bytes 32 1) #x1301 (list sv share) #:sid #"")))])
    (check-equal? (alert-of out) ALERT-ILLEGAL-PARAMETER))
  ;; no key_share
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (make-bytes 32 1) #x1301 (list sv) #:sid sid)))])
    (check-equal? (alert-of out) ALERT-MISSING-EXTENSION))
  ;; TLS 1.2 chosen with the downgrade sentinel
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (bytes-append (make-bytes 24 1) DOWNGRADE-TLS12) #xC02F '() #:sid sid)))])
    (check-equal? (alert-of out) ALERT-ILLEGAL-PARAMETER)
    (check-regexp-match #rx"downgrade" (tls-fatal-message (find-event tls-fatal? evs))))
  ;; a peer alert: no answer, closed
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (plaintext-record CT-ALERT (bytes 2 ALERT-HANDSHAKE-FAILURE))))])
    (check-equal? out #"")
    (check-equal? evs (list (tls-fatal ALERT-HANDSHAKE-FAILURE "received handshake_failure" #f)))
    (check-equal? (machine-phase m2) 'closed))
  ;; application data before the handshake
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (plaintext-record CT-APPLICATION-DATA #"x")))])
    (check-equal? (alert-of out) ALERT-UNEXPECTED-MESSAGE))
  ;; a middlebox ChangeCipherSpec is ignored; a record of an unknown type is not
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (plaintext-record CT-CHANGE-CIPHER-SPEC CCS-BODY)))])
    (check-equal? out #"") (check-equal? evs (list (tls-need-input))))
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (plaintext-record 99 #"x")))])
    (check-equal? (alert-of out) ALERT-UNEXPECTED-MESSAGE))
  ;; the old value is untouched by all of the above
  (check-equal? (machine-phase m) 'handshake))

;; HelloRetryRequest: a new share for the named group, the cookie echoed,
;; the same session id; a second HRR is refused
(let-values ([(m ch) (fresh-client (make-tls-config #:server-name "h" #:groups (list GROUP-X25519 GROUP-P256)))])
  (define sid (client-hello-session-id ch))
  (define hrr (sh-record HRR-RANDOM #x1302
                         (list (make-ext-supported-versions/server VERSION-TLS13)
                               (make-ext-key-share/hrr GROUP-P256)
                               (make-ext-cookie #"c00kie"))
                         #:sid sid))
  (define-values (m2 out evs) (tls-step m (tls-input-bytes hrr)))
  (check-equal? evs (list (tls-need-input)))
  (check-equal? (machine-state m2) 'wait-server-hello-2)
  (define ch2 (decode-client-hello (handshake-body (subbytes out 5))))
  (check-equal? (client-hello-session-id ch2) sid)
  (check-equal? (client-hello-random ch2) (client-hello-random ch))
  (check-equal? (client-hello-cipher-suites ch2) (client-hello-cipher-suites ch))
  (define shares (parse-key-share/client (find-ext (client-hello-extensions ch2) EXT-KEY-SHARE)))
  (check-equal? (map car shares) (list GROUP-P256))
  (check-equal? (bytes-length (cdr (car shares))) 65)
  (check-equal? (parse-cookie (find-ext (client-hello-extensions ch2) EXT-COOKIE)) #"c00kie")
  ;; the extension order is the original one with the cookie inserted before server_name
  (check-equal? (map ext-type (client-hello-extensions ch2))
                (list EXT-SUPPORTED-VERSIONS EXT-SUPPORTED-GROUPS EXT-EC-POINT-FORMATS EXT-SIGNATURE-ALGORITHMS
                      EXT-KEY-SHARE EXT-EXTENDED-MASTER-SECRET EXT-RENEGOTIATION-INFO EXT-ENCRYPT-THEN-MAC
                      EXT-POST-HANDSHAKE-AUTH EXT-COOKIE EXT-SERVER-NAME))
  (let-values ([(m3 out3 evs3) (tls-step m2 (tls-input-bytes hrr))])
    (check-equal? (alert-of out3) ALERT-UNEXPECTED-MESSAGE))
  ;; a group already supplied, or not offered
  (for ([g (list GROUP-X25519 GROUP-P521)])
    (let-values ([(m3 out3 evs3) (tls-step m (tls-input-bytes (sh-record HRR-RANDOM #x1301 (list (make-ext-supported-versions/server VERSION-TLS13) (make-ext-key-share/hrr g)) #:sid sid)))])
      (check-equal? (alert-of out3) ALERT-ILLEGAL-PARAMETER)))
  ;; an HRR that changes nothing
  (let-values ([(m3 out3 evs3) (tls-step m (tls-input-bytes (sh-record HRR-RANDOM #x1301 (list (make-ext-supported-versions/server VERSION-TLS13)) #:sid sid)))])
    (check-equal? (alert-of out3) ALERT-ILLEGAL-PARAMETER)))

;; =====================================================================
;; determinism: the same injected randomness gives the same ClientHello
;; =====================================================================
(define (counter-random)
  (define i 0)
  (lambda (n) (begin0 (make-bytes n (modulo (+ i 1) 256)) (set! i (add1 i)))))
(let ()
  (define (first-flight) (let-values ([(m out evs) (tls-start (make-tls-client (make-tls-config #:server-name "h" #:alpn (list #"x") #:random-bytes (counter-random))))]) out))
  (check-equal? (first-flight) (first-flight))
  (check-not-equal? (first-flight)
                    (let-values ([(m out evs) (tls-start (make-tls-client (make-tls-config #:server-name "h" #:alpn (list #"x"))))]) out)))
;; the ClientHello's shape
(let-values ([(m ch) (fresh-client (make-tls-config #:server-name "example.com" #:alpn (list #"h2") #:ocsp-request? #t #:ticket12 #""))])
  (check-equal? (client-hello-version ch) VERSION-TLS12)
  (check-equal? (bytes-length (client-hello-session-id ch)) 32)
  (check-equal? (client-hello-cipher-suites ch) (append SUITES13 SUITES12))
  (check-equal? (client-hello-compression ch) (bytes 0))
  (check-equal? (map ext-type (client-hello-extensions ch))
                (list EXT-SUPPORTED-VERSIONS EXT-SUPPORTED-GROUPS EXT-EC-POINT-FORMATS EXT-STATUS-REQUEST EXT-SIGNATURE-ALGORITHMS
                      EXT-KEY-SHARE EXT-EXTENDED-MASTER-SECRET EXT-RENEGOTIATION-INFO EXT-ENCRYPT-THEN-MAC
                      EXT-POST-HANDSHAKE-AUTH EXT-SERVER-NAME EXT-ALPN EXT-SESSION-TICKET))
  (check-equal? (parse-supported-versions/client (find-ext (client-hello-extensions ch) EXT-SUPPORTED-VERSIONS)) (list VERSION-TLS13 VERSION-TLS12))
  (check-equal? (parse-supported-groups (find-ext (client-hello-extensions ch) EXT-SUPPORTED-GROUPS))
                (list GROUP-X25519 GROUP-P256 GROUP-P384 GROUP-P521 GROUP-FFDHE2048 GROUP-FFDHE3072 GROUP-FFDHE4096))
  (check-equal? (parse-server-name (find-ext (client-hello-extensions ch) EXT-SERVER-NAME)) "example.com"))
(let-values ([(m ch) (fresh-client (make-tls-config #:versions '(tls13) #:server-name "h"))])
  (check-equal? (client-hello-cipher-suites ch) SUITES13)
  (check-equal? (parse-supported-versions/client (find-ext (client-hello-extensions ch) EXT-SUPPORTED-VERSIONS)) (list VERSION-TLS13))
  (check-equal? (parse-supported-groups (find-ext (client-hello-extensions ch) EXT-SUPPORTED-GROUPS)) (list GROUP-X25519 GROUP-P256 GROUP-P384 GROUP-P521))
  (check-false (has-ext? (client-hello-extensions ch) EXT-ENCRYPT-THEN-MAC)))
