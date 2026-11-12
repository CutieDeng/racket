#lang racket

;; ============================================================
;; parser/component/gnu-parser.rkt - GNU-ish AArch64 frontend
;; ============================================================
;;
;; This parser is deliberately thin: it accepts traditional assembly syntax
;; and lowers it into the existing AST. All semantic checks still flow through
;; syntax/component/validator.rkt and the shared CFG/regalloc pipeline.

(require "../util/gnu-parser.rkt")   ; 纯定义 (P2b)
(require "../util/ast.rkt"
         "../util/parser.rkt"
         "../util/comments.rkt"
         racket/string)

(provide
 make-gnu-state
 parse-gnu-line/state
 finish-gnu-state)

(define (parse-directive text source line st)
  (define m (regexp-match #rx"^\\.([^ \t]+)(?:[ \t]+(.*))?$" text))
  (unless m
    (error 'gnu-parser "invalid directive: ~a" text))
  (define directive (string-downcase (cadr m)))
  (define rest (string-trim (or (caddr m) "")))
  (match directive
    ["text"
     (values (text-switch-marker st source line) (struct-copy gnu-state st [section 'text]))]
    ["data"
     (values (list (ast-directive 'section ".data" '() (loc source line)))
             (struct-copy gnu-state st [section 'data]))]
    ["section"
     (define name (if (string=? rest "") ".text" rest))
     ;; 评审 3 F-14: 原先当数据段, 其中的函数报 "指令在函数定义外"
     (when (other-text-section? name)
       (raise (exn:fail:gnu-input
               (format "gnu-parser: .section ~a: rktasm 输出的函数都在 .text, 不支持把代码放进别的代码段; 去掉这个 .section 或改用 .text" name)
               (current-continuation-marks))))
     (define section (section-kind name))
     (values (if (eq? section 'text)
                 (text-switch-marker st source line)
                 (list (ast-directive 'section name '() (loc source line))))
             (struct-copy gnu-state st [section section]))]
    [(or "globl" "global")
     (define names (parse-name-list-after-directive rest))
     (values (for/list ([name (in-list names)])
               (ast-directive 'global name '() (loc source line)))
             (struct-copy gnu-state st
                          [globals (for/fold ([s (gnu-state-globals st)])
                                              ([name (in-list names)])
                                     (set-add s name))]))]
    ["extern"
     (define names (parse-name-list-after-directive rest))
     (values (for/list ([name (in-list names)])
               (ast-directive 'extern name '(func) (loc source line)))
             st)]
    ["type"
     (define parts (parse-list-after-directive rest))
     (if (and (>= (length parts) 2)
              (regexp-match? #rx"%?function$" (cadr parts)))
         (values '()
                 (struct-copy gnu-state st
                              [function-types
                               (set-add (gnu-state-function-types st)
                                        (parse-symbol-token (car parts)))]))
         (values '() st))]
    ["size"
     (define parts (parse-list-after-directive rest))
     (define maybe-name (and (pair? parts) (parse-symbol-token (car parts))))
     (if (and (gnu-state-in-function? st)
              maybe-name
              (eq? maybe-name (gnu-state-current-function st)))
         (values (list (ast-directive 'end-function #f '() (loc source line)))
                 (struct-copy gnu-state st [in-function? #f] [current-function #f]))
         (values '() st))]
    ["balign"
     ;; .balign 2^k 即 .p2align k (AArch64 的 .align 也按 2 的幂); 填充值与最大跳过量照带
     (define n (parse-number-token (car (parse-list-after-directive rest))))
     (unless (and n (exact-positive-integer? n) (= n (expt 2 (sub1 (integer-length n)))))
       (error 'gnu-parser ".balign needs a power of two: ~a" rest))
     (define tail (regexp-match #px"^[^,]*(,.*)$" rest))
     (parse-directive (format ".p2align ~a~a" (sub1 (integer-length n)) (if tail (cadr tail) "")) source line st)]
    [(or "p2align" "align")
     ;; .p2align k[, 填充值[, 最大跳过量]] (填充值可空: .p2align 4,,2)。评审 3 F-8: 原先只取 k,
     ;; .p2align 3, 0xff 填 00、.p2align 4,,2 不限跳过量, 数据段的字节位置与段长都变了
     (define parts (map string-trim (regexp-split #rx"," rest)))   ; 保留空项 (4,,2)
     (define n (and (pair? parts) (parse-number-token (car parts))))
     (unless n
       (error 'gnu-parser "invalid alignment: ~a" rest))
     (define (opt k)
       (and (> (length parts) k) (not (string=? (list-ref parts k) ""))
            (or (parse-number-token (list-ref parts k))
                (error 'gnu-parser "invalid alignment argument: ~a" rest))))
     (define fill (opt 1))
     (define max-skip (opt 2))
     (when (> (length parts) 3)
       (error 'gnu-parser "invalid alignment: ~a" rest))
     (define args (if (or fill max-skip) (list n fill max-skip) (list n)))
     (cond
       [(gnu-state-in-function? st)
        (values (list (ast-directive 'align #f args (loc source line))) st)]
       ;; 函数外代码段: 给下一个函数作对齐属性 (只取 k: 代码段按 nop 填, 函数入口不限跳过量,
       ;; 对齐只会更严)
       [(eq? (gnu-state-section st) 'text)
        (values '() (struct-copy gnu-state st [pending-align n]))]
       [else
        (values (list (ast-directive 'align #f args (loc source line))) st)])]
    ["asmp.function"
     (define parts (parse-token-list-after-directive rest))
     (when (null? parts)
       (error 'gnu-parser ".asmp.function needs a name"))
     (define name (parse-managed-symbol-token (car parts) "function"))
     (define attrs0 (parse-asmp-attrs (cdr parts)))
     (define attrs (if (gnu-state-pending-align st)
                       (hash-set attrs0 'align (gnu-state-pending-align st))
                       attrs0))
     (define close (if (gnu-state-in-function? st)
                       (list (ast-directive 'end-function #f '() (loc source line)))
                       '()))
     (values (append close (list (ast-directive 'function name attrs (loc source line))))
             (struct-copy gnu-state st
                          [in-function? #t]
                          [current-function name]
                          [pending-align #f]))]
    ["function"
     (parse-function-start rest source line st)]
    ["inline-function"
     (parse-inline-function-start rest source line st)]
    [(or "asmp.end_function" "asmp.end-function")
     (if (gnu-state-in-function? st)
         (values (list (ast-directive 'end-function #f '() (loc source line)))
                 (struct-copy gnu-state st [in-function? #f] [current-function #f]))
         (values '() st))]
    ["end"
     (cond
       [(gnu-state-pending-inline-function st)
        (error 'gnu-parser ".end before closing .inline-function signature")]
       [(gnu-state-in-function? st)
        (values (list (ast-directive 'end-function #f '() (loc source line)))
                (struct-copy gnu-state st [in-function? #f] [current-function #f]))]
       [else (values '() st)])]
    [(or "inline" "asmp.inline")
     (define-values (target bindings) (parse-inline-call rest source line))
     (values (list (ast-directive 'inline
                                   target
                                   bindings
                                   (loc source line)))
             st)]
    ["call"
     (parse-call-start rest source line st)]
    ["context"
     (values (list (parse-context-directive rest source line)) st)]
    ["return"
     (values (list (ast-ins 'ret #f '() (loc source line))) st)]
    ["clobber"
     ;; 语法预留：尚无语义。显式告警，避免"写了以为生效"
     (eprintf "gnu-parser: 警告: ~a:~a: .clobber 未实现，已忽略\n" source line)
     (values '() st)]
    [(or "frame" "asmp.frame")
     ;; .frame [N]  —— 建立 x29 为真帧指针 (在 .save 前导保存 x29/x30 之后发射
     ;; `add x29, sp, #0`), 并可选保留 N 字节 FP-relative 本地槽 (在 callee-saved
     ;; 区之上)。须与 .save 搭配; 由 save-load 管线在前导展开点消费。
     (values (list (parse-frame-directive rest source line)) st)]
    [(or "alloca" "asmp.alloca")
     ;; .alloca xN [, k]  —— 变长栈分配, 发射 `sub sp, sp, xN, lsl #k` (k 默认 0)。
     ;; 须先有 .frame (由 fp 在 epilogue 前 `mov sp, x29` 复原 sp)。
     (values (list (parse-alloca-directive rest source line)) st)]
    ["asmp.extern"
     (define parts (parse-token-list-after-directive rest))
     (when (null? parts)
       (error 'gnu-parser ".asmp.extern needs a name"))
     (define name (parse-symbol-token (car parts)))
     (define attrs (parse-asmp-attrs (cdr parts)))
     (values (list (ast-directive 'extern name (asmp-extern-args attrs) (loc source line))) st)]
    [(or "save" "asmp.save")
     (values (list (parse-save-load-directive 'save! rest source line)) st)]
    [(or "load" "restore" "asmp.load" "asmp.restore")
     (values (list (parse-save-load-directive 'load! rest source line)) st)]
    ["ascii"
     (check-data-placement st directive)
     (values (list (ast-directive 'ascii #f (parse-string-list rest) (loc source line))) st)]
    ["asciz"
     (check-data-placement st directive)
     (values (list (ast-directive 'asciz #f (parse-string-list rest) (loc source line))) st)]
    ["byte"
     (check-data-placement st directive)
     (values (list (ast-directive 'byte #f (parse-data-values 'byte rest source line) (loc source line))) st)]
    ;; 只有数的数据/填充指示: 原样输出 (函数外; 评审 2 F-17, 原先静默丢掉, 改变数据布局)
    [(or "zero" "space" "skip" "fill" "inst")
     (check-data-placement st directive)
     (unless (regexp-match? #px"^[-+0-9a-fA-Fx,\\s]+$" rest)
       (error 'gnu-parser ".~a: only integer operands are supported: ~a" directive rest))
     (values (list (ast-directive 'raw #f (list (string-append "." directive " " rest)) (loc source line))) st)]
    [_
     (define data-kind (canonical-data-directive directive))
     (cond
       [data-kind
        (check-data-placement st directive)
        (values (list (ast-directive data-kind #f (parse-data-values data-kind rest source line) (loc source line))) st)]
       ;; 原先不认识的指示一律静默丢掉 (评审 2 F-16/F-17: .inst、.zero、.cfi_* ...)
       [else (error 'gnu-parser "unsupported directive: .~a" directive)])]))

;; 函数外代码段里的 .p2align 先挂起, 给下一个函数作对齐属性 (.p2align 2; .globl f; f:)。这一行
;; 产生的是别的 (局部标号 .LK:、数据、指令、段切换) 时就地输出 (评审 3 F-2: 原先一直留给下一个
;; 函数, .p2align 4; .LK: .word … 的 .LK 丢了 16 字节对齐)
(define (parse-gnu-line/state line-text source line-number state)
  (define-values (items state*) (parse-gnu-line/state* line-text source line-number state))
  (define n (gnu-state-pending-align state*))
  (cond
    [(and n
          (not (gnu-state-in-function? state))
          (eq? (gnu-state-section state) 'text)
          (for/or ([it (in-list items)])
            (or (ast-ins? it)
                (and (ast-directive? it)
                     (memq (ast-directive-kind it)
                           '(label section ascii asciz byte byte2 byte4 byte8 byte16 byte32 raw))))))
     (values (cons (ast-directive 'align #f (list n) (loc source line-number)) items)
             (struct-copy gnu-state state* [pending-align #f]))]
    [else (values items state*)]))

(define (parse-gnu-line/state* line-text source line-number state)
  ;; 尾注释记入侧表（--keep-comments 时 emit 阶段重新附着到指令）
  (let-values ([(_code comment) (split-comment line-text)])
    (when comment
      (record-source-comment! source line-number comment)))
  (if (blank-or-comment? line-text)
      (values '() state)
      (let* ([without-comment (strip-comment line-text)]
             [text (string-trim without-comment)])
        (if (gnu-state-pending-call state)
            (continue-call text source line-number state)
            (if (gnu-state-pending-function state)
                (continue-function-signature text source line-number state)
                (if (gnu-state-pending-inline-function state)
                    (continue-inline-function-signature text source line-number state)
            (let ()
              (define-values (label-items rest state-after-labels)
                (parse-label-prefix text source line-number state))
              (cond
                [(string=? rest "")
                 (values label-items state-after-labels)]
                [(string-prefix? rest ".")
                 (define-values (directive-items state-after-directive)
                   (parse-directive rest source line-number state-after-labels))
                 (values (append label-items directive-items) state-after-directive)]
                [else
                 ;; 函数中途切到数据段后的指令 (评审 2 F-16: 会被当成函数体的代码)。输入本身写错,
                 ;; 报错不附 "按 MRS 汇编语法合法" (原先附上, 读着像解析器不支持)
                 (when (and (gnu-state-in-function? state-after-labels)
                            (not (eq? (gnu-state-section state-after-labels) 'text)))
                   (raise (exn:fail:gnu-input
                           (format "gnu-parser: instruction in a data section inside a function: ~a" rest)
                           (current-continuation-marks))))
                 (values (append label-items
                                 (list (parse-instruction-line rest source line-number)))
                         state-after-labels)]))))))))

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(provide parser-gnu-parser-implementation)
(define parser-gnu-parser-implementation
  (parser-gnu-parser-impl parse-gnu-line/state))
