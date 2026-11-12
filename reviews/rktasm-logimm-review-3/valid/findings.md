# 评审 3 · 维度 V：校验与 MRS 语法

（子代理以文本返回，主持人照原样存档。`V/` = `scratchpad/review3/valid/`。）

对象：worktree `racket-fix-rktasm-logimm` @ 435bc0f5de（下文路径相对 `racket/src/rktasm`）。

判据：clang 21.1.8（`llvm-mc -filetype=obj`）且 GNU as 2.42（docker `oegcc12pr416`）都收才算合法；GNU as 报 "selected processor does not support" 或 "unknown mnemonic" 按收；用 GNU as 2.47 与 llvm 23.1.5 交叉。

工具（`V/` 下）：`o3.sh`（三方对拍，内部调用 `oracle3u.sh`，容器内临时文件按 PID 取名）；`judge-prog.sh`（多行程序：输入先交两个汇编器，再用进程内 `assemble` 走默认路径，输出再交两个汇编器）；`e2e.rkt`（单行汇编并取输出）；父提交树在 `V/trees/<hash>/`，各自编译。

条数：18 条，阻断 2、重要 3、次要 13。

## 阻断

- **V-1 [阻断] [引入:9e84c77323]** `parser/util/gnu-parser.rkt:139-151`、`grammar/util/normalize.rkt:103`
  - `parse-number-token` 先走 `parse-gnu-integer`，`:509` 的 `parse-real-token` 轮不到；`rewrite-integers` 不分上下文。浮点立即数位置上以 0 开头的十进制整数被当八进制。
  - `fmov d0/s0/h0/z0.d …, #010`、`fmov v0.4s, #020` 两个汇编器都收、都按十进制读成 10.0、20.0；rktasm 输出 `fmov d0, #8`、`fmov v0.4s, #16`，静默改值。`#017` 输出 15（应 17），`#031` 输出 25（应 31），`#-010` 输出 −8（应 −10）。父提交 c9ba2a4117 输出 `#10`，正确。
  - 证据：`V/fpoct/f.asm`、`V/fpoct/main.c`；`V/fpoct/run.txt`：rktasm 输出 `f()=8 g()[0]=16`，clang 直接汇编源得 `f()=10 g()[0]=20`；GNU as 2.42 的 objdump 也是 1.0e+01、2.0e+01；`V/p/p11.e2e.tsv`；二分记录 `V/claims/oct.*.tsv`。已验证

- **V-2 [阻断] [既有，跨维度：前端/发射]** `codegen/util/emit.rkt:1200-1214`（`make-local-label`；根因具体位置为推断）
  - 函数用普通标号定义（`.globl g` + `g:`）时，体内对自身名字的引用被改名成 `Lg$g`，而 `Lg$g:` 从不输出。递归 `bl fact` 输出 `bl Lfact$fact`：Apple 输出 clang 报 "assembler local symbol not defined"；ELF 输出汇编得过，`U Lg$g` 未定义，链接失败。同样受影响：`b g`、`adrp/add :lo12:g`、`adr x2, g`、`ldr x0, =f`（含 1d13d27d51 新加的字面量池）。`.asmp.function` 写法不受影响。基点 322f40aa8a 同样出错。
  - 证据：`V/pool/self4.asm`（递归阶乘）、`self2.asm`、`self.asm`、`self.txt`、`self2.base.s`。已验证

## 重要

- **V-3 [重要] [引入:cbfb09353b（空格写法）；2422c783c9 起未覆盖 `+4` 写法]** `parser/util/gnu-parser.rkt:293`、`grammar/util/names.rkt:113`
  - `modifier-pieces` 把 `lsl + 4` 切成"关键字 + 量"；`keyword-labels` 只改回不带量的移位/扩展。两个汇编器都收、rktasm 输出 `b LSL #4` / `adr x0, MUL #4`（两者都拒）的写法：`b lsl + 4`、`b lsl +4`、`b lsl - 4`、`b.eq lsl + 4`、`adr x0, lsl + 4`、`b msl + 4`、`b mul + 4`、`adr x0, mul + 4`、`cbz x0, mul + 4`、`b uxtw + 4`、`b LSL + 4`。`prfm pldl1keep, sxtx + 4` 报"未定义的标签 'pldl1keep'"。不带空格的 `lsl+4` 正确。
  - 证据：`V/lab/lab2.res.tsv`（143 个程序，6 例）、`lab3.res.tsv`（19 个程序，11 例）、二分记录 `lab4.<hash>.tsv`。已验证

- **V-4 [重要] [引入:9e84c77323 / cbfb09353b / ee1a2a015a / c9ba2a4117]** `grammar/util/normalize.rkt:103-117,129`、`parser/util/gnu-parser.rkt:139-151`
  - 整数换写（十六进制、二进制、表达式、`#+N`、`#-0`、`#0x0`）不看操作数是不是浮点立即数。260 行探测里 rktasm 误收 37 行：`fmov d0, #(1)`、`#0b1`、`fmov z0.s, #-0`、`#(0)`、`#0b0`、`#~-1`、`fsub z0.d, p0/m, z0.d, #0x1`、`fmaxnm … #0x0`、`fcmeq v0.4s, v1.4s, #(0)` / `#-0`。输出写成十进制，两者都收输出，但值由 rktasm 自选：`fmov d0, #0x1` 只有 clang 收，clang 按 imm8 编码读成 2.125（`1e603000`），rktasm 输出 `#1`（1.0）；`fmov d0, #0x10` clang 读成 4.0，rktasm 输出 16.0。归为重要：唯一收下这行的参考汇编器给出另一个值，rktasm 不提示。
  - 证据：`V/p/p7.oracle.tsv`、`p6.e2e.tsv`、`p8.e2e.tsv`；二分记录 `V/claims/fp.*.txt`、`m2.*.txt`。已验证

- **V-5 [重要] [引入:a09193fb6e]** `parser/util/gnu-writer.rkt:278`、`grammar/util/normalize.rkt:109`
  - S 表达式里的 Racket 有理数被写成 `#3/2`，校验时按整数除法得 1，校验通过。`(fmov d0 3/2)` 输出 `fmov d0, #3/2`，clang 与 GNU as 都拒；`(ldr x0 (x1 17/2))` 输出 `[x1, #17/2]`，汇编器得 8。写法罕见；按"误收输出两者都拒"归重要。
  - 证据：`V/sx/r1.s`、`V/sx/r2.s`。已验证

## 次要

- **V-6 [次要] [引入:1efa4f2783]** `grammar/util/names.rkt:84-111`：提交说明 "clang rejects these" 只对部分位置成立。两个汇编器都收、rktasm 拒（98 个程序）：ADR/ADRP 的标号取任何寄存器名；z1、p1、pn8、p0.b、z0.d 在全部 13 种标号位置。`test/gnu-frontend-test.rkt` 把两者都收的 `adr x1, d2` 定为应报错。反向漏查：zt0、nzcv、vgx2 在 b/cbz/tbz 等标号位置 clang 拒、rktasm 收（30 个程序，改名后输出能汇编）。报错文本把 sp 写成 "xsp"。证据：`V/lab/lab1.res.tsv`（819 个程序）、`V/lab/v5.oracle.tsv`。已验证
- **V-7 [次要] [引入:cbfb09353b；不写 `#` 的部分既有]** clang 拒、GNU as 收、rktasm 收，输出写字面量两者都收：`add x0, x1, #1, lsl #(6*2)`、`mov z0.h, #1, lsl #(8)`、`dsb #(16)`、`cntb x0, all, mul 4`（及 15 个 SVE 计数助记符的 `mul 1`）、`adds w0, w2, -2, lsl 12`。文档 §31 的"`lsl #(63-5)` 两者都收"只对移位寄存器形式成立。证据：`V/p/p10.*`、`V/fuzz3/f3.mm2.txt`。已验证
- **V-8 [次要] [既有；9266886c63 修得不全]** `syntax/util/constraint.rkt:319-324`：写明 `lsl #0` 时 256 的倍数两者都收、rktasm 拒：`uqadd z31.d, z31.d, #65280, lsl #0`、`add z0.h, z0.h, #256, lsl #0`、`sub z0.d, z0.d, #65280, LSL #0`。v7 夹具里带 `lsl #0` 的只有值为 1 的 5 行。§25 的规则"写了移位时值 [0, 255]"与实测不符。证据：`V/p/p14.oracle.tsv`。已验证
- **V-9 [次要] [既有]** 用 64 位补码写的负数，两者都收、rktasm 拒：`dup z0.b, #0xffffffffffffffff`、`dup z0.h, #0xffffffffffffff00`、`cpy …`、`mul z0.h, z0.h, #0xffffffffffffffff`、`smax …`、`cmp w0, #0xffffffffffffffff`。证据：`V/p/p2.oracle.tsv`（1440 行里 8 行，全属此类）、`p3.oracle.tsv`。已验证
- **V-10 [次要] [既有；c9ba2a4117 未覆盖]** 两者都收、rktasm 拒：SVE 单表 TBL 不写花括号 `tbl z0.b, z1.b, z2.b`（.b/.h/.s/.d 共 4 行）；predicate-as-counter 别名 `ldr/str pn0, [x0]`、`mov pn0.b, pn0.b`、`pfalse pn15.b`（GNU as 2.42 收，不是 LLVM 专有）。证据：`V/p/p5.oracle.tsv`、`V/corpus/llvm.mm.txt`。已验证
- **V-11 [次要] [引入:ee1a2a015a]** `grammar/util/normalize.rkt:129`：`#0x0 → #0` 换写不看位置。无偏移内存操作数写成 `[Xn, #0x0]` 时 GNU as 拒、rktasm 收：`ldapr`、`ldaprh`、`ldxr`、`ldar`、`stlr`、`ldaxp`、`stlxrh`。`fmaxnm z0.h, p0/m, z0.h, #0x0`：clang 拒、rktasm 收。输出写成 `#0` 两者都收。父提交 067bd79adf 拒这些行。证据：`V/p/p14.oracle.tsv`、`p15.e2e.tsv`。已验证
- **V-12 [次要] [既有]** LLVM 列为已退役的 19 个系统寄存器名（mpamvidcr_el2、tpmin0_el0 等），clang 21/23、GNU as 2.42/2.47 四者都拒；rktasm 收下并写成结构式（`S3_3_C2_C2_4`）。证据：`V/retired/r.e2e.tsv`。已验证
- **V-13 [次要] [引入:1de6a7b8ef]** `grammar/util/check.rkt:221-224`：`<Cm>` 按字符串比对，`sysp #0, c8, c07, #0, x0, x1` 两者都收、rktasm 拒。父提交收。证据：`V/p/p12.oracle.tsv`。已验证
- **V-14 [次要] [既有]** 浮点写法两者都收、rktasm 拒：不带小数点的指数 `fmov s0, #1e1`（报"解析器尚不支持"）；带指数的 SVE `<const>`：`fsub … #0.5e0`、`fmov z0.s, #0.0e0`；不写 `#` 且带尾随 0：`fmax z0.h, p0/m, z0.h, 0.000000000000000`。已验证
- **V-15 [次要] [引入:1d13d27d51]** `grammar/util/literal-pool.rkt:52`：`ldr x0, ="quoted sym"` 两者都收、rktasm 拒。`ldr x0, =-0x8000000000000001`：clang 收（回绕成 0x7fff…）、GNU as 收（警告），rktasm 拒，报错还写"(clang 拒)"，与实测不符。证据：`V/pool/pl.res.tsv`、`V/pool/neg.s`。已验证
- **V-16 [次要] [既有]** 常量表达式没覆盖的位置，两者都收、rktasm 拒：下标里的表达式 `mov v0.s[1+1], w0`、`ld1 {v0.s}[1+1], [x0]`；不写 `#` 的偏移表达式 `ldr x0, [x1, 2*4]`、`[x1, (8)]`；字符转义 `#'\n'`；`mov x0, #[1]`。证据：`V/p/p9.oracle.tsv`。已验证
- **V-17 [次要]** 报错文本：(a) S 表达式 `(mov x0 1e3)` 报出内部 `format` 异常原文；(b) 整数 PC 偏移的区间里有 `.inst` 时报"区间里有 ?"（`parser/util/local-refs.rkt:71-82`）；(c) `b lsl+(2*2)` 的报错里出现合成名 `__asmp_at1`；(d) V-3 的"未定义的标签 'pldl1keep'"、(e) V-6 的 "xsp"、(f) V-15 的"(clang 拒)"。已验证
- **V-18 [次要] [引入:ee1a2a015a]** `test/validation-oracle-test.rkt:29` 注释写"zr 167 行（两个汇编器都收、rktasm 拒）"。在父提交 067bd79adf 上复跑：167 = 误拒 149 + 误收 18（`casp … [xzr]`、`ld64b xzr`、`stxr wzr, wzr…` 一类）。总数对，括号里的定性不对。证据：`V/claims/zr.parent.txt`。已验证

## 已核实成立的修复

- 夹具"父提交上不一致"的数字在各父提交上逐项复跑全部吻合，HEAD 上全 0：v7（3506f07942）31/70；v19（2422c783c9）8/8；v21（be77506808）0/19；v20（db41d34f39）0/356；n2（c9ba2a4117）3/15；v23（9e84c77323）0/33；pool（cbfb09353b）0/52；v18（b5763a888e）3/0；zr（067bd79adf）18/149（共 167）；v10（067bd79adf）0/191；relocation-elf（df7368bc01）162/33（共 195）。
- 夹具判定重跑：relocation-elf 随机 60 行、validation-oracle 随机 60 行（每个标签至少 3 行）、Apple 随机 16 行（clang+ld），判定都与记录一致；仅有的差别来自单行测试里的外部标号，不是夹具错误。
- LLVM 语料 43,062 行在 HEAD 复跑：rktasm 收而"clang 且 gas"不成立的 3,218 行；逐行走默认路径汇编 3,211 行出输出，clang 21 全收；GNU as 2.42 拒其中 1,853 行，GNU as 2.47 收其中 1,851 行，剩 2 行是 `msr PM`（§12 已记）。
- `.inst`：语料里 357 行写成 `.inst`；353 行与 llvm 23 逐位相同，另 4 行与 llvm 23（加 +sve2p3 等特性）及 GNU as 2.47 相同。Apple 输出用 `;` 作注释前缀，汇编正确。
- 整数 PC 偏移：24 个程序，合成标号位置全部正确。`0b`/`0f` 与数字标号：26 个程序，0 不一致。
- 变异探测（语料中三方都收的行）：立即数变异 4000 行 4 行不一致（都是按设计拒）；寄存器号与元素变异 5000 行 1 行（GNU as 2.42 缺特性）；写法变异 5000 行 27 行，已归入 V-7、V-8、V-11、V-14。
- 其他专项：名字大小写 111 行 0 不一致（STSHH 按 GNU as 2.47）；LSL 量 36 行 0；SVE 立即数 1440 行只剩 V-9 的 8 行；矩阵外的重定位位置 385 行只剩 6 行是 §14 已记的（clang 拒不写 `#` 的 `:mod:sym, lsl #12`，rktasm 收、输出补 `#`）。
- S 表达式：评审 2 V-4 的 4 例现在都报错。

## 工具备注

`v6/oracle3.sh` 在容器里用固定的 `/tmp/o3.*` 文件名，几个评审员同时跑会互相覆盖结果。本维度改用文件名带 PID 的 `V/oracle3u.sh`。
