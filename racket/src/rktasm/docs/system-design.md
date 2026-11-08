# system-design.md — 组装层：系统、组件构造与配置

2026-11-08。来源（用户）：「我的简化和可配置，指的是三层架构中，组装层/驱动层，能够有较强的自定义和配置能力，而不是指外部 CLI 的配置性」。本文是 `design-structure.md` §5（接口参数）的下一步，取代其中"`driver/wiring.rkt` 实例化时把各组件的实现装进全局参数"的做法。

## 0. 问题（2026-11-08 合入 v9.3-dev 后实测）

| 现象 | 数据 | 后果 |
|---|---|---|
| `driver/wiring.rkt` 在被 require 时把 21 个接口实现装进 21 个全局参数 | 每个接口只有一个实现值（`<名>-implementation`），装上后不再变 | 一个进程只有一种组合；测试换不掉某个组件；两种配置不能并存 |
| 组件自己定数据从哪来 | 10 个组件用 `define-runtime-path` 写死数据文件；5 个模块级缓存 | 组装层指定不了组件读哪份数据 |
| 配置在模块内部被读取 | util/组件里 18 处 `getenv`、35 个起配置作用的 `make-parameter` | 配置不经组装层；环境变量在热路径里逐次读 |
| 接口样板 | 每个接口一个 struct、一个参数、一个查找函数、每字段一个转发函数，约 370 行，手写 | 改一个接口要动多处，容易不一致 |

## 1. 目标

组装层（`driver/`）决定**用哪些组件、各自怎么配置**，并能在同一进程里组装出多个互不干扰的汇编器实例（测试用替身组件；A/B 两种调度模型并排比较）。组件只按传进来的配置工作。CLI 只是组装层的一个使用者：把命令行映射到配置。

## 2. 结构

### 2.1 `system/` 模块（新，只有 `util/`）

- `system/util/interface.rkt`：`define-interface` 宏。各模块的 util 文件用它声明自己的接口：生成 `<名>-impl` 结构（字段即接口函数）和与字段同名的转发函数。转发函数从**当前系统**取实现：`(system-ref (current-system) '<名>)`。转发按字段声明的形状生成：定长参数直接调用，可变参数 `apply`，带关键字的 `make-keyword-procedure`。没有该实现时报错，指出接口名与"系统未装配"。
- `system/util/system.rkt`：`system`（接口名 → 实现的不可变表）、`current-system` 参数、`system-ref`、`call-with-system`（`parameterize`）、`system-replace`（函数式替换一个实现，测试与 A/B 用）。
- `system/util/config.rkt`：`system-config`，按组件分节的不可变结构；每节一个结构（数据文件路径、策略开关、模型）。不在这里给默认值。

### 2.2 组件

- 每个组件导出构造函数 `make-<名>-implementation : <节配置> → <名>-impl`，取代单例值 `<名>-implementation`。原模块级缓存移进构造出的闭包（每个实例一份）。
- 组件内不 `getenv`，不用 `define-runtime-path` 定位数据：数据路径与开关都从节配置来。

### 2.3 组装层（`driver/wiring.rkt`）

- `default-config`：唯一的默认值所在；数据文件路径在这里用 `define-runtime-path` 给出。
- `config-from-environment`：读现有环境变量（`ASMP_*`、`RKTASM_*`，名字与语义不变），覆盖到配置上。环境变量只在这里读。
- `make-system : system-config → system`：逐个调用组件构造函数，组成系统。
- 被 require 时把 `(make-system (config-from-environment default-config))` 设为 `current-system` 的值：这是进程的默认系统，文档注明；任何作用域可以用 `call-with-system` 换成别的系统。现有 77 个 require wiring 的文件不用改。

### 2.4 运行选项与配置的分工

- `system-config`：组件选择与组件行为（读哪份语法表、use-def 来源、校验器模式、调度模型与开关、分配器策略与 ABI 配置文件……）。
- `as-options`（A9）：一次汇编的选项（输入语法、输出语法、阶段、dump、诊断级别……）。
- util/组件里现存的参数逐个归类（本分支的 `system-design-params.md` 附表）：属于组件行为的进 `system-config`；属于一次运行的进 `as-options`；在管线内部传递数据的（如 `current-emit-config`）保留，但只由 `assembler/component` 从选项设置。

### 2.5 CLI

`driver/as.rkt`：命令行 → `(values system-config as-options)` → `(call-with-system (make-system config) (λ () (run-assembler/cli …)))`。flag 名、帮助文本、行为不变。

## 3. 规则（structure-test 机器检查）

1. util 与组件文件里没有 `getenv`。
2. 组件文件里没有用于数据的 `define-runtime-path`。
3. 接口只用 `define-interface` 声明；`current-system` 只在 `driver/wiring.rkt` 设默认值，其余只经 `call-with-system`。
4. 至少一个测试在同一进程里组装两个不同配置的系统并得到不同结果（如两种调度模型，或替身校验器），且互不影响缓存。

## 4. 验收

- 产物：crypto/asm、example、lib、test 共 128 个文件的 Apple、ELF（22）、`--sched` 三种模式，对 v9.3-dev 9a48587076 逐字节同，退出码同。
- CLI 行为：A9 的两套 CLI 调用脚本（70 + 7 条，stdout、stderr、退出码、写出的文件）逐字节同。
- `raco test -j 8 test`：只有 2 个已知失败；`regen.sh check` 与合入时相同。
- 代价：`bn_fips32.asm` 汇编时间 3 次交替取中位，不比 9a48587076 慢 5% 以上（§5 记录的转发代价为 +3%）。
