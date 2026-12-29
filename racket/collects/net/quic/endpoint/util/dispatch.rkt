#lang racket/base
;; What an endpoint needs to know of a datagram before it has a connection for it (RFC 9000 §5.2,
;; RFC 8999): which connection ID it is for, and whether it can start a connection.

(require "../../wire/util/packet.rkt")

(provide datagram-kind)

;; Returns (values kind dcid):
;;   'short       a short header packet (dcid: the first cid-length bytes after the first byte)
;;   'initial     a version 1 Initial packet
;;   'long        another version 1 long header packet
;;   'other-version  a long header of a version other than 1 (a server may answer with version negotiation)
;;   'version-negotiation
;;   #f           not a QUIC packet we can use (dcid #f)
(define (datagram-kind bs cid-length)
  (cond
    [(zero? (bytes-length bs)) (values #f #f)]
    [(zero? (bitwise-and (bytes-ref bs 0) #x80))
     (if (>= (bytes-length bs) (+ 1 cid-length))
         (values 'short (subbytes bs 1 (+ 1 cid-length)))
         (values #f #f))]
    [else
     (define-values (h next)
       (with-handlers ([exn:fail? (lambda (e) (values #f #f))])
         (parse-packet bs 0 (bytes-length bs) #:short-dcid-length cid-length)))
     (cond
       [(not h) (values #f #f)]
       [(version-negotiation? h) (values 'version-negotiation (version-negotiation-dcid h))]
       [(unsupported-version? h) (values 'other-version (unsupported-version-dcid h))]
       [(retry? h) (values 'long (retry-dcid h))]
       [(eq? (long-header-type h) 'initial) (values 'initial (long-header-dcid h))]
       [else (values 'long (long-header-dcid h))])]))
