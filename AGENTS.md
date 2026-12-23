# AGENTS.md — Pipi Engineering Contract

> Single Source of Truth for ALL AI coding agents and models (Claude Code, Codex, Cursor, Pi, Antigravity, Gemini CLI, etc.) working in `/Users/wyq/Work/Project/2026/Pipi`.

## 1. Session Boot Protocol (Mandatory)
Before modifying any file, execute this sequence:
1. Read this file (`AGENTS.md`).
2. Read `docs/PROGRESS.md` to identify the exact **current atomic Task** and recent handoff notes.
3. Read the target task definition in `docs/TASKS.md`, plus only the relevant sections of `docs/architecture.md`, `protocol/PROTOCOL.md`, and (for iOS tasks) `docs/ios-design.md`.
4. Implement **exactly one atomic Task** at a time. Stay strictly inside its declared file scope.
5. Run `make verify` (and task-specific tests) until **100% green**.
6. Update `docs/PROGRESS.md` (status + concise handoff entry) before finishing.

## 2. Non-Negotiable Architectural Invariants
Violating any invariant below is a blocking defect. Do NOT "simplify" or bypass them:
1. **Zero-Knowledge E2EE Relay & Persistent Epoch (`ADR-02`, `ADR-03`)**: `pipi-relay` MUST NEVER decrypt, log, or persist user prompts, code, tool outputs, or Plannotator plans. All business frames use `X25519 + HKDF-SHA256 + AES-256-GCM` with AAD binding and monotonic Nonce (`uint32_be(epoch) || uint64_be(counter)`). Both `pipid` and `ios-app` MUST persist `epoch` and increment `epoch += 1` on every process restart/reconnect; receivers MUST enforce strict lexicographical `(epoch, counter)` growth to eliminate AES-GCM Nonce reuse after restarts.
2. **APNs `.p8` Isolation & No Blind Lock-Screen Approval (`ADR-05`)**: Apple `.p8` private keys live ONLY on `pipi-relay` (`0600`). NEVER distribute `.p8` to `pipid`, NEVER bundle into `ios-app`, NEVER commit secrets. Push triggers carry ONLY scrubbed metadata (no code/plan text). Lock-screen notifications open the native `PlanReviewView` after Face ID/unlock rather than blind unauthenticated approval.
3. **Protocol Single Source of Truth**: Any cross-end field or message change MUST first update `protocol/PROTOCOL.md`, `protocol/schemas/`, and `protocol/test-vectors/` before code changes.
4. **Cross-Language Golden Vectors**: Go (`daemon/`, `relay/`) and Swift (`ios-app/`) crypto and protocol unit tests MUST load and pass the exact same files in `protocol/test-vectors/` (`e2ee_v1.json`, `jsonl_framing.json`, `protocol_frames.json`).
5. **Plannotator Native Adapter & Anti-SSRF (`ADR-04`)**: iOS renders Plan review and paragraph comments natively in SwiftUI via structured E2EE commands (`review.fetch`, `review.approve`, `review.deny`) — NO WebView HTTP/SSE tunneling. `pipid` MUST isolate all upstream Plannotator HTTP calls inside `internal/plannotator/`, support both session-bound and standalone cross-agent reviews (`sessionId == null`), validate `reviewId` against the active watcher allowlist, and connect strictly to `127.0.0.1` only.
6. **Pi RPC Strict `\n` Framing (`ADR-06`)**: Go code parsing `pi --mode rpc` stdout MUST use `bufio.Reader.ReadBytes('\n')` with a 16MB safety cap. NEVER use `bufio.Scanner` or scanners that split on `U+2028`/`U+2029` or choke at 64KB.
7. **Workspace Root Sandbox**: `session.create` (`cwd`) and `resumeSessionPath` MUST be canonicalized with `filepath.EvalSymlinks` and verified inside `allowed_roots`.
8. **ADR Change Gate**: Do NOT silently overturn frozen ADRs (`ADR-01`–`ADR-09` in `docs/architecture.md`) or add heavy third-party dependencies. If genuinely blocked, log the issue in `docs/PROGRESS.md` (`Deviations & Escalations`) and ask the user.

## 3. Target Toolchains & Stack Guardrails
- **Go (`relay/`, `daemon/`)**: Target **Go 1.27+** (latest stable; use stdlib `crypto/ecdh`, `crypto/hkdf`, `crypto/aes`, `crypto/cipher`). Build with `CGO_ENABLED=0`; use pure-Go SQLite (`modernc.org/sqlite`). All tests must pass `go test -race ./...` and `.golangci.yml`.
- **iOS (`ios-app/`)**: Target **iOS 26.0+ / Xcode 27.2+ (`project.xcproj` JSON format + Local SPM `Package.swift`, no Tuist) / Swift 6** strict concurrency (`Sendable`, `actor`). Follow `docs/ios-design.md` (native Liquid Glass for floating controls, ChatGPT/Antigravity-inspired minimalist reading canvas, adaptive Light/Dark). Use Apple native `CryptoKit`, `Security` Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), `URLSessionWebSocketTask`, and `Swift Testing` (rely on system keyboard dictation instead of custom `SFSpeechRecognizer`); for complex parsing (e.g., Markdown via `swiftlang/swift-markdown`), prefer mature Swift 6-compatible SPM libraries isolated inside their dedicated Local SPM module (`docs/ios-design.md` §3.4). Pass `.swiftlint.yml`.
- **Pi Extension (`pi-extension/`)**: Minimal TypeScript. When `pipid` is offline, degrade silently with zero console noise and zero latency impact; reconnect with exponential backoff using idempotent `clientSessionKey`.

## 4. Verification Commands (Definition of Done)
Never claim a task is complete without running and passing:
- `make verify` — Full repository gate (secrets scan, JSON/Schema/vector validation, doc link check, plus Go/TS/Swift checks for initialized modules).
- `make verify-go` — `go vet`, `go test -race ./...`, `golangci-lint` (when installed).
- `make verify-secrets` — Secret & private key leak scanner.

## 5. Key Repository Map
- `docs/prd.md` — Product scope (streamlined M1 Alpha / M2 Beta vs Non-goals) and iOS pages.
- `docs/architecture.md` — ADRs (`ADR-01`–`ADR-09`), module boundaries, security model.
- `docs/ios-design.md` — iOS 26+ Design System (Liquid Glass), Local SPM + Xcode 27 `project.xcproj` architecture, Swift 6/SwiftUI coding & testing standards.
- `protocol/PROTOCOL.md` — Wire protocol v1 specification.
- `protocol/schemas/` & `protocol/test-vectors/` — Machine-verifiable schemas & golden vectors.
- `docs/TASKS.md` — Atomic task breakdown (`M0-01`–`M2-04`) with exact DoD.
- `docs/PROGRESS.md` — Live task status and cross-session handoff log.
- `docs/setup-relay.md` / `docs/setup-apns.md` / `docs/setup-tailscale.md` — Deployment guides.

## 6. Git & Handoff Hygiene
- Use Conventional Commits (`feat(daemon): ...`, `fix(ios): ...`, `docs(protocol): ...`, `chore(ci): ...`).
- Keep PRs/commits focused on one atomic Task ID (reference `[M1-02]` in commit body or `docs/PROGRESS.md`).
- Never commit `*.p8`, `*.pem`, `*.key`, `config.toml`, `bridge.secret`, or `*.db*`.

## 7. Recommended Model & Thinking Effort
Select model and thinking level by task risk (full table in [docs/roadmap.md](docs/roadmap.md)):
- **High-risk security / concurrency** (`M1-02`, `M1-03`, `M1-05`, `M1-08`): **Gemini 4 Neon (High)** or **Gemini 4 Carbon (High)**.
- **Standard core development** (`M1-01`, `M1-04`, `M1-06`, `M1-09`, `M1-10`, `M2-02`–`M2-04`): **Gemini 4 Neon (Medium)** or **Orchestrator (Neon)**.
- **Cross-file integration / hard debugging** (`M1-07`, crypto/Swift 6 bugs): **Orchestrator (Carbon)** or **Gemini 4 Carbon (High)** (escalate to **Neon XHigh** only for extreme blockers).
- **Scaffolding / packaging / docs / small fixes / commits** (`M2-01`, docs, CI): **Gemini 4 Hydrogen (Medium / Low)** or **Gemini 4 Neon (Low)**.
