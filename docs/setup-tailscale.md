# Tailscale 安装与私有组网配置指南

> **为什么选用 Tailscale**：Pi 拥有宿主机的完整 `bash` 执行权限，绝不应将控制端口暴露到公网。Tailscale 基于 WireGuard 构建点对点加密私有网络（Tailnet），个人免费版支持 100 台设备，既免去买公网服务器与配置防火墙的麻烦，又能为手机与电脑提供极低延迟的加密直连。

---

## 第一步：在 Mac 宿主机安装并登录

1. 推荐使用官网独立安装包或 App Store 安装 Tailscale（独立版支持完整的 CLI 与自启体验）：
   - 官网下载：[https://tailscale.com/download/mac](https://tailscale.com/download/mac)
   - 或 Homebrew 安装：
     ```bash
     brew install --cask tailscale
     ```
2. 启动 Tailscale 应用，点击顶部菜单栏的 Tailscale 图标 → **Log in**，用你的个人账号（Apple / GitHub / Google 等）完成登录。
3. 开启 CLI 快捷命令（便于后续运行自检与查看 IP）：
   ```bash
   # 如果使用官网安装包，CLI 位于 App 包内，可做软链（可选）
   sudo ln -sf /Applications/Tailscale.app/Contents/MacOS/Tailscale /usr/local/bin/tailscale
   ```
4. 验证 Mac 已拿到 `100.x.y.z` 私有地址：
   ```bash
   tailscale ip -4
   tailscale status
   ```

---

## 第二步：在 iPhone 上安装并登录

1. 在 App Store 搜索并安装官方 **Tailscale** App。
2. 使用**与 Mac 完全相同的账号**登录。
3. 按系统弹窗提示允许添加 VPN 配置，并打开开关（Connected 状态）。
4. 在 App 首页的设备列表中，确认能看到你的 Mac 及其 `100.x.y.z` 地址。

> 功耗说明：Tailscale 仅对发往 `100.64.0.0/10` 网段的流量走加密隧道，普通日常流量（微信、网页、视频）不走代理，全天保持开启几乎无额外耗电。

---

## 第三步：启用 MagicDNS 与 HTTPS（推荐）

登录 Tailscale 管理后台 [https://login.tailscale.com/admin/dns](https://login.tailscale.com/admin/dns)：
1. 开启 **MagicDNS**：开启后你的 Mac 会拥有稳定的私有域名（如 `macbook-pro.tailxxxx.ts.net`），不用记 IP。
2. 开启 **HTTPS Certificates**（页面底部）：
   - 开启后可通过 `tailscale serve` 自动为 `pipid` 颁发受 iOS 系统完全信任的合法 HTTPS 证书（无需在 iPhone 手动信任自签名证书，彻底消除 `WKWebView` 和 `URLSessionWebSocketTask` 的 ATS / TLS 报错）。

推荐的零证书烦恼暴露方式（供 Phase 1 启用）：
```bash
# 让 pipid 只监听本机 127.0.0.1:19470
# 再由 Tailscale 在你的私有 Tailnet 内自动签发 HTTPS 反向代理到该端口（仅你的设备可见，不对公网开放）
tailscale serve --bg --https=8443 http://127.0.0.1:19470
```
执行后 Tailscale 会打印一个形如 `https://macbook-pro.tailxxxx.ts.net:8443` 的地址——**这就是后续填入 `pipid pair` 二维码的 `baseUrl`**！

---

## 第四步：外网连通性自检

1. 关闭 iPhone 的 Wi-Fi，仅保留 4G/5G 蜂窝网络，并确认 Tailscale 保持开启。
2. 在 Mac 上检查与 iPhone 的连通性与连接方式：
   ```bash
   tailscale ping <你的iPhone设备名或100.x.y.z>
   ```
   - 看到 `pong ... via <公网IP:端口>` 表示已打通 **P2P 直连**（延迟通常 20~50ms，最理想）；
   - 看到 `via DERP(...)` 表示经过中继转发（依然端到端加密可用，常见于对称 NAT 或严格公司防火墙）。

---

## 第五步：未来扩展到 Linux 远程开发机（Phase 5 参考）

在任意一台 Ubuntu / Debian / CentOS Linux 机器上只需两条命令即可加入同一个私有网络：

```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up
```

登录后同样运行 `tailscale serve --bg --https=8443 http://127.0.0.1:19470` 并执行 `pipid pair`，用 iPhone 的 Pipi 扫一下即可纳入多机管理列表。

---

## 宿主机防休眠提示（macOS 专用）

Mac 合盖或长时间无操作进入睡眠会断开网络，导致无法远程唤醒任务。当你需要离席让 Mac 持续待命时，建议：
- 在「系统设置 → 电池 → 选项」中开启**接入电源时防止显示器关闭后自动进入睡眠**；
- 或在终端用系统自带工具保持运行期不休眠：
  ```bash
  caffeinate -s pipid start
  ```
