#lang racket/base
;; Runs the /b/N net/http server (or the floor loop) for `seconds`, then prints scheduler counters
;; per request: thread context switches, threads scheduled, GC ms, process ms. Drive it with
;; loadgen (-path /b/1024; -tls -ca for nethttps).
;;   racket stats-server.rkt PORT floor|nethttp|nethttps SECONDS [CERT KEY]
(module test racket/base)   ; raco test: not a test
(require racket/tcp net/http-server openssl/rkttls)
(define args (current-command-line-arguments))
(define port (string->number (vector-ref args 0)))
(define mode (string->symbol (vector-ref args 1)))
(define seconds (string->number (vector-ref args 2)))
(define requests 0)
(define body (make-bytes 1024 120))
(case mode
  [(nethttp nethttps)
   (http-serve #:host "127.0.0.1" #:port port
               #:tls (and (eq? mode 'nethttps) (rkttls-server-context (vector-ref args 3) (vector-ref args 4) #:alpn '("http/1.1")))
               #:routes (list (route 'GET "/b/:n" (lambda (req params) (set! requests (add1 requests))
                                                    (http-response 200 '((#"Content-Type" . #"text/plain")) body)))))]
  [(floor)
   (define resp (bytes-append #"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 1024\r\n\r\n" body))
   (define l (tcp-listen port 511 #t "127.0.0.1"))
   (thread (lambda ()
             (let loop ()
               (define-values (in out) (tcp-accept l))
               (file-stream-buffer-mode out 'none)
               (thread (lambda ()
                         (define buf (make-bytes 16384))
                         (let rd ()
                           (define n (sync (choice-evt (wrap-evt in (lambda (_) (read-bytes-avail!* buf in)))
                                                       (wrap-evt (alarm-evt (+ (current-inexact-milliseconds) 60000)) (lambda (_) eof)))))
                           (unless (eof-object? n)
                             (set! requests (add1 requests))
                             (let w ([i 0]) (when (< i (bytes-length resp))
                                              (w (+ i (sync/timeout 30 (write-bytes-avail-evt resp out i))))))
                             (rd)))))
               (loop))))])
(printf "listening\n") (flush-output)
(sleep 2)
(define v0 (make-vector 12 0)) (vector-set-performance-stats! v0 #f)
(define r0 requests)
(sleep seconds)
(define v1 (make-vector 12 0)) (vector-set-performance-stats! v1 #f)
(define n (- requests r0))
(printf "~a: ~a requests; per request: switches ~a, scheduled ~a, cpu ~a us, gc ~a us; gc count ~a\n"
        mode n
        (real->decimal-string (/ (- (vector-ref v1 4) (vector-ref v0 4)) n) 2)
        (real->decimal-string (/ (- (vector-ref v1 6) (vector-ref v0 6)) n) 2)
        (real->decimal-string (/ (* 1000.0 (- (vector-ref v1 0) (vector-ref v0 0))) n) 2)
        (real->decimal-string (/ (* 1000.0 (- (vector-ref v1 2) (vector-ref v0 2))) n) 2)
        (- (vector-ref v1 3) (vector-ref v0 3)))
