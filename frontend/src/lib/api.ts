// REST 客户端 — 全部走 Next rewrites 的同源 /api/v1(见 next.config.mjs)。
// 错误体形状: { code, message, ... } (im-gateway error_response)。

import type {
  Conversation,
  ListConversationsResponse,
  StarResponse,
  TokenResponse,
  WireMessage,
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

const BASE = "/api/v1";

async function request<T>(
  path: string,
  opts: { method?: string; token?: string; body?: unknown } = {},
): Promise<T> {
  const headers: Record<string, string> = {};
  if (opts.token) headers.Authorization = `Bearer ${opts.token}`;
  if (opts.body !== undefined) headers["Content-Type"] = "application/json";
  const res = await fetch(`${BASE}${path}`, {
    method: opts.method ?? "GET",
    headers,
    body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
  });
  if (!res.ok) {
    let code = "HTTP_ERROR";
    let message = `${res.status} ${res.statusText}`;
    try {
      const body = (await res.json()) as { code?: string; message?: string };
      if (body.code) code = body.code;
      if (body.message) message = body.message;
    } catch {
      // 非 JSON 错误体: 保留状态行
    }
    throw new ApiError(res.status, code, message);
  }
  return (await res.json()) as T;
}

/** C-4 游客注册: 演示登录入口(无需密码) */
export function guestLogin(environmentId: string): Promise<TokenResponse> {
  return request<TokenResponse>("/auth/guest", {
    method: "POST",
    body: { environment_id: environmentId },
  });
}

/** C-8 会话列表; starred=true 即 C-13 的已星标过滤 */
export function listConversations(
  token: string,
  opts: { starred?: boolean; cursor?: string; limit?: number } = {},
): Promise<ListConversationsResponse> {
  const params = new URLSearchParams();
  if (opts.starred !== undefined) params.set("starred", String(opts.starred));
  if (opts.cursor) params.set("cursor", opts.cursor);
  if (opts.limit !== undefined) params.set("limit", String(opts.limit));
  const qs = params.toString();
  return request<ListConversationsResponse>(
    `/conversations${qs ? `?${qs}` : ""}`,
    { token },
  );
}

/** C-13 星标(幂等) */
export function starConversation(token: string, id: string): Promise<StarResponse> {
  return request<StarResponse>(`/conversations/${id}/star`, {
    method: "POST",
    token,
  });
}

/** C-13 取消星标(幂等) */
export function unstarConversation(token: string, id: string): Promise<StarResponse> {
  return request<StarResponse>(`/conversations/${id}/star`, {
    method: "DELETE",
    token,
  });
}

/** C-8 创建会话(游客仅 dm, per P1-5) */
export function createConversation(
  token: string,
  body: { kind: "dm" | "group"; member_user_ids: string[]; metadata?: Record<string, unknown> },
): Promise<Conversation> {
  return request<Conversation>("/conversations", { method: "POST", token, body });
}

/** C-9 发文本消息 */
export function sendTextMessage(
  token: string,
  conversationId: string,
  text: string,
): Promise<WireMessage> {
  return request<WireMessage>(`/conversations/${conversationId}/messages`, {
    method: "POST",
    token,
    body: {
      kind: "text",
      content: { text },
      idempotency_key: crypto.randomUUID(),
    },
  });
}

/** C-9 拉历史消息 */
export function listMessages(
  token: string,
  conversationId: string,
): Promise<{ messages: WireMessage[]; has_more: boolean; next_after_sequence: number }> {
  return request(`/conversations/${conversationId}/messages`, { token });
}
