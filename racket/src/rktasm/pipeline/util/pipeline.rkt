#lang racket

;; 由 pipeline/component/pipeline.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "regalloc/types.rkt"
         "regalloc/liveness.rkt"
         "regalloc/interference.rkt"
         "regalloc/allocator.rkt"
         "regalloc/rewriter.rkt"
         "regalloc/abi.rkt"
         "regalloc/spill-config.rkt"
         "regalloc/save-load.rkt"
         "regalloc/loop-analysis.rkt"
         "regalloc/remat-split.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/use-def.rkt"
         "../../semantic/util/validate.rkt"
         "../../parser/util/ast.rkt"
         racket/pvector
         racket/intmap
         racket/graph)

(provide (struct-out pipeline-config)
         make-pipeline-config
         default-pipeline-config
         (struct-out pipeline-result)
         debug-ref-byte-size
         debug-ref-name
         declared-param-reg-symbols)


;; ============================================================
;; 配置
;; ============================================================

(struct pipeline-config
  (abi              ; abi-config - ABI 配置
   spill            ; spill-config - 溢出策略
   max-iters        ; integer - 最大迭代次数
   debug-level      ; 0=none, 1=summary, 2=detail, 3=trace
   call-contracts)  ; call-contracts | #f - 被调方契约 (regalloc/call-clobbers.rkt)
  #:transparent)

(define (make-pipeline-config
          #:abi [abi arm64-abi]
          #:spill [spill default-spill-config]
          #:max-iters [max-iters 10]
          #:debug-level [debug-level 0]
          #:call-contracts [call-contracts #f])
  (pipeline-config abi spill max-iters debug-level call-contracts))

(define default-pipeline-config
  (make-pipeline-config))

;; ============================================================
;; 结果
;; ============================================================

(struct pipeline-result
  (function          ; 变换后的 asm-function
   liveness          ; fn-liveness
   interference      ; multi-class-ig (3 张干涉图)
   allocation        ; alloc-result (合并后的分配结果)
   multi-allocation  ; multi-alloc-result (分类的分配结果)
   spill-slots       ; pvector[spill-slot]
   frame-size        ; 栈帧大小
   iterations        ; 溢出迭代次数
   errors)           ; (listof error) - 分配失败信息
  #:transparent)

(define (debug-ref-byte-size ref)
  (case (reg-ref-kind ref)
    [(w s) 4]
    [(x d) 8]
    [(b) 1]
    [(h) 2]
    [(q v z) 16]
    [else 8]))

(define (debug-ref-name ref)
  (format "~a.~a" (reg-ref-kind ref) (reg-ref-id ref)))

;; 健全性关卡：GPR 虚拟寄存器被“使用”却在整个函数体内“从未被定义”，且不是声明
;; 形参（in:/out:）——这样的寄存器没有任何值来源。它多半是忘了在 `.context` 里
;; pin 到物理寄存器、或忘了 `in:` 声明的入参（典型：某个入参指针）。旧行为是把它
;; 静默着色到任意物理寄存器、产出读错寄存器的代码（如从错误地址加载 → 运行时
;; 段错误）；这里改为汇编期 fail-fast，带清晰指引。
;;
;; 只查“通篇无定义”（而非 liveness 的 live-in）：liveness 是保守上近似，会把大量
;; 已定义、只是某路径上先用后定义的正常临时算作入口 live-in（deflate 库里有几十
;; 个这样的临时，差分已验证正确）——用“无定义”做信号才能零误报地区分真 bug。
;; 只查 GPR：整数/指针入参是危险类；向量的 SHA3 指令(eor3/rax1)use-def 建模不全，
;; 不纳入以免误报。声明形参（in:/out:）合法地“无定义”（值由 ABI 传入），须排除。
(define (declared-param-reg-symbols fn)
  (define params (fn-get-info fn 'function-params #f))
  (if params
      (for/fold ([s (set)]) ([param (in-list params)])
        (match param
          [(list _mode (? ast-reg? formal)) (set-add s (ast-reg-id formal))]
          [_ s]))
      (set)))
