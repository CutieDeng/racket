# x86/data — the XED-derived tables of the x86-64 back end

本目录的两张表是 **生成物，并且入库**。路径相对 `racket/src/rktasm`。

| 文件 | 内容 | 生成器 |
|---|---|---|
| `xed-x86.rktd` | 指令规范表（ICLASS/ISA_SET/EXTENSION/FLAGS/ATTRIBUTES/OPERANDS，PATTERN 原样保留） | `driver/x86-xed-convert.rkt` |
| `xed-decode.rktd` | 解码器表（spine、非终结符、指令形式、字段、宽度、寄存器、map） | `driver/x86-xed-decode-gen.rkt` |
| `xed-pin.rktd` | 固定版本：上游 URL、tag、commit、datafiles 的 sha256 | 手写（配置） |
| `prepare-xed.sh` | 取检出 → 校验 sha256 → 再生成两张表 | 手写 |
| `LICENSE.xed-apache-2.0` | XED 的 Apache-2.0 许可全文 + Intel 版权声明 | 复制自固定检出的 `LICENSE` |
| `cache/` | `prepare-xed.sh` 的 XED 检出（`.gitignore`，不入库） | `prepare-xed.sh` |

## 再生成：一条命令

```sh
cd racket/src/rktasm
sh x86/data/prepare-xed.sh regen     # 克隆/更新到固定 commit、校验 sha256、重写两张表
sh x86/data/prepare-xed.sh check     # 只校验：再生成到临时目录并要求与已入库的逐字节相同
```

`prepare-xed.sh` 的每项配置都有文档化默认值，并可用环境变量覆盖（`XED_URL`/`XED_TAG`/`XED_COMMIT`/`XED_DIGEST`/`XED_DIR`/`XED_CACHE`/`XED_OUT`/`RACKET`/`SHA256`，见脚本头）。`XED_URL` 对已存在的 `cache/xed` 也生效：脚本在 fetch 前把 origin 改成当前的 `XED_URL`（**已验证**，否则旧克隆会继续从原 remote 取）。
改固定版本的步骤在 `xed-pin.rktd` 的注释里；改完必须再跑 `racket/src/crypto/asm/x86/regen-x86.sh check`，因为换 XED 版本可能改变已入库的内核 `.S`。

## 固定版本

| 项 | 值 |
|---|---|
| 上游 | `https://github.com/intelxed/xed.git`（Apache-2.0） |
| 发行 | External Release **v2026.08.23** |
| commit | `0bcb6237345c5066726dcc08b3d87928df3b5b26` |
| datafiles 清单 sha256 | `9eb1a41f16872480224f63169d324f74439ba4b7a67c73e0ea4e7c6b808a60c1` |

sha256 是**清单**的摘要，不是压缩包的：GitHub 生成的 release tarball 不是逐字节稳定的，没有稳定的字节串可哈希。清单 = 两个生成器真正读的文件（`datafiles/` 全部文件，加解码生成器据以决定读哪些 datafile 的 `xed_mbuild.py` 与 `pysrc/xed_chips_to_layers.py`），LC_ALL=C 下按路径排序后逐文件 sha256，再对整份清单取 sha256。命令写在 `xed-pin.rktd` 的注释里，`prepare-xed.sh` 执行的就是它。

为什么是 v2026.08.23 而不是更新的 v2026.11.29（commit `65b44abb914477fa25fbe78f0dcc6abd4d6586f1`）：它是 `docs/x86-64-backend-plan.md` §1 与 `docs/x86-decoder.md` §1 记下的版本，也是内核 `.S` 与解码器对照数据成文时用的版本。两个独立的实测对上了（见下）。

## 为什么入库而不是只留再生成脚本

| 项 | 字节 | 说明 |
|---|---|---|
| `xed-x86.rktd` | 3 634 329 | |
| `xed-decode.rktd` | 3 560 865 | |
| 两者在 git 里（实测 pack） | **329.66 KiB** | 新建仓库 `git add` 两文件 + `git gc --aggressive` 后 `git count-objects -vH` |
| 本仓现有 pack | 442.12 MiB | 同一命令 |
| 占比 | **0.073 %** | |

代价可忽略，而不入库的代价很具体：没有表时整个 x86 前端不能用（规范表缺失则 `driver/x86-as.rkt` 一条指令也汇编不了，解码表缺失则 `driver/x86-disasm.rkt` 与 `test/x86/decode-*.rkt` 全部停在 SKIP），而重新生成需要网络、git 和一个 6.3 MB 的 XED 检出。因此两张表入库，`prepare-xed.sh check` 保证它们与固定版本一致。

AArch64 侧（`data/aarchmrs/`）相反：入库的是 5.1 MB 官方压缩包，生成物 200 MB 原始 JSON 不入库。那里上游有稳定的永久链接压缩包可以固定，而且生成物比源大；这里正相反（生成物 7 MB，上游没有可固定的压缩包），所以结论不同。

## 许可

XED 以 Apache License 2.0 分发，固定版本的 datafiles 逐文件带 9 个年份的版权行（实测 `grep -rh "Copyright (c)" datafiles | sort -u`：2016、2019–2026）。两张 `.rktd` 是这些 datafile 的转换形式（派生作品），所以：

- 许可全文随表入库：`LICENSE.xed-apache-2.0`（§4(a)：向接收者给出许可副本），其前言写出 datafiles 的全部版权年份 `Copyright (c) 2016, 2019-2026 Intel Corporation`（§4(c)：保留源里的版权声明，不是只保留其中一个年份）；
- 每张生成表的开头有归属注释（生成器、XED 版本与 commit、同一份版权年份与许可指向），由 `driver/x86-xed-checkout.rkt` 写出；年份不是手写的，`xed-copyright-years` 从 datafiles 的版权行里读出来，`prepare-xed.sh check` 再要求它与 `LICENSE.xed-apache-2.0` 前言一致，所以换 pin 时年份不会落在后面。`;` 注释对 `read` 是空白，不改变表怎么被读；
- 上游没有 `NOTICE` 文件，所以 §4(d) 无内容可带；
- 没有修改任何 XED 文件（§4(b) 的"修改声明"对应的是转换这一事实，写在表头的注释里）。

这不违反"不 vendor 外部代码"：入库的是数据的转换形式，与 `data/aarchmrs/` 的压缩包同类，没有外部源码进树。

## 表缺失时

是**环境问题**（检出不完整、或移了 pin 没再生成），既不是 rktasm 的缺陷，也不是对输入的诊断。`x86/util/data-file.rkt` 的 `exn:fail:x86-data` 表示这一类，驱动按它单独报：

```
rktasm/x86: the generated instruction table <path> is missing
  write it with:  sh x86/data/prepare-xed.sh regen
  (it is generated from the pinned Intel XED release and committed to the tree, ...)
```

路径上放的是目录（解包/拷贝失败留下的）时第一行写 `is a directory, not a file`；表目录被 `ASMP_X86_DATA` 搬走时写出命令也跟着变成 `XED_OUT=<那个目录> sh x86/data/prepare-xed.sh regen`，即消息给的命令总是写消息说缺的那个文件。配置数据（`config/` 的 `x86-abi.rktd`、`x86-assembler-names.rktd` 等）缺失是同一类环境问题，用同一个异常类型报，只是没有写它的命令（手写入库的数据）。

表在但读不出来（截断、损坏）仍按 rktasm 的内部错误报，措辞不变。

## 换版本前要知道的（实测）

v2026.08.23 与 v2026.11.29 两版表的实测差别（2026-12-25，本机 macOS arm64，racket 9.3.41）：

| 项 | v2026.08.23 | v2026.11.29 |
|---|---|---|
| `xed-x86.rktd` | 1933 iclass / 10 886 form | 1984 iclass / 11 135 form |
| `xed-decode.rktd` | 9130 指令 / 10 994 form / 264 非终结符 | 9380 / 11 243 / 265 |
| `regen-x86.sh check` | 25/25 逐字节相同 | 25/25 逐字节相同 |
| `test/x86/alloc-tests.rkt` | 全过 | 全过 |

即：这一次换版本没有改变任何已入库的内核 `.S`（**已验证**）。不能据此认为以后换版本也不会改——固定版本加 `check` 正是为了让这种变化暴露出来。
