#lang racket/base
;; The transport interfaces: how the server gets connections and their bytes, whatever carries them
;; (TCP, TLS over TCP, any pair of Racket ports). Structs of procedures and values; components build
;; them, the server takes them as arguments.

(provide (struct-out http-transport)
         (struct-out http-pending-connection)
         (struct-out http-listener)
         (struct-out http-records)
         (struct-out http-poll-set))

;; An open connection.
;; in, out: Racket ports carrying the HTTP bytes (plaintext after TLS). out is unbuffered or flushed
;;   by its writer; the server writes with write-bytes-avail-evt and a deadline.
;; close: () -> void: orderly close (TLS close_notify, then the transport)
;; abandon: () -> void: close at once, without waiting for anything to be sent, also while another
;;   thread is in close. Both may be called again, in any order, and then return without waiting
;; peer-host, peer-port: the peer's address as text and its port, or #f
;; tls: #f, or an immutable hash with 'alpn, 'cipher, 'group, 'resumed? (values or #f)
;; records: #f, or an http-records when in and out are not the ports of the socket, but the server can
;;   move the bytes without them
(struct http-transport (in out close abandon peer-host peer-port tls records)
  #:sealed)

;; How an event loop (README, "H21") or the connection's thread ("H22") moves the bytes of a connection
;; whose socket carries TLS records without in and out: it borrows the connection, reads and writes the
;; socket itself, and turns ciphertext into plaintext and back.
;; socket-in, socket-out: the TCP ports
;; enter!: -> whether the caller may have the connection now; from then until leave!, only the borrower
;;   uses it. Not when input has been read and not taken from the in port. In an ordinary thread.
;;   A thread that has it may pass it on to a loop, which then calls leave!
;; open!: bytes n dest -> (values k more?): takes the first n bytes, just read from the socket, and
;;   puts the k bytes of plaintext that are complete now into dest. more?: the connection needs what
;;   only its ports do (its end, a failure, an answer to the peer), after these k bytes
;; seal!: bytes start end box at -> puts the ciphertext of [start, end) at `at` in the bytes in the box,
;;   which it replaces when they are too short, keeping what is before `at`. -> where the ciphertext
;;   ends, or #f when the connection failed
;;   open! and seal!: in the borrower's thread, which may be a parallel one; without blocking
;; leave!: ciphertext -> void: the borrower is done with the connection, and in and out work again; the
;;   ciphertext, which the borrower could not send, goes before anything else. In an ordinary thread;
;;   does nothing when nobody has the connection
;; input-limit: the largest n for open!; open-room: the length that its dest needs
;; input: bytes of length input-limit, the borrower's to read the socket into
(struct http-records (socket-in socket-out enter! open! seal! leave! input-limit open-room input)
  #:sealed)

;; An accepted connection before any protocol work: the listener's accept loop decides (connection
;; limits) before the TLS handshake runs.
;; start: () -> http-transport, run in the connection's own thread (it performs the TLS handshake and
;;   raises when that fails); abandon: () -> void, for a connection that is refused
(struct http-pending-connection (peer-host peer-port start abandon)
  #:sealed)

;; accept-evt: an event whose result is an http-pending-connection; the ports it creates belong to the
;;   custodian current at the sync, so shutting that custodian down closes them however the connection
;;   ended. (Not the custodian current when the listener was made: tcp-accept-evt takes the one current
;;   when it is called, hence the guard-evt in the listeners.)
;; close: () -> void: stop listening
;; port: the local port number listened on
(struct http-listener (accept-evt close port)
  #:sealed)

;; Connections that one thread waits for and reads (README, "H19"), an ordinary or a parallel one
;; ("H20"). A connection in the set is named by a key, a small natural number, unique among those in it.
;; key: input-port -> the key of its connection, or #f when no set can hold it; the port holds no
;;   input, and is not read until the connection is removed. In an ordinary thread, before add!
;; add!: key -> whether the connection is now in the set
;; remove!: key -> void, before the connection is closed or its port is read
;; poll!: -> the number n of connections with input (or its end), without blocking
;; ready: i -> the key of the i-th of them, i < n, until the next poll!
;; read!: key bytes -> the number of bytes read, 0 for nothing now, eof, or 'error (the connection is
;;   broken); without blocking
;; wait!: ms (-> any) -> n, as poll!, once there is input, or once the procedure, which must be quick,
;;   returns a true value, or ms milliseconds later; n may be 0, also earlier than that
;; wake!: -> void: makes a wait look at its procedure again; from any thread
;; add!, remove! and read! may be called in atomic mode, so they raise nothing and use no thread's help
(struct http-poll-set (key add! remove! poll! ready read! wait! wake!)
  #:sealed)
