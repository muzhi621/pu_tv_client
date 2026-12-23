//! Update source selection and version comparison, aligned with
//! `flattenVersion` in `contract.js` and `app_update_service.dart`.

use sutv_contract::flatten_version;
use sutv_contract::{UPDATE_ABIS, UpdateSection, is_expiring_github_asset, is_http_url};

/// Terminal performs at most 3 automatic site switches on white-screen failure.
pub const MAX_AUTO_SWITCH_SITES: usize = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UpdateSource {
    Cloud,
    Github,
    Mirror,
    Custom,
    Upload,
}

impl UpdateSource {
    pub fn parse(value: &str) -> Self {
        match value {
            "github" => Self::Github,
            "mirror" => Self::Mirror,
            "custom" => Self::Custom,
            "upload" => Self::Upload,
            _ => Self::Cloud,
        }
    }
}

/// `target > current` using the product-bit flattened version.
pub fn is_newer_version(current: &str, target: &str) -> bool {
    flatten_version(target) > flatten_version(current)
}

/// Apply the GitHub reverse-proxy prefix (`mirrorPrefix`) to a GitHub URL.
/// `mirrorPrefix` is a proxy in front of GitHub, NOT a prefix for `/api/update`;
/// direct per-ABI links in `downloads` never pass through this function.
pub fn apply_mirror_prefix(github_url: &str, prefix: &str) -> Option<String> {
    if !is_http_url(github_url) || !is_http_url(prefix) {
        return None;
    }
    let prefix = prefix.trim_end_matches('/');
    Some(format!("{prefix}/{github_url}"))
}

/// Resolve a manifest URL for the five update sources.
/// - `cloud`: terminal's own `GET /api/update` on its configured domain;
/// - `github` / `mirror`: terminal uses built-in GitHub manifest (mirror adds
///   `mirrorPrefix` to the GitHub URL via [`apply_mirror_prefix`]);
/// - `custom` / `upload`: explicit `manifestUrl`.
pub fn resolve_manifest_url(update: &UpdateSection, config_base_url: &str) -> Option<String> {
    match UpdateSource::parse(&update.source) {
        UpdateSource::Cloud => {
            let base = config_base_url.trim_end_matches('/');
            is_http_url(base).then(|| format!("{base}/api/update"))
        }
        UpdateSource::Github | UpdateSource::Mirror => None,
        UpdateSource::Custom | UpdateSource::Upload => {
            is_http_url(&update.manifest_url).then(|| update.manifest_url.clone())
        }
    }
}

/// Direct per-ABI download URLs never get `mirrorPrefix` applied,
/// and expiring GitHub asset URLs are rejected.
pub fn select_download<'a>(update: &'a UpdateSection, abi: &str) -> Option<&'a str> {
    if !UPDATE_ABIS.contains(&abi) {
        return None;
    }
    let url = update.downloads.get(abi);
    let url = url.trim();
    if url.is_empty() || !is_http_url(url) || is_expiring_github_asset(url) {
        None
    } else {
        Some(url)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use sutv_contract::normalize_document;

    #[test]
    fn version_comparison_and_manifest_sources() {
        assert!(is_newer_version("3.0.42", "3.0.43"));
        assert!(!is_newer_version("3.0.43", "3.0.43"));
        assert!(!is_newer_version("3.0.43", "3.0.42"));
        assert_eq!(flatten_version("3.0.43"), 130_043);

        let doc = normalize_document(&json!({
            "schemaVersion": 1,
            "sections": {"update": {"source": "cloud"}}
        }))
        .unwrap()
        .0;
        assert_eq!(
            resolve_manifest_url(&doc.sections.update, "https://tv.1008618.xyz/").as_deref(),
            Some("https://tv.1008618.xyz/api/update")
        );

        let doc = normalize_document(&json!({
            "schemaVersion": 1,
            "sections": {"update": {
                "source": "mirror",
                "mirrorPrefix": "https://mirror.example.com",
                "downloads": {"arm64-v8a": "https://cdn.example.com/SUTV.apk"}
            }}
        }))
        .unwrap()
        .0;
        assert_eq!(
            resolve_manifest_url(&doc.sections.update, "https://tv.1008618.xyz/"),
            None
        );
        assert_eq!(
            apply_mirror_prefix(
                "https://raw.githubusercontent.com/muzhi621/pu_tv_client/main/assets/releases.json",
                &doc.sections.update.mirror_prefix,
            )
            .as_deref(),
            Some(
                "https://mirror.example.com/https://raw.githubusercontent.com/muzhi621/pu_tv_client/main/assets/releases.json"
            )
        );
        assert_eq!(
            select_download(&doc.sections.update, "arm64-v8a"),
            Some("https://cdn.example.com/SUTV.apk")
        );
        assert_eq!(select_download(&doc.sections.update, "armeabi-v7a"), None);
        assert_eq!(select_download(&doc.sections.update, "x86_64"), None);
    }
}
