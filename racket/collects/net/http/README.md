# net/http：HTTP/1.1 与 WebSocket 服务端

2026-12-17 起草。分支 `feat/net-http`，从 v9.3-dev（`8728632262`，9.3.38）拉出；功能完整之后再合入 v9.3-dev，与 `feat/rkttls-quic` 的做法相同。

第一个使用方是 teamchat Hub：一个房间、消息、投递服务，作为驱动层应用使用本库。

设计原则（用户 2026-12-17 定）：灵活、可配置、通用、高性能、提供多层级接口。

## 0. 范围（用户 2026-12-17 定）

做：

| 方面 | 内容 | 依据 |
|---|---|---|
| HTTP/1.1 服务端 | 消息语法和消息体边界判定；keep-alive、pipelining、`Expect: 100-continue`、Upgrade | RFC 9110、RFC 9112 |
| 编解码 | 解析和生成两个方向都做，请求和响应都覆盖。客户端和以后的 HTTP/2 都能复用 | — |
| WebSocket 服务端 | 握手、帧、掩码、分片、控制帧、关闭握手、UTF-8 校验 | RFC 6455 |
| 传输 | 明文 TCP（`racket/tcp`）；TLS（`openssl/rkttls`）；任意一对 Racket 端口 | — |
| 对端可驱动的状态 | 每一项都有上限并且可以配置，全部列在 §5 | — |
| 可选模块 | 路由（方法加路径模式匹配）；静态文件（MIME、ETag、Last-Modified、Range） | — |

不做：
- HTTP/2：排在 v1 之后；
- HTTP/3：排在 v1 之后，见 §6；
- 客户端；
- permessage-deflate（RFC 7692）。

## 1. 结构（标准三层设计，与 net/quic 相同）

库只有两层，组装在应用里完成：

| 层 | 是什么 | 本库里 |
|---|---|---|
| util（计算层） | 纯数据和纯函数：不碰文件、进程、网络、线程、时钟、随机数、FFI、日志；没有模块级的可变状态；不读环境变量。函数内部可以有局部可变状态：每个连接的状态结构由函数创建，经参数传递 | 编解码、首部表、连接引擎、WebSocket 引擎、路由匹配 |
| component（组件层） | 有状态、有生命周期、和外界打交道：TCP、TLS、线程、计时、时钟、文件 | 传输层、监听循环和连接驱动、WebSocket 连接、静态文件 |
| driver（驱动层） | 组装组件，驱动生命周期；只存在于应用中 | 本库没有；由应用和测试自己组装 |

**接口**：调用方需要的一组操作，在 util 里声明成一个由过程组成的结构。组件导出构造函数，返回这个结构；使用方把它当作显式参数接收。规则：
- 没有全局注册表；
- 组件之间不互相 require，只通过接口值协作；
- util 不 require 组件；
- 配置是显式的结构，缺省值以常量导出。

模块：

| 模块 | util | component |
|---|---|---|
| `wire` | HTTP/1.1 的起始行、字段行、字段值语法、chunked 编解码、trailer；判定消息体边界（Content-Length 与 Transfer-Encoding 的优先级，以及防请求走私，RFC 9112 §6）；增量解析器（喂入字节，产出事件）和生成器 | — |
| `message` | 请求、响应、首部的数据类型。首部表：保持顺序，按名字查找时不区分大小写，支持多值。常用首部的解析：`Content-Type`、`Connection` 的 token、`Host`、`Upgrade` | — |
| `conn` | HTTP/1.1 服务端连接引擎，不做 I/O。状态包括读首部、读消息体、等待处理函数、写响应、协议升级、关闭。负责：keep-alive 和 pipelining 队列、100-continue、Upgrade 交接；超时只做判定（当前时间作为参数传入）；上限检查 | — |
| `ws` | 握手校验与 `Sec-WebSocket-Accept`（`racket/base` 的 `sha1-bytes` 加 base64）、帧编解码、掩码、分片重组、控制帧、关闭码、增量 UTF-8 校验；WebSocket 连接引擎，不做 I/O | — |
| `transport` | 接口 `http-transport`：读入到缓冲、写出、关闭写端、放弃连接、对端地址、TLS 信息、供事件循环和连接线程收发 TLS 记录的 `http-records`（H21、H22）；接口 `http-listener`：accept、关闭 | `tcp`：基于 `racket/tcp`。`rkttls`：基于 `rkttls-server-context` 和 `rkttls-wrap-server`。`rkttls-engine`（H7）：通过 §2 的 C2 直接驱动 TLS。`poll-set`（H19）：一个线程轮询和读取多个 TCP 连接 |
| `server` | 配置结构、处理函数协议、统计数据的结构 | 监听循环：总连接数上限、每个来源地址的上限、优雅停止、每个连接一个 custodian。连接驱动：一个连接一条线程，把 `conn` 引擎接到 transport 上。`serve-connection`：在任意一对端口上服务。`loop`（H19，可选）：一个线程回答多个连接的快速通道请求，明文和 TLS（H21）都可以 |
| `websocket` | — | WebSocket 连接：发送队列、接收用的 evt、ping 保活、关闭握手的超时。它从 `server` 的升级回调拿到 transport 接口值，不直接 require `server` |
| `route`（可选） | 方法加路径模式匹配：静态段、参数段、通配 | — |
| `fast`（可选，H13） | 快速通道：路由和响应头在编译期由宏展开；按请求字节的下标匹配路径，响应直接写进输出缓冲，不创建请求和响应对象。请求头扫描在 `wire/util/scan.rkt` | — |
| `static`（可选） | MIME 表、ETag 和 Last-Modified 比较、Range 解析 | 读文件并发送 |

**机器检查**：`structure-test`（在测试目录里）检查以下几点，做法与 `tests/net/quic/structure-test.rkt` 相同：
- `net/http` 目录里只有 `README.md` 和模块目录，模块目录里只有 `util/` 和 `component/`；
- util 是纯函数（按完全展开后的代码，看引用到的绑定来判断）；
- util 不 require 组件；
- 组件之间不互相 require；
- 库内没有驱动层；
- util 和组件都不读环境变量。

### 应用接口（各层都可以单独使用）

H8（2026-12-20）按 `module->exports` 和 `procedure-arity` 逐个核对过下面出现的名字、参数个数和关键字参数。

```racket
;; L3：应用（驱动层）负责组装
(define srv
  (make-http-server
   (make-http-server-config #:limits default-http-limits #:timeouts default-http-timeouts)
   #:listener (make-tcp-http-listener #:host "0.0.0.0" #:port 8080)
   ;; TLS：(make-rkttls-engine-http-listener (rkttls-server-context "chain.pem" "key.pem") #:port 8443)
   ;;      或 make-rkttls-http-listener（rkttls 端口接口，每个连接多两条线程，见「H7 的实现」）
   #:clock (make-system-http-clock)
   #:handler (lambda (req) (http-response 200 '((#"content-type" . #"text/plain")) #"ok"))))
(http-server-start! srv)
(http-server-stats srv)                ; 连接数、请求数、各类错误的计数
(http-server-stop! srv #:grace 5)      ; 停止接受新连接，等进行中的请求结束，最多等 5 秒

;; L2：在任意一对端口上服务（测试、管道、以后的 QUIC 流）
(http-serve-connection in out handler #:config cfg #:clock clk)

;; L1：连接引擎，不做 I/O，可以嵌进应用自己的事件循环（H2 已实现，见「H2 的实现」）
(define c (make-http1-server-conn cfg now))
(http1-conn-receive! c buf start end now)   ; -> (values 事件列表 next)；事件：request / body / request-end / body-error / error
(http1-conn-respond! c id 200 headers #:body #"ok")  ; 或 #:length n，或都不给（HTTP/1.1 用 chunked）
(http1-conn-send-body! c bytes start end)   ; 交给引擎一段响应体
(http1-conn-finish! c trailers)             ; 响应结束
(http1-conn-take-output! c)                 ; -> 待发送的字节
(http1-conn-write-output! c write)          ; 不复制：对每一段调用 (write bytes start end)，然后清空（H9）
(http1-conn-idle? c)                        ; 是否在两个请求之间（H9）
(http1-conn-next-deadline c now)            ; -> 下一个超时时刻（毫秒）；到时调用 http1-conn-timeout!

;; L0：编解码（H1 已实现，见下面「H1 的实现」）
(http1-parse-request-head buf start end limits)  ; -> (values head consumed)；不完整时 (values #f 0)；违规抛 exn:fail:http
(http1-write-response-head! byte-buf status headers)
(define p (make-http1-parser 'request limits))   ; 增量解析器，'response 用于客户端
(http1-parser-feed! p buf start end)             ; -> (values 事件列表 已用字节数)

;; WebSocket（H5 已实现，见「H5 的实现」）：处理函数返回 websocket-upgrade 的结果
(websocket-upgrade req (lambda (ws) ...) #:protocol choose #:config ws-cfg)
                                         ; 握手失败时是 426/400 的响应；否则 101，在连接线程里执行 (proc ws)
(websocket-send! ws "text")              ; 字符串发文本帧，bytes 发二进制帧；连接不在 open 状态时返回 #f
(sync (websocket-receive-evt ws))        ; -> ws-message，或者关闭后的 ws-closed（一直就绪）
(websocket-close! ws #:code 1000 #:reason "bye")
(sync (websocket-closed-evt ws))         ; 关闭握手结束 -> ws-closed
```

**处理函数协议**：
- 参数是请求对象，消息体通过端口或读取过程取得。
- 返回值三选一：
  - 一个响应：消息体可以是 bytes、字符串、端口，或一个受流控约束的生产过程；
  - `(http-upgrade proc)`：交出连接，WebSocket 走这条路；
  - 抛出异常：回 500，并通过日志接口记录。
- 同一个连接上 pipelining 的请求按顺序处理（HTTP/1.1 要求响应按请求顺序返回）。

**便利入口 `net/http-server.rkt`**（用户 2026-12-17 定）：
- 位置：在 `net/http` 目录之外，路径是 `racket/collects/net/http-server.rkt`，与现有的 `net/http-client.rkt` 并列，随 Racket 核心发行。
- 作用：它是一个驱动层模块，用缺省组件组装好常见用法（明文或 TLS 监听、缺省配置、系统时钟、可选的路由和 WebSocket 升级），一个调用就能启动服务器。
- 约束：
  - 它只组装 `net/http` 导出的接口，不加新的协议逻辑；
  - 需要定制的应用直接使用 L0 到 L3；
  - `structure-test` 对这个文件只检查一项：它 require 的只有 `net/http` 的模块（以及 `racket/base`、`racket/lazy-require`）。

```racket
(require net/http-server)
(define srv (http-serve #:port 8443 #:tls (rkttls-server-context "chain.pem" "key.pem")
                        #:routes (list (route 'GET "/v1/me" me)    ; (me req params)
                                       (route 'GET "/assets/*path" (make-static-handler "public")))
                        #:handler handler                          ; 路由都不匹配时；缺省回 404
                        #:websocket (list (cons "/v1/link" link))  ; (link req ws)
                        #:limits default-http-limits))
(http-server-stop! srv #:grace 5)
```

快速通道（H13，见「H13 的实现」）：

```racket
(define-response-head ok 200 ([#"Content-Type" #"text/plain"]))   ; 编译期检查并拼成一个 bytes
(http-serve #:port 8080
            #:fast (fast-router
                    [GET "/health" (lambda (v out) (fast-respond! out v ok #"ok"))]
                    [GET "/b/:n" (lambda (v out s e)   ; s、e：参数段在 (fast-request-bytes v) 里的下标
                                   (and (range=? (fast-request-bytes v) s e #"1") (fast-respond! out v ok #"x")))])
            #:routes routes)   ; 快速通道不接的请求走这里
```

`#:websocket` 里的路径直接升级，不做检查。需要先检查请求（鉴权、`Origin`、子协议）的应用在 `#:handler` 里自己调用 `websocket-upgrade`。

### H1 的实现（2026-12-17）

文件：

| 模块 | 文件 | 内容 |
|---|---|---|
| `message` | `syntax.rkt` | 字符类（256 字节查表）、token、字段值、OWS、逗号列表、十进制和十六进制数、quoted-string、ASCII 大小写 |
| | `headers.rkt` | 首部表：不可变，保序，按小写键查找，同名多值；构造和更新时检查名字是 token、值里没有 CR、LF、NUL 等控制字符 |
| | `message.rkt` | `http-request-head`、`http-response-head`；请求目标的四种形式；路径和查询；`Connection` 与持久连接；`Expect`；`Upgrade`；`Host`；`Content-Type` |
| | `date.rkt` | HTTP-date：秒数转 IMF-fixdate；三种格式解析回秒数 |
| | `status.rkt` | 状态码的原因短语；某个方法和状态的响应有没有内容 |
| `wire` | `error.rkt` | `exn:fail:http`：`status` 是关闭前要回的状态码，`kind` 是原因符号 |
| | `limits.rkt` | `http-limits`、`make-http-limits`、`default-http-limits`（§5 中尺寸和数量的部分） |
| | `buffer.rkt` | 可增长、可复用的字节缓冲，写出函数往里追加 |
| | `framing.rkt` | 判定消息体边界（RFC 9112 §6.3） |
| | `head-build.rkt` | 一遍扫描构建整个请求头（H24） |
| | `parser.rkt` | 增量解析器（请求和响应两种角色）；L0 的 `http1-parse-request-head`、`http1-parse-response-head` |
| | `writer.rkt` | 起始行、字段段、chunk、最后一个 chunk 和 trailer |

解析器的行为：
- 每次 `feed` 在两个位置返回：一是有内容的消息读完头之后，调用方可以先看头、按请求调整消息体上限、决定是否回 100；二是消息结束之后，后面 pipelining 的请求或 Upgrade 之后的字节留给调用方。
- 头部不完整时，只把最后一个不完整的行复制到连接自己的缓冲里，完整的行直接从调用方的缓冲解析。
- Content-Length 超过上限时，在读完头之后的下一次 `feed` 报 413，不等内容到达。
- 出错后解析器保持失败状态，之后每次调用都抛同一个异常。

在 RFC 9112 允许接收方自选的地方，一律取严格的做法（两个解析器对同一条消息理解不同就是请求走私，§11.2）：

| 情况 | 处理 | 依据 |
|---|---|---|
| 行尾只有 LF，或行内有单独的 CR | 400 | §2.2 |
| 请求行各部分之间不是恰好一个 SP | 400 | §3 |
| 字段名和冒号之间有空白 | 400 | §5.1 |
| obs-fold | 请求：400；响应：换成一个 SP | §5.2 |
| 字段值里有控制字符（HTAB 除外） | 400 | §5.5 |
| 同时有 Transfer-Encoding 和 Content-Length | 400 | §6.1 允许拒绝 |
| HTTP/1.0 请求带 Transfer-Encoding | 400 | §6.1 |
| chunked 不是最后一个编码，出现不止一次，或带参数（`chunked;q=1`） | 400 | §6.3、§7 |
| chunked 以外的传输编码 | 501 | §6.1 |
| 多个 Content-Length 值不同 | 400；值相同时当作一个值 | RFC 9110 §8.6 |
| HTTP/1.1 请求没有 Host，或有多个 Host | 400 | §3.2 |
| 请求行前的空行 | 跳过，总字节数受请求行上限约束 | §2.2 |
| HTTP/1.x（x>1） | 当作 1.1；主版本不是 1：505 | RFC 9110 §2.5 |

### H2 的实现（2026-12-17）

文件：`conn/util/config.rkt`（`http-timeouts`、`http-conn-config`，含按请求决定消息体上限的过程）；`conn/util/conn.rkt`（引擎）。

输入：
- `receive!` 返回事件和 `next`（buf 里已用字节之后的位置）；没用的字节留在调用方，等回答了请求之后再交给引擎。
- 在消息边界停止读取的情况：未回答的请求数达到 pipelining 上限；最后一个请求不保持连接；最后一个请求可能切换协议（HTTP/1.1 的 Upgrade，或 CONNECT），这时后面的字节要等回答：101（或对 CONNECT 的 2xx）就属于新协议，否则继续按 HTTP 解析；已要求优雅停止。
- 请求头出错或超时（`http-conn-error`）：引擎在前面的响应都发出之后自己回答该状态码并关闭；状态为 `#f` 时不回答直接关闭（空闲超时、头没收完输入就结束）。
- Content-Length 超过该请求的上限：在把请求交给应用之前回 413。
- 消息体出错（`http-conn-body-error`：超上限、chunk 格式错、空闲超时、输入结束）：交给应用处理，这个请求的响应之后关闭连接。与错误同一次 `feed` 解析出的消息体不再交出。

输出：
- 响应按请求顺序，只能回答最早的未回答请求（`id`），否则抛合同错误。
- 响应开始前先检查全部参数；被拒绝的调用不在输出里留下字节。已开始的响应在输出被取走之前可以用 `http1-conn-retract!` 整个收回，驱动用它把失败的响应换成 500。
- 引擎决定 framing，调用方不得自己设 Content-Length 或 Transfer-Encoding：`#:body` 或 `#:length` 用 Content-Length；否则 HTTP/1.1 请求用 chunked，HTTP/1.0 发到关闭为止。HEAD、1xx、204、304 不发内容，给的数据丢弃；HEAD 和 304 给了长度时写 Content-Length。
- 下列情况响应带 `Connection: close`，发完关闭：请求不保持连接；调用方设了 close；内容发到关闭为止；响应开始时请求的消息体没收完（剩余部分不读也不丢弃）；输入已结束、出错或正在优雅停止时的最后一个响应。HTTP/1.0 保持连接时带 `Connection: keep-alive`。
- `take-output!` 之后，`'closing` 变成 `'closed`：把取出的字节写完就关闭。

时间（毫秒，调用方传入）：
- 新连接没有收到任何字节：按读首部超时（10 s）关闭，不回答。
- 收到头的第一个字节起：读首部超时，到时回 408。
- 读消息体：每收到一个字节重新计时（30 s），到时请求的消息体失败（408）。请求带 `Expect: 100-continue`、还没发 100 且响应还没开始时不计时。只累计处理函数等内容的时间：每次开始等待时，驱动用 `http1-conn-content-wanted!` 告诉引擎上一次等待何时结束，两次等待之间的时间不算。处理函数放弃的等待（例如 `(sync/timeout 1 port)` 返回 `#f`）照样累计，所以反复这样等待的处理函数仍会在对端停滞时得到 408。不等待的探查（`read-bytes-avail!*`、`byte-ready?`、超时为 0 的 `sync/timeout`）不累计：只用它们轮询的处理函数要自己限制总时间。处理函数的几个线程同时用这个端口时，只要有一个在等就累计；另一个线程的探查不影响它。
- 所有请求都已回答且没有缓冲的输入：keep-alive 空闲超时（60 s），到时直接关闭。
- 应用正在处理请求时不计时；写超时由连接驱动负责。这时下一个请求的头可能已经收到一半，它的读首部超时从最后一个响应结束时算。
- 100 Continue 只在调用方调用 `http1-conn-continue!` 时发出（一般是处理函数第一次读消息体时）。

### H3 的实现（2026-12-19）

文件（`ws/util/`）：
- `utf8.rkt`：增量 UTF-8 校验。状态是一个 fixnum（还差几个续字节，以及下一个字节的范围），逐段喂入，遇到第一个非法字节立即报告。拒绝超长编码、代理项（U+D800–DFFF）、超过 U+10FFFF 的码点。
- `frame.rkt`：帧头解析（头不完整时不消费）、掩码（可从任意偏移开始）、写帧（长度取最短形式）、关闭帧的负载与关闭码。
- `handshake.rkt`：校验升级请求，算 `Sec-WebSocket-Accept`，生成 101 的字段；也生成客户端请求的字段（测试和以后的客户端用）。
- `config.rkt`：`ws-config`（§5 的上限与计时，加上发送分片大小、文本按字符串或 bytes 交付）。
- `conn.rkt`：连接引擎，服务端和客户端两种角色。客户端的掩码 key 由调用方传入一个过程生成，util 不碰随机数。

握手（RFC 6455 §4.2.1）：

| 条件 | 回答 |
|---|---|
| 没有 `Upgrade: websocket` | 426，带 `Upgrade: websocket` |
| 方法不是 GET；版本不是 HTTP/1.1；`Connection` 没有 upgrade | 400 |
| `Sec-WebSocket-Version` 不是恰好一个 13 | 426，带 `Sec-WebSocket-Version: 13` |
| `Sec-WebSocket-Key` 不是恰好一个、不是 16 字节的 base64（22 个字符加 `==`，第 22 个字符的低 4 位为 0） | 400 |

子协议由应用从请求给出的列表里选，不在列表里是合同错误。扩展一律不接受（不回 `Sec-WebSocket-Extensions`）。`Origin` 交给应用判断。

引擎收帧时的检查，违反就失败连接（§7.1.7）：发出带关闭码的 Close（已发过 Close 就不再发），状态变成 `'closed`，事件 `ws-closed` 的 `clean?` 为 `#f`：

| 情况 | 关闭码 |
|---|---|
| RSV 位不为 0；保留的操作码；客户端发来未加掩码的帧、服务端发来加了掩码的帧；控制帧分片或超过 125 字节；消息外的续帧、消息内的新数据帧；64 位长度的最高位为 1；Close 负载为 1 字节、关闭码不允许 | 1002 |
| 文本不是 UTF-8（逐段检查，不等整条消息收完）；文本在字符中间结束；Close 的原因不是 UTF-8 | 1007 |
| 单帧超过 `max-frame`；消息累计超过 `max-message`；分片数超过 `max-fragments`（收到帧头就判断，不等负载） | 1009 |

关闭：收到对端的 Close 时，用同一个关闭码回 Close（对端没给码就回空负载），状态 `'closed`，由服务端先关 TCP（§7.1.1）。自己发起 `ws-conn-close!` 后状态 `'closing`：仍然交出收到的消息，不回 ping，不再发数据帧；收到对端 Close 或关闭超时后 `'closed`。输入提前结束：1006。

计时（毫秒，调用方传入）：收不到任何数据满 `ping-interval`（30 s）发一个 ping；满 `idle-timeout`（90 s）放弃连接（1006，不发 Close）。任何收到的帧都算有数据，所以回 pong 的对端不会被断开。发出 Close 后 `close-timeout`（5 s）内没收到对端的 Close：1006。

内存：一条大消息用过的接收缓冲和发送缓冲超过 64 KiB 时，用完就换成小的，空闲连接不保留最大那条消息的内存。

### H4 的实现（2026-12-17）

文件：
- `transport/util/interface.rkt`：`http-transport`（端口、`close`、`abandon`、对端地址、TLS 信息）、`http-pending-connection`（`start` 在连接线程里执行，TLS 握手在这里做）、`http-listener`（`accept-evt`、`close`、`port`）。
- `transport/component/tcp.rkt`：`make-tcp-http-listener`。输出端口不缓冲；Racket 在这种模式下不设 TCP_NODELAY，一个响应分几次小写入时，后面的写可能等对端的延迟 ACK（Linux 上约 40 ms）。两个 TLS 传输不受影响：它们绕过端口缓冲写，保留缺省模式和 TCP_NODELAY。正常关闭先关写端，再读掉对端还在发的数据（最多 `#:linger` 秒、`#:linger-bytes` 字节，缺省 1 s、256 KiB；`http-serve` 从服务器配置取这两个值，两个 TLS 监听器有同样的参数）后关读端，避免带着未读输入关闭 socket 触发 RST、对端丢掉还没读的响应（RFC 9112 §9.6）。
- `transport/component/rkttls.rkt`：`make-rkttls-http-listener`，握手超时 10 s；`tls` 信息含 `alpn`、`cipher`、`group`、`resumed?`。正常关闭等 rkttls 的线程把剩下的记录全部写进 TCP；TCP 连续 `#:write-timeout`（30 s）不收任何字节才放弃。两个 TLS 监听器的 `#:write-timeout` 与服务器配置里的写超时（`http-timeouts-write`）相互独立，自己组装时要传同一个值；`http-serve` 对它用的监听器已经这样做。
- `server/util/config.rkt`、`message.rkt`、`stats.rkt`：`http-server-config`、`http-clock`；`http-request`、`http-response`（内容为 bytes、字符串、输入端口、`(send) -> any` 过程或 `#f`）、`http-upgrade`；`http-stats`。
- `server/component/clock.rkt`：单调时钟；Date 按秒缓存。
- `server/component/server.rkt`：接受循环和连接驱动；`http-serve-connection`（L2，在当前线程里服务一对端口）。

接受循环：
- 同时连接数达到 `connections` 时停止接受，连接结束后继续；同一地址超过 `connections-per-address` 的连接在接受时关闭，计入 `rejected`。
- 每个连接一个 custodian，套接字、TLS 线程和处理函数建的东西都归它，连接结束时整体关闭。`tcp-accept-evt` 接受的端口归创建事件时的 custodian，所以监听器的 `accept-evt` 用 `guard-evt` 在每次 sync 时创建它。
- 不管连接怎样结束，套接字都关闭，名额（`connections`、`connections-per-address`、统计的 `active`）都归还：
  - 连接线程自己结束，包括被 break 或驱动内部出错：线程关闭连接的 custodian，再归还名额。
  - 连接线程被杀（处理函数或它建的线程调用 `kill-thread`，或关闭 `current-custodian`）：`dynamic-wind` 的后置过程不执行。接受循环（停止期间是 `http-server-stop!`）每 `#:sweep-interval`（1 s）检查一次已死的线程，替它做这两件事。没有连接时不检查。
  - 宽限期后被 `http-server-stop!` 关掉：由 `http-server-stop!` 归还，在处理函数里、或在处理函数建的线程里调用它也一样：停止过程在建服务器时的 custodian 的线程里运行，调用者只是等它结束；调用者被杀或被 break 不会让停止中断。
- 打开的连接记在一个不可变结构里，用 `box-cas!` 替换，没有锁；线程在任何位置被杀都不会留下没释放的锁或改了一半的计数。
- 事件循环里的连接（H19、H20）没有线程，检查已死的线程时跳过它：连接的空闲槽记着它已经进了循环。处理函数里的 `current-custodian` 是连接的 custodian，应用代码可以在连接进入循环之后关闭它。这时套接字关闭，名额由下一次检查归还；描述符编号可能已经分给新连接，所以循环每次按编号使用套接字之前，先看连接的输入端口是否已关闭（`loop.rkt` 的 `closed?`）。同一批新进循环的连接里可能既有已关闭的、又有拿到它描述符的新连接：只有打开的连接才把表里同一编号的连接当作已关闭的旧连接释放（`add!`），已关闭的连接不动表，所以结果与这一批的处理顺序无关。单个循环里“看”和“用”在一个原子段里完成（`if-open`），中间没有别的线程运行；并行循环在两者之间仍有一个很短的间隙，没有消除。
- 循环调用路由过程时用连接线程的 parameterization（`call-with-parameterization`，连接进循环前取下），所以 `current-custodian` 是这个连接的 custodian，其他参数也与连接线程里相同：路由过程建的线程、端口随该连接结束。路由过程关闭它时只有这个连接结束；关闭之后路由过程返回，循环照常继续。接受循环每 `#:sweep-interval` 检查一次（`http-loop-check!`）：连续两次检查看到同一次路由调用（同一连接、之前答过的请求数相同）在已关闭的连接上还没返回，就当作它不会返回，杀掉循环线程，再按「循环线程结束」处理。所以关闭后还要运行一个到两个检查间隔以上的路由过程会被当作不返回。
- 路由过程在循环里调用 `(kill-thread (current-thread))` 时，因为当前 custodian 是连接的、不管理循环线程，`kill-thread` 抛 `exn:fail:contract`，按路由失败处理：该连接收到 500 并关闭（在连接线程里是不发响应直接关闭）。
- 循环线程在停止之前结束（管理它的 custodian 下的代码对它调用 `kill-thread`，或路由之外的代码抛异常）：看管它的普通线程（`loop.rkt` 的 `keep-loop`）关闭正在服务的那个连接，把其余连接交给各自的线程，`#:loop-restart`（1 s）之后启动新的循环。这段时间里连接都在线程里服务，之后按 `#:event-loop` 的条件再进循环。
- 快速通道的路由过程对一个请求只调用一次：在循环里拒绝的请求，移交给线程后直接走普通路径。
- 测试在 `server-cleanup-test.rkt`：三种传输层，加上 TCP 的单个循环和 2 个并行循环，各跑每种结束方式，检查名额归还、进程的描述符数回到原值。进了循环的连接另见 `loop-test.rkt`。

连接驱动：
- 处理函数在连接线程里执行。请求内容是一个输入端口：没有数据时返回一个事件（自定义端口不能阻塞），事件就绪时读传输层、喂给引擎；第一次读时按需发 100 Continue。处理函数不读内容就回答时，引擎回 `Connection: close`。
- 处理函数抛 `exn:fail:http` 且状态是 4xx 或 5xx 时用其状态码回答；其他状态、其他异常、抛出的非异常值和非响应返回值回 500，记日志（缺省 logger 主题 `'http-server`）。
- 响应的任何部分都还没有发出时，失败一律回 500：不合法的原因短语、`body-limit` 过程抛异常、内容过程或端口在给出足够数据之前失败、`send` 的范围不在 bytes 之内、内容比 `#:length` 长或短、对 GET 用 101 以外的状态升级。已经发出一部分之后，记日志并结束连接。日志过程自己抛异常不影响连接。break 不捕获，结束连接。
- 服务器通过 `attempt`（`wire/util/error.rkt`）调用应用的过程：处理函数、内容、`body-limit`、日志、时钟的日期、升级过程、快速通道的路由。跳到缺省的续延提示（`abort-current-continuation` 加 `default-continuation-prompt-tag`，或 `error-escape-handler`）和抛异常同样算失败；处理函数在自己的提示里运行，失败由围住全部请求的那一个 `attempt` 接住（H24 第二批）；没有这条规则时它会结束连接线程，在事件循环里会结束整个循环。日志里失败的文字由 `raised-text` 生成：抛出的值不是异常时，打印它也要运行应用的过程，同样可能失败。处理函数杀掉自己的线程或关闭连接的 custodian 时没有线程可以回答，连接直接关闭。
- 内容过程给 `send` 的参数在加入输出之前检查。写出时的 `exn:fail` 一律当作连接断开，不记日志，所以应用的错误不能留到那时才出现。
- 时钟的日期过程抛异常或给出不合法的值时，响应照常发出，只是没有 Date；记一条错误日志，计入 `clock`。普通路径、快速通道和事件循环都一样（`make-ctx`）。
- 写用 `write-bytes-avail-evt`，每次等待不超过写超时（30 s）；超时放弃连接，计入 `write-timeout`。这个超时只限制没有进展的时间；对端每次收一点时，用 `#:write-rate`（字节/s，缺省不限）规定最低速率。
- 后面已有 pipelined 请求时，响应留在输出缓冲里，和后面的一起写。上限见「待发送的输出」。两种情况先发出再调用下一个处理函数：下一个请求的内容还没有收全（对端可能等前一个响应才发剩下的内容）；配置了 `#:hold-responses? #f`。缺省时，内容已经收全的后一个请求处理多久，前一个响应就晚多久发出。
- 读传输层时的 `exn:fail` 当作输入结束，包括在等待输入时抛出的（自定义端口）；不记日志。处理函数等请求内容时也一样：TCP 端口和文件端口之外的端口（sync 时可能运行应用代码）由一个线程去等，等的时候抛出的异常记为输入结束，处理函数看到的是内容不完整（400），不是端口的异常。TLS engine 传输层先发出 alert，再抛异常。
- Upgrade：写出 101 之后把传输层和已读未用的字节交给 `http-upgrade` 的过程。

停止：`http-server-stop!` 停止接受、关闭监听，空闲连接立即关闭，正在处理的请求回答后带 `Connection: close` 关闭；宽限期（缺省 5 s；负数等于 0）后关闭剩下的连接。`http-serve-connection` 的 `#:stop-evt` 就绪过一次就算停止，不要求之后保持就绪，所以可以直接传信号量。

### H5 的实现（2026-12-20）

文件：
- `websocket/component/websocket.rkt`：WebSocket 连接组件，在 H3 的引擎上加 I/O。
  - `start-websocket t leftover #:role`：在一个握手已完成的 `http-transport` 上运行；服务端和客户端两种角色，客户端的掩码 key 缺省用 `crypto-random-bytes`。
  - `websocket-upgrade req proc`：处理函数的返回值。握手不合格时是 426/400 的 `http-response`；合格时是 `http-upgrade`，在连接线程里执行 `(proc ws)`。`#:protocol` 可以是固定值或从客户端列表里选的过程；`#:headers` 加到 101 里。
  - 发送 `websocket-send!`、`websocket-ping!`、`websocket-close!`；接收 `websocket-receive-evt`；`websocket-closed-evt`、`websocket-buffered-amount`、`websocket-state`。
- `racket/collects/net/http-server.rkt`：便利入口 `http-serve`，并重新导出处理函数和 WebSocket 要用的名字。openssl 只在给了 `#:tls` 时才加载（`lazy-require`）。
- 测试：`websocket-test.rkt`；`interop-test.rkt` 增加 Node WebSocket 客户端（`interop/node-ws-client.mjs`）；`autobahn/`（见下）。

连接组件：
- 一个连接一条 pump 线程，独占传输层的读写；其他线程发送、关闭都经过一把锁操作引擎，接收从接收队列取（不持锁）。pump 每轮 sync 一次：输入（接收队列有空位时）、写出、引擎的下一个计时、发送方的通知、服务器停止。
- 多次发送排进引擎的输出缓冲，pump 一次写出。
- 发送背压：排队未写的字节超过 `#:send-buffer`（1 MiB）时，`websocket-send!` 等到降下来再排。连接不在 open 状态时返回 `#f`，不抛异常（广播时对端随时可能关闭）。
- break：break 可以中断发送前对空位的等待；此后整条消息在关闭 break 的状态下排入输出，不会只发出半个帧。等锁也在关闭 break 的状态下进行，持锁时间只有一次引擎操作（与 TLS、QUIC 的锁相同）。接收队列本身是事件，取走消息是选中事件的一部分，被 break 或被杀的接收线程不会使队列与通知不一致；配合 `sync/enable-break` 使用时，break 与取到消息只发生其一。
- 被杀的线程：锁是 `openssl/private/kill-safe-lock.rkt` 的可接管锁。线程在改动引擎时被杀，输出里可能留有半个帧，所以下一个取得锁的线程结束这条连接：不再发送，放弃传输层，`ws-closed` 为 1006，原因为 `a thread was killed while it used the connection`。改动引擎的线程从取锁前到放锁后登记在连接上，pump 同时等它们的死亡，所以没有别的线程再用这条连接、对端也不发数据时，连接同样立即结束；之后的 `websocket-send!` 返回 `#f`。只读操作（`websocket-state`、`websocket-buffered-amount`）中被杀不影响连接。
- 锁的交接：一个线程连续发送时，等锁超过 1 ms 的线程在下一次释放时直接得到锁；不到 1 ms 时锁空出来，唤醒最早的等待者去取，刚释放的线程也可以再取。每次释放都交接会使两个忙线程的每次取锁都换一次线程。1 ms 是参数 `current-kill-safe-lock-hand-over-ms`（`openssl/private/kill-safe-lock`，非负实数，0 = 每次释放都交接）在 `start-websocket` 时的值（`websocket-upgrade` 在连接线程里调用它）。TLS 连接与 QUIC 端点的锁同样在建立时读这个参数。
- 接收背压：队列里有 `#:queue`（64）条消息时 pump 不再读。一次读入的数据可能含多条消息，所以队列长度可以超过这个值，最多再多一个读缓冲（16 KiB）里的消息。应用超过 idle-timeout 不取消息，连接按 1006 断开。
- 写超时：输出连续 `#:write-timeout`（30 s）没有进展，放弃连接（`abandon`），1006。
- 结束：引擎关闭并且输出写完，pump 结束。服务端角色由服务器关 TCP（RFC 6455 §7.1.1：服务端先关）；客户端角色等服务端关闭，最多等 close-timeout。
- `ws-closed` 在接收队列里排在所有消息之后，取到后一直就绪。pump 被 custodian 关掉时，接收先交出已收到的消息，然后和 `websocket-closed-evt` 一样返回 1006，不会一直等。
- `websocket-upgrade` 的 `proc` 返回时发 Close 1000，抛异常（包括 `(raise #f)` 等不是异常的值）时发 1011 再把它交给服务器记日志；等关闭握手结束才返回。服务器停止时，打开的 WebSocket 收到 Close 1001。

对前面阶段的改动：
- H3：引擎增加 `ws-conn-output-length`。
- H4，`server`：`http-upgrade` 的过程接受第三个参数时，服务器传入停止事件。
- H4，`rkttls` 传输层的关闭（缺陷修复）：原来关闭输出端口后立即返回，服务器随即关闭连接的 custodian；关闭输出只是把最后的 TLS 记录交给 rkttls 的 sender 线程，custodian 一关，这些记录没发出去。表现为 Node 的 wss 客户端收不到服务端回的 Close（1006）。现在关闭输出后与 TCP 一样读掉对端的数据直到结束（最多 1 s、256 KiB），对端发来 close_notify 或 FIN 说明它已经收到前面的记录。

Autobahn|Testsuite（`pkgs/net-test/tests/net/http/autobahn/`）：
- 官方镜像只有 amd64。`Dockerfile` 按上游的 Dockerfile 在本机架构构建：基础镜像 `pypy:2-7-bullseye`，Python 2 包的版本与上游相同，套件从 PyPI 安装（`autobahntestsuite==25.10.1`）。
- `run.sh 报告目录`：启动 `echo-server.rkt`（上限放大到 64 MiB、1000 万个分片，第 9 节的大消息用例测吞吐而不是测上限），运行 fuzzingclient，`summary.rkt` 汇总，有 FAILED 时退出码为 1。
- 2026-12-20 在 macOS arm64 上原生运行，301 个用例（不含 12.x、13.x 压缩用例），用例耗时合计 12.3 s：

| 结果 | 个数 | 用例 |
|---|---|---|
| OK | 291 | — |
| NON-STRICT | 7 | 3.2、3.3、4.1.3、4.1.4、4.2.3、4.2.4、5.15 |
| INFORMATIONAL | 3 | 7.1.6、7.13.1、7.13.2 |
| FAILED | 0 | — |

- NON-STRICT 的 7 个用例都是先发一条合法消息、再发一个违规帧，并且两者在同一次读入里。引擎读到违规帧立即失败连接（§7.1.7），这时应用线程还没回显前一条消息（报告里 `received` 为空）。Autobahn 把这种结果列为可接受。
- INFORMATIONAL：7.1.6 是 Close 先于 256 KiB 消息的回显处理完；7.13.x 是关闭码 5000 和 65536，协议没有规定行为。

### H6 的实现（2026-12-20）

文件：
- `route/util/route.rkt`：`route`、`make-router`、`router-match`、`router->handler`、`http-path-segments`。
- `route/util/tree.rkt`：路由和路由树的结构；`route/util/plain-match.rkt`：在请求目标的字节上直接匹配（H24 第二批）。
- `static/util/static.rkt`：`default-mime-types`、`mime-type-for`、`static-etag`、`parse-entity-tags`、`parse-byte-ranges`、`make-static-plan`。
- `static/component/static.rkt`：`make-static-handler`。
- `net/http-server.rkt`：`http-serve` 增加 `#:routes`，并导出 `route`、`make-router`、`router->handler`、`make-static-handler`。
- 测试：`route-test.rkt` 5 项，`static-test.rkt` 9 项（静态文件部分经 TCP，客户端是 Racket 自带的 `net/http-client`）。

路由：
- 模式由 `/` 分段：字面段按百分号解码后比较；`:name` 匹配一段；`*name` 只能在最后，匹配剩下的一段或多段（`/f/*p` 匹配 `/f/`，p 为 `""`；不匹配 `/f`），按 `/` 连起来。`/a` 和 `/a/` 不同。
- 处理函数是 `(req params)`，params 是符号到字符串（解码后的 UTF-8）的不可变 hasheq。
- 优先级：每一层先字面段、再 `:` 段、最后 `*` 段，深度优先，走不通会回退。在所有匹配路径的路由里，取第一个接受该方法的；没有 HEAD 路由时 HEAD 用 GET 路由。
- 路径有路由匹配但方法不对：405，`Allow` 列出方法（有 GET 时加上 HEAD）。没有路由匹配：交给 not-found 处理函数（缺省 404；`http-serve` 里是 `#:handler`）。百分号转义不合法或参数不是 UTF-8：400。

静态文件：
- 判定顺序按 RFC 9110 §13.2.2：If-Match（强比较），没有它时才看 If-Unmodified-Since，不满足 412；If-None-Match（弱比较），GET/HEAD 得 304，没有它时才看 If-Modified-Since；然后只有 GET 处理 Range，带 If-Range 时要求强 ETag 相等或日期与 Last-Modified 相等。解析不了的 If-Match / If-None-Match 当作没有任何匹配，但仍然让对应的日期字段失效。
- Range：一个可满足的范围得 206 和 `Content-Range`；全部不可满足得 416 和 `bytes */size`；多个范围或解析不了时回整个文件 200（RFC 9110 §14.2 允许忽略 Range，不做 multipart/byteranges）。
- ETag 是强校验值，由修改时间和大小组成（与 nginx 相同）。
- 路径段：空段（最后一段除外）、`.`、`..`、以 `.` 开头（除非 `#:dotfiles? #t`）、含 NUL 或 `/`（Windows 上还有 `\` 和 `:`）的，一律 404；解析符号链接之后不在根目录下的文件也是 404，除非 `#:outside-links? #t`。
- 目录：请求路径不以 `/` 结尾时 301 到加 `/` 的路径（保留查询串）；以 `/` 结尾时按 `#:index`（缺省 `index.html`）找文件，找不到 404，不列目录。
- 发送：内容是一个限长的文件输入端口，服务器读完后关闭；文件在取属性和读取之间变了大小时，服务器的 Content-Length 检查结束连接。

对前面阶段的改动（H4，缺陷修复）：`(http-response 304 '() #f)` 原来发出 `Content-Length: 0`。RFC 9110 §8.6 只允许 304 带与 200 响应相同的长度，0 会让缓存更新出错误的长度。现在 body 为 `#f` 且响应不带内容（HEAD、304、204）时，只在给了 `#:length` 时发 Content-Length；HEAD 的静态文件响应用它给出文件长度。

### H7 的实现（2026-12-20）

文件：
- `pkgs/net-test/tests/net/http/bench/`：`loadgen.go`（压测程序，只用 Go 标准库）、`goserver.go`（Go `net/http` 对照）、`node-server.mjs`（Node `http` 对照）、`racket-server.rkt`、`run.rkt`（依次启动各服务端、跑各场景、用 `ps` 取 CPU 和 RSS，写 `.rktd` 报告）；诊断用：`stats-server.rkt`（每个请求的 CPU、GC 和线程切换次数）、`micro.rkt`（不经网络，内存端口上的 pipelining）、`idle-floor.rkt`（只用 `racket/tcp` 的空闲连接，缺陷 4）。
- `openssl/rkttls.rkt`（C2）：公开 engine 接口：`rkttls-engine?`、`rkttls-engine-client`、`rkttls-engine-server`、`rkttls-engine-handshake!`、`rkttls-engine-input!`、`rkttls-engine-input-eof!`、`rkttls-engine-output!`、`rkttls-engine-output-pending`、`rkttls-engine-read!`、`rkttls-engine-write!`、`rkttls-engine-shutdown!`、`rkttls-engine-free!`、`rkttls-engine-info`；供事件循环借用 engine 的 `rkttls-engine-lend!`、`rkttls-engine-return!`、`rkttls-records-open!`、`rkttls-records-seal!`、`rkttls-records-input-limit`、`rkttls-records-open-room`（H21）。端口接口和 engine 接口共用 `new-conn`、`record-info!`、`conn->info`。
- `transport/component/rkttls-engine.rkt`：`make-rkttls-engine-http-listener`、`rkttls-engine-ports`。握手在连接线程里做；之后由使用端口的线程直接加解密，不用另外的线程和 pipe。`net/http-server.rkt` 的 `#:tls` 改用它；`make-rkttls-http-listener`（端口接口）保留。
- 热路径：状态行按状态码缓存（`wire/util/writer.rkt`）；字段名转小写只扫描一遍（`message/util/syntax.rkt`）；路径按 `/` 手工切分，不用 `regexp-split`（`route/util/route.rkt`）；`Connection: close` 只查一次，队列末项不用 `reverse`（`conn/util/conn.rkt`）；连接线程的停止 evt 每个连接只造一次，等待改用 `sync/timeout`；没有内容的请求用空的 bytes 端口（`server/component/server.rkt`）。
- `racket/src/cs/c/configure.ac`、`configure`：darwin 加 `-D_DARWIN_UNLIMITED_SELECT`（缺陷 4）。
- 测试：`rkttls-engine-test.rkt` 11 项（engine 对 engine，不经网络；直接用传输层、由测试驱动客户端 engine；经 `http-serve`）；`interop-test.rkt` 增加 curl 和 Node 经 engine 传输的 HTTPS 2 项；`conn-test.rkt` 增加一项检查（pipelining 时由队列里最后一个请求决定是否继续读）。`raco test` 共 165 项，全部通过。
- 注入错误：24 个，测出 20 个。第一轮测出 15 个；传输层的 7 个只测出 0 个，因为服务器把传输层读出的错误都当作 EOF，经 `http-serve` 看不出区别。补了直接使用传输层的测试和两项检查之后，又测出 5 个。没测出的 4 个都在 `rkttls-engine.rkt` 里，按 `rkttls.c` 的现状走不到（推断，依据是代码）：engine 只收下一部分输入（2 个：`MAX_INPUT_BUFFERED` 是两个最大记录，传输层一次最多给 16 KiB）；`rkttls-engine-write!` 返回 `want-output`（待发输出超过 256 KiB 才会，而传输层每次写完就发）；读的时候 engine 要求先发输出（要对端发 KeyUpdate，公开接口发不出）。代码按 C2 的约定处理这些情况，没有删。

运行压测：

```sh
cd pkgs/net-test/tests/net/http/bench
go build -o $BIN/loadgen loadgen.go
go build -o $BIN/goserver goserver.go
racket run.rkt $BIN report.rktd            # 全部场景；也可以在后面列出场景名
```

测量条件：Apple M5 Max（18 核），macOS 27.2.1，Racket CS 9.3.38（Homebrew），Node 26.13.1，Go 1.26.2。服务端和压测程序在同一台机器上，经 127.0.0.1。每个场景 50 个连接，预热 2 s，keep-alive 测 10 s，短连接测 5 s。Racket 和 Node 只用一个核；go1 是 `GOMAXPROCS=1` 的 Go，go 不限核数。每个配置只跑了一次。

每秒请求数（H7 前是 baseline，H7 后是最后一轮）：

| 场景 | Racket H7 前 | Racket H7 后 | Node | go1 | go | Racket/Node |
|---|---|---|---|---|---|---|
| keep-alive，0 B | 56,185 | 63,687 | 113,531 | 124,781 | 127,988 | 56.1% |
| keep-alive，1 KiB | 53,994 | 58,742 | 113,292 | 109,116 | 122,099 | 51.9% |
| keep-alive，64 KiB | 31,800 | 28,589 | 68,851 | 85,125 | 85,718 | 41.5% |
| 短连接，0 B | 19,909 | 25,595 | 30,723 | 30,584 | 29,755 | 83.3% |
| TLS keep-alive，1 KiB | 26,248 | 43,196 | 107,128 | 98,748 | 121,543 | 40.3% |
| TLS 短连接，0 B | 2,964 | 4,416 | 4,903 | 6,549 | 8,818 | 90.1% |
| WebSocket 回显，64 B | 22,498 | 24,878 | — | — | — | — |

- p50 / p99 延迟（H7 后，ms）：Racket keep-alive 0 B 0.69 / 1.70，Node 0.38 / 1.08；Racket TLS keep-alive 1.11 / 2.26，Node 0.42 / 1.01。其余由 `run.rkt` 输出。
- 明文 keep-alive 的 H7 前后差别不能算作已验证的提升：同一配置多跑几次，Racket 在 45k 到 58k 之间，Node 两轮分别是 120k 和 114k。
- TLS keep-alive 的提升（26k 到 43k）超出波动范围，来自 engine 传输。同一台机器上 engine 传输每个请求的 CPU 在 c=2 时 25.5 µs、c=50 时 18.5 µs（`vector-set-performance-stats!`）。
- 空闲 WebSocket：1000 个连接时服务器在保持期间共用 0.16 s CPU，全部回显成功；RSS 从空载的约 181 MiB 升到 266 MiB，即每个连接约 85 KiB（Homebrew 的 Racket CS）。10000 个连接用修复了缺陷 4 的构建跑，见下一项。
- 空闲 WebSocket，10000 个连接（用本分支重新构建的 Racket CS，带缺陷 4 的修复）：10000 个全部打开、全部回显成功，0 个错误，服务器在保持期间共用 4.55 s CPU；保持时 RSS 1,280,960 KiB，同一构建 1000 个连接时 384,048 KiB，即从 1000 到 10000 每多一个连接约 100 KiB。这个构建从工作区的 collects 启动要 9 s、空载 RSS 约 308 MiB（推断：工作区里 Homebrew 编译的 `.zo` 没有被使用，模块在内存里重新编译），所以这里只用两次的差算每个连接的内存，不与 Homebrew 的空载值相减。

明文 keep-alive 与 Node 的差距来自哪里（已验证的数字，结论是推断）：
- net/http 每个请求 20.8 µs CPU，每个请求 2.02 次线程切换（`bench/stats-server.rkt`）。
- 同一台机器上，只用 `racket/tcp` 写的最小回显循环（读一块、写一个固定响应，不解析）每个请求 12.4 µs CPU，同样 2.02 次切换。
- 不经网络时 net/http 的解析、路由和响应生成每个请求 4.4 µs，H7 之后 2.97 µs（`bench/micro.rkt`）。
- 所以每个请求的 CPU 有约 60% 在 Racket CS 的 TCP 读写和线程调度上，不在 net/http 的代码里。Node 每个请求约 8.8 µs（按一个核 113k/s 推算）。要再接近 Node，需要减少每个请求的线程切换或 rktio 调用，这在 net/http 之外。
- H9 更正：这条结论不成立。H9 用 `ps` 测进程的 CPU，最小循环用阻塞的 `read-bytes-avail!` 时每个请求 6.3 µs，与 Node 的 6.4 µs 相当；上面的 12.4 µs 来自 `stats-server.rkt` 的 floor，它每个请求做一次 `sync`（`choice-evt` 加 `alarm-evt`）。差距在 net/http 的等待方式和它自己的代码里，见「H9 的实现」。

H7 中发现的缺陷：
1. engine 接口把 `rkttls_read` 的 `RKTTLS_CLOSED`（0，收到 close_notify）当作 `want-input`。对端发 close_notify 并关闭 TCP 之后，读函数一直循环，服务器空载时 CPU 99%。现在返回 `'close-notify`；传输层在 TCP 结束之后如果 engine 还要输入，抛出 `'internal`。这是 H7 新写的代码，在提交前发现。
2. 读请求内容的端口在 TCP 端口 evt 的 wrap 过程里读输入。传输层是自定义端口（engine 传输）时，Racket 报 `read-bytes: result integer is larger than the supplied byte string`，带内容的 POST 得到 500。H4 的 TLS 用 rkttls 端口接口（pipe），所以当时没有出现。现在读端口在读过程里推进（`step!`），等待的 evt 不做 I/O。
3. custodian 关闭 engine 之后错误码是 `'internal`，与文档写的 `'shutdown` 不符。现在相同。
4. Racket CS 在 macOS 上：fd 号为 1024 及以上的 socket 一直被当作可读。net/http 的 WebSocket 服务器在 1000 个空闲连接时 3 s 内用 1 ms CPU，2000 个时用 3209 ms；10000 个时压测里 7632 个连接回显失败（broken pipe）。与 net/http 无关，只用 `racket/tcp` 的线程也一样：`bench/idle-floor.rkt` 480 个连接（两端都在同一进程，最大 fd 966）时 3 s 内空唤醒 0 次，520 个连接（最大 fd 1046）时 465 万次，CPU 100%。
   - 原因：macOS 的 `select()` 在 nfds 大于 `FD_SETSIZE`（1024）时返回 `EINVAL`，除非用 `_DARWIN_UNLIMITED_SELECT` 编译。rktio 的 `do_poll_read_ready` 把 `select` 的 -1 当作就绪（`return r != 0`），之后的读得到 `EAGAIN`，线程再次等待，如此循环。
   - rktio 自己的 `configure.ac` 在 darwin 上加了这个宏，但 Zuo 构建（`lib.zuo` 的 `setup-rktio`）把 `cs/c` 的配置作为 `vars` 传给 rktio 的 `build.zuo`，`config-file->hash` 用 `vars` 覆盖 rktio Makefile 里的同名变量，rktio 的 `CPPFLAGS` 被换成 `cs/c` 的，宏丢了。Homebrew 的 `libracketcs.a` 引用的是 `_select`，不是 `_select$DARWIN_EXTSN`。
   - 修复：`cs/c/configure.ac` 在 darwin 上也加这个宏。已验证：重新 configure 之后 `cs/c` 的 `CPPFLAGS` 带上了它；用它编译的 `rktio_fd.c` 引用 `_select$DARWIN_EXTSN`；fd 1203 上 `rktio_poll_read_ready` 修复前返回 1，修复后返回 0。
   - 用修复重新构建整个 Racket CS（`racket/src/configure --prefix=DIR --enable-macprefix --enable-racket=/opt/homebrew/bin/racket`，然后 `make` 和 `make install`，M5 Max 上 3 min 17 s）之后，已验证：`libracketcs.a` 只引用 `_select$DARWIN_EXTSN`；`bench/idle-floor.rkt` 3 s 内的空唤醒和 CPU 如下表；`run.rkt` 的 ws-idle-10000 通过（见上面的结果）。

     | 连接数（最大 fd） | Homebrew 9.3.38 | 重新构建 |
     |---|---|---|
     | 480（966） | 0 次，0 ms | 0 次，0 ms |
     | 520（1046） | 4,834,293 次，2944 ms | 0 次，0 ms |
     | 2000（4007） | 120 s 内没有结束 | 0 次，0 ms |
     | 10000（20007） | 120 s 内没有结束 | 0 次，0 ms |

   - Linux 用 `poll()`，不经过这段代码（H8 在 lan-11 上验证：10000 个空闲连接 0 次空唤醒，见「H8 的实现」）。

macOS 上压测要注意（已验证）：
- `kern.ipc.somaxconn` 是 128。一次并发发起几百个连接，超出的会被重置；`loadgen` 的 `-dials`（缺省 64）限制同时进行的握手数。
- 短连接场景如果客户端先关，客户端的 TIME_WAIT 会在几秒内用完 16k 个临时端口（`can't assign requested address`）。`loadgen -close` 等服务器先关（读到 EOF）。

### H8 的实现（2026-12-20）

文件：
- `pkgs/net-test/tests/net/http/structure-test.rkt`（6 项）：检查代码复制自 `tests/net/quic/structure-test.rkt`，检查 §1 列出的各点；另加一项：`net/http-server.rkt` 只 require `net/http` 的模块（以及 `racket/base`、`racket/lazy-require`），`lazy-require` 的模块也算在内。
- 本 README：「应用接口」一节按代码核对（名字用 `module->exports`，参数个数和关键字参数用 `procedure-arity`、`procedure-keywords`）。改了两处：配置的构造函数是 `make-http-server-config`（`http-server-config` 是 5 个位置参数的结构构造函数）；TLS 监听补上 `make-rkttls-engine-http-listener`。

`structure-test` 的检查代码改了一处：扫描标识符时跳过 `quote` 和 `quote-syntax`。原来的代码把 `conn/util/config.rkt` 里的 `'(header body-idle keep-alive write)` 当作对 `write` 的引用，报告 util 不纯。自检用例里加了一条被引用的 `'(sleep printf)`，确认不再报告。`tests/net/quic/structure-test.rkt` 里同样的代码没有改：它只会多报，不会漏报，net/quic 目前没有触发。

注入错误：10 个，全部测出。util 读时钟、util 在模块级 `set!`、util 打印、util 用 FFI、util require 组件、组件 require 组件、组件读环境变量、`net/http` 里多一个文件、模块目录里多一个子目录、`net/http-server.rkt` require `net/http` 以外的模块。

测试结果（已验证）：

| 机器 | Racket | 测试 |
|---|---|---|
| macOS arm64（M5 Max） | Homebrew 9.3.38 | 12 个文件，171 项全部通过 |
| macOS arm64 | 本分支构建的 9.3.38（最小安装，见「H7 的实现」缺陷 4） | 12 个文件，171 项全部通过 |
| lan-11：Fedora 41，x86_64，32 核 | 本分支构建的 9.3.38 | 12 个文件，166 项全部通过；机器上没有 Node，`interop-test` 的 5 项 Node 用例跳过，curl 和 `ab` 的 4 项通过 |

- 最小安装没有 `raco test`、`raco make` 和 rackunit。做法：rackunit-lib、testing-util-lib 复制系统里的源码（不带 `compiled`），`raco/testing.rkt` 单独复制（compiler-lib 里只用到这一个文件），加进 `PLTCOLLECTS`；用 `compiler/cm` 的 `managed-compile-zo` 编译；逐个文件运行 `test` 子模块，用 `rackunit/log` 的 `test-log` 汇总。macOS 上另设 `PLTCOMPILEDROOTS`，不改工作区里 Homebrew 编译的 `.zo`。
- lan-11 上的构建：从本分支 `racket/src/configure --prefix=DIR --enable-racket=/usr/bin/racket`（系统的 9.3.14），`make -j32`、`make install`，约 3 min。`rkttls-available?` 为 `#t`。

Linux 上的空闲连接（已验证；之前 README 写的「Linux 用 `poll()`，不经过这段代码」是推断）：
- `bench/idle-floor.rkt`：520 个连接（最大 fd 1046）、2000 个（4006）、10000 个（20006），3 s 内都是 0 次空唤醒、0 ms CPU。
- `run.rkt` ws-idle-1000：全部回显，RSS 368,996 KiB；ws-idle-10000：10000 个全部打开、全部回显，0 个错误，保持期间 CPU 5 s（Linux 的 `ps` 只给到整秒），RSS 1,195,496 KiB。从 1000 到 10000 每多一个连接约 92 KiB。

### H9 的实现（2026-12-20）

目标：缩小明文 keep-alive 与 Node 的差距（H7 未达到的一项）。分支 `perf/net-http`，从 `b16cf968c6`（H8）开出。

结果（已验证；M5 Max，Homebrew Racket CS 9.3.38，Node 26.13.1；`bench/cpu.rkt`，50 个连接，每次测 8 s，基线、H9、Node 交替运行，各 3 次取中位数；CPU 用 `ps` 测服务器进程，三个服务端都只用一个核，所以每个请求的 CPU 决定吞吐）：

| 场景 | H8（基线） | H9 | Node | H9/Node（H8/Node） |
|---|---|---|---|---|
| keep-alive，0 B | 81,400/s，12.0 µs | 106,472/s，9.2 µs | 173,677/s，5.8 µs | 61.3%（46.9%） |
| keep-alive，1 KiB | 78,376/s，12.5 µs | 101,784/s，9.6 µs | 166,286/s，6.0 µs | 61.2%（47.1%） |
| keep-alive，64 KiB | 53,432/s，18.1 µs | 67,193/s，14.6 µs | 119,087/s，8.5 µs | 56.4%（44.9%） |
| TLS keep-alive，1 KiB | 54,451/s，18.1 µs | 56,790/s，17.3 µs | — | — |
| 短连接，0 B | 25,897/s，34.6 µs | 28,060/s，31.7 µs | — | — |

µs 是每个请求的服务器 CPU（user 加 sys）。同一配置在不同时间段相差可达 10%（例如 Node 1 KiB 在 147k 到 171k 之间），所以只比较交替运行的同一轮数字。H7 表里的数字是另一种测法（`run.rkt`，各服务端依次运行），不与这里直接比较。

差距在哪里（已验证，`bench/floor-server.rkt`，1 KiB，每个请求的 user / 总 CPU，ns）：

| 服务端 | user | 总计 |
|---|---|---|
| floor：阻塞 `read-bytes-avail!`，`write-bytes` | 1,756 | 6,288 |
| floor，等待改为 `(sync in)` 再非阻塞读 | 2,527–2,633 | 6,594–6,748 |
| floor，等待改为 `(sync/timeout 60 in)` | 3,053–3,094 | 7,105–7,144 |
| floor，等待改为 `(sync/timeout 60 (choice-evt in stop))`（H8 的等待方式） | 3,541–3,627 | 7,751–7,964 |
| 再加写用 `write-bytes-avail-evt`、每个请求查一次 stop、`with-handlers` | 4,299 | 8,808 |
| net/http（H8） | 8,335 | 13,117 |
| Node | 3,035 | 6,684 |

- 最小的 `racket/tcp` 循环与 Node 相当；H8 等待下一个请求的方式每个请求多 1.8 µs user，其余的 4 µs 在 net/http 自己的代码里。
- 先读、读不到再 sync（`read-bytes-avail!*` 返回 0 才等）没有改善：3,786 ns，直接 sync 是 3,611 ns。
- 不经网络、逐请求的 `bench/micro-one.rkt`：H8 3,600–3,850 ns，H9 3,210–3,280 ns。

改动：
1. 请求之间的阻塞读（`server/component/server.rkt`，文件头注释）：
   - 明文 TCP 连接在两个请求之间（`http1-conn-idle?`：没有收到下一个请求的任何字节，没有欠着的响应）用阻塞的 `read-bytes-avail!` 等待，不再 `sync` 输入、空闲超时和停止事件。读之前把空闲截止时间登记在连接的空闲槽里，读返回后清掉。
   - 每个服务器有一个巡检线程：睡到最早的截止时间再加 100 ms（最多睡最短的空闲超时那么久，所以它睡着时新登记的截止时间也不会被错过），关闭过了截止时间的连接的输入端口。阻塞的读随即失败（已验证：另一个线程 `close-input-port` 之后读立刻抛出 "input port is closed"，同一连接的输出端仍然可写），连接按空闲超时结束，计入 `idle-timeout`。
   - `http-server-stop!` 关闭所有处在空闲读里的连接的输入端口。连接先登记截止时间、再检查停止事件，所以要么它自己看到停止，要么被 `http-server-stop!` 关闭。
   - 竞态：读刚返回时巡检线程关闭了输入。这个请求照常回应（输出端没有关），连接在下一次等待时结束；这时引擎认为超时还没到，按停止处理，不计入 `idle-timeout`。这一条是按代码推理，测试构造不出这个时序（未验证）。
   - 空闲超时现在最多晚 100 ms 加调度延迟。TLS 连接、请求读到一半、请求内容的等待仍然用 `sync`。
2. 输出不复制（`wire/util/buffer.rkt`、`conn/util/conn.rkt`）：`byte-buffer-add-ref!` 按引用追加，`byte-buffer-write!` 逐段写出；引擎对 16 KiB 及以上、一次交来的响应内容（Content-Length 或读到关闭为止的分帧）按引用保留，调用者在输出取走或写出之前不能改它。`http1-conn-write-output!` 不复制地写出。64 KiB 的响应少两次 64 KiB 的复制和一次分配，输出缓冲也不再长到最大响应的大小。
3. 响应头一次扫描（`conn/util/conn.rkt`）：调用者的字段只扫一遍（分帧字段、`Connection: close`、`Date`），然后直接写进输出缓冲，不再拼中间的字段表；Content-Length 的数字直接写进缓冲（`byte-buffer-add-decimal!` 不再造列表）。
4. 按名字查首部（`message/util/headers.rkt`）：`http-headers-ref`、`-ref*`、`-has?`、`-tokens` 改成宏，名字是 bytes 字面量时在展开时转成小写键，运行时不再规范化；其他用法（变量、字符串、作为过程值）调用原来的过程。改之前每个请求转小写 12 次，其中 8 次是这种字面量。
5. 路由（`route/util/route.rkt`）：按优先级找到第一个接受该方法的路由就停；只有没有匹配、要回 405 时才收集全部候选。

测试：`server-test.rkt` 增加 3 项（4 个连接相隔 250 ms 进入空闲，各自在 keep-alive 超时 1 s 之后 990–1400 ms 关闭，且之前没有输入；处理时间比 keep-alive 超时长的请求连续 3 个，连接不被关闭；停止时 50 个空闲连接 2 s 内全部关闭）；`wire-test.rkt` 增加按引用追加的随机测试（200 轮）；`message-test.rkt` 增加查找宏的测试。`raco test` 共 176 项，全部通过。

注入错误（阻塞读和巡检线程）：7 个，测出 5 个：巡检不关闭到期连接、停止不关闭空闲连接、读返回后不清截止时间、到期一律按停止处理、巡检不按最早截止时间睡。第一轮 8 个里测出 3 个，补强两项测试后又测出 2 个（读返回后不清截止时间：原测试只发 2 个请求，第一个请求之前的截止时间是新连接的 header 超时；巡检按固定间隔睡：原测试只有一个连接，迟到与巡检的相位有关），并删掉了一项多余的检查（空闲时缓冲里不会有未处理的字节，`feed-buffered!` 已经处理完）。没测出的 2 个推断是等价变异：
- 非空闲（请求读到一半）也用阻塞读：到期时 `expired!` 调用引擎的 `http1-conn-timeout!`，结果与 `sync` 路径相同（408 或关闭）。
- 空闲读之前不检查停止事件：处理完请求时 `serve-request!` 已经检查过一次，只剩这两次检查之间的竞态，测试构造不出。

诊断程序（`bench/`）：`cpu.rkt`（交替运行各服务端，用 `ps` 记每个请求的 user 和总 CPU，写 `.rktd`；`base=DIR` 运行另一个提交的 net/http）、`floor-server.rkt`（floor 及各种等待方式）、`micro-one.rkt`（不经网络、逐请求；设 `PROF` 时对服务线程采样）。

剩下的差距（推断）：H9 每个请求 9.6 µs，Node 6.0 µs。floor 加上必要的写和异常处理约 7–8 µs；net/http 自己的代码（不经网络 3.2 µs，其中解析约三分之一）和每个请求的线程切换在其余部分里。再往下需要改 Racket CS 的 `sync` 或端口实现，或者把解析改成一次扫描整个首部。

### H10 的实现（2026-12-21）

目标：性能报告「Racket net/http 性能分析：与 Node、Go、Zig 的差距」的阶段 1，只改 net/http，不改 rktio。分支 `perf/net-http`，接在 H9（`87ccdfda87`）之后。

结果（已验证；M5 Max，Homebrew Racket CS 9.3.38；`bench/cpu.rkt`，50 个连接，每次测 8 s，H9、H10、Go、Node、Zig 交替运行，各 3 次取中位数；1 KiB 明文 keep-alive）：

| 服务端 | 请求/s | user / 总 CPU（ns/请求） | 指令/请求（user 加内核） |
|---|---|---|---|
| H9 | 101,923 | 5,488 / 9,554 | 118,357 |
| H10 | 112,408 | 4,570 / 8,633 | 103,290 |
| Go（1 个 P） | 158,838 | 3,053 / 6,241 | 73,135 |
| Node | 168,397 | 2,784 / 5,953 | 68,524 |
| Zig（kqueue，单线程） | 197,110 | 254 / 4,775 | 25,456 |

- H10 是 Node 的 66.8%（H9 60.5%），Go 的 70.8%（H9 64.2%）。
- 报告对阶段 1 的推断是 macOS 142k/s（Node 的 86%），未达到。
- `bench/micro-one.rkt`（不经网络，逐请求）：每个请求 78,975 条指令降到 48,829 条，3,377 ns 降到 1,816 ns。报告里的验收线是 30k 条指令，未达到。
- micro-one 少了 30k 条指令，真实服务器只少了 15k 条。原因（部分已验证）：其中约 7k 条来自 `sync-wait!` 先做非阻塞读，只有 `http-serve-connection`（没有空闲槽的连接）走这条路径，TCP 服务器在请求之间用的是阻塞读。其余的差别未确证。
- 内核时间：H10 每个请求约 4.06 µs，Zig 约 4.52 µs，Node 约 3.17 µs（`ps` 的总 CPU 减 user）。macOS 上的差距在用户态：H10 4,570 ns，Node 2,784 ns，Go 3,053 ns。

Linux（已验证；lan-12，Racket CS 9.3.38，`linux.rkt`：服务器绑在一个核上，loadgen 用其余的核，`perf stat` 计数，H9、H10、Go、Zig 交替运行，各 3 次取中位数；1 KiB 明文 keep-alive）：

| 服务端 | 请求/s | 周期/请求（user / 内核） | user 指令/请求 | 系统调用/请求 |
|---|---|---|---|---|
| H9 | 37,674 | 61,771 / 55,473 | 70,356 | 5.93 |
| H10 | 46,860 | 42,941 / 51,477 | 56,392 | 5.96 |
| Go（1 个 P） | 62,906 | 31,725 / 38,868 | 44,064 | 2.97 |
| Zig（epoll，单线程） | 158,440 | 763 / 27,301 | 1,184 | 1.98 |

- H10 是 Go 的 74.5%（H9 59.9%），比 H9 多 24.4%。报告对阶段 1 的推断是 60k/s（Go 的 98%），未达到。
- 用户态周期少了 18.8k（31%），内核周期几乎没变（55.5k → 51.5k）。每个请求仍然是 6 次系统调用：`epoll_ctl` 2 次、`recvfrom` 2 次（其中一次返回 EAGAIN）、`epoll_wait` 1 次、`sendto` 1 次（`perf` 的 syscalls 计数，H9 和 H10 相同）。
- 与 Go 的差距：用户态多 11.2k 周期，内核多 12.6k 周期。内核这一部分来自多出的 3 次系统调用，在 rktio 里（报告的阶段 2）。

各项改动及其在 micro-one 上的效果（指令/请求，`stage1.rktd`）：

| 改动 | 之后 |
|---|---|
| H9 | 78,975 |
| 1. 写出先 `write-bytes-avail*`，写不进时才在写超时内 `sync` | 74,695 |
| 2. 每个请求的停止检查：`sync/timeout 0` 换成读标志 | 71,985 |
| 3. 整个请求头一次到达时一遍扫描 | 66,645 |
| 4. 请求路径上的 `with-handlers` 换成 `catch` | 61,557 |
| 5. 没有内容的请求，空 body 端口在第一次读取时才创建 | 60,481 |
| 6. plain head：跳过成帧和 Connection、Upgrade、Expect 的检查 | 56,528 |
| 7. `sync-wait!` 先做非阻塞读 | 49,571 |
| 8. 已知字段按长度和首字母直接索引；路径段没有 `%` 时不解码 | 48,829 |

1. 写出（`server/component/server.rkt`，`write-all!`）：输出端口不带缓冲，先非阻塞写；返回 0 或 `#f` 时才用 `write-bytes-avail-evt` 在写超时内等待。H9 的说明里「先读、读不到再 sync 没有改善」说的是读；写的这条路径实测减少 4.3k 条指令。
2. 停止标志（同上）：`ctx` 增加 `stopped?`，`http-server` 增加一个 box，`http-server-stop!` 先置标志再 post 信号量。`http-serve-connection` 传入自己的 `#:stop-evt` 时，`stopped?` 仍然用 `sync/timeout 0` 查它；传的是 `never-evt` 时恒为 `#f`。
3. 整个请求头一遍扫描（`wire/util/parser.rkt`，`fast-request-head`）：
   - 在 `'start` 状态、没有残留的半行、角色是 request 时，先试一遍扫描：请求行（token、SP、请求目标、SP、`HTTP/1.x`）和字段行（token、冒号、字段值字节），字节类别用 `syntax.rkt` 的 256 项表（新增第 8 位：字段值字节，即 field-vchar、SP、HTAB），各项上限照常检查。
   - 遇到任何不接受的内容就返回 `#f`，由逐行路径从同一位置重新解析，所以两条路径对一条消息的判断不会不同，错误也只由逐行路径抛出。
   - 常见字段名（Host、User-Agent、Accept 等 28 个）从表里取键和名字：不用转小写，拼写相同时也不复制名字。
4. `catch`（`wire/util/error.rkt`）：`(catch pred handler body ...)` 等价于单值的 `with-handlers`，实现是 `let/ec` 加 `call-with-exception-handler`。实测不抛异常时 `with-handlers` 57 ns，`let/ec` 加 `call-with-exception-handler` 31 ns，单独的 `call-with-exception-handler` 7 ns。用在非阻塞读、空闲阻塞读、调用处理函数、解析器上；写出直接用 `call-with-exception-handler`，因为 `drive` 已经有可以跳转的逃逸续延。解析器增加 `http1-parser-feed/failure`，把失败作为值返回，引擎不再套第二层处理器；`http1-parser-feed!` 的行为不变。
5. 懒 body（`server/util/message.rkt`）：`http-request` 的 body 字段可以是 `#f`，`http-request-body` 第一次调用时创建空端口。`net/http-server.rkt` 和 `server/util/message.rkt` 不再 `struct-out http-request`，改为逐个导出构造函数、谓词和访问函数：`struct:http-request` 不再导出，结构的字段名是 `body*`。
6. plain head（`parser.rkt`、`conn/util/conn.rkt`）：一遍扫描时记下有没有 Transfer-Encoding、Content-Length、Connection、Upgrade、Expect，以及 Host 的个数和值。没有这些字段、只有一个 Host，并且 Host 只由字母、数字、`-`、`.` 组成（可带不超过 65535 的端口）时，跳过 `check-host` 和 `http1-request-framing`，内容长度为 0。`http1-parser-plain?` 告诉引擎这一点，引擎的 keep-alive 就只看版本，并且不必查 Upgrade 和 Expect。其他请求头照旧由 `head-done!` 检查。
7. `sync-wait!`（`server.rkt`）：先非阻塞读，读不到才 `sync`。
8. 路由（`route/util/route.rkt`）：`http-path-segments` 扫描时记下有没有 `%`，没有就只复制。

测试：`wire-test.rkt` 增加一项差分测试：25 个请求头，每个做 300 次随机变异（插入、替换、删除，字节取自 CR、LF、SP、HTAB、冒号、NUL、DEL、0x80 等），分别用缺省上限和小上限，共 15,000 组。
- 整块喂入（一遍扫描）与「首字节单独喂入、其余整块」（逐行路径，行的切分相同）比较，事件或错误必须完全相同。
- 逐字节喂入时，逐行路径可能先报另一种错误（行超过上限在看到错误的行尾之前），所以只要求接受和拒绝一致。

`server-test.rkt` 增加一项：`http-serve-connection` 的输入不断送来请求，第 3 个请求时触发 `#:stop-evt`，连接必须在 5 s 内结束，且只处理 3–4 个请求。`raco test` 共 178 项，全部通过。

注入错误：14 个，测出 13 个（`inject-h10.rkt` 每处注入后跑 wire、conn、server、route、message 五个测试文件）：`catch` 不调处理器、解析失败不记状态、写出只写一部分、停止不置标志、`http-serve-connection` 忽略 `#:stop-evt`、快路径不查请求目标、plain 标志不复位、plain 判断漏掉 Connection 等字段、名字大小写不同时用了表里的拼写、懒 body 返回 `#f`、路径段有 `%` 也不解码、快路径把 HTTP/1.0 当 1.1、快路径不查字段行上限。其中忽略 `#:stop-evt` 一项是补了上面那项测试之后才测出的。没测出的 1 个推断是等价变异：
- `sync-wait!` 先读时不看 `stopped?`：停止后引擎在 idle 和 head 阶段把输入标为 dead，`http1-conn-reading?` 为 `#f`，不会读；在 body 阶段原来的 `sync` 路径也只等输入，随后做同样的读。

诊断程序：`bench/cpu.rkt` 增加 `zig`、`rkt=FILE`，在 macOS 上用 `proc_pid_rusage` 记每个请求的指令数和周期数；`bench/micro-one.rkt` 在 `PROF` 模式下每个请求加随机延迟。不加时，不阻塞的循环每次都在同样的几个位置被抢占，采样只落在少数几处。

剩下的差距（推断）：
- 剖面已经很平，剩下的开销分散在几十个函数里，每个占 1–4%。
- 真实服务器每个请求的 user 时间比 floor 多约 3 µs，而 micro-one 里 net/http 自己的代码约 1.6 µs（48.8k 条指令减去端口和线程的 7.4k 条）。其余部分在 50 个连接之间的切换和冷缓存里，这一点未确证：macOS 上取不到 Racket 生成代码的符号。
- 下一步是报告的阶段 2（rktio 持久注册加批量等待），并在 Linux 上与 Go 交替运行复核。

### H11 的实现（2026-12-21）

目标：性能报告的阶段 2，改 rktio 的长期 poll 集，net/http 的代码不变。分支 `perf/net-http`，接在 H10（`d7b0e6c20a`）之后。所有用 `racket/tcp` 端口读网络的程序都走这条路径。

结果（已验证；两边都是从源码构建的 Racket CS 9.3.38，配置相同，只差本阶段的改动；net/http 都是 H10；50 个连接，1 KiB 明文 keep-alive，交替运行，各 3 次取中位数）。最小循环是 `floor-server.rkt plain`：不解析、只读和写。

Linux（lan-12，epoll，`perf stat`）：

| 服务端 | 请求/s | 周期/请求（user / 内核） | 系统调用/请求 |
|---|---|---|---|
| 最小循环，改动前 | 86,034 | 10,406 / 40,706 | 5.88 |
| 最小循环，改动后 | 113,261 | 9,311 / 29,933 | 2.98 |
| net/http，改动前 | 45,689 | 45,301 / 51,468 | 5.92 |
| net/http，改动后 | 54,350 | 42,106 / 39,719 | 3.01 |
| Go（1 个 P） | 61,752 | 32,543 / 39,440 | 2.94 |
| Zig（epoll，单线程） | 158,691 | 781 / 27,237 | 1.98 |

macOS（M5 Max，kqueue，`bench/cpu.rkt`）：

| 服务端 | 请求/s | user / 总 CPU（ns/请求） | 指令/请求（user 加内核） |
|---|---|---|---|
| 最小循环，改动前 | 173,728 | 1,507 / 5,440 | 58,160 |
| 最小循环，改动后 | 197,367 | 1,178 / 5,005 | 51,239 |
| net/http，改动前 | 117,466 | 4,331 / 8,258 | 102,391 |
| net/http，改动后 | 135,244 | 3,882 / 7,366 | 95,406 |
| Node | 173,185 | 2,685 / 5,803 | 68,485 |
| Go（1 个 P） | 163,897 | 2,967 / 6,078 | 73,043 |

- net/http：Linux 多 19.0%，是 Go 的 88.0%（改动前 74.0%）；macOS 多 15.1%，是 Node 的 78.1%（改动前 67.8%）。
- 报告给阶段 2 的验收线是最小循环在 Linux 上每个请求少于 3.1 次系统调用、内核周期低于 33k：达到（2.98 次，29.9k）。
- 报告对阶段 2 的推断是 Linux 上约为 Go 的 117%、macOS 上与 Node 持平：都未达到。推断以阶段 1 达到 60k/s 为前提，而 H10 实测 46.9k/s。
- Linux 上每个请求剩下的系统调用：`recvfrom` 2 次（其中一次返回 EAGAIN）、`sendto` 1 次、`epoll_wait` 0.02 次、`epoll_ctl` 0 次。
- 与 Go 的差距现在只在用户态：net/http 42.1k 周期，Go 32.5k；内核周期两者相同（39.7k、39.4k）。
- 其他负载（macOS，各 1 次，只用来查有没有变慢）：TLS keep-alive 59,150 → 64,267，64 KiB 75,514 → 80,865，每个请求一个新连接 30,398 → 30,278。

改动：
1. 长期注册（`rktio_ltps.c`）：新模式 `RKTIO_LTPS_CREATE_READ_KEPT`。fd 第一次等待时以边沿触发注册（epoll 用 `EPOLLET`，kqueue 用 `EV_CLEAR`），事件取到后不删除，直到 `RKTIO_LTPS_REMOVE`。原来每等一次要 ADD 和 DEL 各一次。没有 epoll 和 kqueue 的平台上，新模式等同于 `RKTIO_LTPS_CREATE_READ`。
2. 边沿触发时的正确性：一个事件只报告一次，所以要知道「现在确实没有数据」才能不再注册就等待。
   - `rktio_ltps_poll` 每从系统取到一个读事件，就给 `rktio_fd_t` 上的计数加一；`rktio_socket_read` 在读之前记下计数，并记下这次读是否返回 EAGAIN。
   - 再次等待时，上次读返回 EAGAIN 并且计数没变，就不做系统调用；否则重新注册一次，系统会把当前可读的 fd 再报告一次。这覆盖了只读走一部分数据、事件在读和等待之间被别的线程取走等情况。
3. 批量取事件：`epoll_wait`、`kevent` 每次最多取 64 个，原来每次 1 个。
4. 没有线程在等时不取事件，睡眠时也不监视 poll 集：长期注册的 fd 可能有没人等的事件，否则睡眠会立即返回，进程空转。
5. io 层（`io/port/fd-port.rkt`、`io/network/tcp-port.rkt`）：`racket/tcp` 的输入端口用新模式，经 place channel 传递后保持。`unsafe-socket->port` 带 `'no-close` 时仍然每次注册，因为 fd 由调用者关闭，端口来不及删除注册。输出端口的等待不变。

测试（已验证）：
- `rktio/demo.c` 增加长期注册的检查，epoll、kqueue、poll、select 四种实现都没有错误。`demo.c` 原来已经不能编译（`rktio_process_result_t` 的字段改名后没有跟着改），一并修正。它在检查失败时仍然返回 0，要看输出里有没有 `>>`。
- 新的 `tests/racket/tcp-wait.rktl`（46 项，加进 `core-tests.rktl`）：每个等待都有上限，丢失唤醒会报失败而不是卡住。
- 用改动后的 Racket：net/http 在 macOS 上 178 项、Linux 上 169 项（不含 `interop-test`）全部通过，net/quic 在 macOS 上 152 项全部通过；`file`、`port`、`sync`、`thread`、`parallel`、`place`、`subprocess`、`udp` 八个核心测试、`http-client` 和四个 place channel 测试在 Linux 上通过。macOS 上没有计入 `file.rktl`：它禁止访问含 `private` 的路径，而构建目录在 `/private/tmp` 下，改动前的构建有同样的失败。
- 注入错误（改 C 代码，跑 `demo.c`）：Linux 15 个，测出 13 个；macOS 13 个，测出 11 个。其中「写等待时丢掉读注册」和「写等待时误用 ADD」是补了测试之后才测出的。没测出的 3 种：EAGAIN 不记录、不用边沿触发，这两种只多做系统调用，结果不变；kqueue 删除时不注销，推断无影响，因为随后就关闭 fd，系统会自动删除注册。

未验证：Racket BC（共用 rktio，没有构建）、Windows（长期 poll 集在 Windows 上不可用，代码路径不变，没有编译）、FreeBSD 等其他 kqueue 系统。

剩下的差距：
- 返回 EAGAIN 的那次 `recvfrom` 还在。读到的字节数少于缓冲区时可以推断已经读空，从而省掉它，但这样 `read-bytes-avail!*` 和 `sync/timeout 0` 就可能看不到刚到达、还没有被调度器取到事件的数据，需要端口层区分阻塞读和非阻塞读。没有做。
- 用户态每个请求比 Go 多 9.6k 周期，在 net/http 的代码和线程切换里。

### H12 的实现（2026-12-21）

目标：性能报告「性能差异来源」一节的结论。net/http 与 Go 的差距全部在用户态，原因是每个请求多执行约 12k 条指令，不是缓存或分支预测。分支 `perf/net-http`，接在 H11（`4a8b6a9516`）之后，只改 net/http。

结果（已验证；Racket 都是 H11 的构建；50 个连接，1 KiB 明文 keep-alive，交替运行）：

| 平台 | 服务端 | 请求/s | 用户态指令/请求 | 对照 |
|---|---|---|---|---|
| Linux（6 次中位数） | H11 | 55,783（另一批 3 次） | 55.4k | Go 的 90% |
| Linux（6 次中位数） | H12 | 65,682 | 39.6k | Go 的 107.0% |
| Linux（6 次中位数） | Go（1 个 P） | 61,392 | 44.1k | — |
| macOS（3 次中位数） | H11 | 145,291 | 95.3k（含内核） | Node 的 82.7% |
| macOS（3 次中位数） | H12 | 161,420 | 79.3k（含内核） | Node 的 91.9%，Go 的 97.5% |
| macOS（3 次中位数） | Node | 175,731 | 68.3k（含内核） | — |
| macOS（3 次中位数） | Go（1 个 P） | 165,521 | 73.0k（含内核） | — |

- Linux 验收线（与 Go 交替 6 次，每次不低于 Go）达到：每轮 H12 都高于同轮的 Go，比值 1.019–1.084。
- macOS 验收线（3 次中位数不低于 Node）未达到。每个请求 H12 用户态 2,706 ns、Node 2,605 ns；内核态 3,458 ns 和 3,114 ns。差距主要在内核，系统调用计数在 macOS 上要 root 跑 dtrace，没有测，原因未确证。
- `micro-one.rkt`（内存端口，带 `Connection: keep-alive`）每个请求从 51.8k 条指令降到 36.5k 条。

改动：
1. `Connection: keep-alive` 走 plain head（`wire/util/parser.rkt`）：压测和浏览器都发这个字段，而 H10 的快路径遇到任何 Connection 字段都退出，所以 H10 在压测里没有生效。HTTP/1.1 里它与缺省含义相同，值不分大小写等于 `keep-alive` 时仍算 plain；HTTP/1.0 里它让连接保持，仍走 `head-done!`。每个请求少 4.5k 条指令。
2. 结构体（48 个）：都加 `#:sealed`，谓词和访问函数只比一次类型，不再沿父类型链查找。访问函数和结构类型都没有导出的 10 个再加 `#:authentic`，访问时不查 impersonator。导出了访问函数的结构体不加 `#:authentic`，用户仍能给它们加 chaperone。改变：net/http 导出的结构类型不能再派生子类型。`exn:fail:http` 和解析器内部的 `known` 不变。在 `micro-one` 上，单加 `#:sealed` 少 1.7k 条，单加 `#:authentic` 少 2.3k 条。
3. 响应头（`wire/util/buffer.rkt`、`writer.rkt`、`conn/util/conn.rkt`）：新的 `byte-buffer-add-field!` 一次预留整行再复制，原来每行是 4 次 `byte-buffer-add!`。值为 fixnum 时直接写数字（Content-Length）。`add-digits!` 对 fixnum 用 `fxquotient`。
4. 常量响应头（`server/util/message.rkt`）：`http-response` 记住最后一个字段列表及其检查结果，下次收到同一个（`eq?`）列表就不再检查。只有名字和值都不会变时才记住，即不可变的 bytes 或字符串、符号、整数。只记一项，不加锁，线程竞争时只是重新检查。
5. 路由（`route/util/route.rkt`）：每个节点的字面段由 `equal?` 哈希表改为列表加 `bytes=?`。路由和 WebSocket 分派用新的 `http-request-path/shared`（以及 `http-request-head-path/shared`）：origin 形式且没有 query 时直接返回 target，不再复制，调用者不能修改返回值。`http-request-path` 仍然每次返回新的 bytes。
6. 请求头扫描的内循环（`fast-request-head` 的 `run`）用 `unsafe-bytes-ref` 和 unsafe 的 fixnum 运算。函数入口检查一次 `0 <= start` 和 `end <= (bytes-length bs)`，每次 `run` 检查一次 `0 <= j`；循环条件 `j < end` 保证下标在范围内，字节值 0–255 作为 256 项类别表的下标不会越界。少 1.7k 条指令。没有把整个模块声明为 unsafe：在原型里那样做又少 7k 条，但解析器处理网络输入，下标出错时会从抛异常变成越界读写内存。

测试（已验证）：
- net/http 在 macOS 上 185 项、Linux 上 179 项全部通过，新增 7 项。Linux 少的 6 项是 `interop-test` 里需要 Node 的用例，lan-12 没有装 Node。
- 注入错误 14 个，测出 13 个。没测出的是「`run` 扫到 bytes 末尾而不是 `end`」：越过 `end` 得到的下标，在后面每个判断里都和 `end` 比较后被放弃，结果不变；多读的字节仍在 bytes 范围内。推断是等价变异，新增的测试会把每个切分点的请求头放在完整 bytes 里喂入。第一轮还漏掉 2 个：缓存不看可变性（测试改的是 bytes 值，而 bytes 值本来就不复制）、负数走 fixnum 分支（两种写法都抛 contract 错误）。补了测试之后都测出。
- 原型第一版让 HTTP/1.0 的 keep-alive 也走 plain，响应少了 `Connection: keep-alive`，被 `interop-test` 的 `ab` 测出。

未验证：Racket BC。macOS 内核态差距的来源。

剩下的差距：
- macOS 上与 Node 差 8.1%，主要在内核态。
- Linux 上与 Zig 差 59%：每个连接一个线程，这种结构的最小循环是 Zig 的 71%，要接近 Zig 需要报告里的阶段 3。

### H13 的实现（2026-12-21）

目标：H12 在 macOS 上没有达到「3 次中位数不低于 Node」。系统调用计数（报告「macOS 内核态差距」一节）显示，H12 与 Go 每个请求都是 3.06 次系统调用，Node 是 2.04 次；H12 用户态比最小循环（floor）多 28k 条指令，来自通用的请求和响应路径：请求对象、首部表、处理函数协议、引擎事件。H13 在这条路径之外加一条快速通道，用于路由固定的简单请求。分支 `perf/net-http`，接在 H12（`6cb7d86df8`）之后，只改 net/http。

结果（已验证；macOS，50 个连接，1 KiB 明文 keep-alive，5 个服务端交替 4 轮，取中位数；Racket 都是 H11 的构建）：

| 服务端 | 请求/s | 指令/请求（含内核） | 周期/请求 | 系统调用/请求 | 与同轮 Node 之比 |
|---|---|---|---|---|---|
| H13 快速通道 | 169,860 | 64,541 | 24,366 | 3.06 | 1.047（0.981–1.052） |
| H12 | 147,343 | 79,474 | 28,169 | 3.06 | 0.893 |
| 最小循环 floor | 183,281 | 51,404 | 22,517 | 3.06 | 1.116 |
| Node | 164,656 | 68,736 | 25,425 | 2.04 | 1.000 |
| Go（1 个 P） | 153,095 | 73,366 | 27,031 | 3.03 | 0.938 |

- macOS 验收线（3 次以上中位数不低于 Node）达到：中位数 1.047。4 轮中第 3 轮是 0.981，低于 Node。

Linux（已验证；lan-12，`perf stat`，H13、H12、Go、Zig 交替 6 轮，取中位数；Racket 是 H11 的构建）：

| 服务端 | 请求/s | 用户态指令/请求 | 内核态指令/请求 | 用户态周期 | 内核态周期 | 系统调用/请求 | 与同轮 Go 之比 |
|---|---|---|---|---|---|---|---|
| H13 快速通道 | 89,766 | 26.0k | 21.8k | 17.0k | 32.7k | 3.00 | 1.437（1.411–1.465） |
| H12 | 62,449 | 39.4k | 22.5k | 33.1k | 38.1k | 2.98 | 1.001 |
| Go（1 个 P） | 62,143 | 43.8k | 23.2k | 32.2k | 39.2k | 2.95 | 1.000 |
| Zig | 158,425 | 1.2k | 20.1k | 0.8k | 27.3k | 1.98 | 2.549 |

- Linux 验收线（与 Go 交替 6 次，每次不低于 Go）达到：每轮都高于同轮的 Go。
- 是 Zig 的 56.6%（H12 是 39.4%）。与 Zig 相比，每个请求多 16.2k 用户态周期和 5.4k 内核态周期，多 1 次系统调用。
- 本次 H12 是 Go 的 1.001，H12 提交时测的是 1.070（另一天的运行）。H13 与 H12 的比较只用本次同轮的数据：请求/s 高 43.7%，用户态指令少 34.0%。
- H13 的内核态周期比 H12 少 5.4k，但两者的内核态指令只差 0.7k。原因未知：推断与用户态工作集变小、缓存未命中减少有关，没有测缓存事件。
- 指令数：比 H12 少 14,933 条（18.8%），比 Node 少 4,195 条，比 floor 多 13,137 条。
- 独立的原型服务端（集成前，另一次运行）是 60,269 条。集成进连接驱动后多了约 4.3k 条，因为每个请求都是单独一批：要经过驱动的等待和读、`http1-conn-next-deadline`、空闲槽的截止时间、日期取值和 `catch`。这些来源是推断，没有逐项测量。
- 4 轮中每个服务端的指令数，最大和最小相差不到 0.1%。机器负载在 3–43 之间变化，所以请求/s 只在同一轮内比较。

做法（`fast/util/fast.rkt`、`wire/util/scan.rkt`、`server/component/server.rkt`）：
1. 单一事实来源：路由和响应头用数据写一次，由宏在编译期展开。`fast-router` 把 `[METHOD "/lit" h]` 和 `[METHOD "/p/:x" h]` 展开为逐字节比较，不建路由表；`define-response-head` 在编译期检查 token、字段值和状态码，并拼成一个 bytes。它拒绝 Date、Content-Length、Connection 和 Transfer-Encoding，这几个字段由服务端写。
2. `scan-request-head!` 扫描一个请求头，不分配内存，只记录下标。它接受的请求是 `fast-request-head` 接受的请求的子集：origin 形式的 target，恰好一个合法的 Host，没有 Transfer-Encoding、Content-Length、Upgrade 或 Expect，Connection 只能是 keep-alive 或 close。其他请求返回 `'other`。差分测试用 13 个基础请求头、它们的全部前缀和 26,000 个随机变异做对比：扫描接受的 1,982 个请求头，完整解析器都接受，且长度、方法、target 和版本一致。
3. 连接驱动只在以下条件全部成立时进入快速通道：引擎空闲（`http1-conn-idle?`）、驱动没有排队和进行中的请求、没有停止、缓冲里有字节。驱动对缓冲里每个完整的 HTTP/1.1 keep-alive 请求调用路由。路由返回真值，就表示它已经写好响应。之后驱动调用 `http1-conn-answered-outside!`，让请求编号前进，并把空闲超时从首部超时改为 keep-alive 超时；然后计数。遇到不完整、不简单或被路由拒绝的请求就停下，从那里开始的字节交给引擎。同一批的响应用一次写出，Date 每批取一次，Server 字段按配置添加。
4. 处理函数抛出异常：之前的响应照常写出，然后回 500 加 `Connection: close`，关闭连接，计 `'handler` 错误并写日志。
5. API：`http-serve`、`make-http-server`、`http-serve-connection` 都增加 `#:fast`。快速通道先于 `#:websocket` 和 `#:routes` 匹配。WebSocket 握手带 Upgrade，所以走完整路径。`net/http-server.rkt` 导出 `fast-router`、`define-response-head`、`fast-respond!`、`range=?` 和 `fast-request-bytes`/`-method`/`-path`。

改变：用了 `#:fast` 之后，快速通道接的请求不经过 `#:handler` 和 `#:routes`；统计里的请求数和响应数照常增加。不用 `#:fast` 的服务器行为不变：快速通道的判断条件第一项就是 `fast`。

测试（已验证）：
- net/http 在 macOS 上 214 项、Linux（lan-12）上 208 项全部通过：原有 12 个文件分别是 185 项和 179 项，新增 `fast-test.rkt` 29 项。Linux 少的 6 项是 `interop-test` 里需要 Node 的用例。其中扫描 3 项、引擎 1 项、端到端 25 项。端到端覆盖的情况：
  - 分批与回退：流水线里快速通道和完整路径交替、请求头分两次到达、Connection: close、HTTP/1.0、带内容的请求、Upgrade、处理函数拒绝的请求、参数段不能含 /；
  - 响应内容：HEAD、Server 字段、每批更新 Date；
  - 服务器行为：异常后回 500、统计、空闲超时从最后一个快速请求算起、停止后走完整路径并带 Connection: close。
- 注入错误 17 个，测出 16 个。第一轮漏掉 2 个，其中「停止后仍走快速通道」在补了内存端口上确定性的停止测试之后测出。剩下没测出的是「去掉驱动队列和进行中请求的检查」：驱动有排队或进行中的请求时，引擎必有未回答的请求，`http1-conn-idle?` 已经为假。推断是等价变异。

未验证：Racket BC；TLS 连接上的快速通道。注入错误只在 macOS 上跑过。

剩下的差距：
- Linux 上与 Zig 差 43.4%：用户态每个请求 26.0k 条指令，Zig 1.2k；系统调用多 1 次。
- 系统调用：macOS 上每个请求比 Node 多 1 次，即 EAGAIN 的 recvfrom。报告列了两个候选：rktio 改用 read/write，以及短读之后跳过下一次读。两者都要改 rktio 并重新构建 Racket，没有做。
- 与 floor 相差 13.1k 条指令，其中约 4.3k 在集成路径上（推断）。

### H14 的实现（2026-12-21）

目标：报告「macOS 内核态差距」一节的第一项候选。rktio 读写套接字用 `recv`/`send`，进内核后是 `recvfrom`/`sendto`；在 macOS 上，同样的读写换成 `read`/`write` 系统调用更短。分支 `perf/net-http`，接在 H13（`49e21830a8`）之后，只改 rktio（`rktio_network.c` 增 16 行、删 2 行），net/http 不变。

结果：只在 macOS 上改用 `read`/`write`；Linux 实测变慢，保持 `recv`/`send`。

macOS（已验证；50 个连接，1 KiB 明文 keep-alive，4 个服务端交替 4 轮，取中位数；H13 是同一份 net/http 在改动前的 Racket 上）：

| 服务端 | 请求/s | 指令/请求（含内核） | 周期/请求 | 系统调用/请求 | 与同轮 H13 之比 | 与同轮 Node 之比 |
|---|---|---|---|---|---|---|
| H14 | 170,720 | 62,624 | 24,081 | 3.06 | 1.011（0.985–1.027） | 1.095 |
| H13 | 169,980 | 64,618 | 24,211 | 3.06 | 1.000 | 1.084 |
| Node | 152,449 | 68,776 | 27,099 | 2.04 | 0.925 | 1.000 |
| Go（1 个 P） | 150,116 | 73,390 | 27,447 | 3.03 | 0.879 | 0.957 |

- 每个请求少 1,994 条指令（3.1%），4 轮里每轮少 1,976–2,046 条。H12 阶段用拦截库做的 A/B 推算是少 2.6k。
- 周期只少 130（0.5%），请求/s 与 H13 的差别在轮间波动范围内。指令减少已验证；吞吐提升未确证。
- 系统调用次数不变：仍是每个请求 2 次读（其中 1 次 EAGAIN）和 1 次写，只是每次更便宜。

Linux（已验证；lan-12，`perf stat`，交替 6 轮；对照是同一份 net/http 在改动前的 Racket 上）：

| 服务端 | 请求/s | 用户态指令 | 内核态指令 | 内核态周期 | 与同轮对照之比 |
|---|---|---|---|---|---|
| `read`/`write` | 86,148 | 25.9k | 22.8k | 34.4k | 0.963（0.867–0.994） |
| `recv`/`send`（对照） | 89,448 | 26.0k | 21.8k | 32.8k | 1.000 |

每轮内核态指令都多 0.9k–1.3k，请求/s 每轮都更低。

原因：
- macOS（已验证，XNU `bsd/kern` 源码）：`sendto` 每次调用用 `uio_create` 在堆上分配 uio，构造 msghdr，经 `sendit` 调用 `pru_sosend`。`write` 用栈上的 uio，经 `soo_write` 调用同一个 `pru_sosend`，参数相同。`recvfrom` 一侧经 `recvit`，同样在堆上分配 uio（推断：源码页被截断，这部分只有摘要）。
- Linux：`read`/`write` 多经过 VFS 层，再到 `sock_read_iter`/`sock_write_iter`。具体是哪几步多出 1k 条指令，没有逐项测量（未知）。

行为：flags 为 0 时，两组调用的语义相同。macOS 上 SIGPIPE 的处理也相同：两条路径都只看 `SOF_NOSIGPIPE`，flags 为 0 时都不带 `MSG_NOSIGNAL`（已验证，XNU 源码）。UDP 的 `sendto`/`recvfrom` 不变。`rkttls` 自己的 `recv`/`send` 不变。

测试（已验证）：
- macOS 和 Linux 都用改成 `read`/`write` 的构建跑过，全部通过：
  - net/http：macOS 214 项，Linux 208 项；
  - `udp.rktl` 856 项、`tcp-wait.rktl` 46 项、`port.rktl` 833 项；
  - Linux 上的 rktio C 演示程序。
- 限定到 macOS 之后：两边都重新构建，用 `nm` 确认 macOS 的 `rktio_network.o` 引用 `read`/`write`，Linux 的引用回到 `recv`/`send`。Linux 上的代码与改动前相同，没有重跑测试。
- 没有做注入错误：改动只是替换两个调用。

未验证：其他 BSD；Racket BC；Windows（不受影响，那里仍用 `recv`/`send`）。

剩下的差距：
- macOS 上每个请求仍比 Node 多 1 次系统调用，即 EAGAIN 的读。报告的第二项候选是短读之后跳过下一次读，还没做。
- Linux 上与 Zig 的差距（56.6%）不变。

### H15 的实现（2026-12-21）

目标：报告「macOS 内核态差距」一节的第二项候选。每个请求在读完请求后还会再读一次，这次读得到 EAGAIN，然后才去等事件。如果上一次读得到的字节少于缓冲区大小（短读），内核里当时已经没有数据了；只要之后没有新的读事件，下一次读必然是 EAGAIN，可以不做系统调用直接返回 0。分支 `perf/net-http`，接在 H14（`1df74e6ac8`）之后，只改 rktio，net/http 不变。

结果：两个平台上每个请求都少 1 次系统调用。macOS 从 3.06 次降到 2.06 次（Node 2.04），Linux 从 2.99 次降到 2.03 次（Zig 1.98）。

macOS（已验证；50 个连接，1 KiB 明文 keep-alive，4 个服务端交替 4 轮，取中位数；H14 是同一份 net/http 在改动前的 Racket 上）：

| 服务端 | 请求/s | 指令/请求（含内核） | 周期/请求 | 系统调用/请求 | 与同轮 H14 之比 | 与同轮 Node 之比 |
|---|---|---|---|---|---|---|
| H15 | 174,909 | 60,193 | 23,376 | 2.06 | 1.013（0.974–1.021） | 1.060（1.028–1.084） |
| H14 | 172,460 | 62,571 | 23,694 | 3.06 | 1.000 | 1.059 |
| Node | 163,607 | 68,504 | 25,465 | 2.04 | — | 1.000 |
| Go（1 个 P） | 152,158 | 73,360 | 27,015 | 3.03 | — | — |

- 每个请求少 2,379 条指令（3.8%），4 轮里每轮都少 2.2k–2.4k。
- 周期中位数少 318（1.3%），4 轮里有 1 轮多 351。请求/s 与 H14 的差别在轮间波动范围内。指令和系统调用减少已验证；macOS 上吞吐提升未确证。
- 同一天先跑的一组 4 轮，第 2–4 轮与另一个会话的批量 `cp` 任务重叠（负载 14），不采用；其中负载正常的第 1 轮：H15 181,478 请求/s、60,088 条指令，H14 168,160、62,662。

Linux（已验证；lan-12，`perf stat`，交替 6 轮；对照是同一份 net/http 在 H14 的 Racket 上，Linux 上 H14 的 rktio 与 H11 相同）：

| 服务端 | 请求/s | 用户态指令 | 内核态指令 | 用户态周期 | 内核态周期 | 系统调用/请求 | 与同轮对照之比 |
|---|---|---|---|---|---|---|---|
| H15 | 93,611 | 26.1k | 20.2k | 16.8k | 30.6k | 2.03 | 1.050（1.013–1.178） |
| H14（对照） | 89,042 | 26.0k | 21.8k | 17.2k | 32.7k | 2.99 | 1.000 |
| Go（1 个 P） | 62,057 | 43.7k | 23.2k | 32.4k | 39.2k | 2.95 | — |
| Zig | 158,669 | 1.2k | 20.1k | 0.8k | 27.3k | 1.98 | — |

- 每轮内核态指令都少 1.5k–1.9k，内核态周期都少 1.2k–5.1k，请求/s 每轮都更高。
- H15 是 Go 的 1.508 倍（1.463–1.529），是 Zig 的 0.590（0.585–0.596）。H13 时是 Go 的 1.437 倍、Zig 的 0.566。

做法（`rktio_fd.c`、`rktio_ltps.c`、`rktio_network.c`）：
- 只对 H11 保留了边沿触发读注册（`RKTIO_LTPS_CREATE_READ_KEPT`）的流套接字生效：ltps 在描述符上记 `read_kept`，注册删除或 ltps 关闭时清掉。UDP 不跳过。
- 读得到的字节少于请求的长度时，记 `read_empty`；下一次读时如果 `read_empty` 还在、ltps 取到的读事件计数没变，就直接返回 0。之后的等待沿用 H11 的逻辑：注册还在，不重新注册，新数据到来会产生事件。
- 只有随后会等待的读才跳过（2026-12-23 修正）。数据到了、但调度器的轮询还没有取到事件时，跳过的读返回 0：对随后等待的读没有影响，那个事件会结束等待；对 `read-bytes-avail!*`、`peek-bytes-avail!*`、`(sync/timeout 0 (eof-evt in))` 这类不等待的操作，结果是漏报已经到达的数据或 EOF。所以端口层把「调用方会不会等待」一路传到 rktio：会等待的读用 `rktio_read_in_or_wait_r`，可以跳过；其余的读都做系统调用。用例在 `tcp-wait.rktl` 和 rktio 演示程序里。
- 短读不等于读空的三种情况：
  - 对端关闭（FIN）和最后的数据在同一个事件里：短读之后还有 EOF 没读，不会再有新事件。
  - 连接出错（RST）：同上，错误没读到。
  - TCP 紧急数据：读在紧急标记处停下，标记之后的数据还在缓冲区里，也不会再有新事件。
- 这三种情况的处理：
  - Linux：保留注册时加上 `EPOLLRDHUP | EPOLLPRI`。事件带 `EPOLLRDHUP`/`EPOLLHUP`/`EPOLLERR`/`EPOLLPRI` 时记 `read_final`，此后这个描述符不再因短读跳过。
  - macOS：事件带 `EV_EOF` 或 `EV_ERROR` 时同样记 `read_final`。kqueue 不报告紧急数据：实测带 `EV_OOBAND` 注册也不在输出里置这个标志，读在标记处停下后也没有新事件。但 kqueue 事件的 `data` 是可读的字节数（实测包括标记前后的数据）。所以 ltps 把 `data` 记到描述符上，读取方从这个数里减去读到的字节，减到 0 以前的短读不算读空。
- `rktio_poll_read_ready` 用 `poll` 看到可读时清掉 `read_empty`，这样 `byte-ready?` 之后的读一定会做系统调用。
- **跳过改成按端口申请（2026-12-26 修正）**。不做系统调用也就学不到「数据其实已经到了」：内核在数据到达时就把事件放进队列，但 `rktio_ltps_poll` 要等客户端来取，在 Racket 里就是调度器用完一个时间片的燃料之后，于是其他每个可运行线程都先跑一轮。跳过的那次读因此要等整整一轮调度，而一次系统调用本来会立刻把数据取回来。两者不可兼得（省下的那次系统调用正是会发现数据的那一次），所以跳过不再是进程级默认，而是每个描述符自己申请：rktio 的 `rktio_socket_set_read_skip` / `rktio_socket_read_skip`，Racket 层是 `tcp-port-skip-waiting-read!` 和 `tcp-port-skips-waiting-read?`（见 `networking.scrbl` 的「Skipping a Read on a TCP Port」）。没有申请过的描述符一律做系统调用。
  - 不申请时延迟是平的（已验证；lan-11，`io18h.rkt block`，数据已在内核接收缓冲里，0/1/2/4/8 个浮点忙线程，p50，两轮）：0.0018/0.0018/0.0015/0.0014/0.0014 ms 与 0.0014/0.0014/0.0014/0.0015/0.0014 ms。同一进程里对同一端口 `(tcp-port-skip-waiting-read! in #t)` 之后：0.0022/1.0180/2.0252/4.0655/8.1034 ms 与 0.0022/1.0179/2.0250/4.0637/8.1256 ms，与同格 `yield`（一轮调度，1.0120/2.0229/4.0431/8.1141）同量级。
  - **net/http 的三个监听器默认申请跳过**（`transport/component/tcp.rkt`、`rkttls.rkt`、`rkttls-engine.rkt` 的 `#:skip-waiting-read?`，默认 `#t`；`http-serve` 也有同名关键字可以关掉）。`upgrade!` 把套接字交给应用协议时把它撤销，因为那之后的读不再由这一层安排。
  - 系统调用（已验证；lan-11，`ab -q -k -c 50 -n 20000`，`LD_PRELOAD` 计数 `recv`，服务端不开事件循环，所以每个请求都走端口）：申请跳过 20,152 次（50 次 EAGAIN）= 每请求 1.008 次；不申请 40,111 次（20,009 次 EAGAIN）= 每请求 2.006 次；父提交 `04dcf969a7`（无条件跳过）20,152 次（50 次），与申请跳过一致。
  - 吞吐（已验证；lan-11，`ab -q -k -c 50 -n 1000000`，服务端自己的 CPU 时间取自 `/proc/<pid>/stat`，与父提交单独构建的 lane 交替 8 轮配对）：**申请跳过 ÷ 父提交 = CPU/请求中位 1.009、请求/s 中位 0.993**，与父提交分辨不开，即 net/http 默认申请之后没有丢掉 H15 的收益；**不申请 ÷ 父提交 = CPU/请求中位 1.033（8 轮全部偏高）、请求/s 中位 0.974（8 轮全部偏低）**。内核态每百万请求中位数：父提交 1.515 s、申请 1.510 s、不申请 1.585 s，即多出来的那次 EAGAIN 读约 **0.070 µs** 内核 CPU。
  - 对 net/http 自己的延迟（已验证；同机，`loadgen`，10 s/格，两轮，服务端不开事件循环）：

| 连接数 | 申请 p50/p99 ms | 不申请 p50/p99 ms | 父提交 p50/p99 ms |
|---|---|---|---|
| 1 | 0.0083/0.0145、0.0082/0.0139 | 0.0082/0.0138、0.0082/0.0137 | 0.0082/0.0152、0.0083/0.0153 |
| 8 | 0.0254/0.0425、0.0249/0.0398 | 0.0257/0.0415、0.0259/0.0420 | 0.0252/0.0410、0.0250/0.0410 |
| 50 | 0.1583/0.2518、0.1574/0.2488 | 0.1630/0.2559、0.1654/0.2512 | 0.1578/0.2396、0.1610/0.2497 |
| 200 | 0.6404/0.9934、0.6380/0.9765 | 0.6651/1.0555、0.6638/1.0003 | 0.6474/0.9888、0.6476/1.0036 |

  - 流水线客户端（`pipeclient.py`，深度 2，另有 0/50/200 条 `loadgen` 连接让其他线程可运行，两轮）：bg=0 时申请 p50 0.0043/0.0052 ms、不申请 0.0044/0.0045 ms、父提交 0.0056/0.0052 ms；bg=50 时 0.1671/0.1666、0.1754/0.1714、0.1655/0.1693；bg=200 时 0.6490/0.6465、0.6688/0.6779、0.6448/0.6463。读法：流水线下一次请求通常已经在端口缓冲里，读不到内核，所以这里看不到探针那种毫秒级的差，三条 lane 的差值在 0.1 µs 到 32 µs 之间；bg≥50 时不申请一侧的 p50 最高（比父提交高 1.3%–4.9%），bg=0 时三者分辨不开。

测试（已验证）：
- rktio C 演示程序：`check_ltps_short_read` 覆盖申请跳过之后的行为（三处 `accept_loop` 之后调 `rktio_socket_set_read_skip(rktio, fd, 1)`）：没有保留注册时短读不跳过；有注册时短读后跳过、取到事件后读到新数据；读满缓冲区不跳过；`poll` 看到可读后不跳过；删除注册和关闭 ltps 后不跳过；紧急数据前后的数据都能读到；数据和 FIN 在同一个事件里时读到 EOF。新增 `check_ltps_read_skip_per_fd` 覆盖不申请一侧：同一个 `rktio_t` 里两条连接，一条申请一条不申请，都按同样的步骤武装之后，申请的那条会等待的读返回 0、不申请的那条返回 5；读回值按描述符各自不同；申请后再撤销等于从未申请。macOS 和 Linux 各跑 3 次，全部 0 条 `>> ERROR`。
- 注入错误 6 个（去掉跳过、预算、`read_final`、`poll` 清除、删除时清 `read_kept`、关闭 ltps 时清 `read_kept`）：macOS 6 个全部测出；Linux 测出 5 个，没测出的是「去掉预算」，Linux 上 epoll 不给字节数，预算恒为 0，这个变异在 Linux 上等价。
- 套件：macOS core 10 套、lan-11 CS core 10 套、lan-11 BC core 6 套全过；macOS net（http/quic/ssh 42 个文件）0 失败。`tcp-wait.rktl` 的用例在同一个进程里量两种极性，并把四个数打进日志。
- 压测用的构建不含「关闭 ltps 时清 `read_kept`」这一处修正，它只在 ltps 关闭时执行，不在请求路径上（推断对压测数字没有影响）；测试用的是含修正的构建。

未验证：其他 BSD；Windows（那里没有保留注册，申请只被记录和读回）；不支持 `EPOLLRDHUP` 的旧 Linux（编译会失败，不会静默出错）。BC 本轮已在 lan-11 构建并跑过 core 6 套：它的读从不告诉 rktio 自己会等待，所以申请只被记录和读回，不改变行为。

剩下的差距：
- macOS 上系统调用次数已与 Node 相同（2.06 对 2.04），每个请求的指令比 Node 少 8.3k。
- Linux 上与 Zig 的差距主要在用户态：H15 用户态 26.1k 条指令、16.8k 个周期，Zig 是 1.2k 和 0.8k；内核态指令 20.2k 对 20.1k，已经持平。

### H16 的分析（2026-12-21）

目标：H15 之后，Linux 上快速通道与 Zig 的差距在用户态（每请求 26.1k 条指令对 1.2k）。H16 只做分析，把这 26.1k 逐项归到函数，不改代码。构建是 H15（`5ccd54f15b`），net/http 与 `perf/net-http` 的 HEAD 相同（md5 核对过）。

结论（Linux，lan-12）：
- 26.1k 里有 13.7k 是 Racket 运行时的下限：每个连接一个线程、只做 `read-bytes-avail!` 和 `write-bytes` 的最小循环（floor）就是 13.7k（已验证）。其余 12.4k 在 net/http 的快速通道上（两者之差）。
- 下限的 13.7k 里，有 6.0k 是调度器每轮的三项固定开销，与请求内容无关：will executor 和 guardian 的轮询 2.4k，线程参数赋值 2.1k，fd 信号量登记 1.5k（已验证，单步跟踪的包含计数）。
- net/http 的 12.4k 里，最大的一项是扫描 63 字节的请求头：4.9k 条，每字节 78 条（已验证）。Zig 处理同一个请求，连同它自己的循环一共 1.2k。

实测（已验证；`perf stat`，快速通道、floor、Zig 交替 4 轮，取中位数；Racket 都是 H15 的构建）：

| 服务端 | 请求/s | 用户态指令/请求 | 用户态周期/请求 | 内核态指令/请求 | 与同轮 Zig 之比 |
|---|---|---|---|---|---|
| H15 快速通道 | 93,448 | 26.1k | 17.0k | 20.1k | 0.594（0.557–0.602） |
| floor（最小循环） | 121,858 | 13.7k | 9.2k | 19.4k | 0.771（0.760–0.781） |
| Zig | 158,111 | 1.2k | 0.8k | 20.1k | 1.000 |

- 4 轮中每个服务端的用户态指令，最大和最小相差不到 1%。
- floor 是当前架构（每个连接一个 Racket 线程）的上限，是 Zig 的 77%。

测法：
1. 单步跟踪：`step.c` 用 ptrace 单步服务端的主线程，记下每条用户态指令的 `rip` 和 `r13`（Chez Scheme 在 x86_64 上的帧指针），每次 6M 步。函数名从 Chez 代码对象的头里读（`/proc/PID/mem`），C 代码用 `nm`。按入口计请求：快速通道数 `fast-respond!` 的入口（64 个请求），floor 数 `write-bytes` 的入口（431 个请求）。floor 的跟踪是每请求 13,712 条，与 `perf stat` 的 13.7k 一致。快速通道的跟踪是 29.0k，比 `perf stat` 多 2.9k：跟踪下服务端每秒只处理几个请求，Date 文本（每秒算一次）差不多每个请求都要重算，计到 2.6k；压测下这一项约 0.4k。
2. 包含计数：从一个函数的入口数到它的帧弹出（之后第一条 `r13` 低于入口时的 Scheme 指令），被调用的函数也算在内。
3. 阶段：每条指令计给栈上最内层的「锚点」函数（扫描、路由、写响应、读写端口、调度、GC 等）。
4. 压测下的采样：`perf record` 2 次各 10 s，每请求的总数与 `perf stat` 相同（26.1k）。其中 3.4k 的采样地址在内核里（`0xffffffff8…`）：这是用户态指令，计数器溢出的中断在进入内核之后才到，所以归不到函数。

运行时下限（floor，单步跟踪，每请求指令）：

| 项 | 指令 | 位置 |
|---|---|---|
| will executor 和 guardian 的轮询：每轮 2 次 `poll-guardian`（`poll-will-executors`，927），2 次 `will-try-execute`（custodian 和 parallel-thread 的 will executor，1,471） | 2.4k | `thread/schedule.rkt` 的 `poll-and-select-thread!`，`cs/rumble/will-executor.ss` |
| 线程参数赋值：每请求 4.07 次 `set-thread-parameter!`，每次 507 条；每次都取 tc mutex 并走一次 `dynamic-wind` | 2.1k | `ChezScheme/s/front.ss` 的 `set-thread-parameter!`；`current-thread/in-racket` 等是 `make-pthread-parameter`（`thread/parameter.rkt`），`current-future` 已是虚拟寄存器 |
| fd 信号量登记 `fd-semaphore-update!*` | 1.5k | 线程层 |
| 端口读写（`read-some-bytes!`、`do-read-bytes-avail!`、`write-some-bytes` 到 rktio） | 3.3k | io 层 |
| 调度的其余部分（选线程、换入换出、continuation、锁、GC 的 dirty card 扫描） | 4.4k | 差值 |

- 加锁：每请求 28.7 次 `mutex-acquire`。其中直接来自 `poll-guardian` 4.2 次，`set-thread-parameter!` 里的匿名过程 4.1 次，`will-try-execute` 2.1 次。每轮的 will 轮询都拿全局锁（`with-global-lock`：关中断、`mutex-acquire`、`pthread_mutex`），不管有没有待执行的 will。
- guardian 里的对象只在 GC 之后才会就绪，所以两次 GC 之间的轮询都是空转（推断：依据是 Chez guardian 的语义，没有逐次核对返回值）。

net/http 快速通道（单步跟踪，每请求指令）：

| 项 | 指令 | 说明 |
|---|---|---|
| `scan-request-head!`，63 字节的请求头 | 4.9k | 每请求调用 2 次：一次 4,914 条，另一次在空缓冲上 62 条。主要是 `scan-fields` 1.0k、循环 1.0k、`run` 0.7k、`range-ci=?` 0.7k、`plain-host?` 0.4k、`version-at` 0.2k |
| 路由和写响应（`fast-router` 生成的过程，含 `fast-respond!` 2.0k） | 2.7k | `fast-respond!` 里复制 1 KiB 响应体 `bytes-copy!` 0.4k 加 `memmove`，`add-digits!`（Content-Length）0.3k |
| `catch`，每请求 2 次（`fast-batch!` 和读） | 1.2k | `call/1cc`、`call-with-exception-handler`、栈分段（`S_split_and_resize`） |
| 其余：Date、截止时间、引擎状态检查、驱动，以及比 floor 多出的调度和 continuation | 3.6k | 差值 |

`perf record` 的采样按函数分到同样的阶段（各函数按它在跟踪里的阶段比例分摊），结果一致：调度 10.5k、扫描 2.9k、读端口 2.2k、写响应 1.8k、写端口 1.3k、`catch` 1.0k，内核地址上的 3.4k 和没有在跟踪里出现的函数 1.3k（`memmove` 0.7k、GC）除外（推断：分摊假定压测时与跟踪时各函数的阶段比例相同）。

可以去掉的部分（推断：减少量取自上面的包含计数，没有实现）：
1. 运行时，floor 与快速通道都受益：两次 GC 之间不轮询 will executor 和 guardian（约 −2.4k）；`current-thread/in-racket` 等改为虚拟寄存器，像 `current-future` 一样（约 −2k）。合计约 −4k，floor 从 13.7k 到约 9.3k。要改 `racket/src/thread` 和 `racket/src/cs`，并重新构建 Racket。
2. net/http：请求头扫描（4.9k）。63 字节按每字节 10 条算约 0.6k，再加字段检查，目标 1.5k 以内。
3. net/http：每请求 2 次 `catch`（1.2k）。

即使 1–3 都做到，用户态仍在 15k 左右，是 Zig 的 12 倍以上；剩下的主要是每个请求都要经过一轮线程调度。要接近 Zig，需要报告里阶段 3 的事件循环架构：一个线程服务多个连接，请求之间不换线程。

分析程序在 lan-12 的 `~/a3`：`step.c`、`trace.sh`、`names.rkt`（已有），`fnc.rkt`（按函数）、`ph16.rkt`（按阶段）、`callers.rkt`（调用来源）、`incl.rkt`（包含计数）、`combine.rkt`（把采样分到阶段），本次新增；还没有放进仓库。

### H17 的实现（2026-12-22）

目标：实现 H16 推断的两项运行时改动，floor 和快速通道每请求各少约 4k 条用户态指令。两项是：两次 GC 之间不轮询 will executor 和 guardian；线程参数不经 Chez Scheme 的 `set-thread-parameter!`。

结论（Linux，lan-12，已验证）：
- floor：用户态指令 13,754 → 9,489（−4,265，−31.0%），请求/s 122,587 → 128,416（1.048 倍），是 Zig 的 0.811（H15 0.774）。
- 快速通道：用户态指令 26,142 → 21,778（−4,364，−16.7%），请求/s 93,150 → 98,467（1.057 倍），是 Zig 的 0.622（H15 0.588）。
- 4 轮里每一轮 H17 都快于 H15：快速通道 1.029–1.069 倍，floor 1.040–1.057 倍。内核态指令没有变化。
- floor 的单步跟踪：will 轮询 2,398 → 139 条，`set-thread-parameter!` 每请求 4.07 次 → 0 次，`mutex-acquire` 674 → 196 条。

实测（`perf stat`，H15 和 H17 的快速通道、floor 和 Zig 交替 4 轮，取中位数；两个构建只有运行时不同，net/http 都是 `~/a3/h13`）：

| 服务端 | 请求/s | 用户态指令/请求 | 用户态周期/请求 | 内核态指令/请求 | 与同轮 Zig 之比 |
|---|---|---|---|---|---|
| H17 快速通道 | 98,467 | 21.8k | 14.8k | 20.1k | 0.622（0.605–0.635） |
| H15 快速通道 | 93,150 | 26.1k | 17.0k | 20.2k | 0.588（0.582–0.599） |
| H17 floor | 128,416 | 9.5k | 7.2k | 19.5k | 0.811（0.806–0.815） |
| H15 floor | 122,587 | 13.8k | 9.1k | 19.4k | 0.774（0.771–0.775） |
| Zig | 158,451 | 1.2k | 0.8k | 20.1k | 1.000 |

macOS（已验证；`dt/tc.rkt`，50 个连接，1 KiB 明文 keep-alive，5 个服务端交替 4 轮，取中位数；指令含内核）：

| 服务端 | 请求/s | 指令/请求 | 周期/请求 | 系统调用/请求 |
|---|---|---|---|---|
| H17 快速通道 | 167,203 | 55,338 | 24,186 | 2.06 |
| H15 快速通道 | 165,922 | 60,496 | 24,464 | 2.06 |
| H17 floor | 174,931 | 42,213 | 23,059 | 2.06 |
| H15 floor | 172,514 | 47,375 | 23,368 | 2.06 |
| Node | 154,072 | 68,928 | 26,752 | 2.04 |

- 每请求少 5.16k 条指令（快速通道 −8.5%，floor −10.9%）。4 轮里每轮都少：快速通道 4.96k–5.20k，floor 5.13k–5.20k。
- 测量时本机负载平均约 10（另一个会话的任务在跑）。请求/s 的轮间比为 0.959–1.019，所以 macOS 上的吞吐提升未确证。H17 快速通道是 Node 的 1.085 倍（1.074–1.097）。
- 用户态时间每请求 49.8 → 44.5 ns。系统态时间 90.2 → 93.7 ns，floor 101.5 → 105.4 ns，4 轮都更高；系统调用次数相同，原因未知。

改动（`racket/src/cs`，6 个文件，增 171 行、删 79 行）：
1. will 轮询（`rumble/will-executor.ss`、`rumble/memory.ss`）：
   - `collect/report*` 是所有回收的入口，每次回收后把 `gc-epoch` 加 1。
   - guardian 只在回收时得到对象。所以每个 guardian 和它的 will 表合成一个 `will-queue`，记下上次取空时的 epoch。epoch 没变就不轮询，也不拿全局锁。
   - `will-try-execute` 在 epoch 没变、ready 表为空时直接返回 `#f`。
2. 线程参数（`rumble/thread-local.ss`、`thread.sls`、`rumble.sls`）：
   - Chez 的 16 个虚拟寄存器已经用完：rumble 13 个，线程层 3 个。
   - 改用已有的每 pthread 向量 `thread-local-table`，`define-thread-local` 从高位分配，最低 3 格留出来。
   - `thread.sls` 识别 `current-thread/in-racket` 和 `current-breakable-atomic` 的定义，改成读写第 0、1 格：一次向量读或写，不取 tc mutex，也不走 `dynamic-wind`。
3. 引擎的计时器处理器（`rumble/engine.ss`）：
   - H16 记的 4.07 次 `set-thread-parameter!` 里，有 2.04 次是 Chez 的 `timer-interrupt-handler`。它也是线程参数，引擎每次开始和阻塞各设一次。
   - 现在 `engine-timer-handler` 装上后不再更换，是否让计时器阻塞引擎由第 2 格决定。

只做 1、2 的第一次构建：floor 10,546 条，快速通道 22,884 条。之后跟踪 `set-thread-parameter!` 的调用来源，才找到第 3 项。

行为差异：
- 新 pthread 的这 3 格从 `#f` 开始：`current-thread/in-racket` 为 `#f`，`current-breakable-atomic` 为 0，计时器处于关闭状态。原来 Chez 的线程参数会继承创建者的值，现在不再继承。
- `thread/os-thread.rkt` 原来就显式把 `current-thread/in-racket` 设为 `#f`（注释 "don't inherit"），`thread/future.rkt` 也一样。推断：没有代码依赖继承。依据是 place、parallel、future 测试都通过；没有逐个检查 pthread 的创建点。

测试（Linux 和 macOS 都从同一份 H17 源码构建）：
- Linux：`thread` 2114、`sync` 2497、`will` 116、`param` 488、`parallel` 1729、`place` 188、`udp` 856、`tcp-wait` 46、`port` 833 项全部通过。`future.rktl` 不汇总，H15 和 H17 都退出码 0，没有失败行。`place1`、`place2`、`place-and-future`、`place-channel-compete` 通过。net/http 13 个文件 208 项通过。
- macOS：`thread` 2114、`sync` 2511、`will` 116、`param` 488、`parallel` 1729、`place` 188、`udp` 856、`tcp-wait` 46、`port` 833 项全部通过；net/http 13 个文件 214 项通过。
- 注入错误（Linux，`inject-h17.rkt`；每个错误重新构建，依次跑 `will`、`thread`、`parallel`、`sync`，遇到第一个失败的文件就停，每个文件 300 s）：6 个测出 5 个。
  - 测出：回收后不加 `gc-epoch`（`will` 超时）；快速返回不看 ready 表（`will` 失败）；计时器开关不打开、处理器不安装（两项都是 `thread` 超时：没有抢占）；`current-breakable-atomic` 和计时器共用一格（`thread` 失败）。
  - 没测出：`current-breakable-atomic` 的缺省值改成 1。这是等价变异，不是测试缺口。`thread/thread.rkt` 的 `check-for-break` 开头就排除了原子模式（`in-atomic-mode?`，提交 `c02631755f`），走到 `(>= (add1 (current-breakable-atomic)) (current-atomic))` 时 `current-atomic` 总是 1，缺省值是 0 或 1 都成立。
- 补充测试（2026-12-22，`thread.rktl` 增 4 项，Linux 和 macOS 都是 2118 项通过）：挂着 break 进入 0 到 3 层原子区，在里面允许 break；原子区里不送出，退出后送出。再注入 3 种错误（Linux，`inject-h17b.rkt`，只跑 `thread`）：
  - 只改缺省值：通过。只去掉 `in-atomic-mode?` 判断：通过，因为后面的比较仍然挡住 break。
  - 两处都改：失败 1 项，就是新测试的 1 层原子区（得到 `(1 break no-break)`，应为 `(1 no-break break)`）。
- 与文档不符（H17 之前就有，没有改）：文档说 `start-breakable-atomic` 不暂停 break 的送出，实测挂着的 break 在里面不送出，Homebrew 装的 9.3.38.1（没有 H17）也一样。推断：原因是同一个 `in-atomic-mode?` 判断，它不区分可 break 的原子区。

floor 还剩 9.5k 条，Zig 是 1.2k。按 H16 的分项，剩下的是：
- fd 信号量登记 1.6k；
- 端口读写 3.3k；
- 其余调度、continuation 和 GC 的 dirty card 扫描。

### H18 的实现（2026-12-22）

目标：H16 分出的 net/http 最大一项，请求头扫描，从 4.9k 条用户态指令降到 1.5k 以内。只改 net/http，运行时不动。

结论：
- 扫描压测的 65 字节请求头：Linux 5,006 → 1,169 条，macOS 4,878 → 1,251 条（已验证）。
- 快速通道（Linux）：用户态指令 21,787 → 18,008（−3,779，−17.3%），4 轮每轮都少（已验证）。
- 请求/s（Linux）：中位数 97,821 → 102,130（1.044 倍），是 Zig 的 0.644（H17 0.617）。4 轮里 3 轮更快，1 轮更慢（各轮之比 1.081、0.946、1.024、1.064），所以提升幅度未确证。

单次扫描（微基准：循环 10 万次，取 5 次的中位数，减去空循环；Linux 用 `perf_event_open` 只计用户态，macOS 用 `proc_pid_rusage`）：

| 请求头 | 字节 | Linux H17 | Linux H18 | macOS H17 | macOS H18 |
|---|---|---|---|---|---|
| 压测（Host、Connection: keep-alive） | 65 | 5,006 | 1,169 | 4,878 | 1,251 |
| curl（Host 带端口、User-Agent、Accept） | 83 | 5,876 | 1,767 | 5,794 | 1,877 |
| 浏览器（10 个字段） | 474 | 20,864 | 7,473 | 21,108 | 8,211 |

端到端（Linux，lan-12，`perf stat`，交替 4 轮，中位数；都在 H17 的运行时上，只有 net/http 不同）：

| 服务端 | 请求/s | 用户态指令/请求 | 用户态周期/请求 | 内核态指令/请求 | 与 Zig 中位数之比 |
|---|---|---|---|---|---|
| H18 快速通道 | 102,130 | 18.0k | 13.2k | 20.0k | 0.644 |
| H17 快速通道 | 97,821 | 21.8k | 14.7k | 20.1k | 0.617 |
| floor | 128,345 | 9.5k | 7.1k | 19.4k | 0.810 |
| Zig | 158,464 | 1.2k | 0.8k | 20.1k | 1.000 |

macOS（`dt/tc.rkt`，交替 4 轮，含内核）：每请求 55,450 → 52,169 条（−3,280，−5.9%），4 轮每轮都少；Node 70,150 条。测量时本机负载从 5 升到 24（其他任务），请求/s 不可用，没有结论。

原来的开销在哪里（macOS 微基准，每字节指令）：
- 带检查的 `bytes-ref` 和 fixnum 运算的循环是 49 条，不带检查是 19 条。`known-field`、`plain-host?` 和找 `?` 的循环都是带检查的。
- 字段名逐个与所有已知字段比较：`Accept: y` 一行 1,082 条。扫描只关心 6 个名字。
- Host、Connection 和它们的值先按字节类扫一遍，再比较一遍。

改动：
1. `wire/util/head-match.rkt`（新）：解析器和扫描共用的事实各写一次。6 个影响扫描的字段名和类别是一张表（`define-field-classes`），宏由它生成按长度分派、逐字节展开的匹配；`version-at` 也移到这里。解析器的 `known-fields` 从同一张表取类别。`parser.rkt` 的 `fast` 子模块删除。
2. `span`：按字节类前进的循环，每轮 4 个字节。每字节约 14 条，其中 Chez 生成的查表本身是 12–13 条。
3. `byte-classes` 加两类：`?` 以外的 target 字节（路径和 `?` 一次扫完）；普通主机名的字节。
4. Host、Connection 和 `keep-alive` 先比较，匹配后从它们后面继续扫，不重读。
5. `scan.rkt` 声明 `(#%declare #:unsafe)`。入口检查全部参数的类型和范围，之后每次读都在 `[start, end)` 内。限额比较用通用的 `<=`，所以限额可以大于 fixnum。

行为与原来相同（已验证）：新旧扫描器在 1,200 万个生成并变异的请求头上，返回值和记录的下标全部相同，其中接受 162 万个；包括随机起点、`end` 之后还有能接上的字节、很小的限额。

测试：
- `fast-test.rkt` 增 4 项：字段类别的各种大小写、Host 的各种值、范围外的字节不影响结果、限额。net/http 在 Linux 上 212 项、macOS 上 218 项，13 个文件全部通过。
- 注入 16 个错误（macOS，跑 `fast-test` 和 `wire-test`）：测出 15 个，都由 `fast-test` 测出。
- 没测出：去掉 `at?` 的边界检查。推断是等价变异（按代码推导）：越过 `end` 之后结果仍是 `'more`。但它会多读最多 10 个字节，越过范围，所以保留这个检查。

快速通道比 floor 还多 8.5k 条。按 H16 的分项，最大的是路由和写响应 2.7k、`catch` 1.2k（推断：H16 之后没有重新跟踪）。

### H19 的设计：事件循环（2026-12-22，已实现，与设计不同的地方见「H19 的实现」）

目标：一个 Racket 线程服务多个连接，请求之间不换线程，去掉「每个连接一个线程」的上限（floor，Zig 的 0.81）。

结论：
- 原型在 Linux 上是 Zig 的 0.91–0.93，H18 是 0.65；用户态指令 18.0k → 6.1–6.2k（已验证，2 轮）。原型用的是 H18 的扫描、路由和写响应，但没有超时、半个请求头和写不完的处理，实现后会低一些（推断）。
- 不需要改 Racket 运行时，也不需要 C 代码。
- macOS 上指令少 26%，请求/s 没有提升（两轮之比 1.014 和 1.000，测量时本机负载 16–28），收益未确证。

原型实测（Linux，lan-12，`perf stat`，50 个连接，交替 2 轮，中位数）：

| 服务端 | 请求/s | 用户态指令/请求 | 与 Zig 之比 |
|---|---|---|---|
| 循环，固定响应 | 156,166 | 2.1k | 0.987 |
| 循环，快速通道 | 146,469 | 6.2k | 0.925 |
| 循环，快速通道，直接调用 `read`/`write` | 144,085 | 6.1k | 0.910 |
| H18 快速通道 | 102,737 | 18.0k | 0.649 |
| Zig | 158,285 | 1.2k | 1.000 |

其他连接数（同一台机器，各 2 s，1 轮，请求/s）：

| 连接数 | 循环 | H18 | Zig |
|---|---|---|---|
| 1 | 42,971 | 41,917 | 58,893 |
| 8 | 150,227 | 105,022 | 160,758 |
| 500 | 141,494（p99 3.5 ms） | 95,108（p99 12.2 ms） | 153,925（p99 3.2 ms） |

- 每个空闲连接的常驻内存：循环 13–21 KB，H18 51 KB，Zig 11 KB（3,000 个连接，1 次；受 GC 时机影响，只能看量级）。
- 对其他 Racket 线程的影响：循环满载时，另一个线程的 10 ms 定时器平均晚 1.6–1.7 ms，最多晚 21 ms（500 个连接）。

原理：
1. 循环有自己的 `epoll`（macOS 是 `kqueue`）集合，用 FFI 以超时 0 直接查询，一次取最多 256 个就绪连接，逐个处理。
2. 没有就绪连接时，才用 `unsafe-poller` 把这个集合的 fd 交给 Racket 的调度器等待。`epoll` 和 `kqueue` 的 fd 本身可以被轮询。满载时几乎不进调度器：50 个连接 60 万个请求只等待了 4 次。
3. 读写仍走 Racket 端口（`read-bytes-avail!*`、`write-bytes-avail*`）。它不比直接调用 `read`/`write` 慢，而且保留 custodian、关闭和错误处理的语义。只有查询就绪用 FFI。

结构：循环只做一件事，其余全部交给现有的线程驱动 `drive`。
- 留在循环里：缓冲里全部是完整的普通请求头，路由都接受，响应一次写完。
- 交给线程：请求头不完整或不普通、有请求体、路由返回 `#f`、响应没写完、HTTP/1.0、`Connection: close`、升级。循环先把 fd 移出集合，再带着已读的字节和没写完的响应启动线程。
- 回到循环：线程里连续 16 个请求都走快速通道，并且连接空闲、缓冲为空。阈值是为了避免来回切换，数值未测。
- 所以慢客户端、大响应、TLS 和 WebSocket 的行为与现在相同，协议代码只有一份。

| 文件 | 内容 | 规模（推断） |
|---|---|---|
| `transport/component/poll-set.rkt`（新） | 集合的增、删、查询和等待用的 evt；`epoll` 和 `kqueue` 两种实现，其他平台返回 `#f`，服务端用线程驱动 | 120 行 |
| `server/component/loop.rkt`（新） | 循环、连接表、移交 | 200 行 |
| `server/component/server.rkt` | 选项、接受连接后进循环、`drive` 接受初始字节并能归还连接 | 改 80 行 |

必须处理的情况：
1. **fd 重用**：同一批里，前面的事件关闭连接后，后面的事件可能指向重用的 fd。集合里存 fd 和代数，代数不符就丢弃。fd 只由循环线程关闭，巡检线程发请求给它。
2. **处理函数阻塞**：循环里的快速处理函数一旦阻塞，所有连接都停。所以默认关闭，由应用用新选项打开，文档写明约束。
3. **处理函数抛异常**：异常处理装在循环外层一次，不是每个请求一次；只关闭出错的连接，然后继续。
4. **超时**：每个连接记下截止时间，由现有的巡检线程扫描。
5. **布局**：`struct epoll_event` 在 x86_64 上是 12 字节，在 aarch64 上是 16 字节。

没有选的方案：
- 继续优化每连接一线程：上限是 floor，Zig 的 0.81。
- 在 rktio 里加接口：要改运行时并重新构建 Racket，而 FFI 查询已经足够快。
- 用 C 写循环：违反 §2 的不改 C 代码，处理函数仍要回到 Racket。

阶段：
1. H19：上面的结构，单个循环，明文。验收：Linux 4 轮中位数不低于 Zig 的 0.88，用户态指令不超过 7k；1 个连接时不慢于 H18；macOS 请求/s 不低于 H18；net/http 全部测试在两种模式下都通过；注入错误覆盖 fd 重用、移交丢字节、归还和超时。
2. H20：多个循环用多核，见「H20 的实现」。
3. H21：TLS 连接进循环，见「H21 的实现」。

原型和测量程序（`loop-server.rkt`、`h19-conns.sh`、`h19-fair.sh`）没有放进仓库。

### H19 的实现（2026-12-22）

用法：`(http-serve #:fast router #:event-loop #t ...)`，默认关闭。

- 只能用于处理函数从不阻塞的 `fast-router`：循环里的处理函数一旦等待（信号量、端口、数据库），循环里的所有连接都停，不只是它自己的连接。
- `#:event-loop` 也可以是自然数：一个连接连续多少个请求都由快速通道回答之后进循环，`#t` 是 16。
- 没有 `#:fast` 时报错。Linux 和 macOS 以外的平台，每个连接仍用自己的线程；TLS 连接从 H21 起也进循环。

结果（Linux，lan-12，`perf stat`，50 个连接，交替 4 轮，中位数）：

| 服务端 | 请求/s | 用户态指令/请求 | 与 Zig 之比 |
|---|---|---|---|
| H19，事件循环 | 143,182 | 6.3k | 0.902 |
| H18 | 97,971 | 18.0k | 0.617 |
| Zig | 158,657 | 1.2k | 1.000 |

验收：

| 条件 | 结果 |
|---|---|
| Linux 不低于 Zig 的 0.88 | 0.902（4 轮 0.899 到 0.905） |
| 用户态指令不超过 7k | 6,347 |
| 1 个连接时不慢于 H18 | 46,211 对 41,538 请求/s（1 轮；对照是同一份代码不开循环） |
| macOS 请求/s 不低于 H18 | 3 轮之比 1.017、1.035、0.999；与 Node 之比 1.140、1.132、1.163 |
| 两种模式的测试都通过 | macOS 278、Linux 272，各 14 个文件，无失败 |

其他测量（Linux，1 轮）：
- 8 个连接 147,043 请求/s，不开循环 103,837，Zig 161,415；500 个连接 136,831、94,777、159,216。
- 每个空闲连接（各发过 20 个请求，3,000 个连接）：19 KB，不开循环 76 KB。没有进循环的连接与原来相同。
- 每个连接只发 20 个请求就关闭：3,298 个连接/s，不开循环 3,602，慢 8%。这是最差的情况：连接进了循环，只再用 4 个请求。只发 1 个请求时 11,568 对 11,756。
- 不开循环时用户态指令 18.1k，H18 是 18.0k（2 轮）。
- macOS 每请求 51.4k → 38.2k 条指令（含内核），但内核时间从 93 ns 升到 111 ns，所以请求/s 几乎不变。内核时间为什么增加未知。

与设计不同的地方：
1. **新连接先在自己的线程里**，连续 16 个快速请求之后才进循环，不是一接受就进。短连接因此不受影响，去和回用同一个阈值。
2. **读用 `read(2)`，不经过端口**。写这一步时，TCP 端口在一次短读后跳过下一次系统调用，直到调度器自己的轮询报告新输入；循环有自己的 `epoll` 集合，不经过那个轮询，端口会一直返回 0。（2026-12-23 起不等待的读不再跳过，2026-12-26 起跳过要按端口申请，都见「H15 的实现」；本层监听器默认申请，循环仍用 `read(2)`，不付端口层的开销。）连接进循环之前，线程先把端口缓冲里的字节读完；加入集合时，撤销端口在调度器里的登记。写仍走端口。
3. **不需要代数**。只有循环线程改集合和连接表，新连接只在两轮之间加入，同一轮里一个 fd 最多出现一次，所以重用的 fd 不会被认错。
4. **超时由循环自己检查**，不用巡检线程。时钟每轮只读一次；一轮超过 5 ms 时，重设这一轮定下的截止时间。每个请求读一次时钟要多 600 条指令。
5. **循环是单独的组件**，与服务端通过 `server/util/loop.rkt` 的接口值连接，因为组件之间不能互相 require。

| 文件 | 内容 |
|---|---|
| `transport/component/poll-set.rkt`（新，128 行） | `epoll` 和 `kqueue` 集合，`read(2)`，等待用的 evt |
| `server/component/loop.rkt`（新，252 行） | 循环、连接表、移交、超时、停止 |
| `server/util/loop.rkt`（新，44 行） | 循环和服务端之间的接口 |
| `server/component/server.rkt` | `spawn!` 和 `release!` 由两边共用；`drive` 接受已读的字节和没写完的响应，并能让连接进循环 |
| `fast/util/fast.rkt` | `fast-answer!`：线程和循环共用的一步 |

测试：
- `loop-test.rkt`（新）18 个用例：哪个线程回答、带着输入和输出移交、超过 255 的 fd、fd 重用、处理函数抛异常或阻塞、超时、停止。描述符上限太低时，跳过 255 以上的用例并在输出里写明。
- `fast-test` 的端到端用例和 `server-test` 的全部用例，都在两种模式下各跑一遍。
- 注入 35 个错误，抓到 33 个。没抓到的两个：停止的一刻恰好进来的连接被漏掉（竞争窗口很窄）；端口在调度器里的登记没有撤销（推断只多花时间，不影响回答）。
- 顺带改了 `server-test` 的 TLS 用例：明文请求发到 TLS 端口要等 10 s 的握手超时，测试也只等 10 s，偶尔失败；现在等 15 s。H18 的代码上表现相同。

未验证：aarch64 Linux（`struct epoll_event` 的布局按文档写，没有机器测）；多核；真实应用的负载。

### H20 的设计：多个循环用多核（2026-12-22，已实现，与设计不同的地方见「H20 的实现」）

结论（Linux，lan-12，6 个物理核，每个循环一个核，每个循环 48 个连接）：
- 可行。每个循环放在一个并行线程（`thread #:pool 'own`）里，请求/s 随核数接近线性增长，3 个核时是 Go 的 2.4 倍。不改 Racket 运行时，不需要 C 代码。
- 处理函数的约束比 H19 更严：不能阻塞，也不能用多个循环争用的锁。共用一个可变 `equal` 散列表时，3 个循环只有 46k 请求/s，比 1 个循环还慢。
- 离开循环的动作必须经过信箱交给普通线程。直接在并行线程里启动连接线程，每 20 个请求有 1 个离开时，1 个循环从 93k 降到 12k 请求/s。

扩展性（3 轮中位数，请求/s；Zig 是每核一个进程、各用一个端口，Go 是 `GOMAXPROCS`）：

| 服务端 | 2 个核 | 与 Zig 之比 | 3 个核 | 与 Zig 之比 |
|---|---|---|---|---|
| 并行线程，简化的循环 | 299,502 | 0.909 | 447,528 | 0.903 |
| place，简化的循环 | 291,964 | 0.886 | 451,517 | 0.912 |
| Go | 133,322 | 0.404 | 184,894 | 0.373 |
| Zig | 329,658 | 1.000 | 495,344 | 1.000 |

- 把 H19 的循环改成并行线程（草稿，未放进仓库）：2 个核 289,987，3 个核 439,996，都是 Zig 的 0.887（1 轮）；后来 3 轮的 3 核中位数是 426,388，是 Zig 的 0.857。两次之间压测程序和服务端的路由表都有改动，差异的原因未确证。
- 4 个核时压测程序只剩 2 个核，服务端只用到 3.1 到 3.9 个 CPU，所以 4 核的数字不能用来判断扩展性。
- 用户态指令每请求 6.2k，不随循环数增加。

处理函数里能用什么（每个请求做一次，1 轮，请求/s）：

| 操作 | 1 个循环 | 3 个循环 |
|---|---|---|
| 什么都不做 | 150,123 | 447,200 |
| 不可变散列表、参数、时钟、正则、`log-debug` | 142,727–147,511 | 422,337–442,071 |
| 放在 box 里的不可变散列表 | 147,820 | 433,787 |
| `box-cas!` 计数 | 149,323 | 445,303 |
| `make-uninterruptible-lock` | 150,055 | 437,457 |
| 共用的 `make-hasheq`，只读 | 149,895 | 418,487 |
| 共用的 `make-hash`，读或写 | 142,113–144,639 | 45,647–47,027 |
| 共用的信号量，`semaphore-wait` 和 `semaphore-post` | 147,545 | 53,367 |
| `start-atomic`、`sync/timeout 0`、`thread`、`sleep 0` | 8,323–11,492 | 67,246–78,170 |
| `call-with-semaphore`，没有争用 | 3,094 | 14,226 |

表的最后两行在 1 个循环时就慢，推断是并行线程每次都要与主调度器同步。`make-hash` 和 `semaphore-wait` 只在多个循环争用时慢。共享数据应放在 box 里，整体替换不可变值。

其他测量（1 轮）：
- 慢路径不再拖慢循环。2 个连接不停请求一个要算约 20 ms 的路由，服务端有 2 个核：H19 的快速请求 132,941 请求/s，慢请求 8 个/s（p50 235 ms）；1 个并行循环 146,103 请求/s，慢请求 85 个/s（p50 24 ms）。
- 1 个连接：46,815 请求/s，H19 是 49,126，慢 5%。
- 离开循环的请求（经过信箱）：每 20 个有 1 个时，1 个循环 77,184（H19 是 93,067），3 个循环 97,054；每 100 个有 1 个时，1 个循环 106,447（H19 是 129,512），3 个循环 334,051。离开的请求都在一个主线程里处理，它是上限（推断）。

设计：
1. **线程**：每个循环一个 `#:pool 'own` 的线程，有自己的 `epoll` 集合、连接表、缓冲和超时检查。连接留在它进入的循环里。
2. **等待**：用 `#:blocking? #t` 的 `epoll_wait`，不用 `sync`，因为 `sync` 要回主调度器。结果写进不归 GC 管的内存，然后再以超时 0 查询一次。
3. **进循环**：轮流分配；信箱还是 H19 的 `box-cas!` 列表，唤醒改为写 `eventfd`。macOS 要用 `EVFILT_USER`，未做也未测。
4. **出循环**：移交、关闭、记错误、写日志都放进另一个信箱，由一个普通线程执行，用 `unsafe-make-signal-received` 唤醒。请求全部留在循环里时，信箱没有可测的代价（3 轮，两种写法的中位数 426,388 和 424,831）。
5. **接口**：新选项 `#:loops n`。不给时仍是 H19 的普通线程循环，处理函数的约束不变；给出时用 n 个并行循环，处理函数还必须能同时在多个线程里运行。
6. **停止**：先停循环，再等信箱清空，然后等连接线程。原型没有做「等信箱清空」。

没有选 place：性能相同，但每个 place 要自己加载代码，处理函数不能共享数据，监听和关闭也要跨 place 协调。

测试：把 H19 的循环改成 3 个并行循环后，`fast-test` 57 个、`server-test` 36 个、`websocket-test` 22 个用例通过。`loop-test` 有 3 处失败，都来自原型改变的前提：等待用的 evt 换成了过程；用例要求只有一个循环线程；停止的用例要求 `/block` 挡住所有连接。

验收（建议）：Linux 3 个核 3 轮中位数不低于 Zig 的 0.85；每 100 个请求离开 1 个时，1 个并行循环不低于 H19 的 0.8；不给 `#:loops` 时与 H19 相差不超过 2%；全部测试在三种模式下通过；注入错误覆盖信箱丢失、停止时信箱未清空和唤醒丢失。

未验证：macOS；aarch64；4 个核以上；堆很大时 GC 停顿对所有循环的影响（GC 会同时停下所有循环）。

原型和测量程序（`par-server.rkt`、`scale.rkt`、`zload.zig`）没有放进仓库。

### H20 的实现（2026-12-22）

用法：`(http-serve #:fast router #:event-loop #t #:loops n ...)`。不给 `#:loops` 时是 H19 的一个普通线程循环。

- `fast-router` 的处理函数会同时在多个线程里运行。除了不能阻塞，也不能用让并行线程互相等待或等待调度器的操作：共用的可变 `equal` 散列表、`call-with-semaphore`、`sync`、`thread`。会变的数据放在 box 里，整体替换不可变值。实测见「H20 的设计」的表。
- 路由、WebSocket 和 `handler` 仍在普通线程里，约束不变。
- 不支持并行线程的 Racket 上，`#:loops` 等于没有给。

结果（Linux，lan-12，每个循环一个核、48 个连接，请求/s 的中位数）：

| 核数 | 并行循环 | Zig | 与 Zig 之比 | 轮数 |
|---|---|---|---|---|
| 1 | 147,479 | — | — | 4 |
| 2 | 287,058 | 328,074 | 0.875 | 2 |
| 3 | 434,684 | 495,795 | 0.877 | 3 |

验收：

| 条件 | 结果 |
|---|---|
| 3 个核不低于 Zig 的 0.85 | 0.877 |
| 每 100 个请求离开 1 个时，1 个并行循环不低于 H19 的 0.8 | 0.94（118,515 对 126,115，2 轮） |
| 不给 `#:loops` 时与 H19 相差不超过 2% | 快 0.6%（149,002 对 148,113，4 轮），用户态指令都是 6.8k |
| 三种模式的测试都通过 | macOS 345、Linux 337，各 14 个文件，无失败 |

其他测量（Linux）：
- 每 20 个请求离开 1 个时，1 个循环 75,366，H19 是 90,440（2 轮）；3 个循环 100,795（1 轮）。每 100 个离开 1 个时，3 个循环 320,837（1 轮）。
- 慢路径（2 个连接，每个请求约 20 ms，服务端 2 个核，1 轮）：慢请求 78 个/s，H19 是 8 个/s；快速请求 149,354，H19 是 132,730。
- 1 个连接：44,646 请求/s，H19 是 47,850，慢 7%（2 轮）。
- 这些数字用的压测程序是 `zload`，与 H19 一节的 `loadgen` 不同，两节的绝对值不能直接比较。

与设计不同的地方：
1. **等待最多 100 ms 就回一次调度器**。设计没有考虑杀线程：停止一个并行线程，或关闭它的 custodian，会让整个 place 等到该线程到达检查点，而在内核里等待的线程到不了。实测一个反复调用 `usleep` 的并行线程，`kill-thread` 30 s 内没有返回。所以每次内核等待不超过 100 ms，并且每 100 ms 有一次等待改用 `sync`，在那里线程可以被停止。实测 `custodian-shutdown-all` 用时：空闲 0.3 ms，有请求时 101 ms（macOS）。空闲的循环停在 `sync` 里，不占 CPU。
2. **在内核里等第二个集合**，它包含连接的集合和唤醒用的描述符（Linux 是 `eventfd`，macOS 是 `EVFILT_USER`），所以唤醒不会混进就绪连接里。
3. **取连接的 fd 和撤销登记在连接线程里做**（`http-poll-set` 的 `key`），循环线程只做 `add!`。
4. **一个循环失败时**，新连接进其余的循环；启动时所有 poll set 先建好再启动线程，有一个建不成就关掉已建的再抛异常，不留下运行中的循环；它自己的连接转到线程，`#:loop-restart` 之后有新的循环代替它（见「H4 的实现」）。

停止：先等所有循环结束，再等发件箱清空，然后才等连接线程。

测试：
- `loop-test` 43 个用例：服务端的用例在一个循环和 3 个并行循环下各跑一遍；新增轮流分配、阻塞只影响一个循环、等待及时醒来、空闲时占用的 CPU、一个循环失败、发件箱里的一步失败、custodian 关闭。
- `fast-test` 的端到端用例和 `server-test` 的全部用例在三种模式下各跑一遍。
- 注入 19 个错误，抓到 15 个（对照组通过）。没抓到的 4 个：等待之前不看唤醒条件（推断等价，唤醒不会丢）；macOS 等待时间写成 0（只多花时间，实测一个低频连接占一个核的 12%，正确代码是 1%）；停止的一刻恰好进来的连接被漏掉；端口在调度器里的登记没有撤销。后两个与 H19 相同。H19 的其余注入错误没有在改过的代码上重跑。

未验证：aarch64 Linux；4 个核以上；macOS 上的性能（只跑了测试）；堆很大时 GC 停顿对所有循环的影响；真实应用的负载。

### H21 的实现（2026-12-23）

用法不变：`(http-serve #:fast router #:event-loop #t #:loops n #:tls context ...)`。以前 TLS 连接不进循环，现在和明文连接一样进。

结果（lan-11，Ryzen 9 9950X，TLS 1.3、AES-128-GCM，长连接，请求/s，8 轮中位数）：

| 核数、响应体 | 事件循环 | Go | Node | 与 Go 之比 | 与 Node 之比 |
|---|---|---|---|---|---|
| 1 核，0 B | 362,113 | 184,419 | 163,261 | 1.96 | 2.22 |
| 1 核，1 KiB | 340,625 | 176,233 | 157,709 | 1.93 | 2.16 |
| 1 核，64 KiB | 97,377 | 43,653 | 69,444 | 2.23 | 1.40 |
| 4 核，0 B | 1,015,800 | 518,974 | 538,297 | 1.96 | 1.89 |
| 4 核，1 KiB | 958,780 | 498,244 | 516,494 | 1.93 | 1.86 |
| 4 核，64 KiB | 236,779 | 126,001 | 183,965 | 1.88 | 1.29 |

- 1 KiB、单核每请求 15.9k 条用户态指令；不进循环的快速通道是 108–109k 条。
- 改动前的采样（1 KiB 快速通道）：自定义输入端口每次读都分配并清零一块最多 8 KiB 的缓冲，这一项约 9.7k 条；其余分散在端口、`sync`、调度器和 FFI 的包装里；加解密约 3–4k 条。循环不经过端口和 `sync`。
- 明文循环没有变慢：与 v9.3-dev 之比，单核 1.000（95% 区间 0.993–1.013），4 核 0.999（0.990–1.002）。
- 不进循环的 TLS（同样的安装方式下与 v9.3-dev 比较，6 轮）：长连接 1 KiB 0.993（0.971–1.018）；每个连接一次完整握手 0.993（0.977–0.996），慢 0.7%。
- 静态生成的 FFI 包装试过，指令数没有变化（15,921 对 15,941），没有采用。

做法：
1. **循环借用 engine**。`openssl/rkttls` 的调用平时都在原子模式里，因为 custodian 关闭时可能释放 engine；而并行线程要等调度器才能进入原子模式。`rkttls-engine-lend!` 把 C 指针从连接里移到 `rkttls-records`，循环用它收发记录，不用原子模式、锁和异常；`rkttls-engine-return!` 移回去。借出期间 custodian 关闭，或 engine 被释放，就在归还时真正释放；没有人再引用时由 finalizer 释放。
2. **transport 多一个字段 `records`**：TLS 时是 `http-records`（套接字端口、借、解、封、还），明文是 `#f`。循环读套接字，解密，用同一个 `fast-answer!` 回答，加密，写套接字。
3. **记录不完整时留在循环里**，等其余部分；请求头不完整时像明文一样交给线程。
4. **循环只处理应用数据**。close_notify、告警、验证失败、KeyUpdate 的应答，都连同已解密的输入交给线程，由原来的代码处理。没写完的密文由 transport 保存，在其他输出之前发出。
5. **循环结束 TLS 连接时也发 close_notify**（空闲超时、停止、处理函数抛异常、循环不再接受连接），由一个线程发。没有它，客户端分不清正常结束和连接被切断（RFC 8446 §6.1）。

限制：应用关闭了循环里某个连接的 custodian 时，它的 engine 要到该连接空闲超时才释放；明文循环的连接记录也是这样。

测试：
- `loop-tls-test.rkt`（新）25 个用例：记录在任意位置切开、一条记录里有多个请求、大响应写到一半移交、close_notify、验证失败、借出和归还。
- `loop-test` 的服务端用例在明文和 TLS、一个循环和 3 个并行循环下各跑一遍，共 83 个。
- 用 OpenSSL 3.6.3 的 `s_client` 发起 KeyUpdate（要求应答和不要求应答），一个循环和两个循环下 5 个请求都得到回答。
- Linux 上 16 个文件 470 项全部通过。macOS 上同样的文件也都通过，但 `loop-test` 在 4 次完整运行里有 1 次以运行时内部错误 `terminated in atomic mode!` 退出。H7 的压测日志里有两次相同的错误，都紧跟在对端重置连接之后。原因在 Racket CS 的 io 层，与 H21 无关：`sync` 轮询自定义输入端口时在原子模式里调用端口的读过程，读过程抛出异常（这里是 ECONNRESET）后原子模式没有退出，线程结束时整个进程退出。已在 `racket/src/io/port/input-port.rkt` 修复，用例在 `port.rktl`。TLS 服务端加重置连接的复现程序验证了这个原因；`loop-test` 那次退出推断同因，没有直接跟踪。
- 注入 20 个错误，抓到 19 个（对照组通过）。没抓到的一个：超时和对端的 TLS 消息落进同一轮时不交给线程处理，推断只影响一个统计计数。

未验证：aarch64 Linux；Racket BC；4 个核以上；真实应用的负载。

### H22 的实现（2026-12-24）

用法不变，默认模式和快速通道的 TLS 长连接都变快，不需要打开事件循环。

结果（lan-11，Ryzen 9 9950X，单核，TLS 1.3、AES-128-GCM，长连接，请求/s，6 轮中位数，顺序随机）：

| 响应体 | 默认模式，改动前 | 默认模式 | 快速通道，改动前 | 快速通道 | Go | Node |
|---|---|---|---|---|---|---|
| 0 B | 115,028 | 212,569 | 130,432 | 268,118 | 185,001 | 164,118 |
| 1 KiB | 112,743 | 204,982 | 126,672 | 256,045 | 176,277 | 158,073 |
| 64 KiB | 31,284 | 68,974 | 34,144 | 84,657 | 43,705 | 70,774 |

- 默认模式与 Go 之比：1.15、1.16、1.58；与 Node 之比：1.29、1.30、0.97。64 KiB 时没有超过 Node（95% 区间 0.972–0.983）。
- 快速通道与 Go 之比：1.45、1.45、1.94；与 Node 之比：1.64、1.62、1.20。
- 1 KiB 每请求的用户态指令：默认模式 109.3k → 45.6k，快速通道 92.9k → 28.3k。
- 每个连接一次完整握手：是改动前的 1.011（1.007–1.019）。TLS 事件循环 1.006（1.000–1.016）。
- **明文快速通道变慢 1–2%**：1 KiB 是改动前的 0.981（0.977–0.992），另一批 6 轮是 0.992；每请求多 310–360 条用户态指令。明文默认模式 0.987（0.973–1.003）。原因未知：单独还原读、写、缓冲区替换各处改动，以及调大 `PLT_CS_COMPILE_LIMIT`，都没有消除它。

做法：
1. **连接线程也借用 engine**。以前线程经过 transport 的自定义端口收发，每个请求要经过端口、`sync`、原子模式和 FFI 包装。现在用 H21 的 `http-records`：线程直接读写套接字，中间解密和加密，请求之间像明文连接一样用阻塞读等待（H9），由巡检线程处理空闲超时。
2. **从第二个请求起才借**。只有一个请求的连接不付这个开销。
3. **端口才能做的事先归还再做**：连接结束、回答对端的告警和 KeyUpdate、协议升级（WebSocket）。借用前必须先从端口读一次并且没有读到内容，因为 engine 里可能还有明文或连接结束的消息。
4. **线程借着 engine 时可以直接交给事件循环**，不用归还再借。
5. **解密和加密用的大缓冲区由服务器共用**：每步取走、用完放回，取不到就新建。每个连接不增加内存；对端不读数据时，等待写出的线程会一直占着它的那一块。一次最多加密 128 KiB，所以 64 KiB 的响应体不再分成 16 KiB 一次写出。
6. `rkttls-records-seal!` 和 `http-records` 的 `seal!` 改为接受起止位置。

测试：
- `loop-tls-test.rkt` 的 TLS 用例现在也在不进循环的模式下运行，并新增请求内容、100-continue、协议升级、写超时、首部超时、TCP 突然断开、借着 engine 进入循环等用例，共 41 个。
- Linux 上 16 个文件 486 项、macOS 上 491 项全部通过（差的 5 项是需要另装程序的互操作用例）。
- 用 OpenSSL 3.6.3 的 `s_client` 发起 KeyUpdate：不进循环、一个循环、两个循环，5 个请求都得到回答。
- 注入 18 个错误，抓到 15 个，对照组通过。没抓到的 3 个：归还后仍用阻塞读（推断只影响速度）；明文写到缓冲区开头（推断走不到，读之前缓冲区总是空的）；共用缓冲区不取走就用（要求线程恰好在解密和复制之间被切换）。
- `loop-test` 里 custodian 关闭的用例原来有竞态：改动前的代码 100 次里失败 1 次。现在等服务器读到前一个请求再发下一个。
- macOS 上不要同时跑 3 份以上的 `loop-test`：临时端口只有 16,384 个，会耗尽，报 `Can't assign requested address`；改动前的代码也一样。

未验证：Windows；aarch64 Linux；Racket BC；会话恢复；请求体上传的吞吐量。

### H23 的实现（2026-12-25）

用法不变。默认模式下，16 KiB 以上的正文按引用追加（H7），所以响应头和正文分两次写出。现在总长不超过 128 KiB 时合成一次。

结果（lan-12，Ryzen 5 5500GT，单核，64 KiB，长连接，请求/s，8 轮中位数，顺序随机；这台机器比 lan-11 慢，两台的数字不能直接比较）：

| 64 KiB | 改动前 | H23 | Go | Node |
|---|---|---|---|---|
| 明文，默认模式 | 29,990 | 37,593 | 38,145 | 35,083 |
| TLS，默认模式 | 19,070 | 22,291 | 16,559 | 17,319 |

- 与改动前之比：明文 1.248（95% 区间 1.231–1.258），TLS 1.172（1.154–1.184）。同一版本测两次之比 1.011（0.981–1.027）。
- 明文是 Node 的 1.071（1.027–1.094）、Go 的 0.984（0.972–1.000），没有超过 Go。TLS 是 Node 的 1.283、Go 的 1.343。
- strace 计数：每请求的 `sendto` 从 2.00 次降到 1.00 次，明文和 TLS 都是。
- 1 KiB 没有测出差别：明文默认模式 0.990（0.966–1.020），快速通道 1.001（0.978–1.015），TLS 默认模式 0.975（0.950–1.004）。
- 与快速通道相比，默认模式 64 KiB 的明文每请求仍多约 5 µs CPU，1 KiB 时多约 3.5 µs。大部分是默认模式每个请求的固定开销，不随响应大小变化。

做法：
1. **明文**：把头和正文复制到服务器共用的 128 KiB 缓冲区，非阻塞写一次，随即归还缓冲区。没写完的部分从原来的分段继续写，所以对端不读数据时不占用这个缓冲区。
2. **TLS**：不需要额外复制。头和正文依次加密到同一个密文缓冲区，再写一次。为此 `rkttls-records-seal!` 和 `http-records` 的 `seal!` 多一个参数 `at`，表示密文放在哪个位置。
3. 超过 128 KiB 的明文输出仍按分段写出，包括多个流水线请求的响应合计超过 128 KiB 的情况。
4. **`flush!` 里不要直接引用更多变量**：第一版在那里分支，每个请求（包括快速通道）多约 260 条指令。移到 `write-all!` 之后，快速通道不变，默认模式多约 30 条（Mac 上的计数）。

测试：
- 新增用例：只写一次；端口每次只收一部分或暂时不收时内容正确；写失败时连接正常结束；加密结果接在已有密文之后。
- macOS 16 个文件 493 项、Linux（lan-12）487 项全部通过（差的 6 项是需要另装程序的互操作用例）。
- 注入 17 个错误，抓到 15 个，对照组通过。没抓到的 2 个：把“暂时写不出”当成已写完（推断：测试用的端口返回 0，走不到这个分支）；不限制一次加密的总量（推断：只多占内存）。

未验证：lan-11；Windows；aarch64 Linux；Racket BC。

### H24 的实现（2026-12-26）

用法不变。默认模式（每个连接一个线程，`#:routes`）里处理一个普通请求的固定开销减少约 11.5k 条用户态指令；快速通道和事件循环不变。

结果（lan-11，Ryzen 9 9950X，单核，长连接，请求/s，顺序随机；改动前是 `04dcf969a7`；64 KiB 明文 16 轮，其余 6 轮，中位数；括号里是 95% 区间）：

| 默认模式 | 改动前 | H24 | 与改动前之比 | 与 Node 之比 | 每请求用户态指令 |
|---|---|---|---|---|---|
| 明文 0 B | 242,591 | 277,499 | 1.147（1.137–1.155） | 1.279（1.266–1.296） | 35.5k → 24.7k |
| 明文 1 KiB | 234,453 | 272,311 | 1.163（1.150–1.170） | 1.278（1.272–1.284） | 36.8k → 25.2k |
| 明文 64 KiB | 119,705 | 130,676 | 1.091（1.082–1.095） | 1.047（1.045–1.055） | 42.1k → 30.5k |
| TLS 0 B | 206,035 | 232,266 | 1.133（1.116–1.153） | 1.442（1.437–1.477） | 45.3k → 33.9k |
| TLS 1 KiB | 198,487 | 224,722 | 1.138（1.125–1.153） | 1.447（1.433–1.474） | 47.5k → 35.3k |
| TLS 64 KiB | 81,721 | 86,017 | 1.057（1.039–1.060） | 1.261（1.246–1.280） | 97.8k → 86.0k |

- 明文 64 KiB 改动前是 Node 的 0.960（0.956–0.969），16 轮都低于 Node；现在 16 轮都高于 Node。与 Go 之比 1.199（1.192–1.201）。
- 同一版本的两份构建之比 1.003（0.997–1.012）。
- 快速通道和事件循环的各种大小，与改动前之比在 0.994 到 1.012 之间，95% 区间都包含或高于 1，指令数的差在波动范围内。每个连接一次完整 TLS 握手：0.999（0.992–1.005）。
- 64 KiB 明文以外的场景测了 8 轮，去掉了机器上有别的编译进程的 2 轮；去掉前后，与改动前之比相差不超过 0.007。

逐项的减少（1 KiB 明文，每请求用户态指令，6 轮中位数）：

| 改动 | 之后 | 减少 |
|---|---|---|
| 改动前 | 36.7k | |
| 1. 保留响应头 | 32.8k | 3.9k |
| 2. 一遍扫描时直接构建请求头 | 30.0k | 2.8k |
| 3. plain head 不进 `catch` | 28.2k | 1.8k |
| 4. 引擎直接交出 plain 请求 | 25.2k | 2.9k |

做法：
1. **保留响应头**（`conn/util/conn.rkt`，`rendered`）：多数应用反复使用同几张不变的响应头表。方法、状态码、表（`eq?`）和 Date（`eq?`）与上一个响应相同时，把上次写出的头复制过去；正文长度不同时只重写 Content-Length 的数字。
   - 只用于 HTTP/1.1、连接保持打开、给出 `#:body`、没有自定义原因短语的响应。参数检查照旧。
   - 第一次见到的表只用弱引用记住，第二次才保存头。所以空闲连接不会留住只用过一次的表。超过 1,024 字节的头不保存。
   - 表或 Date 里有可变的 bytes 时不保存，因为应用可能改写它。为此，`make-http-headers` 由字符串、符号、数字生成的 bytes 现在是不可变的。
   - 设置了 `#:server-header` 时，每个响应都新建一张表，用不上这一项。
2. **`wire/util/head-build.rkt`（新）**：代替 `parser.rkt` 里的 `fast-request-head` 和 `fast-fields`。一遍扫描得到请求头，或者得到一个不普通的头的各个部分（交给 `head-done!` 判断），或者 `#f`（逐行解析）。模块声明 `(#%declare #:unsafe)`，入口检查全部参数，匹配用的宏与 `scan.rkt` 共用 `head-match.rkt`。
3. **扫描在 `catch` 之外**（`http1-parser-scan`、`http1-parser-feed/scanned`）：扫描不改变解析器，也不因对端的内容抛异常。plain head 不会失败，所以不需要 `catch`。
4. **`http1-conn-receive/plain!`**：连接空闲、来的是 plain head 时，只返回一个 `http-conn-request`，省去事件列表和 `http-conn-request-end`，也不读时钟。`drive` 只改了一处调用，没有引用更多变量。配置了 `body-limit` 过程时不走这条路，因为没有内容的请求也要调用它。

测试：
- 新旧解析器差分：2,000 多万条随机变异的请求流，事件、错误、用掉的字节数和解析器状态相同。新旧引擎差分：45 万个连接、1,800 万次随机操作，每步之后的输出和状态相同。新旧服务器差分：约 2.5 万条随机切分的流水线请求流，响应相同。这些程序未放进仓库。
- `conn-test.rkt` 增加 8 项，`wire-test.rkt` 增加 3 项，`server-test.rkt` 增加 1 项（三种模式）。macOS 17 个文件 675 项、Linux 666 项全部通过（差的 9 项是需要另装程序的互操作用例和 Linux 上不运行的 `loop-test` 用例）。
- 注入 73 个错误，对照组通过。写完最初的用例后有 13 个可观察的错误没有查出，其中一个把小写的 `content-length` 当成普通字段，一个让连接在读缓冲区写满后空转；补用例后都能查出。另外 11 个没有可观察的影响。

未验证：Windows；aarch64 Linux；Racket BC；处理函数反复轮换多张响应头表的应用（只保留最近一张，推断用不上第 1 项）。

### H24 的实现：第二批（2026-12-26）

用法不变。默认模式每个普通请求再减少约 4.0k 条用户态指令，快速通道减少约 0.7k 条，事件循环不变。

结果（lan-11，条件同上一批；改动前是 `65374d7f1a`；10 轮，明文 64 KiB 为 16 轮去掉受其他进程干扰的 5 轮；中位数，括号里是 95% 区间）：

| 默认模式 | 改动前 | 第二批 | 与改动前之比 | 与 Node 之比 | 每请求用户态指令 |
|---|---|---|---|---|---|
| 明文 0 B | 282,485 | 297,444 | 1.053（1.046–1.062） | 1.359（1.353–1.372） | 24.3k → 20.7k |
| 明文 1 KiB | 277,427 | 291,961 | 1.052（1.050–1.058） | 1.360（1.346–1.366） | 25.0k → 21.0k |
| 明文 64 KiB | 132,149 | 136,965 | 1.045（1.014–1.055） | 1.096（1.086–1.111） | 30.3k → 26.3k |
| TLS 0 B | 238,360 | 253,101 | 1.059（1.050–1.068） | 1.565（1.552–1.575） | 33.7k → 30.0k |
| TLS 1 KiB | 229,792 | 243,710 | 1.058（1.050–1.069） | 1.553（1.541–1.564） | 35.4k → 31.3k |
| TLS 64 KiB | 87,050 | 89,047 | 1.024（1.016–1.033） | 1.294（1.285–1.309） | 86.2k → 82.1k |

- 与 Go 之比：明文 1 KiB 1.493（1.490–1.498），明文 64 KiB 1.250（1.227–1.254）。
- 快速通道与改动前之比：0 B 1.023，1 KiB 1.016，TLS 0 B 1.013，TLS 1 KiB 1.018，TLS 64 KiB 1.005，95% 区间都高于 1；明文 64 KiB 0.998（0.992–1.007），看不出差别。
- 事件循环 0.997 到 1.005，区间都包含 1；同一版本的两份构建之比在同样的范围（0.995 到 1.006）。每个连接一次完整 TLS 握手：1.002（0.996–1.006）。

逐项的减少（1 KiB 明文，默认模式，每请求用户态指令，8 轮中位数）：

| 改动 | 之后 | 减少 |
|---|---|---|
| 改动前（`65374d7f1a`） | 25.0k | |
| 5. 路由在请求目标的字节上匹配 | 22.75k | 2.26k |
| 6. 完整响应直接结束；响应头表只检查一次 | 22.4k | 0.37k |
| 7. 处理函数不另设 `attempt` | 21.6k | 0.77k |
| 8. 空闲读不进 `catch` | 21.1k | 0.51k |

做法（编号接上一批）：
5. **`route/util/plain-match.rkt`（新）**：路径是 ASCII、没有 `%` 时，不切分成段的列表，直接在请求目标的字节上走路由树；找到路由后再取参数。
   - 其他情况返回 `#f`，由原来的 `router-match` 决定：`%`、非 ASCII、`*`、`CONNECT`、HEAD 用 GET 的路由、404、405、400。所以这些请求多一次查找，短路径多 0.02 到 0.08 µs。
   - 同一段会为每个到达的节点扫描一次，所以扫描的字节数有上限（请求目标长度的 2 倍加 64，含查询），超过就交给 `router-match`。没有上限时，64 条路由在同一层分支、路径 8 KB 的 404 慢 11 倍；现在慢 1.5 倍（约多 13 µs）。
   - 模块声明 `(#%declare #:unsafe)`：入口检查参数，路由的各部分在构造时检查（`tree.rkt`）。带边界检查的写法少减约 850 条指令。
6. **`conn/util/conn.rkt`、`server/util/message.rkt`**：给出 `#:body` 的响应在写完头和正文后直接结束，不先记下“正在发送的响应”再清掉。`http-response` 对记住的常量响应头表不再重复检查 Content-Length 和 Transfer-Encoding，因为只有检查通过的表才会记住。
7. **处理函数**：原来每个请求设一个异常处理、一个逃逸续延和一个提示。现在只设提示，异常和逃逸由围住全部请求的 `attempt` 接住；`bstate` 的 `handling?` 说明失败的是处理函数，外层的循环接着用这个失败回答请求。
   - `attempt/current` 按请求区分 break：一个请求里的 break 不影响后面请求的逃逸。同一个请求里，用 `with-handlers` 接住 break 之后再逃逸，算处理函数的失败；break 经缺省的错误逃逸到处理函数自己的提示，之后再逃逸仍算 break（和以前一样）。
   - 外层的 `attempt` 与连接同寿命，所以要做的事放在一个变量里，执行前清掉；否则处理函数抛出的值会留到连接结束。
8. **空闲读**：失败同样由外层的 `attempt` 接住，`idle-slot` 的 `reading?` 说明失败的是这次读。快速通道也用到，减少约 0.66k 条。应用自己提供的、带 `http-records` 的传输层，读操作逃逸到缺省提示时，现在按读失败安静地结束连接，以前计入 `connection` 错误；没有 `http-records` 的自定义端口照旧计入。内置的 TCP 和 rkttls 传输层不会逃逸。

测试：
- 新旧路由差分：400 万次随机请求，加上扫描上限之后再 200 万次（含 `%`、`?`、非 ASCII、空段、`CONNECT`、HEAD），路由、参数和应答相同。新旧引擎差分：6 万个连接、240 万次随机操作。新旧服务器差分：约 4.1 万个随机切分的流水线连接，处理函数含抛异常、逃逸、break、续延、返回两个值；响应和日志相同（TCP 上有 3 次首次不同，差别是客户端在连接关闭后是否读到重置，重试后相同）。这些程序未放进仓库。
- `route-test.rkt` 增加 3 项，`message-test.rkt` 增加 3 项，`conn-test.rkt` 增加 2 项，`server-test.rkt` 增加 13 项（按模式计）。macOS 17 个文件 696 项、Linux 687 项全部通过（差的 9 项原因同上一批）。
- 注入 60 个错误，对照组通过，抓到 48 个。其余 12 个没有找到可观察的影响：例如只让快速匹配退回 `router-match`，或只在 `answer!` 自己抛异常时才有区别。写用例之前有 16 个可观察的错误没有查出（例如丢掉以引用发送的正文、停止期间失败的响应没有 `Connection: close`），补用例后都能查出。

未验证：Windows；aarch64 Linux；Racket BC。

已知的开销：处理函数每次新建响应头列表时，多约 10k 条指令（引擎单独测量：常量列表 3.9k，新列表 14.1k）。约一半是建表和检查，约一半是重新写出响应头（在 Mac 上分开测量）。要避免它，连续的响应须用同一个名字和值都不可变的列表（例如写成常量），或同一张由不可变的值建成的 `make-http-headers` 表。只记住最近一个：轮换几个列表时每次都是全价，轮换几张表时只省去建表的一半。这一批没有改它。

### 待发送的输出（2026-12-25）

**上限**。`http-limits` 的 `pending-output`（缺省 64 KiB）限制一个连接上已生成、还没被套接字收下的响应。达到上限后先发送，发完才处理下一个请求；对端不读时停在这里，不再读它的请求。四条路径都一样：连接线程和事件循环，普通路径和快速通道，明文和 TLS。

- 上限在两个响应之间检查，所以实际最多是上限加一个响应。单个响应的大小由应用决定；要限制它，用内容过程或端口分段交出（每段 `#:content-chunk`，缺省 16 KiB）。
- 事件循环里，写不完的连接离开循环，由线程按写超时继续；剩下的输入跟着它走。
- 大于两倍上限的输出缓冲，在下一次输出用不到这么大时换成小的；一直发大响应的连接留着它，不每次重新分配。所以空闲连接最多留着它最后一个大响应那么大的缓冲。

**内容归谁**。处理函数返回以后可以马上改写它给出的 bytes，已提交的响应不变：

| 内容 | 做法 |
|---|---|
| 不可变 bytes；字符串 | 按引用发送，不复制 |
| 可变 bytes，16 KiB 以下 | 复制进输出缓冲 |
| 可变 bytes，16 KiB 及以上 | 先按引用做一次非阻塞写；套接字没收完时，等待之前把剩下的部分复制一份 |
| 内容过程 `send` 交出的 bytes | `send` 返回之前已经发出或复制，不另外保存 |

TLS 的做法：每次加密最多 128 KiB 再写；第一次要等待时，把还没加密的部分复制一份，之后从副本加密。

非阻塞写期间处理函数不在运行，所以套接字一次收下的部分不需要复制。处理函数留下的其他线程如果同时在改这些 bytes，结果不确定：需要这样用时交出不可变的 bytes。快速通道把内容复制进输出缓冲，没有这个问题。

测试在 `output-test.rkt`。

### 与 v9.3-dev 合并（2026-12-22）

H9–H20 与 v9.3-dev 的 `c927224455`（连接不管怎样结束都释放）改的是同一部分代码。合并时以后者的连接记录为准：打开的连接是一个不可变集合，用 `box-cas!` 替换，没有锁；空闲槽挂在连接上，原来的线程表和锁去掉。另有两处要改才正确，不改时 `loop-test` 里对应的用例失败：

1. **循环每次按描述符编号使用套接字之前，检查端口是否已关闭**。套接字现在归连接的 custodian，应用代码关闭它之后，编号可能已经是另一个连接的。原来的循环在超时时会读走那个连接的数据。
2. **检查已死的线程时跳过循环里的连接**。它们没有线程，否则会被当成线程被杀而关闭。

快速通道的处理函数抛出不是异常的值时，现在与普通处理函数一样回答 500 并记日志。

第 1 项让循环里的每个请求多约 150（1 个循环）到 190（3 个并行循环）条用户态指令，用同一个 Racket、去掉这项检查对比得到。合并前后在 Linux 上的请求/s（3 轮中位数）：普通路径 0.98，快速通道 0.99，1 个循环 0.98，3 个并行循环 1.00。

## 2. 先决条件（C）

1. v1 只用现有的 `racket/tcp` 和 `openssl/rkttls`，不改 C 代码。例外：H11、H14 和 H15 改了 rktio（性能，不影响接口）。H7 改了 Racket CS 在 macOS 上的构建配置（`cs/c/configure.ac` 加 `-D_DARWIN_UNLIMITED_SELECT`，见「H7 的实现」缺陷 4），C 源码不变。
2. 在 openssl 集合里公开 rkttls 服务端的 engine 接口（用户 2026-12-17 同意，H7 完成；接口列表见「H7 的实现」）。
   - 背景：`rkttls-wrap-server` 每个连接用三条线程（reader、writer、sender）加 pipe（`openssl/rkttls.rkt` 文件头注释）。推断 TLS 连接的开销明显高于明文连接，H7 先实测确认。
   - 做法：C 侧的 engine 模式已经实现（`racket/src/rkttls/INTERFACE-REQUIREMENTS.md` R1），目前只在 `rkttls.rkt` 内部使用。公开之后，`transport` 的 `rkttls-engine` 组件就能在连接线程里直接驱动 TLS，省掉 pipe 和另外两条线程。
   - 这会改变 openssl 集合的公开 API。

## 3. 测试

测试位置：`pkgs/net-test/tests/net/http/`。运行方式与 quic 相同：通过 `PLTCOLLECTS` 从源码加载集合。

- **util 单元测试**：
  - RFC 9112 和 RFC 9110 的示例；字段值语法；chunked。
  - 请求走私类用例：同时有 Content-Length 和 Transfer-Encoding；重复的 Content-Length；Transfer-Encoding 的最后一项不是 chunked；obs-fold；单独的 CR 或 LF；首部名与冒号之间有空白。
  - RFC 6455：握手 key `dGhlIHNhbXBsZSBub25jZQ==` 对应 `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`（§1.3）；§5.7 的帧示例。
- **增量解析**：每个用例在每一个切分点切开、分段喂入，结果与整段喂入相同；另外用固定种子做随机切分。
- **引擎对引擎（不经网络）**：用 `wire` 的生成器扮演客户端，与 `conn` 引擎对跑，覆盖 keep-alive、pipelining、100-continue、Upgrade、各类超时和 §5 的每一项上限。WebSocket 引擎也做同样的对跑。
- **回环**：TCP 和 rkttls 各跑一遍。互通对象：curl、Node 的 `http` 客户端、`ab`。
- **WebSocket 互通**：Node 客户端；Autobahn|Testsuite fuzzingclient（docker，本机架构构建，见「H5 的实现」），跳过压缩用例 12.x 和 13.x。Autobahn 不在 `raco test` 里，用 `autobahn/run.sh` 单独运行。
- **注入错误**：每个阶段记录注入了多少个错误、测出了多少个。
- **`structure-test`**。
- **Linux**：在 lan-11 上跑。

## 4. 阶段

| 阶段 | 内容 | 验收 |
|---|---|---|
| H0 | 本 README；`feat/net-http` 分支 | 用户确认范围和 §6 的决定（2026-12-17 完成） |
| H1 | `wire`、`message` 的 util | 单元测试、逐点切分测试、走私用例（2026-12-17 完成：`message-test.rkt` 15 项、`wire-test.rkt` 29 项，其中走私和畸形请求用例 54 个；20 个注入错误全部测出） |
| H2 | `conn` 的 util | 引擎对引擎测试（2026-12-17 完成：`conn-test.rkt` 22 项，含 300 轮随机切分；18 个注入错误全部测出） |
| H3 | `ws` 的 util | RFC 6455 向量；分片、控制帧、UTF-8；引擎对引擎测试（2026-12-19 完成：`ws-test.rkt` 13 项，含 3000 个随机字节序列与 Racket 解码器比对；`ws-conn-test.rkt` 16 项，含 25 种违规各按整段和逐字节喂入、300 轮随机切分；28 个注入错误全部测出） |
| H4 | `transport`（tcp、rkttls）、`server` 组件 | 回环；用 curl、Node、`ab` 互通；优雅停止；custodian 回收（2026-12-17 提交，2026-12-19 补测试：`server-test.rkt` 14 项、`interop-test.rkt` 5 项（curl HTTP/HTTPS、Node http/https、`ab`）；14 个注入错误全部测出，其中 linger 和 pipelining 合并写出两项是补了测试之后才测出的。测试里的读有 5 s 时限、外部程序有 60 s 时限；注入 #13（内容结束时不返回 eof）让几个外部程序各自等满 60 s，整轮超过注入脚本的 240 s 上限被结束，结束前已有 3 处失败，计为测出） |
| H5 | `websocket` 组件；`net/http-server.rkt` 便利入口（路由部分在 H6 补上） | Autobahn fuzzingclient；Node 客户端；用便利入口跑回环测试。完成后 teamchat Hub 就可以开工（2026-12-20 完成：`websocket-test.rkt` 22 项，`interop-test.rkt` 增加 Node WebSocket 客户端 ws、wss 2 项；22 个注入错误全部测出，其中客户端先关 TCP、写超时不放弃连接两项是补了测试之后才测出的；Autobahn 301 个用例 OK 291、NON-STRICT 7、INFORMATIONAL 3、FAILED 0，见「H5 的实现」） |
| H6 | `route`、`static` | 单元测试；Range 和条件请求（2026-12-20 完成：`route-test.rkt` 5 项、`static-test.rkt` 9 项；32 个注入错误全部测出，其中 `..` 段检查一项是补了测试之后才测出的：点文件检查、解析后路径检查和 Racket 的 `bytes->path-element` 各自也会拦住 `..`，测试改为关掉前两项再检查，见「H6 的实现」） |
| H7 | 性能：压测程序、热路径优化；先决条件 C2 和 `rkttls-engine` 组件 | 按 §6 第 3 项给出报告（2026-12-20：明文 keep-alive 0 B 和 1 KiB 达到 Node 的 56.1% 和 51.9%，64 KiB 是 41.5%，未达到；10000 个空闲 WebSocket 连接在 Homebrew 的 Racket CS 9.3.38 上未达到，原因是 Racket CS 在 macOS 上的构建缺陷；改了构建配置并重新构建后达到：10000 个全部回显，0 个错误，保持期间 CPU 4.55 s，RSS 1,280,960 KiB，每个连接约 100 KiB；`rkttls-engine-test.rkt` 11 项；24 个注入错误测出 20 个，见「H7 的实现」） |
| H8 | `structure-test`、文档、Linux 验证 | 全部测试通过，之后合入（2026-12-20 完成：`structure-test.rkt` 6 项，10 个注入错误全部测出；macOS 上 Homebrew 和本分支构建的 Racket 各 171 项、lan-11 Linux 上 166 项全部通过；Linux 上 10000 个空闲 WebSocket 连接正常；见「H8 的实现」。2026-12-20 合入 v9.3-dev，合并提交 `9636856ad4`） |
| H9 | 性能：请求之间的阻塞读和巡检线程；输出不复制；响应头、首部查找、路由的热路径 | 与 H8 交替运行对比（2026-12-20：明文 keep-alive 0 B、1 KiB、64 KiB 分别为 Node 的 61.3%、61.2%、56.4%，H8 是 46.9%、47.1%、44.9%；TLS keep-alive 和短连接没有变慢；176 项通过；7 个注入错误测出 5 个，没测出的 2 个推断是等价变异；见「H9 的实现」） |
| H10 | 性能报告的阶段 1：写出快路径、停止标志、整个请求头一遍扫描、`catch`、懒 body、plain head | 与 H9 交替运行对比（2026-12-21：1 KiB 明文 keep-alive，macOS 为 Node 的 66.8%（H9 60.5%），Linux 为 Go 的 74.5%（H9 59.9%）；报告推断的 86% 和 98% 未达到；178 项通过；14 个注入错误测出 13 个，没测出的 1 个推断是等价变异；见「H10 的实现」） |
| H11 | 性能报告的阶段 2：rktio 长期 poll 集保持注册、批量取事件 | 与改动前的 Racket 交替运行对比（2026-12-21：1 KiB 明文 keep-alive，Linux 为 Go 的 88.0%（改动前 74.0%），macOS 为 Node 的 78.1%（改动前 67.8%）；最小循环每个请求 2.98 次系统调用，验收线 3.1 次达到；见「H11 的实现」） |
| H12 | 性能：Connection: keep-alive 走快路径、sealed 结构体、响应头整行写、常量响应头只检查一次、路由不哈希、扫描内循环局部 unsafe | Linux 上与 Go 交替 6 次，每次不低于 Go；macOS 上 3 次中位数不低于 Node（2026-12-21：Linux 为 Go 的 107.0%，达到；macOS 为 Node 的 91.9%，未达到；macOS 185 项、Linux 179 项通过；14 个注入错误测出 13 个，没测出的 1 个推断是等价变异；见「H12 的实现」） |
| H13 | 快速通道：编译期展开的路由和响应头、不分配内存的请求头扫描、连接驱动里成批回答并回退到引擎 | macOS 上 3 次以上中位数不低于 Node；Linux 上与 Go 交替 6 次，每次不低于 Go（2026-12-21：macOS 4 轮中位数为 Node 的 104.7%，达到，其中 1 轮为 98.1%；Linux 为 Go 的 143.7%，6 轮都高于 Go，达到，是 Zig 的 56.6%；macOS 214 项、Linux 208 项通过；17 个注入错误测出 16 个，没测出的 1 个推断是等价变异；见「H13 的实现」） |
| H14 | 性能：rktio 在 macOS 上读写套接字改用 `read`/`write` | macOS 上每个请求的指令少于 H13（2026-12-21：少 1,994 条，3.1%，达到；请求/s 为 H13 的 1.011，在波动范围内；Linux 上 `read`/`write` 使请求/s 降到 0.963，所以只在 macOS 上改；net/http、`udp`、`tcp-wait`、`port` 测试在两个平台通过；见「H14 的实现」） |
| H15 | 性能：rktio 在短读之后跳过下一次读 | 两个平台上每个请求少 1 次系统调用（2026-12-21：macOS 3.06 → 2.06，与 Node 的 2.04 持平，指令少 2,379 条，3.8%，请求/s 为 H14 的 1.013，在波动范围内；Linux 2.99 → 2.03，内核态指令少 1.6k，请求/s 为 H14 的 1.050，6 轮都更高，是 Go 的 1.508 倍、Zig 的 0.590；达到；net/http、`udp`、`tcp-wait`、`port` 测试和 rktio 演示程序在两个平台通过；6 个注入错误 macOS 全部测出，Linux 测出 5 个，另 1 个在 Linux 上等价；见「H15 的实现」） |
| H16 | 分析：Linux 上快速通道与 Zig 的用户态差距，逐项归到函数，不改代码 | 26.1k 条用户态指令逐项归因（2026-12-21：13.7k 是 Racket 运行时的下限，即最小循环 floor 的实测值，其中调度器每轮的 will 轮询、线程参数赋值和 fd 信号量登记共 6.0k；12.4k 在 net/http，其中请求头扫描 4.9k；单步跟踪与 `perf stat` 在 floor 上一致；见「H16 的分析」） |
| H17 | 性能：运行时两次 GC 之间不轮询 will，线程参数和引擎计时器处理器不经 Chez 的线程参数赋值 | floor 和快速通道每请求各少约 4k 条用户态指令（2026-12-22：Linux floor 13,754 → 9,489，快速通道 26,142 → 21,778，请求/s 分别为 H15 的 1.048 和 1.057 倍，4 轮都更高，快速通道是 Zig 的 0.622；macOS 每请求少 5.16k 条指令；达到；6 个注入错误测出 5 个，没测出的 1 个是等价变异；两个平台的 `thread`、`sync`、`will`、`param`、`parallel`、`place`、`udp`、`tcp-wait`、`port` 测试和 net/http 通过；见「H17 的实现」） |
| H18 | 性能：请求头扫描用不带检查的展开循环，字段名匹配由一张表在编译期生成 | 扫描压测请求头不超过 1.5k 条用户态指令（2026-12-22：Linux 5,006 → 1,169，macOS 4,878 → 1,251，达到；Linux 快速通道每请求 21.8k → 18.0k 条，请求/s 中位数为 H17 的 1.044 倍，4 轮里 3 轮更快，是 Zig 的 0.644；新旧扫描器在 1,200 万个请求头上结果相同；16 个注入错误测出 15 个，没测出的 1 个推断是等价变异；net/http 两个平台通过；见「H18 的实现」） |
| H19 | 性能：事件循环，一个线程服务多个连接（`#:event-loop`，默认关闭） | Linux 不低于 Zig 的 0.88，用户态指令不超过 7k（2026-12-22：0.902，6.3k；其余见「H19 的实现」） |
| H20 | 性能：多个事件循环，各在一个并行线程里（`#:loops`，默认关闭） | Linux 3 个核不低于 Zig 的 0.85（2026-12-22：0.877；其余见「H20 的实现」） |
| H21 | 性能：TLS 连接进事件循环（沿用 `#:event-loop` 和 `#:loops`） | lan-11 上 TLS 长连接的请求/s 超过 Node 和 Go，单核和 4 核、0 B 到 64 KiB（2026-12-23：最低是 64 KiB、4 核时 Node 的 1.29 倍；其余见「H21 的实现」） |
| H22 | 性能：不进循环的 TLS 长连接（默认模式和快速通道，用法不变） | lan-11 上 1 KiB 的请求/s 超过 Node 和 Go（2026-12-24：默认模式是 Go 的 1.16 倍、Node 的 1.30 倍）；64 KiB 默认模式是 Node 的 0.97，没有超过 |
| H23 | 性能：默认模式 16 KiB 到 128 KiB 的响应，头和正文一次写出 | lan-12 上 64 KiB（2026-12-25）：明文是 Node 的 1.07 倍、Go 的 0.98 倍，没有超过 Go；TLS 是 Node 的 1.28 倍、Go 的 1.34 倍。lan-11 未测 |
| H24 | 性能：默认模式每个普通请求的固定开销（保留响应头、一遍构建请求头、省去 `catch` 和事件列表） | lan-11 上明文 64 KiB 与 Node 之比的 95% 区间下限高于 1.00，其他场景不变慢，指令数最多多 1%（2026-12-26：1.047，区间 1.045–1.055，达到；默认模式 1 KiB 是改动前的 1.16 倍；第二批之后是 1.096，区间 1.086–1.111，默认模式 1 KiB 再快 1.05 倍；见「H24 的实现」） |

规模推断（按行数，参照 net/quic 各阶段）：

| 阶段 | 库代码 | 测试 |
|---|---|---|
| H1 | 约 900 | 约 700 |
| H2 | 约 900 | 约 700 |
| H3 | 约 700 | 约 500 |
| H4 | 约 800 | 约 500 |
| H5 | 约 550（含便利入口约 150） | 约 400 |
| H6 | 约 500 | 约 300 |
| H7 | 约 400，不含 C2 | — |
| H8 | — | 约 200 |
| H9 | 增 338 行、删 81 行（实测） | 测试增 113 行，诊断程序 252 行（实测） |
| H10 | 增 320 行、删 57 行（实测） | 测试增 94 行，诊断程序增 33 行、删 10 行（实测） |
| H11 | rktio 的 C 代码增 267 行、删 176 行，io 层增 23 行、删 6 行（实测，不含生成的 `schemified/io.scm`） | 测试增 482 行、删 10 行，诊断程序增 17 行、删 2 行（实测） |
| H12 | 增 237 行、删 75 行（实测，其中结构体选项 48 行） | 测试增 104 行、删 1 行（实测） |
| H13 | 增 421 行、删 13 行（实测：新文件 308 行，其中 `fast.rkt` 182 行、`scan.rkt` 126 行；改动 113 行） | 测试 270 行，压测服务端 35 行（实测） |
| H14 | rktio 增 16 行、删 2 行（实测） | — |
| H15 | rktio 增 91 行、删 13 行（实测） | rktio 演示程序增 141 行（实测） |
| H17 | `racket/src/cs` 增 171 行、删 79 行（实测；其中 `will-executor.ss` 增 94 行、删 72 行，不计缩进变化是增 44 行、删 22 行） | `thread.rktl` 增 27 行；注入错误驱动程序 81 行和 70 行（实测，未放进仓库） |
| H18 | 增 173 行、删 73 行（实测；新文件 `head-match.rkt` 80 行） | `fast-test.rkt` 增 58 行；注入错误、差分和微基准程序未放进仓库 |
| H19 | 增 622 行、删 64 行（实测；3 个新文件共 424 行） | 增 461 行、删 22 行（`loop-test.rkt` 403 行）；注入错误、连接数和内存的测量程序未放进仓库 |
| H20 | 增 237 行、删 64 行（实测） | 增 230 行、删 63 行；原型、测量和注入错误程序未放进仓库 |
| H21 | 增 305 行、删 48 行（实测，不计本文件） | 增 469 行、删 17 行（`loop-tls-test.rkt` 408 行）；测量和注入错误程序未放进仓库 |
| H22 | 增 162 行、删 44 行（实测，不计本文件） | 增 140 行、删 13 行；测量和注入错误程序未放进仓库 |
| H23 | 增 107 行、删 42 行（实测，不计本文件） | 增 60 行、删 3 行；测量和注入错误程序未放进仓库 |
| H24 | 增 404 行、删 227 行（实测，不计本文件；新文件 `head-build.rkt` 187 行） | 增 287 行；差分、测量和注入错误程序未放进仓库 |
| H24 第二批 | 增 289 行、删 66 行（实测，不计本文件；新文件 `tree.rkt` 29 行、`plain-match.rkt` 133 行） | 增 263 行；差分、测量和注入错误程序未放进仓库 |

## 5. 对端可驱动的状态与上限（缺省值；全部可以配置）

| 项 | 缺省值 | 超出时 |
|---|---|---|
| 请求行长度 | 8 KiB | 414，关闭连接 |
| 单个字段行长度 | 8 KiB | 431，关闭连接 |
| 首部总字节数（含 trailer） | 64 KiB | 431，关闭连接 |
| 字段数 | 100 | 431，关闭连接 |
| 请求体（Content-Length 或 chunked 累计） | 10 MiB，处理函数可以按请求调整 | 413，关闭连接 |
| chunk-size 行长度 | 1 KiB（chunk 扩展忽略） | 400，关闭连接 |
| pipelining 中待处理的请求数 | 16 | 停止读取，直到队列变短 |
| 待发送的输出（`pending-output`；任意正整数，很大的值等于不限） | 64 KiB，加一个响应 | 停止处理和读取请求，直到发出 |
| 读首部超时（从首字节或上一个响应结束时算） | 10 s | 408，关闭连接 |
| 读消息体的空闲超时（只在处理函数等内容时算） | 30 s | 408，关闭连接 |
| keep-alive 空闲超时 | 60 s | 直接关闭 |
| 写超时（对端不读） | 30 s | 放弃连接 |
| 最低写出速率（`write-rate`；等待时间每累计一个写超时检查一次） | 不限 | 放弃连接 |
| 正常关闭时读掉对端数据的时间和字节数（`linger`、`linger-bytes`） | 1 s；256 KiB | 关闭套接字 |
| accept 失败后重试的间隔（`accept-retry`） | 0.05 s | — |
| 事件循环失败或被杀后多久启动新的（`loop-restart`） | 1 s | 其间连接在线程里 |
| pipelining 时响应是否等下一个响应一起写（`hold-responses?`） | 是 | — |
| 总连接数；每个来源地址的连接数 | 10000；256 | 总数满了就暂停 accept；单个地址满了，新连接直接关闭 |
| WebSocket 单帧大小；单条消息大小；分片数 | 1 MiB；16 MiB；1024 | 关闭码 1009 |
| WebSocket 控制帧 | ≤125 字节，不分片（RFC 6455 §5.5） | 关闭码 1002 |
| WebSocket ping 间隔；多久收不到 pong 断开；关闭握手超时 | 30 s；90 s；5 s | 关闭连接 |

## 6. 决定（用户 2026-12-17）

| 事项 | 决定 |
|---|---|
| 库外便利模块 | 加：`racket/collects/net/http-server.rkt`，随 Racket 核心发行（§1） |
| permessage-deflate | 不进 v1 |
| HTTP/2 | 排在 v1 之后 |
| HTTP/3 | 排在 v1 之后，基于 net/quic（Q0–Q8 已完成）。分两个阶段：QPACK（RFC 9204）；HTTP/3 的帧与流映射（RFC 9114）。处理函数接口（`http-request`、`http-response`）与 HTTP 版本无关，HTTP/3 直接复用；`http-upgrade` 只用于 HTTP/1.1。浏览器先经 TCP 收到 `Alt-Svc` 才改用 h3，所以 HTTP/1.1 服务端保留。WebSocket over HTTP/3（RFC 9220）不在计划内，浏览器支持情况未查证 |
| 性能目标 | 明文 keep-alive 的每秒请求数不低于同一台机器上 Node `http` 的 50%；10000 个空闲 WebSocket 连接下服务器正常工作，并记录 RSS |
| 压测工具 | 不装 `wrk`；用 `ab` 和一个用 Go 写的压测程序（放在测试目录），对照组是同一台机器上的 Go `net/http` 和 Node `http` |
| C2（公开 rkttls 的 engine 接口） | 同意，在 H7 做 |
| 文档 | 只写本 README（与 net/quic 相同） |

## 7. 性能设计

1. 每个连接只分配一块读缓冲，解析结果是缓冲内的偏移。首部名转成小写 bytes，首部值在用到时才解码。
2. 起始行和首部的扫描用 fixnum 循环，不用 `regexp-match`。
3. 响应头写进一块重复使用的缓冲，连同不大的消息体只调用一次 `write-bytes`，每批结束时 flush 一次（pipelining 时多个响应合并写出）。
4. `Date` 头每秒生成一次。时钟是接口值，util 仍是纯函数。
5. 明文连接：一个连接一条线程，直接读写 TCP 端口，中间不经过 pipe。两个请求之间用阻塞读等待，空闲超时和停止由巡检线程关闭输入端口来实现（H9）。应用用 `#:event-loop` 打开后，只有快速通道请求的连接由一个线程统一服务（H19）；再给 `#:loops n` 时由 n 个并行线程分担（H20）。
6. TLS 连接：H4 先用 rkttls 端口，H7 改用 C2 的 engine 直驱（TLS keep-alive 从 26k/s 到 43k/s）。打开 `#:event-loop` 后，快速通道的 TLS 连接也由循环服务（H21）。不进循环的连接从第二个请求起由线程自己收发记录（H22）。
7. 测量：
   - 机器：macOS arm64 和 lan-11 Linux；
   - 场景：明文和 TLS；keep-alive 和短连接；响应体 0 B、1 KiB、64 KiB；WebSocket 回显；
   - 指标：每秒请求数、p50 和 p99 延迟、CPU、每 1000 个空闲连接的 RSS。
