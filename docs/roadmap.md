# Pipi 分阶段实施路线图（Roadmap）

> 核心策略：**垂直切片 + Dogfooding 闭环**。先用半天做完关键技术探针（M0），再用约 10 个精简原子任务尽快拿到 **5G 真机每天可用的 M1 闭环**，即日起用 Pipi 辅助推进 M2 高频体验增强与 M3 跨平台扩展。

```mermaid
flowchart LR
    M0["M0: 升级与探针 (0.5天)<br/>Go 1.27 / Pi RPC & Plannotator API 实测"]
    M1["M1: 极速真机闭环 Alpha (10 Tasks)<br/>E2EE中继+APNs / PiRPC / 纯原生Plan+Comment / 5G真机"]
    DOG(("🎯 Dogfooding 拐点<br/>用 Pipi 控 Pi 写 M2"))
    M2["M2: 高频增强 Beta (6 Tasks)<br/>终端接管 / 历史续跑 / Worktree / 语音 / 顶栏 / Diff"]
    M3["M3: 跨平台与 V1.1 (4 Tasks)<br/>Linux发布+保活 / LAN直连 / 图片附件 / 灵动岛"]

    M0 --> M1 --> DOG --> M2 --> M3
```

---

## M0：文档冻结、工具链升级与技术探针（约 0.5 天）

### 目标
升级本机 Go 至 `1.27+`，并在写业务代码前实测本机 `pi --mode rpc` 与 `plannotator 0.29.24` 的真实 JSON 契约，避免凭假设编码返工。

### 关键交付
- **`M0-01`**：同步全套需求、架构、协议 Schema 与测试向量（纯原生 Plan 审阅、持久化 `epoch`、M0–M3 垂直切片），`make verify` 全绿。
- **`M0-02`**：将本机 Go 从 `1.25.0` 升级至最新 **`Go 1.27+`**，核对公网 VPS 443 TLS 与 Apple `.p8` 路径。
- **`M0-03`**：执行 30 分钟实测探针并归档至 `docs/spike-findings.md`：
  1. 抓包 `/Users/wyq/.local/bin/pi --mode rpc` 的真实 JSONL 事件流与 `extension_ui_request`；
  2. 启动本地 `plannotator annotate --gate --json`（`PLANNOTATOR_BROWSER=none`），实测 `GET /api/plan`、`POST /api/approve`、`POST /api/deny` 的确切字段并回写校准 `protocol/PROTOCOL.md`。

---

## M1：极速垂直闭环 Alpha（10 个原子任务，最快速度 5G 真机可用）

### 目标
在 5G 外网（保持 Loon / Surge / Clash 等日常代理 App 开启）下，跑通完整日常工作闭环：**扫码连 Mac → 发起任务看流式输出 → 响应扩展确认弹窗 → 锁屏 3 秒收 APNs → Face ID 直达纯原生 `PlanReviewView` 看计划、加段落 Comment、退回修改或批准执行**。

### 交付物
1. **服务端底座（`M1-01` ~ `M1-07`，Go 1.27）**：
   - `relay/`（`pipi-relay`）：配对撮合（5 分钟 TTL、3 次销毁）+ WSS 443 盲路由（离线回传 `lastSeenAt`）+ **集中 `.p8` APNs 网关**（HTTP/2 ES256、严格脱敏白名单、HTTP 410 自动清理）；直接部署到已有公网 VPS。
   - `daemon/`（`pipid`）：E2EE 引擎（X25519 + HKDF-SHA256 + AES-256-GCM + 持久化递增 `epoch`）+ 纯 Go SQLite（`modernc.org/sqlite`）+ `pair`/`doctor`/`devices` CLI + `agent.Provider` / `PiRPCProvider` 基础版（严格 `\n` 分帧、白名单目录、`prompt`/`steer`/`abort`、`extension_ui_request/response`、`PLANNOTATOR_BROWSER=none`、macOS 按需防休眠）+ Plannotator 监听与本地 JSON 适配器（`review.fetch`/`approve`/`deny`，严格 `127.0.0.1` 防 SSRF）+ 脱敏推送触发。
2. **原生 iOS 客户端（`M1-08` ~ `M1-10`，Swift 6 / `com.wyq.pipi`）**：
   - `Core/Protocol` + `Core/Crypto`（`CryptoKit` 跨语言黄金向量互通 + Keychain 持久化 `epoch`）+ `RelayWSTransport` 补帧；
   - 主机列表（含最后在线时间与离线诊断）+ 扫码配对 + 会话列表 + 33ms 合帧流式对话页（含折叠工具卡片、`extension_ui_request` 弹窗与离线输入草稿暂存）；
   - **纯原生 `PlanReviewView`**（Markdown 分块渲染、段落/全文 Comment 批注、`:::question` 选项卡片、底部退回修改/批准执行）+ APNs 注册与冷/热启动 `pipi://` DeepLink 直达。

### M1 退出与验收标准（Dogfooding 拐点）
- `make verify` 全绿（含 Go `-race`、Swift Testing 跨语言黄金向量与重放拦截单测）。
- **5G 真机验收**：关 Wi-Fi 仅用 5G（代理 App 开启）完成「扫码配对 → 派活 → 锁屏 3 秒收推送 → Face ID 直达原生审阅页 → 加段落 Comment 退回 → 二次 Approve 放行」，中继日志零明文。

---

## M2：高频日常体验增强 Beta（6 个原子任务）

> **策略**：把最高频的「工位终端无缝接管」放在 M2 首位（`M2-01`），随后按高频刚需逐个补齐。

1. **`M2-01` 终端双模式无缝接管**：`pipid` `PiBridgeProvider`（`127.0.0.1` + `0600` 密钥幂等注册）+ TS `pi-extension`（离线静默降级、指数退避重连）。
2. **`M2-02` 历史会话树续跑与分页快照**：只读解析 `~/.pi/agent/sessions/*.jsonl`（按 `parentId` 树拓扑），支持 `session.history` 一键续跑与 `session.get_events` 向上分页。
3. **`M2-03` Plan-Only 安全模式与 Git Worktree 并发隔离**：新建任务可选 `plan_only`；同目录已有运行中会话时弹窗一键启用独立 `git worktree`。
4. **`M2-04` 端侧语音听写与 `follow_up` 排队追问**：Apple 原生 `SFSpeechRecognizer` 端侧听写 + 运行态切换 `steer`/`follow_up`。
5. **`M2-05` 对话顶栏上下文控制**：Context 占用进度条、模型/Thinking 档位快捷胶囊、一键 `/compact`。
6. **`M2-06` 轻量 Git 状态条与 Diff Review**：展示工作区修改文件数/增删行摘要，支持按需原生浏览 Git Diff 与轻量评论。

---

## M3：跨平台发布与 V1.1 扩展（4 个原子任务）

1. **`M3-01` 跨平台发布与保活**：`darwin/arm64`、`linux/amd64`、`linux/arm64` 单文件交叉编译、macOS `launchd` / Linux `systemd --user` 模板、Mac + Linux 双机纳管验收。
2. **`M3-02` 局域网直连快路径与可选 Tailscale**：`_pipi._tcp` Bonjour/mDNS 自动发现直连（仍走 E2EE），切外网无感回落 `pipi-relay`。
3. **`M3-03` 截图/图片附件加密上传**：实现 `attachments` 加密分片传输给 Pi 排查 UI 问题，含体积上限与定时清理。
4. **`M3-04` Live Activities 灵动岛**：独立 iOS Widget Extension Target 展示锁屏实时工具进度与待审批高亮。

---

## 单任务标准开发工作流（SOP）

每个原子任务严格遵守 6 步闭环：
1. 读 `AGENTS.md` + `docs/PROGRESS.md`，认领唯一当前 Task ID；
2. 核对 `protocol/PROTOCOL.md` 与 `docs/TASKS.md` 的范围与 DoD（改协议先改文档与黄金向量）；
3. 先补核心与边界单测（黄金加密向量、`U+2028`/`U+2029`、SSRF、目录穿越、持久化 `epoch` 防重放）；
4. 保持最小干净实现，不越界透支后续 Task；
5. 运行 `make verify` 至 100% 全绿（iOS UI 变更附模拟器/真机验收）；
6. 用 Conventional Commit 提交，并在 `docs/PROGRESS.md` 记录状态与交接备注。

---

## 模型能力与思考档位建议（Antigravity）

按任务复杂度分级切换模型与思考深度，兼顾高安全模块的代码质量、日常开发速度与额度效率（配合「**一次只开一个新会话认领 1 个原子 Task**」效果最佳）：

| 任务类型 | 对应 Pipi 任务 | 推荐模型 & 思考档位 | 为什么选它 |
| :--- | :--- | :--- | :--- |
| **高危核心与硬核并发**（密码学、中继状态机、跨端协议/补帧、Swift 6 并发） | `M1-02`（E2EE + 持久化 `epoch`）、`M1-03`（Relay + APNs）、`M1-05`（Pi RPC 分帧/进程组回收）、`M1-08`（iOS CryptoKit + 补帧状态机） | **Gemini 4 Neon (High)**<br>或 **Gemini 4 Carbon (High)** | 这些模块一旦写错就是安全漏洞（Nonce 重用/SSRF）或竞态死锁，高深度思考能把边界条件一次性想透，配合黄金向量 `-race` 测试零返工 |
| **常规核心研发主力**（大多数 Go 业务、SwiftUI 页面与交互、TS Extension） | `M1-01`、`M1-04`、`M1-06`、`M1-09`、`M1-10`（纯原生 `PlanReviewView`）、`M2-01` ~ `M2-06` | **Gemini 4 Neon (Medium)**（或 **Orchestrator (Neon)**） | 性价比和质量最均衡的日常主力档位。Pipi 已经有非常严谨的 `AGENTS.md` + `PROTOCOL.md` + 黄金测试向量约束，Neon Medium 足够写出高质量、低幻觉的代码且响应快 |
| **复杂跨文件重构 / 端到端疑难联调** | `M1-07`（VPS 部署 + 全链路集成排障）、遇到跨端加密/Swift 6 并发疑难 Bug | **Orchestrator (Carbon)** 或 **Gemini 4 Carbon (High)**（极端疑难再上 **Neon XHigh**） | Carbon 擅长长链路因果推导；Orchestrator 会自动用大模型做规划把关、小模型快速改文件跑测试，卡壳时动态切回 Planner 纠偏 |
| **样板/小修/文档同步/提交** | 补单测脚手架、改文案/文档、小幅样式调整、跑 `make verify` 和 Git 提交流程 | **Gemini 4 Hydrogen (Medium / Low)** 或 **Gemini 4 Neon (Low)** | 速度快、省额度，因为有 `make verify` 和黄金向量兜底，质量同样有保障 |
