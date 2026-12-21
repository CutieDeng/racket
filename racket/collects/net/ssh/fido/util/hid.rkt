#lang racket/base
;; CTAPHID (CTAP 2.1 §11.2): messages in 64-byte reports.

(provide REPORT-SIZE MAX-MESSAGE BROADCAST
         HID-INIT HID-CBOR HID-CANCEL HID-KEEPALIVE HID-ERROR
         message->reports
         report-start
         report-next
         report-in?)

(define REPORT-SIZE 64)
(define FIRST (- REPORT-SIZE 7)) (define REST (- REPORT-SIZE 5))
(define MAX-MESSAGE (+ FIRST (* 128 REST)))
(define BROADCAST (bytes 255 255 255 255))
(define HID-INIT #x06) (define HID-CBOR #x10) (define HID-CANCEL #x11) (define HID-KEEPALIVE #x3B) (define HID-ERROR #x3F)

(define (pad bs) (bytes-append bs (make-bytes (- REPORT-SIZE (bytes-length bs)) 0)))
;; channel: 4 bytes -> list of reports
(define (message->reports channel command data)
  (define n (bytes-length data))
  (when (> n MAX-MESSAGE) (raise-arguments-error 'message->reports "message too long" "bytes" n))
  (cons (pad (bytes-append channel (bytes (+ 128 command)) (integer->integer-bytes n 2 #f #t) (subbytes data 0 (min n FIRST))))
        (for/list ([at (in-range FIRST n REST)] [i (in-naturals)])
          (pad (bytes-append channel (bytes i) (subbytes data at (min n (+ at REST))))))))

;; -> (values command length data-so-far), or #f three times for a report that starts no message of this channel
(define (report-start channel report)
  (cond
    [(and (= (bytes-length report) REPORT-SIZE) (equal? channel (subbytes report 0 4)) (>= (bytes-ref report 4) 128))
     (define n (integer-bytes->integer report #f #t 5 7))
     (if (<= n MAX-MESSAGE) (values (- (bytes-ref report 4) 128) n (subbytes report 7 (+ 7 (min n FIRST)))) (values #f #f #f))]
    [else (values #f #f #f)]))
(define (report-in? channel report) (and (= (bytes-length report) REPORT-SIZE) (equal? channel (subbytes report 0 4))))
;; the report with number `sequence` of the message -> its data, at most `left` bytes; #f if it is another one
(define (report-next channel report sequence left)
  (and (= (bytes-length report) REPORT-SIZE) (equal? channel (subbytes report 0 4)) (= sequence (bytes-ref report 4))
       (subbytes report 5 (+ 5 (min left REST)))))
