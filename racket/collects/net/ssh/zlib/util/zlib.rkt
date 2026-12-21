#lang racket/base
;; Streaming zlib (RFC 1950, RFC 1951) for SSH compression: one stream runs over all packets of a
;; direction, and each packet's payload must be decodable from the bytes sent so far.
;;
;; The compressor ends every call with an empty stored block (a "sync flush"), so its output is byte
;; aligned. It uses greedy matching and, per call, whichever of a fixed Huffman block and stored
;; blocks is smaller; it does not build dynamic trees.
;;
;; The decompressor stops wherever the input ends, also inside a symbol: peers that use zlib's partial
;; flush (OpenSSH does) leave up to 7 bits of a symbol for the next packet. Nothing of a symbol or
;; block header is consumed until all of it is there. Output per call is bounded by the caller.

(require racket/fixnum
         "../../wire/util/error.rkt")

(provide make-deflater deflate!
         make-inflater inflate!)

(define WINDOW 32768)
(define length-base (fxvector 3 4 5 6 7 8 9 10 11 13 15 17 19 23 27 31 35 43 51 59 67 83 99 115 131 163 195 227 258))
(define length-extra (fxvector 0 0 0 0 0 0 0 0 1 1 1 1 2 2 2 2 3 3 3 3 4 4 4 4 5 5 5 5 0))
(define dist-base (fxvector 1 2 3 4 5 7 9 13 17 25 33 49 65 97 129 193 257 385 513 769 1025 1537 2049 3073 4097 6145
                            8193 12289 16385 24577))
(define dist-extra (fxvector 0 0 0 0 1 1 2 2 3 3 4 4 5 5 6 6 7 7 8 8 9 9 10 10 11 11 12 12 13 13))

(define (reverse-bits v n)
  (let loop ([v v] [n n] [r 0]) (if (fx= n 0) r (loop (fxrshift v 1) (fx- n 1) (fxior (fxlshift r 1) (fxand v 1))))))

;; ================================ compression

;; fixed Huffman codes, bit-reversed, as code * 16 + length
(define fixed-codes
  (for/fxvector #:length 288 ([s (in-range 288)])
    (define-values (code n)
      (cond [(< s 144) (values (+ #x30 s) 8)] [(< s 256) (values (+ #x190 (- s 144)) 9)]
            [(< s 280) (values (- s 256) 7)] [else (values (+ #xC0 (- s 280)) 8)]))
    (+ (* 16 (reverse-bits code n)) n)))
;; index of the last base <= v
(define (base-index table v)
  (let loop ([i (sub1 (fxvector-length table))]) (if (<= (fxvector-ref table i) v) i (loop (sub1 i)))))
(define length-symbols (for/fxvector #:length 259 ([l (in-range 259)]) (if (< l 3) 0 (base-index length-base l))))
(define (dist-symbol d)
  (if (fx<= d 4) (fx- d 1)
      (let* ([v (fx- d 1)] [k (fx- (integer-length v) 1)]) (fx+ (fx* 2 k) (fxand 1 (fxrshift v (fx- k 1)))))))

(define HASH-BITS 15)
(define MAX-CHAIN 32)
;; history: the last bytes compressed (at most WINDOW); base: the stream position of its first byte.
;; head: hash -> stream position + 1 of its latest occurrence; prev: the one before it, by position
(struct deflater ([started? #:mutable] [history #:mutable] [base #:mutable] head prev))
(define (make-deflater) (deflater #f #"" 0 (make-fxvector (expt 2 HASH-BITS) 0) (make-fxvector WINDOW 0)))

(define (deflate! d input)
  (define h (bytes-length (deflater-history d)))
  (define buf (bytes-append (deflater-history d) input))
  (define n (bytes-length buf))
  (define base (deflater-base d))
  (define head (deflater-head d))
  (define prev (deflater-prev d))
  ;; at most 9 bits per literal, 3 + 7 + 7 around them, and the 5 bytes of the empty stored block
  (define out (make-bytes (+ 16 (bytes-length input) (quotient (bytes-length input) 8))))
  (define pos 0) (define acc 0) (define cnt 0)
  (define (put! v bits)
    (set! acc (fxior acc (fxlshift v cnt))) (set! cnt (fx+ cnt bits))
    (let loop () (when (fx>= cnt 8)
                   (bytes-set! out pos (fxand acc 255)) (set! pos (fx+ pos 1))
                   (set! acc (fxrshift acc 8)) (set! cnt (fx- cnt 8)) (loop))))
  (define (put-symbol! s) (let ([c (fxvector-ref fixed-codes s)]) (put! (fxrshift c 4) (fxand c 15))))
  (define (hash3 i)
    (define v (fx* (fxior (bytes-ref buf i) (fxlshift (bytes-ref buf (fx+ i 1)) 8) (fxlshift (bytes-ref buf (fx+ i 2)) 16)) 2654435761))
    (fxand (fxrshift v 17) (fx- (fxlshift 1 HASH-BITS) 1)))
  (define (insert! i)
    (when (fx<= (fx+ i 3) n)
      (define k (hash3 i)) (define p (+ base i))
      (fxvector-set! prev (fxand p (fx- WINDOW 1)) (fxvector-ref head k))
      (fxvector-set! head k (fx+ p 1))))
  (define (match-length i j)
    (define limit (fxmin 258 (fx- n i)))
    (let loop ([k 0]) (if (and (fx< k limit) (fx= (bytes-ref buf (fx+ i k)) (bytes-ref buf (fx+ j k)))) (loop (fx+ k 1)) k)))
  (put! 2 3)                               ; not final, fixed Huffman
  (let loop ([i h])
    (when (fx< i n)
      (define-values (len dist)
        (if (fx> (fx+ i 3) n)
            (values 0 0)
            (let search ([p (fx- (fxvector-ref head (hash3 i)) 1)] [chain MAX-CHAIN] [best 0] [best-dist 0])
              (define j (fx- p base))
              (cond
                [(or (fx< j 0) (fx= chain 0) (fx>= j i) (fx> (fx- i j) WINDOW)) (values best best-dist)]
                [else
                 (define l (match-length i j))
                 (define next (fx- (fxvector-ref prev (fxand p (fx- WINDOW 1))) 1))
                 (define-values (b bd) (if (fx> l best) (values l (fx- i j)) (values best best-dist)))
                 ;; an entry of prev that a later position overwrote points forward: stop there
                 (if (or (fx= b 258) (fx>= next p)) (values b bd) (search next (fx- chain 1) b bd))]))))
      (cond
        [(fx>= len 3)
         (define ls (fxvector-ref length-symbols len))
         (put-symbol! (fx+ 257 ls)) (put! (fx- len (fxvector-ref length-base ls)) (fxvector-ref length-extra ls))
         (define ds (dist-symbol dist))
         (put! (reverse-bits ds 5) 5) (put! (fx- dist (fxvector-ref dist-base ds)) (fxvector-ref dist-extra ds))
         (for ([k (in-range i (fx+ i len))]) (insert! k))
         (loop (fx+ i len))]
        [else (put-symbol! (bytes-ref buf i)) (insert! i) (loop (fx+ i 1))])))
  (put-symbol! 256)
  (put! 0 3) (when (fx> cnt 0) (put! 0 (fx- 8 cnt)))
  (define compressed (bytes-append (subbytes out 0 pos) #"\0\0\377\377"))
  (define keep (max 0 (- n WINDOW)))
  (set-deflater-history! d (subbytes buf keep))
  (set-deflater-base! d (+ base keep))
  (define body
    (if (< (stored-size (bytes-length input)) (bytes-length compressed)) (stored-blocks input) compressed))
  (cond
    [(deflater-started? d) body]
    [else (set-deflater-started?! d #t) (bytes-append #"\x78\x01" body)]))

;; every call starts and ends byte aligned, so stored blocks can take the place of the coded ones
(define (stored-size n) (+ n (* 5 (add1 (quotient n 65535)))))
(define (stored-blocks bs)
  (let loop ([start 0] [acc '()])
    (define len (min 65535 (- (bytes-length bs) start)))
    (define block (bytes-append #"\0" (integer->integer-bytes len 2 #f #f) (integer->integer-bytes (- 65535 len) 2 #f #f)
                                (subbytes bs start (+ start len))))
    (if (zero? len) (apply bytes-append (reverse (cons block acc))) (loop (+ start len) (cons block acc)))))

;; ================================ decompression

(define (bad what) (ssh-fail DISCONNECT-COMPRESSION-ERROR "invalid compressed data: ~a" what))

;; A decoding table for code lengths (0: unused): fast maps the next FAST bits to symbol * 16 + length,
;; or 0 for a longer or unused code; counts and symbols decode those bit by bit (canonical order).
(define FAST 10)
(struct tree (fast counts symbols))
(define (make-tree lengths incomplete-ok?)
  (define counts (make-fxvector 16 0))
  (for ([l (in-fxvector lengths)]) (fxvector-set! counts l (fx+ 1 (fxvector-ref counts l))))
  (fxvector-set! counts 0 0)
  (define left (for/fold ([left 1]) ([l (in-range 1 16)])
                 (define v (- (* 2 left) (fxvector-ref counts l)))
                 (when (< v 0) (bad "over-subscribed code"))
                 v))
  (define used (for/sum ([c (in-fxvector counts)]) c))
  ;; RFC 1951 §3.2.7 allows one incomplete code: a single distance code of one bit (or none at all)
  (when (and (> left 0) (not (and incomplete-ok? (or (= used 0) (and (= used 1) (= 1 (fxvector-ref counts 1)))))))
    (bad "incomplete code"))
  (define offsets (make-fxvector 17 0))
  (define codes (make-fxvector 17 0))
  (for ([l (in-range 1 16)])
    (fxvector-set! offsets (add1 l) (fx+ (fxvector-ref offsets l) (fxvector-ref counts l)))
    (fxvector-set! codes (add1 l) (fxlshift (fx+ (fxvector-ref codes l) (fxvector-ref counts l)) 1)))
  (define symbols (make-fxvector (max 1 used) 0))
  (define fast (make-fxvector (expt 2 FAST) 0))
  (for ([l (in-fxvector lengths)] [s (in-naturals)] #:unless (eq? l 0))
    (fxvector-set! symbols (fxvector-ref offsets l) s)
    (fxvector-set! offsets l (fx+ 1 (fxvector-ref offsets l)))
    (define code (fxvector-ref codes l))
    (fxvector-set! codes l (fx+ 1 code))
    (when (<= l FAST)
      (for ([i (in-range (reverse-bits code l) (expt 2 FAST) (expt 2 l))]) (fxvector-set! fast i (fx+ (fx* 16 s) l)))))
  (tree fast counts symbols))

;; the next symbol in the low bits of acc, as symbol * 16 + length; #f when no code matches 15 bits.
;; acc has zeros above the bits really read: the caller compares the length with their count
(define (lookup t acc)
  (define f (fxvector-ref (tree-fast t) (fxand acc (fx- (fxlshift 1 FAST) 1))))
  (if (fx> f 0) f
      (let loop ([l 1] [code 0] [first 0] [index 0] [acc acc])
        (if (fx> l 15) #f
            (let* ([code (fxior code (fxand acc 1))] [count (fxvector-ref (tree-counts t) l)])
              (if (fx< (fx- code count) first)
                  (fx+ (fx* 16 (fxvector-ref (tree-symbols t) (fx+ index (fx- code first)))) l)
                  (loop (fx+ l 1) (fxlshift code 1) (fxlshift (fx+ first count) 1) (fx+ index count) (fxrshift acc 1))))))))

(define fixed-lit (make-tree (for/fxvector #:length 288 ([s (in-range 288)]) (cond [(< s 144) 8] [(< s 256) 9] [(< s 280) 7] [else 8])) #f))
(define fixed-dist (make-tree (make-fxvector 32 5) #f))
(define order (fxvector 16 17 18 0 8 7 9 6 10 5 11 4 12 3 13 2 14 1 15))

;; mode: 'start | 'header | (cons literal-tree distance-tree) | bytes left of a stored block | 'end
;; pending: input bytes not used up; bit: how many bits of the first are used
;; history: the last WINDOW bytes of output; final?: the block being read is the last one
(struct inflater ([mode #:mutable] [pending #:mutable] [bit #:mutable] [history #:mutable] [final? #:mutable]))
(define (make-inflater) (inflater 'start #"" 0 #"" #f))

;; -> the output that the input so far determines; fails when it would exceed max-output bytes
(define (inflate! z input max-output)
  (define in (bytes-append (inflater-pending z) input))
  (define n (bytes-length in))
  (define nbits (* 8 n))
  (define h (bytes-length (inflater-history z)))
  (define limit (+ h max-output))
  (define out (make-bytes (min limit (+ h 1024 (* 4 n)))))
  (bytes-copy! out 0 (inflater-history z))
  (define end h)
  (define (room! k)
    (define need (fx+ end k))
    (when (fx> need (bytes-length out))
      (when (> need limit) (ssh-fail DISCONNECT-COMPRESSION-ERROR "decompressed packet larger than ~a bytes" max-output))
      (define bigger (make-bytes (min limit (max need (* 2 (bytes-length out))))))
      (bytes-copy! bigger 0 out 0 end)
      (set! out bigger)))
  ;; up to 48 bits (or more) from bit position p, zeros past the end of the input
  (define (peek p)
    (define i (fxrshift p 3))
    (let loop ([k 0] [acc 0])
      (if (or (fx= k 7) (fx>= (fx+ i k) n)) (fxrshift acc (fxand p 7))
          (loop (fx+ k 1) (fxior acc (fxlshift (bytes-ref in (fx+ i k)) (fx* 8 k)))))))
  (define (field p k) (fxand (peek p) (fx- (fxlshift 1 k) 1)))
  ;; each step returns the new bit position, or #f when the input ends before its item is complete
  (define (step p)
    (define mode (inflater-mode z))
    (cond
      [(pair? mode) (codes p (car mode) (cdr mode))]
      [(exact-integer? mode)
       (define i (fxrshift p 3))
       (define k (min mode (- n i)))
       (room! k) (bytes-copy! out end in i (+ i k)) (set! end (+ end k))
       (cond [(= k mode) (end-block!) (+ p (* 8 k))]
             [else (set-inflater-mode! z (- mode k)) (if (zero? k) #f (+ p (* 8 k)))])]
      [(eq? mode 'header) (header p)]
      [(eq? mode 'start)
       (cond
         [(< nbits 16) #f]
         [else
          (define cmf (bytes-ref in 0)) (define flg (bytes-ref in 1))
          (unless (and (= 8 (bitwise-and cmf 15)) (<= (arithmetic-shift cmf -4) 7) (zero? (modulo (+ (* 256 cmf) flg) 31))
                       (zero? (bitwise-and flg 32)))
            (bad "stream header"))
          (set-inflater-mode! z 'header)
          16])]
      [else (if (< (+ p 7) nbits) (bad "data after the end of the stream") #f)]))
  (define (end-block!) (set-inflater-mode! z (if (inflater-final? z) 'end 'header)))
  (define (header p)
    (define p1 (+ p 3))
    (cond
      [(> p1 nbits) #f]
      [else
       (define v (field p 3))
       (define (start! mode) (set-inflater-final?! z (odd? v)) (set-inflater-mode! z mode))
       (case (arithmetic-shift v -1)
         [(0)
          (define q (* 8 (quotient (+ p1 7) 8)))
          (cond
            [(> (+ q 32) nbits) #f]
            [else
             (define len (field q 16))
             (unless (= (field (+ q 16) 16) (- 65535 len)) (bad "stored block length"))
             (start! len)
             (when (zero? len) (end-block!))
             (+ q 32)])]
         [(1) (start! (cons fixed-lit fixed-dist)) p1]
         [(2) (dynamic p1 start!)]
         [else (bad "block type")])]))
  (define (dynamic p start!)
    (let/ec return
      (define (need! q) (when (> q nbits) (return #f)))
      (need! (+ p 14))
      (define nlit (+ 257 (field p 5))) (define ndist (+ 1 (field (+ p 5) 5))) (define nlen (+ 4 (field (+ p 10) 4)))
      (when (or (> nlit 286) (> ndist 30)) (bad "too many codes"))
      (define q (+ p 14))
      (need! (+ q (* 3 nlen)))
      (define cl (make-fxvector 19 0))
      (for ([i (in-range nlen)]) (fxvector-set! cl (fxvector-ref order i) (field (+ q (* 3 i)) 3)))
      (define ct (make-tree cl #f))
      (define total (+ nlit ndist))
      (define lengths (make-fxvector total 0))
      (define end-pos
        (let loop ([i 0] [q (+ q (* 3 nlen))])
          (cond
            [(= i total) q]
            [else
             (define f (lookup ct (peek q)))
             (unless f (need! (+ q 15)) (bad "code length code"))
             (define s (fxrshift f 4)) (define q1 (+ q (fxand f 15)))
             (need! q1)
             (cond
               [(< s 16) (fxvector-set! lengths i s) (loop (add1 i) q1)]
               [else
                (define-values (bits base) (case s [(16) (values 2 3)] [(17) (values 3 3)] [else (values 7 11)]))
                (need! (+ q1 bits))
                (define count (+ base (field q1 bits)))
                (when (> (+ i count) total) (bad "code length repeat"))
                (define v (cond [(= s 16) (when (= i 0) (bad "code length repeat")) (fxvector-ref lengths (sub1 i))] [else 0]))
                (for ([k (in-range i (+ i count))]) (fxvector-set! lengths k v))
                (loop (+ i count) (+ q1 bits))])])))
      (when (zero? (fxvector-ref lengths 256)) (bad "no end-of-block code"))
      (start! (cons (make-tree (fxvector-copy lengths 0 nlit) #t) (make-tree (fxvector-copy lengths nlit) #t)))
      end-pos))
  ;; symbols until the end of the block or of the input. A length and distance pair takes at most
  ;; 15 + 5 + 15 + 13 = 48 bits, and peek gives at least 49
  (define (codes p lit dist)
    (let loop ([p p])
      (define acc (peek p))
      (define left (fx- nbits p))
      (define f (lookup lit acc))
      (define flen (if f (fxand f 15) 15))
      (cond
        [(fx> flen left) (set! resume p) p]
        [(not f) (bad "literal code")]
        [else
         (define s (fxrshift f 4))
         (cond
           [(fx< s 256) (when (fx= end (bytes-length out)) (room! 1)) (bytes-set! out end s) (set! end (fx+ end 1)) (loop (fx+ p flen))]
           [(fx= s 256) (end-block!) (fx+ p flen)]
           [(fx> s 285) (bad "length code")]
           [else
            (define li (fx- s 257))
            (define le (fxvector-ref length-extra li))
            (define len (fx+ (fxvector-ref length-base li) (fxand (fxrshift acc flen) (fx- (fxlshift 1 le) 1))))
            (define used (fx+ flen le))
            (define df (lookup dist (fxrshift acc used)))
            (define dlen (if df (fxand df 15) 15))
            (cond
              [(fx> (fx+ used dlen) left) (set! resume p) p]
              [(not df) (bad "distance code")]
              [else
               (define ds (fxrshift df 4))
               (when (fx> ds 29) (bad "distance code"))
               (define de (fxvector-ref dist-extra ds))
               (define used2 (fx+ used dlen))
               (define total (fx+ used2 de))
               (cond
                 [(fx> total left) (set! resume p) p]
                 [else
                  (define d (fx+ (fxvector-ref dist-base ds) (fxand (fxrshift acc used2) (fx- (fxlshift 1 de) 1))))
                  (when (fx> d end) (bad "distance too far back"))
                  (room! len)
                  (for ([k (in-range len)]) (bytes-set! out (fx+ end k) (bytes-ref out (fx- (fx+ end k) d))))
                  (set! end (fx+ end len))
                  (loop (fx+ p total))])])])])))
  (define resume #f)     ; where `codes` stopped because the input ended
  (define stop
    (let loop ([p (inflater-bit z)])
      (define q (step p))
      (cond [(not q) p] [(eqv? q resume) q] [else (loop q)])))
  (set-inflater-pending! z (subbytes in (quotient stop 8)))
  (set-inflater-bit! z (remainder stop 8))
  (set-inflater-history! z (subbytes out (max 0 (- end WINDOW)) end))
  (subbytes out h end))
