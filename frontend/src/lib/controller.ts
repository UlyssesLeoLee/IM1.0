//! 控制器：把 REST 客户端、WS 客户端、状态存储接成一体。
//! 框架无关，可在 Node 测试里对真实 WebSocket 服务端跑（tests/realtime.test.ts）。

import { ImApiClient } from "./api";
import { ConversationStore } from "./store";
import { ImWsClient, wsUrlFromBase, type WsStatus } from "./ws";
import type { ImServerFrame, ImSession } from "./types";

export class ImController {
  readonly api: ImApiClient;
  readonly store: ConversationStore;
  ws: ImWsClient | null = null;
  onWsStatus: ((status: WsStatus) => void) | null = null;
  private readonly wsBase?: string;

  constructor(apiBase: string, wsBase?: string) {
    this.wsBase = wsBase;
    this.api = new ImApiClient(apiBase);
    this.store = new ConversationStore(this.api);
    this.api.onSessionChange = (session) => {
      if (session) this.ws?.updateAccessToken(session.accessToken);
    };
  }

  get session(): ImSession | null {
    return this.api.session;
  }

  /** 访客登录 → 装载列表 → 建 WS */
  async login(environmentId: string): Promise<ImSession> {
    const session = await this.api.guestLogin(environmentId, "im-web-demo");
    await this.store.load();
    this.connectWs();
    return session;
  }

  /** 已有会话（sessionStorage 恢复）时直接装载 + 建 WS */
  async resume(session: ImSession): Promise<void> {
    this.api.setSession(session);
    await this.store.load();
    this.connectWs();
  }

  connectWs(): void {
    const session = this.api.session;
    if (!session) return;
    this.ws?.close();
    this.ws = new ImWsClient({
      url: wsUrlFromBase(this.wsBase ?? this.api.baseUrl),
      accessToken: session.accessToken,
      onFrame: (frame) => this.handleFrame(frame),
      onAuthed: (isReconnect) => {
        // 断线期间可能错过变更 → 重连后全量对齐（免手动刷新）
        if (isReconnect) void this.store.resync();
      },
      onStatus: (s) => this.onWsStatus?.(s),
    });
    this.ws.connect();
  }

  /** WS 帧路由 — 星标变更直接驱动存储，无需刷新页面（验收 #4） */
  handleFrame(frame: ImServerFrame): void {
    if (frame.type === "conversation_starred") {
      const f = frame as Extract<ImServerFrame, { type: "conversation_starred" }>;
      // 星标是 per-user 状态：只应用自己账号的变更
      if (this.api.session && f.user_id === this.api.session.userId) {
        this.store.applyStarChange(f.conversation_id, f.starred);
      }
    }
    // 其余帧（message_new / typing / pong …）不在 C-14 范围，忽略
  }

  logout(): void {
    this.ws?.close();
    this.ws = null;
    this.api.setSession(null);
  }
}
