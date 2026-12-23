//! Lenient JSON field readers matching `contract.js` / `schema.py` semantics.
//! Invalid types fall back to the provided default and append a warning,
//! never aborting normalization unless the field is structurally invalid.

use std::collections::BTreeMap;
use std::sync::OnceLock;

use regex::Regex;
use serde_json::{Map, Value};

use crate::error::ConfigError;
use crate::limits::MAX_TEXT_LEN;

pub type Object = Map<String, Value>;
pub type Warnings = Vec<String>;

pub fn as_object<'a>(value: &'a Value, field: &str) -> Result<&'a Object, ConfigError> {
    value
        .as_object()
        .ok_or_else(|| ConfigError::InvalidField(format!("{field} 必须是对象")))
}

pub fn bool_field(
    obj: &Object,
    key: &str,
    default: bool,
    field: &str,
    warnings: &mut Warnings,
) -> bool {
    match obj.get(key) {
        None | Some(Value::Null) => default,
        Some(Value::Bool(v)) => *v,
        Some(_) => {
            warnings.push(format!("{field}.{key}: 非布尔值，已回退 {default}"));
            default
        }
    }
}

pub fn int_field(
    obj: &Object,
    key: &str,
    default: i64,
    low: i64,
    high: i64,
    field: &str,
    warnings: &mut Warnings,
) -> i64 {
    match obj.get(key) {
        None | Some(Value::Null) => default,
        Some(Value::Number(n)) if n.is_i64() || n.is_u64() => {
            let v = n.as_i64().unwrap_or(i64::MAX);
            let clamped = v.clamp(low, high);
            if clamped != v {
                warnings.push(format!(
                    "{field}.{key}: 超出 {low}~{high}，已钳制为 {clamped}"
                ));
            }
            clamped
        }
        Some(_) => {
            warnings.push(format!("{field}.{key}: 非整数，已回退 {default}"));
            default
        }
    }
}

pub fn lenient_int(value: &Value, default: i64, low: i64, high: i64) -> i64 {
    match value {
        Value::Number(n) if n.is_i64() || n.is_u64() => {
            n.as_i64().unwrap_or(i64::MAX).clamp(low, high)
        }
        Value::String(s) => s.trim().parse::<i64>().unwrap_or(default).clamp(low, high),
        _ => default,
    }
}

pub fn str_field(
    obj: &Object,
    key: &str,
    default: &str,
    field: &str,
    limit: usize,
    warnings: &mut Warnings,
) -> String {
    match obj.get(key) {
        None | Some(Value::Null) => default.to_owned(),
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            if trimmed.chars().count() > limit {
                warnings.push(format!("{field}.{key}: 超过 {limit} 字上限，已截断"));
                trimmed.chars().take(limit).collect()
            } else {
                trimmed.to_owned()
            }
        }
        Some(_) => {
            warnings.push(format!("{field}.{key}: 非字符串，已回退默认值"));
            default.to_owned()
        }
    }
}

pub fn str_list_field(
    obj: &Object,
    key: &str,
    field: &str,
    warnings: &mut Warnings,
) -> Option<Vec<String>> {
    match obj.get(key) {
        None | Some(Value::Null) => None,
        Some(Value::Array(items)) => Some(
            items
                .iter()
                .filter_map(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .collect(),
        ),
        Some(_) => {
            warnings.push(format!("{field}.{key}: 必须是字符串数组，已忽略"));
            None
        }
    }
}

pub fn string_array(
    obj: &Object,
    key: &str,
    field: &str,
    limit: usize,
    warnings: &mut Warnings,
) -> Option<Vec<String>> {
    let items = str_list_field(obj, key, field, warnings)?;
    if items.len() > limit {
        warnings.push(format!("{field}.{key}: 超过 {limit} 个上限，已截断"));
    }
    Some(items.into_iter().take(limit).collect())
}

pub fn i18n_field(
    obj: &Object,
    key: &str,
    field: &str,
    warnings: &mut Warnings,
) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    match obj.get(key) {
        None | Some(Value::Null) => {}
        Some(Value::String(s)) => {
            let s = s.trim();
            if !s.is_empty() {
                out.insert("zh".to_owned(), s.chars().take(MAX_TEXT_LEN).collect());
            }
        }
        Some(Value::Object(map)) => {
            for (lang, value) in map {
                if let Some(text) = value.as_str() {
                    let text = text.trim();
                    if !text.is_empty() {
                        out.insert(lang.clone(), text.chars().take(MAX_TEXT_LEN).collect());
                    }
                } else {
                    warnings.push(format!("{field}.{key}.{lang}: 非字符串，已忽略"));
                }
            }
        }
        Some(_) => warnings.push(format!("{field}.{key}: 必须是字符串或语言映射，已忽略")),
    }
    out
}

pub fn enum_field(
    obj: &Object,
    key: &str,
    default: &str,
    allowed: &[&str],
    field: &str,
    warnings: &mut Warnings,
) -> String {
    let value = str_field(obj, key, default, field, 64, warnings);
    if allowed.contains(&value.as_str()) {
        value
    } else {
        warnings.push(format!(
            "{field}.{key}: 非法枚举值 {value}，已回退 {default}"
        ));
        default.to_owned()
    }
}

pub fn urls_field(obj: &Object, key: &str, field: &str, warnings: &mut Warnings) -> Vec<String> {
    let Some(items) = str_list_field(obj, key, field, warnings) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items {
        if is_http_url(&item) {
            out.push(item);
        } else {
            warnings.push(format!("{field}.{key}: 忽略非 http(s) 地址"));
        }
    }
    out
}

pub fn is_http_url(value: &str) -> bool {
    http_url_re().is_match(value)
}

pub fn is_iptv_url(value: &str) -> bool {
    iptv_url_re().is_match(value)
}

pub fn version_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^\d+(?:\.\d+){0,3}$").expect("valid version regex"))
}

pub fn http_url_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)^https?://[^\s]+$").expect("valid url regex"))
}

fn iptv_url_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"(?i)^(https?|rtmp|rtsp|udp|mms|p2p)://[^\s]+$").expect("valid iptv url regex")
    })
}

pub fn is_expiring_github_asset(url: &str) -> bool {
    url.to_ascii_lowercase()
        .starts_with("https://release-assets.githubusercontent.com/")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_whitelists() {
        assert!(is_http_url("HTTPS://tv.1008618.xyz/api/config"));
        assert!(!is_http_url("javascript:alert(1)"));
        assert!(is_iptv_url("rtmp://live.example.com/stream"));
        assert!(is_iptv_url("udp://@239.1.1.1:1234"));
        assert!(!is_iptv_url("file:///etc/passwd"));
        assert!(is_expiring_github_asset(
            "https://release-assets.githubusercontent.com/a?se=1"
        ));
    }

    #[test]
    fn lenient_readers_fall_back_with_warnings() {
        let mut obj = Object::new();
        obj.insert("managed".into(), Value::String("true".into()));
        obj.insert("count".into(), Value::from(999));
        let mut warnings = Vec::new();
        assert!(!bool_field(&obj, "managed", false, "test", &mut warnings));
        assert_eq!(
            int_field(&obj, "count", 24, 0, 100, "test", &mut warnings),
            100
        );
        assert_eq!(warnings.len(), 2);
    }
}
