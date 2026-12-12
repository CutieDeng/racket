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
