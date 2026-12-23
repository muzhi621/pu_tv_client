//! Home navigation semantics: three buttons in group order, focus starts at
//! the first button; cloud `navigation.settings` only controls settings-page
//! entry visibility, never adds or removes home buttons.

use sutv_contract::NavigationSection;

pub const NAV_ENTRY_VOD_BROWSE: &str = "vodBrowse";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HomeButton {
    pub id: String,
    pub label: String,
    pub icon: String,
}

/// Three home buttons in cloud group order (default: IPTV -> 影音 -> 设置).
/// The first entry is the power-on focus target.
pub fn home_buttons(nav: &NavigationSection) -> Vec<HomeButton> {
    nav.groups
        .iter()
        .map(|g| HomeButton {
            id: g.id.clone(),
            label: g.label.clone(),
            icon: g.icon.clone(),
        })
        .collect()
}

/// Cloud `navigation.settings.enabledEntryPaths` is a hide-only whitelist:
/// empty means all entries enabled; otherwise only listed paths are shown.
pub fn is_settings_entry_enabled(nav: &NavigationSection, path: &str) -> bool {
    if !nav.settings.managed {
        return true;
    }
    let paths = &nav.settings.enabled_entry_paths;
    if paths.is_empty() {
        return true;
    }
    paths.iter().any(|p| p == path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use sutv_contract::Sections;

    #[test]
    fn three_buttons_in_order_and_settings_whitelist() {
        let nav = NavigationSection::default();
        let buttons = home_buttons(&nav);
        assert_eq!(buttons.len(), 3);
        assert_eq!(buttons[0].id, "iptv");
        assert_eq!(buttons[1].id, "vod");
        assert_eq!(buttons[2].id, "settings");

        let mut nav = nav;
        nav.settings.managed = true;
        nav.settings.enabled_entry_paths = vec!["about".into()];
        assert!(is_settings_entry_enabled(&nav, "about"));
        assert!(!is_settings_entry_enabled(&nav, "update"));
        assert!(is_settings_entry_enabled(
            &Sections::default().navigation,
            "update"
        ));
    }
}
