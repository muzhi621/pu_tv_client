//! SUTV navigation, startup and update/version policy.

pub mod navigation;
pub mod startup;
pub mod version;

pub use navigation::{HomeButton, NAV_ENTRY_VOD_BROWSE, home_buttons, is_settings_entry_enabled};
pub use startup::localize_i18n;
pub use sutv_contract::flatten_version;
pub use version::{
    MAX_AUTO_SWITCH_SITES, UpdateSource, apply_mirror_prefix, is_newer_version,
    resolve_manifest_url, select_download,
};
