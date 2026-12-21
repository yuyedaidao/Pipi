# M0-03 技术探针实测报告（Spike Findings）

> **实测日期**：2026-12-21  
> **实测环境**：macOS `darwin/arm64` · Go `1.27.5`（`/opt/homebrew/bin/go`）· Pi CLI `1.10.0`（`/Users/wyq/.local/bin/pi`）· Plannotator `0.29.24`（`/Users/wyq/.local/bin/plannotator` + `@plannotator/pi-extension`）

本报告记录编码前对 **Pi RPC** 与 **Plannotator 本地服务** 的真实抓包与源码核查结果，直接指导 `M1-05`（`PiRPCProvider`）与 `M1-06`（`PlannotatorAdapter`）的实现，避免基于猜测写代码导致返工。

---

## 1. Go 1.27.5 工具链核查（`M0-02`）

- Homebrew 已升级至 **`go version go1.27.5 darwin/arm64`**（位于 `/opt/homebrew/bin/go`）。
- **环境坑点提醒**：当前用户 Shell 的 `PATH` 中 `/Users/wyq/.gvm/gos/go1.25.0/bin` 排在 `/opt/homebrew/bin` 之前，导致终端直接敲 `go version` 仍会命中旧版 `1.25.0`。
- **应对策略**：
  - 建议在 `~/.zshrc` 调整 `PATH`（或用 `gvm` 卸载/切换 1.25.0），让默认 `go` 指向 `/opt/homebrew/bin/go`（1.27.5）；
  - 开发构建时可用 `PATH="/opt/homebrew/bin:$PATH" go version` 确认命中 `go1.27.5`。

---

## 2. Pi CLI `1.10.0` RPC 模式实测（指导 `M1-05`）

### 2.1 启动事件流（重要避坑）
执行 `/Users/wyq/.local/bin/pi --mode rpc --no-session` 并向 stdin 发送 `{"id":"req_state","type":"get_state"}\n` 后，实测 stdout 会先推送以下启动期事件：

```json
{"type":"extension_ui_request","id":"00e46cd9-a6ac-42dc-ae83-72fed5f151cd","method":"setStatus","statusKey":"usage","statusText":"checking"}
{"type":"extension_ui_request","id":"ad7a6c85-394b-4f1b-b48b-05b3df51b973","method":"setStatus","statusKey":"lsp"}
```

实测捕获到的启动期 `extension_ui_request.method` 包括：`notify`、`setStatus`、`setWidget`；此外还有 `entry_appended`。

> **关键设计约束（`M1-05` 必做）**：
> - `extension_ui_request` 并非全部需要用户弹窗响应！
> - **`PiRPCProvider` 必须按 `method` 分类**：
>   - **阻塞交互类**（`confirm`、`select`、`input`、`editor`）：转为 Pipi 协议 `session.ui_request` 推送至 iPhone 弹窗（离线则发脱敏 APNs），并将手机回传的 `session.ui_response` 写回 Pi stdin；
>   - **单向状态通知类**（`setStatus`、`setWidget`、`notify`）：**严禁弹窗或触发 APNs**，按需映射为轻量状态提示或静默忽略。

### 2.2 `get_state` 真实响应结构

```json
{
  "id": "req_state",
  "type": "response",
  "command": "get_state",
  "success": true,
  "data": {
    "model": {
      "id": "deepseek/deepseek-v4.1-flash-fast",
      "name": "DeepSeek V4.1 Flash Fast (latest)",
      "provider": "command-code",
      "reasoning": true,
      "contextWindow": 1000000
    },
    "thinkingLevel": "high",
    "isStreaming": false,
    "isCompacting": false,
    "steeringMode": "one-at-a-time",
    "followUpMode": "one-at-a-time",
    "sessionId": "01a297d7-078a-7342-a450-488830dd01e1",
    "autoCompactionEnabled": true,
    "messageCount": 0,
    "pendingMessageCount": 0
  }
}
```

- `data.model.id`、`data.model.contextWindow`、`data.thinkingLevel`、`data.isStreaming` 可直接用于填充 Pipi 的 `SessionSummary`。

---

## 3. Plannotator `0.29.24` 实测与 `@plannotator/pi-extension` 源码核查（指导 `M1-06`）

### 3.1 会话发现机制（`sessions --json`）
在 `PLANNOTATOR_BROWSER=none PLANNOTATOR_ORIGIN=pi` 下实测：
- 宿主机确认**不会弹出浏览器窗口**；
- `plannotator sessions --json` 返回真实数组结构（对应 `~/.plannotator/sessions/<pid>.json`）：

```json
[
  {
    "index": 1,
    "mode": "annotate",
    "target": "/tmp/pipi_spike_plan2.md",
    "url": "http://localhost:19441",
    "port": 19441,
    "pid": 31304,
    "project": "sparrow",
    "label": "annotate-pipi_spike_plan2.md",
    "startedAt": "2026-12-21T09:02:21.543Z"
  }
]
```

> **关键设计约束（`M1-06` 必做）**：
> - `sessions --json` 条目在独立 CLI / 某些模式下**不包含 `reviewId` 字段**。
> - `PlannotatorWatcher` 应优先读取条目自带的 `reviewId`（如有），若为空则按 **`pn-<pid>-<port>`** 稳定派生唯一 `reviewId`，并严格校验 `url` 解析出的 Host 为 `127.0.0.1` 或 `localhost`。

### 3.2 `GET /api/plan` 真实响应结构
在 `plan` 模式（`serverPlan.ts`）与 `annotate` 模式下均统一通过 `GET /api/plan` 拉取：

- **`plan` 模式关键字段**：`plan`（Markdown 原文）、`serverSession`（会话防错投令牌）、`planRevision`（可选修订版本号）、`approvalNotesSupported`（是否支持批准附带备注）、`origin`、`projectRoot`、`planPath`。
- **`annotate` 模式关键字段**：`plan`（Markdown 原文）、`mode: "annotate"`、`filePath`、`serverSession`、`gate`（布尔值，决定是否可 Approve）、`approvalNotesSupported`。

### 3.3 提交审批与反馈的真实路由差异（重大避坑！）

实测发现 **`plan` 模式与 `annotate` 模式的拒绝/反馈端点不同**（对 `annotate` 模式调用 `/api/deny` 会直接返回 `404 Not Found`！）：

| 场景模式 | 批准端点 | 拒绝 / 提交批注反馈端点 | 必需 / 推荐请求体字段 |
| :--- | :--- | :--- | :--- |
| **`mode == "plan"`**（Pi 原生计划审批，`serverPlan.ts`） | `POST /api/approve` | **`POST /api/deny`** | `serverSession`, `planRevision?`, `feedback?`, `answersOnly?` |
| **`mode == "annotate"`**（`plannotator annotate --gate`） | `POST /api/approve` | **`POST /api/feedback`** | `serverSession`, `feedback`, `annotations?` |

实测结果：
- `annotate --gate` 下 `POST /api/approve`（`{"feedback":"LGTM，补充边界测试"}`）→ `HTTP 200 OK {"ok":true}`，CLI stdout 输出：`{"decision":"approved","feedback":"LGTM，补充边界测试","annotationCount":0,"target":"..."}`。
- `annotate --gate` 下 `POST /api/feedback`（`{"feedback":"测试段落批注反馈","annotations":[]}`）→ `HTTP 200 OK {"ok":true}`。

### 3.4 并发修订与会话防错投保护（HTTP `409`）
源码 `serverPlan.ts` 会在 `POST /api/approve` 和 `POST /api/deny` 校验两项乐观锁：
1. `serverSession` 不匹配 → 返回 `HTTP 409`（防止旧页面/旧缓存误提交到重开的端口会话）。
2. `planRevision` 过期（Pi 在审阅期间更新了计划修订版）→ 返回 `HTTP 409`（防止用户批准的不是最新计划）。

> **关键设计约束（`M1-06` 必做）**：
> - `pipid` 的 `PlannotatorAdapter` 在处理 `review.fetch` 时，将 `GET /api/plan` 返回的 `mode`、`serverSession`、`planRevision` 缓存到该 `reviewId` 上下文中；
> - 处理 `review.approve` / `review.deny` 时自动附带 `serverSession` 与 `planRevision`，并按 `mode` 自动路由到 `/api/deny`（`plan` 模式）或 `/api/feedback`（`annotate` 模式）；
> - 若上游返回 `HTTP 409`，映射为 Pipi 标准错误码 **`REVIEW_STALE`**，提示 iOS 自动重新执行 `review.fetch` 刷新最新计划正文。
