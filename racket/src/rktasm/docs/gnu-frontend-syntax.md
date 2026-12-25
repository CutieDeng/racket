# GNU 输入前端简明说明

本文说明 `asmp` 的 GNU 风格输入前端。它不是完整替代 GNU as 的前端，而是一个面向 AArch64 函数体的传统汇编语法入口：GNU 文本会被解析成和 S-expression 前端相同的 AST，然后进入同一套指令验证、CFG、寄存器分配、标签验证和代码生成管线。

## 启动方式

```bash
# 显式使用 GNU 输入语法
racket cli/as.rkt --gnu-input -o out.s input.asm

# 根据扩展名自动识别 .s/.asm 为 GNU 输入
racket cli/as.rkt --input-syntax auto -o out.s input.asm

# GNU 输入，Apple/Mach-O 输出
racket cli/as.rkt --gnu-input --apple -o out.s input.asm
```

`--unknown-instructions inst|text|error`：两个参考汇编器（clang 21、GNU as 2.42）都不认识的指令（`syntax/data/reference-unknown.rktd`）默认写成 `.inst 0x<指令字> // 原指令`，`text` 原样输出，`error` 报错；带标号的写不成 `.inst`，报错（评审 2 V-11，见 mrs-grammar-validator.md §24）。

`--gnu` / `--apple` 控制输出语法；`--gnu-input` / `--input-syntax` 控制输入语法。两者是不同概念。输入语法默认按扩展名（`--input-syntax auto`）：`.s`、`.asm` 为 GNU，其余（`.d`）为 S 表达式；原先默认 S 表达式，`.asm` 不加 `--gnu-input` 会被当 S 表达式读（评审 2 V-4）。`assemble` 的 `#:input-syntax` 默认同样是 `'auto`。

如果在 macOS 本机汇编时看到下面这类错误：

```text
error: unexpected token in '.section' directive
.section .rodata
                ^
```

通常说明把 GNU/ELF 输出喂给了 Apple/Mach-O assembler。修正方式是二选一：

```bash
# 目标是 macOS/Mach-O：生成 Apple 输出
racket cli/as.rkt --gnu-input --apple -o out.s input.asm
clang -target arm64-apple-macos11 -c out.s -o out.o

# 目标是 Linux/ELF：保留 GNU 输出，并使用 AArch64 Linux 工具链
racket cli/as.rkt --gnu-input --gnu -o out.s input.asm
clang -target aarch64-linux-gnu -c out.s -o out.o
```

## 函数与标签

支持传统函数标记：

```asm
.text
.globl add1
.type add1, %function
add1:
  add x0, x0, #1
  ret
.size add1, .-add1
```

也支持项目扩展的托管函数声明，适合使用虚拟寄存器和寄存器分配：

```asm
.asmp.function add1 abi=aapcs64 export
add1:
  mov x.tmp, x0
  add x0, x.tmp, #1
  ret
.asmp.end_function
```

新的推荐写法是 `.function ... .end`。它不需要 `abi=...`，`export` 可选；签名描述托管调用接口，`.end` 只结束结构，不自动生成 `ret`：

```asm
.function math.add-one export (
  inout: x.value
)
entry:
  add x.value, x.value, #1
  ret
.end
```

`export` 函数默认记录 public ABI profile `c-aapcs64`；如果边界不是默认 C/AAPCS64 形态，可以显式写：

```asm
.function crypto.deflate.raw-fixed export profile=apple-c-arm64 ()
entry:
  ret
.end
```

当前 MVP 会把 `profile=<name>` 归一化成 CFG metadata `public-abi-profile`，并把该函数标记为 public ABI root。已知 profile 包括 `c-aapcs64`、`apple-c-arm64`、`linux-syscall`、`kernel-aarch64`、`jit-private`、`project-abi`。`profile=...` 必须和 `export` 一起使用。CFG stage 已经会检查显式 C-like public profile 上明显错误的 private ABI，例如 `export profile=c-aapcs64 abi=fast20`。`c-aapcs64` / `apple-c-arm64` 的托管签名 lowering 会把 `in` / `inout` 映射到参数寄存器，把单路 `out` / `inout` 映射到返回寄存器。函数入口输入现在用 direct live-in move 加内部干涉约束表示，避免全量入口 snapshot；这些约束只给 regalloc 消费，不输出到最终汇编。非 C-like profile 的完整 checker 和 profile-specific lowering 仍是后续工作。

`export` 表示函数必须作为独立符号输出，并默认写 `.globl`。库边界还可以单独控制链接可见性和头文件暴露：

```asm
.function deflate_fixed_chain_aarch64_asm export profile=c-aapcs64 visibility=hidden no-header ()
entry:
  ret
.end
```

`visibility=hidden` 在 GNU 输出中生成 `.hidden symbol`，在 Apple 输出中生成 `.private_extern _symbol`；`visibility=local` 保留函数体但不写 `.globl`。`header` / `no-header` 只影响 `--public-c-header`，不影响函数是否输出或能否被同一构建图里的 `.call` / `bl` 引用。为兼容旧代码，未显式写 `header` / `no-header` 的 C-like public root 仍会参与 header 生成；内部 raw 内核应显式写 `no-header`。

`noreturn` 声明函数的最后一项不返回（调用不返回的函数、退出进程的系统调用）。声明的函数须以 `ret`、无条件跳转或 `brk`/`udf` 结束，否则是错误；`noreturn` 免去这项检查（`docs/abi-contract.md`“函数的末尾”）。只被 `.inline` 展开、不单独输出的模板不查，体的末尾可以不写 `.return`。

`weak` 或 `binding=weak` 可以把 exported 函数作为链接期默认实现输出。GNU 输出 `.weak symbol`；Apple/Mach-O 输出 `.weak_definition _symbol`、`.globl _symbol`，并在模块末尾输出 `.subsections_via_symbols`，这样单独链接时 C 对象能解析该符号，和强定义一起链接时强定义可以覆盖它。这个能力适合 deflate 这类库的 build-time default entry：实验版本可以提供 weak `asmp_deflate_raw_*`，最终构建或基准对比中再由强符号选择真正默认实现。

`c-aapcs64`、`apple-c-arm64`、`linux-syscall`、`kernel-aarch64` 目前只允许 ordinary entry ABI：未写 `abi`、`abi=aapcs64`、`abi=arm64`、`abi=leaf`、`abi=naked`。`jit-private` 和 `project-abi` 则必须显式写 `abi=<name>`，因为外部调用者要知道它承诺的是哪套项目私有约定：

```asm
.function engine.plugin.entry export profile=project-abi abi=engine-fast ()
entry:
  ret
.end
```

函数自身不需要为了使用虚拟寄存器而声明 ABI；未声明时会使用内建 AArch64 分配策略。内部优化 ABI 仍优先使用 `.call abi=<name>` 或 IPA call-convention clone 机制表达，不应该混同 public profile。

构建时可以额外导出 public ABI manifest：

```bash
racket cli/as.rkt --gnu-input --public-abi-manifest public-abi.rktd input.asm
```

manifest 是可读写的 Racket datum，记录所有 exported public root 的 concrete symbol、logical name、profile、link binding、显式 `abi` 和源码位置。后续 header/manifest 生成、dispatcher、debug/profile 归并都应优先消费这个边界清单，而不是扫描最终汇编文本。

对于简单 C-like public root，也可以直接生成 C header：

```bash
racket cli/as.rkt --gnu-input --public-c-header asmp_public.h input.asm
```

当前 header MVP 只为 `c-aapcs64` / `apple-c-arm64`、未写 `no-header`、且带非空托管 `.function` 签名的导出函数生成原型。`in` 参数成为 C value 参数，单个 `out` 或 `inout` 成为返回值；多输出、SVE/predicate、无托管签名的低层入口会被跳过并写入注释。显式 `no-header` 的入口会被完全省略，不在头文件注释里暴露内部符号名。符号名如果不是合法 C identifier，会生成 sanitised C 名并使用 `__asm__("real.symbol")` 绑定真实汇编符号。

外部调用可以单独声明 call ABI：

```asm
.asmp.extern puts abi=aapcs64
```

属性：`abi=<名字>`；`func`（默认）或 `var`，也可写 `kind=func`、`kind=var`；`noreturn` 声明调用它不返回（`abort`、`exit`），`noreturn=false` 与不写相同。函数定义在本次构建里时看定义自己的 `noreturn`，这里的声明不起作用，两者矛盾时警告（因此报错时附在错误后面）。声明之后，函数可以以 `bl` 它结尾，返回地址的检查不算它之后的代码，尾调用它不报警告。不认识的属性报错（原先静默忽略，写了 `noreturn` 没有作用）。

```asm
.asmp.extern abort abi=aapcs64, noreturn
```

如果外部调用没有单独 ABI，未知调用会按内建 AAPCS64 scratch 集保守处理。`--default-abi <name>` 仍可作为兼容选项，影响未指定 ABI 的未知/动态调用以及旧式函数 ABI 选择。

## 内联模板

`.function` 定义一个带签名的代码块（不写参数表的 `.function NAME [属性]` 是没有签名的函数，与 `.asmp.function` 一样按 ABI 的参数与返回寄存器保守处理；`.call` 的目标须有签名，对它用 `.call` 报 `.call target has no .function signature`，调用它写 `bl`；`.inline` 它不能带绑定（`.inline f (x.r=x.q)` 报「目标没有签名」，原先对 `.asmp.function` 是把绑定丢掉）；空表 `()` 是声明没有入参与返回）；调用点用 `.inline` 时展开函数体，用 `.call` 时生成 `bl target`。模板体应该优先使用虚拟寄存器表达输入、输出和状态；没有写进签名的虚拟寄存器会被当作 inline 实例内部临时量，每次展开时自动改名，不需要在调用点手动绑定。旧 `.inline-function` 仍可解析为兼容写法，但不再是推荐语法。

没有导出、只被 `.inline` 展开的 `.function` 不单独输出；但只要有指令或数据按符号引用它（`b`、`bl`、`adr`、`adrp`、`:lo12:`、`.quad`），就按函数输出（原先只看 `bl`，被 `adr`/`adrp`/`b` 引用时也省略，目标文件里成了未定义符号；评审 2 F-20）。`.inline-function` 只能展开，没有调用约定与入口，被按符号引用时报错。

```asm
.function flush8 (inout: x.out, x.bits, w.count)
entry:
loop:
  cmp w.count, #8
  b.lt done
  strb w.bits, [x.out]
  add x.out, x.out, #1
  ubfm x.bits, x.bits, #8, #63
  sub w.count, w.count, #8
  b loop
done:
  .return
.end

.function caller export ()
entry:
  mov x.out, x0
  mov x.bits, #0
  mov w.count, #0
  .inline flush8 (x.out=x.out, x.bits=x.bits, w.count=w.count)
  ret
.end
```

`.inline` 调用点只允许具名绑定：每个实参都必须写成 `formal=actual`，不支持位置参数，也不会因为名字相同而隐式传入。绑定的左侧必须是 callee 签名里声明过的虚拟寄存器形参，右侧是当前调用点中的寄存器；少传、多传、重复传都会报错。`.inline` 与 `.call` 同义（按值传入、按值传出）：展开时被调方的虚拟寄存器（含形参）一律改名成这次展开的寄存器，展开体里不出现调用方的实参；`in` / `inout` 形参在展开体之前从实参复制进来，`out` / `inout` 形参在出口（被调方的 `ret` 改成跳到出口）复制回实参。复制的视图按形参的声明（`w.u=w9` 进出都是 32 位传送，复制回时清高 32 位），规则与 `.call` 的参数槽复制相同（`adapt-bound-reg`）。多个出参绑同一实参时按形参的声明顺序复制回，后写的留下，与 `.call` 相同。`out` 形参在某条路径上没被写时，复制回实参的是没有定义的值，与 `.call` 相同；原先按名替换时实参保留调用前的值，依赖这一点的调用点要把形参写成 `inout`。复制交给寄存器分配器消掉：两端在函数里只按传送的宽度使用时传送是值复制，两端不干涉就合并、分配后落在同一寄存器就删除（`pipeline/util/regalloc/value-copy.rkt`）；高 32 位已确知为零的 `mov wN, wN` 在分配之后删除（`zero-ext.rkt`）。两端干涉时复制留下，那正是按名替换会改变结果的情形（被写的 `in` 形参而调用方之后还读实参、`in` 与 `out` 绑同一实参、物理寄存器实参被被调方改写等）。字段的寄存器不分给虚拟寄存器，出参绑到字段时出口的复制不与形参合并，多一条 `mov`。原先的做法是把形参按名换成实参、逐条检测换名不等价的情形改做副本，三轮评审每轮都查出检测之外的错码（`reviews/alpha-m-replan-2026-12-07.md` §3）。

被内联的函数体的结构限制（拒绝，改用 `.call`）：到展开体之外的分支（尾调用 `b g`、条件分支到外部名字：出参复制不执行）；`bl` 到被调方自己的标号（函数内子程序）；`.save` / `.restore`（展开体没有自己的帧）；`eret`、`retaa`/`retab`。取地址的标号与间接跳转另见下文"不能内联"。被调方定义的标号改名，没有定义的符号原样保留（按"函数体里是否定义"判断，不按名字的写法），指函数之外的定义；展开它的函数（或嵌套时的外层模板）里有同名的标号时报错（原先静默指向那个标号）。`.call` 的目标与所在函数里的标号同名时同样报错；手写的 `bl 名字`、`b 名字` 先找本函数的标号，不变。同一个函数里同名的标号定义两次是错误。被内联的函数 import 了上下文时，它的字段另记在调用方的 `.function` 属性 `inlined-context-fields` / `inlined-context-regs`：字段的寄存器不分给调用方的虚拟寄存器、不作溢出的临时寄存器，x16/x17 字段的跳板检查对展开体照常进行（评审 2026-12-04 M2：原先调用方没有 import 上下文时不查展开体）。它们不并进调用方自己的 `context-regs`：显式 `.save` 列表不必列出字段寄存器这一豁免只给调用方自己 import 的字段，调用方自己按物理名字写了内联进来的字段寄存器（如 `x19`）而 `.save` 列表没有它时照常报错，与 `.call` 相同。调用方读写字段的集合（它的调用方据此确定 `bl` 前后哪些寄存器带着字段值、x16/x17 字段的跳板检查）也并上内联进来的字段，与 `.call` 经 `bl` 并上被调方的集合相同（评审 m12 第 3 轮：原先只算调用方自己 import 的字段，调用方的调用方把该寄存器分给虚拟寄存器）。

如果一个未 `export` 的 `.function` 只作为 `.inline` 目标使用，且展开后没有任何 `bl` 引用它，CLI 输出阶段会省掉它的 standalone 函数体。只要同一个函数被 `.call` 或原始 `bl` 引用，或者带有 `export`，它仍会作为普通函数输出。

形参是展开体自己的寄存器，`x.` / `w.` 视图按同一个虚拟名贯通：模板中的 `x.bits` 与 `w.bits` 是同一个寄存器的两个视图。`.clobber flags` 这类声明目前只作为语法预留入口（解析时**告警并忽略**），后续可以接入更严格的标志/寄存器副作用检查。

## 托管函数调用

`.call` 调用同一次 asmp 构建图里能找到的 `.function` 定义，不需要 `.extern-function` 签名声明。调用点只允许 named binding，左侧是 callee 签名里的形参，右侧是 caller 当前作用域里的寄存器：

```asm
.function lib.hash.fast-v1 (
  in: x.src, x.pos,
  out: w.hash
)
entry:
  add w.hash, w.src, w.pos
  ret
.end

.function app.main export (
  in: x.buf,
  out: w.result
)
entry:
  .save all
  mov x.i, #7
  .call lib.hash.fast-v1 (
    x.src=x.buf,
    x.pos=x.i,
    w.hash=w.result
  )
  .restore all
  ret
.end
```

`.call` 会按固定托管调用约定降低为入参 move、`bl target`、出参 move。GPR、vector/FPR/SVE 和 predicate 参数分别按 ABI 的 `args` slot 计数：`x` / `w` 使用 GPR slot，`s` / `d` 使用 `fmov`，`v` / `q` 使用 128-bit 向量 `mov vN.16b, vM.16b`，`z` 使用 `orr zN.d, zM.d, zM.d` 做 bit-copy，`p` 使用 `mov pN.b, pM.b`。固定 FPR/NEON 和 SVE `z` 共享同一组 vector slot，predicate `p` 使用独立 slot。普通内部函数里，`out` / `inout` 在返回后传回同一个托管 slot；C-like public root 里，输出走 ABI `return` slot。入参和出参搬运按 parallel-copy 语义降低：无冲突时直接搬运，交叉覆盖或环才插入内部临时；同时 lowering 会给同一个 call bundle 的其它 ABI slot 加内部干涉约束，避免虚拟寄存器分配后重新形成隐藏 swap。找不到 `.function` 定义、少传、多传、重复绑定或 slot 数量超过 ABI 配置都会报错。当前 MVP 不做 stack fallback；寄存器组和 lane/index 形参仍是下一阶段能力。直接调用 C/libc/未知外部符号仍使用原始 `bl symbol` 和物理 ABI 寄存器。

实参按形参声明的视图传送，通用寄存器与浮点/向量寄存器相同：`w.u=x9` 是 32 位传送，`s.u=d8` 是 `fmov s0, s8` / `fmov s8, s0`（复制回时清掉高位），`q.v=d9` 传整个 128 位。形参与实参须是同一类寄存器（通用、浮点/向量、谓词），`x.u=d8` 报错。原先浮点按实参的视图，`s.u=d8` 写出 `fmov d8, s0`，汇编器不收。

出参在被调方每条返回之前搬进返回槽：`ret`、`ret Xn`、`retaa`、`retab` 与 PAuth_LR 的返回都算（原先只认 `ret`，用 `retab` 返回的函数的出参丢失，不报错）；`eret`、`drps` 不回到调用方，不搬。返回指令读的寄存器（`ret Xn`、`retaasppcr Xn` 的 Xn）是出参的返回槽时报错。

以尾调用（`b h`）离开时出参不搬：调用方读到的是 `h` 返回的值，适合把调用转交给返回同样值的函数。`h` 不在对应的位置返回值时报错；写了出参而值只流到尾调用时警告（`docs/abi-contract.md`“尾调用与出参”）。

`.call` 降低出的 `bl` 改写 x30。有 `.call`（含经 `.inline` 展开进来的）的函数要在调用之前保存 x30、返回之前恢复：写 `.save all` / `.restore all`、`.save fp, lr` / `.restore fp, lr`，或手写帧记录。某条路径上 x30 已被调用改写而到了 `ret` 时报错，规则见 `docs/abi-contract.md` 第 3 节"返回地址"。

命令行可以传入多个输入文件，asmp 会先合并构建图再解析 `.call` 目标：

```bash
racket cli/as.rkt --gnu-input -o out.s caller.asm callee.asm
```

托管函数名支持 dot namespace 和 `-` / `$`：

```asm
.function crypto.deflate.fast-v1 export ()
  ret
.end
```

带签名的函数从入参槽取形参的搬移只在进入函数时执行一次，跳回 `entry:` 是循环，形参保持当前的值：

```asm
.function count (inout: x.a, in: x.n)
entry:
  add x.a, x.a, #1
  sub x.n, x.n, #1
  cbnz x.n, entry
  ret
.end
```

重新调用本函数写 `b count`（先把新的参数写进入参槽 `x0`、`x1`）。跳回 `entry` 之前可能手写过入参槽时分不出是哪一种，报错；规则见 `docs/abi-contract.md` 第 3 节“入口标号”。

函数名是可链接符号；普通 `entry:` / `loop:` / `done:` label 仍然只在当前函数内可见，后端会输出成函数作用域局部标签。不同函数可以重复使用 `entry:`，同一个函数内仍不应该重复定义同名 label。带 `-` 的函数符号会在输出汇编中按需 quote，以兼容 GNU/Apple assembler。

IR 中会同时保留 logical function identity 和 concrete version identity。源代码里的 `.function crypto.deflate.main` 会得到 canonical version；后续内部 calling convention 或 caller-specialization clone 会使用新的 private linkage symbol，例如 `crypto.deflate.main$asmp.cc1`，但 metadata 仍指向 logical function `crypto.deflate.main`，并记录 version id、clone reason、specialization key 和 debug origin。clone 默认清除 `export` / `public-abi-profile` 等 public boundary metadata，因此不会把内部优化版本误暴露成外部接口。诊断、debug 和 profile 归并应默认回到 logical function，必要时再显示具体 clone version。

手写优化实现也可以挂到同一个 logical function family 下，而不是伪装成优化器自动生成的代码。例如 NEON/SVE 版本可以写成独立函数体，并用 `variant-of` 指向标量逻辑函数：

```asm
.function asmp.deflate.fixed.neon-extend variant-of=asmp.deflate.fixed version=neon-extend feature=neon (
  in:  x.dst, x.src,
  out: w.status
)
entry:
  ret
.end
```

这里 emitted linkage symbol 仍然是 `asmp.deflate.fixed.neon-extend`，但 IR 里的 logical name 是 `asmp.deflate.fixed`，version id 是 `neon-extend`，version kind 是 `source-variant`，clone reason 是 `handwritten`。因此后续 dispatcher、IPA 选择、debug/profile 聚合可以把它和标量实现视为同一族。`feature=neon` 只是当前的元数据，不会让编译器自动生成 NEON 指令；NEON 函数体仍由用户手写。

当前已经有 CFG 级 clone MVP：`semantic/util/function-clone.rkt` 可以为一个 `.function` 插入新的 versioned linkage symbol，并把指定 caller 里的直接 `bl target` 或尚未 lower 的 `.call target (...)` 改指向 clone。clone group 记录在 CFG metadata 中，函数自身的 `function-version` 是权威身份来源。clone 即使来自 `export` public root，也会保持 private：canonical public entry 继续保留 `export` / `public-abi-profile`，clone 会清除 public boundary metadata，并额外记录 `public-abi-origin-profile`、`public-abi-origin-header?` 和 `public-abi-origin-visibility` 以便后续 debug/profile/dispatch 归并。这个能力目前是 IPA/ABI 自动选择前的机制层；完整策略选择、clone 数量限制和 debug/profile 归并仍是后续工作。

在此基础上，`semantic/util/ipa-callconv.rkt` 提供了 IPA call-convention clone selector。策略层可以显式给出 `(caller, callee, abi)` selection；也可以调用 `plan-callconv-selections`，让 planner 在候选 ABI 中按 managed `.call` 的 caller-side move 数估算收益，自动产出 selection。selector 会验证目标确实对应一个尚未 lower 的 managed `.call` 边，clone callee，给 clone 写入新的 `abi` metadata，并只重写被选中的 caller 里的 `.call`；手写的 `bl` 仍到原来的函数（它按原来的契约摆好了参数）。被调函数的函数体兑现不了新契约（要保住的寄存器被手写的指令、调用或尾调用改写而没有保存，见 `docs/abi-contract.md` 第 3 节）的候选不选。这个 pass 必须运行在 `build-cfg` 之后、`expand-inline-cfg` 之前，因为 `.call` lowering 会读取目标函数的 `abi` 来决定参数 slot。自动 planner 会把 header-visible public root 当作 ABI barrier，不自动为它选择内部 calling convention；显式 `.call abi=...` hint 仍然可以为某个调用点实例化 clone。`visibility=hidden no-header` 的 exported raw/internal root 不算 header-visible barrier，因此可以被自动 planner 当作内部实现候选。当前 planner 不处理原始 `bl` 的 ABI 语义，不看寄存器压力、spill、profile 或递归/SCC 上的 clone 策略；这些留给后续 policy 层。

CLI 中可以显式给出候选 ABI 来启用 planner：

```bash
racket cli/as.rkt --gnu-input --ipa-callconv-candidates fast20,fast21 input.asm
```

`--ipa-callconv-min-savings N` 可以调整最小 move 节省阈值；`--ipa-callconv-report` 会输出 planner 选中的 caller/callee/ABI 和 move-cost 对比。

用户也可以直接在 `.call` 上引导某个调用边使用指定 ABI 实例化 callee：

```asm
.call math.inc abi=fast20 (
  x.value=x20
)
```

这个 hint 会生成一个使用 `fast20` 的 `math.inc` clone，并只把这一条 managed `.call` 改到 clone。同一个 caller 可以多次 `.call` 同一个 callee，并在不同调用点写不同的 `abi=` hint；源码 hint 的粒度是调用点。被调函数的函数体兑现不了这个 ABI 时报错（同上）。自动 planner 目前仍按 caller/callee 边估算和选择，如果某条边上出现源码 hint，CLI 会让源码 hint 优先，不再用自动 planner 覆盖这条边。

调用侧也可以按 source variant 选择手写优化实现，而不用直接写具体实现符号：

```asm
.function asmp.deflate.fixed.neon-extend variant-of=asmp.deflate.fixed version=neon-extend feature=neon (
  inout: x.state
)
entry:
  ret
.end

.function app.worker ()
entry:
  .save all
  .call asmp.deflate.fixed variant=neon-extend (
    x.state=x20
  )
  .call asmp.deflate.fixed feature=neon (
    x.state=x20
  )
  .restore all
  ret
.end
```

`variant=` / `version=` 匹配被调用函数的 source-variant version id，`feature=` 匹配 `feature=<name>` metadata。匹配到唯一 variant 时，`.call` 会被降低到该具体实现符号；没有匹配或匹配到多个候选都会报错。这个选择机制不生成 NEON/SVE 代码，它只在手写 variant 已存在时选择它。

较大的 GNU `.asm` 阅读例子可以看 `example/013-deflate-fixed-fast.asm` 和 `example/019-deflate-fixed-chain.asm`：前者展示 fixed-Huffman bit writer 和 `.inline` helper 组织方式，后者在同一框架里加入有界 hash-chain match finder。

托管调用的用例在测试里（仓库没有单独的托管调用示例文件；评审 3 S-13：原先这里列的 `example/014`–`018-managed-call-*.asm` 在仓库历史里从未存在）：

| 用例 | 重点 |
|------|------|
| `test/gnu-frontend-test.rkt` 的 ".function and .call use named managed signatures" | `.function/.call` 的具名绑定 |
| `test/gnu-frontend-test.rkt` 的 "deflate public wrapper calls hidden raw kernel through managed .call" | 公开 C 入口经 `.call` 调内部内核 |
| `test/gnu-frontend-test.rkt` 的 ".call can select a handwritten source variant" | 按 `variant=`/`feature=` 选手写实现 |
| `test/ipa-callconv-test.rkt` 的 "source .call abi hint becomes an explicit selection" | 同一个 caller 里按调用点选 ABI clone |

当前边界：`.call` 只查找同一次构建图里的 `.function`，所有绑定必须具名，FPR/NEON/SVE/predicate 目前只做寄存器 slot 传递，没有 stack fallback，也还不支持寄存器组、lane/index 形参。

## 寄存器

物理寄存器保持传统含义，不会被重新分配：

```asm
add x0, x1, x2
ldr w10, [x3, #16]
```

虚拟寄存器使用项目原有命名风格，会进入寄存器分配：

```asm
mov x.tmp, x0
add x.acc, x.tmp, #1
mov x0, x.acc
```

常用形式：

```asm
x.name      // 64-bit GPR virtual
w.name      // 32-bit GPR virtual
z.name.B    // SVE/vector virtual
p.mask/m    // predicate virtual
```

语义边界很重要：传统 GNU 输入里的 `x0`、`x19` 等是物理寄存器；只有 `x.name` / `w.name` / `z.name` 这种形式才是托管虚拟寄存器。

`fp` 和 `lr` 是 GNU 前端里的物理寄存器别名，分别等价于 `x29` 和 `x30`。

## 显式保存/恢复

不推荐在源代码里手写函数序言/尾声的具体 `stp` / `ldp` 序列。GNU 前端支持意图式 directive：

```asm
.asmp.function main abi=aapcs64 export
main:
  .save fp, lr
  mov fp, sp
  bl puts
  .restore fp, lr
  ret
.asmp.end_function
```

`.save` / `.restore` 会进入同一套 `save!` / `load!` 管线：源码显式声明保存哪些寄存器，后端自动分配栈槽，并选择 `stp` / `ldp`、pre-index / post-index、栈对齐和释放位置。`.load` 是 `.restore` 的别名；旧 `.asmp.save` / `.asmp.restore` / `.asmp.load` 仍可作为兼容写法解析。

列表里也可以写虚拟寄存器（`.save x.t` … `.restore x.t`：恢复之后 `x.t` 是保存时的值）。它们在分配之前降成复制（`mov x.t$sv, x.t` / `mov x.t, x.t$sv`，`pipeline/util/regalloc/virtual-saves.rkt`），不占保存区的槽，溢出由分配器处理；每个虚拟寄存器一个副本，同一寄存器嵌套保存时内层覆盖外层，与物理寄存器"一个寄存器一个槽"相同。原先虚拟寄存器留在指示里，溢出轮不替换，压力大时迭代到上限报错，压力小时生成错误代码（评审 2 R-19）。

## 栈指针写入纪律

源码中直接写 `sp` 默认会发出警告，推荐只通过 `.save` / `.restore` 等栈管理 directive 改变栈边界：

```bash
racket cli/as.rkt --gnu-input input.asm                 # 默认: 警告
racket cli/as.rkt --gnu-input --forbid-sp-writes input.asm
racket cli/as.rkt --gnu-input --allow-sp-writes input.asm
```

会被诊断的形式包括 `add/sub/mov sp, ...`，以及会更新基址的 `[sp, #imm]!` / `[sp], #imm` pre/post-index 寻址。读取 `sp` 是允许的，例如 `mov fp, sp`；固定偏移访问栈槽也是允许的，例如 `str x0, [sp, #16]`。

## 调试与展开信息

`-g` / `--debug-lines` 会在输出汇编中生成 `.file` / `.loc`，并追加一个最小 DWARF v4 compile unit。这样 GNU as 或 clang integrated assembler 会生成可被 GDB/LLDB 使用的 line table，调试器可以把机器码地址映射回 asmp `.asm` 源码行。为了让 LLDB/GDB 暴露寄存器变量，asmp 当前把这个 compile unit 标成 C11 调试语言；源码和 line table 仍然指向 `.asm` 文件。

```bash
racket cli/as.rkt -g --gnu-input -o out.s input.asm
clang -target aarch64-linux-gnu -g -c out.s -o out.o
```

macOS/LLDB 下建议保留对象文件再链接，便于 `dsymutil` 生成 dSYM：

```bash
racket cli/as.rkt --gnu-input --apple -g --cfi -o out.s input.asm
clang -target arm64-apple-macos11 -g -c out.s -o out.o
clang -target arm64-apple-macos11 out.o -o app
dsymutil app
```

函数不全在 `.text`（`.text.hot` 一类）时，compile unit 的地址范围用 `DW_AT_ranges` 列出各段（见“代码段”）。

inline 模板展开后的指令默认保留模板体自身的源码行号；每次展开块的第一条实际指令会映射到 `.inline ...` 调用行，所以可以在调用行设置断点并停到该次展开的入口。单步进入后，后续指令会回到模板体源码行。当前还不会生成 DWARF inline-call metadata，inline 调试表现为“调用行可断、模板体可单步”。

`-g` 还会为已分配到物理寄存器的 asmp 虚拟寄存器生成 `DW_TAG_variable`，所以可以在断点处用调试器查看变量：

```lldb
(lldb) breakpoint set --file input.asm --line 42
(lldb) run
(lldb) frame variable
(unsigned long) x.answer = 42
(unsigned int) w.answer32 = 7
```

这些变量会尽量保留源码里出现过的寄存器视图：`w.name` 会显示为 32-bit 的 `asmp_u32`，`x.name` 会显示为 64-bit 的 `asmp_u64`。如果同一个虚拟寄存器在源码中同时以 `w.name` 和 `x.name` 使用，当前会把两个视图都列出来，而不是生成按 PC 范围切换的精确 location list。这些变量仍使用全函数范围的 `DW_OP_regN` 位置，适合把 asmp 虚拟名和当前物理寄存器值对上；发生 spill 的虚拟寄存器目前只会出现在 `--debug-reg-map` 注释里，不会生成可读取的 DWARF 变量。

`--debug-reg-map` 会在输出汇编里追加注释，列出 asmp 虚拟寄存器在分配轮次中的去向：

```bash
racket cli/as.rkt --gnu-input -g --cfi --debug-reg-map -o out.s input.asm
```

输出形如：

```asm
// asmp debug reg map: fn
// iteration 0:
// allocated:
//   x.out -> x4
// coalesced:
//   (none)
// spilled:
//   x.tmp
// end asmp debug reg map
```

这个映射是给人读的完整分配摘要，会同时列出 allocated、coalesced 和 spilled；DWARF 变量目前只覆盖能解析到物理寄存器的位置。映射注释同样保留源码寄存器视图，所以 `w.name` 不会被显示成 `x.name`，去向也按视图写（`d.t -> d0`、`z.zz -> z0`；评审 3 F-22：原先去向按寄存器的类与宽度写，FPR 的 d、z 视图都写成 `q0`）；如果源码确实使用了同一个虚拟寄存器的多个视图，会列出多个对应点。

`--cfi` 会生成 `.cfi_startproc` / `.cfi_endproc`，并跟踪常见 AArch64 栈帧操作：`sub/add sp`、`stp/str` 保存与 `ldp/ldr` 恢复 x 寄存器和 FPR（d/q 槽、`[sp, #k, mul vl]` 的 z 槽；规则按 DWARF 64+n，描述低 64 位，即 AAPCS64 的 d8–d15；w/s 只存一半，不出规则）、建帧（`mov fp, sp` 与 `.frame` 展开的 `add fp, sp, #n`，此后 CFA 按 x29 算）。别的 `mov xN, sp` 不改 CFA。配合 `.save` / `.restore` 生成的栈帧，可以让调试器和 profiler 更可靠地做 backtrace：

```bash
racket cli/as.rkt -g --cfi --gnu-input -o out.s input.asm
```

`--dump=ast,cfg,liveness,interference,allocation` 是 asmp 内部诊断输出，用来调 parser、CFG 和寄存器分配；它不是 GDB/LLDB 使用的调试信息。


**出口块与 CFA**（评审 3 F-4）：`--cfi` 按发射顺序跟踪 CFA。出口块（`ret`、尾调用、跳出本函数）的尾声改了 CFA 与恢复的寄存器，按布局排在它后面的块（循环体等）仍在帧里：出口块前写 `.cfi_remember_state`、之后写 `.cfi_restore_state`。原先 `bl g` 排在 `ret` 之后时 CFA 已是收帧后的 sp，C++ 异常穿过时 ELF 挂住、Apple 段错误；现在两边都输出 `caught 42`。

**可伸缩的帧**（评审 3 F-5/R-11）：`addvl sp, sp, #k` 让 sp 动 k 个 VL。CFA 或保存位置带 VL 时 `.cfi_def_cfa`、`.cfi_offset` 写不出，改用 `.cfi_escape` 写 DWARF 表达式（`DW_CFA_def_cfa_expression`、`DW_CFA_expression`），VL = 8·VG，VG 是 DWARF 寄存器 46，与 LLVM 对 SVE 帧的写法相同。原先不认 `addvl`：`.save fp, lr, z8` 之后写 `.cfi_def_cfa w29, 16`，实际 CFA = x29 + 16 + VL；lan-150 上 C++ 异常穿过时进程异常退出，现在 VL 128 与 256 下都输出 `caught 42`（`test/sve-runtime-test.rkt`）。展开器要能读 VG：lan-150 的 libgcc（gcc 12.3.1）实测可以；Apple 上非流模式没有 SVE，流模式函数的异常展开未测。

**FPR 的保存**（评审 3 F-16）：原先只给 x/w 的保存出规则，`.save` 存的 d8–d15（`stp q8, q9`、`str z8`）没有，C++ 异常穿过后调用方 d8 里是被调方写的值（本机实测 2，应为 1.5）；`stp w19, w20` 出 w19/w20 的规则且第二个槽按 +8 算。现在 d/q/z 槽出 64+n 的规则，成对存取的第二个槽按寄存器宽度算（q 为 +16），w/s 不出规则。

## 操作数

立即数：

```asm
mov x0, #42
add x0, x0, #1
```

整数字面量同 GNU as 与 clang：`0x` 开头十六进制、`0b` 开头二进制、其余以 0 开头的为八进制（`#010` 即 8，`#08` 报错）、其余十进制；数据伪指令（`.quad`、`.word`、`.byte`）同。输出一律写成十进制。浮点常数位置不同：FMOV/FDUP/FCPY 的立即数、SVE FADD 一类的 `<const>`、FCM 与 0 比较的 `#0` 按十进制读（`fmov d0, #010` 即 10.0），不收 `0b` 与常量表达式；`0x` 只收 0（FMOV、FCM），`+` 只有 FCM 收，`-0` 都不收（clang 21 与 GNU as 2.42 实测）。

整数常量表达式按 GNU 的优先级求值，输出十进制：`#~2`、`#(31-2)`、`lsl #(63 - 5)`、`[x1, #(2*8)]`、`.quad 1+2<<3`。支持一元 `+ - ~`、二元 `* / % << >> | & ^ + -`、括号与字符字面量 `'a'`；比较、逻辑运算、超出 [0, 63] 的移位量、除数为 0 与带符号的表达式报错（docs/mrs-grammar-validator.md §31）。

移位和扩展：

```asm
add x0, x1, x2, lsl #3
add x0, x1, w2, sxtw #2
```

内存寻址：

```asm
ldr x0, [x1]
ldr x0, [x1, #16]
stp x29, x30, [sp, #-16]!
ldr w10, [x3, w9, uxtw #2]
```

寄存器列表：

```asm
ld1 { z0.B - z3.B }, p0/z, [x0]
```

两个汇编器都收、编码相同的另一种写法，读进来换成规范写法，输出按规范写法（docs/mrs-grammar-validator.md §29）：

- 条件分支不写点：`beq L` 输出 `b.eq L`（`bal`、`bnv` GNU as 不认识，报错）。
- SVE 的条件别名：`b.none`、`csel x0, x1, x2, none`、`cset x0, first` 输出同编码的条件码（none=eq、any=ne、nlast=cs、last=cc、first=mi、nfrst=pl、pmore=hi、plast=ls、tcont=ge、tstop=lt）。
- SVE 存取的单个 Z 寄存器不写花括号：`ld1b z0.b, p0/z, [x0]` 输出 `ld1b { z0.b }, p0/z, [x0]`（LD1Q/ST1Q 除外，clang 拒）。
- SVE `fmov z0.s, #0` 输出 `fmov z0.s, #0.0`。

LDR 的字面量池 `ldr x0, =<值>`（`<值>` 为整数、常量表达式、符号或局部标号，可带 ± 常数）原样输出，由汇编器放进字面量池；只能用于 LDR Xt/Wt。Mach-O 的 ld 拒代码段里的绝对地址，Apple 输出时 `=<符号>` 报错，符号地址用 `adrp` + `add`（docs/mrs-grammar-validator.md §32）。Apple 输出在用了字面量池的函数之后写 `.ltorg`：输出带 `.subsections_via_symbols`，每个函数是一个 atom，池原先由汇编器放在段尾、归最后一个函数的 atom，`ld -dead_strip` 删掉那个函数或 `-order_file` 重排时装载的是别处的字节（评审 3 F-6）。

## 符号与 relocation

GNU 输入中的 relocation 会落到统一的 `ast-label` relocation 字段，再按输出语法生成 GNU 或 Apple 写法。

```asm
adrp x0, :pg_hi21:symbol
add  x0, x0, #:lo12:symbol

adrp x0, :got:symbol
ldr  x0, [x0, :got_lo12:symbol]
```

映射关系：

| GNU 输入 | AST relocation | GNU 输出 | Apple 输出 |
|---|---|---|---|
| `:pg_hi21:sym` | `PAGE` | `sym` in `adrp` | `_sym@PAGE` |
| `:lo12:sym` / `#:lo12:sym` | `PAGEOFF` | `:lo12:sym` | `_sym@PAGEOFF` |
| `:got:sym` | `GOTPAGE` | `:got:sym` | `_sym@GOTPAGE` |
| `:got_lo12:sym` | `GOTPAGEOFF` | `:got_lo12:sym` | `_sym@GOTPAGEOFF` |
| `adrp x0, sym`（不写修饰） | `PAGE` | `sym` | `_sym@PAGE` |

Apple 写法的输入（`sym@PAGE`、`sym@PAGEOFF`、`sym@GOTPAGE`、`sym@GOTPAGEOFF`）同样收。`adrp x0, sym` 在 GNU 写法里就是页重定位，读成 `PAGE`（原先 Apple 输出成 `adrp x0, _sym`，clang 拒）。`:pg_hi21:` 是 GNU as 的写法（clang 不收），收下后输出不写修饰（两者都收）。`:lo12_nc:`、`:got_lo12_nc:`、`:page:`、`:gotpage:`、`:gotpageoff:` 两个汇编器都不认识，报错。

**只有 ELF 有的修饰**：`:pg_hi21_nc:`、`:abs_g0:`…`:abs_g3:`（含 `_nc`、`_s`）、`:prel_g0:`…、`:tprel_*:`、`:dtprel_*:`、`:gottprel*:`、`:tlsdesc*:`、`:gotpage_lo15:`，原样输出到 GNU/ELF；Apple 输出报错（Mach-O 没有对应重定位）。

**位置**：每种修饰只能写在 clang（`llvm-mc -filetype=obj`，不生成目标文件看不到 fixup 错误）与 GNU as 都收的位置，逐个修饰 × 位置（访存按宽度细分）对拍定的表见 `grammar/util/check.rkt` 的 `relocation-positions`，数据在 `test/fixtures/relocation-oracle-elf.tsv`：

| 修饰 | 位置 |
|---|---|
| `:lo12:` | ADD 立即数（32/64 位，可 `lsl #12`）、LDR/STR/PRFM 无符号偏移的各宽度 |
| `:got:`、`:gottprel:`、`:tlsdesc:` | ADRP；PC 相对的 LDR/LDRSW/PRFM 字面量（各宽度）、CBZ/CBNZ、TBZ/TBNZ |
| `:got_lo12:`、`:gotpage_lo15:`、`:gottprel_lo12:` | 只限 8 字节访问：X、D 寄存器的 LDR/STR 与 PRFM（W/B/H/S/Q clang 报 fixup 错） |
| `:tlsdesc_lo12:` | ADD 立即数；8 字节访问 |
| `:tprel_lo12*:`、`:dtprel_lo12*:` | ADD 立即数；LDR/STR/PRFM 除 Q 之外 |
| `:abs_g*:`、`:prel_g*:`、`:tprel_g*:` 一类 | MOVZ/MOVN/MOVK（按段数与 `_s`/`_nc` 限 64/32 位）；`mov` 别名不行（GNU as 拒） |

写错位置时校验报错；MOVZ/MOVK/MOVN 的修饰自带移位，不能再写 `lsl`。

**Apple 输出更窄**（clang 汇编且 Xcode ld 链接都过，`test/fixtures/relocation-oracle-apple.tsv`）：`@PAGE`、`@GOTPAGE` 只用于 ADRP；`@PAGEOFF` 用于 ADD 时只能是 64 位且不带 `lsl`，不能用于 PRFM（ld 拒）；`@GOTPAGEOFF` 只用于 `ldr Xt`（ld 改写 GOT 装载只认它）。不满足时 Apple 输出报错（带源码行号）。`b`/`bl` 带 `@PAGE` 一类修饰 Mach-O 的 clang 忽略修饰照收，rktasm 拒。

**加数** `sym+8`、`sym - 0x10`、`#:lo12:sym+8`、`sym@PAGEOFF+8`：外部符号与数据标号（函数外定义的）的加数由链接器加，原样输出（含 `.quad tbl+2` 一类数据）。Apple 输出只有 `@PAGE+N`、`@PAGEOFF+N` 与 `b`/`bl sym+N` 可带加数，N 在 1 到 2^23−1（负数 clang 汇编得过而 ld 全拒；≥2^23 clang 报 addend too big），LDR/STR 的 `@PAGEOFF+N` 的 N 还要是访问字节数的倍数（ld 报 fixup 错）；其余（`@GOTPAGE+N`、`adr`/LDR 字面量带加数）报错。

**带引号的名字** `"foo bar"`：引用、`.extern`、`.globl` 与数据（`.quad "foo bar"+8`、`.word "foo bar"`）里都收，输出照样加引号（Apple 为 `"_foo bar"`）。带引号的 `"."`、`"1f"` 两个汇编器都读成名为 `.`、`1f` 的普通符号，与 rktasm 的 `.`（本条位置）、数字标号同名分不开，报错（评审 3 F-17：原先 `bl "."` 改写成调本条指令，静默调自己；`bl "1f"` 当数字标号；`.quad "foo bar"` 当字符串拒）。

**修饰里的空白**：`:lo12: ext`、`: lo12:ext`、`:lo12 :ext` 两个汇编器都收，读成 `:lo12:ext`（评审 3 F-21：原先第一种校验拒、后两种解析拒）。

**Apple 输出的 PC 相对短跳**：条件分支（`b.cond`、`bc.cond`、CB<cc>）、`cbz`/`cbnz`、`tbz`/`tbnz`、`adr` 与字面量 `ldr`/`ldrsw`/`prfm` 在 Mach-O 没有指向别的符号的重定位，目标只能在本函数里（本函数的标号或函数名本身，同一个 atom）；指向外部符号、本文件另一个函数或数据标号的报错（评审 3 F-12：原先照写，clang 拒 "conditional branch requires assembler-local label"、"unknown AArch64 fixup kind"）。Apple 输出的 ELF 段名按族换成 Mach-O 的段：`.text*` 为 `__TEXT,__text`，`.rodata*` 为 `__TEXT,__const`（`.rodata.cst16,"aM",@progbits,16` 的标志与类型不要），`.data*`、`.bss*` 为 `__DATA,__data`、`__DATA,__bss`；其他 ELF 段名报错（原先原样写出，clang 拒 "unknown section type"）。

外部符号可以声明：

```asm
.extern puts, hello_msg
```

### 依赖本函数布局的写法

rktasm 会改变函数体的布局：寄存器分配插入溢出代码、`.save`/`.restore` 展开、调度在块内重排、发射按深度优先重排基本块并补删跳转。源码里 "往后 8 字节" 到输出里已不是同一处，所以下面的写法在建 CFG 之前改写成（合成）标号，之后的变换都按标号处理（`parser/util/local-refs.rkt`）：

```asm
  cbz x0, .+8          // 本条往后第 2 条指令
  add x1, x1, #1
  adr x2, .            // 本条指令
  b loop+4             // loop 之后第 1 条指令
loop:
  ...
1:                     // 数字局部标号, 整个文件按源码顺序
  subs x3, x3, #1
  b.ne 1b              // 往前最近的 1:
  cbz x4, 2f           // 往后最近的 2:
```

整数写的 PC 偏移（`b #8`、`cbz x0, #-4`、`tbz x1, #3, #12`、`adr x2, #16`、字面量 `ldr x3, #8`）就是相对本条指令的字节偏移，同 `.+N` 改写成合成标号（评审 2 V-1：原先校验过就原样输出，两端之间插入溢出装载后跳错，本机实测 100/200 错）。`adrp` 的整数偏移报错：clang 按 PC 相对的页算，GNU as 按绝对地址算，两个汇编器含义不同。

条件（不满足时报错，不猜）：加数是 4 的倍数；目标是同一函数里的一条指令；两端之间只有指令与标号（`.save`、`.call` 一类在源码里定不下字节数）；`label+N` 的标号与它之后的第一条指令之间也只许标号（`.p2align`、`.save` 一类报错）。数据段里定义的标号（函数中途切到 `.rodata` 一类）不是代码位置，加数留给链接器。其他函数的标号带加数报错（那段代码同样会被变换）；`.` 只能用在函数里。

### 跳转表与取地址的代码标号

函数里的标号被数据（`.quad L1, L2`、函数中途 `.rodata` 里的表）或非分支指令（`adr`、`adrp`、`add :lo12:`、字面量 `ldr`、`=L`）引用时，它的地址可能被拿去间接跳转（`semantic/util/control-flow.rkt`，评审 3 U-2、F-10）：

- `br` 的后继是这些取地址的块，加上每个取地址的块之后紧接的、只有一条直接 `b` 的块（分支表 `Ltab: b Lc0; b Lc1` 的各项按 `Ltab + 4k` 取到）。只在这些块里用的值在 `br` 处是活的。函数里没有取地址的块时 `br` 是跳出本函数（间接尾调用）；有取地址的块时 `br` 也可以是间接尾调用，契约与上下文字段的检查照样按跳出本函数查（`docs/abi-contract.md`）。
- 有取地址的块的函数按源码顺序输出全部块，不重排、不删到下一块的 `b`、不删从入口到不了的块，不论本函数里有没有 `br`（复审 r19 G6：原先只在本函数有 `br` 时这样做；表所在的函数自己没有 `br` 时表项 `b Lc1` 一类没有标号的块被当成到不了的块删掉，`t1(1,1)` 得 1，应为 21；`adr` + `blr` 进本函数的表，`t2(1,1)` 得 2，应为 201）。代价：这种函数里无条件跳转之后的死代码照样参与分配、照样输出。
- 取地址的块照常输出（控制流到不了也输出），数据里的引用写成函数里的输出名（`.8byte .Lf$L1`；Apple 输出 `Lf$L1`）。两个函数都定义了这个标号时报错。

原先 `br` 没有后继：跳转表里用的值与表基址分到同一个寄存器（本机运行 `r0=4329964833`，应 1001）；表项被删或重排；`.quad L1` 原样写 `L1` 而函数里的标号输出成 `Lf$L1`，链接报 undefined reference。跳到块中间（`adr` 加算出的偏移不落在块首）不在模型里。

支持的位置与不支持的写法（复审 r19 G4–G6）：

- 表与 `br` 在同一个函数：`br` 的后继按上面的规则算，跨 `br` 活着的虚拟寄存器在各目标块里可用。
- 只经取地址的标号进入的代码：从入口沿控制流图到不了、而从某个取地址的标号（标号的块、紧接其后的表项、它们的后继）到得了的块。进入的方式是算出地址的调用（`adr` + `blr` 进本函数的表）或别的函数里的 `br`（经数据里的指针取表地址）；控制流图里没有进入它们的边，分配器不知道进入时哪个值在哪个寄存器里。这些块的入口上有活着的虚拟寄存器时报错（"函数 … 里有只经取了地址的标号进入的代码 … 虚拟寄存器 … 是活的"），不论函数里有没有 `blr`；只用物理寄存器或上下文字段的照常汇编，块全部留着（复审 r21 H2：`adr` + `blr` 进表、表里的代码读调用点之前定义的 `x.v`，原先 `x.v` 与表地址分到同一个寄存器，`a1(1,1)` 得 7，应为 207，不报错）。本函数的 `br` 跳得到的块不在此列（它们是 `br` 的后继）。
- 不是从取地址的标号到得了的死代码（`ret`、无条件跳转之后的代码，内联模板 `.return` 之后的代码）不查，照常参与分配与输出。有取地址标号的函数不删块，所以这种死代码里用到被溢出的值时仍报“溢出的值在从函数入口沿控制流到不了的代码里用到”（没有取地址标号的函数里这种死代码在分配之前已删掉，不报）。
- `bl` 到本函数的标号（函数内子程序）：子程序的块留着；控制流图里没有从调用到子程序的边，子程序里用调用点之前定义的虚拟寄存器不报错、结果不可靠（标号没有被取地址，不在上一条的检查里），不要这样写。
- A 自己有 `br`、同时 A 的标号又被别的函数经数据跳进来：汇编器分不出，按"只有 A 自己的 `br` 跳到这些块"算；从别的函数跳进来时 A 的虚拟寄存器没有值，不报错。不要这样写。
- 别的函数的指令直接引用本函数的标号（`b`、`adr` 到另一个函数里的标号）是错误。
- 表项不是单条 `b` 的表（例如每项是 `mov x0, #N; ret` 两条指令，按 8 字节算进去）：只有取地址的标号所在的块和紧接其后的单条 `b` 表项算进入点，后面各项的块不算，那里用到的虚拟寄存器不报错、结果不可靠（复审 r23 J2：`d2x(1,1)` 得地址值，应为 202）。这种表每项前都写一个标号并让它被取地址，或者只用物理寄存器。
- 有取地址的标号或间接跳转（`br`）的函数不能 `.inline`，报"函数 … 不能内联"：内联副本里标号改名、块重排，数据里的表仍指原来的名字，副本里的表项会被删（原先不报错：`t3(1,1)` 得 1，应为 23；表在模块数据里时输出引用未定义的标号）。改用 `.call`。

**函数名**：普通标号写法（`.globl g` / `g:`）的函数体里对自己名字的引用（递归 `bl g`、`b g`、`adr x0, g`、`=g`）写成函数符号（评审 3 V-2：原先当局部标号写成 `Lg$g`，而它从不输出，Apple 输出 clang 报 "assembler local symbol not defined"，ELF 链接失败）。与函数同名的标号只能写在函数开头（第一条指令之前）；写在指令之后时报错（原先这个位置不输出，到它的跳转与调用都去了函数入口，照常汇编）。

## 当前边界

**注释**：`//` 与 `;` 都起行尾注释，字符串字面量里的除外（`parser/util/gnu-parser.rkt` 的 `split-comment`）。这与 Apple 的汇编器一致（LLVM 的 Darwin 目标以 `;` 为注释）；ELF 目标的 GNU as 与 clang 把 `;` 当语句分隔符，一行可以写两条指令（`add x0, x0, #1; ret`），这里不支持：`;` 之后的内容按注释丢掉，第二条指令不会出现在输出里（用户定 "`;` 当注释"，评审 1 记为范围外、评审 2 F-18）。要一行一条。

当前 GNU 前端重点覆盖函数体和常用静态数据，不完整支持完整 GAS 指令伪操作。已支持的基础数据 directive：

```asm
.section .rodata
.align 3
label:
  .ascii "bytes without trailing zero"
  .asciz "zero terminated string"
  .byte 1, 2, 0xff
  .byte2 0x1234
  .byte4 0x12345678, label
  .byte8 0x1122334455667788, label
  .byte16 0x112233445566778899aabbccddeeff00
  .byte32 1
```

形式约定：

| Directive | 支持形式 |
|---|---|
| `.ascii` | 一个或多个字符串字面量，例如 `.ascii "a", "b"` |
| `.asciz` | 一个或多个字符串字面量，由目标汇编器追加 NUL |
| `.byte` | 整数列表；整数范围为 `-128..255`（符号两个汇编器都拒） |
| `.byte2` | 整数、符号或 relocation 表达式列表；整数范围为 `-32768..65535` |
| `.byte4` | 整数、符号或 relocation 表达式列表；整数范围为 `-2147483648..4294967295` |
| `.byte8` | 整数、符号或 relocation 表达式列表；整数范围为 `-9223372036854775808..18446744073709551615` |
| `.byte16` | 整数列表 |
| `.byte32` | 整数列表 |

字符串字面量按字节读（`parser/util/gnu-parser.rkt` 的 `parse-string-literal`），写成两个汇编器都按同样字节读的写法：可打印 ASCII 原样，`\b \f \n \r \t \" \\`，其余字节写成 3 位八进制。收的转义（clang 21 与 GNU as 2.42 都收且字节相同，19 种写法实测）：`\b \f \n \r \t \" \\`、1–3 位八进制（`\1234` 是 `\123` 加 `4`）、`\x` 加十六进制位（取低 8 位）；非 ASCII 字符按 UTF-8 的字节。报错的：`\q`、`\e`、`\a`、`\v`、行尾的 `\`（clang 拒）；八进制不满 3 位就跟着 8 或 9（`\08`：clang 读成 0 加 `8`，GNU as 读成 8）。原先按 Racket 的 `read`/`write` 读写：`"\001"` 输出成 `"\u0001"`（llvm-mc 拒，GNU as 写出 `u0001`），`"caf\303\251"` 输出 7 个字节（应 5 个）（评审 3 F-3）。

`.byteN` 中的 `N` 是编码宽度。`.byte4 1` 表示把整数 `1` 编码成一个 4 字节整数槽位；在常见 AArch64 little-endian 目标上，对应字节是 `01 00 00 00`。`.byte4 0x12345678` 对应 `78 56 34 12`。负数按该宽度的二补码编码。它不是字符串，也不是把后面的参数拆成 4 个 `.byte`。

`.word` 仅作为 GNU 兼容输入别名接受，并会规范化为 `.byte4`；新代码请使用显式宽度。`.byte*` 不接收字符串字面量，字符串数据请使用 `.ascii` / `.asciz`。整数常量表达式求值（见“操作数”），带符号的表达式只收符号加常量表达式（保留为符号/relocation 的加数；符号之后整段接在 0 后按 GNU 的优先级与左结合求值，`tbl - 8 + 16` 即 `tbl+8`），其余报错。下面这些目前不是稳定接口：

函数外的 `.align` / `.p2align` 在 `.text` 中仍作为下一个函数的 pending
alignment 使用；在 `.data`、`.rodata` 或其它非 text section 中会作为普通
module directive 输出。Apple 输出会写成 `.p2align N`，因此 8 字节函数指针槽
应使用 `.align 3`。

- 输入中的手写 `.cfi_*` 透传；
- 宏、条件汇编、带符号的表达式与比较/逻辑运算的求值；
- 更复杂的 section flag/type 组合。

输入中的手写 `.cfi_*` 不解析；新代码请优先使用 `--cfi` 让 asmp 根据托管栈帧生成展开信息。

**只有数的填充指示**：`.zero`、`.space`、`.skip`、`.fill`、`.inst`（操作数只能是整数）在函数外原样输出；`.balign 2^k` 读成 `.p2align k`（不是 2 的幂报错）。

**报错而不是丢掉**（评审 2 F-16/F-17，原先都静默丢掉，改变数据布局或丢代码）：

- 不认识的指示（`.cfi_startproc`、`.weak`、`.arch_extension`、`.macro` 一类）：`unsupported directive`。`.arch_extension` 一类请写在包装的 `.S` 里。
- 函数里代码段的数据（`.quad`、`.word`、`.ascii`、`.inst`、`.zero` …）：rktasm 会改变函数体的布局（溢出代码、块重排、跳转补删），数据在代码中间的位置与字节数都保不住。请放到函数外或数据段。
- 函数中途切到数据段后的指令（输入写错，报错不附 "按 MRS 汇编语法合法"，评审 3 F-12 时查出原先附上）。
- 函数外的函数指示（`.save`、`.restore`、`.frame`、`.alloca`、`.inline`、`.call`）：只能写在函数里（评审 3 F-15：原先静默丢掉）。`.clobber` 本来就告警并忽略（见“托管函数调用”）。
- `.byte` 的符号数据：1 字节的重定位不存在，两个汇编器都拒；符号数据用 `.hword` 到 `.quad`（评审 3 F-17 时查出原先收）。

**代码段**：`.text`、`.text.<后缀>`（`.text.hot`、`.text.unlikely` 一类，可带标志 `.text.hot,"ax",%progbits`）与 Mach-O 写法的 `__TEXT,__text` 是代码段（`parser/util/sections.rkt`；评审 3 F-14：后两者原先当数据段，其中的函数报 "指令在函数定义外"）。

- 函数在开始时所在的代码段里输出：ELF 输出在函数前写 `.section <段名>`、函数后切回 `.text`；Apple 输出的 `.text.*` 都是 `__TEXT,__text`，不换段。
- 标号开始的函数（GNU 写法，可以没有 `.size`）在换到另一个代码段时结束，下一个函数从新段的标号开始。
- 函数的代码不能分在两个代码段：`.asmp.function` 中途换到另一个代码段报"中途换到另一个代码段"；标号开始的函数换段后又有函数外的指令（GCC `.cold` 一类的拆分）报"指令在函数定义外"并说明函数在哪一行换段时结束。函数中途的数据段之后回到函数自己的代码段照常（见下文“函数中途的数据段”）。
- `-g`：有函数不在 `.text` 时，compile unit 用 `DW_AT_low_pc 0` + `DW_AT_ranges`（`.debug_ranges` 列 `.text` 与各函数的地址范围；`.text` 里没有函数时不列它，空段的 `(0, 0)` 与表尾记号相同），否则仍是 `DW_AT_low_pc`/`DW_AT_high_pc`。

**ELF 函数符号**：ELF 输出给每个函数写 `.type f, %function`（函数标号前）与 `.size f, .-f`（`.cfi_endproc` 之后），本函数的标号写成 `.Lf$<标号>`，不进符号表（评审 3 F-20：原先函数符号是 NOTYPE、大小 0，`Lf$<标号>` 作为局部符号进了符号表）。Apple 输出不变（`Lf$<标号>`，Mach-O 的 `L` 前缀本身不进符号表）。

**对齐的填充值与最大跳过量**：`.p2align k, 填充值, 最大跳过量`（填充值可空，`.p2align 4,,2`）与 `.balign 2^k, …` 在数据段与函数里照带；函数外代码段里挂起给下一个函数的对齐只取 k（代码段按 nop 填，函数入口不限跳过量，对齐只会更严）（评审 3 F-8：原先一律只取 k，`.p2align 3, 0xff` 填成 00，`.p2align 4,,2` 不限跳过量，数据的字节位置与段长都变了）。

**多个输入文件**：第二个起的文件的合成标号（数字标号改名的 `__asmp_n…`、`.±N` 的 `__asmp_at…`）加 `_s<序号>` 后缀，模块级数据段里的 `1:` 不再重名（评审 3 F-9：原先每个文件都从 `__asmp_n1_0` 编起，两个文件各有一个时 llvm-mc 报 already defined）。

**函数外的段切换**：数据段之后的 `.text` 产生段项，之后的 `.inst`、标号、数据回到代码段；函数外代码段里的 `.p2align` 先挂起，下一项是函数时作函数的对齐，是别的（局部标号、数据、指令、段切换）时就地输出（评审 3 F-2：原先函数外的 `.text` 不产生段项，`.rodata` 之后的 `.Lstub: .inst …` 落进 `.rodata`，ELF 运行 SIGILL；`.p2align 4; .LK:` 的对齐挪给了下一个函数）。

**函数中途的数据段**：GNU 风格的函数（没有 `.size` 收尾）中途 `.section .rodata` 定义的表、对齐与标号，到切回 `.text` 为止，提到函数外输出（在全部函数之后、各自的段里），表的标号是数据标号，`tbl+8` 的加数原样留给链接器。原先表连同段切换一起被丢掉，`tbl` 解析成了后面代码块的标号。

```asm
f:
  adrp x0, tbl+8
  add  x0, x0, :lo12:tbl+8
  ...
.section .rodata
tbl:
  .quad 11, 22
.text
1:
  ...
```

## Hello World

当前最稳的 hello world 写法是：汇编实现一个 `hello_main` 函数，调用外部 `puts`，字符串 `hello_msg` 由同一个 GNU 输入文件提供。

GNU 输入文件：

```asm
.extern puts

.asmp.function hello_main abi=aapcs64 export
hello_main:
  .save fp, lr
  mov fp, sp
  adrp x0, :got:hello_msg
  ldr x0, [x0, :got_lo12:hello_msg]
  bl puts
  mov w0, #0
  .restore fp, lr
  ret
.asmp.end_function

.section .rodata
.globl hello_msg
hello_msg:
  .asciz "hello world from asmp"
```

C driver：

```c
extern int hello_main(void);

int main(void) {
    return hello_main();
}
```

生成 GNU 汇编：

```bash
racket cli/as.rkt --gnu-input -o /tmp/hello.s example/010-gnu-hello.asm
```

在 AArch64 Linux 环境中，可以继续编译并链接：

```bash
clang -c /tmp/hello.s -o /tmp/hello.o
clang example/010-gnu-hello-driver.c /tmp/hello.o -o /tmp/hello
/tmp/hello
```

在 macOS arm64 上，可以从同一个 GNU 输入生成 Apple 汇编：

```bash
racket cli/as.rkt --gnu-input --apple -o /tmp/hello-apple.s example/010-gnu-hello.asm
clang -target arm64-apple-macos11 -c /tmp/hello-apple.s -o /tmp/hello-apple.o
```

## 独立 Hello World

如果目标是 Linux AArch64，也可以不写 C driver、不依赖 libc，直接提供 `_start` 并使用 syscall：

```asm
.asmp.function _start export noreturn
  mov x0, #1
  adrp x1, :pg_hi21:hello_msg
  add x1, x1, #:lo12:hello_msg
  mov x2, #22
  mov x8, #64
  svc #0

  mov x0, #0
  mov x8, #93
  svc #0
.asmp.end_function

.section .rodata
hello_msg:
  .ascii "hello world from asmp\n"
```

生成并组装：

```bash
racket cli/as.rkt --gnu-input -o /tmp/standalone-hello.s example/011-gnu-standalone-hello.asm
clang -target aarch64-linux-gnu -c /tmp/standalone-hello.s -o /tmp/standalone-hello.o
```

在带 AArch64 Linux linker 的环境中可以继续无 libc 链接：

```bash
clang -nostdlib /tmp/standalone-hello.o -o /tmp/standalone-hello
```

这个独立版本是 Linux/ELF 程序，不是 macOS/Mach-O 程序。不要在 macOS 上用 `gcc -nostdlib a.s` 直接链接它：Darwin 链接器默认寻找 `_main`，动态可执行文件还要求链接 `libSystem.dylib`，并且 Linux 的 syscall 号也不能直接用于 macOS。

如果目标是 macOS，最普通的做法是导出 `main`，使用 `--apple` 输出，并正常链接 libSystem：

```asm
.extern puts

.asmp.function main abi=aapcs64 export
main:
  .save fp, lr
  mov fp, sp
  adrp x0, :pg_hi21:hello_msg
  add x0, x0, #:lo12:hello_msg
  bl puts
  mov w0, #0
  .restore fp, lr
  ret
.asmp.end_function

.section .rodata
hello_msg:
  .asciz "hello world from asmp"
```

```bash
racket cli/as.rkt --gnu-input --apple -o /tmp/macos-hello.s input.asm
clang /tmp/macos-hello.s -o /tmp/macos-hello
```
