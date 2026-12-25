//! 会话/星标状态存储 — 框架无关（纯 TS），React 侧用 useSyncExternalStore 订阅。
//!
//! C-14 验收对应的状态语义:
//! 1. 全量列表渲染星标标识：starredIds 来自 GET ?starred=true 全量拉取
//! 2. 星标/取消星标实时响应：toggleStar 乐观更新，API 失败回滚
//! 3. 星标专栏仅显示已星标会话：starredView 独立数组，保持服务端
//!    starred_at DESC 顺序（C-13 契约；新星标插入头部 = 最新 starred_at）
//! 4. WS 星标变更免刷新生效：applyStarChange 由 WS 帧直接驱动，
//!    不经过页面刷新，也不依赖 REST 重拉

import type { ImApiClient } from "./api";
import type { Conversation } from "./types";

export interface ImState {
  /** 全量会话（服务端顺序），keyset 分页累积 */
  conversations: Conversation[];
  nextCursor: string | null;
  hasMore: boolean;
  /** 星标专栏：仅星标会话，starred_at DESC（服务端顺序） */
  starredView: Conversation[];
  /** 星标 id 集合（供全量列表渲染 ★ 标识），与 starredView 同步 */
  starredIds: ReadonlySet<string>;
  /** 进行中的星标操作（convId → 目标状态），用于按钮 pending 态 */
  pendingStar: Readonly<Record<string, boolean>>;
  loading: boolean;
  error: string | null;
}

const initialState: ImState = {
  conversations: [],
  nextCursor: null,
  hasMore: false,
  starredView: [],
  starredIds: new Set<string>(),
  pendingStar: {},
  loading: false,
  error: null,
};

export class ConversationStore {
  private state: ImState = initialState;
  private listeners = new Set<() => void>();

  constructor(private api: ImApiClient) {}

  // ---- useSyncExternalStore 接口 ----
  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  getSnapshot = (): ImState => this.state;

  private set(patch: Partial<ImState>): void {
    const starredView = patch.starredView ?? this.state.starredView;
    this.state = {
      ...this.state,
      ...patch,
      starredView,
      starredIds: patch.starredView
        ? new Set(starredView.map((c) => c.id))
        : this.state.starredIds,
    };
    this.listeners.forEach((l) => l());
  }

  // ---- 列表装载 ----

  /** 首屏/重同步：并行拉全量列表第一页 + 全量星标列表 */
  async load(): Promise<void> {
    this.set({ loading: true, error: null });
    try {
      const [page, starred] = await Promise.all([
        this.api.listConversations(),
        this.api.listAllStarred(),
      ]);
      this.set({
        conversations: page.conversations,
        nextCursor: page.next_cursor ?? null,
        hasMore: page.has_more,
        starredView: starred,
        loading: false,
      });
    } catch (e) {
      this.set({ loading: false, error: errText(e) });
    }
  }

  /** 全量列表加载更多（keyset 分页） */
  async loadMore(): Promise<void> {
    if (!this.state.hasMore || this.state.loading) return;
    this.set({ loading: true, error: null });
    try {
      const page = await this.api.listConversations(this.state.nextCursor);
      const known = new Set(this.state.conversations.map((c) => c.id));
      this.set({
        conversations: [
          ...this.state.conversations,
          ...page.conversations.filter((c) => !known.has(c.id)),
        ],
        nextCursor: page.next_cursor ?? null,
        hasMore: page.has_more,
        loading: false,
      });
    } catch (e) {
      this.set({ loading: false, error: errText(e) });
    }
  }

  // ---- 星标操作 ----

  /**
   * 点击星标/取消星标：乐观更新 → API → 失败回滚。
   * 返回是否成功（UI 可据此提示）。
   */
  async toggleStar(convId: string): Promise<boolean> {
    const target = !this.state.starredIds.has(convId);
    const before = this.state.starredView;
    this.applyStarChange(convId, target);
    this.set({ pendingStar: { ...this.state.pendingStar, [convId]: target } });
    try {
      const resp = target ? await this.api.star(convId) : await this.api.unstar(convId);
      // 服务端返回的 starred 是权威值；与乐观假设不一致时以其为准
      if (resp.starred !== target) this.applyStarChange(convId, resp.starred);
      return true;
    } catch (e) {
      // 回滚到操作前的星标视图
      this.set({ starredView: before, error: errText(e) });
      return false;
    } finally {
      const pending = { ...this.state.pendingStar };
      delete pending[convId];
      this.set({ pendingStar: pending });
    }
  }

  /**
   * 应用一次星标状态变更（乐观更新 / WS `conversation_star_changed` 帧共用）。
   * 纯状态操作，不发请求、不刷新页面 —— 验收 #4 的客户端半边。
   */
  applyStarChange(convId: string, starred: boolean): void {
    const view = this.state.starredView;
    if (starred) {
      if (view.some((c) => c.id === convId)) return; // 幂等
      const conv =
        this.state.conversations.find((c) => c.id === convId) ??
        view.find((c) => c.id === convId);
      if (!conv) {
        // 本地没有该会话对象（如别的设备星标了未加载的会话）→ 重拉星标列表补齐
        void this.resyncStarred();
        return;
      }
      // 新星标 starred_at 最新 → 插头部，维持 DESC
      this.set({ starredView: [conv, ...view] });
    } else {
      if (!view.some((c) => c.id === convId)) return; // 幂等
      this.set({ starredView: view.filter((c) => c.id !== convId) });
    }
  }

  /** 仅重拉星标列表（WS 收到未知会话的星标变更 / 重连对齐时用） */
  async resyncStarred(): Promise<void> {
    try {
      const starred = await this.api.listAllStarred();
      this.set({ starredView: starred });
    } catch (e) {
      this.set({ error: errText(e) });
    }
  }

  /** WS 重连鉴权成功后的全量对齐 */
  async resync(): Promise<void> {
    await this.load();
  }

  setError(message: string | null): void {
    this.set({ error: message });
  }
}

function errText(e: unknown): string {
  return e instanceof Error ? e.message : String(e);
}
