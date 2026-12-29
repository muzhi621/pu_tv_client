//! SUTV TVBox VOD source/site expansion, health-aware selection and pan credentials.

pub mod expand;
pub mod selection;

pub use expand::{
    expand_pan, expand_vod_sites, mirror_jar_keys, pick_vod_default_site_id,
    pick_vod_default_source_id,
};
pub use selection::{
    LocalSiteStats, default_site_for, fallback_order, is_site_usable, jar_for, rank_sites,
    requires_spider_jar, spider_md5_for, usable_sources,
};
