#lang racket/base

;; A break sent to a thread that is blocked in a write to an SSL output
;; port (the peer is not reading) reaches the thread as exn:break, as it
;; does for a write blocked on a TCP port or a pipe; the process goes on,
;; and so does the connection: the records that had been made but not
;; written when the break came go out ahead of the next write, and the rest
;; of the interrupted write is not sent.
;;
;; Each case runs in a child process, because the failure this guards
;; against is the whole process exiting ("terminated in atomic mode"): a
;; write that ignored the break kept waiting on the transport's event with
;; breaks disabled, which the runtime does not survive when that event is a
;; bounded pipe's.

(require racket/port
         racket/tcp
         openssl)

(define pem (collection-file-path "test.pem" "openssl"))
(define (server-ctx)
  (define ctx (ssl-make-server-context 'auto))
  (ssl-load-certificate-chain! ctx pem)
  (ssl-load-private-key! ctx pem)
  ctx)

;; -> (values client-in client-out server-in server-out)
(define (connect transport protocol)
  (define ch (make-channel))
  (define (accept i o)
    (thread (lambda ()
              (define-values (r w) (ports->ssl-ports i o #:mode 'accept #:context (server-ctx)))
              (channel-put ch (cons r w)))))
  (define-values (cr cw)
    (case transport
      [("pipe")
       (define-values (c->s-in c->s-out) (make-pipe 65536))
       (define-values (s->c-in s->c-out) (make-pipe 65536))
       (accept c->s-in s->c-out)
       (ports->ssl-ports s->c-in c->s-out #:mode 'connect #:context (ssl-make-client-context protocol))]
      [else
       (define l (tcp-listen 0 4 #t "127.0.0.1"))
       (define-values (a port b c) (tcp-addresses l #t))
       (thread (lambda () (define-values (i o) (tcp-accept l)) (accept i o)))
       (define-values (i o) (tcp-connect "127.0.0.1" port))
       (begin0 (ports->ssl-ports i o #:mode 'connect #:context (ssl-make-client-context protocol))
         (tcp-close l))]))
  (define s (channel-get ch))
  (values cr cw (car s) (cdr s)))

;; the child: prints one line per fact; the parent checks them all
(define (child transport protocol)
  (define-values (cr cw sr sw) (connect transport (string->symbol protocol)))
  (define total (* 24 1024 1024))       ; more than a TCP connection on the loopback buffers
  (define saw (box 'nothing))
  (define writer
    (thread (lambda ()
              (with-handlers ([exn:break? (lambda (e) (set-box! saw 'break))]
                              [(lambda (e) #t) (lambda (e) (set-box! saw (if (exn? e) (exn-message e) e)))])
                (write-bytes (make-bytes total 66) cw)
                (flush-output cw)
                (set-box! saw 'returned)))))
  (sleep 1)
  (printf "writer blocked: ~a\n" (not (thread-dead? writer)))
  (break-thread writer)
  (define ended? (and (sync/timeout 10 writer) #t))
  (printf "writer ended: ~a\n" ended?)
  (printf "writer saw: ~a\n" (unbox saw))
  ;; the connection after the break: another write, then the peer reads
  ;; everything; the stream must decrypt, and be the interrupted write's
  ;; bytes (some whole number of them) followed by the new ones
  (define tail #"the end")
  (define second (thread (lambda () (write-bytes tail cw) (flush-output cw))))
  (define got
    (let ([ch (make-channel)])
      (thread (lambda ()
                (channel-put ch (with-handlers ([exn:fail? (lambda (e) (exn-message e))])
                                  (define buf (make-bytes 65536))
                                  ;; `last`: the newest bytes, as many as the tail has
                                  (let loop ([count 0] [last #""])
                                    (define n (read-bytes-avail! buf sr))
                                    (cond
                                      [(eof-object? n) (format "end of stream after ~a bytes" count)]
                                      [else
                                       (define keep (bytes-append last (subbytes buf 0 n)))
                                       (define end (subbytes keep (max 0 (- (bytes-length keep) (bytes-length tail)))))
                                       (cond
                                         [(equal? end tail)
                                          (if (for/and ([b (in-bytes keep 0 (- (bytes-length keep) (bytes-length tail)))]) (= b 66))
                                              (+ count n)
                                              "unexpected byte ahead of the tail")]
                                         [(for/or ([b (in-bytes keep 0 (max 0 (- (bytes-length keep) (bytes-length tail))))]) (not (= b 66)))
                                          "unexpected byte in the stream"]
                                         [else (loop (+ count n) end)])]))))))
      (sync/timeout 30 ch)))
  (eprintf "peer read ~s bytes of ~a\n" got total)
  (printf "peer read: ~a\n"
          (cond
            [(not got) "timeout"]
            [(string? got) got]
            ;; what the transport had taken when the break came, at most
            ;; one more chunk of the write, and the tail: not the whole write
            [(< (bytes-length tail) got total) "interrupted data, then the tail"]
            [else (format "~s bytes" got)]))
  (printf "process alive\n"))

(module+ main
  (define args (current-command-line-arguments))
  (child (vector-ref args 0) (vector-ref args 1)))

(module+ test
  (require rackunit
           racket/runtime-path
           racket/string
           compiler/find-exe)
  (define-runtime-path this-file "test-write-break.rkt")
  (define (run-child transport protocol)
    (define out (open-output-string))
    (define err (open-output-string))
    (define-values (sp sp-out sp-in sp-err)
      (subprocess #f #f #f (find-exe) (path->string this-file) transport protocol))
    (close-output-port sp-in)
    (define copier (thread (lambda () (copy-port sp-out out))))
    (define err-copier (thread (lambda () (copy-port sp-err err))))
    (define done? (sync/timeout 120 sp))
    (unless done? (subprocess-kill sp #t))
    (subprocess-wait sp)
    (thread-wait copier)
    (thread-wait err-copier)
    (close-input-port sp-out)
    (close-input-port sp-err)
    ;; the child's progress lines (how much the peer read), for the log
    (printf "~a ~a: ~a" transport protocol (get-output-string err))
    (values (and done? (subprocess-status sp)) (get-output-string out)))
  (for* ([transport (in-list '("pipe" "tcp"))]
         [protocol (in-list '("tls13" "tls12"))])
    (define-values (status output) (run-child transport protocol))
    (define what (format "~a ~a:\n~a" transport protocol output))
    (check-equal? status 0 what)
    (check-equal? (string-split output "\n")
                  '("writer blocked: #t"
                    "writer ended: #t"
                    "writer saw: break"
                    "peer read: interrupted data, then the tail"
                    "process alive")
                  what)))
