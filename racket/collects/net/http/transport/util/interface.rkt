#lang racket/base
;; The transport interfaces: how the server gets connections and their bytes, whatever carries them
;; (TCP, TLS over TCP, any pair of Racket ports). Structs of procedures and values; components build
;; them, the server takes them as arguments.

(provide (struct-out http-transport)
         (struct-out http-pending-connection)
         (struct-out http-listener))

;; An open connection.
;; in, out: Racket ports carrying the HTTP bytes (plaintext after TLS). out is unbuffered or flushed
;;   by its writer; the server writes with write-bytes-avail-evt and a deadline.
;; close: () -> void: orderly close (TLS close_notify, then the transport)
;; abandon: () -> void: close at once, without waiting for anything to be sent, also while another
;;   thread is in close. Both may be called again, in any order, and then return without waiting
;; peer-host, peer-port: the peer's address as text and its port, or #f
;; tls: #f, or an immutable hash with 'alpn, 'cipher, 'group, 'resumed? (values or #f)
(struct http-transport (in out close abandon peer-host peer-port tls))

;; An accepted connection before any protocol work: the listener's accept loop decides (connection
;; limits) before the TLS handshake runs.
;; start: () -> http-transport, run in the connection's own thread (it performs the TLS handshake and
;;   raises when that fails); abandon: () -> void, for a connection that is refused
(struct http-pending-connection (peer-host peer-port start abandon))

;; accept-evt: an event whose result is an http-pending-connection; the ports it creates belong to the
;;   custodian current at the sync, so shutting that custodian down closes them however the connection
;;   ended. (Not the custodian current when the listener was made: tcp-accept-evt takes the one current
;;   when it is called, hence the guard-evt in the listeners.)
;; close: () -> void: stop listening
;; port: the local port number listened on
(struct http-listener (accept-evt close port))
