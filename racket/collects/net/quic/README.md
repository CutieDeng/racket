# net/quic：QUIC 传输层（RFC 9000 / 9001 / 9002）

2026-11-13 起草。HTTP/3 计划的阶段 1：QUIC 传输层加 Racket 侧绑定；阶段 2 QPACK，阶段 3 HTTP/3。TLS 用 rkttls 的 QUIC 模式（`racket/src/rkttls/INTERFACE-REQUIREMENTS.md` R10），包保护用 rktcrypto（R11）。分支 `feat/rkttls-quic`，功能完整之后再合入 v9.3-dev（用户 2026-11-13）。

## 0. 范围（用户 2026-11-13 定：核心加 0-RTT、ECN、迁移）

做：

| 方面 | 内容 | 依据 |
|---|---|---|
| 角色 | 客户端与服务端 | |
| 握手 | Initial / Handshake / 1-RTT 三个包号空间，CRYPTO 帧，经 rkttls QUIC 模式；HANDSHAKE_DONE；丢弃 Initial / Handshake 密钥的时机 | RFC 9001 §4 |
| 0-RTT | 客户端用票据发 0-RTT 包；服务端接受或拒绝；客户端保存服务端的 transport parameters 以检查 0-RTT 兼容；被拒时把 0-RTT 数据改在 1-RTT 重发，按服务端新的流控与流数上限从头计（新上限可以比记住的小；ID 超出新流数上限的流等 MAX_STREAMS）；服务端在第一个 1-RTT 包之后 3 个 PTO 丢弃 0-RTT 读密钥；服务端的重放限制（票据单次使用） | RFC 9001 §4.6、§4.9.3、RFC 9000 §7.4.1、RFC 8446 §8 |
| 包 | 长包头 / 短包头、包号编码与解码、合并包（coalescing）、填充到 1200 字节 | RFC 9000 §12、§17、附录 A |
| 版本 | v1；客户端处理版本协商包（收到服务端任何包之后忽略，含 Retry），服务端对未知版本发版本协商包 | RFC 9000 §6 |
| 地址验证 | 服务端三倍放大限制；Retry（服务端可发，客户端处理，含完整性标签）；NEW_TOKEN 令牌签发与校验（绑定 IP 地址，不含端口）；客户端端点保存 NEW_TOKEN，下一次连接同一服务器时带上 | RFC 9000 §8、RFC 9001 §5.8 |
| 连接 ID | 多个 CID、NEW_CONNECTION_ID / RETIRE_CONNECTION_ID、active_connection_id_limit、无状态重置（发送与识别；识别时只比对正在使用的那个 CID 的令牌） | RFC 9000 §5.1、§10.3 |
| 路径与迁移 | PATH_CHALLENGE / PATH_RESPONSE；服务端处理 NAT 重绑定；客户端主动迁移（换本地端口），迁移后重置拥塞状态与 RTT；客户端使用 preferred_address | RFC 9000 §8.2、§9 |
| 流 | 双向、单向，客户端与服务端发起；发送与接收状态机；STREAM / RESET_STREAM / STOP_SENDING；乱序重组 | RFC 9000 §2、§3 |
| 流控 | 流级与连接级（MAX_DATA、MAX_STREAM_DATA、MAX_STREAMS、*_BLOCKED） | RFC 9000 §4 |
| 确认 | ACK 帧（区间、ack delay、ECN 计数）、max_ack_delay、立即确认的条件 | RFC 9000 §13.2 |
| 恢复 | RTT 估计、按包号与按时间判丢、PTO、持续拥塞、NewReno（发送不受窗口限制时窗口不增长，§7.8）、发送节奏（pacing）。握手确认前应用数据没有 PTO（§6.2.1），丢失的 0-RTT 包会一直占着拥塞窗口；所以 Initial、Handshake 空间没有在途的包、而有 CRYPTO 数据被窗口挡住时（客户端在服务端验证其地址之前则总是），仍设 PTO，由不受窗口限制的探测包（§7.5）带出 CRYPTO 数据 | RFC 9002 |
| ECN | 发 ECT(0)、读收到包的 ECN 标记、ACK_ECN 计数、ECN 验证（失败则停用）、拥塞控制对 CE 的反应 | RFC 9000 §13.4、RFC 9002 §7.1 |
| 包大小 | IPv4 设不分片（DF）；从 1200 起，用 PLPMTUD 探测更大的包（失败退回） | RFC 9000 §14 |
| 密钥更新 | 1-RTT 的密钥更新（发起与响应，Key Phase 位），AEAD 使用次数上限 | RFC 9001 §6 |
| 关闭 | 空闲超时、CONNECTION_CLOSE（传输层与应用层）、closing 与 draining 状态；服务端拒绝连接（CONNECTION_REFUSED，§5.2.2）；进入关闭状态即释放 TLS 会话 | RFC 9000 §10 |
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

机器检查：`structure-test`（测试目录）检查目录只含 `util/`、`component/`、`README.md`；util 纯（`purity.rkt`，按完全展开后的代码检查，默认拒绝：只许 require `racket/base`、`racket/list` 与本库其他 util 模块；引用的外来绑定须在已审过的名单里；`write-byte`、`write-bytes` 只许在直接调用并给出端口时使用，其余读写端口的过程不在名单里；模块级不得有可变状态，既看代码，也实例化模块后检查模块级变量的值）；util 不 require 组件；组件之间不 require；库内没有驱动；util 与组件不读环境变量。

### 应用接口（Q6，`endpoint/component/endpoint.rkt`）

```racket
(define ep (make-quic-endpoint #:udp (make-ffi-quic-udp) #:crypto (make-rktcrypto-quic-crypto)
                               #:tls (make-rkttls-quic-tls (rkttls-client-context #:alpn '("h3")))))
(define qc (quic-connect ep "example.com" 443))          ; 等握手完成
(define-values (in out) (quic-connection-open-stream qc))  ; 流就是 Racket 端口；关闭 out 即发 FIN
;; 服务端：(make-quic-endpoint ... #:server? #t #:port 4433)，(quic-accept ep)，(quic-connection-accept-stream qc)
```

另有 `quic-connection-close`、`quic-connection-wait`、`quic-connection-migrate`（客户端换本地端口）、`quic-endpoint-close`、`quic-endpoint-abandon`（不发 CONNECTION_CLOSE 直接停，测试无状态重置用）。

`make-quic-endpoint` 的上限（都是关键字参数，缺省值是常量）：

| 参数 | 缺省 | 含义 |
|---|---|---|
| `#:max-handshakes` | 256 | 服务端：握手未完成的连接数，见 §5 |
| `#:max-handshakes-per-address` | `max-handshakes` 的四分之一 | 服务端：其中来自同一地址的 |
| `#:handshake-timeout` | 10 秒 | 服务端：握手须在此时间内完成 |
| `#:max-connections` | 4096 | 服务端：握手已完成、尚未关闭的连接数（不分地址） |
| `#:accept-backlog` | 2×`max-handshakes`（512） | 服务端：握手已完成、还没有被 `quic-accept` 取走的连接达到这个数时，不答复新客户端的首个 Initial；已在握手中的不受影响，见 §5 |
| `#:token-cache-size` | 64 | 客户端：保存的 NEW_TOKEN 令牌总数；0 为不保存（带令牌会让服务端把两次连接联系起来） |

`make-quic-config` 的 `#:reassembly-factor`（缺省 4，至少 3）：收到而未读的数据占用的内存至多是流控窗口的这么多倍，见 §5。

`quic-accept-evt` 是事件：只要有连接未被取走就是就绪的，与端点线程此刻在做什么无关，`(sync/timeout 0 (quic-accept-evt ep))` 可用来逐个取空；先完成握手的先交出；没有选中这个事件的线程（被杀、被 break、选中了别的事件）不会取走连接。

连接属于端点：`quic-connect` 建的 TLS 会话和 `quic-connection-migrate` 开的套接字登记在建端点时的 custodian 下，不在调用者的 custodian 下。调用者的 custodian 关闭后连接仍可用，直到被关闭或空闲超时。`quic-connect` 因错误或 break 中止时，连接已被关闭。

端点的锁（`openssl/private/kill-safe-lock.rkt` 的可接管锁）：一个线程连续持锁时，等锁满 `current-kill-safe-lock-hand-over-ms` 毫秒（建端点时的值，默认 1；0 = 每次释放都交给最早的等待者）的线程在下一次释放时直接得到锁。

端点线程也属于建端点时的 custodian。这个 custodian 被关闭后，其他 custodian 的线程在读、写、`quic-connect`、`quic-connection-open-stream`、`quic-connection-accept-stream`、`quic-connection-wait` 中的等待都会结束，得到连接已关闭的错误，`quic-connection-error` 给出 INTERNAL_ERROR 和原因；对端收不到 CONNECTION_CLOSE，与 `quic-endpoint-abandon` 相同。在已关闭的端点上 `quic-connect` 立即报错；`quic-accept` 一直等待，与 `quic-endpoint-close` 之后相同。

流的输出端口最多缓存 1 MB 未发出的数据；满时 `write-bytes`、`write-bytes-avail`（`copy-port` 用它）等到有空位，不占处理器；`write-bytes-avail*` 立即返回 0。

多个线程可以同时等同一个流的读、写，或在 `quic-connection-open-stream` 里等新的流。每个等待都用 `signal`（`endpoint.rkt`）：查看引擎状态与登记等待在同一次持锁内完成，状态变化唤醒所有等待者，各自重新查看状态。所以连接关闭（本端、对端、`quic-endpoint-close`、`quic-endpoint-abandon`）、流被对端停止或结束、端口被另一个线程关闭时，每个等待者都得到结果。流的结尾（正常结束、对端复位、端口被关闭）与取得它的引擎调用在同一次持锁内记入 `stream-state`：引擎只交出一次复位，之后可能忘掉这个流，但所有读线程（包括并行线程）都得到复位错误，不会得到文件结尾。

`quic-connection-accept-stream` 先交出连接关闭前到达的流，然后报错；`quic-accept` 交出的连接可能已经被对端关闭。引擎内部出错（不是对端违反协议）只影响出错的那条连接：以 INTERNAL_ERROR 关闭，记入 `quic` 日志。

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

## 5. 对端可驱动的状态与发送量的上限（2026-11-24，复审 v6 的 Q-1 至 Q-5；同日第二轮 R9-1 至 R9-4；2026-12-25 重组内存、连接数、接受队列、关闭应答、令牌）

三倍上限的记账规则：非当前路径的地址，只有解密成功且非重复的包所在的数据报才计入已收；当前路径的地址，路由到本连接的每个数据报都计入已收（RFC 9000 §8.1）；路由不到任何连接的数据报不计入任何连接。

| 项 | 上限 | 位置 |
|---|---|---|
| 向未验证地址发送的字节 | 不超过从该地址收到字节的三倍；PATH_RESPONSE、PATH_CHALLENGE、普通包、closing 状态重发的 CONNECTION_CLOSE 都从同一额度扣；额度不够 1200 时 PATH 帧不填充，不够一个不填充的包时不发；PMTU 探测只在当前路径已验证且没有进行中的验证时发 | `conn.rkt`：`path-credit`（当前路径以外的地址，至多 `PATH-LIMIT`=8 项）、`bytes-received`/`bytes-sent`（当前路径）、`path-datagram!`、`pmtu-probe-size` |
| `path-out`、`path-challenges` | 各至多 8 项；每个地址至多一个待发 PATH_RESPONSE 和一个待发 PATH_CHALLENGE（新的替换未发的） | `queue-path-frame!`、`start-validation!` |
| 重组缓冲 | 按序数据进队列，乱序数据进按偏移排序的 AVL 树；插入代价为乱序块数的对数。内存按实际代价计：每块计数据长度加 64 字节。一个缓冲的代价超过 1 KB 且超过 `#:reassembly-factor`（默认 4）× 它覆盖的偏移范围时，改存为环形缓冲加位图（至多约 9/4 × 范围，与块的大小无关），读空后恢复。不拒收数据，不因乱序关闭连接。各流的范围之和受连接级流控限制，所以一条连接至多 `reassembly-factor` × `initial_max_data`（缺省 4 MB），另加每个打开的流 1 KB；CRYPTO 缓冲用同一规则，范围受 `crypto-buffer-limit` 限制 | `stream/util/recv-buffer.rkt`：`limit-cost!` |
| 握手已完成的服务端连接 | 至多 `#:max-connections`（默认 4096）；未被 `quic-accept` 取走的见后（`#:accept-backlog` 默认 2×`max-handshakes`）。达到 `#:max-connections` 时，首个 Initial 以无状态的 CONNECTION_REFUSED 答复（小于 100 字节，不建连接）；此时才完成握手的连接以 CONNECTION_REFUSED 关闭。未取走的达到 `#:accept-backlog` 时，首个 Initial 不答复、不建连接（与 TCP 监听队列满时相同）：客户端约 1、3、7 秒后重发，那时有空位就建立，否则到它自己的握手超时为止。不因积压拒绝或关闭任何连接，结果不取决于取连接的线程何时得到运行；已在握手中的连接完成后照常入队，所以队列至多 `#:accept-backlog` + 2×`max-handshakes`。不按来源地址分配 | `endpoint.rkt`：`max-connections-reached?`、`backlog-full?`、`process-events!`；`stateless.rkt`：`refusal-datagram` |
| 未被接受的连接与流 | 不占线程：连接在一个队列里，这个队列本身就是 `quic-accept-evt` 的事件，取走是选中事件的一部分；对端打开的流排在连接的队列里，数目受 `initial_max_streams_*` 限制（未读完的流不算关闭，不会放出新的额度） | `endpoint.rkt`：`accept-queue`、`quic-connection-accept-stream` |
| closing 状态重发 CONNECTION_CLOSE | 只对来自当前对端地址的数据报，且只在第 1、2、4、8…个时（RFC 9000 §10.2.1），并受三倍上限约束 | `conn.rkt`：`conn-receive!` |
| 客户端保存的 NEW_TOKEN 令牌 | 至多 `#:token-cache-size`（默认 64）个，超过 512 字节的不存；按（服务器名，地址）取最新的一个，用一次即删。同一连接上重复到达的令牌丢弃，已用过的也算（RFC 9000 §19.7）；为此每条连接记住收到过的令牌，至多 `#:token-cache-size` 个，之后的不再收 | `endpoint.rkt`：`remember-token!`、`take-token!` |
| `app-pending` | 入队 O(1)；待确认的 RETIRE_CONNECTION_ID 至多 4×`active_connection_id_limit`（去重，超过以 CONNECTION_ID_LIMIT_ERROR 关闭）；对端退役尚未发出的连接 ID 是 PROTOCOL_VIOLATION（RFC 9000 §19.16），所以待发的 NEW_CONNECTION_ID 不超过在用的连接 ID 数 | `queue-retire!`、`on-retire-cid!` |
| 重复包 | 查重用的区间表保留 4×`max-ack-ranges` 个区间，截掉的部分记为 `dup-floor`，包号低于它的包按重复丢弃；ACK 帧取最新的 `max-ack-ranges` 个 | `process-packet!`、`record-received!`、`make-ack-frame` |
| 握手未完成的服务端连接 | 达到 `#:max-handshakes`（默认 256）后首个 Initial 一律要求 Retry；总数不超过两倍：达到两倍后，带有效令牌的 Initial 顶替一条已有的握手中连接（先顶替最早的、尚未证明地址归属的；都已证明时顶替握手中连接数最多的那个地址里最早的一条），被顶替的连接不发任何包直接清除；`#:handshake-timeout`（默认 10 秒）后不发任何包直接清除 | `endpoint.rkt`：`accept-initial!`、`make-room!`、`step!` |
| 同一来源地址的握手中连接 | 至多 `#:max-handshakes-per-address`（默认 `max-handshakes` 的四分之一，即 64）；地址按 IPv4 地址或 IPv6 前 64 位计，不含端口。达到后该地址不带有效令牌的 Initial 要求 Retry；带有效令牌的只顶替同一地址里最早的、尚未证明地址归属的连接，没有这样的连接则丢弃 | `endpoint.rkt`：`address-key`、`handshaking-from`、`make-room!` |
| Retry 令牌 | 单次使用（RFC 9000 §8.1.4）：已用令牌在其 10 秒寿命内记住，至多 4×`max-handshakes` 个；超过时忘掉签发最早的四分之一，并从此拒绝签发时间不晚于它们的全部 Retry 令牌。已用过的令牌再次出现时丢弃该 Initial。NEW_TOKEN 令牌绑定 IP 地址，可多次使用，受上一行的每地址上限约束 | `endpoint.rkt`：`retry-token-used?`、`remember-retry-token!`；`stateless.rkt`：`check-token*` |
| 没有路由的短包头数据报 | 只交给对端地址等于其来源地址的连接（按对端地址的索引 `by-peer` 查，不遍历全部连接）做无状态重置令牌比对（`conn-stateless-reset!`），不计入任何连接的 `bytes-received`，不触发 closing 状态重发 CONNECTION_CLOSE；没有连接认出它时服务端照常回无状态重置（比输入短） | `endpoint.rkt`：`dispatch!`、`update-peer!`；`conn.rkt`：`conn-stateless-reset!` |
| 本端发起的连接 ID 轮换 | `conn-retire-all-cids!` 在对端尚未退役上一次 Retire Prior To 之前的全部连接 ID 时不推进，返回 #f（§5.1.2）；本端 `local-cids` 因此不超过 2×`LOCAL-CID-CAP` | `conn.rkt`：`conn-retire-all-cids!` |
| TLS 侧的两个上限（2026-12-25 补记） | 不在 net/quic 里，由调用方创建的 `rkttls-context` 带进来，所以是上层配置、不是这一层写死的：单条握手消息的长度 `#:handshake-limit`（服务端默认 65536、客户端默认 131072 字节，上限 1048576；超长的在包头到达时就让握手失败）；QUIC 0-RTT 的防重放表 `#:early-data-entries`（默认 65536 条，0 关闭 0-RTT）与 `#:early-data-window-ms`（默认 10000 毫秒，条目保留两个窗口）。表满时拒绝 0-RTT、握手照常进行，且不会丢掉仍然有效的条目 | `openssl/rkttls.rkt`：`rkttls-server-context`、`rkttls-client-context`；`racket/src/rkttls/src/rkttls.c`：`rkttls_ctx_set_handshake_limit`、`rkttls_ctx_set_early_data_replay` |
