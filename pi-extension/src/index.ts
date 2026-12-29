import path from "node:path";
import {
  PipiBridgeClient,
  computeClientSessionKey,
  type PipiBridgeClientOptions,
} from "./bridge-client.js";
import { registerPipiCommands } from "./commands.js";
import { DaemonManager } from "./daemon-manager.js";
import {
  LightweightPlannotatorBridgeClient,
  PlannotatorEventBridge,
} from "./plannotator-bridge.js";
import { PiUIBridge } from "./ui-bridge.js";
import type {
  BridgeCommandFrame,
  PiExtensionAPI,
  PiExtensionContext,
} from "./types.js";

export {
  BRIDGE_SECRET_HEADER,
  DEFAULT_BRIDGE_LISTEN,
  DEFAULT_BRIDGE_PATH,
  PipiBridgeClient,
  computeClientSessionKey,
  resolveBridgeConfig,
} from "./bridge-client.js";
export { getPipiArgumentCompletions, handlePipiCommand, registerPipiCommands } from "./commands.js";
export {
  DEFAULT_RELAY_URL,
  DaemonManager,
  PIPI_PACKAGE_VERSION,
  REQUIRED_PIPID_SUBCOMMANDS,
  hasRequiredSubcommands,
  loadPackageVersion,
  parsePipidVersion,
  parseSha256Sums,
} from "./daemon-manager.js";
export { runPipiInteractiveMenu } from "./menu.js";
export { runPairWithOverlay } from "./pair-overlay.js";
export {
  LightweightPlannotatorBridgeClient,
  PLANNOTATOR_SESSION_CLOSED_CHANNEL,
  PLANNOTATOR_SESSION_OPENED_CHANNEL,
  PlannotatorEventBridge,
} from "./plannotator-bridge.js";
export { PiUIBridge, projectCustomComponent, stripAnsi } from "./ui-bridge.js";
export { LoopbackWebSocket } from "./ws-client.js";
export type * from "./types.js";

export interface PipiExtensionFactoryOptions {
  url?: string;
  secretPath?: string;
  configPath?: string;
  initialBackoffMs?: number;
  maxBackoffMs?: number;
  daemonManager?: DaemonManager;
}

/**
 * Default Pi CLI extension entry point for Pipi terminal takeover (M2-02).
 *
 * When `pipid` is not running, this extension degrades silently with zero console output
 * and zero latency impact on terminal Pi. Once `pipid` starts (or restarts), the client
 * connects within <= 5s and idempotently reuses the same `sessionId`.
 */
export default function pipiBridgeExtension(
  pi: PiExtensionAPI,
  factoryOpts?: PipiExtensionFactoryOptions,
): void {
  // When spawned by pipid's own PiRPCProvider (`pi --mode rpc`), skip terminal session
  // registration, UI interception, and /pipi commands, but still forward @plannotator/pi-extension
  // review events via an on-demand lightweight loopback socket bound to PIPI_RPC_SESSION_ID.
  if (process.env.PIPI_BRIDGE_DISABLED === "1") {
    const rpcSessionId = process.env.PIPI_RPC_SESSION_ID?.trim();
    if (!rpcSessionId || !pi.events) {
      return;
    }
    const lightClient = new LightweightPlannotatorBridgeClient({
      url: factoryOpts?.url,
      secretPath: factoryOpts?.secretPath,
      configPath: factoryOpts?.configPath,
      initialBackoffMs: factoryOpts?.initialBackoffMs,
      maxBackoffMs: factoryOpts?.maxBackoffMs,
    });
    const plannotatorBridge = new PlannotatorEventBridge({
      getCwd: () => process.cwd(),
      getSessionId: () => rpcSessionId,
      getTransport: () => lightClient,
    });
    plannotatorBridge.attach(pi.events);
    pi.on("session_shutdown", () => {
      plannotatorBridge.dispose();
      lightClient.dispose();
    });
    return;
  }

  const daemonManager = factoryOpts?.daemonManager ?? new DaemonManager({ configPath: factoryOpts?.configPath });
  registerPipiCommands(pi, daemonManager);

  let client: PipiBridgeClient | null = null;
  let uiBridge: PiUIBridge | null = null;
  let currentCtx: PiExtensionContext | null = null;
  let turnCounter = 0;
  let currentTurnId: string | undefined;

  const plannotatorBridge = new PlannotatorEventBridge({
    getCwd: () => currentCtx?.cwd ?? currentCtx?.sessionManager?.getCwd?.() ?? process.cwd(),
    getSessionId: () => client?.getSessionId() ?? undefined,
    getTransport: () => client,
  });
  plannotatorBridge.attach(pi.events);

  const ensureClient = (ctx: PiExtensionContext): PipiBridgeClient => {
    currentCtx = ctx;
    if (client) {
      uiBridge?.install(ctx.ui);
      return client;
    }

    const cwd = ctx.cwd ?? ctx.sessionManager?.getCwd?.() ?? process.cwd();
    const sessionFile = ctx.sessionManager?.getSessionFile?.();
    const sessionIdSeed = ctx.sessionManager?.getSessionId?.() ?? `${process.pid}:${cwd}`;
    const clientSessionKey = computeClientSessionKey(sessionFile, sessionIdSeed);
    const modelStr = ctx.model?.id
      ? (ctx.model.provider ? `${ctx.model.provider}/${ctx.model.id}` : ctx.model.id)
      : undefined;

    const opts: PipiBridgeClientOptions = {
      url: factoryOpts?.url,
      secretPath: factoryOpts?.secretPath,
      configPath: factoryOpts?.configPath,
      initialBackoffMs: factoryOpts?.initialBackoffMs,
      maxBackoffMs: factoryOpts?.maxBackoffMs,
      session: {
        clientSessionKey,
        pid: process.pid,
        cwd,
        title: path.basename(cwd),
        model: modelStr,
        thinkingLevel: ctx.thinkingLevel,
        state: ctx.isIdle?.() === false ? "running" : "idle",
        sessionFile: sessionFile?.trim() || undefined,
      },
      onRegistered: () => {
        plannotatorBridge.resyncActiveReviews();
      },
      onCommand: (cmd) => handleRemoteCommand(pi, currentCtx, uiBridge, cmd),
    };

    client = new PipiBridgeClient(opts);
    uiBridge = new PiUIBridge(client);
    uiBridge.install(ctx.ui);
    client.start();
    return client;
  };

  pi.on("session_start", (_event, ctx) => {
    if (daemonManager.isPaired()) {
      void daemonManager.ensureRunning().catch(() => {
        // Degrade silently when offline or unavailable.
      });
    }
    ensureClient(ctx);
  });

  pi.on("agent_start", (_event, ctx) => {
    const c = ensureClient(ctx);
    turnCounter += 1;
    currentTurnId = `turn_${turnCounter}`;
    c.sendEvent("turn_start", {}, currentTurnId);
  });

  pi.on("message_update", (event, ctx) => {
    const c = ensureClient(ctx);
    const delta = extractDelta(event);
    if (!delta) return;
    c.sendEvent(delta.kind, { delta: delta.text }, currentTurnId);
  });

  pi.on("tool_execution_start", (event, ctx) => {
    const c = ensureClient(ctx);
    const toolCallId = asString(event.toolCallId) ?? `tool_${Date.now()}`;
    const name = asString(event.toolName) ?? asString(event.name) ?? "tool";
    c.sendEvent(
      "tool_start",
      {
        toolCallId,
        name,
        summary: summarizeArgs(event.args ?? event.input),
      },
      currentTurnId,
    );
  });

  pi.on("tool_execution_update", (event, ctx) => {
    const c = ensureClient(ctx);
    const toolCallId = asString(event.toolCallId);
    const chunk = stringifyOutput(event.partialResult) ?? asString(event.chunk) ?? asString(event.output) ?? asString(event.delta);
    if (!toolCallId || !chunk) return;
    c.sendEvent("tool_output", { toolCallId, chunk: chunk.slice(0, MAX_CHUNK_CHARS) }, currentTurnId);
  });

  pi.on("tool_execution_end", (event, ctx) => {
    const c = ensureClient(ctx);
    const toolCallId = asString(event.toolCallId) ?? "";
    c.sendEvent(
      "tool_end",
      {
        toolCallId,
        ok: event.isError !== true,
        durationMs: typeof event.durationMs === "number" ? event.durationMs : 0,
        preview: (stringifyOutput(event.result) ?? asString(event.preview) ?? "").slice(0, MAX_PREVIEW_CHARS),
      },
      currentTurnId,
    );
  });

  pi.on("agent_end", (event, ctx) => {
    const c = ensureClient(ctx);
    const stopReason = asString(event.stopReason) ?? (event.error ? "error" : "end_turn");
    c.sendEvent("turn_end", { stopReason }, currentTurnId);
  });

  pi.on("session_shutdown", () => {
    plannotatorBridge.dispose();
    uiBridge?.dispose();
    uiBridge = null;
    client?.stop("session_shutdown");
    client = null;
    currentCtx = null;
  });
}

async function handleRemoteCommand(
  pi: PiExtensionAPI,
  ctx: PiExtensionContext | null,
  uiBridge: PiUIBridge | null,
  cmd: BridgeCommandFrame,
): Promise<void> {
  switch (cmd.action) {
    case "prompt":
      if (cmd.text && pi.sendUserMessage) {
        await pi.sendUserMessage(cmd.text);
      }
      break;
    case "steer":
      if (cmd.text && pi.sendUserMessage) {
        await pi.sendUserMessage(cmd.text, { deliverAs: "steer" });
      }
      break;
    case "follow_up":
      if (cmd.text && pi.sendUserMessage) {
        await pi.sendUserMessage(cmd.text, { deliverAs: "followUp" });
      }
      break;
    case "abort":
      if (ctx?.abort) {
        await ctx.abort();
      }
      break;
    case "ui_response":
      uiBridge?.handleRemoteResponse(cmd.uiResponse);
      break;
    default:
      break;
  }
}

function extractDelta(event: Record<string, unknown>): { kind: "text_delta" | "thinking_delta"; text: string } | null {
  const inner = (event.assistantMessageEvent ?? event) as Record<string, unknown>;
  const type = asString(inner.type);
  const delta = asString(inner.delta);
  if (!delta) return null;
  if (type === "text_delta") {
    return { kind: "text_delta", text: delta };
  }
  if (type === "thinking_delta") {
    return { kind: "thinking_delta", text: delta };
  }
  return null;
}

const MAX_SUMMARY_CHARS = 120;
const MAX_CHUNK_CHARS = 8_000;
const MAX_PREVIEW_CHARS = 500;

function summarizeArgs(args: unknown): string {
  if (!args) return "";
  if (typeof args === "string") return args.slice(0, MAX_SUMMARY_CHARS);
  if (typeof args === "object" && typeof (args as Record<string, unknown>).command === "string") {
    return ((args as Record<string, unknown>).command as string).slice(0, MAX_SUMMARY_CHARS);
  }
  try {
    return JSON.stringify(args).slice(0, MAX_SUMMARY_CHARS);
  } catch {
    return "";
  }
}

function stringifyOutput(v: unknown): string | undefined {
  if (typeof v === "string") return v.length > 0 ? v : undefined;
  if (v == null) return undefined;
  try {
    const s = JSON.stringify(v);
    return s && s !== "{}" ? s : undefined;
  } catch {
    return undefined;
  }
}

function asString(v: unknown): string | undefined {
  return typeof v === "string" && v.length > 0 ? v : undefined;
}
