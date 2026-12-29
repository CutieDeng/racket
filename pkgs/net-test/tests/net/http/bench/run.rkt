#lang racket/base
;; Benchmark driver (README §6 item 3, §7 item 7): runs each scenario against each server with the
;; Go load generator, and records requests per second, p50 and p99 latency, the server's CPU time
;; and RSS. Writes a .rktd report and prints a table.
;;
;;   go build -o DIR/loadgen loadgen.go && go build -o DIR/goserver goserver.go
;;   racket run.rkt DIR REPORT.rktd [scenario-name ...]
;;
;; Servers: racket (net/http, this tree via PLTCOLLECTS), node (Node http), go1 (Go net/http on one
;; core, as the Racket and Node servers use one), go (Go net/http on every core).
(module test racket/base)   ; raco test: not a test

(module main racket/base
  (require racket/list racket/port racket/string racket/system racket/runtime-path racket/format json)
  (define-runtime-path here ".")
  (define certs (build-path here 'up "certs"))
  (define args (current-command-line-arguments))
  (define bin (vector-ref args 0))
  (define report-file (vector-ref args 1))
  (define only (cddr (vector->list args)))

  (define port 8090)
  (define (server-command name tls?)
    (define crt (path->string (build-path certs "server.crt")))
    (define key (path->string (build-path certs "server.key")))
    (define p (number->string port))
    (case name
      [(racket) (append (list (find-executable-path "racket") (path->string (build-path here "racket-server.rkt")) p)
                        (if tls? (list crt key) '()))]
      [(node) (append (list (find-executable-path "node") (path->string (build-path here "node-server.mjs")) p)
                      (if tls? (list crt key) '()))]
      [(go1 go) (append (list (build-path bin "goserver") "-addr" (string-append "127.0.0.1:" p))
                        (if (eq? name 'go1) (list "-procs" "1") '())
                        (if tls? (list "-tls" "-cert" crt "-key" key) '()))]))

  ;; (name servers tls? loadgen-args)
  (define scenarios
    `((keepalive-0 (racket node go1 go) #f ("-mode" "http" "-path" "/b/0" "-c" "50"))
      (keepalive-1k (racket node go1 go) #f ("-mode" "http" "-path" "/b/1024" "-c" "50"))
      (keepalive-64k (racket node go1 go) #f ("-mode" "http" "-path" "/b/65536" "-c" "50"))
      (close-0 (racket node go1 go) #f ("-mode" "http" "-path" "/b/0" "-c" "50" "-close"))
      (tls-keepalive-1k (racket node go1 go) #t ("-mode" "http" "-path" "/b/1024" "-c" "50"))
      (tls-close-0 (racket node go1 go) #t ("-mode" "http" "-path" "/b/0" "-c" "50" "-close"))
      (ws-echo-64 (racket) #f ("-mode" "ws" "-path" "/ws" "-c" "50" "-size" "64"))
      ;; below 1024 fds: Racket CS on macOS built without _DARWIN_UNLIMITED_SELECT spins on any fd
      ;; past FD_SETSIZE (select fails with EINVAL and rktio reads that as ready); see README H7
      (ws-idle-1000 (racket) #f ("-mode" "idle" "-path" "/ws" "-c" "1000" "-hold" "15s"))
      (ws-idle-10000 (racket) #f ("-mode" "idle" "-path" "/ws" "-c" "10000" "-hold" "15s"))))

  ;; ps: (values cpu-seconds rss-kib) of a process
  (define (ps pid)
    (define out (with-output-to-string (lambda () (system* "/bin/ps" "-o" "time=,rss=" "-p" (number->string pid)))))
    (define m (regexp-match #px"([0-9:.]+)\\s+([0-9]+)" out))
    (define secs (for/fold ([s 0]) ([part (string-split (cadr m) ":")]) (+ (* s 60) (string->number part))))
    (values secs (string->number (caddr m))))

  (define (run-one scenario server)
    (define-values (name servers tls? lg-args) (apply values scenario))
    (define-values (sp sout sin serr) (apply subprocess #f #f (current-error-port) (server-command server tls?)))
    (close-output-port sin)
    (define ready (sync/timeout 30 (read-line-evt sout)))
    (unless (and (string? ready) (regexp-match? #rx"listening" ready))
      (subprocess-kill sp #t)
      (error 'bench "~a did not start: ~s" server ready))
    (thread (lambda () (copy-port sout (open-output-nowhere))))
    (define pid (subprocess-pid sp))
    (define-values (cpu0 rss0) (ps pid))
    (define lg (append (list (build-path bin "loadgen") "-addr" (format "127.0.0.1:~a" port))
                       (if tls? (list "-tls" "-ca" (path->string (build-path certs "ca.crt"))) '())
                       (cond [(member "idle" lg-args) '()]
                             ;; a new connection per request leaves TIME_WAIT entries: keep the run short
                             [(member "-close" lg-args) '("-d" "5s")]
                             [else '("-d" "10s")])
                       lg-args))
    ;; RSS while idle connections are held: 5 s after the load generator reports them open
    (define rss-held (box #f))
    (define-values (lp lout lin lerr) (apply subprocess #f #f #f lg))
    (close-output-port lin)
    (define sampler
      (thread (lambda ()
                (for ([line (in-lines lerr)])
                  (eprintf "  ~a\n" line)
                  (when (regexp-match? #rx"^idle:" line)
                    (sleep 5)
                    (define-values (c r) (ps pid))
                    (set-box! rss-held r))))))
    (define out (port->string lout))
    (subprocess-wait lp)
    (thread-wait sampler)
    (define-values (cpu1 rss1) (ps pid))
    (subprocess-kill sp #t)
    (subprocess-wait sp)
    (define r (string->jsexpr (last (string-split (string-trim out) "\n"))))
    (hash-set* r 'scenario name 'server server 'tls tls?
               'cpu_seconds (- cpu1 cpu0) 'rss_kib rss1 'rss_held_kib (unbox rss-held)))

  (define results
    (for*/list ([s (in-list scenarios)]
                #:when (or (null? only) (member (symbol->string (car s)) only))
                [server (in-list (cadr s))])
      (define r (run-one s server))
      (eprintf "~a ~a: ~a/s p50 ~a ms p99 ~a ms cpu ~a s rss ~a KiB~a~a\n"
               (car s) server (~r (hash-ref r 'per_second 0) #:precision 0)
               (hash-ref r 'p50_ms 0) (hash-ref r 'p99_ms 0) (hash-ref r 'cpu_seconds)
               (hash-ref r 'rss_kib)
               (if (hash-ref r 'rss_held_kib #f) (format " held ~a KiB open ~a echoed ~a" (hash-ref r 'rss_held_kib) (hash-ref r 'open) (hash-ref r 'echoed)) "")
               (if (positive? (hash-ref r 'errors 0)) (format " errors ~a (~a)" (hash-ref r 'errors) (hash-ref r 'first_error "")) ""))
      r))

  (with-output-to-file report-file #:exists 'replace
    (lambda () (write (for/list ([r results]) (for/list ([(k v) (in-hash r)]) (cons k v)))) (newline))))
