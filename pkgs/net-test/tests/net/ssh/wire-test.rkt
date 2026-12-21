#lang racket/base
;; net/ssh wire: the data types of RFC 4251 §5 (with its examples), malformed input, and round trips
;; of messages.

(require rackunit
         net/ssh/wire/util/codec
         net/ssh/wire/util/error
         net/ssh/wire/util/message)

(define (hex s)
  (define t (regexp-replace* #rx"[ \n]" s ""))
  (apply bytes (for/list ([i (in-range 0 (string-length t) 2)]) (string->number (substring t i (+ i 2)) 16))))
(define-syntax-rule (check-protocol-error e) (check-exn exn:fail:ssh? (lambda () e)))
(define (rd bs) (make-reader bs))

(test-case "RFC 4251 §5 examples"
  (check-equal? (u32 699921578) (hex "29 b7 f4 aa"))
  (check-equal? (sstring "testing") (hex "00 00 00 07 74 65 73 74 69 6e 67"))
  (for ([p (list (cons 0 "00000000") (cons #x9a378f9b2e332a7 "00000008 09a378f9b2e332a7") (cons #x80 "00000002 0080"))])
    (check-equal? (mpint (car p)) (hex (cdr p)))
    (check-equal? (rd-mpint (rd (hex (cdr p)))) (car p)))
  (check-equal? (name-list '()) (hex "00000000"))
  (check-equal? (name-list '("zlib")) (hex "00000004 7a6c6962"))
  (check-equal? (name-list '("zlib" "none")) (hex "00000009 7a6c69622c6e6f6e65")))

(test-case "numbers as bytes"
  (for* ([bits '(0 1 7 8 9 63 64 65 127 128 129 1023 4096)] [n (list (expt 2 bits) (sub1 (expt 2 bits)))])
    (define b (nat->bytes n))
    (check-equal? (bytes->nat b) n)
    (check-equal? (bytes->nat (nat->bytes n 520)) n)
    (check-equal? (bytes-length (nat->bytes n 520)) 520)
    (check-equal? (rd-mpint (rd (mpint n))) n)
    (check-equal? (mpint-bytes (bytes-append #"\0\0" b)) (mpint n)))
  (check-exn exn:fail:contract? (lambda () (nat->bytes 256 1)))
  (check-equal? (left-pad #"\0\0\1\2" 3) #"\0\1\2")
  (check-equal? (left-pad #"\1\2\3" 2) #f))

(test-case "malformed data"
  (check-protocol-error (rd-u32 (rd #"\0\0\0")))
  (check-protocol-error (rd-string (rd #"\0\0\0\5abcd")))
  (check-protocol-error (rd-string (rd #"\377\377\377\377abcd")))
  (check-protocol-error (rd-mpint (rd (hex "00000001 80"))))      ; negative
  (check-protocol-error (rd-mpint (rd (hex "00000002 0001"))))    ; not minimal
  (check-protocol-error (rd-mpint (rd (hex "00000001 00"))))
  (check-protocol-error (rd-text (rd (hex "00000002 c328"))))
  (for ([s '(#"a,,b" #",a" #"a," #"," #"a b" #"a\0" #"\377")]) (check-protocol-error (rd-names (rd (sstring s)))))
  (check-equal? (rd-names (rd (sstring "a@b.c,d-e"))) '("a@b.c" "d-e"))
  (check-protocol-error (message-number #""))
  (check-protocol-error (decode-msg:newkeys #"\25x"))
  (check-protocol-error (decode-msg:newkeys #"\24")))

(test-case "messages"
  (define k (msg:kexinit (make-bytes 16 7) '("a" "b") '("c") '("d") '("e") '("f") '() '("none") '("none") '() '() #t 0))
  (check-equal? (decode-msg:kexinit (encode-message k)) k)
  (check-equal? (encode-message (msg:newkeys)) (bytes 21))
  (check-equal? (encode-message (msg:channel-data 3 #"hi")) (hex "5e 00000003 00000002 6869"))
  ;; the data path does not go through the derived encoder: it builds the payload in one buffer, from
  ;; a range of the caller's read buffer. The two must agree byte for byte, here and at every width of
  ;; recipient and length, at an offset into the source, and for extended data of every code.
  (check-equal? (encode-channel-data 3 #"xxhiyy" 2 4 #f) (hex "5e 00000003 00000002 6869"))
  (check-equal? (encode-channel-data 3 #"xxhiyy" 2 4 1) (hex "5f 00000003 00000001 00000002 6869"))
  (for* ([recipient (in-list '(0 1 255 256 65535 16777216 4294967295))]
         [len (in-list '(0 1 4 255 256 32768))]
         [offset (in-list '(0 1 7))]
         [code (in-list '(#f 0 1 255 4294967295))])
    (define data (list->bytes (for/list ([i (in-range len)]) (modulo (+ i len) 256))))
    (define source (bytes-append (make-bytes offset 171) data (make-bytes 3 205)))
    (check-equal? (encode-channel-data recipient source offset (+ offset len) code)
                  (if code
                      (encode-message (msg:channel-extended-data recipient code data))
                      (encode-message (msg:channel-data recipient data)))
                  (format "recipient ~a, ~a bytes at ~a, code ~a" recipient len offset code)))
  (define r (msg:channel-request 1 "exec" #t (sstring "ls")))
  (check-equal? (encode-message r) (hex "62 00000001 00000004 65786563 01 00000002 6c73"))
  (check-equal? (decode-msg:channel-request (encode-message r)) r)
  ;; every truncation of a message fails cleanly
  (define e (encode-message k))
  (for ([i (in-range (bytes-length e))]) (check-protocol-error (decode-msg:kexinit (subbytes e 0 i))))
  (check-protocol-error (decode-msg:kexinit (bytes-append e #"x"))))
