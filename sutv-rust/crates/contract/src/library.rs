//! Global resource library models shared by IPTV, VOD and update expansion.
//! Optional fields default leniently so older library documents keep decoding.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::limits::{BUNDLE_SCHEMA_VERSION, LIBRARY_SCHEMA_VERSION};
use crate::sections::{Channel, Downloads, PanEntry, VodParse, VodSite, VodSource};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct Library {
    #[serde(default = "library_schema_version")]
    pub schema_version: u32,
    #[serde(default)]
    pub revision: u64,
    #[serde(default)]
    pub updated_at: String,
    #[serde(default)]
    pub iptv: LibraryIptv,
    #[serde(default)]
    pub vod: LibraryVod,
    #[serde(default)]
    pub updates: Vec<LibraryUpdate>,
}

fn library_schema_version() -> u32 {
    LIBRARY_SCHEMA_VERSION
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct LibraryIptv {
    #[serde(default)]
    pub epg_url: String,
    #[serde(default)]
    pub packages: Vec<LibraryIptvPackage>,
    #[serde(default)]
    pub groups: Vec<LibraryIptvGroup>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct LibraryIptvPackage {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub channels: Vec<Channel>,
    #[serde(default)]
    pub groups: Vec<LibraryIptvGroup>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct LibraryIptvGroup {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub source_id: String,
    #[serde(default)]
    pub channels: Vec<Channel>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct LibraryVod {
    #[serde(default)]
    pub default_site_id: String,
    #[serde(default)]
    pub sources: Vec<VodSource>,
    #[serde(default)]
    pub sites: Vec<VodSite>,
    #[serde(default)]
    pub parses: Vec<VodParse>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct LibraryUpdate {
    pub id: String,
    pub version: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub desc: String,
    #[serde(default)]
    pub urls: Downloads,
    #[serde(default)]
    pub files: Downloads,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct PanLibrary {
    #[serde(default)]
    pub accounts: Vec<PanAccount>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct PanAccount {
    pub id: String,
    #[serde(default)]
    pub prefs_file: String,
    #[serde(default)]
    pub entries: Vec<PanEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Bundle {
    #[serde(default = "bundle_schema_version")]
    pub schema_version: u32,
    pub id: String,
    #[serde(default)]
    pub sections: BTreeMap<String, serde_json::Value>,
}

fn bundle_schema_version() -> u32 {
    BUNDLE_SCHEMA_VERSION
}
