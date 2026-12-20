# `pipi-relay` 零知识中继部署指南

> **为什么需要 `pipi-relay`**：为了让最终用户（包括你在 5G + 日常代理 App 下的 iPhone）做到**真正零网络配置、零 iOS VPN 冲突、免自配 Apple `.p8` 推送密钥**，Pipi 采用极简单文件 Go 零知识中继服务。所有业务载荷均在 `pipid` 与 iPhone 之间通过 **X25519 + AES-256-GCM 端到端加密（E2EE）**，中继仅做密文盲路由与脱敏 APNs 代推，支持开发者统一托管，也支持任意用户一键自托管。

---

## 1. 服务器前置要求

- 一台具备公网 IP 的轻量 Linux VPS（1C 512MB 即可轻松支撑个人与小团队并发，内存占用 <30MB）。
- 一个解析到该 VPS 的域名（如 `relay.pipi.example.com`），用于自动签发 HTTPS / WSS 443 证书（推荐使用 Caddy 或 Nginx 反代，或直接内置 ACME TLS）。
- 如需启用集中 Apple APNs 推送，请按 [docs/setup-apns.md](setup-apns.md) 准备好 `.p8` 私钥。

---

## 2. 编译与目录规划（Phase 1 交付后执行）

在开发机交叉编译 `linux/amd64` 或 `linux/arm64` 单文件二进制并上传至 VPS：

```bash
# 示例（Phase 1 落库后）
cd relay
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o pipi-relay ./cmd/pipi-relay
```

在 VPS 上准备运行目录与安全权限：

```bash
sudo mkdir -p /opt/pipi-relay /etc/pipi-relay/keys /var/lib/pipi-relay
sudo useradd --system --no-create-home --shell /usr/sbin/nologin pipirelay
sudo chown -R pipirelay:pipirelay /etc/pipi-relay /var/lib/pipi-relay
sudo chmod 700 /etc/pipi-relay /etc/pipi-relay/keys
```

将申请好的 Apple `.p8` 私钥放置于 `/etc/pipi-relay/keys/apns.p8`，严格收紧权限：

```bash
sudo chmod 600 /etc/pipi-relay/keys/apns.p8
sudo chown pipirelay:pipirelay /etc/pipi-relay/keys/apns.p8
```

---

## 3. 中继配置文件示例（`/etc/pipi-relay/config.toml`）

```toml
[server]
# 仅监听本机回环，前置交由 Caddy / Nginx 终结 443 TLS
listen = "127.0.0.1:18443"
public_url = "https://relay.pipi.example.com"
data_dir = "/var/lib/pipi-relay"

[limits]
pair_ttl_seconds = 300
pair_max_attempts = 3
max_frame_bytes = 4194304 # 4MB 单帧上限（覆盖 Plannotator 资源与 RPC 块）
rpc_timeout_seconds = 8   # /v1/relay/rpc 锁屏后台快捷审批超时

[apns]
enabled = true
bundle_id = "com.wyq.pipi"
team_id = "你的10位TeamID"
key_id = "你的10位KeyID"
key_path = "/etc/pipi-relay/keys/apns.p8"
```

---

## 4. 前置 443 TLS 反向代理（推荐 Caddy）

使用 Caddy 自动签发与续期 Let's Encrypt 证书，原生完美支持 WebSocket（WSS）：

```caddyfile
relay.pipi.example.com {
    reverse_proxy 127.0.0.1:18443
}
```

> 安全说明：Caddy 终结外层 HTTPS/WSS 仅用于穿越公网防火墙与代理工具（标准 443 端口），内层载荷始终由 `pipid` 与 iPhone 端到端加密（AES-256-GCM），即便在反代层抓包也只能看到不可解密的密文。

---

## 5. `systemd` 常驻保活模板（`/etc/systemd/system/pipi-relay.service`）

```ini
[Unit]
Description=Pipi Zero-Knowledge E2EE Relay
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=pipirelay
Group=pipirelay
ExecStart=/opt/pipi-relay/pipi-relay --config /etc/pipi-relay/config.toml
Restart=always
RestartSec=2
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/lib/pipi-relay

[Install]
WantedBy=multi-user.target
```

启用并检查状态：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now pipi-relay
curl -fsS https://relay.pipi.example.com/healthz
```

---

## 6. 宿主机 `pipid` 对接方式

- **普通用户（零配置）**：`pipid` 内置默认中继地址，直接运行 `pipid pair` 即可扫码连接，无需任何手动配置。
- **自托管用户**：在宿主机 `~/.config/pipi/config.toml` 中覆盖 `relay.url = "https://your-relay.example.com"` 即可无缝切换到个人私有中继。
