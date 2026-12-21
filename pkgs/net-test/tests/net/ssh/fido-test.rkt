#lang racket/base
;; net/ssh/fido with an authenticator made of software, which speaks CTAPHID and CTAP2 from the device's side and computes
;; the PIN protocols on its own; and its keys at the system's sshd, when there is one. No real device is involved.

(require rackunit racket/file racket/list racket/string racket/system racket/tcp net/ssh
         net/ssh/crypto/component/rktcrypto net/ssh/crypto/util/interface
         net/ssh/fido/component/authenticator net/ssh/fido/util/cbor net/ssh/fido/util/ctap net/ssh/fido/util/hid net/ssh/fido/util/interface
         net/ssh/key/util/private net/ssh/key/util/public net/ssh/key/util/signer net/ssh/key/component/file
         net/ssh/program/component/pipes net/ssh/program/util/interface)

(define c (make-rktcrypto-ssh-crypto))
(define (sha b) ((ssh-crypto-digest c) 'sha256 b)) (define (hmac k b) ((ssh-crypto-hmac c) 'sha256 k b)) (define (random n) ((ssh-crypto-random-bytes c) n))
(define (hex s) (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16))))

(test-case "CBOR"
  ;; RFC 8949, appendix A
  (for ([t `((0 "00") (23 "17") (24 "1818") (1000 "1903e8") (1000000 "1a000f4240") (18446744073709551615 "1bffffffffffffffff") (-1 "20") (-1000 "3903e7")
             (#f "f4") (#t "f5") (null "f6") (#"" "40") (#"\1\2\3\4" "4401020304") ("" "60") ("\u00fc" "62c3bc") ((1 (2 3) (4 5)) "8301820203820405")
             (,(hash 1 2 3 4) "a201020304") (,(hash "a" 1 "b" '(2 3)) "a26161016162820203"))])
    (check-equal? (cbor-encode (car t)) (hex (cadr t))) (define-values (v end) (cbor-decode (hex (cadr t)))) (check-equal? v (car t)) (check-equal? end (quotient (string-length (cadr t)) 2)))
  (check-equal? (cbor-encode (hash "type" 1 "id" 2)) (hex "a262696402647479706501")))
(test-case "malformed CBOR"
  (for ([s '("" "18" "19ff" "42ff" "61ff" "a1" "a101" "a201020102" "9bffffffffffffffff" "5bffffffffffffffff" "c0" "ff" "f97e00" "8181818181818181818100" "1c")])
    (check-exn exn:fail:cbor? (lambda () (cbor-decode (hex s))) s)))

(test-case "HID reports"
  (for ([n '(0 1 57 58 116 117 1000 7609)])
    (define data (random n)) (define l (message->reports #"abcd" 16 data))
    (check-true (andmap (lambda (r) (= 64 (bytes-length r))) l))
    (define-values (command len first) (report-start #"abcd" (car l)))
    (check-equal? (list command len) (list 16 n))
    (check-equal? (for/fold ([acc first]) ([r (cdr l)] [i (in-naturals)]) (bytes-append acc (report-next #"abcd" r i (- n (bytes-length acc))))) data))
  (check-exn exn:fail? (lambda () (message->reports #"abcd" 16 (make-bytes 7610)))))

;; ================================ the device

;; pin: string or #f; protocol: 1 or 2; behavior: symbols that change what it does
(struct device-state (pin protocol modern? [tries #:mutable] [credentials #:mutable] [touches #:mutable] [log #:mutable] behavior))
(define (make-device-state #:pin [pin #f] #:protocol [protocol 2] #:modern? [modern? #t] #:behavior [behavior '()]) (device-state pin protocol modern? 8 '() 0 '() behavior))
(struct stored (id rp type key resident? user protect))

(define (cose key) (define p (cadr key)) (if (eq? 'ed25519 (car key)) (hash 1 1 3 -8 -1 6 -2 p) (hash 1 2 3 -7 -1 1 -2 (subbytes p 1 33) -3 (subbytes p 33))))
(define (der-int b) (define s (let loop ([b b]) (if (and (> (bytes-length b) 1) (zero? (bytes-ref b 0))) (loop (subbytes b 1)) b))) (define t (if (>= (bytes-ref s 0) 128) (bytes-append #"\0" s) s)) (bytes-append (bytes 2 (bytes-length t)) t))
(define (sign key data) (define raw ((ssh-crypto-sign c) (if (eq? 'ed25519 (car key)) 'ed25519 'ecdsa) key data))
  (if (eq? 'ed25519 (car key)) raw (let ([b (bytes-append (der-int (subbytes raw 0 32)) (der-int (subbytes raw 32)))]) (bytes-append (bytes #x30 (bytes-length b)) b))))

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
        [(4) (hash 1 '("FIDO_2_0" "FIDO_2_1") 2 '("credProtect") 3 (make-bytes 16) 4 (hash "rk" #t "clientPin" (and (device-state-pin state) #t) "pinUvAuthToken" (device-state-modern? state) "credMgmt" #t) 6 (list (device-state-protocol state)))]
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
             (define key (if (= alg -8) (cons 'ed25519 (random 32)) (let-values ([(a b) ((ssh-crypto-kex-generate c) 'p256)]) (cons 'p256 a))))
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

(define data #"what is signed")
(define (check-signature p s) (verify-signature c (ssh-private-public p) (ssh-public-type (ssh-private-public p)) data s))
(define (soon-cancelled? st) (let loop ([n 40]) (or (and (memv 17 (device-state-log st)) #t) (and (positive? n) (begin (sleep 0.05) (loop (sub1 n)))))))
(define (code-of thunk) (with-handlers ([exn:fail:fido? exn:fail:fido-code]) (thunk) 'none))

(test-case "making keys and signing"
  (for* ([type '(ed25519 p256)] [behavior '(() (busy))])
    (define st (make-device-state #:behavior behavior)) (define d (software-device st))
    (define touches 0)
    (define p (make-security-key c d #:type type #:comment "a key" #:on-touch (lambda () (set! touches (add1 touches)))))
    (check-equal? touches 1)
    ;; through a file
    (define q (parse-openssh-private-key c (encode-openssh-private-key c p #"pw" #:rounds 1) #"pw"))
    (check-equal? (ssh-private-sk q) (ssh-private-sk p)) (check-equal? (ssh-private-public q) (ssh-private-public p))
    ;; the key is in the second device
    (define s (security-key-signer c q (lambda () (list (software-device (make-device-state) "other") d)) #:on-touch (lambda () (set! touches (add1 touches)))))
    (define i (check-signature p ((ssh-signer-sign s) (ssh-public-type (ssh-private-public p)) data)))
    (check-equal? i (signature-info 1 258)) (check-equal? touches 2)))
(test-case "PIN"
  (for* ([protocol '(1 2)] [modern? '(#t #f)])
    (define st (make-device-state #:pin "12345" #:protocol protocol #:modern? modern?)) (define d (software-device st))
    (define (pin s) (lambda (name) s))
    (check-equal? (code-of (lambda () (make-security-key c d))) 'pin)
    (define p (make-security-key c d #:verify? #t #:pin (pin "12345")))
    (define (sign p pin) ((ssh-signer-sign (security-key-signer c p (lambda () (list d)) #:pin pin)) "sk-ssh-ed25519@openssh.com" data))
    (check-equal? (signature-info-flags (check-signature p (sign p (pin "12345")))) 5)
    (check-equal? (code-of (lambda () (sign p (pin "99999")))) 'pin-invalid)
    (check-equal? (with-handlers ([exn:fail:fido? exn:fail:fido-retries]) (sign p (pin "99999"))) 6)
    (check-equal? (code-of (lambda () (sign p (pin "123")))) 'pin-invalid) (check-equal? (device-state-tries st) 6 "too short a PIN costs no try")
    (check-equal? (code-of (lambda () (sign p (pin #f)))) 'pin))
  (define d (software-device (make-device-state)))
  (check-equal? (code-of (lambda () (make-security-key c d #:verify? #t #:pin (lambda (n) "12345")))) 'pin-not-set)
  ;; bytes count, not characters
  (define st (make-device-state #:pin "12345"))
  (check-equal? (code-of (lambda () (make-security-key c (software-device st) #:verify? #t #:pin (lambda (n) (make-string 40 #\u4e2d))))) 'pin-invalid)
  (check-equal? (device-state-tries st) 8))
(test-case "a key that its device hides, among several devices"
  ;; the user touches b; `asked`: the devices whose PIN was wanted
  (define a (make-device-state #:pin "11111" #:behavior '(nobody))) (define h (make-device-state #:pin "33333" #:behavior '(hasty))) (define b (make-device-state #:pin "22222"))
  ;; two of them have the same name
  (define da (software-device a "key")) (define dh (software-device h "hasty")) (define db (software-device b "key")) (define dc (software-device (make-device-state) "c"))
  (define (pin n) "22222")
  (define p (make-security-key c db #:verify? #t #:pin pin))
  (define touches 0)
  (define (sign devices #:pin [pin pin] #:refused [refused (make-hash)])
    (set! touches 0)
    (code-of (lambda () ((ssh-signer-sign (security-key-signer c p (lambda () devices) #:pin pin #:touch-time 1 #:refused-pins refused #:on-touch (lambda () (set! touches (add1 touches))))) "sk-ssh-ed25519@openssh.com" data))))
  (define (tries) (map device-state-tries (list a h b)))
  (check-equal? (sign (list dc da dh db)) 'none) (check-equal? touches 2 "to choose, and to sign") (check-equal? (tries) '(8 8 8) "no other device gets the PIN")
  (check-true (soon-cancelled? a) "the others stop waiting")
  (check-equal? (sign (list dc db)) 'none) (check-equal? touches 1 "no choice with one")
  (check-equal? (sign (list da dh)) 'timeout) (check-equal? (tries) '(8 8 8))
  (check-equal? (sign (list dc da)) 'pin-invalid "the only one it can be") (check-equal? (tries) '(7 8 8))
  ;; what one device refused says nothing about another of the same name
  (define refused (make-hash)) (check-equal? (sign (list da) #:refused refused) 'pin-invalid) (check-equal? (sign (list db) #:refused refused) 'none) (check-equal? (tries) '(6 8 8))
  (check-equal? (sign (list dc da) #:pin (lambda (n) "11111")) 'no-key))
(test-case "a wrong PIN is sent once, however many keys there are"
  (define st (make-device-state #:pin "12345")) (define d (software-device st))
  (define keys (for/list ([i 3]) (make-security-key c d #:verify? #t #:pin (lambda (n) "12345"))))
  (define refused (make-hash))
  (for ([k keys]) (check-equal? (code-of (lambda () ((ssh-signer-sign (security-key-signer c k (lambda () (list d)) #:pin (lambda (n) "99999") #:refused-pins refused)) "sk-ssh-ed25519@openssh.com" data))) 'pin-invalid))
  (check-equal? (device-state-tries st) 7))
(test-case "the file is there already"
  (define st (make-device-state #:pin "12345")) (define dir (make-temporary-file "rktfido~a" 'directory)) (define f (build-path dir "id"))
  (call-with-output-file f (lambda (o) (write-string "mine" o)))
  (check-exn #rx"exists" (lambda () (ssh-generate-security-key f (software-device st) #:resident? #t #:pin (lambda (n) "12345"))))
  (check-equal? (device-state-credentials st) '() "nothing is left in the device") (check-equal? (file->string f) "mine")
  (delete-directory/files dir))
(test-case "keys kept in the device"
  (define st (make-device-state #:pin "12345")) (define d (software-device st)) (define (pin n) "12345")
  (check-equal? (resident-keys c d #:pin pin) '())
  (define a (make-security-key c d #:resident? #t #:pin pin #:user "one")) (define b (make-security-key c d #:resident? #t #:verify? #t #:type 'p256 #:pin pin #:application "ssh:two" #:user "two"))
  (define e (make-security-key c d #:resident? #t #:pin pin #:user "three"))
  (make-security-key c d #:pin pin)
  (define l (resident-keys c d #:pin pin))
  (check-equal? (map ssh-private-public l) (map ssh-private-public (list a e b))) (check-equal? (map ssh-private-sk l) (map ssh-private-sk (list a e b))) (check-equal? (map ssh-private-comment l) '("one" "three" "two")))
(test-case "what can go wrong"
  (define st (make-device-state)) (define d (software-device st)) (define p (make-security-key c d))
  (define (sign . devices) (code-of (lambda () ((ssh-signer-sign (security-key-signer c p (lambda () devices) #:touch-time 0.3)) "sk-ssh-ed25519@openssh.com" data))))
  (define (like . behavior) (define s (make-device-state #:behavior behavior)) (set-device-state-credentials! s (device-state-credentials st)) s)
  (check-equal? (sign) 'no-device) (check-equal? (sign (software-device (make-device-state))) 'no-key)
  (check-equal? (sign (software-device (like 'refuse)) d) 'operation-denied "a refusal is final")
  (define nobody (like 'nobody)) (check-equal? (sign (software-device nobody)) 'timeout) (sleep 0.1) (check-equal? (car (device-state-log nobody)) 17 "the device is told to stop")
  (check-equal? (sign (software-device (like 'garbage))) 'transport) (check-equal? (sign (software-device (like 'garbage)) d) 'none "the next device is asked")
  (check-equal? (sign (software-device (like 'bad-signature))) 'transport)
  (check-equal? (code-of (lambda () (make-security-key c (software-device (make-device-state #:behavior '(wrong-rp)))))) 'transport)
  (check-equal? (sign (software-device (like 'silent))) 'timeout)
  (define broken (fido-device "broken" (lambda () (fido-link (lambda (r) (error "input/output error")) (make-channel) void)) "b"))
  (check-equal? (sign broken d) 'none) (check-equal? (sign broken) 'transport)
  ;; another program's report in the middle of our answer
  (define noisy
    (fido-device "noisy" (lambda ()
                           (define l ((fido-device-open d))) (define out (make-channel))
                           (define t (thread (lambda () (let loop () (define r (sync (fido-link-receive-evt l))) (channel-put out r)
                                                          (when (eqv? 0 (bytes-ref r 4)) (channel-put out (car (message->reports #"othr" 63 #"\6")))) (loop)))))
                           (fido-link (fido-link-send l) out (lambda () (kill-thread t) ((fido-link-close l))))) "n"))
  (check-equal? (code-of (lambda () (make-security-key c noisy))) 'none)
  (check-exn exn:fail:contract? (lambda () (make-security-key c d #:application "web")))
  (check-exn exn:fail:contract? (lambda () (private->signer c p))))

(define sshd (for/or ([p '("/usr/sbin/sshd")]) (and (file-exists? p) p)))
(define keygen (find-executable-path "ssh-keygen"))
(when (and sshd keygen (memq (system-type 'os*) '(macosx linux)))
  (test-case "the system's ssh-keygen and sshd with these keys"
    (define dir (make-temporary-file "/tmp/rktfido~a" 'directory)) (define (path n) (path->string (build-path dir n)))
    (define d (software-device (make-device-state)))
    (define keys (for/list ([t '(ed25519 p256)]) (define k (make-security-key c d #:type t #:comment (symbol->string t))) (write-key-files! c k (path (symbol->string t))) k))
    (for ([k keys] [n '("ed25519" "p256")])
      (define o (open-output-string)) (parameterize ([current-output-port o]) (check-true (system* keygen "-y" "-f" (path n))))
      (check-equal? (take (string-split (get-output-string o)) 2) (take (string-split (file->string (path (string-append n ".pub")))) 2)))
    (ssh-generate-key (path "host"))
    (call-with-output-file (path "ak") (lambda (o) (for ([n '("ed25519" "p256")]) (write-string (file->string (path (string-append n ".pub"))) o))))
    (define port (let* ([l (tcp-listen 0 5 #t "127.0.0.1")] [p (let-values ([(a b c d) (tcp-addresses l #t)]) b)]) (tcp-close l) p))
    (call-with-output-file (path "config") (lambda (o) (fprintf o "Port ~a\nListenAddress 127.0.0.1\nHostKey ~a\nAuthorizedKeysFile ~a\nStrictModes no\nUsePAM no\nPidFile none\n" port (path "host") (path "ak"))))
    (define srv (spawn-with-pipes sshd (map string->bytes/utf-8 (list "-D" "-e" "-f" (path "config"))) (list (cons #"PATH" #"/usr/bin:/bin"))))
    (define user (car (string-split (let ([o (open-output-string)]) (parameterize ([current-output-port o]) (system* (find-executable-path "id") "-un")) (get-output-string o)))))
    (dynamic-wind
     void
     (lambda ()
       (for ([k keys])
         (define s (security-key-signer c k (lambda () (list d))))
         (define cl (let try ([n 100]) (or (with-handlers ([(lambda (e) (and (exn:fail:network? e) (positive? n))) (lambda (e) #f)])
                                             (ssh-connect "127.0.0.1" #:port port #:user user #:identities '() #:agent #f #:credentials (list (key-credential s)) #:known-hosts (list (path "kh")) #:new-host 'add)) (begin (sleep 0.05) (try (sub1 n))))))
         (define-values (st out err) (ssh-run cl "echo in")) (check-equal? out #"in\n")
         (ssh-client-close! cl)))
     (lambda () ((program-signal! srv) 15) ((program-wait srv))))
    (delete-directory/files dir)))
