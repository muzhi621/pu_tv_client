//! Localized text resolution for cloud startup notices and dialogs.

use std::collections::BTreeMap;

/// Resolution order: exact locale -> `zh` -> first non-empty value.
pub fn localize_i18n(map: &BTreeMap<String, String>, locale: &str) -> String {
    if let Some(text) = map.get(locale).filter(|s| !s.is_empty()) {
        return text.clone();
    }
    if let Some(text) = map.get("zh").filter(|s| !s.is_empty()) {
        return text.clone();
    }
    map.values()
        .find(|s| !s.is_empty())
        .cloned()
        .unwrap_or_default()
}
