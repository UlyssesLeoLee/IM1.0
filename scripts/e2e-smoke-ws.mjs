#!/usr/bin/env node
// ============================================================================
// e2e-smoke-ws.mjs — E-3 (ULYS-376) 端到端冒烟的 WebSocket 编排助手。
//
// 由 scripts/e2e-smoke.sh 调用;也可单独运行。零第三方依赖:
// 使用 Node ≥ 22 内置的 WebSocket / fetch / crypto.randomUUID。
//
// 模式 1(默认,消息链):
//   node scripts/e2e-smoke-ws.mjs <wsUrl> <tokenA> <tokenB> <convId> <userA> <userB>
//   步骤:
//     auth        A/B 首帧 auth → auth_ok
//     M1          A send_message → A ack + B message_new(文本/会话/发送者匹配)
//     M2          B 回复(reply_to)→ B ack + A message_new
//     E1          A edit_message → A ack + B message_edited(新内容匹配)
//     R1          B recall_message → B ack + A message_recalled(message_id 匹配)
//   退出码: 0=全部通过; 1=任一步失败/超时(打印步骤名 + 最近帧,可定位)。
//
// 模式 2(星标 WS 推送探针):
//   node scripts/e2e-smoke-ws.mjs star-ws <wsUrl> <tokenA> <convId> <apiBase>
//   同一用户开两条 WS(双端),经 REST star/unstar,观察两端是否收到
//   conversation_star_changed / conversation_starred 帧。
//   退出码: 0=双端双向都收到; 2=超时未收到(dev 后端未实装星标 WS 帧,
//   属已知缺口,由调用方决定记 SKIP 还是 FAIL); 1=其他错误。
//
// 帧形状依据: crates/im-protocol/src/ws_frames.rs(ServerFrame/ClientFrame)、
// crates/im-protocol/src/content.rs(MessageContent tag="kind")。
// ============================================================================

const FRAME_TIMEOUT_MS = 15_000;
const STAR_TIMEOUT_MS = 6_000;
const HEARTBEAT_MS = 20_000;

function trunc(v, n = 220) {
  const s = typeof v === 'string' ? v : JSON.stringify(v);
  return s.length > n ? s.slice(0, n) + '…' : s;
}

class Client {
  constructor(name, url) {
    this.name = name;
    this.url = url;
    this.frames = [];
    this.waiters = [];
    this.ws = null;
    this.heartbeat = null;
    this.closed = false;
  }

  connect() {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(this.url);
      this.ws = ws;
      const timer = setTimeout(() => reject(new Error(`[${this.name}] connect timeout`)), FRAME_TIMEOUT_MS);
      ws.addEventListener('open', () => {
        clearTimeout(timer);
        this.heartbeat = setInterval(() => {
          if (ws.readyState === WebSocket.OPEN) {
            ws.send(JSON.stringify({ type: 'ping', req_id: crypto.randomUUID() }));
          }
        }, HEARTBEAT_MS);
        resolve();
      });
      ws.addEventListener('error', (ev) => {
        clearTimeout(timer);
        reject(new Error(`[${this.name}] ws error: ${ev.message ?? 'unknown'}`));
      });
      ws.addEventListener('message', (ev) => {
        let f;
        try { f = JSON.parse(String(ev.data)); } catch { return; }
        this.frames.push(f);
        console.log(`[ws][${this.name}] ← ${trunc(f)}`);
        for (const w of [...this.waiters]) {
          if (w.pred(f)) {
            this.waiters.splice(this.waiters.indexOf(w), 1);
            clearTimeout(w.timer);
            w.resolve(f);
          }
        }
      });
      ws.addEventListener('close', (ev) => {
        this.closed = true;
        for (const w of [...this.waiters]) {
          this.waiters.splice(this.waiters.indexOf(w), 1);
          clearTimeout(w.timer);
          w.reject(new Error(`[${this.name}] ws closed (code=${ev.code}) while waiting: ${w.label}`));
        }
      });
    });
  }

  send(frame) {
    console.log(`[ws][${this.name}] → ${trunc(frame)}`);
    this.ws.send(JSON.stringify(frame));
  }

  // 扫描已收帧 + 等待新帧;谓词必须足够具体(req_id / message_id / 文本)。
  wait(pred, label, timeoutMs = FRAME_TIMEOUT_MS) {
    const hit = this.frames.find(pred);
    if (hit) return Promise.resolve(hit);
    if (this.closed) return Promise.reject(new Error(`[${this.name}] already closed, cannot wait: ${label}`));
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const i = this.waiters.findIndex((w) => w.timer === timer);
        if (i >= 0) this.waiters.splice(i, 1);
        const recent = this.frames.slice(-8).map((f) => JSON.stringify(f)).join('\n  ');
        reject(new Error(`[${this.name}] TIMEOUT ${timeoutMs}ms waiting: ${label}\n  recent frames:\n  ${recent || '(none)'}`));
      }, timeoutMs);
      this.waiters.push({ pred, label, timer, resolve, reject });
    });
  }

  close() {
    if (this.heartbeat) clearInterval(this.heartbeat);
    try { this.ws?.close(); } catch { /* ignore */ }
  }
}

async function auth(client, token, expectedUserId) {
  const reqId = crypto.randomUUID();
  client.send({ type: 'auth', access_token: token, req_id: reqId });
  const ok = await client.wait(
    (f) => f.type === 'auth_ok' && f.req_id === reqId,
    `auth_ok for ${client.name}`,
  );
  // wire 事实(im-protocol ws_frames.rs AuthOk):auth_ok 只回显 req_id,
  // 不带 user_id —— 身份由所用 access_token 决定,req_id 匹配即鉴权成功。
  // expectedUserId 仅用于日志标识,不做帧字段断言。
  void expectedUserId;
  return ok;
}

function ackOf(reqId) {
  return (f) => f.type === 'ack' && f.req_id === reqId;
}

async function sendText(client, convId, text, replyTo = null) {
  const reqId = crypto.randomUUID();
  client.send({
    type: 'send_message',
    req_id: reqId,
    conversation_id: convId,
    idempotency_key: crypto.randomUUID(),
    kind: 'text',
    content: { kind: 'text', text },
    reply_to: replyTo,
  });
  const ack = await client.wait(ackOf(reqId), `send_message ack (${text})`);
  if (!ack.ok) throw new Error(`send_message ack ok=false: ${trunc(ack.error)}`);
  return ack.data.message_id;
}

async function messagesMode([wsUrl, tokenA, tokenB, convId, userA, userB]) {
  const a = new Client('A', wsUrl);
  const b = new Client('B', wsUrl);
  const suffix = crypto.randomUUID().slice(0, 8);
  const textA = `e3-smoke-A-${suffix}`;
  const textB = `e3-smoke-B-${suffix}`;
  const textEdited = `e3-smoke-A-edited-${suffix}`;
  let step = 'connect';
  try {
    await Promise.all([a.connect(), b.connect()]);

    step = 'auth';
    await Promise.all([auth(a, tokenA, userA), auth(b, tokenB, userB)]);
    console.log('[ws] PASS auth: A/B 均收到 auth_ok');

    step = 'M1 A→B message_new';
    const msgA = await sendText(a, convId, textA);
    await b.wait(
      (f) => f.type === 'message_new' && f.message?.conversation_id === convId
        && f.message?.sender_id === userA && f.message?.content?.text === textA,
      'B message_new (A 的文本)',
    );
    console.log(`[ws] PASS M1: B 收到 message_new message_id=${msgA}`);

    step = 'M2 B→A message_new (reply_to)';
    const msgB = await sendText(b, convId, textB, msgA);
    await a.wait(
      (f) => f.type === 'message_new' && f.message?.conversation_id === convId
        && f.message?.sender_id === userB && f.message?.content?.text === textB
        && f.message?.reply_to === msgA,
      'A message_new (B 的回复)',
    );
    console.log(`[ws] PASS M2: A 收到 message_new message_id=${msgB} reply_to=${msgA}`);

    step = 'E1 A edit → B message_edited';
    const editReq = crypto.randomUUID();
    a.send({ type: 'edit_message', req_id: editReq, message_id: msgA, content: { kind: 'text', text: textEdited } });
    const editAck = await a.wait(ackOf(editReq), 'edit_message ack');
    if (!editAck.ok) throw new Error(`edit_message ack ok=false: ${trunc(editAck.error)}`);
    await b.wait(
      (f) => f.type === 'message_edited' && f.message_id === msgA
        && f.conversation_id === convId && f.content?.text === textEdited,
      'B message_edited (新内容)',
    );
    console.log(`[ws] PASS E1: B 收到 message_edited message_id=${msgA}`);

    step = 'R1 B recall → A message_recalled';
    const recallReq = crypto.randomUUID();
    b.send({ type: 'recall_message', req_id: recallReq, message_id: msgB });
    const recallAck = await b.wait(ackOf(recallReq), 'recall_message ack');
    if (!recallAck.ok) throw new Error(`recall_message ack ok=false: ${trunc(recallAck.error)}`);
    await a.wait(
      (f) => f.type === 'message_recalled' && f.message_id === msgB && f.conversation_id === convId,
      'A message_recalled',
    );
    console.log(`[ws] PASS R1: A 收到 message_recalled message_id=${msgB}`);

    console.log('[ws] ALL PASS: auth / message_new×2 / message_edited / message_recalled');
    return 0;
  } catch (err) {
    console.error(`[ws][FAIL] step=${step}: ${err.message}`);
    return 1;
  } finally {
    a.close(); b.close();
  }
}

async function starWsMode([wsUrl, tokenA, convId, apiBase]) {
  const d1 = new Client('A-dev1', wsUrl);
  const d2 = new Client('A-dev2', wsUrl);
  const isStarFrame = (starred) => (f) =>
    (f.type === 'conversation_star_changed' || f.type === 'conversation_starred')
    && f.conversation_id === convId && f.starred === starred;
  try {
    await Promise.all([d1.connect(), d2.connect()]);
    await Promise.all([auth(d1, tokenA), auth(d2, tokenA)]);

    const starResp = await fetch(`${apiBase}/v1/conversations/${convId}/star`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${tokenA}` },
    });
    console.log(`[ws] REST POST star → HTTP ${starResp.status} ${trunc(await starResp.text(), 120)}`);
    const got = { star: [], unstar: [] };
    for (const [label, dev] of [['dev1', d1], ['dev2', d2]]) {
      try {
        await dev.wait(isStarFrame(true), `${label} star push`, STAR_TIMEOUT_MS);
        got.star.push(label);
      } catch { /* 超时 → 缺口 */ }
    }

    const unstarResp = await fetch(`${apiBase}/v1/conversations/${convId}/star`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${tokenA}` },
    });
    console.log(`[ws] REST DELETE star → HTTP ${unstarResp.status} ${trunc(await unstarResp.text(), 120)}`);
    for (const [label, dev] of [['dev1', d1], ['dev2', d2]]) {
      try {
        await dev.wait(isStarFrame(false), `${label} unstar push`, STAR_TIMEOUT_MS);
        got.unstar.push(label);
      } catch { /* 超时 → 缺口 */ }
    }

    if (got.star.length === 2 && got.unstar.length === 2) {
      console.log('[ws] PASS star-ws: 双端均收到 star/unstar 推送帧');
      return 0;
    }
    console.log(`[ws][GAP] star-ws: star 推送收到=[${got.star}] unstar 推送收到=[${got.unstar}]`
      + ' —— 后端未向 WS 客户端广播星标变更(dev 上 star/unstar 仅 REST,前端期待的 conversation_star_changed 未接线)');
    return 2;
  } catch (err) {
    console.error(`[ws][FAIL] star-ws: ${err.message}`);
    return 1;
  } finally {
    d1.close(); d2.close();
  }
}

const argv = process.argv.slice(2);
const mode = argv[0] === 'star-ws' ? 'star-ws' : 'messages';
const args = mode === 'star-ws' ? argv.slice(1) : argv;
const need = mode === 'star-ws' ? 4 : 6;
if (args.length < need) {
  console.error(`usage: e2e-smoke-ws.mjs ${mode === 'star-ws' ? 'star-ws <wsUrl> <tokenA> <convId> <apiBase>' : '<wsUrl> <tokenA> <tokenB> <convId> <userA> <userB>'}`);
  process.exit(64);
}
const code = await (mode === 'star-ws' ? starWsMode(args) : messagesMode(args));
// 给 close 帧一点时间冲刷,再按结果退出
setTimeout(() => process.exit(code), 300);
