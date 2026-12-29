/**
 * Structural TypeScript interfaces for Pi CLI's ExtensionAPI / ExtensionUIContext
 * and Pipi Bridge v1 frames (protocol/PROTOCOL.md §5). Kept self-contained with
 * zero runtime dependencies so the extension works across Pi package namespaces.
 */

export interface PiSessionManagerLike {
  getSessionFile?: () => string | null | undefined;
  getSessionId?: () => string | null | undefined;
  getCwd?: () => string | null | undefined;
}

export interface PiModelLike {
  provider?: string;
  id?: string;
  name?: string;
  contextWindow?: number;
}

export interface PiDialogOptions {
  signal?: AbortSignal;
  timeout?: number;
  blockedKind?: string;
}

export interface PiCustomComponentLike {
  render(width: number): string[];
  handleInput?(data: string): void;
  invalidate?(): void;
  dispose?(): void;
}

export interface PiCustomOptions {
  overlay?: boolean;
  overlayOptions?: unknown;
  onHandle?: (handle: unknown) => void;
  blocked?: {
    kind: string;
    message: string;
  };
}

export type PiCustomFactory<T = unknown> = (
  tui: unknown,
  theme: unknown,
  keybindings: unknown,
  done: (result: T) => void,
) => PiCustomComponentLike | Promise<PiCustomComponentLike>;

export interface PiUIContextLike {
  select?: (title: string, options: string[], opts?: PiDialogOptions) => Promise<string | undefined>;
  confirm?: (title: string, message: string, opts?: PiDialogOptions) => Promise<boolean>;
  input?: (title: string, placeholder?: string, opts?: PiDialogOptions) => Promise<string | undefined>;
  editor?: (title: string, prefill?: string) => Promise<string | undefined>;
  custom?: <T>(factory: PiCustomFactory<T>, options?: PiCustomOptions) => Promise<T>;
  notify?: (message: string, type?: "info" | "warning" | "error") => void;
  setStatus?: (key: string, text: string | undefined) => void;
}

export interface PiExtensionContext {
  cwd?: string;
  mode?: string;
  hasUI?: boolean;
  ui?: PiUIContextLike;
  model?: PiModelLike | null;
  thinkingLevel?: string;
  sessionManager?: PiSessionManagerLike;
  abort?: () => void | Promise<void>;
  isIdle?: () => boolean;
}

export interface PiSendUserMessageOptions {
  deliverAs?: "steer" | "followUp";
}

export interface PiCommandContext extends PiExtensionContext {
  waitForIdle?: () => Promise<void>;
}

export interface PiArgumentCompletionItem {
  value: string;
  label: string;
  description?: string;
}

export interface PiCommandDefinition {
  description: string;
  getArgumentCompletions?: (prefix: string) => PiArgumentCompletionItem[] | null;
  handler: (args: string, ctx: PiCommandContext) => Promise<void> | void;
}

export interface PiEventBusLike {
  on(channel: string, handler: (payload: unknown) => void): () => void;
  emit?(channel: string, payload: unknown): void;
}

export interface PiExtensionAPI {
  on(event: string, handler: (event: Record<string, unknown>, ctx: PiExtensionContext) => void | Promise<void>): void;
  events?: PiEventBusLike;
  sendUserMessage?: (
    content: string,
    options?: PiSendUserMessageOptions,
  ) => void | Promise<void>;
  registerCommand?: (name: string, definition: PiCommandDefinition) => void;
}

export interface BridgeUsageSummary {
  contextTokens: number;
  contextWindow: number;
  percent: number;
}

export interface BridgeRegisterFrame {
  type: "bridge.register";
  clientSessionKey: string;
  pid: number;
  cwd: string;
  title?: string;
  mode?: "normal" | "plan_only";
  model?: string;
  thinkingLevel?: string;
  state?: "idle" | "running" | "waiting_review" | "waiting_ui" | "error";
  sessionFile?: string;
}

export interface BridgeUIOption {
  id: string;
  label: string;
  description?: string;
}

export interface BridgeUIRequest {
  requestId: string;
  kind: "confirm" | "select" | "input" | "editor";
  title: string;
  message?: string;
  options?: BridgeUIOption[];
  defaultValue?: string;
  timeoutMs?: number;
}

export interface BridgeEventFrame {
  type: "bridge.event";
  kind?: string;
  turnId?: string;
  data?: Record<string, unknown>;
  ts?: number;
  uiRequest?: BridgeUIRequest;
  uiRequestResolved?: string;
  usage?: BridgeUsageSummary;
  summary?: {
    title?: string;
    state?: string;
    model?: string;
    thinkingLevel?: string;
    usage?: BridgeUsageSummary;
  };
}

export interface BridgeUnregisterFrame {
  type: "bridge.unregister";
  reason?: string;
}

export interface BridgePlannotatorOpenedFrame {
  type: "bridge.plannotator_opened";
  reviewId: string;
  action: "plan-review" | "annotate" | "annotate-last";
  url: string;
  cwd?: string;
  project?: string;
  title?: string;
  sessionId?: string;
  pid?: number;
  openedAt?: number;
}

export interface BridgePlannotatorClosedFrame {
  type: "bridge.plannotator_closed";
  reviewId: string;
  outcome?: string;
  closedAt?: number;
}

export interface BridgeRegisteredFrame {
  type: "bridge.registered";
  sessionId: string;
  reused: boolean;
  latestSeq: number;
}

export interface BridgeUIResponse {
  requestId: string;
  cancelled: boolean;
  value?: unknown;
}

export interface BridgeCommandFrame {
  type: "bridge.command";
  action: "prompt" | "steer" | "follow_up" | "abort" | "ui_response" | "set_model" | "set_thinking_level" | "compact";
  text?: string;
  uiResponse?: BridgeUIResponse;
  provider?: string;
  modelId?: string;
  level?: string;
}

export interface BridgeErrorFrame {
  type: "bridge.error";
  code: string;
  message: string;
}

export type BridgeServerFrame =
  | BridgeRegisteredFrame
  | BridgeCommandFrame
  | BridgeErrorFrame
  | { type: "bridge.pong" };
