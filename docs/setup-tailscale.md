# [可选直连模式] Tailscale 私有组网配置指南

> [!NOTE]
> **默认零配置说明**：Pipi 默认使用 **零知识 E2EE 中继（`pipi-relay`）**，**绝大多数用户无需安装或配置 Tailscale**，即可在 5G / Wi-Fi 下开箱即用且不与手机代理 App 冲突。
> 本文档仅面向希望**完全绕过公网中继、走私有 WireGuard 点对点直连**的极客/内网场景用户。

> [!WARNING]
> **iOS 单 VPN 槽位冲突提醒**：iOS 系统同一时间仅允许激活一个系统级 VPN（`NEPacketTunnelProvider`）。如果你的 iPhone 日常开启了 **Loon / Surge / Shadowrocket / Clash** 等代理工具，启动官方 Tailscale App 会挤掉当前代理（反之亦然）。存在此冲突时，请直接使用默认的 **`pipi-relay`（443 WSS）** 通道或局域网 mDNS 直连（Phase 5）。

---

## 第一步：在宿主机（Mac / Linux）安装并登录

### macOS
```bash
brew install --cask tailscale
# 登录个人 Tailscale 账号后验证拿到 100.x.y.z 地址
tailscale ip -4
tailscale status
```

### Linux
```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up
```

---

## 第二步：在 iPhone 上安装并登录

1. 在 App Store（非国区账号）安装官方 **Tailscale** App 并登录同一账号。
2. 允许添加 VPN 配置并保持 `Connected` 状态，确认设备列表中可见宿主机。

---

## 第三步：启用 MagicDNS 与 `tailscale serve`（自动合法 HTTPS）

登录 [https://login.tailscale.com/admin/dns](https://login.tailscale.com/admin/dns) 开启 **MagicDNS** 与 **HTTPS Certificates** 后，在宿主机将 `pipid` 的直连端口暴露到私有 Tailnet：

```bash
# 让 pipid 开启可选直连监听（仅绑定 127.0.0.1:19470）
# 再由 Tailscale 在私有 Tailnet 内自动签发 HTTPS 证书并反向代理
tailscale serve --bg --https=8443 http://127.0.0.1:19470
```

随后在宿主机 `~/.config/pipi/config.toml` 中配置直连地址：

```toml
[direct]
enabled = true
listen = "127.0.0.1:19470"
advertise_url = "https://macbook-pro.tailxxxx.ts.net:8443"
```

此时运行 `pipid pair`，二维码中的 `directUrl` 会自动填入该 Tailnet 地址；即使经直连通道，Pipi 依然保持 **X25519 + AES-256-GCM 端到端加密**。

---

## 第四步：外网连通性自检

关闭 iPhone Wi-Fi 仅用 5G，保持 Tailscale 开启，在宿主机执行：

```bash
tailscale ping <你的iPhone设备名或100.x.y.z>
```

- `via <公网IP:端口>`：已打通 **P2P 直连**（通常 20~50ms）。
- `via DERP(...)`：经 Tailscale 中继加密转发（仍可用，延迟取决于节点位置）。

---

## 宿主机防休眠说明（macOS）

`pipid` 已内置**按需防休眠控制器**（仅在存在 `running` / `waiting_review` / `waiting_ui` 会话时自动持有 macOS 防休眠断言，所有会话空闲超时后自动释放），**无需再手动长期运行 `caffeinate -s`**；只需在「系统设置 → 电池 → 选项」中避免合盖立刻断网即可。
