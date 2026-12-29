#lang racket/base
;; The SSH transport protocol (RFC 4253) for either side, without I/O: identification lines, key
;; exchange and re-exchange, packets, compression.
;;
;; The caller passes received bytes to transport-receive!, then calls transport-next! until it returns
;; #f; it returns the payloads meant for the layers above and the events below. Bytes to send come from
;; transport-take-output!; transport-next! itself produces output (its part of a key exchange, answers),
;; so take it again after transport-next! has returned #f and before waiting for input. Time is seconds
;; as a real number from any monotonic origin.
;;
;; Events:
;;  transport-host-key: the server proved that it holds this key. Nothing more is processed, and
;;    nothing of the layers above is sent, until the caller answers with transport-accept-host-key!
;;    (or gives up). Asked again after a re-exchange only when the server shows a different key.
;;  transport-ready: the first key exchange is complete in both directions.
;;  transport-disconnected: the peer sent SSH_MSG_DISCONNECT.
;;
;; Failures raise exn:fail:ssh with a reason code; the caller then calls transport-disconnect!, sends
;; what transport-take-output! gives, and closes.
;;
;; While keys are being exchanged, payloads given to transport-send! wait in a queue (RFC 4253 §9
;; allows only key exchange messages between KEXINIT and NEWKEYS); transport-queued counts their bytes
;; together with the output not yet taken, for backpressure.
;;
;; Strict key exchange (OpenSSH PROTOCOL §1.9, against CVE-2023-48795) is always offered. When the
;; peer offers it too, the first exchange may contain nothing but its own messages, and sequence
;; numbers restart at every NEWKEYS.

(require racket/list
         racket/string
         "config.rkt"
         "../../crypto/util/interface.rkt"
         "../../crypto/util/packet.rkt"
         "../../crypto/util/kdf.rkt"
         "../../key/util/public.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/message.rkt"
         "../../zlib/util/zlib.rkt")

(provide (struct-out host-identity)
         (struct-out transport-host-key)
         (struct-out transport-ready)
         (struct-out transport-disconnected)
         (struct-out algorithms)
         make-transport
         transport?
         transport-role
         user-signature-names
         advertised-signature-names
         transport-receive!
         transport-next!
         transport-accept-host-key!
         transport-send!
         transport-unimplemented!
         transport-take-output!
         transport-queued
         transport-rekey!
         transport-deadline
         transport-timeout!
         transport-disconnect!
         transport-authenticated!
         transport-session-id
         transport-algorithms
         transport-configuration
         transport-own-version
         transport-peer-version
         transport-own-offer
         transport-peer-offer
         transport-accepted-key
         transport-counters
         transport-peer-extensions
         transport-full?
         transport-strict?
         transport-exchanging?)

;; A key a server identifies itself with. public: ssh-public (a certificate or a plain key);
;; sign: algorithm-name bytes -> signature blob
(struct host-identity (public sign))

(struct transport-host-key (public algorithm) #:transparent)
(struct transport-ready (algorithms) #:transparent)
(struct transport-disconnected (code description) #:transparent)

;; the agreed names; c2s and s2c separately, a MAC is #f when the cipher authenticates. group-bits is the
;; size of the prime the group exchange settled on, and #f for every other exchange, whose group, if it
;; has one, its name fixes; it is known only once the exchange is through, so it is #f until then.
(struct algorithms (kex host-key cipher-c2s cipher-s2c mac-c2s mac-s2c compression-c2s compression-s2c
                        [group-bits #:mutable])
  #:transparent)

;; in[in-start, in-end): received and not yet processed. peer-version, own-version: identification
;; lines without the line end. phase:
;;   'version    waiting for the peer's identification
;;   'idle       no exchange running
;;   'kexinit    our KEXINIT is out, the peer's is awaited
;;   'exchange   KEXINITs are exchanged; client: awaits the reply, server: awaits the client's value
;;   'host-key   client: the caller decides about the host key
;;   'newkeys    our NEWKEYS is out, the peer's is awaited
(struct transport
  (role cfg crypto identities signature-names
   [in #:mutable] [in-start #:mutable] [in-end #:mutable] [banner #:mutable]
   [out #:mutable]                      ; list of byte strings, newest first
   [out-size #:mutable]
   [queue #:mutable]                    ; payloads that wait for the exchange, newest first
   [queue-size #:mutable]
   own-version [peer-version #:mutable]
   [phase #:mutable]
   [recv #:mutable] [send #:mutable]    ; directions
   [recv-seq #:mutable] [send-seq #:mutable] [last-seq #:mutable]
   [body-length #:mutable]              ; of the packet being received, once known
   [own-kexinit #:mutable] [peer-kexinit #:mutable]
   [own-offer #:mutable] [peer-offer #:mutable]   ; the two payloads of the exchange in force, kept for the caller
   [skip-guess? #:mutable]              ; ignore the next key exchange message: the peer guessed wrong
   [agreed #:mutable] [next-algorithms #:mutable]
   [private #:mutable] [public #:mutable]     ; our values in the running exchange
   [gex #:mutable]                      ; gex-state while a group exchange runs, else #f
   [next-recv #:mutable]                ; procedure -> direction, for the peer's NEWKEYS
   [next-host-key #:mutable] [accepted #:mutable]     ; ssh-public: awaiting the caller, accepted
   [next-send #:mutable]                ; procedure -> direction, for our NEWKEYS
   [session-id #:mutable] [open? #:mutable]
   [strict? #:mutable]
   [extensions #:mutable]
   [authenticated? #:mutable] [deflater #:mutable] [inflater #:mutable]
   [keyed-at #:mutable]                 ; when the receive direction took its keys; the rekey limits go by it
   [send-keyed-at #:mutable]            ; when the send direction took its: our NEWKEYS, which is a different moment
   [closed? #:mutable]))

;; identities: a server's host-identity list; signature-names: the signature algorithms a server accepts from users,
;; without the certificate forms, which it tells the client
(define (make-transport role config crypto now #:identities [identities '()] #:signature-names [signature-names user-signature-names])
  (unless (memq role '(client server)) (raise-argument-error 'make-transport "(or/c 'client 'server)" role))
  (when (and (eq? role 'server) (null? identities)) (raise-arguments-error 'make-transport "a server needs a host key"))
  (define version (string->bytes/latin-1 (string-append "SSH-2.0-" (transport-config-software config))))
  (define t (transport role config crypto identities signature-names
                       (make-bytes 4096) 0 0 0 '() 0 '() 0 version #f 'version
                       (plain-direction crypto) (plain-direction crypto) 0 0 0 #f
                       #f #f #f #f #f #f #f #f #f #f #f #f #f #f #f #f #f (hash) #f #f #f now now #f))
  (emit! t (bytes-append version #"\r\n"))
  t)

;; A group exchange in progress (RFC 4419): the sizes the client asked for, the group the server served
;; (#f until its SSH_MSG_KEX_DH_GEX_GROUP), and whether the request was the superseded one-number form,
;; which the exchange hash records as that number alone.
(struct gex-state (min preferred max [prime #:mutable] [generator #:mutable] old?))

(define (server? t) (eq? 'server (transport-role t)))
(define (protocol-error fmt . args) (apply ssh-fail DISCONNECT-PROTOCOL-ERROR fmt args))

;; the algorithms in use, or #f before the first exchange is complete
(define (transport-algorithms t) (transport-agreed t))

;; ---- what this connection is made of, for an application that judges it (session/util/details.rkt)

(define (transport-configuration t) (transport-cfg t))
;; transport-own-offer, transport-peer-offer: the KEXINIT payload each side sent for the keys in force, as it came,
;; or #f before the first exchange; they change when the algorithms they produced do, not when the exchange starts
;; transport-accepted-key: the host key this side accepted, or #f (a server does not check one)
(define (transport-accepted-key t) (transport-accepted t))
;; What the keys in force have carried, as the cipher counted it, and when each direction took them. Each direction
;; is read once, so its two counts belong together; the cipher counts a packet before its bytes, so a read while one
;; is being sealed is that packet's bytes behind. The two directions change keys at different moments (RFC 4253 §7.3),
;; so each has its own time and the pair can straddle an exchange.
(define (transport-counters t)
  (define s (transport-send t))
  (define r (transport-recv t))
  (values (direction-bytes s) (direction-packets s) (transport-send-keyed-at t)
          (direction-bytes r) (direction-packets r) (transport-keyed-at t)))

;; ================================ output

(define (emit! t bs)
  (set-transport-out! t (cons bs (transport-out t)))
  (set-transport-out-size! t (+ (transport-out-size t) (bytes-length bs))))

;; everything ready to be sent, or #f
(define (transport-take-output! t)
  (define l (transport-out t))
  (cond
    [(null? l) #f]
    [else
     (set-transport-out! t '())
     (set-transport-out-size! t 0)
     (if (null? (cdr l)) (car l) (apply bytes-append (reverse l)))]))
(define (transport-queued t) (+ (transport-out-size t) (transport-queue-size t)))

(define (send-packet! t payload)
  (define d (transport-send t))
  (define seq (transport-send-seq t))
  (when (>= (direction-packets d) (expt 2 32)) (protocol-error "too many packets under one key"))
  (define z (transport-deflater t))
  (emit! t (direction-seal! d seq (if z (deflate! z payload) payload)))
  (set-transport-send-seq! t (bitwise-and (add1 seq) #xFFFFFFFF)))

;; may messages of the layers above go out now?
(define (sending-open? t) (memq (transport-phase t) '(idle newkeys)))

;; payload: a message of the layers above
(define (transport-send! t payload)
  (cond
    [(transport-closed? t) (void)]
    [(and (sending-open? t) (transport-session-id t) (null? (transport-queue t))) (send-packet! t payload)]
    [else
     (set-transport-queue! t (cons payload (transport-queue t)))
     (set-transport-queue-size! t (+ (transport-queue-size t) (bytes-length payload)))]))

(define (flush-queue! t)
  (define l (reverse (transport-queue t)))
  (set-transport-queue! t '())
  (set-transport-queue-size! t 0)
  (for ([p (in-list l)]) (send-packet! t p)))

;; answers the message last returned by transport-next!
(define (transport-unimplemented! t)
  (send-packet! t (encode-message (msg:unimplemented (transport-last-seq t)))))

(define (transport-disconnect! t code description)
  (unless (transport-closed? t)
    (set-transport-closed?! t #t)
    (set-transport-queue! t '())
    (set-transport-queue-size! t 0)
    (when (transport-peer-version t)
      (send-packet! t (encode-message (msg:disconnect code (string->bytes/utf-8 description) #""))))))

;; ================================ input

(define (transport-receive! t bs [start 0] [end (bytes-length bs)])
  (define n (- end start))
  (define used (- (transport-in-end t) (transport-in-start t)))
  (when (> (+ (transport-in-end t) n) (bytes-length (transport-in t)))
    (define in (if (> (+ used n) (bytes-length (transport-in t)))
                   (make-bytes (max (+ used n) (* 2 (bytes-length (transport-in t)))))
                   (transport-in t)))
    (bytes-copy! in 0 (transport-in t) (transport-in-start t) (transport-in-end t))
    (set-transport-in! t in)
    (set-transport-in-start! t 0)
    (set-transport-in-end! t used))
  (bytes-copy! (transport-in t) (transport-in-end t) bs start end)
  (set-transport-in-end! t (+ (transport-in-end t) n)))

;; Is there input that cannot be looked at before transport-accept-host-key!, or that the caller does not want to look at
;; now (held?), and enough of it? Then the caller should not read more: nothing else limits it.
(define (transport-full? t #:held? [held? #f]) (and (or held? (eq? 'host-key (transport-phase t))) (> (- (transport-in-end t) (transport-in-start t)) 65536)))

(define (skip-input! t n) (set-transport-in-start! t (+ (transport-in-start t) n)))

;; -> a payload (bytes), an event, or #f when more input (or the caller's answer) is needed
(define (transport-next! t now)
  (let loop ()
    (cond
      [(or (transport-closed? t) (eq? 'host-key (transport-phase t))) #f]
      [(eq? 'version (transport-phase t)) (and (read-version! t) (begin (start-exchange! t) (loop)))]
      [else
       (define payload (read-packet! t))
       (cond
         [(not payload) #f]
         [else
          (define r (process! t payload now))
          (or r (loop))])])))

(define MAX-LINE 255)
(define (read-version! t)
  (define in (transport-in t))
  (define start (transport-in-start t))
  (define end (transport-in-end t))
  (define nl (for/first ([i (in-range start end)] #:when (eq? 10 (bytes-ref in i))) i))
  (cond
    [nl
     (define line (subbytes in start (if (and (> nl start) (eq? 13 (bytes-ref in (sub1 nl)))) (sub1 nl) nl)))
     (skip-input! t (- (add1 nl) start))
     (cond
       [(regexp-match? #rx#"^SSH-" line)
        (when (> (- nl start) (sub1 MAX-LINE)) (protocol-error "identification line too long"))
        (unless (regexp-match? #rx#"^SSH-(2[.]0|1[.]99)-" line)
          (ssh-fail DISCONNECT-VERSION-NOT-SUPPORTED "the peer does not speak SSH 2: ~s" line))
        (when (for/or ([b (in-bytes line)]) (or (< b 32) (> b 126))) (protocol-error "malformed identification line"))
        (set-transport-peer-version! t line)
        #t]
       ;; RFC 4253 §4.2: only a server may send other lines first
       [(server? t) (protocol-error "the client did not start with an SSH identification line")]
       [else
        (set-transport-banner! t (+ (transport-banner t) (- (add1 nl) start)))
        (check-banner! t 0)
        (read-version! t)])]
    [else (check-banner! t (- end start)) #f]))
(define (check-banner! t more)
  (when (> (+ (transport-banner t) more) (if (server? t) MAX-LINE (transport-config-banner-limit (transport-cfg t))))
    (protocol-error "no SSH identification line")))

(define (read-packet! t)
  (define d (transport-recv t))
  (define seq (transport-recv-seq t))
  (define start (transport-in-start t))
  (define have (- (transport-in-end t) start))
  (unless (or (transport-body-length t) (< have 4))
    (define len (direction-length d seq (transport-in t) start))
    (unless (<= 5 len (transport-config-max-packet (transport-cfg t)))
      (protocol-error "invalid packet length"))
    (set-transport-body-length! t len))
  (define len (transport-body-length t))
  (cond
    [(and len (>= have (+ 4 len (direction-overhead d))))
     (when (>= (direction-packets d) (expt 2 32)) (protocol-error "too many packets under one key"))
     (define payload (direction-open! d seq (transport-in t) start len))
     (skip-input! t (+ 4 len (direction-overhead d)))
     (set-transport-body-length! t #f)
     (set-transport-last-seq! t seq)
     (set-transport-recv-seq! t (bitwise-and (add1 seq) #xFFFFFFFF))
     (define z (transport-inflater t))
     (if z (inflate! z payload (transport-config-max-inflated (transport-cfg t))) payload)]
    [else #f]))

;; -> something for the caller, or #f to go on
(define (process! t payload now)
  (define n (message-number payload))
  (define first? (not (transport-open? t)))
  (define phase (transport-phase t))
  ;; after the peer's KEXINIT it may send only key exchange messages until its NEWKEYS
  (define peer-exchanging? (memq phase '(exchange newkeys)))
  (when (and first? (transport-strict? t) (memv n '(2 3 4)))
    (protocol-error "message ~a during strict key exchange" n))
  (case n
    [(1)
     (define m (decode-msg:disconnect payload))
     (set-transport-closed?! t #t)
     (transport-disconnected (msg:disconnect-code m) (bytes->string/utf-8 (msg:disconnect-description m) #\uFFFD))]
    [(2) #f]
    [(3)
     (decode-msg:unimplemented payload)
     ;; OpenSSH answers KEXINIT this way until the user is authenticated
     (when (and (eq? phase 'kexinit) (not first?))
       (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "the peer refused to exchange keys again"))
     #f]
    [(4) #f]
    [(20)
     (unless (memq phase '(idle kexinit)) (protocol-error "KEXINIT during a key exchange"))
     ;; a server exchanges keys again only with an authenticated client, as OpenSSH does: it is work that
     ;; anyone could ask for, and USERAUTH_SUCCESS, which turns compression on, must not wait in the queue
     (if (or first? (transport-authenticated? t) (not (server? t)))
         (handle-kexinit! t payload now)
         (transport-unimplemented! t))
     #f]
    [(21)
     (decode-msg:newkeys payload)
     (unless (eq? phase 'newkeys) (protocol-error "unexpected NEWKEYS"))
     (install-recv! t now)]
    [else
     (cond
       [(<= 30 n 49)
        (cond
          [(transport-skip-guess? t) (set-transport-skip-guess?! t #f) #f]
          [(not (eq? phase 'exchange)) (protocol-error "unexpected key exchange message ~a" n)]
          [(eq? 'gex (kex-method-style (kex-method-of (algorithms-kex (transport-next-algorithms t)))))
           (handle-gex! t n payload now)]
          [(server? t) (handle-client-value! t payload now) #f]
          [else (handle-reply! t payload now)])]
       [(or first? peer-exchanging?) (protocol-error "message ~a during a key exchange" n)]
       [(= n 7) (handle-ext-info! t payload) #f]
       ;; services (5, 6) and everything from 50 on belong to the layers above
       [(and (< n 50) (not (memv n '(5 6)))) (transport-unimplemented! t) #f]
       [else payload])]))

(define MAX-EXTENSIONS 1024)
;; others are checked and dropped: the peer can send any number of them
(define used-extensions '("server-sig-algs"))
(define (handle-ext-info! t payload)
  (define m (decode-msg:ext-info payload))
  (when (> (msg:ext-info-count m) MAX-EXTENSIONS) (protocol-error "too many extensions"))
  (define r (make-reader (msg:ext-info-data m)))
  (define h (for/fold ([h (transport-extensions t)]) ([i (msg:ext-info-count m)])
              (define name (rd-text r))
              (define v (rd-string r))
              (if (member name used-extensions) (hash-set h name v) h)))
  (rd-end r)
  (set-transport-extensions! t h))
;; names (strings) to values (bytes), from SSH_MSG_EXT_INFO; only those in used-extensions
(define (transport-peer-extensions t) (transport-extensions t))

;; ================================ key exchange

(define STRICT-C "kex-strict-c-v00@openssh.com")
(define STRICT-S "kex-strict-s-v00@openssh.com")

(define (identity-algorithms t)
  (remove-duplicates (append-map (lambda (i) (algorithms-for-key (host-identity-public i))) (transport-identities t))))

(define (start-exchange! t)
  (define c (transport-cfg t))
  (define first? (not (transport-session-id t)))
  (define ciphers (transport-config-ciphers c))
  (define macs (transport-config-macs c))
  (define comp (transport-config-compression c))
  (define kex (append (transport-config-kex c)
                      (if first? (if (server? t) (list STRICT-S) (list "ext-info-c" STRICT-C)) '())))
  (define payload
    (encode-message
     (msg:kexinit ((ssh-crypto-random-bytes (transport-crypto t)) 16) kex
                  (if (server? t) (identity-algorithms t) (transport-config-host-keys c))
                  ciphers ciphers macs macs comp comp '() '() #f 0)))
  (send-packet! t payload)
  (set-transport-own-kexinit! t payload)
  (set-transport-phase! t 'kexinit))

;; starts a key re-exchange unless one is running
(define (transport-rekey! t)
  (when (and (eq? 'idle (transport-phase t)) (not (transport-closed? t))) (start-exchange! t)))

(define (transport-exchanging? t) (not (eq? 'idle (transport-phase t))))

(define (rekey-due? t now)
  (define c (transport-cfg t))
  (define secs (transport-config-rekey-seconds c))
  (or (for/or ([d (list (transport-recv t) (transport-send t))])
        (or (>= (direction-bytes d) (transport-config-rekey-bytes c))
            (>= (direction-packets d) (transport-config-rekey-packets c))))
      (and secs (>= (- now (transport-keyed-at t)) secs))))

;; when transport-timeout! has something to do, or #f. The caller also calls transport-timeout! after
;; sending or receiving, since the amounts of data count too.
(define (transport-deadline t)
  (define secs (transport-config-rekey-seconds (transport-cfg t)))
  (and secs (transport-authenticated? t) (eq? 'idle (transport-phase t)) (not (transport-closed? t))
       (+ (transport-keyed-at t) secs)))
(define (transport-timeout! t now)
  (when (and (transport-authenticated? t) (eq? 'idle (transport-phase t)) (rekey-due? t now)) (transport-rekey! t)))

;; the first of the client's names that the server has
(define (agree what client server)
  (or (for/first ([n (in-list client)] #:when (member n server)) n)
      (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "no common ~a; the client offers ~a, the server ~a"
                what (string-join client ",") (string-join server ","))))

(define (handle-kexinit! t payload now)
  (define peer (decode-msg:kexinit payload))
  (define first? (not (transport-session-id t)))
  (when (eq? 'idle (transport-phase t)) (start-exchange! t))
  (define own (decode-msg:kexinit (transport-own-kexinit t)))
  (define-values (c s) (if (server? t) (values peer own) (values own peer)))
  (when first?
    (set-transport-strict?! t (and (member (if (server? t) STRICT-C STRICT-S) (msg:kexinit-kex peer)) #t))
    (when (and (transport-strict? t) (not (= 0 (transport-last-seq t))))
      (protocol-error "KEXINIT was not the first packet of a strict key exchange")))
  (define kex (agree "key exchange method" (filter (lambda (n) (member n kex-names)) (msg:kexinit-kex c)) (msg:kexinit-kex s)))
  (define host-key (agree "host key algorithm" (msg:kexinit-host-key c) (msg:kexinit-host-key s)))
  (define (both what get-c2s get-s2c)
    (values (agree what (get-c2s c) (get-c2s s)) (agree what (get-s2c c) (get-s2c s))))
  (define-values (cipher-c2s cipher-s2c) (both "cipher" msg:kexinit-cipher-c2s msg:kexinit-cipher-s2c))
  (define (mac cipher get) (and (cipher-needs-mac? cipher) (agree "MAC" (get c) (get s))))
  (define-values (comp-c2s comp-s2c) (both "compression" msg:kexinit-compression-c2s msg:kexinit-compression-s2c))
  (set-transport-next-algorithms! t (algorithms kex host-key cipher-c2s cipher-s2c
                                                (mac cipher-c2s msg:kexinit-mac-c2s) (mac cipher-s2c msg:kexinit-mac-s2c)
                                                comp-c2s comp-s2c #f))
  ;; RFC 4253 §7: a guess is wrong when the first methods or the first host key algorithms differ
  (define (head l) (and (pair? l) (car l)))
  (set-transport-skip-guess?! t (and (msg:kexinit-guess-follows? peer)
                                     (not (and (equal? (head (msg:kexinit-kex c)) (head (msg:kexinit-kex s)))
                                               (equal? (head (msg:kexinit-host-key c)) (head (msg:kexinit-host-key s)))))))
  (set-transport-peer-kexinit! t payload)
  (set-transport-phase! t 'exchange)
  (set-transport-gex! t #f)
  (unless (server? t)
    (define m (kex-method-of kex))
    (cond
      ;; the group exchange has no value to send yet: the group it will run over is asked for first
      [(eq? 'gex (kex-method-style m))
       (define bits (transport-config-gex-bits (transport-cfg t)))
       (set-transport-gex! t (gex-state (car bits) (cadr bits) (caddr bits) #f #f #f))
       (send-packet! t (encode-message (msg:kex-dh-gex-request (car bits) (cadr bits) (caddr bits))))]
      [else
       (define-values (priv pub) ((ssh-crypto-kex-generate (transport-crypto t)) (kex-method-exchange m)))
       (set-transport-private! t priv)
       (set-transport-public! t pub)
       (send-packet! t (encode-message (if (eq? 'dh (kex-method-style m)) (msg:kex-dh-init pub) (msg:kex-ecdh-init pub))))])))

(define (encode-public m v) (if (memq (kex-method-style m) '(dh gex)) (mpint-bytes v) (sstring v)))
(define (encode-secret m k) (if (eq? 'hybrid (kex-method-style m)) (sstring k) (mpint-bytes k)))
(define (bad-value) (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "invalid key exchange value"))

;; what ssh-crypto's exchange procedures take: a name, or the group itself for a group exchange
(define (exchange-of t m)
  (if (eq? 'gex (kex-method-style m))
      (let ([st (transport-gex t)]) (list 'gex (gex-state-prime st) (gex-state-generator st)))
      (kex-method-exchange m)))

;; the sizes asked for and the group served, as the exchange hash carries them (RFC 4419 3); empty for
;; every other exchange, whose group its name fixes
(define (gex-hash-part t m)
  (cond
    [(eq? 'gex (kex-method-style m))
     (define st (transport-gex t))
     (bytes-append (if (gex-state-old? st)
                       (u32 (gex-state-preferred st))
                       (bytes-append (u32 (gex-state-min st)) (u32 (gex-state-preferred st)) (u32 (gex-state-max st))))
                   (mpint-bytes (gex-state-prime st)) (mpint-bytes (gex-state-generator st)))]
    [else #""]))

(define (hash-exchange t m host-key-blob client-public server-public secret)
  (define-values (v-c v-s i-c i-s)
    (if (server? t)
        (values (transport-peer-version t) (transport-own-version t) (transport-peer-kexinit t) (transport-own-kexinit t))
        (values (transport-own-version t) (transport-peer-version t) (transport-own-kexinit t) (transport-peer-kexinit t))))
  (exchange-hash (transport-crypto t) (kex-method-hash m)
                 #:client-version v-c #:server-version v-s #:client-kexinit i-c #:server-kexinit i-s #:host-key host-key-blob
                 #:group (gex-hash-part t m)
                 #:client-public (encode-public m client-public) #:server-public (encode-public m server-public)
                 #:secret secret))

;; ---- the group exchange's two extra messages (RFC 4419)

;; the sizes this server will serve, narrowed to what the client asked for -> prime size, or #f
(define (gex-choose t lo pref hi)
  (define bits (transport-config-gex-bits (transport-cfg t)))
  (define low (max lo (car bits)))
  (define high (min hi (caddr bits)))
  (define fits (sort (filter (lambda (b) (<= low b high)) gex-group-sizes) <))
  (and (pair? fits)
       ;; the smallest group that meets what the client preferred, else the largest that fits at all
       (or (for/first ([b (in-list fits)] #:when (>= b pref)) b) (last fits))))

;; server: the client asked for a group size
(define (handle-gex-request! t n payload)
  ;; one request to an exchange: a second would leave the two hashes describing different requests,
  ;; and answering it costs a group each time
  (when (transport-gex t) (protocol-error "a second group exchange request"))
  (define-values (lo pref hi old?)
    (if (= n 34)
        (let ([r (decode-msg:kex-dh-gex-request payload)])
          (define lo (msg:kex-dh-gex-request-min r))
          (define pref (msg:kex-dh-gex-request-preferred r))
          (define hi (msg:kex-dh-gex-request-max r))
          (unless (<= lo pref hi) (protocol-error "the group exchange's sizes do not rise"))
          (values lo pref hi #f))
        ;; RFC 4419 5: the superseded form carries one size and says nothing about bounds, so the
        ;; bounds are this server's own and the size is only what the client would rather have. The
        ;; size goes into the exchange hash as it came, so it is not narrowed here; gex-choose serves
        ;; the smallest group that reaches it, or the largest group it has.
        (let ([r (decode-msg:kex-dh-gex-request-old payload)]
              [bits (transport-config-gex-bits (transport-cfg t))])
          (values (car bits) (msg:kex-dh-gex-request-old-preferred r) (caddr bits) #t))))
  (define size (gex-choose t lo pref hi))
  (define-values (p g) (if size ((ssh-crypto-dh-group (transport-crypto t)) size) (values #f #f)))
  (unless p
    (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "no group between ~a and ~a bits" lo hi))
  (define st (gex-state lo pref hi p g old?))
  (set-transport-gex! t st)
  (set-algorithms-group-bits! (transport-next-algorithms t) (integer-length (bytes->nat p)))
  (send-packet! t (encode-message (msg:kex-dh-gex-group (gex-state-prime st) (gex-state-generator st)))))

;; client: is the group the server served one we asked for and can use? p must be of a size we asked
;; for and odd, and g a generator candidate in range. Whether p is prime is the server's word: the
;; signature over the exchange hash covers p and g, so a server that lies here is a server the client
;; has already authenticated, which OpenSSH relies on as well.
(define (gex-group-ok? st p g)
  (define pn (bytes->nat p))
  (define gn (bytes->nat g))
  (and (<= (gex-state-min st) (integer-length pn) (gex-state-max st))
       (odd? pn)
       (<= 2 gn (- pn 2))))

;; client: the group came, so the exchange can start over it
(define (handle-gex-group! t payload)
  (define st (transport-gex t))
  (unless (and st (not (gex-state-prime st))) (protocol-error "unexpected group exchange group"))
  (define r (decode-msg:kex-dh-gex-group payload))
  (define p (msg:kex-dh-gex-group-prime r))
  (define g (msg:kex-dh-gex-group-generator r))
  (unless (gex-group-ok? st p g)
    (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "the server's group is not one this client asked for"))
  (set-gex-state-prime! st p)
  (set-gex-state-generator! st g)
  (set-algorithms-group-bits! (transport-next-algorithms t) (integer-length (bytes->nat p)))
  (define m (kex-method-of (algorithms-kex (transport-next-algorithms t))))
  (define-values (priv pub) ((ssh-crypto-kex-generate (transport-crypto t)) (exchange-of t m)))
  (set-transport-private! t priv)
  (set-transport-public! t pub)
  (send-packet! t (encode-message (msg:kex-dh-gex-init pub))))

;; the message number says which step this is, the same numbers meaning other things in other exchanges
(define (handle-gex! t n payload now)
  (define (ours? want) (unless (eq? want (server? t)) (protocol-error "group exchange message ~a from the wrong side" n)))
  ;; the value and the reply can only follow a group that is settled, on either side
  (define (settled)
    (define st (transport-gex t))
    (unless (and st (gex-state-prime st)) (protocol-error "group exchange message ~a before the group" n)))
  (case n
    [(30 34) (ours? #t) (handle-gex-request! t n payload) #f]
    [(31) (ours? #f) (handle-gex-group! t payload) #f]
    [(32) (ours? #t) (settled) (handle-client-value! t payload now) #f]
    [(33) (ours? #f) (settled) (handle-reply! t payload now)]
    [else (protocol-error "unexpected group exchange message ~a" n)]))

;; server: the client's value came
(define (handle-client-value! t payload now)
  (define a (transport-next-algorithms t))
  (define m (kex-method-of (algorithms-kex a)))
  (define style (kex-method-style m))
  (define value
    (case style
      [(dh) (msg:kex-dh-init-public (decode-msg:kex-dh-init payload))]
      [(gex) (msg:kex-dh-gex-init-public (decode-msg:kex-dh-gex-init payload))]
      [else (msg:kex-ecdh-init-public (decode-msg:kex-ecdh-init payload))]))
  (define-values (pub k) ((ssh-crypto-kex-respond (transport-crypto t)) (exchange-of t m) value))
  (unless k (bad-value))
  (define identity
    (for/first ([i (in-list (transport-identities t))]
                #:when (member (algorithms-host-key a) (algorithms-for-key (host-identity-public i))))
      i))
  (define blob (ssh-public-blob (host-identity-public identity)))
  (define secret (encode-secret m k))
  (define h (hash-exchange t m blob value pub secret))
  (define signature ((host-identity-sign identity) (algorithms-host-key a) h))
  (send-packet! t (encode-message (case style
                                    [(dh) (msg:kex-dh-reply blob pub signature)]
                                    [(gex) (msg:kex-dh-gex-reply blob pub signature)]
                                    [else (msg:kex-ecdh-reply blob pub signature)])))
  (prepare-keys! t m secret h)
  (send-newkeys! t now))

;; client: the server's value, key and signature came -> transport-host-key, or #f for the known key
(define (handle-reply! t payload now)
  (define a (transport-next-algorithms t))
  (define m (kex-method-of (algorithms-kex a)))
  (define-values (blob value signature)
    (case (kex-method-style m)
      [(dh)
       (let ([r (decode-msg:kex-dh-reply payload)])
         (values (msg:kex-dh-reply-host-key r) (msg:kex-dh-reply-public r) (msg:kex-dh-reply-signature r)))]
      [(gex)
       (let ([r (decode-msg:kex-dh-gex-reply payload)])
         (values (msg:kex-dh-gex-reply-host-key r) (msg:kex-dh-gex-reply-public r) (msg:kex-dh-gex-reply-signature r)))]
      [else
       (let ([r (decode-msg:kex-ecdh-reply payload)])
         (values (msg:kex-ecdh-reply-host-key r) (msg:kex-ecdh-reply-public r) (msg:kex-ecdh-reply-signature r)))]))
  (define pub (parse-public-blob blob))
  (unless (eq? (and (ssh-public-cert pub) #t) (algorithm-certificate? (algorithms-host-key a)))
    (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "the host key is not of the agreed kind"))
  (define bits (public-rsa-bits pub))
  (when (and bits (< bits (transport-config-min-rsa-bits (transport-cfg t))))
    (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "the server's RSA key has only ~a bits" bits))
  (define problem (key-problem (transport-crypto t) pub))
  (when problem (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "the server's host key cannot be checked: ~a" problem))
  (define k ((ssh-crypto-kex-shared (transport-crypto t)) (exchange-of t m) (transport-private t) value))
  (unless k (bad-value))
  (define secret (encode-secret m k))
  (define h (hash-exchange t m blob (transport-public t) value secret))
  (set-transport-private! t #f)
  (unless (verify-signature (transport-crypto t) pub (algorithms-host-key a) h signature)
    (ssh-fail DISCONNECT-KEY-EXCHANGE-FAILED "the host key signature is invalid"))
  (prepare-keys! t m secret h)
  (cond
    [(and (transport-accepted t) (equal? blob (ssh-public-blob (transport-accepted t)))) (send-newkeys! t now) #f]
    [else
     (set-transport-next-host-key! t pub)
     (set-transport-phase! t 'host-key)
     (transport-host-key pub (algorithms-host-key a))]))

;; the caller trusts the key of the last transport-host-key event
(define (transport-accept-host-key! t now)
  (unless (eq? 'host-key (transport-phase t)) (raise-arguments-error 'transport-accept-host-key! "no host key is waiting for an answer"))
  (set-transport-accepted! t (transport-next-host-key t))
  (set-transport-next-host-key! t #f)
  (send-newkeys! t now))

(define (prepare-keys! t m secret h)
  (define c (transport-crypto t))
  (define a (transport-next-algorithms t))
  (unless (transport-session-id t) (set-transport-session-id! t h))
  (define id (transport-session-id t))
  (define (make letters cipher mac)
    (define (key letter n) (derive-key c (kex-method-hash m) secret h letter id n))
    (make-direction c cipher (key (cadr letters) (cipher-key-length cipher)) (key (car letters) (cipher-iv-length cipher))
                    mac (and mac (key (caddr letters) (mac-key-length mac)))))
  (define c2s (make '(#"A" #"C" #"E") (algorithms-cipher-c2s a) (algorithms-mac-c2s a)))
  (define s2c (make '(#"B" #"D" #"F") (algorithms-cipher-s2c a) (algorithms-mac-s2c a)))
  (set-transport-next-send! t (if (server? t) s2c c2s))
  (set-transport-next-recv! t (if (server? t) c2s s2c)))

(define (send-newkeys! t now)
  (define first? (not (transport-agreed t)))
  (define a (transport-next-algorithms t))
  (send-packet! t (encode-message (msg:newkeys)))
  (set-transport-send! t (transport-next-send t))
  (set-transport-send-keyed-at! t now)
  (set-transport-next-send! t #f)
  (when (transport-strict? t) (set-transport-send-seq! t 0))
  ;; RFC 4253 §6.2: compression starts afresh after each key exchange
  (when (transport-authenticated? t)
    (set-transport-deflater! t (and (compressed? (if (server? t) (algorithms-compression-s2c a) (algorithms-compression-c2s a))) (make-deflater))))
  (set-transport-phase! t 'newkeys)
  ;; RFC 8308 §2.4: right after the server's first NEWKEYS
  (when (and first? (server? t) (member "ext-info-c" (msg:kexinit-kex (decode-msg:kexinit (transport-peer-kexinit t)))))
    (send-packet! t (encode-message (msg:ext-info 1 (bytes-append (sstring "server-sig-algs") (name-list (with-certificates (transport-signature-names t))))))))
  (flush-queue! t))

;; signature algorithms a server accepts from users, unless its policy names fewer
(define user-signature-names
  '("ssh-mldsa44-ed25519" "ssh-mldsa87-p384" "ssh-ed25519" "sk-ssh-ed25519@openssh.com" "ecdsa-sha2-nistp256" "ecdsa-sha2-nistp384" "ecdsa-sha2-nistp521"
    "sk-ecdsa-sha2-nistp256@openssh.com" "sk-ecdsa-sha2-nistp384@openssh.com"
    ;; a security key enrolled in a browser signs over WebAuthn's clientData; the key is an sk-ecdsa one
    "webauthn-sk-ecdsa-sha2-nistp256@openssh.com" "webauthn-sk-ecdsa-sha2-nistp384@openssh.com"
    "rsa-sha2-512" "rsa-sha2-256"))
;; RFC 8308 §3.1: the certificate form of each is accepted as well -- auth/util/server.rkt checks the plain
;; name and the certificate separately -- so server-sig-algs names it too, or a client that offers only what
;; the list names would never try a certificate.
(define (with-certificates names) (append names (map algorithm-certificate names)))
(define advertised-signature-names (with-certificates user-signature-names))

(define (install-recv! t now)
  (define first? (not (transport-open? t)))
  (define a (transport-next-algorithms t))
  (set-transport-recv! t (transport-next-recv t))
  (set-transport-next-recv! t #f)
  (when (transport-strict? t) (set-transport-recv-seq! t 0))
  (when (transport-authenticated? t)
    (set-transport-inflater! t (and (compressed? (if (server? t) (algorithms-compression-c2s a) (algorithms-compression-s2c a))) (make-inflater))))
  (set-transport-agreed! t a)
  ;; the payloads go on holding the offers, which is why they are not dropped here
  (set-transport-own-offer! t (transport-own-kexinit t))
  (set-transport-peer-offer! t (transport-peer-kexinit t))
  (set-transport-own-kexinit! t #f)
  (set-transport-peer-kexinit! t #f)
  (set-transport-keyed-at! t now)
  (set-transport-phase! t 'idle)
  (cond [first? (set-transport-open?! t #t) (transport-ready a)] [else #f]))

(define (compressed? name) (not (equal? name "none")))

;; The user is authenticated: the server calls this right after sending USERAUTH_SUCCESS, the client
;; right after receiving it. "zlib@openssh.com" compression starts here, and only from here on are keys
;; exchanged again on their own account: OpenSSH refuses that before.
(define (transport-authenticated! t)
  (define a (transport-agreed t))
  (define-values (out in) (if (server? t) (values algorithms-compression-s2c algorithms-compression-c2s)
                              (values algorithms-compression-c2s algorithms-compression-s2c)))
  (set-transport-authenticated?! t #t)
  (when (compressed? (out a)) (set-transport-deflater! t (make-deflater)))
  (when (compressed? (in a)) (set-transport-inflater! t (make-inflater))))
