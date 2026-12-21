#lang racket/base
;; authorized_keys on the server's side: whether a key lets a user in, and what it is limited to.

(require racket/list
         racket/string
         "known-hosts.rkt"
         "public.rkt"
         "../../crypto/util/interface.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt")

(provide (struct-out authorization)
         authorize-key
         address-match?)

;; entry: the authorized-key that decided; command: bytes to run instead of what the client asks for, or #f;
;; pty?, agent?, x11?, forward?: what is allowed; permit-open, permit-listen: list of (cons host port), each
;; "*" for any, or #f for no limit; environment: list of (cons name value), strings; touch?, verified?: what a
;; security key's signature must show
(struct authorization (entry command pty? agent? x11? forward? permit-open permit-listen environment touch? verified?) #:transparent)

;; entries: authorized-keys, of this user; address: the client's IP address (string), or #f when not known;
;; now: seconds since 1970; local-time: "YYYYMMDDHHMMSS" now, in the zone for expiry-time without a Z; utc-time: likewise
;; -> authorization, or #f. The first entry with the key that allows it decides. An entry with an option that
;; is not known here is not used: it could be a limit.
(define (authorize-key crypto entries user pub #:address address #:now now #:local-time local-time #:utc-time utc-time)
  (for/or ([e entries])
    (define cert (ssh-public-cert pub))
    (define ca-entry? (assoc "cert-authority" (authorized-key-options e)))
    (define base (limits e address local-time utc-time))
    (cond
      [(not base) #f]
      [ca-entry?
       (and cert (same? (authorized-key-public e) (ssh-cert-ca cert))
            (let ([names (cond [(assoc "principals" (authorized-key-options e)) => (lambda (o) (string-split (or (cdr o) "") ","))] [else (list user)])])
              (for/or ([n names]) (not (certificate-problem crypto pub 'user n now #:known-critical '("force-command" "source-address" "verify-required")))))
            (with-certificate base cert address))]
      ;; a certificate does not stand for its plain key
      [(and (not cert) (same? (authorized-key-public e) pub)) base]
      [else #f])))
(define (same? a b) (equal? (ssh-public-blob a) (ssh-public-blob b)))

(define (with-certificate a cert address)
  (define critical (ssh-cert-critical cert)) (define extensions (ssh-cert-extensions cert))
  (define (text name) (and (hash-has-key? critical name)
                           (with-handlers ([exn:fail:ssh? (lambda (e) 'bad)]) (define r (make-reader (hash-ref critical name))) (begin0 (rd-string r) (rd-end r)))))
  (define command (text "force-command")) (define source (text "source-address"))
  (define (has? name) (hash-has-key? extensions name))
  (and (not (eq? command 'bad)) (not (eq? source 'bad))
       (or (not source) (and address (address-match? (bytes->string/utf-8 source #\?) address)))
       ;; two different commands: neither can be right
       (or (not command) (not (authorization-command a)) (equal? command (authorization-command a)))
       (struct-copy authorization a
                    [command (or command (authorization-command a))]
                    [pty? (and (authorization-pty? a) (has? "permit-pty"))]
                    [agent? (and (authorization-agent? a) (has? "permit-agent-forwarding"))]
                    [x11? (and (authorization-x11? a) (has? "permit-X11-forwarding"))]
                    [forward? (and (authorization-forward? a) (has? "permit-port-forwarding"))]
                    [touch? (or (authorization-touch? a) (not (has? "no-touch-required")))]
                    [verified? (or (authorization-verified? a) (hash-has-key? critical "verify-required"))])))

;; -> authorization, or #f when the entry does not apply
(define (limits e address local-time utc-time)
  (let loop ([l (authorized-key-options e)] [a (authorization e #f #t #t #t #t #f #f '() #t #f)])
    (cond
      [(null? l) a]
      [else
       (define name (caar l)) (define v (cdar l))
       (define-syntax-rule (set [field value] ...) (loop (cdr l) (struct-copy authorization a [field value] ...)))
       (define (target) (parse-target v))
       (cond
         [(and v (equal? name "command")) (set [command (string->bytes/utf-8 v)])]
         [(and v (equal? name "from")) (and address (address-match? v address) (loop (cdr l) a))]
         [(and v (equal? name "expiry-time")) (and (before? v local-time utc-time) (loop (cdr l) a))]
         [(and v (equal? name "environment"))
          (define m (regexp-match #rx"^([^=]+)=(.*)$" v))
          (and m (set [environment (append (authorization-environment a) (list (cons (cadr m) (caddr m))))]))]
         [(and v (equal? name "permitopen")) (define t (target)) (and t (set [permit-open (cons t (or (authorization-permit-open a) '()))]))]
         [(and v (equal? name "permitlisten")) (define t (target)) (and t (set [permit-listen (cons t (or (authorization-permit-listen a) '()))]))]
         [(and v (equal? name "principals")) (loop (cdr l) a)]
         [v #f]
         [else
          (case name
            [("cert-authority") (loop (cdr l) a)]
            [("restrict") (set [pty? #f] [agent? #f] [x11? #f] [forward? #f])]
            [("no-pty") (set [pty? #f])] [("pty") (set [pty? #t])]
            [("no-agent-forwarding") (set [agent? #f])] [("agent-forwarding") (set [agent? #t])]
            [("no-x11-forwarding") (set [x11? #f])] [("x11-forwarding") (set [x11? #t])]
            [("no-port-forwarding") (set [forward? #f])] [("port-forwarding") (set [forward? #t])]
            [("no-touch-required") (set [touch? #f])] [("verify-required") (set [verified? #t])]
            ;; there is no such file here
            [("no-user-rc" "user-rc") (loop (cdr l) a)]
            [else #f])])])))

;; "host:port", "[v6]:port" or "port" -> (cons host port), parts "*" or as given
(define (parse-target v)
  (define m (regexp-match #px"^(?:(?:\\[([^\\]]+)\\]|([^:]*)):)?([0-9]{1,5}|\\*)$" v))
  (and m (cons (or (cadr m) (caddr m) "*") (or (string->number (cadddr m)) "*"))))

(define (before? v local-time utc-time)
  (define m (regexp-match #px"^([0-9]{8})([0-9]{4})?([0-9]{2})?(Z?)$" v))
  (and m (string<? (if (equal? (list-ref m 4) "Z") utc-time local-time) (string-append (cadr m) (or (caddr m) "0000") (or (cadddr m) "00")))))

;; ================================ addresses

;; "10.0.0.0/8,!10.1.2.3,192.168.*": some pattern matches and no negated one does. Names cannot be judged here;
;; a negated name makes the whole list fail.
(define (address-match? patterns address)
  (define a (parse-address address))
  (define l (map string-trim (string-split patterns ",")))
  (define-values (negated positive) (partition (lambda (p) (string-prefix? p "!")) l))
  (define (match p)     ; -> #t, #f or 'unknown
    (cond
      [(regexp-match #px"^([0-9a-fA-F:.]+)(?:/([0-9]{1,3}))?$" p)
       => (lambda (m)
            (define b (parse-address (cadr m)))
            (cond [(not b) 'unknown]
                  [else (define size (* 8 (bytes-length b)))
                        (define n (if (caddr m) (string->number (caddr m)) size))
                        (cond [(> n size) 'unknown]
                              [else (and a (= (bytes-length a) (bytes-length b))
                                         (= (arithmetic-shift (bytes->nat a) (- n size)) (arithmetic-shift (bytes->nat b) (- n size))))])]))]
      [(regexp-match? #px"^[0-9a-fA-F:.*?]+$" p) (pattern-match? p address)]
      [else 'unknown]))
  (and (for/or ([p positive]) (eq? #t (match p)))
       (for/and ([p negated]) (eq? #f (match (substring p 1))))))

;; -> 4 or 16 bytes, or #f. An IPv4 address inside an IPv6 one counts as IPv4
(define (parse-address s)
  (define (v4 s)
    (define m (regexp-match #px"^([0-9]{1,3})\\.([0-9]{1,3})\\.([0-9]{1,3})\\.([0-9]{1,3})$" s))
    (define l (and m (map string->number (cdr m))))
    (and l (andmap (lambda (n) (< n 256)) l) (apply bytes l)))
  (define (groups s)     ; "a:b:1.2.3.4" -> bytes or #f
    (if (equal? s "") #""
        (let ([l (string-split s ":" #:trim? #f)])
          (for/fold ([acc #""]) ([g l] [i (in-naturals 1)])
            (define b (cond [(regexp-match? #px"^[0-9a-fA-F]{1,4}$" g) (integer->integer-bytes (string->number g 16) 2 #f #t)]
                            [(= i (length l)) (v4 g)] [else #f]))
            (and acc b (bytes-append acc b))))))
  (or (v4 s)
      (let* ([s (regexp-replace #rx"%.*$" s "")]
             [m (regexp-match #rx"^(.*)::(.*)$" s)]
             [b (cond [m (define x (groups (cadr m))) (define y (groups (caddr m)))
                         (and x y (<= (+ (bytes-length x) (bytes-length y)) 14) (bytes-append x (make-bytes (- 16 (bytes-length x) (bytes-length y)) 0) y))]
                      [else (define x (groups s)) (and x (= 16 (bytes-length x)) x)])])
        (if (and b (equal? (subbytes b 0 12) #"\0\0\0\0\0\0\0\0\0\0\377\377")) (subbytes b 12) b))))
