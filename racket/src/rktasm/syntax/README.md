# syntax/ — 无引用与只有测试使用的部分（只标注，不删除）

| 文件 | 状态 |
|---|---|
| `component/class.rkt` | 没有任何文件 require |
| `component/lookup.rkt` | 没有任何文件 require；`util/lookup.rkt` 另外只被没有引用的 `driver/parse.rkt`、`parse2.rkt` require |
| `component/alias.rkt`、`util/alias.rkt` | 只有 `test/alias-test.rkt` 使用；`data/alias-map.rktd` 只被 component/alias.rkt 读 |
| `data/` 里没有读者的文件 | 见 `data/README.md`「没有读者的文件」 |

`component/extract/syntax-variant.rkt` 与 `util/extract/syntax-variant.rkt` 是规范版本；`tool/` 下是它们的旧副本。

依据：2026-11-08 在 9a48587076 上按字符串路径（含 `define-runtime-path`）反查 require 与数据路径；
用户决定见 `../docs/merge-review-2026-11-08.md` §5（C1–C4 不删除，只标注）。
