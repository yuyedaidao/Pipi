import { DaemonManager, type ServiceAction } from "./daemon-manager.js";
import { runPairWithOverlay, type ClipboardCopier } from "./pair-overlay.js";
import type { PiCommandContext, PiExtensionAPI } from "./types.js";

const HELP_TEXT = [
  "Pipi commands:",
  "  /pipi pair [--relay <url>]                  Show compact E2EE QR overlay for iOS pairing",
  "  /pipi status                                Show pipid health and service status",
  "  /pipi devices                               List paired iOS devices",
  "  /pipi service [install|uninstall|restart|status]  Manage background auto-start service",
  "  /pipi allow [dir]                           Add directory (default: cwd) to allowed_roots",
  "  /pipi start                                 Start pipid in background",
  "  /pipi stop                                  Stop pipid daemon",
  "  /pipi help                                  Show this help",
].join("\n");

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
    description: "Pair and manage the Pipi iOS remote bridge (/pipi help)",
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
  const sub = tokens[0]?.toLowerCase() ?? "help";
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
  const existing = manager.findExistingBinary();
  if (!existing) {
    notify(ctx, "pipid is not installed yet. Run /pipi pair to download and set up automatically.", "info");
    return;
  }
  const [doctor, service] = await Promise.all([
    manager.runDoctor(false).catch(() => manager.runDoctor(true)),
    manager.runService("status"),
  ]);
  const lines = [
    `Pipi Status: ${doctor.ok ? "healthy" : "issues detected"}`,
    `Binary:  ${existing}`,
    `Relay:   ${doctor.relayUrl ?? "unknown"}`,
    `Devices: ${doctor.pairedDevices}`,
    `Service: ${service.running ? "running" : service.installed ? "stopped (installed)" : "not installed"} (${service.platform})`,
  ];
  for (const check of doctor.checks) {
    if (check.status !== "PASS") {
      lines.push(`  [${check.status}] ${check.name}: ${check.detail}`);
    }
  }
  notify(ctx, lines.join("\n"), doctor.ok ? "info" : "warning");
}

async function handleDevices(ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const devices = await manager.runDevicesList(false);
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
  const report = await manager.runService(raw as ServiceAction);
  const state = report.running ? "running" : report.installed ? "stopped" : "not installed";
  notify(ctx, `pipid service (${report.platform}): ${state}\nPath: ${report.servicePath}`, "info");
}

async function handleAllow(args: string[], ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const target = args[0] ?? ctx.cwd ?? ctx.sessionManager?.getCwd?.() ?? process.cwd();
  const report = await manager.runConfigAllow(target);
  notify(ctx, `Allowed roots updated (${report.allowedRoots.length}): ${report.allowedRoots.join(", ")}`, "info");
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
