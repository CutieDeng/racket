#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
(require "support/native.rkt")   ; 本机测试的共用辅助 (评审 3 S-10)

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path)

(require (only-in "../assembler/component/assemble.rkt" assemble as-options default-as-options))   ; in-process 汇编

(define-runtime-path abi-config-repo "../config/abi.rktd")

;; 仓库的 ABI 配置加测试专用的 x16ok: 可分配 x16/x17 且没有 fixed 寄存器 (omul 一类把 x0
;; 定为 never-change, 不能调用 aapcs64 函数; docs/abi-contract.md)
(define abi-config-source
  (let ([f (make-temporary-file "asmp-abi-~a.rktd")])
    (call-with-output-file f #:exists 'truncate/replace
      (lambda (o)
        (display (file->string abi-config-repo) o)
        (display "\n(x16ok\n  (gpr (num-regs 31) (banned #x40000) (preserved #x7FE00000) (args 0 1 2 3 4 5 6 7) (return 0))\n  (fpr (num-regs 32) (banned #xFF00) (preserved #x0) (args 0 1 2 3 4 5 6 7) (return 0 1))\n  (pred (num-regs 16) (banned #x0) (preserved #x0) (args 0 1 2 3) (return 0 1 2 3))\n  (special-regs (sp 31) (fp 29) (lr 30) (platform 18)))\n" o)
        ;; v8-v15 保 128 位的契约 (评审 2 S-7)
        (display "\n(wide128\n  (extends aapcs64)\n  (fpr (num-regs 32) (banned #x0) (preserved #xFF00) (saved-width 128)))\n" o)
        ;; v8-v31 都要保住的契约 (评审 2 S-7: 溢出临时寄存器不能取 v16 以上)
        (display "\n(keephi\n  (gpr (num-regs 31) (banned #x70000) (preserved #x7FF80000) (args 0 1 2 3 4 5 6 7) (return 0))\n  (fpr (num-regs 32) (banned #x0) (preserved #xFFFFFF00) (args 0 1 2 3 4 5 6 7) (return 0 1))\n  (pred (num-regs 16) (banned #x0) (preserved #x0) (args 0 1 2 3) (return 0 1 2 3)))\n" o)
        ;; x16/x17 要保住且可分配的契约 (评审 3 R-8: 溢出代码用它们作临时寄存器)
        (display "\n(p16\n  (gpr (num-regs 31) (banned #x40000) (preserved #x7FF30000) (args 0 1 2 3 4 5 6 7) (return 0))\n  (fpr (num-regs 32) (banned #x0) (preserved #xFF00) (args 0 1 2 3 4 5 6 7) (return 0 1))\n  (pred (num-regs 16) (banned #x0) (preserved #x0) (args 0 1 2 3) (return 0 1 2 3)))\n" o)))
    f))

;; ============================================================
;; 溢出重写 native 测试 (评审 1 R5-1/R5-2/R5-3)
;; ============================================================
;; 寄存器压力超出可分配寄存器数, 逼出溢出, 产物与 C 参考逐值比对:
;;   - FPR 溢出: 临时寄存器 (v16 起) 不能也分给仍活着的 FPR 虚拟寄存器
;;   - 无帧时 GPR 溢出到 NEON 寄存器: 落脚的 d 寄存器不能是分给 FPR 虚拟寄存器的
;;   - 重物化: 两条路径各自 movz 的值不能重放成一串
;; 程序取自评审 1 的复现 (scratchpad review-5/t 的 gen_fpr/gen_neon/gen_remat 与
;; h_fpr.c/h_neon.c/h_remat.c)。

;; n 个 128 位值同时存活, 加权和: s = v[n-1] + v[n-2]; s = s*2 + v[i] (i 从 n-3 到 0)
(define (fpr-source n save)
  (string-append
   (format ".asmp.function vf abi=aapcs64 export\nvf:\n  .save ~a\n  mov fp, sp\n" save)
   (string-append* (for/list ([i n]) (format "  ldr q.v~a, [x0, #~a]\n" i (* 16 i))))
   (format "  add v.s.4s, v.v~a.4s, v.v~a.4s\n" (- n 1) (- n 2))
   (string-append*
    (for/list ([i (in-range (- n 3) -1 -1)])
      (format "  shl v.s.4s, v.s.4s, #1\n  add v.s.4s, v.s.4s, v.v~a.4s\n" i)))
   (format "  str q.s, [x1]\n  .restore ~a\n  ret\n.asmp.end_function\n" save)))

(define (fpr-harness n)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
#define N ~a
void vf(const uint32_t *in, uint32_t *out);
int main(void){
  uint32_t in[N*4], out[4], want[4]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  for(int t=0;t<2000;t++){
    for(int i=0;i<N*4;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=(uint32_t)s; }
    for(int l=0;l<4;l++){ uint32_t a = in[(N-1)*4+l] + in[(N-2)*4+l];
      for(int i=N-3;i>=0;i--) a = (a<<1) + in[i*4+l]; want[l]=a; }
    vf(in,out);
    for(int l=0;l<4;l++) if(out[l]!=want[l]){ if(bad<3) fprintf(stderr,"lane %d got %x want %x\n",l,out[l],want[l]); bad++; }
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
          n))

;; n 个 GPR 值做 3 轮 madd 链 (无帧: GPR 溢出到 NEON 寄存器), 同时 nv 个 FPR 值
(define (neon-source n nv)
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (string-append
   (p ".asmp.function gf abi=aapcs64 export") (p "gf:") (p "  .save all")
   (p "  mov x.p, x0") (p "  mov x.o, x1") (p "  mov x.vp, x2")
   (string-append* (for/list ([i nv]) (p "  ldr q.v~a, [x.vp, #~a]" i (* 16 i))))
   (string-append* (for/list ([i (in-range 0 n 2)]) (p "  ldp x.a~a, x.a~a, [x.p, #~a]" i (add1 i) (* 8 i))))
   (p "  mov x.k, #3") (p "loop:")
   (string-append*
    (for/list ([i n])
      (string-append
       (p "  madd x.t, x.a~a, x.a~a, x.a~a" (modulo (+ i 1) n) (modulo (+ i 2) n) (modulo (+ i 3) n))
       (p "  add x.a~a, x.a~a, x.t, lsl #1" i i))))
   (p "  subs x.k, x.k, #1") (p "  b.ne loop")
   (string-append* (for/list ([i (in-range 0 n 2)]) (p "  stp x.a~a, x.a~a, [x.o, #~a]" i (add1 i) (* 8 i))))
   (p "  add v.s.4s, v.v0.4s, v.v1.4s")
   (string-append* (for/list ([i (in-range 2 nv)]) (string-append (p "  shl v.s.4s, v.s.4s, #1") (p "  add v.s.4s, v.s.4s, v.v~a.4s" i))))
   (p "  str q.s, [x.vp]") (p "  .restore all") (p "  ret") (p ".asmp.end_function")))

(define (neon-harness n nv)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
#define N ~a
#define NV ~a
void gf(const uint64_t *in, uint64_t *out, uint32_t *v);
int main(void){
  uint64_t in[N], out[N], a[N]; uint32_t v[NV*4], want[4]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  for(int t=0;t<2000;t++){
    for(int i=0;i<N;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=s; a[i]=s; }
    for(int i=0;i<NV*4;i++){ s^=s<<13; s^=s>>7; s^=s<<17; v[i]=(uint32_t)s; }
    for(int k=0;k<3;k++) for(int i=0;i<N;i++){ uint64_t tt = a[(i+1)%N]*a[(i+2)%N] + a[(i+3)%N]; a[i] += tt<<1; }
    for(int l=0;l<4;l++){ uint32_t x = v[l] + v[4+l]; for(int i=2;i<NV;i++) x = (x<<1) + v[i*4+l]; want[l]=x; }
    gf(in,out,v);
    for(int i=0;i<N;i++) if(out[i]!=a[i]){ if(bad<3) fprintf(stderr,"gpr i=%d got %llx want %llx\n",i,(unsigned long long)out[i],(unsigned long long)a[i]); bad++; }
    for(int l=0;l<4;l++) if(v[l]!=want[l]){ if(bad<3) fprintf(stderr,"fpr lane %d got %x want %x\n",l,v[l],want[l]); bad++; }
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
          n nv))

;; n 个 GPR 值做 3 轮 madd 链 (gen_gpr): 函数 ABI、保存方式、手写序言、FP 相对局部量可选
;; 评审 2: mid-save? 在循环之后插一段中途的 .save x2 / .restore x2 (R-9; 第三个参数 x2,
;; gpr-harness #:mid-save?); late-frame? 把建帧放在 mov x.p, x0 / mov x.o, x1 之后 (R-11);
;; fp-computed? 用 sub x.b, x29, #32 算出的指针在 x29 之下存输出指针, 最后读回来用 (R-12);
;; vsave? 在循环之后 .save x.t / .restore x.t 一个虚拟寄存器 (R-19; gpr-harness #:mid-save 'virt)
(define (gpr-source n #:name [name "gf"] #:abi [abi "aapcs64"] #:export? [export? #t]
                    #:save [save "all"] #:manual? [manual? #f] #:fp-local? [fp-local? #f]
                    #:frame [frame "mov fp, sp"] #:alloca? [alloca? #f]
                    #:mid-save? [mid-save? #f] #:late-frame? [late-frame? #f] #:fp-computed? [fp-computed? #f]
                    #:vsave? [vsave? #f] #:frame-record? [frame-record? #f])
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (define out (if fp-computed? "x.oc" "x.o"))
  (string-append
   (p ".asmp.function ~a abi=~a~a" name abi (if export? " export" "")) (p "~a:" name)
   (cond
     [manual?
      (string-append (p "  stp x29, x30, [sp, #-16]!") (p "  mov x29, sp")
                     (string-append* (for/list ([i (in-range 19 29 2)]) (p "  stp x~a, x~a, [sp, #-16]!" i (add1 i)))))]
     ;; 手写帧记录之后再 .save (评审 3 R-3/R-15)
     [frame-record? (string-append (p "  stp x29, x30, [sp, #-16]!") (p "  mov x29, sp") (p "  .save ~a" save))]
     [else (string-append (p "  .save ~a" save) (if late-frame? "" (p "  ~a" frame)))])
   (p "  mov x.p, x0") (p "  mov x.o, x1")
   (if late-frame? (p "  ~a" frame) "")
   (if fp-computed?
       (string-append (p "  sub sp, sp, #32") (p "  sub x.b, x29, #32")
                      (p "  stp x.o, x.o, [x.b]") (p "  stp x.o, x.o, [x.b, #16]"))
       "")
   (if alloca? (string-append (p "  mov x9, #64") (p "  .alloca x9") (p "  str x.o, [sp]")) "")
   (if fp-local? (string-append (p "  sub sp, sp, #16") (p "  str x1, [x29, #-8]")) "")
   (string-append* (for/list ([i (in-range 0 n 2)]) (p "  ldp x.a~a, x.a~a, [x.p, #~a]" i (add1 i) (* 8 i))))
   (p "  mov x.k, #3") (p "loop:")
   (string-append*
    (for/list ([i n])
      (string-append
       (p "  madd x.t, x.a~a, x.a~a, x.a~a" (modulo (+ i 1) n) (modulo (+ i 2) n) (modulo (+ i 3) n))
       (p "  add x.a~a, x.a~a, x.t, lsl #1" i i))))
   (p "  and x.idx, x.a0, #7") (p "  ldr x.m, [x.p, x.idx, lsl #3]") (p "  eor x.a1, x.a1, x.m")
   (p "  subs x.k, x.k, #1") (p "  b.ne loop")
   (if mid-save?
       (string-append (p "  .save x2") (p "  mov x2, #77") (p "  add x.a2, x.a2, x2") (p "  .restore x2")
                      (p "  add x.a3, x.a3, x2"))
       "")
   (if vsave?
       (string-append (p "  mov x.t, x2") (p "  .save x.t") (p "  add x.t, x.t, #77") (p "  add x.a2, x.a2, x.t")
                      (p "  .restore x.t") (p "  add x.a3, x.a3, x.t"))
       "")
   (if fp-computed?
       (string-append (p "  ldp x.r1, x.r2, [x.b]") (p "  ldp x.r3, x.r4, [x.b, #16]")
                      (p "  eor x.r5, x.r1, x.r2") (p "  eor x.r3, x.r3, x.r4") (p "  orr x.r5, x.r5, x.r3")
                      (p "  add x.oc, x.r5, x.r1"))
       "")
   (string-append* (for/list ([i (in-range 0 n 2)]) (p "  stp x.a~a, x.a~a, [~a, #~a]" i (add1 i) out (* 8 i))))
   (if fp-computed? (p "  add sp, sp, #32") "")
   (if fp-local?
       (string-append (p "  ldr x.oo, [x29, #-8]") (p "  ldr x.q, [x.oo]") (p "  str x.q, [x.oo]")
                      (p "  add sp, sp, #16"))
       "")
   (cond
     [manual?
      (string-append (string-append* (for/list ([i (in-range 27 18 -2)]) (p "  ldp x~a, x~a, [sp], #16" i (add1 i))))
                     (p "  ldp x29, x30, [sp], #16"))]
     [frame-record? (string-append (p "  .restore ~a" save) (p "  ldp x29, x30, [sp], #16"))]
     [else (p "  .restore ~a" save)])
   (p "  ret") (p ".asmp.end_function")))

;; 评审 3 R-7: wideargs 与 omul 的 x19-x30、v8-v15 禁用且要保住 (自己不分配, 对调用方不变)。
;; .save all 原先按有效 ABI 的可分配 ∩ preserved 收, 不收禁用的: fw 调 naked 的 h (改 x19、
;; x20、v8)、fo 手写 movi v8 时不存, 返回后调用方的值已变
(define banned-kept-source
  (string-append
   ".asmp.function h abi=naked\nh:\n  mov x19, #0x5a\n  mov x20, #0x5a\n  movi v8.16b, #0x5a\n  ret\n.asmp.end_function\n"
   ".asmp.function fw abi=wideargs export\nfw:\n  .save all\n  mov fp, sp\n  bl h\n  .restore all\n  ret\n.asmp.end_function\n"
   ".asmp.function fo abi=omul export\nfo:\n  .save all\n  mov fp, sp\n  movi v8.16b, #0x5a\n  .restore all\n  ret\n.asmp.end_function\n"))

;; 调用前把 x19、x20、d8 设成定值, 返回被改了的个数
(define banned-kept-harness #<<C
#include <stdint.h>
#include <stdio.h>
void fw(void); void fo(void);
__attribute__((naked)) uint64_t keep3(void (*f)(void)) {
  __asm__ volatile("stp x29, x30, [sp, #-48]!\n mov x29, sp\n stp x19, x20, [sp, #16]\n str d8, [sp, #32]\n"
                   "movz x19, #0x1919\n movz x20, #0x2020\n movz x9, #0x0808\n fmov d8, x9\n blr x0\n"
                   "mov x0, #0\n movz x9, #0x1919\n cmp x19, x9\n cinc x0, x0, ne\n"
                   "movz x9, #0x2020\n cmp x20, x9\n cinc x0, x0, ne\n"
                   "fmov x10, d8\n movz x9, #0x0808\n cmp x10, x9\n cinc x0, x0, ne\n"
                   "ldp x19, x20, [sp, #16]\n ldr d8, [sp, #32]\n ldp x29, x30, [sp], #48\n ret");
}
int main(void){
  uint64_t a = keep3(fw), b = keep3(fo);
  printf("fw=%llu fo=%llu\n", (unsigned long long)a, (unsigned long long)b);
  return (a | b) != 0;
}

C
  )

;; 评审 3 R-8: gf 经 call16 调用, call16 调用前把 x16/x17 设成定值, 返回后查
(define (keep16-harness n)
  (define wrapper-c
    (string-append
     "__attribute__((naked)) uint64_t call16(const uint64_t *in, uint64_t *out, uint64_t x2) {\n"
     ;; p16 的 preserved (#x7FF30000) 不含 x19, gf 改写它而不保存; C 调用方按 AAPCS64 认为 x19 不变,
     ;; 所以包装替它保住 x19。原先没保: macOS 的 clang 没把跨调用的值放在 x19, Linux 的 clang 17
     ;; 把 bad 放在 x19, 结果被改
     "  __asm__ volatile(\"stp x29, x30, [sp, #-48]!\\n mov x29, sp\\n stp x16, x17, [sp, #16]\\n str x19, [sp, #32]\\n"
     " movz x16, #0x1616\\n movz x17, #0x1717\\n bl _gf\\n"
     " mov x0, #0\\n movz x9, #0x1616\\n cmp x16, x9\\n cinc x0, x0, ne\\n"
     " movz x9, #0x1717\\n cmp x17, x9\\n cinc x0, x0, ne\\n"
     " ldp x16, x17, [sp, #16]\\n ldr x19, [sp, #32]\\n ldp x29, x30, [sp], #48\\n ret\");\n}\n"))
  (string-replace
   (string-replace (gpr-harness n) "int main(void){" (string-append wrapper-c "int main(void){"))
   "    gf(in,out,5);\n"
   "    if(call16(in,out,5)){ if(bad<3) fprintf(stderr,\"x16/x17 changed\\n\"); bad++; }\n"))

;; 评审 3 R-14: keephi 保住 v8-v31 (低 64 位); vf 经 keepv 调用, 调用前把 d16-d31 设成定值,
;; 返回后查
(define (keephi-fpr-harness n)
  (define (asm-line str) (string-append " " str "\\n"))
  (define body
    (string-append*
     (append
      (list (asm-line "stp x29, x30, [sp, #-144]!") (asm-line "mov x29, sp"))
      (for/list ([i (in-range 0 16 2)])
        (asm-line (format "stp d~a, d~a, [sp, #~a]" (+ 16 i) (+ 17 i) (+ 16 (* 8 i)))))
      (for/list ([i 16])
        (string-append (asm-line (format "movz x9, #~a" (+ #x1600 i))) (asm-line (format "fmov d~a, x9" (+ 16 i)))))
      (list (asm-line "bl _vf") (asm-line "mov x0, #0"))
      (for/list ([i 16])
        (string-append (asm-line (format "fmov x10, d~a" (+ 16 i))) (asm-line (format "movz x9, #~a" (+ #x1600 i)))
                       (asm-line "cmp x10, x9") (asm-line "cinc x0, x0, ne")))
      (for/list ([i (in-range 0 16 2)])
        (asm-line (format "ldp d~a, d~a, [sp, #~a]" (+ 16 i) (+ 17 i) (+ 16 (* 8 i)))))
      (list (asm-line "ldp x29, x30, [sp], #144") (asm-line "ret")))))
  (define wrapper-c
    (string-append "__attribute__((naked)) uint64_t keepv(const uint32_t *in, uint32_t *out) {\n  __asm__ volatile(\""
                   body "\");\n}\n"))
  (string-replace
   (string-replace (fpr-harness n) "int main(void){" (string-append wrapper-c "int main(void){"))
   "    vf(in,out);\n"
   "    if(keepv(in,out)){ if(bad<3) fprintf(stderr,\"d16-d31 changed\\n\"); bad++; }\n"))

;; 评审 3 R-9: 建帧前用户 sub sp 大, 中途的 .save x2, x3 按 [x29, #off - f] 存取, 偏移超出
;; stp/ldp 的范围 (原先照写 stp x2, x3, [x29, #1040], 汇编器拒)。k 条 sub sp, sp, #step
(define (mid-save-far-source k step)
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (string-append
   (p ".asmp.function mf abi=aapcs64 export") (p "mf:") (p "  .save all")
   (string-append* (for/list ([_ k]) (p "  sub sp, sp, #~a" step)))
   (p "  mov fp, sp") (p "  mov x.p, x0")
   (p "  .save x2, x3") (p "  mov x2, #5") (p "  mov x3, #6") (p "  add x.s, x2, x3") (p "  .restore x2, x3")
   (p "  add x.s, x.s, x2") (p "  add x.s, x.s, x3") (p "  str x.s, [x.p]")
   (string-append* (for/list ([_ k]) (p "  add sp, sp, #~a" step)))
   (p "  .restore all") (p "  ret") (p ".asmp.end_function")))

(define mid-save-far-harness #<<C
#include <stdint.h>
#include <stdio.h>
void mf(uint64_t *p, uint64_t x1, uint64_t x2, uint64_t x3);
int main(void){ uint64_t r = 0; mf(&r, 0, 100, 1000); printf("r=%llu\n", (unsigned long long)r); return r != 1111; }

C
  )

;; 评审 3 U-2: 函数内的分支表 (adr Ltab; add; br)。原先 br 没有后继, 只在表的分支块里用的 x.v
;; 在 br 之前被当成死值, 与表基址 x.t 分到同一个寄存器; 表项 b Lc0、b Lc1 输出时被删
(define jump-table-source
  ".asmp.function f export\nf:\n  ldr x.v, [x1]\n  adr x.t, Ltab\n  add x.t, x.t, x2, lsl #2\n  br x.t\nLtab:\n  b Lc0\n  b Lc1\nLc0:\n  add x0, x.v, #1\n  ret\nLc1:\n  add x0, x.v, #2\n  ret\n.asmp.end_function\n")

(define jump-table-harness #<<C
#include <stdio.h>
#include <stdint.h>
extern uint64_t f(uint64_t a, uint64_t *p, uint64_t idx);
int main(void){ uint64_t v = 1000; uint64_t r0 = f(0, &v, 0), r1 = f(0, &v, 1);
  printf("r0=%llu r1=%llu\n", (unsigned long long)r0, (unsigned long long)r1); return !(r0 == 1001 && r1 == 1002); }

C
  )

;; 评审 3 V-2: 普通标号写法 (.globl fact / fact:) 的递归 bl fact 原先写成 bl Lfact$fact (从不输出)
(define self-call-source
  ".text\n.globl fact\nfact:\n    .asmp.save x19, x30\n    mov x19, x0\n    cmp x0, #1\n    b.ls 1f\n    sub x0, x0, #1\n    bl fact\n    mul x0, x0, x19\n    b 2f\n1:\n    mov x0, #1\n2:\n    .asmp.restore x19, x30\n    ret\n")

(define self-call-harness #<<C
#include <stdio.h>
long fact(long);
int main(void){ long r = fact(5); printf("fact(5)=%ld\n", r); return r != 120; }

C
  )

;; 评审 3 R-5: .save all 之前 9 条语句 (入口建帧原先要求 .save 在入口块前 8 条、mov fp, sp 在前
;; 16 条), x29 分给了虚拟寄存器, .alloca 的尾声 mov sp, x29 读到它的值 (exit 138)
(define (late-save-source)
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (string-append
   (p ".asmp.function gf abi=aapcs64 export") (p "gf:")
   (string-append* (for/list ([i 9]) (p "  add x.c~a, x0, #~a" i i)))
   (p "  .save all") (p "  mov fp, sp") (p "  mov x.p, x0") (p "  mov x.o, x1")
   (p "  mov x9, #64") (p "  .alloca x9") (p "  str x.o, [sp]")
   (string-append* (for/list ([i (in-range 0 20 2)]) (p "  ldp x.a~a, x.a~a, [x.p, #~a]" i (add1 i) (* 8 i))))
   (string-append* (for/list ([i 9]) (p "  add x.a0, x.a0, x.c~a" i)))
   (p "  mov x.k, #3") (p "loop:")
   (string-append*
    (for/list ([i 20])
      (string-append (p "  madd x.t, x.a~a, x.a~a, x.a~a" (modulo (+ i 1) 20) (modulo (+ i 2) 20) (modulo (+ i 3) 20))
                     (p "  add x.a~a, x.a~a, x.t, lsl #1" i i))))
   (p "  subs x.k, x.k, #1") (p "  b.ne loop") (p "  ldr x.o2, [sp]")
   (string-append* (for/list ([i (in-range 0 20 2)]) (p "  stp x.a~a, x.a~a, [x.o2, #~a]" i (add1 i) (* 8 i))))
   (p "  .restore all") (p "  ret") (p ".asmp.end_function")))

(define late-save-harness #<<C
#include <stdint.h>
#include <stdio.h>
#define N 20
void gf(const uint64_t *in, uint64_t *out);
int main(void){
  uint64_t in[N], out[N], a[N]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  for(int t=0;t<2000;t++){
    for(int i=0;i<N;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=s; a[i]=s; }
    for(int i=0;i<9;i++) a[0] += (uint64_t)in + i;
    for(int k=0;k<3;k++) for(int i=0;i<N;i++){ uint64_t tt = a[(i+1)%N]*a[(i+2)%N] + a[(i+3)%N]; a[i] += tt<<1; }
    gf(in,out);
    for(int i=0;i<N;i++) if(out[i]!=a[i]) bad++;
  }
  printf("bad=%ld/%d\n",bad,2000*N); return bad!=0;
}

C
  )

;; 评审 3 R-3/R-15: gf 经 callk 调用, callk 调用前把 x19-x28 设成定值, 返回后查 (gpr-harness 不查)
(define (keep-callee-harness n)
  (define (asm-line str) (string-append " " str "\\n"))
  (define body
    (string-append*
     (append
      (list (asm-line "stp x29, x30, [sp, #-96]!") (asm-line "mov x29, sp"))
      (for/list ([i (in-range 19 29 2)]) (asm-line (format "stp x~a, x~a, [sp, #~a]" i (add1 i) (+ 16 (* 8 (- i 19))))))
      (for/list ([i (in-range 19 29)]) (asm-line (format "movz x~a, #~a" i (+ #x1900 i))))
      (list (asm-line "bl _gf") (asm-line "mov x0, #0"))
      (for/list ([i (in-range 19 29)])
        (string-append (asm-line (format "movz x9, #~a" (+ #x1900 i))) (asm-line (format "cmp x~a, x9" i))
                       (asm-line "cinc x0, x0, ne")))
      (for/list ([i (in-range 19 29 2)]) (asm-line (format "ldp x~a, x~a, [sp, #~a]" i (add1 i) (+ 16 (* 8 (- i 19))))))
      (list (asm-line "ldp x29, x30, [sp], #96") (asm-line "ret")))))
  (define wrapper-c
    (string-append "__attribute__((naked)) uint64_t callk(const uint64_t *in, uint64_t *out, uint64_t x2) {\n  __asm__ volatile(\""
                   body "\");\n}\n"))
  (string-replace
   (string-replace (gpr-harness n) "int main(void){" (string-append wrapper-c "int main(void){"))
   "    gf(in,out,5);\n"
   "    if(callk(in,out,5)){ if(bad<3) fprintf(stderr,\"x19-x28 changed\\n\"); bad++; }\n"))

;; 评审 3 R-4: 两条路径各自 .restore all 再汇到共用的 ret 块。原先结尾 load! 按 "出口块里最后一个"
;; 判, ret 块里没有 load!, 只取全函数最后一个: 第一条路径的 .restore all 不释放保存区, 返回时 sp
;; 少加 (exit 139)
(define two-restores-source
  ".extern g\n.asmp.function f abi=aapcs64 export\nf:\n  .save all\n  mov fp, sp\n  mov x.p, x0\n  bl g\n  cbz x.p, La\n  add x.r, x.p, #1\n  mov x0, x.r\n  .restore all\n  b Lret\nLa:\n  mov x0, #100\n  .restore all\nLret:\n  ret\n.asmp.end_function\n")

(define two-restores-harness #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t f(uint64_t); void g(void){}
int main(void){ long bad = 0;
  for (int i = 0; i < 1000; i++) { if (f(5) != 6) bad++; if (f(0) != 100) bad++; }
  printf("bad=%ld\n", bad); return bad != 0; }

C
  )

;; 评审 3 R-2: 手写尾声 ldp x29, x30, [sp], #16 之后还用 x.keep。原先拆帧点只认 .restore, x.keep 照常
;; 溢出, 弹栈之后按调用方的 x29 装载 (exit 139)
(define (hand-epilogue-source)
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (string-append
   (p ".asmp.function gf abi=aapcs64 export") (p "gf:")
   (p "  stp x29, x30, [sp, #-16]!") (p "  mov x29, sp") (p "  mov x.p, x0") (p "  mov x.o, x1")
   (string-append* (for/list ([i (in-range 0 20 2)]) (p "  ldp x.a~a, x.a~a, [x.p, #~a]" i (add1 i) (* 8 i))))
   (p "  ldr x.keep, [x.p, #160]") (p "  mov x.k, #3") (p "loop:")
   (string-append*
    (for/list ([i 20])
      (string-append (p "  madd x.t, x.a~a, x.a~a, x.a~a" (modulo (+ i 1) 20) (modulo (+ i 2) 20) (modulo (+ i 3) 20))
                     (p "  add x.a~a, x.a~a, x.t, lsl #1" i i))))
   (p "  subs x.k, x.k, #1") (p "  b.ne loop")
   (string-append* (for/list ([i (in-range 0 20 2)]) (p "  stp x.a~a, x.a~a, [x.o, #~a]" i (add1 i) (* 8 i))))
   (p "  ldp x29, x30, [sp], #16") (p "  str x.keep, [x.o, #160]") (p "  ret") (p ".asmp.end_function")))

(define hand-epilogue-harness #<<C
#include <stdint.h>
#include <stdio.h>
#define N 20
void gf(const uint64_t *in, uint64_t *out);
int main(void){
  uint64_t in[N+1], out[N+1], a[N]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  for(int t=0;t<2000;t++){
    for(int i=0;i<=N;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=s; if(i<N) a[i]=s; }
    for(int k=0;k<3;k++) for(int i=0;i<N;i++){ uint64_t tt = a[(i+1)%N]*a[(i+2)%N] + a[(i+3)%N]; a[i] += tt<<1; }
    out[N]=0; gf(in,out);
    for(int i=0;i<N;i++) if(out[i]!=a[i]) bad++;
    if(out[N]!=in[N]) bad++;
  }
  printf("bad=%ld/%d\n",bad,2000*(N+1)); return bad!=0;
}

C
  )

;; 评审 3 F-7: .frame 480 的保存区 512 字节, 原先尾声折成 ldp x29, x30, [sp], #512 (后变址只到 504);
;; .frame 8208 原先写 sub sp, sp, #8240 (立即数只有 12 位)。两个汇编器都拒
(define (big-frame-source n)
  (format ".extern g\n.asmp.function f abi=aapcs64 export\nf:\n  .save all\n  .frame ~a\n  mov x19, x0\n  bl g\n  add x0, x0, x19\n  .restore all\n  ret\n.asmp.end_function\n" n))

(define big-frame-harness #<<C
#include <stdio.h>
long f(long); long g(void) { return 5; }
int main(void){ long bad = 0; for (int i = 0; i < 100; i++) if (f(i) != i + 5) bad++; printf("bad=%ld\n", bad); return bad != 0; }

C
  )

;; aapcs64 包装: 被包的函数 (另一个 ABI) 可以改 x19-x28, 包装按 save 保存
(define (wrapper callee save)
  (format ".asmp.function gf abi=aapcs64 export\ngf:\n  .save ~a\n  mov fp, sp\n  bl ~a\n  .restore ~a\n  ret\n.asmp.end_function\n"
          save callee save))

(define all-callee-saved "x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30")

(define (gpr-harness n #:mid-save? [mid-save? #f])  ; #f | #t (.save x2) | 'virt (.save x.t)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
#define N ~a
#define MID ~a
void gf(const uint64_t *in, uint64_t *out, uint64_t x2);
int main(void){
  uint64_t in[N], out[N], a[N]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  for(int t=0;t<2000;t++){
    for(int i=0;i<N;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=s; a[i]=s; }
    for(int k=0;k<3;k++){
      for(int i=0;i<N;i++){ uint64_t tt = a[(i+1)%N]*a[(i+2)%N] + a[(i+3)%N]; a[i] += tt<<1; }
      uint64_t m = in[a[0]&7]; a[1]^=m;
    }
    if(MID == 1){ a[2] += 77; a[3] += 5; }
    if(MID == 2){ a[2] += 82; a[3] += 5; }
    gf(in,out,5);
    for(int i=0;i<N;i++) if(out[i]!=a[i]){ if(bad<3) fprintf(stderr,"t=%d i=%d got %llx want %llx\n",t,i,(unsigned long long)out[i],(unsigned long long)a[i]); bad++; }
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
          n (case mid-save? [(#f) 0] [(virt) 2] [else 1])))

;; CASP 的两对与 MUL 按 .H 元素的 Vm (V0-V15) 用虚拟寄存器, 压力下分配 (评审 1 R1-11)
(define casp-source
  (string-append
   ".asmp.function gf export\ngf:\n  .save all\n  mov fp, sp\n  mov x.p, x0\n"
   (string-append* (for/list ([i 20]) (format "  ldr x.t~a, [x.p, #~a]\n" i (+ 16 (* 8 i)))))
   "  ldp x.a, x.b, [x.p]\n  mov x.c, x1\n  mov x.d, x2\n"
   "  casp x.a, x.b, x.c, x.d, [x.p]\n  stp x.a, x.b, [x3]\n"
   (string-append* (for/list ([i 20]) (format "  str x.t~a, [x3, #~a]\n" i (+ 16 (* 8 i)))))
   "  .restore all\n  ret\n.asmp.end_function\n"))

(define casp-harness #<<C
#include <stdint.h>
#include <stdio.h>
void gf(uint64_t *mem, uint64_t c, uint64_t d, uint64_t *out);
int main(void){
  /* CASP 的地址须 16 字节对齐 (否则对齐异常): 原先没写, macOS 上碰巧对齐, Linux/clang 17 上 SIGBUS */
  _Alignas(16) uint64_t mem[22]; uint64_t out[22]; long bad=0;
  for(int t=0;t<1000;t++){
    for(int i=0;i<22;i++) mem[i]=0x1111111111111111ULL*(uint64_t)(i+t);
    uint64_t old0=mem[0], old1=mem[1];
    gf(mem, 7+t, 9+t, out);
    if(mem[0]!=7+(uint64_t)t || mem[1]!=9+(uint64_t)t || out[0]!=old0 || out[1]!=old1) bad++;
    for(int i=2;i<22;i++) if(out[i]!=0x1111111111111111ULL*(uint64_t)(i+t)) bad++;
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

(define mulh-source
  (string-append
   ".asmp.function gf export\ngf:\n  .save all\n  mov fp, sp\n"
   (string-append* (for/list ([i 28]) (format "  ldr q.v~a, [x0, #~a]\n" i (* 16 i))))
   "  ldr q.m, [x1]\n"
   (string-append* (for/list ([i 28]) (format "  mul v.v~a.8h, v.v~a.8h, v.m.h@1\n" i i)))
   (string-append* (for/list ([i 28]) (format "  str q.v~a, [x0, #~a]\n" i (* 16 i))))
   "  .restore all\n  ret\n.asmp.end_function\n"))

(define mulh-harness #<<C
#include <stdint.h>
#include <stdio.h>
void gf(uint16_t *v, const uint16_t *m);
int main(void){
  uint16_t v[28*8], want[28*8], m[8]; long bad=0;
  for(int t=0;t<1000;t++){
    for(int i=0;i<8;i++) m[i]=(uint16_t)(t*31+i*7+1);
    for(int i=0;i<28*8;i++){ v[i]=(uint16_t)(i*13+t); want[i]=(uint16_t)(v[i]*m[1]); }
    gf(v,m);
    for(int i=0;i<28*8;i++) if(v[i]!=want[i]) bad++;
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

;; x.c 在两条路径上各由一条 movz 定义, 溢出后不能重物化成两条 movz 的连放
(define (remat-source n)
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (string-append
   (p ".asmp.function rf abi=aapcs64 export") (p "rf:") (p "  .save all") (p "  mov fp, sp")
   (p "  mov x.p, x0") (p "  mov x.o, x1") (p "  cbz x2, Lb") (p "  movz x.c, #1") (p "  b Lj")
   (p "Lb:") (p "  movz x.c, #2") (p "Lj:")
   (string-append* (for/list ([i (in-range 0 n 2)]) (p "  ldp x.a~a, x.a~a, [x.p, #~a]" i (add1 i) (* 8 i))))
   (p "  mov x.k, #3") (p "loop:")
   (string-append*
    (for/list ([i n])
      (string-append
       (p "  madd x.t, x.a~a, x.a~a, x.a~a" (modulo (+ i 1) n) (modulo (+ i 2) n) (modulo (+ i 3) n))
       (p "  add x.a~a, x.a~a, x.t, lsl #1" i i))))
   (p "  subs x.k, x.k, #1") (p "  b.ne loop") (p "  add x.a0, x.a0, x.c")
   (string-append* (for/list ([i (in-range 0 n 2)]) (p "  stp x.a~a, x.a~a, [x.o, #~a]" i (add1 i) (* 8 i))))
   (p "  .restore all") (p "  ret") (p ".asmp.end_function")))

(define (remat-harness n)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
#define N ~a
void rf(const uint64_t *in, uint64_t *out, uint64_t sel);
int main(void){
  uint64_t in[N], out[N], a[N]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  for(int t=0;t<2000;t++){
    uint64_t sel = t&1;
    for(int i=0;i<N;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=s; a[i]=s; }
    for(int k=0;k<3;k++) for(int i=0;i<N;i++){ uint64_t tt = a[(i+1)%N]*a[(i+2)%N] + a[(i+3)%N]; a[i] += tt<<1; }
    a[0] += sel ? 1 : 2;
    rf(in,out,sel);
    for(int i=0;i<N;i++) if(out[i]!=a[i]){ if(bad<3) fprintf(stderr,"t=%d sel=%llu i=%d got %llx want %llx\n",t,(unsigned long long)sel,i,(unsigned long long)out[i],(unsigned long long)a[i]); bad++; }
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
          n))

;; 被调方会写的寄存器 (评审 1 D 组, call-clobbers.rkt):
;; x16ok 函数 f (可分配 x16/x17) 有 n 个值跨 bl g 存活, g 为 aapcs64 (禁止分配 x16/x17,
;; 但照样会写)。原先干涉按 g 的 allocatable − preserved 算, 漏了 x16/x17, f 把跨调用的值
;; 放进去。原先这里用 omul; omul 把 x0 定为不变 (fixed), 调用 aapcs64 函数现在报错
(define (clobber-source n)
  (string-append
   ".asmp.function g abi=aapcs64\ng:\n  mov x16, #0x1234\n  mov x17, #0x5678\n  ret\n.asmp.end_function\n"
   ".asmp.function f abi=x16ok\nf:\n  .save all\n  mov fp, sp\n"
   (string-append* (for/list ([i n]) (format "  ldr x.v~a, [x1, #~a]\n" i (* 8 i))))
   "  bl g\n  mov x.s, #0\n"
   (string-append* (for/list ([i n]) (format "  add x.s, x.s, x.v~a\n" i)))
   "  str x.s, [x1]\n  .restore all\n  ret\n.asmp.end_function\n"
   ".asmp.function cw abi=aapcs64 export\ncw:\n  .save all\n  mov fp, sp\n  bl f\n  .restore all\n  ret\n.asmp.end_function\n"))

(define (clobber-harness n)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
#define N ~a
void cw(void *unused, uint64_t *arr);
int main(void){
  uint64_t arr[N]; long bad=0;
  for(int t=0;t<1000;t++){
    uint64_t want=0;
    for(int i=0;i<N;i++){ arr[i]=0x100000u*(i+1)+t; want+=arr[i]; }
    cw(0,arr);
    if(arr[0]!=want) bad++;
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
          n))

;; 无帧的函数 GPR 溢出到 NEON 寄存器, 又调用了 aapcs64 函数 g: g 分配到的 v16-v31 会改写
;; 落脚的 d 寄存器 (原先按 g 推断的 FPR 写集, 推断在 g 分配之前, 是空的; 本机 100/100 错)。
;; 现在按 g 的约定 v16-v31 都会被改写, 无处落脚, 报错要求建立栈帧
(define neon-across-call-source
  (string-append
   ".asmp.function g abi=aapcs64\ng:\n"
   (string-append* (for/list ([i 24]) (format "  ldr q.w~a, [x0, #~a]\n" i (* 16 i))))
   "  mov v.acc.16b, v.w0.16b\n"
   (string-append* (for/list ([i (in-range 1 24)]) (format "  eor v.acc.16b, v.acc.16b, v.w~a.16b\n" i)))
   "  str q.acc, [x0]\n  ret\n.asmp.end_function\n"
   ".asmp.function f abi=aapcs64 export\nf:\n  .save all\n"
   (string-append* (for/list ([i 14]) (format "  ldr x.v~a, [x1, #~a]\n" i (* 8 i))))
   "  bl g\n  mov x.s, #0\n"
   (string-append* (for/list ([i 14]) (format "  add x.s, x.s, x.v~a\n" i)))
   "  str x.s, [x1]\n  .restore all\n  ret\n.asmp.end_function\n"))

;; 评审 2 R-6: omul 一类 ABI 可分配 x16/x17; 只有 FPR 溢出 (槽在 fp-256 之外, 地址经 x16 物化)
;; 时原先不禁 x16/x17, 分到 x16 的 GPR 值被地址覆盖 (nv=50, ng=24: 本机实测 1000/24000 错)
(define (omul-fpr-source nv ng)
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (string-append
   (p ".asmp.function gf_om abi=omul") (p "gf_om:") (p "  .save all") (p "  mov fp, sp")
   (p "  mov x.p, x1") (p "  mov x.o, x2")
   (string-append* (for/list ([i ng]) (p "  ldr x.g~a, [x.p, #~a]" i (* 8 i))))
   (string-append* (for/list ([i nv]) (p "  ldr q.v~a, [x3, #~a]" i (* 16 i))))
   (p "  add v.s.4s, v.v~a.4s, v.v~a.4s" (- nv 1) (- nv 2))
   (string-append* (for/list ([i (in-range (- nv 3) -1 -1)])
                     (string-append (p "  shl v.s.4s, v.s.4s, #1") (p "  add v.s.4s, v.s.4s, v.v~a.4s" i))))
   (p "  str q.s, [x4]")
   (string-append* (for/list ([i ng]) (p "  str x.g~a, [x.o, #~a]" i (* 8 i))))
   (p "  .restore all") (p "  ret") (p ".asmp.end_function")
   (wrapper "gf_om" all-callee-saved)))

(define (omul-fpr-harness nv ng)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
#define NV ~a
#define NG ~a
void gf(void *x0, const uint64_t *g, uint64_t *go, const uint32_t *in, uint32_t *out);
int main(void){
  uint32_t in[NV*4], out[4], want[4]; uint64_t g[NG], go[NG]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  for(int t=0;t<1000;t++){
    for(int i=0;i<NV*4;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=(uint32_t)s; }
    for(int i=0;i<NG;i++){ s^=s<<13; s^=s>>7; s^=s<<17; g[i]=s; }
    for(int l=0;l<4;l++){ uint32_t a = in[(NV-1)*4+l] + in[(NV-2)*4+l];
      for(int i=NV-3;i>=0;i--) a = (a<<1) + in[i*4+l]; want[l]=a; }
    gf(0,g,go,in,out);
    for(int l=0;l<4;l++) if(out[l]!=want[l]) bad++;
    for(int i=0;i<NG;i++) if(go[i]!=g[i]) bad++;
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
          nv ng))

;; 评审 2 R-2: CASP 的寄存器对 (组着色) 跨 bl 存活, 原先组着色不看跨调用, 落在被调方改写的
;; x6/x7 (本机实测 1000/1000 错)
(define casp-call-source
  (string-append
   ".asmp.function g2 abi=aapcs64\ng2:\n"
   (string-append* (for/list ([i 16]) (format "  mov x~a, #0x5a\n" i)))
   "  ret\n.asmp.end_function\n"
   ".asmp.function gf abi=aapcs64 export\ngf:\n  .save all\n  mov fp, sp\n  mov x.p, x0\n  mov x.o, x3\n"
   "  ldp x.a, x.b, [x.p]\n  mov x.c, x1\n  mov x.d, x2\n  casp x.a, x.b, x.c, x.d, [x.p]\n  bl g2\n"
   "  stp x.a, x.b, [x.o]\n  .restore all\n  ret\n.asmp.end_function\n"))

(define casp-call-harness #<<C
#include <stdint.h>
#include <stdio.h>
void gf(uint64_t *mem, uint64_t c, uint64_t d, uint64_t *out);
int main(void){
  long bad=0;
  for(int t=0;t<1000;t++){
    _Alignas(16) uint64_t mem[2]={1000+t,2000+t}, o[2]={0,0};
    gf(mem, 7, 9, o);
    if(!(o[0]==1000+(uint64_t)t && o[1]==2000+(uint64_t)t && mem[0]==7 && mem[1]==9)) bad++;
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

;; 评审 2 R-3/R-2: AAPCS64 被调方只保 d8-d15。g 照 AAPCS64 只存取 d8-d15, 改写 v8-v15 的高
;; 64 位; 跨 bl g 的 q 值与 q 列表原先放在 v8-v15 (各 1000/1000 错)
(define fpr-width-source
  (string-append
   ".asmp.function g abi=aapcs64\ng:\n  stp d8, d9, [sp, #-16]!\n  stp d10, d11, [sp, #-16]!\n"
   "  stp d12, d13, [sp, #-16]!\n  stp d14, d15, [sp, #-16]!\n"
   (string-append* (for/list ([i 20]) (format "  movi v~a.16b, #0x5a\n" i)))
   "  ldp d14, d15, [sp], #16\n  ldp d12, d13, [sp], #16\n  ldp d10, d11, [sp], #16\n  ldp d8, d9, [sp], #16\n"
   "  ret\n.asmp.end_function\n"
   ".asmp.function fgroup abi=aapcs64 export\nfgroup:\n  .save all\n  mov fp, sp\n  mov x.p, x0\n  mov x.o, x1\n"
   "  ld1 {v.a.16b, v.b.16b}, [x.p]\n  bl g\n  st1 {v.a.16b, v.b.16b}, [x.o]\n  .restore all\n  ret\n.asmp.end_function\n"
   ".asmp.function fq abi=aapcs64 export\nfq:\n  .save all\n  mov fp, sp\n  mov x.p, x0\n  mov x.o, x1\n"
   "  ldr q.a, [x.p]\n  bl g\n  str q.a, [x.o]\n  .restore all\n  ret\n.asmp.end_function\n"))

(define fpr-width-harness #<<C
#include <stdint.h>
#include <stdio.h>
#include <string.h>
void fgroup(const uint8_t *in, uint8_t *out);
void fq(const uint8_t *in, uint8_t *out);
int main(void){
  uint8_t in[32], out[32]; long bad=0;
  for(int t=0;t<1000;t++){
    for(int i=0;i<32;i++) in[i]=(uint8_t)(i*7+t);
    memset(out,0,32); fgroup(in,out); for(int i=0;i<32;i++) if(out[i]!=in[i]) { bad++; break; }
    memset(out,0,32); fq(in,out); for(int i=0;i<16;i++) if(out[i]!=in[i]) { bad++; break; }
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

;; 评审 2 R-4: h 声明为 naked (不保住任何 FPR) 并改写 v8; 跨 bl h 的 d 值原先只按本函数的
;; callee-saved 放在 v8 (1000/1000 错)
(define naked-callee-source
  (string-append
   ".asmp.function h abi=naked\nh:\n  movi v8.16b, #0x5a\n  movi v9.16b, #0x5a\n  ret\n.asmp.end_function\n"
   ".asmp.function fd abi=aapcs64 export\nfd:\n  .save all\n  mov fp, sp\n  mov x.p, x0\n  mov x.o, x1\n"
   "  ldr d.a, [x.p]\n  bl h\n  str d.a, [x.o]\n  .restore all\n  ret\n.asmp.end_function\n"))

(define naked-callee-harness #<<C
#include <stdint.h>
#include <stdio.h>
void fd(const uint64_t *in, uint64_t *out);
int main(void){
  long bad=0;
  for(int t=0;t<1000;t++){ uint64_t in[1]={0x0123456789abcdefULL+t}, out[1]={0}; fd(in,out); if(out[0]!=in[0]) bad++; }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

;; 评审 2 R-14: 没有声明 ABI 的外部函数按平台 AAPCS64 改写 x0-x18; fieldadd 调用方 (自己保
;; x4-x7) 原先按自己的约定把跨调用的值放在 x4-x7 (exit 139)
(define extern-callee-source
  (string-append
   ".extern clob\n"
   ".asmp.function fz abi=fieldadd\nfz:\n  .save all\n  mov fp, sp\n  mov x.p, x0\n"
   "  ldp x.a, x.b, [x.p]\n  ldp x.c, x.d, [x.p, #16]\n  ldp x.e, x.f, [x.p, #32]\n  bl clob\n"
   "  stp x.a, x.b, [x.p]\n  stp x.c, x.d, [x.p, #16]\n  stp x.e, x.f, [x.p, #32]\n  .restore all\n  ret\n.asmp.end_function\n"
   ".asmp.function fzw abi=aapcs64 export\nfzw:\n  .save all\n  mov fp, sp\n  bl fz\n  .restore all\n  ret\n.asmp.end_function\n"))

(define extern-callee-harness #<<C
#include <stdint.h>
#include <stdio.h>
void fzw(uint64_t *p);
__attribute__((naked)) void clob(void) {
  __asm__ volatile("mov x0, #0x5a\n mov x1, #0x5a\n mov x2, #0x5a\n mov x3, #0x5a\n mov x4, #0x5a\n"
                   "mov x5, #0x5a\n mov x6, #0x5a\n mov x7, #0x5a\n mov x8, #0x5a\n mov x9, #0x5a\n"
                   "mov x10, #0x5a\n mov x11, #0x5a\n mov x12, #0x5a\n mov x13, #0x5a\n mov x14, #0x5a\n"
                   "mov x15, #0x5a\n mov x16, #0x5a\n mov x17, #0x5a\n ret");
}
int main(void){
  long bad=0;
  for(int t=0;t<100;t++){ uint64_t a[6]; for(int i=0;i<6;i++) a[i]=1000*i+t; fzw(a);
    for(int i=0;i<6;i++) if(a[i]!=1000*(uint64_t)i+t) { bad++; break; } }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

;; 评审 2 R-7: .save all 原先只看顶层寄存器操作数, ld1 {v8.2d, v9.2d} 写的 v8/v9 不保存
;; (调用之后 d8=0x1、d9=0x3)。检查用的 call_vf 设 d8/d9、调用 vf、读回
(define list-save-source
  ".asmp.function vf abi=aapcs64 export\nvf:\n  .save all\n  mov fp, sp\n  ld1 {v8.2d, v9.2d}, [x0]\n  st1 {v8.2d, v9.2d}, [x1]\n  .restore all\n  ret\n.asmp.end_function\n")

(define list-save-harness #<<C
#include <stdint.h>
#include <stdio.h>
void vf(const uint64_t *in, uint64_t *out);
__attribute__((naked)) void call_vf(const uint64_t *in, uint64_t *out, uint64_t *res) {
  __asm__ volatile("stp x29, x30, [sp, #-32]!\n mov x29, sp\n str x2, [sp, #16]\n stp d8, d9, [sp, #-16]!\n"
                   "mov x9, #0x1234\n fmov d8, x9\n mov x9, #0x5678\n fmov d9, x9\n bl _vf\n"
                   "fmov x9, d8\n fmov x10, d9\n ldp d8, d9, [sp], #16\n ldr x2, [sp, #16]\n stp x9, x10, [x2]\n"
                   "ldp x29, x30, [sp], #32\n ret");
}
int main(void){
  uint64_t in[4]={1,2,3,4}, out[4], res[2]={0,0};
  call_vf(in, out, res);
  printf("d8=%#llx d9=%#llx\n",(unsigned long long)res[0],(unsigned long long)res[1]);
  return !(res[0]==0x1234 && res[1]==0x5678);
}

C
  )

;; 评审 2 U-2/U-5/U-3: ABI 规定的隐式读写 (abi-reads.rkt)。原先 ret 不读返回寄存器、bl 不读参数
;; 寄存器、svc 不读系统调用寄存器、尾调用 b 不读 x30、.restore all 只记写 x29/x30 —— 物理写过的
;; x0 之后被分给虚拟寄存器 (retval r=105、blarg r=110304、svc 返回 EBADF), 尾调用前 x30 被占
;; (exit 138), .restore all 之后用的值分到 x19 (across r 错)
(define retval-source
  ".asmp.function rv abi=aapcs64 export\nrv:\n  mov x0, x1\n  add x.t, x2, #5\n  eor x2, x2, x.t\n  eor x2, x2, x.t\n  str x.t, [x3]\n  ret\n.asmp.end_function\n")
(define retval-harness #<<C
#include <stdint.h>
#include <stdio.h>
extern uint64_t rv(uint64_t a, uint64_t b, uint64_t c, uint64_t *p);
int main(void){ uint64_t m=0; uint64_t r=rv(0, 42, 100, &m); printf("r=%llu m=%llu\n",(unsigned long long)r,(unsigned long long)m); return !(r==42&&m==105); }

C
  )
(define blarg-source
  ".extern ext\n.asmp.function callext abi=aapcs64 export\ncallext:\n  .save all\n  mov fp, sp\n  mov x2, x1\n  mov x1, x0\n  mov x0, #1\n  add x.b, x2, #7\n  eor x2, x2, x.b\n  eor x2, x2, x.b\n  bl ext\n  .restore all\n  ret\n.asmp.end_function\n")
(define blarg-harness #<<C
#include <stdio.h>
#include <stdint.h>
uint64_t ext(uint64_t a, uint64_t b, uint64_t c){ return a*10000+b*100+c; }
extern uint64_t callext(uint64_t p, uint64_t n);
int main(void){ uint64_t r = callext(3, 4); printf("r=%llu\n", (unsigned long long)r); return r!=10304; }

C
  )
;; write(1, p, n) 的系统调用约定随内核: Darwin 是 x16 = 4、svc #0x80, Linux 是 x8 = 64、svc #0
(define svc-source
  (string-append
   ".asmp.function wr abi=aapcs64 export\nwr:\n  mov x2, x1\n  mov x1, x0\n  mov x0, #1\n  add x.b, x2, #7\n  eor x2, x2, x.b\n  eor x2, x2, x.b\n"
   (if (eq? native-asm-syntax 'apple) "  mov x16, #4\n  svc #0x80\n" "  mov x8, #64\n  svc #0\n")
   "  ret\n.asmp.end_function\n"))
(define svc-harness #<<C
#include <stdio.h>
#include <stdint.h>
extern long wr(const char *p, unsigned long n);
int main(void){ fflush(stdout); long r = wr("hello\n", 6); return r!=6; }

C
  )
(define across-source
  ".extern helper\n.asmp.function across abi=aapcs64 export\nacross:\n  .save all\n  mov fp, sp\n  add x.r, x0, #5\n  bl helper\n  add x.r, x.r, x0\n  .restore all\n  mov x0, x.r\n  ret\n.asmp.end_function\n")
(define across-harness #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t helper(void){ return 7; }
extern uint64_t across(uint64_t);
int main(void){ uint64_t r=across(100); printf("%llu\n",(unsigned long long)r); return r!=112; }

C
  )
;; 尾调用: .restore all 之后 n 个值同时活着, 然后 b sink (x30 是返回地址, x19-x28 已换回调用方
;; 的值, 都不能占; 帧已拆, 不能溢出)。sink 没有声明参数个数, 尾调用按平台读 x0-x8, 拆帧之后
;; 只剩 x9-x15: n=6 放得下; n=26 放不下, 报错 (原先 x30 被分给虚拟寄存器, exit 138)
(define (tail-source n)
  (string-append
   ".extern helper, sink\n.asmp.function tailer abi=aapcs64 export\ntailer:\n  .save all\n  mov fp, sp\n  bl helper\n  .restore all\n"
   (string-append* (for/list ([i n]) (format "  add x.a~a, x0, #~a\n" i (add1 i))))
   "  mov x.s, #0\n"
   (string-append* (for/list ([i n]) (format "  eor x.s, x.s, x.a~a, lsl #~a\n" i i)))
   (string-append* (for/list ([i n]) (format "  add x.s, x.s, x.a~a\n" i)))
   "  mov x0, x.s\n  b sink\n.asmp.end_function\n"))
(define tail-harness #<<C
#include <stdint.h>
#include <stdio.h>
uint64_t helper(void){ return 7; }
uint64_t sink(uint64_t x){ return x*2; }
extern uint64_t tailer(void);
uint64_t out[3];
int main(void){
  __asm__ volatile(
    "stp x19, x25, [sp, #-16]!\n mov x19, #0x1919\n mov x25, #0x2525\n bl _tailer\n"
    "adrp x9, _out@PAGE\n add x9, x9, _out@PAGEOFF\n str x0, [x9]\n str x19, [x9, #8]\n str x25, [x9, #16]\n ldp x19, x25, [sp], #16\n"
    : : : "x0","x1","x2","x3","x4","x5","x6","x7","x8","x9","x10","x11","x12","x13","x14","x15","x16","x17","x30","memory","cc");
  uint64_t a[6], s=0; for(int i=0;i<6;i++) a[i]=7+i+1;
  for(int i=0;i<6;i++) s ^= a[i]<<i;
  for(int i=0;i<6;i++) s += a[i];
  printf("r=%llu want %llu\n",(unsigned long long)out[0],(unsigned long long)(s*2));
  return !(out[0]==s*2 && out[1]==0x1919 && out[2]==0x2525);
}

C
  )

;; 评审 2 R-15: leaf ABI 的 x29 原先既不禁用也不在 preserved, 当 caller-saved 分配, 没有
;; .save 时改写调用方的帧指针。n 个值: s = xor ror(a_i, i+1), 再加上全部 a_i
(define (leaf-source n)
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (string-append
   (p ".asmp.function lf abi=leaf export") (p "lf:") (p "  mov x.p, x0")
   (string-append* (for/list ([i n]) (p "  ldr x.a~a, [x.p, #~a]" i (* 8 i))))
   (p "  mov x.s, #0")
   (string-append* (for/list ([i n]) (p "  eor x.s, x.s, x.a~a, ror #~a" i (add1 i))))
   (string-append* (for/list ([i n]) (p "  add x.s, x.s, x.a~a" i)))
   (p "  mov x0, x.s") (p "  ret") (p ".asmp.end_function")))

(define (leaf-harness n)
  (format #<<C
#include <stdint.h>
#include <stdio.h>
#define N ~a
uint64_t lf(uint64_t *p);
/* call_x29(fn, a0, out): *out = fn(a0); 返回 1 表示调用之后 x29 变了 */
uint64_t call_x29(void *fn, void *a0, uint64_t *out);
__asm__(".globl _call_x29\n_call_x29:\n stp x29, x30, [sp, #-32]!\n stp x20, x21, [sp, #16]\n mov x29, sp\n"
        " mov x9, x0\n mov x0, x1\n mov x21, x2\n mov x20, x29\n blr x9\n str x0, [x21]\n"
        " cmp x29, x20\n cset x0, ne\n ldp x20, x21, [sp, #16]\n ldp x29, x30, [sp], #32\n ret\n");
static uint64_t ror(uint64_t x, int k){ return (x >> k) | (x << (64 - k)); }
int main(void){
  uint64_t v[N], got, want = 0; long bad = 0;
  for(int t=0;t<100;t++){
    for(int i=0;i<N;i++) v[i] = (uint64_t)(i+1) * 0x9e3779b97f4a7c15ULL + t;
    want = 0; for(int i=0;i<N;i++) want ^= ror(v[i], i+1); for(int i=0;i<N;i++) want += v[i];
    if(call_x29((void*)lf, v, &got)){ fprintf(stderr,"x29 changed\n"); bad++; }
    if(got != want){ fprintf(stderr,"got %llx want %llx\n",(unsigned long long)got,(unsigned long long)want); bad++; }
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
          n))

;; 评审 2 U-9/R-13: 重物化把装载拆到使用点重载, 原先不查其间的写: 装载之后 str 改了同一
;; 地址 (store), 或被调方改了它 (callee), 重载读到新值。callee 为 #f 时调用的函数不写内存
(define (remat-dep-source mode)
  (string-append
   (if (eq? mode 'callee)
       ".asmp.function gw abi=aapcs64\ngw:\n  str xzr, [x0]\n  ret\n.asmp.end_function\n"
       ".asmp.function gw abi=aapcs64\ngw:\n  ret\n.asmp.end_function\n")
   ".asmp.function rs abi=aapcs64 export\nrs:\n  .save all\n  mov fp, sp\n"
   "  mov x.p, x0\n  mov x.o, x1\n  ldr x.v, [x.p]\n"
   (case mode
     [(store) "  mov x.z, #0\n  str x.z, [x.p]\n  bl gw\n"]
     [(callee) "  mov x0, x.p\n  bl gw\n"]
     [else "  bl gw\n"])
   "  str x.v, [x.o]\n  .restore all\n  ret\n.asmp.end_function\n"))

(define remat-dep-harness #<<C
#include <stdint.h>
#include <stdio.h>
void rs(uint64_t *p, uint64_t *o);
int main(void){
  long bad = 0;
  for(int t=0;t<1000;t++){ uint64_t m = 0x1234 + t, o = 0; rs(&m, &o); if(o != 0x1234 + (uint64_t)t || m != 0) bad++; }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

(define cases
  (append
   (for/list ([n '(33 40)])
     (list (format "FPR 溢出 n=~a, .save all" n) (fpr-source n "all") (fpr-harness n)))
   (list (list "FPR 溢出 n=40, .save all" (fpr-source 40 "all") (fpr-harness 40)))
   ;; nv: FPR 值个数。函数没有签名, ret 按 ABI 读 x0、v0/v1 (评审 2 U-2, 保守), GPR 少一个、FPR
   ;; 少两个: 原先的 (34 20)、(40 12) 改为 (34 18)、(38 10), 仍逼出 NEON 落脚 (v16-v31 共 16 个)。
   ;; ret 另读是参数寄存器的 x1、v2/v3 (入口的值可以原样返回; abi-contract.md)。这个函数里
   ;; x.o 本来就合并在 x1 上, GPR 落脚数不变 (11 个); FPR 少 v2、v3 两个: (34 18) 要 18+11=29
   ;; 个而只剩 v4-v31 共 28 个, 报没有建立栈帧。改为 (34 16), 仍是 11 个 NEON 落脚
   (for/list ([c '((30 8) (34 16) (38 10))])
     (list (format "GPR 溢出到 NEON n=~a nv=~a" (car c) (cadr c))
           (neon-source (car c) (cadr c)) (neon-harness (car c) (cadr c))))
   (for/list ([n '(26 30)])
     (list (format "两路 movz 不重物化 n=~a" n) (remat-source n) (remat-harness n)))
   (list
    ;; 评审 1 R5-4: omul 不禁用 x16/x17, 溢出临时寄存器原先与分配的冲突
    (list "omul ABI 下的 GPR 溢出 n=40"
          (string-append (gpr-source 40 #:name "gf_om" #:abi "omul" #:export? #f)
                         (wrapper "gf_om" "all"))
          (gpr-harness 40))
    ;; .save all 的函数调 omul 函数: x19/x20 由被调方随意用, 要保存
    (list ".save all 保存被调方 ABI 不保存的寄存器"
          (string-append (gpr-source 20 #:name "gf_om" #:abi "omul" #:export? #f)
                         (wrapper "gf_om" "all"))
          (gpr-harness 20))
    ;; naked ABI 不分配 x18 (Apple 平台保留)
    (list "naked ABI 的 GPR 溢出 n=40"
          (string-append (gpr-source 40 #:name "gf_nk" #:abi "naked" #:export? #f)
                         (wrapper "gf_nk" "all"))
          (gpr-harness 40))
    ;; 评审 1 R5-5: 手写序言、没有 .restore 时还回溢出区
    (list "手写序言的 GPR 溢出 n=30" (gpr-source 30 #:manual? #t) (gpr-harness 30))
    ;; 评审 1 R5-6: 用户 FP 相对局部量 [x29, #-8] 不与溢出槽重叠
    (list "FP 相对局部量 n=30" (gpr-source 30 #:fp-local? #t) (gpr-harness 30))
    ;; 评审 2 R-5: .frame 建帧时 x29 不分配 (原先只认 mov fp, sp, 溢出槽按 x29 寻址而 x29
    ;; 分给了虚拟寄存器, 段错误); .alloca 的尾声 mov sp, x29 同样要 x29 不被占用
    (list ".frame 建帧的 GPR 溢出 n=30" (gpr-source 30 #:frame ".frame") (gpr-harness 30))
    (list ".frame 与 .alloca n=24" (gpr-source 24 #:frame ".frame" #:alloca? #t) (gpr-harness 24))
    (list "omul ABI 只有 FPR 溢出 (越界槽地址经 x16) nv=50 ng=24" (omul-fpr-source 50 24) (omul-fpr-harness 50 24))
    (list "CASP 的寄存器对跨调用" casp-call-source casp-call-harness)
    (list "q 值与 q 列表跨 AAPCS64 调用 (被调方只保 d8-d15)" fpr-width-source fpr-width-harness)
    (list "d 值跨 naked 被调方" naked-callee-source naked-callee-harness)
    (list "未声明 ABI 的外部被调方按平台 AAPCS64" extern-callee-source extern-callee-harness)
    (list ".save all 存寄存器列表写的 v8/v9" list-save-source list-save-harness)
    (list "ret 读返回寄存器" retval-source retval-harness)
    (list "bl 读参数寄存器" blarg-source blarg-harness)
    (list "svc 读系统调用寄存器" svc-source svc-harness)
    (list ".restore all 之后的值不放 callee-saved" across-source across-harness)
    (list "尾调用读 x30 与参数寄存器" (tail-source 6) tail-harness)
    ;; 评审 1 R5-9: FPR 溢出槽偏移超出 -256
    (list "FPR 溢出 n=60" (fpr-source 60 "all") (fpr-harness 60))
    ;; 评审 1 R1-11
    (list "CASP 用虚拟寄存器" casp-source casp-harness)
    (list "MUL 按 .H 元素 (Vm 为 V0-V15) 用虚拟寄存器" mulh-source mulh-harness)
    (list "跨调用的值不放在被调方会写的 x16/x17 (omul 调 aapcs64)" (clobber-source 11) (clobber-harness 11))
    (list "leaf ABI 不改 x29 n=17" (leaf-source 17) (leaf-harness 17))
    ;; 评审 2 R-9: 中途的 .save x2/.restore x2 原先存进溢出区、且还回溢出区 (sp 多还一次)
    (list "中途的 .save/.restore 与溢出 n=30" (gpr-source 30 #:mid-save? #t) (gpr-harness 30 #:mid-save? #t))
    (list "中途的 .save/.restore 与溢出, .frame n=30" (gpr-source 30 #:mid-save? #t #:frame ".frame")
          (gpr-harness 30 #:mid-save? #t))
    ;; 评审 2 R-11: 建帧之前的值原先也溢出, 按调用方的 x29 寻址
    (list "建帧在两条 mov 之后 n=30" (gpr-source 30 #:late-frame? #t) (gpr-harness 30))
    ;; 评审 2 R-12: 算出的 x29 之下的指针所指的局部量原先不计入, 与溢出槽重叠
    (list "x29 之下按算出的指针用局部量 n=30" (gpr-source 30 #:fp-computed? #t) (gpr-harness 30))
    ;; 评审 2 R-19: .save/.restore 写虚拟寄存器, 原先溢出轮不替换指示, 迭代到上限
    (list ".save/.restore 虚拟寄存器与溢出 n=30" (gpr-source 30 #:vsave? #t) (gpr-harness 30 #:mid-save? 'virt))
    (list "重物化: 装载之后 str 同一地址" (remat-dep-source 'store) remat-dep-harness)
    (list "重物化: 被调方写同一地址" (remat-dep-source 'callee) remat-dep-harness)
    (list "禁用且要保住的寄存器由 .save all 存 (wideargs、omul)" banned-kept-source banned-kept-harness)
    (list "中途的 .save/.restore, 建帧前 sub sp 1024" (mid-save-far-source 1 1024) mid-save-far-harness)
    (list "函数内的分支表 (br 的后继)" jump-table-source jump-table-harness)
    (list "普通标号写法的函数递归调用自己" self-call-source self-call-harness)
    (list ".save all 之前 9 条语句, .alloca" (late-save-source) late-save-harness)
    ;; 评审 3 R-3: 手写帧记录之后 .save all, 溢出区原先在 .restore all 之前还回, 恢复错位
    (list "手写帧记录之后 .save all, 溢出 n=26" (gpr-source 26 #:frame-record? #t) (keep-callee-harness 26))
    (list "两条路径各自 .restore all 再汇到 ret" two-restores-source two-restores-harness)
    (list "手写尾声弹出帧记录之后用值, 溢出 n=20" (hand-epilogue-source) hand-epilogue-harness)
    (list ".frame 480 (保存区 512 字节)" (big-frame-source 480) big-frame-harness)
    (list ".frame 8208" (big-frame-source 8208) big-frame-harness)
    ;; 评审 3 R-15: 手写帧记录之后显式列出 x19-x28, 原先要求把 x29、x30 也列上
    (list "手写帧记录之后显式 .save x19-x28, 溢出 n=26"
          (gpr-source 26 #:frame-record? #t #:save "x19, x20, x21, x22, x23, x24, x25, x26, x27, x28")
          (keep-callee-harness 26))
    ;; 评审 3 R-8: 契约保 x16/x17 时溢出禁用它们并移出有效 ABI 的 preserved, .save all 原先
    ;; 不存, 溢出代码照写
    (list "契约保 x16/x17 的 GPR 溢出 n=32 (p16)" (gpr-source 32 #:abi "p16") (keep16-harness 32))
    ;; 评审 3 R-14: 有 .save all 时临时寄存器原先也不从契约要保住的 v16-v31 取, keephi 下报
    ;; 没有临时寄存器
    (list "契约保 v16-v31 的 FPR 溢出 n=40 (keephi, .save all)"
          (string-replace (fpr-source 40 "all") "abi=aapcs64" "abi=keephi") (keephi-fpr-harness 40)))))




(define spill-native-tests
  (test-suite
   "native 溢出重写"

   (test-case "产物与 C 参考一致"
     (cond
       [(not (native-aarch64?))
        (skip-native (format "native spill test on ~a/~a" (system-type 'os) (system-type 'arch)))]
       [(not (find-executable-path "clang"))
        (skip-native (format "native spill test: clang not found"))]
       [else
        (call-with-temp-dir
         (lambda (dir)
           (for ([c (in-list cases)] [k (in-naturals)]
                 ;; 用例里的指令本机 CPU 没有 (Linux 上按 HWCAP 查, 如 casp 要 LSE): 不运行
                 #:unless (let ([missing (native-missing-caps (cadr c))])
                            (and (pair? missing)
                                 (skip-native (format "native spill test ~a: 本机没有 ~a" (car c) missing))
                                 #t)))
             (match-define (list name src-text harness-text) c)
             (define src (build-path dir (format "c~a.asm" k)))
             (define harness (build-path dir (format "c~a.c" k)))
             (define asm (build-path dir (format "c~a.s" k)))
             (define exe (build-path dir (format "c~a" k)))
             (write-text src src-text)
             (write-text harness (native-asm-text harness-text))   ; __asm__ 里的符号写法跟主机走
             ;; 手写序言与 FP 局部量的例子直接写 sp, 汇编器会警告, 不打印
             (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                             (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output asm
                                       #:abi-config abi-config-source #:default-abi 'aapcs64))
                           0 (format "assemble: ~a" name))
             (check-true (apply system* (find-executable-path "clang") "-O1" harness asm "-o" exe native-asm-arch-args)
                         (format "link: ~a" name))
             (check-true (parameterize ([current-output-port (open-output-nowhere)])
                           (system* exe))
                         name))))]))))

(define neon-across-call-tests
  (test-suite
   "NEON 溢出与调用"
   (test-case "无帧、GPR 溢出跨调用 aapcs64 函数: 报错 (v16-v31 都会被改写)"
     (call-with-temp-dir
      (lambda (dir)
        (define src (build-path dir "n.asm"))
        (write-text src neon-across-call-source)
        ;; 函数里也有 FPR 值溢出时先报那一条 (评审 2 R-18), 同样是没有帧
        (check-exn #rx"建立栈帧|须先建立帧"
                   (lambda ()
                     (parameterize ([current-error-port (open-output-nowhere)])
                       (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "n.s")
                                 #:abi-config abi-config-source #:default-abi 'aapcs64)))))))))

;; 评审 2 (用户定 "三类契约"): fixed (never-change) 的寄存器本函数不写, 被调方也须定为不变
(define contract-tests
  (test-suite
   "fixed 寄存器的契约"
   (test-case "omul 函数写 x0、调用 aapcs64 函数: 报错"
     (call-with-temp-dir
      (lambda (dir)
        (define (err src-text)
          (define src (build-path dir "k.asm"))
          (write-text src src-text)
          (with-handlers ([exn:fail? exn-message])
            (parameterize ([current-error-port (open-output-nowhere)])
              (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "k.s")
                        #:abi-config abi-config-source #:default-abi 'aapcs64))
            ""))
        (check-regexp-match #rx"x0 不变 \\(fixed\\), 这条指令写了它"
                            (err ".asmp.function m abi=omul\nm:\n  mov x0, #1\n  ret\n.asmp.end_function\n"))
        (check-regexp-match #rx"x0 不变 \\(fixed\\), 被调方的契约没有把它也定为不变"
                            (err (string-append
                                  ".asmp.function g abi=aapcs64\ng:\n  ret\n.asmp.end_function\n"
                                  ".asmp.function m abi=omul\nm:\n  .save all\n  mov fp, sp\n  bl g\n  .restore all\n  ret\n.asmp.end_function\n")))
        ;; 评审 3 R-10: 尾调用同样 (原先只看 bl, omul 函数 b 到 aapcs64 函数不报)
        (check-regexp-match #rx"x0 不变 \\(fixed\\), 被调方的契约没有把它也定为不变"
                            (err (string-append
                                  ".asmp.function h abi=aapcs64\nh:\n  mov x0, #5\n  ret\n.asmp.end_function\n"
                                  ".asmp.function om abi=omul\nom:\n  b h\n.asmp.end_function\n"))))))

   ;; 评审 2 U-4/R-8 (用户定 "覆盖不了分配结果就报错"): 原先有任意 .save 就按完整 ABI 分配,
   ;; .save fp, lr 的函数把值放进 x19-x28、d8-d15 而不保存
   (test-case "显式 .save 列表覆盖不了分配结果: 报错"
     (call-with-temp-dir
      (lambda (dir)
        (define (err src-text)
          (define src (build-path dir "u.asm"))
          (write-text src src-text)
          (with-handlers ([exn:fail? exn-message])
            (parameterize ([current-error-port (open-output-nowhere)])
              (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "u.s")
                        #:abi-config abi-config-source #:default-abi 'aapcs64))
            ""))
        (check-regexp-match #rx"改写了 callee-saved 寄存器 .*x19.*显式 .save 列表没有包含"
                            (err (gpr-source 26 #:save "fp, lr")))
        (check-regexp-match #rx"改写了 callee-saved 寄存器 .*v8.*显式 .save 列表没有包含"
                            (err (fpr-source 40 "fp, lr")))
        (check-equal? (err (gpr-source 26 #:save all-callee-saved)) "")
        ;; 评审 2 R-16: .frame 改写 x29; 原先按分配用的有效 ABI 查, 它把 x29 (帧指针) 移出了
        ;; preserved, .save x19 + .frame 不报
        (check-regexp-match #rx"改写了 callee-saved 寄存器 x29, 显式 .save 列表没有包含"
                            (err ".asmp.function ff abi=aapcs64 export\nff:\n  .save x19\n  .frame\n  mov x19, x0\n  ldr x0, [x19]\n  .restore x19\n  ret\n.asmp.end_function\n"))
        ;; 评审 2 S-7: 本函数的契约 (wide128) 保 v8-v15 的 128 位, 调用的 aapcs64 被调方只保
        ;; 低 64 位; 原先显式列表的检查算调用改写集不带宽度, .save fp, lr 不报, 返回后调用方
        ;; v8-v15 的高位已被改 (.save all 一直按 128 位算, 存 q8-q15)
        (define (wide-source save)
          (format ".asmp.extern g abi=aapcs64\n.asmp.function w abi=wide128 export\nw:\n  .save ~a\n  bl g\n  .restore ~a\n  ret\n.asmp.end_function\n" save save))
        (check-regexp-match #rx"改写了 callee-saved 寄存器 v10, v11, v12, v13, v14, v15, v8, v9, 显式 .save 列表没有包含"
                            (err (wide-source "fp, lr")))
        (check-equal? (err (wide-source "fp, lr, q8, q9, q10, q11, q12, q13, q14, q15")) "")
        (check-equal? (err (wide-source "all")) ""))))

   ;; 评审 3 R-8: 溢出代码用 x16/x17 作临时寄存器; 契约要保住它们而 .save 不存时报错。原先
   ;; 不报, 调用方的 x16/x17 被改
   (test-case "契约保 x16/x17、溢出代码写它们而 .save 不存: 报错"
     (call-with-temp-dir
      (lambda (dir)
        (define (err src-text)
          (define src (build-path dir "p.asm"))
          (write-text src src-text)
          (with-handlers ([exn:fail? exn-message])
            (parameterize ([current-error-port (open-output-nowhere)])
              (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "p.s")
                        #:abi-config abi-config-source #:default-abi 'aapcs64))
            ""))
        ;; 手写序言, 没有 .save
        (check-regexp-match #rx"溢出代码用 x16, x17 作临时寄存器, 契约要保住它们"
                            (err (gpr-source 30 #:abi "p16" #:manual? #t)))
        ;; 显式列表没列 x16/x17
        (check-regexp-match #rx"溢出代码用 x16, x17 作临时寄存器, 契约要保住它们"
                            (err (gpr-source 32 #:abi "p16" #:save all-callee-saved)))
        (check-equal? (err (gpr-source 32 #:abi "p16" #:save (string-append all-callee-saved ", x16, x17"))) ""))))

   ;; 评审 3 R-1: 拆帧之后的值活出拆帧块 (只在后继块里用) 时报错; 原先只在拆帧块里也引用了它时
   ;; 才报, 只在后继块里用的值照常溢出, 按调用方的 x29 装载
   (test-case "拆帧之后的值只在后继块里用: 报错"
     (call-with-temp-dir
      (lambda (dir)
        (define src (build-path dir "t.asm"))
        (write-text src (string-append ".asmp.function gf abi=aapcs64 export\ngf:\n  .save all\n  mov fp, sp\n"
                                       "  mov x.o, x1\n  ldr x.keep, [x0]\n  .restore all\n  cbnz x2, Lalt\n  ret\n"
                                       "Lalt:\n  str x.keep, [x.o]\n  ret\n.asmp.end_function\n"))
        (check-exn #rx"keep 在拆帧 .*之后活出了基本块"
                   (lambda ()
                     (parameterize ([current-error-port (open-output-nowhere)])
                       (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "t.s")
                                 #:abi-config abi-config-source #:default-abi 'aapcs64)))))))

   ;; 评审 3 R-9: 中途的 .save 的槽连单条 str 的偏移范围也超出时报错 (原先照写, 汇编器拒)
   (test-case "中途的 .save 槽超出 str 的偏移范围: 报错"
     (call-with-temp-dir
      (lambda (dir)
        (define src (build-path dir "m.asm"))
        (write-text src (mid-save-far-source 9 4080))
        (check-exn #rx"槽在 \\[x29, #36736\\], 超出 str 的偏移范围"
                   (lambda ()
                     (parameterize ([current-error-port (open-output-nowhere)])
                       (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "m.s")
                                 #:abi-config abi-config-source #:default-abi 'aapcs64)))))))

   ;; 评审 2 R-18: 没有帧时 FPR 值溢出没有去处 (NEON 落脚只给 GPR); 原先选了 NEON 策略,
   ;; 重写时内部错误 match*
   (test-case "没有帧时 FPR 溢出: 报错"
     (call-with-temp-dir
      (lambda (dir)
        (define src (build-path dir "v.asm"))
        (write-text src (string-replace (fpr-source 40 "all") "  mov fp, sp\n" ""))
        (check-exn #rx"FPR 值需要溢出, 须先建立帧"
                   (lambda ()
                     (parameterize ([current-error-port (open-output-nowhere)])
                       (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "v.s")
                                 #:abi-config abi-config-source #:default-abi 'aapcs64)))))))

   ;; 评审 2 S-7: FPR 溢出临时寄存器原先固定从 v16-v31 取, 不看契约; keephi 保住 v8-v31,
   ;; 函数手写帧、没有 .save, 临时寄存器 v16/v17 写了而不保存, 调用方的值被改
   (test-case "契约保住 v16 以上时溢出临时寄存器不从那里取"
     (call-with-temp-dir
      (lambda (dir)
        (define src (build-path dir "k.asm"))
        (write-text src (string-append
                         ".asmp.function h abi=keephi export\nh:\n  stp x29, x30, [sp, #-16]!\n  mov x29, sp\n"
                         (string-append* (for/list ([i 12]) (format "  ldr d.a~a, [x0, #~a]\n" i (* 8 i))))
                         "  fadd d.s, d.a0, d.a1\n"
                         (string-append* (for/list ([i (in-range 2 12)]) (format "  fadd d.s, d.s, d.a~a\n" i)))
                         (string-append* (for/list ([i 12]) (format "  fmul d.s, d.s, d.a~a\n" i)))
                         "  fmov d0, d.s\n  ldp x29, x30, [sp], #16\n  ret\n.asmp.end_function\n"))
        (check-exn #rx"FPR 溢出要 [0-9]+ 个临时寄存器, v16-v31 里本函数没直接写出的只有 0 个 \\(没有 .save all 时契约要保住的不算\\)"
                   (lambda ()
                     (parameterize ([current-error-port (open-output-nowhere)])
                       (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "k.s")
                                 #:abi-config abi-config-source #:default-abi 'aapcs64)))))))

   ;; 评审 2 S-7: -v 报的栈帧原先只取最后一轮的溢出槽 (分配成功时为空), 少了预留的溢出区
   (test-case "-v 报的栈帧含预留的溢出区"
     (call-with-temp-dir
      (lambda (dir)
        (define src (build-path dir "f.asm"))
        (write-text src (string-append
                         ".asmp.function sp30 abi=aapcs64 export\nsp30:\n  .save all\n  mov fp, sp\n"
                         (string-append* (for/list ([i 30]) (format "  ldr x.v~a, [x0, #~a]\n" i (* 8 i))))
                         "  mov x.acc, #0\n"
                         (string-append* (for/list ([i 30]) (format "  add x.acc, x.acc, x.v~a\n" i)))
                         (string-append* (for/list ([i 30]) (format "  eor x.acc, x.acc, x.v~a\n" i)))
                         "  mov x0, x.acc\n  .restore all\n  ret\n.asmp.end_function\n"))
        (define err (open-output-string))
        (parameterize ([current-error-port err] [current-output-port (open-output-nowhere)])
          (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "f.s")
                    #:abi-config abi-config-source #:default-abi 'aapcs64
                    #:options (struct-copy as-options default-as-options [verbose-level 1])))
        (define asm (file->string (build-path dir "f.s")))
        (define save-area (string->number (cadr (regexp-match #px"stp x29, x30, \\[sp, #-([0-9]+)\\]!" asm))))
        (define reserve (string->number (cadr (regexp-match #px"sub sp, sp, #([0-9]+)" asm))))
        (check-true (> reserve 0))
        (check-equal? (string->number (cadr (regexp-match #px"栈帧 ([0-9]+) 字节" (get-output-string err))))
                      (+ save-area reserve)))))

   ;; 评审 2 U-3/R-10: 拆帧之后的值不能溢出 (槽按 x29 寻址, x29 已恢复成调用方的)
   (test-case "拆帧之后寄存器不够: 报错"
     (call-with-temp-dir
      (lambda (dir)
        (define src (build-path dir "t.asm"))
        (write-text src (tail-source 26))
        (check-exn #rx"拆帧 .*之后寄存器不够"
                   (lambda ()
                     (parameterize ([current-error-port (open-output-nowhere)])
                       (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output (build-path dir "t.s")
                                 #:abi-config abi-config-source #:default-abi 'aapcs64)))))))))

;; 被调方不写内存 (memory-effects.rkt 的摘要为 'none) 时仍重物化: 装载挪到调用之后的使用点
(define remat-tests
  (test-suite
   "重物化的依赖检查"
   (test-case "被调方不写内存: 装载挪到调用之后"
     (call-with-temp-dir
      (lambda (dir)
        (define src (build-path dir "r.asm"))
        (define out (build-path dir "r.s"))
        (write-text src (remat-dep-source 'pure))
        (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                        (assemble src #:input-syntax 'gnu #:asm-syntax 'gnu #:output out
                                  #:abi-config abi-config-source #:default-abi 'aapcs64))
                      0)
        (define ls (for/list ([l (file->lines out)] #:when (regexp-match? #px"^\\s+(ldr|bl) " l)) (string-trim l)))
        (define k-bl (index-where ls (lambda (l) (regexp-match? #px"^bl gw" l))))
        (define k-ldr (index-where ls (lambda (l) (regexp-match? #px"^ldr x[0-9]+, \\[x[0-9]+\\]$" l))))
        (check-true (and k-bl k-ldr (> k-ldr k-bl)) (string-join ls "\n")))))))

(module+ main
  (void (run-tests remat-tests))
  (void (run-tests contract-tests))
  (void (run-tests spill-native-tests))
  (void (run-tests neon-across-call-tests)))

(module+ test
  (void (run-tests remat-tests))
  (void (run-tests contract-tests))
  (void (run-tests spill-native-tests))
  (void (run-tests neon-across-call-tests)))
