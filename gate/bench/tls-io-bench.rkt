#lang racket/base
;; tls-io-bench.rkt <mode>: throughput of one SSL connection over a pair of 64 KiB pipes
;; (TLS 1.3), one writer thread and one reader thread in the same process.
;;   read-big    64 MiB, read-bytes! into a 64 KiB buffer
;;   read-avail  64 MiB, read-bytes-avail! into a 4 KiB buffer
;;   read-line   16 MiB of 80-byte lines, read-bytes-line
;;   read-byte   2 MiB, read-byte
;;   peek-msg    16 MiB of 1 KiB messages: peek-bytes 4, then read-bytes 1024
;;   write-big   64 MiB written by one write-bytes call (reader as read-big)
;;   write-small 16 MiB written by write-bytes calls of 100 bytes with a flush every 64 KiB
;; Prints MiB/s of application data received.
(require openssl)
(define mode (vector-ref (current-command-line-arguments) 0))
(define MiB (* 1024 1024))
(define pem (collection-file-path "test.pem" "openssl"))
(define sctx (let ([c (ssl-make-server-context 'auto)])
               (ssl-load-certificate-chain! c pem) (ssl-load-private-key! c pem) c))
(define-values (c->s-in c->s-out) (make-pipe 65536))
(define-values (s->c-in s->c-out) (make-pipe 65536))
(define ch (make-channel))
(thread (lambda ()
          (define-values (r w) (ports->ssl-ports c->s-in s->c-out #:mode 'accept #:context sctx))
          (channel-put ch (cons r w))))
(define-values (cr cw) (ports->ssl-ports s->c-in c->s-out #:mode 'connect #:context (ssl-make-client-context 'tls13) #:shutdown-on-close? #t))
(define s (channel-get ch))
(define sr (car s))
(define total
  (case mode
    [("read-big" "read-avail" "write-big") (* 64 MiB)]
    [("read-line" "peek-msg" "write-small") (* 16 MiB)]
    [("read-byte") (* 2 MiB)]
    [else (error "mode?")]))
(define line (bytes-append (make-bytes 79 65) #"\n"))
(define (writer)
  (case mode
    [("write-big") (write-bytes (make-bytes total 66) cw)]
    [("write-small")
     (define b (make-bytes 100 67))
     (for ([i (in-range (quotient total 100))])
       (write-bytes b cw)
       (when (zero? (remainder i 655)) (flush-output cw)))]
    [("read-line")
     (define block (apply bytes-append (for/list ([i (in-range 800)]) line)))
     (for ([i (in-range (quotient total (bytes-length block)))]) (write-bytes block cw))]
    [else
     (define block (make-bytes 65536 68))
     (for ([i (in-range (quotient total 65536))]) (write-bytes block cw))])
  (flush-output cw)
  (close-output-port cw))
(define start (current-inexact-milliseconds))
(thread writer)
(define got
  (case mode
    [("read-big" "write-big" "write-small")
     (define buf (make-bytes 65536))
     (let loop ([n 0]) (define k (read-bytes! buf sr)) (if (eof-object? k) n (loop (+ n k))))]
    [("read-avail")
     (define buf (make-bytes 4096))
     (let loop ([n 0]) (define k (read-bytes-avail! buf sr)) (if (eof-object? k) n (loop (+ n k))))]
    [("read-line")
     (let loop ([n 0]) (define l (read-bytes-line sr)) (if (eof-object? l) n (loop (+ n 1 (bytes-length l)))))]
    [("read-byte")
     (let loop ([n 0]) (define b (read-byte sr)) (if (eof-object? b) n (loop (add1 n))))]
    [("peek-msg")
     (let loop ([n 0])
       (define h (peek-bytes 4 0 sr))
       (if (eof-object? h) n (let ([m (read-bytes 1024 sr)]) (if (eof-object? m) n (loop (+ n (bytes-length m)))))))]))
(define ms (- (current-inexact-milliseconds) start))
(printf "~a ~a\n" mode (/ (round (* 10 (/ (/ got MiB) (/ ms 1000.0)))) 10.0))
