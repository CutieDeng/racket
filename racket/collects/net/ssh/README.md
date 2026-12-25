# net/ssh：SSH 2 客户端与服务端（RFC 4251–4254 及 OpenSSH 扩展）

2026-12-21 起草。分支 `feat/ssh`，自 v9.3-dev ffa65ce299。协议全部从零手写，密码学只用树内 rktcrypto，不引入第三方库。

标注约定：**已验证**＝有实测；**推断**＝有间接证据；**未验证**＝还没有测。

## 0. 范围（用户 2026-12-21 定：全部都做）

| 方面 | 内容 | 依据 |
|---|---|---|
| 角色 | 客户端与服务端，共用一个引擎 | RFC 4253 |
| 密钥交换 | mlkem768x25519-sha256、mlkem768nistp256-sha256、sntrup761x25519-sha512（及 @openssh.com 别名）、curve25519-sha256（及 @libssh.org 别名）、ecdh-sha2-nistp256/384/521、diffie-hellman-group14-sha256、group16-sha512、group18-sha512、group-exchange-sha256（2048–8192 位，服务端用 RFC 3526 的组）；strict KEX；ext-info（server-sig-algs） | RFC 3526、4253 §7–8、4419、5656、8268、8308、8731，draft-ietf-sshm-ntruprime-ssh、draft-kampanakis-curdle-ssh-pq-ke，OpenSSH PROTOCOL |
| 加密 | chacha20-poly1305@openssh.com、aes128/256-gcm@openssh.com、aes128/192/256-ctr 配 umac-64/128-etm@openssh.com 或 hmac-sha2-256/512-etm@openssh.com | RFC 4344、4418、5647，OpenSSH PROTOCOL |
| 压缩 | none、zlib@openssh.com（登录之后才启用），默认关 | RFC 1950/1951 |
| 密钥 | ssh-mldsa44-ed25519、ssh-mldsa87-p384（后量子与椭圆曲线混合签名）；ssh-ed25519、ecdsa-sha2-nistp256/384/521、RSA（rsa-sha2-256/512；模数 1024～16384 位，公钥指数不超过 64 位）、sk-ssh-ed25519、sk-ecdsa-sha2-nistp256/384（含 webauthn-sk-ecdsa-sha2-nistp256/384 的验证）；全部类型的证书形式，服务端的 server-sig-algs 也公告它们；读 OpenSSH 格式（含口令加密）、PKCS#1/8、SEC1 | draft-ietf-sshm-composite-sigs-01，RFC 8332、8709，PROTOCOL.key、PROTOCOL.u2f |
| 证书 | 主机证书与用户证书的校验；known_hosts 的 @cert-authority 与 @revoked | PROTOCOL.certkeys |
| 登录 | publickey、password、keyboard-interactive、gssapi-with-mic | RFC 4252、4256、4462 |
| 通道 | session（exec、shell、subsystem、pty-req、env、signal、window-change）、direct-tcpip、forwarded-tcpip、x11、auth-agent@openssh.com、direct-streamlocal@openssh.com | RFC 4254 |
| agent | ssh-agent 协议的客户端，agent 转发 | draft-ietf-sshm-ssh-agent |
| SFTP | 版本 3，客户端与服务端，含 posix-rename、fsync、statvfs、limits 扩展 | draft-ietf-secsh-filexfer-02 |
| 连接操作 | 由调用方决定、不由库替它决定的动作：随时发起换密钥（`ssh-client-rekey!` 等）、关闭某条连接、设定算法表与各项上限 | RFC 4253 §9 |
| 连接信息 | 每条连接的协议事实：双方版本串、双方 KEXINIT 的完整列表、协商结果（分方向）、主机密钥与其算法名、session id、ext-info、strict KEX、登录的用户与方法、当前密钥下的收发字节与包数。只给事实，不给建议 | RFC 4253 §7 |
| 终端 | 本地 raw 模式、窗口大小变化；服务端 PTY | — |
| FIDO | CTAP2 over HID：用设备签名 | CTAP 2.1 |
| GSSAPI | Kerberos 5 机制，从票据缓存与 keytab 开始，纯 Racket | RFC 4120、4121、3962、8009 |

不支持，且不提供开关：SSH 1、SHA-1 签名（ssh-rsa）、CBC、3DES、RC4、非 etm 的 MAC、group1/group14-sha1、group-exchange-sha1。代价：只会这些算法的旧设备连不上，报错信息列出双方的算法表。

## 1. 结构（三层）

布局与规则同 `net/quic/README.md` §1：库里只有 util 与 component，由 `structure-test` 检查。有一处放宽：组件可以 require **同一模块目录**里的其他组件（`session` 的 client、server 都用 connection），不同模块目录的组件仍只经接口值相见。`net/ssh.rkt` 是便捷入口，只做拼装（同 `net/http-server.rkt`）。

环境变量（HOME、USER、LOGNAME、SSH_AUTH_SOCK、DISPLAY、XAUTHORITY、TERM、KRB5CCNAME、KRB5_CONFIG）只在 `net/ssh.rkt` 里读，作为参数传下去。

| 模块 | util | component |
|---|---|---|
| `wire` | 基本类型、消息编解码、长度上限、错误类型 | — |
| `crypto` | 接口 `ssh-crypto`；交换哈希、密钥派生、包加解密 | `rktcrypto` |
| `zlib` | 流式 deflate（每包同步刷新）与 inflate（输出有上限） | — |
| `key` | 公钥与签名编解码、OpenSSH 私钥、证书、known_hosts、authorized_keys；接口 `ssh-signer` | `file`：读写密钥与 known_hosts 文件 |
| `transport` | 版本交换、算法协商、KEX、换密钥、包收发 | — |
| `auth` | 客户端与服务端的登录状态机 | — |
| `conn` | 连接引擎：上面几块加通道与窗口 | — |
| `session` | 配置与错误类型 | `connection`：线程、超时、端口适配；`client`、`server`；`relay`：两个流互相拷贝；`program`：用程序应答会话 |
| `sock` | 接口 `ssh-stream`、`ssh-dialer`、`ssh-listener` | `tcp`、`unix`（FFI） |
| `agent` | agent 消息编解码 | `agent`：把 agent 里的密钥做成 `ssh-signer` |
| `x11` | cookie 替换、DISPLAY 解析 | `x11`：连到本地显示 |
| `term` | 终端模式编码（RFC 4254 §8）、termios 布局 | `tty`：本地 raw 模式、窗口大小、在 PTY 里启动程序（FFI） |
| `program` | 接口 `program`、信号名 | `pipes`：经管道启动程序 |
| `sftp` | 编解码、请求配对、流水线 | `client`、`server` |
| `fido` | 接口 `fido-device`、`fido-link`；CBOR、CTAP2 消息、HID 分帧、PIN 协议 | `authenticator`：签名、生成与列出密钥；`hid`：macOS IOKit、Linux hidraw |
| `gss` | 接口 `gss-mech`；DER、Kerberos 消息、加密类型、MIC、ccache 与 keytab 解析 | `krb5`：与 KDC 通信 |

## 2. 关键设计

1. **引擎不做 I/O。** 收字节、取待发字节、取事件、取下一个超时时刻；时间与随机数经参数或接口进来。客户端与服务端引擎可以不经网络对接，测试结果可重现。
2. **只有收发线程碰引擎。** 用户线程把请求放进队列，等结果事件。杀掉用户线程不会留下被占的锁，也不会留下更新到一半的状态（教训见 H4/H5）。
3. **窗口随读取补充。** 应用从端口读走数据之后才发 WINDOW_ADJUST。不读的通道最多占用一个窗口的内存，不影响其他通道。
4. **签名在引擎之外。** 引擎发出"需要签名"事件，文件密钥、agent、FIDO 都实现 `ssh-signer`。等用户触碰设备时，收发线程不停。
5. **换密钥期间**：发出 KEXINIT 之后应用数据排队；对端 KEXINIT 到达之前仍接收它的数据。触发条件是字节数、包数、时间，由配置给出；序号回绕之前必须换。
6. **登录之前不主动换密钥。** 自动换密钥从登录成功开始计；登录前只响应对端发起的交换。
7. **流有两种结束。** `close` 先送完缓冲再关；`abandon` 丢弃缓冲、不等待。TCP 与 Unix 流的输出都有缓冲，写者必须 flush（把 TCP 输出设成无缓冲会让 Racket 关掉 TCP_NODELAY）。
8. **被杀的线程不能占住共享的东西。** 连接断开时，服务端会杀掉它的会话线程。因此：SFTP 的路径操作在不随会话结束的线程里逐个执行（一个 place 一把锁，不同 root 也共用，因为 root 可能重叠）；Kerberos 重放记录用不可变表加 CAS，不用锁；连接的 custodian 被关闭时，由另一个线程通知所有等待者；转发的名额与通道属于连接，而转发可以在调用者自己的 custodian 里，所以接受连接、取得与归还名额都由不随它结束的线程做，转发被杀时也由该线程关闭两侧与监听器。`ssh-client-listen` 的监听器从发出请求那一刻起就归当前 custodian：请求与撤销都由外部线程发出，所以等待应答时被杀或被 break，服务端也不会留下无人应答的监听。同一地址同时只有一个监听器：已有的正在使用时拒绝，正在结束时等它结束（custodian 关闭只是通知，撤销随后才到服务端）。客户端连接结束不算关闭监听器，之前到达而未被接受的连接仍可以接受并读出数据。文件描述符与 Unix socket 的文件从创建那一刻起就归 custodian，之后每次使用都在 atomic 模式下先确认它还在；atomic 模式下不运行应用的代码，所以 security guard 在这之前一次问完（exists、write、delete），之后的 stat 与删除不再经过它。建立过程中的 break 或异常不留下描述符与文件。
9. **关闭的通道仍计数。** 对端用通道启动的程序、到目标的连接，在结束之前都计入 `max-channels`。客户端关闭带终端的会话时，挂断终端；程序结束后，终端里已有的输出先读完并交给客户端，之后 `terminal-linger`（0.2 秒）内没有新输出才结束会话（后台程序可能还占着终端）。macOS 内核在程序结束约 0.6 秒后丢弃终端里还没读走的输出，这一点本端无法补救；不带终端的命令继续运行（与 sshd 相同）。`max-channels` 只计对端打开的通道；本端监听器接受的外来连接另计入 `max-forwarded`，满时下一个等待，不拒绝，也不占对端的名额。对端的通道到达上限时先等最多 1 秒再拒绝，因为对端看到通道关闭后可以立刻开下一个，而上一个的计数可能还没减。
10. **多步登录保留每一步的结果。** `#:further` 收到 `(方法 . info)` 的列表；多于一步时，会话的 info 就是这个列表，`ssh-serve` 对其中每一份限制都要求满足。同一把公钥只算一步。
11. **PIN 只发给一把安全密钥。** 需要 PIN 的密钥在拿到 PIN 之前不承认自己存在。插着多把有 PIN 的设备时，先让用户触碰选定一把，再把 PIN 发给它；只有一把时直接发，发错会消耗一次尝试次数。
12. **后量子签名密钥对齐 OpenSSH 主干。** 一份签名由 ML-DSA 与 Ed25519（或 ECDSA P-384）各签一次组成，两份都有效才算有效，所以只要其中一种没有被攻破就不能伪造。名称、字节布局、默认文件名都照 OpenSSH；默认次序上，混合类型排在同类（证书、普通主机密钥、用户密钥文件）的最前，也与主干相同，其余算法的次序是本库自己的。`ssh-mldsa44-ed25519` 自 10.6 起正式启用，`ssh-mldsa87-p384` 目前只在主干。证书名是 `<类型>-cert`，没有 `-v01@openssh.com`。不支持 10.4、10.5 的实验类型 `ssh-mldsa44-ed25519@openssh.com`：10.6 已废弃它，要求重新生成密钥。用混合密钥做 CA 时，10.6p2 起的 OpenSSH 默认接受，10.6p1 要设 `CASignatureAlgorithms`。混合密钥的两半在 `ssh-crypto` 接口上只是拼接的定长字节，SSH 的编码集中在 `key/util/composite.rkt`。默认生成的仍是 Ed25519，因为 10.6 之前的对端不认识新类型。
13. **策略可配置**：超时、窗口、包长上限、换密钥阈值、算法表、登录尝试次数、并发数、转发与监听数、等待处理的请求数、SFTP 句柄数都由上层传入，默认值写在配置结构与 `ssh-serve` 的关键字里。
14. **只给事实，不给建议。** `ssh-details` 把这条连接的协议事实整个交出去：双方的版本串、双方 KEXINIT 的全部列表（含对端报了而本库没实现的名字）、分方向的协商结果、主机密钥与证书的全部字段、session id、ext-info、strict KEX、登录的用户与方法、当前密钥下的收发字节与包数。本库不判定哪种算法"弱"、不打印警告、不替调用方降级或拒绝；要不要据此拒绝，由调用方自己决定；要不要现在换密钥，也由调用方按这些计数自己定（`ssh-client-rekey!`）。三处取舍：
    - 两个 KEXINIT 报文一直留到连接结束，按原样留字节、取用时才解码（解码后约 17.7× 于线上字节），上限由 `max-packet` 配置。
    - `own-offer`/`peer-offer` 与 `algorithms` 在同一时刻（本端装上新接收密钥时）一起换，三者永远描述同一次交换。
    - 收发两个方向换密钥的时刻本就不同，所以各报各的时间；同一方向的两个计数一次读出，但封包过程中读会少算该包的字节。版本串、session id、主机密钥 blob 交出的是不可写副本——传输层之后每次交换还要读它们的内容。
15. **sntrup761 的密文不报错。** 该 KEM 用隐式拒绝：密文被改过时解封装给出一个无法预测的密钥，而不是错误。于是两端导出的交换哈希不同，失败发生在校验主机签名那一步。
16. **对端的请求只积压到上限。** 应用的过程没有返回时，后来的请求排队；个数到 `max-requests` 或字节数到 `max-request-bytes` 后不再处理对端的任何输入（TCP 随之停住），处理掉一些再继续，连接不断开。停住期间本端看不到对端是否已经离开，所以有自己的时限：`request-timeout`（60 秒）内没有任何一个请求处理完，就结束连接；这段时间 `keepalive` 不计。过程若自己等待对端的数据，会等到这个时限，这类过程应另开线程。
17. **输出按轮次发。** 待发字节到 `output-limit` 后各通道停下，下次从停下的通道继续，所以通道再多，积压也有界，且每个通道都轮得到。一轮没有走完而积压已低于上限时不等待事件，直接继续：窗口用完的通道不在等待的事件里，但它可能已经结束，要发 EOF。
18. **挂断终端要自己发 SIGHUP。** macOS 上，PTY 在程序自己打开终端设备之前不是控制终端，此时关闭主端不会发 SIGHUP。`tty` 组件记下主端关闭时终端是否已成为控制终端，没有则向进程组发送。
19. **库用不了的密钥要早说。** `ssh-crypto` 的 `key-problem` 给出原因（目前只有 RSA 位数）；服务端据此不回 PK_OK 并留一条 note，本端的私钥在读取时报错，主机密钥在校验时报错。支持的位数由探测得到，不写死。
20. **安全密钥要求 PIN 或驻留时，设备必须支持 credProtect。** 不支持就在制作之前拒绝：缺了它，改掉私钥文件里的标志位就能不经 PIN 签名。

## 3. 安全要求

- strict KEX（CVE-2023-48795）：客户端与服务端都宣告；对端也宣告时，首次交换中出现无关消息即断开，NEWKEYS 后序号归零。
- 主机密钥默认严格校验：未知、不匹配、已吊销都报错并给出指纹。校验完成之前不发送登录信息。没有"全部接受"的默认值，调用方必须显式传入判定过程。
- 包长在认证之前只用于判断上限；认证失败只有一种错误，不区分原因。
- 解压输出设上限；登录之前不启用压缩。
- agent 转发与 X11 转发默认关；X11 使用一次性假 cookie，收到连接时核对后替换。
- 服务端：没有默认的认证过程，调用方必须提供；登录有时限、次数上限与未登录连接数上限；未知用户与错误口令的应答相同。
- 服务端以当前进程的用户身份运行，**不切换用户，也没有权限分离**，因此不能替代系统 sshd 的多用户登录。
- 内存里的口令、私钥与会话密钥不主动清除，由 GC 回收；只有混合签名时展开的 ML-DSA 私钥用完即清（种子仍在内存里）。

## 4. C 侧

新函数要同时进 `rktcrypto.h`、`rktcrypto.inc`、`rktcrypto.def`；不在 `.inc` 里的符号在 Linux 上会被链接器丢掉。都经 FFI 使用，不新增内核原语。

| 函数 | 用途 |
|---|---|
| `rktcrypto_aes_ctr` | 已有实现，补上公开声明 |
| `rktcrypto_ssh_chachapoly_length` / `_seal` / `_open` | chacha20-poly1305@openssh.com 的认证数据排法与 RFC 8439 不同 |
| `rktcrypto_bcrypt_pbkdf` | 口令加密的 OpenSSH 私钥 |
| `rktcrypto_mldsa44/65/87_sign_ctx` / `_verify_ctx` | 带上下文串的 ML-DSA（FIPS 204 §5.2），混合签名用 |
| `rktcrypto_sntrup761_keypair` / `_encaps` / `_decaps` / `_keypair_derand` / `_enc_derand` | sntrup761（Streamlined NTRU Prime），sntrup761x25519-sha512 用；`_derand` 两个只给已知答案测试 |

曲线点校验已在 C 里（P-256 见 `rktcrypto_p256_ecdh`，P-384/521 见 `rktcrypto_ecc.c`），不需要另做。

## 5. 阶段与验收

| 阶段 | 内容 | 验收 |
|---|---|---|
| S1 | C 补口、`wire`、`crypto`、`zlib` | 标准向量；与 OpenSSH、zlib 对拍 |
| S2 | `transport` 双角色 | 引擎对引擎；对 OpenSSH 的全部算法；篡改、截断、乱序消息 |
| S3 | `key`、`auth` | ssh-keygen 生成的各类密钥、证书、known_hosts |
| S4 | `conn`、`session`、`sock/tcp` | 大流量、慢读、杀线程、断线、换密钥中收发；`ssh` 连本服务端 |
| S5 | `sock/unix`、`agent`、`x11`、`term` | 对 ssh-agent；对 X 协议的假服务器；服务端 PTY |
| S6 | `sftp` | 对 OpenSSH 的 `sftp` 与 `sftp-server` |
| S7 | `fido` | 软件模拟的认证器；**真实设备需要用户插入并触碰** |
| S8 | `gss` | Docker 里的 MIT KDC 与 OpenSSH |
| S9 | 文档、`structure-test`、复审、Linux | 全部测试；之后再谈合入 |

## 6. 验证情况（2026-12-21，CS 9.3.38；macOS arm64 与 Linux aarch64）

已验证：

- C：`run-suite.sh lib` 与 `test-ffi-linked.rkt` 全过；`test_ssh` 另在 ASan/UBSan 下通过。
- 与 OpenSSH 10.5（系统 `ssh`、`scp`、`sftp`、`sshd`、`ssh-agent`、`ssh-keygen`）双向互通：`openssh-test.rkt`。
- 混合签名密钥：
  - 公钥与私钥的编码：与草案给出的两把示例密钥逐字节相同。
  - 签名：两种类型都与 OpenSSL 4.1 双向互验，OpenSSL 分别签、验两半。
  - 与认识正式名称的 OpenSSH 互通：10.6p2（发行包，GPG 签名有效，SHA-256 9ae44872…ae29d5b）与主干（提交 2998435b，2026-12-21），在容器里从源码构建，全用 OpenSSH 的默认设置，三组（10.6p2 与主干的 `ssh-mldsa44-ed25519`、主干的 `ssh-mldsa87-p384`）共 58 项全过：双方的密钥文件互读（含口令加密）、`ssh-keygen -l/-y`；对方 CA 签的用户证书与主机证书（CA 默认即被接受）；对方 ssh 与 ssh-agent 登录本服务端；本客户端登录对方 sshd；没有已知主机时本客户端选混合主机密钥；10.6p2 不认识 `ssh-mldsa87-p384`，面对同时有它和 Ed25519 的本服务端时用 Ed25519。这组检查的脚本没有入库；之后在宿主机（macOS arm64，OpenSSL 3.6.3）上构建同样两个版本，用入库的 `openssh-test.rkt` 再测：其中的混合密钥用例覆盖上述大部分方向（未含 10.6p2 不认识类型时的回退、各自默认的选择次序只测本客户端一侧），连同原有的 scp、sftp、agent 等用例，对两个版本都 0 失败。放回 3 种破坏互通的错误，都被抓到。
  - 运行方法：`PLT_SSH_TEST_OPENSSH=<OpenSSH 的安装前缀> racket pkgs/net-test/tests/net/ssh/openssh-test.rkt`。不设时用系统的 OpenSSH；它不认识混合类型时，相应用例跳过。主干源码缺 `aclocal.m4`，没有 automake 时可写一行 `m4_include([m4/openssh.m4])` 代替，再运行 `autoconf`、`autoheader`。
  - 10.6p2 客户端的一个行为（主干没有）：服务端同时有 Ed25519 主机密钥和混合密钥的主机证书，而客户端只知道 Ed25519 密钥、不知道该 CA 时，它先选证书，然后报“主机密钥已变更”。连 OpenSSH 自己的 sshd 也一样。
  - `ssh-mldsa44-ed25519` 的登录：与 OpenSSH 10.5 双向互通 20 项，含主机与用户证书、CA、agent、加密的私钥文件。10.5 只有实验名称，所以用的是把名称改成实验名称的库副本；两者的字节构造相同。
- sntrup761 与 sntrup761x25519-sha512（2026-12-21，macOS arm64，验收报告 `scratchpad/reports/sntrup761.rktd`，27 项全过）：
  - 与 OpenSSH 自己的 `sntrup761.c` 逐字节对拍，同一组随机字节喂给两边，500 组 0 处不同：密钥对、封装、解封装、密文被改时的隐式拒绝、任意字节当公钥、任意字节当密文。另在 ASan/UBSan 下跑过。
  - 秘密不留在栈上：乘法的累加器（6 KB / 3 KB，是两个因子的函数）原本没清，painting 1 MiB 栈窗口后每次 API 调用能原样捞回 96/190 个 32 字节块；现在两个 `*_mult` 出口都 `rktcrypto_secure_clear`。其余秘密缓冲区本来就在 API 边界 0/N 可恢复。
  - 仓库里的 `sntrup761-vector.rktd` 由 OpenSSH 的实现算出，测试用固定的 coins 复算，公钥、私钥、密文、共享密钥四项逐字节相同。
  - 速度（同一个二进制里先后测，-O3，取中位数）：OpenSSH / 本库 = 密钥对 1.10、封装 1.37、解封装 1.72，即三项都不慢于 OpenSSH。手法：两处求逆的移位改成滑动窗口（两端的 memmove 每次调用共 4.6 MB，去掉后各快 2.0×），乘法一趟取 g 的四个系数（累加器的读写摊到四次乘法，快 2.4×）。封装那项从 1.52 降到 1.37 是清零乘法累加器（每次 6 KB，volatile 逐字节）的代价，留着。
  - 掩码没有退化成分支（objdump 复核 arm64 与 x86-64 两个目标的 -O3 目标文件）：解封装的权重检查与隐式拒绝的替换，clang 原本把两者各编成两条路径加一次条件跳转，等于给出判定密文是否有效的时间旁路。现在这两处的掩码过一道 `opaque()`（`__asm__("" : "+r"(x))`，非 GNU 编译器走 volatile 变量），编出来是 `csetm` 加向量选择，没有条件跳转。该屏障只加在这两处：放进掩码函数会让 divstep 的循环失去向量化，密钥对慢 3 倍（实测 0.33×）。
  - 与三个版本的 OpenSSH 双向互通，逐个算法名：系统 10.5、本机构建的 10.6p2 与主干。`openssh-test.rkt` 取双方都认的交换名（`ssh -Q kex` 与本库的 `kex-names` 求交），对每个名字各连一次。注意 OpenSSH 的 sshd 默认不提供任何有限域 DH，所以测试自己的 sshd_config 里写明了 KexAlgorithms。
- 算法面对齐 OpenSSH 10.6p2（2026-12-21，macOS arm64）：双方名单逐类求差（`ssh -Q kex|key|key-sig|cipher|mac` 对本库自己的表），补上的是 mlkem768nistp256-sha256、diffie-hellman-group18-sha512、diffie-hellman-group-exchange-sha256、umac-64/128-etm@openssh.com、sk-ecdsa-sha2-nistp384、webauthn-sk-ecdsa-sha2-nistp256/384 的验证，以及 server-sig-algs 里的证书形式。故意不要的仍不要：SHA-1 的交换与签名、CBC、3DES、MD5 与 SHA-1 的 MAC、非 etm 的 umac/hmac。
  - UMAC（`racket/src/crypto/rktcrypto_umac.c`，按 RFC 4418 从零写）：RFC 附录的 32/64/96 位向量 24 条全对，其中 `'a' * 2^25` 一条按已核实的勘误 3507 取值（RFC 正文那条是错的，正确的 64 位标签是 FACA46F856E9B45F）。RFC 没有 128 位向量，iters=4 这条路靠与 OpenSSH 10.6p2 的 umac-128-etm 双向互通（200 KB、多包）证明。L2 的两段多项式（消息超过约 134 MB 才走）另对照按 RFC 伪码逐字写的实现验过，16384 词前后都逐字节相同。
  - 组交换（RFC 4419）：与 10.6p2 双向互通；被 OpenSSH 废弃的旧式请求（消息 30）与新式请求（34）各用一个独立探针验收——探针自己按 RFC 算交换哈希（旧式只含 n，新式含 min/n/max），再用主机密钥的签名校验它，两种形状都通过。服务端只服务 RFC 3526 的 2048/3072/4096/8192 位组；客户端只检查 p 的位数、奇偶与 g 的范围，不验素性：签名覆盖了 p 和 g，撒谎的服务端是客户端已经认证过的服务端，OpenSSH 同样如此。
  - 独立评审（第二轮，只看 UMAC 与组交换）：UMAC 的 C 侧零缺陷——评审自己按 RFC 另写一份参考实现（含从零的 AES-128，能复现附录向量），1108 组差分全对，覆盖 128 位标签、1–16 字节 nonce、0–262144 字节消息、 2^24 词处的 L2 切换与两条 rare-word 分支，ASan/UBSan 干净。组交换查出四处并已修：请求未到就收到 INIT（服务端）或 GROUP 未到就收到 REPLY（客户端）会触发 Racket 契约错误而非协议错误，未认证的对端即可让连接以 internal error 断开；第二个 REQUEST 未被拒绝，每次都另给一个组（约 80 倍放大）；旧式请求把 n 同时当成上下界，于是只有 n 恰为 2048/3072/4096/8192 才能握手，1024 这种真实旧客户端的取值反而失败——现在上下界取本端配置，n 只作偏好值，且按 RFC 4419 §5 以原值进哈希（探针复测：n=1024→2048、3000→3072、100000→8192，签名均在独立计算的哈希上通过）。另修 FFI 边界：umac 不传密钥长度，C 侧固定读 16 字节，短密钥会读到相邻堆内存（SSH 路径上不可达，组件层已检查长度）；现在 rktcrypto_umac 收 keylen 并拒绝非 16。
  - WebAuthn 签名的 origin、clientData 与扩展数据现在逐层送到应用：signature-info 带这三项（以前只用于校验然后丢弃，与 OpenSSH 一致）；key-permission 新增 check 钩子，在登录还没成功时拿到整个 signature-info，返回假即拒绝（比如只接受自己的 origin）；ssh-details 新增 signature 字段，记下让该用户登录的那个公钥签名说了什么。本库不替应用判断哪些 origin 可用。
  - rktcrypto_dh.c 加静态断言把 DH_MAX_BYTES 与 BN_LIMBS 绑在一起（已验证：把 DH_MAX_BYTES 改大到 4096 编译即失败），以前光靠注释。
  - 8192 位素数的推导从有理数级数改成定点整数（`openssl/private/tls/crypto.rkt`）：628 ms 降到 9 ms，七个内置素数逐字节不变。此前首次用 group18 的那 0.6 s 落在握手路径上，而交换名由对端选。
  - `mlkem768nistp256-sha256`：客户端送 ML-KEM-768 公钥 1184 字节接 P-256 未压缩点 65 字节（共 1249），服务端回密文 1088 接点 65（共 1153），密钥是 SHA-256(KEM 密钥‖ECDH 的 x 坐标) 当字符串。与 10.6p2 双向互通，协商到的名字已核对。
  - `diffie-hellman-group18-sha512`：8192 位的 MODP 群（RFC 3526 group 18，公式里的常数 4743158 由 OpenSSL 自己的 `BN_get_rfc3526_prime_8192` 反推得到，不取自记忆）。它要求通用大数能放下 8192 位模数的乘积，`BN_LIMBS` 因此从 160 加到 288；代价实测为零，RSA-2048/4096 的签名与验证、modp4096 交换、P-256/384 签名七项全部持平或略快（260.5→253.5、1868.5→1832.8、11.7→11.6、122.6→118.4、9150→8826、54.8→53.9、9.7→9.7 微秒/次）。私钥指数按群强度取 400 位。注意 `build.zuo` 不跟踪头文件依赖，改 `rktcrypto_bn.h` 后必须删掉 `racket/src/build/cs/c/rktcrypto/*.o` 再构建，否则编出来的结构体宽度不一致，第一次 `bn_mul` 就踩栈哨兵。
  - `webauthn-sk-ecdsa-sha2-nistp256`：用 OpenSSH 自己记录的浏览器签名（`regress/unittests/sshsig/testdata/ecdsa_sk_webauthn.sig`，SSHSIG 容器，namespace `unittest`）验证本库的实现，通过，flags 1、counter 799。仓库里的用例不抄这份数据，自己按 PROTOCOL.u2f 造签名，并反向检查：换消息、换 challenge、换 origin、origin 里带引号、置 AD 位、ED 位与扩展不一致，六种都被拒。
  - `sk-ecdsa-sha2-nistp384`：软件认证器造的密钥，本库自己签，主干的 sshd 验签通过（2026-12-22；`openssh-test.rkt` 的“security keys, their sshd”用例按 `ssh -Q key` 取它认识的类型）。10.6p2、系统的 10.5 与 Ubuntu 的 8.9p1 都不认这个类型，只测 ed25519 与 p256 两种，均通过。
- 连接信息接口 `ssh-details`：`ssh-test.rkt` 端到端核对每个字段（协商结果、双方 KEXINIT、主机密钥指纹、session id 两端一致、ext-info 与本库自己的签名算法表一致、登录的用户与方法、收发计数为正）。
- 与 MIT KDC、OpenSSH 9.6 的 gssapi-with-mic（双向，4 种加密类型）和 Dropbear 双向互通：`interop/`，需要 Docker，不随测试套件运行。
- FIDO：软件模拟的认证器；它签出的登录请求被系统 `sshd` 接受。

- Linux aarch64（Debian 12 容器，从源码构建）：全部测试、C 套件、FFI 表、`portlib.rktl` 通过；termios、ioctl、posix_spawn 的 47 个常量与布局对照过 C 头文件。
- 复审：三份独立复审共 30 条问题，全部已修，没有认证绕过。较重的几条：两个会话各建一个 SFTP 文件系统时可以逃出 root；断线可能让 SFTP 或 Kerberos 登录永久卡住；接受前就被复位的 TCP 连接泄漏描述符，并让端口转发停止。对应的回归测试主要在 `robust-test.rkt`。对这些修复又做了一轮独立复审，查出 9 条（8 条已复现，同样没有认证绕过），也已全部修掉；最重的一条是 PIN 会发给不相关的安全密钥，多次登录后把它锁死。这第二轮修复没有再做独立复审，依据是回归测试和 10 处变异检查（改回旧行为，测试都会失败）。

- 混合签名密钥的复审：一份独立复审，没有查出认证绕过，6 条问题（1 中 5 低）已全部修掉；修复本身没有再做独立复审，依据是回归测试和 8 处变异检查，其中 7 处被测试抓到。漏掉的一处是去掉签名总长检查：结果仍是拒绝，但 C 侧会越界读，普通测试看不出来。

未验证：真实的 FIDO 设备（IOKit 与 hidraw 的收发只读过代码）；x86_64 Linux；Windows；BC。

## 7. 已知限制

- Windows：没有 Unix socket 与 PTY 组件；FIDO 需走 webauthn.dll，没有做。
- FIDO 只支持 CTAP2 设备，不支持只有 U2F 的旧设备。
- macOS 默认的 Kerberos 票据缓存（API: 类型）读不到，要用 `FILE:` 缓存。KDC 只从 krb5.conf 取，不查 DNS；只走 TCP；不转发票据。
- Kerberos 重放记录只在一个进程的一个 `ssh-serve` 里有效；几个进程共用一个 keytab 时互不知情。
- SFTP 的 `#:root` 限制防得住 SFTP 客户端，防不住本机上同时改动目录的其他程序。
- macOS 上 Unix socket 的等待队列满时，连接方得到 ECONNREFUSED，而不是等待。
- 服务端没有权限分离，也不切换用户（§3）。
