import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type {
  BridgeCommandFrame,
  BridgeCommandResultFrame,
  BridgeEventFrame,
  BridgePlannotatorClosedFrame,
  BridgePlannotatorOpenedFrame,
  BridgeRegisterFrame,
  BridgeRegisteredFrame,
  BridgeServerFrame,
  BridgeUIRequest,
} from "./types.js";
import { LoopbackWebSocket } from "./ws-client.js";

export const DEFAULT_BRIDGE_LISTEN = "127.0.0.1:19480";
export const DEFAULT_BRIDGE_PATH = "/v1/bridge/ws";
export const BRIDGE_SECRET_HEADER = "X-Pipi-Bridge-Secret";

export interface BridgeConfig {
  url: string;
  secretPath: string;
}

export interface BridgeSessionDescriptor {
  clientSessionKey: string;
  pid: number;
  cwd: string;
  title?: string;
  mode?: "normal" | "plan_only";
  model?: string;
  modelProvider?: string;
  thinkingLevel?: string;
  state?: "idle" | "running" | "waiting_review" | "waiting_ui" | "error";
  sessionFile?: string;
}

export interface PipiBridgeClientOptions {
  url?: string;
  secretPath?: string;
  configPath?: string;
  initialBackoffMs?: number;
  maxBackoffMs?: number;
  connectTimeoutMs?: number;
  session: BridgeSessionDescriptor;
  onRegistered?: (frame: BridgeRegisteredFrame) => void;
  onCommand?: (cmd: BridgeCommandFrame) => void | Promise<void>;
}

/**
 * Computes a stable, idempotent `clientSessionKey` from the Pi session file path
 * (matching protocol/PROTOCOL.md §5: `sha256(sessionFilePath)`).
 */
export function computeClientSessionKey(
  sessionFilePath: string | null | undefined,
  fallbackSeed?: string,
): string {
  const normalized = sessionFilePath?.trim();
  const material = normalized && normalized.length > 0
    ? path.resolve(normalized)
    : `ephemeral:${fallbackSeed ?? `${process.pid}:${process.cwd()}`}`;
  return crypto.createHash("sha256").update(material).digest("hex");
}

/**
 * Resolves bridge WebSocket URL and `0600` secret path from environment variables,
 * falling back to `~/.config/pipi/config.toml` and documented defaults.
 */
export function resolveBridgeConfig(opts?: {
  url?: string;
  secretPath?: string;
  configPath?: string;
}): BridgeConfig {
  const home = os.homedir();
  const defaultConfigDir = path.join(home, ".config", "pipi");
  const configPath = opts?.configPath ?? process.env.PIPI_CONFIG_PATH ?? path.join(defaultConfigDir, "config.toml");

  let listen = DEFAULT_BRIDGE_LISTEN;
  let secretPath = path.join(defaultConfigDir, "bridge.secret");

  try {
    const raw = fs.readFileSync(configPath, "utf8");
    const parsed = parseBridgeSectionFromToml(raw);
    if (parsed.listen) listen = parsed.listen;
    if (parsed.secretPath) secretPath = expandHome(parsed.secretPath, home);
  } catch {
    // Missing or unreadable config.toml is expected when pipid is not installed yet.
  }

  if (process.env.PIPI_BRIDGE_SECRET_PATH) {
    secretPath = expandHome(process.env.PIPI_BRIDGE_SECRET_PATH, home);
  }
  if (opts?.secretPath) {
    secretPath = expandHome(opts.secretPath, home);
  }

  const envUrl = process.env.PIPI_BRIDGE_URL?.trim();
  const url = opts?.url?.trim() || envUrl || `ws://${listen}${DEFAULT_BRIDGE_PATH}`;
  return { url, secretPath };
}

/**
 * Silent, zero-latency-impact loopback bridge client for terminal Pi sessions.
 *
 * - Never writes to stdout/stderr or throws unhandled rejections when `pipid` is offline.
 * - Reconnects automatically with bounded exponential backoff (default 500ms -> 4000ms)
 *   so late-starting or restarting `pipid` takes over within <= 5s.
 */
export class PipiBridgeClient {
  private readonly url: string;
  private readonly secretPath: string;
  private readonly initialBackoffMs: number;
  private readonly maxBackoffMs: number;
  private readonly connectTimeoutMs: number;
  private readonly onRegistered?: (frame: BridgeRegisteredFrame) => void;
  private readonly onCommand?: (cmd: BridgeCommandFrame) => void | Promise<void>;

  private session: BridgeSessionDescriptor;
  private ws: LoopbackWebSocket | null = null;
  private reconnectTimer: NodeJS.Timeout | null = null;
  private currentBackoffMs: number;
  private started = false;
  private stopped = false;
  private registered = false;
  private sessionId: string | null = null;
  private activeUIRequest: BridgeUIRequest | null = null;

  constructor(opts: PipiBridgeClientOptions) {
    const resolved = resolveBridgeConfig({
      url: opts.url,
      secretPath: opts.secretPath,
      configPath: opts.configPath,
    });
    this.url = resolved.url;
    this.secretPath = resolved.secretPath;
    this.initialBackoffMs = Math.max(20, opts.initialBackoffMs ?? 500);
    this.maxBackoffMs = Math.max(this.initialBackoffMs, opts.maxBackoffMs ?? 4000);
    this.connectTimeoutMs = opts.connectTimeoutMs ?? 2000;
    this.currentBackoffMs = this.initialBackoffMs;
    this.session = { ...opts.session };
    this.onRegistered = opts.onRegistered;
    this.onCommand = opts.onCommand;
  }

  public getSessionId(): string | null {
    return this.sessionId;
  }

  public isConnected(): boolean {
    return this.registered && this.ws !== null && this.ws.isOpen();
  }

  /**
   * Starts the background connection loop without blocking the caller.
   */
  public start(): void {
    if (this.started || this.stopped) {
      return;
    }
    this.started = true;
    // Defer the first dial by a tick so Pi startup has zero synchronous latency.
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      this.attemptConnect();
    }, 0);
    this.reconnectTimer.unref?.();
  }

  public updateSessionMetadata(patch: Partial<BridgeSessionDescriptor>): void {
    this.session = { ...this.session, ...patch };
    if (this.isConnected()) {
      this.sendRaw({
        type: "bridge.event",
        kind: "session_state",
        ts: Date.now(),
        summary: {
          title: this.session.title,
          state: this.session.state,
          model: this.session.model,
          modelProvider: this.session.modelProvider,
          thinkingLevel: this.session.thinkingLevel,
        },
      } satisfies BridgeEventFrame);
    }
  }

  public sendEvent(
    kind: string,
    data?: Record<string, unknown>,
    turnId?: string,
    opts?: { ts?: number; preserveState?: boolean },
  ): boolean {
    if (!opts?.preserveState) {
      if (kind === "turn_start") {
        this.session.state = "running";
      } else if (kind === "turn_end") {
        this.session.state = "idle";
      } else if (kind === "agent_error") {
        this.session.state = "error";
      }
    }
    if (!this.isConnected()) {
      return false;
    }
    const frame: BridgeEventFrame = {
      type: "bridge.event",
      kind,
      turnId,
      data: data ?? {},
      ts: opts?.ts ?? Date.now(),
    };
    return this.sendRaw(frame);
  }

  public sendUIRequest(uiRequest: BridgeUIRequest): boolean {
    this.session.state = "waiting_ui";
    this.activeUIRequest = uiRequest;
    if (!this.isConnected()) {
      return false;
    }
    const frame: BridgeEventFrame = {
      type: "bridge.event",
      uiRequest,
      ts: Date.now(),
    };
    return this.sendRaw(frame);
  }

  public sendUIRequestResolved(requestId: string): boolean {
    if (this.activeUIRequest?.requestId === requestId) {
      this.activeUIRequest = null;
    }
    if (this.session.state === "waiting_ui") {
      this.session.state = "running";
    }
    if (!this.isConnected()) {
      return false;
    }
    const frame: BridgeEventFrame = {
      type: "bridge.event",
      uiRequestResolved: requestId,
      ts: Date.now(),
    };
    return this.sendRaw(frame);
  }

  public sendPlannotatorOpened(frame: BridgePlannotatorOpenedFrame): boolean {
    if (!this.isConnected()) {
      return false;
    }
    const enriched: BridgePlannotatorOpenedFrame = frame.sessionId || !this.sessionId
      ? frame
      : { ...frame, sessionId: this.sessionId };
    return this.sendRaw(enriched);
  }

  public sendPlannotatorClosed(frame: BridgePlannotatorClosedFrame): boolean {
    if (!this.isConnected()) {
      return false;
    }
    return this.sendRaw(frame);
  }

  public sendCommandResult(frame: BridgeCommandResultFrame): boolean {
    if (!this.isConnected()) {
      return false;
    }
    return this.sendRaw(frame);
  }

  public stop(reason = "session_shutdown"): void {
    if (this.stopped) {
      return;
    }
    this.stopped = true;
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.ws) {
      if (this.ws.isOpen() && this.registered) {
        this.sendRaw({ type: "bridge.unregister", reason });
      }
      this.ws.close(1000, reason);
      this.ws = null;
    }
    this.registered = false;
  }

  private attemptConnect(): void {
    if (this.stopped) {
      return;
    }

    const secret = readBridgeSecret(this.secretPath);
    if (!secret) {
      // pipid has not written bridge.secret yet; silently retry with backoff.
      this.scheduleReconnect();
      return;
    }

    const ws = new LoopbackWebSocket({
      url: this.url,
      headers: {
        [BRIDGE_SECRET_HEADER]: secret,
      },
      connectTimeoutMs: this.connectTimeoutMs,
      onOpen: () => {
        if (this.stopped || this.ws !== ws) {
          ws.close(1000, "stale");
          return;
        }
        const registerFrame: BridgeRegisterFrame = {
          type: "bridge.register",
          clientSessionKey: this.session.clientSessionKey,
          pid: this.session.pid,
          cwd: this.session.cwd,
          title: this.session.title,
          mode: this.session.mode ?? "normal",
          model: this.session.model,
          modelProvider: this.session.modelProvider,
          thinkingLevel: this.session.thinkingLevel,
          state: this.session.state ?? "idle",
          ...(this.session.sessionFile?.trim() ? { sessionFile: this.session.sessionFile.trim() } : {}),
        };
        ws.sendText(JSON.stringify(registerFrame));
      },
      onMessage: (rawText) => {
        if (this.stopped || this.ws !== ws) {
          return;
        }
        this.handleServerMessage(rawText);
      },
      onError: () => {
        // Silent degradation: never emit console noise when pipid is offline.
      },
      onClose: () => {
        if (this.ws === ws) {
          this.ws = null;
          this.registered = false;
        }
        if (!this.stopped) {
          this.scheduleReconnect();
        }
      },
    });
    this.ws = ws;
  }

  private handleServerMessage(rawText: string): void {
    let frame: BridgeServerFrame;
    try {
      frame = JSON.parse(rawText) as BridgeServerFrame;
    } catch {
      return;
    }

    if (frame.type === "bridge.registered") {
      this.registered = true;
      this.sessionId = frame.sessionId;
      this.currentBackoffMs = this.initialBackoffMs;
      if (this.activeUIRequest) {
        this.sendRaw({
          type: "bridge.event",
          uiRequest: this.activeUIRequest,
          ts: Date.now(),
        } satisfies BridgeEventFrame);
      }
      this.onRegistered?.(frame);
      return;
    }

    if (frame.type === "bridge.command") {
      try {
        const res = this.onCommand?.(frame);
        if (res && typeof (res as Promise<void>).catch === "function") {
          (res as Promise<void>).catch(() => {
            // Swallow errors to keep terminal Pi stable.
          });
        }
      } catch {
        // Swallow synchronous command errors.
      }
    }
  }

  private scheduleReconnect(): void {
    if (this.stopped || this.reconnectTimer) {
      return;
    }
    const delay = this.currentBackoffMs;
    this.currentBackoffMs = Math.min(this.maxBackoffMs, this.currentBackoffMs * 2);
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      this.attemptConnect();
    }, delay);
    this.reconnectTimer.unref?.();
  }

  private sendRaw(payload: unknown): boolean {
    if (!this.ws || !this.ws.isOpen()) {
      return false;
    }
    try {
      return this.ws.sendText(JSON.stringify(payload));
    } catch {
      return false;
    }
  }
}

function readBridgeSecret(secretPath: string): string | null {
  try {
    const value = fs.readFileSync(secretPath, "utf8").trim();
    return value.length > 0 ? value : null;
  } catch {
    return null;
  }
}

function expandHome(p: string, home: string): string {
  if (p === "~") return home;
  if (p.startsWith("~/")) return path.join(home, p.slice(2));
  return p;
}

function parseBridgeSectionFromToml(raw: string): { listen?: string; secretPath?: string } {
  let inBridge = false;
  let listen: string | undefined;
  let secretPath: string | undefined;

  for (const rawLine of raw.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) continue;
    if (line.startsWith("[")) {
      inBridge = line === "[bridge]";
      continue;
    }
    if (!inBridge) continue;

    const eq = line.indexOf("=");
    if (eq === -1) continue;
    const key = line.slice(0, eq).trim();
    const val = line
      .slice(eq + 1)
      .trim()
      .replace(/^["']|["']$/g, "");
    if (key === "listen" && val) listen = val;
    if (key === "secret_path" && val) secretPath = val;
  }
  return { listen, secretPath };
}
