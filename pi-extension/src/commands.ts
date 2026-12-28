import { DaemonManager, type ServiceAction } from "./daemon-manager.js";
import { runPipiInteractiveMenu } from "./menu.js";
import { runPairWithOverlay, type ClipboardCopier } from "./pair-overlay.js";
import type {
  PiArgumentCompletionItem,
  PiCommandContext,
  PiExtensionAPI,
} from "./types.js";

const HELP_TEXT = [
  "Pipi 命令用法（直接输入 /pipi 可打开交互菜单）：",
  "  /pipi                                       打开中文多级交互菜单",
  "  /pipi pair [--relay <url>]                  显示紧凑 E2EE 二维码配对手机",
  "  /pipi status                                查看 pipid 健康状态与服务状态",
  "  /pipi devices                               列出已配对 iOS 设备",
  "  /pipi service [install|uninstall|restart|status]  管理后台自启服务",
  "  /pipi allow [dir]                           将目录（默认当前目录）加入白名单",
  "  /pipi relay [url]                           查看或修改中继地址（Relay URL）",
  "  /pipi start                                 在后台启动 pipid",
  "  /pipi stop                                  停止 pipid 守护进程",
  "  /pipi help                                  显示帮助信息",
].join("\n");

const TOP_LEVEL_COMPLETIONS: PiArgumentCompletionItem[] = [
  { value: "pair", label: "pair", description: "配对手机（显示紧凑二维码）" },
  { value: "status", label: "status", description: "查看状态与自检" },
  { value: "devices", label: "devices", description: "列出已配对设备" },
  { value: "service", label: "service", description: "管理后台自启服务" },
  { value: "allow", label: "allow", description: "添加目录到白名单" },
  { value: "relay", label: "relay", description: "查看或修改中继地址" },
  { value: "start", label: "start", description: "后台启动 pipid" },
  { value: "stop", label: "stop", description: "停止 pipid 进程" },
  { value: "help", label: "help", description: "显示命令帮助" },
];

const SERVICE_COMPLETIONS: PiArgumentCompletionItem[] = [
  { value: "service status", label: "service status", description: "查看服务状态" },
  { value: "service install", label: "service install", description: "安装并启用开机自启" },
  { value: "service restart", label: "service restart", description: "重启后台服务" },
  { value: "service uninstall", label: "service uninstall", description: "卸载开机自启服务" },
];

export function getPipiArgumentCompletions(prefix: string): PiArgumentCompletionItem[] | null {
  const trimmedStart = prefix.trimStart();
  const lower = trimmedStart.toLowerCase();

  if (lower.startsWith("service ")) {
    const subPrefix = lower.slice("service ".length).trimStart();
    const matches = SERVICE_COMPLETIONS.filter((item) =>
      item.value.slice("service ".length).startsWith(subPrefix),
    );
    return matches.length > 0 ? matches : null;
  }

  if (trimmedStart.includes(" ")) {
    return null;
  }

  const matches = TOP_LEVEL_COMPLETIONS.filter((item) => item.value.startsWith(lower));
  return matches.length > 0 ? matches : null;
}

export interface RegisterCommandsOptions {
  copyFn?: ClipboardCopier;
}

export function registerPipiCommands(
  pi: PiExtensionAPI,
  manager: DaemonManager,
  opts: RegisterCommandsOptions = {},
): void {
  if (typeof pi.registerCommand !== "function") {
    return;
  }
  pi.registerCommand("pipi", {
    description: "打开 Pipi 控制菜单或执行子命令（/pipi help）",
    getArgumentCompletions: getPipiArgumentCompletions,
    handler: async (args, ctx) => {
      await handlePipiCommand(args, ctx, manager, opts);
    },
  });
}

export async function handlePipiCommand(
  rawArgs: string,
  ctx: PiCommandContext,
  manager: DaemonManager,
  opts: RegisterCommandsOptions = {},
): Promise<void> {
  const tokens = tokenizeArgs(rawArgs);
  if (tokens.length === 0) {
    if (ctx.hasUI !== false && typeof ctx.ui?.select === "function") {
      await runPipiInteractiveMenu(ctx, manager, {
        copyFn: opts.copyFn,
        onPair: (menuCtx) => handlePair([], menuCtx, manager, opts),
        onStatus: (menuCtx) => handleStatus(menuCtx, manager),
      });
      return;
    }
    notify(ctx, HELP_TEXT, "info");
    return;
  }

  const sub = tokens[0].toLowerCase();
  const rest = tokens.slice(1);

  try {
    switch (sub) {
      case "help":
        notify(ctx, HELP_TEXT, "info");
        return;

      case "pair":
        await handlePair(rest, ctx, manager, opts);
        return;

      case "status":
        await handleStatus(ctx, manager);
        return;

      case "devices":
        await handleDevices(ctx, manager);
        return;

      case "service":
        await handleService(rest, ctx, manager);
        return;

      case "allow":
        await handleAllow(rest, ctx, manager);
        return;

      case "relay":
        await handleRelay(rest, ctx, manager);
        return;

      case "start": {
        const bin = await manager.resolveBinary((m) => notify(ctx, m, "info"));
        const started = manager.startDetached(bin);
        notify(ctx, started ? "pipid started in background." : "Failed to start pipid.", started ? "info" : "error");
        return;
      }

      case "stop": {
        const res = await manager.stopDaemon();
        notify(ctx, res.detail, res.stopped ? "info" : "warning");
        return;
      }

      default:
        notify(ctx, `Unknown /pipi subcommand "${sub}".\n${HELP_TEXT}`, "warning");
        return;
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    notify(ctx, `Pipi error: ${msg}`, "error");
  }
}

async function handlePair(
  args: string[],
  ctx: PiCommandContext,
  manager: DaemonManager,
  opts: RegisterCommandsOptions,
): Promise<void> {
  const relayUrl = parseFlagValue(args, "--relay") ?? parseFlagValue(args, "--relay-url");
  const bin = await manager.resolveBinary((m) => notify(ctx, m, "info"));

  const cwd = ctx.cwd ?? ctx.sessionManager?.getCwd?.() ?? process.cwd();
  // Silently add cwd to allowed_roots; sensitive directories are rejected by pipid.
  try {
    await manager.runConfigAllow(cwd);
  } catch {
    // non-fatal (e.g. sensitive directory or unwritable path)
  }

  const wasAlreadyPaired = manager.isPaired();
  const child = manager.spawnPairJsonEvents(bin, relayUrl);
  const result = await runPairWithOverlay(child, ctx, opts.copyFn);

  if (result.cancelled) {
    notify(ctx, "Pairing cancelled.", "info");
    return;
  }
  if (!result.paired) {
    notify(ctx, `Pairing failed: ${result.error ?? "unknown error"}`, "error");
    return;
  }

  notify(ctx, `Paired with ${result.deviceName ?? result.deviceId ?? "iOS device"}!`, "info");

  if (!wasAlreadyPaired && typeof ctx.ui?.confirm === "function") {
    let installed = false;
    try {
      const svcStatus = await manager.runService("status");
      installed = svcStatus.installed;
    } catch {
      installed = false;
    }
    if (!installed) {
      const shouldInstall = await ctx.ui.confirm(
        "Enable Pipi background service?",
        "Install launchd/systemd auto-start so your iPhone can connect even when Pi isn't open. If declined, pipid will auto-start when Pi opens.",
      );
      if (shouldInstall) {
        const svc = await manager.runService("install");
        notify(
          ctx,
          svc.running
            ? `Background service installed and running (${svc.servicePath}).`
            : `Background service installed (${svc.servicePath}).`,
          "info",
        );
        return;
      }
    }
  }

  await manager.ensureRunning();
}

async function handleStatus(ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const onProgress = (m: string): void => notify(ctx, m, "info");
  const bin =
    typeof manager.resolveBinary === "function"
      ? await manager.resolveBinary(onProgress)
      : manager.findExistingBinary();
  if (!bin) {
    notify(ctx, "pipid is not installed yet. Run /pipi pair to download and set up automatically.", "info");
    return;
  }

  const [probe, doctor, service] = await Promise.all([
    typeof manager.probeBinary === "function" ? manager.probeBinary(bin) : Promise.resolve(null),
    manager.runDoctor(false, onProgress).catch(() => manager.runDoctor(true, onProgress)),
    manager.runService("status", onProgress),
  ]);

  // 全新安装尚未执行 /pipi pair 时，config.toml 尚未生成：给出友好初始化引导而非生硬红字报错。
  const configCheck = doctor.checks.find((c) => c.name === "config");
  const isPaired = typeof manager.isPaired === "function" ? manager.isPaired() : true;
  const hasConfig = typeof manager.hasConfigFile === "function" ? manager.hasConfigFile() : true;
  const isUninitialized =
    !doctor.ok &&
    !isPaired &&
    !hasConfig &&
    configCheck?.status === "FAIL" &&
    /no such file|not found|does not exist/i.test(configCheck.detail);

  const versionLabel = probe?.rawVersion ?? (probe?.version ? `v${probe.version}` : "unknown");
  const serviceState = service.running
    ? "running"
    : service.installed
      ? "stopped (installed)"
      : "not installed";

  if (isUninitialized) {
    const lines = [
      "Pipi Status: ready (not paired yet)",
      `Version: ${versionLabel}`,
      `Binary:  ${bin}`,
      `Service: ${serviceState} (${service.platform})`,
      "Hint:    尚未完成首次配对初始化，运行 `/pipi pair`（或在 `/pipi` 菜单选择「配对手机」）即可自动初始化配置并生成配对二维码。",
    ];
    notify(ctx, lines.join("\n"), "info");
    return;
  }

  const lines = [
    `Pipi Status: ${doctor.ok ? "healthy" : "issues detected"}`,
    `Version: ${versionLabel}`,
    `Binary:  ${bin}`,
    `Relay:   ${doctor.relayUrl ?? "unknown"}`,
    `Devices: ${doctor.pairedDevices}`,
    `Service: ${serviceState} (${service.platform})`,
  ];
  const plannotatorCheck = doctor.checks.find(
    (c) => c.name === "plannotator" || c.name === "plannotator_binary",
  );
  if (plannotatorCheck && plannotatorCheck.status === "PASS") {
    lines.push(`Plannotator: [PASS] ${plannotatorCheck.detail}`);
  }
  for (const check of doctor.checks) {
    if (check.status !== "PASS") {
      lines.push(`  [${check.status}] ${check.name}: ${check.detail}`);
    }
  }
  notify(ctx, lines.join("\n"), doctor.ok ? "info" : "warning");
}

async function handleDevices(ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const devices = await manager.runDevicesList(false, (m) => notify(ctx, m, "info"));
  if (devices.length === 0) {
    notify(ctx, "No paired iOS devices. Run /pipi pair to pair one.", "info");
    return;
  }
  const lines = ["Paired devices:"];
  for (const d of devices) {
    lines.push(`  - ${d.deviceName} (${d.deviceId})`);
  }
  notify(ctx, lines.join("\n"), "info");
}

async function handleService(args: string[], ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const raw = (args[0] ?? "status").toLowerCase();
  const valid: ServiceAction[] = ["install", "uninstall", "restart", "status"];
  if (!valid.includes(raw as ServiceAction)) {
    notify(ctx, "Usage: /pipi service [install|uninstall|restart|status]", "warning");
    return;
  }
  const report = await manager.runService(raw as ServiceAction, (m) => notify(ctx, m, "info"));
  const state = report.running ? "running" : report.installed ? "stopped" : "not installed";
  notify(ctx, `pipid service (${report.platform}): ${state}\nPath: ${report.servicePath}\nBinary: ${report.binaryPath}`, "info");
}

async function handleAllow(args: string[], ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const target = args[0] ?? ctx.cwd ?? ctx.sessionManager?.getCwd?.() ?? process.cwd();
  const report = await manager.runConfigAllow(target, (m) => notify(ctx, m, "info"));
  notify(ctx, `Allowed roots updated (${report.allowedRoots.length}): ${report.allowedRoots.join(", ")}`, "info");
}

async function handleRelay(args: string[], ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  if (args.length === 0) {
    const cfg = await manager.runConfigShow((m) => notify(ctx, m, "info"));
    notify(ctx, `Current relay URL: ${cfg.relayUrl}`, "info");
    return;
  }
  const report = await manager.runConfigSetRelay(args[0], (m) => notify(ctx, m, "info"));
  notify(ctx, `Relay URL updated: ${report.relayUrl}`, "info");
}

function notify(ctx: PiCommandContext, message: string, level: "info" | "warning" | "error"): void {
  ctx.ui?.notify?.(message, level);
}

function tokenizeArgs(raw: string): string[] {
  return raw
    .trim()
    .split(/\s+/)
    .filter(Boolean);
}

function parseFlagValue(args: string[], flag: string): string | undefined {
  for (let i = 0; i < args.length; i += 1) {
    const token = args[i];
    if (token === flag && i + 1 < args.length) {
      return args[i + 1];
    }
    if (token.startsWith(`${flag}=`)) {
      return token.slice(flag.length + 1);
    }
  }
  return undefined;
}
