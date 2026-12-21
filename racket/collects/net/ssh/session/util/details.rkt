#lang racket/base
;; What a connection is made of, as the protocol itself states it, so that an application can judge the
;; connection and decide what to do with it. Every field is a fact of this connection; none is advice, and
;; nothing here is left out as too detailed: the lists both sides offered are the messages they sent.
;;
;;   peer: the address of the other end, as the stream gives it
;;   own-version, peer-version: the identification lines, without the line end
;;   own-offer, peer-offer: the KEXINIT each side sent (msg:kexinit of net/ssh/wire/util/message: the cookie,
;;     every list of names in order of preference, and whether a guessed first packet followed), or #f before
;;     the first exchange. What the peer offered but was not agreed on is in here, so a caller can see what the
;;     other end would also have taken.
;;   algorithms: what was agreed (net/ssh/transport/util/transport), each direction on its own, or #f before
;;     the first exchange is complete
;;   host-key: the key the server identified itself with, as ssh-public (a certificate or a plain key), or #f
;;     on the server's own side; host-key-algorithm: the name it was agreed under, which for a certificate
;;     differs from the key's own type
;;   session-id: the exchange hash of the first key exchange, which the signatures of this session are bound to
;;   extensions: what the peer sent in SSH_MSG_EXT_INFO, a hash of name to bytes
;;   strict?: whether both sides agreed to strict key exchange (OpenSSH's kex-strict), which decides whether a
;;     packet may be ignored or inserted before the first keys
;;   config: the transport-config in force, with the limits that rekeying and packet sizes follow
;;   user: the user name that logged in; method: the name of the method that succeeded, as the protocol writes
;;     it ("publickey", "password", "keyboard-interactive", "gssapi-with-mic", "hostbased"), or #f while not
;;     authenticated yet
;;   auth-info: what the check of that method returned, or, when more than one method was needed, the list of
;;     (cons method info) with the last one first
;;   signature: signature-info of the public-key signature that let the user in, so that nothing the signature
;;     carried is lost to the application: a security key's presence and verification flags and its counter,
;;     and a WebAuthn signature's origin, clientData and extension data. #f when the user logged in by another
;;     method, and on the client's own side
;;   notes: what the login reported along the way, newest first
;;   traffic: ssh-traffic, below
(provide (struct-out ssh-details) (struct-out ssh-traffic))

(struct ssh-details (peer own-version peer-version own-offer peer-offer algorithms
                     host-key host-key-algorithm session-id extensions strict? config
                     user method auth-info signature notes traffic)
  #:transparent)

;; What the keys in force have carried each way, as the cipher counted it, and when each direction took them.
;; The two directions change keys at different moments -- a side sends NEWKEYS when it is ready and receives the
;; peer's when the peer is -- so each has its own time and the two can belong to different exchanges. Within one
;; direction the two counts are read together; a read while a packet is being sealed is that packet's bytes
;; behind. The clock is the one net/ssh runs on (current-inexact-monotonic-milliseconds, in seconds), and `at` is
;; when this snapshot was taken, so (- at received-keyed-at) is how long the receiving keys have been in use.
(struct ssh-traffic (sent-bytes sent-packets sent-keyed-at
                     received-bytes received-packets received-keyed-at at) #:transparent)
