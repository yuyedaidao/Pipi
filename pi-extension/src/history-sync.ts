import fs from "node:fs";

export interface BackfillEventItem {
  kind: string;
  turnId?: string;
  ts?: number;
  data: Record<string, unknown>;
}

export interface BashExecutionSummary {
  command: string;
  output: string;
  ok: boolean;
}

const DEFAULT_MAX_BACKFILL_ENTRIES = 100;
const DEFAULT_MAX_BACKFILL_EVENTS = 200;
const MAX_TOOL_SUMMARY_CHARS = 120;
const MAX_BASH_PREVIEW_CHARS = 2_000;
const MAX_TOOL_PREVIEW_CHARS = 1_000;
const MAX_DERIVED_TITLE_CHARS = 48;

/**
 * Normalizes a raw user prompt into a concise single-line session title (<= 48 Unicode code points).
 */
export function deriveTitleFromPrompt(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  const lines = trimmed.replace(/\r\n/g, "\n").replace(/\r/g, "\n").split("\n");
  let candidate = "";
  for (const line of lines) {
    let clean = line.trim();
    if (!clean) continue;
    if (clean.startsWith("```") || clean.startsWith("~~~")) continue;
    clean = stripLeadingMarkupNoise(clean);
    if (!clean) continue;
    candidate = clean;
    break;
  }
  if (!candidate) return "";

  candidate = stripSlashCommandPrefix(candidate);
  candidate = candidate.replace(/\s+/g, " ").trim();
  if (!candidate) return "";
  return truncateCodePoints(candidate, MAX_DERIVED_TITLE_CHARS);
}

/**
 * Resolves the best available session title from explicit Pi session name, JSONL `session_info`,
 * or the first user prompt / bash command. Returns `undefined` for empty sessions instead of
 * falling back to `path.basename(cwd)`.
 */
export function extractSessionTitle(opts: {
  sessionName?: string | null;
  sessionFile?: string | null;
  entries?: unknown[];
}): string | undefined {
  const explicit = opts.sessionName?.trim();
  if (explicit) {
    return truncateCodePoints(explicit.replace(/\s+/g, " "), MAX_DERIVED_TITLE_CHARS);
  }

  const rawEntries = loadSessionEntries(opts.sessionFile, opts.entries);
  if (rawEntries.length === 0) {
    return undefined;
  }

  let latestInfoName = "";
  let firstPrompt = "";
  for (const raw of rawEntries) {
    if (!raw || typeof raw !== "object") continue;
    const obj = raw as Record<string, unknown>;
    if (obj.type === "session_info" && typeof obj.name === "string" && obj.name.trim()) {
      latestInfoName = obj.name.trim();
      continue;
    }
    if (!firstPrompt) {
      const msg =
        obj.type === "message" && obj.message && typeof obj.message === "object"
          ? (obj.message as Record<string, unknown>)
          : typeof obj.role === "string"
            ? obj
            : null;
      if (!msg) continue;
      if (msg.role === "user") {
        const text = extractMessageText(msg.content);
        if (text.trim()) {
          firstPrompt = text;
        }
      } else {
        const bash = extractBashExecution(msg);
        if (bash) {
          firstPrompt = `!${bash.command}`;
        }
      }
    }
  }

  if (latestInfoName) {
    return truncateCodePoints(latestInfoName.replace(/\s+/g, " "), MAX_DERIVED_TITLE_CHARS);
  }
  const derived = deriveTitleFromPrompt(firstPrompt);
  return derived || undefined;
}

function stripLeadingMarkupNoise(line: string): string {
  let s = line.trim();
  while (true) {
    if (s.startsWith("#")) {
      const rest = s.replace(/^#+/, "");
      if (rest !== s && (rest === "" || /^\s/.test(rest))) {
        s = rest.trim();
        continue;
      }
    } else if (s.startsWith(">")) {
      s = s.slice(1).trim();
      continue;
    } else if (s.startsWith("- ") || s.startsWith("* ")) {
      s = s.slice(2).trim();
      continue;
    }
    return s;
  }
}

function stripSlashCommandPrefix(line: string): string {
  const match = /^\/[A-Za-z0-9_-]+\s+(.+)$/.exec(line);
  return match && match[1].trim() ? match[1].trim() : line;
}

function truncateCodePoints(text: string, maxLen: number): string {
  const chars = Array.from(text);
  if (chars.length <= maxLen) return text;
  return `${chars.slice(0, maxLen).join("").trim()}…`;
}

/**
 * Extracts plain text from Pi message content (either a raw string or an array
 * of ContentBlock objects with `{ type: "text", text }`).
 */
export function extractMessageText(content: unknown): string {
  if (typeof content === "string") {
    return content;
  }
  if (!Array.isArray(content)) {
    return "";
  }
  const parts: string[] = [];
  for (const block of content) {
    if (
      block &&
      typeof block === "object" &&
      (block as Record<string, unknown>).type === "text" &&
      typeof (block as Record<string, unknown>).text === "string"
    ) {
      parts.push((block as Record<string, unknown>).text as string);
    }
  }
  return parts.join("\n");
}

/**
 * Extracts command metadata and output from a Pi `bashExecution` message entry.
 */
export function extractBashExecution(
  msg: Record<string, unknown>,
): BashExecutionSummary | null {
  if (msg.role !== "bashExecution" && msg.customType !== "bashExecution") {
    return null;
  }
  const rawCommand = typeof msg.command === "string" ? msg.command : "";
  const command = rawCommand.trim();
  if (!command) {
    return null;
  }
  const output =
    typeof msg.output === "string" ? msg.output : extractMessageText(msg.content);
  const exitCode = typeof msg.exitCode === "number" ? msg.exitCode : 0;
  const ok = exitCode === 0 && msg.cancelled !== true;
  return { command, output, ok };
}

/**
 * Converts the tail of an existing terminal Pi session (from its JSONL `sessionFile`
 * or in-memory `sessionManager.getBranch()` / `getEntries()` fallback) into ordered,
 * normalized Pipi `session.event` items for first-time bridge backfill (`latestSeq === 0`).
 */
export function buildBackfillEventsFromSession(opts: {
  sessionFile?: string | null;
  entries?: unknown[];
  maxEvents?: number;
  maxEntries?: number;
}): BackfillEventItem[] {
  const maxEvents = Math.max(1, opts.maxEvents ?? DEFAULT_MAX_BACKFILL_EVENTS);
  const maxEntries = Math.max(1, opts.maxEntries ?? DEFAULT_MAX_BACKFILL_ENTRIES);

  const rawEntries = loadSessionEntries(opts.sessionFile, opts.entries);
  if (rawEntries.length === 0) {
    return [];
  }

  const messages = extractMessageEntries(rawEntries).slice(-maxEntries);
  if (messages.length === 0) {
    return [];
  }

  // First pass: index toolResult records by toolCallId so assistant toolCall blocks
  // can emit paired `tool_start` + `tool_end` events in order.
  const toolResultsById = new Map<string, { ok: boolean; preview: string; ts?: number }>();
  for (const item of messages) {
    const msg = item.message;
    if (msg.role !== "toolResult") continue;
    const callId = asNonEmptyString(msg.toolCallId) ?? asNonEmptyString(msg.id);
    if (!callId) continue;
    const output = extractMessageText(msg.content) || stringifyCompact(msg.result);
    toolResultsById.set(callId, {
      ok: msg.isError !== true,
      preview: output.slice(0, MAX_TOOL_PREVIEW_CHARS),
      ts: item.ts,
    });
  }

  const events: BackfillEventItem[] = [];
  let turnCounter = 0;
  let openTurnId: string | undefined;
  let lastTs: number | undefined;
  let toolFallbackCounter = 0;

  const closeOpenTurn = () => {
    if (!openTurnId) return;
    events.push({
      kind: "turn_end",
      turnId: openTurnId,
      ts: lastTs,
      data: { stopReason: "end_turn" },
    });
    openTurnId = undefined;
  };

  for (const item of messages) {
    const msg = item.message;
    const role = typeof msg.role === "string" ? msg.role : "";
    const ts = item.ts;
    if (ts !== undefined) {
      lastTs = ts;
    }

    if (role === "user") {
      const text = extractMessageText(msg.content);
      if (!text.trim()) continue;
      closeOpenTurn();
      events.push({
        kind: "user_message",
        ts,
        data: { text, delivery: "prompt" },
      });
      continue;
    }

    const bash = extractBashExecution(msg);
    if (bash) {
      closeOpenTurn();
      toolFallbackCounter += 1;
      const callId = `hist_bash_${toolFallbackCounter}`;
      events.push({
        kind: "user_message",
        ts,
        data: { text: `\`!${bash.command}\``, delivery: "prompt" },
      });
      events.push({
        kind: "tool_start",
        ts,
        data: {
          toolCallId: callId,
          name: "bash",
          summary: bash.command.slice(0, MAX_TOOL_SUMMARY_CHARS),
        },
      });
      events.push({
        kind: "tool_end",
        ts,
        data: {
          toolCallId: callId,
          ok: bash.ok,
          durationMs: 0,
          preview: bash.output.slice(0, MAX_BASH_PREVIEW_CHARS),
        },
      });
      events.push({
        kind: "turn_end",
        ts,
        data: { stopReason: "end_turn" },
      });
      continue;
    }

    if (role === "assistant") {
      if (!openTurnId) {
        turnCounter += 1;
        openTurnId = `turn_hist_${turnCounter}`;
      }
      const turnId = openTurnId;
      const content = msg.content;
      if (typeof content === "string") {
        if (content.length > 0) {
          events.push({ kind: "text_delta", turnId, ts, data: { delta: content } });
        }
        continue;
      }
      if (!Array.isArray(content)) {
        continue;
      }
      for (const rawBlock of content) {
        if (!rawBlock || typeof rawBlock !== "object") continue;
        const block = rawBlock as Record<string, unknown>;
        const blockType = typeof block.type === "string" ? block.type : "";
        if (blockType === "thinking") {
          const thinking = typeof block.thinking === "string" ? block.thinking : "";
          if (thinking.length > 0) {
            events.push({ kind: "thinking_delta", turnId, ts, data: { delta: thinking } });
          }
        } else if (blockType === "text") {
          const text = typeof block.text === "string" ? block.text : "";
          if (text.length > 0) {
            events.push({ kind: "text_delta", turnId, ts, data: { delta: text } });
          }
        } else if (blockType === "toolCall" || blockType === "tool_use" || blockType === "toolUse") {
          toolFallbackCounter += 1;
          const callId = asNonEmptyString(block.id) ?? `hist_tool_${toolFallbackCounter}`;
          const name = asNonEmptyString(block.name) ?? "tool";
          const args = block.arguments ?? block.input;
          events.push({
            kind: "tool_start",
            turnId,
            ts,
            data: {
              toolCallId: callId,
              name,
              summary: summarizeToolArgs(args),
            },
          });
          const res = toolResultsById.get(callId);
          events.push({
            kind: "tool_end",
            turnId,
            ts: res?.ts ?? ts,
            data: {
              toolCallId: callId,
              ok: res ? res.ok : true,
              durationMs: 0,
              preview: res ? res.preview : "",
            },
          });
        }
      }
    }
  }

  closeOpenTurn();

  if (events.length <= maxEvents) {
    return events;
  }
  return events.slice(-maxEvents);
}

interface ParsedMessageEntry {
  message: Record<string, unknown>;
  ts?: number;
}

function loadSessionEntries(sessionFile?: string | null, fallbackEntries?: unknown[]): unknown[] {
  const filePath = sessionFile?.trim();
  if (filePath) {
    try {
      const raw = fs.readFileSync(filePath, "utf8");
      const parsed: unknown[] = [];
      for (const line of raw.split(/\r?\n/)) {
        const trimmed = line.trim();
        if (!trimmed) continue;
        try {
          parsed.push(JSON.parse(trimmed));
        } catch {
          // Ignore malformed/partial trailing JSONL line.
        }
      }
      if (parsed.length > 0) {
        return parsed;
      }
    } catch {
      // Missing or unreadable sessionFile falls back to in-memory entries.
    }
  }
  return Array.isArray(fallbackEntries) ? fallbackEntries : [];
}

function extractMessageEntries(rawEntries: unknown[]): ParsedMessageEntry[] {
  const result: ParsedMessageEntry[] = [];
  for (const raw of rawEntries) {
    if (!raw || typeof raw !== "object") continue;
    const entry = raw as Record<string, unknown>;
    const entryTs = parseTimestampMs(entry.timestamp ?? entry.ts);
    if (entry.type === "message" && entry.message && typeof entry.message === "object") {
      const msg = entry.message as Record<string, unknown>;
      const msgTs = parseTimestampMs(msg.timestamp ?? msg.ts) ?? entryTs;
      result.push({ message: msg, ts: msgTs });
    } else if (typeof entry.role === "string") {
      result.push({ message: entry, ts: entryTs });
    }
  }
  return result;
}

function parseTimestampMs(raw: unknown): number | undefined {
  if (typeof raw === "number" && Number.isFinite(raw) && raw > 0) {
    return Math.round(raw);
  }
  if (typeof raw === "string" && raw.trim().length > 0) {
    const parsed = Date.parse(raw);
    if (Number.isFinite(parsed) && parsed > 0) {
      return parsed;
    }
  }
  return undefined;
}

function summarizeToolArgs(args: unknown): string {
  if (!args) return "";
  if (typeof args === "string") return args.slice(0, MAX_TOOL_SUMMARY_CHARS);
  if (typeof args === "object" && typeof (args as Record<string, unknown>).command === "string") {
    return ((args as Record<string, unknown>).command as string).slice(0, MAX_TOOL_SUMMARY_CHARS);
  }
  return stringifyCompact(args).slice(0, MAX_TOOL_SUMMARY_CHARS);
}

function stringifyCompact(value: unknown): string {
  if (typeof value === "string") return value;
  if (value == null) return "";
  try {
    const encoded = JSON.stringify(value);
    return encoded && encoded !== "{}" ? encoded : "";
  } catch {
    return "";
  }
}

function asNonEmptyString(value: unknown): string | undefined {
  return typeof value === "string" && value.trim().length > 0 ? value.trim() : undefined;
}
