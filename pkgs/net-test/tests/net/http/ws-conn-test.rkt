#lang racket/base
;; net/http/ws/util/conn: a server engine and a client engine run against each other, and a server
;; engine fed crafted frames: messages, fragmentation, control frames, the closing handshake, every
;; check that fails the connection (each also fed byte by byte), limits, timers, random splits.
(require rackunit
         racket/list
         net/http/wire/util/buffer
         net/http/ws/util/config
         net/http/ws/util/frame
         net/http/ws/util/conn)

;; deterministic mask keys for clients
(define (counter-keys)
  (define n 0)
  (lambda () (set! n (add1 n)) (integer->integer-bytes (modulo (* n 2654435761) 4294967296) 4 #f #t)))

(define (client [config default-ws-config] [now 0]) (make-ws-conn 'client config now #:mask-key (counter-keys)))
(define (server [config default-ws-config] [now 0]) (make-ws-conn 'server config now))

;; feed bs to c in one piece (or in pieces of the given sizes); the events, and the bytes left over
(define (feed c bs [now 0] #:pieces [pieces #f])
  (define sizes (or pieces (list (bytes-length bs))))
  (let loop ([pending #""] [rest bs] [sizes sizes] [events '()])
    (cond
      [(and (null? sizes) (zero? (bytes-length rest)))
       (values events pending)]
      [else
       (define k (if (null? sizes) (bytes-length rest) (min (car sizes) (bytes-length rest))))
       (define buf (bytes-append pending (subbytes rest 0 k)))
       (define-values (evs next) (ws-conn-receive! c buf 0 (bytes-length buf) now))
       (loop (subbytes buf next) (subbytes rest k) (if (null? sizes) '() (cdr sizes)) (append events evs))])))

(define (events-of c bs [now 0] #:pieces [pieces #f])
  (define-values (evs left) (feed c bs now #:pieces pieces))
  evs)

;; move a's output to b; b's events
(define (pump a b [now 0])
  (events-of b (ws-conn-take-output! a) now))

;; the frames in bs, as (list fin? opcode payload), unmasking
(define (frames bs)
  (let loop ([i 0] [acc '()])
    (define-values (h size) (ws-parse-frame-header bs i (bytes-length bs)))
    (cond
      [(not h) (reverse acc)]
      [else
       (define s (+ i size))
       (define e (+ s (ws-frame-header-length h)))
       (define p (subbytes bs s e))
       (when (ws-frame-header-mask h) (ws-mask! p 0 (bytes-length p) (ws-frame-header-mask h)))
       (loop e (cons (list (ws-frame-header-fin? h) (ws-frame-header-opcode h) p) acc))])))

(define (close-code-of-output c)
  (define fs (frames (ws-conn-take-output! c)))
  (define cl (findf (lambda (f) (= (cadr f) ws-opcode-close)) fs))
  (and cl (if (>= (bytes-length (caddr cl)) 2) (integer-bytes->integer (caddr cl) #f #t 0 2) 'none)))

;; a frame as a client sends it (masked)
(define mkey #"\x11\x22\x33\x44")
(define (cf op payload #:fin? [fin? #t] #:rsv [rsv 0])
  (define bs (ws-frame->bytes fin? op payload #:mask mkey))
  (bytes-set! bs 0 (bitwise-ior (bytes-ref bs 0) (arithmetic-shift rsv 4)))
  bs)

;; ---- messages

(test-case "messages both ways: text, binary, empty, large, Unicode"
  (define s (server))
  (define c (client))
  (ws-conn-send! c 'text "héllo 😀")
  (ws-conn-send! c 'binary #"\0\1\2")
  (ws-conn-send! c 'text "")
  (ws-conn-send! c 'binary (make-bytes 70000 9))
  (check-equal? (pump c s) (list (ws-message 'text "héllo 😀") (ws-message 'binary #"\0\1\2") (ws-message 'text "")
                                 (ws-message 'binary (make-bytes 70000 9))))
  (ws-conn-send! s 'text #"from the server")
  (check-equal? (pump s c) (list (ws-message 'text "from the server")))
  ;; frames from the client are masked, from the server not
  (ws-conn-send! c 'binary #"m")
  (define-values (h1 _1) (ws-parse-frame-header (ws-conn-take-output! c)))
  (check-not-false (ws-frame-header-mask h1))
  (ws-conn-send! s 'binary #"u")
  (define-values (h2 _2) (ws-parse-frame-header (ws-conn-take-output! s)))
  (check-false (ws-frame-header-mask h2)))

(test-case "text delivered as bytes with #:text 'bytes"
  (define s (server (make-ws-config #:text 'bytes)))
  (define c (client))
  (ws-conn-send! c 'text "abc")
  (check-equal? (pump c s) (list (ws-message 'text #"abc"))))

(test-case "fragmentation: fragment-size, #:fin? #f across calls, a character split between fragments, pings in between"
  (define s (server))
  (define c (client (make-ws-config #:fragment-size 3)))
  (ws-conn-send! c 'binary #"abcdefgh")
  (define out (ws-conn-take-output! c))
  (check-equal? (map (lambda (f) (list (car f) (cadr f))) (frames out)) '((#f 2) (#f 0) (#t 0)))
  (check-equal? (events-of s out) (list (ws-message 'binary #"abcdefgh")))
  (define c2 (client))
  (define euro (string->bytes/utf-8 "€"))
  (ws-conn-send! c2 'text (bytes-append #"x" (subbytes euro 0 1)) #:fin? #f)
  (ws-conn-ping! c2 #"p")
  (ws-conn-send! c2 'text (subbytes euro 1 2) #:fin? #f)
  (check-exn exn:fail:contract? (lambda () (ws-conn-send! c2 'binary #"no")))
  (ws-conn-send! c2 'text (subbytes euro 2))
  (check-equal? (pump c2 s) (list (ws-ping #"p") (ws-message 'text "x€")))
  ;; the server answered the ping
  (check-equal? (frames (ws-conn-take-output! s)) (list (list #t ws-opcode-pong #"p"))))

(test-case "sending: contract errors for bad text, bad control payloads, after close"
  (define c (client))
  (check-exn exn:fail:contract? (lambda () (ws-conn-send! c 'text #"\xFF")))
  (check-exn exn:fail:contract? (lambda () (ws-conn-send! c 'text #"\xE2\x82")))
  (check-exn exn:fail:contract? (lambda () (ws-conn-ping! c (make-bytes 126))))
  (check-exn exn:fail:contract? (lambda () (ws-conn-close! c 0 #:code 1005)))
  (check-exn exn:fail:contract? (lambda () (ws-conn-close! c 0 #:reason (make-string 124 #\a))))
  (ws-conn-close! c 0)
  (check-exn exn:fail:contract? (lambda () (ws-conn-send! c 'text "late"))))

;; ---- control frames and closing

(test-case "ping, pong: a ping is answered with the same payload; a pong is reported"
  (define s (server))
  (check-equal? (events-of s (bytes-append (cf ws-opcode-ping (make-bytes 125 1)) (cf ws-opcode-pong #"u")))
                (list (ws-ping (make-bytes 125 1)) (ws-pong #"u")))
  (check-equal? (frames (ws-conn-take-output! s)) (list (list #t ws-opcode-pong (make-bytes 125 1)))))

(test-case "closing started by the client: the server echoes the code and closes; both clean"
  (define s (server))
  (define c (client))
  (ws-conn-close! c 0 #:code 1001 #:reason "going")
  (check-eq? (ws-conn-state c) 'closing)
  (check-equal? (pump c s) (list (ws-closed 1001 "going" #t)))
  (check-eq? (ws-conn-state s) 'closed)
  (check-equal? (pump s c) (list (ws-closed 1001 "" #t)))
  (check-eq? (ws-conn-state c) 'closed))

(test-case "closing started by the server; a Close without a code is answered without one (1005)"
  (define s (server))
  (define c (client))
  (ws-conn-close! s 0 #:code #f)
  (check-equal? (pump s c) (list (ws-closed 1005 "" #t)))
  (define echo (ws-conn-take-output! c))
  (check-equal? (frames echo) (list (list #t ws-opcode-close #"")))
  (check-equal? (events-of s echo) (list (ws-closed 1005 "" #t))))

(test-case "while closing: messages still arrive, pings are not answered, nothing is sent; after closed input is ignored"
  (define s (server))
  (ws-conn-close! s 0)
  (ws-conn-take-output! s)
  (check-equal? (events-of s (bytes-append (cf ws-opcode-text #"late") (cf ws-opcode-ping #"p")))
                (list (ws-message 'text "late") (ws-ping #"p")))
  (check-false (ws-conn-output-pending? s))
  (check-equal? (events-of s (cf ws-opcode-close (ws-close-payload 1000))) (list (ws-closed 1000 "" #t)))
  (check-false (ws-conn-output-pending? s))
  (define-values (evs next) (ws-conn-receive! s (cf ws-opcode-text #"after") 0 9 0))
  (check-equal? evs '())
  (check-equal? next 9))

;; ---- failures

(define violations
  ;; name, bytes from the client, expected close code
  (list
   (list "RSV1 set" (cf ws-opcode-text #"x" #:rsv 4) 1002)
   (list "RSV3 set on a ping" (cf ws-opcode-ping #"" #:rsv 1) 1002)
   (list "opcode 3" (cf 3 #"") 1002)
   (list "opcode 11" (cf 11 #"") 1002)
   (list "unmasked frame" (ws-frame->bytes #t ws-opcode-text #"x") 1002)
   (list "fragmented ping" (cf ws-opcode-ping #"" #:fin? #f) 1002)
   (list "126-byte ping" (cf ws-opcode-ping (make-bytes 126)) 1002)
   (list "126-byte close" (cf ws-opcode-close (bytes-append #"\x03\xE8" (make-bytes 124 97))) 1002)
   (list "continuation first" (cf ws-opcode-continuation #"x") 1002)
   (list "text inside a fragmented message" (bytes-append (cf ws-opcode-text #"a" #:fin? #f) (cf ws-opcode-text #"b")) 1002)
   (list "64-bit length with the top bit" (bytes-append #"\x82\xFF\x80\x00\x00\x00\x00\x00\x00\x00" mkey) 1002)
   (list "invalid UTF-8 in one frame" (cf ws-opcode-text #"ok\xC0\x80") 1007)
   (list "surrogate in text" (cf ws-opcode-text #"\xED\xA0\x80") 1007)
   (list "text ending inside a character" (cf ws-opcode-text #"\xE2\x82") 1007)
   (list "invalid UTF-8 in the first fragment, rest never sent" (cf ws-opcode-text #"\xF5" #:fin? #f) 1007)
   (list "1-byte close" (cf ws-opcode-close #"\x03") 1002)
   (list "close code 999" (cf ws-opcode-close (integer->integer-bytes 999 2 #f #t)) 1002)
   (list "close code 1005" (cf ws-opcode-close (integer->integer-bytes 1005 2 #f #t)) 1002)
   (list "close code 1006" (cf ws-opcode-close (integer->integer-bytes 1006 2 #f #t)) 1002)
   (list "close code 2999" (cf ws-opcode-close (integer->integer-bytes 2999 2 #f #t)) 1002)
   (list "close code 5000" (cf ws-opcode-close (integer->integer-bytes 5000 2 #f #t)) 1002)
   (list "close reason not UTF-8" (cf ws-opcode-close #"\x03\xE8\xFF") 1007)))

(define small (make-ws-config #:max-frame 100 #:max-message 250 #:max-fragments 4))

(define limit-violations
  (list
   (list "frame over max-frame" (cf ws-opcode-binary (make-bytes 101)) 1009)
   (list "message over max-message" (apply bytes-append (cf ws-opcode-binary (make-bytes 100) #:fin? #f)
                                           (cf ws-opcode-continuation (make-bytes 100) #:fin? #f)
                                           (list (cf ws-opcode-continuation (make-bytes 51))))
         1009)
   (list "more than max-fragments frames" (apply bytes-append (append (for/list ([i 4]) (cf (if (= i 0) 1 0) #"a" #:fin? #f))
                                                                     (list (cf 0 #"a"))))
         1009)))

(test-case "every violation fails the connection with its code, in one piece and byte by byte"
  (for ([v (in-list (append (map (lambda (v) (cons default-ws-config v)) violations)
                            (map (lambda (v) (cons small v)) limit-violations)))])
    (define-values (cfg name bs code) (apply values v))
    (for ([pieces (list #f (make-list (bytes-length bs) 1))])
      (define s (server cfg))
      (define evs (events-of s bs #:pieces pieces))
      (define last-ev (and (pair? evs) (last evs)))
      (check-true (ws-closed? last-ev) name)
      (when (ws-closed? last-ev)
        (check-equal? (ws-closed-code last-ev) code name)
        (check-false (ws-closed-clean? last-ev) name))
      (check-eq? (ws-conn-state s) 'closed name)
      (check-equal? (close-code-of-output s) code name))))

(test-case "limits: exactly at max-frame, max-message and max-fragments is accepted"
  (define s (server small))
  (check-equal? (events-of s (cf ws-opcode-binary (make-bytes 100))) (list (ws-message 'binary (make-bytes 100))))
  (define at-limit (bytes-append (cf 2 (make-bytes 100) #:fin? #f) (cf 0 (make-bytes 100) #:fin? #f)
                                 (cf 0 (make-bytes 25) #:fin? #f) (cf 0 (make-bytes 25))))
  (check-equal? (events-of s at-limit) (list (ws-message 'binary (make-bytes 250))))
  (check-eq? (ws-conn-state s) 'open))

(test-case "invalid UTF-8 is found inside a frame before the frame ends"
  (define s (server))
  (define bs (cf ws-opcode-text (bytes-append #"good" #"\xFF" (make-bytes 50 97))))
  ;; the header (6 bytes) and 5 payload bytes reach the bad byte
  (define evs (events-of s (subbytes bs 0 11)))
  (check-equal? (map ws-closed-code evs) '(1007)))

(test-case "a failure after a Close was sent does not send another"
  (define s (server))
  (ws-conn-close! s 0)
  (ws-conn-take-output! s)
  (check-equal? (map ws-closed-code (events-of s (cf 3 #""))) '(1002))
  (check-false (ws-conn-output-pending? s)))

(test-case "input ends: 1006, not clean"
  (define s (server))
  (check-equal? (ws-conn-eof! s 0) (list (ws-closed 1006 "the connection ended without a Close" #f)))
  (check-equal? (ws-conn-eof! s 0) '()))

;; ---- timers

(test-case "timers: ping after the interval of silence, again later; idle timeout; deadlines"
  (define s (server (make-ws-config #:ping-interval 10 #:idle-timeout 25) 0))
  (check-equal? (ws-conn-next-deadline s 0) 10000)
  (check-equal? (ws-conn-timeout! s 9999) '())
  (check-false (ws-conn-output-pending? s))
  (check-equal? (ws-conn-timeout! s 10000) '())
  (check-equal? (map cadr (frames (ws-conn-take-output! s))) (list ws-opcode-ping))
  (check-equal? (ws-conn-next-deadline s 10000) 20000)
  ;; receiving anything moves both timers
  (events-of s (cf ws-opcode-pong #"1") 15000)
  (check-equal? (ws-conn-next-deadline s 15000) 25000)
  (ws-conn-timeout! s 25000)
  (ws-conn-timeout! s 35000)
  (check-equal? (ws-conn-timeout! s 40000) (list (ws-closed 1006 "nothing received for 25 s" #f)))
  (check-eq? (ws-conn-state s) 'closed)
  (check-false (ws-conn-next-deadline s 40000)))

(test-case "timers: no ping or idle timer when turned off; close timeout"
  (define s (server (make-ws-config #:ping-interval #f #:idle-timeout #f #:close-timeout 2) 0))
  (check-false (ws-conn-next-deadline s 0))
  (ws-conn-close! s 1000)
  (check-equal? (ws-conn-next-deadline s 1000) 3000)
  (check-equal? (ws-conn-timeout! s 2999) '())
  (check-equal? (ws-conn-timeout! s 3000) (list (ws-closed 1006 "no Close from the peer in time" #f))))

;; ---- random splits

(test-case "a long stream from a client, split at random 300 times, gives the same events as in one piece"
  (define r (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator r]) (random-seed 6455))
  (define c (client (make-ws-config #:fragment-size 7)))
  (for ([i 40])
    (case (modulo i 5)
      [(0) (ws-conn-send! c 'text (make-string (random 0 30 r) #\é))]
      [(1) (ws-conn-send! c 'binary (make-bytes (random 0 300 r) i))]
      [(2) (ws-conn-ping! c (make-bytes (random 0 126 r) i))]
      [(3) (ws-conn-send! c 'text "ab€" #:fin? #f) (ws-conn-pong! c #"x") (ws-conn-send! c 'text "😀")]
      [else (ws-conn-send! c 'binary #"")]))
  (ws-conn-close! c 0 #:code 4000 #:reason "done")
  (define stream (ws-conn-take-output! c))
  (define whole (events-of (server) stream))
  (check-equal? (length whole) 49)
  (check-equal? (last whole) (ws-closed 4000 "done" #t))
  (for ([k 300])
    (define pieces (let loop ([left (bytes-length stream)] [acc '()])
                     (if (<= left 0) (reverse acc) (let ([n (random 1 (min 200 (add1 left)) r)]) (loop (- left n) (cons n acc))))))
    (check-equal? (events-of (server) stream #:pieces pieces) whole)))
