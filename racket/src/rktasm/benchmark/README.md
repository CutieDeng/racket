# benchmark/ — 重复文件与缺失的输入（只标注，不删除）

- 下列 5 个文件在 `benchmark/` 与 `benchmark/sha1/` 各有一份，逐字节相同：`debug_sha1.c`、
  `debug_sha1_v2.c`、`test_sha1c.c`、`sha1_ref.c`、`sha1_ref.h`。两个 Makefile 各自编译本目录的
  `sha1_ref.c`；`debug_sha1*.c` 与 `test_sha1c.c` 不在任何 Makefile 里。
- `gen-asm.rkt` 与 `Makefile` 两处不同（diff 126 行、53 行），不是副本。
- 两个 Makefile 与 `gen-asm.rkt` 的输入 `example/000-neon-sha1.d`（`sha1/Makefile` 另有 `001-sha1.d`、
  `002-sha1.d`）不在树里，SHA-1 基准按现状不能构建。
- `abi-infer-bench.rkt`、`abi-lattice-bench.rkt`、`omap-dispatch-bench.rkt` 是独立的 Racket 基准，与上面无关；
  前两个按 cwd 读 `config/abi.rktd`，须在 `racket/src/rktasm` 下运行。

依据：2026-11-08 在 9a48587076 上 `cmp`/`diff` 与 `ls example/`；用户决定见
`../docs/merge-review-2026-11-08.md` §5（C1–C4 不删除，只标注）。
