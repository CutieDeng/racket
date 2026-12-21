#lang racket/base
;; CPU per request of a server under loadgen load (50 connections), from ps (user and total): the
;; servers use one core, so CPU per request decides their throughput (README, "H9" section).
;;   go build -o BIN/loadgen loadgen.go && go build -o BIN/goserver goserver.go
;;   racket cpu.rkt BIN REPORT.rktd RUNS PATH SERVER ...
;; SERVER: nethttp (racket-server.rkt, net/http as PLTCOLLECTS finds it) | nethttp:VAR (with the
;; environment variable VAR=1) | base=DIR (DIR/racket-server.rkt with DIR ahead in PLTCOLLECTS: put
;; the net/http and net/http-server.rkt of another commit and a copy of racket-server.rkt there, so
;; that it is compiled against them) | node | go1 | zig (BIN/zigserver, zigserver.zig) | floor:MODE
;; (floor-server.rkt) | rkt=FILE (racket FILE PORT) | inst=DIR (DIR/bin/racket, an installed Racket
;; with its own net/http, running a copy of racket-server.rkt that it compiles into DIR/bench) |
;; inst-floor=DIR (the same with floor-server.rkt plain)
;; Runs alternate between the servers (run 1 of each, then run 2 of each, ...), so drift of the
;; machine affects every server alike.
;; Environment: PERF_TLS=1 serves and loads over TLS; PERF_CLOSE=1 uses a new connection per request.
;; Appends one datum per run to REPORT.rktd:
;;   (run server path transport requests seconds rps user-ns total-ns instructions cycles), transport:
;;   tcp, tls, tcp-close or tls-close; instructions and cycles per request from proc_pid_rusage on
;;   macOS (user and kernel), #f elsewhere
;; and prints the median of each server.
(module test racket/base)   ; raco test: not a test

(require racket/list racket/port racket/string racket/system racket/math racket/runtime-path racket/file ffi/unsafe)

(define-runtime-path here ".")
(define (bench f) (path->string (build-path here f)))
(define (certs f) (path->string (build-path here 'up "certs" f)))
(define bin (vector-ref (current-command-line-arguments) 0))
(define loadgen (path->string (build-path bin "loadgen")))
(define racket (path->string (find-executable-path "racket")))
(define port 8193)
(define tls? (getenv "PERF_TLS"))
(define close? (getenv "PERF_CLOSE"))
(define tls-args (if tls? (list (certs "server.crt") (certs "server.key")) '()))

(define (base-dir s) (cond [(regexp-match #rx"^base=(.+)$" (symbol->string s)) => cadr] [else #f]))

(define (server-command s)
  (define p (number->string port))
  (cond
    [(base-dir s) (list* racket (path->string (build-path (base-dir s) "racket-server.rkt")) p tls-args)]
    [(regexp-match? #rx"^nethttp(:|$)" (symbol->string s)) (list* racket (bench "racket-server.rkt") p tls-args)]
    [(regexp-match #rx"^inst(-floor)?=(.+)$" (symbol->string s))
     => (lambda (m)
          (define dir (caddr m))
          (define file (if (cadr m) "floor-server.rkt" "racket-server.rkt"))
          (define copy (build-path dir "bench" file))
          (unless (file-exists? copy)
            (make-directory* (build-path dir "bench"))
            (copy-file (bench file) copy)
            ;; compiler/cm, since a minimal installation has no `raco make`
            (system* (build-path dir "bin" "racket") "-l" "racket/base" "-l" "compiler/cm" "-e"
                     (format "(managed-compile-zo ~s)" (path->string copy))))
          (list* (path->string (build-path dir "bin" "racket")) (path->string copy) p
                 (if (cadr m) '("plain") tls-args)))]
    [(eq? s 'node) (list* (path->string (find-executable-path "node")) (bench "node-server.mjs") p tls-args)]
    [(eq? s 'go1) (append (list (path->string (build-path bin "goserver")) "-addr" (string-append "127.0.0.1:" p) "-procs" "1")
                          (if tls? (list "-tls" "-cert" (certs "server.crt") "-key" (certs "server.key")) '()))]
    [(eq? s 'zig) (list (path->string (build-path bin "zigserver")) p)]
    [(regexp-match #rx"^rkt=(.+)$" (symbol->string s)) => (lambda (m) (list racket (cadr m) p))]
    [(regexp-match #rx"^floor:(.*)$" (symbol->string s))
     => (lambda (m) (list racket (bench "floor-server.rkt") p (cadr m)))]
    [else (error 'cpu "unknown server ~a" s)]))

;; (values user-cs total-cs): centiseconds from ps (m:ss.cc)
(define (ps-times pid)
  (define out (with-output-to-string
                (lambda () (system* "/bin/ps" "-o" "utime=,time=" "-p" (number->string pid)))))
  (define (cs t)
    (define m (regexp-match #px"^(\\d+):(\\d+)\\.(\\d+)$" t))
    (+ (* 100 (+ (* 60 (string->number (cadr m))) (string->number (caddr m)))) (string->number (cadddr m))))
  (define parts (string-split out))
  (values (cs (car parts)) (cs (cadr parts))))

;; (values instructions cycles) of a process so far: rusage_info_v4 fields ri_instructions and
;; ri_cycles (64-bit words 29 and 30 after the 16-byte uuid); #f #f where there is no proc_pid_rusage
(define proc-pid-rusage
  (and (eq? (system-type 'os) 'macosx) (get-ffi-obj "proc_pid_rusage" #f (_fun _int _int _pointer -> _int))))
(define (counters pid)
  (cond
    [proc-pid-rusage
     (define buf (malloc 1024 'raw))
     (unless (zero? (proc-pid-rusage pid 4 buf)) (error 'cpu "proc_pid_rusage failed for ~a" pid))
     (begin0 (values (ptr-ref buf _uint64 'abs (+ 16 (* 8 29))) (ptr-ref buf _uint64 'abs (+ 16 (* 8 30))))
             (free buf))]
    [else (values #f #f)]))

;; runs a subprocess to completion, at most limit seconds; its stdout
(define (run/limit limit args)
  (define-values (sp out in err) (apply subprocess #f #f 'stdout args))
  (close-output-port in)
  (define result (box ""))
  (define reader (thread (lambda () (set-box! result (port->string out)))))
  (unless (sync/timeout limit sp)
    (subprocess-kill sp #t)
    (error 'cpu "timed out: ~s" args))
  (thread-wait reader)
  (close-input-port out)
  (unbox result))

(define (loadgen-run path seconds warmup)
  (define out (run/limit (+ seconds warmup 30)
                         (append (list loadgen "-addr" (format "127.0.0.1:~a" port) "-mode" "http" "-path" path
                                       "-c" "50" "-d" (format "~as" seconds) "-warmup" (format "~as" warmup))
                                 (if tls? (list "-tls" "-ca" (certs "ca.crt")) '())
                                 (if close? (list "-close") '()))))
  (define line (last (string-split out "\n")))
  (define (field name rx) (string->number (cadr (or (regexp-match rx line) (error 'cpu "no ~a in ~s" name line)))))
  (values (field "requests" #rx"\"requests\":([0-9]+)") (field "seconds" #rx"\"seconds\":([0-9.]+)")))

(define (run-one s path)
  (define env (environment-variables-copy (current-environment-variables)))
  (when (base-dir s)
    (environment-variables-set! env #"PLTCOLLECTS"
                                (bytes-append (string->bytes/utf-8 (base-dir s)) #":"
                                              (or (environment-variables-ref env #"PLTCOLLECTS") #""))))
  (define var (regexp-match #rx"^nethttp:(.+)$" (symbol->string s)))
  (when var (environment-variables-set! env (string->bytes/utf-8 (cadr var)) #"1"))
  (define-values (sp out in err)
    (parameterize ([current-environment-variables env])
      (apply subprocess #f #f (current-error-port) (server-command s))))
  (close-output-port in)
  (dynamic-wind
   void
   (lambda ()
     (define ready (sync/timeout 30 (read-line-evt out)))
     (unless (string? ready) (error 'cpu "~a did not start" s))
     (thread (lambda () (copy-port out (open-output-nowhere))))
     (sleep 1)
     (loadgen-run path 2 0)                      ; warm-up
     (define-values (u0 t0) (ps-times (subprocess-pid sp)))
     (define-values (i0 c0) (counters (subprocess-pid sp)))
     (define-values (n secs) (loadgen-run path 8 0))
     (define-values (i1 c1) (counters (subprocess-pid sp)))
     (define-values (u1 t1) (ps-times (subprocess-pid sp)))
     (list 'run s path (string->symbol (string-append (if tls? "tls" "tcp") (if close? "-close" ""))) n secs (exact-round (/ n secs))
           (exact-round (/ (* (- u1 u0) 1e7) n)) (exact-round (/ (* (- t1 t0) 1e7) n))
           (and i0 (exact-round (/ (- i1 i0) n))) (and c0 (exact-round (/ (- c1 c0) n)))))
   (lambda () (subprocess-kill sp #t) (subprocess-wait sp))))

(module+ main
  (define args (cdr (vector->list (current-command-line-arguments))))
  (define report (car args))
  (define runs (string->number (cadr args)))
  (define path (caddr args))
  (define servers (map string->symbol (cdddr args)))
  (define records
    (for*/list ([i (in-range runs)] [s (in-list servers)])
      (define r (run-one s path))
      (with-output-to-file report #:exists 'append (lambda () (write r) (newline)))
      (printf "~s\n" r)
      r))
  (define (median xs) (list-ref (sort xs <) (quotient (length xs) 2)))
  (for ([s (in-list servers)])
    (define rs (filter (lambda (r) (eq? (cadr r) s)) records))
    (define (med k) (let ([xs (map (lambda (r) (list-ref r k)) rs)]) (and (andmap values xs) (median xs))))
    (printf "~a ~a: rps ~a  user ~a ns  total ~a ns  instructions ~a  cycles ~a  (median of ~a)\n" s path
            (med 6) (med 7) (med 8) (med 9) (med 10) (length rs))))
