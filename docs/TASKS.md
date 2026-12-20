# Pipi 原子化任务拆解（Atomic Tasks）

> **使用规则**：任意 Agent 每次会话仅认领 **1 个原子 Task**，严格遵守改动范围与验收标准（DoD），通过 `make verify` 后更新 [PROGRESS.md](PROGRESS.md)。所有任务须遵循 [AGENTS.md](../AGENTS.md) 的 8 条工程不变量与 [PROTOCOL.md](../protocol/PROTOCOL.md)。

---

## Phase 1：Go 零知识中继（`relay/`）与宿主机 Daemon MVP（`daemon/`）

### P1-01: 初始化 Go 1.27 工程骨架与共享协议模型
- **前置依赖**: Phase 0 冻结（本机 Go 升级至 1.27+ 或启用 `GOTOOLCHAIN=auto`）
- **改动范围**: `relay/go.mod`, `relay/cmd/pipi-relay/`, `daemon/go.mod`, `daemon/cmd/pipid/`, `daemon/internal/protocol/`（或共享 Go package）
- **核心契约**: `protocol/PROTOCOL.md` §1, §3, §7、`protocol/test-vectors/protocol_frames.json`
- **验收标准 (DoD)**:
  - `relay/` 与 `daemon/` 均以 `go 1.27` 初始化且 `CGO_ENABLED=0 go build ./...` 通过
  - 协议结构体单测加载 `protocol/test-vectors/protocol_frames.json` 完成编解码 round-trip 100% 通过
  - `make verify` 全绿

### P1-02: E2EE 密码学引擎与跨语言黄金向量验证
- **前置依赖**: `P1-01`
- **改动范围**: `daemon/internal/crypto/`
- **核心契约**: `protocol/PROTOCOL.md` §2、`protocol/test-vectors/e2ee_v1.json`
- **验收标准 (DoD)**:
  - 使用 Go 1.27 标准库（`crypto/ecdh`, `crypto/hkdf`, `crypto/aes`, `crypto/cipher`, `crypto/hmac`）实现 X25519 + HKDF-SHA256 + AES-256-GCM、单调 Nonce/AAD 校验与重放拦截
  - 单测加载 `protocol/test-vectors/e2ee_v1.json` 全部正向与负向用例（含篡改 AAD、错方向密钥、Nonce 重放）100% 通过
  - `go test -race ./...` 全绿

### P1-03: `pipi-relay` 配对撮合与零知识 WSS 盲路由
- **前置依赖**: `P1-01`
- **改动范围**: `relay/internal/pair/`, `relay/internal/hub/`, `relay/internal/store/`, `relay/cmd/pipi-relay/`
- **核心契约**: `protocol/PROTOCOL.md` §2.2, §2.3、`docs/setup-relay.md`
- **验收标准 (DoD)**:
  - 实现 `/healthz`、`/v1/pair/*`（5 分钟 TTL、3 次失败销毁）、`/v1/ws`（仅校验外层 Token 哈希并盲转 `kind:"e2ee"` 帧）与 `/v1/relay/rpc`（单包 8s 超时短连接）
  - 单测覆盖配对过期/超次销毁、离线返回 `HOST_OFFLINE`、单包 RPC 往返与并发安全（`-race`）
  - 严格验证中继日志不打印任何密文以外的敏感 Token，且不解析内层业务明文

### P1-04: `pipid` 配置管理、SQLite 持久化与设备配对 CLI（`pair` / `devices` / `doctor`）
- **前置依赖**: `P1-02`, `P1-03`
- **改动范围**: `daemon/internal/config/`, `daemon/internal/store/`, `daemon/internal/transport/`, `daemon/cmd/pipid/`
- **核心契约**: `protocol/PROTOCOL.md` §2.1, §2.2、`docs/architecture.md` §4.1, §4.3
- **验收标准 (DoD)**:
  - 引入纯 Go SQLite（`modernc.org/sqlite`，`CGO_ENABLED=0`）持久化 `paired_devices`、`sessions`、`session_events`、`push_dedup`、`audit_logs`
  - 实现 `pipid pair`（打印含 `hostPubKey` 的配对二维码并完成 E2EE 握手）、`pipid devices list/revoke`、`pipid doctor` 全链路自检
  - 校验配置文件/密钥权限 `0600`，日志自动脱敏 Token 与 pairCode，`go test -race ./...` 全绿

### P1-05: `agent.Provider` 抽象与 `PiRPCProvider` 核心实现
- **前置依赖**: `P1-04`
- **改动范围**: `daemon/internal/agent/`
- **核心契约**: `docs/architecture.md` §4.2、`protocol/PROTOCOL.md` §3.2, §3.3、`protocol/test-vectors/jsonl_framing.json`
- **验收标准 (DoD)**:
  - 定义 `agent.Provider` / `SessionHandle` 接口，实现 `PiRPCProvider` 驱动 `pi --mode rpc`
  - 使用 `bufio.Reader.ReadBytes('\n')`（16MB 上限）并通过 `protocol/test-vectors/jsonl_framing.json` 边界单测（含 `U+2028`/`U+2029` 与 >128KB 单行）
  - 实现 `allowed_roots` + `filepath.EvalSymlinks` 白名单防穿越、可选 `plan_only` 模式、`PLANNOTATOR_BROWSER=none` / `PLANNOTATOR_ORIGIN=pi` 注入、`prompt`/`steer`/`follow_up`/`abort`、`extension_ui_request/response`、`set_model`/`set_thinking_level`/`compact`、进程组 `SIGINT -> SIGKILL` 回收

### P1-06: Pi 原生 JSONL 历史会话树索引、分页快照与 Git Worktree 并发隔离
- **前置依赖**: `P1-05`
- **改动范围**: `daemon/internal/store/pi_history.go`, `daemon/internal/agent/worktree.go`, `daemon/internal/hub/`
- **核心契约**: `protocol/PROTOCOL.md` §3.2 (`session.history`, `session.get_events`, `worktree`)、`docs/architecture.md` §4.2, §4.3
- **验收标准 (DoD)**:
  - 正确按 `parentId` 树拓扑解析 `~/.pi/agent/sessions/*.jsonl` 活跃分支，支持 `session.history` 与 `resumeSessionPath` 续跑
  - 实现 `session.attach(lastSeq)` 增量回放与 `session.get_events(beforeSeq, limit)` 分页查询
  - 实现同目录并发检测（返回 `CWD_CONCURRENT_ACTIVE`）与可选 `git worktree add` 隔离及清理单测

### P1-07: Plannotator 监听、E2EE HTTP/SSE 本地隧道转发与 Diff Review
- **前置依赖**: `P1-04`
- **改动范围**: `daemon/internal/plannotator/`
- **核心契约**: `protocol/PROTOCOL.md` §3.3 D, §4、`docs/architecture.md` §4.4
- **验收标准 (DoD)**:
  - 实现自适应轮询 `plannotator sessions --json`（活跃 1s / 空闲 5s）与 `plannotator.opened/closed` 广播
  - 实现 `tunnel.http_req/res/sse_chunk/cancel` 本地转发，严格校验活跃 `reviewId` 白名单与 `127.0.0.1`（附 SSRF 拦截单测）
  - 实现 `review.approve`（转发本地 `/api/approve`）与 `session.open_diff_review`（无头触发 `plannotator review`）

### P1-08: 按需防休眠控制器与 Phase 1 端到端集成验收
- **前置依赖**: `P1-05`, `P1-06`, `P1-07`
- **改动范围**: `daemon/internal/power/`, `daemon/internal/hub/`, 集成测试
- **核心契约**: `docs/architecture.md` §4.5、`docs/roadmap.md` Phase 1
- **验收标准 (DoD)**:
  - macOS 构建标签实现按需 `caffeinate -i -w` 防休眠（有活跃/待审会话自动持有，空闲超时释放），Linux 提供 no-op 实现
  - 编写完整 Go 端到端集成测试：模拟客户端经本地启动的 `pipi-relay` 完成 E2EE 配对、收发指令、UI 确认、Plannotator SSE 隧道审批全流程
  - `make verify` 全绿，更新 `docs/PROGRESS.md` 标记 Phase 1 完成

---

## Phase 2：原生 iOS App MVP（`ios-app/`）

### P2-01: 创建 Swift 6 Xcode 工程与 `Core/Protocol` + `Core/Crypto`
- **前置依赖**: `P1-02`
- **改动范围**: `ios-app/`（工程文件、`Core/Protocol/`, `Core/Crypto/`, `Core/Security/`）
- **核心契约**: `protocol/PROTOCOL.md` §1–§4、`protocol/test-vectors/e2ee_v1.json`, `protocol_frames.json`
- **验收标准 (DoD)**:
  - Xcode 工程 `Pipi`（`com.wyq.pipi`, iOS 17.0+, Swift 6 严格并发开启）
  - `CryptoKit` E2EE 引擎与 Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）封装
  - `Swift Testing` 单测直接加载 `protocol/test-vectors/e2ee_v1.json` 与 `protocol_frames.json` 100% 通过

### P2-02: `RemoteTransport` 抽象与 `RelayWSTransport` 断线重连/补帧状态机
- **前置依赖**: `P2-01`
- **改动范围**: `ios-app/Pipi/Core/Network/`
- **核心契约**: `docs/architecture.md` §5.1、`protocol/PROTOCOL.md` §2.3, §3.1
- **验收标准 (DoD)**:
  - 实现 `RemoteTransport` 协议与 `RelayWSTransport`（心跳 20s / 超时 60s / 指数退避重连 / `lastSeq` 补帧 / `SNAPSHOT_REQUIRED` 分页拉取）
  - 编写断线补帧与重放拦截状态机 `Swift Testing` 单测全绿

### P2-03: 主机列表与零配置二维码 E2EE 配对页（`Features/Hosts`）
- **前置依赖**: `P2-02`
- **改动范围**: `ios-app/Pipi/Features/Hosts/`
- **核心契约**: `docs/prd.md` §3 Flow A, §4、`protocol/PROTOCOL.md` §2.1, §2.2
- **验收标准 (DoD)**:
  - 实现主机列表、在线状态与通道徽标、解绑/重命名、相机扫码完成 X25519 配对与 Keychain 落盘
  - 支持 `pipi://pair?data=...` DeepLink 入口解析单测

### P2-04: 会话列表、历史 JSONL 续跑与新建任务流（`Features/Sessions`）
- **前置依赖**: `P2-03`
- **改动范围**: `ios-app/Pipi/Features/Sessions/`
- **核心契约**: `docs/prd.md` §2.1, §4
- **验收标准 (DoD)**:
  - 顶部待审批/待确认快捷栏、活跃会话区、可折叠历史 Pi 会话续跑区
  - 新建任务浮窗仅展示宿主机白名单目录，支持勾选「Plan-Only」，遇到 `CWD_CONCURRENT_ACTIVE` 弹窗一键启用「独立 Git Worktree」

### P2-05: 高性能流式对话页（33ms 合帧 + Steer/Follow-up + 端侧语音 + 双向 UI 弹窗）
- **前置依赖**: `P2-04`
- **改动范围**: `ios-app/Pipi/Features/Chat/`
- **核心契约**: `docs/prd.md` §2.1, §4、`docs/architecture.md` §5.2
- **验收标准 (DoD)**:
  - 后台 `actor` 实现 33~50ms `DeltaCoalescer`，向上浏览历史不抢滚动条，支持上拉分页加载 `session.get_events`
  - 底部输入栏支持 `prompt` / `steer` / `follow_up` 切换 + Apple 原生端侧 `SFSpeechRecognizer` 语音听写
  - 实现 `session.ui_request` 原生弹窗（`confirm` / `select` / `input`）回传 `session.ui_response`

### P2-06: 对话顶栏上下文控制（Context 用量条 + 模型/Thinking 胶囊 + 一键 Diff Review）
- **前置依赖**: `P2-05`
- **改动范围**: `ios-app/Pipi/Features/Chat/`
- **核心契约**: `docs/prd.md` §2.1, §4、`protocol/PROTOCOL.md` §3.2
- **验收标准 (DoD)**:
  - 顶栏展示 Context 占用条、模型/Thinking 档位快捷切换、`/compact` 按钮与一键触发 `session.open_diff_review`

### P2-07: `PlannotatorReviewView`（`WKURLSchemeHandler` E2EE 隧道 + 移动端 CSS 注入）
- **前置依赖**: `P2-05`
- **改动范围**: `ios-app/Pipi/Features/Plannotator/`
- **核心契约**: `docs/architecture.md` §5.3、`protocol/PROTOCOL.md` §4
- **验收标准 (DoD)**:
  - 注册 `pipi-review` Scheme，实现 `PipiReviewSchemeHandler` 将 HTTP/SSE 请求经 E2EE 隧道发往 `pipid` 并流式回喂 WebKit（页面关闭发 `tunnel.cancel`）
  - 注入 `mobile-inject.css`（竖屏单栏、触控目标 `>= 44pt`），监听 `plannotator.closed` 触觉反馈自动返回
  - 真机 5G（保持日常代理 App 开启）完成 Phase 2 全闭环验收

---

## Phase 3：集中 APNs 锁屏推送与一键快捷审批

### P3-01: `pipi-relay` 集中 `.p8` APNs 网关（HTTP/2 + ES256 + 脱敏校验）
- **前置依赖**: `P1-03`
- **改动范围**: `relay/internal/push/`
- **核心契约**: `protocol/PROTOCOL.md` §6、`docs/setup-apns.md`
- **验收标准 (DoD)**:
  - 加载 `0600` 权限 `.p8` 签发并缓存 45 分钟 ES256 JWT，按设备 `apnsEnv` 自动路由 Sandbox/Production APNs，HTTP `410` 自动清理失效 Token
  - 强制白名单校验脱敏字段，拒绝非白名单长文本；实现去重与限频单测

### P3-02: `pipid` 脱敏推送触发接入（Plan / UI 阻塞 / 完成 / 报错）
- **前置依赖**: `P1-08`, `P3-01`
- **改动范围**: `daemon/internal/push/`, `daemon/internal/hub/`, `daemon/internal/plannotator/`
- **核心契约**: `protocol/PROTOCOL.md` §6.2
- **验收标准 (DoD)**:
  - 当触发 `plannotator.opened`、客户端离线遇到 `session.ui_request`、或长任务结束/报错时调用 `POST /v1/push/notify`（带去重与限频）

### P3-03: iOS 推送注册、锁屏交互式快捷 Approve 与 DeepLink 路由
- **前置依赖**: `P2-07`, `P3-01`
- **改动范围**: `ios-app/Pipi/Core/Push/`, `ios-app/Pipi/App/`
- **核心契约**: `protocol/PROTOCOL.md` §6.3, §6.4、`docs/setup-apns.md`
- **验收标准 (DoD)**:
  - 注册 `PIPI_PLAN_REVIEW` / `PIPI_UI_CONFIRM` 通知类别；锁屏长按点「直接批准」后台唤醒读 Keychain E2EE 密钥经 `POST /v1/relay/rpc` 1~2s 放行
  - 冷启动与热后台均正确路由 `pipi://review/...` 与 `pipi://session/...`

---

## Phase 4：终端双模式无缝接管（`pi-extension/`）

### P4-01: `pipid` 本地 `PiBridgeProvider`（127.0.0.1 + 幂等注册）
- **前置依赖**: `P1-05`
- **改动范围**: `daemon/internal/agent/pi_bridge.go`
- **核心契约**: `protocol/PROTOCOL.md` §5、`docs/architecture.md` §4.2
- **验收标准 (DoD)**:
  - 仅绑定 `127.0.0.1` + `0600` `bridge.secret` 鉴权；按 `clientSessionKey` 幂等复用 `sessionId`

### P4-02: TypeScript `pi-extension` 静默降级与指数退避重连
- **前置依赖**: `P4-01`
- **改动范围**: `pi-extension/`
- **核心契约**: `protocol/PROTOCOL.md` §5、`docs/roadmap.md` Phase 4
- **验收标准 (DoD)**:
  - `pipid` 未启动时终端跑 `pi` 零报错零延迟；后启动或重启 `pipid` 5 秒内自动重连且不产生重复会话
  - `make verify-ts` 通过且实测终端与手机端双向同步

---

## Phase 5 / V1.1：跨平台发布与高阶体验扩展

### P5-01: 跨平台交叉编译、保活模板（`launchd`/`systemd`）与设备吊销打磨
- **前置依赖**: `P3-03`, `P4-02`
- **改动范围**: `Makefile`, `deploy/`（`launchd` / `systemd` 模板）, `daemon/`, `relay/`
- **验收标准 (DoD)**: 产出 `darwin/arm64`、`linux/amd64`、`linux/arm64` 单文件构建，实测 Mac + Linux 双机纳管

### P5-02: 局域网 Bonjour/mDNS（`_pipi._tcp`）直连快路径与可选 Tailscale 切换
- **前置依赖**: `P2-02`, `P1-04`
- **改动范围**: `daemon/internal/transport/mdns.go`, `ios-app/Pipi/Core/Network/DirectTransport.swift`
- **验收标准 (DoD)**: 同 Wi-Fi 下自动发现并直连（仍走 E2EE），离开 Wi-Fi 无缝切回 `pipi-relay`

### P5-03: 截图/图片附件加密上传（`attachments`）
- **前置依赖**: `P2-05`, `P1-05`
- **改动范围**: `daemon/internal/attachments/`, `ios-app/Pipi/Features/Chat/`
- **验收标准 (DoD)**: iOS 选相册/截图加密传输至宿主机缓存目录并作为 Pi 图片上下文发送，含体积上限与定时清理

### P5-04: iOS Live Activities（灵动岛实时进度 Widget Extension）
- **前置依赖**: `P3-03`
- **改动范围**: `ios-app/PipiWidgets/`, `relay/internal/push/liveactivity.go`, `daemon/internal/push/`
- **验收标准 (DoD)**: 锁屏与灵动岛实时展示当前执行工具与耗时，待审批态高亮提醒
