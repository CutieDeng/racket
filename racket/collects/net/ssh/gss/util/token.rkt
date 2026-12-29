#lang racket/base
;; The Kerberos mechanism of GSS-API (RFC 1964 §1.1, RFC 4121): tokens of the exchange and MICs.

(require "der.rkt"
         "enctype.rkt"
         "../../crypto/util/interface.rkt")

(provide KRB5-OID
         FLAG-MUTUAL FLAG-INTEGRITY
         wrap-token unwrap-token
         AP-REQUEST AP-REPLY
         gss-checksum parse-gss-checksum
         GSS-CHECKSUM-TYPE
         make-mic check-mic)

;; 1.2.840.113554.1.2.2, with tag and length
(define KRB5-OID #"\6\t\52\206\110\206\367\22\1\2\2")
(define AP-REQUEST #"\1\0") (define AP-REPLY #"\2\0") (define ERROR #"\3\0")
(define FLAG-MUTUAL 2) (define FLAG-INTEGRITY 32)
(define GSS-CHECKSUM-TYPE #x8003)

(define (wrap-token kind message) (der-value #x60 (bytes-append KRB5-OID kind message)))
;; -> the message inside, which must be of this kind; a KRB-ERROR also comes back
(define (unwrap-token kind bs)
  (define content (der-expect #x60 bs))
  (define n (bytes-length KRB5-OID))
  (unless (and (> (bytes-length content) (+ n 2)) (equal? KRB5-OID (subbytes content 0 n))) (malformed))
  (define k (subbytes content n (+ n 2)))
  (unless (or (equal? k kind) (equal? k ERROR)) (malformed))
  (subbytes content (+ n 2)))

;; the authenticator's checksum says what the initiator wants; no channel bindings, no delegation
(define (le v) (integer->integer-bytes v 4 #f #f))
(define (gss-checksum flags) (bytes-append (le 16) (make-bytes 16 0) (le flags)))
;; -> flags
(define (parse-gss-checksum c)
  (unless (and c (= GSS-CHECKSUM-TYPE (car c)) (>= (bytes-length (cdr c)) 24) (equal? (le 16) (subbytes (cdr c) 0 4))) (malformed))
  (integer-bytes->integer (cdr c) #f #f 20 24))

;; acceptor?: whether the acceptor sends it; acceptor-key?: whether k came from the acceptor
(define (usage acceptor?) (if acceptor? 23 25))
(define (header acceptor? acceptor-key? sequence)
  (bytes-append #"\4\4" (bytes (+ (if acceptor? 1 0) (if acceptor-key? 4 0))) (make-bytes 5 255) (integer->integer-bytes sequence 8 #f #t)))
(define (make-mic c k acceptor? acceptor-key? sequence message)
  (define h (header acceptor? acceptor-key? sequence))
  (bytes-append h (krb5-checksum c k (usage acceptor?) (bytes-append message h))))
(define (check-mic c k acceptor? acceptor-key? message mic)
  (and (> (bytes-length mic) 16)
       (let ([h (subbytes mic 0 16)])
         (and (equal? h (header acceptor? acceptor-key? (integer-bytes->integer mic #f #t 8 16)))
              (let ([sum (krb5-checksum c k (usage acceptor?) (bytes-append message h))] [got (subbytes mic 16)])
                (and (= (bytes-length sum) (bytes-length got)) ((ssh-crypto-equal? c) sum got)))))))
