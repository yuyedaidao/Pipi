import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  PiUIBridge,
  type BridgeUIRequest,
  type PiCustomComponentLike,
  type PiUIContextLike,
} from "../src/index.js";

function createFakeSink() {
  const requests: BridgeUIRequest[] = [];
  const resolved: string[] = [];
  return {
    requests,
    resolved,
    sink: {
      sendUIRequest(req: BridgeUIRequest): boolean {
        requests.push(req);
        return true;
      },
      sendUIRequestResolved(requestId: string): boolean {
        resolved.push(requestId);
        return true;
      },
    },
  };
}

async function waitUntil(cond: () => boolean, timeoutMs = 1500): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (cond()) return;
    await new Promise((r) => setTimeout(r, 10));
  }
  throw new Error(`Timed out after ${timeoutMs}ms`);
}

describe("PiUIBridge generic ctx.ui interception", () => {
  it("bridges confirm/select/input with dual-surface race (phone wins via AbortSignal & terminal wins via uiRequestResolved)", async () => {
    const { requests, resolved, sink } = createFakeSink();
    const bridge = new PiUIBridge(sink);

    let localConfirmAborted = false;
    let resolveLocalSelect: ((v: string | undefined) => void) | null = null;

    const ui: PiUIContextLike = {
      confirm(_title, _message, opts) {
        return new Promise<boolean>((resolve) => {
          opts?.signal?.addEventListener("abort", () => {
            localConfirmAborted = true;
            resolve(false);
          });
        });
      },
      select(_title, _options, opts) {
        return new Promise<string | undefined>((resolve) => {
          resolveLocalSelect = resolve;
          opts?.signal?.addEventListener("abort", () => resolve(undefined));
        });
      },
      input(_title, _placeholder, opts) {
        return new Promise<string | undefined>((resolve) => {
          opts?.signal?.addEventListener("abort", () => resolve(undefined));
        });
      },
    };

    bridge.install(ui);

    // 1. Confirm: phone responds true -> local TUI aborted, promise resolves true.
    const confirmPromise = ui.confirm!("Allow MCP server?", "Runs local commands");
    assert.equal(requests.length, 1);
    assert.equal(requests[0].kind, "confirm");
    bridge.handleRemoteResponse({
      requestId: requests[0].requestId,
      cancelled: false,
      value: true,
    });
    assert.equal(await confirmPromise, true);
    assert.equal(localConfirmAborted, true);

    // 2. Select: terminal answers first -> emits uiRequestResolved to dismiss phone.
    const selectPromise = ui.select!("Choose environment\nSelect target cluster", ["Staging", "Production"]);
    assert.equal(requests.length, 2);
    assert.equal(requests[1].kind, "select");
    assert.deepEqual(requests[1].options, [
      { id: "Staging", label: "Staging" },
      { id: "Production", label: "Production" },
    ]);
    resolveLocalSelect!("Staging");
    assert.equal(await selectPromise, "Staging");
    assert.deepEqual(resolved, [requests[1].requestId]);

    // 3. Input: phone submits text -> promise resolves with text.
    const inputPromise = ui.input!("Paste OAuth redirect URL", "http://127.0.0.1/callback");
    assert.equal(requests.length, 3);
    assert.equal(requests[2].kind, "input");
    bridge.handleRemoteResponse({
      requestId: requests[2].requestId,
      cancelled: false,
      value: "http://127.0.0.1/callback?code=abc",
    });
    assert.equal(await inputPromise, "http://127.0.0.1/callback?code=abc");
  });

  it("generically bridges hotkey custom components (with ANSI & doublePressToConfirm) and multi-step input transitions", async () => {
    const { requests, resolved, sink } = createFakeSink();
    const bridge = new PiUIBridge(sink);

    const ui: PiUIContextLike = {
      custom<T>(factory: Parameters<NonNullable<PiUIContextLike["custom"]>>[0]) {
        return new Promise<T>((resolve) => {
          void Promise.resolve(factory({}, {}, {}, (res) => resolve(res as T)));
        });
      },
    };
    bridge.install(ui);

    // Case A: Hotkey list with ANSI colors and double-press confirmation (needs Enter after first key).
    let armedKey: string | null = null;
    const permPromise = ui.custom!<{ approved: boolean; scope?: string }>(
      (_tui, _theme, _kb, done) => {
        const comp: PiCustomComponentLike = {
          render() {
            return [
              "\x1b[35mPermission Required\x1b[0m",
              "tool              : bash",
              "command           : cat ~/.pi/agent/settings.json",
              "",
              "▶ \x1b[36m(y) Yes\x1b[0m",
              '  (s) Yes, allow reads to "/Users/wyq/.pi/agent/*" for this session',
              "  (n) No",
              "  (r) No, provide reason",
              "↑/↓ move · enter confirm · esc deny",
            ];
          },
          handleInput(data: string) {
            if (data === "s" && armedKey === null) {
              armedKey = "s"; // simulate doublePressToConfirm arming
              return;
            }
            if ((data === "\r" || data === "s") && armedKey === "s") {
              done({ approved: true, scope: "session" });
            }
          },
        };
        return comp;
      },
      { overlay: false, blocked: { kind: "permission", message: "Permission Required" } },
    );

    await waitUntil(() => requests.length === 1);
    assert.equal(requests[0].kind, "select");
    assert.equal(requests[0].title, "Permission Required");
    assert.ok(requests[0].message?.includes("cat ~/.pi/agent/settings.json"));
    assert.equal(requests[0].options?.length, 4);
    assert.equal(requests[0].options?.[1].id, "key:s");

    bridge.handleRemoteResponse({
      requestId: requests[0].requestId,
      cancelled: false,
      value: "key:s",
    });
    const decision = await permPromise;
    assert.deepEqual(decision, { approved: true, scope: "session" });
    assert.equal(resolved.length, 0); // Phone answered directly; no redundant terminal-resolved event needed.

    // Case B: Multi-step custom dialog (Step 1 hotkey -> Step 2 pi-tui Input cursor -> done with reason).
    let step: "decision" | "reason" = "decision";
    let typedReason = "";
    const multiStepPromise = ui.custom!<{ approved: boolean; reason?: string }>(
      (_tui, _theme, _kb, done) => ({
        render() {
          if (step === "decision") {
            return [
              "Permission Required",
              "tool : bash",
              "▶ (y) Yes",
              "  (r) No, provide reason",
              "↑/↓ move · enter confirm · esc deny",
            ];
          }
          return [
            "Permission Required",
            "Reason for denial:",
            `> ${typedReason}\x1b_pi:c\x07`,
            "enter submit · esc back",
          ];
        },
        handleInput(data: string) {
          if (step === "decision" && data === "r") {
            step = "reason";
            return;
          }
          if (step === "reason") {
            if (data.startsWith("\x1b[200~")) {
              typedReason += data.slice(6, -6);
            } else if (data === "\r") {
              done({ approved: false, reason: typedReason });
            }
          }
        },
      }),
      { overlay: false, blocked: { kind: "permission", message: "Permission Required" } },
    );

    await waitUntil(() => requests.length === 2);
    bridge.handleRemoteResponse({
      requestId: requests[1].requestId,
      cancelled: false,
      value: "key:r",
    });

    // Bridge automatically projects Step 2 as kind="input"!
    await waitUntil(() => requests.length === 3);
    assert.equal(requests[2].kind, "input");
    bridge.handleRemoteResponse({
      requestId: requests[2].requestId,
      cancelled: false,
      value: "use read-only flag instead",
    });

    const multiRes = await multiStepPromise;
    assert.deepEqual(multiRes, { approved: false, reason: "use read-only flag instead" });
  });

  it("generically bridges numbered lists, confirm footers, and ignores non-blocked custom modals", async () => {
    const { requests, sink } = createFakeSink();
    const bridge = new PiUIBridge(sink);

    const ui: PiUIContextLike = {
      custom<T>(factory: Parameters<NonNullable<PiUIContextLike["custom"]>>[0]) {
        return new Promise<T>((resolve) => {
          void Promise.resolve(factory({}, {}, {}, (res) => resolve(res as T)));
        });
      },
    };
    bridge.install(ui);

    // Non-blocked custom modal (e.g. settings panel) must NOT emit any uiRequest.
    const passiveResult = await ui.custom!<string>((_t, _th, _kb, done) => {
      queueMicrotask(() => done("closed"));
      return { render: () => ["Settings", "▶ Theme", "  Compact"] };
    });
    assert.equal(passiveResult, "closed");
    assert.equal(requests.length, 0);

    // Numbered question list (generic ask-user-question style) navigated via Down + Enter.
    let cursor = 0;
    const questionPromise = ui.custom!<number>(
      (_t, _th, _kb, done) => ({
        render() {
          return [
            "Which database should we target?",
            `${cursor === 0 ? "▶" : " "} 1. SQLite (local)`,
            `${cursor === 1 ? "▶" : " "} 2. PostgreSQL`,
            `${cursor === 2 ? "▶" : " "} 3. MySQL`,
            "↑/↓ move · enter confirm · esc cancel",
          ];
        },
        handleInput(data: string) {
          if (data === "\x1b[B") cursor += 1;
          else if (data === "\x1b[A") cursor -= 1;
          else if (data === "\r") done(cursor);
        },
      }),
      { overlay: true, blocked: { kind: "question", message: "Question" } },
    );

    await waitUntil(() => requests.length === 1);
    assert.equal(requests[0].kind, "select");
    assert.equal(requests[0].options?.length, 3);
    bridge.handleRemoteResponse({
      requestId: requests[0].requestId,
      cancelled: false,
      value: "idx:2",
    });
    assert.equal(await questionPromise, 2);

    // Generic confirm footer (enter save · esc back).
    const confirmFooterPromise = ui.custom!<boolean>(
      (_t, _th, _kb, done) => ({
        render() {
          return [
            "Confirm Rule Save",
            "Write allow rule to ~/.pi/agent/config.local.json",
            "enter save · esc back",
          ];
        },
        handleInput(data: string) {
          if (data === "\r") done(true);
          if (data === "\x1b") done(false);
        },
      }),
      { overlay: false, blocked: { kind: "permission", message: "Confirm Rule Save" } },
    );

    await waitUntil(() => requests.length === 2);
    assert.equal(requests[1].kind, "confirm");
    bridge.handleRemoteResponse({
      requestId: requests[1].requestId,
      cancelled: false,
      value: true,
    });
    assert.equal(await confirmFooterPromise, true);
  });

  it("auto-confirms cursor-moving hotkey dialogs (with armed hints) in a single mobile submission", async () => {
    const { requests, sink } = createFakeSink();
    const bridge = new PiUIBridge(sink);

    const ui: PiUIContextLike = {
      custom<T>(factory: Parameters<NonNullable<PiUIContextLike["custom"]>>[0]) {
        return new Promise<T>((resolve) => {
          void Promise.resolve(factory({}, {}, {}, (res) => resolve(res as T)));
        });
      },
    };
    bridge.install(ui);

    // 1. Non-default option: first hotkey moves ▶ to (s) and displays an armed hint; Enter confirms.
    let selected = 0;
    let armedHint = "";
    const options = [
      { key: "y", label: "Yes" },
      { key: "s", label: 'Yes, allow reads to "/Users/wyq/.pi/agent/*" for this session' },
      { key: "n", label: "No" },
      { key: "r", label: "No, provide reason" },
    ];
    const nonDefaultPromise = ui.custom!<string>(
      (_t, _th, _kb, done) => ({
        render() {
          const lines = [
            "Permission Required",
            "tool              : bash",
            "command           : cat ~/.pi/agent/settings.json",
            "",
            ...options.map((opt, i) => `${selected === i ? "▶" : " "} (${opt.key}) ${opt.label}`),
          ];
          if (armedHint) {
            lines.push(armedHint);
          }
          lines.push("↑/↓ move · enter confirm · esc deny");
          return lines;
        },
        handleInput(data: string) {
          const hit = options.findIndex((o) => o.key === data);
          if (hit !== -1) {
            selected = hit;
            armedHint = `Press ${data} or Enter again to confirm`;
            return;
          }
          if (data === "\r") {
            done(options[selected].key);
          }
        },
      }),
      { overlay: false, blocked: { kind: "permission", message: "Permission Required" } },
    );

    await waitUntil(() => requests.length === 1);
    bridge.handleRemoteResponse({
      requestId: requests[0].requestId,
      cancelled: false,
      value: "key:s",
    });
    assert.equal(await nonDefaultPromise, "s");
    assert.equal(requests.length, 1);

    // 2. Default option (y): cursor stays on 0, but armed hint changes render output.
    selected = 0;
    armedHint = "";
    const defaultOptPromise = ui.custom!<string>(
      (_t, _th, _kb, done) => ({
        render() {
          const lines = [
            "Permission Required",
            "tool : bash",
            ...options.map((opt, i) => `${selected === i ? "▶" : " "} (${opt.key}) ${opt.label}`),
          ];
          if (armedHint) {
            lines.push(armedHint);
          }
          lines.push("↑/↓ move · enter confirm · esc deny");
          return lines;
        },
        handleInput(data: string) {
          if (data === "y" && !armedHint) {
            armedHint = "已选中 (y)，再次按 y 或回车确认";
            return;
          }
          if (data === "\r") {
            done(options[selected].key);
          }
        },
      }),
      { overlay: false, blocked: { kind: "permission", message: "Permission Required" } },
    );

    await waitUntil(() => requests.length === 2);
    bridge.handleRemoteResponse({
      requestId: requests[1].requestId,
      cancelled: false,
      value: "key:y",
    });
    assert.equal(await defaultOptPromise, "y");
    assert.equal(requests.length, 2);

    // 3. Strict double-press hotkey component (moves ▶ on first press, ignores Enter, confirms on 2nd hotkey).
    selected = 0;
    let pressCount = 0;
    const strictDoublePressPromise = ui.custom!<string>(
      (_t, _th, _kb, done) => ({
        render() {
          return [
            "Permission Required",
            "tool : bash",
            ...options.map((opt, i) => `${selected === i ? "▶" : " "} (${opt.key}) ${opt.label}`),
            "↑/↓ move · enter confirm · esc deny",
          ];
        },
        handleInput(data: string) {
          if (data === "s") {
            selected = 1;
            pressCount += 1;
            if (pressCount >= 2) {
              done("s-double");
            }
          }
          // Intentionally ignores "\r".
        },
      }),
      { overlay: false, blocked: { kind: "permission", message: "Permission Required" } },
    );

    await waitUntil(() => requests.length === 3);
    bridge.handleRemoteResponse({
      requestId: requests[2].requestId,
      cancelled: false,
      value: "key:s",
    });
    assert.equal(await strictDoublePressPromise, "s-double");
    assert.equal(requests.length, 3);
  });

  it("never blind-confirms the default option when hotkeys are ignored, and supports multi-step & distinct-step transitions", async () => {
    const { requests, sink } = createFakeSink();
    const bridge = new PiUIBridge(sink);

    const ui: PiUIContextLike = {
      custom<T>(factory: Parameters<NonNullable<PiUIContextLike["custom"]>>[0]) {
        return new Promise<T>((resolve) => {
          void Promise.resolve(factory({}, {}, {}, (res) => resolve(res as T)));
        });
      },
    };
    bridge.install(ui);

    // 1. Safety guard: component renders (y)/(n) labels but ignores hotkey chars and only accepts arrows + Enter.
    // Choosing (n) MUST NOT blind-send Enter on (y); it must arrow-navigate to (n) and confirm (n).
    let cursor = 0;
    const arrowOnlyPromise = ui.custom!<string>(
      (_t, _th, _kb, done) => ({
        render() {
          return [
            "Permission Required",
            "tool : bash",
            `${cursor === 0 ? "▶" : " "} (y) Yes`,
            `${cursor === 1 ? "▶" : " "} (n) No`,
            "↑/↓ move · enter confirm · esc deny",
          ];
        },
        handleInput(data: string) {
          if (data === "\x1b[B") cursor = Math.min(1, cursor + 1);
          else if (data === "\x1b[A") cursor = Math.max(0, cursor - 1);
          else if (data === "\r") done(cursor === 0 ? "approved" : "denied");
        },
      }),
      { overlay: false, blocked: { kind: "permission", message: "Permission Required" } },
    );

    await waitUntil(() => requests.length === 1);
    bridge.handleRemoteResponse({
      requestId: requests[0].requestId,
      cancelled: false,
      value: "key:n",
    });
    assert.equal(await arrowOnlyPromise, "denied");
    assert.equal(requests.length, 1);

    // 2. Double-press hotkey that transitions into a genuine Step 2 (input) after Enter.
    let step: "decision" | "reason" = "decision";
    cursor = 0;
    let reason = "";
    const reasonFlowPromise = ui.custom!<{ decision: string; reason: string }>(
      (_t, _th, _kb, done) => ({
        render() {
          if (step === "decision") {
            return [
              "Permission Required",
              "tool : bash",
              `${cursor === 0 ? "▶" : " "} (y) Yes`,
              `${cursor === 1 ? "▶" : " "} (r) No, provide reason`,
              "↑/↓ move · enter confirm · esc deny",
            ];
          }
          return [
            "Permission Required",
            "Reason for denial:",
            `> ${reason}\x1b_pi:c\x07`,
            "enter submit · esc back",
          ];
        },
        handleInput(data: string) {
          if (step === "decision") {
            if (data === "r") {
              cursor = 1; // first press only selects (r)
            } else if (data === "\r" && cursor === 1) {
              step = "reason";
            }
          } else if (data.startsWith("\x1b[200~")) {
            reason += data.slice(6, -6);
          } else if (data === "\r") {
            done({ decision: "deny", reason });
          }
        },
      }),
      { overlay: false, blocked: { kind: "permission", message: "Permission Required" } },
    );

    await waitUntil(() => requests.length === 2);
    bridge.handleRemoteResponse({
      requestId: requests[1].requestId,
      cancelled: false,
      value: "key:r",
    });
    // Must jump directly to Step 2 (input) without re-sending Step 1!
    await waitUntil(() => requests.length === 3);
    assert.equal(requests[2].kind, "input");
    bridge.handleRemoteResponse({
      requestId: requests[2].requestId,
      cancelled: false,
      value: "too risky",
    });
    assert.deepEqual(await reasonFlowPromise, { decision: "deny", reason: "too risky" });
    assert.equal(requests.length, 3);

    // 3. Consecutive distinct questions with identical options [Yes, No] must NOT be auto-confirmed.
    let qIdx = 0;
    const answers: string[] = [];
    const questions = ["Enable TypeScript?", "Enable ESLint?"];
    const wizardPromise = ui.custom!<string[]>(
      (_t, _th, _kb, done) => ({
        render() {
          return [
            "Setup Wizard",
            questions[qIdx],
            "▶ (y) Yes",
            "  (n) No",
            "↑/↓ move · enter confirm · esc cancel",
          ];
        },
        handleInput(data: string) {
          if (data === "y" || data === "n") {
            answers.push(data);
            if (qIdx === 0) {
              qIdx = 1;
            } else {
              done([...answers]);
            }
          }
        },
      }),
      { overlay: true, blocked: { kind: "question", message: "Setup Wizard" } },
    );

    await waitUntil(() => requests.length === 4);
    assert.ok(requests[3].message?.includes("Enable TypeScript?"));
    bridge.handleRemoteResponse({
      requestId: requests[3].requestId,
      cancelled: false,
      value: "key:y",
    });

    await waitUntil(() => requests.length === 5);
    assert.ok(requests[4].message?.includes("Enable ESLint?"));
    bridge.handleRemoteResponse({
      requestId: requests[4].requestId,
      cancelled: false,
      value: "key:n",
    });
    assert.deepEqual(await wizardPromise, ["y", "n"]);
  });

  it("reads live cursor index for list mode after terminal cursor drift and completes 2-stage list confirm", async () => {
    const { requests, sink } = createFakeSink();
    const bridge = new PiUIBridge(sink);

    let compRef: PiCustomComponentLike | null = null;
    const ui: PiUIContextLike = {
      custom<T>(factory: Parameters<NonNullable<PiUIContextLike["custom"]>>[0]) {
        return new Promise<T>((resolve) => {
          void Promise.resolve(factory({}, {}, {}, (res) => resolve(res as T))).then((c) => {
            compRef = c;
          });
        });
      },
    };
    bridge.install(ui);

    let cursor = 0;
    let armedIdx: number | null = null;
    const listPromise = ui.custom!<number>(
      (_t, _th, _kb, done) => ({
        render() {
          return [
            "Select deployment target",
            `${cursor === 0 ? "▶" : " "} 1. Dev`,
            `${cursor === 1 ? "▶" : " "} 2. Staging`,
            `${cursor === 2 ? "▶" : " "} 3. Production`,
            ...(armedIdx !== null ? ["Press enter again to confirm"] : []),
            "↑/↓ move · enter confirm · esc cancel",
          ];
        },
        handleInput(data: string) {
          if (data === "\x1b[B") {
            cursor = Math.min(2, cursor + 1);
            armedIdx = null;
          } else if (data === "\x1b[A") {
            cursor = Math.max(0, cursor - 1);
            armedIdx = null;
          } else if (data === "\r") {
            if (armedIdx === cursor) {
              done(cursor);
            } else {
              armedIdx = cursor;
            }
          }
        },
      }),
      { overlay: true, blocked: { kind: "question", message: "Select deployment target" } },
    );

    await waitUntil(() => requests.length === 1 && compRef !== null);
    // Simulate terminal user nudging cursor down twice (to index 2) before phone answers index 1.
    compRef!.handleInput!("\x1b[B");
    compRef!.handleInput!("\x1b[B");

    bridge.handleRemoteResponse({
      requestId: requests[0].requestId,
      cancelled: false,
      value: "idx:1",
    });

    assert.equal(await listPromise, 1);
    assert.equal(requests.length, 1);
  });
});
