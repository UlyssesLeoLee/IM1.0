# IM1.0 Web 前端（lane-frontend-demo）

WBS **C-14 星标项目 — 客户端入口**（ULYS-365）。Next.js 15 + React 19 + TypeScript。

## 功能（对照 C-14 验收）

| 验收 | 实现 |
|---|---|
| 会话列表渲染星标标识 | 全量列表行内 ★ badge（数据源 `GET /v1/conversations?starred=true` 全量拉取） |
| 星标/取消星标按钮，列表实时响应 | ☆/★ 按钮 → `POST/DELETE /v1/conversations/{id}/star`；乐观更新立即生效，失败回滚 |
| 星标专栏仅显示已星标会话 | 「★ 星标专栏」tab；保持服务端 `starred_at DESC` 顺序（C-13 契约，前端不重排） |
| WS 推送后免刷新生效 | WS 客户端接收 `conversation_star_changed` 帧直接驱动状态（`tests/realtime.test.ts` 对真实 WebSocket 服务端验证，零 REST 重拉） |

## 运行

```bash
cd frontend
npm install
npm run dev        # http://localhost:3000
```

后端默认 `http://localhost:8080`（见 `docs/api/QUICKSTART.md` 的本地启动步骤）。
环境变量（`.env.local`）：

- `NEXT_PUBLIC_IM_API_BASE` — REST/WS 后端地址（WS 自动推导为 `ws(s)://…/v1/ws`）
- `NEXT_PUBLIC_IM_ENVIRONMENT_ID` — 登录页 environment_id 预填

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

- **服务端星标 WS 推送仍为桩**：C-13 验收允许 WS 推送桩可接受，
  `crates/im-protocol/src/ws_frames.rs` 的 `ServerFrame` 目前没有星标变体。
  本客户端已按 `{"type":"conversation_star_changed","conversation_id","user_id","starred"}`
  形状实装接收分支（与 `message_edited` 等帧的 `conversation_id` 必填惯例一致），
  服务端接线后无需改客户端。在此之前，实时性由乐观更新 + 重连/事件后重拉保证。
- 星标专栏排序按 C-13 后端契约 `starred_at DESC`（ULYS-367 已澄清），
  非 issue 原文的 `updated_at` 降序。
- 营销站 / RN Demo App 属 lane-frontend-demo 后续范围，不在 C-14 内。
