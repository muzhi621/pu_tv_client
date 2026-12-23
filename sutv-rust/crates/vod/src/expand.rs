//! TVBox VOD site expansion and pan credential expansion, aligned with
//! `expandVodSites` and `expandPan` in `contract.js` / `schema.py`.

use std::collections::HashSet;
use std::sync::OnceLock;

use regex::Regex;
use sutv_contract::*;

fn pan_cookie_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^we?x_([a-z0-9]+)_cookie$").expect("valid regex"))
}

/// `expandVodSites`: resolve referenced sources and sites from the global library.
pub fn expand_vod_sites(doc: &ConfigDocument, library: Option<&Library>) -> ConfigDocument {
    let mut out = doc.clone();
    let vod = &mut out.sections.vod;
    let lib_default = library
        .map(|l| l.vod.default_site_id.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("")
        .to_owned();
    let locked = vod.lock_library;
    let inline_sources = vod.sources.clone();
    let inline_sites = vod.sites.clone();
    let ref_source_ids: Vec<String> = if locked {
        Vec::new()
    } else {
        vod.source_ids.clone()
    };

    if ref_source_ids.is_empty() {
        vod.sources = inline_sources;
        vod.sites = inline_sites;
        vod.default_site_id =
            pick_vod_default_site_id(&vod.default_site_id, &vod.sites, &lib_default);
        vod.default_source_id = pick_vod_default_source_id(
            &vod.default_source_id,
            &vod.sources.iter().map(|s| s.id.clone()).collect::<Vec<_>>(),
            &vod.sites,
        );
        return out;
    }

    // Parse interfaces are shared across pan families: library first, inline fills gaps,
    // deduplicated by URL.
    let mut seen_parses = HashSet::new();
    let mut parses = Vec::new();
    if let Some(lib) = library {
        for p in &lib.vod.parses {
            if !p.url.is_empty() && seen_parses.insert(p.url.clone()) {
                parses.push(p.clone());
            }
        }
    }
    for p in &vod.parses {
        if !p.url.is_empty() && seen_parses.insert(p.url.clone()) {
            parses.push(p.clone());
        }
    }
    vod.parses = parses;

    let lib_sources = library.map(|l| l.vod.sources.as_slice()).unwrap_or(&[]);
    let lib_sites = library.map(|l| l.vod.sites.as_slice()).unwrap_or(&[]);
    let picked: Vec<VodSource> = ref_source_ids
        .iter()
        .filter_map(|id| lib_sources.iter().find(|s| s.id == *id).cloned())
        .collect();
    let picked_ids: HashSet<&str> = picked.iter().map(|s| s.id.as_str()).collect();

    // Selected sources deliver ALL their sites; individually selected sites from
    // unselected sources are appended as well (union, not intersection).
    let allow_site_ids: Option<HashSet<&str>> =
        (!vod.site_ids.is_empty()).then(|| vod.site_ids.iter().map(String::as_str).collect());
    let mut sites = Vec::new();
    for site in lib_sites {
        let in_picked = picked_ids.contains(site.source_id.as_str());
        let individually = allow_site_ids
            .as_ref()
            .is_some_and(|allow| allow.contains(site.id.as_str()));
        if !in_picked && !individually {
            continue;
        }
        let mut s = site.clone();
        s.health = normalize_health(&s.health);
        s.fail_count = s.fail_count.clamp(0, 9999);
        s.last_check_at.clear();
        sites.push(s);
        if sites.len() >= MAX_VOD_SITES {
            break;
        }
    }

    // sourceId -> delivered site ids; a source's defaultSiteId survives only
    // when that exact site is present (matching contract.js deliverSites).
    let mut delivered_sites: std::collections::HashMap<&str, HashSet<&str>> =
        std::collections::HashMap::new();
    for site in &sites {
        delivered_sites
            .entry(site.source_id.as_str())
            .or_default()
            .insert(site.id.as_str());
    }
    let mut sources = Vec::new();
    for mut s in picked {
        let has_default = delivered_sites
            .get(s.id.as_str())
            .is_some_and(|ids| ids.contains(s.default_site_id.as_str()));
        if !has_default {
            s.default_site_id.clear();
        }
        s.health = normalize_health(&s.health);
        s.fail_count = s.fail_count.clamp(0, 9999);
        s.last_check_at.clear();
        s.last_ok_at.clear();
        sources.push(s);
    }
    vod.sources = sources;
    vod.sites = sites;
    vod.default_site_id = pick_vod_default_site_id(&vod.default_site_id, &vod.sites, &lib_default);
    let picked_source_ids: Vec<String> = vod.sources.iter().map(|s| s.id.clone()).collect();
    vod.default_source_id =
        pick_vod_default_source_id(&vod.default_source_id, &picked_source_ids, &vod.sites);
    out
}

pub fn pick_vod_default_site_id(raw: &str, sites: &[VodSite], lib_default: &str) -> String {
    let delivered: HashSet<&str> = sites.iter().map(|s| s.id.as_str()).collect();
    for candidate in [raw, lib_default] {
        if !candidate.is_empty() && delivered.contains(candidate) {
            return candidate.to_owned();
        }
    }
    sites.first().map(|s| s.id.clone()).unwrap_or_default()
}

pub fn pick_vod_default_source_id(raw: &str, source_ids: &[String], sites: &[VodSite]) -> String {
    let with_sites: HashSet<&str> = sites.iter().map(|s| s.source_id.as_str()).collect();
    let candidates: Vec<&str> = source_ids.iter().map(String::as_str).collect();
    if !raw.is_empty() && candidates.contains(&raw) && with_sites.contains(raw) {
        return raw.to_owned();
    }
    for id in candidates {
        if with_sites.contains(id) {
            return id.to_owned();
        }
    }
    String::new()
}

/// Generate the jar-side mirror keys for one target's entries.
/// `wx_<p>_cookie` / `wex_<p>_cookie` -> `wex_<p>_cookie` + `pan_credential_<p>`.
/// Quark is excluded (jar manages its own longer cookie).
pub fn mirror_jar_keys(entries: &[PanEntry]) -> Vec<PanEntry> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let mut push = |key: String, value: String| {
        if seen.insert(key.clone()) {
            out.push(PanEntry { key, value });
        }
    };
    for entry in entries {
        let Some(caps) = pan_cookie_re().captures(&entry.key) else {
            continue;
        };
        let id = &caps[1];
        if id == "quark" {
            continue;
        }
        for alias in jar_ids_of(id) {
            push(format!("wex_{alias}_cookie"), entry.value.clone());
            push(
                format!("pan_credential_{alias}"),
                format!("{{\"a\":\"{alias}\"}}"),
            );
        }
    }
    out
}

fn jar_ids_of(id: &str) -> Vec<String> {
    match id {
        "uc" => vec!["ucpan".into(), "uc".into()],
        other => vec![other.to_owned()],
    }
}

fn add_target(targets: &mut Vec<PanTarget>, prefs_file: &str, entries: &[PanEntry]) {
    if prefs_file.is_empty() || entries.is_empty() {
        return;
    }
    if let Some(existing) = targets.iter_mut().find(|t| t.prefs_file == prefs_file) {
        for entry in entries {
            if let Some(hit) = existing.entries.iter_mut().find(|e| e.key == entry.key) {
                hit.value = entry.value.clone();
            } else {
                existing.entries.push(entry.clone());
            }
        }
    } else {
        targets.push(PanTarget {
            prefs_file: prefs_file.to_owned(),
            entries: entries.to_vec(),
        });
    }
}

/// `expandPan`: resolve account references, add jar-side `wex_` mirror target.
pub fn expand_pan(doc: &ConfigDocument, pan_library: Option<&PanLibrary>) -> ConfigDocument {
    let mut out = doc.clone();
    let pan = &out.sections.pan;
    let accounts = pan_library.map(|l| l.accounts.as_slice()).unwrap_or(&[]);
    let mut targets: Vec<PanTarget> = Vec::new();

    for target in &pan.targets {
        add_target(&mut targets, &target.prefs_file, &target.entries);
    }
    if !pan.prefs_file.is_empty() && !pan.entries.is_empty() {
        add_target(&mut targets, &pan.prefs_file, &pan.entries);
    }
    for id in &pan.account_ids {
        if let Some(account) = accounts.iter().find(|a| a.id == *id) {
            add_target(&mut targets, &account.prefs_file, &account.entries);
        }
    }

    let mut mirrored = Vec::new();
    for target in &targets {
        mirrored.extend(mirror_jar_keys(&target.entries));
    }
    if !mirrored.is_empty() {
        add_target(&mut targets, PAN_JAR_PREFS_FILE, &mirrored);
    }

    out.sections.pan.managed = !targets.is_empty();
    out.sections.pan.targets = targets.clone();
    if let Some(first) = targets.first() {
        out.sections.pan.prefs_file = first.prefs_file.clone();
        out.sections.pan.entries = first.entries.clone();
    } else {
        out.sections.pan.prefs_file.clear();
        out.sections.pan.entries.clear();
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn expand_vod_sites_union_semantics() {
        let raw = json!({
            "schemaVersion": 1,
            "sections": {
                "vod": {
                    "sourceIds": ["vs_11111111"],
                    "siteIds": ["site:bonus"],
                    "defaultSiteId": "missing",
                    "parses": [{"name": "inline", "url": "https://p/1"}]
                }
            }
        });
        let doc = normalize_document(&raw).unwrap().0;
        let lib: Library = serde_json::from_value(json!({
            "schemaVersion": 1,
            "vod": {
                "defaultSiteId": "site:b",
                "sources": [
                    {"id": "vs_11111111", "name": "A", "mode": "sites", "defaultSiteId": "site:a"},
                    {"id": "vs_22222222", "name": "B", "mode": "sites"}
                ],
                "sites": [
                    {"id": "site:a", "sourceId": "vs_11111111", "name": "A1", "api": "https://a", "type": 1, "searchable": 1, "quickSearch": 0},
                    {"id": "site:a2", "sourceId": "vs_11111111", "name": "A2", "api": "https://a2", "type": 1, "searchable": 1, "quickSearch": 0},
                    {"id": "site:bonus", "sourceId": "vs_22222222", "name": "Bonus", "api": "https://b", "type": 1, "searchable": 1, "quickSearch": 0}
                ],
                "parses": [{"name": "lib", "url": "https://p/1"}, {"name": "lib2", "url": "https://p/2"}]
            }
        })).unwrap();
        let out = expand_vod_sites(&doc, Some(&lib));
        assert_eq!(out.sections.vod.sources.len(), 1);
        assert_eq!(
            out.sections.vod.sites.len(),
            3,
            "picked source sites + individually picked site"
        );
        assert_eq!(out.sections.vod.default_source_id, "vs_11111111");
        assert_eq!(out.sections.vod.sources[0].default_site_id, "site:a");
        assert_eq!(out.sections.vod.parses.len(), 2, "dedup by url");
    }

    #[test]
    fn expand_pan_mirrors_wex_keys_and_excludes_quark() {
        let raw = json!({
            "schemaVersion": 1,
            "sections": {
                "pan": {
                    "managed": false,
                    "prefsFile": "NewWxovFw_preferences.xml",
                    "entries": [
                        {"key": "wx_uc_cookie", "value": "sid=uc"},
                        {"key": "wx_quark_cookie", "value": "__pus"},
                        {"key": "wx_guazi_token", "value": "t=1"}
                    ]
                }
            }
        });
        let doc = normalize_document(&raw).unwrap().0;
        let out = expand_pan(&doc, None);
        assert!(out.sections.pan.managed);
        assert_eq!(out.sections.pan.targets.len(), 2);
        let jar = out
            .sections
            .pan
            .targets
            .iter()
            .find(|t| t.prefs_file == PAN_JAR_PREFS_FILE)
            .unwrap();
        let keys: Vec<&str> = jar.entries.iter().map(|e| e.key.as_str()).collect();
        assert!(keys.contains(&"wex_ucpan_cookie"));
        assert!(keys.contains(&"wex_uc_cookie"));
        assert!(keys.contains(&"pan_credential_ucpan"));
        // `wx_guazi_token` is not a `_cookie` key, so no jar mirror is generated.
        assert!(!keys.contains(&"wex_guazi_cookie"));
        assert!(
            !keys.contains(&"wex_quark_cookie"),
            "quark is jar self-managed"
        );
        assert!(!keys.contains(&"pan_credential_quark"));
        assert_eq!(out.sections.pan.prefs_file, "NewWxovFw_preferences.xml");
    }

    #[test]
    fn pan_account_library_overrides_inline() {
        let raw = json!({
            "schemaVersion": 1,
            "sections": {
                "pan": {
                    "accountIds": ["pn_1234abcd"],
                    "prefsFile": "NewWxovFw_preferences.xml",
                    "entries": [{"key": "wx_uc_cookie", "value": "old"}]
                }
            }
        });
        let doc = normalize_document(&raw).unwrap().0;
        let lib: PanLibrary = serde_json::from_value(json!({
            "accounts": [{
                "id": "pn_1234abcd",
                "prefsFile": "NewWxovFw_preferences.xml",
                "entries": [{"key": "wx_uc_cookie", "value": "new"}]
            }]
        }))
        .unwrap();
        let out = expand_pan(&doc, Some(&lib));
        assert_eq!(out.sections.pan.entries[0].value, "new");
    }
}
