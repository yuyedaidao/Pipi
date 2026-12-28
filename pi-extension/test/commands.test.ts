import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { handlePipiCommand, registerPipiCommands } from "../src/commands.js";
import { DaemonManager } from "../src/daemon-manager.js";
import type {
  PiCommandContext,
  PiCommandDefinition,
  PiCustomFactory,
  PiExtensionAPI,
} from "../src/types.js";

function writeMockPipid(dir: string, logPath: string, opts: { uninitialized?: boolean } = {}): string {
  const binPath = path.join(dir, "mock-pipid");
  const script = `#!/usr/bin/env node
const fs = require("node:fs");
const args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(logPath)}, JSON.stringify(args) + "\\n");
if (args[0] === "version") {
  console.log("pipid v0.2.2");
  process.exit(0);
}
if (args[0] === "--help" || args[0] === "help") {
  console.log("Commands:\\n  start  Start\\n  pair  Pair\\n  devices  Devices\\n  service  Service\\n  config  Config\\n  doctor  Doctor\\n  version  Version");
  process.exit(0);
}
if (args[0] === "config" && args[1] === "allow") {
  console.log(JSON.stringify({ configPath: "/tmp/cfg", hostId: "h1", hostName: "Mac", relayUrl: "https://relay.example.com", allowedRoots: [args[args.length - 1]] }));
  process.exit(0);
}
if (args[0] === "doctor") {
  if (${JSON.stringify(opts.uninitialized === true)}) {
    console.log(JSON.stringify({ ok: false, pairedDevices: 0, checks: [{ name: "config", status: "FAIL", detail: "config file: no such file or directory" }] }));
    process.exit(1);
  }
  console.log(JSON.stringify({ ok: true, relayUrl: "https://relay.example.com", hostId: "h1", pairedDevices: 1, checks: [{ name: "config", status: "PASS", detail: "ok" }] }));
  process.exit(0);
}
if (args[0] === "devices" && args[1] === "list") {
  console.log(JSON.stringify([{ deviceId: "ios-1", deviceName: "iPhone 17 Pro", bundleId: "com.wyq.pipi", sendEpoch: 1, recvEpoch: 1, revoked: false, pairedAt: 1797600000000 }]));
  process.exit(0);
}
if (args[0] === "service") {
  const installed = args[1] === "install" || args[1] === "restart";
  console.log(JSON.stringify({ installed, running: installed, platform: "darwin", servicePath: "/tmp/com.pipi.pipid.plist", binaryPath: __filename }));
  process.exit(0);
}
if (args[0] === "pair") {
  console.log(JSON.stringify({
    type: "ready",
    link: "pipi://p/TESTLINK",
    qrLines: ["\\x1b[30;47m ▀▄ \\x1b[0m", "\\x1b[30;47m ▄▀ \\x1b[0m"],
    qrWidth: 4,
    qrHeight: 2,
    expiresAt: Date.now() + 300000,
    hostId: "h1",
    hostName: "Mac-Test",
    relayUrl: "https://relay.example.com"
  }));
  setTimeout(() => {
    console.log(JSON.stringify({ type: "paired", deviceId: "ios-1", deviceName: "iPhone 17 Pro" }));
    process.exit(0);
  }, 120);
  return;
}
if (args[0] === "start") {
  process.exit(0);
}
process.exit(1);
`;
  fs.writeFileSync(binPath, script, { mode: 0o755 });
  return binPath;
}

test("registerPipiCommands registers /pipi and routes help/status/devices/allow/service", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-cmd-test-"));
  try {
    const logPath = path.join(dir, "calls.jsonl");
    const mockBin = writeMockPipid(dir, logPath);
    const manager = new DaemonManager({
      homeDir: dir,
      env: { ...process.env, PIPI_DAEMON_BIN: mockBin },
    });

    const commands = new Map<string, PiCommandDefinition>();
    const fakePi: PiExtensionAPI = {
      on() {
        // unused
      },
      registerCommand(name, def) {
        commands.set(name, def);
      },
    };
    registerPipiCommands(fakePi, manager);
    assert.equal(commands.has("pipi"), true);

    const notifications: Array<{ msg: string; level?: string }> = [];
    const ctx: PiCommandContext = {
      cwd: dir,
      hasUI: true,
      ui: {
        notify(msg, level) {
          notifications.push({ msg, level });
        },
      },
    };

    await handlePipiCommand("help", ctx, manager);
    assert.match(notifications.at(-1)?.msg ?? "", /\/pipi pair/);

    await handlePipiCommand("status", ctx, manager);
    assert.match(notifications.at(-1)?.msg ?? "", /Pipi Status: healthy/);
    assert.match(notifications.at(-1)?.msg ?? "", /Version: v0\.2\.2/);

    await handlePipiCommand("devices", ctx, manager);
    assert.match(notifications.at(-1)?.msg ?? "", /iPhone 17 Pro/);

    await handlePipiCommand("allow", ctx, manager);
    assert.match(notifications.at(-1)?.msg ?? "", /Allowed roots updated/);

    await handlePipiCommand("service status", ctx, manager);
    assert.match(notifications.at(-1)?.msg ?? "", /not installed/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("/pipi pair renders overlay, copies link, and prompts service install on first pair", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-pair-test-"));
  try {
    const logPath = path.join(dir, "calls.jsonl");
    const mockBin = writeMockPipid(dir, logPath);
    const manager = new DaemonManager({
      homeDir: dir,
      env: { ...process.env, PIPI_DAEMON_BIN: mockBin },
    });

    const notifications: string[] = [];
    let confirmAsked = false;
    let renderedLines: string[] = [];
    let copiedText = "";

    const ctx: PiCommandContext = {
      cwd: dir,
      hasUI: true,
      ui: {
        notify(msg) {
          notifications.push(msg);
        },
        async confirm(title) {
          confirmAsked = title.includes("background service");
          return true;
        },
        async custom<T>(factory: PiCustomFactory<T>): Promise<T> {
          return new Promise<T>((resolve) => {
            let compSync: { render(w: number): string[]; handleInput?(d: string): void; dispose?(): void } | undefined;
            let triggeredCopy = false;
            const comp = factory(
              {
                requestRender() {
                  if (!compSync) return;
                  if (!triggeredCopy) {
                    const wide = compSync.render(80);
                    if (wide.some((l) => l.includes("pipi://p/TESTLINK"))) {
                      triggeredCopy = true;
                      compSync.handleInput?.("c");
                      renderedLines = compSync.render(6);
                    }
                  }
                },
              },
              {},
              {},
              (result) => resolve(result),
            );
            if (comp instanceof Promise) {
              void comp.then((c) => {
                compSync = c;
                renderedLines = c.render(80);
              });
            } else {
              compSync = comp;
              renderedLines = comp.render(80);
            }
          });
        },
      },
    };

    await handlePipiCommand("pair", ctx, manager, {
      copyFn(text) {
        copiedText = text;
        return true;
      },
    });

    assert.equal(copiedText, "pipi://p/TESTLINK");
    assert.equal(renderedLines.some((l) => l.includes("narrow")), true);
    assert.equal(confirmAsked, true);
    assert.equal(notifications.some((m) => m.includes("Paired with iPhone 17 Pro")), true);
    assert.equal(notifications.some((m) => m.includes("Background service installed and running")), true);

    const calls = fs.readFileSync(logPath, "utf8").trim().split("\n").map((l) => JSON.parse(l) as string[]);
    assert.equal(calls.some((c) => c[0] === "config" && c[1] === "allow"), true);
    assert.equal(calls.some((c) => c[0] === "pair" && c.includes("--json-events")), true);
    assert.equal(calls.some((c) => c[0] === "service" && c[1] === "install"), true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("/pipi status shows friendly onboarding hint when newly installed and not paired yet", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-status-uninit-"));
  try {
    const logPath = path.join(dir, "calls.jsonl");
    const mockBin = writeMockPipid(dir, logPath, { uninitialized: true });
    const manager = new DaemonManager({
      homeDir: dir,
      env: { ...process.env, PIPI_DAEMON_BIN: mockBin },
    });

    const notifications: Array<{ msg: string; level?: string }> = [];
    const ctx: PiCommandContext = {
      cwd: dir,
      hasUI: true,
      ui: {
        notify(msg, level) {
          notifications.push({ msg, level });
        },
      },
    };

    await handlePipiCommand("status", ctx, manager);
    const last = notifications.at(-1);
    assert.equal(last?.level, "info");
    assert.match(last?.msg ?? "", /ready \(not paired yet\)/);
    assert.match(last?.msg ?? "", /Version: v0\.2\.2/);
    assert.match(last?.msg ?? "", /\/pipi pair/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("/pipi status auto-downloads managed binary even when legacy ~/.local/bin/pipid lacks service subcommand", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-status-legacy-"));
  const legacyLocal = path.join(dir, ".local", "bin", "pipid");
  fs.mkdirSync(path.dirname(legacyLocal), { recursive: true });
  fs.writeFileSync(
    legacyLocal,
    `#!/usr/bin/env node
const args = process.argv.slice(2);
if (args[0] === "version") { console.log("pipid f75ed06-dirty"); process.exit(0); }
if (args[0] === "--help") { console.log("Commands:\\n  start  Start\\n  pair  Pair\\n  doctor  Doctor"); process.exit(0); }
console.error('pipid: unknown subcommand "' + (args[0] || "") + '"');
process.exit(2);
`,
    { mode: 0o755 },
  );

  const logPath = path.join(dir, "managed-calls.jsonl");
  const managedScript = fs.readFileSync(writeMockPipid(dir, logPath));
  const sha = crypto.createHash("sha256").update(managedScript).digest("hex");

  const server = http.createServer((req, res) => {
    if (req.url === "/SHA256SUMS") {
      res.writeHead(200, { "Content-Type": "text/plain" });
      res.end(`${sha}  pipid-darwin-arm64\n`);
      return;
    }
    if (req.url === "/pipid-darwin-arm64") {
      res.writeHead(200, { "Content-Type": "application/octet-stream" });
      res.end(managedScript);
      return;
    }
    res.writeHead(404);
    res.end();
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
  const addr = server.address();
  assert(addr && typeof addr !== "string");

  try {
    const manager = new DaemonManager({
      homeDir: dir,
      env: { PATH: process.env.PATH ?? "" },
      platform: "darwin",
      arch: "arm64",
      packageVersion: "0.2.2",
      releaseBaseUrl: `http://127.0.0.1:${addr.port}`,
    });

    const notifications: Array<{ msg: string; level?: string }> = [];
    const ctx: PiCommandContext = {
      cwd: dir,
      hasUI: true,
      ui: {
        notify(msg, level) {
          notifications.push({ msg, level });
        },
      },
    };

    await handlePipiCommand("status", ctx, manager);
    const finalNote = notifications.at(-1);
    assert.equal(finalNote?.level, "info");
    assert.match(finalNote?.msg ?? "", /Pipi Status: healthy/);
    assert.match(finalNote?.msg ?? "", /Version: v0\.2\.2/);
    assert.match(finalNote?.msg ?? "", /\.local\/share\/pipi\/bin\/pipid/);
  } finally {
    server.closeAllConnections?.();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
