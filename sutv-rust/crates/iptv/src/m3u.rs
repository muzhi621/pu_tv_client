//! M3U / M3U Plus playlist parser, aligned with `m3u_parser.dart`.
//! Pure function: no IO, no side effects; malformed lines become `errors`.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use sutv_contract::is_iptv_url;

/// Parsed IPTV channel with M3U Plus metadata and per-entry HTTP headers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IptvChannel {
    pub name: String,
    pub url: String,
    pub group: String,
    pub logo: String,
    pub tvg_id: String,
    pub tvg_name: String,
    pub channel_number: Option<u32>,
    pub headers: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct PlaylistParseResult {
    pub channels: Vec<IptvChannel>,
    pub errors: Vec<String>,
}

const EXT_INF: &str = "#EXTINF:";
const EXT_GRP: &str = "#EXTGRP:";
const EXT_VLC_OPT: &str = "#EXTVLCOPT:";
const EXT_HTTP: &str = "#EXTHTTP:";
const KODI_PROP: &str = "#KODIPROP:";

const NON_HTTP_URL_OPTIONS: [&str; 7] = [
    "seekable",
    "reconnect_at_eof",
    "reconnect_streamed",
    "reconnect_delay_max",
    "icy",
    "icy_metadata_headers",
    "icy_metadata_packet",
];

#[derive(Debug, Default)]
struct Pending {
    tvg_id: String,
    tvg_name: String,
    tvg_logo: String,
    group_title: String,
    channel_number: Option<u32>,
    display_name: String,
    attrs: BTreeMap<String, String>,
}

/// Parse an M3U or M3U Plus playlist.
pub fn parse_m3u(content: &str) -> PlaylistParseResult {
    let mut out = PlaylistParseResult::default();
    let mut saw_content = false;
    let mut pending: Option<Pending> = None;
    let mut pending_line = 0usize;
    let mut directive_group: Option<String> = None;
    let mut header_attrs = BTreeMap::new();
    let mut pending_headers = BTreeMap::new();
    let mut next_entry_headers = BTreeMap::new();

    for (index, raw) in content.lines().enumerate() {
        let line_no = index + 1;
        let line = raw.trim();
        if line.is_empty() {
            continue;
        }
        if !saw_content {
            saw_content = true;
            if line != "#EXTM3U" && !line.starts_with("#EXTM3U ") && !line.starts_with("#EXTM3U\t")
            {
                out.errors
                    .push(format!("Line {line_no}: Missing #EXTM3U header"));
            }
        }
        if line == "#EXTM3U" || line.starts_with("#EXTM3U ") || line.starts_with("#EXTM3U\t") {
            let rest = line[7..].trim();
            if !rest.is_empty() {
                header_attrs = parse_attributes(rest);
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix(EXT_INF) {
            if let Some(prev) = pending.take() {
                out.errors
                    .push(format!("Line {pending_line}: Missing stream URL"));
                let _ = prev;
            }
            pending_headers = std::mem::take(&mut next_entry_headers);
            pending_line = line_no;
            match parse_extinf(rest) {
                Ok(p) => {
                    if p.attrs.contains_key("group-title") {
                        directive_group = None;
                    }
                    pending = Some(p);
                }
                Err(err) => out.errors.push(format!("Line {line_no}: {err}")),
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix(EXT_GRP) {
            directive_group = non_empty(rest.trim());
            continue;
        }
        let target = if pending.is_some() {
            &mut pending_headers
        } else {
            &mut next_entry_headers
        };
        if let Some(rest) = line.strip_prefix(EXT_VLC_OPT) {
            apply_vlc_opt(target, rest.trim(), &mut out.errors, line_no);
            continue;
        }
        if let Some(rest) = line.strip_prefix(EXT_HTTP) {
            apply_ext_http(target, rest.trim(), &mut out.errors, line_no);
            continue;
        }
        if let Some(rest) = line.strip_prefix(KODI_PROP) {
            apply_property(target, rest.trim(), &mut out.errors, line_no);
            continue;
        }
        if line.starts_with('#') {
            continue;
        }
        if let Some(p) = pending.take() {
            if !is_iptv_url(line) {
                out.errors
                    .push(format!("Line {line_no}: Invalid stream URL {line}"));
            } else {
                let group = if !p.group_title.is_empty() {
                    p.group_title.clone()
                } else if let Some(g) = directive_group.clone() {
                    g
                } else {
                    header_attrs.get("group-title").cloned().unwrap_or_default()
                };
                let name = if !p.display_name.is_empty() {
                    p.display_name
                } else if !p.tvg_name.is_empty() {
                    p.tvg_name.clone()
                } else {
                    line.to_owned()
                };
                let mut headers = header_attrs.clone();
                headers.extend(std::mem::take(&mut pending_headers));
                headers.retain(|k, _| {
                    !matches!(
                        k.as_str(),
                        "group-title" | "tvg-id" | "tvg-name" | "tvg-logo" | "tvg-chno"
                    )
                });
                out.channels.push(IptvChannel {
                    name,
                    url: line.to_owned(),
                    group,
                    logo: p.tvg_logo,
                    tvg_id: p.tvg_id,
                    tvg_name: p.tvg_name,
                    channel_number: p.channel_number,
                    headers,
                });
            }
        }
    }
    if pending.is_some() {
        out.errors
            .push(format!("Line {pending_line}: Missing stream URL"));
    }
    if !saw_content {
        out.errors.push("Playlist content is empty".into());
    }
    out
}

fn non_empty(s: &str) -> Option<String> {
    let s = s.trim();
    (!s.is_empty()).then(|| s.to_owned())
}

fn parse_extinf(raw: &str) -> Result<Pending, String> {
    let (duration, tail) = match raw.split_once(',') {
        Some((d, t)) => (d.trim(), t.trim()),
        None => (raw.trim(), ""),
    };
    let _duration = duration.parse::<f64>().ok();
    let attrs = parse_attributes(duration);
    Ok(Pending {
        tvg_id: attrs.get("tvg-id").cloned().unwrap_or_default(),
        tvg_name: attrs.get("tvg-name").cloned().unwrap_or_default(),
        tvg_logo: attrs.get("tvg-logo").cloned().unwrap_or_default(),
        group_title: attrs.get("group-title").cloned().unwrap_or_default(),
        channel_number: attrs
            .get("tvg-chno")
            .and_then(|s| s.trim().parse::<u32>().ok()),
        display_name: tail.to_owned(),
        attrs,
    })
}

/// Parse `key="value" key2=value2` attributes; quotes protect whitespace.
fn parse_attributes(raw: &str) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    let chars: Vec<char> = raw.chars().collect();
    let (mut i, len) = (0usize, chars.len());
    while i < len {
        while i < len && (chars[i].is_whitespace() || chars[i] == '-') {
            i += 1;
        }
        if i >= len {
            break;
        }
        let key_start = i;
        while i < len && (chars[i].is_ascii_alphanumeric() || chars[i] == '-' || chars[i] == '_') {
            i += 1;
        }
        if i == key_start {
            i += 1;
            continue;
        }
        let key: String = chars[key_start..i].iter().collect();
        while i < len && chars[i].is_whitespace() {
            i += 1;
        }
        if i >= len || chars[i] != '=' {
            continue;
        }
        i += 1;
        while i < len && chars[i].is_whitespace() {
            i += 1;
        }
        let mut value = String::new();
        if i < len && chars[i] == '"' {
            i += 1;
            while i < len && chars[i] != '"' {
                value.push(chars[i]);
                i += 1;
            }
            if i < len {
                i += 1;
            }
        } else {
            while i < len && !chars[i].is_whitespace() {
                value.push(chars[i]);
                i += 1;
            }
        }
        out.insert(key.to_ascii_lowercase(), value);
    }
    out
}

fn apply_vlc_opt(
    target: &mut BTreeMap<String, String>,
    rest: &str,
    errors: &mut Vec<String>,
    line_no: usize,
) {
    let Some((key, value)) = rest.split_once('=') else {
        errors.push(format!("Line {line_no}: Invalid #EXTVLCOPT"));
        return;
    };
    let key = key.trim().to_ascii_lowercase();
    match key.as_str() {
        "http-user-agent" => {
            target.insert("user-agent".into(), value.trim().to_owned());
        }
        "http-referrer" => {
            target.insert("referer".into(), value.trim().to_owned());
        }
        "http-cookie" => {
            target.insert("cookie".into(), value.trim().to_owned());
        }
        k if NON_HTTP_URL_OPTIONS.contains(&k) => {}
        _ => {}
    }
}

fn apply_ext_http(
    target: &mut BTreeMap<String, String>,
    rest: &str,
    errors: &mut Vec<String>,
    line_no: usize,
) {
    let json: serde_json::Value = match serde_json::from_str(rest) {
        Ok(v) => v,
        Err(_) => {
            errors.push(format!("Line {line_no}: Invalid #EXTHTTP JSON"));
            return;
        }
    };
    if let Some(map) = json.as_object() {
        for (k, v) in map {
            if let Some(text) = v.as_str() {
                target.insert(k.to_ascii_lowercase(), text.to_owned());
            }
        }
    }
}

fn apply_property(
    target: &mut BTreeMap<String, String>,
    rest: &str,
    errors: &mut Vec<String>,
    line_no: usize,
) {
    let Some((key, value)) = rest.split_once('=') else {
        errors.push(format!("Line {line_no}: Invalid #KODIPROP"));
        return;
    };
    let key = key.trim().to_ascii_lowercase();
    if matches!(
        key.as_str(),
        "inputstream" | "mimetype" | "http-user-agent" | "http-referrer"
    ) {
        let mapped = match key.as_str() {
            "http-user-agent" => "user-agent",
            "http-referrer" => "referer",
            _ => key.as_str(),
        };
        target.insert(mapped.to_owned(), value.trim().to_owned());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_m3u_plus_with_extgrp_and_headers() {
        let content = concat!(
            "#EXTM3U group-title=\"Global\"\n",
            "#EXTGRP:央视\n",
            "#EXTINF:-1 tvg-id=\"cctv1\" tvg-name=\"CCTV1\" tvg-logo=\"https://img/c1.png\" tvg-chno=\"1\",中央一台\n",
            "#EXTVLCOPT:http-user-agent=CustomUA\n",
            "#EXTVLCOPT:http-referrer=https://example.com/\n",
            "http://live.example.com/cctv1.m3u8\n",
            "#EXTINF:-1 group-title=\"卫视\",湖南卫视\n",
            "http://live.example.com/hunan.m3u8\n",
        );
        let result = parse_m3u(content);
        assert!(result.errors.is_empty(), "{:?}", result.errors);
        assert_eq!(result.channels.len(), 2);
        assert_eq!(result.channels[0].name, "中央一台");
        assert_eq!(result.channels[0].group, "央视");
        assert_eq!(result.channels[0].tvg_id, "cctv1");
        assert_eq!(result.channels[0].channel_number, Some(1));
        assert_eq!(
            result.channels[0]
                .headers
                .get("user-agent")
                .map(String::as_str),
            Some("CustomUA")
        );
        assert_eq!(result.channels[1].group, "卫视");
        // EXTVLCOPT headers declared after #EXTINF belong to that entry only.
        assert_eq!(
            result.channels[1]
                .headers
                .get("user-agent")
                .map(String::as_str),
            None
        );
    }

    #[test]
    fn malformed_lines_do_not_abort() {
        let result = parse_m3u("#EXTINF:-1,Broken\nhttp://ok.example.com/a.m3u8\n");
        assert_eq!(result.channels.len(), 1);
        assert!(result.errors.iter().any(|e| e.contains("Missing #EXTM3U")));
    }
}
