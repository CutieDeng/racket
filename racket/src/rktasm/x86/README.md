# rktasm/x86 — x86-64 后端（独立处理逻辑模块）

与 AArch64 管线并列、不共享实现（用户裁定 2026-10-20）；只沿用 directive 约定、
`regen.sh` 的 check/gate/regen 三分工与 C-oracle 差分 harness。规划与数据来源见
`../docs/x86-64-backend-plan.md`。下文路径相对 `racket/src/rktasm`；入口与生成器在 `driver/`，
本目录按 util / component 分层（`../docs/design-structure.md` §0）。

- `driver/x86-xed-convert.rkt [--version V] [--commit C] <xed-checkout> <out.rktd>`：从 Intel XED datafiles 生成规范表
  （ICLASS/ISA_SET/EXTENSION/FLAGS/ATTRIBUTES/OPERANDS，PATTERN 原样保留供后置的编码器）。
  固定版本、sha256、许可归属与一条再生成命令见 `x86/data/README.md`；两张生成表**入库**。
- `x86/component/spec.rkt`（纯定义在 `x86/util/spec.rkt`）：加载 `x86/data/xed-x86.rktd`（生成物，
  入库；由 `driver/x86-xed-convert.rkt` 从 pin 住的 XED checkout 生成，见 `x86/data/README.md`），按助记符 + 操作数形状匹配 XED 形式（legacy/VEX 优先于 EVEX/APX，除非操作数
  本身需要 zmm/k/xmm16+），给出 use/def（显式操作数 + `SUPP` 隐式寄存器，如 `sha256rnds2` 的
  xmm0、`mulx` 的 rdx）与 EFLAGS 读写集。
- `x86/component/parse.rkt`（纯定义在 `x86/util/parse.rkt`）：内核 DSL（Intel 操作数序、GAS Intel 语法）。`.function NAME [export] ( in:/out:/inout: )`
  … `.end`、`.save all|none`、`.rodata NAME [align=N]` … `.end`、`label:`、`.p2align`；虚拟寄存器
  `q./d./w./b.name`、`xmm./ymm./zmm.name`、`k.name`；内存 `[base + index*scale + disp + sym]` 带可选
  `size ptr` 与 `{…}` 修饰。先经共享的 `parser/util/unroll.rkt`（`.for var, lo, hi` / `${expr}`）展开。
- `x86/util/emit.rkt`：输出 `.S`（整体预处理守卫、`.intel_syntax noprefix`、被调用者保存寄存器自动保存恢复、
  用到 ymm/zmm 时 `ret` 前自动 `vzeroupper`、局部标号改名 `.L<fn>_<label>`）。守卫、符号与段指示、调用后缀、
  文件尾、展开信息的写法来自目标格式数据（`elf`、`coff`，见「目标格式」一节）；一个输出文件可含多个
  （调用约定，目标格式）变体，各在自己的 `#if`/`#elif` 分支里。macOS 的 x86-64 保持 C/intrinsics 路径。
- `driver/x86-as.rkt`：驱动。`racket driver/x86-as.rkt [-o out.S] [--roundtrip] [--assembler NAME] [--disassembler NAME] [--tool-timeout SECONDS] [--dump-usedef] [--dump-alloc] [--abi NAME] [--format NAME] [--also ABI:FORMAT]… [--suspicious CATEGORY=ACTION]… [--suspicious-in ABI:CATEGORY=ACTION]… [--suspicious-default ACTION] [--sched] [--sched-only NAME,…] [--sched-model NAME] in.asm`
  （`--abi` 以后的选项见「调用约定」「目标格式」「诊断分级」）。
  `--roundtrip` 对每个变体各做一次：按该目标格式的 `assembler-target` 汇编成目标文件，再读回，比对助记符序列
  （parse→emit→assemble→disassemble 闭环）。比对的一方是发射器逐条上报的指令（`current-instruction-listener`），
  含该变体约定的序言与尾部（push/pop、`sub`/`add rsp`、向量保存恢复、`vzeroupper`），不再按助记符过滤；两侧只
  去掉填充（nop 形式、`data16`/`cs` 前缀与 `xchg`）。条件码按 XED 的唯一拼法归一（`je`=`jz`，
  `x86/util/spec.rkt` 的 `canonical-mnemonic`）后**保留条件**：`je` 读回成 `jne` 算不一致。

  汇编器与反汇编器是数据（`config/x86-toolchains.rktd`，`x86/component/toolchain.rkt` 读，
  `x86/util/toolchain.rkt` 校验与纯计算），两者**独立**选取——目标文件是中立交换格式，clang 汇编的可以用
  GNU objdump 读回。默认取各自表里第一个「本机装了、且对得上该目标」的条目（`llvm`=clang + llvm-objdump，
  `gnu`=gcc + GNU objdump）；`--assembler NAME` / `--disassembler NAME` 指定一个，指定表里没有的名字报错退出 1。
  条目字段：候选程序名（可写成命令，如 `xcrun llvm-objdump`，`{target}` 为目标三元组）、`--version` 必须匹配的
  正则（Apple 的 `/usr/bin/gcc` 实为 clang、Mac 的 `/usr/bin/objdump` 实为 llvm-objdump，靠它排除）、命令行、
  目标的给法（`argument`：clang 的 `--target=`；`program`：gcc 没有该选项，程序自身的 `-dumpmachine` 必须与
  该变体目标同 CPU 同系统）、汇编器「不支持该目标」的 stderr 正则、反汇编输出行的正则（第 1 组为助记符）、
  助记符改写（见下）、以及每个程序的时限 `timeout`（默认 60 秒，`--tool-timeout` 覆盖）。该时限是**整次调用**的
  上限，不只是等待被启动的那个进程：管道是继承的，gcc 这类驱动会另起 `as`、`cc1`，被杀之后孙进程仍持有写端，
  按 EOF 等就变成等孙进程而不是等 `timeout`（`x86/component/toolchain.rkt` 的 `run-bounded`，
  `test/x86/roundtrip-tests.rkt` 用一个留下子进程的包装脚本实测 2 秒限额确实 2 秒结束）。读输出被截断时该变体一律
  判「未检查」，截断不会把不一致变成一致。三元组只比 CPU 与系统，
  vendor/environment 词不参与；系统词表是封闭的，表里没有的词不猜（`triple-system` 返回 `#f`，该变体判为未检查）。

  助记符改写（`mnemonic-rewrite`）只记反汇编器把 imm8 折进名字的拼法，且必须是同一条指令：
  `vpcmpuq k1,zmm8,zmm2,0x1` 两种 objdump 都读回成 `vpcmpltuq`；GNU objdump 还把 `(V)PCLMULQDQ` 的 imm8 折成
  `vpclmullqlqdq` 一类（binutils `opcodes/i386-dis.c` 的 `PCLMUL_Fixup`），llvm-objdump 不折。这些折叠名在
  XED 指令表里**不存在**（`spec-forms` 为 0 条），所以改写不可能把一条真指令变成另一条真指令；
  `vpcmpeqb`/`vpcmpgtb` 是独立指令，不参与改写。`test/x86/roundtrip-tests.rkt` 对表里每条改写做这项检查
  （改写后的名字在 XED 表里必须 0 条形式）。代价：发射器若写**有符号**的 `vpcmp{b,w,d,q}` 且 imm8 取 0（eq）或
  6（gt），反汇编器折出来的 `vpcmpeqd` 一类是真指令、不被改写，这条会被报成不一致——这是误报，但方向是「报错」
  而不是「放过」，且改写它反而会掩盖真把 `vpcmpd` 写成 `vpcmpeqd` 的缺陷，所以不改写。当前 25 个内核只用到
  `vpcmpuq`（14 处）与 `vpcmpeqd`（64 处），不触发（`grep -hoE '^        vpcmp[a-z]*' rktcrypto_*.S | sort | uniq -c`）。

  本机没有能产出该目标的汇编器、没有反汇编器、程序超时、或反汇编器在目标文件上失败时，该变体打印
  `roundtrip: … NOT CHECKED: 原因`，并逐条列出看过的候选程序与它各是什么；**不会**被当成一致。
  汇编器**告警但仍退出 0**（GNU as 与 clang 都是告警后继续）时，退出码里看不到它，所以把两个程序在成功路径上
  打印的文本按「可能的混淆代码」一级原样报出（`roundtrip: … possibly confusing code: a program printed this
  while accepting the output`），不计入退出码、也不丢弃。当前 25 个内核在两条链上都没有这种输出
  （lan-11：对 24 个 ELF 变体逐个 `gcc -c`，`find … -name '*.err' -size +0 | wc -l` 为 0），所以这是机制而非现存实例。
  检查范围：比对的是助记符序列，期望序列由发射器在写出每条指令时记录。它能查出「汇编器读回的指令与发射器写出的不同」，
  查不出发射器逻辑本身的错误（序言/尾部的偏移量、pop 顺序、保存的寄存器条数），也查不出操作数与立即数的差异
  （只比名字）；这部分由执行门禁检查（`regen-x86.sh gate`、`gate-win64` 的 callee-saved 与结果比对）。
  退出码：3 有变体不一致，2 汇编器拒绝，5 一个变体都没检查成（本机根本跑不了 round trip），
  4 检查了一部分、另一部分未检查，0 全部检查且一致。4 与 5 分开是因为「只检查了一部分」可以由上层
  按本机情况接受（`regen-x86.sh` 的 `RT_UNCHECKED=warn`），而「一个都没检查」不可以：上层的这个开关
  不得把「没跑 round trip」的运行变成通过。`RT_UNCHECKED` 只认 `fail`（默认）与 `warn`，别的取值
  （`Warn`、`true`、带尾空格）按调用方的错误报，`regen-x86.sh` 退出 2，不当成 `fail` 读。
  失败分三类，按异常类型区分（`driver/x86-as.rkt` 的 `report-failure`）：对输入的诊断（一行，指出输入
  文件与行号）；生成表缺失（`x86/util/data-file.rkt` 的 `exn:fail:x86-data`，见下）；其余一律按 rktasm
  的内部错误报，措辞不变。
  环境变量（在装配层 `driver/wiring-x86.rkt` 读，默认值即树里的位置）：`ASMP_X86_DATA` 生成表目录
  （默认 `x86/data`）、`ASMP_X86_CONFIG` 配置数据目录（默认 `config`）。后者对驱动自己读的
  `x86-abi.rktd`/`x86-object-formats.rktd`/`x86-diagnostics.rktd`/`x86-toolchains.rktd` 与组件读的
  `x86-assembler-names.rktd`/`x86-isa-levels.rktd` 一视同仁（驱动从装配层取同一个目录），缺文件时
  按环境问题报（同 `exn:fail:x86-data`，措辞里说明它是手写入库的配置数据），不报成「输入读不了」。

生成表缺失不是 rktasm 的缺陷，也不是对输入的诊断，而是检出不完整：驱动单独报一条，指出缺的文件与写出
它的命令（`sh x86/data/prepare-xed.sh regen`；表目录被 `ASMP_X86_DATA` 搬走时命令带上 `XED_OUT=<该目录>`）。表在而读不出来（截断、损坏）仍按内部错误报。两张表的
固定版本、sha256、许可归属与入库理由见 `x86/data/README.md`。

内核源在 `racket/src/crypto/asm/x86/<kernel>.asm`，维护脚本 `racket/src/crypto/asm/x86/regen-x86.sh`
（`regen <kernel>` / `check [kernel]`（字节级再生稳定）/ `gate [kernel]`（仅 x86-64 Linux：
gcc 编 harness + 已提交 `.S`，对 C/intrinsics oracle 差分 + KAT + `BENCH` 行））。

- `x86/util/schedule.rkt`（组件 `x86/component/schedule.rkt`）：操作级列表调度，默认关闭，模型
  `data/latency-znver5.rktd`（见「调度」一节）。寄存器键与分配器共用 `x86/util/regkey.rkt`。
- `x86/util/regalloc.rkt`：虚拟寄存器 → 物理寄存器。指令级活跃性（标号/跳转构成的控制流）、含显式与隐式物理
  寄存器的干涉图（vreg 不会落在正承载 `sha256rnds2` 隐式操作数的 xmm0 上，但 xmm0 空闲时可复用）、
  拷贝合并（Briggs/George，合并后的自拷贝删除；只合并传送宽度不小于两端寄存器用到的最宽宽度的传送：虚拟寄存器按它在本函数里出现过的最宽视图，物理 GPR 与掩码寄存器按整个寄存器，物理向量寄存器按它在本函数里出现过的最宽视图（至少 xmm），带写掩码修饰的传送不算拷贝，`kmovb`/`kmovw`/`kmovd` 按助记符的位数。`mov eax, eax`、`kmovb k1, k1`、VEX 的 `vmovdqa xmm0, xmm0` 会清高位，不是空操作，留在输出里）、Chaitin-Briggs simplify-select；不溢出（寄存器不够时
  报错并指出压力点）。`in:`/`inout:`/`out:` 按调用约定（见「调用约定」一节）预着色：整数实参 rdi rsi rdx rcx r8 r9、向量实参 xmm0–7、
  整数结果 rax rdx、向量结果 xmm0 xmm1；
  一个 vreg 全函数一个物理寄存器（不切分活跃区间）；节点顺序=首次出现顺序，再生字节稳定。
  池：GPR 15 个（无 rsp）、向量 xmm0–15、掩码 k1–k7。`driver/x86-as.rkt --dump-alloc` 打印映射。
  主机端检查 `test/x86/alloc-tests.rkt`（不需 x86 硬件；需要 `x86/data/xed-x86.rktd`，已入库）。
  16/8 位视图的纯写（`mov w.a, w.b`、`setc b.a`、`mov ax, 1`、`xor w.a, w.a`，含隐式的 `cwd` 等）保留寄存器其余位
  （32 位写清零高 32 位，仍是纯定义）：分配器按寄存器做一次「此后被读到多高」的后向分析（0/8/16/64 位），之后
  有更宽的读时该写同时计为 use（旧值跨该写活跃、与该写同一 web）；之后只读不超过所写宽度时仍是纯定义。只有经
  32 位或更宽视图的写才终止对高位的需求：读改写的窄操作（`add b.a, 1`、`xor w.a, w.t`、`cmovc w.a, w.t`、
  `xchg b.a, b.t`）与窄纯写一样让需求穿过。`out:` 在 `ret` 处按签名声明的视图宽度读。溢出的值遇到窄写一律先从槽
  装入临时量再写再整体存回。清零惯用法要求两个操作数是同一寄存器的同一部分（`xor al, ah` 读 rax）。规范表侧 `instr-use-def` 把这类写同时列为 use，
  `instr-use-def*` 把它们单列。
  `ah ch dh bh` 归属 rax rcx rdx rbx（表里的 4–7 是编码号）；写它们只换第 8–15 位，寄存器此后任何部分被读时都计为
  use。它们不能与 REX 前缀同处一条指令：同一指令里的虚拟寄存器不会分到 r8–r15，字节视图也不会分到 rsi rdi rbp
  （落在这些寄存器上的入参在入口拷出）；写不出编码的组合（`mov ah, r8b`、`movzx rax, ah`）由分配器报错。

- EVEX 修饰（X3-1a 起）：`zmm.x{k.m}{z}`、`[mem]{1to16}` 由解析器保存为结构化数据；规范表把 XED 的
  写掩码（MASK1）与广播伪操作数剔出语法操作数列表，掩码寄存器计为 use、合并掩码（无 `{z}`）计为目标的
  use；分配器给 k1–k7 着色并改写修饰；回读比对归一化 llvm-objdump 打印的 `vpcmp{eq,lt,…}` 别名。
  VAES/VPCLMULQDQ 没有嵌入广播（`{1toN}` 对 `vaesenc` 非法，用 `vbroadcasti32x4` 到寄存器）。
  修饰是否适用由指令形式决定（见「操作数文法与逐字段校验」）：写掩码与 `{z}` 只在第一个操作数上，
  `{1toN}` 的 N 必须等于该形式的元素个数，`{sae}`/`{rn-sae}` 等选中表里带 SAE/舍入的形式。

- `.simd sse|avx2|avx512`（函数内）：向量池 16 或 32 个寄存器。xmm16–31 只有 EVEX 编码：虚拟寄存器只要
  出现在一条对其操作数没有 EVEX 形式的指令里（不带 VEX 前缀的指令，或同名助记符下没有 AVX-512 形式的
  VEX 指令，如 `vpxor`、`vmovdqu`），就只在 xmm0–15 里分配（判据：把该指令的虚拟向量寄存器换成 31 号
  去查表）；0–15 不够时溢出其他值，都被占满时报错 `no-evex-form`。直接写 `xmm16+` 配这类指令报错
  `no-evex-form`。不替换助记符（`vpxor` 不会变成 `vpxorq`）。
- `.frame N`（函数内）：N 字节栈暂存，正文用 `[rsp + off]` 访问；发射器在 push 之后 `sub rsp`、每个 `ret`
  前 `add rsp`，并按返回地址 + push 数把大小补到 16 字节对齐。
- `.macro NAME p1, p2 … .endm` / `NAME(a, b)`：参数化文本宏（`x86/util/macro.rkt`，体内 `\p1`、`\@` 为每次展开
  的计数器），在 `.for` 展开之前展开，可嵌套、可含 `.for`。宏在 `.for` 里使用时，`\@` 另带各层循环变量的
  `${var}`，所以展开后的每份拷贝有各自的标号（此前各拷贝标号相同，汇编器报重复定义）。同一函数内标号
  重复定义报错（`duplicate-label`）。
- `${expr}` 在任何一行都求值（解析器把整个源包进一个隐式单次 `.for`），宏参数可直接参与算术。
- 分配器把清零惯用法（`xor r, r`、`sub r, r`、`pxor/vpxorq x, x`）视为纯定义而非读取（否则一个在出口处
  `xor d.ret, d.ret` 的 out 寄存器会从入口一直活到出口）；寄存器不足时错误信息列出压力点的活跃值。
- 溢出：着色失败时分配器选压力点上"活跃最久、提及最少"的值放进帧槽（每次读取前装入短命临时量、每次定义后
  存回；GPR 8 B、向量 64 B 槽，用 `mov`/`vmovdqu64`/`kmovq` 或 `kmovw`，不动标志位，adc/adox 链安全），重做分配直到成功；
  掩码的搬运指令按函数用到的指令集选：函数里有 AVX512BW 形式的指令（按匹配到的形式的 isa-set 判定）时用
  `kmovq`（64 位，AVX512BW 才有）；没有时用 `kmovw`（AVX512F，只搬 16 位并清高位），条件是写该掩码的每条
  指令都属于 AVX512F/DQ/CD（这些指令集的掩码结果至多 16 位、高位为 0）；有一条不属于（例如
  AVX512_BITALG 的 `vpshufbitqmb`）就报错 `mask-spill`，不猜宽度。
  溢出区放在 `.frame` 区之上，发射器自动扩帧。`driver/x86-as.rkt --dump-alloc` 打印 `spilled name@off`。
- `.call NAME(a, b, …)`：SysV 调用（≤6 个寄存器实参；实参先进临时量再进 rdi rsi rdx rcx r8 r9，`[mem]`
  用 lea 取址），调用指令定义全部 caller-saved GPR、全部向量与掩码寄存器（跨调用活跃的值自动落到
  callee-saved 寄存器或溢出），结果在 rax；发射 `call NAME@PLT`，并保证调用点 rsp 16 字节对齐。
- ABI 预着色的兜底：入参/出参若跨越其 ABI 寄存器的重定义（如跨 `.call` 存活），分配器自动在入口拷出
  （或在每个 `ret` 前拷入 rax），不再报 "argument conflicts with its register"。`inout:` 参数没有这个兜底
  （需要入口拷出加每个 `ret` 前拷回，未实现）：不能留在其 ABI 寄存器时分配器报错。
- 内核合成配方（X25519 阶梯、P-256 点运算）：把域运算体写成内存操作数宏（参数为"基址 + 偏移"文本，
  如 `rsp + 32`、`q.p + 64`），临时量放 `.frame` 槽，一次调用完成整步，消掉调用/push/pop 开销。

现状（X3-5f，2026-10-23）：内核 `sha256`（SHA-NI）、`aes_ctr_vaes`（VAES+AVX-512 CTR）、`ghash_vpclmul`
（VPCLMULQDQ GHASH）、`gcm_vaes`（AES-GCM 单趟融合，上下文结构体传参）、`chacha20_avx512`（16 块/单元，
`.simd avx512`）、`poly1305_x86`（MULX radix-2^64）、`chacha20poly1305_x86`（向量 ChaCha + 标量 Poly 融合）、`p256_mul_x86`（MULX/ADX 蒙哥马利乘）、`keccak_avx512`（Keccak-f[1600] 平面布局 + x2 双态）、分配器已按 def-use web 拆分重名值（到达定义 + 并查集；cmovcc 条件写按读改写；掩码修饰符读参与重命名；向量溢出按函数宽度）；`chacha20_avx512` 加双组 32 块内核（2048 字节单位，32 zmm 全作状态，15 GB/s）、`gcm_vaes` 已重排为 AES 轮与前一块 GHASH 在程序序中交错（发射器 `racket/src/crypto/asm/gen/gcm-vaes-x86.rkt`，Karatsuba + x^-1 预乘表，内核 4.1→2.8 周期/块）、`sha512_x86`（标量 rorx）+ `sha512_avx512`（AVX-512VL 四字向量调度，标量轮）、`poly1305_ifma`（AVX-512 IFMA 八路）、`keccak_scalar`（单流标量 Keccak）、P-256 点运算、X25519 整步阶梯、Ed25519 点运算（madd/add/dbl 宏合成 + AVX-512 常数时间 comb 查表，fe64 路径 sign 9.1 / verify 24.8 µs）已落地并由 C 分派；lan-11 gate 全部 0 mismatch。GCM 的 H 表改为单趟内核（缩放域内相乘，16 KB 每次调用 −25 ns，与 OpenSSL 持平）。展开密钥 API（`aead-expand-key`，GCM 表预置）与 Ed25519 展开私钥已加；回退层（与同机屏蔽位的 OpenSSL 对照 0.90–1.02×）：`chacha20_avx2`/`chacha20_ssse3`、`poly1305_avx2`、`gcm_aesni`（VEX）/`gcm_aesni_sse`（同一发射器 `--sse`）、Ed25519 AVX2 查表、`poly1305_sse2`（无 AVX2 且无 BMI2 的层，四块两组两路 6.4 GB/s，与 MULX 持平）、`sha256_avx2`（无 SHA-NI：0.98× OpenSSL AVX2 路径）。GCM 的 E(J0) 与 H 由两块交错 AES-NI 一次算出（每次调用 −15…−48 周期），融合路径阈值三层统一 256 字节（256–511 字节 −21…−25%）；ChaCha20-Poly1305 回退层改融合内核 `chacha20poly1305_avx2`/`chacha20poly1305_ssse3`（向量 ChaCha + MULX Poly 摊入 40 个 QR 槽，同屏蔽 OpenSSL 对照 AVX2 层 1.34–1.37×、SSE 层 1.21×，原 0.90/0.87）；ChaCha20 单独：SSSE3 两组四块内核（b 行驻寄存器、a/c/d 帧槽、半 QR 交错发射）122.8 周期/块 = OpenSSL 4x 的 1.18–1.24×，AVX2 c 行方案 78.1 周期/块 1.01–1.07×；无 SHA-NI SHA-256 两块 ymm 调度 361 周期/块与 OpenSSL 逐周期持平；本核向量整数操作依赖链延迟实测 2 周期（`docs/x86-64-backend-plan.md` X3-5f）
待做：GCM 调优（2-clmul 约简、轮密钥常驻）、两地址改写；`.frame`、`.call` 破坏集已落地（上文），`.alloca` 未实现。Zen 5 调度模型（X1-3）已落地，见下「调度」一节。

## 调度（操作级列表调度，X1-3）

`x86/util/schedule.rkt`（组件 `x86/component/schedule.rkt`）在**校验之后、寄存器分配之前**，对每个函数的
每个可调度区段重排指令，把独立的长延迟操作塞进关键链的延迟阴影里。只调度一次（不是每个调用约定变体各一次）：
每条控制转移都是屏障，`call` 与 `.call` 也是，所以被调方破坏哪些寄存器、用哪个调用约定都影响不到重排结果。

**默认关闭。** 开法三种，一个函数被调度当且仅当：

- 函数体里写了 `.sched on`（内核「要求」调度的方式，优先于下面两条）；或
- `--sched`（等价 `ASMP_SCHED=1`）或 `--sched-only NAME,...`（等价 `ASMP_SCHED_ONLY=fn1,fn2`）点到它，
  且函数没写 `.sched off`。

没有内核写 `.sched on`，所以 `regen-x86.sh check` 的产物逐字节不变（25/25 已验证）。

**微架构模型**：`data/latency-znver5.rktd`，格式与 AArch64 侧的 `data/latency.rktd` 相同（`sched-model`
结构与名字解析在 `pipeline/util/sched-model.rkt`，是两条管线唯一共用的东西；AArch64 的默认模型 apple-m 不受
影响）。**文件由 `x86/component/schedule.rkt` 自己读**，目录由配置节给它（与 `x86/component/spec.rkt` 读
`x86/data` 同形），所以 `driver/wiring-x86.rkt` 只 require `x86/` 与 `system/` 的模块。
`--sched-model <名字或路径>` / `ASMP_SCHED_MODEL` 换模型，名字按 `data/<名字>.rktd` 解析，x86 默认
`latency-znver5`。模型文件每个实例只读一次。**默认的那个模型**只在真要调度时读，不调度的运行不碰它；
**由 `--sched-model` 或 `ASMP_SCHED_MODEL` 点名的模型一律在读完旗标之后立刻读**，哪怕这次运行一个函数也不
调度——这次运行自己点了名，名字解析不了就是这次调用的错，不是输入的错；AArch64 侧的 `ASMP_SCHED_MODEL`
同样在配置期装载（`driver/wiring.rkt`），两边一致。
读不了或定义非法时报**配置错误**（`配置错误: <设置>=<名字>: ...`，退出 1），不是 "internal error"——装包漏文件、
合并残留是部署问题，不是 rktasm 的缺陷。模型里的每个延迟与端口容量都是 lan-11（Ryzen 9 9950X，Zen 5）上实测的，
量法与原始数字见报告 `znver5.md`，探针源码与原始表在它旁边的 `probes/znver5/`——**两者都不在仓库里**
（本轮的报告与探针都留在仓库外的 `reviews/rktasm-2026-12-25/` 下）；文件开头记了三件这个格式表达不了的事（端口占用 > 1 周期、
同一助记符的装载形与存储形、操作数宽度），以及由实测条数算端口容量时要把循环自己的 `dec`+`jnz` 宏操作算进去。

**依赖**（区段内，i 在 j 之前）：

- 寄存器 RAW/WAR/WAW，键同分配器（`x86/util/regkey.rkt`，整个寄存器一个键；窄写按规范表同时算读）。
- 标志**逐位**建模，且按活跃性：读看到到达它的那次写、读之后的写不得提前、「活的」写（区段内有读看到它，
  或是该标志在区段内最后一次写——区段后面可能是 jcc）之前的写不得越过它。两次没人读的写之间不定序：
  这正是 `adcx`（只动 CF）与 `adox`（只动 OF）两条进位链能交错、而每一环都读 CF 的 `adc` 链保持原序的原因。
  若按「写标志即定序」建模，x86 的 ALU 指令几乎全写六个标志，整个内核会被串死。
- 访存：存储与每一条可能别名的访存定序，两条装载之间不定序。**什么算一次访存由规范表的操作数角色定**
  （`form-memory-accesses`），不看操作数文本的形状：`lea` 的地址操作数写法与内存操作数一样而不碰内存，
  `stosq` 碰内存却没有操作数可看（隐式操作数，拿不到地址，于是与区段内每一条访存都算别名）。基址键、索引与比例相同、两边宽度已知且
  字节区间不相交时判为不别名（`[rsp + 0]` 与 `[rsp + 32]`、同一基址不同偏移），其余一律别名。
  基址在两条访存之间被改写时，基址上的寄存器边已经把它们定了序，所以比较偏移只会用在不动的基址上。
  `ASMP_SCHED_NOMEMDIS=1` 关掉消歧（一切别名）。

**屏障**（两侧不交叉，原样写回）：**按构造默认拒绝，不靠助记符名单**。上面三样（有分配键的寄存器、表里的
标志、访存）就是这个模型全部的字段；一条指令只有在**规范表说它做的每一件事都落在这三样里**时才可以移动，
否则它成为屏障。判定在 `x86/util/spec.rkt` 的 `form-effects-beyond-model`，它只读表（XED category、form 的
attribute 列表、每个操作数的角色/读写动作/suppressed 标志、FLAGS 行），返回「这条指令做了哪些这里没有字段的
事」，四重默认拒绝：

1. **category 必须在允许名单里**——`categories-within-model` 列出表里 97 个 category 中的 55 个，即「成员的全部效果都在
   操作数列表与 FLAGS 行里」的那些。不在名单里的（端口 I/O `IO`、保护键 `PKU`、用户态监视 `WAITPKG`、
   trace 流 `PTWRITE`、Key Locker、FS/GS 基址、PadLock、每条控制转移……）一律是屏障；**将来 XED 新增的
   category 也不在名单里**，所以新指令在有人归类之前默认是屏障。
2. 名单之内，再逐 form 查：表里标为 `suppressed` 的操作数解析出的寄存器**没有分配键**（读或写都算；
   `push`/`pop`/`leave`/`enter`/`call` 的 `stackpush`/`stackpop`、`ldmxcsr`/`stmxcsr` 的 `mxcsr`、
   `rdtsc` 的 `tsc`）、模型没有字段的操作数角色（串指令的 suppressed 段寄存器 `SEG0`、`mov` 的 moffs 形式的
   `BASE0`/`INDEX`、远指针 `PTR`）、带 `LOCKED`/`ATOMIC` 属性（`xchg r, [m]` 隐含锁、APX 的 `aadd` 一族）、
   带 `xmm_state_*` / `x87_mmx_state_*` / `X87_CONTROL` 属性（`vzeroupper`、`vzeroall`、`emms`、
   `fxrstor`、`xrstor` 一族）、带 `RING0`、带 `SPECIAL_AGEN_REQUIRED`（每条 gather/scatter：它们碰的字节不是
   「基址 + 索引×比例 + 偏移」的一段，没有可比较的字节区间），以及**表里一条效果都没列的 form**
   ——`mfence`/`lfence`/`sfence`/`pause`/`serialize`/`endbr64`/`ud2` 都在这里：操作数为空、FLAGS 行为空，
   模型看到的是「这条指令什么也不做」，而那正是栅栏被搬走的原因。
3. **写了一个「模型排不了序」的标志**也算拒绝。标志之所以是模型的一个字段，只因为能由它建边，而标志边是
   把一次写排到一次**读**之前；某个标志若没有任何**模型之内**的 form 去测它，那么写它的指令有字段却没有
   读者，边建不起来，指令照样乱动。`orderable-flags` 因此是**允许名单**，只列六个条件码
   `cf of sf zf af pf`：`cf`/`of`/`sf`/`zf`/`pf` 被表里成百上千条普通指令测到；`af` 的读者在**调度器这一层**是
   `lahf` 加上 `aas`/`daa`/`das`——`barrier-reasons` 自己不查 `form-64-bit-mode?`，这三条在这里匹配得上 form
   也确实读 `af`，把它们挡在 64 位程序之外的是后面的操作数检查与寄存器分配（表里 `DAA` 第 5 字段是 `not64`）；
   `af-tst` 七个 class 里余下的 `PUSHF`/`PUSHFD`/`PUSHFQ` 是屏障，
   但**有一个读者就够把边建起来**，而且 `af` 是普通数据流标志，没有 `if`/`df` 那种机器状态语义，所以不必当
   屏障。表所命名的其余标志（`if`、`df`、`ac`、`iopl`、`vif`、`vip`、`vm`、`nt`、
   `rf`、`tf`、`id` 与 x87 的 `fc0`–`fc3`）**只被本来就是屏障的指令测到**（`pushf`/`popf` 走栈、串指令带
   suppressed 段寄存器、`in`/`out` 属 `IO`、`int`/`iret` 是控制转移、VTX 与 x87 在拒绝名单里），所以写它们
   一律屏障：`cli`/`sti`（写 `if`）与 `cld`/`std`（写 `df`）就是这么拒掉的，**名字同样没有写进任何名单**。
   哪个标志可排序取自表（扫 FLAGS 行的 `<标志>-tst`，审计脚本 `driver/x86-audit-table.rkt`，它按默认拒绝
   的规则对着原始表自己重述一遍、不从 `x86/util/spec.rkt` 导入，所以那边写错了也盖不住这里）；
   将来 XED 新命名的标志不在
   允许名单里，于是默认拒绝，而拒绝只会多出不必要的屏障，不会放走本该定序的指令。
   这些标志的**读**不另设规则：每一次写都已是屏障，所以区段内它们不动，与 rsp 同理。
4. **问不出答案也算拒绝**：表里没有匹配这些操作数的 form、`instr-use-def` 拒绝某个隐式操作数的查找名或动作
   （抛异常），都判屏障，绝不判通过。

这样一来 `mfence`/`lfence`/`sfence`、`push`/`pop`、`call`/`ret`、串指令、带锁的读改写、`vzeroupper`、端口 I/O
与 `cli`/`sti`/`cld`/`std` 都是**由表推出来的**屏障，文件里没有写它们的名字。`.call` 也在其中：解析器把
`.call g(a)` 变成助记符 `call`，操作数是一个 `(label g)` 加上实参寄存器，表里没有 form 对得上这串操作数，
于是经 `form-effects-beyond-model` 以 **`(no-form)`** 判屏障——既不是按 XED category `CALL` 拒的，也不是调度器
自己判的。调度器自己判的只有两样：`.directive` 与 `rep` 前缀（解析器把它折进助记符，`rep_movsb`，没有 form
对得上），因为它们是本模块形状的事而不是指令的效果。

名单里只剩**例外**，每条写了理由：`cpuid`（serializing，表里只记了 eax/ebx/ecx/edx）、`clflush`（回写并失效
一条缓存行，表里记成一次普通的内存读）、`ud0`/`ud1`（抛 #UD，必须在写的位置抛；`ud2`/`udb` 的表项是空的，
已被第 2 条拒绝）、`bt`/`bts`/`btr`/`btc` **带内存操作数且位偏移在寄存器里**的那些 form（访问的字节在表所描述
的操作数之外，`mem-descriptor` 比较的字节区间是错的——**这一条是查「规则之后还能动的类」时按手册补的，
表里推不出来**），反方向的例外有两条：`nop`（整条指令的效果确实是空的）与 **rsp/rip 的读**
（rsp 的每一次写都是屏障，所以区段内 rsp 不动，`mem-descriptor` 按名字比较没有键的基址正是靠这一点；
rip 只有控制转移会写，而控制转移都是屏障）。

`ASMP_SCHED_DEBUG=1` 对每条屏障打一行 `[sched] <函数>: barrier <指令>: <理由>`，理由就是上面那些标签
（`(no-visible-effect)`、`(attribute LOCKED)`、`(unkeyed-write stackpush)`、`(category IO)`……）：
默认拒绝多出来的屏障必须能逐条读回来，否则没法复查。

**确定性**：优先级平手时取输入里靠前的，同输入同输出，再生字节稳定。

**调参**（都有默认值，见 `system/util/config.rkt` 的 `x86-schedule-config` 与 `driver/wiring-x86.rkt` 的
`default-x86-schedule`）：`ASMP_SCHED_IDENTITY=1` 只过管线不重排、`ASMP_SCHED_PORTS=0` 关端口模型、
`ASMP_SCHED_ISSUE` 改每周期发射数（默认取模型的 8）、`ASMP_SCHED_MAXDIST` 限制离原序的距离、
`ASMP_SCHED_PRIO=cp|pmin|blend` 换优先级、`ASMP_SCHED_PLIMIT` 改压力阈值（给 GPR 的上限，向量与掩码按
默认值的差额跟着动；默认 GPR 13、向量 14、掩码 5，池是 15/16/7 且分配器不切分活跃区间）、
`ASMP_SCHED_DEBUG=1` 每个区段向 stderr 打一行 `[sched] <函数>: region n=<条数> moved=<位置变了的条数>`，
每条屏障再打一行 `[sched] <函数>: barrier <指令>: <理由>`（见上「屏障」一节）。

**代价**。结构上的那部分与机器无关：接线在默认路径（不调度）上多装 8 个 rktasm 模块
（`driver/wiring-x86.rkt` 从 8 个涨到 16 个：调度器的 pass、组件、模型格式、regkey 与解析，以及数据文件定位）。这是「每个接口
都由 wiring 装配」这条规则的固定代价，没有改：按需装配要么绕过组件层，要么把接口声明搬出 util，两样都破坏
`test/structure-test.rkt` 查的分层。建图是区段内两两比较（O(n²)），所以单一大区段的函数最贵；
`ASMP_SCHED_MAXDIST` 限制的只是挑选时离原序的距离，**不改变已经建好的依赖图**，压不下内存。
若将来默认开调度或给内核加 `.sched on` 并进 CI，建图要改成按窗口切分。

下面这组秒数与 RSS **是 2026-12-25 在有负载的共享开发机上测的，不是可复现的基准**（同一台机器上重测
差到 3 倍：当天 `sha512_x86` 开调度一次 42 s，而表里是 71.7 s；这台 macOS 机多个会话共用，测量时
`uptime` 的 1 分钟负载在 8–11 之间）。列在这里只为给出数量级：x86-as 每次调用多约 0.19 s
（1.66 → 1.85 s）、`sha512_x86` 一个内核 16.5 → 71.7 s / 峰值 RSS 226 → 409 MB、
`p256_mul_x86` 7.9 → 16.7 s / RSS 217 MB 不变、`keccak_scalar` 2.9 → 3.0 s / RSS 不变、
MAXDIST=64 为 46.2 s / 407 MB。要当基准用就得在空闲机器上重测；另外 2026-12-25 之后
`~/Library/Caches/Racket` 里有了本树部分模块的 `.zo`，「每次都从源码展开」这个前提也已不成立。

**收益**（**2026-12-26 在空闲的 lan-11 上重测，对的是当前产物**，周期/单位，base 链已提交 `.S`、sched 链
全开调度，`taskset` 固定核 + `perf stat -e cycles:u`）：

| 内核 | base | sched | 比值 |
| --- | --- | --- | --- |
| sha256（SHA-NI 串行链，无自由度） | 130.303 | 130.303 | **1.0000** |
| p256 `mont_mul` | 36.191 | 35.103 | **0.9699** |
| keccak f1600 | 906.942 | 890.048 | **0.9814** |
| p256 `mont_sqr` | 30.072 | 30.313 | 1.0080 |
| poly1305 | 14.317 | 14.488 | 1.0120 |
| chacha20-avx512 | 33.614 | 33.819 | 1.0061 |

手工排好的内核上基本没有收益，三个变慢，所以默认关、由内核逐个要求（本轮没有内核打开）。量法与原始数字见
报告 `znver5.md` §5 与 §10（**不在仓库里**，见上面「调度模型」一节的说明）。

> 量的前提，写明以便复核：取 `kbench/run2.sh`，7 轮取最小（run 约 1 秒，进程启动占比 < 0.2% 且两个二进制
> 相同，而别的进程只会抬高周期数，所以最小值是受扰最少的估计），base 与 sched 在同一轮里交替跑。
> `uptime` 在测前为 `load average: 0.05, 0.84, 0.86`、测后 `0.42, 0.85, 0.87`，1 分钟负载全程 < 1
> （本项目规矩：负载 ≥ 1 时测出的比值不得发布）。差分法（`run.sh`，3 轮，N 与 2N 相减）互证：
> sha256 1.0000、`mont_mul` 0.970、keccak 0.981、`mont_sqr` 1.005、poly1305 1.012 与最小法一致；
> 只有 chacha 在差分法下散（**0.993–1.033**：三轮 base 33.546/33.606/33.638 对 sched 34.229/34.728/33.410，
> 逐轮比值 1.0204/1.0334/0.9932，三轮里有一轮开调度反而**快**），表里取最小法的 1.0061。
> 被测的 `.S` 已核对与本树当前生成器的输出逐字节相同（`rsync -c` 两个调用约定各 24 个文件零传输），
> 所以这组数字对应的是**修复后**的产物，不是早先那版。

**验证**：主机端 `test/x86/sched-tests.rkt`（12 组：排列不变、寄存器与标志与访存依赖、屏障的**每一条理由**
——三条栅栏、push/pop、串指令、带锁与原子的读改写、`vzeroupper`、gather、端口 I/O、`rdtsc`/`stmxcsr`、
`cli`/`sti`/`cld`/`std` 这四条排不了序的标志写，以及 `nop`、rsp 读、`sahf`/`rcl`（只碰条件码）这几个反向
例外；**三条栅栏、`cpuid` 与 `cli`/`sti`/`cld`/`std` 这八条还各有一条端到端断言**：一次存储与另一地址的一次装载不得跨过它
（同一组里以「中间什么也不放时装载确实被提前」为对照）——`lea` 不算访存、隐式访存、确定性、恒等、端口归类、模型文件的值、
`--sched-only` 的名字校验）；lan-11 上 25 个内核全部开调度后 `regen-x86.sh gate` 25/25 PASS、
**4518758 例差分 0 mismatch**，**以及 win64 变体 `regen-x86.sh gate-win64` 25 个内核 + thunk 共 26/26 PASS、
0 FAIL、0 SKIP、25 行全是 "WIN64 registers kept: all"**（两个变体都覆盖了：调度在分配之前跑一次，两个调用
约定由同一份重排结果分配；W64DIR 由 `VARIANTS="--abi win64 --format elf" FLAGS=--sched` 生成）。

## 解码器（反汇编）

`x86/util/decode.rkt` 是由 Intel XED 数据文件驱动的 x86-64 解码器：XED 的长度解码（`xed-ild.c`）
照 64 位路径移植，指令形式、非终结符、宏、字段直接解释 XED 的 datafiles。表
`x86/data/xed-decode.rktd` 由 `driver/x86-xed-decode-gen.rkt <xed-checkout>` 生成（入库，见
`x86/data/README.md`）；
`x86/util/disasm.rkt` 给 LLVM 写法的 Intel 文本；`x86/component/decode.rkt` 实现接口 `x86-decode`；
命令行 `driver/x86-disasm.rkt`。设计、与 llvm-objdump / libLLVM 的对照数据和分歧分类见
`../docs/x86-decoder.md`。

## 分配器：隐式寄存器、前缀与控制流

指令不写出但会读写的寄存器取自 XED 表。固定名（`mulx` 的 `XED_REG_RDX`、`sha256rnds2` 的
`XED_REG_XMM0`）直接使用。随操作数宽度变化的名字（`mul`、`div`、单操作数 `imul`、`cmpxchg` 等的
`OrAX` `OrCX` `OrDX` `OrBX`）按显式操作数的宽度解析；
`ArAX` … `ArDI`（串指令、`rep` 计数、`loop`、`jrcxz`、`xlat`）是 64 位寄存器。写入遵循窄写规则：
16 位 `mul` 保留 rax、rdx 的高位。其余查找名，以及没有操作数可据以定宽的宽度相关名，是分配错误，
报出指令和查找名。标志位不参与分配，也不做检查。

`rep`、`repe`/`repz`、`repne`/`repnz` 写在串指令之前。不接受 `lock`。

跳转目标必须是本函数的标号。间接 `jmp`、间接 `call`、跳到函数内未定义的标号、`syscall` 类转移、
跳转以外的分支指令（`xbegin`）一律报错：分配器无法跟踪。`ud2`、`int3` 按会落到下一条处理，结果只是
活跃值偏多。

正文自己写的 `call NAME`（不带实参表）：分配器不知道实参个数，按读 rdi rsi rdx rcx r8 r9、xmm0–7 和
rax（变参被调函数的 al）处理，正文事先写进这些寄存器的值保持到调用点；定义的寄存器与 `.call` 相同
（全部 caller-saved GPR、全部向量与掩码寄存器），调用后读 rax 即结果。代价是这些寄存器在调用前不能
放别的值，溢出会偏多；知道实参时用 `.call NAME(a, b)`。两种写法的调用点都由发射器按位移 0 对齐。

函数末尾：控制流能到达正文最后一行、而最后一行不是 `ret`、无条件 `jmp`、`ud2`（`ud0/ud1/udb`）时报错
（否则会落进下一个函数）；空正文同样报错。没有路径到达的代码不做此检查。

入口处未写先读的物理寄存器按调用约定分四类（某条从入口出发的路径上没有任何写就读，才算入口值）：
签名列出的实参寄存器——正常；签名没有列出的实参寄存器（rdi rsi rdx rcx r8 r9、xmm0–7）——值保持到读取处，
记 `undeclared-argument-read`；callee-saved 寄存器（rbx rbp r12–r15）——读到的是调用者的值，接受并记
`callee-saved-entry-read`，之后正文或分配器再写它时，序言/尾声照常保存恢复；其余寄存器（rax、r10、r11、
xmm8–31、k0–7）入口值未定义，报错并指出读它的指令。`push` 保存寄存器不算读，`ret` 和不带实参表的 `call`
也不算。只写了低 8 位或低 16 位就读更宽的视图（`mov al, 1` 后读 `rax`）：读到的高位是未定义值，接受并记
`partial-write-wide-read`。

签名与结果位置：`in:`/`inout:` 的整数实参依次取 rdi rsi rdx rcx r8 r9，向量实参（xmm/ymm/zmm 视图）
依次取 xmm0–7，两类各自计数；`out:` 的整数结果依次取 rax、rdx，向量结果依次取 xmm0、xmm1，两类各自计数。
超出个数报错（`more than 2 register results` 等）；掩码寄存器不能出现在签名里。调用方在 `ret` 之后读的
位置（`out:` 与 `inout:`）只支持 xmm 视图：发射器在 `ret` 前发 `vzeroupper`，ymm/zmm 的高位留不住；这条
检查只在 `signature-locations` 一处，对两者相同。`in:` 可以是 ymm/zmm 视图（按值传入，`ret` 之后无人读）。结果按声明的视图宽度在 `ret` 处读：
`out: d.r` 只保证 eax，`out: b.s` 只保证 dl，更高位不定义（与 SysV 对窄返回值的规定一致）。每个结果的处理
相同：能留在自己的结果寄存器就留；不能（该寄存器在其活跃区间内被重定义，如 `mul` 写 rdx）则在每个 `ret`
前拷入；可与普通值一样溢出，溢出后在每个 `ret` 前从槽装回。向量实参不能留在 xmm0–7 时在入口拷出。
同一个名字在签名里出现两次（含同时出现在 `inout:` 与 `out:`）报错。`inout:` 可与多个 `out:` 并用，
规则不变。溢出轮数的上界是函数里值的个数，不是常数。

没有 `out:` 的函数如果正文写了 rax（`mov rax, q.v … ret`），分配器无法区分它是结果还是临时量，一律按
`ret` 处读 rax 处理：从该写入到 `ret` 之间 rax 不会被别的值或溢出临时量占用。rdx、xmm0、xmm1 没有这个
处理（已提交内核把它们当隐式操作数的临时寄存器，按读处理会改变 8 个内核的输出）；作为替代，正文显式写
（指令的目的操作数）这些寄存器、且该值到某个 `ret` 没有被读时记 `undeclared-result-write`，提示用 `out:`
声明。隐式写（`mul` 的 rdx、`call` 的返回）不记。

## 调用约定

调用约定是一份数据：`config/x86-abi.rktd`（与 AArch64 的 `config/abi.rktd` 同目录；模块目录 `x86/` 下按
结构规则只能有 util/、component/、data/，而 `x86/data/` 是生成的数据表，且入库，见 `x86/data/README.md`；每个约定一个 `(NAME (FIELD VALUE ...) ...)`，字段说明在文件头），
由组件 `x86/component/abi.rkt` 的 `load-x86-abi PATH NAME` 读入，结构与校验（`datum->abi`）在
`x86/util/abi.rkt`；分配器与发射器不读文件，由驱动选出后传入。校验在读入时做，不通过即报错：未知字段、
缺字段、重复字段、不是 64 位通用寄存器/`xmmN`/`kN` 的名字、同一寄存器既 callee-saved 又 caller-saved、
对齐不是 2 的幂或小于 8、callee-saved 里有非通用寄存器（发射器只用 push/pop 保存，向量与掩码寄存器不
支持，明确拒绝而不是忽略）。一致性（分配器与发射器依赖、数据写错会产出违反约定的代码的不变量）：
rsp 以外的每个通用寄存器、xmm0–31、k0–7 必须恰好属于 callee-saved 或 caller-saved 之一（不设缺省，必须
列全：跨 `call` 的值会被放进任何 `call` 不定义的寄存器，而发射器只保存 callee-saved）；实参、结果、
变参计数、静态链寄存器必须是 caller-saved（callee-saved 的结果寄存器会被尾声的 pop 覆盖，callee-saved
的实参寄存器里跨 `call` 的值会被实参覆盖）；向量实参与结果只能是 xmm0–15（非 `.simd avx512` 的函数
不能命名 16–31）；变参计数、静态链寄存器不得是整数实参寄存器，且两者不同；各列表内不重复；rsp 不得
出现。允许：整数实参寄存器同时是结果寄存器；rbp 可为任一类（后端不用帧指针）。`.call` 的实参先各自
进虚拟临时寄存器再搬入实参寄存器，没有固定的中转寄存器。与 AArch64 侧 `config/abi.rktd` 的做法一致（数据文件 + 组件读入 + util 放结构），但格式
不通用：那边是按寄存器编号的位域表，这里按寄存器名。字段：整数实参
寄存器序列、向量实参寄存器序列、整数结果序列（rax rdx）、向量结果序列（xmm0 xmm1）、callee-saved 集合
（rbx rbp r12–r15）、caller-saved 集合（其余 GPR、全部向量与掩码寄存器）、调用点栈对齐（16）、变参个数
寄存器（rax 的 al）、静态链寄存器（r10）。分配器和发射器里与约定有关的取值都从这份数据取：签名位置、
`.call` 的实参寄存器与破坏集合、不带实参表的 `call` 读的寄存器、无 `out:` 时按结果处理的寄存器、入口
寄存器分类、序言保存的寄存器、帧对齐、`call` 处的 rsp 对齐检查、`.call` 的实参个数上限（整数实参寄存器
个数，在分配阶段检查）。`gpr-pool` 的顺序是分配偏好，不属于调用约定（先取各约定下都可改写的寄存器；
换约定时结果仍正确，只是保存的寄存器未必最少），为保持生成物逐字节稳定不随约定改变。由调用方选择：`allocate-fn f abi`、`emit-module … #:abi abi`，
驱动的 `--abi NAME`（默认 `sysv`；未知名字报错退出）。不支持：`sysv` 下的栈上传参（第 7 个整数实参起；
该约定的 `stack-args` 为 `#f`）、以 al 传
变参向量个数的入口、以 r10 传静态链的入口（读这两个寄存器的入口值与读其他未写寄存器一样报错，消息文本
对所有寄存器相同；仅当函数体任何位置都不写该寄存器时，记录的 `note` 字段说明「若本意是读入口值：该约定
下它是变参计数/静态链，不支持」，驱动在错误行之后另起一行 `note:` 打印）、按内存返回的聚合。

### win64 与约定之间不同的部分

`config/x86-abi.rktd` 有两个条目：`sysv` 与 `win64`（Microsoft x64）。两者不同的地方全部是数据字段，分配器与
发射器没有按约定名字分支：

- `arg-slots`：`separate`（整数实参与向量实参各自计数）或 `shared`（第 i 个实参占第 i 个位置，按类别取
  `int-args` 或 `vec-args` 的第 i 个；两个列表必须等长）。win64：rcx rdx r8 r9 / xmm0–3，`shared`。
- `stack-args`：`#t` 时寄存器位置用完后的整数实参在栈上，入口处第 k 个栈实参位于
  `[rsp + 8 + shadow-space + 8*k]`。分配器在函数体最前把它读进寄存器（`lower-signature`），地址用标记
  `incoming-area` 表示，发射器在帧布局确定后换成 `帧大小 + 8*push 个数 + 8 + shadow-space + 8*k`，所以偏移
  随序言的 push 与帧分配变化。栈上的向量实参、栈上的 `inout:` 报错。
- `shadow-space`：调用者在调用点为被调函数留出的字节数（win64 为 32）。函数体里有 `call`/`.call` 时，这块
  空间放在本函数帧的最低处，`.frame` 区与溢出槽整体上移（函数体写的 `[rsp + c]` 由发射器加上这个基址）；
  没有调用的函数不留。此时把 rsp 当作值使用（`mov q.t, rsp`）不再是 `.frame` 区的地址，报错并提示改用
  `lea r, [rsp]`（lea 的地址会被重定位）。函数体把 rsp 移离入口深度（push、`sub rsp`）之后的 `call`
  报错：影子空间只在入口深度处预留，此时被调函数的 home 区会落在函数体自己压栈的值上。
  `lea rsp, [rsp + c]` 是对 rsp 的调整，其位移不加基址。
- `callee-saved` 可含 `xmmN`（N ≤ 15；掩码寄存器与 xmm16–31 拒绝），此时 `callee-saved-vector-bits` 必须是
  128：发射器只保存低 128 位，用帧内 16 字节槽与 `movaps`（函数用到 VEX/EVEX 时 `vmovaps`）。对齐依据：
  序言之后 rsp 是 `stack-align`（16）的倍数（返回地址 8 字节 + push + 帧大小按此取整），保存槽的帧内偏移
  是 16 的倍数，所以对齐形式的存取不会 fault。ymm/zmm 的高位不在保存范围内：函数里有 ymm/zmm 值时，
  `call` 视为同时定义这些 callee-saved 向量寄存器（`abi-call-defines`），跨调用存活的宽值因此被溢出；
  只含 128 位值的函数里，跨调用的值可以留在 xmm6–15。
- `unprobed-frame-limit`：序言一次移动 rsp 的字节数达到该值即报错（win64 为 4096：再大需要 `__chkstk`
  探测，本后端不生成）；`#f` 表示不限。
- `int-rets` 在 win64 只有 rax：第二个 `out:` 报错。`variadic-count`、`static-chain` 为 `#f`。

帧布局（自 rsp 向上）：被调函数的影子空间（仅当本函数有调用）｜`.frame` 区｜溢出槽｜向量保存槽｜填充｜
push 的通用寄存器｜返回地址｜调用者留的影子空间｜栈实参。两个约定都没有使用 rsp 以下的区域（红区）。

- `vec-values`：向量实参/结果寄存器承载什么。`vector`（sysv）：任意宽度的向量值按值在寄存器里。`scalar`
  （win64）：只承载 float/double；`__m128i`/`__m256i`/`__m512` 等向量值按引用传递（指针在该位置的整数寄存器），
  向量结果经隐藏指针返回。内核 DSL 的签名只能声明整数值与向量值，没有声明标量浮点的写法，所以 `scalar`
  约定下 `in:`/`out:`/`inout:` 里出现向量类寄存器（虚拟或物理，xmm/ymm/zmm）一律报错，提示改为声明指针。
  它与 `arg-slots` 是两个独立字段。

签名里的物理寄存器（**相对旧行为的不兼容变更**）：`in:` 写物理寄存器表示函数体期望该位置的实参在这个
寄存器里。约定把该位置的实参放在别处时，分配器在函数体最前插入搬运（先把仍需要的入口值移出再写；两个
互换时经临时寄存器），并记一条 suspicious 记录 `physical-argument-moved`（写明寄存器、第几个实参、约定、
约定给出的位置）。此前的行为是：把这种写法当作「入口时值就在该寄存器里」，不产生指令。所以 `sysv` 下
`in: r10, q.x`、`in: rdi, rsi, rcx`、`in: rsi, rdi`、`in: q.a, xmm3` 这类签名的输出比以前多出搬运指令；
位置与约定一致的签名（24 个内核的 sysv 变体全部如此）不产生指令也不产生记录，输出不变。要读入口时某个
寄存器的原值，不要把它写进 `in:`（直接读会按「入口寄存器分类」记录或报错）。`out:`/`inout:` 写的物理寄存器
必须就是约定给出的寄存器，否则报错。

内核与 `physical-argument-moved`：6 个内核源（p256_mul_x86、x25519_x86、poly1305_x86、chacha20poly1305_x86/
avx2/ssse3，共 9 个函数）把 rdx 写在第 3 个实参位置（sysv 的位置），win64 变体因此在入口有 `mov rdx, r8`
并各记一条。处理方式是驱动的按约定策略，不改内核源、不加标注语法：`--suspicious-in ABI:CATEGORY=ACTION`
只对该约定的变体生效，优先级高于 `--suspicious`、`--suspicious-default` 与数据文件。`regen-x86.sh` 的
`W64_POLICY` 写的是 `--suspicious-in win64:physical-argument-moved=report`：win64 变体的这类记录总是打印
（`[win64] … suspicious: …`），不随 `RKTASM_FLAGS="--suspicious-default error"` 变成错误；sysv 变体仍受
`RKTASM_FLAGS` 约束，且没有这类记录。选这种方式的理由：这次搬运正是「一份源码生成两种约定」所需要的，
其正确性由 gate-win64 实跑验证；源码标注会让同一事实在 6 个源文件里各写一遍，而策略只在脚本里写一处，
每次再生成时都把记录打印出来。

手写实参的 `call`：函数体自己写的 `call NAME`（不是 `.call`）之前的实参寄存器是手写的，属于写源码时所依据
的那个约定；换一个约定，被调函数读的是别的寄存器，而源码里没有写明它依据哪个约定，分配器无法判断对错。
因此每个这样的 `call` 在任何约定下都记一条 suspicious 记录 `hand-placed-call-arguments`（写明当前约定的
实参寄存器），指令按原样发射。`.call NAME(a, b)` 由分配器按当前约定摆放实参，不记录。24 个内核没有这种
写法（唯一的调用是 p256 的 `.call`）。

## 目标格式

目标格式也是一份数据：`config/x86-object-formats.rktd`，由 `x86/component/object-format.rkt` 的
`load-x86-object-format PATH NAME` 读入，结构与校验在 `x86/util/object-format.rkt`。它与调用约定是两个
独立的选择（测试用的 win64 + ELF 即由此得到）。字段：`guard`（该变体的预处理条件）、`export-symbol` /
`local-symbol` / `function-end`（`{name}` 为占位）、`rodata-section`、`call-suffix`、`trailer`、`unwind`
（`none` 或 `seh`）。

- `elf`：`.globl` + `.type NAME, @function`、`.size`、`.section .rodata`、`call NAME@PLT`、文件尾
  `.note.GNU-stack`。
- `coff`：`.def NAME; .scl 2; .type 32; .endef` + `.globl`（非导出函数 `.scl 3`）、没有 `.size`、
  `.section .rdata,"dr"`、`call NAME`、没有文件尾；`unwind seh`：有序言的函数带 `.seh_proc`、每个 push 后
  `.seh_pushreg`、`sub rsp` 后 `.seh_stackalloc`、每个向量保存后 `.seh_savexmm`、`.seh_endprologue`、
  `.seh_endproc`；不 push 也不分配帧的函数是叶函数，不带展开信息。展开信息只描述一个固定帧，函数体里
  移动 rsp（push/pop/sub rsp）的函数在该格式下报错。常量块的对齐由块前的 `.p2align` 给出，汇编器把段的
  对齐取为段内最大的 `.p2align`（COFF 段头的对齐位最大可表示 8192 字节），64 字节对齐的块因此保持对齐。

驱动：`--format NAME`（默认 `elf`）与 `--abi` 一起给出第一个变体，`--also ABI:FORMAT`（可重复）追加变体；
输出为 `#if 守卫1 … #elif 守卫2 … #endif`，两个变体的守卫相同则报错。只有一个变体时输出与此前逐字节相同。
多于一个变体时诊断消息前加 `[约定名] `。`--roundtrip` 对每个变体各检查一次（见上）。格式数据另有字段
`assembler-target`（`elf`：`x86_64-unknown-linux-gnu`；`coff`：`x86_64-pc-windows-gnu`），供 round trip 选汇编目标
与选汇编器（`config/x86-toolchains.rktd`，见上）。

发射阶段对输入的拒绝（COFF 下函数体移动 rsp：`unwind-frame`；帧达到 `unprobed-frame-limit`：`frame-limit`；
两个变体守卫相同：`variant-guard`）与分配阶段的诊断是同一种异常（`exn:fail:x86-alloc`，带记录，消息前缀
`x86-emit: `），驱动打印 `FILE: error: x86-emit: …`、退出码 1；发射器里其余异常（未分配的虚拟寄存器、
认不出的操作数）仍按内部错误打印。

win64 的已知限制：不生成栈探测（帧受 `unprobed-frame-limit` 限制）；签名里不能有向量类实参/结果
（`vec-values scalar`），也没有标量浮点实参的写法；`.call` 最多 4 个寄存器实参；宽向量函数里 `call` 对 xmm6–15 按整个寄存器被改写处理（保守，多溢出，不出错码）。

已知限制：经第二个整数结果寄存器（rdx）返回值必须声明第二个 `out:`；没有声明时 rdx 在 `ret` 处不受保护
（分配器可以把别的值放进去）。无 `out:` 的函数显式写 rdx（`mov rdx, 5`）会记 `undeclared-result-write`；
`mul`/`div`/`cqo` 等对 rdx 的隐式写不记录（内核里它们是临时值，记录会全部是误报），所以这类函数若确实
经 rdx 返回，没有任何提示。

其他已知限制（如实记录，本后端当前不处理）：

- `.simd` 只决定向量寄存器池（xmm/ymm/zmm 及其个数），不约束函数体使用的指令集：`.simd sse` 的函数里写
  AVX-512 指令照常通过，只要其指令集在 `config/x86-isa-levels.rktd` 的任一级别或扩展里。
- 标号 ± 加数的 rip 相对寻址（`[rip + L + N]`）位移是否溢出 32 位，解析层不知道标号间距离，不检查；
  溢出时由 clang 在汇编期报错，构建失败，不产生错误的目标码。
- `call`/`.call` 的目标只能是本文件的函数名或本文件未定义的名字（外部符号）；目标是任一函数的标号或
  `.rodata` 块名时报错（函数内 call 未建模：返回地址压栈、rsp 跟踪、被调处的返回都未覆盖）。
- 标号发射为 `.L<函数名>_<标号>`，不同函数的标号可能得到同一个发射名（函数 `_a` 的 `b_c` 与函数 `_a_b`
  的 `c`）；解析结束时对全文件的发射名（函数名、块名、标号发射名）做唯一性检查，撞名报错并指明两处来源，
  不改变改名方案。
- `config/x86-assembler-names.rktd` 的 `gas` 组（30 个名字）凭记忆列出，未对照 GNU as 源码；`llvm` 组由
  `driver/x86-asm-names-gen.rkt` 从 LLVM 源码生成。GNU as 另有保留名而本表未列时，round trip 的 `gnu` 汇编器
  会以「汇编器拒绝」（退出码 2）报出来，不会静默；只在本机装了 gcc 时才查得到。
- round trip 的 COFF 变体在只有 gcc 的机器上判为未检查：gcc 只为自身目标汇编，Windows 目标要
  `x86_64-w64-mingw32-gcc`（表里已列为候选，未在本仓任何机器上验证过）。`regen-x86.sh` 的
  `RT_UNCHECKED=warn` 用来在这种机器上只跑 ELF 变体的 round trip；它不赦免「一个变体都没检查」
  （生成器退出码 5），那种情况下无论怎么配都失败。
- round trip 两侧都丢掉以 `nop`/`data16`/`cs`/`xchg` 开头的助记符当填充，所以发射器真写 `xchg` 时这条不被比对
  （`test/x86/alloc-tests.rkt` 的 round trip 用例就含一条 `xchg`，期望条数 7/11 正是去掉它之后的数）。
  当前 25 个内核的 `.asm` 源与产出的 `.S` 里都没有 `xchg`
  （`grep -hoE '\bxchg\b' asm/x86/*.asm rktcrypto_*.S | wc -l` 为 0），将来用到就是这条检查的盲点。
- `immediate-semantic-range` 只记录不拦截；其规则依据手册文本，未在硬件上逐条执行验证。
- 掩码寄存器溢出用 `kmovw` 存取 16 位：依据是手册语义（写掩码的指令全属 AVX512F/DQ/CD 时结果至多 16 位、高位为 0），未在支持 AVX-512
  的硬件上执行验证。

## 诊断分级

分配器的诊断是记录（`x86/util/diag.rkt`）：类别 id、级别、函数名、行号、指令文本、说明。两级：
- `error`：输入被拒绝。分配器抛 `exn:fail:x86-alloc`，消息与以往相同，`diagnostic` 字段是记录。类别：
  `undefined-register-read` `no-form` `unknown-label` `ambiguous-memory-size` `unmodelled-transfer`
  `unmodelled-state` `unmodelled-branch` `indirect-jump` `indirect-call` `implicit-register` `frame-access`
  `rsp-at-depth` `rsp-change` `rsp-unbalanced` `call-alignment` `ret-operand` `falls-off-end` `signature`
  `register-class` `rex-conflict` `out-of-registers` `operand-conflict` `mask-k0` `mask-zeroing`
  `no-evex-form` `call-arguments` `duplicate-label` `decorator` `memory-size` `operand-width`
  `immediate-range` `mask-spill` `internal`。`internal` 不是对输入的诊断：分配过程中
  任何非诊断异常都被 `allocate-fn` 包成这一类，消息带函数名、函数所在行和「internal error」字样。驱动
  对解析与分配的诊断打印一行 `FILE: error: …`（不带调用栈），对其他异常打印
  `FILE: internal error while <阶段> …`，退出码均为 1。输入文件不存在或读不了是命令行的错误，
  打印 `FILE: error: cannot read the input file: …`（输入是目录时说明 `it is a directory`）；`-o` 的路径
  写不了同样是 `FILE: error: cannot write the output file OUT: …`。
- `suspicious`（可能的混淆代码）：分配结果正确，写法通常是笔误或掩盖了笔误。记录随 `alloc-result` 的
  `diagnostics` 字段返回，分配器不打印、不决定如何处置，输出的汇编与是否记录无关。

处置由调用方的策略决定（`x86/util/diag-policy.rkt` 的 `make-diagnostic-policy`，分配器不引用它）：每个 suspicious 类别取
`ignore`（丢弃）、`report`（打印到 stderr，输出与退出码不变）或 `error`（打印，不写输出，退出码 1）。
各类别的默认动作是数据：`config/x86-diagnostics.rktd`（`(CATEGORY ACTION "说明")`，当前除 `isa-beyond-simd-level` 为 `error` 外均为 `report`），由
`x86/component/diag.rkt` 的 `load-diagnostic-table` 读入并校验（必须恰好列出分配器能记录的全部类别
`suspicious-category-ids`，动作合法，不重复）。
驱动选项覆盖数据文件：`--suspicious-default ACTION`（所有类别取同一动作）、`--suspicious CATEGORY=ACTION`（可重复，优先）；
`regen-x86.sh` 经环境变量 `RKTASM_FLAGS` 传入。未知类别或动作报错退出。

| 类别 | 判据 | 例 |
|---|---|---|
| `value-independent-idiom` | 结果不依赖寄存器旧值、但指令表记为读的写法，用在入口起没有任何写的物理寄存器上。该处按「不读旧值」建模（寄存器从入口到该指令之间可放别的值）。用在虚拟寄存器或已写过的物理寄存器上不记，建模不变 | `sbb eax, eax`、`pcmpeqd xmm9, xmm9`、`kxnorw k1, k1, k1` |
| `partial-write-wide-read` | 只写了寄存器的低 8/16 位（或 ah 一类）就读更宽的视图，读到的其余位在入口未定义；对物理寄存器（入口值未定义的那一类）和虚拟寄存器都记 | `mov al, 1` / `add rax, 1` |
| `undeclared-argument-read` | 读签名没有列出的实参寄存器的入口值 | `in: q.p` 的函数里 `add q.a, rsi` |
| `callee-saved-entry-read` | 读 callee-saved 寄存器的入口值（调用者的值） | `mov q.t, rbx` |
| `undeclared-result-write` | 无 `out:` 的函数显式写 rdx、xmm0 或 xmm1，且该值到某个 `ret` 未被读 | `mov rdx, q.hi` / `ret` |
| `undefined-virtual-read` | 读某条路径上没有写过的虚拟寄存器（含 `ret` 处读没写的 `out:`） | `add q.a, q.u`（`u` 从未写） |
| `direction-flag-set` | `std` 之后某条路径没有 `cld`（或 `popfq`）就到达 `call` 或 `ret` | `std` / `ret` |
| `unreachable-code` | 从入口没有路径到达的指令（每段只记第一条；`ud2/ud0/ud1/udb` 之后不继续） | `ret` 之后没有标号的指令 |
| `callee-saved-not-restored` | `.save none` 的函数（含分配结果）写了 callee-saved 寄存器，发射器不保存恢复 | `.save none` / `mov rbx, 1` |
| `sse-avx-mix` | 用到 ymm/zmm 的函数里有不带 VEX 前缀的向量指令（每个函数记第一条）：多数处理器上有状态切换代价，且该写保留寄存器 128 位以上的旧值 | `vmovdqu ymm1, [p]` 之后 `movdqa xmm2, xmm3` |
| `isa-beyond-simd-level` | 匹配到的指令形式的 isa-set 不在 `config/x86-isa-levels.rktd` 列出的集合里（见下「指令集白名单」）。代码在有该指令集的处理器上正确，所以是 suspicious 而不是 error 级；默认动作取 `error`，命令行可改 | `vaddbf16 zmm1, zmm2, zmm3`、`vpdpbusd zmm1, zmm2, zmm3`、`vsm4key4 …`、`add rax, rbx, rcx`、`rdrand rax` |
| `physical-argument-moved` | `in:` 的物理寄存器不在约定给该位置实参的寄存器上：入口插入了搬运（见「调用约定」；旧行为不搬运） | sysv 下 `in: r10, q.x`；win64 下 `in: q.a, q.b, rdx` |
| `hand-placed-call-arguments` | 函数体自己写的 `call NAME`：实参寄存器是手写的，只对一个约定成立 | `mov rdi, q.b` / `call g` |
| `immediate-semantic-range` | 立即数装得进字段、编码照写，但处理器对它的处理与字面不同（规则是数据：`x86/util/operand-check.rkt` 的 `immediate-meanings`；记录的消息写出处理器的实际行为）。`shl`/`shr`/`sar`：计数按 5 位（64 位操作数 6 位）掩码，掩码改变了计数、或掩码后计数不小于操作数位宽（8/16 位操作数的 8…31/16…31：全部位移出，结果与操作数无关）时记录。`rol`/`ror`：掩码后计数不小于位宽时等价于按位宽取模后的循环，记录。`rcl`/`rcr` 循环的是操作数加 CF 共 位宽+1 位：8/16 位操作数的计数 0…8/0…16 不记录（计数等于位宽是独立的有效循环），9…31/17…31 记录（处理器按 9/17 取模）。`shld`/`shrd`：计数 0…位宽 不记录（16 位操作数计数 16 有定义，目的操作数变为源操作数；依据是手册 Operation 段以 COUNT > SIZE 判定未定义），16 位操作数计数 17…31 记录为结果和标志未定义。`bt` 类立即数位偏移按位宽取模；元素下标、比较谓词、舍入控制、128 位通道号超出指令定义的取值时记录。本类别只记录不拦截（默认处置 `report`，可由 `--suspicious` 改为 `error`） |

### 指令集白名单

`config/x86-isa-levels.rktd` 列出函数可以使用而不被记录的 isa-set（XED 表里的名字），由
`x86/component/spec.rkt` 读入并校验（三个级别各出现一次、名字不重复），`x86/util/spec.rkt` 的
`form-beyond-simd-levels?` 只做查表：
- `(level sse …)`、`(level avx2 …)`、`(level avx512 …)`：按 x86-64 psABI 的微架构级别 v2/v3/v4 列出各级新增的集合
  （sse：基线整数指令、x87、MMX、SSE–SSE4.2、POPCNT、CMPXCHG16B、LAHF；avx2：AVX、AVX2、BMI1、BMI2、F16C、FMA、
  LZCNT、MOVBE、XSAVE；avx512：AVX512F/BW/CD/DQ 的各向量长度）。
- `(extension …)`：级别之外、调用方在运行时检测的集合。rktcrypto 的内核由
  `racket/src/crypto/rktcrypto_cpu.c` 检测（AESNI、PCLMUL、SHA、VAES、VPCLMULQDQ、BMI2ADX、IFMA、BF16
  对应的 isa-set）；rktcrypto 之外的调用方自己检测。列在这里只表示「有调用方会检测它」，后端自己从不发射
  CPUID 检查，所以新增一项必须同时在调用它的那一侧加运行时检测。
  - `AVX512_BF16_128/256/512`（2026-12-25 加）：AVX512-BF16 全集，正好三个指令类 `VDPBF16PS`、
    `VCVTNE2PS2BF16`、`VCVTNEPS2BF16`（**已验证**：固定版本的表里这三个 isa-set 只对应这三个类），
    CPUID.(EAX=07H,ECX=1):EAX[5]，由 `rktcrypto_cpu.c` 的 `RKTCRYPTO_CPU_X86_BF16`
    检测（2026-12-25 加，leaf 7 subleaf 1，OS 未开 ZMM 状态时与 AVX512/IFMA 一并清除）。
    rktcrypto 自己还没有 bf16 内核。AVX10.2 的 bf16 集合（`AVX10_2_BF16_*`：
    `VADDBF16`、`VMULBF16` 等）是**另一个指令集**，不在白名单内。

`.simd` 选的是向量寄存器池，不是函数体的指令集声明：现有内核在默认级别（sse）的函数里对 zmm0–zmm15 用
AVX-512 指令，由调用方检测 CPU。所以判定是「isa-set 在任一级别或扩展列表里」，与函数自己的 `.simd` 无关；
级别分开列是为以后函数能声明所需指令集时使用。每条指令的 isa-set 可用 `--dump-usedef` 查看。表里其余的集合
（AVX10.2、APX、AMX、AVX512_VBMI/VNNI/FP16/BITALG/…、GFNI、SHA512、SM3/SM4、XOP、系统指令等）一律记
`isa-beyond-simd-level`。白名单只决定记不记这一条，不影响选形式与逐字段校验：`vdpbf16ps` 的 `{1to16}`
元素数、`{k}{z}` 的位置、内存操作数的宽度在白名单改动前后完全一样（**已验证**，`test/x86/alloc-tests.rkt`
指令集一节）。

`value-independent-idiom` 的写法清单（按手册逐条核对：两个源是同一寄存器，或立即数决定结果）：
`sbb r, r`（结果是 −CF）；`pcmpeq{b,w,d,q} x, x`、`vpcmpeq* d, s, s`（含写掩码寄存器的 EVEX 形式）、
`pcmpgt*`/`vpcmpgt*` 同形（全 0）；`psub{b,w,d,q}`、`psubs{b,w}`、`psubus{b,w}` 及 VEX/EVEX 的 `d, s, s`；
`pandn x, x`、`vpandn{,d,q} d, s, s`、`andnps/andnpd x, x`、`vandnps/vandnpd d, s, s`；`andn r, s, s`；
`kxnor{b,w,d,q} k, s, s`、`kxor* k, s, s`、`kandn* k, s, s`；`vpternlog{d,q} …, 0` 或 `255`；
`vcmpps/vcmppd d, s, t, imm`，imm 为 0x0B/0x1B（恒假）或 0x0F/0x1F（恒真）；`and r, 0`；`or r, -1`。
`xor/sub r, r`、`pxor`、`xorps/xorpd`、`vpxor*` 等置零写法早已按不读处理，不记。不在清单内、仍按读处理
（用在未写寄存器上报错）：带写掩码的任何形式（合并掩码读目的寄存器）、`cmpps/cmppd` 的相等谓词（NaN
不等于自身）、标量 `vcmpss/vcmpsd`（高位元素取自第一个源）、`imul r, s, 0`、移位数不小于位宽的移位、
`cmp r, r`/`test r, r`（只产生标志）。已知的多报：VEX/EVEX gather 的目的寄存器在表里是读写，惯用写法不
初始化它，目的是虚拟寄存器时会记 `undefined-virtual-read`。

没有降到 suspicious 的情形（仍是 error）：读入口值未定义的寄存器、不可跟踪的 rsp 改动、`.frame` 区外的
rsp 相对访问、函数末尾落空等——这些会产生错码。

内存操作数的大小：助记符和寄存器操作数都定不了宽度时（`mul [p]`、`inc [p]`、`mov [p], 1`、
`shl [p], cl`、`bt [p], 3`、`movzx r, [p]`、`cvtsi2sd x, [p]` 等）必须写 `byte/word/dword/qword ptr`，
否则报错；各宽度形式读写的寄存器不同。`push [p]`、`pop [p]` 在 64 位模式下宽度唯一，照常接受。
向量长度同理：同一写法对应多个向量长度的形式时（`vcvtpd2ps x, [p]`、`vcvttpd2dq x, [p]`、
`vcvtqq2ps x, [p]`、`vfpclasspd k, [p], imm`）必须写 `xmmword/ymmword/zmmword ptr` 或 `{1toN}` 广播，
否则报错（clang 对这些写法同样报 ambiguous operand size）。gather/scatter 的形式由内存操作数里的变址
寄存器（VSIB）的类决定：`vgatherqps xmm1, [p + ymm2*4], xmm3` 是 256 位形式，`[p + xmm2*4]` 是 128 位
形式（与 clang 的编码一致）；向量变址只能出现在 gather/scatter 里。EVEX 的 gather/scatter 必须带写掩码
（`vpgatherdd zmm.a{k.m}, [p + zmm.i*4]`），掩码寄存器按既读又写处理（指令执行时清它）。

必须互不相同的操作数（相同时硬件 #UD，clang 不报）：VEX gather 的目的、变址、掩码三个向量寄存器两两
不同；EVEX gather 的目的与变址不同；AVX512-FP16 复数乘 `vf[c]mulc{ph,sh}`、`vf[c]maddc{ph,sh}` 的目的与
每个源不同。直接写成同一寄存器报错（`operand-conflict`）；不同的虚拟寄存器由分配器在该指令处加冲突边
隔开，两者之间的拷贝不会把它们合并。scatter 没有这条限制。`mulx` 两个目的相同时手册定义结果为高半部分，
不是 #UD，不报不记；`cmpxchg`、`xchg`、`xadd` 操作数相同有定义，不处理。`vp2intersect*`、AMX 指令整体
拒绝。`{k0}` 写在任何写掩码位置都报错（`mask-k0`：编码上是「无掩码」，指令会不带掩码执行，gather/scatter
则 #UD）。`kmovb/kmovw/kmovd` 写 k 寄存器时高位清零，是完整定义。

不带 VEX 前缀的指令写 xmm 寄存器时保留 ymm/zmm 的 128 位以上部分（VEX/EVEX 编码的 128 位写清高位，是
完整定义）。在出现 ymm/zmm 视图的函数里，这类写按窄写建模，与通用寄存器的 8/16 位写同一套后向需求
分析：只有之后有人以 ymm/zmm 视图读该寄存器时，高位才保持活跃（不会被别的值占用；被溢出的值在该写之前
先装入）。只有 xmm 视图的函数不受影响。入口分析同步：只被这类指令写过的寄存器以 ymm/zmm 视图读，记
`partial-write-wide-read`（物理与虚拟寄存器相同，与 `mov al, 1` 后读 rax 同级）。`movss x, x`、
`movsd x, x`（表里目的只标写）保留目的的其余元素，按读写处理。

`bt/bts/btr/btc [rsp + off], reg`：位偏移由寄存器给出时可寻址到操作数之外，帧检查无法界定，报错
（`frame-access`）；改写办法是先 `lea` 取地址再经指针访问（经指针的访问不检查，责任在函数体）。立即数
位偏移仍接受。`pextrw [m16], x, imm`（表里在另一个指令类）与 `xchg r, [m]`、`test r, [m]`（表里只列内存
在前的顺序，编码相同）现在能匹配到形式，`[rsp + off]` 上按 2 字节/寄存器宽度检查。`movsd`/`cmpsd` 带 xmm
操作数时是 SSE2 指令（表里的类 MOVSD_XMM/CMPSD_XMM），不带操作数时是串指令，按操作数区分。`prefetchw`
在 XED 的 `xed-amd-prefetch.txt` 里，而转换器原先只读文件名含 `isa` 的数据文件；`driver/x86-xed-convert.rkt`
现在另从该文件只取 PREFETCHW 这一个类（同文件的 NOP 0F 0D 形式与保留编码不取，其余非 isa 文件仍不读），
生成的表比原来多 1 个类，原有 1932 个类逐项不变（固定版本 v2026.08.23 下共 1933 个类、10 886 个
form）。`x86/data/xed-x86.rktd` 入库，所以 `prefetchw` 直接可用；用更早的表再生成则它仍按未知指令报错。

## 操作数文法与逐字段校验

解析层只接受文法内的写法。操作数串先切成记号（标识符、数字串、`[ ] { } + - * ,`），任何别的字符报错；
每个记号必须被下面某条规则消费，剩余记号、悬空运算符、空操作数都是 `x86-parse` 错误（带行号）。发射器
（`x86/util/emit.rkt`）只从解析出的结构打印，源文本不会原样到达汇编器。

```
operands := [ operand { "," operand } ]
operand  := register decor*                        寄存器 / 虚拟寄存器
          | [ "-" ] NUMBER                          立即数
          | [ SIZE "ptr" ] "[" address "]" decor*   内存
          | SYMBOL                                  标号（跳转目标）
          | "{" rounding "}"                        并入它前面的向量寄存器操作数，其后不能再有向量寄存器
address  := [ "-" ] term { ( "+" | "-" ) term }
term     := register [ "*" ( 1 | 2 | 4 | 8 ) ] | [ "-" ] NUMBER | SYMBOL
decor    := "{" ( "z" | 掩码寄存器 | "1to" N ) "}"       N: 2 4 8 16 32；大小写均可（{K1}{Z}、{1TO16}、{RN-SAE}），输出为小写
rounding := "sae" | "rn-sae" | "rd-sae" | "ru-sae" | "rz-sae"
SIZE     := byte | word | dword | qword | xmmword | ymmword | zmmword | tbyte
NUMBER   := "0" | 非零数字 数字* | "0x" 十六进制数字+
```

数字：十进制（不带前导 0）与 `0x`/`0X` 十六进制。`08`、`010`（汇编器按八进制读）、`0b101`、`12h`、`1e3`、
`0x`、`1_000` 一律报错。`${expr}` 在解析前已展开成十进制，负的结果可以直接跟在 `+`/`-` 后面
（`[q.p + -8]`）。`.frame`、`.p2align`/`.align`、`.rodata` 的 `align=` 与数据行用同一数字文法；`.rodata`
块里只接受 `.byte .word .short .long .int .quad` 行，每个值必须落在该指示符的位宽内（有符号或无符号）。
对齐是 2 的幂且不超过 2^31（`.p2align` 的指数不超过 31）：汇编器拒绝更大的值（clang 对 `.p2align 32` 报
invalid alignment value，对 `.align 4294967296` 报 alignment must be smaller than 2**32）。

舍入/SAE 修饰的位置只有一处：最后一个向量寄存器操作数之后（`vaddpd zmm, zmm, zmm, {rn-sae}`、
`vcmppd k, zmm, zmm, {sae}, 2`、`vcvtsi2sd xmm, xmm, {rn-sae}, rax`、`vcvtsd2si rax, xmm, {rn-sae}`）。表里全部带
`AVX512_ROUND()`/`SAE()` 的形式按这一位置各生成一条（含写掩码变体，共 600 条），clang 全部接受、反汇编全部一致。

解析时校验（与指令无关）：
- 地址寄存器：基址是 64 位通用寄存器（或 `q.` 视图）或 `rip`；变址是 64 位通用寄存器（`rsp` 除外）或
  向量寄存器；32/16/8 位寄存器、掩码寄存器不能出现在地址里（本后端没有地址尺寸前缀）。`rip` 不能与变址
  并用，也不能作变址。无基址的 `[r*1]` 记为基址 `r`（发射和编码都是基址）。
- 比例只能是 1、2、4、8，写在寄存器后面（`r*8`）。
- 位移：各数字项求和后必须在有符号 32 位内；带符号的常量部分同样。没有寄存器也没有符号的地址（`[0]`、
  `[16]`）是 32 位绝对地址，照写发射。
- 符号：只能写成 `[rip + 名字 ± 常量]`，名字必须在本文件内有定义：`.rodata` 块名、函数名，或所在函数的
  标号（发射为该函数的局部标号 `.L<函数>_<标号>`）。其他函数的标号、文件外的符号报错；函数里的标号不能
  与文件里的块名或函数名相同。
- 立即数必须在 64 位内（[-2^63, 2^64)）。
- 修饰：每种至多一次；写掩码必须是 k 寄存器；`{1toN}` 只能跟在内存操作数后。
- 名字：函数名、`.rodata` 块名、标号、`.call` 目标、作为操作数的符号不能是汇编器或 C 预处理器另有读法的
  名字（大小写不敏感）：发射器把函数名、块名、调用目标原样写进 `.S`（`NAME:`、`[rip + NAME]`、
  `call NAME@PLT`），汇编器会把寄存器名、关键字读成别的东西（`.rodata riz` 的 `[rip + riz]` 被汇编成无重定位
  的 `[0]`），预处理器会替换宏名。名字表是数据 `config/x86-assembler-names.rktd`（`x86/component/spec.rkt` 读入）：
  `llvm` 组由 `driver/x86-asm-names-gen.rkt` 从 LLVM 源码树生成（X86RegisterInfo.td 的全部寄存器名、
  X86AsmParser.cpp 的 db 别名、Intel 运算符、尺寸关键字），`gas` 组是 GNU as 另有的名字（凭记忆列出，未对照
  源码或汇编器），`preprocessor` 组是不带下划线的预定义宏（`linux`、`unix`、`i386`）。以两个下划线、或下划线加
  大写字母开头的名字整类属于 C 实现，按规则拒绝。函数名是不含 `.` 的标识符。函数名与块名在文件内不能重复。
  分配器的溢出槽在结构里用一个专用类型的值（`spill-area`）标记，不是符号，任何名字的用户符号都不会被当成它。

按指令形式校验（`x86/util/spec.rkt` 的 `form-admits-*`，由 `match-form` 用来筛选形式；找不到形式时
`x86/util/operand-check.rkt` 给出原因）：
- 通用寄存器宽度（`operand-width`）：表里 GPRv（及宽度码 v 的内存操作数）是操作数尺寸 16/32/64，同一条
  指令里必须一致；GPRz 在操作数尺寸 16 时为 16、否则 32（`movsxd rax, ecx`）；GPRy 在操作数尺寸 64 时为
  64、否则 32（`crc32 eax, cx`）。`mov rax, edx`、`add q.a, dword ptr [p]` 报错。8 位物理寄存器不再匹配
  GPRv 形式。
- 向量变址：只有表里带 VSIB 的形式（gather/scatter）接受向量变址，其他指令报 `no-form`。
- 尺寸关键字（`memory-size`）：表给出该形式内存操作数字节数时，关键字必须相等（带 `{1toN}` 时关键字指一个
  元素）；关键字参与形式选择（`vcvtpd2ps xmm, ymmword ptr [p]` 选 256 位源的形式）。表不给宽度的操作数
  （`lea` 等只取地址的）不比较。
- 修饰（`decorator`）：写掩码和 `{z}` 只在第一个操作数上；`{z}` 要求该形式的掩码操作数标有 ZEROSTR；
  `{1toN}` 要求形式带 BROADCAST_ENABLED 且 N = 向量长度 / 元素位宽（NELEM_HALF/QUARTER 的形式再除以 2/4）；
  `{rn-sae}` 等要求形式的模式含 `AVX512_ROUND()`，`{sae}` 要求含 `SAE()`；不带这类修饰的指令不会匹配到
  这两种形式。
- 立即数（`immediate-range`）：模式里的 `SIMM8()`（8 位，符号扩展到操作数尺寸）、`SIMMz()`（操作数尺寸 16
  时 16 位，否则 32 位，符号扩展）、`UIMM8()`/`SE_IMM8()`/`UIMM8_1()`（8 位）、`UIMM16()`、`UIMM32()`、
  `UIMMv()`（操作数尺寸，`mov r64, imm64`）给出字段宽度；操作数尺寸取自显式的可变宽度操作数，BYTEOP 形式
  为 8，`DF64()` 的形式（`push`）为 64。值按操作数位宽的有符号或无符号写法都接受（`add eax, 0xffffffff`
  与 `add eax, -1` 相同），但这些位必须等于字段符号扩展后的结果：`add rax, 0x80000000`、`mov al, 300`、
  `shl rax, 256`、`mov qword ptr [p], 0x80000000` 报错。只要操作数匹配的某个形式装得下就接受（汇编器在
  这些形式里按值选编码）；宽度定不出来时报错。


正文改动 rsp：分配器沿控制流计算每条指令处 rsp 相对序言结束时的位移，溢出槽的 `[rsp + off]` 按该位移
修正。可跟踪的写法：64 位操作数的 `push`/`pop`、`pushfq`/`popfq`、`sub/add rsp, 常量`、
`lea rsp, [rsp + 常量]`；`call` 净变化为 0，且调用点位移须是 16 的倍数（发射器只按位移 0 对齐）。
以下一律报错并指出指令：其他任何写 rsp 或压栈出栈的指令（`mov rsp, …`、`and rsp, …`、
`sub rsp, 寄存器`、`xchg`、`enter`/`leave`、16 位 `push`/`pop`）；汇合处各路径位移不同（循环体不还原
rsp 属于此类）；`ret` 处位移不为 0；rsp 高于入口值；位移不为 0 时正文操作数提到 rsp（此时 `[rsp + 8]`
指刚压入的数据还是 `.frame` 槽没有定义；需要时在压栈前用 `.frame` 槽，或在压栈前把 rsp 拷进寄存器；
`push rax` 之后的 `mov rbp, rsp` 也属于此类，报错）。溢出区在已分配的帧内、rsp 之上，`push` 写在 rsp
之下，两者不重叠。

位移为 0 时正文的 rsp 相对访问只能落在 `.frame N` 区内：必须是 `[rsp + 常量]`（不带变址、不带符号位移），
且 `0 ≤ off`、`off + 访问字节数 ≤ N`，否则报错（区外紧接着是分配器的溢出槽、保存的寄存器和调用者的帧；
没有 `.frame` 时 N = 0，任何访问都报错）。访问字节数依次取自：大小关键字；`{1toN}` 广播（一个元素）；
指令形式里该内存操作数的宽度码——定长码（ps/pd 族与整数向量 16/32/64 字节、标量 ss/sd 4/8 字节、x87 的
2/4/8/10/14/28/94/108 字节、`fxsave` 512 字节等）、随操作数大小的码（由寄存器操作数定；`push`/`pop`
不写关键字是 8 字节）、随向量长度的码（由选中的形式定，xmm/ymm/zmm 行为一致）。`prefetch*` 不访问
确定的字节数，按 1 字节检查（地址必须落在区内）。表里没有大小的码定不出来（远指针 p2、描述符表 s64、
xsave 区 mxsave、`bound` 的 a16/a32、AMX 的 ptr、`bndldx/bndstx` 的 bnd64；共 30 个 iclass，多数本来就
整类拒绝），报错并要求写大小关键字。取地址（`lea r, [rsp + off]`、`.call` 的内存实参）允许 `0 ≤ off ≤ N`；`mov r, rsp`
允许。经这样取得的指针做的访问不检查，越出 `.frame` 区由正文负责。没有访问调用者栈（栈上传参）的写法。

表里没有操作数可描述其效果的指令：`vzeroall` 按写 xmm/ymm/zmm0–15 处理。`vzeroupper` 保留 xmm0–15 的
位 0–127、清 128 位以上：函数全是 128 位值时无影响；有 ymm/zmm 视图时按「写高位、保留低位」建模
（与不带 VEX 的 128 位写方向相反）——之后读到的低 128 位仍是之前的值，所以物理寄存器的值跨它保持
活跃，不会被别的值占用；对之后的读，高位需求在此终止。入口分析：它之后读物理寄存器的高位是已定义
的 0，读低位取决于之前是否写过。虚拟寄存器是值而不是寄存器：跨 `vzeroupper` 活跃的虚拟寄存器（位于
0–15 时）一律溢出到帧，值（含 128 位以上）保持不变；只用 xmm 视图的值也被溢出（保守，未优化）。
发射器在 `ret` 前自动插入的 `vzeroupper` 不经过分配器；xmm 结果与 `inout: xmm` 的低 128 位保留。`emms` 只改 MMX/x87 状态（不参与分配）。按 XED
category 整类拒绝：AMX_TILE、CET（`endbr64/endbr32` 除外）、FCMOV、X87_ALU、FRED、HRESET、
INTERRUPT（`int3` 除外）、LEGACY、LKGS、MPX、MSRLIST、PBNDKB、PCONFIG、SEGOP、SGX、SYSCALL、SYSRET、
SYSTEM（`rdtsc/rdtscp` 除外）、TSX_LDTRK、UINTR、VTX、XSAVE（`xgetbv` 除外）、XSAVEOPT；另拒绝
`fxsave/fxrstor(64)`、`femms`、`xend`、`xabort`。AVX512_VP2INTERSECT（写一对掩码寄存器，表里只有一个）、
AVX512_4FMAPS 与 AVX512_4VNNIW（读连续 4 个向量寄存器，表里只有一个）整类拒绝。`monitor` 的地址取自
rax，表里记为 eax，分配器按 rax 处理。这不是完备性证明：表中其余类别的指令仍假定其寄存器
效果由表中操作数完全描述。
