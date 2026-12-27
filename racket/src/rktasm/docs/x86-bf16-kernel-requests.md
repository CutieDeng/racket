# x86-64 后端：bf16 推理内核的请求

提出方 rktinfer（Racket LLM 推理引擎，下游使用者）
日期 2026-12-28，对的是 `e02b5a9133`（9.3.42）
目标机 lan-11（Ryzen 9 9950X，Zen 5）

下游要在 lan-11 上用本后端写 bf16 GEMV / GEMM 推理内核。后端的能力够用，
卡在一个生成物上：`x86/data/xed-x86.rktd` 不在仓库里，也没有被生成过，
x86 前端因此起不来。

本文只提请求与判据，不含对实现的意见。结论分三档标注：
**已验证**（有实测）、**推断**（写明证据与缺口）、**未查**。

| # | 请求 | 性质 |
|---|---|---|
| 1 | 生成并固定 XED 规范表与解码表 | 硬阻塞 |
| 2 | 表缺失时给诊断，而不是报成内部缺陷 | 易修 |
| 3 | 把 `AVX512_BF16` 加进 isa-set 清单 | 待确认 |
| 4 | Zen 5 调度模型补测浮点与 bf16 助记符 | 非阻塞 |
| 5 | `--roundtrip` 在无 clang 的机器上起不来 | 需决策 |

只有第 1 项阻塞。第 6 节列明不请求的事。


## 1. 生成并固定 XED 表（硬阻塞）

### 现状已验证

2026-12-25 与 2026-12-28 两次在 lan-11 上实测，报错一字不差。
第二次用的是本提交这棵树（9.3.42）导出的 rktasm，跑最小探针：

```
.function probe export (
  in: q.a
)
  mov rax, q.a
  ret
.end
```

```
internal error while checking the input
  (a defect of rktasm, not a diagnosis of the input):
open-input-file: cannot open input file
  path: .../rktasm/driver/../x86/data/xed-x86.rktd
  system error: No such file or directory; errno=2
```

`x86/data/` 连目录都不存在。

### 这在本仓里是已知并接受的失败

不是新问题，也不是本文发现的：

- `docs/system-design.md:74`：套件 2975 个检查、2 个失败，其中一个是
  「`test/x86/alloc-tests.rkt` 缺未入库的 `xed-x86.rktd`」
- `docs/merge-review-2026-11-08.md:16` 与 `:112` 两处同样记载

**至少从 2026-11-08 起就带着这条失败发布。**
所以本请求不是「你们漏了」，而是：这条已知失败挡住了下游，能否排优先级。

### 请求的内容

命令本仓已写明（`x86/README.md:8`、`:266`）：

```sh
racket driver/x86-xed-convert.rkt    <xed-dir> x86/data/xed-x86.rktd
racket driver/x86-xed-decode-gen.rkt <xed-dir> x86/data/xed-decode.rktd
```

要的不是跑一次，是**可复现**。`docs/x86-64-backend-plan.md:22` 自己标着
「版本固定方式与 sha256 待做」，`:65` 也把「取 XED（固定 commit）…… 记 sha256」
列为计划步骤。已读过的版本是 External Release v2026.08.23
（`datafiles/` 155 个条目、6.3 MB、`xed-isa.txt` 含 1228 个 ICLASS 块）。

交付形式不预设：表入库、放构建产物、或给一份带 sha256 的生成脚本，均可。

**验收判据**

- 两张表可由一条记录在案的命令复现，XED 的 commit 与 sha256 写进仓库
- `racket test/x86/alloc-tests.rkt` 通过（主机端，不需要 x86 硬件）
- 上面那个 `probe.asm` 能产出 `.S`


## 2. 表缺失时的诊断（易修）

第 1 节那条错误被报成 `a defect of rktasm, not a diagnosis of the input`。
表不在是环境问题，既不是 rktasm 的缺陷，也不是输入的问题。
建议改成一条指明「表未生成，用 `driver/x86-xed-convert.rkt` 生成」的诊断。

**验收判据**：删掉表再跑，错误信息里出现生成命令。


## 3. 把 AVX512_BF16 加进 isa-set 清单（待确认名字）

本节在 2026-12-28 重写过：原先问的是「bf16 在不在表里」，读了
`config/x86-isa-levels.rktd` 与 `test/x86/alloc-tests.rkt` 之后，
问题比那精确得多，也小得多。

### 已验证的机制

`config/x86-isa-levels.rktd` 是一份 isa-set 白名单。匹配到的指令形式若其 isa-set
不在其中，分配器记 `isa-beyond-simd-level`，**默认动作是 error**
（`config/x86-diagnostics.rktd`，`x86/README.md:500`）。

该文件结尾自己写明哪些集合在清单之外：

> AVX10.2、APX、AMX、AVX512_VBMI/VNNI/FP16/BITALG/...、GFNI、SHA512、SM3/SM4、XOP、
> 系统指令集 ... 都在外面：分配器记下该指令，由诊断策略决定。

**`AVX512_BF16` 正落在那个省略号里**，清单全文无 bf16 字样。

这不是推断。`test/x86/alloc-tests.rkt:2335` 的用例把机制钉死了：

```racket
(let ([r (alloc (one "vaddbf16 zmm.v, zmm.v, zmm.v"))])
  (check-equal? (cats r) (quote (isa-beyond-simd-level)))
  (check-regexp-match #rx"belongs to the instruction set AVX10_2_BF16_512, which no .simd level has and which is not a listed extension" ...)
```

紧接的下一行 `(check-equal? (cats (alloc (one "vaddpd zmm.v, zmm.v, zmm.v"))) (quote ()))`
说明寻常的 AVX-512 浮点是**接受**的——被挡住的专指 BF16 这一族。

### 请求的内容

`(extension ...)` 一节已有现成的先例，三元一组：
`AVX512_IFMA_128/256/512`、`AVX512_VAES_128/256/512`、`AVX512_VPCLMULQDQ_128/256/512`。
照此加入 `VDPBF16PS` 所属的集合即可。该文件的注释要求
「add a set here together with the run-time test for it」，
即同时在 `racket/src/crypto/rktcrypto_cpu.c` 加对应的 CPUID 位
（现有 `RKTCRYPTO_CPU_X86_IFMA` 等可照抄）。

**未查**：`VDPBF16PS` 在 XED 表里的 isa-set 确切名字。按 IFMA/VAES 的命名推断是
`AVX512_BF16_128/256/512`，但表还不存在，无法核实
（上面那条用例里的 `AVX10_2_BF16_512` 是 AVX10.2 的 bf16，不是同一个集合）。
请求第 1 项完成后这个名字即可确定。

### 下游不因此受阻

`--suspicious isa-beyond-simd-level=report` 可把该类别降级，
所以在清单更新之前下游仍能写内核。本项列为**待确认**而非阻塞。

**验收判据**

- 表生成后，一个只含 `VDPBF16PS`（zmm 形式）的最小 `.function` 通过
  `driver/x86-as.rkt --dump-alloc`，不报 `isa-beyond-simd-level`，也不报
  `no-evex-form` 或形式缺失
- 若 XED 的覆盖确有缺口，告知缺在哪即可，下游改内核设计

## 4. Zen 5 调度模型补测浮点与 bf16（非阻塞）

`b8b2e615e0`（2026-12-26）落地的 Zen 5 模型与操作级调度器，下游读过
`data/latency-znver5.rktd` 全文。模型是 lan-11 上手写 .s 探针实测出来的
（gcc 装配、taskset 固定核、perf 读 `cycles:u`、取 N 与 2N 之差、三轮取最小最大），
并且写明「没有实测的助记符落到 default-latency / default-port，
报告里按 未知 标注；本文件不写没量过的数」。下游沿用同一标注纪律。

**已验证的缺口**：实测条目覆盖标量整数、向量整数 ALU / 逻辑 / 移位 / 置换、
`vpmadd52`、AES、CLMUL、SHA-NI、掩码搬运。
**没有任何浮点或 FMA 助记符，也没有 `VDPBF16PS`。**

按该文件自己的规则，bf16 内核的计算指令会落到 `default-latency 1` /
`default-port int`（容量 6）——对一条点积指令是错的。
调度器默认关闭，所以不会悄悄按错模型重排；下游在补测之前不会开它。

**请求**：若 x86 侧要支持浮点或 bf16 内核的调度，模型需补测
`VDPBF16PS` 与相关的 `vfmadd*` / `vmulps` / `vaddps` 一类。
**不请求为下游提前做**——下游可以自己在 lan-11 上照同一方法补测并提交数据，
若这样更合适，请说明希望的提交形式。

**两条已吸收的约束**（不是请求，列出以免重复发现）：

- `call` 与 `.call` 被调度器当屏障（`x86/util/schedule.rkt`）。
  下游原本打算用 `.call` 把 softmax 搬进内核，据此不指望跨调用重排。
- 向量装载的 use-to-use 延迟未测（只测了吞吐 2 条/周期），按标量的 4.00 代。
  下游的 GEMV 是访存主导的，这一项若偏，调度结果不可信。


## 5. 无 clang 机器上的回读闭环（需决策）

`driver/x86-as.rkt:263` 是 `(define clang (find-executable-path "clang"))`，
`:47` 写明 `--target=x86_64-unknown-linux-gnu`。反汇编一侧有三级回退
（`llvm-objdump` → `xcrun` → `objdump`），汇编一侧没有。

lan-11 实测工具链（2026-12-25 与 12-27 两次）：

| 有 | 缺 |
|---|---|
| gcc 14.3.1、GNU as 2.43.1、objdump、perf 6.12.9、python3 3.13.1 | clang、llvm-mc、llvm-mca、nasm |

且无免密 sudo（`sudo: a password is required`）。

Zen 5 模型的探针正是用 gcc 装配的，说明无 clang 环境下做实测走得通；
但那是探针路径，不是 `--roundtrip` 的路径，两件事不等同。

这不挡下游写内核——执行门禁（与 C oracle 对拍）照常能跑，
只是没有 parse 到 emit 到汇编到反汇编的助记符闭环。

**请二选一**

- 让汇编一侧能用 `gcc` / `as`，或
- 明确声明 clang 是 `--roundtrip` 的硬依赖，下游据此安排装或不装

现状下 `--roundtrip` 在 lan-11 上是沉默跳过还是报错，**未查**。


## 6. 不请求的事

- **不请求代写推理内核。** GEMV / GEMM / rope / softmax 由 rktinfer 自己写，
  含其 oracle 与门禁。
- **不请求改 AArch64 侧。** 下游在 AArch64 上遇到的缺陷（NEON 溢出槽冲突）另报。
- **不请求性能优化。** 后端出正确的 `.S` 即可，速度是下游的事。
- **不请求为 bf16 加指令。** 见第 3 节：指令本身预期从 XED 表免费来，
  需要的只是 isa-set 清单里的一条数据。
- **不请求为下游提前做 Zen 5 的浮点补测。** 见第 4 节。


## 7. 为什么走这条路（支撑数据，不含请求）

### 7.1 AArch64 侧已验证 BFDOT 条数就是瓶颈

M5 Max 上的对照探针：六个变体只换内层循环的 8 条计算指令，
访存、指针算术、分支、指令总数全同。512 MB 工作集，5 轮交错，取中位数：

| 变体 | ms | GB/s | 相对基线 |
|---|---:|---:|---:|
| 8 x `bfdot`（真实内核） | 10.441 | 47.89 | 1.00 |
| 8 x `bfmmla` | 16.158 | 30.94 | 0.65 |
| 4 x `bfdot` + 4 x `add` | 7.640 | 65.45 | 1.37 |
| 8 x `fmla .4s` | 6.717 | 74.44 | 1.55 |
| 8 x `add .16b`（访存地板） | 6.781 | 73.73 | 1.54 |

地板之上的每指令成本：`bfdot` 0.461 ms，`bfmmla` 1.176 ms（2.55 倍）。
按 4.0 GHz 折算，8-bfdot 版 2.49 ns 每迭代 = 10.0 周期，BFDOT 约 1 条每周期。
结论：换指令最多 1.54 倍，而 GEMV 的 bfdot 条数被 MAC 数锁死
（每个权重一个 MAC，每条 bfdot 8 个 MAC），没有余量。

### 7.2 VDPBF16PS 每条 4 倍的 MAC

| 指令 | 每条 MAC | 每条吃权重 |
|---|---:|---:|
| AArch64 `BFDOT`（128 位） | 8 | 16 B |
| x86 `VDPBF16PS`（zmm） | 32 | 64 B |

直击 7.1 认定的瓶颈。但结论不是更快：

| 口径 | GB/s |
|---|---:|
| 9950X 双通道 DDR5-5600 理论 | 89.6 |
| M5 Max 单线程 dgemm 实测 | 100.0 |
| M5 Max bf16 内核 单片 / 4 片 实测 | 38.6 / 71.8 |

按保守的 1 条每周期、5.0 GHz 估，x86 单核算力折合 298 GB/s，已越过内存墙。
实际收益是 1 到 2 个核打满带宽（M5 Max 上要 4 到 6 片），把核腾给别的工作；
**绝对上限反而略低于 M5 Max。**

**未查**：`VDPBF16PS` 在 Zen 5 上的真实吞吐（298 是算的不是测的）；
9950X 的实得内存带宽（89.6 是理论值）。这两个数下游会在表到位后自测，
不请求本仓提供。


## 8. 下游已核实的后端事实

列出以说明请求建立在什么基础上，不需要确认。读的是 `e02b5a9133` 的树。

- x86 后端 22 个 `.rkt` 加 README，`util/regalloc.rkt` 1726 行、
  `util/decode.rkt` 752 行、`util/spec.rkt` 973 行。
- `.simd avx512` 给 32 个向量寄存器；`chacha20_avx512` 的双组内核已
  32 zmm 全作状态跑到 15 GB/s。bf16 GEMV 要多累加器，这一条是关键。
- 分配器已按 def-use web 拆分重名值（到达定义加并查集）。
  AArch64 侧让下游踩坑的正是这个问题（死虚拟寄存器被合并到同一物理寄存器，
  产出非法的 `ldp q0, q0`），x86 侧没有。
- 溢出已实现（GPR 8 B、向量 64 B 槽，`vmovdqu64`，不动标志位）；
  AArch64 侧是直接报错。
- `.call NAME(...)` 带完整破坏集；`.macro` / `.for` / `${expr}` 自带参数化展开。
- 已落地并在 lan-11 门禁 0 mismatch 的 AVX-512 内核：`chacha20_avx512`、
  `keccak_avx512`、`poly1305_ifma`、`sha512_avx512`、`aes_ctr_vaes`、`gcm_vaes`。

已知悉的约束：向量实参与结果只能 `xmm0-15`；一个 vreg 全函数一个物理寄存器
（不切分活跃区间）；`inout:` 没有跨 `.call` 的兜底；`.alloca` 未实现。
这些都不挡当前的内核设计。


## 9. 证据出处

路径相对 `racket/src/rktasm/`，读的是 `e02b5a9133`（9.3.42）。

| 位置 | 内容 |
|---|---|
| `x86/README.md:8`、`:266` | XED 两张表的生成命令、表不入库 |
| `x86/README.md:47` | `alloc-tests.rkt` 需要 `xed-x86.rktd` |
| `x86/README.md:46`、`:66-68` | `.simd` 与向量池、`no-evex-form` |
| `x86/README.md:98` | 已落地内核、def-use web 拆分、lan-11 gate 0 mismatch |
| `x86/README.md:99` | 待做列表；Zen 5 调度模型已落地 |
| `x86/README.md:101-` | 调度一节、`--sched` 系列开关 |
| `driver/x86-as.rkt:47`、`:263`、`:264-271` | `--roundtrip`、clang、objdump 回退链 |
| `data/latency-znver5.rktd` | Zen 5 实测模型全文 |
| `config/x86-isa-levels.rktd` | isa-set 白名单；结尾注明 BF16 一族在清单外 |
| `config/x86-diagnostics.rktd` | 各诊断类别的默认动作 |
| `test/x86/alloc-tests.rkt:2335` | bf16 助记符触发 `isa-beyond-simd-level`，默认 error |
| `x86/README.md:482`、`:500` | 诊断类别与 `--suspicious` 的降级用法 |
| `docs/system-design.md:74` | 套件 2 个失败，其一为缺 `xed-x86.rktd` |
| `docs/merge-review-2026-11-08.md:16`、`:112` | 同上，更早的记载 |
| `docs/x86-64-backend-plan.md:22`、`:65` | XED v2026.08.23；版本固定与 sha256 待做 |
| `docs/x86-64-backend-plan.md:657` | lan-11 ISA 标志（含 `avx512_bf16`） |

7.1 的测量方法与完整数据在 rktinfer 项目文档，不在本仓。
