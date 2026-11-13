#lang racket/base
;; QUIC transport error codes (RFC 9000 §20.1) and the exception the util layer raises for a peer's
;; malformed or forbidden input. The connection engine turns it into CONNECTION_CLOSE with `code`.

(provide (struct-out exn:fail:quic)
         raise-quic-error
         NO_ERROR INTERNAL_ERROR CONNECTION_REFUSED FLOW_CONTROL_ERROR STREAM_LIMIT_ERROR
         STREAM_STATE_ERROR FINAL_SIZE_ERROR FRAME_ENCODING_ERROR TRANSPORT_PARAMETER_ERROR
         CONNECTION_ID_LIMIT_ERROR PROTOCOL_VIOLATION INVALID_TOKEN APPLICATION_ERROR
         CRYPTO_BUFFER_EXCEEDED KEY_UPDATE_ERROR AEAD_LIMIT_REACHED NO_VIABLE_PATH
         crypto-error-code
         quic-error-name)

(define NO_ERROR #x00)
(define INTERNAL_ERROR #x01)
(define CONNECTION_REFUSED #x02)
(define FLOW_CONTROL_ERROR #x03)
(define STREAM_LIMIT_ERROR #x04)
(define STREAM_STATE_ERROR #x05)
(define FINAL_SIZE_ERROR #x06)
(define FRAME_ENCODING_ERROR #x07)
(define TRANSPORT_PARAMETER_ERROR #x08)
(define CONNECTION_ID_LIMIT_ERROR #x09)
(define PROTOCOL_VIOLATION #x0a)
(define INVALID_TOKEN #x0b)
(define APPLICATION_ERROR #x0c)
(define CRYPTO_BUFFER_EXCEEDED #x0d)
(define KEY_UPDATE_ERROR #x0e)
(define AEAD_LIMIT_REACHED #x0f)
(define NO_VIABLE_PATH #x10)

;; CRYPTO_ERROR: 0x0100 + the TLS alert (RFC 9001 §4.8)
(define (crypto-error-code alert) (+ #x100 alert))

(define names
  #hasheqv((#x00 . "NO_ERROR") (#x01 . "INTERNAL_ERROR") (#x02 . "CONNECTION_REFUSED")
           (#x03 . "FLOW_CONTROL_ERROR") (#x04 . "STREAM_LIMIT_ERROR") (#x05 . "STREAM_STATE_ERROR")
           (#x06 . "FINAL_SIZE_ERROR") (#x07 . "FRAME_ENCODING_ERROR") (#x08 . "TRANSPORT_PARAMETER_ERROR")
           (#x09 . "CONNECTION_ID_LIMIT_ERROR") (#x0a . "PROTOCOL_VIOLATION") (#x0b . "INVALID_TOKEN")
           (#x0c . "APPLICATION_ERROR") (#x0d . "CRYPTO_BUFFER_EXCEEDED") (#x0e . "KEY_UPDATE_ERROR")
           (#x0f . "AEAD_LIMIT_REACHED") (#x10 . "NO_VIABLE_PATH")))

(define (quic-error-name code)
  (cond
    [(hash-ref names code #f)]
    [(<= #x100 code #x1ff) (format "CRYPTO_ERROR(alert ~a)" (- code #x100))]
    [else (format "0x~x" code)]))

;; code: transport error code; frame-type: the frame that caused it, or #f
(struct exn:fail:quic exn:fail (code frame-type))

(define (raise-quic-error code frame-type fmt . args)
  (raise (exn:fail:quic (format "QUIC ~a: ~a" (quic-error-name code) (apply format fmt args))
                        (current-continuation-marks) code frame-type)))
