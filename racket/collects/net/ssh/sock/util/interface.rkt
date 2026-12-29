#lang racket/base
;; Byte streams and how to get them, whatever carries them (TCP, Unix sockets, SSH channels). Components
;; build these values; clients, servers and forwarders take them as arguments.

(provide (struct-out ssh-stream)
         (struct-out ssh-dialer)
         (struct-out ssh-listener))

;; in, out: Racket ports; closing out tells the other side that no more comes (EOF), while in stays open
;; close: -> void, ends both directions; what is written already still goes out, without waiting for it
;; abandon: -> void, likewise, but at once; peer: (cons host port) as text and number, a path, or #f
(struct ssh-stream (in out close abandon peer))
;; connect: address -> ssh-stream, or an exception. address: (cons host port), or a path (string) of a
;; Unix socket. The ports belong to the custodian current at the call
(struct ssh-dialer (connect))
;; accept-evt: an event whose result is an ssh-stream. It raises an exception when one connection could not be taken;
;; the listener goes on. close: -> void; address: as above, with the actual port
;; closed-evt: ready from when the listener is closed, by whatever; no more streams come then. When the SSH connection that a
;; listener depends on has ended, accept-evt still gives those that came before
(struct ssh-listener (accept-evt close address closed-evt))
