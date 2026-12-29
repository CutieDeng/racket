# 评审 3 · 前端与输出 (F)

（子代理以文本返回，主持人照原样存档。）

对象: worktree `fix/rktasm-logical-imm` @ 435bc0f5de。复现文件在 `review3/front/` 下 (`t/`、`lit/`、`rel/`、`sx/`、`gw/`、`r2/`)。工具: `rk.sh` (GNU 与 Apple 输出交 llvm-mc 21 `-filetype=obj`, GNU 输出交 docker GNU as 2.42)、`bytecmp.sh` (与源直接交 llvm-mc 比 .text/.data/.rodata)、`relrun.sh`、`elfrun.sh` (docker `gcc -no-pie`)。对照树: `p-base`、`p-9e84`、`p-c9ba2a4117`、`p-cbfb09353b`。

条数: 阻断 3, 重要 8, 次要 11 (共 22)。

## 阻断
- F-1 [阻断] [引入:cbfb09353b] parser/util/gnu-parser.rkt:180-188 (parse-symbol-expression): 符号加数 `sym - a ± b` 按 `-(a ± b)` 算。数据指示静默出错: `.quad tbl - 8 + 16` 输出 `tbl-24` (应 +8), `.quad tbl - 4 - 4` 输出 `tbl` (应 -8), `.quad tbl - 2 + 1` 输出 `tbl-3`。两个汇编器都收输出, readobj 加数与源不同。指令位置的 AST 值同样错 (`(adrp x0 ext@PAGE-24)`、`(ldr x0 =ext-24)`), 但被校验拒掉 (误拒 13/13)。父提交 9e84c77323 对这三行都报 invalid symbol。文档 :572 "符号加减常数" 即这一形状。证据: t/add3.asm、lit/dat.asm、rel/chain.tsv。已验证
- F-2 [阻断] [既有; ed55fa199f 新输出的 .inst/.zero 受影响] parser/component/gnu-parser.rkt:29-30、parser/util/gnu-parser.rkt:1291-1294: 函数外的 `.text` 不产生段项, 其后的模块项留在前一个数据段, 其前的 `.p2align` 挪给下一个函数。t/sec4.asm 的 ELF 运行 SIGILL rc=132 (源直接运行输出 42)。ed55fa199f 的测试输入里 `.inst` 也落进 .data (.text 8 对 0xc, .data 0x1c 对 0x18), 测试只查子串。t/al1.asm: `.LK` 落在 .rodata+1, 16 字节对齐丢失。已验证。注: crash 需要函数外 text 里的代码 (`.inst` + `.L` 标号) 出现在数据段之后, 触发面窄。
- F-3 [阻断] [既有] parser/util/gnu-parser.rkt:623-635、codegen/util/emit.rkt:796-801: 字符串字面量经 Racket `read`/`write` 读写。`"\001\002\177"` 输出 `"\u0001..."`: llvm-mc 拒, GNU as 2.42 无警告写出 "u0001u0002u007F"。`"caf\303\251"` 输出 `"cafÃ©"`, 7 字节对 5 字节, 两者都收。`"\0end"` 输出 `\u0000`。基点相同。证据: lit/sa.asm、lit/sb.asm、lit/str.asm。已验证

## 重要
- F-4 [重要] [既有; 29bbe4bba3 追加输出的块同样受影响] codegen/util/emit.rkt:609-663、1663-1731: `--cfi` 线性跟踪, 没有 remember/restore_state。发射顺序排在结尾序列之后、仍在帧内的块拿到收帧后的 CFA。t/cfi7.asm: `bl g` 处 CFA=WSP (实为 W29+32)。C++ 异常穿过 f 时, docker ELF 挂住 rc=124, Apple SIGSEGV rc=139; 手工补 remember/restore_state 后输出 "caught 42"。t/cfi2.asm: 第二出口之后 CFA=WSP-80。已验证
- F-5 [重要] [既有] emit.rkt:614-620: CFI 不认 `addvl`。t/cfi3.asm (`.save fp, lr, z8`) 的 eh_frame 给 CFA=W29+16, 实为 W29+16+VL。lan-150 上异常穿过 f SIGSEGV rc=139; 去掉 z8 的对照输出 "caught 42"。已验证
- F-6 [重要] [引入:1d13d27d51] emit.rkt:1782-1784: Apple 输出总带 `.subsections_via_symbols`, 字面量池常量归最后一个函数的 atom。t/pool1.asm: `-dead_strip` 下 f 返回 0xa786c25d61f0200, `-order_file` 下返回 0x52800008910043fd, 应为 0x123456789a; 不带这两个选项时正确。已验证
- F-7 [重要] [既有, 与 R 相交] save-load.rkt:1117-1141: 帧总大小 ≥512 时仍折成 `ldp x29, x30, [sp], #total`; `.frame 8208` 还出 `sub sp, sp, #8240`。两个汇编器都拒 (`.frame 480/496/1024/8208`)。证据: t/fr*.asm、t/cfi4.asm。已验证
- F-8 [重要] [既有] parser/component/gnu-parser.rkt:73-89: `.balign`/`.p2align` 的填充值与最大跳过量被丢掉。lit/al2.asm: 填充 00 对 ff; `.p2align 4,,2` 使 `.byte 3` 落在 +0x10 对 +0x9, 段长 0x15 对 0xd。已验证
- F-9 [重要] [既有] local-refs.rkt:98-105、frontend-core.rkt:118: 数字标号按文件改名。两个输入文件各有数据段 `1:` 时输出两个 `__asmp_n1_0:`, llvm-mc 报 already defined。证据: t/two_a.asm、t/two_b.asm。已验证
- F-10 [重要] [既有; 评审 2 F-19 修得不全] emit.rkt:1715-1726 只收指令里的标号: 只被数据引用的代码块 (跳转表 `.quad 1b, 2b` / `.quad L1, L2`) 被删, 表引用未定义名, docker 链接报 undefined reference to `L1`。证据: t/num2.asm、t/num3.asm。已验证
- F-11 [重要] [引入:a09193fb6e] parser/component/frontend.rkt:17、gnu-writer.rkt:279-281: S 表达式 `(bl math.add-one)` 现在被拒, 因为校验文本里的名字没加引号。基点输出 `bl "math.add-one"`, llvm-mc 收。证据: sx/s2.d (HEAD rc=1, 基点 rc=0)。已验证

## 次要
- F-12 [次要] [既有; 067bd79adf 修评审 2 F-8 未全] emit.rkt:730-789: Apple 预检不查目标是否为汇编器局部标号。`b.eq`/`cbz`/`tbz` 到外部符号或同文件函数 (`b.eq g`), `adr`/LDR 字面量到非 L 符号, rktasm 都收, clang 拒。ELF 段规格原样进 Apple 输出 (`.rodata.cst16,"aM",...`)。证据: t/ap1-6.asm、t/ap_local.asm、t/reg.asm、t/sec5.asm。已验证
- F-13 [次要] [引入:29bbe4bba3] local-refs.rkt:96,125: 模块级数据段的数字标号被函数引用时报 "目标在另一个函数里", 两个汇编器都收; 基点也拒但原因不同。证据: t/num1.asm、t/num4.asm。已验证
- F-14 [次要] [既有] gnu-parser.rkt:697-701: `.section .text.hot`、`.text.*`、`__TEXT,__text` 被当数据段, 其中的函数报 "指令在函数定义外"; 函数总输出到 `.text`。证据: t/sec1.asm。已验证
- F-15 [次要] [既有] control-flow.rkt:680 `[else b]`: 函数外的 `.save`、`.frame`、`.inline`、`.call`、`.restore` 静默丢掉。证据: t/top1.asm。已验证
- F-16 [次要] [既有] emit.rkt:596-599: `--cfi` 对保存的 d8–d15 (`stp q8, q9`) 不出规则。证据: t/cfi5.asm。缺规则已验证; 异常场景下的值错误为推断。
- F-17 [次要] [既有; 评审 2 F-10 推断已证实] gnu-parser.rkt:168-176: `bl "."` 输出 `bl Lf$__asmp_at1` (静默调自己); `bl "1f"` 按数字标号处理; `.quad "foo bar"` 被当字符串拒。证据: t/q1.asm。已验证
- F-18 [次要] gnu-writer.rkt:77-112、279-281、364-368: 构造器写法回读失败时只给笼统报错。`lab` 用于 adrp 报 "reparse mismatch"; `mem` 不收标号偏移; 构造的 `label+4`/`(lab ".")` 报 "count mismatch", 不是 ac1a4d2a08 说的 "合成标号写不回"; 寄存器形和带 `-`/空格的名字不加引号; `.asmp.function` 带 `abi=` 写不出。都 fail-fast。证据: gw/gw1.rkt。已验证
- F-19 [次要] [引入:a09193fb6e] 提交说明 "every S-expression test source passes" 不成立: test/avl-native/avl-combined.d 现在被拒 (`dup z.D, w`), 基点 rc=0。拒本身符合验收规则, 但 run-test.sh 第一步失败。证据: sx/。已验证
- F-20 [次要] [既有] emit.rkt:1557-1572、1206-1214: ELF 输出没有 `.type`/`.size`, f 为 NOTYPE、size 0; `L<f>$x` 是普通局部符号, objdump/perf 把函数切成多段。证据: t/inl1.gnu.o。已验证
- F-21 [次要] [既有] `add x0, x0, :lo12: ext` (冒号后有空格) 误拒 (clang 与 gas 2.47 都收); `.quad tbl+-4` 误拒。证据: rel/res.tsv、rel/sp.tsv。已验证
- F-22 [次要] [既有] emit.rkt:1277-1291: `--debug-reg-map` 把 `d.t` 和 `z.zz` 都写成 `-> q0`, 与文档 "保留视图" 不符。证据: t/dbg2.asm。已验证

## 已核实成立的修复 (抽查)
- cbfb09353b: v23 共 50 行, 父提交误拒 33, HEAD 0 不一致。46 行字面量/表达式汇编后 .text 与源逐字节相同。
- 9e84c77323: n2 共 35 行, 父提交 c9ba2a4117 不一致 18 (误收 3、误拒 15), HEAD 0。数据字面量 .rodata 与源相同。
- 1d13d27d51: pool 共 64 行, 父提交误拒 52, HEAD 0。ELF `=tbl+8` 在 PIE 与 no-pie 下都运行正确 (22)。
- ed55fa199f: 函数中途的表, Apple 与 ELF 运行都返回 28。
- 29bbe4bba3: `@PAGE` 用在 5 种非 adrp 位置都拒, 小写 `@pageoff` 收, `adrp x0, .` 与源相同, `1F` 拒, `__asmp_` 名拒。
- 067bd79adf: 加数 8388607 汇编并链接通过, 8388608 拒且带行号。
- ELF 重定位: 33 行 .text 与重定位与源逐字节相同, GNU as 2.42 全收。
- e19cf3ad7e: 单出口 `.frame 32` 加 `.alloca` 时 CFA 为 W29+48, 正确; 形参搬运在建帧之后。
- 10127fcfbe: 被 `adr` 引用的 helper 照常输出。
- 1efa4f2783: `cbz x0, b1` 被拒。
- 3a88cb78f3: bc.cond、CB<cc>、`retaasppc` 的输出与改名正确。
- ae5ec93f42: 22 个非 x86 文件与说明一致。
- inline 的 ret/.return 与返回 move: 本机运行结果正确。

未覆盖: 各提交 "父提交上失败 n/m" 的测试计数; ASMP_SCHED=1 下的 CFI; Apple `-g` 的实际断点。
