# Apple APNs 直推配置指南（`com.wyq.pipi`）

> Pipi 采用 **宿主机 `pipid` 直连 Apple APNs（HTTP/2 + ES256 `.p8` Auth Key）** 方案，不经过任何第三方推送平台，也无需额外部署中转后端服务器。

---

## 前置条件

- 已激活的付费 Apple Developer Program 账号。
- 已规划的 App Bundle ID：**`com.wyq.pipi`**。
- 一台用于真机调试推送的 iPhone（注：Xcode 较新版本的模拟器也支持部分本地/模拟 APNs 测试，但真机验证锁屏推送最准确）。

---

## 第一步：在 Apple Developer 后台开启 Push Notifications

1. 登录 [https://developer.apple.com/account/resources/identifiers/list](https://developer.apple.com/account/resources/identifiers/list)。
2. 点击 **+** 注册新 Identifier → 选择 **App IDs** → 类型选 **App**：
   - Description：`Pipi`
   - Bundle ID（Explicit）：`com.wyq.pipi`
3. 在 Capabilities 列表中勾选 **Push Notifications**（推送通知），点击 Continue 并 Register 保存。

---

## 第二步：创建 `.p8` APNs Auth Key（一钥通用所有环境）

> 相比旧版 `.p12` 证书，`.p8` Token 永不过期，且**同一份私钥同时支持 Development（Sandbox）和 Production 环境**，最适合个人多机部署。

1. 打开 [https://developer.apple.com/account/resources/authkeys/list](https://developer.apple.com/account/resources/authkeys/list)。
2. 点击 **+** 创建新 Key：
   - Key Name：`Pipi APNs Key`
   - 勾选 **Apple Push Notifications service (APNs)** → 点击 Configure：
     - Environment 选择 **Sandbox & Production**（默认）
     - Key Restriction 选择 **Team Scoped (All Topics)** 或限定到你的 App。
3. 点击 Register 后，**立即下载 `.p8` 文件**（如 `AuthKey_ABC123DEFG.p8`）——苹果只允许下载一次，请妥善备份。
4. 记下以下 3 个参数：
   - **Key ID**：页面上显示的 10 位字符（例如 `ABC123DEFG`）
   - **Team ID**：Apple Developer 页面右上角或 Membership 页面的 10 位字符（例如 `1234567890`）
   - **Topic (Bundle ID)**：`com.wyq.pipi`

---

## 第三步：安全存放 `.p8` 文件并配置 `pipid`

在每台需要推送能力的宿主机（Mac 或 Linux）上执行：

```bash
mkdir -p ~/.config/pipi/keys
mv ~/Downloads/AuthKey_ABC123DEFG.p8 ~/.config/pipi/keys/apns.p8

# 强制收紧文件权限为仅当前用户可读（pipid 启动时会校验此权限）
chmod 700 ~/.config/pipi ~/.config/pipi/keys
chmod 600 ~/.config/pipi/keys/apns.p8
```

未来在 `~/.config/pipi/config.toml` 中填入如下段落（示例，Phase 1/3 正式启用）：

```toml
[apns]
enabled = true
bundle_id = "com.wyq.pipi"
team_id = "你的10位TeamID"
key_id = "你的10位KeyID"
key_path = "/Users/wyq/.config/pipi/keys/apns.p8"
```

> **切勿提交到 Git**：`.p8` 文件和 `config.toml` 永远只放在 `~/.config/pipi/` 下，绝不放进代码仓库。

---

## 第四步：Xcode 工程侧配置要点（Phase 2 / Phase 3）

在创建 `Pipi` Xcode 工程时（Bundle ID 为 `com.wyq.pipi`）：
1. **Signing & Capabilities** → 点击 `+ Capability` 添加：
   - **Push Notifications**
   - **Background Modes**（勾选 `Remote notifications`）
2. **URL Types（DeepLink）**：
   - Identifier：`com.wyq.pipi.deeplink`
   - URL Schemes：`pipi`
3. **自动区分推送环境（关键避坑）**：
   - Xcode 直接真机运行（Debug 构建）拿到的 `deviceToken` 必须推送到 **`api.sandbox.push.apple.com`**；
   - TestFlight / Ad-Hoc / Release 归档包拿到的 `deviceToken` 必须推送到 **`api.push.apple.com`**。
   - iOS 端在调用 `device.register_apns` 上报 Token 时，根据编译宏自动附带 `apnsEnv: "sandbox"`（`#if DEBUG`）或 `"production"`，宿主机 `pipid` 按设备维度自动路由到对应 Apple 网关，彻底避免 `BadDeviceToken` 错误。

---

## 常见错误速查

| APNs 返回原因 | 常见根因 | 排查方式 |
| :--- | :--- | :--- |
| `BadDeviceToken` | Debug 包的 Token 发到了 Production 网关（或反之） | 检查 `device.register_apns` 上报的 `apnsEnv` 字段是否与打包方式一致 |
| `InvalidProviderToken` | `TeamID` / `KeyID` 填错，或宿主机系统时钟偏差 > 1 小时 | 核对 `config.toml` 并确认宿主机已开启 NTP 自动对时 |
| `TopicDisallowed` | `apns-topic` Header 与 `.p8` 所属 Team 或 App ID 不匹配 | 确认 `bundle_id = "com.wyq.pipi"` 且已在开发者后台勾选 Push Notifications |
| `Unregistered` | 用户卸载重装 App 或关闭推送导致旧 Token 失效 | `pipid` 收到 HTTP `410` 时自动清理该失效 `deviceToken` |
