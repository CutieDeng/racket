# system-design-params.md — util 与组件里的参数、环境变量的归类

2026-11-08，`docs/system-design.md` §2.4 的附表。基线 v9.3-dev `9a48587076`：util 与组件里 35 个 `make-parameter`（接口参数 21 个另计，已由 `define-interface` 取代）、18 处 `getenv`。

## 1. 类

| 类 | 含义 | 去向 |
|---|---|---|
| C | 组件行为（组件读哪份数据、怎么做） | `system-config` 的节（`system/util/config.rkt`），默认值在 `driver/wiring.rkt` 的 `default-config` |
| R | 一次汇编的选项 | `as-options`（`assembler/util/options.rkt`）；参数保留为管线内的传递，只由 `assembler/component/assemble.rkt` 按选项设置 |
| P | 管线内部传数据或保存一次输出的状态 | 保留；设置者见表 |
| K | 除定义外没有任何地方设置（或读取）的开关 | 删除，行为取原默认值 |
| H | 同 K，但值是报告函数 | 改成普通函数 |

## 2. 参数（35）

| 参数 | 文件（基线） | 类 | 现在 |
|---|---|---|---|
| `current-validator` | `syntax/util/validator.rkt` | C | `syntax-validator-config-mode`（`RKTASM_VALIDATOR`）；参数删除 |
| `current-use-def` | `semantic/util/use-def.rkt` | C | `semantic-use-def-config-mode`（`RKTASM_USEDEF`）；参数删除 |
| `current-sched-model` | `pipeline/util/sched-model.rkt` | C | `pipeline-schedule-config-model`（`--sched-model`、`ASMP_SCHED_MODEL`）；`as-options` 的 `sched-model` 字段删除。参数保留为调度组件内的传递：只由调度组件在 `schedule-function`、`compute-criticality-map` 里按节设置；初值 apple-m（`crypto/asm/gen/gw.rkt` 读它做静态成本估算） |
| `*trace-allocator*` | `pipeline/util/regalloc/allocator.rkt` | C | `pipeline-allocator-config-trace?`；参数删除 |
| `*check-virtual-name-format*` | `semantic/util/validate.rkt` | C | `pipeline-pipeline-config-semantic-checks` 含 `virtual-name-format`（`validate-function` 的参数）；参数删除 |
| `*check-cross-class-naming*` | `semantic/util/validate.rkt` | C | 同上，`cross-class-naming` |
| `*check-memory-base-width*` | `semantic/util/validate.rkt` | C | 同上，`memory-base-width` |
| `*check-abi-declaration*` | `semantic/util/validate.rkt` | C | 同上，`abi-declaration`（默认不含） |
| `abi-config-path` | `pipeline/util/regalloc/abi-config.rkt` | C + R | 默认文件：`pipeline-abi-config-config-file`（`default-config` 给 `config/abi.rktd` 的绝对路径，2026-11-09）；一次汇编另给：`as-options-abi-config`（`--abi-config`、`assemble #:abi-config`）。参数保留，`run-assembler` 按选项设置，初值 `#f` = 用系统的默认文件（接口函数 `abi-config-file` 给出现在用的文件） |
| `default-abi-name` | `pipeline/util/regalloc/abi-config.rkt` | R | `as-options-default-abi`（`--default-abi`、`assemble #:default-abi`）；参数保留，同上 |
| `current-source-comments` | `parser/util/comments.rkt` | R | `as-options-keep-comments?`；参数保留（解析时填、输出时读的侧表），`run-assembler` 设置 |
| `current-emit-config` | `codegen/util/emit.rkt` | P | 保留；`assembler/util/stages.rkt` 按 `as-options` 设置，`codegen/component/emit.rkt` 内部局部改 |
| `*criticality-map*` | `pipeline/util/regalloc/allocator.rkt` | P | 保留；`assembler/util/stages.rkt` 每个函数设置 |
| `*spill-cost-map*` | `pipeline/util/regalloc/allocator.rkt` | P | 保留；`pipeline/component/pipeline.rkt` 每个函数设置 |
| `*clobber-union-map*` | `pipeline/util/regalloc/allocator.rkt` | P | 保留；同上 |
| `current-generated-loc` | `pipeline/util/regalloc/save-load.rkt` | P | 保留；本文件内部 |
| `current-debug-file-state` | `codegen/util/emit.rkt` | P | 保留；输出内部的状态 |
| `current-cfi-state` | `codegen/util/emit.rkt` | P | 保留；`codegen/component/emit.rkt` 每个函数设置 |
| `current-function-name` | `codegen/util/emit.rkt` | P | 保留；同上 |
| `current-function-labels` | `codegen/util/emit.rkt` | P | 保留；同上 |
| `current-function-label-aliases` | `codegen/util/emit.rkt` | P | 保留；同上 |
| `merged-labels` | `codegen/util/emit.rkt` | P | 保留；同上 |
| `local-label-ids` | `codegen/util/emit.rkt` | P | 保留；同上 |
| `current-vec-pool` | `x86/util/regalloc.rkt` | P | 保留；x86 分配每个函数设置 |
| `current-fn` | `x86/util/emit.rkt` | P | 保留；x86 输出内部 |
| `current-spill-base` | `x86/util/emit.rkt` | P | 保留；x86 输出内部 |
| `*enable-scheduler*` | `pipeline/util/schedule.rkt` | K | 删除；调度与否只由 `as-options` 的 `scheduler-all?` / `scheduler-only` 决定 |
| `save-load-verify-level` | `pipeline/util/regalloc/spill-config.rkt` | K | 删除（只有定义与导出，没有读者） |
| `match-limit` | `grammar/util/match.rkt` | K | 常量 16 |
| `mnemonic-case-sensitive?` | `parser/util/parser.rkt` | K | 删除；助记符不区分大小写 |
| `enforce-32b?` | `encode/util/loader.rkt` | K | 删除；总是检查指令 32 位 |
| `enforce-unique-encode-name?` | `encode/util/loader.rkt` | K | 删除；总是检查编码名唯一 |
| `validation-ok?` | `syntax/util/alias.rkt` | K | 删除，连同只有它用的 `try-alias-validation`（没有调用者；它以一个参数调用这个参数对象，实际是给参数赋值） |
| `current-validation-disagreement` | `syntax/component/validator.rkt` | H | 普通函数 `report-validation-disagreement` |
| `current-use-def-disagreement` | `semantic/component/use-def.rkt` | H | 普通函数 `report-use-def-disagreement` |
| `current-synthetic-scope` | `parser/util/local-refs.rkt` | P | 合并 fix/rktasm-logical-imm 时加（下同）。保留；`assembler/component/assemble.rkt` 按输入文件设置（第 2 个起为 `_s<i>`），合成标号名带上它，多文件输入的合成名不重名（评审 3 F-9） |
| `current-data-label-owners` | `codegen/util/emit.rkt` | P | 保留；`assembler/util/stages.rkt` 与本文件输出模块级数据时设置：数据里引用的函数局部标号 → 所在函数（评审 3 F-10） |
| `current-data-label-names` | `semantic/util/control-flow.rkt` | P | 保留；本文件建控制流图时设置（数据指示引用的标号名） |
| `fp-constant-immediates?` | `parser/util/gnu-parser.rkt` | P | 保留；本文件读 FMOV/FDUP/FCPY 的操作数时设置（整数按十进制读，`mrs-grammar-validator.md` §36） |
| `current-slot-base` | `pipeline/util/regalloc/save-load.rkt` | P | 保留；本文件展开 save!/load! 时按位置设置（保存槽的基址 sp 或 x29，评审 2 R-9） |

合计：C 8、R 3、P 15、K 7、H 2。新增的参数只有 `current-system`（`system/util/system.rkt`）。合并 fix/rktasm-logical-imm（2026-11-13）后另有上表末尾 5 个 P 类，共 P 20。

`abi-config-path` 与 `default-abi-name` 归 R 而不归 C（`system-design.md` §2.4 把「ABI 配置文件」列在 `system-config`）：ABI 配置文件在同一进程里逐次汇编地换（`assemble #:abi-config`，3 个调用者；13 个测试按用例换临时文件），ABI 配置组件按路径与文件戳缓存，ABI 推断的缓存键含这两个值，所以它们是一次汇编的输入，不是组件的配置。

2026-11-09（`system-design.md` §6）：ABI 配置文件分两层。默认文件归 C：系统配置的 `pipeline-abi-config` 节（`file`），`default-config` 给 `config/abi.rktd` 的绝对路径，`make-system` 组成系统后就装载它（不存在、读不了或定义非法时报配置错误）；基线的初值 `config/abi.rktd` 相对 cwd，在别的目录运行命令行时文件找不到、被当成空表，到推断 ABI 时才报「默认 ABI 'aapcs64' 未定义」。一次汇编另给的文件仍归 R（`--abi-config`、`assemble #:abi-config`、测试的 `parameterize`），`abi-config-path` 为 `#f` 时用默认文件。

## 3. 环境变量（18 处 getenv）

基线里读环境变量的 util 与组件，现在只在 `driver/wiring.rkt` 读（名字不变，合法值的含义不变）。2026-11-09 起（`system-design.md` §6）：只有调用 `config-from-environment` / `options-from-environment` 时才读（默认系统不读，命令行 `driver/as.rkt` 调用它们）；值必须是「取值」一栏里的一种，否则该变量记为一条问题，两函数查完全部变量后抛 `exn:fail:rktasm:config`，不退回默认值。开关「1」：设为 `1` 即开，不设即关，其他值（含 `0`、空串）是错误。

| 变量 | 基线读处 | 现在 | 取值 |
|---|---|---|---|
| `RKTASM_VALIDATOR` | `syntax/util/validator.rkt`（参数初值） | `config-from-environment` → `syntax-validator-config-mode` | `mrs`、`legacy`、`compare` |
| `RKTASM_USEDEF` | `semantic/util/use-def.rkt`（参数初值） | → `semantic-use-def-config-mode` | `mrs`、`legacy`、`compare` |
| `ASMP_NO_REMAT` | `pipeline/util/regalloc/remat-split.rkt` | → `pipeline-pipeline-config-remat-split?` | 开关 `1` |
| `ASMP_NO_CLOB` | `pipeline/component/regalloc/allocator.rkt` | → `pipeline-allocator-config-clobber-union?` | 开关 `1` |
| `ASMP_NO_BIAS` | 同上 | → `pipeline-allocator-config-bias?` | 开关 `1` |
| `ASMP_CRIT_WEIGHT` | 同上 | → `pipeline-allocator-config-criticality-weight` | 实数（`rational?`） |
| `ASMP_SCHED_IDENTITY` | `pipeline/component/schedule.rkt` | → `pipeline-schedule-config-identity?` | 开关 `1` |
| `ASMP_SCHED_ISSUE` | 同上 | → `pipeline-schedule-config-issue-width` | 正整数 |
| `ASMP_SCHED_PORTS` | 同上 | → `pipeline-schedule-config-ports?` | `0`（关）、`1` |
| `ASMP_SCHED_MAXDIST` | 同上 | → `pipeline-schedule-config-max-distance` | 非负整数 |
| `ASMP_SCHED_PRIO` | 同上 | → `pipeline-schedule-config-priority` | `cp`、`pmin`、`blend` |
| `ASMP_SCHED_DEBUG`（AArch64 侧 2 处；x86 侧另有一处，见下节） | 同上 | → `pipeline-schedule-config-debug?` | 开关 `1` |
| `ASMP_SCHED_PRESSURE` | 同上 | → `pipeline-schedule-config-pressure-report?` | 开关 `1` |
| `ASMP_SCHED_PLIMIT` | `pipeline/util/schedule.rkt` | → `pipeline-schedule-config-pressure-limit` | 非负整数 |
| `ASMP_SCHED_NOMEMDIS` | `pipeline/util/schedule.rkt` | → `pipeline-schedule-config-mem-disambiguation?` | 开关 `1` |
| `ASMP_SCHED_MODEL` | `driver/as.rkt` | → `pipeline-schedule-config-model`（在这里装载） | 模型名（`data/<名>.rktd`）或路径，装载成功 |
| `ASMP_SCHED` | `assembler/util/stages.rkt` | `options-from-environment` → `as-options-scheduler-all?`（与 `--sched` 等价） | 开关 `1` |
| `ASMP_SCHED_ONLY` | 同上 | → `as-options-scheduler-only`（与 `--sched-only` 取并集） | 逗号分隔的函数名，不含空名 |

`ASMP_SCHED_MODEL` 基线里已在 `driver/as.rkt` 读，合入时归 `config-from-environment`。

### x86 侧的同名变量（X1-3，2026-12-25）

上表的「现在」一栏说的是 AArch64 管线（`driver/as.rkt`、`cli/as.rkt`）。x86 入口
（`driver/x86-as.rkt`、`driver/x86-disasm.rkt`）有自己的调度节 `x86-schedule-config`，在
`driver/wiring-x86.rkt` 的 `x86-schedule-from-environment` / `x86-schedule-selection-from-environment`
里读**同名的**变量。**同一个变量名在两条管线下落到两个不同的结构、两套不同的默认值**：

| 变量 | x86 的去处（`driver/wiring-x86.rkt`） | 与 AArch64 的差别 |
|---|---|---|
| `ASMP_SCHED_IDENTITY` | `x86-schedule-config-identity?` | 同义 |
| `ASMP_SCHED_ISSUE` | `x86-schedule-config-issue-width` | 不设时取模型的 8（AArch64 取 apple-m 的 3） |
| `ASMP_SCHED_PORTS` | `x86-schedule-config-ports?` | 同义 |
| `ASMP_SCHED_MAXDIST` | `x86-schedule-config-max-distance` | 同义；限制的是挑选距离，不限制建图的内存 |
| `ASMP_SCHED_PRIO` | `x86-schedule-config-priority` | `blend` 在 x86 侧与 `cp` 同义（x86 不分这两档） |
| `ASMP_SCHED_DEBUG` | `x86-schedule-config-debug?` | 打的是 `[sched] <函数>: region n=… moved=…`，外加每条屏障一行 `[sched] <函数>: barrier <指令>: <理由>`（AArch64 打 `n/max-live/plimit`，没有屏障那一行） |
| `ASMP_SCHED_NOMEMDIS` | `x86-schedule-config-mem-disambiguation?` | 同义 |
| `ASMP_SCHED_PLIMIT` | `x86-schedule-config-pressure-limits` | **AArch64 是单个值；x86 是 `((gpr . 13) (vec . 14) (k . 5))` 三类，这个变量给的是 GPR 的上限，向量与掩码按与默认值的差额整体平移** |
| `ASMP_SCHED_MODEL` | `x86-schedule-config-model`（只记名字，文件由 `x86/component/schedule.rkt` 读） | 默认 `latency-znver5`（AArch64 内置 apple-m）。**设了这个变量（或给了 `--sched-model`）的运行在读完旗标之后立刻读那个文件，哪怕一个函数也不调度**——名字是这次运行自己给的，解析不了是这次调用的错（`driver/x86-as.rkt` 的那一处 `unless`；AArch64 侧同样在配置期装载）。只有**默认**的那个模型是「第一次要调度时才读」 |
| `ASMP_SCHED` | `x86-schedule-selection-from-environment` 的 `all?`（与 `--sched` 等价） | 同义 |
| `ASMP_SCHED_ONLY` | 同上的函数名表（与 `--sched-only` 取并集） | 同义；两边都不许空名 |
| `ASMP_SCHED_PRESSURE` | **没有**（x86 不做跨调用压力报告） | — |

x86 的旗标：`--sched`、`--sched-only NAME,…`、`--sched-model NAME`（`driver/x86-as.rkt`），外加源码里的
`.sched on|off`，优先于旗标与变量。配置错误在 x86 入口以 **1** 退出（AArch64 的 `driver/as.rkt` 用 2：x86 入口
只有 0 成功 / 1 失败两档）。

与基线（v9.3-dev 9a48587076）的差别：
- 基线在热路径上逐次读环境变量，现在在建配置时读一次；进程内改环境变量（`putenv`）不再影响已建的系统（`test/schedule-test.rkt` 原用 `putenv "ASMP_SCHED_PORTS"`，改为换节配置）。
- 不合法的值（基线：数值得 `#f`，`ASMP_SCHED_ISSUE` 退回调度模型的发射宽度；枚举取默认；开关设任何值都算开）现在是配置错误。
- 库入口 `assemble` / `run-assembler` 不再读 `ASMP_SCHED`、`ASMP_SCHED_ONLY`（它们是 `as-options` 的字段，命令行在 `driver/as.rkt` 经 `options-from-environment` 读）；默认系统不读任何变量，在进程内汇编又要按环境变量配置的程序自己调用 `config-from-environment` 并 `call-with-system`。
