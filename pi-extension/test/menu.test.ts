import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { getPipiArgumentCompletions, handlePipiCommand } from "../src/commands.js";
import { DaemonManager } from "../src/daemon-manager.js";
import type { PiCommandContext } from "../src/types.js";

function writeMenuMockPipid(dir: string, logPath: string): string {
  const binPath = path.join(dir, "mock-pipid-menu");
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

if (args[0] === "config" && args[1] === "show") {
  console.log(JSON.stringify({
    configPath: "/tmp/config.toml",
    hostId: "host-1",
    hostName: "Mac-Test",
    relayUrl: "https://relay.pipi.896745231.xyz",
    allowedRoots: ["/tmp/proj-a"]
  }));
  process.exit(0);
}
if (args[0] === "config" && args[1] === "allow") {
  const dirArg = args[args.length - 1];
  console.log(JSON.stringify({
    configPath: "/tmp/config.toml",
    hostId: "host-1",
    hostName: "Mac-Test",
    relayUrl: "https://relay.pipi.896745231.xyz",
    allowedRoots: ["/tmp/proj-a", dirArg]
  }));
  process.exit(0);
}
if (args[0] === "config" && args[1] === "set-relay") {
  const urlArg = args[args.length - 1];
  console.log(JSON.stringify({
    configPath: "/tmp/config.toml",
    hostId: "host-1",
    hostName: "Mac-Test",
    relayUrl: urlArg,
    allowedRoots: ["/tmp/proj-a"]
  }));
  process.exit(0);
}
if (args[0] === "devices" && args[1] === "list") {
  console.log(JSON.stringify([
    { deviceId: "ios-dev-1", deviceName: "iPhone 17 Pro", bundleId: "com.wyq.pipi", sendEpoch: 2, recvEpoch: 2, revoked: false, pairedAt: 1797600000000 }
  ]));
  process.exit(0);
}
if (args[0] === "devices" && args[1] === "revoke") {
  console.log("Revoked device " + args[args.length - 1] + " (relaySynced=true)");
  process.exit(0);
}
if (args[0] === "service") {
  console.log(JSON.stringify({
    installed: true,
    running: true,
    platform: "darwin",
    servicePath: "/tmp/com.pipi.pipid.plist",
    binaryPath: __filename
  }));
  process.exit(0);
}
if (args[0] === "doctor") {
  console.log(JSON.stringify({
    ok: true,
    relayUrl: "https://relay.pipi.896745231.xyz",
    hostId: "host-1",
    pairedDevices: 1,
    checks: [{ name: "config", status: "PASS", detail: "ok" }]
  }));
  process.exit(0);
}
process.exit(1);
`;
  fs.writeFileSync(binPath, script, { mode: 0o755 });
  return binPath;
}

test("empty /pipi falls back to help when headless or without select UI", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-menu-headless-"));
  try {
    const manager = new DaemonManager({ homeDir: dir, env: { PATH: "" } });
    const notes: string[] = [];
    const ctx: PiCommandContext = {
      cwd: dir,
      hasUI: false,
      ui: {
        notify(msg) {
          notes.push(msg);
        },
      },
    };
    await handlePipiCommand("", ctx, manager);
    assert.match(notes.at(-1) ?? "", /打开中文多级交互菜单/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("multi-level /pipi menu navigates submenus, supports Esc back, allow, relay, and device revoke", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-menu-flow-"));
  try {
    const logPath = path.join(dir, "calls.jsonl");
    const mockBin = writeMenuMockPipid(dir, logPath);
    const manager = new DaemonManager({
      homeDir: dir,
      env: { ...process.env, PIPI_DAEMON_BIN: mockBin },
    });

    const selectQueue: Array<(options: string[]) => string | undefined> = [
      // 1. Open Allow submenu, then Esc back to main menu
      (opts) => opts.find((o) => o.includes("白名单目录")),
      () => undefined,
      // 2. Open Allow submenu again -> add current directory -> returns to main menu
      (opts) => opts.find((o) => o.includes("白名单目录")),
      (opts) => opts.find((o) => o.includes("添加当前目录")),
      // 3. Open Relay submenu -> set custom relay URL -> returns to main menu
      (opts) => opts.find((o) => o.includes("中继设置")),
      (opts) => opts.find((o) => o.includes("修改中继地址")),
      // 4. Open Devices submenu -> pick device -> cancel confirm -> returns to main menu
      (opts) => opts.find((o) => o.includes("已配对设备")),
      (opts) => opts.find((o) => o.includes("iPhone 17 Pro")),
      // 5. Open Devices submenu -> pick device -> accept confirm -> returns to main menu
      (opts) => opts.find((o) => o.includes("已配对设备")),
      (opts) => opts.find((o) => o.includes("iPhone 17 Pro")),
      // 6. Esc at main menu -> exit
      () => undefined,
    ];
    const confirmQueue = [false, true];
    const notes: string[] = [];

    const ctx: PiCommandContext = {
      cwd: dir,
      hasUI: true,
      ui: {
        notify(msg) {
          notes.push(msg);
        },
        async select(_title, options) {
          const step = selectQueue.shift();
          assert(step, "unexpected extra select call");
          return step(options);
        },
        async input() {
          return "https://relay.custom.example.com";
        },
        async confirm() {
          const next = confirmQueue.shift();
          assert(next !== undefined, "unexpected extra confirm call");
          return next;
        },
      },
    };

    await handlePipiCommand("", ctx, manager);

    assert.equal(selectQueue.length, 0);
    assert.equal(confirmQueue.length, 0);
    assert.equal(notes.some((n) => n.includes("已添加当前目录")), true);
    assert.equal(notes.some((n) => n.includes("https://relay.custom.example.com")), true);
    assert.equal(notes.some((n) => n.includes("已取消吊销")), true);
    assert.equal(notes.some((n) => n.includes("Revoked device ios-dev-1")), true);

    const calls = fs
      .readFileSync(logPath, "utf8")
      .trim()
      .split("\n")
      .map((l) => JSON.parse(l) as string[]);
    assert.equal(calls.filter((c) => c[0] === "devices" && c[1] === "revoke").length, 1);
    assert.equal(calls.some((c) => c[0] === "config" && c[1] === "set-relay" && c.includes("https://relay.custom.example.com")), true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("getPipiArgumentCompletions completes top-level and service subcommands", () => {
  const all = getPipiArgumentCompletions("");
  assert(all && all.some((c) => c.value === "pair") && all.some((c) => c.value === "relay"));
  for (const item of all) {
    assert.equal(typeof item.label, "string");
    assert(item.label.length > 0);
  }

  const pOnly = getPipiArgumentCompletions("p");
  assert.deepEqual(
    pOnly?.map((c) => c.value),
    ["pair"],
  );

  const svcAll = getPipiArgumentCompletions("service ");
  assert.deepEqual(
    svcAll?.map((c) => c.value),
    ["service status", "service install", "service restart", "service uninstall"],
  );
  for (const item of svcAll ?? []) {
    assert.equal(typeof item.label, "string");
    assert(item.label.length > 0);
  }

  const svcIns = getPipiArgumentCompletions("service in");
  assert.deepEqual(
    svcIns?.map((c) => c.value),
    ["service install"],
  );

  assert.equal(getPipiArgumentCompletions("pair --relay"), null);
});
