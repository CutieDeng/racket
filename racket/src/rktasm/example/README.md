# example/ — lib/deflate01 源的副本（只标注，不删除）

- 本目录 39 个源文件中 37 个是 deflate 实现（`009-*.d`、`013-*.asm`、`019-*` 到 `053-*`），与
  `lib/deflate01/src/` 同名文件一一对应：36 个逐字节相同，`020-deflate-dynamic-litonly.asm`
  只差第 6 行注释里的路径（`research/deflate-optimization/` 对 `lib/deflate01/`）。
- 规范：`lib/deflate01/src/`。改 deflate 源以 lib 为准。
- 但 `test/` 下的测试读的是本目录的副本：`test/example-test.rkt`（编译本目录全部 .d/.asm）、
  `deflate-native-test`、`deflate-word-extend-native-test`、`deflate-neon-extend-native-test`、
  `deflate-runtime-dispatch-native-test`、`dynamic-huffman-reference-test`、`gnu-frontend-test`、
  `public-abi-test`。改 lib 的源后这里的副本不会跟着变。
- `011-gnu-standalone-hello.asm`、`012-macos-standalone-hello.asm` 只在本目录（GNU 输入的最小独立程序，
  `test/gnu-frontend-test.rkt` 使用），不是副本。

依据：2026-11-08 在 9a48587076 上 `cmp`/`diff` 与按路径 grep；用户决定见
`../docs/merge-review-2026-11-08.md` §5（C1–C4 不删除，只标注）。
