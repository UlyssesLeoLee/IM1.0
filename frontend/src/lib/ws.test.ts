import { describe, expect, it } from "vitest";
import { isConversationStarredFrame, type ServerFrame } from "./types";
import { parseServerFrame } from "./ws";

describe("parseServerFrame — 帧解析守门", () => {
  it("解析 conversation_starred 帧", () => {
    const raw = JSON.stringify({
      type: "conversation_starred",
      conversation_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      user_id: "11111111-1111-4111-8111-111111111111",
      starred: true,
    });
    const frame = parseServerFrame(raw);
    expect(frame).not.toBeNull();
    expect(frame!.type).toBe("conversation_starred");
    expect(isConversationStarredFrame(frame!)).toBe(true);
  });

  it("非法 JSON → null", () => {
    expect(parseServerFrame("{oops")).toBeNull();
  });

  it("非对象 / 数组 → null", () => {
    expect(parseServerFrame("42")).toBeNull();
    expect(parseServerFrame("[]")).toBeNull();
    expect(parseServerFrame("null")).toBeNull();
  });

  it("缺 type 判别 → null", () => {
    expect(parseServerFrame(JSON.stringify({ starred: true }))).toBeNull();
  });

  it("未知帧类型透传(前向兼容, 不崩)", () => {
    const frame = parseServerFrame(JSON.stringify({ type: "future_feature", x: 1 }));
    expect(frame).not.toBeNull();
    expect(frame!.type).toBe("future_feature");
    expect(isConversationStarredFrame(frame!)).toBe(false);
  });

  it("conversation_starred 缺字段不被误判(形状守门)", () => {
    const frame = parseServerFrame(
      JSON.stringify({ type: "conversation_starred", conversation_id: "x" }),
    ) as ServerFrame;
    expect(isConversationStarredFrame(frame)).toBe(false);
  });
});
