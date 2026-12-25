import crypto from "node:crypto";
import http from "node:http";
import type net from "node:net";

export interface LoopbackWSOptions {
  url: string;
  headers?: Record<string, string>;
  connectTimeoutMs?: number;
  onOpen?: () => void;
  onMessage?: (text: string) => void;
  onClose?: (code: number, reason: string) => void;
  onError?: (err: Error) => void;
}

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1", "[::1]"]);

/**
 * Minimal zero-dependency RFC 6455 WebSocket client strictly restricted to loopback
 * addresses (127.0.0.1 / localhost / ::1), supporting custom HTTP auth headers
 * (`X-Pipi-Bridge-Secret`) without external npm dependencies.
 */
export class LoopbackWebSocket {
  private readonly opts: LoopbackWSOptions;
  private socket: net.Socket | null = null;
  private req: http.ClientRequest | null = null;
  private buffer: Buffer = Buffer.alloc(0);
  private fragOpcode = 0;
  private fragChunks: Buffer[] = [];
  private closed = false;
  private opened = false;

  constructor(opts: LoopbackWSOptions) {
    this.opts = opts;
    this.connect();
  }

  public isOpen(): boolean {
    return this.opened && !this.closed && this.socket !== null && !this.socket.destroyed;
  }

  public sendText(text: string): boolean {
    if (!this.isOpen() || !this.socket) {
      return false;
    }
    try {
      const payload = Buffer.from(text, "utf8");
      const frame = encodeClientFrame(0x1, payload);
      this.socket.write(frame);
      return true;
    } catch {
      return false;
    }
  }

  public close(code = 1000, reason = ""): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    if (this.req && !this.opened) {
      try {
        this.req.destroy();
      } catch {
        // ignore
      }
      this.req = null;
    }
    if (this.socket && !this.socket.destroyed) {
      try {
        const reasonBuf = Buffer.from(reason, "utf8");
        const payload = Buffer.alloc(2 + reasonBuf.length);
        payload.writeUInt16BE(code, 0);
        reasonBuf.copy(payload, 2);
        this.socket.write(encodeClientFrame(0x8, payload));
      } catch {
        // ignore
      }
      try {
        this.socket.end();
        this.socket.destroy();
      } catch {
        // ignore
      }
    }
    this.socket = null;
    this.opened = false;
  }

  private connect(): void {
    let parsed: URL;
    try {
      parsed = new URL(this.opts.url);
    } catch {
      this.fail(new Error("invalid bridge url"));
      return;
    }

    if (parsed.protocol !== "ws:") {
      this.fail(new Error("only ws:// loopback URLs are allowed"));
      return;
    }
    if (!LOOPBACK_HOSTS.has(parsed.hostname.toLowerCase())) {
      this.fail(new Error(`non-loopback bridge host ${parsed.hostname} is forbidden`));
      return;
    }

    const wsKey = crypto.randomBytes(16).toString("base64");
    const expectedAccept = crypto
      .createHash("sha1")
      .update(`${wsKey}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
      .digest("base64");

    const port = parsed.port ? Number(parsed.port) : 80;
    const req = http.request({
      hostname: parsed.hostname,
      port,
      path: `${parsed.pathname}${parsed.search}`,
      method: "GET",
      headers: {
        ...this.opts.headers,
        Connection: "Upgrade",
        Upgrade: "websocket",
        "Sec-WebSocket-Version": "13",
        "Sec-WebSocket-Key": wsKey,
      },
      timeout: this.opts.connectTimeoutMs ?? 3000,
    });
    this.req = req;

    req.on("upgrade", (res, socket, head) => {
      this.req = null;
      if (this.closed) {
        socket.destroy();
        return;
      }
      const accept = res.headers["sec-websocket-accept"];
      if (accept !== expectedAccept) {
        socket.destroy();
        this.fail(new Error("invalid sec-websocket-accept"));
        return;
      }

      this.socket = socket;
      this.opened = true;
      socket.setNoDelay(true);
      socket.on("data", (chunk: Buffer) => this.onData(chunk));
      socket.on("error", (err: Error) => {
        if (!this.closed) {
          this.opts.onError?.(err);
        }
      });
      socket.on("close", () => {
        const wasClosed = this.closed;
        this.closed = true;
        this.opened = false;
        this.socket = null;
        if (!wasClosed) {
          this.opts.onClose?.(1006, "");
        }
      });

      this.opts.onOpen?.();
      if (head.length > 0) {
        this.onData(head);
      }
    });

    req.on("response", (res) => {
      res.resume();
      this.fail(new Error(`bridge handshake rejected with HTTP ${res.statusCode ?? 0}`));
    });

    req.on("timeout", () => {
      req.destroy();
      this.fail(new Error("bridge connect timeout"));
    });

    req.on("error", (err: Error) => {
      this.fail(err);
    });

    req.end();
  }

  private fail(err: Error): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.opened = false;
    this.req = null;
    this.socket = null;
    this.opts.onError?.(err);
    this.opts.onClose?.(1006, err.message);
  }

  private onData(chunk: Buffer): void {
    if (this.closed) {
      return;
    }
    this.buffer = this.buffer.length === 0 ? chunk : Buffer.concat([this.buffer, chunk]);
    this.drainFrames();
  }

  private drainFrames(): void {
    while (this.buffer.length >= 2) {
      const first = this.buffer[0];
      const second = this.buffer[1];
      const fin = (first & 0x80) !== 0;
      const opcode = first & 0x0f;
      const masked = (second & 0x80) !== 0;
      let payloadLen = second & 0x7f;
      let offset = 2;

      if (payloadLen === 126) {
        if (this.buffer.length < 4) return;
        payloadLen = this.buffer.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (this.buffer.length < 10) return;
        const bigLen = this.buffer.readBigUInt64BE(2);
        if (bigLen > BigInt(8 * 1024 * 1024)) {
          this.close(1009, "frame too large");
          return;
        }
        payloadLen = Number(bigLen);
        offset = 10;
      }

      const maskLen = masked ? 4 : 0;
      const totalLen = offset + maskLen + payloadLen;
      if (this.buffer.length < totalLen) {
        return;
      }

      let payload = this.buffer.subarray(offset + maskLen, totalLen);
      if (masked) {
        const maskKey = this.buffer.subarray(offset, offset + 4);
        const unmasked = Buffer.allocUnsafe(payloadLen);
        for (let i = 0; i < payloadLen; i++) {
          unmasked[i] = payload[i] ^ maskKey[i & 3];
        }
        payload = unmasked;
      } else {
        payload = Buffer.from(payload);
      }

      this.buffer = this.buffer.subarray(totalLen);
      this.handleFrame(fin, opcode, payload);
      if (this.closed) {
        return;
      }
    }
  }

  private handleFrame(fin: boolean, opcode: number, payload: Buffer): void {
    // Control frames (0x8..0xA)
    if (opcode === 0x8) {
      let code = 1000;
      let reason = "";
      if (payload.length >= 2) {
        code = payload.readUInt16BE(0);
        reason = payload.subarray(2).toString("utf8");
      }
      const wasClosed = this.closed;
      this.close(code, reason);
      if (!wasClosed) {
        this.opts.onClose?.(code, reason);
      }
      return;
    }
    if (opcode === 0x9) {
      // Ping -> Pong
      if (this.isOpen() && this.socket) {
        try {
          this.socket.write(encodeClientFrame(0xA, payload));
        } catch {
          // ignore
        }
      }
      return;
    }
    if (opcode === 0xA) {
      return; // Pong
    }

    // Data frames (text=0x1, binary=0x2, continuation=0x0)
    if (opcode !== 0x0) {
      this.fragOpcode = opcode;
      this.fragChunks = [payload];
    } else {
      this.fragChunks.push(payload);
    }

    if (fin) {
      const full = this.fragChunks.length === 1 ? this.fragChunks[0] : Buffer.concat(this.fragChunks);
      const dataOpcode = this.fragOpcode;
      this.fragOpcode = 0;
      this.fragChunks = [];
      if (dataOpcode === 0x1) {
        this.opts.onMessage?.(full.toString("utf8"));
      }
    }
  }
}

function encodeClientFrame(opcode: number, payload: Buffer): Buffer {
  const len = payload.length;
  let headerLen = 2 + 4;
  if (len >= 126 && len < 65536) {
    headerLen += 2;
  } else if (len >= 65536) {
    headerLen += 8;
  }

  const out = Buffer.allocUnsafe(headerLen + len);
  out[0] = 0x80 | (opcode & 0x0f);
  let offset = 2;
  if (len < 126) {
    out[1] = 0x80 | len;
  } else if (len < 65536) {
    out[1] = 0x80 | 126;
    out.writeUInt16BE(len, 2);
    offset = 4;
  } else {
    out[1] = 0x80 | 127;
    out.writeBigUInt64BE(BigInt(len), 2);
    offset = 10;
  }

  const mask = crypto.randomBytes(4);
  mask.copy(out, offset);
  offset += 4;

  for (let i = 0; i < len; i++) {
    out[offset + i] = payload[i] ^ mask[i & 3];
  }
  return out;
}
