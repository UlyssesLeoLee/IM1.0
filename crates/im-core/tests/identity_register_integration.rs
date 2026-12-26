//! ULYS-144 / C-3: IdentityService::register(username + password)真 PG 集成测试
//!
//! 依据: SRS §11 IM-ID-001 + 132-wbs.md C-3 验收
//!
//! 覆盖:
//!   1. happy path: 注册成功 → TokenPair(expires_in=900),access token 可被
//!      独立 TokenService 验签(HS256 共享密钥,实际签发算法),claims.sub/env 正确;
//!      DB 中 user.kind='user' 且 password_hash 非空
//!   2. dup username: 同 env 内重复 → AppError::AccountAlreadyExists(HTTP 409)
//!   3. weak password: < 8 chars → AppError::Validation,且不落库
//!   4. 跨 env 同名: 不同 env 允许同 username(username 唯一性是 per-env 的)
//!
//! 注: 本文件原按 RS256 + testcontainers 预写(SigningKey::rs256 / token_service()
//! 访问器 / PgIdentityRepository 均不存在);2026-12-26 对齐真实 API:
//! HS256 SigningKey{kid,key} + PgUserRepository/PgDeviceSessionRepository,
//! 与 identity_authenticate_integration.rs 同一真 PG 口径。
//!
//! 用法: 需要 PG 18.6 在 127.0.0.1:5544(或 DATABASE_URL)
//!   bash scripts/apply_migrations.sh
//!   DATABASE_URL=postgres://leo19@127.0.0.1:5544/postgres \
//!     cargo test -p im-core --test identity_register_integration -- --test-threads=1
//!
//! DATABASE_URL 未设且 IM_REQUIRE_PG != 1 → 每个用例跳过(本地无 PG 不红);
//! CI Integration job 设 DATABASE_URL + IM_REQUIRE_PG=1 强制真跑。

use chrono::Duration as ChronoDuration;
use secrecy::SecretString;
use sqlx::PgPool;
use std::env;
use std::sync::Arc;
use uuid::Uuid;

use im_common::ids::EnvironmentId;
use im_common::AppError;
use im_core::identity::pg::{PgDeviceSessionRepository, PgUserRepository};
use im_core::identity::service::{IdentityService, RegisterCommand};
use im_core::identity::token::{SigningKey, TokenService};

fn database_url() -> String {
    env::var("DATABASE_URL").unwrap_or_else(|_| "postgres://leo19@127.0.0.1:5544/postgres".into())
}

/// DATABASE_URL 已设 → 真跑;IM_REQUIRE_PG=1 → 强制真跑(用默认 URL);否则跳过。
fn pg_required_or_skip() -> bool {
    if env::var("DATABASE_URL").is_ok() {
        return true;
    }
    if env::var("IM_REQUIRE_PG").ok().as_deref() == Some("1") {
        return true;
    }
    eprintln!("skip: DATABASE_URL not set and IM_REQUIRE_PG != 1");
    false
}

async fn pool() -> PgPool {
    sqlx::postgres::PgPoolOptions::new()
        .max_connections(50)
        .acquire_timeout(std::time::Duration::from_secs(60))
        .connect(&database_url())
        .await
        .expect("failed to connect to PG 18.6 (run scripts/apply_migrations.sh first)")
}

/// 建独立 tenant/game/env(不预置用户 — register 自己建)
async fn make_env() -> EnvironmentId {
    let p = pool().await;
    let env_id: Uuid = sqlx::query_scalar(
        r#"
        WITH t AS (
            INSERT INTO tenants (id, name) VALUES (gen_random_uuid(), 'c3-tenant-' || gen_random_uuid()::text)
            RETURNING id
        ), g AS (
            INSERT INTO games (id, tenant_id, name)
            SELECT gen_random_uuid(), t.id, 'c3-game-' || gen_random_uuid()::text FROM t
            RETURNING id
        )
        INSERT INTO environments (id, game_id, name)
        SELECT gen_random_uuid(), g.id, 'test' FROM g
        RETURNING id
        "#,
    )
    .fetch_one(&p)
    .await
    .expect("make_env failed");
    EnvironmentId(env_id)
}

/// 构建 IdentityService + TokenService(15min access TTL,单 HS256 key)
async fn build_service() -> (
    IdentityService<PgUserRepository, PgDeviceSessionRepository>,
    Arc<TokenService>,
) {
    let key = SigningKey {
        kid: "c3-v1".into(),
        key: SecretString::new(
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".into(),
        ),
    };
    let token_service = Arc::new(TokenService::new(
        vec![key],
        ChronoDuration::seconds(900),
        SecretString::new("test-pepper-not-used-for-hs256".into()),
    ));
    let user_repo = PgUserRepository::new(pool().await);
    let device_repo = PgDeviceSessionRepository::new(pool().await);
    let svc = IdentityService::new(
        user_repo,
        device_repo,
        token_service.clone(),
        Default::default(),
    );
    (svc, token_service)
}

fn cmd(env_id: EnvironmentId, username: &str, password: &str) -> RegisterCommand {
    RegisterCommand {
        environment_id: env_id,
        username: username.into(),
        password: password.into(),
        display_name: Some(username.into()),
    }
}

// =============================================================================
// 1. Happy path
// =============================================================================

#[tokio::test(flavor = "current_thread")]
async fn register_happy_path_issues_verifiable_token_pair() {
    if !pg_required_or_skip() {
        return;
    }
    let env_id = make_env().await;
    let (svc, _) = build_service().await;

    let pair = svc
        .register(cmd(env_id, "alice_reg", "CorrectHorseBatteryStaple!1"))
        .await
        .expect("register should succeed");

    assert_eq!(pair.expires_in, 900, "Access TTL must be 15min (900s)");
    assert!(!pair.access_token.0.is_empty());
    assert!(!pair.refresh_token.0.is_empty());

    // 独立 TokenService(同 key)验签 — 证明签发用的是 HS256 共享密钥
    let (_, verifier) = build_service().await;
    let claims = verifier
        .validate_access_token(&pair.access_token.0)
        .expect("freshly-issued access token must validate");
    assert_eq!(claims.sub, pair.user_id.0.to_string());
    assert_eq!(claims.env, env_id.0.to_string());
    assert_eq!(claims.exp - claims.iat, 900);

    // DB 落库: kind='user' + password_hash 非空(argon2id)
    let p = pool().await;
    let (kind, has_hash): (String, bool) =
        sqlx::query_as("SELECT kind, password_hash IS NOT NULL FROM users WHERE id = $1")
            .bind(pair.user_id.0)
            .fetch_one(&p)
            .await
            .expect("registered user must exist");
    assert_eq!(kind, "user");
    assert!(has_hash, "password user must have password_hash");
}

// =============================================================================
// 2. dup username → 409 AccountAlreadyExists
// =============================================================================

#[tokio::test(flavor = "current_thread")]
async fn register_duplicate_username_same_env_returns_account_already_exists() {
    if !pg_required_or_skip() {
        return;
    }
    let env_id = make_env().await;
    let (svc, _) = build_service().await;

    svc.register(cmd(env_id, "dup_user", "CorrectHorseBatteryStaple!1"))
        .await
        .expect("first register should succeed");

    let err = svc
        .register(cmd(env_id, "dup_user", "AnotherStrongPassword!2"))
        .await
        .expect_err("second register with same username must fail");
    assert!(
        matches!(err, AppError::AccountAlreadyExists),
        "dup username must map to AccountAlreadyExists (409), got: {err:?}"
    );
}

// =============================================================================
// 3. weak password → Validation,不落库
// =============================================================================

#[tokio::test(flavor = "current_thread")]
async fn register_weak_password_rejected_and_not_persisted() {
    if !pg_required_or_skip() {
        return;
    }
    let env_id = make_env().await;
    let (svc, _) = build_service().await;

    let err = svc
        .register(cmd(env_id, "weak_pwd_user", "short"))
        .await
        .expect_err("weak password must be rejected");
    assert!(
        matches!(err, AppError::Validation(_)),
        "weak password must map to Validation, got: {err:?}"
    );

    let p = pool().await;
    let count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM users WHERE environment_id = $1 AND username = $2",
    )
    .bind(env_id.0)
    .bind("weak_pwd_user")
    .fetch_one(&p)
    .await
    .expect("count query");
    assert_eq!(count, 0, "rejected register must not persist a user");
}

// =============================================================================
// 4. 跨 env 同名允许
// =============================================================================

#[tokio::test(flavor = "current_thread")]
async fn register_same_username_different_env_allowed() {
    if !pg_required_or_skip() {
        return;
    }
    let env_a = make_env().await;
    let env_b = make_env().await;
    let (svc, _) = build_service().await;

    let pair_a = svc
        .register(cmd(env_a, "cross_env_user", "CorrectHorseBatteryStaple!1"))
        .await
        .expect("register in env A should succeed");
    let pair_b = svc
        .register(cmd(env_b, "cross_env_user", "CorrectHorseBatteryStaple!1"))
        .await
        .expect("same username in env B must be allowed (per-env uniqueness)");
    assert_ne!(pair_a.user_id.0, pair_b.user_id.0);
}
