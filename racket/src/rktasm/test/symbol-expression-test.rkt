#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 符号表达式: sym±N、"带引号的名字"、ELF 重定位修饰、.±N、数字局部标号
;; ============================================================
;; 依赖链接器的 (外部/数据符号的加数、重定位修饰) 原样输出; 依赖本函数布局的 (.±N、本函数
;; 标号±N、1f/1b) 在前端改写成标号 (parser/util/local-refs.rkt), 之后的分配、调度、块重排
;; 按标号处理。判据: clang (ELF 与 Mach-O) 收下输出; 本机运行 .+8 两端之间插了溢出代码的程序。

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file
         "../parser/util/ast.rkt"
         "../parser/component/frontend.rkt"
         "../grammar/util/normalize.rkt"
         "../grammar/util/validate.rkt"
         "../grammar/component/store.rkt")

(require (only-in "../driver/as.rkt" assemble))   ; in-process 汇编
(define-runtime-path rktasm-root "..")

;; 汇编; 成功返回输出文本, 失败返回 (list 'error 报错文本)
(define (assemble-text src #:apple? [apple? #f])
  (define dir (make-temporary-file "asmp-symexpr-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define in (build-path dir "in.asm"))
      (define out (build-path dir "out.s"))
      (call-with-output-file in (lambda (o) (display src o)))
      (define err (open-output-string))
      (define code
        (parameterize ([current-directory rktasm-root] [current-error-port err] [current-output-port err])
          (with-handlers ([exn:fail? (lambda (e) (display (exn-message e) err) 1)])
            (assemble (path->string in) #:input-syntax 'gnu #:asm-syntax (if apple? 'apple 'gnu)
                      #:output (path->string out)))))
      (if (zero? code) (file->string out) (list 'error (get-output-string err))))
    (lambda () (delete-directory/files dir))))

(define (lines asm)
  (for/list ([l (in-list (string-split asm "\n"))]
             #:when (regexp-match? #px"^\\s+[a-z]" l))
    (string-trim l)))

(define clang (find-executable-path "clang"))

(define (clang-accepts? asm #:apple? [apple? #f])
  (or (not clang)
      (let ([dir (make-temporary-file "asmp-symexpr-~a" 'directory)])
        (dynamic-wind
          void
          (lambda ()
            (define f (build-path dir "t.s"))
            (call-with-output-file f (lambda (o) (display asm o)))
            (parameterize ([current-error-port (open-output-nowhere)])
              (system* clang "-c" (if apple? "--target=arm64-apple-macos11" "--target=aarch64-linux-gnu")
                       (path->string f) "-o" (path->string (build-path dir "t.o")))))
          (lambda () (delete-directory/files dir))))))

(define (function . body)
  (string-append ".extern ext\n.asmp.function f export\n" (string-join body "\n") "\n  ret\n.asmp.end_function\n"))

(define (error-text src)
  (define r (parse-string src #:syntax 'gnu #:validate? #t))
  (string-join (for/list ([x (in-list (parse-results-items r))] #:when (parse-result-parse-error x))
                 (parse-error-message (parse-result-parse-error x)))
               "\n"))

(define (validates? line)
  (eq? (car (validate-text (current-grammar) (instruction-text line))) 'ok))

(define symbol-expression-tests
  (test-suite
   "符号表达式"

   (test-case "外部与数据符号的加数原样输出 (GNU 与 Apple)"
     (define src (string-append ".extern ext\n.section .rodata\ntbl:\n  .byte 1, 2, 3, 4\n  .quad tbl+2\n.text\n"
                                ".asmp.function f export\n  adrp x3, tbl+4\n  add x3, x3, #:lo12:tbl+4\n"
                                "  ldr x4, [x3, #:lo12:tbl-8]\n  bl ext+8\n  ret\n.asmp.end_function\n"))
     (define gnu (assemble-text src))
     (check-not-false (member "adrp x3, tbl+4" (lines gnu)))
     (check-not-false (member "add x3, x3, :lo12:tbl+4" (lines gnu)))
     (check-not-false (member "ldr x4, [x3, :lo12:tbl-8]" (lines gnu)))
     (check-not-false (member "bl ext+8" (lines gnu)))
     (check-true (clang-accepts? gnu))
     (define apple (assemble-text src #:apple? #t))
     (check-not-false (member "adrp x3, _tbl@PAGE+4" (lines apple)))
     (check-not-false (member "add x3, x3, _tbl@PAGEOFF+4" (lines apple)))
     (check-not-false (member "bl _ext+8" (lines apple)))
     (check-true (clang-accepts? apple #:apple? #t)))

   (test-case "GNU 输入的 adrp x0, sym 是页重定位: Apple 输出写 @PAGE (原先没有, clang 拒)"
     (define apple (assemble-text (function "  adrp x0, ext" "  add x0, x0, #:lo12:ext") #:apple? #t))
     (check-not-false (member "adrp x0, _ext@PAGE" (lines apple)))
     (check-true (clang-accepts? apple #:apple? #t)))

   (test-case "Apple 写法的重定位输入 (C 组之后被校验拒)"
     (define gnu (assemble-text (function "  adrp x0, ext@PAGE" "  add x0, x0, ext@PAGEOFF+8"
                                          "  adrp x1, ext@GOTPAGE" "  ldr x1, [x1, ext@GOTPAGEOFF]")))
     (check-equal? (filter (lambda (l) (regexp-match? #rx"ext" l)) (lines gnu))
                   '("adrp x0, ext" "add x0, x0, :lo12:ext+8" "adrp x1, :got:ext" "ldr x1, [x1, :got_lo12:ext]")))

   (test-case "带引号的名字"
     (define src ".extern \"foo bar\"\n.asmp.function f export\n  bl \"foo bar\"\n  adrp x0, \"foo bar\"+8\n  ret\n.asmp.end_function\n")
     (check-not-false (member "bl \"foo bar\"" (lines (assemble-text src))))
     (define apple (assemble-text src #:apple? #t))
     (check-not-false (member "adrp x0, \"_foo bar\"@PAGE+8" (lines apple)))
     (check-true (clang-accepts? apple #:apple? #t)))

   (test-case "只有 ELF 有的重定位修饰: GNU 输出, Apple 报错"
     (define src (string-append ".extern sym, tv\n.asmp.function f export\n"
                                "  movz x0, #:abs_g1:sym+16\n  movk x0, #:abs_g0_nc:sym+16\n"
                                "  add x1, x1, #:tprel_hi12:tv, lsl #12\n  add x1, x1, #:tprel_lo12_nc:tv\n"
                                "  ldr x2, [x1, #:tprel_lo12:tv]\n  ret\n.asmp.end_function\n"))
     (define gnu (assemble-text src))
     (check-not-false (member "movz x0, :abs_g1:sym+16" (lines gnu)))
     ;; 后面跟移位时写 # (不写 clang 拒)
     (check-not-false (member "add x1, x1, #:tprel_hi12:tv, LSL #12" (lines gnu)))
     (check-true (clang-accepts? gnu))
     (check-match (assemble-text src #:apple? #t) (list 'error (regexp #rx"Mach-O 没有 :abs_g1:"))))

   (test-case "重定位修饰的位置 (clang 与 GNU as 对拍定的表)"
     (for ([l (list "adrp x0, :got:sym" "ldr x0, :got:sym" "ldr x0, [x0, #:got_lo12:sym]"
                    "movz x0, #:abs_g0_s:sym" "movk w0, #:abs_g1_nc:sym" "movz x0, #:abs_g3:sym"
                    "add x0, x0, #:tprel_hi12:sym, lsl #12" "ldr x0, [x0, #:tprel_lo12:sym]"
                    "adrp x0, :tlsdesc:sym" "add x0, x0, #:tlsdesc_lo12:sym" "add x0, x0, #:lo12:sym + 8")])
       (check-true (validates? l) l))
     (for ([l (list "b :got:sym" "movk x0, #:abs_g0_s:sym" "movz w0, #:abs_g3:sym" "add x0, x0, #:got_lo12:sym"
                    "ldr q0, [x0, #:tprel_lo12:sym]" "adr x0, :got:sym" "movz x0, #:abs_g1:sym, lsl #16")])
       (check-false (validates? l) l)))

   (test-case ".±N、b .、本函数标号±N、数字局部标号改写成标号"
     (define asm (assemble-text (function "  cbz x0, .+8" "  add x1, x1, #1" "  adr x2, ."
                                          "  b loop+4" "loop:" "  add x4, x4, #1" "  sub x5, x5, #1"
                                          "  cbnz x4, loop" "  cbz x6, 1f" "  add x7, x7, #1" "1:" "  b 2f" "2:")))
     (define ls (lines asm))
     ;; .+8 与 . 落在 adr 上 (同一个合成标号)
     (check-equal? (cadr (regexp-match #px"cbz x0, (\\S+)" asm)) (cadr (regexp-match #px"adr x2, (\\S+)" asm)))
     (check-true (regexp-match? #px"(?m:^(\\S+__asmp_at1):\\s*\n\\s+adr x2,)" asm) asm)
     ;; loop+4 落在 sub 上
     (check-true (regexp-match? #px"(?m:__asmp_at2:\\s*\n\\s+sub x5, x5, #1)" asm) asm)
     (check-true (regexp-match? #px"(?m:__asmp_n1_0:\\s*\n)" asm) asm)
     (check-true (clang-accepts? asm)))

   (test-case ".±N 与标号±N 的报错"
     (define (err . body) (error-text (apply function body)))
     (check-regexp-match #rx"不是 4 的倍数" (err "  b .+6"))
     (check-regexp-match #rx"区间里有 .save" (err "  cbz x0, .+12" "  .save x19" "  add x1, x1, #1" "  .restore x19"))
     (check-regexp-match #rx"目标在函数之外" (err "  b .+400"))
     (check-regexp-match #rx"往后没有 3:" (err "  b 3f"))
     (check-regexp-match #rx"往前没有 4:" (err "  b 4b"))
     (check-regexp-match #rx"加数不是 4 的倍数" (err "  b loop+2" "loop:" "  nop"))
     (check-regexp-match #rx"另一个函数里的位置"
                         (error-text (string-append ".asmp.function g export\ng:\n  ret\n.asmp.end_function\n"
                                                    (function "  bl g+4"))))
     (check-regexp-match #rx"只能用在函数里" (error-text ".data\nv:\n  .quad .\n")))))

;; ------------------------------------------------------------
;; 本机运行: cbz x0, .+8 两端之间有溢出的重新装载
;; ------------------------------------------------------------
;; 40 个值同时存活逼出溢出; cbz 跳过 "加 v0" (v0 溢出, 它前面插了重新装载)。输出里 cbz
;; 的目标若按字节 (.+8) 写, 落在 "加 v0" 本身 (装载之后); 改写成标号后落在 "加 1"

(define skip-source
  (string-append
   ".asmp.function sk abi=aapcs64 export\nsk:\n  .save all\n  mov fp, sp\n  mov x.p, x1\n"
   (string-append* (for/list ([i 40]) (format "  ldr x.v~a, [x.p, #~a]\n" i (* 8 i))))
   "  mov x.s, #0\n  cbz x0, .+8\n  add x.s, x.s, x.v0\n  add x.s, x.s, #1\n"
   (string-append* (for/list ([i (in-range 1 40)]) (format "  add x.s, x.s, x.v~a\n" i)))
   "  str x.s, [x.p]\n  .restore all\n  ret\n.asmp.end_function\n"))

(define skip-harness #<<C
#include <stdint.h>
#include <stdio.h>
void sk(uint64_t flag, uint64_t *v);
int main(void){
  uint64_t v[40]; long bad=0;
  for(int t=0;t<200;t++){
    uint64_t want=1;
    for(int i=0;i<40;i++){ v[i]=0x1000u*(i+1)+t; if(i) want+=v[i]; }
    uint64_t flag=t&1; if(flag) want+=v[0];
    sk(flag,v);
    if(v[0]!=want) bad++;
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

(define native-tests
  (test-suite
   "本机运行"
   (test-case ".+8 两端之间插了溢出代码"
     (cond
       [(not (and (eq? (system-type 'os) 'macosx) (eq? (system-type 'arch) 'aarch64) clang))
        (printf "skip native .+8 test\n")]
       [else
        (define asm (assemble-text skip-source #:apple? #t))
        (check-pred string? asm)
        (define dir (make-temporary-file "asmp-symexpr-native-~a" 'directory))
        (dynamic-wind
          void
          (lambda ()
            (define s (build-path dir "sk.s"))
            (define c (build-path dir "h.c"))
            (define exe (build-path dir "h"))
            (call-with-output-file s (lambda (o) (display asm o)))
            (call-with-output-file c (lambda (o) (display skip-harness o)))
            (check-true (system* clang "-O1" (path->string c) (path->string s) "-o" (path->string exe)))
            (check-true (parameterize ([current-output-port (open-output-nowhere)]) (system* exe))))
          (lambda () (delete-directory/files dir)))]))))

(module+ test
  (void (run-tests symbol-expression-tests))
  (void (run-tests native-tests)))
