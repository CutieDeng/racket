#lang racket/base
;; net/ssh/gss: the pure parts against the vectors of the RFCs, and a client against a service with tickets made here.
;; krb5-live.sh has the tests against MIT's KDC and OpenSSH.

(require rackunit racket/file racket/list racket/port
         net/ssh/crypto/component/rktcrypto net/ssh/crypto/util/interface
         net/ssh/gss/component/krb5 net/ssh/gss/util/der net/ssh/gss/util/enctype net/ssh/gss/util/interface net/ssh/gss/util/message net/ssh/gss/util/store net/ssh/gss/util/token
         net/ssh/sock/component/tcp net/ssh/sock/util/interface)

(define c (make-rktcrypto-ssh-crypto))
(define (hex s) (let ([s (regexp-replace* #rx"[^0-9a-fA-F]" s "")]) (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16)))))

(test-case "n-fold (RFC 3961 A.1)"
  (for ([t '((#"012345" 8 "be072631276b1955") (#"password" 7 "78a07b6caf85fa") (#"Rough Consensus, and Running Code" 8 "bb6ed30870b7f0e0")
             (#"password" 21 "59e4a8ca7c0385c3c37b3f6d2000247cb6e6bd5b3e") (#"MASSACHVSETTS INSTITVTE OF TECHNOLOGY" 24 "db3b0d8f0b061e603282b308a50841229ad798fab9540c1b")
             (#"Q" 21 "518a54a2 15a8452a 518a54a2 15a8452a 518a54a2 15") (#"kerberos" 16 "6b657262 65726f73 7b9b5b2b 93132b93"))])
    (check-equal? (n-fold (car t) (cadr t)) (hex (caddr t)) (format "~a" (car t)))))
(test-case "ciphertext stealing (RFC 3962 B)"
  (define text #"I would like the General Gau's Chicken, please, and wonton soup.")
  (for ([t '((17 "c6353568f2bf8cb4d8a580362da7ff7f97") (31 "fc00783e0efdb2c1d445d4c8eff7ed2297687268d6ecccc0c07b25e25ecfe5")
             (32 "39312523a78662d5be7fcbcc98ebf5a897687268d6ecccc0c07b25e25ecfe584") (47 "97687268d6ecccc0c07b25e25ecfe584b3fffd940c16a18c1b5549d2f838029e39312523a78662d5be7fcbcc98ebf5")
             (48 "97687268d6ecccc0c07b25e25ecfe5849dad8bbb96c4cdc03bc103e1a194bbd839312523a78662d5be7fcbcc98ebf5a8")
             (64 "97687268d6ecccc0c07b25e25ecfe58439312523a78662d5be7fcbcc98ebf5a84807efe836ee89a526730dbc2f7bc8409dad8bbb96c4cdc03bc103e1a194bbd8"))])
    (define plain (subbytes text 0 (car t)))
    (check-equal? (cts-encrypt c #"chicken teriyaki" plain) (hex (cadr t))) (check-equal? (cts-decrypt c #"chicken teriyaki" (hex (cadr t))) plain)))
(test-case "RFC 8009, appendix A"
  (define k19 (krb5-key 19 (hex "3705D96080C17728A0E800EAB6E0D23C"))) (define k20 (krb5-key 20 (hex "6D404D37FAF79F9DF0D33568D320669800EB4836472EA8A026D16B7182460C52")))
  (define data (hex "000102030405060708090A0B0C0D0E0F1011121314"))
  (check-equal? (krb5-checksum c k19 2 data) (hex "D78367186643D67B411CBA9139FC1DEE")) (check-equal? (krb5-checksum c k20 2 data) (hex "45EE791567EEFCA37F4AC1E0222DE80D43C3BFA06699672A"))
  (check-equal? (krb5-decrypt c k19 2 (hex "EF85FB890BB8472F4DAB20394DCA781DAD877EDA39D50C870C0D5A0A8E48C718")) #"")
  (check-equal? (krb5-decrypt c k19 2 (hex "84D7F30754ED987BAB0BF3506BEB09CFB55402CEF7E6877CE99E247E52D16ED4421DFDF8976C")) (hex "000102030405"))
  (check-equal? (krb5-decrypt c k20 2 (hex "41F53FA5BFE7026D91FAF9BE959195A058707273A96A40F0A01960621AC612748B9BBFBE7EB4CE3C")) #""))
(test-case "encryption"
  (for* ([type ENCTYPES] [n '(0 1 15 16 17 100)])
    (define k (new-key c type)) (define p ((ssh-crypto-random-bytes c) n)) (define e (krb5-encrypt c k 7 p))
    (check-equal? (krb5-decrypt c k 7 e) p)
    (check-exn exn:fail:krb5? (lambda () (krb5-decrypt c k 8 e)))
    (define i (random (bytes-length e))) (define bad (bytes-copy e)) (bytes-set! bad i (bitwise-xor 1 (bytes-ref bad i))) (check-exn exn:fail:krb5? (lambda () (krb5-decrypt c k 7 bad)))))

(test-case "DER"
  (for ([v '(0 1 127 128 255 256 65535 -1 -128 -129 2147483647 4294967295)]) (check-equal? (->int (der-int v)) v))
  (check-equal? (der-int 128) (hex "02020080")) (check-equal? (der-int -128) (hex "020180"))
  (for ([t '(0 1 951782400 951868799 1709164800 1735689599 4102444800 4107542399 4107542400)]) (check-equal? (->time (der-time t)) t))
  (check-equal? (der-time 1709164800) #"\30\01720240229000000Z")
  (for ([n '(0 127 128 255 256 65535 65536)]) (define b (make-bytes n 1)) (check-equal? (->octets (der-octets b)) b))
  (for ([bad (list #"" #"\4" #"\4\2a" #"\4\200" #"\4\205\0\0\0\0\1a" #"\4\1ab")]) (check-exn exn:fail:krb5? (lambda () (->octets bad)))))
(test-case "names"
  (check-equal? (principal->string (principal "R" 1 '("a" "b"))) "a/b@R") (check-equal? (principal->string (principal "R" 1 '("a/b"))) "a\\/b@R") (check-equal? (principal->string (principal "R" 1 '("root@R"))) "root\\@R@R"))
(test-case "krb5.conf"
  (define k (parse-krb5-config "# c\n[libdefaults]\n default_realm = A.TEST\n[realms]\n A.TEST = {\n  kdc = k1.a.test\n  kdc = k2:8888\n  admin_server = x\n  kdc = [::1]:90\n }\nB = {\nkdc = https://p/\n}\n[domain_realm]\n .a.test = A.TEST\n b.a.test = B\n"))
  (check-equal? (krb5-config-default-realm k) "A.TEST") (check-equal? (hash-ref (krb5-config-kdcs k) "A.TEST") '(("k1.a.test" . 88) ("k2" . 8888) ("::1" . 90)))
  (check-equal? (map (lambda (h) (realm-for-host k h)) '("x.a.test" "y.x.a.test" "b.a.test" "a.test" "other")) '("A.TEST" "A.TEST" "B" #f #f)))

;; ================================ a realm of our own

(define dir (make-temporary-file "rktkrb~a" 'directory))
(define now (current-seconds))
(define me (principal "T" 1 '("me"))) (define service (principal "T" 3 '("host" "h.test")))
(define (u16 n) (integer->integer-bytes n 2 #f #t)) (define (u32 n) (integer->integer-bytes n 4 #f #t))
(define (enc-key k) (der-seq (der-field 0 (der-int (krb5-key-type k))) (der-field 1 (der-octets (krb5-key-value k)))))
(define (enc-name p) (der-seq (der-field 0 (der-int (principal-type p))) (der-field 1 (apply der-seq (map der-string (principal-names p))))))
(define (enc-data type v cipher) (der-seq (der-field 0 (der-int type)) (der-field 1 (der-int v)) (der-field 2 (der-octets cipher))))
(define (make-ticket service service-key client key #:start [start now] #:end [end (+ now 3600)] #:flags [flags 0])
  (define content (der-app 3 (der-seq (der-field 0 (der-flags flags)) (der-field 1 (enc-key key)) (der-field 2 (der-string (principal-realm client))) (der-field 3 (enc-name client))
                                      (der-field 4 (der-seq (der-field 0 (der-int 1)) (der-field 1 (der-octets #"")))) (der-field 5 (der-time start)) (der-field 7 (der-time end)))))
  (der-app 1 (der-seq (der-field 0 (der-int 5)) (der-field 1 (der-string (principal-realm service))) (der-field 2 (enc-name service))
                      (der-field 3 (enc-data (krb5-key-type service-key) 3 (krb5-encrypt c service-key 2 content))))))
(define (d b) (bytes-append (u32 (bytes-length b)) b)) (define (s16 b) (bytes-append (u16 (bytes-length b)) b)) (define (l1 s) (string->bytes/latin-1 s))
(define (cc-name p) (apply bytes-append (u32 (principal-type p)) (u32 (length (principal-names p))) (d (l1 (principal-realm p))) (map (lambda (n) (d (l1 n))) (principal-names p))))
(define (ccache client . creds)        ; creds: (list service key end ticket)
  (define f (build-path dir (format "cc~a" (random 1000000000))))
  (call-with-output-file f (lambda (o) (write-bytes (apply bytes-append (u16 #x504) (u16 0) (cc-name client)
    (for/list ([x creds]) (bytes-append (cc-name client) (cc-name (car x)) (u16 (krb5-key-type (cadr x))) (d (krb5-key-value (cadr x))) (u32 now) (u32 now) (u32 (caddr x)) (u32 0) #"\0" (u32 0) (u32 0) (u32 0) (d (cadddr x)) (d #"")))) o)))
  f)
(define (keytab . l)       ; (list principal version key)
  (define f (build-path dir (format "kt~a" (random 1000000000))))
  (call-with-output-file f (lambda (o) (write-bytes (apply bytes-append #"\5\2" (u32 (- (expt 2 32) 4)) #"gone"
    (for/list ([x l]) (define p (car x)) (define e (apply bytes-append (append (list (u16 (length (principal-names p))) (s16 (l1 (principal-realm p)))) (map (lambda (n) (s16 (l1 n))) (principal-names p))
                                                                     (list (u32 1) (u32 now) (bytes (cadr x)) (u16 (krb5-key-type (caddr x))) (s16 (krb5-key-value (caddr x)))))))
      (bytes-append (u32 (bytes-length e)) e))) o)))
  f)
(define (code-of thunk) (with-handlers ([exn:fail:krb5? exn:fail:krb5-code]) (thunk) 'none))
(define (client-context cc) ((gss-mech-initiate (make-krb5-mech c #:ccache cc)) "H.test"))
(define (step ctx t) (define-values (out done?) ((gss-context-step ctx) t)) (list out done?))

(test-case "krb5.conf in the other forms that MIT Kerberos takes"
  (define k (parse-krb5-config "[libdefaults]*\n default_realm* = \"A\"\n[realms]*\n A = {\n  auth_to_local_names = {\n   kdc = no\n  }\n  kdc* = k1\n }*\n B =\n {\n  kdc = kb\n }\n[domain_realm]\n test = A\n .b.test = B\n"))
  (check-equal? (krb5-config-default-realm k) "A") (check-equal? (krb5-config-kdcs k) (hash "A" '(("k1" . 88)) "B" '(("kb" . 88))))
  (check-equal? (map (lambda (h) (realm-for-host k h)) '("test" "x.test" "y.b.test" "b.test" "x.other")) '("A" "A" "B" "A" #f)))
(test-case "names that are not ASCII"
  (define (named bytes) (principal "R" 1 (list (bytes->string/latin-1 bytes))))
  (check-equal? (principal->text (named #"jos\303\251")) "jos\u00e9@R")
  (check-exn exn:fail:krb5? (lambda () (principal->text (named #"jos\351")))))

(test-case "a client and a service"
  (for ([type ENCTYPES])
    (define sk (new-key c type)) (define key (new-key c 17))
    (define cc (ccache me (list service key (+ now 3600) (make-ticket service sk me key))))
    (define mech (make-krb5-mech c #:keytab (keytab (list service 2 (new-key c type)) (list service 3 sk))))
    (define a (client-context cc)) (define b ((gss-mech-accept mech)))
    (define t1 (car (step a #f)))
    (define t2 (step b t1)) (check-true (cadr t2)) (check-equal? (step a (car t2)) '(#f #t))
    (check-equal? ((gss-context-peer b)) "me@T") (check-equal? ((gss-context-peer a)) "host/h.test@T")
    (for ([x (list a b)] [y (list b a)])
      (define mic ((gss-context-mic x) #"message"))
      (check-true ((gss-context-verify-mic y) #"message" mic)) (check-false ((gss-context-verify-mic y) #"messagE" mic)) (check-false ((gss-context-verify-mic x) #"message" mic) "not reflected")
      (for ([i (bytes-length mic)]) (define m (bytes-copy mic)) (bytes-set! m i (bitwise-xor 128 (bytes-ref m i))) (check-false ((gss-context-verify-mic y) #"message" m)))
      (check-false ((gss-context-verify-mic y) #"message" #"")))
    (check-equal? (code-of (lambda () (step ((gss-mech-accept mech)) t1))) 34 "a replay")
    (check-equal? (code-of (lambda () (step a (car t2)))) 'state)
    ;; an answer to somebody else's request
    (define a2 (client-context cc)) (step a2 #f) (check-equal? (code-of (lambda () (step a2 (car t2)))) 'mutual)
    ;; damaged requests
    (for ([i (in-range 0 (bytes-length t1) 7)])
      (define m (bytes-copy (car (step (client-context cc) #f)))) (when (< i (bytes-length m)) (bytes-set! m i (bitwise-xor 1 (bytes-ref m i))))
      (define r (code-of (lambda () (define x ((gss-mech-accept mech))) (step x m) (check-equal? ((gss-context-peer x)) "me@T"))))
      ;; the few bytes that nothing protects: ap-options, name types
      (unless (eq? r 'none) (check-pred values r)))))
(test-case "clocks"
  (define sk (new-key c 18)) (define key (new-key c 18)) (define cc (ccache me (list service key (+ now 9999) (make-ticket service sk me key #:end (+ now 9999))))) (define kt (keytab (list service 3 sk)))
  (define (try offset skew)
    (define a ((gss-mech-initiate (make-krb5-mech c #:ccache cc #:now (lambda () (+ now offset)))) "h.test"))
    (code-of (lambda () (step ((gss-mech-accept (make-krb5-mech c #:keytab kt #:now (lambda () now) #:skew skew))) (car (step a #f))))))
  (check-equal? (for*/list ([s '(300 10)] [o '(0 10 -10 11 -11 300 -300 301 -301)]) (try o s)) '(none none none none none none none 37 37 none none none 37 37 37 37 37 37)))
(test-case "what a MIC covers (RFC 4121, 4.2.4 and 2)"
  (define k (new-key c 20))
  (for* ([acceptor? '(#t #f)] [theirs? '(#t #f)])
    (define h (bytes-append (hex "0404") (bytes (+ (if acceptor? 1 0) (if theirs? 4 0))) (hex "ffffffffff 0000000000000007")))
    (check-equal? (make-mic c k acceptor? theirs? 7 #"abc") (bytes-append h (krb5-checksum c k (if acceptor? 23 25) (bytes-append #"abc" h))))))
(test-case "tickets that must not do"
  (define sk (new-key c 20)) (define key (new-key c 18))
  (define kt (keytab (list service 3 sk) (list (principal "T" 1 '("nfs" "h.test")) 3 sk)))
  (define (try #:service [s service] #:sk [k sk] #:client [client me] #:from [from client] #:flags [flags 0] #:start [start now] #:end [end (+ now 3600)] #:kt [kt kt])
    (define cc (ccache client (list service key (+ now 3600) (make-ticket s k from key #:start start #:end end #:flags flags))))
    (code-of (lambda () (step ((gss-mech-accept (make-krb5-mech c #:keytab kt))) (car (step (client-context cc) #f))))))
  (check-equal? (try) 'none)
  (check-equal? (try #:end (- now 400)) 32) (check-equal? (try #:end (- now 100)) 'none) (check-equal? (try #:start (+ now 400)) 33) (check-equal? (try #:flags (expt 2 24)) 33)
  (check-equal? (try #:sk (new-key c 20)) 'integrity) (check-equal? (try #:sk (new-key c 18)) 'no-key)
  (check-equal? (try #:from (principal "T" 1 '("root"))) 36)
  (check-equal? (try #:service (principal "T" 1 '("nfs" "h.test"))) 'no-key "another service's key is not for us")
  (define foreign (principal "X" 1 '("me")))
  (check-equal? (try #:client foreign) 'transited) (check-equal? (try #:client foreign #:flags (expt 2 19)) 'none)
  (check-equal? (code-of (lambda () (client-context (ccache me)))) 'no-credentials) (check-equal? (code-of (lambda () (client-context (build-path dir "none")))) 'no-credentials)
  (check-equal? (code-of (lambda () (client-context (ccache me (list service key (- now 10) (make-ticket service sk me key)))))) 'no-credentials))

(define ->i (lambda (h n) (field h n ->int)))
(test-case "asking KDCs, through two realms"
  ;; one server for both realms: krbtgt/T -> krbtgt/U@T -> host/h.test@U
  (define k-t (new-key c 18)) (define k-u (new-key c 20)) (define sk (new-key c 19)) (define s1 (new-key c 18))
  (define tgt-t (principal "T" 2 '("krbtgt" "T"))) (define tgt-u (principal "T" 2 '("krbtgt" "U"))) (define svc (principal "U" 3 '("host" "h.test")))
  (define l (make-tcp-listener 0 #:host "127.0.0.1")) (define mode 'good)
  (define (serve s)
    (define in (ssh-stream-in s)) (define q (read-bytes (integer-bytes->integer (read-bytes 4 in) #f #t) in))
    (define h (der-fields (der-expect #x6C q))) (define body (hash-ref h 4)) (define b (der-fields body))
    (define pa (der-fields (car (field h 3 der-items)))) (define ap (parse-ap-request (field pa 2 ->octets)))
    (define from-t? (equal? "T" (cadr (principal-names (ticket-service (ap-request-ticket ap))))))
    (define session (ticket-content-key (parse-ticket-content (krb5-decrypt c (if from-t? k-t k-u) 2 (ticket-cipher (ap-request-ticket ap))))))
    (define a (parse-authenticator (krb5-decrypt c session 7 (ap-request-cipher ap))))
    (check-equal? (cdr (authenticator-checksum a)) (krb5-checksum c session 6 body))
    (define-values (service key) (if from-t? (values tgt-u k-u) (values svc sk)))
    (define new (new-key c 17))
    (define part (der-app 26 (der-seq (der-field 0 (enc-key new)) (der-field 1 (der-seq)) (der-field 2 (der-int (if (eq? mode 'nonce) 1 (->i b 7)))) (der-field 4 (der-flags 0)) (der-field 5 (der-time now)) (der-field 7 (der-time (+ now 600)))
                                      (der-field 9 (der-string (principal-realm service))) (der-field 10 (enc-name service)))))
    (define reply
      (if (eq? mode 'error)
          (der-app 30 (der-seq (der-field 0 (der-int 5)) (der-field 1 (der-int 30)) (der-field 4 (der-time now)) (der-field 5 (der-int 0)) (der-field 6 (der-int 7)) (der-field 9 (der-string "T")) (der-field 10 (enc-name service)) (der-field 11 (der-string "no such"))))
          (der-app 13 (der-seq (der-field 0 (der-int 5)) (der-field 1 (der-int 13)) (der-field 3 (der-string "T")) (der-field 4 (enc-name me)) (der-field 5 (make-ticket service key me new #:flags (expt 2 19)))
                           (der-field 6 (enc-data 18 1 (krb5-encrypt c session 8 part)))))))
    (define out (ssh-stream-out s)) (write-bytes (bytes-append (u32 (bytes-length reply)) reply) out) ((ssh-stream-close s)))
  (define t (thread (lambda () (let loop () (serve (sync (ssh-listener-accept-evt l))) (loop)))))
  (define cc (ccache me (list tgt-t s1 (+ now 3600) (make-ticket tgt-t k-t me s1))))
  (define p (cdr (ssh-listener-address l)))
  (define (mech domains) (make-krb5-mech c #:ccache cc #:dialer (make-tcp-dialer) #:config (krb5-config "T" (hash "T" (list (cons "127.0.0.1" 1) (cons "127.0.0.1" p)) "U" (list (cons "127.0.0.1" p))) domains)))
  (for ([domains '(() ((".test" . "U")))])
    (define a ((gss-mech-initiate (mech domains)) "h.test")) (define b ((gss-mech-accept (make-krb5-mech c #:keytab (keytab (list svc 3 sk))))))
    (check-equal? (step a (car (step b (car (step a #f))))) '(#f #t)) (check-equal? ((gss-context-peer b)) "me@T"))
  (set! mode 'error) (check-equal? (code-of (lambda () ((gss-mech-initiate (mech '())) "h.test"))) 7)
  (set! mode 'nonce) (check-equal? (code-of (lambda () ((gss-mech-initiate (mech '())) "h.test"))) 'nonce)
  (kill-thread t) ((ssh-listener-close l))
  (check-equal? (code-of (lambda () ((gss-mech-initiate (mech '())) "h.test"))) 'no-kdc))
(delete-directory/files dir)
