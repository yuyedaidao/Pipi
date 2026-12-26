import { spawn, type ChildProcess } from "node:child_process";
import type { PiCommandContext, PiCustomComponentLike } from "./types.js";

export interface PairJSONEvent {
  type: "ready" | "paired" | "error";
  link?: string;
  qrLines?: string[];
  qrWidth?: number;
  qrHeight?: number;
  expiresAt?: number;
  hostId?: string;
  hostName?: string;
  relayUrl?: string;
  deviceId?: string;
  deviceName?: string;
  error?: string;
}

export interface PairOverlayResult {
  paired: boolean;
  cancelled?: boolean;
  deviceId?: string;
  deviceName?: string;
  link?: string;
  error?: string;
}

export interface ClipboardCopier {
  (text: string): boolean;
}

export function defaultCopyToClipboard(text: string): boolean {
  const candidates: Array<[string, string[]]> =
    process.platform === "darwin"
      ? [["pbcopy", []]]
      : [
          ["wl-copy", []],
          ["xclip", ["-selection", "clipboard"]],
        ];
  for (const [cmd, args] of candidates) {
    try {
      const child = spawn(cmd, args, { stdio: ["pipe", "ignore", "ignore"] });
      child.stdin?.write(text);
      child.stdin?.end();
      child.unref();
      return true;
    } catch {
      continue;
    }
  }
  return false;
}

export async function runPairWithOverlay(
  child: ChildProcess,
  ctx: PiCommandContext,
  copyFn: ClipboardCopier = defaultCopyToClipboard,
): Promise<PairOverlayResult> {
  if (ctx.hasUI !== false && typeof ctx.ui?.custom === "function") {
    return ctx.ui.custom<PairOverlayResult>(
      (tui, _theme, _kb, done) => {
        let ready: PairJSONEvent | null = null;
        let statusLine = "Connecting to relay and generating pairing code...";
        let copiedFlash = false;
        let finished = false;
        let buffer = "";

        const requestRender = (): void => {
          if (tui && typeof (tui as { requestRender?: () => void }).requestRender === "function") {
            (tui as { requestRender: () => void }).requestRender();
          }
        };

        const finish = (result: PairOverlayResult): void => {
          if (finished) return;
          finished = true;
          clearInterval(timer);
          if (!result.paired) {
            try {
              child.kill("SIGTERM");
            } catch {
              // ignore kill errors
            }
          }
          done(result);
        };

        const timer = setInterval(() => {
          requestRender();
        }, 1_000);
        timer.unref?.();

        const handleLine = (line: string): void => {
          const trimmed = line.trim();
          if (!trimmed) return;
          let ev: PairJSONEvent;
          try {
            ev = JSON.parse(trimmed) as PairJSONEvent;
          } catch {
            return;
          }
          if (ev.type === "ready") {
            ready = ev;
            statusLine = "Scan with Pipi iOS app (or press c to copy link)";
            requestRender();
          } else if (ev.type === "paired") {
            finish({
              paired: true,
              deviceId: ev.deviceId,
              deviceName: ev.deviceName,
              link: ready?.link,
            });
          } else if (ev.type === "error") {
            finish({
              paired: false,
              error: ev.error ?? "Pairing failed.",
              link: ready?.link,
            });
          }
        };

        child.stdout?.on("data", (chunk: Buffer | string) => {
          buffer += chunk.toString("utf8");
          let nl = buffer.indexOf("\n");
          while (nl !== -1) {
            const line = buffer.slice(0, nl);
            buffer = buffer.slice(nl + 1);
            handleLine(line);
            nl = buffer.indexOf("\n");
          }
        });

        child.on("error", (err) => {
          finish({ paired: false, error: err.message });
        });

        child.on("close", (code) => {
          if (!finished) {
            finish({
              paired: false,
              error: code === 0 ? "Pairing ended before confirmation." : `pipid pair exited with code ${code ?? "unknown"}`,
            });
          }
        });

        const component: PiCustomComponentLike = {
          render(width: number): string[] {
            const lines: string[] = [];
            lines.push("┌─ Pipi iOS Pairing ─────────────────────────────");
            if (ready) {
              const qrWidth = ready.qrWidth ?? 0;
              if (ready.qrLines && ready.qrLines.length > 0 && width >= qrWidth + 4) {
                const pad = " ".repeat(Math.max(0, Math.floor((width - qrWidth) / 2)));
                for (const qrLine of ready.qrLines) {
                  lines.push(`${pad}${qrLine}`);
                }
              } else if (ready.qrLines && ready.qrLines.length > 0) {
                lines.push("Terminal too narrow for QR — widen terminal or copy the link below:");
              }
              lines.push("");
              if (ready.hostName) {
                lines.push(`Host:  ${ready.hostName}`);
              }
              if (ready.relayUrl) {
                lines.push(`Relay: ${ready.relayUrl}`);
              }
              if (ready.expiresAt) {
                const remainSec = Math.max(0, Math.ceil((ready.expiresAt - Date.now()) / 1_000));
                const mm = Math.floor(remainSec / 60);
                const ss = String(remainSec % 60).padStart(2, "0");
                lines.push(`TTL:   ${mm}:${ss}`);
              }
              if (ready.link) {
                lines.push(`Link:  ${ready.link}`);
              }
            }
            lines.push("");
            lines.push(copiedFlash ? "Copied pairing link to clipboard!" : statusLine);
            lines.push("[c] copy link   [Esc / q] cancel");
            lines.push("└────────────────────────────────────────────────");
            return lines;
          },
          handleInput(data: string): void {
            if (data === "\u001b" || data === "q" || data === "\u0003") {
              finish({ paired: false, cancelled: true, link: ready?.link });
              return;
            }
            if ((data === "c" || data === "C") && ready?.link) {
              copiedFlash = copyFn(ready.link);
              requestRender();
            }
          },
          dispose(): void {
            clearInterval(timer);
            if (!finished) {
              finished = true;
              try {
                child.kill("SIGTERM");
              } catch {
                // ignore
              }
            }
          },
        };
        return component;
      },
      { overlay: true },
    );
  }

  // Headless / non-custom fallback: notify with link and wait for pairing result.
  return new Promise<PairOverlayResult>((resolve) => {
    let buffer = "";
    let readyLink: string | undefined;
    let settled = false;

    const done = (res: PairOverlayResult): void => {
      if (settled) return;
      settled = true;
      resolve(res);
    };

    const handleLine = (line: string): void => {
      const trimmed = line.trim();
      if (!trimmed) return;
      let ev: PairJSONEvent;
      try {
        ev = JSON.parse(trimmed) as PairJSONEvent;
      } catch {
        return;
      }
      if (ev.type === "ready" && ev.link) {
        readyLink = ev.link;
        ctx.ui?.notify?.(`Pipi pairing link: ${ev.link}`, "info");
      } else if (ev.type === "paired") {
        done({ paired: true, deviceId: ev.deviceId, deviceName: ev.deviceName, link: readyLink });
      } else if (ev.type === "error") {
        done({ paired: false, error: ev.error ?? "Pairing failed.", link: readyLink });
      }
    };

    child.stdout?.on("data", (chunk: Buffer | string) => {
      buffer += chunk.toString("utf8");
      let nl = buffer.indexOf("\n");
      while (nl !== -1) {
        const line = buffer.slice(0, nl);
        buffer = buffer.slice(nl + 1);
        handleLine(line);
        nl = buffer.indexOf("\n");
      }
    });

    child.on("error", (err) => done({ paired: false, error: err.message }));
    child.on("close", (code) => {
      done({
        paired: false,
        error: code === 0 ? "Pairing ended before confirmation." : `pipid pair exited with code ${code ?? "unknown"}`,
        link: readyLink,
      });
    });
  });
}
