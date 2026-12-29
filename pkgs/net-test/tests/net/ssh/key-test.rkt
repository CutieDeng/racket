#lang racket/base
;; net/ssh keys: the files under keys/ were made by OpenSSH's ssh-keygen (throwaway keys, used nowhere
;; else). Private key formats, passphrases, fingerprints, certificates, known_hosts, authorized_keys.

(require rackunit net/base64 racket/file racket/list racket/runtime-path racket/string
         net/ssh/crypto/util/interface
         net/ssh/crypto/component/rktcrypto
         net/ssh/key/util/public
         net/ssh/key/util/composite
         net/ssh/key/util/private
         net/ssh/key/util/signer
         net/ssh/key/util/authorize net/ssh/key/util/known-hosts
         net/ssh/key/component/file
         net/ssh/wire/util/codec
         net/ssh/wire/util/error net/ssh/wire/util/message
         net/ssh/auth/util/server net/ssh/auth/util/event)

(define-runtime-path keys "keys")
(define c (make-rktcrypto-ssh-crypto))
(define (file n) (path->string (build-path keys n)))
(define (pub n) (read-public-key-file (file n)))
(define pass #"correct horse")
(define 2026-06 1780272000)

(define (sign-ok? signer verify-with)
  (for/and ([alg (algorithms-for-key (ssh-signer-public signer))])
    (define sig ((ssh-signer-sign signer) alg #"data"))
    (and (signature-info? (verify-signature c verify-with alg #"data" sig))
         (not (verify-signature c verify-with alg #"date" sig)))))

(test-case "private keys in every format"
  (for ([f '("ed25519" "ecdsa256" "ecdsa384" "ecdsa521" "rsa" "rsa8192" "rsa-pkcs1" "rsa-pkcs8" "ecdsa384-sec1" "ed25519-enc" "ed25519-gcm" "rsa-enc" "ecdsa521-pkcs8-enc")]
        [p '("ed25519" "ecdsa256" "ecdsa384" "ecdsa521" "rsa" "rsa8192" "rsa" "rsa" "ecdsa384" "ed25519-enc" "ed25519-gcm" "rsa-enc" "ecdsa521")])
    (define k (read-private-key-file c (file f) (lambda () pass)))
    (define public (pub (string-append p ".pub")))
    (check-equal? (ssh-public-blob (ssh-private-public k)) (ssh-public-blob public) f)
    (check-true (sign-ok? (private->signer c k) public) f)))

(test-case "passphrases"
  (for ([f '("ed25519-enc" "ed25519-gcm" "rsa-enc")])
    (define bs (file->bytes (file f)))
    (check-true (openssh-key-encrypted? bs))
    (check-equal? (ssh-public-blob (openssh-key-public bs)) (ssh-public-blob (pub (string-append f ".pub"))))
    (check-exn (lambda (e) (and (exn:fail:ssh:passphrase? e) (exn:fail:ssh:passphrase-missing? e))) (lambda () (read-private-key c bs)))
    (check-exn (lambda (e) (and (exn:fail:ssh:passphrase? e) (not (exn:fail:ssh:passphrase-missing? e)))) (lambda () (read-private-key c bs #"wrong")))
    (check-exn #rx"bcrypt rounds" (lambda () (parse-openssh-private-key c bs pass #:max-rounds 3))))
  (check-false (openssh-key-encrypted? (file->bytes (file "rsa"))))
  (define asked 0)
  (read-private-key-file c (file "ed25519") (lambda () (set! asked (add1 asked)) pass))
  (check-equal? asked 0))

(test-case "damaged private keys raise exn:fail, whatever byte changes"
  (define bs (file->bytes (file "ed25519")))
  (define body-start (cdar (regexp-match-positions #rx#"KEY-----\n" bs)))
  (define ok 0)
  (for ([i (in-range body-start (- (bytes-length bs) 40) 3)])
    (define b (bytes-copy bs))
    (bytes-set! b i (if (eq? 65 (bytes-ref b i)) 66 65))
    (with-handlers ([exn:fail? void]) (read-private-key c b) (set! ok (add1 ok))))
    ;; nothing verifies the comment (16 bytes, so 7 or 8 of the characters tried) and the line ends
  (check-true (< ok 14) (format "~a accepted" ok))
  (for ([n (in-range 0 (bytes-length bs) 17)]) (check-exn exn:fail? (lambda () (read-private-key c (subbytes bs 0 n))))))

(test-case "fingerprints as ssh-keygen prints them"
  (define lines (file->lines (file "fingerprints")))
  (for ([f (directory-list keys)] #:when (regexp-match? #rx"[.]pub$" (path->string f)))
    (define p (read-public-key-file (build-path keys f)))
    (define comment (regexp-replace #rx"[.]pub$" (path->string f) ""))
    (check-true (for/or ([l lines]) (and (string-contains? l (string-append (public-fingerprint c p) " " comment " test")) #t)) comment))
  ;; a certificate has the fingerprint of its key
  (check-equal? (public-fingerprint c (pub "host-ok.cert")) (public-fingerprint c (pub "ed25519.pub"))))

(test-case "certificates"
  (define (problem f kind name [now 2026-06] #:known [known '()]) (certificate-problem c (pub f) kind name now #:known-critical known))
  (check-false (problem "host-ok.cert" 'host "host.example.com"))
  (check-false (problem "host-ok.cert" 'host "HOST.example.com"))
  (check-false (problem "host-ok.cert" 'host "a.wild.example.com"))
  (check-false (problem "host-rsa.cert" 'host "host.example.com"))
  (check-false (problem "host-p256.cert" 'host "host.example.com" 0))
  (check-regexp-match #rx"not for" (problem "host-ok.cert" 'host "other.example.com"))
  (check-regexp-match #rx"not a user" (problem "host-ok.cert" 'user "host.example.com"))
  (check-regexp-match #rx"expired" (problem "host-expired.cert" 'host "host.example.com"))
  (check-regexp-match #rx"not valid yet" (problem "host-ok.cert" 'host "host.example.com" 1000))
  (check-regexp-match #rx"no principals" (problem "host-any.cert" 'host "host.example.com"))
  (check-false (problem "user-ok.cert" 'user "bob"))
  (check-regexp-match #rx"not for" (problem "user-ok.cert" 'user "Bob"))
  (check-regexp-match #rx"force-command" (problem "user-force.cert" 'user "alice"))
  (check-false (problem "user-force.cert" 'user "alice" #:known '("force-command")))
  (define cert (ssh-public-cert (pub "user-force.cert")))
  (check-equal? (ssh-cert-serial cert) 42)
  (check-equal? (hash-ref (ssh-cert-critical cert) "force-command") (sstring "/bin/true"))
  (check-false (hash-has-key? (ssh-cert-extensions cert) "permit-pty"))
  (check-true (hash-has-key? (ssh-cert-extensions cert) "permit-port-forwarding"))
  (check-equal? (ssh-public-blob (ssh-cert-ca cert)) (ssh-public-blob (pub "ca.pub")))
  ;; every byte is signed, or is the signature
  (define blob (ssh-public-blob (pub "host-ok.cert")))
  (for ([i (in-range (bytes-length blob))])
    (define b (bytes-copy blob)) (bytes-set! b i (bitwise-xor 1 (bytes-ref b i)))
    (define r (with-handlers ([exn:fail:ssh? (lambda (e) 'malformed)])
                (certificate-problem c (parse-public-blob b) 'host "host.example.com" 2026-06)))
    (check-true (and r #t) (format "byte ~a" i)))
  (check-equal? (algorithms-for-key (pub "host-rsa.cert")) '("rsa-sha2-512-cert-v01@openssh.com" "rsa-sha2-256-cert-v01@openssh.com"))
  (check-exn #rx"another key" (lambda () (private->signer c (read-private-key-file c (file "rsa")) #:certificate (pub "host-ok.cert")))))

(test-case "security key signatures"
  ;; made here as a device would: SHA-256(application) flags counter SHA-256(data)
  (define (sha b) ((ssh-crypto-digest c) 'sha256 b))
  (for ([type '(ed25519 p256 p384)]
        [name '("sk-ssh-ed25519@openssh.com" "sk-ecdsa-sha2-nistp256@openssh.com" "sk-ecdsa-sha2-nistp384@openssh.com")]
        [curve '(#f "nistp256" "nistp384")])
    (define priv (cons type ((ssh-crypto-random-bytes c) (if (eq? type 'p384) 48 32))))
    (define q (cadr ((ssh-crypto-public-key c) priv)))
    (define key (parse-public-blob (bytes-append (sstring name) (if curve (sstring curve) #"") (sstring q) (sstring "ssh:"))))
    (check-equal? (ssh-public-application key) #"ssh:")
    (define (sig flags counter)
      (define raw ((ssh-crypto-sign c) (if (eq? type 'ed25519) 'ed25519 'ecdsa) priv (bytes-append (sha #"ssh:") (bytes flags) (u32 counter) (sha #"data"))))
      (bytes-append (encode-signature name raw) (bytes flags) (u32 counter)))
    (check-equal? (verify-signature c key name #"data" (sig 1 7)) (signature-info 1 7 #f #f #f))
    (check-equal? (verify-signature c key name #"data" (sig 0 7)) (signature-info 0 7 #f #f #f))
    (define s (sig 1 7))
    (define changed (bytes-copy s)) (bytes-set! changed (- (bytes-length s) 5) 5)
    (check-false (verify-signature c key name #"data" changed))
    (check-false (verify-signature c key name #"data" (subbytes s 0 (- (bytes-length s) 5))))))

(test-case "WebAuthn signatures of a security key"
  ;; A browser signs its own clientData, whose preamble carries the data as the challenge (PROTOCOL.u2f).
  (define (sha b) ((ssh-crypto-digest c) 'sha256 b))
  (define (b64url bs)
    (define a #"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    (define o (open-output-bytes))
    (for ([i (in-range 0 (bytes-length bs) 3)])
      (define (at k) (if (< (+ i k) (bytes-length bs)) (bytes-ref bs (+ i k)) 0))
      (define v (+ (* 65536 (at 0)) (* 256 (at 1)) (at 2)))
      (for ([k 4] #:when (<= k (min 3 (- (bytes-length bs) i))))
        (write-byte (bytes-ref a (bitwise-and 63 (arithmetic-shift v (* -6 (- 3 k))))) o)))
    (get-output-bytes o))
  (for ([type '(p256 p384)]
        [name '("sk-ecdsa-sha2-nistp256@openssh.com" "sk-ecdsa-sha2-nistp384@openssh.com")]
        [curve '("nistp256" "nistp384")])
    (define algorithm (string-append "webauthn-" name))
    (define priv (cons type ((ssh-crypto-random-bytes c) (if (eq? type 'p384) 48 32))))
    (define q (cadr ((ssh-crypto-public-key c) priv)))
    (define key (parse-public-blob (bytes-append (sstring name) (sstring curve) (sstring q) (sstring "ssh:"))))
    (define data #"data")
    (define origin "https://example.com")
    (define (client-data [challenge (b64url data)] [org origin])
      (bytes-append #"{\"type\":\"webauthn.get\",\"challenge\":\"" challenge #"\",\"origin\":\"" (string->bytes/utf-8 org)
                    #"\",\"crossOrigin\":false}"))
    (define (sig flags counter #:client [cd (client-data)] #:origin [org origin] #:extensions [exts #""])
      (define raw ((ssh-crypto-sign c) 'ecdsa priv
                   (bytes-append (sha #"ssh:") (bytes flags) (u32 counter) exts (sha cd))))
      (bytes-append (encode-signature algorithm raw) (bytes flags) (u32 counter)
                    (sstring (string->bytes/utf-8 org)) (sstring cd) (sstring exts)))
    ;; a valid signature hands back what the browser signed: the origin as it came, its clientData and
    ;; the authenticator's extensions, none of it judged here
    (check-equal? (verify-signature c key algorithm data (sig 1 9)) (signature-info 1 9 origin (client-data) #"") name)
    (check-equal? (ssh-public-type key) name "the key type is the plain one")
    ;; the challenge must be this very data
    (check-false (verify-signature c key algorithm #"other" (sig 1 9)) "another message")
    (check-false (verify-signature c key algorithm data (sig 1 9 #:client (client-data (b64url #"other")))) "another challenge")
    ;; the origin in clientData must be the one sent, and may not carry a quote
    (check-false (verify-signature c key algorithm data (sig 1 9 #:client (client-data (b64url data) "https://evil.example"))) "another origin")
    (check-false (verify-signature c key algorithm data (sig 1 9 #:origin "https://a\".example")) "a quote in the origin")
    ;; the attested-data bit may not be set, and the extension-data bit says whether extensions follow
    (check-false (verify-signature c key algorithm data (sig #x41 9)) "attested data")
    (check-false (verify-signature c key algorithm data (sig #x81 9)) "no extensions but the bit is set")
    (check-false (verify-signature c key algorithm data (sig 1 9 #:extensions #"x")) "extensions but the bit is clear")
    (check-equal? (verify-signature c key algorithm data (sig #x81 9 #:extensions #"x")) (signature-info #x81 9 origin (client-data) #"x") "extensions")
    ;; another origin, signed with its own clientData, verifies and is reported as it came
    (let* ([org "https://other.example"] [cd (client-data (b64url data) org)])
      (check-equal? (verify-signature c key algorithm data (sig 1 9 #:client cd #:origin org)) (signature-info 1 9 org cd #"") "another origin"))))

;; draft-ietf-sshm-composite-sigs-01: its example keys, whose blobs are given here by their SHA-256; keys/draft-*.sig are
;; signatures of "hello" that OpenSSL made with them, both halves joined.
(define (unhex s) (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16))))
(define (sha bs) ((ssh-crypto-digest c) 'sha256 bs))
(define hybrid-types '(mldsa44-ed25519 mldsa87-p384))
(test-case "hybrid keys: the draft's examples, OpenSSL's signatures"
  (for ([type hybrid-types]
        [name '("ssh-mldsa44-ed25519" "ssh-mldsa87-p384")]
        [secret '("2f0fd808e03d87f54b8c1e0ea2e69e91f6d1314d33e0d242d10be430217b5eda5411f8c34d986692b54cda494da722e14376165fb449e0fe91300664883c6f68"
                  "6892e5d6802b31b0f8e2f1ff554184aa0f2c54688da7596c12c555617e7c8e5495374a69aad621a53534d711fc4c394ba4303529982091bfd21ac46a4892a2e34da5e4378a0c3851da644e19be64e6d2")]
        [public-sha '("2eb99bdc32f68032042d5e9865fac1b6a90496ffe7f5f1099c46822fa2287928" "db7feec102ec9bad805f2a068069c5a324ab928e9bca04ce20c4742c9b893cdd")]
        [private-sha '("0dd5f7d250f6307a94a969fa08dbba0652c586b531c3803970a04fb36e3f3a68" "a77a3941f7c852cf408bf0a6cbeadda9a3a3d610ec8d83260f050851bd4af275")])
    (define key (cons type (unhex secret)))
    (define public (crypto-key->public ((ssh-crypto-public-key c) key)))
    (check-equal? (ssh-public-type public) name)
    (check-equal? (sha (ssh-public-blob public)) (unhex public-sha))
    (check-equal? (sha (bytes-append (ssh-public-blob public) (sstring (composite-private->wire type (cdr key))))) (unhex private-sha))
    (check-equal? (parse-public-blob (ssh-public-blob public)) public)
    (define theirs (file->bytes (file (format "draft-~a.sig" type))))
    (define sig (bytes-append (sstring name) (sstring (composite-signature->wire type theirs))))
    (check-pred signature-info? (verify-signature c public name #"hello" sig))
    (check-false (verify-signature c public name #"hellp" sig))
    (check-true (sign-ok? (private->signer c (ssh-private public key #f "")) public))))

(define (hybrid type) (generate-private-key c type ""))
;; a certificate as ssh-keygen -s makes it
(define (certify k name ca ca-algorithm #:kind [kind 2] #:principals [principals '("host.example.com")])
  (define blob (ssh-public-blob (ssh-private-public k)))
  (define type (ssh-public-type (ssh-private-public k)))
  (define body
    (bytes-append (sstring name) (sstring (make-bytes 32 7)) (subbytes blob (bytes-length (sstring type)))
                  (u64 5) (u32 kind) (sstring "id") (sstring (apply bytes-append (map sstring principals))) (u64 0) (u64 4000000000)
                  (sstring #"") (sstring #"") (sstring #"") (sstring (ssh-public-blob (ssh-private-public ca)))))
  (bytes-append body (sstring (make-signature c (ssh-private-key ca) ca-algorithm body))))
(test-case "hybrid keys: certificates"
  (define ed (hybrid 'ed25519))
  (for* ([type hybrid-types] [ca-type (cons 'ed25519 hybrid-types)])
    (define k (hybrid type)) (define ca (hybrid ca-type))
    (define name (string-append (ssh-public-type (ssh-private-public k)) "-cert"))
    (define cert (parse-public-blob (certify k name ca (ssh-public-type (ssh-private-public ca)))))
    (check-false (certificate-problem c cert 'host "host.example.com" 2026-06))
    (check-regexp-match #rx"not for" (certificate-problem c cert 'host "example.com" 2026-06))
    (check-equal? (algorithms-for-key cert) (list name))
    (check-true (algorithm-certificate? name)) (check-equal? (algorithm-plain name) (ssh-public-type (ssh-private-public k)))
    (check-equal? (public-fingerprint c cert) (public-fingerprint c (ssh-private-public k)))
    (check-true (sign-ok? (private->signer c k #:certificate cert) cert))
    ;; signed by another CA than the one it names
    (define forged (certify k name (ssh-private (ssh-private-public ca) (ssh-private-key (hybrid ca-type)) #f "") (ssh-public-type (ssh-private-public ca))))
    (check-regexp-match #rx"signature is invalid" (certificate-problem c (parse-public-blob forged) 'host "host.example.com" 2026-06)))
  ;; a hybrid CA for the older kinds of key
  (define ca (hybrid 'mldsa44-ed25519))
  (check-false (certificate-problem c (parse-public-blob (certify ed "ssh-ed25519-cert-v01@openssh.com" ca "ssh-mldsa44-ed25519")) 'host "host.example.com" 2026-06))
  ;; names that nobody uses, and those of OpenSSH 10.4 and 10.5
  (for ([name '("ssh-mldsa44-ed25519-cert-v01@openssh.com" "ssh-ed25519-cert" "ssh-mldsa44-ed25519@openssh.com" "ssh-mldsa65-ed25519")])
    (check-exn exn:fail:ssh? (lambda () (parse-public-blob (certify (if (equal? name "ssh-ed25519-cert") ed (hybrid 'mldsa44-ed25519)) name ca "ssh-mldsa44-ed25519"))) name)))
(test-case "hybrid keys: new ones"
  (for ([type hybrid-types] [split '(1312 2592)] [size '(64 80)])
    (define a (hybrid type)) (define b (hybrid type))
    (define (halves k) (define p (cadr (ssh-public-key (ssh-private-public k)))) (define s (cdr (ssh-private-key k))) (list (subbytes p 0 split) (subbytes p split) (subbytes s 0 32) (subbytes s 32)))
    (for ([x (halves a)] [y (halves b)]) (check-false (equal? x y)))
    (check-equal? (bytes-length (cdr (ssh-private-key a))) size)
    ;; the public halves of the file: the one in front, the one with the private key, and the private key itself
    (define mixed (ssh-private (ssh-private-public a) (ssh-private-key b) #f ""))
    (check-exn exn:fail? (lambda () (parse-openssh-private-key c (encode-openssh-private-key c mixed #f) #f)))
    (define file-bytes (encode-openssh-private-key c a #f))
    (define raw (base64-decode (regexp-replace* #rx#"-----[^\n]*-----|\n" file-bytes #"")))
    (define point (subbytes (cadr (ssh-public-key (ssh-private-public a))) 0 64))
    (define places (regexp-match-positions* (byte-regexp (regexp-quote point)) raw))
    (check-equal? (length places) 2)
    (for ([p places])
      (define bad (bytes-copy raw)) (bytes-set! bad (car p) (bitwise-xor 1 (bytes-ref bad (car p))))
      (check-exn exn:fail? (lambda () (parse-openssh-private-key c (bytes-append #"-----BEGIN OPENSSH PRIVATE KEY-----\n" (base64-encode bad #"\n") #"-----END OPENSSH PRIVATE KEY-----\n") #f))))))
(test-case "hybrid keys: damaged ones"
  (for ([type hybrid-types])
    (define k (hybrid type)) (define blob (ssh-public-blob (ssh-private-public k))) (define name (ssh-public-type (ssh-private-public k)))
    (define key-bytes (let ([r (make-reader blob)]) (rd-string r) (rd-string r)))
    (define (refused bs) (check-exn exn:fail:ssh? (lambda () (parse-public-blob (bytes-append (sstring name) (sstring bs))))))
    (for ([n (list 0 1 31 1312 1343 2591 2592 2595 2600 (sub1 (bytes-length key-bytes)))] #:when (< n (bytes-length key-bytes))) (refused (subbytes key-bytes 0 n)))
    (refused (bytes-append key-bytes #"\0"))
    (when (eq? type 'mldsa87-p384)
      ;; a compressed point, and a length that says more than there is
      (refused (bytes-append (subbytes key-bytes 0 2592) (sstring (bytes-append #"\2" (subbytes key-bytes 2597 2645)))))
      (let ([b (bytes-copy key-bytes)]) (bytes-set! b 2592 255) (refused b))
      (let ([b (bytes-copy key-bytes)]) (bytes-set! b 2596 2) (refused b)))
    (define sig (make-signature c (ssh-private-key k) name #"data")) (define body (let ([r (make-reader sig)]) (rd-string r) (rd-string r)))
    (define (valid? bs) (with-handlers ([exn:fail:ssh? (lambda (e) #f)]) (verify-signature c (ssh-private-public k) name #"data" (bytes-append (sstring name) (sstring bs)))))
    (check-not-false (valid? body))
    (for ([n (list 0 1 2419 2420 2483 4627 4630 (sub1 (bytes-length body)))] #:when (< n (bytes-length body))) (check-false (valid? (subbytes body 0 n))))
    (check-false (valid? (bytes-append body #"\0")))
    ;; one bit of either half
    (for ([i (list 0 100 2000 (- (bytes-length body) 1) (- (bytes-length body) 60))]) (check-false (valid? (let ([b (bytes-copy body)]) (bytes-set! b i (bitwise-xor 1 (bytes-ref b i))) b)))))
  ;; numbers that start with zeros are shorter on the wire
  (define short (bytes-append (make-bytes 4627 3) (make-bytes 1 0) (make-bytes 47 9) (make-bytes 40 0) (make-bytes 8 200)))
  (check-equal? (wire->composite-signature 'mldsa87-p384 (composite-signature->wire 'mldsa87-p384 short)) short)
  (check-equal? (bytes-length (composite-signature->wire 'mldsa87-p384 short)) (+ 4627 4 47 4 9))
  (check-false (wire->composite-signature 'mldsa87-p384 (bytes-append (make-bytes 4627 3) (mpint-bytes (make-bytes 49 9)) (mpint-bytes #"\1"))))
  (define secret (bytes-append (make-bytes 32 0) (make-bytes 2 0) (make-bytes 46 200)))
  (check-equal? (wire->composite-private 'mldsa87-p384 (composite-private->wire 'mldsa87-p384 secret)) secret))

(test-case "known_hosts"
  (define entries (read-known-hosts-files (list (file "kh-plain") (file "kh-hashed") (file "no such file"))))
  (check-equal? (length entries) 5)
  (define (status host port key [es entries] [now 2026-06]) (host-verdict-status (check-host-key c es host port (if (string? key) (pub key) key) now)))
  (check-equal? (status "plain.example.com" 22 "ed25519.pub") 'trusted)
  (check-equal? (status "Plain.Example.Com" 22 "ed25519.pub") 'trusted)
  (check-equal? (status "192.0.2.1" 22 "ed25519.pub") 'trusted)
  (check-equal? (status "plain.example.com" 22 "rsa.pub") 'changed)
  (check-equal? (status "plain.example.com" 2222 "ed25519.pub") 'trusted "listed without a port, as OpenSSH takes it")
  (check-equal? (status "plain.example.com" 2222 "rsa.pub") 'unknown "another key without a port says nothing about this one")
  (check-equal? (status "port.example.com" 2222 "ed25519.pub") 'changed)
  (check-equal? (status "port.example.com" 2222 "rsa.pub") 'trusted)
  (check-equal? (status "port.example.com" 22 "rsa.pub") 'unknown)
  (check-equal? (status "x.glob.example.com" 22 "ecdsa256.pub") 'trusted)
  (check-equal? (status "bad.glob.example.com" 22 "ecdsa256.pub") 'unknown)
  (check-equal? (status "hashed.example.com" 22 "ed25519.pub") 'trusted)
  (check-equal? (status "hashed.example.com" 2222 "rsa.pub") 'trusted)
  (check-equal? (status "hashed.example.com" 22 "rsa.pub") 'changed)
  (define (line marker hosts f) (format "~a ~a ~a" marker hosts (string-join (take (string-split (file->string (file f))) 2))))
  (define (with . ls) (append (parse-known-hosts (string->bytes/utf-8 (string-join ls "\r\n"))) entries))
  (define ca (with (line "@cert-authority" "*.example.com" "ca.pub")))
  (check-equal? (status "host.example.com" 22 "host-ok.cert" ca) 'trusted)
  (check-equal? (status "host.example.com" 2222 "host-ok.cert" ca) 'trusted)
  (check-equal? (status "gone.example.com" 2222 "ed25519.pub" (with (line "@revoked" "gone.example.com" "ed25519.pub"))) 'revoked)
  (check-equal? (status "other.example.com" 22 "host-ok.cert" ca) 'bad-certificate)
  (check-equal? (status "host.example.com" 22 "host-expired.cert" ca) 'bad-certificate)
  (check-equal? (status "host.example.com" 22 "host-rsa.cert" ca) 'unknown "signed by another CA")
  (check-equal? (status "host.example.com" 22 "ca.pub" ca) 'unknown "a CA key is not a host key")
  (check-equal? (status "plain.example.com" 22 "ed25519.pub" (with (line "@revoked" "*" "ed25519.pub"))) 'revoked)
  (check-equal? (status "host.example.com" 22 "host-ok.cert" (append (with (line "@revoked" "*" "ca.pub")) ca)) 'revoked)
  (check-equal? (status "host.example.com" 22 "host-ok.cert" (append (with (line "@revoked" "*" "ed25519.pub")) ca)) 'revoked)
  (check-equal? (length (parse-known-hosts #"# comment\n\n@other h ssh-ed25519 AAAA\nh ssh-ed25519 AAAA\nh\n|2|a|b ssh-rsa AAAA\n")) 0)
  (check-equal? (take (known-host-algorithms c entries "port.example.com" 2222 '("ssh-ed25519" "rsa-sha2-512" "ecdsa-sha2-nistp256" "rsa-sha2-256")) 2)
                '("rsa-sha2-512" "rsa-sha2-256"))
  (check-equal? (car (known-host-algorithms c entries "hashed.example.com" 9 '("rsa-sha2-512" "ssh-ed25519"))) "ssh-ed25519"))

(test-case "name patterns"
  (define (slow pattern name)           ; by the definition
    (let loop ([p (string->list pattern)] [s (string->list name)])
      (cond [(null? p) (null? s)] [(char=? #\* (car p)) (or (loop (cdr p) s) (and (pair? s) (loop p (cdr s))))]
            [else (and (pair? s) (memv (car p) (list #\? (car s))) (loop (cdr p) (cdr s)))])))
  (define (word n letters) (build-string (random n) (lambda (_) (string-ref letters (random (string-length letters))))))
  (for ([i 20000]) (define p (word 7 "ab*?")) (define s (word 8 "ab")) (unless (eq? (and (slow p s) #t) (pattern-match? p s)) (fail (format "~s ~s" p s))))
  (define t (current-inexact-milliseconds))
  (check-false (pattern-match? (string-append (apply string-append (for/list ([i 200]) "a*")) "b") (make-string 2000 #\a)))
  (check-true (< (- (current-inexact-milliseconds) t) 2000)))
(test-case "a certificate is not looked at before its CA's signature is checked"
  (define blob (bytes-copy (ssh-public-blob (pub "host-expired.cert")))) (define last (sub1 (bytes-length blob)))
  (bytes-set! blob last (bitwise-xor 1 (bytes-ref blob last)))
  (check-regexp-match #rx"signature" (certificate-problem c (parse-public-blob blob) 'host "other" 2026-06)))
(test-case "a touch is needed unless both the certificate and the file say not"
  (define key (string-join (take (string-split (file->string (file "ca.pub"))) 2)))
  (define (touch? cert options)
    (authorization-touch? (authorize-key c (parse-authorized-keys (string->bytes/utf-8 (string-append options " " key "\n"))) "alice" (pub cert) #:address "10.0.0.1" #:now 2026-06 #:local-time "202601010000" #:utc-time "202601010000")))
  (check-equal? (for*/list ([f '("user-force.cert" "user-notouch.cert")] [o '("cert-authority" "cert-authority,no-touch-required")]) (touch? f o)) '(#t #t #t #f)))

(test-case "adding to known_hosts"
  (define dir (make-temporary-file "ssh-kh~a" 'directory))
  (define f (build-path dir "sub" "known_hosts"))
  (add-known-host! c f "a.example.com" 22 (pub "ed25519.pub"))
  (call-with-output-file f #:exists 'append (lambda (o) (write-string "# no line end" o)))
  (add-known-host! c f "b.example.com" 2222 (pub "rsa.pub") #:hash? #t)
  (define es (read-known-hosts-files (list f)))
  (check-equal? (length es) 2)
  (check-equal? (host-verdict-status (check-host-key c es "b.example.com" 2222 (pub "rsa.pub") 0)) 'trusted)
  (check-false (regexp-match? #rx"b.example.com" (file->string f)))
  (unless (eq? 'windows (system-type)) (check-equal? (bitwise-and #o777 (file-or-directory-permissions f 'bits)) #o600))
  (delete-directory/files dir))

(test-case "authorized_keys"
  (define k (string-trim (file->string (file "ed25519.pub"))))
  (define es (parse-authorized-keys (string->bytes/utf-8 (string-join (list "# c" k (string-append "no-pty,command=\"echo \\\"a, b\\\" c\",From=\"10.0.0.*\" " k) (string-append "bad=\"x " k) (string-append "cert-authority " k) "") "\n"))))
  (check-equal? (map authorized-key-line es) '(2 3 5))
  (check-equal? (authorized-key-options (second es)) '(("no-pty" . #f) ("command" . "echo \"a, b\" c") ("from" . "10.0.0.*")))
  (check-equal? (authorized-key-comment (first es)) "ed25519 test key")
  (check-equal? (authorized-key-options (third es)) '(("cert-authority" . #f))))

(test-case "a key that the library cannot use"
  ;; a library that takes no RSA key of the size of `rsa`
  (define limited (struct-copy ssh-crypto c [key-problem (lambda (k) (and (eq? 'rsa (car k)) "RSA keys of 3072 bits are not supported"))]))
  (define says #rx"3072 bits")
  (for ([modulus '(#"" #"\3" #"\1\1\1\1\1\1\1\1")] [bits '(0 2 57)])
    (check-equal? (key-problem c (crypto-key->public (list 'rsa #"\3" modulus))) (format "RSA keys of ~a bits are not supported" bits)))
  (check-false (key-problem c (pub "rsa.pub"))) (check-false (key-problem limited (pub "ed25519.pub")))
  (check-exn says (lambda () (read-key-signer limited (file "rsa"))))
  (check-exn says (lambda () (key-file-signer limited (file "rsa") #f)))
  (check-exn says (lambda () (key-file-signer limited (file "rsa-enc") (lambda () (error "the passphrase was asked for")))))
  (check-pred ssh-signer? (key-file-signer limited (file "ed25519") #f))
  ;; a server says so rather than that it would take the key
  (define a (make-auth-server (make-auth-policy #:key (lambda (user key) #t)) limited (make-bytes 32 1)))
  (auth-server-receive! a (encode-message (msg:service-request "ssh-userauth")))
  (define items (auth-server-receive! a (encode-message (msg:userauth-request "u" "ssh-connection" "publickey"
                                                                              (bytes-append (bool #f) (sstring "rsa-sha2-256") (sstring (ssh-public-blob (pub "rsa.pub"))))))))
  (check-equal? (length items) 2) (check-regexp-match says (auth-note-text (car items))) (check-equal? (bytes-ref (cadr items) 0) 51)
  ;; in certificates: the key itself, or the CA's
  (check-regexp-match says (certificate-problem limited (pub "host-rsa.cert") 'host "host.example.com" 2026-06)))
