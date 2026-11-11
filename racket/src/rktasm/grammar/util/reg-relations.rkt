#lang racket/base

;; ============================================================
;; grammar/util/reg-relations.rkt - 同一条指令里须为不同寄存器的操作数 (纯)
;; ============================================================
;;
;; clang 21 按 "unpredictable" 拒的寄存器重合 (逐个编码与寻址实测; GNU as 都收, 按验收
;; 规则不收):
;;   - 写回 (前/后变址、LDRAA/LDRAB 写回) 的基址也是传送寄存器
;;   - LDP 的两个目的相同; LDP/STP 前/后变址的基址也是 Rt 或 Rt2 (逐个编码见 pair-rules;
;;     LDPSW 后变址与 LDP 前/后变址的 Rt = Rt2 两个汇编器都收)
;;   - STXR/STXP 的状态寄存器也是传送或基址寄存器 (wzr 与 xzr 算同一个)
;;   - MOPS (CPY*/SET*) 的三个寄存器
;; ST64BV/ST64BV0 的状态寄存器落在 Xt..Xt+7 里、LD64B 的基址落在 Xt..Xt+7 里两个汇编器
;; 都收, 不在这里。
;;
;; 两处共用 (评审 2 U-6/V-2): check.rkt 对写出的寄存器号报错; reg-constraints.rkt 对
;; 虚拟寄存器给出 'distinct 约束, 分配器连干涉边。原先只有前者: 校验时虚拟寄存器按出现序
;; 取替代编号, 恒过; 只在本条指令里活着的源与 STXR 的状态寄存器分到同一个
;; (stxr w0, x0, [x1])。
;;
;; distinct-register-pairs: 编码 id × 绑定 -> ((binding binding 消息 zr?) ...), zr? 为真
;; 时 wzr 与 xzr 算同一个寄存器

(require racket/list
         "match.rkt")

(provide distinct-register-pairs
         distinct-registers-encoding?
         mops-encoding?)

(define pair-rules
  (list (cons #rx"^LDP_(32|64)_ldstpair_off$" '(tt))
        (cons #rx"^LDP_(32|64)_ldstpair_(pre|post)$" '(tn t2n))
        (cons #rx"^STP_(32|64)_ldstpair_(pre|post)$" '(tn t2n))
        (cons #rx"^LDPSW_64_ldstpair_off$" '(tt))
        (cons #rx"^LDPSW_64_ldstpair_pre$" '(tn t2n))
        (cons #rx"^LDPSW_64_ldstpair_post$" '(tt))
        (cons #rx"^LDP_[SDQ]_ldstpair_(off|pre|post)$" '(tt))))

(define writeback-message "写回的基址寄存器也是传送寄存器 (结果不可预测)")

(define (writeback-encoding? id) (regexp-match? #rx"_ldst_imm(pre|post)$|^LDRA[AB]_64W_ldst_pac$" id))
(define (pair-rule id) (for/first ([r (in-list pair-rules)] #:when (regexp-match? (car r) id)) (cdr r)))
(define (exclusive-encoding? id) (regexp-match? #rx"_ldstexcl[rp]$" id))
;; MOPS: CPY*/SET* 与 SETG*O (FEAT_MOPS_GO, 编码名 _memset_go; 评审 2 V-11 时补: 原先
;; setgop [x0]!, x0! 同号不报)
(define (mops-encoding? id) (regexp-match? #rx"_(CPY|SET)_mem(cms|set)$|_memset_go$" id))

;; 编码可能有须为不同寄存器的操作数 (distinct-register-pairs 可能非空)
(define (distinct-registers-encoding? id)
  (or (writeback-encoding? id) (and (pair-rule id) #t) (exclusive-encoding? id) (mops-encoding? id)))

(define (distinct-register-pairs id binds)
  (define (find d) (findf (lambda (b) (equal? (binding-display b) d)) binds))
  (define base (find "<Xn|SP>"))
  (define transfer (filter (lambda (b) (member (binding-display b) '("<Xt>" "<Wt>" "<Xt1>" "<Xt2>" "<Wt1>" "<Wt2>")))
                           binds))
  (define pair
    (for*/first ([k (in-list '("X" "W" "S" "D" "Q"))]
                 [t1 (in-value (find (format "<~at1>" k)))]
                 [t2 (in-value (find (format "<~at2>" k)))]
                 #:when (and t1 t2))
      (list t1 t2)))
  (define writeback? (writeback-encoding? id))
  (define pair-checks (pair-rule id))
  (define ws (find "<Ws>"))
  (define exclusive-store? (and ws (exclusive-encoding? id)))
  (define mops? (mops-encoding? id))
  (append
   (if (and writeback? base)
       (for/list ([t (in-list transfer)]) (list t base writeback-message #f))
       '())
   (if (and pair-checks pair)
       (append
        (if (memq 'tt pair-checks)
            (list (list (car pair) (cadr pair) "LDP 的两个目的寄存器相同 (结果不可预测)" #f))
            '())
        (if (and base (memq 'tn pair-checks)) (list (list (car pair) base writeback-message #f)) '())
        (if (and base (memq 't2n pair-checks)) (list (list (cadr pair) base writeback-message #f)) '()))
       '())
   (if exclusive-store?
       (let ([m "STXR/STXP 的状态寄存器也是传送或基址寄存器 (结果不可预测)"])
         (append (for/list ([t (in-list transfer)]) (list ws t m #t))
                 (if base (list (list ws base m #f)) '())))
       '())
   (if mops?
       (let ([rs (filter values (map find '("<Xd>" "<Xs>" "<Xn>")))])
         (for*/list ([tail (in-list (let loop ([l rs]) (if (null? l) '() (cons l (loop (cdr l))))))]
                     [b (in-list (cdr tail))])
           (list (car tail) b "MOPS 的三个寄存器须两两不同" #f)))
       '())))
