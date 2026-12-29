# rkttls 生产化路线图

分支名：`rkttls-prod`。日期：2026-11-08。基线：`rkttls` v2（2026-11-02，`src/` + `include/` + `asm/` 共 1315 行）。

> **2026-11-08 更新**：已并入 racket 树 `racket/src/rkttls`（分支 `feat/rkttls`；并入前原样快照在 `backup/rkttls-v2-2026-11-08`）。
> §0.1 表中 Makefile、rktasm.sh、测试证书的绝对路径已改为树内相对路径。仍未解决：librktcrypto 只能由 Racket 构建产出；
> rkttls 未纳入 `build.zuo`；构建时仍调用 rktasm；§0.3 的 D1（与 `collects/openssl` 的 Racket 实现如何分工）未决。
> **2026-11-11 更新**：已纳入 `build.zuo` 并静态链接进 Racket（INTERFACE-REQUIREMENTS R2）；构建不再调用 rktasm（汇编内核以生成结果提交，`make asmcheck` 校验）。D1 仍未决。

目标：把 rkttls 从"研究用 TLS 1.3 服务端/客户端"推进到**可作为独立 C 库发布、可承载公网 HTTPS 流量**的实现，
对标对象是同类 TLS 1.3 C 库（picotls、BearSSL、s2n-tls）在协议严格性、API、验证体系上的水平。

结论分三档标注：**已验证**（有实测或源码行号）、**推断**（有间接证据，写明缺口）、**未知**。

---

## 0. 结论

### 0.1 rkttls 是不是独立的库

**代码和 API 独立，构建、平台、仓库不独立。**

| 维度 | 状态 | 依据 |
|---|---|---|
| 代码 | 独立 | **已验证**：`librkttls.a` 只引用 rktcrypto 的 36 个符号，全部在公开头 `rktcrypto.h` 中；不链接 Racket 运行时、不调用 rktcrypto 内部符号 |
| 公开 API | 独立 | `include/rkttls.h`，不透明结构体，返回码 `RKTTLS_*` |
| 密码学依赖的获取方式 | 不独立 | `Makefile:2` 写死 `racket-rgc-new/racket` 绝对路径；`librktcrypto.a` 只能由 Racket 的 zuo 构建系统产出（`racket/src/crypto/build.zuo`），没有独立构建入口 |
| 构建工具 | 不独立 | `asm/rkttls_rec.asm` 每次构建都要 Racket + rktasm 生成 `.s`（`rktasm.sh` 写死 rktasm 路径），而 rktcrypto 自己的纪律是提交生成的 `.S`、只在 `regen` 时调用 rktasm |
| 测试 | 不独立 | `Makefile:8`、`test/interop.sh:6` 引用 `corotine-design/certs`；互操作依赖 Homebrew OpenSSL 路径 |
| 平台 | 只覆盖 macOS arm64 | **已验证**只在该平台编译测试；`src/rkttls.c:175` `send(..., 0)` 在 Linux 上对端关闭时会触发 SIGPIPE（macOS 靠调用方设置 `SO_NOSIGPIPE` 规避）；`.asm` 只产出 Apple 语法 |
| 版本控制/发布 | 无 | 不是 git 仓库；无版本号、无安装目标、无 pkg-config |

### 0.2 距离生产级还差什么

**已验证**：TLS 1.3 服务端主路径功能可用。`test/interop.sh` 13 组用例全部通过（对 OpenSSL 3.6 双向、curl/LibreSSL、HRR 双向、PSK 恢复双向、X25519MLKEM768 双向、SNI 选证书、ALPN 偏好）。代理实测每请求 CPU 比 OpenSSL 低 11%～26%（`corotine-design/REPORT.md` §3.8）。

差距分三类：

1. **协议严格性与内存安全**：§2 列出 17 项已在源码中确认的缺陷，其中 3 项属于内存安全或密钥残留（OOM 时越界写、ML-KEM 私钥释放前不清零、清零可被编译器消除）。
2. **库级 API**：只有 fd 一种 I/O 方式；没有错误码、配置对象、回调（SNI/ALPN/证书校验/keylog）、对端证书访问、exporter。
3. **验证体系**：没有 fuzz、没有 sanitizer 构建、没有 BoGo/tlsfuzzer、没有 RFC 8448 全流程逐字节测试、没有 CI、没有多平台。

### 0.3 与 Racket 侧 TLS 实现的关系（需要决策，见 §5 D1）

**已验证**：rktcrypto 树里已有一套完成的 TLS 实现，状态机在 Racket，密码学在 C：

| 文件 | 行数 | 覆盖 |
|---|---|---|
| `collects/openssl/private/rktcrypto-tls13.rkt` | 1866 | 1.3 客户端/服务端、PSK/票据、exporter、keylog、post-handshake auth、KeyUpdate、CertificateRequest |
| `collects/openssl/private/rktcrypto-tls12.rkt` | 1233 | TLS 1.2 |
| `collects/openssl/private/rktcrypto-verify.rkt` | 463 | 链验证：keyUsage、EKU、pathLen、名称约束、critical 扩展 |
| `collects/openssl/private/rktcrypto-ocsp.rkt` | 191 | OCSP |

rkttls 是同一协议在 C 里的**第二份实现**。`TLS-REWRITE-PLAN.md` §2 有意把状态机放在 Racket（理由：与端口泵集成）。两份实现并存的代价是双倍维护；收益是可以互为差分测试对象，且 rkttls 能服务非 Racket 程序（`corotine-design`）。

---

## 1. 现状盘点

| 能力 | 状态 |
|---|---|
| TLS 1.3 客户端/服务端，3 个套件 | 已实现，互操作验证 |
| x25519、secp256r1、X25519MLKEM768 | 已实现，互操作验证 |
| HelloRetryRequest（双向，含 cookie 回显） | 已实现，互操作验证 |
| PSK 票据恢复（psk_dhe_ke，无状态票据，客户端按 SNI 缓存） | 已实现，互操作验证；票据密钥进程内随机、不轮换 |
| SNI 多证书、ALPN 偏好列表、record_size_limit | 已实现 |
| KeyUpdate（接收、应答、写方向 2^24 记录主动更新） | 已实现；主动更新路径**未经测试**（需要 2^24 条记录） |
| 证书：EC P-256/384/521、RSA（PSS 签 CV） | 已实现 |
| 链验证：subject/issuer 字节匹配 + 签名 + 有效期 + SAN | 已实现；无 keyUsage/EKU/pathLen/名称约束 |
| TLS 1.2、mTLS、0-RTT、OCSP stapling、Ed25519 证书、ECH | 未实现 |

---

## 2. 已确认缺陷（源码行号以 v2 为准）

| # | 位置 | 问题 | 后果 | 修复 |
|---|---|---|---|---|
| 1 | `rkttls.c:315` | `buf_reserve` 失败不检查，随后 `record_seal` 直接写 `ob.p + ob.n` | OOM 时堆越界写 | 所有 `buf_*` 返回值上传，失败即 `internal_error`。**已修复（2026-11-11）**：`buf_t.oom` 粘滞标志，`send_hs`/`send_record`/`recv_record`/握手循环检查；`patch16/24` 越界保护；`make faulttest` 逐次注入分配失败验证 |
| 2 | `rkttls.c:156` | `mlkem_sk`（2400 B 私钥）`free` 前不清零 | 私钥残留在已释放堆内存 | 用 `rktcrypto_secure_clear`。**已修复（2026-11-11）**；另外握手完成时清零临时私钥与握手阶段 secret（`clear_handshake_secrets`） |
| 3 | `rkttls.c:157` | `memset(t,0,...)` 紧接 `free`，可被编译器消除；`dir_t`、握手秘密都在其中 | 同上 | 同上；`rb/pb/hb` 中的明文也清零。**已修复（2026-11-11）**：结构体与各缓冲区释放前 `rktcrypto_secure_clear`，缓冲区扩容改为新块拷贝并清零旧块（不再 `realloc`）；栈上 16 KB 明文缓冲留待 #17 |
| 4 | `rkttls.c:485` 等 | `rktcrypto_random_bytes` 返回值不检查 | 熵源失败时用未初始化/全零随机数 | 失败即中止握手。**已修复（2026-11-11）**：全部 9 处经 `rand_fill` 检查，服务端区分本地失败（`internal_error`）与对端 key share 错误 |
| 5 | `rkttls.c:171` | 全局计数器非原子，多线程并发自增 | C11 数据竞争（未定义行为），计数不准 | 改为 per-conn 或 `_Atomic`。**已修复（2026-11-11）**：relaxed 原子计数；`make tsantest`（8 线程共享 ctx）修复前 65 次竞争报告、修复后 0；同时系统调用后立即保存 errno（修复前 TSan 打印报告改写 errno，使 3 个连接把 EAGAIN 误判为错误，推断）；`fill_in` 的 `buf_reserve` 返回值改为检查 |
| 6 | `rkttls.c:175` | `send(..., 0)` | Linux 上 SIGPIPE 终止进程 | Linux 用 `MSG_NOSIGNAL`。**已修复（2026-11-11）**：平台有 `MSG_NOSIGNAL` 时使用（Linux、macOS 均有，macOS 上已验证返回 EPIPE）；`make sigpipetest` 修复前子进程被 SIGPIPE 杀死、修复后返回 `RKTTLS_ERROR` |
| 7 | `rkttls.c:543` | 客户端不校验 `legacy_session_id_echo` | 违反 RFC 8446 §4.1.3 MUST | 比对，失败 `illegal_parameter`。**已修复（2026-11-11）**；负例 `test/negative.c` |
| 8 | `rkttls.c:549/582/659` | 三处扩展循环都不拒绝重复扩展 | 违反 §4.2 MUST | 位图去重，`illegal_parameter`。**已修复（2026-11-11）**：ServerHello、EncryptedExtensions、ClientHello 三处去重（超过 64 个扩展报 `decode_error`），扩展块末尾残留字节报 `decode_error`；负例覆盖 SH、CH，EE 未覆盖（加密消息，假对端无法构造） |
| 9 | `rkttls.c:671` | 服务端不检查 `pre_shared_key` 是 ClientHello 最后一个扩展 | 违反 §4.2.11 MUST，binder 覆盖范围可被构造 | 检查位置。**已修复（2026-11-11）**；负例覆盖 |
| 10 | `rkttls.c:194` | 切换密钥时不检查 `hb` 里是否残留未处理的握手字节 | 违反 §5.1 MUST（握手消息不得跨密钥变更） | `set_traffic` 前断言 `hb.n == 0`，否则 `unexpected_message`。**已修复（2026-11-11）**：ClientHello、ServerHello、双方 Finished、KeyUpdate 之后检查；负例覆盖 SH、CH、KeyUpdate |
| 11 | `rkttls.c:360` | 解密后内层明文长度不检查是否 > 2^14+1 | 违反 §5.4（应发 `record_overflow`） | 加检查。**已修复（2026-11-11）**；同时明文记录（含 CCS）长度上限 2^14；负例覆盖 2^14+1（接受）与 2^14+2（拒绝） |
| 12 | `rkttls.c:562` | HRR 选择的组若已在 CH1 中提供了份额，未拒绝；CH2 与 CH1 一致性不检查 | 违反 §4.1.4 MUST | 记录 CH1 已发组；服务端比对 CH2。**已修复（2026-11-11）**：客户端拒绝重复请求已发份额的 HRR、不改变 ClientHello 的 HRR、组与 HRR 不一致的 ServerHello；服务端核对 ClientHello2 的 random、session_id、cipher_suites 与 key_share；负例覆盖 |
| 13 | `rkttls.c:725` | ALPN 无交集时不发告警 | 违反 RFC 7301 §3.2（应发 `no_application_protocol`） | 加告警，可配置为宽容模式。**已修复（2026-11-11）**；`rkttls_ctx_set_alpn_lenient` 开启宽容模式；负例覆盖两种模式 |
| 14 | `rkttls.c:594` | 客户端只解析前 8 张证书，多余的静默忽略 | 长链（交叉签名）验证失败或行为不明确 | 上限可配，超限明确报错。**已修复（2026-11-11）**：上限 16 张（`MAX_PEER_CERTS`，可配置留给 Phase 2 配置对象），超出报 `bad_certificate`；负例：10 张接受、17 张拒绝 |
| 15 | `rkttls.c:427` | 链构建取第一个匹配的颁发者，不回溯 | 交叉签名/多候选颁发者时误判不受信任 | 回溯式路径构建（§4 Phase 3）。**已修复（2026-11-11）**（回溯部分）：对端证书上深度优先搜索，候选颁发者走不通（不受信根、过期、签名不符）时回退换下一个；路径最多 8 张、每次搜索最多 64 次签名校验；负例：交叉签名的中间证书、排在前面的过期中间证书。AKI/SKI 匹配与 RFC 5280 检查仍属 Phase 3 |
| 16 | `rkttls.c:437` | 票据不绑定 SNI/ALPN/证书 | 多虚拟主机下，一个主机签发的票据可在另一个主机名下恢复（恢复握手不再出示证书） | 票据内写入 SNI 哈希，恢复时比对。**已修复（2026-11-11）**：票据明文加入签发时 SNI 的 SHA-256，恢复时与 ClientHello 的 SNI 比对，不一致则不接受 PSK、走完整握手；ALPN、证书未绑定；负例覆盖 |
| 17 | `rkttls.c:314/355` | `send_record`/`recv_record` 各有约 16.5 KB 栈帧 | 嵌入 64 KB 协程栈时余量不足；每条记录多一次 16 KB `memcpy` | 移到连接内缓冲，原地封装 |
| 18 | `rkttls.c:72`、`:464-470`（v2） | 票据缓存主机名为 `char host[96]`：写入时截断到 95 字节，写入前找旧条目用 `strncmp` 比较前 95 字节，`cache_lookup` 则用 `strcmp` 比较完整名字 | 96 字节及以上的名字永远无法恢复会话；名字 B 恰好等于 A 的前 95 字节时，A 的票据会提供给 B；共享 95 字节前缀的名字互相覆盖缓存条目（三者均由负例在修复前复现） | **已修复（2026-11-11）**：缓存键为完整主机名（`host[256]`，更长的名字不缓存），写入与查找都用 `strcmp` |
| 19 | `rkttls.c:151`（v2） | `strdup(sni)` 失败不检查；`t->sni` 为 NULL 时 `verify_chain` 跳过主机名校验 | 内存不足时主机名校验被绕过 | **已修复（2026-11-11）**：复制失败时 `rkttls_new` 返回 NULL；`calloc`、`strdup(alpn)`、ML-KEM 私钥 `malloc` 同样检查 |
| 20 | `rkttls_x509.c:225/238/249/294`（v2） | 读 PEM 文件、解码 DER、扩展证书数组、复制 RSA 私钥时 `malloc`/`realloc` 不检查；私钥文件内容和 DER 释放前不清零 | 内存不足时空指针写；私钥残留 | **已修复（2026-11-11）**：失败上报为 ctx 错误；私钥缓冲 `rktcrypto_secure_clear` 后释放 |
| 21 | `rkttls.c:562`（v2） | 只带 cookie、不带 key_share 的 HRR 被当成「请求不支持的组」拒绝；且 ClientHello2 会重新生成 key share | 与发 cookie-only HRR 的服务端无法握手（RFC 8446 §4.1.4 允许） | **已修复（2026-11-11）**：沿用 ClientHello1 的份额与私钥重发；负例覆盖 |
| 22 | `rkttls.c:351`（v2） | change_cipher_spec 记录任何内容、任何时刻都静默丢弃 | 违反 §5（只能是单字节 0x01，且只在首个 ClientHello 与对端 Finished 之间） | **已修复（2026-11-11）**；负例覆盖 |
| 23 | `rkttls.c:571`（v2） | 不核对 ServerHello 选的组是否在本端发过份额的组里 | 选了未发份额的组时，用旧私钥算出错误的共享密钥，握手在 Finished 才失败、告警码不对 | **已修复（2026-11-11）**：报 `illegal_parameter` |
| 24 | `rkttls.c:619`（v2） | 客户端收到 ServerHello 后只切换读方向的握手密钥，写方向到发送 Finished 时才切换 | 校验服务端 flight（证书等）失败时，告警以明文发出；服务端此时只收加密记录，报 `unexpected_message`，读不到失败原因 | **已修复（2026-11-11）**：收到 ServerHello 后发出唯一一条 CCS，并同时切换读写两个方向的握手密钥（与 Go `crypto/tls` 的 `establishHandshakeKeys` 相同）；负例断言服务端收到 48/45/42 |
| 25 | `rkttls_x509.c:153`（v2） | `x509_parse` 遇到不支持的签名算法（如 sha1WithRSAEncryption）就整张拒绝 | 自签名为 SHA-1 的根证书不能作信任锚：macOS 系统 160 张根中 31 张被跳过（含 DigiCert Global Root CA、GlobalSign Root CA），链到它们的站点校验失败 | **已修复（2026-11-11）**：解析不看签名算法，只在验证该证书自身签名时检查（`x509_verify_signature` 拒绝 `SIG_NONE`），SHA-1 签名仍不被接受；负例两项 |

另有一项行为缺陷：`rkttls_x509.c:251` 读取 CA 包时静默跳过无法解析的证书（例如 Ed25519 根），调用方无从得知信任库被截断。**已解决（2026-11-11）**：跳过的张数由 `rkttls_ctx_trust_skipped` 报告（INTERFACE-REQUIREMENTS R3）。

**推断**（未逐项验证，缺口是没有对照测试）：RFC 8446 中还有一批 MUST 项未覆盖，包括：未请求的扩展出现在 ServerHello/EncryptedExtensions 时应发 `unsupported_extension`；`key_share` 有 `supported_groups` 中没有的组；缺 `signature_algorithms` 时应发 `missing_extension`；告警码多处用了泛化值。Phase 1 用 tlsfuzzer/BoGo 系统性查出。

---

## 3. "生产级"的验收定义

每条都可判定：

| 维度 | 判据 |
|---|---|
| 协议正确性 | BoGo（BoringSSL `ssl/test/runner`）中适用于 TLS 1.3 的用例全部通过，或逐条列出跳过理由；tlsfuzzer 的 TLS 1.3 脚本全部通过 |
| 内存安全 | 每个解析入口有 libFuzzer 目标，ASan+UBSan 下每个目标连续运行 ≥ 24 小时无发现；单元/互操作测试在 ASan+UBSan 下通过 |
| 密钥卫生 | 所有秘密在释放前经 `rktcrypto_secure_clear`；秘密比较全部常量时间（dudect 复核） |
| 互操作 | 双向矩阵全绿：OpenSSL 3.x、BoringSSL、rustls、Go `crypto/tls`、NSS、GnuTLS、curl；浏览器（Chrome、Firefox）作为客户端访问 rkttls 服务端 |
| 证书校验 | x509-limbo（C2SP）用例通过率达到既定目标并公布；badssl.com 负例全部拒绝 |
| 平台 | macOS arm64、Linux arm64、Linux x86-64 在 CI 中构建并通过全部测试；干净环境无需 Racket 即可构建 |
| API/ABI | 头文件有版本宏；语义化版本；ABI 变化有记录 |
| 性能 | 握手/秒与批量吞吐在同机上不低于 OpenSSL（现有实测是低 CPU，需补握手/秒基准） |

---

## 4. 分阶段计划

工作量按"会话"估计（一次会话约等于 rkttls v1 或 v2 的开发量，约 600～900 行改动加测试）。均为**估计**，依据是 v1、v2 各用一次会话完成。

### Phase 0 — 独立化与工程基础（1 会话）

1. `git init`，首个分支即 `rkttls-prod`；确定许可证（决策 D4）。
2. rktcrypto 获取方式：以子模块或 subtree 引入 `racket/src/crypto`，新增独立 `Makefile` 构建 `librktcrypto.a`；源文件列表由脚本从 `build.zuo` 抽取，避免两处清单漂移。
3. 提交 `asm/` 生成物（Apple 与 GNU 两种语法的 `.S`），rktasm 只在 `make regen` 时调用；为三个汇编函数提供 C 回退，x86-64 用回退。
4. Linux 可移植性：`MSG_NOSIGNAL`、头文件差异、`_GNU_SOURCE`。
5. 测试自包含：证书生成脚本放进 `test/`；`make check` 运行 selftest + loopback + interop。
6. CI（平台待定，见 D4）：macOS arm64、Linux arm64、Linux x86-64。

**验收**：在一台没有 Racket 的 Linux x86-64 机器上，干净克隆后 `make check` 通过。

### Phase 1 — 缺陷修复与协议严格性（1～2 会话）

1. 修复 §2 全部 17 项。
2. 按 RFC 8446 MUST 清单逐条补检查与精确告警码；ClientHello/ServerHello/EE/Certificate 解析改为"先完整解析成结构体、再做语义校验"，避免散落在状态机里的边界判断。
3. DoS 上限：连续空记录数、连续 KeyUpdate 数、握手总字节数、握手消息数、证书链长度，全部可配置。
4. 负例测试器：在 loopback 中插入一个可改写字节的中间层，对每类畸形输入断言具体告警码。
5. 接入 tlsfuzzer 的 TLS 1.3 脚本（服务端方向）。

**验收**：负例测试器全过；tlsfuzzer TLS 1.3 脚本全过；§2 每项有对应回归测试。

### Phase 2 — 库级 API（2 会话）

1. **缓冲区引擎 API**：核心改为"输入密文字节 → 输出密文字节/明文"的无 I/O 状态机（与 BearSSL 引擎、rustls unbuffered API 同一形态）；现有 fd API 作为其上的便利层。这是 Racket FFI、io_uring、QUIC 共同的前提。**已完成（2026-11-11）**，见 INTERFACE-REQUIREMENTS R1。
2. **配置对象**：套件与组的启用和顺序、签名算法、票据开关、各类上限；构建完成后冻结，可跨线程共享。
3. **回调**：SNI（动态选证书）、ALPN 选择、证书校验（追加策略或替换）、keylog（SSLKEYLOGFILE 格式）、票据密钥提供者。
4. **错误模型**：数值错误码 + 发送/收到的告警码 + 文本；无全局状态。**已完成（2026-11-11）**，见 INTERFACE-REQUIREMENTS R5。
5. **查询**：对端证书链 DER、协商参数、TLS exporter（RFC 8446 §7.5）、`tls-exporter` 通道绑定（RFC 9266）。
6. **内存**：可插拔分配器；空闲连接释放读写缓冲（对应 OpenSSL `SSL_MODE_RELEASE_BUFFERS`）；去掉 16 KB 栈帧；写路径原地封装、读路径直接解密到用户缓冲。
7. **线程契约**写进头文件：ctx 冻结后只读共享，conn 单线程。
8. 头文件版本宏、符号可见性控制。

**验收**：`corotine-design/src/tlsx.c` 改用引擎 API 后代理矩阵结果不退化；用 Racket FFI 写一个最小绑定，通过缓冲区驱动完成一次握手。

### Phase 3 — 证书与 PKI（2 会话）

1. 回溯式链构建：多候选颁发者、交叉签名、AKI/SKI 匹配、深度上限。
2. RFC 5280 检查：keyUsage、EKU（serverAuth/clientAuth）、basicConstraints 与 pathLen、名称约束、未知 critical 扩展拒绝、全链有效期、签名算法策略（拒绝 SHA-1/MD5，RSA < 2048 位）。逻辑以 `rktcrypto-verify.rkt` 为参照移植，并对同一证书集做两边差分。**大部分已完成（2026-11-11）**，范围与未做项见 INTERFACE-REQUIREMENTS R6；中间证书有效期由路径搜索检查；差分未做。
3. 算法：Ed25519 证书与签名方案 0x0807（rktcrypto 已有 `rktcrypto_ed25519_*`）、rsaPSS 公钥。
4. 主机名按 RFC 9525：IPv6 SAN、通配符限制；不做 CN 回退（RFC 9525 要求客户端不再匹配 CN-ID）。
5. 信任源：PEM 文件、PEM 目录、macOS 钥匙串导出（与 Racket 侧相同做法）、Linux 常见路径；加载报告跳过的证书及原因。
6. **OCSP stapling**：服务端附带调用方提供的 OCSP 响应（`status_request`）；客户端校验 stapled 响应，吊销策略 soft-fail/hard-fail 可选。逻辑参照 `rktcrypto-ocsp.rkt`。

**验收**：x509-limbo 通过率达标并公布未通过项；badssl.com 的 expired、wrong.host、self-signed、untrusted-root、revoked（经 stapling）全部拒绝；与 `rktcrypto-verify.rkt` 差分无分歧。

### Phase 4 — 功能补全（2～3 会话，取决于 D2、D3）

1. **mTLS**：服务端发 CertificateRequest、校验客户端链与 CertificateVerify；客户端按 `certificate_authorities` 与签名算法选证书并签名。可选 post-handshake auth。
2. **票据密钥管理**：多密钥轮换、外部密钥提供者（跨进程/跨机器共享）、票据绑定 SNI 与 ALPN、每连接签发数量可配。
3. **TLS 1.2**（D2 决定是否做）：仅 ECDHE + AEAD 套件，强制 extended_master_secret（RFC 7627），拒绝重协商，双向降级哨兵。参照 `rktcrypto-tls12.rkt`（1233 行）。
4. **0-RTT**（D3 决定是否做）：只在有防重放（单次使用票据存储）且调用方显式开启时启用。
5. 可选：证书压缩（RFC 8879）、GREASE（RFC 8701）、外部 PSK、ECH（draft-ietf-tls-esni，依赖 HPKE RFC 9180）。不做 `max_fragment_length`（RFC 8449 已用 record_size_limit 取代）。

**验收**：每项与 OpenSSL 双向互操作；mTLS 用 `racket/src/crypto/tests/mtls-vectors` 的证书。

### Phase 5 — 验证体系（2 会话起步，之后持续）

1. libFuzzer 目标：ClientHello 解析、ServerHello 解析、Certificate/X.509 解析、记录层解密、确定性随机数下的完整握手。种子语料来自互操作抓包。
2. BoGo shim：实现 BoringSSL `ssl/test/runner` 所需的 shim 程序（rustls 和 Go `crypto/tls` 都用这套测试）。
3. RFC 8448 全流程逐字节测试：加入随机数注入钩子，复现 "Simple 1-RTT"、"Resumed"、"HelloRetryRequest" 三条 trace。
4. 互操作矩阵脚本化（§3 列出的对端）。
5. dudect 复核：Finished 比对、binder 比对、记录解密失败路径。
6. 泄漏检查（macOS `leaks`、Linux valgrind）与覆盖率报告。

**验收**：§3 的协议正确性、内存安全、互操作三条判据满足。

### Phase 6 — 性能与资源（1 会话）

1. 握手/秒基准（rkttls vs OpenSSL，x25519 与 X25519MLKEM768 各一组，完整握手与恢复握手各一组）。
2. 批量吞吐：写合并与 `writev`、原地加解密。
3. 每空闲连接内存：目标值写入文档并测量（`corotine-design` 慢上游 1000 连接格当前 RSS 192 MB）。
4. 结果并入 `corotine-design` 矩阵。

### Phase 7 — 发布

API 参考文档、支持的 RFC 清单及偏离项、安全策略与漏洞报告流程、CHANGELOG、首个带版本号的发布。外部安全审计不在本路线图可控范围内，记为**未知**。

---

## 5. 决策项

| # | 问题 | 选项 | 建议 |
|---|---|---|---|
| D1 | rkttls 与 Racket 侧 TLS 的关系 | (a) 两套并存，rkttls 服务 C 程序；(b) Phase 2 之后让 Racket `openssl` 改用 rkttls 引擎 API，删除 Racket 状态机；(c) rkttls 只作研究用 | 先 (a)，并把两者互作差分测试对象；Phase 5 完成后用 `tls-acceptance.rkt` + `integration.rkt` 评估 (b) |
| D2 | 是否实现 TLS 1.2 | 做 / 不做（与 picotls 一样只做 1.3） | 取决于目标客户端。LLM 反代的典型客户端（Python、Node、Go 的 HTTP 库）都支持 1.3，**推断**只做 1.3 可行；若目标是通用库对等，则需要 |
| D3 | 是否实现 0-RTT | 做（带防重放）/ 不做 | 不做；收益只有首字节延迟，代价是重放语义交给应用 |
| D4 | 许可证、托管位置、CI 平台 | — | 由你决定；Phase 0 依赖它 |
| D5 | 平台范围 | 加不加 Windows | 先不加；Phase 0 的三个平台覆盖服务端主流部署 |

---

## 6. 顺序与工作量

| 阶段 | 会话数（估计） | 前置 | 可并行 |
|---|---|---|---|
| 0 独立化 | 1 | D4 | — |
| 1 严格性 | 1～2 | 0 | 与 2 部分并行 |
| 2 库级 API | 2 | 0 | — |
| 3 PKI | 2 | 1 | 与 4、5 并行 |
| 4 功能补全 | 2～3 | 2 | 与 3、5 并行 |
| 5 验证体系 | 2 起步 | 1、2 | 持续 |
| 6 性能 | 1 | 2 | — |
| 7 发布 | 1 | 全部 | — |

合计 12～14 会话到达"生产候选"（不含外部审计）。最先产生安全收益的是 Phase 1 中 §2 的第 1～6 项，约半次会话。
