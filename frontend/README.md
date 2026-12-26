# IM1.0 Web 前端（lane-frontend-demo）

WBS **C-14 星标项目 — 客户端入口**（ULYS-365）。Next.js 15 + React 19 + TypeScript。

## 功能（对照 C-14 验收）

| 验收 | 实现 |
|---|---|
| 会话列表渲染星标标识 | 全量列表行内 ★ badge（数据源 `GET /v1/conversations?starred=true` 全量拉取） |
| 星标/取消星标按钮，列表实时响应 | ☆/★ 按钮 → `POST/DELETE /v1/conversations/{id}/star`；乐观更新立即生效，失败回滚 |
| 星标专栏仅显示已星标会话 | 「★ 星标专栏」tab；保持服务端 `starred_at DESC` 顺序（C-13 契约，前端不重排） |
| WS 推送后免刷新生效 | WS 客户端接收 `conversation_starred` 帧直接驱动状态（`tests/realtime.test.ts` 对真实 WebSocket 服务端验证，零 REST 重拉） |

## 运行

```bash
cd frontend
npm install
npm run dev        # http://localhost:3000
```

后端默认 `http://127.0.0.1:8080`（见 `docs/api/QUICKSTART.md` 的本地启动步骤）。
REST 走**同源代理**（网关无 CORS）：`next.config.mjs` 把 `/v1/*` 转发到
`IM_GATEWAY_PROXY`（默认 `http://127.0.0.1:8080`，服务端环境变量）；
WS 由浏览器直连网关（Next 不代理 WebSocket）。
环境变量（`.env.local`）：

- `NEXT_PUBLIC_IM_API_BASE` — REST 基址，默认空 = 同源代理；设为绝对地址则直连（需网关侧 CORS）
- `NEXT_PUBLIC_IM_WS_BASE` — WS 基址，默认 `ws://127.0.0.1:8080`（自动补 `/v1/ws`）
- `NEXT_PUBLIC_IM_ENVIRONMENT_ID` — 登录页 environment_id 预填
- `IM_GATEWAY_PROXY` — Next 服务端代理目标（仅 `npm run dev` / `next start` 进程读取）

登录用访客注册（`POST /v1/auth/guest`），会话存 sessionStorage；
access token 过期时 API 客户端自动用 refresh_token 续签一次。

## 测试 / 构建

```bash
npm test           # vitest：API 契约 / 存储语义 / WS 真实 socket / 实时端到端
npm run typecheck  # tsc --noEmit
npm run build      # next build（生产构建）
```

## 结构

```
src/lib/types.ts       wire 类型（与后端 DTO 逐字段对齐，注释标契约来源）
src/lib/api.ts         REST 客户端（guest/refresh/列表/星标，401 自动续签）
src/lib/ws.ts          WS 客户端（auth 握手、30s ping、指数退避重连）
src/lib/store.ts       会话/星标状态（乐观更新、WS 帧入口、keyset 分页）
src/lib/controller.ts  REST+WS+store 接线（帧路由、重连重同步）
src/app/page.tsx       UI：登录、全部会话 / 星标专栏、☆/★ 操作
tests/                 api / store / ws / realtime 四组测试
```

## 已知边界（诚实申报）

- **服务端星标 WS 推送已落地**（ULYS-365）：`ServerFrame::ConversationStarred`，
  wire 形状 `{"type":"conversation_starred","conversation_id","user_id","starred"}`，
  三字段必填单态（与 `message_edited` 等帧的 `conversation_id` 必填惯例一致）。
  星标是用户私域：服务端经 `Audience::User` 只投递给星标者本人的已鉴权连接
  （多端同步，不会话级广播）。本客户端接收分支已按真实契约接线。
- 星标专栏排序按 C-13 后端契约 `starred_at DESC`（ULYS-367 已澄清），
  非 issue 原文的 `updated_at` 降序。
- 营销站 / RN Demo App 属 lane-frontend-demo 后续范围，不在 C-14 内。
