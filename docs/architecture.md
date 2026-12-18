# Pipi 系统架构设计文档

## 1. 架构决策记录（ADR）

| 编号 | 决策主题 | 选定方案 | 放弃的备选方案与原因 |
| :--- | :--- | :--- | :--- |
| **ADR-01** | 宿主机 Daemon 语言 | **Go 1.25+** 单文件跨平台 CLI (`pipid`) | Swift 无法跑在 Linux 开发机；TS/Bun 需绑定运行时且标准库反代生态不如 Go；Rust 初期反代与交叉编译开发成本偏高 |
| **ADR-02** | Pi 进程集成方式 | **双模式融合**：`pi --mode rpc` 子进程池 + 极简 TS `pi-extension` | 纯 PTY 终端镜像在手机小屏不可用且无法结构化联动；纯 SDK 绑定 Node 进程隔离差；纯 RPC 无法接管工位终端已有会话 |
| **ADR-03** | 网络穿透与传输层 | **Tailscale 私有组网直连** + `Transport` 抽象接口 | 前期自建公网 Relay 运维和安全成本高；直接公网映射带 `bash` 权限的 Agent 风险不可接受 |
| **ADR-04** | Plannotator 移动化 | Go `httputil.ReverseProxy` 透明反代 + iOS 定制 `WKWebView` + CSS 注入 | 爬取/逆向 Plannotator 私有 HTML 违背其官方契约且脆弱；全原生重写 Plan/Diff 批注器工作量过大（3~5 倍） |
| **ADR-05** | 后台推送唤醒 | Go Daemon 使用 `.p8` Auth Key **直连 Apple APNs (HTTP/2)** | 无需部署第三方中转服务器或依赖 Bark/Webhook，原生态支持锁屏通知与 `pipi://` DeepLink 跳转 |
| **ADR-06** | 客户端形态 | 原生 iOS（Swift 6 + SwiftUI，局部桥接 UIKit `WKWebView`），Bundle ID `com.wyq.pipi` | 优先保障流式列表滚动帧率、低内存与系统推送深度集成 |

---

## 2. 总体拓扑与组件边界

```mermaid
flowchart TB
    subgraph Client["iPhone (com.wyq.pipi)"]
        AppState["AppState / HostManager"]
        TransportIOS["RemoteTransport (DirectWSTransport)"]
        ChatUI["ChatView (节流流式渲染)"]
        ReviewWV["PlannotatorReviewView (WKWebView + 移动端注入)"]
        Keychain["iOS Keychain (Token 存储)"]
        PushRouter["UNUserNotificationCenter -> DeepLinkRouter"]
    end

    subgraph Network["Tailscale WireGuard 私有加密网"]
        TS["Tailscale P2P / DERP 隧道"]
    end

    subgraph Host["宿主机 (macOS / Linux)"]
        subgraph Pipid["Go Daemon: pipid"]
            Listener["HTTP/WS Listener (仅绑定 Tailscale IP + 127.0.0.1)"]
            AuthMW["Auth Middleware (Bearer Token / Proxy Cookie)"]
            Hub["WS Hub + 环形事件缓冲 (seq 补帧)"]
            RPC["Pi RPC Manager (pi --mode rpc)"]
            Bridge["Local Bridge Server (127.0.0.1 专用)"]
            Store["Unified Session Store"]
            Watcher["Plannotator Session Watcher"]
            Proxy["ReverseProxy (/proxy/plannotator/{id}/*)"]
            APNs["APNs Client (.p8 ES256 JWT)"]
        end

        PiSub["子进程: /Users/wyq/.local/bin/pi --mode rpc"]
        PiTerm["用户终端: pi + @pipi/remote-bridge"]
        PlanHTTP["Plannotator 本地服务 (127.0.0.1:random)"]
    end

    Apple["Apple APNs (api.push.apple.com / sandbox)"]

    AppState --- Keychain
    AppState --- TransportIOS
    ChatUI --- TransportIOS
    PushRouter --> ReviewWV
    TransportIOS <--> TS
    ReviewWV <--> TS
    TS <--> Listener

    Listener --> AuthMW
    AuthMW --> Hub
    AuthMW --> Proxy
    Hub <--> Store
    Store <--> RPC
    Store <--> Bridge
    RPC <--> PiSub
    Bridge <--> PiTerm
    Watcher -->|"plannotator sessions --json"| PlanHTTP
    Proxy <-->|"HTTP / SSE / WS 透明转发"| PlanHTTP
    Watcher --> Hub
    Watcher --> APNs
    Store --> APNs
    APNs --> Apple
    Apple --> PushRouter
```

---

## 3. Go Daemon (`pipid`) 核心模块设计

### 3.1 `pi --mode rpc` 子进程管理器（`internal/pi/rpc_manager.go`）
负责由手机端直接创建、驱动与回收的托管 Pi 会话：
- **二进制路径可配置**：默认优先读取配置项 `pi.binary_path`（本机为 `/Users/wyq/.local/bin/pi`），回退 `PATH` 查找。
- **工作目录白名单（安全防线）**：配置文件显式声明 `pi.allowed_roots`（例如 `["/Users/wyq/Work/Project"]`）。手机端请求 `session.create` 传入的 `cwd` 必须经 `filepath.EvalSymlinks` 规范化并确认位于白名单根目录下，严禁路径穿越（`..`）。
- **强制环境变量注入**：
  - `PLANNOTATOR_BROWSER=none`：阻止 Plannotator 在无人值守宿主机上弹出桌面浏览器，只安静启动本地服务。
  - `PLANNOTATOR_ORIGIN=pi`：确保 Plannotator 识别宿主来源为 Pi。
- **严格 `\n` JSONL 分帧（避坑要点）**：
  - Pi RPC 协议规范明确要求只认 ASCII `\n` 作为记录分隔符，不可使用可能将 `U+2028` / `U+2029` 误切为换行的通用行扫描器；同时单条 JSONL（例如大文件内容工具返回）可能超过默认 64KB 缓冲。
  - Go 端必须使用 `bufio.Reader.ReadBytes('\n')`（无 64KB 行长上限限制，仅设置安全上限如 16MB 防止 OOM）严格按 `\n` 读取并解析。
- **进程优雅回收**：会话关闭或 `pipid` 退出时，先发 `SIGINT` 等待优雅结束，超时（如 3s）再向进程组发送 `SIGKILL`，防止孤儿 `pi` / `bash` 子进程残留。

### 3.2 终端双模式桥接（`internal/pi/bridge_server.go` + `pi-extension`）
实现“在电脑终端开到一半的 Pi 会话，出门拿手机直接接管”：
- `pipid` 仅在 `127.0.0.1:<local_bridge_port>`（或 Unix Domain Socket，权限 `0600`）监听本地扩展连接，**不对外网和 Tailscale 网卡暴露该端口**。
- `pi-extension`（约 150 行 TypeScript）加载于用户的 Pi 扩展目录中：
  - 启动时尝试连接本地 Bridge，并读取 `pipid` 生成的本地短密钥完成握手；若 `pipid` 未启动，**静默降级**，零性能损耗、不打印报错干扰日常终端使用。
  - 监听 Pi 扩展生命周期钩子（`agent_start`、`message_update`、`tool_execution_start/end`、`turn_end` 等），转换为与 RPC 一致的标准化事件推送给 `pipid`。
  - 接收 `pipid` 转发来的手机指令（`prompt` / `steer` / `abort`），注入当前终端会话。
- 在 `Unified Session Store` 中，两种来源的会话统一抽象为 `Session` 接口，区别仅在于 `source: "rpc" | "terminal"` 字段，iOS 端无需区分底层通信细节。

### 3.3 Plannotator 监听与透明反向代理（`internal/plannotator/`）
这是 Pipi 的核心差异化能力，严格遵守 Plannotator 官方契约（不爬取、不破解私有页面结构）：
1. **生命周期监听（`watcher.go`）**：
   - 调用 `/Users/wyq/.local/bin/plannotator sessions --json`（支持配置路径）获取当前机器上全部活跃评审会话（返回字段含 `reviewId`、`mode`、`target`、`url` 等）。
   - 采用**自适应轮询频率**：有活跃 Pi 会话正在运行时每 `1s` 检查一次；全部空闲时降频至 `5s` 检查一次，几乎零 CPU 占用。
   - 当检测到新的 `reviewId`：
     1. 尝试按 `target` 路径归属匹配到对应的 Pi `sessionId`（匹配不到则归入主机级全局待审列表，绝不漏掉）；
     2. 在代理路由表注册映射 `reviewId -> http://127.0.0.1:<port>`；
     3. 通过 WS Hub 广播 `plannotator.opened`；
     4. 通过 APNs 引擎直推「Plan 待审批」提醒。
   - 当某 `reviewId` 从活跃列表消失：移除代理映射并广播 `plannotator.closed`，触发 iOS 端自动关闭审批页。
2. **透明反向代理（`proxy.go`）**：
   - 对外暴露统一路径前缀：`/proxy/plannotator/{reviewId}/*`。
   - 基于 Go 标准库 `httputil.ReverseProxy`：
     - 剥离前缀 `/proxy/plannotator/{reviewId}` 转发给目标 `127.0.0.1:<port>`；
     - `FlushInterval: -1` 确保 SSE 流（`/api/external-annotations/stream` 等）零延迟透传；
     - 同步支持 WebSocket Upgrade 转发（如 Plannotator 页面内部使用 WS）；
     - 重写 `Host` 与 `Origin` 为目标 loopback 地址，避免 Plannotator 自身的同源/Host 防护拒绝转发请求；
     - 仅允许转发至已登记在活跃列表中的 `127.0.0.1` 端口，**彻底杜绝 SSRF 漏洞**。

### 3.4 断线补帧与事件缓冲（`internal/hub/`）
手机在地铁、电梯、锁屏切后台时 WebSocket 必然频繁断开重连：
- 每个会话维护单调递增的整型事件序号 `seq` 和固定容量环形缓冲（例如最近 `1000` 条事件或 `2MB` 上限）。
- iOS 重连并发送 `session.attach(sessionId, lastSeq)` 后，Daemon 立即回放 `seq > lastSeq` 的增量事件；若离线太久超出缓冲窗口，返回 `snapshot_required: true`，由客户端拉取完整当前会话快照重新对齐。

### 3.5 Apple APNs 直推引擎（`internal/push/apns.go`）
- 宿主机直接持有苹果后台下载的 `AuthKey_XXXX.p8`（权限 `0600`），通过标准库 `crypto/ecdsa` + `crypto/x509` 签发 ES256 JWT（缓存 45 分钟自动刷新）。
- 使用 Go 标准库 `net/http`（自动启用 HTTP/2）直连苹果 APNs 网关：
  - 开发调试包（Xcode Debug）：`https://api.sandbox.push.apple.com/3/device/<token>`
  - TestFlight / Release 包：`https://api.push.apple.com/3/device/<token>`
  - 每个已注册设备记录自己的 `apnsEnv`（`sandbox` / `production`），支持同一台宿主机同时推送给 Debug 和 Release 环境的测试设备。
- 推送去重与节流：同一 `reviewId` 仅推送一次；短时间连续工具报错合并限频，避免通知轰炸。

---

## 4. 原生 iOS App (`Pipi`) 核心架构设计

### 4.1 分层与并发模型
- 最低目标版本建议 **iOS 17.0+**，使用 **Swift 6** 严格并发（`Sendable` + `actor`），核心通信与状态更新严格隔离。
- 零重型第三方依赖：网络层直接使用 Apple 原生 `URLSessionWebSocketTask` + `URLSession`，凭证存储直接用 `Security` 框架（Keychain），单元测试使用 `Swift Testing`。
- 预留 `RemoteTransport` 协议：
  - V1 实现 `DirectWSTransport`（直连 Tailscale 地址）；
  - 未来扩展公网 Relay 时只需新增 `RelayTransport`，业务层零改动。

### 4.2 高性能流式渲染策略
- 远程 LLM 流式吐字可能达到每秒 50~100 次 `text_delta`。若每次收到 delta 直接触发 SwiftUI 状态变更和 Markdown 重排，会造成主线程掉帧与发烫。
- 设计 **Delta Coalescer（33ms~50ms 合并节流器）**：后台 actor 累积文本增量，按固定节拍批量刷给 `@MainActor` 的渲染模型；历史已完成消息块缓存渲染结果，仅对末尾正在生成的消息块做增量更新。

### 4.3 `PlannotatorReviewView` 移动端适配机制
1. **鉴权 Cookie 注入**：
   - 打开 `WKWebView` 前，App 先用长期 `Bearer Token` 调用 `POST /api/v1/proxy-session` 换取一枚 **HttpOnly + SameSite=Strict、绑定单次/短有效期（如 30 分钟）的代理 Cookie**，写入该 `WKWebView` 独立的非持久化 `WKWebsiteDataStore.httpCookieStore`，解决页面内所有子资源（JS/CSS/XHR/SSE）的鉴权问题，同时不把主 Token 暴露给网页 JS。
2. **移动端极简样式注入（`WKUserScript`）**：
   - 在 `atDocumentEnd` 注入轻量 `mobile-inject.css`：
     - 强制 `viewport` 禁止误缩放与横向溢出；
     - 收起或折叠桌面端宽屏侧边栏、隐藏键盘快捷键提示；
     - 放大正文行距与可点击批注/审批按钮至 `>= 44pt` 触控标准；
     - 将宽屏双栏布局堆叠为竖屏单栏，确保在 iPhone 屏幕上可以轻松完成**阅读 Plan、轻点添加简单批注、点击 Approve / Send Feedback**。
3. **自动闭环返回**：
   - 审批页监听 HostClient 的 `plannotator.closed(reviewId)` 事件；一旦服务端确认审批已提交并关闭会话，触发成功触觉反馈并自动 pop/dismiss 返回对话流。

---

## 5. 安全模型与威胁边界

因为 Pi 拥有宿主机 Shell 执行能力，安全设计为最高优先级红线：

1. **网络层隔离（第一道防线）**：
   - `pipid` 默认仅绑定 `127.0.0.1` 与检测到/指定的 Tailscale 网卡 IP（`100.x.y.z`），启动时若配置尝试监听公网地址或 `0.0.0.0` 默认拒绝启动（除非显式传入危险确认开关）。
2. **设备认证与配对（第二道防线）**：
   - `pipid pair` 生成 256-bit 随机一次性配对码（5 分钟失效、用完即毁）。
   - 配对成功后签发设备专属 `Bearer Token`（宿主机仅存 SHA-256 哈希，明文仅存 iOS Keychain `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`），支持在宿主机随时吊销某台丢失手机的授权。
3. **操作权限收敛（第三道防线）**：
   - `session.create` 严格限制在 `allowed_roots` 白名单目录内。
   - 反向代理严格校验 `reviewId` 白名单，只转发给本机 Plannotator 活跃端口，禁止任意内网端口探测（防 SSRF）。
4. **敏感信息保护**：
   - APNs `.p8` 私钥与 `pipid` 配置文件强制校验文件权限为 `0600`（否则启动报安全警告/拒绝加载）。
   - 日志系统自动脱敏 `Authorization`、`Cookie`、`pairCode` 与 `deviceToken`。
