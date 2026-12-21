# net/ssh：SSH 2 客户端与服务端（RFC 4251–4254 及 OpenSSH 扩展）

2026-12-21 起草。分支 `feat/ssh`，自 v9.3-dev ffa65ce299。协议全部从零手写，密码学只用树内 rktcrypto，不引入第三方库。

标注约定：**已验证**＝有实测；**推断**＝有间接证据；**未验证**＝还没有测。

## 0. 范围（用户 2026-12-21 定：全部都做）

| 方面 | 内容 | 依据 |
|---|---|---|
| 角色 | 客户端与服务端，共用一个引擎 | RFC 4253 |
| 密钥交换 | mlkem768x25519-sha256、curve25519-sha256（及 @libssh.org 别名）、ecdh-sha2-nistp256/384/521、diffie-hellman-group14-sha256、group16-sha512；strict KEX；ext-info（server-sig-algs） | RFC 4253 §7–8、5656、8268、8308、8731，OpenSSH PROTOCOL |
| 加密 | chacha20-poly1305@openssh.com、aes128/256-gcm@openssh.com、aes128/192/256-ctr 配 hmac-sha2-256/512-etm@openssh.com | RFC 4344、5647，OpenSSH PROTOCOL |
| 压缩 | none、zlib@openssh.com（登录之后才启用），默认关 | RFC 1950/1951 |
| 密钥 | ssh-mldsa44-ed25519、ssh-mldsa87-p384（后量子与椭圆曲线混合签名）；ssh-ed25519、ecdsa-sha2-nistp256/384/521、RSA（rsa-sha2-256/512）、sk-ssh-ed25519、sk-ecdsa-sha2-nistp256；读 OpenSSH 格式（含口令加密）、PKCS#1/8、SEC1 | draft-ietf-sshm-composite-sigs-01，RFC 8332、8709，PROTOCOL.key、PROTOCOL.u2f |
| 证书 | 主机证书与用户证书的校验；known_hosts 的 @cert-authority 与 @revoked | PROTOCOL.certkeys |
| 登录 | publickey、password、keyboard-interactive、gssapi-with-mic | RFC 4252、4256、4462 |
| 通道 | session（exec、shell、subsystem、pty-req、env、signal、window-change）、direct-tcpip、forwarded-tcpip、x11、auth-agent@openssh.com、direct-streamlocal@openssh.com | RFC 4254 |
| agent | ssh-agent 协议的客户端，agent 转发 | draft-ietf-sshm-ssh-agent |
| SFTP | 版本 3，客户端与服务端，含 posix-rename、fsync、statvfs、limits 扩展 | draft-ietf-secsh-filexfer-02 |
| 终端 | 本地 raw 模式、窗口大小变化；服务端 PTY | — |
| FIDO | CTAP2 over HID：用设备签名 | CTAP 2.1 |
| GSSAPI | Kerberos 5 机制，从票据缓存与 keytab 开始，纯 Racket | RFC 4120、4121、3962、8009 |

不支持，且不提供开关：SSH 1、SHA-1 签名（ssh-rsa）、CBC、3DES、RC4、非 etm 的 MAC、group1/group14-sha1。代价：只会这些算法的旧设备连不上，报错信息列出双方的算法表。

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
8. **被杀的线程不能占住共享的东西。** 连接断开时，服务端会杀掉它的会话线程。因此：SFTP 的路径操作在不随会话结束的线程里逐个执行（一个 place 一把锁，不同 root 也共用，因为 root 可能重叠）；Kerberos 重放记录用不可变表加 CAS，不用锁；连接的 custodian 被关闭时，由另一个线程通知所有等待者。
9. **关闭的通道仍计数。** 对端用通道启动的程序、到目标的连接，在结束之前都计入 `max-channels`。客户端关闭带终端的会话时，挂断终端；不带终端的命令继续运行（与 sshd 相同）。到达上限时先等最多 1 秒再拒绝，因为对端看到通道关闭后可以立刻开下一个，而上一个的计数可能还没减。
10. **多步登录保留每一步的结果。** `#:further` 收到 `(方法 . info)` 的列表；多于一步时，会话的 info 就是这个列表，`ssh-serve` 对其中每一份限制都要求满足。同一把公钥只算一步。
11. **PIN 只发给一把安全密钥。** 需要 PIN 的密钥在拿到 PIN 之前不承认自己存在。插着多把有 PIN 的设备时，先让用户触碰选定一把，再把 PIN 发给它；只有一把时直接发，发错会消耗一次尝试次数。
12. **后量子签名密钥对齐 OpenSSH 主干。** 一份签名由 ML-DSA 与 Ed25519（或 ECDSA P-384）各签一次组成，两份都有效才算有效，所以只要其中一种没有被攻破就不能伪造。名称、字节布局、默认文件名都照 OpenSSH；默认次序上，混合类型排在同类（证书、普通主机密钥、用户密钥文件）的最前，也与主干相同，其余算法的次序是本库自己的。`ssh-mldsa44-ed25519` 自 10.6 起正式启用，`ssh-mldsa87-p384` 目前只在主干。证书名是 `<类型>-cert`，没有 `-v01@openssh.com`。不支持 10.4、10.5 的实验类型 `ssh-mldsa44-ed25519@openssh.com`：10.6 已废弃它，要求重新生成密钥。用混合密钥做 CA 时，10.6p2 起的 OpenSSH 默认接受，10.6p1 要设 `CASignatureAlgorithms`。混合密钥的两半在 `ssh-crypto` 接口上只是拼接的定长字节，SSH 的编码集中在 `key/util/composite.rkt`。默认生成的仍是 Ed25519，因为 10.6 之前的对端不认识新类型。
13. **策略可配置**：超时、窗口、包长上限、换密钥阈值、算法表、登录尝试次数、并发数都由上层传入，默认值写在配置结构里。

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
  - 与认识正式名称的 OpenSSH 互通：10.6p2（发行包，GPG 签名有效，SHA-256 9ae44872…ae29d5b）与主干（提交 2998435b，2026-12-21），在容器里从源码构建，全用 OpenSSH 的默认设置，三组（10.6p2 与主干的 `ssh-mldsa44-ed25519`、主干的 `ssh-mldsa87-p384`）共 58 项全过：双方的密钥文件互读（含口令加密）、`ssh-keygen -l/-y`；对方 CA 签的用户证书与主机证书（CA 默认即被接受）；对方 ssh 与 ssh-agent 登录本服务端；本客户端登录对方 sshd；没有已知主机时本客户端选混合主机密钥；10.6p2 不认识 `ssh-mldsa87-p384`，面对同时有它和 Ed25519 的本服务端时用 Ed25519。脚本没有入库。
  - 10.6p2 客户端的一个行为（主干没有）：服务端同时有 Ed25519 主机密钥和混合密钥的主机证书，而客户端只知道 Ed25519 密钥、不知道该 CA 时，它先选证书，然后报“主机密钥已变更”。连 OpenSSH 自己的 sshd 也一样。
  - `ssh-mldsa44-ed25519` 的登录：与 OpenSSH 10.5 双向互通 20 项，含主机与用户证书、CA、agent、加密的私钥文件。10.5 只有实验名称，所以用的是把名称改成实验名称的库副本；两者的字节构造相同。
- 与 MIT KDC、OpenSSH 9.6 的 gssapi-with-mic（双向，4 种加密类型）和 Dropbear 双向互通：`interop/`，需要 Docker，不随测试套件运行。
- FIDO：软件模拟的认证器；它签出的登录请求被系统 `sshd` 接受。

- Linux aarch64（Debian 12 容器，从源码构建）：全部测试、C 套件、FFI 表、`portlib.rktl` 通过；termios、ioctl、posix_spawn 的 47 个常量与布局对照过 C 头文件。
- 复审：三份独立复审共 30 条问题，全部已修，没有认证绕过。较重的几条：两个会话各建一个 SFTP 文件系统时可以逃出 root；断线可能让 SFTP 或 Kerberos 登录永久卡住；接受前就被复位的 TCP 连接泄漏描述符，并让端口转发停止。对应的回归测试主要在 `robust-test.rkt`。对这些修复又做了一轮独立复审，查出 9 条（8 条已复现，同样没有认证绕过），也已全部修掉；最重的一条是 PIN 会发给不相关的安全密钥，多次登录后把它锁死。这第二轮修复没有再做独立复审，依据是回归测试和 10 处变异检查（改回旧行为，测试都会失败）。

- 混合签名密钥的复审：一份独立复审，没有查出认证绕过，6 条问题（1 中 5 低）已全部修掉；修复本身没有再做独立复审，依据是回归测试和 8 处变异检查，其中 7 处被测试抓到。漏掉的一处是去掉签名总长检查：结果仍是拒绝，但 C 侧会越界读，普通测试看不出来。

未验证：`openssh-test.rkt` 里认识正式名称的 OpenSSH 才跑的用例（本机 OpenSSH 10.5 会跳过）；真实的 FIDO 设备（IOKit 与 hidraw 的收发只读过代码）；x86_64 Linux；Windows；BC。

## 7. 已知限制

- Windows：没有 Unix socket 与 PTY 组件；FIDO 需走 webauthn.dll，没有做。
- FIDO 只支持 CTAP2 设备，不支持只有 U2F 的旧设备。
- macOS 默认的 Kerberos 票据缓存（API: 类型）读不到，要用 `FILE:` 缓存。KDC 只从 krb5.conf 取，不查 DNS；只走 TCP；不转发票据。
- Kerberos 重放记录只在一个进程的一个 `ssh-serve` 里有效；几个进程共用一个 keytab 时互不知情。
- SFTP 的 `#:root` 限制防得住 SFTP 客户端，防不住本机上同时改动目录的其他程序。
- macOS 上 Unix socket 的等待队列满时，连接方得到 ECONNREFUSED，而不是等待。
- 服务端没有权限分离，也不切换用户（§3）。
