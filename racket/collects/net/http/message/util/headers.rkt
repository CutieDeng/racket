#lang racket/base
;; The header table: field lines in received or given order, looked up by name without regard to
;; case, a name may repeat (RFC 9110 §5.2, §5.3). Immutable; every update returns a new table.
;;
;; Each field keeps its name as received or given (what a writer sends) and its lower-case key (what
;; lookups compare). Names and values are bytes. make-http-headers and the updaters check the syntax
;; (name a token, value free of CR, LF, NUL and other controls), so a table built through them cannot
;; split a message when written. fields->http-headers checks the fields it is given;
;; parsed-fields->http-headers does not: it is for the parser, which made them from bytes it checked.
;; The bytes that make-http-headers and the updaters make from strings, symbols and numbers are immutable,
;; so that a response head with them can be kept (conn/util/conn.rkt).

(require (for-syntax racket/base)
         racket/unsafe/ops
         "syntax.rkt")

(provide (struct-out http-field)
         http-headers?
         http-headers-fields
         make-http-headers
         fields->http-headers
         parsed-fields->http-headers
         empty-http-headers
         http-headers-count
         http-headers-ref
         http-headers-ref*
         http-headers-has?
         http-headers-join
         http-headers-tokens
         http-headers->list
         http-headers-add
         http-headers-set
         http-headers-remove
         http-headers-append
         http-name->key
         check-field-name
         check-field-value)

;; key: lower-case name; name: as received or given; value: without leading or trailing OWS
(struct http-field (key name value) #:transparent
  #:sealed)

;; fields: list of http-field in order
(struct http-headers (fields) #:transparent
  #:sealed)

(define empty-http-headers (http-headers '()))

(define (fields->http-headers fields)
  (unless (and (list? fields) (andmap valid-field? fields))
    (raise-argument-error 'fields->http-headers
                          "list of http-field, each with a token as name, its lower case as key, and a value without control characters"
                          fields))
  (http-headers fields))

(define (valid-field? f)
  (and (http-field? f)
       (let ([key (http-field-key f)] [name (http-field-name f)] [value (http-field-value f)])
         (and (bytes? name) (token? name)
              (bytes? key) (bytes=? key (ascii-downcase/shared name))
              (bytes? value) (field-value? value)))))

(define (parsed-fields->http-headers fields) (http-headers fields))

;; pairs: list of (cons name value); name: bytes, string or symbol; value: bytes, string or exact
;; nonnegative integer
(define (make-http-headers pairs)
  (http-headers (for/list ([pr (in-list pairs)])
                  (unless (pair? pr) (raise-argument-error 'make-http-headers "(cons name value)" pr))
                  (make-field 'make-http-headers (car pr) (cdr pr)))))

(define (make-field who name value)
  (define n (check-field-name who name))
  (http-field (ascii-downcase/shared n) n (check-field-value who value)))

;; bs, which nobody else has, made immutable
(define (fresh bs) (unsafe-bytes->immutable-bytes! bs))

(define (check-field-name who name)
  (define n (cond
              [(bytes? name) (bytes->immutable-bytes name)]
              [(string? name) (fresh (string->bytes/latin-1 name (char->integer #\?)))]
              [(symbol? name) (fresh (string->bytes/latin-1 (symbol->string name) (char->integer #\?)))]
              [else (raise-argument-error who "(or/c bytes? string? symbol?)" name)]))
  (unless (token? n) (raise-arguments-error who "field name is not a token" "name" name))
  n)

(define (check-field-value who value)
  (define v (cond
              [(bytes? value) value]
              [(string? value) (fresh (string->bytes/utf-8 value))]
              [(exact-nonnegative-integer? value) (fresh (string->bytes/utf-8 (number->string value)))]
              [else (raise-argument-error who "(or/c bytes? string? exact-nonnegative-integer?)" value)]))
  (unless (field-value? v)
    (raise-arguments-error who "field value has a control character (CR, LF, NUL, ...)" "value" value))
  (define-values (s e) (trim-ows v 0 (bytes-length v)))
  (if (and (= s 0) (= e (bytes-length v))) v (subbytes v s e)))

;; the lookup key of a name given as bytes, string or symbol
(define (http-name->key name)
  (cond
    [(bytes? name) (ascii-downcase/shared name)]
    [(string? name) (ascii-downcase/shared (string->bytes/latin-1 name (char->integer #\?)))]
    [(symbol? name) (ascii-downcase/shared (string->bytes/latin-1 (symbol->string name) (char->integer #\?)))]
    [else (raise-argument-error 'http-headers "(or/c bytes? string? symbol?)" name)]))

(define (http-headers-count h) (length (http-headers-fields h)))

;; Lookups by name. When the name is a literal byte string the macros below lower-case it at
;; expansion, so a lookup such as (http-headers-ref* h #"content-length") does not normalize its
;; key at run time; any other use calls the procedure.

;; the value of the first field named name
(define (ref/key h k default)
  (let loop ([fs (http-headers-fields h)])
    (cond
      [(null? fs) default]
      [(bytes=? (http-field-key (car fs)) k) (http-field-value (car fs))]
      [else (loop (cdr fs))])))

;; the values of every field named name, in order
(define (ref*/key h k)
  (let loop ([fs (http-headers-fields h)])
    (cond
      [(null? fs) '()]
      [(bytes=? (http-field-key (car fs)) k) (cons (http-field-value (car fs)) (loop (cdr fs)))]
      [else (loop (cdr fs))])))

(define (has?/key h k)
  (let loop ([fs (http-headers-fields h)])
    (and (pair? fs) (or (bytes=? (http-field-key (car fs)) k) (loop (cdr fs))))))

;; the elements of every field named name taken as a comma-separated list, lower-cased (for fields
;; whose elements are case-insensitive tokens: Connection, Transfer-Encoding, Upgrade, Expect)
(define (tokens/key h k)
  (let loop ([fs (http-headers-fields h)])
    (cond
      [(null? fs) '()]
      [(bytes=? (http-field-key (car fs)) k)
       (append (map ascii-downcase/shared (http-list-elements (http-field-value (car fs)))) (loop (cdr fs)))]
      [else (loop (cdr fs))])))

(define ref-proc (let ([http-headers-ref (lambda (h name [default #f]) (ref/key h (http-name->key name) default))])
                   http-headers-ref))
(define ref*-proc (let ([http-headers-ref* (lambda (h name) (ref*/key h (http-name->key name)))]) http-headers-ref*))
(define has?-proc (let ([http-headers-has? (lambda (h name) (has?/key h (http-name->key name)))]) http-headers-has?))
(define tokens-proc (let ([http-headers-tokens (lambda (h name) (tokens/key h (http-name->key name)))]) http-headers-tokens))

(begin-for-syntax
  ;; (name-stx arg ...) -> the key procedure applied to the lower-cased literal, or #f
  (define (literal-key stx)
    (define v (syntax-e stx))
    (and (bytes? v)
         (datum->syntax stx (bytes->immutable-bytes
                             (apply bytes (for/list ([b (in-bytes v)]) (if (<= 65 b 90) (+ b 32) b)))))))
  (define ((keyed key-proc proc) stx)
    (syntax-case stx ()
      [(_ h name . more)
       (literal-key #'name)
       (with-syntax ([k (literal-key #'name)] [key-proc key-proc])
         (syntax/loc stx (key-proc h k . more)))]
      [(_ . args) (with-syntax ([proc proc]) (syntax/loc stx (proc . args)))]
      [_ (identifier? stx) proc])))

(define-syntax http-headers-ref
  (lambda (stx)
    (syntax-case stx ()
      [(_ h name) (syntax/loc stx (http-headers-ref h name #f))]
      [_ ((keyed #'ref/key #'ref-proc) stx)])))
(define-syntax http-headers-ref* (keyed #'ref*/key #'ref*-proc))
(define-syntax http-headers-has? (keyed #'has?/key #'has?-proc))
(define-syntax http-headers-tokens (keyed #'tokens/key #'tokens-proc))

;; the field lines named name combined into one value, joined by ", " (RFC 9110 §5.3); #f when there
;; is none. Not meaningful for Set-Cookie (RFC 9110 §5.3).
(define (http-headers-join h name)
  (define vs (http-headers-ref* h name))
  (cond
    [(null? vs) #f]
    [(null? (cdr vs)) (car vs)]
    [else (apply bytes-append (car vs) (for*/list ([v (in-list (cdr vs))] [x (in-list (list #", " v))]) x))]))

;; list of (cons name value), names as received or given
(define (http-headers->list h)
  (for/list ([f (in-list (http-headers-fields h))]) (cons (http-field-name f) (http-field-value f))))

(define (http-headers-add h name value)
  (http-headers (append (http-headers-fields h) (list (make-field 'http-headers-add name value)))))

;; every field named name removed, then one added at the end
(define (http-headers-set h name value)
  (define f (make-field 'http-headers-set name value))
  (http-headers (append (for/list ([g (in-list (http-headers-fields h))]
                                   #:unless (bytes=? (http-field-key g) (http-field-key f)))
                          g)
                        (list f))))

(define (http-headers-remove h name)
  (define k (http-name->key name))
  (http-headers (for/list ([f (in-list (http-headers-fields h))] #:unless (bytes=? (http-field-key f) k)) f)))

(define (http-headers-append a b)
  (http-headers (append (http-headers-fields a) (http-headers-fields b))))
