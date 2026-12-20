# Apple APNs 集中推送配置指南（`com.wyq.pipi`）

> Pipi 采用 **「`pipi-relay` 集中托管 `.p8` Auth Key 直推 Apple APNs（HTTP/2 + ES256）」+ 极简脱敏推送载荷** 方案：
> - **最终用户零配置**：无需拥有 Apple Developer 账号，无需在每台电脑上折腾 `.p8` 证书；
> - **开发者安全集中管理**：`.p8` 私钥仅存放在 `pipi-relay` 服务端（`0600`），绝不打包进 `pipid` 或 iOS App；
> - **隐私可控**：`pipid` 仅向中继发送事件类型与主机/项目名等极简脱敏字段，任何代码、Prompt 或 Plan 正文均不离开 E2EE 通道。

---

## 前置条件（仅开发者 / 自编译用户需要）

- 已激活的付费 Apple Developer Program 账号。
- 已规划的 App Bundle ID：**`com.wyq.pipi`**。
- 一台已部署或计划部署 `pipi-relay` 的公网 VPS（见 [docs/setup-relay.md](setup-relay.md)）。
- 一台用于真机验证锁屏推送与快捷审批的 iPhone。

---

## 第一步：在 Apple Developer 后台开启 Push Notifications

1. 登录 [https://developer.apple.com/account/resources/identifiers/list](https://developer.apple.com/account/resources/identifiers/list)。
2. 点击 **+** 注册新 Identifier → 选择 **App IDs** → 类型选 **App**：
   - Description：`Pipi`
   - Bundle ID（Explicit）：`com.wyq.pipi`
3. 在 Capabilities 列表中勾选 **Push Notifications**，点击 Continue 并 Register 保存。

---

## 第二步：创建 `.p8` APNs Auth Key（一钥通用 Sandbox & Production）

> 相比旧版 `.p12` 证书，`.p8` Token 永不过期，且**同一份私钥同时支持 Development（Sandbox）和 Production 环境**。

1. 打开 [https://developer.apple.com/account/resources/authkeys/list](https://developer.apple.com/account/resources/authkeys/list)。
2. 点击 **+** 创建新 Key：
   - Key Name：`Pipi APNs Key`
   - 勾选 **Apple Push Notifications service (APNs)** → Configure：
     - Environment 选择 **Sandbox & Production**（默认）
     - Key Restriction 选择 **Team Scoped (All Topics)** 或限定到 `com.wyq.pipi`。
3. 点击 Register 后**立即下载 `.p8` 文件**（如 `AuthKey_ABC123DEFG.p8`，苹果仅允许下载一次，请妥善离线备份）。
4. 记下 3 个参数：
   - **Key ID**：10 位字符（如 `ABC123DEFG`）
   - **Team ID**：Apple Developer 页面的 10 位字符（如 `1234567890`）
   - **Topic (Bundle ID)**：`com.wyq.pipi`

---

## 第三步：部署 `.p8` 到 `pipi-relay`（严禁分发给宿主机）

按 [docs/setup-relay.md](setup-relay.md) 将 `.p8` 放入中继服务器 `/etc/pipi-relay/keys/apns.p8`（权限 `0600`），并在 `/etc/pipi-relay/config.toml` 配置 `[apns]` 段落：

```toml
[apns]
enabled = true
bundle_id = "com.wyq.pipi"
team_id = "你的10位TeamID"
key_id = "你的10位KeyID"
key_path = "/etc/pipi-relay/keys/apns.p8"
```

> **安全红线**：`.p8` 文件永远只存在于 `pipi-relay` 服务器与开发者离线备份中，**切勿提交到 Git，也切勿分发到用户宿主机**。

---

## 第四步：Xcode 工程侧配置与锁屏快捷审批（Phase 2 / Phase 3）

在创建 `Pipi` Xcode 工程时（Bundle ID：`com.wyq.pipi`）：
1. **Signing & Capabilities** → 点击 `+ Capability` 添加：
   - **Push Notifications**
   - **Background Modes**（勾选 `Remote notifications`）
2. **URL Types（DeepLink）**：
   - Identifier：`com.wyq.pipi.deeplink`
   - URL Schemes：`pipi`
3. **自动区分推送环境（避免 `BadDeviceToken`）**：
   - iOS 端在调用 `POST /v1/push/register` 上报 `deviceToken` 时，通过 `#if DEBUG` 自动附带 `apnsEnv: "sandbox"`，Release / TestFlight 构建附带 `"production"`；
   - `pipi-relay` 按设备记录的 `apnsEnv` 自动路由至 `api.sandbox.push.apple.com` 或 `api.push.apple.com`。
4. **注册交互式通知类别（锁屏一键 Approve）**：
   - App 启动时向 `UNUserNotificationCenter` 注册 `PIPI_PLAN_REVIEW` 类别：
     - `APPROVE_ACTION`（标题：「直接批准」，`options: []` — **无需解锁、后台执行**）；
     - `OPEN_ACTION`（标题：「查看并批注」，`options: [.foreground]` — 解锁进入 `PlannotatorReviewView`）。
   - 后台收到 `APPROVE_ACTION` 时，App 从 Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）读取对应主机的 E2EE 密钥，通过 `POST /v1/relay/rpc` 发送单包加密 `review.approve` 指令，在 1~2 秒内安全放行本地 Plannotator。

---

## 常见错误速查

| APNs 返回原因 | 常见根因 | 排查方式 |
| :--- | :--- | :--- |
| `BadDeviceToken` | Debug 包 Token 发到了 Production 网关（或反之） | 检查设备注册到 `pipi-relay` 的 `apnsEnv` 是否与打包方式一致 |
| `InvalidProviderToken` | `TeamID` / `KeyID` 填错，或 VPS 系统时钟偏差 > 1 小时 | 核对中继 `config.toml` 并确认 VPS 已开启 NTP 对时 |
| `TopicDisallowed` | `apns-topic` 与 `.p8` 所属 Team 或 App ID 不匹配 | 确认 `bundle_id = "com.wyq.pipi"` 且已在开发者后台开启 Push Notifications |
| `Unregistered` | 用户卸载重装 App 或关闭通知导致旧 Token 失效 | `pipi-relay` 收到 HTTP `410` 时自动清理该失效 `deviceToken` |
| 锁屏点「直接批准」无响应 | Keychain 访问级别误设为 `WhenUnlocked`，导致锁屏后台读不到 E2EE 密钥 | 确认 Keychain 项属性为 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` |
