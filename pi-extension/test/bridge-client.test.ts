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
});
