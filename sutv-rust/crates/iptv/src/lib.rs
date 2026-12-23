//! SUTV IPTV playlist parsing, channel package expansion and XMLTV EPG.

pub mod epg;
pub mod expand;
pub mod m3u;
pub mod txt;

pub use epg::{
    EpgChannel, EpgGuide, EpgLookup, EpgParseError, EpgProgramme, format_range,
    normalize_channel_name, parse_xmltv, parse_xmltv_time,
};
pub use expand::{expand_iptv_channels, group_from_library, package_channels};
pub use m3u::{IptvChannel, PlaylistParseResult, parse_m3u};
pub use txt::parse_txt;
