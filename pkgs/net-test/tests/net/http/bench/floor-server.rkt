#lang racket/base
;; The floor under net/http: a racket/tcp server that answers every read with a fixed 1 KiB response,
;; without parsing, and with the pieces net/http's connection driver uses added one by one, to see
;; what each costs per request (cpu.rkt floor:MODE; README, "H9" section).
;;   racket floor-server.rkt PORT [MODE]
;; plain: read-bytes-avail! + write-bytes
;; sr: wait with sync/timeout on (choice-evt in stop), then read-bytes-avail!*
;; sw: write with sync/timeout on write-bytes-avail-evt
;; srw: sr + sw;  srws: srw + per-request (sync/timeout 0 stop)
;; srwsh: srws + with-handlers around read and write
(module test racket/base)   ; raco test: not a test
(require racket/tcp)
(define args (current-command-line-arguments))
(define port (string->number (vector-ref args 0)))
(define mode (if (> (vector-length args) 1) (string->symbol (vector-ref args 1)) 'plain))
(define body (make-bytes 1024 120))
(define resp (bytes-append #"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 1024\r\n\r\n" body))
(define sr? (memq mode '(sr srw srws srwsh s1 s2 s3 s5)))
(define s6? (eq? mode 's6))
(define sw? (memq mode '(sw srw srws srwsh)))
(define sc? (memq mode '(srws srwsh)))
(define h? (memq mode '(srwsh)))
(define stop-sema (make-semaphore 0))
(define stop (wrap-evt (semaphore-peek-evt stop-sema) (lambda (_) 'stop)))
(define l (tcp-listen port 511 #t "127.0.0.1"))
(printf "listening\n") (flush-output)
(define-syntax-rule (maybe-h e) (if h? (with-handlers ([exn:fail? (lambda (x) eof)]) e) e))
(let loop ()
  (define-values (in out) (tcp-accept l))
  (file-stream-buffer-mode out 'none)
  (define in-or-stop (choice-evt in stop))
  (thread (lambda ()
            (define buf (make-bytes 16384))
            (let rd ()
              (define n
                (cond
                  [s6? (let w ()
                       (define k (read-bytes-avail!* buf in))
                       (cond
                         [(eqv? k 0) (sync/timeout 60 in-or-stop) (w)]
                         [else k]))]
                [sr? (let w ()
                         (define v (case mode
                                     [(s1) (sync in)]
                                     [(s2) (sync/timeout 60 in)]
                                     [(s3) (sync in-or-stop)]
                                     [(s5) (if (byte-ready? in) #t (sync/timeout 60 in-or-stop))]
                                     [else (sync/timeout 60 in-or-stop)]))
                         (define k (maybe-h (read-bytes-avail!* buf in)))
                         (if (eqv? k 0) (w) k))]
                  [else (read-bytes-avail! buf in)]))
              (unless (eof-object? n)
                (when sc? (sync/timeout 0 stop))
                (if sw?
                    (let w ([i 0])
                      (when (< i (bytes-length resp))
                        (w (+ i (maybe-h (sync/timeout 30 (write-bytes-avail-evt resp out i (bytes-length resp))))))))
                    (write-bytes resp out))
                (rd)))))
  (loop))
