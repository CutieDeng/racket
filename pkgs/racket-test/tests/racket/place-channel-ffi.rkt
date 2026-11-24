#lang racket/base

(require racket/place
         ffi/unsafe
         racket/runtime-path
         rackunit
         (for-syntax racket/base))

;; The test needs a tagged C pointer to send between places. It used
;; to get one from libcrypto's `BN_new`, but this Racket does not load
;; OpenSSL (`libcrypto` is #f), so the struct is allocated here.
(define-cstruct _BN ([j1 _long] [top _int] [dmax _int] [neg _int] [flags _int]))
(define (BN_new) (cast (malloc _BN 'raw) _pointer _BN-pointer))

(module+ test
  (main))

(define (main)
  (define bn (BN_new))
  (set-BN-j1! bn 1334)
  (printf "BN-j1 ~a ~v\n" (BN-j1 bn) (cpointer-tag bn))
  (check-equal? (BN-j1 bn) 1334)
  (check-equal? (cpointer-tag bn) 'BN)
  (check-equal? BN-tag 'BN)
  (struct non-prefab (value))
  ;; without OS-level places (e.g. BC built without them) every value is
  ;; allowed, since a "place" then runs in the same heap
  (when (place-enabled?)
    (check-false (place-message-allowed? (non-prefab 1))))
  (printf "BN tag ~v\n" BN-tag)
  (define p (place ch
                   (define b (place-channel-get ch))
                   (printf "Got it ~a\n" (BN-j1 b))
                   (check-equal? (BN-j1 b) 1334)
                   
                   (place-channel-put ch (place-channel-get ch))))
  (place-channel-put p bn)

  (define-cstruct _S ([a _int]))
  (define s (malloc _S 'raw))
  (check-equal? #t (place-message-allowed? s))
  (place-channel-put p s)
  (check-equal? s (place-channel-get p))

  (place-wait p))
