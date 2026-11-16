#lang racket/base
;; Interop with public HTTP/3 servers (network access; run only when PLT_QUIC_INTEROP is set): the
;; client completes the QUIC handshake with ALPN h3 and reads the server's HTTP/3 control stream up
;; to its SETTINGS frame (RFC 9114 6.2.1, 7.2.4). No HTTP/3 beyond that.
;;
;; ECN ends 'failed with (no-counts initial 1) against these three, as RFC 9000 13.4.2.1 requires:
;; their ACK frames never carry ECN counts. Checked 2026-11-16: nginx writes only ACK type 0x02
;; (ngx_quic_create_ack in src/event/quic/ngx_event_quic_transport.c); Cloudflare quiche sends
;; `ecn_counts: None, // sending ECN is not supported at this time` (quiche/src/lib.rs). From the
;; same host, picoquic (test.privateoctopus.com:4433), ngtcp2 (nghttp2.org:4433) and quic-go
;; (interop.seemann.io) report counts and ECN validates; an ECN traceroute saw ECT(0) intact up to
;; Cloudflare's own network (141.101.72.139).
;; usage: PLT_QUIC_INTEROP=1 racket public.rkt [host ...]

(require racket/list
         openssl/rkttls
         net/quic/wire/util/varint
         net/quic/tls/util/interface
         net/quic/udp/util/interface
         net/quic/udp/component/ffi
         net/quic/crypto/component/rktcrypto
         net/quic/tls/component/rkttls
         net/quic/recovery/util/recovery
         net/quic/conn/util/conn
         net/quic/endpoint/component/endpoint)

(define hosts
  (let ([args (vector->list (current-command-line-arguments))])
    (if (null? args) '("cloudflare-quic.com" "quic.nginx.org" "www.google.com") args)))

;; reads one variable-length integer from a port
(define (read-varint-port in)
  (define b0 (read-byte in))
  (cond
    [(eof-object? b0) b0]
    [else
     (define len (arithmetic-shift 1 (arithmetic-shift b0 -6)))
     (define rest (read-bytes (sub1 len) in))
     (read-varint (make-cursor (bytes-append (bytes b0) rest)))]))

(define (try host)
  (define ep (make-quic-endpoint #:udp (make-ffi-quic-udp) #:crypto (make-rktcrypto-quic-crypto)
                                 #:tls (make-rkttls-quic-tls (rkttls-client-context #:alpn '("h3")))))
  (define t0 (current-inexact-milliseconds))
  (with-handlers ([exn:fail? (lambda (e) (printf "~a: FAIL ~a\n" host (exn-message e)) (quic-endpoint-close ep) #f)])
    (define qc (quic-connect ep host 443 #:timeout 10))
    (define t1 (current-inexact-milliseconds))
    (define info (quic-connection-tls-info qc))
    (printf "~a: handshake in ~a ms, ~a, suite 0x~x, group ~a, peer ~a\n" host (round (- t1 t0))
            (tls-info-alpn info) (tls-info-suite info) (tls-info-group info)
            (udp-address->string (quic-connection-peer qc)))
    ;; the server's unidirectional streams: control (type 0x00), QPACK encoder/decoder (0x02, 0x03)
    (define result (make-channel))
    (thread (lambda ()
              (let loop ([n 0])
                (when (< n 4)
                  (define-values (in out) (quic-connection-accept-stream qc))
                  (define type (read-varint-port in))
                  (if (eqv? type 0)
                      (let* ([frame (read-varint-port in)] [len (read-varint-port in)] [payload (read-bytes len in)])
                        (channel-put result (list frame len payload)))
                      (loop (add1 n)))))))
    (define got (sync/timeout 10 result))
    (cond
      [(and got (= (car got) 4))
       (define c (make-cursor (caddr got)))
       (define settings (let loop ([acc '()]) (if (cursor-done? c) (reverse acc) (loop (cons (cons (read-varint c) (read-varint c)) acc)))))
       (printf "~a: control stream SETTINGS (~a bytes): ~a\n" host (cadr got)
               (for/list ([s settings]) (format "0x~x=~a" (car s) (cdr s))))]
      [else (printf "~a: FAIL no SETTINGS on a control stream (~s)\n" host got)])
    (define r (quic-endpoint-call ep (lambda () (conn-recovery (quic-connection-engine qc)))))
    (printf "~a: rtt ~a ms, ecn ~a~a, max datagram ~a\n" host (round (recovery-smoothed-rtt r)) (recovery-ecn-state r)
            (let ([why (recovery-ecn-failure r)]) (if why (format " ~s" why) ""))
            (recovery-max-datagram-size r))
    (quic-connection-close qc 0 "")
    (sleep 0.2)
    (quic-endpoint-close ep)
    (and got (= (car got) 4))))

(cond
  [(not (getenv "PLT_QUIC_INTEROP")) (printf "public interop: skipped (set PLT_QUIC_INTEROP=1)\n")]
  [else
   (define ok (for/list ([h hosts]) (try h)))
   (printf "public interop: ~a of ~a ok\n" (count values ok) (length ok))
   (unless (andmap values ok) (exit 1))])
