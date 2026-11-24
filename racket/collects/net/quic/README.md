# net/quic：QUIC 传输层（RFC 9000 / 9001 / 9002）

2026-11-13 起草。HTTP/3 计划的阶段 1：QUIC 传输层加 Racket 侧绑定；阶段 2 QPACK，阶段 3 HTTP/3。TLS 用 rkttls 的 QUIC 模式（`racket/src/rkttls/INTERFACE-REQUIREMENTS.md` R10），包保护用 rktcrypto（R11）。分支 `feat/rkttls-quic`，功能完整之后再合入 v9.3-dev（用户 2026-11-13）。

## 0. 范围（用户 2026-11-13 定：核心加 0-RTT、ECN、迁移）

做：

| 方面 | 内容 | 依据 |
|---|---|---|
| 角色 | 客户端与服务端 | |
| 握手 | Initial / Handshake / 1-RTT 三个包号空间，CRYPTO 帧，经 rkttls QUIC 模式；HANDSHAKE_DONE；丢弃 Initial / Handshake 密钥的时机 | RFC 9001 §4 |
| 0-RTT | 客户端用票据发 0-RTT 包；服务端接受或拒绝；客户端保存服务端的 transport parameters 以检查 0-RTT 兼容；被拒时把 0-RTT 数据改在 1-RTT 重发；服务端的重放限制（票据单次使用） | RFC 9001 §4.6、RFC 9000 §7.4.1、RFC 8446 §8 |
| 包 | 长包头 / 短包头、包号编码与解码、合并包（coalescing）、填充到 1200 字节 | RFC 9000 §12、§17、附录 A |
| 版本 | v1；客户端处理版本协商包，服务端对未知版本发版本协商包 | RFC 9000 §6 |
| 地址验证 | 服务端三倍放大限制；Retry（服务端可发，客户端处理，含完整性标签）；NEW_TOKEN 令牌签发与校验 | RFC 9000 §8、RFC 9001 §5.8 |
| 连接 ID | 多个 CID、NEW_CONNECTION_ID / RETIRE_CONNECTION_ID、active_connection_id_limit、无状态重置（发送与识别） | RFC 9000 §5.1、§10.3 |
| 路径与迁移 | PATH_CHALLENGE / PATH_RESPONSE；服务端处理 NAT 重绑定；客户端主动迁移（换本地端口），迁移后重置拥塞状态与 RTT；客户端使用 preferred_address | RFC 9000 §8.2、§9 |
| 流 | 双向、单向，客户端与服务端发起；发送与接收状态机；STREAM / RESET_STREAM / STOP_SENDING；乱序重组 | RFC 9000 §2、§3 |
| 流控 | 流级与连接级（MAX_DATA、MAX_STREAM_DATA、MAX_STREAMS、*_BLOCKED） | RFC 9000 §4 |
| 确认 | ACK 帧（区间、ack delay、ECN 计数）、max_ack_delay、立即确认的条件 | RFC 9000 §13.2 |
| 恢复 | RTT 估计、按包号与按时间判丢、PTO、持续拥塞、NewReno、发送节奏（pacing） | RFC 9002 |
| ECN | 发 ECT(0)、读收到包的 ECN 标记、ACK_ECN 计数、ECN 验证（失败则停用）、拥塞控制对 CE 的反应 | RFC 9000 §13.4、RFC 9002 §7.1 |
| 包大小 | IPv4 设不分片（DF）；从 1200 起，用 PLPMTUD 探测更大的包（失败退回） | RFC 9000 §14 |
| 密钥更新 | 1-RTT 的密钥更新（发起与响应，Key Phase 位），AEAD 使用次数上限 | RFC 9001 §6 |
| 关闭 | 空闲超时、CONNECTION_CLOSE（传输层与应用层）、closing 与 draining 状态 | RFC 9000 §10 |
| transport parameters | 全部 RFC 9000 §18.2 的参数，含 preferred_address（客户端使用；服务端可配置后发送） | RFC 9000 §18 |

不做：QUIC v2（RFC 9369）、DATAGRAM 扩展（RFC 9221）、多路径、GSO/GRO 等内核批量收发。

## 1. 结构（三层，用户的标准化三层设计）

库只有两层；拼装在应用里：

| 层 | 是什么 | 本库里 |
|---|---|---|
| util（计算层） | 纯数据与函数：不碰文件、进程、网络、线程、时钟、随机数、FFI、日志，没有模块级可变状态，不读环境变量；可以有函数内的局部可变（每个连接自己的可变状态结构由函数创建、经参数传递） | 编解码、包保护的计算、恢复与拥塞控制、流与流控、连接引擎 |
| component（组件层） | 有状态、有生命周期、碰外界：FFI、UDP 收发、线程、计时、时钟、随机数 | rktcrypto 与 rkttls 的包装、UDP 套接字、端点（线程与计时器、端口适配） |
| driver（驱动层） | 拼装组件、驱动生命周期；只在应用里 | 本库没有；应用（如 ai-video-generate）与测试自己拼装 |

接口：调用方需要的一组操作，在 util 里声明成过程组成的结构；组件导出构造函数，返回这个结构；用的一方把它当显式参数接收。没有全局注册表。组件之间不互相 require，只经接口值；util 不 require 组件。配置是显式的结构，缺省值是常量。

```racket
;; crypto/util/interface.rkt
(struct quic-crypto (hkdf-extract expand-label aead-seal aead-open hp-mask random-bytes))
;; crypto/component/rktcrypto.rkt
(make-rktcrypto-quic-crypto)                  ; -> quic-crypto，内部经 FFI 调 rktcrypto
;; 应用（驱动）
(define ep (make-quic-endpoint config #:crypto (make-rktcrypto-quic-crypto)
                                      #:tls (make-rkttls-quic-tls tls-context)
                                      #:udp (make-ffi-quic-udp)))
```

模块：

| 模块 | util | component |
|---|---|---|
| `wire` | 变长整数、包头与包号、帧、transport parameters 的编解码 | — |
| `crypto` | 接口 `quic-crypto`；Initial 密钥、按 secret 求包密钥、密钥更新、包保护与去保护、Retry 完整性、令牌加解密的计算 | `rktcrypto`：FFI（rktcrypto 的 HKDF、AEAD、`rktcrypto_quic_hp_mask`、随机数） |
| `tls` | 接口 `quic-tls`（rkttls 事件队列的操作） | `rkttls`：FFI（`rkttls_new_quic` 等，绑定加在 `openssl/private/rkttls-ffi.rkt`） |
| `recovery` | RTT、判丢、PTO、NewReno、ECN 反应、pacing；时间是参数 | — |
| `stream` | 流状态机、重组缓冲、发送缓冲、流控 | — |
| `conn` | 连接引擎（不做 I/O）：收一个 UDP 数据报、取下一个要发的数据报、下一次超时时刻、超时处理、流操作、关闭；时间与随机字节经参数与接口进来 | — |
| `udp` | 接口 `quic-udp`（发送带 ECN 标记、接收带 ECN 标记与对端地址、本地地址、关闭） | `ffi`：FFI 套接字（`socket`、`sendmsg`/`recvmsg` 带控制消息、DF 与 ECN 选项、`getaddrinfo`），等待用 `unsafe-fd->evt`。`racket/udp` 设置不了 DF 与 TOS |
| `endpoint` | 配置结构、API 的数据类型 | 端点：线程、计时器、时钟；客户端连接、服务端监听与接受；按 CID 分派；流的 Racket 端口适配 |

机器检查：`structure-test`（测试目录）检查目录只含 `util/`、`component/`、`README.md`；util 纯（按完全展开后的代码看引用的绑定）；util 不 require 组件；组件之间不 require；库内没有驱动；util 与组件不读环境变量。

### 应用接口（Q6，`endpoint/component/endpoint.rkt`）

```racket
(define ep (make-quic-endpoint #:udp (make-ffi-quic-udp) #:crypto (make-rktcrypto-quic-crypto)
                               #:tls (make-rkttls-quic-tls (rkttls-client-context #:alpn '("h3")))))
(define qc (quic-connect ep "example.com" 443))          ; 等握手完成
(define-values (in out) (quic-connection-open-stream qc))  ; 流就是 Racket 端口；关闭 out 即发 FIN
;; 服务端：(make-quic-endpoint ... #:server? #t #:port 4433)，(quic-accept ep)，(quic-connection-accept-stream qc)
```

另有 `quic-connection-close`、`quic-connection-wait`、`quic-connection-migrate`（客户端换本地端口）、`quic-endpoint-close`、`quic-endpoint-abandon`（不发 CONNECTION_CLOSE 直接停，测试无状态重置用）。

## 2. 先决条件（C）

1. rkttls QUIC 模式的 0-RTT（R10 当时定为不做）：票据里的 early_data 扩展（QUIC 下 max_early_data_size 为 0xffffffff）；客户端用票据时发 early_data 扩展、交出 client_early_traffic_secret（级别 1）；服务端接受时在 EncryptedExtensions 回 early_data、交出读 0-RTT 的 secret；拒绝的结果交给调用方；不用 EndOfEarlyData（QUIC）。0-RTT 的 transport parameters 兼容检查归 QUIC 层。验收：quictest 与 quicinterop（OpenSSL 的 `SSL_set_quic_tls_early_data_enabled`）。
2. Racket 侧的 FFI 绑定：rkttls 的 QUIC 接口（事件结构用 `define-cstruct`）。

状态（2026-11-13）：1、2 都已完成，见 `racket/src/rkttls/INTERFACE-REQUIREMENTS.md` R10 末尾。

## 3. 测试

- util 的单元测试：RFC 9000 附录 A（变长整数、包号）、RFC 9001 附录 A（经 `crypto` util 走一遍）、帧与 transport parameters 往返、恢复与流控的场景（时间是参数，结果确定）。
- 引擎对引擎（不经网络）：客户端与服务端的连接引擎互发数据报，中间可控地丢包、乱序、重复、延迟（固定种子）：数据完整、握手与关闭、密钥更新、Retry、版本协商、无状态重置、迁移、0-RTT（接受与拒绝）、ECN（含路径把标记清掉时停用）。
- 端点经本机回环 UDP。
- 互通（用户定）：OpenSSL 3.6 的 QUIC（`openssl s_client -quic` 对本库服务端；本库客户端对一个用 OpenSSL 服务端 API 写的小程序）；公网 h3 服务器（cloudflare-quic.com、quic.nginx.org、www.google.com）：完成握手、读到服务端 HTTP/3 控制流上的 SETTINGS（不需要 HTTP/3 实现）。
- `structure-test`。

## 4. 阶段

| 阶段 | 内容 | 验收 |
|---|---|---|
| Q0 | 先决条件 1、2 | C 测试；FFI 绑定在 Racket 里走一次握手 |
| Q1 | `wire` | 附录 A 向量、往返（2026-11-13 完成：`pkgs/net-test/tests/net/quic/wire-test.rkt` 15 项） |
| Q2 | `crypto`、`tls` 的接口与组件；包保护 util | RFC 9001 附录 A 经 util（2026-11-13 完成：`crypto-test.rkt` 12 项、`tls-test.rkt` 5 项；9 个注入错误全部测出） |
| Q3 | `recovery` | 场景测试（2026-11-13 完成：`recovery-test.rkt` 14 项；17 个注入错误全部测出） |
| Q4 | `stream` | 场景与随机测试（2026-11-13 完成：`stream-test.rkt` 9 项；20 个注入错误全部测出） |
| Q5 | `conn`：先握手、流、关闭，再密钥更新、CID、Retry、版本协商、无状态重置、路径验证与迁移、0-RTT、ECN、PLPMTUD | 引擎对引擎测试（Q5a 握手、流、关闭 2026-11-13 完成：`conn-test.rkt` 12 项，10 个注入错误全部测出；Q5b 密钥更新、CID、Retry、版本协商、无状态重置、NEW_TOKEN 完成：再加 11 项；Q5c 路径验证与迁移、preferred_address、0-RTT、ECN、PLPMTUD、先到的包暂存 2026-11-14 完成：共 40 项，Q5b/Q5c 注入错误除一处外全部测出，见各提交说明） |
| Q6 | `udp`、`endpoint`、端口 API | 回环测试（2026-11-14 完成：`udp-test.rkt` 6 项、`endpoint-test.rkt` 9 项，C 侧 `make udptest` 40 项） |
| Q7 | 互通 | OpenSSL QUIC、公网服务器（2026-11-14：`interop/openssl.rkt` 8/8 通过，含 s_client 对本服务端、Retry、本客户端对 OpenSSL 服务端 API 的回显与密钥更新；`interop/public.rkt` 在本机受代理 fake-IP 影响 UDP 443 不通，OpenSSL 客户端同样不通，待在 lan-11 上跑） |
| Q8 | `structure-test`、文档、Linux（lan-11）验证 | 全部测试；之后合入（2026-11-14：`structure-test.rkt` 5 项，3 种注入的违规均测出） |

规模（推断，按行数）：Q0 C 约 400、Racket 约 150；Q1 约 800；Q2 约 400；Q3 约 600；Q4 约 700；Q5 约 2500；Q6 约 900；Q7 约 700（含 C 小服务端）；测试约 3000。

## 5. 对端可驱动的状态与发送量的上限（2026-11-24，复审 v6 的 Q-1 至 Q-5；同日第二轮 R9-1 至 R9-4）

三倍上限的记账规则：非当前路径的地址，只有解密成功且非重复的包所在的数据报才计入已收；当前路径的地址，路由到本连接的每个数据报都计入已收（RFC 9000 §8.1）；路由不到任何连接的数据报不计入任何连接。

| 项 | 上限 | 位置 |
|---|---|---|
| 向未验证地址发送的字节 | 不超过从该地址收到字节的三倍；PATH_RESPONSE、PATH_CHALLENGE、普通包、closing 状态重发的 CONNECTION_CLOSE 都从同一额度扣；额度不够 1200 时 PATH 帧不填充，不够一个不填充的包时不发；PMTU 探测只在当前路径已验证且没有进行中的验证时发 | `conn.rkt`：`path-credit`（当前路径以外的地址，至多 `PATH-LIMIT`=8 项）、`bytes-received`/`bytes-sent`（当前路径）、`path-datagram!`、`pmtu-probe-size` |
| `path-out`、`path-challenges` | 各至多 8 项；每个地址至多一个待发 PATH_RESPONSE 和一个待发 PATH_CHALLENGE（新的替换未发的） | `queue-path-frame!`、`start-validation!` |
| 重组缓冲 | 按序数据进队列，乱序数据进按偏移排序的 AVL 树；插入代价为乱序块数的对数；块数不另设上限（流控限制字节数，每块至少一字节） | `stream/util/recv-buffer.rkt` |
| `app-pending` | 入队 O(1)；待确认的 RETIRE_CONNECTION_ID 至多 4×`active_connection_id_limit`（去重，超过以 CONNECTION_ID_LIMIT_ERROR 关闭）；对端退役尚未发出的连接 ID 是 PROTOCOL_VIOLATION（RFC 9000 §19.16），所以待发的 NEW_CONNECTION_ID 不超过在用的连接 ID 数 | `queue-retire!`、`on-retire-cid!` |
| 重复包 | 查重用的区间表保留 4×`max-ack-ranges` 个区间，截掉的部分记为 `dup-floor`，包号低于它的包按重复丢弃；ACK 帧取最新的 `max-ack-ranges` 个 | `process-packet!`、`record-received!`、`make-ack-frame` |
| 握手未完成的服务端连接 | 达到 `#:max-handshakes`（默认 256）后首个 Initial 一律要求 Retry；总数不超过两倍：达到两倍后，带有效令牌的 Initial 顶替一条已有的握手中连接（先顶替最早的、尚未证明地址归属的；都已证明时顶替握手中连接数最多的那个地址里最早的一条），被顶替的连接不发任何包直接清除；`#:handshake-timeout`（默认 10 秒）后不发任何包直接清除 | `endpoint.rkt`：`accept-initial!`、`make-room!`、`step!` |
| 同一来源地址的握手中连接 | 至多 `#:max-handshakes-per-address`（默认 `max-handshakes` 的四分之一，即 64）；地址按 IPv4 地址或 IPv6 前 64 位计，不含端口。达到后该地址不带有效令牌的 Initial 要求 Retry；带有效令牌的只顶替同一地址里最早的、尚未证明地址归属的连接，没有这样的连接则丢弃 | `endpoint.rkt`：`address-key`、`handshaking-from`、`make-room!` |
| Retry 令牌 | 单次使用（RFC 9000 §8.1.4）：已用令牌在其 10 秒寿命内记住，至多 4×`max-handshakes` 个；超过时忘掉签发最早的四分之一，并从此拒绝签发时间不晚于它们的全部 Retry 令牌。已用过的令牌再次出现时丢弃该 Initial。NEW_TOKEN 令牌可多次使用，受上一行的每地址上限约束 | `endpoint.rkt`：`retry-token-used?`、`remember-retry-token!`；`stateless.rkt`：`check-token*` |
| 没有路由的短包头数据报 | 只交给对端地址等于其来源地址的连接（按对端地址的索引 `by-peer` 查，不遍历全部连接）做无状态重置令牌比对（`conn-stateless-reset!`），不计入任何连接的 `bytes-received`，不触发 closing 状态重发 CONNECTION_CLOSE；没有连接认出它时服务端照常回无状态重置（比输入短） | `endpoint.rkt`：`dispatch!`、`update-peer!`；`conn.rkt`：`conn-stateless-reset!` |
| 本端发起的连接 ID 轮换 | `conn-retire-all-cids!` 在对端尚未退役上一次 Retire Prior To 之前的全部连接 ID 时不推进，返回 #f（§5.1.2）；本端 `local-cids` 因此不超过 2×`LOCAL-CID-CAP` | `conn.rkt`：`conn-retire-all-cids!` |
