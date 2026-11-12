;; ============================================================
;; branch-patterns.rktd - 分支指令语义模式
;; ============================================================
;;
;; 格式: (mnemonic branch-type target-type is-call? is-return? condition-source)
;;
;; branch-type: unconditional | conditional
;; target-type: direct | indirect
;; condition-source: #f | suffix | register | bit | compare
;;
;; 生成命令: racket driver/gen-branch-patterns.rkt
;;

;; 无条件直接跳转
(b unconditional direct #f #f #f)
(bl unconditional direct #t #f #f)

;; 无条件间接跳转
(br unconditional indirect #f #f #f)
(blr unconditional indirect #t #f #f)
(ret unconditional indirect #f #t #f)

;; 带指针认证的跳转
(braa unconditional indirect #f #f #f)
(brab unconditional indirect #f #f #f)
(blraa unconditional indirect #t #f #f)
(blrab unconditional indirect #t #f #f)
(braaz unconditional indirect #f #f #f)
(brabz unconditional indirect #f #f #f)
(blraaz unconditional indirect #t #f #f)
(blrabz unconditional indirect #t #f #f)
(retaa unconditional indirect #f #t #f)
(retab unconditional indirect #f #t #f)

;; 带 PC 修饰的指针认证返回 (FEAT_PAuth_LR)
(retaasppc unconditional indirect #f #t #f)
(retabsppc unconditional indirect #f #t #f)
(retaasppcr unconditional indirect #f #t #f)
(retabsppcr unconditional indirect #f #t #f)

;; 异常返回
(eret unconditional indirect #f #t #f)
(eretaa unconditional indirect #f #t #f)
(eretab unconditional indirect #f #t #f)
(drps unconditional indirect #f #t #f)

;; 条件跳转 - B.cond
(b.eq conditional direct #f #f suffix)
(b.ne conditional direct #f #f suffix)
(b.cs conditional direct #f #f suffix)
(b.hs conditional direct #f #f suffix)
(b.cc conditional direct #f #f suffix)
(b.lo conditional direct #f #f suffix)
(b.mi conditional direct #f #f suffix)
(b.pl conditional direct #f #f suffix)
(b.vs conditional direct #f #f suffix)
(b.vc conditional direct #f #f suffix)
(b.hi conditional direct #f #f suffix)
(b.ls conditional direct #f #f suffix)
(b.ge conditional direct #f #f suffix)
(b.lt conditional direct #f #f suffix)
(b.gt conditional direct #f #f suffix)
(b.le conditional direct #f #f suffix)
(b.al unconditional direct #f #f suffix)
(b.nv unconditional direct #f #f suffix)

;; 条件跳转 - BC.cond (FEAT_HBC)
(bc.eq conditional direct #f #f suffix)
(bc.ne conditional direct #f #f suffix)
(bc.cs conditional direct #f #f suffix)
(bc.hs conditional direct #f #f suffix)
(bc.cc conditional direct #f #f suffix)
(bc.lo conditional direct #f #f suffix)
(bc.mi conditional direct #f #f suffix)
(bc.pl conditional direct #f #f suffix)
(bc.vs conditional direct #f #f suffix)
(bc.vc conditional direct #f #f suffix)
(bc.hi conditional direct #f #f suffix)
(bc.ls conditional direct #f #f suffix)
(bc.ge conditional direct #f #f suffix)
(bc.lt conditional direct #f #f suffix)
(bc.gt conditional direct #f #f suffix)
(bc.le conditional direct #f #f suffix)
(bc.al unconditional direct #f #f suffix)
(bc.nv unconditional direct #f #f suffix)

;; 比较跳转 - CBZ/CBNZ
(cbz conditional direct #f #f register)
(cbnz conditional direct #f #f register)

;; 比较跳转 - CB<cc>/CBB<cc>/CBH<cc> (FEAT_CMPBR)
(cbeq conditional direct #f #f compare)
(cbne conditional direct #f #f compare)
(cbgt conditional direct #f #f compare)
(cbge conditional direct #f #f compare)
(cbhi conditional direct #f #f compare)
(cbhs conditional direct #f #f compare)
(cblt conditional direct #f #f compare)
(cble conditional direct #f #f compare)
(cblo conditional direct #f #f compare)
(cbls conditional direct #f #f compare)
(cbbeq conditional direct #f #f compare)
(cbbne conditional direct #f #f compare)
(cbbgt conditional direct #f #f compare)
(cbbge conditional direct #f #f compare)
(cbbhi conditional direct #f #f compare)
(cbbhs conditional direct #f #f compare)
(cbblt conditional direct #f #f compare)
(cbble conditional direct #f #f compare)
(cbblo conditional direct #f #f compare)
(cbbls conditional direct #f #f compare)
(cbheq conditional direct #f #f compare)
(cbhne conditional direct #f #f compare)
(cbhgt conditional direct #f #f compare)
(cbhge conditional direct #f #f compare)
(cbhhi conditional direct #f #f compare)
(cbhhs conditional direct #f #f compare)
(cbhlt conditional direct #f #f compare)
(cbhle conditional direct #f #f compare)
(cbhlo conditional direct #f #f compare)
(cbhls conditional direct #f #f compare)

;; 测试跳转 - TBZ/TBNZ
(tbz conditional direct #f #f bit)
(tbnz conditional direct #f #f bit)

