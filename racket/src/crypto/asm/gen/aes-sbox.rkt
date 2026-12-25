#lang racket/base

;; asm/gen/aes-sbox.rkt: the AES S-box and its inverse as boolean circuits, for
;; the bitsliced software AES (rktcrypto_aes.c).
;;
;;   racket asm/gen/aes-sbox.rkt <out.h>       write the header
;;   racket asm/gen/aes-sbox.rkt check <file>  compare with a committed header
;;
;; The circuit is derived here, not transcribed. The inversion of GF(2^8) is done
;; in the tower GF(((2^2)^2)^2), where a product of GF(2^2) takes 3 ANDs:
;;   GF(4)   = GF(2)[w]/(w^2+w+1)
;;   GF(16)  = GF(4)[x]/(x^2+x+phi)
;;   GF(256) = GF(16)[y]/(y^2+y+lam)
;; and   (a1 y + a0)^-1 = (a1 D) y + (a1+a0) D,  D = (lam a1^2 + a1 a0 + a0^2)^-1.
;; Going into the tower and back is a change of basis, which merges with the
;; affine map of the S-box. Every field constant and every isomorphism is tried,
;; and the one that needs the fewest XORs is written out.
;;
;; A signal is a linear form: a set of basis signals (the 8 inputs and the
;; outputs of the ANDs) as the bits of an integer. The XORs that form the needed
;; sums are shared greedily: the pair of signals that occurs together most often
;; becomes a new signal, until every sum is one signal (Paar's method).
;;
;; Before it writes anything, the program compares both circuits with the
;; definition of FIPS 197 for all 256 inputs.

(require racket/list racket/file racket/port racket/vector)

;; ---------------------------------------------------------------- numbers
(define (xor . l) (apply bitwise-xor l))
(define (bit v i) (bitwise-bit-field v i (add1 i)))

(define (mul4 a b)
  (define a0 (bit a 0)) (define a1 (bit a 1))
  (define b0 (bit b 0)) (define b1 (bit b 1))
  (define p (* a0 b0)) (define q (* a1 b1))
  (define r (* (xor a0 a1) (xor b0 b1)))
  (bitwise-ior (arithmetic-shift (xor r p) 1) (xor p q)))
(define ((mul16 phi) a b)
  (define a0 (bitwise-and a 3)) (define a1 (arithmetic-shift a -2))
  (define b0 (bitwise-and b 3)) (define b1 (arithmetic-shift b -2))
  (define p (mul4 a0 b0)) (define q (mul4 a1 b1))
  (define r (mul4 (xor a0 a1) (xor b0 b1)))
  (bitwise-ior (arithmetic-shift (xor r p) 2) (xor p (mul4 phi q))))
(define ((mul256 phi lam) a b)
  (define m (mul16 phi))
  (define a0 (bitwise-and a 15)) (define a1 (arithmetic-shift a -4))
  (define b0 (bitwise-and b 15)) (define b1 (arithmetic-shift b -4))
  (define p (m a0 b0)) (define q (m a1 b1))
  (define r (m (xor a0 a1) (xor b0 b1)))
  (bitwise-ior (arithmetic-shift (xor r p) 4) (xor p (m lam q))))

;; the field of FIPS 197, modulo x^8+x^4+x^3+x+1
(define (aes-mul a b)
  (for/fold ([p 0] [a a] #:result p) ([i 8])
    (values (if (bitwise-bit-set? b i) (xor p a) p)
            (let ([d (* 2 a)]) (if (> d 255) (xor d #x11b) d)))))
(define (aes-inv a) (or (for/first ([b 256] #:when (= 1 (aes-mul a b))) b) 0))
(define (rotl8 v n) (bitwise-and 255 (bitwise-ior (arithmetic-shift v n) (arithmetic-shift v (- n 8)))))
(define (affine v) (xor v (rotl8 v 1) (rotl8 v 2) (rotl8 v 3) (rotl8 v 4)))   ; without the constant #x63
(define sbox (for/vector ([a 256]) (xor #x63 (affine (aes-inv a)))))
(define inv-sbox (for/vector ([a 256]) (for/first ([b 256] #:when (= a (vector-ref sbox b))) b)))

;; ---------------------------------------------------------------- linear maps
;; A map is the vector of the images of the unit vectors.
(define (apply-map m v)
  (for/fold ([r 0]) ([c m] [i (in-naturals)]) (if (bitwise-bit-set? v i) (xor r c) r)))
(define (map-of f n) (for/vector ([i n]) (f (arithmetic-shift 1 i))))
(define (map-inverse m)
  (define n (vector-length m))
  (define table (for/hasheqv ([v (expt 2 n)]) (values (apply-map m v) v)))
  (for/vector ([i n]) (hash-ref table (arithmetic-shift 1 i))))
;; on a vector of signals: output bit i is the sum of the inputs whose image has bit i
(define (apply-sym m v)
  (for/vector ([i (vector-length m)])
    (for/fold ([r 0]) ([c m] [s v]) (if (bitwise-bit-set? c i) (xor r s) r))))
(define (sym+ a b) (for/vector ([x a] [y b]) (xor x y)))

;; ---------------------------------------------------------------- the circuit
;; Returns the outputs (linear forms) and the ANDs (pairs of forms), in the basis
;; 0..7 = inputs, 8.. = ANDs in order.
(define (build in-map out-map phi lam)
  (define ands '())
  (define (and! a b)
    (set! ands (cons (cons a b) ands))
    (arithmetic-shift 1 (+ 7 (length ands))))
  (define (lo v n) (for/vector ([i n]) (vector-ref v i)))
  (define (hi v n) (for/vector ([i n]) (vector-ref v (+ i n))))
  (define (join l h) (vector-append l h))
  (define (smul4 a b)
    (define p (and! (vector-ref a 0) (vector-ref b 0)))
    (define q (and! (vector-ref a 1) (vector-ref b 1)))
    (define r (and! (xor (vector-ref a 0) (vector-ref a 1)) (xor (vector-ref b 0) (vector-ref b 1))))
    (vector (xor p q) (xor r p)))
  (define phi-map (map-of (lambda (v) (mul4 phi v)) 2))
  (define sq4 (map-of (lambda (v) (mul4 v v)) 2))
  (define (smul16 a b)
    (define p (smul4 (lo a 2) (lo b 2)))
    (define q (smul4 (hi a 2) (hi b 2)))
    (define r (smul4 (sym+ (lo a 2) (hi a 2)) (sym+ (lo b 2) (hi b 2))))
    (join (sym+ p (apply-sym phi-map q)) (sym+ r p)))
  ;; the same formula as above, one level down; in GF(4) the inverse is the square
  (define (sinv16 a)
    (define a0 (lo a 2)) (define a1 (hi a 2))
    (define d (sym+ (sym+ (apply-sym phi-map (apply-sym sq4 a1)) (smul4 a1 a0)) (apply-sym sq4 a0)))
    (define di (apply-sym sq4 d))
    (join (smul4 (sym+ a0 a1) di) (smul4 a1 di)))
  (define m16 (mul16 phi))
  (define sq16 (map-of (lambda (v) (m16 v v)) 4))
  (define lam-sq (map-of (lambda (v) (m16 lam (m16 v v))) 4))
  (define a (apply-sym in-map (for/vector ([i 8]) (arithmetic-shift 1 i))))
  (define a0 (lo a 4)) (define a1 (hi a 4))
  (define di (sinv16 (sym+ (sym+ (apply-sym lam-sq a1) (smul16 a1 a0)) (apply-sym sq16 a0))))
  (define r (join (smul16 (sym+ a0 a1) di) (smul16 a1 di)))
  (values (vector->list (apply-sym out-map r)) (reverse ands)))

;; Shares the XORs. Returns the list of new signals (id a b), and the id of the
;; signal that each form has become.
(define (share forms first-id)
  (let loop ([rows (for/list ([f forms])
                     (for/list ([i (integer-length f)] #:when (bitwise-bit-set? f i)) i))]
             [next first-id] [made '()])
    (define counts (make-hash))
    (for ([r rows]) (for ([p (in-combinations r 2)]) (hash-update! counts p add1 0)))
    (cond
      [(zero? (hash-count counts)) (values (reverse made) (map car rows))]
      [else
       (define best
         (for/fold ([b #f] [n 0] #:result b) ([p (sort (hash-keys counts) pair<?)])
           (define c (hash-ref counts p))
           (if (> c n) (values p c) (values b n))))
       (loop (for/list ([r rows])
               (if (and (memv (car best) r) (memv (cadr best) r))
                   (append (remv* best r) (list next))
                   r))
             (add1 next)
             (cons (cons next best) made))])))
(define (pair<? a b) (or (< (car a) (car b)) (and (= (car a) (car b)) (< (cadr a) (cadr b)))))

;; -> (list xor-count gates outputs), gates in an order that can be evaluated:
;; (list id op a b) with op in xor, and
(define (circuit in-map out-map phi lam)
  (define-values (outs ands) (build in-map out-map phi lam))
  (define n-and (length ands))
  (define-values (sums ids)
    (share (append (append-map (lambda (p) (list (car p) (cdr p))) ands) outs) (+ 8 n-and)))
  (define gates (make-hasheqv))
  (for ([s sums]) (hash-set! gates (car s) (list (car s) 'xor (cadr s) (caddr s))))
  (for ([i n-and])
    (hash-set! gates (+ 8 i) (list (+ 8 i) 'and (list-ref ids (* 2 i)) (list-ref ids (add1 (* 2 i))))))
  (define out-ids (drop ids (* 2 n-and)))
  (define seen (make-hasheqv)) (define order '())
  (define (visit id)
    (unless (or (< id 8) (hash-ref seen id #f))
      (hash-set! seen id #t)
      (define g (hash-ref gates id))
      (visit (caddr g)) (visit (cadddr g))
      (set! order (cons g order))))
  (for-each visit out-ids)
  (list (length sums) (reverse order) out-ids))

(define (evaluate c v)
  (define env (make-hasheqv))
  (for ([i 8]) (hash-set! env i (bit v i)))
  (for ([g (cadr c)])
    (define a (hash-ref env (caddr g))) (define b (hash-ref env (cadddr g)))
    (hash-set! env (car g) (if (eq? (cadr g) 'and) (bitwise-and a b) (xor a b))))
  (for/fold ([r 0]) ([o (caddr c)] [i (in-naturals)]) (bitwise-ior r (arithmetic-shift (hash-ref env o) i))))

;; ---------------------------------------------------------------- the search
(define (irreducible? mul c n)   ; t^2+t+c has no root
  (not (for/or ([v n]) (zero? (xor (mul v v) v c)))))
(define (candidates)
  (for*/list ([phi (in-range 1 4)] #:when (irreducible? mul4 phi 4)
              [lam (in-range 1 16)] #:when (irreducible? (mul16 phi) lam 16)
              [beta (in-range 2 256)]
              #:when (let* ([m (mul256 phi lam)] [b2 (m beta beta)] [b4 (m b2 b2)])
                       (zero? (xor (m b4 b4) b4 (m b2 beta) beta 1))))
    (define m (mul256 phi lam))
    ;; x of FIPS 197 goes to beta, a root of its modulus in the tower
    (define into (list->vector (for/fold ([l '(1)] #:result (reverse l)) ([i 7]) (cons (m (car l) beta) l))))
    (list phi lam into)))

(define A (map-of affine 8))
(define A^-1 (map-inverse A))
(define (compose f g) (map-of (lambda (v) (apply-map f (apply-map g v))) 8))

(define (best-circuit forward?)
  (argmin car
          (for/list ([c (candidates)])
            (define into (caddr c)) (define back (map-inverse into))
            (if forward?
                (circuit into (compose A back) (car c) (cadr c))
                (circuit (compose into A^-1) back (car c) (cadr c))))))

(define (emit name doc c before after)
  (for ([v 256])
    (define got (xor after (evaluate c (xor before v))))
    (define want (vector-ref (if (zero? before) sbox inv-sbox) v))
    (unless (= got want) (error 'aes-sbox "~a(~a) = ~a, expected ~a" name v got want)))
  (define (sig id) (if (< id 8) (format "x~a" id) (format "t~a" id)))
  (define ids (for/hasheqv ([g (cadr c)] [i (in-naturals)]) (values (car g) i)))
  (define (s id) (if (< id 8) (sig id) (format "t~a" (hash-ref ids id))))
  (define n-and (count (lambda (g) (eq? 'and (cadr g))) (cadr c)))
  (printf "\n/* ~a: ~a AND, ~a XOR, 4 NOT */\n" doc n-and (- (length (cadr c)) n-and))
  (printf "#define ~a(V, s) do { \\\n" name)
  (for ([i 8])
    (printf "  V x~a = ~as[~a]; \\\n" i (if (bitwise-bit-set? before i) "~" "") i))
  (for ([g (cadr c)])
    (printf "  V ~a = ~a ~a ~a; \\\n" (s (car g)) (s (caddr g)) (if (eq? 'and (cadr g)) "&" "^") (s (cadddr g))))
  (for ([o (caddr c)] [i (in-naturals)])
    (printf "  s[~a] = ~a~a; \\\n" i (if (bitwise-bit-set? after i) "~" "") (s o)))
  (printf "} while (0)\n"))

(define (header)
  (with-output-to-string
    (lambda ()
      (printf "/* Generated by asm/gen/aes-sbox.rkt; do not edit.\n")
      (printf "   The AES S-box and its inverse as boolean circuits. s[i] holds bit i of the\n")
      (printf "   bytes, V is the type of its elements. */\n")
      (emit "AES_SBOX" "SubBytes" (best-circuit #t) 0 #x63)
      (emit "AES_INV_SBOX" "InvSubBytes" (best-circuit #f) #x63 0))))

(module+ main
  (define args (vector->list (current-command-line-arguments)))
  (cond
    [(and (= 2 (length args)) (equal? "check" (car args)))
     (cond
       [(equal? (header) (file->string (cadr args))) (printf "aes_sbox: OK\n")]
       [else (eprintf "aes_sbox: DRIFT (~a)\n" (cadr args)) (exit 1)])]
    [(= 1 (length args))
     (call-with-output-file (car args) #:exists 'truncate (lambda (o) (write-string (header) o)))
     (void)]
    [else (eprintf "usage: aes-sbox.rkt <out.h> | check <file>\n") (exit 2)]))
