# rkttls 接口需求：面向 Racket HTTP 客户端（HTTP/1.1 → HTTP/2 → HTTP/3）

- 状态：v1，2026-11-11。Q1、Q2 已定（按 §4 的建议）；Q3、Q4 未定
- 基线：分支 `feat/rkttls` `774e0ee959`（rkttls v2）。文中行号均指该提交中的文件。
- 使用方：Racket HTTP 客户端，即 `ai-video-generate` 项目中 `private/http.rkt` 的 TLS 后端，连接公网（openrouter.ai）。
- 与 `ROADMAP.md` 的关系：本文只回答「作为 HTTP 客户端的 TLS 后端，还缺哪些接口」。与 ROADMAP 重合的条目标注对应的 Phase 或缺陷编号；不在 ROADMAP 里的条目标为**新增**。

---

## 0. 结论

### 0.1 现有接口能覆盖的部分（已验证，`include/rkttls.h`）

- TLS 1.3 客户端握手、ALPN 提供列表与 `rkttls_alpn_selected` 查询、SNI 与主机名校验、按 SNI 缓存票据并恢复会话、非阻塞 fd 读写。
- 握手完成前不会发出应用数据：`rkttls_write` 在 `!t->done` 时直接返回 `RKTTLS_ERROR`（`src/rkttls.c:839`）；也没有 0-RTT。因此 HTTP 层可以把「握手完成」作为「请求字节尚未发出」的边界。见 §2 C1。
- 目标服务端满足 TLS 1.3：openrouter.ai 协商结果为 `TLSv1.3 / CHACHA20-POLY1305`，ALPN 选中 `h2`（2026-11-08 用 curl 实测）。

### 0.2 缺口汇总

优先级定义：
- **P0**：HTTP/1.1 客户端连公网前必须具备
- **P1**：HTTP/2 和排障需要
- **P2**：HTTP/3 需要

| ID | 需求 | 优先级 | ROADMAP 对应 |
|---|---|---|---|
| R1 | 缓冲区引擎 API（不做 I/O 的状态机） | P0 | Phase 2.1 |
| R2 | 进入 Racket 运行时，以及 Racket 侧端口适配 | P0 | Phase 2 验收提到最小 FFI 绑定；构建与端口适配为**新增** |
| R3 | 从内存加载信任锚（DER/PEM 字节） | P0 | **新增**（Phase 3.5 只列了文件、目录、钥匙串） |
| R4 | 关闭语义：区分 close_notify 和传输层 EOF | P0 | **新增** |
| R5 | 错误模型：错误码、告警码、错误分类 | P0 | Phase 2.4 |
| R6 | 证书校验补齐：回溯式链构建、超过 8 张证书、RFC 5280 检查 | P0 | Phase 3.1/3.2；缺陷 #14、#15 |
| R7 | 缺陷修复：#1–#13、#16，以及新发现的 #18 | P0 | Phase 1，#18 为**新增** |
| R8 | 查询与回调：对端证书链、keylog、校验回调 | P1 | Phase 2.3/2.5 |
| R9 | 配置对象：ALPN 严格程度、票据缓存、上限 | P1 | Phase 2.2；缺陷 #13、#16 |
| R10 | QUIC-TLS 接口 | P2 | **新增** |
| R11 | rktcrypto 补充 QUIC header protection 原语 | P2 | **新增**（rktcrypto 侧） |
| R12 | 平台与构建：Linux、提交生成的 `.S`、导出符号 | P0（随 Racket 发布时）/ P1（仅本机使用时） | Phase 0 |

### 0.3 明确不需要的部分

| 项 | 不需要的原因 |
|---|---|
| 0-RTT | 与 ROADMAP D3 一致。HTTP 层的非幂等请求（例如 `POST /videos` 会计费）不能被重放。 |
| 客户端证书（mTLS） | 目标服务端不要求客户端证书。 |
| TLS 1.2 | 本项目只连 openrouter.ai，已验证其使用 TLS 1.3。通用 HTTP 客户端是否需要见 §4 Q3。 |

---

## 1. 使用方的约束

**Racket HTTP 客户端对 TLS 层的要求**，来自 `ai-video-generate/private/http.rkt` 和 `api.rkt`：

1. **超时和取消由 Racket 控制**：用 `sync/timeout` 和 custodian 关闭来实现，C 侧不能有无限阻塞的调用。
2. **失败阶段要能区分**：
   - 连接阶段（请求字节一个都没发出）
   - 请求已发出
   - 读响应阶段

   这直接决定非幂等请求能否重试。依据：`api.rkt` 的 `submit-retryable?`。
3. **需要关闭语义**：HTTP/1.1 中没有 Content-Length、也不是 chunked 的响应，以连接关闭作为 body 结束（RFC 9112 §6.3）。
4. **需要可靠的错误分类**：证书错误不重试，传输错误可以重试。目前 `api.rkt` 的 `tls-verify-failure?` 是用正则匹配异常文本 `"certificate|does not match"` 来判断的。
5. **ALPN**：提供 `h2,http/1.1`。服务端不选时回退到 http/1.1（RFC 7301）。

**Racket 绑定 rktcrypto 的现有方式（已验证，`collects/openssl/private/rktcrypto-ffi.rkt:3-35`）**：
- Unix 和 macOS 上，`librktcrypto.a` 静态链接进 Racket 可执行文件并导出符号，Racket 用 `(ffi-lib #f)` 解析。
- Windows 上加载单独的 `librktcrypto.dll`。
- rkttls 的绑定应当沿用同一方式。

**rkttls 现状中与本文相关的事实（已验证）**：

| 事实 | 位置 |
|---|---|
| I/O 直接对 fd 调 `send`/`recv` | `src/rkttls.c:173-190`（`flush_out`、`fill_in`） |
| CA 信任库只接受文件路径 | `src/rkttls.c:132` → `src/rkttls_x509.c:223,244`（`fopen`） |
| 传输层 EOF 与 close_notify 返回同一个码 `RKTTLS_CLOSED` | `src/rkttls.c:187`、`:341`、`:831`（`rkttls_read`） |
| 错误只有文本 | `t->err` 由各处 `snprintf` 写入，例如 `:179`、`:190`、`:418`、`:419`、`:432`、`:342` |
| 握手完成前调用 `rkttls_write` 返回 ERROR，但不写错误文本 | `src/rkttls.c:839` |
| 客户端发 32 字节 legacy_session_id，并发送 CCS | `src/rkttls.c:485-487`；`:619`、`:714`、`:741` |
| 各级流量 secret 只存在连接结构体内，没有导出接口 | `src/rkttls.c:70`（`dir_t`）、`:87` |
| 票据缓存的主机名字段为 `char host[96]` | `src/rkttls.c:72`、`:464-470` |

---

## 2. 需求明细

每条需求按以下顺序写：现状 → 需求 → 接口草案 → 验收。接口草案只是提议，命名和形态以评审结论为准。

### R1 缓冲区引擎 API（P0，ROADMAP Phase 2.1）

**现状**：
- `rkttls_new(ctx, fd, sni)` 之后，所有 I/O 都由 C 侧对 fd 直接 `send`/`recv`（`src/rkttls.c:175`、`:185`）。
- Racket 如果要用 fd 模式，只能用 `unsafe-port->socket` 拿到 fd，由 C 侧绕过 Racket 端口层收发。这样带来三个问题：
  - 读写缓冲区在 C 侧，Racket 看不到。
  - 超时只能靠 Racket 对 fd 做就绪等待来实现。
  - custodian 关闭时，C 侧的缓冲状态无法和 Racket 端口保持一致。

**需求**：
- 核心改成不做 I/O 的状态机：输入密文字节，输出密文字节或明文。
- 现有的 fd API 保留，作为建在引擎 API 之上的便利层。
- 引擎 API 的约束：
  - 不调用回调，不阻塞。
  - 单次调用的工作量有上限（最多处理一条握手消息或一条记录），让 Racket 能在两次调用之间响应 break 和超时。
  - 输入缓冲有上限（单条握手消息的长度上限可配置），对端发来超大消息时报错，不无限增长。

**接口草案**：

```c
rkttls *rkttls_new_engine(rkttls_ctx *ctx, const char *server_name);
long    rkttls_input(rkttls *t, const void *ct, size_t n);  /* 已消耗的密文字节数 >= 0 | RKTTLS_ERROR */
void    rkttls_input_eof(rkttls *t);                         /* 通知传输层 EOF */
size_t  rkttls_output_pending(const rkttls *t);
long    rkttls_output(rkttls *t, void *buf, size_t n);        /* 取走待发密文，返回字节数 */
/* rkttls_handshake / rkttls_read / rkttls_write / rkttls_shutdown 签名不变。
   引擎模式下：WANT_READ  = 需要调用方继续 rkttls_input；
              WANT_WRITE = 有待取走的输出（rkttls_output_pending > 0）。 */
```

**验收**：
1. `test/loopback.c` 改用引擎 API，客户端和服务端两端都用内存缓冲驱动，4 MiB 回显加 close_notify 通过。
2. fd 便利层通过现有 `test/interop.sh` 的 13 组用例。
3. 用 Racket FFI 驱动引擎 API，完成对 openrouter.ai:443 的握手（ROADMAP Phase 2 的验收项）。

**状态（2026-11-11）**：已实现。
- 结构：连接对象增加 `engine` 标志；引擎模式下 `flush_out`/`fill_in` 不做 I/O，fd 模式在同一套缓冲区上自己 `send`/`recv`。`rkttls_input` 只拷贝，最多缓存两条记录（`MAX_INPUT_BUFFERED`）。与草案的差异：`rkttls_input_eof` 返回 `void`。
- 验收 1：用新的 `test/engine.c`（`make engtest`）代替改写 `loopback.c`，原 `loopback.c` 留作 fd 模式回归。两端经内存传输，握手和 64 KiB 回显逐字节投递，4 MiB 回显按 1–20000 字节随机分块，另测 close_notify、会话恢复、X25519MLKEM768、记录中途 EOF、输入背压；每次调用检查「WANT_READ 时输出为空」。9/9 通过。
- 验收 2：`make interop` 通过（fd 模式），`faulttest`、`negtest`、`tsantest`、`sigpipetest` 同时通过。
- 验收 3：`test/racket-engine.rkt`（`make racketsmoke`）。`librkttls.dylib` 以 `-undefined dynamic_lookup` 链接，`rktcrypto_*` 解析到 racket 可执行文件内的副本（**已验证**：`ffi-lib #f` 可解析这些符号）。Racket 经 `tcp-connect` 搬运密文，对 openrouter.ai 握手 445 ms（X25519MLKEM768，ALPN `http/1.1`），证书链用 `/etc/ssl/cert.pem` 校验通过，`GET /api/v1/videos/models` 返回 200，32727 字节。
- 未做：动态库依赖运行中 racket 导出的 rktcrypto，两者版本必须一致（本次未核对 ABI，**推断**一致：rktcrypto 公开头自 2026-10-25 未改）；进入构建图属于 R2。

### R2 进入 Racket 运行时，以及 Racket 侧端口适配（P0）

**现状**：
- rkttls 不在 `build.zuo` 的构建图中（README「位置」一节）。
- 树内除 `racket/src/rkttls` 自身外，没有任何地方引用 rkttls（2026-11-08 `git grep -i rkttls` 结果）。

**需求**：
1. **构建**：rkttls 进入构建图，和 `librktcrypto.a` 一样静态链接进 Racket 可执行文件并导出 `rkttls_*` 符号，使 `(ffi-lib #f)` 能解析；Windows 走单独的 DLL，探测逻辑与 `rktcrypto-ffi.rkt:28-35` 相同。
2. **Racket 模块**：
   - `collects/openssl/private/rkttls-ffi.rkt`：FFI 绑定。
   - 端口适配层：对外形态与 `ssl-connect` 相同（返回输入端口、输出端口，可查询 ALPN），作为可选择的后端。
3. **端口适配的实现要求**：
   - 输入端口的 `read-in` 由一个读线程在 Racket 端口上阻塞读密文，然后调用 `rkttls_input`。
   - 不要把 peek、progress-evt、commit 委托给内部 pipe。依据：`ai-video-generate/docs/net-http-client-issues.md` 问题 2——`net/http-client` 的 `make-pipe/err` 采用这种委托方式后，`read-bytes-avail!-evt` 在 24576 字节处稳定挂起。
4. **生命周期**：
   - 每个 rkttls 对象注册到当前 custodian，custodian 关闭时执行 `rkttls_free`（含清零，见 R7 #2、#3）。
   - 未显式释放的对象由 will executor 兜底回收。
5. **线程契约**：一个连接对象只在一个 Racket 线程内使用。
   - FFI 调用同步执行，不使用 `#:blocking? #t`。依据：README 记录一次握手 0.9 ms。
   - **推断**：单次 FFI 调用不超过毫秒级，不会长时间占住 Racket 调度。缺少的证据是 ML-KEM 和 RSA 验签在单次调用内的耗时上限实测。

**验收**：
1. `ai-video-generate` 的 90 个测试切换到 rkttls 后端后全部通过。
2. badssl.com 的 expired、wrong.host、self-signed、untrusted-root 四类站点全部被拒绝。
3. custodian 关闭时正在握手的连接：不泄漏内存，不留下未清零的 secret。验证方法：ASan 构建，加上 free 前检查 secret 已清零。

**状态（2026-11-11）**：

- **构建（需求 1）**：Unix/macOS 已完成，Windows 未做。
  - `racket/src/rkttls/build.zuo` 产出 `librkttls.a`，`lib.zuo` 增加 `setup-rkttls`。
  - `cs/c/build.zuo` 在三处链接 `librkttls.a`：主程序、Windows DLL、`libracketcs.a` 重打包。条件与 `librktcrypto.a` 相同（非 Windows），位置在它之前。
  - `cs/c/boot.c` 在 `#ifndef WIN32` 下包含 `rkttls.h` 与 `rkttls.inc`。`rkttls.inc` 是 40 条 `Sforeign_symbol`，由 `make inc` 从头文件生成；`make inccheck` 检查它是否过期。
  - 记录层内核：AArch64/Apple 用提交进仓库的 `src/rkttls_rec_asm.S`（rktasm 输出加目标守卫，`make asmcheck` 与生成器输出逐行比对）；其他目标用 `src/rkttls_rec.c`。构建 Racket 不再调用 rktasm。
  - **已验证**：
    - 本树 `make base` 通过，用时 4 分 23 秒。
    - 新 racket 中 `(ffi-lib #f)` 解析 `rkttls_selftest`，调用返回 1。
    - rkttls 源文件在 Racket 构建的 `-g -O2 -Wall` 下没有警告。
    - `make rectest`：汇编内核与 C 版本比对 600002 次，0 处不一致。
    - `make porttest`：只用 C 内核的库跑 loopback，握手、4 MiB 回显、close_notify 均通过。
    - 本树产出的 `librktcrypto.a` 成为 Makefile 默认依赖后，全套 C 测试从干净目录重跑通过，UBSan 0 条，TSan 0 条。
  - Windows：rkttls 不在 Windows 上构建。`rkttls-ffi.rkt` 在 `(ffi-lib #f)` 找不到符号时，读取环境变量 `PLT_RKTTLS_LIB` 指定的动态库。

- **Racket 模块（需求 2）**：
  - `collects/openssl/private/rkttls-ffi.rkt`：FFI 绑定。
  - `collects/openssl/rkttls.rkt`：端口适配层，提供：
    - `rkttls-client-context`：信任源可以是 `'system`、PEM 文件路径、PEM 字节或 DER 字节，都由 Racket 读取后交给 rkttls。
    - `rkttls-server-context`。
    - `rkttls-connect`、`rkttls-wrap-client`、`rkttls-wrap-server`，均返回输入端口和输出端口。
    - `rkttls-abandon-port`：不发 close_notify，供 `net/http-client` 的 `#:ssl?` 列表形式使用。
    - `rkttls-port-status`：取值 `'close-notify`、`'eof`、`'error`、`'closed-by-application`。
    - `rkttls-port-info`：ALPN、套件、组、是否复用、错误码与告警。
    - `exn:fail:rkttls`：`exn:fail:network` 的子类型，带 `code`、`alert-sent`、`alert-received`。

- **实现方式（需求 3）**：
  - 握手在调用线程完成，失败时抛 `exn:fail:rkttls`。
  - 握手之后由三个 Racket 线程搬运数据：
    - 读线程：TCP → `rkttls_input`/`rkttls_read` → 明文管道。
    - 写线程：明文管道 → `rkttls_write` → 发送队列。
    - 发送线程：发送队列 → TCP。
  - 每段"rkttls 调用加取出密文"都在连接锁内执行，密文只进同一个发送队列，因此读线程产生的密文（KeyUpdate 回复、告警）与写线程的不会乱序。
  - 发送队列不限长，持锁期间不会等网络。写线程在队列超过 256 KiB 时暂停取明文。
  - 返回给应用的是 `make-pipe` 原生管道端口。没有自定义端口，也没有把 peek、progress-evt、commit 委托给内部 pipe。

- **生命周期（需求 4）**：
  - 每个连接用 `register-finalizer-and-custodian-shutdown` 注册。custodian 关闭时立即 `rkttls_free`，连接正常结束时由回收线程释放，对象不可达时由 finalizer 兜底。
  - 所有 rkttls 调用都在原子模式内先确认引擎仍存在再执行，释放也在原子模式内，因此不会出现释放后使用。
  - ctx 由 finalizer 释放。引擎的回调闭包持有 ctx 记录，ctx 一定晚于引擎释放。

- **与需求 5 的偏差**：一个连接用三个 Racket 线程，而不是一个；FFI 调用仍同步执行，不使用 `#:blocking? #t`。

- **验收**：
  - `make racketports-net`（`test/racket-ports.rkt`）44 项通过：
    - 4 MiB 双向同时回显，双向 close_notify。
    - 同一 ctx 的第二个连接以票据复用。
    - 对端不发 close_notify 直接断开：输入端 EOF，状态为 `'eof`。
    - 主机名不符：`cert-hostname`，发出告警 42。
    - CA 不在信任库：`cert-untrusted`，发出告警 48。
    - 握手超时 0.3 s。
    - custodian 在握手中、传输中关闭：引擎立即释放，活跃连接计数回到 0。每个用例的 custodian 关闭后活跃连接计数也为 0。
    - 与 `openssl` 集合（rktcrypto 后端）的 TLS 1.3 服务端互通。
    - 经 `net/http-client` GET openrouter.ai `/api/v1/videos/models`，返回 200。
  - **原验收 1**：已完成。ai-video-generate 的 HTTP 层增加 `current-tls-backend`（`'openssl` 或 `'rkttls`，环境变量 `OVG_TLS_BACKEND`）。
    - 标准 Racket 9.3.13 上：`raco test tests/` 81 项测试通过，rkttls 用例自动跳过；另 `private/retry.rkt` 的 test 子模块 10 项。
    - 本树 racket 加 `OVG_TLS_BACKEND=rkttls`：`tests/` 88 项测试通过，其中 7 项经本地 HTTPS（rkttls 服务端）。本树是 base 构建，没有 rackunit 和 `raco test`，因此用 `PLTCOLLECTS` 指向树内 `pkgs/{rackunit-lib,testing-util-lib,compiler-lib}` 并以 `racket -l- compiler/commands/test` 运行，编译产物放在单独的 `PLTCOMPILEDROOTS`。这 7 项覆盖：Content-Length 响应、keep-alive 复用、chunked、以连接关闭定界且以 close_notify 结束的 body、无 close_notify 的截断检出、Content-Length 截断、证书不受信任。
    - 经该项目 API 层取 `/videos/models`（不带 API key）：33 个模型，630 ms。对照：同一调用换成只信任测试 CA 的 rkttls context，在 connect 阶段失败，错误为 rkttls 的 "certificate chain not trusted"，说明请求确实经过 rkttls。
  - **原验收 2**：不可行。badssl.com 最高只提供 TLS 1.2：2026-11-11 用 `openssl s_client -tls1_3` 连四个站点均收到告警 40，`-tls1_2` 可以连上。rkttls 只支持 TLS 1.3，拒绝发生在版本协商，不经过证书检查。证书检查改由本地用例（主机名、未信任 CA）和 `make negtest`（过期、路径、R6）覆盖；`make racketports-net` 仍检查四个站点都被拒绝。
  - **原验收 3**：只完成功能部分。custodian 关闭时立即释放已验证；"不留下未清零的 secret"的 ASan 验证未做。
  - **Linux（2026-11-12，lan-11：Fedora 41 x86-64，gcc 14.3.1）**：在临时克隆里把 feat/rkttls 以 `--no-ff` 合并进 v9.3-dev，合并树与 macOS 上 `git merge-tree` 的结果相同（9cfb9acf03）。
    - 已验证：`make base` 通过（4 分钟）；`(ffi-lib #f)` 下 `rkttls_selftest` 返回 1；`racket-ports.rkt` 本地用例 51/51，系统信任从 Fedora 的 CA 包加载 148 张、跳过 0 张；core 测试 port.rktl（含 write-evt 回归测试）、portlib、sync、thread 全过。
    - rkttls 的 C 测试用 gcc 跑（主机没装 sanitizer 运行库，命令行关掉 sanitizer）：all、test、engtest 25/25、negtest 64/64、faulttest、tsantest、sigpipetest、porttest、inccheck 通过，rectest 报告跳过。
    - 第一次在 Linux 上跑时暴露的问题都已修复：`rkttls_x509.c` 有 7 处 gcc `-Wmisleading-indentation` 告警（同一行上 `if (...) return 0;` 后接无条件语句，只是写法问题），已拆行，gcc 编译 0 告警；`loopback.c`、`tlscat.c`、`tlsserve.c` 直接用了 macOS 才有的 `SO_NOSIGPIPE`，已加 `#ifdef`；`rec.c` 在没有汇编内核的目标上改为报告跳过；Makefile 去掉 `CC := clang`，`-std=c11` 改为 `-std=gnu11`（glibc 下 c11 隐藏 `clock_gettime`、`strdup`）。

- **审查修复（2026-11-12）**，`make racketports` 的 R1–R4 用例：
  - R1：错误串可以带对端证书里的非 UTF-8 字节（例如名称约束报错时引用的 SAN）。原来 FFI 用 `_string` 返回它，在 `with-engine` 的原子区内解码失败抛异常，原子模式没有退出，下一次 sync 时进程以 `internal-error` 终止。现在 C 字符串一律以 `_bytes/nul-terminated` 取回，在原子区外按 UTF-8 解码，非法字节换成 U+FFFD；`with-engine` 在异常时先 `end-atomic` 再重抛。
  - R2：发送线程出错后，原来写线程会在已关闭、无人读取的发送队列上永久等待，应用写入阻塞，连接要等 custodian 关闭才释放。现在队列关闭后不再等待，应用写入被丢弃；应用关闭端口后连接即释放。
  - R3：`rkttls-server-context` 原来把路径交给 C 的 `fopen`，相对路径按进程工作目录解析，不经过 `current-directory`，也不经过 security guard。现在由 Racket 读文件，经新接口 `rkttls_ctx_new_server_pem` / `rkttls_ctx_add_cert_pem` 交给 rkttls；私钥字节交出后清零，C 侧清零自己的副本。`rkttls.inc` 增至 42 条。
  - R4：custodian 关闭原来只释放引擎，应用持有的 pipe 端口不属于任何 custodian，读写一直阻塞，状态停在 'open。现在关闭回调同时关掉它们的另一端：读得 EOF，写入被丢弃；状态 'error，错误码 'shutdown。
  - 契约变化（随 C 侧 P4）：开启校验时 `#:server-name` 必须提供，否则握手以 'cert-hostname 失败、什么都不发；`rkttls-connect` 默认用 host，不受影响。
- **审计修复（2026-11-13）**：应用关闭或 abandon 输出端口后，发送队列已关闭，但读线程仍可能让引擎产生输出（坏记录引出的告警、KeyUpdate 的应答）。原来这些输出写进已关闭的 pipe，读线程因异常退出，应用读端永久阻塞，状态停在 'open；`net/http-client` 以 `#:close? #t` 读 body 之前会 abandon 输出端口。现在发送队列关闭后引擎的输出被丢弃，读线程照常记录错误并结束应用读端。回归测试：`make racketports` 的用例「output port closed, then a record the engine answers」，close 与 abandon 两种情形共 5 项检查；未修复时其中 4 项失败。
- **过程中发现**：
  - Racket CS 缺陷：对已满的 pipe 同步 `write-bytes-avail-evt`，会在 `racket/src/io/port/output-port.rkt:116` 的 `(replace-evt v self-evt)` 处抛契约错误（第二个参数应为过程）。在 Homebrew Racket 9.3.13 与本树上均复现。适配层改为同步端口本身来绕开。
  - `openssl` 集合的服务端关闭端口时，rkttls 客户端得到的状态是 `'eof`，即没有收到 close_notify。原因未查。

### R3 从内存加载信任锚（P0，新增）

**现状**：
- `rkttls_ctx_new_client(ca_pem, ...)` 中的 `ca_pem` 是文件路径，经 `pem_read_certs` 调 `fopen` 读取（`src/rkttls.c:132`，`src/rkttls_x509.c:223,244`）。
- Racket 侧已经能加载系统信任源，得到 DER 列表：macOS 钥匙串，或 `/etc/ssl/certs/ca-certificates.crt`、`/etc/ssl/cert.pem`。见 `rktcrypto-mzssl.rkt` 的 `ssl-default-verify-sources`、`ssl-load-default-verify-sources!`。

**需求**：
- ctx 可以从内存字节追加信任锚。
- 解析失败的证书跳过，并能查到被跳过的数量。
- ctx 构建完成后冻结（与 Phase 2.2 一致）。
- 平台信任源的发现逻辑留在 Racket 侧，C 侧不重复实现。Phase 3.5 的 C 侧加载器另行决定。

```c
int  rkttls_ctx_add_trust_der(rkttls_ctx *ctx, const uint8_t *der, size_t len);  /* 1 ok | 0 解析失败 */
long rkttls_ctx_add_trust_pem(rkttls_ctx *ctx, const char *pem, size_t len);     /* 成功加入的张数；
                                                                                     跳过的张数用 rkttls_ctx_trust_skipped 查询 */
long rkttls_ctx_trust_skipped(const rkttls_ctx *ctx);
```

**验收**：用 Racket 侧加载的系统根证书 DER 列表构造 ctx，连接 openrouter.ai 校验通过；整个过程不写临时文件。

**状态（2026-11-11）**：已实现，接口同草案，另加 `rkttls_ctx_trust_count`；返回值：`add_trust_der` 1/0/-1，`add_trust_pem` 加入张数或 -1（-1 = 第一次 `rkttls_new` 之后被拒绝，或内存不足，后者同时设置 `rkttls_ctx_error`）。`rkttls_ctx_new_client(NULL, 1, ...)` 现在合法，锚点之后再加；一个锚点都没有时握手以 `RKTTLS_E_CERT_UNTRUSTED`（"no trust anchors configured"）失败。文件加载与内存加载共用 `pem_certs`，无法解析的证书计入 `rkttls_ctx_trust_skipped`（ROADMAP §2 末尾那项「静默跳过」的行为缺陷随之解决）。

**审查修复（2026-11-12）**：上面「无法解析的证书计入 skipped、静默跳过已解决」的说法当时不完全成立。PEM 包里某一块 base64 解不开时，`pem_next` 返回 NULL，`pem_certs` 就此停止，后面的证书全部丢弃且不计数；`-----END` 紧跟在 BEGIN 行的 `-----` 之后时长度算成负数，申请约 SIZE_MAX 字节，ctx 被置为 "out of memory"。现在解不开的块计入 skipped 并继续解析下一块（X5），结束标记从 BEGIN 行之后开始找（X6）。
信任锚规则写进了 `rkttls.h`（X3）：信任库里的每一张证书都可以作为路径终点（同 OpenSSL `X509_V_FLAG_PARTIAL_CHAIN`、Go 的 Roots），但作为颁发者的锚点必须是 CA（basicConstraints cA，或自签发的 v1 证书），keyUsage 若存在须含 keyCertSign，并且在有效期内（X1、X2）；对端发来的证书本身在信任库中（pin）时终止于它，作为叶证书时它无须是 CA，位于叶证书之上时按颁发者检查（2026-11-13 审计修复，见下）。
回归测试：`make negtest` 的 X1–X4 共 16 项，`make engtest` 的 X5、X6。链接到修复前的 87c265d720 时：X1 两项、X2、X4 的 5 项失败（原来都被接受或 SNI 判断错），X5 失败（加入 1 张、跳过 0 张），X6 在 ASan 下以 `requested allocation size 0xfffffffffffffffb` 中止；X3 两项通过（行为不变，测试固定这条规则）。
**审计修复（2026-11-13）**：X1 的 keyCertSign 检查原先可以绕过。服务端在链里带上信任锚本身时（很多服务端这样做），锚点按 DER 匹配，走 pin 分支，只检查有效期；CA 位那条不受影响，因为非 CA 证书不会被选为中间证书候选，但 keyUsage 不含 keyCertSign 的 CA 锚点签发的叶证书被接受。现在锚点在链中位于叶证书之上时按颁发者检查。回归测试：`make negtest` 加 2 项，链带 rootKu 被拒、链带 rootA 通过（正向对照），共 66 项；未修复时第一项失败（握手成功）。
验收：`make racketsmoke` 由 Racket 运行 `security find-certificate -a -p` 导出 macOS 系统根证书（242527 字节 PEM，留在内存），经 `rkttls_ctx_add_trust_pem` 交给 rkttls：加入 160 张、跳过 0 张，对 openrouter.ai 校验通过；不写临时文件，rkttls 不读任何文件。验收中发现：证书解析原先遇到不支持的签名算法就整张拒绝，系统 160 张根证书里自签名为 sha1WithRSAEncryption 的 31 张因此被跳过（包括 DigiCert Global Root CA、DigiCert High Assurance EV Root CA、GlobalSign Root CA），链到这些根的站点会校验失败。现在解析不看签名算法，只在验证该证书自身的签名时检查（`x509_verify_signature` 拒绝不支持的算法），锚点的自签名本来就不验证；负例：SHA-1 自签名的根可作锚点，SHA-1 签名的叶证书仍被拒绝。C 侧 `make engtest` 覆盖 PEM、DER、无锚点、跳过计数、首个连接后只读；`make faulttest` 的第三个客户端 ctx 改为从内存加载锚点。

### R4 关闭语义：区分 close_notify 和传输层 EOF（P0，新增）

**现状**：
- `fill_in` 中 `recv` 返回 0 时得到 `RKTTLS_CLOSED`（`src/rkttls.c:187`）。
- 在记录边界上遇到 EOF 时，`rkttls_read` 返回 `RKTTLS_CLOSED`（`:831`）。
- 收到 close_notify 时也返回 `RKTTLS_CLOSED`（`:341`）。
- 只有 EOF 落在一条记录中间时才报错（`:831`，`"EOF inside a record"`）。

**影响**：
- HTTP/1.1 中以连接关闭作为 body 结束的响应，攻击者可以在记录边界处截断 TCP 连接，客户端察觉不到。
- RFC 8446 §6.1 规定 close_notify 正是用来防止截断的。
- 有 Content-Length 或 chunked 分帧的响应不依赖这一点（HTTP 层自己核对长度），但仍需要拿到这个信息来记录日志。

**需求**：
- 新增返回码 `RKTTLS_EOF`：传输层 EOF，并且之前没有收到 close_notify。
- `RKTTLS_CLOSED` 只表示收到了 close_notify。
- 引擎模式下由 `rkttls_input_eof` 触发同样的语义。
- 提供查询函数。

```c
enum { RKTTLS_EOF = -4 };                               /* 新返回码 */
int rkttls_peer_close_notify(const rkttls *t);          /* 1 = 收到过 close_notify */
```

**验收**：两个 loopback 用例。
1. 服务端直接 `close(fd)`：客户端 `rkttls_read` 返回 `RKTTLS_EOF`。
2. 服务端先发 close_notify 再关闭：客户端返回 `RKTTLS_CLOSED`。

**状态（2026-11-11）**：已实现。`RKTTLS_EOF = -4`：传输层在记录边界结束且未收到 close_notify；`RKTTLS_CLOSED` 只表示收到 close_notify；`rkttls_peer_close_notify()` 可查询。记录中途结束仍是 `RKTTLS_ERROR`（`RKTTLS_E_IO`）。fd 模式与引擎模式（`rkttls_input_eof`）语义相同。验收用引擎测试完成（`make engtest`：数据之后 EOF → `RKTTLS_EOF`，`peer_close_notify` 为 0；close_notify → `RKTTLS_CLOSED`，`peer_close_notify` 为 1）。兼容性：原来把无 close_notify 的 EOF 当作 `RKTTLS_CLOSED` 的调用方要处理新返回码；`test/tlscat.c` 已改。

### R5 错误模型（P0，ROADMAP Phase 2.4）

**现状**：
- 错误只有文本（`t->err`），通过 `rkttls_error_string` 取得。
- 握手完成前调用 `rkttls_write` 返回 `RKTTLS_ERROR`，但 `t->err` 为空、状态也不是 `S_ERROR`（`src/rkttls.c:839`）。调用方无法区分「用法错误」和「连接已失败」。

**需求**：数值错误码、已发送和已接收的告警码、按类别判断的宏，全部是每连接的状态，没有全局状态。

```c
int rkttls_error_code(const rkttls *t);       /* RKTTLS_E_* ，无错误为 0 */
int rkttls_alert_sent(const rkttls *t);       /* 本端发出的致命告警描述码，无则 -1 */
int rkttls_alert_received(const rkttls *t);   /* 收到的告警描述码，无则 -1 */
```

| 码 | 含义 | HTTP 层的处理 |
|---|---|---|
| `E_IO` | fd 模式下 send/recv 失败 | 按传输错误处理，幂等请求可以重试 |
| `E_PEER_ALERT` | 收到致命告警 | 按告警码区分 |
| `E_PROTOCOL` | 本端检测到协议违规并发出告警 | 不重试 |
| `E_CERT_UNTRUSTED` / `E_CERT_EXPIRED` / `E_CERT_HOSTNAME` / `E_CERT_USAGE` / `E_CERT_PARSE` | 证书校验失败 | 不重试 |
| `E_ALPN` | ALPN 没有交集 | 不重试 |
| `E_NO_SHARED_PARAMS` | 没有共同的套件或组 | 不重试 |
| `E_STATE` | 用法错误，例如握手完成前调用 write | 程序缺陷 |
| `E_RANDOM` / `E_NOMEM` / `E_INTERNAL` | 本地资源错误 | 连接作废 |

另外提供宏 `RKTTLS_E_IS_CERT(code)`。HTTP 层据此替换现在 `api.rkt` 里基于文本的正则判断。

**验收**：每个错误码至少有一个触发用例。可复用 badssl 系列和 `interop.sh` 中的三类负向校验。

**状态（2026-11-11）**：已实现，接口同草案，另加 `RKTTLS_E_HANDSHAKE`（无可接受的版本/套件/组/签名算法/key share）与 `RKTTLS_E_CERT_BAD` 的覆盖范围说明。规则：第一个原因保留（分配失败之后的 `internal_error` 告警不会把 `RKTTLS_E_NOMEM` 改成 `RKTTLS_E_INTERNAL`）；未显式指定时按发出的告警推出（`alert_code`）。证书失败的告警按原因区分：过期 `certificate_expired`(45)、主机名 `bad_certificate`(42)、不受信 `unknown_ca`(48)。
触发用例：`make negtest` 的每个拒绝用例同时断言 `rkttls_error_code` 与 `rkttls_alert_sent`（`RKTTLS_E_PROTOCOL`、`RKTTLS_E_ALPN`），两端用例断言 `RKTTLS_E_PEER_ALERT` 与 `rkttls_alert_received`，证书用例覆盖 `CERT_UNTRUSTED`/`CERT_EXPIRED`/`CERT_HOSTNAME`/`CERT_BAD` 并断言服务端收到的告警；`make faulttest` 要求注入失败的一端报 `RKTTLS_E_NOMEM` 或 `RKTTLS_E_RANDOM`；`make engtest` 覆盖 `RKTTLS_E_IO` 与 `RKTTLS_E_STATE`。未覆盖：`RKTTLS_E_HANDSHAKE`、`RKTTLS_E_CERT_USAGE`（R6 才会产生）、`RKTTLS_E_INTERNAL` 的单独用例。

### R6 证书校验补齐（P0，ROADMAP Phase 3.1/3.2/3.4；缺陷 #14、#15）

**现状**：
- `verify_chain`（`src/rkttls.c:415-432`）检查有效期、主机名，以及链能否连到信任库。构建链时取第一个匹配的颁发者，不回溯（#15）。
- 客户端只解析对端证书链的前 8 张（#14）。
- 不检查 keyUsage、EKU、pathLen、名称约束（README「未实现」表）。
- Racket 侧的 `rktcrypto-verify.rkt`（463 行）已经实现了这些检查。

**需求**：作为 HTTP 客户端连公网，至少要做到以下几项。完整范围以 ROADMAP Phase 3 为准。
- 回溯式链构建，按 AKI/SKI 匹配，深度上限可配置。
- 对端证书张数上限可配置，超出上限时返回明确的错误码，不静默忽略。
- 要求叶子证书的 EKU 包含 serverAuth（叶子没有 EKU 扩展时按 RFC 5280 处理）；检查 basicConstraints 和 pathLen。
- 遇到未知的 critical 扩展时拒绝。
- 拒绝 SHA-1 和 MD5 签名，拒绝小于 2048 位的 RSA 密钥。

**状态（2026-11-11）**：回溯式链构建与证书张数上限已完成（ROADMAP #14、#15）。RFC 5280 检查已实现（2026-11-11）：每条到达信任锚的路径都要通过 `path_policy`，不通过就回溯换下一条；全部不通过时报第一条的原因。检查项：叶证书 keyUsage 含 digitalSignature、extKeyUsage 含 serverAuth（或 anyExtendedKeyUsage）；中间 CA keyUsage 含 keyCertSign、extKeyUsage 若存在须允许 serverAuth、pathLenConstraint（信任锚的也算）；路径上所有 CA（含信任锚）的 nameConstraints 对叶证书 SAN 中的 dNSName 与 iPAddress 生效；叶证书与中间证书上不认识的 critical 扩展拒绝（认识的：SAN、basicConstraints、keyUsage、extKeyUsage、nameConstraints、SKI、AKI、certificatePolicies、CRL DP、AIA）；路径上和信任锚的 RSA 密钥不足 2048 位拒绝。错误码 `RKTTLS_E_CERT_USAGE`（RSA 密钥过短为 `RKTTLS_E_CERT_BAD`），告警 bad_certificate(42)。SHA-1/MD5 签名本来就不被 `x509_verify_signature` 接受。未做：AKI/SKI 匹配；证书策略（policy）处理；dNSName/iPAddress 以外的名称约束类型（directoryName、rfc822Name、URI）；名称约束只对叶证书检查，不对中间证书的名字检查；与 `rktcrypto-verify.rkt` 的差分与 x509-limbo。验收：`make negtest` 的 R6 用例 11 项（9 项违规各对应一条检查、2 项正向对照：pathLen 1、名称约束允许 localhost），PKI 由 `test/mkpki.sh` 生成；同一组用例链接到上一提交 33db4c559a 时这 9 项违规均被接受。

**审查修复（2026-11-12）**：
- 信任锚当颁发者时原来不检查 CA 身份、keyCertSign 与有效期：pin 一张 CA:FALSE 证书后，持有其私钥者可为任意主机名签发证书并被接受。现在 `anchor_usable` 检查这三项，不满足时报 `RKTTLS_E_CERT_USAGE`（"trust anchor is not a CA" / "trust anchor keyUsage lacks keyCertSign"，告警 42）或 `RKTTLS_E_CERT_EXPIRED`（"trust anchor expired or not yet valid"，告警 45）。`x509_cert` 新增 `version`。
- 主机名是否为 IP 原来用 `sscanf("%u.%u.%u.%u")` 判断，只看前缀：`1.2.3.4.example.com` 被当作 IP 1.2.3.4 与 iPAddress SAN 比对，也不发 SNI。现在 `x509_ip_literal` 用 `inet_pton` 判断整串（IPv4 与 IPv6），主机名匹配与 SNI 共用；IP 字面量只与同长度的 iPAddress 比对，不发 SNI（RFC 6066 §3）。

**验收**：
1. badssl.com 四类异常站点（同 R2）全部被拒绝。
2. x509-limbo 子集的通过率公布，未通过的用例逐项列出。
3. 同一证书集用 `rktcrypto-verify.rkt` 和 rkttls 分别校验，结论没有分歧。

### R7 缺陷修复（P0，ROADMAP Phase 1）

- **ROADMAP §2 已列缺陷**：#1–#13、#16，原样纳入。
  - 其中 #1（OOM 时堆越界写）、#2 和 #3（私钥及 secret 释放前不清零，或清零被编译器消除）、#4（熵源失败时不检查）在接入 Racket 之前必须修完。
    **状态（2026-11-11）**：#1–#4 已修复，同时修复同类的 #19（`strdup(sni)` 失败时跳过主机名校验）、#20（x509 分配不检查、私钥残留），见 ROADMAP §2；验证：`make faulttest` 109 次注入全部上报，`make test`、`make interop` 通过。

    **更正与审查修复（2026-11-12）**：
    - 「109 次注入全部上报」不成立。faulttest 只要求某一端报错；有 3 次注入（第 37、58、81 次分配，客户端发送 Certificate/Finished 的缓冲）失败后，被注入的客户端仍从 `rkttls_handshake` 返回 OK，随后 `rkttls_write` 照常加密发送，违反 C1，报错的只是收到 internal_error 告警的服务端。原因是 `send_hs` 的返回值没有检查，状态被改回 S_DONE。
    - 修复（P2）：所有握手消息与 CCS 的发送都检查返回值（`send_hs_free`），失败即结束握手；记录加密失败改走 `fatal`，此前只返回 ERROR，不设状态也不设错误码。faulttest 新增不变量：`rkttls_handshake` 返回 OK 的一端不得已记录错误码。用旧库验证：上述 3 次注入被判为 CORRUPT。
    - 同批审查修复：
      - P1：服务端 ALPN 越界写。`alpn_sel` 原为 64 字节，本端配置的协议名 ≥64 字节且客户端提供同名协议时，`memcpy` 写出缓冲；用旧库验证，ASan 报 heap-buffer-overflow，WRITE of size 255。现在 ctx 构造时拒绝空项和超过 255 字节的项（RFC 7301 §3.1），`alpn_sel` 扩到 256 字节。
      - P3：服务端原来总是在 EncryptedExtensions 里回应 record_size_limit，违反 RFC 8446 §4.2 MUST NOT。现在只在 ClientHello 带了它时回应。用 OpenSSL 3.6 s_client（不发该扩展）连旧库和新库的 tlsserve：旧库 EE 含 type 28，新库 EE 为空。
      - P4：开启校验但 server_name 为 NULL 时，原来只校验证书链、不校验主机名。现在第一次 `rkttls_handshake` 就以 `RKTTLS_E_CERT_HOSTNAME` 失败，什么都不发；用旧库验证，旧库照常发出 248 字节的 ClientHello。
      - P5：`rkttls_selftest` 原来把 `rktcrypto_tls13_selftest` 返回 1（第 1 步 early secret KAT 失败）当作通过，现在只接受 0。测试经 `RKTTLS_TESTING` 下可替换的函数指针完成。
    - 回归测试：`make engtest` P1、P4、P5，`make negtest` P3，`make faulttest` P2。
    #5、#6（`make tsantest`、`make sigpipetest`）、#14–#16、#18 也已修复，§2 中只剩 #17 未修。#7–#13 与同类的 #21–#23 也已修复：`make negtest` 22 项负例全部通过（同一组负例在修复前的代码上只有 3 项通过，均为正向对照或边界值用例）。
- **新增 #18：票据缓存主机名被截断**（已验证）
  - 主机名字段是 `char host[96]`（`src/rkttls.c:72`）。写入用 `snprintf(e->host, sizeof e->host, ...)` 截断到 95 字节；写入前找旧条目用 `strncmp(..., sizeof e->host - 1)` 只比较前 95 字节，而 `cache_lookup` 用 `strcmp` 比较完整名字（`:464-470`）。
  - **更正（2026-11-11）**：v0 写的「前 95 字节相同的两个名字命中同一条缓存」不准确。实际后果有三条，均由 `test/negative.c` 在修复前复现：96 字节及以上的名字永远无法恢复会话；名字 B 恰好等于 A 的前 95 字节时，A 的票据会提供给 B；共享 95 字节前缀的名字互相覆盖缓存条目。
  - **状态**：已修复（2026-11-11），缓存键为完整主机名；#16 同时修复。

### R8 查询与回调（P1，ROADMAP Phase 2.3/2.5）

| 接口 | 用途 |
|---|---|
| `rkttls_peer_cert_count(t)`、`rkttls_peer_cert_der(t, i, &len)` | HTTP 层记录日志，做证书 pinning |
| keylog（SSLKEYLOGFILE 格式）：引擎模式下以「取下一条 keylog 行」的查询形式提供，fd 模式可以是回调 | 用 Wireshark 解密抓包，排查 HTTP/2 和 HTTP/3 问题。secret 目前在 `src/rkttls.c:87` 的结构体内 |
| 校验策略追加：在内置校验通过之后，再执行调用方给定的谓词（例如固定公钥） | pinning |
| TLS exporter（RFC 8446 §7.5） | HTTP 用不到，可放到 P2 |

### R9 配置对象（P1，ROADMAP Phase 2.2；缺陷 #13、#16）

- **ALPN 的两个方向**：
  - 服务端：没有交集时发 `no_application_protocol`（#13）。
  - 客户端：服务端不选 ALPN 时允许继续，`rkttls_alpn_selected` 返回 `""`，HTTP 层回退到 http/1.1。这一行为要保持，并写进头文件说明。
- **票据缓存**：容量可配置（现在固定 64 条，`src/rkttls.c:467`），缓存键绑定 (SNI, ALPN)（#16），可以按主机清除。
- **其余配置项**：套件和组的启用及顺序、对端证书张数上限（R6）、链深度上限。
- **单条握手消息长度上限**（R1，已完成）：`rkttls_ctx_set_handshake_limit`，默认服务端 65536、客户端 131072 字节；收到 4 字节消息头时就检查，超过即 decode_error。认证前每种消息只接受一次（第二个 CertificateRequest 为 unexpected_message），所以这个上限也限制了 transcript。Racket：两个上下文构造函数的 `#:handshake-limit`。

### R10 QUIC-TLS 接口（P2，新增）

**现状**：
- 握手消息经过 record 层发送：`send_hs` → `send_record`（`src/rkttls.c:335`、`:309`）。
- secret 只保存在连接结构体内（`:70`、`:87`）。
- 客户端发 32 字节 legacy_session_id（`:485-487`），并发送 CCS（`:619`、`:714`、`:741`）。
- 写方向每 2^24 条记录会主动发起 KeyUpdate（README）。
- 没有 `quic_transport_parameters` 扩展。

**需求**（依据 RFC 9001）：
1. 握手消息按加密级别（Initial、Handshake、Application）输入和输出，不经过 TLS record 层（§4.1）。
2. 每个级别的读写 secret 和所用套件交给调用方（§4.1.4）。
3. 支持设置和读取 `quic_transport_parameters` 扩展（codepoint 0x39，§8.2）。
4. QUIC 模式下关闭 middlebox 兼容模式：legacy_session_id 为空，不发 CCS（§8.4）。
5. QUIC 模式下不发 TLS KeyUpdate 消息，QUIC 有自己的密钥更新机制（§6）。
6. ALPN 必须协商成功，否则发 `no_application_protocol`（§8.1）。
7. TLS 告警交给调用方，由调用方转换成 QUIC CONNECTION_CLOSE，错误码为 0x0100 + 告警描述码（§4.8）。
8. 不做 0-RTT（与 D3 一致）。用 NewSessionTicket 做 1-RTT 会话恢复。

**接口形态（Q1，已定为事件队列）**：有两种成熟做法——
- 事件队列：Go `crypto/tls` 的 `QUICConn` / `NextEvent`。
- 回调：BoringSSL 的 `SSL_QUIC_METHOD`。

建议用事件队列：Racket FFI 不需要从 C 回调进 Racket，也和 R1 的「不调用回调」约束一致。

```c
enum { RKTTLS_LEVEL_INITIAL, RKTTLS_LEVEL_HANDSHAKE, RKTTLS_LEVEL_APPLICATION };
enum { RKTTLS_QEV_NONE, RKTTLS_QEV_SET_READ_SECRET, RKTTLS_QEV_SET_WRITE_SECRET,
       RKTTLS_QEV_WRITE_DATA, RKTTLS_QEV_PEER_TRANSPORT_PARAMS, RKTTLS_QEV_HANDSHAKE_DONE };
typedef struct { int kind, level, suite; const uint8_t *data; size_t len; } rkttls_quic_event;

rkttls *rkttls_new_quic(rkttls_ctx *ctx, const char *server_name);
int     rkttls_quic_set_transport_params(rkttls *t, const uint8_t *p, size_t n);
int     rkttls_quic_start(rkttls *t);                                         /* 客户端：生成 ClientHello */
int     rkttls_quic_input(rkttls *t, int level, const uint8_t *data, size_t n); /* CRYPTO 帧数据 */
int     rkttls_quic_next_event(rkttls *t, rkttls_quic_event *ev);           /* data 指针在下一次调用前有效 */
```

**验收**：
1. QUIC 模式下 ClientHello 的 legacy_session_id 为空、不发 CCS、带 0x39 扩展。用抓包或单元测试检查编码。
2. 与支持 QUIC 的 TLS 实现做握手层互操作：rkttls QUIC 客户端加一个最小 QUIC 传输层，对接 quic-go 或 ngtcp2。传输层属于 HTTP/3 项目，不属于 rkttls。

**状态（2026-11-13）**：已实现，客户端与服务端都有，分支 `feat/rkttls-quic`。接口同草案，补充如下：
- 级别编号与 QUIC、BoringSSL、OpenSSL 一致：`RKTTLS_LEVEL_INITIAL` 0、`RKTTLS_LEVEL_HANDSHAKE` 2、`RKTTLS_LEVEL_APPLICATION` 3（1 是 0-RTT，不用）。
- `rkttls_quic_input` 把数据接到握手缓冲后直接推进状态机，返回 OK 或 ERROR；`rkttls_quic_next_event` 返回 1（填好事件）或 0（队列空），事件数据在下一次调用或 `rkttls_free` 之前有效。同一级别相邻的 WRITE_DATA 合并成一个事件。
- 服务端在 `rkttls_quic_start` 处什么都不做；transport parameters 须在 ClientHello 到达前设好。`rkttls_new_quic` 要求上下文有 ALPN。

实现：握手状态机不分叉。QUIC 模式下 `send_record` 把握手字节作为当前写级别的 WRITE_DATA 入队，告警和 change_cipher_spec 不发；原来安装记录层密钥的四处改为 `install_secret`，QUIC 模式下改为发 SET_READ_SECRET / SET_WRITE_SECRET 事件并切换级别；`rkttls_quic_input` 检查数据的级别等于当前读级别（RFC 9001 §4.1.3），否则 unexpected_message。需求逐条：
1. 握手消息按级别进出，不经记录层。
2. 每个级别的读写 secret 与套件经事件交出（Initial 级别由 QUIC 自己从连接 ID 派生，不经 TLS）。
3. 0x39 扩展：客户端在 ClientHello、服务端在 EncryptedExtensions 发出，对端的经 PEER_TRANSPORT_PARAMS 事件交出；对端没发时 missing_extension（§8.2）。TLS over TCP 的连接收到 0x39 时 unsupported_extension（§8.2 对「支持该扩展的实现」的要求）。
4. legacy_session_id 为空、不发 CCS；服务端收到非空 legacy_session_id 时 illegal_parameter（§8.4 要求 PROTOCOL_VIOLATION，本接口只能给出 TLS 告警，由调用方映射）。QUIC 模式不发 record_size_limit。
5. 不发 TLS KeyUpdate；收到时 unexpected_message（§6）。
6. 必须协商出 ALPN，否则 no_application_protocol，`alpn_lenient` 也不例外（§8.1）。
7. 不发告警；出错后 `rkttls_alert_sent()` 即调用方应放进 CONNECTION_CLOSE（0x0100 + 告警）的值。
8. 不做 0-RTT；NewSessionTicket 在 Application 级别收发，用于 1-RTT 恢复。QUIC 与 TLS over TCP 的票据互不使用：客户端缓存按传输区分，服务端把传输计入票据里的 SNI 摘要。
记录层接口（`rkttls_handshake/read/write/shutdown/input/output`）对 QUIC 连接返回 ERROR，错误码 RKTTLS_E_STATE，连接仍可用。

验收（macOS arm64，ASan/UBSan 构建）：
- `make quictest`（test/quic.c）13 项：两端各级别的读写 secret 两两相等、transport parameters 双向、ClientHello 编码（session id 为空、带 0x39、无 record_size_limit）、整段输入与逐字节输入、QUIC 会话恢复、QUIC 与 TCP 票据不互用，以及上面各条失败路径与 API 误用。用两处故意的改错（客户端握手级别读写 secret 对调；照发 32 字节 session id）各让 3 项与 6 项失败，确认测试能检出。
- `make quicinterop`（test/quic-openssl.c）对 OpenSSL 3.6.3 的第三方 QUIC TLS 接口（`SSL_set_quic_tls_cbs`）9 项全过：rkttls 客户端对 OpenSSL 服务端的三个套件、OpenSSL 只接受 X25519MLKEM768 时的 HelloRetryRequest、用 OpenSSL 的票据恢复；OpenSSL 客户端对 rkttls 服务端的证书校验、用 rkttls 的票据恢复、只带 P-384 key share 时 rkttls 发 HelloRetryRequest。每项比较双方各级别的 secret 与 transport parameters。OpenSSL 低于 3.5 时程序报告跳过。
- `make faulttest` 加入两次 QUIC 握手（完整与恢复）：165 次分配失败、42 次随机数失败全部如实报告。它查出一处缺陷：处理 Certificate 时保存叶证书的分配失败没有立即检查，同一次调用里接着处理 CertificateVerify，报成 internal_error（"leaf reparse"）而不是内存不足。QUIC 一次输入整组握手消息时触发；TLS 下对端把多条握手消息放进同一条记录时同样会触发（推断）。现在 client_step、server_step、process_post_hs 在处理每条消息前检查分配失败。

未做（当时）：Racket 侧的 QUIC 绑定、0-RTT；作为 QUIC 客户端连真实服务器需要 QUIC 传输层，属于 HTTP/3 项目。

**0-RTT 与 Racket 绑定（2026-11-13，HTTP/3 阶段 1 的 Q0，`collects/net/quic/README.md` §2）**：用户把 0-RTT 列入阶段 1 的范围，需求 8 改为支持 0-RTT。
- 接口：`rkttls_quic_set_early_data`（握手前开启；服务端签发的票据随之允许 0-RTT）、`rkttls_quic_set_session_data`（客户端：随本连接收到的票据保存的数据，即服务端的 transport parameters，RFC 9000 §7.4.1 要求 0-RTT 遵守它们）、`rkttls_quic_set_early_data_context`（服务端：0-RTT 所依赖的设置，取 SHA-256 存进票据，对不上就拒绝）；级别 1（`RKTTLS_LEVEL_EARLY`）；事件 `EARLY_DATA`（客户端发起 0-RTT，交回随票据保存的数据）、`EARLY_DATA_ACCEPTED`、`EARLY_DATA_REJECTED`。
- 票据：NewSessionTicket 带 early_data，值为 0xffffffff（RFC 9001 §4.6.1；客户端收到其他值时 illegal_parameter）；票据明文加入套件、是否允许 0-RTT、0-RTT 上下文摘要。客户端缓存保存套件、是否允许与会话数据。
- 客户端：只在第一个 ClientHello、用允许 0-RTT 的票据时发 early_data；client_early_traffic_secret 按 RFC 8446 §7.1 从票据 PSK 的 early secret 与 ClientHello 求出，以 SET_WRITE_SECRET（级别 1）交出；EncryptedExtensions 带 early_data 即被接受（同时检查确实用了该 PSK 与套件），否则拒绝；遇到 HelloRetryRequest 一律拒绝。
- 服务端接受的条件：开启 0-RTT、票据允许、同一 0-RTT 上下文与套件、不在 HelloRetryRequest 之后、客户端报告的票据年龄与服务端的相差不超过窗口（默认 10 秒，RFC 8446 §8.3；两端的时刻都取自不回拨的时钟，签发时刻以毫秒存进票据）、该票据的 0-RTT 在此前两倍窗口的时间内没被接受过（RFC 8446 §8.1）。
  - 接受过的票据按随机 nonce 记在上下文的表里（先进先出的环加散列链，按需加倍，默认上限 65536 条）。重放的 ClientHello 与原件逐字节相同，票据年龄受 binder 保护，所以年龄检查只在首次接受之后至多两倍窗口的时间内会放过它；一条记录保存两倍窗口即可保证重放不被接受。表满时拒绝 0-RTT（握手照常以 1-RTT 完成），最多两倍窗口之后恢复。
  - 条数和窗口用 `rkttls_ctx_set_early_data_replay` 设置（Racket：`rkttls-server-context` 的 `#:early-data-entries`、`#:early-data-window-ms`）。
- 验收：`make quictest` 加 6 项（接受；服务端关闭、上下文不同时拒绝；同上下文接受；同一个 ClientHello 重放，第二次拒绝；max_early_data_size 不是 0xffffffff 的 QUIC 票据报错），共 19 项；`make quicinterop` 加 4 项，两个方向的 0-RTT 都被 OpenSSL 3.6.3 接受、双方级别 1 的 secret 相同（OpenSSL 一侧 `SSL_set_quic_tls_early_data_enabled` 须在 `SSL_set_quic_tls_cbs`、客户端还须在 `SSL_set_session` 之后调用，否则返回 0），共 13 项；`make faulttest` 的 QUIC 场景开启 0-RTT，第二次握手实际走 0-RTT：170 次分配失败、42 次随机数失败全部如实报告。
- Racket 绑定：`collects/openssl/private/rkttls-ffi.rkt` 加 QUIC 的 8 个函数、级别与事件常量、`_rkttls_quic_event` 结构。`make racketquic`（test/racket-quic.rkt）在 Racket 里驱动两个连接的握手与 0-RTT，比较各级别的 secret 与 transport parameters：10 项全过。

### R11 rktcrypto 补充 QUIC header protection 原语（P2，新增）

**现状**：
- `racket/src/crypto/rktcrypto.h` 只公开了 AEAD（`:141-177`）、HKDF（`:228-233`）、`rktcrypto_tls13_expand_label`（`:239`）。
- 没有原始的 AES 分组加密函数，也没有原始的 ChaCha20 函数（对该头文件 grep `aes|chacha` 只匹配到 AEAD 常量和随机数相关注释）。

**需求**：RFC 9001 §5.4 的 header protection 需要两种运算：
- 单个 AES-ECB 分组加密（AES-128/256 套件）。
- 带 counter 和 nonce 的 ChaCha20 块函数（ChaCha20 套件）。

建议提供窄接口，不对外暴露通用的 ECB：

```c
int rktcrypto_quic_hp_mask(int aead_alg, const uint8_t *hp_key, size_t key_len,
                           const uint8_t sample[16], uint8_t mask[5]);
```

`quic key`、`quic iv`、`quic hp` 的派生用现有的 `rktcrypto_tls13_expand_label` 即可。

**验收**：RFC 9001 Appendix A 的测试向量逐字节一致——A.1 Initial 密钥派生、A.2 客户端 Initial 的包保护与 header protection、A.5 ChaCha20 短包头。

**状态（2026-11-13）**：已实现，接口同草案，参数类型按 rktcrypto.h 的惯例改为 `const unsigned char *` 与 `intptr_t`（公开头文件不用数组参数）：

```c
int rktcrypto_quic_hp_mask(int aead_alg, const unsigned char *hp_key, intptr_t key_len,
                           const unsigned char *sample, unsigned char *mask);   /* sample 16 字节，mask 5 字节 */
```

- AES-128-GCM、AES-256-GCM、AES-128-CCM：对 sample 做一次 AES 分组加密（`rktcrypto_aes_expand_key` + `rktcrypto_aes_enc_block`，arm64、x86 与可移植实现都有），取前 5 字节；ChaCha20-Poly1305：counter 为 sample[0..3]（小端），nonce 为 sample[4..15]，取 `rktcrypto_chacha20_block` 输出的前 5 字节。key_len 不是该 AEAD 的密钥长度、或为其他算法时返回 0。轮密钥与密钥流块用后清零。
- 实现放在 `rktcrypto_aead.c`：它已经同时包含 rktcrypto.h 与内部的 rktcrypto_cipher.h；放进 rktcrypto_tls13.c 需要加包含 rktcrypto_cipher.h，gcc 15 会因两个头文件对同一批函数一个写数组参数、一个写指针参数而多报 5 条 `-Warray-parameter`。
- `rktcrypto.inc`、`rktcrypto.def` 各加 1 条（parse.rkt 重新生成）；Racket 侧绑定 `quic-hp-mask`（collects/openssl/private/rktcrypto-ffi.rkt），供 QUIC 传输层使用。
- 验收：`src/crypto/tests/test-quic-rfc9001.rkt`，29 项检查全部通过。向量用脚本从 RFC 原文提取。覆盖 A.1 全部密钥；A.2 与 A.3 的 sample、mask、受保护的包头与完整的受保护包（1200 字节与 135 字节）；A.4 Retry 完整性标签（RFC 9001 §5.8 的固定密钥与 nonce）；A.5 的 key、iv、hp、ku、nonce、mask 与 21 字节的完整包；以及错误密钥长度、非 QUIC 套件被拒绝。

### R12 平台与构建（ROADMAP Phase 0）

- **Linux**：`send` 改用 `MSG_NOSIGNAL`（#6）。
- **rktasm**：把生成的 `.S` 提交进仓库，只在 regen 时调用 rktasm（ROADMAP §0.1）。
- **符号导出**：从 Racket 可执行文件导出 `rkttls_*` 符号，与 R2 一起做。
- **优先级**：只在本机 macOS arm64 上使用时为 P1；要随 Racket 一起发布时为 P0。

### C1 契约：握手完成之前不产生应用数据（现有行为，需要写进头文件并加测试）

- **现有行为（已验证）**：`rkttls_write` 在握手完成前返回错误（`src/rkttls.c:839`），而且不支持 0-RTT。
- **HTTP 层的依赖**：「`connect` 阶段失败 = 请求字节一个都没发出」这一判断，在 TLS 层就靠这条契约成立。
- **需求**：
  - 在头文件中写明这条契约。
  - 引擎模式下，`rkttls_output` 在握手完成前只会输出握手记录。
  - 加单元测试：握手完成前调用 `rkttls_write`，返回 `E_STATE`；输出缓冲里没有类型为 23（application_data）的记录。
- **状态（2026-11-11）**：契约已写入 `include/rkttls.h`（`rkttls_write` 声明之前）。`make engtest` 的 C1 用例：握手开始前、发出 ClientHello 之后各调用一次 `rkttls_write`，均返回 `RKTTLS_ERROR`、`RKTTLS_E_STATE`，输出缓冲不变；之后握手与回显照常完成。（加密握手记录的外层类型也是 23，按外层类型判断不可行，改为断言输出缓冲不变。）

---

## 3. 建议顺序

| 阶段 | 内容 | 达成后可以做的事 |
|---|---|---|
| A | R7（先修 #1–#4）→ R1 → R4、R5、C1 → R3 → R6 → R2（需要时加上 R12） | HTTP/1.1 客户端用 rkttls 后端连公网 |
| B | R8、R9 | HTTP/2；用 keylog 排障 |
| C | R11 → R10 | 开始 HTTP/3（QUIC 传输层另行立项） |

---

## 4. 待决事项

| # | 问题 | 选项 | 建议 / 结论 |
|---|---|---|---|
| Q1 | QUIC 接口形态 | 事件队列（Go）/ 回调（BoringSSL） | **已定（2026-11-11）**：事件队列，理由见 R10 |
| Q2 | Racket 侧集成范围 | (a) 只作为 HTTP 客户端的 TLS 后端；(b) 替换 `openssl` 模块里的 TLS 1.3 状态机（ROADMAP D1 选项 b） | **已定（2026-11-11）**：先 (a)。与 `rktcrypto-tls13.rkt` 做差分测试，Phase 5 之后再评估 (b) |
| Q3 | 是否实现 TLS 1.2（ROADMAP D2） | 做 / 不做 | 本项目不需要（openrouter.ai 已验证使用 1.3）。如果 HTTP 客户端要作为通用库，需要连只支持 1.2 的服务器时必须做 |
| Q4 | R12 的平台范围 | 只做 macOS arm64 / 加 Linux | 取决于是否随 Racket 一起发布 |
