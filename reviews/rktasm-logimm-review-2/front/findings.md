# 评审 2 · 前端/符号表达式/重定位输出 (评审员回复整理; T = scratchpad/review2/front/t/)

21 条: 阻断 4、重要 5、次要 12。F-1..F-15 本轮引入或经新写法可达; F-16..F-21 基点既有。

## 本轮
- F-1 阻断 gnu-parser.rkt:152 (parse-data-value:618): `.quad 2f+8` 被 string->number 读成浮点 2.0e8 → `.8byte 200000000.0`; llvm-mc/Apple clang 静默按 double 位模式汇编, GNU as 拒。一般性缺陷 (`.quad 1e3`→1000.0) 基点就有, 数字局部标号让 Nf+M 成为自然写法。T/t38.asm。
- F-2 阻断 local-refs.rkt:120-131 function-ranges 不看 section 切换, first-ins-from (148/189) 跳过数据: GNU 风格函数未用 .size 收尾, 中途切 .rodata 定义 tbl: 再回 .text, tbl 被当函数内标号, adrp/add tbl+8 改写到代码上的合成标号, 表被丢。本机运行: Apple 输出返回 0xd65f03c091000c06 (指令编码), clang 直接汇编同源返回 28。T/t29.asm、T/run2/。
- F-3 重要 local-refs.rkt:189 label+N 标号到首条指令之间不检查: .word/.p2align/.save/.inline/.call/.section 静默跳过 (设计说应报错); .word 时与 GNU as 结果不同; .-N 方向检查了, 两方向不一致。T/t1, t1b, t1c, t11。
- F-4 重要 codegen/util/emit.rkt:708-722 Apple 负加数: @PAGE-N、@PAGEOFF-N、b sym-N clang 汇编过但 ld 全拒 (r_type=15 … 24 位加数溢出到相邻字段); ≥2^23 clang 报 "addend too big" 且无行号。文档 "汇编得过" 只验证了汇编未验证链接。正加数链接运行正确 (11/12/42)。T/run1/。
- F-5 次要 normalize.rkt:59-75 sym@PAGE 校验前改成裸 sym 且 PAGE 的 GNU 前缀为空 → ldr/adr/cbz/b/bl 带 sym@PAGE 通过校验, ELF 输出静默丢重定位; 数据指示不校验: `.quad sym@PAGE+8`→sym+8, `.quad :lo12:sym` 原样 (两者都拒); 小写 @pageoff 被拒而 clang 收。T/t24*, t33。
- F-6 次要 数字标号与 . 不一致: `adrp x0, .`/`adrp x0, 1f` 没得 PAGE → Apple 输出 clang 拒 (gnu-parser.rkt:551); `:lo12:1f`、`1f + 4` 校验拒而两者收 (match.rkt:128-130); `1F`/`1B` 收而两者拒。
- F-7 次要 component/emit.rkt:249 "移位前写 #" 只在 GNU; Apple `add x0, x0, _sym@PAGEOFF, LSL #12` clang 拒, 加 # 才过。
- F-8 次要 Apple 预检只管加数: `ldr x, :got:sym` 成 LDR 字面量 @GOTPAGE; adr/ldr 字面量到外部符号、`b.eq ext+4` 都没拦, clang 全拒。
- F-9 次要 合成名 __asmp_at<k>、__asmp_n<k>_<j> 未保留: 用户同名标号时分支目标静默改变 (T/t5); 重复标号一般不检测 (T/t6, 基点就有)。
- F-10 次要 引号名: `bl "x0"` 输出裸 `bl x0` (llvm-mc 拒); 含 []{}! 的名字读成 ast-form, Apple 输出缺 _ 前缀引用错符号 (nm: U a{b); "1f"、"." 会被当局部引用 (推断)。
- F-11 次要 `bl math.add-1` 的 -1 读成加数, 报错指 math.add 或 "另一个函数里的位置"。
- F-12 次要 gnu-writer 不能往返 adrp (读回成 PAGE)、数字标号、. (zz/w1.rkt); 现有生成器不用, 潜在。
- F-13 次要 报错不准/泄漏内部文本: 显示合成名 (cbz x0 __asmp_at1)、跨函数 1b 报未定义标号 __asmp_n1_0; 顶层 `1:` 报 "function '1' 名字非法"; `sym@PAGE+bad` 报 "invalid symbol: x+bad" (内部 x 前缀); 越过 .word 报 ".byte4 字节数定不下" (.word 是 4 字节)。
- F-14 次要 输出阶段的 Apple 报错没有文件与行号。
- F-15 次要 `ld2 {v0.S, V1.s}[1]` 输出 `{ v0.S, v1.s }` llvm-mc 拒 (mismatched register size suffix), 输入本身 llvm-mc 也拒。

## 基点既有
- F-16 阻断 函数内数据指示被静默丢弃: .inst/.word/.quad/.byte (control-flow.rkt, T/t2)。
- F-17 阻断 .zero/.space/.balign/.fill/.skip 被静默忽略, 改变数据布局 (component/gnu-parser.rkt:161-165, T/t26)。
- F-18 重要 `;` 当注释, GNU as 里是语句分隔, 同行第二条指令丢失 (T/t17; 评审 1 记为范围外, 未修)。
- F-19 重要 只经 adr 到达的块被删, 留下未定义标号: `adr x1, 1f; br x1`、`adr x1, .+12` (T/t36*), 代码位置未定位。
- F-20 次要 只用于内联的 .function 在无 bl 调用时从输出丢掉, 即使 adrp/adr/b 引用它 → 未定义符号 (driver/as.rkt:564, T/t42)。
- F-21 重要 (仅 sexp 前端) `z0*4@2.D` 输出 z0.D 而校验用 z2 (emit.rkt:682 vs print.rkt:92)。

## 评审 1 核对
R3-6 已修; R3-8 已修 (报错前缀仍是 sexp 形式); R3-9 已修 ({ z0.d - z1.d } llvm-mc 收); R3-10 下标已修 (adrp/数字标号/. 的往返缺口见 F-12)。

## 已核对无问题
只有指令与标号时 .±N、b .、label+N、1f/1b 改写正确; 两次 .inline 展开标号分别改名; 加数经 .inline/.call 保住; .for、同行两标号、--sched 正常; ELF 重定位类型与加数正确, GNU as 2.42 与 llvm-mc 收; ELF 专有修饰 15 种抽样正确; 大写寄存器; sysreg 表 1515 项与 llvm-mc 认得的全部一致 (mrs 1125、msr 881, 0 不一致); msr 立即数形式不翻; 读写方向错拒; `.size f, .-f` 仍收尾。
未覆盖: function-clone 只在测试里调用, 未端到端跑; 调度只查了不崩与输出一致。
