#lang racket/base
;; L2 microbenchmark without pipelining: http-serve-connection over in-memory ports that give one
;; request per read, so each request goes through the wait, read, parse, route, respond and flush
;; (micro.rkt pipelines them). Prints ns per request; with PROF set, samples the serving thread.
;;   racket micro-one.rkt N [REPEATS]
(module test racket/base)   ; raco test: not a test
(require net/http/server/component/server
         net/http/server/component/clock
         net/http/server/util/config
         net/http/server/util/message
         net/http/route/util/route)
(define args (current-command-line-arguments))
(define n (string->number (vector-ref args 0)))
(define repeats (if (> (vector-length args) 1) (string->number (vector-ref args 1)) 5))
(define body (make-bytes 1024 120))
(define headers '((#"Content-Type" . #"text/plain")))
(define handler
  (router->handler (make-router (list (route 'GET "/b/:n" (lambda (req params) (http-response 200 headers body)))))))
(define req #"GET /b/1024 HTTP/1.1\r\nHost: localhost\r\nUser-Agent: bench\r\nAccept: */*\r\n\r\n")
(require racket/list)
(define prof? (getenv "PROF"))
(define (jitter k) (unless (zero? k) (jitter (sub1 k))))
(define self (make-hash)) (define incl (make-hash)) (define samples 0)
(define (frame-name f)
  (define s (cdr f))
  (format "~a~a" (or (car f) "?")
          (if (srcloc? s) (format " ~a:~a" (let-values ([(b nm d) (split-path (srcloc-source s))]) nm) (srcloc-line s)) "")))
(define (sample-loop th)
  (let loop ()
    (unless (thread-dead? th)
      (define ctx (continuation-mark-set->context (continuation-marks th)))
      (when (pair? ctx)
        (set! samples (add1 samples))
        (hash-update! self (frame-name (car ctx)) add1 0)
        (for ([nm (in-list (remove-duplicates (map frame-name ctx)))]) (hash-update! incl nm add1 0)))
      (sleep 0)
      (loop))))
(define (one-run)
  (define left n)
  (define in (make-input-port 'one-at-a-time
                              (lambda (dest)
                                (cond
                                  [(zero? left) eof]
                                  [else (set! left (sub1 left))
                                        ;; sampling: a random delay per request, or the samples fall
                                        ;; on the same few points of a loop without blocking (the
                                        ;; thread is preempted after a fixed amount of work)
                                        (when prof? (jitter (random 200)))
                                        (bytes-copy! dest 0 req)
                                        (bytes-length req)]))
                              #f void))
  (define written 0)
  (define out (make-output-port 'sink always-evt
                                (lambda (bs s e non-block? breakable?) (set! written (+ written (- e s))) (- e s))
                                void #f
                                (lambda (bs s e) (wrap-evt always-evt (lambda (_) (set! written (+ written (- e s))) (- e s))))))
  (collect-garbage)
  (define t0 (current-inexact-monotonic-milliseconds))
  (define th (thread (lambda () (http-serve-connection in out handler #:config (make-http-server-config) #:clock (make-system-http-clock)))))
  (if prof? (sample-loop th) (thread-wait th))
  (define ms (- (current-inexact-monotonic-milliseconds) t0))
  (unless (= written (* n 1128)) (error 'micro-one "wrote ~a bytes" written))
  (/ (* ms 1e6) n))
(define times (sort (for/list ([i repeats]) (one-run)) <))
(printf "~a ns/request (median of ~a; min ~a)\n" (round (list-ref times (quotient repeats 2))) repeats (round (car times)))
(when prof?
  (define (show title h k)
    (printf "~a (~a samples)\n" title samples)
    (for ([p (in-list (take (sort (hash->list h) > #:key cdr) (min k (hash-count h))))])
      (printf "  ~a% ~a\n" (real->decimal-string (* 100.0 (/ (cdr p) samples)) 1) (car p))))
  (show "self" self 40)
  (show "inclusive" incl 50))
