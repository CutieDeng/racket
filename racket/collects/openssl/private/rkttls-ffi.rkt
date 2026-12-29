#lang racket/base

;; FFI bindings to librkttls (racket/src/rkttls), the C TLS 1.3 library on
;; librktcrypto, used in engine mode: the library does no I/O, Racket moves
;; the ciphertext (see "include/rkttls.h" for the contract of each call).
;;
;; On Unix and macOS librkttls is linked into the Racket executable next to
;; librktcrypto, and cs/c/boot.c registers its entry points, so
;; `(ffi-lib #f)` resolves them. When they are absent (Windows, or an
;; executable built before librkttls joined the build), PLT_RKTTLS_LIB may
;; name a shared librkttls built by `make build/librkttls.dylib` in
;; racket/src/rkttls; that library resolves rktcrypto_* against the running
;; executable. Without either, `rkttls-available?` is #f and every binding
;; raises when called.
;;
;; No call blocks or calls back into Racket, so buffers are passed as byte
;; strings (possibly offset with `ptr-add`) without copying.
;;
;; C strings come back as byte strings (`_bytes/nul-terminated`, copied), never
;; decoded here: an error message can carry bytes of the peer's certificate
;; that are not UTF-8, and these calls run in atomic mode, where an exception
;; from decoding must not happen. rkttls.rkt decodes them afterwards.

(require ffi/unsafe
         ffi/unsafe/define)

(provide (protect-out (all-defined-out)))

(define (has-rkttls? lib)
  (and lib
       (get-ffi-obj 'rkttls_new_engine lib _fpointer (lambda () #f))
       #t))

(define rkttls-lib
  (let ([in-process (ffi-lib #f)])
    (cond
      [(has-rkttls? in-process) in-process]
      [(getenv "PLT_RKTTLS_LIB")
       => (lambda (path)
            (let ([lib (ffi-lib path #:fail (lambda () #f))])
              (and (has-rkttls? lib) lib)))]
      [else #f])))

(define rkttls-available? (and rkttls-lib #t))

(define-ffi-definer define-tls (or rkttls-lib (ffi-lib #f))
  #:default-make-fail make-not-available)

;; ---- return values
(define RKTTLS_CLOSED 0)
(define RKTTLS_OK 1)
(define RKTTLS_ERROR -1)
(define RKTTLS_WANT_READ -2)
(define RKTTLS_WANT_WRITE -3)
(define RKTTLS_EOF -4)

;; ---- RKTTLS_E_* in order, as symbols
(define error-code-names
  #(none io peer-alert protocol handshake alpn
    cert-untrusted cert-expired cert-hostname cert-usage cert-bad
    state random nomem internal))
(define (error-code->symbol c)
  (if (and (exact-nonnegative-integer? c) (< c (vector-length error-code-names)))
      (vector-ref error-code-names c)
      'internal))

;; ---- contexts
(define-tls rkttls_ctx_new_client (_fun _path _int _string -> _pointer))
(define-tls rkttls_ctx_new_server (_fun _path _path _string -> _pointer))
(define-tls rkttls_ctx_new_server_pem (_fun _bytes _size _bytes _size _string -> _pointer))
(define-tls rkttls_ctx_add_cert_pem (_fun _pointer _bytes _size _bytes _size -> _int))
(define-tls rkttls_ctx_add_trust_der (_fun _pointer _bytes _size -> _int))
(define-tls rkttls_ctx_add_trust_pem (_fun _pointer _bytes _size -> _long))
(define-tls rkttls_ctx_trust_count (_fun _pointer -> _long))
(define-tls rkttls_ctx_trust_skipped (_fun _pointer -> _long))
(define-tls rkttls_ctx_set_tickets (_fun _pointer _int -> _void))
(define-tls rkttls_ctx_set_handshake_limit (_fun _pointer _size -> _int))
(define-tls rkttls_ctx_set_early_data_replay (_fun _pointer _size _uint32 -> _int))
(define-tls rkttls_ctx_error (_fun _pointer -> _bytes/nul-terminated))
(define-tls rkttls_ctx_free (_fun _pointer -> _void))

;; ---- connections (engine mode)
(define-tls rkttls_new_engine (_fun _pointer _string -> _pointer))
(define-tls rkttls_free (_fun _pointer -> _void))
(define-tls rkttls_handshake (_fun _pointer -> _int))
(define-tls rkttls_read (_fun _pointer _pointer _size -> _long))
(define-tls rkttls_write (_fun _pointer _pointer _size -> _long))
(define-tls rkttls_shutdown (_fun _pointer -> _int))
(define-tls rkttls_input (_fun _pointer _pointer _size -> _long))
(define-tls rkttls_input_eof (_fun _pointer -> _void))
(define-tls rkttls_output_pending (_fun _pointer -> _size))
(define-tls rkttls_output (_fun _pointer _pointer _size -> _long))

;; ---- state and errors
(define-tls rkttls_resumed (_fun _pointer -> _int))
(define-tls rkttls_hrr (_fun _pointer -> _int))
(define-tls rkttls_error_string (_fun _pointer -> _bytes/nul-terminated))
(define-tls rkttls_cipher_name (_fun _pointer -> _bytes/nul-terminated))
(define-tls rkttls_alpn_selected (_fun _pointer -> _bytes/nul-terminated))
(define-tls rkttls_group_name (_fun _pointer -> _bytes/nul-terminated))
(define-tls rkttls_error_code (_fun _pointer -> _int))
(define-tls rkttls_alert_sent (_fun _pointer -> _int))
(define-tls rkttls_alert_received (_fun _pointer -> _int))
(define-tls rkttls_peer_close_notify (_fun _pointer -> _int))
(define-tls rkttls_selftest (_fun -> _int))

;; ---- QUIC mode (INTERFACE-REQUIREMENTS R10; see "include/rkttls.h" for the contract)
(define RKTTLS_LEVEL_INITIAL 0)
(define RKTTLS_LEVEL_EARLY 1)
(define RKTTLS_LEVEL_HANDSHAKE 2)
(define RKTTLS_LEVEL_APPLICATION 3)
(define RKTTLS_QEV_NONE 0)
(define RKTTLS_QEV_SET_READ_SECRET 1)
(define RKTTLS_QEV_SET_WRITE_SECRET 2)
(define RKTTLS_QEV_WRITE_DATA 3)
(define RKTTLS_QEV_PEER_TRANSPORT_PARAMS 4)
(define RKTTLS_QEV_HANDSHAKE_DONE 5)
(define RKTTLS_QEV_EARLY_DATA 6)
(define RKTTLS_QEV_EARLY_DATA_ACCEPTED 7)
(define RKTTLS_QEV_EARLY_DATA_REJECTED 8)
;; data points into rkttls and is valid until the next rkttls_quic_next_event or rkttls_free
(define-cstruct _rkttls_quic_event ([kind _int] [level _int] [suite _int] [data _pointer] [len _size]))
(define-tls rkttls_new_quic (_fun _pointer _string -> _pointer))
(define-tls rkttls_quic_set_transport_params (_fun _pointer _bytes _size -> _int))
(define-tls rkttls_quic_start (_fun _pointer -> _int))
(define-tls rkttls_quic_input (_fun _pointer _int _pointer _size -> _int))
(define-tls rkttls_quic_next_event (_fun _pointer _rkttls_quic_event-pointer -> _int))
(define-tls rkttls_quic_set_early_data (_fun _pointer _int -> _int))
(define-tls rkttls_quic_set_session_data (_fun _pointer _bytes _size -> _int))
(define-tls rkttls_quic_set_early_data_context (_fun _pointer _bytes _size -> _int))
