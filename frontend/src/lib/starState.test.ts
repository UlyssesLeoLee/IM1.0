import { describe, expect, it } from "vitest";
import {
  applyStarFrame,
  setStar,
  starMapFromServer,
  starredIds,
  type StarMap,
} from "./starState";
import type { ConversationStarredFrame } from "./types";

const SELF = "11111111-1111-4111-8111-111111111111";
const OTHER = "22222222-2222-4222-8222-222222222222";
const CONV_A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const CONV_B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";

function frame(
  conversationId: string,
  userId: string,
  starred: boolean,
): ConversationStarredFrame {
  return { type: "conversation_starred", conversation_id: conversationId, user_id: userId, starred };
}

describe("applyStarFrame — WS conversation_starred 实时同步", () => {
  it("本人 star 帧点亮徽标", () => {
    const map = applyStarFrame({}, frame(CONV_A, SELF, true), SELF);
    expect(map[CONV_A]).toBe(true);
  });

  it("本人 unstar 帧熄灭徽标", () => {
    const before: StarMap = { [CONV_A]: true };
    const map = applyStarFrame(before, frame(CONV_A, SELF, false), SELF);
    expect(map[CONV_A]).toBe(false);
  });

  it("他人 user_id 的帧被忽略(星标是每用户私有状态)", () => {
    const before: StarMap = { [CONV_A]: true };
    const map = applyStarFrame(before, frame(CONV_A, OTHER, false), SELF);
    expect(map).toBe(before); // 原引用, 无渲染
  });

  it("重复帧(状态未变)返回原引用", () => {
    const before: StarMap = { [CONV_A]: true };
    expect(applyStarFrame(before, frame(CONV_A, SELF, true), SELF)).toBe(before);
  });

  it("连续 star→unstar 收敛到最终态(多设备乱序场景的最后一帧生效)", () => {
    let map: StarMap = {};
    map = applyStarFrame(map, frame(CONV_A, SELF, true), SELF);
    map = applyStarFrame(map, frame(CONV_A, SELF, false), SELF);
    expect(map[CONV_A]).toBe(false);
  });
});

describe("setStar — 乐观更新与 REST 确认", () => {
  it("写入新状态", () => {
    expect(setStar({}, CONV_A, true)[CONV_A]).toBe(true);
  });

  it("同值返回原引用", () => {
    const before: StarMap = { [CONV_A]: true };
    expect(setStar(before, CONV_A, true)).toBe(before);
  });

  it("REST 失败回滚: setStar 反向写回", () => {
    const optimistic = setStar({}, CONV_A, true);
    const rolledBack = setStar(optimistic, CONV_A, false);
    expect(rolledBack[CONV_A]).toBe(false);
  });
});

describe("starredIds / starMapFromServer — 已星标 tab", () => {
  it("只列出 starred=true 的会话", () => {
    const map: StarMap = { [CONV_A]: true, [CONV_B]: false };
    expect(starredIds(map)).toEqual([CONV_A]);
  });

  it("服务端 starred=true 列表重建 StarMap", () => {
    const map = starMapFromServer([CONV_A, CONV_B]);
    expect(starredIds(map).sort()).toEqual([CONV_A, CONV_B].sort());
  });

  it("空列表 → 空 tab", () => {
    expect(starredIds(starMapFromServer([]))).toEqual([]);
  });
});
