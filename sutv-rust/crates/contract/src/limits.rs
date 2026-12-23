//! Capacity limits mirrored from `contract.js` and `schema.py`.
//! Keep in sync with `MAX_*` constants on both cloud implementations.

pub const SCHEMA_VERSION: u32 = 1;
pub const LIBRARY_SCHEMA_VERSION: u32 = 1;
pub const BUNDLE_SCHEMA_VERSION: u32 = 1;

pub const SECTION_KEYS: [&str; 6] = ["navigation", "startup", "update", "iptv", "vod", "pan"];

pub const MAX_TEXT_LEN: usize = 20_000;
pub const MAX_LIST_ITEMS: usize = 200;
pub const MAX_DOCUMENT_BYTES: usize = 900 * 1024;

pub const MAX_NAV_GROUPS: usize = 8;
pub const MAX_NAV_CHILDREN: usize = 30;
pub const MAX_NAV_LABEL_LEN: usize = 32;
pub const MAX_NAV_ICON_LEN: usize = 64;

pub const MAX_IPTV_CHANNELS: usize = 3000;
pub const MAX_IPTV_PACKAGES: usize = 12;
pub const MAX_PACKAGE_CHANNELS_TOTAL: usize = 5000;
pub const MAX_IPTV_GROUPS: usize = 24;
pub const MAX_GROUP_CHANNELS: usize = 800;
pub const MAX_IPTV_SOURCES: usize = 20;

pub const MAX_VOD_SOURCES: usize = 20;
pub const MAX_VOD_SITES: usize = 500;
pub const MAX_VOD_SITES_PER_SOURCE: usize = 200;
pub const MAX_VOD_PARSES: usize = 20;
pub const MAX_MANUAL_SEED_URLS: usize = 50;

pub const MAX_LIBRARY_SOURCES: usize = 30;
pub const MAX_LIBRARY_VOD_SOURCES: usize = 250;
pub const MAX_LIBRARY_VOD_SITES: usize = 2000;
pub const MAX_LIBRARY_UPDATES: usize = 30;
pub const MAX_LIBRARY_BYTES: usize = MAX_DOCUMENT_BYTES;
pub const MAX_LIBRARY_REVISION: u64 = 1_000_000_000;

pub const MAX_PAN_ENTRIES: usize = 30;
pub const MAX_PAN_KEY_LEN: usize = 80;
pub const MAX_PAN_VALUE_LEN: usize = 8192;
pub const MAX_PAN_ACCOUNTS: usize = 20;
pub const MAX_PAN_TARGETS: usize = 8;
pub const MAX_APK_BYTES: usize = 200 * 1024 * 1024;
pub const MAX_BUNDLES: usize = 20;

pub const PAN_JAR_PREFS_FILE: &str = "NewWexFnw_preferences.xml";
pub const UPDATE_ABIS: [&str; 2] = ["arm64-v8a", "armeabi-v7a"];
