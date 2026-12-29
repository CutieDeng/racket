#lang racket/base
;; CBOR (RFC 8949) as CTAP2 uses it: definite lengths, no tags, no floats; the encoder writes the canonical form.
;;
;; integer <-> integer, bytes <-> byte string, string <-> text, list <-> array, hash <-> map, boolean, 'null

(provide cbor-encode
         cbor-decode
         (struct-out exn:fail:cbor))

(struct exn:fail:cbor exn:fail ())
(define (fail) (raise (exn:fail:cbor "cbor: malformed data" (current-continuation-marks))))

(define (head major n)
  (define m (arithmetic-shift major 5))
  (cond [(< n 24) (bytes (+ m n))]
        [(< n 256) (bytes (+ m 24) n)]
        [(< n 65536) (bytes-append (bytes (+ m 25)) (integer->integer-bytes n 2 #f #t))]
        [(< n (expt 2 32)) (bytes-append (bytes (+ m 26)) (integer->integer-bytes n 4 #f #t))]
        [else (bytes-append (bytes (+ m 27)) (integer->integer-bytes n 8 #f #t))]))
(define (cbor-encode v)
  (cond
    [(exact-integer? v) (if (negative? v) (head 1 (- -1 v)) (head 0 v))]
    [(bytes? v) (bytes-append (head 2 (bytes-length v)) v)]
    [(string? v) (let ([b (string->bytes/utf-8 v)]) (bytes-append (head 3 (bytes-length b)) b))]
    [(list? v) (apply bytes-append (head 4 (length v)) (map cbor-encode v))]
    [(hash? v)
     ;; canonical: by the bytes of the keys
     (define l (sort (for/list ([(k x) (in-hash v)]) (cons (cbor-encode k) (cbor-encode x))) bytes<? #:key car))
     (apply bytes-append (head 5 (length l)) (for/list ([p l]) (bytes-append (car p) (cdr p))))]
    [(eq? v #f) (bytes #xF4)] [(eq? v #t) (bytes #xF5)] [(eq? v 'null) (bytes #xF6)]
    [else (raise-argument-error 'cbor-encode "a value that CBOR has" v)]))

;; one item from the start of bs -> (values value end)
(define (cbor-decode bs [start 0] #:max-depth [max-depth 8])
  (define end (bytes-length bs))
  (define (item pos depth)
    (unless (< pos end) (fail))
    (when (> depth max-depth) (fail))
    (define b (bytes-ref bs pos))
    (define major (arithmetic-shift b -5)) (define info (bitwise-and b 31))
    (define-values (n p)
      (cond [(< info 24) (values info (add1 pos))]
            [(= info 24) (unless (< (add1 pos) end) (fail)) (values (bytes-ref bs (add1 pos)) (+ pos 2))]
            [(<= info 27) (define size (arithmetic-shift 1 (- info 24)))
                          (unless (<= (+ pos 1 size) end) (fail))
                          (values (integer-bytes->integer bs #f #t (add1 pos) (+ pos 1 size)) (+ pos 1 size))]
            [else (fail)]))
    (define (chunk) (unless (<= n (- end p)) (fail)) (subbytes bs p (+ p n)))
    (case major
      [(0) (values n p)]
      [(1) (values (- -1 n) p)]
      [(2) (values (chunk) (+ p n))]
      [(3) (values (with-handlers ([exn:fail:contract? (lambda (e) (fail))]) (bytes->string/utf-8 (chunk))) (+ p n))]
      [(4) (when (> n (- end p)) (fail))
           (let loop ([i 0] [p p] [acc '()]) (if (= i n) (values (reverse acc) p) (let-values ([(v q) (item p (add1 depth))]) (loop (add1 i) q (cons v acc)))))]
      [(5) (when (> n (- end p)) (fail))
           (let loop ([i 0] [p p] [h (hash)])
             (if (= i n) (values h p)
                 (let*-values ([(k q) (item p (add1 depth))] [(v r) (item q (add1 depth))])
                   (when (hash-has-key? h k) (fail))
                   (loop (add1 i) r (hash-set h k v)))))]
      [(7) (case info [(20) (values #f p)] [(21) (values #t p)] [(22 23) (values 'null p)] [else (fail)])]
      [else (fail)]))
  (item start 0))
