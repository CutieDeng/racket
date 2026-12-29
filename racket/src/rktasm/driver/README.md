# driver/ — 入口与数据生成器

本目录放全部入口（命令行、数据生成器、提取工具）与 `wiring.rkt`（装配组件接口，见
`../docs/design-structure.md` §0、§5）。下面标出重复的生成器与没有引用的入口。按用户
2026-11-08 的决定（`../docs/merge-review-2026-11-08.md` §5）这些文件**不删除，只标注**；
改动某个产物时只改「规范」一栏的生成器。

生成器都按 cwd 解析默认路径，须在 `racket/src/rktasm` 下运行。

## 每种产物的生成器

| 产物 | 规范生成器 | 重复的生成器 | 依据（2026-11-08，9a48587076） |
|---|---|---|---|
| `encode/data/config-generated/*.rktd` | `gen-encoding-fields.rkt` | `gen-config.rkt`、`mrs-converter.rkt` | 三个文件代码相同：`diff` 只差 `#:program` 与 gen-encoding-fields 的 7 行头注释。规范取有头注释的一份。`../docs/x86-64-backend-plan.md` 与 `x86-xed-convert.rkt` 的注释用的名字是 mrs-converter |
| `syntax/data/cached/*.rktd`（5 个） | `gen-cached.rkt` | `gen-variant-indexes.rkt`、`extract/cache-rebuilder.rkt` | 输出到临时目录与已提交文件比对：gen-cached 5/5 逐字节相同；gen-variant-indexes 3/5 相同（`index-mnemonic.rktd`、`integrated-table.rktd` 不同）；cache-rebuilder 5/5 不同。后两者还读树里没有的 `syntax/data/alias-signatures.rktd`、`alias-transforms.rktd` |
| `semantic/data/use-def-patterns.rktd` | `gen-use-def.rkt` | `extract/use-def-extractor.rkt` | use-def-extractor 对当前 `instruction-spec.rktd` 输出 0 条记录。gen-use-def 的输出与已提交文件差 433 行；已提交文件含手工修正，不可直接覆盖（见 gen-use-def.rkt 头注释） |
| `semantic/data/branch-patterns.rktd` | `gen-branch-patterns.rkt` | `extract/branch-extractor.py` | gen-branch-patterns 的输出与已提交文件逐字节相同；branch-extractor.py 的输出差 79 行 |
| `syntax/data/generated/instruction-spec.rktd` | `gen-instruction-spec.rkt` | `extract/instruction-spec-extractor.rkt` | 推断：两者默认写同一路径、写同样的文件头；extractor 用 `tool/` 里旧的 syntax-variant.rkt。未重新生成比对（需要解包 `data/aarchmrs/` 的 MRS JSON） |
| `syntax/data/alias-signatures.rktd`、`alias-transforms.rktd` | 无（文件不在树里，运行时不用） | `extract/alias-extractor.py`、`extract/optional-extractor.rkt` | 两者默认写这两个路径；读它们的只有上面两个非规范的 cached 生成器 |
| `syntax/data/instruction-aliases.rktd`、`alias-map.rktd` | `extract/alias-extractor.rkt`（树里唯一写它们的生成器） | — | instruction-aliases.rktd 没有读者；alias-map.rktd 只被只有测试使用的 `syntax/component/alias.rkt` 读，其文件头写的生成器 `syntax/gen-alias-signatures.rkt` 不在树里 |
| `syntax/data/instruction-constraints.rktd`、`layer3-summary.rktd` | `extract/constraint-extractor.rkt`（唯一写者） | — | 两个文件都没有读者 |
| `syntax/data/{integrated-table,index-layer1,index-layer2,index-layer3}.rktd`、`template-signature.rktd` | 无 | `extract/integrated-table.rkt`、`extract/signature-extractor.rkt` | 默认写到 `syntax/data/` 下，这些文件不在树里（运行时用的索引在 `syntax/data/cached/`，由 gen-cached 写） |

表中「逐字节相同」是在 9a48587076 上比的。此后生成器写进文件头的命令行由旧路径（如
`racket syntax/gen-cached.rkt`、`racket semantic/gen-branch-patterns.rkt`）改成了 `driver/` 路径，
已提交数据的文件头要到下次重新生成才更新；在那之前重新生成的输出与已提交文件只差这一行。

`extract/` 下的文件都没有被 require，也没有被脚本调用；其中 4 个（constraint-extractor、instruction-spec-extractor、
integrated-table、signature-extractor）require `tool/` 里 syntax-variant.rkt 的旧副本（见 `../tool/README.md`）。

## 没有引用的入口

下列入口没有被任何脚本、测试、Makefile 或别的模块引用（只出现在 `../docs/design-structure.md`
与 `../docs/merge-review-2026-11-08.md` 的清单里）。汇编器入口是 `../cli/as.rkt`（转发到 `as.rkt`）。

| 入口 | 是什么 |
|---|---|
| `parse.rkt` | 解析并校验输入、打印诊断；调用 `parse-file` 时不传 `#:syntax`，只收 S 表达式输入 |
| `parse2.rkt` | 同 parse.rkt，另打印 use/def；同样只收 S 表达式输入 |
| `diagnose.rkt` | 交互式指令语法诊断 |
| `diagnose-repl.rkt` | 同上的 REPL 版，另有 `extract`（从 MRS JSON 提取并写到 `syntax/data/`） |
| `tool-extract-syntax.rkt` | 从 MRS JSON 提取语法变体；用 `tool/` 里的旧副本 |

`syntax/util/lookup.rkt` 只被 `parse.rkt`、`parse2.rkt` 与 0 引用的 `syntax/component/lookup.rkt` require。
