#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
(require "support/native.rkt")   ; 本机测试的共用辅助 (评审 3 S-10)

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path
         "../assembler/component/assemble.rkt")   ; in-process 汇编 (run-assembler)

(define-runtime-path abi-config "../config/abi.rktd")

;; ============================================================
;; 溢出: 真实流水线 (同 cli/as.rkt --gnu-input --apple --allow-sp-writes) 汇编,
;; 输出与 C 参考实现链接后在本机运行比对
;; ============================================================

(define (lines . xs) (string-append (string-join (flatten xs) "\n") "\n"))

(define (call-with-temp-dir proc)
  (define dir (make-temporary-file "rktasm-spill-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir)) (lambda () (delete-directory/files dir))))

;; GNU 语法源码 → Apple 汇编文本; 失败时抛出 exn:fail (消息含汇编器的输出)
(define (assemble-text source #:cfi? [cfi? #f])
  (call-with-temp-dir
   (lambda (dir)
     (define in (build-path dir "in.asm"))
     (define out (build-path dir "out.s"))
     (display-to-file source in)
     (define msgs (open-output-string))
     (define code
       (parameterize ([current-output-port msgs]
                      [current-error-port msgs])
         (run-assembler (list in)
                        (struct-copy as-options default-as-options
                                     [output-file out]
                                     [input-syntax 'gnu]
                                     [asm-syntax native-asm-syntax]
                                     [abi-config abi-config]
                                     [emit-cfi? cfi?]
                                     [sp-write-policy 'allow]))))
     (unless (zero? code)
       (error 'assemble-text "rc ~a: ~a" code (get-output-string msgs)))
     (file->string out))))

(define (native-with-clang?)
  (and (native-aarch64?) (find-executable-path "clang")))

;; 汇编 sources (GNU 语法) 与 extra-asm (现成的 Apple 写法汇编, 在 ELF 主机上经
;; native-asm-text 改写), 与 C 驱动程序链接并运行;
;; 驱动程序以退出码 0 表示与参考实现全部一致
(define (run-native-case sources c-source #:extra-asm [extra-asm '()])
  (define asm-texts (map assemble-text sources))
  (cond
    [(not (native-with-clang?))
     (printf "skip native rewriter test on ~a/~a\n" (system-type 'os) (system-type 'arch))]
    ;; 用例里的指令本机 CPU 没有 (Linux 上按 HWCAP 查, 如 casp 要 LSE): 不运行
    [(pair? (native-missing-caps (string-join sources "\n")))
     (skip-native (format "native rewriter test: 本机没有 ~a" (native-missing-caps (string-join sources "\n"))))]
    [else
     (call-with-temp-dir
      (lambda (dir)
        (define asm-paths
          (for/list ([text (in-list (append asm-texts (map native-asm-text extra-asm)))] [i (in-naturals)])
            (define p (build-path dir (format "f~a.s" i)))
            (display-to-file text p)
            p))
        (define c (build-path dir "h.c"))
        (define exe (build-path dir "h"))
        (display-to-file c-source c)
        (check-true (apply system* (find-executable-path "clang") "-O1" c
                           (append asm-paths native-asm-arch-args (list "-o" (path->string exe))))
                    "link")
        (define out (open-output-string))
        (define ok? (parameterize ([current-output-port out]) (system* exe)))
        (check-true ok? (format "run: ~a\n~a" (get-output-string out)
                                (string-join asm-texts "\n")))))]))

;; 带帧指针的函数骨架
(define (framed name abi body)
  (lines (format ".text\n.asmp.function ~a abi=~a export\n~a:" name abi name)
         "  .save all"
         "  mov x29, sp"
         body
         "  b out"
         "out:"
         "  .restore all"
         "  ret"
         ".asmp.end_function"))

;; 没有帧指针的函数骨架
(define (frameless name body)
  (lines (format ".text\n.asmp.function ~a abi=aapcs64 export\n~a:" name name)
         body
         "  ret"
         ".asmp.end_function"))

(define (rng n f) (for/list ([i (in-range n)]) (f i)))

;; ------------------------------------------------------------
;; 源码
;; ------------------------------------------------------------

;; 36 个同时活跃的 FPR 值: FPR 溢出, 临时寄存器不得覆盖活值
(define fpress-source
  (framed "fpress" "aapcs64"
          (list (rng 36 (lambda (i) (format "  add x.t, x0, #~a\n  scvtf d.f~a, x.t" (add1 i) i)))
                (rng 36 (lambda (i) (format "  fadd d.f~a, d.f~a, d.f~a" i i (modulo (add1 i) 36))))
                "  fmov d.acc, d.f0"
                (rng 35 (lambda (i) (format "  fadd d.acc, d.acc, d.f~a" (add1 i))))
                "  fcvtzu x0, d.acc")))

(define fpress-c #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t fpress(uint64_t);
static uint64_t ref(uint64_t x) {
  double f[36]; for (int i = 0; i < 36; i++) f[i] = (double)(int64_t)(x + i + 1);
  for (int i = 0; i < 36; i++) f[i] = f[i] + f[(i + 1) % 36];
  double acc = f[0]; for (int i = 1; i < 36; i++) acc += f[i];
  return (uint64_t)acc;
}
int main(void) {
  int bad = 0;
  for (uint64_t x = 0; x < 1000; x += 7) if (fpress(x) != ref(x)) bad++;
  printf("bad=%d\n", bad); return bad != 0;
}

C
  )

;; 30 个 GPR 值 + acc: GPR 溢出。prefix 在这些值之前执行, init 给 acc 初值; 结果放 result
(define (gpr-press-body prefix init #:result [result "x0"])
  (list prefix
        (rng 30 (lambda (i) (format "  add x.v~a, x0, #~a" i (add1 i))))
        (rng 30 (lambda (i) (format "  eor x.v~a, x.v~a, x1" i i)))
        init
        (rng 30 (lambda (i) (format "  add x.acc, x.acc, x.v~a" i)))
        (format "  mov ~a, x.acc" result)))

;; acc = init + Σ (a+i+1) ^ b
(define (gpr-press-c name init-expr)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t ~a(uint64_t, uint64_t);
static uint64_t ref(uint64_t a, uint64_t b) {
  uint64_t acc = ~a; for (int i = 0; i < 30; i++) acc += (a + i + 1) ^ b; return acc;
}
int main(void) {
  int bad = 0; uint64_t s = 0x9e3779b97f4a7c15ULL;
  for (int k = 0; k < 2000; k++) {
    s ^= s << 13; s ^= s >> 7; s ^= s << 17;
    uint64_t a = s, b = s * 3 + 1;
    if (~a(a, b) != ref(a, b)) bad++;
  }
  printf("bad=%d\n", bad); return bad != 0;
}

C
          name init-expr name))

;; 用户在溢出点持有物理 x16
(define x16live-source
  (framed "x16live" "aapcs64" (gpr-press-body "  add x16, x1, #99" "  mov x.acc, x16")))

;; omul ABI 允许分配 x16/x17、x0 不变 (config/abi.rktd), 结果放返回寄存器 x14; 经 C ABI 的
;; 包装函数调用
(define omul-source
  (lines ".text"
         ".asmp.function press abi=omul export"
         "press:"
         "  .save all"
         "  mov x29, sp"
         (gpr-press-body '() "  mov x.acc, #0" #:result "x14")
         "  .restore all"
         "  ret"
         ".asmp.end_function"))

(define omul-wrap-asm #<<S
.text
.globl _wrap
.p2align 2
_wrap:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    bl _press
    mov x0, x14
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

S
  )

;; 建帧前分配的用户区, 建帧后按 sp 存取 (合并 v9.3-dev 时查出, V1: 溢出区插在建帧点之后,
;; 建帧后按 sp 算的地址下移溢出区的大小, [sp, #16] 落进溢出区, 本机 2000/2000 错)。溢出区现在
;; 放在建帧前分配的区域之上 (pipeline/util/regalloc/spill-layout.rkt)
(define gcc-frame-source
  (lines ".text" ".asmp.function gcc32 abi=aapcs64 export" "gcc32:"
         "  stp x29, x30, [sp, #-32]!" "  mov x29, sp" "  str x1, [sp, #16]"
         (gpr-press-body '() "  ldr x.acc, [sp, #16]")
         "  ldp x29, x30, [sp], #32" "  ret" ".asmp.end_function"))
(define save-sub-source
  (lines ".text" ".asmp.function savesub abi=aapcs64 export" "savesub:"
         "  .save all" "  sub sp, sp, #16" "  mov x29, sp" "  str x1, [sp, #8]"
         (gpr-press-body '() "  ldr x.acc, [sp, #8]")
         "  add sp, sp, #16" "  .restore all" "  ret" ".asmp.end_function"))
;; 同上加 .alloca: 尾声从 x29 复原 sp 要越过用户区与溢出区 (原先 mov sp, x29)。.alloca 之后 sp
;; 是动态的, add sp, sp, #16 只为 .save/.restore 之间的静态平衡检查, 由尾声的复原覆盖
(define save-sub-alloca-source
  (lines ".text" ".asmp.function salloca abi=aapcs64 export" "salloca:"
         "  .save all" "  sub sp, sp, #16" "  .frame" "  str x1, [sp, #8]"
         "  mov x9, #64" "  .alloca x9" "  str x1, [sp]"
         (gpr-press-body '() "  ldr x.acc, [x29, #8]")
         "  add sp, sp, #16" "  .restore all" "  ret" ".asmp.end_function"))
;; 两种位置都错位: 建帧后按 sp 存取建帧前的用户区 (溢出区不能在建帧点之后), 又按 x29 读帧记录
;; 之上的栈传参数 (溢出区不能在帧记录之上)
(define stack-arg-source
  (lines ".text" ".asmp.function sarg abi=aapcs64 export" "sarg:"
         "  stp x29, x30, [sp, #-32]!" "  mov x29, sp" "  str x1, [sp, #16]" "  ldr x2, [x29, #32]"
         ;; 结果里加上栈传参数 (原先 mov x0 在加 x2 之前, 这个用例只用来查报错, 没有运行过)
         (gpr-press-body '() "  ldr x.acc, [sp, #16]" #:result "x.r")
         "  add x0, x.r, x2"
         "  ldp x29, x30, [sp], #32" "  ret" ".asmp.end_function"))

;; sarg(a, b, 六个占位的寄存器参数, 第九个参数在栈上): acc = b + Σ (a+i+1) ^ b, 再加栈上的参数
(define stack-arg-c
  #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t sarg(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
static uint64_t ref(uint64_t a, uint64_t b, uint64_t s0) {
  uint64_t acc = b; for (int i = 0; i < 30; i++) acc += (a + i + 1) ^ b; return acc + s0;
}
int main(void) {
  int bad = 0; uint64_t s = 0x9e3779b97f4a7c15ULL;
  for (int k = 0; k < 2000; k++) {
    s ^= s << 13; s ^= s >> 7; s ^= s << 17;
    uint64_t a = s, b = s * 3 + 1, s0 = s * 7 + 5;
    if (sarg(a, b, 1, 2, 3, 4, 5, 6, s0) != ref(a, b, s0)) bad++;
  }
  printf("bad=%d\n", bad); return bad != 0;
}

C
  )

;; 用户在 FP 之下自建本地区 (sub sp), 分别以 FP 相对、SP 相对寻址; 溢出区不得与之重叠
(define (user-frame-source name store load)
  (framed name "aapcs64"
          (gpr-press-body (list "  sub sp, sp, #16" store) (list load "  add sp, sp, #16"))))
(define fp-local-source
  (user-frame-source "fploc" "  str x1, [x29, #-8]" "  ldr x.acc, [x29, #-8]"))
(define sp-local-source
  (user-frame-source "sploc" "  str x1, [sp, #8]" "  ldr x.acc, [sp, #8]"))

;; x.k 在 `mov x29, sp` 之前定义 (那里还没有溢出槽, x29 还是调用方的), 只用一次
(define early-def-source
  (lines ".text" ".asmp.function early abi=aapcs64 export" "early:"
         "  .save all"
         "  add x.k, x1, #5"
         "  mov x29, sp"
         (gpr-press-body '() "  mov x.acc, x.k")
         "  b out" "out:" "  .restore all" "  ret" ".asmp.end_function"))

;; 没有帧指针: 20 个 GPR 值溢出到 FPR, 同时有 12 个 FPR 值
(define neon-source
  (frameless "neon"
             (list (rng 12 (lambda (i) (format "  add x.t, x0, #~a\n  scvtf d.f~a, x.t" (add1 i) i)))
                   (rng 20 (lambda (i) (format "  add x.g~a, x0, #~a" i (+ 100 i))))
                   (rng 20 (lambda (i) (format "  eor x.g~a, x.g~a, x1" i i)))
                   "  fmov d.acc, d.f0"
                   (rng 11 (lambda (i) (format "  fadd d.acc, d.acc, d.f~a" (add1 i))))
                   "  fcvtzu x.s, d.acc"
                   (rng 20 (lambda (i) (format "  add x.s, x.s, x.g~a" i)))
                   "  mov x0, x.s")))

(define neon-c #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t neon(uint64_t a, uint64_t b);
static uint64_t ref(uint64_t a, uint64_t b) {
  double acc = 0; for (int i = 0; i < 12; i++) acc += (double)(int64_t)(a + i + 1);
  uint64_t s = (uint64_t)acc; for (int i = 0; i < 20; i++) s += (a + i + 100) ^ b; return s;
}
int main(void) {
  int bad = 0;
  for (uint64_t a = 0; a < 1000; a += 3) { uint64_t b = a * 7 + 1; if (neon(a, b) != ref(a, b)) bad++; }
  printf("bad=%d\n", bad); return bad != 0;
}

C
  )

;; 没有帧指针也没有 .save: 跨调用的 GPR 值无处可放 (被调方可改写任何 caller-saved FPR)
(define call-without-frame-source
  (lines (frameless "cf" (list (rng 12 (lambda (i) (format "  add x.t, x0, #~a\n  scvtf d.f~a, x.t" (add1 i) i)))
                               "  fmov d.acc, d.f0"
                               (rng 11 (lambda (i) (format "  fadd d.acc, d.acc, d.f~a" (add1 i))))
                               "  fcvtzu x0, d.acc"))
         ".asmp.function cr abi=aapcs64 export"
         "cr:"
         "  stp x29, x30, [sp, #-16]!"
         "  add x.a, x0, #1000"
         "  add x.b, x0, #2000"
         "  mov x0, x1"
         "  bl cf"
         "  add x0, x0, x.a"
         "  add x0, x0, x.b"
         "  ldp x29, x30, [sp], #16"
         "  ret"
         ".asmp.end_function"))

;; 没有帧指针, 40 个 FPR 值: FPR 无处溢出
(define fpr-without-frame-source
  (frameless "fnoframe"
             (list (rng 40 (lambda (i) (format "  add x.t, x0, #~a\n  scvtf d.f~a, x.t" (add1 i) i)))
                   "  fmov d.acc, d.f0"
                   (rng 39 (lambda (i) (format "  fadd d.acc, d.acc, d.f~a" (add1 i))))
                   "  fcvtzu x0, d.acc")))

;; madd 的三个源在高压下溢出 (原先 x16/x17 不够时借寄存器压栈)
(define madd-source
  (framed "bor" "aapcs64"
          (list "  add x.a, x0, #3" "  add x.b, x0, #5" "  add x.c, x0, #7" "  mov x.n, #3"
                (rng 26 (lambda (i) (format "  add x.h~a, x1, #~a" i (add1 i))))
                "loop:"
                (rng 26 (lambda (i) (format "  eor x.h~a, x.h~a, x.h~a" i i (modulo (add1 i) 26))))
                "  subs x.n, x.n, #1"
                "  b.ne loop"
                "  madd x.d, x.a, x.b, x.c"
                (rng 26 (lambda (i) (format "  add x.d, x.d, x.h~a" i)))
                "  mov x0, x.d")))

(define madd-c #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t bor(uint64_t a, uint64_t b);
static uint64_t ref(uint64_t x0, uint64_t x1) {
  uint64_t h[26]; for (int i = 0; i < 26; i++) h[i] = x1 + i + 1;
  for (int k = 0; k < 3; k++) for (int i = 0; i < 26; i++) h[i] ^= h[(i + 1) % 26];
  uint64_t d = (x0 + 3) * (x0 + 5) + (x0 + 7); for (int i = 0; i < 26; i++) d += h[i]; return d;
}
int main(void) {
  int bad = 0; uint64_t s = 88172645463325252ULL;
  for (int k = 0; k < 20000; k++) {
    s ^= s << 13; s ^= s >> 7; s ^= s << 17; uint64_t a = s, b = s * 5 + 3;
    if (bor(a, b) != ref(a, b)) bad++;
  }
  printf("bad=%d\n", bad); return bad != 0;
}

C
  )

;; 70 个同时活跃的 GPR 值: 溢出区超过 256 字节
(define many-source
  (framed "many" "aapcs64"
          (list (rng 70 (lambda (i) (format "  add x.v~a, x0, #~a" i (add1 i))))
                (rng 70 (lambda (i) (format "  eor x.v~a, x.v~a, x1" i i)))
                "  mov x.acc, #0"
                (rng 70 (lambda (i) (format "  add x.acc, x.acc, x.v~a" i)))
                "  mov x0, x.acc")))

(define many-c #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t many(uint64_t, uint64_t);
static uint64_t ref(uint64_t a, uint64_t b) {
  uint64_t acc = 0; for (int i = 0; i < 70; i++) acc += (a + i + 1) ^ b; return acc;
}
int main(void) {
  int bad = 0;
  for (uint64_t a = 0; a < 1000; a += 7) { uint64_t b = a * 13 + 5; if (many(a, b) != ref(a, b)) bad++; }
  printf("bad=%d\n", bad); return bad != 0;
}

C
  )

;; 单次 LL/SC: 窗口里引用的 x.p、x.k 溢出代价低 (用得少), 26 个 x.h 在循环里用得多;
;; 修复前溢出 x.p、x.k, 装载/存回落在 ldaxr 与 stlxr 之间
(define cas-source
  (framed "cas1" "aapcs64"
          (list "  mov x.p, x0" "  add x.k, x1, #7" "  mov x.n, #3"
                (rng 26 (lambda (i) (format "  add x.h~a, x1, #~a" i (add1 i))))
                "loop:"
                (rng 26 (lambda (i) (format "  eor x.h~a, x.h~a, x.h~a" i i (modulo (add1 i) 26))))
                "  subs x.n, x.n, #1"
                "  b.ne loop"
                "  ldaxr x.old, [x.p]"
                "  add x.new, x.old, x.k"
                "  stlxr w.s, x.new, [x.p]"
                "  str x.s, [x.p, #8]"
                "  mov x.d, #0"
                (rng 26 (lambda (i) (format "  add x.d, x.d, x.h~a" i)))
                "  mov x0, x.d")))

(define cas-c #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t cas1(uint64_t *p, uint64_t b);
static uint64_t ref(uint64_t x1) {
  uint64_t h[26]; for (int i = 0; i < 26; i++) h[i] = x1 + i + 1;
  for (int k = 0; k < 3; k++) for (int i = 0; i < 26; i++) h[i] ^= h[(i + 1) % 26];
  uint64_t d = 0; for (int i = 0; i < 26; i++) d += h[i]; return d;
}
static uint64_t cell[2] __attribute__((aligned(16)));
int main(void) {
  int bad = 0;
  for (uint64_t b = 0; b < 2000; b++) {
    uint64_t before = cell[0], r = 0; int tries = 0;
    do { r = cas1(cell, b); tries++; } while (cell[1] != 0 && tries < 100);
    if (cell[1] != 0 || cell[0] != before + b + 7 || r != ref(b)) bad++;
  }
  printf("bad=%d\n", bad); return bad != 0;
}

C
  )

;; 比较交换循环: 窗口跨两个基本块 (ldaxr; cmp; b.ne 出窗口 | stlxr; cbnz 回到 retry)
(define cas-loop-source
  (framed "cas2" "aapcs64"
          (list "  mov x.p, x0" "  mov x.exp, x1" "  add x.new, x1, #7" "  mov x.n, #3"
                (rng 26 (lambda (i) (format "  add x.h~a, x1, #~a" i (add1 i))))
                "loop:"
                (rng 26 (lambda (i) (format "  eor x.h~a, x.h~a, x.h~a" i i (modulo (add1 i) 26))))
                "  subs x.n, x.n, #1"
                "  b.ne loop"
                "retry:"
                "  ldaxr x.old, [x.p]"
                "  cmp x.old, x.exp"
                "  b.ne fail"
                "  stlxr w.s, x.new, [x.p]"
                "  cbnz w.s, retry"
                "  mov x.r, #1"
                "  b done"
                "fail:"
                "  clrex"
                "  mov x.r, #0"
                "done:"
                "  mov x.d, x.r"
                (rng 26 (lambda (i) (format "  add x.d, x.d, x.h~a" i)))
                "  mov x0, x.d")))

(define cas-loop-c #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t cas2(uint64_t *p, uint64_t b);
static uint64_t ref(uint64_t x1) {
  uint64_t h[26]; for (int i = 0; i < 26; i++) h[i] = x1 + i + 1;
  for (int k = 0; k < 3; k++) for (int i = 0; i < 26; i++) h[i] ^= h[(i + 1) % 26];
  uint64_t d = 0; for (int i = 0; i < 26; i++) d += h[i]; return d;
}
static uint64_t cell __attribute__((aligned(16)));
int main(void) {
  int bad = 0;
  for (uint64_t b = 0; b < 2000; b++) {
    int hit = (b % 3) != 0;
    cell = hit ? b : b + 1;
    uint64_t r = cas2(&cell, b);
    if (r != ref(b) + hit || cell != (hit ? b + 7 : b + 1)) bad++;
  }
  printf("bad=%d\n", bad); return bad != 0;
}

C
  )

;; 窗口里同时要用 30 个值 (审查的 llsc.asm): 放不下, 报错
(define llsc-pressure-source
  (framed "llsc" "aapcs64"
          (list "  mov x.p, x0"
                (rng 30 (lambda (i) (format "  add x.a~a, x1, #~a" i (add1 i))))
                "retry:"
                "  ldaxr x.old, [x.p]"
                "  add x.t0, x.old, x.a0"
                (rng 29 (lambda (i) (format "  add x.t~a, x.t~a, x.a~a" (add1 i) i (add1 i))))
                "  stlxr w.s, x.t29, [x.p]"
                "  cbnz w.s, retry"
                "  mov x0, x.old")))

;; CASP: <Xs>, <X(s+1)> 与 <Xt>, <X(t+1)> 须是偶数起始的连号寄存器 (审查的 casp.asm)
(define casp-source
  (frameless "cp"
             (list "  mov x.p, x0"
                   "  add x.e0, x1, #1" "  add x.e1, x1, #2"
                   "  add x.n0, x2, #3" "  add x.n1, x2, #4"
                   "  casp x.e0, x.e1, x.n0, x.n1, [x.p]"
                   "  add x0, x.e0, x.e1")))

;; x0-x15 在 casp 处都被占用: 对只能取 x19 之后; 颜色 16、17 是 x19、x20 (x16-x18
;; 不可分配), 颜色连号而寄存器号是奇数起始
(define casp-high-source
  (lines ".text" ".asmp.function cp2 abi=aapcs64 export" "cp2:"
         "  .save all"
         "  mov x.p, x0"
         "  add x.e0, x1, #1" "  add x.e1, x1, #2"
         "  add x.n0, x2, #3" "  add x.n1, x2, #4"
         (rng 13 (lambda (i) (format "  add x~a, x1, #~a" (+ i 3) (+ i 3))))
         "  casp x.e0, x.e1, x.n0, x.n1, [x.p]"
         "  add x.r, x.e0, x.e1, lsl #1"
         (rng 13 (lambda (i) (format "  add x.r, x.r, x~a" (+ i 3))))
         "  add x.r, x.r, x1"
         "  add x.r, x.r, x2"
         "  mov x0, x.r"
         "  .restore all"
         "  ret"
         ".asmp.end_function"))

(define casp-c #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t cp(uint64_t *p, uint64_t a, uint64_t b);
uint64_t cp2(uint64_t *p, uint64_t a, uint64_t b);
static uint64_t m[2] __attribute__((aligned(16)));
int main(void) {
  int bad = 0;
  for (uint64_t a = 0; a < 1000; a++) {
    uint64_t b = a * 7 + 1; int hit = (a % 3) != 0;
    m[0] = hit ? a + 1 : a; m[1] = a + 2;
    uint64_t o0 = m[0], o1 = m[1];
    if (cp(m, a, b) != o0 + o1) bad++;
    if (hit ? (m[0] != b + 3 || m[1] != b + 4) : (m[0] != o0 || m[1] != o1)) bad++;
    m[0] = hit ? a + 1 : a; m[1] = a + 2;
    o0 = m[0]; o1 = m[1];
    uint64_t want = o0 + 2 * o1 + a + b;
    for (uint64_t i = 3; i <= 15; i++) want += a + i;
    if (cp2(m, a, b) != want) bad++;
    if (hit ? (m[0] != b + 3 || m[1] != b + 4) : (m[0] != o0 || m[1] != o1)) bad++;
  }
  printf("bad=%d\n", bad); return bad != 0;
}

C
  )

;; 输出里各 casp 的四个寄存器号
(define (casp-registers asm)
  (for/list ([m (in-list (regexp-match* #px"casp x(\\d+), x(\\d+), x(\\d+), x(\\d+)" asm
                                        #:match-select cdr))])
    (map string->number m)))

;; ldaxr 与 stlxr 之间的指令文本
(define (window-lines asm)
  (define ls (string-split asm "
"))
  (define from (index-where ls (lambda (l) (regexp-match? #rx"ldaxr" l))))
  (define to (index-where ls (lambda (l) (regexp-match? #rx"stlxr" l))))
  (take (drop ls (add1 from)) (- to from 1)))

;; ------------------------------------------------------------
;; 测试
;; ------------------------------------------------------------

(define spill-tests
  (test-suite
   "溢出 (真实流水线, 本机运行)"

   (test-case "FPR 溢出: 临时寄存器不覆盖活值"
     (run-native-case (list fpress-source) fpress-c))

   (test-case "GPR 溢出: 用户持有的 x16 不被溢出临时覆盖"
     (run-native-case (list x16live-source) (gpr-press-c "x16live" "b + 99")))

   (test-case "GPR 溢出: ABI 允许分配 x16/x17 时临时寄存器不与之冲突"
     (run-native-case (list omul-source) (gpr-press-c "wrap" "0") #:extra-asm (list omul-wrap-asm)))

   (test-case "溢出区不与用户 FP 相对的本地区重叠"
     (run-native-case (list fp-local-source) (gpr-press-c "fploc" "b")))

   (test-case "溢出区不与用户 SP 相对的本地区重叠"
     (run-native-case (list sp-local-source) (gpr-press-c "sploc" "b")))

   (test-case "建帧前分配的用户区按 sp 存取: 溢出区放在帧记录之上"
     (run-native-case (list gcc-frame-source) (gpr-press-c "gcc32" "b")))

   (test-case "建帧前分配的用户区按 sp 存取: 溢出区放在 .save 与用户区之间"
     (run-native-case (list save-sub-source) (gpr-press-c "savesub" "b")))

   (test-case "同上加 .alloca: 尾声从 x29 复原 sp 越过用户区与溢出区"
     (run-native-case (list save-sub-alloca-source) (gpr-press-c "salloca" "b")))

   ;; 原先两种位置都错位, 报「溢出区无处可放」。溢出区在入口预留之后 (docs/frame-ir-design.md 4.2):
   ;; 自己帧里的 [sp, #16] 不变, 读栈传参数的 [x29, #32] 加上溢出区的大小
   (test-case "建帧前的用户区按 sp 存取且按 x29 读栈传参数: 溢出区在入口预留"
     (define asm (assemble-text stack-arg-source))
     (check-true (regexp-match? #px"(?m:^\\s*ldr\\s+x2, \\[x29, #(?!32\\])[0-9]+\\])" asm) asm)
     (run-native-case (list stack-arg-source) stack-arg-c))

   ;; 预留在帧记录压栈之前: CFA 偏移先是预留量 S, 压栈后 S + 32, 建帧后按 x29, 弹出帧记录后
   ;; 回到 sp + S, 还回后 0
   (test-case "帧记录之上的溢出区: CFA 先算预留量再算压栈"
     (define asm (assemble-text gcc-frame-source #:cfi? #t))
     (define ls (map string-trim (string-split asm "\n")))
     (define s (string->number (cadr (or (for/or ([l (in-list ls)]) (regexp-match #px"^sub sp, sp, #([0-9]+)$" l))
                                         '(#f "0")))))
     (check-true (positive? s) asm)
     (check-equal? (filter (lambda (l) (regexp-match? #rx"^\\.cfi_def_cfa" l)) ls)
                   (list ".cfi_def_cfa sp, 0" (format ".cfi_def_cfa_offset ~a" s)
                         (format ".cfi_def_cfa_offset ~a" (+ s 32)) (format ".cfi_def_cfa w29, ~a" (+ s 32))
                         (format ".cfi_def_cfa sp, ~a" s) ".cfi_def_cfa_offset 0")
                   asm))

   (test-case "帧指针建立之前定义的值不溢出"
     (define asm (assemble-text early-def-source))
     (define before-fp (car (string-split asm "mov x29, sp")))
     (check-false (regexp-match? #rx"str [xq][0-9]+, \\[x29" before-fp) before-fp)
     (run-native-case (list early-def-source) (gpr-press-c "early" "b + 5")))

   (test-case "无帧指针: GPR 溢出到 FPR, 不与同轮着色的 FPR 值冲突"
     (run-native-case (list neon-source) neon-c))

   (test-case "无帧指针且跨调用: 报错而非放进会被被调方改写的 FPR"
     (check-exn #rx"函数 cr 需要 spill 2 个 GPR 寄存器:\n  - 没有建立栈帧"
                (lambda () (assemble-text call-without-frame-source))))

   (test-case "无帧指针的 FPR 溢出: 报错"
     (check-exn #rx"函数 fnoframe 的 [0-9]+ 个 FPR 值需要溢出, 须先建立帧"
                (lambda () (assemble-text fpr-without-frame-source))))

   (test-case "madd 的三个源都溢出"
     (run-native-case (list madd-source) madd-c))

   (test-case "溢出区超过 256 字节"
     (run-native-case (list many-source) many-c))

   (test-case "CASP 的寄存器对是偶数起始的连号寄存器"
     (for ([src (list casp-source casp-high-source)])
       (define regs (casp-registers (assemble-text src)))
       (check-equal? (length regs) 1)
       (match-define (list s s1 t t1) (car regs))
       (check-true (and (even? s) (= s1 (add1 s)) (even? t) (= t1 (add1 t)))
                   (format "casp x~a, x~a, x~a, x~a" s s1 t t1)))
     (run-native-case (list casp-source casp-high-source) casp-c))

   (test-case "LL/SC 窗口里引用的值不溢出, 窗口内没有访存"
     (define body (window-lines (assemble-text cas-source)))
     (check-false (ormap (lambda (l) (regexp-match? #rx"(ldr|str|ldp|stp)" l)) body)
                  (format "window: ~a" body))
     (run-native-case (list cas-source) cas-c))

   (test-case "比较交换循环: 跨基本块的窗口内没有访存"
     (define body (window-lines (assemble-text cas-loop-source)))
     (check-false (ormap (lambda (l) (regexp-match? #rx"(ldr|str|ldp|stp)" l)) body)
                  (format "window: ~a" body))
     (run-native-case (list cas-loop-source) cas-loop-c))

   (test-case "LL/SC 窗口里同时要用的值放不下: 报错"
     (check-exn #rx"函数 llsc: 寄存器不够, [a-z0-9]+ 要溢出, 但它在独占窗口内被引用"
                (lambda () (assemble-text llsc-pressure-source))))))

(module+ main
  (void (run-tests spill-tests)))

(module+ test
  (void (run-tests spill-tests)))
