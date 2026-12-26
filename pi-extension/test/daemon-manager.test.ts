import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { DaemonManager, parseSha256Sums } from "../src/daemon-manager.js";

function withTempDir(fn: (dir: string) => Promise<void>): Promise<void> {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pipi-dm-test-"));
  return fn(dir).finally(() => {
    fs.rmSync(dir, { recursive: true, force: true });
  });
}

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

test("resolveBinary auto-downloads and verifies SHA-256, rejects tampered binary", async () => {
  await withTempDir(async (dir) => {
    const fakeHome = path.join(dir, "home");
    const binaryContent = Buffer.from("#!/bin/sh\necho pipid-mock\n");
    const goodHash = crypto.createHash("sha256").update(binaryContent).digest("hex");
    let serveTampered = false;

    const server = http.createServer((req, res) => {
      if (req.url === "/SHA256SUMS") {
        res.writeHead(200, { "Content-Type": "text/plain" });
        res.end(`${goodHash}  pipid-darwin-arm64\n`);
        return;
      }
      if (req.url === "/pipid-darwin-arm64") {
        res.writeHead(200, { "Content-Type": "application/octet-stream" });
        res.end(serveTampered ? Buffer.from("TAMPERED!") : binaryContent);
        return;
      }
      res.writeHead(404);
      res.end();
    });

    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
    const addr = server.address();
    assert(addr && typeof addr !== "string");
    const baseUrl = `http://127.0.0.1:${addr.port}`;

    try {
      // Tampered checksum must fail and leave no managed binary behind.
      serveTampered = true;
      const dmBad = new DaemonManager({
        homeDir: fakeHome,
        env: { PATH: "" },
        platform: "darwin",
        arch: "arm64",
        releaseBaseUrl: baseUrl,
      });
      await assert.rejects(() => dmBad.resolveBinary(), /SHA-256 verification failed/);
      assert.equal(dmBad.findExistingBinary(), null);

      // Valid checksum installs atomically with executable bit.
      serveTampered = false;
      const progress: string[] = [];
      const installed = await dmBad.resolveBinary((m) => progress.push(m));
      assert.equal(installed, path.join(fakeHome, ".local", "share", "pipi", "bin", "pipid"));
      assert.equal(fs.readFileSync(installed).equals(binaryContent), true);
      assert(progress.length >= 2);
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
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
