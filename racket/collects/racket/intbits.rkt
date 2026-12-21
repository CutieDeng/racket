#lang racket/base

(require racket/fixnum
         (for-syntax racket/base))

(provide
 intbits
 for/intbits
 for*/intbits
 intbits?
 intbits-finite?
 intbits-empty
 intbits-empty?
 intbits-ref
 intbits-set
 intbits-clear
 intbits-toggle
 intbits-complement
 intbits-union
 intbits-intersect
 intbits-subtract
 intbits-xor
 intbits-intersects?
 intbits-disjoint?
 intbits-subset?
 intbits-count
 intbits-count-range
 intbits-width
 intbits-first
 intbits-last
 intbits-next
 intbits-prev
 intbits-rank
 intbits-select
 intbits-range-mask
 intbits-field
 intbits-set-range
 intbits-clear-range
 intbits-toggle-range
 intbits-replace-field
 intbits-for-each
 intbits-for-each/range
 intbits-fold
 intbits-fold/range
 intbits->list
 intbits->list/range
 list->intbits
 intbits->string
 intbits->string/range
 string->intbits
 in-intbits
 in-intbits-range)

(define intbits-empty 0)

(define chunk-bits (integer-length (most-positive-fixnum)))
(define chunk-mask (sub1 (arithmetic-shift 1 chunk-bits)))

;; Lookup tables for O(N) hexadecimal limb scanning on bignums
(define hex-digit-chars #"0123456789abcdef")

(define hex-char->nibble-table
  (let ([tbl (make-bytes 128 0)])
    (for ([i (in-range 10)])
      (bytes-set! tbl (+ (char->integer #\0) i) i))
    (for ([i (in-range 6)])
      (bytes-set! tbl (+ (char->integer #\a) i) (+ 10 i))
      (bytes-set! tbl (+ (char->integer #\A) i) (+ 10 i)))
    tbl))

(define-syntax-rule (hex-char->nibble ch)
  (bytes-ref hex-char->nibble-table (char->integer ch)))

(define nibble-popcount-table
  #(0 1 1 2 1 2 2 3 1 2 2 3 2 3 3 4))

(define nibble-first-bit-table
  #(-1 0 1 0 2 0 1 0 3 0 1 0 2 0 1 0))

(define (intbits? v)
  (exact-integer? v))

(define (intbits-finite? v)
  (exact-nonnegative-integer? v))

(define (intbits-empty? v)
  (and (exact-integer? v)
       (zero? v)))

(define (check-intbits who bits)
  (unless (exact-integer? bits)
    (raise-argument-error who "exact-integer?" bits))
  bits)

(define (check-finite-intbits who bits)
  (unless (exact-nonnegative-integer? bits)
    (raise-argument-error who "exact-nonnegative-integer?" bits))
  bits)

(define (check-index who pos)
  (unless (exact-nonnegative-integer? pos)
    (raise-argument-error who "exact-nonnegative-integer?" pos))
  pos)

(define (check-range who lo hi)
  (check-index who lo)
  (check-index who hi)
  (when (< hi lo)
    (raise-arguments-error who
                           "ending index is smaller than starting index"
                           "starting index" lo
                           "ending index" hi))
  (values lo hi))

(define (check-procedure-arity who proc arity)
  (unless (and (procedure? proc)
               (procedure-arity-includes? proc arity))
    (raise-argument-error who
                          (format "(procedure-arity-includes/c ~a)" arity)
                          proc))
  proc)

(define (bit-at pos)
  (arithmetic-shift 1 pos))

;; O(N) popcount on non-negative exact integers
(define (finite-bit-count bits)
  (cond
    [(eqv? bits 0) 0]
    [(fixnum? bits) (fxpopcount bits)]
    [else
     (define hex (number->string bits 16))
     (define len (string-length hex))
     (let loop ([i 0] [acc 0])
       (if (fx= i len)
           acc
           (loop (fx+ i 1)
                 (fx+ acc
                      (vector-ref nibble-popcount-table
                                  (hex-char->nibble (string-ref hex i)))))))]))

;; Count set bits of non-negative `bits` in [lo, hi) in O(min(hi, width)/4)
;; without allocating a sliced bignum when `bits` is large.
(define (nonneg-count-range bits lo hi)
  (cond
    [(or (eqv? bits 0) (= lo hi)) 0]
    [(fixnum? bits)
     (if (>= lo chunk-bits)
         0
         (let ([hi* (min hi chunk-bits)])
           (if (<= hi* lo)
               0
               (fxpopcount (bitwise-bit-field bits lo hi*)))))]
    [else
     (define w (integer-length bits))
     (cond
       [(>= lo w) 0]
       [else
        (define hi* (min hi w))
        (cond
          [(and (= lo 0) (= hi* w))
           (finite-bit-count bits)]
          [(<= (- hi* lo) chunk-bits)
           (fxpopcount (bitwise-bit-field bits lo hi*))]
          [else
           (define hex (number->string bits 16))
           (define len (string-length hex))
           (define lo-nib (quotient lo 4))
           (define hi-nib (quotient (sub1 hi*) 4))
           (let loop ([q lo-nib] [acc 0])
             (if (> q hi-nib)
                 acc
                 (let* ([nib (hex-char->nibble (string-ref hex (- len 1 q)))]
                        [nib* (if (= q lo-nib)
                                  (fxand nib (fxlshift #xf (remainder lo 4)))
                                  nib)]
                        [nib** (if (= q hi-nib)
                                   (let ([rem (remainder hi* 4)])
                                     (if (zero? rem)
                                         nib*
                                         (fxand nib* (fx- (fxlshift 1 rem) 1))))
                                   nib*)])
                   (loop (add1 q)
                         (+ acc (vector-ref nibble-popcount-table nib**))))))])])]))

(define (intbits-ref bits pos)
  (check-intbits 'intbits-ref bits)
  (check-index 'intbits-ref pos)
  (bitwise-bit-set? bits pos))

(define (intbits-set bits pos [value #t])
  (check-intbits 'intbits-set bits)
  (check-index 'intbits-set pos)
  (unless (boolean? value)
    (raise-argument-error 'intbits-set "boolean?" value))
  (if value
      (bitwise-ior bits (bit-at pos))
      (intbits-clear bits pos)))

(define (intbits-clear bits pos)
  (check-intbits 'intbits-clear bits)
  (check-index 'intbits-clear pos)
  (bitwise-and bits (bitwise-not (bit-at pos))))

(define (intbits-toggle bits pos)
  (check-intbits 'intbits-toggle bits)
  (check-index 'intbits-toggle pos)
  (bitwise-xor bits (bit-at pos)))

(define (intbits-complement bits)
  (check-intbits 'intbits-complement bits)
  (bitwise-not bits))

(define (intbits-union . bitss)
  (for/fold ([acc 0])
            ([bits (in-list bitss)])
    (bitwise-ior acc (check-intbits 'intbits-union bits))))

(define (intbits-intersect . bitss)
  (for/fold ([acc -1])
            ([bits (in-list bitss)])
    (bitwise-and acc (check-intbits 'intbits-intersect bits))))

(define (intbits-subtract bits . remove-bitss)
  (check-intbits 'intbits-subtract bits)
  (for/fold ([acc bits])
            ([remove-bits (in-list remove-bitss)])
    (bitwise-and acc (bitwise-not (check-intbits 'intbits-subtract remove-bits)))))

(define (intbits-xor . bitss)
  (for/fold ([acc 0])
            ([bits (in-list bitss)])
    (bitwise-xor acc (check-intbits 'intbits-xor bits))))

(define (intbits-intersects? a b)
  (not (intbits-disjoint? a b)))

(define (intbits-disjoint? a b)
  (check-intbits 'intbits-disjoint? a)
  (check-intbits 'intbits-disjoint? b)
  (zero? (bitwise-and a b)))

(define (intbits-subset? a b)
  (check-intbits 'intbits-subset? a)
  (check-intbits 'intbits-subset? b)
  (zero? (bitwise-and a (bitwise-not b))))

(define (intbits-count bits)
  (finite-bit-count (check-finite-intbits 'intbits-count bits)))

(define (intbits-count-range bits lo hi)
  (check-intbits 'intbits-count-range bits)
  (check-range 'intbits-count-range lo hi)
  (if (>= bits 0)
      (nonneg-count-range bits lo hi)
      (- (- hi lo) (nonneg-count-range (bitwise-not bits) lo hi))))

(define (intbits-width bits)
  (integer-length (check-finite-intbits 'intbits-width bits)))

(define (intbits-first bits)
  (check-intbits 'intbits-first bits)
  (let ([pos (bitwise-first-bit-set bits)])
    (and (not (= pos -1))
         pos)))

(define (intbits-last bits)
  (check-finite-intbits 'intbits-last bits)
  (and (not (zero? bits))
       (sub1 (integer-length bits))))

(define (intbits-next bits pos)
  (check-intbits 'intbits-next bits)
  (check-index 'intbits-next pos)
  (cond
    [(zero? bits) #f]
    [(bitwise-bit-set? bits pos) pos]
    [(> bits 0)
     (define w (integer-length bits))
     (cond
       [(>= pos w) #f]
       [(fixnum? bits)
        (let ([next (bitwise-first-bit-set (fxrshift bits pos))])
          (and (not (= next -1)) (+ pos next)))]
       [else
        (define hex (number->string bits 16))
        (define len (string-length hex))
        (define start-q (quotient pos 4))
        (define start-rem (remainder pos 4))
        (let loop ([q start-q])
          (if (>= q len)
              #f
              (let* ([raw (hex-char->nibble (string-ref hex (- len 1 q)))]
                     [nib (if (= q start-q)
                              (fxand raw (fxlshift #xf start-rem))
                              raw)])
                (if (fx= nib 0)
                    (loop (add1 q))
                    (+ (* q 4) (vector-ref nibble-first-bit-table nib))))))])]
    [else
     ;; Negative two's complement: all bits >= (integer-length ~bits) are 1
     (define c (bitwise-not bits))
     (define w (integer-length c))
     (if (>= pos w)
         pos
         (let ([next (bitwise-first-bit-set (arithmetic-shift bits (- pos)))])
           (and (not (= next -1)) (+ pos next))))]))

(define (intbits-prev bits pos)
  (check-intbits 'intbits-prev bits)
  (check-index 'intbits-prev pos)
  (cond
    [(zero? bits) #f]
    [(bitwise-bit-set? bits pos) pos]
    [(> bits 0)
     (define w (integer-length bits))
     (cond
       [(>= pos w) (sub1 w)]
       [(fixnum? bits)
        (define prefix (bitwise-bit-field bits 0 pos))
        (and (not (zero? prefix)) (sub1 (integer-length prefix)))]
       [else
        (define hex (number->string bits 16))
        (define len (string-length hex))
        (define start-q (quotient pos 4))
        (define start-rem (remainder pos 4))
        (let loop ([q start-q])
          (if (< q 0)
              #f
              (let* ([raw (hex-char->nibble (string-ref hex (- len 1 q)))]
                     [nib (if (= q start-q)
                              (fxand raw (fx- (fxlshift 1 start-rem) 1))
                              raw)])
                (if (fx= nib 0)
                    (loop (sub1 q))
                    (+ (* q 4) (sub1 (integer-length nib)))))))])]
    [else
     ;; bits < 0 and bit `pos` is 0, so pos < (integer-length ~bits)
     (define prefix (bitwise-bit-field bits 0 pos))
     (and (not (zero? prefix))
          (sub1 (integer-length prefix)))]))

(define (intbits-rank bits pos)
  (intbits-count-range bits 0 pos))

;; Find index-th set bit in a 4-bit nibble (0 <= index < popcount(nib))
(define (nibble-select nib idx)
  (let loop ([b 0] [rem idx])
    (if (fx= (fxand nib (fxlshift 1 b)) 0)
        (loop (fx+ b 1) rem)
        (if (fx= rem 0)
            b
            (loop (fx+ b 1) (fx- rem 1))))))

(define (nonneg-select bits index)
  (cond
    [(zero? bits) #f]
    [(fixnum? bits)
     (let loop ([f bits] [base 0] [rem index])
       (define skip (bitwise-first-bit-set f))
       (cond
         [(= skip -1) #f]
         [(zero? rem) (+ base skip)]
         [else
          (define step (add1 skip))
          (loop (fxrshift f step) (+ base step) (sub1 rem))]))]
    [else
     (define hex (number->string bits 16))
     (define len (string-length hex))
     (let loop ([j (fx- len 1)] [base 0] [rem index])
       (if (fx< j 0)
           #f
           (let* ([nib (hex-char->nibble (string-ref hex j))]
                  [cnt (vector-ref nibble-popcount-table nib)])
             (if (< rem cnt)
                 (+ base (nibble-select nib rem))
                 (loop (fx- j 1) (+ base 4) (- rem cnt))))))]))

(define (intbits-select bits index)
  (check-intbits 'intbits-select bits)
  (check-index 'intbits-select index)
  (cond
    [(>= bits 0) (nonneg-select bits index)]
    [else
     ;; Negative two's complement: `c = ~bits` has finite width `w`, and all bits >= w are 1
     (define c (bitwise-not bits))
     (define w (integer-length c))
     (define ones-below-w (- w (finite-bit-count c)))
     (if (>= index ones-below-w)
         (+ w (- index ones-below-w))
         (nonneg-select (bitwise-xor (intbits-range-mask 0 w) c) index))]))

(define (intbits-range-mask lo hi)
  (check-range 'intbits-range-mask lo hi)
  (if (= lo hi)
      0
      (arithmetic-shift (sub1 (arithmetic-shift 1 (- hi lo))) lo)))

(define (intbits-field bits lo hi)
  (check-intbits 'intbits-field bits)
  (check-range 'intbits-field lo hi)
  (if (and (>= bits 0) (>= lo (integer-length bits)))
      0
      (bitwise-bit-field bits lo hi)))

(define (intbits-set-range bits lo hi)
  (check-intbits 'intbits-set-range bits)
  (bitwise-ior bits (intbits-range-mask lo hi)))

(define (intbits-clear-range bits lo hi)
  (check-intbits 'intbits-clear-range bits)
  (bitwise-and bits (bitwise-not (intbits-range-mask lo hi))))

(define (intbits-toggle-range bits lo hi)
  (check-intbits 'intbits-toggle-range bits)
  (bitwise-xor bits (intbits-range-mask lo hi)))

(define (intbits-replace-field bits lo hi field)
  (check-intbits 'intbits-replace-field bits)
  (check-intbits 'intbits-replace-field field)
  (check-range 'intbits-replace-field lo hi)
  (let* ([width (- hi lo)]
         [field* (intbits-field field 0 width)])
    (bitwise-ior (intbits-clear-range bits lo hi)
                 (arithmetic-shift field* lo))))

;; O(N) fold over set bits of non-negative `field`, adding `base` to each bit position
(define (fold-shifted-set-bits field base init proc)
  (cond
    [(eqv? field 0) init]
    [(fixnum? field)
     (let loop ([f field] [b base] [acc init])
       (define skip (bitwise-first-bit-set f))
       (if (= skip -1)
           acc
           (let* ([pos (+ b skip)]
                  [step (fx+ skip 1)])
             (loop (if (fx>= step chunk-bits) 0 (fxrshift f step))
                   (add1 pos)
                   (proc acc pos)))))]
    [else
     (define hex (number->string field 16))
     (define len (string-length hex))
     (let nib-loop ([j (fx- len 1)] [nib-base base] [acc init])
       (if (fx< j 0)
           acc
           (let ([nib (hex-char->nibble (string-ref hex j))])
             (if (fx= nib 0)
                 (nib-loop (fx- j 1) (+ nib-base 4) acc)
                 (let bit-loop ([m nib] [acc acc])
                   (if (fx= m 0)
                       (nib-loop (fx- j 1) (+ nib-base 4) acc)
                       (let ([b (vector-ref nibble-first-bit-table m)])
                         (bit-loop (fxand m (fx- m 1))
                                   (proc acc (+ nib-base b))))))))))]))

(define (slice-field bits lo hi)
  (cond
    [(= lo hi) 0]
    [(>= bits 0)
     (define w (integer-length bits))
     (cond
       [(>= lo w) 0]
       [(and (= lo 0) (>= hi w)) bits]
       [else (bitwise-bit-field bits lo (min hi w))])]
    [else
     (bitwise-bit-field bits lo hi)]))

(define (intbits-for-each bits proc)
  (check-finite-intbits 'intbits-for-each bits)
  (check-procedure-arity 'intbits-for-each proc 1)
  (fold-shifted-set-bits
   bits
   0
   (void)
   (lambda (acc pos)
     (proc pos)
     acc))
  (void))

(define (intbits-for-each/range bits lo hi proc)
  (check-intbits 'intbits-for-each/range bits)
  (check-range 'intbits-for-each/range lo hi)
  (check-procedure-arity 'intbits-for-each/range proc 1)
  (fold-shifted-set-bits
   (slice-field bits lo hi)
   lo
   (void)
   (lambda (acc pos)
     (proc pos)
     acc))
  (void))

(define (intbits-fold bits init proc)
  (check-finite-intbits 'intbits-fold bits)
  (check-procedure-arity 'intbits-fold proc 2)
  (fold-shifted-set-bits bits 0 init proc))

(define (intbits-fold/range bits lo hi init proc)
  (check-intbits 'intbits-fold/range bits)
  (check-range 'intbits-fold/range lo hi)
  (check-procedure-arity 'intbits-fold/range proc 2)
  (fold-shifted-set-bits (slice-field bits lo hi) lo init proc))

(define (intbits->list bits)
  (check-finite-intbits 'intbits->list bits)
  (reverse (intbits-fold bits null (lambda (acc pos) (cons pos acc)))))

(define (intbits->list/range bits lo hi)
  (check-intbits 'intbits->list/range bits)
  (reverse (intbits-fold/range bits lo hi null (lambda (acc pos) (cons pos acc)))))

;; Tree-balanced bitwise-ior over a list of integers (for sparse bitsets)
(define (tree-ior-list ints)
  (cond
    [(null? ints) 0]
    [(null? (cdr ints)) (car ints)]
    [else
     (let round-loop ([xs ints])
       (if (null? (cdr xs))
           (car xs)
           (round-loop
            (let pair-loop ([ys xs] [acc null])
              (cond
                [(null? ys) (reverse acc)]
                [(null? (cdr ys)) (reverse (cons (car ys) acc))]
                [else (pair-loop (cddr ys)
                                 (cons (bitwise-ior (car ys) (cadr ys)) acc))])))))]))

;; O(N) builder from fixnum low bits + list of positions >= chunk-bits
(define (finish-intbits fx-bits big-positions)
  (cond
    [(null? big-positions) fx-bits]
    [(null? (cdr big-positions))
     (bitwise-ior fx-bits (bit-at (car big-positions)))]
    [else
     (define-values (max-pos count)
       (let loop ([ps big-positions] [mx 0] [cnt 0])
         (if (null? ps)
             (values mx cnt)
             (let ([p (car ps)])
               (loop (cdr ps) (if (> p mx) p mx) (add1 cnt))))))
     (cond
       ;; Dense / moderately sparse: pack nibbles into hex bytes and parse in O(max-pos/4)
       [(<= max-pos (* 64 (max 16 count)))
        (define nib-len (add1 (quotient max-pos 4)))
        (define nibs (make-bytes nib-len 0))
        (for ([pos (in-list big-positions)])
          (define q (quotient pos 4))
          (define r (fxand pos 3))
          (bytes-set! nibs q (fxior (bytes-ref nibs q) (fxlshift 1 r))))
        (define hex-bytes (make-bytes nib-len))
        (for ([q (in-range nib-len)])
          (bytes-set! hex-bytes
                      (- nib-len 1 q)
                      (bytes-ref hex-digit-chars (bytes-ref nibs q))))
        (bitwise-ior fx-bits
                     (string->number (bytes->string/latin-1 hex-bytes) 16))]
       ;; Very sparse (e.g., bit 0 and bit 10^7): balanced tree merge
       [else
        (define sorted (sort big-positions <))
        (define chunks
          (let chunk-loop ([ps sorted] [cur-base #f] [cur-word 0] [acc null])
            (cond
              [(null? ps)
               (if cur-base
                   (reverse (cons (arithmetic-shift cur-word cur-base) acc))
                   (reverse acc))]
              [else
               (define p (car ps))
               (cond
                 [(not cur-base)
                  (define b (* (quotient p chunk-bits) chunk-bits))
                  (chunk-loop (cdr ps) b (fxlshift 1 (- p b)) acc)]
                 [(< (- p cur-base) chunk-bits)
                  (chunk-loop (cdr ps) cur-base (fxior cur-word (fxlshift 1 (- p cur-base))) acc)]
                 [else
                  (define b (* (quotient p chunk-bits) chunk-bits))
                  (chunk-loop (cdr ps)
                              b
                              (fxlshift 1 (- p b))
                              (cons (arithmetic-shift cur-word cur-base) acc))])])))
        (bitwise-ior fx-bits (tree-ior-list chunks))])]))

(define (list->intbits positions)
  (unless (list? positions)
    (raise-argument-error 'list->intbits "list?" positions))
  (let loop ([ps positions] [fx-bits 0] [big-positions null])
    (cond
      [(null? ps) (finish-intbits fx-bits big-positions)]
      [else
       (define pos (check-index 'list->intbits (car ps)))
       (if (and (fixnum? pos) (fx< pos chunk-bits))
           (loop (cdr ps) (fxior fx-bits (fxlshift 1 pos)) big-positions)
           (loop (cdr ps) fx-bits (cons pos big-positions)))])))

(define (intbits->string bits)
  (check-finite-intbits 'intbits->string bits)
  (intbits->string/range bits 0 (intbits-width bits)))

(define (intbits->string/range bits lo hi)
  (check-intbits 'intbits->string/range bits)
  (check-range 'intbits->string/range lo hi)
  (define len (- hi lo))
  (define str (make-string len #\0))
  (fold-shifted-set-bits
   (slice-field bits lo hi)
   0
   (void)
   (lambda (acc rel-pos)
     (string-set! str rel-pos #\1)
     acc))
  str)

(define (string->intbits str)
  (unless (string? str)
    (raise-argument-error 'string->intbits "string?" str))
  (define slen (string-length str))
  ;; Validate all characters upfront to preserve exact contract error diagnostics
  (for ([i (in-range slen)])
    (define ch (string-ref str i))
    (unless (or (char=? ch #\0) (char=? ch #\1))
      (raise-arguments-error 'string->intbits
                             "expected a string containing only 0 or 1"
                             "string" str
                             "index" i
                             "character" ch)))
  (cond
    [(zero? slen) 0]
    [(<= slen chunk-bits)
     (let loop ([i 0] [acc 0])
       (if (fx= i slen)
           acc
           (loop (fx+ i 1)
                 (if (char=? (string-ref str i) #\1)
                     (fxior acc (fxlshift 1 i))
                     acc))))]
    [else
     (define nib-len (quotient (+ slen 3) 4))
     ;; every byte is set by the loop below
     (define hex-bytes (make-bytes nib-len))
     (let loop ([q 0])
       (when (< q nib-len)
         (define base (* q 4))
         (define b0 (if (char=? (string-ref str base) #\1) 1 0))
         (define b1 (if (and (< (+ base 1) slen) (char=? (string-ref str (+ base 1)) #\1)) 2 0))
         (define b2 (if (and (< (+ base 2) slen) (char=? (string-ref str (+ base 2)) #\1)) 4 0))
         (define b3 (if (and (< (+ base 3) slen) (char=? (string-ref str (+ base 3)) #\1)) 8 0))
         (bytes-set! hex-bytes
                     (- nib-len 1 q)
                     (bytes-ref hex-digit-chars (fxior (fxior b0 b1) (fxior b2 b3))))
         (loop (add1 q))))
     (string->number (bytes->string/latin-1 hex-bytes) 16)]))

;; Linear cursor state for in-intbits / in-intbits-range:
;; - fixnum field: state is (cons pos (cons remaining-fx next-base)) or #f
;; - bignum field: state is (vector pos hex j remaining-nib nib-base) or #f
(struct hex-iter-state (pos hex j nib nib-base) #:authentic)

(define (advance-hex-state hex j nib nib-base)
  (cond
    [(not (fx= nib 0))
     (define b (vector-ref nibble-first-bit-table nib))
     (hex-iter-state (+ nib-base b) hex j (fxand nib (fx- nib 1)) nib-base)]
    [else
     (let loop ([j* (fx- j 1)] [nb (+ nib-base 4)])
       (if (fx< j* 0)
           #f
           (let ([m (hex-char->nibble (string-ref hex j*))])
             (if (fx= m 0)
                 (loop (fx- j* 1) (+ nb 4))
                 (let ([b (vector-ref nibble-first-bit-table m)])
                   (hex-iter-state (+ nb b) hex j* (fxand m (fx- m 1)) nb))))))]))

(define (make-field-sequence field base)
  (cond
    [(eqv? field 0)
     (values values values #f (lambda (_) #f) #f #f)]
    [(fixnum? field)
     (define (fx-state f b)
       (define skip (bitwise-first-bit-set f))
       (and (not (= skip -1))
            (let* ([pos (+ b skip)]
                   [step (fx+ skip 1)]
                   [f* (if (fx>= step chunk-bits) 0 (fxrshift f step))])
              (cons pos (cons f* (add1 pos))))))
     (values car
             (lambda (st) (fx-state (cadr st) (cddr st)))
             (fx-state field base)
             pair?
             #f
             #f)]
    [else
     (define hex (number->string field 16))
     (define j0 (fx- (string-length hex) 1))
     (define m0 (hex-char->nibble (string-ref hex j0)))
     (values hex-iter-state-pos
             (lambda (st)
               (advance-hex-state (hex-iter-state-hex st)
                                  (hex-iter-state-j st)
                                  (hex-iter-state-nib st)
                                  (hex-iter-state-nib-base st)))
             (advance-hex-state hex j0 m0 base)
             hex-iter-state?
             #f
             #f)]))

(define (in-intbits bits)
  (check-finite-intbits 'in-intbits bits)
  (make-do-sequence
   (lambda ()
     (make-field-sequence bits 0))))

(define (in-intbits-range bits lo hi)
  (check-intbits 'in-intbits-range bits)
  (check-range 'in-intbits-range lo hi)
  (make-do-sequence
   (lambda ()
     (make-field-sequence (slice-field bits lo hi) lo))))

;; 变参构造器: (intbits 1 3 5) → 含这些位置的位集
(define (intbits . positions)
  (let loop ([ps positions] [fx-bits 0] [big-positions null])
    (cond
      [(null? ps) (finish-intbits fx-bits big-positions)]
      [else
       (define pos (check-index 'intbits (car ps)))
       (if (and (fixnum? pos) (fx< pos chunk-bits))
           (loop (cdr ps) (fxior fx-bits (fxlshift 1 pos)) big-positions)
           (loop (cdr ps) fx-bits (cons pos big-positions)))])))

;; 推导式: 每轮 body 的值作为一个位置收进位集 (O(N) 收集构建)
(define-syntax (for/intbits stx)
  (syntax-case stx ()
    [(_ clauses body ...)
     (quasisyntax/loc stx
       (let-values ([(fx-bits big-positions)
                     (for/fold/derived #,stx ([fx-bits 0] [big-positions null]) clauses
                       (let ([pos (check-index 'for/intbits (let () body ...))])
                         (if (and (fixnum? pos) (fx< pos chunk-bits))
                             (values (fxior fx-bits (fxlshift 1 pos)) big-positions)
                             (values fx-bits (cons pos big-positions)))))])
         (finish-intbits fx-bits big-positions)))]))

(define-syntax (for*/intbits stx)
  (syntax-case stx ()
    [(_ clauses body ...)
     (quasisyntax/loc stx
       (let-values ([(fx-bits big-positions)
                     (for*/fold/derived #,stx ([fx-bits 0] [big-positions null]) clauses
                       (let ([pos (check-index 'for*/intbits (let () body ...))])
                         (if (and (fixnum? pos) (fx< pos chunk-bits))
                             (values (fxior fx-bits (fxlshift 1 pos)) big-positions)
                             (values fx-bits (cons pos big-positions)))))])
         (finish-intbits fx-bits big-positions)))]))
