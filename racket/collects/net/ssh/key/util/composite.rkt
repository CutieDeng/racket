#lang racket/base
;; The hybrid keys of draft-ietf-sshm-composite-sigs-01 as SSH encodes them: ML-DSA together with an elliptic curve, so
;; that a signature holds as long as one of the two does. The formats here are those of OpenSSH since 10.6; its
;; experimental ssh-mldsa44-ed25519@openssh.com (10.4 and 10.5) is another key type and is not supported.
;;
;; For ssh-crypto the two halves are just joined, all of them with a fixed length:
;;   type                public             private              signature
;;   'mldsa44-ed25519    1312 + 32 point    32 seed + 32 seed    2420 + 64
;;   'mldsa87-p384       2592 + 97 point    32 seed + 48 scalar  4627 + 96 (r and s)

(require "../../wire/util/codec.rkt")

(provide composite-types composite-type-name
         composite-public->wire wire->composite-public
         composite-private->wire wire->composite-private
         composite-signature->wire wire->composite-signature)

;; key type names in SSH -> type
(define composite-types (hash "ssh-mldsa44-ed25519" 'mldsa44-ed25519 "ssh-mldsa87-p384" 'mldsa87-p384))
(define (composite-type-name type) (for/first ([(name t) (in-hash composite-types)] #:when (eq? t type)) name))

(define (split bs n) (values (subbytes bs 0 n) (subbytes bs n)))
;; bs starts with n bytes, and `rest` reads what follows them to its end -> bytes, or #f when anything is not as it should be
(define (joined bs n rest)
  (and (>= (bytes-length bs) n)
       (let* ([r (make-reader bs n)] [v (rest r)])
         (and v (begin (rd-end r) (bytes-append (subbytes bs 0 n) v))))))
(define (exactly bs n) (and (= n (bytes-length bs)) bs))
(define ((integers count) r)
  (let loop ([count count] [acc #""])
    (if (zero? count) acc
        (let ([v (left-pad (rd-mpint-bytes r) 48)]) (and v (loop (sub1 count) (bytes-append acc v)))))))

;; The wire->... procedures return #f for a wrong length or point format, or raise exn:fail:ssh when the data is cut off or goes on.

(define (composite-public->wire type bs)
  (case type
    [(mldsa87-p384) (let-values ([(a point) (split bs 2592)]) (bytes-append a (sstring point)))]
    [else bs]))
(define (wire->composite-public type bs)
  (case type
    [(mldsa87-p384) (joined bs 2592 (lambda (r) (let ([q (rd-string r)]) (and (= 97 (bytes-length q)) (= 4 (bytes-ref q 0)) q))))]
    [else (exactly bs 1344)]))

(define (composite-private->wire type bs)
  (case type
    [(mldsa87-p384) (let-values ([(seed d) (split bs 32)]) (bytes-append seed (mpint-bytes d)))]
    [else bs]))
(define (wire->composite-private type bs)
  (case type
    [(mldsa87-p384) (joined bs 32 (integers 1))]
    [else (exactly bs 64)]))

(define (composite-signature->wire type bs)
  (case type
    [(mldsa87-p384) (let-values ([(a rs) (split bs 4627)]) (bytes-append a (mpint-bytes (subbytes rs 0 48)) (mpint-bytes (subbytes rs 48))))]
    [else bs]))
(define (wire->composite-signature type bs)
  (case type
    [(mldsa87-p384) (joined bs 4627 (integers 2))]
    [else (exactly bs 2484)]))
