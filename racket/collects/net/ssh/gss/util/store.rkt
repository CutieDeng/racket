#lang racket/base
;; What MIT and Heimdal Kerberos keep in files: credential caches, keytabs, krb5.conf.

(require racket/string
         "der.rkt"
         "enctype.rkt"
         "message.rkt")

(provide (struct-out cached)
         parse-ccache
         (struct-out keytab-entry)
         parse-keytab
         (struct-out krb5-config)
         parse-krb5-config
         realm-for-host)

(define (bad what) (krb5-fail 'malformed "malformed ~a" what))
;; -> procedure that reads n bytes from bs, and one that tells how many are left
(define (cursor bs what)
  (define pos 0)
  (values (lambda (n) (define end (+ pos n)) (unless (<= 0 n (- (bytes-length bs) pos)) (bad what)) (begin0 (subbytes bs pos end) (set! pos end)))
          (lambda () (- (bytes-length bs) pos))))
(define (num b) (for/fold ([n 0]) ([x (in-bytes b)]) (+ (* 256 n) x)))

;; client, service: principal; end: seconds since 1970
(struct cached (client service key start end ticket))
;; file format versions 3 and 4 -> (values default-principal list-of-cached)
(define (parse-ccache bs)
  (define-values (take left) (cursor bs "credential cache"))
  (define version (num (take 2)))
  (case version [(#x0504) (take (num (take 2)))] [(#x0503) (void)] [else (krb5-fail 'unsupported "unsupported credential cache format ~a" (number->string version 16))])
  (define (u32) (num (take 4))) (define (data) (take (u32)))
  (define (count) (let ([n (u32)]) (when (> n (left)) (bad "credential cache")) n))
  (define (name) (define type (u32)) (define n (count)) (define realm (bytes->string/latin-1 (data))) (principal realm type (for/list ([i n]) (bytes->string/latin-1 (data)))))
  (define (pairs) (for ([i (count)]) (take 2) (data)))
  (define default (name))
  (define l
    (let loop ([acc '()])
      (cond
        [(zero? (left)) (reverse acc)]
        [else
         (define client (name)) (define service (name))
         (define type (num (take 2)))
         (when (= version #x0503) (take 2))
         (define key (data))
         (u32) (define start (u32)) (define end (u32)) (u32)
         (take 1) (u32) (pairs) (pairs)
         (define t (data)) (data)
         ;; entries that hold settings, and tickets of no use here, are left out
         (define parsed (and (not (equal? "X-CACHECONF:" (principal-realm service))) (memv type ENCTYPES) (with-handlers ([exn:fail:krb5? (lambda (e) #f)]) (parse-ticket t))))
         (loop (if parsed (cons (cached client service (krb5-key type key) start end parsed) acc) acc))])))
  (values default l))

(struct keytab-entry (principal version key))
(define (parse-keytab bs)
  (define-values (take left) (cursor bs "keytab"))
  (unless (equal? (take 2) #"\5\2") (krb5-fail 'unsupported "unsupported keytab format"))
  (let loop ([acc '()])
    (cond
      [(< (left) 4) (reverse acc)]
      [else
       (define size (integer-bytes->integer (take 4) #t #t))
       (cond
         ;; removed entries leave a hole; zero ends the file
         [(zero? size) (reverse acc)]
         [(negative? size) (take (min (left) (- size))) (loop acc)]
         [else
          (define-values (take2 left2) (cursor (take size) "keytab"))
          (define n (num (take2 2)))
          (define (data) (take2 (num (take2 2))))
          (define realm (bytes->string/latin-1 (data)))
          (define names (for/list ([i n]) (bytes->string/latin-1 (data))))
          (define type (num (take2 4))) (take2 4)
          (define short (num (take2 1))) (define key-type (num (take2 2))) (define key (data))
          (define long (if (>= (left2) 4) (num (take2 4)) 0))
          (loop (if (memv key-type ENCTYPES) (cons (keytab-entry (principal realm type names) (if (zero? long) short long) (krb5-key key-type key)) acc) acc))])])))

;; default-realm: string or #f; kdcs: realm -> list of (cons host port); domains: list of (cons host-or-.domain realm)
(struct krb5-config (default-realm kdcs domains) #:transparent)
;; text without include lines. Of the settings, only those named above count. The marks for "final" (*) are taken and
;; have no effect: the first value of default_realm counts anyway
(define (parse-krb5-config text)
  ;; open: the names of the groups that we are in, innermost first; name: one whose value has not come yet
  (define-values (section open name default kdcs domains)
    (for/fold ([section #f] [open '()] [name #f] [default #f] [kdcs (hash)] [domains '()]) ([raw (regexp-split #rx"\r?\n" text)])
      (define line (string-trim (regexp-replace #rx"^[ \t]*[#;].*$" raw "")))
      (define (keep) (values section open name default kdcs domains))
      (define kv (regexp-match #px"^([^\\s=*]+)\\*?\\s*=\\s*(.*)$" line))
      (define value (and kv (unquote-value (caddr kv))))
      (define (at? s . l) (and (equal? section s) (equal? open l)))
      (cond
        [(equal? line "") (keep)]
        [(regexp-match #px"^\\[\\s*([^]\\s]+)\\s*\\]\\*?$" line) => (lambda (m) (values (cadr m) '() #f default kdcs domains))]
        [(member line '("}" "}*")) (values section (if (null? open) '() (cdr open)) #f default kdcs domains)]
        [(and name (equal? line "{")) (values section (cons name open) #f default kdcs domains)]
        [(not kv) (keep)]
        [(equal? value "") (values section open (cadr kv) default kdcs domains)]
        [(equal? value "{") (values section (cons (cadr kv) open) #f default kdcs domains)]
        [(and (at? "libdefaults") (equal? "default_realm" (cadr kv))) (values section open #f (or default value) kdcs domains)]
        [(and (equal? section "realms") (= 1 (length open)) (equal? "kdc" (cadr kv)))
         (define a (parse-address value))
         (values section open #f default (if a (hash-update kdcs (car open) (lambda (l) (append l (list a))) '()) kdcs) domains)]
        [(at? "domain_realm") (values section open #f default kdcs (cons (cons (string-downcase (cadr kv)) value) domains))]
        [else (values section open #f default kdcs domains)])))
  (krb5-config default kdcs (reverse domains)))
(define (unquote-value s)
  (cond [(regexp-match #rx"^\"(.*)\"$" s) => (lambda (m) (regexp-replace* #rx"\\\\(.)" (cadr m) "\\1"))] [else s]))
;; "host", "host:port", "[v6]:port", also with "tcp/" in front; those for UDP or HTTPS only are left out
(define (parse-address s)
  (define m (regexp-match #px"^(?:tcp/)?(?:\\[([^\\]]+)\\]|([^:/\\s]+))(?::([0-9]{1,5}))?$" s))
  (and m (cons (or (cadr m) (caddr m)) (if (cadddr m) (string->number (cadddr m)) 88))))

;; the realm that domain_realm gives for a host, or #f: exact name first, then the domains it is in, each with a dot in
;; front and without one
(define (realm-for-host config host)
  (define domains (krb5-config-domains config))
  (define (look name) (cond [(assoc name domains) => cdr] [else #f]))
  (or (look host)
      (let loop ([rest host])
        (define m (regexp-match #rx"^[^.]*([.].+)$" rest))
        (and m (or (look (cadr m)) (look (substring (cadr m) 1)) (loop (substring (cadr m) 1)))))))
