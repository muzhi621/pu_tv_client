//! TVBox site usability, jar resolution and fallback ordering, aligned with
//! `vod_config.dart` (`isSiteUsable`, `defaultSiteFor`, `jarFor`, `usableSources`).

use std::collections::HashMap;

use serde::{Deserialize, Serialize};
use sutv_contract::{VodSection, VodSite, VodSource};

/// A site is usable when neither it nor its source is marked `down`.
/// `down` only affects priority — records are never deleted.
pub fn is_site_usable(vod: &VodSection, site: &VodSite) -> bool {
    if site.health == "down" {
        return false;
    }
    vod.sources
        .iter()
        .find(|s| s.id == site.source_id)
        .is_none_or(|source| source.health != "down")
}

/// Sources that actually have at least one delivered site.
pub fn usable_sources(vod: &VodSection) -> Vec<&VodSource> {
    let with_sites: std::collections::HashSet<&str> =
        vod.sites.iter().map(|s| s.source_id.as_str()).collect();
    vod.sources
        .iter()
        .filter(|s| with_sites.contains(s.id.as_str()))
        .collect()
}

/// Default site for a source: `source.defaultSiteId` -> `vod.defaultSiteId`
/// -> first usable site (or first site in original order if all are down).
pub fn default_site_for<'a>(vod: &'a VodSection, source: &VodSource) -> Option<&'a VodSite> {
    let all: Vec<&'a VodSite> = vod
        .sites
        .iter()
        .filter(|s| s.source_id == source.id)
        .collect();
    if all.is_empty() {
        return None;
    }
    let usable: Vec<&'a VodSite> = all
        .iter()
        .copied()
        .filter(|s| is_site_usable(vod, s))
        .collect();
    let list = if usable.is_empty() { all } else { usable };
    for preset in [
        source.default_site_id.as_str(),
        vod.default_site_id.as_str(),
    ] {
        if !preset.is_empty() {
            if let Some(site) = list.iter().copied().find(|s| s.id == preset) {
                return Some(site);
            }
        }
    }
    list.first().copied()
}

/// Site-level jar overrides source-level jar.
pub fn jar_for<'a>(vod: &'a VodSection, site: &'a VodSite) -> Option<&'a str> {
    if !site.jar.is_empty() {
        return Some(&site.jar);
    }
    vod.sources
        .iter()
        .find(|s| s.id == site.source_id)
        .and_then(|source| (!source.jar.is_empty()).then_some(source.jar.as_str()))
}

pub fn spider_md5_for<'a>(vod: &'a VodSection, site: &'a VodSite) -> Option<&'a str> {
    if !site.jar.is_empty() {
        return (!site.jar_md5.is_empty()).then_some(site.jar_md5.as_str());
    }
    vod.sources
        .iter()
        .find(|s| s.id == site.source_id)
        .and_then(|source| (!source.spider_md5.is_empty()).then_some(source.spider_md5.as_str()))
}

pub fn requires_spider_jar(site: &VodSite) -> bool {
    site.api.starts_with("csp_")
}

/// Fallback order for auto-switching on a failed site: same source first,
/// usable sites before down sites, fewer failures before more failures.
/// Callers cap automatic switches at 3 attempts.
pub fn fallback_order<'a>(vod: &'a VodSection, start_site_id: &str) -> Vec<&'a VodSite> {
    let mut candidates: Vec<&VodSite> =
        vod.sites.iter().filter(|s| s.id != start_site_id).collect();
    let start_source = vod
        .sites
        .iter()
        .find(|s| s.id == start_site_id)
        .map(|s| s.source_id.as_str());
    candidates.sort_by(|a, b| {
        let a_same = start_source == Some(a.source_id.as_str());
        let b_same = start_source == Some(b.source_id.as_str());
        let a_rank = if is_site_usable(vod, a) { 0 } else { 1 };
        let b_rank = if is_site_usable(vod, b) { 0 } else { 1 };
        b_same
            .cmp(&a_same)
            .then(a_rank.cmp(&b_rank))
            .then(a.fail_count.cmp(&b.fail_count))
    });
    candidates
}

/// Device-local success/failure counters learned from actual requests.
///
/// This struct never lives inside `VodSection`: local learning must not change
/// the delivered config, bump its revision or drift from the cloud contract.
#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize)]
pub struct LocalSiteStats {
    pub ok: u32,
    pub fail: u32,
    #[serde(default)]
    pub last_ok_at: i64,
    #[serde(default)]
    pub last_fail_at: i64,
}

/// Half-life of a local success/failure signal (6 hours).
const HALF_LIFE_MS: f64 = 6.0 * 60.0 * 60.0 * 1000.0;

fn local_score(stats: Option<&LocalSiteStats>, now_ms: i64) -> f64 {
    let Some(s) = stats else {
        return 0.0;
    };
    let decay = |ts: i64| -> f64 {
        if ts <= 0 {
            return 0.0;
        }
        let age = (now_ms - ts).max(0) as f64;
        2.0_f64.powf(-age / HALF_LIFE_MS)
    };
    decay(s.last_ok_at) - 2.0 * decay(s.last_fail_at) + (s.ok.min(50) as f64) * 0.01
        - (s.fail.min(50) as f64) * 0.02
}

/// Orders sites by local success rate when the user explicitly enables it.
///
/// `enabled == false` returns the original configuration order untouched, so
/// the default behavior remains strictly "user/cloud order". `down` and cloud
/// `fail_count` still only affect priority — no record is ever dropped.
pub fn rank_sites<'a>(
    vod: &'a VodSection,
    local_stats: &HashMap<String, LocalSiteStats>,
    enabled: bool,
    now_ms: i64,
) -> Vec<&'a VodSite> {
    let mut indexed: Vec<(usize, &'a VodSite)> = vod.sites.iter().enumerate().collect();
    if !enabled {
        return indexed.into_iter().map(|(_, site)| site).collect();
    }
    indexed.sort_by(|(a_idx, a), (b_idx, b)| {
        is_site_usable(vod, b)
            .cmp(&is_site_usable(vod, a))
            .then_with(|| {
                local_score(local_stats.get(&b.id), now_ms)
                    .total_cmp(&local_score(local_stats.get(&a.id), now_ms))
            })
            .then_with(|| a.fail_count.cmp(&b.fail_count))
            .then_with(|| a_idx.cmp(b_idx))
    });
    indexed.into_iter().map(|(_, site)| site).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use sutv_contract::normalize_document;

    #[test]
    fn health_only_affects_priority_not_deletion() {
        let raw = json!({
            "schemaVersion": 1,
            "sections": {
                "vod": {
                    "defaultSiteId": "s_down",
                    "sources": [
                        {"id": "vs_11111111", "name": "A", "mode": "sites", "defaultSiteId": "s_down", "health": "ok", "jar": "https://jar/source.jar", "spiderMd5": "abc"}
                    ],
                    "sites": [
                        {"id": "s_down", "sourceId": "vs_11111111", "name": "Down", "api": "csp_a", "type": 3, "searchable": 0, "quickSearch": 0, "health": "down", "failCount": 2},
                        {"id": "s_ok", "sourceId": "vs_11111111", "name": "Ok", "api": "https://api/ok", "type": 1, "searchable": 1, "quickSearch": 0, "health": "ok", "jar": "https://jar/site.jar", "jarMd5": "def"}
                    ]
                }
            }
        });
        let doc = normalize_document(&raw).unwrap().0;
        let vod = &doc.sections.vod;
        assert_eq!(vod.sites.len(), 2, "down records are not deleted");
        assert!(!is_site_usable(vod, &vod.sites[0]));
        assert!(is_site_usable(vod, &vod.sites[1]));
        let source = &vod.sources[0];
        assert_eq!(default_site_for(vod, source).unwrap().id, "s_ok");
        assert_eq!(jar_for(vod, &vod.sites[1]), Some("https://jar/site.jar"));
        assert_eq!(spider_md5_for(vod, &vod.sites[1]), Some("def"));
        assert!(requires_spider_jar(&vod.sites[0]));
        assert_eq!(fallback_order(vod, "s_down").len(), 1);
    }

    #[test]
    fn rank_sites_respects_opt_in_and_local_success() {
        let raw = json!({
            "schemaVersion": 1,
            "sections": {
                "vod": {
                    "sources": [
                        {"id": "v1", "name": "A", "mode": "sites", "health": "ok"}
                    ],
                    "sites": [
                        {"id": "s1", "sourceId": "v1", "name": "One", "api": "https://a", "type": 1, "searchable": 1, "quickSearch": 0},
                        {"id": "s2", "sourceId": "v1", "name": "Two", "api": "https://b", "type": 1, "searchable": 1, "quickSearch": 0},
                        {"id": "s3", "sourceId": "v1", "name": "Three", "api": "https://c", "type": 1, "searchable": 1, "quickSearch": 0, "health": "down"}
                    ]
                }
            }
        });
        let doc = normalize_document(&raw).unwrap().0;
        let vod = &doc.sections.vod;
        let mut stats = HashMap::new();
        stats.insert(
            "s2".to_owned(),
            LocalSiteStats {
                ok: 4,
                fail: 0,
                last_ok_at: 9_000,
                last_fail_at: 0,
            },
        );
        stats.insert(
            "s1".to_owned(),
            LocalSiteStats {
                ok: 0,
                fail: 5,
                last_ok_at: 0,
                last_fail_at: 9_000,
            },
        );

        let disabled = rank_sites(vod, &stats, false, 10_000);
        assert_eq!(
            disabled.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
            vec!["s1", "s2", "s3"],
            "默认必须严格保序"
        );
        let enabled = rank_sites(vod, &stats, true, 10_000);
        assert_eq!(enabled.len(), 3, "down 只降权不删记录");
        assert_eq!(enabled[0].id, "s2");
        assert_eq!(enabled[1].id, "s1");
        assert_eq!(enabled[2].id, "s3");
    }
}
