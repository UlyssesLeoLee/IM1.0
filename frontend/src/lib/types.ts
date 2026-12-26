//! IM1.0 Web 客户端 wire 类型 — 与后端契约逐字段对齐。
//!
//! 契约来源（不凭空造字段）:
//! - `crates/im-gateway/src/http/conversations.rs` — ConversationResponse /
//!   ListConversationsResponse / star/unstar 响应
//! - `crates/im-gateway/src/http/auth_handlers.rs` — TokenResponse (guest)
//! - `crates/im-protocol/src/ws_frames.rs` — ClientFrame / ServerFrame
//!
//! `conversation_starred` 帧：C-13 WS 推送已落地（ULYS-365，
//! `ServerFrame::ConversationStarred`，wire tag = snake_case `conversation_starred`）。
//! 本客户端接收分支与后端契约逐字段对齐（`conversation_id` / `user_id` /
//! `starred` 三字段必填单态，与 message_edited 等帧同惯例）。
//! 星标是用户私域：服务端只投递给星标者本人的已鉴权连接（多端同步）。

/** 会话 — GET /v1/conversations 的 ConversationResponse */
export interface Conversation {
  id: string;
  environment_id: string;
  kind: "dm" | "group" | string;
  metadata: Record<string, unknown>;
  created_at: string;
}

/** GET /v1/conversations 响应 — ListConversationsResponse */
export interface ListConversationsResponse {
  conversations: Conversation[];
  next_cursor?: string;
  has_more: boolean;
}

/** POST /v1/auth/guest 响应 — TokenResponse */
export interface TokenResponse {
  access_token: string;
  refresh_token: string;
  user_id: string;
  expires_in: number;
  device_session_id: string;
}

/** POST/DELETE /v1/conversations/{id}/star 响应 */
export interface StarResponse {
  conversation_id: string;
  starred: boolean;
}

/** 客户端登录会话（存 sessionStorage） */
export interface ImSession {
  accessToken: string;
  refreshToken: string;
  userId: string;
  environmentId: string;
}

/**
 * 星标状态变更帧（后端 `ServerFrame::ConversationStarred` 已实装，ULYS-365）。
 * 星标是 per-user 状态，帧带 user_id 以便多端场景区分是谁的星标。
 */
export interface ConversationStarredFrame {
  type: "conversation_starred";
  conversation_id: string;
  user_id: string;
  starred: boolean;
}

/** 服务端帧（本客户端关心的子集；未知类型原样透传） */
export type ImServerFrame =
  | ConversationStarredFrame
  | { type: "auth_ok"; req_id?: string | null }
  | { type: "pong"; ts: number }
  | { type: "message_new"; message: { conversation_id?: string } & Record<string, unknown> }
  | { type: string; [key: string]: unknown };
