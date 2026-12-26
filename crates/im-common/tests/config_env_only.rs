//! 生产配置路径的端到端证明 (2026-10-03 新增)
//!
//! ## 这条测试存在的理由
//!
//! 2026-10-03 之前, `config.rs` 的测试**只覆盖「必填字段缺失 → Err」**。
//! 也就是说: 「四个必填环境变量都给了, 配置能不能真的加载出来」这件事
//! **从未被任何测试验证过**。而 `AppConfig::load()` 恰恰是 `main.rs` 调用的
//! 那个入口, 它传 `config_dir = None` —— **生产环境不读任何 TOML 文件**,
//! 配置的唯一来源就是环境变量。
//!
//! 实测结果: 加载**失败**, 报
//! `invalid type: found string "v1:somekey", expected a sequence for key
//! "default.jwt_signing_keys"`。即 `jwt_signing_keys: Vec<SigningKeyConfig>`
//! 这个**必填**字段结构上无法从扁平环境变量字符串喂进去 —— 于是
//! **im-gateway 在容器里必然启动失败**。这就是 `deploy/k3s/dev/` 清单
//! 从未端到端跑过的根因: 它不是「还没跑」, 是「跑必然红」。
//!
//! 修复见 `env_value_to_toml` 的文档: `[` / `{` 开头的值原样透传。
//! 本测试即该修复的护栏 —— 若哪天有人「顺手简化」掉透传分支, 这里立刻变红。

use im_common::config::{AppConfig, EventPublisherKind};
use std::fs;
use std::path::PathBuf;

/// 设置一组环境变量并在结束后恢复原值。
///
/// 用 `Mutex` 串行化: 这些测试改的是**进程级**环境变量, 同进程内并行跑会
/// 互相污染(env 在多数平台上是进程全局的, 且测试线程共享它)。
static ENV_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

struct EnvGuard {
    saved: Vec<(String, Option<String>)>,
    _lock: std::sync::MutexGuard<'static, ()>,
}

impl EnvGuard {
    fn set(pairs: &[(&str, &str)]) -> Self {
        let lock = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let saved = pairs
            .iter()
            .map(|(k, _)| ((*k).to_string(), std::env::var(k).ok()))
            .collect();
        for (k, v) in pairs {
            std::env::set_var(k, v);
        }
        Self { saved, _lock: lock }
    }

    /// **先清掉环境里全部 `IM_` 变量**, 再只设给定的那些
    ///
    /// ## 为什么需要「清掉全部」
    ///
    /// `AppConfig::load_from_paths` 会把**每一个** `IM_` 前缀变量都吃进去
    /// (小写成 TOML 键后合并进 figment)。所以环境里若本来就有一个
    /// `IM_POSTGRES_URL`(CI 的 test-integration job 就设了), 它会替调用方
    /// 「补上」那个字段 —— 于是「调用方根本没设对」这件事被环境**遮住**,
    /// 守卫就恒绿了。
    ///
    /// 这正是本仓吃过的那类亏: 少设一个变量, 门禁照样报绿, 而真正跑的时候
    /// 是硬失败。故凡是要断言「这一组变量**自己**够不够」的用例, 都必须
    /// 先把环境清干净 —— 否则它断言的其实不是自己以为的那件事。
    fn set_exclusive(pairs: &[(&str, &str)]) -> Self {
        let lock = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // 1) 全部 `IM_*` 存下来并删掉
        let mut saved: Vec<(String, Option<String>)> = std::env::vars()
            .filter(|(k, _)| k.starts_with("IM_"))
            .map(|(k, v)| (k, Some(v)))
            .collect();
        for (k, _) in &saved {
            std::env::remove_var(k);
        }
        // 2) 设给定的那些。`IM_` 前缀的原值已在第 1 步存过, 别重复存
        //    (否则 drop 时会恢复两次, 值虽相同但属于多余动作)。
        for (k, v) in pairs {
            if !k.starts_with("IM_") {
                saved.push(((*k).to_string(), std::env::var(k).ok()));
            }
            std::env::set_var(k, v);
        }
        Self { saved, _lock: lock }
    }
}

impl Drop for EnvGuard {
    fn drop(&mut self) {
        for (k, v) in std::mem::take(&mut self.saved) {
            match v {
                Some(v) => std::env::set_var(&k, v),
                None => std::env::remove_var(&k),
            }
        }
    }
}

/// 容器里实际会给的四个必填变量(名字取自 `AppConfig` 的字段名, 非清单里的写法)
#[test]
fn env_only_config_loads_with_structured_fields_as_json() {
    let _g = EnvGuard::set(&[
        ("IM_HTTP_PORT", "8080"),
        ("IM_POSTGRES_URL", "postgres://im:im@postgres:5432/im"),
        (
            "IM_JWT_SIGNING_KEYS",
            r#"[{"kid":"v1","key":"k1","active":true},{"kid":"v2","key":"k2","active":false}]"#,
        ),
        ("IM_REFRESH_PEPPER", "pepper-value"),
        (
            "IM_EVENT_PUBLISHER",
            r#"{"kind":"nats","nats_url":"nats://nats:4222"}"#,
        ),
    ]);

    let cfg =
        AppConfig::load_from_paths(None, None).expect("仅环境变量(无 TOML)必须能加载出完整配置");

    assert_eq!(cfg.http_port, 8080);
    assert_eq!(cfg.postgres_url, "postgres://im:im@postgres:5432/im");
    assert_eq!(cfg.refresh_pepper_plain(), "pepper-value");

    // Vec 字段: 两个 key 都进来了, 且 active 标志被正确解析
    assert_eq!(cfg.jwt_signing_keys.len(), 2, "双密钥都要加载");
    assert_eq!(cfg.jwt_signing_keys[0].kid, "v1");
    assert!(cfg.jwt_signing_keys[0].active);
    assert!(!cfg.jwt_signing_keys[1].active, "active=false 必须被尊重");
    // 派生方法走的是 active 过滤, 顺带证明签名密钥选择可用
    assert_eq!(cfg.active_signing_keys().len(), 1);

    // 嵌套 struct 字段: 不需要 IM__ 嵌套命名法
    assert_eq!(
        cfg.event_publisher.nats_url.as_deref(),
        Some("nats://nats:4222")
    );
}

/// `server_secrets` 是 `HashMap<EnvironmentId, Secret<String>>` —— 同样只能靠
/// JSON 透传。HMAC 验签(`IdentityService::verify_server_signature`)依赖它,
/// 所以它在容器里配不上 = S2S token exchange 在容器里必然不可用。
#[test]
fn env_only_config_loads_server_secrets_map() {
    let env_uuid = "7c9e6679-7425-40de-944b-e07fc1f90ae7";
    let _g = EnvGuard::set(&[
        ("IM_HTTP_PORT", "8080"),
        ("IM_POSTGRES_URL", "postgres://im:im@postgres:5432/im"),
        ("IM_JWT_SIGNING_KEYS", r#"[{"kid":"v1","key":"k1"}]"#),
        ("IM_REFRESH_PEPPER", "pepper-value"),
        (
            "IM_SERVER_SECRETS",
            &format!("{{\"{env_uuid}\":\"s2e-secret\"}}"),
        ),
        ("IM_EVENT_PUBLISHER", r#"{"kind":"stub"}"#),
    ]);

    let cfg = AppConfig::load_from_paths(None, None).expect("server_secrets 也要能从 env 配");
    let env_id: im_common::ids::EnvironmentId = env_uuid.parse().expect("uuid");
    assert_eq!(
        cfg.server_secret(&env_id),
        Some("s2e-secret"),
        "按 env_id 取 server secret 必须拿得到(HMAC 验签依赖)"
    );
}

/// 回归锁: 标量走原来的类型推断, **没有**因为加了 JSON 透传而改变。
#[test]
fn scalar_env_values_keep_their_inferred_types() {
    let _g = EnvGuard::set(&[
        ("IM_HTTP_PORT", "9999"),
        ("IM_POSTGRES_URL", "postgres://test:***@localhost/test"),
        ("IM_JWT_SIGNING_KEYS", r#"[{"kid":"v1","key":"k1"}]"#),
        ("IM_REFRESH_PEPPER", "test-pepper"),
        ("IM_REFRESH_TOKEN_TTL_SECONDS", "12345"),
        ("IM_MAX_MESSAGE_SIZE_BYTES", "2048"),
        ("IM_EVENT_PUBLISHER", r#"{"kind":"stub"}"#),
    ]);

    let cfg = AppConfig::load_from_paths(None, None).expect("标量路径未回归");
    assert_eq!(cfg.http_port, 9999, "整数字符串仍是整数, 不是字符串");
    assert_eq!(cfg.refresh_token_ttl_seconds, 12345);
    assert_eq!(cfg.max_message_size_bytes, 2048);
}

/// 写坏的 JSON 必须**报错**, 不能被静默接受成别的东西。
///
/// 「静默改写配置」比「启动失败」危险得多: 后者一眼可见, 前者会让服务用着
/// 一份**没人预期**的配置跑起来(比如签名密钥解析成了空数组 → 所有 token
/// 都验不过, 或者更糟: 解析成了某个默认值)。
#[test]
fn malformed_json_env_value_is_rejected_not_silently_accepted() {
    let _g = EnvGuard::set(&[
        ("IM_HTTP_PORT", "8080"),
        ("IM_POSTGRES_URL", "postgres://im:im@postgres:5432/im"),
        ("IM_JWT_SIGNING_KEYS", r#"[{"kid":"v1","key":}]"#), // 坏 JSON
        ("IM_REFRESH_PEPPER", "pepper-value"),
    ]);

    let r = AppConfig::load_from_paths(None, None);
    assert!(r.is_err(), "坏的 JSON 必须让配置加载失败, 不能被静默接受");
}

// ============================================================================
// ST 启动脚本 ↔ 配置契约 的对齐 (2026-10-21)
// ============================================================================
//
// ## 这条测试在守什么
//
// 2026-10-21 实测: `tests/scripts/start_im_gateway_mock.ps1` 设的是
// `IM_GATEWAY__HTTP__BIND` / `IM_GATEWAY__DB__DSN` /
// `IM_GATEWAY__AUTH__JWT_SECRET` 一类**从未存在过**的变量名, 而
// `AppConfig` 的 4 个必填字段一个都填不上 -> 网关**必然** `exit(78)` ->
// ST 层(healthz 冒烟)从来没跑通过。
//
// 之所以能静默这么久: `config.rs` 把每个 `IM_` 前缀变量小写成 TOML 键, 而
// serde **没有** `deny_unknown_fields` —— 不存在的键被**静默丢弃**, 不报错、
// 不生效。脚本看起来「配好了」, 网关却起不来。
//
// 契约何时变的: `83ec871 feat(im-common, im-gateway): D-1 AppConfig::load() +
// main.rs wire-up`; 脚本何时写的: `a612adb feat(tests): tests/ 目录`
// (2026-08-31)。**脚本比契约早**, 此后只被 `7ab38fb`(加 UTF-8 BOM)碰过。
// `tests/README.md:194` 自己写着「start_im_gateway_mock.ps1 **未实测启动**」。
//
// 故这里把「脚本设的变量名」与「配置契约要的变量名」**对起来**: 抠出脚本里
// 所有 `$env:IM_XXX =`, 只设这些(且**先清掉环境里已有的全部 `IM_*`** ——
// 否则 CI 预设的 `IM_POSTGRES_URL` 会把「脚本没设对」这件事遮住, 恒绿),
// 然后断言 `AppConfig::load_from_paths` 能加载出完整配置。
//
// 路径用 `CARGO_MANIFEST_DIR` 拼绝对路径, **不能**写相对路径: cargo 跑集成
// 测试时把 CWD 设成**包根**(`crates/im-common/`)而非 workspace 根。
// 同 `crates/im-gateway/tests/audit_precondition.rs` 的同一处教训。

/// ST 启动脚本的路径
fn st_start_script() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("tests")
        .join("scripts")
        .join("start_im_gateway_mock.ps1")
}

fn read_st_start_script() -> String {
    let p = st_start_script();
    fs::read_to_string(&p).unwrap_or_else(|e| panic!("读不到 {}: {e}", p.display()))
}

/// 抠出脚本里设置的全部 `$env:IM_XXX =` 变量名(去重、排序)
fn script_im_env_var_names(script: &str) -> Vec<String> {
    let mut names: Vec<String> = Vec::new();
    for line in script.lines() {
        let line = line.trim();
        let Some(rest) = line.strip_prefix("$env:") else {
            continue;
        };
        let Some((name, _)) = rest.split_once('=') else {
            continue;
        };
        let name = name.trim();
        // 只收 `IM_` 前缀 —— `RUST_LOG` 之类不属于配置契约
        if name.starts_with("IM_") {
            names.push(name.to_string());
        }
    }
    names.sort();
    names.dedup();
    names
}

/// ST 启动脚本设的那组 env 变量, 必须**恰好**够 `AppConfig` 加载出来
#[test]
fn st_start_script_env_vars_alone_satisfy_the_config_contract() {
    let script = read_st_start_script();
    let names = script_im_env_var_names(&script);

    // 契约要求的变量 + 一个**合法**的样例值(脚本里的是 PowerShell 表达式,
    // 不能直接拿来喂, 故这里给等价的字面量)
    const REQUIRED: &[(&str, &str)] = &[
        ("IM_HTTP_PORT", "18080"),
        (
            "IM_POSTGRES_URL",
            "postgres://leo19@127.0.0.1:5544/postgres",
        ),
        (
            "IM_JWT_SIGNING_KEYS",
            r#"[{"kid":"v1","key":"k1","active":true}]"#,
        ),
        ("IM_REFRESH_PEPPER", "pepper-value"),
        ("IM_EVENT_PUBLISHER", r#"{"kind":"stub","nats_url":""}"#),
    ];

    // (a) 脚本里出现、而这里不认识的变量 -> 契约可能变了, 必须显式处理。
    //     这条同时挡住「虚构变量名」那一类回归: `IM_GATEWAY__DB__DSN` 之类
    //     既填不上必填字段, 又会被 serde 静默丢弃 —— 正是 2026-10-21 那条缺陷。
    for n in &names {
        assert!(
            REQUIRED.iter().any(|(k, _)| *k == n.as_str()),
            "ST 启动脚本设了本测试不认识的配置变量 {n}。\n\
             若 `AppConfig` 新增了必填字段(或改了名), 请在这里补上 —— \
             否则脚本会少设一个变量, 而网关会 exit(78)。\n\
             脚本里设置的 IM_ 变量: {names:?}"
        );
    }

    // (b) 这里要求、脚本里却没有的 -> 脚本漏设, 网关必缺字段
    for (k, _) in REQUIRED {
        assert!(
            names.iter().any(|n| n.as_str() == *k),
            "ST 启动脚本**没有**设 {k}。\n\
             网关的 4 个必填字段缺一个就会 exit(78), 而 ST 层会静默变成 \
             「起不来」。\n\
             脚本里设置的 IM_ 变量: {names:?}"
        );
    }

    // (c) 真的加载一次: 环境里其它 `IM_*` 全部清掉, 只留脚本设的这几个。
    //     这一步是本测试的**主体** —— (a)/(b) 只比较名字, 这里才证明
    //     「这组变量自己就够」。
    let _g = EnvGuard::set_exclusive(REQUIRED);

    let cfg = AppConfig::load_from_paths(None, None)
        .expect("ST 启动脚本设的 env 变量必须能加载出完整配置 —— 否则网关 exit(78)");

    assert_eq!(cfg.http_port, 18080, "端口必须来自 IM_HTTP_PORT");
    assert_eq!(
        cfg.postgres_url, "postgres://leo19@127.0.0.1:5544/postgres",
        "DSN 必须来自 IM_POSTGRES_URL"
    );
    assert_eq!(cfg.refresh_pepper_plain(), "pepper-value");
    assert_eq!(
        cfg.jwt_signing_keys.len(),
        1,
        "签名密钥必须从 JSON 数组喂进来"
    );
    assert_eq!(cfg.jwt_signing_keys[0].kid, "v1");
    assert_eq!(
        cfg.event_publisher.kind,
        EventPublisherKind::Stub,
        "事件发布器必须从 IM_EVENT_PUBLISHER 的 JSON 喂进来"
    );
}
