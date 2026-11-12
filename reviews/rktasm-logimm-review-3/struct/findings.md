# 评审 3 — S 维度（结构、测试、文档与提交）

（子代理以文本返回，主持人照原样存档。`<S>` = `scratchpad/review3/struct`。`<S>/perf/pairs.log` 与 `<S>/perf/trees/` 无效（解包路径写错，两边都是 HEAD），有效数据在 `pairs2.log` 与 `trees2/`。评审员误写了 `/tmp/claude-moved.txt`，未删。）

条数：阻断 0，重要 1（S-1），次要 13（S-2…S-14）。

## 缺陷

- **S-1 [重要] [既有；72f2b47f7b 修得不全]** `pipeline/util/regalloc/rewriter.rkt:770,774-775,853,861,865,944,967`、`pipeline/component/pipeline.rkt:136,192`
  - GPR 溢出临时寄存器 x16/x17 写死；借用候选 `(append (range 0 16) (range 19 29))` 也写死，都不看函数契约。
  - 复现：契约 keepip 保住 x16/x17（preserved #x1FFB0000）。函数手写帧、没有 `.save`，24 个 GPR 值同时存活。输出 `ldr x16, [x0, #0]; str x16, [x29, #-8]`，汇编 rc=0。本机运行 `x16 after call = 49 (expect 1234)`，HEAD 与基点相同。同一源码用 `.save all` 时会 `stp x16, x17`，结果 1234。
  - 证据：`<S>/x16/{abi-keepip.rktd,h.asm,h.s,hs.asm,hs.s,drv.s,main.c,h-base.s}`。已验证。

- **S-2 [次要（按 README 定义归类，量级大）] [引入:3506f07942 及校验、分配类 FIX]** `grammar/component/reference.rkt:33-50`、`driver/as.rkt:1086-1091`
  - 每条指令都调 `reference-candidate-mnemonic?`，触发 `ensure-loaded!`，读入 `encoding-layout.rktd`（592 476 字节）与判定表并遍历全部编码；只建助记符表并不需要布局表。
  - 交错计时（调度开启，负载 5–6，5 轮）：bn_fips32 3.413→3.859 s 1.124；mont_mul_op16 0.851→1.072 s 1.255；md5_blocks 0.859→0.992 s 1.150；keccak_absorb 0.575→0.732 s 1.282；p256_hand 0.513→0.639 s 1.239。A/A 中位 0.983–1.005。不开调度、负载 14–28、9 轮：1.102–1.282。
  - 固定开销：tiny 输入 HEAD 0.549 s、基点 0.438 s；只装载 wiring 两者都 0.15 s。HEAD 加 `--unknown-instructions text`：tiny 0.548→0.449 s，mont_mul_op16 0.950→0.858 s，输出相同。3506f07942 对其父交错 7 轮：1.108 / 1.173 / 1.064，A/A 0.978–1.006。
  - 采样（bn_fips32，1 ms）：总样本 1375→1727；`validate-instruction/text` 534→700，`run-regalloc-stage` 476→539，reference 装载 0→68。
  - 证据：`<S>/perf/{bench-s.log,bench-n.log,pairs2.log,reftime.py,startup.py,prof-*-tiny.txt,prof-*-fips.txt}`。固定开销及来源已验证；单位指令开销分别由哪些 FIX 引入为推断（未二分）。

- **S-3 [次要] [引入:eb84387e3a/d61f8119ff]** `test/purity-analysis.rkt:66-95,152-156,194-213,266`
  - util 检查漏报（design-structure.md §0/§6 都禁止）：(1) 闭包里对 let 变量 `set!` 的模块级计数器；(2) 宏引入的可变表（记忆化宏；第 266 行把宏引入定义的 mutable 理由整类滤掉，原意只放过 case 提升出的常量表）；(3) 经 let 或内部 define 返回 make-hash 的辅助函数（§6 写"经尾位置返回"，代码只认直接尾调用）；(4) 给参数赋值 `(p v)`、`(current-directory "/")`；(5) 不带端口的 write-byte、read-byte、port->string、flush-output；(6) file-or-directory-type、resolve-path、open-input-output-file、call-with-atomic-output-file、get-preference、custodian-shutdown-all、future、ffi-lib；(7) vector-map、vector-append、build-string、string、make-flvector；(8) 编译期 IO（begin-for-syntax、define-syntax 体内读文件）。
  - 误报：`(with-output-to-string g)` 中 g 是本模块函数时 g 被报 stdio；`(apply display (list 1 out))` 被报 stdio。
  - 组件检查（`structure-test.rkt:193-206`）把闭包计数器、记忆化函数、给参数赋值的函数判为"纯，应移到 util"。自测 VIOLATING 33 条不含以上任何一类。
  - 现状：HEAD 树当前没有这些写法（全树扫描只命中 case 提升表；参数赋值只在 driver 与 `pipeline/component/sched-model.rkt:52`，组件允许）。
  - 证据：`<S>/probe/purity-probe.out`（应报 36 条漏 32；应放行 6 条误报 2）；`<S>/probe/scan-tree.out`；复制树 `<S>/stv/rktasm/parser/util/zz-{counter,memo,helper,io,param}.rkt` 全不报，`parser/component/zz-counter-comp.rkt` 被报 "pure"（`<S>/stv/structure-test.out`）。已验证。

- **S-4 [次要] [引入:e86beeec47]** `test/structure-test.rkt:228-249`
  - 漏报四种写法：(1) 键名不含 "kind"，如 `(case k ...)`；(2) 只列 1 个种类（第 241 行要求至少 2 个）；(3) cond/memq 写法；(4) 没有 else 的 case 落空返回 void。复制树 `zz-kind.rkt` 三种写法都不报。
  - 说明与实际：e86beeec47 称余下 3 处"list every kind or raise"，其中 `syntax/util/validator.rkt:110-113` 实际是删掉 else，只列 (q x w)，其他种类落空成 void（由 :108 的 memq 守住）。`sve-spill.rkt` 的 `(case (sve-slot-kind slot) ...)` 也只列 (z p)、没有 else。
  - 现状：全树按四种扫描，没有现存的错误兜底。自测 5 条不含这四种形状。
  - 证据：`<S>/stv/structure-test.out`、`<S>/probe/kind-scan.out`、`<S>/probe/nocase-scan.out`。已验证。

- **S-5 [次要] [既有]** `test/structure-test.rkt:84,24-29`：(1) "接口参数都由 wiring 装上"只认一行写法 `(define current-X-impl (make-parameter #f))`，换行写的参数不受检查、没装也不报（`zz-iface.rkt`）；现有 16 个都写一行。(2) `(require (file "/绝对路径"))` 使两个 test-case 抛 `build-path: absolute path cannot be added`，以 ERROR 结束、不报违规（`zz-comp.rkt`）。已验证。

- **S-6 [次要] [既有；367d515929 未收]** `pipeline/util/regalloc/abi.rkt:101-103,250-253`、`abi-config.rkt:229-246`
  - 两种"调用改写集"并存：`abi-unpreserved`（num 减 preserved、fixed，banned 算改写；367d515929 统一到这一份）；`abi-effect`/`reg-caller-saved`（allocatable 减 preserved，banned 不算改写），仍用于 extends 的格约束检查。
  - 后果：`(nox9 (extends aapcs64) (gpr ... (banned #x70200)))` 被拒：`违反 ABI 格约束 ... 缺失 scratch: gpr=(9)`，与 abi-contract.md:18 "banned 只约束本函数自己的分配，不对调用方承诺"矛盾。绕过：不用 extends，写全 ABI。
  - 证据：`<S>/x16/abi-nox9.rktd`、`g.asm`。已验证。

- **S-7 [次要] 单一来源的残留**
  - (a) 调试名与字节数：`codegen/util/emit.rkt:1277-1291` 的 `debug-reg-id->name` 与 :1318-1327 的 `debug-register-byte-size` 各写一张 class×width 表，含走不到的 8/16/32 分支，else 给 q/16（reg-id 宽度恒为 64/128，`types.rkt:181,207-216`）。reg-id 两套名字：`format-reg-id` 给 x/v/p，`debug-reg-id->name` 给 x/q/p。调试字节数两份：`pipeline.rkt:74` 走 `register-kind-bytes`（z 记 8），emit 这份 fpr 记 16。
  - (b) "是 GPR 种类"：`(memq … '(x w))` 写在 8 处（emit:529、gnu-parser:1214、frame-split:58、interference:678、save-load:581、apply-contexts:147、managed-reg-kinds:19、use-def:99）；managed-reg-kinds.rkt 另有一套 kind 谓词。ast.rkt 注释写"各处都从这里取"。
  - (c) 三个建帧点定义：`frame-pointer.rkt:76`（窗口 8/16）、`frame-pointer.rkt:92`（入口块内不限条数）、`save-points.rkt:71`（从首个 .save 往后）。
  - (d) 合成名前缀：`"__asmp_"` 字面量 6 处，`interference.rkt:727` 另有正则。分配器自造的 `$sv`/`$td`/`$fs`/`$rs` 虚拟寄存器不在 `synthetic-name?` 之内，435bc0f5de 之后的 `debug-internal-reg-id?` 不把它们当内部寄存器；调试信息是否因此多出变量：推断，未实测。
  - (e) 分支助记符：`use-def.rkt:212` 的 `branch-mnemonic?` 正则与 `branch-patterns.rktd`（92 项）各一份；92 项都被正则覆盖；正则多出 `brb`（BRB IALL/INJ 不是分支）。
  - (f) 写死的寄存器集：NEON 落脚 `(in-range 16 32)`（rewriter.rkt:270,539）、FPR 临时池默认值 '(16…23)（:191）。
  - 已验证，(d) 的后果为推断。

- **S-8 [次要] [引入:fe11f49601；同类既有]** 跳过即通过：`test/sve-streaming-native-test.rkt:265-271`（fe11f49601 新增）没有 SME 或 clang 时打印 skip 后 `(check-true #t)`，与评审 2 S-12 同形（e7e767f8a5 只改了 sve-runtime-test）。`regalloc-spill-native-test.rkt:759-765` 一个 skip 守卫下的 native 用例从基点 9 个增到 30 个，非 macOS/aarch64 或没有 clang 时全记通过。全 test/ 9 个文件共 76 处 `(check-true #t)`（dynamic-huffman 54 处）。gnu-writer-test 语料往返在 `RKTCRYPTO_ASM_DIR` 指不到目录时打印 `[skip]` 后通过（`<S>/par/ac1a4d2a08.log`）。已验证。

- **S-9 [次要] [引入:9b907f9efd]** `test/regalloc-roles-e2e-test.rkt:294-304`："FPR 虚拟寄存器降成复制"唯一断言是 `clang-accepts?`（评审 2 S-4 教训）。全 test/ 扫描只有这一处（`<S>/probe/clang-only.rkt`）。已验证。

- **S-10 [次要]** 测试辅助函数重复：`native-macos-aarch64?` 9 次（语义不一：`rewriter-multiround-test.rkt:173` 还要求 clang）；`call-with-temp-dir` 8 次，`run-command` 7 次；`write-text`、`assemble-gnu`、`find-config-path`、`validates?` 各 4 次。已验证。

- **S-11 [次要] [引入:d61f8119ff]** 说明称 "96 pure definitions in 14 components"；该提交自己的检查在父树上报 90 个名字、14 个文件。96 是从组件删掉的 define 数，其中 6 个检查不判纯：emit-to-port、gnu-program->string、parse-gnu-port、parse-port、parse-sexpr-port、parse-string。证据：`<S>/probe/{count-comp.rkt,analysis-pure.sorted,moved.txt}`。已验证。

- **S-12 [次要] [引入:e86beeec47、51326d54de]** 标为 REFACTOR 却改了可见行为：e86beeec47 rewriter 转储里谓词名 "?"→"p"、`compute-spill-slots` 的 else 由 8 改为报错、`debug-ref-byte-size` 的 z 由 16 改为 8（DWARF 类型不变）；51326d54de `resolve-to-reg-keys` 的虚拟寄存器分支改为内部错误。说明里都写了，但没有测试覆盖。已验证。

- **S-13 [次要] [既有]** `docs/gnu-frontend-syntax.md:290-294` 引用的 `example/014…018-managed-call-*.asm` 在仓库历史中从未存在（`<S>/docs/doccheck-wt.out`）。已验证。

- **S-14 [次要] [引入:d86c4170b4]** 说明称 v24 "parent misaccepts 51"，实测 135 行误收 50。差的 1 行可能是正文另列的 prfm 那一行：推断。

## 已核实成立的修复（抽查）

- "父提交上失败"抽查 15 个全部成立且失败原因就是所修缺陷：e86beeec47（8 张表）、d61f8119ff（组件检查失败）、6b81156b2a（3 个正例）、367d515929（x16 用例与显式 .save 列表用例）、2ac901177d（父树只有 `str q9`）、64348f5e76（z8/v8 报错文本断言；6b81156b2a 引入的回退区间内已修）、72f2b47f7b（No exception raised）、2621973d47（96 对 128）、ac1a4d2a08（2 用例）、1de6a7b8ef（多收 3 行 SYSP）、e19cf3ad7e（2 用例）、3a88cb78f3（4 个测试文件）、117425c757（3/3）、e3993d4c0a（PATH 置空父 7/7 通过、新 4 错误）、eb84387e3a（旧文本检查逐条单独跑报 12/33）。
- 校验类数字（父树用该提交 fixture 计数；HEAD 同 fixture 全 0）：9266886c63 v7 719 行 101=31+70 相符；337d662ec1 v16 误收 8 相符；2422c783c9 n1 172=122+50 相符；be77506808 v19 16=8+8 相符；db41d34f39 v21 误拒 19 相符；9e84c77323 n2 35 行 18=3+15 相符；cbfb09353b v23 50 行误拒 33 相符；ee1a2a015a fixture 3950 行相符。
- 文档数字：wiring 90 个（17/65/4/2/2）相符；16 个接口相符；1515 个系统寄存器相符（1158/357 未复测）。
- 提交格式：62 个提交都过校验器；无 Co-Authored-By；Modified 列表与实际改动一致。
- 重构耗时（干净导出，交错 7 轮）：d61f8119ff 1.000–1.014（A/A 1.002–1.007）；7ac621116e 0.976–0.997（A/A 0.979–1.003），都在噪声内。
- 结构检查现状：HEAD structure-test 15/15，8.2 s（负载 5–14）。模块文件没有 require 结构外目录的。
