#!/usr/bin/env racket
#lang racket

;; ============================================================
;; gen-branch-patterns.rkt
;; 生成: semantic/data/branch-patterns.rktd
;; ============================================================
;;
;; 分支指令语义模式 (硬编码，非 MRS 来源)
;;
;; 格式: (mnemonic branch-type target-type is-call? is-return? condition-source)

(require racket/cmdline)

(provide BRANCH_PATTERNS
         generate-branch-patterns
         save-branch-patterns)

;; ============================================================
;; 分支指令模式定义
;; ============================================================

(define BRANCH_PATTERNS
  '(;; 无条件直接跳转
    (b       unconditional direct   #f #f #f)
    (bl      unconditional direct   #t #f #f)

    ;; 无条件间接跳转
    (br      unconditional indirect #f #f #f)
    (blr     unconditional indirect #t #f #f)
    (ret     unconditional indirect #f #t #f)

    ;; 带指针认证的跳转
    (braa    unconditional indirect #f #f #f)
    (brab    unconditional indirect #f #f #f)
    (blraa   unconditional indirect #t #f #f)
    (blrab   unconditional indirect #t #f #f)
    (braaz   unconditional indirect #f #f #f)
    (brabz   unconditional indirect #f #f #f)
    (blraaz  unconditional indirect #t #f #f)
    (blrabz  unconditional indirect #t #f #f)
    (retaa   unconditional indirect #f #t #f)
    (retab   unconditional indirect #f #t #f)

    ;; 带 PC 修饰的指针认证返回 (FEAT_PAuth_LR): 操作数是修饰用的标签或寄存器, 返回地址仍是 x30
    (retaasppc  unconditional indirect #f #t #f)
    (retabsppc  unconditional indirect #f #t #f)
    (retaasppcr unconditional indirect #f #t #f)
    (retabsppcr unconditional indirect #f #t #f)

    ;; 异常返回: 返回到 ELR_ELx, 之后不落到下一条
    (eret    unconditional indirect #f #t #f)
    (eretaa  unconditional indirect #f #t #f)
    (eretab  unconditional indirect #f #t #f)
    ;; 调试状态的返回 (LLVM 记 isReturn/isBarrier; 评审 3 U-9: 原先不在表里, 当普通指令落到下一条)
    (drps    unconditional indirect #f #t #f)

    ;; 条件跳转 - B.cond (suffix 条件码)
    (b.eq    conditional direct #f #f suffix)
    (b.ne    conditional direct #f #f suffix)
    (b.cs    conditional direct #f #f suffix)
    (b.hs    conditional direct #f #f suffix)
    (b.cc    conditional direct #f #f suffix)
    (b.lo    conditional direct #f #f suffix)
    (b.mi    conditional direct #f #f suffix)
    (b.pl    conditional direct #f #f suffix)
    (b.vs    conditional direct #f #f suffix)
    (b.vc    conditional direct #f #f suffix)
    (b.hi    conditional direct #f #f suffix)
    (b.ls    conditional direct #f #f suffix)
    (b.ge    conditional direct #f #f suffix)
    (b.lt    conditional direct #f #f suffix)
    (b.gt    conditional direct #f #f suffix)
    (b.le    conditional direct #f #f suffix)
    (b.al    unconditional direct #f #f suffix)
    (b.nv    unconditional direct #f #f suffix)

    ;; 条件跳转 - BC.cond (FEAT_HBC, 跳转提示, 语义同 B.cond)
    (bc.eq    conditional direct #f #f suffix)
    (bc.ne    conditional direct #f #f suffix)
    (bc.cs    conditional direct #f #f suffix)
    (bc.hs    conditional direct #f #f suffix)
    (bc.cc    conditional direct #f #f suffix)
    (bc.lo    conditional direct #f #f suffix)
    (bc.mi    conditional direct #f #f suffix)
    (bc.pl    conditional direct #f #f suffix)
    (bc.vs    conditional direct #f #f suffix)
    (bc.vc    conditional direct #f #f suffix)
    (bc.hi    conditional direct #f #f suffix)
    (bc.ls    conditional direct #f #f suffix)
    (bc.ge    conditional direct #f #f suffix)
    (bc.lt    conditional direct #f #f suffix)
    (bc.gt    conditional direct #f #f suffix)
    (bc.le    conditional direct #f #f suffix)
    (bc.al   unconditional direct #f #f suffix)
    (bc.nv   unconditional direct #f #f suffix)

    ;; 比较跳转 - CBZ/CBNZ (register 条件)
    (cbz     conditional direct #f #f register)
    (cbnz    conditional direct #f #f register)

    ;; 比较跳转 - CB<cc>/CBB<cc>/CBH<cc> (FEAT_CMPBR, compare: Rt, Rm 或 #imm, label; 第三个
    ;; 操作数是标签)。评审 2 S-7 之后查到: 原先表里没有它们与 BC.cond、PAuth_LR 返回、ERET,
    ;; CFG 把 bc.eq L 当普通指令, 不连到 L 的边, 在 L 用的值被当成死的, 寄存器给了别的值
    (cbeq    conditional direct #f #f compare)
    (cbne    conditional direct #f #f compare)
    (cbgt    conditional direct #f #f compare)
    (cbge    conditional direct #f #f compare)
    (cbhi    conditional direct #f #f compare)
    (cbhs    conditional direct #f #f compare)
    (cblt    conditional direct #f #f compare)
    (cble    conditional direct #f #f compare)
    (cblo    conditional direct #f #f compare)
    (cbls    conditional direct #f #f compare)
    (cbbeq   conditional direct #f #f compare)
    (cbbne   conditional direct #f #f compare)
    (cbbgt   conditional direct #f #f compare)
    (cbbge   conditional direct #f #f compare)
    (cbbhi   conditional direct #f #f compare)
    (cbbhs   conditional direct #f #f compare)
    (cbblt   conditional direct #f #f compare)
    (cbble   conditional direct #f #f compare)
    (cbblo   conditional direct #f #f compare)
    (cbbls   conditional direct #f #f compare)
    (cbheq   conditional direct #f #f compare)
    (cbhne   conditional direct #f #f compare)
    (cbhgt   conditional direct #f #f compare)
    (cbhge   conditional direct #f #f compare)
    (cbhhi   conditional direct #f #f compare)
    (cbhhs   conditional direct #f #f compare)
    (cbhlt   conditional direct #f #f compare)
    (cbhle   conditional direct #f #f compare)
    (cbhlo   conditional direct #f #f compare)
    (cbhls   conditional direct #f #f compare)

    ;; 测试跳转 - TBZ/TBNZ (bit 条件)
    (tbz     conditional direct #f #f bit)
    (tbnz    conditional direct #f #f bit)))

;; ============================================================
;; 生成函数
;; ============================================================

(define (generate-branch-patterns)
  BRANCH_PATTERNS)

;; ============================================================
;; 输出
;; ============================================================

(define (save-branch-patterns patterns output-path)
  (call-with-output-file output-path
    (lambda (out)
      (fprintf out ";; ============================================================\n")
      (fprintf out ";; branch-patterns.rktd - 分支指令语义模式\n")
      (fprintf out ";; ============================================================\n")
      (fprintf out ";;\n")
      (fprintf out ";; 格式: (mnemonic branch-type target-type is-call? is-return? condition-source)\n")
      (fprintf out ";;\n")
      (fprintf out ";; branch-type: unconditional | conditional\n")
      (fprintf out ";; target-type: direct | indirect\n")
      (fprintf out ";; condition-source: #f | suffix | register | bit | compare\n")
      (fprintf out ";;\n")
      (fprintf out ";; 生成命令: racket driver/gen-branch-patterns.rkt\n")
      (fprintf out ";;\n\n")

      ;; 分类输出
      (define categories
        '(("无条件直接跳转" b bl)
          ("无条件间接跳转" br blr ret)
          ("带指针认证的跳转" braa brab blraa blrab braaz brabz blraaz blrabz retaa retab)
          ("带 PC 修饰的指针认证返回 (FEAT_PAuth_LR)" retaasppc retabsppc retaasppcr retabsppcr)
          ("异常返回" eret eretaa eretab drps)
          ("条件跳转 - B.cond" b.eq b.ne b.cs b.hs b.cc b.lo b.mi b.pl b.vs b.vc b.hi b.ls b.ge b.lt b.gt b.le b.al b.nv)
          ("条件跳转 - BC.cond (FEAT_HBC)" bc.eq bc.ne bc.cs bc.hs bc.cc bc.lo bc.mi bc.pl bc.vs bc.vc bc.hi bc.ls bc.ge bc.lt bc.gt bc.le bc.al bc.nv)
          ("比较跳转 - CBZ/CBNZ" cbz cbnz)
          ("比较跳转 - CB<cc>/CBB<cc>/CBH<cc> (FEAT_CMPBR)" cbeq cbne cbgt cbge cbhi cbhs cblt cble cblo cbls cbbeq cbbne cbbgt cbbge cbbhi cbbhs cbblt cbble cbblo cbbls cbheq cbhne cbhgt cbhge cbhhi cbhhs cbhlt cbhle cbhlo cbhls)
          ("测试跳转 - TBZ/TBNZ" tbz tbnz)))

      (for ([cat (in-list categories)])
        (define cat-name (car cat))
        (define cat-mnems (cdr cat))
        (fprintf out ";; ~a\n" cat-name)
        (for ([pat (in-list patterns)]
              #:when (memq (car pat) cat-mnems))
          (fprintf out "~s\n" pat))
        (fprintf out "\n")))
    #:exists 'replace)

  (printf "已保存: ~a (~a 条模式)\n" output-path (length patterns)))

;; ============================================================
;; 主程序
;; ============================================================

(module+ main
  (define output-path
    (make-parameter "semantic/data/branch-patterns.rktd"))

  (command-line
   #:program "gen-branch-patterns"
   #:once-each
   [("-o" "--output") path
    "输出文件路径"
    (output-path path)]
   #:args ()

   (printf "生成分支指令模式...\n")

   (define patterns (generate-branch-patterns))
   (save-branch-patterns patterns (output-path))

   (printf "完成!\n")))
