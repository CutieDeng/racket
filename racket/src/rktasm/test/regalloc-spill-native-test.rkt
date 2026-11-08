#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path)

(require (only-in "../driver/as.rkt" assemble))   ; in-process 汇编

(define-runtime-path abi-config-source "../config/abi.rktd")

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

(define cases
  (append
   (for/list ([n '(33 40)])
     (list (format "FPR 溢出 n=~a, .save fp, lr" n) (fpr-source n "fp, lr") (fpr-harness n)))
   (list (list "FPR 溢出 n=40, .save all" (fpr-source 40 "all") (fpr-harness 40)))
   (for/list ([c '((30 8) (34 20) (40 12))])
     (list (format "GPR 溢出到 NEON n=~a nv=~a" (car c) (cadr c))
           (neon-source (car c) (cadr c)) (neon-harness (car c) (cadr c))))
   (for/list ([n '(26 30)])
     (list (format "两路 movz 不重物化 n=~a" n) (remat-source n) (remat-harness n)))))

(define (native-macos-aarch64?)
  (and (eq? (system-type 'os) 'macosx)
       (eq? (system-type 'arch) 'aarch64)))

(define (write-text path content)
  (call-with-output-file path #:exists 'truncate/replace
    (lambda (out) (display content out))))

(define (call-with-temp-dir proc)
  (define dir (make-temporary-file "asmp-spill-native-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir)) (lambda () (delete-directory/files dir))))

(define spill-native-tests
  (test-suite
   "native 溢出重写"

   (test-case "产物与 C 参考一致"
     (cond
       [(not (native-macos-aarch64?))
        (printf "skip native spill test on ~a/~a\n" (system-type 'os) (system-type 'arch))
        (check-true #t)]
       [(not (find-executable-path "clang"))
        (printf "skip native spill test: clang not found\n")
        (check-true #t)]
       [else
        (call-with-temp-dir
         (lambda (dir)
           (for ([c (in-list cases)] [k (in-naturals)])
             (match-define (list name src-text harness-text) c)
             (define src (build-path dir (format "c~a.asm" k)))
             (define harness (build-path dir (format "c~a.c" k)))
             (define asm (build-path dir (format "c~a.s" k)))
             (define exe (build-path dir (format "c~a" k)))
             (write-text src src-text)
             (write-text harness harness-text)
             (check-equal? (assemble src #:input-syntax 'gnu #:asm-syntax 'apple #:output asm
                                   #:abi-config abi-config-source #:default-abi 'aapcs64)
                           0 (format "assemble: ~a" name))
             (check-true (system* (find-executable-path "clang") "-O1" harness asm "-o" exe)
                         (format "link: ~a" name))
             (check-true (parameterize ([current-output-port (open-output-nowhere)])
                           (system* exe))
                         name))))]))))

(module+ main
  (void (run-tests spill-native-tests)))

(module+ test
  (void (run-tests spill-native-tests)))
