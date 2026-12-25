#lang racket/base
;; An authenticator made of software: it speaks CTAPHID and CTAP2 from the device's side and computes the PIN
;; protocols on its own, so the tests need no real device. fido-test.rkt drives it directly; openssh-test.rkt
;; uses it for the security keys it hands to OpenSSH.

(require racket/list
         net/ssh/crypto/component/rktcrypto net/ssh/crypto/util/interface
         net/ssh/fido/util/cbor net/ssh/fido/util/ctap net/ssh/fido/util/hid net/ssh/fido/util/interface)

(provide (struct-out device-state) make-device-state (struct-out stored) software-device)

(define c (make-rktcrypto-ssh-crypto))
(define (sha b) ((ssh-crypto-digest c) 'sha256 b))
(define (hmac k b) ((ssh-crypto-hmac c) 'sha256 k b))
(define (random n) ((ssh-crypto-random-bytes c) n))
(define (hex s) (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16))))

;; pin: string or #f; protocol: 1 or 2; behavior: symbols that change what it does
(struct device-state (pin protocol modern? [tries #:mutable] [credentials #:mutable] [touches #:mutable] [log #:mutable] behavior))
(define (make-device-state #:pin [pin #f] #:protocol [protocol 2] #:modern? [modern? #t] #:behavior [behavior '()]) (device-state pin protocol modern? 8 '() 0 '() behavior))
(struct stored (id rp type key resident? user protect))

(define (cose key)
  (define p (cadr key))
  (case (car key)
    [(ed25519) (hash 1 1 3 -8 -1 6 -2 p)]
    [(p384) (hash 1 2 3 -35 -1 2 -2 (subbytes p 1 49) -3 (subbytes p 49))]
    [else (hash 1 2 3 -7 -1 1 -2 (subbytes p 1 33) -3 (subbytes p 33))]))
(define (der-int b) (define s (let loop ([b b]) (if (and (> (bytes-length b) 1) (zero? (bytes-ref b 0))) (loop (subbytes b 1)) b))) (define t (if (>= (bytes-ref s 0) 128) (bytes-append #"\0" s) s)) (bytes-append (bytes 2 (bytes-length t)) t))
(define (sign key data)
  (define raw ((ssh-crypto-sign c) (if (eq? 'ed25519 (car key)) 'ed25519 'ecdsa) key data))
  (cond
    [(eq? 'ed25519 (car key)) raw]
    [else (define n (quotient (bytes-length raw) 2))
          (define b (bytes-append (der-int (subbytes raw 0 n)) (der-int (subbytes raw n))))
          (bytes-append (bytes #x30 (bytes-length b)) b)]))

(define (software-device state [name "software"])
  (define (open)
    (define out (make-channel)) (define cancelled? #f) (define in (make-channel)) (define token (random 32)) (define-values (dpriv dpub) ((ssh-crypto-kex-generate c) 'p256))
    (define behavior (device-state-behavior state))
    (define (answer ch command data) (for ([r (message->reports ch command data)]) (channel-put out r)))
    (define (read-message) (define r (channel-get in)) (define ch (subbytes r 0 4)) (define-values (command n first) (report-start ch r))
      (if command (let loop ([data first] [i 0]) (if (< (bytes-length data) n) (loop (bytes-append data (report-next ch (channel-get in) i (- n (bytes-length data)))) (add1 i)) (values ch command data))) (read-message)))
    (define (check-auth h param at message) (cond [(not (hash-ref h param #f)) #f]
                                                  [else (define m (hmac token message)) (unless (equal? (hash-ref h param) (if (= 1 (hash-ref h at)) (subbytes m 0 16) m)) (raise #x33)) #t]))
    (define (touch ch) (set-device-state-touches! state (add1 (device-state-touches state)))
      (for ([i 3]) (answer ch 59 (bytes 2)) (sleep 0.01)) (when (memq 'nobody behavior)
        (let loop ()
          (define m (sync/timeout 0.05 in))
          (cond [(and m (= (bytes-ref m 4) (+ 128 17))) (set-device-state-log! state (cons 17 (device-state-log state))) (raise #x2D)]
                [else (answer ch 59 (bytes 2)) (loop)]))) (when (memq 'refuse behavior) (raise #x27)))
    (define next-list '())
    (define (handle ch command h)
      (define (auth-flags touched? verified? . more) (apply + (if touched? 1 0) (if verified? 4 0) more))
      (case command
        [(4) (hash 1 '("FIDO_2_0" "FIDO_2_1") 2 (if (memq 'no-protection behavior) '() '("credProtect")) 3 (make-bytes 16) 4 (hash "rk" #t "clientPin" (and (device-state-pin state) #t) "pinUvAuthToken" (device-state-modern? state) "credMgmt" #t) 6 (list (device-state-protocol state)))]
        [(6) (define protocol (hash-ref h 1)) (unless (= protocol (device-state-protocol state)) (raise 2))
             (case (hash-ref h 2)
               [(1) (hash 3 (device-state-tries state))]
               [(2) (hash 1 (hash 1 2 3 -25 -1 1 -2 (subbytes dpub 1 33) -3 (subbytes dpub 33)))]
               [(5 9) (when (and (= 9 (hash-ref h 2)) (not (hash-ref h 9 #f))) (raise #x14))
                      (define theirs (hash-ref h 3)) (define z ((ssh-crypto-kex-shared c) 'p256 dpriv (bytes-append #"\4" (hash-ref theirs -2) (hash-ref theirs -3))))
                      (define key (if (= 1 protocol) (sha z) (hmac (hmac (make-bytes 32 0) z) #"CTAP2 AES key\1")))
                      (define enc (hash-ref h 6)) (define-values (iv body) (if (= 1 protocol) (values (make-bytes 16 0) enc) (values (subbytes enc 0 16) (subbytes enc 16))))
                      (when (zero? (device-state-tries state)) (raise #x32))
                      (cond [(equal? ((ssh-crypto-cbc-decrypt c) key iv body) (subbytes (sha (string->bytes/utf-8 (device-state-pin state))) 0 16))
                             (set-device-state-tries! state 8)
                             (define iv2 (if (= 1 protocol) (make-bytes 16 0) (random 16)))
                             (hash 2 (bytes-append (if (= 1 protocol) #"" iv2) ((ssh-crypto-cbc-encrypt c) key iv2 token)))]
                            [else (set-device-state-tries! state (sub1 (device-state-tries state))) (raise #x31)])])]
        [(1) ;; an empty proof of the PIN: only asks whether the user means this device
             (when (equal? #"" (hash-ref h 8 #f)) (unless (memq 'hasty behavior) (touch ch)) (raise (if (device-state-pin state) #x31 #x35)))
             (define verified? (check-auth h 8 9 (hash-ref h 1)))
             (when (and (device-state-pin state) (not verified?)) (raise #x36))
             (define alg (hash-ref (car (hash-ref h 4)) "alg")) (define rp (hash-ref (hash-ref h 2) "id"))
             (touch ch)
             (define key
               (case alg
                 [(-8) (cons 'ed25519 (random 32))]
                 [(-35) (let-values ([(a b) ((ssh-crypto-kex-generate c) 'p384)]) (cons 'p384 a))]
                 [else (let-values ([(a b) ((ssh-crypto-kex-generate c) 'p256)]) (cons 'p256 a))]))
             (define id (random 64)) (define pub ((ssh-crypto-public-key c) key))
             (define rk? (hash-ref (hash-ref h 7 (hash)) "rk" #f))
             (set-device-state-credentials! state (append (device-state-credentials state) (list (stored id rp alg key rk? (hash-ref h 3) (hash-ref (hash-ref h 6 (hash)) "credProtect" 1)))))
             (hash 1 "packed" 2 (bytes-append (sha (string->bytes/utf-8 (if (memq 'wrong-rp behavior) "ssh:other" rp))) (bytes (auth-flags #t verified? #x40)) (hex "00000007") (make-bytes 16) (hex "0040") id (cbor-encode (cose pub))) 3 (hash))]
        [(2) (define verified? (check-auth h 6 7 (hash-ref h 2))) (define up? (hash-ref (hash-ref h 5 (hash)) "up" #t))
             (define wanted (map (lambda (x) (hash-ref x "id")) (hash-ref h 3)))
             (define cr (for/first ([s (device-state-credentials state)] #:when (and (member (stored-id s) wanted) (equal? (stored-rp s) (hash-ref h 1)))) s))
             (unless (and cr (or verified? (not (eqv? 3 (stored-protect cr))))) (raise #x2E))
             (when up? (touch ch))
             (define data (bytes-append (sha (string->bytes/utf-8 (hash-ref h 1))) (bytes (auth-flags up? verified?)) (hex "00000102")))
             (hash 1 (hash "id" (stored-id cr) "type" "public-key") 2 data 3 (if (memq 'bad-signature behavior) #"\60\0" (sign (stored-key cr) (bytes-append data (hash-ref h 2)))))]
        [(10) (define sub (hash-ref h 1))
              (when (memv sub '(2 4)) (unless (check-auth h 4 3 (bytes-append (bytes sub) (if (hash-ref h 2 #f) (cbor-encode (hash-ref h 2)) #""))) (raise #x36)))
              (define rk (filter stored-resident? (device-state-credentials state)))
              (case sub
                [(2) (define rps (remove-duplicates (map stored-rp rk))) (when (null? rps) (raise #x2E))
                     (define l (for/list ([r rps]) (hash 3 (hash "id" r) 4 (sha (string->bytes/utf-8 r))))) (set! next-list (cdr l)) (hash-set (car l) 5 (length l))]
                [(4) (define l (for/list ([s rk] #:when (equal? (sha (string->bytes/utf-8 (stored-rp s))) (hash-ref (hash-ref h 2) 1)))
                                 (hash 6 (stored-user s) 7 (hash "id" (stored-id s) "type" "public-key") 8 (cose ((ssh-crypto-public-key c) (stored-key s))) 10 (stored-protect s))))
                     (set! next-list (cdr l)) (hash-set (car l) 9 (length l))]
                [(3 5) (begin0 (car next-list) (set! next-list (cdr next-list)))])]
        [else (raise 1)]))
    (define t (thread (lambda ()
      (let loop ()
        (define-values (ch command data) (read-message))
        (set-device-state-log! state (cons command (device-state-log state)))
        (cond
          [(memq 'silent behavior) (loop)]
          [(= command 6) ;; what is meant for another program first
                         (answer ch 6 (bytes-append (random 8) #"\0\0\0\7" (bytes 2 0 0 0 4)))
                         (answer ch 6 (bytes-append data #"\0\0\0\5" (bytes 2 0 0 0 4))) (loop)]
          [(= command 17) (loop)]
          [(memq 'garbage behavior) (answer ch 16 #"\0\377\377") (loop)]
          [(and (memq 'busy behavior) (odd? (length (device-state-log state)))) (answer ch 63 (bytes 6)) (loop)]
          [else
           (define-values (request end) (if (= 1 (bytes-length data)) (values (hash) 1) (cbor-decode data 1)))
           (define r (with-handlers ([byte? values]) (handle ch (bytes-ref data 0) request)))
           (answer #"zzzz" 16 #"\0")       ; another channel's
           (answer ch 16 (if (byte? r) (bytes r) (bytes-append #"\0" (cbor-encode r)))) (loop)])))))
    (define pump (make-channel))
    ;; a device takes reports whether or not somebody reads its answers
    (define buffer (thread (lambda () (let loop () (channel-put in (thread-receive)) (loop)))))
    (fido-link (lambda (r) (thread-send buffer r)) out (lambda () (thread (lambda () (sleep 0.3) (kill-thread t) (kill-thread buffer))))))
  (fido-device name open state))
