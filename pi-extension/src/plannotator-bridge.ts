import fs from "node:fs";
import path from "node:path";
import {
  BRIDGE_SECRET_HEADER,
  resolveBridgeConfig,
} from "./bridge-client.js";
import type {
  BridgePlannotatorClosedFrame,
  BridgePlannotatorOpenedFrame,
  PiEventBusLike,
} from "./types.js";
import { LoopbackWebSocket } from "./ws-client.js";

export const PLANNOTATOR_SESSION_OPENED_CHANNEL = "plannotator:session-opened" as const;
export const PLANNOTATOR_SESSION_CLOSED_CHANNEL = "plannotator:session-closed" as const;

type SupportedPlannotatorAction = BridgePlannotatorOpenedFrame["action"];

const SUPPORTED_ACTIONS = new Set<SupportedPlannotatorAction>([
  "plan-review",
  "annotate",
  "annotate-last",
]);

export interface PlannotatorReviewTransport {
  sendPlannotatorOpened(frame: BridgePlannotatorOpenedFrame): boolean;
  sendPlannotatorClosed(frame: BridgePlannotatorClosedFrame): boolean;
}

export interface PlannotatorEventBridgeOptions {
  getCwd?: () => string | undefined;
  getSessionId?: () => string | undefined;
  getTransport: () => PlannotatorReviewTransport | null;
}

/**
 * Listens to `@plannotator/pi-extension` lifecycle events on Pi's official `pi.events`
 * bus and forwards supported actions (`plan-review`, `annotate`, `annotate-last`) to
 * `pipid` over the authenticated loopback Bridge.
 *
 * Maintains an in-memory cache of currently open reviews so reconnecting after a
 * `pipid` restart idempotently re-syncs open reviews with zero missed approvals.
 */
export class PlannotatorEventBridge {
  private readonly getCwd: () => string | undefined;
  private readonly getSessionId: () => string | undefined;
  private readonly getTransport: () => PlannotatorReviewTransport | null;
  private readonly activeReviews = new Map<string, BridgePlannotatorOpenedFrame>();
  private unsubscribers: Array<() => void> = [];
  private disposed = false;

  constructor(opts: PlannotatorEventBridgeOptions) {
    this.getCwd = opts.getCwd ?? (() => process.cwd());
    this.getSessionId = opts.getSessionId ?? (() => undefined);
    this.getTransport = opts.getTransport;
  }

  public attach(events: PiEventBusLike | undefined): void {
    if (this.disposed || !events || typeof events.on !== "function") {
      return;
    }
    try {
      const offOpen = events.on(PLANNOTATOR_SESSION_OPENED_CHANNEL, (payload) => {
        this.handleSessionOpened(payload);
      });
      const offClose = events.on(PLANNOTATOR_SESSION_CLOSED_CHANNEL, (payload) => {
        this.handleSessionClosed(payload);
      });
      if (typeof offOpen === "function") this.unsubscribers.push(offOpen);
      if (typeof offClose === "function") this.unsubscribers.push(offClose);
    } catch {
      // Never destabilize Pi if the event bus API differs across versions.
    }
  }

  public activeReviewCount(): number {
    return this.activeReviews.size;
  }

  public resyncActiveReviews(): void {
    if (this.disposed || this.activeReviews.size === 0) {
      return;
    }
    const transport = this.getTransport();
    if (!transport) {
      return;
    }
    for (const frame of this.activeReviews.values()) {
      const sessionId = this.getSessionId()?.trim();
      const enriched: BridgePlannotatorOpenedFrame = sessionId && !frame.sessionId
        ? { ...frame, sessionId }
        : frame;
      transport.sendPlannotatorOpened(enriched);
    }
  }

  public dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    for (const off of this.unsubscribers) {
      try {
        off();
      } catch {
        // Ignore teardown errors.
      }
    }
    this.unsubscribers = [];

    const transport = this.getTransport();
    if (transport) {
      const now = Date.now();
      for (const reviewId of this.activeReviews.keys()) {
        transport.sendPlannotatorClosed({
          type: "bridge.plannotator_closed",
          reviewId,
          outcome: "closed",
          closedAt: now,
        });
      }
    }
    this.activeReviews.clear();
  }

  private handleSessionOpened(raw: unknown): void {
    if (this.disposed || !raw || typeof raw !== "object") {
      return;
    }
    const ev = raw as Record<string, unknown>;
    const reviewId = asNonEmptyString(ev.id);
    const url = asNonEmptyString(ev.url);
    const action = asNonEmptyString(ev.action);
    if (!reviewId || !url || !action || !isSupportedAction(action)) {
      return;
    }

    const cwd = this.getCwd()?.trim() || undefined;
    const project = cwd ? path.basename(cwd) : undefined;
    const sessionId = this.getSessionId()?.trim() || undefined;
    const openedAt = typeof ev.openedAt === "number" && Number.isFinite(ev.openedAt)
      ? Math.trunc(ev.openedAt)
      : Date.now();

    const frame: BridgePlannotatorOpenedFrame = {
      type: "bridge.plannotator_opened",
      reviewId,
      action,
      url,
      cwd,
      project,
      sessionId,
      pid: process.pid,
      openedAt,
    };

    this.activeReviews.set(reviewId, frame);
    const transport = this.getTransport();
    transport?.sendPlannotatorOpened(frame);
  }

  private handleSessionClosed(raw: unknown): void {
    if (this.disposed || !raw || typeof raw !== "object") {
      return;
    }
    const ev = raw as Record<string, unknown>;
    const reviewId = asNonEmptyString(ev.id);
    if (!reviewId) {
      return;
    }
    // Only forward close events for reviews we actually tracked/forwarded.
    if (!this.activeReviews.delete(reviewId)) {
      return;
    }

    const closedAt = typeof ev.closedAt === "number" && Number.isFinite(ev.closedAt)
      ? Math.trunc(ev.closedAt)
      : Date.now();
    const outcome = asNonEmptyString(ev.outcome);

    const frame: BridgePlannotatorClosedFrame = {
      type: "bridge.plannotator_closed",
      reviewId,
      outcome,
      closedAt,
    };
    const transport = this.getTransport();
    transport?.sendPlannotatorClosed(frame);
  }
}

export interface LightweightPlannotatorClientOptions {
  url?: string;
  secretPath?: string;
  configPath?: string;
  initialBackoffMs?: number;
  maxBackoffMs?: number;
  connectTimeoutMs?: number;
}

/**
 * On-demand loopback WebSocket transport for `pi --mode rpc` subprocesses
 * (`PIPI_BRIDGE_DISABLED=1` + `PIPI_RPC_SESSION_ID`).
 *
 * - Never sends `bridge.register` (avoids duplicate terminal sessions in Hub).
 * - Opens a socket lazily only when at least one Plannotator review is active.
 * - Re-sends active reviews on reconnect and tears down the socket automatically
 *   once all active reviews close.
 */
export class LightweightPlannotatorBridgeClient implements PlannotatorReviewTransport {
  private readonly url: string;
  private readonly secretPath: string;
  private readonly initialBackoffMs: number;
  private readonly maxBackoffMs: number;
  private readonly connectTimeoutMs: number;

  private readonly pendingOpened = new Map<string, BridgePlannotatorOpenedFrame>();
  private ws: LoopbackWebSocket | null = null;
  private reconnectTimer: NodeJS.Timeout | null = null;
  private currentBackoffMs: number;
  private disposed = false;

  constructor(opts: LightweightPlannotatorClientOptions = {}) {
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
  }

  public sendPlannotatorOpened(frame: BridgePlannotatorOpenedFrame): boolean {
    if (this.disposed) {
      return false;
    }
    this.pendingOpened.set(frame.reviewId, frame);
    if (this.ws && this.ws.isOpen()) {
      return this.sendRaw(frame);
    }
    this.ensureConnecting();
    return false;
  }

  public sendPlannotatorClosed(frame: BridgePlannotatorClosedFrame): boolean {
    this.pendingOpened.delete(frame.reviewId);
    const sent = this.ws && this.ws.isOpen() ? this.sendRaw(frame) : false;
    if (this.pendingOpened.size === 0) {
      this.disconnectIdle();
    }
    return sent;
  }

  public dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    this.pendingOpened.clear();
    this.disconnectIdle();
  }

  private ensureConnecting(): void {
    if (this.disposed || this.ws || this.reconnectTimer) {
      return;
    }
    this.attemptConnect();
  }

  private attemptConnect(): void {
    if (this.disposed || this.pendingOpened.size === 0) {
      return;
    }
    const secret = readSecretSilent(this.secretPath);
    if (!secret) {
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
        if (this.disposed || this.ws !== ws) {
          ws.close(1000, "stale");
          return;
        }
        this.currentBackoffMs = this.initialBackoffMs;
        if (this.pendingOpened.size === 0) {
          this.disconnectIdle();
          return;
        }
        for (const frame of this.pendingOpened.values()) {
          this.sendRaw(frame);
        }
      },
      onMessage: () => {
        // Lightweight Plannotator-only client ignores inbound server error frames silently.
      },
      onError: () => {
        // Silent degradation when pipid is offline.
      },
      onClose: () => {
        if (this.ws === ws) {
          this.ws = null;
        }
        if (!this.disposed && this.pendingOpened.size > 0) {
          this.scheduleReconnect();
        }
      },
    });
    this.ws = ws;
  }

  private scheduleReconnect(): void {
    if (this.disposed || this.reconnectTimer || this.pendingOpened.size === 0) {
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

  private disconnectIdle(): void {
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.ws) {
      this.ws.close(1000, "idle");
      this.ws = null;
    }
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

function isSupportedAction(value: string): value is SupportedPlannotatorAction {
  return SUPPORTED_ACTIONS.has(value as SupportedPlannotatorAction);
}

function asNonEmptyString(v: unknown): string | undefined {
  if (typeof v !== "string") return undefined;
  const trimmed = v.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function readSecretSilent(secretPath: string): string | null {
  try {
    const value = fs.readFileSync(secretPath, "utf8").trim();
    return value.length > 0 ? value : null;
  } catch {
    return null;
  }
}
