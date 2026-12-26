"use client";

// IM1.0 演示主页 — C-14 会话星标入口 + C-13 WS 实时同步。
// 演示路径: 登录游客 → 准备 DM → 点 ★ 星标/取消 → 观察:
//   1) 徽标即时翻转(乐观更新 + REST 确认);
//   2) WS 日志收到 conversation_starred 帧(服务端 Audience::User 推送);
//   3) 「第二设备」开关: 同一用户第二条 WS 连接同步收到帧(多端同步);
//   4) 「已星标」tab 与 GET /v1/conversations?starred=true 对齐。

import { useCallback, useEffect, useRef, useState } from "react";
import * as api from "@/lib/api";
import {
  applyStarFrame,
  setStar,
  starMapFromServer,
  starredIds,
  type StarMap,
} from "@/lib/starState";
import { ImSocket, type SocketStatus } from "@/lib/ws";
import {
  isConversationStarredFrame,
  type Conversation,
  type ServerFrame,
  type TokenResponse,
  type WireMessage,
} from "@/lib/types";

const ENV_ID =
  process.env.NEXT_PUBLIC_IM_ENVIRONMENT_ID ?? "11111111-1111-4111-8111-111111111111";
const WS_URL = process.env.NEXT_PUBLIC_IM_WS_URL ?? "ws://127.0.0.1:8080/v1/ws";

interface LogLine {
  id: number;
  text: string;
  cls: "" | "star" | "err";
}

const short = (id: string) => id.slice(0, 8);

function convTitle(c: Conversation): string {
  const t = c.metadata?.title;
  return typeof t === "string" && t ? t : `${c.kind} ${short(c.id)}`;
}

export default function Home() {
  const [session, setSession] = useState<TokenResponse | null>(null);
  const [convs, setConvs] = useState<Conversation[]>([]);
  const [stars, setStars] = useState<StarMap>({});
  const [tab, setTab] = useState<"all" | "starred">("all");
  const [selected, setSelected] = useState<string | null>(null);
  const [messages, setMessages] = useState<WireMessage[]>([]);
  const [status, setStatus] = useState<SocketStatus>("closed");
  const [log, setLog] = useState<LogLine[]>([]);
  const [device2On, setDevice2On] = useState(false);
  const [device2Stars, setDevice2Stars] = useState(0);
  const [busy, setBusy] = useState(false);
  const [draft, setDraft] = useState("");

  const socketRef = useRef<ImSocket | null>(null);
  const device2Ref = useRef<ImSocket | null>(null);
  const selectedRef = useRef<string | null>(null);
  const logId = useRef(0);
  selectedRef.current = selected;

  const pushLog = useCallback((text: string, cls: LogLine["cls"] = "") => {
    logId.current += 1;
    const line = { id: logId.current, text: `${new Date().toLocaleTimeString()} ${text}`, cls };
    setLog((prev) => [...prev.slice(-199), line]);
  }, []);

  const refreshConvs = useCallback(
    async (token: string) => {
      const [all, starred] = await Promise.all([
        api.listConversations(token, { limit: 100 }),
        api.listConversations(token, { starred: true, limit: 100 }),
      ]);
      setConvs(all.conversations);
      setStars(starMapFromServer(starred.conversations.map((c) => c.id)));
    },
    [],
  );

  const handleFrame = useCallback(
    (frame: ServerFrame, selfUserId: string, device: string) => {
      if (frame.type === "auth_ok") {
        pushLog(`[${device}] auth_ok — WS 就绪`);
        return;
      }
      if (isConversationStarredFrame(frame)) {
        pushLog(
          `[${device}] conversation_starred: ${frame.starred ? "★ 星标" : "☆ 取消"} ` +
            `conv=${short(frame.conversation_id)} user=${short(frame.user_id)}`,
          "star",
        );
        if (device === "设备1") {
          setStars((m) => applyStarFrame(m, frame, selfUserId));
        } else {
          setDevice2Stars((n) => n + 1);
        }
        return;
      }
      if (frame.type === "message_new") {
        const msg = frame.message as WireMessage | undefined;
        if (msg && msg.conversation_id === selectedRef.current) {
          setMessages((prev) =>
            prev.some((m) => m.id === msg.id) ? prev : [...prev, msg],
          );
        }
        pushLog(`[${device}] message_new conv=${short(String(frame.conversation_id ?? ""))}`);
        return;
      }
      pushLog(`[${device}] ${frame.type}`);
    },
    [pushLog],
  );

  const login = useCallback(async () => {
    setBusy(true);
    try {
      const s = await api.guestLogin(ENV_ID);
      setSession(s);
      pushLog(`登录游客 user=${short(s.user_id)} env=${short(ENV_ID)}`);
      socketRef.current?.close();
      const sock = new ImSocket(WS_URL, s.access_token, {
        onFrame: (f) => handleFrame(f, s.user_id, "设备1"),
        onStatus: setStatus,
      });
      socketRef.current = sock;
      sock.connect();
      await refreshConvs(s.access_token);
    } catch (e) {
      pushLog(`登录失败: ${(e as Error).message}`, "err");
    } finally {
      setBusy(false);
    }
  }, [handleFrame, pushLog, refreshConvs]);

  const prepareDm = useCallback(async () => {
    if (!session) return;
    setBusy(true);
    try {
      const peer = await api.guestLogin(ENV_ID);
      const conv = await api.createConversation(session.access_token, {
        kind: "dm",
        member_user_ids: [peer.user_id],
        metadata: { title: `演示 DM (${short(peer.user_id)})` },
      });
      await api.sendTextMessage(session.access_token, conv.id, "你好! 这是星标演示会话。");
      pushLog(`创建 DM conv=${short(conv.id)} peer=${short(peer.user_id)}`);
      await refreshConvs(session.access_token);
      setSelected(conv.id);
      const hist = await api.listMessages(session.access_token, conv.id);
      setMessages(hist.messages);
    } catch (e) {
      pushLog(`准备 DM 失败: ${(e as Error).message}`, "err");
    } finally {
      setBusy(false);
    }
  }, [session, pushLog, refreshConvs]);

  const toggleStar = useCallback(
    async (conv: Conversation) => {
      if (!session) return;
      const next = !stars[conv.id];
      setStars((m) => setStar(m, conv.id, next)); // 乐观更新
      try {
        const resp = next
          ? await api.starConversation(session.access_token, conv.id)
          : await api.unstarConversation(session.access_token, conv.id);
        setStars((m) => setStar(m, conv.id, resp.starred)); // REST 真值确认
        pushLog(`REST ${next ? "POST" : "DELETE"} /star → starred=${resp.starred}`);
      } catch (e) {
        setStars((m) => setStar(m, conv.id, !next)); // 回滚
        pushLog(`星标请求失败(已回滚): ${(e as Error).message}`, "err");
      }
    },
    [session, stars, pushLog],
  );

  const selectConv = useCallback(
    async (id: string) => {
      setSelected(id);
      if (!session) return;
      try {
        const hist = await api.listMessages(session.access_token, id);
        setMessages(hist.messages);
      } catch (e) {
        pushLog(`拉消息失败: ${(e as Error).message}`, "err");
      }
    },
    [session, pushLog],
  );

  const send = useCallback(async () => {
    if (!session || !selected || !draft.trim()) return;
    const text = draft.trim();
    setDraft("");
    try {
      const msg = await api.sendTextMessage(session.access_token, selected, text);
      setMessages((prev) => (prev.some((m) => m.id === msg.id) ? prev : [...prev, msg]));
    } catch (e) {
      pushLog(`发送失败: ${(e as Error).message}`, "err");
    }
  }, [session, selected, draft, pushLog]);

  const toggleDevice2 = useCallback(() => {
    if (!session) return;
    if (device2Ref.current) {
      device2Ref.current.close();
      device2Ref.current = null;
      setDevice2On(false);
      pushLog("[设备2] 已断开");
      return;
    }
    setDevice2Stars(0);
    const sock = new ImSocket(WS_URL, session.access_token, {
      onFrame: (f) => handleFrame(f, session.user_id, "设备2"),
      onStatus: (s) => pushLog(`[设备2] 状态: ${s}`),
    });
    device2Ref.current = sock;
    sock.connect();
    setDevice2On(true);
  }, [session, handleFrame, pushLog]);

  useEffect(() => {
    return () => {
      socketRef.current?.close();
      device2Ref.current?.close();
    };
  }, []);

  const visible = tab === "all" ? convs : convs.filter((c) => stars[c.id]);
  const selectedConv = convs.find((c) => c.id === selected) ?? null;

  return (
    <main>
      <h1>IM1.0 演示 — 会话星标(C-14)+ WS 实时同步(C-13)</h1>
      <p className="sub">
        星标是每用户私有状态: conversation_starred 帧只投递给操作者本人的已鉴权连接
        (Audience::User), 同会话其他成员收不到。
      </p>

      <div className="toolbar">
        {!session ? (
          <button className="primary" onClick={login} disabled={busy}>
            登录演示游客
          </button>
        ) : (
          <>
            <button onClick={prepareDm} disabled={busy}>
              准备 DM 会话
            </button>
            <button
              onClick={() => session && refreshConvs(session.access_token).catch((e) => pushLog(`刷新失败: ${(e as Error).message}`, "err"))}
            >
              刷新列表
            </button>
            <button onClick={toggleDevice2}>
              {device2On ? "断开第二设备" : "连接第二设备(多端同步)"}
            </button>
            <span className={`status ${status}`}>WS: {status}</span>
            <span className="conv-kind">user={short(session.user_id)}</span>
            {device2On && <span className="conv-kind">设备2 收到星标帧: {device2Stars}</span>}
          </>
        )}
      </div>

      <div className="grid">
        <section className="panel">
          <div className="tabs">
            <button className={tab === "all" ? "active" : ""} onClick={() => setTab("all")}>
              全部 ({convs.length})
            </button>
            <button className={tab === "starred" ? "active" : ""} onClick={() => setTab("starred")}>
              已星标 ({starredIds(stars).length})
            </button>
          </div>
          {visible.length === 0 && (
            <div className="empty">
              {session ? "暂无会话 — 点「准备 DM 会话」" : "先登录"}
            </div>
          )}
          {visible.map((c) => (
            <div
              key={c.id}
              className={`conv-row ${selected === c.id ? "selected" : ""}`}
              onClick={() => selectConv(c.id)}
            >
              <button
                className={`star-btn ${stars[c.id] ? "on" : ""}`}
                title={stars[c.id] ? "取消星标" : "星标"}
                onClick={(e) => {
                  e.stopPropagation();
                  toggleStar(c);
                }}
              >
                {stars[c.id] ? "★" : "☆"}
              </button>
              <span className="conv-title">
                {convTitle(c)} {stars[c.id] && <span className="badge">已星标</span>}
              </span>
              <span className="conv-kind">{c.kind}</span>
            </div>
          ))}
        </section>

        <section className="panel">
          <h2>{selectedConv ? convTitle(selectedConv) : "消息"}</h2>
          <div className="messages">
            {!selected && <div className="empty">选择左侧会话查看消息</div>}
            {selected && messages.length === 0 && <div className="empty">暂无消息</div>}
            {messages.map((m) => (
              <div className="msg" key={m.id}>
                <span className="who">
                  {m.sender_id === session?.user_id ? "我" : short(m.sender_id ?? "system")}
                </span>
                {String(m.content?.text ?? `[${m.kind}]`)}
                <span className="seq">#{m.sequence}</span>
              </div>
            ))}
          </div>
          <div className="send-row">
            <input
              value={draft}
              placeholder={selected ? "输入消息…" : "先选择会话"}
              disabled={!selected}
              onChange={(e) => setDraft(e.target.value)}
              onKeyDown={(e) => e.key === "Enter" && send()}
            />
            <button className="primary" onClick={send} disabled={!selected || !draft.trim()}>
              发送
            </button>
          </div>
        </section>
      </div>

      <section className="panel log">
        <h2>WS / REST 事件日志</h2>
        {log.length === 0 && <div className="empty">事件将显示在这里</div>}
        {log.map((l) => (
          <div key={l.id} className={`log-line ${l.cls}`}>
            {l.text}
          </div>
        ))}
      </section>
    </main>
  );
}
