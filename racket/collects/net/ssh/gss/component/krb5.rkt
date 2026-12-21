#lang racket/base
;; Kerberos 5 as a gss-mech: for clients with tickets from a credential cache, for services with a keytab.

(require ffi/unsafe
         racket/file
         racket/string
         "../util/der.rkt"
         "../util/enctype.rkt"
         "../util/interface.rkt"
         "../util/message.rkt"
         "../util/store.rkt"
         "../util/token.rkt"
         "../../crypto/util/interface.rkt"
         "../../sock/util/interface.rkt")

(provide make-krb5-mech
         read-krb5-config
         ccache-path)

;; the file of a credential cache's name, as in KRB5CCNAME; #f for the default one -> path, or #f for caches that are
;; not in a file (in the kernel, in a daemon)
(define (ccache-path name)
  (cond
    [(not name) (and (memq (system-type 'os*) '(linux macosx freebsd openbsd netbsd))
                     (string->path (format "/tmp/krb5cc_~a" ((get-ffi-obj "getuid" #f (_fun -> _uint32))))))]
    [(regexp-match #rx"^(?:FILE:)?(/.*)$" name) => (lambda (m) (string->path (cadr m)))]
    [else #f]))

;; reads krb5.conf files and what they include; later files add to earlier ones -> krb5-config
(define (read-krb5-config paths)
  (define (text path depth)
    (define (included f) (if (< depth 8) (text f (add1 depth)) ""))
    (if (file-exists? path)
        (string-join
         (for/list ([line (regexp-split #rx"\r?\n" (bytes->string/utf-8 (file->bytes path) #\?))])
           (cond
             [(regexp-match #px"^include\\s+(/\\S+)\\s*$" line) => (lambda (m) (included (cadr m)))]
             [(regexp-match #px"^includedir\\s+(/\\S+)\\s*$" line)
              => (lambda (m)
                   (if (directory-exists? (cadr m))
                       (string-join (for/list ([f (directory-list (cadr m))] #:when (regexp-match? #px"^[A-Za-z0-9_-]+(\\.conf)?$" (path->string f))) (included (build-path (cadr m) f))) "\n")
                       ""))]
             [else line]))
         "\n")
        ""))
  (parse-krb5-config (string-join (for/list ([p paths]) (text p 0)) "\n")))

(define KDC-LIMIT 1048576)
(define (clock) (/ (floor (* 1000 (current-inexact-milliseconds))) 1000000))
(define (seconds t) (inexact->exact (floor t)))
(define (microseconds t) (inexact->exact (floor (* 1000000 (- t (floor t))))))

;; ccache: path of a credential cache in a file, or #f: no use as a client
;; keytab: path, or #f: no use as a service; service?: principal names (list of strings) -> boolean, which of the
;;   keytab's principals may be used
;; now: -> exact seconds since 1970; skew: seconds by which the clocks of others may differ
;; dialer: for KDCs, over TCP; timeout: seconds for one KDC
(define (make-krb5-mech crypto #:ccache [ccache #f] #:keytab [keytab #f] #:config [config (krb5-config #f (hash) '())] #:dialer [dialer #f] #:timeout [timeout 10] #:now [now clock] #:skew [skew 300]
                        #:service? [service? (lambda (names) (equal? "host" (car names)))])
  (gss-mech KRB5-OID
            (and ccache (lambda (host) (initiate crypto ccache config dialer timeout now (string-downcase host))))
            (and keytab (let ([seen (make-replay-cache skew)]) (lambda () (accept crypto keytab service? seen now skew))))))

;; what both sides share once they are done; sequence: of our next MIC
(define (context c step done? key acceptor? acceptor-key? sequence peer)
  (define (ready who) (unless (done?) (raise-arguments-error who "the exchange is not complete")))
  (define next #f)
  (gss-context step
               (lambda (message) (ready 'mic) (unless next (set! next (sequence))) (begin0 (make-mic c (key) acceptor? (acceptor-key?) next message) (set! next (add1 next))))
               (lambda (message mic) (ready 'verify-mic) (check-mic c (key) (not acceptor?) (acceptor-key?) message mic))
               peer))
(define (random-number c bytes) (for/fold ([n 0]) ([b (in-bytes ((ssh-crypto-random-bytes c) bytes))]) (+ (* 256 n) b)))

;; ================================ client

(define (initiate c ccache config dialer timeout now host)
  (unless (file-exists? ccache) (krb5-fail 'no-credentials "no credential cache at ~a" ccache))
  (define-values (client tickets) (parse-ccache (file->bytes ccache)))
  (define-values (t key) (service-ticket c client tickets config dialer timeout now host))
  (define state 'new)
  (define subkey (new-key c (krb5-key-type key)))
  ;; 30 bits: MIT takes numbers from 2^31 on for negative ones
  (define sequence (arithmetic-shift (random-number c 4) -2))
  (define their-key #f)
  (define sent #f)
  (define (step token)
    (case state
      [(new)
       (define at (now))
       (set! sent at)
       (define auth (make-authenticator client #:seconds (seconds at) #:microseconds (microseconds at) #:subkey subkey #:sequence sequence
                                        #:checksum (cons GSS-CHECKSUM-TYPE (gss-checksum (+ FLAG-MUTUAL FLAG-INTEGRITY)))))
       (set! state 'sent)
       (values (wrap-token AP-REQUEST (make-ap-request t (krb5-key-type key) (krb5-encrypt c key 11 auth) #:mutual? #t)) #f)]
      [(sent)
       (define m (unwrap-token AP-REPLY token))
       (when (krb-error? m) (raise-krb-error m "the server refused"))
       (define-values (s us k number) (parse-ap-reply m (lambda (type usage cipher) (krb5-decrypt c key usage cipher))))
       ;; the time that we sent proves that the server could read our request
       (unless (and (= s (seconds sent)) (= us (microseconds sent))) (krb5-fail 'mutual "the server's answer is for another request"))
       (set! their-key k)
       (set! state 'done)
       (values #f #t)]
      [else (krb5-fail 'state "unexpected token")]))
  (context c step (lambda () (eq? state 'done)) (lambda () (or their-key subkey)) #f (lambda () (and their-key #t)) (lambda () sequence)
           (lambda () (principal->string (ticket-service t)))))

;; -> (values ticket session-key) for host/<host>: from the cache, or from the KDCs, following referrals
(define (service-ticket c client tickets config dialer timeout now host)
  (define names (list "host" host))
  (define at (now))
  (define (valid? e) (> (cached-end e) (+ at 30)))
  (define have (for/first ([e tickets] #:when (and (valid? e) (equal? names (principal-names (cached-service e))) (same-principal? client (cached-client e)))) e))
  (cond
    [have (values (cached-ticket have) (cached-key have))]
    [else
     (define realm (principal-realm client))
     (define tgt (or (for/first ([e tickets] #:when (and (equal? (list "krbtgt" realm) (principal-names (cached-service e))) (same-principal? client (cached-client e)) (valid? e))) e)
                     (krb5-fail 'no-credentials "no valid ticket-granting ticket in the cache for ~a; run kinit" (principal->string client))))
     (define target (realm-for-host config host))
     ;; realm: whose ticket-granting ticket it is
     (let loop ([t (cached-ticket tgt)] [key (cached-key tgt)] [realm realm] [visited '()])
       (when (or (member realm visited) (> (length visited) 10)) (krb5-fail 'referral "the KDCs refer to each other"))
       (define wanted (if (and target (not (equal? target realm))) (principal realm 2 (list "krbtgt" target)) (principal realm 3 names)))
       (define nonce (arithmetic-shift (random-number c 4) -1))
       (define at (now))
       (define request
         (make-tgs-request #:ticket t #:key-type (krb5-key-type key) #:client client #:service wanted #:nonce nonce #:seconds (seconds at) #:microseconds (microseconds at)
                           #:encrypt (lambda (usage bs) (krb5-encrypt c key usage bs)) #:checksum (lambda (usage bs) (krb5-checksum c key usage bs))))
       (define r (parse-kdc-reply (ask-kdc config dialer timeout realm request) nonce (lambda (type usage cipher) (krb5-decrypt c key usage cipher))))
       (define got (principal-names (kdc-reply-service r)))
       (cond
         [(equal? got names) (values (kdc-reply-ticket r) (kdc-reply-key r))]
         ;; a ticket for the next realm's KDC
         [(and (= 2 (length got)) (equal? "krbtgt" (car got))) (loop (kdc-reply-ticket r) (kdc-reply-key r) (cadr got) (cons realm visited))]
         [else (krb5-fail 'service "the KDC gave a ticket for ~a" (principal->string (kdc-reply-service r)))]))]))

(define (ask-kdc config dialer timeout realm request)
  (define kdcs (hash-ref (krb5-config-kdcs config) realm '()))
  (when (or (null? kdcs) (not dialer)) (krb5-fail 'no-kdc "no KDC is configured for the realm ~a" realm))
  (define (ask address)       ; -> bytes, or an exception as a value
    (define cust (make-custodian))
    (define ch (make-channel))
    (dynamic-wind
     void
     (lambda ()
       (parameterize ([current-custodian cust])
         (thread (lambda ()
                   (channel-put
                    ch
                    (with-handlers ([exn:fail? values])
                      (define s ((ssh-dialer-connect dialer) address))
                      (write-bytes (integer->integer-bytes (bytes-length request) 4 #f #t) (ssh-stream-out s))
                      (write-bytes request (ssh-stream-out s))
                      (flush-output (ssh-stream-out s))
                      (define (need n) (define b (read-bytes n (ssh-stream-in s))) (unless (and (bytes? b) (= n (bytes-length b))) (krb5-fail 'kdc "the KDC closed the connection")) b)
                      (define n (integer-bytes->integer (need 4) #f #t))
                      (unless (<= 1 n KDC-LIMIT) (malformed))
                      (need n))))))
       (or (sync/timeout/enable-break timeout ch) (exn:fail:krb5 "Kerberos: the KDC does not answer" (current-continuation-marks) 'timeout)))
     (lambda () (custodian-shutdown-all cust))))
  (let loop ([l kdcs])
    (define r (ask (car l)))
    (cond [(bytes? r) r]
          [(pair? (cdr l)) (loop (cdr l))]
          [else (krb5-fail 'no-kdc "no KDC of ~a can be reached: ~a" realm (exn-message r))])))

;; ================================ service

;; authenticators seen within the time in which they would be accepted: digest -> time
;; state: box of (cons immutable-hash time-of-last-cleaning). No lock: a login that is killed must not keep one
(struct replay-cache (state skew))
(define (make-replay-cache skew) (replay-cache (box (cons (hash) 0)) skew))
(define (first-time? r digest at)
  (let try ()
    (define old (unbox (replay-cache-state r)))
    (define clean? (> at (+ 60 (cdr old))))
    (define t (if clean? (for/hash ([(k v) (in-hash (car old))] #:unless (< v (- at (* 2 (replay-cache-skew r))))) (values k v)) (car old)))
    (cond [(hash-ref (car old) digest #f) #f]
          [(box-cas! (replay-cache-state r) old (cons (hash-set t digest at) (if clean? at (cdr old)))) #t]
          [else (try)])))

(define TRANSITED-CHECKED (arithmetic-shift 1 (- 31 12))) (define INVALID (arithmetic-shift 1 (- 31 7)))
(define (accept c keytab service? seen now skew)
  (define state 'new)
  (define client #f) (define session-key #f) (define subkey #f) (define their-key #f)
  (define sequence 0)
  (define (step token)
    (unless (eq? state 'new) (krb5-fail 'state "unexpected token"))
    (define r (parse-ap-request (unwrap-token AP-REQUEST token)))
    (define t (ap-request-ticket r))
    (define (usable? e) (and (= (krb5-key-type (keytab-entry-key e)) (ticket-type t)) (same-principal? (keytab-entry-principal e) (ticket-service t)) (service? (principal-names (keytab-entry-principal e)))
                             (or (not (ticket-version t)) (= (ticket-version t) (keytab-entry-version e)))))
    (define entry (or (for/first ([e (parse-keytab (file->bytes keytab))] #:when (usable? e)) e)
                      (krb5-fail 'no-key "the keytab has no key of this kind and version for ~a" (principal->string (ticket-service t)))))
    (define content (parse-ticket-content (krb5-decrypt c (keytab-entry-key entry) 2 (ticket-cipher t))))
    (define at (now))
    (unless (<= (ticket-content-start content) (+ at skew)) (krb5-fail 33 "the ticket is not valid yet"))
    (unless (< at (+ (ticket-content-end content) skew)) (krb5-fail 32 "the ticket has expired"))
    (unless (zero? (bitwise-and INVALID (ticket-content-flags content))) (krb5-fail 33 "the ticket is not valid"))
    ;; from another realm: our KDC must have checked the path, which is not done here
    (unless (or (equal? (principal-realm (ticket-content-client content)) (principal-realm (ticket-service t)))
                (not (zero? (bitwise-and TRANSITED-CHECKED (ticket-content-flags content)))))
      (krb5-fail 'transited "the KDC did not check the realms that the ticket came through"))
    (set! session-key (ticket-content-key content))
    (unless (= (ap-request-type r) (krb5-key-type session-key)) (malformed))
    (define a (parse-authenticator (krb5-decrypt c session-key 11 (ap-request-cipher r))))
    (unless (same-principal? (authenticator-client a) (ticket-content-client content)) (krb5-fail 36 "the ticket and the authenticator do not match"))
    (unless (<= (abs (- (authenticator-seconds a) at)) skew) (krb5-fail 37 "the clocks differ too much"))
    (define flags (parse-gss-checksum (authenticator-checksum a)))
    (unless (first-time? seen ((ssh-crypto-digest c) 'sha256 (ap-request-cipher r)) at) (krb5-fail 34 "the request was used before"))
    (set! their-key (authenticator-subkey a))
    (set! client (ticket-content-client content))
    (set! state 'done)
    (cond
      [(and (ap-request-mutual? r) (not (zero? (bitwise-and flags FLAG-MUTUAL))))
       (set! subkey (new-key c (krb5-key-type session-key)))
       (set! sequence (arithmetic-shift (random-number c 4) -2))
       (values (wrap-token AP-REPLY (make-ap-reply (krb5-key-type session-key) (lambda (usage bs) (krb5-encrypt c session-key usage bs))
                                                   (authenticator-seconds a) (authenticator-microseconds a) subkey sequence))
               #t)]
      [else (values #f #t)]))
  (context c step (lambda () (eq? state 'done)) (lambda () (or subkey their-key session-key)) #t (lambda () (and subkey #t)) (lambda () sequence)
           (lambda () (principal->text client))))
