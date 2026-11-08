#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path)

(require (only-in "../assembler/component/assemble.rkt"   ; in-process 汇编
                  run-assembler as-options default-as-options))

(define-runtime-path abi-config-source "../config/abi.rktd")

;; ============================================================
;; 位域别名与 movk native 测试: 虚拟寄存器 + 寄存器压力, 不调度与调度全部函数 (--sched)
;; 两种产物各自与 C 参考逐值比对。bfi/bfxil/bfc/movk 的 Rd 是读改写: use-def
;; 若不记 Rd 的写, 调度器会把后面读 Rd 的 str 提到 bfi 之前; 若不记 Rd 的读,
;; Rd 旧值在中间被判为已死, 寄存器被别的临时值占用 (movk)。
;; ============================================================

;; (汇编模板 C 表达式 读改写?) ; 模板里 r 是目标, a/b 是两个输入
(define ops
  '(("lsl x.r, x.a, #13"        "a << 13" #f)
    ("lsr x.r, x.a, #7"         "a >> 7" #f)
    ("asr x.r, x.a, #9"         "(uint64_t)((int64_t)a >> 9)" #f)
    ("lsl w.r, w.a, #5"         "(uint32_t)((uint32_t)a << 5)" #f)
    ("asr w.r, w.a, #3"         "(uint32_t)((int32_t)(uint32_t)a >> 3)" #f)
    ("ubfx x.r, x.a, #8, #20"   "(a >> 8) & 0xfffff" #f)
    ("sbfx x.r, x.a, #40, #12"  "(uint64_t)(((int64_t)(a << 12)) >> 52)" #f)
    ("ubfiz x.r, x.a, #12, #16" "(a & 0xffff) << 12" #f)
    ("sbfiz w.r, w.a, #4, #8"   "(uint32_t)((int32_t)(int8_t)a * 16)" #f)
    ("sxtb x.r, w.a"            "(uint64_t)(int64_t)(int8_t)a" #f)
    ("sxtw x.r, w.a"            "(uint64_t)(int64_t)(int32_t)a" #f)
    ("uxth x.r, w.a"            "a & 0xffff" #f)
    ("bfi x.r, x.a, #4, #8"     "(b & ~(0xffULL << 4)) | ((a & 0xff) << 4)" #t)
    ("bfxil x.r, x.a, #16, #12" "(b & ~0xfffULL) | ((a >> 16) & 0xfff)" #t)
    ("bfc x.r, #20, #9"         "b & ~(0x1ffULL << 20)" #t)
    ("bfi w.r, w.a, #28, #4"    "((uint32_t)b & ~(0xfu << 28)) | (((uint32_t)a & 0xf) << 28)" #t)
    ("bfc w.r, #0, #3"          "(uint32_t)b & ~7u" #t)
    ("movk x.r, #0x5678, lsl #16" "(b & ~(0xffffULL << 16)) | (0x5678ULL << 16)" #t)
    ("movk w.r, #0x9abc"        "((uint32_t)b & ~0xffffu) | 0x9abcu" #t)))

(define pressure 4)   ; 每条别名前后同时存活的临时 vreg 数

(define (asm-source)
  (string-join
   (append
    ;; .save all: 19 组互不相关, 调度后同时存活的值多于无帧时的 caller-saved 寄存器
    ;; (store 地址互不相交, 调度器可交错各组), 让分配器能用 callee-saved
    (list ".asmp.function bf_probe export" "  .save all" "  mov x.a, x0" "  mov x.b, x1")
    (append*
     (for/list ([op (in-list ops)] [i (in-naturals)])
       (match-define (list tmpl _ rmw?) op)
       (define r (format "r~a" i))
       (append
        (if rmw? (list (format "  mov x.~a, x.b" r)) '())
        (for/list ([p (in-range pressure)])
          (format "  add x.p~a_~a, x.a, #~a" i p (add1 p)))
        (list (string-append "  " (regexp-replace* #rx"([xw])\\.r" tmpl (format "\\1.~a" r)))
              (format "  add x.s~a, x.p~a_0, x.p~a_1" i i i))
        (for/list ([p (in-range 2 pressure)])
          (format "  add x.s~a, x.s~a, x.p~a_~a" i i i p))
        (list (format "  str x.~a, [x2, #~a]" r (* 16 i))
              (format "  str x.s~a, [x2, #~a]" i (+ 8 (* 16 i)))))))
    (list "  .restore all" "  ret" ".asmp.end_function" ""))
   "\n"))

(define (harness-source)
  (string-join
   (append
    (list "#include <stdint.h>"
          "#include <stdio.h>"
          "void bf_probe(uint64_t a, uint64_t b, uint64_t *out);"
          "static uint64_t rng = 0x9e3779b97f4a7c15ULL;"
          "static uint64_t next(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }"
          (format "int main(void) { long bad = 0; uint64_t out[~a];" (* 2 (length ops)))
          " for (int t = 0; t < 20000; t++) {"
          "  uint64_t a = next(), b = next();"
          "  if (t < 4) { a = t ? ~0ULL : 0; b = (t & 1) ? ~0ULL : 0x8000000000000001ULL; }"
          "  bf_probe(a, b, out);")
    (for/list ([op (in-list ops)] [i (in-naturals)])
      (match-define (list tmpl c _) op)
      (define expr (if (regexp-match? #rx"^[a-z]+ w\\." tmpl)
                       (format "(uint64_t)(uint32_t)(~a)" c)
                       (format "(uint64_t)(~a)" c)))
      (format "  { uint64_t e = ~a, s = 0; for (int p = 0; p < ~a; p++) s += a + p + 1;\n    if (out[~a] != e || out[~a] != s) { if (bad < 5) fprintf(stderr, \"~a: a=%llx b=%llx got=%llx\\n\", (unsigned long long)a, (unsigned long long)b, (unsigned long long)out[~a]); bad++; } }"
              expr pressure (* 2 i) (add1 (* 2 i)) tmpl (* 2 i)))
    (list " }" " return bad != 0;" "}" ""))
   "\n"))

;; movk 专用: Rd 由 mov #imm 初始化, 中间 8 个临时值同时存活, 再 movk。
;; movk 若不记 Rd 的读, x.r 在中间被判为已死, 其寄存器分给临时值。
(define movk-pressure 8)

(define (movk-asm-source)
  (string-join
   (append
    (list ".asmp.function mk_probe export" "  mov x.a, x0" "  mov x.r, #0x1234")
    (for/list ([p (in-range movk-pressure)])
      (format "  add x.p~a, x.a, #~a" p (add1 p)))
    (list "  movk x.r, #0x5678, lsl #16" "  add x.s, x.p0, x.p1")
    (for/list ([p (in-range 2 movk-pressure)])
      (format "  add x.s, x.s, x.p~a" p))
    (list "  str x.r, [x2]" "  str x.s, [x2, #8]" "  ret" ".asmp.end_function" ""))
   "\n"))

(define (movk-harness-source)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
void mk_probe(uint64_t a, uint64_t b, uint64_t *out);
int main(void) {
  uint64_t out[2]; long bad = 0;
  for (uint64_t i = 0; i < 1000; i++) {
    uint64_t a = i * 0x9e3779b97f4a7c15ULL, s = 0;
    for (int p = 0; p < ~a; p++) s += a + p + 1;
    mk_probe(a, 0, out);
    if (out[0] != 0x56781234ULL || out[1] != s) {
      if (bad < 3) fprintf(stderr, "movk: got=%llx\n", (unsigned long long)out[0]);
      bad++;
    }
  }
  return bad != 0;
}

C
          movk-pressure))

(define (native-macos-aarch64?)
  (and (eq? (system-type 'os) 'macosx)
       (eq? (system-type 'arch) 'aarch64)))

(define (write-text path content)
  (call-with-output-file path #:exists 'truncate/replace
    (lambda (out) (display content out))))

(define (assemble-to src out sched?)
  ;; 调度与否是一次汇编的选项 (as-options-scheduler-all?, 同 --sched); 库入口不读 ASMP_SCHED
  (run-assembler (list src)
                 (struct-copy as-options default-as-options
                              [input-syntax 'gnu]
                              [asm-syntax 'apple]
                              [output-file out]
                              [skip-redundant-mov? #t]
                              [abi-config abi-config-source]
                              [default-abi 'aapcs64]
                              [scheduler-all? sched?])))

(define (call-with-temp-dir proc)
  (define dir (make-temporary-file "asmp-bitfield-alias-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir)) (lambda () (delete-directory/files dir))))

(define bitfield-alias-native-tests
  (test-suite
   "native 位域别名"

   (test-case "不调度与调度全部函数 (--sched) 的产物都与 C 参考一致"
     (cond
       [(not (native-macos-aarch64?))
        (printf "skip native bitfield alias test on ~a/~a\n"
                (system-type 'os) (system-type 'arch))
        (check-true #t)]
       [(not (find-executable-path "clang"))
        (printf "skip native bitfield alias test: clang not found\n")
        (check-true #t)]
       [else
        (call-with-temp-dir
         (lambda (dir)
           (define src (build-path dir "bf.asm"))
           (define harness (build-path dir "harness.c"))
           (write-text src (asm-source))
           (write-text harness (harness-source))
           (for ([sched? '(#f #t)])
             (define asm (build-path dir (if sched? "bf-sched.s" "bf.s")))
             (define exe (build-path dir (if sched? "probe-sched" "probe")))
             (check-equal? (assemble-to src asm sched?) 0 (format "assemble sched=~a" sched?))
             (check-true (system* (find-executable-path "clang") "-O1" harness asm "-o" exe)
                         (format "link sched=~a" sched?))
             (check-true (system* exe) (format "run sched=~a" sched?)))
           ;; 调度确实发生: 调度产物与不调度的不同
           (check-not-equal? (file->string (build-path dir "bf-sched.s"))
                             (file->string (build-path dir "bf.s"))
                             "--sched output equals the unscheduled output")))]))

   (test-case "movk: Rd 旧值跨寄存器压力存活"
     (cond
       [(not (and (native-macos-aarch64?) (find-executable-path "clang")))
        (printf "skip native movk test\n")
        (check-true #t)]
       [else
        (call-with-temp-dir
         (lambda (dir)
           (define src (build-path dir "mk.asm"))
           (define harness (build-path dir "mk.c"))
           (write-text src (movk-asm-source))
           (write-text harness (movk-harness-source))
           (for ([sched? '(#f #t)])
             (define asm (build-path dir (if sched? "mk-sched.s" "mk.s")))
             (define exe (build-path dir (if sched? "mk-sched" "mk")))
             (check-equal? (assemble-to src asm sched?) 0 (format "assemble sched=~a" sched?))
             (check-true (system* (find-executable-path "clang") "-O1" harness asm "-o" exe)
                         (format "link sched=~a" sched?))
             (check-true (system* exe) (format "run sched=~a" sched?)))
           ;; 调度确实发生: 调度产物与不调度的不同
           (check-not-equal? (file->string (build-path dir "mk-sched.s"))
                             (file->string (build-path dir "mk.s"))
                             "--sched output equals the unscheduled output")))]))))

(module+ main
  (void (run-tests bitfield-alias-native-tests)))

(module+ test
  (void (run-tests bitfield-alias-native-tests)))
