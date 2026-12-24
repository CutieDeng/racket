#lang racket/base
;; quic-tls (tls/util/interface.rkt) on rkttls's QUIC mode (racket/src/rkttls, INTERFACE-REQUIREMENTS
;; R10; contract in its include/rkttls.h) through the FFI bindings in openssl/private/rkttls-ffi.rkt.
;; The configuration is an rkttls-context from openssl/rkttls (rkttls-client-context,
;; rkttls-server-context) with ALPN set: QUIC requires an agreed application protocol (RFC 9001 §8.1).
;; A client context's ticket cache resumes later connections made from the same context.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/custodian
         openssl/rkttls
         (submod openssl/rkttls quic)
         openssl/private/rkttls-ffi
         "../util/interface.rkt"
         "../../wire/util/error.rkt")

(provide make-rkttls-quic-tls)

(define (level->int who l)
  (case l
    [(initial) RKTTLS_LEVEL_INITIAL]
    [(0rtt) RKTTLS_LEVEL_EARLY]
    [(handshake) RKTTLS_LEVEL_HANDSHAKE]
    [(1rtt) RKTTLS_LEVEL_APPLICATION]
    [else (raise-argument-error who "(or/c 'initial '0rtt 'handshake '1rtt)" l)]))

(define level-names
  (hasheqv RKTTLS_LEVEL_INITIAL 'initial RKTTLS_LEVEL_EARLY '0rtt
           RKTTLS_LEVEL_HANDSHAKE 'handshake RKTTLS_LEVEL_APPLICATION '1rtt))

(define event-kinds
  (hasheqv RKTTLS_QEV_SET_READ_SECRET 'read-secret
           RKTTLS_QEV_SET_WRITE_SECRET 'write-secret
           RKTTLS_QEV_WRITE_DATA 'write-data
           RKTTLS_QEV_PEER_TRANSPORT_PARAMS 'peer-transport-params
           RKTTLS_QEV_HANDSHAKE_DONE 'handshake-done
           RKTTLS_QEV_EARLY_DATA 'early-data
           RKTTLS_QEV_EARLY_DATA_ACCEPTED 'early-data-accepted
           RKTTLS_QEV_EARLY_DATA_REJECTED 'early-data-rejected))

(define suite-ids (hash #"TLS_AES_128_GCM_SHA256" #x1301 #"TLS_AES_256_GCM_SHA384" #x1302
                        #"TLS_CHACHA20_POLY1305_SHA256" #x1303))

(define (make-rkttls-quic-tls ctx)
  (unless rkttls-available?
    (raise (exn:fail:unsupported "make-rkttls-quic-tls: librkttls is not available in this Racket"
                                 (current-continuation-marks))))
  (unless (rkttls-context? ctx) (raise-argument-error 'make-rkttls-quic-tls "rkttls-context?" ctx))
  (quic-tls (rkttls-context-role ctx)
            (lambda (#:server-name [server-name #f]
                     #:transport-params tp
                     #:early-data? [early? #f]
                     #:early-data-context [early-context #f])
              (new-session ctx server-name tp early? early-context))))

;; the connection's state; t is #f once freed (close, custodian shutdown, or finalization)
;; unregister: drops the custodian registration, or #f. ctx: the rkttls-context, held here so the C
;; context stays alive as long as the connection is reachable (a reference such as `(void ctx)` in the
;; finalizer would not do: the compiler drops it, and the closure no longer holds ctx).
(struct state ([t #:mutable] event [unregister #:mutable] ctx))

(define (new-session ctx server-name tp early? early-context)
  (define who 'new-session)
  (unless (bytes? tp) (raise-argument-error who "bytes?" tp))
  (define client? (eq? 'client (rkttls-context-role ctx)))
  (define st (state #f (make-rkttls_quic_event 0 0 0 #f 0) #f ctx))
  ;; freed when the current custodian shuts down or when `st` becomes unreachable (rkttls_free does
  ;; not touch the context, so the order of the two finalizers does not matter)
  (call-as-atomic
   (lambda ()
     (define t (rkttls_new_quic (rkttls-context-ptr ctx) (and client? server-name)))
     (when t
       (set-state-t! st t)
       (register-finalizer-and-custodian-shutdown
        st (lambda (st) (free!/atomic st))
        #:custodian-available (lambda (unregister) (set-state-unregister! st unregister))))))
  (unless (state-t st) (raise-quic-error INTERNAL_ERROR #f "TLS: cannot create a QUIC connection (out of memory, or no ALPN)"))
  (define (call who f) ; f: t -> result, run atomically against a concurrent free
    (call-as-atomic
     (lambda ()
       (define t (state-t st))
       (unless t (raise-arguments-error who "TLS session already closed"))
       (f t))))
  (define (check who t r frame-type)
    (unless (= r RKTTLS_OK)
      (define alert (rkttls_alert_sent t))
      (define msg (bytes->string/utf-8 (or (rkttls_error_string t) #"failed") #\uFFFD))
      (raise-quic-error (if (>= alert 0) (crypto-error-code alert) INTERNAL_ERROR) frame-type "TLS: ~a" msg)))
  (call who (lambda (t)
              (check who t (rkttls_quic_set_transport_params t tp (bytes-length tp)) #f)
              (when early? (check who t (rkttls_quic_set_early_data t 1) #f))
              (when (and early-context (not client?))
                (check who t (rkttls_quic_set_early_data_context t early-context (bytes-length early-context)) #f))))
  (tls-session
   (lambda () (call 'start (lambda (t) (check 'start t (rkttls_quic_start t) #f))))
   (lambda (level data)
     (define l (level->int 'input level))
     (unless (bytes? data) (raise-argument-error 'input "bytes?" data))
     (call 'input (lambda (t) (check 'input t (rkttls_quic_input t l data (bytes-length data)) #x06))))
   (lambda ()
     (call 'next-event
           (lambda (t)
             (define ev (state-event st))
             (and (= 1 (rkttls_quic_next_event t ev))
                  (let* ([kind (hash-ref event-kinds (rkttls_quic_event-kind ev))]
                         [len (rkttls_quic_event-len ev)]
                         [data (and (rkttls_quic_event-data ev)
                                    (let ([bs (make-bytes len)])
                                      (memcpy bs (rkttls_quic_event-data ev) len)
                                      bs))]
                         [suite (rkttls_quic_event-suite ev)])
                    (tls-event kind
                               (and (memq kind '(read-secret write-secret write-data)) (hash-ref level-names (rkttls_quic_event-level ev)))
                               (and (memq kind '(read-secret write-secret early-data)) suite)
                               data))))))
   (lambda (data)
     (unless (bytes? data) (raise-argument-error 'set-session-data "bytes?" data))
     (call 'set-session-data (lambda (t) (check 'set-session-data t (rkttls_quic_set_session_data t data (bytes-length data)) #f))))
   (lambda ()
     (call 'info
           (lambda (t)
             (define (str b) (and b (bytes->string/utf-8 b #\uFFFD)))
             (tls-info (str (rkttls_alpn_selected t))
                       (hash-ref suite-ids (rkttls_cipher_name t) #f)
                       (str (rkttls_group_name t))
                       (= 1 (rkttls_resumed t))))))
   (lambda ()
     (call-as-atomic (lambda () (free!/atomic st)))
     (define unregister (state-unregister st))
     (when unregister
       (set-state-unregister! st #f)
       (unregister st)))))

(define (free!/atomic st)
  (define t (state-t st))
  (when t
    (set-state-t! st #f)
    (rkttls_free t)))
