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

- `system/util/interface.rkt`：`define-interface` 宏。各模块的 util 文件用它声明自己的接口：生成 `<名>-impl` 结构（字段即接口函数）和与字段同名的转发函数。转发函数从**当前系统**取实现：`(system-ref (current-system) '<名>)`。转发按字段声明的形状生成：定长参数直接调用，可变参数 `apply`，可选位置参数与关键字照实现的签名声明、没给的不传（2026-11-13 合并时由 `make-keyword-procedure` 收任意关键字改来，`design-structure.md` §5）。没有该实现时报错，指出接口名与"系统未装配"。
- `system/util/system.rkt`：`system`（接口名 → 实现的不可变表）、`current-system` 参数、`system-ref`、`call-with-system`（`parameterize`）、`system-replace`（函数式替换一个实现，测试与 A/B 用）。
- `system/util/config.rkt`：`system-config`，按组件分节的不可变结构；每节一个结构（数据文件路径、策略开关、模型）。不在这里给默认值。

### 2.2 组件

- 每个组件导出构造函数 `make-<名>-implementation : <节配置> → <名>-impl`，取代单例值 `<名>-implementation`。原模块级缓存移进构造出的闭包（每个实例一份）。
- 组件内不 `getenv`，不用 `define-runtime-path` 定位数据：数据路径与开关都从节配置来。

### 2.3 组装层（`driver/wiring.rkt`）

- `default-config`：唯一的默认值所在；数据文件路径在这里用 `define-runtime-path` 给出。
- `config-from-environment`：读现有环境变量（`ASMP_*`、`RKTASM_*`，名字与语义不变），覆盖到配置上。环境变量只在这里读。值不合法时报配置错误（§6）。
- `make-system : system-config → system`：逐个调用组件构造函数，组成系统。
- 被 require 时把 `(make-system default-config)` 设为 `current-system` 的值：这是进程的默认系统，不读环境变量（2026-11-09 起，§6）；任何作用域可以用 `call-with-system` 换成别的系统。要按环境变量配置的入口自己调用 `config-from-environment`（现在只有 `driver/as.rkt`）。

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

## 5. 落地（2026-11-08）

- `system/util/`：`interface.rkt`（`define-interface`，49 行）、`system.rkt`（34 行）、`config.rkt`（10 节，100 行）。21 个 util 文件里手写的接口块（结构、参数、查找函数、转发函数，217 行）换成 `define-interface` 声明（21 个 `require` + 21 个声明头 + 56 个字段行）；接口名即原结构名去掉 `-impl`，转发函数的名字与调用形状不变，字段顺序不变。
- 组件：21 个接口组件导出 `make-<名>-implementation`；有配置的 10 个收自己的节，其余不带参数。缓存与计数器移进实例。`define-runtime-path` 只在 `driver/wiring.rkt`（syntax、semantic、x86 的数据目录与 rktasm 目录，调度模型目录由后者导出）；不实现接口的 `sched-model`、`variant`、`alias` 由调用方给数据位置。
- `driver/wiring.rkt`：`default-config`、`config-from-environment`（16 个变量：基线 util 与组件里 18 处 `getenv` 中的 15 个变量，加原在 `driver/as.rkt` 读的 `ASMP_SCHED_MODEL`）、`options-from-environment`（`ASMP_SCHED`、`ASMP_SCHED_ONLY` → `as-options`）、`make-system`、默认系统。
- 参数归类：`docs/system-design-params.md`（C 8、R 3、P 15、K 7、H 2）。与 §2.4 的差别：ABI 配置文件（`abi-config-path`）与默认 ABI 归一次运行（`as-options`），理由见附表 §2。
- `driver/as.rkt`：命令行与环境变量 → `(values 配置 as-options)` → `(call-with-system (make-system 配置) …)`。
- 机器检查：`test/structure-test.rkt` 的规则 1–4；`test/system-test.rkt`（两个调度模型 apple-m / flat，A、B、A 次序，A 与 B 不同、两次 A 相同；两个系统的组件实例与语法表各自一份）。

验收（`9a48587076` 为基线）：
- 产物：Apple 128、ELF 22、`--sched` 128 个文件，`.s` 与退出码逐字节同（3 种模式各 0 差异）。
- CLI：A9 两套脚本 77 个用例（stdout、stderr、退出码、写出的文件，217 + 21 个文件）把树根路径换成同一记号后，只有 `k-env-model-bad.err`（`ASMP_SCHED_MODEL=nosuch`）的调用栈不同：报错行与退出码相同，栈从 `driver/as.rkt:66:2` 变为 `driver/wiring.rkt` 的 `config-from-environment`（模型现在由它装载）。其余逐字节同。
- `raco test -j 8 test`：2975 个检查（基线 2967，加 structure-test 4 条、system-test 4 条）2 个失败（同基线：gnu-writer 语料 `x86/aes_ctr_vaes.asm`；`test/x86/alloc-tests.rkt` 缺当时未入库的 `xed-x86.rktd`——2026-12-25 起该表入库，这一项不再失败）。
- 代价：`bn_fips32.asm`（regen 的 Apple 旗标）交替汇编，3 对：基线中位 1.596 s、新 1.577 s；5 对：基线 1.600 s、新 1.589 s（−1.2%、−0.7%）。

## 6. 配置错误（2026-11-09）

来源（用户）：配置错误在建配置时报告，不在用到时；外部的处理器能捕获：专门的异常类型、带结构化字段，从用户自己发起的调用里抛出，不在模块实例化时。

基线（ac43522b66）的三个现象：
- `ASMP_SCHED_MODEL=nosuch` 时 `driver/wiring.rkt` 在实例化时（建默认系统时读环境变量）抛普通 `exn:fail`，require 它的任何程序（包括 `racket cli/as.rkt --help`）都在 require 处失败，调用方无从捕获。
- 数值变量不能解析时得 `#f`：`ASMP_SCHED_ISSUE=abc` 静默退回调度模型的发射宽度，`ASMP_SCHED_MAXDIST` 静默等于不限距；`ASMP_CRIT_WEIGHT`、`ASMP_SCHED_PLIMIT` 到用时（选溢出候选、调度时比较压力）才出错。枚举变量不认识的值静默取默认（如 `ASMP_SCHED_PRIO=fast` 当 `cp`，`RKTASM_VALIDATOR=new` 当 `mrs`）；开关变量设成 `0` 也算开。
- 命令行 `-S nosuch`、`--input-syntax cobol`、`--sched-model nosuch` 以普通 `exn:fail` 加调用栈退出 1，与汇编错误同码；`--max-iters`、`--regalloc-debug`、`--ipa-callconv-min-savings`、`-f` 的不合法值静默变成 `#f` 或未知格式。

现在：

- 异常：`system/util/config.rkt` 的 `exn:fail:rktasm:config`（`exn:fail` 的子类型），字段 `problems` 是 `config-problem` 的表，每条 `(setting value reason)`：`setting` 是环境变量名、旗标（`--sched-model`）或配置字段（`<节>.<字段>`）；`value` 是给出的值；`reason` 是原因。消息每条问题一行：`配置错误: <setting>=<value>: <reason>`。`raise-config-error` 抛出它。
- 抛出处：`config-from-environment`、`options-from-environment` 先查完全部变量，再一次抛出全部问题，不退回默认值。各变量接受的值见 `system-design-params.md` §3。
- 默认系统：`driver/wiring.rkt` 实例化时只用 `default-config` 建系统，不读环境变量，require 它不因环境变量失败。
- `make-system`：组成系统后在新系统里装载默认 ABI 配置文件（`pipeline-abi-config.file`；解析要经 `pipeline-abi` 等接口），并查调度模型（`pipeline-schedule.model`）是装载好的 `sched-model`（模型文件在建配置时由 `config-from-environment` 或 `--sched-model` 装载）；文件不存在、读不了、定义非法或模型不对时抛 `exn:fail:rktasm:config`，`setting` 是配置字段、`value` 是路径或值。
- ABI 配置文件两层（`system-design-params.md` §2）：默认文件在系统配置（`default-config` 给绝对路径，与 cwd 无关）；一次汇编另给的文件在 `as-options`（`--abi-config`、`assemble #:abi-config`），`abi-config-path` 为 `#f` 时用默认文件。基线的默认值是相对 cwd 的 `config/abi.rktd`，在 `/tmp` 运行命令行时到推断 ABI 才失败（`infer-all-abis: 默认 ABI 'aapcs64' 未定义`）。
- 命令行（`driver/as.rkt`）：先建配置，再做事。`config-from-environment`、`options-from-environment`、`make-system` 抛的问题与旗标值的问题（`--stop-after`、`--input-syntax`、`--format`、`--regalloc-debug`、`--max-iters`、`--ipa-callconv-min-savings`、`--sched-model`；`--abi-config` 的文件要存在并在新系统里能装载）收在一起，命令行解析完后每条问题向 stderr 打印一行 `配置错误: <setting>=<value>: <reason>`，以 **2** 退出（0 成功，1 汇编错误），不做任何汇编。`--help` 在解析时打印并以 0 退出，不受环境变量影响。
- 仍在汇编时才查的设置：`--default-abi`（名字是否在所用的 ABI 配置文件里定义；`nosuchabi` 时报「编译器错误」退出 1）、`-d` 的名字（不认识的忽略）。
- 测试：`test/config-error-test.rkt`。

## 7. 合入 fix/rktasm-logical-imm（2026-11-13）

两条线的组装层合在一起，取 v9.3-dev 线的系统（§2–§6），以下按本分支改：

- 接口转发（`system/util/interface.rkt`）：字段照实现的签名声明 `(f a … [o] … #:k …)`，没给的可选参数不传，没声明的关键字在调用处报错（评审 1 R4-6）；`(f #:kw)` 报语法错误。接口表与变化见 `design-structure.md` §5。
- 节配置（`system/util/config.rkt`）：加 `grammar-reference`（判定表、编码布局文件）；`syntax-validator` 去掉 `custom-aliases-file`（校验不再按 custom-aliases 键回退旧实现，`mrs-grammar-validator.md` §1）；`system-config` 去掉 `x86-spec` 节。
- x86 单独组装（评审 1 R4-2）：`driver/wiring-x86.rkt` 实例化时把只含 `x86-spec` 的系统设为 `current-system` 的值；x86 入口（`driver/x86-as.rkt`）与 x86 的测试 require 它，不 require `driver/wiring.rkt`。structure-test 的「每个 `define-interface` 都被组装」认 `wiring.rkt` 或 `wiring-x86.rkt`，另查 `wiring-x86.rkt` 只 require `x86/` 与 `system/`。
  - 合并前分析曾建议取 v9.3-dev 的单一系统（x86-spec 装进默认系统），前提是两个入口互不装载对方的模块；实测前提不成立，保留分开。实测（合并树，本机）：`racket driver/x86-as.rkt --help` 装载 rktasm 模块 13 个、5 次中位 0.14 s；同时装载 `driver/wiring.rkt`（单一系统时 x86 入口的情形）117 个、0.40 s。`driver/wiring.rkt` 装载 108 个，其中 `x86/` 下 0 个。
- 参数附表（`system-design-params.md` §2）加本分支的 5 个 P 类参数。
