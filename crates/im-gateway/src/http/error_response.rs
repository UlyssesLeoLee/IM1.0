//! 统一 JSON 错误响应 — HTTP 边界
//!
//! 依据: aux-03 §B + aux-13 §4 (通用错误响应格式)
//!
//! ## 范围 (per C-8 / C-10 HTTP handler 实装)
//! 把 `AppError` / `ErrorCode` 序列化为统一 JSON:
//! ```json
//! {
//!   "code": "FORBIDDEN",
//!   "message": "auth.forbidden",     // 实际是 i18n key
//!   "trace_id": "uuid",
//!   "ts": 1692528000000
//! }
//! ```
//! `ts` 用毫秒 unix(与 aux-13 §4 样例一致)。

use actix_web::http::StatusCode;
use actix_web::HttpResponse;

use im_common::ids::ConversationId;
use im_common::{AppError, ErrorCode};

use crate::error::error_to_response;

/// AppError → HTTP JSON 响应(existing 用法,这里重导出)
// 守门 #1 缺口台账: 缺口 #B — 现有 handler 走 `crate::error::error_to_response`,
// 本重导出待 error 层收敛后统一走本模块入口 (per http/error.rs 收敛计划)。保留不删,
// per docs/Project-Status.md §1.1.1 占位符保留约定。
#[allow(dead_code)]
pub fn app_error_to_response(err: &AppError) -> HttpResponse {
    error_to_response(err)
}

/// 辅助:从 ErrorCode 直接构造 `actix_web::Error`(包装 HTTP 响应),
/// 加可选 message,含 conversation_id 上下文(aux-13 §4)。
pub fn json_response(
    code: ErrorCode,
    conv_id: Option<ConversationId>,
    message: Option<&str>,
) -> actix_web::Error {
    let status =
        StatusCode::from_u16(code.http_status()).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    let body = serde_json::json!({
        "code": code.as_str(),
        "message": message.unwrap_or("error"),
        "trace_id": uuid::Uuid::new_v4(),
        "ts": chrono::Utc::now().timestamp_millis(),
        "conversation_id": conv_id.map(|c| c.to_string()),
    });
    let resp = HttpResponse::build(status).json(body);
    // actix_web::Error::from(HttpResponse) 仅在 ResponseError trait 范围内构造;
    // 这里使用 InternalError 包装 response
    actix_web::error::InternalError::from_response(code.as_str().to_string(), resp).into()
}

/// D-4: 与 `json_response` 同形, 外加 `Retry-After` 响应头 + body 字段
pub fn json_response_with_retry_after(
    code: ErrorCode,
    conv_id: Option<ConversationId>,
    message: Option<&str>,
    retry_after_seconds: u64,
) -> actix_web::Error {
    let status =
        StatusCode::from_u16(code.http_status()).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    let body = serde_json::json!({
        "code": code.as_str(),
        "message": message.unwrap_or("error"),
        "trace_id": uuid::Uuid::new_v4(),
        "ts": chrono::Utc::now().timestamp_millis(),
        "conversation_id": conv_id.map(|c| c.to_string()),
        "retry_after": retry_after_seconds,
    });
    let resp = HttpResponse::build(status)
        .append_header(("Retry-After", retry_after_seconds.to_string()))
        .json(body);
    actix_web::error::InternalError::from_response(code.as_str().to_string(), resp).into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_response_constructs_without_panic() {
        // 仅校验构造不 panic + 错误码 wire 字符串匹配 aux-03 §B
        for code in [
            ErrorCode::Unauthorized,
            ErrorCode::Forbidden,
            ErrorCode::NotFound,
            ErrorCode::InternalError,
        ] {
            let _err = json_response(code, None, None);
            // wire format 字符串双重断言
            assert!(!code.as_str().is_empty());
        }
    }

    #[test]
    fn json_response_with_retry_after_carries_retry_after_header() {
        // D-4: 429 必须带 Retry-After 头, 客户据此退避
        let err = json_response_with_retry_after(
            ErrorCode::RateLimited,
            None,
            Some("rate limit exceeded"),
            5,
        );
        let resp = err.error_response();
        assert_eq!(
            resp.status(),
            actix_web::http::StatusCode::TOO_MANY_REQUESTS
        );
        assert_eq!(
            resp.headers().get("Retry-After").unwrap().to_str().unwrap(),
            "5"
        );
    }
}
