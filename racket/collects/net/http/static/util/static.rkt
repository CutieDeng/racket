#lang racket/base
;; What to answer for a stored representation (a file): content types by extension, validators
;; (ETag, Last-Modified), conditional requests (RFC 9110 §13) and ranges (RFC 9110 §14). Pure: the
;; caller passes the size and modification time and sends what the plan says.
;;
;; static-plan evaluates in the order of RFC 9110 §13.2.2: If-Match, else If-Unmodified-Since
;; (412); If-None-Match (304 for GET and HEAD, else 412), else If-Modified-Since (304, GET and HEAD
;; only); then for GET a Range, used only when If-Range (if any) matches. One satisfiable range gives
;; 206; none gives 416; more than one gives the whole representation with 200 (RFC 9110 §14.2 lets a
;; server ignore Range), as does a Range that does not parse.

(require racket/string
         racket/list
         "../../message/util/headers.rkt"
         "../../message/util/date.rkt")

(provide default-mime-types
         mime-type-for
         static-etag
         parse-entity-tags
         parse-byte-ranges
         (struct-out static-plan)
         make-static-plan)

;; extension (lower case, without the dot) -> content type
(define default-mime-types
  (for/hash ([p (in-list
                 '(("html" . #"text/html; charset=utf-8") ("htm" . #"text/html; charset=utf-8")
                   ("css" . #"text/css; charset=utf-8") ("js" . #"text/javascript; charset=utf-8")
                   ("mjs" . #"text/javascript; charset=utf-8") ("json" . #"application/json")
                   ("map" . #"application/json") ("txt" . #"text/plain; charset=utf-8")
                   ("md" . #"text/markdown; charset=utf-8") ("csv" . #"text/csv; charset=utf-8")
                   ("xml" . #"application/xml") ("svg" . #"image/svg+xml") ("png" . #"image/png")
                   ("jpg" . #"image/jpeg") ("jpeg" . #"image/jpeg") ("gif" . #"image/gif")
                   ("webp" . #"image/webp") ("avif" . #"image/avif") ("ico" . #"image/vnd.microsoft.icon")
                   ("wasm" . #"application/wasm") ("pdf" . #"application/pdf") ("zip" . #"application/zip")
                   ("gz" . #"application/gzip") ("woff" . #"font/woff") ("woff2" . #"font/woff2")
                   ("ttf" . #"font/ttf") ("otf" . #"font/otf") ("mp3" . #"audio/mpeg") ("ogg" . #"audio/ogg")
                   ("wav" . #"audio/wav") ("mp4" . #"video/mp4") ("webm" . #"video/webm")
                   ("rktd" . #"text/plain; charset=utf-8") ("rkt" . #"text/plain; charset=utf-8")))])
    (values (car p) (cdr p))))

;; name: the file name as a string
(define (mime-type-for name [table default-mime-types] #:default [default #"application/octet-stream"])
  (define m (regexp-match #rx"[.]([^./]+)$" name))
  (or (and m (hash-ref table (string-downcase (cadr m)) #f)) default))

;; A strong validator from the size and the modification time (as nginx makes it)
(define (static-etag size mtime)
  (string->bytes/latin-1 (format "\"~a-~a\"" (number->string mtime 16) (number->string size 16))))

;; An If-Match / If-None-Match value -> '* , a list of (cons weak? opaque-tag-with-quotes), or #f
;; when it does not parse
(define (parse-entity-tags v)
  (define s (string-trim (bytes->string/latin-1 v)))
  (cond
    [(string=? s "*") '*]
    [else
     (let loop ([s s] [acc '()])
       (define m (regexp-match #px"^[ \t]*(W/)?(\"[\x21\x23-\x7e\x80-\xff]*\")[ \t]*(,|$)(.*)$" s))
       (cond
         [(not m) (and (regexp-match? #px"^[ \t,]*$" s) (pair? acc) (reverse acc))]
         [else
          (define acc* (cons (cons (and (cadr m) #t) (string->bytes/latin-1 (caddr m))) acc))
          (if (string=? (cadddr m) "") (reverse acc*) (loop (list-ref m 4) acc*))]))]))

;; A Range value and the size -> #f (absent, does not parse, or not bytes), 'unsatisfiable, or a list
;; of (cons start end) with end exclusive, in the order given
(define (parse-byte-ranges v size)
  (define m (regexp-match #px#"^[ \t]*bytes[ \t]*=(.*)$" v))
  (and m
       (let ([specs (map (lambda (s) (bytes-trim s)) (regexp-split #rx#"," (cadr m)))])
         (define parsed
           (for/list ([s (in-list specs)] #:unless (equal? s #""))
             (cond
               [(regexp-match #px#"^([0-9]{1,18})-([0-9]{1,18})?$" s)
                => (lambda (m)
                     (define first (string->number (bytes->string/latin-1 (cadr m))))
                     (define last (and (caddr m) (string->number (bytes->string/latin-1 (caddr m)))))
                     (cond
                       [(and last (< last first)) 'bad]
                       [(>= first size) 'unsatisfiable]
                       [else (cons first (if last (min size (add1 last)) size))]))]
               [(regexp-match #px#"^-([0-9]{1,18})$" s)
                => (lambda (m)
                     (define n (string->number (bytes->string/latin-1 (cadr m))))
                     (if (or (zero? n) (zero? size)) 'unsatisfiable (cons (max 0 (- size n)) size)))]
               [else 'bad])))
         (cond
           [(or (null? parsed) (memq 'bad parsed)) #f]
           [else
            (define ok (filter pair? parsed))
            (if (null? ok) 'unsatisfiable ok)]))))

(define (bytes-trim s)
  (cadr (regexp-match #px#"^[ \t]*(.*?)[ \t]*$" s)))

;; status: 200, 206, 304, 405, 412 or 416; headers: (cons name value) to send; range: for 206 the
;; (cons start end) to send, end exclusive; length: bytes of content to send (for HEAD the length a
;; GET gets)
(struct static-plan (status headers range length) #:transparent
  #:sealed)

;; method: bytes; headers: the request's http-headers; size: bytes; mtime: seconds;
;; etag: bytes or #f
(define (make-static-plan method headers size mtime #:etag [etag (static-etag size mtime)])
  (define get-or-head? (or (bytes=? method #"GET") (bytes=? method #"HEAD")))
  (define validators
    (append (if etag (list (cons #"ETag" etag)) '())
            (list (cons #"Last-Modified" (seconds->http-date mtime)))))
  (define (header name) (http-headers-ref headers name #f))
  (define (date name) (let ([v (header name)]) (and v (http-date->seconds v))))
  (define (matches? tags weak-ok?)
    (or (eq? tags '*)
        (and etag
             (for/or ([t (in-list tags)])
               (and (or weak-ok? (not (car t))) (bytes=? (cdr t) (strip-weak etag))
                    (or weak-ok? (not (weak? etag))))))))
  ;; a field that does not parse matches nothing; its presence still skips the date field
  (define if-match (let ([v (header #"if-match")]) (and v (or (parse-entity-tags v) '()))))
  (define if-none-match (let ([v (header #"if-none-match")]) (and v (or (parse-entity-tags v) '()))))
  (cond
    [(not get-or-head?) (static-plan 405 '((#"Allow" . #"GET, HEAD")) #f 0)]
    [(and if-match (not (matches? if-match #f))) (static-plan 412 '() #f 0)]
    [(and (not if-match) (let ([d (date #"if-unmodified-since")]) (and d (> mtime d)))) (static-plan 412 '() #f 0)]
    [(and if-none-match (matches? if-none-match #t)) (static-plan 304 validators #f 0)]
    [(and (not if-none-match) (let ([d (date #"if-modified-since")]) (and d (<= mtime d))))
     (static-plan 304 validators #f 0)]
    [else
     (define base (cons '(#"Accept-Ranges" . #"bytes") validators))
     (define ranges (and (bytes=? method #"GET")
                         (header #"range")
                         (if-range-ok? (header #"if-range") etag mtime)
                         (parse-byte-ranges (header #"range") size)))
     (cond
       [(eq? ranges 'unsatisfiable)
        (static-plan 416 (cons (cons #"Content-Range" (string->bytes/latin-1 (format "bytes */~a" size))) base) #f 0)]
       [(and ranges (= (length ranges) 1))
        (define r (car ranges))
        (static-plan 206 (cons (cons #"Content-Range" (string->bytes/latin-1 (format "bytes ~a-~a/~a" (car r) (sub1 (cdr r)) size)))
                               base)
                     r (- (cdr r) (car r)))]
       [else (static-plan 200 base #f size)])]))

(define (weak? tag) (and (>= (bytes-length tag) 2) (bytes=? (subbytes tag 0 2) #"W/")))
(define (strip-weak tag) (if (weak? tag) (subbytes tag 2) tag))

;; If-Range: absent, or a strong entity tag equal to ours, or a date equal to Last-Modified
(define (if-range-ok? v etag mtime)
  (cond
    [(not v) #t]
    [(regexp-match? #rx#"^[ \t]*(W/)?\"" v)
     (define tags (parse-entity-tags v))
     (and (pair? tags) (null? (cdr tags)) (not (car (car tags))) etag (not (weak? etag))
          (bytes=? (cdr (car tags)) etag))]
    [else
     (define d (http-date->seconds v))
     (and d (= d mtime))]))
