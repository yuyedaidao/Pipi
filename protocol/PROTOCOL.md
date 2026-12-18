# Pipi 跨端通信协议规范（v1）

> 本文档是 **Go Daemon (`pipid`)**、**TypeScript Pi Extension (`pi-extension`)** 与 **iOS App (`Pipi` / `com.wyq.pipi`)** 三端通信的单一事实源（Single Source of Truth）。任何字段变更必须先更新本文档再同步各端代码。

---

## 1. 传输与基础约定

- **协议版本**：`v = 1`（所有 HTTP 路径前缀为 `/api/v1`，WebSocket 信封均携带 `"v": 1`）。
- **编码格式**：UTF-8 JSON（HTTP Content-Type 固定为 `application/json; charset=utf-8`）。
- **时间戳**：毫秒级 Unix 时间戳（Int64，字段名统一使用 `ts` 或 `*At`）。
- **ID 规范**：
  - `hostId`：宿主机唯一 UUID（首次运行 `pipid` 生成并持久化）。
  - `deviceId`：已配对 iOS 设备唯一 UUID。
  - `sessionId`：会话唯一标识（前缀 `sess_`）。
  - `reviewId`：直接使用 Plannotator 原生标识（例如 `pn-xxxx`），不做二次改名。

---

## 2. 配对与鉴权协议

### 2.1 扫码配对二维码载荷
宿主机运行 `pipid pair` 在终端输出以下 JSON 的二维码：

```json
{
  "v": 1,
  "hostId": "9a1f2b3c-...",
  "hostName": "MacBook-Pro",
  "os": "darwin",
  "baseUrl": "https://macbook-pro.tail1234.ts.net:8443",
  "pairCode": "64位十六进制一次性随机码",
  "expiresAt": 1797600300000
}
```

### 2.2 兑换长期 Bearer Token
**Request**：`POST /api/v1/pair/exchange`（无需 Authorization 头，单次有效，超时或尝试失败 3 次即作废）

```json
{
  "pairCode": "64位十六进制一次性随机码",
  "deviceId": "ios-device-uuid",
  "deviceName": "iPhone 16 Pro",
  "bundleId": "com.wyq.pipi"
}
```

**Response (`200 OK`)**：

```json
{
  "token": "pipi_live_xxx...",
  "host": {
    "hostId": "9a1f2b3c-...",
    "hostName": "MacBook-Pro",
    "os": "darwin",
    "arch": "arm64",
    "daemonVersion": "0.1.0",
    "allowedRoots": ["/Users/wyq/Work/Project"]
  }
}
```

> 安全约束：宿主机仅保存 `SHA-256(token)`，不落盘明文；iOS 端必须存入 Keychain。

### 2.3 常规 API / WebSocket 鉴权
- 所有 `/api/v1/*`（除 `/pair/exchange`、`/healthz`）及 `/ws/v1` 请求必须携带请求头：
  ```http
  Authorization: Bearer <token>
  ```
- 鉴权失败统一返回 `401 Unauthorized`：
  ```json
  { "error": { "code": "UNAUTHORIZED", "message": "invalid or revoked token" } }
  ```

### 2.4 Plannotator 代理短期 Cookie 交换
为避免把长期 `Bearer Token` 暴露给 `WKWebView` 内的页面脚本，打开 Plannotator 前需换取专用代理 Cookie：

- **Request**：`POST /api/v1/proxy-session`（需 Bearer Token）
  ```json
  { "reviewId": "pn-abc123" }
  ```
- **Response (`200 OK`)**：
  - Response Header 设置：`Set-Cookie: pipi_proxy=<short_lived_jwt>; Path=/proxy/plannotator/pn-abc123/; HttpOnly; SameSite=Strict; Max-Age=1800`
  - Response Body：
    ```json
    {
      "reviewId": "pn-abc123",
      "proxyUrl": "/proxy/plannotator/pn-abc123/",
      "expiresAt": 1797601800000
    }
    ```

---

## 3. WebSocket 控制面协议（`GET /ws/v1`）

### 3.1 统一消息信封

```json
{
  "v": 1,
  "id": "msg_01J9...",
  "type": "session.prompt",
  "sessionId": "sess_abc123",
  "ts": 1797600000000,
  "payload": {}
}
```

- `id`：请求消息唯一 ID；当服务端返回对应的 `ack` 或 `error` 时，在 `payload.replyTo` 中回传该 `id`。
- `sessionId`：仅会话级消息携带，全局消息可省略。
- **心跳保活**：每 `20s` 由客户端发送 `ping`（或 WebSocket 协议层 Ping 帧），连续 `60s` 无响应视为断线触发指数退避重连。

---

### 3.2 客户端指令（iOS → `pipid`）

| `type` | 说明 | `payload` 示例 |
| :--- | :--- | :--- |
| `host.hello` | 建连后首包握手，上报客户端信息 | `{"deviceId":"...","appVersion":"0.1.0","platform":"ios"}` |
| `device.register_apns` | 注册/刷新 APNs Token | `{"deviceId":"...","deviceToken":"hex...","bundleId":"com.wyq.pipi","apnsEnv":"sandbox"}` |
| `session.list` | 拉取全部会话与当前活跃 Plannotator 列表 | `{}` |
| `session.create` | 在白名单目录下新建 `pi --mode rpc` 托管会话 | `{"cwd":"/Users/wyq/Work/Project/2026/Pipi","title":"可选标题"}` |
| `session.attach` | 订阅某会话事件并按 `lastSeq` 增量补帧 | `{"lastSeq":42}` |
| `session.detach` | 取消订阅某会话实时流（离开聊天页时调用） | `{}` |
| `session.prompt` | 会话空闲时发送新一轮用户指令 | `{"text":"先梳理模块依赖并输出计划"}` |
| `session.steer` | 会话执行中插话纠偏 | `{"text":"不要改 A 文件，先聚焦 B 模块"}` |
| `session.abort` | 立即中止当前 Agent 生成或工具执行 | `{}` |
| `session.close` | 终止并回收一个 `rpc` 托管会话 | `{}` |

---

### 3.3 服务端事件（`pipid` → iOS）

#### A. 全局与响应事件

| `type` | 说明 | `payload` 结构 |
| :--- | :--- | :--- |
| `ack` | 指令接收确认 | `{"replyTo":"msg_...","data":{...}}` |
| `error` | 错误通知 | `{"replyTo":"msg_...","code":"CWD_NOT_ALLOWED","message":"..."}` |
| `host.status` | 主机在线状态与配置摘要 | `{"hostId":"...","hostName":"...","allowedRoots":[...],"piAvailable":true,"plannotatorAvailable":true}` |
| `session.snapshot` | `session.list` 返回或状态全量对齐 | `{"sessions":[SessionSummary],"reviews":[PlannotatorSession]}` |
| `session.updated` | 单个会话状态变更（创建/运行中/空闲/结束） | `SessionSummary` |

`SessionSummary` 结构：
```json
{
  "sessionId": "sess_abc123",
  "source": "rpc",
  "cwd": "/Users/wyq/Work/Project/2026/Pipi",
  "projectName": "Pipi",
  "title": "梳理架构并生成计划",
  "state": "running",
  "latestSeq": 128,
  "pendingReviewId": "pn-abc123",
  "updatedAt": 1797600123000
}
```
- `source` 枚举：`"rpc"`（手机托管新建）| `"terminal"`（本机终端 Extension 接管）。
- `state` 枚举：`"idle"` | `"running"` | `"waiting_review"` | `"error"` | `"closed"`。

#### B. 标准化会话事件流（`type: "session.event"`）

无论是 `pi --mode rpc` 还是终端 `pi-extension`，`pipid` 都会将其规范化为以下统一事件格式：

```json
{
  "v": 1,
  "id": "evt_...",
  "type": "session.event",
  "sessionId": "sess_abc123",
  "ts": 1797600123456,
  "payload": {
    "seq": 129,
    "kind": "text_delta",
    "turnId": "turn_01",
    "data": { "delta": "接下来我们分析..." }
  }
}
```

`payload.kind` 枚举定义：
- `user_message`：`{"text": "..."}`（用于多端同步或终端输入回显）
- `turn_start`：`{}`
- `thinking_delta`：`{"delta": "..."}`
- `text_delta`：`{"delta": "..."}`
- `tool_start`：`{"toolCallId": "...", "name": "bash", "summary": "go test ./..."}`
- `tool_output`：`{"toolCallId": "...", "chunk": "..."}`（高频输出做截断与限流）
- `tool_end`：`{"toolCallId": "...", "ok": true, "durationMs": 420, "preview": "..."}`
- `turn_end`：`{"stopReason": "end_turn" | "aborted" | "error"}`
- `agent_error`：`{"message": "..."}`

#### C. Plannotator 生命周期事件

1. `plannotator.opened`：
```json
{
  "reviewId": "pn-abc123",
  "mode": "plan",
  "target": "/Users/wyq/Work/Project/2026/Pipi/plan.md",
  "sessionId": "sess_abc123",
  "proxyPath": "/proxy/plannotator/pn-abc123/",
  "openedAt": 1797600150000
}
```
- `mode` 枚举：`"plan"` | `"review"` | `"annotate"` | `"inbox"` | `"unknown"`。
- `sessionId`：若成功关联到某个 Pi 会话则填充，否则为 `null`（主机全局待审）。

2. `plannotator.closed`：
```json
{
  "reviewId": "pn-abc123",
  "sessionId": "sess_abc123",
  "closedAt": 1797600240000
}
```

---

## 4. 本机终端 Bridge 协议（`pi-extension` ↔ `pipid`）

仅绑定本机 `127.0.0.1:<bridgePort>`（默认 `19480`，可配置），绝不暴露给外部网卡：
- **本地鉴权**：`pipid` 启动时在 `~/.config/pipi/bridge.secret`（权限 `0600`）写入本次运行的随机密钥，`pi-extension` 读取并附带在 `X-Pipi-Bridge-Secret` 请求头。
- **扩展上报事件（Extension → `pipid`）**：
  - `bridge.register`：`{"pid": 12345, "cwd": "...", "title": "..."}` → 返回分配的 `sessionId`。
  - `bridge.event`：上报标准化后的 `session.event`（与第 3.3 B 节结构完全一致）。
  - `bridge.unregister`：终端 Pi 退出时主动注销。
- **远程指令下发（`pipid` → Extension）**：
  - `bridge.command`：`{"action": "prompt" | "steer" | "abort", "text": "..."}`。

---

## 5. Plannotator 反向代理规范

- **统一路径格式**：`/proxy/plannotator/{reviewId}/{rest...}`
- **鉴权方式**：验证第 2.4 节签发的 `pipi_proxy` Cookie（或 `Authorization: Bearer` 头）。
- **转发规则**：
  1. 校验 `{reviewId}` 存在于 `Plannotator Watcher` 当前活跃映射表中，且目标地址严格属于 `127.0.0.1` / `localhost`；否则返回 `404 Not Found`。
  2. 剥离 `/proxy/plannotator/{reviewId}` 前缀后转发给目标本地服务；若目标返回的 `Location` 重定向头为相对根路径（如 `/...`），重写补全前缀 `/proxy/plannotator/{reviewId}/...`。
  3. 对 `text/event-stream`（SSE）与 `Upgrade: websocket` 响应禁用缓冲，确保实时推送。

---

## 6. Apple APNs 推送与 DeepLink 规范

### 6.1 APNs JSON Payload（Bundle ID：`com.wyq.pipi`）

```json
{
  "aps": {
    "alert": {
      "title": "Plan 待审批 · MacBook-Pro",
      "subtitle": "Pipi",
      "body": "计划已生成，点击查看并进行审批或批注"
    },
    "sound": "default",
    "interruption-level": "time-sensitive",
    "thread-id": "pipi-9a1f2b3c-sess_abc123"
  },
  "pipi": {
    "v": 1,
    "event": "plannotator_opened",
    "hostId": "9a1f2b3c-...",
    "sessionId": "sess_abc123",
    "reviewId": "pn-abc123",
    "deepLink": "pipi://review/9a1f2b3c-.../pn-abc123"
  }
}
```

### 6.2 iOS DeepLink 路由表（URL Scheme：`pipi://`）

| DeepLink 格式 | 目标页面 | 行为 |
| :--- | :--- | :--- |
| `pipi://review/{hostId}/{reviewId}` | `PlannotatorReviewView` | 自动定位主机、确保连接后直接打开指定 Plannotator 审批页 |
| `pipi://session/{hostId}/{sessionId}` | `SessionDetailView` | 自动定位主机并打开对应会话流式对话页 |
| `pipi://pair?data={base64url}` | `PairConfirmView` | 预留支持系统相机扫通用链接拉起配对确认页 |

---

## 7. 标准错误码（`error.code`）

| 错误码 | 含义 | 客户端建议处理 |
| :--- | :--- | :--- |
| `UNAUTHORIZED` | Token 无效或已吊销 | 提示重新扫码配对 |
| `PAIR_CODE_INVALID` | 配对码过期或已使用 | 提示宿主机重新运行 `pipid pair` |
| `CWD_NOT_ALLOWED` | 目标目录不在 `allowed_roots` 白名单内 | 弹窗提示并刷新允许目录列表 |
| `SESSION_NOT_FOUND` | 会话不存在或已关闭 | 从本地列表标记归档/刷新快照 |
| `SESSION_BUSY` | 会话正在运行中收到 `prompt` | 提示改用 `steer` 插话或先 `abort` |
| `PI_START_FAILED` | 启动 `/Users/wyq/.local/bin/pi` 失败 | 展示具体错误并引导运行 `pipid doctor` |
| `REVIEW_NOT_FOUND` | Plannotator 会话已关闭或不存在 | 自动关闭审批页并返回对话流 |
| `SNAPSHOT_REQUIRED` | 断线过久，`lastSeq` 超出缓冲区 | 主动重新拉取完整会话状态 |
