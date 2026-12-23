//! SUTV cloud configuration contract: DTOs, normalization, limits and library models.
//!
//! This crate is the Rust counterpart of `edge-functions/_lib/contract.js` and
//! `cloud/schema.py` in `pu_tv_cloud`. It is pure (no IO, no global state) so
//! the same rules can be verified on host and device.

pub mod document;
pub mod error;
pub mod library;
pub mod limits;
pub mod sections;
pub mod value;

pub use document::{
    ConfigDocument, check_document_size, etag_for, flatten_version, normalize_document,
    normalize_sections,
};
pub use error::ConfigError;
pub use library::{
    Bundle, Library, LibraryIptv, LibraryIptvGroup, LibraryIptvPackage, LibraryUpdate, LibraryVod,
    PanAccount, PanLibrary,
};
pub use limits::*;
pub use sections::*;
pub use value::*;
