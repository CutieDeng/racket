# design-structure.md — rktasm 的三层结构：模块 = component + util，driver 只在顶层

2026-11-04。来源（用户）：「先修，不能合入有缺陷或不完整的实现，即使实现正确，也需要完成架构设计上的重构（标准化三层设计）」；「三层模型，是指计算层，组件层，驱动层」；「ok, 重构 the util/component/driver restructure (P1–P3)」。规范沿用 pi2（`pi2/design-structure.md`，2026-10-27 定稿）。

## 0. 规范

| 角色 | 放哪 | 是什么 | 可以 require |
|---|---|---|---|
| util（计算层） | `rktasm/<模块>/util/` | 纯：数据 + 函数。可读 Racket 参数、`current-directory` 与函数内局部可变（含写字符串端口）；不许碰文件系统 / 进程 / 网络 / 线程与同步 / 时钟与随机数 / 日志与标准输出，不许模块级可变状态（含被 `set!` 的模块级变量）。可以定义参数（`make-parameter`） | 任何模块的 util；库 |
| component（组件层） | `rktasm/<模块>/component/` | 有状态、有生命周期、碰外界：装载数据文件、缓存、读写文件、计时、诊断输出。实现接口的组件导出构造函数 `make-<名>-implementation`（节配置 → 实现），缓存每个实例一份，数据路径与开关来自节配置（`docs/system-design.md` §2.2） | util；别的组件只经接口（§5） |
| driver（驱动层） | `rktasm/driver/`（只此一处） | 程序入口：命令行汇编器、数据生成器、提取工具；组装层 `driver/wiring.rkt`：默认配置、环境变量、由配置组装系统（`docs/system-design.md` §2.3） | 任何；谁都不许 require driver（结构外的文件只可 require `driver/wiring.rkt`，§5） |

模块目录里除 `util/`、`component/` 外只可有 `data/`（模块的数据文件：生成的表、配置；不放 .rkt）与 `README.md`。`encode/config/`、`encode/config-generated/` 移到 `encode/data/` 下。

入口垫片：`cli/as.rkt` 只转发到 `driver/as.rkt`（`crypto/asm/regen.sh`、`perf-check.sh` 以 `cli/as.rkt` 调用并写进 `.S` 的来历头）。`driver/as.rkt` 只把命令行读成 `as-options` 并以 `run-assembler/cli` 的返回值退出；汇编器本身是模块 `assembler/`（§3），库用法 require `assembler/component/assemble.rkt`（`assemble`、`run-assembler`）。

不在结构内（照常 require 模块的 util / component / driver）：`test/`、`benchmark/`、`research/`、`lib/`（用 rktasm 构建的库）、`example/`、`data/`、`config/`、`docs/`。

机器检查：`test/structure-test.rkt`（§6）。

## 1. 阶段

| 阶段 | 内容 |
|---|---|
| P1 | 普查与本文（§2–§4） |
| P2a | 搬家：按文件自身的纯度，纯文件进 `<模块>/util/`，有副作用的进 `<模块>/component/`，入口进 `driver/`；路径机械改写（模块、测试、基准、`lib/`、`crypto/asm` 的引用，与按相对路径装载的数据文件）；`cli/as.rkt` 留垫片。util → component 的 require（纯文件用到装载数据的组件，§2.2）逐条登记在 structure-test，总数只降 |
| P2b | 混合文件（纯定义与副作用在同一文件）拆成 util + component：按顶层形式判纯度（直接用副作用原语、模块级可变状态、顶层语句，按引用传到不动点），纯的进 `util/<同名>.rkt`，组件 require 它、原 provide 不变；依赖方只用到 util 导出名字的改 require util。入口文件里的纯逻辑同样拆到相应模块的 util |
| P3 | util → component 与组件之间的调用改走接口参数（§5）：`driver/wiring.rkt` 装配；structure-test 断言两者的 require 都为 0、登记表删除 |

状态（2026-11-04）：P2a ✓（92 个文件搬家，登记 util → component 45、跨模块 component → component 16）；P2b ✓（31 个组件拆出 util，登记降到 26、13）；P3 ✓（见 §5.1，util → component 与 component → component（含同一模块内的）都为 0，登记表删除）。

2026-11-08（审查 A9）：P2b 的「入口文件里的纯逻辑」此前未做——`driver/as.rkt`（1526 行）承载整个汇编管线，11 个测试与 `research/deflate-optimization/build-native-library.rkt` 把它当库 require（另一个测试以 `define-runtime-path` 指向它作子进程运行，现改为 `cli/as.rkt`）。拆成模块 `assembler/`（§3）：`util/options.rkt`（不可变设置 `as-options`、默认值、阶段表与阶段控制）、`util/stages.rkt`（各阶段的计算，返回结果与错误，不打印、不退出、不读写文件）、`util/diagnostics.rkt`（错误与警告文本）、`component/assemble.rkt`（读入、按 verbose 打印诊断与 `--dump`、写出汇编 / manifest / C header、`assemble`、`run-assembler`、`run-assembler/cli`；`abi-config-path`、`default-abi-name`、`current-sched-model`、`current-source-comments` 按设置 `parameterize`，不再改全局参数）；`driver/as.rkt` 剩命令行（259 行）。阶段控制不再调 `exit`，返回退出码。`--debug-reg-map` 的格式化与 `codegen/component/emit.rkt` 共用的寄存器名等助手只留一份（`codegen/util/debug-reg-map.rkt`）。为此新增 5 个接口（§5.1）；`semantic/component/public-abi.rkt` 只剩两个写文件函数，移进 `assembler/component/assemble.rkt` 后删除；`resolve-sched-model!`（改全局参数）换成 `load-sched-model`。`driver/gen-instruction-spec.rkt` 的推导（约 1000 行）移到 `syntax/util/extract/instruction-spec.rkt`，driver 剩参数、读 JSON、写 `.rktd`。structure-test 加规则（§6）。

每阶段验证：全模块 `raco make`、structure-test、crypto/asm 44/44 与 example 38/38 输出逐字节同、`regen.sh check`、全套件、MRS 校验扫描与解析 round trip（`docs/mrs-grammar-validator.md` §7–§8）。

## 2. 普查（2026-11-04，P1）

模块目录 109 个文件、37.0k 行（另有 `test/` 52、`lib/` 14、`research/` 7、`benchmark/` 6 个文件不在结构内）。按 pi2 的 util 纯度规则（文本检查：IO / 进程 / 线程 / 时钟 / 标准输出原语；读模块体查模块级可变定义与被 `set!` 的模块级变量；`define-runtime-path` 装载数据；`main` 子模块与 `command-line` 为入口）：

| 类 | 文件 | 说明 |
|---|---|---|
| U 纯 | 47 | 直接进 util |
| C 有副作用 | 36 | 数据装载（spec、alias、sysreg、use-def 模式、branch 模式、调度模型、ABI 配置、x86 表、编码表、MRS 语法）、模块级缓存（ABI、ABI 推断、语法匹配、校验器）、计数器（寄存器组、保存校验）、读写文件（emit、gnu-writer、frontend、public-abi）、调试输出与计时（pipeline、allocator、schedule、解析器警告）；多数是混合文件，P2b 拆 |
| D 入口 | 26 | 命令行（`cli/as`、`parse`、`parse2`、`diagnose`、`syntax/diagnose-repl`、`x86/as`）、数据生成器（`gen-*`、`encode/tool/mrs-converter`、`x86/xed-convert`）、提取工具（`tool/`） |

目录间依赖有环（`semantic` ↔ `pipeline/regalloc`、`grammar` ↔ `syntax` ↔ `parser`）：util 之间允许；组件之间 P3 改接口。

重复文件：`tool/extract/loader.rkt`、`rule-resolver.rkt` 与 `syntax/extract/` 的逐字相同（P2a 只留一份）；`tool/extract/syntax-variant.rkt` 是 `syntax/extract/syntax-variant.rkt` 的旧版（无 `analyze-assembly/marks` 等），提取工具用它，合并会改变它们的产物，留作 `tool` 模块的 util，不合并。

外部引用：`crypto/asm/regen.sh`、`perf-check.sh`（`cli/as.rkt`；2026-11-09 起默认 ABI 配置文件由 `default-config` 按 rktasm 目录定位，与 cwd 无关）；`crypto/asm/gen/gw.rkt`（按路径载入 `parser/gnu-writer.rkt`、`parser/ast.rkt`、`pipeline/sched-model.rkt`）；`crypto/asm/x86/regen-x86.sh`（`x86/as.rkt`）。

### 2.1 依赖的根

纯文件经传递依赖用到组件的 17 个（`semantic/control-flow`、`inline`、`ipa-callconv`、`validate`、`function-clone`、`pipeline/regalloc/*`、`analysis/*`、`syntax/operand-type`、`diagnose`、`main`、`x86/emit`、`regalloc`），根是少数装载数据或带缓存的组件：`semantic/use-def`（use-def 模式表）、`semantic/branch-info`（分支模式表）、`pipeline/regalloc/types`（寄存器组计数器）、`abi-config`（ABI 配置文件与缓存）、`abi-infer`（推断缓存）、`grammar/component/*`（MRS 语法与匹配缓存）、`syntax/spec`、`sysreg`、`variant`、`class`、`validator`（规范表）、`x86/spec`、`x86/parse`（XED 表）。P3 把这些根的对外函数改成接口参数后，依赖它们的纯文件留在 util。

### 2.2 逐文件

| 文件 | 行 | 类 | 标记 |
|---|---|---|---|
| `cli/as.rkt` | 1526 | D | IO: eprintf file-exists? printf call-with-output-file；入口 |
| `cli/diagnose.rkt` | 85 | D | IO: printf；入口 |
| `cli/parse.rkt` | 486 | D | IO: printf file-exists? eprintf exit；入口 |
| `cli/parse2.rkt` | 536 | D | IO: printf file-exists? eprintf exit；入口 |
| `codegen/emit.rkt` | 1656 | C | IO: call-with-output-file |
| `driver/gen-assembly-grammar.rkt` | 50 | D | IO: call-with-input-file call-with-output-file printf；入口 |
| `encode/encode.rkt` | 30 | U |  |
| `encode/gen-config.rkt` | 240 | D | IO: call-with-input-file printf directory-exists? make-directory*；入口 |
| `encode/gen-encoding-fields.rkt` | 247 | D | IO: call-with-input-file printf directory-exists? make-directory*；入口 |
| `encode/loader.rkt` | 172 | C | IO: file->encode call-with-input-file file->encodes |
| `encode/tool/mrs-converter.rkt` | 240 | D | IO: call-with-input-file printf directory-exists? make-directory*；入口 |
| `grammar/component/store.rkt` | 22 | C | IO: call-with-input-file；模块级可变: loaded；装载数据文件 |
| `grammar/component/use-def.rkt` | 44 | C | 模块级可变: by-instruction by-text |
| `grammar/util/bits.rkt` | 122 | U |  |
| `grammar/util/check.rkt` | 494 | U |  |
| `grammar/util/compile.rkt` | 179 | U |  |
| `grammar/util/effects.rkt` | 82 | U |  |
| `grammar/util/grammar.rkt` | 58 | U |  |
| `grammar/util/match.rkt` | 159 | U |  |
| `grammar/util/names.rkt` | 46 | U |  |
| `grammar/util/normalize.rkt` | 135 | U |  |
| `grammar/util/print.rkt` | 163 | U |  |
| `grammar/util/roles.rkt` | 126 | U |  |
| `grammar/util/use-def.rkt` | 87 | U |  |
| `grammar/util/validate.rkt` | 50 | U |  |
| `operand/operand.rkt` | 29 | U |  |
| `parser/ast.rkt` | 278 | U |  |
| `parser/comments.rkt` | 37 | U |  |
| `parser/frontend.rkt` | 472 | C | IO: call-with-input-file current-output-port |
| `parser/gnu-parser.rkt` | 1258 | C | IO: eprintf |
| `parser/gnu-writer.rkt` | 493 | C | IO: call-with-output-file |
| `parser/parser.rkt` | 600 | C | IO: eprintf |
| `parser/test.rkt` | 120 | C | IO: printf |
| `parser/unroll.rkt` | 446 | U |  |
| `pipeline/analysis/dep-chain.rkt` | 102 | U |  |
| `pipeline/analysis/perf-report.rkt` | 144 | U |  |
| `pipeline/pipeline.rkt` | 365 | C | IO: printf eprintf |
| `pipeline/regalloc/abi-config.rkt` | 342 | C | IO: file-exists? file-or-directory-modify-seconds file-size with-input-from-file；模块级可变: *abi-cache* |
| `pipeline/regalloc/abi-infer.rkt` | 720 | C | IO: file-exists? file-or-directory-modify-seconds file-size；模块级可变: *infer-prepared-cache* *fn-local-summary-cache* *infer-prepared-structure-cache* |
| `pipeline/regalloc/abi.rkt` | 447 | C | 模块级可变: *abi-effect-cache* *color-map-cache* |
| `pipeline/regalloc/allocator.rkt` | 812 | C | IO: current-inexact-milliseconds printf |
| `pipeline/regalloc/interference.rkt` | 852 | U |  |
| `pipeline/regalloc/liveness.rkt` | 252 | U |  |
| `pipeline/regalloc/loop-analysis.rkt` | 170 | C | IO: process |
| `pipeline/regalloc/remat-split.rkt` | 196 | U |  |
| `pipeline/regalloc/rewriter.rkt` | 930 | U |  |
| `pipeline/regalloc/save-load.rkt` | 1164 | U |  |
| `pipeline/regalloc/spill-config.rkt` | 143 | U |  |
| `pipeline/regalloc/types.rkt` | 246 | C | 模块级可变: group-counter |
| `pipeline/sched-model.rkt` | 130 | C | IO: file-exists? with-input-from-file；装载数据文件 |
| `pipeline/schedule.rkt` | 695 | C | IO: eprintf；模块级可变: *max-live* |
| `semantic/apply-contexts.rkt` | 338 | U |  |
| `semantic/branch-info.rkt` | 279 | C | IO: file-exists? with-input-from-file printf；模块级可变: *branch-db*；装载数据文件 |
| `semantic/control-flow.rkt` | 1432 | U |  |
| `semantic/function-clone.rkt` | 209 | U |  |
| `semantic/function-identity.rkt` | 84 | U |  |
| `semantic/gen-branch-patterns.rkt` | 143 | D | IO: call-with-output-file printf；入口 |
| `semantic/gen-use-def.rkt` | 240 | D | IO: file-exists? with-input-from-file call-with-output-file printf；入口 |
| `semantic/inline.rkt` | 1021 | U |  |
| `semantic/ipa-callconv.rkt` | 719 | U |  |
| `semantic/public-abi.rkt` | 430 | C | IO: call-with-output-file |
| `semantic/save-verify.rkt` | 271 | C | 模块级可变: save-counter load-counter |
| `semantic/use-def.rkt` | 554 | C | IO: file-exists? with-input-from-file eprintf printf；模块级可变: *use-def-db*；装载数据文件 |
| `semantic/validate.rkt` | 427 | U |  |
| `syntax/alias.rkt` | 350 | C | IO: file-exists? with-input-from-file printf；模块级可变: *alias-map*；装载数据文件 |
| `syntax/bitfield-alias.rkt` | 85 | U |  |
| `syntax/class.rkt` | 144 | C | IO: with-input-from-file |
| `syntax/constraint.rkt` | 378 | U |  |
| `syntax/diagnose-repl.rkt` | 118 | D | IO: printf；入口 |
| `syntax/diagnose.rkt` | 520 | U |  |
| `syntax/extract/loader.rkt` | 33 | C | IO: call-with-input-file |
| `syntax/extract/rule-resolver.rkt` | 108 | U |  |
| `syntax/extract/syntax-variant.rkt` | 530 | C | IO: call-with-output-file printf |
| `syntax/gen-cached.rkt` | 349 | D | IO: with-input-from-file file-exists? call-with-output-file printf；入口 |
| `syntax/gen-instruction-spec.rkt` | 1109 | D | IO: call-with-output-file printf make-directory*；入口 |
| `syntax/gen-sysreg-table.rkt` | 134 | D | IO: call-with-input-file call-with-output-file printf；入口 |
| `syntax/gen-variant-indexes.rkt` | 466 | D | IO: with-input-from-file file-exists? call-with-output-file printf；入口 |
| `syntax/lookup.rkt` | 287 | C | IO: with-input-from-file |
| `syntax/main.rkt` | 91 | U |  |
| `syntax/memory-operand.rkt` | 128 | U |  |
| `syntax/memory-spec.rkt` | 336 | U |  |
| `syntax/mov-alias.rkt` | 38 | U |  |
| `syntax/operand-check.rkt` | 249 | U |  |
| `syntax/operand-type.rkt` | 514 | U |  |
| `syntax/spec-entry.rkt` | 53 | U |  |
| `syntax/spec.rkt` | 395 | C | IO: file-exists? with-input-from-file；模块级可变: *spec-db* *mnemonic-index* *layer1-index*；装载数据文件 |
| `syntax/sysreg.rkt` | 55 | C | IO: file-exists? with-input-from-file；装载数据文件 |
| `syntax/validator.rkt` | 1292 | C | IO: file-exists? with-input-from-file eprintf；模块级可变: alias-transform-index pred-qualifier-cache；装载数据文件 |
| `syntax/variant.rkt` | 191 | C | IO: with-input-from-file；装载数据文件 |
| `tool/extract/alias-extractor.rkt` | 216 | D | IO: with-input-from-file printf call-with-output-file；入口 |
| `tool/extract/cache-rebuilder.rkt` | 363 | D | IO: with-input-from-file file-exists? call-with-output-file printf；入口 |
| `tool/extract/constraint-extractor.rkt` | 366 | D | IO: call-with-output-file printf；入口 |
| `tool/extract/instruction-spec-extractor.rkt` | 189 | D | IO: call-with-output-file printf make-directory*；入口 |
| `tool/extract/integrated-table.rkt` | 335 | D | IO: call-with-output-file printf；入口 |
| `tool/extract/loader.rkt` | 33 | C | IO: call-with-input-file |
| `tool/extract/optional-extractor.rkt` | 248 | D | IO: with-input-from-file printf call-with-output-file；入口 |
| `tool/extract/rule-resolver.rkt` | 108 | U |  |
| `tool/extract/signature-extractor.rkt` | 97 | D | IO: call-with-output-file printf；入口 |
| `tool/extract/syntax-variant.rkt` | 483 | C | IO: call-with-output-file printf |
| `tool/extract/use-def-extractor.rkt` | 215 | D | IO: file-exists? with-input-from-file call-with-output-file printf；入口 |
| `tool/tool-extract-syntax.rkt` | 116 | D | IO: printf；入口 |
| `x86/as.rkt` | 114 | D | IO: eprintf printf exit current-output-port；模块级可变: errors；入口 |
| `x86/emit.rkt` | 128 | U |  |
| `x86/macro.rkt` | 82 | U |  |
| `x86/parse.rkt` | 183 | C | IO: call-with-input-file |
| `x86/regalloc.rkt` | 541 | U |  |
| `x86/spec.rkt` | 223 | C | IO: call-with-input-file；模块级可变: the-table；装载数据文件 |
| `x86/tests/alloc-tests.rkt` | 337 | C | IO: eprintf exit；模块级可变: failures |
| `x86/xed-convert.rkt` | 73 | D | IO: in-directory file->lines with-output-to-file printf；模块级可变: table；入口 |


## 3. 模块分组

现有目录即模块（不改名），子目录保留在 util / component 之下（`pipeline/util/regalloc/liveness.rkt`）：

| 模块 | 内容 |
|---|---|
| parser | AST、S 表达式与 GNU 语法解析、`.for` 展开、注释侧表、GNU 写回、frontend |
| grammar | MRS 汇编语法（已分好） |
| syntax | 旧校验器：指令规范表、别名、类、变体、操作数类型、约束、内存操作数、诊断、系统寄存器；`extract/` 模板构造 |
| semantic | 控制流、内联、调用约定、use-def、公开 ABI、语义校验、上下文、分支信息、保存校验、函数克隆 |
| pipeline | 编排、调度与调度模型、寄存器分配（`regalloc/`）、分析报告（`analysis/`） |
| codegen | 输出 |
| encode | 编码表与装载 |
| operand | 操作数结构 |
| x86 | x86-64 后端（表、解析、分配、输出、宏） |
| assembler | 汇编器（2026-11-08 从 `driver/as.rkt` 拆出）：设置 `as-options`、阶段计算、诊断文本（util）；读入、打印、写出、`assemble`（component） |
| tool | 提取工具的共用部分（旧版 `syntax-variant`） |
| system | 只有 util（2026-11-08，`docs/system-design.md`）：`define-interface`、系统（`current-system`、`call-with-system`、`system-replace`）、`system-config` |
| driver | 全部入口：`as`（命令行 → 系统配置与 `as-options` → 在组装的系统里运行 `assembler/`）、组装层 `wiring`、`parse`、`parse2`、`diagnose`、`diagnose-repl`、`x86-as`；生成器 `gen-*`、`mrs-converter`、`xed-convert`；提取工具 |

`cli/` 只剩垫片 `as.rkt`；`x86/tests/` 并入 `test/x86/`；`parser/test.rkt`（打印式冒烟）并入 `test/`。

## 4. 验证基线（P1 时）

`7e1f610ea2` 之后的 `38be4177e1`：crypto/asm 44/44（Apple、ELF）、example 38/38；regen.sh check 两处既有 DRIFT（keccak、p256）；全套件 783 测 1 错（既有 gnu-writer 语料）。

## 5. 接口（P3；2026-11-08 起为 `docs/system-design.md` 的系统）

被别的组件调用的组件 T（util 为 U）：U 里 `(define-interface <名> 字段 …)`（`system/util/interface.rkt`）生成 `<名>-impl` 结构与与字段同名的转发函数；转发函数每次调用从当前系统取实现，`(system-ref (current-system) '<名>)`，没有时报错，指出接口名与「系统未装配」。T 导出构造函数 `make-<名>-implementation`（节配置 → 实现；没有配置的组件不带参数），缓存每个实例一份。调用方组件 require U。`driver/wiring.rkt` 是组装层：`default-config`、`config-from-environment`、`make-system`；被 require 时把 `(make-system default-config)` 设为 `current-system` 的值（进程的默认系统，不读环境变量；`docs/system-design.md` §6），任何作用域可以用 `call-with-system` 换成别的系统（`test/system-test.rkt` 在同一进程里用两个调度模型）。用到组件的测试、基准与脚本 require wiring。

2026-11-04 至 11-08 的做法（每个接口一个手写的结构、一个 `current-<名>-impl` 参数、一个查找函数、每字段一个转发函数，wiring 把单例 `<名>-implementation` 装进 21 个参数）已被取代；手写的 215 行接口样板删除。

### 5.1 落地（P3）

接口之前先消掉不必要的依赖：`pipeline/component/regalloc/loop-analysis.rkt` 被判有副作用是因为命名 let 叫 `process`（与进程原语同名），改名后整个文件进 util；`regalloc/types.rkt` 的 `define-omap reg-om` 拆分工具不认，手工移到 util（组件只剩带模块级计数器的 `make-reg-group`）；不用组件自己名字的 require 改到 util（24 处）；`codegen/component/emit.rkt` 与 `perf-report` 不再经 `pipeline.rkt` 的再导出取名字。`syntax/component/main.rkt` 只再导出，改后只 require util，移到 `syntax/util/main.rkt`。

21 个接口（`define-interface` 声明；字段 = 调用方用到的组件自己的名字；节配置见 `system/util/config.rkt`，默认值在 `driver/wiring.rkt`）。2026-11-08（A9）加了 5 个供 `assembler/` 的阶段计算调用：`codegen-emit`、`pipeline-pipeline`（`check-no-undefined-gpr-virtuals` 是纯的，移到 `pipeline/util/pipeline.rkt`）、`pipeline-abi-infer`、`pipeline-schedule`、`semantic-save-verify`。2026-11-08（system）`pipeline-abi-config` 加 `reload-abi-config`、`pipeline-abi-infer` 加 `clear-abi-infer-cache!`、`x86-spec` 加 `spec-forms`（测试、基准与 `driver/x86-as.rkt` 用，原来直接取组件的模块级函数）。

合入 fix/rktasm-logical-imm（2026-11-13）后的变化（接口数仍为 21）：
- 去掉 `codegen-emit`：`emit-function/result` 是纯的，按 §6「组件不留纯定义」定义在 `codegen/util/emit.rkt`，接口没有字段了。
- 加 `grammar-reference`（评审 2 V-11：两个参考汇编器都不认识的指令写成 `.inst`），节配置是判定表与编码布局两个文件。
- 纯的字段去掉，定义直接放在接口 util 里：`pipeline-allocator` 的 `format-alloc-result`、`format-multi-alloc-result`、`merge-alloc-results`，`pipeline-schedule` 的 `compute-pure-callees`。`grammar-use-def` 的 `instruction-sequences/cached` 换成 `instruction-encoding/cached` 与 `register-constraints/cached`（序列、编号与 `'distinct` 约束，分配器用）；`syntax-validator` 的 `validate-instruction/mrs` 换成 `validate-instruction/text`（GNU 输入按源行写法校验，`docs/mrs-grammar-validator.md` §1）。
- `x86-spec` 只由 `driver/wiring-x86.rkt` 组装进 x86 入口的系统，`driver/wiring.rkt` 的系统与 `system-config` 不含它（评审 1 R4-2，`docs/system-design.md` §7）。

| 接口 | 声明（util） | 字段 | 节配置 |
|---|---|---|---|
| `grammar-reference` | `grammar/util/reference.rkt` | `reference-inst-word`、`reference-candidate-mnemonic?` | 判定表、编码布局文件 |
| `grammar-store` | `grammar/util/store.rkt` | `current-grammar` | 语法表文件 |
| `grammar-use-def` | `grammar/util/use-def.rkt` | `instruction-effects/cached`、`instruction-roles/cached`、`instruction-encoding/cached`、`register-constraints/cached` | — |
| `parser-frontend` | `parser/util/frontend.rkt` | `parse-file`、`parse-string` | — |
| `parser-gnu-parser` | `parser/util/gnu-parser.rkt` | `parse-gnu-line/state` | — |
| `parser-parser` | `parser/util/parser.rkt` | `parse-directive/stx` | — |
| `pipeline-pipeline` | `pipeline/util/pipeline.rkt` | `run-pipeline-with-abi-info` | remat 拆分、语义检查项 |
| `pipeline-abi-config` | `pipeline/util/regalloc/abi-config.rkt` | `get-abi-by-name`、`load-abi-config`、`reload-abi-config`、`abi-config-file` | 默认 ABI 配置文件 |
| `pipeline-abi-infer` | `pipeline/util/regalloc/abi-infer.rkt` | `infer-all-abis`、`clear-abi-infer-cache!` | — |
| `pipeline-abi` | `pipeline/util/regalloc/abi.rkt` | `abi->effect`、`abi-color->reg`、`abi-reg->color`、`abi<=?` | — |
| `pipeline-allocator` | `pipeline/util/regalloc/allocator.rkt` | `allocate-all-registers`、`allocate-registers` | 计时输出、clobber 并集、偏置着色、临界度权重 |
| `pipeline-types` | `pipeline/util/regalloc/types.rkt` | `make-reg-group` | — |
| `pipeline-schedule` | `pipeline/util/schedule.rkt` | `schedule-function`、`compute-criticality-map` | 调度模型与 9 个开关 |
| `semantic-branch-info` | `semantic/util/branch-info.rkt` | `branch-instruction?`、`call-instruction?`、`conditional-branch?`、`extract-branch-target`、`return-instruction?`、`unconditional-branch?` | 模式表文件 |
| `semantic-save-verify` | `semantic/util/save-verify.rkt` | `verify-save-load` | — |
| `semantic-use-def` | `semantic/util/use-def.rkt` | `extract-use-def` | 角色来源、模式表文件 |
| `syntax-loader` | `syntax/util/extract/loader.rkt` | `read-instructions-json` | — |
| `syntax-spec` | `syntax/util/spec.rkt` | `clear-all-caches!`、`get-constraint-db`、`get-integrated-table`、`get-layer1-index`、`get-layer2-index`、`get-mnemonic-index`、`get-operand-table-db`、`get-spec-db`、`layer2->layer1/cached`、`lookup-by-mnemonic`、`lookup-encodings`、`lookup-layer1-classes`、`lookup-layer2-sigs`、`preload-all!`、`template->layer2/cached` | 数据目录 |
| `syntax-sysreg` | `syntax/util/sysreg.rkt` | `sysreg->structural`、`sysreg-name?` | 表文件 |
| `syntax-validator` | `syntax/util/validator.rkt` | `mrs-accepts-line?`、`validate-instruction`、`validate-instruction/text` | 校验模式、2 个数据文件 |
| `x86-spec` | `x86/util/spec.rkt` | `match-form`、`spec-forms` | 数据目录（`driver/wiring-x86.rkt` 的系统） |

转发函数按字段声明的形状生成（`system/util/interface.rkt`）：`(f a …)` 直接调用；`(f a … . rest)` 用 `apply`；`(f a … [o] … #:k …)` 与实现同签名，`a` 必选、`[o]` 可选位置参数、`#:k` 可选关键字，没给的可选参数不传、缺省值只在实现里，传了没声明的关键字在调用处报错（评审 1 R4-6）。v9.3-dev 线的 `(f #:kw)` 用 `make-keyword-procedure` + `keyword-apply` 收任意关键字，传错到实现里才报，合并时去掉，旧写法报语法错误。不实现接口的组件（`pipeline/component/sched-model.rkt`、`syntax/component/variant.rkt`、`syntax/component/alias.rkt`）由调用方给数据位置（wiring 导出 `sched-model-dir`、`syntax-data-dir`）。`driver/wiring.rkt` 由 driver 的入口、测试、基准、`lib/`、`research/` 里用到模块的文件 require，`crypto/asm/gen/gw.rkt` 以 `dynamic-require` 载入；x86 入口与 x86 的测试 require `driver/wiring-x86.rkt`。

代价（已测）：P3 时 `bn_fips32.asm` 汇编 3 次交替，旧中位 1.46 s、新中位 1.51 s（+3%，转发经参数取实现）；系统化之后的数字见 `docs/system-design.md` §5。

## 6. structure-test

`test/structure-test.rkt`：根目录只有模块、`driver/`、`cli/`（只有垫片）与结构外的目录；模块目录只有 `util/`、`component/`、`data/`（无 .rkt）、`README.md`；util 纯（按完全展开后的代码判定，见下）；组件只留不纯的定义（纯的顶层定义属于 util，接口实现的构造函数 `make-*-implementation` 除外）；util 不 require 组件；组件之间不 require（同一模块内的也算）；每个 `define-interface` 都由 `driver/wiring.rkt` 组装进系统（`x86-spec` 由 `driver/wiring-x86.rkt`，它只 require `x86/` 与 `system/`）；没有模块 require driver（垫片除外，垫片只有 require / provide / module+）；`driver/`、`cli/` 以外的任何文件（`test/`、`research/`、`lib/`、`benchmark/` 也算）只可 require `driver/wiring.rkt`（x86 的为 `driver/wiring-x86.rkt`），不可 require 别的 driver 文件（2026-11-08，A9）。`docs/system-design.md` §3 的四条（2026-11-08，system）：util 与组件不读环境变量；组件不用 `define-runtime-path`；接口只用 `define-interface` 声明（模块文件里没有手写的 `<名>-impl` 结构或接口参数），`current-system` 只由 `driver/wiring.rkt` 设（`system/util/system.rkt` 的 `call-with-system` 除外）；至少一个测试用 `make-system` 组装两个系统并经 `call-with-system` 运行（`test/system-test.rkt`）。

纯度按完全展开后的代码判定（`test/purity-analysis.rkt`，评审 2 S-3/S-5，2026-11-11）：按绑定（源模块 + 名义名字）认原语，宏与改名都看得见。不纯 = 文件系统、进程、网络、线程与同步、时钟与随机、环境变量写、日志、eval/dynamic-require/load、exit、标准错误；不带端口读写标准输入输出（`with-output-to-string` 的 thunk 里与 `parameterize current-output-port` 之内的不算）；`define-runtime-path`；给模块级变量 `set!`；值定义求值时构造可变数据（含经尾位置返回它的本模块函数，宏提升的常量表不算）；模块级表达式；子模块同样查。组件里一个定义不纯 = 直接有上述之一、被 `set!` 的变量、或引用这些的（不动点）。原先的文本检查对评审列的 33 种违规写法只报出 12 种；组件里原有 90 个纯定义（14 个文件；评审 3 S-11 在父树上复跑本检查，提交说明的 96 是从组件删掉的定义数，另 6 个本检查不判纯：emit-to-port、gnu-program->string、parse-gnu-port、parse-port、parse-sexpr-port、parse-string，与纯定义一起移出），评审 2 S-5 按 P2b 移进 util（同名 util 会成环的 frontend 放 `parser/util/frontend-core.rkt`；经接口导出的纯函数直接定义在接口 util 里，去掉接口字段，`parse-string` 的实现为 `parse-string/impl`）。

评审 3 后补（S-3、S-4、S-5，2026-11-12）：纯度分析另认闭包里 `set!` 的、求值一次的 `let` 变量（`(let ([n 0]) (lambda () (set! n …)))`）；宏引入的定义只放过 `make-struct-type`（带关键字参数的 `define` 提升出的结构类型），原先一律不查可变构造（注释说的 "case 的 lifted 常量表" 实际不存在，`case` 用带引号的不可变表），记忆化宏的 `(make-hash)` 漏报；尾位置经 `let`/内部 `define` 绑定的变量按其右侧；带实参调用参数是赋值（本模块的 `make-parameter` 与 racket 的参数，组件里被赋值的参数是状态）；关键字过程省略的可选端口（展开成 `unsafe-undefined`）按没给端口；`write-byte`、`read-byte`、`port->string`、`flush-output`、`file-or-directory-type`、`resolve-path`、`open-input-output-file`、`call-with-atomic-output-file`、`get-preference`、custodian、future、FFI（按来源模块 `ffi/unsafe`）、`current-print`、`error-display-handler`、`current-thread`；`vector-map`、`vector-append`、`build-string`、`string`、`make-flvector` 一类构造；`delay` 的 thunk 按值定义查；`parameterize` 把 `current-output-port` 设成 `(current-output-port)` 不算换了端口；编译期代码（`begin-for-syntax`、宏体）按 phase 1 查。误报改正：只作 `with-output-to-string` thunk 的本模块函数不算写标准输出；`(apply display (list 1 out))` 按展开后的实参数。评审员的探测 36 条应报（原先漏 32）、6 条应放行（原先误报 2）、组件检查 4 条都进了自测。种类表检查另认键名不含 kind 而列了只能是寄存器种类的名字（x w v pn）、只列一个种类、`cond` 里 `memq`/`eq?` 的写法与没有 else 的 `case`（x86/ 不查）；查出的两处补了报错的 else（`syntax/util/validator.rkt`、`sve-spill.rkt`）。接口参数按读出的形式认（换行写的也查），绝对路径的 require 单独报违规（原先 `build-path` 抛错，两个检查以 ERROR 结束）。

评审 1 后补（R4-1、R4-3）：模块里不许有 `module+ test`（测试要装配组件，而模块不能 require `driver/wiring.rkt`，原有 6 个跑不起来，改写成 test/ 下的断言）；util 的模块体逐个顶层形式读：只许声明与定义，值定义（求值一次）的右侧在 lambda 体之外不许有可变构造（`make-hash`、`vector`、`box`、`mcons`、字符串/字节端口……，含包在 `let` 与 `make-parameter` 初值里的），任何位置不许不带端口写标准输出，不许 `dynamic-require`；组件不许 `dynamic-require` 别的组件。检查本身有用例（R4-3 列的六种写法都要报出）。

## 7. 单一来源的残留（评审 3 S-7，2026-11-12）

| 事实 | 原先 | 现在 |
|---|---|---|
| 调试名与字节数 | `emit.rkt` 按类 × 宽度另写两张表（reg-id 宽度恒为类的规范宽度，8/16/32 位分支走不到；FPR 名写 q，与 `format-reg-id` 的 v 两套） | 名字取 `types.rkt` 的 `format-reg-id`，字节数按规范宽度 |
| 是 GPR 种类 | `(memq k '(x w))` 8 处，`managed-reg-kinds.rkt` 另一份 | `parser/util/ast.rkt` 的 `gpr-kind?`（由 `register-kind-file` 推出），managed-reg-kinds 转出同一绑定 |
| 建帧点 | 三处三种定义 | 评审 3 R-5/R-4 已合到 `frame-pointer.rkt`、`save-points.rkt` |
| 合成名 | `"__asmp_"` 字面量 6 处，干涉另有正则；分配器的 `$sv`/`$td`/`$fs`/`$rs` 副本不算内部寄存器，`-g` 输出名为 `x.t$sv` 的 DWARF 变量 | `ast.rkt` 的 `synthetic-prefix`、`synthetic-name`、`derived-reg-name`、`derived-reg-name?`；调试信息与分配映射不列派生副本 |
| 分支助记符 | `use-def.rkt` 的正则与 `branch-patterns.rktd` 各一份，正则多出 `brb`（不是分支） | 正则去掉 `brb`、加 `drps`；`use-def-test.rkt` 逐项核对与分支表一致 |
| 溢出用的固定寄存器 | `'(16 17)` 8 处，v16–v31 两处，FPR 临时池缺省值一处 | `pipeline/util/regalloc/spill-registers.rkt` |
