#lang racket/base

;; The TLS 1.3 server machine against the previous engine's client over
;; in-process pipes: the old client verifies our chain; ALPN; echo; its
;; ticket and resumption; a client certificate; post-handshake
;; authentication answered by the old client; KeyUpdate from the old
;; client; close_notify.

(require rackunit
         racket/file
         racket/runtime-path
         racket/port
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/rktcrypto-x509
         (only-in openssl/private/rktcrypto-tls13
                  tls13-connect tls-conn-read-bytes tls-conn-write-bytes tls-conn-close-notify
                  tls-conn-peer-certs tls-conn-verified tls-conn-alpn tls-conn-request-key-update))

(define-runtime-path fixtures "..")
(define (fixture n) (file->bytes (build-path fixtures n)))
(define ca-ders (pem->der-list (fixture "cacert.pem")))
(define server-ders (pem->der-list (fixture "server_crt.pem")))
(define server-key (pem->private-key (fixture "server_key.pem")))
(define client-ders (pem->der-list (fixture "client_crt.pem")))
(define client-key (pem->private-key (fixture "client_key.pem")))
(define ticket-key (make-bytes 32 5))

;; ---- the old client in a thread ----
(define base-opts
  (hash 'host "localhost" 'alpn (list #"h2") 'verify? #t 'verify-hostname? #f 'trust-anchors ca-ders 'tls12-only? #f))
;; `actions` : conn -> result, run after the handshake; -> (values server-in server-out result-channel)
(define (start-old-client actions [extra (hash)])
  (define-values (s-in c-out) (make-pipe))
  (define-values (c-in s-out) (make-pipe))
  (define result (make-channel))
  (define opts (for/fold ([h base-opts]) ([(k v) (in-hash extra)]) (hash-set h k v)))
  (thread
   (lambda ()
     (channel-put result
                  (with-handlers ([exn:fail? (lambda (e) e)])
                    (define conn (tls13-connect c-in c-out opts))
                    (actions conn)))))
  (values s-in s-out result))

;; ---- a blocking driver for the server machine ----
(struct driver (box in out) #:mutable)
(define (driver-m d) (unbox (driver-box d)))
(define (step! d input)
  (define-values (m out evs) (tls-step (driver-m d) input))
  (set-box! (driver-box d) m)
  (write-bytes out (driver-out d))
  (flush-output (driver-out d))
  evs)
(define (run-until! d stop?)
  (let loop ([acc '()])
    (cond
      [(stop? (driver-m d) acc) acc]
      [else
       (define buf (make-bytes 4096))
       (define got (sync/timeout 10 (read-bytes-avail!-evt buf (driver-in d))))
       (unless got (error 'run-until! "no data for 10 s; events so far: ~a" acc))
       (when (eof-object? got) (error 'run-until! "transport EOF; events so far: ~a" acc))
       (loop (append acc (step! d (tls-input-bytes (subbytes buf 0 got)))))])))
(define (phase? p) (lambda (m acc) (eq? (machine-phase m) p)))
(define (event? pred) (lambda (m acc) (ormap pred acc)))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (app-bytes evs) (apply bytes-append (map tls-app-data-bytes (filter tls-app-data? evs))))

(define (server-config #:client-cert [client-cert #f])
  (make-tls-config #:identity (cons server-ders server-key) #:alpn (list #"h2") #:ticket-key ticket-key
                   #:client-cert client-cert))
;; serve one old client: handshake, then `after` with the driver; -> (values identity established result)
(define (serve actions #:client-opts [extra (hash)] #:config [cfg (server-config)] #:after [after void])
  (define-values (in out result) (start-old-client actions extra))
  (define d (driver (box (make-tls-server cfg)) in out))
  (step! d (tls-input-bytes #""))
  (define evs (run-until! d (phase? 'awaiting-decision)))
  (define id (find-event tls-peer-identity? evs))
  (define dec-evs (step! d (tls-input-decide (tls-accept #t))))
  (define est (find-event tls-established? dec-evs))
  (after d dec-evs)
  (values id est (channel-get result) d))

;; the old client writes a line, reads one back, and closes
(define (echo-actions conn)
  (tls-conn-write-bytes conn #"hello")
  (define reply (tls-conn-read-bytes conn 100))
  (tls-conn-close-notify conn)
  (list (tls-conn-verified conn) (tls-conn-alpn conn) (tls-conn-peer-certs conn) reply))
(define (echo-once! d init-evs)
  (define evs (if (ormap tls-app-data? init-evs) init-evs (run-until! d (event? tls-app-data?))))
  (step! d (tls-input-send (bytes-append #"re:" (app-bytes evs))))
  (run-until! d (event? tls-peer-closed?)))

;; ---- full handshake, verified by the old client; echo; ticket; resumption ----
(define session-box (box #f))
(let ()
  (define-values (id est result d) (serve echo-actions #:client-opts (hash 'resume-session-box session-box) #:after echo-once!))
  (check-false (exn? result))
  (check-equal? result (list #t #"h2" server-ders #"re:hello"))
  (check-equal? (tls-peer-identity-peer-certs id) '())
  (check-equal? (tls-peer-identity-server-name id) "localhost")
  (check-false (tls-peer-identity-resumed? id))
  (check-equal? (tls-established-alpn est) #"h2")
  (check-true (and (unbox session-box) #t))                       ; the old client captured our ticket
  (define-values (id2 est2 result2 d2) (serve echo-actions #:client-opts (hash 'resume-session-box session-box) #:after echo-once!))
  (check-equal? result2 (list #t #"h2" server-ders #"re:hello"))
  (check-true (tls-peer-identity-resumed? id2))
  (check-true (tls-established-resumed? est2)))

;; ---- client certificate ----
(let ()
  (define-values (id est result d)
    (serve echo-actions #:client-opts (hash 'client-key client-key 'client-cert-ders client-ders)
           #:config (server-config #:client-cert 'require) #:after echo-once!))
  (check-equal? result (list #t #"h2" server-ders #"re:hello"))
  (check-equal? (tls-peer-identity-peer-certs id) client-ders))

;; ---- post-handshake authentication answered by the old client; KeyUpdate ----
(let ()
  (define (actions conn)
    (tls-conn-write-bytes conn #"hello")
    (define reply (tls-conn-read-bytes conn 100))        ; the CertificateRequest is answered on this read path
    (tls-conn-request-key-update conn)
    (tls-conn-write-bytes conn #"after update")
    (define reply2 (tls-conn-read-bytes conn 100))
    (tls-conn-close-notify conn)
    (list reply reply2))
  (define (after d init-evs)
    (unless (ormap tls-app-data? init-evs) (run-until! d (event? tls-app-data?)))
    (step! d (tls-input-request-client-auth #t))
    (define evs (run-until! d (phase? 'awaiting-decision)))
    (define pid (find-event tls-peer-identity? evs))
    (check-equal? (tls-peer-identity-when pid) 'post-handshake)
    (check-equal? (tls-peer-identity-peer-certs pid) client-ders)
    (step! d (tls-input-decide (tls-accept #t)))
    (step! d (tls-input-send #"authenticated"))
    (define evs2 (run-until! d (event? tls-app-data?)))
    (check-true (and (find-event tls-key-updated? evs2) #t))
    (check-equal? (app-bytes evs2) #"after update")
    (step! d (tls-input-send #"ok"))
    (run-until! d (event? tls-peer-closed?)))
  (define-values (id est result d)
    (serve actions #:client-opts (hash 'client-key client-key 'client-cert-ders client-ders) #:after after))
  (check-equal? result (list #"authenticated" #"ok"))
  (check-equal? (tls-peer-identity-peer-certs id) '()))
