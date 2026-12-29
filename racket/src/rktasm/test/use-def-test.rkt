#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../parser/component/gnu-parser.rkt"
         "../grammar/util/names.rkt"
         "../grammar/util/store.rkt"
         "../semantic/component/use-def.rkt"
         "../system/util/system.rkt"
         "../system/util/config.rkt")

;; 角色来源 (mode) 是 use-def 组件的节配置: 每种来源一个系统, 只换 use-def 组件
(define use-def-systems
  (for/hash ([mode '(mrs legacy compare)])
    (define section (system-config-semantic-use-def default-config))
    (values mode
            (system-replace (current-system) 'semantic-use-def
                            (make-semantic-use-def-implementation
                             (struct-copy semantic-use-def-config section [mode mode]))))))
(define (call-with-use-def mode thunk)
  (call-with-system (hash-ref use-def-systems mode) thunk))

;; ============================================================
;; semantic/component/use-def.rkt 单元测试
;; ============================================================

(require racket/runtime-path)
(define-runtime-path branch-patterns-path "../semantic/data/branch-patterns.rktd")

(define (reg kind id) (ast-reg kind id #f #f #f #f no-srcloc))
(define (imm v) (ast-imm v no-srcloc))
(define (lbl name) (ast-label name #f 0 no-srcloc))
(define (make-ins mnem . operands)
  (ast-ins mnem #f operands no-srcloc))

(define (roles ins)
  (map operand-ref-role (use-def-result-operands (extract-use-def ins))))

(define gnu-state
  (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" "t" 1 (make-gnu-state))]) s))
(define (line->ins text)
  (define-values (nodes _s) (parse-gnu-line/state text "t" 2 gnu-state))
  (findf ast-ins? nodes))
(define (line-roles text [mode 'mrs])
  (call-with-use-def mode (lambda () (roles (line->ins text)))))
(define (reg-names refs) (map (lambda (r) (format "~a~a" (reg-ref-kind r) (reg-ref-id r))) refs))

;; 目的寄存器只写一部分、或也是源的指令 (ARM ARM; MRS 的字段名是 Rd/Zd/Rt):
;; (文本 角色 legacy 也查?)
(define read-modify-write-cases
  '(("sabal v0.2d, v1.2s, v2.2s" (def+use use use) #t)
    ("sabal2 v0.2d, v1.4s, v2.4s" (def+use use use) #f)
    ("uabal v0.8h, v1.8b, v2.8b" (def+use use use) #f)
    ("uabal2 v0.8h, v1.16b, v2.16b" (def+use use use) #f)
    ("pacia x0, x1" (def+use use) #t) ("pacib x0, sp" (def+use use) #t)
    ("pacda x0, x1" (def+use use) #t) ("pacdzb x0" (def+use) #t)
    ("autia x0, x1" (def+use use) #t) ("autdza x0" (def+use) #t)
    ("xpaci x0" (def+use) #t) ("xpacd x0" (def+use) #t)
    ("pacga x0, x1, x2" (def use use) #f)
    ("ldg x0, [x1, #16]" (def+use use) #t)
    ("eorbt z0.b, z1.b, z2.b" (def+use use use) #t) ("eortb z0.s, z1.s, z2.s" (def+use use use) #t)
    ("addhnt z0.b, z1.h, z2.h" (def+use use use) #t) ("rsubhnt z0.b, z1.h, z2.h" (def+use use use) #t)
    ("shrnt z0.b, z1.h, #3" (def+use use use) #t) ("uqrshrnt z0.b, z1.h, #2" (def+use use use) #t)
    ("sqrshrunt z0.b, z1.h, #2" (def+use use use) #t)
    ("sqxtnt z0.b, z1.h" (def+use use) #t) ("uqxtnt z0.b, z1.h" (def+use use) #t)
    ("sqxtunt z0.b, z1.h" (def+use use) #t)
    ("addhnb z0.b, z1.h, z2.h" (def use use) #f)   ; bottom: 奇数元素置 0, 只写
    ("sclamp z0.b, z1.b, z2.b" (def+use use use) #f) ("tbxq z0.b, z1.b, z2.b" (def+use use use) #f)
    ("orr v0.4s, #1" (def+use use) #f) ("movi v0.4s, #1" (def use) #f)
    ("ldap1 {v0.d}[1], [x0]" (def+use use) #f)
    ("pmov z0[1], p0.h" (def+use use) #f) ("pmov p0.h, z0[1]" (def use) #f)
    ;; 状态寄存器为写
    ("st64bv x5, x8, [x1]" (def use use) #t) ("st64bv0 x5, x8, [x1]" (def use use) #t)
    ("stltxr w0, x1, [x2]" (def use use) #f)
    ;; WFET/WFIT 的 Xt 是超时值
    ("wfet x0" (use) #f)
    ;; MOPS SETGO*: 地址与长度随操作更新
    ("setgop [x0]!, x1!" (def+use def+use) #f)))

;; 一行 GNU 汇编 -> (defs uses), 各为排好序的 "x1" "z3" "p2" 表 (去重)
(define (line-defs+uses line)
  (define-values (nodes _s) (parse-gnu-line/state line "t" 2 gnu-state))
  (define ud (extract-use-def (architectural-names (current-grammar) (findf ast-ins? nodes))))
  (define (fmt rs)
    (sort (remove-duplicates
           (for/list ([r (in-list rs)])
             (format "~a~a" (if (memq (reg-ref-kind r) '(x w)) "x" (reg-ref-kind r)) (reg-ref-id r))))
          string<?))
  (list (fmt (use-def-flat-defs ud)) (fmt (use-def-flat-uses ud))))

(define use-def-tests
  (test-suite
   "use-def"

   ;; 期望值与 LLVM 21 的 tied 约束/隐式 Defs-Uses 对照过 (docs/mrs-grammar-validator.md §10)
   (test-suite
    "按编码的角色: 读改写、内存操作数、隐式寄存器"

    ;; 原 semantic/component/use-def.rkt 里只打印的 module+ test (评审 1 R4-1)
    (test-case "基本形式"
      (for ([c (list '("add x0, x1, x2" ("x0") ("x1" "x2"))
                     '("sub w0, w1, w2" ("x0") ("x1" "x2"))
                     '("cmp x0, x1" () ("x0" "x1"))
                     '("ldr x0, [x1]" ("x0") ("x1"))
                     '("ldr x0, [x1, x2]" ("x0") ("x1" "x2"))
                     '("ldr x0, [x1, #16]!" ("x0" "x1") ("x1"))
                     '("str x0, [x1, #16]" () ("x0" "x1"))
                     '("ldp x0, x1, [x2, #16]" ("x0" "x1") ("x2")))])
        (check-equal? (line-defs+uses (car c)) (cdr c) (car c))))

    (test-case "目的寄存器也被读"
      (for ([c (list
                '("sabal v0.2d, v1.2s, v2.2s" ("v0") ("v0" "v1" "v2"))
                '("uabal2 v0.2d, v1.4s, v2.4s" ("v0") ("v0" "v1" "v2"))
                '("suqadd v0.4s, v1.4s" ("v0") ("v0" "v1"))
                '("orr v0.4s, #1" ("v0") ("v0"))
                '("bic v0.8h, #1, lsl #8" ("v0") ("v0"))
                '("addhnt z0.b, z1.h, z2.h" ("z0") ("z0" "z1" "z2"))
                '("sqxtnt z0.b, z1.h" ("z0") ("z0" "z1"))
                '("fcvtnt z0.h, p0/m, z1.s" ("z0") ("p0" "z0" "z1"))
                '("eorbt z0.d, z1.d, z2.d" ("z0") ("z0" "z1" "z2"))
                '("tbxq z0.d, z1.d, z2.d" ("z0") ("z0" "z1" "z2"))
                '("sclamp z0.s, z1.s, z2.s" ("z0") ("z0" "z1" "z2"))
                '("pmov z1, p1.b" ("z1") ("p1" "z1"))
                '("ldap1 {v0.d}[1], [x1]" ("v0") ("v0" "x1"))
                '("pacia x0, x1" ("x0") ("x0" "x1"))
                '("xpaci x0" ("x0") ("x0"))
                '("ldg x0, [x1]" ("x0") ("x0" "x1")))])
        (check-equal? (line-defs+uses (car c)) (cdr c) (car c))))

    (test-case "状态、旧值与只读的 Rd"
      (for ([c (list
                '("stltxr w0, x1, [x2]" ("x0") ("x1" "x2"))
                '("rcwclr x0, x1, [x2]" ("x1") ("x0" "x2"))
                '("st64bv x0, x2, [x1]" ("x0") ("x1" "x2" "x3" "x4" "x5" "x6" "x7" "x8" "x9"))
                '("ld64b x2, [x1]" ("x2" "x3" "x4" "x5" "x6" "x7" "x8" "x9") ("x1"))
                '("wfet x3" () ("x3"))
                ;; 评审 3 U-6: MOVT Xt, ZT0[offs] 写 Xt (原先记成读); 反方向读 Xt
                '("movt x3, zt0[0]" ("x3") ())
                '("movt zt0[8], x3" () ("x3")))])
        (check-equal? (line-defs+uses (car c)) (cdr c) (car c))))

    ;; 评审 3 U-8: 写明 lsl #0 的 SME 字节访存原先匹配不到编码, 后备把切片下标 w12 记成写
    (test-case "写明量为 0 的移位与省略同角色"
      (for ([c (list '("ld1b {za0h.b[w12, 0]}, p0/z, [x0, x1, lsl #0]" "ld1b {za0h.b[w12, 0]}, p0/z, [x0, x1]")
                     '("st1b {z0.b}, p0, [x0, x1, lsl #0]" "st1b {z0.b}, p0, [x0, x1]")
                     '("ld1b {z0.d}, p0/z, [x0, z1.d, uxtw #0]" "ld1b {z0.d}, p0/z, [x0, z1.d, uxtw]"))])
        (check-equal? (line-defs+uses (car c)) (line-defs+uses (cadr c)) (car c)))
      (check-false (member "x12" (car (line-defs+uses "ld1b {za0h.b[w12, 0]}, p0/z, [x0, x1, lsl #0]")))))

    (test-case "内存操作数: 向量基址/变址, 写回只改基址"
      (for ([c (list
                '("ld1d {z0.d}, p0/z, [z1.d, #8]" ("z0") ("p0" "z1"))
                '("st1d {z0.d}, p0, [x1, z2.d, lsl #3]" () ("p0" "x1" "z0" "z2"))
                '("ldnt1d {z0.d}, p0/z, [z1.d, x2]" ("z0") ("p0" "x2" "z1"))
                '("ldr x0, [x1], #8" ("x0" "x1") ("x1"))
                '("ld1 {v0.16b}, [x0], x1" ("v0" "x0") ("x0" "x1")))])
        (check-equal? (line-defs+uses (car c)) (cdr c) (car c))))

    (test-case "隐式寄存器"
      (for ([c (list
                '("paciasp" ("x30") ("x30" "xsp"))
                '("autibz" ("x30") ("x30"))
                '("xpaclri" ("x30") ("x30"))
                '("pacia1716" ("x17") ("x16" "x17"))
                '("chkfeat x16" ("x16") ("x16"))
                '("bl f" ("x30") ())
                '("blraa x1, x2" ("x30") ("x1" "x2"))
                '("ret" () ("x30"))
                '("ret x5" () ("x5"))
                '("retaa" () ("x30" "xsp")))])
        (check-equal? (line-defs+uses (car c)) (cdr c) (car c)))))

   (test-suite
    "目的寄存器读改写与状态寄存器 (按编码; 评审点名的也查 legacy)"
    (for ([c (in-list read-modify-write-cases)])
      (match-define (list text expected legacy?) c)
      (test-case text
        (check-equal? (line-roles text) expected text)
        (when legacy? (check-equal? (line-roles text 'legacy) expected (format "legacy: ~a" text))))))

   (test-case "LD64B/ST64B*: Xt..Xt+7 八个寄存器"
     (for ([mode '(mrs legacy)])
       (call-with-use-def mode (lambda ()
         (define (ud t) (extract-use-def (line->ins t)))
         (check-equal? (reg-names (use-def-flat-defs (ud "ld64b x0, [x1]")))
                       '("x0" "x1" "x2" "x3" "x4" "x5" "x6" "x7"))
         (check-equal? (reg-names (use-def-flat-uses (ud "st64b x2, [x1]")))
                       '("x2" "x3" "x4" "x5" "x6" "x7" "x8" "x9" "x1"))
         (check-equal? (reg-names (use-def-flat-defs (ud "st64bv x5, x8, [x1]"))) '("x5"))
         (check-equal? (reg-names (use-def-flat-uses (ud "st64bv0 x5, x8, [x1]")))
                       '("x8" "x9" "x10" "x11" "x12" "x13" "x14" "x15" "x1"))))))

   (test-suite
    "fallback 的分支判定"

    (test-case "分支助记符精确匹配"
      (for ([m '(b bl br blr bc ret retaa braaz blrab cbz cbnz tbz tbnz
                 cbble cbhlo cbeq cbhs retaasppc retabsppcr eret eretaa drps)])
        (check-true (branch-mnemonic? m) (symbol->string m))))

    ;; 评审 3 S-7(e): brb (BRB IALL/INJ, 分支记录缓冲的维护) 原先算分支
    (test-case "b 开头的非分支不算分支"
      (for ([m '(bfi bfxil bfc bfm bic bics bsl bif bit bcax bfcvt bfdot brk bti
                 bswap cbx tbx brb)])
        (check-false (branch-mnemonic? m) (symbol->string m))))

    ;; 正则与分支表 (semantic/data/branch-patterns.rktd) 一致: 表里每个助记符 (去掉 .cond) 都算分支
    (test-case "分支助记符与分支表一致"
      (define table
        (with-input-from-file branch-patterns-path
          (lambda () (for/list ([d (in-port read)] #:when (pair? d)) (car d)))))
      (check-true (> (length table) 80))
      (for ([m (in-list table)])
        (define base (string->symbol (car (string-split (symbol->string m) "."))))
        (check-true (branch-mnemonic? base) (symbol->string m))))

    (test-case "无数据库条目的 CB<cc> 操作数全为 use"
      (check-equal? (roles (make-ins 'cbble (reg 'w 'a) (reg 'w 'b) (lbl "L")))
                    '(use use use))))

   (test-suite
    "movk"

    (test-case "Rd 读改写 (只替换一个 16 位段)"
      (check-equal? (roles (make-ins 'movk (reg 'x 'r) (imm #x5678)
                                     (ast-shift 'lsl #f no-srcloc) (imm 16)))
                    '(def+use use use use))
      (check-equal? (roles (make-ins 'movk (reg 'w 'r) (imm 1)))
                    '(def+use use)))

    (test-case "movz/movn 的 Rd 仍只写"
      (check-equal? (roles (make-ins 'movz (reg 'x 'r) (imm 1))) '(def use))
      (check-equal? (roles (make-ins 'movn (reg 'x 'r) (imm 1))) '(def use))))

   (test-suite
    "寄存器移位"

    (test-case "lsl/lsr/asr Rd, Rn, Rm: Rd 只写"
      (for ([m '(lsl lsr asr)] [k '(x w x)])
        (check-equal? (roles (make-ins m (reg k 'd) (reg k 'a) (reg k 'b)))
                      '(def use use)
                      (symbol->string m))))

    (test-case "SVE 谓词形式仍按数据库 (Zdn 读改写)"
      (define zdn (ast-reg 'z 0 #f #f 'd #f no-srcloc))
      (define pg (ast-reg 'p 0 #f #f #f 'm no-srcloc))
      (define zm (ast-reg 'z 1 #f #f 'd #f no-srcloc))
      (check-equal? (car (roles (make-ins 'lsl zdn pg zdn zm))) 'def+use)))))

(module+ main
  (void (run-tests use-def-tests)))

(module+ test
  (void (run-tests use-def-tests)))
