#lang racket/base
(require racket/fixnum
         "../common/set-two.rkt")

(provide utf-16-encode)

;; The first pass counts the characters that need a surrogate pair, to size
;; the result, and the second pass encodes. Another thread can change a
;; character between the two, and a character that was in the basic plane
;; when the first pass counted it takes four bytes instead of two if it is
;; not when the second pass encodes it. This layer compiles `bytes-set!` to
;; `unsafe-bytes-set!`, so the second pass has to stop at the room the first
;; pass found rather than write past the end of the result.
;;
;; A result that stops early is a shorter byte string, never the full one
;; with unwritten bytes left in it: both callers take the character count
;; from `(bytes-length ...)`, so trailing nuls would be passed to the
;; operating system as characters. The common case allocates nothing extra,
;; since the second pass then fills the result exactly.
(define (utf-16-encode s)
  (define len (string-length s))
  (define surrogate-count
    (for/fold ([n 0]) ([c (in-string s)])
      (if ((char->integer c) . fx>= . #x10000)
          (fx+ n 1)
          n)))
  (define end (fx* 2 (fx+ len surrogate-count)))
  (define bstr (make-bytes end))
  (define pos
    (let loop ([i 0] [pos 0])
      (cond
        [(fx= i len) pos]
        [else
         (define v (char->integer (string-ref s i)))
         (cond
           [(v . fx>= . #x10000)
            (cond
              [((fx+ pos 3) . fx>= . end) pos]
              [else
               (define av (fx- v #x10000))
               (define hi (fxior #xD800 (fxand (fxrshift av 10) #x3FF)))
               (define lo (fxior #xDC00 (fxand av #x3FF)))
               (bytes-set-two! bstr pos (fxrshift hi 8) (fxand hi #xFF))
               (bytes-set-two! bstr (fx+ pos 2) (fxrshift lo 8) (fxand lo #xFF))
               (loop (fx+ i 1) (fx+ pos 4))])]
           [else
            (cond
              [((fx+ pos 1) . fx>= . end) pos]
              [else
               (bytes-set-two! bstr pos (fxrshift v 8) (fxand v #xFF))
               (loop (fx+ i 1) (fx+ pos 2))])])])))
  (if (fx= pos end)
      bstr
      (subbytes bstr 0 pos)))
