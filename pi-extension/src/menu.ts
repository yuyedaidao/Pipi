import { DEFAULT_RELAY_URL, type DaemonManager, type ServiceAction } from "./daemon-manager.js";
import type { ClipboardCopier } from "./pair-overlay.js";
import type { PiCommandContext } from "./types.js";

export interface InteractiveMenuOptions {
  copyFn?: ClipboardCopier;
  onPair: (ctx: PiCommandContext) => Promise<void>;
  onStatus: (ctx: PiCommandContext) => Promise<void>;
}

const MAIN_PAIR = "1. 配对手机（显示紧凑二维码）";
const MAIN_STATUS = "2. 查看状态与自检";
const MAIN_DEVICES = "3. 已配对设备（查看 / 吊销）";
const MAIN_ALLOW = "4. 白名单目录（allowed_roots）";
const MAIN_SERVICE = "5. 后台服务与进程";
const MAIN_RELAY = "6. 中继设置（Relay URL）";

const MAIN_OPTIONS = [
  MAIN_PAIR,
  MAIN_STATUS,
  MAIN_DEVICES,
  MAIN_ALLOW,
  MAIN_SERVICE,
  MAIN_RELAY,
];

const BACK_OPTION = "← 返回主菜单";

export async function runPipiInteractiveMenu(
  ctx: PiCommandContext,
  manager: DaemonManager,
  opts: InteractiveMenuOptions,
): Promise<void> {
  const select = ctx.ui?.select;
  if (!select) {
    return;
  }

  for (;;) {
    const choice = await select("Pipi 控制面板（Esc 退出）", MAIN_OPTIONS);
    if (!choice) {
      return;
    }

    try {
      switch (choice) {
        case MAIN_PAIR:
          await opts.onPair(ctx);
          return;

        case MAIN_STATUS:
          await opts.onStatus(ctx);
          break;

        case MAIN_DEVICES:
          await handleDevicesSubmenu(ctx, manager);
          break;

        case MAIN_ALLOW:
          await handleAllowSubmenu(ctx, manager);
          break;

        case MAIN_SERVICE:
          await handleServiceSubmenu(ctx, manager);
          break;

        case MAIN_RELAY:
          await handleRelaySubmenu(ctx, manager);
          break;

        default:
          return;
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      ctx.ui?.notify?.(`Pipi 操作失败：${msg}`, "error");
    }
  }
}

async function handleDevicesSubmenu(ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const select = ctx.ui?.select;
  if (!select) return;

  await ensureBinaryWithNotice(ctx, manager);
  const devices = await manager.runDevicesList(false);
  if (devices.length === 0) {
    ctx.ui?.notify?.("当前暂无已配对的 iOS 设备，请在主菜单选择「配对手机」。", "info");
    return;
  }

  const labelToId = new Map<string, string>();
  const options: string[] = [];
  for (const d of devices) {
    const label = `${d.deviceName} (${d.deviceId}) — 点击吊销`;
    labelToId.set(label, d.deviceId);
    options.push(label);
  }
  const revokeAllLabel = `吊销全部 ${devices.length} 台活跃设备`;
  if (devices.length > 1) {
    options.push(revokeAllLabel);
  }
  options.push(BACK_OPTION);

  const picked = await select("已配对设备（Esc 返回主菜单）", options);
  if (!picked || picked === BACK_OPTION) {
    return;
  }

  if (picked === revokeAllLabel) {
    const ok = await confirmAction(
      ctx,
      "确认吊销全部设备？",
      `将立即吊销全部 ${devices.length} 台活跃设备的访问权限并同步至中继。`,
    );
    if (!ok) {
      ctx.ui?.notify?.("已取消吊销。", "info");
      return;
    }
    const out = await manager.runDeviceRevoke({ all: true });
    ctx.ui?.notify?.(out || "已吊销全部活跃设备。", "info");
    return;
  }

  const deviceId = labelToId.get(picked);
  if (!deviceId) return;
  const ok = await confirmAction(
    ctx,
    "确认吊销该设备？",
    `吊销后 ${deviceId} 将立即断开连接，如需恢复须重新扫码配对。`,
  );
  if (!ok) {
    ctx.ui?.notify?.("已取消吊销。", "info");
    return;
  }
  const out = await manager.runDeviceRevoke(deviceId);
  ctx.ui?.notify?.(out || `已吊销设备 ${deviceId}。`, "info");
}

async function handleAllowSubmenu(ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const select = ctx.ui?.select;
  if (!select) return;

  const cwd = ctx.cwd ?? ctx.sessionManager?.getCwd?.() ?? process.cwd();
  const addCwd = `添加当前目录 (${cwd})`;
  const addCustom = "输入自定义目录路径";
  const viewList = "查看当前白名单目录";

  const picked = await select("白名单目录（Esc 返回主菜单）", [
    addCwd,
    addCustom,
    viewList,
    BACK_OPTION,
  ]);
  if (!picked || picked === BACK_OPTION) {
    return;
  }

  await ensureBinaryWithNotice(ctx, manager);

  if (picked === addCwd) {
    const report = await manager.runConfigAllow(cwd);
    ctx.ui?.notify?.(`已添加当前目录，当前共 ${report.allowedRoots.length} 个白名单目录：\n${report.allowedRoots.join("\n")}`, "info");
    return;
  }

  if (picked === addCustom) {
    if (typeof ctx.ui?.input !== "function") {
      ctx.ui?.notify?.("当前终端不支持输入框，请使用 `/pipi allow <dir>`。", "warning");
      return;
    }
    const dir = await ctx.ui.input("输入要加入白名单的目录路径", cwd);
    const trimmed = dir?.trim();
    if (!trimmed) {
      return;
    }
    const report = await manager.runConfigAllow(trimmed);
    ctx.ui?.notify?.(`已更新白名单目录（共 ${report.allowedRoots.length} 个）：\n${report.allowedRoots.join("\n")}`, "info");
    return;
  }

  if (picked === viewList) {
    const cfg = await manager.runConfigShow();
    ctx.ui?.notify?.(`当前白名单目录（${cfg.allowedRoots.length}）：\n${cfg.allowedRoots.join("\n")}`, "info");
  }
}

async function handleServiceSubmenu(ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const select = ctx.ui?.select;
  if (!select) return;

  const optInstall = "安装并启用开机自启（launchd / systemd）";
  const optRestart = "重启后台服务";
  const optUninstall = "卸载开机自启服务";
  const optStatus = "查看服务状态";
  const optStart = "启动临时后台进程（pipid start）";
  const optStop = "停止当前守护进程";

  const picked = await select("后台服务与进程（Esc 返回主菜单）", [
    optInstall,
    optRestart,
    optUninstall,
    optStatus,
    optStart,
    optStop,
    BACK_OPTION,
  ]);
  if (!picked || picked === BACK_OPTION) {
    return;
  }

  if (picked === optStop) {
    const res = await manager.stopDaemon();
    ctx.ui?.notify?.(res.detail, res.stopped ? "info" : "warning");
    return;
  }

  const bin = await ensureBinaryWithNotice(ctx, manager);

  if (picked === optStart) {
    const started = manager.startDetached(bin);
    ctx.ui?.notify?.(started ? "pipid 已在后台启动。" : "启动 pipid 失败。", started ? "info" : "error");
    return;
  }

  const actionMap: Record<string, ServiceAction> = {
    [optInstall]: "install",
    [optRestart]: "restart",
    [optUninstall]: "uninstall",
    [optStatus]: "status",
  };
  const action = actionMap[picked];
  if (!action) return;

  const report = await manager.runService(action, (m) => ctx.ui?.notify?.(m, "info"));
  const state = report.running ? "运行中" : report.installed ? "已安装（未运行）" : "未安装";
  ctx.ui?.notify?.(
    `pipid 服务 (${report.platform})：${state}\n服务文件：${report.servicePath}\n可执行文件：${report.binaryPath}`,
    "info",
  );
}

async function handleRelaySubmenu(ctx: PiCommandContext, manager: DaemonManager): Promise<void> {
  const select = ctx.ui?.select;
  if (!select) return;

  const optView = "查看当前中继地址";
  const optSet = "修改中继地址（set-relay）";
  const optReset = `恢复默认中继 (${DEFAULT_RELAY_URL})`;

  const picked = await select("中继设置（Esc 返回主菜单）", [
    optView,
    optSet,
    optReset,
    BACK_OPTION,
  ]);
  if (!picked || picked === BACK_OPTION) {
    return;
  }

  await ensureBinaryWithNotice(ctx, manager);

  if (picked === optView) {
    const cfg = await manager.runConfigShow();
    ctx.ui?.notify?.(`当前中继地址：${cfg.relayUrl}\n配置文件：${cfg.configPath}`, "info");
    return;
  }

  if (picked === optSet) {
    if (typeof ctx.ui?.input !== "function") {
      ctx.ui?.notify?.("当前终端不支持输入框，请使用 `/pipi relay <url>`。", "warning");
      return;
    }
    let currentRelay = DEFAULT_RELAY_URL;
    try {
      currentRelay = (await manager.runConfigShow()).relayUrl;
    } catch {
      // ignore and use default placeholder
    }
    const nextUrl = await ctx.ui.input("输入新的 Relay URL（http:// 或 https://）", currentRelay);
    const trimmed = nextUrl?.trim();
    if (!trimmed) {
      return;
    }
    const report = await manager.runConfigSetRelay(trimmed);
    ctx.ui?.notify?.(`中继地址已更新为：${report.relayUrl}`, "info");
    return;
  }

  if (picked === optReset) {
    const report = await manager.runConfigSetRelay(DEFAULT_RELAY_URL);
    ctx.ui?.notify?.(`已恢复默认中继地址：${report.relayUrl}`, "info");
  }
}

async function ensureBinaryWithNotice(ctx: PiCommandContext, manager: DaemonManager): Promise<string> {
  return manager.resolveBinary((msg) => ctx.ui?.notify?.(msg, "info"));
}

async function confirmAction(ctx: PiCommandContext, title: string, message: string): Promise<boolean> {
  if (typeof ctx.ui?.confirm !== "function") {
    return true;
  }
  return ctx.ui.confirm(title, message);
}
