# Pipi 跨端通信协议规范（v1）

> 本文档是 **Go 零知识中继（`pipi-relay`）**、**Go 宿主机守护进程（`pipid`）**、**TypeScript Pi Extension（`pi-extension`）** 与 **原生 iOS App（`Pipi` / `com.wyq.pipi`）** 四端通信的单一事实源（Single Source of Truth）。任何字段变更必须先更新本文档再同步各端代码。

---

## 1. 传输分层与基础约定

Pipi 通信分为两层，以确保无论经过中继还是直连，所有业务数据始终保持**端到端加密（E2EE）**：
- **外层路由信封（Transport Envelope）**：用于 `pipi-relay`（WSS 443）或局域网/Tailscale 直连通道路由，仅含 `from`、`to`、`kind`、`nonce` 与 `ciphertext`，**绝不含业务明文**。
- **内层业务信封（E2EE Inner Payload）**：仅在 `pipid` 与 iOS App 两端加解密，包含所有控制指令、会话事件与 Plannotator HTTP/SSE 隧道帧。

基础规范：
- **协议版本**：`v = 1`（中继 HTTP 路径前缀 `/v1`，内层业务信封均携带 `"v": 1`）。
- **编码格式**：UTF-8 JSON；二进制/密文字段统一采用 **Base64URL（无 padding）** 编码。
- **时间戳**：毫秒级 Unix 时间戳（Int64，字段名统一使用 `ts` 或 `*At`）。
- **ID 规范**：
  - `hostId`：宿主机唯一 UUID（首次运行 `pipid` 生成并持久化）。
  - `deviceId`：已配对 iOS 设备唯一 UUID。
  - `sessionId`：会话唯一标识（前缀 `sess_`）。
  - `reviewId`：直接使用 Plannotator 原生标识（如 `pn-xxxx`），不做二次改名。
  - `requestId`：双向 UI 交互请求唯一标识（前缀 `ui_`）。
  - `streamId`：Plannotator E2EE HTTP/SSE 隧道流标识（前缀 `tun_`）。

---

## 2. E2EE 密钥派生、配对与鉴权协议

### 2.1 扫码配对二维码载荷
宿主机运行 `pipid pair` 向 `pipi-relay` 申请 5 分钟一次性配对槽位后，在终端打印以下 JSON 的二维码：

```json
{
  "v": 1,
  "hostId": "9a1f2b3c-...",
  "hostName": "MacBook-Pro",
  "os": "darwin",
  "relayUrl": "https://relay.pipi.example.com",
  "directUrl": null,
  "hostPubKey": "<base64url(32B X25519 static public key)>",
  "pairCode": "<64位十六进制 256-bit 一次性随机码>",
  "expiresAt": 1797600300000
}
```
> 若用户选择直连模式（局域网/Tailscale），`directUrl` 填充直连地址，`relayUrl` 可选为 `null`。

### 2.2 经中继完成 E2EE 配对握手
1. **iOS 提交配对包**：`POST {relayUrl}/v1/pair/claim`（5 分钟内单次有效，尝试失败 3 次销毁）：
   ```json
   {
     "hostId": "9a1f2b3c-...",
     "pairCodeHash": "<hex(SHA-256(pairCode))>",
     "deviceId": "ios-device-uuid",
     "deviceName": "iPhone 16 Pro",
     "bundleId": "com.wyq.pipi",
     "devicePubKey": "<base64url(32B X25519 device public key)>",
     "proof": "<base64url(HMAC-SHA256(pairCode, hostId || deviceId || devicePubKey))>"
   }
   ```
2. **宿主机校验与密钥派生**：
   - `pipi-relay` 核对 `pairCodeHash` 并转发给在线等待的 `pipid`。
   - `pipid` 用明文 `pairCode` 校验 `proof`，验证通过后在本地 SQLite 持久化 `(deviceId, devicePubKey)`，向 `pipi-relay` 确认签发该设备的中继接入令牌 `relayDeviceToken`（中继仅存 SHA-256 哈希）。
   - **两端独立派生 E2EE 对称密钥（永不经网络传输）**：
     ```text
     sharedSecret = X25519(localPrivKey, peerPubKey)
     key_c2h      = HKDF-SHA256(ikm=sharedSecret, salt=pairCode, info="pipi-e2ee-v1-c2h", len=32)
     key_h2c      = HKDF-SHA256(ikm=sharedSecret, salt=pairCode, info="pipi-e2ee-v1-h2c", len=32)
     ```
   - iOS 端将 `devicePrivKey`、`key_c2h`、`key_h2c`、`relayDeviceToken` 写入 Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，保障锁屏后台快捷审批可用）。

### 2.3 E2EE 外层帧格式（`pipi-relay` 盲转发）
所有经由 `GET {relayUrl}/v1/ws`（请求头携带 `Authorization: Bearer <relayToken>`）或可选直连通道传输的业务帧均采用以下外层格式：

```json
{
  "v": 1,
  "kind": "e2ee",
  "from": "ios-device-uuid",
  "to": "9a1f2b3c-...",
  "epoch": 1,
  "counter": 42,
  "ciphertext": "<base64url(AES-256-GCM(key, nonce, plaintext, aad))>"
}
```
- **Nonce（12 字节）**：`uint32_be(epoch) || uint64_be(counter)`；单向严格递增，接收端校验 `counter > lastCounter`（或滑动窗口防乱序重放），拒绝旧 Nonce 防止重放攻击。
- **AAD（附加认证数据）**：UTF-8 编码的 `"pipi:v1:" + kind + ":" + from + ":" + to`，防止中继篡改路由目标或信封类型。
- **单包后台短连接（供锁屏快捷审批）**：`POST {relayUrl}/v1/relay/rpc`（携带 `Authorization: Bearer <relayDeviceToken>`），请求体为一条 `kind: "e2ee"` 外层帧，中继路由给在线 `pipid` 并等待超时（默认 `8s`）内返回的对应加密响应帧。

---

## 3. 内层控制面协议（E2EE 解密后的 JSON 信封）

### 3.1 统一内层消息信封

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

- `id`：请求消息唯一 ID；服务端返回 `ack` 或 `error` 时通过 `payload.replyTo` 关联。
- `sessionId`：仅会话级消息携带，全局消息可省略。
- **心跳保活**：外层每 `20s` 发送协议层 Ping/Pong，连续 `60s` 无响应视为断线触发指数退避重连。

---

### 3.2 客户端指令（iOS → `pipid`）

| `type` | 说明 | `payload` 示例 |
| :--- | :--- | :--- |
| `host.hello` | 建连后首包握手，上报客户端版本与能力 | `{"deviceId":"...","appVersion":"0.1.0","platform":"ios"}` |
| `session.list` | 拉取全部活跃会话与待审批 Plannotator 列表 | `{}` |
| `session.history` | 分页拉取宿主机 Pi 原生 JSONL 历史会话索引 | `{"cwd":"/Users/wyq/Work/Project/2026/Pipi","limit":20,"cursor":null}` |
| `session.create` | 新建或续跑 `pi --mode rpc` 托管会话 | `{"cwd":"/Users/wyq/Work/Project/2026/Pipi","title":"可选","mode":"normal","worktree":{"enabled":false,"branch":null},"resumeSessionPath":null,"forceConcurrent":false}` |
| `session.attach` | 订阅会话实时流并按 `lastSeq` 增量补帧 | `{"lastSeq":42}` |
| `session.detach` | 取消订阅某会话实时流 | `{}` |
| `session.get_events` | 分页拉取历史标准化事件（避免大历史打爆 WS） | `{"beforeSeq":120,"limit":50}` |
| `session.prompt` | 会话空闲时发送新一轮指令（预留 V1.1 `attachments`） | `{"text":"先梳理并发风险并出计划","attachments":[]}` |
| `session.steer` | 执行中**立即插话纠偏**（当前工具结束后打断） | `{"text":"先别改 A 文件，聚焦 B 模块"}` |
| `session.follow_up` | 执行中**排队追问**（等当前整轮彻底跑完后自动投递） | `{"text":"改完后顺便跑一遍单测"}` |
| `session.abort` | 立即中止当前 Agent 生成或工具执行 | `{}` |
| `session.ui_response` | 回复 `session.ui_request` 双向扩展弹窗 | `{"requestId":"ui_01","cancelled":false,"value":true}` |
| `session.set_model` | 切换当前会话模型 | `{"provider":"anthropic","modelId":"claude-sonnet-4-5"}` |
| `session.set_thinking_level` | 切换思考深度档位 | `{"level":"high"}` |
| `session.compact` | 触发会话上下文压缩（`/compact`） | `{"customInstructions":null}` |
| `session.open_diff_review` | 在目标会话目录无头触发 `plannotator review` 看 Git Diff | `{"target":"working_tree"}` |
| `session.close` | 终止并回收一个 `rpc` 托管会话（可选清理 Worktree） | `{"cleanupWorktree":false}` |
| `review.approve` | 快捷批准指定 Plannotator 评审（锁屏按钮专用） | `{"reviewId":"pn-abc123"}` |

> `session.create.mode` 枚举：`"normal"`（默认）| `"plan_only"`（仅规划安全模式，限制高危写操作与破坏性命令）。
> `session.prompt.attachments`（V1 协议预留，Phase 5/V1.1 客户端启用）：`[{"id":"att_01","mimeType":"image/png","filename":"bug.png"}]`。

---

### 3.3 服务端事件（`pipid` → iOS）

#### A. 全局与响应事件

| `type` | 说明 | `payload` 结构 |
| :--- | :--- | :--- |
| `ack` | 指令接收确认 | `{"replyTo":"msg_...","data":{...}}` |
| `error` | 错误通知 | `{"replyTo":"msg_...","code":"CWD_CONCURRENT_ACTIVE","message":"...","details":{...}}` |
| `host.status` | 主机在线状态、白名单目录与能力摘要 | `{"hostId":"...","hostName":"...","allowedRoots":[...],"providers":["pi-rpc","pi-bridge"],"plannotatorAvailable":true,"sleepPrevented":false}` |
| `session.snapshot` | `session.list` 返回全量状态对齐 | `{"sessions":[SessionSummary],"reviews":[PlannotatorSession]}` |
| `session.history_page` | `session.history` 返回的 Pi 历史会话树列表 | `{"items":[HistorySessionItem],"nextCursor":"..."}` |
| `session.events_page` | `session.get_events` 返回的分页事件数组 | `{"events":[SessionEventPayload],"hasMore":true,"earliestSeq":71}` |
| `session.updated` | 单个会话状态/用量/模型变更 | `SessionSummary` |

`SessionSummary` 结构：
```json
{
  "sessionId": "sess_abc123",
  "provider": "pi-rpc",
  "source": "rpc",
  "mode": "normal",
  "cwd": "/Users/wyq/Work/Project/2026/Pipi",
  "worktreePath": null,
  "projectName": "Pipi",
  "title": "梳理架构并生成计划",
  "state": "running",
  "model": "claude-sonnet-4-5",
  "thinkingLevel": "medium",
  "usage": {
    "contextTokens": 42000,
    "contextWindow": 200000,
    "percent": 21.0
  },
  "latestSeq": 128,
  "pendingReviewId": "pn-abc123",
  "pendingUIRequestId": null,
  "updatedAt": 1797600123000
}
```
- `source` 枚举：`"rpc"`（手机托管新建/续跑）| `"terminal"`（本机终端 Extension 接管）。
- `state` 枚举：`"idle"` | `"running"` | `"waiting_review"` | `"waiting_ui"` | `"error"` | `"closed"`。

#### B. 标准化会话事件流（`type: "session.event"`）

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
- `user_message`：`{"text": "...", "delivery": "prompt" | "steer" | "follow_up"}`
- `turn_start`：`{}`
- `thinking_delta`：`{"delta": "..."}`
- `text_delta`：`{"delta": "..."}`
- `tool_start`：`{"toolCallId": "...", "name": "bash", "summary": "go test ./..."}`
- `tool_output`：`{"toolCallId": "...", "chunk": "..."}`（高频输出截断限流）
- `tool_end`：`{"toolCallId": "...", "ok": true, "durationMs": 420, "preview": "..."}`
- `turn_end`：`{"stopReason": "end_turn" | "aborted" | "error", "usage": {...}}`
- `agent_error`：`{"message": "..."}`

#### C. 双向 UI 交互请求（`type: "session.ui_request"`，防远程死锁）

当 Pi 扩展通过 RPC 发起 `extension_ui_request` 时，`pipid` 立即转发该事件：
```json
{
  "v": 1,
  "id": "evt_ui_01",
  "type": "session.ui_request",
  "sessionId": "sess_abc123",
  "ts": 1797600130000,
  "payload": {
    "requestId": "ui_01",
    "kind": "confirm",
    "title": "确认执行数据库迁移",
    "message": "将对本地 SQLite 执行 schema v2 迁移，是否继续？",
    "options": [],
    "defaultValue": null,
    "timeoutMs": 300000
  }
}
```
- `kind` 枚举：`"confirm"`（返回 `bool`）| `"select"`（从 `options: [{"id","label","description"}]` 选一项）| `"input"`（返回用户输入字符串）。
- 若手机未在线，`pipid` 立即通过 `pipi-relay` 发送脱敏推送提醒用户上线处理。

#### D. Plannotator 生命周期事件

1. `plannotator.opened`：
```json
{
  "reviewId": "pn-abc123",
  "mode": "plan",
  "target": "/Users/wyq/Work/Project/2026/Pipi/plan.md",
  "sessionId": "sess_abc123",
  "schemeUrl": "pipi-review://pn-abc123/",
  "openedAt": 1797600150000
}
```
- `mode` 枚举：`"plan"` | `"review"` | `"annotate"` | `"inbox"` | `"unknown"`。

2. `plannotator.closed`：
```json
{
  "reviewId": "pn-abc123",
  "sessionId": "sess_abc123",
  "closedAt": 1797600240000
}
```

---

## 4. Plannotator E2EE HTTP/SSE 隧道协议（`WKURLSchemeHandler`）

iOS `PlannotatorReviewView` 注册自定义 Scheme `pipi-review://{reviewId}/`，所有 HTTP 与 SSE 请求封装为以下内层 E2EE 消息，由 `pipid` 校验 `reviewId` 白名单后仅向 `127.0.0.1:<plannotatorPort>` 本地转发（彻底防 SSRF、零 SPA 根路径错位、全程端到端加密）：

| `type` | 方向 | `payload` 结构 |
| :--- | :--- | :--- |
| `tunnel.http_req` | iOS → `pipid` | `{"streamId":"tun_01","reviewId":"pn-abc123","method":"GET","path":"/api/plan","headers":{"Accept":"application/json"},"bodyBase64":""}` |
| `tunnel.http_res` | `pipid` → iOS | `{"streamId":"tun_01","status":200,"headers":{"Content-Type":"application/json"},"bodyBase64":"...","isStream":false}` |
| `tunnel.sse_chunk` | `pipid` → iOS | `{"streamId":"tun_01","chunkBase64":"...","eof":false}`（当响应为 `text/event-stream` 且 `isStream: true` 时连续流式回传） |
| `tunnel.cancel` | iOS → `pipid` | `{"streamId":"tun_01"}`（页面关闭或 `WKURLSchemeTask` 取消时释放宿主机本地连接） |

---

## 5. 本机终端 Bridge 协议（`pi-extension` ↔ `pipid`）

仅绑定本机 `127.0.0.1:<bridgePort>`（默认 `19480`，可配置），绝不暴露给外部网卡：
- **本地鉴权**：`pipid` 启动时写入 `~/.config/pipi/bridge.secret`（权限 `0600`），`pi-extension` 附带 `X-Pipi-Bridge-Secret` 请求头；连接断开时采用指数退避静默重连。
- **扩展上报事件（Extension → `pipid`）**：
  - `bridge.register`：`{"clientSessionKey":"sha256(sessionFilePath)","pid":12345,"cwd":"...","title":"..."}` → 幂等返回分配的 `sessionId`（`pipid` 重启后不产生重复会话）。
  - `bridge.event`：上报标准化 `session.event` 与 `session.ui_request`。
  - `bridge.unregister`：终端 Pi 退出时注销。
- **远程指令下发（`pipid` → Extension）**：
  - `bridge.command`：`{"action":"prompt"|"steer"|"follow_up"|"abort"|"ui_response","text":"...","uiResponse":{...}}`。

---

## 6. 集中 APNs 推送与 DeepLink 规范（`pipi-relay` → Apple APNs）

### 6.1 设备 APNs 注册（iOS → `pipi-relay`）
`POST {relayUrl}/v1/push/register`（携带 `Authorization: Bearer <relayDeviceToken>`）：
```json
{
  "deviceId": "ios-device-uuid",
  "deviceToken": "<hex APNs token>",
  "bundleId": "com.wyq.pipi",
  "apnsEnv": "sandbox"
}
```

### 6.2 脱敏推送触发（`pipid` → `pipi-relay`）
`POST {relayUrl}/v1/push/notify`（携带 `Authorization: Bearer <relayHostToken>`）：
```json
{
  "hostId": "9a1f2b3c-...",
  "targetDeviceIds": ["ios-device-uuid"],
  "event": "plannotator_opened",
  "hostName": "MacBook-Pro",
  "projectName": "Pipi",
  "sessionId": "sess_abc123",
  "reviewId": "pn-abc123",
  "requestId": null
}
```
> 隐私约束：`pipi-relay` 拒绝上述白名单以外的任何文本正文，代码、Prompt 与 Plan 内容永不进入推送网关。

### 6.3 下发至 Apple APNs 的 JSON Payload（Bundle ID：`com.wyq.pipi`）
```json
{
  "aps": {
    "alert": {
      "title": "Plan 待审批 · MacBook-Pro",
      "subtitle": "Pipi",
      "body": "计划已生成，长按可直接批准或点开批注"
    },
    "category": "PIPI_PLAN_REVIEW",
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
- `aps.category` 枚举：
  - `PIPI_PLAN_REVIEW`：锁屏提供 `APPROVE_ACTION`（后台经 E2EE `POST /v1/relay/rpc` 发 `review.approve`）与 `OPEN_ACTION`（拉起 App 审阅批注）。
  - `PIPI_UI_CONFIRM`：用于 `extension_ui_request` 唤醒提醒。
  - `PIPI_TASK_DONE`：任务完成/异常提醒。

### 6.4 iOS DeepLink 路由表（URL Scheme：`pipi://`）

| DeepLink 格式 | 目标页面 | 行为 |
| :--- | :--- | :--- |
| `pipi://review/{hostId}/{reviewId}` | `PlannotatorReviewView` | 定位主机、确保 E2EE 通道就绪后打开 `pipi-review://{reviewId}/` |
| `pipi://session/{hostId}/{sessionId}` | `SessionDetailView` | 定位主机并进入对应流式对话页（含待处理 `ui_request` 弹窗） |
| `pipi://pair?data={base64url}` | `PairConfirmView` | 支持系统相机扫码直接拉起配对确认页 |

---

## 7. 标准错误码（`error.code`）

| 错误码 | 含义 | 客户端建议处理 |
| :--- | :--- | :--- |
| `UNAUTHORIZED` | 中继 Token 或设备公钥已吊销 | 提示重新扫码配对 |
| `PAIR_CODE_INVALID` | 配对码过期、错误或已用完 | 提示宿主机重新运行 `pipid pair` |
| `E2EE_DECRYPT_FAILED` | E2EE 密文校验或密钥不匹配 | 提示检查配对状态或重新配对 |
| `REPLAY_DETECTED` | 帧 Nonce 重放或乱序超窗 | 重建会话加密 epoch 并重连 |
| `HOST_OFFLINE` | 目标宿主机未在线连接中继 | 展示主机离线状态并提示检查电脑/网络 |
| `CWD_NOT_ALLOWED` | 目标目录不在 `allowed_roots` 白名单内 | 弹窗提示并刷新允许目录列表 |
| `CWD_CONCURRENT_ACTIVE` | 该目录已有运行中会话 | 弹窗提示并发风险，提供「在独立 Git Worktree 启动」或「继续同目录」 |
| `WORKTREE_FAILED` | 创建 Git Worktree 失败（非 Git 仓库或分支冲突） | 展示具体 Git 错误并引导回退普通启动 |
| `PLAN_ONLY_DENIED` | 当前为 Plan-Only 安全模式，拦截危险操作 | 提示切换正常模式或先产出计划审批 |
| `SESSION_NOT_FOUND` | 会话不存在或已关闭 | 从本地列表归档/刷新快照 |
| `SESSION_BUSY` | 会话运行中收到 `prompt` | 提示改用 `steer`（立即插话）或 `follow_up`（排队追问） |
| `UI_REQUEST_EXPIRED` | `extension_ui_request` 已超时或已被其他端处理 | 关闭弹窗并提示状态已更新 |
| `PI_START_FAILED` | 启动 `/Users/wyq/.local/bin/pi` 失败 | 展示错误并引导运行 `pipid doctor` |
| `REVIEW_NOT_FOUND` | Plannotator 会话已关闭或不存在 | 自动关闭审批页并返回对话流 |
| `SNAPSHOT_REQUIRED` | 断线过久，`lastSeq` 超出热缓冲 | 调用 `session.get_events` 分页拉取对齐 |
