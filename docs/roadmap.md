# Pipi 分阶段实施路线图（Roadmap）

> 核心策略：**垂直切片 + 聚焦护城河 + Dogfooding 闭环**。面对 Pi 官方推出 Pi Roam（Web/PWA 多人工作区）及社区通用遥控 App，Pipi 坚决“去泛化、强聚焦”：先用 **M1（10 个原子任务，含独立跨 Agent Plannotator 审批）** 快速达成 **5G 真机每天可用**，随后仅推进 **4 个高价值 M2 任务**（常驻保活、终端接管、轻量体验补齐、原生 Diff Review），彻底裁剪低性价比的外围堆料。

```mermaid
flowchart LR
    M0["M0: 升级与探针 (已完成)<br/>Go 1.27 / Pi RPC & Plannotator 实测"]
    M1["M1: 极速真机闭环 Alpha (10 Tasks)<br/>E2EE中继+APNs / PiRPC / 独立+关联纯原生Plan审批 / 5G真机"]
    DOG(("🎯 Dogfooding 拐点<br/>5G 每天可用"))
    M2["M2: 精简高价值增强 Beta (4 Tasks)<br/>launchd保活 / 终端接管 / 轻量补齐 / 原生Diff Review"]

    M0 --> M1 --> DOG --> M2
```

---

## M0：文档冻结、工具链升级与技术探针（已完成）

### 目标
升级本机 Go 至 `1.27+`，并在写业务代码前实测本机 `pi --mode rpc` 与 `plannotator 0.29.24` 的真实 JSON 契约，避免凭假设编码返工。

### 关键交付
- **`M0-01`**：同步全套需求、架构、协议 Schema 与测试向量（纯原生 Plan 审阅、持久化 `epoch`），`make verify` 全绿。
- **`M0-02`**：将本机 Go 从 `1.25.0` 升级至最新 **`Go 1.27.5`**，核对公网 VPS 443 TLS 与 Apple `.p8` 路径。
- **`M0-03`**：实测 `/Users/wyq/.local/bin/pi --mode rpc` 与 `plannotator 0.29.24` 真实接口并归档至 [docs/spike-findings.md](spike-findings.md)。

---

## M1：极速垂直闭环 Alpha（10 个原子任务，最快速度 5G 真机可用）

### 目标
在 5G 外网（保持 Loon / Surge / Clash 等日常代理 App 开启）下，跑通完整日常工作闭环：**扫码连 Mac → 发起任务看极简流式输出（或直接接管电脑终端任意 Agent 触发的独立 Plannotator 审阅）→ 响应阻塞型扩展确认弹窗 → 锁屏 3 秒收 APNs → Face ID 直达纯原生 `PlanReviewView` 看计划、加段落 Comment、退回修改或批准执行**。

### 交付物
1. **服务端底座（`M1-01` ~ `M1-07`，Go 1.27）**：
   - `relay/`（`pipi-relay`）：配对撮合（5 分钟 TTL、3 次销毁）+ WSS 443 盲路由（离线回传 `lastSeenAt`）+ **集中 `.p8` APNs 网关**（HTTP/2 ES256、严格脱敏白名单、支持 `sessionId=null` 独立审批推送、HTTP 410 自动清理）；直接部署到已有公网 VPS。
   - `daemon/`（`pipid`）：E2EE 引擎（X25519 + HKDF-SHA256 + AES-256-GCM + 持久化递增 `epoch`）+ 纯 Go SQLite（`modernc.org/sqlite`）+ `pair`/`doctor`/`devices` CLI + `agent.Provider` / `PiRPCProvider` 基础版（严格 `\n` 分帧、白名单目录、`prompt`/`steer`/`abort`、阻塞型 `extension_ui_request/response`、`PLANNOTATOR_BROWSER=none`、macOS 按需防休眠）+ **Plannotator 监听与本地 JSON 适配器（含独立跨 Agent 审批支持，严格 `127.0.0.1` 防 SSRF）** + 脱敏推送触发。
2. **原生 iOS 客户端（`M1-08` ~ `M1-10`，Swift 6 / `com.wyq.pipi`，薄聊天壳 + 厚审阅页）**：
   - `Core/Protocol` + `Core/Crypto`（`CryptoKit` 跨语言黄金向量互通 + Keychain 持久化 `epoch`）+ `RelayWSTransport` 补帧；
   - 主机列表（含最后在线时间与离线诊断）+ 扫码配对 + 会话/待审列表（顶部独立审批快捷栏）+ 33ms 合帧极简流式对话页（含折叠工具卡片、`extension_ui_request` 弹窗与离线输入草稿暂存）；
   - **纯原生 `PlanReviewView`**（Markdown 分块渲染、段落/全文 Comment 批注、`:::question` 选项卡片、底部退回修改/批准执行、独立审批与会话审批统一体验）+ APNs 注册与冷/热启动 `pipi://` DeepLink 直达。

### M1 退出与验收标准（Dogfooding 拐点）
- `make verify` 全绿（含 Go `-race`、Swift Testing 跨语言黄金向量与重放拦截单测）。
- **5G 真机验收**：关 Wi-Fi 仅用 5G（代理 App 开启）完成两条闭环，中继日志零明文：
  1. 手机派活 → 锁屏 3 秒收推送 → Face ID 直达原生审阅页 → 加段落 Comment 退回 → 二次 Approve 放行；
  2. 电脑终端直接触发独立 Plannotator 实例 → 手机收到锁屏推送 → 解锁原生审阅并批注/放行。

---

## M2：精简高价值增强 Beta（4 个原子任务，聚焦护城河）

> **策略**：M1 真机跑通后，第一时间落地开机常驻保活，再依次补齐「终端接管」「轻量交互补齐」与「原生 Diff Review」，不把精力浪费在和官方 Pi Roam / 桌面 IDE 重叠的重型外围功能上。

1. **`M2-01` 跨平台发布与常驻保活模板（原 `M3-01` 提前）**：`darwin/arm64`、`linux/amd64`、`linux/arm64` 单文件交叉编译、macOS `launchd` / Linux `systemd --user` 无感常驻模板与设备吊销打磨，让电脑重启后天天自动在线。
2. **`M2-02` 终端双模式无缝接管（原 `M2-01`）**：`pipid` `PiBridgeProvider`（`127.0.0.1` + `0600` 密钥幂等注册）+ TS `pi-extension`（离线静默降级、指数退避重连），工位终端 `pi` 离席后可完整接管对话与弹窗。
3. **`M2-03` 轻量交互体验补齐（原 `M2-02`/`03`/`04` 精华合并）**：新建任务可选 `Plan-Only` 安全模式 + 运行态前端接入 `follow_up` 排队追问按钮（复用 `M1-05` 已有后端能力）+ 当前会话 `session.get_events` 向上分页。
4. **`M2-04` 轻量 Git 状态条与原生 Diff Review（原 `M2-06`，第二护城河）**：展示工作区修改文件数/增删行摘要，支持一键拉取并在手机端原生浏览 Git Diff 与轻量行级评论，补齐「审 Plan → 写代码 → 审 Diff」完整闭环。

---

## 已裁剪 / 暂缓项（V1/M2 不做，防过度设计）

以下原规划项经 2026-12-22 竞品与投入产出评估后明确裁剪或按需延后：
- **按需预留（协议已兼容，未来确有高频痛点再做）**：截图/图片附件加密上传（`attachments`）、基于 `agent.Provider` 接入更多 ACP Agent。
- **明确裁剪**：
  - Pi 原生 JSONL 历史会话树解析与手机端旧会话分叉续跑（上游格式演进快、手机端低频）；
  - 手机端 Git Worktree 并发隔离与清理管理（手机小屏管理分支心智负担重）；
  - 自研 `SFSpeechRecognizer` 端侧语音听写（直接复用 iOS 系统键盘自带听写体验更好）；
  - 对话顶栏重型上下文切换胶囊（模型/Thinking/压缩交互，需要压缩直接发 `/compact`）；
  - 局域网 Bonjour/mDNS 与 Tailscale 多通道自动热切换（自有 VPS 443 WSS 已足够快且稳）；
  - iOS Live Activities 灵动岛 Widget Extension（工程重、APNs 锁屏通知已覆盖核心节点）。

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
| **常规核心研发主力**（大多数 Go 业务、SwiftUI 页面与交互、TS Extension） | `M1-01`、`M1-04`、`M1-06`（含独立 Plannotator 审批）、`M1-09`、`M1-10`（纯原生 `PlanReviewView`）、`M2-02` ~ `M2-04` | **Gemini 4 Neon (Medium)**（或 **Orchestrator (Neon)**） | 性价比和质量最均衡的日常主力档位。Pipi 已经有非常严谨的 `AGENTS.md` + `PROTOCOL.md` + 黄金测试向量约束，Neon Medium 足够写出高质量、低幻觉的代码且响应快 |
| **复杂跨文件重构 / 端到端疑难联调** | `M1-07`（VPS 部署 + 全链路集成排障）、遇到跨端加密/Swift 6 并发疑难 Bug | **Orchestrator (Carbon)** 或 **Gemini 4 Carbon (High)**（极端疑难再上 **Neon XHigh**） | Carbon 擅长长链路因果推导；Orchestrator 会自动用大模型做规划把关、小模型快速改文件跑测试，卡壳时动态切回 Planner 纠偏 |
| **样板/小修/保活模板/文档/提交** | `M2-01`（交叉编译与 `launchd`/`systemd` 模板）、补单测脚手架、改文案/文档、跑 `make verify` 和 Git 提交 | **Gemini 4 Hydrogen (Medium / Low)** 或 **Gemini 4 Neon (Low)** | 速度快、省额度，因为有 `make verify` 和黄金向量兜底，质量同样有保障 |
