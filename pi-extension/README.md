# `@pipi/pi-extension`

Minimal TypeScript Pi CLI extension that seamlessly bridges local terminal `pi` sessions to `pipid` over `127.0.0.1` with `0600` `bridge.secret` authentication (`M2-02`, see [`protocol/PROTOCOL.md`](../protocol/PROTOCOL.md)).

## Characteristics

- **Zero runtime dependencies**: uses Node built-in `http`, `crypto`, `fs`, and `path`.
- **Silent degradation**: when `pipid` is not running (or `bridge.secret` does not exist yet), degrades silently with zero console noise and zero startup latency.
- **Automatic takeover (`<= 5s`)**: reconnects with bounded exponential backoff (`500ms -> 4s`) and sends a stable `clientSessionKey = sha256(sessionFilePath)` so `pipid` restarts idempotently reuse the same `sessionId` with no duplicate entries in iOS.

## Build & Verify

```bash
npm ci
npm run typecheck
npm test
```

## Loading in Pi CLI

To enable globally for all terminal `pi` sessions, add a one-line loader in `~/.pi/agent/extensions/pipi-bridge.ts`:

```ts
export { default } from "/absolute/path/to/Pipi/pi-extension/dist/src/index.js";
```

Or load for a single session via `pi -e /absolute/path/to/Pipi/pi-extension/dist/src/index.js`. Sessions spawned by `pipid`'s own `PiRPCProvider` set `PIPI_BRIDGE_DISABLED=1` and automatically skip the bridge to avoid duplicates. Optional environment overrides:

- `PIPI_BRIDGE_URL` (default: `ws://127.0.0.1:19480/v1/bridge/ws`, or `[bridge].listen` in `~/.config/pipi/config.toml`)
- `PIPI_BRIDGE_SECRET_PATH` (default: `~/.config/pipi/bridge.secret`, or `[bridge].secret_path` in `~/.config/pipi/config.toml`)
