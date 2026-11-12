#lang racket/base

;; ============================================================
;; grammar/util/effects.rkt - 编码的副作用类别: 访存、屏障、NZCV、访存定序 (纯)
;; ============================================================
;;
;; encoding-effects: encoding (grammar.rkt) -> effects
;;   memory     'none | 'load | 'store | 'both
;;   barrier?   调度不跨越 (系统指令、提示、屏障、异常、分支)
;;   nzcv-read? / nzcv-write?
;;   order      'none | 'acquire | 'acquire-pc | 'release | 'acq-rel
;;   exclusive? 独占访存 (LDXR/STXR 一族, 含 LDXP/STXP 与非特权的 LDTXR/STTXR)
;;   ffr-read? / ffr-write?  SVE 首错寄存器 FFR
;;   prefix?    下一条指令须紧随其后 (调度不得拆开)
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
;;     (含谓词计数器与成对的)、PNEXT、MATCH/NMATCH; MOPS 序言 (CPYP/CPYFP/SETP/SETGP/SETGOP
;;     ..., 按算法选项 A/B 置 {0,0,0,0} / {0,0,1,0})
;;   NZCV 读: 带进位加减 (ADC、SBC)、条件比较 (CCMP、FCCMP)、条件选择 (CSEL、FCSEL)、
;;     RMIF、SETF8 (保留 C)、CTERM (保留部分标志); MOPS 主体与尾声 (按 C 核对算法选项,
;;     不写 NZCV)。MOPS 依据 A64 XML 的 CPYFP/SETP 页伪码 (只有序言写 PSTATE.NZCV)
;;   SVE 浮点比较 (FCMEQ ... 谓词结果) 不写 NZCV。
;;   FFR 写: SETFFR、WRFFR (sve_pred_wrffr); FFR 读: RDFFR、RDFFRS (sve_int_rdffr*);
;;     读且写: 首错与不错加载 LDFF1*、LDNF1* (连续的在 sve_mem_cldff/cldnf 组, gather 的
;;     固定位 ff=1): 读不到的元素及其后的 FFR 位清零, 其余位保留
;;   前缀 (prefix?): MOVPRFX (与其后被前缀的指令成对, 拆开后 clang 拒收); MOPS 的序言
;;     与主体 (CPY*、SET*、SETGO* 的 P 与 M, 其后须是同一族的 M 与 E; 阶段在 CPY 的 op1,
;;     op1=11 的 SET/SETGO 在 op2 的高两位: 00 P、01 M、10 E)
;;   定序 (ARM ARM B2.3 的 Load-Acquire / Load-AcquirePC / Store-Release):
;;     ldstord (LDAR/STLR、LDLAR/STLLR): L=1 acquire, L=0 release
;;     ldstexcl* (LDAXR/STLXR ...): o0=1 时 L=1 acquire, L=0 release; o0=0 无序
;;     comswap* (CAS*): L=1 acquire, o0=1 release
;;     memop*、rcw* (LSE 原子、LSE128、LSUI、RCW): A=1 acquire, R=1 release;
;;       o3=1 opc=100 A=1 R=0 是 LDAPR/LDAPRB/LDAPRH (RCpc, acquire-pc)
;;     ldapstl_*、ldiappstilp、LDAP1/STL1 (FEAT_LRCPC2/3): ld* 读, st* 写;
;;       读为 acquire-pc, 但 LDAP/LDAPP 未确证是 RCpc, 按 RCsc (acquire) 保守
;;     acquire 与 acquire-pc 只差一条: 程序序在前的 release 不得排到 acquire 之后
;;     (RCsc), acquire-pc 无此约束; 误判 RCpc 为 RCsc 只多一条边, 反之不安全。

(require racket/list
         racket/string
         "grammar.rkt")

(provide (struct-out effects)
         encoding-effects
         encoding-mnemonic)

(struct effects (memory barrier? nzcv-read? nzcv-write? order exclusive? ffr-read? ffr-write?
                 prefix?)
  #:transparent)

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

;; MOPS 的序言 (CPY*P、SET*P、SETG*P、SETGO*P) 写 NZCV、主体与收尾 (*M、*E) 读 (mops-stage 判阶段);
;; FJCVTZS 与 RCW* 写 (ARM ARM; 与 LLVM 21 的 Defs/Uses 一致; 评审 1 R2-5)。评审 2 U-12: RCWCLR/
;; RCWSET/RCWSWP 及其 S/P/A/L 变体在 ldst/memop、memop_128 组, 原先只按 ldst/rcw 组判, 漏; 按助记符判
(define (rcw? e)
  (regexp-match? #rx"^rcws?(cas|clr|set|swp)p?(a|l|al)?$" (encoding-mnemonic e)))

(define (nzcv-write? e)
  (or (and (group-match? s-bit-group-rx e) (equal? (fixed e "S") "1"))
      (equal? (mops-stage e) "00")                   ; MOPS 序言 (CPY*P/SET*P)
      (equal? (encoding-mnemonic e) "fjcvtzs")       ; 评审 1 R2-5
      (rcw? e)                                       ; RCW* (评审 2 U-12)
      (and (group-match? #rx"^(dpimm/log_imm|dpreg/log_shift)" e) (equal? (fixed e "opc") "11"))
      (group-match? always-write-group-rx e)))

(define (bit-set? e field) (equal? (fixed e field) "1"))

(define (order-of acquire? release?)
  (cond [(and acquire? release?) 'acq-rel]
        [acquire? 'acquire]
        [release? 'release]
        [else 'none]))

(define (memory-order e)
  (define m (encoding-mnemonic e))
  (cond
    [(group-match? #rx"^ldst/ldstord" e)
     (if (bit-set? e "L") 'acquire 'release)]
    [(group-match? #rx"^ldst/ldstexcl" e)
     (if (bit-set? e "o0") (if (bit-set? e "L") 'acquire 'release) 'none)]
    [(group-match? #rx"^ldst/comswap" e)
     (order-of (bit-set? e "L") (bit-set? e "o0"))]
    [(group-match? #rx"^ldst/(memop|rcw)" e)
     (if (and (bit-set? e "o3") (equal? (fixed e "opc") "100")
              (bit-set? e "A") (not (bit-set? e "R")))
         'acquire-pc
         (order-of (bit-set? e "A") (bit-set? e "R")))]
    [(or (group-match? #rx"^ldst/(ldapstl_|ldiappstilp)" e)
         (member m '("ldap1" "stl1")))
     (cond [(regexp-match? #rx"^(ldapr|ldapur|ldiapp|ldap1)" m) 'acquire-pc]
           [(regexp-match? #rx"^ld" m) 'acquire]
           [else 'release])]
    [else 'none]))

(define (ffr-load? e)
  (or (group-match? #rx"^sve/sve_memcld/sve_mem_cld(ff|nf)" e) (bit-set? e "ff")))

(define (prefix? e)
  (or (equal? (encoding-mnemonic e) "movprfx")
      (and (member (mops-stage e) '("00" "01")) #t)))

;; MOPS (CPY*、SET*、SETGO*) 的阶段: "00" 序言、"01" 主体、"10" 尾声; 不是 MOPS 为 #f
(define (mops-stage e)
  (and (group-match? #rx"^ldst/mem(cms|set_go)" e)
       (let ([op1 (fixed e "op1")])
         (if (equal? op1 "11") (substring (fixed e "op2") 0 2) op1))))

(define (encoding-effects e)
  (effects (memory-class e)
           ;; reserved/perm_undef (UDF) 一定引发异常, 同为屏障 (LLVM 记 hasSideEffects; 评审 3 U-9:
           ;; 原先不是, 调度可把它与前后指令换序)
           (group-match? #rx"^(control/|reserved/perm_undef)" e)
           (or (group-match? read-group-rx e) (and (member (mops-stage e) '("01" "10")) #t))
           (nzcv-write? e)
           (memory-order e)
           (group-match? #rx"^ldst/ldstexcl" e)
           (or (group-match? #rx"^sve/sve_pred_gen_d/sve_int_rdffr" e) (ffr-load? e))
           (or (group-match? #rx"^sve/sve_pred_wrffr" e) (ffr-load? e))
           (prefix? e)))
