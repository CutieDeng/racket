#lang racket/base
;; Private keys in OpenSSH's own format (PROTOCOL.key), encrypted or not. The PEM formats are read by
;; key/component/file.rkt.

(require racket/string
         (only-in net/base64 base64-decode)
         "composite.rkt"
         "public.rkt"
         "signer.rkt"
         "../../crypto/util/interface.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt")

(provide openssh-private-key?
         openssh-key-encrypted?
         openssh-key-public
         parse-openssh-private-key
         encode-openssh-private-key
         generate-private-key
         (struct-out exn:fail:ssh:passphrase))

;; the passphrase is missing or wrong
(struct exn:fail:ssh:passphrase exn:fail (missing?))

(define begin-line #rx#"-----BEGIN OPENSSH PRIVATE KEY-----")
(define MAGIC #"openssh-key-v1\0")
(define (openssh-private-key? bs) (regexp-match? begin-line bs))
(define (fail fmt . args) (raise (exn:fail (string-append "ssh private key: " (apply format fmt args)) (current-continuation-marks))))

;; -> (values cipher kdf kdf-options public-blob encrypted tag-and-rest)
(define (outer bs)
  (define m (regexp-match #rx#"-----BEGIN OPENSSH PRIVATE KEY-----([A-Za-z0-9+/=\r\n]*)-----END OPENSSH PRIVATE KEY-----" bs))
  (unless m (fail "not an OpenSSH private key"))
  (define data (base64-decode (cadr m)))
  (unless (and (> (bytes-length data) (bytes-length MAGIC)) (equal? MAGIC (subbytes data 0 (bytes-length MAGIC)))) (fail "unknown format"))
  (define r (make-reader data (bytes-length MAGIC)))
  (with-handlers ([exn:fail:ssh? (lambda (e) (fail "damaged"))])
    (define cipher (rd-text r)) (define kdf (rd-text r)) (define options (rd-string r))
    (unless (= 1 (rd-u32 r)) (fail "expected one key in the file"))
    (define public (rd-string r)) (define body (rd-string r))
    (values cipher kdf options public body (rd-rest r))))

(define (openssh-key-encrypted? bs)
  (define-values (cipher kdf options public body rest) (outer bs))
  (not (equal? cipher "none")))
;; the public key is readable without the passphrase
(define (openssh-key-public bs)
  (define-values (cipher kdf options public body rest) (outer bs))
  (parse-public-blob public))

;; cipher -> (values key-length iv-length block)
(define (cipher-sizes name)
  (case name
    [("aes256-ctr") (values 32 16 16)] [("aes192-ctr") (values 24 16 16)] [("aes128-ctr") (values 16 16 16)]
    [("aes256-gcm@openssh.com") (values 32 12 16)] [("aes128-gcm@openssh.com") (values 16 12 16)]
    [("none") (values 0 0 8)]
    [else (fail "unsupported cipher ~a" name)]))

;; passphrase: bytes or #f. max-rounds: a file that asks for more bcrypt rounds is refused, since each
;; costs time -> ssh-private
(define (parse-openssh-private-key crypto bs passphrase #:max-rounds [max-rounds 1024])
  (define-values (cipher kdf options public-blob body rest) (outer bs))
  (define-values (key-length iv-length block) (cipher-sizes cipher))
  (define (wrong) (raise (exn:fail:ssh:passphrase "ssh private key: wrong passphrase" (current-continuation-marks) #f)))
  (define plain
    (cond
      [(equal? cipher "none")
       (unless (equal? kdf "none") (fail "unsupported key derivation ~a" kdf))
       body]
      [else
       (unless (equal? kdf "bcrypt") (fail "unsupported key derivation ~a" kdf))
       (unless (and passphrase (positive? (bytes-length passphrase)))
         (raise (exn:fail:ssh:passphrase "ssh private key: it is encrypted and needs a passphrase" (current-continuation-marks) #t)))
       (define-values (salt rounds)
         (with-handlers ([exn:fail:ssh? (lambda (e) (fail "damaged"))])
           (define r (make-reader options))
           (define s (rd-string r)) (define n (rd-u32 r)) (rd-end r) (values s n)))
       (unless (<= 1 rounds max-rounds) (fail "~a bcrypt rounds, more than the limit of ~a" rounds max-rounds))
       (unless (<= 1 (bytes-length salt) 1024) (fail "damaged"))
       (define k ((ssh-crypto-bcrypt-pbkdf crypto) passphrase salt rounds (+ key-length iv-length)))
       (define key (subbytes k 0 key-length)) (define iv (subbytes k key-length))
       (if (= iv-length 12)
           (let ([all (bytes-append body rest)])
             (or ((ssh-crypto-gcm-open crypto) key iv #"" all 0 (bytes-length all)) (wrong)))
           ((ssh-crypto-ctr-xor crypto) key iv body 0 (bytes-length body)))]))
  (unless (zero? (modulo (bytes-length plain) block)) (fail "damaged"))
  (define r (make-reader plain))
  (define encrypted? (not (equal? cipher "none")))
  ;; a wrong key shows first in the two check numbers
  (unless (and (>= (bytes-length plain) 8) (= (rd-u32 r) (rd-u32 r))) (if encrypted? (wrong) (fail "damaged")))
  (with-handlers ([exn:fail:ssh? (lambda (e) (fail "damaged"))])
    (define public (parse-public-blob public-blob))
    (define type (rd-text r))
    (define-values (key sk) (read-private r type public))
    (define comment (rd-string r))
    (for ([b (in-bytes (rd-rest r))] [i (in-naturals 1)]) (unless (= b (bitwise-and i 255)) (fail "damaged")))
    ;; the public half in the file must be that of the private key
    (define own (and key (crypto-key->public ((ssh-crypto-public-key crypto) key))))
    (unless (and (equal? type (ssh-public-type public)) (not (ssh-public-cert public))
                 (or (not own) (equal? (ssh-public-blob own) public-blob)))
      (fail "the public and private halves do not match"))
    (ssh-private public key sk (bytes->string/utf-8 comment #\uFFFD))))

;; The private section repeats the public key; every copy must be the same as in `public`.
;; -> (values key-for-ssh-crypto (list flags handle)), one of them #f
(define (read-private r type public)
  (unless (equal? type (ssh-public-type public)) (fail "the public and private halves do not match"))
  (define (same! bs expected) (unless (equal? bs expected) (fail "the public and private halves do not match")))
  (define (point) (cadr (ssh-public-key public)))
  (case type
    [("ssh-ed25519")
     (same! (rd-string r) (point))
     (define k (rd-string r))
     (unless (= 64 (bytes-length k)) (fail "damaged"))
     (same! (subbytes k 32) (point))
     (values (cons 'ed25519 (subbytes k 0 32)) #f)]
    [("ecdsa-sha2-nistp256" "ecdsa-sha2-nistp384" "ecdsa-sha2-nistp521")
     (same! (rd-string r) (string->bytes/latin-1 (substring type 11))) (same! (rd-string r) (point))
     (define-values (name n) (case type [("ecdsa-sha2-nistp256") (values 'p256 32)] [("ecdsa-sha2-nistp384") (values 'p384 48)] [else (values 'p521 66)]))
     (values (cons name (or (left-pad (rd-mpint-bytes r) n) (fail "damaged"))) #f)]
    [("ssh-rsa")
     (define n (rd-mpint r)) (define e (rd-mpint r)) (define d (rd-mpint r)) (define iqmp (rd-mpint r)) (define p (rd-mpint r)) (define q (rd-mpint r))
     (unless (and (> p 1) (> q 1) (= n (* p q))) (fail "damaged"))
     (values (cons 'rsa (der-sequence (map der-integer (list 0 n e d p q (modulo d (sub1 p)) (modulo d (sub1 q)) iqmp)))) #f)]
    [("sk-ssh-ed25519@openssh.com" "sk-ecdsa-sha2-nistp256@openssh.com" "sk-ecdsa-sha2-nistp384@openssh.com")
     (when (string-prefix? type "sk-ecdsa-")
       (same! (rd-string r) (if (string-prefix? type "sk-ecdsa-sha2-nistp256") #"nistp256" #"nistp384")))
     (same! (rd-string r) (point)) (same! (rd-string r) (ssh-public-application public))
     (define flags (rd-u8 r)) (define handle (rd-string r)) (rd-string r)
     (values #f (list flags handle))]
    [("ssh-mldsa44-ed25519" "ssh-mldsa87-p384")
     (define t (hash-ref composite-types type))
     (same! (rd-string r) (composite-public->wire t (point)))
     (values (cons t (or (wire->composite-private t (rd-string r)) (fail "damaged"))) #f)]
    [else (fail "unsupported key type ~a" type)]))

;; type: 'ed25519, 'p256, 'p384, 'p521, 'mldsa44-ed25519 or 'mldsa87-p384 -> ssh-private
(define (generate-private-key crypto type comment)
  (define key
    (cons type
          (let ([random (ssh-crypto-random-bytes crypto)] [scalar (lambda (curve) (let-values ([(priv pub) ((ssh-crypto-kex-generate crypto) curve)]) priv))])
            (case type
              [(ed25519) (random 32)]
              [(mldsa44-ed25519) (random 64)]
              [(mldsa87-p384) (bytes-append (random 32) (scalar 'p384))]
              [else (scalar type)]))))
  (ssh-private (crypto-key->public ((ssh-crypto-public-key crypto) key)) key #f comment))

;; -> the file's bytes. passphrase: bytes, or #f to leave the key unencrypted; RSA keys cannot be written
(define (encode-openssh-private-key crypto p passphrase #:rounds [rounds 24])
  (define public (ssh-private-public p)) (define type (ssh-public-type public))
  (define point (cadr (ssh-public-key public)))
  (define key (ssh-private-key p)) (define sk (ssh-private-sk p))
  (when (equal? type "ssh-rsa") (raise-arguments-error 'encode-openssh-private-key "RSA keys are not supported" "comment" (ssh-private-comment p)))
  (define curve (if (regexp-match? #rx"nistp" type) (sstring (car (regexp-match #rx"nistp[0-9]+" type))) #""))
  (define hybrid (hash-ref composite-types type #f))
  (define fields
    (bytes-append (sstring type) curve (sstring (if hybrid (composite-public->wire hybrid point) point))
                  (cond [sk (bytes-append (sstring (ssh-public-application public)) (u8 (car sk)) (sstring (cadr sk)) (sstring #""))]
                        [(eq? 'ed25519 (car key)) (sstring (bytes-append (cdr key) point))]
                        [hybrid (sstring (composite-private->wire hybrid (cdr key)))]
                        [else (mpint-bytes (cdr key))])
                  (sstring (ssh-private-comment p))))
  (define check ((ssh-crypto-random-bytes crypto) 4))
  (define block (if passphrase 16 8))
  (define n (+ 8 (bytes-length fields)))
  (define plain (bytes-append check check fields (apply bytes (for/list ([i (modulo (- n) block)]) (add1 i)))))
  (define salt ((ssh-crypto-random-bytes crypto) 16))
  (define body
    (if passphrase
        (let ([k ((ssh-crypto-bcrypt-pbkdf crypto) passphrase salt rounds 48)]) ((ssh-crypto-ctr-xor crypto) (subbytes k 0 32) (subbytes k 32) plain 0 (bytes-length plain)))
        plain))
  (define all
    (bytes-append MAGIC (sstring (if passphrase "aes256-ctr" "none")) (sstring (if passphrase "bcrypt" "none")) (sstring (if passphrase (bytes-append (sstring salt) (u32 rounds)) #""))
                  (u32 1) (sstring (ssh-public-blob public)) (sstring body)))
  (define text (string->bytes/latin-1 (base64 all #:pad? #t)))
  (apply bytes-append #"-----BEGIN OPENSSH PRIVATE KEY-----\n"
         (append (for/list ([i (in-range 0 (bytes-length text) 70)]) (bytes-append (subbytes text i (min (bytes-length text) (+ i 70))) #"\n"))
                 (list #"-----END OPENSSH PRIVATE KEY-----\n"))))

(define (der-length n)
  (if (< n 128) (bytes n) (let ([b (nat->bytes n)]) (bytes-append (bytes (+ 128 (bytes-length b))) b))))
(define (der-integer n)
  (define b (let ([b (nat->bytes n)]) (cond [(zero? (bytes-length b)) #"\0"] [(>= (bytes-ref b 0) 128) (bytes-append #"\0" b)] [else b])))
  (bytes-append #"\2" (der-length (bytes-length b)) b))
(define (der-sequence parts)
  (define b (apply bytes-append parts))
  (bytes-append #"\60" (der-length (bytes-length b)) b))
