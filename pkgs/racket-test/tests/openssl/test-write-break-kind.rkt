#lang racket/base

;; A break of kind terminate or hang-up that interrupts a blocking write to
;; an SSL output port after some of the write was sealed reaches the writer
;; with its kind. The port re-posts the break so that the accepted bytes are
;; reported; the re-posted break used to be a plain one, so a terminate
;; request arrived as exn:break. The peer receives exactly what was sealed:
;; the first chunk (WRITE-CHUNK, 64 KiB) of a larger write, or all of a
;; smaller one.

(require racket/port
         openssl)

(define pem (collection-file-path "test.pem" "openssl"))
(define WRITE-CHUNK 65536)
(define prefill-byte 65)
(define payload-byte 66)
(define marker-byte 90)

;; -> (values writer-outcome peer-payload-bytes blocked?)
(define (interrupted-write size kind)
  (define-values (c->s-in c->s-out) (make-pipe 65536))
  (define-values (s->c-in s->c-out) (make-pipe 65536))
  (define ch (make-channel))
  (thread (lambda ()
            (define ctx (ssl-make-server-context 'auto))
            (ssl-load-certificate-chain! ctx pem)
            (ssl-load-private-key! ctx pem)
            (define-values (r w) (ports->ssl-ports c->s-in s->c-out #:mode 'accept #:context ctx))
            (channel-put ch r)))
  (define-values (cr cw)
    (ports->ssl-ports s->c-in c->s-out #:mode 'connect #:context (ssl-make-client-context 'auto)))
  (define sr (channel-get ch))
  ;; leave the transport a little room: the write's first chunk is sealed,
  ;; then its records wait for the peer, which does not read yet
  (let loop ()
    (define free (- 65536 (pipe-content-length c->s-in)))
    (when (> free 600)
      (write-bytes (make-bytes (max 1 (- free 300)) prefill-byte) cw)
      (flush-output cw)
      (loop)))
  (define outcome (box #f))
  (define writer
    (thread (lambda ()
              (with-handlers ([exn:break:terminate? (lambda (e) (set-box! outcome 'terminate))]
                              [exn:break:hang-up? (lambda (e) (set-box! outcome 'hang-up))]
                              [exn:break? (lambda (e) (set-box! outcome 'break))])
                (write-bytes (make-bytes size payload-byte) cw)
                ;; on CS the break may come after write-bytes returned
                (let spin () (sleep 0.01) (spin))))))
  (sleep 0.5)
  (define blocked? (not (thread-dead? writer)))
  (break-thread writer kind)
  (sync/timeout 10 writer)
  (thread (lambda () (write-bytes (bytes marker-byte) cw) (flush-output cw)))
  (define got
    (let loop ([n 0])
      (define b (read-byte sr))
      (cond
        [(eof-object? b) (list 'eof n)]
        [(= b payload-byte) (loop (add1 n))]
        [(= b prefill-byte) (loop n)]
        [(= b marker-byte) n]
        [else (list 'unexpected b n)])))
  (values (unbox outcome) got blocked?))

(module+ test
  (require rackunit)
  (module config racket/base
    (provide timeout)
    (define timeout 300))
  (for* ([kind (in-list '(terminate hang-up))]
         [size (in-list (list 1000 (* 3 WRITE-CHUNK)))])
    (define-values (outcome got blocked?) (interrupted-write size kind))
    (test-case (format "~a during a ~a-byte write" kind size)
      (check-true blocked? "the write did not block")
      (check-equal? outcome kind)
      (check-equal? got (min size WRITE-CHUNK)))))
