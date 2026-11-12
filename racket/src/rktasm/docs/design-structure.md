# design-structure.md — rktasm 的三层结构：模块 = component + util，driver 只在顶层

2026-11-04。来源（用户）：「先修，不能合入有缺陷或不完整的实现，即使实现正确，也需要完成架构设计上的重构（标准化三层设计）」；「三层模型，是指计算层，组件层，驱动层」；「ok, 重构 the util/component/driver restructure (P1–P3)」。规范沿用 pi2（`pi2/design-structure.md`，2026-10-27 定稿）。

## 0. 规范

| 角色 | 放哪 | 是什么 | 可以 require |
|---|---|---|---|
| util（计算层） | `rktasm/<模块>/util/` | 纯：数据 + 函数。可读 Racket 参数、`current-directory`、`getenv` 与函数内局部可变（含写字符串端口）；不许碰文件系统 / 进程 / 网络 / 线程与同步 / 时钟与随机数 / 日志与标准输出，不许模块级可变状态（含被 `set!` 的模块级变量）。可以定义参数（`make-parameter`） | 任何模块的 util；库 |
| component（组件层） | `rktasm/<模块>/component/` | 有状态、有生命周期、碰外界：装载数据文件、缓存、读写文件、计时、诊断输出 | util；别的组件只经接口参数（§5） |
| driver（驱动层） | `rktasm/driver/`（只此一处） | 程序入口：命令行汇编器、数据生成器、提取工具；把组件拼起来、装上接口实现（`driver/wiring.rkt`） | 任何；谁都不许 require driver |

模块目录里除 `util/`、`component/` 外只可有 `data/`（模块的数据文件：生成的表、配置；不放 .rkt）与 `README.md`。`encode/config/`、`encode/config-generated/` 移到 `encode/data/` 下。

入口垫片：`cli/as.rkt` 只转发到 `driver/as.rkt`（`crypto/asm/regen.sh`、`perf-check.sh` 以 `cli/as.rkt` 调用并写进 `.S` 的来历头）。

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

外部引用：`crypto/asm/regen.sh`、`perf-check.sh`（`cli/as.rkt`，cwd = rktasm，`config/abi.rktd` 相对路径）；`crypto/asm/gen/gw.rkt`（按路径载入 `parser/gnu-writer.rkt`、`parser/ast.rkt`、`pipeline/sched-model.rkt`）；`crypto/asm/x86/regen-x86.sh`（`x86/as.rkt`）。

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
| tool | 提取工具的共用部分（旧版 `syntax-variant`） |
| driver | 全部入口：`as`、`parse`、`parse2`、`diagnose`、`diagnose-repl`、`x86-as`；生成器 `gen-*`、`mrs-converter`、`xed-convert`；提取工具 |

`cli/` 只剩垫片 `as.rkt`；`x86/tests/` 并入 `test/x86/`；`parser/test.rkt`（打印式冒烟）并入 `test/`。

## 4. 验证基线（P1 时）

`7e1f610ea2` 之后的 `38be4177e1`：crypto/asm 44/44（Apple、ELF）、example 38/38；regen.sh check 两处既有 DRIFT（keccak、p256）；全套件 783 测 1 错（既有 gnu-writer 语料）。

## 5. 接口参数（P3）

同 pi2 §6：被别的组件调用的组件 T（util 为 U）——U 里 `(struct <名>-impl (f …))`、`current-<名>-impl` 参数（初值 #f）、与原名同名的转发函数（关键字参数照传，没装实现时报错「no implementation installed … (require driver/wiring.rkt)」）；T 定义并导出 `<名>-implementation`；调用方组件 require U；`driver/wiring.rkt` 实例化时装上。用到组件的测试 require wiring。

### 5.1 落地（P3）

接口之前先消掉不必要的依赖：`pipeline/component/regalloc/loop-analysis.rkt` 被判有副作用是因为命名 let 叫 `process`（与进程原语同名），改名后整个文件进 util；`regalloc/types.rkt` 的 `define-omap reg-om` 拆分工具不认，手工移到 util（组件只剩带模块级计数器的 `make-reg-group`）；不用组件自己名字的 require 改到 util（24 处）；`codegen/component/emit.rkt` 与 `perf-report` 不再经 `pipeline.rkt` 的再导出取名字。`syntax/component/main.rkt` 只再导出，改后只 require util，移到 `syntax/util/main.rkt`。

16 个接口（字段 = 调用方用到的组件自己的名字；被 `all-from-out` 再导出的取组件全部自己的导出）：

| 组件 | 接口字段 |
|---|---|
| `grammar/component/store.rkt` | `current-grammar` |
| `grammar/component/use-def.rkt` | `instruction-roles/cached`、`instruction-effects/cached`、`instruction-encoding/cached`、`register-constraints/cached` |
| `parser/component/frontend.rkt` | `parse-file`、`parse-string` |
| `parser/component/gnu-parser.rkt` | `parse-gnu-line/state` |
| `parser/component/parser.rkt` | `parse-directive/stx` |
| `pipeline/component/regalloc/abi-config.rkt` | `get-abi-by-name`、`load-abi-config` |
| `pipeline/component/regalloc/abi.rkt` | `abi->effect`、`abi-color->reg`、`abi-reg->color`、`abi<=?` |
| `pipeline/component/regalloc/allocator.rkt` | `allocate-registers`、`allocate-all-registers`、`merge-alloc-results`、`format-alloc-result`、`format-multi-alloc-result` |
| `pipeline/component/regalloc/types.rkt` | `make-reg-group` |
| `semantic/component/branch-info.rkt` | `branch-instruction?` 等 6 个 |
| `semantic/component/use-def.rkt` | `extract-use-def` |
| `syntax/component/extract/loader.rkt` | `read-instructions-json` |
| `syntax/component/spec.rkt` | 规范表的取用与缓存 15 个 |
| `syntax/component/sysreg.rkt` | `sysreg-name?`、`sysreg->structural` |
| `syntax/component/validator.rkt` | `validate-instruction`、`validate-instruction/text`、`mrs-accepts-line?` |
| `x86/component/spec.rkt` | `match-form` |

转发函数：定长参数的直接调用（不经 `apply`），可变参数的 `apply`，带关键字的与实现同签名、没给的关键字不传（缺省值只在实现里；没给的标为 `absent`，由 `parser/util/keyword-forward.rkt` 的 `apply-present-keywords` 只传给出的，评审 2 S-14 前三处各写一份；评审 1 R4-6 前是 `make-keyword-procedure` + `keyword-apply`，收任意参数）；没装实现时报错 `no implementation installed for <组件> (require driver/wiring.rkt)`。`driver/wiring.rkt` 由 driver 的入口、测试、基准、`lib/`、`research/` 里用到模块的文件 require（2026-11-11 数为 90 个：driver 17、test 65、benchmark 4、lib 2、research 2；原写 77，评审 2 S-10 实测 85），`crypto/asm/gen/gw.rkt` 以 `dynamic-require` 载入。x86 模块的接口由 `driver/wiring-x86.rkt` 装，`driver/x86-as.rkt` 与 x86 的测试只 require 它（评审 1 R4-2：原先 x86 入口经同一个装配装载全部 AArch64 组件与系统寄存器表，67 个模块；拆开后 10 个，`x86-as --help` 0.09→0.05 s）。系统寄存器表改为第一次查时才读。

代价（已测）：`bn_fips32.asm` 汇编 3 次交替，旧中位 1.46 s、新中位 1.51 s（+3%，转发经参数取实现）；输出逐字节同。

## 6. structure-test

`test/structure-test.rkt`：根目录只有模块、`driver/`、`cli/`（只有垫片）与结构外的目录；模块目录只有 `util/`、`component/`、`data/`（无 .rkt）、`README.md`；util 纯；组件只留不纯的定义（纯的顶层定义属于 util，接口的实现实例 `*-implementation` 除外）；util 不 require 组件；组件之间不 require（同一模块内的也算）；每个接口参数都由 `driver/wiring.rkt` 或 `driver/wiring-x86.rkt` 装上（前者不装 x86 组件，后者只装 x86 组件）；没有模块 require driver（垫片除外，垫片只有 require / provide / module+）。每项检查收集全部违规后一次比对。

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
