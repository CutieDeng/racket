#lang racket/base
;; Drive rkttls's engine API from Racket over a Racket TCP connection: a TLS 1.3 handshake with a
;; public server, one HTTP/1.1 GET with "Connection: close", then the status line and body size.
;; The ciphertext moves through Racket ports; rkttls does no I/O (INTERFACE-REQUIREMENTS R1 acceptance).
;; librkttls.dylib is linked with -undefined dynamic_lookup: its rktcrypto_* references bind to the
;; copy inside the running racket executable, the same one collects/openssl uses.
;; Trust anchors are handed over as bytes (INTERFACE-REQUIREMENTS R3): TRUST is "keychain" (the macOS
;; system roots, exported by `security find-certificate`) or a PEM file that Racket reads.
;; usage: racket racket-engine.rkt LIB.dylib TRUST HOST [PATH]
(require ffi/unsafe
         racket/file
         racket/port
         racket/system
         racket/tcp)

(define-values (lib-path ca-path host req-path)
  (let ([v (current-command-line-arguments)])
    (unless (>= (vector-length v) 3)
      (raise-user-error 'racket-engine "usage: racket racket-engine.rkt LIB.dylib TRUST HOST [PATH]"))
    (values (vector-ref v 0) (vector-ref v 1) (vector-ref v 2)
            (if (> (vector-length v) 3) (vector-ref v 3) "/"))))

(define lib (ffi-lib lib-path))
(define-syntax-rule (defc name sym type) (define name (get-ffi-obj 'sym lib type)))
(defc ctx-new-client  rkttls_ctx_new_client  (_fun _pointer _int _string -> _pointer))
(defc add-trust-pem   rkttls_ctx_add_trust_pem (_fun _pointer _bytes _size -> _long))
(defc trust-count     rkttls_ctx_trust_count (_fun _pointer -> _long))
(defc trust-skipped   rkttls_ctx_trust_skipped (_fun _pointer -> _long))
(defc ctx-error       rkttls_ctx_error       (_fun _pointer -> _string))
(defc ctx-free        rkttls_ctx_free        (_fun _pointer -> _void))
(defc new-engine      rkttls_new_engine      (_fun _pointer _string -> _pointer))
(defc tls-free        rkttls_free            (_fun _pointer -> _void))
(defc handshake       rkttls_handshake       (_fun _pointer -> _int))
(defc tls-read        rkttls_read            (_fun _pointer _bytes _size -> _long))
(defc tls-write       rkttls_write           (_fun _pointer _bytes _size -> _long))
(defc input           rkttls_input           (_fun _pointer _bytes _size -> _long))
(defc input-eof       rkttls_input_eof       (_fun _pointer -> _void))
(defc output          rkttls_output          (_fun _pointer _bytes _size -> _long))
(defc error-string    rkttls_error_string    (_fun _pointer -> _string))
(defc cipher-name     rkttls_cipher_name     (_fun _pointer -> _string))
(defc group-name      rkttls_group_name      (_fun _pointer -> _string))
(defc alpn-selected   rkttls_alpn_selected   (_fun _pointer -> _string))

(define CLOSED 0) (define OK 1) (define ERROR -1) (define WANT-READ -2) (define WANT-WRITE -3) (define EOF -4)

(define ctx (ctx-new-client #f 1 "http/1.1"))
(define trust-pem
  (if (equal? ca-path "keychain")
      (with-output-to-bytes
        (lambda ()
          (system* "/usr/bin/security" "find-certificate" "-a" "-p"
                   "/System/Library/Keychains/SystemRootCertificates.keychain")))
      (file->bytes ca-path)))
(define added (add-trust-pem ctx trust-pem (bytes-length trust-pem)))
(when (or (ctx-error ctx) (< added 1)) (raise-user-error 'racket-engine "trust: ~a" (or (ctx-error ctx) "no anchors")))
(printf "trust: ~a anchors from ~a (~a bytes of PEM), ~a skipped\n" (trust-count ctx) ca-path (bytes-length trust-pem) (trust-skipped ctx))
(define-values (in out) (tcp-connect host 443))
(define t (new-engine ctx host))

(define buf (make-bytes 65536))
(define pending #"")          ; bytes read from the socket that rkttls_input has not taken yet
(define (flush!)              ; ciphertext from the engine to the socket
  (let loop ()
    (define k (output t buf (bytes-length buf)))
    (when (> k 0) (write-bytes buf out 0 k) (loop)))
  (flush-output out))
(define (feed!)               ; ciphertext from the socket to the engine
  (when (zero? (bytes-length pending))
    (define k (read-bytes-avail! buf in))
    (if (eof-object? k) (input-eof t) (set! pending (subbytes buf 0 k))))
  (when (positive? (bytes-length pending))
    (define taken (input t pending (bytes-length pending)))
    (when (< taken 0) (raise-user-error 'racket-engine "input: ~a" (error-string t)))
    (set! pending (subbytes pending taken))))
(define (fail what) (raise-user-error 'racket-engine "~a: ~a" what (error-string t)))

(define t0 (current-inexact-milliseconds))
(let loop ()
  (define r (handshake t))
  (flush!)
  (cond [(= r OK) (void)]
        [(= r WANT-WRITE) (loop)]
        [(= r WANT-READ) (feed!) (loop)]
        [else (fail "handshake")]))
(printf "handshake with ~a: ~a ms, ~a, ~a, alpn ~s\n" host
        (round (- (current-inexact-milliseconds) t0)) (cipher-name t) (group-name t) (alpn-selected t))

(define request (string->bytes/utf-8
                 (format "GET ~a HTTP/1.1\r\nHost: ~a\r\nUser-Agent: rkttls-racket-engine\r\nConnection: close\r\n\r\n" req-path host)))
(let loop ([off 0])
  (when (< off (bytes-length request))
    (define w (tls-write t (subbytes request off) (- (bytes-length request) off)))
    (flush!)
    (cond [(> w 0) (loop (+ off w))]
          [(= w WANT-WRITE) (loop off)]
          [else (fail "write")])))

(define response (open-output-bytes))
(define end
  (let loop ()
    (define r (tls-read t buf (bytes-length buf)))
    (flush!)
    (cond [(> r 0) (write-bytes buf response 0 r) (loop)]
          [(= r WANT-READ) (feed!) (loop)]
          [(= r WANT-WRITE) (loop)]
          [(= r CLOSED) "close_notify"]
          [(= r EOF) "end of input without close_notify"]
          [else (format "error: ~a" (error-string t))])))
(define body (get-output-bytes response))
(define status (let ([m (regexp-match #rx#"^[^\r\n]*" body)]) (and m (bytes->string/utf-8 (car m) #\?))))
(printf "response: ~s, ~a bytes, ended by ~a\n" status (bytes-length body) end)
(tls-free t) (ctx-free ctx) (close-input-port in) (close-output-port out)
(exit (if (and status (regexp-match? #rx"^HTTP/1.1 200" status)) 0 1))
