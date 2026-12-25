//! API 客户端契约测试 — mock fetch 返回后端真实 JSON 形状
//! （形状取自 crates/im-gateway/src/http/conversations.rs / auth_handlers.rs）。

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ImApiClient } from "@/lib/api";
import type { Conversation } from "@/lib/types";

const ENV = "11111111-1111-1111-1111-111111111111";
const USER = "22222222-2222-2222-2222-222222222222";
const CONV_A = "aaaaaaaa-0000-0000-0000-000000000001";
const CONV_B = "aaaaaaaa-0000-0000-0000-000000000002";

function conv(id: string): Conversation {
  return {
    id,
    environment_id: ENV,
    kind: "group",
    metadata: { title: `g-${id.slice(-1)}` },
    created_at: "2026-12-25T00:00:00Z",
  };
}

function jsonResponse(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

const tokenBody = {
  access_token: "at-1",
  refresh_token: "rt-1",
  user_id: USER,
  expires_in: 900,
  device_session_id: "33333333-3333-3333-3333-333333333333",
};

let fetchMock: ReturnType<typeof vi.fn>;

beforeEach(() => {
  fetchMock = vi.fn();
  vi.stubGlobal("fetch", fetchMock);
});

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("ImApiClient", () => {
  it("guestLogin 发送 environment_id 并解析 TokenResponse", async () => {
    fetchMock.mockResolvedValueOnce(jsonResponse(200, tokenBody));
    const api = new ImApiClient("http://localhost:8080/");
    const session = await api.guestLogin(ENV, "demo-device-1");

    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [url, init] = fetchMock.mock.calls[0] as [string, RequestInit];
    expect(url).toBe("http://localhost:8080/v1/auth/guest");
    expect(init.method).toBe("POST");
    expect(JSON.parse(String(init.body))).toEqual({
      environment_id: ENV,
      device_fingerprint: "demo-device-1",
    });
    expect(session).toEqual({
      accessToken: "at-1",
      refreshToken: "rt-1",
      userId: USER,
      environmentId: ENV,
    });
  });

  it("listConversations 带 Bearer 与分页参数，解析 conversations/next_cursor/has_more", async () => {
    fetchMock.mockResolvedValueOnce(
      jsonResponse(200, {
        conversations: [conv(CONV_A)],
        next_cursor: "cur-1",
        has_more: true,
      }),
    );
    const api = new ImApiClient("http://localhost:8080");
    api.setSession({ accessToken: "at-1", refreshToken: "rt-1", userId: USER, environmentId: ENV });
    const page = await api.listConversations("cur-0", 50);

    const [url, init] = fetchMock.mock.calls[0] as [string, RequestInit];
    expect(url).toBe("http://localhost:8080/v1/conversations?limit=50&cursor=cur-0");
    expect(new Headers(init.headers).get("authorization")).toBe("Bearer at-1");
    expect(page.conversations).toHaveLength(1);
    expect(page.next_cursor).toBe("cur-1");
    expect(page.has_more).toBe(true);
  });

  it("star 用 POST、unstar 用 DELETE，解析 {conversation_id, starred}", async () => {
    const api = new ImApiClient("http://localhost:8080");
    api.setSession({ accessToken: "at-1", refreshToken: "rt-1", userId: USER, environmentId: ENV });

    fetchMock.mockResolvedValueOnce(jsonResponse(200, { conversation_id: CONV_A, starred: true }));
    const starred = await api.star(CONV_A);
    expect(starred).toEqual({ conversation_id: CONV_A, starred: true });
    expect((fetchMock.mock.calls[0] as [string, RequestInit])[0]).toBe(
      `http://localhost:8080/v1/conversations/${CONV_A}/star`,
    );
    expect((fetchMock.mock.calls[0] as [string, RequestInit])[1].method).toBe("POST");

    fetchMock.mockResolvedValueOnce(jsonResponse(200, { conversation_id: CONV_A, starred: false }));
    const unstarred = await api.unstar(CONV_A);
    expect(unstarred.starred).toBe(false);
    expect((fetchMock.mock.calls[1] as [string, RequestInit])[1].method).toBe("DELETE");
  });

  it("listAllStarred 逐页拉完（starred=true），保持服务端顺序", async () => {
    const api = new ImApiClient("http://localhost:8080");
    api.setSession({ accessToken: "at-1", refreshToken: "rt-1", userId: USER, environmentId: ENV });
    fetchMock
      .mockResolvedValueOnce(
        jsonResponse(200, { conversations: [conv(CONV_A)], next_cursor: "c2", has_more: true }),
      )
      .mockResolvedValueOnce(
        jsonResponse(200, { conversations: [conv(CONV_B)], has_more: false }),
      );

    const all = await api.listAllStarred();
    expect(all.map((c) => c.id)).toEqual([CONV_A, CONV_B]);
    expect(String((fetchMock.mock.calls[0] as [string])[0])).toContain("starred=true");
    expect(String((fetchMock.mock.calls[1] as [string])[0])).toContain("cursor=c2");
  });

  it("401 时用 refresh_token 续签一次并重试原请求", async () => {
    const api = new ImApiClient("http://localhost:8080");
    api.setSession({ accessToken: "at-old", refreshToken: "rt-1", userId: USER, environmentId: ENV });
    fetchMock
      .mockResolvedValueOnce(jsonResponse(401, { code: "UNAUTHORIZED", message: "expired" }))
      .mockResolvedValueOnce(jsonResponse(200, { ...tokenBody, access_token: "at-2", refresh_token: "rt-2" }))
      .mockResolvedValueOnce(jsonResponse(200, { conversations: [], has_more: false }));

    const page = await api.listConversations();
    expect(page.conversations).toEqual([]);
    expect(fetchMock).toHaveBeenCalledTimes(3);
    expect(String((fetchMock.mock.calls[1] as [string])[0])).toBe("http://localhost:8080/v1/auth/refresh");
    const retryHeaders = new Headers((fetchMock.mock.calls[2] as [string, RequestInit])[1].headers);
    expect(retryHeaders.get("authorization")).toBe("Bearer at-2");
    expect(api.session?.accessToken).toBe("at-2");
  });

  it("非 2xx 抛 ApiError（携带后端错误码）", async () => {
    const api = new ImApiClient("http://localhost:8080");
    api.setSession({ accessToken: "at-1", refreshToken: "", userId: USER, environmentId: ENV });
    fetchMock.mockResolvedValueOnce(
      jsonResponse(404, { code: "NOT_FOUND", message: "conversation not found" }),
    );
    await expect(api.star(CONV_A)).rejects.toMatchObject({ status: 404, code: "NOT_FOUND" });
  });
});
