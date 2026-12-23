use thiserror::Error;

/// Errors raised while validating or normalizing SUTV cloud configuration.
#[derive(Debug, Error)]
pub enum ConfigError {
    #[error("配置文档必须是对象")]
    NotObject,

    #[error("不支持的 schemaVersion: {0}（当前 1）")]
    UnsupportedSchemaVersion(String),

    #[error("revision 必须是非负整数")]
    InvalidRevision,

    #[error("{0}")]
    InvalidField(String),

    #[error("JSON 解析失败: {0}")]
    Json(#[from] serde_json::Error),
}
