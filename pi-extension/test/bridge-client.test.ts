import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import type { Duplex } from "node:stream";
import { describe, it } from "node:test";
import pipiBridgeExtension, {
  BRIDGE_SECRET_HEADER,
  PipiBridgeClient,
  computeClientSessionKey,
  deriveTitleFromPrompt,
  extractSessionTitle,
  type BridgeCommandFrame,
  type BridgeRegisteredFrame,
  type PiExtensionAPI,
  type PiExtensionContext,
} from "../src/index.js";

/**
 * Minimal RFC 6455 loopback mock server matching `PiBridgeProvider` wire behavior
 * so unit tests run with zero external npm dependencies.
 */
class MockBridgeServer {
  public readonly server: http.Server;
  public readonly receivedFrames: Array<Record<string, unknown>> = [];
  public readonly sessionsByClientKey = new Map<string, string>();
  public readonly activeSockets = new Set<Duplex>();
  public secret: string;
  public port = 0;

  constructor(secret: string) {
    this.secret = secret;
    this.server = http.createServer((_req, res) => {
      res.writeHead(404);
      res.end();
    });

    this.server.on("upgrade", (req, socket, head) => {
      const provided = req.headers[BRIDGE_SECRET_HEADER.toLowerCase()];
      if (provided !== this.secret) {
        socket.write("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n");
        socket.destroy();
        return;
      }

      const key = req.headers["sec-websocket-key"];
      if (typeof key !== "string") {
        socket.destroy();
        return;
      }
      const accept = crypto
        .createHash("sha1")
        .update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
        .digest("base64");

      socket.write(
        "HTTP/1.1 101 Switching Protocols\r\n" +
          "Upgrade: websocket\r\n" +
          "Connection: Upgrade\r\n" +
          `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
      );

      this.activeSockets.add(socket);
      let buf: Buffer = head.length > 0 ? Buffer.from(head) : Buffer.alloc(0);

      const processBuf = () => {
        while (buf.length >= 2) {
          const opcode = buf[0] & 0x0f;
          const masked = (buf[1] & 0x80) !== 0;
          let len = buf[1] & 0x7f;
          let offset = 2;
          if (len === 126) {
            if (buf.length < 4) return;
            len = buf.readUInt16BE(2);
            offset = 4;
          } else if (len === 127) {
            if (buf.length < 10) return;
            len = Number(buf.readBigUInt64BE(2));
            offset = 10;
          }
          const maskLen = masked ? 4 : 0;
          if (buf.length < offset + maskLen + len) return;

          const rawPayload = buf.subarray(offset + maskLen, offset + maskLen + len);
          const payload = Buffer.allocUnsafe(len);
          if (masked) {
            const mask = buf.subarray(offset, offset + 4);
            for (let i = 0; i < len; i++) {
              payload[i] = rawPayload[i] ^ mask[i & 3];
            }
          } else {
            rawPayload.copy(payload);
          }
          buf = buf.subarray(offset + maskLen + len);

          if (opcode === 0x8) {
            socket.end();
            return;
          }
          if (opcode === 0x1) {
            const msg = JSON.parse(payload.toString("utf8")) as Record<string, unknown>;
            this.receivedFrames.push(msg);
            if (msg.type === "bridge.register" && typeof msg.clientSessionKey === "string") {
              const existing = this.sessionsByClientKey.get(msg.clientSessionKey);
              const reused = existing !== undefined;
              const sessionId = existing ?? `sess_br_${msg.clientSessionKey.slice(0, 12)}`;
              this.sessionsByClientKey.set(msg.clientSessionKey, sessionId);
              this.sendText(socket, JSON.stringify({
                type: "bridge.registered",
                sessionId,
                reused,
                latestSeq: reused ? 3 : 0,
              } satisfies BridgeRegisteredFrame));
            }
          }
        }
      };

      socket.on("data", (chunk: Buffer) => {
        buf = buf.length === 0 ? chunk : Buffer.concat([buf, chunk]);
        processBuf();
      });
      socket.on("close", () => {
        this.activeSockets.delete(socket);
      });
      if (buf.length > 0) processBuf();
    });
  }

  public async listen(port = 0): Promise<number> {
    await new Promise<void>((resolve) => {
      this.server.listen(port, "127.0.0.1", () => resolve());
    });
    const addr = this.server.address();
    assert(addr && typeof addr === "object");
    this.port = addr.port;
    return this.port;
  }

  public sendCommand(cmd: BridgeCommandFrame): void {
    const text = JSON.stringify(cmd);
    for (const sock of this.activeSockets) {
      this.sendText(sock, text);
    }
  }

  public async close(): Promise<void> {
    for (const sock of this.activeSockets) {
      sock.destroy();
    }
    this.activeSockets.clear();
    await new Promise<void>((resolve) => this.server.close(() => resolve()));
  }

  private sendText(socket: Duplex, text: string): void {
    const payload = Buffer.from(text, "utf8");
    let header: Buffer;
    if (payload.length < 126) {
      header = Buffer.from([0x81, payload.length]);
    } else {
      header = Buffer.alloc(4);
      header[0] = 0x81;
      header[1] = 126;
      header.writeUInt16BE(payload.length, 2);
    }
    socket.write(Buffer.concat([header, payload]));
  }
}

async function waitUntil(cond: () => boolean, timeoutMs = 3000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (cond()) return;
    await new Promise((r) => setTimeout(r, 15));
  }
  throw new Error(`Timed out after ${timeoutMs}ms`);
}

describe("PipiBridgeClient & pi-extension (M2-02)", () => {
  it("degrades silently with zero console noise and zero latency when pipid is offline", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-ext-offline-"));
    const secretPath = path.join(tmpDir, "bridge.secret");

    const consoleCalls: string[] = [];
    const origError = console.error;
    const origWarn = console.warn;
    console.error = (...args: unknown[]) => consoleCalls.push(args.join(" "));
    console.warn = (...args: unknown[]) => consoleCalls.push(args.join(" "));

    try {
      const startNs = process.hrtime.bigint();
      const client = new PipiBridgeClient({
        url: "ws://127.0.0.1:19999/v1/bridge/ws",
        secretPath,
        initialBackoffMs: 40,
        maxBackoffMs: 120,
        session: {
          clientSessionKey: computeClientSessionKey("/tmp/offline-session.jsonl"),
          pid: process.pid,
          cwd: "/tmp/offline-repo",
          title: "offline-repo",
        },
      });
      client.start();
      const elapsedMs = Number(process.hrtime.bigint() - startNs) / 1e6;

      assert.ok(elapsedMs < 20, `start() should be non-blocking, took ${elapsedMs}ms`);
      assert.equal(client.sendEvent("text_delta", { delta: "hi" }), false);
      await new Promise((r) => setTimeout(r, 100));
      client.stop();

      assert.equal(consoleCalls.length, 0, `expected zero console noise, got: ${consoleCalls.join("; ")}`);
    } finally {
      console.error = origError;
      console.warn = origWarn;
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("auto-connects within 5s when pipid starts late and reuses sessionId across pipid restarts", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-ext-restart-"));
    const secretPath = path.join(tmpDir, "bridge.secret");
    const secret = "bridge-test-secret-0123456789abcdef";

    // Reserve a free port first, close it, then start client while port is offline.
    const probeServer = new MockBridgeServer(secret);
    const port = await probeServer.listen(0);
    await probeServer.close();

    const registrations: BridgeRegisteredFrame[] = [];
    const clientKey = computeClientSessionKey(path.join(tmpDir, "session.jsonl"));
    const client = new PipiBridgeClient({
      url: `ws://127.0.0.1:${port}/v1/bridge/ws`,
      secretPath,
      initialBackoffMs: 40,
      maxBackoffMs: 160,
      session: {
        clientSessionKey: clientKey,
        pid: process.pid,
        cwd: tmpDir,
        title: "DemoRepo",
        sessionFile: path.join(tmpDir, "session.jsonl"),
      },
      onRegistered: (f) => registrations.push(f),
    });

    client.start();
    await new Promise((r) => setTimeout(r, 70));
    assert.equal(client.isConnected(), false);

    // Now write 0600 bridge.secret and bring up pipid server #1.
    fs.writeFileSync(secretPath, `${secret}\n`, { mode: 0o600 });
    const srv1 = new MockBridgeServer(secret);
    await srv1.listen(port);

    await waitUntil(() => registrations.length === 1, 2000);
    assert.equal(registrations[0].reused, false);
    const firstRegFrame = srv1.receivedFrames.find((f) => f.type === "bridge.register");
    assert.equal(firstRegFrame?.sessionFile, path.join(tmpDir, "session.jsonl"));
    const firstSessionId = registrations[0].sessionId;
    assert.ok(firstSessionId.startsWith("sess_br_"));

    // Simulate pipid restart: close srv1, start srv2 with same persisted clientKey -> sessionId map.
    await srv1.close();
    const srv2 = new MockBridgeServer(secret);
    srv2.sessionsByClientKey.set(clientKey, firstSessionId);
    await srv2.listen(port);

    await waitUntil(() => registrations.length === 2, 2000);
    assert.equal(registrations[1].reused, true);
    assert.equal(registrations[1].sessionId, firstSessionId);
    assert.equal(srv2.sessionsByClientKey.size, 1);

    client.stop("session_shutdown");
    await waitUntil(
      () => srv2.receivedFrames.some((f) => f.type === "bridge.unregister"),
      1500,
    );
    await srv2.close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  });

  it("wires PiExtensionAPI hooks and dispatches remote prompt/steer/follow_up/abort commands", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-ext-hooks-"));
    const secretPath = path.join(tmpDir, "bridge.secret");
    const secret = "hooks-secret-9876543210";
    fs.writeFileSync(secretPath, `${secret}\n`, { mode: 0o600 });

    const srv = new MockBridgeServer(secret);
    const port = await srv.listen(0);

    const handlers = new Map<string, (ev: Record<string, unknown>, ctx: PiExtensionContext) => void | Promise<void>>();
    const sentMessages: Array<{ content: string; deliverAs?: string }> = [];
    let abortCount = 0;

    const fakePi: PiExtensionAPI = {
      on(event, handler) {
        handlers.set(event, handler);
      },
      sendUserMessage(content, options) {
        sentMessages.push({ content, deliverAs: options?.deliverAs });
      },
    };

    const fakeCtx: PiExtensionContext = {
      cwd: tmpDir,
      model: { provider: "deepseek", id: "deepseek-v4.1" },
      thinkingLevel: "high",
      sessionManager: {
        getSessionFile: () => path.join(tmpDir, "active.jsonl"),
      },
      abort: () => {
        abortCount += 1;
      },
      isIdle: () => true,
    };

    pipiBridgeExtension(fakePi, {
      url: `ws://127.0.0.1:${port}/v1/bridge/ws`,
      secretPath,
      initialBackoffMs: 30,
      maxBackoffMs: 100,
    });

    await handlers.get("session_start")?.({}, fakeCtx);
    await waitUntil(() => srv.receivedFrames.some((f) => f.type === "bridge.register"), 2000);

    // Emit Pi lifecycle events and verify normalized bridge.event forwarding.
    await handlers.get("agent_start")?.({}, fakeCtx);
    await handlers.get("message_update")?.({ type: "text_delta", delta: "Working on it..." }, fakeCtx);
    await handlers.get("tool_execution_start")?.({ toolCallId: "tc_1", toolName: "bash", args: { command: "go test" } }, fakeCtx);
    await handlers.get("tool_execution_update")?.({ toolCallId: "tc_1", partialResult: "ok 1" }, fakeCtx);
    await handlers.get("tool_execution_end")?.({ toolCallId: "tc_1", durationMs: 42, isError: false, result: "PASS" }, fakeCtx);
    await handlers.get("agent_end")?.({ stopReason: "end_turn" }, fakeCtx);

    await waitUntil(
      () => srv.receivedFrames.filter((f) => f.type === "bridge.event").length >= 6,
      2000,
    );
    const events = srv.receivedFrames.filter((f) => f.type === "bridge.event");
    assert.deepEqual(
      events.map((f) => f.kind),
      ["turn_start", "text_delta", "tool_start", "tool_output", "tool_end", "turn_end"],
    );
    const dataAt = (i: number) => events[i].data as Record<string, unknown>;
    assert.equal(dataAt(2).summary, "go test");
    assert.equal(dataAt(3).chunk, "ok 1");
    assert.equal(dataAt(4).preview, "PASS");

    // Dispatch remote commands from pipid -> extension -> Pi.
    srv.sendCommand({ type: "bridge.command", action: "prompt", text: "hello" });
    srv.sendCommand({ type: "bridge.command", action: "steer", text: "change plan" });
    srv.sendCommand({ type: "bridge.command", action: "follow_up", text: "write tests" });
    srv.sendCommand({ type: "bridge.command", action: "abort" });

    await waitUntil(() => sentMessages.length === 3 && abortCount === 1, 2000);
    assert.deepEqual(sentMessages, [
      { content: "hello", deliverAs: undefined },
      { content: "change plan", deliverAs: "steer" },
      { content: "write tests", deliverAs: "followUp" },
    ]);

    await handlers.get("session_shutdown")?.({}, fakeCtx);
    await waitUntil(() => srv.receivedFrames.some((f) => f.type === "bridge.unregister"), 2000);

    await srv.close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  });

  it("handles HTTP 401 bad secret silently and recovers once secret is rotated", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-ext-auth-"));
    const secretPath = path.join(tmpDir, "bridge.secret");
    fs.writeFileSync(secretPath, "wrong-secret\n", { mode: 0o600 });

    const validSecret = "valid-secret-abcdef0123456789";
    const srv = new MockBridgeServer(validSecret);
    const port = await srv.listen(0);

    let registered = false;
    const client = new PipiBridgeClient({
      url: `ws://127.0.0.1:${port}/v1/bridge/ws`,
      secretPath,
      initialBackoffMs: 30,
      maxBackoffMs: 80,
      session: {
        clientSessionKey: computeClientSessionKey(path.join(tmpDir, "auth.jsonl")),
        pid: process.pid,
        cwd: tmpDir,
      },
      onRegistered: () => {
        registered = true;
      },
    });

    client.start();
    await new Promise((r) => setTimeout(r, 90));
    assert.equal(registered, false);

    // Update secret file to valid secret -> next backoff retry succeeds automatically.
    fs.writeFileSync(secretPath, `${validSecret}\n`, { mode: 0o600 });
    await waitUntil(() => registered, 2000);
    assert.equal(client.isConnected(), true);

    client.stop();
    await srv.close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  });

  it("syncs terminal prompts, mid-turn steers, !bash commands, deduplicates remote echoes, and backfills latestSeq=0 history once", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-ext-sync-"));
    const secretPath = path.join(tmpDir, "bridge.secret");
    const secret = "sync-secret-abcdef0123456789";
    fs.writeFileSync(secretPath, `${secret}\n`, { mode: 0o600 });

    const sessionFile = path.join(tmpDir, "history.jsonl");
    const historyLines = [
      JSON.stringify({
        type: "message",
        timestamp: 1000,
        message: { role: "user", content: [{ type: "text", text: "previous question" }] },
      }),
      JSON.stringify({
        type: "message",
        timestamp: 1050,
        message: {
          role: "assistant",
          content: [
            { type: "thinking", thinking: "checking" },
            { type: "toolCall", id: "h_tc_1", name: "read", arguments: { path: "README.md" } },
            { type: "text", text: "previous answer" },
          ],
        },
      }),
      JSON.stringify({
        type: "message",
        timestamp: 1060,
        message: { role: "toolResult", toolCallId: "h_tc_1", isError: false, content: [{ type: "text", text: "# Pipi" }] },
      }),
      JSON.stringify({
        type: "message",
        timestamp: 1100,
        message: { role: "bashExecution", command: "git status", output: "clean", exitCode: 0 },
      }),
    ];
    fs.writeFileSync(sessionFile, `${historyLines.join("\n")}\n`, "utf8");

    const srv = new MockBridgeServer(secret);
    const port = await srv.listen(0);

    const handlers = new Map<string, (ev: Record<string, unknown>, ctx: PiExtensionContext) => unknown>();
    const fakePi: PiExtensionAPI = {
      on(event, handler) {
        handlers.set(event, handler);
      },
      async sendUserMessage(content, options) {
        // Simulate real Pi lifecycle for mobile-sent messages:
        // prompt fires before_agent_start -> agent_start -> message_start -> message_end (even with cloned msg);
        // steer/followUp fires message_start -> message_end.
        if (!options?.deliverAs) {
          await handlers.get("before_agent_start")?.({ prompt: content }, fakeCtx);
          await handlers.get("agent_start")?.({}, fakeCtx);
          await new Promise((r) => setTimeout(r, 170));
        }
        const echoedMsg = { role: "user", content: [{ type: "text", text: content }] };
        await handlers.get("message_start")?.({ message: echoedMsg }, fakeCtx);
        await handlers.get("message_end")?.({ message: { ...echoedMsg } }, fakeCtx);
      },
    };
    const fakeCtx: PiExtensionContext = {
      cwd: tmpDir,
      sessionManager: {
        getSessionId: () => "sess_sync",
        getSessionFile: () => sessionFile,
      },
      isIdle: () => true,
    };

    pipiBridgeExtension(fakePi, {
      url: `ws://127.0.0.1:${port}/v1/bridge/ws`,
      secretPath,
      initialBackoffMs: 30,
      maxBackoffMs: 80,
    });

    await handlers.get("session_start")?.({}, fakeCtx);
    // Expect backfill events on first registration (latestSeq === 0).
    await waitUntil(
      () => srv.receivedFrames.filter((f) => f.type === "bridge.event").length >= 10,
      2000,
    );
    const backfillKinds = srv.receivedFrames
      .filter((f) => f.type === "bridge.event")
      .map((f) => f.kind);
    assert.deepEqual(backfillKinds, [
      "user_message",
      "thinking_delta",
      "tool_start",
      "tool_end",
      "text_delta",
      "turn_end",
      "user_message",
      "tool_start",
      "tool_end",
      "turn_end",
    ]);

    srv.receivedFrames.length = 0;

    // 1. Live terminal prompt via input -> before_agent_start -> (slow hook >150ms) -> agent_start -> message_start.
    await handlers.get("input")?.({ source: "interactive", text: "from terminal" }, fakeCtx);
    await handlers.get("before_agent_start")?.({ prompt: "from terminal" }, fakeCtx);
    await handlers.get("agent_start")?.({}, fakeCtx);
    await new Promise((r) => setTimeout(r, 170));
    const termUserMsg = { role: "user", content: "from terminal" };
    await handlers.get("message_start")?.({ message: termUserMsg }, fakeCtx);
    await handlers.get("message_end")?.({ message: { ...termUserMsg } }, fakeCtx);

    // 2. Mid-turn terminal steer (even with identical text as the prompt must still sync once!).
    const steerMsg = { role: "user", content: "from terminal" };
    await handlers.get("message_start")?.({ message: steerMsg }, fakeCtx);
    await handlers.get("message_end")?.({ message: { ...steerMsg } }, fakeCtx);

    // 3. End turn + standalone !shell command.
    await handlers.get("agent_end")?.({ stopReason: "end_turn" }, fakeCtx);
    const bashMsg = { role: "bashExecution", command: "ls -la", output: "README.md", exitCode: 0 };
    await handlers.get("message_end")?.({ message: bashMsg }, fakeCtx);

    // 4. Remote mobile prompt (fires before_agent_start + delayed message_start + message_end)
    // and remote steer must NOT emit any duplicate user_message echoes!
    srv.sendCommand({ type: "bridge.command", action: "prompt", text: "from mobile" });
    await new Promise((r) => setTimeout(r, 240));
    srv.sendCommand({ type: "bridge.command", action: "steer", text: "from mobile" });
    await new Promise((r) => setTimeout(r, 100));
    await handlers.get("agent_end")?.({ stopReason: "end_turn" }, fakeCtx);
    await new Promise((r) => setTimeout(r, 60));

    const liveEvents = srv.receivedFrames.filter((f) => f.type === "bridge.event");
    assert.deepEqual(
      liveEvents.map((f) => f.kind),
      [
        "user_message",
        "turn_start",
        "user_message",
        "turn_end",
        "user_message",
        "tool_start",
        "tool_end",
        "turn_end",
        "turn_start",
        "turn_end",
      ],
    );
    const userMessages = liveEvents.filter((f) => f.kind === "user_message");
    assert.deepEqual(
      userMessages.map((f) => ({
        text: (f.data as Record<string, unknown>).text,
        delivery: (f.data as Record<string, unknown>).delivery,
      })),
      [
        { text: "from terminal", delivery: "prompt" },
        { text: "from terminal", delivery: "steer" },
        { text: "`!ls -la`", delivery: "prompt" },
      ],
    );

    // 5. Simulate disconnect & reconnect (server returns latestSeq = 3) -> MUST NOT backfill again.
    srv.receivedFrames.length = 0;
    for (const sock of srv.activeSockets) {
      sock.destroy();
    }
    await waitUntil(() => srv.receivedFrames.some((f) => f.type === "bridge.register"), 2000);
    await new Promise((r) => setTimeout(r, 80));
    assert.equal(srv.receivedFrames.filter((f) => f.type === "bridge.event").length, 0);

    await handlers.get("session_shutdown")?.({}, fakeCtx);
    await srv.close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  });

  it("extracts explicit sessionName > session_info > first user message and omits basename(cwd)", () => {
    assert.equal(deriveTitleFromPrompt("/plan 修复会话列表标题\n第二行"), "修复会话列表标题");
    assert.equal(deriveTitleFromPrompt("/status"), "/status");
    assert.equal(deriveTitleFromPrompt("```ts\n# 清理项目名占位\n"), "清理项目名占位");
    assert.equal(deriveTitleFromPrompt("   \n\t "), "");

    assert.equal(
      extractSessionTitle({
        sessionName: "架构评审",
        entries: [{ type: "message", message: { role: "user", content: "第一句" } }],
      }),
      "架构评审",
    );
    assert.equal(
      extractSessionTitle({
        entries: [
          { type: "message", message: { role: "user", content: "排查底部遮挡" } },
          { type: "session_info", name: "自定义标题" },
        ],
      }),
      "自定义标题",
    );
    assert.equal(
      extractSessionTitle({
        entries: [{ type: "message", message: { role: "user", content: [{ type: "text", text: "背首古诗" }] } }],
      }),
      "背首古诗",
    );
    assert.equal(extractSessionTitle({ entries: [] }), undefined);
  });
});
