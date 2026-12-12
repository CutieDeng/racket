# rktasm/x86 — x86-64 后端（独立处理逻辑模块）

与 AArch64 管线并列、不共享实现（用户裁定 2026-10-20）；只沿用 directive 约定、
`regen.sh` 的 check/gate/regen 三分工与 C-oracle 差分 harness。规划与数据来源见
`../docs/x86-64-backend-plan.md`。下文路径相对 `racket/src/rktasm`；入口与生成器在 `driver/`，
本目录按 util / component 分层（`../docs/design-structure.md` §0）。

- `driver/x86-xed-convert.rkt <xed-checkout> <out.rktd>`：从 Intel XED datafiles 生成规范表
  （ICLASS/ISA_SET/EXTENSION/FLAGS/ATTRIBUTES/OPERANDS，PATTERN 原样保留供后置的编码器）。
- `x86/component/spec.rkt`（纯定义在 `x86/util/spec.rkt`）：加载 `x86/data/xed-x86.rktd`（生成物，
  不入库；由 `driver/x86-xed-convert.rkt` 从 pin 住的 XED checkout 生成），按助记符 + 操作数形状匹配 XED 形式（legacy/VEX 优先于 EVEX/APX，除非操作数
  本身需要 zmm/k/xmm16+），给出 use/def（显式操作数 + `SUPP` 隐式寄存器，如 `sha256rnds2` 的
  xmm0、`mulx` 的 rdx）与 EFLAGS 读写集。
- `x86/component/parse.rkt`（纯定义在 `x86/util/parse.rkt`）：内核 DSL（Intel 操作数序、GAS Intel 语法）。`.function NAME [export] ( in:/out:/inout: )`
  … `.end`、`.save all|none`、`.rodata NAME [align=N]` … `.end`、`label:`、`.p2align`；虚拟寄存器
  `q./d./w./b.name`、`xmm./ymm./zmm.name`、`k.name`；内存 `[base + index*scale + disp + sym]` 带可选
  `size ptr` 与 `{…}` 修饰。先经共享的 `parser/util/unroll.rkt`（`.for var, lo, hi` / `${expr}`）展开。
- `x86/util/emit.rkt`：输出 `.S`（`#if defined(__x86_64__) && defined(__ELF__)` 整体守卫、`.intel_syntax noprefix`、
  被调用者保存寄存器自动 push/pop、用到 ymm/zmm 时 `ret` 前自动 `vzeroupper`、局部标号改名
  `.L<fn>_<label>`、`.note.GNU-stack`）。非 ELF 的 x86-64（macOS/Windows）保持 C/intrinsics 路径。
- `driver/x86-as.rkt`：驱动。`racket driver/x86-as.rkt [-o out.S] [--roundtrip] [--dump-usedef] [--dump-alloc] [--abi NAME] [--suspicious CATEGORY=ACTION]… [--suspicious-default ACTION] in.asm`
  （后三个选项见「调用约定」「诊断分级」）。
  `--roundtrip` 在 Mac 上用 `clang --target=x86_64-unknown-linux-gnu -c` 交叉汇编并以
  `llvm-objdump --x86-asm-syntax=intel` 读回，比对助记符序列（parse→emit→assemble→disassemble 闭环）。

内核源在 `racket/src/crypto/asm/x86/<kernel>.asm`，维护脚本 `racket/src/crypto/asm/x86/regen-x86.sh`
（`regen <kernel>` / `check [kernel]`（字节级再生稳定）/ `gate [kernel]`（仅 x86-64 Linux：
gcc 编 harness + 已提交 `.S`，对 C/intrinsics oracle 差分 + KAT + `BENCH` 行））。

- `x86/util/regalloc.rkt`：虚拟寄存器 → 物理寄存器。指令级活跃性（标号/跳转构成的控制流）、含显式与隐式物理
  寄存器的干涉图（vreg 不会落在正承载 `sha256rnds2` 隐式操作数的 xmm0 上，但 xmm0 空闲时可复用）、
  拷贝合并（Briggs/George，合并后的自拷贝删除；只合并传送宽度不小于两端寄存器用到的最宽宽度的传送：虚拟寄存器按它在本函数里出现过的最宽视图，物理 GPR 与掩码寄存器按整个寄存器，物理向量寄存器按它在本函数里出现过的最宽视图（至少 xmm），带写掩码修饰的传送不算拷贝，`kmovb`/`kmovw`/`kmovd` 按助记符的位数。`mov eax, eax`、`kmovb k1, k1`、VEX 的 `vmovdqa xmm0, xmm0` 会清高位，不是空操作，留在输出里）、Chaitin-Briggs simplify-select；不溢出（寄存器不够时
  报错并指出压力点）。`in:`/`inout:`/`out:` 按调用约定（见「调用约定」一节）预着色：整数实参 rdi rsi rdx rcx r8 r9、向量实参 xmm0–7、
  整数结果 rax rdx、向量结果 xmm0 xmm1；
  一个 vreg 全函数一个物理寄存器（不切分活跃区间）；节点顺序=首次出现顺序，再生字节稳定。
  池：GPR 15 个（无 rsp）、向量 xmm0–15、掩码 k1–k7。`driver/x86-as.rkt --dump-alloc` 打印映射。
  主机端检查 `test/x86/alloc-tests.rkt`（不需 x86 硬件；需要 `x86/data/xed-x86.rktd`）。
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
  存回；GPR 8 B、向量 64 B 槽，用 `mov`/`vmovdqu64`/`kmovq`，不动标志位，adc/adox 链安全），重做分配直到成功；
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
待做：GCM 调优（2-clmul 约简、轮密钥常驻）、两地址改写、Zen 5 调度模型（X1-3）；`.frame`、`.call` 破坏集已落地（上文），`.alloca` 未实现。

## 解码器（反汇编）

`x86/util/decode.rkt` 是由 Intel XED 数据文件驱动的 x86-64 解码器：XED 的长度解码（`xed-ild.c`）
照 64 位路径移植，指令形式、非终结符、宏、字段直接解释 XED 的 datafiles。表
`x86/data/xed-decode.rktd` 由 `driver/x86-xed-decode-gen.rkt <xed-checkout>` 生成（不入库）；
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
结构规则只能有 util/、component/、data/，而 `x86/data/` 是被忽略的生成数据；每个约定一个 `(NAME (FIELD VALUE ...) ...)`，字段说明在文件头），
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
驱动的 `--abi NAME`（默认 `sysv`；未知名字报错退出）。不支持：栈上传参（第 7 个整数实参起）、以 al 传
变参向量个数的入口、以 r10 传静态链的入口（读这两个寄存器的入口值与读其他未写寄存器一样报错，消息文本
对所有寄存器相同；仅当函数体任何位置都不写该寄存器时，记录的 `note` 字段说明「若本意是读入口值：该约定
下它是变参计数/静态链，不支持」，驱动在错误行之后另起一行 `note:` 打印）、按内存返回的聚合。

已知限制：经第二个整数结果寄存器（rdx）返回值必须声明第二个 `out:`；没有声明时 rdx 在 `ret` 处不受保护
（分配器可以把别的值放进去）。无 `out:` 的函数显式写 rdx（`mov rdx, 5`）会记 `undeclared-result-write`；
`mul`/`div`/`cqo` 等对 rdx 的隐式写不记录（内核里它们是临时值，记录会全部是误报），所以这类函数若确实
经 rdx 返回，没有任何提示。

## 诊断分级

分配器的诊断是记录（`x86/util/diag.rkt`）：类别 id、级别、函数名、行号、指令文本、说明。两级：
- `error`：输入被拒绝。分配器抛 `exn:fail:x86-alloc`，消息与以往相同，`diagnostic` 字段是记录。类别：
  `undefined-register-read` `no-form` `unknown-label` `ambiguous-memory-size` `unmodelled-transfer`
  `unmodelled-state` `unmodelled-branch` `indirect-jump` `indirect-call` `implicit-register` `frame-access`
  `rsp-at-depth` `rsp-change` `rsp-unbalanced` `call-alignment` `ret-operand` `falls-off-end` `signature`
  `register-class` `rex-conflict` `out-of-registers` `operand-conflict` `mask-k0` `mask-zeroing`
  `no-evex-form` `call-arguments` `duplicate-label` `internal`。`internal` 不是对输入的诊断：分配过程中
  任何非诊断异常都被 `allocate-fn` 包成这一类，消息带函数名、函数所在行和「internal error」字样。驱动
  对解析与分配的诊断打印一行 `FILE: error: …`（不带调用栈），对其他异常打印
  `FILE: internal error while <阶段> …`，退出码均为 1。
- `suspicious`（可能的混淆代码）：分配结果正确，写法通常是笔误或掩盖了笔误。记录随 `alloc-result` 的
  `diagnostics` 字段返回，分配器不打印、不决定如何处置，输出的汇编与是否记录无关。

处置由调用方的策略决定（`x86/util/diag-policy.rkt` 的 `make-diagnostic-policy`，分配器不引用它）：每个 suspicious 类别取
`ignore`（丢弃）、`report`（打印到 stderr，输出与退出码不变）或 `error`（打印，不写输出，退出码 1）。
各类别的默认动作是数据：`config/x86-diagnostics.rktd`（`(CATEGORY ACTION "说明")`，当前全部为 `report`），由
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
生成的表比原来多 1 个类，原有 1932 个类逐项不变。`x86/data/xed-x86.rktd` 不入库，需要重新生成才有
`prefetchw`；旧表下它仍按未知指令报错。

内存操作数的各部分必须能组成一个地址（基址 + 变址*比例 + 位移 + 符号，各至多一个），否则解析报错，
不再丢弃：第三个寄存器、第二个带比例的变址、被减的寄存器或符号（`[a - b]`）、第二个符号、`rip` 与其他
寄存器并用。`[a - 8]`（减号后有空格）现在接受。`{z}` 不跟写掩码时报错（`mask-zeroing`；汇编器会无声
丢掉它）。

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
