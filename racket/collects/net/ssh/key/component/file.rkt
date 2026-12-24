#lang racket/base
;; Keys and known_hosts in files.

(require racket/file
         racket/path
         (only-in openssl/private/rktcrypto-x509 pem->private-key)
         "../util/public.rkt"
         "../util/private.rkt"
         "../util/signer.rkt"
         "../util/known-hosts.rkt"
         "../../crypto/util/interface.rkt")

(provide read-private-key
         read-private-key-file
         read-public-key-file
         read-key-signer
         key-file-signer
         write-key-files!
         check-key-files
         read-known-hosts-files
         add-known-host!)

(define SIZE-LIMIT 1048576)
(define (read-limited path)
  (define bs (call-with-input-file path (lambda (in) (read-bytes (add1 SIZE-LIMIT) in))))
  (cond [(eof-object? bs) #""]
        [(> (bytes-length bs) SIZE-LIMIT) (raise-arguments-error 'read-key-file "file too large" "path" path)]
        [else bs]))

;; bs: OpenSSH's format, PKCS#8 (encrypted or not), PKCS#1 or SEC1 -> ssh-private
;; passphrase: bytes, #f, or a procedure of no arguments called when one is needed
(define (read-private-key crypto bs [passphrase #f] #:comment [comment ""])
  (define (get) (if (procedure? passphrase) (passphrase) passphrase))
  (cond
    [(openssh-private-key? bs) (parse-openssh-private-key crypto bs (and (openssh-key-encrypted? bs) (get)))]
    [else
     (when (regexp-match? #rx#"Proc-Type: 4,ENCRYPTED" bs)
       (raise-arguments-error 'read-private-key "old encrypted PEM keys are not supported; convert the key with ssh-keygen -p"))
     (define key (pem->private-key bs (and (regexp-match? #rx#"BEGIN ENCRYPTED PRIVATE KEY" bs) (get))))
     (ssh-private (crypto-key->public ((ssh-crypto-public-key crypto) key)) key #f comment)]))
(define (read-private-key-file crypto path [passphrase #f])
  (read-private-key crypto (read-limited path) passphrase #:comment (if (path? path) (path->string path) path)))

;; -> ssh-public
(define (read-public-key-file path)
  (define k (parse-public-line (bytes->string/utf-8 (car (regexp-match #rx#"^[^\r\n]*" (read-limited path))) #\uFFFD)))
  (if k (car k) (raise-arguments-error 'read-public-key-file "not a public key file" "path" path)))

;; The key in `path` as a signer, with its certificate when certificate? and <path>-cert.pub is there.
(define (read-key-signer crypto path [passphrase #f] #:certificate? [certificate? #f])
  (define cert-path (string-append (if (path? path) (path->string path) path) "-cert.pub"))
  (private->signer crypto (read-private-key-file crypto path passphrase)
                   #:certificate (and certificate? (file-exists? cert-path) (read-public-key-file cert-path))))

;; Like read-key-signer, but reads an encrypted private half only when it has to sign, so that a passphrase is not
;; asked for in vain. passphrase: -> bytes or #f; device: ssh-private certificate-or-#f -> ssh-signer, for a key
;; that is in a security key, or #f when there is no support for those
(define (key-file-signer crypto path passphrase #:certificate? [certificate? #t] #:device [device #f])
  (define bs (read-limited path))
  (define cert-path (string-append (if (path? path) (path->string path) path) "-cert.pub"))
  (define cert (and certificate? (file-exists? cert-path) (read-public-key-file cert-path)))
  (define name (if (path? path) (path->string path) path))
  (define (load) (read-private-key crypto bs passphrase #:comment name))
  (define (signer p) (if (ssh-private-key p) (private->signer crypto p #:certificate cert)
                         (if device (device p cert) (raise-arguments-error 'key-file-signer "the key is in a security key device" "path" path))))
  (cond
    [(and (openssh-private-key? bs) (openssh-key-encrypted? bs))
     (define loaded #f)
     (define public (openssh-key-public bs))
     ;; now, rather than after the server has taken it and the passphrase was asked for
     (check-key-usable 'key-file-signer crypto public name)
     (ssh-signer (or cert public)
                 (lambda (algorithm data) (unless loaded (set! loaded (signer (load)))) ((ssh-signer-sign loaded) algorithm data))
                 name)]
    [else (signer (load))]))

;; raises an exception when write-key-files! could not write there because of what is there
(define (check-key-files path)
  (for ([p (list path (public-path path))])
    (when (or (file-exists? p) (directory-exists? p) (link-exists? p)) (raise-arguments-error 'write-key-files! "the file exists" "path" p))))
(define (public-path path) (string-append (if (path? path) (path->string path) path) ".pub"))
;; writes path and path.pub; neither may exist
(define (write-key-files! crypto p path [passphrase #f])
  (define public (ssh-private-public p))
  (define pub-path (public-path path))
  (check-key-files path)
  (call-with-output-file path #:permissions #o600 (lambda (o) (write-bytes (encode-openssh-private-key crypto p passphrase) o)))
  (call-with-output-file pub-path (lambda (o) (fprintf o "~a ~a ~a\n" (ssh-public-type public) (base64 (ssh-public-blob public) #:pad? #t) (ssh-private-comment p))))
  (void))

;; the entries of the files that exist
(define (read-known-hosts-files paths)
  (apply append (for/list ([p paths] #:when (file-exists? p)) (parse-known-hosts (read-limited p)))))

(define (add-known-host! crypto path host port pub #:hash? [hash? #f])
  (define line (known-hosts-line crypto host port pub #:salt (and hash? ((ssh-crypto-random-bytes crypto) 20))))
  (define dir (path-only (path->complete-path path)))
  (when (and dir (not (directory-exists? dir)))
    (define-values (parent name must-be-dir?) (split-path dir))
    (when (path? parent) (make-directory* parent))
    (make-directory dir #o700))
  (define old (if (file-exists? path) (file->bytes path) #""))
  (call-with-output-file path #:exists 'append #:permissions #o600
    (lambda (out)
      ;; a file whose last line has no end would swallow the new entry
      (unless (or (equal? old #"") (regexp-match? #rx#"\n$" old)) (newline out))
      (write-string line out)))
  (void))
