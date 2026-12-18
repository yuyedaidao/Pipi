# Pipi

> 基于 **Pi Coding Agent** 与 **Plannotator** 的跨平台远程控制系统，让你随时随地用 **iPhone 原生 App** 驱动远程电脑（macOS / Linux）工作，并在手机上顺畅查看计划、添加轻量批注与完成审批。

---

## 核心定位

- **零中转服务器**：通过 Tailscale 私有组网直连远程主机，Go Daemon 使用 `.p8` 密钥直连 Apple APNs，无需部署和维护第三方中转后端。
- **跨平台单文件宿主机守护进程（`pipid`）**：基于 Go 编写，支持 macOS 与 Linux 交叉编译，一台 iPhone 可同时纳管多台电脑/开发机。
- **双模式会话融合**：既可以从手机远程新建托管任务（`pi --mode rpc`），也可以通过轻量 Pi Extension 无缝接管电脑终端里已经开启的 Pi 会话。
- **不重造轮子的 Plannotator 移动体验**：由 `pipid` 透明反向代理本地 Plannotator 审批服务，iOS 端通过定制 `WKWebView` + 移动端精简样式，聚焦「看清计划 → 轻量批注 → 一键审批」。

---

## 系统概览

```mermaid
flowchart LR
    iPhone["Pipi iOS App<br/>(SwiftUI + 定制 WKWebView)"]
    APNs["Apple APNs"]
    Daemon["pipid (Go 跨平台 Daemon)<br/>WS Hub / Plannotator 反代 / APNs 直推"]
    PiRPC["pi --mode rpc<br/>(手机新建的托管任务)"]
    PiTerm["终端 pi + TS Extension<br/>(工位已有会话同步)"]
    Plan["Plannotator 本地服务<br/>(127.0.0.1:随机端口)"]

    iPhone <-->|"Tailscale 加密直连 (WS + HTTPS)"| Daemon
    Daemon <-->|"stdin/stdout JSONL"| PiRPC
    Daemon <-->|"Loopback Bridge"| PiTerm
    Daemon <-->|"sessions 监听 + HTTP/SSE 反代"| Plan
    Daemon -->|"ES256 .p8 直推"| APNs
    APNs -->|"锁屏唤醒 + pipi:// DeepLink"| iPhone
```

---

## 仓库规划结构

> 当前处于 **Phase 0 文档建设阶段**，已完成架构、PRD、通信协议与环境配置文档沉淀，业务代码将在评审确认后按阶段逐步落地。

```text
/Users/wyq/Work/Project/2026/Pipi/
├── README.md                    # 项目总览与文档导航（本文件）
├── docs/
│   ├── prd.md                   # 产品需求文档（MVP 范围、用户故事、iOS 核心页面规范）
│   ├── architecture.md          # 详细架构设计（ADR、模块职责、安全红线、反代与推送设计）
│   ├── roadmap.md               # Phase 0 ~ Phase 5 分阶段实施计划与验收清单
│   ├── setup-tailscale.md       # Tailscale 零基础安装、组网与安全绑定指南
│   └── setup-apns.md            # Apple APNs (.p8) 配置指南（Bundle ID: com.wyq.pipi）
├── protocol/
│   └── PROTOCOL.md              # 跨端通信协议规范 v1（WS 信封、指令/事件集、反代、DeepLink）
├── daemon/                      # [待实施] Go 跨平台守护进程 (pipid)
├── pi-extension/                # [待实施] 轻量 TypeScript Pi Extension（终端会话同步）
└── ios-app/                     # [待实施] 原生 iOS App（Swift 6 + SwiftUI, com.wyq.pipi）
```

---

## 文档导航

| 文档 | 内容说明 | 阅读对象 |
| :--- | :--- | :--- |
| [docs/prd.md](docs/prd.md) | 产品目标、核心工作流、MVP 边界、iOS 关键页面与交互定义 | 产品设计 / iOS 开发 |
| [docs/architecture.md](docs/architecture.md) | 架构决策（ADR）、模块拆分、Pi RPC/Bridge 机制、Plannotator 反代、安全边界 | 全栈架构 / Go / iOS |
| [protocol/PROTOCOL.md](protocol/PROTOCOL.md) | WebSocket 协议、配对鉴权、事件补帧、Plannotator 反代路由、APNs Payload 契约 | Go / TS / Swift 联调基准 |
| [docs/roadmap.md](docs/roadmap.md) | 分 6 个阶段（Phase 0 ~ 5）的交付物、测试策略与真机验收标准 | 项目推进与排期 |
| [docs/setup-tailscale.md](docs/setup-tailscale.md) | Mac、iPhone 与 Linux 安装登录 Tailscale 及打通内网穿透的实操手册 | 首次部署必读 |
| [docs/setup-apns.md](docs/setup-apns.md) | 为 `com.wyq.pipi` 申请 `.p8` Auth Key 并在 `pipid` 中启用直推的实操手册 | Phase 3 推送配置必读 |

---

## 宿主机基准环境（已核对）

| 组件 | 当前环境 | 用途 |
| :--- | :--- | :--- |
| Pi CLI | `/Users/wyq/.local/bin/pi` | 核心 Agent 执行引擎（`--mode rpc` / 终端交互） |
| Plannotator | `/Users/wyq/.local/bin/plannotator` (`0.29.24`) | 本地计划/代码批注与审批服务 |
| Go | `1.25.0 (darwin/arm64)` | 构建跨平台 `pipid` |
| Node.js | `v26.13.0` | 构建 `pi-extension` |
| Xcode | `27.2 (Build 27B52)` | 构建原生 iOS App（Bundle ID: `com.wyq.pipi`） |
| Tailscale | 待安装/登录（见 `docs/setup-tailscale.md`） | 手机与远程主机间的安全加密隧道 |
