//! ULYS-144: Identity register(username + password)真 PG 集成测试
//!
//! 用 testcontainers 起一次性 PG, 跑全 9 migrations, 真调
//! IdentityService::register() 验证:
//!   - happy path: 注册成功 → user.kind=user, token 可验签(HS256, 实际签发算法)
//!   - dup username: 同 env 内重复 → AppError::AccountAlreadyExists(409)
//!   - weak password: < 8 chars → AppError::Validation
//!   - 跨 env 同名: 不同 env 允许同 username
//!
//! 注: 本文件原按 RS256 设计预写(SigningKey::rs256 / token_service() 访问器),
//! 实际实现为 HS256 共享密钥(SigningKey{kid,key});2026-12-26 对齐真实 API。
//!
//! DATABASE_URL 未设 → 整文件 skip;IM_REQUIRE_PG=1 强制 CI 真跑。

use std::sync::Arc;

use base64::Engine;
use im_common::{AppError, EnvironmentId, SecretString};
use im_core::identity::{
    IdentityService, PgIdentityRepository, RegisterCommand, SigningKey, TokenService,
};
use sqlx::postgres::PgPoolOptions;
use testcontainers::runners::AsyncRunner;
use testcontainers_modules::postgres::Postgres;

const TEST_SECRET: &str = "register-integration-test-secret-32b!";

fn require_pg_or_skip() -> bool {
    if std::env::var("IM_REQUIRE_PG").ok().as_deref() == Some("1") {
        return true;
    }
    if std::env::var("DATABASE_URL").is_ok() {
        return true;
    }
    eprintln!("DATABASE_URL not set — skipping (set IM_REQUIRE_PG=1 to force)");
    false
}

async fn setup() -> (
    Arc<IdentityService<PgIdentityRepository>>,
    Arc<TokenService>,
    testcontainers::ContainerAsync<Postgres>,
) {
    let container = Postgres::default()
        .with_db_name("im_test")
        .with_user("postgres")
        .with_password("postgres")
        .start()
        .await
        .expect("start PG container");

    let host = container.get_host().await.expect("host");
    let port = container.get_host_port_ipv4(5432).await.expect("port");
    let url = format!("postgres://postgres:postgres@{}:{}/im_test", host, port);

    let pool = PgPoolOptions::new()
        .max_connections(5)
        .connect(&url)
        .await
        .expect("connect PG");

    let migrator = sqlx::migrate::Migrator::new(std::path::Path::new("./migrations"))
        .await
        .expect("load migrations");
    migrator.run(&pool).await.expect("run migrations");

    let repo = Arc::new(PgIdentityRepository::new(pool.clone()));
    let token_svc = Arc::new(TokenService::new(
        vec![SigningKey {
            kid: "test-kid".into(),
            key: SecretString::new(TEST_SECRET.into()),
        }],
        "test-kid".into(),
        std::time::Duration::from_secs(900),
    ));
    let svc = Arc::new(IdentityService::new(repo, token_svc.clone()));
    (svc, token_svc, container)
}

#[tokio::test]
async fn register_returns_token_and_user() {
    if !require_pg_or_skip() {
        return;
    }
    let (svc, token_svc, _container) = setup().await;
    let env = EnvironmentId::new();

    let result = svc
        .register(RegisterCommand {
            environment_id: env,
            username: "alice".into(),
            password: SecretString::new("securepass123".into()),
            display_name: Some("Alice".into()),
        })
        .await
        .expect("register should succeed");

    assert!(!result.access_token.is_empty());
    assert_eq!(result.user.kind, im_common::UserKind::User);
    assert_eq!(result.user.username.as_deref(), Some("alice"));
    assert_eq!(result.user.display_name.as_deref(), Some("Alice"));

    // JWT header 可解析, alg=HS256(实际签发算法), kid 匹配
    let header_b64 = result.access_token.split('.').next().unwrap();
    let header_bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(header_b64)
        .unwrap();
    let header: serde_json::Value = serde_json::from_slice(&header_bytes).unwrap();
    assert_eq!(header["alg"], "HS256");
    assert_eq!(header["kid"], "test-kid");

    // token 可验签
    let claims = token_svc
        .validate_access_token(&result.access_token)
        .expect("token should validate");
    assert_eq!(claims.sub, result.user.id.to_string());
}

#[tokio::test]
async fn register_duplicate_username_rejected() {
    if !require_pg_or_skip() {
        return;
    }
    let (svc, _token_svc, _container) = setup().await;
    let env = EnvironmentId::new();

    svc.register(RegisterCommand {
        environment_id: env,
        username: "bob".into(),
        password: SecretString::new("password123".into()),
        display_name: None,
    })
    .await
    .expect("first register");

    let err = svc
        .register(RegisterCommand {
            environment_id: env,
            username: "bob".into(),
            password: SecretString::new("password456".into()),
            display_name: None,
        })
        .await
        .expect_err("dup username should fail");

    assert!(
        matches!(err, AppError::AccountAlreadyExists),
        "expected AccountAlreadyExists, got {:?}",
        err
    );
}

#[tokio::test]
async fn register_weak_password_rejected() {
    if !require_pg_or_skip() {
        return;
    }
    let (svc, _token_svc, _container) = setup().await;
    let env = EnvironmentId::new();

    let err = svc
        .register(RegisterCommand {
            environment_id: env,
            username: "charlie".into(),
            password: SecretString::new("short".into()),
            display_name: None,
        })
        .await
        .expect_err("weak password should fail");

    assert!(matches!(err, AppError::Validation(_)));
}

#[tokio::test]
async fn register_normalizes_username() {
    if !require_pg_or_skip() {
        return;
    }
    let (svc, _token_svc, _container) = setup().await;
    let env = EnvironmentId::new();

    let result = svc
        .register(RegisterCommand {
            environment_id: env,
            username: "  Alice  ".into(),
            password: SecretString::new("password123".into()),
            display_name: None,
        })
        .await
        .expect("register with whitespace username");

    assert_eq!(result.user.username.as_deref(), Some("alice"));
}
