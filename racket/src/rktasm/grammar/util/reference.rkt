#lang racket/base

;; ============================================================
;; grammar/util/reference.rkt - 参考汇编器不认识的指令与它的 .inst (纯)
;; ============================================================
;;
;; 验收规则是两个参考汇编器 (clang 21、GNU as 2.42) 都收。MRS 里有、两者都不认识的指令
;; (syntax/data/reference-unknown.rktd) 写成 .inst 0x<指令字> 两者就都收 (评审 2 V-11, 用户定:
;; 默认 .inst, 可配置)。
;;
;; reference-unknown?: 判定表 × 编码 × 绑定 -> 是否两者都不认识
;;   判定表: hash 编码名 -> 'all | (listof 选项名); 选项名按 binding-names (不是寄存器、不是
;;   标号的字母记号, 小写)
;; reference-inst: 判定表 × 布局 × 语法 × GNU 文本 -> #f (参考汇编器认识) | (cons 'ok 指令字)
;;   | (cons 'error 消息)。带标号的报错: .inst 写不出 PC 相对的偏移。

(require racket/list
         "grammar.rkt"
         "match.rkt"
         "check.rkt"
         "normalize.rkt"
         "encode.rkt")

(provide reference-unknown?
         binding-names
         reference-inst)

(define register-display-rx #px"^<(?:(?:[WXBHSDQVZRP]|PN)[a-z0-9]|[WX]\\()")

;; 绑定里的具名选项 (prfm 的 ir、bti 的 r、dc 的 gbva ...)
(define (binding-names binds)
  (remove-duplicates
   (for/list ([b (in-list binds)]
              #:unless (regexp-match? register-display-rx (binding-display b))
              #:unless (equal? (binding-display b) "<label>")
              #:when (regexp-match? #px"^[a-z][a-z0-9_]*$" (binding-text b))
              #:unless (regexp-match? #px"^(lsl|lsr|asr|ror|msl|uxt[bhwx]|sxt[bhwx]|mul|vl)$" (binding-text b)))
     (binding-text b))))

(define (reference-unknown? table e binds)
  (define entry (hash-ref table (encoding-id e) #f))
  (cond
    [(not entry) #f]
    [(eq? entry 'all) #t]
    [else (for/or ([n (in-list (binding-names binds))]) (and (member n entry) #t))]))

;; 校验通过的 (编码 . 绑定), 枚举同 validate.rkt (原文与寄存器列表的另几种拼法)
(define (passing-matches g text)
  (for*/list ([t (in-list (cons text (register-list-respellings text)))]
              [e (in-list (candidate-encodings g t))]
              [binds (in-list (match-text (grammar-rules g) (grammar-tokens g) (encoding-symbols e) t))]
              #:when (null? (check-bindings (grammar-rules g) (encoding-id e) (encoding-parent e)
                                            (encoding-encoded-in e) (encoding-widths e) (encoding-fixed e) (encoding-group e)
                                            (string->symbol (car (regexp-match #px"^[^\\s]*" t))) binds t
                                            #:excluded (encoding-excluded e))))
    (list e binds t)))

(define (reference-inst table layouts g text)
  (define matches (passing-matches g text))
  (define unknown (filter (lambda (m) (reference-unknown? table (car m) (cadr m))) matches))
  (cond
    ;; 有一个匹配是参考汇编器认识的就照常输出 (同一写法几个编码时)
    [(or (null? unknown) (< (length unknown) (length matches))) #f]
    [(for/or ([m (in-list unknown)])
       (for/or ([b (in-list (cadr m))]) (equal? (binding-display b) "<label>")))
     (cons 'error "两个参考汇编器都不认识这条指令, 又带标号: .inst 写不出 PC 相对的偏移")]
    [else
     (define words
       (remove-duplicates
        (for/list ([m (in-list unknown)])
          (encode-instruction layouts g (car m) (cadr m) (caddr m)))))
     (cond
       [(and (= 1 (length words)) (eq? (car (car words)) 'ok)) (car words)]
       [(= 1 (length words)) (car words)]
       [else (cons 'error (format "几个编码给出不同的结果: ~a" words))])]))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): grammar/component/reference.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out grammar-reference-impl)
         reference-inst-word
         reference-candidate-mnemonic?)
;; reference-inst-word: GNU 指令文本 (物理寄存器) -> #f | (cons 'ok 指令字) | (cons 'error 消息)
;; reference-candidate-mnemonic?: 小写助记符 symbol 是否是判定表里编码的助记符 (先按它筛)
(define-interface grammar-reference
  (reference-inst-word text)
  (reference-candidate-mnemonic? m))
