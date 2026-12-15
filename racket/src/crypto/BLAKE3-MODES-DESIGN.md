# BLAKE3 keyed_hash / derive_key 模式设计

状态：已实施（2026-12-15），macOS arm64 的 CS 和 BC 已验证，Windows 未验证；设计经过两轮复审，实现经过一轮两路独立复审（见 §9）。
基线：`v9.3-dev` @ a3111cd272（9.3.36）。
目标分支：从 `v9.3-dev` 切 `feat/blake3-modes`，只在本地提交，不推远端。

## 0. 结论

- 现状：rktcrypto 的 BLAKE3 只实现了 `hash` 模式。`keyed_hash` 和 `derive_key` **没有实现**，
  不是“实现了但没暴露”：上下文里没有存模式标志位，所有 `compress` 调用都不带模式位。
- 改动范围：
  - C 核心约 40 行，分发层约 50 行；
  - 新增 1 个 `#%kernel` 原语，CS 和 BC 各一份，BC 的 `EXPECTED_PRIM_COUNT` 加 1，版本号加 1；
  - collects 新增 6 个 MAC 函数和 1 个 KDF 函数；
  - 文档和测试。
- 估计工时 6–8 小时，含两种 VM 的构建和一轮复审，分项见 §8。
- 红线：`hash` 模式的输出逐字节不变，吞吐变化在 ±2% 以内（§6.4）。

## 1. 讲解：BLAKE3 的三种模式

### 1.1 共同结构

BLAKE3 压缩函数的输入：

| 输入 | 宽度 | 含义 |
|---|---|---|
| `cv` | 8 × u32 | 链值（chaining value） |
| `block` | 64 字节 | 消息块 |
| `counter` | u64 | 叶子节点为 chunk 序号，根节点为输出块序号 |
| `block_len` | u32 | 本块有效字节数 |
| `flags` | u32 | 域分离标志位 |
| 常量 | 4 × u32 | IV 的前 4 个字 |

输入先切成 1024 字节的 chunk：

1. 每个 chunk 内部按 64 字节块链式压缩，得到该 chunk 的 CV。
2. 各 chunk 的 CV 两两合并成 parent 节点，组成二叉树。
3. 树根的压缩带 `ROOT` 标志。递增 `counter` 可以产生任意长度的输出（XOF）。

**key words** 有两个用途：作为每个 chunk 的初始 `cv`，以及作为每个 parent 节点压缩时的 `cv`。
在 `rktcrypto_blake3.c` 中，key words 存放在 `ctx->key`：
- `chunk_reset`（92 行）把它复制到 `ctx->cv`；
- `parent_cv`（165 行）把它作为 parent 压缩的 `cv` 传入。

标志位（取值由规范定义）：

| 标志 | 值 | 本实现现状 |
|---|---|---|
| `CHUNK_START` | 1 << 0 | 已用 |
| `CHUNK_END` | 1 << 1 | 已用 |
| `PARENT` | 1 << 2 | 已用 |
| `ROOT` | 1 << 3 | 已用 |
| `KEYED_HASH` | 1 << 4 | 未用（第 22 行注释） |
| `DERIVE_KEY_CONTEXT` | 1 << 5 | 未用 |
| `DERIVE_KEY_MATERIAL` | 1 << 6 | 未用 |

### 1.2 三种模式的区别

三种模式只有两处不同：key words 的取值，以及每次压缩额外 OR 进哪个模式位。

| 模式 | key words | 每次压缩额外 OR 的标志 |
|---|---|---|
| `hash(input)` | IV | 无 |
| `keyed_hash(key, input)` | 32 字节 `key` 按小端解析为 8 个 u32 | `KEYED_HASH` |
| `derive_key` 第 1 段：处理 `context` | IV | `DERIVE_KEY_CONTEXT` |
| `derive_key` 第 2 段：处理 `material` | 第 1 段输出的 32 字节，按小端解析 | `DERIVE_KEY_MATERIAL` |

“每次压缩”包括所有压缩：chunk 内的每一块、每个 parent 节点、根节点的每个输出块。
漏掉任何一处，输出都与规范不符。

如果只漏了 parent 那一处，单 chunk 输入（≤ 1024 字节）的结果仍然正确，错误不会暴露。
因此测试必须覆盖多 chunk 的输入长度（§6.1）。

`derive_key` 分两段执行：

1. 以 `DERIVE_KEY_CONTEXT` 模式哈希 context 字符串，取 32 字节输出，作为 context key。
2. 以 context key 作为 key words，以 `DERIVE_KEY_MATERIAL` 模式哈希 key material，输出所需长度。

### 1.3 安全语义和用途

**`keyed_hash`**：以 32 字节密钥为参数的 PRF，可以直接用作 MAC。用途与 HMAC-SHA256 相同，区别如下：

- 压缩次数：一次性 HMAC-SHA256 比直接哈希多 3 次压缩（ipad 块、opad 块、外层摘要块）；keyed_hash 不多压缩。
- 密钥长度：HMAC 接受任意长度的密钥，keyed_hash 只接受 32 字节。
  其他长度的密钥要先用 `derive_key` 或 HKDF 导出 32 字节。
- 输出长度：keyed_hash 的输出长度可选，HMAC 的输出长度固定为摘要长度。
- 长度扩展攻击：两者都不受影响。BLAKE3 依靠 `ROOT` 标志，使根节点压缩与非根节点压缩成为不同的函数。

**`derive_key`**：KDF，用途与 HKDF 相同。

- 规范对 context 字符串的要求有三点：写死在代码里、全局唯一、限定于具体应用。
  推荐格式是“应用名 + 提交时间戳 + 用途”。
- 可变数据（用户 ID、会话号等）放进 key material，不要放进 context。
- key material 不能是口令。口令应先经过 Argon2id 或 scrypt 处理，这两个函数已在 `racket/crypto/kdf` 中提供。
- 熵分布不均匀的 material（例如 DH 共享秘密）能否不经 Extract 步骤直接输入，**本文未确证**：
  规范原文没有核对，实施前需要查阅。在核对之前，文档不对此作承诺。

**域分离**：三种模式使用的标志位不同，同一字节串在三种模式下的输出彼此独立。

**输出前缀性质**（三种模式都有）：

- 根节点输出只依赖输出块计数器，与请求的长度无关。因此短输出就是长输出的前缀：
  - `keyed_hash(k, m)` 的 16 字节输出等于其 32 字节输出的前 16 字节；
  - `derive_key(c, km)` 的 32 字节输出是其 64 字节输出的前缀。
- 由此得到两条使用规则：
  - 不同用途的密钥必须使用不同的 context 来派生，不能只靠输出长度区分；
  - 验证 MAC 时，标签长度必须是协议规定的固定值，不能按收到的标签长度去比较。

## 2. 现状（v9.3-dev）

| 层 | 位置 | 现状 |
|---|---|---|
| C 核心 | `racket/src/crypto/rktcrypto_blake3.c` | 只有 `core_init/update/final`；`core_init`（101 行）的 103 行把 `key` 设为 IV；5 处 `compress` 调用都不带模式位 |
| 上下文结构 | `rktcrypto_digest.h:199` `rktcrypto_blake3_ctx_t` | 有 `key[8]` 字段，没有 `flags` 字段 |
| 分发层 | `rktcrypto_digest.c` | `rktcrypto_digest_init` 对 `F_BLAKE3` 调 `core_init`；`ctx_valid`（72 行）校验 BLAKE3 的长度字段和栈字段，不涉及 flags |
| 内核原语 | CS `racket/src/io/crypto/main.rkt`；BC `racket/src/bc/src/crypto.c` | `crypto-digest-init!/update!/final!/oneshot!`，按算法符号分发 |
| collects | `racket/collects/racket/crypto/{digest,mac,kdf}.rkt` | digest 支持 `'blake3`；mac 只有 HMAC 和 SipHash；kdf 有 HKDF、PBKDF2、Argon2id、scrypt |

`rktcrypto_blake3.c` 中的 5 处 `compress` 调用：

| 行 | 函数 | 用途 |
|---|---|---|
| 124 | `chunk_compress_full_block` | chunk 内的非末块 |
| 139 | `chunk_output_cv` | chunk 末块，产生 chunk CV |
| 178 | `parent_cv` | parent 节点，标志硬编码为 `BLAKE3_PARENT` |
| 245 | `core_final` | 多 chunk 时当前 chunk 的末块 |
| 284 | `core_final` | 根节点输出（XOF 循环） |

`root_flags` 有两处赋值：240 行（单 chunk）和 271 行（多 chunk），284 行的根压缩使用这个值。
`parent_cv` 有两个调用者：`push_cv`（193 行）和 `core_final`（256 行）。

## 3. 设计

### 3.1 C 核心（`rktcrypto_blake3.c`、`rktcrypto_digest.h`）

1. **新增字段。** 在 `rktcrypto_blake3_ctx_t` 的 `key[8]` 之后增加 `uint32_t flags`。
   - 取值只能是 0、`KEYED_HASH`、`DERIVE_KEY_MATERIAL` 三者之一。
     `DERIVE_KEY_CONTEXT` 只在第 1 段内部使用，不会出现在交给 Racket 的上下文里。
   - **大小不变。** 64 位平台上 sizeof 仍为 1912 字节：新字段正好占用原来 `blocks_compressed`
     与 `chunk_counter` 之间的 4 字节填充。i386 上从 1904 字节变为 1908 字节。
   - **偏移变化（64 位平台，已用探针程序实测）。** `flags` 在 32；`cv`、`block`、`block_len`、
     `blocks_compressed` 各后移 4 字节，到 36、68、132、133；
     `chunk_counter`（136）和 `cv_stack_len`（1904）的偏移不变。
     i386 SysV 上 u64 按 4 对齐，这两个偏移从 132、1900 变为 136、1904（推断，未在 i386 实测）。
     `crypto-digest.rktl` 第 317–331 行写死了 136 和 1904 两个偏移，所以这些测试不受影响。
   - **大小上限。** 1912 字节与 `RKTCRYPTO_DIGEST_CTX_MAXSIZE`（2048）只差 136 字节。
     在 `rktcrypto_digest.c` 中加一条编译期断言：`sizeof(union digest_ctx) <= RKTCRYPTO_DIGEST_CTX_MAXSIZE`。
     这个约束是实际存在的：`rktcrypto_kdf.c:31`、`rktcrypto_scrypt.c:21,22,75,76` 和
     `asm/tests/test_untrusted_inputs.c` 都按 MAXSIZE 在栈上开数组。
     目前 `racket/src/crypto` 下没有 `_Static_assert` 的先例。为了兼容 BC 用到的所有编译器，
     改用 `typedef char rktcrypto_digest_ctx_fits[(cond) ? 1 : -1];`。
2. **移动标志定义。** 把三个模式标志的 `#define` 移到 `rktcrypto_digest.h`，供分发层使用。
   同时更新三处注释：`rktcrypto_blake3.c` 第 6 行的 “not exposed yet”、第 22 行，
   以及 `rktcrypto.h` 中 `rktcrypto_digest_init` 的说明。
3. **新增初始化函数** `rktcrypto_blake3_core_init_mode(ctx, const uint32_t key[8], uint32_t flags)`。
   `core_init` 改为调用 `init_mode(BLAKE3_IV, 0)`。
4. **模式位只在一处加入，以免同一个模式位在两处被重复 OR：**
   - 124、139、245 行：在 `flags` 实参上 OR `ctx->flags`；
   - `parent_cv` 增加一个 `flags` 形参，由 `push_cv` 和 `core_final` 传入 `ctx->flags`，178 行 OR 这个形参；
   - 240 和 271 两处 `root_flags` 赋值 OR `ctx->flags`，284 行不改。

   `compress` 函数本身的签名不变。
5. **新增** `rktcrypto_blake3_context_key(const unsigned char *s, intptr_t len, uint32_t out[8])`，步骤为：
   1. 调用 `init_mode(IV, DERIVE_KEY_CONTEXT)`；
   2. update context 字符串；
   3. final 得到 32 字节，按小端解析成 8 个字；
   4. 对临时上下文和 32 字节缓冲调用 `rktcrypto_secure_clear`。
      该函数的签名是 `(unsigned char *buf, intptr_t start, intptr_t end)`，
      清除结构体和 `uint32_t` 数组时转型为 `unsigned char *` 并传 `0, sizeof(...)`。
      声明经 `rktcrypto_digest.h` → `rktcrypto_private.h` → `rktcrypto.h` 可见，不需要新增 include。

   context key 本身不是秘密，它由写死在代码里的 context 字符串算出。这里清除临时数据只是保持一致的做法。

`hash` 模式下 `ctx->flags == 0`，每处 OR 的都是 0，因此输出与现在逐字节相同。

### 3.2 分发层（`rktcrypto_digest.c`、`rktcrypto.h`）

新增 C 入口。没有 HASH 模式，因为 `rktcrypto_digest_init(RKTCRYPTO_BLAKE3, …)` 已经覆盖了这个功能：

```c
#define RKTCRYPTO_BLAKE3_MODE_KEYED       1
#define RKTCRYPTO_BLAKE3_MODE_DERIVE_KEY  2

RKTCRYPTO_EXTERN_NOERR int rktcrypto_blake3_init(unsigned char *ctx, intptr_t ctx_len, int mode,
                                                 const unsigned char *param,
                                                 intptr_t start, intptr_t end);
/* Initialize `ctx` as a BLAKE3 digest context in `mode`. For KEYED,
   param[start,end) is the key and must be exactly 32 bytes. For
   DERIVE_KEY, param[start,end) is the context string; the context is
   then ready to absorb key material. Returns 1, or 0 on an unknown
   mode, a key that is not 32 bytes, or a ctx_len that is too small. */
```

- **产物格式。** 初始化后的上下文与 `rktcrypto_digest_init(RKTCRYPTO_BLAKE3, …)` 的产物格式相同，
  之后的 update/final 沿用 `rktcrypto_digest_update/final`，算法号仍为 `RKTCRYPTO_BLAKE3`。
  不新增算法号，`digest-algorithms` 不变。
- **放置位置。** 函数放在 `rktcrypto_digest.c`，因为拷入拷出依赖该文件中的 `union digest_ctx`。
  做法与 `rktcrypto_digest_init` 相同：先在本地 union 上初始化，再 memcpy 到 `ctx`。
- **`ctx_valid` 新增检查。** `F_BLAKE3` 分支增加条件 `flags ∈ {0, KEYED_HASH, DERIVE_KEY_MATERIAL}`。
  - `flags` 不作下标，这条检查与内存安全无关；它的作用是拒绝损坏的上下文，
    并保证 `DERIVE_KEY_CONTEXT` 不能从外部进入。
  - **有意不检查** flags 与 key words 是否一致，例如 flags 为 0 但 key 不等于 IV 的情况。
    能写 ctx 字节的人本来就能构造任意状态，这类检查不会增加任何保证。
- **本地副本清除。**
  - 清除对象：update/final 在 `F_BLAKE3` 且 `flags != 0` 时的本地 union；init 时的本地 union，以及 init 收到的密钥。
  - 清除时机：本地 union 被拷入之后的**每一个出口**，包括 `ctx_valid` 失败返回和 `len == 0` / `out_len == 0`
    这类提前返回。函数改为单出口加 `goto done`，在 done 处统一清除。
  - 理由：在 keyed 模式下，union 中的 key words 就是密钥；在 derive-key 模式下，
    union 中的 `block`/`cv` 含有 key material 或由它派生的状态。
  - hash 模式和其他算法族不加清除。
- **清除覆盖不到的位置，如实说明：**
  - 核心函数自己栈帧里的副本：`compress` 的 `s[]`、`parent_cv` 的 `block`/`full`、`core_final` 的 `root_cv`/`root_block`/`words`/`blk`。
  - 方案：`core_final` 在 `ctx->flags != 0` 时，于返回前清除 `root_cv`、`root_block`、`words`、`blk`。
    这只是一个分支，hash 模式不受影响。
  - 以上是初版范围。D4 改定后，密钥模式下调用方的局部数组也清除，`compress` 的局部变量由分发层的
    `scrub_stack` 覆盖，做法和实测见 §9 的“D4 实施”。
- **派生文件需要手工修改，不整体重新生成：**
  - `rktcrypto.rktl`（该文件是选择性维护的）：
    - 加两个常量，仿照 22 行 `RKTCRYPTO_DIGEST_CTX_MAXSIZE` 的写法：
      `(define-constant RKTCRYPTO_BLAKE3_MODE_KEYED 1)` 和 `(define-constant RKTCRYPTO_BLAKE3_MODE_DERIVE_KEY 2)`；
    - 加一条 `define-function`：
      `int rktcrypto_blake3_init ((*ref unsigned-8) ctx) (intptr_t ctx_len) (int mode) ((*ref unsigned-8) param) (intptr_t start) (intptr_t end)`。
  - `rktcrypto.def` 和 `rktcrypto.inc` 各加一项。
  - `main.rkt` 使用这两个常量，不写死数字。

### 3.3 内核原语（CS + BC）

```racket
(crypto-blake3-init! mode ctx param)   ; mode ∈ 'keyed 'derive-key
```

- **参数顺序与 `crypto-digest-init!`（`(alg ctx [outlen])`）一致，模式放在第一个。** arity 固定为 3。
- **参数检查：**
  - `ctx`：沿用 `check-ctx`，要求可变字节串且长度足够。
  - `param`：只检查 `bytes?`。密钥常常是不可变字面量，不能套用 `check-mutable-bytes`。
  - `mode` 非法，或 `'keyed` 下 `param` 长度不是 32 时，报参数错误。错误在 Racket 侧检查，
    不依赖 C 返回 0 后的通用失败信息。
- **CS：**
  - `racket/src/io/crypto/main.rkt` 定义并 provide 这个原语。`io/main.rkt:63` 用了 `all-from-out`，不需要另外修改。
  - `racket/src/cs/primitive/kernel.ss` 增加 `[crypto-blake3-init! (known-procedure/single-valued 8)]`（arity 3，mask 为 8）。
- **BC：**
  - `racket/src/bc/src/crypto.c` 增加 `crypto_blake3_init_bang`。
    `CRYPTO_PRIM("crypto-blake3-init!", …, 3, 3)` 必须**追加在 `scheme_init_crypto` 列表末尾**，
    插在中间会改变已有原语在编译代码中的位置。
  - `racket/src/bc/src/schminc.h:18` 的 `EXPECTED_PRIM_COUNT` 从 1809 改为 1810；
    `crypto.c:1045` 注释中的 “by 36” 改为 “by 37”。
  - `RKTCRYPTO_UNAVAILABLE` 构建：该分支下 `CRYPTO_PRIM` 宏把每个名字注册为 `unavailable` 过程，
    新原语随同一行 `CRYPTO_PRIM` 自动注册，原语计数在两种构建下一致，调用时报不可用错误。
- **版本号：** 新增 `#%kernel` 原语后必须升版本号，否则新名字到不了 `racket/base`。
  `racket/src/version/racket_version.h` 和 `pkgs/base/info.rkt` 两个文件都要改（上一次升版本的提交
  a3111cd272 改的就是这两个），从 9.3.36 升到 9.3.37；如果实施时 `v9.3-dev` 已经升过，在当时的版本上再加 1。
- **构建顺序：**
  1. 改完 `io` 后先运行 `make derived`，重新生成 `io/compiled/io.rktl` 和 `cs/schemified/io.scm`。
     `cs/schemified/io.scm` 是入库文件，必须随提交入库（`io/compiled/io.rktl` 不入库）。
     判据：`git diff --stat` 中派生文件只有 `io.scm`，其 diff 只含 `crypto-blake3-init!` 及其引用的
     `rktcrypto_blake3_init`、两个模式常量；出现其他改动说明派生产物与源码此前已失同步，停下处理；
  2. 再运行 `make cs`；
  3. BC 单独构建。

  按全局约定，这些命令都在 tmux 里执行。

  **全新 worktree 上的实际步骤（2026-12-15 实测）：** 上面的顺序在没有现成构建的树上走不通，
  因为 `make derived` 需要一个已构建的 racket，而带着 `kernel.ss` 新条目时第一次构建会失败：
  `expander.sls` 编译报 `attempt to reference unbound identifier crypto-blake3-init!`
  （入库的 `io.scm` 还没有这个定义）。实际步骤：
  1. 从已构建的树复制 `racket/src/ChezScheme/boot/pb`；
  2. 暂时去掉 `kernel.ss` 的新条目，`make base`；
  3. `raco pkg install -i --static-link --deps force --no-setup --skip-installed`
     安装 `pkgs/parser-tools-lib`、`pkgs/rackunit-lib`、`pkgs/testing-util-lib`、`pkgs/compiler-lib`，
     再对 `compiler raco parser-tools rackunit` 跑 `raco setup -D --no-pkg-deps`
     （不跑这一步时 `raco make` 命令不存在，`make derived` 失败）；
  4. `make derived`；失败时它会删掉 `racket/src/rktio/rktio.rktl`，用 `git checkout` 只恢复这一个文件；
  5. 加回 `kernel.ss` 条目，再 `make base`；
  6. `make bc-base`。

  全程设 `PLTADDONDIR` 为独立目录、`PLT_STARTUP_PACK=off`。

**不采用的方案：** 给 `crypto-digest-init!` 增加 param 参数。那个原语按算法符号分发，
param 只对 BLAKE3 有意义；加上以后，其余 18 个算法都要定义收到 param 时的行为。

### 3.4 collects API

**`racket/crypto/mac`**：与 HMAC 并列，结构与 `hmac-*` 对齐。

```racket
(blake3-mac-bytes key data
                  #:start [start 0] #:end [end (bytes-length data)]
                  #:length [len 32])                         → bytes?
(make-blake3-mac key)                                       → blake3-mac?
(blake3-mac? v)                                             → boolean?
(blake3-mac-copy m)                                         → blake3-mac?
(blake3-mac-update! m data #:start [start 0] #:end [end (bytes-length data)]) → void?
(blake3-mac-final! m #:length [len 32])                     → bytes?
```

- **`key` 的契约：** `(flat-named-contract 'blake3-key/c (λ (k) (and (bytes? k) (= 32 (bytes-length k)))))`。
  长度不对时直接报契约错误，不做隐式哈希。隐式哈希会让结果与规范和其他实现都不一致。
- **`#:length` 的契约：** `(integer-in 16 #f)`，即下限 16 字节。理由：标签短于 16 字节时伪造概率高于 2^-128；
  同时根据前缀性质（§1.3），调用方若有意截短，应在协议层明确约定长度。
  需要更短输出的场景不是 MAC 用途，可以改用 `blake3-derive-key` 或 `digest-bytes`。这一条列为待决 D6。
- **导出的契约（实施时定）：** `blake3-key/c` 和 `blake3-mac-length/c` 两个具名契约随模块导出，
  与 `hmac-algorithm/c` 的做法一致，文档中的签名引用它们。
- **内部表示：** `(struct blake3-mac (ctx [done? #:mutable]))`，`ctx` 是 rktcrypto 上下文字节串。
  update 和 final 直接调用 `crypto-digest-update!` / `crypto-digest-final!`，算法参数为 `'blake3`。
- **密钥驻留：与 HMAC 不同，需在文档中写明。**
  - 在小端主机上，keyed 上下文的 0–31 字节就是原始密钥，在 MAC 对象存活期间一直留在 GC 堆中。
  - 原因：每次 parent 压缩和根压缩都要用到 key words，所以不能像 `make-hmac` 那样只保留中间状态。
- **清除：**
  - `blake3-mac-final!` 用 `dynamic-wind` 确保输出后清除 `ctx`（`crypto-bytes-clear!`），final 抛异常时同样清除。
  - 没有 final 就被丢弃的 MAC 对象不会被清除。这一点写进文档；如果调用方需要，可以自己 final 一次。
- **`blake3-mac-copy`：** 复制 `ctx` 和 `done?`，与 `hmac-copy` 的做法一致。
  - 复制会产生一份新的密钥副本。
  - ctx 被清零后仍能通过 `ctx_valid`：全 0 等价于 flags 0、计数 0、栈长 0。
    所以防止复用完全依赖 `done?` 标志，测试要覆盖这一点。
- **`blake3-mac-bytes`：** 临时 ctx 用 `util.rkt` 中已有的 `call-with-secret-bytes` 分配，
  内部依次 init、update、final。update 因 `#:start`/`#:end` 越界抛出异常时，临时 ctx 同样会被清除。
- **一次性 C 入口：** 暂不加，是否需要由 §6.4 的测量决定（待决 D3）。

**`racket/crypto/kdf`**：

```racket
(blake3-derive-key context key-material #:length [len 32]) → bytes?
```

- `context` 的契约为 `(or/c string? bytes?)`，字符串按 UTF-8 编码（D1 已定）。空 context 允许。
- `key-material` 的契约为 `bytes?`。空 material 允许。
- `#:length` 的契约为 `exact-positive-integer?`，与 `hkdf` 相同；不设上限，输出由 `make-bytes` 分配，
  过大时由内存分配报错。`blake3-mac-*` 的 `#:length` 同样不设上限。
- 只提供一次性形式（待决 D2）。与 `hkdf` 只是部分一致：`hkdf` 的 `#:length` 是必填项，这里默认为 32。
- 实现：用 `call-with-secret-bytes` 分配临时 ctx，然后
  1. `(crypto-blake3-init! 'derive-key ctx context-bytes)`；
  2. update `key-material`；
  3. final，输出 `len` 字节。

**不改的部分：**
- `digest-bytes` 和 `make-digest` 不加 `#:key`。
- `hmac-algorithm?` 不变：`'blake3` 是 XOF，仍不能用于 HMAC。

### 3.5 文档（`crypto.scrbl`）

- “Message Authentication Codes” 一节新增 `blake3-mac-*`，内容包括：
  - 32 字节密钥要求；
  - 输出长度下限及前缀性质；
  - MAC 对象内含原始密钥；
  - 与 HMAC 如何选择（§1.3）；
  - 验证时用 `crypto-bytes=?`。
- “Key Derivation” 一节新增 `blake3-derive-key`，内容包括：
  - 规范对 context 的三点要求；
  - 可变数据放进 material；
  - material 不能是口令；
  - 前缀性质：不同用途使用不同 context。
- “Message Digests” 一节中 BLAKE3 段落（119–122 行）之后加一句，指向上面两节。

## 4. 分层归属

| 层 | 内容 |
|---|---|
| 计算层 | `rktcrypto_blake3.c`：压缩、树、模式位，不依赖 Racket |
| 组件层 | `rktcrypto_digest.c`：分发、上下文校验、本地副本清除；内核原语：参数检查与错误转换 |
| 驱动层 | `racket/crypto/mac`、`racket/crypto/kdf`：契约、默认值、清除时机、对外 API |

## 5. 不做的事

- BLAKE2b 的 keyed 和可变长度输出：核心已经有参数（见 `rktcrypto_digest.c` 中 F_BLAKE2B 分支的注释），本次不做。
- BLAKE3 的 SIMD 和多线程：属于 `ASM-ENHANCEMENT-PLAN.md` D3。
- 流式 derive-key：见待决 D2。

## 6. 验证

### 6.1 正确性

1. **官方测试向量。** 来源是 BLAKE3 规范仓库的 `test_vectors.json`。
   - 文件内容（2026-12-15 已取到原文件核对，sha256 `dcb91ea8…db32f624`）：35 个输入长度，
     每个给出 hash、keyed_hash、derive_key 三种输出，每种是 131 字节的扩展输出；
     输入第 i 个字节为 `i mod 251`；密钥是 32 字节 ASCII 串 `whats the Elvish word for friend`，
     context 是 `BLAKE3 2019-12-27 16:29:52 test vectors context`。
   - 选取长度：0、1、1023、1024、1025、2049、3073、8193、102400（都在文件的 35 个长度之内）。
     这些长度覆盖单 chunk、chunk 边界、多层 parent。
   - 每个长度同时验证 32 字节输出和 131 字节输出。
   - keyed 和 derive-key 用例分别写进 `crypto-mac.rktl` 和 `crypto-kdf.rktl`；
     同一组长度的 hash 列写进 `crypto-digest.rktl`（改动前那里只有 `"abc"` 和 `""` 两个官方向量）。
   - 这些是测试数据，不是外部代码，不违反“不 vendor 外部代码”的决定。
2. **hash 模式回归。** `crypto-digest.rktl` 中现有的 BLAKE3 用例，以及 `integration.rkt:69` 的 `"abc"` 向量，必须原样通过。
   - 基线：用 a3111cd272 未改动的 `rktcrypto_blake3.c` 编出的驱动程序，对文件中全部 35 个长度输出 131 字节，
     与官方 hash 列比较，35/35 逐字节相等（2026-12-15 实测）。所以“hash 输出逐字节不变”的判据
     等价于“改动后 35 个长度的 hash 输出仍等于官方 hash 列”。
3. **自检。** `rktcrypto_selftest.c` 中 keyed 和 derive-key 各两条 KAT：输入 1 字节（单 chunk，唯一的压缩就是根）
   和 3073 字节（4 个 chunk：压入第二个 chunk 时产生父节点，final 时折叠两个栈项，根是父节点），
   比较全部 131 字节输出（3 个根输出块）。
   - 现有的 KAT 表按“短输入 + 定长摘要”设计，放不下长输入，所以是独立函数 `test_blake3_modes`，
     走 `rktcrypto_blake3_init` + `rktcrypto_digest_update` + `rktcrypto_digest_final`；由现有自检入口调用。
   - 初版只用 2049 字节、比较 32 字节，实现复审用变异测试指出它漏检两处模式位（见 §9），因此改为上述两个长度。
   - 验收时做一次故障注入：临时去掉 `parent_cv` 的模式位，自检必须返回 0；验证后按文件恢复。
4. **差分测试。** 以 `b3sum --keyed`（密钥从 stdin 读入，被哈希的输入用文件参数）和
   `b3sum --derive-key <CONTEXT>` 作对照。
   - 随机 2000 组，长度在 0–20000 之间；
   - 每组随机切成多次 `update`，同时验证增量路径；
   - 非 UTF-8 的 bytes 形式 context 能否交给 b3sum 未确证，这部分只用 UTF-8 context。
   - 对照用 `b3sum` 1.8.9（D5）。
   - **实测结果（2026-12-15，复审修复之后）：** CS 2000 组（19,694,708 输入字节）0 不一致；
     BC 2000 组（19,924,256 输入字节）0 不一致。
5. **copy 语义。** 在超过 1024 字节的前缀之后执行 `blake3-mac-copy`，两个分支各自的结果
   应等于对应输入的一次性结果。

### 6.2 错误路径和篡改测试

- 原语 `crypto-blake3-init!`：
  - 密钥长度为 0、31、33；
  - mode 非法；
  - ctx 过小；
  - param 不是 bytes。

  以上各情况都应报错。
- collects 层：
  - 密钥长度不符时报契约错误；
  - `#:length` 小于 16 时报契约错误；
  - 已 final 的 MAC 再次调用 update 或 final 时报错；
  - copy 一个已 final 的 MAC 后，副本同样不能再使用。
- flags 篡改：把 keyed 上下文偏移 32 处的 u32（主机字节序，写法同现有测试的 `(system-big-endian?)`）
  改成 0x20、0x80 或 0x30，然后调用 `crypto-digest-update!` / `crypto-digest-final!`，都应报错。
  `flags` 前面只有 `key[8]`，偏移 32 在所有平台相同，这条测试不按字长门控。
- `racket/src/crypto/asm/tests/test_untrusted_inputs.c` 的 `test_digest`（第 145–191 行）中的逐字覆写循环，
  目前只覆盖 `rktcrypto_digest_init` 的产物。需要对 `rktcrypto_blake3_init` 的 KEYED 和 DERIVE_KEY 产物各跑一遍。
- 清除：`blake3-mac-final!` 之后 ctx 全为 0；`blake3-mac-bytes` 在 `#:end` 越界抛出异常后，临时 ctx 被清除。
  后一项需要在测试里截获 `call-with-secret-bytes` 分配的缓冲。
  **后一项没有实现**：`call-with-secret-bytes` 没有可供测试截获缓冲的入口，`blake3-mac-bytes` 和
  `blake3-derive-key` 的临时 ctx 清除只由代码阅读确认，没有测试覆盖。
- 并发：两个线程对同一个 MAC 对象调用 `blake3-mac-final!`，必须恰好一个得到 MAC、另一个得到异常
  （`crypto-mac.rktl`，4000 个对象）。

### 6.3 两种 VM

CS 和 BC 都跑以下测试，以输出 “Passed all” 为通过判据：
- `crypto-mac.rktl`
- `crypto-kdf.rktl`
- `crypto-digest.rktl`
- `crypto.rktl`
- `test_untrusted_inputs.c`

BC 还需要确认启动时原语计数检查通过。

运行方式：
- `.rktl` 文件由 `all.rktl` 第 30–38 行用 `load-in-sandbox` 加载；每个文件开头自行
  `(load-relative "loadtest.rktl")`，单独跑时用 `racket -f pkgs/racket-test-core/tests/racket/<文件>`。
- `test_untrusted_inputs.c` 由 `asm/tests/run-suite.sh lib` 编译并运行，它链接
  `racket/src/build/cs/c/rktcrypto/librktcrypto.a`，所以要在 `make cs` 之后跑；判据是该项输出 `PASS`。

**Windows。** `v9.3-dev` 支持 Windows x86_64（CS + BC）和 AArch64（CS），新 C 符号经 `rktcrypto.def` 导出。
本机无法验证，只有 `.github/workflows/ci_win.yml` 的三个任务能验证；功能子分支不推远端，
所以 Windows 结果在合入 `v9.3-dev` 并推送之后才有。合入和推送都要用户明确指示。
合入前这一项的状态记为“未验证”。

### 6.4 性能

- **红线：** `hash` 模式吞吐。用 `benchmarks/crypto-benchmark.rkt` 的 blake3 项，
  与改动前同机、同 VM 的构建交错 A/B，偏差不超过 ±2%。
  规程：改前、改后两个构建交替运行，各 15 轮，取各自吞吐的中位数比较；
  同时报告每个构建 15 轮的最小值和最大值。若构建自身的（最大−最小）/中位数超过 2%，
  测量噪声大于判据，结论记为“未确证”并加轮数重测，不判通过。
  `asm/BASELINE.md` 中的 1041 MB/s 只作量级参考，不作对照基线。
- **测量项（不设门槛）：** 64 字节和 1 KB 消息下，`blake3-mac-bytes` 与 `hmac-bytes 'sha256` 的单次耗时。
  - 两边都有固定开销：
    - `union digest_ctx` 对所有算法都是 1912 字节，每次 init/update/final 都会拷入拷出；
    - HMAC 侧另有两次 oneshot、Racket 侧的 `xor-block` 循环和 `bytes-append`。
  - 哪一边更快**未知**，以测量结果为准。

**实测结果（2026-12-15，Apple arm64，测量期间 load average 约 21，机器不空闲）：**

基线是 a3111cd272 未改动的构建（worktree `blake3-base`），改前、改后交替运行，各 15 轮。

| VM | 指标 | 改前中位数 [最小, 最大] | 改后中位数 [最小, 最大] | 改后/改前 |
|---|---|---|---|---|
| CS | blake3 1 MiB，MB/s | 1154.7 [1144.3, 1156.8] | 1157.3 [1136.0, 1158.4] | +0.22% |
| BC | blake3 1 MiB，MB/s | 1154.7 [1140.4, 1156.1] | 1155.6 [1152.0, 1157.8] | +0.08% |
| CS | blake3 64 字节 hash，ns/次 | 316.6 [314.5, 320.8] | 314.8 [313.3, 384.8] | −0.56% |
| BC | blake3 64 字节 hash，ns/次 | 1556.2 [1523.8, 1575.7] | 1534.4 [1509.7, 1558.1] | −1.40% |

- 红线指标（1 MiB 吞吐）：两种 VM 的中位数偏差都在 ±2% 以内，四组数据的（最大−最小）/中位数为
  0.50%–1.94%，都不超过 2%，按规程判通过。
- 64 字节 hash 是本次加测的项，不是红线。CS 改后一组有一个 384.8 的离群值，BC 两组的波动都超过 3%，
  按规程这一项记为“未确证”；中位数没有显示变慢。

`blake3-mac-bytes` 对 `hmac-bytes 'sha256` 的单次耗时（改后构建，各 3 次，取值范围）：

| VM | 消息长度 | blake3-mac-bytes | hmac-bytes 'sha256 |
|---|---|---|---|
| CS | 64 字节 | 756–757 ns | 1368–1385 ns |
| CS | 1 KB | 1551–1555 ns | 1709–1733 ns |
| BC | 64 字节 | 3.95–3.98 µs | 15.0–15.1 µs |
| BC | 1 KB | 4.73–4.79 µs | 15.8–16.0 µs |

64 字节 MAC 没有慢于 HMAC-SHA256，D3 的触发条件不成立，不加一次性 C 入口。

## 7. 待决事项

| 编号 | 问题 | 推荐 |
|---|---|---|
| D1 | `blake3-derive-key` 的 context 接受 `string?`，还是 `(or/c string? bytes?)` | **已定（2026-12-15）：两种都接受。**Rust 参考实现只接受 `&str`；C 参考实现另有 `_raw` 版本接受字节串；也有协议规定 context 为字节串 |
| D2 | 是否提供流式 derive-key（`make-blake3-derive-key` + update + final） | **已定：先不提供。**key material 通常很短，有需求时再加，C 层已经支持 |
| D3 | 是否增加一次性 C 入口，减少短消息 MAC 的上下文拷贝 | **已定：先不加。**§6.4 测出 64 字节 MAC 慢于 HMAC-SHA256 时再加 |
| D4 | 清除范围是否扩大到 `compress`/`parent_cv` 的栈局部变量，以及其他算法族的本地 union（HMAC 中间状态也由密钥导出） | **已定：本次只做 §3.2 所列范围。**全面清除会影响所有摘要的短消息开销，另立事项，先测量再定。**2026-12-15 改定：密钥模式下清除**（用户在实现复审后决定；做法和实测见 §9）。其他算法族的本地 union 仍不在范围内 |
| D5 | 差分对照工具：`brew install b3sum`，还是只用官方向量 | **已定：安装 `b3sum`**，只作测试期工具，不进仓库。安装在 P5 开始时执行 |
| D6 | MAC 输出长度下限：取 16 字节，还是不设下限只在文档中提示 | **已定：设 16 字节下限** |

2026-12-15 用户确认 D1–D6 全部按推荐执行，另确认：hash 模式官方多 chunk 向量加入 `crypto-digest.rktl`；
`blake3-derive-key` 的 `#:length` 用 `exact-positive-integer?`，空 context 和空 material 允许；
Windows 由合入并推送后的 CI 验证。

熵分布不均匀的 key material 能否不经 Extract 直接输入 `derive_key`（§1.3）：2026-12-15 查了
Rust crate `blake3` 的 `derive_key` 文档和 C 实现的 README，两处都只写 key material 是任意长度的
密码学密钥材料、不能是口令，对非均匀输入和 Extract 步骤没有表述；BLAKE3 论文 §6.2 未查。
`crypto.scrbl` 因此只写“密码学密钥材料、不能是口令”，不对非均匀输入作承诺。

## 8. 实施步骤与工时

| 步 | 内容 | 估计 |
|---|---|---|
| 0 | 准备（**已完成 2026-12-15**）：worktree `.claude/worktrees/blake3-modes`、分支 `feat/blake3-modes`；取 `test_vectors.json`；hash 基线 35/35；本文入库 | — |
| 1 | C 核心：`flags` 字段、`init_mode`、模式位、`context_key`、`core_final` 的局部变量清除、大小断言 | 1 h |
| 2 | 分发层：`rktcrypto_blake3_init`、`ctx_valid`、单出口清除；修改 `.rktl/.def/.inc`；自检 KAT | 1 h |
| 3 | 原语：CS 的 `main.rkt` 和 `kernel.ss`，BC 的 `crypto.c` 和 `EXPECTED_PRIM_COUNT`，升版本号；运行 `make derived`、`make cs` 和 BC 构建 | 1.5 h（含构建） |
| 4 | collects：`mac.rkt`、`kdf.rkt`；`crypto.scrbl` | 1 h |
| 5 | 测试：官方向量、错误路径、篡改、copy、`test_untrusted_inputs.c`；两种 VM 回归；b3sum 差分 | 1.5 h |
| 6 | §6.4 性能 A/B | 0.5 h |
| 7 | 独立 subagent 复审代码并修复，然后提交 | 1 h |
| 8 | Windows：合入 `v9.3-dev` 并推送后看 `ci_win.yml` 三个任务（须用户指示） | 不计入 |

合计 6–8 h，不含步骤 8。步骤 1–2 可以先只构建 C 层，用自检 KAT 验证，再进入步骤 3 的构建。

各步判据：

| 步 | 判据 |
|---|---|
| 1 | 单独编译 `rktcrypto_blake3.c` 的驱动程序：35 个长度 × 3 种模式的 131 字节输出与 `test_vectors.json` 逐字节相等；`sizeof(rktcrypto_blake3_ctx_t)` 仍为 1912 |
| 2 | `asm/tests/run-suite.sh lib` 各项 `PASS`；自检返回 1；故障注入时自检返回 0 |
| 3 | CS、BC 都能启动；BC 原语计数检查通过；`io.scm` 的 diff 只含新原语；`(dynamic-require ''#%kernel 'crypto-blake3-init!)` 取得过程 |
| 4 | `raco make` 两个模块无错；文档构建无未定义引用 |
| 5 | §6.3 所列文件在两种 VM 上都输出 “Passed all”；b3sum 差分 2000 组 0 不一致 |
| 6 | §6.4 规程，中位数偏差 ≤ ±2% |
| 7 | 复审无未处置项；提交信息校验器输出为空 |

## 9. 复审记录

2026-12-15 实现复审：两个独立 subagent 分别复审了 C 与原语层、Racket API 与测试文档层，只读，
没有拿到实现者的结论。没有发现规范符合性、内存安全或 hash 模式输出变化方面的缺陷。发现和处置：

- **已修复：**
  - 两个线程同时对同一个 MAC 对象调用 `blake3-mac-final!` 时，后一个线程会对已清零的 ctx 做 final。
    全零 ctx 通过 `ctx_valid`（等同 hash 模式、密钥字为 0），返回一个与密钥和消息都无关的固定值，不报错。
    复审方在 CS 上 600000 个对象中复现 301 次，BC 上 200000 个对象中复现 1 次。
    修复：`done` 改为 box，`blake3-mac-final!` 用带重试的 `box-cas!` 认领，只有一次调用能执行 final。
    修复后同一探针在 CS 和 BC 各 600000 个对象上都是一方得到 MAC、另一方得到异常，错误值 0 次。
  - 文档写“抛出异常时也清除 ctx”，实际上输出缓冲分配失败或参数被拒绝时不清除。
    文档改为按实际行为描述；输出缓冲提前到认领之前分配，这两种情况下对象保持可用。
    文档同时补充：final 不清除 `blake3-mac-copy` 产生的副本；清除受 `crypto-bytes-clear!` 同样的限制。
  - 自检 KAT（2049 字节、比较 32 字节）漏检两处模式位：final 中折叠栈项的 `parent_cv`，
    以及单 chunk 根压缩的 KEYED_HASH 位。改为 1 字节和 3073 字节两个长度、比较全部 131 字节。
    复审方的 8 个变异体（逐处去掉模式位）在修改后全部使自检返回 0，未变异时返回 1。
  - BC 用 `strcmp` 比较 mode 符号，接受带内嵌 NUL 的符号（如 `keyed\0x`），CS 拒绝。BC 改为同时比较长度。
    `digest_alg_id` 有同样的既有问题，不在本次范围。
  - `crypto-mac.rktl` 中比较 ctx 前 32 字节等于 key 的断言假定小端主机，加了 `(system-big-endian?)` 门控；
    区间错误的断言从 `exn:fail?` 收紧为 `exn:fail:contract?`。
- **不改，记录：**
  - BC 的 `scheme_wrong_contract` 会在报错信息的 other arguments 中打印其余参数，包括 key；
    ctx 不可变时两种 VM 都把 ctx 内容作为 given 打印。这是 BC 全部 crypto 原语的既有行为，
    经 collects 层的 API 不可达（collects 层自己分配可变 ctx，并先检查 key）。
  - `asm/tests/run-suite.sh` 编译时不带 sanitizer，逐字覆写循环只能发现崩溃。
    复审方把 `rktcrypto_blake3.c` 和 `rktcrypto_digest.c` 本身用 ASan+UBSan 编译后跑了该测试和
    300000 次变异模糊测试，无报告。
  - `#:length` 没有上限（§3.4 的决定）。输出缓冲现在在处理输入之前分配，过大的长度在读输入之前失败。
- **D4 已处理（用户 2026-12-15 决定清除，见下一段）。** derive-key 模式下，`compress` 的局部变量 `m`/`pm`
  装的是 key material 本身。复审方用栈扫描探针确认：40 字节 key material 在 final 之后，死栈上找到 10 个字中的 4 个；
  200 字节 update 之后找到 50 个字中的 8 个。D4 原先的表述是“由密钥导出的状态”，对 derive-key 模式不准确。

2026-12-15 D4 实施：密钥模式（`KEYED_HASH`、`DERIVE_KEY_MATERIAL`）下清除栈上残留，hash 模式和 derive-key
第一段（对 context 字符串做 hash）不清。

- **做法：**
  - 核心里 `compress` 的调用方（chunk 函数、`parent_cv`、`push_cv`、`core_update`、`core_final`）在返回前
    清除各自装过链值或父节点块的局部数组。
  - `compress` 本身不改。它的 `m`/`pm`/`s` 以及编译器自行保存到栈上的寄存器，由分发层的 `scrub_stack` 覆盖：
    `rktcrypto_digest_update`、`rktcrypto_digest_final`、`rktcrypto_blake3_init` 在密钥模式下返回前，
    经 volatile 函数指针调用一个带 2048 字节局部数组的函数并清零，它的栈帧与刚返回的核心函数重叠。
  - 2048 是估计值，不是语言保证的界。arm64 macOS 上未清除时残留字位于调用方栈帧之下 600–830 字节。
    其他平台和编译器的栈深没有测量。
- **否决的两种做法（都有实测）：**
  - 在 `compress` 里按 flags 判断后清除 `m`/`pm`/`s`：hash 模式 1 MiB 吞吐 CS −8.04%、BC −8.09%，超出红线。
  - 生成两份 `compress`（hash 模式用不含清除的那份）：CS −29.78%、BC −30.20%。
    原因已确认：`round_fn` 有两个调用点后编译器不再内联它，目标文件里多出独立的 `_round_fn` 符号。
    把 `round_fn` 改成宏之后 C 级微基准仍比基线低约 10%（1032 对 1153 MB/s），原因未查。
- **残留探针（复审方的两个探针，链接重建后的库）：** key material 字、密钥字、根压缩内部状态字、chunk 链值字，
  命中全部为 0。只加数组清除、不加 `scrub_stack` 时，根压缩内部状态 16 个字中仍找到 4 个（寄存器保存所致）。
- **正确性：** 官方向量 3780 项检查 0 失败（普通构建和 ASan+UBSan 构建各一遍）；hash 模式 4231 行输出与基线
  逐字节相同；8 个变异体全部使自检返回 0；两种 VM 的 4 个 `.rktl` 通过；b3sum 差分 CS 2000 组、BC 2000 组 0 不一致。
- **吞吐（hash 模式 1 MiB，改后/基线 a3111cd272）：**
  - C 级微基准（`-O3`，7 次取最大）：1149 对 1155 MB/s，−0.5%。
  - VM 级交错 15 轮：CS −1.30%，BC −0.38%；交错 31 轮：CS −0.69%（1143.4 对 1151.3），BC −0.35%（1136.9 对 1140.9）。
  - 中位数三次测量都在 ±2% 以内。但两次 VM 级测量的（最大−最小）/中位数为 2.2%–7.0%，超过 §6.4 规程的 2%
    （测量期间 load average 5–23），按规程这一项记为“未确证”，不是“通过”。31 轮的四分位距/中位数为 0.29%–2.01%。
  - 同日重测（交错 31 轮，load average 2.0–4.2）：1 MiB CS +0.21%（1092.6 对 1090.2），BC −0.29%（1102.4 对 1105.7）；
    按轮配对的差值中位数 CS −0.12%、BC −0.29%。64 字节 hash：CS +0.10%（329.9 对 329.5 ns），BC −1.15%（1570.9 对 1589.3 ns）。
    （最大−最小）/中位数为 5.0%–12.7%，仍超过规程的 2%。
  - 结论：三次 VM 级测量的 1 MiB 中位数差值在 −1.30% 到 +0.21% 之间，没有一次超出 ±2%；规程要求的离散度三次都未达到，
    按规程该项保持“未确证”。本机有其他负载，无法得到 ≤2% 的离散度。用户于 2026-12-15 接受以上数据作为 D4 的性能结论，
    不再重测。D4 对 hash 模式吞吐的影响小于 1% 是推断，依据是 C 级微基准和 `compress` 未改；缺口是没有低噪声的 VM 级测量。
  - `blake3-mac-bytes`（CS）：64 字节 807–813 ns，1 KB 1621–1632 ns；D4 之前是 756–757 ns 和 1551–1555 ns，
    即密钥模式每次调用多约 55–75 ns。HMAC-SHA256 同条件为 1358–1373 ns 和 1699–1710 ns，MAC 仍不慢于 HMAC。


2026-12-15 第一轮：一个独立 subagent 对照 v9.3-dev 源码和 BLAKE3 规范复审了初稿，发现 1 个错误、8 个缺口和若干细节问题，均已修正：

- **错误（1 个）：** 漏改 BC 的 `EXPECTED_PRIM_COUNT`。
- **缺口（8 个）：**
  - 结构体大小的结论写错（实际不变）；
  - 清除遗漏提前返回路径；
  - 清除范围和密钥驻留写得不实；
  - `'hash` 模式静默忽略 param；
  - 没有写输出前缀性质；
  - 篡改测试只覆盖 hash 模式；
  - `.rktl` 的常量和函数签名没有写全；
  - 临时 ctx 在异常路径上不清除。
- **细节问题（主要几条）：**
  - 模式位在两处重复 OR；
  - 原语参数顺序；
  - 签名缺默认值；
  - copy 的语义；
  - 与 hkdf 的一致性表述；
  - §1.3 的自相矛盾表述；
  - §6.4 的推断不完整；
  - 注释更新；
  - 行号。

复审确认正确的部分：
- 规范要点：标志位取值、各压缩都要带模式位、两段式 derive_key、根节点与 XOF 的行为；
- 5 处 compress 调用和 2 处 root_flags 赋值的定位；
- `parent_cv` 的两个调用者；
- arity 编码、版本号、导出路径、测试和文档的位置。

2026-12-15 第二轮：对照 `v9.3-dev` @ a3111cd272 逐处核对代码引用（约 30 处，29 处成立），并做了两项实测
（结构体布局探针；未改动核心对官方 hash 列 35/35）。补入本文的问题：

- 升版本号漏 `pkgs/base/info.rkt`；
- `cs/schemified/io.scm` 是入库派生文件，补入库要求和 diff 判据；
- 缺 Windows 验证；
- hash 模式多 chunk 没有规范对照，补基线和官方 hash 列；
- 自检 KAT 表结构放不下长输入 KAT，补独立函数和故障注入；
- 性能红线缺测量规程；
- `#:length` 契约、空 context、空 material 未定义；
- flags 篡改测试不需要字长门控，字节序按主机；
- i386 偏移表述；`rktcrypto_secure_clear` 的签名和可见性；`RKTCRYPTO_UNAVAILABLE` 下的行为；
- 行号：`test_untrusted_inputs.c` 的 `test_digest` 在 145–191 行。
