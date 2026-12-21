#lang racket/base
;; Authentication, client side (RFC 4252, 4256, 4462), without I/O. Tries the credentials in order,
;; skipping those whose method the server does not accept at the moment.

(require racket/list
         racket/string
         "event.rkt"
         "../../gss/util/interface.rkt"
         "../../key/util/public.rkt"
         "../../key/util/signer.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/message.rkt")

(provide (struct-out key-credential)
         (struct-out password-credential)
         (struct-out interactive-credential)
         (struct-out gss-credential)
         make-auth-client
         auth-client?
         auth-client-start!
         auth-client-receive!
         auth-client-answer!)

;; The procedures in credentials are called through auth-ask, so they may block.
(struct key-credential (signer))
;; get: attempt-number (from 1) -> string, or #f to give up
;; change: prompt -> string or #f, called when the server demands a new password; or #f
(struct password-credential (get change tries))
;; respond: name instruction prompts -> list of strings, or #f to give up. prompts: list of (cons text echo?)
(struct interactive-credential (respond tries))
;; host: the name the server's service ticket is for
(struct gss-credential (mech host))

(define (credential-method c)
  (cond [(key-credential? c) "publickey"] [(password-credential? c) "password"]
        [(interactive-credential? c) "keyboard-interactive"] [(gss-credential? c) "gssapi-with-mic"]
        [else (raise-argument-error 'make-auth-client "a credential" c)]))

;; handler: payload -> items, for the next message of the running method; answer: value -> items, while an
;; auth-ask is open; fallback: -> items, what to do after USERAUTH_FAILURE other than taking the next
;; credential (another password), or #f. last-methods: from the last USERAUTH_FAILURE; waiting: messages
;; that came while an auth-ask was open, newest first. state: 'new 'service 'running 'done
(struct auth-client (user session-id signature-names [left #:mutable] [state #:mutable] [handler #:mutable] [answer #:mutable]
                          [fallback #:mutable] [method #:mutable] [tried #:mutable] [banner-bytes #:mutable]
                          [last-methods #:mutable] [waiting #:mutable]))

;; session-id: of the transport; signature-names: procedure -> list of strings or #f, the server's
;; server-sig-algs once it has sent them
(define (make-auth-client user session-id credentials signature-names)
  (for-each credential-method credentials)
  (auth-client user session-id signature-names credentials 'new #f #f #f "none" '() 0 '() '()))

(define (protocol-error fmt . args) (apply ssh-fail DISCONNECT-PROTOCOL-ERROR fmt args))

(define (request a method data) (encode-message (msg:userauth-request (auth-client-user a) "ssh-connection" method data)))
(define (expect! a handler) (set-auth-client-handler! a handler))
;; asks; then: value -> items. An exception goes on with the next attempt
(define (ask! a run then)
  (expect! a #f)
  (set-auth-client-answer! a (lambda (v) (if (exn? v) (cons (auth-note (exn-message v)) (give-up! a)) (then v))))
  (list (auth-ask run)))

(define (auth-client-start! a)
  (set-auth-client-state! a 'service)
  (list (encode-message (msg:service-request "ssh-userauth"))))

(define (auth-client-answer! a v)
  (define k (or (auth-client-answer a) (raise-arguments-error 'auth-client-answer! "nothing was asked")))
  (set-auth-client-answer! a #f)
  (let loop ([items (k v)])
    (define l (reverse (auth-client-waiting a)))
    (cond
      [(or (auth-client-answer a) (null? l)) items]
      [else
       (set-auth-client-waiting! a (reverse (cdr l)))
       (loop (append items (auth-client-receive! a (car l))))])))

(define BANNER-LIMIT 65536)
(define MAX-WAITING 4)
(define (auth-client-receive! a payload)
  (define n (message-number payload))
  (case (auth-client-state a)
    [(service)
     (unless (equal? "ssh-userauth" (msg:service-accept-name (decode-msg:service-accept payload))) (protocol-error "wrong service accepted"))
     (set-auth-client-state! a 'running)
     ;; "none" tells which methods there are
     (list (request a "none" #""))]
    [(running)
     (cond
       [(= n 53)
        (define text (msg:userauth-banner-text (decode-msg:userauth-banner payload)))
        (set-auth-client-banner-bytes! a (+ (auth-client-banner-bytes a) (bytes-length text)))
        (when (> (auth-client-banner-bytes a) BANNER-LIMIT) (protocol-error "banner too long"))
        (list (auth-banner (bytes->string/utf-8 text #\uFFFD)))]
       [(and (auth-client-answer a) (not (= n 53)))
        ;; a GSS-API server may refuse while the client still computes its next message
        (when (>= (length (auth-client-waiting a)) MAX-WAITING) (protocol-error "unexpected message ~a during authentication" n))
        (set-auth-client-waiting! a (cons payload (auth-client-waiting a)))
        '()]
       [else
        (case n
          [(51)
           (define m (decode-msg:userauth-failure payload))
           (define fallback (auth-client-fallback a))
           (define methods (msg:userauth-failure-methods m))
           (expect! a #f)
           (set-auth-client-fallback! a #f)
           (if (and fallback (not (msg:userauth-failure-partial? m)) (member (auth-client-method a) methods))
               (fallback)
               (next! a methods))]
          [(52)
           (decode-msg:userauth-success payload)
           (set-auth-client-state! a 'done)
           (list (auth-success (auth-client-user a) (auth-client-method a) #f #f))]
          [else
           (define h (auth-client-handler a))
           (unless h (protocol-error "unexpected message ~a during authentication" n))
           (h payload)])])]
    [else (protocol-error "unexpected message ~a before authentication" n)]))

;; the running attempt is over without a message to the server; the last known methods still hold
(define (give-up! a) (set-auth-client-fallback! a #f) (next! a (auth-client-last-methods a)))

(define (next! a methods)
  (set-auth-client-last-methods! a methods)
  (define c (findf (lambda (c) (member (credential-method c) methods)) (auth-client-left a)))
  (cond
    [(not c) (set-auth-client-state! a 'done) (list (auth-failure methods (reverse (auth-client-tried a))))]
    [else
     (set-auth-client-left! a (remq c (auth-client-left a)))
     (set-auth-client-method! a (credential-method c))
     (set-auth-client-tried! a (cons (credential-method c) (auth-client-tried a)))
     (cond [(key-credential? c) (try-key! a (key-credential-signer c))]
           [(password-credential? c) (try-password! a c 1)]
           [(interactive-credential? c) (try-interactive! a c 1)]
           [else (try-gss! a c)])]))

;; ---- publickey

(define (try-key! a signer)
  (define pub (ssh-signer-public signer))
  (define accepted ((auth-client-signature-names a)))
  (define algorithm
    (for/first ([n (algorithms-for-key pub)] #:when (or (not accepted) (member n accepted) (member (algorithm-plain n) accepted))) n))
  (cond
    [(not algorithm) (cons (auth-note (format "the server accepts no signature algorithm of ~a" (ssh-public-type pub))) (next! a (auth-client-last-methods a)))]
    [else
     (define blob (ssh-public-blob pub))
     (define (data signed?) (bytes-append (bool signed?) (sstring algorithm) (sstring blob)))
     ;; ask first whether the key would do: signing can cost a passphrase or a touch
     (expect! a (lambda (payload)
                  (define ok (decode-msg:userauth-pk-ok payload))
                  (unless (and (equal? algorithm (msg:userauth-pk-ok-algorithm ok)) (equal? blob (msg:userauth-pk-ok-key ok)))
                    (protocol-error "the server confirmed another key"))
                  (define req (request a "publickey" (data #t)))
                  (ask! a (lambda () ((ssh-signer-sign signer) algorithm (bytes-append (sstring (auth-client-session-id a)) req)))
                        (lambda (signature) (list (bytes-append req (sstring signature)))))))
     (list (request a "publickey" (data #f)))]))

;; ---- password

(define (try-password! a c attempt)
  (define (again!) (if (< attempt (password-credential-tries c)) (try-password! a c (add1 attempt)) (next! a (auth-client-last-methods a))))
  (ask! a (lambda () ((password-credential-get c) attempt))
        (lambda (password)
          (cond
            [(not password) (give-up! a)]
            [else
             (set-auth-client-fallback! a again!)
             (expect! a (lambda (payload) (change-password! a c password (decode-msg:userauth-passwd-changereq payload))))
             (list (request a "password" (bytes-append (bool #f) (sstring password))))]))))
(define (change-password! a c old m)
  (define change (password-credential-change c))
  (define prompt (bytes->string/utf-8 (msg:userauth-passwd-changereq-prompt m) #\uFFFD))
  (cond
    [(not change) (cons (auth-note "the server demands a new password") (give-up! a))]
    [else
     (ask! a (lambda () (change prompt))
           (lambda (new)
             (cond [(not new) (give-up! a)]
                   [else (expect! a (lambda (payload) (change-password! a c old (decode-msg:userauth-passwd-changereq payload))))
                         (list (request a "password" (bytes-append (bool #t) (sstring old) (sstring new))))])))]))

;; ---- keyboard-interactive

(define MAX-PROMPTS 100)
(define (try-interactive! a c attempt)
  (define asked? #f)
  (define (handle payload)
    (define m (decode-msg:userauth-info-request payload))
    (define count (msg:userauth-info-request-count m))
    (when (> count MAX-PROMPTS) (protocol-error "too many prompts"))
    (define r (make-reader (msg:userauth-info-request-data m)))
    (define prompts (for/list ([i count]) (let* ([t (rd-string r)] [echo? (rd-bool r)]) (cons (bytes->string/utf-8 t #\uFFFD) echo?))))
    (rd-end r)
    (define (text bs) (bytes->string/utf-8 bs #\uFFFD))
    (define (send answers)
      (expect! a handle)
      (list (encode-message (msg:userauth-info-response count (apply bytes-append (map sstring answers))))))
    (when (pair? prompts) (set! asked? #t))
    (ask! a (lambda ()
              (define answers ((interactive-credential-respond c) (text (msg:userauth-info-request-name m)) (text (msg:userauth-info-request-instruction m)) prompts))
              (unless (or (not answers) (and (list? answers) (andmap string? answers) (= count (length answers))))
                (error 'keyboard-interactive "expected ~a answers" count))
              answers)
          (lambda (answers) (if answers (send answers) (give-up! a)))))
  ;; a server that failed without a question would fail again
  (set-auth-client-fallback! a (lambda () (if (and asked? (< attempt (interactive-credential-tries c))) (try-interactive! a c (add1 attempt)) (next! a (auth-client-last-methods a)))))
  (expect! a handle)
  (list (request a "keyboard-interactive" (bytes-append (sstring "") (sstring "")))))

;; ---- gssapi-with-mic

(define (try-gss! a c)
  (define mech (gss-credential-mech c))
  (define oid (gss-mech-oid mech))
  ;; get the context before the server hears of it: without credentials there is no attempt
  (ask! a (lambda () (define ctx ((gss-mech-initiate mech) (gss-credential-host c)))
            (define-values (token done?) ((gss-context-step ctx) #f))
            (list ctx token done?))
        (lambda (l)
          (define-values (ctx token done?) (apply values l))
          (define (finish!)
            (define data (gss-mic-data (auth-client-session-id a) (auth-client-user a)))
            (ask! a (lambda () ((gss-context-mic ctx) data))
                  (lambda (mic) (expect! a errors) (list (encode-message (msg:userauth-gssapi-mic mic))))))
          (define (go! token done?)
            (define out (if token (list (encode-message (msg:userauth-gssapi-token token))) '()))
            (append out (cond [done? (finish!)] [else (expect! a exchange) '()])))
          (define (errors payload)
            (case (message-number payload)
              [(64) (define m (decode-msg:userauth-gssapi-error payload))
                    (list (auth-note (string-append "GSS-API: " (bytes->string/utf-8 (msg:userauth-gssapi-error-text m) #\uFFFD))))]
              [(65) (decode-msg:userauth-gssapi-errtok payload) '()]
              [else (protocol-error "unexpected message during gssapi-with-mic")]))
          (define (exchange payload)
            (case (message-number payload)
              [(61) (define in (msg:userauth-gssapi-token-token (decode-msg:userauth-gssapi-token payload)))
                    (ask! a (lambda () (call-with-values (lambda () ((gss-context-step ctx) in)) list)) (lambda (l) (apply go! l)))]
              [else (errors payload)]))
          (expect! a (lambda (payload)
                       (case (message-number payload)
                         [(60) (unless (equal? oid (msg:userauth-gssapi-response-mechanism (decode-msg:userauth-gssapi-response payload)))
                                 (protocol-error "the server chose another GSS-API mechanism"))
                               (go! token done?)]
                         [else (errors payload)])))
          (list (request a "gssapi-with-mic" (bytes-append (u32 1) (sstring oid)))))))

(provide gss-mic-data)
;; what the MIC covers (RFC 4462 §3.5)
(define (gss-mic-data session-id user)
  (bytes-append (sstring session-id) (encode-message (msg:userauth-request user "ssh-connection" "gssapi-with-mic" #""))))
