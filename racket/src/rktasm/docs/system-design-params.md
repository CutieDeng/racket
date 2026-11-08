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
| `abi-config-path` | `pipeline/util/regalloc/abi-config.rkt` | R | `as-options-abi-config`（`--abi-config`、`assemble #:abi-config`）；参数保留，`run-assembler` 按选项设置，初值 `config/abi.rktd`（相对 cwd） |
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

合计：C 8、R 3、P 15、K 7、H 2。新增的参数只有 `current-system`（`system/util/system.rkt`）。

`abi-config-path` 与 `default-abi-name` 归 R 而不归 C（`system-design.md` §2.4 把「ABI 配置文件」列在 `system-config`）：ABI 配置文件在同一进程里逐次汇编地换（`assemble #:abi-config`，3 个调用者；13 个测试按用例换临时文件），ABI 配置组件按路径与文件戳缓存，ABI 推断的缓存键含这两个值，所以它们是一次汇编的输入，不是组件的配置。

## 3. 环境变量（18 处 getenv）

基线里读环境变量的 util 与组件，现在只在 `driver/wiring.rkt` 读（名字与含义不变：设了即生效，值的解析同基线）。

| 变量 | 基线读处 | 现在 |
|---|---|---|
| `RKTASM_VALIDATOR` | `syntax/util/validator.rkt`（参数初值） | `config-from-environment` → `syntax-validator-config-mode` |
| `RKTASM_USEDEF` | `semantic/util/use-def.rkt`（参数初值） | → `semantic-use-def-config-mode` |
| `ASMP_NO_REMAT` | `pipeline/util/regalloc/remat-split.rkt` | → `pipeline-pipeline-config-remat-split?` |
| `ASMP_NO_CLOB` | `pipeline/component/regalloc/allocator.rkt` | → `pipeline-allocator-config-clobber-union?` |
| `ASMP_NO_BIAS` | 同上 | → `pipeline-allocator-config-bias?` |
| `ASMP_CRIT_WEIGHT` | 同上 | → `pipeline-allocator-config-criticality-weight` |
| `ASMP_SCHED_IDENTITY` | `pipeline/component/schedule.rkt` | → `pipeline-schedule-config-identity?` |
| `ASMP_SCHED_ISSUE` | 同上 | → `pipeline-schedule-config-issue-width` |
| `ASMP_SCHED_PORTS` | 同上 | → `pipeline-schedule-config-ports?` |
| `ASMP_SCHED_MAXDIST` | 同上 | → `pipeline-schedule-config-max-distance` |
| `ASMP_SCHED_PRIO` | 同上 | → `pipeline-schedule-config-priority` |
| `ASMP_SCHED_DEBUG`（2 处） | 同上 | → `pipeline-schedule-config-debug?` |
| `ASMP_SCHED_PRESSURE` | 同上 | → `pipeline-schedule-config-pressure-report?` |
| `ASMP_SCHED_PLIMIT` | `pipeline/util/schedule.rkt` | → `pipeline-schedule-config-pressure-limit` |
| `ASMP_SCHED_NOMEMDIS` | `pipeline/util/schedule.rkt` | → `pipeline-schedule-config-mem-disambiguation?` |
| `ASMP_SCHED` | `assembler/util/stages.rkt` | `options-from-environment` → `as-options-scheduler-all?`（与 `--sched` 等价） |
| `ASMP_SCHED_ONLY` | 同上 | → `as-options-scheduler-only`（与 `--sched-only` 取并集） |

`ASMP_SCHED_MODEL` 基线里已在 `driver/as.rkt` 读，现在也归 `config-from-environment`（→ `pipeline-schedule-config-model`）。

与基线的差别：
- 基线在热路径上逐次读环境变量，现在在建配置时读一次；进程内改环境变量（`putenv`）不再影响已建的系统（`test/schedule-test.rkt` 原用 `putenv "ASMP_SCHED_PORTS"`，改为换节配置）。
- `ASMP_SCHED_ISSUE` 设了但不是数时，基线得到 `#f` 并在比较时出错，现在退回调度模型的发射宽度。
- 库入口 `assemble` / `run-assembler` 不再读 `ASMP_SCHED`、`ASMP_SCHED_ONLY`（它们是 `as-options` 的字段，命令行在 `driver/as.rkt` 经 `options-from-environment` 读）。
