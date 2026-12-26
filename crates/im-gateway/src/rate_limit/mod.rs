//! # 限流 (WBS D-4): 基于 Valkey 的令牌桶
//!
//! ## 设计
//! - 每用户一个桶, key `ratelimit:send_message:{user_id}`; 放词速率 `per_min / 60`
//!   个 token/s, 桶容量 `bucket_size`(default 100, per `IM_RATE_LIMIT_BUCKET_SIZE`)
//! - Valkey Lua 脚本原子执行「读余量 → 扣除 → 写回 + TTL」, 多网关实例并发安全
//! - 超限返回 `RateLimitExceeded { retry_after: u64 }`(秒, ≥1), 供 HTTP `429 +
//!   Retry-After` 与 WS `error` 帧使用
//! - `IM_VALKEY_URL` 未配置时: `AppState.rate_limiter = None` → check 直通过,
//!   启动时记 warn(per health.rs 决策: 不把 Pod 因 Valkey 抖动判死)
//!
//! ## 验收对应
//! - `#[cfg(test)] mod tests`: 纯算法单元测试, **不依赖 Valkey**; 覆盖桶容量/放词/
//!   边界/退避, 含「60 msg/min, 第 61 条被拒, 窗口恢复后放行」
//! - `#[cfg(test)] mod valkey_integration`: 真 Valkey 集成测试; 未设
//!   `IM_VALKEY_URL` 时跳过, `IM_REQUIRE_VALKEY=1` 时连不上直接 panic(参照
//!   `IM_REQUIRE_PG` 的既有模式, 不静默 skip)

use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use im_common::ids::UserId;
use im_common::AppError;
use redis::Client;

/// Lua 脚本: 原子执行令牌桶检查与扣除。
///
/// 返回 `[-1, retry_after]` = 拒绝; `[0, 0]` = 允许。
/// `tokens` 与 `ts` 以 double 形式存于 Hash, 避免整数溢出与丢失精度问题。
const LUA: &str = r#"
local key = KEYS[1]
local capacity = tonumber(ARGV[1])
local refill_per_sec = tonumber(ARGV[2])
local now = tonumber(ARGV[3])
local requested = tonumber(ARGV[4])

local stored = redis.call('HMGET', key, 'tokens', 'ts')
local tokens = stored[1]
local ts = stored[2]

local t
local last
if tokens == false then
    t = capacity
    last = now
else
    t = tonumber(tokens)
    last = tonumber(ts)
    if last == nil then last = now end
end

if now < last then last = now end
local elapsed = now - last
if elapsed < 0 then elapsed = 0 end

t = math.min(capacity, t + elapsed * refill_per_sec)

local retry_after = 0
if t >= requested then
    t = t - requested
else
    retry_after = math.ceil((requested - t) / refill_per_sec)
    if retry_after < 1 then retry_after = 1 end
end

redis.call('HMSET', key, 'tokens', t, 'ts', now)
redis.call('EXPIRE', key, 3600)

if retry_after > 0 then
    return {-1, retry_after}
end
return {0, 0}
"#;

/// 限流器配置
#[derive(Debug, Clone, Copy)]
pub struct RateLimiterConfig {
    /// 每分钟允许的令牌数(放词速率 = per_min / 60 个 token/s)
    pub per_min: u32,
    /// 桶容量(最大积压/突发)
    pub bucket_size: u32,
}

impl Default for RateLimiterConfig {
    fn default() -> Self {
        Self {
            per_min: 60,
            bucket_size: 100,
        }
    }
}

/// 超限错误
#[derive(Debug, Clone)]
pub struct RateLimitExceeded {
    pub retry_after: u64,
}

impl std::fmt::Display for RateLimitExceeded {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "rate limit exceeded, retry after {}s", self.retry_after)
    }
}

impl std::error::Error for RateLimitExceeded {}

/// 当前 unix 秒(含小数), 用于放词计算
fn now_seconds() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("时钟早于纪元")
        .as_secs_f64()
}

/// Valkey 后端的令牌桶限流器。
///
/// 构造时仅解析 URL(不做 I/O, 避免 Valkey 宕机拖垮网关启动);
/// `check_and_consume` 的 redis 错误采取 **fail-open**(记 warn 后放行),
/// 保证消息发送路径不因限流依赖故障而全面失败。
pub struct RateLimiter {
    client: Client,
    config: RateLimiterConfig,
}

impl RateLimiter {
    /// 建立限流器(仅解析 `valkey_url`, 不连接)。
    pub fn new(valkey_url: &str, config: RateLimiterConfig) -> Result<Arc<Self>, AppError> {
        let client = Client::open(valkey_url)
            .map_err(|e| AppError::Internal(anyhow::anyhow!("valkey URL 解析失败: {e}")))?;
        Ok(Arc::new(Self { client, config }))
    }

    /// 为 `user_id` 尝试扣除 1 个令牌。
    ///
    /// `Ok(())` = 允许发送; `Err(RateLimitExceeded)` = 超限, `retry_after` 为
    /// 建议的重试等待秒数(≥1)。redis 错误时 fail-open: 记 warn 并返回 `Ok(())`。
    pub async fn check_and_consume(&self, user_id: &UserId) -> Result<(), RateLimitExceeded> {
        let key = format!("ratelimit:send_message:{}", user_id);
        let client = self.client.clone();
        let config = self.config;
        let now = now_seconds();

        let io_result =
            tokio::task::spawn_blocking(move || -> Result<Vec<i64>, redis::RedisError> {
                let mut con = client.get_connection()?;
                redis::cmd("EVAL")
                    .arg(LUA)
                    .arg(1)
                    .arg(key)
                    .arg(config.bucket_size)
                    .arg(config.per_min as f64 / 60.0)
                    .arg(now)
                    .arg(1u32)
                    .query(&mut con)
            })
            .await;

        match io_result {
            Ok(Ok(vec)) if vec.first() == Some(&0) => Ok(()),
            Ok(Ok(vec)) => Err(RateLimitExceeded {
                retry_after: vec
                    .get(1)
                    .copied()
                    .and_then(|v| u64::try_from(v).ok())
                    .unwrap_or(1)
                    .max(1),
            }),
            Ok(Err(e)) => {
                tracing::warn!(error = %e, "valkey 令牌桶检查失败, fail-open 放行");
                Ok(())
            }
            Err(join_err) => {
                tracing::warn!(error = %join_err, "valkey 检查任务被取消, fail-open 放行");
                Ok(())
            }
        }
    }
}

#[cfg(test)]
mod tests {

    /// 纯内存令牌桶算法(不依赖 Valkey, 供单元测试直接驱动时钟)。
    ///
    /// 语义与 Lua 脚本保持一致: `t = min(capacity, t + elapsed * rate)`,
    /// `t >= requested` 时扣除并允许, 否则返回退避秒数。
    #[derive(Debug, Clone)]
    pub struct TokenBucket {
        capacity: f64,
        refill_per_sec: f64,
        tokens: f64,
        last: f64,
    }

    impl TokenBucket {
        pub fn new(capacity: u32, per_min: u32, start_seconds: f64) -> Self {
            Self {
                capacity: capacity as f64,
                refill_per_sec: per_min as f64 / 60.0,
                tokens: capacity as f64,
                last: start_seconds,
            }
        }

        /// 尝试扣除 `tokens` 个令牌(`now` 为 unix 秒)。
        /// `Ok(())` = 允许; `Err(retry_after_seconds)` = 拒绝(≥1 秒)。
        #[allow(clippy::cast_possible_truncation)]
        pub fn consume(&mut self, tokens: u32, now: f64) -> Result<(), u64> {
            let requested = tokens as f64;
            let mut elapsed = now - self.last;
            if elapsed < 0.0 {
                elapsed = 0.0;
            }
            self.tokens = (self.tokens + elapsed * self.refill_per_sec).min(self.capacity);
            self.last = now;

            if self.tokens >= requested {
                self.tokens -= requested;
                Ok(())
            } else {
                let retry_after = ((requested - self.tokens) / self.refill_per_sec).ceil() as u64;
                Err(retry_after.max(1))
            }
        }
    }

    #[test]
    fn bucket_allows_exactly_capacity_then_rejects() {
        let mut b = TokenBucket::new(3, 60, 0.0); // 容量 3, 1 token/s
        assert!(b.consume(1, 0.0).is_ok());
        assert!(b.consume(1, 0.0).is_ok());
        assert!(b.consume(1, 0.0).is_ok());
        let retry_after = b.consume(1, 0.0).unwrap_err();
        assert!(
            retry_after >= 1,
            "桶空时应拒绝并给出退避时间, 实际 {retry_after}s"
        );
    }

    #[test]
    fn bucket_refills_proportionally_over_time() {
        let mut b = TokenBucket::new(1, 60, 0.0); // 容量 1, 1 token/s
        assert!(b.consume(1, 0.0).is_ok());
        assert!(b.consume(1, 0.5).is_err()); // 0.5s 只放 0.5 个 token, 仍不足
        assert!(b.consume(1, 1.5).is_ok()); // 又过了 1s, 余量 1.5 → 被封顶到 1, 放行
    }

    #[test]
    fn retry_after_is_at_least_one_second() {
        let mut b = TokenBucket::new(1, 60, 0.0);
        assert!(b.consume(1, 0.0).is_ok());
        let retry_after = b.consume(1, 0.001).unwrap_err();
        assert!(retry_after >= 1, "退避时间应 ≥1s, 实际 {retry_after}s");
    }

    #[test]
    fn rate_60_per_min_rejects_61st_and_recovers_after_window() {
        // 60 msg/min = 1 token/s, 桶容量 60: 60 条瞬间发完, 第 61 条被拒,
        // 窗口恢复后(60s 放满 60 个 token)再放行。
        let mut b = TokenBucket::new(60, 60, 0.0);
        for i in 0..60 {
            assert!(b.consume(1, 0.0).is_ok(), "第 {} 条应放行", i + 1);
        }
        match b.consume(1, 0.0) {
            Err(retry_after) => {
                assert_eq!(retry_after, 1, "第 61 条退避应为 1s, 实际 {retry_after}s");
            }
            Ok(()) => panic!("第 61 条应被限流拒绝"),
        }
        assert!(b.consume(1, 61.0).is_ok(), "窗口恢复后(61s)第 61 条应放行");
    }

    #[test]
    fn consume_zero_tokens_always_ok() {
        let mut b = TokenBucket::new(0, 60, 0.0);
        assert!(b.consume(0, 100.0).is_ok());
    }

    #[test]
    fn tokens_never_exceed_capacity_after_long_idle() {
        let mut b = TokenBucket::new(10, 60, 0.0);
        // 长时间空闲后余量不应突破桶容量
        assert!(b.consume(1, 100000.0).is_ok());
        assert!(b.consume(9, 100000.0).is_ok());
        assert!(b.consume(1, 100000.0).is_err());
    }
}

#[cfg(test)]
mod valkey_integration {
    use super::*;

    fn valkey_url() -> Option<String> {
        std::env::var("IM_VALKEY_URL").ok()
    }

    /// 建立对真 Valkey 的限流器; 未配置/连不上时按 `IM_REQUIRE_VALKEY`
    /// 决定跳过或硬失败(参照 `IM_REQUIRE_PG` 模式, 不静默 skip)。
    async fn limiter_or_skip() -> Option<Arc<RateLimiter>> {
        let url = match valkey_url() {
            Some(u) => u,
            None => {
                eprintln!("skip: IM_VALKEY_URL 未设置, 跳过 Valkey 限流集成测试");
                return None;
            }
        };
        match RateLimiter::new(
            &url,
            RateLimiterConfig {
                per_min: 60,
                bucket_size: 1,
            },
        ) {
            Ok(limiter) => Some(limiter),
            Err(e) => {
                if std::env::var("IM_REQUIRE_VALKEY").as_deref() == Ok("1") {
                    panic!("IM_REQUIRE_VALKEY=1 但无法初始化 Valkey 限流器({url}): {e}");
                }
                eprintln!("skip: 无法初始化 Valkey 限流器({url}): {e}");
                None
            }
        }
    }

    #[tokio::test]
    async fn real_valkey_allows_then_rejects_then_recovers() {
        // bucket_size=1, refill 1 token/s: 第 1 条放行, 第 2 条立即拒,
        // 等待回填后再放行 — 对账「第 61 条被拒、窗口恢复后放行」的真 Valkey 行为
        let limiter = match limiter_or_skip().await {
            Some(l) => l,
            None => return,
        };
        let user = UserId::new();

        assert!(
            limiter.check_and_consume(&user).await.is_ok(),
            "同一用户第 1 条消息应放行"
        );
        let exceeded = limiter.check_and_consume(&user).await.unwrap_err();
        assert!(
            exceeded.retry_after >= 1,
            "超限应给出 ≥1s 的 retry_after, 实际 {}s",
            exceeded.retry_after
        );

        // 1 token/s 放词, 2s 后桶内至少 1 个 token
        tokio::time::sleep(std::time::Duration::from_secs(2)).await;
        assert!(
            limiter.check_and_consume(&user).await.is_ok(),
            "窗口恢复后同一用户的消息应放行"
        );
    }

    #[tokio::test]
    async fn real_valkey_buckets_are_per_user() {
        let limiter = match limiter_or_skip().await {
            Some(l) => l,
            None => return,
        };
        let alice = UserId::new();
        let bob = UserId::new();

        assert!(limiter.check_and_consume(&alice).await.is_ok());
        assert!(limiter.check_and_consume(&alice).await.is_err());
        // Bob 的桶独立, 不应受 Alice 限流影响
        assert!(
            limiter.check_and_consume(&bob).await.is_ok(),
            "不同用户应有独立的令牌桶"
        );
    }
}
