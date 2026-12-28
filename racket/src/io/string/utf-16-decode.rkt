#lang racket/base
(require racket/fixnum
         "../common/set-two.rkt")

(provide utf-16-decode)

(define big-endian? (system-big-endian?))

;; The first pass counts lead surrogates, to size the result, and the second
;; pass decodes. The two do not have to agree, and not only because another
;; thread can change the bytes between them: the first pass tests every
;; two-byte unit, while the second skips the unit after a lead surrogate, so
;; a byte string holding a lead surrogate that is itself the second unit of a
;; pair is counted once more than it decodes. #"\330\330\330\330" is such a
;; string --- two lead surrogates, counted twice, giving a result sized for
;; no characters at all, and decoded as one.
;;
;; A byte string whose length is odd, or that ends in a lead surrogate with
;; nothing after it, likewise asks the second pass to read past the end.
;;
;; This layer compiles `string-set!` and `bytes-ref` to their unsafe
;; versions, so each of those is a heap access outside the object. The second
;; pass therefore stops when fewer than two bytes are left, when a lead
;; surrogate has no unit after it, or when the result is full, and the result
;; is shortened rather than returned with characters never written. The only
;; caller passes what the operating system returned from a UTF-16 recase,
;; which is well formed, so these stops are a backstop rather than a path
;; anything takes every day.
;;
;; Both passes tested for a lead surrogate with the mask #xDC00, which leaves
;; bit #x2000 untested, so every unit from U+F800 to U+FBFF was taken for a
;; lead as well. That range holds assigned characters --- the CJK
;; compatibility ideographs and the presentation forms --- and both passes
;; agreed about them, so nothing was written out of range: the answer was
;; just wrong. `string-locale-upcase` dropped U+F971 entirely, and turned
;; "a\uF9CDb" into two characters, the second of them a code point that does
;; not exist. The mask is #xFC00 here, and #xFC on the high byte in the first
;; pass.
;;
;; A trailing surrogate with no lead before it is still written as it stands.
;; This layer compiles `integer->char` unchecked as well, so that produces a
;; character whose scalar value is a surrogate --- one that no Racket string
;; should hold, and that `string->bytes/utf-8` turns into invalid UTF-8. It
;; is a write inside the result rather than an access outside an object, so
;; it is left alone here; the caller cannot produce one.
(define (utf-16-decode bstr)
  (define len (bytes-length bstr))
  (define surrogate-count
    (if (fx= len 0)
        0
        (for/fold ([n 0]) ([b (in-bytes bstr (if big-endian? 0 1) len 2)])
          (if (fx= (fxand b #xFC) #xD8)
              (fx+ n 1)
              n))))
  (define str-len (fx- (fxrshift len 1) surrogate-count))
  (define str (make-string str-len))
  (define written
    (let loop ([i 0] [pos 0])
      (cond
        [((fx+ i 1) . fx>= . len) pos]
        [(fx= pos str-len) pos]
        [else
         (define a (bytes-ref bstr i))
         (define b (bytes-ref bstr (fx+ i 1)))
         (define v (if big-endian?
                       (fxior (fxlshift a 8) b)
                       (fxior (fxlshift b 8) a)))
         (cond
           [(fx= (fxand v #xFC00) #xD800)
            ;; surrogate pair
            (cond
              [((fx+ i 3) . fx>= . len) pos]
              [else
               (define a (bytes-ref bstr (fx+ i 2)))
               (define b (bytes-ref bstr (fx+ i 3)))
               (define v2 (if big-endian?
                              (fxior (fxlshift a 8) b)
                              (fxior (fxlshift b 8) a)))
               (define all-v (fx+ #x10000
                                  (fxior (fxlshift (fxand v #x3FF) 10)
                                         (fxand v2 #x3FF))))
               (string-set! str pos (integer->char all-v))
               (loop (fx+ i 4) (fx+ pos 1))])]
           [else
            (string-set! str pos (integer->char v))
            (loop (fx+ i 2) (fx+ pos 1))])])))
  (if (fx= written str-len)
      str
      (substring str 0 written)))
