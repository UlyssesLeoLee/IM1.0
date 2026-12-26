//! WebSocket 客户端/服务端帧
//!
//! 依据: aux-13 §1.1 (客户端 **8** 类) / §1.2 (服务端 **10** 类)
//! 帧格式: JSON over WebSocket Text Frame
//!
//! ## 「11 类」是错的, 正确数字是 10 (2026-10-05 核对 aux-13 标题后修正)
//!
//! 本行此前写「服务端 11 类」。逐个数 aux-13 §1.2 的小节标题:
//! §1.2.1 `connected` / §1.2.2 `ack` / §1.2.3 `ack` / §1.2.4 `ack` /
//! §1.2.5 `message_new` / §1.2.6 `message_edited` / §1.2.7 `message_recalled` /
//! §1.2.8 `reaction_added` / §1.2.9 `presence_update` / §1.2.10 `typing` /
//! §1.2.11 `pong` / §1.2.12 `force_disconnect` —— **12 个小节**, 其中 `ack`
//! 占了 3 个(成功 / 幂等冲突 / 真错误), 去重后是 **10 个不同帧类型**,
//! 与下方 `ServerFrame` 的 10 个变体 **1:1 完全对应**。
//!
//! **别把「11」理解成「缺 1 类」**: aux-13 并**没有**定义已读回执下行帧。
//! 该需求来自另一份文档(aux-04 §B.4 转换表要求 mark_read 后 fanout), 属规范级
//! 遗漏, 不是本枚举少实现了一个变体。见 `docs/gap-ledger.md` §1.12。
//!
//! 客户端侧 8 类与 aux-13 §1.1.1–§1.1.8 逐条对齐, 无增减。

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::content::MessageContent;

/// 客户端 → 服务端
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientFrame {
    /// 鉴权(WS 握手后第一帧)
    Auth { req_id: Uuid, access_token: String },
    /// 发消息
    SendMessage {
        req_id: Uuid,
        conversation_id: Uuid,
        idempotency_key: Uuid,
        kind: String, // text | image | file | sticker | system | custom
        content: MessageContent,
        #[serde(default)]
        reply_to: Option<Uuid>,
    },
    /// 编辑消息
    EditMessage {
        req_id: Uuid,
        message_id: Uuid,
        content: MessageContent,
    },
    /// 撤回消息
    RecallMessage { req_id: Uuid, message_id: Uuid },
    /// 添加 reaction
    React {
        req_id: Uuid,
        message_id: Uuid,
        emoji: String,
    },
    /// 上报已读
    MarkRead {
        req_id: Uuid,
        conversation_id: Uuid,
        sequence: i64,
    },
    /// 输入中指示
    Typing { req_id: Uuid, conversation_id: Uuid },
    /// 心跳
    Ping {
        #[serde(default)]
        ts: Option<i64>,
    },
}

/// 服务端 → 客户端
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerFrame {
    /// WS 握手成功
    ///
    /// ## ⚠ 生产侧**从不发送**本帧(2026-10-08 核实)
    ///
    /// 鉴权成功后 gateway 实际发的是 [`ServerFrame::AuthOk`], 不是本变体。
    /// `aux-13` §1.2.1 写的是 `connected`, 代码发 `auth_ok`, 哪个才是原意
    /// **尚未裁决**(见 `docs/gap-ledger.md` §2), 故本变体保留不动。
    ///
    /// 本变体在全仓的构造点只有 `im-testkit` 样例帧与契约测试。
    /// 接入方**不要**写「等 connected」的接收分支 —— 见 §1.45。
    Connected { session_id: Uuid },
    /// 鉴权成功回执 (2026-10-07 新增, 用户拍板)
    ///
    /// ## 为什么加这个变体
    ///
    /// 此前 `im-gateway` 在鉴权成功后用 `serde_json::json!({"type":"auth_ok",
    /// "req_id":…})` **手工构造**并直发, 完全绕过本枚举 —— 于是这一帧:
    ///
    /// - 不受 `ServerFrame` 的任何门禁/契约测试/`im-testkit` 覆盖;
    /// - `AsyncAPI` 只能靠人手写一段散文描述它;
    /// - 将来 serde 定义若变, 它**不会跟着变**(它压根不经过 serde)。
    ///
    /// 它当初成为孤例正是因为「规范只给样例 JSON, 实现方无从登记」。
    ///
    /// ## wire 形状**逐字节不变**
    ///
    /// `{"type":"auth_ok","req_id":"<uuid>"}` —— 与手工构造的完全一致,
    /// 接入方看不到任何变化。变的只是「这段 JSON 现在由 serde 从枚举生成」。
    ///
    /// ## 与 `Connected` 的关系仍未裁决
    ///
    /// `aux-13` §1.2.1 规定的是 `connected`, 而代码实际发 `auth_ok`, 两边
    /// 对不上且**无任何文档说明哪个才是原意**。本变体**只**让现状变得有类型、
    /// 有测试、可被 AsyncAPI 建模, **不**主张 `auth_ok` 就是 `connected` 的别名
    /// —— 那仍是规范所有者的裁决。`Connected` 保留不动(`im-testkit` 的 mock
    /// server 在用)。
    AuthOk {
        /// 回显上行 `auth.req_id`。
        ///
        /// ## 这里是 `Option` 但**恒出现在 wire 上** —— 与本变体「必填单态」
        /// 的其它字段刻意不同
        ///
        /// 上行首帧走 gateway 私有的 `AuthFrame`, 其 `req_id` 是
        /// `#[serde(default)] Option<Uuid>`, 即客户端**可以省略**。
        /// 此前手工构造的 `json!({"type":"auth_ok","req_id": req_id})`
        /// 在 `req_id` 为 `None` 时产出的是 `"req_id": null` —— **键仍在**。
        ///
        /// 所以本字段**不能**加 `skip_serializing_if`: 加了就变成键消失,
        /// 那就不是「wire 不变」而是改形状了。此处保持 `Option` +
        /// `#[serde(default)]` 无 skip, 使序列化结果与改造前**逐字节相同**。
        #[serde(default)]
        req_id: Option<Uuid>,
    },
    /// 请求响应(成功)
    Ack {
        req_id: Uuid,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        data: Option<AckData>,
        /// 失败时的错误载荷(per aux-13 §1.2.4)
        ///
        /// 2026-10-03 新增。此前本变体只有 `ok: bool` 却**挂不了错误内容** ——
        /// `ok=false` 表达不出 aux-13 §1.2.4 规定的形状, 导致 im-gateway 只好
        /// 另造一个顶层 `{"type":"error",...}` 帧(`WsErrorFrame`), 与规范不一致。
        /// 证据见 docs/gap-ledger.md §1.7.3。
        ///
        /// 语义: `ok=true` 时为 `None`; `ok=false` 时应为 `Some`。
        /// 本字段不强制该不变量(serde 无法表达), 由构造方保证。
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<crate::error_body::ErrorBody>,
    },
    /// 新消息广播 (per aux-13 §1.2.5)
    ///
    /// 2026-10-03 新增。此前本枚举**没有**这个变体, 而 `ws_frames` 模块文档
    /// 声称「aux-13 §1.2 服务端 11 类」—— 缺的就是它。后果: 即便
    /// `send_message` 实装成功, 其它客户端**收不到任何广播**, WS 端点等于
    /// 只能对发起方自己说话。`im-testkit/src/mock_ws_frames.rs:238` 当时已
    /// 记录了这个缺口(「ServerFrame::MessageNew 在 im-protocol 当前未实装」),
    /// 靠 JSON Value 绕道。
    MessageNew { message: WireMessage },
    /// 消息被编辑
    MessageEdited {
        message_id: Uuid,
        /// **必填单态**(2026-10-07 补, 用户拍板)。
        ///
        /// 此前本帧不带 `conversation_id`(aux-13 §1.2.6 也未定义), 于是广播
        /// 中枢无法判断接收方是不是该会话成员 —— 发给所有人就是跨会话泄漏,
        /// 故 `hub.rs` 只能把本帧归为 `Audience::Undeliverable`, 即**生产代码
        /// 从不发送本帧**(编辑消息没有任何实时同步)。
        ///
        /// ## 为什么是**单态**而不是 `Option<Uuid>`
        ///
        /// 仓里**踩过一次**: 二态 `Option` 版本在 `None` 时退化成「发给所有人」,
        /// 造成跨会话泄漏, 于是又退回不发送。`hub.rs` 里那个
        /// `frames_without_conversation_id_are_never_delivered` 测试就是那次
        /// 事故的守门(现已改为断言「本帧必属某会话」)。
        ///
        /// 单态把那个事故**从类型上根除**: 不存在「没有 conversation_id 的
        /// MessageEdited」这种值, 所以也就不存在「拿不到会话 → 发给所有人」
        /// 这条分支。`Audience::of` 里它与 `MessageNew` 走同一条定向投递路径。
        ///
        /// wire 兼容性: 本帧此前**从未被发送过**, 平台也尚未发布, 故加字段
        /// 不破坏任何已部署的接入方。
        conversation_id: Uuid,
        content: MessageContent,
        edited_at: chrono::DateTime<chrono::Utc>,
    },
    /// 消息被撤回
    MessageRecalled {
        message_id: Uuid,
        conversation_id: Uuid,
    },
    /// 新 reaction
    ReactionAdded {
        message_id: Uuid,
        /// 必填单态, 理由同 `MessageEdited::conversation_id`
        conversation_id: Uuid,
        user_id: Uuid,
        emoji: String,
    },
    /// 在线状态变化
    ///
    /// ## ⚠ 生产侧**从不发送**本帧(2026-10-08 核实)
    ///
    /// 全仓构造点只有 `im-testkit` 的样例帧构造函数与本 crate 的契约测试;
    /// `im-gateway` 零发送点。根因是 `im-presence` 整个 crate 仍是 5 行的
    /// 占位(`pub fn placeholder() {}`), 没有事件源可发。
    ///
    /// 接入方**不要**为它写接收分支并等它到来: 那样的集成测试对着
    /// `im-testkit` 会全绿, 上生产却永远收不到。见 `docs/gap-ledger.md` §1.45。
    PresenceUpdate {
        user_id: Uuid,
        status: String, // online | offline | away | busy | invisible
    },
    /// 输入中广播
    Typing {
        conversation_id: Uuid,
        user_id: Uuid,
    },
    /// 会话星标状态变更(C-13/C-14, 2026-12-26)
    ///
    /// ## 本帧是实现扩展, 不在 aux-13 的冻结清单里
    ///
    /// aux-13 §1.2 未定义星标下行帧;WBS C-13/C-14 验收要求「星标变更经 WS
    /// 实时生效、无需刷新页面」, 故按 `AuthOk` 的先例新增本帧(登记进
    /// asyncapi.json, 受契约测试与 check-asyncapi 门禁覆盖)。
    ///
    /// ## 投递范围: 仅操作者本人的连接(Audience::User)
    ///
    /// 星标是**每用户私有状态**(conversation_stars 主键 = user_id +
    /// conversation_id), 不是会话级共享事实。若按会话广播会 (a) 把「谁星标了
    /// 本会话」泄露给其他成员, (b) 让其他成员的客户端误标星标。因此本帧携带
    /// user_id, hub 只投递给该用户已鉴权的连接(多设备实时同步)。
    ConversationStarred {
        conversation_id: Uuid,
        /// 星标状态发生变更的用户(投递过滤依据)
        user_id: Uuid,
        starred: bool,
    },
    /// 心跳响应
    Pong { ts: i64 },
    /// 强制下线
    ///
    /// ## ⚠ 生产侧**从不发送**本帧(2026-10-08 核实)
    ///
    /// `im-gateway` 侧只存在 `SessionState::force_close()` 这个**本地**状态
    /// 置位(handler.rs 在心跳超时/本地 close 时调), 它**不发任何帧**;
    /// logout / 封号 / admin kick 三个触发源都还没有钩子接到 hub 上。
    ///
    /// 后果不只是「收不到帧」: 用户 logout 或被封号后, **既有 WS 连接会继续
    /// 收发消息**, 因为鉴权只在建连第一帧做过一次(见 gap-ledger §1.46)。
    ///
    /// 接入方不能依赖本帧来感知被踢。见 `docs/gap-ledger.md` §1.45。
    ForceDisconnect {
        reason: String, // token_revoked | account_banned | account_deleted | admin_kick
    },
}

/// 成功 ack 的 data 字段
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AckData {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message_id: Option<Uuid>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sequence: Option<i64>,
    /// 幂等重放(同 idem key 已存在,返回原 message)
    #[serde(default, skip_serializing_if = "is_false")]
    pub idempotent_replay: bool,
}

fn is_false(b: &bool) -> bool {
    !*b
}

/// 下行 Message JSON Schema(对应 aux-13 §4)
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WireMessage {
    pub id: Uuid,
    pub conversation_id: Uuid,
    pub sequence: i64,
    pub sender_id: Option<Uuid>,
    pub kind: String,
    pub content: MessageContent,
    #[serde(default)]
    pub reply_to: Option<Uuid>,
    pub state: String,
    pub created_at: chrono::DateTime<chrono::Utc>,
    #[serde(default)]
    pub edited_at: Option<chrono::DateTime<chrono::Utc>>,
    #[serde(default)]
    pub reactions: Vec<Reaction>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Reaction {
    pub emoji: String,
    pub user_ids: Vec<Uuid>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::content::MessageContent;

    #[test]
    fn client_frame_auth_roundtrip() {
        let frame = ClientFrame::Auth {
            req_id: Uuid::new_v4(),
            access_token: "eyJ...".into(),
        };
        let s = serde_json::to_string(&frame).unwrap();
        assert!(s.contains("\"type\":\"auth\""));
        let back: ClientFrame = serde_json::from_str(&s).unwrap();
        match back {
            ClientFrame::Auth { access_token, .. } => assert_eq!(access_token, "eyJ..."),
            _ => panic!("wrong variant"),
        }
    }

    #[test]
    fn server_frame_ack_idempotent_replay() {
        let frame = ServerFrame::Ack {
            req_id: Uuid::new_v4(),
            ok: true,
            data: Some(AckData {
                message_id: Some(Uuid::new_v4()),
                sequence: Some(42),
                idempotent_replay: true,
            }),
            // aux-03 §B: IDEMPOTENCY_CONFLICT 在 WS 路径以**成功**形式返回
            // (ok=true + idempotent_replay=true), 故 error 恒为 None。
            error: None,
        };
        let s = serde_json::to_string(&frame).unwrap();
        assert!(s.contains("\"idempotent_replay\":true"));
    }

    #[test]
    fn client_frame_send_message_roundtrip() {
        let frame = ClientFrame::SendMessage {
            req_id: Uuid::new_v4(),
            conversation_id: Uuid::new_v4(),
            idempotency_key: Uuid::new_v4(),
            kind: "text".into(),
            content: MessageContent::Text { text: "hi".into() },
            reply_to: None,
        };
        let s = serde_json::to_string(&frame).unwrap();
        assert!(s.contains("\"type\":\"send_message\""));
        assert!(s.contains("\"text\":\"hi\""));
    }

    #[test]
    fn server_frame_conversation_starred_roundtrip() {
        // C-13/C-14: 星标变更帧。wire tag 为 snake_case 的 conversation_starred,
        // 三个字段全部必填单态(投递过滤依赖 user_id, 不允许缺失)。
        let conv = Uuid::new_v4();
        let user = Uuid::new_v4();
        let frame = ServerFrame::ConversationStarred {
            conversation_id: conv,
            user_id: user,
            starred: true,
        };
        let s = serde_json::to_string(&frame).unwrap();
        assert!(
            s.contains("\"type\":\"conversation_starred\""),
            "帧 tag: {s}"
        );
        assert!(s.contains("\"starred\":true"));
        let back: ServerFrame = serde_json::from_str(&s).unwrap();
        match back {
            ServerFrame::ConversationStarred {
                conversation_id,
                user_id,
                starred,
            } => {
                assert_eq!(conversation_id, conv);
                assert_eq!(user_id, user);
                assert!(starred);
            }
            _ => panic!("wrong variant"),
        }
    }

    // -------- ack 失败形状 (2026-10-03, 见 gap-ledger §1.7.3) --------

    #[test]
    fn server_frame_ack_failure_carries_error_payload() {
        // aux-13 §1.2.4 规定的失败形状:
        //   {"type":"ack","req_id":...,"ok":false,"error":{code,message,trace_id}}
        //
        // 此前 `ServerFrame::Ack` 只有 `ok: bool`, 表达不了这个形状 —— 这正是
        // im-gateway 另造顶层 `{"type":"error",...}` 帧的原因。
        let req_id = Uuid::new_v4();
        let frame = ServerFrame::Ack {
            req_id,
            ok: false,
            data: None,
            error: Some(crate::error_body::ErrorBody::new(
                "RATE_LIMITED",
                "auth.rate_limit.send_message",
                "tr_01HXY",
            )),
        };
        let s = serde_json::to_string(&frame).unwrap();
        assert!(s.contains("\"type\":\"ack\""), "失败响应仍是 ack 帧: {s}");
        assert!(s.contains("\"ok\":false"));
        assert!(s.contains(&format!("\"req_id\":\"{req_id}\"")));
        assert!(s.contains("\"code\":\"RATE_LIMITED\""));
        assert!(s.contains("\"message\":\"auth.rate_limit.send_message\""));
        assert!(s.contains("\"trace_id\":\"tr_01HXY\""));
    }

    #[test]
    fn server_frame_ack_success_omits_error_field() {
        // 成功帧不该带 error 字段(与 data / error 互斥)
        let s = serde_json::to_string(&ServerFrame::Ack {
            req_id: Uuid::new_v4(),
            ok: true,
            data: Some(AckData {
                message_id: Some(Uuid::new_v4()),
                sequence: Some(1),
                idempotent_replay: false,
            }),
            error: None,
        })
        .unwrap();
        assert!(s.contains("\"ok\":true"));
        assert!(!s.contains("\"error\""), "成功帧不应含 error: {s}");
    }

    #[test]
    fn legacy_ack_without_error_field_still_deserializes() {
        // `#[serde(default)]` 保证本字段加入前签发的成功 ack 仍能解析
        let json = r#"{"type":"ack","req_id":"22222222-2222-4222-8222-222222222222","ok":true,"data":{"message_id":"22222222-2222-4222-8222-222222222222","sequence":42}}"#;
        let f: ServerFrame = serde_json::from_str(json).expect("旧 ack 帧应仍可解析");
        match f {
            ServerFrame::Ack { ok, error, .. } => {
                assert!(ok);
                assert!(error.is_none());
            }
            _ => panic!("应解析为 Ack"),
        }
    }
}
