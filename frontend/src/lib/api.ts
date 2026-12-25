//! IM REST API 客户端 — 仅覆盖 C-14 所需端点（契约见 types.ts 头注）。
//!
//! - POST /v1/auth/guest            访客登录
//! - POST /v1/auth/refresh          access token 过期续签（401 时自动一次）
//! - GET  /v1/conversations         会话列表（keyset 分页）
//! - GET  /v1/conversations?starred=true  星标列表（服务端按 starred_at DESC）
//! - POST /v1/conversations/{id}/star     星标
//! - DELETE /v1/conversations/{id}/star   取消星标

import type {
  Conversation,
  ImSession,
  ListConversationsResponse,
  StarResponse,
  TokenResponse,
} from "./types";

export class ApiError extends Error {
  constructor(
    public status: number,
    public code: string,
    message: string,
  ) {
    super(message);
    this.name = "ApiError";
  }
}

/** 星标列表全量拉取的安全上限（50/页 × 20 页 = 1000 条星标） */
const MAX_STARRED_PAGES = 20;

export class ImApiClient {
  readonly baseUrl: string;
  session: ImSession | null = null;
  /** 会话变更回调（登录/刷新/登出时触发，供 WS 客户端换 token） */
  onSessionChange: ((session: ImSession | null) => void) | null = null;

  constructor(baseUrl: string) {
    this.baseUrl = baseUrl.replace(/\/+$/, "");
  }

  setSession(session: ImSession | null): void {
    this.session = session;
    this.onSessionChange?.(session);
  }

  /** POST /v1/auth/guest — 注册访客并建立会话 */
  async guestLogin(environmentId: string, deviceFingerprint?: string): Promise<ImSession> {
    const resp = await fetch(`${this.baseUrl}/v1/auth/guest`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        environment_id: environmentId,
        ...(deviceFingerprint ? { device_fingerprint: deviceFingerprint } : {}),
      }),
    });
    const data = await this.parseJson<TokenResponse>(resp);
    const session: ImSession = {
      accessToken: data.access_token,
      refreshToken: data.refresh_token,
      userId: data.user_id,
      environmentId,
    };
    this.setSession(session);
    return session;
  }

  /** GET /v1/conversations — 当前用户会话列表（一页） */
  async listConversations(cursor?: string | null, limit = 50): Promise<ListConversationsResponse> {
    const params = new URLSearchParams({ limit: String(limit) });
    if (cursor) params.set("cursor", cursor);
    return this.request<ListConversationsResponse>(`/v1/conversations?${params}`);
  }

  /**
   * GET /v1/conversations?starred=true — 全量星标列表。
   * 服务端已按 starred_at DESC 排序（C-13 契约），客户端**保持服务端顺序**，
   * 不在前端重排。逐页拉完以得到完整星标 id 集合（供全量列表渲染星标标识）。
   */
  async listAllStarred(): Promise<Conversation[]> {
    const all: Conversation[] = [];
    let cursor: string | null = null;
    for (let page = 0; page < MAX_STARRED_PAGES; page++) {
      const params = new URLSearchParams({ starred: "true", limit: "50" });
      if (cursor) params.set("cursor", cursor);
      const resp: ListConversationsResponse = await this.request(`/v1/conversations?${params}`);
      all.push(...resp.conversations);
      if (!resp.has_more || !resp.next_cursor) break;
      cursor = resp.next_cursor;
    }
    return all;
  }

  /** POST /v1/conversations/{id}/star */
  async star(conversationId: string): Promise<StarResponse> {
    return this.request<StarResponse>(`/v1/conversations/${conversationId}/star`, { method: "POST" });
  }

  /** DELETE /v1/conversations/{id}/star */
  async unstar(conversationId: string): Promise<StarResponse> {
    return this.request<StarResponse>(`/v1/conversations/${conversationId}/star`, {
      method: "DELETE",
    });
  }

  /** 带 Bearer 鉴权的请求；401 时用 refresh_token 续签一次后重试 */
  private async request<T>(path: string, init: RequestInit = {}): Promise<T> {
    const doFetch = () => {
      const headers = new Headers(init.headers);
      if (this.session) headers.set("authorization", `Bearer ${this.session.accessToken}`);
      return fetch(`${this.baseUrl}${path}`, { ...init, headers });
    };

    let resp = await doFetch();
    if (resp.status === 401 && this.session?.refreshToken) {
      const refreshed = await this.tryRefresh();
      if (refreshed) resp = await doFetch();
    }
    return this.parseJson<T>(resp);
  }

  private async tryRefresh(): Promise<boolean> {
    if (!this.session) return false;
    try {
      const resp = await fetch(`${this.baseUrl}/v1/auth/refresh`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ refresh_token: this.session.refreshToken }),
      });
      if (!resp.ok) return false;
      const data = (await resp.json()) as TokenResponse;
      this.setSession({
        ...this.session,
        accessToken: data.access_token,
        refreshToken: data.refresh_token,
        userId: data.user_id,
      });
      return true;
    } catch {
      return false;
    }
  }

  private async parseJson<T>(resp: Response): Promise<T> {
    if (!resp.ok) {
      let code = "HTTP_ERROR";
      let message = `HTTP ${resp.status}`;
      try {
        const body = (await resp.json()) as { code?: string; error?: { code?: string; message?: string }; message?: string };
        code = body.error?.code ?? body.code ?? code;
        message = body.error?.message ?? body.message ?? message;
      } catch {
        /* 非 JSON 错误体，保留默认文案 */
      }
      throw new ApiError(resp.status, code, message);
    }
    return (await resp.json()) as T;
  }
}
