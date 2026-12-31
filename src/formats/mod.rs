//! Parsers, stream processors, and streaming writers for supported structured data formats.

/// Zero-dependency Apache Arrow IPC (File & Stream) reader and streaming batch writer.
#[cfg(feature = "fmt-arrow")]
pub mod arrow;
/// Zero-dependency Apache Avro 1.11.1 Object Container File (OCF) reader and streaming writer.
#[cfg(feature = "fmt-avro")]
pub mod avro;
/// RFC 8949 CBOR streaming reader (`TreeTape` + `TreeFacts`) and deterministic writer.
#[cfg(feature = "fmt-binary")]
pub mod cbor;
/// Parallel SIMD CSV/TSV reader, schema sniffer, and streaming writer.
#[cfg(feature = "fmt-csv")]
pub mod csv;
/// Non-draining multi-format binary, compression, archive, and text stream sniffer.
pub mod detect;
/// Single `match FormatId` gateway for tree/table readers, validators, CST drivers, and writers.
#[doc(hidden)]
pub mod dispatch;
/// Dotenv (`.env`) lossless Concrete Syntax Tree (CST) parser, tape projector, edit driver, and
/// streaming writer.
#[cfg(feature = "fmt-config")]
pub mod dotenv;
/// HCL2 lossless Concrete Syntax Tree (CST) parser, tape projector, edit driver, and streaming writer.
#[cfg(feature = "fmt-config")]
pub mod hcl;
/// WHATWG HTML5 tolerant parser and streaming HTML5 writer (the constant-RAM streaming HTML
/// rewriter lives in `ops::html_rewrite`).
#[cfg(feature = "fmt-html")]
pub mod html;
/// INI configuration format lossless Concrete Syntax Tree (CST) parser, tape projector, edit
/// driver, and streaming writer.
#[cfg(feature = "fmt-config")]
pub mod ini;
/// Strict RFC 8259 JSON parser (single-thread and parallel single-document), parallel NDJSON /
/// RFC 7464 / concatenated stream engine, and streaming JSON/NDJSON/RFC 7464 writers.
#[cfg(feature = "fmt-json")]
pub mod json;
/// Streaming `logfmt` (Brandur/Heroku) and Apache/Nginx CLF/Combined access log reader and writer.
#[cfg(feature = "fmt-logfmt")]
pub mod logfmt;
/// Lua 5.4 data-table lossless Concrete Syntax Tree (CST) parser, tape projector, edit driver,
/// and streaming writer.
#[cfg(feature = "fmt-config")]
pub mod lua;
/// CommonMark / GitHub-Flavored Markdown parser (projecting into `MARKUP_TREE` + `TreeFacts`)
/// and streaming Markdown writer.
#[cfg(feature = "fmt-markdown")]
pub mod markdown;
/// MessagePack streaming reader (`TreeTape` + `TreeFacts`) and writer.
#[cfg(feature = "fmt-binary")]
pub mod msgpack;
/// Native parallel Apache ORC v0.12 columnar reader and streaming batch writer.
#[cfg(feature = "fmt-orc")]
pub mod orc;
/// Native parallel Apache Parquet reader with Page Index pruning and dictionary pushdown.
#[cfg(feature = "fmt-parquet")]
pub mod parquet;
/// Java `.properties` lossless Concrete Syntax Tree (CST) parser, tape projector, edit driver,
/// and streaming writer.
#[cfg(feature = "fmt-config")]
pub mod properties;
/// Pure-Rust Protocol Buffers (`.proto` schema, binary wire, `.textproto` + lossless CST).
#[cfg(feature = "fmt-protobuf")]
pub mod protobuf;
/// Streaming `.xlsx`/`.xlsm` and `.ods` spreadsheet reader, formula engine, and surgical writeback.
#[cfg(feature = "fmt-sheet")]
pub mod sheet;
/// Pure-Rust read-only SQLite 3 database reader.
#[cfg(feature = "fmt-sqlite")]
pub mod sqlite;
/// Native `.sty` (`STYF v1.0`) single-file columnar binary container reader and writer.
#[cfg(feature = "fmt-sty")]
pub mod sty;
/// TOML 1.0/1.1 lossless Concrete Syntax Tree (CST) parser, tape projector, edit driver, and streaming writer.
#[cfg(feature = "fmt-config")]
pub mod toml;
/// XML 1.0 + Namespaces lossless Concrete Syntax Tree (CST) parser, tape projector, and edit driver.
#[cfg(feature = "fmt-xml")]
pub mod xml;
/// YAML 1.2 lossless Concrete Syntax Tree (CST) parser, tape projector, and edit driver.
#[cfg(feature = "fmt-yaml")]
pub mod yaml;

#[doc(hidden)]
pub use dispatch::make_tree_writer;
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use dispatch::{make_batch_writer, serialize_batches};
