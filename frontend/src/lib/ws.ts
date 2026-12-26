//! IM WebSocket 客户端 — /v1/ws（契约: docs/api/QUICKSTART.md §0/§3,
//! crates/im-protocol/src/ws_frames.rs）。
//!
//! - 建连后首帧 `{"type":"auth","req_id":…,"access_token":…}`，等 `auth_ok`
//! - 每 30s 发 `ping`（服务端 60s 无帧强制关闭，C-12 已实装）
//! - 断线指数退避重连，重连鉴权成功后回调 onAuthed(isReconnect=true)，
//!   供上层重拉列表对齐状态（WS 星标推送落地前的兜底同步）
//! - 使用全局 WebSocket（浏览器与 Node ≥ 22 均内置），测试对真实 ws 服务端跑

import type { ImServerFrame } from "./types";

export type WsStatus = "idle" | "connecting" | "authed" | "reconnecting" | "closed";

export interface ImWsClientOptions {
  /** ws://host/v1/ws 完整 URL */
  url: string;
  accessToken: string;
  onFrame?: (frame: ImServerFrame) => void;
  /** 鉴权成功；isReconnect=true 表示断线重连后的再次鉴权 */
  onAuthed?: (isReconnect: boolean) => void;
  onStatus?: (status: WsStatus) => void;
  /** 心跳间隔，默认 30s（测试可调小） */
  pingIntervalMs?: number;
  /** 重连退避基数，默认 1s（测试可调小） */
  reconnectBaseMs?: number;
  /** 重连退避上限，默认 30s */
  reconnectMaxMs?: number;
}

function randomId(): string {
  // req_id 契约要求 UUID；crypto.randomUUID 浏览器/Node 均内置
  return typeof crypto !== "undefined" && "randomUUID" in crypto
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

export class ImWsClient {
  private ws: WebSocket | null = null;
  private pingTimer: ReturnType<typeof setInterval> | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private attempts = 0;
  private closedByUser = false;
  private everAuthed = false;
  private status: WsStatus = "idle";
  private opts: ImWsClientOptions;

  constructor(opts: ImWsClientOptions) {
    this.opts = opts;
  }

  getStatus(): WsStatus {
    return this.status;
  }

  /** 更新 token（会话刷新后调用；下次重连生效，不断当前连接） */
  updateAccessToken(token: string): void {
    this.opts.accessToken = token;
  }

  connect(): void {
    this.closedByUser = false;
    this.openSocket();
  }

  close(): void {
    this.closedByUser = true;
    this.clearTimers();
    this.ws?.close();
    this.ws = null;
    this.setStatus("closed");
  }

  private setStatus(s: WsStatus): void {
    this.status = s;
    this.opts.onStatus?.(s);
  }

  private clearTimers(): void {
    if (this.pingTimer) clearInterval(this.pingTimer);
    if (this.reconnectTimer) clearTimeout(this.reconnectTimer);
    this.pingTimer = null;
    this.reconnectTimer = null;
  }

  private openSocket(): void {
    this.setStatus(this.everAuthed ? "reconnecting" : "connecting");
    const ws = new WebSocket(this.opts.url);
    this.ws = ws;

    ws.onopen = () => {
      ws.send(
        JSON.stringify({
          type: "auth",
          req_id: randomId(),
          access_token: this.opts.accessToken,
        }),
      );
    };

    ws.onmessage = (ev: MessageEvent) => {
      let frame: ImServerFrame;
      try {
        frame = JSON.parse(String(ev.data)) as ImServerFrame;
      } catch {
        return; // 非 JSON 帧忽略
      }
      if (frame.type === "auth_ok") {
        const isReconnect = this.everAuthed;
        this.everAuthed = true;
        this.attempts = 0;
        this.setStatus("authed");
        this.startPing();
        this.opts.onAuthed?.(isReconnect);
        return;
      }
      this.opts.onFrame?.(frame);
    };

    ws.onclose = () => {
      if (this.ws !== ws) return; // 已被替换的旧 socket
      this.clearTimers();
      this.ws = null;
      if (!this.closedByUser) this.scheduleReconnect();
    };

    ws.onerror = () => {
      /* onclose 会随后触发，重连在那里统一处理 */
    };
  }

  private startPing(): void {
    if (this.pingTimer) clearInterval(this.pingTimer);
    const interval = this.opts.pingIntervalMs ?? 30_000;
    this.pingTimer = setInterval(() => {
      if (this.ws?.readyState === WebSocket.OPEN) {
        this.ws.send(JSON.stringify({ type: "ping", ts: Date.now() }));
      }
    }, interval);
  }

  private scheduleReconnect(): void {
    this.setStatus("reconnecting");
    const base = this.opts.reconnectBaseMs ?? 1_000;
    const max = this.opts.reconnectMaxMs ?? 30_000;
    const delay = Math.min(max, base * 2 ** this.attempts);
    this.attempts += 1;
    this.reconnectTimer = setTimeout(() => this.openSocket(), delay);
  }
}

/** http(s) API base → ws(s) /v1/ws URL */
export function wsUrlFromBase(apiBase: string): string {
  const trimmed = apiBase.replace(/\/+$/, "");
  const wsBase = trimmed.replace(/^http/, "ws");
  return `${wsBase}/v1/ws`;
}
