#lang racket/base
;; The HTTP/1.1 server connection engine (RFC 9112 §9, RFC 9110 §7.8, §10.1.1). No I/O: the caller
;; passes in received bytes and the current time, takes out the bytes to send, and asks when the
;; next timeout falls due. One engine per connection; a connection driver (component) or an
;; application's own event loop runs it.
;;
;; Input. http1-conn-receive! parses what it can and returns events and the index after the bytes it
;; used. The
;; caller keeps the rest and offers it again after it has answered a request: the engine stops
;; reading at a message boundary when
;;  - the requests received and not yet answered reach the pipeline limit;
;;  - the last request does not keep the connection (Connection: close, HTTP/1.0 without
;;    keep-alive);
;;  - the last request may switch protocols (Upgrade in HTTP/1.1, or CONNECT): the bytes after it
;;    belong to the new protocol if the answer is 101 (or 2xx to CONNECT), so they stay with the
;;    caller until the answer is given;
;;  - shutdown was asked for.
;; http1-conn-reading? says whether offering bytes now can make progress.
;;
;; Events: http-conn-request (a head; framing 0, a length or 'chunked), http-conn-body,
;; http-conn-request-end, http-conn-body-error (that request's content failed: over its bound,
;; malformed chunks, timeout, input ended; the connection closes after its response) and
;; http-conn-error (a malformed or timed-out head: the engine itself answers with the status after
;; the earlier responses and closes; status #f closes without an answer).
;;
;; Output. Responses go in request order: respond to the oldest unanswered request (its id is
;; http1-conn-current-request). http1-conn-respond! writes the head and chooses the framing: the
;; caller's #:body or #:length gives Content-Length; otherwise chunked for an HTTP/1.1 request and
;; content until close for HTTP/1.0. The caller must not set Content-Length or Transfer-Encoding
;; itself. No content goes out for HEAD, 1xx, 204 and 304 (data given is dropped). Then
;; http1-conn-send-body! and http1-conn-finish! (not needed after #:body). Content of 16 KiB or more
;; given at once with Content-Length framing (or until close) is kept by reference, not copied: the
;; caller must not change it before the output is taken or written (http1-conn-output-borrowed? says
;; whether the output has such content in a byte string that is not immutable). When respond! raises,
;; nothing of the response was written. A response in progress can be taken back with
;; http1-conn-retract! as long as none of the output since its head was taken. A 101 (or 2xx to CONNECT)
;; ends HTTP on the connection: state 'upgraded, and the caller's unused bytes belong to the new
;; protocol.
;;
;; The connection closes after a response when the request did not keep it, the caller set
;; Connection: close, the content runs until close, the request's content was not all received when
;; the response started (the rest is not read and discarded), or it is the last response after
;; input ended, failed or shutdown. Those responses carry Connection: close. After
;; http1-conn-take-output! in state 'closing the state is 'closed: write what was taken, then close.
;;
;; Time is a real number of milliseconds from any monotonic origin. Expect: 100-continue is answered
;; only when the caller calls http1-conn-continue! (typically when the handler first reads the
;; content); until then, or until the response starts, the content's idle timeout does not run. It runs
;; from the last content received; a caller whose handler asks for the content when it wants it leaves
;; out the time between two waits of the handler, with http1-conn-content-wanted! when a wait begins, so
;; that the time the handler worked does not count against the peer. The header timeout of a pipelined
;; request runs only while no request is unanswered: its caller does not read meanwhile, or not for that
;; request.

(require racket/fixnum
         "../../message/util/headers.rkt"
         "../../message/util/message.rkt"
         "../../message/util/status.rkt"
         "../../message/util/syntax.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/limits.rkt"
         "../../wire/util/buffer.rkt"
         "../../wire/util/parser.rkt"
         "../../wire/util/writer.rkt"
         "config.rkt")

(provide (struct-out http-conn-request)
         (struct-out http-conn-body)
         (struct-out http-conn-request-end)
         (struct-out http-conn-body-error)
         (struct-out http-conn-error)
         make-http1-server-conn
         http1-server-conn?
         http1-conn-receive!
         http1-conn-receive/plain!
         http1-conn-eof!
         http1-conn-timeout!
         http1-conn-next-deadline
         http1-conn-reading?
         http1-conn-idle?
         http1-conn-current-request
         http1-conn-pending-requests
         http1-conn-continue!
         http1-conn-content-wanted!
         http1-conn-informational!
         http1-conn-respond!
         http1-conn-send-body!
         http1-conn-finish!
         http1-conn-responding?
         http1-conn-retract!
         http1-conn-take-output!
         http1-conn-write-output!
         http1-conn-output-pending?
         http1-conn-output-size
         http1-conn-output-parted-size
         http1-conn-output-borrowed?
         http1-conn-copy-output!
         http1-conn-output-from
         http1-conn-state
         http1-conn-shutdown!
         http1-conn-answered-outside!)

;; ---- events

(struct http-conn-request (id head framing) #:transparent
  #:sealed)
(struct http-conn-body (id bytes) #:transparent
  #:sealed)
(struct http-conn-request-end (id trailers) #:transparent
  #:sealed)
(struct http-conn-body-error (id status kind message) #:transparent
  #:sealed)
(struct http-conn-error (status kind message) #:transparent
  #:sealed)

;; ---- state

;; switch?: the response may switch protocols, so parsing waits for it
(struct req (id head keep-alive? switch? expect-continue?
                [body-done? #:mutable] [continue-sent? #:mutable])
  #:authentic #:sealed)

(struct http1-server-conn
  (config parser out
   [state #:mutable]          ; 'open, 'closing (send the output, then close), 'closed, 'upgraded
   [queue #:mutable]          ; unanswered requests, oldest first
   [next-id #:mutable]
   [in-body #:mutable]        ; the request whose content is being parsed, or #f
   [input #:mutable]          ; 'open, 'eof (peer ended its output), 'dead (error or timeout)
   [pending-error #:mutable]  ; #f, or the status the engine answers with once the queue is empty
   [draining? #:mutable]
   [resp #:mutable]           ; framing of the response in progress: #f (none), 'none, 'length, 'chunked, 'close
   [resp-remaining #:mutable]
   [resp-close? #:mutable]
   [resp-mark #:mutable]      ; of a response in progress: the output before it, or #f once output was taken
   [head-start #:mutable]     ; ms: when the head being received started, or 'pending (as idle-since)
   [body-activity #:mutable]  ; ms: last content byte
   [idle-since #:mutable]     ; ms when the connection last became idle, or 'pending (set at the next deadline query)
   [fresh? #:mutable]        ; no request yet: the idle timeout is the header timeout
   [last-head #:mutable])    ; #f, or the rendered head of the last response that may be copied
  #:authentic #:sealed)

;; A response head that http1-conn-respond! wrote, to be copied when the next response has the same one:
;; most applications answer with a few tables of fields that do not change, and to write a head costs
;; about ten times as much as to copy it (README, "H24"). It is the head of a response with a
;; Content-Length to an HTTP/1.1 request, on a connection that stays open: then method, status, headers
;; and date determine every byte of it but the Content-Length, which comes last.
;; bytes: the head, or #f after the first response with the key: then headers is a weak box, so that an idle
;; connection does not hold a table that was made for one response; length: the Content-Length of the head;
;; prefix: the index in bytes of the digits of that
(struct rendered (method status headers date bytes length prefix)
  #:authentic #:sealed)

;; a longer head is not kept: every open connection has a copy
(define rendered-limit 1024)

(define (make-http1-server-conn [config default-http-conn-config] [now 0])
  (unless (http-conn-config? config) (raise-argument-error 'make-http1-server-conn "http-conn-config?" config))
  (http1-server-conn config (make-http1-parser 'request (http-conn-config-limits config)) (make-byte-buffer 1024)
                     'open '() 0 #f 'open #f #f #f 0 #f #f #f now now #t #f))

(define (http1-conn-state c) (http1-server-conn-state c))
(define (http1-conn-pending-requests c) (length (http1-server-conn-queue c)))

(define (http1-conn-current-request c)
  (define q (http1-server-conn-queue c))
  (and (pair? q) (eq? (http1-server-conn-state c) 'open) (req-id (car q))))

(define (limits c) (http-conn-config-limits (http1-server-conn-config c)))
(define (timeouts c) (http-conn-config-timeouts (http1-server-conn-config c)))
(define (parser c) (http1-server-conn-parser c))
(define (out c) (http1-server-conn-out c))

;; ---- input

;; whether a new request may start being read
(define (boundary-open? c)
  (define q (http1-server-conn-queue c))
  (and (not (http1-server-conn-draining? c))
       (< (length q) (http-limits-pipeline (limits c)))
       (or (null? q)
           (let ([last (let l ([q q]) (if (null? (cdr q)) (car q) (l (cdr q))))]) (and (req-keep-alive? last) (not (req-switch? last)))))))

;; between requests: nothing received of the next one, nothing owed, and a new one may be read; the
;; only timeout that can run is the idle one (the header timeout before the first request)
(define (http1-conn-idle? c)
  (and (eq? (http1-server-conn-state c) 'open)
       (eq? (http1-server-conn-input c) 'open)
       (null? (http1-server-conn-queue c))
       (not (http1-server-conn-resp c))
       (not (http1-server-conn-draining? c))
       (http1-parser-idle? (parser c))))

(define (http1-conn-reading? c)
  (and (eq? (http1-server-conn-state c) 'open)
       (eq? (http1-server-conn-input c) 'open)
       (case (http1-parser-phase (parser c))
         [(head body) #t]
         [(idle) (boundary-open? c)]
         [else #f])))

;; A request that the caller took from its bytes and answered itself, while the engine was idle,
;; without offering those bytes here (the fast lane, README "H13"): a plain HTTP/1.1 head that
;; keeps the connection, no content, its whole response written by the caller. The engine counts it
;; as a request (no longer the first, so the idle timeout is the keep-alive one) and the idle time
;; starts again. The caller writes any output the engine has before its own.
(define (http1-conn-answered-outside! c)
  (unless (http1-conn-idle? c)
    (raise-arguments-error 'http1-conn-answered-outside! "connection is not idle"))
  (set-http1-server-conn-next-id! c (add1 (http1-server-conn-next-id c)))
  (http1-parser-forget-empty-lines! (parser c))
  (set-http1-server-conn-fresh?! c #f)
  (set-http1-server-conn-idle-since! c 'pending))

;; (values events next): next is the index in buf after the bytes used
(define (http1-conn-receive! c buf start end now) (receive! c buf start end now #f start #f))

;; http1-conn-receive! with a short way for the most common case, a plain head on an idle connection: then
;; events is not a list but the http-conn-request alone. That request has no content, its
;; http-conn-request-end is left out, and the bytes after it are not looked at: offer them again.
;; now: a procedure; it is called when the time matters
(define (http1-conn-receive/plain! c buf start end now)
  (cond
    [(and (http1-conn-idle? c)
          ;; the bound of a request is asked for also when it has no content
          (not (http-conn-config-body-limit (http1-server-conn-config c))))
     (define-values (x next) (http1-parser-scan (parser c) buf start end))
     (cond
       [(http-request-head? x) (values (plain-request! c x) next)]
       [else (receive! c buf start end (now) x next #t)])]
    [else (receive! c buf start end (now) #f start #f)]))

;; The request for a plain head that was not given to the parser, on an idle connection
(define (plain-request! c head)
  (define id (http1-server-conn-next-id c))
  (define method (http-request-head-method head))
  (http1-parser-forget-empty-lines! (parser c))
  (set-http1-server-conn-next-id! c (add1 id))
  (set-http1-server-conn-fresh?! c #f)
  (set-http1-server-conn-queue! c (list (req id head
                                             (eq? (http-request-head-version head) 'http/1.1)
                                             (and (fx= (bytes-length method) 7) (bytes=? method #"CONNECT"))
                                             #f #t #f)))
  (http-conn-request id head 0))

;; scanned?: whether x and x-end are what http1-parser-scan gave for start
(define (receive! c buf start end now x x-end scanned?)
  (let loop ([i start] [events '()] [scanned? scanned?])
    (cond
      [(or (fx= i end) (not (http1-conn-reading? c))) (values (reverse events) i)]
      [else
       (define p (parser c))
       (when (eq? (http1-parser-phase p) 'idle) (set-http1-server-conn-head-start! c now))
       (define r (if scanned?
                     (http1-parser-feed/scanned p buf i end x x-end)
                     (http1-parser-feed/failure p buf i end)))
       (define pevs (if (pair? r) (car r) '()))
       (define next (if (pair? r) (cdr r) end))
       (define failure (and (not (pair? r)) r))
       (define-values (events* stop?) (absorb c pevs events now))
       (cond
         [failure (values (reverse (append (input-failed! c failure) events*)) end)]
         [(or stop? (and (fx= next i) (null? pevs))) (values (reverse events*) next)]
         [else (loop next events* #f)])])))

;; parser events -> engine events (prepended to events, newest first); stop? after a head refused
(define (absorb c pevs events now)
  (let loop ([pevs pevs] [events events])
    (cond
      [(null? pevs) (values events #f)]
      [else
       (define e (car pevs))
       (cond
         [(http-request-head? e)
          (define r (new-request! c e now))
          (cond
            [(req? r)
             (loop (cdr pevs) (cons (http-conn-request (req-id r) e (http1-parser-framing (parser c))) events))]
            [(string? r) (values (cons (fail-head! c 500 'body-limit r) events) #t)]
            [else (values (cons (fail-head! c 413 'body-too-large "Content-Length past the content bound") events) #t)])]
         [(http-body-data? e)
          (set-http1-server-conn-body-activity! c now)
          (loop (cdr pevs) (cons (http-conn-body (req-id (http1-server-conn-in-body c)) (http-body-data-bytes e)) events))]
         [else
          (define r (http1-server-conn-in-body c))
          (set-req-body-done?! r #t)
          (set-http1-server-conn-in-body! c #f)
          (loop (cdr pevs) (cons (http-conn-request-end (req-id r) (http-message-end-trailers e)) events))])])))

;; The content bound of the request with this head; a string, what went wrong, when body-limit raises or
;; returns no bound: that is a failure of this request, whoever's call read its head
(define (content-bound c head)
  (define bound-proc (http-conn-config-body-limit (http1-server-conn-config c)))
  (cond
    [bound-proc
     (define v (attempt (lambda (x) (if (exn? x) (exn-message x) "raised a value that is not an exception"))
                        (bound-proc head)))
     (cond
       [(exact-nonnegative-integer? v) v]
       [(string? v) (string-append "body-limit failed: " v)]
       [else "body-limit returned something other than an exact nonnegative integer"])]
    [else (http-limits-body (limits c))]))

;; the request for a head, queued; #f when its Content-Length is past its bound, a string when there is
;; no bound (content-bound)
(define (new-request! c head now)
  (define p (parser c))
  (define framing (http1-parser-framing p))
  (define bound (content-bound c head))
  (unless (string? bound) (http1-parser-set-body-limit! p bound))
  (cond
    [(string? bound) bound]
    [(and (exact-integer? framing) (> framing bound)) #f]
    [else
     (define id (http1-server-conn-next-id c))
     ;; a plain head is HTTP/1.1 keep-alive or has no Connection, and has no Upgrade or Expect
     ;; (http1-parser-plain?)
     (define plain? (http1-parser-plain? p))
     (define r (req id head
                    (if plain? (eq? (http-request-head-version head) 'http/1.1) (http-keep-alive? head))
                    (or (bytes=? (http-request-head-method head) #"CONNECT")
                        (and (not plain?)
                             (eq? (http-request-head-version head) 'http/1.1)
                             (pair? (http-upgrade-protocols (http-request-head-headers head)))))
                    (and (not plain?) (http-expect-continue? head)) #f #f))
     (set-http1-server-conn-next-id! c (add1 id))
     (set-http1-server-conn-fresh?! c #f)
     (set-http1-server-conn-queue! c (append (http1-server-conn-queue c) (list r)))
     (set-http1-server-conn-in-body! c r)
     (set-http1-server-conn-head-start! c #f)
     (set-http1-server-conn-body-activity! c now)
     r]))

;; a parser error: in content it fails that request's content, otherwise the head
(define (input-failed! c e)
  (define r (http1-server-conn-in-body c))
  (cond
    [r (set-http1-server-conn-input! c 'dead)
       (set-http1-server-conn-in-body! c #f)
       (list (http-conn-body-error (req-id r) (exn:fail:http-status e) (exn:fail:http-kind e) (exn-message e)))]
    [else (list (fail-head! c (exn:fail:http-status e) (exn:fail:http-kind e) (exn-message e)))]))

;; no more input; the engine answers with status (or just closes, for #f) after the queue empties
(define (fail-head! c status kind message)
  (set-http1-server-conn-input! c 'dead)
  (set-http1-server-conn-pending-error! c status)
  (settle! c)
  (http-conn-error status kind message))

;; End of input from the peer: events for a request cut short. Responses still owed go out, then the
;; connection closes.
(define (http1-conn-eof! c now)
  (cond
    [(not (and (eq? (http1-server-conn-state c) 'open) (eq? (http1-server-conn-input c) 'open))) '()]
    [else
     (define phase (http1-parser-phase (parser c)))
     (define r (http1-server-conn-in-body c))
     (set-http1-server-conn-input! c 'eof)
     (set-http1-server-conn-in-body! c #f)
     (begin0
       (cond
         [r (list (http-conn-body-error (req-id r) 400 'incomplete "input ended inside request content"))]
         [(eq? phase 'head) (list (http-conn-error #f 'incomplete "input ended inside a request head"))]
         [else '()])
       (settle! c))]))

;; ---- time

;; (values deadline kind) with kind 'header, 'body or 'idle; (values #f #f) when no timeout runs
(define (deadline c now)
  (define t (timeouts c))
  (define (ms s) (* 1000 s))
  (cond
    [(not (and (eq? (http1-server-conn-state c) 'open) (eq? (http1-server-conn-input c) 'open))) (values #f #f)]
    [else
     (case (http1-parser-phase (parser c))
       [(head)
        (cond
          [(owing? c) (values #f #f)]
          [else
           (when (eq? (http1-server-conn-head-start c) 'pending) (set-http1-server-conn-head-start! c now))
           (values (+ (http1-server-conn-head-start c) (ms (http-timeouts-header t))) 'header)])]
       [(body)
        (define r (http1-server-conn-in-body c))
        ;; the peer may wait for 100 Continue; once the response has started none will come
        (if (and (req-expect-continue? r) (not (req-continue-sent? r)) (not (http1-server-conn-resp c)))
            (values #f #f)
            (values (+ (http1-server-conn-body-activity c) (ms (http-timeouts-body-idle t))) 'body))]
       [(idle)
        (cond
          [(not (owing? c))
           (when (eq? (http1-server-conn-idle-since c) 'pending) (set-http1-server-conn-idle-since! c now))
           (values (+ (http1-server-conn-idle-since c)
                      (ms (if (http1-server-conn-fresh? c) (http-timeouts-header t) (http-timeouts-keep-alive t))))
                   'idle)]
          [else (values #f #f)])]
       [else (values #f #f)])]))

;; whether a request is unanswered or a response in progress
(define (owing? c) (or (pair? (http1-server-conn-queue c)) (and (http1-server-conn-resp c) #t)))

;; A wait for content begins, and the last time that nobody waited began at `since` (-inf.0: there was no
;; wait before; now: another wait is in progress, so nothing is left out). If content
;; is being received, its idle timeout does not count the time between the two; it goes on from what it
;; had counted by `since`, or starts from now when content came after that.
(define (http1-conn-content-wanted! c since now)
  (when (http1-server-conn-in-body c)
    (define activity (http1-server-conn-body-activity c))
    (set-http1-server-conn-body-activity! c (if (> since activity) (- now (- since activity)) now))))

;; ms, or #f; now: the time the idle timer starts from if the connection just became idle
(define (http1-conn-next-deadline c now)
  (define-values (d kind) (deadline c now))
  d)

;; events for a timeout that is due at now
(define (http1-conn-timeout! c now)
  (define-values (d kind) (deadline c now))
  (cond
    [(or (not d) (< now d)) '()]
    [else
     (case kind
       [(header) (list (fail-head! c 408 'header-timeout "request head not complete in time"))]
       [(body)
        (define r (http1-server-conn-in-body c))
        (set-http1-server-conn-input! c 'dead)
        (set-http1-server-conn-in-body! c #f)
        (list (http-conn-body-error (req-id r) 408 'body-timeout "request content stalled"))]
       [(idle) (list (fail-head! c #f 'idle-timeout "connection idle"))])]))

;; ---- output

(define (current-req c id who)
  (unless (eq? (http1-server-conn-state c) 'open)
    (raise-arguments-error who "connection is not open" "state" (http1-server-conn-state c)))
  (define q (http1-server-conn-queue c))
  (unless (and (pair? q) (eqv? (req-id (car q)) id))
    (raise-arguments-error who "not the oldest unanswered request" "id" id
                           "oldest" (if (pair? q) (req-id (car q)) 'none)))
  (car q))

;; 100 Continue for request id if it expects it, has no response yet and its content is not all
;; here; #t when written
(define (http1-conn-continue! c id)
  (define r (current-req c id 'http1-conn-continue!))
  (cond
    [(and (req-expect-continue? r) (not (req-continue-sent? r)) (not (req-body-done? r))
          (not (http1-server-conn-resp c)))
     (set-req-continue-sent?! r #t)
     (byte-buffer-add! (out c) #"HTTP/1.1 100 Continue\r\n\r\n")
     #t]
    [else #f]))

;; an informational response (102-199 except 101) before the final one; not sent to HTTP/1.0
;; requests (RFC 9110 §15.2); #t when written
(define (http1-conn-informational! c id status headers)
  (define r (current-req c id 'http1-conn-informational!))
  (unless (and (exact-integer? status) (<= 100 status 199) (not (= status 101)))
    (raise-argument-error 'http1-conn-informational! "status in 100-199 other than 101" status))
  (when (http1-server-conn-resp c)
    (raise-arguments-error 'http1-conn-informational! "the final response has started" "id" id))
  (cond
    [(eq? (http-request-head-version (req-head r)) 'http/1.0) #f]
    [else
     (define h (if (http-headers? headers) headers (make-http-headers headers)))
     (when (= status 100) (set-req-continue-sent?! r #t))
     (http1-write-response-head! (out c) status h)
     #t]))

(define (http1-conn-respond! c id status headers #:reason [reason #f] #:date [date #f]
                             #:length [len #f] #:body [body #f])
  (define who 'http1-conn-respond!)
  (define r (current-req c id who))
  (when (http1-server-conn-resp c) (raise-arguments-error who "a response has already started" "id" id))
  (unless (and (fixnum? status) (or (fx<= 200 status 999) (fx= status 101)))
    (raise-argument-error who "status 101 or in 200-999" status))
  (unless (or (not date) (bytes? date)) (raise-argument-error who "(or/c #f bytes?)" date))
  (unless (or (not len) (exact-nonnegative-integer? len)) (raise-argument-error who "(or/c #f exact-nonnegative-integer?)" len))
  (unless (or (not body) (bytes? body)) (raise-argument-error who "(or/c #f bytes?)" body))
  (when (and body len (not (= len (bytes-length body))))
    (raise-arguments-error who "#:length differs from the length of #:body" "length" len "body" (bytes-length body)))
  (define last (http1-server-conn-last-head c))
  (cond
    [(and last body (not reason)
          (rendered-bytes last)
          (eq? headers (rendered-headers last))
          (eq? date (rendered-date last))
          (eqv? status (rendered-status last))
          (eq? (http-request-head-method (req-head r)) (rendered-method last))
          (stays-open? c r))
     (respond/rendered! c last body)]
    [else (respond/new! c r who status headers reason date len body)]))

;; whether a response to r, an HTTP/1.1 request, has no Connection field: the connection stays open after it
(define (stays-open? c r)
  (and (req-keep-alive? r)
       (req-body-done? r)
       (eq? (http-request-head-version (req-head r)) 'http/1.1)
       (eq? (http1-server-conn-input c) 'open)
       (not (http1-server-conn-draining? c))))

;; A whole response with the head k; leaves c as http1-conn-finish! does
(define (respond/rendered! c k body)
  (define buf (out c))
  (define bs (rendered-bytes k))
  (define n (bytes-length body))
  (cond
    [(eqv? n (rendered-length k)) (byte-buffer-add! buf bs 0 (bytes-length bs))]
    [else
     (byte-buffer-add! buf bs 0 (rendered-prefix k))
     (byte-buffer-add-decimal! buf n)
     (byte-buffer-add! buf #"\r\n\r\n")])
  (add-content! c body 0 n n)
  (response-done! c #f))

;; After the first response with a key, remembers the key; after the second, also the head, which is in the
;; output from start on. Not when it could be another one the next time (its table or its date has bytes that
;; the application can change) and not when it is long.
(define (remember-head! c method status h date n start)
  (define last (http1-server-conn-last-head c))
  (define table (and last (rendered-headers last)))
  (define again? (and last (eq? h (if (weak-box? table) (weak-box-value table) table)) (eq? date (rendered-date last))
                      (eqv? status (rendered-status last)) (eq? method (rendered-method last))))
  (cond
    [(not again?) (set-http1-server-conn-last-head! c (rendered method status (make-weak-box h) date #f 0 0))]
    [(and (<= (- (byte-buffer-length (out c)) start) rendered-limit)
          (or (not date) (immutable? date)) (unchanging-fields? h))
     (define buf (out c))
     (define bs (subbytes (byte-buffer-bytes buf) start (byte-buffer-length buf)))
     ;; the digits end before the last CRLF CRLF
     (define prefix (let loop ([i (fx- (bytes-length bs) 4)])
                      (if (fx<= 48 (bytes-ref bs (fx- i 1)) 57) (loop (fx- i 1)) i)))
     (set-http1-server-conn-last-head! c (rendered method status h date bs n prefix))]
    [else (void)]))

(define (unchanging-fields? h)
  (for/and ([f (in-list (http-headers-fields h))])
    (and (immutable? (http-field-name f)) (immutable? (http-field-value f)))))

(define (respond/new! c r who status headers reason date len body)
  (define h (if (http-headers? headers) headers (make-http-headers headers)))
  ;; one pass over the caller's fields: framing fields (refused), Connection: close, Date
  (define-values (framed? close-asked? has-date?) (scan-response-fields h))
  (when framed?
    (raise-arguments-error who "the engine sets Content-Length and Transfer-Encoding; use #:length or #:body"))
  (define head (req-head r))
  (define method (http-request-head-method head))
  (define switch? (http-status-switches? method status))
  (when (and switch? (not (req-switch? r)))
    (raise-arguments-error who "101 to a request without Upgrade" "id" (req-id r)))
  (when (and switch? (not (req-body-done? r)))
    (raise-arguments-error who "switching protocols before the request content is all received" "id" (req-id r)))
  (define content-length (if body (bytes-length body) len))
  (define framing (cond
                    [(or switch? (not (http-status-has-body? method status))) 'none]
                    [content-length 'length]
                    [(eq? (http-request-head-version head) 'http/1.1) 'chunked]
                    [else 'close]))
  (define q (http1-server-conn-queue c))
  (define close?
    (and (not switch?)
         (or (not (req-keep-alive? r))
             close-asked?
             (eq? framing 'close)
             (not (req-body-done? r))
             (and (null? (cdr q))
                  (not (http1-server-conn-pending-error c))
                  (or (not (eq? (http1-server-conn-input c) 'open)) (http1-server-conn-draining? c))))))
  ;; the caller's fields, then the engine's: Date, framing, Connection
  (define buf (out c))
  ;; not needed when the response is complete below
  (unless body (set-http1-server-conn-resp-mark! c (byte-buffer-mark-now buf)))
  (define start (byte-buffer-length buf))
  ;; the only one of these writes that can fail, before it writes anything
  (http1-write-status-line! buf status reason)
  (http1-write-fields-only! buf h)
  (when (and date (not has-date?)) (http1-write-field! buf #"Date" date))
  (case framing
    [(length) (write-content-length! buf content-length)]
    [(chunked) (http1-write-field! buf #"Transfer-Encoding" #"chunked")]
    [(none) (when (and content-length (or (bytes=? method #"HEAD") (= status 304)))
              (write-content-length! buf content-length))]
    [else (void)])
  (cond
    [(and close? (not close-asked?)) (http1-write-field! buf #"Connection" #"close")]
    [(and (not close?) (not switch?) (eq? (http-request-head-version head) 'http/1.0))
     (http1-write-field! buf #"Connection" #"keep-alive")]
    [else (void)])
  (byte-buffer-add! buf #"\r\n")
  (cond
    [switch?
     (set-http1-server-conn-queue! c (cdr q))
     (set-http1-server-conn-state! c 'upgraded)]
    [body
     ;; a whole response: framing is length, or none when it can have no content
     (when (eq? framing 'length)
       (when (and (not close?) (not reason) (eq? h headers) (eq? (http-request-head-version head) 'http/1.1))
         (remember-head! c method status h date content-length start))
       (add-content! c body 0 content-length content-length))
     (response-done! c close?)]
    [else
     (set-http1-server-conn-resp! c framing)
     (set-http1-server-conn-resp-remaining! c content-length)
     (set-http1-server-conn-resp-close?! c close?)]))

;; (values framed? close-asked? has-date?) of a response's own fields
(define (scan-response-fields h)
  (for/fold ([framed? #f] [close? #f] [date? #f]) ([f (in-list (http-headers-fields h))])
    (define k (http-field-key f))
    (cond
      [(or (bytes=? k #"content-length") (bytes=? k #"transfer-encoding")) (values #t close? date?)]
      [(bytes=? k #"connection")
       (values framed? (or close? (for/or ([e (in-list (http-list-elements (http-field-value f)))]) (ascii-ci=? e #"close"))) date?)]
      [(bytes=? k #"date") (values framed? close? #t)]
      [else (values framed? close? date?)])))

(define (write-content-length! buf n) (http1-write-field! buf #"Content-Length" n))

(define (check-resp c who)
  (unless (and (eq? (http1-server-conn-state c) 'open) (http1-server-conn-resp c))
    (raise-arguments-error who "no response in progress")))

(define (http1-conn-send-body! c bs [start 0] [end (bytes-length bs)])
  (check-resp c 'http1-conn-send-body!)
  ;; all of it here: content goes out by reference, so a range that is wrong would show up at the write,
  ;; which takes every failure for the peer's
  (unless (bytes? bs) (raise-argument-error 'http1-conn-send-body! "bytes?" bs))
  (unless (and (exact-nonnegative-integer? start) (exact-nonnegative-integer? end) (<= start end (bytes-length bs)))
    (raise-arguments-error 'http1-conn-send-body! "not a range of the byte string" "start" start "end" end
                           "length" (bytes-length bs)))
  (define n (- end start))
  (case (http1-server-conn-resp c)
    [(none) (void)]
    [(length)
     (define left (http1-server-conn-resp-remaining c))
     (when (> n left)
       (raise-arguments-error 'http1-conn-send-body! "content past its Content-Length" "remaining" left "given" n))
     (add-content! c bs start end n)
     (set-http1-server-conn-resp-remaining! c (- left n))]
    [(chunked) (http1-write-chunk! (out c) bs start end)]
    [(close) (add-content! c bs start end n)]))

;; content of ref-threshold bytes or more goes out by reference: one copy fewer, and no output
;; buffer grown to the size of the largest response
(define ref-threshold 16384)

(define (add-content! c bs start end n)
  (if (fx>= n ref-threshold)
      (byte-buffer-add-ref! (out c) bs start end)
      (byte-buffer-add! (out c) bs start end)))

;; end of the response; trailers are sent only with chunked framing
(define (http1-conn-finish! c [trailers empty-http-headers])
  (check-resp c 'http1-conn-finish!)
  (define h (if (http-headers? trailers) trailers (make-http-headers trailers)))
  (case (http1-server-conn-resp c)
    [(length)
     (unless (= 0 (http1-server-conn-resp-remaining c))
       (raise-arguments-error 'http1-conn-finish! "content shorter than its Content-Length"
                              "missing" (http1-server-conn-resp-remaining c)))]
    [(chunked) (http1-write-last-chunk! (out c) h)]
    [else (void)])
  (set-http1-server-conn-resp! c #f)
  (response-done! c (http1-server-conn-resp-close? c)))

;; the oldest request is answered, and no response is in progress
(define (response-done! c close?)
  (set-http1-server-conn-queue! c (cdr (http1-server-conn-queue c)))
  (cond
    [close?
     (set-http1-server-conn-input! c 'dead)
     (set-http1-server-conn-state! c 'closing)]
    [else (settle! c)]))

;; whether a response was started and not finished
(define (http1-conn-responding? c) (and (http1-server-conn-resp c) #t))

;; Takes back the response in progress, when no output was taken since it started: its request is then
;; unanswered again. -> whether it did
(define (http1-conn-retract! c)
  (define m (http1-server-conn-resp-mark c))
  (cond
    [(and m (http1-server-conn-resp c))
     (byte-buffer-return! (out c) m)
     (set-http1-server-conn-resp-mark! c #f)
     (set-http1-server-conn-resp! c #f)
     #t]
    [else #f]))

;; when nothing is owed: answer a pending error, close if input is over, or start the idle timer (or
;; the header timer, when a head is half here)
(define (settle! c)
  (when (and (eq? (http1-server-conn-state c) 'open)
             (null? (http1-server-conn-queue c))
             (not (http1-server-conn-resp c)))
    (define status (http1-server-conn-pending-error c))
    (cond
      [status
       (http1-write-response-head! (out c) status '((#"Connection" . #"close") (#"Content-Length" . #"0")))
       (set-http1-server-conn-state! c 'closing)]
      [(or (not (eq? (http1-server-conn-input c) 'open)) (http1-server-conn-draining? c))
       (set-http1-server-conn-state! c 'closing)]
      [else
       (set-http1-server-conn-idle-since! c 'pending)
       (when (eq? (http1-parser-phase (parser c)) 'head) (set-http1-server-conn-head-start! c 'pending))])))

;; the bytes to send, and the output emptied; after this a 'closing connection is 'closed
(define (http1-conn-take-output! c)
  (begin0 (byte-buffer-take! (out c))
          (output-sent! c)))

;; (write bytes start end) for each part of the output in order, without copying, then as
;; http1-conn-take-output!. When write escapes, the output stays.
(define (http1-conn-write-output! c write)
  (byte-buffer-write! (out c) write)
  (output-sent! c))

;; the size of the output when http1-conn-write-output! may call write more than once, else #f
(define (http1-conn-output-parted-size c)
  (and (byte-buffer-parted? (out c)) (byte-buffer-size (out c))))

;; whether the output has content by reference that its owner can still change
(define (http1-conn-output-borrowed? c) (byte-buffer-borrows? (out c)))

(define (http1-conn-output-size c) (byte-buffer-size (out c)))

;; the output, which stays, copied to the start of bs, which has room for it
(define (http1-conn-copy-output! c bs) (byte-buffer-copy! (out c) bs))

;; a copy of the output, which stays, without its first n bytes
(define (http1-conn-output-from c n)
  (define bs (make-bytes (fx- (byte-buffer-size (out c)) n)))
  (byte-buffer-copy! (out c) bs n)
  bs)

(define (output-sent! c)
  (when (http1-server-conn-resp-mark c) (set-http1-server-conn-resp-mark! c #f))
  (when (eq? (http1-server-conn-state c) 'closing) (set-http1-server-conn-state! c 'closed)))

(define (http1-conn-output-pending? c)
  (define b (out c))
  (or (fx> (byte-buffer-length b) 0) (byte-buffer-parted? b)))

;; Graceful stop: no new request is read; the requests already received are answered, then the
;; connection closes (at once when it is idle).
(define (http1-conn-shutdown! c)
  (set-http1-server-conn-draining?! c #t)
  (when (and (eq? (http1-server-conn-state c) 'open)
             (memq (http1-parser-phase (parser c)) '(idle head)))
    (set-http1-server-conn-input! c 'dead))
  (settle! c))
