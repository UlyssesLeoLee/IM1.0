# IM1.0 前端演示 (lane-frontend-demo)

C-14 会话星标客户端入口 + C-13 WS 实时同步的最小可运行演示(ULYS-367 / ULYS-365)。
Next.js 14 (App Router) + TypeScript, 无额外 UI 依赖。

## 功能

- 游客登录(`POST /v1/auth/guest`, C-4)
- 会话列表 + ★ 徽标渲染 + 星标/取消星标(`POST/DELETE /v1/conversations/{id}/star`, C-13)
- 「已星标」专栏 tab(`GET /v1/conversations?starred=true`, C-13)
- WS 实时同步: `conversation_starred` 帧到达即翻转徽标(C-13/C-14 实现扩展帧,
  服务端按 `Audience::User` 只投递给操作者本人的已鉴权连接)
- 「第二设备」开关: 同一用户第二条 WS 连接, 验证多端同步
- DM 创建 + 文本消息收发(C-8/C-9), `message_new` 帧实时上屏
- WS/REST 事件日志面板

## 运行

前置: im-gateway 已在 `127.0.0.1:8080` 监听。网关必填环境变量(见
`crates/im-gateway/src/main.rs` 头注): `IM_POSTGRES_URL`(已迁移的 PG DSN)、
`IM_JWT_SIGNING_KEYS='[{"kid":"v1","key":"<≥32字节>","active":true}]'`、
`IM_REFRESH_PEPPER`(任意非空串)、`IM_EVENT_PUBLISHER='{"kind":"stub","nats_url":""}'`。
且已种入演示 environment(见 `scripts/seed-demo-env.sh`)。

```bash
cd frontend
npm install
npm run dev        # http://localhost:3000
```

环境变量(可选):

| 变量 | 默认 | 说明 |
|---|---|---|
| `IM_GATEWAY_URL` | `http://127.0.0.1:8080` | next.config rewrites 的 REST 上游 |
| `NEXT_PUBLIC_IM_WS_URL` | `ws://127.0.0.1:8080/v1/ws` | 浏览器直连的 WS 地址 |
| `NEXT_PUBLIC_IM_ENVIRONMENT_ID` | `11111111-1111-4111-8111-111111111111` | 游客注册所属 environment |

REST 走 Next rewrites 同源代理(`/api/v1/*` → 网关)——网关没有 CORS 中间件,
浏览器直连会被 CORS 拦; WebSocket 不受 CORS 约束, 直连网关。

## 门禁

```bash
npm run typecheck   # tsc --noEmit
npm run test        # vitest run (星标状态机 + 帧解析守门)
npm run build       # next build (生产构建)
```

## 结构

```
src/lib/types.ts       wire 类型(与 im-protocol / HTTP DTO 对齐)
src/lib/api.ts         REST 客户端
src/lib/starState.ts   星标状态纯函数(乐观更新 / WS 帧应用 / 已星标过滤)
src/lib/ws.ts          WS 客户端(auth 首帧 / auth_ok / 指数退避重连)
src/app/page.tsx       演示主页
scripts/e2e-star.mjs   真端到端断言(3 条 WS 连接, 配合 scripts/e2e-star-demo.sh)
```

## 真端到端验证

repo 根(git-bash): `bash scripts/e2e-star-demo.sh` —— 构建真网关 → 迁移 →
种演示 env → 起网关 → 本目录 `scripts/e2e-star.mjs` 断言: 星标双端同步、
私域不泄漏(他人收不到)、已星标过滤、取消星标、消息链路对照。
全过打印 `E2E ALL PASS`, 退出码 0。
