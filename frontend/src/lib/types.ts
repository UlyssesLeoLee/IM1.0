// IM1.0 wire 类型 — 与 crates/im-protocol / im-gateway HTTP DTO 对齐。
// 只声明演示用得到的字段; 服务端 additionalProperties=true, 多余字段忽略。

/** POST /v1/auth/guest 响应 (auth_handlers::TokenResponse) */
export interface TokenResponse {
  access_token: string;
  refresh_token: string;
  user_id: string;
  expires_in: number;
  device_session_id: string;
}

/** GET /v1/conversations 条目 (conversations::ConversationResponse) */
export interface Conversation {
  id: string;
  environment_id: string;
  kind: "dm" | "group" | "channel" | "broadcast";
  metadata: Record<string, unknown>;
  created_at: string;
}

export interface ListConversationsResponse {
  conversations: Conversation[];
  next_cursor?: string;
  has_more: boolean;
}

/** POST/DELETE /v1/conversations/{id}/star 响应 */
export interface StarResponse {
  conversation_id: string;
  starred: boolean;
}

/** WS message_new 帧携带的 WireMessage(演示只读这些字段) */
export interface WireMessage {
  id: string;
  conversation_id: string;
  sequence: number;
  sender_id: string | null;
  kind: string;
  content: { text?: string } & Record<string, unknown>;
  state: string;
  created_at: string;
}

/**
 * C-13/C-14 实现扩展帧: 会话星标状态变更。
 * 服务端按 Audience::User 只投递给 user_id 本人的已鉴权连接。
 */
export type ConversationStarredFrame = {
  type: "conversation_starred";
  conversation_id: string;
  user_id: string;
  starred: boolean;
  // 与 ServerFrame 的索引签名兼容(additionalProperties=true, 未知字段透传)
  [key: string]: unknown;
};

/** 通用服务端帧: type 判别 + 任意载荷(未知帧透传给日志, 不崩) */
export type ServerFrame = { type: string } & Record<string, unknown>;

export function isConversationStarredFrame(
  frame: ServerFrame,
): frame is ConversationStarredFrame {
  return (
    frame.type === "conversation_starred" &&
    typeof frame.conversation_id === "string" &&
    typeof frame.user_id === "string" &&
    typeof frame.starred === "boolean"
  );
}
