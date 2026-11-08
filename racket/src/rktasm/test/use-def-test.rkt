#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../parser/component/gnu-parser.rkt"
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
;; semantic/use-def.rkt 单元测试
;; ============================================================

(define (reg kind id) (ast-reg kind id #f #f #f #f no-srcloc))
(define (imm v) (ast-imm v no-srcloc))
(define (lbl name) (ast-label name #f no-srcloc))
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

(define use-def-tests
  (test-suite
   "use-def"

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
      (for ([m '(b bl br blr brb bc ret retaa braaz blrab cbz cbnz tbz tbnz
                 cbble cbhlo cbeq cbhs)])
        (check-true (branch-mnemonic? m) (symbol->string m))))

    (test-case "b 开头的非分支不算分支"
      (for ([m '(bfi bfxil bfc bfm bic bics bsl bif bit bcax bfcvt bfdot brk bti
                 bswap cbx tbx)])
        (check-false (branch-mnemonic? m) (symbol->string m))))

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
