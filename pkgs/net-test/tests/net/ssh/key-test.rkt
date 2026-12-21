#lang racket/base
;; net/ssh keys: the files under keys/ were made by OpenSSH's ssh-keygen (throwaway keys, used nowhere
;; else). Private key formats, passphrases, fingerprints, certificates, known_hosts, authorized_keys.

(require rackunit racket/file racket/list racket/runtime-path racket/string
         net/ssh/crypto/util/interface
         net/ssh/crypto/component/rktcrypto
         net/ssh/key/util/public
         net/ssh/key/util/private
         net/ssh/key/util/signer
         net/ssh/key/util/authorize net/ssh/key/util/known-hosts
         net/ssh/key/component/file
         net/ssh/wire/util/codec
         net/ssh/wire/util/error)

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
  (for ([f '("ed25519" "ecdsa256" "ecdsa384" "ecdsa521" "rsa" "rsa-pkcs1" "rsa-pkcs8" "ecdsa384-sec1" "ed25519-enc" "ed25519-gcm" "rsa-enc" "ecdsa521-pkcs8-enc")]
        [p '("ed25519" "ecdsa256" "ecdsa384" "ecdsa521" "rsa" "rsa" "rsa" "ecdsa384" "ed25519-enc" "ed25519-gcm" "rsa-enc" "ecdsa521")])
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
  (for ([type '(ed25519 p256)] [name '("sk-ssh-ed25519@openssh.com" "sk-ecdsa-sha2-nistp256@openssh.com")])
    (define priv (cons type ((ssh-crypto-random-bytes c) 32)))
    (define q (cadr ((ssh-crypto-public-key c) priv)))
    (define key (parse-public-blob (bytes-append (sstring name) (if (eq? type 'p256) (sstring "nistp256") #"") (sstring q) (sstring "ssh:"))))
    (check-equal? (ssh-public-application key) #"ssh:")
    (define (sig flags counter)
      (define raw ((ssh-crypto-sign c) (if (eq? type 'p256) 'ecdsa 'ed25519) priv (bytes-append (sha #"ssh:") (bytes flags) (u32 counter) (sha #"data"))))
      (bytes-append (encode-signature name raw) (bytes flags) (u32 counter)))
    (check-equal? (verify-signature c key name #"data" (sig 1 7)) (signature-info 1 7))
    (check-equal? (verify-signature c key name #"data" (sig 0 7)) (signature-info 0 7))
    (define s (sig 1 7))
    (define changed (bytes-copy s)) (bytes-set! changed (- (bytes-length s) 5) 5)
    (check-false (verify-signature c key name #"data" changed))
    (check-false (verify-signature c key name #"data" (subbytes s 0 (- (bytes-length s) 5))))))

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
