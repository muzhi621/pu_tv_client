//! IPTV channel expansion from inline packages or the global resource library,
//! aligned with `expandIptvChannels` in `contract.js` / `schema.py`.

use std::collections::HashSet;

use sutv_contract::{
    Channel, ConfigDocument, ConfigError, IptvGroup, IptvPackage, Library, LibraryIptvGroup,
    LibraryIptvPackage, MAX_IPTV_CHANNELS, MAX_LIST_ITEMS,
};

/// Flatten a package's groups into channels, overriding each channel's group
/// with the group name (matching `packageChannels` in `contract.js`).
pub fn package_channels(pkg: &IptvPackage) -> Vec<Channel> {
    if pkg.groups.is_empty() {
        return pkg.channels.clone();
    }
    let mut out = Vec::new();
    for group in &pkg.groups {
        let name = group.name.trim().to_owned();
        for channel in &group.channels {
            let mut c = channel.clone();
            if !name.is_empty() {
                c.group = name.clone();
            }
            out.push(c);
        }
    }
    out
}

fn library_package_channels(pkg: &LibraryIptvPackage) -> Vec<Channel> {
    if pkg.groups.is_empty() {
        return pkg.channels.clone();
    }
    let mut out = Vec::new();
    for group in &pkg.groups {
        let name = group.name.trim().to_owned();
        for channel in &group.channels {
            let mut c = channel.clone();
            if !name.is_empty() {
                c.group = name.clone();
            }
            out.push(c);
        }
    }
    out
}

/// Expand `iptv.channels` and `iptv.groups` for a device document.
/// `library == None` preserves the legacy inline-package behaviour.
pub fn expand_iptv_channels(
    doc: &ConfigDocument,
    library: Option<&Library>,
) -> Result<ConfigDocument, ConfigError> {
    let mut out = doc.clone();
    let iptv = &mut out.sections.iptv;
    let locked = iptv.lock_library;

    // EPG backfill: managed && !locked && empty device URL, before early return.
    if iptv.managed && !locked && iptv.epg_url.is_empty() {
        if let Some(lib_epg) = library
            .map(|l| l.iptv.epg_url.as_str())
            .filter(|s| !s.is_empty())
        {
            iptv.epg_url = lib_epg.to_owned();
        }
    }

    let lib_packages: &[LibraryIptvPackage] =
        library.map(|l| l.iptv.packages.as_slice()).unwrap_or(&[]);
    let ref_ids: &[String] = if locked { &[] } else { &iptv.package_ids };
    let use_library = !ref_ids.is_empty() && lib_packages.iter().any(|p| ref_ids.contains(&p.id));
    let ids: &[String] = if use_library {
        ref_ids
    } else {
        &iptv.selected_package_ids
    };
    if ids.is_empty() {
        return Ok(out);
    }

    let mut seen = HashSet::new();
    let mut channels = Vec::new();
    for id in ids {
        let pkg_channels: Vec<Channel> = if use_library {
            lib_packages
                .iter()
                .find(|p| p.id == *id)
                .map(library_package_channels)
                .unwrap_or_default()
        } else {
            iptv.packages
                .iter()
                .find(|p| p.id == *id)
                .map(package_channels)
                .unwrap_or_default()
        };
        for channel in pkg_channels {
            let key = channel.url.to_ascii_lowercase();
            if key.is_empty() || !seen.insert(key) {
                continue;
            }
            channels.push(channel);
            if channels.len() >= MAX_IPTV_CHANNELS {
                break;
            }
        }
        if channels.len() >= MAX_IPTV_CHANNELS {
            break;
        }
    }
    if use_library {
        for channel in &iptv.channels {
            let key = channel.url.to_ascii_lowercase();
            if key.is_empty() || !seen.insert(key) {
                continue;
            }
            channels.push(channel.clone());
            if channels.len() >= MAX_IPTV_CHANNELS {
                break;
            }
        }
    }
    let mut groups = Vec::new();
    for channel in &channels {
        if !channel.group.is_empty() && !groups.contains(&channel.group) {
            groups.push(channel.group.clone());
        }
    }
    iptv.channels = channels;
    iptv.groups = groups.into_iter().take(MAX_LIST_ITEMS).collect();
    Ok(out)
}

/// Helper to convert a library group into an inline package group.
pub fn group_from_library(g: &LibraryIptvGroup) -> IptvGroup {
    IptvGroup {
        id: g.id.clone(),
        name: g.name.clone(),
        source_id: g.source_id.clone(),
        channels: g.channels.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use sutv_contract::Sections;

    #[test]
    fn expands_library_packages_and_backfills_epg() {
        let mut doc = ConfigDocument::with_sections(Sections::default(), 1, "now");
        doc.sections.iptv.managed = true;
        doc.sections.iptv.package_ids = vec!["pkg_1".into()];

        let mut library = Library::default();
        library.iptv.epg_url = "https://epg.example.com/xmltv".into();
        library.iptv.packages.push(LibraryIptvPackage {
            id: "pkg_1".into(),
            name: "央视".into(),
            groups: vec![LibraryIptvGroup {
                id: "g_00000001".into(),
                name: "央视".into(),
                source_id: "s_00000001".into(),
                channels: vec![
                    Channel {
                        name: "CCTV1".into(),
                        url: "http://a/1.m3u8".into(),
                        group: String::new(),
                        logo: String::new(),
                    },
                    Channel {
                        name: "CCTV1-dup".into(),
                        url: "http://a/1.m3u8".into(),
                        group: String::new(),
                        logo: String::new(),
                    },
                ],
            }],
            channels: Vec::new(),
        });
        let expanded = expand_iptv_channels(&doc, Some(&library)).unwrap();
        assert_eq!(
            expanded.sections.iptv.epg_url,
            "https://epg.example.com/xmltv"
        );
        assert_eq!(expanded.sections.iptv.channels.len(), 1);
        assert_eq!(expanded.sections.iptv.channels[0].group, "央视");
        assert_eq!(expanded.sections.iptv.groups, vec!["央视"]);
    }

    #[test]
    fn lock_library_prevents_epg_backfill() {
        let mut doc = ConfigDocument::with_sections(Sections::default(), 1, "now");
        doc.sections.iptv.managed = true;
        doc.sections.iptv.lock_library = true;
        doc.sections.iptv.package_ids = vec!["pkg_1".into()];
        let mut library = Library::default();
        library.iptv.epg_url = "https://epg.example.com/xmltv".into();
        let expanded = expand_iptv_channels(&doc, Some(&library)).unwrap();
        assert!(expanded.sections.iptv.epg_url.is_empty());
    }
}
