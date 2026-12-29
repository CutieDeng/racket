#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/zero-ext.rkt - 删冗余的 32 位自传送 (纯)
;; ============================================================
;;
;; mov wN, wN 把 xN 的高 32 位清零, emit 不删 (emit.rkt whole-register-self-move?)。到达它的
;; 每条路径上 xN 最后一次被写都是 32 位写 (任何写 wN 的指令都把高 32 位清零) 时, 高 32 位
;; 已经是零, 这条传送不改任何位, 删掉。
;;
;; 来源: 内联的出口复制 (inline.rkt) 按形参的视图复制回实参; 形参是 w、实参在调用方也按 x
;; 读时复制不是值复制 (value-copy.rkt), 分配器把两端合并之后剩下 mov wN, wN。被调方最后写形参
;; 用的就是 32 位指令时 (常见), 它是冗余的。
;;
;; 分配之后在物理寄存器上做前向的必然分析: 集合 = 高 32 位确知为零的 GPR 编号。
;;   - 写 wN (定义的视图是 w): 加入 N;
;;   - 写 xN、调用 (bl、blr 一族)、svc/hvc/smc: 去掉 (调用整个清空);
;;   - 指示 (save!/load! 等, 标号与 reg-interfere 除外): 清空;
;;   - 函数入口: 空; 汇合处: 各前驱的交。
;; 不认识的情形一律去掉, 只会少删。

(require racket/list
         racket/pvector
         racket/intmap
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction? indirect-jump?
                  extract-branch-target target-info)
         racket/match
         (only-in "../../../semantic/util/use-def.rkt"
                  extract-use-def use-def-flat-defs reg-ref-kind reg-ref-id))

(provide eliminate-redundant-zero-extensions)

;; 'all 表示全集 (尚未到达的块)
(define (meet a b)
  (cond [(eq? a 'all) b] [(eq? b 'all) a] [else (filter (lambda (n) (memv n b)) a)]))

(define (zero-ext-self-move? ins)
  (and (ast-ins? ins)
       (eq? (ast-ins-mnemonic ins) 'mov)
       (let ([ops (ast-ins-operands ins)])
         (and (= (length ops) 2)
              (andmap ast-reg? ops)
              (for/and ([r (in-list ops)])
                (and (eq? (ast-reg-kind r) 'w)
                     (exact-integer? (ast-reg-id r))
                     (< (ast-reg-id r) 31)
                     (not (ast-reg-index r)) (not (ast-reg-element r))))
              (= (ast-reg-id (first ops)) (ast-reg-id (second ops)))))))

;; 一条语句之后的集合
(define (transfer stmt known)
  (cond
    [(ast-directive? stmt)
     (if (memq (ast-directive-kind stmt) '(label reg-interfere)) known '())]
    [(not (ast-ins? stmt)) '()]
    [(or (call-instruction? stmt) (memq (ast-ins-mnemonic stmt) '(svc hvc smc))) '()]
    [else
     (define defs (with-handlers ([exn:fail? (lambda (_) #f)])
                    (use-def-flat-defs (extract-use-def stmt))))
     (cond
       [(not defs) '()]
       [else
        (for/fold ([k known]) ([d (in-list defs)])
          (define id (reg-ref-id d))
          (cond
            [(not (exact-integer? id)) k]
            [(eq? (reg-ref-kind d) 'w) (if (memv id k) k (cons id k))]
            [else (remv id k)]))])]))

(define (block-out instrs in)
  (for/fold ([k in]) ([s (in-pvector instrs)]) (transfer s k)))

(define (eliminate-redundant-zero-extensions fn)
  (define blocks (asm-function-blocks fn))
  (define entry (asm-function-entry fn))
  (define keys (for/list ([kv (in-intmap-pairs blocks)]) (car kv)))
  (define (key-of bbid) (if (bb-id? bbid) (bb-id-val bbid) bbid))
  (define has-candidate?
    (for*/or ([kv (in-intmap-pairs blocks)]
              [s (in-pvector (basic-block-instructions (cdr kv)))])
      (zero-ext-self-move? s)))
  ;; 进入块的边不全在控制流图里时前驱的交不可靠, 不做: 取了地址的标号、间接跳转、bl 到
  ;; 本函数的标号 (函数内子程序: 图里没有到子程序的边; 评审 m12 第 1 轮 F1)
  (define indirect?
    (or (pair? (fn-get-info fn 'address-taken-labels '()))
        (for*/or ([kv (in-intmap-pairs blocks)]
                  [s (in-pvector (basic-block-instructions (cdr kv)))])
          (and (ast-ins? s)
               (or (indirect-jump? s)
                   (and (call-instruction? s)
                        (match (extract-branch-target s)
                          [(target-info 'label name) (and (fn-get-id fn name) #t)]
                          [_ #f])))))))
  (cond
    [(or (not has-candidate?) indirect? (not entry)) fn]
    [else
     ;; 块入口的集合, 迭代到不动点
     (define in-sets (make-hash))
     (define (in-of k)
       (if (equal? k (key-of entry))
           '()
           (let ([r (for/fold ([acc 'all]) ([p (in-list (fn-predecessors fn k))] #:when p)
                      (define pk (key-of p))
                      (define pin (hash-ref in-sets pk 'all))
                      (meet acc (if (eq? pin 'all)
                                    'all
                                    (block-out (basic-block-instructions (intmap-ref blocks pk)) pin))))])
             (if (eq? r 'all) r (sort r <)))))
     (let loop ()
       (define changed?
         (for/fold ([ch #f]) ([k (in-list keys)])
           (define new (in-of k))
           (define old (hash-ref in-sets k 'all))
           (cond
             [(equal? new old) ch]
             [else (hash-set! in-sets k new) #t])))
       (when changed? (loop)))
     (define new-blocks
       (for/fold ([bs blocks]) ([k (in-list keys)])
         (define block (intmap-ref blocks k))
         (define in (hash-ref in-sets k 'all))
         (define-values (out _)
           (for/fold ([acc (pvector-empty)] [known (if (eq? in 'all) '() in)])
                     ([s (in-pvector (basic-block-instructions block))])
             (if (and (zero-ext-self-move? s)
                      (memv (ast-reg-id (first (ast-ins-operands s))) known))
                 (values acc known)
                 (values (pvector-cons-right acc s) (transfer s known)))))
         (intmap-set bs k (struct-copy basic-block block [instructions out]))))
     (struct-copy asm-function fn [blocks new-blocks])]))
