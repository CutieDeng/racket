#lang racket/base
;; One line for a file as `ls -l` shows it; SFTP 3 sends it along with each name in a directory.

(require "codec.rkt")

(provide long-name
         mode-string)

(define (mode-string mode)
  (define (bit n c) (if (bitwise-bit-set? mode n) c #\-))
  (define (exec x special set unset) (cond [(and (bitwise-bit-set? mode special) (bitwise-bit-set? mode x)) set] [(bitwise-bit-set? mode special) unset] [else (bit x #\x)]))
  (string (case (bitwise-and mode #o170000)
            [(#o100000) #\-] [(#o040000) #\d] [(#o120000) #\l] [(#o020000) #\c] [(#o060000) #\b] [(#o010000) #\p] [(#o140000) #\s] [else #\?])
          (bit 8 #\r) (bit 7 #\w) (exec 6 11 #\s #\S) (bit 5 #\r) (bit 4 #\w) (exec 3 10 #\s #\S) (bit 2 #\r) (bit 1 #\w) (exec 0 9 #\t #\T)))

(define months '#("Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"))
(define (pad s n) (string-append (make-string (max 0 (- n (string-length s))) #\space) s))
;; name: bytes -> bytes. The time is UTC, with the year.
(define (long-name name a)
  (define (num v) (if v (number->string v) "?"))
  (define d (seconds->date (or (attrs-mtime a) 0) #f))
  (bytes-append
   (string->bytes/utf-8
    (format "~a    1 ~a ~a ~a ~a ~a  ~a "
            (if (attrs-permissions a) (mode-string (attrs-permissions a)) "??????????")
            (pad (num (attrs-uid a)) 8) (pad (num (attrs-gid a)) 8) (pad (num (attrs-size a)) 8)
            (vector-ref months (sub1 (date-month d))) (pad (number->string (date-day d)) 2) (date-year d)))
   name))
