import {
  PipiBridgeClient,
  computeClientSessionKey,
  type PipiBridgeClientOptions,
} from "./bridge-client.js";
import { registerPipiCommands } from "./commands.js";
import { DaemonManager } from "./daemon-manager.js";
import {
  buildBackfillEventsFromSession,
  deriveTitleFromPrompt,
  extractBashExecution,
  extractMessageText,
  extractSessionTitle,
} from "./history-sync.js";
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
  buildBackfillEventsFromSession,
  deriveTitleFromPrompt,
  extractBashExecution,
  extractMessageText,
  extractSessionTitle,
} from "./history-sync.js";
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
  let agentRunning = false;
  let bashCommandCounter = 0;
  let hasBackfilledHistory = false;
  let syncedTitle: string | undefined;
  let pendingInteractiveInput: { text: string; delivery: "prompt" | "steer"; ts: number } | null = null;
  let handledBeforeAgentStartUser: { text: string; ts: number } | null = null;
  let lastMessageStartUser: { text: string; ts: number } | null = null;
  const pendingRemoteMessages: Array<{ text: string; expiresAt: number }> = [];
  const seenMessages = new WeakSet<object>();

  const consumePendingRemoteMatch = (trimmedText: string): boolean => {
    const now = Date.now();
    for (let i = pendingRemoteMessages.length - 1; i >= 0; i--) {
      if (pendingRemoteMessages[i].expiresAt < now) {
        pendingRemoteMessages.splice(i, 1);
      }
    }
    const idx = pendingRemoteMessages.findIndex((entry) => entry.text === trimmedText);
    if (idx === -1) {
      return false;
    }
    pendingRemoteMessages.splice(idx, 1);
    return true;
  };

  const syncSessionTitleIfNeeded = (
    c: PipiBridgeClient,
    ctx: PiExtensionContext | null,
    fallbackPromptText?: string,
  ): void => {
    const explicitName = ctx?.sessionManager?.getSessionName?.()?.trim();
    if (explicitName) {
      if (explicitName !== syncedTitle) {
        syncedTitle = explicitName;
        c.updateSessionMetadata({ title: explicitName });
      }
      return;
    }
    if (!syncedTitle && fallbackPromptText) {
      const derived = deriveTitleFromPrompt(fallbackPromptText);
      if (derived) {
        syncedTitle = derived;
        c.updateSessionMetadata({ title: derived });
      }
    }
  };

  const emitTerminalUserMessageIfNeeded = (
    c: PipiBridgeClient,
    rawText: string,
    delivery: "prompt" | "steer",
  ): void => {
    const trimmed = rawText.trim();
    if (!trimmed) return;
    syncSessionTitleIfNeeded(c, currentCtx, rawText);
    if (consumePendingRemoteMatch(trimmed)) {
      return;
    }
    c.sendEvent("user_message", { text: rawText, delivery }, undefined);
  };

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
    const modelId = ctx.model?.id?.trim() || undefined;
    const modelProvider = ctx.model?.provider?.trim() || undefined;
    const thinkingLevel = pi.getThinkingLevel?.()?.trim() || ctx.thinkingLevel?.trim() || undefined;

    const initialEntries =
      ctx.sessionManager?.getBranch?.() ?? ctx.sessionManager?.getEntries?.();
    const initialTitle = extractSessionTitle({
      sessionName: ctx.sessionManager?.getSessionName?.(),
      sessionFile,
      entries: initialEntries,
    });
    syncedTitle = initialTitle;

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
        title: initialTitle,
        model: modelId,
        modelProvider,
        thinkingLevel,
        state: ctx.isIdle?.() === false ? "running" : "idle",
        sessionFile: sessionFile?.trim() || undefined,
      },
      onRegistered: (frame) => {
        if (!hasBackfilledHistory && frame.latestSeq === 0 && client) {
          hasBackfilledHistory = true;
          const sf = currentCtx?.sessionManager?.getSessionFile?.();
          const entries =
            currentCtx?.sessionManager?.getBranch?.() ??
            currentCtx?.sessionManager?.getEntries?.();
          const backfill = buildBackfillEventsFromSession({ sessionFile: sf, entries });
          for (const ev of backfill) {
            client.sendEvent(ev.kind, ev.data, ev.turnId, { ts: ev.ts, preserveState: true });
          }
        }
        plannotatorBridge.resyncActiveReviews();
      },
      onCommand: (cmd) => handleRemoteCommand(pi, currentCtx, client, uiBridge, cmd, pendingRemoteMessages),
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

  pi.on("input", (event) => {
    if (event.source === "extension") {
      return;
    }
    const text = asString(event.text);
    if (!text || text.trim().startsWith("/pipi")) {
      return;
    }
    pendingInteractiveInput = {
      text,
      delivery: agentRunning ? "steer" : "prompt",
      ts: Date.now(),
    };
  });

  pi.on("before_agent_start", (event, ctx) => {
    const c = ensureClient(ctx);
    const recentInput =
      pendingInteractiveInput && Date.now() - pendingInteractiveInput.ts < 5_000
        ? pendingInteractiveInput.text
        : undefined;
    pendingInteractiveInput = null;
    const promptText = asString(event.prompt) ?? recentInput;
    if (promptText) {
      const trimmed = promptText.trim();
      if (trimmed) {
        handledBeforeAgentStartUser = { text: trimmed, ts: Date.now() };
      }
      emitTerminalUserMessageIfNeeded(c, promptText, "prompt");
    }
  });

  pi.on("agent_start", (_event, ctx) => {
    const c = ensureClient(ctx);
    agentRunning = true;
    turnCounter += 1;
    currentTurnId = `turn_${turnCounter}`;
    c.sendEvent("turn_start", {}, currentTurnId);
  });

  pi.on("message_start", (event, ctx) => {
    const msg = event.message as Record<string, unknown> | undefined;
    if (!msg || typeof msg !== "object" || msg.role !== "user") {
      return;
    }
    if (seenMessages.has(msg)) return;
    seenMessages.add(msg);
    const text = extractMessageText(msg.content);
    const trimmed = text.trim();
    if (!trimmed) return;
    pendingInteractiveInput = null;
    const now = Date.now();
    lastMessageStartUser = { text: trimmed, ts: now };
    if (
      handledBeforeAgentStartUser &&
      handledBeforeAgentStartUser.text === trimmed &&
      now - handledBeforeAgentStartUser.ts < 15_000
    ) {
      handledBeforeAgentStartUser = null;
      return;
    }
    emitTerminalUserMessageIfNeeded(ensureClient(ctx), text, agentRunning ? "steer" : "prompt");
  });

  pi.on("message_end", (event, ctx) => {
    const msg = event.message as Record<string, unknown> | undefined;
    if (!msg || typeof msg !== "object") {
      return;
    }
    if (msg.role === "user") {
      if (seenMessages.has(msg)) return;
      seenMessages.add(msg);
      const text = extractMessageText(msg.content);
      const trimmed = text.trim();
      if (!trimmed) return;
      pendingInteractiveInput = null;
      const now = Date.now();
      if (
        lastMessageStartUser &&
        lastMessageStartUser.text === trimmed &&
        now - lastMessageStartUser.ts < 15_000
      ) {
        lastMessageStartUser = null;
        return;
      }
      if (
        handledBeforeAgentStartUser &&
        handledBeforeAgentStartUser.text === trimmed &&
        now - handledBeforeAgentStartUser.ts < 15_000
      ) {
        handledBeforeAgentStartUser = null;
        return;
      }
      emitTerminalUserMessageIfNeeded(ensureClient(ctx), text, agentRunning ? "steer" : "prompt");
      return;
    }
    const bash = extractBashExecution(msg);
    if (!bash || seenMessages.has(msg)) {
      return;
    }
    seenMessages.add(msg);
    const c = ensureClient(ctx);
    bashCommandCounter += 1;
    const toolCallId = `term_bash_${bashCommandCounter}`;
    c.sendEvent("user_message", { text: `\`!${bash.command}\``, delivery: "prompt" }, undefined, {
      preserveState: true,
    });
    c.sendEvent(
      "tool_start",
      {
        toolCallId,
        name: "bash",
        summary: bash.command.slice(0, MAX_SUMMARY_CHARS),
      },
      undefined,
      { preserveState: true },
    );
    c.sendEvent(
      "tool_end",
      {
        toolCallId,
        ok: bash.ok,
        durationMs: 0,
        preview: bash.output.slice(0, MAX_PREVIEW_CHARS),
      },
      undefined,
      { preserveState: true },
    );
    if (!agentRunning) {
      c.sendEvent("turn_end", { stopReason: "end_turn" }, undefined, { preserveState: true });
    }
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
    agentRunning = false;
    handledBeforeAgentStartUser = null;
    lastMessageStartUser = null;
    syncSessionTitleIfNeeded(c, ctx);
    const stopReason = asString(event.stopReason) ?? (event.error ? "error" : "end_turn");
    c.sendEvent("turn_end", { stopReason }, currentTurnId);
  });

  pi.on("model_select", (event, ctx) => {
    const c = ensureClient(ctx);
    const nextModel = (event.model ?? ctx.model) as { provider?: string; id?: string } | null | undefined;
    const modelId = asString(nextModel?.id);
    const modelProvider = asString(nextModel?.provider);
    const thinkingLevel = asString(pi.getThinkingLevel?.() ?? ctx.thinkingLevel);
    if (modelId || modelProvider || thinkingLevel) {
      c.updateSessionMetadata({
        ...(modelId ? { model: modelId } : {}),
        ...(modelProvider ? { modelProvider } : {}),
        ...(thinkingLevel ? { thinkingLevel } : {}),
      });
    }
  });

  pi.on("thinking_level_select", (event, ctx) => {
    const c = ensureClient(ctx);
    const level = asString(event.thinkingLevel ?? event.level) ?? asString(pi.getThinkingLevel?.() ?? ctx.thinkingLevel);
    if (level) {
      c.updateSessionMetadata({ thinkingLevel: level });
    }
  });

  pi.on("session_shutdown", () => {
    handledBeforeAgentStartUser = null;
    lastMessageStartUser = null;
    syncedTitle = undefined;
    plannotatorBridge.dispose();
    uiBridge?.dispose();
    uiBridge = null;
    client?.stop("session_shutdown");
    client = null;
    currentCtx = null;
  });
}

const CANONICAL_THINKING_LEVELS = [
  "off",
  "minimal",
  "low",
  "medium",
  "high",
  "xhigh",
  "max",
] as const;

function computeThinkingLevels(model: { reasoning?: boolean; thinkingLevelMap?: Record<string, unknown> } | null | undefined): string[] {
  const levelMap = model?.thinkingLevelMap;
  if (levelMap && typeof levelMap === "object") {
    const seen = new Set<string>();
    for (const [k, v] of Object.entries(levelMap)) {
      if (v != null && k.trim().length > 0) {
        seen.add(k.trim().toLowerCase());
      }
    }
    if (seen.size > 0) {
      const ordered: string[] = [];
      for (const lvl of CANONICAL_THINKING_LEVELS) {
        if (seen.has(lvl)) {
          ordered.push(lvl);
          seen.delete(lvl);
        }
      }
      for (const extra of seen) {
        ordered.push(extra);
      }
      return ordered;
    }
  }
  return model?.reasoning ? ["off", "minimal", "low", "medium", "high"] : ["off"];
}

function buildCommandsCatalog(pi: PiExtensionAPI): Array<{ name: string; description: string; source: string }> {
  const out: Array<{ name: string; description: string; source: string }> = [
    { name: "compact", description: "压缩当前会话上下文", source: "builtin" },
  ];
  const seen = new Set<string>(["compact"]);
  const list = pi.getCommands?.() ?? [];
  for (const item of list) {
    const name = (item.name ?? "").trim().replace(/^\/+/, "");
    if (!name || name.toLowerCase() === "pipi" || seen.has(name)) {
      continue;
    }
    seen.add(name);
    const rawSource = (item.source ?? "extension").trim().toLowerCase();
    const source = rawSource === "builtin" || rawSource === "extension" || rawSource === "prompt" || rawSource === "skill"
      ? rawSource
      : "extension";
    out.push({
      name,
      description: (item.description ?? "").trim(),
      source,
    });
  }
  return out;
}

function replyCommandResult(
  client: PipiBridgeClient | null,
  requestId: string | undefined,
  ok: boolean,
  data?: Record<string, unknown>,
  error?: string,
): void {
  if (!client || !requestId) return;
  client.sendCommandResult({
    type: "bridge.command_result",
    requestId,
    ok,
    ...(error ? { error } : {}),
    ...(data ? { data } : {}),
  });
}

async function handleRemoteCommand(
  pi: PiExtensionAPI,
  ctx: PiExtensionContext | null,
  client: PipiBridgeClient | null,
  uiBridge: PiUIBridge | null,
  cmd: BridgeCommandFrame,
  pendingRemoteMessages: Array<{ text: string; expiresAt: number }>,
): Promise<void> {
  const sendTracked = async (
    text: string,
    options?: { deliverAs?: "steer" | "followUp"; expandPromptTemplates?: boolean },
  ): Promise<void> => {
    if (!pi.sendUserMessage) return;
    const now = Date.now();
    for (let i = pendingRemoteMessages.length - 1; i >= 0; i--) {
      if (pendingRemoteMessages[i].expiresAt < now) {
        pendingRemoteMessages.splice(i, 1);
      }
    }
    const entry = { text: text.trim(), expiresAt: now + 10_000 };
    pendingRemoteMessages.push(entry);
    try {
      await pi.sendUserMessage(text, { ...options, expandPromptTemplates: true });
    } catch (err) {
      const idx = pendingRemoteMessages.indexOf(entry);
      if (idx !== -1) {
        pendingRemoteMessages.splice(idx, 1);
      }
      throw err;
    }
  };

  switch (cmd.action) {
    case "prompt":
      if (cmd.text) {
        await sendTracked(cmd.text);
      }
      break;
    case "steer":
      if (cmd.text) {
        await sendTracked(cmd.text, { deliverAs: "steer" });
      }
      break;
    case "follow_up":
      if (cmd.text) {
        await sendTracked(cmd.text, { deliverAs: "followUp" });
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
    case "get_capabilities": {
      const rawModels = ctx?.modelRegistry?.getAvailable?.() ?? [];
      const models = rawModels
        .filter((m) => typeof m.id === "string" && m.id.trim().length > 0)
        .map((m) => ({
          provider: (m.provider ?? "").trim(),
          id: (m.id ?? "").trim(),
          name: (m.name ?? m.id ?? "").trim(),
          reasoning: Boolean(m.reasoning),
          contextWindow: typeof m.contextWindow === "number" && m.contextWindow > 0 ? m.contextWindow : 0,
          availableThinkingLevels: computeThinkingLevels(m),
        }));
      const active = ctx?.model ?? null;
      const currentThinking = (pi.getThinkingLevel?.() ?? ctx?.thinkingLevel ?? "off").trim() || "off";
      replyCommandResult(client, cmd.requestId, true, {
        currentProvider: (active?.provider ?? "").trim(),
        currentModelId: (active?.id ?? "").trim(),
        currentModelName: (active?.name ?? active?.id ?? "").trim(),
        thinkingLevel: currentThinking,
        availableThinkingLevels: computeThinkingLevels(active),
        models,
        commands: buildCommandsCatalog(pi),
      });
      break;
    }
    case "set_model": {
      const provider = cmd.provider?.trim() ?? "";
      const modelId = cmd.modelId?.trim() ?? "";
      if (!provider || !modelId) {
        replyCommandResult(client, cmd.requestId, false, undefined, "provider and modelId are required");
        break;
      }
      const target =
        ctx?.modelRegistry?.find?.(provider, modelId) ??
        ctx?.modelRegistry?.getAvailable?.().find((m) => m.provider === provider && m.id === modelId);
      if (!target || !pi.setModel) {
        replyCommandResult(client, cmd.requestId, false, undefined, `model ${provider}/${modelId} not available`);
        break;
      }
      try {
        const changed = await pi.setModel(target);
        if (changed === false) {
          replyCommandResult(client, cmd.requestId, false, undefined, `pi rejected model ${provider}/${modelId}`);
          break;
        }
        const resolved = ctx?.model?.id === modelId ? ctx.model : target;
        const nextThinking = (pi.getThinkingLevel?.() ?? ctx?.thinkingLevel ?? "off").trim() || "off";
        client?.updateSessionMetadata({
          model: resolved.id ?? modelId,
          modelProvider: resolved.provider ?? provider,
          thinkingLevel: nextThinking,
        });
        replyCommandResult(client, cmd.requestId, true, {
          currentProvider: (resolved.provider ?? provider).trim(),
          currentModelId: (resolved.id ?? modelId).trim(),
          currentModelName: (resolved.name ?? resolved.id ?? modelId).trim(),
          thinkingLevel: nextThinking,
          availableThinkingLevels: computeThinkingLevels(resolved),
        });
      } catch (err) {
        replyCommandResult(client, cmd.requestId, false, undefined, err instanceof Error ? err.message : String(err));
      }
      break;
    }
    case "set_thinking_level": {
      const level = cmd.level?.trim().toLowerCase() ?? "";
      if (!level || !pi.setThinkingLevel) {
        replyCommandResult(client, cmd.requestId, false, undefined, "thinking level control unavailable");
        break;
      }
      try {
        pi.setThinkingLevel(level);
        const actual = (pi.getThinkingLevel?.() ?? level).trim() || level;
        client?.updateSessionMetadata({ thinkingLevel: actual });
        replyCommandResult(client, cmd.requestId, true, { thinkingLevel: actual });
      } catch (err) {
        replyCommandResult(client, cmd.requestId, false, undefined, err instanceof Error ? err.message : String(err));
      }
      break;
    }
    case "compact": {
      if (!ctx?.compact) {
        replyCommandResult(client, cmd.requestId, false, undefined, "compact unavailable");
        break;
      }
      try {
        void ctx.compact({
          ...(cmd.text ? { customInstructions: cmd.text } : {}),
          onComplete: () => {
            client?.updateSessionMetadata({});
          },
          onError: (err) => {
            client?.sendEvent("agent_error", { message: err instanceof Error ? err.message : String(err) });
          },
        });
        replyCommandResult(client, cmd.requestId, true);
      } catch (err) {
        replyCommandResult(client, cmd.requestId, false, undefined, err instanceof Error ? err.message : String(err));
      }
      break;
    }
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
