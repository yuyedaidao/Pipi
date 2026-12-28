import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import pipiBridgeExtension, {
  BRIDGE_SECRET_HEADER,
  PLANNOTATOR_SESSION_CLOSED_CHANNEL,
  PLANNOTATOR_SESSION_OPENED_CHANNEL,
  PlannotatorEventBridge,
  handlePipiCommand,
  type BridgePlannotatorClosedFrame,
  type BridgePlannotatorOpenedFrame,
  type DaemonManager,
  type PiEventBusLike,
  type PiExtensionAPI,
  type PiExtensionContext,
} from "../src/index.js";

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

function createFakeEventBus(): PiEventBusLike & { emit(channel: string, payload: unknown): void } {
  const listeners = new Map<string, Set<(payload: unknown) => void>>();
  return {
    on(channel, handler) {
      let set = listeners.get(channel);
      if (!set) {
        set = new Set();
        listeners.set(channel, set);
      }
      set.add(handler);
      return () => {
        set?.delete(handler);
      };
    },
    emit(channel, payload) {
      const set = listeners.get(channel);
      if (!set) return;
      for (const fn of set) fn(payload);
    },
  };
}

class MockBridgeWSServer {
  public readonly received: Array<Record<string, unknown>> = [];
  private server: http.Server | null = null;
  private sockets = new Set<import("node:stream").Duplex>();

  constructor(private readonly secret: string) {}

  async start(): Promise<string> {
    this.server = http.createServer((_req, res) => {
      res.writeHead(404);
      res.end();
    });
    this.server.on("upgrade", (req, socket) => {
      if (req.headers[BRIDGE_SECRET_HEADER.toLowerCase()] !== this.secret) {
        socket.write("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n");
        socket.destroy();
        return;
      }
      const key = String(req.headers["sec-websocket-key"] ?? "");
      const accept = crypto.createHash("sha1").update(key + WS_GUID).digest("base64");
      socket.write(
        "HTTP/1.1 101 Switching Protocols\r\n" +
          "Upgrade: websocket\r\n" +
          "Connection: Upgrade\r\n" +
          `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
      );
      this.sockets.add(socket);
      let buf = Buffer.alloc(0);
      socket.on("data", (chunk: Buffer) => {
        buf = Buffer.concat([buf, chunk]);
        while (buf.length >= 2) {
          const opcode = buf[0] & 0x0f;
          const masked = (buf[1] & 0x80) !== 0;
          let len = buf[1] & 0x7f;
          let offset = 2;
          if (len === 126) {
            if (buf.length < 4) return;
            len = buf.readUInt16BE(2);
            offset = 4;
          }
          const maskLen = masked ? 4 : 0;
          if (buf.length < offset + maskLen + len) return;
          const mask = masked ? buf.subarray(offset, offset + 4) : null;
          offset += maskLen;
          const payload = Buffer.from(buf.subarray(offset, offset + len));
          buf = buf.subarray(offset + len);
          if (mask) {
            for (let i = 0; i < payload.length; i += 1) {
              payload[i] ^= mask[i & 3];
            }
          }
          if (opcode === 0x1) {
            try {
              const parsed = JSON.parse(payload.toString("utf8")) as Record<string, unknown>;
              this.received.push(parsed);
            } catch {
              // ignore
            }
          } else if (opcode === 0x8) {
            socket.end();
          }
        }
      });
      socket.on("close", () => this.sockets.delete(socket));
    });

    await new Promise<void>((resolve) => {
      this.server?.listen(0, "127.0.0.1", () => resolve());
    });
    const addr = this.server.address();
    if (!addr || typeof addr === "string") {
      throw new Error("failed to bind mock ws server");
    }
    return `ws://127.0.0.1:${addr.port}/v1/bridge/ws`;
  }

  activeSocketCount(): number {
    return this.sockets.size;
  }

  async stop(): Promise<void> {
    for (const s of this.sockets) s.destroy();
    this.sockets.clear();
    if (this.server) {
      await new Promise<void>((resolve) => this.server?.close(() => resolve()));
      this.server = null;
    }
  }
}

async function waitFor(predicate: () => boolean, timeoutMs = 2000): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    if (predicate()) return;
    await new Promise((r) => setTimeout(r, 15));
  }
  throw new Error("waitFor timed out");
}

describe("PlannotatorEventBridge & Lightweight RPC forwarding", () => {
  it("forwards plan-review/annotate/annotate-last, ignores code-review, and resyncs on reconnect", () => {
    const bus = createFakeEventBus();
    const opened: BridgePlannotatorOpenedFrame[] = [];
    const closed: BridgePlannotatorClosedFrame[] = [];
    let connected = true;

    const bridge = new PlannotatorEventBridge({
      getCwd: () => "/Users/wyq/Work/Project/2026/Pipi",
      getSessionId: () => "sess_term_01",
      getTransport: () =>
        connected
          ? {
              sendPlannotatorOpened(frame) {
                opened.push(frame);
                return true;
              },
              sendPlannotatorClosed(frame) {
                closed.push(frame);
                return true;
              },
            }
          : null,
    });
    bridge.attach(bus);

    // Supported actions forwarded
    bus.emit(PLANNOTATOR_SESSION_OPENED_CHANNEL, {
      id: "pn-plan-1",
      action: "plan-review",
      url: "http://localhost:51001",
      openedAt: 1000,
    });
    bus.emit(PLANNOTATOR_SESSION_OPENED_CHANNEL, {
      id: "pn-ann-1",
      action: "annotate-last",
      url: "http://plannotator.localhost:51002",
      openedAt: 2000,
    });
    // Unsupported code-review ignored silently
    bus.emit(PLANNOTATOR_SESSION_OPENED_CHANNEL, {
      id: "pn-code-1",
      action: "code-review",
      url: "http://localhost:51003",
      openedAt: 3000,
    });

    assert.equal(opened.length, 2);
    assert.equal(opened[0].reviewId, "pn-plan-1");
    assert.equal(opened[0].sessionId, "sess_term_01");
    assert.equal(opened[1].action, "annotate-last");
    assert.equal(bridge.activeReviewCount(), 2);

    // Close one review; code-review close is ignored
    bus.emit(PLANNOTATOR_SESSION_CLOSED_CHANNEL, { id: "pn-code-1", outcome: "closed", closedAt: 3100 });
    bus.emit(PLANNOTATOR_SESSION_CLOSED_CHANNEL, { id: "pn-ann-1", outcome: "submitted", closedAt: 3200 });
    assert.equal(closed.length, 1);
    assert.equal(closed[0].reviewId, "pn-ann-1");
    assert.equal(bridge.activeReviewCount(), 1);

    // Simulate pipid restart & reconnect -> resyncActiveReviews replays remaining active review
    connected = true;
    bridge.resyncActiveReviews();
    assert.equal(opened.length, 3);
    assert.equal(opened[2].reviewId, "pn-plan-1");

    bridge.dispose();
  });

  it("uses lazy lightweight socket in PIPI_BRIDGE_DISABLED=1 RPC mode without bridge.register", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-rpc-pn-"));
    const secretPath = path.join(tmpDir, "bridge.secret");
    const secret = "test-rpc-bridge-secret";
    fs.writeFileSync(secretPath, secret, { mode: 0o600 });

    const server = new MockBridgeWSServer(secret);
    const wsUrl = await server.start();

    const prevDisabled = process.env.PIPI_BRIDGE_DISABLED;
    const prevRpcId = process.env.PIPI_RPC_SESSION_ID;
    process.env.PIPI_BRIDGE_DISABLED = "1";
    process.env.PIPI_RPC_SESSION_ID = "sess_rpc_99";

    const bus = createFakeEventBus();
    const handlers = new Map<string, (ev: Record<string, unknown>, ctx: PiExtensionContext) => void>();
    const fakePi: PiExtensionAPI = {
      events: bus,
      on(event, handler) {
        handlers.set(event, handler);
      },
    };

    try {
      pipiBridgeExtension(fakePi, {
        url: wsUrl,
        secretPath,
        initialBackoffMs: 30,
        maxBackoffMs: 100,
      });

      // Idle before any review opens -> zero active sockets
      assert.equal(server.activeSocketCount(), 0);

      bus.emit(PLANNOTATOR_SESSION_OPENED_CHANNEL, {
        id: "pn-rpc-1",
        action: "plan-review",
        url: "http://127.0.0.1:52001",
        openedAt: 1797600500000,
      });

      await waitFor(() => server.received.some((m) => m.type === "bridge.plannotator_opened"));
      assert.equal(server.received.some((m) => m.type === "bridge.register"), false);
      const openedMsg = server.received.find((m) => m.type === "bridge.plannotator_opened");
      assert.equal(openedMsg?.reviewId, "pn-rpc-1");
      assert.equal(openedMsg?.sessionId, "sess_rpc_99");

      // Closing last review sends closed and disconnects lazily
      bus.emit(PLANNOTATOR_SESSION_CLOSED_CHANNEL, {
        id: "pn-rpc-1",
        outcome: "approved",
        closedAt: 1797600509000,
      });
      await waitFor(() => server.received.some((m) => m.type === "bridge.plannotator_closed"));
      await waitFor(() => server.activeSocketCount() === 0);

      handlers.get("session_shutdown")?.({}, {});
    } finally {
      if (prevDisabled === undefined) delete process.env.PIPI_BRIDGE_DISABLED;
      else process.env.PIPI_BRIDGE_DISABLED = prevDisabled;
      if (prevRpcId === undefined) delete process.env.PIPI_RPC_SESSION_ID;
      else process.env.PIPI_RPC_SESSION_ID = prevRpcId;
      await server.stop();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("/pipi status explicitly displays matched Plannotator PASS source", async () => {
    const notifications: string[] = [];
    const fakeManager = {
      findExistingBinary: () => "/Users/wyq/.local/share/pipi/bin/pipid",
      resolveBinary: async () => "/Users/wyq/.local/share/pipi/bin/pipid",
      probeBinary: async () => ({
        path: "/Users/wyq/.local/share/pipi/bin/pipid",
        version: "0.2.2",
        rawVersion: "v0.2.2",
        compatible: true,
        missingSubcommands: [],
      }),
      isPaired: () => true,
      hasConfigFile: () => true,
      runDoctor: async () => ({
        ok: true,
        relayUrl: "https://relay.pipi.896745231.xyz",
        pairedDevices: 1,
        checks: [
          { name: "config", status: "PASS", detail: "ok" },
          {
            name: "plannotator",
            status: "PASS",
            detail: "pi-extension (@plannotator/pi-extension v0.29.54 at ~/.pi/agent/...; cli not installed)",
          },
        ],
      }),
      runService: async () => ({
        installed: true,
        running: true,
        platform: "darwin",
        servicePath: "/tmp/com.pipi.pipid.plist",
        binaryPath: "/Users/wyq/.local/bin/pipid",
      }),
    } as unknown as DaemonManager;

    await handlePipiCommand(
      "status",
      {
        hasUI: true,
        ui: {
          notify(msg) {
            notifications.push(msg);
          },
        },
      },
      fakeManager,
    );

    assert.equal(notifications.length, 1);
    assert.match(notifications[0], /Plannotator: \[PASS\] pi-extension \(@plannotator\/pi-extension v0\.29\.54/);
  });
});
