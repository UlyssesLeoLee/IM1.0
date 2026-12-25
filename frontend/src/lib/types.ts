//! IM1.0 Web 客户端 wire 类型 — 与后端契约逐字段对齐。
//!
//! 契约来源（不凭空造字段）:
//! - `crates/im-gateway/src/http/conversations.rs` — ConversationResponse /
//!   ListConversationsResponse / star/unstar 响应
//! - `crates/im-gateway/src/http/auth_handlers.rs` — TokenResponse (guest)
//! - `crates/im-protocol/src/ws_frames.rs` — ClientFrame / ServerFrame
//!
//! ⚠ `conversation_star_changed` 帧：C-13 后端验收允许 WS 推送为桩，
//! `ServerFrame` 目前**没有**星标变体（见 ws_frames.rs 枚举）。本客户端按
//! 下列形状预先实装接收分支（与 message_edited 等帧同样的
//! `conversation_id` 必填单态惯例），服务端接线后无需改客户端即可生效。
//! 在服务端推送落地前，实时性由「乐观更新 + WS 重连/事件后重拉」保证。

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
 * 星标状态变更帧（预期 wire 形状，服务端 C-13 桩接线后发送）。
 * 星标是 per-user 状态，帧带 user_id 以便多端场景区分是谁的星标。
 */
export interface ConversationStarChangedFrame {
  type: "conversation_star_changed";
  conversation_id: string;
  user_id: string;
  starred: boolean;
}

/** 服务端帧（本客户端关心的子集；未知类型原样透传） */
export type ImServerFrame =
  | ConversationStarChangedFrame
  | { type: "auth_ok"; req_id?: string | null }
  | { type: "pong"; ts: number }
  | { type: "message_new"; message: { conversation_id?: string } & Record<string, unknown> }
  | { type: string; [key: string]: unknown };
