#lang racket/base
;; net/ssh/fido with an authenticator made of software, which speaks CTAPHID and CTAP2 from the device's side and computes
;; the PIN protocols on its own; and its keys at the system's sshd, when there is one. No real device is involved.

(require rackunit racket/file racket/list racket/port racket/string racket/system racket/tcp net/ssh
         net/ssh/crypto/component/rktcrypto net/ssh/crypto/util/interface
         net/ssh/fido/component/authenticator net/ssh/fido/util/cbor net/ssh/fido/util/ctap net/ssh/fido/util/hid net/ssh/fido/util/interface
         net/ssh/key/util/private net/ssh/key/util/public net/ssh/key/util/signer net/ssh/key/component/file
         net/ssh/program/component/pipes net/ssh/program/util/interface
         "private/fido-device.rkt")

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

(define data #"what is signed")
(define (check-signature p s) (verify-signature c (ssh-private-public p) (ssh-public-type (ssh-private-public p)) data s))
(define (soon-cancelled? st) (let loop ([n 40]) (or (and (memv 17 (device-state-log st)) #t) (and (positive? n) (begin (sleep 0.05) (loop (sub1 n)))))))
(define (code-of thunk) (with-handlers ([exn:fail:fido? exn:fail:fido-code]) (thunk) 'none))

(test-case "making keys and signing"
  (for* ([type '(ed25519 p256 p384)] [behavior '(() (busy))])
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
    (check-equal? i (signature-info 1 258 #f #f #f)) (check-equal? touches 2)))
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
(test-case "a device that cannot protect keys"
  ;; it would leave out what it does not know, and sign without the PIN for whoever changes the flag in the key's file
  (define st (make-device-state #:pin "12345" #:behavior '(no-protection)))
  (define (make #:verify? [verify? #f] #:resident? [resident? #f]) (make-security-key c (software-device st) #:verify? verify? #:resident? resident? #:pin (lambda (n) "12345")))
  (check-equal? (code-of (lambda () (make #:verify? #t))) 'unsupported)
  (check-equal? (code-of (lambda () (make #:resident? #t))) 'unsupported)
  (check-equal? (device-state-credentials st) '()) (check-equal? (device-state-touches st) 0)
  (check-pred ssh-private? (make)))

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
    (define known
      (let ([o (open-output-string)])
        (parameterize ([current-output-port o] [current-error-port (open-output-nowhere)])
          (void (system* keygen "-Q" "key")))
        (string-split (get-output-string o))))
    (define types (for/list ([t '(ed25519 p256 p384)]
                            #:when (member (case t
                                             [(ed25519) "sk-ssh-ed25519@openssh.com"]
                                             [(p256) "sk-ecdsa-sha2-nistp256@openssh.com"]
                                             [else "sk-ecdsa-sha2-nistp384@openssh.com"])
                                           known))
                    t))
    (define names (map symbol->string types))
    (define keys (for/list ([t types]) (define k (make-security-key c d #:type t #:comment (symbol->string t))) (write-key-files! c k (path (symbol->string t))) k))
    (for ([k keys] [n names])
      (define o (open-output-string)) (parameterize ([current-output-port o]) (check-true (system* keygen "-y" "-f" (path n))))
      (check-equal? (take (string-split (get-output-string o)) 2) (take (string-split (file->string (path (string-append n ".pub")))) 2)))
    (ssh-generate-key (path "host"))
    (call-with-output-file (path "ak") (lambda (o) (for ([n names]) (write-string (file->string (path (string-append n ".pub"))) o))))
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
