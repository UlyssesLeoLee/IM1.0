// 星标状态的纯函数核心 — UI 与测试共用, 不依赖 React/DOM。
//
// 语义对齐服务端:
// - conversation_stars 主键 = (user_id, conversation_id): 星标是每用户私有状态;
// - conversation_starred 帧只发给操作者本人(Audience::User), 客户端仍按
//   user_id 守门 —— 纵深防御, 也保证多用户演示页不会串状态。

import type { ConversationStarredFrame } from "./types";

/** conversation_id → 当前用户是否星标 */
export type StarMap = Readonly<Record<string, boolean>>;

/**
 * 应用服务端 conversation_starred 帧(WS 实时同步的落点)。
 * 他人 user_id 的帧一律忽略; 无变化时返回原引用(避免无谓渲染)。
 */
export function applyStarFrame(
  map: StarMap,
  frame: ConversationStarredFrame,
  selfUserId: string,
): StarMap {
  if (frame.user_id !== selfUserId) return map;
  if (map[frame.conversation_id] === frame.starred) return map;
  return { ...map, [frame.conversation_id]: frame.starred };
}

/** 乐观更新 / REST 响应确认共用: 就地写入一个会话的星标态 */
export function setStar(map: StarMap, conversationId: string, starred: boolean): StarMap {
  if (map[conversationId] === starred) return map;
  return { ...map, [conversationId]: starred };
}

/** 当前用户星标的会话 id 列表(「已星标」tab 的数据源) */
export function starredIds(map: StarMap): string[] {
  return Object.keys(map).filter((id) => map[id]);
}

/** 用 GET /v1/conversations?starred=true 的服务端真值重建 StarMap */
export function starMapFromServer(ids: readonly string[]): StarMap {
  const map: Record<string, boolean> = {};
  for (const id of ids) map[id] = true;
  return map;
}
