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
pub mod inspect;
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

/// Writes UTF-8 `s` as a double-quoted RFC 8259 JSON string into any [`crate::model::write::AsciiSink`]
/// (`String` or `Vec<u8>`).
#[inline]
#[allow(dead_code)]
pub(crate) fn push_json_str<S: crate::model::write::AsciiSink>(out: &mut S, s: &str) {
    crate::model::write::write_json_escaped_str_sink(s.as_bytes(), false, out);
}
