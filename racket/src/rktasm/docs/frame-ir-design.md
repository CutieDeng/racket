# frame-ir-design.md — 栈帧 IR：sp 运算先提升成描述，最后统一生成

2026-11-17，草案。未实现。同日核对了第 8 节的未知项，结论在第 8 节；**4.3 的 IR 形式因此修订（见 4.3a）**。来源（用户）：「解决方法就是标准化栈帧写法……假定用户没有感知到汇编器的栈帧创建模式，然后统一修复」；「先解析 sp 的运算，重替换成关于 sp 的 IR 增强型描述，再在后处理的时候正确生成 sp 相关的指令」。

标注：**已验证** = 有实测或读过代码；**推断** = 有间接证据，写明缺口；**未定** = 需要决定。

## 1. 为什么要改

溢出时 rktasm 要在函数的栈帧里插一块溢出区。现在的做法（`pipeline/util/regalloc/spill-layout.rkt`、`rewriter.rkt`）是在寄存器分配中途，对着用户写的原始指令分析每一条用 sp、x29 的指令指向哪里，再改立即数。

- 五轮评审每轮都查出汇编成功、要溢出时本机 2000/2000 错的写法：15、13、13、9、8 种（已验证，`reviews/rktasm-spill-placement-review.md`）。每轮修正都引入过回归。
- 三个设计层面的原因：
  1. 溢出区插在帧的**中间**（x29 之下，或帧记录与局部量之间），分界两侧都是函数自己的对象，任何指针运算都可能跨界。
  2. 分析在 `.save`/`.frame`/`.alloca` **展开之前**运行，保存区大小是未知数（`.save all` 保存哪些寄存器取决于分配结果）。
  3. 用户指令里的立即数是**写死**的，溢出之后只能事后修改；认不出的指令形式是开放集合。

语料统计（已验证，113 个源文件、130 个汇编输入）：

- 99 个文件用 `.save`/`.restore`，23 个用 `mov fp, sp`；手写帧记录压栈、`mov sp, …`、`and sp`、`sub sp, sp, xN`、`[sp, xN]`、`[x29, #负偏移]` 都是 0 处。
- 需要解析的 sp 形式只有 6 种：`sub/add sp, sp, #imm`、`[sp, #imm]`、`add xN, sp, #imm`、`mov xN, sp`、`[x29, #正偏移]`、`add xN, sp, xM`（后两种只在 `bn_sqr`）。
- 溢出的函数 13 个（deflate），全部 `.save all; mov fp, sp`，全部取 x29 之下的布局；crypto 内核里带帧的函数没有溢出。

所以现有语料的栈帧写法已经是标准化的，新设计不需要支持非标准写法。

## 2. 目标与非目标

目标：

- 用户按"汇编器没有插入任何东西"写代码；溢出不改变程序语义，或者明确报错。
- 读写 sp、x29 的指令是**封闭集合**：能提升成 IR 的才接受，别的在提升时报错。
- 帧的布局在分配结果确定之后一次算出，sp 相关的指令在那时生成。
- 阶段 A 不改变任何现有输出（130 个输入逐字节相同）。

非目标：

- 不支持任意的编译器生成代码（栈重对齐、循环里的动态分配、经寄存器的 `mov sp, xN`）。
- 不改寄存器分配、调度、inline 的算法。
- 不涉及 x86 后端。

## 3. 现状（已验证，读代码）

管线里与栈有关的三处：

| 阶段 | 位置 | 做什么 |
|---|---|---|
| 溢出重写 | `regalloc/rewriter.rkt`、`spill-layout.rkt`、`sve-spill.rkt` | 选溢出区的位置，插 `sub sp`/`add sp`，改用户指令的立即数，生成装载/存回 |
| 保存区展开 | `regalloc/save-load.rkt`（`analyze-save-load`、`expand-save-load`） | 分配之后：给保存的寄存器排槽；首个 `save!` 分配、结尾 `load!` 释放；中途的按 `[x29, #off − f]` 存取；`.frame` → `add x29, sp, #0`；`.alloca xN, k` → `sub sp, sp, xN, lsl #k` |
| 输出 | `codegen/util/emit.rkt` | CFI：按 `mov x29, sp`、`add x29, sp, #imm` 等模式识别帧 |

问题在第一行与第二行的次序：溢出重写在保存区展开之前，却要知道保存区的大小。

## 4. 设计

### 4.1 坐标

全函数只用一个坐标：**相对入口 sp 的偏移**（即 DWARF 的 CFA，下称 E）。入口处 E = 0，往下为负。

- 调用方的帧与栈传参数：偏移 ≥ 0。
- 函数自己的帧：偏移 < 0。

x29 建立之后是一个固定的偏移（降低时才定值）。sp 在静态区里每一点都有确定的偏移，在动态区里是"动态区底之下"。

### 4.2 帧的布局（降低时确定）

```
E + 0   ──────────── 栈传参数、调用方的帧
          溢出区（定长；可伸缩的在其上或其下，见 4.8）
          保存区（x19–x28、d8–d15、x29/x30；.save 的内容）
          静态局部区（sub sp, sp, #n、.frame N）
x29/sp  ── 动态区（.alloca）
```

溢出区在入口预留：自己的帧整体下移，帧内的对象彼此之间、以及它们相对 sp 与 x29 的位置都不变。只有偏移 ≥ 0 的引用多出溢出区的大小 S。

对照现在的两种布局，直接消失的问题类别（评审里都实测出过错）：x29 之下 sp 与 x29 寻址的局部量被溢出区隔开；函数中段 `mov sp, x29` 把 sp 抬到溢出槽之上；`.restore`、帧记录弹出、还回三者的次序；局部区尾后地址恰在溢出区边界上；局部数组按寄存器下标访问被拒（数组在自己的帧里，不跨 E + 0）。

### 4.3 IR 节点

提升之后，函数体里不再有直接读写 sp、x29 的指令，只有下面的节点（新的 AST 结构，与 `ast-ins`、`ast-directive` 并列）与带帧引用的普通指令。

| 节点 | 含义 |
|---|---|
| `(frame-enter 保存列表 建帧?)` | 分配保存区、存 callee-saved、可选地建立 x29 |
| `(frame-leave 恢复列表)` | 恢复、释放、（若建帧）恢复 x29 |
| `(frame-save 列表)` / `(frame-restore 列表)` | 中途的保存与恢复（保存区里已排好的槽） |
| `(sp-alloc n)` / `(sp-free n)` | 静态分配与释放 n 字节 |
| `(sp-alloca 寄存器 移位)` | 动态分配 |
| `(sp-reset)` | 回到静态局部区底（`mov sp, fp` 的语义） |

帧引用是操作数，替换原来的 `ast-mem` 基址与 `add xN, sp, #k` 的源：

| 帧引用 | 含义 |
|---|---|
| `(fref fp k)` | 建帧时的 x29 加 k |
| `(fref sp d k)` | 静态深度 d（相对建帧点的 sp）处的 sp 加 k |
| `(fref dyn k)` | 动态区里当前 sp 加 k |
| `(fref arg i)` | 第 i 个栈传参数（见 4.7，未定） |
| `(fref spill j)` | 第 j 个溢出槽（分配器产生） |

`(lea xN 帧引用)` 表示取地址（由 `add xN, sp, #k`、`mov xN, sp`、`add xN, x29, #k`、`mov xN, x29` 提升而来）。

帧引用只记锚点与偏移，不含立即数的最终值。

### 4.3a 修订：帧引用附在操作数上，指令保持可匹配（核对之后）

4.3 把帧引用写成新的操作数种类、把 sp 运算写成新的语句种类。核对发现这行不通（已验证）：解析之后还有四处按 MRS 语法匹配指令——`semantic/util/use-def.rkt` 与 `semantic/component/use-def.rkt`（use/def 角色）、`pipeline/util/schedule.rkt`（访存与屏障效果）、`pipeline/util/regalloc/rewriter.rkt`（替换后的编码检查）。操作数换成别的结构，这些都匹配不上。

修订后的形式：**指令原样保留，帧的描述作为注记附在 sp 或 x29 这个操作数上。**

- 注记的载体是寄存器操作数的源位置字段（`ast-reg` 的 `loc`）：`(struct frame-note srcloc (anchor depth))`，`srcloc` 的子结构，当源位置用的地方照常。`anchor` 为 `sp`、`dyn`、`fp`；`depth` 为该点 sp（`fp` 时是建帧时的 sp）相对函数入口的深度 `(cons saved? n)`：`saved?` 表示首个 `.save` 分配的区域在其上，`n` 是其余的字节数，带 `addvl`/`addpl sp` 分出的部分时是 `(sv 字节 pl)`（PL 为单位）。`dyn` 时 `depth` 是相对动态区底的偏移。寄存器结构不变，`ast-reg?`、`sp-reg?`、`fp-reg?` 与各处的匹配照常；寄存器替换（`rewriter.rkt` `substitute-operand`）原样保留 `loc`（已验证，读代码；语料上分配前后注记数都是 1404，已验证）。
- 立即数留在指令里，是用户写的值（按不溢出的布局）。`[sp, #16]` 提升后是基址为 `ast-frame-reg` 的同一个 `ast-mem`；`add xN, sp, #k`、`mov xN, sp` 提升后是源操作数为 `ast-frame-reg` 的同一条指令。
- `.save`/`.restore`/`.frame`/`.alloca` 已经是指示（`ast-directive`），不需要新的语句种类；`sub/add sp, sp, #n` 保留为指令。
- 溢出槽的装载与存回由分配器生成 `[x29, #j]` 形式的指令，基址是 `anchor` 为 `spill` 的 `ast-frame-reg`，立即数是槽号换算的暂定偏移。
- 提升 = 一遍 sp 状态机，给每个 sp/x29 操作数换上带注记的版本；认不出的形式报错。
- 降低 = 布局确定之后，对每条带注记的指令重算立即数（必要时换基址、拆分）。

原先设想的 `ast-reg` 子结构有 `equal?` 与 `struct-copy` 丢注记的风险，改用 `loc` 字段后不存在：接入之后 129 个输入的输出与诊断逐字节相同（已验证）。

这个形式下阶段 A 小得多：不需要重写 `expand-save-load`，现有布局下降低是恒等变换，"130 个输入逐字节相同"自然成立。4.3 的节点表仍可作为概念模型，4.4 的提升规则表不变（右列读作"注记成"）。

### 4.4 提升

位置：CFG 建好之后、分配之前，对每个函数一遍前向扫描，维护 sp 的静态深度（现在 `frame-pass` 里 sp 状态机的那部分，已验证可行）。

| 源形式 | 提升成 | 条件 |
|---|---|---|
| `.save 列表`（入口） | `frame-enter` | |
| `mov fp, sp`、`.frame [N]` | `frame-enter` 的建帧部分；`.frame N` 另加 `(sp-alloc N)` | 语义按 `save-load.rkt` 现状，见 8.1 |
| `.restore 列表`（结尾） | `frame-leave` | |
| 中途的 `.save`/`.restore` | `frame-save`/`frame-restore` | |
| `sub sp, sp, #n` / `add sp, sp, #n` | `sp-alloc` / `sp-free` | |
| `.alloca xN [, k]` | `sp-alloca` | |
| `mov sp, fp`（建帧之后） | `sp-reset` | |
| `[sp, #k]`、`[sp]` | `(fref sp d k)`；动态区里 `(fref dyn k)` | 不带写回 |
| `[x29, #k]` | `(fref fp k)` | 不带写回 |
| `add xN, sp, #k`、`mov xN, sp` | `(lea xN (fref sp d k))` | |
| `add xN, x29, #k`、`mov xN, x29` | `(lea xN (fref fp k))` | |
| `add xN, sp, xM`（动态区里） | `(lea xN (fref dyn 0))` 再 `add xN, xN, xM` | 只在动态区 |
| `cmp sp, xN` 等只读比较 | 保留，sp 作为普通读 | |

别的读写 sp 或 x29 的指令：**提升时报错**，带源文件行号。包括 `mov sp, xN`、`and sp, …`、`sub sp, sp, xN`（应写 `.alloca`）、`[sp, xN]`、带写回的 `[sp, #k]!`（应写 `sp-alloc` 加访存）、`add/sub sp, x29, #k`、把 x29 或 sp 作别的指令的操作数。

手写帧记录压栈（`stp x29, x30, [sp, #-N]!; mov x29, sp` … `ldp x29, x30, [sp], #N`）：语料里 0 处，`test/` 下 13 个文件用到。用户定：两种都支持，按函数属性选（4.11）——`frame=auto` 识别成建帧与拆帧（保存 x29、x30，N − 16 字节为静态局部区；帧记录与局部区分两步弹出、不带写回的读回也认），`frame=strict` 报错并给出改写建议。

汇合：各前驱的静态深度不一致时报错（现在是"跟丢"后读 sp 才报错）。

### 4.5 分配

分配器在 IR 上工作，改动只有三处：

- use/def：`lea` 写目的寄存器；帧引用不读写任何虚拟寄存器；`sp-alloca` 读它的寄存器。
- 溢出：装载与存回用 `(fref spill j)`，不再需要布局、预留、还回的任何逻辑。
- 干涉：建帧的函数里 x29 不分配（现状）。

`rewriter.rkt` 里与栈布局有关的部分（预留点、还回点、`shift-frame-addresses`、`vl-rebase-instructions` 的触发、弹出检查、还回次序检查）整体删除；`spill-layout.rkt` 整个删除。

### 4.6 降低

位置：分配与 `analyze-save-load` 之后（保存哪些寄存器、溢出槽个数都已知），取代 `expand-save-load`。

1. **算布局**：S（溢出区）、V（保存区，由 `analyze-save-load` 的槽表给出）、各点的静态深度。得到 x29 相对 E 的偏移 F（建帧时 sp 的位置）。
2. **定基址**：每个帧引用换算成相对 E 的偏移 t，再选基址：
   - 建了帧：用 x29，立即数 t − F。
   - 没建帧（叶函数只用 sp）：用 sp，立即数 t − 当前静态深度；要求该点不在动态区。
   - 动态区里的 `(fref dyn k)`：用 sp，立即数 k。
3. **生成指令**：`frame-enter` → `sub sp, sp, #(S + V)`（或折进第一条 `stp` 的前变址）与存寄存器；`frame-leave` 反之；`sp-alloc`/`sp-free`/`sp-alloca`/`sp-reset` → 对应的 `sub`/`add`/`mov`。
4. **合法化**：立即数超出指令范围时拆成 `add xT, 基址, #hi` 加小偏移，或换用 `ldur`/`stur`。临时寄存器的选取沿用现在的溢出临时寄存器规则（x16/x17，活跃时借用）。
5. **CFI**：不用动。`codegen/util/emit.rkt` 的 CFI 是在输出时对着具体指令维护一个状态（`cfi-state`：sp 相对 CFA 的字节与 VL 两部分、CFA 的寄存器与偏移），降低之后的指令照样是具体指令（已验证，读了 `emit.rkt:146-156, 586-634` 的状态定义与发射函数；逐条指令的更新规则未读全）。

`(fref fp k)` 与 `(fref sp d k)` 中 t ≥ 0 的（指向调用方区域）自然多出 S：它们的立即数是在这里第一次算出来的，没有"修复"这个动作。

### 4.7 局部槽与栈传参数的写法（用户已认可，2026-11-17）

问题：`.frame N` 的局部槽在保存区之上，用户按 `[x29, #保存区大小 + i]` 寻址（8.1），偏移里含保存区大小，而保存区大小随分配变（`.save all` 在不溢出时可能只存 x29/x30，溢出时存 x19–x28）。`bn_sqr` 的文件头自己写明依赖"fixed 128B frame"。栈传参数按 `[x29, #k]` 读时同理。语料里前者有 7 处（都在 `bn_sqr`），后者 0 处（已验证）。

写法沿用虚拟寄存器的形状（`x.name`、`z.name`）：**种类前缀加点加名字**。

| 写法 | 含义 |
|---|---|
| `[local, #k]` | 匿名局部区（`.frame N` 的 N 字节）的第 k 字节 |
| `[local.名字]`、`[local.名字, #k]` | 具名局部槽，k 在槽的大小之内 |
| `[arg, #k]` | 栈传参数区的第 k 字节 |
| `[arg.i]` | 第 i 个栈传参数，等于 `[arg, #8*i]` |
| `add xN, local.名字, #k`、`add xN, arg, #k` | 取地址 |

声明：

```asm
.save all
.frame                      // 建立 x29; 不带 N
.local rp, 8                // .local 名字, 字节数 [, 对齐]
.local np, 8
.local n0, 8
.local tbl, 64, 16
```

- `.local` 写在函数开头的保存与建帧之后、第一条普通指令之前；槽按声明顺序由低到高排，中间按对齐补空。
- 相邻的槽可以用一条成对的访存跨着写：`stp x.rp, x.apend, [local.rp]` 写 rp 与 np。访问的范围 `[偏移, 偏移 + 宽度)` 要落在局部区之内，否则报错。
- `.frame N` 保持现有含义，N 字节匿名区排在具名槽之后；老代码只需把 `[x29, #96]` 改成 `[local, #0]`。
- S 表达式语法：`(local 16)`、`(local.rp)`、`(local.rp 8)`、`(arg 0)`、`(arg.1)`、`(: local rp 8)`。
- 解析：`local`、`local.名字`、`arg`、`arg.i` 在基址或取地址的源操作数位置，解析成带注记的 x29（4.3a；锚点 `local`、`arg`），立即数先放槽内偏移。降低时算成 x29 + 保存区大小 + 槽偏移 + k（局部）或入口 sp + k（参数）。

`bn_sqr` 改写前后：

```asm
// 现在                                  // 改后
.save all                                .save all
.frame 32                                .frame
                                         .local rp, 8
                                         .local np, 8
                                         .local n0, 8
stp x.rp, x.apend, [sp, #96]             stp x.rp, x.apend, [local.rp]
str x.n0, [x29, #112]                    str x.n0, [local.n0]
ldp x.ap, x.n0, [x29, #104]              ldp x.ap, x.n0, [local.np]
ldr x.rp, [x29, #96]                     ldr x.rp, [local.rp]
```

改后生成的指令与现在逐字节相同（局部区仍在保存区之上、偏移 96 起），只是偏移不再由用户写死。`bn_sqr` 里的 `[x29, #8]`（读保存区里的 x30 槽）不属于这两类，保持按 x29 的写法。

没有用新写法、仍按 `[x29, #正偏移]` 访问的：`frame=auto` 下照现状解释（偏移按用户写的值，指向哪里由降低时的布局判定）；函数用了 `.save all` 且这个偏移落在保存区之上时给一条警告，提示改用 `local`/`arg`。

A2 的实现状态（已验证，2026-11-17）：

- 已实现：`.local 名字, 字节数[, 对齐]`（GNU 语法；S 表达式 `(: local 名字 字节数 [对齐])`）、`[local.名字]`、`[local.名字, #k]`、`[local, #k]`、`add xN, local.名字, #k`。对齐省略时取字节数与 8 的较小者对应的 2 的幂。
- **`arg`/`arg.i` 没有实现，留到阶段 B。** 原因：栈传参数的地址要越过保存区、可伸缩保存区与（现行布局下可能在帧记录之上的）溢出区，现行的溢出重写已经按自己的规则挪 `[x29, #正偏移]`，两套换算会冲突；入口预留之后它只是"入口 sp + k"。`arg` 现在不是保留字。
- 三步：
  1. 解析（`parser/util/parser.rkt` `parse-named-register`）：`local`、`local.名字` 读成 x29，`loc` 里放 `(frame-note … 'local 名字)`；校验用的文本按普通 x29 写出（`frontend-core.rkt`）。
  2. 排槽（`semantic/util/frame-locals.rkt`，建 CFG 之前）：槽按声明顺序排，`.frame` 的参数改成局部区总字节数，引用里的名字换成槽偏移，`.local` 指示删掉。
  3. 降低（`pipeline/util/regalloc/frame-lower.rkt`，保存区大小确定之后、`.save` 展开之前）：立即数加上 保存区大小 + 槽偏移 + 建帧点到保存区底的距离。认的形式是白名单：`ldr/str/ldur/stur/ldrb/strb/ldrh/strh/ldrsb/ldrsh/ldrsw`、`ldp/stp`、`add`；换算后编码不了、访问越出局部区都报错。
- 限制（都报错，不静默）：函数要有 `.frame`（S 表达式语法目前没有 `.frame` 的写法，所以 S 表达式里实际用不了）；`frame=raw` 的函数不能用；带局部槽的函数体不能被内联；溢出区只能放在帧记录之上的函数不能用（阶段 B 取消这种布局）。
- `bn_sqr` 改写对拍：6 处引用改成 `local.rp/np/n0` 后，650 行输出里 649 行相同；差的 1 行是原文按 sp 写的 `stp x0, x3, [sp, #96]` 变成 `[x29, #96]`（此处 sp 等于 x29，地址相同，基址寄存器不同）。偏移全部相同。`crypto/asm/bn_sqr.asm` 本身没有改。
- `local` 现在是寄存器位置上的保留名（只认小写）：名为 `local` 的标号不能用在 `b`、`cbz` 一类位置（`local_x`、`LOCAL` 不受影响）；`adr x1, local`、`ldr x0, =local` 这些只收符号的位置仍把它当符号，两者不一致。
- `.local` 可以写在函数里任何位置（没有实现"第一条普通指令之前"的约束）；槽的排布只看声明顺序。
- 校验在解析时按槽内偏移 k 做，降低之后不再校验（由降低自己检查范围）：`stp x0, x1, [local.a, #3]` 即使换算后可编码也在解析时被拒。

提交前的独立复审（2026-11-17）与处置：

- **调度器重排同址的存取**（`--sched`）：调度在降低之前，别名判断只看基址 x29 与槽内偏移，两个槽、或槽与普通的 `[x29, #n]` 看上去不相交而实际同址。处置：基址是局部槽的访存在调度器里按地址未知处理（与一切访存可能别名）。
- **函数里再建一次帧之后偏移错**：降低用的是首个 `.save` 之后的建帧点。处置：栈帧分析把引用处的帧指针到保存区底的距离记进注记，降低时与它用的建帧点核对，不同则报错。
- **`local` 写在指示的寄存器位置**（`.alloca local.a`、`.save local, x30`）被当成 x29：现在报错。
- z、p 寄存器经局部槽访存时的内部错误、报错不带行号、`add sp, local.a, #0` 没有错误正文、取局部区末尾地址被误拒、`LOCAL` 被当成局部槽、剥位置时丢掉槽：已修。
- 复审的反例复跑：全部报错或输出正确。


### 4.8 SVE

- 可伸缩溢出槽（z、谓词）：放在定长溢出区之上还是之下，决定基址的算法。现状是定长区之上、基址 x29 + D + S，越过它的访问要 `addvl`（`rewriter.rkt` `vl-rebase-instructions`）。入口预留之后同样的问题仍在：访问栈传参数要越过 K·VL。
- 降低时统一处理：t ≥ 0 的引用在指令前 `addvl xT, 基址, #K`。这段逻辑从 `rewriter.rkt` 移到降低阶段，规则不变。
- 用户的 `addvl sp, sp, #-K` 与 `[sp/x29, #k, mul vl]`：提升成 `(sp-alloc-vl K)` 与 `(fref … (vl k))`。语料里 0 处，测试里有（`sve-streaming-native-test.rkt` 的用户 z 局部量）。注记遍已认（深度带 PL 分量，A1）；降低在布局改变时怎么重算这类引用，B1 定。

### 4.9 多轮溢出

现状是每轮溢出各自预留一块、槽偏移逐轮累加，状态记在函数 info 里（`fp-spill-reserved`、`fp-spill-layout`、`fp-spill-reserve-count`）。IR 里溢出槽只是编号，多轮只是编号变多，降低时一次排槽。这三个 info 与相关逻辑删除。

### 4.10 帧地址的拷贝

`lea` 之后寄存器里是一个普通指针，分配器与降低都不跟踪它。

- 指向自己帧的指针（t < 0）：之后的运算、传参、存进内存都不受溢出影响（自己的帧整体平移，相对位置不变；绝对地址在运行时本来就不固定）。
- 指向调用方区域的指针（t ≥ 0）：`lea` 降低时已带上 S，之后同样是普通指针。
- 出错的只有一种：从 t < 0 的指针加偏移走到 t ≥ 0（由局部量的地址去读栈传参数）。这在 C 语义下是越界，这里作为假定不支持。可选的检查：只对"`lea` 之后紧跟立即数访存"这种局部形式做越界判断并报错，不做数据流。

现在 `frame-pass` 里的拷贝跟踪（值域、栈槽、边界标记、调用返回值）整体不需要。

### 4.11 函数属性与配置（用户定：每个函数可单独指定；看不懂的 sp 写法一律报错）

两个函数属性，命令行选项给全局默认值，函数上写的覆盖它。GNU 语法写在 `.asmp.function` 行（与 `abi=` 同一处），S 表达式写成 `(frame …)`、`(spill …)`。

**`frame=`**：这个函数的栈帧由谁管。

| 值 | 含义 |
|---|---|
| `auto`（默认） | 分析：标准指示（`.save`/`.restore`/`.frame`/`.local`/`.alloca`）与手写帧记录（`stp x29, x30, [sp, #-N]!; mov x29, sp` … `ldp x29, x30, [sp], #N`）都认；认不出的 sp、x29 用法**报错，不论这个函数溢出与否** |
| `strict` | 拒绝：只认标准指示；出现手写帧记录或直接写 sp 的指令就报错，报错里给出改写的建议（`.save`、`.frame`、`.local`、`.alloca`） |
| `raw` | 不分析：sp、x29 的任何写法都原样输出；这个函数不许溢出到栈（需要时报错） |

- "手写帧记录：都支持，可配置成分析算法和拒绝处理的报错流程"对应 `auto` 与 `strict`。
- "不溢出的函数里看不懂的 sp 写法也报错"对应 `auto`、`strict` 下的行为。`raw` 是显式的退出口：确实要写栈重对齐之类代码的函数标 `frame=raw`，代价是不能溢出到栈。
- 命令行：`--frame <auto|strict|raw>`（空格分隔，不是 `=`）。现有的 `--allow-sp-writes`（`sp-write-policy`：直接写 sp 时 allow/warn/error，`assembler/util/options.rkt:71`）与它重叠：`strict` 即 `error`，`auto` 即 `allow`。保留旧选项作别名，文档里写明对应关系（**A1 未做**：两组选项各自独立，`frame=raw` 的函数在 `--forbid-sp-writes` 下仍在 CFG 阶段被拒）。
- 报错都带源文件行号与语句原文，写明是哪一条规则、可以怎么改。

**`spill=`**：寄存器不够时溢出到哪里。

| 值 | 含义 |
|---|---|
| `auto`（默认） | 建了帧的：栈（入口预留，按 x29 寻址）。没建帧的：先用不被调用改写的空闲 NEON 寄存器（现状）；不够、或要溢出的是浮点/向量值时，溢出到栈（入口预留，按 sp 寻址；要求这个函数里 sp 处处是静态的） |
| `stack` | 只溢出到栈 |
| `neon` | 只溢出到 NEON 寄存器，不够时报错（现状里没建帧的函数的行为） |
| `none` | 不许溢出，需要时报错（即现有的 `--no-spill`） |

- 用户定："叶子函数可以溢出到栈"。没建帧的函数溢出到栈时，溢出区同样在入口预留（`sub sp, sp, #S`，每个 `ret` 之前还回），槽按 `[sp, #当前静态深度 + j]` 寻址。不借用红区：Linux AArch64 没有红区，Darwin 的 128 字节红区不可移植。
- "允许指定的缓冲区"：留一个取值 `spill=buffer`，配 `.spill-buffer xN, 字节数`（用户给出一个指向足够大内存的寄存器，溢出槽按它寻址）。语料里没有需求，**本设计只留出取值，不实现**；要做时它只是降低阶段多一种基址。
- 阶段 A 里 `auto` 保持现状的行为（没建帧的只用 NEON，不够时报错），阶段 B 才加上"溢出到栈"这一步，以保证阶段 A 的输出逐字节不变。

## 5. 假定与不支持

假定（不检查）：

- 由自己帧里的地址出发的指针运算不走到调用方的帧。
- 动态区里按 sp 的访问不越出动态区。

报错（`frame=auto` 与 `strict`；**不论这个函数溢出与否**，用户定）：4.4 末尾列出的形式。这与现状不同——现状只在要溢出时才检查。确实要写这些形式的函数标 `frame=raw`（4.11）。

影响面：`test/` 下的夹具里有非标准写法的（例如 `sp-write-discipline-test.rkt`、白名单测试里的报错用例），要么期望改成报错，要么加 `frame=raw`。语料（`crypto/asm`、`lib/`、`example/`）里没有非标准写法（已验证，第 1 节的统计）。

## 6. 模块落位

按 `docs/design-structure.md` 的三层：

| 文件 | 层 | 内容 |
|---|---|---|
| `parser/util/ast.rkt` | util | 新节点与帧引用的结构、`ast->string` |
| `pipeline/util/regalloc/frame-lift.rkt`（新，已实现） | util | 注记遍 `frame-annotate`；放在 regalloc 下是因为要用 `save-points.rkt` 的 `epilogue-load-locs` 判定结尾的 `.restore`。由 `assembler/util/stages.rkt` `prepare-allocation` 在内联展开之后、分配之前调用 |
| `pipeline/util/regalloc/frame-lower.rkt`（新） | util | 布局、基址、指令生成、合法化；吸收 `save-load.rkt` 的展开部分与 `sve-spill.rkt` |
| `pipeline/util/regalloc/save-load.rkt` | util | 只留 `analyze-save-load`（保存哪些、排槽） |
| `pipeline/util/regalloc/rewriter.rkt` | util | 删掉栈布局部分，溢出只生成 `(fref spill j)` |
| `pipeline/util/regalloc/spill-layout.rkt`、`save-points.rkt`、`frame-split.rkt` | — | 删除或大幅缩小（`frame-split` 的建帧/拆帧边界处理仍需要，见 8.3） |

受影响的读者：`semantic/util/use-def.rkt`、`control-flow.rkt`（新节点的 use/def 与块边界）、`pipeline/util/schedule.rkt`（帧引用的别名分析：现在按基址寄存器与偏移判，改成按帧引用判，更精确）、`codegen/util/emit.rkt`、`parser/util/gnu-writer.rkt`。

## 7. 阶段与门禁

| 阶段 | 内容 | 门禁 |
|---|---|---|
| A0 | 核对 8 节的未知项；确定 4.4、4.7、5 的未定项 | 本文定稿（完成） |
| A1 | 注记遍接入管线；`frame=`、`spill=` 属性与 `--frame`；认不出的写法报错；布局与输出不变 | 129 个输入的输出与诊断逐字节相同；`regen.sh check`；全套件不新增失败（**完成，2026-11-17，见下**） |
| A2 | `local` 写法与 `.local`（4.7）的解析、排槽与降低；`arg` 挪到 B1 | 同上；`bn_sqr` 改写后偏移全部相同（**完成，2026-11-17**，状态见 4.7 末尾） |
| B1 | 溢出区移到入口预留；`arg`/`arg.i`；分配器生成带 `spill` 注记的溢出访问；降低按布局重算带注记的立即数；删 `spill-layout.rkt` 与 `rewriter.rkt` 的布局逻辑；`spill=stack`、`spill=neon` | 13 个 deflate 函数输出变化，过差分测试（`lib/deflate01` 的本机测试）；`regen.sh gate`；lan-150 的 SVE 测试 |
| B2 | 评审探针回归：`reviews/rktasm-spill-placement/` 的十一套探针，每个或运行正确或在提升时报错 | 结果错为 0（无效用例与动态区假定除外，逐个列出） |
| B3 | 两轮独立的对抗性评审 | 一轮没有发现 |

A1 的实现状态（已验证，2026-11-17）：

- 语料 129 个输入（`crypto/asm`、`rkttls/asm`、`rktasm` 的 `example`/`lib`/`test`/`benchmark`/`research`）：125 个汇编成功，接入前后输出逐字节相同；4 个是故意出错的夹具，其中 `save-load/008-unbalanced.d` 的诊断从原有的"load! 处栈不平衡"变成栈帧分析的报错，其余诊断不变。
- 分配之前带注记的 sp/x29 操作数 1404 个，分配之后仍是 1404 个；没带注记的 41 个都是 `mov x29, sp` 的目的操作数（此刻 x29 还不是帧指针）。
- `frame=`：`.asmp.function`、`.function`、S 表达式 `(frame …)` 三处都认；`auto`/`strict` 下的问题作为"寄存器分配"阶段的错误带行号报出，有问题的函数不分配、不输出，其余函数照常；`raw` 不分析，要溢出到栈（含只有可伸缩的 z/谓词值要溢出）时报错（`rewriter.rkt`）。`raw` 函数里分配器借用临时寄存器时插入的 `str xN, [sp, #-16]!` / `ldr xN, [sp], #16` 仍然允许：它只要求 sp 是可用的栈指针，不依赖帧的布局。属性取值不分大小写；`.asmp.function` 行上拼错的属性名被忽略（既有行为），`.function` 行上报错。只用于内联的函数上的属性不检查。
- `spill=`：`auto`（现状）与 `none`（等于该函数 `--no-spill`）已实现；`stack`、`neon` 报"尚未实现"，在 B1 做。
- `--frame` 与 `--allow-sp-writes` 一组（`sp-write-policy`）目前各自独立：后者仍在 CFG 阶段对直接写 sp 的指令给警告或报错。合并成别名留到 B。
- 套件里因此改动注记规则的两处：`.alloca` 之后为静态平衡检查而写的 `add sp, sp, #n`（已建帧时接受，此后到复原之前 sp 不可读）；`addvl sp, sp, #k`（深度加 PL 分量）。

提交前的两路独立复审（2026-11-17）与处置：

- 注记遍：复审查出 5 类"接受了但状态或注记错"（帧有效期间写 w29；`add x29, sp, #n` 建帧之后的 x29 访问不注记；各路径 sp 不一致时到达结尾的 `.restore`——这一条现有管线已输出错码；汇合处 x29 状态不一致后的 x29 访问；入口到不了的块）。处置：指令的判定改写成白名单——提到帧寄存器的指令必须落在列出的形式里，其余报错；另加 `ret` 处 sp 回到入口深度、结尾 `.restore` 处 sp 等于 `.save` 之后的深度（有 `.alloca` 时要求帧指针有效）、静态深度不为负、wsp 与帧有效期间的 w29 一律不认、x29 状态三值（深度、不是帧指针、各前驱不一致）。复审的反例现在全部报错。
- 接线：`frame=raw` 对只有 SVE 溢出的函数不生效（已修）；一个函数有问题时全部函数都不分配（已改成只跳过有问题的）；属性取值的大小写与报错位置（已修）。
- 连带修的既有缺陷：内联展开把被内联函数体里的 `sp` 与零寄存器改名成虚拟寄存器（`semantic/util/inline.rkt` `rewrite-reg`），内联体里的 `mov x9, sp` 读到未定义的值。修后它们保持原样，内联之后照常经过栈帧分析。语料输出不变。
- 没有处置：`benchmark/gen-asm.rkt` 一类直接调 `run-pipeline` 的调用方不经过栈帧分析；`raw` 溢出的报错从分配器抛出、不带行号。

A1 没有做、原计划在 A 的：分配器生成带注记的溢出访问。原因：它只在布局改变时才有读者，与 B1 一起做才有可验证的结果。

粗估（**推断**）：A2 约 1–2 天；B 约 3–4 天，不含评审轮次。

## 8. 未知项的核对结果（2026-11-17）

| # | 问题 | 结论 | 档 |
|---|---|---|---|
| 1 | `.frame N` 的确切语义 | N 字节（对齐到 16）的局部槽在保存区**之上**，帧总大小 = 保存区 + N；`.frame` 本身只生成 `add x29, sp, #0`，空间由首个 `.save` 一起分配；用户按 `[x29, #保存区大小 + i]` 寻址。`.alloca xN, k` 生成 `sub sp, sp, xN, lsl #k`，结尾 `.restore` 之前由 `mov sp, x29` 或 `add sp, x29, #n` 复原（`save-load.rkt:287-306, 845-855, 936-955`） | 已验证 |
| 2 | 中途的 `.save`/`.restore` 与入口保存共用槽 | 是设计如此：槽表按寄存器全函数只排一个，"每个 save!/load! 独立查表"（`save-load.rkt:9-15, 273-290`）。入口 `.save all` 存了 x19 之后，中途 `.save x19` 写同一个槽，盖掉调用方的值。评审 4 的那个不溢出也错的探针就是这个 | 已验证（读代码）；修不修、怎么修不在本设计范围，另记 |
| 3 | `frame-split.rkt` 的限制能否去掉 | 限制的原因是溢出槽按 x29 寻址，只在建帧点与拆帧点之间成立（文件头）。入口预留之后溢出槽在建帧之前也已分配，可以按 sp 的静态深度访问，原因消失。但拆帧点之后（`.restore` 已恢复 callee-saved、sp 已回到入口附近）仍不能访问。阶段 B 先保留 `frame-split`，之后再评估建帧点一侧 | 推断（读了文件头，没读实现） |
| 4 | 没有帧指针的函数溢出 | 现状：GPR 溢出到不被调用改写的 NEON 寄存器（`'neon-regs` 策略），不够时报错；FPR 值必须先建帧（`rewriter.rkt:303-331`）。新设计不改这一点 | 已验证 |
| 5 | inline | `inline.rkt` 里与帧有关的只有函数边界：形参的入口 move 插在"入口前缀"（标签、`.save`、帧记录压栈、建帧）之后，返回 move 插在结尾的 `.restore` 与 `ret` 之前（`:555-613`）。没有找到对内联模板里出现帧指示的检查。提升放在 inline 之后（与现在的分配同一时机，`stages.rkt` `prepare-allocation`），拿到的是展开后的函数 | 已验证前半；内联模板自带 `.save` 时会怎样，未确证 |
| 6 | 调度器 | 指示一律是硬屏障；写 sp、x29、x30 的指令是屏障（`schedule.rkt:515-531`）。访存别名按基址寄存器与偏移判。4.3a 的形式下指令不变，调度器不用改。条件：调度看到的偏移与降低之后的偏移对别名关系的判断一致——用户的引用之间一致（同一锚点下平移相同），溢出槽与用户的引用不在同一区域 | 已验证屏障规则；调度相对分配、降低的先后未读 |
| 7 | deflate 的产物门禁 | `lib/deflate01` 没有已提交的 `.S`（`git ls-files` 0 个），阶段 B 之后它的 13 个函数输出变化只能靠它自己的本机测试验证 | 已验证 |
| 8 | 手写帧记录的夹具 | `test/` 下 13 个文件含 `stp x29, x30, [sp, #-N]!`：`rewriter-multiround-test`、`rewriter-spill-round-test`、`regalloc-spill-native-test`、`sve-runtime-test`、`sve-streaming-native-test`、`save-scalable-test`、`frame-directive-test`、`sp-write-discipline-test`、`schedule-review2-test`、`atom-test`、`text-section-test`、`parser-test`、`save-load/009-save-pre-index.d`。`lib/`、`example/`、`crypto/asm` 里 0 个 | 已验证 |

核对带来的三处修订：

1. **IR 的形式**改成注记（4.3a）。原因是四处 MRS 匹配。
2. **CFI 不用动**（4.6 第 5 点）。
3. **栈传参数在语料里没有用例**；真正依赖保存区大小的现有写法是 `.frame` 的局部槽（4.7）。

新增的风险：

- `ast-reg` 子结构的 `equal?` 与 `struct-copy`（4.3a 末尾），未核对。
- 9.1 选"手写帧记录一律报错"时要改写 13 个测试文件，其中 `rewriter-multiround-test.rkt` 的 116 个用例大部分是这种写法。选"识别成建帧"时不用改，但提升要多认 `stp`/`ldp` 的前后变址形式。

修订后的粗估（推断）：阶段 A（注记、降低为恒等、分配器生成带注记的溢出访问）约 2–3 天；阶段 B（溢出区移到入口、删 `spill-layout.rkt` 与 `rewriter.rkt` 的布局逻辑、`save-load.rkt` 的总大小里加溢出区）约 3–4 天；不含评审轮次。

## 9. 已定与待定

已定（用户，2026-11-17）：

1. 手写帧记录压栈：两种都支持，每个函数可单独指定——分析（`frame=auto`）与拒绝并报错（`frame=strict`）。上层的选项设计见 4.11。
2. 不溢出的函数里看不懂的 sp 写法：报错。退出口是 `frame=raw`（4.11、第 5 节）。
3. 没有帧指针的函数：叶子函数可以溢出到栈；指定缓冲区的做法留出取值、暂不实现（4.11 `spill=`）。

4. 局部槽与栈传参数的写法（4.7）：`local`/`local.名字`/`arg`/`arg.i` 与 `.local 名字, 字节数[, 对齐]`。

按建议处理（用户未另作指示）：

1. `frame=`、`spill=` 两个属性的名字与取值按 4.11。
2. 从 `v9.3-dev` 另开分支实现，带走测试、探针（`reviews/rktasm-spill-placement/`）与本文；`fix/rktasm-spill-placement`（检查点 `d3000a59a6`）留作参照，不合入。白名单实现里可复用的只有 sp 状态机的转移规则。
