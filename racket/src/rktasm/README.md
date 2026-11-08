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
> 变量可覆盖定位）。原仓的 `research/`、`example*/` 未随迁。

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

- [Racket](https://racket-lang.org/) 编程环境

### 获取代码

```bash
git clone <repository-url>
cd asmp
```

无需额外安装依赖，所有必要的库已包含在 `vendor/` 目录中。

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
raco exe -o asmp cli/as.rkt

# 运行
./asmp example/001-basic.d
```

### 创建可分发包

生成可在无 Racket 环境的机器上运行的分发包：

```bash
raco exe -o asmp cli/as.rkt
raco distribute dist/ asmp
```

生成的 `dist/` 目录包含所有依赖，可直接复制到目标机器运行。

## 使用方法

### 基本用法

```bash
# 编译并输出到标准输出
racket cli/as.rkt example/001-basic.d

# 编译到文件
racket cli/as.rkt -o output.s example/001-basic.d

# 详细输出模式
racket cli/as.rkt -v example/001-basic.d
```

### 命令行选项

| 选项 | 说明 |
|------|------|
| `-o FILE` | 输出到文件 |
| `--stdout` | 输出到标准输出 |
| `-v`, `-vv`, `-vvv` | 详细程度 |
| `--gnu` / `--apple` | 选择汇编语法（默认 GNU） |
| `--stop-after=PHASE` | 在指定阶段停止（parse/validate/cfg/regalloc/emit） |
| `--dump=INFO` | 调试输出（ast/cfg/liveness/interference/allocation） |
| `-g`, `--debug-lines` | 生成源码行号和寄存器变量 DWARF 调试信息 |
| `--debug-reg-map` | 在输出汇编中追加虚拟寄存器分配映射注释 |
| `--cfi` | 生成调用帧展开信息，支持常见 `sp`/`fp` 栈帧 |
| `--default-abi=ABI` | 未指定调用 ABI 时的兼容默认值（aapcs64/leaf/naked/auto） |
| `--allow-spill` | 允许寄存器溢出 |
| `--no-verify-save-load` | 跳过 save/load 验证 |

### 运行测试

```bash
racket test/integration-test.rkt
racket test/parser-test.rkt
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

```
asmp/
├── cli/                    # 命令行工具
│   ├── as.rkt              # 主汇编器入口 (垫片, 转发到 driver/as.rkt)
│   ├── parse.rkt           # 解析器 CLI
│   └── diagnose.rkt        # 诊断工具
├── driver/                 # 程序入口与组装层
│   ├── wiring.rkt          # 组装层: default-config、config-from-environment、make-system, 进程的默认系统
│   ├── as.rkt              # 汇编器命令行 → (系统配置, as-options), call-with-system 里运行
│   └── gen-instruction-spec.rkt # 读 MRS JSON, 写 instruction-spec.rktd
├── system/util/            # 系统 (docs/system-design.md)
│   ├── interface.rkt       # define-interface: <名>-impl 结构与转发函数
│   ├── system.rkt          # system、current-system、call-with-system、system-replace
│   └── config.rkt          # system-config: 按组件分节的配置
├── assembler/              # 汇编器 (driver/as.rkt 的实现)
│   ├── util/               # 设置 (options)、阶段计算 (stages)、诊断文本 (diagnostics)
│   └── component/          # assemble.rkt: 读入、打印、写出; 库入口 assemble
├── parser/                 # 解析模块
│   ├── frontend.rkt        # 高层解析接口
│   ├── parser.rkt          # S-expression 解析器
│   └── ast.rkt             # AST 定义
├── syntax/                 # 语法验证
│   ├── validator.rkt       # 指令验证器
│   ├── spec.rkt            # 指令规格
│   └── util/extract/instruction-spec.rkt # 从 MRS JSON 推导指令规格条目
├── semantic/               # 语义分析
│   ├── control-flow.rkt    # 控制流图构建
│   └── use-def.rkt         # use-def 分析
├── pipeline/               # 编译管线
│   ├── pipeline.rkt        # 管线协调器
│   └── regalloc/           # 寄存器分配
├── codegen/                # 代码生成
│   ├── emit.rkt            # ARM64 汇编输出
│   └── util/debug-reg-map.rkt # --debug-reg-map 注释与调试寄存器名
├── encode/                 # 指令编码
├── example/               # 示例代码
├── test/                   # 测试用例
└── ds/                     # 数据结构 (core 薄壳 + 宏单态化 omap 等)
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
| `example/001-basic.d` | 基本算术、立即数、位操作 | `racket cli/as.rkt example/001-basic.d` |
| `example/002-memory.d` | 内存加载/存储寻址模式 | `racket cli/as.rkt example/002-memory.d` |
| `example/003-branch.d` | 条件分支和循环 | `racket cli/as.rkt --no-verify-save-load example/003-branch.d` |
| `example/005-function.d` | 函数调用约定 | `racket cli/as.rkt --no-verify-save-load example/005-function.d` |
| `example/006-virtual-reg.d` | 虚拟寄存器和分配 | `racket cli/as.rkt --no-verify-save-load example/006-virtual-reg.d` |
| `example/007-abi.d` | ABI 声明 | `racket cli/as.rkt --default-abi aapcs64 example/007-abi.d` |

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
