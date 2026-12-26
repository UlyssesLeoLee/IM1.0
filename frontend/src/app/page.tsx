"use client";

//! C-14 星标项目客户端入口 — 主页面。
//! 验收对照:
//! 1. 会话列表渲染星标标识（★ badge，对标飞书星标）
//! 2. 星标/取消星标按钮 → POST/DELETE /v1/conversations/{id}/star，乐观实时响应
//! 3. 星标专栏：仅星标会话，保持服务端 starred_at DESC 顺序
//! 4. WS conversation_starred 帧直接驱动列表，无需刷新页面

import { useEffect, useState, useSyncExternalStore } from "react";
import { ImController } from "@/lib/controller";
import type { ImSession } from "@/lib/types";
import type { WsStatus } from "@/lib/ws";
import type { Conversation } from "@/lib/types";

// REST 默认同源（Next rewrites 代理到网关，见 next.config.mjs；网关无 CORS）。
// WS 直连网关（Next 不代理 WebSocket）。
const API_BASE = process.env.NEXT_PUBLIC_IM_API_BASE ?? "";
const WS_BASE = process.env.NEXT_PUBLIC_IM_WS_BASE ?? "ws://127.0.0.1:8080";
const DEFAULT_ENV = process.env.NEXT_PUBLIC_IM_ENVIRONMENT_ID ?? "";
const SESSION_KEY = "im.session";

function loadSavedSession(): ImSession | null {
  try {
    const raw = sessionStorage.getItem(SESSION_KEY);
    return raw ? (JSON.parse(raw) as ImSession) : null;
  } catch {
    return null;
  }
}

function convTitle(c: Conversation): string {
  const title = c.metadata?.title;
  if (typeof title === "string" && title) return title;
  return c.kind === "dm" ? `私聊 · ${c.id.slice(0, 8)}` : `会话 · ${c.id.slice(0, 8)}`;
}

export default function Page() {
  const [controller] = useState(() => new ImController(API_BASE, WS_BASE));
  const state = useSyncExternalStore(
    controller.store.subscribe,
    controller.store.getSnapshot,
    controller.store.getSnapshot,
  );
  const [session, setSession] = useState<ImSession | null>(null);
  const [wsStatus, setWsStatus] = useState<WsStatus>("idle");
  const [tab, setTab] = useState<"all" | "starred">("all");
  const [envId, setEnvId] = useState(DEFAULT_ENV);
  const [busy, setBusy] = useState(false);
  const [loginError, setLoginError] = useState<string | null>(null);

  useEffect(() => {
    controller.onWsStatus = setWsStatus;
    const saved = loadSavedSession();
    if (saved) {
      setSession(saved);
      void controller.resume(saved);
    }
    return () => {
      controller.onWsStatus = null;
      controller.ws?.close();
    };
  }, [controller]);

  async function handleLogin() {
    setBusy(true);
    setLoginError(null);
    try {
      const s = await controller.login(envId.trim());
      sessionStorage.setItem(SESSION_KEY, JSON.stringify(s));
      setSession(s);
    } catch (e) {
      setLoginError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  function handleLogout() {
    controller.logout();
    sessionStorage.removeItem(SESSION_KEY);
    setSession(null);
    setWsStatus("idle");
  }

  if (!session) {
    return (
      <main className="shell">
        <div className="panel">
          <h1>IM1.0 · 星标会话</h1>
          <p className="sub">WBS C-14 客户端入口 — 访客登录（POST /v1/auth/guest）</p>
          {loginError && <div className="error">{loginError}</div>}
          <div className="login-form">
            <input
              value={envId}
              onChange={(e) => setEnvId(e.target.value)}
              placeholder="environment_id (UUID)"
              aria-label="environment_id"
            />
            <button className="primary" onClick={handleLogin} disabled={busy || !envId.trim()}>
              {busy ? "登录中…" : "进入"}
            </button>
          </div>
          <p className="sub" style={{ marginTop: 12 }}>
            API: {API_BASE || "同源代理"} / WS: {WS_BASE}（NEXT_PUBLIC_IM_API_BASE / NEXT_PUBLIC_IM_WS_BASE 可配）
          </p>
        </div>
      </main>
    );
  }

  const rows = tab === "all" ? state.conversations : state.starredView;

  return (
    <main className="shell">
      <div className="panel">
        <div className="toolbar">
          <div className="tabs">
            <button
              className={`tab ${tab === "all" ? "active" : ""}`}
              onClick={() => setTab("all")}
            >
              全部会话
            </button>
            <button
              className={`tab ${tab === "starred" ? "active" : ""}`}
              onClick={() => setTab("starred")}
            >
              ★ 星标专栏（{state.starredView.length}）
            </button>
          </div>
          <div>
            <span className={`conn ${wsStatus}`}>
              <span className="dot" />
              {wsStatus === "authed" ? "实时已连接" : wsStatus === "reconnecting" ? "重连中…" : wsStatus}
            </span>
            <button style={{ marginLeft: 10 }} onClick={handleLogout}>
              退出
            </button>
          </div>
        </div>

        <p className="user-chip">
          用户 {session.userId.slice(0, 8)}… · 环境 {session.environmentId.slice(0, 8)}…
        </p>

        {state.error && <div className="error">{state.error}</div>}

        {state.loading && rows.length === 0 ? (
          <div className="empty">加载中…</div>
        ) : rows.length === 0 ? (
          <div className="empty">
            {tab === "starred" ? "还没有星标会话 — 在「全部会话」里点 ☆ 加星标" : "暂无会话"}
          </div>
        ) : (
          <ul className="conv-list">
            {rows.map((c) => {
              const starred = state.starredIds.has(c.id);
              const pending = c.id in state.pendingStar;
              return (
                <li className="conv-row" key={c.id}>
                  <div className="conv-main">
                    <div className="conv-title">
                      {convTitle(c)}
                      {starred && (
                        <span className="star-badge" title="已星标" aria-label="已星标">
                          ★
                        </span>
                      )}
                    </div>
                    <div className="conv-meta">
                      {c.kind} · {new Date(c.created_at).toLocaleString()}
                    </div>
                  </div>
                  <button
                    className={`star-btn ${starred ? "starred" : ""}`}
                    disabled={pending}
                    aria-label={starred ? "取消星标" : "星标"}
                    title={starred ? "取消星标" : "星标"}
                    onClick={() => void controller.store.toggleStar(c.id)}
                  >
                    {pending ? "…" : starred ? "★" : "☆"}
                  </button>
                </li>
              );
            })}
          </ul>
        )}

        {tab === "all" && state.hasMore && (
          <button
            className="load-more"
            disabled={state.loading}
            onClick={() => void controller.store.loadMore()}
          >
            {state.loading ? "加载中…" : "加载更多"}
          </button>
        )}
      </div>
    </main>
  );
}
