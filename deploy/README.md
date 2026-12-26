# Pipi 跨平台构建与常驻保活部署指南

> **推荐方式**：大多数用户只需安装 Pi 扩展 `pi install npm:pi-pipi` 并在 Pi 内执行 `/pipi pair`（会自动下载校验后的 `pipid` 并引导安装 `launchd`/`systemd` 自启服务）。本文档面向**从源码构建、自托管中继或手动运维 `pipid`** 的场景。

本目录提供宿主机守护进程 `pipid` 与中继服务 `pipi-relay` 的开箱即用常驻保活模板。

---

## 1. 跨平台单文件构建

仓库根目录的 `Makefile` 统一采用 `CGO_ENABLED=0` 与 `-trimpath` 产出无外部动态库依赖的单文件二进制：

```bash
# 构建当前平台（产出 dist/pipid 与 dist/pipi-relay）
make build

# 一次性交叉编译全部目标平台（darwin/arm64, linux/amd64, linux/arm64）并生成 SHA256SUMS
make build-all

# 编译并安装当前平台的 pipid 到 ~/.local/bin/pipid
make install-pipid
```

> 提示：若本机启用了旧版 `gvm` 环境变量导致 `GOROOT` 指向 Go 1.27 以下版本，执行前运行 `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH"`。

---

## 2. macOS 常驻保活（`launchd` LaunchAgent）

首次使用前请先完成宿主机配对并自检：

```bash
make install-pipid
pipid pair
pipid doctor
```

一键安装并启用开机/登录自动拉起与崩溃保活：

```bash
./deploy/launchd/install-macos.sh
```

常用运维命令：

```bash
# 仅预览渲染后的 plist（不写入）
./deploy/launchd/install-macos.sh --dry-run

# 查看运行状态与 PID
launchctl print "gui/$(id -u)/com.wyq.pipid"

# 查看脱敏运行日志
tail -f ~/Library/Logs/pipi/pipid.err.log

# 模拟进程重启并验证自动拉起 + E2EE epoch 递增
launchctl kickstart -k "gui/$(id -u)/com.wyq.pipid"
pipid devices list

# 停止并卸载常驻服务
./deploy/launchd/install-macos.sh --uninstall
```

---

## 3. Linux 常驻保活（`systemd --user`）

将交叉编译产物 `dist/pipid-linux-amd64`（或 `linux-arm64`）复制到 Linux 宿主机的 `~/.local/bin/pipid` 并赋权 `chmod 0755 ~/.local/bin/pipid` 后执行：

```bash
pipid pair
pipid doctor

mkdir -p ~/.config/systemd/user
cp deploy/systemd/pipid.service ~/.config/systemd/user/pipid.service
systemctl --user daemon-reload
systemctl --user enable --now pipid.service

# 强烈建议：开启 linger，确保宿主机重启后无需手动 SSH 登录即自动拉起 pipid
sudo loginctl enable-linger "$USER"
```

常用运维命令：

```bash
# 查看状态与日志
systemctl --user status pipid.service
journalctl --user -u pipid.service -f

# 重启并验证 E2EE send_epoch 自动持久化递增
systemctl --user restart pipid.service
pipid devices list
```

---

## 4. VPS 中继服务（`pipi-relay`）

中继系统级模板位于 `deploy/systemd/pipi-relay.service`，完整部署与 Caddy/Nginx 443 TLS 配置步骤请参阅 [docs/setup-relay.md](../docs/setup-relay.md)。

---

## 5. 设备吊销与补同步

当手机丢失或需要取消授权时，在宿主机执行：

```bash
# 查看当前已配对设备及持久化 send_epoch / recv_epoch
pipid devices list

# 吊销指定设备（本地 SQLite 立即生效 + 同步通知 pipi-relay 踢线并清理 APNs）
pipid devices revoke <deviceId>

# 若此前离线吊销（--offline）或中继临时不可达，网络恢复后重复执行同一命令即可幂等补同步至中继
pipid devices revoke <deviceId>

# 一键吊销全部活跃设备
pipid devices revoke --all
```
