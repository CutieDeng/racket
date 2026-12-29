#lang racket/base
;; known_hosts and authorized_keys (sshd(8)): parsing, and the judgement about a host key.

(require racket/list
         racket/string
         (only-in net/base64 base64-decode)
         "public.rkt"
         "../../crypto/util/interface.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt")

(provide (struct-out known-host)
         parse-known-hosts
         host-name-for
         check-host-key
         (struct-out host-verdict)
         known-host-algorithms
         known-hosts-line
         (struct-out authorized-key)
         parse-authorized-keys
         parse-public-line)

;; "type base64 comment" -> (cons ssh-public comment), or #f for what cannot be used (another kind of key,
;; damage). The type in the text must be the one in the blob
(define (parse-public-line s)
  (define m (regexp-match #px"^\\s*([!-~]+)\\s+([A-Za-z0-9+/]+={0,2})(?:\\s+(.*?))?\\s*$" s))
  (and m
       (with-handlers ([exn:fail:ssh? (lambda (e) #f)])
         (define blob (base64-decode (string->bytes/latin-1 (caddr m))))
         (define pub (parse-public-blob blob))
         (and (equal? (cadr m) (rd-text (make-reader blob)))
              (cons pub (or (cadddr m) ""))))))

(define (lines bs) (regexp-split #rx"\r?\n" (bytes->string/utf-8 bs #\uFFFD)))
(define (skip? line) (regexp-match? #px"^\\s*(#|$)" line))

;; ---- known_hosts

;; marker: #f, 'cert-authority or 'revoked; hosts: a list of patterns, or (cons salt hash) for a hashed name
(struct known-host (marker hosts public line) #:transparent)

;; lines that cannot be parsed are left out
(define (parse-known-hosts bs)
  (for*/list ([(line i) (in-indexed (lines bs))]
              #:unless (skip? line)
              [m (in-value (regexp-match #px"^\\s*(?:@(\\S+)\\s+)?(\\S+)\\s+(.*)$" line))]
              #:when m
              [marker (in-value (case (cadr m) [(#f) 'none] [("cert-authority") 'cert-authority] [("revoked") 'revoked] [else #f]))]
              #:when marker
              [key (in-value (parse-public-line (cadddr m)))]
              #:when key
              [hosts (in-value (parse-hosts (caddr m)))]
              #:when hosts)
    (known-host (and (not (eq? marker 'none)) marker) hosts (car key) (add1 i))))
(define (in-indexed l) (in-parallel l (in-naturals)))
(define (parse-hosts s)
  (cond
    [(regexp-match #px"^\\|1\\|([A-Za-z0-9+/=]+)\\|([A-Za-z0-9+/=]+)$" s)
     => (lambda (m) (cons (base64-decode (string->bytes/latin-1 (cadr m))) (base64-decode (string->bytes/latin-1 (caddr m)))))]
    [(string-prefix? s "|") #f]
    [else (string-split s ",")]))

;; the name a host is listed under
(define (host-name-for host port)
  (define h (string-downcase host))
  (if (= port 22) h (format "[~a]:~a" h port)))

(define (hosts-match? crypto hosts name)
  (cond
    [(and (pair? hosts) (bytes? (car hosts)))
     (equal? (cdr hosts) ((ssh-crypto-hmac crypto) 'sha1 (car hosts) (string->bytes/utf-8 name)))]
    [else
     (define-values (negative positive) (partition (lambda (p) (string-prefix? p "!")) hosts))
     (and (for/or ([p positive]) (pattern-match? p name))
          (not (for/or ([p negative]) (pattern-match? (substring p 1) name))))]))

(define (same-key? a b) (and (equal? (ssh-public-key a) (ssh-public-key b)) (equal? (ssh-public-application a) (ssh-public-application b))))

;; What the entries say about the key a server showed.
;; status: 'trusted | 'unknown (no entry for the host) | 'changed (entries for the host, none with this key)
;;   | 'revoked | 'bad-certificate (its CA is trusted for the host, but it cannot be used)
;; reason: a string, or #f; entries: the known-hosts that decided
(struct host-verdict (status reason entries) #:transparent)

(define (check-host-key crypto entries host port pub now-seconds)
  (define v (check-name crypto entries (host-name-for host port) host pub now-seconds))
  ;; a host that is not listed with its port may be listed without one. That can speak for the key or say that it is
  ;; revoked, but another key there means nothing for this port.
  (define plain (and (not (= port 22)) (eq? 'unknown (host-verdict-status v)) (check-name crypto entries (host-name-for host 22) host pub now-seconds)))
  (if (and plain (memq (host-verdict-status plain) '(trusted revoked))) plain v))
(define (check-name crypto entries name host pub now-seconds)
  (define here (filter (lambda (e) (hosts-match? crypto (known-host-hosts e) name)) entries))
  (define (marked m) (filter (lambda (e) (eq? m (known-host-marker e))) here))
  (define cert (ssh-public-cert pub))
  (define revoked
    (filter (lambda (e) (or (same-key? (known-host-public e) pub) (and cert (same-key? (known-host-public e) (ssh-cert-ca cert)))))
            (marked 'revoked)))
  (define cas (if cert (filter (lambda (e) (same-key? (known-host-public e) (ssh-cert-ca cert))) (marked 'cert-authority)) '()))
  (define plain (marked #f))
  (define same (filter (lambda (e) (same-key? (known-host-public e) pub)) plain))
  (define problem (and (pair? cas) (certificate-problem crypto pub 'host host now-seconds)))
  (cond
    [(pair? revoked) (host-verdict 'revoked "the key is marked as revoked" revoked)]
    [(and (pair? cas) (not problem)) (host-verdict 'trusted #f cas)]
    ;; a certificate that cannot be used may still carry a key that is listed itself
    [(pair? same) (host-verdict 'trusted #f same)]
    [problem (host-verdict 'bad-certificate (string-append "the host certificate cannot be used: " problem) cas)]
    [(pair? plain) (host-verdict 'changed "the host is known with another key" plain)]
    [else (host-verdict 'unknown "the host is not known" '())]))

;; names (host key algorithms) reordered so that the server shows a key that is listed, if it has one
(define (known-host-algorithms crypto entries host port names)
  (define (listed port) (filter (lambda (e) (hosts-match? crypto (known-host-hosts e) (host-name-for host port))) entries))
  (define here (let ([l (listed port)]) (if (null? l) (listed 22) l)))
  (define types (for/list ([e here] #:unless (known-host-marker e)) (ssh-public-type (known-host-public e))))
  (define ca? (for/or ([e here]) (eq? 'cert-authority (known-host-marker e))))
  (define-values (known other)
    (partition (lambda (n) (if (algorithm-certificate? n) ca? (member (signature-algorithm->key-type n) types))) names))
  (append known other))

;; a line to add to a known_hosts file; salt: 20 random bytes to hash the name, or #f
(define (known-hosts-line crypto host port pub #:salt [salt #f])
  (define name (host-name-for host port))
  (define (b64 bs) (base64 bs))
  (format "~a ~a ~a\n"
          (if salt (format "|1|~a|~a" (b64 salt) (b64 ((ssh-crypto-hmac crypto) 'sha1 salt (string->bytes/utf-8 name)))) name)
          (ssh-public-type pub)
          (b64 (ssh-public-blob (if (ssh-public-cert pub) (raise-argument-error 'known-hosts-line "a plain public key" pub) pub)))))

;; ---- authorized_keys

;; options: list of (cons lower-case-name value-or-#f), in order
(struct authorized-key (options public comment line) #:transparent)

(define (parse-authorized-keys bs)
  (for*/list ([(line i) (in-indexed (lines bs))]
              #:unless (skip? line)
              [k (in-value (parse-authorized-line line))]
              #:when k)
    (authorized-key (car k) (cadr k) (caddr k) (add1 i))))
(define (parse-authorized-line line)
  (cond
    [(parse-public-line line) => (lambda (k) (list '() (car k) (cdr k)))]
    [else
     ;; options: name or name="value" (with \" inside), separated by commas, up to the first blank outside quotes
     (define m (regexp-match #px"^\\s*((?:[^\\s\"]|\"(?:[^\"\\\\]|\\\\.)*\")+)\\s+(.*)$" line))
     (define key (and m (parse-public-line (caddr m))))
     (define options (and key (parse-options (cadr m))))
     (and options (list options (car key) (cdr key)))]))
(define (parse-options s)
  (let loop ([s s] [acc '()])
    (define m (regexp-match #px"^([A-Za-z0-9-]+)(?:=\"((?:[^\"\\\\]|\\\\.)*)\")?(,|$)" s))
    (cond
      [(not m) #f]
      [else
       (define o (cons (string-downcase (cadr m)) (and (caddr m) (regexp-replace* #rx"\\\\\"" (caddr m) "\""))))
       (define rest (substring s (string-length (car m))))
       (if (equal? (cadddr m) ",") (loop rest (cons o acc)) (reverse (cons o acc)))])))
