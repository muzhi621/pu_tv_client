//! TXT / genre-format playlist parser, aligned with `txt_parser.dart`.

use sutv_contract::is_iptv_url;

use crate::m3u::{IptvChannel, PlaylistParseResult};

const GENRE_MARKER: &str = "#genre#";

/// Parse a `name,url1#url2` TXT playlist with `分组,#genre#` group markers.
pub fn parse_txt(content: &str) -> PlaylistParseResult {
    let mut out = PlaylistParseResult::default();
    let mut current_group = "Uncategorized".to_owned();

    for (index, raw) in content.lines().enumerate() {
        let line_no = index + 1;
        let line = raw.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(pos) = line.to_ascii_lowercase().find(GENRE_MARKER) {
            let group = line[..pos].trim_end_matches(',').trim();
            if !group.is_empty() && !group.contains("更新时间") && !group.contains("tip") {
                current_group = group.to_owned();
            }
            continue;
        }
        let Some(comma) = line.find(',') else {
            continue;
        };
        if comma == 0 || comma == line.len() - 1 {
            continue;
        }
        let name = line[..comma].trim();
        let raw_urls = line[comma + 1..].trim();
        if name.is_empty() || raw_urls.is_empty() || name.starts_with('—') || name.starts_with('[')
        {
            continue;
        }
        let urls: Vec<&str> = raw_urls.split('#').map(str::trim).collect();
        for (i, url) in urls.iter().enumerate() {
            if url.is_empty() || !is_iptv_url(url) {
                continue;
            }
            let final_name = if urls.len() > 1 {
                format!("{name}_{}", i + 1)
            } else {
                name.to_owned()
            };
            out.channels.push(IptvChannel {
                name: final_name,
                url: (*url).to_owned(),
                group: current_group.clone(),
                logo: String::new(),
                tvg_id: String::new(),
                tvg_name: String::new(),
                channel_number: None,
                headers: Default::default(),
            });
        }
        let _ = line_no;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_genre_groups_and_multi_url_lines() {
        let content = concat!(
            "央视,#genre#\n",
            "CCTV1,http://a.example.com/1.m3u8#https://b.example.com/1.m3u8\n",
            "湖南卫视,#genre#\n",
            "Hunan,http://a.example.com/h.m3u8\n",
            "—说明,http://bad.example.com/\n",
        );
        let result = parse_txt(content);
        assert_eq!(result.channels.len(), 3);
        assert_eq!(result.channels[0].name, "CCTV1_1");
        assert_eq!(result.channels[0].group, "央视");
        assert_eq!(result.channels[1].name, "CCTV1_2");
        assert_eq!(result.channels[2].group, "湖南卫视");
    }
}
