# Pipi 原子化任务拆解（Atomic Tasks）

> **使用规则**：任意 Agent 每次会话仅认领 **1 个原子 Task**，严格遵守改动范围与验收标准（DoD），通过 `make verify` 后更新 [PROGRESS.md](PROGRESS.md)。所有任务须遵循 [AGENTS.md](../AGENTS.md) 的 8 条工程不变量与 [PROTOCOL.md](../protocol/PROTOCOL.md)。

---

## M0：文档冻结、工具链升级与技术探针（0.5 天）

### M0-01: 同步需求优化文档与协议黄金向量
- **改动范围**: `README.md`, `AGENTS.md`, `docs/*`, `protocol/PROTOCOL.md`, `protocol/schemas/envelope.schema.json`, `protocol/test-vectors/`
- **验收标准 (DoD)**:
  - 全套文档对齐纯原生 `PlanReviewView`、持久化 `epoch`、移除锁屏盲审与 HTTP/SSE 隧道、M0–M3 垂直切片路线
  - `make verify` 100% 全绿

### M0-02: 升级本机 Go 1.27+ 与 VPS/APNs 前置核对
- **前置依赖**: `M0-01`
- **改动范围**: 本机开发环境（无代码改动，结果记录于 `docs/PROGRESS.md`）
- **验收标准 (DoD)**:
  - 本机 `go version` 输出 `>= go1.27`
  - 确认公网 VPS 443 TLS 域名与 Apple `.p8` 准备就绪

### M0-03: Pi RPC 与 Plannotator 0.29.24 实测探针（Spike）
- **前置依赖**: `M0-01`
- **改动范围**: `docs/spike-findings.md`（新建）及必要时微调 `protocol/PROTOCOL.md`
- **验收标准 (DoD)**:
  - 实测 `/Users/wyq/.local/bin/pi --mode rpc` 真实事件 JSONL（含 `text_delta`、工具调用、`extension_ui_request`）并记录样例
  - 实测 `/Users/wyq/.local/bin/plannotator annotate --gate --json`（`PLANNOTATOR_BROWSER=none`）的 `GET /api/plan`、`POST /api/approve`、`POST /api/deny` 确切请求/响应结构并归档

---

## M1：极速垂直闭环 Alpha（10 个原子任务 → 5G 真机可用）

### M1-01: 初始化 Go 1.27 工程骨架与共享协议模型
- **前置依赖**: `M0-02`, `M0-03`
- **改动范围**: `relay/go.mod`, `relay/cmd/pipi-relay/`, `daemon/go.mod`, `daemon/cmd/pipid/`, `daemon/internal/protocol/`
- **核心契约**: `protocol/PROTOCOL.md` §1, §3, §4, §7、`protocol/test-vectors/protocol_frames.json`
- **验收标准 (DoD)**:
  - `relay/` 与 `daemon/` 均以 `go 1.27` 初始化且 `CGO_ENABLED=0 go build ./...` 通过
  - 协议结构体单测加载 `protocol/test-vectors/protocol_frames.json` 完成编解码 round-trip 100% 通过
  - `make verify` 全绿

### M1-02: E2EE 密码学引擎与持久化 `epoch` 防重放
- **前置依赖**: `M1-01`
- **改动范围**: `daemon/internal/crypto/`
- **核心契约**: `protocol/PROTOCOL.md` §2、`protocol/test-vectors/e2ee_v1.json`
- **验收标准 (DoD)**:
  - 使用 Go 1.27 标准库（`crypto/ecdh`, `crypto/hkdf`, `crypto/aes`, `crypto/cipher`, `crypto/hmac`）实现 X25519 + HKDF-SHA256 + AES-256-GCM、AAD 绑定与 `(epoch, counter)` 严格字典序防重放
  - 单测加载 `protocol/test-vectors/e2ee_v1.json` 全部正向与负向用例（含篡改 AAD、错方向密钥、重复 counter、重启降级 epoch）100% 通过
  - `go test -race ./...` 全绿

### M1-03: `pipi-relay` 配对撮合 + WSS 盲路由 + 集中 `.p8` APNs 网关
- **前置依赖**: `M1-01`
- **改动范围**: `relay/internal/pair/`, `relay/internal/hub/`, `relay/internal/store/`, `relay/internal/push/`, `relay/cmd/pipi-relay/`
- **核心契约**: `protocol/PROTOCOL.md` §2.2, §2.3, §6、`docs/setup-relay.md`、`docs/setup-apns.md`
- **验收标准 (DoD)**:
  - 实现 `/healthz`、`/v1/pair/*`（5 分钟 TTL、3 次失败销毁）、`/v1/ws` 盲转（目标离线返回 `HOST_OFFLINE` + `lastSeenAt`）
  - 实现 `/v1/push/register` 与 `/v1/push/notify`：加载 `0600` `.p8` 缓存 45 分钟 ES256 JWT，按 `apnsEnv` 路由 Sandbox/Production APNs，HTTP `410` 自动清理失效 Token，强制脱敏白名单校验（拒绝非白名单正文）与去重限频
  - 严格验证中继日志不打印敏感 Token 与明文，`-race` 单测全绿

### M1-04: `pipid` 配置管理、SQLite 持久化与设备配对 CLI（`pair` / `devices` / `doctor`）
- **前置依赖**: `M1-02`, `M1-03`
- **改动范围**: `daemon/internal/config/`, `daemon/internal/store/`, `daemon/internal/transport/`, `daemon/cmd/pipid/`
- **核心契约**: `protocol/PROTOCOL.md` §2.1, §2.2, §2.3、`docs/architecture.md` §4.1, §4.3
- **验收标准 (DoD)**:
  - 引入纯 Go SQLite（`modernc.org/sqlite`，`CGO_ENABLED=0`）持久化 `paired_devices`（含持久化 `send_epoch`/`recv_epoch`）、`sessions`、`session_events`、`push_dedup`、`audit_logs`
  - 实现 `pipid pair`（打印含 `hostPubKey` 的配对二维码并完成 E2EE 握手）、`pipid devices list/revoke`、`pipid doctor` 全链路自检
  - 校验配置文件/密钥权限 `0600`，日志自动脱敏 Token 与 pairCode，`go test -race ./...` 全绿

### M1-05: `agent.Provider` 抽象 + `PiRPCProvider` 基础版 + 按需防休眠
- **前置依赖**: `M1-04`
- **改动范围**: `daemon/internal/agent/`, `daemon/internal/power/`
- **核心契约**: `docs/architecture.md` §4.2, §4.5、`protocol/PROTOCOL.md` §3.2, §3.3、`protocol/test-vectors/jsonl_framing.json`
- **验收标准 (DoD)**:
  - 定义 `agent.Provider` / `SessionHandle` 接口，实现 `PiRPCProvider` 基础版驱动 `pi --mode rpc`
  - 使用 `bufio.Reader.ReadBytes('\n')`（16MB 上限）并通过 `protocol/test-vectors/jsonl_framing.json` 边界单测（含 `U+2028`/`U+2029` 与 >128KB 单行）
  - 实现 `allowed_roots` + `filepath.EvalSymlinks` 白名单防穿越、`PLANNOTATOR_BROWSER=none` / `PLANNOTATOR_ORIGIN=pi` 注入、`prompt`/`steer`/`abort`、`extension_ui_request/response`、进程组 `SIGINT -> SIGKILL` 回收
  - 实现 macOS 按需 `caffeinate -i -w` 防休眠控制器（Linux 提供 no-op 实现）

### M1-06: Plannotator 监听、原生 JSON 适配器与脱敏推送触发
- **前置依赖**: `M1-04`, `M0-03`
- **改动范围**: `daemon/internal/plannotator/`, `daemon/internal/push/`, `daemon/internal/hub/`
- **核心契约**: `protocol/PROTOCOL.md` §3.3 D, §4, §6.2、`docs/architecture.md` §4.4、`docs/spike-findings.md`
- **验收标准 (DoD)**:
  - 自适应轮询 `plannotator sessions --json`（活跃 1s / 空闲 5s）并广播 `plannotator.opened/closed`
  - 在 `internal/plannotator/client.go` 隔离实现 `review.fetch`（`GET /api/plan`）、`review.approve`（`POST /api/approve`）与 `review.deny`（格式化 `comments[]`/`answers[]`/`summary` → `POST /api/deny`），严格校验活跃 `reviewId` 白名单与 `127.0.0.1`（附 SSRF 拦截单测）
  - 当触发 `plannotator.opened`、客户端离线遇到 `session.ui_request`、或长任务结束/报错时调用 `POST /v1/push/notify`（带去重与限频）

### M1-07: VPS 部署 `pipi-relay` 与 M1 服务端端到端集成测试
- **前置依赖**: `M1-03`, `M1-05`, `M1-06`
- **改动范围**: `daemon/internal/hub/`, 集成测试与部署验收
- **核心契约**: `docs/setup-relay.md`、`docs/setup-apns.md`
- **验收标准 (DoD)**:
  - 交叉编译并部署 `pipi-relay` 至公网 VPS（Caddy 443 TLS + `.p8`），`/healthz` 返回正常
  - 编写完整 Go 端到端集成测试：模拟客户端经 `pipi-relay` 完成 E2EE 配对、发任务、回复 `extension_ui_request`、调用 `review.fetch` / `review.deny` / `review.approve` 全闭环，核查中继零明文
  - `make verify` 全绿

### M1-08: Swift 6 Xcode 工程 + `Core/Crypto` + `RelayWSTransport` + 扫码配对
- **前置依赖**: `M1-02`, `M1-07`
- **改动范围**: `ios-app/`（工程文件、`Core/Protocol/`, `Core/Crypto/`, `Core/Security/`, `Core/Network/`, `Features/Hosts/`）
- **核心契约**: `protocol/PROTOCOL.md` §1–§3、`protocol/test-vectors/e2ee_v1.json`, `protocol_frames.json`
- **验收标准 (DoD)**:
  - Xcode 工程 `Pipi`（`com.wyq.pipi`, iOS 17.0+, Swift 6 严格并发开启）
  - `CryptoKit` E2EE 引擎 + Keychain 持久化 `epoch`（`AfterFirstUnlockThisDeviceOnly`），`Swift Testing` 100% 通过 `e2ee_v1.json` 与 `protocol_frames.json`
  - 实现 `RemoteTransport` / `RelayWSTransport`（心跳 20s / 指数退避重连 / `lastSeq` 补帧）、主机列表（含离线最后在线时间诊断）与相机扫码配对

### M1-09: 会话列表与高性能流式对话页（含双向 UI 弹窗与草稿暂存）
- **前置依赖**: `M1-08`
- **改动范围**: `ios-app/Pipi/Features/Sessions/`, `ios-app/Pipi/Features/Chat/`, `ios-app/Pipi/Core/Storage/`
- **核心契约**: `docs/prd.md` §2.1, §4、`docs/architecture.md` §5.2
- **验收标准 (DoD)**:
  - 会话列表展示待审快捷栏、活跃托管会话及白名单目录新建任务浮窗
  - 后台 `actor` 实现 33~50ms `DeltaCoalescer`、折叠工具卡片、向上浏览不抢滚动条、`prompt`/`steer`/`abort`
  - 实现 `session.ui_request` 原生弹窗（`confirm`/`select`/`input`）与离线输入草稿本地持久化防丢失

### M1-10: 纯原生 `PlanReviewView` + APNs 锁屏推送 DeepLink 直达（M1 闭环达成）
- **前置依赖**: `M1-09`, `M1-06`
- **改动范围**: `ios-app/Pipi/Features/PlanReview/`, `ios-app/Pipi/Core/Push/`, `ios-app/Pipi/App/`
- **核心契约**: `docs/prd.md` §2.1, §4、`docs/architecture.md` §5.3, §5.4、`protocol/PROTOCOL.md` §4, §6
- **验收标准 (DoD)**:
  - 纯原生 SwiftUI `PlanReviewView`：Markdown 分块渲染（标题/段落/列表/可横滑代码块）、点击段落添加/编辑/删除 Comment 气泡、`:::question` 渲染为原生单/多选卡片、底部「退回修改（带批注）」(`review.deny`) 与「批准执行」(`review.approve`)，完成后触觉反馈自动返回
  - 开通 Push Notifications，`UNUserNotificationCenter` 上报 `deviceToken` 与 `apnsEnv`，冷/热启动均正确路由 `pipi://review/...` 与 `pipi://session/...`
  - **5G 真机验收（开启日常代理 App）**：锁屏 3 秒内收推送 → Face ID 直达原生审阅页 → 加段落 Comment 退回 → 二次审批通过，标记 M1 完成并开启 Dogfooding！

---

## M2：高频日常体验增强 Beta（6 个原子任务）

### M2-01: 终端双模式无缝接管（`PiBridgeProvider` + TS `pi-extension`）
- **前置依赖**: `M1-05`
- **改动范围**: `daemon/internal/agent/pi_bridge.go`, `pi-extension/`, `ios-app/Pipi/Features/Sessions/`
- **核心契约**: `protocol/PROTOCOL.md` §5、`docs/architecture.md` §4.2
- **验收标准 (DoD)**:
  - `pipid` 仅监听 `127.0.0.1` + `0600` `bridge.secret` 按 `clientSessionKey` 幂等复用 `sessionId`
  - `pi-extension` 在 `pipid` 未启动时零报错零延迟；后启动或重启 `pipid` 5 秒内自动接管且无重复列表项；iOS 列表显示「终端同步」徽标；`make verify` 全绿

### M2-02: Pi 原生 JSONL 历史会话树索引、一键续跑与分页快照
- **前置依赖**: `M1-05`, `M1-09`
- **改动范围**: `daemon/internal/store/pi_history.go`, `daemon/internal/hub/`, `ios-app/Pipi/Features/Sessions/`, `Features/Chat/`
- **核心契约**: `protocol/PROTOCOL.md` §3.2 (`session.history`, `session.get_events`)、`docs/architecture.md` §4.3
- **验收标准 (DoD)**:
  - 按 `parentId` 树拓扑解析 `~/.pi/agent/sessions/*.jsonl` 活跃分支，支持 iOS 端浏览并传入 `resumeSessionPath` 一键续跑
  - 实现 `session.get_events(beforeSeq, limit)` 向上分页拉取历史事件

### M2-03: Plan-Only 安全模式 + 同目录并发检测与 Git Worktree 隔离
- **前置依赖**: `M1-05`, `M1-09`
- **改动范围**: `daemon/internal/agent/worktree.go`, `daemon/internal/agent/pi_rpc.go`, `ios-app/Pipi/Features/Sessions/`
- **核心契约**: `protocol/PROTOCOL.md` §3.2 (`mode`, `worktree`)、`docs/architecture.md` §4.2
- **验收标准 (DoD)**:
  - 新建任务支持勾选 `Plan-Only` 安全模式
  - 同目录存在运行中会话时返回 `CWD_CONCURRENT_ACTIVE`，iOS 弹窗提供一键「在独立 Git Worktree 启动」并在关闭会话时支持清理 Worktree

### M2-04: Apple 端侧语音听写与 `follow_up` 排队追问
- **前置依赖**: `M1-09`
- **改动范围**: `daemon/internal/agent/pi_rpc.go`, `ios-app/Pipi/Features/Chat/`
- **核心契约**: `docs/prd.md` §2.2、`protocol/PROTOCOL.md` §3.2 (`session.follow_up`)
- **验收标准 (DoD)**:
  - iOS 输入栏集成 Apple 原生 `SFSpeechRecognizer`（`requiresOnDeviceRecognition`）按住口述流式上屏
  - 会话运行态支持切换「立即插话 (`steer`)」与「排队追问 (`follow_up`)」

### M2-05: 对话顶栏上下文控制（Context 用量条 + 模型/Thinking 胶囊 + `/compact`）
- **前置依赖**: `M1-09`
- **改动范围**: `daemon/internal/agent/pi_rpc.go`, `ios-app/Pipi/Features/Chat/`
- **核心契约**: `protocol/PROTOCOL.md` §3.2 (`set_model`, `set_thinking_level`, `compact`)
- **验收标准 (DoD)**:
  - 对话顶栏实时展示 Context 占用百分比进度条、模型/Thinking 档位快捷切换胶囊与一键 `/compact`

### M2-06: 轻量 Git 状态条与 Diff Review
- **前置依赖**: `M1-06`, `M1-10`
- **改动范围**: `daemon/internal/plannotator/`, `ios-app/Pipi/Features/Chat/`, `ios-app/Pipi/Features/PlanReview/`
- **核心契约**: `docs/prd.md` §2.2、`protocol/PROTOCOL.md` §3.2 (`session.open_diff_review`)
- **验收标准 (DoD)**:
  - 对话页展示当前工作区改动文件数与增删行摘要
  - 支持一键拉取并原生查看 Git Diff 变更列表与轻量行级评论

---

## M3：跨平台发布与 V1.1 扩展（4 个原子任务）

### M3-01: 跨平台交叉编译、保活模板（`launchd`/`systemd`）与设备吊销打磨
- **前置依赖**: `M2-01`
- **改动范围**: `Makefile`, `deploy/`（`launchd` / `systemd` 模板）, `daemon/`, `relay/`
- **验收标准 (DoD)**: 产出 `darwin/arm64`、`linux/amd64`、`linux/arm64` 单文件构建，实测 Mac + Linux 双机同时纳管与独立 APNs 推送

### M3-02: 局域网 Bonjour/mDNS（`_pipi._tcp`）直连快路径与可选 Tailscale 切换
- **前置依赖**: `M1-08`
- **改动范围**: `daemon/internal/transport/mdns.go`, `ios-app/Pipi/Core/Network/DirectTransport.swift`
- **验收标准 (DoD)**: 同 Wi-Fi 下自动发现并直连（仍走 E2EE），离开 Wi-Fi 无缝回落 `pipi-relay`

### M3-03: 截图/图片附件加密上传（`attachments`）
- **前置依赖**: `M1-09`, `M1-05`
- **改动范围**: `daemon/internal/attachments/`, `ios-app/Pipi/Features/Chat/`
- **验收标准 (DoD)**: iOS 选相册/截图加密传输至宿主机缓存目录并作为 Pi 图片上下文发送，含体积上限与定时清理

### M3-04: iOS Live Activities（灵动岛实时进度 Widget Extension）
- **前置依赖**: `M1-10`
- **改动范围**: `ios-app/PipiWidgets/`, `relay/internal/push/liveactivity.go`, `daemon/internal/push/`
- **验收标准 (DoD)**: 锁屏与灵动岛实时展示当前执行工具与耗时，待审批态高亮提醒
