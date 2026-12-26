-- +migrate Up
-- ============================================================================
-- 0009: 会话星标表 conversation_stars(C-13 WBS)
-- 依据: docs/132-wbs.md §5.3.3 C-13 星标项目支持
--       SRS §11 IM-STAR-001~003 (星标/取消星标/星标列表)
--
-- 设计要点:
--   - 星标是**用户级**偏好:同一会话可被多个用户独立星标
--   - 主键 (user_id, conversation_id) 保证幂等:同一用户重复星标同一会话只存一行
--   - 索引 (user_id, starred_at DESC) 支持「星标列表按 updated_at 倒序」
--   - 级联删除:用户/会话删掉时星标随之清理
-- ============================================================================

CREATE TABLE conversation_stars (
    user_id         UUID NOT NULL,
    conversation_id UUID NOT NULL,
    starred_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (user_id, conversation_id),
    FOREIGN KEY (user_id)        REFERENCES users(id)        ON DELETE CASCADE,
    FOREIGN KEY (conversation_id) REFERENCES conversations(id) ON DELETE CASCADE
);

-- 星标列表查询: 按 starred_at DESC 取用户的星标会话
CREATE INDEX idx_conversation_stars_user_desc
    ON conversation_stars (user_id, starred_at DESC);

-- 按会话查星标用户(WS 推送星标状态变更时需要)
CREATE INDEX idx_conversation_stars_conv
    ON conversation_stars (conversation_id);

-- +migrate Down
-- ============================================================================
-- 注意:Down 段必须保持**注释态**(与 0007/0008 同约定)——sqlx::migrate! 会把
-- 整个文件当作 Up 执行,不识别 +migrate 分段;激活的 DROP 会让表刚建就被删。
-- DROP INDEX IF EXISTS idx_conversation_stars_conv;
-- DROP INDEX IF EXISTS idx_conversation_stars_user_desc;
-- DROP TABLE IF EXISTS conversation_stars;
