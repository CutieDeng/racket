#lang racket/base
;; Signing and making keys with FIDO2 security keys.

(require (only-in racket/list last)
         "../util/cbor.rkt"
         "../util/ctap.rkt"
         "../util/hid.rkt"
         "../util/interface.rkt"
         "../../crypto/util/interface.rkt"
         "../../key/util/public.rkt"
         "../../key/util/signer.rkt"
         "../../wire/util/codec.rkt")

(provide security-key-signer
         make-security-key
         resident-keys)

;; times: seconds; answer: for a device to answer or to say that it is still busy; touch: for the user
(define ANSWER-TIME 3)

(define (fail code fmt . args) (raise (exn:fail:fido (string-append "security key: " (apply format fmt args)) (current-continuation-marks) code #f)))
;; for with-handlers
(define ((code? l) e) (and (exn:fail:fido? e) (memq (exn:fail:fido-code e) l) #t))
(define (fail-status n [retries #f]) (raise (exn:fail:fido (string-append "security key: " (status-text n) (if retries (format "; ~a tries left" retries) "")) (current-continuation-marks) (status-code n) retries)))

;; ================================ messages

;; channel: 4 bytes given by the device; info: its getInfo answer
(struct session (link channel [info #:mutable] on-touch touch-time))

(define (receive link timeout)
  (define r (sync/timeout timeout (fido-link-receive-evt link)))
  (cond [(not r) (fail 'timeout "the device does not answer")] [(eof-object? r) (fail 'transport "the device is gone")] [else r]))
;; whatever goes wrong here, another device may still do
(define (send link channel command data)
  (with-handlers ([(lambda (e) (and (exn:fail? e) (not (exn:fail:fido? e)))) (lambda (e) (fail 'transport "cannot send to the device: ~a" (exn-message e)))])
    (for ([r (message->reports channel command data)]) ((fido-link-send link) r))))
;; -> (values command data) of the next message in this channel; what belongs to others is passed over
(define (receive-message link channel deadline)
  (define (left) (max 0 (/ (- deadline (current-inexact-monotonic-milliseconds)) 1000.0)))
  (let start ()
    (define-values (command n first) (report-start channel (receive link (left))))
    (cond
      [(not command) (start)]
      [else
       (let loop ([parts (list first)] [have (bytes-length first)] [sequence 0])
         (cond
           [(= have n) (values command (apply bytes-append (reverse parts)))]
           [else
            (define r (receive link (left)))
            (cond
              [(not (report-in? channel r)) (loop parts have sequence)]
              [else
               (define d (report-next channel r sequence (- n have)))
               (unless d (fail 'transport "the device's answer is damaged"))
               (loop (cons d parts) (+ have (bytes-length d)) (add1 sequence))])]))])))
(define (deadline seconds) (+ (current-inexact-monotonic-milliseconds) (* 1000 seconds)))

;; opens a channel; other programs may be talking to the device at the same time
(define (start-session c link on-touch touch-time)
  (define nonce ((ssh-crypto-random-bytes c) 8))
  (define end (deadline ANSWER-TIME))
  (send link BROADCAST HID-INIT nonce)
  (let loop ()
    (define-values (command data) (receive-message link BROADCAST end))
    (cond
      [(and (= command HID-INIT) (>= (bytes-length data) 17) (equal? nonce (subbytes data 0 8)))
       ;; bit 2 of the capabilities: CTAP2
       (unless (bitwise-bit-set? (bytes-ref data 16) 2) (fail 'unsupported "the device does not speak CTAP2"))
       (define s (session link (subbytes data 8 12) #f on-touch touch-time))
       (set-session-info! s (call s 4 #f))
       s]
      [else (loop)])))

;; sends a request and waits for the answer -> hash; an exn:fail:fido for an error status
(define (call s command parameters)
  (define link (session-link s)) (define channel (session-channel s))
  (define finished? #f)
  (dynamic-wind
   void
   (lambda ()
     (define bs
       (let try ([n 50])
         (send link channel HID-CBOR (request command parameters))
         (define r (wait-answer s))
         (cond [r r] [(zero? n) (fail 'channel-busy "the device is busy")] [else (sleep 0.1) (try (sub1 n))])))
     (set! finished? #t)
     (when (zero? (bytes-length bs)) (fail 'transport "the device's answer is empty"))
     (unless (zero? (bytes-ref bs 0)) (fail-status (bytes-ref bs 0)))
     (cond
       [(= 1 (bytes-length bs)) (hash)]
       [else
        (define v (with-handlers ([exn:fail:cbor? (lambda (e) #f)]) (let-values ([(v end) (cbor-decode bs 1)]) (and (= end (bytes-length bs)) v))))
        (unless (hash? v) (fail 'transport "the device's answer is malformed"))
        v]))
   ;; whoever stops waiting makes the device stop blinking
   (lambda () (unless finished? (with-handlers ([exn:fail? void]) (send link channel HID-CANCEL #""))))))
;; -> bytes, or #f when the device is busy with someone else
(define (wait-answer s)
  (define touch-end #f)
  (let loop ([end (deadline ANSWER-TIME)])
    (define-values (command data) (receive-message (session-link s) (session-channel s) end))
    (cond
      [(= command HID-CBOR) data]
      [(= command HID-KEEPALIVE)
       ;; 1: working; 2: waiting for the user
       (when (and (equal? data (bytes 2)) (not touch-end))
         (set! touch-end (deadline (session-touch-time s)))
         ((session-on-touch s)))
       (when (and touch-end (> (current-inexact-monotonic-milliseconds) touch-end)) (fail 'timeout "nobody touched the device in time"))
       (loop (deadline ANSWER-TIME))]
      [(and (= command HID-ERROR) (equal? data (bytes 6))) #f]
      [else (fail 'transport "the device reports a transmission error")])))

(define (call-with-session c device on-touch touch-time proc)
  (define link ((fido-device-open device)))
  (dynamic-wind void (lambda () (proc (start-session c link on-touch touch-time))) (lambda () ((fido-link-close link)))))

;; ================================ PIN

(define (option s name) (let ([o (hash-ref (session-info s) 4 #f)]) (and (hash? o) (eq? #t (hash-ref o name #f)))))
;; whether it can hide keys
(define (protects? s) (let ([l (hash-ref (session-info s) 2 '())]) (and (list? l) (member "credProtect" l) #t)))
(define PERMIT-MAKE 1) (define PERMIT-SIGN 2) (define PERMIT-MANAGE 4)
;; -> (list protocol token). get-pin: device-name -> string or #f. The token takes the place of the PIN for one
;; operation; `permission` and `rp` bind it, on devices that can
;; refused: mutable hash of the (cons device-id PIN) that a device has refused. They are not sent again: a device
;; locks itself after a few wrong ones, and one login may try several keys
(define (get-token c s device get-pin permission rp [refused (make-hash)])
  (unless (option s "clientPin") (fail 'pin-not-set "the device has no PIN, and this key needs one"))
  (define given (get-pin (fido-device-name device)))
  (unless given (fail 'pin "a PIN is needed"))
  (define pin (string-normalize-nfc given))
  (unless (and (<= 4 (string-length pin)) (<= (string-utf-8-length pin) 63)) (fail 'pin-invalid "a PIN has at least 4 characters and at most 63 bytes"))
  (define this (cons (fido-device-id device) pin))
  (when (hash-ref refused this #f) (fail 'pin-invalid "the device has refused this PIN before"))
  (define offered (hash-ref (session-info s) 6 '(1)))
  (define protocol (or (for/first ([p (if (list? offered) offered '())] #:when (memv p '(1 2))) p) (fail 'unsupported "no common PIN protocol")))
  (define-values (ours key) (pin-exchange c protocol (hash-ref (call s 6 (hash 1 protocol 2 2)) 1 #f)))
  (unless key (fail 'transport "the device's key is malformed"))
  (define answer
    (with-handlers ([(lambda (e) (and (exn:fail:fido? e) (eq? 'pin-invalid (exn:fail:fido-code e))))
                     (lambda (e)
                       (hash-set! refused this #t)
                       (define left (hash-ref (call s 6 (hash 1 protocol 2 1)) 3 #f))
                       (fail-status #x31 left))])
      (define base (hash 1 protocol 3 ours 6 (pin-hash-encrypted c protocol key pin)))
      (call s 6 (if (option s "pinUvAuthToken")
                    (let ([h (hash-set* base 2 9 9 permission)]) (if rp (hash-set h 10 rp) h))
                    (hash-set base 2 5)))))
  (list protocol (or (pin-token c protocol key (hash-ref answer 2 #f)) (fail 'transport "the device's token is malformed"))))
(define (with-token c h token message at-parameter at-protocol)
  (if token (hash-set* h at-parameter (pin-authenticate c (car token) (cadr token) message) at-protocol (car token)) h))

;; the one that the user touches
(define (touched-device c devices on-touch touch-time)
  (define chosen (make-channel))
  (define told? #f)
  (define (tell) (unless told? (set! told? #t) (on-touch)))
  (define asked '())                    ; devices that have waited for a touch; an answer without that is no choice
  ;; Every device with a PIN waits for a touch before it refuses this, since it has an empty proof of the PIN
  (define (ask s)
    (define offered (hash-ref (session-info s) 6 '(1)))
    (call s 1 (hash 1 (make-bytes 32 0) 2 (hash "id" "ssh:") 3 (hash "id" #"\0" "name" "touch" "displayName" "touch") 4 (list (hash "alg" -7 "type" "public-key"))
                    8 #"" 9 (if (and (list? offered) (pair? offered)) (car offered) 1))))
  (define (start d)
    (thread (lambda ()
              (with-handlers ([exn:break? void]
                              [(lambda (e) (and ((code? '(pin-invalid pin-not-set pin-auth-invalid)) e) (memq d asked))) (lambda (e) (channel-put chosen d))]
                              [exn:fail? void])
                (parameterize-break #t (call-with-session c d (lambda () (set! asked (cons d asked)) (tell)) touch-time ask))))))
  (define threads '())
  (dynamic-wind
   void
   (lambda ()
     (parameterize-break #f (for ([d devices]) (set! threads (cons (start d) threads))))
     (or (sync chosen (handle-evt (thread (lambda () (for-each sync threads))) (lambda (_) #f)))
         (fail 'timeout "no device was touched in time")))
   ;; the others stop blinking
   (lambda ()
     (for ([t threads]) (break-thread t))
     (define all (thread (lambda () (for-each sync threads))))
     (unless (sync/timeout 1 all) (for-each kill-thread threads)))))

;; ================================ signing

;; The key's private half is in one of the devices.
;; devices: -> list of fido-device; get-pin: device-name -> string or #f; on-touch: -> void, called when the user is
;; to touch the device; certificate: an ssh-public with a certificate for the key, or #f; refused-pins: a mutable hash,
;; the same for all keys that are tried with the same get-pin, so that a wrong PIN is sent only once
(define (security-key-signer c p devices #:pin [get-pin (lambda (name) #f)] #:on-touch [on-touch void] #:touch-time [touch-time 60] #:certificate [cert #f]
                             #:refused-pins [refused (make-hash)])
  (define sk (or (ssh-private-sk p) (raise-arguments-error 'security-key-signer "not a key of a security key" "comment" (ssh-private-comment p))))
  (define public (ssh-private-public p))
  (define flags (car sk)) (define handle (cadr sk))
  (define rp (bytes->string/utf-8 (ssh-public-application public) #\?))
  (define verify? (bitwise-bit-set? flags 2))
  (define (sign algorithm data)
    (define hash-of-data ((ssh-crypto-digest c) 'sha256 data))
    (define base (hash 1 rp 2 hash-of-data 3 (list (hash "id" handle "type" "public-key"))))
    (define l (devices))
    (when (null? l) (fail 'no-device "no device is plugged in"))
    (define (ask s token) (call s 2 (with-token c (hash-set base 5 (hash "up" (bitwise-bit-set? flags 0))) token hash-of-data 6 7)))
    (define (ask-with-pin s d) (ask s (get-token c s d get-pin PERMIT-SIGN rp refused)))
    (define-syntax-rule (unless-absent e other)
      (with-handlers ([(code? '(no-credentials invalid-credential)) (lambda (x) other)]) e))
    ;; first without a touch: whether the key is there
    (define (try s d)
      (cond
        [(not (unless-absent (call s 2 (hash-set base 5 (hash "up" #f))) #f)) 'elsewhere]
        [else
         (with-handlers ([exn:fail:fido? (lambda (e) (cons 'failed e))])
           (if verify?
               (ask-with-pin s d)
               (with-handlers ([(code? '(pin-required)) (lambda (e) (ask-with-pin s d))]) (ask s #f))))]))
    ;; A key that needs the PIN may be hidden (credProtect 3): such a device says that it has it only to who has the PIN.
    ;; A PIN must not go to a device that it is not for, since that uses up one of the few tries. So with several devices
    ;; that it could be, the user shows by a touch which one it is.
    (define (try-hidden problems)
      (define with-pin
        (for/list ([d l] #:when (with-handlers ([exn:fail:fido? (lambda (e) #f)]) (call-with-session c d on-touch touch-time (lambda (s) (and (option s "clientPin") (protects? s)))))) d))
      (cond
        [(null? with-pin) problems]
        [else
         (define d (if (null? (cdr with-pin)) (car with-pin) (touched-device c with-pin on-touch touch-time)))
         (unless-absent (call-with-session c d on-touch touch-time (lambda (s) (ask-with-pin s d))) problems)]))
    ;; -> hash, or errors of devices that could not be asked, newest first
    (define (search)
      (let loop ([l l] [problems '()])
        (cond
          [(null? l) problems]
          [else
           (define r (with-handlers ([exn:fail:fido? values]) (call-with-session c (car l) on-touch touch-time (lambda (s) (try s (car l))))))
           (cond
             [(hash? r) r]
             [(pair? r) (raise (cdr r))]
             [(exn? r) (loop (cdr l) (cons r problems))]
             [else (loop (cdr l) problems)])])))
    (define r (let ([r (search)]) (if (and verify? (list? r)) (try-hidden r) r)))
    (cond [(hash? r) (encode r algorithm)]
          [(null? r) (fail 'no-key "no device that is plugged in has this key")]
          [else (raise (last r))]))
  (define (encode r algorithm)
    (define data (hash-ref r 2 #f)) (define signature (hash-ref r 3 #f))
    (unless (and (bytes? data) (bytes? signature) (>= (bytes-length data) 37)) (fail 'transport "the device's answer is malformed"))
    (define raw
      (case (ssh-public-type public)
        [("sk-ssh-ed25519@openssh.com") (and (= 64 (bytes-length signature)) signature)]
        [("sk-ecdsa-sha2-nistp384@openssh.com") (der->ecdsa-blob signature 48)]
        [else (der->ecdsa-blob signature)]))
    (unless raw (fail 'transport "the device's signature is malformed"))
    ;; the plain name, also with a certificate
    (bytes-append (sstring (ssh-public-type public)) (sstring raw) (subbytes data 32 37)))
  (ssh-signer (or cert public) sign (ssh-private-comment p)))

;; ================================ making keys

;; type: 'ed25519, 'p256 or 'p384 (few devices make a P-384 key); application: "ssh:" or "ssh:something"; user: name that the device shows for a resident key
;; resident?: keep the key's handle in the device; it can then be read back with resident-keys
;; touch?, verify?: whether signing needs a touch, and the PIN
;; -> ssh-private, whose file is useless without the device
(define (make-security-key c device #:type [type 'ed25519] #:application [application "ssh:"] #:user [user "ssh"] #:resident? [resident? #f]
                           #:touch? [touch? #t] #:verify? [verify? #f] #:pin [get-pin (lambda (name) #f)] #:on-touch [on-touch void]
                           #:touch-time [touch-time 60] #:comment [comment ""])
  (define who 'make-security-key)
  (unless (regexp-match? #rx"^ssh:" application) (raise-arguments-error who "the application must start with \"ssh:\"" "application" application))
  (define challenge ((ssh-crypto-random-bytes c) 32))
  (define algorithm (case type [(ed25519) -8] [(p256) -7] [(p384) -35] [else (raise-argument-error who "(or/c 'ed25519 'p256 'p384)" type)]))
  (call-with-session
   c device on-touch touch-time
   (lambda (s)
     ;; without it, whoever has the device and the file could sign without the PIN, or find a resident key
     (when (and (or verify? resident?) (not (protects? s)))
       (fail 'unsupported "the device cannot protect keys that need the PIN or that it keeps"))
     (define base
       (let* ([h (hash 1 challenge 2 (hash "id" application) 3 (hash "id" (if resident? ((ssh-crypto-random-bytes c) 32) (make-bytes 32 0)) "name" user "displayName" user)
                       4 (list (hash "alg" algorithm "type" "public-key")))]
              [h (if resident? (hash-set h 7 (hash "rk" #t)) h)])
         ;; 3: the device itself refuses to sign without the PIN; 2: it does not tell that it has the key
         (cond [verify? (hash-set h 6 (hash "credProtect" 3))] [resident? (hash-set h 6 (hash "credProtect" 2))] [else h])))
     (define (ask token) (call s 1 (with-token c base token challenge 8 9)))
     (define r
       (if (or verify? resident?)
           (ask (get-token c s device get-pin PERMIT-MAKE application))
           (with-handlers ([(lambda (e) (and (exn:fail:fido? e) (memq (exn:fail:fido-code e) '(pin-required))))
                            (lambda (e) (ask (get-token c s device get-pin PERMIT-MAKE application)))])
             (ask #f))))
     (define data (hash-ref r 2 #f))
     (define-values (rp-hash flags counter cred) (if (bytes? data) (with-handlers ([exn:fail:cbor? (lambda (e) (values #f #f #f #f))]) (auth-data data)) (values #f #f #f #f)))
     (unless (and cred (equal? rp-hash ((ssh-crypto-digest c) 'sha256 (string->bytes/utf-8 application)))
                  (equal? (credential-type cred) (case type
                                                   [(ed25519) "sk-ssh-ed25519@openssh.com"]
                                                   [(p256) "sk-ecdsa-sha2-nistp256@openssh.com"]
                                                   [else "sk-ecdsa-sha2-nistp384@openssh.com"])))
       (fail 'transport "the device's answer is malformed"))
     (credential->private cred application (bitwise-ior (if touch? 1 0) (if verify? 4 0) (if resident? #x20 0)) comment))))

(define (credential->private cred application flags comment)
  (define type (credential-type cred))
  (define curve (cond [(regexp-match? #rx"nistp256" type) (sstring "nistp256")] [(regexp-match? #rx"nistp384" type) (sstring "nistp384")] [else #""]))
  (define blob (bytes-append (sstring type) curve (sstring (cadr (credential-key cred))) (sstring application)))
  (ssh-private (parse-public-blob blob) #f (list flags (credential-id cred)) comment))

;; The SSH keys that the device keeps -> list of ssh-private. Always needs the PIN.
(define (resident-keys c device #:pin get-pin)
  (call-with-session
   c device void ANSWER-TIME
   (lambda (s)
     (define command (cond [(option s "credMgmt") 10] [(option s "credentialMgmtPreview") #x41] [else (fail 'unsupported "the device cannot list its keys")]))
     (define token (get-token c s device get-pin PERMIT-MANAGE #f))
     ;; first: sub-command of the first question, the next one asks for the others; total: where the first answer has their number
     (define (enumerate first parameters total)
       (define message (bytes-append (bytes first) (if parameters (cbor-encode parameters) #"")))
       (define r
         (with-handlers ([(lambda (e) (and (exn:fail:fido? e) (eq? 'no-credentials (exn:fail:fido-code e)))) (lambda (e) #f)])
           (call s command (with-token c (if parameters (hash 1 first 2 parameters) (hash 1 first)) token message 4 3))))
       (define n (if r (hash-ref r total 0) 0))
       (unless (and (exact-integer? n) (<= 0 n 1000)) (fail 'transport "the device's answer is malformed"))
       (if (zero? n) '() (cons r (for/list ([i (sub1 n)]) (call s command (hash 1 (add1 first)))))))
     (for*/list ([rp (enumerate 2 #f 5)]
                 [id (in-value (let ([h (hash-ref rp 3 #f)]) (and (hash? h) (hash-ref h "id" #f))))]
                 #:when (and (string? id) (regexp-match? #rx"^ssh:" id) (bytes? (hash-ref rp 4 #f)))
                 [r (enumerate 4 (hash 1 (hash-ref rp 4)) 9)]
                 [cred (in-value (let ([d (hash-ref r 7 #f)]) (and (hash? d) (bytes? (hash-ref d "id" #f)) (cose->credential (hash-ref d "id") (hash-ref r 8 #f)))))]
                 #:when cred)
       (define name (let ([u (hash-ref r 6 #f)]) (or (and (hash? u) (let ([n (hash-ref u "name" #f)]) (and (string? n) n))) "")))
       ;; protection 3 means that it was made to need the PIN
       (credential->private cred id (bitwise-ior #x21 (if (eqv? 3 (hash-ref r 10 #f)) 4 0)) name)))))
