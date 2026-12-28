import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  DaemonManager,
  PIPI_PACKAGE_VERSION,
  hasRequiredSubcommands,
  parsePipidVersion,
  parseSha256Sums,
} from "../src/daemon-manager.js";

function withTempDir(fn: (dir: string) => Promise<void>): Promise<void> {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-dm-test-"));
  return fn(dir).finally(() => {
    fs.rmSync(dir, { recursive: true, force: true });
  });
}

function buildMockPipidScript(opts: {
  version: string;
  includeService?: boolean;
  includeConfig?: boolean;
  serviceInstalled?: boolean;
  serviceRunning?: boolean;
  serviceBinaryPath?: string;
  logPath?: string;
}): Buffer {
  const includeService = opts.includeService !== false;
  const includeConfig = opts.includeConfig !== false;
  const serviceInstalled = opts.serviceInstalled === true;
  const serviceRunning = opts.serviceRunning === true;
  const logStmt = opts.logPath
    ? `fs.appendFileSync(${JSON.stringify(opts.logPath)}, JSON.stringify({ bin: __filename, args }) + "\\n");`
    : "";

  const helpLines = [
    "Usage: pipid <command> [args]",
    "",
    "Commands:",
    "  start     Start the Pipi host daemon",
    "  pair      Generate a one-time E2EE pairing QR code",
    "  devices   List or revoke paired mobile devices",
  ];
  if (includeService) {
    helpLines.push("  service   Manage launchd/systemd background daemon service");
  }
  if (includeConfig) {
    helpLines.push("  config    View or update host configuration");
  }
  helpLines.push("  doctor    Run local environment diagnostics");
  helpLines.push("  version   Print pipid version");

  const script = `#!/usr/bin/env node
const fs = require("node:fs");
const args = process.argv.slice(2);
${logStmt}
if (args[0] === "version" || args[0] === "--version") {
  console.log(${JSON.stringify(`pipid ${opts.version}`)});
  process.exit(0);
}
if (args[0] === "--help" || args[0] === "help" || args[0] === "-h") {
  console.log(${JSON.stringify(helpLines.join("\n"))});
  process.exit(0);
}
if (args[0] === "service") {
  if (${JSON.stringify(!includeService)}) {
    console.error('pipid: unknown subcommand "service"');
    process.exit(2);
  }
  const action = args[1];
  const installed = action === "install" ? true : ${JSON.stringify(serviceInstalled)};
  const running = action === "install" ? true : ${JSON.stringify(serviceRunning)};
  const binaryPath = action === "install" ? __filename : ${JSON.stringify(opts.serviceBinaryPath ?? "")} || __filename;
  console.log(JSON.stringify({
    installed,
    running,
    platform: "darwin",
    servicePath: "/tmp/com.pipi.pipid.plist",
    binaryPath
  }));
  process.exit(0);
}
if (args[0] === "start") {
  setTimeout(() => process.exit(0), 5000);
  return;
}
process.exit(0);
`;
  return Buffer.from(script, "utf8");
}

async function startMockReleaseServer(opts: {
  binaryContent: Buffer;
  assetName?: string;
  serveTampered?: () => boolean;
  failStatus?: () => number | null;
  onDownload?: () => void;
}): Promise<{ baseUrl: string; close: () => Promise<void> }> {
  const assetName = opts.assetName ?? "pipid-darwin-arm64";
  const goodHash = crypto.createHash("sha256").update(opts.binaryContent).digest("hex");

  const server = http.createServer((req, res) => {
    const forcedStatus = opts.failStatus?.() ?? null;
    if (forcedStatus) {
      res.writeHead(forcedStatus);
      res.end("forced error");
      return;
    }
    if (req.url === "/SHA256SUMS") {
      res.writeHead(200, { "Content-Type": "text/plain" });
      res.end(`${goodHash}  ${assetName}\n`);
      return;
    }
    if (req.url === `/${assetName}`) {
      opts.onDownload?.();
      res.writeHead(200, { "Content-Type": "application/octet-stream" });
      res.end(opts.serveTampered?.() ? Buffer.from("TAMPERED!") : opts.binaryContent);
      return;
    }
    res.writeHead(404);
    res.end();
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
  const addr = server.address();
  assert(addr && typeof addr !== "string");
  return {
    baseUrl: `http://127.0.0.1:${addr.port}`,
    close: () =>
      new Promise<void>((resolve) => {
        server.closeAllConnections?.();
        server.close(() => resolve());
      }),
  };
}

test("PIPI_PACKAGE_VERSION matches package.json version", () => {
  const pkgPath = path.resolve(import.meta.dirname, "..", "..", "package.json");
  const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8")) as { version: string };
  assert.equal(PIPI_PACKAGE_VERSION, pkg.version);
});

test("parsePipidVersion and hasRequiredSubcommands handle release, dev, and legacy outputs", () => {
  assert.deepEqual(parsePipidVersion("pipid v0.2.2\n"), { raw: "v0.2.2", semver: "0.2.2" });
  assert.deepEqual(parsePipidVersion("pipid 0.2.2\n"), { raw: "0.2.2", semver: "0.2.2" });
  assert.deepEqual(parsePipidVersion("pipid f75ed06-dirty\n"), { raw: "f75ed06-dirty", semver: null });
  assert.deepEqual(parsePipidVersion("pipid v0.2.2-1-gad798bf\n"), { raw: "v0.2.2-1-gad798bf", semver: null });
  assert.deepEqual(parsePipidVersion(""), { raw: null, semver: null });

  const modernHelp = "Commands:\n  start  Start\n  service  Manage service\n  config  Manage config\n";
  assert.deepEqual(hasRequiredSubcommands(modernHelp), { ok: true, missing: [] });

  const legacyHelp = "Commands:\n  start  Start\n  pair   Pair\n  doctor Doctor\n";
  assert.deepEqual(hasRequiredSubcommands(legacyHelp), { ok: false, missing: ["service", "config"] });
});

test("parseSha256Sums matches asset basename", () => {
  const hashA = "a".repeat(64);
  const hashB = "B".repeat(64);
  const text = `${hashA}  dist/pipid-darwin-arm64\n${hashB} *pipid-linux-amd64\n`;
  assert.equal(parseSha256Sums(text, "pipid-darwin-arm64"), hashA);
  assert.equal(parseSha256Sums(text, "pipid-linux-amd64"), hashB.toLowerCase());
  assert.equal(parseSha256Sums(text, "pipid-windows-amd64"), null);
});

test("findExistingBinary respects priority order", async () => {
  await withTempDir(async (dir) => {
    const fakeHome = path.join(dir, "home");
    const envBin = path.join(dir, "env-pipid");
    const managedBin = path.join(fakeHome, ".local", "share", "pipi", "bin", "pipid");
    const localBin = path.join(fakeHome, ".local", "bin", "pipid");
    const pathDir = path.join(dir, "path-bin");
    const pathBin = path.join(pathDir, "pipid");

    for (const f of [envBin, managedBin, localBin, pathBin]) {
      fs.mkdirSync(path.dirname(f), { recursive: true });
      fs.writeFileSync(f, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    }

    const dmEnv = new DaemonManager({
      homeDir: fakeHome,
      env: { PIPI_DAEMON_BIN: envBin, PATH: pathDir },
    });
    assert.equal(dmEnv.findExistingBinary(), envBin);

    const dmManaged = new DaemonManager({
      homeDir: fakeHome,
      env: { PATH: pathDir },
    });
    assert.equal(dmManaged.findExistingBinary(), managedBin);

    fs.rmSync(managedBin);
    assert.equal(dmManaged.findExistingBinary(), localBin);

    fs.rmSync(localBin);
    assert.equal(dmManaged.findExistingBinary(), pathBin);
  });
});

test("resolveBinary auto-downloads and verifies SHA-256, rejects tampered binary, and ignores legacy ~/.local/bin/pipid", async () => {
  await withTempDir(async (dir) => {
    const fakeHome = path.join(dir, "home");
    // 预置旧版 ~/.local/bin/pipid（无 service / config 子命令，复现真实线上问题）
    const legacyLocalBin = path.join(fakeHome, ".local", "bin", "pipid");
    fs.mkdirSync(path.dirname(legacyLocalBin), { recursive: true });
    fs.writeFileSync(
      legacyLocalBin,
      buildMockPipidScript({ version: "f75ed06-dirty", includeService: false, includeConfig: false }),
      { mode: 0o755 },
    );

    const binaryContent = buildMockPipidScript({ version: "v0.2.2" });
    let serveTampered = false;
    let downloadCount = 0;

    const srv = await startMockReleaseServer({
      binaryContent,
      serveTampered: () => serveTampered,
      onDownload: () => {
        downloadCount += 1;
      },
    });

    try {
      // Tampered checksum must fail and NOT fall back to incompatible legacy ~/.local/bin/pipid.
      serveTampered = true;
      const dm = new DaemonManager({
        homeDir: fakeHome,
        env: { PATH: process.env.PATH ?? "" },
        platform: "darwin",
        arch: "arm64",
        packageVersion: "0.2.2",
        releaseBaseUrl: srv.baseUrl,
      });
      await assert.rejects(
        () => dm.resolveBinary(),
        (err: Error) => {
          assert.match(err.message, /SHA-256 verification failed/);
          assert.match(err.message, /f75ed06-dirty/);
          assert.match(err.message, /service/);
          return true;
        },
      );
      assert.equal(fs.existsSync(dm.getManagedBinPath()), false);

      // Valid checksum installs atomically into managed path and deduplicates concurrent resolves.
      serveTampered = false;
      downloadCount = 0;
      const progress: string[] = [];
      const [installedA, installedB] = await Promise.all([
        dm.resolveBinary((m) => progress.push(m)),
        dm.resolveBinary(),
      ]);
      const expectedManaged = path.join(fakeHome, ".local", "share", "pipi", "bin", "pipid");
      assert.equal(installedA, expectedManaged);
      assert.equal(installedB, expectedManaged);
      assert.equal(downloadCount, 1);
      assert.equal(fs.readFileSync(installedA).equals(binaryContent), true);
      assert(progress.some((m) => m.includes("SHA256SUMS")));
    } finally {
      await srv.close();
    }
  });
});

test("resolveBinary upgrades outdated managed binary and hot-reloads installed service", async () => {
  await withTempDir(async (dir) => {
    const fakeHome = path.join(dir, "home");
    const logPath = path.join(dir, "calls.jsonl");
    const managedBin = path.join(fakeHome, ".local", "share", "pipi", "bin", "pipid");
    fs.mkdirSync(path.dirname(managedBin), { recursive: true });
    // 旧版托管二进制 v0.2.1
    fs.writeFileSync(
      managedBin,
      buildMockPipidScript({ version: "v0.2.1", serviceInstalled: true, serviceRunning: true, logPath }),
      { mode: 0o755 },
    );

    const newBinary = buildMockPipidScript({
      version: "v0.2.2",
      serviceInstalled: true,
      serviceRunning: true,
      serviceBinaryPath: path.join(fakeHome, ".local", "bin", "pipid"),
      logPath,
    });
    const srv = await startMockReleaseServer({ binaryContent: newBinary });

    try {
      const dm = new DaemonManager({
        homeDir: fakeHome,
        env: { PATH: process.env.PATH ?? "" },
        platform: "darwin",
        arch: "arm64",
        packageVersion: "0.2.2",
        releaseBaseUrl: srv.baseUrl,
      });

      const notices: string[] = [];
      const resolved = await dm.resolveBinary((m) => notices.push(m));
      assert.equal(resolved, managedBin);
      assert.equal(notices.some((n) => n.includes("升级至 v0.2.2") && n.includes("重载后台服务")), true);

      const calls = fs
        .readFileSync(logPath, "utf8")
        .trim()
        .split("\n")
        .map((l) => JSON.parse(l) as { args: string[] });
      assert.equal(calls.some((c) => c.args[0] === "service" && c.args[1] === "install"), true);
    } finally {
      await srv.close();
    }
  });
});

test("resolveBinary migrates drifted service path even when managed binary is already up-to-date", async () => {
  await withTempDir(async (dir) => {
    const fakeHome = path.join(dir, "home");
    const logPath = path.join(dir, "calls.jsonl");
    const managedBin = path.join(fakeHome, ".local", "share", "pipi", "bin", "pipid");
    const legacyPath = path.join(fakeHome, ".local", "bin", "pipid");
    fs.mkdirSync(path.dirname(managedBin), { recursive: true });
    fs.writeFileSync(
      managedBin,
      buildMockPipidScript({
        version: "v0.2.2",
        serviceInstalled: true,
        serviceRunning: true,
        serviceBinaryPath: legacyPath,
        logPath,
      }),
      { mode: 0o755 },
    );

    const dm = new DaemonManager({
      homeDir: fakeHome,
      env: { PATH: process.env.PATH ?? "" },
      platform: "darwin",
      arch: "arm64",
      packageVersion: "0.2.2",
      releaseBaseUrl: "http://127.0.0.1:1", // 若命中托管版不应发生任何网络请求
    });

    const notices: string[] = [];
    const resolved = await dm.resolveBinary((m) => notices.push(m));
    assert.equal(resolved, managedBin);
    assert.equal(notices.some((n) => n.includes("自动迁移至托管版")), true);

    const calls = fs
      .readFileSync(logPath, "utf8")
      .trim()
      .split("\n")
      .map((l) => JSON.parse(l) as { args: string[] });
    assert.equal(calls.some((c) => c.args[0] === "service" && c.args[1] === "install"), true);
  });
});

test("resolveBinary restarts running detached daemon after upgrade", async () => {
  await withTempDir(async (dir) => {
    const fakeHome = path.join(dir, "home");
    const pidFile = path.join(fakeHome, ".config", "pipi", "pipid.pid");
    fs.mkdirSync(path.dirname(pidFile), { recursive: true });

    // 启动一个短生命周期的伪旧进程用于验证 SIGTERM + 重启
    const oldChild = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {
      stdio: "ignore",
    });
    assert(oldChild.pid);
    fs.writeFileSync(pidFile, `${oldChild.pid}\n`, { mode: 0o600 });

    const newBinary = buildMockPipidScript({
      version: "v0.2.2",
      serviceInstalled: false,
      serviceRunning: false,
    });
    const srv = await startMockReleaseServer({ binaryContent: newBinary });

    let newPid: number | null = null;
    try {
      const dm = new DaemonManager({
        homeDir: fakeHome,
        pidFilePath: pidFile,
        env: { PATH: process.env.PATH ?? "" },
        platform: "darwin",
        arch: "arm64",
        packageVersion: "0.2.2",
        releaseBaseUrl: srv.baseUrl,
      });

      const notices: string[] = [];
      await dm.resolveBinary((m) => notices.push(m));
      assert.equal(notices.some((n) => n.includes("重启后台守护进程")), true);

      newPid = dm.isPidRunning();
      assert(newPid && newPid !== oldChild.pid);
    } finally {
      if (newPid) {
        try {
          process.kill(newPid, "SIGKILL");
        } catch {
          // ignore
        }
      }
      try {
        process.kill(oldChild.pid, "SIGKILL");
      } catch {
        // ignore
      }
      await srv.close();
    }
  });
});

test("resolveBinary falls back to compatible local binary when offline, and honors PIPI_DAEMON_BIN checks", async () => {
  await withTempDir(async (dir) => {
    const fakeHome = path.join(dir, "home");
    const localCompat = path.join(fakeHome, ".local", "bin", "pipid");
    fs.mkdirSync(path.dirname(localCompat), { recursive: true });
    fs.writeFileSync(localCompat, buildMockPipidScript({ version: "v0.2.1-dev" }), { mode: 0o755 });

    const srv = await startMockReleaseServer({
      binaryContent: Buffer.from("unused"),
      failStatus: () => 503,
    });

    try {
      const dm = new DaemonManager({
        homeDir: fakeHome,
        env: { PATH: process.env.PATH ?? "" },
        platform: "darwin",
        arch: "arm64",
        packageVersion: "0.2.2",
        releaseBaseUrl: srv.baseUrl,
      });

      const notices: string[] = [];
      const resolved = await dm.resolveBinary((m) => notices.push(m));
      assert.equal(resolved, localCompat);
      assert.equal(notices.some((n) => n.includes("已回退使用本地兼容版本")), true);

      // 显式 PIPI_DAEMON_BIN 指向旧版不兼容二进制时，直接报错且不触发下载
      const legacyEnvBin = path.join(dir, "legacy-env-pipid");
      fs.writeFileSync(
        legacyEnvBin,
        buildMockPipidScript({ version: "old-1", includeService: false, includeConfig: false }),
        { mode: 0o755 },
      );
      const dmOverrideBad = new DaemonManager({
        homeDir: fakeHome,
        env: { PATH: process.env.PATH ?? "", PIPI_DAEMON_BIN: legacyEnvBin },
        releaseBaseUrl: srv.baseUrl,
      });
      await assert.rejects(() => dmOverrideBad.resolveBinary(), /PIPI_DAEMON_BIN.*不兼容/);
    } finally {
      await srv.close();
    }
  });
});

test("isPaired stays false when no sqlite db exists", async () => {
  await withTempDir(async (dir) => {
    const dm = new DaemonManager({ homeDir: dir, env: { PATH: "" } });
    assert.equal(dm.isPaired(), false);
    assert.equal(await dm.ensureRunning(), false);

    const dbPath = path.join(dir, ".local", "share", "pipi", "pipid.db");
    fs.mkdirSync(path.dirname(dbPath), { recursive: true });
    fs.writeFileSync(dbPath, "sqlite-placeholder");
    assert.equal(dm.isPaired(), true);
  });
});
