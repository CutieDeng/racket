#lang racket/base
;; net/http/ws util: UTF-8 validation, frames (RFC 6455 §5.7 examples), close payloads, the opening
;; handshake (§1.3, §4.2).
(require rackunit
         racket/list
         net/http/message/util/headers
         net/http/message/util/message
         net/http/wire/util/buffer
         net/http/ws/util/utf8
         net/http/ws/util/frame
         net/http/ws/util/handshake)

;; ---- UTF-8

(define (valid? bs) (utf8-valid? bs))

(test-case "utf8: valid text, at the boundaries of every length"
  (for ([s (list "" "a" "\u7F" "\u80" "\u7FF" "\u800" "퟿" "" "￿" "\U10000" "\U10FFFF"
                 "κόσμε" "Hello-µ@ßöäüàá-UTF-8!!")])
    (check-true (valid? (string->bytes/utf-8 s)) s)))

(test-case "utf8: invalid bytes: overlong forms, surrogates, past U+10FFFF, bad leads and continuations"
  (for ([bs (list #"\x80" #"\xBF" #"\xC0\x80" #"\xC1\xBF" #"\xE0\x80\x80" #"\xE0\x9F\xBF" #"\xED\xA0\x80" #"\xED\xBF\xBF"
                  #"\xF0\x80\x80\x80" #"\xF0\x8F\xBF\xBF" #"\xF4\x90\x80\x80" #"\xF5\x80\x80\x80" #"\xFF" #"\xFE"
                  #"\xC2\x41" #"\xE1\x80\x41" #"\xCE\xBA\xE1\xBD\xB9\xCF\x83\xCE\xBC\xCE\xB5\xED\xA0\x80\x65\x64\x69\x74\x65\x64")])
    (check-false (valid? bs) (format "~s" bs))))

(test-case "utf8: a character cut at the end is incomplete, not invalid"
  (for ([bs (list #"\xC2" #"\xE2\x82" #"\xF0\x9F\x98")])
    (define s (utf8-step 0 bs))
    (check-not-false s)
    (check-false (utf8-complete? s))))

(test-case "utf8: fed at every split point and byte by byte, the same verdict; agrees with Racket's decoder on random bytes"
  (define r (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator r]) (random-seed 6455))
  (define samples
    (append (list (string->bytes/utf-8 "aµ€😀z") #"\xED\xA0\x80" #"\xF4\x90\x80\x80")
            (for/list ([k 3000])
              (define n (random 1 12 r))
              (apply bytes (for/list ([i n])
                             (define x (random 0 8 r))
                             ;; bias towards lead and continuation bytes
                             (cond [(< x 3) (random #x80 #xC0 r)] [(< x 6) (random #xC0 #x100 r)] [else (random 0 #x80 r)]))))))
  (for ([bs (in-list samples)])
    (define racket-ok? (with-handlers ([exn:fail:contract? (lambda (e) #f)]) (bytes->string/utf-8 bs) #t))
    (check-equal? (valid? bs) racket-ok? (format "~s" bs))
    (for ([k (in-range (add1 (bytes-length bs)))])
      (define s1 (utf8-step 0 bs 0 k))
      (define s2 (and s1 (utf8-step s1 bs k)))
      (check-equal? (and s2 (utf8-complete? s2)) (valid? bs)))
    (define bytewise (for/fold ([s 0]) ([b (in-bytes bs)]) (and s (utf8-step s (bytes b)))))
    (check-equal? (and bytewise (utf8-complete? bytewise)) (valid? bs))))

(test-case "utf8: the first invalid byte is found at once, before the rest arrives"
  (check-false (utf8-step 0 #"abc\xC0"))
  (check-false (utf8-step 0 #"\xED\xA0"))
  (check-false (utf8-step 0 #"\xF4\x90")))

;; ---- frames

(define hello #"Hello")
(define key #"\x37\xfa\x21\x3d")

(test-case "frames: the examples of RFC 6455 §5.7, written and parsed"
  (define examples
    (list (list #t ws-opcode-text hello #f #"\x81\x05Hello")
          (list #t ws-opcode-text hello key #"\x81\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58")
          (list #f ws-opcode-text #"Hel" #f #"\x01\x03Hel")
          (list #t ws-opcode-continuation #"lo" #f #"\x80\x02lo")
          (list #t ws-opcode-ping hello #f #"\x89\x05Hello")
          (list #t ws-opcode-pong hello key #"\x8a\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58")
          (list #t ws-opcode-binary (make-bytes 256 7) #f (bytes-append #"\x82\x7E\x01\x00" (make-bytes 256 7)))
          (list #t ws-opcode-binary (make-bytes 65536 7) #f (bytes-append #"\x82\x7F\x00\x00\x00\x00\x00\x01\x00\x00" (make-bytes 65536 7)))))
  (for ([ex (in-list examples)])
    (define-values (fin? op payload k wire) (apply values ex))
    (check-equal? (ws-frame->bytes fin? op payload #:mask k) wire)
    (define-values (h size) (ws-parse-frame-header wire))
    (check-equal? (ws-frame-header-fin? h) fin?)
    (check-equal? (ws-frame-header-opcode h) op)
    (check-equal? (ws-frame-header-mask h) k)
    (check-equal? (ws-frame-header-length h) (bytes-length payload))
    (define body (subbytes wire size))
    (when k (ws-mask! body 0 (bytes-length body) k))
    (check-equal? body payload)
    ;; a header cut anywhere is not parsed
    (for ([cut (in-range size)])
      (define-values (h2 size2) (ws-parse-frame-header wire 0 cut))
      (check-false h2)
      (check-equal? size2 0))))

(test-case "frames: length forms at their limits; RSV bits and reserved opcodes are reported as sent"
  (for ([n '(0 125 126 65535 65536)])
    (define wire (ws-frame->bytes #t ws-opcode-binary (make-bytes n)))
    (define-values (h size) (ws-parse-frame-header wire))
    (check-equal? (ws-frame-header-length h) n)
    (check-equal? size (cond [(< n 126) 2] [(< n 65536) 4] [else 10])))
  (define-values (h size) (ws-parse-frame-header #"\xF3\x00"))
  (check-equal? (ws-frame-header-rsv h) 7)
  (check-equal? (ws-frame-header-opcode h) 3)
  (define-values (h64 s64) (ws-parse-frame-header #"\x82\x7F\x80\x00\x00\x00\x00\x00\x00\x00"))
  (check-equal? (ws-frame-header-length h64) (expt 2 63)))

(test-case "frames: masking at any key offset is the same as masking all at once"
  (define data (apply bytes (for/list ([i 37]) (modulo (* i 31) 256))))
  (define whole (bytes-copy data))
  (ws-mask! whole 0 37 key)
  (for ([cut (in-range 38)])
    (define parts (bytes-copy data))
    (ws-mask! parts 0 cut key 0)
    (ws-mask! parts cut 37 key cut)
    (check-equal? parts whole)))

(test-case "close payloads: codes, reasons, and what may be sent"
  (for ([code '(1000 1001 1002 1003 1007 1008 1009 1010 1011 1012 1013 1014 3000 3999 4000 4999)])
    (check-true (ws-close-code-sendable? code))
    (define-values (c r) (ws-parse-close-payload (ws-close-payload code #"why")))
    (check-equal? c code)
    (check-equal? r #"why"))
  (for ([code '(0 999 1004 1005 1006 1015 1016 1100 2000 2999 5000 65535)])
    (check-false (ws-close-code-sendable? code))
    (define-values (c r) (ws-parse-close-payload (integer->integer-bytes code 2 #f #t)))
    (check-equal? c 'bad-code))
  (define-values (c0 r0) (ws-parse-close-payload #""))
  (check-equal? (list c0 r0) '(1005 #""))
  (define-values (c1 r1) (ws-parse-close-payload #"\x03"))
  (check-equal? c1 'bad-length)
  (define-values (c2 r2) (ws-parse-close-payload #"\x03\xE8\xED\xA0\x80"))
  (check-equal? c2 'bad-utf8)
  (check-equal? (ws-close-payload #f) #""))

;; ---- handshake

(define (head method fields #:version [version 'http/1.1])
  (http-request-head method #"/chat" version (make-http-headers fields)))

(define good-fields
  '((#"Host" . #"server.example.com")
    (#"Upgrade" . #"websocket")
    (#"Connection" . #"Upgrade")
    (#"Sec-WebSocket-Key" . #"dGhlIHNhbXBsZSBub25jZQ==")
    (#"Origin" . #"http://example.com")
    (#"Sec-WebSocket-Protocol" . #"chat, superchat")
    (#"Sec-WebSocket-Version" . #"13")))

(define (replace fields name value)
  (for/list ([f (in-list fields)]) (if (equal? (car f) name) (cons name value) f)))
(define (without fields name) (filter (lambda (f) (not (equal? (car f) name))) fields))

(test-case "handshake: the RFC 6455 §1.3 key and accept value; the request of §1.2"
  (check-equal? (websocket-accept-value #"dGhlIHNhbXBsZSBub25jZQ==") #"s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
  (define hs (websocket-handshake-check (head #"GET" good-fields)))
  (check-true (ws-handshake? hs))
  (check-equal? (ws-handshake-protocols hs) '(#"chat" #"superchat"))
  (check-equal? (ws-handshake-origin hs) #"http://example.com")
  (check-equal? (websocket-response-headers hs #:protocol #"chat")
                '((#"Upgrade" . #"websocket") (#"Connection" . #"Upgrade")
                  (#"Sec-WebSocket-Accept" . #"s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") (#"Sec-WebSocket-Protocol" . #"chat")))
  (check-exn exn:fail:contract? (lambda () (websocket-response-headers hs #:protocol #"other"))))

(test-case "handshake: tokens are matched without case, in lists, over several field lines"
  (define fields (append (replace (replace (without good-fields #"Sec-WebSocket-Protocol") #"Upgrade" #"h2c, WebSocket")
                                  #"Connection" #"keep-alive, UPGRADE")
                         '((#"Sec-WebSocket-Protocol" . #"a") (#"Sec-WebSocket-Protocol" . #"b, c")
                           (#"Sec-WebSocket-Extensions" . #"permessage-deflate; client_max_window_bits"))))
  (define hs (websocket-handshake-check (head #"GET" fields)))
  (check-true (ws-handshake? hs))
  (check-equal? (ws-handshake-protocols hs) '(#"a" #"b" #"c"))
  (check-equal? (ws-handshake-extensions hs) '(#"permessage-deflate; client_max_window_bits"))
  ;; extensions are never accepted
  (check-false (assoc #"Sec-WebSocket-Extensions" (websocket-response-headers hs))))

(test-case "handshake: failures and their responses"
  (define (fails fields #:method [method #"GET"] #:version [version 'http/1.1])
    (define r (websocket-handshake-check (head method fields #:version version)))
    (check-true (ws-handshake-failure? r))
    (list (ws-handshake-failure-status r) (ws-handshake-failure-headers r)))
  (check-equal? (car (fails (without good-fields #"Upgrade"))) 426)
  (check-equal? (car (fails (replace good-fields #"Upgrade" #"h2c"))) 426)
  (check-equal? (car (fails good-fields #:method #"POST")) 400)
  (check-equal? (car (fails good-fields #:version 'http/1.0)) 400)
  (check-equal? (car (fails (replace good-fields #"Connection" #"keep-alive"))) 400)
  (check-equal? (fails (replace good-fields #"Sec-WebSocket-Version" #"8")) '(426 ((#"Sec-WebSocket-Version" . #"13"))))
  (check-equal? (car (fails (without good-fields #"Sec-WebSocket-Version"))) 426)
  (check-equal? (car (fails (append good-fields '((#"Sec-WebSocket-Version" . #"13"))))) 426)
  (check-equal? (car (fails (without good-fields #"Sec-WebSocket-Key"))) 400)
  (check-equal? (car (fails (append good-fields '((#"Sec-WebSocket-Key" . #"dGhlIHNhbXBsZSBub25jZQ=="))))) 400)
  (for ([k (list #"dGhlIHNhbXBsZSBub25jZQ" #"dGhlIHNhbXBsZSBub25jZQ=" #"dGhlIHNhbXBsZSBub25jZR==" #"dGhlIHNhbXBsZSBub25jZ*=="
                 #"dGhlIHNhbXBsZSBub25jZQ===" #"")])
    (check-equal? (car (fails (replace good-fields #"Sec-WebSocket-Key" k))) 400 (format "~s" k))))

(test-case "handshake: a client's request passes the server's check"
  (define fields (cons '(#"Host" . #"h") (websocket-request-headers (make-bytes 16 200) #:protocols '(#"x" #"y") #:origin #"o")))
  (define hs (websocket-handshake-check (head #"GET" fields)))
  (check-true (ws-handshake? hs))
  (check-equal? (ws-handshake-protocols hs) '(#"x" #"y"))
  (check-true (websocket-key-valid? (ws-handshake-key hs))))
