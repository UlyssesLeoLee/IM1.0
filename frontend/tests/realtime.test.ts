//! 端到端（客户端侧）实时性测试 — C-14 验收 #4 的直接证明：
//! 真实 WebSocket 服务端推送 conversation_star_changed 帧后，
//! 星标专栏/星标标识**无需刷新页面、无需 REST 重拉**即生效。
//!
//! REST 用 mock fetch（返回后端真实 JSON 形状），WS 用真实 socket。

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocketServer, type WebSocket } from "ws";
import { ImController } from "@/lib/controller";
import type { Conversation } from "@/lib/types";

const ENV = "11111111-1111-1111-1111-111111111111";
const USER = "22222222-2222-2222-2222-222222222222";
const A: Conversation = {
  id: "c-aaa",
  environment_id: ENV,
  kind: "group",
  metadata: { title: "Alpha" },
  created_at: "2026-12-25T00:00:00Z",
};
const B: Conversation = { ...A, id: "c-bbb", metadata: { title: "Beta" } };

function jsonResponse(body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
}

let wss: WebSocketServer;
let port: number;
let serverSockets: WebSocket[] = [];
let fetchMock: ReturnType<typeof vi.fn>;
let controller: ImController | null = null;

function waitFor(cond: () => boolean, timeoutMs = 5000): Promise<void> {
  return new Promise((resolve, reject) => {
    const started = Date.now();
    const tick = () => {
      if (cond()) return resolve();
      if (Date.now() - started > timeoutMs) return reject(new Error("waitFor timeout"));
      setTimeout(tick, 10);
    };
    tick();
  });
}

beforeEach(async () => {
  serverSockets = [];
  fetchMock = vi.fn(async (url: string | URL | Request) => {
    const u = String(url);
    if (u.endsWith("/v1/auth/guest")) {
      return jsonResponse({
        access_token: "at-1",
        refresh_token: "rt-1",
        user_id: USER,
        expires_in: 900,
        device_session_id: "d-1",
      });
    }
    if (u.includes("starred=true")) {
      return jsonResponse({ conversations: [B], has_more: false });
    }
    if (u.includes("/v1/conversations")) {
      return jsonResponse({ conversations: [A, B], has_more: false });
    }
    if (u.endsWith("/star")) {
      return jsonResponse({ conversation_id: "c-aaa", starred: true });
    }
    throw new Error(`unexpected fetch: ${u}`);
  });
  vi.stubGlobal("fetch", fetchMock);

  await new Promise<void>((resolve) => {
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0 }, () => {
      const addr = wss.address();
      port = typeof addr === "object" && addr ? addr.port : 0;
      resolve();
    });
    wss.on("connection", (sock) => {
      serverSockets.push(sock);
      sock.on("message", (raw) => {
        const f = JSON.parse(String(raw));
        if (f.type === "auth") sock.send(JSON.stringify({ type: "auth_ok", req_id: f.req_id }));
        if (f.type === "ping") sock.send(JSON.stringify({ type: "pong", ts: f.ts }));
      });
    });
  });
});

afterEach(() => {
  controller?.logout();
  controller = null;
  serverSockets.forEach((s) => s.terminate());
  wss?.close();
  vi.unstubAllGlobals();
});

describe("C-14 实时星标（客户端侧端到端）", () => {
  it("WS 推送 starred=true → 星标专栏与 ★ 标识立即更新，零额外 REST 请求", async () => {
    controller = new ImController(`http://127.0.0.1:${port}`);
    await controller.login(ENV);
    await waitFor(() => controller!.ws?.getStatus() === "authed");

    // 初始：仅 B 星标
    expect(controller.store.getSnapshot().starredView.map((c) => c.id)).toEqual([B.id]);
    expect(controller.store.getSnapshot().starredIds.has(A.id)).toBe(false);
    const fetchCountBefore = fetchMock.mock.calls.length;

    // 服务端（另一设备/桩）推送 A 被星标
    serverSockets[0].send(
      JSON.stringify({
        type: "conversation_star_changed",
        conversation_id: A.id,
        user_id: USER,
        starred: true,
      }),
    );

    await waitFor(() => controller!.store.getSnapshot().starredIds.has(A.id));
    const s = controller.store.getSnapshot();
    expect(s.starredView.map((c) => c.id)).toEqual([A.id, B.id]); // 新星标居首（starred_at DESC）
    expect(fetchMock.mock.calls.length).toBe(fetchCountBefore); // 无重拉、无刷新
  });

  it("WS 推送 starred=false → 星标专栏立即移除该会话", async () => {
    controller = new ImController(`http://127.0.0.1:${port}`);
    await controller.login(ENV);
    await waitFor(() => controller!.ws?.getStatus() === "authed");

    serverSockets[0].send(
      JSON.stringify({
        type: "conversation_star_changed",
        conversation_id: B.id,
        user_id: USER,
        starred: false,
      }),
    );
    await waitFor(() => controller!.store.getSnapshot().starredView.length === 0);
    // 全量列表不受影响
    expect(controller.store.getSnapshot().conversations).toHaveLength(2);
  });

  it("别的用户的星标帧不影响本用户视图（per-user 语义）", async () => {
    controller = new ImController(`http://127.0.0.1:${port}`);
    await controller.login(ENV);
    await waitFor(() => controller!.ws?.getStatus() === "authed");

    serverSockets[0].send(
      JSON.stringify({
        type: "conversation_star_changed",
        conversation_id: A.id,
        user_id: "someone-else",
        starred: true,
      }),
    );
    await new Promise((r) => setTimeout(r, 100));
    expect(controller.store.getSnapshot().starredIds.has(A.id)).toBe(false);
  });

  it("断线重连后自动重拉对齐（错过推送的兜底）", async () => {
    controller = new ImController(`http://127.0.0.1:${port}`);
    await controller.login(ENV);
    await waitFor(() => controller!.ws?.getStatus() === "authed");
    const fetchCountBefore = fetchMock.mock.calls.length;

    serverSockets[0].terminate();
    // 重连鉴权成功 → resync 触发 REST 重拉
    await waitFor(() => fetchMock.mock.calls.length > fetchCountBefore, 8000);
    await waitFor(() => controller!.ws?.getStatus() === "authed");
  });
});
