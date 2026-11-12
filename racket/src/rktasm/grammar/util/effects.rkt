#lang racket/base

;; ============================================================
;; grammar/util/effects.rkt - 编码的副作用类别: 访存、屏障、NZCV (纯)
;; ============================================================
;;
;; encoding-effects: encoding (grammar.rkt) -> effects
;;   memory     'none | 'load | 'store | 'both
;;   barrier?   调度不跨越 (系统指令、提示、屏障、异常、分支)
;;   nzcv-read? / nzcv-write?
;;
;; MRS 开源版没有伪码; 依据是编码所在的指令组 (encoding-group, A64 指令组树的路径)、
;; 编码固定位与助记符, 规则按 ARM ARM:
;;   访存: ldst/*、sve/sve_mem*、sme/mortlach_mem、sme/mortlach_multi_mem_*。
;;     读改写 (both): 原子 (memop*)、比较交换 (comswap*)、RCW (rcw*)、MOPS 复制 (CPY*);
;;     MOPS 置值 (SET*) 为 store; 其余按助记符: ld* load, st* store (含独占存储,
;;     STG 一类标签存储, GCSSTR), prf*/rprfm none, 其他 both
;;   屏障: control/* (屏障、提示、PSTATE、系统指令、系统寄存器、异常、分支) 与 reserved/perm_undef (UDF)
;;   NZCV 写: 基本数据处理与 SVE 谓词组里固定位 S=1 的 (ADDS、SUBS、ADCS、CCMP、SUBPS、
;;     RMIF、SETF8、ANDS (谓词)、BRKAS、PTRUES、RDFFRS、PTEST、PFIRST ...); 逻辑运算
;;     opc=11 (ANDS、BICS); 浮点比较 (FCMP、FCCMP); SVE 整数比较、CTERM、WHILE*
;;     (含谓词计数器与成对的)、PNEXT、MATCH/NMATCH
;;   NZCV 读: 带进位加减 (ADC、SBC)、条件比较 (CCMP、FCCMP)、条件选择 (CSEL、FCSEL)、
;;     RMIF、SETF8 (保留 C)、CTERM (保留部分标志)
;;   SVE 浮点比较 (FCMEQ ... 谓词结果) 不写 NZCV。

(require racket/list
         racket/string
         "grammar.rkt")

(provide (struct-out effects)
         encoding-effects
         encoding-mnemonic)

(struct effects (memory barrier? nzcv-read? nzcv-write?) #:transparent)

;; 编码的助记符: 汇编符号的第一个字面量 (小写)
(define (encoding-mnemonic e)
  (define lit (findf string? (encoding-symbols e)))
  (string-downcase (string-trim (or lit ""))))

(define (group-match? rx e) (regexp-match? rx (encoding-group e)))

(define (fixed e field)
  (cond [(assoc field (encoding-fixed e)) => cdr] [else #f]))

(define memory-group-rx #rx"^(ldst/|sve/sve_mem|sme/mortlach_mem|sme/mortlach_multi_mem)")
(define rmw-group-rx #rx"^ldst/(memop|comswap|rcw)")

(define (memory-class e)
  (define m (encoding-mnemonic e))
  (cond
    [(not (group-match? memory-group-rx e)) 'none]
    [(group-match? rmw-group-rx e) 'both]
    [(group-match? #rx"^ldst/(memcms|memset)" e)
     (if (regexp-match? #rx"^set" m) 'store 'both)]
    [(regexp-match? #rx"^ld" m) 'load]
    [(regexp-match? #rx"^(st|gcsst)" m) 'store]
    [(regexp-match? #rx"^r?prf" m) 'none]
    [else 'both]))

;; 固定位 S=1 表示置标志的组 (SIMD 里 S 另有含义, 如 FMLAL 的减法)
(define s-bit-group-rx
  #rx"^(dpimm/addsub|dpreg/(addsub|dp_2src|condcmp|rmif|setf)|sve/sve_pred_gen)")

(define always-write-group-rx
  #rx"^(simd_dp/(floatcmp|floatccmp)|sve/(sve_cmpvec|sve_cmpsimm|sve_cmpuimm|sve_cmpgpr|sve_intx_string)|sve/sve_while_pn/sve_int_while_rr_(pair|pn)|sve/sve_pred_gen_d/sve_int_pnext)")

(define read-group-rx
  #rx"^(dpreg/(addsub_carry|condcmp|condsel|rmif|setf)|simd_dp/(floatccmp|floatsel)|sve/sve_cmpgpr/sve_int_cterm)")

;; MOPS 的序言 (CPY*P、SET*P、SETG*P、SETGO*P) 写 NZCV、主体与收尾 (*M、*E) 读; FJCVTZS 与
;; RCW* 写 (ARM ARM; 与 LLVM 21 的 Defs/Uses 一致; 评审 1 R2-5)。评审 2 U-12: RCWCLR/RCWSET/
;; RCWSWP 及其 S/P/A/L 变体在 ldst/memop、memop_128 组, 原先只按 ldst/rcw 组判, 漏; 按助记符判。
;; U-16: SETGO* (FEAT_MOPS_GO) 原先不算 MOPS
(define (mops-prologue? e)
  (and (group-match? #rx"^ldst/(memcms|memset)" e)
       (regexp-match? #rx"^(cpyf?|setg?o?)p" (encoding-mnemonic e))))
(define (mops-body? e)
  (and (group-match? #rx"^ldst/(memcms|memset)" e)
       (regexp-match? #rx"^(cpyf?|setg?o?)[me]" (encoding-mnemonic e))))
(define (rcw? e)
  (regexp-match? #rx"^rcws?(cas|clr|set|swp)p?(a|l|al)?$" (encoding-mnemonic e)))

(define (nzcv-write? e)
  (or (and (group-match? s-bit-group-rx e) (equal? (fixed e "S") "1"))
      (mops-prologue? e)
      (equal? (encoding-mnemonic e) "fjcvtzs")
      (rcw? e)
      (and (group-match? #rx"^(dpimm/log_imm|dpreg/log_shift)" e) (equal? (fixed e "opc") "11"))
      (group-match? always-write-group-rx e)))

(define (encoding-effects e)
  (effects (memory-class e)
           ;; reserved/perm_undef (UDF) 一定引发异常, 同为屏障 (LLVM 记 hasSideEffects; 评审 3 U-9:
           ;; 原先不是, 调度可把它与前后指令换序)
           (group-match? #rx"^(control/|reserved/perm_undef)" e)
           (or (group-match? read-group-rx e) (mops-body? e))
           (nzcv-write? e)))
