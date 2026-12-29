# encode/ — 只有测试使用的模块（只标注，不删除）

- `util/encode.rkt`、`util/loader.rkt`、`component/loader.rkt`（读 `data/config-generated/*.rktd` 的指令编码
  字段结构）只被 `test/encode-loader.rkt` require；汇编器不用（汇编器只输出汇编文本，不编码）。
- `data/config-generated/`：由 `driver/gen-encoding-fields.rkt` 生成（`gen-config.rkt`、`mrs-converter.rkt`
  是它的相同副本，见 `../driver/README.md`）；读者只有上面的测试。
- `data/config/`：没有读者，也没有生成器写它。
- `../docs/x86-64-backend-plan.md` 计划在本目录下生成 x86 编码表（`encode/config-x86/`），尚未实现。

依据：2026-11-08 在 9a48587076 上按字符串路径（含 `define-runtime-path`）反查 require 与数据路径；
用户决定见 `../docs/merge-review-2026-11-08.md` §5（C1–C4 不删除，只标注）。
