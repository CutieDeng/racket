#lang racket/base

;; ============================================================
;; grammar/util/roles.rkt - 寄存器操作数的读写角色 (纯)
;; ============================================================
;;
;; display-role: 编码 × 寄存器 display -> 'def | 'use | 'def+use | #f (不是寄存器)
;;
;; 来源 1: MRS 字段名 (encoded_in)。寄存器字段 = 种类字母 (R Z V P PN) + 角色后缀:
;;   d                    def
;;   n m a k g v (等)     use
;;   dn da dm             def+use
;;   t t1 t2 (传输)       读内存的为 def, 写内存的为 use (编码固定位 L, 否则助记符)
;;   s                    按指令类, 见下
;; 来源 2: MRS 开源版没有伪码, 下列由 ARM ARM 的指令语义写成表 (字段名是 Rd/Zd/Rt,
;; 实际读且写):
;;   - 累加/插入/保留: MLA、SDOT、FMLA (AdvSIMD)、SSRA、SLI/SRI、BSL/BIT/BIF、
;;     TBX/TBXQ、SADALP、SABAL/UABAL(2)、SHA*/SM3*/SM4E/AESE/AESD、INS (含 MOV 元素
;;     别名)、FMOV 到高半、ORR/BIC (向量, 立即数)
;;   - 写高半、保留低半的 "2" 形式: XTN2、SHRN2、ADDHN2、FCVTN2 ...
;;   - SVE2 写奇数 (top) 元素、保留偶数元素的: 窄化 top (ADDHNT ... SQXTUNT、FCVTNT、
;;     BFCVTNT)、EORBT/EORTB; PMOV 到向量 (只写一段)
;;   - 目的也是源: SCLAMP/UCLAMP/FCLAMP/BFCLAMP; PAC*/AUT*/XPAC* (改写指针的高位)
;;   - 单元素加载 (LD1..LD4 单结构、LDAP1, 只写一个元素); LDG (只写标签位 [59:56])
;;   - SVE/SME 合并谓词 (/M): 未激活的元素保留
;;   - MOVK、BFM 族 (BFI/BFXIL/BFC): 只改部分位
;; Rs 的角色: CAS/CASP 为 def+use (读比较值、写回旧值); 独占存储 (STXR、STLTXR 等) 与
;; ST64BV/ST64BV0 为 def (状态); 原子 LD<op>/SWP/ST<op> 为 use; MOPS CPY 为 def+use;
;; 其余 use。
;; MOPS (CPY*/SET*/SETGO*) 的 Rd、Rn 为 def+use (地址与长度随操作更新)。
;; WFET/WFIT 的 Rd 是超时值, 为 use。
;; 成对原子 (SWPP、LDCLRP、LDSETP、RCW*P) 的 Rt/Rt2 为 def+use (读出新值、写回旧值)。

(require racket/list
         racket/match
         racket/string)

(provide display-role
         register-field?)

(define (register-field? f)
  (and (string? f) (regexp-match? #rx"^(R|Z|V|P|PN)[a-z][a-z0-9]*$" f)))

(define (field-suffix f)
  (cadr (regexp-match #rx"^(?:PN|R|Z|V|P)([a-z][a-z0-9]*)$" f)))

(define accumulate-mnemonics
  '(mla mls saba uaba sabal sabal2 uabal uabal2
    sadalp uadalp ssra usra srsra ursra sli sri bsl bit bif
    sqrdmlah sqrdmlsh sdot udot usdot sudot bfdot bfmmla smmla ummla usmmla
    fmla fmls fmlal fmlsl fmlal2 fmlsl2 fcmla bfmlalb bfmlalt fmlalb fmlalt
    smlal smlal2 umlal umlal2 smlsl smlsl2 umlsl umlsl2
    sqdmlal sqdmlal2 sqdmlsl sqdmlsl2
    sha1c sha1m sha1p sha1su0 sha1su1 sha256h sha256h2 sha256su0 sha256su1
    sha512h sha512h2 sha512su0 sha512su1
    sm3tt1a sm3tt1b sm3tt2a sm3tt2b sm3partw1 sm3partw2 sm4e
    aese aesd tbx tbxq ins movk bfm bfi bfxil bfc fdot
    xtn2 sqxtn2 uqxtn2 sqxtun2 fcvtn2 fcvtxn2 bfcvtn2
    shrn2 rshrn2 sqshrn2 uqshrn2 sqrshrn2 uqrshrn2 sqshrun2 sqrshrun2
    addhn2 subhn2 raddhn2 rsubhn2
    addhnt raddhnt subhnt rsubhnt shrnt rshrnt sqshrnt sqrshrnt uqshrnt uqrshrnt
    sqshrunt sqrshrunt sqxtnt uqxtnt sqxtunt fcvtnt fcvtxnt bfcvtnt eorbt eortb
    sclamp uclamp fclamp bfclamp
    pacia pacib pacda pacdb paciza pacizb pacdza pacdzb
    autia autib autda autdb autiza autizb autdza autdzb xpaci xpacd
    ldg))

;; 编码名 (或别名的父编码名) 表明只写一部分的: INS (MOV 元素别名)、FMOV 到高半、
;; 单结构加载、LDAP1、ORR/BIC (向量, 立即数)、PMOV 到向量 (到谓词的 pmov_p_zi 写全部)
;; 前缀一族的累加 (FP8/FP16 点积与长乘累加的各变体)
(define accumulate-prefix-rx #rx"^(fmlal|fmlsl|bfmlal|fmlall|fdot|bfdot|fmmla)")

(define (partial-write-encoding? id parent)
  (define e (or parent id))
  (regexp-match? #rx"^(INS_|FMOV_V64I_|LD[1-4]R?_asisdlsop?_[BHSD]|LDAP1_|ORR_asimdimm_|BIC_asimdimm_|pmov_z_pi_)" e))

(define (load-encoding? mnemonic fixed)
  (match (hash-ref fixed "L" #f)
    ["1" #t]
    ["0" #f]
    [_ (regexp-match? #rx"^(ld|swp|cas|mrs|sysl|mrrs|rcw.*swp)" (symbol->string mnemonic))]))

(define (exclusive-store? mnemonic)
  (regexp-match? #rx"^st(l)?x(r|p)[bh]?$|^stl?xp$|^stl?txr$" (symbol->string mnemonic)))

(define (cas? mnemonic)
  (regexp-match? #rx"^casp?(a|al|l)?t?[bh]?$|^rcws?casp?" (symbol->string mnemonic)))

;; MOPS: CPYF?{P,M,E}* / SETG?{P,M,E}* / SETGO{P,M,E}* (SETF8/SETF16 不是)
(define (mops? mnemonic)
  (regexp-match? #rx"^(cpyf?|setg?o?)[pme]" (symbol->string mnemonic)))

(define (pair-atomic? mnemonic)
  (regexp-match? #rx"^(swpp|ldclrp|ldsetp|rcws?(swp|clr|set)p)" (symbol->string mnemonic)))

;; id/parent: 编码名与别名的父编码名; fixed: 字段 -> 位串 (hash)
;; symbols: 编码的汇编符号 (查合并谓词 "/M"); fields: 该 display 的字段
(define (display-role id parent mnemonic fixed symbols fields)
  (define regs (filter register-field? fields))
  (cond
    [(null? regs) #f]
    [else
     (define base
       (for/fold ([acc #f]) ([f (in-list regs)])
         (combine acc (field-role (field-suffix f) mnemonic fixed))))
     (cond
       [(and (eq? base 'def)
             (or (memq mnemonic accumulate-mnemonics)
                 (regexp-match? accumulate-prefix-rx (symbol->string mnemonic))
                 (partial-write-encoding? id parent)
                 (and (member "/M" (filter string? symbols))
                      (regexp-match? #rx"^(Z|P)" (car regs)))))
        'def+use]
       [else base])]))

(define (combine a b)
  (cond [(not a) b] [(not b) a] [(eq? a b) a] [else 'def+use]))

(define (field-role suffix mnemonic fixed)
  (cond
    [(member suffix '("dn" "da" "dm" "dn1" "dn2" "da1" "da2")) 'def+use]
    [(regexp-match? #rx"^d[0-9]*$" suffix)
     (cond [(mops? mnemonic) 'def+use]
           [(memq mnemonic '(wfet wfit)) 'use]
           [else 'def])]
    [(regexp-match? #rx"^t[0-9]*$" suffix)
     (cond
       [(regexp-match? #rx"^(cb|tb|br|blr|ret)" (symbol->string mnemonic)) 'use]
       [(cas? mnemonic) 'use]
       [(pair-atomic? mnemonic) 'def+use]
       [(load-encoding? mnemonic fixed) 'def]
       [else 'use])]
    [(equal? suffix "s")
     (cond
       [(cas? mnemonic) 'def+use]
       [(exclusive-store? mnemonic) 'def]
       [(regexp-match? #rx"^st64bv" (symbol->string mnemonic)) 'def]
       [(regexp-match? #rx"^cpy" (symbol->string mnemonic)) 'def+use]
       [else 'use])]
    [(and (equal? suffix "n") (mops? mnemonic)) 'def+use]
    [else 'use]))
