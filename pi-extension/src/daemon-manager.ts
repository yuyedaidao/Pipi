import { execFile, spawn, type ChildProcess } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import https from "node:https";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

const FALLBACK_PACKAGE_VERSION = "0.2.3";
const PROBE_TIMEOUT_MS = 5_000;
const DETACHED_STOP_TIMEOUT_MS = 2_000;
const DETACHED_STOP_POLL_MS = 100;

/**
 * 当前 pi-pipi 扩展要求 pipid 必须具备的核心子命令集合。
 * 任一缺失即视为不兼容旧版，避免触发 `unknown subcommand "service"` 等运行时报错。
 */
export const REQUIRED_PIPID_SUBCOMMANDS = ["service", "config"] as const;

/**
 * 从同包 package.json 读取版本号作为单一事实源，兼容 src/ 与 dist/src/ 目录结构。
 */
export function loadPackageVersion(): string {
  try {
    const currentDir = path.dirname(fileURLToPath(import.meta.url));
    const candidates = [
      path.resolve(currentDir, "..", "package.json"),
      path.resolve(currentDir, "..", "..", "package.json"),
    ];
    for (const candidate of candidates) {
      if (!fs.existsSync(candidate)) continue;
      const raw = JSON.parse(fs.readFileSync(candidate, "utf8")) as {
        name?: unknown;
        version?: unknown;
      };
      if (typeof raw.version === "string" && raw.version.trim().length > 0) {
        return raw.version.trim();
      }
    }
  } catch {
    // 读取失败时回退到内置常量
  }
  return FALLBACK_PACKAGE_VERSION;
}

export const PIPI_PACKAGE_VERSION = loadPackageVersion();
export const DEFAULT_RELEASE_REPO = "yuyedaidao/Pipi";
export const DEFAULT_RELAY_URL = "https://relay.pipi.896745231.xyz";

export interface DaemonManagerOptions {
  homeDir?: string;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  arch?: string;
  packageVersion?: string;
  releaseBaseUrl?: string;
  configPath?: string;
  pidFilePath?: string;
  dataDir?: string;
  managedBinPath?: string;
}

export interface ParsedPipidVersion {
  raw: string | null;
  semver: string | null;
}

export interface BinaryProbeResult {
  path: string;
  version: string | null;
  rawVersion: string | null;
  compatible: boolean;
  missingSubcommands: string[];
  probeError?: string;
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

interface CachedProbeEntry {
  mtimeMs: number;
  size: number;
  result: BinaryProbeResult;
}

export class DaemonManager {
  private readonly homeDir: string;
  private readonly env: NodeJS.ProcessEnv;
  private readonly platform: NodeJS.Platform;
  private readonly arch: string;
  private readonly targetVersion: string;
  private readonly releaseBaseUrl: string;
  private readonly configPath?: string;
  private readonly pidFilePath: string;
  private readonly dataDir: string;
  private readonly managedBinPath: string;

  /** 按文件路径缓存能力/版本探测结果，并以 (mtimeMs, size) 自动失效。 */
  private readonly probeCache = new Map<string, CachedProbeEntry>();
  /** 并发解析去重句柄，防止 /pipi status 等并发调用触发重复下载。 */
  private inFlightResolve: Promise<string> | null = null;
  private readonly progressListeners = new Set<(msg: string) => void>();
  /** 记录已完成系统服务路径对齐检查的托管二进制路径，避免重复检查。 */
  private serviceReconciledForBin: string | null = null;

  constructor(opts: DaemonManagerOptions = {}) {
    this.homeDir = opts.homeDir ?? os.homedir();
    this.env = opts.env ?? process.env;
    this.platform = opts.platform ?? process.platform;
    this.arch = opts.arch ?? process.arch;
    this.targetVersion = normalizeSemver(opts.packageVersion ?? PIPI_PACKAGE_VERSION) ?? PIPI_PACKAGE_VERSION;
    this.releaseBaseUrl =
      opts.releaseBaseUrl ??
      this.env.PIPI_RELEASE_BASE_URL ??
      `https://github.com/${DEFAULT_RELEASE_REPO}/releases/download/v${this.targetVersion}`;
    this.configPath = opts.configPath;
    this.dataDir = opts.dataDir ?? path.join(this.homeDir, ".local", "share", "pipi");
    this.pidFilePath = opts.pidFilePath ?? path.join(this.homeDir, ".config", "pipi", "pipid.pid");
    this.managedBinPath = opts.managedBinPath ?? path.join(this.dataDir, "bin", "pipid");
  }

  public getTargetVersion(): string {
    return this.targetVersion;
  }

  public getManagedBinPath(): string {
    return this.managedBinPath;
  }

  public getConfigPath(): string {
    return this.configPath ?? path.join(this.homeDir, ".config", "pipi", "config.toml");
  }

  public hasConfigFile(): boolean {
    try {
      return fs.statSync(this.getConfigPath()).isFile();
    } catch {
      return false;
    }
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
   * Resolve an existing executable `pipid` binary synchronously without downloading.
   * Priority:
   *   1. PIPI_DAEMON_BIN
   *   2. ~/.local/share/pipi/bin/pipid
   *   3. ~/.local/bin/pipid
   *   4. pipid on PATH
   */
  public findExistingBinary(): string | null {
    const candidates = this.collectLocalCandidates(true);
    return candidates[0] ?? null;
  }

  /**
   * 探测目标二进制的版本号与必需子命令兼容性（带文件元信息缓存）。
   */
  public async probeBinary(binPath: string): Promise<BinaryProbeResult> {
    let stat: fs.Stats;
    try {
      stat = fs.statSync(binPath);
    } catch (err) {
      return {
        path: binPath,
        version: null,
        rawVersion: null,
        compatible: false,
        missingSubcommands: [...REQUIRED_PIPID_SUBCOMMANDS],
        probeError: errorMessage(err),
      };
    }

    const cached = this.probeCache.get(binPath);
    if (cached && cached.mtimeMs === stat.mtimeMs && cached.size === stat.size) {
      return cached.result;
    }

    const [versionExec, helpExec] = await Promise.all([
      execCommandSafe(binPath, ["version"], this.env, PROBE_TIMEOUT_MS),
      execCommandSafe(binPath, ["--help"], this.env, PROBE_TIMEOUT_MS),
    ]);

    const versionCombined = `${versionExec.stdout}\n${versionExec.stderr}`.trim();
    const parsedVersion = parsePipidVersion(versionCombined);
    const helpCombined = `${helpExec.stdout}\n${helpExec.stderr}`.trim();
    const subCheck = hasRequiredSubcommands(helpCombined);

    const probeError =
      versionExec.spawnError ?? helpExec.spawnError ?? (helpCombined.length === 0 ? "empty --help output" : undefined);

    const result: BinaryProbeResult = {
      path: binPath,
      version: parsedVersion.semver,
      rawVersion: parsedVersion.raw,
      compatible: !versionExec.spawnError && !helpExec.spawnError && subCheck.ok,
      missingSubcommands: subCheck.missing,
      probeError,
    };

    this.probeCache.set(binPath, {
      mtimeMs: stat.mtimeMs,
      size: stat.size,
      result,
    });
    return result;
  }

  /**
   * 解析并确保兼容版本的 `pipid` 就绪（托管优先 + 版本锁定 + 并发去重 + 热重载 + 离线回退）：
   *   1. 若显式设置了 PIPI_DAEMON_BIN，尊重开发者指定并校验兼容性；
   *   2. 否则优先校验托管目录 ~/.local/share/pipi/bin/pipid 是否匹配扩展版本且兼容，顺带自愈旧服务路径漂移；
   *   3. 托管版缺失或版本不匹配时自动下载并校验 SHA-256，升级完成后热重载已安装的后台服务或运行中进程；
   *   4. 若离线/下载失败，按 managed -> ~/.local/bin -> PATH 顺序回退到首个通过能力探针的兼容版本，绝不复用不兼容旧版。
   */
  public async resolveBinary(onProgress?: (msg: string) => void): Promise<string> {
    if (onProgress) {
      this.progressListeners.add(onProgress);
    }
    if (!this.inFlightResolve) {
      this.inFlightResolve = this.resolveBinaryInternal().finally(() => {
        this.inFlightResolve = null;
        this.progressListeners.clear();
      });
    }
    try {
      return await this.inFlightResolve;
    } finally {
      if (onProgress) {
        this.progressListeners.delete(onProgress);
      }
    }
  }

  private emitProgress(msg: string): void {
    for (const listener of this.progressListeners) {
      try {
        listener(msg);
      } catch {
        // ignore listener errors
      }
    }
  }

  private async resolveBinaryInternal(): Promise<string> {
    // 1. 开发者显式覆盖 PIPI_DAEMON_BIN
    const envOverride = this.env.PIPI_DAEMON_BIN?.trim();
    if (envOverride) {
      if (!isExecutable(envOverride)) {
        throw new Error(
          `环境变量 PIPI_DAEMON_BIN 指定的 pipid 不可执行：${envOverride}。请检查路径权限或取消该环境变量以使用自动托管版本。`,
        );
      }
      const probe = await this.probeBinary(envOverride);
      if (!probe.compatible) {
        throw new Error(
          `PIPI_DAEMON_BIN 指定的 pipid 版本过旧或不兼容：${envOverride}（版本: ${probe.rawVersion ?? "未知"}，缺少子命令: ${probe.missingSubcommands.join(", ") || "未知"}）。请重新编译更新该路径，或取消 PIPI_DAEMON_BIN 让扩展自动托管 v${this.targetVersion}。`,
        );
      }
      return envOverride;
    }

    // 2. 优先检查托管目录是否已安装且严格匹配当前扩展版本
    let managedProbe: BinaryProbeResult | null = null;
    if (isExecutable(this.managedBinPath)) {
      managedProbe = await this.probeBinary(this.managedBinPath);
      if (managedProbe.compatible && managedProbe.version === this.targetVersion) {
        await this.reconcileInstalledService(this.managedBinPath);
        return this.managedBinPath;
      }
    }

    // 3. 缺失或版本不匹配时尝试自动下载并校验 SHA-256
    let downloadError: string | null = null;
    const asset = this.releaseAssetName();
    if (!asset) {
      downloadError = `当前平台 ${this.platform}/${this.arch} 暂无预编译 pipid 发布包`;
    } else {
      try {
        if (managedProbe) {
          this.emitProgress(
            `检测到托管 pipid 版本 (${managedProbe.rawVersion ?? "未知"}) 与扩展 v${this.targetVersion} 不一致，正在自动更新...`,
          );
        } else {
          this.emitProgress(`正在准备托管版 pipid v${this.targetVersion}...`);
        }

        await this.downloadAndInstallManagedBinary(asset);
        this.probeCache.delete(this.managedBinPath);
        this.serviceReconciledForBin = null;

        const freshProbe = await this.probeBinary(this.managedBinPath);
        if (!freshProbe.compatible) {
          throw new Error(
            `下载的 pipid 无法通过兼容性自检（版本: ${freshProbe.rawVersion ?? "未知"}，缺少子命令: ${freshProbe.missingSubcommands.join(", ") || "未知"}${freshProbe.probeError ? `，原因: ${freshProbe.probeError}` : ""}）`,
          );
        }

        await this.reloadRunningDaemonAfterUpgrade(this.managedBinPath);
        return this.managedBinPath;
      } catch (err) {
        downloadError = errorMessage(err);
      }
    }

    // 4. 下载失败/离线/不支持平台时，按优先级回退到首个兼容本地版本
    const fallbackCandidates = this.collectLocalCandidates(false);
    const incompatibleFound: BinaryProbeResult[] = [];
    for (const candidate of fallbackCandidates) {
      const probe =
        candidate === this.managedBinPath && managedProbe
          ? managedProbe
          : await this.probeBinary(candidate);
      if (probe.compatible) {
        this.emitProgress(
          `自动同步 pipid v${this.targetVersion} 失败（${downloadError}），已回退使用本地兼容版本 ${candidate} (${probe.rawVersion ?? "unknown"})。`,
        );
        return candidate;
      }
      incompatibleFound.push(probe);
    }

    const detailLines = [
      `无法自动获取 pipid v${this.targetVersion}：${downloadError ?? "未知错误"}。`,
    ];
    if (incompatibleFound.length > 0) {
      const summary = incompatibleFound
        .map(
          (p) =>
            `${p.path} (版本: ${p.rawVersion ?? "未知"}，缺少子命令: ${p.missingSubcommands.join(", ") || "未知"})`,
        )
        .join("; ");
      detailLines.push(`已跳过本机不兼容旧版 pipid：${summary}。`);
    }
    detailLines.push(
      `请检查网络后重试（自动下载至 ${this.managedBinPath}），或通过源码执行 \`make install-pipid\` 升级本地版本，或设置 PIPI_DAEMON_BIN。`,
    );
    throw new Error(detailLines.join("\n"));
  }

  private async downloadAndInstallManagedBinary(asset: string): Promise<void> {
    const base = this.releaseBaseUrl.replace(/\/+$/, "");
    const sumsUrl = `${base}/SHA256SUMS`;
    const binUrl = `${base}/${asset}`;

    this.emitProgress(`Downloading checksum manifest (${sumsUrl})...`);
    const sumsText = (await downloadBytes(sumsUrl)).toString("utf8");
    const expectedHash = parseSha256Sums(sumsText, asset);
    if (!expectedHash) {
      throw new Error(`Checksum entry for ${asset} not found in ${sumsUrl}`);
    }

    this.emitProgress(`Downloading ${asset}...`);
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
  }

  /**
   * 托管版已是最新版本时，检查已安装的 launchd/systemd 服务是否仍指向历史旧路径（如 ~/.local/bin/pipid）。
   * 若存在路径漂移则自动执行 `service install` 平滑迁移并重载。
   */
  private async reconcileInstalledService(binPath: string): Promise<void> {
    if (this.serviceReconciledForBin === binPath) {
      return;
    }
    this.serviceReconciledForBin = binPath;
    try {
      const status = await this.execServiceWithBin(binPath, "status");
      if (!status.installed) {
        return;
      }
      const configuredNorm = normalizeRealPath(status.binaryPath);
      const targetNorm = normalizeRealPath(binPath);
      if (configuredNorm && targetNorm && configuredNorm !== targetNorm) {
        const updated = await this.execServiceWithBin(binPath, "install");
        this.emitProgress(
          `检测到后台服务仍指向旧路径 (${status.binaryPath})，已自动迁移至托管版 (${binPath}) 并${updated.running ? "重载运行" : "更新配置"}。`,
        );
      }
    } catch {
      // 不因服务自检失败阻断主命令执行
    }
  }

  /**
   * 托管版完成下载/升级后，若本机已有安装的系统服务或正在运行的 detached 进程，自动热重载至新版；
   * 若此前既未安装服务也未运行，则不主动拉起后台进程（不打扰未配对用户）。
   */
  private async reloadRunningDaemonAfterUpgrade(binPath: string): Promise<void> {
    this.serviceReconciledForBin = binPath;
    try {
      const status = await this.execServiceWithBin(binPath, "status");
      if (status.installed) {
        const installed = await this.execServiceWithBin(binPath, "install");
        this.emitProgress(
          `已将 pipid 升级至 v${this.targetVersion}，并自动更新重载后台服务 (${installed.servicePath})。`,
        );
        return;
      }
    } catch {
      // 无法查询/重载系统服务时继续检查 detached PID
    }

    const oldPid = this.isPidRunning();
    if (oldPid) {
      try {
        process.kill(oldPid, "SIGTERM");
        await waitForPidExit(oldPid, DETACHED_STOP_TIMEOUT_MS);
      } catch {
        // 忽略旧进程已退出等竞态
      }
      try {
        fs.rmSync(this.pidFilePath, { force: true });
      } catch {
        // ignore
      }
      const restarted = this.startDetached(binPath);
      this.emitProgress(
        restarted
          ? `已将 pipid 升级至 v${this.targetVersion}，并重启后台守护进程。`
          : `已将 pipid 升级至 v${this.targetVersion}（旧进程已停止，请运行 /pipi start 重新启动）。`,
      );
      return;
    }

    this.emitProgress(`已就绪 pipid v${this.targetVersion}（${binPath}）。`);
  }

  private collectLocalCandidates(includeEnvOverride: boolean): string[] {
    const rawCandidates: string[] = [];
    if (includeEnvOverride && this.env.PIPI_DAEMON_BIN?.trim()) {
      rawCandidates.push(this.env.PIPI_DAEMON_BIN.trim());
    }
    rawCandidates.push(this.managedBinPath);
    rawCandidates.push(path.join(this.homeDir, ".local", "bin", "pipid"));

    const pathDirs = (this.env.PATH ?? "").split(path.delimiter).filter(Boolean);
    for (const dir of pathDirs) {
      rawCandidates.push(path.join(dir, "pipid"));
    }

    const seen = new Set<string>();
    const existing: string[] = [];
    for (const candidate of rawCandidates) {
      if (!candidate) continue;
      const resolvedKey = path.resolve(candidate);
      if (seen.has(resolvedKey)) continue;
      seen.add(resolvedKey);
      if (isExecutable(candidate)) {
        existing.push(candidate);
      }
    }
    return existing;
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
   * Ensure `pipid` is running when already paired.
   * 严格保持零网络、零控制台噪音：不触发下载，仅使用本地已有可执行文件。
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
      const svc = await this.execServiceWithBin(bin, "status");
      if (svc.running) {
        return true;
      }
    } catch {
      // fall through to detached spawn check (兼容旧版不支持 service 子命令时静默降级)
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
        const svc = await this.execServiceWithBin(bin, "status");
        if (svc.installed && svc.running) {
          await this.execServiceWithBin(bin, "uninstall");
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

  public async runConfigShow(onProgress?: (msg: string) => void): Promise<ConfigShowReport> {
    const bin = await this.resolveBinary(onProgress);
    const args = ["config", "show", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    return this.execJson<ConfigShowReport>(bin, args);
  }

  public async runConfigAllow(dir: string, onProgress?: (msg: string) => void): Promise<ConfigShowReport> {
    const bin = await this.resolveBinary(onProgress);
    const args = ["config", "allow", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    args.push(dir);
    return this.execJson<ConfigShowReport>(bin, args);
  }

  public async runConfigSetRelay(url: string, onProgress?: (msg: string) => void): Promise<ConfigShowReport> {
    const bin = await this.resolveBinary(onProgress);
    const args = ["config", "set-relay", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    args.push(url);
    return this.execJson<ConfigShowReport>(bin, args);
  }

  public async runDoctor(skipRelay = false, onProgress?: (msg: string) => void): Promise<DoctorReport> {
    const bin = await this.resolveBinary(onProgress);
    const args = ["doctor", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    if (skipRelay) {
      args.push("--skip-relay");
    }
    return this.execJson<DoctorReport>(bin, args, true);
  }

  public async runDevicesList(includeAll = false, onProgress?: (msg: string) => void): Promise<DeviceListItem[]> {
    const bin = await this.resolveBinary(onProgress);
    const args = ["devices", "list", "--json"];
    if (this.configPath) {
      args.push("--config", this.configPath);
    }
    if (includeAll) {
      args.push("--all");
    }
    return this.execJson<DeviceListItem[]>(bin, args);
  }

  public async runDeviceRevoke(
    target: string | { all: true },
    onProgress?: (msg: string) => void,
  ): Promise<string> {
    const bin = await this.resolveBinary(onProgress);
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

  public async runService(action: ServiceAction, onProgress?: (msg: string) => void): Promise<ServiceStatusReport> {
    const bin = await this.resolveBinary(onProgress);
    return this.execServiceWithBin(bin, action);
  }

  private async execServiceWithBin(bin: string, action: ServiceAction): Promise<ServiceStatusReport> {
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

/**
 * 解析 `pipid version` 输出，提取原始版本标识与规范化 semver（仅精确 X.Y.Z 发布号填充 semver）。
 */
export function parsePipidVersion(output: string): ParsedPipidVersion {
  const firstLine = output
    .split(/\r?\n/)
    .map((line) => line.trim())
    .find((line) => line.length > 0);
  if (!firstLine) {
    return { raw: null, semver: null };
  }
  const match = /^(?:pipid\s+)?([^\s]+)$/i.exec(firstLine);
  if (!match) {
    return { raw: null, semver: null };
  }
  const raw = match[1].trim();
  if (!raw || raw.startsWith("-") || raw.endsWith(":")) {
    return { raw: null, semver: null };
  }
  return {
    raw,
    semver: normalizeSemver(raw),
  };
}

/**
 * 校验 `pipid --help` 输出是否声明了所有必需子命令。
 */
export function hasRequiredSubcommands(helpOutput: string): { ok: boolean; missing: string[] } {
  const missing: string[] = [];
  for (const sub of REQUIRED_PIPID_SUBCOMMANDS) {
    const pattern = new RegExp(`(?:^|\\r?\\n)\\s*${sub}\\b`, "i");
    if (!pattern.test(helpOutput)) {
      missing.push(sub);
    }
  }
  return {
    ok: missing.length === 0,
    missing,
  };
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

function normalizeSemver(raw: string): string | null {
  const match = /^v?(\d+\.\d+\.\d+)$/.exec(raw.trim());
  return match ? match[1] : null;
}

function normalizeRealPath(p: string | undefined): string | null {
  if (!p || !p.trim()) return null;
  const trimmed = p.trim();
  try {
    return fs.realpathSync(trimmed);
  } catch {
    return path.resolve(trimmed);
  }
}

async function execCommandSafe(
  bin: string,
  args: string[],
  env: NodeJS.ProcessEnv,
  timeoutMs: number,
): Promise<{ stdout: string; stderr: string; exitCode: number; spawnError?: string }> {
  try {
    const { stdout, stderr } = await execFileAsync(bin, args, {
      env,
      timeout: timeoutMs,
      maxBuffer: 256 * 1024,
    });
    return { stdout: String(stdout ?? ""), stderr: String(stderr ?? ""), exitCode: 0 };
  } catch (err) {
    const obj = err as {
      stdout?: unknown;
      stderr?: unknown;
      code?: unknown;
      killed?: unknown;
    };
    const stdout = String(obj?.stdout ?? "");
    const stderr = String(obj?.stderr ?? "");
    const code = typeof obj?.code === "number" ? obj.code : 1;
    const isSpawnError = typeof obj?.code === "string" || Boolean(obj?.killed);
    return {
      stdout,
      stderr,
      exitCode: code,
      spawnError: isSpawnError ? errorMessage(err) : undefined,
    };
  }
}

async function waitForPidExit(pid: number, timeoutMs: number): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      process.kill(pid, 0);
    } catch {
      return;
    }
    await new Promise<void>((resolve) => setTimeout(resolve, DETACHED_STOP_POLL_MS));
  }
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
