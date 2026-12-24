# rkttls — 基于 rktcrypto 的 TLS 1.3 连接层

> **位置**：自 2026-11-08 起位于 racket 树 `racket/src/rkttls`（与 `crypto`、`rktasm` 平级），开发分支 `feat/rkttls`。
> 并入前的独立版本原样归档在分支 `backup/rkttls-v2-2026-11-08`。自 2026-11-11 起**在 Racket 构建图中**（`build.zuo`）：
> `librkttls.a` 与 `librktcrypto.a` 一起静态链接进 Racket（非 Windows），`(ffi-lib #f)` 可解析 `rkttls_*`；
> Racket 侧端口接口为 `openssl/rkttls`（`collects/openssl/rkttls.rkt`）。本目录的 Makefile 仍可单独构建与测试，
> 链接本树 Racket 构建产出的 `librktcrypto.a`；只有 `make asmcheck` 需要 rktasm。

把 Racket 分支里 `racket/src/crypto`（rktcrypto，C99 + rktasm 生成的 AArch64 内核）已有的 TLS 1.3 **原语**
——密钥调度、流量密钥、Finished、AEAD 记录封/解、X25519、P-256/384/521、ECDSA/RSA-PSS、SHA-2——
补齐为一个可直接给非阻塞事件循环使用的 **TLS 1.3 连接对象**。rktcrypto 树里缺的那部分（握手状态机、握手消息编解码、
证书链与主机名校验、私钥解析、告警、KeyUpdate）此前只存在于 Racket 侧（`collects/openssl/private/rktcrypto-tls13.rkt`），
本库用 C 重新实现，供 `corotine-design` 的反代在运行时与 OpenSSL 对比。

## 文件

| 路径 | 内容 |
|---|---|
| `include/rkttls.h` | 公开 API（见下） |
| `src/rkttls.c` | 记录层、客户端/服务端握手状态机（HRR、PSK 票据恢复、X25519MLKEM768）、NewSessionTicket/KeyUpdate、SNI 证书选择、ALPN、record_size_limit、非阻塞读写缓冲 |
| `src/rkttls_x509.c/.h` | DER 遍历、X.509 解析（SPKI、SAN、basicConstraints、有效期）、链验证、主机名匹配、PEM 读取、SEC1/PKCS#8/PKCS#1 私钥 |
| `asm/rkttls_rec.asm` | rktasm：常量时间比较、内层明文去填充、记录头解析 |
| `test/selftest.c` | rktcrypto KAT + X.509/密钥单元检查 |
| `test/loopback.c` | 本库客户端 ↔ 本库服务端，非阻塞 poll 驱动，4 MiB 回显 + close_notify |
| `test/tlscat.c` / `test/tlsserve.c` | 最小 HTTPS 客户端/服务端 |
| `test/interop.sh` | 与 OpenSSL 3.6 `s_server`/`s_client`、macOS curl（LibreSSL 3.3）的互操作，以及三类负向校验 |

## API

```c
rkttls_ctx *rkttls_ctx_new_server(cert_chain_pem, key_pem, alpn);
rkttls_ctx *rkttls_ctx_new_client(ca_bundle_pem, verify_peer, alpn);
rkttls *rkttls_new(ctx, fd, server_name);          // fd 必须是非阻塞 socket
int  rkttls_handshake(t);                           // RKTTLS_OK | WANT_READ | WANT_WRITE | ERROR
long rkttls_read(t, buf, n);                        // >0 | CLOSED(0) | WANT_* | ERROR
long rkttls_write(t, buf, n);                       // >0 已接受字节数（先缓冲再尽量发出）| WANT_WRITE | ERROR
int  rkttls_shutdown(t);  void rkttls_free(t);

// 引擎模式：库内不做 I/O，密文由调用方搬运（WANT_READ 只在输出为空时返回；每次调用后取空输出）
rkttls *rkttls_new_engine(ctx, server_name);
long rkttls_input(t, buf, n);                       // 已接收字节数，最多缓存两条记录
void rkttls_input_eof(t);
long rkttls_output(t, buf, n);  size_t rkttls_output_pending(t);

// rkttls_read 结束：RKTTLS_CLOSED = 收到 close_notify；RKTTLS_EOF = 传输层结束但没有 close_notify（可能被截断）
// 出错后：rkttls_error_code(t)（RKTTLS_E_IO / PEER_ALERT / PROTOCOL / HANDSHAKE / ALPN / CERT_* / STATE / RANDOM / NOMEM / INTERNAL），
//         rkttls_alert_sent(t)、rkttls_alert_received(t)
// 握手完成前 rkttls_write 返回 RKTTLS_E_STATE，不发出任何应用数据（契约 C1）
// 信任锚可从内存加入（在第一次 rkttls_new 之前）：rkttls_ctx_add_trust_der / rkttls_ctx_add_trust_pem，
//   rkttls_ctx_trust_count / rkttls_ctx_trust_skipped；rkttls_ctx_new_client(NULL, 1, alpn) 合法
```
返回码与 `corotine-design/src/tlsx.h` 的 `TLSX_*` 取值相同，可直接互换。

## 支持范围（已验证，`test/interop.sh`）

- TLS 1.3 only；套件 `TLS_AES_128_GCM_SHA256`、`TLS_AES_256_GCM_SHA384`、`TLS_CHACHA20_POLY1305_SHA256`。
- 密钥交换：x25519、secp256r1、**X25519MLKEM768**（后量子混合，ML-KEM-768 来自 rktcrypto）。客户端默认发 x25519 + P-256 两份 key_share，
  在 supported_groups 里同时声明 X25519MLKEM768；OpenSSL 3.6 默认服务端会据此发 HelloRetryRequest 要求混合组，客户端在 CH2 中补发（约 1.2 KB）。
  `rkttls_ctx_set_pq_eager(ctx, 1)` 可在首个 ClientHello 就带上混合份额，免去一次往返。服务端收到混合份额时优先选它。
- **HelloRetryRequest**：服务端（客户端只给了我们不支持的 key_share 但 supported_groups 有交集时）与客户端（含 cookie 回显、transcript 的 message_hash 替换）。
  服务端要求第二个 ClientHello 除 key_share、pre_shared_key、padding、encrypted_client_hello 之外与第一个相同，且不带 early_data（RFC 8446 §4.1.2），否则 illegal_parameter。
- **会话恢复（PSK, psk_dhe_ke）**：服务端在握手完成后签发一张无状态票据（进程内随机密钥 AES-128-GCM 封装 PSK + 创建时间 + age_add，有效期 7200 s）；
  客户端按 SNI 缓存票据（64 条，互斥锁保护，可跨 worker 线程共享 ctx），下次连接自动 offer 并计算 binder；恢复握手跳过 Certificate/CertificateVerify。
  TLS over TCP 不做 0-RTT；QUIC 模式支持（见 `include/rkttls.h`）。
- **上限**：单条握手消息的长度（`rkttls_ctx_set_handshake_limit`）、QUIC 0-RTT 防重放表的条数与时间窗口（`rkttls_ctx_set_early_data_replay`），默认值见 `include/rkttls.h`。
- 服务端证书：EC P-256/384/521（ECDSA）或 RSA（RSA-PSS SHA-256）；链可多级；私钥 SEC1 / PKCS#8 / PKCS#1；**SNI 选证书**（`rkttls_ctx_add_cert`，按 SAN 匹配，默认取第一张）。
- 客户端校验：链到信任库（subject/issuer 字节匹配 + 签名验证，深度 ≤ 8）、有效期、SAN dNSName（含单级通配）/iPAddress。
- **ALPN**：逗号分隔的协议列表，服务端按自己的偏好顺序选择（RFC 7301）；客户端校验服务端选择的协议确实在自己的列表里。
- **record_size_limit**（RFC 8449）：双方互相声明 16385；收到对端更小的限制时按其分片。
- 记录层：16 KiB 分片、跨记录握手消息重组、CCS 忽略、close_notify、对端 KeyUpdate（含 update_requested 回应），**写方向每 2^24 条记录主动 KeyUpdate**。
- 互操作：双向对 OpenSSL 3.6（全部套件/组、HRR 两个方向、票据恢复两个方向、ML-KEM 两个方向、SNI、ALPN 偏好）、curl/LibreSSL 作为客户端。

## 未实现

下列取舍最初按"协程研究的服务端负载"写成；对**生产级库**目标，状态与计划见 [`ROADMAP.md`](./ROADMAP.md)：

| 项 | 计划 |
|---|---|
| TLS 1.2 | 待决策（ROADMAP D2）；目标客户端全部支持 1.3 时可不做 |
| 客户端证书（mTLS） | Phase 4。库级对等需要；当前客户端收到 CertificateRequest 时回空 Certificate |
| 0-RTT | 建议不做（D3） |
| OCSP | Phase 3。**更正**：stapling（`status_request`）是服务端职责，此前"与服务端角色无关"的说法不成立；客户端吊销校验同在 Phase 3 |
| keyUsage/EKU/pathLen/名称约束、回溯式链构建 | Phase 3 |
| subject CN 回退 | 不做（RFC 9525 要求不再匹配 CN-ID） |
| 票据密钥轮换、跨进程票据、票据绑定 SNI | Phase 4（绑定 SNI 属于缺陷修复，见 ROADMAP §2 #16） |
| ECH、证书压缩、GREASE、外部 PSK | Phase 4 可选项 |
| max_fragment_length | 不做（RFC 8449 已由 record_size_limit 取代） |

ROADMAP §2 列出的 23 项缺陷中，除 #17（`send_record`/`recv_record` 的 16 KB 栈帧）外均已于 2026-11-11 修复，各项都有回归测试。证书校验已有 keyUsage/EKU/pathLen/名称约束/critical 扩展/RSA 密钥长度检查（INTERFACE-REQUIREMENTS R6），但尚未经过 fuzz、x509-limbo、BoGo 等系统验证（ROADMAP Phase 5），也没有吊销检查（OCSP），用于公网流量前应先补这些。

## 构建与测试

```sh
make            # 默认链接 ../build/cs/c/rktcrypto/librktcrypto.a（本树 Racket 构建的产物）
                # 未构建 Racket 时可指定其他同版本构建：make RKTC_LIB=/path/to/librktcrypto.a
make test       # selftest + loopback，证书取自 test/certs
make interop    # 需要 OpenSSL 3（默认 /opt/homebrew/opt/openssl@3，可用 OPENSSL= 覆盖）与系统 curl
make faulttest  # ASan/UBSan 构建，逐次让第 N 次内存分配 / 取随机数失败，要求每次失败都被上报（test/faultinject.c）
make negtest    # ASan/UBSan 构建，假对端构造畸形握手消息，逐项断言错误与告警码（test/negative.c）
make tsantest   # ThreadSanitizer 构建，8 线程共享 ctx 并发握手与收发（test/threads.c）
make sigpipetest # 对端关闭后写入必须返回错误而不是被 SIGPIPE 杀死（test/sigpipe.c）
make engtest    # 引擎模式，两端经内存传输，握手阶段逐字节投递，并检查 WANT_READ/WANT_WRITE 约定（test/engine.c）
make racketsmoke # 联网：Racket 经 FFI 加载 librkttls.dylib 驱动引擎模式访问 openrouter.ai（test/racket-engine.rkt）
make rectest    # 记录层汇编内核与 C 版本逐项比对（test/rec.c）
make porttest   # 只用 C 内核（非 AArch64/Apple 目标的构建方式）的库跑 loopback
make asmcheck   # src/rkttls_rec_asm.S 与 rktasm 生成结果一致（需要 PATH 上的 racket）
make inc / inccheck # 由 include/rkttls.h 生成 / 检查 rkttls.inc（boot.c 注册的 FFI 入口）
make racketports     # 本树 racket 运行 test/racket-ports.rkt：openssl/rkttls 端口适配层
make racketports-net # 同上，另加 badssl.com 拒绝与经 net/http-client 的公网 GET
# Linux（gcc）：默认 CC=cc、-std=gnu11 即可。若没装 libasan/libubsan/libtsan，用
#   make NEGFLAGS=-DRKTTLS_TESTING FIFLAGS=-DRKTTLS_FAULT_INJECTION TSANFLAGS= negtest faulttest engtest tsantest
# 关掉 sanitizer 跑功能部分；rectest 在没有汇编内核的目标上报告跳过；asmcheck 只适用于 AArch64/Apple。
# mkpki.sh 需要 OpenSSL 3.4 以上（x509 -not_before/-not_after）。
```

## 实现中确认的事实

- `rktcrypto_tls13_record_seal/open` 已包含 5 字节记录头与 AAD 处理；调用方只负责 TLSInnerPlaintext 的尾部类型字节与填充。
- `rktcrypto_tls13_selftest()` 返回 0 表示通过（与库内其它 `int` 布尔约定相反，以源码注释为准）。
- `rktcrypto_mlkem768_*` 与 OpenSSL 3.6 的 X25519MLKEM768 共享密钥逐字节一致（混合份额次序：ML-KEM 在前，X25519 在后；两半各自独立的 x25519 私钥，不能复用单独 x25519 份额的私钥——首版曾因此在"同时提供两种份额"时握手失败）。
- 一次握手（x25519 + ECDSA P-256，本机回环）0.9 ms；4 MiB 应用数据双向往返 8 ms（AES-128-GCM，ARMv8 AES/PMULL 路径）。
