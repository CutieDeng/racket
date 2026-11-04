#lang racket

(require "../../util/regalloc/loop-analysis.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; pipeline/regalloc/loop-analysis.rkt - 循环深度分析
;; ============================================================
;;
;; 在 CFG 上检测循环（回边）并计算每个 basic block 的循环嵌套深度。
;; 用于溢出代价计算：热循环中的变量代价高，优先保留在寄存器中。
;;
;; 算法：
;;   1. DFS 计算支配树（简化：用 DFS 序 + 回边检测）
;;   2. 检测回边（u→v 且 v 支配 u）
;;   3. 每个 basic block 标记循环嵌套深度

(require "../../../semantic/util/control-flow.rkt")

(provide
  ;; 主函数
  compute-loop-depths      ; asm-function -> hash[bb-id-val -> integer]

  ;; 查询
  get-loop-depth)

;; 计算每个 basic block 的循环嵌套深度
;; fn : asm-function
;; → hash[bb-id-val -> integer]  (0 = 不在循环中)
(define (compute-loop-depths fn)
  (define entry (asm-function-entry fn))
  (unless entry
    (make-hash))

  (define-values (idom rpo) (compute-dominators fn))

  ;; 检测回边：u→v 且 v 支配 u
  ;; 每条回边定义一个自然循环
  (define back-edges '())
  (for ([b (in-list rpo)])
    (for ([succ (in-list (fn-successors fn b))])
      (when succ
        (define succ-val (if (bb-id? succ) (bb-id-val succ) succ))
        (when (dominates? idom succ-val b)
          (set! back-edges (cons (cons b succ-val) back-edges))))))

  ;; 对每条回边，找到自然循环体（从尾节点回溯到头节点的所有节点）
  ;; 然后增加这些节点的深度
  (define depths (make-hash))
  (for ([b (in-list rpo)])
    (hash-set! depths b 0))

  (for ([edge (in-list back-edges)])
    (define tail (car edge))
    (define head (cdr edge))

    ;; 自然循环体：从 tail 反向 BFS/DFS 到 head
    (define loop-body (mutable-set head))
    (define worklist (if (equal? tail head) '() (list tail)))
    (set-add! loop-body tail)

    (let process ()
      (unless (null? worklist)
        (define node (car worklist))
        (set! worklist (cdr worklist))
        (for ([pred (in-list (fn-predecessors fn node))])
          (when pred
            (define pred-val (if (bb-id? pred) (bb-id-val pred) pred))
            (unless (set-member? loop-body pred-val)
              (set-add! loop-body pred-val)
              (set! worklist (cons pred-val worklist)))))
        (process)))

    ;; 增加循环体中所有节点的深度
    (for ([b (in-set loop-body)])
      (hash-set! depths b (add1 (hash-ref depths b 0)))))

  depths)
