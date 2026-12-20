#lang racket/base
;; Incremental UTF-8 validation (RFC 3629 §4): bytes may arrive in any pieces, and a bad byte is
;; found as soon as it arrives (RFC 6455 §8.1 lets an endpoint fail the connection at the first
;; invalid byte of a text message, and fragments of one message may split a character).
;;
;; State: 0 between characters; otherwise need*8 + range, where need is the number of continuation
;; bytes still to come (1 to 3) and range limits the next one:
;;   0: 80..BF; 1: A0..BF (after E0, no overlong 3-byte forms); 2: 80..9F (after ED, no surrogates);
;;   3: 90..BF (after F0, no overlong 4-byte forms); 4: 80..8F (after F4, nothing past U+10FFFF).

(require racket/fixnum)

(provide utf8-initial-state
         utf8-step
         utf8-complete?
         utf8-valid?)

(define utf8-initial-state 0)

;; the state after bs[start, end), or #f at the first invalid byte
(define (utf8-step state bs [start 0] [end (bytes-length bs)])
  (let loop ([s state] [i start])
    (cond
      [(fx= i end) s]
      [(fx= s 0)
       (define b (bytes-ref bs i))
       (cond
         [(fx< b #x80) (loop 0 (fx+ i 1))]
         [(fx< b #xC2) #f]
         [(fx< b #xE0) (loop (fx+ (fx* 1 8) 0) (fx+ i 1))]
         [(fx= b #xE0) (loop (fx+ (fx* 2 8) 1) (fx+ i 1))]
         [(fx= b #xED) (loop (fx+ (fx* 2 8) 2) (fx+ i 1))]
         [(fx< b #xF0) (loop (fx+ (fx* 2 8) 0) (fx+ i 1))]
         [(fx= b #xF0) (loop (fx+ (fx* 3 8) 3) (fx+ i 1))]
         [(fx< b #xF4) (loop (fx+ (fx* 3 8) 0) (fx+ i 1))]
         [(fx= b #xF4) (loop (fx+ (fx* 3 8) 4) (fx+ i 1))]
         [else #f])]
      [else
       (define b (bytes-ref bs i))
       (define need (fxrshift s 3))
       (define ok?
         (case (fxand s 7)
           [(0) (fx<= #x80 b #xBF)]
           [(1) (fx<= #xA0 b #xBF)]
           [(2) (fx<= #x80 b #x9F)]
           [(3) (fx<= #x90 b #xBF)]
           [else (fx<= #x80 b #x8F)]))
       (and ok? (loop (if (fx= need 1) 0 (fx* (fx- need 1) 8)) (fx+ i 1)))])))

;; whether a message may end in this state
(define (utf8-complete? state) (eqv? state 0))

(define (utf8-valid? bs [start 0] [end (bytes-length bs)])
  (utf8-complete? (utf8-step 0 bs start end)))
