#lang racket/base

;; The client and server machines negotiating TLS 1.2 in memory (no ports,
;; no threads), with the config forced to 1.2 only. Covers every 1.2 suite family
;; (ECDHE and DHE, GCM, ChaCha20, AES-CBC with EtM and MtE), EMS on and off,
;; ALPN, client certificates, tickets and resumption (including tls-unique
;; coming from the server Finished on resumption), and the channel-binding
;; material.

(require rackunit
         racket/file
         racket/list
         racket/runtime-path
         racket/port
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/tls/keysched
         openssl/private/tls/record
         openssl/private/tls/ticket
         openssl/private/tls/conn12
         openssl/private/rktcrypto-x509
         openssl/private/rktcrypto-ffi)

(define-runtime-path fixtures "..")
(define (fixture n) (file->bytes (build-path fixtures n)))
(define ca-ders (pem->der-list (fixture "cacert.pem")))
(define server-ders (pem->der-list (fixture "server_crt.pem")))
(define server-key (pem->private-key (fixture "server_key.pem")))
(define ec-ders (pem->der-list (fixture "server_ec_crt.pem")))
(define ec-key (pem->private-key (fixture "server_ec_key.pem")))
(define client-ders (pem->der-list (fixture "client_crt.pem")))
(define client-key (pem->private-key (fixture "client_key.pem")))
(define ticket-key (make-bytes 32 7))

;; ---------- in-memory machine-to-machine ----------
(define (feed m bs) (tls-step m (tls-input-bytes bs)))
(define (run c s #:c-in [c-in #""] #:s-in [s-in #""])
  (let loop ([c c] [s s] [c-in c-in] [s-in s-in] [c-evs '()] [s-evs '()] [first? #t])
    (cond
      [(and (not first?) (zero? (bytes-length c-in)) (zero? (bytes-length s-in))) (values c s c-evs s-evs)]
      [else
       (define-values (c* c-out c-ev) (feed c c-in))
       (define-values (s* s-out s-ev) (feed s (bytes-append s-in c-out)))
       (loop c* s* s-out #"" (append c-evs c-ev) (append s-evs s-ev) #f)])))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (app-bytes evs) (apply bytes-append (map tls-app-data-bytes (filter tls-app-data? evs))))

(define (handshake client server #:c-in [c-in #""])
  (define-values (c1 s1 c-evs1 s-evs1) (run client server #:c-in c-in))
  (check-equal? (machine-phase c1) 'awaiting-decision (format "client reached ~a: ~a" (machine-state c1) (map (lambda (e) (if (tls-fatal? e) e (object-name e))) (append c-evs1 s-evs1))))
  (define c-id (find-event tls-peer-identity? c-evs1))
  (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
  (define-values (c3 s3 c-evs3 s-evs3) (run c2 s1 #:s-in c-out))
  (check-equal? (machine-phase s3) 'awaiting-decision)
  (define s-id (find-event tls-peer-identity? s-evs3))
  (define-values (s4 s-out s-evs4) (tls-step s3 (tls-input-decide (tls-accept #t))))
  (define-values (c5 s5 c-evs5 s-evs5) (run c3 s4 #:c-in s-out))
  (check-equal? (machine-phase c5) 'open)
  (check-equal? (machine-phase s5) 'open)
  (values c5 s5 c-id s-id (append c-evs1 c-evs2 c-evs3 c-evs5) (append s-evs1 s-evs3 s-evs4 s-evs5)))

(define (client-cfg suite #:session [session #f] #:identity [identity #f] #:alpn [alpn '()])
  (make-tls-config #:versions '(tls12) #:server-name "localhost" #:suites12 (list suite)
                   #:session session #:identity identity #:alpn alpn))
(define (server-cfg #:identity [identity (cons server-ders server-key)] #:alpn [alpn '()]
                    #:client-cert [cc #f] #:ticket-key [tk #f] #:now [now current-inexact-milliseconds])
  (make-tls-config #:versions '(tls12) #:identity identity #:alpn alpn #:client-cert cc #:ticket-key tk #:now now))

;; every 1.2 suite completes in memory, both sides agree, traffic flows
(for ([suite (in-list SUITES12)])
  (define ecdsa? (eq? (suite12-sig (suite12-ref suite)) (quote ecdsa)))
  (define id (if ecdsa? (cons ec-ders ec-key) (cons server-ders server-key)))
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-cfg suite)) (make-tls-server (server-cfg #:identity id))))
  (define c-est (find-event tls-established? c-evs))
  (define s-est (find-event tls-established? s-evs))
  (check-equal? (tls-established-version c-est) 'tls12 (format "suite ~x" suite))
  (check-equal? (tls-established-suite c-est) suite)
  (check-equal? (tls-established-suite s-est) suite)
  (check-equal? (tls-peer-identity-peer-certs c-id) (car id))
  (check-equal? (tls-peer-identity-peer-certs s-id) (quote ()))
  (check-true (tls-established-verified? c-est))
  ;; tls-unique is the client Finished, the same on both sides
  (check-equal? (tls-binding-tls-unique (tls-established-binding c-est)) (tls-binding-tls-unique (tls-established-binding s-est)))
  (check-equal? (bytes-length (tls-binding-tls-unique (tls-established-binding c-est))) 12)
  (check-false (tls-binding-exporter-master (tls-established-binding c-est)))
  (check-equal? (tls-binding-server-cert-der (tls-established-binding s-est)) (car (car id)))
  ;; the RFC 5705 exporter (tls-exporter on TLS 1.2; the extended master
  ;; secret is negotiated): the same on both sides, and a function of the
  ;; label, of the context, and of whether there is a context
  (let ([c-export (tls-binding-exporter (tls-established-binding c-est))]
        [s-export (tls-binding-exporter (tls-established-binding s-est))]
        [label #"EXPORTER-Channel-Binding"])
    (check-true (procedure? c-export) (format "suite ~x" suite))
    (check-equal? (c-export label #"" 32) (s-export label #"" 32))
    (check-equal? (bytes-length (c-export label #"" 32)) 32)
    (check-equal? (c-export label #f 20) (s-export label #f 20))
    (check-not-equal? (c-export label #"" 32) (c-export label #f 32))
    (check-not-equal? (c-export label #"" 32) (c-export label #"x" 32))
    (check-not-equal? (c-export label #"" 32) (c-export #"EXPORTER-other" #"" 32)))
  ;; traffic both ways
  (let*-values ([(c1 c-out _) (tls-step c (tls-input-send (make-bytes 40000 3)))]
                [(c2 s2 ce se) (run c1 s #:s-in c-out)])
    (check-equal? (app-bytes se) (make-bytes 40000 3))
    (let*-values ([(s3 s-out _) (tls-step s2 (tls-input-send #"pong"))]
                  [(c4 s4 ce se) (run c2 s3 #:c-in s-out)])
      (check-equal? (app-bytes ce) #"pong"))))

;; the exporter's value: RFC 5705 section 4, PRF(master_secret, label,
;; client_random + server_random [+ context_length + context]), computed
;; here from the hello messages' randoms with P_SHA256 written out
(let ()
  (define-values (c1 ch-rec _c) (tls-step (make-tls-client (client-cfg #xC02F)) (tls-input-bytes #"")))
  (define-values (s1 sh-recs _s) (tls-step (make-tls-server (server-cfg)) (tls-input-bytes ch-rec)))
  ;; record header (5), handshake header (4), legacy_version (2), random (32)
  (define client-random (subbytes ch-rec 11 43))
  (define server-random (subbytes sh-recs 11 43))
  (define-values (c s c-id s-id c-evs s-evs) (handshake c1 s1 #:c-in sh-recs))
  (define master (conn12-master (machine-conn c)))
  (define (p-sha256 secret seed n)
    (let loop ([a (hmac SHA256 secret seed)] [acc #""])
      (if (>= (bytes-length acc) n)
          (subbytes acc 0 n)
          (loop (hmac SHA256 secret a) (bytes-append acc (hmac SHA256 secret (bytes-append a seed)))))))
  (define export (tls-binding-exporter (tls-established-binding (find-event tls-established? c-evs))))
  (define label #"EXPORTER-Channel-Binding")
  (check-equal? (export label #"" 32)
                (p-sha256 master (bytes-append label client-random server-random (bytes 0 0)) 32))
  (check-equal? (export label #f 32)
                (p-sha256 master (bytes-append label client-random server-random) 32))
  (check-equal? (export #"EXPORTER-test" #"ctx" 40)
                (p-sha256 master (bytes-append #"EXPORTER-test" client-random server-random (bytes 0 3) #"ctx") 40))
  ;; the procedure is called by the application, outside tls-step: bad
  ;; arguments are argument errors (exn:fail:contract), not a tls-failure
  ;; value. The context's length is a 2-byte field.
  (check-equal? (bytes-length (export label (make-bytes 65535 1) 32)) 32)
  (check-exn exn:fail:contract? (lambda () (export label (make-bytes 65536 1) 32)))
  (check-exn exn:fail:contract? (lambda () (export label (make-bytes 70000 1) 32)))
  (check-exn exn:fail:contract? (lambda () (export 'label #f 32)))
  (check-exn exn:fail:contract? (lambda () (export label 'ctx 32)))
  (check-exn exn:fail:contract? (lambda () (export label #f -1))))

;; an ECDSA server certificate (the ECDSA suites)
(for ([suite (list #xC02B #xC023 #xC009)])
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-cfg suite)) (make-tls-server (server-cfg #:identity (cons ec-ders ec-key)))))
  (check-equal? (tls-peer-identity-peer-certs c-id) ec-ders)
  (check-equal? (tls-established-suite (find-event tls-established? c-evs)) suite))

;; ALPN
(let ()
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-cfg #xC02F #:alpn (list #"h2" #"http/1.1")))
               (make-tls-server (server-cfg #:alpn (list #"http/1.1" #"h2")))))
  (check-equal? (tls-established-alpn (find-event tls-established? c-evs)) #"http/1.1"))

;; client certificate, required
(let ()
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-cfg #xC02F #:identity (cons client-ders client-key)))
               (make-tls-server (server-cfg #:client-cert 'require))))
  (check-equal? (tls-peer-identity-peer-certs s-id) client-ders)
  (check-equal? (tls-established-peer-certs (find-event tls-established? s-evs)) client-ders))
(let ()
  ;; required but absent: the client is accepted, sends an empty Certificate,
  ;; and the server fails with handshake_failure
  (define-values (c1 s1 c-evs1 s-evs1) (run (make-tls-client (client-cfg #xC02F)) (make-tls-server (server-cfg #:client-cert (quote require)))))
  (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
  (define-values (c3 s3 c-evs3 s-evs3) (run c2 s1 #:s-in c-out))
  (check-equal? (map tls-fatal-alert (filter tls-fatal? s-evs3)) (list ALERT-HANDSHAKE-FAILURE)))

;; tickets and resumption; tls-unique on resumption is the server Finished (D3)
(let ()
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-cfg #xC030)) (make-tls-server (server-cfg #:ticket-key ticket-key))))
  (define nst (find-event tls-session-ticket? c-evs))
  (check-true (tls-session-ticket? nst))
  (define session (tls-session-ticket-session nst))
  (check-equal? (tls-session12-suite session) #xC030)
  (check-equal? (tls-session12-peer-certs session) server-ders)
  (define full-unique (tls-binding-tls-unique (tls-established-binding (find-event tls-established? c-evs))))
  ;; resume
  (define-values (c2 s2 c-id2 s-id2 c-evs2 s-evs2)
    (handshake (make-tls-client (client-cfg #xC030 #:session session)) (make-tls-server (server-cfg #:ticket-key ticket-key))))
  (check-true (tls-peer-identity-resumed? c-id2))
  (check-true (tls-peer-identity-resumed? s-id2))
  (check-true (tls-established-resumed? (find-event tls-established? c-evs2)))
  (check-equal? (tls-peer-identity-peer-certs c-id2) server-ders)
  (check-equal? (tls-peer-identity-peer-certs s-id2) '())
  (define resume-unique (tls-binding-tls-unique (tls-established-binding (find-event tls-established? c-evs2))))
  ;; the exporter of the resumed connection: the same on both sides, and
  ;; not the first connection's (new randoms)
  (let ([export0 (tls-binding-exporter (tls-established-binding (find-event tls-established? c-evs)))]
        [c-export (tls-binding-exporter (tls-established-binding (find-event tls-established? c-evs2)))]
        [s-export (tls-binding-exporter (tls-established-binding (find-event tls-established? s-evs2)))])
    (check-equal? (c-export #"EXPORTER-Channel-Binding" #"" 32) (s-export #"EXPORTER-Channel-Binding" #"" 32))
    (check-not-equal? (c-export #"EXPORTER-Channel-Binding" #"" 32) (export0 #"EXPORTER-Channel-Binding" #"" 32)))
  (check-equal? resume-unique (tls-binding-tls-unique (tls-established-binding (find-event tls-established? s-evs2))))
  (check-not-equal? resume-unique full-unique)
  ;; a ticket issued under another server name, or under a name when the
  ;; ClientHello has none, falls back to a full handshake (RFC 6066 section 3)
  (for ([name (in-list (list "other" #f))])
    (define-values (c s c-id s-id c-evs s-evs)
      (handshake (make-tls-client (make-tls-config #:versions '(tls12) #:server-name name #:suites12 (list #xC030)
                                                   #:session (struct-copy tls-session12 session [server-name name])))
                 (make-tls-server (server-cfg #:ticket-key ticket-key))))
    (check-false (tls-peer-identity-resumed? c-id))
    (check-false (tls-peer-identity-resumed? s-id))
    (check-equal? (tls-peer-identity-peer-certs c-id) server-ders))
  ;; the expired ticket falls back to a full handshake
  (define later (make-tls-config))   ; placeholder
  (define-values (c3 s3 c-id3 s-id3 c-evs3 s-evs3)
    (handshake (make-tls-client (client-cfg #xC030 #:session session))
               (make-tls-server (server-cfg #:ticket-key ticket-key #:now (lambda () (+ (current-inexact-milliseconds) (* 1000 8000)))))))
  (check-false (tls-established-resumed? (find-event tls-established? c-evs3))))

;; the server rejects; the client rejects
(let ()
  (define-values (c1 s1 c-evs1 s-evs1) (run (make-tls-client (client-cfg #xC02F)) (make-tls-server (server-cfg))))
  (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
  (define-values (c3 s3 c-evs3 s-evs3) (run c2 s1 #:s-in c-out))
  (define-values (s4 s-out s-evs4) (tls-step s3 (tls-input-decide (tls-reject ALERT-ACCESS-DENIED "no"))))
  (check-equal? (map tls-fatal-alert (filter tls-fatal? s-evs4)) (list ALERT-ACCESS-DENIED))
  (define-values (c5 c-out5 c-evs5) (feed c3 s-out))
  (check-equal? (filter tls-fatal? c-evs5) (list (tls-fatal ALERT-ACCESS-DENIED "received access_denied" #f))))
(let ()
  (define-values (c1 s1 c-evs1 s-evs1) (run (make-tls-client (client-cfg #xC02F)) (make-tls-server (server-cfg))))
  (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-reject ALERT-UNKNOWN-CA "x"))))
  (define-values (s2 s-out s-evs2) (feed s1 c-out))
  (check-equal? (map tls-fatal-alert (filter tls-fatal? s-evs2)) (list ALERT-UNKNOWN-CA)))

;; a client that offers both versions and holds a TLS 1.2 session (from an
;; earlier connection to a 1.2 server) offers it as a ticket, not as a PSK,
;; and resumes against the 1.2 server
(let ()
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (make-tls-config #:versions '(tls13 tls12) #:server-name "localhost"))
               (make-tls-server (server-cfg #:ticket-key ticket-key))))
  (define sess (tls-session-ticket-session (find-event tls-session-ticket? c-evs)))
  (check-true (tls-session12? sess))
  (define-values (c2 s2 c-id2 s-id2 c-evs2 s-evs2)
    (handshake (make-tls-client (make-tls-config #:versions '(tls13 tls12) #:server-name "localhost" #:session sess))
               (make-tls-server (server-cfg #:ticket-key ticket-key))))
  (check-true (tls-established-resumed? (find-event tls-established? c-evs2)))
  (check-true (tls-peer-identity-resumed? c-id2)))

;; ---------- a Finished must follow the peer's ChangeCipherSpec ----------
;; the peer's flight with the ChangeCipherSpec record removed and the Finished
;; re-sent in plaintext (built from the key log's master secret): both roles
;; refuse it with unexpected_message instead of opening with a plaintext read
;; direction
(let ()
  (define (records bs)
    (let loop ([i 0] [acc '()])
      (if (>= i (bytes-length bs)) (reverse acc)
          (let* ([len (+ (* 256 (bytes-ref bs (+ i 3))) (bytes-ref bs (+ i 4)))] [end (+ i 5 len)])
            (loop end (cons (cons (bytes-ref bs i) (subbytes bs (+ i 5) end)) acc))))))
  (define (rec type payload) (bytes-append (bytes type 3 3 (arithmetic-shift (bytes-length payload) -8) (bitwise-and (bytes-length payload) 255)) payload))
  (define (master-of evs)
    (define kl (find-event tls-keylog? evs))
    (define hx (caddr (regexp-split #rx" " (tls-keylog-line kl))))
    (apply bytes (for/list ([i (in-range 0 (string-length hx) 2)]) (string->number (substring hx i (+ i 2)) 16))))
  ;; server side
  (let ()
    (define c (make-tls-client (make-tls-config #:versions '(tls12) #:suites12 (list #xC02F) #:server-name "localhost" #:keylog? #t)))
    (define s (make-tls-server (server-cfg)))
    (define-values (c1 ch _0) (tls-start c))
    (define-values (s1 s-out _1) (feed s ch))
    (define-values (c2 _o2 _2) (feed c1 s-out))
    (define-values (c3 c-out c-evs3) (tls-step c2 (tls-input-decide (tls-accept #t))))
    (define master (master-of c-evs3))
    (define c-recs (records c-out))                         ; CKE, CCS, Finished
    (check-equal? (map car c-recs) '(22 20 22))
    (define transcript (bytes-append (cdr (car (records ch))) (apply bytes-append (map cdr (records s-out))) (cdr (car c-recs))))
    (define cfin (verify-data12 SHA256 master 'client (digest SHA256 transcript)))
    (define-values (s2 _o3 s-evs2) (feed s1 (bytes-append (rec CT-HANDSHAKE (cdr (car c-recs))) (rec CT-HANDSHAKE (encode-finished (finished cfin))))))
    (check-equal? (machine-phase s2) 'closed)
    (check-equal? (tls-fatal-alert (find-event tls-fatal? s-evs2)) ALERT-UNEXPECTED-MESSAGE))
  ;; client side
  (let ()
    (define c (make-tls-client (make-tls-config #:versions '(tls12) #:suites12 (list #xC02F) #:server-name "localhost" #:keylog? #t)))
    (define s (make-tls-server (server-cfg)))
    (define-values (c1 ch _0) (tls-start c))
    (define-values (s1 s-out _1) (feed s ch))
    (define-values (c2 _o2 _2) (feed c1 s-out))
    (define-values (c3 c-out c-evs3) (tls-step c2 (tls-input-decide (tls-accept #t))))
    (define master (master-of c-evs3))
    (define-values (s2 _o3 _3) (feed s1 c-out))
    (define-values (s3 s-fin-out _4) (tls-step s2 (tls-input-decide (tls-accept #t))))    ; CCS + encrypted Finished
    (check-equal? (map car (records s-fin-out)) '(20 22))
    (define transcript (bytes-append (cdr (car (records ch))) (apply bytes-append (map cdr (records s-out)))
                                     (apply bytes-append (map cdr (filter (lambda (r) (= (car r) 22)) (records c-out))))))
    (define sfin (verify-data12 SHA256 master 'server (digest SHA256 transcript)))
    (define-values (c4 _o5 c-evs4) (feed c3 (rec CT-HANDSHAKE (encode-finished (finished sfin)))))
    (check-equal? (machine-phase c4) 'closed)
    (check-equal? (tls-fatal-alert (find-event tls-fatal? c-evs4)) ALERT-UNEXPECTED-MESSAGE)))

;; ---------- each handshake message comes once, at its place ----------
;; What a machine keeps of a handshake before the peer is authenticated is
;; bounded only if no message can be repeated: a repeated message is refused
;; in every state, and so is a flight with a message left out.
(let ()
  (define (records bs)
    (let loop ([i 0] [acc '()])
      (if (>= i (bytes-length bs)) (reverse acc)
          (let* ([len (+ (* 256 (bytes-ref bs (+ i 3))) (bytes-ref bs (+ i 4)))] [end (+ i 5 len)])
            (loop end (cons (subbytes bs i end) acc))))))
  (define (rec raw) (bytes-append (bytes CT-HANDSHAKE 3 3 (quotient (bytes-length raw) 256) (remainder (bytes-length raw) 256)) raw))
  (define (message-type r) (bytes-ref r 5))
  (define (transcript-size m) (bytes-length (transcript-data (machine-transcript m))))
  ;; feed the records, accepting any identity on the way -> machine, alerts
  (define (feed* m recs)
    (for/fold ([m m] [alerts '()]) ([r (in-list recs)])
      (define-values (m1 _o1 evs1) (feed m r))
      (define-values (m2 _o2 evs2)
        (if (eq? (machine-phase m1) 'awaiting-decision)
            (tls-step m1 (tls-input-decide (tls-accept #t)))
            (values m1 #"" '())))
      (values m2 (append alerts (map tls-fatal-alert (filter tls-fatal? (append evs1 evs2)))))))
  (define (check-refused m recs what)
    (define-values (m* alerts) (feed* m recs))
    (check-equal? (list (machine-phase m*) alerts) (list 'closed (list ALERT-UNEXPECTED-MESSAGE)) what))
  (define (insert-after recs i r) (append (take recs (add1 i)) (list r) (drop recs (add1 i))))
  ;; `recs`: plaintext handshake records, all acceptable to `m`
  (define (check-repeats m recs who)
    (for ([r (in-list recs)] [i (in-naturals)])
      (define prefix (take recs (add1 i)))
      (define-values (m1 alerts) (feed* m prefix))
      (check-equal? alerts '() (format "~a: message ~a" who (message-type r)))
      (check-refused m (append prefix (list r)) (format "~a: message ~a repeated" who (message-type r)))))

  (define c0 (make-tls-client (client-cfg #xC02F #:identity (cons client-ders client-key))))
  (define s0 (make-tls-server (server-cfg #:client-cert 'request #:ticket-key ticket-key)))
  (define-values (c1 ch _e1) (tls-start c0))
  (define-values (s1 s-flight _e2) (feed s0 ch))
  (define s-recs (records s-flight))
  (check-equal? (map message-type s-recs)
                (list HS-SERVER-HELLO HS-CERTIFICATE HS-SERVER-KEY-EXCHANGE HS-CERTIFICATE-REQUEST HS-SERVER-HELLO-DONE))
  (check-repeats c1 s-recs "client")
  ;; the Certificate or the ServerKeyExchange left out, or the two exchanged
  (check-refused c1 (remove (list-ref s-recs 1) s-recs) "no Certificate")
  (check-refused c1 (remove (list-ref s-recs 2) s-recs) "no ServerKeyExchange")
  (check-refused c1 (list (list-ref s-recs 0) (list-ref s-recs 2) (list-ref s-recs 1)) "ServerKeyExchange before Certificate")
  ;; a HelloRequest anywhere in the flight is ignored and not kept
  (define-values (c2 c-flight _e3)
    (let*-values ([(m _o _e) (feed c1 s-flight)]) (tls-step m (tls-input-decide (tls-accept #t)))))
  (for ([i (in-range 4)])
    (define hello-request (rec (encode-hello-request)))
    (define-values (m _o _e) (feed c1 (apply bytes-append (insert-after s-recs i hello-request))))
    (check-equal? (machine-phase m) 'awaiting-decision (format "HelloRequest after message ~a" i))
    (define-values (m* _o* _e*) (feed c1 (apply bytes-append s-recs)))
    (check-equal? (transcript-size m) (transcript-size m*)))

  ;; the client's flight
  (define c-recs (records c-flight))
  (define c-plain (take c-recs 3))
  (check-equal? (map message-type c-plain) (list HS-CERTIFICATE HS-CLIENT-KEY-EXCHANGE HS-CERTIFICATE-VERIFY))
  (check-repeats s1 c-plain "server")
  (check-refused s1 (list (car c-plain) (caddr c-plain)) "no ClientKeyExchange")
  ;; a client that sends no Certificate at all is taken to have none
  (let-values ([(m alerts) (feed* s1 (list (cadr c-plain)))])
    (check-equal? (list (machine-state m) alerts) '(wait-client-finished ())))
  ;; a Certificate that was not requested
  (let*-values ([(m _o _e) (feed (make-tls-server (server-cfg)) ch)])
    (check-refused m (list (car c-plain)) "Certificate not requested"))

  ;; NewSessionTicket, in a full handshake
  (define-values (s3 _o4 _e4) (feed s1 c-flight))
  (define-values (s4 s-last _e5) (tls-step s3 (tls-input-decide (tls-accept #t))))
  (define ticket-rec (car (records s-last)))
  (check-equal? (message-type ticket-rec) HS-NEW-SESSION-TICKET)
  (check-repeats c2 (list ticket-rec) "client, full handshake")
  (define-values (c3 _o6 c-evs3) (feed c2 s-last))
  (check-equal? (machine-phase c3) 'open)
  (define session (tls-session-ticket-session (find-event tls-session-ticket? c-evs3)))
  ;; and in a resumption, where it comes before anything that shows that the
  ;; server knows the session
  (let*-values ([(c ch _e) (tls-start (make-tls-client (client-cfg #xC02F #:session session)))]
                [(s flight _e2) (feed (make-tls-server (server-cfg #:ticket-key ticket-key)) ch)]
                [(c1 _o _e3) (feed c (car (records flight)))])
    (check-equal? (machine-state c1) 'wait-server-finished-resume)
    (check-repeats c1 (list ticket-rec) "client, resumption")))

;; ---------- CertificateStatus (RFC 6066 section 8) ----------
;; allowed once, between Certificate and ServerKeyExchange, when the client
;; asked for the certificate's status and the server took it up in its
;; ServerHello; the response is part of the peer's identity
(let ()
  (define (records bs)
    (let loop ([i 0] [acc '()])
      (if (>= i (bytes-length bs)) (reverse acc)
          (let* ([len (+ (* 256 (bytes-ref bs (+ i 3))) (bytes-ref bs (+ i 4)))] [end (+ i 5 len)])
            (loop end (cons (subbytes bs i end) acc))))))
  (define (rec raw) (bytes-append (bytes CT-HANDSHAKE 3 3 (quotient (bytes-length raw) 256) (remainder (bytes-length raw) 256)) raw))
  (define status (rec (encode-certificate-status (certificate-status #"response"))))
  ;; the client's answer to the server's flight, with `extra` (a list of
  ;; records) after the message at position `at`: the stapled response of the
  ;; identity handed out, or the alert
  (define (outcome #:ask? ask? #:take-up? take-up? #:extra extra #:at [at 1])
    (define-values (c1 ch _e1)
      (tls-start (make-tls-client (make-tls-config #:versions '(tls12) #:suites12 (list #xC02F) #:server-name "localhost" #:ocsp-request? ask?))))
    (define-values (s1 flight _e2) (feed (make-tls-server (server-cfg)) ch))
    (define recs (records flight))
    (define sh (decode-server-hello (handshake-body (subbytes (car recs) 5))))
    (define hello
      (if take-up?
          (rec (encode-server-hello (struct-copy server-hello sh
                                                 [extensions (append (server-hello-extensions sh) (list (make-ext-empty EXT-STATUS-REQUEST)))])))
          (car recs)))
    (define-values (before after) (split-at (cons hello (cdr recs)) (add1 at)))
    (define-values (c2 _o evs) (feed c1 (apply bytes-append (append before extra after))))
    (cond
      [(find-event tls-peer-identity? evs) => tls-peer-identity-ocsp-staple]
      [else (map tls-fatal-alert (filter tls-fatal? evs))]))
  (define refused (list ALERT-UNEXPECTED-MESSAGE))
  (check-equal? (outcome #:ask? #t #:take-up? #t #:extra (list status)) #"response")
  (check-equal? (outcome #:ask? #t #:take-up? #t #:extra '()) #f "the server may leave it out")
  (check-equal? (outcome #:ask? #t #:take-up? #f #:extra '()) #f)
  (check-equal? (outcome #:ask? #t #:take-up? #f #:extra (list status)) refused "the ServerHello did not say so")
  (check-equal? (outcome #:ask? #f #:take-up? #f #:extra (list status)) refused)
  (check-equal? (outcome #:ask? #f #:take-up? #t #:extra (list status)) refused "not asked for")
  (check-equal? (outcome #:ask? #t #:take-up? #t #:extra (list status status)) refused "twice")
  (check-equal? (outcome #:ask? #t #:take-up? #t #:extra (list status) #:at 0) refused "before Certificate")
  (check-equal? (outcome #:ask? #t #:take-up? #t #:extra (list status) #:at 2) refused "after ServerKeyExchange"))

;; the server staples its configured response for a client that asks, and
;; only then; machine to machine, the client gets it in the peer identity
(let ()
  (define (staple-seen #:ask? ask? #:staple staple)
    (define-values (c s c-id s-id c-evs s-evs)
      (handshake (make-tls-client (make-tls-config #:versions '(tls12) #:suites12 (list #xC02F) #:server-name "localhost"
                                                   #:ocsp-request? ask?))
                 (make-tls-server (make-tls-config #:versions '(tls12) #:identity (cons server-ders server-key)
                                                   #:ocsp-staple staple))))
    (tls-peer-identity-ocsp-staple c-id))
  (check-equal? (staple-seen #:ask? #t #:staple #"response") #"response")
  (check-equal? (staple-seen #:ask? #f #:staple #"response") #f)
  (check-equal? (staple-seen #:ask? #t #:staple #f) #f))

;; a ticket from a session without the extended master secret is not resumed
;; (RFC 7627 §5.3): the server runs a full handshake for it
(let ()
  (define-values (c s c-id s-id c-evs s-evs)
    (handshake (make-tls-client (client-cfg #xC02F)) (make-tls-server (server-cfg #:ticket-key ticket-key))))
  (define sess (tls-session-ticket-session (find-event tls-session-ticket? c-evs)))
  (check-true (tls-session12-ems? sess))
  ;; the same session's ticket, re-sealed with the EMS flag cleared, as a
  ;; session established without EMS would carry it
  (define t (open-ticket12 ticket-key (tls-session12-ticket sess)))
  (define no-ems (seal-ticket12 ticket-key (make-bytes 12 5) (struct-copy ticket12 t [ems? #f])))
  (define sess* (struct-copy tls-session12 sess [ticket no-ems] [ems? #f]))
  (define-values (c2 s2 c-id2 s-id2 c-evs2 s-evs2)
    (handshake (make-tls-client (client-cfg #xC02F #:session sess*)) (make-tls-server (server-cfg #:ticket-key ticket-key))))
  (check-false (tls-peer-identity-resumed? c-id2))
  (check-false (tls-established-resumed? (find-event tls-established? c-evs2)))
  ;; the genuine EMS ticket still resumes
  (define-values (c3 s3 c-id3 s-id3 c-evs3 s-evs3)
    (handshake (make-tls-client (client-cfg #xC02F #:session sess)) (make-tls-server (server-cfg #:ticket-key ticket-key))))
  (check-true (tls-peer-identity-resumed? c-id3)))

;; ---------- renegotiation (RFC 5746) in memory ----------
;; the server asks an open connection's client for its certificate: a
;; HelloRequest, a full handshake under the current keys (new transcript,
;; renegotiation_info with both previous Finished), a 'renegotiation
;; peer-identity on each side, application data interleaved and preserved
(let ()
  (define (reneg-handshake c s #:require? [require? #f] #:s-in [s-in #""] #:accept-client [cd (tls-accept #t)])
    ;; the server sends HelloRequest; the client answers with a ClientHello
    (define-values (s1 s-out s-evs1) (tls-step s (tls-input-request-client-auth require?)))
    (check-equal? (machine-phase s1) 'open)
    (check-equal? (machine-state s1) 'reneg-wait-client-hello)
    (define-values (c1 s2 c-evs1 s-evs2) (run c s1 #:c-in s-out #:s-in s-in))
    (check-equal? (machine-phase c1) (quote awaiting-decision) (format "client at ~a: ~a / ~a" (machine-state c1) (filter tls-fatal? c-evs1) (filter tls-fatal? s-evs2)))
    (define c-id (find-event tls-peer-identity? c-evs1))
    (check-equal? (tls-peer-identity-when c-id) 'renegotiation)
    (check-equal? (tls-peer-identity-peer-certs c-id) server-ders)
    (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
    (define-values (c3 s3 c-evs3 s-evs3) (run c2 s2 #:s-in c-out))
    (check-equal? (machine-phase s3) 'awaiting-decision (format "server at ~a" (machine-state s3)))
    (define s-id (find-event tls-peer-identity? s-evs3))
    (check-equal? (tls-peer-identity-when s-id) 'renegotiation)
    (define-values (s4 s-out4 s-evs4) (tls-step s3 (tls-input-decide cd)))
    (define-values (c5 s5 c-evs5 s-evs5) (run c3 s4 #:c-in s-out4))
    (values c5 s5 c-id s-id (append c-evs1 c-evs2 c-evs3 c-evs5) (append s-evs1 s-evs2 s-evs3 s-evs4 s-evs5)))

  ;; a client with a certificate, requested during renegotiation
  (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
    (handshake (make-tls-client (client-cfg #xC02F #:identity (cons client-ders client-key)))
               (make-tls-server (server-cfg #:ticket-key ticket-key))))
  (check-equal? (tls-peer-identity-peer-certs s-id0) '())
  (define est0 (find-event tls-established? c-evs0))
  ;; application data the client sent before the HelloRequest reached it
  ;; arrives at the server, under the old keys, with the renegotiation ClientHello
  (define-values (c0 c-app-out _c0) (tls-step c (tls-input-send #"in flight")))
  (define-values (c* s* c-id s-id c-evs s-evs) (reneg-handshake c0 s #:require? #t #:s-in c-app-out))
  (check-equal? (app-bytes s-evs) #"in flight")
  (check-equal? (machine-phase c*) 'open)
  (check-equal? (machine-phase s*) 'open)
  (check-equal? (tls-peer-identity-peer-certs s-id) client-ders)
  (define c-est (find-event tls-established? c-evs))
  (define s-est (find-event tls-established? s-evs))
  (check-true (tls-established? c-est))
  (check-equal? (tls-established-peer-certs s-est) client-ders)
  (check-true (tls-established-verified? s-est))
  ;; new keys, new tls-unique, the same on both sides
  (check-equal? (tls-binding-tls-unique (tls-established-binding c-est)) (tls-binding-tls-unique (tls-established-binding s-est)))
  (check-not-equal? (tls-binding-tls-unique (tls-established-binding c-est)) (tls-binding-tls-unique (tls-established-binding est0)))
  ;; and a new exporter value
  (let ([export0 (tls-binding-exporter (tls-established-binding est0))]
        [c-export (tls-binding-exporter (tls-established-binding c-est))]
        [s-export (tls-binding-exporter (tls-established-binding s-est))])
    (check-equal? (c-export #"EXPORTER-Channel-Binding" #"" 32) (s-export #"EXPORTER-Channel-Binding" #"" 32))
    (check-not-equal? (c-export #"EXPORTER-Channel-Binding" #"" 32) (export0 #"EXPORTER-Channel-Binding" #"" 32)))
  ;; traffic after the renegotiation, both ways
  (let*-values ([(c1 c-out _) (tls-step c* (tls-input-send #"after reneg"))]
                [(s1 s-out s-evs) (tls-step s* (tls-input-bytes c-out))])
    (check-equal? (app-bytes s-evs) #"after reneg")
    (let*-values ([(s2 s-out _) (tls-step s1 (tls-input-send #"server after"))]
                  [(c2 c-out c-evs) (tls-step c1 (tls-input-bytes s-out))])
      (check-equal? (app-bytes c-evs) #"server after")))

  ;; a stapled response comes with the first handshake only: the client takes
  ;; none in a renegotiation
  (let ()
    (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
      (handshake (make-tls-client (make-tls-config #:versions '(tls12) #:server-name "localhost" #:suites12 (list #xC02F)
                                                   #:identity (cons client-ders client-key) #:ocsp-request? #t))
                 (make-tls-server (make-tls-config #:versions '(tls12) #:identity (cons server-ders server-key)
                                                   #:ocsp-staple #"response"))))
    (check-equal? (tls-peer-identity-ocsp-staple c-id0) #"response")
    (define-values (c* s* c-id s-id c-evs s-evs) (reneg-handshake c s #:require? #t))
    (check-equal? (machine-phase c*) 'open)
    (check-equal? (machine-phase s*) 'open)
    (check-false (tls-peer-identity-ocsp-staple c-id)))

  ;; application data sent by the server while waiting for the ClientHello,
  ;; and by the client while the renegotiation handshake runs, arrives
  (let ()
    (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
      (handshake (make-tls-client (client-cfg #xC02B #:identity (cons client-ders client-key)))
                 (make-tls-server (server-cfg #:identity (cons ec-ders ec-key)))))
    (define-values (s1 hr-out _s1) (tls-step s (tls-input-request-client-auth #f)))
    (define-values (s2 s-app-out _s2) (tls-step s1 (tls-input-send #"while waiting")))
    ;; the client gets the HelloRequest and the app data in one chunk, answers
    ;; with a ClientHello, and then sends app data mid-handshake (queued until open)
    (define-values (c1 ch-out c-evs1) (tls-step c (tls-input-bytes (bytes-append hr-out s-app-out))))
    (check-equal? (app-bytes c-evs1) #"while waiting")
    (check-equal? (machine-phase c1) 'handshake)
    (define-values (c2 c-out2 _c2) (tls-step c1 (tls-input-send #"mid-handshake")))
    (check-equal? c-out2 #"")                               ; queued
    (define-values (s3 s-out3 s-evs3) (tls-step s2 (tls-input-bytes ch-out)))
    (define-values (c3 s4 c-evs3 s-evs4) (run c2 s3 #:c-in s-out3))
    (check-equal? (machine-phase c3) 'awaiting-decision)
    (define-values (c4 c-out4 _c4) (tls-step c3 (tls-input-decide (tls-accept #t))))
    (define-values (c5 s5 c-evs5 s-evs5) (run c4 s4 #:s-in c-out4))
    (check-equal? (machine-phase s5) 'awaiting-decision)
    (define-values (s6 s-out6 s-evs6) (tls-step s5 (tls-input-decide (tls-accept #f))))
    (define-values (c7 s7 c-evs7 s-evs7) (run c5 s6 #:c-in s-out6))
    (check-equal? (machine-phase c7) 'open)
    (check-equal? (machine-phase s7) 'open)
    ;; the queued client data went out once the connection re-opened
    (check-equal? (app-bytes (append s-evs4 s-evs5 s-evs6 s-evs7)) #"mid-handshake")
    (check-false (tls-established-verified? (find-event tls-established? (append s-evs6 s-evs7)))))

  ;; a required certificate the client does not have: the renegotiation fails
  (let ()
    (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
      (handshake (make-tls-client (client-cfg #xC030)) (make-tls-server (server-cfg))))
    (define-values (s1 s-out _s1) (tls-step s (tls-input-request-client-auth #t)))
    (define-values (c1 s2 c-evs1 s-evs2) (run c s1 #:c-in s-out))
    (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
    (define-values (c3 s3 c-evs3 s-evs3) (run c2 s2 #:s-in c-out))
    (check-equal? (machine-phase s3) 'closed)
    (define f (find-event tls-fatal? s-evs3))
    (check-equal? (tls-fatal-alert f) ALERT-HANDSHAKE-FAILURE)
    (check-equal? (machine-phase c3) 'closed))

  ;; the client signs for a limited number of renegotiations on one
  ;; connection; those without a certificate are not counted, and the
  ;; handshake that opened the connection is not either
  (let ()
    (define (answers limit identity n #:client-cert [client-cert #f])
      (define signatures 0)
      (define real-sign (tls-config-sign (make-tls-config)))
      (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
        (handshake (make-tls-client (make-tls-config #:versions '(tls12) #:server-name "localhost" #:identity identity
                                                     #:client-auth-limit limit
                                                     #:sign (lambda args (set! signatures (add1 signatures)) (apply real-sign args))))
                   (make-tls-server (server-cfg #:client-cert client-cert))))
      (define opening signatures)
      (check-equal? opening (if client-cert 1 0))
      (let loop ([c c] [s s] [i 0])
        (define (done evs) (list i (- signatures opening) (map tls-fatal-alert (filter tls-fatal? evs))))
        (cond
          [(= i n) (done '())]
          [else
           (define-values (s1 s-out _1) (tls-step s (tls-input-request-client-auth #f)))
           (define-values (c1 s2 c-evs1 s-evs1) (run c s1 #:c-in s-out))
           (cond
             [(eq? (machine-phase c1) 'closed)
              ;; refused before the chain is handed out for a decision
              (check-false (find-event tls-peer-identity? c-evs1))
              (done (append c-evs1 s-evs1))]
             [else
              (define-values (c2 c-out _2) (tls-step c1 (tls-input-decide (tls-accept #t))))
              (define-values (c3 s3 _3 s-evs3) (run c2 s2 #:s-in c-out))
              (check-equal? (tls-peer-identity-peer-certs (find-event tls-peer-identity? s-evs3))
                            (if identity (car identity) '()))
              (define-values (s4 s-out4 _4) (tls-step s3 (tls-input-decide (tls-accept #t))))
              (define-values (c5 s5 _5 _6) (run c3 s4 #:c-in s-out4))
              (loop c5 s5 (add1 i))])])))
    (define identity (cons client-ders client-key))
    (define refused (list ALERT-UNEXPECTED-MESSAGE ALERT-UNEXPECTED-MESSAGE))
    (check-equal? (answers 3 identity 5) (list 3 3 refused))
    (check-equal? (answers 3 identity 5 #:client-cert 'require) (list 3 3 refused))
    (check-equal? (answers 0 identity 5) (list 0 0 refused))
    (check-equal? (answers +inf.0 identity 5) (list 5 5 '()))
    (check-equal? (answers 0 #f 5) (list 5 0 '())))

  ;; a second request while one is in progress is a usage error; a request
  ;; on a client machine too
  (let ()
    (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
      (handshake (make-tls-client (client-cfg #xC02F)) (make-tls-server (server-cfg))))
    (define-values (s1 s-out _s1) (tls-step s (tls-input-request-client-auth #f)))
    (check-exn exn:fail:contract? (lambda () (tls-step s1 (tls-input-request-client-auth #f))))
    (check-exn exn:fail:contract? (lambda () (tls-step c (tls-input-request-client-auth #f)))))

  ;; the server's renegotiation flights, decrypted by the client, carry
  ;; renegotiation_info = client_verify_data || server_verify_data of the
  ;; first handshake, and the client's ClientHello carries client_verify_data:
  ;; a client whose record of those values is wrong cannot renegotiate
  (let ()
    (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
      (handshake (make-tls-client (client-cfg #xC02F)) (make-tls-server (server-cfg))))
    ;; corrupt the client's remembered client_verify_data
    (define conn (machine-conn c))
    (define bad-c (struct-copy machine c [conn (struct-copy conn12 conn [cvd (make-bytes 12 0)])]))
    (define-values (s1 s-out _s1) (tls-step s (tls-input-request-client-auth #f)))
    (define-values (c1 s2 c-evs1 s-evs2) (run bad-c s1 #:c-in s-out))
    (check-equal? (machine-phase s2) 'closed)
    (check-equal? (tls-fatal-alert (find-event tls-fatal? s-evs2)) ALERT-HANDSHAKE-FAILURE)
    ;; corrupt the client's remembered server_verify_data: the ServerHello is rejected
    (define bad-c2 (struct-copy machine c [conn (struct-copy conn12 conn [svd (make-bytes 12 0)])]))
    (define-values (s3 s-out3 _s3) (tls-step s (tls-input-request-client-auth #f)))
    (define-values (c4 s4 c-evs4 s-evs4) (run bad-c2 s3 #:c-in s-out3))
    (check-equal? (machine-phase c4) 'closed)
    (check-equal? (tls-fatal-alert (find-event tls-fatal? c-evs4)) ALERT-HANDSHAKE-FAILURE))

  ;; the peer's new epoch starts at its ChangeCipherSpec: application data
  ;; under the new keys before the Finished is rejected (RFC 5246 §7.4.9),
  ;; on both sides
  (let ()
    (define (records bs)
      (let loop ([i 0] [acc '()])
        (if (>= i (bytes-length bs)) (reverse acc)
            (let* ([len (+ (* 256 (bytes-ref bs (+ i 3))) (bytes-ref bs (+ i 4)))] [end (+ i 5 len)])
              (loop end (cons (subbytes bs i end) acc))))))
    (define (seal-as m type payload seq)
      (define-values (bs _) (writer-seal (struct-copy writer (machine-writer m) [seq seq]) type payload))
      bs)
    ;; server side: the client's flight minus its Finished, then app data under the client's new keys
    (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
      (handshake (make-tls-client (client-cfg #xC02F #:identity (cons client-ders client-key))) (make-tls-server (server-cfg))))
    (define-values (s1 hr _1) (tls-step s (tls-input-request-client-auth #t)))
    (define-values (c1 s2 c-evs1 s-evs2) (run c s1 #:c-in hr))
    (define-values (c2 c-out c-evs2) (tls-step c1 (tls-input-decide (tls-accept #t))))
    (define recs (records c-out))
    (check-equal? (map (lambda (r) (bytes-ref r 0)) recs) '(22 22 22 20 22))
    (define-values (s3 _o3 s-evs3) (feed s2 (apply bytes-append (reverse (cdr (reverse recs))))))
    (check-equal? (machine-state s3) 'wait-client-finished)
    (define-values (s4 _o4 s-evs4) (feed s3 (seal-as c2 CT-APPLICATION-DATA #"early" 0)))
    (check-equal? (machine-phase s4) 'closed)
    (check-equal? (map tls-fatal-alert (filter tls-fatal? s-evs4)) (list ALERT-UNEXPECTED-MESSAGE))
    (check-false (ormap tls-app-data? s-evs4))
    ;; client side: the server's CCS, then app data under the server's new keys before its Finished
    (define-values (s5 _o5 s-evs5) (feed s2 c-out))
    (check-equal? (machine-phase s5) 'awaiting-decision)
    (define-values (s6 s-out6 s-evs6) (tls-step s5 (tls-input-decide (tls-accept #t))))
    (define srecs (records s-out6))
    (check-equal? (map (lambda (r) (bytes-ref r 0)) srecs) '(20 22))
    (define-values (c3 _o7 c-evs3) (feed c2 (car srecs)))
    (check-equal? (machine-state c3) 'wait-server-finished)
    (define-values (c4 _o8 c-evs4) (feed c3 (seal-as s6 CT-APPLICATION-DATA #"early" 0)))
    (check-equal? (machine-phase c4) 'closed)
    (check-false (ormap tls-app-data? c-evs4))
    ;; a HelloRequest while the client waits for the server Finished is ignored
    (define-values (c5 _o9 c-evs5) (feed c2 (bytes-append (car srecs) (seal-as s6 CT-HANDSHAKE (encode-hello-request) 0))))
    (check-equal? (machine-state c5) 'wait-server-finished)
    ;; a stray plaintext ChangeCipherSpec in a TLS 1.2 handshake is fatal
    (define-values (c6 _o10 c-evs6) (feed c2 (bytes-append (bytes CT-CHANGE-CIPHER-SPEC 3 3 0 1) CCS-BODY)))
    (check-equal? (machine-phase c6) 'closed))

  ;; after our close_notify no renegotiation starts: a request raises, a
  ;; HelloRequest is ignored
  (let ()
    (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
      (handshake (make-tls-client (client-cfg #xC02F)) (make-tls-server (server-cfg))))
    (define-values (s1 _o1 _e1) (tls-step s (tls-input-close)))
    (check-exn exn:fail:contract? (lambda () (tls-step s1 (tls-input-request-client-auth #f))))
    (define-values (s2 hr _e2) (tls-step s (tls-input-request-client-auth #f)))
    (define-values (c1 _o2 _e3) (tls-step c (tls-input-close)))
    (define-values (c2 c-out c-evs2) (feed c1 hr))
    (check-equal? c-out #"")
    (check-equal? (machine-state c2) 'open))

  ;; a client that did not negotiate secure renegotiation: the request is
  ;; declined without touching the connection
  (let ()
    (define-values (c s c-id0 s-id0 c-evs0 s-evs0)
      (handshake (make-tls-client (client-cfg #xC02F)) (make-tls-server (server-cfg))))
    (define insecure-s (struct-copy machine s [conn (struct-copy conn12 (machine-conn s) [secure-reneg? #f])]))
    (define-values (s1 s-out s-evs1) (tls-step insecure-s (tls-input-request-client-auth #f)))
    (check-equal? s-out #"")
    (check-equal? (tls-renegotiation-declined-reason (find-event tls-renegotiation-declined? s-evs1)) 'insecure-peer)
    (check-equal? (machine-state s1) 'open)
    ;; a client that declines with the no_renegotiation warning
    (define declining-c (struct-copy machine c [conn (struct-copy conn12 (machine-conn c) [secure-reneg? #f])]))
    (define-values (s2 s-out2 _s2) (tls-step s (tls-input-request-client-auth #f)))
    (define-values (c3 s3 c-evs3 s-evs3) (run declining-c s2 #:c-in s-out2))
    (check-equal? (machine-state c3) 'open)
    (check-equal? (machine-state s3) 'open)
    (check-equal? (tls-renegotiation-declined-reason (find-event tls-renegotiation-declined? s-evs3)) 'peer-declined)
    ;; traffic still flows
    (let*-values ([(c4 c-out _) (tls-step c3 (tls-input-send #"still here"))]
                  [(s4 s-out s-evs) (tls-step s3 (tls-input-bytes c-out))])
      (check-equal? (app-bytes s-evs) #"still here"))))
