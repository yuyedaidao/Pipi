# Pipi 分阶段实施路线图（Roadmap）

> 原则：**先跑通垂直闭环，再扩展能力边界**。每个 Phase 都产出可独立运行的软件增量与明确的验证清单。

---

## Phase 0：文档冻结与环境就绪（当前阶段）

### 目标
完成项目顶层设计、通信协议冻结、宿主机前置网络（Tailscale）打通，为进入编码扫清所有不确定性。

### 任务清单
- [x] 建立独立项目目录 `/Users/wyq/Work/Project/2026/Pipi`
- [x] 输出 `README.md`、`docs/prd.md`、`docs/architecture.md`、`protocol/PROTOCOL.md`、`docs/roadmap.md`
- [x] 输出环境准备指南：`docs/setup-tailscale.md`、`docs/setup-apns.md`
- [ ] **人工前置动作**：在 Mac 与 iPhone 上完成 Tailscale 安装与登录（见 `docs/setup-tailscale.md`）
- [ ] **人工前置动作**：确认 `/Users/wyq/.local/bin/pi --mode rpc` 可正常响应单条测试指令，且已安装 `@plannotator/pi-extension`

### 退出标准
- Mac 与 iPhone 在关闭 Wi-Fi（5G 蜂窝）下可通过 Tailscale IP 互通。
- 文档评审无异议，确认启动 Phase 1 编码。

---

## Phase 1：Go 跨平台 Daemon MVP（`daemon/`）

### 目标
在无 iOS App 的情况下，先让远程主机侧的 `pipid` 完全跑通 **Pi RPC 驱动 + Plannotator 监听反代 + WebSocket 控制面 + 扫码配对**。

### 交付物
1. `daemon/go.mod` 与 CLI 骨架（`pipid doctor` / `pipid pair` / `pipid start`）。
2. `internal/config` + `internal/auth`：配置解析、白名单目录校验、一次性配对码与 SHA-256 Token 鉴权。
3. `internal/pi/rpc_manager.go`：
   - 驱动 `/Users/wyq/.local/bin/pi --mode rpc`；
   - 强制注入 `PLANNOTATOR_BROWSER=none`、`PLANNOTATOR_ORIGIN=pi`；
   - 严格 `\n` JSONL 分帧与进程组优雅退出。
4. `internal/plannotator/watcher.go` + `proxy.go`：
   - 监控 `plannotator sessions --json`；
   - `/proxy/plannotator/{reviewId}/*` 透明反代（支持 SSE / WebSocket 与 Cookie 鉴权）。
5. `internal/hub`：WebSocket 控制面 + `seq` 环形缓冲补帧。

### 验证标准
- `go test -race ./...` 全绿（含 `U+2028`/`U+2029` JSONL 边界测试、SSRF 防护测试、目录穿越拦截测试）。
- 手工端到端测试：用命令行 WS 客户端下发任务触发 Plan，在 Mac 或 iPhone Safari 中直接访问代理 URL，验证宿主机**未弹本地浏览器**、手机浏览器成功打开 Plan 并完成审批回传。

---

## Phase 2：原生 iOS App MVP（`ios-app/`）

### 目标
跑通 iPhone 原生体验闭环：**扫码连 Mac → 发任务看流式输出 → 定制 `WKWebView` 远程看计划、加轻量批注、一键审批**。

### 交付物
1. Xcode 工程 `Pipi`（Bundle ID：`com.wyq.pipi`，iOS 17+，Swift 6）。
2. `Core/Protocol`：与 `protocol/PROTOCOL.md` 1:1 对应的 `Codable & Sendable` 模型。
3. `Core/Security` & `Core/Network`：Keychain 凭证管理、`RemoteTransport` 抽象 + `DirectWSTransport`（自动重连 + `lastSeq` 补帧）。
4. `Features/Hosts`：主机列表 + 二维码扫码配对。
5. `Features/Sessions` & `Features/Chat`：会话列表、新建托管任务（仅白名单目录）、33ms 节流合并流式渲染、折叠工具卡片、`steer` / `abort` 操作。
6. `Features/Plannotator`：`PlannotatorReviewView`（代理 Cookie 注入 + `mobile-inject.css` 移动端精简排版与触控优化 + 审批完成自动闭环返回）。

### 验证标准
- Swift Testing 单元测试全绿（协议编解码、断线补帧状态机、DeepLink 解析）。
- 模拟器与真机视觉验收。
- **5G 外网真机端到端验收**：关 Wi-Fi 仅用 5G + Tailscale，完整走通“新建任务 → 查看 Plan → 添加批注 → 审批通过 → 看 Pi 继续干活”。

---

## Phase 3：Apple APNs 直推与 DeepLink 唤醒

### 目标
打通“下发任务后直接锁屏，Plan 出来自动叫醒我、点通知秒进审批页”的杀手级体验。

### 交付物
1. **人工配置**：按 `docs/setup-apns.md` 生成 `com.wyq.pipi` 的 `.p8` Auth Key 并写入宿主机配置。
2. `daemon/internal/push/apns.go`：ES256 JWT 签发与缓存、HTTP/2 直推 Apple Sandbox/Production APNs、去重与限频。
3. `ios-app`：开通 Push Notifications & Background Modes 能力、`UNUserNotificationCenter` 权限申请与 `deviceToken` 上报、`pipi://review/{hostId}/{reviewId}` DeepLink 路由直达。

### 验证标准
- iPhone 真机锁屏状态下，宿主机触发 Plannotator 后 **3 秒内** 收到系统推送通知。
- 点击通知直接解锁拉起 Pipi 并直达对应 Plan 审批页（冷启动与热后台两种状态均正常）。

---

## Phase 4：终端双模式接管（`pi-extension/`）

### 目标
实现“在工位终端开到一半的 Pi 会话，起身离席用手机无缝接管”。

### 交付物
1. `daemon/internal/pi/bridge_server.go`：仅监听 `127.0.0.1` 的本地 Bridge 服务与 `0600` 密钥校验。
2. `pi-extension/src/remote-bridge.ts`：轻量 Pi 扩展，连不上 `pipid` 时零感知静默降级；连上后实时同步终端会话并响应手机的 `prompt` / `steer` / `abort`。
3. iOS 会话列表支持区分「远程托管」与「终端同步」徽标。

### 验证标准
- `pipid` 未启动时，终端直接跑 `pi` 零延迟、零报错。
- `pipid` 运行时，终端启动 `pi` 后 2 秒内自动出现在 iPhone 会话列表，且在手机上可实时观看输出、接管审批并追问。

---

## Phase 5：跨平台部署与日常化打磨

### 目标
从个人原型进化为稳定可靠的跨平台主力工具，实现“一机控多机（Mac + Linux）”。

### 交付物
1. `daemon/Makefile` 交叉编译产物：`darwin/arm64`、`linux/amd64`、`linux/arm64` 单文件二进制。
2. 常驻保活配置模板：macOS `launchd` plist（附防休眠建议）与 Linux `systemd --user` service 单元文件。
3. 宿主机设备管理 CLI：`pipid devices list` / `pipid devices revoke <deviceId>`（手机丢失可一键吊销）。
4. `mobile-inject.css` 针对真实高频 Plan / Code Review 场景的移动端细节精修。

### 验证标准
- 在一台 Linux 测试机与一台 Mac 上同时运行 `pipid`，iPhone 端可无卡顿自由切换两台主机并独立接收各自 APNs 推送。
