# ABI 契约：调用改写、保存与透传

评审 2 第 2 步（R-3、R-4、R-7、R-14、R-20、U-4、U-8）。用户定：ABI 契约分 caller-saved、callee-saved、never-change 三类，never-change 是 callee-saved 的上位，用来做上下文寄存器透传；v8–v15 保几位由各 ABI 写明。

## 1. 契约类

每个 ABI、每个寄存器类（gpr / fpr / pred），每个寄存器属于且只属于一类：

| 契约类 | `config/abi.rktd` | 被调方执行期间 | 返回后 | 被调方读得到调用方的值 |
|---|---|---|---|---|
| caller-saved | `num-regs` 之内去掉下面两类 | 可写 | 未定义 | 否（参数寄存器除外） |
| callee-saved | `preserved` | 可写，返回前恢复 | 不变（`saved-width` 位之内） | 否 |
| never-change | `fixed` | 不写 | 不变（全宽） | 能：上下文透传 |

另有两个属性：

- `saved-width`：`preserved` 保住的位数，取 64、128 或 `vl`（整个 z），默认 64，`extends` 继承。aapcs64 的 fpr 写明 64：AAPCS64 只要求 d8–d15。只用于 FPR：GPR 只有 64 位；`preserved` 的谓词由被调方整存整取（`.save all` 存整个 p），调用方一侧也按整个保住算（评审 3 R-13：原先按宽度 `vl` 去查谓词的 saved-width（默认 64），被调方保住的 p4–p15 也当被改写，跨调用的谓词值一律溢出）。
- `banned`：只约束本函数自己的分配，不对调用方承诺。aapcs64 的 x16/x17（溢出临时，链接器中转代码也写）、x18（平台）在契约里按 caller-saved 算。

omul/omul2/osqr 的 x0（输出指针）、oadd/osubp/oun 的 x3–x7（前向取数）原先写在 `banned` 里表示"不碰"，现在改为 `fixed`。

`leaf` 的 x29 在 `preserved` 里（R-15：原先不在，按 caller-saved 分配，没有 `.save` 的叶函数直接改写调用方的帧指针）。x30 不在：叶函数不调用，`ret` 读 x30，活跃分析保住返回地址，调用方也不依赖调用之后的 x30。

## 2. 调用方一侧

- **被调方契约**（`pipeline/util/regalloc/call-clobbers.rkt` 的 `call-contracts`，驱动构造）：
  - 构建里的函数取它编译时用的 ABI，即声明的 `abi=`，没有就取默认 ABI；
  - `.asmp.extern name abi=` 声明的外部符号取声明的；
  - 其余（外部符号、`blr`/`br` 间接调用）取平台 AAPCS64。

  原先未声明的按调用方自己的 ABI 算（R-14），`.asmp.extern abi=` 也没有进改写集。
- **改写集**：`num-regs − preserved − fixed`。FPR 值宽于被调方 `saved-width` 时，`preserved` 也算被改写（R-3：q/z 值跨 AAPCS64 调用放在 v8–v15，C 被调方改写高 64 位）。值宽度按函数里出现过的视图求（`value-width.rkt`：b/h/s/d 记 64，v/q 记 128，z 记 `vl`）。
- **没有帧时的 FPR 溢出**：NEON 落脚只给 GPR，FPR 值只能溢出到按 x29 寻址的槽；没有帧时报"须先建立帧"（R-18：原先内部错误 `match*`）。
- **跨调用的值**：GPR、FPR、谓词三类都按被调方契约排除被改写的寄存器（R-4：FPR/谓词原先只用本函数的 callee-saved）。单个着色与组着色共用 `call-safe-colors`（R-2）。

## 3. 本函数一侧

- `fixed` 的寄存器不分配（`reg-allocatable` 排除）。手写指令写了它报错；调用的被调方契约没有把它也定为 `fixed` 也报错，因为只是 callee-saved 不够，被调方执行期间可以改，它再调用的函数读不到透传的值（`contract-check.rkt`）。
- **要保住哪些**：按函数声明的契约的 `preserved`，含 `banned` 的（`pipeline/util/regalloc/callee-saved.rkt`）。`banned` 只是本函数不分配，手写指令、被调方、溢出代码照样会写。`.save all` 收集、显式列表检查、活跃分析里 `.save/.restore all` 的读写都用这一个集合。原先三处三种算法（评审 3 R-7、R-16(a)）：`.save all` 按分配用的有效 ABI 的可分配 ∩ `preserved`，显式列表按契约的 `preserved`，活跃分析按契约的可分配 ∩ `preserved`。wideargs 的 x19–x30、omul 一类的 v8–v15 禁用且要保住：`.save all` 的函数调用 naked 被调方、或手写 `movi v8` 时不存，返回后调用方的值已变；显式列表却要求列出它们。
- `.save all` 收集本函数直接出现或分到的 callee-saved 寄存器，加上调用会改写的。直接出现的物理寄存器由 `physical-regs.rkt` 收集：进寄存器列表、内存操作数、form，认 z（R-7：`ld1 {v8.2d, v9.2d}`、`ldr z8` 写的 v8–v15 原先漏存）。被调方保存宽度比本函数窄时，按本函数的宽度算。FPR 按本函数契约的 `saved-width` 存：`vl`（保整个 z）的存 z（按 VL 的槽），其余存 q；谓词按契约的 `preserved` 收（AAPCS64 没有）。原先一律存 q、谓词只在 save-load 配置开了 SVE 时收（流水线不开），保整个 z 与 p4–p15 的契约下 `.save all` 存 q9、不存 p5（S-7）。
- **溢出代码写的寄存器**：GPR 溢出临时寄存器 x16/x17（也作越界槽与可伸缩区的地址寄存器）、FPR 与谓词临时寄存器、GPR 溢出的 NEON 落脚都在分配之后写入。有 `.save all` 时它存本函数写的契约寄存器，含溢出代码写的，所以临时寄存器与落脚可以取契约要保住的；没有 `.save all` 时不取（R-14：原先一律不取，keephi 一类保住 v16–v31 的契约下 `.save all` 加 FPR 溢出报没有临时寄存器）。x16/x17 是固定的：契约要保住它们、溢出代码写了、用户代码没写、`.save all` 与显式列表都不存时报错（R-8：原先溢出把 x16/x17 禁用并移出有效 ABI 的 `preserved`，`.save all` 不存，调用方的 x16/x17 被改）。
- **显式 `.save` 列表**：要覆盖本函数改写的 callee-saved 寄存器，否则报错（U-4，用户定）。这里的"改写"指指令定义（含 BL 隐式写的 x30）、调用改写的（与 `.save all` 同一个集合，FPR 按本函数契约的 `saved-width`：契约保 128 位、被调方只保 64 位时 v8–v15 也算，S-7）、`.frame` 写的 x29；只读的不算（透传的上下文寄存器）。三类都查（原先不查谓词）；契约保整个 z 时，列表里的 FPR 要写成 z 才算（v/q/d 只存 q）。原先有任意 `.save` 就按完整 ABI 分配，列表外的 x19、d8–d15 被改写而不保存。按函数声明的契约查，不按分配用的有效 ABI：有效 ABI 在 x29 作帧指针时把它禁用并移出 `preserved`，原先 `.save x19` + `.frame` 改写调用方的 x29 而不报（R-16）。函数自己压帧记录（`stp x29, x30, [sp, #-N]!`）时 x29、x30 由它保存与恢复，不算漏列（评审 3 R-15：原先要求把它们也列进 `.save`，列了就存两次）。
- **尾调用**（`contract-check.rkt` 的 `tail-call-violations`）：被调方直接返回到本函数的调用方，`.restore` 在它之前已经做过，保存不了什么。所以本函数的契约要保住、被调方的契约不保住的寄存器是错误（原先照常汇编：aapcs64 的导出函数 `b h`，`h` 是 `abi=naked` 且写 x19，C 调用者的 x19 被改）。被调方：构建里的函数按它的契约，`.asmp.extern abi=` 声明的按声明，别的外部符号与间接的 `br` 按平台契约；标号起头的函数落入的下一个函数也算。FPR 按本函数的 `saved-width` 比。不算的：x30；本函数 import 的上下文的字段；到不返回的函数的尾调用、本函数自己不返回。函数里有取地址的标号时 `br` 可以是跳转表，也可以是尾调用，汇编器分不出，照样按尾调用查（原先这时整个函数的 `br` 都不查：一条 `adr x9, Lt; br x9` 让同一个函数里 `br x16` 到取了地址的 `abi=naked` 函数也不报，C 调用者的 x19 被改）；平台契约的函数里的跳转表按平台契约查，不受影响。改成 `.call` 或 `bl` 加 `ret`，或给两个函数写相同的 `abi=`。
- **间接转移**（`tail-call-violations`、`indirect-call-violations`）：间接的 `blr` 按平台契约分配、按平台契约算 `.save all` 要存的，`br` 按平台契约查尾调用（函数里有取地址的标号时也查，见上一条）。构建里取了地址（`adr`/`adrp`/`add` 一类指令或 `.quad` 一类数据按符号引用，不是直接分支的目标）的函数可以经它们进入：这样的函数的契约保住得比平台少、而它会返回时，每条间接调用都是错误（不返回的函数回不到 `blr` 之后，不算）；`br` 另按每个取了地址的函数查尾调用（原先 `abi=naked` 的 `h` 取地址后 `br x16` 或 `.save all; blr x16; .restore all`，C 调用者的 x19 被改而不报）。汇编器不跟踪地址流到哪一条 `blr`，所以不经地址调用它的 `blr` 也报；改法是给它写平台的契约，或直接调用它。
- **比平台多承诺的寄存器**（`extra-promise-violations`）：`abi=tinyclob` 的 x4–x15 一类，平台契约不保住，写函数体的人不一定知道。函数没有 `.save` 而手写的指令或调用（按契约）改写了它们时报错；之后从本函数的帧（基址 sp、x29）装载回来的可以是手工恢复，汇编器认不出装载的是不是入口的值，给警告（`extra-promise-hand-restored`；要汇编器保存就写 `.save`）。调用约定副本的函数体是按原函数的契约写的，装载不是为了恢复，照样报错。`.call 名字 abi=…` 与 `--ipa-callconv-candidates` 给按别的契约写的函数体做副本，"多承诺"按原函数的契约算（原先 `.call g abi=tinyclob` 而 `g` 写 x4 时照常汇编，调用方留在 x4 的值被改）。源码写的 `abi=` 兑现不了是错误；规划器选的不报错，去掉这个候选重新规划。
- **没有 `.save` 的函数**：平台契约要保住的 x19–x28、v8–v15 由写的人手工保存，汇编器不要求 `.save`。改写了其中的寄存器，而全函数没有读过它、也没有从自己的帧里装载它时，返回后调用方的值已经变了，给警告（`lost-callee-saved`）；`abi=naked`、上下文字段的寄存器、不返回的函数不报。
  - 没有覆盖：读过原值而没有恢复，或只在某些路径上恢复的，不报。
- **返回地址**（`pipeline/util/regalloc/return-address.rkt`，`assembler/util/stages.rkt` 的 `prepare-allocation`）：调用把 x30 改成调用之后的地址，函数没有保存 x30 就 `ret` 时跳回那次调用之后，不停地循环。原先 `.call` 放在没有 `.save` 的函数里照常汇编、不报。现在对有 `.call` 的函数（含经 `.inline` 展开进来的；展开之后、只对要输出的函数）沿控制流图从入口向前算 x30 在某条路径上是否已被调用改写：`.save`（含 x30）存下当时的状态，`.restore` 取回；写 x30 而不读它的指令（`ldp x29, x30, [sp], #16`、`mov x30, x9`）算已恢复，又读又写的（`autiasp`）不变；`brk`、`udf` 与调用 `noreturn` 函数之后的代码不算。函数内子程序从它的标号另算一遍，进入时 x30 是它的返回地址；`bl` 到的本函数标号与取了地址的标号（可以经 `blr` 进入）都算。已改写时用 x30 返回（`ret`、`retaa` 一类、`br x30`）是错误；尾调用到本次构建里的函数是错误（目标有 `noreturn` 属性的除外），到构建之外的符号与间接尾调用是警告（目标可以是 `abort` 一类，不返回；外部符号用 `.asmp.extern 名字 noreturn` 声明后不报）。标号起头的函数带着已改写的 x30 落入下一个函数是警告（下一个函数可以是它的尾声）。改写了的 x30 只有经 `br` 到函数内的边才带得到的返回是警告：`br` 的后继是全部取了地址的标号，其中可以有实际上只经调用进入的子程序。所以 `.call g; adr x10, 1f; br x10; 1: ret` 必然不停地循环，也只给警告。
  - 不查：只有手写 `bl` 的函数，x30 由写的人管（有显式 `.save` 列表时照旧要列出 x30）。
  - 没有覆盖：调用之后才用手写的指令存或复制 x30（`str`/`stp`、`mov x9, x30`），再写回 x30 或经 `ret x9` 返回的，算已恢复；两处条件相同的分支分别保存与返回的，按路径不可区分处理，报错；`bl` 到本函数里不返回的子程序，其后的代码照算，在 `bl` 之后写 `brk` 或改用 `b`。

- **尾调用与出参**（`semantic/util/tail-call-outs.rkt`）：出参在每条返回指令之前搬进返回槽，以尾调用（`b h`、`cbz x0, h`、`br` 出函数）离开时没有返回指令，不搬，调用方读到的是目标返回的值。目标返回同样的值时这就是转交，不报。下面两种原先都不报：
  - 目标在本次构建里、有签名，而不在本函数的某个返回槽返回值：错误（调用方读到没有定义的值）。算返回值的：目标的出参，它 import 的上下文里它（含它调用的）写过的字段（按整个函数算，只在某些路径上写的也算）。目标的契约保住那个寄存器不算：尾调用不读本函数的返回槽，先写进去的值可以被分给虚拟寄存器盖掉。只比寄存器，不比视图；目标没有签名或在构建之外时不知道，不查；
  - 函数写了出参，写的值没有读者、到不了 `ret`、只流到尾调用：警告。值另有去处的不报，例如先算好出参，不合条件时 `b.ne slow`。
  - 目标不返回（`noreturn`）的尾调用不算；`brk`、`udf` 与不返回的调用之后的代码不算。

## 4. 单一来源

| 事实 | 原先 | 现在 |
|---|---|---|
| 调用改写的寄存器 | 干涉、NEON 落脚、`.save all` 三处公式不同 | `call-clobbers.rkt` |
| 函数里各调用改写的并 | `.save all`、显式列表检查（不带宽度）、NEON 落脚各写一遍循环 | `fn-call-clobbers`（S-7） |
| 按 ABI 声明的被调方改写集（ABI 推断） | 另算"去掉 banned 与 preserved"，banned 当成不写 | `abi-unpreserved`（S-7） |
| `extends` 的格约束（parent 的改写集 ⊆ child 的） | 按"可分配 − preserved"，banned 当不改写：child 只多禁用一个寄存器也报"缺失 scratch" | `abi.rkt` 的 `reg-unpreserved`，与 `abi-unpreserved` 同一个集合（评审 3 S-6） |
| 指令里的物理寄存器 | rewriter 的种类表只看顶层；save-load 不进列表 | `physical-regs.rkt` |
| 跨调用可用颜色 | 单个着色一份，组着色不看 | `call-safe-colors` |
| 建帧判定 | 干涉、重写、内联三份 | `semantic/util/frame-pointer.rkt`（评审 3 R-5：入口建帧原先要求 `.save` 在入口块前 8 条、`mov fp, sp` 在前 16 条，保留 x29 只另认 `.frame`；现在入口块里建帧点之前有保存即可，任何位置建帧都保留 x29） |
| 本函数要保住的寄存器、`.save` 列表 | `.save all`、显式列表、活跃分析三种算法；临时寄存器池另判 | `callee-saved.rkt`（评审 3 R-16(a)） |

## 5. 验证

本机运行（`test/regalloc-spill-native-test.rkt`），父提交上都失败：

- q 值与 q 列表跨 AAPCS64 调用（被调方只存取 d8–d15）：父提交 bad=2000。
- d 值跨 naked 被调方：父提交 bad=1000。
- fieldadd 调用方跨未声明的外部调用：父提交崩溃。
- `.save all` 存寄存器列表写的 v8/v9。

报错用例：omul 函数写 x0、调用 aapcs64 函数；显式 `.save` 列表覆盖不了分配结果；契约保 128 位（wide128）的函数显式列表不含 q8–q15 而调用 aapcs64 函数（父提交不报，S-7）。

评审 3 R-7/R-8/R-14，父提交上都失败：

- wideargs 函数 `.save all` 调 naked 被调方（改 x19、x20、v8），omul 函数 `.save all` 手写 `movi v8`：调用方的 x19、x20、d8 不变。
- p16（x16/x17 要保住且可分配）32 个值 `.save all`：调用方的 x16/x17 不变，结果与 C 参考一致。
- keephi 40 个 q 值 `.save all`：父提交报没有临时寄存器；现在结果一致，调用方的 d16–d31 不变。
- p16 手写序言、显式列表不含 x16/x17 时报"溢出代码用 x16, x17 作临时寄存器"；列表含它们时通过。

## 6. ABI 规定的隐式读写（U-2/U-3/U-5）

`pipeline/util/regalloc/abi-reads.rkt`，接在活跃分析的 `regalloc-stmt-use-def` 上：

| 指令 | 隐式读 | 隐式写 |
|---|---|---|
| `ret*` | 本函数的返回寄存器；本函数 `.save` 保存、`.restore` 恢复的 callee-saved | — |
| `bl` | 被调方的参数寄存器 | （改写集见第 2 节） |
| `blr*` | 平台参数寄存器与 x8（间接返回值地址） | 同上 |
| 尾调用：到别的函数或外部符号的跳转（`b`，以及条件的 `b.cond`、`bc.cond`、`cbz`/`cbnz`、`tbz`/`tbnz`、`CB<cc>`，取到时同样把控制交给被调方）、`br*` | 被调方（或平台）的参数寄存器、x30、恢复的 callee-saved | — |
| `svc` | x0–x8（Linux 号在 x8）、x16（Darwin 号在 x16） | x0、x1 |
| `smc`/`hvc` | x0–x17（SMCCC：v1.0 参数 x0–x7，v1.2 到 x17） | x0–x17（v1.0 返回后 x4–x17 不确定；评审 3 U-3：原先不读不写，设好的 x0/x1 被覆盖） |
| `.save all` / `.restore all` | 保存读、恢复写全部 callee-saved（原先只记 x29/x30） | |

尾调用的判定只有一处（`semantic/util/branch-info.rkt` 的 `tail-call-target`），隐式读、`.restore` 恢复的寄存器的读、写内存摘要（构建外的被调方按可写任意内存）、fixed 寄存器的被调方检查共用。评审 3 R-6/U-1、R-10：原先只认不带后缀的 `b`，条件尾调用不读参数寄存器（ELF 运行 `cf(5)=21`，应 110），fixed 检查不看尾调用。

`br*` 在函数有取地址的代码标号时另有函数内的后继（跳转表，`docs/gnu-frontend-syntax.md` "跳转表与取地址的代码标号"，评审 3 U-2）；上表的隐式读照样记。文件里有带签名的函数、`.call` 或 `.inline` 时控制流图在内联展开之后由函数体重建，重建时模块级的数据指示照样参与"取地址的标号"的判定（`build-cfg` 的 `#:data-items`；复审 r17 P1：原先重建看不到 `.quad L1, L2`，`br` 没有函数内的后继，跨 `br` 活着的值与跳转地址分到同一个寄存器，`u3(1,1)` 得地址值，应为 23）。

**从入口到不了的块**（`semantic/util/unreachable-blocks.rkt`，内联展开之后、分配之前；独立复审 r11 F2）。留下的块是从入口块沿控制流的后继与"语句按符号引用的本函数标号"能到的；语句引用的标号含 `bl` 的目标（函数内子程序）与分支的目标。其余的块删掉：不参与分配，不输出，不报错（无条件跳转之后的代码、内联模板里 `.return` 之后的代码、只被这些代码引用的块）。原先这些块参与分配，里面用到被溢出的值时报"溢出的值在帧之外用到"，整个文件不出产物；输出阶段本来就不输出入口到不了、没有被引用的块，只被死代码引用的块原先照样输出、现在不输出。有取地址的标号的函数（标号被数据指示 `.quad L` 或 `adr`/`adrp`/`ldr` 字面量一类非分支指令引用）不删块，全部按源码顺序留着，见 `docs/gnu-frontend-syntax.md` "跳转表与取地址的代码标号"。留下而从入口沿控制流到不了的块（只经 `bl` 到本函数的标号、取地址的标号到达）里用到被溢出的值时仍报错，文本说明是"从函数入口沿控制流到不了的代码"；这种块里用 sp、x29 或帧指示同样报错（`frame-lift.rkt`）。

返回与参数寄存器：有签名的函数（`.function … (in: … out: …)`）按形参槽取，in 槽是参数，out 槽是返回，精确；签名取自内联展开之前。没有签名的（`.asmp.function`、不写参数表的 `.function f export`、普通 GNU 函数、外部符号）按契约 ABI 的 `args`/`return` 取，这是保守取法：不知道参数个数与返回值，就把这些寄存器当作在调用/返回处被读。`.function` 不写参数表是没有声明签名；写了空表 `.function f export ()` 才是声明没有入参、没有返回，`ret` 不读任何寄存器（原先两种写法都按后者：`.function f export` 里 `mov x0, #77` 之后 x0 分给虚拟寄存器，输出 `add x0, x8, #10`，返回值被覆盖）。代价是这些寄存器从最后一次写（或函数入口）到调用/返回之间不能分给虚拟寄存器。AAPCS64 还可以用 x1（x0:x1 返回 `__int128` 与 16 字节以内的聚合）、v2/v3（v0–v3 返回 HFA/HVA）返回，这几个寄存器不在 ABI 的 `return` 里，没有签名的函数另加：函数体按物理名字写过的、函数里有调用时的（被调方的返回值原样返回；独立复审 r11 F7），以及是该函数 ABI 的参数寄存器的（入口的值原样作为返回值的一部分，例如返回 `{ptr+n, len}` 而 `len` 是入参 x1；原先这种函数里 x1 在最后一次读之后可以分给虚拟寄存器，调用方拿到的高半被改）。按 AAPCS64 的函数里这三条合起来是 x1、v1–v3 在返回处总被读。判据是函数的 ABI 的 `args` 含不含它，不看 ABI 的名字：自定义 ABI 的 `args` 含 x1 或 v1–v3 时同样加（`fieldadd`、`tinyclob` 加 x1 与 v1–v3，`omul` 族的 GPR `args` 不含 x1，只加 v1–v3），调用方不从这些寄存器取返回值时这是多占。可分配的寄存器因此少 1 个 GPR、2 个 FPR：没有建帧、GPR 靠 NEON 寄存器落脚的函数在余量不够时由汇编成功变为报错（`需要 spill … 没有建立栈帧`；`test/regalloc-spill-native-test.rkt` 的 n=34 nv=18 即此，改为 nv=16）。要让它们可分配，给函数写签名。只在 `ret` 处读：以落入下一个函数（标号起头的函数、`noreturn` 函数，见下）、到有签名函数的尾调用结束的函数不受这条保护。例如没有签名的 void 函数里 x0、x1、v0–v3 整段被占；把参数原样透传给尾调用的函数，入口的复制不再能合并（example/046 多 7 条 `mov`）。crypto 内核都有签名，输出不变。

**入口标号**（`semantic/util/entry-labels.rkt`，`semantic/util/inline.rkt` 的 `insert-after-entry-prefix`）。带签名的函数在入口前缀（标号、`.save`、建帧）之后插入形参的搬移（形参 ← 入参槽）。函数体跳回前缀里的标号时：

- 跳转（`b`、条件分支）是循环，搬移放在标号之前，只执行一次，形参保持当前的值。原先搬移总在标号之后，每次跳回形参都变回入口时的值，`cbnz x.n, entry` 不停地循环，不报。函数开头的 `.inline` 展开体跳回自己的入口时相同。这与原先的行为不同：不手写入参槽、靠跳回 `entry` 把形参变回原始入参再来一遍的写法，现在形参保持当前的值，不报（指令的形状与循环一样）。要从原始入参再来一遍，写 `b 函数名`。
- 调用（`bl entry`）是重新调用本函数，搬移留在标号之后。函数名自己的标号（`k:`、`b k`）也是，在调用约定副本里同样。同一个标号既有跳转又有 `bl` 时是错误。
- 取了地址的标号（`adr`、`adrp`、`ldr =`，或数据里的 `.quad entry`）不知道怎样进入：可以是本函数的跳转表，也可以传给别的函数再调用进来。没有跳转时搬移留在标号之后；又被跳转、或函数里有 `br` 时是错误。作为函数的地址传出去写函数名；跳转表则在 `entry:` 与循环标号之间放一条指令（如 `nop`），表里写后一个标号。
- 从函数首到跳转的某条路径上可能手写过入参槽（按物理名字写它的指令、手写的 `bl`/`blr`、`svc` 一类、`.call`/`.inline` 的 `out:`/`inout:` 实参是它、被内联的函数体里有这样的语句）时是错误：`sub x0, x.n, #1; b entry` 可以是重新调用，也可以只是把 `x0` 当临时寄存器。重新调用改用 `b 函数名`；循环则在 `entry:` 与循环标号之间放一条指令（如 `nop`）。写过之后又读走的也算。
- 标号后面还有 `.save` 或建帧时是错误：每次跳回都重新保存现场。循环标号放到它们之后。

没有签名的函数、形参就写成入参槽本身（`x0`）而不需要搬移的函数不受影响。

**函数的末尾**（`semantic/util/control-flow.rkt` 的 `function-end-fallthrough`，`assembler/util/stages.rkt` 的 `prepare-allocation`）。声明的函数（GNU 输入的 `.function` / `.asmp.function`，S 表达式输入的 `(: function …)`）源码顺序的最后一项执行完之后控制不能离开函数体的末尾，否则是错误（`函数 '…' 的末尾会落到函数之外`）。算作结束的：返回（`ret*`、`eret`）、无条件跳转（`b`、`br*`，含尾调用）、`brk`、`udf`。报错的：最后一条是普通指令、条件分支（不取时落出去）、调用（返回后落出去）、`svc`；函数体没有指令。最后一项确实不返回时（调用 `abort`、退出进程的 `svc`）给函数加 `noreturn` 属性免查（`.asmp.function f export noreturn`、`.function f export noreturn (…)`；`noreturn=false` 不算）。

最后一条是对不返回的函数（`noreturn` 属性，或 `.asmp.extern 名字 noreturn`）的调用时不算落出。最后一条指令之后还有标号、而本函数有分支以它为目标时算落出（`cbz x0, 1f` … `ret`、`1:`、函数结束；`.inline` 是函数的最后一项时展开体的出口）；只被取地址的末尾标号不算。这样的标号有自己的块，输出时其后带一个 `.p2align 2`：原先源码里的报「未定义的标签」，`.inline` 展开出的不报、输出到未定义符号的跳转，标号加 `.align` 的不报、落出去。

检查在内联展开之后、只对要输出的函数做：末尾的 `.inline`/`.call` 按展开出的指令看；没有导出、只被 `.inline` 展开的 `.function` 与 `.inline-function` 不输出函数体，体的末尾就是展开处的出口，不查。只看源码顺序的最后一项，不看它是否从入口到得了：末尾留着不结束的死代码同样报错。声明的函数体里出现 `.globl` 过的标号时函数在那里结束（标号另起一个函数），前半段落入它，同样报错。

不查的：由标号起头的普通 GNU 函数（全局标号或 `.type sym, %function`）。一个入口落入下一个全局标号是多入口函数的写法，那里也没有地方写属性。这种函数和 `noreturn` 函数在最后一项会落出去时按源码顺序输出全部块（函数信息 `'layout-preserving`，与有取地址的标号的函数相同，不删到不了的块）：按控制流的顺序输出时源码的最后一块可以排在中间，落出去就落进本函数别的块；最后一块的条件分支在后继表里只有分支目标，原先被当成到下一块的跳转删掉，或在其后补出一条到分支目标的 `b`（评审 R1）。

上下文字段（`.context` 的字段，绑定到物理 GPR；`docs/context-register-sets-design.md`）是函数族之间传值的寄存器，不在签名与 ABI 的 `args`/`return` 里，单列两张表（`call-contracts` 的 context-reads / context-writes，`assembler/util/stages.rkt` 建）。每个函数读过、写过的字段：它 import 的上下文的字段里函数体按物理名字读、写过的，再沿 `bl <名字>` 与尾调用并上目标函数的；没有 import 上下文的函数（含没有签名的）不知道属于哪个族，按文件里全部上下文的字段算（`apply-contexts` 给每个 `.function` 记的 `file-context-regs`；复审 r14 R9：原先这种函数自己的为空，族内的 `.asmp.function` 按物理名字写 x9 之后 `ret` 不读它，后面的虚拟寄存器分到 x9，`n12top(1)` 得 14，应为 1001）。读写按函数体整体算，不分先后，是保守取法。用法：

| 位置 | 另加 |
|---|---|
| `ret` | 读本函数写过的字段 |
| `bl f` | 读 f 读过的字段；改写 f 写过的字段（跨这条 `bl` 活着的虚拟寄存器不分到它们，`interference.rkt`；字段落在 callee-saved 时契约 ABI 的改写集里没有它） |
| 到 f 的尾调用 | 读 f 读过的字段，读本函数写过的字段 |

代价：只把字段当函数内临时量（写了又读）的函数，`ret` 也读它，这个寄存器从最后一次写到 `ret` 不能分给别的值（`--no-spill` 下可能由成功变成分配失败）。尾调用处读的"本函数写过的字段"是传递之后的集合，含目标函数写的：只把字段带给尾调用目标的函数里，目标写的字段从入口活到 `b`（复审 r14 R7）。

上面的隐式读只在已知有读者的位置让字段活着；字段的读者可以在别的函数、别的源文件里，逐个位置补不全（复审 r13、r14 各查出 4 种漏掉的路径）。所以另有一条不看活跃的规则（`interference.rkt`）：**import 了上下文的函数里，它的字段占用的寄存器不分给虚拟寄存器**，与保留 x29 走同一个禁用集。字段要复用成临时量就按字段名写（`docs/context-register-sets-design.md` 的约定）。代价：这种函数可分配的 GPR 少了字段的个数，压力大时多溢出或分配失败；与字段之间的 `mov` 不再合并。溢出的临时寄存器（x16、x17）同样避开字段：字段绑在 x16/x17 时溢出代码改用借用的寄存器（压栈、弹栈包住一条指令；`rewriter.rkt`，复审 r15 B1：禁用减少了可用寄存器，原先恰好够用的函数开始溢出，溢出代码经 x16 覆盖了字段，`top(1)` 由 1001 变成 1）。借用每次多一对压栈、弹栈；x16、x17 都是字段的函数里，溢出的操作数落在分支或提到 sp 的指令上时借不了，报"这条指令处可用的临时寄存器…不够（x16 是上下文字段 'r', x17 是上下文字段 'q'）"并给出改法（复审 r16 C1：这种写法在字段活跃时原先是静默错值；C2：原先的文本是"溢出操作数超过 x16/x17"，不提字段）。字段占满 x0–x15 又写了显式 `.save` 列表的函数，分配器只剩 callee-saved 可用，被列表检查拒绝，要写 `.save all` 或把用到的补进列表（r16 C7）。编号受约束的操作数（`casp` 的寄存器对）要落在字段寄存器上时报"寄存器编号不合编码的约束: 操作数 x.t 要落在 x1 才合约束, x1 是上下文字段 'b' 的寄存器"（r15 B3：原先的文本只有溢出临时寄存器 x16）。隐式读的规则留着：没有 import 上下文的函数（调用链中间的无签名函数）靠它。

已处理的各项与来历。独立复审 r12 3-B：原先字段在调用与返回处都没有读者，字段 `hi=x1` 写好高半之后被 `add x1, x13, #9` 覆盖（运行得 `hi=2236d88fe5618cf9`，应为 `121fa00ad77d742`）；不是返回寄存器的字段（x9）在 `ret` 之前、在读它的族内函数的 `bl` 之前同样被覆盖。复审 r13：传递不经过尾调用、写好字段后在本函数里到尾调用之间被占用、调用链中间是没有签名的函数、被调方写的字段落在 callee-saved。复审 r14，由"不分给虚拟寄存器"处理：字段经过不读不写它的族内函数（R1、R2）、被调方在另一个源文件（R3）、`blr` 到带上下文的函数（R5）。之后的四条规则：

- **显式 `.save` 列表与字段**（`callee-saved.rkt` 的 `fn-own-field-regs`；r14 R4）。import 了上下文的函数里，显式 `.save` 列表的漏存检查不要求列出它自己的上下文字段的寄存器（原先写 callee-saved 字段 `r=x19` 交给调用方的族内函数用显式列表时报"改写了 callee-saved 寄存器 x19, 显式 .save 列表没有包含"，这种函数写不出来）。`.save all` 不变，见下面的"限制"。豁免不分导出与否，各 scope 的含义不同（r19 G3）：`scope library` 的字段，导出函数仍受 `apply-contexts` 的 L1 检查（函数体用到 callee-saved 的 library 字段而 `.save` 没有覆盖它时报"export 函数未保存它"，与豁免无关，照旧报）；`scope process`、`scope signal` 的字段是整个进程保留的寄存器，有意不保存、不恢复，L1 不查它们，豁免之后导出函数写这种字段、显式列表不含它时照常汇编（原先报"改写了 callee-saved 寄存器 x19"），调用者的这个寄存器被改是这两种 scope 的约定（`docs/context-register-sets-design.md`）。
- **字段名出现在指令之外的位置**（`apply-contexts.rkt`；r15 B2）。`.call` / `.inline` 绑定的实参、`.save` / `.restore` 的寄存器表里的字段名与指令操作数一样换成字段的寄存器（原先仍是同名的虚拟寄存器：`.call cal (x.v=x.t, x.o=x.r)` 的结果不进 x9，`top(1)` 得 7，应为 1001；表里的 `x.r` 不算保存了 x19）。函数自己签名的形参（`in:`/`out:`/`inout:`）与它 import 的上下文的字段同名时报错，报错说出形参、上下文与字段（原先照常汇编：`out: x.r` 返回没有定义的虚拟寄存器，`in: x.a` 的参数没有被读）。
- **字段在 x16/x17、经链接器的 stub 或跳板的调用**（`contract-check.rkt` 的 `veneer-field-violations`；r16 C3，r17 F6、F8，r19 G1、G2）。到另一个动态库的 `bl` 经链接器的 stub（`adrp x16; ldr x16; br x16`），超出 `bl` 范围时经跳板，它们按 AAPCS64 改写 x16、x17（X2：字段 `r=x16` 跨 `bl` 到另一个动态库里的族内函数，`top(1)` 得 4374348424，应为 1001）。受影响的是按名字的直接转移（`bl 名字`、`b 名字`、条件分支到名字）；间接转移（`blr`、`br`）直接到寄存器里的地址，链接器不在它们上面插代码，不查：字段在 x16 上作 `br` 的跳转寄存器、字段跨过 `blr` 活着、写好字段后以 `br` 离开都照常汇编（目标是什么代码汇编器不知道，但没有跳板改 x16/x17）。import 了上下文的函数里，对一条到"文件之外"的直接转移，绑在 x16 或 x17 的字段在下面的情形报错，报错说出字段、寄存器、被调方与原因：
  - `bl`：字段在调用之后还活着（活跃分析的结果，含 `ret` 读本函数写过的字段）；
  - `bl`：字段是被调方读的（读集合只有本文件里的函数才有；r19 G1：被调方是本文件里导出的弱定义、读 x16 上的字段，调用方只是带过去，原先不报，被调方读到 stub 改过的值，`top(1)` 得 4363715433，应为 1001）；
  - `bl`：本函数在到这条 `bl` 的某条路径上写过字段（调用处带着值；外部的被调方读不读不知道）。"文件里有函数读它"不算判据（r21 H4：那样 import 该上下文的函数都不能 `bl` 外部符号，调用之后才写字段的 `c1` 也被拒）；
  - 尾调用（`b`、条件分支到名字）：字段是这条转移读的寄存器（被调方读的、本函数写过的）。

  "文件之外"：不是本函数的标号（`bl` 到本函数的标号是函数内子程序），也不是本文件里定义、链接后直接到达的函数。本文件里定义、导出且 `weak` 的函数算作文件之外（`assembler/util/stages.rkt` 的 `direct-bound-function?`；Mach-O 的 `.weak_definition`、ELF 的 `.weak`；r17 F8：弱定义的被调方链接成动态库后 `bl` 经 stub，`top(1)` 得 4332979048，应为 1001）。不导出的、`visibility=local` 的、导出而不弱的算直接到达。这条检查偏保守：被调方"写过"字段不算重新定义（可能只在一条路径上写），字段从更早的外部调用之前就算活着。
- **没有 import 上下文的函数**按文件里全部上下文的字段算自己读写的字段（上文；r14 R9）。字段寄存器的禁用与溢出临时寄存器的回避仍只对 import 了上下文的函数。

crypto 内核、deflate 与 zstd 库共 69 个源文件的输出（带与不带 `--sched`，138 份）在以上上下文字段的各条规则下逐字节不变。同一批改动里与上下文无关的一条规则改了其中 4 份：`.inline` 给被调方写了的 `in:` 形参做副本（`docs/gnu-frontend-syntax.md` 讲 `.inline` 绑定的一段），`lib/zstd01` 的 010、011 两个源文件带与不带 `--sched` 的输出里 x4 与 x5 对调、一条 `mov x5, #0` 换了位置，指令条数不变。

**限制：`.save all` 与 callee-saved 的字段**。`.save all` / `.restore all` 存取 callee-saved 的字段寄存器与别的 callee-saved 寄存器一样：函数体写了它（或调用按契约会改它）就在入口保存、在 `.restore all` 处恢复。所以写 callee-saved 字段交给调用方的族内函数不能用 `.save all`（字段在返回前被恢复成入口值；复审 r14 R4：`n14top(1)` 得调用者的 x19，应为 1001），要写显式 `.save` 列表、列表里不含这个字段的寄存器；之后有人读这个字段时由下面的"字段的值在函数之间的流动"报出。库的边界上由谁恢复调用者的 callee-saved 寄存器由作者安排（通常是导出的入口函数写 `.save all` 或在列表里列出；`apply-contexts` 的 L1 检查只要求导出函数保存它自己函数体用到的 callee-saved 字段，只由调用链改写的由下面的检查报），`.save all` 的保存集合不看"导出与否"（复审 r17 F1–F4、F7：按导出与否改 `.save all` 的保存集合的做法使导出函数尾调用写者、导出的族内中间函数、经地址调用的非导出函数、手写序言的导出函数四类原先正确的输入静默出错，另有两类被误拒，已撤回）。

**字段的值在函数之间的流动：没有查**。上面各条按单个函数保护字段。跨函数的那一件（全部函数分配完之后对每个字段寄存器求「这一点的值是谁写的」的不动点）在本批次里写过，又整件去掉了：它漏检的输入太多，要按第 9 节的根因重做，不再逐项打补丁。去掉的后果与仍被静默接受的输入见第 9 节。所以没有 import 上下文的函数占用字段的寄存器、`.restore all` 把字段恢复掉、外部函数改写字段，这些都不报。

同样，`abi=` 比平台多承诺的寄存器"改写之后从帧里装载回来"的豁免要求同一个函数里存过它（`contract-check.rkt` 的 `hand-restored`；原先只看装载）。

字段只能绑到通用寄存器：`.context` 声明里的 d、q、v、z、p 报错（原先接受，函数体里的 `d.f` 仍是各函数自己的虚拟寄存器，值没有传过去）。x30 上的字段（`crypto/asm/bn_sqr.asm` 的 `top=x30`）只能在一个函数里、两次调用之间用：每个调用把返回地址写进 x30，读到调用写的返回地址没有查（第 9 节）。import 了这个上下文的函数返回或尾调用时按 x30 跳转，那时 x30 不是入口的返回地址是错误（`.save` 存了 x30，`.restore` 或从帧里装载回来的按返回地址算；原先写了字段就 `ret`，跳到字段的值）。x29 上的字段给警告（帧指针：`.frame`、`.save` 与手写的帧记录改写或恢复它，Apple 平台的 ABI 要求 x29 总指向有效的帧记录）。import 了上下文的函数里用到与字段同名、类别不同的虚拟寄存器（字段 `f=x9`，函数体写 `d.f`）是警告；一个函数 import 的上下文里两个不同名的字段在同一个寄存器是错误。

没有覆盖（跨函数的那一件去掉之后，第 9 节给每一项的复现输入）：

- 读字段的位置一律不查值是谁写的。没有 import 上下文的函数里分到字段寄存器的虚拟寄存器、`.restore all` 恢复掉的字段、外部函数改写的字段，读到时都不报。
- 没有 import 上下文的函数里，虚拟寄存器仍可以分到别的函数的字段寄存器：字段只是经过它（它不按物理名字读写这个寄存器、它调用的函数也不读写）时没有隐式读保护。族内的函数要 import 上下文。
- 写 callee-saved 字段交给调用方的函数带 `.save all`：字段被恢复成入口值，不报错（上面的"限制"）。
- 导出函数的调用链上有函数写 callee-saved 字段而没有任何一层保存它时，调用者的寄存器被改，不报错（`apply-contexts` 的 L1 检查只看导出函数自己的函数体；`lost-callee-saved` 只对没有 `.context` 声明的文件报）。
- 帧里的位置不比对：`abi=` 比平台多承诺的寄存器"改写之后从帧里装载回来"的豁免（`contract-check.rkt` 的 `hand-restored`）只要求同一个函数里存过它，不比对存的槽与装载的槽（存一个槽、装载另一个槽是警告，不是错误）。
- x16/x17 上的字段：值由调用者写好、只是经过本函数的字段（本函数没写过、调用之后不活跃、被调方不读或不知道读不读）到文件之外的调用时查不到；被调方在本文件里而超出 `bl` 的范围（±128 MB）时链接器同样插跳板，不查；多个源文件各自汇编再链接时，另一个文件里的被调方一律按文件之外算（静态链接、`bl` 可达的写法也被拒）。x16/x17 上的字段只应在一个链接单元内、`bl` 可达的范围里用。
- `.save`/`.restore`、`.call`/`.inline` 之外带寄存器的指示里的字段名没有查过是否替换。

空签名的函数（`.function NAME ()`，没有上下文）按上面的规则不返回任何寄存器：函数体里按名字写的 x0 没有读者，可以被之后定义的虚拟寄存器占用。要返回值就写 `out:`，或者用没有签名的 `.asmp.function`。

**拆帧**（`frame-split.rkt`）：恢复了 x29 的 `.restore`（`all` 或列表里有 x29）或手写尾声弹出帧记录（`ldp x29, x30, [sp], #N`；评审 3 R-2：原先只认 `.restore`，之后的值照常溢出、按调用方的 x29 装载）之后，按 x29 寻址的溢出槽已不在本函数的帧里，callee-saved 也已换回调用方的值。跨过拆帧点的虚拟寄存器在拆帧点前复制一份（`mov v', v`），之后改用 `v'`；拆帧点之后用到的值不能溢出，寄存器不够时报错；值从拆帧点所在的块活出去时报错（评审 3 R-1：原先只在拆帧块里拆帧点之后也引用了它时才报，只在后继块里用的值不报，照常溢出，在后继块里按调用方的 x29 装载，exit 139；现在不论在哪个块用都报）。原先跨 `.restore all` 的值或者分到 x19（返回调用方的 x19 被改），或者溢出（重新装载读的是调用方的帧）。

## 7. 溢出区与帧边界（R-9/R-11/R-12）

溢出槽按 x29 寻址，溢出区在建帧点（`mov fp, sp` 或 `.frame`）之后预留（`sub sp, sp, #S`，可伸缩部分 `addvl`）。首个 `.save` 在建帧点之前时（`.save all; mov fp, sp`）保存区在溢出区之上，在结尾 `.restore` 之前还回；建帧点在首个 `.save` 之前时（手写帧记录 `stp x29, x30, [sp, #-16]!; mov x29, sp` 之后 `.save`）溢出区在保存区之上，在结尾 `.restore` 之后还回（评审 3 R-3：原先一律在 `.restore` 之前还回，`.restore` 的 `[sp, #off]` 错位 32 字节，读回的 x19–x28 是溢出槽里的值，200/200 错）。

- **溢出区的位置**（合并 v9.3-dev 时，V1，`pipeline/util/regalloc/spill-layout.rkt`）：溢出区插在建帧点之后时，建帧之后按 sp 算的地址都下移溢出区的大小，指向建帧前分配的用户区的会错位：`stp x29, x30, [sp, #-32]!; mov x29, sp; str x1, [sp, #16]`，`.save all; sub sp, sp, #16; mov x29, sp; str x1, [sp, #8]`（本机运行 2000/2000 错）。现在按函数选位置：建帧前没有用户区（帧记录之外）或建帧后不按 sp 寻址（`[sp, #k]`、寄存器偏移、`add x0, sp, #k`、`mov x0, sp`；压栈弹栈与写 sp 的不算）时照旧放在建帧点之后（crypto 内核与示例的产物不变）；否则放在建帧前分配的区域之上：预留 `sub sp, sp, #S` 插在帧记录压栈之前（没有压栈时在建帧点之前最后一个 `.save` 之后），槽在 `[x29, #D + k]`，D 为预留点到建帧点之间 sp 的下降量；在帧记录弹出之后（或结尾 `.restore` 之前）还回。这时按 x29 读帧记录之上的内存（栈传参数 `[x29, #D + k]`、`add xN, x29, #k`（k ≥ D）、`mov xN, x29`）会错位，两种位置都错位时报错。第二轮溢出的预留插在前几轮的之前（本轮的区在它们之上，前几轮的槽偏移不变）。可伸缩槽（z、谓词）只放在建帧点之后（放到帧记录之前则建帧前的 CFA 要按 VL 算），这时建帧前有用户区又按 sp 寻址的报错。`.alloca` 的尾声从 x29 复原 sp 按建帧时 sp 相对保存区底的偏移（`add sp, x29, #n`；原先一律 `mov sp, x29`，`.save` 与建帧点之间有 `sub sp` 时复原错位）。
- **建帧点之前**（R-11，`frame-split.rkt`）：原先建帧点之前的值也可以溢出，溢出代码按调用方的 x29 寻址，写进调用方的帧（`.save all; mov x.p, x0; mov x.o, x1; mov fp, sp` 段错误）。现在与拆帧对称：跨过建帧点的值在建帧点之后复制一份，之后改用副本；建帧点之前出现的值不能溢出，寄存器不够时报错。入口块是跳转目标时不分割。
- **中途的 `.save`/`.restore`**（R-9，`save-points.rkt`）：结尾 `load!`（之后再到不了别的 `load!` 的；评审 3 R-4：原先取每个出口块里最后一个，两条路径各自 `.restore all` 再汇到共用的 `ret` 块时第一条路径的被当成中途恢复，返回时 sp 少加，exit 139）由一个函数判定，save-load 释放保存区、重写器还回溢出区共用。原先重写器在每个 `load!` 前都还回溢出区，中途的 `.restore` 也还，sp 多还一次；中途的保存按 `[sp, #off]` 存取，而 sp 已在溢出区之下，存进了溢出区。现在中途的 `.save`/`.restore` 在建帧点之后按 `[x29, #off − f]` 存取（f 为建帧时 sp 相对保存区底的偏移，首个 `.save` 与建帧点在同一块、其间只有立即数的 `sub/add sp` 时才知道，否则报错）；建帧点之前、没有建帧点时仍按 sp。建帧前用户 `sub sp` 大时 `off − f` 超出 stp/ldp 的范围（x 为 [−512, 504]），拆成两条 str/ldr（无符号偏移至多 4095 个槽宽，或 [−256, 255]）；单条也超出时报错（评审 3 R-9：原先照写 `stp x2, x3, [x29, #1040]`，两个汇编器都拒）。
- **用户在 x29 之下的局部量**（R-12）：溢出区的起点原先只看 `[x29, #-k]` 的最深处。用算出的指针（`sub x.b, x29, #32`）访问的局部量不计，与溢出槽重叠；`[x29, #-k, mul vl]` 按 k 字节算。现在定长深度取 `[x29, #-k]` 的最深处与用户自己 `sub sp, sp, #N` 的最大 N 中的大者；可伸缩深度 u 取 `[x29, #-k, mul vl]` 的最大 k 与用户 `addvl sp, sp, #-K` 的最大 K 中的大者，z/谓词槽排在这 u 个 VL 之下（`sve-spill.rkt` 的 `#:skip`）。只有 z/谓词溢出时定长区也盖住用户的定长局部量。u > 0 时与定长溢出槽（或用户的定长局部量）并存会重叠，按字节寻址的槽排不到 VL 区之下，报错。

**可伸缩溢出区的谓词槽**（评审 3 R-12，`sve-spill.rkt`）：谓词槽（以 PL = VL/8 计）排在用户的可伸缩局部量之下、z 槽之上，偏移 −(8u + k + 1)；z 槽排在谓词区（⌈np/8⌉ 个 VL）之下，偏移 −(u + ⌈np/8⌉ + j + 1)。原先谓词排在全部 z 槽之下，偏移 −(8(u + nz) + k + 1)，32 个 z 溢出再加 1 个谓词时 −257，越出 [−256, 255]，合法输入被拒。`sve-streaming-native-test.rkt` 的 72 个 z 值加 18 个谓词（44 个 z 槽、15 个谓词槽）在流模式下运行正确，父提交上报"可伸缩溢出槽过多"。

**保存区与溢出区的大小**（评审 3 F-7）：结尾的 `ldp x29, x30, [sp], #N` 只在 N ≤ 504 时折叠（后变址的范围；前变址 `[sp, #-512]!` 可以），否则 `ldp` 之后单独 `add sp`；`sub/add sp, sp, #N` 在 N > 4095 时拆成 `#hi, lsl #12` 与 `#lo`（N < 2^24，更大报错）。原先 `.frame 480` 的尾声写 `[sp], #512`、`.frame 8208` 写 `sub sp, sp, #8240`，两个汇编器都拒。

**限制**：用户把同一个局部量既按 x29 又按 sp 寻址时，两者在插入溢出区之后指向不同的内存（溢出区插在建帧点与用户的 `sub sp` 之间）。

## 8. 调用的内存效果与重物化（U-9/R-13）

重物化（`remat-split.rkt`）把"从不变地址装载、跨调用活着"的值拆成在各使用点重载。原先不查装载与使用之间的写：装载之后 `str` 改了同一地址、或被调方改了它，重载读到新值（父提交 1000/1000 错）。

用户定：做依赖检查，调用的内存效果走 IPA 摘要接口；IPA 提供之前按"可写任意内存"。

- **语句会不会写内存**（`semantic/util/memory-effects.rkt`，保守）：编码的访存类别是 store/both；`svc`/`hvc`/`smc`、`dc`/`sys`/`sysp`；没有编码匹配的；`.save`；调用按被调方摘要。
- **被调方摘要**（同一模块的 `memory-write-summaries`，驱动对构建里的函数求最小不动点，放进 `call-contracts` 的 `memory-writes`）：函数里没有写内存的语句、调用与尾调用的函数也都不写时为 `'none`，否则 `'any`；外部符号、间接调用一律 `'any`。这只是最粗的一层（不区分写到哪里），以后的 IPA 在同一接口上细化。
- **依赖检查**：前向数据流，状态为"还没经过装载 / 装载之后没写过 / 写过"，循环里重新经过装载回到"没写过"；任一使用点之前可能写过，该值不拆。

## 9. 上下文寄存器集：仍被静默接受的输入（2026-12-26）

一批针对上下文寄存器集（`.context`、字段绑定、导入与透传）的修复做了三轮复审，每轮查出的仍是同一族缺陷
（**静默错码**），计数 6 → 9 → 4，不收敛；第四轮独立复审又在同一族里构造出 5 种。处置：
**跨函数的字段流动分析整件去掉**（`pipeline/util/regalloc/context-flow.rkt` 与
`assembler/util/stages.rkt` 的 `regalloc-stage-of` 里对它的调用），按 9.3 的根因重做，不再逐项打补丁。
批次的其余部分（契约、符号、绑定、输出四组检查）保留，它们修掉的 8 个输入见批次报告。

本节列的是**这棵树**仍然接受的输入：读字段的位置一律不查值是谁写的，所以下面九类都没有任何诊断、
照常发射错误代码、退出码 0。每一类都给了可以直接跑的输入。

复现（在 `racket/src/rktasm` 下，`$P` 是写下探针的目录）：

```
racket cli/as.rkt --gnu-input --apple --elim --default-abi aapcs64 --allow-sp-writes -o $P/p.s $P/p.asm
clang -O1 $P/p.s $P/main.c -o $P/p && $P/p
```

`--allow-sp-writes` 只关掉"手写 sp"那条与本节无关的警告；不加它，带手写帧记录的几类会多出那条警告，
字段本身仍然无诊断。两个 C 驱动：

```c
/* one100.c  —— f(1) 应为 100 */
#include <stdio.h>
long f(long);
int main(){long r=f(1); printf("f(1)=%ld\n",r); return r!=100;}

/* x19main.c —— 返回时 C 调用方的 x19 应仍为 11 */
#include <stdio.h>
long f(long);
int main(){register long s asm("x19")=11; asm volatile("":"+r"(s));
  long r=f(1); asm volatile("":"+r"(s));
  printf("f(1)=%ld x19=%ld\n",r,s); return s!=11;}
```

下面写 `CTX` 的地方代入 `.context c (scope library) a=x0 r=x9 k=x19`。

### 9.1 四类旧的（三轮复审列过，批次的其余部分不负责）

- **写 callee-saved 字段的族内函数用 `.save all`**：字段在返回前被恢复成入口值，调用方读到的是入口值。
  驱动用 `one100.c`，把期望值换成 1001；实测 `f(1)=11`。

```
CTX
.function w (context c)
entry:
  .save all
  add x.k, x.a, #1000
  .restore all
  ret
.end
.function f export (context c)
entry:
  .save x.k, fp, lr
  bl w
  mov x.a, x.k
  .restore x.k, fp, lr
  ret
.end
```

- **没有 import 上下文的函数里，虚拟寄存器分到字段的寄存器**：调用方写进字段的值被盖掉。
  w 的签名是 `(inout: x.v)`，函数体里同时活跃 14 个虚拟寄存器，分配器用到 x9（=字段 r）。
  实测 `f(1)=119`，应为 182。`<N>` 处代入 0 到 13：

```
CTX
.function w (inout: x.v)
entry:
  add x.t<N>, x.v, #<N>      ; 14 条, N = 0 .. 13
  mov x.v, #0
  add x.v, x.v, x.t<N>       ; 14 条, N = 0 .. 13
  ret
.end
.function f export (context c)
entry:
  .save x.k, fp, lr
  mov x.r, #77
  bl w
  add x.a, x.a, x.r
  .restore x.k, fp, lr
  ret
.end
```

- **没有 import 上下文的导出裸函数调用写 callee-saved 字段的族内函数**：调用链上没有任何一层保存 x19，
  C 调用方的 x19 被改。实测 `x19=1001`，应为 11（驱动 `x19main.c`）。

```
CTX
.function w (context c)
entry:
  add x.k, x.a, #1000
  mov x.a, x.k
  ret
.end
.asmp.function f export
f:
  .save fp, lr
  bl w
  .restore fp, lr
  ret
.asmp.end_function
```

- **x16/x17 上的字段只是经过本函数**：本函数没写过这个字段、调用之后它在本函数里不活跃、被调方是文件之外的，
  这三条同时成立时 `contract-check.rkt` 的 `veneer-field-violations` 查不到。下面 m 调用外部的 `ext`
  （`void ext(void){}`，另编成动态库链进去），链接器为 `bl ext` 插的 stub 改写 x16，u 读到被改写的值。
  实测 `f(1)` 是个地址值（本次 4377625360），应为 1001。

```
.asmp.extern ext
.context c (scope library) a=x0 r=x16
.function u (context c)
entry:
  mov x.a, x.r
  ret
.end
.function m (context c)
entry:
  .save fp, lr
  bl ext
  .restore fp, lr
  ret
.end
.function f export (context c)
entry:
  .save fp, lr
  add x.r, x.a, #1000
  bl m
  bl u
  .restore fp, lr
  ret
.end
```

### 9.2 五类新的（第四轮独立复审构造，F1–F5）

- **F1 函数内子程序**：`bl` 到本函数的标号，而标号所在的块从函数入口不可达（写在 `ret` 之后）。
  子程序里的写、读、调用全都不在任何分析里。三个形态都实测过：

  F1a 导出的裸函数在子程序里调用写库字段的族内函数 → C 调用方的 x19 变成 14，应为 11（`x19main.c`）：

```
.context c (scope library) k=x19
.function w (context c)
entry:
  add x.k, x.k, #3
  ret
.end
.asmp.function f export
f:
  stp x29, x30, [sp, #-16]!
  bl helper
  ldp x29, x30, [sp], #16
  ret
helper:
  mov x12, x30
  bl w
  ret x12
.asmp.end_function
```

  F1b 子程序里按物理名字写字段的寄存器，盖掉调用方的字段 → `f(1)=42`，应为 100（`one100.c`）：

```
CTX
.asmp.function g
g:
  stp x29, x30, [sp, #-16]!
  bl aside
  ldp x29, x30, [sp], #16
  ret
aside:
  mov x9, #42
  ret
.asmp.end_function
.function f export (context c)
entry:
  .save x.k, fp, lr
  mov x.r, #100
  bl g
  add x.a, x.r, #0
  .restore x.k, fp, lr
  ret
.end
```

  F1c 子程序里**读**字段，而字段在此之前已被手写的 x9 改写 → `f(1)=42`，应为 100：

```
CTX
.asmp.function h
h:
  mov x9, #42
  ret
.asmp.end_function
.function f export (context c)
entry:
  .save x.k, fp, lr
  mov x.r, #100
  bl h
  bl aside
  .restore x.k, fp, lr
  ret
aside:
  add x.a, x.r, #0
  ret
.end
```

- **F2 32 位自复制当成空操作**：`mov w9, w9` 在取 use/def 之前就被当作无效果，而它清掉 x9 的高 32 位。
  `f(1)=98`，应为 100：

```
CTX
.asmp.function g
g:
  mov w9, w9
  ret
.asmp.end_function
.function f export (context c)
entry:
  .save x.k, fp, lr
  mov x.r, #7
  movk x.r, #2, lsl #32
  bl g
  lsr x.a, x.r, #32
  add x.a, x.a, #98
  .restore x.k, fp, lr
  ret
.end
```

- **F3 经帧读字段**：被调方把字段存进帧再装载出来，这条读不算"读到入口值的字段"，所以调用方那边
  查不到字段已被更早的手写 x9 改写。`f(1)=42`，应为 100：

```
CTX
.asmp.function h
h:
  mov x9, #42
  ret
.asmp.end_function
.function g2 (context c)
entry:
  sub sp, sp, #16
  str x.r, [sp, #8]
  ldr x.a, [sp, #8]
  add sp, sp, #16
  ret
.end
.function f export (context c)
entry:
  .save x.k, fp, lr
  mov x.r, #100
  bl h
  bl g2
  .restore x.k, fp, lr
  ret
.end
```

- **F4 字段绑在返回槽的寄存器上**：上下文写 `a=x1 r=x0`；没有签名的 `.asmp.function g` 里 `mov x0, #5`
  落在返回槽上，被当成返回值而不是写字段。`f(1)=7`，应为 100：

```
.context c (scope library) a=x1 r=x0 k=x19
.asmp.function g
g:
  mov x0, #7
  ret
.asmp.end_function
.function f export (context c)
entry:
  .save x.k, fp, lr
  mov x.r, #100
  bl g
  add x.a, x.r, #0
  add x.r, x.a, #0
  .restore x.k, fp, lr
  ret
.end
```

- **F5 存一个槽、装载另一个槽**：只记"这条路径上存过这个寄存器"，不记存在哪个槽、之后槽有没有被改。
  `f(1)=0`，应为 100：

```
CTX
.asmp.function g
g:
  sub sp, sp, #32
  str x9, [sp, #8]
  str xzr, [sp, #0]
  ldr x9, [sp, #0]
  add sp, sp, #32
  ret
.asmp.end_function
.function f export (context c)
entry:
  .save x.k, fp, lr
  mov x.r, #100
  bl g
  add x.a, x.r, #0
  .restore x.k, fp, lr
  ret
.end
```

### 9.3 重做的三个根因

去掉的分析与前三轮的 19 条处置归到三个根因，三个是同一条结构性错误：分析的格是"可能的来源集合"，
判定是"读到的来源里有没有已知的坏种类"，即按坏名单放行，名单以外默认通过。重做要把判定翻成
"来源是否已被证明是好的"，每条都有正面证据才通过：

- **A 未建模即无影响**：转移函数、调用图、报告三处，凡是没有被列举到的语句、块、来源一律当作"不改变字段、
  不需要报"。F1、F2、F4 与 19 条里的 10 条属于这一类。重做时转移函数要对函数体里的**每一种**语句、
  **每一个**块给出效果；入口不可达的块以全未知为入态；函数内子程序的 `bl` 按调用边建模或置全未知；
  读到未知就是错误，报告里不设 `else` 分支。
- **B 内存事实按操作数形状判**：指令是否带 sp/x29 基址的内存操作数就决定"存过"与"恢复了"，不跟踪槽与值。
  F3、F5 与 `contract-check.rkt` 的 `hand-restored` 属于这一类。重做时"恢复"只认两种正面证明：
  rktasm 自己展开的 `.save`/`.restore` 配对；帧 IR 能证明是同一个入口相对偏移的槽、其间没有对该槽的写、
  sp 深度已知。其余从内存装载进字段寄存器一律是未知，把字段存进帧算读。
- **C 指令来历靠旁挂标注，缺标注时取最宽松的类**：`.call` 生成的搬移、内联进来的指令靠挂在位置上的记录
  （`semantic/util/origin-loc.rkt`）辨认，没有记录的写一律算"本函数按字段写的"。19 条里的 7 条属于这一类。
  重做时"按字段写"的正面证据取自 `apply-contexts.rkt` 做字段名替换的那一刻（操作数原来写的是 `x.r`），
  缺标注时落到未知。

重做的范围与验收输入：只改重写后的流动分析一个文件，加 `apply-contexts.rkt` 里打正面标记的一处，
不动 `contract-check.rkt`；验收输入固定为三轮的 19 条探针、本节的九类、树内 113 个源文件 × 4 种模式
（apple/elf × 调度/不调度）零诊断、`.call`/`.inline` 与上下文两套随机差分。另有一件要先定：没有 import
上下文、按物理名字读写字段寄存器的手写函数，是一律拒绝（要求 import 或显式 `.save`/`.restore`），
还是保留一个显式声明的豁免。

**限制**：本节九类都只在 Apple AArch64 上复现过；Linux/ELF 分支、x86-64 前端的对应路径没有查，状态未知。
