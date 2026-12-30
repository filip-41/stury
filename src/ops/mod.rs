//! High-level document editing and query operations built on the lossless CST and columnar engine.

#![forbid(unsafe_code)]

#[cfg(all(feature = "cst", feature = "fmt-json"))]
pub mod anonymize;
#[cfg(feature = "cst")]
pub mod diff;
#[cfg(feature = "cst")]
pub mod edit;
#[cfg(all(feature = "fmt-html", feature = "query-nav"))]
pub mod html_rewrite;
pub mod outline;
#[cfg(feature = "query-core")]
pub mod pipeline;
#[cfg(feature = "query-core")]
pub mod query;
#[cfg(feature = "schema-validate")]
pub mod schema;
#[cfg(feature = "dbsty")]
pub mod store;
#[cfg(feature = "schema-tools")]
pub mod synth;
