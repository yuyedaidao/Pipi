# Pipi 工程进度与跨会话交接看板（PROGRESS）

> **强制规则**：任何 Agent / 模型在完成一个原子 Task 或遇到阻塞时，必须更新本文件后再结束会话。下一会话接手时以此文件为唯一进度基准。

---

## 1. Current Snapshot

- **Current Milestone**: **M1（极速垂直闭环 Alpha）**
- **Last Completed Task**: **`M1-02`**（实现 Go 1.27 `daemon/internal/crypto/` E2EE 密码学引擎与持久化 `(epoch, counter)` 防重放状态机，100% 通过 `e2ee_v1.json` 全量正负向黄金向量，`-race` 覆盖率 92.1%）
- **Next Recommended Task**: **`M1-03`**（`pipi-relay` 配对撮合 + WSS 盲路由 + 集中 `.p8` APNs 网关）
- **Active Prerequisites**:
  1. 本机执行 Go 1.27.5 构建时需注意 `gvm` 环境变量会设置旧版 `GOROOT`；运行前执行 `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH"` 即可命中 `/opt/homebrew/bin/go`（`1.27.5`）。
  2. 公网 VPS 与域名已具备，将在 `M1-07` 直接部署 `pipi-relay` 进行真 5G 外网联调。

---

## 2. Task Status Matrix

| Task ID | 标题 | 状态 | Commit | 备注 |
| :--- | :--- | :---: | :---: | :--- |
| `M0-01` | 同步需求优化文档与协议黄金向量（纯原生审阅 + 持久化 `epoch` + M0–M3 切片） | `[x]` | `99bf5dc` | 已推送至 `origin/main` |
| `M0-02` | 升级本机 Go 1.27+ 与 VPS/APNs 前置核对 | `[x]` | `8f11bf0` | `/opt/homebrew/bin/go` 已升至 `1.27.5` |
| `M0-03` | Pi RPC 与 Plannotator 0.29.24 实测探针（产出 `docs/spike-findings.md`） | `[x]` | `8f11bf0` | 锁定 `setStatus` 过滤、`/api/deny` vs `/api/feedback`、`serverSession` 乐观锁 |
| `M1-01` | 初始化 Go 1.27 工程骨架与共享协议模型 | `[x]` | `1a1666d` | `CGO_ENABLED=0` 构建、`protocol_frames.json` 与 Schema 枚举校验 100% 通过 |
| `M1-02` | E2EE 密码学引擎与持久化 `epoch` 防重放 | `[x]` | pending | Go 1.27 标准库实现，`e2ee_v1.json` 正负向全通过，`-race` 语句覆盖率 92.1% |
| `M1-03` | `pipi-relay` 配对撮合 + WSS 盲路由 + 集中 `.p8` APNs 网关 | `[ ]` | — | 下一个待执行任务（APNs 提前融入 M1 闭环） |
| `M1-04` | `pipid` 配置管理、SQLite 持久化与 `pair`/`devices`/`doctor` CLI | `[ ]` | — | 纯 Go `modernc.org/sqlite` |
| `M1-05` | `agent.Provider` + `PiRPCProvider` 基础版 + 按需防休眠 | `[ ]` | — | 跑通 `jsonl_framing.json` |
| `M1-06` | Plannotator 监听、原生 JSON 适配器与脱敏推送触发 | `[ ]` | — | 严格 `127.0.0.1` 防 SSRF |
| `M1-07` | VPS 部署 `pipi-relay` 与 M1 服务端端到端集成测试 | `[ ]` | — | 5G 公网底座就绪 |
| `M1-08` | Swift 6 Xcode 工程 + `Core/Crypto` + `RelayWSTransport` + 扫码配对 | `[ ]` | — | 跑通 `e2ee_v1.json` & `protocol_frames.json` |
| `M1-09` | 会话列表与高性能流式对话页（含双向 UI 弹窗与草稿暂存） | `[ ]` | — | 33ms 合帧 + 离线容错 |
| `M1-10` | 纯原生 `PlanReviewView` + APNs 锁屏推送 DeepLink 直达 | `[ ]` | — | 🎯 M1 闭环 & Dogfooding 拐点 |
| `M2-01` | 终端双模式无缝接管（`PiBridgeProvider` + TS `pi-extension`） | `[ ]` | — | 高频刚需大幅前移 |
| `M2-02` | Pi JSONL 历史会话树索引、一键续跑与分页快照 | `[ ]` | — | — |
| `M2-03` | Plan-Only 安全模式 + 同目录并发检测与 Git Worktree 隔离 | `[ ]` | — | — |
| `M2-04` | Apple 端侧语音听写与 `follow_up` 排队追问 | `[ ]` | — | — |
| `M2-05` | 对话顶栏上下文控制（Context 条 + 模型/Thinking 胶囊 + `/compact`） | `[ ]` | — | — |
| `M2-06` | 轻量 Git 状态条与 Diff Review | `[ ]` | — | — |
| `M3-01` | 跨平台交叉编译、保活模板（`launchd`/`systemd`）与设备吊销打磨 | `[ ]` | — | — |
| `M3-02` | 局域网 Bonjour/mDNS 直连快路径与可选 Tailscale 切换 | `[ ]` | — | — |
| `M3-03` | 截图/图片附件加密上传（`attachments`） | `[ ]` | — | — |
| `M3-04` | iOS Live Activities 灵动岛 Widget Extension | `[ ]` | — | — |

---

## 3. Session Handoff Log

### 2026-12-21 — E2EE Crypto Engine & Persistent Epoch Anti-Replay (`M1-02`)
- **Completed**:
  - 在 `daemon/internal/crypto/` 基于 Go 1.27 标准库（零第三方依赖）实现完整 v1 E2EE 密码学套件：
    - `keys.go`：X25519 密钥生成/编解码、256-bit `pairCode` 生成与 `SHA-256` 摘要、`HMAC-SHA256` 常量时间配对证明校验（`PAIR_CODE_INVALID`）、ECDH + 单次 `hkdf.Extract` / 双向 `hkdf.Expand` 派生 `KeyC2H`/`KeyH2C`，并为 `KeyPair` 与 `SessionKeys` 实现 `[REDACTED]` 日志脱敏及 `Zero()` 内存清零。
    - `aead.go`：12B Nonce（`uint32_be(epoch) || uint64_be(counter)`）、零额外拼接分配 AAD（`pipi:v1:<kind>:<from>:<to>`）以及无状态 `SealFrame`/`OpenFrame`（统一映射 `E2EE_DECRYPT_FAILED`）。
    - `session.go` & `errors.go`：并发安全的对端 `Session` 与 `EpochStore` 接口（预初始化双向 `cipher.AEAD`）。强制先 `AdvanceSendEpoch`（`send_epoch += 1` 落盘成功后重置 `counter = 1`，防 `uint32`/`uint64` 回绕并含密钥轮换阈值告警）；接收端遵循「路由绑定 → 无副作用字典序重放预检（`REPLAY_DETECTED`） → AES-GCM 认证 → 跨代际落盘 `recv_epoch` 并推进游标」，且从磁盘恢复非零 `recv_epoch` 时将 `lastCounter` 置为 `MaxUint64` 以彻底阻断宿主机重启后的同代际重放。
  - 编写 `daemon/internal/crypto/crypto_test.go`：100% 跑通 `protocol/test-vectors/e2ee_v1.json` 全部配对派生、正向确定性加解密与 5 类负向安全向量，并覆盖宿主机崩溃重启恢复、伪造高 `epoch` 防游标污染、存储写失败闭锁（Fail-Closed）、并发 `-race` 及基准测试。
- **Verification**:
  - `GOROOT= PATH=/opt/homebrew/bin:... make verify` 100% 全绿；`CGO_ENABLED=0 go build ./...` 与 `go test -race -cover ./...` 通过（`daemon/internal/crypto` 覆盖率 `92.1%`）。
- **Next Session Notes**:
  - 认领 **`M1-03`**：在 `relay/` 实现一次性配对撮合（5 分钟 TTL、3 次失败销毁）、`/v1/ws` 密文盲路由（离线返回 `HOST_OFFLINE` + `lastSeenAt`）以及集中 `.p8` ES256 JWT APNs 推送网关（45 分钟缓存、脱敏白名单强校验、HTTP `410` 自动清理）。`M1-04` 在 `daemon/internal/store/` 接入 SQLite 时可直接实现 `crypto.EpochStore` 接口。

### 2026-12-21 — Go 1.27 Skeleton & Protocol Models (`M1-01`)
- **Completed**:
  - 初始化 `relay/go.mod` 与 `relay/cmd/pipi-relay/`（`go 1.27`，零外部依赖，含 CLI 参数解析单测）。
  - 初始化 `daemon/go.mod`、`daemon/cmd/pipid/`（子命令路由骨架与单测）及 `daemon/internal/protocol/`（完整 v1 外层 E2EE 信封、AAD 生成、配对载荷、内层信封、全部业务/原生审阅/APNs 结构体及严格校验）。
  - 编写 `daemon/internal/protocol/protocol_test.go`：直接加载 `protocol/schemas/envelope.schema.json` 与 `protocol/test-vectors/protocol_frames.json`，验证 Go 枚举与 Schema 100% 一致以及全量帧双向 round-trip + 负向边界校验。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH"` 下 `CGO_ENABLED=0 go build ./...`（`relay/` & `daemon/`）通过，`make verify`（含 `go vet` & `go test -race ./...`）100% 全绿。
- **Next Session Notes**:
  - 认领 **`M1-02`**（建议切到 **Gemini 4 Neon High** 或 **Carbon High**）：在 `daemon/internal/crypto/` 使用 Go 1.27 标准库实现 X25519 + HKDF-SHA256 + AES-256-GCM 与持久化 `(epoch, counter)` 防重放，跑通 `protocol/test-vectors/e2ee_v1.json` 全量正负向用例。

### 2026-12-21 — M0 Toolchain Upgrade & Technical Spike (`M0-02`, `M0-03`)
- **Completed**:
  - 升级 Homebrew Go 至 **`go1.27.5 darwin/arm64`**（`/opt/homebrew/bin/go`，提示 PATH 中 `~/.gvm/gos/go1.25.0/bin` 阴影需优先使用新版）。
  - 实测 Pi CLI `1.10.0` (`--mode rpc`) 与 Plannotator `0.29.24`（含 `@plannotator/pi-extension/server/serverPlan.ts` 源码核查），产出 [docs/spike-findings.md](spike-findings.md) 并回写校准 `protocol/PROTOCOL.md`：
    1. Pi RPC 启动期会发送非阻塞 `extension_ui_request`（`setStatus` / `setWidget` / `notify`），`M1-05` 必须按 `method` 白名单仅拦截阻塞交互类弹窗。
    2. Plannotator `plan` 模式拒绝走 `POST /api/deny`，`annotate` 模式走 `POST /api/feedback`（`/api/deny` 返回 404）；同时均通过 `serverSession` / `planRevision` 做 HTTP `409` 防错投保护，已新增错误码 `REVIEW_STALE`。
    3. `plannotator sessions --json` 不一定自带 `reviewId`，`M1-06` 需按 `pn-<pid>-<port>` 稳定派生。
- **Verification**:
  - `make verify` 全绿。
- **Next Session Notes**:
  - M0 全部完成，可直接认领 **`M1-01`** 开始初始化 Go 1.27 `relay/` 与 `daemon/` 工程骨架及共享协议模型。

### 2026-12-21 — Product & Architecture Refinement (`M0-01`)
- **Completed**:
  - 二次审查产品需求与技术风险，完成 4 项关键优化并同步更新全套文档与协议向量：
    1. **ADR-04 升级为纯原生 `PlanReviewView`**：移除 `WKURLSchemeHandler`、HTTP/SSE 隧道（`tunnel.*`）与 `mobile-inject.css`，改用 `review.fetch` / `review.detail` / `review.approve` / `review.deny` 对接 `pipid` 本地 Plannotator JSON 适配器，聚焦原生看 Plan + 段落 Comment + `:::question` 卡片 + 审批；`Diff Review` 移至 `M2-06`。
    2. **ADR-05 精简安全锁屏通知**：移除高危的锁屏免解锁盲审 Approve 与 `/v1/relay/rpc` 短连接接口，点击通知经 Face ID 直达原生审阅页。
    3. **ADR-03 加固重启防重放**：明确持久化 `epoch` 自增规则与接收端 `(epoch, counter)` 严格字典序校验，并补充 `e2ee_v1.json` 跨重启降级 `epoch` 负向向量。
    4. **重塑 M0–M3 垂直切片开发过程**：前置 `M0-03` 实测探针、将 APNs 融入 M1 闭环以尽早达成 Dogfooding、将终端接管（`M2-01`）从 Phase 4 大幅前移、补充离线诊断与输入草稿暂存需求。
- **Verification**:
  - `make verify` 全绿（校验 `envelope.schema.json`、`protocol_frames.json`、`e2ee_v1.json` 与全部 Markdown 链接）。
- **Next Session Notes**:
  - 执行 `M0-02`（本机 Go `1.25.0` 升级至 `1.27+`）与 `M0-03`（实测本机 `pi --mode rpc` 与 `plannotator 0.29.24` 接口并产出 `docs/spike-findings.md`），随后即可无缝启动 `M1-01`。

### 2026-12-20 — Phase 0 Freeze & Cross-Agent Harness (`P0-DOCS`, `P0-HARNESS`)
- **Completed**:
  - 建立零配置 E2EE 中继架构与跨 Agent 治理底座（`AGENTS.md`、黄金向量、`Makefile`、`scripts/verify.sh`、CI）。
  - `protocol/test-vectors/e2ee_v1.json` 初始密文帧已通过 Go 与本机 Apple `CryptoKit` 字节级交叉验算。

---

## 4. Deviations & Escalations

> 如后续任何 Agent 发现已冻结 ADR（`ADR-01`~`ADR-09`）或 `PROTOCOL.md` 存在实际技术障碍，请在此登记问题与备选方案，**严禁私自篡改架构**，待人类决策后再行变更。

- （当前无未决偏差）
