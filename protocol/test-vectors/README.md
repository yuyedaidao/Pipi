# Protocol Golden Test Vectors

本目录存放 Pipi v1 的**跨语言黄金测试向量（Golden Test Vectors）**，用于确保由不同 Coding Agent 或模型分别实现的 **Go（`relay/`、`daemon/`）**、**Swift 6（`ios-app/`）** 与 **TypeScript（`pi-extension/`）** 在字节级与语义级 100% 互通。

## 文件清单

| 文件 | 覆盖范围 | 必须消费该向量的模块 |
| :--- | :--- | :--- |
| [e2ee_v1.json](e2ee_v1.json) | `X25519 + HMAC-SHA256 + HKDF-SHA256 + AES-256-GCM` 确定性密钥派生、正反向密文、篡改 AAD 与 Nonce 重放负向用例 | `daemon/internal/crypto`, `ios-app/.../Core/Crypto` |
| [jsonl_framing.json](jsonl_framing.json) | Pi RPC 严格 `\n` JSONL 分帧（含 `U+2028` / `U+2029`、UTF-8 多字节、转义换行、>128KB 超长行） | `daemon/internal/agent` (`PiRPCProvider`) |
| [protocol_frames.json](protocol_frames.json) | `PROTOCOL.md` v1 全部核心指令、事件、UI 双向交互、E2EE HTTP/SSE 隧道与 APNs 样本 | `daemon`, `relay`, `ios-app`, `pi-extension` |

## 变更铁律

1. 严禁修改任何黄金测试向量以“凑合”某个有 Bug 的实现；
2. 如确需随协议升级新增或修改向量，必须先更新 [PROTOCOL.md](../PROTOCOL.md) 与 [envelope.schema.json](../schemas/envelope.schema.json)，并保证 Go 与 Swift 单元测试同时全绿通过；
3. `e2ee_v1.json` 内的私钥仅为公开测试向量，**严禁用于任何真实环境**。
