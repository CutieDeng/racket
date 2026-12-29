#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 寄存器类 × 情形 (评审 1 D 组)
;; ============================================================
;; 评审 1 的缺陷多是某一类寄存器在某一种情形下没走通 (谓词溢出成 str x16、z 溢出按 q、
;; .save pn8 存 x8、CASP 两对同号、MUL .H 的 Vm 超出 V15 ...)。这里每个类 (GPR、
;; SIMD/FP、SVE z、谓词) 都过一遍: 寄存器压力下的溢出、编号受约束的组 (成对、连续、
;; 对齐)、.save/.restore。判据: clang 收下输出 (clang 拒不连续的列表、未对齐的 SME2
;; 组、p16 以上、x 寄存器存谓词 ...), 加上按输出文本查的结构判据 —— 评审 2 S-4: clang 收
;; casp x4, x5, x4, x5 与 str q16, [x29, #-16], 只看 clang 时 z 按 q 溢出 (fbec410b21) 与
;; CASP 两对同号都照过, 判据从未起作用。GPR/FPR 溢出另有本机运行的对照
;; (test/regalloc-spill-native-test.rkt)。

(require "support/clang.rkt")   ; clang-accepts? (评审 2 S-6/S-14)
(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file)

(require (only-in "../assembler/component/assemble.rkt" assemble))   ; in-process 汇编
(define-runtime-path rktasm-root "..")

(define (assemble-gnu src)
  (define dir (make-temporary-file "asmp-class-matrix-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define in-path (build-path dir "in.asm"))
      (define out-path (build-path dir "out.S"))
      (call-with-output-file in-path #:exists 'truncate/replace (lambda (o) (display src o)))
      (define code
        (parameterize ([current-directory rktasm-root]
                       [current-error-port (open-output-nowhere)])
          (assemble (path->string in-path) #:input-syntax 'gnu #:default-abi 'aapcs64
                    #:output (path->string out-path))))
      (unless (zero? code) (error 'assemble-gnu "汇编失败"))
      (file->string out-path))
    (lambda () (delete-directory/files dir))))


(define (lines . ls) (string-append (string-join ls "\n") "\n"))

(define (function name . body)
  (string-append (format ".asmp.function ~a export\n~a:\n  .save all\n  mov fp, sp\n" name name)
                 (apply lines body)
                 "  .restore all\n  ret\n.asmp.end_function\n"))

;; n 个值同时存活 (写 n 个, 再全部读回), 逼出溢出
(define (pressure n load use)
  (append (for/list ([i n]) (load i))
          (for/list ([i n]) (use i))))

;; 溢出槽的存取用该类自己的指令: 出现的、不能出现的。定长槽按 x29 寻址; 函数里有 z、谓词时
;; 槽的地址先算进一个 GPR (帧顶布局, docs/frame-ir-design.md 4.2), 可伸缩槽按 [xT, #n, mul vl]
(define (spill-insns asm)
  (for/list ([m (in-list (regexp-match* #px"(?mi:^\\s+(str|ldr) (\\w+), \\[(?:x29, #-?\\d+|x\\d+, #-?\\d+, mul vl)\\])" asm
                                        #:match-select values))])
    (list (cadr m) (string-ref (caddr m) 0) (car m))))

(define spill-kinds
  (hash "GPR" #\x "SIMD/FP" #\q "SVE z" #\z "谓词" #\p))

(define spill-cases
  (list
   (list "GPR" (apply function "gs"
                      (append (pressure 40 (lambda (i) (format "  ldr x.v~a, [x0, #~a]" i (* 8 i))) (lambda (i) (format "  add x1, x1, x.v~a" i)))
                              (list "  str x1, [x0]"))))
   (list "SIMD/FP" (apply function "fs"
                          (append (pressure 40 (lambda (i) (format "  ldr q.v~a, [x0, #~a]" i (* 16 i))) (lambda (i) (format "  eor v1.16b, v1.16b, v.v~a.16b" i)))
                                  (list "  str q1, [x0]"))))
   (list "SVE z" (apply function "zs"
                        (append (list "  ptrue p0.d")
                                (pressure 40 (lambda (i) (format "  ld1d {z.v~a.d}, p0/z, [x0, #~a, mul vl]" i (modulo i 8))) (lambda (i) (format "  add z1.d, z1.d, z.v~a.d" i)))
                                (list "  st1d {z1.d}, p0, [x1]"))))
   (list "谓词" (apply function "ps"
                       (append (for/list ([i 20]) (format "  whilelo p.q~a.s, xzr, x~a" i (modulo i 8)))
                               (list "  ptrue p.acc.s")
                               (for/list ([i 20]) (format "  and p.acc.b, p.acc/z, p.acc.b, p.q~a.b" i))
                               (list "  mov z0.s, #0" "  mov z0.s, p.acc/m, #1" "  ptrue p0.s" "  st1w {z0.s}, p0, [x0]"))))))

;; 编号受约束的组, 加上一些同时存活的值, 让分配器没有现成的空位
(define group-cases
  (list
   (list "GPR: CASP 偶数起的一对" (apply function "gg"
                                        (append (pressure 12 (lambda (i) (format "  ldr x.v~a, [x2, #~a]" i (* 8 i))) (lambda (i) (format "  add x9, x9, x.v~a" i)))
                                                (list "  mov x.a, #1" "  mov x.b, #2" "  mov x.c, #3" "  mov x.d, #4"
                                                      "  casp x.a, x.b, x.c, x.d, [x0]"
                                                      "  add x9, x9, x.c" "  add x9, x9, x.d" "  str x9, [x1]"))))
   (list "SIMD/FP: LD1 连续列表、MUL .H 的 Vm 在 V0-V15"
         (apply function "fg"
                (append (pressure 20 (lambda (i) (format "  ldr q.v~a, [x2, #~a]" i (* 16 i))) (lambda (i) (format "  eor v9.16b, v9.16b, v.v~a.16b" i)))
                        (list "  ld1 {v.a.4s, v.b.4s, v.c.4s}, [x0]"
                              "  mul v.m.8h, v.a.8h, v.b.h[3]"
                              "  add v9.4s, v9.4s, v.c.4s" "  add v9.8h, v9.8h, v.m.8h" "  str q9, [x1]"))))
   (list "SVE z: SME2 两个、四个一组对齐"
         (apply function "zg"
                (append (list "  ptrue pn8.b")
                        (list "  ld1b {z.a.b, z.b.b}, pn8/z, [x0]"
                              "  ld1b {z.c.b, z.d.b, z.e.b, z.f.b}, pn8/z, [x1]"
                              "  add z1.b, z.a.b, z.b.b" "  add z1.b, z1.b, z.c.b" "  add z1.b, z1.b, z.f.b"
                              "  ptrue p0.b" "  st1b {z1.b}, p0, [x2]"))))
   (list "谓词: WHILELO 一对连续"
         (apply function "pg"
                (list "  whilelo {p.a.s, p.b.s}, x0, x1"
                      "  mov z0.s, #0" "  mov z0.s, p.a/m, #1" "  mov z0.s, p.b/m, #2"
                      "  ptrue p0.s" "  st1w {z0.s}, p0, [x2]")))))

;; 组的编号 (clang 不查的那部分)
(define (reg-nums pat asm)
  (define m (regexp-match pat asm))
  (and m (map string->number (cdr m))))

(define (group-structure-check name asm)
  (cond
    [(regexp-match? #rx"^GPR" name)
     ;; CASP <Xs>, <X(s+1)>, <Xt>, <X(t+1)>: 两对各自偶数起、相邻, 两对不同
     (define ns (reg-nums #px"casp x(\\d+), x(\\d+), x(\\d+), x(\\d+)," asm))
     (check-not-false ns asm)
     (match-define (list s s1 t t1) ns)
     (check-true (and (even? s) (= s1 (add1 s)) (even? t) (= t1 (add1 t))) (format "~a: ~a" name ns))
     (check-false (= s t) (format "~a: 两对同号 ~a" name ns))]
    [(regexp-match? #rx"^SIMD" name)
     (define l (reg-nums #px"ld1 \\{ ?v(\\d+)\\.4s, v(\\d+)\\.4s, v(\\d+)\\.4s ?\\}" asm))
     (check-not-false l asm)
     (check-equal? l (list (car l) (modulo (+ 1 (car l)) 32) (modulo (+ 2 (car l)) 32)) name)
     (define m (reg-nums #px"mul v\\d+\\.8h, v\\d+\\.8h, v(\\d+)\\.h\\[3\\]" asm))
     (check-true (and m (<= (car m) 15)) (format "~a: MUL .H 的 Vm ~a" name m))]
    [(regexp-match? #rx"^SVE" name)
     (define two (reg-nums #px"ld1b \\{ ?z(\\d+)\\.b, z(\\d+)\\.b ?\\}" asm))
     (define four (reg-nums #px"ld1b \\{ ?z(\\d+)\\.b, z(\\d+)\\.b, z(\\d+)\\.b, z(\\d+)\\.b ?\\}" asm))
     (check-true (and two (even? (car two)) (= (cadr two) (add1 (car two)))) (format "~a: ~a" name two))
     (check-true (and four (zero? (modulo (car four) 4))
                      (equal? four (for/list ([i 4]) (+ (car four) i))))
                 (format "~a: ~a" name four))]
    [else
     (define w (reg-nums #px"whilelo \\{ ?p(\\d+)\\.s, p(\\d+)\\.s ?\\}" asm))
     (check-true (and w (= (cadr w) (add1 (car w))) (< (cadr w) 16)) (format "~a: ~a" name w))]))

(define save-cases
  (list
   (list ".save 各类各一个" ".save x19, d8, z8, p8" ".restore x19, d8, z8, p8"
         '("str x19," "str q8," "str z8," "str p8,") '("ldr x19," "ldr q8," "ldr z8," "ldr p8,"))
   ;; 函数体还写了 x19、d8、z8、p8: 显式列表要覆盖 (评审 2 U-4)
   (list ".save pn8 即 p8" ".save x19, d8, z8, p8, pn9" ".restore x19, d8, z8, p8, pn9" '("str p9,") '("ldr p9,"))))

(define (save-function save restore)
  (lines ".asmp.function sv export" "sv:" (string-append "  " save)
         "  mov x19, #1" "  fmov d8, #1.0" "  mov z8.d, #2" "  ptrue p8.b" "  ptrue p9.s"
         (string-append "  " restore) "  ret" ".asmp.end_function"))

(define matrix-tests
  (test-suite
   "寄存器类 × 情形"

   (test-case "溢出"
     (for ([c (in-list spill-cases)])
       (match-define (list name src) c)
       (define asm (assemble-gnu src))
       (check-true (clang-accepts? asm) name)
       ;; 有溢出, 且全部用该类的寄存器存取 (z 用 str z ..., mul vl; 谓词用 str p)
       (define insns (spill-insns asm))
       (define kind (hash-ref spill-kinds name))
       (check-true (for/or ([i (in-list insns)]) (eqv? (cadr i) kind)) (format "~a: 没有 ~a 溢出\n~a" name kind asm))
       ;; 用户的保存与调用者保存外, 不能出现别的类 (z 按 q 溢出、谓词经 x16)
       (for ([i (in-list insns)] #:unless (memv (cadr i) (list kind #\x)))
         (fail (format "~a: 溢出用了 ~a" name (caddr i))))
       (when (memv kind '(#\z #\p))
         (for ([i (in-list insns)] #:when (eqv? (cadr i) kind))
           (check-true (regexp-match? #rx"(?i:mul vl)" (caddr i)) (format "~a: ~a 不按 VL 寻址" name (caddr i))))
         ;; 可伸缩溢出区按 VL 预留、还回 (评审 2 S-15: 原先 regalloc-roles-e2e-test 另有同形状的
         ;; 两个用例查这些, 这里没查)
         (check-true (regexp-match? #px"(?m:^\\s+addvl sp, sp, #-[0-9]+$)" asm) (format "~a: 没有 addvl 预留" name))
         (check-true (regexp-match? #px"(?m:^\\s+addvl sp, sp, #[0-9]+$)" asm) (format "~a: 没有 addvl 还回" name)))
       (when (eqv? kind #\p)
         (check-false (regexp-match? #px"\\bp(1[6-9]|[2-9][0-9])\\b" asm) (format "~a: 谓词编号超出 p15" name)))))

   (test-case "编号受约束的组"
     (for ([c (in-list group-cases)])
       (match-define (list name src) c)
       (define asm (assemble-gnu src))
       (check-true (clang-accepts? asm) name)
       (group-structure-check name asm)))

   (test-case ".save/.restore"
     (for ([c (in-list save-cases)])
       (match-define (list name save restore stores loads) c)
       (define asm (assemble-gnu (save-function save restore)))
       (for ([s (in-list (append stores loads))])
         (check-true (string-contains? (string-downcase asm) s) (format "~a: ~a" name s)))
       (check-false (regexp-match? #px"(?m:^\\s+str x[89],)" asm) name)
       (check-true (clang-accepts? asm) name)))))

(module+ test
  (void (run-tests matrix-tests)))
