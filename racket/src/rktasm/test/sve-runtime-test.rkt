#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; SVE 运行时: z/谓词的溢出与 .save/.restore (只在有 SVE 的 Linux/aarch64 上跑)
;; ============================================================
;; 评审 1 R5-8 与 D 组: z 原先按 128 位 q 溢出 (VL > 128 时丢高位)、谓词当 GPR 溢出、
;; .save 存 z/谓词与 GPR 时布局重叠。其余测试只查输出能否汇编; 这里在真 SVE 上运行,
;; 在内核接受的每个向量长度 (prctl) 下与 C 逐值比较。2026-11-10 在 lan-150 (HiSilicon,
;; SVE, VL 128/256) 上: A 组提交 z 溢出 VL=256 时 200/200 错、.save 段错误; B 组提交
;; .save 段错误; 本测试的提交全部 0 错。
;;
;;   zsum   40 个 z 值同时存活 (溢出), s = (s << 1) + v_i
;;   pmask  20 个谓词同时存活 (溢出; 用作 ADD 的 Pg 时只能是 p0-p7)
;;   sv     .save x29, x30, x19, d10-d15, z8, z9, p4, p5 + .frame, 改写它们, 再做 zsum;
;;          驱动 (drive) 调用前后比较 x19、d10-d15、z8、z9、p4、p5。
;;          原列表只有 d10: zsum 的 40 个 z 值分到 z11-z15, d11-d15 被改写而不保存, 驱动不查
;;          它们, 显示 0 错; 9991dd161b (显式列表要覆盖改写的 callee-saved) 起 sv 被拒, 本测试
;;          只在 SVE 机器上跑, 评审 3 修复期间在 lan-150 上才发现
;;   cfi    (评审 3 F-5/R-11) --cfi 输出的帧带 z8 保存 (addvl), C++ 异常从 g 穿过 f 到 main

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file
         racket/system)

(require (only-in "../assembler/component/assemble.rkt" assemble))   ; in-process 汇编
(define-runtime-path rktasm-root "..")

(define (sve-linux?)
  (and (eq? (system-type 'os) 'unix)
       (eq? (system-type 'arch) 'aarch64)
       (file-exists? "/proc/cpuinfo")
       (regexp-match? #px"(?m:^Features\\s*:.*\\bsve\\b)" (file->string "/proc/cpuinfo"))))

(define N 40)
(define NP 20)

(define (zsum-body)
  (string-append
   "  ptrue p.all.d\n  mov x.p, x0\n"
   (string-append* (for/list ([i N]) (format "  ld1d {z.v~a.d}, p.all/z, [x.p]\n  incb x.p\n" i)))
   "  mov z.s.d, z.v0.d\n"
   (string-append* (for/list ([i (in-range 1 N)]) (format "  lsl z.s.d, z.s.d, #1\n  add z.s.d, z.s.d, z.v~a.d\n" i)))
   "  st1d {z.s.d}, p.all, [x1]\n"))

(define sources
  (list
   (cons "zsum" (string-append ".asmp.function zsum abi=aapcs64 export\nzsum:\n  .save all\n  mov fp, sp\n"
                               (zsum-body) "  .restore all\n  ret\n.asmp.end_function\n"))
   (cons "pmask" (string-append ".asmp.function pmask abi=aapcs64 export\npmask:\n  .save all\n  mov fp, sp\n"
                                (string-append* (for/list ([i NP]) (format "  ldr x.c, [x0, #~a]\n  whilelo p.q~a.s, xzr, x.c\n" (* 8 i) i)))
                                "  ptrue p.all.s\n  mov z.one.s, #1\n  mov z.s.s, #0\n"
                                (string-append* (for/list ([i NP]) (format "  lsl z.s.s, z.s.s, #1\n  add z.s.s, p.q~a/m, z.s.s, z.one.s\n" i)))
                                "  st1w {z.s.s}, p.all, [x1]\n  .restore all\n  ret\n.asmp.end_function\n"))
   (cons "sv" (string-append ".asmp.function sv abi=aapcs64 export\nsv:\n"
                             "  .save x29, x30, x19, d10, d11, d12, d13, d14, d15, z8, z9, p4, p5\n  .frame\n"
                             "  mov x19, #0x1234\n  fmov d10, #1.0\n  mov z8.d, #-1\n  mov z9.d, #7\n  pfalse p4.b\n  ptrue p5.s\n"
                             (string-append* (for/list ([i (in-range 11 16)]) (format "  fmov d~a, #2.0\n" i)))
                             (zsum-body)
                             "  .restore x29, x30, x19, d10, d11, d12, d13, d14, d15, z8, z9, p4, p5\n  ret\n"
                             ".asmp.end_function\n"))))

;; 驱动: 把 x19/d10-d15/z8/z9/p4/p5 设成已知值, 调 sv, 再存出来
(define drive-s "// void drive(const uint64_t *in, uint64_t *out, const uint8_t *st_in, uint8_t *st_out)
// 状态区: [0] x19, [8] d10-d15, [56] z8 (VL), z9 (VL), p4 (VL/8), p5 (VL/8)
// 把 x19/d10-d15/z8/z9/p4/p5 设成已知值, 调 sv, 再把它们存出来 (检查 .save/.restore 保住)
  .text
  .globl drive
  .type drive, %function
drive:
  stp x29, x30, [sp, #-96]!
  mov x29, sp
  stp x19, x20, [sp, #16]
  stp d8, d9, [sp, #32]
  stp d10, d11, [sp, #48]
  stp d12, d13, [sp, #64]
  stp d14, d15, [sp, #80]
  mov x20, x3
  ldr x19, [x2]
  ldp d10, d11, [x2, #8]
  ldp d12, d13, [x2, #24]
  ldp d14, d15, [x2, #40]
  add x9, x2, #56
  ldr z8, [x9]
  ldr z9, [x9, #1, mul vl]
  addvl x9, x9, #2
  ldr p4, [x9]
  ldr p5, [x9, #1, mul vl]
  bl sv
  str x19, [x20]
  stp d10, d11, [x20, #8]
  stp d12, d13, [x20, #24]
  stp d14, d15, [x20, #40]
  add x9, x20, #56
  str z8, [x9]
  str z9, [x9, #1, mul vl]
  addvl x9, x9, #2
  str p4, [x9]
  str p5, [x9, #1, mul vl]
  ldp d14, d15, [sp, #80]
  ldp d12, d13, [sp, #64]
  ldp d10, d11, [sp, #48]
  ldp d8, d9, [sp, #32]
  ldp x19, x20, [sp, #16]
  ldp x29, x30, [sp], #96
  ret
  .size drive, .-drive
")

;; 在内核接受的各个向量长度下跑, 与 C 逐值比较
(define harness-c "// 在若干向量长度下跑 rktasm 生成的 SVE 代码, 与 C 逐值比较
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#ifndef PR_SVE_SET_VL
#define PR_SVE_SET_VL 50
#define PR_SVE_GET_VL 51
#endif
#define N 40
#define NP 20
#define MAXVL 256
void zsum(const uint64_t *in, uint64_t *out);
void pmask(const uint64_t *counts, uint32_t *out);
void drive(const uint64_t *in, uint64_t *out, const uint8_t *st_in, uint8_t *st_out);

static uint64_t rs = 0x9e3779b97f4a7c15ULL;
static uint64_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return rs; }

static int run(int want_vl, int which) {
  int got = prctl(PR_SVE_SET_VL, want_vl);
  if (got < 0) { printf(\"  VL=%d: prctl failed\\n\", want_vl * 8); return -1; }
  int vl = got & 0xffff;
  if (vl != want_vl) { printf(\"  VL=%d: kernel gave %d\\n\", want_vl * 8, vl * 8); return -1; }
  int L = vl / 8, L4 = vl / 4;
  static uint64_t in[N * MAXVL / 8], out[MAXVL / 8], want[MAXVL / 8];
  static uint32_t pout[MAXVL / 4], pwant[MAXVL / 4];
  static uint64_t counts[NP];
  static uint8_t st_in[56 + 2 * MAXVL + 2 * MAXVL / 8], st_out[sizeof st_in];
  long bad_z = 0, bad_p = 0, bad_s = 0, bad_st = 0;
  for (int t = 0; t < 200; t++) {
    for (int i = 0; i < N * L; i++) in[i] = rnd();
    for (int j = 0; j < L; j++) {
      uint64_t s = in[j];
      for (int i = 1; i < N; i++) s = (s << 1) + in[i * L + j];
      want[j] = s;
    }
    if (which & 1) {
      memset(out, 0, sizeof out); zsum(in, out);
      if (memcmp(out, want, L * 8)) bad_z++;
    }
    if (which & 2) {
      for (int i = 0; i < NP; i++) counts[i] = rnd() % (L4 + 1);
      for (int j = 0; j < L4; j++) {
        uint32_t s = 0;
        for (int i = 0; i < NP; i++) s = (s << 1) + (j < (int)counts[i] ? 1 : 0);
        pwant[j] = s;
      }
      memset(pout, 0, sizeof pout); pmask(counts, pout);
      if (memcmp(pout, pwant, L4 * 4)) bad_p++;
    }
    if (which & 4) {
      int stlen = 56 + 2 * vl + 2 * (vl / 8);
      for (int i = 0; i < stlen; i++) st_in[i] = (uint8_t)rnd();
      memset(st_out, 0, sizeof st_out); memset(out, 0, sizeof out);
      drive(in, out, st_in, st_out);
      if (memcmp(out, want, L * 8)) bad_s++;
      if (memcmp(st_out, st_in, stlen)) bad_st++;
    }
  }
  printf(\"  VL=%3d bits:\", vl * 8);
  if (which & 1) printf(\"  z 溢出 bad=%ld/200\", bad_z);
  if (which & 2) printf(\"  谓词溢出 bad=%ld/200\", bad_p);
  if (which & 4) printf(\"  .save 结果 bad=%ld/200  保存的 x19/d10-d15/z8/z9/p4/p5 bad=%ld/200\", bad_s, bad_st);
  printf(\"\\n\");
  return (int)(bad_z + bad_p + bad_s + bad_st);
}

int main(int argc, char **argv) {
  int which = argc > 1 ? atoi(argv[1]) : 7;
  int total = 0, tested = 0;
  for (int vl = 16; vl <= MAXVL; vl *= 2) {
    int got = prctl(PR_SVE_SET_VL, vl);
    if (got < 0 || (got & 0xffff) != vl) continue;   /* 硬件不支持这个 VL */
    tested++;
    int b = run(vl, which); if (b > 0) total += b;
  }
  /* 一个 VL 都没测到也算失败 (评审 2 S-12: 原先空过) */
  if (tested == 0) { printf(\"  no VL accepted by prctl(PR_SVE_SET_VL)\\n\"); return 1; }
  return total != 0;
}
")

;; 评审 3 F-5/R-11: .save 带 z 时帧里有 VL 个字节, CFA 原先少算 VL, 异常穿过 f 时段错误。
;; f 改写 x19、x20, 存的 x19 由展开器按 CFI 恢复; main 在每个内核接受的 VL 下抛接一次。
;; F-16: f 改写 z8, 调用方 d8 里的 1.5 要从 z8 槽的低 64 位恢复。d8 用内联汇编写入与读出
;; (起初用 double 局部量, gcc 12 -O1 把它放在栈上, 不经 d8, 修复前也通过)
(define cfi-source
  (string-append ".asmp.extern g abi=aapcs64\n.asmp.function f abi=aapcs64 export\nf:\n"
                 "  .save fp, lr, x19, x20, z8\n  mov fp, sp\n  mov x19, #77\n  mov x20, #78\n"
                 "  mov z8.d, #-1\n  bl g\n  .restore fp, lr, x19, x20, z8\n  ret\n.asmp.end_function\n"))

(define cfi-driver "#include <cstdio>
#include <sys/prctl.h>
#ifndef PR_SVE_SET_VL
#define PR_SVE_SET_VL 50
#endif
extern \"C\" long f(long);
extern \"C\" void g(void) { throw 42; }
volatile long seed = 0x1234;
static int once() {
  long k = seed;
  asm volatile(\"fmov d8, #1.5\" ::: \"d8\");
  try { f(3); } catch (int v) {
    double d; asm volatile(\"fmov %d0, d8\" : \"=w\"(d));
    return v == 42 && k == 0x1234 && d == 1.5 ? 0 : 1;
  }
  return 1;
}
int main() {
  int tested = 0, bad = 0;
  for (int vl = 16; vl <= 256; vl *= 2) {
    int got = prctl(PR_SVE_SET_VL, vl);
    if (got < 0 || (got & 0xffff) != vl) continue;
    tested++;
    int b = once(); bad += b;
    std::printf(\"  VL=%3d bits: %s\\n\", vl * 8, b ? \"bad\" : \"caught 42\");
  }
  return tested == 0 || bad != 0;
}
")

;; 跑不了时打印 SKIP (评审 2 S-12: 原先在 macOS 上跳过也记作通过, 看不出没跑);
;; 设了 ASMP_REQUIRE_NATIVE 时跑不了算失败 (SVE 机器上用)
(define (skip why)
  (printf "SKIP SVE runtime test (未运行): ~a\n" why)
  (when (getenv "ASMP_REQUIRE_NATIVE")
    (fail (format "ASMP_REQUIRE_NATIVE 已设, 但 SVE 运行时测试跑不了: ~a" why))))

(define sve-runtime-tests
  (test-suite
   "SVE 运行时"
   (test-case "z/谓词溢出与 .save/.restore, 各向量长度"
     (cond
       [(not (sve-linux?)) (skip "needs Linux/aarch64 with SVE")]
       [(not (find-executable-path "cc")) (skip "cc not found")]
       [else
        (define dir (make-temporary-file "asmp-sve-runtime-~a" 'directory))
        (dynamic-wind
          void
          (lambda ()
            (define objs
              (for/list ([s (in-list sources)])
                (define in (build-path dir (string-append (car s) ".asm")))
                (define out (build-path dir (string-append (car s) ".s")))
                (call-with-output-file in (lambda (o) (display (cdr s) o)))
                (check-equal? (parameterize ([current-directory rktasm-root])
                                (assemble (path->string in) #:input-syntax 'gnu #:default-abi 'aapcs64
                                          #:output (path->string out)))
                              0 (car s))
                (path->string out)))
            (define d (build-path dir "drive.S"))
            (define h (build-path dir "harness.c"))
            (define exe (build-path dir "t"))
            (call-with-output-file d (lambda (o) (display drive-s o)))
            (call-with-output-file h (lambda (o) (display harness-c o)))
            (check-true (apply system* (find-executable-path "cc") "-O1" "-march=armv8.2-a+sve"
                               "-o" (path->string exe) (path->string h) (path->string d) objs))
            (define report (open-output-string))
            (define ok? (parameterize ([current-output-port report]) (system* exe "7")))
            (printf "~a" (get-output-string report))
            (check-true ok? (get-output-string report)))
          (lambda () (delete-directory/files dir)))]))

   (test-case "--cfi: C++ 异常穿过带 z 保存的帧, 各向量长度"
     (cond
       [(not (sve-linux?)) (skip "needs Linux/aarch64 with SVE")]
       [(not (find-executable-path "c++")) (skip "c++ not found")]
       [else
        (define dir (make-temporary-file "asmp-sve-cfi-~a" 'directory))
        (dynamic-wind
          void
          (lambda ()
            (define in (build-path dir "f.asm"))
            (define out (build-path dir "f.s"))
            (define drv (build-path dir "drv.cc"))
            (define exe (build-path dir "t"))
            (call-with-output-file in (lambda (o) (display cfi-source o)))
            (call-with-output-file drv (lambda (o) (display cfi-driver o)))
            (check-equal? (parameterize ([current-directory rktasm-root])
                            (assemble (path->string in) #:input-syntax 'gnu #:default-abi 'aapcs64 #:cfi? #t
                                      #:output (path->string out)))
                          0)
            (check-true (system* (find-executable-path "c++") "-O1" "-march=armv8.2-a+sve"
                                 "-o" (path->string exe) (path->string drv) (path->string out)))
            (define report (open-output-string))
            (define ok? (parameterize ([current-output-port report]) (system* exe)))
            (printf "~a" (get-output-string report))
            (check-true ok? (get-output-string report)))
          (lambda () (delete-directory/files dir)))]))))

(module+ test
  (void (run-tests sve-runtime-tests)))
