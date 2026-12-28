# Pipi 原子化任务拆解（Atomic Tasks）

> **使用规则**：任意 Agent 每次会话仅认领 **1 个原子 Task**，严格遵守改动范围与验收标准（DoD），通过 `make verify` 后更新 [PROGRESS.md](PROGRESS.md)。所有任务须遵循 [AGENTS.md](../AGENTS.md) 的 8 条工程不变量与 [PROTOCOL.md](../protocol/PROTOCOL.md)。

---

## M0：文档冻结、工具链升级与技术探针（已完成）

### M0-01: 同步需求优化文档与协议黄金向量
- **改动范围**: `README.md`, `AGENTS.md`, `docs/*`, `protocol/PROTOCOL.md`, `protocol/schemas/envelope.schema.json`, `protocol/test-vectors/`
- **验收标准 (DoD)**:
  - 全套文档对齐纯原生 `PlanReviewView`、持久化 `epoch`、移除锁屏盲审与 HTTP/SSE 隧道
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

### M1-06: Plannotator 监听、原生 JSON 适配器（含独立跨 Agent 审批）与脱敏推送触发
- **前置依赖**: `M1-04`, `M0-03`
- **改动范围**: `daemon/internal/plannotator/`, `daemon/internal/push/`, `daemon/internal/hub/`
- **核心契约**: `protocol/PROTOCOL.md` §3.3 D, §4, §6.2、`docs/architecture.md` §4.4、`docs/spike-findings.md`
- **验收标准 (DoD)**:
  - 自适应轮询 `plannotator sessions --json`（有活跃会话或活跃审批 `1s` / 空闲 `5s`），按 `pn-<pid>-<port>` 稳定派生缺失的 `reviewId` 并广播 `plannotator.opened/closed`
  - **支持独立（Standalone）跨 Agent 审批**：不强绑定 `pipid` 管理的 `sessionId`——若某本机 Plannotator 实例由终端原生 `pi`、Claude Code、OpenCode 等外部进程独立触发，允许 `sessionId == null`，同样纳入白名单、纳入 `session.snapshot.reviews`、触发防休眠并发送脱敏 APNs 推送
  - 在 `internal/plannotator/client.go` 隔离实现 `review.fetch`（`GET /api/plan` 并缓存 `mode`/`serverSession`/`planRevision`）、`review.approve`（`POST /api/approve`）与 `review.deny`（按 `mode` 自动路由至 `POST /api/deny` 或 `POST /api/feedback`，HTTP `409` 映射 `REVIEW_STALE`），严格校验活跃 `reviewId` 白名单与 `127.0.0.1`（附 SSRF 拦截单测）
  - 当触发 `plannotator.opened`（含独立审批）、客户端离线遇到 `session.ui_request`、或长任务结束/报错时调用 `POST /v1/push/notify`（带去重与限频）

### M1-07: VPS 部署 `pipi-relay` 与 M1 服务端端到端集成测试
- **前置依赖**: `M1-03`, `M1-05`, `M1-06`
- **改动范围**: `daemon/internal/hub/`, 集成测试与部署验收
- **核心契约**: `docs/setup-relay.md`、`docs/setup-apns.md`
- **验收标准 (DoD)**:
  - 交叉编译并部署 `pipi-relay` 至公网 VPS（Caddy 443 TLS + `.p8`），`/healthz` 返回正常
  - 编写完整 Go 端到端集成测试：模拟客户端经 `pipi-relay` 完成 E2EE 配对、发任务、回复 `extension_ui_request`、调用 `review.fetch` / `review.deny` / `review.approve`（同时覆盖关联会话审阅与 `sessionId=null` 独立审阅），核查中继零明文
  - `make verify` 全绿

### M1-08: Swift 6 Xcode 工程 + `Core/Crypto` + `RelayWSTransport` + 扫码配对
- **前置依赖**: `M1-02`, `M1-07`
- **改动范围**: `ios-app/`（`Package.swift`、`Pipi.xcodeproj/project.xcproj`、`Sources/PipiProtocol/`、`Sources/PipiCrypto/`、`Sources/PipiStorage/`、`Sources/PipiNetwork/`、`Pipi/DesignSystem/`、`Pipi/Features/Home/` 骨架、`Pipi/Features/Hosts/`、`Pipi/Features/Settings/` 基础项）
- **核心契约**: `docs/ios-design.md`、`protocol/PROTOCOL.md` §1–§3、`protocol/test-vectors/e2ee_v1.json`, `protocol_frames.json`
- **验收标准 (DoD)**:
  - 初始化 Local SPM（`ios-app/Package.swift`）与 Xcode 27 JSON 工程 `Pipi`（`com.wyq.pipi`, **iOS 26.0+**, `project.xcproj` + Synchronized Folder, Swift 6 严格并发开启，不引入 Tuist）及 `DesignSystem` 基础 Token / 原生 Liquid Glass 封装
  - `CryptoKit` E2EE 引擎 + Keychain 持久化 `epoch`（`AfterFirstUnlockThisDeviceOnly`），`Swift Testing` 100% 通过 `e2ee_v1.json` 与 `protocol_frames.json`
  - 实现 `RemoteTransport` / `RelayWSTransport`（心跳 20s / 指数退避重连 / `lastSeq` 补帧）、`Home` 首页首次空态与顶栏融合双入口骨架、独立 `Hosts` 主机管理页（含离线最后在线时间诊断与相机扫码配对）及独立 `Settings` 基础分组（外观/诊断/关于）

### M1-09: `Home` 会话/待审工作台与极简高性能流式对话页（含双向 UI 弹窗与草稿暂存）
- **前置依赖**: `M1-08`
- **改动范围**: `ios-app/Sources/PipiRuntime/`、`ios-app/Sources/PipiStorage/`（草稿）、`ios-app/Pipi/Features/Home/`、`ios-app/Pipi/Features/Chat/`，以及接入所需的 `ios-app/Package.swift`、`ios-app/Pipi.xcodeproj/project.xcproj`、`ios-app/Pipi/App/`、`ios-app/Pipi/Features/Settings/`（草稿管理）与相关 `ios-app/Tests/`。如补帧需要调整订阅或 `lastSeq` 的登记，仅在 `ios-app/Sources/PipiNetwork/` 调整相关接线。
- **核心契约**: `docs/ios-design.md`、`docs/prd.md` §2.1, §4、`docs/architecture.md` §5.2、`protocol/PROTOCOL.md` §3
- **验收标准 (DoD)**:
  - `Home` 工作台首页展示跨主机聚合的顶部待审快捷栏（含独立跨 Agent Plannotator 待审项）、按最近活跃倒排的会话列表（单机自动隐藏筛选与主机标签，多机浮现筛选芯片与离线诊断轻条）及白名单目录新建任务浮窗（多机联动切换主机）
  - 对话页保持极简高效：后台 `actor` 实现 33~50ms `DeltaCoalescer`、折叠工具卡片、向上浏览不抢滚动条、`prompt`/`steer`/`abort`
  - 实现阻塞型 `session.ui_request` 原生弹窗（`confirm`/`select`/`input`）与离线输入草稿本地持久化防丢失（同步接入 `Settings` 草稿管理）
  - 验证单机派活与多机切换、断线续接与事件去重、回复归属、草稿恢复与清空；通过 `make verify` 并在模拟器走查首页和对话页
- **交付边界**: 复用 v1 业务消息。`M1-09` 展示关联与独立待审项并支持处理阻塞交互；原生审阅详情、批注、审批和 APNs 路由归 `M1-10`。

### M1-10: 纯原生 `PlanReviewView` + APNs 锁屏推送 DeepLink 直达（M1 闭环达成）
- **前置依赖**: `M1-09`, `M1-06`
- **改动范围**: `ios-app/Sources/PipiMarkdown/`, `ios-app/Pipi/Features/PlanReview/`, `ios-app/Pipi/App/`
- **核心契约**: `docs/ios-design.md`、`docs/prd.md` §2.1, §4、`docs/architecture.md` §5.3, §5.4、`protocol/PROTOCOL.md` §4, §6
- **验收标准 (DoD)**:
  - 纯原生 SwiftUI `PlanReviewView`：Markdown 分块渲染（标题/段落/列表/可横滑代码块）、点击段落添加/编辑/删除 Comment 气泡、`:::question` 渲染为原生单/多选卡片、底部「退回修改（带批注）」(`review.deny`) 与「批准执行」(`review.approve`)、`REVIEW_STALE` 自动刷新、完成后触觉反馈自动返回；同时支持关联会话审阅与独立跨 Agent 审阅
  - 开通 Push Notifications，`UNUserNotificationCenter` 上报 `deviceToken` 与 `apnsEnv`，冷/热启动均正确路由 `pipi://review/...` 与 `pipi://session/...`
  - **5G 真机验收（开启日常代理 App）**：完成「手机派活审批」与「电脑终端触发独立 Plannotator 审批」两条闭环（锁屏 3 秒内收推送 → Face ID 直达原生审阅页 → 加段落 Comment 退回 → 二次审批通过），标记 M1 完成并开启 Dogfooding！

---

## M2：精简高价值增强 Beta（4 个原子任务）

### M2-01: 跨平台交叉编译、常驻保活模板（`launchd`/`systemd`）与设备吊销打磨
- **前置依赖**: `M1-07`
- **改动范围**: `Makefile`, `deploy/`（`launchd` / `systemd` 模板）, `daemon/`, `relay/`
- **验收标准 (DoD)**:
  - 产出 `darwin/arm64`、`linux/amd64`、`linux/arm64` 单文件构建
  - 提供开箱即用的 macOS `launchd` 与 Linux `systemd --user` 常驻配置模板，实测宿主机重启后 `pipid` 自动无感在线并恢复 E2EE 持久化 `epoch`

### M2-02: 终端双模式无缝接管（`PiBridgeProvider` + TS `pi-extension`）
- **前置依赖**: `M1-05`, `M1-09`
- **改动范围**: `daemon/internal/agent/pi_bridge.go`, `pi-extension/`, `ios-app/Pipi/Features/Home/`
- **核心契约**: `protocol/PROTOCOL.md` §5、`docs/architecture.md` §4.2
- **验收标准 (DoD)**:
  - `pipid` 仅监听 `127.0.0.1` + `0600` `bridge.secret` 按 `clientSessionKey` 幂等复用 `sessionId`
  - `pi-extension` 在 `pipid` 未启动时零报错零延迟；后启动或重启 `pipid` 5 秒内自动接管且无重复列表项；iOS 列表显示「终端同步」徽标；`make verify` 全绿

### M2-03: 轻量交互体验补齐（`Plan-Only` 安全模式 + `follow_up` 追问 + 当前会话向上分页）
- **前置依赖**: `M1-05`, `M1-09`
- **改动范围**: `daemon/internal/agent/pi_rpc.go`, `daemon/internal/hub/`, `ios-app/Pipi/Features/Home/`, `ios-app/Pipi/Features/Chat/`, `ios-app/Pipi/Features/Settings/`
- **核心契约**: `protocol/PROTOCOL.md` §3.2 (`mode`, `session.follow_up`, `session.get_events`)
- **验收标准 (DoD)**:
  - 新建任务支持勾选 `Plan-Only` 安全模式（外出派活防误改代码）
  - 会话运行态支持切换「立即插话 (`steer`)」与「排队追问 (`follow_up`)」（复用 `M1-05` 已有后端能力）
  - 基于 SQLite `session_events` 实现 `session.get_events(beforeSeq, limit)` 当前会话向上分页拉取历史消息

### M2-04: 轻量 Git 状态条与原生 Diff Review（第二护城河）
- **前置依赖**: `M1-06`, `M1-10`
- **改动范围**: `daemon/internal/plannotator/`, `daemon/internal/hub/`, `ios-app/Pipi/Features/Chat/`, `ios-app/Pipi/Features/PlanReview/`
- **核心契约**: `docs/prd.md` §2.2、`protocol/PROTOCOL.md` §3.2 (`session.open_diff_review`)
- **验收标准 (DoD)**:
  - 对话页展示当前工作区改动文件数与增删行摘要
  - 支持一键拉取并在手机端原生查看 Git Diff 变更列表与提交轻量行级评论，形成「审 Plan → 写代码 → 审 Diff」完整闭环

---

## M3: 一键分发与移动工作台体验升级

### M3-01: 统一 `pi-pipi` 扩展分发 + Compact Binary Pairing QR v2
- **前置依赖**: `M2-02`, `M2-04`
- **改动范围**: `protocol/`, `daemon/`, `ios-app/Sources/PipiProtocol/`, `ios-app/Pipi/Features/`, `pi-extension/`, `.github/workflows/release.yml`
- **核心契约**: `protocol/PROTOCOL.md` §2.1 & §6.4、`AGENTS.md` #1–#4 & #7
- **验收标准 (DoD)**:
  - Compact Binary Pairing Link v2（`pipi://p/<base64url>`）将终端二维码缩小至 ~51×26 单元（`qrcode.Low` + 1 模块高对比白边），Go 与 Swift 双端精确通过 `protocol_frames.json` 黄金向量且向后兼容 `pipi://pair?data=...` 与裸 JSON
  - 统一 npm 包 `pi-pipi`（零运行时依赖，`pi install npm:pi-pipi`）：自动下载并校验 SHA-256 的 `pipid` 二进制、提供 `/pipi`（`pair`/`status`/`devices`/`service`/`allow`/`start`/`stop`/`help`）与 Pi TUI QR Overlay，未配对时保持静默零噪音
  - `pipid` 内置 `service <install|uninstall|restart|status>`、`config <show|allow|set-relay>`、`pair --json-events`、`doctor --json`、`devices list --json`，默认中继 `https://relay.pipi.896745231.xyz`
  - `sandbox.go` 增加敏感目录黑名单（`~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.config/pipi`, `~/.kube`），在 `EvalSymlinks` 后强制拦截

### M3-02: 首页项目分组、Scratchpad 模式与远程目录浏览
- **前置依赖**: `M3-01`
- **改动范围**: `protocol/`, `daemon/internal/hub/`, `ios-app/Pipi/Features/Home/`
- **验收标准 (DoD)**:
  - 首页按项目目录分组展示会话（类似 Codex / Antigravity）
  - 支持无项目（Scratchpad）会话模式
  - `CreateSessionSheet` 支持浏览宿主机 `allowed_roots` 内子目录并创建会话

---

## 已裁剪 / 暂缓需求记录（2026-12-22 战略收敛）

为避免与官方 Pi Roam / 桌面 IDE 功能同质化，以下原任务已从主线移除（协议层保留必要前向兼容字段）：
- **按需预留**：原 `M3-03` 截图/图片附件加密上传（`attachments`），未来有高频需求再启用。
- **明确裁剪**：原 `M2-02` Pi JSONL 历史会话树索引、原 `M2-03` Git Worktree 并发管理、原 `M2-04` 自研 `SFSpeechRecognizer` 语音听写、原 `M2-05` 对话顶栏重型控制胶囊、原 `M3-02` 局域网 mDNS/Tailscale 多通道切换、原 `M3-04` iOS Live Activities 灵动岛 Widget。

## iOS 界面精简（M3-02 后，依次实施）

以下任务已实现。每项包含对应测试与进度记录，并运行 `make verify`。详见 [iOS 设计规范](ios-design.md) 和 [验收记录](PROGRESS.md)。

- [x] UI-01：docs/ios-design.md 与 Pipi/DesignSystem。动态黑白主操作、主题蓝发送、独立触控区。
- [x] UI-02：Features/Home。唯一悬浮加号，保留项目分组、主机选择及随手聊。
- [x] UI-03：Features/Chat/MessageListView.swift。隐藏重复标签和时间，工具摘要可展开。
- [x] UI-04：Features/Chat、SettingsView、PipiRuntime。轻点排队、长按松手插话、滑出取消，运行中有输入时并列停止和发送，停止需确认，旧偏好仅用于代码审阅。
- [x] UI-05：Features/Chat 与 Features/PlanReview。收敛审阅和 Git 强调色，保留决策文字。
- [x] UI-06：Features/Hosts、Settings、AppStore+Push、ProtocolConstants 中文恢复提示和其他页面文案。日常界面隐藏技术参数，保留诊断、身份验证及解绑后果。
