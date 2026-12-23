use std::path::PathBuf;

use serde_json::Value;
use sutv_contract::normalize_document;
use sutv_vod::expand_pan;

#[test]
fn pan_expansion_parity_with_cloud_schema() {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../contract/tests/fixtures");
    let input: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.join("pan_mirror_input.json")).unwrap())
            .unwrap();
    let expected: Value = serde_json::from_str(
        &std::fs::read_to_string(dir.join("pan_mirror_expanded.json")).unwrap(),
    )
    .unwrap();
    let doc = normalize_document(&input).unwrap().0;
    let actual = serde_json::to_value(expand_pan(&doc, None).sections.pan).unwrap();
    assert_eq!(actual, expected, "expandPan parity mismatch");
}
