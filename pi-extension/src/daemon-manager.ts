import { execFile, spawn, type ChildProcess } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import https from "node:https";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

export const PIPI_PACKAGE_VERSION = "0.2.1";
export const DEFAULT_RELEASE_REPO = "yuyedaidao/Pipi";
export const DEFAULT_RELAY_URL = "https://relay.pipi.896745231.xyz";

export interface DaemonManagerOptions {
  homeDir?: string;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  arch?: string;
  releaseBaseUrl?: string;
  configPath?: string;
  pidFilePath?: string;
  dataDir?: string;
  managedBinPath?: string;
}

export interface DoctorCheckResult {
  name: string;
  status: string;
  detail: string;
}

export interface DoctorReport {
  ok: boolean;
  relayUrl?: string;
  hostId?: string;
  pairedDevices: number;
  allowedRoots?: string[];
  checks: DoctorCheckResult[];
}

export interface DeviceListItem {
  deviceId: string;
  deviceName: string;
  bundleId: string;
  sendEpoch: number;
  recvEpoch: number;
  revoked: boolean;
  pairedAt: number;
}

export interface ServiceStatusReport {
  installed: boolean;
  running: boolean;
  platform: string;
  servicePath: string;
  binaryPath: string;
}

export interface ConfigShowReport {
  configPath: string;
  hostId: string;
  hostName: string;
  relayUrl: string;
  allowedRoots: string[];
}

export type ServiceAction = "install" | "uninstall" | "restart" | "status";

export class DaemonManager {
  private readonly homeDir: string;
  private readonly env: NodeJS.ProcessEnv;
  private readonly platform: NodeJS.Platform;
  private readonly arch: string;
  private readonly releaseBaseUrl: string;
  private readonly configPath?: string;
  private readonly pidFilePath: string;
  private readonly dataDir: string;
  private readonly managedBinPath: string;

  constructor(opts: DaemonManagerOptions = {}) {
    this.homeDir = opts.homeDir ?? os.homedir();
    this.env = opts.env ?? process.env;
    this.platform = opts.platform ?? process.platform;
    this.arch = opts.arch ?? process.arch;
    this.releaseBaseUrl =
      opts.releaseBaseUrl ??
      this.env.PIPI_RELEASE_BASE_URL ??
      `https://github.com/${DEFAULT_RELEASE_REPO}/releases/download/v${PIPI_PACKAGE_VERSION}`;
    this.configPath = opts.configPath;
    this.dataDir = opts.dataDir ?? path.join(this.homeDir, ".local", "share", "pipi");
    this.pidFilePath = opts.pidFilePath ?? path.join(this.homeDir, ".config", "pipi", "pipid.pid");
    this.managedBinPath = opts.managedBinPath ?? path.join(this.dataDir, "bin", "pipid");
  }

  /**
   * Returns the platform asset suffix (`darwin-arm64`, `linux-amd64`, `linux-arm64`)
   * or null if unsupported.
   */
  public releaseAssetName(): string | null {
    if (this.platform === "darwin" && this.arch === "arm64") {
      return "pipid-darwin-arm64";
    }
    if (this.platform === "linux" && this.arch === "x64") {
      return "pipid-linux-amd64";
    }
    if (this.platform === "linux" && this.arch === "arm64") {
      return "pipid-linux-arm64";
    }
    return null;
  }

  /**
   * Fast synchronous check for whether the host appears to be paired.
   * Zero network calls and zero latency impact when unpaired.
   */
  public isPaired(): boolean {
    const dbCandidates = [
      path.join(this.dataDir, "pipid.db"),
      path.join(this.homeDir, ".config", "pipi", "data", "pipid.db"),
    ];
    return dbCandidates.some((p) => {
      try {
        return fs.statSync(p).size > 0;
      } catch {
        return false;
      }
    });
  }

  /**
   * Resolve an existing executable `pipid` binary without downloading.
   * Priority:
   *   1. PIPI_DAEMON_BIN
   *   2. ~/.local/share/pipi/bin/pipid
   *   3. ~/.local/bin/pipid
   *   4. pipid on PATH
   */
  public findExistingBinary(): string | null {
    const candidates: string[] = [];
    if (this.env.PIPI_DAEMON_BIN) {
      candidates.push(this.env.PIPI_DAEMON_BIN);
    }
    candidates.push(this.managedBinPath);
    candidates.push(path.join(this.homeDir, ".local", "bin", "pipid"));

    const pathDirs = (this.env.PATH ?? "").split(path.delimiter).filter(Boolean);
    for (const dir of pathDirs) {
      candidates.push(path.join(dir, "pipid"));
    }

    for (const candidate of candidates) {
      if (isExecutable(candidate)) {
        return candidate;
      }
    }
    return null;
  }

  /**
   * Resolve `pipid` binary, auto-downloading and SHA-256 verifying from GitHub Releases if missing.
   */
  public async resolveBinary(onProgress?: (msg: string) => void): Promise<string> {
    const existing = this.findExistingBinary();
    if (existing) {
      return existing;
    }

    const asset = this.releaseAssetName();
    if (!asset) {
      throw new Error(
        `Unsupported platform ${this.platform}/${this.arch} for automatic pipid download. Set PIPI_DAEMON_BIN or build from source.`,
      );
    }

    const base = this.releaseBaseUrl.replace(/\/+$/, "");
    const sumsUrl = `${base}/SHA256SUMS`;
    const binUrl = `${base}/${asset}`;

    onProgress?.(`Downloading checksum manifest (${sumsUrl})...`);
    const sumsText = (await downloadBytes(sumsUrl)).toString("utf8");
    const expectedHash = parseSha256Sums(sumsText, asset);
    if (!expectedHash) {
      throw new Error(`Checksum entry for ${asset} not found in ${sumsUrl}`);
    }

    onProgress?.(`Downloading ${asset}...`);
    const binBytes = await downloadBytes(binUrl);
    const actualHash = crypto.createHash("sha256").update(binBytes).digest("hex");
    if (actualHash !== expectedHash) {
      throw new Error(
        `SHA-256 verification failed for ${asset}: expected ${expectedHash}, got ${actualHash}`,
      );
    }

    fs.mkdirSync(path.dirname(this.managedBinPath), { recursive: true, mode: 0o700 });
    const tmpPath = `${this.managedBinPath}.tmp-${process.pid}-${Date.now()}`;
    try {
      fs.writeFileSync(tmpPath, binBytes, { mode: 0o755 });
      fs.renameSync(tmpPath, this.managedBinPath);
    } catch (err) {
      try {
        fs.rmSync(tmpPath, { force: true });
      } catch {
        // ignore cleanup errors
      }
      throw err;
    }
    return this.managedBinPath;
  }

  public isPidRunning(): number | null {
    try {
      const raw = fs.readFileSync(this.pidFilePath, "utf8").trim();
      const pid = Number.parseInt(raw, 10);
      if (!Number.isFinite(pid) || pid <= 0) {
        return null;
      }
      process.kill(pid, 0);
      return pid;
    } catch {
      return null;
    }
  }

  /**
   * Ensure `pipid` is running when already paired. Silent no-op when unpaired.
   */
  public async ensureRunning(): Promise<boolean> {
    if (!this.isPaired()) {
      return false;
    }
    const bin = this.findExistingBinary();
    if (!bin) {
      return false;
    }
    try {
      const svc = await this.runService("status");
      if (svc.running) {
        return true;
      }
    } catch {
      // fall through to detached spawn check
    }
    if (this.isPidRunning()) {
      return true;
    }
    return this.startDetached(bin);
  }

  public startDetached(binPath?: string): boolean {
    const bin = binPath ?? this.findExistingBinary();
    if (!bin) {
      return false;
    }
    const args = ["start"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    fs.mkdirSync(path.dirname(this.pidFilePath), { recursive: true, mode: 0o700 });
    const child = spawn(bin, args, {
      detached: true,
      stdio: "ignore",
      env: this.env,
    });
    if (child.pid) {
      try {
        fs.writeFileSync(this.pidFilePath, `${child.pid}\n`, { mode: 0o600 });
      } catch {
        // ignore pid write failure
      }
    }
    child.unref();
    return Boolean(child.pid);
  }

  public async stopDaemon(): Promise<{ stopped: boolean; detail: string }> {
    const bin = this.findExistingBinary();
    if (bin) {
      try {
        const svc = await this.runService("status");
        if (svc.installed && svc.running) {
          await this.runService("uninstall");
          return { stopped: true, detail: `Stopped and unloaded ${svc.servicePath}` };
        }
      } catch {
        // fallback to pid stop
      }
    }
    const pid = this.isPidRunning();
    if (!pid) {
      return { stopped: false, detail: "pipid is not running." };
    }
    try {
      process.kill(pid, "SIGTERM");
      fs.rmSync(this.pidFilePath, { force: true });
      return { stopped: true, detail: `Sent SIGTERM to pipid (pid ${pid}).` };
    } catch (err) {
      return { stopped: false, detail: `Failed to stop pipid (pid ${pid}): ${errorMessage(err)}` };
    }
  }

  public async runConfigShow(): Promise<ConfigShowReport> {
    const bin = await this.resolveBinary();
    const args = ["config", "show", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    return this.execJson<ConfigShowReport>(bin, args);
  }

  public async runConfigAllow(dir: string): Promise<ConfigShowReport> {
    const bin = await this.resolveBinary();
    const args = ["config", "allow", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    args.push(dir);
    return this.execJson<ConfigShowReport>(bin, args);
  }

  public async runConfigSetRelay(url: string): Promise<ConfigShowReport> {
    const bin = await this.resolveBinary();
    const args = ["config", "set-relay", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    args.push(url);
    return this.execJson<ConfigShowReport>(bin, args);
  }

  public async runDoctor(skipRelay = false): Promise<DoctorReport> {
    const bin = await this.resolveBinary();
    const args = ["doctor", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    if (skipRelay) {
      args.push("--skip-relay");
    }
    return this.execJson<DoctorReport>(bin, args, true);
  }

  public async runDevicesList(includeAll = false): Promise<DeviceListItem[]> {
    const bin = await this.resolveBinary();
    const args = ["devices", "list", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    if (includeAll) {
      args.push("--all");
    }
    return this.execJson<DeviceListItem[]>(bin, args);
  }

  public async runDeviceRevoke(target: string | { all: true }): Promise<string> {
    const bin = await this.resolveBinary();
    const args = ["devices", "revoke"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    if (typeof target === "string") {
      args.push(target);
    } else {
      args.push("--all");
    }
    const { stdout } = await execFileAsync(bin, args, {
      env: this.env,
      timeout: 15_000,
      maxBuffer: 2 * 1024 * 1024,
    });
    return stdout.trim();
  }

  public async runService(action: ServiceAction): Promise<ServiceStatusReport> {
    const bin = await this.resolveBinary();
    const args = ["service", action, "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    return this.execJson<ServiceStatusReport>(bin, args);
  }

  public spawnPairJsonEvents(binPath: string, relayUrl?: string): ChildProcess {
    const args = ["pair", "--json-events"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    if (relayUrl) {
      args.push("--relay", relayUrl);
    }
    return spawn(binPath, args, {
      stdio: ["ignore", "pipe", "pipe"],
      env: this.env,
    });
  }

  private async execJson<T>(bin: string, args: string[], allowNonZero = false): Promise<T> {
    try {
      const { stdout } = await execFileAsync(bin, args, {
        env: this.env,
        timeout: 15_000,
        maxBuffer: 2 * 1024 * 1024,
      });
      return JSON.parse(stdout.trim()) as T;
    } catch (err) {
      if (allowNonZero && err && typeof err === "object" && "stdout" in err) {
        const stdout = String((err as { stdout?: unknown }).stdout ?? "").trim();
        if (stdout.startsWith("{") || stdout.startsWith("[")) {
          return JSON.parse(stdout) as T;
        }
      }
      const stderr = err && typeof err === "object" && "stderr" in err
        ? String((err as { stderr?: unknown }).stderr ?? "").trim()
        : "";
      throw new Error(stderr || errorMessage(err));
    }
  }
}

export function parseSha256Sums(sumsText: string, assetName: string): string | null {
  for (const rawLine of sumsText.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    const match = /^([0-9a-fA-F]{64})\s+\*?(.+)$/.exec(line);
    if (!match) continue;
    const hash = match[1].toLowerCase();
    const file = path.basename(match[2].trim());
    if (file === assetName) {
      return hash;
    }
  }
  return null;
}

function isExecutable(filePath: string): boolean {
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile()) return false;
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function downloadBytes(urlStr: string, redirectsLeft = 5): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    const parsed = new URL(urlStr);
    const transport = parsed.protocol === "http:" ? http : https;
    const req = transport.get(parsed, (res) => {
      const status = res.statusCode ?? 0;
      if (status >= 300 && status < 400 && res.headers.location && redirectsLeft > 0) {
        res.resume();
        const nextUrl = new URL(res.headers.location, parsed).toString();
        downloadBytes(nextUrl, redirectsLeft - 1).then(resolve, reject);
        return;
      }
      if (status !== 200) {
        res.resume();
        reject(new Error(`HTTP ${status} downloading ${urlStr}`));
        return;
      }
      const chunks: Buffer[] = [];
      res.on("data", (chunk: Buffer) => chunks.push(chunk));
      res.on("end", () => resolve(Buffer.concat(chunks)));
      res.on("error", reject);
    });
    req.setTimeout(30_000, () => {
      req.destroy(new Error(`Timed out downloading ${urlStr}`));
    });
    req.on("error", reject);
  });
}

function errorMessage(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}
