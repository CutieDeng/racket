#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path)

(require (only-in "../assembler/component/assemble.rkt"   ; in-process 汇编
                  run-assembler as-options default-as-options))

(define-runtime-path abi-config-source "../config/abi.rktd")
;; 本机 = macOS/aarch64 或 Linux/aarch64, 输出语法跟主机走 (原先只认 macOS/aarch64)
(require (only-in "support/native.rkt" native-aarch64? native-asm-syntax native-asm-arch-args
                  native-missing-caps skip-native))

;; ============================================================
;; 调度器 native 测试: 每个用例的函数不调度与调度全部函数 (--sched) 各汇编一次, 与 C 驱动
;; 链接后运行, 两种产物都须给出 C 驱动期望的结果 (单线程语义不变)。用例来自
;; docs/merge-review-2026-11-08.md §2–§3 的复现。
;; ============================================================

;; (名字 汇编源 C 驱动): C 驱动不符时返回非 0
(define cases
  (list
   ;; A2: `.call; cmp; cset` 被排成 `cmp; bl; cset`, cset 读到被调方 adds 的标志
   (list "nzcv-call-cmp-cset"
         #<<ASM
.function fl (
  inout: x.v
)
entry:
  adds x.v, x.v, #1
  ret
.end

.function app export ()
entry:
  .save all
  .call fl (
    x.v=x0
  )
  cmp x1, #0
  cset x2, eq
  mul x2, x2, x2
  mul x2, x2, x2
  mul x2, x2, x2
  mul x2, x2, x2
  str x2, [x3]
  .restore all
  ret
.end

ASM
         #<<C
#include <stdint.h>
void app(uint64_t x0, uint64_t x1, uint64_t x2, uint64_t *x3);
int main(void) { uint64_t out = 7; app(5, 0, 0, &out); return out != 1; }

C
         )
   ;; A2: 区段末尾的 cmp 后随 nop (屏障) 再 b.eq; 修复前靠 live-out 特判, 只认紧随的 b.<cond>
   (list "nzcv-call-cmp-nop-beq"
         #<<ASM
.function fl (
  inout: x.v
)
entry:
  adds x.v, x.v, #1
  ret
.end

.function app export ()
entry:
  .save all
  mul x0, x0, x0
  mul x0, x0, x0
  .call fl (
    x.v=x0
  )
  cmp x1, #0
  nop
  b.eq done
  mov x0, #1
done:
  .restore all
  ret
.end

ASM
         #<<C
#include <stdint.h>
uint64_t app(uint64_t x0, uint64_t x1);
int main(void) { return app(3, 0) != 82; }

C
         )
   ;; A3: sabal 的累加目的被记为只写: movi 的 0 被判为已死, 寄存器被别的临时值占用
   (list "sabal-accumulator"
         #<<ASM
.asmp.function sabal_probe export
  mov v.a.16b, v0.16b
  movi v.r.2d, #0
  add v.p0.4s, v.a.4s, v.a.4s
  add v.p1.4s, v.a.4s, v.a.4s
  add v.p2.4s, v.a.4s, v.a.4s
  add v.p3.4s, v.a.4s, v.a.4s
  add v.p4.4s, v.a.4s, v.a.4s
  add v.p5.4s, v.a.4s, v.a.4s
  add v.p6.4s, v.a.4s, v.a.4s
  add v.p7.4s, v.a.4s, v.a.4s
  sabal v.r.2d, v1.2s, v2.2s
  add v.s.4s, v.p0.4s, v.p1.4s
  add v.s.4s, v.s.4s, v.p2.4s
  add v.s.4s, v.s.4s, v.p3.4s
  add v.s.4s, v.s.4s, v.p4.4s
  add v.s.4s, v.s.4s, v.p5.4s
  add v.s.4s, v.s.4s, v.p6.4s
  add v.s.4s, v.s.4s, v.p7.4s
  str q.r, [x0]
  str q.s, [x0, #16]
  ret
.asmp.end_function

ASM
         #<<C
#include <stdint.h>
#include <arm_neon.h>
void sabal_probe(uint64_t *out, int32x4_t v0, int32x4_t v1, int32x4_t v2);
int main(void) {
  uint64_t out[4];
  sabal_probe(out, vdupq_n_s32(7), vdupq_n_s32(10), vdupq_n_s32(3));
  uint32_t *s = (uint32_t *)&out[2];
  return !(out[0] == 7 && out[1] == 7 && s[0] == 112 && s[3] == 112);
}

C
         )
   ;; A3: xpaci 的 Rd 被记为只写: mov #0x1234 被判为已死
   (list "xpaci-read-modify-write"
         #<<ASM
.asmp.function xp_probe export
  mov x.a, x0
  mov x.r, #0x1234
  add x.p0, x.a, #1
  add x.p1, x.a, #2
  add x.p2, x.a, #3
  add x.p3, x.a, #4
  add x.p4, x.a, #5
  add x.p5, x.a, #6
  add x.p6, x.a, #7
  add x.p7, x.a, #8
  xpaci x.r
  add x.s, x.p0, x.p1
  add x.s, x.s, x.p2
  add x.s, x.s, x.p3
  add x.s, x.s, x.p4
  add x.s, x.s, x.p5
  add x.s, x.s, x.p6
  add x.s, x.s, x.p7
  str x.r, [x2]
  str x.s, [x2, #8]
  ret
.asmp.end_function

ASM
         #<<C
#include <stdint.h>
void xp_probe(uint64_t a, uint64_t b, uint64_t *out);
int main(void) { uint64_t out[2]; xp_probe(100, 0, out); return !(out[0] == 0x1234 && out[1] == 836); }

C
         )
   ;; B1: 别名判定不看宽度, stp q0, q1 (32 字节) 与 ldr q2, [x0, #16] 被换序
   (list "alias-access-width"
         #<<ASM
.text
.globl q32
.type q32, %function
q32:
  stp q0, q1, [x0, #0]
  ldr q2, [x0, #16]
  mul v2.4s, v2.4s, v2.4s
  mul v2.4s, v2.4s, v2.4s
  mul v2.4s, v2.4s, v2.4s
  str q2, [x1]
  ret
.size q32, .-q32

ASM
         #<<C
#include <stdint.h>
#include <arm_neon.h>
void q32(void *x0, uint32_t *x1, uint32x4_t v0, uint32x4_t v1);
int main(void) {
  uint32_t mem[8] = {0}, res[4];
  q32(mem, res, vdupq_n_u32(1), vdupq_n_u32(2));
  return !(res[0] == 256 && res[3] == 256);
}

C
         )
   ;; B2: ldr [x1] 只依赖最近的可能别名 store (str [x0, #32]), str [x0, #0] 被推到它之后
   (list "load-after-every-aliasing-store"
         #<<ASM
.text
.globl nt
.type nt, %function
nt:
  mul x3, x3, x3
  mul x3, x3, x3
  mul x3, x3, x3
  str x3, [x0, #0]
  str x4, [x0, #32]
  ldr x5, [x1]
  mul x5, x5, x5
  mul x5, x5, x5
  mul x5, x5, x5
  str x5, [x2, #8]
  ret
.size nt, .-nt

ASM
         #<<C
#include <stdint.h>
void nt(uint64_t *x0, uint64_t *x1, uint64_t *x2, uint64_t x3, uint64_t x4);
int main(void) {
  uint64_t buf[8] = {100, 0, 0, 0, 0, 0, 0, 0}, out[2] = {0, 0};
  nt(buf, buf, out, 3, 4);
  uint64_t v = 3 * 3, e;
  v = v * v; v = v * v;              /* x3 = 3^8 */
  e = v * v; e = e * e; e = e * e;   /* x5 = x3^8 */
  return out[1] != e;
}

C
         )
   ;; B3: 被调方经 .inline 的函数写内存, 纯度分析不看 .inline → .call 算纯, ldr 提到 bl 之前
   (list "call-stores-through-inline"
         #<<ASM
.function st_helper (in: x.p, x.v)
entry:
  str x.v, [x.p]
  .return
.end

.function callee (in: x.p, x.v)
entry:
  .inline st_helper (x.p=x.p, x.v=x.v)
  ret
.end

.function app export ()
entry:
  .save all
  .call callee (
    x.p=x0,
    x.v=x1
  )
  ldr x2, [x0]
  mul x2, x2, x2
  mul x2, x2, x2
  mul x2, x2, x2
  mul x2, x2, x2
  str x2, [x3]
  .restore all
  ret
.end

ASM
         #<<C
#include <stdint.h>
void app(uint64_t *x0, uint64_t x1, uint64_t x2, uint64_t *x3);
int main(void) {
  uint64_t m = 3, out = 0, e = 5;
  app(&m, 5, 0, &out);
  e = e * e; e = e * e; e = e * e; e = e * e;   /* 5^16: 读到被调方写的 5 */
  return out != e;
}

C
         )))

(define (write-text path content)
  (call-with-output-file path #:exists 'truncate/replace
    (lambda (out) (display content out))))

(define (assemble-to src out sched?)
  ;; 调度与否是一次汇编的选项 (as-options-scheduler-all?, 同 --sched); 库入口不读 ASMP_SCHED
  (run-assembler (list src)
                 (struct-copy as-options default-as-options
                              [input-syntax 'gnu]
                              [asm-syntax native-asm-syntax]
                              [output-file out]
                              [abi-config abi-config-source]
                              [default-abi 'aapcs64]
                              [scheduler-all? sched?])))

;; 运行可执行文件, 10 秒内退出码 0 为真 (产物错时可能死循环)
(define (run-ok? exe)
  (define-values (sp out in err) (subprocess (current-output-port) #f (current-error-port) exe))
  (close-output-port in)
  (cond [(sync/timeout 10 sp) (zero? (subprocess-status sp))]
        [else (subprocess-kill sp #t) #f]))

(define (call-with-temp-dir proc)
  (define dir (make-temporary-file "asmp-schedule-native-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir)) (lambda () (delete-directory/files dir))))

;; 调度产物与不调度产物不同的用例数
(define reordered 0)

(define schedule-native-tests
  (test-suite
   "native 调度"
   (for ([c (in-list cases)])
     (match-define (list name asm-text c-text) c)
     (test-case name
       (cond
         [(not (and (native-aarch64?) (find-executable-path "clang")))
          (printf "skip native schedule test ~a\n" name)
          (check-true #t)]
         ;; 用例里的指令本机 CPU 没有 (Linux 上按 HWCAP 查, 如 xpaci 要 PAuth): 不运行
         [(pair? (native-missing-caps asm-text))
          (skip-native (format "native schedule test ~a: 本机没有 ~a" name (native-missing-caps asm-text)))]
         [else
          (call-with-temp-dir
           (lambda (dir)
             (define src (build-path dir "t.asm"))
             (define harness (build-path dir "t.c"))
             (write-text src asm-text)
             (write-text harness c-text)
             (for ([sched? '(#f #t)])
               (define asm (build-path dir (if sched? "t-sched.s" "t.s")))
               (define exe (build-path dir (if sched? "t-sched" "t")))
               (check-equal? (assemble-to src asm sched?) 0 (format "~a: assemble sched=~a" name sched?))
               (check-true (apply system* (find-executable-path "clang") "-O1" harness asm "-o" exe native-asm-arch-args)
                           (format "~a: link sched=~a" name sched?))
               (check-true (run-ok? exe) (format "~a: run sched=~a" name sched?)))
             (unless (equal? (file->string (build-path dir "t-sched.s")) (file->string (build-path dir "t.s")))
               (set! reordered (add1 reordered)))))])))
   ;; 调度确实发生: 至少一个用例的调度产物与不调度的不同 (有的用例正确的调度就是原序)
   (test-case "the scheduled builds differ from the unscheduled ones in at least one case"
     (when (and (native-aarch64?) (find-executable-path "clang"))
       (check-true (positive? reordered) "every --sched output equals the unscheduled output")))))

(module+ main
  (void (run-tests schedule-native-tests)))

(module+ test
  (void (run-tests schedule-native-tests)))
