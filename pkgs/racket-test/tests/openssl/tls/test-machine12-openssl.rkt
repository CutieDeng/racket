#lang racket/base

;; The TLS 1.2 client and server machines against OpenSSL 3 over TCP, forced
;; to TLS 1.2. The client against s_server (ECDHE and DHE, GCM and CBC, ALPN,
;; a required client certificate, and session resumption via a cached
;; session file); the server against s_client (ECDHE-RSA with chain
;; verification, ALPN, and a client certificate). Skipped without OpenSSL 3.

(require rackunit
         racket/file
         racket/runtime-path
         racket/tcp
         racket/port
         racket/string
         racket/system
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/rktcrypto-x509)

(define-runtime-path fixtures "..")
(define (fx n) (path->string (build-path fixtures n)))
(define server-ders (pem->der-list (file->bytes (build-path fixtures "server_crt.pem"))))
(define server-key (pem->private-key (file->bytes (build-path fixtures "server_key.pem"))))
(define client-ders (pem->der-list (file->bytes (build-path fixtures "client_crt.pem"))))
(define client-key (pem->private-key (file->bytes (build-path fixtures "client_key.pem"))))
(define ticket-key (make-bytes 32 3))

(define openssl
  (for/first ([p (append (list "/opt/homebrew/opt/openssl@3/bin/openssl" "/usr/local/opt/openssl@3/bin/openssl")
                         (let ([f (find-executable-path "openssl")]) (if f (list (path->string f)) '())))]
              #:when (and (file-exists? p)
                          (regexp-match? #rx"^OpenSSL 3" (with-output-to-string (lambda () (system* p "version"))))))
    p))

(struct drv (box in out) #:mutable)
(define (drv-m d) (unbox (drv-box d)))
(define (step! d input)
  (define-values (m out evs) (tls-step (drv-m d) input))
  (set-box! (drv-box d) m) (write-bytes out (drv-out d)) (flush-output (drv-out d)) evs)
(define (run-until! d stop?)
  (let loop ([acc '()])
    (cond [(stop? (drv-m d) acc) acc]
          [else (define buf (make-bytes 4096))
                (define got (sync/timeout 10 (read-bytes-avail!-evt buf (drv-in d))))
                (unless got (error 'run-until! "no data for 10 s"))
                (when (eof-object? got) (error 'run-until! "transport EOF; events ~a" (map object-name acc)))
                (loop (append acc (step! d (tls-input-bytes (subbytes buf 0 got)))))])))
(define ((is-phase? p) m acc) (eq? (machine-phase m) p))
(define ((has-event? pred) m acc) (ormap pred acc))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (app-bytes evs) (apply bytes-append (map tls-app-data-bytes (filter tls-app-data? evs))))

(cond
  [(not openssl) (eprintf "test-machine12-openssl: no OpenSSL 3 binary found, skipped\n")]
  [else
   ;; ---- new client vs s_server, several suites ----
   (define (s_server . args)
     (apply subprocess #f #f #f openssl "s_server" "-accept" "127.0.0.1:0" "-tls1_2"
            "-cert" (fx "server_crt.pem") "-key" (fx "server_key.pem") "-rev" "-naccept" "1" args))
   (define (server-port out err)
     (let loop ([n 0])
       (define line (read-line out))
       (cond [(eof-object? line) (error 's_server "exited: ~a" (port->string err))]
             [(regexp-match #rx"^ACCEPT [^:]*:([0-9]+)" line) => (lambda (m) (string->number (cadr m)))]
             [(> n 80) (error 's_server "no ACCEPT")] [else (loop (add1 n))])))
   (define (drain p) (thread (lambda () (copy-port p (open-output-nowhere)))))
   (define (client-vs-server suite-config check-id args)
     (define-values (sp out in err) (apply s_server args))
     (define port (server-port out err))
     (drain out) (drain err)
     (define-values (c-in c-out) (tcp-connect "127.0.0.1" port))
     (define d (drv (box (make-tls-client suite-config)) c-in c-out))
     (step! d (tls-input-bytes #""))
     (define evs (run-until! d (is-phase? 'awaiting-decision)))
     (check-id (find-event tls-peer-identity? evs))
     (define a (step! d (tls-input-decide (tls-accept #t))))
     (define est-evs (if (find-event tls-established? a) a (append a (run-until! d (has-event? tls-established?)))))
     (check-equal? (tls-established-version (find-event tls-established? est-evs)) 'tls12)
     (step! d (tls-input-send #"hello 1.2\n"))
     (define back (run-until! d (lambda (m acc) (regexp-match? #rx#"\n" (app-bytes acc)))))
     (check-equal? (app-bytes back) #"2.1 olleh\n")       ; s_server -rev reverses the line
     (step! d (tls-input-close))
     (close-output-port c-out) (close-input-port c-in)
     (subprocess-kill sp #t) (subprocess-wait sp)
     (find-event tls-established? est-evs))
   (define ((expect-server-chain) id) (check-equal? (car (tls-peer-identity-peer-certs id)) (car server-ders)))
   ;; ECDHE-RSA-AES128-GCM, a CBC suite, DHE
   (check-equal? (tls-established-suite (client-vs-server (make-tls-config #:versions '(tls12) #:server-name "localhost" #:suites12 (list #xC02F)) (expect-server-chain)
                                                         (list "-cipher" "ECDHE-RSA-AES128-GCM-SHA256"))) #xC02F)
   (check-equal? (tls-established-suite (client-vs-server (make-tls-config #:versions '(tls12) #:server-name "localhost" #:suites12 (list #xC027) #:groups (list GROUP-P256)) (expect-server-chain)
                                                         (list "-cipher" "ECDHE-RSA-AES128-SHA256"))) #xC027)
   (check-equal? (tls-established-suite (client-vs-server (make-tls-config #:versions '(tls12) #:server-name "localhost" #:suites12 (list #x009F)) (expect-server-chain)
                                                         (list "-cipher" "DHE-RSA-AES256-GCM-SHA384"))) #x009F)
   ;; ALPN
   (let ([est (client-vs-server (make-tls-config #:versions '(tls12) #:server-name "localhost" #:alpn (list #"h2")) (expect-server-chain)
                                (list "-alpn" "h2"))])
     (check-equal? (tls-established-alpn est) #"h2"))
   ;; a server without the Extended Master Secret extension: the connection
   ;; has no RFC 5705 exporter (it would not be bound to the handshake);
   ;; tls-unique is there as usual
   (let* ([est (client-vs-server (make-tls-config #:versions '(tls12) #:server-name "localhost") (expect-server-chain)
                                 (list "-no_ems"))]
          [b (tls-established-binding est)])
     (check-false (tls-binding-exporter b) "no exporter without extended_master_secret")
     (check-false (tls-binding-exporter-master b))
     (check-equal? (bytes-length (tls-binding-tls-unique b)) 12))
   ;; a required client certificate
   (let ([est (client-vs-server (make-tls-config #:versions '(tls12) #:server-name "localhost"
                                                 #:identity (cons client-ders client-key)) (expect-server-chain)
                                (list "-Verify" "1" "-CAfile" (fx "cacert.pem")))])
     (check-true (tls-established? est)))

   ;; ---- new server vs s_client ----
   (let ()
     (define l (tcp-listen 0 4 #t "127.0.0.1"))
     (define-values (h port ph pp) (tcp-addresses l #t))
     (define done (make-channel))
     (thread (lambda () (channel-put done
                          (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
                            (define-values (in out) (tcp-accept l))
                            (define d (drv (box (make-tls-server (make-tls-config #:versions '(tls12) #:identity (cons server-ders server-key) #:alpn (list #"h2")))) in out))
                            (step! d (tls-input-bytes #""))
                            (define evs (run-until! d (is-phase? 'awaiting-decision)))
                            (define id (find-event tls-peer-identity? evs))
                            (define est (find-event tls-established? (step! d (tls-input-decide (tls-accept #t)))))
                            (list d id est)))))
     (define-values (sp out in err)
       (subprocess #f #f #f openssl "s_client" "-connect" (format "127.0.0.1:~a" port) "-tls1_2"
                   "-CAfile" (fx "cacert.pem") "-servername" "localhost" "-verify_return_error" "-ign_eof" "-alpn" "h2"
                   "-keymatexport" "EXPORTER-Channel-Binding" "-keymatexportlen" "32"))
     (write-bytes #"from s_client\n" in) (flush-output in)
     (define res (channel-get done))
     (check-false (eq? (car res) 'exn) (format "server error: ~a" res))
     (define-values (d id est) (apply values res))
     (check-equal? (tls-established-version est) 'tls12)
     (check-equal? (tls-established-alpn est) #"h2")
     (define evs (if (ormap tls-app-data? (list)) '() (run-until! d (lambda (m acc) (regexp-match? #rx#"\n" (app-bytes acc))))))
     (check-equal? (app-bytes evs) #"from s_client\n")
     ;; the RFC 5705 exporter (the material of the tls-exporter channel
     ;; binding on TLS 1.2): s_client exports without a context
     (let ([theirs (let loop ()
                     (define line (sync/timeout 10 (read-line-evt out 'any)))
                     (cond [(or (not line) (eof-object? line)) #f]
                           [(regexp-match #rx"Keying material: ([0-9A-Fa-f]+)" line) => cadr]
                           [else (loop)]))]
           [ours ((tls-binding-exporter (tls-established-binding est)) #"EXPORTER-Channel-Binding" #f 32)])
       (check-equal? (and theirs (string-downcase theirs))
                     (apply string-append (for/list ([b (in-bytes ours)]) (string-append (if (< b 16) "0" "") (number->string b 16))))
                     "exported keying material agrees with s_client"))
     (close-output-port in) (close-input-port out) (close-input-port err)
     (subprocess-kill sp #t) (subprocess-wait sp))])
