#lang racket/base

;; ============================================================
;; grammar/util/grammar.rkt - 汇编语法数据的结构与索引 (纯)
;; ============================================================
;;
;; build-grammar: assembly-grammar.rktd 的数据 (compile.rkt 的输出) -> grammar,
;; 含规则表、终结符正则、按助记符首字面量的编码索引。读文件在
;; grammar/component/store.rkt。

(require racket/list
         racket/match)

(provide (struct-out grammar)
         (struct-out encoding)
         build-grammar
         candidate-encodings)

;; rules: hasheq 规则名 -> (list 种类 display 体)
;; tokens: hasheq 终结符名 -> 锚定正则
;; index: hash 首字面量 (小写) -> (listof encoding)
(struct grammar (rules tokens encodings index))
;; group: A64 指令组树里的路径 ("ldst/memop" ...; compile.rkt)
;; excluded: ((寄存器字段 . 不能取的位串) ...), 来自指令 condition 的 "Rm != '11111'" 一类
(struct encoding (id parent symbols encoded-in widths fixed group excluded) #:transparent)

(define (build-grammar datum)
  (match-define (list 'assembly-grammar
                      (list 'tokens toks ...)
                      (list 'rules rules ...)
                      (list 'encodings encs ...))
    datum)
  (define rule-table
    (for/hasheq ([r (in-list rules)]) (values (car r) (cdr r))))
  (define token-table
    (for/hasheq ([t (in-list toks)])
      (values (car t) (pregexp (string-append "^(?:" (cadr t) ")")))))
  (define encodings
    (for/list ([e (in-list encs)]) (apply encoding e)))
  (define index
    (for/fold ([h (hash)]) ([e (in-list encodings)])
      (define head (first-literal (encoding-symbols e)))
      (if head (hash-update h head (lambda (l) (cons e l)) '()) h)))
  (grammar rule-table token-table encodings
           (for/hash ([(k v) (in-hash index)]) (values k (reverse v)))))

(define (first-literal syms)
  (and (pair? syms) (string? (car syms)) (string-downcase (car syms))))

;; 指令文本的候选编码: 首字面量是首个词的前缀 (xtn2 的首字面量是 XTN, b.eq 的是
;; B); 助记符不分大小写
(define (candidate-encodings g text)
  (define word (string-downcase (car (regexp-match #px"^[^\\s]*" text))))
  (remove-duplicates
   (for*/list ([i (in-range (string-length word) 0 -1)]
               [e (in-list (hash-ref (grammar-index g) (substring word 0 i) '()))])
     e)
   eq?))
