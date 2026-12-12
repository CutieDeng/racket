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
- `driver/x86-as.rkt`：驱动。`racket driver/x86-as.rkt [-o out.S] [--roundtrip] [--dump-usedef] [--dump-alloc] in.asm`。
  `--roundtrip` 在 Mac 上用 `clang --target=x86_64-unknown-linux-gnu -c` 交叉汇编并以
  `llvm-objdump --x86-asm-syntax=intel` 读回，比对助记符序列（parse→emit→assemble→disassemble 闭环）。

内核源在 `racket/src/crypto/asm/x86/<kernel>.asm`，维护脚本 `racket/src/crypto/asm/x86/regen-x86.sh`
（`regen <kernel>` / `check [kernel]`（字节级再生稳定）/ `gate [kernel]`（仅 x86-64 Linux：
gcc 编 harness + 已提交 `.S`，对 C/intrinsics oracle 差分 + KAT + `BENCH` 行））。

- `x86/util/regalloc.rkt`：虚拟寄存器 → 物理寄存器。指令级活跃性（标号/跳转构成的控制流）、含显式与隐式物理
  寄存器的干涉图（vreg 不会落在正承载 `sha256rnds2` 隐式操作数的 xmm0 上，但 xmm0 空闲时可复用）、
  拷贝合并（Briggs/George，合并后的自拷贝删除；只合并传送宽度不小于两端寄存器用到的最宽宽度的传送：虚拟寄存器按它在本函数里出现过的最宽视图，物理 GPR 与掩码寄存器按整个寄存器，物理向量寄存器按它在本函数里出现过的最宽视图（至少 xmm），带写掩码修饰的传送不算拷贝，`kmovb`/`kmovw`/`kmovd` 按助记符的位数。`mov eax, eax`、`kmovb k1, k1`、VEX 的 `vmovdqa xmm0, xmm0` 会清高位，不是空操作，留在输出里）、Chaitin-Briggs simplify-select；不溢出（寄存器不够时
  报错并指出压力点）。`in:`/`inout:` 按 SysV 位置预着色 rdi rsi rdx rcx r8 r9，`out:` 首个 rax；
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

- `.simd sse|avx2|avx512`（函数内）：向量池 16 或 32 个寄存器；分配后驱动检查落在 xmm16–31 的指令
  必须有 EVEX 形式（否则报错提示换 AVX-512 助记符）。
- `.frame N`（函数内）：N 字节栈暂存，正文用 `[rsp + off]` 访问；发射器在 push 之后 `sub rsp`、每个 `ret`
  前 `add rsp`，并按返回地址 + push 数把大小补到 16 字节对齐。
- `.macro NAME p1, p2 … .endm` / `NAME(a, b)`：参数化文本宏（`x86/util/macro.rkt`，体内 `\p1`、`\@` 为每次展开
  的计数器），在 `.for` 展开之前展开，可嵌套、可含 `.for`。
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

入口处未写先读的物理寄存器：rdi rsi rdx rcx r8 r9、xmm0–7 视为签名没有列出的实参，值保持到读取处
（它与读取前定义的所有值冲突）；其余物理寄存器（rax、rbx、r10、xmm8 …）在某条从入口出发的路径上
未写先读时报错并指出读它的指令。`push` 保存寄存器不算读，`ret` 和不带实参表的 `call` 也不算。
判定只看整寄存器的写：`mov ah, 1` 之后读 `ah` 可以，读 `ax`（低 8 位未写）不在此检查之内。

不能留在 rax 的结果（`out:`）在每个 `ret` 前拷入 rax，可与普通值一样溢出。溢出轮数的上界是函数里
值的个数，不是常数。

签名：只定义了一个结果位置（首个 `out:` 在 rax），多于一个 `out:` 报错；同一个名字在签名里出现两次
（含同时出现在 `inout:` 与 `out:`）报错。没有 `out:` 的函数如果正文写了 rax（`mov rax, q.v … ret`），
分配器无法区分它是结果还是临时量，一律按 `ret` 处读 rax 处理：从该写入到 `ret` 之间 rax 不会被别的值
或溢出临时量占用。rdx、xmm0、xmm1 没有这个处理（已提交内核把它们当隐式操作数的临时寄存器，按读处理
会改变 8 个内核的输出）：经 rdx:rax 或 xmm0 返回而不声明 `out:` 的函数，返回值不受保护；结果请用
`out:` 声明。

内存操作数的大小：助记符和寄存器操作数都定不了宽度时（`mul [p]`、`inc [p]`、`mov [p], 1`、
`shl [p], cl`、`bt [p], 3`、`movzx r, [p]`、`cvtsi2sd x, [p]` 等）必须写 `byte/word/dword/qword ptr`，
否则报错；各宽度形式读写的寄存器不同。`push [p]`、`pop [p]` 在 64 位模式下宽度唯一，照常接受。
向量长度同理：同一写法对应多个向量长度的形式时（`vcvtpd2ps x, [p]`、`vcvttpd2dq x, [p]`、
`vcvtqq2ps x, [p]`、`vfpclasspd k, [p], imm`）必须写 `xmmword/ymmword/zmmword ptr` 或 `{1toN}` 广播，
否则报错（clang 对这些写法同样报 ambiguous operand size）。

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
没有 `.frame` 时 N = 0，任何访问都报错）。访问字节数取自大小关键字，其次取自指令形式；定不出来时报错
并要求写大小关键字。取地址（`lea r, [rsp + off]`、`.call` 的内存实参）允许 `0 ≤ off ≤ N`；`mov r, rsp`
允许。经这样取得的指针做的访问不检查，越出 `.frame` 区由正文负责。没有访问调用者栈（栈上传参）的写法。

表里没有操作数可描述其效果的指令：`vzeroall` 按写 xmm/ymm/zmm0–15 处理；`vzeroupper` 在函数里有
ymm/zmm 视图时同样处理，全是 128 位值时无影响；`emms` 只改 MMX/x87 状态（不参与分配）。按 XED
category 整类拒绝：AMX_TILE、CET（`endbr64/endbr32` 除外）、FCMOV、X87_ALU、FRED、HRESET、
INTERRUPT（`int3` 除外）、LEGACY、LKGS、MPX、MSRLIST、PBNDKB、PCONFIG、SEGOP、SGX、SYSCALL、SYSRET、
SYSTEM（`rdtsc/rdtscp` 除外）、TSX_LDTRK、UINTR、VTX、XSAVE（`xgetbv` 除外）、XSAVEOPT；另拒绝
`fxsave/fxrstor(64)`、`femms`、`xend`、`xabort`。AVX512_VP2INTERSECT（写一对掩码寄存器，表里只有一个）、
AVX512_4FMAPS 与 AVX512_4VNNIW（读连续 4 个向量寄存器，表里只有一个）整类拒绝。`monitor` 的地址取自
rax，表里记为 eax，分配器按 rax 处理。这不是完备性证明：表中其余类别的指令仍假定其寄存器
效果由表中操作数完全描述。
