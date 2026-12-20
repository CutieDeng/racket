#lang racket/base
;; L2 microbenchmark: http-serve-connection over in-memory ports, N pipelined GETs, the /b/N router
;; handler. Prints requests per second; with "prof" also samples the serving thread's stack.
;;   racket micro.rkt N [prof]
(module test racket/base)   ; raco test: not a test
(require racket/list
         net/http/server/component/server
         net/http/server/component/clock
         net/http/server/util/config
         net/http/server/util/message
         net/http/route/util/route)
(define n (string->number (vector-ref (current-command-line-arguments) 0)))
(define prof? (> (vector-length (current-command-line-arguments)) 1))
(define body (make-bytes 1024 120))
(define headers '((#"Content-Type" . #"text/plain")))
(define handler
  (router->handler (make-router (list (route 'GET "/b/:n" (lambda (req params) (http-response 200 headers body)))))))
(define req #"GET /b/1024 HTTP/1.1\r\nHost: localhost\r\nUser-Agent: bench\r\nAccept: */*\r\n\r\n")
(define input (apply bytes-append (for/list ([i n]) req)))
(define written 0)
(define out (make-output-port 'sink always-evt
                              (lambda (bs s e non-block? breakable?) (set! written (+ written (- e s))) (- e s))
                              void
                              #f
                              (lambda (bs s e) (wrap-evt always-evt (lambda (_) (set! written (+ written (- e s))) (- e s))))))
(define (frame-name f)
  (define s (cdr f))
  (format "~a~a" (or (car f) "?")
          (if (srcloc? s) (format " ~a:~a" (let-values ([(b nm d) (split-path (srcloc-source s))]) nm) (srcloc-line s)) "")))
(define self (make-hash))
(define incl (make-hash))
(define samples 0)
(collect-garbage)
(define t0 (current-inexact-milliseconds))
(define gc0 (current-gc-milliseconds))
(define th (thread (lambda ()
                     (http-serve-connection (open-input-bytes input) out handler
                                            #:config (make-http-server-config) #:clock (make-system-http-clock)))))
(when prof?
  (let loop ()
    (unless (thread-dead? th)
      (define ctx (continuation-mark-set->context (continuation-marks th)))
      (when (pair? ctx)
        (set! samples (add1 samples))
        (hash-update! self (frame-name (car ctx)) add1 0)
        (for ([nm (in-list (remove-duplicates (map frame-name ctx)))]) (hash-update! incl nm add1 0)))
      (sleep 0)
      (loop))))
(thread-wait th)
(define ms (- (current-inexact-milliseconds) t0))
(printf "~a requests in ~a ms: ~a/s, gc ~a ms, ~a bytes out\n" n (round ms) (round (/ n (/ ms 1000))) (- (current-gc-milliseconds) gc0) written)
(when prof?
  (define (show title h)
    (printf "~a (~a samples)\n" title samples)
    (for ([p (in-list (take (sort (hash->list h) > #:key cdr) (min 45 (hash-count h))))])
      (printf "  ~a% ~a\n" (real->decimal-string (* 100.0 (/ (cdr p) samples)) 1) (car p))))
  (show "self" self)
  (show "inclusive" incl))
