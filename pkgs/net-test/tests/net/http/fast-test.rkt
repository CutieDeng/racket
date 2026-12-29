#lang racket/base
;; The fast lane (README "H13"): wire/util/scan.rkt, fast/util/fast.rkt, the server's fast batch.
;;  - differential: every head the scanner accepts, the full parser accepts with the same length,
;;    method, target and version; over base heads, their prefixes and seeded random mutations;
;;  - engine: http1-conn-answered-outside!;
;;  - end to end: http-serve with #:fast; what the fast lane declines or cannot take goes the full
;;    way, in order, with the full engine's timeouts and counters. Each of these tests runs with a
;;    thread per connection, with an event loop that takes a connection at every wait (#:event-loop
;;    0, README "H19"), and with 2 such loops in parallel threads (#:loops 2, "H20").
;; Prints one datum with the counts at the end.

(require rackunit
         racket/tcp
         net/http/wire/util/scan
         net/http/wire/util/head-match
         net/http/wire/util/parser
         net/http/wire/util/limits
         net/http/message/util/message
         net/http/conn/util/conn
         (only-in net/http/fast/util/fast fast-answer! make-wbuf wbuf-bs wbuf-n wbuf-reset!)
         racket/port
         net/http/server/component/server
         net/http/server/component/clock
         net/http-server)

;; ---- differential

(define bases
  (list #"GET / HTTP/1.1\r\nHost: a\r\n\r\n"
        #"GET /b/1024 HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n"
        #"GET /b/1024?x=1&y HTTP/1.1\r\nHost: example.com:8080\r\nUser-Agent: t/1\r\nAccept: */*\r\n\r\n"
        #"\r\n\r\nGET /x HTTP/1.1\r\nhost: a.b\r\nconnection: Close\r\n\r\n"
        #"GET /y HTTP/1.0\r\nHost: h\r\nConnection: keep-alive\r\n\r\n"
        #"HEAD /z HTTP/1.1\r\nHost: h\r\nX-A:  v  \r\nX-B:\r\n\r\n"
        #"DELETE /q/r HTTP/1.1\r\nHost: h\r\nCookie: a=b; c=d\r\nAuthorization: Bearer x\r\n\r\n"
        #"GET /c HTTP/1.1\r\nHost: h\r\nConnection: keep-alive\r\nConnection: keep-alive\r\n\r\n"
        #"POST /p HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\nabc"
        #"GET /u HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        #"GET /e HTTP/1.1\r\nHost: h\r\nHost: h\r\n\r\n"
        #"GET /f HTTP/1.1\r\nX: y\r\n\r\n"
        #"GET http://h/ HTTP/1.1\r\nHost: h\r\n\r\n"
        #"CONNECT /b/3 HTTP/1.1\r\nHost: h\r\n\r\n"
        #"CONNECT h:80 HTTP/1.1\r\nHost: h\r\n\r\n"
        #"CONNEXT /b/3 HTTP/1.1\r\nHost: h\r\n\r\n"))

(define interesting (bytes 13 10 32 9 58 0 128 65 47 63 127 44))

(define (mutate rng bs)
  (define n (bytes-length bs))
  (define i (random n rng))
  (define b (bytes-ref interesting (random (bytes-length interesting) rng)))
  (case (random 3 rng)
    [(0) (let ([c (bytes-copy bs)]) (bytes-set! c i b) c)]
    [(1) (bytes-append (subbytes bs 0 i) (subbytes bs (add1 i)))]
    [else (bytes-append (subbytes bs 0 i) (bytes b) (subbytes bs i))]))

(define limits default-http-limits)

;; 'accepted, 'more or 'other; a failure for an accepted head the parser does not take the same way
(define (check-one bs)
  (define v (make-rview))
  (define r (scan-request-head! v bs 0 (bytes-length bs) limits))
  (cond
    [(fixnum? r)
     (define-values (head used)
       (with-handlers ([exn:fail? (lambda (e) (values e 0))]) (http1-parse-request-head bs 0 (bytes-length bs) limits)))
     (check-true (http-request-head? head) (format "parser rejects what the scanner accepts: ~s" bs))
     (when (http-request-head? head)
       (check-equal? used r (format "length: ~s" bs))
       (check-equal? (subbytes bs (rview-ms v) (rview-me v)) (http-request-head-method head) (format "method: ~s" bs))
       (check-equal? (subbytes bs (rview-ts v) (rview-te v)) (http-request-head-target head) (format "target: ~s" bs))
       (check-equal? (rview-version v) (http-request-head-version head) (format "version: ~s" bs)))
     'accepted]
    [else r]))

(define counts (make-hasheq))
(define (count! k) (hash-update! counts k add1 0))

(test-case "scanner: base heads and their prefixes"
  (for ([bs bases])
    (count! (check-one bs))
    (for ([k (in-range (bytes-length bs))])
      (define r (check-one (subbytes bs 0 k)))
      (check-not-eq? r 'accepted (format "accepted a strict prefix ~s" (subbytes bs 0 k)))
      (count! r))))

(test-case "scanner: expected answers"
  (define (scan bs) (let ([v (make-rview)]) (values (scan-request-head! v bs 0 (bytes-length bs) limits) v)))
  (define-values (r1 v1) (scan (list-ref bases 1)))
  (check-true (fixnum? r1))
  (check-true (rview-keep-alive? v1))
  (define-values (r3 v3) (scan (list-ref bases 3)))
  (check-true (fixnum? r3))
  (check-false (rview-keep-alive? v3))
  (define-values (r4 v4) (scan (list-ref bases 4)))
  (check-true (rview-keep-alive? v4))
  (define-values (r10 v10) (scan #"GET / HTTP/1.0\r\nHost: h\r\n\r\n"))
  (check-true (fixnum? r10))
  (check-false (rview-keep-alive? v10))
  (define-values (r2 v2) (scan (list-ref bases 2)))
  (check-equal? (subbytes (rview-bs v2) (rview-ts v2) (rview-pe v2)) #"/b/1024")
  (for ([k '(8 9 10 11 12 13 14)])
    (define-values (r v) (scan (list-ref bases k)))
    (check-eq? r 'other (format "base ~a" k)))
  (define-values (r15 v15) (scan (list-ref bases 15)))
  (check-true (fixnum? r15)))

;; the names come from the table that the scanner's matcher is generated from
(test-case "scanner: field classes, in any spelling"
  (define (answer name value)
    (define bs (bytes-append #"GET / HTTP/1.1\r\nHost: h\r\n" name #": " value #"\r\n\r\n"))
    (define r (check-one bs))
    (count! r)
    r)
  (define (spellings name)
    (define s (bytes->string/latin-1 name))
    (map string->bytes/latin-1 (list s (string-upcase s) (string-titlecase s))))
  (check-equal? (length field-classes) 6)
  (for* ([c field-classes] [name (spellings (car c))])
    (case (cdr c)
      [(special host) (check-eq? (answer name #"1") 'other (format "~s" name))]
      [(connection)
       (for ([v '(#"keep-alive" #"Keep-Alive" #"KEEP-ALIVE" #"close" #"Close")])
         (check-eq? (answer name v) 'accepted (format "~s: ~s" name v)))
       (for ([v '(#"" #"keep-aliv" #"keep-alivee" #"keep-alive, close" #"keep\ralive" #"clos" #"upgrade")])
         (check-eq? (answer name v) 'other (format "~s: ~s" name v)))])
    ;; one byte less or more is another name, which does not matter to the scanner
    (check-eq? (answer (subbytes name 1) #"1") 'accepted)
    (check-eq? (answer (bytes-append name #"x") #"1") 'accepted)))

(test-case "scanner: Host values"
  (define (answer host) (check-one (bytes-append #"GET / HTTP/1.1\r\nHost:" host #"\r\n\r\n")))
  (for ([h '(#" h" #"h" #" \t h \t" #" a-b.C9" #" h:0" #" h:80" #" h:65535" #" h:00080 ")])
    (check-eq? (answer h) 'accepted (format "~s" h)))
  (for ([h '(#" h:" #" h:65536" #" h:99999" #" h:000080" #" h:8x" #" h:80:80" #" h_x" #" h x" #" [::1]" #" h,i")])
    (check-eq? (answer h) 'other (format "~s" h))))

;; the scanner's operations are unchecked, so it must not look outside [start, end): bytes there
;; that would go on with the head, or end it, change nothing
(test-case "scanner: the bytes outside the range"
  (define v (make-rview))
  (for* ([bs bases] [k (in-range (add1 (bytes-length bs)))] [before '(#"" #"G" #"\r\n")])
    (define s (bytes-length before))
    (define inside (scan-request-head! v (subbytes bs 0 k) 0 k limits))
    (define r (scan-request-head! v (bytes-append before bs #"\r\n\r\n") s (+ s k) limits))
    (check-equal? (if (fixnum? r) (- r s) r) inside (format "~s up to ~a" bs k)))
  (define bs (car bases))
  (define n (bytes-length bs))
  (for ([args (list (list v bs -1 n limits) (list v bs 0 (add1 n) limits) (list v bs 2 1 limits) (list v bs 0 1.0 limits)
                    (list v "GET" 0 1 limits) (list #f bs 0 n limits) (list v bs 0 n #f))])
    (check-exn exn:fail:contract? (lambda () (apply scan-request-head! args)))))

(test-case "scanner: limits"
  (define bs #"GET /abc HTTP/1.1\r\nHost: h\r\nX: 123456\r\n\r\n")
  (define (answer . l) (define r (scan-request-head! (make-rview) bs 0 (bytes-length bs) (apply make-limits l))) (if (fixnum? r) 'accepted r))
  (define (make-limits rl fl hb fc) (make-http-limits #:request-line rl #:field-line fl #:header-bytes hb #:field-count fc))
  ;; request line 17 bytes; field lines 7 and 9; both with CRLF 20; two fields
  (check-eq? (answer 17 9 20 2) 'accepted)
  (check-eq? (answer (expt 2 80) (expt 2 80) (expt 2 80) (expt 2 80)) 'accepted)
  (check-eq? (answer 16 9 20 2) 'other)
  (check-eq? (answer 17 8 20 2) 'other)
  (check-eq? (answer 17 9 19 2) 'other)
  (check-eq? (answer 17 9 20 1) 'other))

(test-case "scanner: seeded mutations"
  (define rng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator rng]) (random-seed 20261221))
  (for* ([bs bases] [k (in-range 2000)])
    (define m (for/fold ([m bs]) ([j (in-range (add1 (random 3 rng)))]) (if (zero? (bytes-length m)) m (mutate rng m))))
    (count! (check-one m))))

;; ---- engine

(test-case "engine: a request answered outside"
  (define e (make-http1-server-conn))
  (check-true (http1-conn-idle? e))
  (http1-conn-answered-outside! e)
  (check-true (http1-conn-idle? e))
  ;; the first request is behind it: the idle deadline is the keep-alive one (60 s), not the header one (10 s)
  (check-equal? (http1-conn-next-deadline e 1000) (+ 1000 60000))
  (define-values (evs next) (http1-conn-receive! e #"GET / HTTP/1.1\r\nHo" 0 18 0))
  (check-false (http1-conn-idle? e))
  (check-exn #rx"not idle" (lambda () (http1-conn-answered-outside! e))))

(test-case "the output buffer: one for large responses is kept as long as they are large"
  (define w (make-wbuf))
  (define v (make-rview))
  (define head (car bases))
  (define-response-head ok 200 ())
  ;; the size of the buffer after a response with n bytes of content
  (define (after n)
    (check-true (fixnum? (fast-answer! (lambda (v out) (fast-respond! out v ok (make-bytes n))) v w
                                       head 0 (bytes-length head) default-http-limits)))
    (check-true (> (wbuf-n w) n))
    (wbuf-reset! w 100000)
    (check-equal? (wbuf-n w) 0)
    (bytes-length (wbuf-bs w)))
  (define kept (after 300000))
  (check-true (>= kept 300000))
  (check-equal? (after 150000) kept)
  (check-true (< (after 10) 100000)))

;; ---- end to end

(define-response-head ok 200 ([#"Content-Type" #"text/plain"]))
(define-response-head nf 404 ())
(define-response-head no-content 204 ())
(define-response-head not-modified 304 ([#"ETag" #"x"]))
(define fast
  (fast-router
   [GET "/b/:n" (lambda (v out s e)
                  (and (range=? (fast-request-bytes v) s e #"3")
                       (fast-respond! out v ok #"abc")))]
   [HEAD "/h" (lambda (v out) (fast-respond! out v ok #"abc"))]
   [GET "/boom" (lambda (v out) (error 'boom "handler failed"))]
   [GET "/raise" (lambda (v out) (raise #f))]
   [GET "/escape" (lambda (v out) (abort-current-continuation (default-continuation-prompt-tag) void))]
   [GET "/204" (lambda (v out) (fast-respond! out v no-content #"dropped"))]
   [GET "/304" (lambda (v out) (fast-respond! out v not-modified #"dropped"))]
   [GET "/any/:x" (lambda (v out s e) (fast-respond! out v ok (subbytes (fast-request-bytes v) s e)))]))

(define routes
  (list (route 'GET "/b/:n" (lambda (req params) (http-response 200 '((#"Content-Type" . #"text/plain")) #"slow")))
        (route 'POST "/b/:n" (lambda (req params)
                               (define n (bytes-length (read-bytes 100 (http-request-body req))))
                               (http-response 201 '() (string->bytes/utf-8 (number->string n)))))))

;; #f: a thread per connection; or the #:loops of the server under test, 0 for the loop without it
(define modes '(#f 0 2))
(define (mode-event-loop mode) (and mode 0))
(define (mode-loops mode) (and mode (> mode 0) mode))
(define loop-mode (make-parameter #f))
(define-syntax-rule (in-all-modes name (mode-name) body ...)
  (for ([mode modes])
    (define mode-name (case mode [(#f) name] [(0) (string-append name " [loop]")] [else (string-append name " [loops]")]))
    (parameterize ([loop-mode mode]) body ...)))
(define-syntax-rule (test-case* name body ...) (in-all-modes name (full-name) (test-case full-name body ...)))

(define servers
  (for/hasheqv ([mode modes])
    (values mode (http-serve #:port 0 #:fast fast #:event-loop (mode-event-loop mode) #:loops (mode-loops mode) #:routes routes #:server-header #"t"))))
(define (srv) (hash-ref servers (loop-mode)))

;; sends each piece (flushed separately, 50 ms apart), then reads until the server closes or 1.5 s
;; pass with nothing: (values bytes closed?)
(define (exchange #:server [s (srv)] #:pause [pause 0.05] . pieces)
  (define-values (in out) (tcp-connect "127.0.0.1" (http-server-port s)))
  (for ([p pieces]) (write-bytes p out) (flush-output out) (sleep pause))
  (define buf (make-bytes 65536))
  (let loop ([acc #""])
    (define r (sync/timeout 1.5 in))
    (define n (and r (read-bytes-avail!* buf in)))
    (cond
      [(not r) (close-output-port out) (values acc #f)]
      [(eof-object? n) (close-output-port out) (values acc #t)]
      [else (loop (bytes-append acc (subbytes buf 0 n)))])))

(define (statuses bs)
  (for/list ([m (regexp-match* #rx#"HTTP/1.1 ([0-9][0-9][0-9]) " bs #:match-select cadr)])
    (string->number (bytes->string/latin-1 m))))

(define e2e 0)
(define-syntax-rule (e2e-case name (piece ...) expected-statuses expected-closed check ...)
  ;; the exchanges of all modes at the same time: they mostly wait
  (let ([results (make-hasheqv)])
    (for-each thread-wait
              (for/list ([mode modes])
                (thread (lambda ()
                          (parameterize ([loop-mode mode])
                            (define-values (bs closed?) (exchange piece ...))
                            (hash-set! results mode (cons bs closed?)))))))
    (test-case* name
      (define bs (car (hash-ref results (loop-mode))))
      (check-equal? (statuses bs) expected-statuses name)
      (check-equal? (cdr (hash-ref results (loop-mode))) expected-closed name)
      (for ([f (list check ...)]) (f bs))
      (set! e2e (add1 e2e)))))

(define (req path [extra #""] #:version [ver #"HTTP/1.1"] #:method [m #"GET"])
  (bytes-append m #" " path #" " ver #"\r\nHost: h\r\n" extra #"\r\n"))
(define (has rx) (lambda (bs) (check-regexp-match rx bs)))
(define (lacks rx) (lambda (bs) (check-false (regexp-match? rx bs) (format "~s in ~s" rx bs))))

(e2e-case "fast: one request, kept open" ((req #"/b/3")) '(200) #f
          (has #rx#"\r\nServer: t\r\nDate: ") (has #rx#"\r\n\r\nabc$"))
(e2e-case "declined by the handler: the routes answer" ((req #"/b/9")) '(200) #f (has #rx#"slow$"))
(e2e-case "no fast clause: the routes, then the handler" ((req #"/x")) '(404) #f)
;; after a request that goes the full way, the engine has already taken the bytes after it
(e2e-case "pipelined: fast, then full for the rest, in order"
          ((bytes-append (req #"/b/3") (req #"/b/3" #"Content-Length: 2\r\n" #:method #"POST") #"xy" (req #"/b/3")))
          '(200 201 200) #f (has #rx#"abc.*\r\n\r\n2.*slow$"))
(e2e-case "fast again on the next read after a full-way request"
          ((bytes-append (req #"/b/3" #"Content-Length: 2\r\n" #:method #"POST") #"xy") (req #"/b/3"))
          '(201 200) #f (has #rx#"\r\n\r\n2.*abc$"))
(e2e-case "head split over two writes: the full way" ((let ([r (req #"/b/3")]) (subbytes r 0 10)) (let ([r (req #"/b/3")]) (subbytes r 10))) '(200) #f
          (has #rx#"slow$"))
(e2e-case "Connection: close: the full way, closed" ((req #"/b/3" #"Connection: close\r\n")) '(200) #t (has #rx#"Connection: close"))
(e2e-case "HTTP/1.0: the full way, closed" ((req #"/b/3" #:version #"HTTP/1.0")) '(200) #t)
(e2e-case "query ignored by fast routing" ((req #"/b/3?q=1")) '(200) #f (has #rx#"abc$"))
(e2e-case "segment with a slash is not the parameter" ((req #"/b/3/x")) '(404) #f)
(e2e-case "content: the full way" ((bytes-append (req #"/b/3" #"Content-Length: 1\r\n" #:method #"POST") #"x")) '(201) #f)
(e2e-case "no Host: the engine answers 400" (#"GET /b/3 HTTP/1.1\r\n\r\n") '(400) #t)
(e2e-case "bare LF: the engine answers 400" (#"GET /b/3 HTTP/1.1\nHost: h\n\n") '(400) #t)
(e2e-case "fast handler raises: earlier answers, then 500, closed" ((bytes-append (req #"/b/3") (req #"/boom"))) '(200 500) #t
          (has #rx#"500 Internal Server Error\r\nServer: t\r\nDate: [^\r]*\r\nConnection: close\r\n"))
(e2e-case "fast handler raises a value that is not an exception: the same" ((bytes-append (req #"/b/3") (req #"/raise"))) '(200 500) #t
          (has #rx#"Connection: close\r\n"))
(e2e-case "fast handler escapes to the default prompt: the same" ((bytes-append (req #"/b/3") (req #"/escape"))) '(200 500) #t
          (has #rx#"Connection: close\r\n"))
(e2e-case "HEAD on a fast clause: Content-Length, no content" ((req #"/h" #:method #"HEAD")) '(200) #f
          (has #rx#"Content-Length: 3\r\n\r\n$"))
(e2e-case "a status without content: neither content nor Content-Length, and the next response follows"
          ((bytes-append (req #"/204") (req #"/304") (req #"/204" #:method #"HEAD") (req #"/b/3"))) '(204 304 404 200) #f
          (lacks #rx#"dropped") (has #rx#"^HTTP/1.1 204 No Content\r\nServer: t\r\nDate: [^\r]*\r\n\r\nHTTP/1.1 304 ")
          (has #rx#"304 Not Modified\r\nETag: x\r\nServer: t\r\nDate: [^\r]*\r\n\r\nHTTP/1.1 404 "))
(e2e-case "CONNECT with a path: the engine answers 400" ((req #"/b/3" #:method #"CONNECT")) '(400) #t)
(e2e-case "HEAD without a fast clause: the routes (GET)" ((req #"/b/3" #:method #"HEAD")) '(200) #f
          (has #rx#"Content-Length: 4\r\n\r\n$"))
(e2e-case "GET with content: the full way" ((bytes-append (req #"/b/3" #"Content-Length: 1\r\n") #"x")) '(200) #f (has #rx#"slow$"))
(e2e-case "another Connection value: the full way" ((req #"/b/3" #"Connection: x-custom\r\n")) '(200) #f (has #rx#"slow$"))
(e2e-case "HTTP/1.0 keep-alive: the full way, kept open" ((req #"/b/3" #"Connection: keep-alive\r\n" #:version #"HTTP/1.0")) '(200) #f
          (has #rx#"Connection: keep-alive\r\n"))
(e2e-case "a parameter is one segment" ((req #"/any/a/b") (req #"/any/ab")) '(404 200) #f (has #rx#"ab$"))
(e2e-case "Upgrade: the full way" ((req #"/b/3" #"Upgrade: x\r\nConnection: Upgrade\r\n")) '(200) #f (has #rx#"slow$"))

(test-case* "stats count fast requests"
  (define before (http-stats-requests (http-server-stats (srv))))
  (define-values (bs closed?) (exchange (bytes-append (req #"/b/3") (req #"/b/3") (req #"/b/9"))))
  (check-equal? (statuses bs) '(200 200 200))
  (check-equal? (- (http-stats-requests (http-server-stats (srv))) before) 3))

(for ([s (in-hash-values servers)]) (http-server-stop! s #:grace 1))

(test-case* "idle timeout runs from the last fast request"
  (define s (http-serve #:port 0 #:fast fast #:event-loop (mode-event-loop (loop-mode)) #:loops (mode-loops (loop-mode)) #:routes routes #:timeouts (make-http-timeouts #:keep-alive 1)))
  ;; requests 0.6 s apart for 1.8 s: each restarts the 1 s idle time, so the connection stays
  (define-values (bs closed?) (exchange #:server s #:pause 0.6 (req #"/b/3") (req #"/b/3") (req #"/b/3") (req #"/b/3")))
  (check-equal? (statuses bs) '(200 200 200 200))
  ;; the Date of the last response is not the first one's (1.8 s later on the same connection)
  (define dates (regexp-match* #rx#"Date: ([^\r]*)\r\n" bs #:match-select cadr))
  (check-not-equal? (car dates) (cadddr dates))
  ;; then nothing: closed about 1 s after the last request, within the 1.5 s read wait
  (check-true closed?)
  (http-server-stop! s #:grace 1))

;; the limit is for the empty lines before one request
(test-case* "an empty line behind every request"
  (define s (http-serve #:port 0 #:fast fast #:event-loop (mode-event-loop (loop-mode)) #:loops (mode-loops (loop-mode))
                        #:limits (make-http-limits #:request-line 40)))
  (define-values (in out) (tcp-connect "127.0.0.1" (http-server-port s)))
  (define answers
    (for/list ([k 60])
      (write-bytes (bytes-append (req #"/b/3") #"\r\n") out) (flush-output out)
      (and (sync/timeout 2 in) (let ([b (read-bytes-avail!* (make-bytes 4096) in)]) (exact-integer? b)))))
  (check-equal? (hash-count (http-stats-errors (http-server-stats s))) 0)
  (check-false (memv #f answers))
  (close-output-port out) (close-input-port in)
  (http-server-stop! s #:grace 0))

(test-case* "a stop sends the requests the full way, with Connection: close"
  (define s (http-serve #:port 0 #:fast fast #:event-loop (mode-event-loop (loop-mode)) #:loops (mode-loops (loop-mode)) #:routes routes))
  (define-values (in out) (tcp-connect "127.0.0.1" (http-server-port s)))
  (write-bytes (req #"/b/3") out) (flush-output out)
  (sync/timeout 1 in)
  (define first (read-bytes-avail!* (make-bytes 4096) in))
  (thread (lambda () (http-server-stop! s #:grace 2)))
  (sleep 0.2)
  (write-bytes (req #"/b/3") out) (flush-output out)
  ;; a reset (the server closed with our request unread) ends the connection too
  (define rest (let loop ([acc #""])
                 (define r (sync/timeout 2 in))
                 (define bs (and r (with-handlers ([exn:fail:network? (lambda (x) eof)]) (read-bytes 65536 in))))
                 (if (or (not r) (eof-object? bs)) acc (loop (bytes-append acc bs)))))
  (check-true (exact-positive-integer? first))
  ;; after the stop the idle read is closed: the connection ends, or a raced request is answered
  ;; with Connection: close
  (check-true (or (equal? rest #"") (regexp-match? #rx#"Connection: close" rest)) (format "~s" rest)))

;; deterministic, with in-memory ports: the fast handler of the first request stops the server
;; and sends the second; the second goes the full way and is answered with Connection: close
(test-case "after a stop the next request goes the full way, with Connection: close"
  (define-values (sin cout) (make-pipe))
  (define-values (cin sout) (make-pipe))
  (define stop (make-semaphore 0))
  (define stopping
    (fast-router
     [GET "/stop" (lambda (v out)
                    (semaphore-post stop)
                    (write-bytes (req #"/stop") cout)
                    (fast-respond! out v ok #"abc"))]))
  (define th (thread (lambda ()
                       (http-serve-connection sin sout (lambda (r) (http-response 200 '() #"slow"))
                                              #:clock (make-system-http-clock)
                                              #:stop-evt (semaphore-peek-evt stop) #:fast stopping)
                       (close-output-port sout))))
  (write-bytes (req #"/stop") cout)
  (flush-output cout)
  (check-true (and (sync/timeout 5 th) #t))
  (define bs (port->bytes cin))
  (check-equal? (statuses bs) '(200 200))
  (check-regexp-match #rx#"abcHTTP/1.1 200 OK\r\n(.*\r\n)?Connection: close\r\n.*slow$" bs))

(writeln (list 'fast-test
               (list 'scanner (sort (hash->list counts) symbol<? #:key car))
               (list 'end-to-end e2e)))
