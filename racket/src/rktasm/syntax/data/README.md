# syntax/data 数据文件说明

## 目录结构

```
syntax/data/
├── generated/                    # 从 MRS JSON 生成 (driver/ 下的生成器)
│   ├── instruction-spec.rktd     # 指令规范: 编码、模板、约束 (gen-instruction-spec; syntax/component/spec.rkt 等读)
│   ├── assembly-grammar.rktd     # MRS 汇编语法 (gen-assembly-grammar; grammar/component/store.rkt 读)
│   ├── encoding-layout.rktd      # MRS 编码的 32 位布局 (gen-encoding-layout; grammar/component/reference.rkt 读, .inst 用)
│   ├── sysreg-access.rktd        # 系统寄存器的读写方向 (gen-sysreg-table 写; 生成 assembly-grammar 时读)
│   └── sysreg-table.rktd         # 具名系统寄存器 (gen-sysreg-table, 读 Registers.json; syntax/component/sysreg.rkt 读)
│
├── cached/                       # 派生数据, 从 instruction-spec.rktd 与 custom-aliases.rktd 重建 (driver/gen-cached.rkt)
│   ├── index-mnemonic.rktd       # 按助记符索引
│   ├── index-layer1.rktd         # Layer1 类索引
│   ├── index-layer2.rktd         # Layer2 签名索引
│   ├── integrated-table.rktd     # 整合查找表
│   └── index-alias-transform.rktd # 取值需要变换的别名 (syntax/component/validator.rkt 读)
│
├── custom-aliases.rktd           # 手写: MRS 之外的汇编器写法与取值变换别名 (validator、gen-cached 读)
├── reference-unknown.rktd        # 手写: clang 21 与 GNU as 2.42 都不认识的编码 (grammar/component/reference.rkt 读; 评审 2 V-11)
├── alias-map.rktd                # 只被只有测试使用的 syntax/component/alias.rkt 读
├── instruction-aliases.rktd      # 没有读者 (见文末)
├── instruction-constraints.rktd  # 没有读者 (见文末)
├── layer2-types.rktd             # 没有读者 (见文末)
├── layer3-summary.rktd           # 没有读者 (见文末)
├── layer3-types.rktd             # 没有读者 (见文末)
└── README.md                     # 本文件
```

## 数据关系

```
instruction-spec.rktd (核心)
    │
    │  encoding → (mnemonic, template, constraints)
    │
    ├──→ template ──→ Layer2 签名  (parse-template-signature 计算)
    │                    │
    │                    └──→ Layer1 类  (layer2->layer1 计算)
    │
    └──→ constraints ──→ Layer3 约束 (直接存储)
```

## 文件格式

### generated/instruction-spec.rktd

唯一的核心数据文件，包含从 MRS JSON 提取的完整指令规范。

```scheme
;; 格式: (encoding-id mnemonic template ((field constraint) ...))

("ADD_64_addsub_shift" add "XZR, XZR, XZR, LSL, UInteger"
  (("Rd" (reg-range 0 31))
   ("Rn" (reg-range 0 31))
   ("Rm" (reg-range 0 31))
   ("imm6" (imm-range 0 63 1))))

("LDR_64_ldst_pos" ldr "XZR, [SP UInteger]"
  (("Rt" (reg-range 0 31))
   ("Rn" (reg-range 0 31))
   ("imm12" (imm-range 0 4095 1))))
```

逻辑立即数编码 (`*_log_imm`, 操作数 `imm__bitmask_x/w`) 的 N:immr:imms 是位掩码的
编码而非取值范围, 生成器以一条 `bitmask-imm` 约束代替 immr/imms 的 `imm-range`:

```scheme
("AND_64_log_imm" and "SP, XZR, UInteger"
  (("Rn" (reg-range 0 31))
   ("Rd" (reg-range 0 31))
   ("imm__bitmask" (bitmask-imm 64))) ...)
```

SVE 逻辑立即数 (`and/orr/eor/dupm` 的 `imm13`) 写作 `(bitmask-imm elem)`: 位宽取 Z
寄存器的元素大小 (.b/.h/.s/.d → 8/16/32/64), 由 validator 按操作数代入。

带 ≥2 个 imm* 字段的编码与立即数移位编码另有按操作数位置的约束 `("@N" ...)`
(N 与 validator 的第 N 个操作数同号), validator 遇到 `@` 键时只按位置取约束;
移位量写作 `(shift-imm left|right)`, 按操作数中最小的元素大小代入范围。

32 位位域/提取编码 (sf='0' 且 N='0': UBFM/SBFM/BFM/EXTR 的 W 形式) 的 immr/imms
在 MRS 中仍写作 6 位任意值, 生成器按 ARM ARM 收窄为 `(imm-range 0 31 1)`。

文件末尾有一段手工追加的 movz/movk 带 shift 变体, 重新生成时须保留。

### cached/index-layer1.rktd

助记符到 Layer1 类的索引。

```scheme
;; 格式: (mnemonic (layer1-class ...))

(add (c2 c3 c4 c5))
(ldr (c1m c2m))
(ret (c0))
```

### cached/index-layer2.rktd

(助记符, Layer1类) 到 Layer2 签名的索引。

```scheme
;; 格式: ((mnemonic layer1-class) (signature ...))

((add c3) ((gpr-64 gpr-64 immediate) (simd-vector simd-vector simd-vector)))
((ldr c1m) ((gpr-64 memory) (gpr-32 memory)))
```

### cached/integrated-table.rktd

完整的层级查找表，用于验证时快速查找。

```scheme
;; 格式: (mnemonic (layer1 (layer2-sig (encoding ...) ...) ...) ...)

(add
  (c3
    ((gpr-64 gpr-64 immediate)
      ("ADD_64_addsub_imm" "SP, SP, UInteger" (...))
    )
    ((simd-vector simd-vector simd-vector)
      ("ADD_asimdsame_only" "VUInteger.8B, VUInteger.8B, VUInteger.8B" (...))
    )
  )
)
```

## 生成命令

在 `racket/src/rktasm` 下运行 (默认路径都相对 cwd)。MRS JSON 先由
`data/aarchmrs/prepare-aarchmrs.sh` 解包到 `data/aarchmrs/cache/` (见 `data/aarchmrs/README.md`);
`gen-instruction-spec.rkt` 与 `gen-sysreg-table.rkt` 的默认 JSON 路径不在那里, 须用 `-j` 指定。

### 从 MRS 生成核心数据

```bash
MRS=data/aarchmrs/cache/AARCHMRS_OPENSOURCE_A_profile_FAT-2025-12

# 生成 instruction-spec.rktd
racket driver/gen-instruction-spec.rkt -j $MRS/Instructions.json

# 生成 sysreg-table.rktd 与 assembly-grammar.rktd (后者读前者)
racket driver/gen-sysreg-table.rkt -j $MRS/Registers.json
racket driver/gen-assembly-grammar.rkt -j $MRS/Instructions.json

# 可选参数:
#   -j <path>  指定 JSON 路径
#   -o <path>  指定输出文件路径
```

### 重建缓存文件

```bash
# 从 instruction-spec.rktd 重建所有缓存
racket driver/gen-cached.rkt

# 可选参数:
#   -s <path>  指定 instruction-spec.rktd 路径
#   -c <dir>   指定缓存输出目录
```

### 完整重建流程

```bash
# 1. 从 MRS JSON 提取核心数据
racket driver/gen-instruction-spec.rkt -j $MRS/Instructions.json
racket driver/gen-sysreg-table.rkt -j $MRS/Registers.json
racket driver/gen-assembly-grammar.rkt -j $MRS/Instructions.json

# 2. 重建所有缓存
racket driver/gen-cached.rkt
```

`driver/gen-variant-indexes.rkt` 与 `driver/extract/cache-rebuilder.rkt` 也写 `cached/`, 但输出与已提交
文件不同, 不要用 (见 `driver/README.md`)。

## Layer 计算规则

### Layer2 签名 (从模板计算)

模板字符串通过 `parse-template-signature` 解析为类型签名：

```
"XZR, XZR, XZR"         → (gpr-64 gpr-64 gpr-64)
"VUInteger.8B, [SP]"    → (simd-vector memory)
"ZUInteger.B, PUInteger/M, ZUInteger.B" → (sve-z sve-p sve-z)
```

### Layer1 类 (从 Layer2 计算)

Layer2 签名通过 `layer2->layer1` 计算结构类：

```
(gpr-64 gpr-64 gpr-64)           → c3     (3个操作数)
(gpr-64 memory)                   → c1m    (1个操作数+内存)
(gpr-64 gpr-64 memory immediate)  → c2m1   (2个+内存+1后)
```

计算规则：
1. 找到 `memory` 类型的位置 (如果有)
2. `pre` = memory 之前的操作数数量 (或总数)
3. `post` = memory 之后的操作数数量
4. 类名 = `c{pre}[m[{post}]]`

## 统计

- 总编码数: 4349
- 助记符数: 1527
- Layer1 类: 13 种
- Layer2 签名: ~200 种
- Layer3 约束类型: 7 种

## 没有读者的文件（只标注，不删除）

下列文件在本目录里，但没有任何模块、测试或脚本读它们（2026-11-08 在 9a48587076 上按文件名
grep 全部 .rkt/.py/.sh；生成器写它们不算读）。按用户决定（`docs/merge-review-2026-11-08.md` §5）
不删除。

| 文件 | 写者 | 内容 |
|---|---|---|
| `instruction-constraints.rktd` | `driver/extract/constraint-extractor.rkt` | 编码 → 字段约束；同样的约束在 `generated/instruction-spec.rktd` 每个条目的约束字段里（抽查 `ADD_64_addsub_imm` 相同） |
| `layer3-summary.rktd` | 同上 | 约束统计 |
| `layer2-types.rktd` | 无（手写） | Layer2 操作数类型说明 |
| `layer3-types.rktd` | 无（手写） | Layer3 约束类型说明 |
| `instruction-aliases.rktd` | `driver/extract/alias-extractor.rkt` | MRS 别名表；运行时用的 MRS 别名由 `driver/gen-instruction-spec.rkt` 写成 `instruction-spec.rktd` 的 `<父编码>=<别名>` 条目 |

`alias-map.rktd` 只被只有测试使用的 `syntax/component/alias.rkt` 读（见 `../README.md`）。
