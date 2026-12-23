//! Strongly typed DTOs for the six cloud configuration sections.
//! Field names and default values mirror `config/seed.json`, `DEFAULT_VOD`
//! and `DEFAULT_PAN` in `contract.js` / `schema.py`.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::error::ConfigError;
use crate::limits::*;
use crate::value::*;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct Sections {
    pub navigation: NavigationSection,
    pub startup: StartupSection,
    pub update: UpdateSection,
    pub iptv: IptvSection,
    pub vod: VodSection,
    pub pan: PanSection,
}

// ---------------------------------------------------------------- navigation

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NavigationSection {
    pub managed: bool,
    pub rail_menu_ids: Vec<String>,
    pub groups: Vec<NavGroup>,
    pub default_group_id: String,
    pub sidebar_expanded: bool,
    pub home_keep_alive: bool,
    pub settings: NavSettings,
    pub wallpaper: Wallpaper,
}

impl Default for NavigationSection {
    fn default() -> Self {
        Self {
            managed: false,
            rail_menu_ids: vec!["iptv".into(), "vodBrowse".into(), "moviePlayback".into()],
            groups: vec![
                NavGroup {
                    id: "iptv".into(),
                    label: "IPTV".into(),
                    icon: "live_tv".into(),
                    children: vec!["iptv".into()],
                },
                NavGroup {
                    id: "vod".into(),
                    label: "影音".into(),
                    icon: "movie".into(),
                    children: vec!["vodBrowse".into(), "moviePlayback".into()],
                },
                NavGroup {
                    id: "settings".into(),
                    label: "设置".into(),
                    icon: "settings".into(),
                    children: vec!["settings".into()],
                },
            ],
            default_group_id: "iptv".into(),
            sidebar_expanded: false,
            home_keep_alive: true,
            settings: NavSettings::default(),
            wallpaper: Wallpaper::default(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NavGroup {
    pub id: String,
    pub label: String,
    pub icon: String,
    pub children: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct NavSettings {
    pub managed: bool,
    pub enabled_entry_paths: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Wallpaper {
    pub enabled: bool,
    pub image_url: String,
    pub box_fit: String,
    pub blur_sigma: i64,
    pub mask_opacity_percent: i64,
}

impl Default for Wallpaper {
    fn default() -> Self {
        Self {
            enabled: false,
            image_url: String::new(),
            box_fit: "cover".into(),
            blur_sigma: 0,
            mask_opacity_percent: 35,
        }
    }
}

pub fn normalize_navigation(
    obj: &Object,
    warnings: &mut Warnings,
) -> Result<NavigationSection, ConfigError> {
    let mut base = NavigationSection {
        managed: bool_field(obj, "managed", false, "navigation", warnings),
        ..Default::default()
    };

    if let Some(ids) = str_list_field(obj, "railMenuIds", "navigation", warnings) {
        base.rail_menu_ids = ids;
    }
    if let Some(Value::Array(raw_groups)) = obj.get("groups") {
        if raw_groups.len() > MAX_NAV_GROUPS {
            warnings.push(format!(
                "navigation.groups: 超过 {MAX_NAV_GROUPS} 个上限，已截断"
            ));
        }
        let mut seen = std::collections::HashSet::new();
        base.groups.clear();
        for item in raw_groups.iter().take(MAX_NAV_GROUPS) {
            let Some(map) = item.as_object() else {
                continue;
            };
            let id = str_field(
                map,
                "id",
                "",
                "navigation.groups",
                MAX_NAV_LABEL_LEN,
                warnings,
            )
            .to_ascii_lowercase();
            if !matches!(id.as_str(), "iptv" | "vod" | "settings") || !seen.insert(id.clone()) {
                warnings.push(format!("navigation.groups: 忽略非法或重复的一级块 {id}"));
                continue;
            }
            let children: Vec<String> =
                str_list_field(map, "children", "navigation.groups", warnings)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|c| {
                        matches!(
                            c.as_str(),
                            "iptv" | "vodBrowse" | "moviePlayback" | "settings"
                        )
                    })
                    .take(MAX_NAV_CHILDREN)
                    .collect();
            base.groups.push(NavGroup {
                label: str_field(
                    map,
                    "label",
                    &id,
                    "navigation.groups",
                    MAX_NAV_LABEL_LEN,
                    warnings,
                ),
                icon: str_field(
                    map,
                    "icon",
                    "",
                    "navigation.groups",
                    MAX_NAV_ICON_LEN,
                    warnings,
                ),
                id,
                children,
            });
        }
        if base.groups.is_empty() {
            warnings.push("navigation.groups: 全部非法，已回退内置默认分组".into());
            base.groups = NavigationSection::default().groups;
        }
    } else if obj.get("groups").is_some_and(|v| !v.is_null()) {
        return Err(ConfigError::InvalidField(
            "navigation.groups 必须是数组".into(),
        ));
    }

    let wanted = str_field(
        obj,
        "defaultGroupId",
        "",
        "navigation",
        MAX_NAV_LABEL_LEN,
        warnings,
    )
    .to_ascii_lowercase();
    if !wanted.is_empty() {
        if base.groups.iter().any(|g| g.id == wanted) {
            base.default_group_id = wanted;
        } else {
            warnings.push(format!(
                "navigation.defaultGroupId: {wanted} 不在分组里，已回退 {}",
                base.default_group_id
            ));
        }
    }
    base.sidebar_expanded = bool_field(obj, "sidebarExpanded", false, "navigation", warnings);
    base.home_keep_alive = bool_field(obj, "homeKeepAlive", true, "navigation", warnings);

    if let Some(raw) = obj.get("settings") {
        if raw.is_null() {
            return Err(ConfigError::InvalidField(
                "navigation.settings 必须是对象".into(),
            ));
        }
        let map = as_object(raw, "navigation.settings")?;
        base.settings.managed = bool_field(map, "managed", false, "navigation.settings", warnings);
        if let Some(paths) =
            str_list_field(map, "enabledEntryPaths", "navigation.settings", warnings)
        {
            base.settings.enabled_entry_paths = paths.into_iter().take(MAX_LIST_ITEMS).collect();
        }
    }
    if let Some(raw) = obj.get("wallpaper") {
        if raw.is_null() {
            return Err(ConfigError::InvalidField(
                "navigation.wallpaper 必须是对象".into(),
            ));
        }
        let map = as_object(raw, "navigation.wallpaper")?;
        base.wallpaper.enabled =
            bool_field(map, "enabled", false, "navigation.wallpaper", warnings);
        let url = str_field(map, "imageUrl", "", "navigation.wallpaper", 512, warnings);
        if !url.is_empty() && !is_http_url(&url) {
            return Err(ConfigError::InvalidField(
                "navigation.wallpaper.imageUrl 必须是 http(s) 图片地址".into(),
            ));
        }
        base.wallpaper.image_url = url;
        base.wallpaper.box_fit = enum_field(
            map,
            "boxFit",
            "cover",
            &[
                "cover",
                "contain",
                "fill",
                "fitWidth",
                "fitHeight",
                "none",
                "scaleDown",
            ],
            "navigation.wallpaper",
            warnings,
        );
        base.wallpaper.blur_sigma =
            int_field(map, "blurSigma", 0, 0, 60, "navigation.wallpaper", warnings);
        base.wallpaper.mask_opacity_percent = int_field(
            map,
            "maskOpacityPercent",
            35,
            0,
            100,
            "navigation.wallpaper",
            warnings,
        );
    }
    Ok(base)
}

// ------------------------------------------------------------------- startup

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StartupSection {
    pub managed: bool,
    pub agreement: Agreement,
    pub notice: Notice,
    pub exit_dialog: ExitDialog,
    pub show_splash_page: bool,
}

impl Default for StartupSection {
    fn default() -> Self {
        Self {
            managed: false,
            agreement: Agreement::default(),
            notice: Notice::default(),
            exit_dialog: ExitDialog::default(),
            show_splash_page: true,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Agreement {
    pub enabled: bool,
    pub required_version: i64,
    pub title_i18n: BTreeMap<String, String>,
    pub body_i18n: BTreeMap<String, String>,
}

impl Default for Agreement {
    fn default() -> Self {
        Self {
            enabled: true,
            required_version: 1,
            title_i18n: BTreeMap::new(),
            body_i18n: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Notice {
    pub enabled: bool,
    pub mode: String,
    pub dismissible: bool,
    pub title_i18n: BTreeMap<String, String>,
    pub body_i18n: BTreeMap<String, String>,
}

impl Default for Notice {
    fn default() -> Self {
        Self {
            enabled: false,
            mode: "once_per_revision".into(),
            dismissible: true,
            title_i18n: BTreeMap::new(),
            body_i18n: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExitDialog {
    pub enabled: bool,
    pub mode: String,
    pub dismissible: bool,
    pub show_donate: bool,
    pub title_i18n: BTreeMap<String, String>,
    pub body_i18n: BTreeMap<String, String>,
    pub qr_image_url: String,
    pub qr_caption_i18n: BTreeMap<String, String>,
    pub donate_body_i18n: BTreeMap<String, String>,
    pub confirm_text_i18n: BTreeMap<String, String>,
    pub cancel_text_i18n: BTreeMap<String, String>,
}

impl Default for ExitDialog {
    fn default() -> Self {
        Self {
            enabled: false,
            mode: "always".into(),
            dismissible: true,
            show_donate: true,
            title_i18n: BTreeMap::new(),
            body_i18n: BTreeMap::new(),
            qr_image_url: String::new(),
            qr_caption_i18n: BTreeMap::new(),
            donate_body_i18n: BTreeMap::new(),
            confirm_text_i18n: BTreeMap::new(),
            cancel_text_i18n: BTreeMap::new(),
        }
    }
}

const VALID_NOTICE_MODES: [&str; 2] = ["always", "once_per_revision"];

pub fn normalize_startup(
    obj: &Object,
    warnings: &mut Warnings,
) -> Result<StartupSection, ConfigError> {
    let mut base = StartupSection {
        managed: bool_field(obj, "managed", false, "startup", warnings),
        ..Default::default()
    };

    if let Some(raw) = obj.get("agreement") {
        let map = as_object(raw, "startup.agreement")?;
        base.agreement.enabled = bool_field(map, "enabled", true, "startup.agreement", warnings);
        base.agreement.required_version = int_field(
            map,
            "requiredVersion",
            1,
            0,
            100_000,
            "startup.agreement",
            warnings,
        );
        if map.contains_key("titleI18n") {
            base.agreement.title_i18n = i18n_field(map, "titleI18n", "startup.agreement", warnings);
        }
        if map.contains_key("bodyI18n") {
            base.agreement.body_i18n = i18n_field(map, "bodyI18n", "startup.agreement", warnings);
        }
    }
    if let Some(raw) = obj.get("notice") {
        let map = as_object(raw, "startup.notice")?;
        base.notice.enabled = bool_field(map, "enabled", false, "startup.notice", warnings);
        base.notice.mode = enum_field(
            map,
            "mode",
            "once_per_revision",
            &VALID_NOTICE_MODES,
            "startup.notice",
            warnings,
        );
        base.notice.dismissible = bool_field(map, "dismissible", true, "startup.notice", warnings);
        if map.contains_key("titleI18n") {
            base.notice.title_i18n = i18n_field(map, "titleI18n", "startup.notice", warnings);
        }
        if map.contains_key("bodyI18n") {
            base.notice.body_i18n = i18n_field(map, "bodyI18n", "startup.notice", warnings);
        }
        if base.notice.enabled && !base.notice.dismissible {
            warnings.push("startup.notice: 不可关闭公告有阻断主界面风险，请复核".into());
        }
    }
    if let Some(raw) = obj.get("exitDialog") {
        let map = as_object(raw, "startup.exitDialog")?;
        base.exit_dialog.enabled =
            bool_field(map, "enabled", false, "startup.exitDialog", warnings);
        base.exit_dialog.mode = enum_field(
            map,
            "mode",
            "always",
            &VALID_NOTICE_MODES,
            "startup.exitDialog",
            warnings,
        );
        base.exit_dialog.dismissible =
            bool_field(map, "dismissible", true, "startup.exitDialog", warnings);
        base.exit_dialog.show_donate =
            bool_field(map, "showDonate", true, "startup.exitDialog", warnings);
        let qr = str_field(map, "qrImageUrl", "", "startup.exitDialog", 512, warnings);
        if !qr.is_empty() && !is_http_url(&qr) {
            return Err(ConfigError::InvalidField(
                "startup.exitDialog.qrImageUrl 必须是 http(s) 图片地址".into(),
            ));
        }
        base.exit_dialog.qr_image_url = qr;
        for (key, target) in [
            ("titleI18n", &mut base.exit_dialog.title_i18n),
            ("bodyI18n", &mut base.exit_dialog.body_i18n),
            ("qrCaptionI18n", &mut base.exit_dialog.qr_caption_i18n),
            ("donateBodyI18n", &mut base.exit_dialog.donate_body_i18n),
            ("confirmTextI18n", &mut base.exit_dialog.confirm_text_i18n),
            ("cancelTextI18n", &mut base.exit_dialog.cancel_text_i18n),
        ] {
            if map.contains_key(key) {
                *target = i18n_field(map, key, "startup.exitDialog", warnings);
            }
        }
        if base.exit_dialog.enabled && !base.exit_dialog.dismissible {
            warnings
                .push("startup.exitDialog: 不可取消的退出弹窗会让用户无法留在 App，请复核".into());
        }
    }
    base.show_splash_page = bool_field(obj, "showSplashPage", true, "startup", warnings);
    Ok(base)
}

// -------------------------------------------------------------------- update

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateSection {
    pub managed: bool,
    pub auto_check: bool,
    pub check_interval_hours: i64,
    pub prompt: String,
    pub min_supported_version: String,
    pub version: String,
    pub version_num: i64,
    pub version_desc: String,
    pub update_id: String,
    pub allow_prerelease: bool,
    pub allow_user_override: bool,
    pub source: String,
    pub manifest_url: String,
    pub mirror_prefix: String,
    pub downloads: Downloads,
    pub mirror_urls: Vec<String>,
    pub changelog_i18n: BTreeMap<String, String>,
}

impl Default for UpdateSection {
    fn default() -> Self {
        Self {
            managed: false,
            auto_check: true,
            check_interval_hours: 24,
            prompt: "dialog".into(),
            min_supported_version: String::new(),
            version: String::new(),
            version_num: 0,
            version_desc: String::new(),
            update_id: String::new(),
            allow_prerelease: false,
            allow_user_override: true,
            source: "cloud".into(),
            manifest_url: String::new(),
            mirror_prefix: String::new(),
            downloads: Downloads::default(),
            mirror_urls: Vec::new(),
            changelog_i18n: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "kebab-case")]
pub struct Downloads {
    #[serde(rename = "arm64-v8a")]
    pub arm64_v8a: String,
    #[serde(rename = "armeabi-v7a")]
    pub armeabi_v7a: String,
}

impl Downloads {
    pub fn has_any(&self) -> bool {
        !self.arm64_v8a.is_empty() || !self.armeabi_v7a.is_empty()
    }

    pub fn get(&self, abi: &str) -> &str {
        match abi {
            "arm64-v8a" => &self.arm64_v8a,
            "armeabi-v7a" => &self.armeabi_v7a,
            _ => "",
        }
    }
}

const VALID_PROMPTS: [&str; 3] = ["none", "dialog", "force"];
const VALID_UPDATE_SOURCES: [&str; 5] = ["cloud", "github", "mirror", "custom", "upload"];

pub fn normalize_update(
    obj: &Object,
    warnings: &mut Warnings,
) -> Result<UpdateSection, ConfigError> {
    let mut base = UpdateSection {
        managed: bool_field(obj, "managed", false, "update", warnings),
        auto_check: bool_field(obj, "autoCheck", true, "update", warnings),
        check_interval_hours: int_field(obj, "checkIntervalHours", 24, 0, 8760, "update", warnings),
        prompt: enum_field(obj, "prompt", "dialog", &VALID_PROMPTS, "update", warnings),
        ..Default::default()
    };

    let min_version = str_field(obj, "minSupportedVersion", "", "update", 32, warnings);
    if !min_version.is_empty() && !version_re().is_match(&min_version) {
        return Err(ConfigError::InvalidField(
            "update.minSupportedVersion 格式应为 3.0.7 这样的数字点分版本".into(),
        ));
    }
    base.min_supported_version = min_version;

    let pinned = str_field(obj, "version", "", "update", 32, warnings);
    if !pinned.is_empty() && !version_re().is_match(&pinned) {
        return Err(ConfigError::InvalidField(
            "update.version 格式应为 3.0.43 这样的数字点分版本".into(),
        ));
    }
    base.version = pinned.clone();
    base.version_num = if pinned.is_empty() {
        0
    } else {
        let default_num = crate::flatten_version(&pinned) as i64;
        int_field(
            obj,
            "versionNum",
            default_num,
            0,
            99_999_999,
            "update",
            warnings,
        )
    };
    base.version_desc = str_field(obj, "versionDesc", "", "update", 2000, warnings);
    let update_id = str_field(obj, "updateId", "", "update", 40, warnings);
    base.update_id = if is_lib_update_id(&update_id) {
        update_id
    } else {
        String::new()
    };
    base.allow_prerelease = bool_field(obj, "allowPrerelease", false, "update", warnings);
    base.allow_user_override = bool_field(obj, "allowUserOverride", true, "update", warnings);
    base.source = enum_field(
        obj,
        "source",
        "cloud",
        &VALID_UPDATE_SOURCES,
        "update",
        warnings,
    );

    let manifest = str_field(obj, "manifestUrl", "", "update", 300, warnings);
    if !manifest.is_empty() && !is_http_url(&manifest) {
        return Err(ConfigError::InvalidField(
            "update.manifestUrl 必须是 http(s) 完整地址".into(),
        ));
    }
    base.manifest_url = manifest;

    let mut prefix = str_field(obj, "mirrorPrefix", "", "update", 200, warnings);
    if !prefix.is_empty() {
        if !is_http_url(&prefix) {
            return Err(ConfigError::InvalidField(
                "update.mirrorPrefix 必须是 http(s) 前缀".into(),
            ));
        }
        if !prefix.ends_with('/') {
            prefix.push('/');
        }
    }
    base.mirror_prefix = prefix;

    if let Some(raw) = obj.get("downloads") {
        let map = as_object(raw, "update.downloads")?;
        for abi in UPDATE_ABIS {
            let mut value = str_field(map, abi, "", "update.downloads", 500, warnings);
            if !value.is_empty() && !is_http_url(&value) {
                return Err(ConfigError::InvalidField(format!(
                    "update.downloads.{abi} 必须是 http(s) 完整地址"
                )));
            }
            if is_expiring_github_asset(&value) {
                warnings.push(format!(
                    "update.downloads.{abi} 是 GitHub 临时签名地址，已丢弃"
                ));
                value.clear();
            }
            match abi {
                "arm64-v8a" => base.downloads.arm64_v8a = value,
                "armeabi-v7a" => base.downloads.armeabi_v7a = value,
                _ => unreachable!(),
            }
        }
    }
    base.mirror_urls = urls_field(obj, "mirrorUrls", "update", warnings);
    if obj.contains_key("changelogI18n") {
        base.changelog_i18n = i18n_field(obj, "changelogI18n", "update", warnings);
    }
    if base.prompt == "force" {
        warnings.push("update.prompt=force 会阻断旧版本使用，请确认已配置可用下载地址".into());
    }
    if !base.version.is_empty() && !base.downloads.has_any() {
        warnings.push(format!(
            "update.version={} 但没有任何架构的下载地址",
            base.version
        ));
    }
    if base.source == "mirror" && base.mirror_prefix.is_empty() {
        warnings.push("update.source=mirror 但未填反代前缀，终端会回落到云端清单".into());
    }
    if matches!(base.source.as_str(), "custom" | "upload") && base.manifest_url.is_empty() {
        warnings.push("update.source=custom/upload 但未填清单地址".into());
    }
    Ok(base)
}

pub fn is_lib_update_id(value: &str) -> bool {
    let rest = value.strip_prefix("up_");
    matches!(rest, Some(r) if r.len() == 8 && r.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()))
}

// --------------------------------------------------------------------- iptv

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[derive(Default)]
pub struct IptvSection {
    pub managed: bool,
    pub sources: Vec<String>,
    pub groups: Vec<String>,
    pub channels: Vec<Channel>,
    pub epg_url: String,
    pub request_headers: RequestHeaders,
    pub packages: Vec<IptvPackage>,
    pub selected_package_ids: Vec<String>,
    pub package_ids: Vec<String>,
    pub lock_library: bool,
    pub library_revision: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct Channel {
    pub name: String,
    pub url: String,
    #[serde(default)]
    pub group: String,
    #[serde(default)]
    pub logo: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct RequestHeaders {
    #[serde(default)]
    pub user_agent: String,
    #[serde(default)]
    pub referer: String,
    #[serde(default)]
    pub cookie: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct IptvPackage {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub sources: Vec<String>,
    #[serde(default)]
    pub groups: Vec<IptvGroup>,
    #[serde(default)]
    pub channels: Vec<Channel>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct IptvGroup {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub source_id: String,
    #[serde(default)]
    pub channels: Vec<Channel>,
}

pub fn normalize_channels(
    raw: &[Value],
    field: &str,
    warnings: &mut Warnings,
) -> Result<Vec<Channel>, ConfigError> {
    let mut out: Vec<Channel> = Vec::new();
    for item in raw {
        let Some(map) = item.as_object() else {
            continue;
        };
        let name = str_field(map, "name", "", field, 200, warnings);
        let url = str_field(map, "url", "", field, 2000, warnings);
        if !is_iptv_url(&url) {
            warnings.push(format!("{field}: 忽略非法协议或空地址 {url}"));
            continue;
        }
        if out.iter().any(|c| c.url == url) {
            continue;
        }
        out.push(Channel {
            name,
            url,
            group: str_field(map, "group", "", field, 200, warnings),
            logo: str_field(map, "logo", "", field, 1000, warnings),
        });
        if out.len() >= MAX_IPTV_CHANNELS {
            warnings.push(format!(
                "{field}: 达到 {MAX_IPTV_CHANNELS} 个频道上限，已截断"
            ));
            break;
        }
    }
    Ok(out)
}

fn normalize_request_headers(
    raw: &Value,
    field: &str,
    warnings: &mut Warnings,
) -> Result<RequestHeaders, ConfigError> {
    let map = as_object(raw, field)?;
    Ok(RequestHeaders {
        user_agent: str_field(map, "userAgent", "", field, 500, warnings),
        referer: str_field(map, "referer", "", field, 500, warnings),
        cookie: str_field(map, "cookie", "", field, 2000, warnings),
    })
}

pub fn normalize_iptv(obj: &Object, warnings: &mut Warnings) -> Result<IptvSection, ConfigError> {
    let mut base = IptvSection {
        managed: bool_field(obj, "managed", false, "iptv", warnings),
        ..Default::default()
    };

    let epg = str_field(obj, "epgUrl", "", "iptv", 500, warnings);
    if !epg.is_empty() && !is_http_url(&epg) {
        warnings.push("iptv.epgUrl: 仅支持 http(s)，已忽略".into());
    } else {
        base.epg_url = epg;
    }
    if let Some(raw) = obj.get("requestHeaders") {
        base.request_headers = normalize_request_headers(raw, "iptv.requestHeaders", warnings)?;
    }
    if let Some(sources) = str_list_field(obj, "sources", "iptv", warnings) {
        base.sources = sources
            .into_iter()
            .filter(|s| is_http_url(s))
            .take(MAX_IPTV_SOURCES)
            .collect();
    }
    if let Some(groups) = str_list_field(obj, "groups", "iptv", warnings) {
        base.groups = groups.into_iter().take(MAX_LIST_ITEMS).collect();
    }
    if let Some(Value::Array(raw_packages)) = obj.get("packages") {
        let mut seen = std::collections::HashSet::new();
        let mut total_channels = 0usize;
        for item in raw_packages.iter().take(MAX_IPTV_PACKAGES) {
            let Some(map) = item.as_object() else {
                continue;
            };
            let id = str_field(map, "id", "", "iptv.packages", 64, warnings);
            if !is_package_id(&id) || !seen.insert(id.clone()) {
                warnings.push("iptv.packages: 忽略非法或重复的套餐 id".into());
                continue;
            }
            let room = MAX_PACKAGE_CHANNELS_TOTAL.saturating_sub(total_channels);
            let channels = if let Some(Value::Array(raw_channels)) = map.get("channels") {
                normalize_channels(raw_channels, "iptv.packages.channels", warnings)?
                    .into_iter()
                    .take(room)
                    .collect()
            } else {
                Vec::new()
            };
            total_channels += channels.len();
            base.packages.push(IptvPackage {
                name: str_field(map, "name", &id, "iptv.packages", 64, warnings),
                sources: str_list_field(map, "sources", "iptv.packages", warnings)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|s| is_http_url(s))
                    .take(20)
                    .collect(),
                groups: Vec::new(),
                id,
                channels,
            });
        }
    } else if obj.get("packages").is_some_and(|v| !v.is_null()) {
        return Err(ConfigError::InvalidField("iptv.packages 必须是数组".into()));
    }
    if let Some(Value::Array(raw_selected)) = obj.get("selectedPackageIds") {
        let valid: std::collections::HashSet<&str> =
            base.packages.iter().map(|p| p.id.as_str()).collect();
        let mut picked = Vec::new();
        for item in raw_selected {
            let Some(id) = item.as_str() else {
                return Err(ConfigError::InvalidField(
                    "iptv.selectedPackageIds 必须是字符串数组".into(),
                ));
            };
            let id = id.trim().to_owned();
            if !valid.contains(id.as_str()) {
                warnings.push(format!("iptv.selectedPackageIds: 忽略不存在的套餐 {id}"));
            } else if !picked.contains(&id) {
                picked.push(id);
            }
        }
        base.selected_package_ids = picked.into_iter().take(MAX_IPTV_PACKAGES).collect();
    }
    if let Some(package_ids) = string_array(obj, "packageIds", "iptv", MAX_IPTV_PACKAGES, warnings)
    {
        base.package_ids = package_ids
            .into_iter()
            .filter(|id| is_package_id(id))
            .collect();
    }
    base.lock_library = bool_field(obj, "lockLibrary", false, "iptv", warnings);
    base.library_revision = int_field(
        obj,
        "libraryRevision",
        0,
        0,
        1_000_000_000,
        "iptv",
        warnings,
    ) as u64;
    if let Some(Value::Array(raw_channels)) = obj.get("channels") {
        base.channels = normalize_channels(raw_channels, "iptv.channels", warnings)?;
    }
    if !base.selected_package_ids.is_empty() {
        base.channels.clear();
    }
    Ok(base)
}

pub fn is_package_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

// ---------------------------------------------------------------------- vod

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[derive(Default)]
pub struct VodSection {
    pub managed: bool,
    pub source_ids: Vec<String>,
    pub site_ids: Vec<String>,
    pub lock_library: bool,
    pub library_revision: u64,
    pub default_site_id: String,
    pub default_source_id: String,
    pub sources: Vec<VodSource>,
    pub sites: Vec<VodSite>,
    pub parses: Vec<VodParse>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct VodSource {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub mode: String,
    #[serde(default)]
    pub jar: String,
    #[serde(default)]
    pub spider_md5: String,
    #[serde(default)]
    pub spider_flavor: String,
    #[serde(default)]
    pub default_site_id: String,
    #[serde(default)]
    pub health: String,
    #[serde(default)]
    pub fail_count: i64,
    #[serde(default)]
    pub last_check_at: String,
    #[serde(default)]
    pub last_ok_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct VodSite {
    pub id: String,
    pub source_id: String,
    pub name: String,
    pub api: String,
    #[serde(default)]
    pub ext: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub jar: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub jar_md5: String,
    pub r#type: i64,
    pub searchable: i64,
    pub quick_search: i64,
    #[serde(default)]
    pub health: String,
    #[serde(default)]
    pub fail_count: i64,
    #[serde(default)]
    pub last_check_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct VodParse {
    pub name: String,
    pub url: String,
}

pub fn normalize_health(value: &str) -> String {
    match value {
        "ok" | "down" => value.to_owned(),
        _ => "unchecked".into(),
    }
}

pub fn is_lib_vod_source_id(id: &str) -> bool {
    matches!(id.strip_prefix("vs_"), Some(r) if r.len() == 8 && r.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()))
}

pub fn is_vod_site_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 96
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b':' | b'-'))
}

pub fn normalize_vod(obj: &Object, warnings: &mut Warnings) -> Result<VodSection, ConfigError> {
    let mut base = VodSection {
        managed: bool_field(obj, "managed", false, "vod", warnings),
        ..Default::default()
    };

    if let Some(ids) = string_array(obj, "sourceIds", "vod", MAX_VOD_SOURCES, warnings) {
        let mut seen = std::collections::HashSet::new();
        base.source_ids = ids
            .into_iter()
            .filter(|id| {
                if !is_lib_vod_source_id(id) {
                    warnings.push(format!("vod.sourceIds: 忽略格式非法的源 id {id}"));
                    return false;
                }
                seen.insert(id.clone())
            })
            .collect();
    }
    if let Some(ids) = string_array(obj, "siteIds", "vod", MAX_VOD_SITES, warnings) {
        let mut seen = std::collections::HashSet::new();
        base.site_ids = ids
            .into_iter()
            .filter(|id| {
                let ok = is_vod_site_id(id) && seen.insert(id.clone());
                if !ok {
                    warnings.push(format!("vod.siteIds: 忽略格式非法或重复的站点 id {id}"));
                }
                ok
            })
            .collect();
    }
    base.lock_library = bool_field(obj, "lockLibrary", false, "vod", warnings);
    base.library_revision =
        int_field(obj, "libraryRevision", 0, 0, 1_000_000_000, "vod", warnings) as u64;

    let default_site = str_field(obj, "defaultSiteId", "", "vod", 96, warnings);
    if !default_site.is_empty() && !is_vod_site_id(&default_site) {
        warnings.push(format!(
            "vod.defaultSiteId: 忽略格式非法的站点 id {default_site}"
        ));
    } else {
        base.default_site_id = default_site;
    }
    let default_source = str_field(obj, "defaultSourceId", "", "vod", 32, warnings);
    if !default_source.is_empty() && !is_lib_vod_source_id(&default_source) {
        warnings.push(format!(
            "vod.defaultSourceId: 忽略格式非法的线路 id {default_source}"
        ));
    } else {
        base.default_source_id = default_source;
    }

    if let Some(Value::Array(items)) = obj.get("sources") {
        for item in items.iter().take(MAX_VOD_SOURCES) {
            let Some(map) = item.as_object() else {
                continue;
            };
            let id = str_field(map, "id", "", "vod.sources", 32, warnings);
            if !is_lib_vod_source_id(&id) {
                continue;
            }
            base.sources.push(VodSource {
                name: str_field(map, "name", &id, "vod.sources", 64, warnings),
                url: str_field(map, "url", "", "vod.sources", 1000, warnings),
                mode: match str_field(map, "mode", "sites", "vod.sources", 32, warnings).as_str() {
                    "url" => "url".into(),
                    _ => "sites".into(),
                },
                jar: str_field(map, "jar", "", "vod.sources", 2000, warnings),
                spider_md5: str_field(map, "spiderMd5", "", "vod.sources", 64, warnings),
                spider_flavor: match str_field(
                    map,
                    "spiderFlavor",
                    "fongmi",
                    "vod.sources",
                    32,
                    warnings,
                )
                .as_str()
                {
                    "tvboxos" => "tvboxos".into(),
                    _ => "fongmi".into(),
                },
                default_site_id: str_field(map, "defaultSiteId", "", "vod.sources", 96, warnings),
                health: normalize_health(&str_field(
                    map,
                    "health",
                    "unchecked",
                    "vod.sources",
                    32,
                    warnings,
                )),
                fail_count: lenient_int(map.get("failCount").unwrap_or(&Value::Null), 0, 0, 9999),
                last_check_at: str_field(map, "lastCheckAt", "", "vod.sources", 40, warnings),
                last_ok_at: str_field(map, "lastOkAt", "", "vod.sources", 40, warnings),
                id,
            });
        }
    }
    if let Some(Value::Array(items)) = obj.get("sites") {
        for item in items.iter().take(MAX_VOD_SITES) {
            let Some(map) = item.as_object() else {
                continue;
            };
            let id = str_field(map, "id", "", "vod.sites", 96, warnings);
            let source_id = str_field(map, "sourceId", "", "vod.sites", 32, warnings);
            let api = str_field(map, "api", "", "vod.sites", 500, warnings);
            if !is_vod_site_id(&id) || api.is_empty() {
                continue;
            }
            base.sites.push(VodSite {
                name: str_field(map, "name", &id, "vod.sites", 64, warnings),
                api,
                ext: str_field(map, "ext", "", "vod.sites", 1000, warnings),
                jar: str_field(map, "jar", "", "vod.sites", 2000, warnings),
                jar_md5: str_field(map, "jarMd5", "", "vod.sites", 64, warnings),
                r#type: int_field(map, "type", 0, 0, 4, "vod.sites", warnings),
                searchable: int_field(map, "searchable", 0, 0, 2, "vod.sites", warnings),
                quick_search: int_field(map, "quickSearch", 0, 0, 2, "vod.sites", warnings),
                health: normalize_health(&str_field(
                    map,
                    "health",
                    "unchecked",
                    "vod.sites",
                    32,
                    warnings,
                )),
                fail_count: lenient_int(map.get("failCount").unwrap_or(&Value::Null), 0, 0, 9999),
                last_check_at: str_field(map, "lastCheckAt", "", "vod.sites", 40, warnings),
                source_id,
                id,
            });
        }
    }
    if let Some(Value::Array(items)) = obj.get("parses") {
        for item in items.iter().take(MAX_VOD_PARSES) {
            let Some(map) = item.as_object() else {
                continue;
            };
            base.parses.push(VodParse {
                name: str_field(map, "name", "", "vod.parses", 200, warnings),
                url: str_field(map, "url", "", "vod.parses", 2000, warnings),
            });
        }
    }
    Ok(base)
}

// ---------------------------------------------------------------------- pan

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct PanSection {
    pub managed: bool,
    #[serde(default)]
    pub account_ids: Vec<String>,
    #[serde(default)]
    pub targets: Vec<PanTarget>,
    #[serde(default)]
    pub prefs_file: String,
    #[serde(default)]
    pub entries: Vec<PanEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct PanTarget {
    pub prefs_file: String,
    #[serde(default)]
    pub entries: Vec<PanEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct PanEntry {
    pub key: String,
    #[serde(default)]
    pub value: String,
}

pub fn is_pan_account_id(id: &str) -> bool {
    matches!(id.strip_prefix("pn_"), Some(r) if r.len() == 8 && r.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()))
}

pub fn is_prefs_file(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 60
        && name.ends_with(".xml")
        && name[..name.len() - 4]
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

pub fn normalize_pan_entries(
    raw: Option<&Value>,
    field: &str,
    warnings: &mut Warnings,
) -> Vec<PanEntry> {
    let Some(Value::Array(items)) = raw else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items.iter().take(MAX_PAN_ENTRIES) {
        let Some(map) = item.as_object() else {
            continue;
        };
        let key = str_field(map, "key", "", field, MAX_PAN_KEY_LEN, warnings);
        if key.is_empty()
            || !key
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
        {
            warnings.push(format!("{field}: 忽略非法键名 {key}"));
            continue;
        }
        let value = str_field(map, "value", "", field, MAX_PAN_VALUE_LEN, warnings);
        out.push(PanEntry { key, value });
    }
    out
}

pub fn normalize_pan(obj: &Object, warnings: &mut Warnings) -> Result<PanSection, ConfigError> {
    let mut base = PanSection {
        managed: bool_field(obj, "managed", false, "pan", warnings),
        ..Default::default()
    };

    if let Some(Value::Array(raw_ids)) = obj.get("accountIds") {
        let mut ids = Vec::new();
        for item in raw_ids {
            let id = item.as_str().unwrap_or_default().trim().to_owned();
            if !is_pan_account_id(&id) {
                warnings.push(format!("pan.accountIds: 忽略格式非法的账号 id {id}"));
            } else if !ids.contains(&id) {
                ids.push(id);
            }
            if ids.len() >= MAX_PAN_ACCOUNTS {
                break;
            }
        }
        base.account_ids = ids;
    } else if obj.get("accountIds").is_some_and(|v| !v.is_null()) {
        return Err(ConfigError::InvalidField(
            "pan.accountIds 必须是数组".into(),
        ));
    }

    if let Some(Value::Array(raw_targets)) = obj.get("targets") {
        for (index, item) in raw_targets.iter().take(MAX_PAN_TARGETS).enumerate() {
            let Some(map) = item.as_object() else {
                continue;
            };
            let prefs_file = str_field(map, "prefsFile", "", "pan.targets", 64, warnings);
            if !is_prefs_file(&prefs_file) {
                warnings.push(format!(
                    "pan.targets[{index}]: 非法 shared_prefs 文件名，已忽略"
                ));
                continue;
            }
            base.targets.push(PanTarget {
                entries: normalize_pan_entries(map.get("entries"), "pan.targets.entries", warnings),
                prefs_file,
            });
        }
    } else if obj.get("targets").is_some_and(|v| !v.is_null()) {
        return Err(ConfigError::InvalidField("pan.targets 必须是数组".into()));
    }

    let prefs = str_field(obj, "prefsFile", "", "pan", 64, warnings);
    base.prefs_file = if !prefs.is_empty() && !is_prefs_file(&prefs) {
        warnings.push("pan.prefsFile: 只接受 shared_prefs 目录下的 .xml 文件名，已忽略".into());
        String::new()
    } else {
        prefs
    };
    base.entries = normalize_pan_entries(obj.get("entries"), "pan.entries", warnings);

    let has_content = !base.account_ids.is_empty()
        || !base.targets.is_empty()
        || (!base.prefs_file.is_empty() && !base.entries.is_empty());
    if base.managed && !has_content {
        warnings.push("pan: managed 为 true 但没有任何账号引用或键值对，终端会忽略该节".into());
    }
    Ok(base)
}
