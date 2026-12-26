// WS 客户端 — aux-13 §2 连接流程: 连上后第一帧发 auth, 收到 auth_ok 才算就绪。
// conversation_starred(C-13/C-14)与 message_new 等帧统一走 onFrame 分发。

import type { ServerFrame } from "./types";

export type SocketStatus = "connecting" | "authed" | "closed" | "error";

export interface ImSocketHandlers {
  onFrame: (frame: ServerFrame) => void;
  onStatus: (status: SocketStatus) => void;
}

/** 解析服务端帧: 非法 JSON / 无 type 判别 → null(调用方记日志, 不崩) */
export function parseServerFrame(raw: string): ServerFrame | null {
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return null;
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
  const frame = value as Record<string, unknown>;
  if (typeof frame.type !== "string") return null;
  return frame as ServerFrame;
}

export class ImSocket {
  private ws: WebSocket | null = null;
  private closedByUser = false;
  private retry = 0;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;

  constructor(
    private url: string,
    private accessToken: string,
    private handlers: ImSocketHandlers,
  ) {}

  connect(): void {
    this.closedByUser = false;
    this.handlers.onStatus("connecting");
    const ws = new WebSocket(this.url);
    this.ws = ws;

    ws.onopen = () => {
      // 第一帧必须 auth(aux-13 §2.1); req_id 必填。
      ws.send(
        JSON.stringify({
          type: "auth",
          req_id: crypto.randomUUID(),
          access_token: this.accessToken,
        }),
      );
    };

    ws.onmessage = (ev) => {
      const frame = parseServerFrame(String(ev.data));
      if (!frame) return;
      if (frame.type === "auth_ok") {
        this.retry = 0;
        this.handlers.onStatus("authed");
      }
      this.handlers.onFrame(frame);
    };

    ws.onerror = () => {
      this.handlers.onStatus("error");
    };

    ws.onclose = () => {
      this.ws = null;
      if (this.closedByUser) {
        this.handlers.onStatus("closed");
        return;
      }
      // 指数退避重连(1s 起, 封顶 15s); 重连后重新 auth。
      const delay = Math.min(1000 * 2 ** this.retry, 15000);
      this.retry += 1;
      this.handlers.onStatus("connecting");
      this.reconnectTimer = setTimeout(() => this.connect(), delay);
    };
  }

  close(): void {
    this.closedByUser = true;
    if (this.reconnectTimer) clearTimeout(this.reconnectTimer);
    this.ws?.close();
  }
}
