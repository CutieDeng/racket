;; asmp 调度器微架构模型：AMD Zen 5（Ryzen 9 9950X，lan-11）。x86 侧的默认模型
;; （driver/wiring-x86.rkt；AArch64 的默认仍是 data/latency.rktd 的 apple-m，不受本文件影响）。
;; 格式同 data/latency.rktd：延迟单位 = 周期；端口容量 = 每周期该类端口可发射条数。
;; 改此文件即改 x86 的调度模型，或复制为 data/<name>.rktd 后用 --sched-model <name> /
;; ASMP_SCHED_MODEL 选择。
;;
;; 数据来源：全部由 lan-11 上手写 .s 探针实测（gcc 装配，taskset 固定核，perf stat 读
;; cycles:u，取 N 与 2N 两次运行之差，三轮取最小/最大）。探针与原始数字见
;; reviews/rktasm-2026-12-25/reports/znver5.md，探针源码与原始表在
;; reviews/rktasm-2026-12-25/probes/znver5/。延迟 = 单条依赖链的每条周期数；
;; 端口容量与 issue-width = 独立副本（12–16 条链）的每周期条数上限。
;; 从实测条数算容量时要把探针循环自己的 dec+jnz 算进去：那一对宏融合成 1 个宏操作
;; （empty_loop 实测每轮 1.00 周期、1.00 个整数宏操作），它和循环体抢同一批端口。
;; 于是容量 C、循环体 N 条时每条的周期数 = (N+1)/(N·C)，两项关键实测正好落在整数 C 上：
;;   - fuse_cmp_only：N=48，实测 0.170 周期/条。49/(48·6)=0.17014（C=6）；C=5 会是 0.2042。
;;   - mixed_int_vec_thr：N=64，实测 0.127 周期/条。65/(64·8)=0.12695（C=8）；C=7 会是 0.1451。
;; 所以 int 6 与 issue-width 8 是实测值本身给出的整数，不是向上凑的；5.88 与 7.87 条/周期
;; 这两个汇总数就是上面两式的倒数 48/8.1667 与 64/8.125。其余端口的实测条数离整数不这么近
;; （探针循环更短、链数更少），按不超过实测值取整。
;; 没有实测的助记符落到 default-latency / default-port，报告里按 未知 标注；本文件不写
;; 没量过的数。
;;
;; 本格式表达不了的三件事（实测值与模型值的差额，判读时按这里的说明）：
;;   - 占用 > 1 周期的端口：vpclmulqdq 实测 0.50 条/周期、sha256rnds2 与 sha256msg2 实测
;;     0.50 条/周期，格式里端口容量只能是每周期的整数，故写 1，模型会把这三条高估两倍。
;;   - 同一助记符的装载形与存储形（vmovdqu64 既装载又存储）分不开：向量搬运一律归 vmem，
;;     容量取两者较小的 2（zmm 存储实测 1 条/周期）。
;;   - 操作数宽度分不开：lea 的两项式实测 1 周期、三项式 2 周期，取 1（内核里取地址的
;;     lea 都是两项式）；标量装载实测 4 条/周期而向量装载 2 条/周期，故分 ld 与 vmem 两类。
;;
;; call-latency 4：call 到只有 ret 的函数 + 该 ret 实测 4.00 周期。x86 调度器把 call 与
;; .call 当屏障（x86/util/schedule.rkt），所以这个值目前不参与调度，列出以备后用。
;; *load* 是伪助记符：读内存的指令在本核上是一条宏操作（load-op 融合已实测），其延迟 =
;; 助记符的延迟 + 这一项（x86-schedule-config 的 load-latency-mnemonic）。它取的是标量装载的
;; use-to-use 实测值 4.00；向量装载的 use-to-use 延迟本轮未测（只测了吞吐 2 条/周期），
;; 也按这一项算。
((name . znver5)
 (issue-width . 8)                 ; mixed_int_vec_thr：N=64 实测 0.127 周期/条 = 65/(64·8)
 (call-latency . 4)
 (default-latency . 1)
 (default-port . int)
 (default-port-capacity . 6)       ; fuse_cmp_only：N=48 实测 0.170 周期/条 = 49/(48·6)
                                   ; （add_thr14 的 5.23 条/周期是更短循环的下界，不与 6 矛盾）
 (latencies
  ;; 读内存的附加延迟：L1 命中的装载实测 4.00 周期（64 字节步长指针追逐）
  ((*load*) . 4)
  ;; 标量整数走 default-latency 1：add sub and or xor not neg inc movzx cmp test setcc
  ;; adc sbb adcx adox rorx rol ror shl shr sar（立即数与 cl 两种）cmov andn bswap bt
  ;; 与两项式 lea 实测各 1.00 周期（adox 的 OF 链 0.94，adcx 的 CF 链 1.00–1.04）
  ((shld shrd) . 2)
  ((imul mul mulx idiv div) . 3)   ; imul r,r / 一操作数 mul / mulx 低位 各 3.00
  ;; 向量整数 ALU、逻辑、移位、字节级置换：实测各 2.00 周期，128/256/512 位同值
  ((vpaddd vpaddq vpaddb vpaddw vpsubd vpsubq vpsubb vpsubw paddd paddq paddb paddw
    psubd psubq vpxor vpxord vpxorq vpand vpandq vpandd vpandn vpandnq vpor vpord vporq
    pxor pand pandn por vpternlogq vpternlogd vpblendvb vpblendmd vpblendmq pblendw
    vpshufb pshufb vpshufd pshufd vpalignr palignr vinserti32x4 vinserti128
    vpsrlq vpsllq vpsrld vpslld vpsraq vpsrldq vpslldq psrlq psllq psrld pslld psrldq pslldq
    vprold vprorq vprolq vprolvq vpbroadcastd vpbroadcastq vbroadcasti32x4 vbroadcasti128
    vpunpcklqdq vpunpckhqdq vpunpckldq vpunpckhdq punpcklqdq punpckhqdq punpckldq punpckhdq
    vpcmpeqd vpcmpeqq vpcmpuq vpcmpd vpcmpq) . 2)
  ((vpmuludq pmuludq) . 3)
  ((vpermq vextracti64x4) . 4)
  ((vpermd vpermt2q vpermi2q vextracti32x4 vshufi32x4 valignq) . 5)
  ((vpmadd52luq vpmadd52huq) . 4)
  ((vaesenc vaesenclast vaesdec vaesdeclast aesenc aesenclast aesdec aesdeclast) . 4)
  ((vpclmulqdq pclmulqdq) . 5)     ; 实测 5.03
  ((sha256rnds2 sha256msg1) . 4)
  ((sha256msg2) . 6)
  ;; 搬运：寄存器之间的 vmovdq* 被重命名消掉（两条成环实测 0.167 周期/条），仍记 1；
  ;; GPR 与 xmm 之间一来一回实测 3.50 周期、GPR 与掩码之间 4.50 周期，各按一半取整
  ((vmovdqu vmovdqa vmovdqu64 vmovdqa64 vmovdqu32 vmovdqa32 movdqu movdqa mov) . 1)
  ((vmovd vmovq movd movq) . 2)
  ((kmovq kmovd kmovw kmovb) . 2)
  ((kandq kandd kandw kandb korq kord korw korb kxorq kxord
    kshiftlq kshiftld kshiftlw kshiftlb kshiftrq kshiftrd kshiftrw kshiftrb) . 1)
  ;; vzeroupper 实测 1.00 条/周期。x86 调度器把它当屏障（它清的向量寄存器表里没有操作数），
  ;; 所以这一项目前不参与调度，与 call-latency 同样列出以备后用
  ((vzeroupper) . 1))
 (ports
  ;; 实测每周期条数（16 条独立链）：标量 ALU 5.2–5.9、移位 2.6–3.0、乘 2.0（10 条链 3.0）、
  ;; 标量装载 4.0、标量存储 2.0、向量 ALU 4.0、向量置换与向量移位 2.0、向量搬运 2.0、
  ;; AES 2.0、CLMUL 0.5、SHA 0.5–1.3、掩码 2.0
  ((shl shr sal sar rol ror shld shrd rorx shlx shrx sarx) . shift)
  ((imul mul mulx idiv div vpmuludq pmuludq) . mul)
  ((vpshufb vpshufd vpermd vpermq vpermt2q vpermi2q vpalignr valignq vshufi32x4
    vextracti32x4 vextracti64x4 vinserti32x4 vpunpcklqdq vpunpckhqdq vpunpckldq vpunpckhdq
    punpcklqdq punpckhqdq punpckldq punpckhdq pshufb pshufd palignr
    vpsrlq vpsllq vpsrld vpslld vpsraq vpsrldq vpslldq psrlq psllq psrld pslld psrldq pslldq
    vprold vprorq vprolq vprolvq vpbroadcastd vpbroadcastq vbroadcasti32x4 vbroadcasti128) . vshuf)
  ((vmovdqu vmovdqa vmovdqu64 vmovdqa64 vmovdqu32 vmovdqa32 movdqu movdqa
    vmovd vmovq movd movq) . vmem)
  ((vaesenc vaesenclast vaesdec vaesdeclast aesenc aesenclast aesdec aesdeclast) . aes)
  ((vpclmulqdq pclmulqdq) . clmul)
  ((sha256rnds2 sha256msg1 sha256msg2) . sha)
  ((kmovq kmovd kmovw kmovb kandq kandd kandw kandb korq kord korw korb kxorq kxord
    kshiftlq kshiftld kshiftlw kshiftlb kshiftrq kshiftrd kshiftrw kshiftrb
    kortestq kortestd kortestw kortestb ktestq ktestd) . kmask)
  ((vpaddd vpaddq vpaddb vpaddw vpsubd vpsubq vpsubb vpsubw paddd paddq paddb paddw
    psubd psubq vpxor vpxord vpxorq vpand vpandq vpandd vpandn vpandnq vpor vpord vporq
    pxor pand pandn por vpternlogq vpternlogd vpblendvb vpblendmd vpblendmq pblendw
    vpmadd52luq vpmadd52huq vpcmpeqd vpcmpeqq vpcmpuq vpcmpd vpcmpq vzeroupper) . simd))
 (port-capacities
  (int . 6) (shift . 3) (mul . 2) (ld . 4) (st . 2)   ; int 同 default-port-capacity
  (simd . 4) (vshuf . 2) (vmem . 2) (aes . 2) (clmul . 1) (sha . 1) (kmask . 2)))
