#lang racket/base
(require "../driver/wiring.rkt")   ; 组装系统 (docs/system-design.md): 语法表经接口取
;; 访存定序 (grammar/util/effects.rkt 的 order / exclusive?) 的全编码交叉核对:
;; 按编码固定位得出的定序与按助记符独立推出的定序逐条比对, 并检查判定所依据的
;; 固定位在每个编码里都已固定 (不是 x)。

(require rackunit
         racket/list
         racket/string
         "../grammar/util/store.rkt"
         "../grammar/util/grammar.rkt"
         "../grammar/util/effects.rkt")

(define encs
  (let ([e (grammar-encodings (current-grammar))]) (if (hash? e) (hash-values e) e)))

(define (grp e) (encoding-group e))
(define (fixed e f) (cond [(assoc f (encoding-fixed e)) => cdr] [else #f]))
(define (in? rx e) (regexp-match? rx (grp e)))

;; 助记符独立推导 (不读固定位):
;;   LSE/CAS/RCW: 去掉 CAS 非特权后缀 t 与尺寸后缀 b/h, 末尾 al -> acq-rel, a -> acquire,
;;   l -> release; LDAPR* 为 acquire-pc
;;   LDAR/LDLAR 一族 acquire, STLR/STLLR 一族 release
;;   独占: lda* acquire, stl* release, 其余无序
;;   LRCPC2/3: ldapr/ldapur/ldiapp/ldap1 为 acquire-pc, 其余 ld* acquire, st* release
(define (order-by-mnemonic e)
  (define m (encoding-mnemonic e))
  (define (suffix-order s)
    (cond [(regexp-match? #rx"al$" s) 'acq-rel]
          [(regexp-match? #rx"a$" s) 'acquire]
          [(regexp-match? #rx"l$" s) 'release]
          [else 'none]))
  (define (strip-size s)
    (if (regexp-match? #rx"^(ld64b|st64b)" s) s (regexp-replace #rx"[bh]$" s "")))
  (cond
    [(in? #rx"^ldst/ldstord" e) (if (regexp-match? #rx"^ld" m) 'acquire 'release)]
    [(in? #rx"^ldst/ldstexcl" e)
     (cond [(regexp-match? #rx"^lda" m) 'acquire]
           [(regexp-match? #rx"^stl" m) 'release]
           [else 'none])]
    [(in? #rx"^ldst/comswap" e)
     (suffix-order (strip-size (if (in? #rx"_unpriv$" e) (regexp-replace #rx"t$" m "") m)))]
    [(in? #rx"^ldst/(memop|rcw)" e)
     (if (regexp-match? #rx"^ldapr" m) 'acquire-pc (suffix-order (strip-size m)))]
    [(or (in? #rx"^ldst/(ldapstl_|ldiappstilp)" e) (member m '("ldap1" "stl1")))
     (cond [(regexp-match? #rx"^(ldapr|ldapur|ldiapp|ldap1)" m) 'acquire-pc]
           [(regexp-match? #rx"^ld" m) 'acquire]
           [else 'release])]
    [else 'none]))

(define ordered-group-rx #rx"^ldst/(ldstord|ldstexcl|comswap|memop|rcw|ldapstl_|ldiappstilp)")

(define mismatches
  (for/list ([e (in-list encs)]
             #:unless (eq? (effects-order (encoding-effects e)) (order-by-mnemonic e)))
    (list (encoding-id e) (effects-order (encoding-effects e)) (order-by-mnemonic e))))
(check-equal? mismatches '() "固定位与助记符推出的定序一致")

;; 判定依据的固定位必须已固定
(define (bits-of e)
  (cond [(in? #rx"^ldst/ldstord" e) '("L")]
        [(in? #rx"^ldst/(ldstexcl|comswap)" e) '("L" "o0")]
        [(and (in? #rx"^ldst/(memop|rcw)" e)
              (not (regexp-match? #rx"^(ld64b|st64b)" (encoding-mnemonic e))))
         '("A" "R")]
        [else '()]))
(define loose
  (for*/list ([e (in-list encs)] [f (in-list (bits-of e))]
              #:unless (member (fixed e f) '("0" "1")))
    (list (encoding-id e) f (fixed e f))))
(check-equal? loose '() "定序位在每个编码里已固定")

;; 独占 = ldstexcl 组 = 助记符 ld/st..x(r|p)
(for ([e (in-list encs)] #:when (in? #rx"^ldst/" e))
  (check-equal? (effects-exclusive? (encoding-effects e))
                (regexp-match? #rx"^(ld|st)[a-z]*x[rp][bh]?$" (encoding-mnemonic e))
                (encoding-id e)))

;; 定序只出现在访存编码上, 且每个有定序的编码都在上面五类组里
(for ([e (in-list encs)] #:unless (eq? (effects-order (encoding-effects e)) 'none))
  (check-not-eq? (effects-memory (encoding-effects e)) 'none (encoding-id e))
  (check-true (or (in? ordered-group-rx e) (and (member (encoding-mnemonic e) '("ldap1" "stl1")) #t))
              (encoding-id e)))

;; 各类计数 (提交说明引用)
(define counts
  (for/fold ([h (hash)]) ([e (in-list encs)])
    (define ef (encoding-effects e))
    (define k (if (effects-exclusive? ef) (cons 'exclusive (effects-order ef)) (effects-order ef)))
    (hash-update h k add1 0)))
(printf "memory-order-test: ~a encodings; ~a\n" (length encs)
        (string-join (for/list ([k (in-list (sort (hash-keys counts) string<? #:key (lambda (k) (format "~a" k))))])
                       (format "~a=~a" k (hash-ref counts k)))
                     ", "))
