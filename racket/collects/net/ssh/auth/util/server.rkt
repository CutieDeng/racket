#lang racket/base
;; Authentication, server side (RFC 4252, 4256, 4462), without I/O.
;;
;; There is no default policy: a method exists only when the policy has a procedure for it. A failed
;; attempt gets the same answer whatever the reason; unknown users are the business of the policy's
;; procedures, which are called for every name and should take as long for an unknown one.

(require racket/list
         "event.rkt"
         "client.rkt"
         "../../crypto/util/interface.rkt"
         "../../gss/util/interface.rkt"
         "../../key/util/public.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/message.rkt")

(provide (struct-out auth-policy)
         make-auth-policy
         (struct-out key-permission) make-key-permission
         (struct-out interactive-question)
         make-auth-server
         auth-server?
         auth-server-receive!
         auth-server-answer!)

;; What a check returns is given to the application as the auth-success's info; when there was more than one step, the
;; info is the list that `further` got last, so that no step's limits are lost. All may block.
;; key: user ssh-public -> #f, a key-permission, or another true value (then a security key must have
;;   been touched). It is called before the signature is checked, and also for a client that only asks
;;   whether a key would do, so it must have no side effects and not take the user for authenticated.
;; password: user password -> value; interactive: user -> interactive-question, or a value
;; gss: a gss-mech with accept; gss-allow: user principal -> value
;; none: user -> value: a true value lets the user in without any proof
;; further: user done -> #t, or the list of methods still needed after `done`: list of (cons method info), newest first.
;;   A public key counts only once.
;; banner: string or #f; max-attempts: failures until the connection is closed; min-rsa-bits;
;; signature-names: accepted signature algorithms, without the certificate forms
(struct auth-policy (key password interactive gss gss-allow none further banner max-attempts min-rsa-bits signature-names))
(define all-signature-names
  '("ssh-mldsa44-ed25519" "ssh-mldsa87-p384" "ssh-ed25519" "sk-ssh-ed25519@openssh.com" "ecdsa-sha2-nistp256" "ecdsa-sha2-nistp384" "ecdsa-sha2-nistp521"
    "sk-ecdsa-sha2-nistp256@openssh.com" "sk-ecdsa-sha2-nistp384@openssh.com"
    ;; a security key enrolled in a browser signs over WebAuthn's clientData; the key is an sk-ecdsa one
    "webauthn-sk-ecdsa-sha2-nistp256@openssh.com" "webauthn-sk-ecdsa-sha2-nistp384@openssh.com"
    "rsa-sha2-512" "rsa-sha2-256"))
(define (make-auth-policy #:key [key #f] #:password [password #f] #:interactive [interactive #f]
                          #:gss [gss #f] #:gss-allow [gss-allow #f] #:none [none #f]
                          #:further [further (lambda (user done) #t)] #:banner [banner #f] #:max-attempts [max-attempts 6]
                          #:min-rsa-bits [min-rsa-bits 2048] #:signature-names [names all-signature-names])
  (define who 'make-auth-policy)
  (unless (or key password interactive gss none) (raise-arguments-error who "a policy needs at least one method"))
  (unless (eq? (and gss #t) (and gss-allow #t)) (raise-arguments-error who "#:gss and #:gss-allow go together"))
  (unless (exact-positive-integer? max-attempts) (raise-argument-error who "exact-positive-integer?" max-attempts))
  (for ([n names]) (unless (member n all-signature-names) (raise-arguments-error who "unknown signature algorithm" "name" n)))
  (auth-policy key password interactive gss gss-allow none further banner max-attempts min-rsa-bits names))

;; touch?, verified?: what a security key's signature must say. check: signature-info -> any/c, the
;; application's own look at the signature once it is valid -- a WebAuthn origin it will not take, a
;; counter that went backwards -- whose false answer refuses the key; #f asks nothing more.
(struct key-permission (info touch? verified? check))
(define (make-key-permission info #:touch? [touch? #t] #:verified? [verified? #f] #:check [check #f])
  (key-permission info touch? verified? check))
;; prompts: list of (cons text echo?); next: list of answers -> interactive-question, or a value
(struct interactive-question (name instruction prompts next))

;; state: 'service 'running 'done; answer: value -> items while an auth-ask is open; waiting: messages that
;; came meanwhile, newest first; handler: payload -> items, for messages 61 to 66 of the running method
(struct auth-server (policy crypto session-id [state #:mutable] [user #:mutable] [answer #:mutable] [waiting #:mutable]
                            [handler #:mutable] [failures #:mutable] [requests #:mutable] [done #:mutable] [allowed #:mutable] [keys #:mutable]
                            [signature #:mutable]))   ; what the public-key signature that let the user in said
(define (make-auth-server policy crypto session-id)
  (auth-server policy crypto session-id 'service #f #f '() #f 0 0 '() (policy-methods policy) '() #f))

(define (policy-methods p)
  (append (if (auth-policy-key p) '("publickey") '()) (if (auth-policy-gss p) '("gssapi-with-mic") '())
          (if (auth-policy-password p) '("password") '()) (if (auth-policy-interactive p) '("keyboard-interactive") '())))

(define (protocol-error fmt . args) (apply ssh-fail DISCONNECT-PROTOCOL-ERROR fmt args))
(define (give-up fmt . args) (apply ssh-fail DISCONNECT-NO-MORE-AUTH-METHODS fmt args))

(define MAX-WAITING 16)
(define MAX-REQUESTS 200)

(define (auth-server-receive! a payload)
  (cond
    ;; RFC 4252 §5: requests may come without waiting; they are answered in order
    [(or (auth-server-answer a) (pair? (auth-server-waiting a)))
     (when (>= (length (auth-server-waiting a)) MAX-WAITING) (protocol-error "too many authentication requests at once"))
     (set-auth-server-waiting! a (cons payload (auth-server-waiting a)))
     '()]
    [else (process! a payload)]))

(define (auth-server-answer! a v)
  (define k (or (auth-server-answer a) (raise-arguments-error 'auth-server-answer! "nothing was asked")))
  (set-auth-server-answer! a #f)
  (let loop ([items (k v)])
    (cond
      [(or (auth-server-answer a) (null? (auth-server-waiting a))) items]
      ;; RFC 4252 §5.3: what follows a success is ignored
      [(eq? 'done (auth-server-state a)) (set-auth-server-waiting! a '()) items]
      [else
       (define l (reverse (auth-server-waiting a)))
       (set-auth-server-waiting! a (reverse (cdr l)))
       (loop (append items (process! a (car l))))])))

(define (process! a payload)
  (define n (message-number payload))
  (case (auth-server-state a)
    [(service)
     (define name (msg:service-request-name (decode-msg:service-request payload)))
     (unless (equal? name "ssh-userauth") (ssh-fail DISCONNECT-SERVICE-NOT-AVAILABLE "service ~s is not available" name))
     (set-auth-server-state! a 'running)
     (define banner (auth-policy-banner (auth-server-policy a)))
     (cons (encode-message (msg:service-accept name))
           (if banner (list (encode-message (msg:userauth-banner (string->bytes/utf-8 banner) #""))) '()))]
    [(running)
     (cond
       [(= n 50) (handle-request! a (decode-msg:userauth-request payload) payload)]
       ;; without a handler: the client's next step of an attempt that has failed meanwhile
       [(<= 61 n 66) (if (auth-server-handler a) ((auth-server-handler a) payload) '())]
       [else (protocol-error "unexpected message ~a during authentication" n)])]
    [else (protocol-error "unexpected message ~a after authentication" n)]))

;; then: value -> items; an exception counts as #f
(define (ask! a run then)
  (set-auth-server-answer! a (lambda (v) (if (exn? v) (cons (auth-note (exn-message v)) (then #f)) (then v))))
  (list (auth-ask run)))

(define (fail! a #:count? [count? #t])
  (set-auth-server-handler! a #f)
  (when count? (set-auth-server-failures! a (add1 (auth-server-failures a))))
  (when (>= (auth-server-failures a) (auth-policy-max-attempts (auth-server-policy a))) (give-up "too many authentication failures"))
  (list (encode-message (msg:userauth-failure (auth-server-allowed a) #f))))

(define (succeed! a method info)
  (set-auth-server-handler! a #f)
  (define done (cons (cons method info) (auth-server-done a)))
  (set-auth-server-done! a done)
  (define further (auth-policy-further (auth-server-policy a)))
  (define user (auth-server-user a))
  (set-auth-server-answer!
   a (lambda (r)
       (cond
         ;; neither a success nor a failed attempt: the policy is broken, which ends the connection
         [(exn:fail? r) (raise r)]
         [(eq? r #t)
          (set-auth-server-state! a 'done)
          (list (encode-message (msg:userauth-success))
                (auth-success user method (if (null? (cdr done)) info done) (auth-server-signature a)))]
         [else
          (unless (and (list? r) (pair? r) (andmap (lambda (m) (member m (policy-methods (auth-server-policy a)))) r))
            (raise-arguments-error 'auth-policy "#:further must return #t or a list of the policy's methods" "returned" r))
          (set-auth-server-allowed! a r)
          (list (encode-message (msg:userauth-failure r #t)))])))
  (list (auth-ask (lambda () (further user done)))))
;; the end of an attempt
(define (conclude! a method v) (if v (succeed! a method v) (fail! a)))

(define (handle-request! a m payload)
  (define p (auth-server-policy a))
  (define user (msg:userauth-request-user m))
  (define method (msg:userauth-request-method m))
  ;; a new request ends an unfinished one
  (set-auth-server-handler! a #f)
  (set-auth-server-requests! a (add1 (auth-server-requests a)))
  (when (> (auth-server-requests a) MAX-REQUESTS) (give-up "too many authentication requests"))
  (unless (equal? "ssh-connection" (msg:userauth-request-service m)) (ssh-fail DISCONNECT-SERVICE-NOT-AVAILABLE "service ~s is not available" (msg:userauth-request-service m)))
  (cond [(not (auth-server-user a)) (set-auth-server-user! a user)]
        [(not (equal? user (auth-server-user a))) (protocol-error "the user name changed during authentication")])
  (define r (make-reader (msg:userauth-request-data m)))
  (cond
    [(equal? method "none")
     (rd-end r)
     (define none (auth-policy-none p))
     ;; only as the first step, and not after a partial success
     (if (and none (null? (auth-server-done a)))
         (ask! a (lambda () (none user)) (lambda (v) (if v (succeed! a "none" v) (fail! a #:count? #f))))
         (fail! a #:count? #f))]
    [(not (member method (auth-server-allowed a))) (fail! a)]
    [(equal? method "publickey") (handle-key! a user r payload)]
    [(equal? method "password")
     (define change? (rd-bool r))
     (define password (rd-string r))
     (define new (and change? (rd-string r)))
     (rd-end r)
     (define text (bytes->string/utf-8 password #\uFFFD))
     (if change?
         (fail! a)
         (ask! a (lambda () ((auth-policy-password p) user text)) (lambda (v) (conclude! a method v))))]
    [(equal? method "keyboard-interactive")
     (rd-string r) (rd-string r) (rd-end r)
     (define (go v)
       (cond
         [(interactive-question? v)
          (define prompts (interactive-question-prompts v))
          (set-auth-server-handler!
           a (lambda (payload)
               (set-auth-server-handler! a #f)
               (define m (decode-msg:userauth-info-response payload))
               (define r (make-reader (msg:userauth-info-response-data m)))
               (unless (= (length prompts) (msg:userauth-info-response-count m)) (protocol-error "wrong number of answers"))
               (define answers (for/list ([p prompts]) (bytes->string/utf-8 (rd-string r) #\uFFFD)))
               (rd-end r)
               (ask! a (lambda () ((interactive-question-next v) answers)) go)))
          (list (encode-message (msg:userauth-info-request (string->bytes/utf-8 (interactive-question-name v)) (string->bytes/utf-8 (interactive-question-instruction v)) #""
                                                           (length prompts)
                                                           (apply bytes-append (for/list ([p prompts]) (bytes-append (sstring (car p)) (bool (cdr p))))))))]
         [else (conclude! a method v)]))
     (ask! a (lambda () ((auth-policy-interactive p) user)) go)]
    [else (handle-gss! a user r)]))

;; ---- publickey

(define (handle-key! a user r payload)
  (define p (auth-server-policy a))
  (define signed? (rd-bool r))
  (define algorithm (rd-text r))
  (define blob (rd-string r))
  ;; what the signature covers ends where the signature starts
  (define covered (subbytes payload 0 (- (bytes-length payload) (reader-left r))))
  (define signature (and signed? (rd-string r)))
  (rd-end r)
  (define pub
    (with-handlers ([exn:fail:ssh? (lambda (e) #f)])
      (define pub (parse-public-blob blob))
      (define bits (public-rsa-bits pub))
      (and (member (algorithm-plain algorithm) (auth-policy-signature-names p))
           (equal? (signature-algorithm->key-type algorithm) (ssh-public-type pub))
           (eq? (algorithm-certificate? algorithm) (and (ssh-public-cert pub) #t))
           (or (not bits) (>= bits (auth-policy-min-rsa-bits p)))
           pub)))
  (define problem (and pub (key-problem (auth-server-crypto a) pub)))
  (cond
    [(or (not pub) (member (ssh-public-key pub) (auth-server-keys a))) (fail! a)]
    [problem (cons (auth-note (format "a public key of ~s was refused: ~a" user problem)) (fail! a))]
    [else
     (ask! a (lambda ()
               (define v ((auth-policy-key p) user pub))
               (define info
                 (and v signed?
                      (verify-signature (auth-server-crypto a) pub algorithm (bytes-append (sstring (auth-server-session-id a)) covered) signature)))
               (cond
                 [(not v) #f]
                 [(not signed?) 'would-do]
                 [(not info) #f]
                 [(sufficient? v info) (set-auth-server-signature! a info) (box (if (key-permission? v) (key-permission-info v) v))]
                 [else #f]))
           (lambda (v)
             (cond [(eq? v 'would-do) (list (encode-message (msg:userauth-pk-ok algorithm blob)))]
                   [(box? v) (set-auth-server-keys! a (cons (ssh-public-key pub) (auth-server-keys a))) (succeed! a "publickey" (unbox v))]
                   [else (fail! a)])))]))
(define (sufficient? v info)
  (define flags (signature-info-flags info))
  (define-values (touch? verified?) (if (key-permission? v) (values (key-permission-touch? v) (key-permission-verified? v)) (values #t #f)))
  (define check (and (key-permission? v) (key-permission-check v)))
  (and (or (not check) (and (check info) #t))
       (or (not flags) (and (or (not touch?) (bitwise-bit-set? flags 0)) (or (not verified?) (bitwise-bit-set? flags 2))))))

;; ---- gssapi-with-mic

(define MAX-MECHANISMS 32)
(define (handle-gss! a user r)
  (define p (auth-server-policy a))
  (define mech (auth-policy-gss p))
  (define count (rd-u32 r))
  (when (> count MAX-MECHANISMS) (protocol-error "too many GSS-API mechanisms"))
  (define offered (for/list ([i count]) (rd-string r)))
  (rd-end r)
  (define data (gss-mic-data (auth-server-session-id a) user))
  (define ctx #f)
  (define (token payload)
    (set-auth-server-handler! a #f)
    (define in (msg:userauth-gssapi-token-token (decode-msg:userauth-gssapi-token payload)))
    (ask! a (lambda () (call-with-values (lambda () ((gss-context-step ctx) in)) list))
          (lambda (l)
            (cond
              [(not l) (fail! a)]
              [else (set-auth-server-handler! a (if (cadr l) mic token))
                    (if (car l) (list (encode-message (msg:userauth-gssapi-token (car l)))) '())]))))
  ;; without a MIC (message 63) nothing binds the context to this session, so it is refused
  (define (mic payload)
    (set-auth-server-handler! a #f)
    (define m (if (= 66 (message-number payload)) (msg:userauth-gssapi-mic-mic (decode-msg:userauth-gssapi-mic payload)) #f))
    (if m
        (ask! a (lambda () (and ((gss-context-verify-mic ctx) data m) ((auth-policy-gss-allow p) user ((gss-context-peer ctx)))))
              (lambda (v) (conclude! a "gssapi-with-mic" v)))
        (fail! a)))
  (cond
    [(not (member (gss-mech-oid mech) offered)) (fail! a)]
    [else
     (ask! a (lambda () ((gss-mech-accept mech)))
           (lambda (c)
             (cond [(not c) (fail! a)]
                   [else (set! ctx c)
                         (set-auth-server-handler! a token)
                         (list (encode-message (msg:userauth-gssapi-response (gss-mech-oid mech))))])))]))
