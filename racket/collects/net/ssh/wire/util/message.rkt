#lang racket/base
;; The SSH messages: for each, a structure, its number, and an encoder and decoder derived from one
;; table of field types. Numbers 30–49 and 60–79 mean different things in different states, so there
;; is no single decoder by number: the caller, who knows the state, picks decode-msg:NAME.

(require (for-syntax racket/base racket/syntax)
         "codec.rkt"
         "error.rkt")

(provide encode-message
         encode-channel-data
         message-number)

(define-values (prop:encoder has-encoder? encoder-of) (make-struct-type-property 'ssh-message))

;; the message as a packet payload
(define (encode-message m) ((encoder-of m) m))
(define (message-number payload)
  (if (zero? (bytes-length payload)) (ssh-fail DISCONNECT-PROTOCOL-ERROR "empty packet") (bytes-ref payload 0)))

(define-syntax-rule (write-field type v) (write-type type v))
(define-syntax write-type
  (syntax-rules (raw bool u32 u64 string text mpint mpint-bytes names rest)
    [(_ (raw n) v) v] [(_ bool v) (bool v)] [(_ u32 v) (u32 v)] [(_ u64 v) (u64 v)] [(_ string v) (sstring v)]
    [(_ text v) (sstring v)] [(_ mpint-bytes v) (mpint-bytes v)] [(_ names v) (name-list v)] [(_ rest v) v]))
(define-syntax read-type
  (syntax-rules (raw bool u32 u64 string text mpint-bytes names rest)
    [(_ (raw n) r) (rd-raw r n)] [(_ bool r) (rd-bool r)] [(_ u32 r) (rd-u32 r)] [(_ u64 r) (rd-u64 r)]
    [(_ string r) (rd-string r)] [(_ text r) (rd-text r)] [(_ mpint-bytes r) (rd-mpint-bytes r)]
    [(_ names r) (rd-names r)] [(_ rest r) (rd-rest r)]))

(define-syntax (define-message stx)
  (syntax-case stx ()
    [(_ name number (field type) ...)
     (with-syntax ([msg (format-id #'name "msg:~a" #'name)]
                   [decode (format-id #'name "decode-msg:~a" #'name)]
                   [NUM (format-id #'name "MSG-~a" (string-upcase (symbol->string (syntax-e #'name))))]
                   [(tmp ...) (generate-temporaries #'(field ...))]
                   [(acc ...) (map (lambda (f) (format-id #'name "msg:~a-~a" #'name f)) (syntax->list #'(field ...)))])
       #'(begin
           (provide (struct-out msg) decode NUM)
           (define NUM number)
           (struct msg (field ...) #:transparent
             #:property prop:encoder (lambda (m) (bytes-append (u8 number) (write-field type (acc m)) ...)))
           (define (decode payload)
             (define r (make-reader payload))
             (unless (eqv? (rd-u8 r) number)
               (ssh-fail DISCONNECT-PROTOCOL-ERROR "unexpected message ~a, expected ~a (~a)"
                         (message-number payload) number 'name))
             (define tmp (read-type type r)) ...
             (rd-end r)
             (msg tmp ...))))]))

;; ---- transport (RFC 4253 §11, §7; RFC 8308)
(define-message disconnect 1 (code u32) (description string) (language string))
(define-message ignore 2 (data rest))
(define-message unimplemented 3 (sequence u32))
(define-message debug 4 (display? bool) (text string) (language string))
(define-message service-request 5 (name text))
(define-message service-accept 6 (name text))
(define-message ext-info 7 (count u32) (data rest))
(define-message kexinit 20
  (cookie (raw 16)) (kex names) (host-key names) (cipher-c2s names) (cipher-s2c names) (mac-c2s names) (mac-s2c names)
  (compression-c2s names) (compression-s2c names) (language-c2s names) (language-s2c names)
  (guess-follows? bool) (reserved u32))
(define-message newkeys 21)
;; ECDH and KEM exchanges (RFC 5656 §4, RFC 8731); the public values are strings
(define-message kex-ecdh-init 30 (public string))
(define-message kex-ecdh-reply 31 (host-key string) (public string) (signature string))
;; finite-field DH (RFC 4253 §8); the public values are mpints
(define-message kex-dh-init 30 (public mpint-bytes))
(define-message kex-dh-reply 31 (host-key string) (public mpint-bytes) (signature string))
;; the group exchange (RFC 4419): a size is asked for, a group comes back, and the exchange then runs
;; as finite-field DH over it. 30 is the superseded one-number request, which this library only reads.
(define-message kex-dh-gex-request-old 30 (preferred u32))
(define-message kex-dh-gex-group 31 (prime mpint-bytes) (generator mpint-bytes))
(define-message kex-dh-gex-init 32 (public mpint-bytes))
(define-message kex-dh-gex-reply 33 (host-key string) (public mpint-bytes) (signature string))
(define-message kex-dh-gex-request 34 (min u32) (preferred u32) (max u32))

;; ---- authentication (RFC 4252, 4256, 4462)
(define-message userauth-request 50 (user text) (service text) (method text) (data rest))
(define-message userauth-failure 51 (methods names) (partial? bool))
(define-message userauth-success 52)
(define-message userauth-banner 53 (text string) (language string))
(define-message userauth-pk-ok 60 (algorithm text) (key string))
(define-message userauth-passwd-changereq 60 (prompt string) (language string))
(define-message userauth-info-request 60 (name string) (instruction string) (language string) (count u32) (data rest))
(define-message userauth-info-response 61 (count u32) (data rest))
(define-message userauth-gssapi-response 60 (mechanism string))
(define-message userauth-gssapi-token 61 (token string))
(define-message userauth-gssapi-complete 63)
(define-message userauth-gssapi-error 64 (major u32) (minor u32) (text string) (language string))
(define-message userauth-gssapi-errtok 65 (token string))
(define-message userauth-gssapi-mic 66 (mic string))

;; ---- connection (RFC 4254)
(define-message global-request 80 (name text) (reply? bool) (data rest))
(define-message request-success 81 (data rest))
(define-message request-failure 82)
(define-message channel-open 90 (type text) (sender u32) (window u32) (max-packet u32) (data rest))
(define-message channel-open-confirmation 91 (recipient u32) (sender u32) (window u32) (max-packet u32) (data rest))
(define-message channel-open-failure 92 (recipient u32) (code u32) (description string) (language string))
(define-message channel-window-adjust 93 (recipient u32) (count u32))
(define-message channel-data 94 (recipient u32) (data string))
(define-message channel-extended-data 95 (recipient u32) (code u32) (data string))
(define-message channel-eof 96 (recipient u32))
(define-message channel-close 97 (recipient u32))
(define-message channel-request 98 (recipient u32) (name text) (reply? bool) (data rest))
(define-message channel-success 99 (recipient u32))
(define-message channel-failure 100 (recipient u32))

;; The one message bulk transfer sends, built in a single buffer. Going through the derived encoder
;; copies the data three times -- the slice the caller cuts from its read buffer, the join sstring
;; makes of the length and the data, and the join around the whole message -- and none of the three is
;; needed, since the size is known before anything is written. code: #f for CHANNEL_DATA, or the kind
;; of extended data (1 for standard error).
(define (encode-channel-data recipient bs start end code)
  (define n (- end start))
  (define head (if code 13 9))
  (define out (make-bytes (+ head n)))
  (bytes-set! out 0 (if code MSG-CHANNEL-EXTENDED-DATA MSG-CHANNEL-DATA))
  (integer->integer-bytes recipient 4 #f #t out 1)
  (when code (integer->integer-bytes code 4 #f #t out 5))
  (integer->integer-bytes n 4 #f #t out (- head 4))
  (bytes-copy! out head bs start end)
  out)
