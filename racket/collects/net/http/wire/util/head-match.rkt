#lang racket/base
;; What the one-pass readers of a request head share: head-build.rkt, which builds a
;; head, and scan.rkt, which only records offsets. Each fact is written once here: the field names
;; that keep a head from being plain, and the HTTP/1.x version. The matchers are macros, unrolled
;; from literals; they check no index, so the caller knows that the range they read is inside the
;; bytes. (README, "H18")

(require (for-syntax racket/base)
         racket/fixnum
         "../../message/util/syntax.rkt")

(provide span
         ows?
         plain-port?
         ascii-ci-at?
         version-at
         field-class
         field-classes)

;; the first index from j whose byte is not in every class of bit (byte-classes), at most end; four
;; bytes per iteration
(define-syntax-rule (span bit bs j0 end)
  (let ([last4 (fx- end 4)])
    (let loop ([j j0])
      (cond
        [(fx<= j last4)
         (cond
           [(not (in-class? bit bs j)) j]
           [(not (in-class? bit bs (fx+ j 1))) (fx+ j 1)]
           [(not (in-class? bit bs (fx+ j 2))) (fx+ j 2)]
           [(not (in-class? bit bs (fx+ j 3))) (fx+ j 3)]
           [else (loop (fx+ j 4))])]
        [(and (fx< j end) (in-class? bit bs j)) (loop (fx+ j 1))]
        [else j]))))

(define-syntax-rule (in-class? bit bs j)
  (not (fx= 0 (fxand bit (bytes-ref byte-classes (bytes-ref bs j))))))

;; the bytes at s are lit, ignoring case. lit: lowercase letters and "-". Setting bit 32 folds a
;; letter and nothing else to it; "-" is compared as it is (13, CR, with bit 32 set is "-")
(define-syntax (ascii-ci-at? stx)
  (syntax-case stx ()
    [(_ bs s lit)
     (let ([l (syntax-e #'lit)])
       (unless (and (bytes? l) (regexp-match? #rx#"^[a-z-]+$" l))
         (raise-syntax-error #f "lowercase letters and \"-\"" stx #'lit))
       (with-syntax ([(check ...) (for/list ([b (in-bytes l)] [k (in-naturals)])
                                    (if (= b 45)
                                        #`(fx= (bytes-ref bs (fx+ s #,k)) 45)
                                        #`(fx= (fxior 32 (bytes-ref bs (fx+ s #,k))) #,b)))])
         #'(and check ...)))]))

(define-syntax-rule (ows? e) (let ([b e]) (or (fx= b 32) (fx= b 9))))

;; [colon, e) of bs, behind the reg-name of a Host value, is empty, or ":" and a port of 1 to 5
;; digits, up to 65535
(define-syntax-rule (plain-port? bs colon0 e0)
  (let ([colon colon0] [e e0])
    (or (fx= colon e)
        (and (fx= (bytes-ref bs colon) 58)
             (fx<= 2 (fx- e colon))
             (fx<= (fx- e colon) 6)
             (let loop ([i (fx+ colon 1)] [n 0])
               (if (fx= i e)
                   (fx<= n 65535)
                   (let ([d (fx- (bytes-ref bs i) 48)])
                     (and (fx<= 0 d) (fx<= d 9) (loop (fx+ i 1) (fx+ (fx* n 10) d))))))))))

;; 'http/1.0 or 'http/1.1 for "HTTP/1.<digit>" CRLF at v (a later 1.x is 1.1, as parse-version)
(define-syntax-rule (version-at bs v)
  (and (fx= (bytes-ref bs v) 72) (fx= (bytes-ref bs (fx+ v 1)) 84) (fx= (bytes-ref bs (fx+ v 2)) 84)
       (fx= (bytes-ref bs (fx+ v 3)) 80) (fx= (bytes-ref bs (fx+ v 4)) 47) (fx= (bytes-ref bs (fx+ v 5)) 49)
       (fx= (bytes-ref bs (fx+ v 6)) 46) (fx= (bytes-ref bs (fx+ v 8)) 13) (fx= (bytes-ref bs (fx+ v 9)) 10)
       (let ([d (bytes-ref bs (fx+ v 7))])
         (cond [(fx= d 49) 'http/1.1] [(fx= d 48) 'http/1.0] [(and (fx<= 50 d) (fx<= d 57)) 'http/1.1] [else #f]))))

;; field-classes: an association list, lowercase name -> class; (field-class bs s e): the class of
;; the name in [s, e), or #f for any other name
(define-syntax (define-field-classes stx)
  (syntax-case stx ()
    [(_ classify table [name class] ...)
     (with-syntax ([(len ...) (map (lambda (n) (bytes-length (syntax-e n))) (syntax->list #'(name ...)))])
       #'(begin
           (define table '((name . class) ...))
           (define-syntax-rule (classify bs s e)
             (let ([n (fx- e s)])
               (cond
                 [(and (fx= n len) (ascii-ci-at? bs s name)) 'class] ...
                 [else #f])))))]))

;; 'special: the field changes framing or the connection, so the head is not plain
(define-field-classes field-class field-classes
  [#"host" host]
  [#"connection" connection]
  [#"transfer-encoding" special]
  [#"content-length" special]
  [#"upgrade" special]
  [#"expect" special])
