# tool/ — syntax-variant.rkt 的旧副本（只标注，不删除）

- `util/extract/syntax-variant.rkt`（420 行）与 `component/extract/syntax-variant.rkt`（76 行）是
  `syntax/util/extract/syntax-variant.rkt`（467 行）与 `syntax/component/extract/syntax-variant.rkt`
  （77 行）的旧副本：`diff` 显示 syntax/ 版多了 `analyze-assembly/marks`（模板各部分的标记位置），
  其余差异是 require 路径。
- 规范：`syntax/{util,component}/extract/syntax-variant.rkt`。汇编器与测试都不用本目录。
- require 本目录的只有 `driver/extract/` 的 4 个提取工具（constraint-extractor、
  instruction-spec-extractor、integrated-table、signature-extractor）与 `driver/tool-extract-syntax.rkt`，
  它们本身都没有被引用（见 `../driver/README.md`）。

依据：2026-11-08 在 9a48587076 上按字符串路径反查 require；用户决定见
`../docs/merge-review-2026-11-08.md` §5（C1–C4 不删除，只标注）。
