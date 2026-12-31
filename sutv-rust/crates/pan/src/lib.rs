//! Pure-function share-link parsing and probe classification for the four
//! supported pan providers. No network I/O lives here: the Dart side performs
//! the HTTPS request while this crate owns the host allowlist, URL normalization
//! and structured result mapping.
//!
//! Keeping the allowlist in Rust means the C ABI (`parse_pan_share`,
//! `classify_pan_probe`) and any future native caller share one contract.

use serde::{Deserialize, Serialize};

const MAX_INPUT_LEN: usize = 1024;
const MAX_PASSWORD_LEN: usize = 32;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PanProvider {
    Quark,
    Uc,
    Baidu,
    Aliyun,
}

impl PanProvider {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Quark => "quark",
            Self::Uc => "uc",
            Self::Baidu => "baidu",
            Self::Aliyun => "aliyun",
        }
    }

    /// HTTPS hosts allowed for share links. No bare IP, no private/loopback
    /// range, no arbitrary redirect target.
    fn from_host(host: &str) -> Option<Self> {
        match host {
            "pan.quark.cn" => Some(Self::Quark),
            "pan.uc.cn" | "drive.uc.cn" => Some(Self::Uc),
            "pan.baidu.com" => Some(Self::Baidu),
            "www.aliyundrive.com" | "alipan.com" => Some(Self::Aliyun),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PanShare {
    pub provider: String,
    pub normalized_url: String,
    pub share_id: String,
    pub password: String,
    pub supported: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum PanCheckStatus {
    Valid,
    Expired,
    NeedPassword,
    Unsupported,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PanProbe {
    pub status: PanCheckStatus,
    pub provider: String,
    pub http_status: u16,
    pub reason: String,
}

/// Rejects malformed or unsafe input before any network call is attempted.
pub fn parse_share_url(input: &str, password: Option<&str>) -> Result<PanShare, String> {
    let text = input.trim();
    if text.is_empty() || text.len() > MAX_INPUT_LEN {
        return Err("invalid share url length".to_owned());
    }
    if text.chars().any(|c| c.is_control()) {
        return Err("control character in share url".to_owned());
    }
    let (scheme, rest) = text
        .split_once("://")
        .ok_or_else(|| "only https share urls are allowed".to_owned())?;
    if !scheme.eq_ignore_ascii_case("https") {
        return Err("only https share urls are allowed".to_owned());
    }
    // A fragment is never part of the share identity; strip it before reading
    // the authority/query so `#x?pwd=1` cannot leak into the share path.
    let rest = rest.split('#').next().unwrap_or(rest);
    let authority_end = rest.find(['/', '?']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.contains('@') {
        return Err("userinfo is not allowed in share url".to_owned());
    }
    let (host, port) = match authority.split_once(':') {
        Some((host, port)) => (host, Some(port)),
        None => (authority, None),
    };
    let host = host.to_ascii_lowercase();
    let Some(provider) = PanProvider::from_host(&host) else {
        return Ok(PanShare {
            provider: String::new(),
            normalized_url: String::new(),
            share_id: String::new(),
            password: String::new(),
            supported: false,
        });
    };
    if port.is_some_and(|p| p != "443") {
        return Err("only the default https port is allowed".to_owned());
    }

    let remainder = &rest[authority_end..];
    let (path, query) = match remainder.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (remainder, None),
    };
    let share_id = path
        .strip_prefix("/s/")
        .and_then(|s| s.split('/').next())
        .unwrap_or("");
    if share_id.is_empty()
        || share_id.len() > 128
        || !share_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return Err("share id not found in url".to_owned());
    }

    let pwd = password
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .or_else(|| {
            query.and_then(|q| {
                q.split('&').find_map(|pair| {
                    let (key, value) = pair.split_once('=')?;
                    (key == "pwd" || key == "sin").then_some(value)
                })
            })
        })
        .unwrap_or("");
    if pwd.len() > MAX_PASSWORD_LEN
        || !pwd
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return Err("invalid share password".to_owned());
    }

    Ok(PanShare {
        provider: provider.as_str().to_owned(),
        normalized_url: format!("https://{host}/s/{share_id}"),
        share_id: share_id.to_owned(),
        password: pwd.to_owned(),
        supported: true,
    })
}

/// Maps one HTTP probe result into a user-facing status with a traceable reason.
pub fn classify_probe(provider: &str, http_status: u16, body_hint: &str) -> PanProbe {
    let known = matches!(provider, "quark" | "uc" | "baidu" | "aliyun");
    if !known {
        return PanProbe {
            status: PanCheckStatus::Unsupported,
            provider: provider.to_owned(),
            http_status,
            reason: "unsupported pan provider".to_owned(),
        };
    }
    let hint = body_hint.to_ascii_lowercase();
    let needs_password_hint = hint.contains("pwd")
        || hint.contains("password")
        || hint.contains("提取码")
        || hint.contains("密码");
    let (status, reason) = match http_status {
        200 | 302 | 304 => {
            if needs_password_hint {
                (
                    PanCheckStatus::NeedPassword,
                    "share page requires an access code".to_owned(),
                )
            } else {
                (PanCheckStatus::Valid, "share link reachable".to_owned())
            }
        }
        401 | 403 => (
            PanCheckStatus::NeedPassword,
            "provider rejected the request; login or access code may be required".to_owned(),
        ),
        404 | 410 => (
            PanCheckStatus::Expired,
            "share link is missing or expired".to_owned(),
        ),
        429 => (
            PanCheckStatus::Error,
            "provider rate limited the request; retry later".to_owned(),
        ),
        _ => (
            PanCheckStatus::Error,
            format!("unexpected provider response: {http_status}"),
        ),
    };
    PanProbe {
        status,
        provider: provider.to_owned(),
        http_status,
        reason,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_all_four_providers_and_normalizes_query() {
        let cases = [
            (
                "https://pan.quark.cn/s/abc123?pwd=ab12",
                "quark",
                "pan.quark.cn",
                "abc123",
                "ab12",
            ),
            (
                "https://pan.uc.cn/s/uc_9A?pwd=12cd",
                "uc",
                "pan.uc.cn",
                "uc_9A",
                "12cd",
            ),
            (
                "https://pan.baidu.com/s/1B2c3D?pwd=4e5f",
                "baidu",
                "pan.baidu.com",
                "1B2c3D",
                "4e5f",
            ),
            (
                "https://www.aliyundrive.com/s/XyZ_01",
                "aliyun",
                "www.aliyundrive.com",
                "XyZ_01",
                "",
            ),
        ];
        for (url, provider, host, id, pwd) in cases {
            let parsed = parse_share_url(url, None).unwrap();
            assert!(parsed.supported);
            assert_eq!(parsed.provider, provider);
            assert_eq!(parsed.normalized_url, format!("https://{host}/s/{id}"));
            assert_eq!(parsed.share_id, id);
            assert_eq!(parsed.password, pwd);
        }
    }

    #[test]
    fn explicit_password_wins_and_unknown_host_is_unsupported() {
        let parsed = parse_share_url("https://pan.quark.cn/s/abc123", Some("1234")).unwrap();
        assert_eq!(parsed.password, "1234");
        let unsupported = parse_share_url("https://example.com/s/abc123", None).unwrap();
        assert!(!unsupported.supported);
    }

    #[test]
    fn rejects_unsafe_inputs() {
        for bad in [
            "http://pan.quark.cn/s/abc123",
            "https://127.0.0.1/s/abc123",
            "https://user@pan.quark.cn/s/abc123",
            "https://pan.quark.cn:8443/s/abc123",
            "https://pan.quark.cn/s/abc123\r\nX-Injected: 1",
            "https://pan.quark.cn/s/",
            "",
        ] {
            let result = parse_share_url(bad, None);
            assert!(
                result.is_err() || !result.unwrap().supported,
                "should reject: {bad}"
            );
        }
        assert!(parse_share_url("https://pan.quark.cn/s/abc123", Some("bad pwd")).is_err());
    }

    #[test]
    fn classifies_probe_outcomes() {
        assert_eq!(
            classify_probe("quark", 200, "ok").status,
            PanCheckStatus::Valid
        );
        assert_eq!(
            classify_probe("uc", 200, "请输入提取码").status,
            PanCheckStatus::NeedPassword
        );
        assert_eq!(
            classify_probe("baidu", 403, "").status,
            PanCheckStatus::NeedPassword
        );
        assert_eq!(
            classify_probe("aliyun", 404, "").status,
            PanCheckStatus::Expired
        );
        assert_eq!(
            classify_probe("quark", 410, "").status,
            PanCheckStatus::Expired
        );
        assert_eq!(
            classify_probe("quark", 429, "").status,
            PanCheckStatus::Error
        );
        assert_eq!(
            classify_probe("other", 200, "").status,
            PanCheckStatus::Unsupported
        );
    }

    #[test]
    fn scheme_is_case_insensitive_and_fragment_is_ignored() {
        let upper =
            parse_share_url("HTTPS://PAN.QUARK.CN/s/AbC_1?pwd=x9#frag?pwd=bad", None).unwrap();
        assert!(upper.supported);
        assert_eq!(upper.provider, "quark");
        assert_eq!(upper.normalized_url, "https://pan.quark.cn/s/AbC_1");
        assert_eq!(upper.password, "x9");

        // Fragment-only query must not be parsed as a password.
        let fragment = parse_share_url("https://pan.quark.cn/s/abc123#x?pwd=12ab", None).unwrap();
        assert_eq!(fragment.password, "");
        assert_eq!(fragment.normalized_url, "https://pan.quark.cn/s/abc123");

        // Explicit default port is accepted; an empty host is unsupported.
        assert!(
            parse_share_url("https://pan.uc.cn:443/s/uc1", None)
                .unwrap()
                .supported
        );
        assert!(
            !parse_share_url("https:///s/abc123", None)
                .unwrap()
                .supported
        );
    }
}
