use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::error::ConfigError;
use crate::limits::{MAX_DOCUMENT_BYTES, SCHEMA_VERSION, SECTION_KEYS};
use crate::sections::{
    Sections, normalize_iptv, normalize_navigation, normalize_pan, normalize_startup,
    normalize_update, normalize_vod,
};
use crate::value::{Object, Warnings, as_object};

/// Cloud configuration document served to TV clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfigDocument {
    pub schema_version: u32,
    pub revision: u64,
    pub updated_at: String,
    pub sections: Sections,
}

impl ConfigDocument {
    pub fn with_sections(sections: Sections, revision: u64, updated_at: impl Into<String>) -> Self {
        Self {
            schema_version: SCHEMA_VERSION,
            revision,
            updated_at: updated_at.into(),
            sections,
        }
    }

    pub fn etag(&self) -> String {
        etag_for(self.revision)
    }

    pub fn encode(&self) -> Result<String, ConfigError> {
        Ok(serde_json::to_string(self)?)
    }
}

/// `"<revision>"` quoted ETag, matching `contract.js` `etagFor`.
pub fn etag_for(revision: u64) -> String {
    format!("\"{revision}\"")
}

/// Product-bit version flattening: `3.0.43` -> `130043`.
/// Uses leading digits per component to match `Number.parseInt` in `contract.js`.
pub fn flatten_version(version: &str) -> u64 {
    let mut parts = version.split('.');
    let major = parts.next().map(leading_digits).unwrap_or(0);
    let minor = parts.next().map(leading_digits).unwrap_or(0);
    let patch = parts.next().map(leading_digits).unwrap_or(0);
    100_000 + major * 10_000 + minor * 100 + patch
}

fn leading_digits(s: &str) -> u64 {
    let digits: String = s.trim().chars().take_while(char::is_ascii_digit).collect();
    digits.parse().unwrap_or(0)
}

/// Validate and normalize a raw configuration document.
/// Unknown sections are ignored with a warning, missing sections receive seed defaults.
pub fn normalize_document(raw: &Value) -> Result<(ConfigDocument, Warnings), ConfigError> {
    let obj = as_object(raw, "配置文档")?;
    let version = obj.get("schemaVersion").and_then(Value::as_u64);
    if version != Some(SCHEMA_VERSION as u64) {
        return Err(ConfigError::UnsupportedSchemaVersion(
            obj.get("schemaVersion")
                .map(Value::to_string)
                .unwrap_or_else(|| "null".into()),
        ));
    }
    let revision = match obj.get("revision") {
        None | Some(Value::Null) => 0,
        Some(Value::Number(n)) if n.is_u64() => n.as_u64().unwrap_or(0),
        _ => return Err(ConfigError::InvalidRevision),
    };
    let updated_at = obj
        .get("updatedAt")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_owned();
    let (sections, mut warnings) = normalize_sections(obj.get("sections").unwrap_or(&Value::Null))?;
    Ok((
        ConfigDocument::with_sections(sections, revision, updated_at),
        std::mem::take(&mut warnings),
    ))
}

/// Validate and normalize the `sections` object of a configuration document.
pub fn normalize_sections(raw: &Value) -> Result<(Sections, Warnings), ConfigError> {
    let obj = as_object(raw, "sections")?;
    let mut warnings = Vec::new();
    let unknown: Vec<&str> = obj
        .keys()
        .map(String::as_str)
        .filter(|k| !SECTION_KEYS.contains(k))
        .collect();
    if !unknown.is_empty() {
        warnings.push(format!("忽略未知节: {}", unknown.join(", ")));
    }
    let mut sections = Sections::default();
    for key in SECTION_KEYS {
        let Some(value) = obj.get(key) else { continue };
        if value.is_null() {
            continue;
        }
        let part: &Object = as_object(value, key)?;
        match key {
            "navigation" => sections.navigation = normalize_navigation(part, &mut warnings)?,
            "startup" => sections.startup = normalize_startup(part, &mut warnings)?,
            "update" => sections.update = normalize_update(part, &mut warnings)?,
            "iptv" => sections.iptv = normalize_iptv(part, &mut warnings)?,
            "vod" => sections.vod = normalize_vod(part, &mut warnings)?,
            "pan" => sections.pan = normalize_pan(part, &mut warnings)?,
            _ => unreachable!(),
        }
    }
    Ok((sections, warnings))
}

/// Check the 900 KB document budget used by the cloud contract.
pub fn check_document_size(raw_json: &str) -> Result<(), ConfigError> {
    if raw_json.len() > MAX_DOCUMENT_BYTES {
        return Err(ConfigError::InvalidField(format!(
            "配置文档超过 {MAX_DOCUMENT_BYTES} 字节上限"
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn flatten_version_matches_cloud_rule() {
        assert_eq!(flatten_version("3.0.43"), 130_043);
        assert_eq!(flatten_version("3.0.7"), 130_007);
        assert_eq!(flatten_version(""), 100_000);
        assert_eq!(flatten_version("3.0.43-beta"), 130_043);
        assert_eq!(etag_for(42), "\"42\"");
    }
}
