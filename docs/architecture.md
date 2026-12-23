# Pipi 系统架构设计文档

## 1. 架构决策记录（ADR）

| 编号 | 决策主题 | 选定方案 | 放弃的备选方案与原因 |
| :--- | :--- | :--- | :--- |
| **ADR-01** | 宿主机 Daemon 与中继语言 | **Go 1.27+** 单文件跨平台构建（`pipid` + `pipi-relay`） | Swift 无法跑在 Linux 开发机与 VPS；TS/Bun 需绑定运行时且内存与单文件分发不如 Go；Rust 初期开发成本偏高 |
| **ADR-02** | 网络穿透与零配置传输 | **零知识 E2EE 中继 (`pipi-relay`, Go 单文件部署 VPS，WSS 443)** 作为统一零配置通道；代码层保留 `RemoteTransport` 接口抽象，但**不实现 mDNS / Tailscale 双通道自动热切换** | 仅依赖 Tailscale 会导致 iOS 单 VPN 槽位与 Loon/Surge/Clash 等代理 App 互斥；在自有 VPS 443 WSS 已足够低延迟的前提下，维护局域网直连热切换与 iOS 本地网络权限状态机收益极低且易引入断连 Bug |
| **ADR-03** | 端到端加密与防重放模型（E2EE） | 配对阶段 **X25519 ECDH + HKDF-SHA256** 派生双向对称密钥，所有业务帧走 **AES-256-GCM**（AAD 绑定路由）；**Nonce 为持久化递增 `epoch(4B)` ‖ 连接内递增 `counter(8B)`**，接收端校验 `(epoch, counter)` 严格字典序递增 | 仅靠中继 TLS 终止会使中继可窥探代码与 Plan；不持久化 `epoch` 会导致进程重启后 Nonce 归零引发致命 AES-GCM Nonce 重用或误报重放；每帧落盘 `counter` 会拖垮流式性能 |
| **ADR-04** | Plannotator 移动化与独立审批方案 | **`pipid` 本地 JSON 适配器**（隔离调用 `GET /api/plan`、`POST /api/approve`、`POST /api/deny` / `POST /api/feedback`）+ **iOS 纯原生 SwiftUI `PlanReviewView`**（Markdown 分块渲染 + 段落/全文 Comment + `:::question` 原生卡片），并**支持独立（Standalone）跨 Agent 审阅**（`sessionId` 可为 `null`，不强绑定 `pipid` 会话）；Diff Review 放在 M2 | WebView + `WKURLSchemeHandler` 存在 WebKit 丢弃 `fetch(POST)` Body 与 SSE 兼容风险，且需要整套 HTTP/SSE 隧道协议与脆弱的移动端 CSS 注入；允许独立审阅几乎零成本，即可让终端原生 `pi` / Claude Code / OpenCode 触发的 Plannotator 直接获得原生移动审批能力 |
| **ADR-05** | 后台推送唤醒与安全边界 | **`pipi-relay` 集中托管 `.p8` Auth Key 直推 Apple APNs（HTTP/2）**，宿主机仅发送**极简脱敏元数据**；点击锁屏通知经 Face ID / 解锁通过 `pipi://` DeepLink 秒进原生 `PlanReviewView`；**不引入 Live Activities 灵动岛 Widget Target** | 宿主机各自配置 `.p8` 无法分发给普通用户；锁屏免解锁后台盲审 Approve 对拥有宿主机 `bash` 权限的 Agent 风险过高；Live Activities 工程复杂度高而普通 APNs 已覆盖全部核心提醒节点 |
| **ADR-06** | Agent 引擎解耦与双模式融合 | 抽象 **`agent.Provider` 接口**；M1 实现 `PiRPCProvider`（`pi --mode rpc`，含阻塞型 `extension_ui_request` 拦截），M2 实现 `PiBridgeProvider`（终端 `pi-extension`） | 硬编码绑定 Pi 具体结构体会导致未来接入 ACP（Claude Code / Codex / OpenCode）时协议与客户端大改；纯 PTY 镜像在手机小屏体验差且无法结构化联动 |
| **ADR-07** | 本地持久化与会话事件分页 | 宿主机引入纯 Go **SQLite（`modernc.org/sqlite`）** 存设备公钥/持久化 `epoch`/事件游标/近期热事件/审计日志；M2 仅提供当前会话 `session.get_events` 向上分页，**不解析上游 Pi JSONL 历史会话树** | 纯内存状态在 `pipid` 重启/升级后会丢失设备配对、Nonce 代际与会话游标；维护上游不断演进的 JSONL 树形解析器用于手机端旧会话分叉续跑投入产出比过低 |
| **ADR-08** | 宿主机防休眠与轻量安全模式 | `pipid` M1 即内置**按需防休眠**（有活跃会话或待审 Plannotator 时持有 macOS `caffeinate` 断言，空闲自动释放）；M2 补充 **`Plan-Only` 安全模式**，**不做手机端 Git Worktree 并发管理** | 手工运行全局 `caffeinate` 违背零配置且费电；手机小屏管理多 Worktree 分支创建与脏目录清理心智负担过重 |
| **ADR-09** | 客户端形态与依赖策略 | 原生 iOS（**iOS 26.0+ / Xcode 27.2+ `project.xcproj` JSON 工程 + Local SPM `Package.swift`（不引入 Tuist） / Swift 6 + SwiftUI** + 原生 Liquid Glass + Apple 原生 `CryptoKit` / `Keychain` / `URLSessionWebSocketTask`），Bundle ID `com.wyq.pipi`；依赖遵循「**原生优先、成熟严选 SPM、模块内隔离**」（安全与网络坚持原生，复杂解析如 Markdown 推荐模块内封装 `swiftlang/swift-markdown`）；语音输入复用系统键盘听写（详见 [ios-design.md](ios-design.md) §3.4） | 优先保障流式渲染帧率、原生 Liquid Glass 质感、代理兼容与安全可控；同时避免在 GFM Markdown 等复杂解析领域重复造轮子，通过 Swift 6 零警告准入与模块隔离守住长期可维护性 |

---

## 2. 总体拓扑与组件边界

```mermaid
flowchart TB
    subgraph Client["iPhone (com.wyq.pipi)"]
        AppState["AppState / HostManager / DraftStore"]
        CryptoIOS["E2EE Engine (CryptoKit + Persistent Epoch)"]
        TransportIOS["RemoteTransport (RelayWSTransport)"]
        ChatUI["ChatView (33ms Delta Coalescer + UI Sheet)"]
        PlanUI["PlanReviewView (纯原生 Markdown + 段落 Comment + :::question + M2 Diff)"]
        Keychain["iOS Keychain (设备私钥 / 会话密钥 / Epoch)"]
        PushRouter["UNUserNotificationCenter (Face ID -> DeepLink)"]
    end

    subgraph RelayBox["pipi-relay (开发者托管 / 可自托管 Go 单文件 VPS)"]
        RelayWS["WSS 443 盲路由 Hub (仅读 hostId/deviceId)"]
        RelayPair["一次性配对暂存区 (5min TTL)"]
        RelayAPNs["集中 APNs Push Gateway (.p8 ES256 HTTP/2)"]
    end

    subgraph Host["宿主机 (macOS / Linux)"]
        subgraph Pipid["Go Daemon: pipid"]
            TransportGo["Relay Outbound Client (WSS 443)"]
            CryptoGo["E2EE Engine (X25519 + AES-GCM + Persistent Epoch)"]
            Hub["Session Hub + 内存热缓冲 + 补帧/分页"]
            SQLite["SQLite Store (devices / epochs / cursors / events / audit)"]
            Provider["agent.Provider 接口"]
            PiRPC["PiRPCProvider (pi --mode rpc)"]
            PiBridge["PiBridgeProvider (127.0.0.1 幂等 Bridge, M2)"]
            PlanAdapter["Plannotator Watcher + 本地 JSON 适配器 (含独立跨 Agent 审批)"]
            SleepGuard["按需防休眠控制器 (caffeinate 断言)"]
        end

        PiSub["子进程: /Users/wyq/.local/bin/pi --mode rpc"]
        PiTerm["用户终端: pi + @pipi/remote-bridge (M2)"]
        OtherAgent["其他终端 Agent (原生 pi / Claude Code / OpenCode)"]
        PlanHTTP["Plannotator 本地服务 (127.0.0.1:random)"]
    end

    Apple["Apple APNs (api.push.apple.com / sandbox)"]

    AppState --- Keychain
    AppState --- CryptoIOS
    ChatUI --- CryptoIOS
    PlanUI --- CryptoIOS
    PushRouter --> PlanUI
    CryptoIOS <--> TransportIOS

    TransportIOS <-->|"WSS 443 E2EE 密文"| RelayWS
    RelayWS <-->|"出站 WSS 443 E2EE 密文"| TransportGo
    RelayPair <--> TransportIOS
    RelayPair <--> TransportGo

    TransportGo <--> CryptoGo
    CryptoGo <--> Hub
    CryptoGo <--> PlanAdapter
    Hub <--> SQLite
    Hub <--> Provider
    Hub --> SleepGuard
    PlanAdapter --> SleepGuard
    Provider --> PiRPC
    Provider --> PiBridge
    PiRPC <--> PiSub
    PiBridge <--> PiTerm
    PiSub -.-> PlanHTTP
    PiTerm -.-> PlanHTTP
    OtherAgent -.->|"独立触发 Plannotator"| PlanHTTP
    PlanAdapter -->|"sessions --json + GET /api/plan + POST /api/approve|/deny|/feedback"| PlanHTTP
    PlanAdapter -->|"脱敏事件触发 (支持 sessionId=null)"| RelayAPNs
    Hub -->|"脱敏事件触发 (UI 阻塞/完成/报错)"| RelayAPNs
    RelayAPNs --> Apple
    Apple --> PushRouter
```

---

## 3. 零知识中继服务（`pipi-relay`）设计

`relay/` 是一个**极简、无业务状态、零知识**的单文件 Go 服务，部署在开发者自有 VPS（或由用户一键自托管），仅承担三项职责：

1. **配对撮合（`/v1/pair/*`）**：
   - `pipid pair` 向中继申请临时配对槽位（5 分钟 TTL、最多尝试 3 次即毁），并在本地终端打印包含 `relayUrl`、`hostId`、`pairCode` 与 **宿主机静态 X25519 公钥（`hostPubKey`）** 的二维码。
   - iOS 扫码后将自身生成的 `devicePubKey`、`deviceId`、`deviceName` 及经 `pairCode` 认证的配对包投递至中继；`pipid` 校验 `pairCode` 成功后落盘 `devicePubKey` 并确认签发中继接入令牌。
   - **密钥绝不落地中继**：中继仅透传双方公钥与认证标签，无法计算 ECDH 共享密钥。
2. **E2EE 密文盲路由（`GET /v1/ws`）**：
   - 宿主机 `pipid` 与 iPhone 客户端均以**出站 WSS 443** 连接到 `pipi-relay`（无需开放宿主机入站端口，天然穿透 NAT 与防火墙，且与 iPhone 上任何代理 App 零冲突）。
   - 中继仅解析外层明文信封（`from`、`to`、`kind`、`epoch`、`counter`），按 `hostId` ↔ `deviceId` 转发内层 `ciphertext`（AES-256-GCM 密文），不持久化聊天记录与代码；当目标宿主机离线时返回 `HOST_OFFLINE` 并附带宿主机 `lastSeenAt` 供客户端做离线诊断。
3. **集中 APNs Push Gateway（`POST /v1/push/register` & `POST /v1/push/notify`）**：
   - 仅 `pipi-relay` 持有苹果后台下载的 `AuthKey_XXXX.p8`（权限 `0600`），通过 Go 标准库 `crypto/ecdsa` 签发并缓存 ES256 JWT（45 分钟自动刷新），使用 HTTP/2 直连 Apple Sandbox / Production APNs。
   - 设备与 `deviceToken`、`apnsEnv`（`sandbox` / `production`）注册关系保存在中继轻量 SQLite 中；`pipid` 触发推送时仅允许传递**脱敏白名单字段**（`hostName`、`projectName`、`event`、`hostId`、`sessionId`、`reviewId`、`requestId`），严格禁止任何代码、Prompt 与 Plan 正文进入推送网关。
   - 当 `event == "plannotator_opened"` 且为独立审阅（`sessionId == null`）时，中继自动使用 `reviewId` 作为 APNs `thread-id` 并生成 `pipi://review/{hostId}/{reviewId}` 直达链接。

---

## 4. 宿主机 Go Daemon（`pipid`）核心模块设计

### 4.1 端到端加密、持久化 `epoch` 与传输层（`internal/crypto/` & `internal/transport/`）
- **密钥派生**：每个已配对设备与宿主机共享一对独立双向密钥：
  - 基于 `X25519(hostPriv, devicePub)` + `HKDF-SHA256(salt=pairCode, info="pipi-e2ee-v1-c2h" / "pipi-e2ee-v1-h2c")` 派生 `key_c2h` 与 `key_h2c`，防止反射攻击。
- **防重启 Nonce 重用规则（关键安全设计）**：
  - 每条帧使用 `AES-256-GCM`，12 字节 Nonce 为 `uint32_be(epoch) || uint64_be(counter)`，AAD 绑定外层路由元信息（`pipi:v1:<kind>:<from>:<to>`）。
  - **发送端**：每个已配对的对端维护一个持久化的 `send_epoch`（`pipid` 存 SQLite，iOS 存 Keychain）。每次进程启动或新建立一次会话连接时，执行 **`send_epoch += 1` 并持久化落盘一次**，连接内 `counter` 从 `1` 开始纯内存单调递增。
  - **接收端**：维护持久化/内存的 `(last_recv_epoch, last_recv_counter)`，仅接受满足 **`(epoch > last_recv_epoch) || (epoch == last_recv_epoch && counter > last_recv_counter)`** 的帧，否则直接拒绝并返回 `REPLAY_DETECTED`。
  - 既避免了每帧写盘的性能损耗，又 **100% 杜绝进程重启后同密钥同 Nonce 重用**。
- **单一稳定传输通道**：默认且统一通过出站 WSS 443 连接 `pipi-relay`（支持配置官方默认或自托管中继 URL），所有业务帧始终端到端加密。

### 4.2 `agent.Provider` 抽象与双模式融合（`internal/agent/`）
面向未来 **ACP (Agent Client Protocol)** 演进，宿主机将 Agent 驱动层抽象为统一接口：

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

分两步实现两个 Provider：
1. **`PiRPCProvider`（M1 基础版，M2 补齐 `Plan-Only`）**：
   - 驱动 `/Users/wyq/.local/bin/pi --mode rpc`（路径可配置）。
   - **工作目录白名单**：`session.create` 传入的 `cwd` 必须经 `filepath.EvalSymlinks` 规范化并确认位于 `allowed_roots` 内，严禁 `..` 路径穿越。
   - **强制环境变量**：注入 `PLANNOTATOR_BROWSER=none` 与 `PLANNOTATOR_ORIGIN=pi`。
   - **严格 `\n` JSONL 分帧**：使用 `bufio.Reader.ReadBytes('\n')`（上限 16MB 防 OOM），避免通用行扫描器把 `U+2028`/`U+2029` 误拆或触发 64KB 截断。
   - **双向 UI 交互透传**：按 `docs/spike-findings.md` 过滤非阻塞通知（`setStatus`/`setWidget`/`notify`），仅将阻塞型 `extension_ui_request`（`confirm` / `select` / `input` / `editor`）转为标准 `session.ui_request` 推送给 iPhone；若无客户端在线，立即经 `pipi-relay` 发送脱敏 APNs 提醒；收到 `session.ui_response` 后写回 Pi stdin。
   - **进程组优雅回收**：关闭会话或 `pipid` 退出时先向进程组发 `SIGINT`，3s 超时后发 `SIGKILL`。
   - **M2 增强能力**：`Plan-Only` 安全模式与 `follow_up` 前端接入。
2. **`PiBridgeProvider`（M2-02，配合 `pi-extension/`）**：
   - 仅监听 `127.0.0.1:<bridgePort>`（或 `0600` Unix Socket），鉴权密钥存于 `~/.config/pipi/bridge.secret`（`0600`）。
   - `pi-extension` 采用**指数退避静默重连**（`pipid` 未启动时零报错、零耗时），携带基于 Pi 会话文件路径生成的稳定 `clientSessionKey` 实现幂等复用。

### 4.3 纯 Go SQLite 持久化与分页（`internal/store/`）
- **SQLite 存储（`modernc.org/sqlite`，`CGO_ENABLED=0`）**：
  - 持久化 `paired_devices`（设备 ID、X25519 公钥、持久化 `send_epoch`/`recv_epoch`、吊销状态）、`sessions` 元数据与 `seq` 游标、`session_events` 近期热事件表、`push_dedup` 去重记录与 `audit_logs` 审计表。
- **当前会话分页（M2-03）**：
  - 基于 `session_events` 表支持 `session.get_events(beforeSeq, limit)` 向上分页拉取历史事件，不维护上游 Pi JSONL 树形历史索引。

### 4.4 Plannotator 监听、本地 JSON 适配器与独立跨 Agent 审批（`internal/plannotator/`）
严格隔离上游依赖，所有对 Plannotator 本地服务的 HTTP 调用全部收口在一个包内（`internal/plannotator/`）：
- **生命周期监听（`watcher.go`）**：
  - 自适应轮询 `/Users/wyq/.local/bin/plannotator sessions --json`（有活跃会话或活跃审批 `1s`，空闲 `5s`），维护活跃白名单 `reviewId -> http://127.0.0.1:<port>`（若条目未自带 `reviewId`，按 `pn-<pid>-<port>` 稳定派生）。
  - **关联与独立双模式**：检测到新 `reviewId` 时，先尝试按 `cwd`/项目路径匹配 `pipid` 管理的活跃 `sessionId`；**若未命中任何 `pipid` 会话（如本机终端原生 `pi`、Claude Code、OpenCode 触发），则以 `sessionId = null` 作为独立审阅（Standalone Review）处理**——同样纳入白名单、广播 `plannotator.opened`、计入防休眠并触发脱敏 APNs 推送；消失时移除映射并广播 `plannotator.closed`。
- **原生 JSON 适配器（`client.go`）**：
  - 所有调用前强制校验 `reviewId` 位于活跃白名单且解析出的 Host 严格为 `127.0.0.1` / `localhost`（彻底防 SSRF）。
  - `FetchPlan(reviewId)`：调用本地 `GET /api/plan` 读取计划 Markdown 原文、标题、文件路径、已有批注，并缓存 `mode`、`serverSession`、`planRevision`（详见 [spike-findings.md](spike-findings.md)）。
  - `Approve(reviewId, note)`：附带 `serverSession` / `planRevision` 调用本地 `POST /api/approve` 放行，解除 Agent 阻塞（`409` 映射为 `REVIEW_STALE`）。
  - `Deny(reviewId, summary, comments, answers)`：将手机端提交的段落级 `comments[]`、问题回答 `answers[]` 与总评格式化为结构化反馈，按缓存的 `mode` 自动路由至 `POST /api/deny`（`plan` 模式）或 `POST /api/feedback`（`annotate` 模式），遇到 `409` 映射为 `REVIEW_STALE`。

### 4.5 按需防休眠控制器（`internal/power/`）
- macOS 宿主机在 M1 即内置按需防休眠：当存在任意 `state ∈ {running, waiting_review, waiting_ui}` 的会话**或任意活跃待审 Plannotator 实例**时，自动持有子进程 `caffeinate -i -w <pipid_pid>`；全部回到空闲并超过可配置宽限期（默认 5 分钟）后自动释放；Linux 提供 no-op 实现。

---

## 5. 原生 iOS App（`Pipi`）核心架构设计

### 5.1 并发模型、工程结构与依赖边界
- **iOS 26.0+ / Xcode 27.2+ (`project.xcproj` + Local SPM `Package.swift`) / Swift 6** 严格并发（`Sendable` + `actor` + `@Observable`），完整视觉规范、模块分层与代码标准见 [ios-design.md](ios-design.md)。
- **原生优先、成熟严选 SPM 依赖**：加密（`CryptoKit`）、存储（`Security` Keychain）、网络（`URLSessionWebSocketTask`）、测试（`Swift Testing`）坚持 Apple 原生；复杂解析（如 `PipiMarkdown` 封装 `swiftlang/swift-markdown`）在满足 Swift 6 严格并发与模块内 Adapter 隔离前提下优先复用成熟库。语音输入直接复用 iOS 系统键盘原生听写。

### 5.2 极简高性能流式渲染与离线容错
- **Delta Coalescer（33~50ms 合并节流器）**：后台 actor 合并高频 `text_delta` / `thinking_delta`，按固定节拍刷给 `@MainActor`，已完成消息块缓存排版结果，向上滚动浏览历史不抢滚动条。
- **离线草稿与主机诊断（`DraftStore`）**：输入栏内容按 `(hostId, sessionId)` 自动本地防抖暂存，主机离线或断网时清晰展示 `lastSeenAt` 与诊断提示，切回在线后草稿自动恢复。
- **双向 UI 弹窗**：监听 `session.ui_request`，以原生 SwiftUI Sheet 渲染 `confirm` / `select` / `input` 并回传 `session.ui_response`。

### 5.3 纯原生 `PlanReviewView`（零 WebView，核心体验）
1. 无论是从会话顶栏、列表顶部「待审快捷栏」（含独立跨 Agent 审阅）还是锁屏 APNs DeepLink 进入，均发送 `review.fetch(reviewId)`（经 E2EE 拉取 Markdown 与元数据，通常 <50ms 秒开）。
2. **结构化分块解析器**：将 Markdown 切分为带稳定 `blockId` 的块序列（标题、段落、列表、代码块、`:::question` 交互块）：
   - 代码块支持等宽字体与流畅横向滚动；
   - `:::question` 块自动渲染为原生单选/多选卡片，标注 `Recommended` 项并支持填写补充说明；
   - 任意段落轻点/长按弹出轻量原生 Comment 输入框，已添加批注的段落显示醒目的批注条与计数，支持编辑/删除。
3. **底部审批操作栏**：
   - 「退回修改（含 N 条批注）」：发送 `review.deny`，携带 `summary`、`comments[]` 与 `answers[]`；
   - 「批准执行」：二次轻量防误触确认（可选填一句指导 note），发送 `review.approve`；
   - 收到 `REVIEW_STALE` 时提示计划已更新并自动刷新；收到服务端 `ack` 或 `plannotator.closed` 后触发成功触觉反馈并自动返回。

### 5.4 安全锁屏推送与 DeepLink 闭环
- 收到 APNs 通知（`PIPI_PLAN_REVIEW` / `PIPI_UI_CONFIRM` / `PIPI_TASK_DONE`）后，用户点击通知经 Face ID 解锁拉起 App；
- 冷启动与热后台统一由 `DeepLinkRouter` 解析 `pipi://review/{hostId}/{reviewId}`（兼容关联会话与独立跨 Agent 审阅）或 `pipi://session/{hostId}/{sessionId}`，自动确保对应主机 E2EE 连接就绪并直达 `PlanReviewView` 或 `SessionDetailView`。

---

## 6. 安全模型与威胁边界

因为 Agent 具备宿主机 Shell 执行能力，Pipi 实施五层纵深防御：

1. **端到端加密与防重放（第一道防线）**：
   - `X25519 + HKDF-SHA256 + AES-256-GCM`，持久化递增 `epoch` + 连接内递增 `counter` + AAD 绑定路由元信息。即使 `pipi-relay` 被入侵或流量被抓包，也无法解密任何代码、Prompt、Plan 或重放/伪造指令。
2. **零入站暴露与设备强认证（第二道防线）**：
   - 宿主机 `pipid` 仅向外建立出站 WSS 443 连接，不开放任何公网入站端口；本地 Bridge 仅绑定 `127.0.0.1` + `0600` 密钥。
   - 一次性配对码 256-bit 随机、5 分钟 TTL、最多失败 3 次销毁；宿主机随时通过 `pipid devices revoke <deviceId>` 吊销丢失手机授权。
3. **操作权限收敛与人工确认边界（第三道防线）**：
   - `session.create` 严格校验 `allowed_roots` + `EvalSymlinks` 防路径穿越；M2 支持 `Plan-Only` 安全模式。
   - Plannotator 适配器严格校验活跃 `reviewId` 白名单与 `127.0.0.1` 限制，彻底杜绝 SSRF；所有 Plan 审批必须解锁进入原生审阅页确认，不做高危锁屏盲放。
4. **推送隐私隔离（第四道防线）**：
   - 集中 APNs 仅接收脱敏事件类型与主机/项目名，严禁代码、日志、Plan 正文离开 E2EE 信道；`.p8` 私钥仅存 `pipi-relay` 服务端（`0600`），永不下发客户端。
5. **敏感信息保护与可审计性（第五道防线）**：
   - 关键远程动作写入本地 SQLite 审计日志；日志自动脱敏密钥、Token、pairCode 与 deviceToken；提供 `pipid doctor` 一键安全与连通性自检。
