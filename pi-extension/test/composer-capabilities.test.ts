import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import { describe, it } from "node:test";
import pipiBridgeExtension, { type PiExtensionAPI, type PiExtensionContext, type PiModelLike } from "../src/index.js";

function createTestWSServer(secret: string) {
  const received: Array<Record<string, unknown>> = [];
  let activeSocket: import("node:stream").Duplex | null = null;
  const server = http.createServer();

  server.on("upgrade", (req, socket) => {
    if (req.headers["x-pipi-bridge-secret"] !== secret) {
      socket.write("HTTP/1.1 401 Unauthorized\r\n\r\n");
      socket.destroy();
      return;
    }
    const key = req.headers["sec-websocket-key"];
    const accept = crypto
      .createHash("sha1")
      .update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
      .digest("base64");
    socket.write(
      `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );
    activeSocket = socket;

    let buf = Buffer.alloc(0);
    socket.on("data", (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      while (buf.length >= 2) {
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
        const mask = masked ? buf.subarray(offset, offset + 4) : null;
        const payload = Buffer.from(buf.subarray(offset + maskLen, offset + maskLen + len));
        if (mask) {
          for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
        }
        buf = buf.subarray(offset + maskLen + len);
        const opcode = buf.length >= 0 ? 1 : 0;
        void opcode;
        try {
          const parsed = JSON.parse(payload.toString("utf8")) as Record<string, unknown>;
          received.push(parsed);
          if (parsed.type === "bridge.register") {
            sendJSON({ type: "bridge.registered", sessionId: "sess_br_test", reused: false, latestSeq: 0 });
          }
        } catch {
          // ignore close/control frames
        }
      }
    });
  });

  function sendJSON(obj: Record<string, unknown>) {
    if (!activeSocket) return;
    const raw = Buffer.from(JSON.stringify(obj), "utf8");
    let header: Buffer;
    if (raw.length < 126) {
      header = Buffer.from([0x81, raw.length]);
    } else {
      header = Buffer.alloc(4);
      header[0] = 0x81;
      header[1] = 126;
      header.writeUInt16BE(raw.length, 2);
    }
    activeSocket.write(Buffer.concat([header, raw]));
  }

  return { server, received, sendJSON };
}

async function waitFor(cond: () => boolean, timeoutMs = 2000): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    if (cond()) return;
    await new Promise((r) => setTimeout(r, 15));
  }
  throw new Error("timed out waiting for condition");
}

describe("pi-extension composer capabilities & bidirectional sync", () => {
  it("handles get_capabilities, set_model, set_thinking_level, compact, expandPromptTemplates, and reverse sync", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-ext-cap-"));
    const secretPath = path.join(tmp, "bridge.secret");
    const secret = "test-cap-secret";
    fs.writeFileSync(secretPath, secret, { mode: 0o600 });

    const { server, received, sendJSON } = createTestWSServer(secret);
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
    const addr = server.address() as { port: number };

    try {
      const models: PiModelLike[] = [
        { provider: "anthropic", id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5", reasoning: true, contextWindow: 200000 },
        { provider: "openai", id: "gpt-4o-mini", name: "GPT-4o mini", reasoning: false, contextWindow: 128000 },
      ];
      let currentModel: PiModelLike = models[0];
      let thinkingLevel = "medium";
      let lastSendOpts: unknown;
      let compactCalls = 0;

      const handlers = new Map<string, Array<(event: Record<string, unknown>, ctx: PiExtensionContext) => unknown>>();
      const ctx: PiExtensionContext = {
        cwd: tmp,
        get model() {
          return currentModel;
        },
        modelRegistry: {
          getAvailable: () => models,
          find: (p, id) => models.find((m) => m.provider === p && m.id === id),
        },
        compact: async (opts) => {
          compactCalls += 1;
          opts?.onComplete?.();
        },
        sessionManager: {
          getSessionId: () => "cap-sess-1",
          getCwd: () => tmp,
        },
        isIdle: () => true,
      };

      const pi: PiExtensionAPI = {
        on: (ev, fn) => {
          const list = handlers.get(ev) ?? [];
          list.push(fn);
          handlers.set(ev, list);
        },
        sendUserMessage: async (_text, opts) => {
          lastSendOpts = opts;
        },
        setModel: async (m) => {
          currentModel = m;
          return true;
        },
        getThinkingLevel: () => thinkingLevel,
        setThinkingLevel: (lvl) => {
          thinkingLevel = lvl;
        },
        getCommands: () => [
          { name: "pipi", description: "internal", source: "extension" },
          { name: "plan", description: "Plan mode", source: "extension" },
        ],
      };

      pipiBridgeExtension(pi, {
        url: `ws://127.0.0.1:${addr.port}/v1/bridge/ws`,
        secretPath,
        initialBackoffMs: 25,
        maxBackoffMs: 50,
      });

      for (const h of handlers.get("session_start") ?? []) {
        await h({}, ctx);
      }

      await waitFor(() => received.some((f) => f.type === "bridge.register"));

      // 1. get_capabilities
      sendJSON({ type: "bridge.command", requestId: "r1", action: "get_capabilities" });
      await waitFor(() => received.some((f) => f.type === "bridge.command_result" && f.requestId === "r1"));
      const r1 = received.find((f) => f.requestId === "r1")!;
      assert.equal(r1.ok, true);
      const r1Data = r1.data as { currentModelId: string; models: unknown[]; commands: Array<{ name: string }> };
      assert.equal(r1Data.currentModelId, "claude-sonnet-4-5");
      assert.equal(r1Data.models.length, 2);
      assert.deepEqual(r1Data.commands.map((c) => c.name), ["compact", "plan"]);

      // 2. set_model
      sendJSON({ type: "bridge.command", requestId: "r2", action: "set_model", provider: "openai", modelId: "gpt-4o-mini" });
      await waitFor(() => received.some((f) => f.type === "bridge.command_result" && f.requestId === "r2"));
      const r2 = received.find((f) => f.requestId === "r2")!;
      assert.equal(r2.ok, true);
      assert.equal((r2.data as { currentModelId: string }).currentModelId, "gpt-4o-mini");

      // 3. set_thinking_level
      sendJSON({ type: "bridge.command", requestId: "r3", action: "set_thinking_level", level: "high" });
      await waitFor(() => received.some((f) => f.type === "bridge.command_result" && f.requestId === "r3"));
      assert.equal(thinkingLevel, "high");

      // 4. compact
      sendJSON({ type: "bridge.command", requestId: "r4", action: "compact", text: "keep decisions" });
      await waitFor(() => received.some((f) => f.type === "bridge.command_result" && f.requestId === "r4"));
      assert.equal(compactCalls, 1);

      // 5. remote prompt passes expandPromptTemplates: true
      sendJSON({ type: "bridge.command", action: "prompt", text: "/plan check" });
      await waitFor(() => lastSendOpts !== undefined);
      assert.deepEqual(lastSendOpts, { expandPromptTemplates: true });

      // 6. terminal model_select & thinking_level_select sync back
      for (const h of handlers.get("model_select") ?? []) {
        await h({ model: models[0] }, ctx);
      }
      await waitFor(() =>
        received.some((f) => {
          const s = f.summary as { model?: string; modelProvider?: string } | undefined;
          return f.kind === "session_state" && s?.model === "claude-sonnet-4-5" && s?.modelProvider === "anthropic";
        }),
      );

      for (const h of handlers.get("thinking_level_select") ?? []) {
        await h({ thinkingLevel: "low" }, ctx);
      }
      await waitFor(() =>
        received.some((f) => {
          const s = f.summary as { thinkingLevel?: string } | undefined;
          return f.kind === "session_state" && s?.thinkingLevel === "low";
        }),
      );

      for (const h of handlers.get("session_shutdown") ?? []) {
        await h({}, ctx);
      }
    } finally {
      server.closeAllConnections?.();
      server.close();
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });
});
