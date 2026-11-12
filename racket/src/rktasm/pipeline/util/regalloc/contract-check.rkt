#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/contract-check.rkt - 本函数一侧的契约检查 (纯)
;; ============================================================
;;
;; fixed (never-change, docs/abi-contract.md): 本函数全程不写这些寄存器, 调用方的值在
;; 本函数和它调用的函数里都读得到 (上下文透传)。分配器不分配它们 (abi.rkt reg-allocatable);
;; 这里查分配管不到的两处:
;;   - 手写的指令写了 fixed 寄存器;
;;   - 调用的被调方契约没有把本函数的 fixed 寄存器也定为 fixed: 被调方 (或它再调用的
;;     函数) 可能改写它, 只是 callee-saved 也不够 —— 被调方执行期间可以改, 它调用的函数
;;     读到的就不是透传的值。
;; 返回报错文本的表 (空表为通过)。

(require racket/list
         racket/intbits
         racket/pvector
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction? tail-call-target)
         "types.rkt"
         "abi.rkt"
         "call-clobbers.rkt")

(provide fixed-register-violations)

(define classes '(gpr fpr predicate))

(define (reg-name class n)
  (case class [(gpr) (format "x~a" n)] [(fpr) (format "v~a" n)] [else (format "p~a" n)]))

(define (fixed-register-violations fn abi contracts)
  (define fixed-of
    (for/hasheq ([c (in-list classes)])
      (define cfg (abi-get-class-config abi c))
      (values c (if cfg (reg-class-config-fixed cfg) intbits-empty))))
  (cond
    [(for/and ([c (in-list classes)]) (intbits-empty? (hash-ref fixed-of c))) '()]
    [else
     (define out '())
     (fn-for-each-block fn
       (lambda (block)
         (for ([ins (in-pvector (basic-block-instructions block))] #:when (ast-ins? ins))
           (define loc (ast-ins-loc ins))
           ;; 手写的写
           (for ([d (in-list (use-def-flat-defs (extract-use-def ins)))])
             (define r (reg-ref->reg-id d))
             (when (and (not (reg-id-virtual? r))
                        (exact-integer? (reg-id-id r))
                        (intbits-ref (hash-ref fixed-of (reg-id-class r) intbits-empty) (reg-id-id r)))
               (set! out (cons (format "~a: 函数 ~a 的 ABI 规定 ~a 不变 (fixed), 这条指令写了它"
                                       (srcloc->string* loc) (asm-function-name fn)
                                       (reg-name (reg-id-class r) (reg-id-id r)))
                               out))))
           ;; 调用与尾调用改写 (评审 3 R-10: 原先不看尾调用, omul 函数 b 到 aapcs64 函数不报)
           (define tail (tail-call-target ins (lambda (l) (and (fn-get-id fn l) #t))))
           (when (or (call-instruction? ins) tail)
             (for ([c (in-list classes)])
               (define callee-cfg (abi-get-class-config (if tail (contract-of contracts tail) (callee-contract contracts ins)) c))
               (define bad (intbits-subtract (hash-ref fixed-of c)
                                             (if callee-cfg (reg-class-config-fixed callee-cfg) intbits-empty)))
               (unless (intbits-empty? bad)
                 (set! out (cons (format "~a: 函数 ~a 的 ABI 规定 ~a 不变 (fixed), 被调方的契约没有把它也定为不变"
                                         (srcloc->string* loc) (asm-function-name fn)
                                         (string-join* (for/list ([n (in-intbits bad)]) (reg-name c n))))
                                 out))))))))
     (remove-duplicates (reverse out))]))

(define (string-join* xs)
  (apply string-append (add-between xs ", ")))

(define (srcloc->string* loc)
  (if (and (srcloc? loc) (srcloc-source loc))
      (format "~a:~a" (srcloc-source loc) (srcloc-line loc))
      "?"))
