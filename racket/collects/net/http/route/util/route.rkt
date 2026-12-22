#lang racket/base
;; Routing: a method and a path pattern to a handler.
;;
;; Patterns are paths of segments separated by "/": a literal segment matches the same text after
;; percent-decoding; ":name" matches one segment and binds it; "*name", last only, matches the rest
;; of the path, one segment or more (so "/f/*p" matches "/f/" with p "" but not "/f"), and binds it
;; joined by "/". "/a" and "/a/" are different
;; paths. A handler is (request params -> result) with params an immutable hasheq of symbols to
;; strings (decoded, UTF-8).
;;
;; Matching: among the routes whose pattern matches the path, literal segments come before ":"
;; segments and those before "*" at each position (depth first), and the first route that accepts
;; the method wins; HEAD also goes to a GET route when no route takes HEAD. A path some route
;; matches with no route for its method gives 405 with Allow; a path no route matches goes to the
;; not-found handler (404 by default); a path with a bad percent escape or text that is not UTF-8
;; gives 400.

(require racket/list
         racket/fixnum
         racket/string
         racket/bytes
         "../../wire/util/buffer.rkt"
         "../../server/util/message.rkt")

(provide route
         route?
         route-methods
         route-pattern
         route-handler
         make-router
         router?
         router-match
         router->handler
         http-path-segments)

;; methods: #f for any, else a list of method bytes
(struct route (methods pattern handler segments)
  #:name route-struct #:constructor-name make-route
  #:property prop:custom-write
  (lambda (r port mode) (fprintf port "#<route ~a ~a>" (or (route-methods r) "*") (route-pattern r)))
  #:sealed)

;; method: '* for any; a method as a symbol, string or bytes; or a list of them
(define (route method pattern handler)
  (define who 'route)
  (unless (procedure-arity-includes? handler 2) (raise-argument-error who "(-> http-request? hash? any)" handler))
  (make-route (parse-methods who method) pattern handler (parse-pattern who pattern)))

(define (parse-methods who m)
  (define (one x)
    (define b (cond [(symbol? x) (string->bytes/utf-8 (symbol->string x))]
                    [(string? x) (string->bytes/utf-8 x)]
                    [else x]))
    (unless (and (bytes? b) (regexp-match? #px#"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$" b))
      (raise-argument-error who "a method: '*, a token as a symbol, string or bytes, or a list of them" m))
    b)
  (cond
    [(eq? m '*) #f]
    [(list? m) (remove-duplicates (map one m))]
    [else (list (one m))]))

;; segments: list of (cons 'literal bytes), (cons 'param symbol), (cons 'rest symbol)
(define (parse-pattern who pattern)
  (unless (and (string? pattern) (string-prefix? pattern "/"))
    (raise-argument-error who "a path pattern starting with /" pattern))
  (define segs
    (for/list ([s (in-list (cdr (string-split pattern "/" #:trim? #f)))])
      (cond
        [(and (string-prefix? s ":") (> (string-length s) 1)) (cons 'param (string->symbol (substring s 1)))]
        [(and (string-prefix? s "*") (> (string-length s) 1)) (cons 'rest (string->symbol (substring s 1)))]
        [else (cons 'literal (string->bytes/utf-8 s))])))
  (for ([s (in-list (drop-right segs (min 1 (length segs))))])
    (when (eq? (car s) 'rest) (raise-arguments-error who "a * segment must be the last" "pattern" pattern)))
  (define names (for/list ([s (in-list segs)] #:unless (eq? (car s) 'literal)) (cdr s)))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-arguments-error who "a name is bound twice" "pattern" pattern))
  segs)

;; ---- the router: a tree of segments

(struct node ([literals #:mutable] ; list of (cons bytes node): few per node, so bytes=? beats hashing
              [param #:mutable]  ; node or #f
              [ends #:mutable]   ; routes ending here, in order
              [rests #:mutable]) ; routes with a * segment here, in order
  #:authentic #:sealed)
(struct router (root)
  #:authentic #:sealed)

(define (new-node) (node '() #f '() '()))

(define (literal-ref n seg)
  (let loop ([l (node-literals n)])
    (cond
      [(null? l) #f]
      [(bytes=? (car (car l)) seg) (cdr (car l))]
      [else (loop (cdr l))])))

(define (literal-ref! n seg)
  (or (literal-ref n seg)
      (let ([m (new-node)])
        (set-node-literals! n (cons (cons seg m) (node-literals n)))
        m)))

(define (make-router routes)
  (for ([r (in-list routes)])
    (unless (route? r) (raise-argument-error 'make-router "(listof route?)" routes)))
  (define root (new-node))
  (for ([r (in-list routes)])
    (let loop ([n root] [segs (route-segments r)])
      (cond
        [(null? segs) (set-node-ends! n (append (node-ends n) (list r)))]
        [else
         (case (car (car segs))
           [(literal) (loop (literal-ref! n (cdr (car segs))) (cdr segs))]
           [(param)
            (unless (node-param n) (set-node-param! n (new-node)))
            (loop (node-param n) (cdr segs))]
           [(rest) (set-node-rests! n (append (node-rests n) (list r)))])])))
  ;; the tree is not changed after this
  (router root))

;; The segments of a path (bytes starting with /), percent-decoded; #f when an escape is bad. A
;; segment without "%" is only copied (README, "H10").
(define (http-path-segments path)
  (define n (bytes-length path))
  (and (fx> n 0)
       (fx= (bytes-ref path 0) 47)
       (let loop ([s 1] [i 1] [pct? #f] [acc '()])
         (cond
           [(or (fx= i n) (fx= (bytes-ref path i) 47))
            (define d (if pct? (percent-decode (subbytes path s i)) (subbytes path s i)))
            (cond
              [(not d) #f]
              [(fx= i n) (reverse (cons d acc))]
              [else (loop (fx+ i 1) (fx+ i 1) #f (cons d acc))])]
           [else (loop s (fx+ i 1) (or pct? (fx= (bytes-ref path i) 37)) acc)]))))

(define (hex-value b)
  (cond [(<= 48 b 57) (- b 48)] [(<= 65 b 70) (- b 55)] [(<= 97 b 102) (- b 87)] [else #f]))

(define (percent-decode bs)
  (define n (bytes-length bs))
  (cond
    [(not (for/or ([b (in-bytes bs)]) (= b 37))) bs]
    [else
     (define out (make-byte-buffer n))
     (let loop ([i 0])
       (cond
         [(= i n) (byte-buffer->bytes out)]
         [(= (bytes-ref bs i) 37)
          (define hi (and (< (+ i 2) n) (hex-value (bytes-ref bs (+ i 1)))))
          (define lo (and hi (hex-value (bytes-ref bs (+ i 2)))))
          (and lo (begin (byte-buffer-add-byte! out (+ (* 16 hi) lo)) (loop (+ i 3))))]
         [else (byte-buffer-add-byte! out (bytes-ref bs i)) (loop (add1 i))]))]))

;; method, path: bytes -> one of
;;   (list 'match route params)
;;   (list 'method-not-allowed allowed-methods)   ; sorted bytes, HEAD added where GET is
;;   'not-found
;;   'bad-path
(define (router-match r method path)
  (define segs (http-path-segments path))
  (cond
    [(not segs) 'bad-path]
    [else
     (define (accepts? rt m) (or (not (route-methods rt)) (member m (route-methods rt))))
     ;; the first candidate in priority order that takes the method; all candidates only when none does
     (define hit (or (first-match (router-root r) segs '() (lambda (rt) (accepts? rt method)))
                     (and (bytes=? method #"HEAD") (first-match (router-root r) segs '() (lambda (rt) (accepts? rt #"GET"))))))
     (cond
       [hit
        (define params (bind (car hit) (cdr hit)))
        (if params (list 'match (car hit) params) 'bad-path)]
       [else
        ;; candidates: (cons route bound) in priority order, bound the bound segments in order
        (define candidates (collect (router-root r) segs '()))
        (cond
          [(null? candidates) 'not-found]
          [else
           (define ms (remove-duplicates (append* (map (lambda (c) (route-methods (car c))) candidates))))
           (list 'method-not-allowed
                 (sort (if (and (member #"GET" ms) (not (member #"HEAD" ms))) (cons #"HEAD" ms) ms) bytes<?))])])]))

;; the first of collect's candidates whose route satisfies ok?, without making the others; #f if none
(define (first-match n segs bound ok?)
  (or (cond
        [(null? segs)
         (for/first ([rt (in-list (node-ends n))] #:when (ok? rt)) (cons rt (reverse bound)))]
        [else
         (or (let ([next (literal-ref n (car segs))])
               (and next (first-match next (cdr segs) bound ok?)))
             (and (node-param n) (first-match (node-param n) (cdr segs) (cons (car segs) bound) ok?)))])
      (and (pair? segs)
           (for/first ([rt (in-list (node-rests n))] #:when (ok? rt))
             (cons rt (reverse (cons (bytes-join segs #"/") bound)))))))

;; bound: the segments bound so far, newest first
(define (collect n segs bound)
  (append
   (cond
     [(null? segs) (for/list ([rt (in-list (node-ends n))]) (cons rt (reverse bound)))]
     [else
      (append
       (let ([next (literal-ref n (car segs))])
         (if next (collect next (cdr segs) bound) '()))
       (if (node-param n) (collect (node-param n) (cdr segs) (cons (car segs) bound)) '()))])
   (if (null? segs)
       '()
       (for/list ([rt (in-list (node-rests n))])
         (cons rt (reverse (cons (bytes-join segs #"/") bound)))))))

;; the params of a route from its bound segments; #f when one is not UTF-8
(define (bind rt bound)
  (let loop ([segs (route-segments rt)] [bound bound] [h #hasheq()])
    (cond
      [(null? segs) h]
      [(eq? (car (car segs)) 'literal) (loop (cdr segs) bound h)]
      [else
       (define s (and (bytes-utf-8-length (car bound) #f) (bytes->string/utf-8 (car bound))))
       (and s (loop (cdr segs) (cdr bound) (hash-set h (cdr (car segs)) s)))])))

(define (text-response status text [headers '()])
  (http-response status (cons '(#"Content-Type" . #"text/plain; charset=utf-8") headers) text))

(define (default-not-found req) (text-response 404 "not found\n"))

;; A handler (request -> result) that routes with r. not-found: (request -> result).
(define (router->handler r #:not-found [not-found default-not-found])
  (unless (router? r) (raise-argument-error 'router->handler "router?" r))
  (lambda (req)
    (define m (router-match r (http-request-method req) (http-request-path/shared req)))
    (cond
      [(eq? m 'not-found) (not-found req)]
      [(eq? m 'bad-path) (text-response 400 "bad path\n")]
      [(eq? (car m) 'match) ((route-handler (cadr m)) req (caddr m))]
      [else (text-response 405 "method not allowed\n" (list (cons #"Allow" (bytes-join (cadr m) #", "))))])))
