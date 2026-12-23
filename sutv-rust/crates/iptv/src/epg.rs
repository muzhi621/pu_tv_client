//! XMLTV parsing and programme lookup, aligned with `xmltv_parser.dart` and
//! `epg_lookup.dart`. Pure and timezone-explicit (`FixedOffset`).

use std::collections::BTreeMap;

use chrono::{DateTime, FixedOffset, NaiveDateTime, TimeZone, Timelike};
use quick_xml::Reader;
use quick_xml::XmlVersion;
use quick_xml::escape::unescape;
use quick_xml::events::Event;
use regex::Regex;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct EpgChannel {
    pub id: String,
    pub display_name: String,
    pub icon: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EpgProgramme {
    pub channel_id: String,
    pub title: String,
    pub start: DateTime<FixedOffset>,
    pub end: DateTime<FixedOffset>,
    pub sub_title: String,
    pub description: String,
    pub category: String,
}

impl EpgProgramme {
    pub fn covers(&self, at: DateTime<FixedOffset>) -> bool {
        self.start <= at && at < self.end
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct EpgGuide {
    pub channels: Vec<EpgChannel>,
    pub programmes: Vec<EpgProgramme>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EpgParseError {
    Empty,
    InvalidXml(String),
    MissingTvRoot,
    NoUsableData,
}

impl std::fmt::Display for EpgParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Empty => write!(f, "EPG 内容为空"),
            Self::InvalidXml(e) => write!(f, "XML 解析失败: {e}"),
            Self::MissingTvRoot => write!(f, "不是合法的 XMLTV 文档（缺少 <tv> 根节点）"),
            Self::NoUsableData => write!(f, "XMLTV 中没有可用的频道或节目"),
        }
    }
}

impl std::error::Error for EpgParseError {}

/// Parse XMLTV timestamps: `YYYYMMDDHHmmss ±HHMM`, `YYYYMMDDHHmm ±HHMM`, ISO8601.
/// Timestamps without an explicit zone are interpreted as UTC+0 (pure, no local TZ).
pub fn parse_xmltv_time(raw: &str) -> Option<DateTime<FixedOffset>> {
    let value = raw.trim();
    if value.is_empty() {
        return None;
    }
    if value.contains('T') {
        return DateTime::parse_from_rfc3339(value).ok().or_else(|| {
            NaiveDateTime::parse_from_str(value, "%Y-%m-%dT%H:%M:%S%.f")
                .ok()
                .map(|naive| naive.and_utc().fixed_offset())
        });
    }
    let (dt_part, tz_part) = match value.split_once(char::is_whitespace) {
        Some((d, t)) => (d.trim(), Some(t.trim())),
        None => (value, None),
    };
    let naive = NaiveDateTime::parse_from_str(dt_part, "%Y%m%d%H%M%S")
        .ok()
        .or_else(|| NaiveDateTime::parse_from_str(dt_part, "%Y%m%d%H%M").ok())?;
    let offset = match tz_part {
        Some(tz) => {
            let sign = match tz.as_bytes().first() {
                Some(b'+') => 1,
                Some(b'-') => -1,
                _ => return None,
            };
            let digits = &tz[1..];
            if digits.len() != 4 || !digits.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            let hours: i32 = digits[0..2].parse().ok()?;
            let minutes: i32 = digits[2..4].parse().ok()?;
            FixedOffset::east_opt(sign * (hours * 3600 + minutes * 60))?
        }
        None => FixedOffset::east_opt(0)?,
    };
    offset.from_local_datetime(&naive).single()
}

#[derive(Default)]
struct LocalizedText {
    first: String,
    chinese: String,
}

impl LocalizedText {
    fn push(&mut self, text: String, lang: &str) {
        let text = text.trim().to_owned();
        if text.is_empty() {
            return;
        }
        if self.first.is_empty() {
            self.first = text.clone();
        }
        let lang = lang.to_ascii_lowercase();
        if self.chinese.is_empty() && (lang.starts_with("zh") || lang == "cmn" || lang == "chi") {
            self.chinese = text;
        }
    }

    fn best(&self) -> String {
        if !self.chinese.is_empty() {
            self.chinese.clone()
        } else {
            self.first.clone()
        }
    }
}

#[derive(Default)]
struct ChannelBuilder {
    id: String,
    names: LocalizedText,
    icon: String,
}

#[derive(Default)]
struct ProgrammeBuilder {
    channel_id: String,
    start_raw: String,
    stop_raw: String,
    titles: LocalizedText,
    sub_titles: LocalizedText,
    descriptions: LocalizedText,
    categories: LocalizedText,
}

fn attr(e: &quick_xml::events::BytesStart<'_>, name: &str) -> Option<String> {
    e.attributes()
        .flatten()
        .find(|a| a.key.as_ref() == name)
        .and_then(|a| a.normalized_value(XmlVersion::Implicit1_0).ok())
        .map(|v| v.into_owned())
}

/// Parse an XMLTV document; invalid or empty input returns `EpgParseError`.
pub fn parse_xmltv(xml_text: &str) -> Result<EpgGuide, EpgParseError> {
    if xml_text.trim().is_empty() {
        return Err(EpgParseError::Empty);
    }
    let mut reader = Reader::from_str(xml_text);
    reader.config_mut().check_end_names = false;
    reader.config_mut().trim_text(true);
    let mut buf = Vec::new();
    let mut stack: Vec<String> = Vec::new();
    let mut seen_root = false;
    let mut channels = Vec::new();
    let mut programmes = Vec::new();
    let mut channel_ids = std::collections::HashSet::new();
    let mut channel: Option<ChannelBuilder> = None;
    let mut programme: Option<ProgrammeBuilder> = None;
    let mut field: Option<String> = None;
    let mut current_lang: Option<String> = None;

    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Start(e)) => {
                let qname = e.name();
                let name = qname.as_ref();
                let local = name.rsplit(':').next().unwrap_or(name).to_owned();
                if !seen_root {
                    if !local.eq_ignore_ascii_case("tv") {
                        return Err(EpgParseError::MissingTvRoot);
                    }
                    seen_root = true;
                }
                match local.as_str() {
                    "channel" => channel = Some(ChannelBuilder::default()),
                    "programme" => programme = Some(ProgrammeBuilder::default()),
                    "display-name" | "title" | "sub-title" | "desc" | "category" => {
                        current_lang = attr(&e, "lang");
                        field = Some(local.clone());
                    }
                    _ => {}
                }
                if let Some(c) = channel.as_mut() {
                    if local == "channel" {
                        c.id = attr(&e, "id").unwrap_or_default().trim().to_owned();
                    } else if local == "icon" {
                        if c.icon.is_empty() {
                            c.icon = attr(&e, "src").unwrap_or_default();
                        }
                    } else if local == "display-name" {
                        c.names
                            .push(String::new(), attr(&e, "lang").unwrap_or_default().as_str());
                    }
                }
                if let Some(p) = programme.as_mut() {
                    if local == "programme" {
                        p.channel_id = attr(&e, "channel").unwrap_or_default().trim().to_owned();
                        p.start_raw = attr(&e, "start").unwrap_or_default();
                        p.stop_raw = attr(&e, "stop")
                            .or_else(|| attr(&e, "end"))
                            .unwrap_or_default();
                    }
                }
                stack.push(local);
            }
            Ok(Event::Empty(e)) => {
                let qname = e.name();
                let name = qname.as_ref();
                let local = name.rsplit(':').next().unwrap_or(name).to_owned();
                if !seen_root {
                    if !local.eq_ignore_ascii_case("tv") {
                        return Err(EpgParseError::MissingTvRoot);
                    }
                    seen_root = true;
                }
                if local == "icon" {
                    if let Some(c) = channel.as_mut() {
                        if c.icon.is_empty() {
                            c.icon = attr(&e, "src").unwrap_or_default();
                        }
                    }
                }
            }
            Ok(Event::Text(e)) => {
                let text = unescape(e.as_ref()).unwrap_or_default().into_owned();
                let field_name = field.clone().unwrap_or_default();
                let lang = current_lang.as_deref().unwrap_or("");
                if let Some(c) = channel.as_mut() {
                    if field_name == "display-name" {
                        c.names.push(text.clone(), lang);
                    }
                }
                if let Some(p) = programme.as_mut() {
                    match field_name.as_str() {
                        "title" => p.titles.push(text.clone(), lang),
                        "sub-title" => p.sub_titles.push(text.clone(), lang),
                        "desc" => p.descriptions.push(text.clone(), lang),
                        "category" => p.categories.push(text.clone(), lang),
                        _ => {}
                    }
                }
            }
            Ok(Event::End(e)) => {
                let qname = e.name();
                let name = qname.as_ref();
                let local = name.rsplit(':').next().unwrap_or(name);
                match local {
                    "display-name" | "title" | "sub-title" | "desc" | "category" => {
                        field = None;
                        current_lang = None;
                    }
                    "channel" => {
                        if let Some(c) = channel.take() {
                            if !c.id.is_empty() && channel_ids.insert(c.id.clone()) {
                                let display_name = c.names.best();
                                channels.push(EpgChannel {
                                    id: c.id.clone(),
                                    display_name: if display_name.is_empty() {
                                        c.id
                                    } else {
                                        display_name
                                    },
                                    icon: c.icon,
                                });
                            }
                        }
                    }
                    "programme" => {
                        if let Some(p) = programme.take() {
                            if let (Some(start), Some(end)) = (
                                parse_xmltv_time(&p.start_raw),
                                parse_xmltv_time(&p.stop_raw),
                            ) {
                                if end > start && !p.channel_id.is_empty() {
                                    let title = p.titles.best();
                                    if !title.is_empty() {
                                        programmes.push(EpgProgramme {
                                            channel_id: p.channel_id,
                                            title,
                                            start,
                                            end,
                                            sub_title: p.sub_titles.best(),
                                            description: p.descriptions.best(),
                                            category: p.categories.best(),
                                        });
                                    }
                                }
                            }
                        }
                    }
                    _ => {}
                }
                stack.pop();
            }
            Ok(Event::Eof) => break,
            Err(e) => return Err(EpgParseError::InvalidXml(e.to_string())),
            _ => {}
        }
        buf.clear();
    }
    if !seen_root {
        return Err(EpgParseError::MissingTvRoot);
    }
    if channels.is_empty() && programmes.is_empty() {
        return Err(EpgParseError::NoUsableData);
    }
    programmes.sort_by(|a, b| a.channel_id.cmp(&b.channel_id).then(a.start.cmp(&b.start)));
    Ok(EpgGuide {
        channels,
        programmes,
    })
}

/// Channel-name normalization: full-width to half-width, remove punctuation
/// and quality suffixes (`高清`, `HD`, `4K`, `频道`, `台`).
pub fn normalize_channel_name(raw: &str) -> String {
    static PUNCT: std::sync::OnceLock<Regex> = std::sync::OnceLock::new();
    static SUFFIX: std::sync::OnceLock<Regex> = std::sync::OnceLock::new();
    static SUFFIX2: std::sync::OnceLock<Regex> = std::sync::OnceLock::new();
    let punct = PUNCT.get_or_init(|| {
        Regex::new(r#"[\s\-_·•:：|/\\、,，.。()（）\[\]【】《》<>\"']"#).expect("valid punct regex")
    });
    let suffix = SUFFIX.get_or_init(|| {
        Regex::new(r"(高清|标清|超清|蓝光|原画|杜比|4k|8k|uhd|fhd|hd|sd)$")
            .expect("valid suffix regex")
    });
    let suffix2 = SUFFIX2.get_or_init(|| Regex::new(r"(频道|台)$").expect("valid suffix2 regex"));

    let mut half = String::new();
    for ch in raw.chars() {
        let code = ch as u32;
        if (0xFF01..=0xFF5E).contains(&code) {
            half.push(char::from_u32(code - 0xFEE0).unwrap_or(ch));
        } else if code != 0x3000 {
            half.push(ch);
        }
    }
    let lower = half.to_lowercase();
    let cleaned = punct.replace_all(&lower, "");
    let cleaned = suffix.replace_all(&cleaned, "");
    suffix2.replace_all(&cleaned, "").into_owned()
}

/// Indexed lookup for current / next programme by channel name.
pub struct EpgLookup<'a> {
    guide: &'a EpgGuide,
    by_name: BTreeMap<String, String>,
    by_channel: BTreeMap<String, Vec<&'a EpgProgramme>>,
    match_cache: std::cell::RefCell<BTreeMap<String, Option<String>>>,
}

impl<'a> EpgLookup<'a> {
    pub fn new(guide: &'a EpgGuide) -> Self {
        let mut by_name = BTreeMap::new();
        for channel in &guide.channels {
            let key = normalize_channel_name(&channel.display_name);
            if !key.is_empty() {
                by_name.entry(key).or_insert_with(|| channel.id.clone());
            }
        }
        let mut by_channel: BTreeMap<String, Vec<&'a EpgProgramme>> = BTreeMap::new();
        for programme in &guide.programmes {
            by_channel
                .entry(programme.channel_id.clone())
                .or_default()
                .push(programme);
        }
        for list in by_channel.values_mut() {
            list.sort_by_key(|p| p.start);
        }
        Self {
            guide,
            by_name,
            by_channel,
            match_cache: Default::default(),
        }
    }

    pub fn guide(&self) -> &'a EpgGuide {
        self.guide
    }

    pub fn channel_id_of(&self, channel_name: &str) -> Option<String> {
        if channel_name.is_empty() {
            return None;
        }
        if let Some(cached) = self.match_cache.borrow().get(channel_name) {
            return cached.clone();
        }
        let key = normalize_channel_name(channel_name);
        let mut id = self.by_name.get(&key).cloned();
        if id.is_none() && key.chars().count() >= 2 {
            for (candidate, candidate_id) in &self.by_name {
                let diff = candidate.chars().count().abs_diff(key.chars().count());
                if diff <= 4 && (candidate.starts_with(&key) || key.starts_with(candidate)) {
                    id = Some(candidate_id.clone());
                    break;
                }
            }
        }
        self.match_cache
            .borrow_mut()
            .insert(channel_name.to_owned(), id.clone());
        id
    }

    pub fn current_at(
        &self,
        channel_name: &str,
        at: DateTime<FixedOffset>,
    ) -> Option<&'a EpgProgramme> {
        let id = self.channel_id_of(channel_name)?;
        self.by_channel
            .get(&id)?
            .iter()
            .copied()
            .find(|p| p.covers(at))
    }

    pub fn next_after(
        &self,
        channel_name: &str,
        at: DateTime<FixedOffset>,
    ) -> Option<&'a EpgProgramme> {
        let id = self.channel_id_of(channel_name)?;
        self.by_channel
            .get(&id)?
            .iter()
            .copied()
            .find(|p| !p.covers(at) && (p.start > at || p.end > at))
    }
}

/// `19:00 - 19:35` formatting used by the guide banner.
pub fn format_range(start: DateTime<FixedOffset>, end: DateTime<FixedOffset>) -> String {
    format!(
        "{:02}:{:02} - {:02}:{:02}",
        start.hour(),
        start.minute(),
        end.hour(),
        end.minute()
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::NaiveDate;

    #[test]
    fn parses_xmltv_time_variants() {
        let with_tz = parse_xmltv_time("20261116120000 +0800").unwrap();
        assert_eq!(
            with_tz.timestamp(),
            NaiveDate::from_ymd_opt(2026, 11, 16)
                .unwrap()
                .and_hms_opt(4, 0, 0)
                .unwrap()
                .and_utc()
                .timestamp()
        );
        assert!(parse_xmltv_time("202611161200 +0800").is_some());
        assert!(parse_xmltv_time("2026-11-16T12:00:00+08:00").is_some());
        assert_eq!(parse_xmltv_time("not a time"), None);
    }

    #[test]
    fn parses_xmltv_and_looks_up_programmes() {
        let xml = r#"<tv>
          <channel id="cctv2"><display-name lang="zh">CCTV2 高清</display-name><icon src="https://i/c2.png"/></channel>
          <programme channel="cctv2" start="20261116190000 +0800" stop="20261116193500 +0800">
            <title lang="zh">新闻联播</title><desc>测试</desc>
          </programme>
          <programme channel="cctv2" start="20261116193500 +0800" stop="20261116200000 +0800">
            <title lang="zh">焦点访谈</title>
          </programme>
        </tv>"#;
        let guide = parse_xmltv(xml).unwrap();
        assert_eq!(guide.channels.len(), 1);
        assert_eq!(guide.programmes.len(), 2);
        let lookup = EpgLookup::new(&guide);
        assert_eq!(lookup.channel_id_of("CCTV2").as_deref(), Some("cctv2"));
        let at = parse_xmltv_time("20261116191000 +0800").unwrap();
        assert_eq!(lookup.current_at("CCTV2", at).unwrap().title, "新闻联播");
        assert_eq!(lookup.next_after("CCTV2", at).unwrap().title, "焦点访谈");
        assert_eq!(
            format_range(guide.programmes[0].start, guide.programmes[0].end),
            "19:00 - 19:35"
        );
    }
}
