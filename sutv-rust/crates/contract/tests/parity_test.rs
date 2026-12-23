//! Golden parity against `pu_tv_cloud/cloud/schema.py` fixtures.
//! Regenerate fixtures with `python scripts/gen_fixtures.py` after cloud changes.

use std::path::PathBuf;

use serde_json::Value;
use sutv_contract::normalize_document;

fn fixture(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(name);
    let raw = std::fs::read_to_string(path).unwrap_or_else(|e| panic!("fixture {name}: {e}"));
    serde_json::from_str(&raw).expect("valid fixture JSON")
}

#[test]
fn parity_with_cloud_schema() {
    for name in [
        "seed",
        "iptv_channels",
        "update_expiring",
        "pan_mirror",
        "vod_health",
    ] {
        let input = fixture(&format!("{name}_input.json"));
        let expected = fixture(&format!("{name}_normalized.json"));
        let (doc, _) = normalize_document(&input).unwrap_or_else(|e| panic!("{name}: {e}"));
        let actual = serde_json::to_value(&doc.sections).unwrap();
        assert_eq!(
            serde_json::to_string_pretty(&actual).unwrap(),
            serde_json::to_string_pretty(&expected).unwrap(),
            "normalize_document parity mismatch for {name}"
        );
    }
}
