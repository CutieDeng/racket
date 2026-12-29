#lang racket/base

;; ============================================================
;; semantic/util/memory-effects.rkt - 语句会不会写内存; 函数的写内存摘要 (纯)
;; ============================================================
;;
;; 重物化 (remat-split.rkt) 把一次装载拆到各使用点重载, 要求其间内存不变 (评审 2 U-9/R-13:
;; 原先不查, 装载之后 str 改了同一地址、或调用改了它, 重载读到新值)。这里回答 "这条语句
;; 会不会写内存", 保守: 拿不准的都算写。
;;   - 指令: 编码的访存类别是 store/both (grammar/util/effects.rkt); svc/hvc/smc (系统调用
;;     写内存)、dc/sys/sysp (DC ZVA 一类); 没有编码匹配的
;;   - 调用 (bl/blr*、.call): 按被调方的摘要; 没有摘要的 (外部符号、间接调用) 算写
;;   - .save (存进保存区)
;;
;; 被调方摘要 (用户定: 调用的内存效果走 IPA 摘要接口, 函数的依赖型内存访问以后建模分析;
;; IPA 提供之前按 "可写任意内存"): memory-write-summaries 对构建里的函数求最小不动点,
;; 函数里没有写内存的语句、调用的也都不写时为 'none, 否则 'any。这只是最粗的一层 (不区分
;; 写哪里), 以后的 IPA 在同一接口上细化。

(require racket/pvector
         racket/intmap
         "../../parser/util/ast.rkt"
         "control-flow.rkt"
         (only-in "branch-info.rkt" call-instruction? indirect-jump? tail-call-target)
         (only-in "../../grammar/util/use-def.rkt" instruction-effects/cached)
         (only-in "../../grammar/util/effects.rkt" effects-memory))

(provide statement-may-write-memory?
         memory-write-summaries)

(define system-writes '(svc hvc smc dc sys sysp))

;; callee-writes?: 被调方名 (间接调用为 #f) -> 会不会写内存
(define (statement-may-write-memory? st callee-writes?)
  (cond
    [(ast-ins? st)
     (cond
       [(call-instruction? st) (callee-writes? (call-target st))]
       [(memq (ast-ins-mnemonic st) system-writes) #t]
       [else
        (define e (instruction-effects/cached st))
        (or (not e) (and (memq (effects-memory e) '(store both)) #t))])]
    [(ast-directive? st)
     (case (ast-directive-kind st)
       [(save!) #t]
       [(call) (callee-writes? (directive-call-target st))]
       [else #f])]
    [else #f]))

(define (call-target ins)
  (define ops (ast-ins-operands ins))
  (and (pair? ops) (ast-label? (car ops)) (ast-label-name (car ops))))

(define (directive-call-target d)
  (define args (ast-directive-args d))
  (and (pair? args)
       (let ([a (car args)])
         (cond [(symbol? a) a]
               [(ast-label? a) (ast-label-name a)]
               [else #f]))))

;; functions: (listof asm-function) -> hasheq 函数名 -> 'none | 'any
(define (memory-write-summaries functions)
  (let loop ([summary (for/hasheq ([f (in-list functions)]) (values (asm-function-name f) 'none))])
    (define (callee-writes? name)
      (not (and name (eq? (hash-ref summary name 'any) 'none))))
    ;; 尾调用 (含条件尾调用; branch-info.rkt tail-call-target) 计入被调方的摘要, 构建外的按
    ;; "可写任意内存" (用户定); br* (间接尾调用、跳转表) 算写。评审 3 R-6: 原先只认不带后缀的
    ;; b、且不计构建外的被调方
    (define (tail-writes? f st)
      (and (ast-ins? st)
           (or (indirect-jump? st)
               (let ([t (tail-call-target st (lambda (l) (and (fn-get-id f l) #t)))])
                 (and t (callee-writes? t))))))
    (define next
      (for/hasheq ([f (in-list functions)])
        (values (asm-function-name f)
                (if (for*/or ([kv (in-intmap-pairs (asm-function-blocks f))]
                              [st (in-pvector (basic-block-instructions (cdr kv)))])
                      (or (statement-may-write-memory? st callee-writes?) (tail-writes? f st)))
                    'any
                    'none))))
    (if (equal? next summary) summary (loop next))))
