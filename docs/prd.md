# Pipi 产品需求文档（PRD）

## 1. 背景与目标

### 1.1 痛点场景
在日常使用 **Pi Coding Agent** + **Plannotator** 辅助开发时，高频出现三类需要“离开电脑仍能持续推进”的场景：
1. **工位任务的离席续跑**：在 Mac 终端给 Pi 派发了复杂调研或规划任务，起身去吃饭、开会或通勤时，Pi 产出计划并弹出 Plannotator 等待审批（或扩展弹出确认框）——如果不在电脑前，整个任务会一直阻塞。
2. **随时随地发起或续跑异步任务**：外出想到重构点、Bug 修复思路，希望掏出手机用语音或文字直接派活，或把电脑上做到一半的历史 Pi 会话续跑起来，等锁屏推送提醒后再审批放行或快速扫一眼代码 Diff。
3. **市面工具的移动端接入摩擦**：传统 SSH/Tailscale 方案常要求手机安装并常开 VPN（与 Loon / Surge / Shadowrocket / Clash 等代理 App 存在 iOS 单 VPN 冲突），或要求用户自行配置域名与推送服务，门槛过高。

### 1.2 产品定位
**Pipi** 是一款**用户端零配置、端到端加密（E2EE）、原生 iOS 优先、宿主机跨平台**的 Pi + Plannotator 远程控制助手：
- **对最终用户**：电脑装好 `pipid` → `pipid pair` → iPhone 扫码即用；**无需配置 VPN、域名或 Apple 推送证书**。
- **对电脑端**：轻量无感、按需防休眠、安全可控，同时支持 macOS 与 Linux。
- **对手机端**：响应迅捷、聚焦高频动作——**口述/发指令、看进度、收锁屏提醒、一键或批注审批 Plan、轻量审阅 Diff**。

---

## 2. MVP 范围与 V1.1 演进边界（Scope）

### 2.1 MVP 核心范围（Phase 1 ~ Phase 3 必须做好）

1. **零配置多机管理与端到端加密配对**
   - 宿主机默认连接零知识 E2EE 中继（`pipi-relay`，走标准 443 WSS，与手机任何代理工具完全兼容），同时支持在配置中切换为自托管中继或直连通道。
   - 通过扫码完成 **X25519 端到端加密配对**，一台 iPhone 可自由管理多台远程主机（Mac / Linux），查看在线状态、系统平台与活跃会话数。
2. **统一会话管理（托管新建 + 历史 JSONL 续跑 + 并发保护）**
   - **托管新建模式**：在白名单项目目录下新建 `pi --mode rpc` 会话，支持勾选 **Plan-Only（仅规划安全模式）**；若检测到同目录已有运行中会话，主动弹窗提示并支持一键 **「在独立 Git Worktree 启动」**，避免多任务覆盖工作区。
   - **历史会话续跑**：自动只读索引宿主机 Pi 原生 `~/.pi/agent/sessions/*.jsonl` 会话树，支持在手机端浏览并直接续跑历史会话。
   - **终端接管模式（Phase 4 合入统一列表）**：电脑终端里已启动的 Pi 会话通过轻量 Extension 自动同步到手机列表（带「终端同步」徽标）。
3. **高性能流式对话、双向交互与移动端高频控制**
   - 实时渲染 Pi 文本输出、思考摘要与可折叠工具卡片（`read`/`edit`/`bash`），33~50ms 节流合帧防止掉帧。
   - **双模式输入**：空闲时发 `prompt`；执行中支持切换 **「立即插话 (`steer`)」** 与 **「排队追问 (`follow_up`)」**，并提供一键 **中止 (`abort`)**。
   - **端侧语音听写**：输入栏内置按住说话（Apple 原生 `SFSpeechRecognizer` 端侧识别，零费用低延迟），大幅降低通勤输入门槛。
   - **双向扩展交互（防远程死锁）**：当 Pi 扩展触发 `extension_ui_request`（`confirm` / `select` / `input`）时，手机端弹出原生确认/选择/输入浮层并回传结果；若手机锁屏离线，自动触发推送唤醒。
   - **顶栏轻量上下文控制**：展示当前 **Context 窗口占用条**、**模型/思考档位（Thinking Level）快捷切换胶囊**、一键 `/compact` 压缩与 **一键触发 `Plannotator Diff Review`**。
   - **断线补帧与分页快照**：切后台/弱网重连后按 `seq` 增量补齐；离线过久时通过分页拉取历史事件，不卡顿不丢消息。
4. **全程 E2EE 的 Plannotator 审批与 Diff 审阅**
   - 会话触发 Plannotator（Plan 审批或手动发起 Diff Review）时，列表与对话顶栏出现醒目提示。
   - 点击进入 `PlannotatorReviewView`（基于 iOS 原生 `WKURLSchemeHandler` 的 `pipi-review://` E2EE 隧道 + 移动端精简 CSS 注入），支持：
     - 清晰阅读 Plan 或 Git Diff（自动适配竖屏单栏）；
     - 选中段落/代码行添加**轻量批注**；
     - 一键 **Approve / Send Feedback**，提交后触觉反馈并自动关闭返回对话流。
5. **集中 APNs 锁屏推送与快捷审批**
   - 手机锁屏或后台时，由 `pipi-relay`（托管 `.p8`）推送脱敏系统通知（仅含主机名、项目名与事件类型，不经中继传输任何代码/Plan 明文）：
     - 有新的 Plannotator 计划待审批；
     - Pi 扩展触发 `extension_ui_request` 等待确认；
     - 长时间运行的任务完成或异常报错。
   - **锁屏交互式快捷操作（`UNNotificationCategory`）**：长按通知可直接点击 **「直接批准 (Approve)」**（后台唤醒 App 读取 Keychain E2EE 密钥发加密审批指令，免解锁 1 秒放行）或点击 **「查看并批注」** 通过 `pipi://` DeepLink 直达 `PlannotatorReviewView`。

### 2.2 V1.1 / Phase 5 明确排期项（协议预留，MVP 后补齐）
- **截图/图片附件发送**：协议 v1 已预留 `attachments` 字段，Phase 5/V1.1 实现 iOS 相册/截图加密上传供 Pi 排查 UI Bug。
- **Live Activities（灵动岛实时进度）**：复用 `pipi-relay` 的 APNs 通道，Phase 5/V1.1 新增独立 Widget Extension Target 实现锁屏动态进度条。
- **局域网 Bonjour/mDNS 自动直连快路径**与 **Tailscale 可选直连切换**。
- **未来多 Agent（ACP）接入**：Phase 1 通过 `agent.Provider` 抽象预留架构口，V1 仅专注打磨 Pi。

### 2.3 明确的非目标（不做，避免产品膨胀）
- **不在手机端原生重写 Plannotator 全量桌面 UI**：不做复杂桌面双栏编辑器、Theme 编辑器或完整 IDE 文件树。
- **不做完整手机终端模拟器（PTY/SSH）**：不提供 vim/tmux 全屏终端操作。
- **不做多租户 SaaS 账号/计费体系**：面向个人开发者与极客自托管，配对完全基于扫码与本地密钥。
- **前期不做 Android / Web 客户端**：聚焦原生 iOS（`com.wyq.pipi`）手感与系统集成，但 `pipi-relay`、`pipid` 与 `PROTOCOL.md` 保持平台中立。

---

## 3. 核心用户故事（User Flows）

### Flow A：零配置首次扫码配对主机
1. 用户在 Mac 或 Linux 上安装并运行 `pipid pair`，`pipid` 自动连接默认 `pipi-relay`（无需配置 VPN/域名/APNs）并在终端打印一次性 E2EE 配对二维码（5 分钟有效，单次销毁）。
2. 打开 iPhone 上的 **Pipi**，点击「添加主机」扫码。
3. iPhone 本地生成 X25519 密钥对存入 Keychain，通过中继完成配对码校验与公钥交换，双方独立派生 E2EE 会话密钥（中继无法解密）。
4. App 自动向 `pipi-relay` 注册当前设备的 APNs `deviceToken` 与 `apnsEnv`，进入该主机的会话列表。

### Flow B：通勤语音派活 + 锁屏一键审批或批注
1. 用户在 5G 网络（开启日常代理 App）下打开 Pipi，选定主机与项目目录（勾选「Plan-Only」或常规模式），按住语音按钮口述：“梳理登录模块并发风险，先输出改造计划”。
2. 发送后直接锁屏；远程宿主机 `pipid` 自动持有按需防休眠断言，Pi 在 `PLANNOTATOR_BROWSER=none` 下产出 Plan。
3. 3 秒内 iPhone 收到脱敏锁屏推送：“[MacBook · Pipi] 有新 Plan 待审批”。
4. **极速路径**：若信任简单改动，长按通知直接点「批准」即在后台加密放行。
5. **批注路径**：点击通知直达 `PlannotatorReviewView`（经 E2EE 隧道加载），竖屏浏览 Plan、在某一步骤旁写一句轻量批注，点击「Send Feedback / Approve」，页面自动关闭回到对话流观察 Pi 执行代码。
6. 任务结束后，用户点击顶栏「Diff Review」，一键唤起 `plannotator review` 在手机快速检查改动文件。

### Flow C：工位终端会话无缝接管与历史续跑
1. 用户在 Mac 终端直接敲 `pi` 干活；`pi-extension` 自动幂等连上本机 `pipid`，将该会话同步到手机端（标记为 `终端`）。
2. 起身离开工位后，手机端可实时看输出、回复扩展确认弹窗、用 `steer` / `follow_up` 追问，或接管 Plannotator 审批。
3. 若某次任务在电脑上已关闭，手机端仍可从「历史会话」列表一键续跑原 JSONL 分支。

---

## 4. iOS 端核心页面规划

| 页面 | 核心信息与元素 | 关键交互与性能要求 |
| :--- | :--- | :--- |
| **1. 主机列表（Hosts）** | 已配对主机卡片（名称、OS 图标、传输通道徽标 `Relay`/`LAN`、在线状态、活跃会话数、待审批徽标）、右上角扫码添加 | 下拉刷新连通性、左滑解绑/重命名、无主机时展示两步极简引导（安装 `pipid` → `pipid pair` 扫码） |
| **2. 会话列表（Sessions）** | 顶部「待审批 Plan / 待确认弹窗快捷栏」；活跃会话区（区分 `远程托管` / `终端同步` / `Worktree` 徽标与运行动效）；可折叠「历史 Pi 会话」区（支持一键续跑） | 右下角「新建任务」浮窗：选择白名单目录、可选「Plan-Only 安全模式」；同目录已有运行中会话时提示一键启用「独立 Git Worktree」 |
| **3. 流式对话页（Chat）** | 顶栏（项目名 + 连接状态 + **Context 占用进度条** + **模型/Thinking 胶囊** + **Diff Review 按钮** + 运行中红色中止按钮）；悬浮「Plan 待审批」横幅；消息流（用户 / Pi Markdown / 可折叠工具卡）；底部输入栏（支持空闲 `prompt`、运行中切换 `steer`/`follow_up` + **按住语音听写按钮**） | 33~50ms Delta Coalescer 节流合帧，严禁主线程掉帧或抢滚动条；收到 `extension_ui_request` 弹出原生确认/选择/输入弹窗；支持向上分页加载历史 |
| **4. 计划与代码审阅页（PlannotatorReview）** | 原生导航栏（Plan / Diff 标题、刷新、关闭）+ 定制 `WKWebView`（经 `pipi-review://{reviewId}/` `WKURLSchemeHandler` 走 E2EE 隧道加载原版 Plannotator 并注入移动端优化 CSS） | 无需 Proxy Cookie、无 SPA 子路径错位；审批提交（`plannotator.closed`）后触觉反馈并自动返回对话页 |
