#lang racket/base
;; Kerberos 5 messages (RFC 4120 §5) as far as a client with a ticket and a service need them.

(require racket/string
         "der.rkt"
         "enctype.rkt")

(provide (struct-out principal)
         principal->string
         principal->text
         same-principal?
         (struct-out ticket)
         parse-ticket
         (struct-out ticket-content)
         parse-ticket-content
         ;; to the KDC
         make-tgs-request
         parse-kdc-reply
         (struct-out kdc-reply)
         ;; to the service
         make-authenticator
         (struct-out authenticator)
         parse-authenticator
         make-ap-request
         (struct-out ap-request)
         parse-ap-request
         make-ap-reply
         parse-ap-reply
         krb-error?
         raise-krb-error)

;; realm: string; type: number; names: list of strings. Each character is one byte
(struct principal (realm type names) #:transparent)
;; with "/", "@" and "\" inside of names quoted, so that no two principals look the same
;; the same as text. Names are bytes, kept here as Latin-1; names that are not UTF-8 have no text, since two different
;; ones must never look the same
(define (principal->text p)
  (define b (string->bytes/latin-1 (principal->string p)))
  (unless (bytes-utf-8-length b #f) (krb5-fail 'name "the client's name is not in UTF-8"))
  (bytes->string/utf-8 b))
(define (principal->string p)
  (define (quoted s) (regexp-replace* #rx"[/@\\\\]" s "\\\\&"))
  (string-append (string-join (map quoted (principal-names p)) "/") "@" (quoted (principal-realm p))))
(define (same-principal? a b) (and (equal? (principal-names a) (principal-names b)) (equal? (principal-realm a) (principal-realm b))))

(define (encode-name p) (der-seq (der-field 0 (der-int (principal-type p))) (der-field 1 (apply der-seq (map der-string (principal-names p))))))
(define (name-reader realm) (lambda (bs) (define h (der-fields bs)) (principal realm (field h 0 ->int) (map ->string (field h 1 der-items)))))
(define (encode-key k) (der-seq (der-field 0 (der-int (krb5-key-type k))) (der-field 1 (der-octets (krb5-key-value k)))))
(define (->key bs) (define h (der-fields bs)) (krb5-key (field h 0 ->int) (field h 1 ->octets)))
(define (encode-encrypted type cipher) (der-seq (der-field 0 (der-int type)) (der-field 2 (der-octets cipher))))
;; -> (list type kvno-or-#f cipher)
(define (->encrypted bs) (define h (der-fields bs)) (list (field h 0 ->int) (field h 1 ->int #f) (field h 2 ->octets)))
(define (check-version h type) (unless (and (= 5 (field h 0 ->int)) (= type (field h 1 ->int))) (malformed)))

;; der: the ticket as it came; service: principal; type, version, cipher: of the encrypted part
(struct ticket (der service type version cipher))
(define (parse-ticket bs)
  (define h (der-fields (der-expect #x61 bs)))
  (unless (= 5 (field h 0 ->int)) (malformed))
  (define e (field h 3 ->encrypted))
  (ticket bs (field h 2 (name-reader (field h 1 ->string))) (car e) (cadr e) (caddr e)))
;; times: seconds since 1970; flags: 32 bits, the first one highest
(struct ticket-content (flags key client start end))
(define (parse-ticket-content bs)
  (define h (der-fields (der-expect #x63 bs)))
  (ticket-content (field h 0 ->flags) (field h 1 ->key) (field h 3 (name-reader (field h 2 ->string)))
                  (field h 6 ->time (lambda () (field h 5 ->time))) (field h 7 ->time)))

;; ================================ KDC

(define CANONICALIZE #x00010000)
;; For a service ticket, with a ticket-granting ticket and its session key.
;; encrypt: usage bytes -> bytes and checksum: usage bytes -> bytes, both with the session key
(define (make-tgs-request #:ticket tgt #:key-type key-type #:client client #:service service #:nonce nonce #:seconds seconds #:microseconds usec
                          #:encrypt encrypt #:checksum checksum)
  (define body
    (der-seq (der-field 0 (der-flags CANONICALIZE)) (der-field 2 (der-string (principal-realm service))) (der-field 3 (encode-name service))
             ;; as long as possible
             (der-field 5 (der-time 0)) (der-field 7 (der-int nonce)) (der-field 8 (apply der-seq (map der-int ENCTYPES)))))
  (define auth (make-authenticator client #:seconds seconds #:microseconds usec #:checksum (cons (checksum-type key-type) (checksum 6 body))))
  (define ap (make-ap-request tgt key-type (encrypt 7 auth) #:mutual? #f))
  (der-app 12 (der-seq (der-field 1 (der-int 5)) (der-field 2 (der-int 12))
                       (der-field 3 (der-seq (der-seq (der-field 1 (der-int 1)) (der-field 2 (der-octets ap)))))
                       (der-field 4 body))))

(struct kdc-reply (client ticket key service end))
;; decrypt: type usage cipher -> bytes
(define (parse-kdc-reply bs nonce decrypt)
  (when (krb-error? bs) (raise-krb-error bs "the KDC refused"))
  (define h (der-fields (der-expect #x6D bs)))
  (check-version h 13)
  (define e (field h 6 ->encrypted))
  (define plain (decrypt (car e) 8 (caddr e)))
  (define-values (tag content end) (der-split plain))
  ;; some KDCs use the number of the other reply
  (unless (memv tag '(#x79 #x7A)) (malformed))
  (define r (der-fields content))
  (unless (= nonce (field r 2 ->int)) (krb5-fail 'nonce "the KDC answered another request"))
  (define t (field h 5 parse-ticket))
  (define service (field r 10 (name-reader (field r 9 ->string))))
  (unless (same-principal? service (ticket-service t)) (krb5-fail 'service "the KDC's answer names two services"))
  (kdc-reply (field h 4 (name-reader (field h 3 ->string))) t (field r 0 ->key) service (field r 7 ->time)))

;; ================================ service

;; checksum: (cons type bytes); subkey: krb5-key or #f; sequence: number or #f
(struct authenticator (client checksum seconds microseconds subkey sequence))
(define (make-authenticator client #:seconds seconds #:microseconds usec #:checksum checksum #:subkey [subkey #f] #:sequence [sequence #f])
  (der-app 2 (der-seq (der-field 0 (der-int 5)) (der-field 1 (der-string (principal-realm client))) (der-field 2 (encode-name client))
                      (der-field 3 (der-seq (der-field 0 (der-int (car checksum))) (der-field 1 (der-octets (cdr checksum)))))
                      (der-field 4 (der-int usec)) (der-field 5 (der-time seconds))
                      (if subkey (der-field 6 (encode-key subkey)) #"") (if sequence (der-field 7 (der-int sequence)) #""))))
(define (parse-authenticator bs)
  (define h (der-fields (der-expect #x62 bs)))
  (unless (= 5 (field h 0 ->int)) (malformed))
  (authenticator (field h 2 (name-reader (field h 1 ->string)))
                 (field h 3 (lambda (bs) (define c (der-fields bs)) (cons (field c 0 ->int) (field c 1 ->octets))) #f)
                 (field h 5 ->time) (field h 4 ->int) (field h 6 ->key #f) (field h 7 ->int #f)))

(define MUTUAL #x20000000)
(define (make-ap-request t key-type cipher #:mutual? mutual?)
  (der-app 14 (der-seq (der-field 0 (der-int 5)) (der-field 1 (der-int 14)) (der-field 2 (der-flags (if mutual? MUTUAL 0)))
                       (der-field 3 (ticket-der t)) (der-field 4 (encode-encrypted key-type cipher)))))
(struct ap-request (mutual? ticket type cipher))
(define (parse-ap-request bs)
  (define h (der-fields (der-expect #x6E bs)))
  (check-version h 14)
  (define e (field h 4 ->encrypted))
  (ap-request (not (zero? (bitwise-and MUTUAL (field h 2 ->flags)))) (field h 3 parse-ticket) (car e) (caddr e)))

;; encrypt: usage bytes -> bytes, with the session key
(define (make-ap-reply key-type encrypt seconds usec subkey sequence)
  (define plain (der-app 27 (der-seq (der-field 0 (der-time seconds)) (der-field 1 (der-int usec)) (if subkey (der-field 2 (encode-key subkey)) #"") (der-field 3 (der-int sequence)))))
  (der-app 15 (der-seq (der-field 0 (der-int 5)) (der-field 1 (der-int 15)) (der-field 2 (encode-encrypted key-type (encrypt 12 plain))))))
;; -> (values seconds microseconds subkey-or-#f sequence-or-#f)
(define (parse-ap-reply bs decrypt)
  (define h (der-fields (der-expect #x6F bs)))
  (check-version h 15)
  (define e (field h 2 ->encrypted))
  (define r (der-fields (der-expect #x7B (decrypt (car e) 12 (caddr e)))))
  (values (field r 0 ->time) (field r 1 ->int) (field r 2 ->key #f) (field r 3 ->int #f)))

(define (krb-error? bs) (and (positive? (bytes-length bs)) (= #x7E (bytes-ref bs 0))))
(define (raise-krb-error bs who)
  (define h (der-fields (der-expect #x7E bs)))
  (define code (field h 6 ->int))
  (define text (field h 11 ->string #f))
  (define meaning
    (case code [(6) "the client is not known"] [(7) "the service is not known"] [(32) "the ticket has expired"] [(33) "the ticket is not valid yet"] [(37) "the clocks differ too much"]
      [(41) "the message was modified"] [(14) "no common encryption type"] [(12) "policy forbids it"] [else (format "error ~a" code)]))
  (krb5-fail code "~a: ~a~a" who meaning (if (and text (not (equal? text ""))) (format " (~a)" text) "")))
