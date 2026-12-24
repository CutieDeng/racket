#lang racket/base
;; net/ssh transport: a client engine against a server engine, without a network. Every algorithm,
;; input cut at random places, data during re-exchanges, compression, host key decisions, strict key
;; exchange, tampering, malformed openings.

(require rackunit racket/list racket/string
         net/ssh/crypto/util/interface
         net/ssh/crypto/util/packet
         net/ssh/crypto/component/rktcrypto
         net/ssh/key/util/public
         net/ssh/transport/util/config
         net/ssh/transport/util/transport
         net/ssh/wire/util/codec
         net/ssh/wire/util/error
         net/ssh/wire/util/message)

(define crypto (make-rktcrypto-ssh-crypto))
(define random-bytes (ssh-crypto-random-bytes crypto))
(define gen (make-pseudo-random-generator))
(parameterize ([current-pseudo-random-generator gen]) (random-seed 5))
(define (rnd n) (random n gen))

(define (identity type)
  (define key (cons type (if (eq? type 'ed25519) (random-bytes 32)
                             (let-values ([(k p) ((ssh-crypto-kex-generate crypto) type)]) k))))
  (host-identity (crypto-key->public ((ssh-crypto-public-key crypto) key))
                 (lambda (alg data) (make-signature crypto key alg data))))
(define identities (map identity '(ed25519 p256 p384 p521)))

(define (app n) (bytes-append (bytes 94) (random-bytes n)))

;; a pair of engines with what each received: payloads and events, newest first
(struct pair (client server [c-got #:mutable] [s-got #:mutable] [accept? #:mutable] [now #:mutable] [tap #:mutable] auth?))
(define (make-pair #:client [cc (make-transport-config)] #:server [sc (make-transport-config)] #:ids [ids identities]
                   #:accept? [accept? #t] #:auth? [auth? #t] #:client-crypto [client-crypto crypto])   ; auth?: as if the user were authenticated at once
  (pair (make-transport 'client cc client-crypto 0) (make-transport 'server sc crypto 0 #:identities ids) '() '() accept? 0 (lambda (dir bs) bs) auth?))

(define (feed! t bs)
  (let loop ([i 0])
    (when (< i (bytes-length bs))
      (define n (min (- (bytes-length bs) i) (add1 (if (zero? (rnd 4)) (rnd 8) (rnd 5000)))))
      (transport-receive! t bs i (+ i n))
      (loop (+ i n)))))
(define (drain! p t got set-got!)
  (let loop ()
    (define e (transport-next! t (pair-now p)))
    (when e
      (set-got! p (cons e (got p)))
      (when (and (transport-host-key? e) (pair-accept? p)) (transport-accept-host-key! t (pair-now p)))
      (when (and (transport-ready? e) (pair-auth? p)) (transport-authenticated! t))
      (loop))))
;; one flight each way; -> whether anything moved
(define (step! p)
  (define c (pair-client p)) (define s (pair-server p))
  (define a (transport-take-output! c))
  (define b (transport-take-output! s))
  (when a (feed! s ((pair-tap p) 'c2s a)))
  (drain! p s pair-s-got set-pair-s-got!)
  (when b (feed! c ((pair-tap p) 's2c b)))
  (drain! p c pair-c-got set-pair-c-got!)
  (and (or a b) #t))
(define (run! p) (let loop () (when (step! p) (loop))) p)
(define (payloads l) (filter bytes? (reverse l)))
(define (ready p) (list (findf transport-ready? (pair-c-got p)) (findf transport-ready? (pair-s-got p))))

(define (exchange-data! p [rounds 4])
  (define a (for/list ([i rounds]) (app (rnd 3000)))) (define b (for/list ([i rounds]) (app (rnd 3000))))
  (define c0 (length (payloads (pair-c-got p)))) (define s0 (length (payloads (pair-s-got p))))
  (for ([x a] [y b]) (transport-send! (pair-client p) x) (transport-send! (pair-server p) y))
  (run! p)
  (check-equal? (drop (payloads (pair-s-got p)) s0) a)
  (check-equal? (drop (payloads (pair-c-got p)) c0) b))

(define (code-of thunk)
  (with-handlers ([exn:fail:ssh? exn:fail:ssh-code]) (thunk) #f))

(test-case "a host key that the library cannot use"
  (define limited (struct-copy ssh-crypto crypto [key-problem (lambda (k) "RSA keys of 9000 bits are not supported")]))
  (define p (make-pair #:client-crypto limited))
  (check-exn #rx"host key cannot be checked: RSA keys of 9000 bits" (lambda () (run! p))))

(test-case "every key exchange, host key, cipher and MAC"
  (define (try #:kex [kex kex-names] #:hk [hk '("ssh-ed25519")] #:cipher [ciphers cipher-names] #:mac [macs mac-names])
    (define cfg (make-transport-config #:kex kex #:host-keys hk #:ciphers ciphers #:macs macs))
    (define p (run! (make-pair #:client cfg)))
    (define r (ready p))
    (check-true (andmap transport-ready? r))
    (check-equal? (first r) (second r))
    (define a (transport-ready-algorithms (first r)))
    (check-equal? (algorithms-kex a) (car kex))
    (check-equal? (algorithms-host-key a) (car hk))
    (check-equal? (algorithms-cipher-c2s a) (car ciphers))
    (check-equal? (algorithms-mac-s2c a) (and (cipher-needs-mac? (car ciphers)) (car macs)))
    (check-true (transport-strict? (pair-client p)))
    (check-equal? (transport-session-id (pair-client p)) (transport-session-id (pair-server p)))
    (exchange-data! p)
    (transport-rekey! (pair-client p))
    (exchange-data! p)
    (check-false (transport-exchanging? (pair-client p)))
    (check-equal? (length (filter transport-host-key? (pair-c-got p))) 1))
  (for ([k kex-names]) (try #:kex (list k)))
  (for ([h '("ecdsa-sha2-nistp256" "ecdsa-sha2-nistp384" "ecdsa-sha2-nistp521")]) (try #:hk (list h)))
  (for* ([c cipher-names] [m (if (cipher-needs-mac? c) mac-names (list (car mac-names)))]) (try #:cipher (list c) #:mac (list m))))

(test-case "different directions; the client's order decides"
  (define p (run! (make-pair #:client (make-transport-config #:kex '("ecdh-sha2-nistp384" "curve25519-sha256"))
                             #:server (make-transport-config #:kex '("curve25519-sha256" "ecdh-sha2-nistp384")))))
  (check-equal? (algorithms-kex (transport-algorithms (pair-client p))) "ecdh-sha2-nistp384")
  (define q (make-pair #:client (make-transport-config #:ciphers '("aes128-ctr")) #:server (make-transport-config #:ciphers '("aes256-ctr"))))
  (check-equal? (code-of (lambda () (run! q))) 3))

(test-case "nothing goes out before the host key is accepted"
  (define p (make-pair #:accept? #f))
  (transport-send! (pair-client p) (bytes-append (bytes 50) #"secret"))
  (run! p)
  (check-pred transport-host-key? (first (pair-c-got p)))
  (check-equal? (ssh-public-type (transport-host-key-public (first (pair-c-got p)))) "ssh-ed25519")
  (check-equal? (payloads (pair-s-got p)) '())
  (check-true (positive? (transport-queued (pair-client p))))
  ;; mid-exchange nothing of it is told yet: the offers appear with the algorithms they produced, not before
  (check-false (transport-algorithms (pair-client p)))
  (check-false (transport-own-offer (pair-client p)))
  (check-false (transport-peer-offer (pair-client p)))
  (transport-accept-host-key! (pair-client p) (pair-now p))
  (run! p)
  (check-equal? (payloads (pair-s-got p)) (list (bytes-append (bytes 50) #"secret")))
  (check-equal? (transport-queued (pair-client p)) 0)
  (check-not-false (transport-algorithms (pair-client p)))
  (check-pred bytes? (transport-own-offer (pair-client p)))
  (check-pred bytes? (transport-peer-offer (pair-client p)))
  (check-true (hash-has-key? (transport-peer-extensions (pair-client p)) "server-sig-algs")))

(test-case "what the peer can make us keep"
  ;; extensions, before the login
  (define p (run! (make-pair #:auth? #f)))
  (for ([i 50]) (transport-send! (pair-client p) (encode-message (msg:ext-info 1 (bytes-append (sstring (format "x~a" i)) (sstring (make-bytes 1000 65)))))))
  (run! p)
  (check-equal? (transport-peer-extensions (pair-server p)) (hash))
  ;; input that waits for the decision about the host key
  (define q (run! (make-pair #:accept? #f)))
  (check-false (transport-full? (pair-client q)))
  (transport-receive! (pair-client q) (make-bytes 70000 1))
  (check-true (transport-full? (pair-client q)))
  (check-false (transport-full? (pair-server q))))

(test-case "re-exchange from either side or both at once, with data in flight"
  (define p (run! (make-pair)))
  (for ([i 60])
    (case (rnd 4)
      [(0) (transport-rekey! (pair-client p))]
      [(1) (transport-rekey! (pair-server p))]
      [(2) (transport-rekey! (pair-client p)) (transport-rekey! (pair-server p))]
      [else (void)])
    (define a (app (rnd 200))) (define b (app (rnd 200)))
    (transport-send! (pair-client p) a) (transport-send! (pair-server p) b)
    (for ([k (rnd 3)]) (step! p))
    (define c (app 10)) (transport-send! (pair-client p) c)
    (run! p)
    (check-equal? (take (filter bytes? (pair-s-got p)) 2) (list c a))
    (check-equal? (findf bytes? (pair-c-got p)) b)))

(test-case "re-exchange by bytes, packets and time"
  (define (rekeys p thunk)
    (define before (transport-session-id (pair-client p)))
    (thunk)
    (transport-timeout! (pair-client p) (pair-now p))
    (begin0 (transport-exchanging? (pair-client p)) (run! p) (check-equal? (transport-session-id (pair-client p)) before)))
  (define early (run! (make-pair #:auth? #f #:client (make-transport-config #:rekey-bytes 1))))
  (check-false (rekeys early void) "not before authentication")
  (check-false (transport-deadline (pair-client early)))
  (define p (run! (make-pair #:client (make-transport-config #:rekey-bytes 5000))))
  (check-false (rekeys p void))
  (check-true (rekeys p (lambda () (transport-send! (pair-client p) (app 6000)))))
  (check-false (rekeys p void))
  (check-true (rekeys p (lambda () (transport-send! (pair-server p) (app 6000)) (run! p))))
  (define q (run! (make-pair #:client (make-transport-config #:rekey-packets 5))))
  (check-true (rekeys q (lambda () (for ([i 5]) (transport-send! (pair-client q) (app 1))))))
  (define r (run! (make-pair #:client (make-transport-config #:rekey-seconds 100))))
  (check-equal? (transport-deadline (pair-client r)) 100)
  (set-pair-now! r 99) (check-false (rekeys r void))
  (set-pair-now! r 100) (check-true (rekeys r void))
  (check-equal? (transport-deadline (pair-client r)) 200))

(test-case "a later exchange can end compression"
  ;; a configuration does not change, but this string can: later the client offers a name that nobody knows, and "none"
  (define name (string-copy "zlib@openssh.com"))
  (define p (run! (make-pair #:auth? #f #:client (make-transport-config #:compression (list name "none")) #:server (make-transport-config #:compression '("zlib@openssh.com" "none")))))
  (transport-authenticated! (pair-client p)) (transport-authenticated! (pair-server p))
  (exchange-data! p)
  (check-equal? (algorithms-compression-c2s (transport-algorithms (pair-server p))) "zlib@openssh.com")
  (string-set! name 0 #\x)
  (transport-rekey! (pair-client p)) (run! p)
  (check-equal? (algorithms-compression-c2s (transport-algorithms (pair-server p))) "none")
  (define size 0)
  (set-pair-tap! p (lambda (dir bs) (set! size (+ size (bytes-length bs))) bs))
  (transport-send! (pair-client p) (make-bytes 9000 94)) (transport-send! (pair-server p) (make-bytes 9000 94)) (run! p)
  (check-true (> size 18000) "both sides send as they are"))

(test-case "compression starts after authentication and restarts with new keys"
  (define cfg (make-transport-config #:compression '("zlib@openssh.com" "none")))
  (define p (run! (make-pair #:auth? #f #:client cfg #:server cfg)))
  (define size 0)
  (set-pair-tap! p (lambda (dir bs) (when (eq? dir 'c2s) (set! size (+ size (bytes-length bs)))) bs))
  (define zeros (bytes-append (bytes 94) (make-bytes 30000 0)))
  (transport-send! (pair-client p) zeros) (run! p)
  (check-true (> size 30000))
  (transport-authenticated! (pair-client p)) (transport-authenticated! (pair-server p))
  (for ([i 3])
    (set! size 0)
    (transport-send! (pair-client p) zeros) (transport-send! (pair-server p) zeros) (run! p)
    (check-true (< size 1000))
    (check-equal? (findf bytes? (pair-s-got p)) zeros)
    (check-equal? (findf bytes? (pair-c-got p)) zeros)
    (exchange-data! p)
    (if (even? i) (transport-rekey! (pair-client p)) (transport-rekey! (pair-server p)))
    (run! p))
  (define small (run! (make-pair #:auth? #f #:client cfg #:server (make-transport-config #:compression '("zlib@openssh.com") #:max-inflated 20000))))
  (transport-authenticated! (pair-client small)) (transport-authenticated! (pair-server small))
  (transport-send! (pair-client small) zeros)
  (check-equal? (code-of (lambda () (run! small))) 6))

(define sizes (make-hasheq))
;; how many bytes one side sends in the clear: up to and with its NEWKEYS
(define (clear-size dir)
  (define all #"")
  (define p (make-pair))
  (set-pair-tap! p (lambda (d bs) (when (eq? d dir) (set! all (bytes-append all bs))) bs))
  (run! p)
  (let loop ([i (cdar (regexp-match-positions #rx#"\n" all))])
    (define next (+ i 4 (integer-bytes->integer all #f #t i (+ i 4))))
    (if (= 21 (bytes-ref all (+ i 5))) next (loop next))))
;; The packets sent in the clear. Their padding is not covered by anything (RFC 4253 §6, §8), so a
;; changed bit there does no harm; everything else must make the exchange fail.
(test-case "a changed bit in the opening: failure, or an unharmed exchange when it hit padding"
  (define unharmed 0) (define failed 0)
  (for* ([dir '(c2s s2c)] [round 250])
    (define size (hash-ref! sizes dir (lambda () (clear-size dir))))
    (define at (rnd size)) (define seen 0)
    (define p (make-pair))
    (set-pair-tap! p (lambda (d bs)
                       (define i (- at seen))
                       (when (eq? d dir) (set! seen (+ seen (bytes-length bs))))
                       (cond [(and (eq? d dir) (< -1 i (bytes-length bs)))
                              (define b (bytes-copy bs)) (bytes-set! b i (bitwise-xor (arithmetic-shift 1 (rnd 8)) (bytes-ref b i))) b]
                             [else bs])))
    (define code (code-of (lambda () (run! p))))
    (cond
      [(andmap values (ready p))
       (set! unharmed (add1 unharmed))
       (check-false code)
       (check-equal? (transport-session-id (pair-client p)) (transport-session-id (pair-server p)))
       (check-true (transport-strict? (pair-client p)))
       (exchange-data! p)]
      [else (set! failed (add1 failed))]))
  (check-true (> failed (* 10 unharmed)) (format "~a failed, ~a unharmed" failed unharmed)))
;; a peer that speaks by hand, in the clear
(define (raw-packet payload)
  (direction-seal! (plain-direction crypto) 0 payload))
(define (kexinit #:kex [kex '("curve25519-sha256")] #:hk [hk '("ssh-ed25519")] #:guess? [guess? #f])
  (encode-message (msg:kexinit (make-bytes 16) kex hk cipher-names cipher-names mac-names mac-names '("none") '("none") '() '() guess? 0)))
(define (server-gets . parts)
  (define s (make-transport 'server (make-transport-config) crypto 0 #:identities identities))
  (define code (code-of (lambda ()
                          (for ([p parts]) (transport-receive! s p) (let loop () (when (transport-next! s 0) (loop)))))))
  (values code s))
(define (server-code . parts) (let-values ([(code s) (apply server-gets parts)]) code))

(test-case "the group exchange"
  (define gex '("diffie-hellman-group-exchange-sha256"))
  ;; the size the two sides settle on, from what the client asks for and what the server will serve
  (define (settled client-bits server-bits)
    (define p (run! (make-pair #:client (make-transport-config #:kex gex #:gex-bits client-bits)
                               #:server (make-transport-config #:kex gex #:gex-bits server-bits))))
    (define r (ready p))
    (and (andmap transport-ready? r)
         (let ([a (transport-ready-algorithms (first r))])
           (check-equal? (algorithms-group-bits a) (algorithms-group-bits (transport-ready-algorithms (second r))))
           (algorithms-group-bits a))))
  ;; the smallest group that meets what the client preferred
  (check-equal? (settled '(2048 2048 8192) '(2048 3072 8192)) 2048)
  (check-equal? (settled '(2048 3072 8192) '(2048 3072 8192)) 3072)
  (check-equal? (settled '(2048 4096 8192) '(2048 3072 8192)) 4096)
  (check-equal? (settled '(2048 8192 8192) '(2048 3072 8192)) 8192)
  ;; the client's bounds and the server's both hold, and the largest that fits is served when nothing
  ;; reaches the size the client preferred
  (check-equal? (settled '(2048 3072 3072) '(2048 3072 8192)) 3072)
  (check-equal? (settled '(2048 8192 8192) '(2048 3072 4096)) 4096)
  ;; a size no group of this library has: the server answers with the next one up, or the largest
  (check-equal? (settled '(2048 5000 8192) '(2048 3072 8192)) 8192)
  (check-equal? (settled '(2048 4000 4096) '(2048 3072 8192)) 4096)
  (check-equal? (settled '(4096 4096 8192) '(2048 3072 8192)) 4096)
  ;; no size satisfies both sides: the exchange fails rather than falling back
  (check-equal? (code-of (lambda () (settled '(4096 4096 8192) '(2048 2048 3072)))) 3)
  ;; a group that is not what the client asked for is refused, whatever the server says it is
  (define (client-takes? prime generator #:bits [bits '(3072 3072 4096)])
    (define c (make-transport 'client (make-transport-config #:kex gex #:gex-bits bits) crypto 0))
    (define code
      (code-of (lambda ()
                 (transport-receive! c #"SSH-2.0-test\r\n")
                 (transport-receive! c (raw-packet (kexinit #:kex gex)))
                 (let loop () (when (transport-next! c 0) (loop)))
                 (transport-receive! c (raw-packet (encode-message (msg:kex-dh-gex-group prime generator))))
                 (let loop () (when (transport-next! c 0) (loop))))))
    (check-not-false (memv code '(#f 3)) (format "unexpected code ~a" code))
    (not code))
  (define (odd-number bits) (nat->bytes (sub1 (expt 2 bits))))
  (check-true (client-takes? (odd-number 3072) (bytes 2)))
  (check-true (client-takes? (odd-number 4096) (bytes 2)))
  (check-true (client-takes? (odd-number 3072) (bytes 5)))
  (check-false (client-takes? (odd-number 2048) (bytes 2)))        ; under the size asked for
  (check-false (client-takes? (odd-number 8192) (bytes 2)))        ; over it
  (check-false (client-takes? (nat->bytes (expt 2 3072)) (bytes 2)))   ; even
  (check-false (client-takes? (odd-number 3072) (bytes 1)))        ; not a generator
  (check-false (client-takes? (odd-number 3072) #""))
  (check-false (client-takes? (odd-number 3072) (nat->bytes (- (sub1 (expt 2 3072)) 1))))  ; p-1
  ;; a message that can only follow the group, before it: a protocol error and not a Racket one
  (define (server-gex-code . parts)
    (define s (make-transport 'server (make-transport-config #:kex gex) crypto 0 #:identities identities))
    (code-of (lambda () (for ([p parts]) (transport-receive! s p) (let loop () (when (transport-next! s 0) (loop)))))))
  (define v #"SSH-2.0-test\r\n")
  (define (gex-request lo pref hi) (raw-packet (encode-message (msg:kex-dh-gex-request lo pref hi))))
  (check-equal? (server-gex-code v (raw-packet (kexinit #:kex gex))
                                 (raw-packet (encode-message (msg:kex-dh-gex-init (bytes 2))))) 2)
  (check-equal? (code-of (lambda ()
                           (define c (make-transport 'client (make-transport-config #:kex gex) crypto 0))
                           (transport-receive! c v)
                           (transport-receive! c (raw-packet (kexinit #:kex gex)))
                           (let loop () (when (transport-next! c 0) (loop)))
                           (transport-receive! c (raw-packet (encode-message (msg:kex-dh-gex-reply (ssh-public-blob (host-identity-public (car identities))) (bytes 2) #"x"))))
                           (let loop () (when (transport-next! c 0) (loop)))))
                2)
  ;; a request answers once; a second one is a protocol error, not another group
  (check-equal? (server-gex-code v (raw-packet (kexinit #:kex gex)) (gex-request 2048 3072 8192)) #f)
  (check-equal? (server-gex-code v (raw-packet (kexinit #:kex gex)) (gex-request 2048 3072 8192) (gex-request 2048 3072 8192)) 2)
  ;; sizes that do not rise, and a range with no group in it
  (check-equal? (server-gex-code v (raw-packet (kexinit #:kex gex)) (gex-request 3072 2048 8192)) 2)
  (check-equal? (server-gex-code v (raw-packet (kexinit #:kex gex)) (gex-request 5000 5000 6000)) 3)
  ;; the superseded form carries one size and no bounds, so any size is served a group: the smallest
  ;; that reaches it, or the largest there is
  (for ([n '(1 1024 2048 3000 3072 8192 100000 4294967295)])
    (check-equal? (server-gex-code v (raw-packet (kexinit #:kex gex)) (raw-packet (encode-message (msg:kex-dh-gex-request-old n)))) #f (format "old form, ~a bits" n)))

  ;; and the group's size is reported only for this exchange
  (define p (run! (make-pair #:client (make-transport-config #:kex '("curve25519-sha256")))))
  (check-false (algorithms-group-bits (transport-ready-algorithms (first (ready p))))))

(test-case "openings"
  (define v #"SSH-2.0-test\r\n")
  (check-equal? (server-code #"GET / HTTP/1.1\r\n") 2)
  (check-equal? (server-code (make-bytes 300 65)) 2)
  (check-equal? (server-code #"SSH-1.5-old\r\n") 8)
  (check-equal? (server-code #"SSH-2.0-a\1b\r\n") 2)
  (check-equal? (server-code (bytes-append #"SSH-2.0-" (make-bytes 250 65) #"\r\n")) 2)
  (check-equal? (server-code #"SSH-2.0-test comment\n") #f)
  (check-equal? (server-code #"SSH-1.99-test\r\n") #f)
  (check-equal? (server-code v (raw-packet (bytes 50))) 2)                   ; no authentication in the clear
  (check-equal? (server-code v (raw-packet (bytes 21))) 2)
  (check-equal? (server-code v (raw-packet (encode-message (msg:kex-ecdh-init (make-bytes 32 9))))) 2)
  (check-equal? (server-code v (raw-packet (kexinit)) (raw-packet (kexinit))) 2)
  (check-equal? (server-code v (raw-packet (kexinit)) (raw-packet (encode-message (msg:kex-ecdh-init (make-bytes 32 0))))) 3)
  (check-equal? (server-code v (raw-packet (kexinit #:kex '("diffie-hellman-group1-sha1")))) 3)
  (check-equal? (server-code v #"\377\377\377\377") 2)
  (check-equal? (server-code v #"\0\4\0\1") 2)
  ;; the marker names are never chosen as a method
  (check-equal? (server-code v (raw-packet (kexinit #:kex '("kex-strict-s-v00@openssh.com")))) 3)
  (define c (make-transport 'client (make-transport-config #:banner-limit 100) crypto 0))
  (transport-receive! c #"welcome\r\nto the server\n") (check-false (transport-next! c 0))
  (transport-receive! c (make-bytes 100 65))
  (check-equal? (code-of (lambda () (transport-next! c 0))) 2))

(test-case "strict key exchange allows nothing else; without it IGNORE is allowed"
  (define v #"SSH-2.0-test\r\n")
  (define strict '("curve25519-sha256" "kex-strict-c-v00@openssh.com"))
  (define ignore (raw-packet (encode-message (msg:ignore #"x"))))
  (check-equal? (server-code v ignore (raw-packet (kexinit))) #f)
  (check-equal? (server-code v (raw-packet (kexinit)) ignore) #f)
  (check-equal? (server-code v ignore (raw-packet (kexinit #:kex strict))) 2)
  (check-equal? (server-code v (raw-packet (kexinit #:kex strict)) ignore) 2)
  ;; also between the client's value and its NEWKEYS
  (define init (raw-packet (encode-message (msg:kex-ecdh-init (make-bytes 32 9)))))
  (check-equal? (server-code v (raw-packet (kexinit)) init ignore) #f)
  (check-equal? (server-code v (raw-packet (kexinit #:kex strict)) init ignore) 2))

(test-case "a wrong guess is skipped, a right one is used"
  (define v #"SSH-2.0-test\r\n")
  (define init (raw-packet (encode-message (msg:kex-ecdh-init (make-bytes 32 9)))))
  (define junk (raw-packet (bytes-append (bytes 30) #"junk")))
  (define right (list (car kex-names)))
  (define-values (code s) (server-gets v (raw-packet (kexinit #:guess? #t)) junk init))
  (check-equal? code #f)
  (check-true (and (transport-session-id s) #t))
  (check-equal? (server-code v (raw-packet (kexinit #:kex right #:guess? #t)) junk) 2))

(test-case "which messages reach the layers above"
  (define p (run! (make-pair)))
  (for ([n (in-range 1 256)] #:unless (or (<= 20 n 49) (memv n '(1 2 3 4 7))))
    (define before (length (pair-s-got p)))
    (define c-seen (length (pair-c-got p)))
    (transport-send! (pair-client p) (bytes n 1 2 3))
    (run! p)
    (check-equal? (length (pair-s-got p)) (+ before (if (or (memv n '(5 6)) (>= n 50)) 1 0)) (format "message ~a" n))
    (check-equal? (length (pair-c-got p)) c-seen)))

(test-case "a server refuses to exchange keys again before authentication"
  (define p (run! (make-pair #:auth? #f)))
  (transport-rekey! (pair-client p))
  (check-equal? (code-of (lambda () (run! p))) 3))

(test-case "disconnect"
  (define p (run! (make-pair)))
  (transport-disconnect! (pair-client p) 11 "bye")
  (transport-send! (pair-client p) (app 5))
  (run! p)
  (check-equal? (first (pair-s-got p)) (transport-disconnected 11 "bye"))
  (check-false (transport-take-output! (pair-client p))))
