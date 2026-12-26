// C-13/C-14 真端到端验证: 真 im-gateway + 真 PG + 3 条 WS 连接。
//
// 用法(先起网关, 见 scripts/e2e-star-demo.sh):
//   node frontend/scripts/e2e-star.mjs
// 环境变量: IM_BASE_URL(默认 http://127.0.0.1:8080/v1)、
//           IM_WS_URL(默认 ws://127.0.0.1:8080/v1/ws)、
//           NEXT_PUBLIC_IM_ENVIRONMENT_ID(演示 environment)。
//
// 断言链:
//   1. 游客 A/B 注册 → A 建 DM
//   2. A 两条连接(A1/A2) + B 一条(B1) auth → auth_ok
//   3. A POST star → A1/A2 都收到 conversation_starred{starred:true}, B1 收不到
//   4. GET ?starred=true 含该会话
//   5. A DELETE star → A1/A2 收到 starred:false, 已星标列表为空
//   6. A 发文本消息 → B1 收到 message_new(消息链路对照)
import WebSocket from "ws";
import { randomUUID } from "node:crypto";

const BASE = process.env.IM_BASE_URL ?? "http://127.0.0.1:8080/v1";
const WS_URL = process.env.IM_WS_URL ?? "ws://127.0.0.1:8080/v1/ws";
const ENV_ID =
  process.env.NEXT_PUBLIC_IM_ENVIRONMENT_ID ??
  "11111111-1111-4111-8111-111111111111";

let failures = 0;
function check(name, ok, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}${detail ? `  (${detail})` : ""}`);
  if (!ok) failures++;
}

async function rest(path, { method = "GET", token, body } = {}) {
  const res = await fetch(`${BASE}${path}`, {
    method,
    headers: {
      ...(body ? { "Content-Type": "application/json" } : {}),
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    json = { raw: text };
  }
  if (!res.ok) throw new Error(`${method} ${path} → ${res.status}: ${text}`);
  return json;
}

function connect(name, token) {
  const conn = { name, frames: [], ws: null, authed: false };
  conn.ws = new WebSocket(WS_URL);
  conn.ws.on("message", (data) => {
    let f;
    try {
      f = JSON.parse(String(data));
    } catch {
      return;
    }
    conn.frames.push(f);
    if (f.type === "auth_ok") conn.authed = true;
  });
  conn.ws.on("open", () => {
    conn.ws.send(
      JSON.stringify({ type: "auth", req_id: randomUUID(), access_token: token }),
    );
  });
  return conn;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFor(conn, pred, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const hit = conn.frames.find(pred);
    if (hit) return hit;
    await sleep(50);
  }
  return null;
}

const isStarFrame = (f, convId, starred) =>
  f.type === "conversation_starred" &&
  f.conversation_id === convId &&
  f.starred === starred;

async function main() {
  // 1. 注册 + 建 DM
  const a = await rest("/auth/guest", {
    method: "POST",
    body: { environment_id: ENV_ID, display_name: "e2e-A" },
  });
  const b = await rest("/auth/guest", {
    method: "POST",
    body: { environment_id: ENV_ID, display_name: "e2e-B" },
  });
  check("guest register A/B", !!a.access_token && !!b.access_token);
  const conv = await rest("/conversations", {
    method: "POST",
    token: a.access_token,
    body: { kind: "dm", member_user_ids: [b.user_id] },
  });
  const convId = conv.id ?? conv.conversation_id;
  check("create DM", !!convId, convId);

  // 2. 三条连接鉴权
  const a1 = connect("A1", a.access_token);
  const a2 = connect("A2", a.access_token);
  const b1 = connect("B1", b.access_token);
  for (const c of [a1, a2, b1]) {
    const ok = await waitFor(c, (f) => f.type === "auth_ok", 8000);
    check(`auth_ok ${c.name}`, !!ok);
  }

  // 3. 星标 → 本人双端收到, 他人收不到
  const starRes = await rest(`/conversations/${convId}/star`, {
    method: "POST",
    token: a.access_token,
  });
  check("POST star → starred:true", starRes.starred === true);
  const f1 = await waitFor(a1, (f) => isStarFrame(f, convId, true));
  const f2 = await waitFor(a2, (f) => isStarFrame(f, convId, true));
  check("A1 收到 conversation_starred(true)", !!f1);
  check("A2 收到 conversation_starred(true) [多端同步]", !!f2);
  if (f1) check("帧带 user_id=A", f1.user_id === a.user_id);
  await sleep(800);
  check(
    "B1 未收到任何 conversation_starred [私域不泄漏]",
    !b1.frames.some((f) => f.type === "conversation_starred"),
  );

  // 4. 已星标过滤
  const starredList = await rest("/conversations?starred=true", {
    token: a.access_token,
  });
  const items = starredList.conversations ?? starredList.items ?? [];
  check(
    "GET ?starred=true 含该会话",
    items.some((c) => (c.id ?? c.conversation_id) === convId),
  );

  // 5. 取消星标
  const unstarRes = await rest(`/conversations/${convId}/star`, {
    method: "DELETE",
    token: a.access_token,
  });
  check("DELETE star → starred:false", unstarRes.starred === false);
  const f3 = await waitFor(a1, (f) => isStarFrame(f, convId, false));
  const f4 = await waitFor(a2, (f) => isStarFrame(f, convId, false));
  check("A1 收到 conversation_starred(false)", !!f3);
  check("A2 收到 conversation_starred(false)", !!f4);
  const emptyList = await rest("/conversations?starred=true", {
    token: a.access_token,
  });
  const emptyItems = emptyList.conversations ?? emptyList.items ?? [];
  check(
    "取消后已星标列表不含该会话",
    !emptyItems.some((c) => (c.id ?? c.conversation_id) === convId),
  );

  // 6. 消息链路对照
  await rest(`/conversations/${convId}/messages`, {
    method: "POST",
    token: a.access_token,
    body: {
      kind: "text",
      content: { text: "e2e hello from A" },
      idempotency_key: randomUUID(),
    },
  });
  const msg = await waitFor(
    b1,
    (f) => f.type === "message_new" && f.conversation_id === convId,
    8000,
  );
  check("B1 收到 message_new [消息链路对照]", !!msg);

  for (const c of [a1, a2, b1]) c.ws.close();
  console.log(failures === 0 ? "\nE2E ALL PASS" : `\nE2E ${failures} FAILURE(S)`);
  process.exit(failures === 0 ? 0 : 1);
}

main().catch((e) => {
  console.error("E2E ERROR:", e.message);
  process.exit(1);
});
