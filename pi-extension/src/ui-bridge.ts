import crypto from "node:crypto";
import type {
  BridgeUIOption,
  BridgeUIRequest,
  BridgeUIResponse,
  PiCustomComponentLike,
  PiCustomFactory,
  PiCustomOptions,
  PiDialogOptions,
  PiUIContextLike,
} from "./types.js";

const DEFAULT_UI_TIMEOUT_MS = 300_000;
const CUSTOM_RENDER_WIDTH = 100;
const STEP_SETTLE_DELAY_MS = 25;
/** Standard zero-width cursor marker emitted by `pi-tui`'s `Input` component. */
const PI_TUI_CURSOR_MARKER = "\x1b_pi:c\x07";

export interface UIBridgeSink {
  sendUIRequest(req: BridgeUIRequest): boolean;
  sendUIRequestResolved(requestId: string): boolean;
}

interface PendingUIHandler {
  onRemoteResponse(resp: BridgeUIResponse): void;
}

interface CustomStepProjection {
  request: BridgeUIRequest;
  mode: "input" | "hotkey" | "list" | "confirm";
  selectedIndex: number;
}

interface ResponseTarget {
  targetIndex: number;
  hotkeyChar: string | null;
}

/**
 * Generic, zero-plugin-specific Pi `ExtensionUIContext` interceptor.
 *
 * Bridges:
 * 1. All 4 standard blocking dialog primitives (`confirm`, `select`, `input`, `editor`)
 *    with dual-surface race (terminal TUI vs phone, first responder wins via AbortSignal).
 * 2. Any blocking `ctx.ui.custom(factory, { blocked })` TUI component by projecting its
 *    `render(width)` output into structured `BridgeUIRequest` steps and replaying phone
 *    decisions back into `component.handleInput(data)` with automatic multi-step follow-up.
 */
export class PiUIBridge {
  private readonly sink: UIBridgeSink;
  private readonly wrappedContexts = new WeakSet<object>();
  private readonly pending = new Map<string, PendingUIHandler>();

  constructor(sink: UIBridgeSink) {
    this.sink = sink;
  }

  public install(ui: PiUIContextLike | undefined): void {
    if (!ui || typeof ui !== "object" || this.wrappedContexts.has(ui)) {
      return;
    }
    this.wrappedContexts.add(ui);

    if (typeof ui.confirm === "function") {
      const origConfirm = ui.confirm.bind(ui);
      ui.confirm = (title, message, opts) => this.wrapConfirm(origConfirm, title, message, opts);
    }
    if (typeof ui.select === "function") {
      const origSelect = ui.select.bind(ui);
      ui.select = (title, options, opts) => this.wrapSelect(origSelect, title, options, opts);
    }
    if (typeof ui.input === "function") {
      const origInput = ui.input.bind(ui);
      ui.input = (title, placeholder, opts) => this.wrapInput(origInput, title, placeholder, opts);
    }
    if (typeof ui.editor === "function") {
      const origEditor = ui.editor.bind(ui);
      ui.editor = (title, prefill) => this.wrapEditor(origEditor, title, prefill);
    }
    if (typeof ui.custom === "function") {
      const origCustom = ui.custom.bind(ui);
      ui.custom = <T>(factory: PiCustomFactory<T>, options?: PiCustomOptions) =>
        this.wrapCustom(origCustom, factory, options);
    }
  }

  public handleRemoteResponse(resp: BridgeUIResponse | undefined): void {
    if (!resp || !resp.requestId) {
      return;
    }
    const handler = this.pending.get(resp.requestId);
    if (!handler) {
      return;
    }
    handler.onRemoteResponse(resp);
  }

  public dispose(): void {
    this.pending.clear();
  }

  private wrapConfirm(
    orig: NonNullable<PiUIContextLike["confirm"]>,
    title: string,
    message: string,
    opts?: PiDialogOptions,
  ): Promise<boolean> {
    return this.raceStandardDialog<boolean>(
      {
        requestId: nextUIRequestId(),
        kind: "confirm",
        title: title || "确认操作",
        message: message || "",
        options: [],
        timeoutMs: opts?.timeout ?? DEFAULT_UI_TIMEOUT_MS,
      },
      opts,
      (mergedOpts) => orig(title, message, mergedOpts),
      (resp) => !resp.cancelled && resp.value === true,
    );
  }

  private wrapSelect(
    orig: NonNullable<PiUIContextLike["select"]>,
    title: string,
    options: string[],
    opts?: PiDialogOptions,
  ): Promise<string | undefined> {
    const { heading, body } = splitHeadingAndBody(title);
    const uiOptions: BridgeUIOption[] = options.map((opt) => ({
      id: opt,
      label: opt,
    }));
    return this.raceStandardDialog<string | undefined>(
      {
        requestId: nextUIRequestId(),
        kind: "select",
        title: heading || "请选择",
        message: body,
        options: uiOptions,
        timeoutMs: opts?.timeout ?? DEFAULT_UI_TIMEOUT_MS,
      },
      opts,
      (mergedOpts) => orig(title, options, mergedOpts),
      (resp) => {
        if (resp.cancelled) return undefined;
        return typeof resp.value === "string" ? resp.value : undefined;
      },
    );
  }

  private wrapInput(
    orig: NonNullable<PiUIContextLike["input"]>,
    title: string,
    placeholder?: string,
    opts?: PiDialogOptions,
  ): Promise<string | undefined> {
    const { heading, body } = splitHeadingAndBody(title);
    const message = body || (placeholder ? `示例：${placeholder}` : "");
    return this.raceStandardDialog<string | undefined>(
      {
        requestId: nextUIRequestId(),
        kind: "input",
        title: heading || "请输入",
        message,
        options: [],
        timeoutMs: opts?.timeout ?? DEFAULT_UI_TIMEOUT_MS,
      },
      opts,
      (mergedOpts) => orig(title, placeholder, mergedOpts),
      (resp) => {
        if (resp.cancelled) return undefined;
        return typeof resp.value === "string" ? resp.value : "";
      },
    );
  }

  private wrapEditor(
    orig: NonNullable<PiUIContextLike["editor"]>,
    title: string,
    prefill?: string,
  ): Promise<string | undefined> {
    const { heading, body } = splitHeadingAndBody(title);
    return this.raceStandardDialog<string | undefined>(
      {
        requestId: nextUIRequestId(),
        kind: "editor",
        title: heading || "编辑内容",
        message: body,
        options: [],
        defaultValue: prefill,
        timeoutMs: DEFAULT_UI_TIMEOUT_MS,
      },
      undefined,
      () => orig(title, prefill),
      (resp) => {
        if (resp.cancelled) return undefined;
        return typeof resp.value === "string" ? resp.value : "";
      },
    );
  }

  private raceStandardDialog<T>(
    request: BridgeUIRequest,
    opts: PiDialogOptions | undefined,
    runLocal: (mergedOpts: PiDialogOptions) => Promise<T>,
    mapRemote: (resp: BridgeUIResponse) => T,
  ): Promise<T> {
    return new Promise<T>((resolve, reject) => {
      const localAbort = new AbortController();
      const outerSignal = opts?.signal;
      let settled = false;

      const onOuterAbort = () => localAbort.abort();
      if (outerSignal) {
        if (outerSignal.aborted) {
          localAbort.abort();
        } else {
          outerSignal.addEventListener("abort", onOuterAbort, { once: true });
        }
      }

      const cleanup = () => {
        this.pending.delete(request.requestId);
        outerSignal?.removeEventListener("abort", onOuterAbort);
      };

      this.pending.set(request.requestId, {
        onRemoteResponse: (resp) => {
          if (settled) return;
          settled = true;
          cleanup();
          localAbort.abort();
          resolve(mapRemote(resp));
        },
      });

      this.sink.sendUIRequest(request);

      const mergedOpts: PiDialogOptions = {
        ...opts,
        signal: localAbort.signal,
      };

      let localPromise: Promise<T>;
      try {
        localPromise = Promise.resolve(runLocal(mergedOpts));
      } catch (err) {
        localPromise = Promise.reject(err);
      }

      localPromise.then(
        (localResult) => {
          if (settled) return;
          settled = true;
          cleanup();
          this.sink.sendUIRequestResolved(request.requestId);
          resolve(localResult);
        },
        (err) => {
          if (settled) return;
          settled = true;
          cleanup();
          this.sink.sendUIRequestResolved(request.requestId);
          reject(err);
        },
      );
    });
  }

  private wrapCustom<T>(
    orig: NonNullable<PiUIContextLike["custom"]>,
    factory: PiCustomFactory<T>,
    options?: PiCustomOptions,
  ): Promise<T> {
    // Only bridge components that explicitly declare themselves as blocking user input
    // (Pi 1.5+ `options.blocked`), leaving passive settings modals & spinners untouched.
    if (!options?.blocked) {
      return orig(factory, options);
    }

    const fallbackTitle = options.blocked.message || "需要确认";
    let activeComponent: PiCustomComponentLike | null = null;
    let activeProjection: CustomStepProjection | null = null;
    let settled = false;
    let followUpTimer: NodeJS.Timeout | null = null;

    const clearActiveStep = (notifyResolved: boolean) => {
      if (followUpTimer) {
        clearTimeout(followUpTimer);
        followUpTimer = null;
      }
      if (activeProjection) {
        const reqId = activeProjection.request.requestId;
        this.pending.delete(reqId);
        activeProjection = null;
        if (notifyResolved) {
          this.sink.sendUIRequestResolved(reqId);
        }
      }
    };

    const scheduleTimer = (fn: () => void) => {
      if (followUpTimer) {
        clearTimeout(followUpTimer);
      }
      followUpTimer = setTimeout(() => {
        followUpTimer = null;
        if (settled || !activeComponent) {
          return;
        }
        fn();
      }, STEP_SETTLE_DELAY_MS);
    };

    const sendEnterAndSettle = (
      comp: PiCustomComponentLike,
      proj: CustomStepProjection,
      target: ResponseTarget,
      allowHotkeyFallback: boolean,
    ) => {
      safeHandleInput(comp, "\r");
      scheduleTimer(() => {
        if (!activeComponent) {
          return;
        }
        const afterEnter = projectCustomComponent(activeComponent, fallbackTitle);
        if (!afterEnter) {
          return;
        }
        if (!isSameSelectionStep(proj, afterEnter)) {
          publishStep(afterEnter);
          return;
        }
        if (allowHotkeyFallback && target.hotkeyChar && afterEnter.selectedIndex === target.targetIndex) {
          // Component kept cursor on target but ignored Enter (strict double-press hotkey).
          safeHandleInput(activeComponent, target.hotkeyChar);
          scheduleTimer(() => {
            publishStep();
          });
          return;
        }
        publishStep(afterEnter);
      });
    };

    const publishStep = (precomputed?: CustomStepProjection) => {
      if (settled || !activeComponent) {
        return;
      }
      const nextProj = precomputed ?? projectCustomComponent(activeComponent, fallbackTitle);
      if (!nextProj) {
        return;
      }
      activeProjection = nextProj;
      const reqId = nextProj.request.requestId;

      this.pending.set(reqId, {
        onRemoteResponse: (resp) => {
          if (settled || !activeComponent || activeProjection?.request.requestId !== reqId) {
            return;
          }
          const proj = activeProjection;
          this.pending.delete(reqId);
          activeProjection = null;

          const target = resolveResponseTarget(proj, resp);
          applyRemoteResponseToComponent(activeComponent, proj, resp, fallbackTitle);

          // Check whether `done()` was triggered; if not, distinguish same-step arming/selection
          // (where desktop only moved ▶ or armed the choice) from genuine multi-step transitions.
          scheduleTimer(() => {
            if (!activeComponent) {
              return;
            }
            const afterProj = projectCustomComponent(activeComponent, fallbackTitle);
            if (!afterProj) {
              return;
            }

            if (resp.cancelled || !isSameSelectionStep(proj, afterProj) || target.targetIndex < 0) {
              publishStep(afterProj);
              return;
            }

            if (proj.mode === "hotkey") {
              if (afterProj.selectedIndex === target.targetIndex) {
                // Desktop cursor is verified on the exact chosen option: confirm with Enter.
                sendEnterAndSettle(activeComponent, proj, target, true);
                return;
              }

              // Cursor did NOT move to targetIndex. Never send blind Enter (could confirm default item).
              // First retry the hotkey once for components that arm invisibly without moving ▶.
              if (target.hotkeyChar) {
                safeHandleInput(activeComponent, target.hotkeyChar);
                scheduleTimer(() => {
                  if (!activeComponent) {
                    return;
                  }
                  const afterRepeat = projectCustomComponent(activeComponent, fallbackTitle);
                  if (!afterRepeat) {
                    return;
                  }
                  if (!isSameSelectionStep(proj, afterRepeat)) {
                    publishStep(afterRepeat);
                    return;
                  }
                  if (afterRepeat.selectedIndex === target.targetIndex) {
                    sendEnterAndSettle(activeComponent, proj, target, false);
                    return;
                  }
                  // Hotkey had no effect: try arrow navigation and confirm ONLY if cursor lands on target.
                  navigateListCursor(activeComponent, afterRepeat.selectedIndex, target.targetIndex);
                  const afterNav = projectCustomComponent(activeComponent, fallbackTitle);
                  if (
                    afterNav &&
                    isSameSelectionStep(proj, afterNav) &&
                    afterNav.selectedIndex === target.targetIndex
                  ) {
                    sendEnterAndSettle(activeComponent, proj, target, false);
                    return;
                  }
                  publishStep(afterNav ?? undefined);
                });
                return;
              }
            }

            if (proj.mode === "list" && afterProj.selectedIndex === target.targetIndex) {
              // List component accepted selection on first Enter and requires a second Enter to confirm.
              sendEnterAndSettle(activeComponent, proj, target, false);
              return;
            }

            publishStep(afterProj);
          });
        },
      });

      this.sink.sendUIRequest(nextProj.request);
    };

    const wrappedFactory: PiCustomFactory<T> = async (tui, theme, keybindings, done) => {
      const wrappedDone = (result: T) => {
        if (!settled) {
          settled = true;
          clearActiveStep(true);
        }
        done(result);
      };

      const component = await factory(tui, theme, keybindings, wrappedDone);
      activeComponent = component;

      // Publish initial rendered step asynchronously after component mounts.
      queueMicrotask(() => {
        if (!settled) {
          publishStep();
        }
      });

      return component;
    };

    return orig(wrappedFactory, options).finally(() => {
      if (!settled) {
        settled = true;
        clearActiveStep(true);
      }
    });
  }
}

/**
 * Pure, plugin-agnostic parser that projects a rendered `pi-tui` `Component` screen
 * into a structured `BridgeUIRequest` across 5 generic TUI interaction patterns:
 *   1. Active `pi-tui` `Input` cursor marker (`\x1b_pi:c\x07`) -> `input`
 *   2. Hotkey option rows `(k) Label` -> `select` (`key:<k>`)
 *   3. Numbered option rows `1. Label` / `1) Label` -> `select` (`idx:<i>`)
 *   4. Cursor-highlighted list rows (`▶`/`▸`/`►`/`>` + siblings) -> `select` (`idx:<i>`)
 *   5. Confirm / Cancel footer (`enter` + `esc`) -> `confirm`
 */
export function projectCustomComponent(
  component: PiCustomComponentLike,
  fallbackTitle: string,
): CustomStepProjection | null {
  let rawLines: string[];
  try {
    rawLines = component.render(CUSTOM_RENDER_WIDTH);
  } catch {
    return null;
  }
  if (!Array.isArray(rawLines) || rawLines.length === 0) {
    return null;
  }

  const hasInputCursor = rawLines.some((line) => line.includes(PI_TUI_CURSOR_MARKER));
  const cleanLines = rawLines.map((line) => stripAnsi(line).replace(/\s+$/, ""));

  // Identify key-hint footer lines (e.g. "↑/↓ move · enter confirm · esc deny").
  let hasEnterEscHint = false;
  const nonHintLines: string[] = [];
  for (const line of cleanLines) {
    const trimmed = line.trim();
    if (!trimmed || isPureBorderLine(trimmed)) {
      continue;
    }
    if (isKeyHintLine(trimmed)) {
      if (/\benter\b/i.test(trimmed) && /\besc\b/i.test(trimmed)) {
        hasEnterEscHint = true;
      }
      continue;
    }
    nonHintLines.push(line);
  }

  if (nonHintLines.length === 0) {
    return null;
  }

  const firstTrimmed = nonHintLines[0].trim();
  const title = fallbackTitle.trim() || firstTrimmed;
  const contentLines = firstTrimmed === title ? nonHintLines.slice(1) : nonHintLines;

  // 1. Active `pi-tui` text input step (e.g. reason input, pattern editor, custom text prompt).
  if (hasInputCursor) {
    return {
      request: {
        requestId: nextUIRequestId(),
        kind: "input",
        title,
        message: contentLines.map((l) => l.trim()).join("\n"),
        options: [],
        timeoutMs: DEFAULT_UI_TIMEOUT_MS,
      },
      mode: "input",
      selectedIndex: 0,
    };
  }

  // 2. Hotkey list rows: `[▶] (k) Label`
  const hotkeyRegex = /^\s*([▶▸►>•*])?\s*\(([a-zA-Z0-9])\)\s+(.+)$/;
  const hotkeyOptions: BridgeUIOption[] = [];
  const hotkeyDetailLines: string[] = [];
  let hotkeySelectedIdx = 0;

  for (const line of contentLines) {
    const m = hotkeyRegex.exec(line);
    if (m) {
      const marker = m[1];
      const key = m[2];
      const label = m[3].trim();
      if (marker) {
        hotkeySelectedIdx = hotkeyOptions.length;
      }
      hotkeyOptions.push({
        id: `key:${key}`,
        label: `(${key}) ${label}`,
      });
    } else {
      hotkeyDetailLines.push(line.trim());
    }
  }
  if (hotkeyOptions.length >= 2) {
    return {
      request: {
        requestId: nextUIRequestId(),
        kind: "select",
        title,
        message: hotkeyDetailLines.join("\n"),
        options: hotkeyOptions,
        defaultValue: hotkeyOptions[hotkeySelectedIdx]?.id,
        timeoutMs: DEFAULT_UI_TIMEOUT_MS,
      },
      mode: "hotkey",
      selectedIndex: hotkeySelectedIdx,
    };
  }

  // 3. Numbered list rows: `[▶] 1. Label` or `[▶] 1) Label`
  const numberedRegex = /^\s*([▶▸►>•*])?\s*(\d+)[.)]\s+(.+)$/;
  const numberedOptions: BridgeUIOption[] = [];
  const numberedDetailLines: string[] = [];
  let numberedSelectedIdx = 0;

  for (const line of contentLines) {
    const m = numberedRegex.exec(line);
    if (m) {
      if (m[1]) {
        numberedSelectedIdx = numberedOptions.length;
      }
      const num = m[2];
      const label = m[3].trim();
      numberedOptions.push({
        id: `idx:${numberedOptions.length}`,
        label: `${num}. ${label}`,
      });
    } else {
      numberedDetailLines.push(line.trim());
    }
  }
  if (numberedOptions.length >= 2) {
    return {
      request: {
        requestId: nextUIRequestId(),
        kind: "select",
        title,
        message: numberedDetailLines.join("\n"),
        options: numberedOptions,
        defaultValue: numberedOptions[numberedSelectedIdx]?.id,
        timeoutMs: DEFAULT_UI_TIMEOUT_MS,
      },
      mode: "list",
      selectedIndex: numberedSelectedIdx,
    };
  }

  // 4. Cursor-highlighted list rows: `▶ Option A` + sibling rows in same block.
  const cursorRegex = /^\s*([▶▸►>])\s+(.+)$/;
  const cursorIdx = contentLines.findIndex((line) => cursorRegex.test(line));
  if (cursorIdx !== -1) {
    // Expand contiguous non-key-value option rows around cursorIdx.
    let start = cursorIdx;
    while (start > 0 && isLikelySiblingOptionLine(contentLines[start - 1])) {
      start -= 1;
    }
    let end = cursorIdx;
    while (end + 1 < contentLines.length && isLikelySiblingOptionLine(contentLines[end + 1])) {
      end += 1;
    }

    const listOptions: BridgeUIOption[] = [];
    for (let i = start; i <= end; i++) {
      const m = cursorRegex.exec(contentLines[i]);
      const label = (m ? m[2] : contentLines[i]).trim();
      listOptions.push({
        id: `idx:${listOptions.length}`,
        label,
      });
    }
    if (listOptions.length >= 2) {
      const detailLines = [
        ...contentLines.slice(0, start),
        ...contentLines.slice(end + 1),
      ].map((l) => l.trim());
      const selectedIndex = cursorIdx - start;
      return {
        request: {
          requestId: nextUIRequestId(),
          kind: "select",
          title,
          message: detailLines.join("\n"),
          options: listOptions,
          defaultValue: listOptions[selectedIndex]?.id,
          timeoutMs: DEFAULT_UI_TIMEOUT_MS,
        },
        mode: "list",
        selectedIndex,
      };
    }
  }

  // 5. Generic confirm / cancel component (e.g. "enter save · esc back").
  if (hasEnterEscHint) {
    return {
      request: {
        requestId: nextUIRequestId(),
        kind: "confirm",
        title,
        message: contentLines.map((l) => l.trim()).join("\n"),
        options: [],
        timeoutMs: DEFAULT_UI_TIMEOUT_MS,
      },
      mode: "confirm",
      selectedIndex: 0,
    };
  }

  return null;
}

function isSameSelectionStep(
  before: CustomStepProjection,
  after: CustomStepProjection,
): boolean {
  if (before.mode !== after.mode) {
    return false;
  }
  if (before.mode !== "hotkey" && before.mode !== "list") {
    return false;
  }
  if (before.request.title !== after.request.title) {
    return false;
  }
  const beforeOpts = before.request.options ?? [];
  const afterOpts = after.request.options ?? [];
  if (beforeOpts.length < 2 || beforeOpts.length !== afterOpts.length) {
    return false;
  }
  for (let i = 0; i < beforeOpts.length; i++) {
    if (beforeOpts[i].id !== afterOpts[i].id) {
      return false;
    }
    const a = beforeOpts[i].label.trim();
    const b = afterOpts[i].label.trim();
    if (a !== b && !b.startsWith(a) && !a.startsWith(b)) {
      return false;
    }
  }
  return areBodiesEquivalentForSameStep(before.request.message, after.request.message);
}

function areBodiesEquivalentForSameStep(
  beforeMsg: string | undefined,
  afterMsg: string | undefined,
): boolean {
  const beforeLines = normalizeBodyLines(beforeMsg);
  const afterLines = normalizeBodyLines(afterMsg);

  if (
    beforeLines.length === afterLines.length &&
    beforeLines.every((line, i) => line === afterLines[i])
  ) {
    return true;
  }

  // Allow transient armed/status lines appended or inserted while all original
  // context lines (e.g. "tool : bash", "command : ...") remain intact in order.
  if (beforeLines.length > 0 && afterLines.length > beforeLines.length) {
    let idx = 0;
    for (const line of afterLines) {
      if (line === beforeLines[idx]) {
        idx += 1;
        if (idx === beforeLines.length) {
          return true;
        }
      }
    }
  }

  return false;
}

function normalizeBodyLines(raw: string | undefined): string[] {
  if (!raw) {
    return [];
  }
  return raw
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !isArmedHintLine(line));
}

function isArmedHintLine(trimmed: string): boolean {
  if (isKeyHintLine(trimmed)) {
    return true;
  }
  return /^(?:press|hit)\b.+\b(?:again|confirm|enter)\b/i.test(trimmed);
}

function resolveResponseTarget(
  proj: CustomStepProjection,
  resp: BridgeUIResponse,
): ResponseTarget {
  const raw = typeof resp.value === "string" ? resp.value : "";
  const optionCount = proj.request.options?.length ?? 0;

  if (proj.mode === "hotkey") {
    const hotkeyChar = raw.startsWith("key:") && raw.length > 4 ? raw.slice(4) : null;
    const targetIndex = proj.request.options?.findIndex((opt) => opt.id === raw) ?? -1;
    return { targetIndex, hotkeyChar };
  }

  if (proj.mode === "list") {
    const parsed = raw.startsWith("idx:") ? Number.parseInt(raw.slice(4), 10) : Number.NaN;
    const targetIndex = !Number.isNaN(parsed) && parsed >= 0 && parsed < optionCount ? parsed : -1;
    return { targetIndex, hotkeyChar: null };
  }

  return { targetIndex: -1, hotkeyChar: null };
}

function navigateListCursor(
  component: PiCustomComponentLike,
  fromIndex: number,
  toIndex: number,
): void {
  const delta = toIndex - fromIndex;
  const stepKey = delta >= 0 ? "\x1b[B" : "\x1b[A";
  for (let i = 0; i < Math.abs(delta); i++) {
    safeHandleInput(component, stepKey);
  }
}

function applyRemoteResponseToComponent(
  component: PiCustomComponentLike,
  proj: CustomStepProjection,
  resp: BridgeUIResponse,
  fallbackTitle: string,
): void {
  if (resp.cancelled) {
    safeHandleInput(component, "\x1b");
    return;
  }

  switch (proj.mode) {
    case "confirm":
      safeHandleInput(component, resp.value === true ? "\r" : "\x1b");
      return;

    case "input": {
      const text = typeof resp.value === "string" ? resp.value : String(resp.value ?? "");
      if (text.length > 0) {
        safeHandleInput(component, `\x1b[200~${text}\x1b[201~`);
      }
      safeHandleInput(component, "\r");
      return;
    }

    case "hotkey": {
      const raw = typeof resp.value === "string" ? resp.value : "";
      if (raw.startsWith("key:") && raw.length > 4) {
        safeHandleInput(component, raw.slice(4));
      } else {
        safeHandleInput(component, "\x1b");
      }
      return;
    }

    case "list": {
      const raw = typeof resp.value === "string" ? resp.value : "";
      const targetIdx = raw.startsWith("idx:") ? Number.parseInt(raw.slice(4), 10) : Number.NaN;
      if (Number.isNaN(targetIdx)) {
        safeHandleInput(component, "\x1b");
        return;
      }
      const liveProj = projectCustomComponent(component, fallbackTitle);
      const currentIdx =
        liveProj && isSameSelectionStep(proj, liveProj)
          ? liveProj.selectedIndex
          : proj.selectedIndex;
      navigateListCursor(component, currentIdx, targetIdx);
      safeHandleInput(component, "\r");
    }
  }
}

function safeHandleInput(component: PiCustomComponentLike, data: string): void {
  try {
    component.handleInput?.(data);
  } catch {
    // Keep terminal Pi resilient against component-side input errors.
  }
}

export function stripAnsi(input: string): string {
  return input
    // APC sequences (e.g. pi-tui cursor marker \x1b_pi:c\x07)
    .replace(/\x1b_[^\x07\x1b]*(?:\x07|\x1b\\)/g, "")
    // OSC sequences
    .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "")
    // CSI sequences (colors, cursor movement, etc.)
    .replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, "");
}

function isPureBorderLine(trimmed: string): boolean {
  return /^[\s─━═\-─┌┐└┘├┤┬┴┼╭╮╰╯│┃]+$/.test(trimmed);
}

function isKeyHintLine(trimmed: string): boolean {
  const lower = trimmed.toLowerCase();
  const hasSeparator = trimmed.includes("·") || trimmed.includes("•");
  const hasKeyTerms =
    (lower.includes("enter") || lower.includes("↑/↓") || lower.includes("ctrl+")) &&
    (lower.includes("esc") || lower.includes("confirm") || lower.includes("cancel") || lower.includes("move") || lower.includes("save"));
  return hasSeparator && hasKeyTerms;
}

function isLikelySiblingOptionLine(line: string): boolean {
  const trimmed = line.trim();
  if (!trimmed || isPureBorderLine(trimmed)) return false;
  // Exclude structured key : value metadata lines (e.g. "tool : bash").
  if (/^[a-zA-Z][a-zA-Z0-9 _-]{0,24}\s+:\s+/.test(trimmed)) {
    return false;
  }
  return /^\s{2,}\S/.test(line);
}

function splitHeadingAndBody(raw: string): { heading: string; body: string } {
  const normalized = (raw ?? "").trim();
  if (!normalized) {
    return { heading: "", body: "" };
  }
  const idx = normalized.indexOf("\n");
  if (idx === -1) {
    return { heading: normalized, body: "" };
  }
  return {
    heading: normalized.slice(0, idx).trim(),
    body: normalized.slice(idx + 1).trim(),
  };
}

function nextUIRequestId(): string {
  return `ui_br_${crypto.randomBytes(6).toString("hex")}`;
}
