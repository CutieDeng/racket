#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
(require "support/native.rkt")   ; 本机测试的共用辅助 (评审 3 S-10)

;; ============================================================
;; SVE 流模式运行: 合并谓词的目的是读+写
;; 运行方式随主机 (run-mode):
;;   macOS/aarch64 有 FEAT_SME (sysctl)       流模式: 包装里 smstart sm / smstop sm
;;   Linux/aarch64 HWCAP 有 SVE               非流模式: 内核只用 SVE1 指令, 直接调用
;;   Linux/aarch64 HWCAP2 有 SME 而没有 SVE   流模式 (同 macOS; 这一支没有在真机上跑过)
;;   其余                                     跳过, 打印主机与缺的能力
;; ============================================================
;; 评审 2 U-1: MOVPRFX、BRKA、BRKB 的合并谓词写在 Pg/<ZM> 里 (<ZM> 选 M), 不是写死的
;; "/M", 目的原先按只写算: 未激活通道的旧值不算活着, 它的寄存器在定义与 movprfx/brka
;; 之间被别的值占用。父提交上 (Apple M5, SVL 512) movprfx 16 通道 1612/3200 错、brka/
;; brkb 64 通道 3037/12800 错; 本测试的提交 0 错。
;;
;; Apple 的 C 编译器为 __arm_streaming 在非流模式发 cntd (SIGILL), 这里用 C 顶层汇编
;; 写包装: 存 d8-d15 (smstart/smstop 清零 z), smstart sm, 调内核, smstop sm。
;;
;;   movprfx  z.a 先装载; n 个 index 临时量在其后定义、movprfx 之前用完 (汇入 z.b);
;;            movprfx z.a.s, p.g/m, z.b.s; add z.a.s, p.g/m, z.a.s, z.b.s
;;            期望: p.g 的通道 2*b, 其余通道 a
;;   brka/b   p.d = whilelo(0, x2); n 个谓词临时量其后定义、brk 之前用完 (汇入 p.n);
;;            brk* p.d.b, p.g/m, p.n.b; 期望: p.g 的通道按 break, 其余通道 p.d
;;
;; 评审 2 U-7: z 值溢出时, 溢出重写把装载插在 movprfx 与其后一条之间 (clang 拒, 父提交
;; 链接失败)。现在一对一起重写: 装载在 movprfx 之前, 存回在后一条之后。
;;   chain    40 个 z 值, s = (s << 1) + v_i, 每步 movprfx z.t, z.s; add z.t, p0/m, z.t, v_i
;;   wide     32 个 z 值, w_i = v_i + v_(i+1) 全部活到最后 (movprfx 的目的也溢出)
;;   wide 40  溢出区 44 个 VL, 超出 addvl 的立即数 [-32, 31]: 拆成几条 (原先 addvl sp, sp,
;;            #-44, 汇编器拒)
;;
;; 评审 2 R-12: 用户自己 addvl sp, sp, #-1 并按 [x29, #-1, mul vl] 放一个 z 局部量, 同时 40
;; 个 z 值溢出; 原先 z 槽 0 与用户局部量同址 (lan-150 上 200/200 错)。

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file
         racket/system)

(require (only-in "../assembler/component/assemble.rkt" assemble))   ; in-process 汇编
(define-runtime-path abi-config "../config/abi.rktd")

(define (sme-macos?)
  (and (eq? (system-type 'os) 'macosx)
       (eq? (system-type 'arch) 'aarch64)
       (equal? "1"
               (string-trim
                (with-output-to-string
                  (lambda ()
                    (parameterize ([current-error-port (open-output-nowhere)])
                      (system* "/usr/sbin/sysctl" "-n" "hw.optional.arm.FEAT_SME"))))))))

(define N 8)    ; z 临时量个数
(define NP 4)   ; 谓词临时量个数

(define (p fmt . a) (string-append (apply format fmt a) "\n"))

(define (index-base i) (- (modulo (* 7 i) 31) 16))
(define (index-step i) (- (modulo (* 3 i) 15) 7))

(define movprfx-source
  (string-append
   (p ".asmp.function k export") (p "k:")
   (p "  ptrue p0.s")
   (p "  ld1w {z.a.s}, p0/z, [x0]")
   (p "  ld1w {z.m.s}, p0/z, [x0, #1, mul vl]")
   (p "  cmpne p.g.s, p0/z, z.m.s, #0")
   (string-append* (for/list ([i N]) (p "  index z.t~a.s, #~a, #~a" i (index-base i) (index-step i))))
   (p "  eor z.b.d, z.t0.d, z.t1.d")
   (string-append* (for/list ([i (in-range 2 N)]) (p "  add z.b.s, z.b.s, z.t~a.s" i)))
   (p "  movprfx z.a.s, p.g/m, z.b.s")
   (p "  add z.a.s, p.g/m, z.a.s, z.b.s")
   (p "  st1w {z.a.s}, p0, [x1]")
   (p "  ret") (p ".asmp.end_function")))

(define (brk-source mnemonic)
  (string-append
   (p ".asmp.function k export") (p "k:")
   (p "  ptrue p0.b")
   (p "  whilelo p.d.b, xzr, x2")
   (p "  ld1b {z.m.b}, p0/z, [x0]")
   (p "  cmpne p.g.b, p0/z, z.m.b, #0")
   (p "  ld1b {z.q.b}, p0/z, [x0, #1, mul vl]")
   (string-append* (for/list ([i NP]) (p "  cmpeq p.t~a.b, p0/z, z.q.b, #~a" i i)))
   (p "  orr p.n.b, p0/z, p.t0.b, p.t1.b")
   (string-append* (for/list ([i (in-range 2 NP)]) (p "  orr p.n.b, p0/z, p.n.b, p.t~a.b" i)))
   (p "  ~a p.d.b, p.g/m, p.n.b" mnemonic)
   (p "  mov z.r.b, #0")
   (p "  mov z.r.b, p.d/m, #1")
   (p "  st1b {z.r.b}, p0, [x1]")
   (p "  ret") (p ".asmp.end_function")))

;; 运行方式: 'streaming、'sve 或 #f (跑不了), 见文件头
(define run-mode
  (cond
    [(sme-macos?) 'streaming]
    [(linux-hwcap? 'sve) 'sve]
    [(linux-hwcap? 'sme) 'streaming]
    [else #f]))
(define streaming? (not (eq? run-mode 'sve)))

;; 包装: svlb 返回 (流模式) 向量字节数; call_k (在流模式里) 调 k。符号写法跟主机走
(define wrapper
  (string-append
   (format "__asm__(\".globl ~a\\n~a:\\n ~a x0, #1\\n ret\\n\"\n"
           (native-c-symbol "svlb") (native-c-symbol "svlb") (if streaming? "rdsvl" "rdvl"))
   (format "        \".globl ~a\\n~a:\\n stp x29, x30, [sp, #-80]!\\n mov x29, sp\\n\"\n"
           (native-c-symbol "call_k") (native-c-symbol "call_k"))
   "        \" stp d8, d9, [sp, #16]\\n stp d10, d11, [sp, #32]\\n stp d12, d13, [sp, #48]\\n stp d14, d15, [sp, #64]\\n\"\n"
   (format "        \" ~abl ~a\\n~a\"\n"
           (if streaming? "smstart sm\\n " "") (native-c-symbol "k") (if streaming? " smstop sm\\n" ""))
   "        \" ldp d8, d9, [sp, #16]\\n ldp d10, d11, [sp, #32]\\n ldp d12, d13, [sp, #48]\\n ldp d14, d15, [sp, #64]\\n\"\n"
   "        \" ldp x29, x30, [sp], #80\\n ret\\n\");\n"))

(define movprfx-harness
  (string-append
   "#include <stdint.h>\n#include <stdio.h>\n"
   (format "#define N ~a\n" N)
   "extern uint64_t svlb(void);\nextern void call_k(const uint32_t *in, uint32_t *out);\n"
   wrapper
   "static int32_t tv(int i, int l){ int b = (7*i)%31 - 16, s = (3*i)%15 - 7; return b + l*s; }\n"
   #<<C
int main(void){
  int L = (int)(svlb()/4); uint32_t in[2*64], out[64]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  if(L > 64) return 2;
  for(int t=0;t<200;t++){
    for(int i=0;i<2*L;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=(uint32_t)s; }
    for(int l=0;l<L;l++) in[L+l] = (in[L+l]>>3)&1;
    call_k(in,out);
    for(int l=0;l<L;l++){
      uint32_t b = (uint32_t)(tv(0,l) ^ tv(1,l)); for(int i=2;i<N;i++) b += (uint32_t)tv(i,l);
      uint32_t want = in[L+l] ? 2*b : in[l];
      if(out[l]!=want){ if(bad<3) fprintf(stderr,"lane %d got %x want %x\n",l,out[l],want); bad++; }
    }
  }
  printf("lanes=%d bad=%ld/%d\n",L,bad,200*L); return bad!=0;
}

C
   ))

(define (brk-harness after?)
  (string-append
   "#include <stdint.h>\n#include <stdio.h>\n"
   (format "#define N ~a\n#define AFTER ~a\n" NP (if after? 1 0))
   "extern uint64_t svlb(void);\nextern void call_k(const uint8_t *in, uint8_t *out, uint64_t cnt);\n"
   wrapper
   #<<C
int main(void){
  int L = (int)svlb(); uint8_t in[2*256], out[256]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  if(L > 256) return 2;
  for(int t=0;t<200;t++){
    for(int i=0;i<2*L;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=(uint8_t)(s>>11); }
    for(int l=0;l<L;l++){ in[l] = (in[l]>>2)&1; in[L+l] = in[L+l] % (4*N); }
    uint64_t cnt = (uint64_t)(t % (L+1));
    call_k(in,out,cnt);
    int brk = 0;  /* BRKA 含首个 p.g 且 p.n 为真的通道, BRKB 不含 */
    for(int l=0;l<L;l++){
      int g = in[l], nn = in[L+l] < N, d = l < (int)cnt, want;
      if(g){ if(AFTER){ want = !brk; if(nn) brk = 1; } else { if(nn) brk = 1; want = !brk; } }
      else want = d;
      if(out[l]!=want){ if(bad<3) fprintf(stderr,"lane %d got %d want %d\n",l,out[l],want); bad++; }
    }
  }
  printf("lanes=%d bad=%ld/%d\n",L,bad,200*L); return bad!=0;
}

C
   ))

(define (movprfx-spill-source n wide?)
  (string-append
   (p ".asmp.function k export") (p "k:") (p "  .save all") (p "  mov fp, sp")
   (p "  ptrue p0.d") (p "  mov x.p, x0")
   (string-append* (for/list ([i n]) (string-append (p "  ld1d {z.v~a.d}, p0/z, [x.p]" i) (p "  incb x.p"))))
   (if wide?
       (string-append
        (string-append*
         (for/list ([i (in-range 0 (sub1 n))])
           (string-append
            (if (even? i) (p "  movprfx z.w~a, z.v~a" i i) (p "  movprfx z.w~a.d, p0/m, z.v~a.d" i i))
            (p "  add z.w~a.d, p0/m, z.w~a.d, z.v~a.d" i i (add1 i)))))
        (p "  mov z.s.d, z.w0.d")
        (string-append*
         (for/list ([i (in-range 1 (sub1 n))])
           (string-append (p "  lsl z.s.d, z.s.d, #1") (p "  add z.s.d, z.s.d, z.w~a.d" i)))))
       (string-append
        (p "  mov z.s.d, z.v0.d")
        (string-append*
         (for/list ([i (in-range 1 n)])
           (string-append
            (p "  lsl z.s.d, z.s.d, #1")
            (if (even? i) (p "  movprfx z.t, z.s") (p "  movprfx z.t.d, p0/m, z.s.d"))
            (p "  add z.t.d, p0/m, z.t.d, z.v~a.d" i)
            (p "  mov z.s.d, z.t.d"))))))
   (p "  st1d {z.s.d}, p0, [x1]")
   (p "  .restore all") (p "  ret") (p ".asmp.end_function")))

(define (movprfx-spill-harness n wide?)
  (string-append
   "#include <stdint.h>\n#include <stdio.h>\n"
   (format "#define N ~a\n#define WIDE ~a\n" n (if wide? 1 0))
   "extern uint64_t svlb(void);\nextern void call_k(const uint64_t *in, uint64_t *out);\n"
   wrapper
   #<<C
int main(void){
  int L = (int)(svlb()/8); static uint64_t in[N*32]; uint64_t out[32]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  if(L > 32) return 2;
  for(int t=0;t<200;t++){
    for(int i=0;i<N*L;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=s; }
    call_k(in,out);
    for(int l=0;l<L;l++){
      uint64_t a;
      if(WIDE){ a = in[l] + in[L+l]; for(int i=1;i<N-1;i++) a = (a<<1) + in[i*L+l] + in[(i+1)*L+l]; }
      else { a = in[l]; for(int i=1;i<N;i++) a = (a<<1) + in[i*L+l]; }
      if(out[l]!=a){ if(bad<3) fprintf(stderr,"lane %d got %llx want %llx\n",l,(unsigned long long)out[l],(unsigned long long)a); bad++; }
    }
  }
  printf("lanes=%d bad=%ld/%d\n",L,bad,200*L); return bad!=0;
}

C
   ))

(define (user-zlocal-source n)
  (string-append
   (p ".asmp.function k export") (p "k:") (p "  .save all") (p "  mov fp, sp")
   (p "  addvl sp, sp, #-1") (p "  ldr z0, [x2]") (p "  str z0, [x29, #-1, mul vl]")
   (p "  ptrue p0.d") (p "  mov x.p, x0")
   (string-append* (for/list ([i n]) (string-append (p "  ld1d {z.v~a.d}, p0/z, [x.p]" i) (p "  incb x.p"))))
   (p "  mov z.s.d, z.v0.d")
   (string-append* (for/list ([i (in-range 1 n)]) (string-append (p "  lsl z.s.d, z.s.d, #1") (p "  add z.s.d, z.s.d, z.v~a.d" i))))
   (p "  st1d {z.s.d}, p0, [x1]")
   (p "  ldr z0, [x29, #-1, mul vl]") (p "  str z0, [x3]") (p "  addvl sp, sp, #1")
   (p "  .restore all") (p "  ret") (p ".asmp.end_function")))

(define (user-zlocal-harness n)
  (string-append
   "#include <stdint.h>\n#include <stdio.h>\n#include <string.h>\n"
   (format "#define N ~a\n" n)
   "extern uint64_t svlb(void);\nextern void call_k(const uint64_t *in, uint64_t *out, const uint64_t *src, uint64_t *dst);\n"
   wrapper
   #<<C
int main(void){
  int L = (int)(svlb()/8); static uint64_t in[N*32]; uint64_t out[32], src[32], dst[32]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  if(L > 32) return 2;
  for(int t=0;t<200;t++){
    for(int i=0;i<N*L;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=s; }
    for(int l=0;l<L;l++){ s^=s<<13; s^=s>>7; s^=s<<17; src[l]=s; dst[l]=0; }
    call_k(in,out,src,dst);
    for(int l=0;l<L;l++){
      uint64_t a = in[l]; for(int i=1;i<N;i++) a = (a<<1) + in[i*L+l];
      if(out[l]!=a) bad++;
      if(dst[l]!=src[l]){ if(bad<3) fprintf(stderr,"lane %d local %llx want %llx\n",l,(unsigned long long)dst[l],(unsigned long long)src[l]); bad++; }
    }
  }
  printf("lanes=%d bad=%ld/%d\n",L,bad,400*L); return bad!=0;
}

C
   ))

;; 评审 3 R-12: z 值与谓词同时溢出。谓词槽原先排在全部 z 槽之下 (偏移以 PL 计, -(8·nz + k + 1)),
;; 32 个 z 加 1 个谓词时 -257 越界报错; 现在谓词排在 z 槽之上。nz 个 z 值与 np 个谓词都活到最后:
;; p_j = v_j > (j mod 16) - 8, r = Σ_i (p_(i mod np) 处 v_i)
(define (mixed-spill-source nz np)
  (string-append
   (p ".asmp.function k export") (p "k:") (p "  .save all") (p "  mov fp, sp")
   (p "  ptrue p0.s") (p "  mov x.a, x0")
   (string-append* (for/list ([i nz]) (string-append (p "  ld1w {z.v~a.s}, p0/z, [x.a]" i) (p "  incb x.a"))))
   (string-append* (for/list ([j np]) (p "  cmpgt p.c~a.s, p0/z, z.v~a.s, #~a" j j (- (modulo j 16) 8))))
   (p "  mov z.r.s, #0")
   (string-append* (for/list ([i nz]) (p "  add z.r.s, p.c~a/m, z.r.s, z.v~a.s" (modulo i np) i)))
   (p "  st1w {z.r.s}, p0, [x1]")
   (p "  .restore all") (p "  ret") (p ".asmp.end_function")))

(define (mixed-spill-harness nz np)
  (string-append
   "#include <stdint.h>\n#include <stdio.h>\n"
   (format "#define NZ ~a\n#define NP ~a\n" nz np)
   "extern uint64_t svlb(void);\nextern void call_k(const int32_t *in, int32_t *out);\n"
   wrapper
   #<<C
int main(void){
  int L = (int)(svlb()/4); static int32_t in[NZ*64]; int32_t out[64]; uint64_t s=0x9e3779b97f4a7c15ULL; long bad=0;
  if(L > 64) return 2;
  for(int t=0;t<200;t++){
    for(int i=0;i<NZ*L;i++){ s^=s<<13; s^=s>>7; s^=s<<17; in[i]=(int32_t)((s>>17)%201) - 100; }
    call_k(in,out);
    for(int l=0;l<L;l++){
      uint32_t r = 0;
      for(int i=0;i<NZ;i++){ int j = i % NP; if(in[j*L+l] > (j%16) - 8) r += (uint32_t)in[i*L+l]; }
      if((uint32_t)out[l]!=r){ if(bad<3) fprintf(stderr,"lane %d got %x want %x\n",l,(uint32_t)out[l],r); bad++; }
    }
  }
  printf("lanes=%d bad=%ld/%d\n",L,bad,200*L); return bad!=0;
}

C
   ))

(define cases
  (list (list "movprfx z, p/m, z" movprfx-source movprfx-harness)
        (list "用户 z 局部量与 z 溢出" (user-zlocal-source 40) (user-zlocal-harness 40))
        (list "movprfx 与溢出: chain" (movprfx-spill-source 40 #f) (movprfx-spill-harness 40 #f))
        (list "movprfx 与溢出: wide" (movprfx-spill-source 32 #t) (movprfx-spill-harness 32 #t))
        (list "溢出区 44 个 VL" (movprfx-spill-source 40 #t) (movprfx-spill-harness 40 #t))
        (list "brka p, p/m, p" (brk-source "brka") (brk-harness #t))
        (list "brkb p, p/m, p" (brk-source "brkb") (brk-harness #f))
        (list "z 值与谓词同时溢出 nz=72 np=18" (mixed-spill-source 72 18) (mixed-spill-harness 72 18))))


(define streaming-tests
  (test-suite
   "SVE 流模式: 合并谓词的目的"
   (test-case "产物与 C 参考一致"
     (cond
       [(not run-mode)
        (skip-native (format "SVE streaming test on ~a/~a: ~a" (system-type 'os) (system-type 'arch)
                             (cond
                               [(native-linux-aarch64?) "HWCAP 没有 SVE, HWCAP2 没有 SME"]
                               [(native-macos-aarch64?) "sysctl hw.optional.arm.FEAT_SME 不是 1"]
                               [else "要 macOS/aarch64 (FEAT_SME) 或 Linux/aarch64 (SVE 或 SME)"])))]
       [(not (find-executable-path "clang"))
        (skip-native (format "SVE streaming test: clang not found"))]
       [else
        (define dir (make-temporary-file "asmp-sve-streaming-~a" 'directory))
        (dynamic-wind
          void
          (lambda ()
            (for ([c (in-list cases)] [k (in-naturals)])
              (match-define (list name src-text harness-text) c)
              (define src (build-path dir (format "c~a.asm" k)))
              (define harness (build-path dir (format "c~a.c" k)))
              (define asm (build-path dir (format "c~a.s" k)))
              (define exe (build-path dir (format "c~a" k)))
              (write-text src src-text)
              (write-text harness harness-text)
              ;; 这些用例用 addvl 直接改 sp, 汇编器按设计对此给警告。收下 stderr:
              ;; 只允许这一种警告, 别的输出算失败 (raco test 把非空 stderr 算作失败)
              (define warnings (open-output-string))
              (check-equal? (parameterize ([current-error-port warnings])
                              (assemble src #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output asm
                                        #:abi-config abi-config #:default-abi 'aapcs64))
                            0 (format "assemble: ~a" name))
              (for ([line (in-list (regexp-split #rx"\n" (get-output-string warnings)))]
                    #:unless (equal? line ""))
                (check-regexp-match #rx"^警告: .*addvl sp sp .*直接写入 sp" line
                                    (format "assemble: ~a: 未预期的输出" name)))
              ;; 非流模式只给 +sve: 内核里若有 SVE2 指令, 汇编时就拒, 不会到没有 SVE2 的主机上 SIGILL
              (check-true (system* (find-executable-path "clang") "-O1"
                                   (if streaming? "-march=armv9-a+sme+sve2" "-march=armv8.2-a+sve")
                                   harness asm "-o" exe)
                          (format "link: ~a" name))
              (check-true (parameterize ([current-output-port (open-output-nowhere)])
                            (system* exe))
                          name)))
          (lambda () (delete-directory/files dir)))]))))

(module+ test
  (void (run-tests streaming-tests)))

(module+ main
  (void (run-tests streaming-tests)))
