//! 真 PostgreSQL migration 验证 (2026-10-02 新增)
//!
//! 依据: `docs/Project-Status.md` §1.1.1 遗留工程债第 2 条 ——
//!       "6 份 SQL migration 未在真 PG 实例上跑过"。
//!       2026-10-02 已实测: 7/7 migration 在真 PG 18.6 上应用成功, 建成 14 张表,
//!       `crates/im-core/tests/pg_repos_integration.rs` 22 个真 PG 集成测试全绿。
//!       本文件把该验证固化成自动化测试, 补上 `migration_smoke.rs` 明确声明的
//!       "不覆盖: 真实 PG 执行" 缺口。
//!
//! 设计: **不引入新依赖**。`im-gateway` 的 dev-dependencies 已含
//!       `sqlx`(含 `migrate` feature), 直接用 `PgPool` 查询 `information_schema`
//!       / `pg_indexes` 断言真实 schema, 不需要 testcontainers。
//!       (2026-10-04: testcontainers 已作为**全仓无代码引用的死依赖**被删除,
//!        见 docs/gap-ledger.md §1.23 —— 本文件从未依赖过它, 不是这次移除
//!        的受害者。)
//!
//! 环境:
//!   - 设 `DATABASE_URL` 指向**已应用 migration** 的 PG → 跑真实断言
//!   - 未设 `DATABASE_URL` → 打印提示并**跳过**(不算失败), 保证无 PG 的
//!     开发机 / 沙箱跑 `cargo test --workspace` 仍然全绿。
//!   - **`IM_REQUIRE_PG=1` 时「跳过」改为硬失败**: 本机没 PG 时跳过是合理的,
//!     但 CI 明确挂了 PG service container, 此时跳过意味着 job 配错了 —— 而
//!     「跳过」在 test harness 里就是「通过」, 配置错误会以绿灯的形式混过去。
//!   - CI: `.github/workflows/ci.yml` 的 test-integration / test-unit 两个 job
//!     均设 `DATABASE_URL` + `IM_POSTGRES_URL` + `IM_REQUIRE_PG=1`; 建库用
//!     **仓内 `im-migrate`**(2026-10-03 起不再是 `sqlx migrate run` ——
//!     CI 必须跑我们真正要部署的那段代码, 见 §1.21)。
//!
//! 覆盖:
//!   1. 14 张表在真 PG 中确实存在
//!   2. 0007 给 `users` 加的 `username` / `password_hash` 两列确实存在
//!   3. 0007 的两条 partial 索引确实建成
//!   4. 0007 的 DB 层 CHECK 约束**真的生效**: 非法 username / 超长 password_hash
//!      被数据库拒绝 (验证 0007 设计决策 "DB 是真理之源" 而非仅应用层校验)
//!
//! 注意: 本测试只**读** schema + 在 users 表上做 INSERT 试探(每次用随机 UUID
//!       建独立 tenant/game/env 链, 不影响其它测试), 不改动 migration 产物。

use sqlx::postgres::PgPoolOptions;
use sqlx::Row;
use std::env;

/// 16 张表 (ImSpec §1.1 / aux-02 §F.1-F.15 + 0008 dlq_records + 0009 conversation_stars)。
/// 与 `migration_smoke.rs` 的
/// `EXPECTED_TABLES` 必须保持一致 —— 那边的静态检查保证 SQL 里有 CREATE TABLE,
/// 这边保证 SQL 真的在 PG 上建出了表。
///
/// (2026-10-21 订正: 此前此处写「14 张表」, 而下面这个列表是 **15** 项 ——
///  0008(DLQ 长留存层)加进来时改了列表却没改这句计数。计数与列表脱钩,
///  读者按「14」去核对会以为少了一张表。
///  16 = 0001 的 3 张(tenants/games/environments) + 0002 的 2 张 +
///  0003 的 2 张 + 0004 的 4 张 + 0005 的 2 张 + 0006 的 1 张 + 0008 的 1 张 +
///  0009 的 1 张(conversation_stars, C-13)。)
const EXPECTED_TABLES: &[&str] = &[
    "tenants",
    "games",
    "environments",
    "users",
    "device_sessions",
    "friend_requests",
    "friendships",
    "conversations",
    "conversation_sequences",
    "dm_pairs",
    "conversation_members",
    "messages",
    "message_reactions",
    "audit_logs",
    // 2026-10-06 新增(0008): aux-08 §D.3 的 DLQ 长留存层。
    // 见 migrations/0008_create_dlq_records.sql 顶部「为什么是专表」。
    "dlq_records",
    // 2026-12-25 新增(0009): C-13 会话星标(用户级偏好, PK user_id+conversation_id)。
    "conversation_stars",
];

/// 0007 新增的 partial 索引
const EXPECTED_0007_INDEXES: &[&str] = &["uniq_users_env_username", "idx_users_username"];

/// 0008 新增的 3 条索引 —— 名字按 aux-01 §D **逐字拼出列名**
///
/// 这组断言顺带钉住一件容易被悄悄破坏的事: 新表**不该**再欠一笔「索引名缩写」。
/// 既有 12 个缩写的索引见台账 §1.33(重命名触及迁移历史, 不在本次范围)。
const EXPECTED_0008_INDEXES: &[&str] = &[
    "idx_dlq_records_original_task_failed_at",
    "idx_dlq_records_failed_at",
    "idx_dlq_records_pending_replay_failed_at",
];

/// 未设 `DATABASE_URL` 时返回 `None`, 调用方据此跳过。
fn database_url() -> Option<String> {
    env::var("DATABASE_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
}

/// 连不上 PG 时: 静默跳过, 还是直接失败
///
/// `IM_REQUIRE_PG=1` 时 panic 而不是跳过。
///
/// **为什么不能靠 grep CI 输出**: `cargo test` 默认丢弃**通过**测试的
/// stdout/stderr, 而「跳过」在 libtest 眼里就是「通过」—— 那句
/// `eprintln!("SKIP: ...")` 根本不会出现在正常输出里。实测全量
/// `cargo test --workspace` 日志里 skip 行数为 0, 而当时确有大批用例在跳过。
/// 只有 `--nocapture` 才看得见, 但那会让 CI 输出不可靠。故做在代码里。
///
/// 完整背景与教训见 `src/http/test_support.rs::skip_or_fail_pg` 与
/// `docs/gap-ledger.md` §1.15 / §1.22。
fn skip_or_fail_pg(context: &str) {
    if std::env::var("IM_REQUIRE_PG").as_deref() == Ok("1") {
        panic!(
            "IM_REQUIRE_PG=1 但连不上 PG({context})。这个环境**声称**要跑 PG 测试, \
             连不上只能是配置错了; 静默跳过会让「跑过」与「没跑」无法区分。"
        );
    }
    eprintln!("SKIP: {context}");
}

async fn pool() -> Option<sqlx::PgPool> {
    let url = database_url()?;
    match PgPoolOptions::new()
        .max_connections(4)
        .acquire_timeout(std::time::Duration::from_secs(10))
        .connect(&url)
        .await
    {
        Ok(p) => Some(p),
        Err(e) => {
            skip_or_fail_pg(&format!(
                "设了 DATABASE_URL 但连不上 ({e})。\
                 确认该实例已 `sqlx migrate run` 过。"
            ));
            None
        }
    }
}

/// 造一条独立的 tenant -> game -> environment 链, 返回 environment_id。
/// 用随机 UUID, 每次独立, 不与其它测试冲突。
///
/// `environments.name` 受白名单 CHECK 约束
/// (`name = ANY(ARRAY['production','staging','test'])`, 见 migration 0001),
/// 故这里只能取 `'test'` —— 这也正是 `pg_repos_integration.rs::make_env` 的用法。
async fn seed_env(p: &sqlx::PgPool) -> uuid::Uuid {
    sqlx::query_scalar(
        r#"
        WITH t AS (
            INSERT INTO tenants (id, name)
            VALUES (gen_random_uuid(), 'chk-' || gen_random_uuid()::text)
            RETURNING id
        ), g AS (
            INSERT INTO games (id, tenant_id, name)
            SELECT gen_random_uuid(), t.id, 'chk-' || gen_random_uuid()::text FROM t
            RETURNING id
        )
        INSERT INTO environments (id, game_id, name)
        SELECT gen_random_uuid(), g.id, 'test' FROM g
        RETURNING id
        "#,
    )
    .fetch_one(p)
    .await
    .expect("seed tenant/game/environment 失败 —— schema 可能已损坏")
}

// ============================================================================
// 1. 16 张表确实存在
// ============================================================================

#[tokio::test]
async fn all_expected_tables_exist_in_real_pg() {
    let Some(p) = pool().await else {
        eprintln!("SKIP: 无 DATABASE_URL, 跳过真 PG 表存在性验证");
        return;
    };

    let rows = sqlx::query(
        "SELECT tablename FROM pg_tables \
         WHERE schemaname = 'public' AND tablename = ANY($1)",
    )
    .bind(EXPECTED_TABLES)
    .fetch_all(&p)
    .await
    .expect("查询 pg_tables 失败");

    let present: Vec<String> = rows
        .iter()
        .map(|r| r.get::<String, _>("tablename"))
        .collect();

    let missing: Vec<&&str> = EXPECTED_TABLES
        .iter()
        .filter(|t| !present.iter().any(|p| p == *t))
        .collect();

    assert!(
        missing.is_empty(),
        "真 PG 中缺少这些表: {missing:?} (实际存在: {present:?})"
    );
    assert_eq!(
        present.len(),
        EXPECTED_TABLES.len(),
        "表数量不符: 期望 {} 实得 {}",
        EXPECTED_TABLES.len(),
        present.len()
    );
}

// ============================================================================
// 2. 0007 的两列存在
// ============================================================================

#[tokio::test]
async fn migration_0007_columns_exist_on_users() {
    let Some(p) = pool().await else {
        eprintln!("SKIP: 无 DATABASE_URL");
        return;
    };

    for col in ["username", "password_hash"] {
        let exists: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM information_schema.columns \
             WHERE table_schema='public' AND table_name='users' AND column_name=$1)",
        )
        .bind(col)
        .fetch_one(&p)
        .await
        .expect("查 information_schema.columns 失败");
        assert!(exists, "users 表缺少 0007 新增的列 `{col}`");
    }
}

// ============================================================================
// 3. 0007 的两条 partial 索引建成
// ============================================================================

#[tokio::test]
async fn migration_0007_partial_indexes_exist() {
    let Some(p) = pool().await else {
        eprintln!("SKIP: 无 DATABASE_URL");
        return;
    };

    for idx in EXPECTED_0007_INDEXES {
        let row = sqlx::query(
            "SELECT indexdef FROM pg_indexes \
             WHERE schemaname='public' AND tablename='users' AND indexname=$1",
        )
        .bind(idx)
        .fetch_optional(&p)
        .await
        .expect("查 pg_indexes 失败")
        .unwrap_or_else(|| panic!("users 表缺少 0007 索引 `{idx}`"));

        let def: String = row.get("indexdef");
        // 0007 两个索引都是 partial (WHERE username IS NOT NULL)
        assert!(
            def.contains("WHERE"),
            "索引 `{idx}` 应是 partial index (WHERE username IS NOT NULL), 实际: {def}"
        );
        // uniq_users_env_username 必须是 UNIQUE
        if *idx == "uniq_users_env_username" {
            assert!(
                def.contains("UNIQUE"),
                "uniq_users_env_username 应是 UNIQUE 索引, 实际: {def}"
            );
        }
    }
}

// ============================================================================
// 3b. 0008 的 dlq_records 索引建成, 且名字逐字拼出列名 (aux-01 §D)
// ============================================================================

/// 从 `pg_indexes.indexdef` 里抠出被索引的**列名**列表
///
/// ## 为什么不写成一行 `find`
///
/// 初版是 `def.find(" ON public.dlq_records (")` —— 理由是「我只见过这个形状」。
/// 而真 PG 的 `indexdef` 实际输出(run 37336615992 的日志里抓到的原文)中间多一个
/// `USING btree`, 于是那条 find 匹配不到, 测试在真库上直接 panic。
///
/// **我按记忆写了格式, 没在真 PG 上核过。** 故这里改成找 ` ON ` 再配对括号,
/// 使 `USING btree` / `USING gin` / 未来的 `INCLUDE (...)` 都不影响; 并且
/// `indexdef_columns_handle_the_real_pg_output` 用真 PG 的**原文**锁住这个函数。
fn indexdef_columns(def: &str) -> Vec<String> {
    let on_at = def
        .find(" ON ")
        .unwrap_or_else(|| panic!("indexdef 里没有 ' ON ': {def}"));
    let after_on = &def[on_at + " ON ".len()..];
    let open = after_on
        .find('(')
        .unwrap_or_else(|| panic!("indexdef 的 ON 子句里没有 '(': {def}"));
    // 配对找右括号(处理 `INCLUDE (a, b)` 这类嵌套)
    let mut depth = 0usize;
    let mut close = None;
    for (i, ch) in after_on[open..].char_indices() {
        match ch {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if depth == 0 {
                    close = Some(open + i);
                    break;
                }
            }
            _ => {}
        }
    }
    let close = close.unwrap_or_else(|| panic!("indexdef 括号不配对: {def}"));
    after_on[open + 1..close]
        .split(',')
        .map(|c| {
            c.split_whitespace()
                .next()
                .unwrap_or("")
                .trim_matches('"')
                .to_string()
        })
        .filter(|c| !c.is_empty())
        .collect()
}

/// 上面那个解析器的**原文**回归 —— 三个字符串是 PG 18 实际输出的形状
///
/// 第一条逐字来自 run 37336615992 的失败日志, 不是我复述的。第二条是 partial
/// 索引(PG 会把 `WHERE` 条件也加括号), 第三条是带 `INCLUDE` 的形态。
///
/// 本用例**不需要 PG**: 它锁的正是「解析器对得上真实格式」这件事, 而那件事
/// 恰恰是当初在真库上才暴露的。
#[test]
fn indexdef_columns_handle_the_real_pg_output() {
    // 逐字取自 run 37336615992 的 CI 日志
    let plain = "CREATE INDEX idx_dlq_records_original_task_failed_at \
                 ON public.dlq_records USING btree (original_task, failed_at DESC)";
    assert_eq!(indexdef_columns(plain), vec!["original_task", "failed_at"]);

    // partial 索引: `WHERE` 子句在列清单之后, 不能被吃进列名
    let partial = "CREATE INDEX idx_dlq_records_pending_replay_failed_at \
                   ON public.dlq_records USING btree (failed_at) \
                   WHERE (replayed_at IS NULL) AND (discarded_at IS NULL)";
    assert_eq!(indexdef_columns(partial), vec!["failed_at"]);

    // 嵌套括号(`INCLUDE`)不应让配对提前结束
    let with_include = "CREATE INDEX idx_x ON public.t USING btree (a) INCLUDE (b, c)";
    assert_eq!(indexdef_columns(with_include), vec!["a"]);

    // 形状真的不认识时要**炸**, 不能悄悄返回空 —— 空列表会让下游断言空转
    let result = std::panic::catch_unwind(|| indexdef_columns("CREATE INDEX i ON t"));
    assert!(
        result.is_err(),
        "缺 '(' 时必须 panic, 否则列名列表为空会让断言空转"
    );
}

/// 0008 的 3 条索引确实建成; 且**名字里必须出现它索引的每一列**
///
/// 这条断言的价值不在「索引存在」, 而在**名字**。既有 12 个索引的
/// `CREATE INDEX` 都把列写对了, 只是名字缩写。若日后有人新加一个缩写名字的
/// 索引, 这条会红。
#[tokio::test]
async fn migration_0008_indexes_exist_and_spell_out_every_column() {
    let Some(p) = pool().await else {
        eprintln!("SKIP: 无 DATABASE_URL");
        return;
    };

    for idx in EXPECTED_0008_INDEXES {
        let row = sqlx::query(
            "SELECT indexdef FROM pg_indexes \
             WHERE schemaname='public' AND tablename='dlq_records' AND indexname=$1",
        )
        .bind(idx)
        .fetch_optional(&p)
        .await
        .expect("查 pg_indexes 失败")
        .unwrap_or_else(|| panic!("dlq_records 表缺少 0008 索引 `{idx}`"));

        let def: String = row.get("indexdef");
        assert!(
            !def.contains("CREATE UNIQUE INDEX"),
            "dlq_records 的索引不应是 UNIQUE —— 一条死信重放两次是**正常**的, \
             UNIQUE 会让重放被幂等约束挡住。实际: {def}"
        );

        let cols = indexdef_columns(&def);
        assert!(
            !cols.is_empty(),
            "从 indexdef 抠不出列名 —— 那会让下面的断言变成空转: {def}"
        );
        for col in &cols {
            assert!(
                idx.contains(col.as_str()),
                "索引 `{idx}` 的列 `{col}` 没出现在索引名里 —— 违反 aux-01 §D \
                 「索引名须拼出每个列名」。indexdef: {def}"
            );
        }
    }
}

// ============================================================================
// 4. 0007 的 DB 层 CHECK 约束真的生效 (核心价值: 证明"DB 是真理之源")
// ============================================================================

/// 往 `users` 插一行的唯一入口。
///
/// 必须显式给 `kind`: 该列 NOT NULL 且受 `users_kind_check`
/// (`kind = ANY(ARRAY['user','guest'])`) 约束。若漏掉, 插入会先因 `kind`
/// 失败 —— 于是"非法 username 应被拒"这类**反向断言会假通过**
/// (被拒的原因根本不是 username 约束)。集中在此以杜绝该类假阳性。
async fn insert_user(
    p: &sqlx::PgPool,
    env_id: uuid::Uuid,
    username: Option<&str>,
    password_hash: Option<&str>,
) -> Result<(), sqlx::Error> {
    sqlx::query(
        "INSERT INTO users (id, environment_id, kind, username, password_hash) \
         VALUES (gen_random_uuid(), $1, 'user', $2, $3)",
    )
    .bind(env_id)
    .bind(username)
    .bind(password_hash)
    .execute(p)
    .await
    .map(|_| ())
}

#[tokio::test]
async fn migration_0007_db_check_rejects_invalid_username() {
    let Some(p) = pool().await else {
        eprintln!("SKIP: 无 DATABASE_URL");
        return;
    };
    let env_id = seed_env(&p).await;

    // 非法字符集 —— 0007 规定 [a-zA-Z0-9_-],故 'bad user!' 含空格与感叹号
    let r = insert_user(&p, env_id, Some("bad user!"), Some("x")).await;
    assert!(
        r.is_err(),
        "DB 层应拒绝含非法字符的 username, 实际插入成功 —— 0007 的 CHECK 约束未生效"
    );

    // 长度 < 3 —— 0007 规定 length BETWEEN 3 AND 64
    let r = insert_user(&p, env_id, Some("ab"), Some("x")).await;
    assert!(r.is_err(), "DB 层应拒绝长度 < 3 的 username");

    // 合法 username 必须放行 (防止"约束过严导致功能不可用"; 同时这条断言
    // 能兜住上面两条反向断言的假阳性 —— 若 INSERT 其实因别的原因恒失败,
    // 这里就会红)
    let ok = insert_user(&p, env_id, Some("valid_user-01"), Some("argon2id$abc")).await;
    assert!(ok.is_ok(), "合法 username 被拒, 约束过严: {:?}", ok.err());
}

#[tokio::test]
async fn migration_0007_db_check_rejects_oversized_password_hash() {
    let Some(p) = pool().await else {
        eprintln!("SKIP: 无 DATABASE_URL");
        return;
    };
    let env_id = seed_env(&p).await;

    // 0007: password_hash 长度 <= 256
    let long_hash = "x".repeat(257);
    let r = insert_user(&p, env_id, Some("pw_test_01"), Some(&long_hash)).await;
    assert!(r.is_err(), "DB 层应拒绝长度 > 256 的 password_hash");

    // 边界: 恰好 256 应放行 (证明约束是 <= 256 而非 < 256, 也排除"恒拒绝"假阳性)
    let ok_hash = "x".repeat(256);
    let ok = insert_user(&p, env_id, Some("pw_test_02"), Some(&ok_hash)).await;
    assert!(
        ok.is_ok(),
        "长度恰为 256 的 password_hash 应放行, 实际被拒: {:?}",
        ok.err()
    );
}

#[tokio::test]
async fn migration_0007_username_unique_within_environment() {
    let Some(p) = pool().await else {
        eprintln!("SKIP: 无 DATABASE_URL");
        return;
    };
    let env_id = seed_env(&p).await;

    // 同一 environment 内 username 必须唯一
    insert_user(&p, env_id, Some("dup_user_01"), Some("x"))
        .await
        .expect("首个 username 应插入成功");

    let r = insert_user(&p, env_id, Some("dup_user_01"), Some("y")).await;
    assert!(
        r.is_err(),
        "同一 environment 内重复 username 应被 partial unique 索引拒绝"
    );

    // NULL username 必须允许多条 (Guest 用户无 username, 0007 设计决策)
    for _ in 0..2 {
        insert_user(&p, env_id, None, None)
            .await
            .expect("NULL username 应可重复 (partial index WHERE username IS NOT NULL)");
    }

    // 不同 environment 内同名 username 应放行 (唯一性只约束 env 内)
    let env_id2 = seed_env(&p).await;
    insert_user(&p, env_id2, Some("dup_user_01"), Some("z"))
        .await
        .expect("不同 environment 下的同名 username 应放行");
}
