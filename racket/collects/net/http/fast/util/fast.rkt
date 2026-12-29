#lang racket/base
;; The fast lane (README "H13"): a path through the server that works on offsets into the input
;; bytes and writes responses straight into an output buffer, with no request or response values.
;; The server component takes it for a plain HTTP/1.1 head that keeps the connection, while the
;; connection is idle (wire/util/scan.rkt); everything else, and every request the router declines,
;; goes through the full engine and the #:routes and #:handler.
;;
;; Routes and response heads are data written once in the application; macros turn them into code
;; at compile time:
;;  - (fast-router [METHOD "/literal" handler] [METHOD "/prefix/:name" handler] ... [#:else h])
;;    is a procedure (v out): byte comparisons unrolled from the literals, no table at run time.
;;    A handler takes (v out) for a literal path and (v out s e) for a pattern, [s, e) of
;;    (fast-request-bytes v) being the last segment of the path (no "/" in it, not empty). It
;;    answers with fast-respond! and returns anything but #f, or returns #f, having written nothing,
;;    to send the request the full way; it is called once for a request. Without #:else, a path no clause
;;    matches goes the full way.
;;  - (define-response-head id status ([name value] ...)) checks the status, names and values when
;;    the module is compiled and makes the status line and those fields one bytes value.
;; fast-respond! adds the server's fields (Server), Date and Content-Length; no content for HEAD, and
;; neither content nor Content-Length for a status that has none (204, 304).

(require (for-syntax racket/base
                     "../../message/util/syntax.rkt"
                     "../../message/util/status.rkt")
         racket/fixnum
         "../../wire/util/scan.rkt")

(provide fast-router
         define-response-head
         fast-respond!
         range=?
         fast-request-bytes
         fast-request-method
         fast-request-path
         ;; for the server components
         fast-answer!
         fast-respond-failure!
         make-wbuf
         wbuf-bs
         wbuf-n
         wbuf-reset!
         wbuf-set-date!
         set-wbuf-extra!)

;; the request a fast handler gets: its bytes, and the method and path as ranges of them
(define (fast-request-bytes v) (rview-bs v))
(define (fast-request-method v) (subbytes (rview-bs v) (rview-ms v) (rview-me v)))
(define (fast-request-path v) (subbytes (rview-bs v) (rview-ts v) (rview-pe v)))

;; ---- output buffer

;; extra: field lines the server adds to every response (Server), #"" for none; date: the Date
;; value it was last given, date-line its field line; mark: n before the response being made
(struct wbuf ([bs #:mutable] [n #:mutable] [extra #:mutable] [date #:mutable] [date-line #:mutable]
                             [mark #:mutable])
  #:authentic #:sealed)

(define initial-size 4096)
(define (make-wbuf [size initial-size]) (wbuf (make-bytes size) 0 #"" #f #"" 0))

;; Empties w, which keeps its bytes for the next responses. When there are more than `keep` of them, only
;; as long as it holds more than `keep` each time: they would be made again for every large response.
(define (wbuf-reset! w keep)
  ;; keep comes from the configuration, so it may be more than a fixnum
  (when (and (> (bytes-length (wbuf-bs w)) keep) (<= (wbuf-n w) keep))
    (set-wbuf-bs! w (make-bytes initial-size)))
  (set-wbuf-n! w 0))

;; date: bytes, or #f for no Date
(define (wbuf-set-date! w date)
  (unless (eq? date (wbuf-date w))
    (set-wbuf-date! w date)
    (set-wbuf-date-line! w (if date (bytes-append #"Date: " date #"\r\n") #""))))

(define (reserve! w more)
  (define bs (wbuf-bs w))
  (define need (fx+ (wbuf-n w) more))
  (when (fx> need (bytes-length bs))
    (define nb (make-bytes (fxmax need (fx* 2 (bytes-length bs)))))
    (bytes-copy! nb 0 bs 0 (wbuf-n w))
    (set-wbuf-bs! w nb)))

(define (add! w b)
  (define len (bytes-length b))
  (reserve! w len)
  (bytes-copy! (wbuf-bs w) (wbuf-n w) b)
  (set-wbuf-n! w (fx+ (wbuf-n w) len)))

;; the decimal digits of n >= 0
(define (add-digits! w n)
  (define len (let count ([n n] [k 1]) (if (fx< n 10) k (count (fxquotient n 10) (fx+ k 1)))))
  (reserve! w len)
  (define bs (wbuf-bs w))
  (define at (wbuf-n w))
  (let put ([n n] [i (fx+ at (fx- len 1))])
    (bytes-set! bs i (fx+ 48 (fxremainder n 10)))
    (unless (fx< n 10) (put (fxquotient n 10) (fx- i 1))))
  (set-wbuf-n! w (fx+ at len)))

;; ---- responses

;; content?: whether a response with this status can have content
(struct response-head (bytes content?) #:authentic #:sealed)

(define-syntax (define-response-head stx)
  (syntax-case stx ()
    [(_ id status ([name value] ...))
     (let ([code (syntax-e #'status)]
           [names (map syntax-e (syntax->list #'(name ...)))]
           [values (map syntax-e (syntax->list #'(value ...)))])
       (unless (and (exact-integer? code) (<= 200 code 599))
         (raise-syntax-error #f "status: 200 to 599" stx #'status))
       (for ([n names] [s (syntax->list #'(name ...))])
         (unless (and (bytes? n) (token? n)) (raise-syntax-error #f "field name: a token" stx s))
         (when (member (ascii-downcase n) '(#"date" #"content-length" #"connection" #"transfer-encoding"))
           (raise-syntax-error #f "field name: added by fast-respond!" stx s)))
       (for ([v values] [s (syntax->list #'(value ...))])
         (unless (and (bytes? v) (field-value? v)) (raise-syntax-error #f "field value" stx s)))
       (with-syntax ([bs (apply bytes-append
                                (string->bytes/utf-8 (format "HTTP/1.1 ~a " code))
                                (http-status-reason code) #"\r\n"
                                (for/list ([n names] [v values]) (bytes-append n #": " v #"\r\n")))]
                     [content? (not (http-status-without-content? code))])
         #'(define id (response-head bs content?))))]))

;; head, the server's fields, Date, Content-Length, and body (none for HEAD); a head with a status that
;; has no content: neither of the last two
(define (fast-respond! w v head body)
  (unless (and (wbuf? w) (rview? v) (response-head? head) (bytes? body))
    (raise-arguments-error 'fast-respond! "expected a fast output, request, response head and bytes"
                           "output" w "request" v "head" head "body" body))
  (add! w (response-head-bytes head))
  (add! w (wbuf-extra w))
  (add! w (wbuf-date-line w))
  (cond
    [(response-head-content? head)
     (add! w #"Content-Length: ")
     (add-digits! w (bytes-length body))
     (add! w #"\r\n\r\n")
     (unless (head-method? v) (add! w body))]
    [else (add! w #"\r\n")]))

;; The request whose head starts at start in bs: when the head is complete and plain HTTP/1.1, keeps
;; the connection, and router answers it, adds the response to w and returns the index after the
;; head; otherwise, with w as it was, 'declined when router was asked and did not answer it, or #f.
;; When router raises, what it added is still in w.
(define (fast-answer! router v w bs start end limits)
  (define n (wbuf-n w))
  (set-wbuf-mark! w n)
  (define next (scan-request-head! v bs start end limits))
  (and (fixnum? next) (rview-keep-alive? v) (eq? (rview-version v) 'http/1.1)
       (cond
         [(router v w) next]
         [else (set-wbuf-n! w n) 'declined])))

;; 500 with Connection: close, for a router that raised in fast-answer!, in place of what it added;
;; the server closes the connection after it
(define (fast-respond-failure! w)
  (set-wbuf-n! w (wbuf-mark w))
  (add! w #"HTTP/1.1 500 Internal Server Error\r\n")
  (add! w (wbuf-extra w))
  (add! w (wbuf-date-line w))
  (add! w #"Connection: close\r\nContent-Length: 0\r\n\r\n"))

(define (head-method? v)
  (define bs (rview-bs v))
  (define ms (rview-ms v))
  (and (fx= (fx- (rview-me v) ms) 4) (range=? bs ms (fx+ ms 4) #"HEAD")))

;; ---- routes

;; [s, e) of bs is the bytes of c
(define (range=? bs s e c)
  (and (fx= (fx- e s) (bytes-length c))
       (let loop ([i s] [j 0])
         (or (fx= i e) (and (fx= (bytes-ref bs i) (bytes-ref c j)) (loop (fx+ i 1) (fx+ j 1)))))))

;; [s, s + length of lit) of bs is lit, unrolled; the caller knows the range is inside bs
(define-syntax (bytes-at=? stx)
  (syntax-case stx ()
    [(_ bs s lit)
     (with-syntax ([(check ...) (for/list ([b (in-bytes (syntax-e #'lit))] [k (in-naturals)])
                                  #`(fx= (bytes-ref bs (fx+ s #,k)) #,b))])
       #'(and check ...))]))

(define (segment-end? bs s e)
  (and (fx< s e) (let loop ([i s]) (or (fx= i e) (and (not (fx= (bytes-ref bs i) 47)) (loop (fx+ i 1)))))))

(define-syntax (fast-router stx)
  (define (clause c)
    (syntax-case c ()
      [(method path handler)
       (let* ([m (string->bytes/utf-8 (symbol->string (syntax-e #'method)))]
              [p (syntax-e #'path)]
              [param (regexp-match #rx"^(.*/):[a-z][a-z0-9-]*$" p)]
              [lit (string->bytes/utf-8 (if param (cadr param) p))])
         (unless (token? m) (raise-syntax-error #f "method: a token" stx #'method))
         (unless (regexp-match? #rx"^/[A-Za-z0-9._~/-]*$" (if param (cadr param) p))
           (raise-syntax-error #f "path: a literal of unreserved characters and \"/\"" stx #'path))
         (with-syntax ([m m] [mlen (bytes-length m)] [lit lit] [llen (bytes-length lit)])
           (if param
               #'[(and (fx= (fx- me ms) mlen) (bytes-at=? bs ms m)
                       (fx> (fx- pe ts) llen) (bytes-at=? bs ts lit) (segment-end? bs (fx+ ts llen) pe))
                  (handler v out (fx+ ts llen) pe)]
               #'[(and (fx= (fx- me ms) mlen) (bytes-at=? bs ms m)
                       (fx= (fx- pe ts) llen) (bytes-at=? bs ts lit))
                  (handler v out)])))]))
  (syntax-case stx ()
    [(_ c ... #:else other)
     (with-syntax ([(clauses ...) (map clause (syntax->list #'(c ...)))])
       #'(lambda (v out)
           (let ([bs (rview-bs v)] [ms (rview-ms v)] [me (rview-me v)] [ts (rview-ts v)] [pe (rview-pe v)])
             (cond clauses ... [else (other v out)]))))]
    [(_ c ...) #'(fast-router c ... #:else (lambda (v out) #f))]))
