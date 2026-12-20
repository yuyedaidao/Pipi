# Pipi 系统架构设计文档

## 1. 架构决策记录（ADR）

| 编号 | 决策主题 | 选定方案 | 放弃的备选方案与原因 |
| :--- | :--- | :--- | :--- |
| **ADR-01** | 宿主机 Daemon 与中继语言 | **Go 1.27+** 单文件跨平台构建（`pipid` + `pipi-relay`） | Swift 无法跑在 Linux 开发机与 VPS；TS/Bun 需绑定运行时且内存与单文件分发不如 Go；Rust 初期开发成本偏高 |
| **ADR-02** | 网络穿透与零配置传输 | **零知识 E2EE 中继 (`pipi-relay`, Go 单文件部署 VPS，WSS 443)** 作为默认零配置主通道 + **`RemoteTransport` 抽象**保留局域网 mDNS / Tailscale 可选直连 | 仅依赖 Tailscale 会导致 iOS 单 VPN 槽位与 Loon/Surge/Clash 等代理 App 互斥，且要求最终用户自行安装配置 VPN；仅依赖 Cloudflare Tunnel 要求用户自备域名 |
| **ADR-03** | 端到端加密模型（E2EE） | 配对阶段 **X25519 ECDH + HKDF-SHA256** 派生对称密钥，所有业务帧与隧道流量走 **AES-256-GCM**（单调 Nonce 防重放） | 仅靠中继 TLS 终止会使中继服务器可窥探用户代码、Prompt 与 Plan，隐私红线不可接受 |
| **ADR-04** | Plannotator 移动化与防白屏 | iOS 原生 **`WKURLSchemeHandler` (`pipi-review://{reviewId}/`)** 将 HTTP/SSE 请求打包进 E2EE 通道转发至 `pipid` 本地转发 + `WKUserScript` 注入 `mobile-inject.css` | 带子路径的 `/proxy/plannotator/{id}/*` 反向代理在 SPA 发起根绝对路径（`/api/*`、`/assets/*`）请求时极易白屏或 404，且经中继明文反代违背 E2EE；全原生重写 Plannotator 工作量过大（3~5 倍） |
| **ADR-05** | 后台推送唤醒与隐私边界 | **`pipi-relay` 集中托管 `.p8` Auth Key 直推 Apple APNs（HTTP/2）**，宿主机仅发送**极简脱敏元数据**（不含代码与 Plan 正文）；支持锁屏交互式快捷 Approve（后台唤醒 iOS 走 E2EE 发送审批） | 宿主机各自配置 `.p8` 无法分发给普通用户，且绝不可将开发者 `.p8` 打包进客户端；Notification Service Extension 端侧解密增加工程复杂度，对脱敏事件名收益有限 |
| **ADR-06** | Agent 引擎解耦与双模式融合 | 抽象 **`agent.Provider` 接口**；V1 实现 `PiRPCProvider`（`pi --mode rpc`，含 `extension_ui_request` 与 `follow_up`）+ `PiBridgeProvider`（终端 `pi-extension`） | 硬编码绑定 Pi 具体结构体会导致未来接入 ACP（Claude Code / Codex / OpenCode）时协议与客户端大改；纯 PTY 镜像在手机小屏体验差且无法结构化联动 |
| **ADR-07** | 本地持久化与历史会话恢复 | 宿主机引入纯 Go **SQLite（`modernc.org/sqlite`）** 存设备密钥/游标/审计日志，并只读索引 Pi 原生 `~/.pi/agent/sessions/*.jsonl` 会话树，配合**分页快照拉取** | 纯内存环形缓冲在 `pipid` 重启/升级后会丢失全部状态；重连时经 WS 全量灌回大历史会导致手机端卡顿断连 |
| **ADR-08** | 并发隔离与宿主机防休眠 | 同目录并发创建任务时检测提示并支持一键 **Git Worktree 隔离**；`pipid` 内置**按需防休眠**（有活跃/待审会话时持有 macOS 断言，空闲自动释放） | 允许同目录无提示并发写极易互相覆盖代码；手工运行全局 `caffeinate` 导致 Mac 无法正常节能休眠且违背零配置原则 |
| **ADR-09** | 客户端形态 | 原生 iOS（**Swift 6 + SwiftUI**，局部桥接 UIKit `WKWebView` + `Speech` 端侧听写），Bundle ID `com.wyq.pipi`，iOS 17.0+ | 优先保障流式渲染帧率、Keychain 与锁屏后台交互推送集成、端侧语音零延迟与低内存 |

---

## 2. 总体拓扑与组件边界

```mermaid
flowchart TB
    subgraph Client["iPhone (com.wyq.pipi)"]
        AppState["AppState / HostManager"]
        CryptoIOS["E2EE Engine (CryptoKit X25519 + AES-GCM)"]
        TransportIOS["RemoteTransport (RelayWSTransport / DirectTransport)"]
        ChatUI["ChatView (33ms Delta Coalescer + Apple Speech + UI Sheet)"]
        ReviewWV["PlannotatorReviewView (WKWebView + WKURLSchemeHandler)"]
        Keychain["iOS Keychain (设备私钥 / 会话密钥)"]
        PushRouter["UNUserNotificationCenter (DeepLink + 锁屏后台 Approve)"]
    end

    subgraph RelayBox["pipi-relay (开发者托管 / 可自托管 Go 单文件 VPS)"]
        RelayWS["WSS 443 盲路由 Hub (仅读 hostId/deviceId)"]
        RelayPair["一次性配对暂存区 (5min TTL)"]
        RelayAPNs["集中 APNs Push Gateway (.p8 ES256 HTTP/2)"]
    end

    subgraph Host["宿主机 (macOS / Linux)"]
        subgraph Pipid["Go Daemon: pipid"]
            TransportGo["Relay Outbound Client + 可选 LAN/Tailscale Listener"]
            CryptoGo["E2EE Engine (X25519 + AES-GCM)"]
            Hub["Session Hub + 内存热缓冲 + 分页快照"]
            SQLite["SQLite Store (devices / cursors / audit)"]
            Provider["agent.Provider 接口"]
            PiRPC["PiRPCProvider (pi --mode rpc + Worktree)"]
            PiBridge["PiBridgeProvider (127.0.0.1 幂等 Bridge)"]
            HistoryIdx["Pi JSONL 会话树只读索引"]
            Watcher["Plannotator Watcher + 本地 HTTP/SSE 转发器"]
            SleepGuard["按需防休眠控制器 (caffeinate 断言)"]
        end

        PiSub["子进程: pi --mode rpc"]
        PiTerm["用户终端: pi + @pipi/remote-bridge"]
        PlanHTTP["Plannotator 本地服务 (127.0.0.1:random)"]
    end

    Apple["Apple APNs (api.push.apple.com / sandbox)"]

    AppState --- Keychain
    AppState --- CryptoIOS
    ChatUI --- CryptoIOS
    ReviewWV --- CryptoIOS
    PushRouter --- CryptoIOS
    CryptoIOS <--> TransportIOS

    TransportIOS <-->|"WSS 443 E2EE 密文"| RelayWS
    TransportIOS -.->|"可选直连 (LAN mDNS / Tailscale) E2EE"| TransportGo
    RelayWS <-->|"出站 WSS 443 E2EE 密文"| TransportGo
    RelayPair <--> TransportIOS
    RelayPair <--> TransportGo

    TransportGo <--> CryptoGo
    CryptoGo <--> Hub
    CryptoGo <--> Watcher
    Hub <--> SQLite
    Hub <--> Provider
    Hub <--> HistoryIdx
    Hub --> SleepGuard
    Provider --> PiRPC
    Provider --> PiBridge
    PiRPC <--> PiSub
    PiBridge <--> PiTerm
    Watcher -->|"plannotator sessions --json / review"| PlanHTTP
    Watcher -->|"脱敏事件触发"| RelayAPNs
    Hub -->|"脱敏事件触发 (UI 阻塞/完成/报错)"| RelayAPNs
    RelayAPNs --> Apple
    Apple --> PushRouter
```

---

## 3. 零知识中继服务（`pipi-relay`）设计

`relay/` 是一个**极简、无业务状态、零知识**的单文件 Go 服务（约 600~800 行代码），部署在开发者自有 VPS（或由用户一键自托管），仅承担三项职责：

1. **配对撮合（`/v1/pair/*`）**：
   - `pipid pair` 向中继申请临时配对槽位（5 分钟 TTL、最多尝试 3 次即毁），并在本地终端打印包含 `relayUrl`、`hostId`、`pairCode` 与 **宿主机静态 X25519 公钥（`hostPubKey`）** 的二维码。
   - iOS 扫码后将自身生成的 `devicePubKey`、`deviceId`、`deviceName` 及经 `pairCode` 认证的配对包投递至中继；`pipid` 校验 `pairCode` 成功后落盘 `devicePubKey` 并返回中继认证凭证。
   - **密钥绝不落地中继**：中继仅透传双方公钥与认证标签，无法计算 ECDH 共享密钥。
2. **E2EE 密文盲路由（`GET /v1/ws` + `POST /v1/relay/send`）**：
   - 宿主机 `pipid` 与 iPhone 客户端均以**出站 WSS 443** 连接到 `pipi-relay`（无需开放任何宿主机入站端口，天然穿透 NAT 与公司防火墙，且与 iPhone 上任何代理 App 零冲突）。
   - 中继仅解析外层明文信封（`from`、`to`、`kind`、`msgId`），按 `hostId` ↔ `deviceId` 转发内层 `ciphertext`（AES-256-GCM 密文），不持久化聊天记录与代码。
   - 额外提供轻量的短连接接口 `POST /v1/relay/rpc`（单次 E2EE 请求-响应），专供 **iOS 锁屏快捷 Approve 后台唤醒**使用，避免为了点一下“批准”还要冷启动建立整条长连接。
3. **集中 APNs Push Gateway（`POST /v1/push/notify`）**：
   - 仅 `pipi-relay` 持有苹果后台下载的 `AuthKey_XXXX.p8`（权限 `0600`），通过 Go 标准库 `crypto/ecdsa` 签发并缓存 ES256 JWT（45 分钟自动刷新），使用 HTTP/2 直连 Apple Sandbox / Production APNs。
   - 设备与 `deviceToken`、`apnsEnv`（`sandbox` / `production`）注册关系保存在中继轻量 SQLite 中；`pipid` 触发推送时需携带配对时颁发的 `pushCapabilityToken`，且仅允许传递**脱敏白名单字段**（`hostName`、`projectName`、`eventType`、`hostId`、`sessionId`、`reviewId`），严格禁止大文本与代码正文经由推送网关。

---

## 4. 宿主机 Go Daemon（`pipid`）核心模块设计

### 4.1 端到端加密与传输层（`internal/crypto/` & `internal/transport/`）
- **密钥派生**：每个已配对设备与宿主机共享一对独立密钥：
  - 配对时基于 `X25519(hostPriv, devicePub)` + `HKDF-SHA256(salt=pairCode, info="pipi-e2ee-v1")` 派生双向独立的发送/接收密钥（`key_c2h`、`key_h2c`），防止反射攻击。
  - 每条帧使用 `AES-256-GCM`，12 字节 Nonce 由 `epoch(4B) || counter(8B)` 严格单调递增构成，AAD 绑定外层路由元信息（`v || from || to || kind`），防止中继篡改路由或重放帧。
- **多传输通路抽象**：
  - 默认出站连接 `pipi-relay`（可配置默认官方中继或自托管 URL）；
  - 可选开启局域网 mDNS 广播（`_pipi._tcp`）或 Tailscale 监听（Phase 5），所有通道共用同一套 E2EE 加密帧，业务层零感知。

### 4.2 `agent.Provider` 抽象与双模式融合（`internal/agent/`）
为避免被单一工具锁死、面向未来 **ACP (Agent Client Protocol)** 生态演进，宿主机将 Agent 驱动层抽象为统一接口：

```go
type Provider interface {
    Kind() string // "pi-rpc" | "pi-bridge" | (future: "acp")
    Start(ctx context.Context, spec SessionSpec) (SessionHandle, error)
    ListActive() []SessionSummary
}

type SessionHandle interface {
    Prompt(ctx context.Context, text string, attachments []Attachment) error
    Steer(ctx context.Context, text string) error
    FollowUp(ctx context.Context, text string) error
    Abort(ctx context.Context) error
    RespondUI(ctx context.Context, resp UIResponse) error
    SetModel(ctx context.Context, model string) error
    SetThinkingLevel(ctx context.Context, level string) error
    Compact(ctx context.Context) error
    Close(ctx context.Context) error
    Events() <-chan NormalizedEvent
}
```

V1 实现两个 Provider：
1. **`PiRPCProvider`（`internal/agent/pi_rpc.go`）**：
   - 驱动 `/Users/wyq/.local/bin/pi --mode rpc`（路径可配置）。
   - **工作目录白名单**：`session.create` 传入的 `cwd` 必须经 `filepath.EvalSymlinks` 规范化并确认位于 `allowed_roots` 内，严禁 `..` 路径穿越。
   - **可选 `Plan-Only` 安全模式**：创建会话时支持 `mode: "plan_only"`，通过注入系统提示/工具策略参数限制高危写操作与破坏性命令，适合外出只做调研与出计划。
   - **同目录并发检测与 Git Worktree 隔离**：创建任务前检测同一 `cwd` 是否已有 `running` 会话；若存在，返回并发提示或根据请求参数 `worktree: { enabled: true, branch?: "..." }` 自动执行 `git worktree add` 分配隔离目录并在关闭/归档时提供清理。
   - **强制环境变量**：注入 `PLANNOTATOR_BROWSER=none` 与 `PLANNOTATOR_ORIGIN=pi`。
   - **严格 `\n` JSONL 分帧**：使用 `bufio.Reader.ReadBytes('\n')`（上限 16MB 防 OOM），避免通用行扫描器把 `U+2028`/`U+2029` 误拆或触发 64KB 缓冲截断。
   - **双向 UI 交互透传**：监听 Pi RPC 的 `extension_ui_request`（`confirm` / `select` / `input`），转为标准 `session.ui_request` 推送给 iPhone；若当前无活跃客户端在线，立即经 `pipi-relay` 发送脱敏 APNs 提醒；收到手机 `session.ui_response` 后写回 Pi stdin，彻底消除远程死锁。
   - **进程组优雅回收**：关闭会话或 `pipid` 退出时先向进程组发 `SIGINT`，3s 超时后发 `SIGKILL`，杜绝孤儿 `pi` / `bash` 子进程。
2. **`PiBridgeProvider`（`internal/agent/pi_bridge.go` + `pi-extension/`）**：
   - 仅监听 `127.0.0.1:<bridgePort>`（或 `0600` Unix Socket），鉴权密钥存于 `~/.config/pipi/bridge.secret`（`0600`）。
   - `pi-extension` 采用**指数退避静默重连**（`pipid` 未启动时零报错、零耗时；后启动 `pipid` 也能自动上线），并在 `bridge.register` 中携带基于 Pi 会话文件路径生成的稳定 `clientSessionKey`，保证 `pipid` 重启后幂等复用同一 `sessionId`。

### 4.3 纯 Go SQLite 持久化、Pi JSONL 历史索引与分页快照（`internal/store/`）
- **SQLite 存储（`modernc.org/sqlite`，零 CGO 便于交叉编译）**：
  - 持久化 `paired_devices`（设备 ID、X25519 公钥、状态/吊销标记）、`sessions` 元数据与单调 `seq` 游标、`session_events` 近期热事件表（支持按 `beforeSeq` 分页查询）、`push_dedup` 去重记录与 `audit_logs` 操作审计表。
  - `pipid` 重启或升级后，已配对设备与历史会话索引完好无损。
- **Pi 原生 JSONL 会话树只读索引（`internal/store/pi_history.go`）**：
  - 扫描 `~/.pi/agent/sessions/` 下的 JSONL 文件，按 `parentId` 树形拓扑解析当前活跃分支的摘要、项目目录与最后活跃时间（不将其误当作线性日志）。
  - 支持手机端拉取历史列表，并在 `session.create` 传入 `resumeSessionPath` 时，以 Pi 原生恢复参数启动 `pi --mode rpc` 续跑历史任务。
- **断线补帧与分页拉取**：
  - 短时断线通过 `session.attach(lastSeq)` 增量回放；
  - 离线过久返回 `SNAPSHOT_REQUIRED`，客户端按需分页调用 `session.get_events(beforeSeq, limit=50)`，避免大历史消息瞬间打爆 WebSocket 与手机主线程。

### 4.4 Plannotator 监听、E2EE 隧道转发与一键 Diff Review（`internal/plannotator/`）
- **生命周期监听（`watcher.go`）**：
  - 自适应轮询 `plannotator sessions --json`（有活跃会话 `1s`，空闲 `5s`），维护活跃白名单 `reviewId -> http://127.0.0.1:<port>`。
  - 检测到新 `reviewId` → 关联所属 `sessionId` → 广播 `plannotator.opened` → 触发脱敏 APNs 推送；消失时移除映射并广播 `plannotator.closed`。
- **本地 HTTP/SSE 隧道转发器（`tunnel.go`）**：
  - 接收经 E2EE 解密后的 `tunnel.http_req` 帧（含 `streamId`、`reviewId`、`method`、`path`、`headers`、`body`）。
  - 严格校验 `reviewId` 位于活跃白名单且目标地址仅为 `127.0.0.1`（彻底防 SSRF）。
  - 转发给本地 Plannotator，对普通 HTTP 返回 `tunnel.http_res`，对 `text/event-stream`（SSE）持续流式回传 `tunnel.sse_chunk` 直至客户端取消或会话关闭。
- **结构化快捷动作**：
  - `review.approve(reviewId)`：直接向本地 Plannotator `/api/approve` 发起放行（专供锁屏一键 Approve 按钮使用）；
  - `session.open_diff_review(sessionId)`：在目标项目目录以无头模式启动 `plannotator review`（`PLANNOTATOR_BROWSER=none`），随后自动触发 `plannotator.opened`，让手机零额外 UI 成本直接审阅 Git Diff 并回传批注。

### 4.5 按需防休眠控制器（`internal/power/`）
- macOS 宿主机由 `pipid` 内置管理防休眠：当存在任意 `state ∈ {running, waiting_review, waiting_ui}` 的会话时，自动持有一个子进程 `caffeinate -i -w <pipid_pid>`（或 `IOPMAssertion`）；所有会话回到空闲/关闭状态并持续超过可配置宽限期（如 5 分钟）后自动释放，兼顾远程任务不断线与笔记本节能续航。

---

## 5. 原生 iOS App（`Pipi`）核心架构设计

### 5.1 并发模型与零重型依赖
- **iOS 17.0+ / Swift 6** 严格并发（`Sendable` + `actor`）。
- 密码学直接使用 Apple 原生 **`CryptoKit`**（`Curve25519.KeyAgreement`、`HKDF<SHA256>`、`AES.GCM`）；凭证存 **`Security` Keychain**（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，确保**锁屏后台收到推送点 Approve 时仍可安全读取私钥**）；网络使用原生 `URLSessionWebSocketTask` / `URLSession`；语音听写使用原生 **`Speech` (`SFSpeechRecognizer`)**；单测使用 **`Swift Testing`**。

### 5.2 高性能流式渲染与双模式交互
- **Delta Coalescer（33ms~50ms 合并节流器）**：后台 actor 合并高频 `text_delta` / `thinking_delta`，固定节拍刷给 `@MainActor`，已完成消息块缓存排版结果，列表向上滚动阅读历史时不抢滚动条。
- **输入栏能力**：
  - 空闲态发 `session.prompt`；运行态提供「立即插话 (`steer`)」与「排队追问 (`follow_up`)」清晰切换；
  - 内置端侧语音听写按钮（`requiresOnDeviceRecognition = true`，流式上屏文字，松手可微调后发送）。
- **顶栏轻量上下文控制**：展示 Context Window 占用条、当前模型/Thinking 档位快捷胶囊、`/compact` 与「Diff Review」快捷入口。
- **双向 UI 弹窗**：监听 `session.ui_request`，以原生 SwiftUI Sheet / ConfirmationDialog 渲染 `confirm` / `select` / `input` 并回传 `session.ui_response`。

### 5.3 `PlannotatorReviewView`（`WKURLSchemeHandler` E2EE 隧道）
1. 注册自定义 Scheme **`pipi-review`** 到 `WKWebViewConfiguration`。
2. 加载入口为 **`pipi-review://{reviewId}/`**：
   - 页面内的所有根绝对路径资源（`/assets/index.js`、`/api/plan`、`/api/approve`、`/api/external-annotations/stream`）由 WebKit 自动解析到同一 Origin `pipi-review://{reviewId}/...`，**彻底规避子路径反代白屏坑**。
   - `PipiReviewSchemeHandler` 拦截每个 `WKURLSchemeTask`，封装为 E2EE `tunnel.http_req` 帧经当前活跃 `RemoteTransport`（中继或局域网直连）发往 `pipid`，收到 `tunnel.http_res` / `tunnel.sse_chunk` 解密后流式喂给 `WKURLSchemeTask.didReceive(_:)`，任务取消时发送 `tunnel.cancel` 释放后端 SSE 连接。
3. 在 `atDocumentEnd` 注入轻量 `mobile-inject.css`（竖屏单栏排版、收起桌面侧边栏与快捷键提示、放大审批/批注按钮至 `>= 44pt`）。
4. 监听 `plannotator.closed(reviewId)` 事件：触觉反馈并自动 dismiss 返回对话页。

### 5.4 锁屏交互式推送与 DeepLink 闭环
- 注册 `UNNotificationCategory`：
  - `PIPI_PLAN_REVIEW`：附带 `APPROVE_ACTION`（「直接批准」）与 `OPEN_ACTION`（「查看并批注」）；
  - `PIPI_UI_CONFIRM`：附带快捷确认/取消或打开处理。
- 用户在锁屏长按点击「直接批准」时，系统后台唤醒 `UNUserNotificationCenterDelegate`：App 从 Keychain 读取该主机的 E2EE 密钥，通过 `POST /v1/relay/rpc` 发送单包加密的 `review.approve(reviewId)` → `pipid` 解密并调用本地 Plannotator `/api/approve` → 全程 <1 秒且中继零明文接触！

---

## 6. 安全模型与威胁边界

因为 Pi 具备宿主机 Shell 执行能力，Pipi 实施五层纵深防御：

1. **端到端加密（第一道防线）**：
   - `X25519 + HKDF-SHA256 + AES-256-GCM`，单调 Nonce + AAD 绑定路由元信息。即使 `pipi-relay` 被入侵或流量被抓包，攻击者也无法解密任何代码、Prompt、工具输出、Plannotator Plan 或伪造指令。
2. **零入站暴露与设备强认证（第二道防线）**：
   - 宿主机 `pipid` 仅向外建立出站 WSS 443 连接，不开放任何公网入站端口；本地 Bridge 仅绑定 `127.0.0.1` + `0600` 密钥。
   - 一次性配对码 256-bit 随机、5 分钟 TTL、最多失败 3 次销毁；宿主机支持随时通过 `pipid devices revoke <deviceId>` 吊销丢失手机的公钥与授权。
3. **操作权限收敛（第三道防线）**：
   - `session.create` 严格校验 `allowed_roots` + `EvalSymlinks` 防路径穿越；支持可选 `Plan-Only` 安全模式降低外出误操作风险。
   - `Plannotator` 本地隧道严格校验活跃 `reviewId` 白名单与 `127.0.0.1` 限制，彻底杜绝 SSRF。
4. **推送隐私隔离（第四道防线）**：
   - 集中 APNs 仅接收脱敏事件类型与主机/项目名，严禁代码、日志、Plan 正文离开 E2EE 信道；`.p8` 私钥仅存 `pipi-relay` 服务端（`0600`），永不下发客户端。
5. **敏感信息保护与可审计性（第五道防线）**：
   - 所有关键远程动作（创建会话、下发指令、审批 Plan、吊销设备）写入本地 SQLite 审计日志；日志输出自动脱敏密钥、Token、pairCode 与 deviceToken；提供 `pipid doctor` 一键安全与连通性自检。
