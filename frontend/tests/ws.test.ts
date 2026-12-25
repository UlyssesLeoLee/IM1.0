//! WS 客户端测试 — 对**真实** WebSocket 服务端（'ws' 包）跑，
//! 覆盖 auth 握手 / 帧分发 / 心跳 / 断线重连。

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocketServer, type WebSocket } from "ws";
import { ImWsClient, wsUrlFromBase } from "@/lib/ws";
import type { ImServerFrame } from "@/lib/types";

let wss: WebSocketServer;
let port: number;
let clients: ImWsClient[] = [];
let serverSockets: WebSocket[] = [];

function startServer(onConnection?: (sock: WebSocket) => void): Promise<void> {
  return new Promise((resolve) => {
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0 }, () => {
      const addr = wss.address();
      port = typeof addr === "object" && addr ? addr.port : 0;
      resolve();
    });
    wss.on("connection", (sock) => {
      serverSockets.push(sock);
      onConnection?.(sock);
    });
  });
}

function makeClient(opts: Partial<ConstructorParameters<typeof ImWsClient>[0]> = {}): ImWsClient {
  const client = new ImWsClient({
    url: `ws://127.0.0.1:${port}/v1/ws`,
    accessToken: "token-abc",
    pingIntervalMs: 60_000,
    reconnectBaseMs: 20,
    reconnectMaxMs: 50,
    ...opts,
  });
  clients.push(client);
  return client;
}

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

beforeEach(() => {
  serverSockets = [];
  clients = [];
});

afterEach(() => {
  clients.forEach((c) => c.close());
  serverSockets.forEach((s) => s.terminate());
  wss?.close();
});

describe("ImWsClient", () => {
  it("建连首发 auth 帧（带 access_token），auth_ok 后进入 authed", async () => {
    const authFrames: Array<Record<string, unknown>> = [];
    await startServer((sock) => {
      sock.on("message", (raw) => {
        const f = JSON.parse(String(raw));
        if (f.type === "auth") {
          authFrames.push(f);
          sock.send(JSON.stringify({ type: "auth_ok", req_id: f.req_id }));
        }
      });
    });

    let authedCount = 0;
    const client = makeClient({ onAuthed: () => authedCount++ });
    client.connect();
    await waitFor(() => client.getStatus() === "authed");

    expect(authFrames).toHaveLength(1);
    expect(authFrames[0].access_token).toBe("token-abc");
    expect(typeof authFrames[0].req_id).toBe("string");
    expect(authedCount).toBe(1);
  });

  it("服务端帧原样分发给 onFrame（含 conversation_star_changed）", async () => {
    await startServer((sock) => {
      sock.on("message", (raw) => {
        const f = JSON.parse(String(raw));
        if (f.type === "auth") sock.send(JSON.stringify({ type: "auth_ok" }));
      });
    });

    const frames: ImServerFrame[] = [];
    const client = makeClient({ onFrame: (f) => frames.push(f) });
    client.connect();
    await waitFor(() => client.getStatus() === "authed");

    serverSockets[0].send(
      JSON.stringify({
        type: "conversation_star_changed",
        conversation_id: "c-1",
        user_id: "u-1",
        starred: true,
      }),
    );
    await waitFor(() => frames.length >= 1);
    expect(frames[0]).toMatchObject({
      type: "conversation_star_changed",
      conversation_id: "c-1",
      starred: true,
    });
  });

  it("按间隔发送 ping 心跳", async () => {
    const pings: number[] = [];
    await startServer((sock) => {
      sock.on("message", (raw) => {
        const f = JSON.parse(String(raw));
        if (f.type === "auth") sock.send(JSON.stringify({ type: "auth_ok" }));
        if (f.type === "ping") pings.push(f.ts);
      });
    });
    const client = makeClient({ pingIntervalMs: 30 });
    client.connect();
    await waitFor(() => pings.length >= 2);
    expect(pings.every((t) => typeof t === "number")).toBe(true);
  });

  it("断线后自动重连并重新鉴权，onAuthed(isReconnect=true)", async () => {
    await startServer((sock) => {
      sock.on("message", (raw) => {
        const f = JSON.parse(String(raw));
        if (f.type === "auth") sock.send(JSON.stringify({ type: "auth_ok", req_id: f.req_id }));
      });
    });

    const authedFlags: boolean[] = [];
    const client = makeClient({ onAuthed: (isReconnect) => authedFlags.push(isReconnect) });
    client.connect();
    await waitFor(() => authedFlags.length === 1);
    expect(authedFlags[0]).toBe(false);

    // 服务端踢掉连接 → 客户端应重连
    serverSockets[0].terminate();
    await waitFor(() => authedFlags.length === 2, 8000);
    expect(authedFlags[1]).toBe(true);
    expect(serverSockets.length).toBeGreaterThanOrEqual(2);
    expect(client.getStatus()).toBe("authed");
  });

  it("close() 后不再重连", async () => {
    await startServer((sock) => {
      sock.on("message", (raw) => {
        const f = JSON.parse(String(raw));
        if (f.type === "auth") sock.send(JSON.stringify({ type: "auth_ok" }));
      });
    });
    const client = makeClient();
    client.connect();
    await waitFor(() => client.getStatus() === "authed");
    client.close();
    await new Promise((r) => setTimeout(r, 150));
    expect(client.getStatus()).toBe("closed");
    expect(serverSockets.length).toBe(1);
  });
});

describe("wsUrlFromBase", () => {
  it("http → ws，https → wss，补 /v1/ws 路径", () => {
    expect(wsUrlFromBase("http://localhost:8080")).toBe("ws://localhost:8080/v1/ws");
    expect(wsUrlFromBase("https://im.example.com/")).toBe("wss://im.example.com/v1/ws");
  });
});
