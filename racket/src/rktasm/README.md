# rktasm

一个用 Racket 编写的 ARM64 汇编编译器框架，支持 Lisp S-expression 语法编写 ARM64 汇编代码。

> **命名与来历**：rktasm 原名 **asmp**，2026-08 由独立仓
> `/Users/cutiedeng/Y2026/M05/D29/asmp.git`（feat/regalloc-scheduler 分支）
> 以工作树快照方式并入 racket 树（racket/src/rktasm，与 rktio/crypto/random
> 平级）；入树前的提交历史与 `.S` provenance 头里引用的 asmp commit 以原仓
> 为准。树内源码注释与文档中的 "asmp" 均指本组件。
>
> **构建独立性**：rktasm 是**开发期工具**，不进 racket 构建图——消费方
> （rktcrypto 等）提交装配产物 `.S`，构建只需 C 工具链；rktasm 仅在
> `regen`（再生内核）时被调用（见 `crypto/asm/regen.sh`，`RKTASM` 环境
> 变量可覆盖定位）。原仓的 `research/deflate-optimization/` 与 `example/` 也随迁，二者都是
> `lib/deflate01/` 的旧副本（见文末「重复、无读者与无引用的文件」）。

## 功能特性

- **Lisp 风格汇编语法**：使用 S-expression 编写 ARM64 汇编，代码更易读、易维护
- **完整编译管线**：解析 → 验证 → CFG 构建 → 寄存器分配 → 代码生成
- **虚拟寄存器支持**：自动进行图着色寄存器分配，支持溢出处理
- **多种 ABI 支持**：支持 `aapcs64`、`leaf`、`naked` 三种调用约定
- **双语法输出**：支持 GNU 和 Apple 汇编语法
- **ARM MRS 数据驱动**：基于 ARM 官方 Machine Readable Specification 自动生成指令编码
- **具名系统寄存器**：`mrs`/`msr` 支持具名 AArch64 系统寄存器操作数(如 `CNTVCTSS_EL0`),发射时翻成结构式 `Sx_x_Cx_Cx_x`(下游汇编器都认);寄存器表由 AARCHMRS `Registers.json` 生成

## 安装

### 依赖

- 本仓库构建的 Racket：持久化数据结构 `racket/pvector`、`racket/intmap`、`racket/intbits`、`racket/omap`、
  `racket/graph` 在本仓库的 `racket/collects/racket/` 里，上游 Racket 没有。没有 `vendor/` 目录。

### 获取代码

rktasm 在本仓库的 `racket/src/rktasm`，下面的命令都在这个目录下运行：

```bash
cd racket/src/rktasm
```

### 预编译（推荐）

首次运行前预编译可大幅提升启动速度：

```bash
# 编译主入口及其所有依赖
raco make cli/as.rkt
```

预编译后运行时间从数秒降至约 0.4 秒。

### 打包可执行文件

```bash
# 创建独立可执行文件
raco exe -o rktasm cli/as.rkt

# 运行 (同样须在 racket/src/rktasm 下, 或加 --abi-config, 见下)
./rktasm --gnu-input -o hello.s example/011-gnu-standalone-hello.asm
```

### 创建可分发包

生成可在无 Racket 环境的机器上运行的分发包：

```bash
raco exe -o rktasm cli/as.rkt
raco distribute dist/ rktasm
```

生成的 `dist/` 目录包含所有依赖，可直接复制到目标机器运行。

## 使用方法

### 基本用法

`cli/as.rkt` 可以在任何目录运行：默认的 ABI 定义 `config/abi.rktd` 按 rktasm 目录定位（`driver/wiring.rkt`
的 `default-config`，绝对路径），与 cwd 无关；`--abi-config <路径>` 换成别的文件（相对路径按 cwd）。
默认输入语法是 S 表达式，GNU 语法输入加 `--gnu-input`。

```bash
# S 表达式输入, 输出到标准输出
racket cli/as.rkt example/009-deflate-fixed-fast.d

# GNU 语法输入, Apple 汇编语法输出到文件 (crypto/asm/regen.sh 另加 --elim --default-abi aapcs64 --keep-comments)
racket cli/as.rkt --gnu-input --apple --allow-sp-writes -o output.s example/013-deflate-fixed-fast.asm

# 详细输出模式
racket cli/as.rkt -v example/009-deflate-fixed-fast.d
```

### 命令行选项

| 选项 | 说明 |
|------|------|
| `-o FILE` | 输出到文件 |
| `--stdout` | 输出到标准输出 |
| `-v`, `-vv`, `-vvv` | 详细程度 |
| `--gnu-input` / `--sexp-input` / `--input-syntax SYNTAX` | 输入语法（默认 S 表达式） |
| `--gnu` / `--apple` | 选择汇编语法（默认 GNU） |
| `--stop-after PHASE`, `-S PHASE` | 在指定阶段停止（parse/validate/cfg/regalloc/emit） |
| `--dump FLAGS`, `-d FLAGS` | 调试输出（ast/cfg/liveness/interference/allocation） |
| `-g`, `--debug-lines` | 生成源码行号和寄存器变量 DWARF 调试信息 |
| `--debug-reg-map` | 在输出汇编中追加虚拟寄存器分配映射注释 |
| `--cfi` | 生成调用帧展开信息，支持常见 `sp`/`fp` 栈帧 |
| `--default-abi ABI` | 未指定调用 ABI 时的兼容默认值（aapcs64/leaf/naked/auto） |
| `--abi-config PATH` | ABI 配置文件（默认 rktasm 目录下的 `config/abi.rktd`，与 cwd 无关） |
| `--allow-sp-writes` | 允许源码直接写 `sp`（默认警告） |
| `--no-spill` | 禁止寄存器溢出（默认允许）；需要溢出时报错 |
| `--sched` | 启用列表调度器 |
| `--no-verify-save-load` | 跳过 save/load 验证 |

完整列表见 `racket cli/as.rkt --help`。

### 退出码与配置错误

| 退出码 | 含义 |
|------|------|
| 0 | 成功 |
| 1 | 汇编有错误（解析、校验、CFG、寄存器分配等，含「编译器错误」），或命令行本身不合法（未知选项、缺参数） |
| 2 | 配置错误：环境变量或选项的值不合法（如 `ASMP_SCHED_ISSUE=abc`、`--sched-model nosuch`、`-S nosuch`），ABI 配置文件不存在或读不了 |

配置在汇编开始前建好：全部环境变量与选项的值都检查完后，每条问题向标准错误打印一行
`配置错误: <设置>=<值>: <原因>`，以 2 退出，不做任何汇编。环境变量（`ASMP_*`、`RKTASM_*`）与它们接受的值见
`docs/system-design-params.md` §3；在进程内调用时，配置错误是异常 `exn:fail:rktasm:config`（`docs/system-design.md` §6）。

### 运行测试

```bash
raco make cli/as.rkt test/*.rkt
raco test -j 8 test                 # 全部
raco test test/integration-test.rkt # 单个
```

## 语法示例

### 基本指令

```lisp
;; 算术运算
(add x0 x0 x1)           ; x0 = x0 + x1
(sub x2 x0 1)            ; x2 = x0 - 1
(mul x3 x1 x2)           ; x3 = x1 * x2

;; 位移操作
(add x0 x0 x1 lsl 2)     ; x0 = x0 + (x1 << 2)

;; 比较与分支
(cmp x0 0)
(b.eq label_zero)
(b.ne label_nonzero)
```

### 内存访问

```lisp
;; 加载/存储
(ldr x0 (sp 0))          ; 从 [sp] 加载
(str x1 (x0 16))         ; 存储到 [x0 + 16]
(ldr x2 (x0 8 !))        ; 前索引：x0 += 8, 然后加载
(str x3 (x0) 8)          ; 后索引：存储，然后 x0 += 8
```

### 函数定义

```lisp
;; 默认 ABI
(: function my_add)
(: label entry)
    (add x0 x0 x1)
    (ret)
(: end-function)

;; 显式指定 ABI（在 function 行中声明）
(: function my_func (abi aapcs64))
(: label entry)
    (add x0 x0 x1)
    (ret)
(: end-function)

;; 叶函数 - 不调用其他函数，可优化
(: function leaf_func (abi leaf))
(: label entry)
    (madd x0 x0 x1 xzr)
    (ret)
(: end-function)

;; 裸函数 - 无自动 prologue/epilogue
(: function naked_func (abi naked))
(: label entry)
    ;; 手动管理栈帧
    (stp x29 x30 (sp -16 !))
    (mov x29 sp)
    ;; ...
    (ldp x29 x30 (sp))
    (add sp sp 16)
    (ret)
(: end-function)
```

### 函数属性

函数声明支持在 `(: function name ...)` 后添加属性：

```lisp
(: function my_func (abi aapcs64) (attr1) (attr2 value))
```

**已实现的属性：**

| 属性 | 说明 |
|------|------|
| `(abi <name>)` | 指定调用约定：`aapcs64`、`leaf`、`naked` |
| `(inline-only)` | 仅作为 inline 模板使用，不作为独立函数输出 |

**未实现的属性（仅解析，无实际功能）：**

解析器允许任意属性语法，但以下属性**当前未实现**，解析时会向 stderr
**告警并忽略**（GNU 前端的 `.clobber` 同理）：

- `(noinline)` - 无效果

这些属性作为语法预留存在，未来版本可能实现。

### 虚拟寄存器

```lisp
(: function example)
(: label entry)
    ;; 使用虚拟寄存器，编译器自动分配物理寄存器
    (mov x.temp x0)
    (add x.result x.temp x1)
    (mov x0 x.result)
    (ret)
(: end-function)
```

### 寄存器语法

| 语法 | 说明 |
|------|------|
| `x0-x30`, `w0-w30` | 通用寄存器 |
| `sp`, `zr` | 栈指针、零寄存器 |
| `v0-v31` | SIMD 向量寄存器 |
| `z0-z31` | SVE 向量寄存器 |
| `p0-p15` | SVE 谓词寄存器 |
| `x.name` | 虚拟寄存器 |

## 项目结构

分层规则（util = 纯计算，component = 状态 / IO / 缓存，driver = 入口与装配）见
`docs/design-structure.md` §0；`test/structure-test.rkt` 机器检查。模块目录里只有 `util/`、
`component/`、`data/` 与 README。

```
racket/src/rktasm/
├── cli/as.rkt              # 汇编器入口垫片, 转发到 driver/as.rkt
├── driver/                 # 全部入口: as.rkt (命令行 → 系统配置与 as-options, 在 call-with-system 里运行)、
│                           #   x86-as.rkt、数据生成器 gen-*、提取工具; wiring.rkt 是组装层: default-config、
│                           #   config-from-environment、make-system (见 docs/system-design.md、driver/README.md)
├── system/util/            # 系统: define-interface、system、current-system、system-config
├── assembler/              # 汇编器: util/ (options、stages、diagnostics), component/assemble.rkt
├── parser/                 # S 表达式与 GNU 语法前端、AST、.for 展开、GNU 语法输出
├── syntax/                 # 指令规范与校验 (legacy 校验器、系统寄存器); data/ 是 MRS 生成的表
├── grammar/                # MRS 汇编语法: 编译、匹配、校验、use/def 角色
├── semantic/               # CFG、use-def、inline、函数克隆、IPA 调用约定、public ABI
├── pipeline/               # 寄存器分配 (regalloc/)、调度器、调度模型、分析报告
├── codegen/                # 汇编文本输出、--debug-reg-map
├── x86/                    # x86-64 后端 (独立实现, 见 x86/README.md)
├── encode/                 # 指令编码字段表 (只有测试使用, 见 encode/README.md)
├── operand/                # 没有引用 (见 operand/README.md)
├── tool/                   # syntax-variant 旧副本 (见 tool/README.md)
├── config/abi.rktd         # ABI 定义 (默认 ABI 配置文件, default-config 给绝对路径)
├── data/                   # aarchmrs/ (MRS 压缩包, regen 输入)、latency.rktd (调度模型, Apple M 近似)
├── lib/                    # 库: deflate01、zstd01、avl-batch、avl-forest
├── example/                # 示例源 (多为 lib/deflate01/src 的副本, 见 example/README.md)
├── research/               # deflate-optimization: lib/deflate01 的旧副本
├── benchmark/              # 基准 (见 benchmark/README.md)
├── docs/                   # 设计文档与检视记录
└── test/                   # raco test 测试
```

持久化数据结构 (pvector/intmap/intbits/graph) 已全部使用 core 原生实现
（原 vendor cutie-ftree 于 2026-08-06 吸收清零）。

## 编译管线

```
源文件 (.d)
    ↓
1. PARSE      - S-expression → AST
    ↓
2. VALIDATE   - 语法/操作数验证
    ↓
3. CFG        - 控制流图构建
    ↓
4. SEMANTIC   - use-def / 分支分析
    ↓
5. REGALLOC   - 活性分析 → 干涉图 → 图着色分配
    ↓
6. REWRITE    - 虚拟寄存器 → 物理寄存器
    ↓
7. SAVE/LOAD  - 插入 callee-save/restore
    ↓
8. EMIT       - 生成 ARM64 汇编
    ↓
输出文件 (.s)
```

## 示例文件

| 文件 | 说明 | 运行命令 |
|------|------|----------|
| `example/009-deflate-fixed-fast.d` | S 表达式输入的 deflate 固定 Huffman 版本 | `racket cli/as.rkt example/009-deflate-fixed-fast.d` |
| `example/011-gnu-standalone-hello.asm` | GNU 输入, Linux 独立程序 (svc 系统调用) | `racket cli/as.rkt --gnu-input example/011-gnu-standalone-hello.asm` |
| `example/012-macos-standalone-hello.asm` | GNU 输入, macOS 上调用 `puts` 的 `main` | `racket cli/as.rkt --gnu-input --apple example/012-macos-standalone-hello.asm` |
| `example/013-*.asm` … `053-*.asm` | deflate 各版本 (GNU 输入), `lib/deflate01/src/` 的副本 | `racket cli/as.rkt --gnu-input --apple example/019-deflate-fixed-chain.asm` |

## 重复、无读者与无引用的文件（只标注，不删除）

2026-11-08 检视（`docs/merge-review-2026-11-08.md` §4 C1–C4）找到的重复与死代码。用户决定不删除，
只标注（同文 §5）。下表每项写明是什么、以哪一份为准（「规范」：改动时只改它）；细节与依据在
「详见」一栏的 README。依据是在 9a48587076 上按字符串路径（含 `define-runtime-path`）反查
require 与数据路径、`cmp`/`diff`、把生成器输出到临时目录后与已提交数据比对。

| 项 | 是什么 | 规范 | 详见 |
|---|---|---|---|
| `driver/gen-config.rkt`、`driver/mrs-converter.rkt` | 与 `driver/gen-encoding-fields.rkt` 代码相同，写同一目录 `encode/data/config-generated/` | `driver/gen-encoding-fields.rkt` | `driver/README.md` |
| `driver/gen-variant-indexes.rkt`、`driver/extract/cache-rebuilder.rkt` | 与 `driver/gen-cached.rkt` 写同一组 `syntax/data/cached/*.rktd`；只有 gen-cached 的输出与已提交文件逐字节相同 | `driver/gen-cached.rkt` | `driver/README.md` |
| `driver/extract/use-def-extractor.rkt`、`driver/extract/branch-extractor.py` | 与 `driver/gen-use-def.rkt`、`driver/gen-branch-patterns.rkt` 写同一个 `semantic/data/` 文件 | `driver/gen-use-def.rkt`、`driver/gen-branch-patterns.rkt` | `driver/README.md` |
| `driver/extract/alias-extractor.py`、`driver/extract/optional-extractor.rkt` | 都写 `syntax/data/alias-signatures.rktd`、`alias-transforms.rktd`；这两个文件不在树里，运行时不用 | — | `driver/README.md` |
| `driver/extract/` 其余文件 | 写不在树里或没有读者的文件，或与 `driver/gen-*` 重复 | 见 driver/README.md | `driver/README.md` |
| `tool/` | `syntax/{util,component}/extract/syntax-variant.rkt` 的旧副本，只被 `driver/extract/` 与 `driver/tool-extract-syntax.rkt` 使用 | `syntax/…/extract/syntax-variant.rkt` | `tool/README.md` |
| `operand/` | 没有任何文件 require | — | `operand/README.md` |
| `syntax/component/class.rkt`、`syntax/component/lookup.rkt` | 没有任何文件 require | — | `syntax/README.md` |
| `syntax/{util,component}/alias.rkt` | 只有 `test/alias-test.rkt` 使用 | — | `syntax/README.md` |
| `encode/` | 只有 `test/encode-loader.rkt` 使用；`docs/x86-64-backend-plan.md` 计划在其下生成 x86 编码表 | — | `encode/README.md` |
| `syntax/data/{instruction-constraints,layer2-types,layer3-summary,layer3-types,instruction-aliases}.rktd`、`encode/data/config/` | 没有读者 | — | `syntax/data/README.md`、`encode/README.md` |
| `driver/parse.rkt`、`parse2.rkt`、`diagnose.rkt`、`diagnose-repl.rkt`、`tool-extract-syntax.rkt` | 没有被脚本、测试或模块引用的入口；parse/parse2 只收 S 表达式输入 | 汇编器入口 `cli/as.rkt` | `driver/README.md` |
| `research/deflate-optimization/`、`example/` 的 deflate 源 | `lib/deflate01/` 的旧副本（example 的 37 个 deflate 源 36 个与 `lib/deflate01/src/` 逐字节相同）；`test/` 的 deflate 测试读的仍是这两处 | `lib/deflate01/` | 三处各自的 README |
| `benchmark/` 与 `benchmark/sha1/` 的 `debug_sha1.c` 等 5 个文件 | 两处逐字节相同；SHA-1 基准的输入 `example/000-neon-sha1.d` 等不在树里 | — | `benchmark/README.md` |

## License

[待补充]
