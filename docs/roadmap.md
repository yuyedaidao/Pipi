# Pipi 分阶段实施路线图（Roadmap）

> 原则：**先跑通「零配置 E2EE 垂直闭环」，再按阶段叠加体验与扩展边界**。每个 Phase 都产出可独立验证的软件增量。

---

## Phase 0：文档冻结与环境就绪（当前阶段）

### 目标
完成「零配置 E2EE 中继 + 集中 APNs + Pi/Plannotator 深度联动」顶层设计冻结，准备好中继 VPS 与宿主机本地验证环境。

### 任务清单
- [x] 建立项目目录 `/Users/wyq/Work/Project/2026/Pipi`
- [x] 冻结核心设计文档：`README.md`、`docs/prd.md`、`docs/architecture.md`、`protocol/PROTOCOL.md`、`docs/roadmap.md`
- [x] 冻结部署与配置指南：`docs/setup-relay.md`、`docs/setup-apns.md`、`docs/setup-tailscale.md`（可选直连）
- [ ] **人工前置动作**：确认一台可用于部署 `pipi-relay` 的公网 VPS 与域名（443 TLS）
- [ ] **人工前置动作**：确认 `/Users/wyq/.local/bin/pi --mode rpc` 与 `/Users/wyq/.local/bin/plannotator sessions --json` 在本机响应正常

### 退出标准
- 文档评审无异议，确认启动 Phase 1 编码。

---

## Phase 1：Go 零知识中继（`relay/`）与跨平台 Daemon MVP（`daemon/`）

### 目标
在无 iOS App 的情况下，先让服务端底座完全跑通 **E2EE 中继盲路由 + 扫码配对 + `agent.Provider` (Pi RPC) + SQLite/JSONL 历史续跑 + Plannotator E2EE HTTP/SSE 隧道 + 防休眠与 Worktree**。

### 交付物
1. **`relay/`（`pipi-relay` 单文件 Go 服务）**：
   - `/v1/pair/*` 一次性配对槽位（5 分钟 TTL、3 次失败销毁）；
   - `/v1/ws` 双向 WSS 443 密文盲路由 + `/v1/relay/rpc` 单包短连接（供锁屏快捷审批）；
   - 预留 `/v1/push/*` 路由骨架（Phase 3 接入真实 `.p8`）。
2. **`daemon/`（`pipid` 跨平台 CLI：`doctor` / `pair` / `start` / `devices`）**：
   - `internal/crypto`：X25519 + HKDF-SHA256 + AES-256-GCM 加解密、单调 Nonce 防重放；
   - `internal/store`：纯 Go SQLite（`modernc.org/sqlite`）存设备公钥/事件游标/审计日志 + `pi_history.go` 只读解析 `~/.pi/agent/sessions/*.jsonl` 会话树 + `session.get_events` 分页查询；
   - `internal/agent`：抽象 `agent.Provider` 接口并实现 `PiRPCProvider`（严格 `\n` JSONL 分帧、白名单目录校验、可选 `plan_only` 模式、同目录并发检测 + 可选 Git Worktree、`steer` + `follow_up`、`extension_ui_request/response`、`set_model`/`set_thinking_level`/`compact`、`PLANNOTATOR_BROWSER=none`）；
   - `internal/plannotator`：`watcher.go` 监听 + `tunnel.go` 本地 HTTP/SSE 隧道转发（严格 `127.0.0.1` 防 SSRF）+ `review.approve` 快捷放行 + `session.open_diff_review`；
   - `internal/power`：macOS 按需防休眠控制器（有活跃/待审会话自动持有，空闲释放）。

### 验证标准
- `go test -race ./...` 全绿（覆盖 E2EE 往返与防重放单测、`U+2028`/`U+2029` JSONL 边界、SSRF 防护、目录穿越拦截、Git Worktree 隔离、SQLite 持久化与 JSONL 树解析）。
- 命令行模拟客户端经公网 `pipi-relay` 完成 E2EE 配对、发送任务、响应 `extension_ui_request`、经加密隧道拉取 Plannotator 页面并审批放行；抓包中继确认全程零明文。

---

## Phase 2：原生 iOS App MVP（`ios-app/`）

### 目标
跑通 iPhone 端真正的零配置极速体验闭环：**扫码即连（不切 VPN、兼容代理 App）→ 语音/文字派活或续跑历史 → 高性能流式观看与双向弹窗 → `WKURLSchemeHandler` E2EE 审 Plan 与 Diff Review**。

### 交付物
1. Xcode 工程 `Pipi`（Bundle ID：`com.wyq.pipi`，iOS 17+，Swift 6）。
2. `Core/Protocol` & `Core/Crypto`：与 `protocol/PROTOCOL.md` 1:1 对应的 `Codable & Sendable` 模型、`CryptoKit` E2EE 引擎与 Keychain 管理（`AfterFirstUnlockThisDeviceOnly`）。
3. `Core/Network`：`RemoteTransport` 抽象 + `RelayWSTransport`（自动指数退避重连 + `lastSeq` 补帧 + `session.get_events` 分页快照）。
4. `Features/Hosts`：主机列表 + 二维码扫码 E2EE 配对（零网络配置引导）。
5. `Features/Sessions`：活跃会话 + 历史 Pi JSONL 会话续跑 + 新建任务（白名单目录、Plan-Only 开关、并发提示一键开 Git Worktree）。
6. `Features/Chat`：
   - 33~50ms Delta Coalescer 节流流式渲染 + 折叠工具卡；
   - 顶栏 **Context 用量条 + 模型/Thinking 档位切换 + `/compact` + 一键 `Diff Review`**；
   - 底部输入栏支持 **`Steer` / `Follow-up` 切换 + Apple 原生端侧语音听写（`SFSpeechRecognizer`）**；
   - 原生 `extension_ui_request` 弹窗（`confirm` / `select` / `input`）。
7. `Features/Plannotator`：`PlannotatorReviewView`（`WKURLSchemeHandler` 拦截 `pipi-review://{reviewId}/` 经 E2EE 隧道加载 + `mobile-inject.css` + 审批完成触觉反馈自动关闭）。

### 验证标准
- Swift Testing 单元测试全绿（CryptoKit E2EE 与 Go 跨端互通测试矢量、断线补帧状态机、DeepLink 解析）。
- **5G 外网真机端到端验收（保持日常代理 App 开启）**：零 VPN 切换，完整走通「语音派活 → 响应 UI 确认 → E2EE 查看 Plan 并轻量批注 → 审批放行 → 一键 Diff Review」。

---

## Phase 3：集中 APNs 锁屏推送与一键快捷审批

### 目标
打通“下发任务后直接锁屏，Plan 或确认弹窗出来 3 秒内叫醒我；简单改动锁屏长按 1 秒加密放行，复杂计划点通知直达批注页”的杀手级体验。

### 交付物
1. **服务端配置**：按 `docs/setup-apns.md` 与 `docs/setup-relay.md` 在 `pipi-relay` 配置 `.p8` Auth Key（`0600`），启用 ES256 JWT 缓存与 HTTP/2 直推 Apple Sandbox/Production APNs（按设备 `apnsEnv` 自动路由，严格脱敏校验与推送去重）。
2. **`ios-app` 集成**：
   - 开通 Push Notifications & Background Modes（Remote notifications）；
   - 注册 `UNNotificationCategory`（`PIPI_PLAN_REVIEW` 含 `APPROVE_ACTION` / `OPEN_ACTION`、`PIPI_UI_CONFIRM`）；
   - 实现锁屏后台快捷审批：唤醒 App 读取 Keychain E2EE 密钥 → 通过 `POST /v1/relay/rpc` 发送单包加密 `review.approve` → 宿主机解密放行；
   - 实现 `pipi://review/...` 与 `pipi://session/...` 冷/热启动 DeepLink 路由。

### 验证标准
- 锁屏状态下，宿主机触发 Plannotator 或 `extension_ui_request` 后 **3 秒内** 收到脱敏系统通知。
- 长按通知点击「直接批准」，无需解锁即在 2 秒内完成远程 Plan 放行且中继零明文接触。
- 点击通知在冷启动与热后台两种状态下均直达 `PlannotatorReviewView` 或对应会话页。

---

## Phase 4：终端双模式无缝接管（`pi-extension/`）

### 目标
实现“在工位终端开到一半的 Pi 会话，起身离席用手机无缝接管；无论先开终端还是先开 `pipid` 都能自动发现且不产生重复会话”。

### 交付物
1. `daemon/internal/agent/pi_bridge.go`：仅监听 `127.0.0.1` 的本地 Bridge 服务与 `0600` 密钥校验，按 `clientSessionKey` 实现幂等注册。
2. `pi-extension/src/remote-bridge.ts`：轻量 Pi 扩展，指数退避静默重连（`pipid` 未启动时零感知、零报错），实时同步终端输出、UI 请求并接收手机端 `prompt` / `steer` / `follow_up` / `abort`。
3. iOS 会话列表支持区分「远程托管」「终端同步」「Worktree」徽标。

### 验证标准
- `pipid` 未启动时终端跑 `pi` 零延迟零报错；后启动 `pipid` 能在 5 秒内自动接管已有终端会话。
- 重启 `pipid` 后原终端会话自动重连且不产生重复列表项。

---

## Phase 5 / V1.1：跨平台打磨与高阶体验扩展

### 目标
从完整 MVP 演进为全天候、多机、多模态、多网络的主力开发工具。

### 交付物
1. **跨平台发布与保活**：`pipid` 与 `pipi-relay` 交叉编译产物（`darwin/arm64`、`linux/amd64`、`linux/arm64`）、macOS `launchd` plist 与 Linux `systemd --user` 模板、`pipid devices list/revoke` 吊销管理。
2. **局域网直连快路径与可选 Tailscale**：iOS + `pipid` 支持 `_pipi._tcp` Bonjour/mDNS 局域网自动发现直连（同 Wi-Fi 绕过中继延迟 <5ms），并保留可选 Tailscale 直连配置。
3. **截图/图片附件发送**：实现 `attachments` 加密分片上传，支持手机直接发 UI 截图/照片给 Pi 排查问题。
4. **Live Activities 灵动岛**：新增独立 iOS Widget Extension Target，复用 `pipi-relay` APNs 推送锁屏实时工具进度与耗时。
5. **未来多 Agent 预留**：基于 `agent.Provider` 评估接入 ACP（Agent Client Protocol）兼容引擎（OpenCode / Codex / Claude Code）。
