//! ConversationService — 业务编排
//!
//! 依据: ImplementationSpec §7.4.2 + DetailedDesign §9.3

use std::sync::Arc;

use serde_json::Value;

use im_common::ids::{ConversationId, EnvironmentId, UserId};
use im_common::AppError;

use super::repository::{Conversation, ConversationKind, ConversationRepository, MemberRole};

/// Guest 限制(ImplementationSpec §3.1.2 / §11.1):
/// `users.kind='guest'` 仅允许 kind=dm,且另一方非 banned
pub fn check_guest_can_create(
    user_kind_is_guest: bool,
    kind: ConversationKind,
) -> Result<(), AppError> {
    if user_kind_is_guest && !matches!(kind, ConversationKind::Dm) {
        return Err(AppError::Forbidden(
            "guest users can only create DM conversations".into(),
        ));
    }
    Ok(())
}

pub struct ConversationService {
    repo: Arc<dyn ConversationRepository>,
}

/// `GET /v1/conversations` 单页上限(UI 会话列表)
///
/// 显式常量而不是散落各处的字面量: handler 算 `has_more` 时需要**同一个**
/// 上限, 过去两边各写一个 `50`。数字一旦不同步, `has_more` 就会拿一个服务端
/// 没采纳的 limit 去比, 客户端据此静默停止翻页。
pub const MAX_PAGE: i32 = 50;

impl ConversationService {
    pub fn new(repo: Arc<dyn ConversationRepository>) -> Self {
        Self { repo }
    }

    /// 暴露底层 repo(用于跨 service 显式调用,如 C-10 list_members)
    /// MVP Day 3:留给 im-gateway 直接 list_members 用,C-9 之后考虑把 list_members
    /// 提升到 service 层(避免泄漏 repo)
    pub fn repo(&self) -> &Arc<dyn ConversationRepository> {
        &self.repo
    }

    pub async fn create_dm(
        &self,
        env: EnvironmentId,
        user_a: UserId,
        user_b: UserId,
    ) -> Result<Conversation, AppError> {
        if user_a == user_b {
            return Err(AppError::Validation("cannot create DM with self".into()));
        }

        // 幂等:已存在返回原会话
        if let Some(existing) = self.repo.find_dm(env, user_a, user_b).await? {
            return Ok(existing);
        }

        // user_a < user_b 规范化(dm_pairs CHECK 约束)
        let (a, b) = if user_a.0 < user_b.0 {
            (user_a, user_b)
        } else {
            (user_b, user_a)
        };

        let conv = self
            .repo
            .create(env, ConversationKind::Dm, Value::Object(Default::default()))
            .await?;

        self.repo.add_member(conv.id, a, MemberRole::Member).await?;
        self.repo.add_member(conv.id, b, MemberRole::Member).await?;

        // 登记 `dm_pairs` —— **这一步此前从来没有做过**, 于是上面的 `find_dm`
        // 幂等短路永远命中不了, 每次调用都新建一个会话 + 两个成员。
        // 任何一次客户端重试(超时 / 双击)都会多出一个重复 DM。
        // 详见 `repository.rs::link_dm_pair` 的注释与 gap-ledger §1.41。
        //
        // 并发下 `link_dm_pair` 可能返回 false(别人先登记了同一对用户): 此时
        // 刚建的 `conv` 是**孤儿**(没被登记进 dm_pairs), 必须把对方那次登记
        // 指向的会话返回给调用方, 否则调用方会拿到一个别人不在里面的会话。
        if !self.repo.link_dm_pair(env, conv.id, a, b).await? {
            // 竞争失败:刚建的 conv 是孤儿(members/sequences 已挂在其上)。
            // 先删掉它(FK ON DELETE CASCADE 级联清理),再返回胜者的会话。
            // 清理失败不阻断用户路径,只告警 —— 调用方仍应拿到正确的会话。
            if let Err(e) = self.repo.delete(conv.id).await {
                tracing::warn!(
                    conv_id = %conv.id.0,
                    error = %e,
                    "orphan DM conversation cleanup failed after dm_pairs race"
                );
            }
            if let Some(existing) = self.repo.find_dm(env, user_a, user_b).await? {
                return Ok(existing);
            }
            // 登记说「已有」而 find_dm 却查不到 —— 状态自相矛盾。这里必须响,
            // 悄悄把那个孤儿会话交出去, 就是在制造一条只有用户才发现得了的
            // 坏数据(重复会话 + 两个成员)。
            return Err(AppError::Internal(anyhow::anyhow!(
                "dm_pairs 声称 ({}, {}, {}) 已登记, 但 find_dm 查不到对应会话",
                env.0,
                a.0,
                b.0
            )));
        }
        Ok(conv)
    }

    pub async fn create_group(
        &self,
        env: EnvironmentId,
        creator: UserId,
        members: Vec<UserId>,
        metadata: Value,
    ) -> Result<Conversation, AppError> {
        if members.len() < 2 {
            return Err(AppError::Validation(
                "group needs at least 2 members".into(),
            ));
        }
        if members.len() > 500 {
            return Err(AppError::Validation("group too large (max 500)".into()));
        }

        let conv = self
            .repo
            .create(env, ConversationKind::Group, metadata)
            .await?;

        self.repo
            .add_member(conv.id, creator, MemberRole::Owner)
            .await?;
        for m in members {
            if m != creator {
                self.repo.add_member(conv.id, m, MemberRole::Member).await?;
            }
        }
        Ok(conv)
    }

    /// Channel:与 Group 同构(creator=Owner,最小 2 人 / 上限 500),kind=channel。
    /// C-8 规格(ULYS-148)的 channel 创建入口;只读语义(谁可发言)由消息层约束。
    pub async fn create_channel(
        &self,
        env: EnvironmentId,
        creator: UserId,
        members: Vec<UserId>,
        metadata: Value,
    ) -> Result<Conversation, AppError> {
        if members.len() < 2 {
            return Err(AppError::Validation(
                "channel needs at least 2 members".into(),
            ));
        }
        if members.len() > 500 {
            return Err(AppError::Validation("channel too large (max 500)".into()));
        }

        let conv = self
            .repo
            .create(env, ConversationKind::Channel, metadata)
            .await?;

        self.repo
            .add_member(conv.id, creator, MemberRole::Owner)
            .await?;
        for m in members {
            if m != creator {
                self.repo.add_member(conv.id, m, MemberRole::Member).await?;
            }
        }
        Ok(conv)
    }

    /// System 会话:无成员(系统消息容器),kind=system。
    pub async fn create_system(
        &self,
        env: EnvironmentId,
        metadata: Value,
    ) -> Result<Conversation, AppError> {
        self.repo
            .create(env, ConversationKind::System, metadata)
            .await
    }

    /// Broadcast 会话:无成员(广播容器),kind=broadcast。
    pub async fn create_broadcast(
        &self,
        env: EnvironmentId,
        metadata: Value,
    ) -> Result<Conversation, AppError> {
        self.repo
            .create(env, ConversationKind::Broadcast, metadata)
            .await
    }

    /// 加成员(C-8):DM 禁止;已是成员 → 幂等成功;新成员以 Member 角色加入。
    pub async fn add_member(&self, conv: ConversationId, user: UserId) -> Result<(), AppError> {
        let c = self
            .repo
            .find_by_id(conv)
            .await?
            .ok_or_else(|| AppError::NotFound(format!("conversation {conv:?}")))?;
        if c.kind == ConversationKind::Dm {
            return Err(AppError::Validation("cannot add members to a DM".into()));
        }
        if self.repo.is_member(conv, user).await? {
            return Ok(());
        }
        self.repo.add_member(conv, user, MemberRole::Member).await
    }

    /// 踢人(C-8):仅 Owner 可操作;Owner 不能踢自己(须先转让)。
    pub async fn remove_member(
        &self,
        conv: ConversationId,
        actor: UserId,
        target: UserId,
    ) -> Result<(), AppError> {
        let members = self.repo.list_members(conv).await?;
        let actor_role = members.iter().find(|m| m.user_id == actor).map(|m| m.role);
        if actor_role != Some(MemberRole::Owner) {
            return Err(AppError::Forbidden(
                "only the owner can remove members".into(),
            ));
        }
        if actor == target {
            return Err(AppError::Validation(
                "owner cannot remove self; transfer ownership first".into(),
            ));
        }
        self.repo.remove_member(conv, target).await
    }

    /// 退出会话(C-8),返回移除的成员行数(幂等:非成员返回 0)。
    ///
    /// Group/Channel 的**最后一名 Owner** 不允许退出(须先转让),否则会话
    /// 落入无主状态。DM 无 Owner 概念,直接退出。
    /// 注:owner 计数与删除是两步(非单事务),并发双退的极端竞态由
    /// `conversation_members` 的行级删除语义兜底(至多删掉已存在的行)。
    pub async fn leave(&self, conv: ConversationId, user: UserId) -> Result<usize, AppError> {
        let c = self
            .repo
            .find_by_id(conv)
            .await?
            .ok_or_else(|| AppError::NotFound(format!("conversation {conv:?}")))?;
        if !self.repo.is_member(conv, user).await? {
            return Ok(0);
        }
        if matches!(c.kind, ConversationKind::Group | ConversationKind::Channel) {
            let members = self.repo.list_members(conv).await?;
            let me = members.iter().find(|m| m.user_id == user);
            if me.map(|m| m.role) == Some(MemberRole::Owner) {
                let owners = members
                    .iter()
                    .filter(|m| m.role == MemberRole::Owner)
                    .count();
                if owners <= 1 {
                    return Err(AppError::Validation(
                        "last owner must not leave; transfer ownership first".into(),
                    ));
                }
            }
        }
        self.repo.remove_member(conv, user).await?;
        Ok(1)
    }

    pub async fn list_user_conversations(
        &self,
        user: UserId,
        cursor: Option<&str>,
        limit: i32,
    ) -> Result<Vec<Conversation>, AppError> {
        // clamp 只在这里做一次。之前是 `limit.clamp(1,200)` 之后又
        // `limit.clamp(1,50)`, 而 handler 那边为了算 `has_more` **又自己
        // clamp 了一遍** —— 三处各写一个字面量, 谁改一处另外两处不会跟着动。
        // 现在 handler 直接读 `MAX_PAGE`, 不再重复这个数字。
        let limit = limit.clamp(1, MAX_PAGE);
        self.repo.list_for_user(user, cursor, limit).await
    }

    /// 用户所属的**全部**会话 id(无上限)—— WS 广播成员过滤用
    ///
    /// 与 `list_user_conversations` 分开是有意的, 不是重复: 后者给 UI 列表
    /// (完整行 + 排序 + 上限 50), 本方法给广播过滤(只要 id, **一个都不能少**)。
    /// 复用的后果是「加入 >50 个会话的用户收不到老会话的实时消息」且无任何报错。
    /// 详见 `ConversationRepository::list_all_memberships_for_user` 的说明。
    pub async fn list_membership_ids(&self, user: UserId) -> Result<Vec<ConversationId>, AppError> {
        self.repo.list_all_memberships_for_user(user).await
    }

    pub async fn is_member(&self, conv: ConversationId, user: UserId) -> Result<bool, AppError> {
        self.repo.is_member(conv, user).await
    }

    /// 上报已读 (per aux-04 §B.4 转换表 line 239: `delivered` → `read`)
    ///
    /// guard: **会话成员**(转换表写「receiver 在线且为会话成员」)。非成员返
    /// `Forbidden` —— 不能让任意用户给任意会话写 `last_read_sequence`, 那等于
    /// 让他影响别人的未读数。
    ///
    /// 返回 `Ok(true)` = 读指针真的推进了; `Ok(false)` = 已在该 sequence 或更靠后
    /// (**幂等重放, 正常**)。调用方据此决定要不要 fanout —— 对未推进的重复上报
    /// 再广播一次已读事件是纯浪费。
    ///
    /// ## 为什么 fanout 不在本方法里
    ///
    /// 转换表的 effect 写的是「UPDATE last_read_sequence **+ fanout**」, 但
    /// `ServerFrame` 的 10 个变体里**没有已读回执帧**(read receipt)。往哪个帧
    /// 上捎带都是擅自发明 wire 形状, 与 §1.6 的 `UNSUPPORTED_OPERATION`、
    /// §1.8.2 的 `auth_ok` 同一类错误。故此处只做可确证的 UPDATE 部分,
    /// fanout 缺口记在 `docs/gap-ledger.md` §1.12。
    /// 上报已读, 返回**是否真的推进了**。`sequence` 会被夹紧到该会话已分配的
    /// 最大值。
    ///
    /// ## 上界夹紧(2026-10-08)
    ///
    /// 客户端可以提交任意 `i64`。`advance_last_read_sequence` 是
    /// `SET last_read_sequence = $1`, 传 `i64::MAX`(「全部标记已读」的一种
    /// 自然写法)会把读指针永久顶到极大值 —— 此后该会话任何 `sequence` 都不再
    /// 推进, 未读数**永久失真**且无任何报错。
    ///
    /// 夹紧而不是拒绝, 因为「标记全部已读」是合法意图: 拒绝它等于逼客户端
    /// 先自己查一遍最大 sequence, 而那个值本来就只有服务端知道。
    /// HTTP 路径的响应**已经**回报服务端实际值(见 `mark_read` handler), 所以
    /// 夹紧对客户端是可观测的、不会造成「以为自己读到了 MAX」。
    ///
    /// ## 负值校验也放在这里
    ///
    /// 此前只有 HTTP handler 拒负值, **WS 路径没有** —— 而表上有
    /// `CHECK (last_read_sequence >= 0)`, 于是 WS 传 `-1` 会撞 DB 约束变成
    /// 500 级错误。放在 service 层一次覆盖两条路径。
    pub async fn mark_read(
        &self,
        conv: ConversationId,
        user: UserId,
        sequence: i64,
    ) -> Result<bool, AppError> {
        if sequence < 0 {
            return Err(AppError::Validation("sequence must be >= 0".into()));
        }
        if !self.repo.is_member(conv, user).await? {
            return Err(AppError::Forbidden("not a conversation member".into()));
        }
        // 夹紧到已分配的最大 sequence。见上文。
        let max = self.repo.max_allocated_sequence(conv).await?;
        let effective = sequence.min(max);
        self.repo
            .advance_last_read_sequence(conv, user, effective)
            .await
    }

    pub async fn get(&self, id: ConversationId) -> Result<Option<Conversation>, AppError> {
        self.repo.find_by_id(id).await
    }

    /// 标记会话为星标。校验成员资格：非成员不可星标。
    pub async fn star(&self, conv: ConversationId, user: UserId) -> Result<bool, AppError> {
        if !self.repo.is_member(conv, user).await? {
            return Err(AppError::Forbidden("not a conversation member".into()));
        }
        self.repo.star_conversation(user, conv).await
    }

    /// 取消会话星标。校验成员资格：非成员不可取消星标。
    pub async fn unstar(&self, conv: ConversationId, user: UserId) -> Result<bool, AppError> {
        if !self.repo.is_member(conv, user).await? {
            return Err(AppError::Forbidden("not a conversation member".into()));
        }
        self.repo.unstar_conversation(user, conv).await
    }

    /// 用户星标会话列表,按 starred_at DESC 排序(keyset 分页)
    pub async fn list_starred(
        &self,
        user: UserId,
        cursor: Option<&str>,
        limit: i32,
    ) -> Result<Vec<Conversation>, AppError> {
        self.repo.list_starred_for_user(user, cursor, limit).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::conversation::repository::ConversationKind;

    #[test]
    fn guest_cannot_create_group() {
        let r = check_guest_can_create(true, ConversationKind::Group);
        assert!(r.is_err());
    }

    #[test]
    fn guest_can_create_dm() {
        let r = check_guest_can_create(true, ConversationKind::Dm);
        assert!(r.is_ok());
    }

    #[test]
    fn user_can_create_any_kind() {
        for kind in [
            ConversationKind::Dm,
            ConversationKind::Group,
            ConversationKind::Channel,
        ] {
            assert!(check_guest_can_create(false, kind).is_ok());
        }
    }
}
