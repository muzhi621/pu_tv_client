use std::path::PathBuf;

use serde_json::{Value, json};
use sutv_contract::*;

fn seed_json() -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../pure_live_tv_cloud/config/seed.json");
    let raw = std::fs::read_to_string(path).expect("seed.json should be readable");
    serde_json::from_str(&raw).expect("seed.json should be valid JSON")
}

#[test]
fn seed_document_normalizes_to_expected_defaults() {
    let (doc, warnings) = normalize_document(&seed_json()).expect("seed should normalize");
    assert!(warnings.is_empty(), "unexpected warnings: {warnings:?}");
    assert_eq!(doc.schema_version, 1);
    assert_eq!(doc.sections.navigation.default_group_id, "iptv");
    assert_eq!(doc.sections.navigation.groups.len(), 3);
    assert_eq!(doc.sections.navigation.groups[0].id, "iptv");
    assert_eq!(doc.sections.navigation.groups[1].id, "vod");
    assert_eq!(doc.sections.navigation.groups[2].id, "settings");
    assert_eq!(doc.sections.startup.agreement.required_version, 1);
    assert!(!doc.sections.startup.notice.enabled);
    assert_eq!(doc.sections.update.source, "cloud");
    assert_eq!(doc.sections.update.check_interval_hours, 24);
    assert!(doc.sections.update.downloads.get("arm64-v8a").is_empty());
    assert!(!doc.sections.iptv.managed);
    assert!(!doc.sections.vod.managed);
    assert!(!doc.sections.pan.managed);
    assert_eq!(etag_for(doc.revision), "\"0\"");
}

#[test]
fn rejects_bad_schema_and_revision() {
    let mut raw = seed_json();
    raw["schemaVersion"] = json!(2);
    assert!(matches!(
        normalize_document(&raw),
        Err(ConfigError::UnsupportedSchemaVersion(_))
    ));

    let mut raw = seed_json();
    raw["revision"] = json!(-1);
    assert!(matches!(
        normalize_document(&raw),
        Err(ConfigError::InvalidRevision)
    ));
}

#[test]
fn unknown_sections_and_managed_default_do_not_break() {
    let raw = json!({
        "schemaVersion": 1,
        "revision": 7,
        "sections": {
            "futureSection": {"managed": true},
            "iptv": {"epgUrl": "https://epg.example.com/xmltv", "managed": "yes"}
        }
    });
    let (doc, warnings) = normalize_document(&raw).expect("lenient normalization");
    assert!(
        !doc.sections.iptv.managed,
        "non-bool managed downgrades to false"
    );
    assert_eq!(doc.sections.iptv.epg_url, "https://epg.example.com/xmltv");
    assert!(warnings.iter().any(|w| w.contains("futureSection")));
    assert!(warnings.iter().any(|w| w.contains("iptv.managed")));
}

#[test]
fn iptv_channels_whitelist_and_dedup() {
    let raw = json!({
        "schemaVersion": 1,
        "sections": {
            "iptv": {
                "channels": [
                    {"name": "CCTV1", "url": "http://live.example.com/1.m3u8", "group": "央视"},
                    {"name": "dup", "url": "http://live.example.com/1.m3u8"},
                    {"name": "bad", "url": "javascript:alert(1)"},
                    {"name": "rtmp", "url": "rtmp://live.example.com/a"}
                ]
            }
        }
    });
    let (doc, warnings) = normalize_document(&raw).unwrap();
    let channels = &doc.sections.iptv.channels;
    assert_eq!(channels.len(), 2);
    assert_eq!(channels[0].name, "CCTV1");
    assert_eq!(channels[1].url, "rtmp://live.example.com/a");
    assert!(warnings.iter().any(|w| w.contains("javascript:alert(1)")));
}

#[test]
fn update_rejects_expiring_github_asset_and_invalid_version() {
    let raw = json!({
        "schemaVersion": 1,
        "sections": {
            "update": {
                "version": "3.0.43",
                "downloads": {
                    "arm64-v8a": "https://release-assets.githubusercontent.com/a?se=123",
                    "armeabi-v7a": "https://cdn.example.com/SUTV-v7a.apk"
                }
            }
        }
    });
    let (doc, warnings) = normalize_document(&raw).unwrap();
    assert_eq!(doc.sections.update.version_num, 130_043);
    assert!(doc.sections.update.downloads.arm64_v8a.is_empty());
    assert_eq!(
        doc.sections.update.downloads.armeabi_v7a,
        "https://cdn.example.com/SUTV-v7a.apk"
    );
    assert!(warnings.iter().any(|w| w.contains("临时签名地址")));

    let mut bad = seed_json();
    bad["sections"]["update"]["version"] = json!("v3.0.x");
    assert!(normalize_document(&bad).is_err());
}

#[test]
fn pan_validation_and_prefs_filename() {
    assert!(is_prefs_file("NewWexFnw_preferences.xml"));
    assert!(!is_prefs_file("../escape.xml"));
    assert!(is_pan_account_id("pn_1234abcd"));
    assert!(!is_pan_account_id("pn_1234ABCD"));

    let raw = json!({
        "schemaVersion": 1,
        "sections": {
            "pan": {
                "managed": true,
                "prefsFile": "NewWxovFw_preferences.xml",
                "entries": [{"key": "wx_uc_cookie", "value": "sid=1"}, {"key": "bad key!", "value": "x"}]
            }
        }
    });
    let (doc, warnings) = normalize_document(&raw).unwrap();
    assert_eq!(doc.sections.pan.entries.len(), 1);
    assert_eq!(doc.sections.pan.entries[0].key, "wx_uc_cookie");
    assert!(warnings.iter().any(|w| w.contains("非法键名")));
}

#[test]
fn vod_ids_and_health_defaults() {
    assert!(is_lib_vod_source_id("vs_0123abcd"));
    assert!(!is_lib_vod_source_id("vs_0123ABCD"));
    assert_eq!(normalize_health("down"), "down");
    assert_eq!(normalize_health("weird"), "unchecked");
    let raw = json!({
        "schemaVersion": 1,
        "sections": {
            "vod": {
                "sourceIds": ["vs_0123abcd", "vs_bad", "vs_0123abcd"],
                "defaultSiteId": "site:1",
                "sites": [{"id": "site:1", "sourceId": "vs_0123abcd", "name": "A", "api": "https://a", "type": 0, "searchable": 1, "quickSearch": 0, "health": "down", "failCount": 2}]
            }
        }
    });
    let (doc, warnings) = normalize_document(&raw).unwrap();
    assert_eq!(doc.sections.vod.source_ids, vec!["vs_0123abcd"]);
    assert_eq!(doc.sections.vod.sites.len(), 1);
    assert_eq!(doc.sections.vod.sites[0].health, "down");
    assert_eq!(doc.sections.vod.sites[0].fail_count, 2);
    assert!(warnings.iter().any(|w| w.contains("vs_bad")));
}

#[test]
fn document_size_budget() {
    let huge = "x".repeat(MAX_DOCUMENT_BYTES + 1);
    assert!(check_document_size(&huge).is_err());
    assert!(check_document_size("{}").is_ok());
}
