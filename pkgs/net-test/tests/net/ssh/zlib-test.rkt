#lang racket/base
;; net/ssh zlib: streams that zlib made with partial and sync flushes (zlib-vectors.rktd) decode packet
;; by packet; the compressor's streams decode with file/gunzip and with our decompressor; limits and
;; malformed streams fail.

(require rackunit racket/file racket/runtime-path racket/port
         (only-in file/gunzip inflate) (only-in file/gzip deflate)
         net/ssh/zlib/util/zlib
         net/ssh/wire/util/error)

(define-runtime-path vectors "zlib-vectors.rktd")
(define (hex s) (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16))))

(test-case "zlib's streams, packet by packet"
  (for ([v (file->list vectors)])
    (define z (make-inflater))
    (for ([p (caddr v)] [c (cadddr v)] [i (in-naturals)])
      (check-equal? (inflate! z (hex c) 100000) (hex p) (format "~a ~a packet ~a" (car v) (cadr v) i)))))

(test-case "input split at every byte"
  (for ([v (file->list vectors)])
    (define z (make-inflater))
    (define all (apply bytes-append (map hex (cadddr v))))
    (define got (apply bytes-append (for/list ([b (in-bytes all)]) (inflate! z (bytes b) 100000))))
    (check-equal? got (apply bytes-append (map hex (caddr v))))))

(define (raw-inflate bs)      ; file/gunzip, after the 2-byte header, with a final empty block added
  (define o (open-output-bytes))
  (inflate (open-input-bytes (bytes-append (subbytes bs 2) #"\1\0\0\377\377")) o)
  (get-output-bytes o))

(define gen (make-pseudo-random-generator))
(parameterize ([current-pseudo-random-generator gen]) (random-seed 11))
(define (rnd n) (random n gen))
(define (sample)
  (define n (case (rnd 4) [(0) (rnd 10)] [(1) (rnd 400)] [(2) (rnd 5000)] [else (rnd 40000)]))
  (case (rnd 4)
    [(0) (apply bytes (for/list ([i n]) (rnd 256)))]
    [(1) (make-bytes n (rnd 256))]
    [(2) (apply bytes (for/list ([i n]) (+ 97 (rnd 3))))]
    [else (define w (vector #"alpha " #"beta\n" #"gamma" #"\0\0\0" #"channel-data"))
          (define b (apply bytes-append (for/list ([i (quotient n 5)]) (vector-ref w (rnd 5)))))
          b]))

(test-case "compressor: our decompressor and file/gunzip agree with the input"
  (for ([round 25])
    (define d (make-deflater)) (define z (make-inflater))
    (define plain (for/list ([i 12]) (sample)))
    (define coded
      (for/list ([p plain])
        (define c (deflate! d p))
        (check-true (<= (bytes-length c) (+ (bytes-length p) 7 (* 5 (add1 (quotient (bytes-length p) 65535))))) "expansion")
        (check-true (equal? (inflate! z c 100000) p))
        c))
    (check-true (equal? (raw-inflate (apply bytes-append coded)) (apply bytes-append plain)))))

(test-case "matches reach back over packets, up to the window"
  (define d (make-deflater)) (define z (make-inflater))
  (define a (apply bytes (for/list ([i 3000]) (rnd 256))))
  (check-equal? (inflate! z (deflate! d a) 100000) a)
  (define again (deflate! d a))
  (check-true (< (bytes-length again) 100))
  (check-equal? (inflate! z again 100000) a)
  (define filler (apply bytes (for/list ([i 29768]) (rnd 256))))
  (check-true (equal? (inflate! z (deflate! d filler) 100000) filler))
  (check-true (equal? (inflate! z (deflate! d a) 100000) a)))

(test-case "dynamic blocks of file/gzip"
  (for ([i 20])
    (define p (sample))
    (define o (open-output-bytes))
    (deflate (open-input-bytes p) o)
    (check-true (equal? (inflate! (make-inflater) (bytes-append #"\x78\x9c" (get-output-bytes o)) 100000) p))))

(define-syntax-rule (check-bad e) (check-exn (lambda (x) (and (exn:fail:ssh? x) (= 6 (exn:fail:ssh-code x)))) (lambda () e)))
(test-case "limits and malformed streams"
  (define c (deflate! (make-deflater) (make-bytes 60000 0)))
  (check-true (< (bytes-length c) 600))
  (check-equal? (bytes-length (inflate! (make-inflater) c 60000)) 60000)
  (check-bad (inflate! (make-inflater) c 59999))
  (check-bad (inflate! (make-inflater) #"\x78\x02" 10))
  (check-bad (inflate! (make-inflater) #"\x79\x01" 10))
  (check-bad (inflate! (make-inflater) #"\x78\x01\7" 10))            ; block type 3
  (check-bad (inflate! (make-inflater) #"\x78\x01\0\1\0\0\0a" 10))   ; stored length check
  (check-bad (inflate! (make-inflater) #"\x78\x01\3\2" 10))          ; distance with no history
  ;; random damage never gets past the error type or the bound
  (define v (cadddr (list-ref (file->list vectors) 2)))
  (define all (apply bytes-append (map hex v)))
  (for ([i 4000])
    (define b (bytes-copy all))
    (for ([k (add1 (rnd 3))]) (bytes-set! b (rnd (bytes-length b)) (rnd 256)))
    (define r (with-handlers ([exn:fail:ssh? (lambda (e) #"")]) (inflate! (make-inflater) b 5000)))
    (check-true (<= (bytes-length r) 5000))))
