#lang racket/base
;; Incremental HTTP/1.1 message parser (RFC 9112), for requests (a server) or responses (a client).
;; Feed it bytes as they arrive, in pieces of any size; it returns events and the index after the
;; bytes it used.
;;
;; Events:
;;  - an http-request-head or http-response-head;
;;  - (http-body-data bytes): content, chunked coding removed; a fresh copy, so the caller may reuse
;;    its buffer;
;;  - (http-message-end trailers): end of the message; trailers is an http-headers table, empty when
;;    there are none.
;;
;; http1-parser-feed! returns after a head when content follows, so the caller can look at the head
;; (and set this message's body limit, answer 100-continue, refuse it) before any content is read; and
;; after a message end, so the bytes of the next pipelined message, or of the protocol after an
;; Upgrade, stay with the caller. Call it again with the bytes it did not use. A Content-Length past
;; the body limit raises 413 on the first call after the head, even one with no new bytes.
;;
;; Strict where RFC 9112 lets a recipient choose, because two parsers disagreeing on a message is
;; request smuggling (§11.2): lines end in CRLF only, a bare CR or LF is an error (§2.2); one SP
;; between the parts of a request line (§3); no whitespace between a field name and the colon (§5.1);
;; obs-fold is an error in a request (§5.2) and turned into SP in a response; a field value has no
;; control characters (§5.5). Empty lines before a request line are skipped (§2.2). An HTTP/1.1
;; request has exactly one Host and an HTTP/1.0 request at most one (§3.2). Body framing:
;; framing.rkt.
;;
;; On a violation it raises exn:fail:http and stays failed: every later call raises the same
;; exception.
;;
;; A request head that arrives whole in one feed and has nothing unusual in it takes a one-pass scan
;; (fast-request-head); every other head, and every response, goes line by line. The scan returns #f
;; on anything it does not accept, and the line-by-line path then parses the same bytes, so the two
;; never disagree on what a message is and errors come only from the line-by-line path.

(require racket/fixnum
         (only-in racket/unsafe/ops unsafe-bytes-ref unsafe-fx< unsafe-fx+ unsafe-fx= unsafe-fxand)
         "../../message/util/syntax.rkt"
         "../../message/util/headers.rkt"
         "../../message/util/message.rkt"
         "error.rkt"
         "limits.rkt"
         "buffer.rkt"
         "framing.rkt")

(provide (struct-out http-body-data)
         (struct-out http-message-end)
         make-http1-parser
         http1-parser?
         http1-parser-feed!
         http1-parser-feed/failure
         http1-parser-eof!
         http1-parser-head
         http1-parser-framing
         http1-parser-body-limit
         http1-parser-set-body-limit!
         http1-parser-set-request-method!
         http1-parser-idle?
         http1-parser-phase
         http1-parser-switched?
         http1-parser-plain?
         http1-parse-request-head
         http1-parse-response-head)

(struct http-body-data (bytes) #:transparent
  #:sealed)
(struct http-message-end (trailers) #:transparent
  #:sealed)

;; state:
;;   'start       before a start line (leading empty lines skipped in a request)
;;   'fields      header field lines
;;   'length      content of known length; remaining: bytes left
;;   'chunk-size  a chunk-size line
;;   'chunk-data  remaining: bytes left of this chunk
;;   'chunk-end   the CRLF after chunk data
;;   'trailers    trailer field lines
;;   'close       content until end of input (responses only)
;;   'switched    the connection left HTTP (101, 2xx to CONNECT); nothing more is parsed
;;   'failed      error holds the exception
(struct http1-parser
  (role                      ; 'request or 'response
   limits
   pending                   ; byte-buffer: an incomplete line carried to the next feed
   [state #:mutable]
   [start-line #:mutable]    ; the start line, parsed, until the head is complete
   [fields #:mutable]        ; the fields of the head or trailer so far, reversed
   [field-count #:mutable]
   [header-bytes #:mutable]
   [skipped #:mutable]       ; bytes of empty lines skipped before a request line
   [head #:mutable]          ; the last complete head
   [framing #:mutable]       ; of the last head: see framing.rkt
   [remaining #:mutable]
   [received #:mutable]      ; content bytes of this message so far
   [body-limit #:mutable]
   [request-method #:mutable]; responses: the method of the request answered, #f for GET
   [error #:mutable]
   [plain? #:mutable])      ; the last head was plain (fast-fields): no content, no Connection
                             ; but an HTTP/1.1 keep-alive, no Upgrade or Expect
  #:sealed)

;; role: 'request (parse requests; a server) or 'response (parse responses; a client)
(define (make-http1-parser role [limits default-http-limits])
  (unless (memq role '(request response)) (raise-argument-error 'make-http1-parser "(or/c 'request 'response)" role))
  (http1-parser role limits (make-byte-buffer 128) 'start #f '() 0 0 0 #f #f 0 0
                (http-limits-body limits) #f #f #f))

;; Bound on the content of the current message, from its head on; set it after a head event and
;; before feeding its content. Reset to the limits' body value at every new message.
(define (http1-parser-set-body-limit! p n)
  (unless (exact-nonnegative-integer? n) (raise-argument-error 'http1-parser-set-body-limit! "exact-nonnegative-integer?" n))
  (set-http1-parser-body-limit! p n))

;; responses: the method of the request the next response answers (HEAD and CONNECT change framing)
(define (http1-parser-set-request-method! p method)
  (set-http1-parser-request-method! p method))

;; between messages with nothing buffered: end of input here is a clean close
(define (http1-parser-idle? p)
  (and (eq? (http1-parser-state p) 'start) (fx= 0 (byte-buffer-length (http1-parser-pending p)))))

;; 'idle (between messages, nothing buffered), 'head (inside a start line or header section),
;; 'body (inside content, chunk framing or trailers), 'switched or 'failed
(define (http1-parser-phase p)
  (case (http1-parser-state p)
    [(start) (if (http1-parser-idle? p) 'idle 'head)]
    [(fields) 'head]
    [(length chunk-size chunk-data chunk-end trailers close) 'body]
    [else (http1-parser-state p)]))

(define (http1-parser-switched? p) (eq? (http1-parser-state p) 'switched))

(define (fail! p e)
  (set-http1-parser-state! p 'failed)
  (set-http1-parser-error! p e)
  (raise e))

;; (values events next): next is the index in bs after the bytes used
(define (http1-parser-feed! p bs [start 0] [end (bytes-length bs)])
  (define r (http1-parser-feed/failure p bs start end))
  (if (pair? r) (values (car r) (cdr r)) (raise r)))

;; (cons events next), or the exn:fail:http that failed the parser (for a caller that would catch it)
(define (http1-parser-feed/failure p bs start end)
  (cond
    [(eq? (http1-parser-state p) 'failed) (http1-parser-error p)]
    [else
     (catch exn:fail:http?
            (lambda (e)
              (set-http1-parser-state! p 'failed)
              (set-http1-parser-error! p e)
              e)
            (call-with-values (lambda () (feed p bs start end)) cons))]))

;; End of input: the events it completes (the end of a close-delimited response), or none when the
;; parser is idle or switched; raises exn:fail:http (400 'incomplete) inside a message.
(define (http1-parser-eof! p)
  (when (eq? (http1-parser-state p) 'failed) (raise (http1-parser-error p)))
  (case (http1-parser-state p)
    [(close) (list (message-end! p empty-http-headers))]
    [(switched) '()]
    [else
     (if (http1-parser-idle? p)
         '()
         (fail! p (exn:fail:http "HTTP 400 incomplete: input ended inside a message"
                                 (current-continuation-marks) 400 'incomplete)))]))

(define (feed p bs start end)
  (let loop ([i start] [events '()])
    (define (done i events) (values (reverse events) i))
    (case (http1-parser-state p)
      [(start fields chunk-size chunk-end trailers)
       (define fast (and (eq? (http1-parser-state p) 'start)
                         (eq? (http1-parser-role p) 'request)
                         (fx= 0 (byte-buffer-length (http1-parser-pending p)))
                         (fast-request-head p bs i end)))
       (define-values (line ls le next) (if fast (values #f #f #f #f) (take-line p bs i end)))
       (cond
         [fast (done (cdr fast) (append (car fast) events))]
         [(not line) (done next events)]
         [else
          (define-values (more stop?) (process-line p line ls le))
          (byte-buffer-clear! (http1-parser-pending p))
          (define events* (append more events))
          (if stop? (done next events*) (loop next events*))])]
      [(length chunk-data)
       (when (eq? (http1-parser-state p) 'length) (check-body-total p (http1-parser-remaining p)))
       (define n (min (http1-parser-remaining p) (fx- end i)))
       (define events* (if (fx> n 0) (cons (http-body-data (subbytes bs i (fx+ i n))) events) events))
       (set-http1-parser-remaining! p (- (http1-parser-remaining p) n))
       (set-http1-parser-received! p (+ (http1-parser-received p) n))
       (cond
         [(> (http1-parser-remaining p) 0) (done (fx+ i n) events*)]
         [(eq? (http1-parser-state p) 'chunk-data)
          (set-http1-parser-state! p 'chunk-end)
          (loop (fx+ i n) events*)]
         [else (done (fx+ i n) (cons (message-end! p empty-http-headers) events*))])]
      [(close)
       (define n (fx- end i))
       (check-body-total p n)
       (set-http1-parser-received! p (+ (http1-parser-received p) n))
       (done end (if (fx> n 0) (cons (http-body-data (subbytes bs i end)) events) events))]
      [(switched) (done i events)])))

(define (check-body-total p more)
  (when (> (+ (http1-parser-received p) more) (http1-parser-body-limit p))
    (raise-http-error 413 'body-too-large "content past ~a bytes" (http1-parser-body-limit p))))

;; ---- a whole request head in one pass (README, "H10")

;; (cons events-reversed next) when [i, end) starts with a complete request head that the
;; line-by-line path would accept as it is; #f otherwise (then that path parses it). Accepts: a
;; request line of a token, SP, a request target, SP and HTTP/1.x; field lines of a token, a colon
;; and a value of field-vchar, SP and HTAB; CRLF line ends; every limit respected. Leaves the
;; parser as the line-by-line path would leave it at the empty line, and finishes with head-done!.
(define (fast-request-head p bs i end)
  (unless (and (fx<= 0 i) (fx<= end (bytes-length bs)))
    (raise-arguments-error 'fast-request-head "range outside the bytes" "start" i "end" end))
  ;; the first index from j whose byte is not in class bit, at most end. The one loop that runs per
  ;; byte of a head, so it skips the checks the line above and the j check make redundant: every
  ;; index is in [0, end) of bs, and a byte is an index into the 256 classes (README, "H12").
  (define (run bit j)
    (unless (fx<= 0 j) (raise-argument-error 'fast-request-head "index" j))
    (let loop ([j j])
      (if (and (unsafe-fx< j end)
               (unsafe-fx= bit (unsafe-fxand bit (unsafe-bytes-ref byte-classes (unsafe-bytes-ref bs j)))))
          (loop (unsafe-fx+ j 1))
          j)))
  (define sp1 (run 1 i))
  (define sp2 (and (fx> sp1 i) (fx< sp1 end) (fx= (bytes-ref bs sp1) 32) (run 4 (fx+ sp1 1))))
  (define v (and sp2 (fx> sp2 (fx+ sp1 1)) (fx<= (fx+ sp2 11) end) (fx= (bytes-ref bs sp2) 32) (fx+ sp2 1)))
  (define version (and v (version-at bs v)))
  (and version
       (<= (fx- (fx+ v 8) i) (http-limits-request-line (http1-parser-limits p)))
       (let ([method (method-at bs i sp1)]
             [target (subbytes bs (fx+ sp1 1) sp2)])
         (and (request-target-form method target)
              (fast-fields p bs (fx+ v 10) end run (vector method target version))))))

;; 'http/1.0 or 'http/1.1 for "HTTP/1.<digit>" CRLF at v (a later 1.x is 1.1, as parse-version)
(define (version-at bs v)
  (and (fx= (bytes-ref bs v) 72) (fx= (bytes-ref bs (fx+ v 1)) 84) (fx= (bytes-ref bs (fx+ v 2)) 84)
       (fx= (bytes-ref bs (fx+ v 3)) 80) (fx= (bytes-ref bs (fx+ v 4)) 47) (fx= (bytes-ref bs (fx+ v 5)) 49)
       (fx= (bytes-ref bs (fx+ v 6)) 46) (fx= (bytes-ref bs (fx+ v 8)) 13) (fx= (bytes-ref bs (fx+ v 9)) 10)
       (let ([d (bytes-ref bs (fx+ v 7))])
         (cond [(fx= d 48) 'http/1.0] [(fx<= 49 d 57) 'http/1.1] [else #f]))))

(define (method-at bs s e)
  (let loop ([ms common-methods])
    (cond
      [(null? ms) (subbytes bs s e)]
      [(range=? bs s e (car ms)) (car ms)]
      [else (loop (cdr ms))])))

;; [s, e) of bs is the bytes of c
(define (range=? bs s e c)
  (and (fx= (fx- e s) (bytes-length c))
       (let loop ([i s] [j 0])
         (or (fx= i e) (and (fx= (bytes-ref bs i) (bytes-ref c j)) (loop (fx+ i 1) (fx+ j 1)))))))

;; A head is plain when it has none of the fields that change framing or the connection
;; (Transfer-Encoding, Content-Length, Upgrade, Expect, a Connection other than an HTTP/1.1
;; keep-alive) and one Host of letters, digits,
;; "-" and "." with an optional port: no content, and nothing left to check (plain-head-done!).
(define (fast-fields p bs k end run sl)
  (define l (http1-parser-limits p))
  (define line-limit (http-limits-field-line l))
  (define bytes-limit (http-limits-header-bytes l))
  (define count-limit (http-limits-field-count l))
  (let loop ([k k] [fields '()] [count 0] [total 0] [hosts 0] [host #f] [special? #f])
    (cond
      [(fx>= (fx+ k 1) end) #f]
      [(fx= (bytes-ref bs k) 13)
       (and (fx= (bytes-ref bs (fx+ k 1)) 10)
            (cond
              [(and (not special?) (fx= hosts 1) (plain-host? host))
               (cons (plain-head-done! p sl fields) (fx+ k 2))]
              [else
               (set-http1-parser-start-line! p sl)
               (set-http1-parser-fields! p fields)
               (set-http1-parser-field-count! p count)
               (set-http1-parser-header-bytes! p total)
               (let-values ([(events stop?) (head-done! p)])
                 (cons events (fx+ k 2)))]))]
      [else
       (define colon (run 1 k))
       (define vs (and (fx> colon k) (fx< colon end) (fx= (bytes-ref bs colon) 58)
                       (let skip ([j (fx+ colon 1)])
                         (if (and (fx< j end) (ows-byte? (bytes-ref bs j))) (skip (fx+ j 1)) j))))
       (define ve0 (and vs (run 8 vs)))
       (cond
         [(and ve0 (fx< (fx+ ve0 1) end) (fx= (bytes-ref bs ve0) 13) (fx= (bytes-ref bs (fx+ ve0 1)) 10))
          (define ve (let trim ([e ve0]) (if (and (fx> e vs) (ows-byte? (bytes-ref bs (fx- e 1)))) (trim (fx- e 1)) e)))
          (define len (fx- ve0 k))
          (define total* (fx+ total (fx+ len 2)))
          (define count* (fx+ count 1))
          (cond
            [(and (<= len line-limit) (<= total* bytes-limit) (<= count* count-limit))
             (define known (known-field bs k colon))
             (define value (subbytes bs vs ve))
             (define name (cond
                            [(not known) (subbytes bs k colon)]
                            [(known-exact? known) (known-name known)]
                            [else (subbytes bs k colon)]))
             (define key (if known (known-key known) (ascii-downcase/shared name)))
             (define class (and known (known-class known)))
             (loop (fx+ ve0 2) (cons (http-field key name value) fields) count* total*
                   (if (eq? class 'host) (fx+ hosts 1) hosts)
                   (if (eq? class 'host) value host)
                   (or special?
                       (eq? class 'special)
                       (and (eq? class 'connection) (not (keep-alive-1.1? sl value)))))]
            [else #f])]
         [else #f])])))

;; Connection: keep-alive in HTTP/1.1 says what the version already means, so the head stays plain
;; (README, "H12"); in HTTP/1.0 it makes the connection persist, which head-done! works out
(define (keep-alive-1.1? sl value)
  (and (eq? (vector-ref sl 2) 'http/1.1) (ascii-ci=? value #"keep-alive")))

;; head-done! for a plain head (see fast-fields): framing 0, the message ends with its head
(define (plain-head-done! p sl fields)
  (define head (http-request-head (vector-ref sl 0) (vector-ref sl 1) (vector-ref sl 2)
                                  (fields->http-headers (reverse fields))))
  (set-http1-parser-received! p 0)
  (set-http1-parser-body-limit! p (http-limits-body (http1-parser-limits p)))
  (set-http1-parser-head! p head)
  (set-http1-parser-plain?! p #t)
  (set-http1-parser-framing! p 0)
  (list (message-end! p empty-http-headers) head))

;; [s, n) of bs is a reg-name of letters, digits, "-" and "." (a subset of what parse-host takes),
;; then an optional ":" and a port up to 65535
(define (plain-host? bs [s 0] [n (bytes-length bs)])
  (let loop ([i s])
    (cond
      [(fx= i n) #t]
      [else
       (define b (bytes-ref bs i))
       (cond
         [(or (fx<= 97 b 122) (fx<= 65 b 90) (fx<= 48 b 57) (fx= b 45) (fx= b 46)) (loop (fx+ i 1))]
         [(fx= b 58)
          (define port (parse-decimal bs (fx+ i 1) n #:max-digits 5))
          (and port (<= port 65535))]
         [else #f])])))

;; a field name the fast path knows: its key, its usual spelling, and its class ('host, 'connection,
;; 'special for the other fields that make a head not plain, or #f); exact?: the name is spelled as name
(struct known (key name class))
(struct known/exact known ())
(define (known-exact? k) (known/exact? k))

;; for the allocation-free head scanner (scan.rkt), which accepts what fast-request-head accepts
(module+ fast
  (provide known-field known-class plain-host? version-at))

;; names of 1 to 31 bytes
(define (known-slot n b0)
  (fx+ (fx* n 32) (fxand (if (fx<= 65 b0 90) (fx+ b0 32) b0) 31)))

;; known fields by the length of the name and its first letter (known-slot): one entry in most
;; slots, so a lookup compares one name
(define known-fields
  (let ([v (make-vector 1024 '())])
    (for ([name (in-list '(#"Host" #"User-Agent" #"Accept" #"Accept-Encoding" #"Accept-Language"
                           #"Connection" #"Content-Length" #"Content-Type" #"Transfer-Encoding" #"Cookie"
                           #"Authorization" #"Cache-Control" #"Upgrade" #"Origin" #"Referer" #"Expect"
                           #"If-None-Match" #"If-Modified-Since" #"Pragma" #"Range" #"TE" #"Keep-Alive"
                           #"Sec-WebSocket-Key" #"Sec-WebSocket-Version" #"Sec-WebSocket-Protocol"
                           #"Sec-WebSocket-Extensions" #"X-Forwarded-For" #"X-Request-Id"))])
      (define key (bytes->immutable-bytes (ascii-downcase name)))
      (define class (cond
                      [(equal? key #"host") 'host]
                      [(equal? key #"connection") 'connection]
                      [(member key '(#"transfer-encoding" #"content-length" #"upgrade" #"expect")) 'special]
                      [else #f]))
      (define i (known-slot (bytes-length name) (bytes-ref name 0)))
      (vector-set! v i (cons (cons (known key name class) (known/exact key name class)) (vector-ref v i))))
    v))

;; the known entry for the name in [s, e), or #f
(define (known-field bs s e)
  (define n (fx- e s))
  (and (fx< n 32)
       (let loop ([ks (vector-ref known-fields (known-slot n (bytes-ref bs s)))])
         (cond
           [(null? ks) #f]
           [else
            (define k (caar ks))
            (define key (known-key k))
            (define name (known-name k))
            ;; 2: same spelling so far; 1: same without case; 0: different
            (define m (let ci ([i s] [j 0] [m 2])
                        (cond
                          [(fx= i e) m]
                          [else
                           (define b (bytes-ref bs i))
                           (cond
                             [(fx= b (bytes-ref name j)) (ci (fx+ i 1) (fx+ j 1) m)]
                             [(fx= (if (fx<= 65 b 90) (fx+ b 32) b) (bytes-ref key j)) (ci (fx+ i 1) (fx+ j 1) 1)]
                             [else 0])])))
            (cond
              [(fx= m 2) (cdar ks)]
              [(fx= m 1) k]
              [else (loop (cdr ks))])]))))

;; ---- lines

;; The line bound of the current state: (values limit status kind)
(define (line-limit p)
  (define l (http1-parser-limits p))
  (case (http1-parser-state p)
    [(start) (values (http-limits-request-line l) (if (eq? (http1-parser-role p) 'request) 414 400) 'request-line-too-long)]
    [(fields trailers) (values (http-limits-field-line l) 431 'field-line-too-long)]
    [(chunk-size) (values (http-limits-chunk-line l) 400 'chunk-line-too-long)]
    [(chunk-end) (values 0 400 'bad-chunk)]))

;; (values line-bytes s e next): one complete line, CRLF removed, from the pending buffer or from bs;
;; (values #f #f #f end) when bs ends inside a line (the partial line is kept in the pending buffer)
(define (take-line p bs i end)
  (define pending (http1-parser-pending p))
  (define plen (byte-buffer-length pending))
  (define lf (let loop ([j i]) (cond [(fx= j end) #f] [(fx= (bytes-ref bs j) 10) j] [else (loop (fx+ j 1))])))
  (define-values (limit status kind) (line-limit p))
  (define (too-long) (raise-http-error status kind "line longer than ~a bytes" limit))
  (cond
    [(not lf)
     ;; the line so far may end in the CR of its CRLF: allow limit + 1
     (when (> (+ plen (fx- end i)) (+ limit 1)) (too-long))
     (byte-buffer-add! pending bs i end)
     (values #f #f #f end)]
    [(fx= plen 0) (finish-line bs i lf (fx+ lf 1) limit too-long)]
    [else
     (byte-buffer-add! pending bs i lf)
     (finish-line (byte-buffer-bytes pending) 0 (byte-buffer-length pending) (fx+ lf 1) limit too-long)]))

;; [s, lf) is a line up to its LF: check the CR before it and the bound
(define (finish-line bs s lf next limit too-long)
  (unless (and (fx> lf s) (fx= (bytes-ref bs (fx- lf 1)) 13))
    (raise-http-error 400 'bad-line-ending "LF without CR"))
  (when (> (fx- (fx- lf 1) s) limit) (too-long))
  (values bs s (fx- lf 1) next))

;; (values events-reversed stop?)
(define (process-line p bs s e)
  (case (http1-parser-state p)
    [(start) (start-line! p bs s e)]
    [(fields) (field-line! p bs s e #f)]
    [(trailers) (field-line! p bs s e #t)]
    [(chunk-size) (chunk-size-line! p bs s e)]
    [(chunk-end)
     ;; finish-line allowed nothing before the CRLF (limit 0)
     (set-http1-parser-state! p 'chunk-size)
     (values '() #f)]))

;; a bare CR inside [s, e)
(define (check-no-cr bs s e what)
  (for ([i (in-range s e)])
    (when (fx= (bytes-ref bs i) 13) (raise-http-error 400 'bad-line-ending "bare CR in ~a" what))))

;; ---- start line

(define (start-line! p bs s e)
  (cond
    [(fx= s e)
     (unless (eq? (http1-parser-role p) 'request) (raise-http-error 400 'bad-status-line "empty status line"))
     (define skipped (+ (http1-parser-skipped p) 2))
     (when (> skipped (http-limits-request-line (http1-parser-limits p)))
       (raise-http-error 400 'bad-request-line "too many empty lines before the request line"))
     (set-http1-parser-skipped! p skipped)
     (values '() #f)]
    [else
     (check-no-cr bs s e "the start line")
     (set-http1-parser-start-line! p (if (eq? (http1-parser-role p) 'request)
                                         (parse-request-line bs s e)
                                         (parse-status-line bs s e)))
     (set-http1-parser-state! p 'fields)
     (values '() #f)]))

(define (index-of-sp bs s e)
  (let loop ([i s]) (cond [(fx= i e) #f] [(fx= (bytes-ref bs i) 32) i] [else (loop (fx+ i 1))])))

;; HTTP-version = "HTTP/" DIGIT "." DIGIT; 'http/1.0 or 'http/1.1 (a later 1.x is handled as 1.1,
;; RFC 9110 §2.5); 505 for a major version other than 1
(define (parse-version bs s e status kind)
  (unless (and (fx= (fx- e s) 8)
               (bytes=? (subbytes bs s (fx+ s 5)) #"HTTP/")
               (fx<= 48 (bytes-ref bs (fx+ s 5)) 57)
               (fx= (bytes-ref bs (fx+ s 6)) 46)
               (fx<= 48 (bytes-ref bs (fx+ s 7)) 57))
    (raise-http-error status kind "bad HTTP version ~s" (subbytes bs s e)))
  (define major (fx- (bytes-ref bs (fx+ s 5)) 48))
  (define minor (fx- (bytes-ref bs (fx+ s 7)) 48))
  (cond
    [(not (fx= major 1)) (raise-http-error 505 'unsupported-version "HTTP/~a.~a" major minor)]
    [(fx= minor 0) 'http/1.0]
    [else 'http/1.1]))

(define common-methods (list #"GET" #"POST" #"PUT" #"DELETE" #"HEAD" #"OPTIONS" #"PATCH" #"CONNECT" #"TRACE"))

;; request-line = method SP request-target SP HTTP-version
(define (parse-request-line bs s e)
  (define sp1 (index-of-sp bs s e))
  (define sp2 (and sp1 (index-of-sp bs (fx+ sp1 1) e)))
  (unless (and sp1 sp2 (token? bs s sp1) (target? bs (fx+ sp1 1) sp2))
    (raise-http-error 400 'bad-request-line "~s" (subbytes bs s e)))
  (define version (parse-version bs (fx+ sp2 1) e 400 'bad-request-line))
  (define m (subbytes bs s sp1))
  (define method (or (for/first ([c (in-list common-methods)] #:when (bytes=? c m)) c) m))
  (define target (subbytes bs (fx+ sp1 1) sp2))
  (unless (request-target-form method target)
    (raise-http-error 400 'bad-request-target "~s for ~a" target method))
  (vector method target version))

;; status-line = HTTP-version SP status-code SP [ reason-phrase ]; the SP after the code may be
;; missing when there is no reason
(define (parse-status-line bs s e)
  (unless (and (fx>= (fx- e s) 12) (fx= (bytes-ref bs (fx+ s 8)) 32))
    (raise-http-error 400 'bad-status-line "~s" (subbytes bs s e)))
  (define version (parse-version bs s (fx+ s 8) 400 'bad-status-line))
  (define status (parse-decimal bs (fx+ s 9) (fx+ s 12) #:max-digits 3))
  (unless (and status (>= status 100)
               (or (fx= e (fx+ s 12)) (fx= (bytes-ref bs (fx+ s 12)) 32))
               (field-value? bs (min e (fx+ s 13)) e))
    (raise-http-error 400 'bad-status-line "~s" (subbytes bs s e)))
  (vector version status (if (fx> e (fx+ s 13)) (subbytes bs (fx+ s 13) e) #"")))

;; ---- fields

(define (field-line! p bs s e trailer?)
  (cond
    [(fx= s e) (if trailer? (trailers-done! p) (head-done! p))]
    [else
     (define l (http1-parser-limits p))
     (define total (+ (http1-parser-header-bytes p) (fx- e s) 2))
     (when (> total (http-limits-header-bytes l))
       (raise-http-error 431 'header-too-large "field section past ~a bytes" (http-limits-header-bytes l)))
     (set-http1-parser-header-bytes! p total)
     (cond
       [(ows-byte? (bytes-ref bs s)) (obs-fold! p bs s e)]
       [else
        (define colon (let loop ([i s]) (cond [(fx= i e) #f] [(fx= (bytes-ref bs i) 58) i] [else (loop (fx+ i 1))])))
        (unless (and colon (token? bs s colon))
          (raise-http-error 400 'bad-field "field line ~s" (subbytes bs s e)))
        (define-values (vs ve) (trim-ows bs (fx+ colon 1) e))
        (unless (field-value? bs vs ve)
          (check-no-cr bs vs ve "a field value")
          (raise-http-error 400 'bad-field "control character in the value of ~a" (subbytes bs s colon)))
        (define count (fx+ (http1-parser-field-count p) 1))
        (when (> count (http-limits-field-count l))
          (raise-http-error 431 'too-many-fields "more than ~a fields" (http-limits-field-count l)))
        (set-http1-parser-field-count! p count)
        (define name (subbytes bs s colon))
        (set-http1-parser-fields! p (cons (http-field (ascii-downcase/shared name) name (subbytes bs vs ve))
                                          (http1-parser-fields p)))])
     (values '() #f)]))

;; obs-fold: an error in a request; in a response the continuation joins the previous value with one
;; SP (RFC 9112 §5.2)
(define (obs-fold! p bs s e)
  (define prev (and (pair? (http1-parser-fields p)) (car (http1-parser-fields p))))
  (unless (and (eq? (http1-parser-role p) 'response) prev)
    (raise-http-error 400 'obs-fold "obs-fold in a field section"))
  (define-values (vs ve) (trim-ows bs s e))
  (unless (field-value? bs vs ve) (raise-http-error 400 'bad-field "control character in a folded value"))
  (set-http1-parser-fields!
   p (cons (http-field (http-field-key prev) (http-field-name prev)
                       (if (fx= vs ve) (http-field-value prev) (bytes-append (http-field-value prev) #" " (subbytes bs vs ve))))
           (cdr (http1-parser-fields p)))))

(define (head-done! p)
  (set-http1-parser-plain?! p #f)
  (define sl (http1-parser-start-line p))
  (define headers (fields->http-headers (reverse (http1-parser-fields p))))
  (set-http1-parser-fields! p '())
  (set-http1-parser-start-line! p #f)
  (set-http1-parser-received! p 0)
  (set-http1-parser-body-limit! p (http-limits-body (http1-parser-limits p)))
  (cond
    [(eq? (http1-parser-role p) 'request)
     (define head (http-request-head (vector-ref sl 0) (vector-ref sl 1) (vector-ref sl 2) headers))
     (check-host head)
     (set-http1-parser-head! p head)
     (enter-body! p head (http1-request-framing head))]
    [else
     (define head (http-response-head (vector-ref sl 0) (vector-ref sl 1) (vector-ref sl 2) headers))
     (set-http1-parser-head! p head)
     (enter-body! p head (http1-response-framing (or (http1-parser-request-method p) #"GET") head))]))

;; RFC 9112 §3.2: exactly one valid Host in HTTP/1.1, at most one in HTTP/1.0
(define (check-host head)
  (define hosts (http-headers-ref* (http-request-head-headers head) #"host"))
  (cond
    [(and (null? hosts) (eq? (http-request-head-version head) 'http/1.1))
     (raise-http-error 400 'missing-host "no Host in an HTTP/1.1 request")]
    [(and (pair? hosts) (pair? (cdr hosts))) (raise-http-error 400 'bad-host "more than one Host")]
    [(pair? hosts)
     (define-values (host port) (parse-host (car hosts)))
     (unless host (raise-http-error 400 'bad-host "Host ~s" (car hosts)))]
    [else (void)]))

;; (values events-reversed stop?) after a head with this framing
(define (enter-body! p head framing)
  (set-http1-parser-framing! p framing)
  (cond
    [(eqv? framing 0)
     ;; after an informational response the method stays: the final response answers the same request
     (values (list (message-end! p empty-http-headers) head) #t)]
    [(eq? framing 'switch)
     (set-http1-parser-state! p 'switched)
     (values (list head) #t)]
    [(eq? framing 'chunked)
     (set-http1-parser-state! p 'chunk-size)
     (values (list head) #t)]
    [(eq? framing 'close)
     (set-http1-parser-state! p 'close)
     (values (list head) #t)]
    [else
     (set-http1-parser-state! p 'length)
     (set-http1-parser-remaining! p framing)
     (values (list head) #t)]))

;; the end of a message; the parser is ready for the next start line
(define (message-end! p trailers)
  (set-http1-parser-state! p 'start)
  (set-http1-parser-field-count! p 0)
  (set-http1-parser-header-bytes! p 0)
  (set-http1-parser-skipped! p 0)
  (set-http1-parser-fields! p '())
  (when (and (http-response-head? (http1-parser-head p))
             (>= (http-response-head-status (http1-parser-head p)) 200))
    (set-http1-parser-request-method! p #f))
  (http-message-end trailers))

;; ---- chunked (RFC 9112 §7.1)

;; chunk-size [ chunk-ext ]; extensions are checked for control characters and otherwise ignored
(define (chunk-size-line! p bs s e)
  (define-values (size after) (parse-hex bs s e))
  (unless size (raise-http-error 400 'bad-chunk "chunk size ~s" (subbytes bs s e)))
  (define ext (skip-ows bs after e))
  (unless (or (fx= after e) (and (fx< ext e) (fx= (bytes-ref bs ext) 59)))
    (raise-http-error 400 'bad-chunk "chunk size line ~s" (subbytes bs s e)))
  (unless (field-value? bs after e)
    (check-no-cr bs after e "a chunk extension")
    (raise-http-error 400 'bad-chunk "control character in a chunk extension"))
  (cond
    [(= size 0)
     (set-http1-parser-state! p 'trailers)
     (values '() #f)]
    [else
     (check-body-total p size)
     (set-http1-parser-state! p 'chunk-data)
     (set-http1-parser-remaining! p size)
     (values '() #f)]))

(define (trailers-done! p)
  (define trailers (fields->http-headers (reverse (http1-parser-fields p))))
  (values (list (message-end! p trailers)) #t))

;; ---- L0: one head from a buffer

;; (values head consumed): the request head at the start of [start, end) and the bytes it took
;; (leading empty lines included); (values #f 0) when the head is not complete. Raises exn:fail:http.
(define (http1-parse-request-head buf [start 0] [end (bytes-length buf)] [limits default-http-limits])
  (first-head (make-http1-parser 'request limits) buf start end))

;; the same for a response to a request with this method
(define (http1-parse-response-head buf [start 0] [end (bytes-length buf)] [limits default-http-limits]
                                   #:request-method [method #"GET"])
  (define p (make-http1-parser 'response limits))
  (http1-parser-set-request-method! p method)
  (first-head p buf start end))

;; the feed stops right after the head, or after the end of a message without content, which is the
;; same place
(define (first-head p buf start end)
  (define-values (events used) (http1-parser-feed! p buf start end))
  (if (pair? events)
      (values (car events) (- used start))
      (values #f 0)))
