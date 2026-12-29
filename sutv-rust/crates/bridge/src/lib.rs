//! Stable C ABI for the SUTV core.
//!
//! All input and output is UTF-8 JSON. Output buffers are heap-allocated by
//! Rust and MUST be released with [`sutv_string_free`] by the caller.
//! No panic may cross the FFI boundary (`catch_unwind` wraps every call).

#[cfg(feature = "jni")]
pub mod jni;

use std::ffi::{CStr, c_char};
use std::panic::catch_unwind;

use serde_json::{Value, json};
use sutv_contract::{Library, PanLibrary, normalize_document};
use sutv_iptv::{expand_iptv_channels, parse_m3u, parse_txt, parse_xmltv};
use sutv_settings::{apply_mirror_prefix, resolve_manifest_url, select_download};
use sutv_vod::{expand_pan, expand_vod_sites};

pub const SUTV_OK: i32 = 0;
pub const SUTV_ERR_INPUT: i32 = 1;
pub const SUTV_ERR_CONTRACT: i32 = 2;
pub const SUTV_ERR_INTERNAL: i32 = 3;

/// Owned UTF-8 JSON buffer returned to the caller.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct SutvBuffer {
    pub ptr: *mut u8,
    pub len: usize,
}

impl SutvBuffer {
    /// An empty buffer slot (null pointer, zero length) safe to pass to [`sutv_call`].
    pub fn empty() -> Self {
        Self {
            ptr: std::ptr::null_mut(),
            len: 0,
        }
    }

    fn from_string(text: String) -> Self {
        // Exact-size Box<[u8]> so `sutv_string_free` reconstructs the same layout.
        let boxed: Box<[u8]> = text.into_bytes().into_boxed_slice();
        let len = boxed.len();
        let ptr = Box::into_raw(boxed) as *mut u8;
        Self { ptr, len }
    }
}

/// Free a buffer previously returned by [`sutv_call`].
///
/// # Safety
/// `buf` must be either [`SutvBuffer::empty`] or a buffer produced by
/// [`sutv_call`] that has not been freed yet, and must not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sutv_string_free(buf: SutvBuffer) {
    if buf.ptr.is_null() {
        return;
    }
    // SAFETY: caller upholds the contract above; `ptr` came from a Vec<u8>
    // with capacity `len` that was forgotten in `SutvBuffer::from_string`.
    unsafe {
        let slice = std::ptr::slice_from_raw_parts_mut(buf.ptr, buf.len);
        drop(Box::from_raw(slice));
    }
}

/// Dispatch one core operation with UTF-8 JSON input.
///
/// # Safety
/// `op` and `input_json` must be valid NUL-terminated C strings; `out` must be
/// a valid writable pointer to a `SutvBuffer` (or null to discard output).
/// Every returned non-empty buffer must be released via [`sutv_string_free`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sutv_call(
    op: *const c_char,
    input_json: *const c_char,
    out: *mut SutvBuffer,
) -> i32 {
    let result = catch_unwind(|| {
        if op.is_null() || input_json.is_null() {
            return (SUTV_ERR_INPUT, "null op or input".to_owned());
        }
        // SAFETY: caller guarantees NUL-terminated strings for the duration of this call.
        let (op_str, input_str) = unsafe {
            match (
                CStr::from_ptr(op).to_str(),
                CStr::from_ptr(input_json).to_str(),
            ) {
                (Ok(o), Ok(i)) => (o, i),
                _ => return (SUTV_ERR_INPUT, "invalid UTF-8 input".to_owned()),
            }
        };
        match dispatch(op_str, input_str) {
            Ok(value) => (SUTV_OK, value.to_string()),
            Err((code, msg)) => (code, json!({"error": msg}).to_string()),
        }
    });
    let (code, text) = match result {
        Ok(pair) => pair,
        Err(_) => (
            SUTV_ERR_INTERNAL,
            json!({"error": "internal panic"}).to_string(),
        ),
    };
    if !out.is_null() {
        // SAFETY: caller guarantees `out` is a valid writable SutvBuffer slot.
        unsafe { *out = SutvBuffer::from_string(text) };
    }
    code
}

fn dispatch(op: &str, input: &str) -> Result<Value, (i32, String)> {
    let args: Value = serde_json::from_str(input).map_err(|e| (SUTV_ERR_INPUT, e.to_string()))?;
    match op {
        "normalize_document" => {
            let (doc, warnings) =
                normalize_document(&args).map_err(|e| (SUTV_ERR_CONTRACT, e.to_string()))?;
            Ok(json!({"document": doc, "warnings": warnings}))
        }
        "expand_iptv_channels" => {
            let doc = sutv_contract::normalize_document(
                args.get("document")
                    .ok_or_else(|| (SUTV_ERR_INPUT, "missing document".to_owned()))?,
            )
            .map_err(|e| (SUTV_ERR_CONTRACT, e.to_string()))?
            .0;
            let library: Option<Library> = args
                .get("library")
                .filter(|v| !v.is_null())
                .map(|v| serde_json::from_value(v.clone()))
                .transpose()
                .map_err(|e: serde_json::Error| (SUTV_ERR_INPUT, e.to_string()))?;
            Ok(serde_json::to_value(
                expand_iptv_channels(&doc, library.as_ref())
                    .map_err(|e| (SUTV_ERR_CONTRACT, e.to_string()))?,
            )
            .unwrap())
        }
        "expand_vod_sites" => {
            let doc = sutv_contract::normalize_document(
                args.get("document")
                    .ok_or_else(|| (SUTV_ERR_INPUT, "missing document".to_owned()))?,
            )
            .map_err(|e| (SUTV_ERR_CONTRACT, e.to_string()))?
            .0;
            let library: Option<Library> = args
                .get("library")
                .filter(|v| !v.is_null())
                .map(|v| serde_json::from_value(v.clone()))
                .transpose()
                .map_err(|e: serde_json::Error| (SUTV_ERR_INPUT, e.to_string()))?;
            Ok(serde_json::to_value(expand_vod_sites(&doc, library.as_ref())).unwrap())
        }
        "expand_pan" => {
            let doc = sutv_contract::normalize_document(
                args.get("document")
                    .ok_or_else(|| (SUTV_ERR_INPUT, "missing document".to_owned()))?,
            )
            .map_err(|e| (SUTV_ERR_CONTRACT, e.to_string()))?
            .0;
            let library: Option<PanLibrary> = args
                .get("panLibrary")
                .filter(|v| !v.is_null())
                .map(|v| serde_json::from_value(v.clone()))
                .transpose()
                .map_err(|e: serde_json::Error| (SUTV_ERR_INPUT, e.to_string()))?;
            Ok(serde_json::to_value(expand_pan(&doc, library.as_ref())).unwrap())
        }
        "parse_m3u" => {
            let content = args
                .get("content")
                .and_then(Value::as_str)
                .ok_or_else(|| (SUTV_ERR_INPUT, "missing content".to_owned()))?;
            Ok(serde_json::to_value(parse_m3u(content)).unwrap())
        }
        "parse_txt" => {
            let content = args
                .get("content")
                .and_then(Value::as_str)
                .ok_or_else(|| (SUTV_ERR_INPUT, "missing content".to_owned()))?;
            Ok(serde_json::to_value(parse_txt(content)).unwrap())
        }
        "parse_xmltv" => {
            let content = args
                .get("content")
                .and_then(Value::as_str)
                .ok_or_else(|| (SUTV_ERR_INPUT, "missing content".to_owned()))?;
            match parse_xmltv(content) {
                Ok(guide) => Ok(json!({"guide": guide})),
                Err(e) => Ok(json!({"error": e.to_string()})),
            }
        }
        "resolve_update" => {
            let doc = sutv_contract::normalize_document(
                args.get("document")
                    .ok_or_else(|| (SUTV_ERR_INPUT, "missing document".to_owned()))?,
            )
            .map_err(|e| (SUTV_ERR_CONTRACT, e.to_string()))?
            .0;
            let update = &doc.sections.update;
            let base = args
                .get("configBaseUrl")
                .and_then(Value::as_str)
                .unwrap_or("");
            let abi = args.get("abi").and_then(Value::as_str).unwrap_or("");
            let github_manifest = args
                .get("githubManifestUrl")
                .and_then(Value::as_str)
                .unwrap_or("");
            let manifest = resolve_manifest_url(update, base).or_else(|| {
                if update.source == "mirror" {
                    apply_mirror_prefix(github_manifest, &update.mirror_prefix)
                } else {
                    None
                }
            });
            Ok(json!({
                "manifestUrl": manifest,
                "downloadUrl": select_download(update, abi),
                "versionNum": update.version_num,
            }))
        }
        "parse_pan_share" => {
            let url = args
                .get("url")
                .and_then(Value::as_str)
                .ok_or_else(|| (SUTV_ERR_INPUT, "missing url".to_owned()))?;
            let password = args.get("password").and_then(Value::as_str);
            let share =
                sutv_pan::parse_share_url(url, password).map_err(|e| (SUTV_ERR_INPUT, e))?;
            Ok(serde_json::to_value(share).unwrap())
        }
        "classify_pan_probe" => {
            let provider = args.get("provider").and_then(Value::as_str).unwrap_or("");
            let http_status = args.get("httpStatus").and_then(Value::as_u64).unwrap_or(0) as u16;
            let body_hint = args.get("bodyHint").and_then(Value::as_str).unwrap_or("");
            Ok(
                serde_json::to_value(sutv_pan::classify_probe(provider, http_status, body_hint))
                    .unwrap(),
            )
        }
        "rank_vod_sites" => {
            let doc = sutv_contract::normalize_document(
                args.get("document")
                    .ok_or_else(|| (SUTV_ERR_INPUT, "missing document".to_owned()))?,
            )
            .map_err(|e| (SUTV_ERR_CONTRACT, e.to_string()))?
            .0;
            let local_stats: std::collections::HashMap<String, sutv_vod::LocalSiteStats> = args
                .get("localStats")
                .filter(|v| !v.is_null())
                .map(|v| serde_json::from_value(v.clone()))
                .transpose()
                .map_err(|e| (SUTV_ERR_INPUT, e.to_string()))?
                .unwrap_or_default();
            let enabled = args
                .get("enabled")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let now_ms = args.get("nowMs").and_then(Value::as_i64).unwrap_or(0);
            let ordered: Vec<&str> =
                sutv_vod::rank_sites(&doc.sections.vod, &local_stats, enabled, now_ms)
                    .into_iter()
                    .map(|site| site.id.as_str())
                    .collect();
            Ok(json!({"orderedIds": ordered}))
        }
        other => Err((SUTV_ERR_INPUT, format!("unknown op: {other}"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    fn call(op: &str, input: &str) -> (i32, String) {
        let c_op = CString::new(op).unwrap();
        let c_in = CString::new(input).unwrap();
        let mut buf = SutvBuffer::empty();
        // SAFETY: valid C strings and a writable buffer slot; returned buffer freed below.
        let code = unsafe { sutv_call(c_op.as_ptr(), c_in.as_ptr(), &mut buf) };
        let text = if buf.ptr.is_null() {
            String::new()
        } else {
            // SAFETY: buf came from sutv_call and is freed right after.
            unsafe {
                let s = std::str::from_utf8(std::slice::from_raw_parts(buf.ptr, buf.len))
                    .unwrap()
                    .to_owned();
                sutv_string_free(buf);
                s
            }
        };
        (code, text)
    }

    #[test]
    fn normalize_and_expand_via_c_abi() {
        let doc = json!({"schemaVersion": 1, "revision": 3, "sections": {
            "pan": {"prefsFile": "NewWxovFw_preferences.xml",
                    "entries": [{"key": "wx_uc_cookie", "value": "sid=1"}]}
        }})
        .to_string();
        let (code, text) = call("normalize_document", &doc);
        assert_eq!(code, SUTV_OK);
        assert!(text.contains("NewWxovFw_preferences.xml"));

        let (code, text) = call(
            "expand_pan",
            &json!({"document": serde_json::from_str::<Value>(&doc).unwrap()}).to_string(),
        );
        assert_eq!(code, SUTV_OK);
        assert!(text.contains("NewWexFnw_preferences.xml"));
        assert!(text.contains("wex_ucpan_cookie"));
    }

    #[test]
    fn error_paths_never_panic() {
        let (code, text) = call("normalize_document", "not json");
        assert_eq!(code, SUTV_ERR_INPUT);
        assert!(text.contains("error"));

        let (code, _) = call("unknown_op", "{}");
        assert_eq!(code, SUTV_ERR_INPUT);

        let c_op = CString::new("parse_m3u").unwrap();
        // SAFETY: deliberately passing null input to verify the input guard.
        let code = unsafe { sutv_call(c_op.as_ptr(), std::ptr::null(), std::ptr::null_mut()) };
        assert_eq!(code, SUTV_ERR_INPUT);
    }

    #[test]
    fn pan_ops_via_c_abi() {
        let (code, text) = call(
            "parse_pan_share",
            &json!({"url": "https://pan.quark.cn/s/abc123?pwd=12ab"}).to_string(),
        );
        assert_eq!(code, SUTV_OK);
        assert!(text.contains("\"provider\":\"quark\""));
        assert!(text.contains("\"supported\":true"));

        let (code, text) = call(
            "classify_pan_probe",
            &json!({"provider": "baidu", "httpStatus": 404}).to_string(),
        );
        assert_eq!(code, SUTV_OK);
        assert!(text.contains("\"status\":\"expired\""));
    }

    #[test]
    fn rank_vod_sites_via_c_abi() {
        let doc = json!({"schemaVersion": 1, "sections": {"vod": {
            "sources": [{"id": "v1", "name": "A", "mode": "sites"}],
            "sites": [
                {"id": "s1", "sourceId": "v1", "name": "One", "api": "https://a", "type": 1, "searchable": 1, "quickSearch": 0},
                {"id": "s2", "sourceId": "v1", "name": "Two", "api": "https://b", "type": 1, "searchable": 1, "quickSearch": 0}
            ]
        }}});
        let stats = json!({"s2": {"ok": 3, "fail": 0, "lastOkAt": 9000, "lastFailAt": 0}});
        let (code, text) = call(
            "rank_vod_sites",
            &json!({"document": doc, "localStats": stats, "enabled": false, "nowMs": 10000})
                .to_string(),
        );
        assert_eq!(code, SUTV_OK);
        assert!(text.contains("\"orderedIds\":[\"s1\",\"s2\"]"));

        let (code, text) = call(
            "rank_vod_sites",
            &json!({"document": doc, "localStats": stats, "enabled": true, "nowMs": 10000})
                .to_string(),
        );
        assert_eq!(code, SUTV_OK);
        assert!(text.contains("\"orderedIds\":[\"s2\",\"s1\"]"));
    }
}
