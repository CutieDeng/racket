# operand/ — 没有引用的模块（只标注，不删除）

`util/operand.rkt`（28 行，寄存器操作数结构 reg-physical / reg-virtual / reg-general / reg-predicate
与合约）没有任何文件 require（含 test/、driver/）。

依据：2026-11-08 在 9a48587076 上按字符串路径反查 require；用户决定见
`../docs/merge-review-2026-11-08.md` §5（C1–C4 不删除，只标注）。
