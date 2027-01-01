# Pipi 跨端通信协议规范（v1）

> 本文档是 **Go 零知识中继（`pipi-relay`）**、**Go 宿主机守护进程（`pipid`）**、**TypeScript Pi Extension（`pi-extension`）** 与 **原生 iOS App（`Pipi` / `com.wyq.pipi`）** 四端通信的单一事实源（Single Source of Truth）。任何字段变更必须先更新本文档、`protocol/schemas/` 与 `protocol/test-vectors/`，再同步各端代码。

---

## 1. 传输分层与基础约定

Pipi 通信分为两层，确保所有业务数据始终保持**端到端加密（E2EE）**：
- **外层路由信封（Transport Envelope）**：用于 `pipi-relay`（WSS 443）通道路由，仅含 `from`、`to`、`kind`、`epoch`、`counter` 与 `ciphertext`，**绝不含业务明文**。
- **内层业务信封（E2EE Inner Payload）**：仅在 `pipid` 与 iOS App 两端加解密，包含所有控制指令、会话事件与纯原生 Plannotator 审批指令（含独立跨 Agent 审批）。

基础规范：
- **协议版本**：`v = 1`（中继 HTTP 路径前缀 `/v1`，内层业务信封均携带 `"v": 1`）。
- **编码格式**：UTF-8 JSON；二进制/密文字段统一采用 **Base64URL（无 padding）** 编码。
- **WebSocket 单条消息默认上限**：4 MiB（4,194,304 字节），按编码后的外层 JSON 计算。`pipid`、iOS 和中继默认值一致；仅提高中继配置不会提高端侧上限。
- **时间戳**：毫秒级 Unix 时间戳（Int64，字段名统一使用 `ts` 或 `*At`）。
- **ID 规范**：
  - `hostId`：宿主机唯一 UUID（首次运行 `pipid` 生成并持久化）。
  - `deviceId`：已配对 iOS 设备唯一 UUID。
  - `sessionId`：会话唯一标识（前缀 `sess_`）。
  - `reviewId`：直接使用 Plannotator 原生标识（如 `pn-xxxx`），不做二次改名。
  - `requestId`：双向 UI 交互请求唯一标识（前缀 `ui_`）。

---

## 2. E2EE 密钥派生、配对与防重放协议

### 2.1 扫码配对二维码载荷与 Compact Binary Token v2
宿主机运行 `pipid pair`（或在 Pi 内运行 `/pipi pair`）向 `pipi-relay` 申请 5 分钟一次性配对槽位后，逻辑载荷为以下 JSON 结构：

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
> 若用户选择可选直连模式（局域网/Tailscale），`directUrl` 填充直连地址，`relayUrl` 可选为 `null`。

为显著缩小终端二维码尺寸（从 93×47 降至约 **51×26** 字符单元，兼容 80 列终端与 Pi TUI Overlay），默认采用 **Compact Pairing Link v2**：

```text
pipi://p/<base64url-no-padding(binaryPayload)>
```

`binaryPayload`（大端序，典型长度约 120 字节 → 链接约 169 字符）：

| 顺序 | 字段 | 编码 | 说明 |
| :--- | :--- | :--- | :--- |
| 1 | `flags` | `uint8` | `bits 0..2`: 版本号（固定 `2`）；`bit 3 (0x08)`: `os`（`0`=`"darwin"`，`1`=`"linux"`）；`bit 4 (0x10)`: `hasDirectUrl`；`bit 5 (0x20)`: `hostIdIsUUID`（`1`=16B 原始 UUID，`0`=1B len + UTF-8）；`bit 6 (0x40)`: `relayStripHTTPS`（`1`=省略 `"https://"` 前缀，解码补回）；`bit 7 (0x80)`: 保留，必须为 `0` |
| 2 | `hostId` | `16B` 或 `uint8(len)+UTF-8` | 按 `hostIdIsUUID` 编码；UUID 解码为小写标准 `8-4-4-4-12` 格式 |
| 3 | `hostPubKey` | `32B` | X25519 公钥原始字节，解码回 43 字符无填充 Base64URL |
| 4 | `pairCode` | `32B` | 256-bit 一次性配对码原始字节，解码回 64 字符小写 Hex |
| 5 | `expiresAtSec` | `uint32_be` | Unix 秒级时间戳（`expiresAtMs / 1000`），解码为 `int64(expiresAtSec) * 1000` |
| 6 | `hostName` | `uint8(len)+UTF-8` | 主机名（超长时按 UTF-8 边界截断至 `<=255B`） |
| 7 | `relayUrl` | `uint8(len)+UTF-8` | 当 `relayStripHTTPS=1` 时省略 `"https://"` 前缀 |
| 8 | `directUrl`（可选） | `uint8(len)+UTF-8` | 仅当 `hasDirectUrl=1` 时存在 |

**向后兼容要求**：iOS 端必须同时接受 Compact Pairing Link v2（`pipi://p/<base64url>`）、旧版 `pipi://pair?data=<base64url-json>` 与原始 JSON 字符串。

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
   - `pipid` 用明文 `pairCode` 校验 `proof`，验证通过后在本地 SQLite 持久化 `(deviceId, devicePubKey)` 并初始化 `send_epoch = 0, recv_epoch = 0`，向 `pipi-relay` 确认签发该设备的中继接入令牌 `relayDeviceToken`（中继仅存 SHA-256 哈希）。
   - **两端独立派生 E2EE 对称密钥（永不经网络传输）**：
     ```text
     sharedSecret = X25519(localPrivKey, peerPubKey)
     key_c2h      = HKDF-SHA256(ikm=sharedSecret, salt=pairCode, info="pipi-e2ee-v1-c2h", len=32)
     key_h2c      = HKDF-SHA256(ikm=sharedSecret, salt=pairCode, info="pipi-e2ee-v1-h2c", len=32)
     ```
   - iOS 端将 `devicePrivKey`、`key_c2h`、`key_h2c`、`relayDeviceToken` 与持久化 `send_epoch` 写入 Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。

### 2.3 E2EE 外层帧格式与持久化 `epoch` 防重放规则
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
- **Nonce（12 字节）**：`uint32_be(epoch) || uint64_be(counter)`。
- **持久化 `epoch` 规则（强制，杜绝重启后 Nonce 重用）**：
  - 发送端对每个已配对的对端持久化一个单调递增的 32 位无符号整数 `send_epoch`（`pipid` 存 SQLite，iOS 存 Keychain）。
  - **每次进程启动或重新建立 WebSocket 连接时**，发送端必须先执行 `send_epoch += 1` 并完成持久化落盘，再将连接内的 `counter` 重置为 `1` 并单调递增（纯内存，无每帧写盘开销）。
  - 接收端维护已接收的 `(last_recv_epoch, last_recv_counter)`（其中 `last_recv_epoch` 持久化落盘），仅当满足以下严格字典序递增条件时放行，否则拒绝并返回 `REPLAY_DETECTED`：
    ```text
    (epoch > last_recv_epoch) || (epoch == last_recv_epoch && counter > last_recv_counter)
    ```
  - 接收进程从存储恢复非零 `last_recv_epoch` 时，将该代际视为已结束，只接受更高的 `epoch`；不放宽旧代际的重放保护。
  - 宿主机收到通过 E2EE 认证和防重放校验的 `host.hello` 后，即使自身 WebSocket 未重连，也必须先为该设备递增并持久化发送 `epoch`，再回复 `host.status`。落盘失败时不回复 `host.status`。这样仅移动端冷启动时也能接收握手回包。
  - 当 `epoch` 接近 `uint32` 上限时提示重新配对轮换密钥。
- **AAD（附加认证数据）**：UTF-8 编码的 `"pipi:v1:" + kind + ":" + from + ":" + to`，防止中继篡改路由目标或信封类型。
- **宿主机离线诊断帧（中继明文控制帧）**：当客户端发往某 `hostId` 的帧无法投递时，`pipi-relay` 返回外层控制错误，携带 `code: "HOST_OFFLINE"` 与 `lastSeenAt`（宿主机最后心跳时间戳），供客户端展示离线时长与诊断引导。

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

| `type` | 阶段 | 说明 | `payload` 示例 |
| :--- | :---: | :--- | :--- |
| `host.hello` | M1 | 建连后首包握手，上报客户端版本与能力 | `{"deviceId":"...","appVersion":"0.1.0","platform":"ios"}` |
| `session.list` | M1 | 拉取全部活跃会话、最近 100 条 SQLite 持久化历史会话（`state: "closed"`）与待审批 Plannotator 列表 | `{}` |
| `session.create` | M1 | 新建（M2 扩展 `Plan-Only`，M3 扩展 `scratchpad`）`pi --mode rpc` 会话（`worktree`/`resumeSessionPath` 为协议预留字段）；当 `scratchpad: true` 时 `cwd` 可为空，由宿主机分配隔离临时目录 | `{"cwd":"/Users/wyq/Work/Project/2026/Pipi","title":"可选","mode":"normal","scratchpad":false,"worktree":{"enabled":false,"branch":null},"resumeSessionPath":null,"forceConcurrent":false}` |
| `session.attach` | M1 | 订阅会话实时流并按 `lastSeq` 增量补帧；首次挂载（`lastSeq == 0`）优先以单帧打包的 `session.events_page`（无 `replyTo`，连续同轮 `text_delta`/`thinking_delta`/同 `toolCallId` 的 `tool_output` 已实时合并，受单帧字节预算保护）回放最新窗口，避免打爆中继发送队列；对仅存于 `pipid` SQLite 的历史（`closed`）会话同样支持挂载回放与 `session.get_events` 向上分页 | `{"lastSeq":42}` |
| `session.detach` | M1 | 取消订阅某会话实时流 | `{}` |
| `session.prompt` | M1 | 会话空闲时发送新一轮指令（`attachments` 为协议预留字段）；对 `state: "closed"` 且 `resumable: true` 的历史会话发送时，`pipid` 透明使用持久化 `session_file` 唤醒原 Pi 会话，复用原 `sessionId` 并从 `latestSeq` 单调递增 `seq` | `{"text":"先梳理并发风险并出计划","attachments":[]}` |
| `session.steer` | M1 | 执行中**立即插话纠偏**（当前工具结束后打断） | `{"text":"先别改 A 文件，聚焦 B 模块"}` |
| `session.abort` | M1 | 立即中止当前 Agent 生成或工具执行 | `{}` |
| `session.ui_response` | M1 | 回复 `session.ui_request` 双向扩展弹窗 | `{"requestId":"ui_01","cancelled":false,"value":true}` |
| `session.close` | M1 | 终止并回收一个 `rpc` 托管会话 | `{"cleanupWorktree":false}` |
| `review.fetch` | M1 | 拉取指定 Plannotator 计划全文与元信息（含关联会话与独立跨 Agent 审批） | `{"reviewId":"pn-abc123"}` |
| `review.approve` | M1 | 批准指定 Plannotator 评审（可附可选指导备注） | `{"reviewId":"pn-abc123","note":null}` |
| `review.deny` | M1 | 退回修改并提交段落 Comment、总评与 `:::question` 答案 | `{"reviewId":"pn-abc123","summary":"请调整第 3 步","comments":[...],"answers":[...]}` |
| `session.get_events` | M2 | 分页拉取当前会话历史标准化事件（避免大历史打爆 WS；`beforeSeq > 0` 返回 `seq < beforeSeq` 的最近 `limit` 条，`beforeSeq == 0` 返回最新 `limit` 条，`limit` 默认 `50`、上限 `200`，结果统一按 `seq ASC` 返回） | `{"beforeSeq":120,"limit":50}` |
| `session.follow_up` | M2 | 执行中**排队追问**（等当前整轮彻底跑完后自动投递） | `{"text":"改完后顺便跑一遍单测"}` |
| `session.open_diff_review` | M2 | 在目标会话目录拉取 Git 状态摘要与原生 Diff Review；`target` 为 `"working_tree"`（默认）、`"staged"` 或 `"unstaged"`，成功返回 `ack`（`data` 承载 `DiffReviewSnapshot`）并同步推送最新 `session.updated` | `{"target":"working_tree"}` |
| `session.rename` | M3 | 重命名指定会话（同时支持活跃会话与 SQLite 持久化历史会话；`sessionId` 必填，`title` 经折叠空白与长度限制后非空）；成功返回 `ack` 并广播最新 `session.updated` | `{"title":"新会话名称"}` |
| `fs.list_dir` | M3 | 浏览宿主机 `allowed_roots` 白名单内的子目录（用于新建会话时远程选择项目目录）；成功返回 `ack`（`data` 承载 `FsListDirResponse`） | `{"path":"/Users/wyq/Work/Project/2026"}` |
| `session.history` | 预留 | [已裁剪/协议预留] 拉取宿主机 Pi 原生 JSONL 历史会话索引 | `{"cwd":"/Users/wyq/Work/Project/2026/Pipi","limit":20,"cursor":null}` |
| `session.get_capabilities` | M3 | 拉取当前会话的模型、思考档位与可用斜杠命令目录；成功返回 `ack`（`data` 承载 `SessionCapabilitiesResponse`） | `{}` |
| `session.set_model` | M3 | 切换当前会话模型；成功返回 `ack`（`data` 承载 `SessionModelUpdateResult`）并广播最新 `session.updated` | `{"provider":"anthropic","modelId":"claude-sonnet-4-5"}` |
| `session.set_thinking_level` | M3 | 切换思考深度档位；成功返回 `ack`（`data` 承载钳制后的 `SessionThinkingUpdateResult`）并广播最新 `session.updated` | `{"level":"high"}` |
| `session.compact` | M3 | 异步触发会话上下文压缩（`/compact [说明]`）；触发即返回 `ack`，完成后经状态更新同步 | `{"customInstructions":null}` |
| `session.search_files` | M3 | 按当前会话工作目录安全检索相对路径（用于输入框 `@` 文件引用）；成功返回 `ack`（`data` 承载 `SessionSearchFilesResponse`） | `{"query":"Composer","limit":50}` |

> `session.create.mode` 枚举：`"normal"`（默认）| `"plan_only"`（M2 仅规划安全模式）。
> `session.prompt.attachments`（V1 协议按需预留，不阻断 M1/M2）：`[{"id":"att_01","mimeType":"image/png","filename":"bug.png"}]`。
> 标为「预留」的指令保留在 v1 Schema 枚举中以保持跨语言黄金向量向后兼容，V1/M2 不要求客户端实现对应 UI。

---

### 3.3 服务端事件（`pipid` → iOS）

#### A. 全局与响应事件

| `type` | 说明 | `payload` 结构 |
| :--- | :--- | :--- |
| `ack` | 指令接收确认 | `{"replyTo":"msg_...","data":{...}}` |
| `error` | 错误通知 | `{"replyTo":"msg_...","code":"CWD_CONCURRENT_ACTIVE","message":"...","details":{...}}` |
| `host.status` | 主机在线状态、白名单目录与能力摘要 | `{"hostId":"...","hostName":"...","allowedRoots":[...],"providers":["pi-rpc"],"plannotatorAvailable":true,"sleepPrevented":false}` |
| `session.snapshot` | `session.list` 返回全量状态对齐 | `{"sessions":[SessionSummary],"reviews":[PlannotatorSession]}` |
| `session.history_page` | `session.history` 返回的 Pi 历史会话树列表（M2） | `{"items":[HistorySessionItem],"nextCursor":"..."}` |
| `session.events_page` | `session.get_events` 翻页响应或 `session.attach(lastSeq:0)` 首次批量回放（M2） | `{"replyTo":"msg_...","events":[SessionEventPayload],"hasMore":true,"earliestSeq":71}`（`replyTo` 可选用于请求关联，`events` 恒为按 `seq ASC` 排序的数组，可合并连续增量事件，`earliestSeq` 为本页覆盖的最小原始 `seq` 供下一次 `beforeSeq` 精确衔接，空页时为 `0`） |
| `session.updated` | 单个会话状态/用量/模型变更 | `SessionSummary` |
| `review.detail` | `review.fetch` 返回的完整 Plan 原文与结构化元信息 | 见 §4.1 |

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
  "state": "waiting_review",
  "model": "claude-sonnet-4-5",
  "modelProvider": "anthropic",
  "thinkingLevel": "medium",
  "usage": {
    "contextTokens": 42000,
    "contextWindow": 200000,
    "percent": 21.0
  },
  "latestSeq": 128,
  "pendingReviewId": "pn-abc123",
  "pendingUIRequestId": null,
  "gitStatus": {
    "isGitRepo": true,
    "branch": "main",
    "changedFiles": 2,
    "stagedFiles": 0,
    "unstagedFiles": 2,
    "untrackedFiles": 0,
    "additions": 18,
    "deletions": 4,
    "updatedAt": 1797600123000
  },
  "isScratchpad": false,
  "updatedAt": 1797600123000
}
```
- `source` 枚举：`"rpc"`（手机托管新建/续跑）| `"terminal"`（本机终端 Extension 接管，M2）。
- `state` 枚举：`"idle"` | `"running"` | `"waiting_review"` | `"waiting_ui"` | `"error"` | `"closed"`。
- `modelProvider`：可选字符串字段（omitempty），标识当前模型所属 Provider（如 `"anthropic"`、`"command-code"`），向后兼容旧版帧。
- `gitStatus`：可选字段（`GitStatusSummary`），向后兼容旧版帧；非 Git 仓库或尚未探测时可省略或设 `isGitRepo: false`。
- `isScratchpad`：可选布尔字段（默认为 `false`，序列化时 `false` 可省略以保持向后兼容），标识无项目 Scratchpad 会话。
- `resumable`：可选布尔字段（默认为 `false`，序列化时 `false` 可省略以保持向后兼容）；仅当 `state == "closed"` 且宿主机 SQLite 记录了经沙箱校验的可恢复本地 Pi `session_file` 时为 `true`。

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
    "ts": 1797600123456,
    "data": { "delta": "接下来我们分析..." }
  }
}
```

> `payload.ts` 为可选毫秒级 Unix 时间戳：实时 `session.event` 可省略（由外层 `InnerEnvelope.ts` 承载），`session.events_page` 历史分页条目携带原始 `ts` 以保留消息时间。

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
  "title": "登录模块并发改造计划",
  "target": "/Users/wyq/Work/Project/2026/Pipi/plan.md",
  "sessionId": "sess_abc123",
  "openedAt": 1797600150000
}
```
- `mode` 枚举：`"plan"` | `"annotate"` | `"review"` | `"unknown"`。
- `sessionId` **可为 `null`**：当本机 Plannotator 实例由终端原生 `pi`、Claude Code、OpenCode 等外部进程独立触发（未匹配到 `pipid` 管理的会话）时，外层与内层 `sessionId` 均为 `null`，表示**独立（Standalone）审批**；客户端将其展示在顶部「待审批快捷栏」并允许直接进入 `PlanReviewView` 批注或审批。

2. `plannotator.closed`：
```json
{
  "reviewId": "pn-abc123",
  "sessionId": "sess_abc123",
  "closedAt": 1797600240000
}
```
> 独立审批关闭时 `sessionId` 同样为 `null`。

---

## 4. 纯原生 Plannotator 审阅与批注协议

所有 Plannotator 交互经由内层 E2EE JSON 消息完成，**不使用 WebView，也不建立 HTTP/SSE 隧道**。`pipid` 内部将以下 3 条指令适配到本地活跃的 `127.0.0.1:<port>` Plannotator 服务（严格白名单校验防 SSRF）：

### 4.1 拉取计划详情（`review.fetch` → `review.detail`）
- **Client → Daemon (`review.fetch`)**：
  ```json
  { "reviewId": "pn-abc123" }
  ```
- **Daemon → Client (`review.detail`)**：
  ```json
  {
    "replyTo": "msg_fetch_01",
    "reviewId": "pn-abc123",
    "mode": "plan",
    "title": "登录模块并发改造计划",
    "target": "/Users/wyq/Work/Project/2026/Pipi/plan.md",
    "markdown": "# 改造计划\n\n## 1. 背景\n...",
    "canApprove": true,
    "existingAnnotations": [
      {
        "id": "ann_01",
        "quote": "使用全局互斥锁保护 token 刷新",
        "comment": "建议改用 Swift actor 隔离"
      }
    ]
  }
  ```

### 4.2 批准计划（`review.approve` → `ack` + `plannotator.closed`）
- **Client → Daemon (`review.approve`)**：
  ```json
  {
    "reviewId": "pn-abc123",
    "note": "整体可行，注意补充单元测试覆盖"
  }
  ```
  - `note` 可为 `null` 或空字符串；非空时表示「Approved with Notes（附指导意见放行）」。
  - `pipid` 调用本地 Plannotator `POST /api/approve`（确切字段在 `M0-03` 实测锁定）。

### 4.3 带批注退回修改（`review.deny` → `ack` + `plannotator.closed`）
- **Client → Daemon (`review.deny`)**：
  ```json
  {
    "reviewId": "pn-abc123",
    "summary": "整体方向认可，但需调整并发模型后再执行",
    "comments": [
      {
        "blockId": "b_04",
        "quote": "使用全局互斥锁保护 token 刷新",
        "comment": "请改用 actor 隔离，并补充重入测试"
      }
    ],
    "answers": [
      {
        "question": "冲突缓存保留策略？",
        "selected": ["Local only, purged after 30 days"],
        "note": ""
      }
    ]
  }
  ```
  - `pipid` 内部根据 `GET /api/plan` 返回的 `mode` 自动路由至 `POST /api/deny`（`plan` 模式）或 `POST /api/feedback`（`annotate` 模式），并回传缓存的 `serverSession` 与 `planRevision` 防误投（遇到 `409` 返回 `REVIEW_STALE`）。详情见 [docs/spike-findings.md](../docs/spike-findings.md)。

### 4.4 轻量 Git 状态条与原生 Diff Review（`session.open_diff_review`，M2-04）

复用已冻结的 `session.open_diff_review` 指令与 `ack` 响应承载结构化 Git Diff 数据，保持 `envelope.schema.json` 32 个顶层消息类型不变，不引入 WebView 或额外通道：

- **Client → Daemon (`session.open_diff_review`)**：
  ```json
  { "target": "working_tree" }
  ```
  - `target` 枚举：`"working_tree"`（默认，含已暂存/未暂存/未跟踪改动）| `"staged"`（仅暂存区）| `"unstaged"`（仅未暂存与未跟踪改动）。
- **Daemon → Client (`ack.data` → `DiffReviewSnapshot`)**：
  ```json
  {
    "target": "working_tree",
    "summary": {
      "isGitRepo": true,
      "branch": "main",
      "changedFiles": 1,
      "stagedFiles": 0,
      "unstagedFiles": 1,
      "untrackedFiles": 0,
      "additions": 2,
      "deletions": 1,
      "updatedAt": 1797600123000
    },
    "truncated": false,
    "files": [
      {
        "path": "daemon/internal/hub/hub.go",
        "status": "modified",
        "additions": 2,
        "deletions": 1,
        "isBinary": false,
        "truncated": false,
        "hunks": [
          {
            "header": "@@ -10,2 +10,3 @@",
            "oldStart": 10,
            "oldCount": 2,
            "newStart": 10,
            "newCount": 3,
            "lines": [
              { "kind": "context", "oldLine": 10, "newLine": 10, "content": "func run() {" },
              { "kind": "del", "oldLine": 11, "content": "    return" },
              { "kind": "add", "newLine": 11, "content": "    log.Info(\"ready\")" },
              { "kind": "add", "newLine": 12, "content": "    return" }
            ]
          }
        ]
      }
    ]
  }
  ```
  - `DiffFile.status` 枚举：`"modified"` | `"added"` | `"deleted"` | `"renamed"` | `"untracked"`；`oldPath` 仅在重命名时出现（可选省略）。
  - `DiffLine.kind` 枚举：`"context"` | `"add"` | `"del"`；`oldLine` 仅在 `context`/`del` 出现，`newLine` 仅在 `context`/`add` 出现。
  - **体积与安全上限**：单次 Diff 响应严格低于 WebSocket 4 MiB 默认帧上限（宿主机默认上限：`100` 个文件、单文件 `600` 行 diff、总文本 `1 MiB`），超限时将对应文件或顶层 `truncated` 置为 `true`。未跟踪文件必须通过 `Lstat` 拦截符号链接防止越界读取；二进制文件置 `isBinary: true` 且不返回正文。
  - **行级评论回传**：手机端将总评与行级评论格式化为结构化 Markdown，经既有 `session.prompt` / `session.steer` / `session.follow_up` 发送给当前会话，不覆盖或清空用户在 `DraftStore` 中暂存的输入框草稿。

### 4.5 远程目录浏览与 Scratchpad 会话（`fs.list_dir` / `session.create.scratchpad`，M3-02）

- **Client → Daemon (`fs.list_dir`)**：
  ```json
  { "path": "/Users/wyq/Work/Project/2026" }
  ```
- **Daemon → Client (`ack.data` → `FsListDirResponse`)**：
  ```json
  {
    "path": "/Users/wyq/Work/Project/2026",
    "parentPath": "/Users/wyq/Work/Project",
    "canGoUp": true,
    "truncated": false,
    "entries": [
      { "name": "Pipi", "path": "/Users/wyq/Work/Project/2026/Pipi", "isGitRepo": true }
    ]
  }
  ```
  - **安全与边界约束**：`path` 经 `filepath.EvalSymlinks` 规范化后必须位于 `allowed_roots` 白名单内且未命中敏感目录黑名单（否则返回 `CWD_NOT_ALLOWED`）；`canGoUp` 仅当规范化父目录仍位于 `allowed_roots` 且非敏感目录时为 `true`（否则 `parentPath` 省略）。
  - **过滤与上限**：仅返回子目录（跳过以 `.` 开头的隐藏目录、非目录文件及逃逸白名单或命中敏感目录的符号链接），按名称不区分大小写排序，单次最多返回 `200` 条（超出时置 `truncated: true`）。`isGitRepo` 通过探测子目录下是否存在 `.git` 判定。
- **Scratchpad 无项目会话**：`session.create` 携带 `scratchpad: true` 时，`cwd` 允许为空字符串；宿主机在独立隔离缓存目录（如 `<UserCacheDir>/pipi/scratchpad/<sessionId>`，严禁位于敏感目录 `~/.config/pipi` 内）创建 `0700` 临时工作目录，并在 `SessionSummary` 中返回 `projectName: "Scratchpad"`、`isScratchpad: true` 且跳过 Git 状态探测。

### 4.6 输入框能力发现、模型/思考切换与文件引用（M3）

- **`session.get_capabilities` → `ack.data: SessionCapabilitiesResponse`**：
  ```json
  {
    "currentProvider": "anthropic",
    "currentModelId": "claude-sonnet-4-5",
    "currentModelName": "Claude Sonnet 4.5",
    "thinkingLevel": "medium",
    "availableThinkingLevels": ["off", "minimal", "low", "medium", "high"],
    "models": [
      {
        "provider": "anthropic",
        "id": "claude-sonnet-4-5",
        "name": "Claude Sonnet 4.5",
        "reasoning": true,
        "contextWindow": 200000,
        "availableThinkingLevels": ["off", "minimal", "low", "medium", "high"]
      }
    ],
    "commands": [
      { "name": "compact", "description": "压缩当前会话上下文", "source": "builtin" },
      { "name": "plan", "description": "切换到仅规划模式", "source": "extension" }
    ]
  }
  ```
  - `SlashCommandDescriptor.source` 枚举：`"builtin"` | `"extension"` | `"prompt"` | `"skill"`。
- **`session.set_model` → `ack.data: SessionModelUpdateResult`**（同步广播 `session.updated`）：
  ```json
  {
    "currentProvider": "anthropic",
    "currentModelId": "claude-opus-4-6",
    "currentModelName": "Claude Opus 4.6",
    "thinkingLevel": "high",
    "availableThinkingLevels": ["off", "minimal", "low", "medium", "high", "xhigh"]
  }
  ```
- **`session.set_thinking_level` → `ack.data: SessionThinkingUpdateResult`**（同步广播 `session.updated`）：
  ```json
  { "thinkingLevel": "high" }
  ```
- **`session.compact` → `ack`**：宿主机异步触发压缩后立即确认（避免长耗时摘要触发客户端 15s 超时）；压缩完成后通过状态刷新同步最新上下文用量。
- **`session.search_files` → `ack.data: SessionSearchFilesResponse`**：
  ```json
  {
    "query": "Composer",
    "truncated": false,
    "files": [
      { "path": "ios-app/Pipi/Features/Chat/ComposerBar.swift", "isDir": false }
    ]
  }
  ```
  - 安全约束：同时支持活跃会话与历史已关闭会话；非 Scratchpad 会话必须通过 `allowed_roots` 规范化校验，Scratchpad 校验非敏感目录；严禁返回或跟随逃逸目录外的符号链接。Git 仓库优先 `git ls-files --cached --others --exclude-standard -z`（尊重 `.gitignore`），非 Git 目录回退受限深度/条数遍历（上限 `10,000` 项）；`limit` 默认 `50`、上限 `100`。

---

## 5. 本机终端 Bridge 协议（`pi-extension` ↔ `pipid`，M2-02 / M3 扩展）

仅绑定本机 `127.0.0.1:<bridgePort>`（默认 `19480`，可配置），绝不暴露给外部网卡：
- **本地鉴权**：`pipid` 启动时写入 `~/.config/pipi/bridge.secret`（权限 `0600`），`pi-extension` 附带 `X-Pipi-Bridge-Secret` 请求头；连接断开时采用指数退避静默重连。
- **扩展上报事件（Extension → `pipid`）**：
  - `bridge.register`：`{"clientSessionKey":"sha256(sessionFilePath)","pid":12345,"cwd":"...","title":"...","model":"...","modelProvider":"...","thinkingLevel":"...","sessionFile":"/optional/path/to/session.jsonl"}` → 幂等返回分配的 `sessionId`（`pipid` 重启后不产生重复会话；`sessionFile` 可选，供关闭后从移动端无缝续聊）。
  - `bridge.event`：上报标准化 `session.event`、`session.ui_request` 与会话元数据变更（`summary` 支持可选 `modelProvider`）。
  - `bridge.command_result`：`{"type":"bridge.command_result","requestId":"bcmd_1","ok":true,"data":{...}}`（失败时携带 `error` 字符串），用于响应带 `requestId` 的 `bridge.command`。
  - `bridge.unregister`：终端 Pi 退出时注销。
  - `bridge.plannotator_opened`：转发 `@plannotator/pi-extension` 在 `pi.events` 广播的审阅开启事件（支持 `plan-review` / `annotate` / `annotate-last`）：
    ```json
    {"type":"bridge.plannotator_opened","reviewId":"pn-a1b2c3","action":"plan-review","url":"http://localhost:54321","cwd":"/Users/wyq/Work/Project/2026/Pipi","sessionId":"sess_optional","openedAt":1797600150000}
    ```
    > 允许未发送 `bridge.register` 的受鉴权轻量连接（用于 `PIPI_BRIDGE_DISABLED=1` 的 `pi --mode rpc` 子进程携带 `PIPI_RPC_SESSION_ID`）仅收发 `bridge.plannotator_opened` / `bridge.plannotator_closed` / `bridge.ping`。`pipid` 必须验证 `url` 为本机回环地址（含 RFC 6761 `*.localhost`），强制重写为 `http://127.0.0.1:<port>` 并探活校验 Plannotator 服务特征后方可纳入白名单。
  - `bridge.plannotator_closed`：`{"type":"bridge.plannotator_closed","reviewId":"pn-a1b2c3","outcome":"approved","closedAt":1797600240000}`。
- **远程指令下发（`pipid` → Extension）**：
  - `bridge.command`：`{"requestId":"optional","action":"prompt"|"steer"|"follow_up"|"abort"|"ui_response"|"get_capabilities"|"set_model"|"set_thinking_level"|"compact","text":"...","provider":"...","modelId":"...","level":"...","uiResponse":{...}}`。
  - 当扩展执行 `prompt` / `steer` / `follow_up` 时应启用 `expandPromptTemplates: true`，以支持移动端发送斜杠命令与 Skill 模板。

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
> 独立 Plannotator 审批场景：`event == "plannotator_opened"` 时允许 `sessionId` 为 `null`（仅要求 `reviewId` 非空）；`pipi-relay` 自动以 `reviewId` 生成 `thread-id` 与 `pipi://review/{hostId}/{reviewId}` DeepLink。

### 6.3 下发至 Apple APNs 的 JSON Payload（Bundle ID：`com.wyq.pipi`）
```json
{
  "aps": {
    "alert": {
      "title": "Plan 待审批 · MacBook-Pro",
      "subtitle": "Pipi",
      "body": "计划已生成，点击解锁查看并进行批注或批准"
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
  - `PIPI_PLAN_REVIEW`：点击通知经 Face ID / 解锁直达原生 `PlanReviewView`（不做高危的锁屏免解锁后台盲审）。
  - `PIPI_UI_CONFIRM`：点击通知直达会话页处理 `extension_ui_request`。
  - `PIPI_TASK_DONE`：任务完成/异常提醒。

### 6.4 iOS DeepLink 路由表（URL Scheme：`pipi://`）

| DeepLink 格式 | 目标页面 | 行为 |
| :--- | :--- | :--- |
| `pipi://review/{hostId}/{reviewId}` | `PlanReviewView` | 定位主机、确保 E2EE 通道就绪后拉取 `review.fetch` 并打开原生审阅页 |
| `pipi://session/{hostId}/{sessionId}` | `SessionDetailView` | 定位主机并进入对应流式对话页（含待处理 `ui_request` 弹窗） |
| `pipi://p/{base64url}` | `PairConfirmView` | Compact Pairing Link v2（默认），支持系统相机扫码或粘贴配对 |
| `pipi://pair?data={base64url}` | `PairConfirmView` | 旧版 JSON 配对链接（向后兼容） |

---

## 7. 标准错误码（`error.code`）

| 错误码 | 含义 | 客户端建议处理 |
| :--- | :--- | :--- |
| `UNAUTHORIZED` | 中继 Token 或设备公钥已吊销 | 提示重新扫码配对 |
| `PAIR_CODE_INVALID` | 配对码过期、错误或已用完 | 提示宿主机重新运行 `pipid pair` |
| `E2EE_DECRYPT_FAILED` | E2EE 密文校验或密钥不匹配 | 提示检查配对状态或重新配对 |
| `REPLAY_DETECTED` | 帧 `(epoch, counter)` 未严格递增或重放 | 重连并自增持久化 `epoch`；持续异常提示重新配对 |
| `HOST_OFFLINE` | 目标宿主机未在线连接中继（附 `lastSeenAt`） | 展示最后在线时间与离线诊断，保留输入草稿 |
| `CWD_NOT_ALLOWED` | 目标目录不在 `allowed_roots` 白名单内 | 弹窗提示并刷新允许目录列表 |
| `CWD_CONCURRENT_ACTIVE` | 该目录已有运行中会话（M2） | 弹窗提示并发风险，提供「在独立 Git Worktree 启动」或「继续同目录」 |
| `WORKTREE_FAILED` | 创建 Git Worktree 失败（M2） | 展示具体 Git 错误并引导回退普通启动 |
| `PLAN_ONLY_DENIED` | 当前为 Plan-Only 安全模式（M2） | 提示切换正常模式或先产出计划审批 |
| `SESSION_NOT_FOUND` | 会话不存在或已关闭 | 从本地列表归档/刷新快照 |
| `SESSION_BUSY` | 会话运行中收到 `prompt` | 提示改用 `steer`（立即插话）或 `follow_up`（M2 排队追问） |
| `UI_REQUEST_EXPIRED` | `extension_ui_request` 已超时或已被其他端处理 | 关闭弹窗并提示状态已更新 |
| `PI_START_FAILED` | 启动 `/Users/wyq/.local/bin/pi` 失败 | 展示错误并引导运行 `pipid doctor` |
| `REVIEW_NOT_FOUND` | Plannotator 会话已关闭或不存在 | 自动关闭审阅页并返回对话流 |
| `REVIEW_STALE` | 计划修订版或 `serverSession` 已变更（上游 HTTP 409） | 提示计划已更新并自动重新调用 `review.fetch` 刷新正文 |
| `REVIEW_ADAPTER_FAILED` | 宿主机调用本地 Plannotator API 失败 | 展示错误详情并提示检查本地 Plannotator 版本与 `pipid doctor` |
| `SNAPSHOT_REQUIRED` | 断线过久，`lastSeq` 超出热缓冲 | 调用 `session.get_events`（M2）或拉取最新摘要对齐 |
