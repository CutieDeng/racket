#lang racket/base
;; net/ssh authentication: the client engine against the server engine, and each against messages made
;; by hand. A fake GSS-API mechanism stands in for Kerberos.

(require rackunit racket/list racket/runtime-path racket/string
         net/ssh/auth/util/client net/ssh/auth/util/server net/ssh/auth/util/event
         net/ssh/crypto/component/rktcrypto net/ssh/crypto/util/interface
         net/ssh/gss/util/interface
         net/ssh/key/util/public net/ssh/key/util/signer net/ssh/key/component/file
         net/ssh/wire/util/codec net/ssh/wire/util/error net/ssh/wire/util/message)

(define-runtime-path keys "keys")
(define c (make-rktcrypto-ssh-crypto))
(define (signer n) (read-key-signer c (build-path keys n)))
(define ed (signer "ed25519")) (define rsa (signer "rsa")) (define ec (signer "ecdsa256")) (define small (signer "rsa1024")) (define large (signer "rsa8192"))
(define (is? s) (lambda (pub) (equal? (ssh-public-blob pub) (ssh-public-blob (ssh-signer-public s)))))
(define SID (make-bytes 32 7))

;; runs both to the end -> (values client-events server-events outcome); asks are answered at once
(define (converse credentials policy #:user [user "alice"] #:names [names (lambda () #f)] #:server-sid [ssid SID] #:tamper [tamper values])
  (define cl (make-auth-client user SID credentials names))
  (define sv (make-auth-server policy c ssid))
  (define c-events '()) (define s-events '())
  (define (run item) (with-handlers ([exn:fail? values]) ((auth-ask-run item))))
  (define outcome
    (with-handlers ([exn:fail:ssh? exn:fail:ssh-code])
      (let loop ([to-server '()] [to-client '()] [c-items (auth-client-start! cl)] [s-items '()])
        (cond
          [(pair? c-items)
           (define i (car c-items))
           (cond [(bytes? i) (loop (append to-server (list (tamper i))) to-client (cdr c-items) s-items)]
                 [(auth-ask? i) (loop to-server to-client (append (cdr c-items) (auth-client-answer! cl (run i))) s-items)]
                 [else (set! c-events (cons i c-events)) (loop to-server to-client (cdr c-items) s-items)])]
          [(pair? s-items)
           (define i (car s-items))
           (cond [(bytes? i) (loop to-server (append to-client (list i)) '() (cdr s-items))]
                 [(auth-ask? i) (loop to-server to-client '() (append (cdr s-items) (auth-server-answer! sv (run i))))]
                 [else (set! s-events (cons i s-events)) (loop to-server to-client '() (cdr s-items))])]
          [(pair? to-server) (loop (cdr to-server) to-client '() (auth-server-receive! sv (car to-server)))]
          [(pair? to-client) (loop to-server (cdr to-client) (auth-client-receive! cl (car to-client)) '())]
          [else 'quiet]))))
  (values (reverse c-events) (reverse s-events) outcome))
(define (result . args)
  (define-values (ce se o) (apply converse args))
  (cons (if (pair? ce) (last ce) o) (and (pair? se) (last se))))
(define plain-signature (signature-info #f #f #f #f #f))   ; what a signature by a key that is not a security key says
(define (ok user method info #:signature [sig #f]) (cons (auth-success user method #f #f) (auth-success user method info sig)))
(define (failed? r) (and (auth-failure? (car r)) (not (auth-success? (cdr r)))))
(define any-key (make-auth-policy #:key (lambda (user pub) 'yes)))

(test-case "what the signature said reaches the policy and the caller"
  ;; the policy's own look at a valid signature: it sees everything the signature carried, and its
  ;; answer decides. For a WebAuthn signature that is the origin the browser signed for; here, with a
  ;; key that is no security key, the fields are the ones such a signature has.
  (define seen '())
  (define (policy answer)
    (make-auth-policy #:key (lambda (user pub)
                              (make-key-permission 'yes #:check (lambda (i) (set! seen (cons i seen)) answer)))))
  (check-equal? (result (list (key-credential ed)) (policy #t)) (ok "alice" "publickey" 'yes #:signature plain-signature))
  (check-equal? seen (list plain-signature) "the policy saw the signature")
  (check-true (failed? (result (list (key-credential ed)) (policy #f))) "the policy refused what the signature said")
  ;; a policy that asks nothing more is the policy that gives no check
  (check-equal? (result (list (key-credential ed)) (make-auth-policy #:key (lambda (user pub) (make-key-permission 'yes))))
                (ok "alice" "publickey" 'yes #:signature plain-signature)))

(test-case "publickey"
  (for ([s (list ed rsa large ec)]) (check-equal? (result (list (key-credential s)) any-key) (ok "alice" "publickey" 'yes #:signature plain-signature)))
  (define only-ec (make-auth-policy #:key (lambda (user pub) (and (equal? user "alice") ((is? ec) pub) (list 'info user)))))
  (check-equal? (result (map key-credential (list ed rsa ec)) only-ec) (ok "alice" "publickey" '(info "alice") #:signature plain-signature))
  (check-true (failed? (result (map key-credential (list ed rsa)) only-ec)))
  (check-true (failed? (result (list (key-credential small)) any-key)) "1024-bit RSA")
  (check-equal? (auth-failure-tried (car (result (map key-credential (list ed rsa)) only-ec))) '("publickey" "publickey"))
  ;; a signature for another session
  (define-values (ce se o) (converse (list (key-credential ed)) any-key #:server-sid (make-bytes 32 8)))
  (check-pred auth-failure? (last ce)) (check-false (ormap auth-success? se))
  ;; a signer that is not asked unless the key would do
  (define signed 0)
  (define counting (ssh-signer (ssh-signer-public ed) (lambda (alg d) (set! signed (add1 signed)) ((ssh-signer-sign ed) alg d)) ""))
  (result (list (key-credential counting)) only-ec) (check-equal? signed 0)
  (result (list (key-credential counting)) any-key) (check-equal? signed 1)
  ;; a signer that fails: go on
  (define broken (ssh-signer (ssh-signer-public ed) (lambda (alg d) (error "no device")) ""))
  (define-values (ce2 se2 o2) (converse (map key-credential (list broken ec)) any-key))
  (check-equal? (first ce2) (auth-note "no device"))
  (check-equal? (last ce2) (auth-success "alice" "publickey" #f #f))
  ;; server-sig-algs
  (define-values (ce3 se3 o3) (converse (map key-credential (list ed rsa)) any-key #:names (lambda () '("rsa-sha2-256"))))
  (check-regexp-match #rx"no signature algorithm" (auth-note-text (first ce3)))
  (check-pred auth-success? (last ce3)))

(test-case "certificates reach the policy whole"
  (define cert (private->signer c (read-private-key-file c (build-path keys "ed25519")) #:certificate (read-public-key-file (build-path keys "user-ok.cert"))))
  (define p (make-auth-policy #:key (lambda (user pub) (and (ssh-public-cert pub) (ssh-cert-principals (ssh-public-cert pub))))))
  (check-equal? (result (list (key-credential cert)) p) (ok "alice" "publickey" '("alice" "bob") #:signature plain-signature)))

(test-case "any changed bit in a signed request is refused"
  (define n (let ([sizes '()]) (converse (list (key-credential ed)) any-key #:tamper (lambda (b) (set! sizes (cons (bytes-length b) sizes)) b)) (first sizes)))
  (for ([i (in-range 1 n)])
    (define-values (ce se o)
      (converse (list (key-credential ed)) any-key
                #:tamper (lambda (b) (if (= (bytes-length b) n) (let ([b (bytes-copy b)]) (bytes-set! b i (bitwise-xor 1 (bytes-ref b i))) b) b))))
    (check-false (ormap auth-success? se) (format "byte ~a" i))))

(test-case "password"
  (define calls '())
  (define p (make-auth-policy #:password (lambda (u w) (set! calls (cons (cons u w) calls)) (and (equal? u "alice") (equal? w "sésame") 'in))))
  (define (get . l) (lambda (n) (and (<= n (length l)) (list-ref l (sub1 n)))))
  (check-equal? (result (list (password-credential (get "sésame") #f 1)) p) (ok "alice" "password" 'in))
  (check-equal? (result (list (password-credential (get "a" "b" "sésame") #f 3)) p) (ok "alice" "password" 'in))
  (check-true (failed? (result (list (password-credential (get "a" "b" "sésame") #f 2)) p)))
  (check-true (failed? (result (list (password-credential (lambda (n) #f) #f 5)) p)))
  (check-equal? (result (list (password-credential (lambda (n) #f) #f 5) (password-credential (get "sésame") #f 1)) p) (ok "alice" "password" 'in))
  ;; every name is asked about, and gets the same answer
  (set! calls '())
  (define-values (ce se o) (converse (list (password-credential (get "sésame") #f 1)) p #:user "nobody"))
  (check-equal? calls '(("nobody" . "sésame"))) (check-pred auth-failure? (last ce))
  ;; the limit
  (define-values (ce2 se2 o2) (converse (list (password-credential (lambda (n) "x") #f 100)) p))
  (check-equal? o2 14)
  ;; a check that raises is a refusal
  (define-values (ce3 se3 o3) (converse (list (password-credential (get "x") #f 1)) (make-auth-policy #:password (lambda (u w) (error "database down")))))
  (check-pred auth-failure? (last ce3)) (check-equal? se3 (list (auth-note "database down"))))

(test-case "keyboard-interactive"
  (define p (make-auth-policy #:interactive
                              (lambda (user)
                                (interactive-question "Login" "two steps" '(("Password: " . #f) ("Color: " . #t))
                                  (lambda (l) (if (equal? l '("pw" "blue"))
                                                  (interactive-question "" "" '() (lambda (l) (interactive-question "" "" '(("Code: " . #f)) (lambda (l) (and (equal? l '("123")) 'ok)))))
                                                  #f))))))
  (define seen '())
  (define (answers table) (lambda (name instruction prompts) (set! seen (cons (list name instruction prompts) seen)) (for/list ([q prompts]) (hash-ref table (car q)))))
  (check-equal? (result (list (interactive-credential (answers (hash "Password: " "pw" "Color: " "blue" "Code: " "123")) 1)) p) (ok "alice" "keyboard-interactive" 'ok))
  (check-equal? (last seen) '("Login" "two steps" (("Password: " . #f) ("Color: " . #t))))
  (check-true (failed? (result (list (interactive-credential (answers (hash "Password: " "pw" "Color: " "red")) 3)) p)))
  (check-true (failed? (result (list (interactive-credential (lambda _ #f) 3)) p)))
  (check-true (failed? (result (list (interactive-credential (lambda _ '("one")) 3)) p)) "wrong number of answers"))

(test-case "several methods in a row, banner, none"
  (define p (make-auth-policy #:key (lambda (u k) 'k) #:password (lambda (u w) (equal? w "pw")) #:banner "Hello"
                              #:further (lambda (user done) (cond [(equal? done '(("publickey" . k))) '("password")] [(equal? done '(("password" . #t) ("publickey" . k))) #t] [else '("publickey")]))))
  (define pw (password-credential (lambda (n) "pw") #f 1))
  (check-equal? (result (list pw (key-credential ed)) p) (cons (auth-failure '("publickey") '("password" "publickey")) #f) "each credential is used once")
  ;; the key's signature is kept even though the password was the last step: it is part of how this user got in
  (check-equal? (result (list (key-credential ed) pw) p) (ok "alice" "password" '(("password" . #t) ("publickey" . k)) #:signature plain-signature) "the info of each step")
  ;; the same key does not count twice
  (define two (make-auth-policy #:key (lambda (u k) 'k) #:further (lambda (user done) (if (= 2 (length done)) #t '("publickey")))))
  (check-true (failed? (result (list (key-credential ed) (key-credential ed)) two)))
  (define-values (ce se o) (converse (list (key-credential ed)) p))
  (check-equal? (first ce) (auth-banner "Hello"))
  (check-equal? (last ce) (auth-failure '("password") '("publickey")))
  (check-equal? (result '() (make-auth-policy #:none (lambda (u) (and (equal? u "alice") 'guest)))) (ok "alice" "none" 'guest))
  (check-true (failed? (result '() any-key)))
  (check-exn exn:fail:contract? (lambda () (make-auth-policy))))

;; a mechanism of three tokens whose MIC is a hash under a shared secret
(define (fake secret #:peer [peer "alice@EXAMPLE"])
  (define (mic d) ((@digest) (bytes-append secret d)))
  (define (context steps) (gss-context (lambda (t) (define s (car steps)) (set! steps (cdr steps)) (s t)) mic (lambda (d m) (equal? m (mic d))) (lambda () peer)))
  (gss-mech #"\6\3\1\2\3"
            (lambda (host) (context (list (lambda (t) (values (string->bytes/utf-8 (string-append "to " host)) #f)) (lambda (t) (unless (equal? t #"hi") (error "bad token")) (values #"fin" #t)))))
            (lambda () (context (list (lambda (t) (unless (equal? t #"to host") (error "wrong host")) (values #"hi" #f)) (lambda (t) (values #f #t)))))))
(define (@digest) (lambda (b) (let ([k (make-bytes 16 0)]) (for ([x b] [i (in-naturals)]) (define j (modulo i 16)) (bytes-set! k j (bitwise-and 255 (+ x (* 3 (bytes-ref k j)))))) k)))

(test-case "gssapi-with-mic"
  (define allow (lambda (user principal) (and (equal? principal (string-append user "@EXAMPLE")) principal)))
  (define p (make-auth-policy #:gss (fake #"s") #:gss-allow allow))
  (check-equal? (result (list (gss-credential (fake #"s") "host")) p) (ok "alice" "gssapi-with-mic" "alice@EXAMPLE"))
  (check-true (failed? (result (list (gss-credential (fake #"t") "host")) p)) "wrong MIC")
  (check-true (failed? (result (list (gss-credential (fake #"s") "elsewhere")) p)))
  (define-values (ce se o) (converse (list (gss-credential (fake #"s") "host")) p #:user "bob"))
  (check-pred auth-failure? (last ce))
  ;; no MIC: refused
  (define-values (ce2 se2 o2) (converse (list (gss-credential (fake #"s") "host")) p #:tamper (lambda (b) (if (= 66 (bytes-ref b 0)) (bytes 63) b))))
  (check-pred auth-failure? (last ce2))
  (define no-ticket (gss-mech #"\6\3\1\2\3" (lambda (host) (error "no credentials")) #f))
  (define-values (ce3 se3 o3) (converse (list (gss-credential no-ticket "host")) p))
  (check-equal? (first ce3) (auth-note "no credentials")))

;; ---- by hand

(define (req user service method data) (encode-message (msg:userauth-request user service method data)))
(define (server-with policy . payloads)
  (define s (make-auth-server policy c SID))
  (define (go items) (append* (for/list ([i items]) (if (auth-ask? i) (go (auth-server-answer! s (with-handlers ([exn:fail? values]) ((auth-ask-run i))))) (list i)))))
  (with-handlers ([exn:fail:ssh? exn:fail:ssh-code]) (append* (for/list ([p payloads]) (go (auth-server-receive! s p))))))
(define start (encode-message (msg:service-request "ssh-userauth")))
(define pw-policy (make-auth-policy #:password (lambda (u w) (and (equal? w "pw") 'in))))
(define (pw-req user w) (req user "ssh-connection" "password" (bytes-append (bool #f) (sstring w))))

(test-case "a server refuses what does not belong"
  (check-equal? (server-with pw-policy (pw-req "a" "pw")) 2 "before the service request")
  (check-equal? (server-with pw-policy (encode-message (msg:service-request "ssh-connection"))) 7)
  (check-equal? (server-with pw-policy start (bytes 52)) 2 "a client's USERAUTH_SUCCESS (CVE-2018-10933)")
  (check-equal? (server-with pw-policy start (bytes 90)) 2)
  (check-equal? (server-with pw-policy start (req "a" "other" "password" #"")) 7)
  (check-equal? (server-with pw-policy start (pw-req "a" "x") (pw-req "b" "pw")) 2 "another user")
  (check-equal? (server-with pw-policy start (req "a" "ssh-connection" "password" #"\0")) 2 "truncated")
  (check-equal? (length (filter auth-success? (server-with pw-policy start (bytes-append (bytes 61) (u32 0)) (pw-req "a" "pw")))) 1)
  (define r (server-with pw-policy start (req "a" "ssh-connection" "publickey" #"") (req "a" "ssh-connection" "hostbased" #"") (pw-req "a" "pw")))
  (check-equal? (last r) (auth-success "a" "password" 'in #f))
  ;; asking whether keys would do is limited too
  (define ask (req "a" "ssh-connection" "publickey" (bytes-append (bool #f) (sstring "ssh-ed25519") (sstring (ssh-public-blob (ssh-signer-public ed))))))
  (check-equal? (apply server-with any-key start (for/list ([i 201]) ask)) 14)
  (check-equal? (apply server-with any-key start (for/list ([i 201]) (req "a" "ssh-connection" "none" #""))) 14))

(test-case "requests that come without waiting are answered in order"
  (define s (make-auth-server pw-policy c SID))
  (auth-server-receive! s start)
  (define a (auth-server-receive! s (pw-req "a" "1")))
  (check-equal? (auth-server-receive! s (pw-req "a" "2")) '())
  (check-equal? (auth-server-receive! s (pw-req "a" "pw")) '())
  (check-equal? (auth-server-receive! s (pw-req "a" "3")) '())
  (define b (auth-server-answer! s ((auth-ask-run (first a)))))
  (check-equal? (map (lambda (x) (if (bytes? x) (bytes-ref x 0) 'ask)) b) '(51 ask))
  (define d (auth-server-answer! s ((auth-ask-run (second b)))))
  ;; the last question is whether the policy wants more
  (define e (auth-server-answer! s ((auth-ask-run (first (auth-server-answer! s ((auth-ask-run (second d)))))))))
  (check-equal? (bytes-ref (first e) 0) 52) (check-pred auth-success? (second e)) (check-equal? (length e) 2)
  (define full (make-auth-server pw-policy c SID))
  (auth-server-receive! full start) (auth-server-receive! full (pw-req "a" "1"))
  (check-equal? (with-handlers ([exn:fail:ssh? exn:fail:ssh-code]) (for ([i 17]) (auth-server-receive! full (pw-req "a" "1")))) 2))

(test-case "a client refuses what does not belong"
  (define (client-with credentials . payloads)
    (define cl (make-auth-client "a" SID credentials (lambda () #f)))
    (auth-client-start! cl)
    (with-handlers ([exn:fail:ssh? exn:fail:ssh-code]) (append* (for/list ([p payloads]) (auth-client-receive! cl p)))))
  (define accept (encode-message (msg:service-accept "ssh-userauth")))
  (define fail (encode-message (msg:userauth-failure '("publickey") #f)))
  (check-equal? (client-with '() (bytes 52)) 2)
  (check-equal? (client-with '() accept (bytes 60)) 2)
  (check-equal? (last (client-with '() accept (bytes 52))) (auth-success "a" "none" #f #f))
  (check-equal? (client-with (list (key-credential ed)) accept fail (encode-message (msg:userauth-pk-ok "ssh-ed25519" #"other key"))) 2)
  (check-equal? (apply client-with '() accept (for/list ([i 3]) (encode-message (msg:userauth-banner (make-bytes 30000 65) #"")))) 2))

(test-case "whether more is needed is asked like everything else that may block"
  (define asked '())
  (define (policy further) (make-auth-policy #:password (lambda (u p) 'in) #:further (lambda (u done) (set! asked (cons (cons u done) asked)) (further))))
  (define (after-password further)
    (define s (make-auth-server (policy further) c SID))
    (auth-server-receive! s start)
    (define a (auth-server-receive! s (pw-req "a" "1")))
    (values s (auth-server-answer! s ((auth-ask-run (first a))))))
  (define-values (s items) (after-password (lambda () #t)))
  (check-equal? asked '() "the engine itself does not call it") (check-true (and (= 1 (length items)) (auth-ask? (first items))))
  ;; a request that comes meanwhile waits, and is ignored after the success
  (check-equal? (auth-server-receive! s (pw-req "a" "2")) '())
  (when (auth-ask? (first items))
    (define done (auth-server-answer! s ((auth-ask-run (first items)))))
    (check-equal? asked '(("a" ("password" . in))))
    (check-equal? (bytes-ref (first done) 0) 52) (check-equal? (second done) (auth-success "a" "password" 'in #f)) (check-equal? (length done) 2)
    ;; what it raises, and what makes no sense, is neither a success nor a failed attempt
    (define-values (s2 items2) (after-password void)) (check-exn #rx"must return" (lambda () (auth-server-answer! s2 'nonsense)))
    (define-values (s3 items3) (after-password void)) (check-exn #rx"broken" (lambda () (auth-server-answer! s3 (exn:fail "broken" (current-continuation-marks)))))))

(test-case "an RSA key that the library cannot use"
  ;; with the exponent 1, a signature is the padded hash itself, so no private key is needed to see what the library takes
  (define (modulus bits) (make-bytes (quotient bits 8) 255))
  (define (usable? bits)
    (define tail (bytes-append #"\0" (apply bytes (map (lambda (s) (string->number s 16)) (string-split "30 31 30 0d 06 09 60 86 48 01 65 03 04 02 01 05 00 04 20")))
                               ((ssh-crypto-digest c) 'sha256 #"")))
    ((ssh-crypto-verify c) 'rsa-sha256 (list 'rsa #"\1" (modulus bits)) #"" (bytes-append #"\0\1" (make-bytes (- (quotient bits 8) 2 (bytes-length tail)) 255) tail)))
  (check-true (usable? 3072))
  (for ([bits '(2048 4096 8192 16384)])
    (define s (make-auth-server any-key c SID)) (auth-server-receive! s start)
    (define blob (ssh-public-blob (crypto-key->public (list 'rsa #"\1\0\1" (modulus bits)))))
    (define asked (auth-server-receive! s (req "a" "ssh-connection" "publickey" (bytes-append (bool #f) (sstring "rsa-sha2-512") (sstring blob)))))
    (define items (if (auth-ask? (first asked)) (auth-server-answer! s ((auth-ask-run (first asked)))) asked))
    (cond
      [(usable? bits) (check-equal? (map (lambda (i) (bytes-ref i 0)) items) '(60))]
      [else (check-equal? (bytes-ref (last items) 0) 51 "not PK_OK")
            (check-regexp-match (format "~a bits" bits) (string-append* (for/list ([i items] #:when (auth-note? i)) (auth-note-text i))))])))
