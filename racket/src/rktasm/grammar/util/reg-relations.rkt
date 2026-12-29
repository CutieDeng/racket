#lang racket/base

;; ============================================================
;; grammar/util/reg-relations.rkt - 同一条指令里须为不同寄存器的操作数 (纯)
;; ============================================================
;;
;; ARM ARM 解码伪码定为 CONSTRAINED UNPREDICTABLE 的寄存器重合, 不收:
;;   - 写回 (前/后变址、LDRAA/LDRAB 写回、LDAPR 后变址与 STLR 前变址) 的基址也是传送寄存器
;;   - 成对加载 (LDP/LDPSW/LDTP、LDNP/LDTNP、LDXP/LDAXP、LDIAPP) 的两个目的相同; 成对访存
;;     前/后变址的基址也是 Rt 或 Rt2, 只比通用寄存器 (逐个编码见 pair-rules)
;;   - STXR/STXP 的状态寄存器也是传送或基址寄存器 (wzr 与 xzr 算同一个)
;;   - MOPS (CPY*/SET*) 的三个寄存器
;; 其中一部分 clang 21 拒; 其余两个汇编器都收 (逐个实测: LDXP/LDAXP/LDNP 与 LDP/LDPSW 前/后
;; 变址的 Rt = Rt2、LDPSW 后变址的回写重合 clang 21 收, GNU as 2.42 警告 unpredictable 后收;
;; LDAPR/STLR 回写、LDIAPP/STILP 两者都不警告), 结果不可预测, 同样不收 (合并 v9.3-dev 时定)。
;; STGP 的解码没有回写重合的条款 (先读 Rt/Rt2 再写回 Rn), 收。SIMD/FP 的 Rt 与 Rn 编号相同
;; 不算重合。ST64BV/ST64BV0 的状态寄存器落在 Xt..Xt+7 里、LD64B 的基址落在 Xt..Xt+7 里
;; 两个汇编器都收, 不在这里。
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

;; 成对访存: tt = 加载的 Rt == Rt2; tn / t2n = 回写且 Rn 也是 Rt / Rt2 (通用寄存器)。
;; LDIAPP/STILP 的回写形式 (LDIAPP 后变址、STILP 前变址) 是 opc2 = 0000 的编码, 解码同 LDP/STP
(define pair-rules
  (list (cons #rx"^(LDP|LDTP)_(32|64)_ldstpair_off$|^LDPSW_64_ldstpair_off$" '(tt))
        (cons #rx"^(LDP|LDTP)_(32|64)_ldstpair_(pre|post)$|^LDPSW_64_ldstpair_(pre|post)$" '(tt tn t2n))
        (cons #rx"^(STP|STTP)_(32|64)_ldstpair_(pre|post)$" '(tn t2n))
        (cons #rx"^(LDP|LDTP)_[SDQ]_ldstpair_(off|pre|post)$" '(tt))
        (cons #rx"^(LDNP|LDTNP)_(32|64|[SDQ])_ldstnapair_offs$" '(tt))
        (cons #rx"^(LDXP|LDAXP)_LP(32|64)_ldstexclp$" '(tt))
        (cons #rx"^LDIAPP_(32L|64L)_ldiappstilp$" '(tt))
        (cons #rx"^LDIAPP_(32LE|64LS)_ldiappstilp$" '(tt tn t2n))
        (cons #rx"^STILP_(32SE|64SS)_ldiappstilp$" '(tn t2n))))

(define writeback-message "写回的基址寄存器也是传送寄存器 (结果不可预测)")

(define (writeback-encoding? id)
  (regexp-match? #rx"_ldst_imm(pre|post)$|^LDRA[AB]_64W_ldst_pac$|_ldapstl_writeback$" id))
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
            (list (list (car pair) (cadr pair) "成对加载的两个目的寄存器相同 (结果不可预测)" #f))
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
