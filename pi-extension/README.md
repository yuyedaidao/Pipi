# `pi-pipi`

Official unified Pi extension for **Pipi** — end-to-end encrypted iOS approval and remote control with zero runtime dependencies.

## Quick Start

```bash
pi install npm:pi-pipi
```

Start `pi` in any project directory and run:

```text
/pipi pair
```

On first run of any `/pipi` command (including `/pipi pair` and `/pipi status`), `pi-pipi` automatically downloads and version-locks the matching `pipid` static binary (`darwin/arm64`, `linux/amd64`, `linux/arm64`) from GitHub Releases, verifies its `SHA256SUMS` digest before atomically installing to `~/.local/share/pipi/bin/pipid`, and automatically hot-reloads any existing `launchd`/`systemd` service or running background daemon upon upgrade. When offline or when a release asset is unavailable, it falls back only to locally installed `pipid` binaries that pass capability checks (`service` and `config` subcommands), avoiding breakage from outdated binaries in `~/.local/bin` or `PATH`.

When running `/pipi pair`, it also initializes `~/.config/pipi/config.toml` automatically, records the current directory in `allowed_roots`, and renders a compact **51×26** QR overlay (`pipi://p/<base64url>`).

After the first successful pairing, it asks once whether to install the `launchd`/`systemd --user` background service so your iPhone can connect even when `pi` is closed. If declined, `pipid` is auto-started detached when `pi` opens.

## Slash Commands

- `/pipi` — Open the interactive multi-level menu (pairing, status, devices/revoke, allowed directories, background service, relay URL) with Tab argument completion
- `/pipi pair [--relay <url>]` — Show compact E2EE QR overlay for iOS pairing (press `c` to copy link, `Esc`/`q` to cancel)
- `/pipi status` — Show `pipid` diagnostics and background service state
- `/pipi devices` — List paired iOS devices
- `/pipi service [install|uninstall|restart|status]` — Manage `launchd`/`systemd --user` auto-start
- `/pipi allow [dir]` — Add a directory (defaults to `cwd`) to `allowed_roots` (sensitive directories like `~/.ssh` are always blocked)
- `/pipi relay [url]` — View or update the relay URL
- `/pipi start` / `/pipi stop` — Start or stop the `pipid` daemon
- `/pipi help` — Show command usage

## Silent Degradation & Environment Overrides

When unpaired or when `pipid` is offline, the extension degrades silently with zero console noise and zero latency impact. Sessions spawned by `pipid`'s own `PiRPCProvider` set `PIPI_BRIDGE_DISABLED=1` and automatically skip the bridge.

- `PIPI_DAEMON_BIN` — Override path to `pipid` binary (highest lookup priority)
- `PIPI_RELEASE_BASE_URL` — Override GitHub Releases download base URL for `pipid` + `SHA256SUMS`
- `PIPI_BRIDGE_URL` — Default: `ws://127.0.0.1:19480/v1/bridge/ws`
- `PIPI_BRIDGE_SECRET_PATH` — Default: `~/.config/pipi/bridge.secret`

## Local Development

```bash
npm ci
npm run typecheck
npm test
```

To test locally inside Pi:

```bash
pi -e /absolute/path/to/Pipi/pi-extension/dist/src/index.js
```
