//! 存储语义测试 — C-14 验收 #1/#2/#3 的状态层证明。

import { describe, expect, it, vi } from "vitest";
import { ConversationStore } from "@/lib/store";
import type { ImApiClient } from "@/lib/api";
import type { Conversation } from "@/lib/types";

const ENV = "11111111-1111-1111-1111-111111111111";

function conv(id: string, title = id.slice(-4)): Conversation {
  return {
    id,
    environment_id: ENV,
    kind: "group",
    metadata: { title },
    created_at: "2026-12-25T00:00:00Z",
  };
}

const A = conv("c-aaa");
const B = conv("c-bbb");
const C = conv("c-ccc");

function fakeApi(overrides: Partial<ImApiClient> = {}): ImApiClient {
  return {
    listConversations: vi.fn().mockResolvedValue({
      conversations: [A, B, C],
      has_more: false,
    }),
    listAllStarred: vi.fn().mockResolvedValue([B]),
    star: vi.fn().mockResolvedValue({ conversation_id: "x", starred: true }),
    unstar: vi.fn().mockResolvedValue({ conversation_id: "x", starred: false }),
    ...overrides,
  } as unknown as ImApiClient;
}

describe("ConversationStore", () => {
  it("load：全量列表 + 星标集合并行装载，星标专栏仅含已星标会话", async () => {
    const store = new ConversationStore(fakeApi());
    await store.load();
    const s = store.getSnapshot();
    expect(s.conversations.map((c) => c.id)).toEqual([A.id, B.id, C.id]);
    expect(s.starredView.map((c) => c.id)).toEqual([B.id]); // 仅星标
    expect(s.starredIds.has(B.id)).toBe(true); // 全量列表 ★ 标识数据源
    expect(s.starredIds.has(A.id)).toBe(false);
    expect(s.loading).toBe(false);
    expect(s.error).toBeNull();
  });

  it("toggleStar：乐观更新立即生效（不等 API），成功后保持", async () => {
    let resolveStar: (v: { conversation_id: string; starred: boolean }) => void = () => {};
    const api = fakeApi({
      star: vi.fn().mockImplementation(
        () =>
          new Promise((r) => {
            resolveStar = r;
          }),
      ),
    });
    const store = new ConversationStore(api);
    await store.load();

    const pending = store.toggleStar(A.id);
    // API 尚未返回，UI 状态已更新（验收 #2 实时响应）
    expect(store.getSnapshot().starredIds.has(A.id)).toBe(true);
    // 新星标插头部（starred_at 最新 → DESC 首位）
    expect(store.getSnapshot().starredView.map((c) => c.id)).toEqual([A.id, B.id]);
    expect(store.getSnapshot().pendingStar[A.id]).toBe(true);

    resolveStar({ conversation_id: A.id, starred: true });
    await expect(pending).resolves.toBe(true);
    expect(store.getSnapshot().starredView.map((c) => c.id)).toEqual([A.id, B.id]);
    expect(store.getSnapshot().pendingStar[A.id]).toBeUndefined();
  });

  it("toggleStar：API 失败回滚到操作前状态并给出错误", async () => {
    const api = fakeApi({ star: vi.fn().mockRejectedValue(new Error("boom")) });
    const store = new ConversationStore(api);
    await store.load();

    await expect(store.toggleStar(A.id)).resolves.toBe(false);
    const s = store.getSnapshot();
    expect(s.starredView.map((c) => c.id)).toEqual([B.id]); // 回滚
    expect(s.starredIds.has(A.id)).toBe(false);
    expect(s.error).toBe("boom");
    expect(s.pendingStar[A.id]).toBeUndefined();
  });

  it("取消星标：从星标专栏移除，全量列表保留该会话", async () => {
    const store = new ConversationStore(fakeApi());
    await store.load();
    await store.toggleStar(B.id); // B 已星标 → 取消
    const s = store.getSnapshot();
    expect(s.starredView).toEqual([]);
    expect(s.starredIds.has(B.id)).toBe(false);
    expect(s.conversations.map((c) => c.id)).toEqual([A.id, B.id, C.id]);
  });

  it("applyStarChange（WS 帧入口）：纯状态更新，不发任何请求", async () => {
    const api = fakeApi();
    const store = new ConversationStore(api);
    await store.load();
    const callsBefore =
      (api.listConversations as ReturnType<typeof vi.fn>).mock.calls.length +
      (api.listAllStarred as ReturnType<typeof vi.fn>).mock.calls.length;

    store.applyStarChange(C.id, true);
    expect(store.getSnapshot().starredView.map((c) => c.id)).toEqual([C.id, B.id]);
    store.applyStarChange(C.id, true); // 幂等
    expect(store.getSnapshot().starredView).toHaveLength(2);
    store.applyStarChange(B.id, false);
    expect(store.getSnapshot().starredView.map((c) => c.id)).toEqual([C.id]);

    const callsAfter =
      (api.listConversations as ReturnType<typeof vi.fn>).mock.calls.length +
      (api.listAllStarred as ReturnType<typeof vi.fn>).mock.calls.length;
    expect(callsAfter).toBe(callsBefore); // 无 REST 重拉、无页面刷新
  });

  it("applyStarChange：本地未知的会话 → 触发星标列表重拉补齐", async () => {
    const api = fakeApi();
    const store = new ConversationStore(api);
    await store.load();
    store.applyStarChange("c-unknown", true);
    // resyncStarred 是异步兜底
    await vi.waitFor(() => {
      expect((api.listAllStarred as ReturnType<typeof vi.fn>).mock.calls.length).toBe(2);
    });
  });

  it("loadMore：keyset 追加去重", async () => {
    const D = conv("c-ddd");
    const api = fakeApi({
      listConversations: vi
        .fn()
        .mockResolvedValueOnce({ conversations: [A], next_cursor: "cur", has_more: true })
        .mockResolvedValueOnce({ conversations: [A, D], has_more: false }),
    });
    const store = new ConversationStore(api);
    await store.load();
    await store.loadMore();
    expect(store.getSnapshot().conversations.map((c) => c.id)).toEqual([A.id, D.id]);
    expect(store.getSnapshot().hasMore).toBe(false);
  });
});
