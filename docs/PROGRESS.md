# Pipi 工程进度与跨会话交接看板（PROGRESS）

> **强制规则**：任何 Agent / 模型在完成一个原子 Task 或遇到阻塞时，必须更新本文件后再结束会话。下一会话接手时以此文件为唯一进度基准。

---

## 1. Current Snapshot

- **Current Phase**: Phase 0（文档冻结 + 跨 Agent 工程治理底座已完成，即将进入 Phase 1）
- **Last Completed Task**: `P0-HARNESS`（跨 Agent 治理规则、原子任务拆解、黄金 E2EE 测试向量、门禁脚本与 CI）
- **Next Recommended Task**: **`P1-01`**（初始化 Go 1.27 工程骨架与共享协议模型）
- **Active Blockers / Prerequisites**:
  1. 本机 Homebrew Go 当前为 `1.21.0`，开始 `P1-01` 前建议执行 `brew upgrade go` 升级至 **Go 1.27+**（或确认 `GOTOOLCHAIN=auto` 联网自动拉取 Go 1.27）。
  2. 部署公网 `pipi-relay` 前需准备一台支持 443 TLS 的 VPS 与域名（本地开发测试 `P1-01`~`P1-08` 可先跑本地环回，不阻塞编码）。

---

## 2. Task Status Matrix

| Task ID | 标题 | 状态 | Commit | 备注 |
| :--- | :--- | :---: | :---: | :--- |
| `P0-DOCS` | Phase 0 零配置 E2EE 架构、PRD、协议 v1 与部署文档冻结 | `[x]` | pending | 已完成全套 8 份文档对齐 |
| `P0-HARNESS` | 跨 Agent 治理底座（AGENTS.md / TASKS / 黄金向量 / CI / 门禁） | `[x]` | pending | E2EE 黄金向量已通过 Go + Apple CryptoKit 交叉验算 |
| `P1-01` | 初始化 Go 1.27 工程骨架与共享协议模型 | `[ ]` | — | 下一个待执行任务 |
| `P1-02` | E2EE 密码学引擎与跨语言黄金向量验证 | `[ ]` | — | 需跑通 `protocol/test-vectors/e2ee_v1.json` |
| `P1-03` | `pipi-relay` 配对撮合与零知识 WSS 盲路由 | `[ ]` | — | 含 `/v1/relay/rpc` 锁屏后台短连接 |
| `P1-04` | `pipid` 配置管理、SQLite 持久化与设备配对 CLI | `[ ]` | — | 纯 Go `modernc.org/sqlite` |
| `P1-05` | `agent.Provider` 抽象与 `PiRPCProvider` 核心实现 | `[ ]` | — | 需跑通 `jsonl_framing.json` |
| `P1-06` | Pi JSONL 历史会话树索引、分页快照与 Git Worktree 并发隔离 | `[ ]` | — | — |
| `P1-07` | Plannotator 监听、E2EE HTTP/SSE 隧道转发与 Diff Review | `[ ]` | — | 严格 `127.0.0.1` 防 SSRF |
| `P1-08` | 按需防休眠控制器与 Phase 1 端到端集成验收 | `[ ]` | — | — |
| `P2-01` | Swift 6 Xcode 工程与 `Core/Protocol` + `Core/Crypto` | `[ ]` | — | 需跑通 `e2ee_v1.json` & `protocol_frames.json` |
| `P2-02` | `RemoteTransport` 抽象与 `RelayWSTransport` 补帧状态机 | `[ ]` | — | — |
| `P2-03` | 主机列表与零配置二维码 E2EE 配对页 | `[ ]` | — | — |
| `P2-04` | 会话列表、历史 JSONL 续跑与新建任务流 | `[ ]` | — | 含 Plan-Only & Worktree 提示 |
| `P2-05` | 流式对话页（33ms 合帧 + Steer/Follow-up + 端侧语音 + UI 弹窗） | `[ ]` | — | — |
| `P2-06` | 顶栏 Context 用量条 + 模型/Thinking 胶囊 + Diff Review | `[ ]` | — | — |
| `P2-07` | `PlannotatorReviewView`（`WKURLSchemeHandler` E2EE 隧道） | `[ ]` | — | — |
| `P3-01` | `pipi-relay` 集中 `.p8` APNs 网关 | `[ ]` | — | — |
| `P3-02` | `pipid` 脱敏推送触发接入 | `[ ]` | — | — |
| `P3-03` | iOS 推送注册、锁屏交互式快捷 Approve 与 DeepLink 路由 | `[ ]` | — | — |
| `P4-01` | `pipid` 本地 `PiBridgeProvider`（127.0.0.1 + 幂等注册） | `[ ]` | — | — |
| `P4-02` | TypeScript `pi-extension` 静默降级与指数退避重连 | `[ ]` | — | — |
| `P5-01` | 跨平台交叉编译、保活模板与设备吊销打磨 | `[ ]` | — | — |
| `P5-02` | 局域网 Bonjour/mDNS 直连快路径与可选 Tailscale 切换 | `[ ]` | — | — |
| `P5-03` | 截图/图片附件加密上传（`attachments`） | `[ ]` | — | — |
| `P5-04` | iOS Live Activities 灵动岛 Widget Extension | `[ ]` | — | — |

---

## 3. Session Handoff Log

### 2026-12-20 — Phase 0 Freeze & Cross-Agent Harness (`P0-DOCS`, `P0-HARNESS`)
- **Completed**:
  - 调研市面手机远程控制 Agent 产品并完成架构升级：由“纯 Tailscale 直连 + 宿主机 `.p8`”升级为“用户零配置 + 零知识 E2EE 中继 (`pipi-relay`) + 集中 APNs 代推 + `WKURLSchemeHandler` (`pipi-review://`) 隧道 + `agent.Provider` + SQLite/JSONL 历史续跑”。
  - 建立跨 Agent 治理底座：`AGENTS.md`、`CLAUDE.md`、`docs/TASKS.md`、`docs/PROGRESS.md`、`protocol/schemas/`、`protocol/test-vectors/`、`Makefile`、`scripts/verify.sh`、`scripts/check-secrets.sh`、`.golangci.yml`、`.swiftlint.yml`、`.githooks/pre-commit`、`.github/workflows/ci.yml`。
- **Verification**:
  - `protocol/test-vectors/e2ee_v1.json` 已通过 Go 与本机 Apple `CryptoKit`（Swift）字节级交叉验算。
  - `make verify` 全绿。
- **Next Session Notes**:
  - 优先升级宿主机 Go 至 **Go 1.27+**（当前 `/opt/homebrew/bin/go` 为 `1.21.0`），然后按 `docs/TASKS.md` 执行 `P1-01`。

---

## 4. Deviations & Escalations

> 如后续任何 Agent 发现已冻结 ADR（`ADR-01`~`ADR-09`）或 `PROTOCOL.md` 存在实际技术障碍，请在此登记问题与备选方案，**严禁私自篡改架构**，待人类决策后再行变更。

- （当前无未决偏差）
