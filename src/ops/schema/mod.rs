//! Unified multi-format Schema Engine IR and parsers (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).
//!
//! Lowers JSON Schema (Draft-04, Draft-06, Draft-07, Draft 2019-09, Draft 2020-12), SQL DDL (`CREATE TABLE`
//! / `ALTER TABLE`), native `.sty` columnar metadata, W3C XSD 1.0, XML DTD, Protocol Buffers (`.proto`),
//! and Apache Avro (`.avsc`) schemas into a single frozen cache-aligned arena IR ([`SchemaDoc`]) with
//! Tarjan SCC execution-tier classification and cross-dialect regex normalization.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

/// Multi-target type and schema code generator (Rust, TypeScript, Python, SQL DDL, JSON Schema 2020-12).
#[cfg(feature = "schema-tools")]
#[doc(hidden)]
pub mod codegen;
// Schema evolution impact analyzer and phased SQL migration planner.
#[cfg(all(feature = "schema-tools", feature = "cst"))]
mod impact;
// Streaming MDL schema inferrer over JSON bytes, `TreeTape`, and columnar `VectorBatch`.
#[cfg(feature = "schema-tools")]
mod infer;
// Frozen arena-indexed schema IR, Tarjan SCC tier classifier, peephole fusion, and regex normalizer.
mod ir;
// SQL DDL (`CREATE TABLE` / `ALTER TABLE`) and `.sty` columnar schema loaders.
pub(crate) mod parse_ddl;
// JSON Schema Draft-04, Draft-06, Draft-07, Draft 2019-09, and Draft 2020-12 loader.
pub(crate) mod parse_json;
// W3C XML 1.0 Document Type Definition (DTD) loader and internal subset validator.
#[cfg(feature = "fmt-xml")]
pub(crate) mod dtd;
// W3C XML Schema (XSD) 1.0 loader with Counting Glushkov automata and compile-time UPA checking.
#[cfg(feature = "fmt-xml")]
pub(crate) mod parse_xsd;
// Protocol Buffers (`.proto`, proto2/proto3) schema loader.
#[cfg(feature = "fmt-protobuf")]
pub(crate) mod parse_proto;
// Apache Avro (`.avsc`, 1.11.1) schema loader.
#[cfg(feature = "fmt-avro")]
pub(crate) mod parse_avro;
// 0%-FP refutational bounded-DNF schema subsumption engine.
#[cfg(feature = "schema-tools")]
mod subsumption;
// 3-tier schema validator (Tier 1 streaming JSON, Tier 2 `TreeTape`/XSD/`VectorBatch`, Tier 3 dynamic/annotations).
mod validate;
#[cfg(feature = "schema-tools")]
pub use codegen::{CodegenOptions, CodegenTarget, PythonStyle, emit as codegen_emit};
#[cfg(feature = "fmt-xml")]
pub use dtd::validate_xml_internal_dtd_with_options_and_cancel;
#[cfg(feature = "fmt-xml")]
#[doc(hidden)]
pub use dtd::{extract_internal_dtd_subset, parse_dtd};
#[cfg(all(feature = "schema-tools", feature = "cst"))]
pub use impact::{
    CompatMode, CompatVerdict, ImpactFinding, ImpactReport, MigrationPhase, MigrationPlan,
    analyze_impact, analyze_json_schema_impact, plan_migration,
};
#[cfg(all(feature = "schema-tools", feature = "__columnar"))]
pub use infer::infer_batches;
#[cfg(feature = "schema-tools")]
pub use infer::{
    DEFAULT_INFER_SEED, DEFAULT_MAX_ACTIVE_PATHS, DEFAULT_MAX_BYTES, InferOptions, PathStats,
    PathStatsSnapshot, SchemaInferrer, infer_json, infer_json_two_pass, infer_ndjson_two_pass,
    infer_tape,
};
#[cfg(any(
    test,
    feature = "fmt-xml",
    feature = "schema-tools",
    all(feature = "cst", feature = "fmt-json")
))]
pub(crate) use ir::Constraint;
#[cfg(feature = "schema-tools")]
pub(crate) use ir::{BinaryEncoding, SchemaType, format_literal_json};
pub use ir::{Decimal128, SchemaDoc, SchemaPathInfo, SchemaPathStep, StringFormat};
#[doc(hidden)]
pub use ir::{ExecTier, NodeMeta, SchemaLiteral, SchemaNode, SchemaNodeId, SymbolId, SymbolPool};
#[cfg(feature = "fmt-avro")]
#[doc(hidden)]
pub use parse_avro::parse_avro_schema;
pub use parse_ddl::parse_ddl_schema_with_options;
#[doc(hidden)]
pub use parse_ddl::parse_ddl_tables;
#[doc(hidden)]
pub use parse_json::parse_json_schema;
#[cfg(feature = "fmt-protobuf")]
#[doc(hidden)]
pub use parse_proto::parse_proto_schema;
#[cfg(feature = "fmt-xml")]
#[doc(hidden)]
pub use parse_xsd::parse_xsd_schema;
#[cfg(feature = "schema-tools")]
pub use subsumption::{
    Counterexample, SubsumptionOptions, SubsumptionVerdict, UnknownReason, is_subschema,
};
pub use validate::{
    ValidateOptions, ValidateScratch, ValidationDetail, ValidationReport, ValidationStats,
    validate_json_bytes, validate_json_bytes_with_cancel, validate_tape, validate_tape_with_cancel,
};
#[cfg(feature = "__columnar")]
pub use validate::{validate_batch_named, validate_batch_named_with_cancel};
#[cfg(feature = "fmt-xml")]
pub use validate::{validate_xml_bytes, validate_xml_bytes_with_cancel};
/// Source schema language / specification dialect.
#[derive(Copy, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Debug)]
#[non_exhaustive]
#[repr(u8)]
pub enum SchemaDialect {
    /// JSON Schema Draft-04 (`http://json-schema.org/draft-04/schema#`).
    JsonDraft04 = 0,
    /// JSON Schema Draft-06 (`http://json-schema.org/draft-06/schema#`).
    JsonDraft06 = 1,
    /// JSON Schema Draft-07 (`http://json-schema.org/draft-07/schema#`).
    JsonDraft07 = 2,
    /// JSON Schema Draft 2019-09 (`https://json-schema.org/draft/2019-09/schema`).
    JsonDraft201909 = 3,
    /// JSON Schema Draft 2020-12 (`https://json-schema.org/draft/2020-12/schema`).
    #[default]
    JsonDraft202012 = 4,
    /// W3C XML Schema (XSD) 1.0.
    Xsd10 = 5,
    /// SQL DDL (`CREATE TABLE` / `ALTER TABLE`).
    SqlDdl = 6,
    /// Native `.sty` (`STYF v1.0`) columnar schema metadata.
    StyMeta = 7,
    /// W3C XML 1.0 Document Type Definition (DTD).
    XmlDtd = 8,
    /// Protocol Buffers schema (`.proto`, proto2 / proto3).
    Proto = 9,
    /// Apache Avro schema (`.avsc`, 1.11.1).
    Avro = 10,
}

impl SchemaDialect {
    /// Returns `true` for any JSON Schema draft dialect.
    #[inline]
    #[must_use]
    pub const fn is_json(self) -> bool {
        matches!(
            self,
            Self::JsonDraft04
                | Self::JsonDraft06
                | Self::JsonDraft07
                | Self::JsonDraft201909
                | Self::JsonDraft202012
        )
    }
    /// Returns `true` for any XML schema dialect (`Xsd10` or `XmlDtd`).
    #[inline]
    #[must_use]
    pub const fn is_xml(self) -> bool {
        matches!(self, Self::Xsd10 | Self::XmlDtd)
    }
    /// Canonical lowercase dialect identifier.
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::JsonDraft04 => "json-draft-04",
            Self::JsonDraft06 => "json-draft-06",
            Self::JsonDraft07 => "json-draft-07",
            Self::JsonDraft201909 => "json-draft-2019-09",
            Self::JsonDraft202012 => "json-draft-2020-12",
            Self::Xsd10 => "xsd-1.0",
            Self::SqlDdl => "sql-ddl",
            Self::StyMeta => "sty",
            Self::XmlDtd => "xml-dtd",
            Self::Proto => "proto",
            Self::Avro => "avro",
        }
    }
    /// Parses a case-insensitive schema dialect name or common alias
    /// (`json`/`json-schema`, `ddl`/`sql`/`sql-ddl`, `xsd`, `dtd`/`xml-dtd`,
    /// `proto`/`protobuf`, `avro`/`avsc`, and canonical `as_str()` JSON draft names).
    #[must_use]
    pub fn from_name(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "json-draft-04" => Some(Self::JsonDraft04),
            "json-draft-06" => Some(Self::JsonDraft06),
            "json-draft-07" => Some(Self::JsonDraft07),
            "json-draft-2019-09" => Some(Self::JsonDraft201909),
            "json-draft-2020-12"
            | "json-schema"
            | "json"
            | "jsonschema"
            | "json-schema-2020-12" => Some(Self::JsonDraft202012),
            "sql-ddl" | "sql" | "ddl" => Some(Self::SqlDdl),
            "xsd" | "xsd-1.0" => Some(Self::Xsd10),
            "dtd" | "xml-dtd" => Some(Self::XmlDtd),
            "proto" | "protobuf" => Some(Self::Proto),
            "avro" | "avsc" => Some(Self::Avro),
            _ => None,
        }
    }
    /// Identifies a JSON Schema draft from a `$schema` meta-schema URI.
    #[must_use]
    pub fn from_json_schema_uri(uri: &str) -> Option<Self> {
        let u = uri.trim().trim_end_matches('#');
        let rest = u
            .strip_prefix("https://")
            .or_else(|| u.strip_prefix("http://"))?
            .strip_prefix("json-schema.org/")?;
        [
            ("draft-04/schema", Self::JsonDraft04),
            ("draft-06/schema", Self::JsonDraft06),
            ("draft-07/schema", Self::JsonDraft07),
            ("draft/2019-09/schema", Self::JsonDraft201909),
            ("draft/2020-12/schema", Self::JsonDraft202012),
        ]
        .into_iter()
        .find_map(|(p, d)| rest.starts_with(p).then_some(d))
    }
}

impl fmt::Display for SchemaDialect {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}
/// Error returned while parsing, resolving, or compiling a schema document.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum SchemaError {
    /// Lexical or syntactic error in the source schema text.
    Syntax {
        /// Dialect being parsed.
        dialect: SchemaDialect,
        /// Approximate byte offset in the source input.
        offset: usize,
        /// Human-readable error detail.
        message: String,
    },
    /// Structurally invalid schema keyword, facet, or type derivation.
    InvalidSchema {
        /// Schema path or declaration name where the error occurred.
        path: String,
        /// Human-readable error detail.
        message: String,
    },
    /// External or internal reference URI/QName could not be resolved.
    UnresolvedRef {
        /// Unresolved URI, pointer, anchor, or QName.
        uri: String,
    },
    /// Circular schema include/import/redefine cycle detected.
    CyclicInclude {
        /// URI or schema location forming the cycle.
        uri: String,
    },
    /// Pattern failed dialect regex normalization or compilation.
    InvalidRegex {
        /// Raw pattern text from the schema.
        pattern: String,
        /// Human-readable normalization or syntax error.
        message: String,
    },
    /// Schema uses a dialect feature explicitly unsupported by this engine (e.g. XSD 1.1 constructs).
    UnsupportedDialectFeature {
        /// Dialect being parsed.
        dialect: SchemaDialect,
        /// Short feature identifier (e.g. `"xs:assert"`, `"xs:alternative"`).
        feature: &'static str,
        /// Additional context.
        detail: String,
    },
    /// W3C XSD 1.0 Unique Particle Attribution (UPA) ambiguity violation in a content model.
    UpaViolation {
        /// Enclosing complex type or element name.
        element: String,
        /// Conflicting particle detail.
        detail: String,
    },
    /// Compile-time structural, recursion, counter, or state ceiling exceeded.
    LimitExceeded {
        /// Name of the exceeded ceiling.
        limit: &'static str,
    },
    /// Memory allocation failure while constructing the schema arena.
    OutOfMemory,
}

impl SchemaError {
    pub(crate) fn invalid(path: impl Into<String>, msg: impl Into<String>) -> Self {
        Self::InvalidSchema {
            path: path.into(),
            message: msg.into(),
        }
    }
}

impl fmt::Display for SchemaError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Syntax {
                dialect,
                offset,
                message,
            } => write!(f, "{dialect} syntax error at byte {offset}: {message}"),
            Self::InvalidSchema { path, message } => {
                write!(f, "invalid schema at `{path}`: {message}")
            }
            Self::UnresolvedRef { uri } => write!(f, "unresolved schema reference `{uri}`"),
            Self::CyclicInclude { uri } => write!(f, "cyclic schema include/import `{uri}`"),
            Self::InvalidRegex { pattern, message } => {
                write!(f, "invalid schema regex `{pattern}`: {message}")
            }
            Self::UnsupportedDialectFeature {
                dialect,
                feature,
                detail,
            } => {
                write!(f, "unsupported {dialect} feature `{feature}`: {detail}")
            }
            Self::UpaViolation { element, detail } => {
                write!(f, "XSD UPA violation in `{element}`: {detail}")
            }
            Self::LimitExceeded { limit } => write!(f, "schema limit exceeded: {limit}"),
            Self::OutOfMemory => f.write_str("schema engine out of memory"),
        }
    }
}

impl core::error::Error for SchemaError {}
/// Offline-by-default resolver for external schema URIs (`$ref`, `xs:include`, `xs:import`, `xs:redefine`).
pub trait SchemaResolver {
    /// Resolves `uri` to raw schema document bytes, or returns `None` if unavailable.
    fn resolve(&self, uri: &str) -> Option<Cow<'_, [u8]>>;
}
/// Resolver that rejects all external URI lookups (strict offline single-document mode).
#[derive(Debug, Clone, Copy, Default)]
pub struct EmptyResolver;

impl SchemaResolver for EmptyResolver {
    #[inline]
    fn resolve(&self, _uri: &str) -> Option<Cow<'_, [u8]>> {
        None
    }
}
/// Deterministic in-memory URI-to-bytes [`SchemaResolver`] backed by a [`BTreeMap`].
#[derive(Debug, Clone, Default)]
pub struct MapResolver {
    entries: BTreeMap<String, Vec<u8>>,
}

impl MapResolver {
    /// Creates an empty in-memory schema resolver.
    #[inline]
    #[must_use]
    pub const fn new() -> Self {
        Self {
            entries: BTreeMap::new(),
        }
    }
    /// Registers `bytes` under canonical `uri`.
    pub fn insert(&mut self, uri: impl Into<String>, bytes: impl Into<Vec<u8>>) {
        self.entries.insert(uri.into(), bytes.into());
    }
    /// Returns the number of registered schema documents.
    #[inline]
    #[must_use]
    pub fn len(&self) -> usize {
        self.entries.len()
    }
    /// Returns `true` if no schema documents are registered.
    #[inline]
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

impl SchemaResolver for MapResolver {
    fn resolve(&self, uri: &str) -> Option<Cow<'_, [u8]>> {
        self.entries.get(uri).map(|v| Cow::Borrowed(v.as_slice()))
    }
}
/// Configuration options shared across schema frontend loaders.
#[derive(Debug, Clone)]
#[non_exhaustive]
pub struct SchemaLoadOptions {
    /// Optional explicit dialect override (when `None`, JSON Schema auto-detects from `$schema`).
    pub dialect: Option<SchemaDialect>,
    /// Optional retrieval base URI used to resolve relative `$id`, `$ref`, or `schemaLocation` URIs.
    pub base_uri: Option<String>,
    /// Override whether JSON Schema `format` keywords act as assertions (`None` uses dialect default).
    pub assert_format: Option<bool>,
    /// Maximum nesting / include recursion depth (default `128`).
    pub max_depth: usize,
    /// Maximum arena node count permitted during loading (default `131_072`).
    pub max_nodes: usize,
    /// Optional target root type/message name (e.g. `.proto` message name; defaults to first declared message).
    pub root_name: Option<String>,
}

impl Default for SchemaLoadOptions {
    #[inline]
    fn default() -> Self {
        Self {
            dialect: None,
            base_uri: None,
            assert_format: None,
            max_depth: 128,
            max_nodes: 131_072,
            root_name: None,
        }
    }
}
/// Parses and compiles a JSON Schema document (Draft-04, Draft-06, Draft-07, Draft 2019-09, or Draft 2020-12).
pub fn load_json_schema(
    src: &[u8],
    opts: &SchemaLoadOptions,
    resolver: &dyn SchemaResolver,
) -> Result<SchemaDoc, SchemaError> {
    parse_json::parse_json_schema(src, opts, resolver)
}
/// Parses and compiles a SQL DDL schema (`CREATE TABLE` with folded `ALTER TABLE` statements).
pub fn load_ddl_schema(sql: &str) -> Result<SchemaDoc, SchemaError> {
    parse_ddl::parse_ddl_schema_with_options(sql, &SchemaLoadOptions::default())
}
/// Parses and compiles a W3C XSD 1.0 schema document.
#[cfg(feature = "fmt-xml")]
pub fn load_xsd_schema(
    src: &[u8],
    opts: &SchemaLoadOptions,
    resolver: &dyn SchemaResolver,
) -> Result<SchemaDoc, SchemaError> {
    parse_xsd::parse_xsd_schema(src, opts, resolver)
}
/// Parses and compiles a W3C XML 1.0 DTD document (standalone or `<!DOCTYPE ... [...]>`).
#[cfg(feature = "fmt-xml")]
pub fn load_dtd_schema(src: &[u8], opts: &SchemaLoadOptions) -> Result<SchemaDoc, SchemaError> {
    dtd::parse_dtd(src, opts)
}
/// Parses and compiles a Protocol Buffers (`.proto`, proto2 or proto3) schema document.
#[cfg(feature = "fmt-protobuf")]
pub fn load_proto_schema(
    src: &[u8],
    opts: &SchemaLoadOptions,
    resolver: &dyn SchemaResolver,
) -> Result<SchemaDoc, SchemaError> {
    parse_proto::parse_proto_schema(src, opts, resolver)
}
/// Parses and compiles an Apache Avro (`.avsc`, 1.11.1) schema document.
#[cfg(feature = "fmt-avro")]
pub fn load_avro_schema(src: &[u8], opts: &SchemaLoadOptions) -> Result<SchemaDoc, SchemaError> {
    parse_avro::parse_avro_schema(src, opts)
}
/// Parses and compiles a schema document using an explicit [`SchemaDialect`].
pub fn load_schema(
    src: &[u8],
    dialect: SchemaDialect,
    opts: &SchemaLoadOptions,
    resolver: &dyn SchemaResolver,
) -> Result<SchemaDoc, SchemaError> {
    match dialect {
        d if d.is_json() => {
            let mut merged = opts.clone();
            merged.dialect.get_or_insert(d);
            parse_json::parse_json_schema(src, &merged, resolver)
        }
        SchemaDialect::SqlDdl => {
            let text = core::str::from_utf8(src).map_err(|_| SchemaError::Syntax {
                dialect: SchemaDialect::SqlDdl,
                offset: 0,
                message: String::from("SQL DDL input is not valid UTF-8"),
            })?;
            parse_ddl::parse_ddl_schema_with_options(text, opts)
        }
        #[cfg(feature = "fmt-xml")]
        SchemaDialect::Xsd10 => parse_xsd::parse_xsd_schema(src, opts, resolver),
        #[cfg(not(feature = "fmt-xml"))]
        SchemaDialect::Xsd10 => Err(SchemaError::UnsupportedDialectFeature {
            dialect: SchemaDialect::Xsd10,
            feature: "fmt-xml",
            detail: String::from("enable crate feature `fmt-xml` to load XSD 1.0 schemas"),
        }),
        #[cfg(feature = "fmt-xml")]
        SchemaDialect::XmlDtd => dtd::parse_dtd(src, opts),
        #[cfg(not(feature = "fmt-xml"))]
        SchemaDialect::XmlDtd => Err(SchemaError::UnsupportedDialectFeature {
            dialect: SchemaDialect::XmlDtd,
            feature: "fmt-xml",
            detail: String::from("enable crate feature `fmt-xml` to load XML DTD schemas"),
        }),
        #[cfg(feature = "fmt-protobuf")]
        SchemaDialect::Proto => parse_proto::parse_proto_schema(src, opts, resolver),
        #[cfg(not(feature = "fmt-protobuf"))]
        SchemaDialect::Proto => Err(SchemaError::UnsupportedDialectFeature {
            dialect: SchemaDialect::Proto,
            feature: "fmt-protobuf",
            detail: String::from("enable crate feature `fmt-protobuf` to load .proto schemas"),
        }),
        #[cfg(feature = "fmt-avro")]
        SchemaDialect::Avro => parse_avro::parse_avro_schema(src, opts),
        #[cfg(not(feature = "fmt-avro"))]
        SchemaDialect::Avro => Err(SchemaError::UnsupportedDialectFeature {
            dialect: SchemaDialect::Avro,
            feature: "fmt-avro",
            detail: String::from("enable crate feature `fmt-avro` to load Avro .avsc schemas"),
        }),
        _ => Err(SchemaError::UnsupportedDialectFeature {
            dialect,
            feature: "unsupported-dialect",
            detail: alloc::format!("schema dialect `{dialect}` is not directly loadable"),
        }),
    }
}

/// Sniffs the [`SchemaDialect`] of raw schema bytes, optionally using a file path or filename
/// extension hint (`path_hint`).
///
/// Strips UTF-8 BOM, ASCII whitespace, and leading XML (`<!-- ... -->`, `<? ... ?>`),
/// C-style (`/* ... */`, including nested), SQL (`-- ...`), and line (`// ...`) comments before
/// inspecting content signatures for XML DTD, XSD 1.0, Protobuf, Avro JSON, SQL DDL, or JSON Schema.
#[must_use]
pub fn sniff_schema_dialect(bytes: &[u8], path_hint: Option<&str>) -> SchemaDialect {
    if let Some(ext) = path_hint
        .and_then(|p| p.rsplit(['/', '\\']).next())
        .and_then(|name| name.rsplit_once('.').map(|(_, ext)| ext))
    {
        match ext.to_ascii_lowercase().as_str() {
            "dtd" => return SchemaDialect::XmlDtd,
            "xsd" => return SchemaDialect::Xsd10,
            "sql" | "ddl" => return SchemaDialect::SqlDdl,
            "proto" => return SchemaDialect::Proto,
            "avsc" => return SchemaDialect::Avro,
            "json" | "schema" => return SchemaDialect::JsonDraft202012,
            _ => {}
        }
    }
    let mut s = bytes.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(bytes);
    let mut saw_sql_comment = false;
    let mut saw_block_comment = false;
    loop {
        s = s.trim_ascii_start();
        if let Some(rest) = s.strip_prefix(b"<!--") {
            let Some(pos) = rest.windows(3).position(|w| w == b"-->") else {
                break;
            };
            s = &rest[pos + 3..];
        } else if let Some(rest) = s.strip_prefix(b"<?") {
            let Some(pos) = rest.windows(2).position(|w| w == b"?>") else {
                break;
            };
            s = &rest[pos + 2..];
        } else if let Some(mut rest) = s.strip_prefix(b"/*") {
            let mut depth = 1usize;
            while depth > 0 && rest.len() >= 2 {
                if rest.starts_with(b"/*") {
                    depth += 1;
                    rest = &rest[2..];
                } else if rest.starts_with(b"*/") {
                    depth -= 1;
                    rest = &rest[2..];
                } else {
                    rest = &rest[1..];
                }
            }
            if depth > 0 {
                break;
            }
            saw_block_comment = true;
            s = rest;
        } else if let Some(rest) = s.strip_prefix(b"--") {
            saw_sql_comment = true;
            s = rest
                .iter()
                .position(|&b| matches!(b, b'\n' | b'\r'))
                .map_or(b"", |i| &rest[i + 1..]);
        } else if let Some(rest) = s.strip_prefix(b"//") {
            s = rest
                .iter()
                .position(|&b| matches!(b, b'\n' | b'\r'))
                .map_or(b"", |i| &rest[i + 1..]);
        } else {
            break;
        }
    }
    if s.starts_with(b"<!") {
        let up: Vec<u8> = s.iter().take(10).map(u8::to_ascii_uppercase).collect();
        if [
            b"<!DOCTYPE".as_slice(),
            b"<!ELEMENT",
            b"<!ATTLIST",
            b"<!ENTITY",
            b"<!NOTATION",
        ]
        .into_iter()
        .any(|kw| up.starts_with(kw))
        {
            return SchemaDialect::XmlDtd;
        }
    }
    if s.starts_with(b"<") {
        return SchemaDialect::Xsd10;
    }
    if [
        b"syntax".as_slice(),
        b"edition",
        b"package",
        b"message",
        b"enum",
        b"service",
        b"import",
    ]
    .into_iter()
    .any(|kw| {
        s.len() > kw.len()
            && &s[..kw.len()] == kw
            && (s[kw.len()].is_ascii_whitespace() || s[kw.len()] == b'=')
    }) {
        return SchemaDialect::Proto;
    }
    if s.starts_with(b"{")
        && let Ok(text) = core::str::from_utf8(s)
        && !text.contains("\"$schema\"")
        && text.contains("\"type\"")
        && ((text.contains("\"fields\"")
            && (text.contains("\"record\"") || text.contains("\"error\"")))
            || (text.contains("\"enum\"") && text.contains("\"symbols\""))
            || (text.contains("\"fixed\"") && text.contains("\"size\"")))
    {
        return SchemaDialect::Avro;
    }
    if [b"CREATE".as_slice(), b"ALTER", b"DROP", b"WITH"]
        .into_iter()
        .any(|kw| {
            s.len() > kw.len()
                && s[..kw.len()].eq_ignore_ascii_case(kw)
                && s[kw.len()].is_ascii_whitespace()
        })
        || s.starts_with(b"/*")
        || (s.is_empty() && (saw_sql_comment || saw_block_comment))
    {
        return SchemaDialect::SqlDdl;
    }
    SchemaDialect::JsonDraft202012
}

#[cfg(test)]
#[allow(dead_code)]
pub(super) mod test_util {
    use super::*;
    use crate::host::CancelToken;
    use crate::model::TreeTape;
    use core::sync::atomic::{AtomicUsize, Ordering};

    pub(crate) struct AlwaysCancel;
    impl CancelToken for AlwaysCancel {
        fn is_cancelled(&self) -> bool {
            true
        }
    }

    pub(crate) struct CancelAfter {
        pub(crate) left: AtomicUsize,
        pub(crate) calls: AtomicUsize,
    }
    impl CancelAfter {
        pub(crate) const fn new(left: usize) -> Self {
            Self {
                left: AtomicUsize::new(left),
                calls: AtomicUsize::new(0),
            }
        }
        pub(crate) fn calls(&self) -> usize {
            self.calls.load(Ordering::Relaxed)
        }
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            self.calls.fetch_add(1, Ordering::Relaxed);
            #[allow(deprecated)]
            self.left
                .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                .is_err()
        }
    }

    pub(crate) fn json_doc(src: &[u8]) -> SchemaDoc {
        load_json_schema(src, &SchemaLoadOptions::default(), &EmptyResolver).unwrap()
    }
    pub(crate) fn json_doc_opts(src: &[u8], opts: &SchemaLoadOptions) -> SchemaDoc {
        load_json_schema(src, opts, &EmptyResolver).unwrap()
    }
    pub(crate) fn json_doc_res(src: &[u8], res: &dyn SchemaResolver) -> SchemaDoc {
        load_json_schema(src, &SchemaLoadOptions::default(), res).unwrap()
    }
    pub(crate) fn ddl_doc(sql: &str) -> SchemaDoc {
        load_ddl_schema(sql).unwrap()
    }
    #[cfg(feature = "fmt-xml")]
    pub(crate) fn xsd_doc(src: &[u8]) -> SchemaDoc {
        load_xsd_schema(src, &SchemaLoadOptions::default(), &EmptyResolver).unwrap()
    }
    #[cfg(feature = "fmt-xml")]
    pub(crate) fn xsd_doc_res(src: &[u8], res: &dyn SchemaResolver) -> SchemaDoc {
        load_xsd_schema(src, &SchemaLoadOptions::default(), res).unwrap()
    }
    #[cfg(feature = "fmt-xml")]
    pub(crate) fn dtd_doc(src: &[u8]) -> SchemaDoc {
        load_dtd_schema(src, &SchemaLoadOptions::default()).unwrap()
    }
    #[cfg(feature = "fmt-protobuf")]
    pub(crate) fn proto_doc(src: &str) -> SchemaDoc {
        load_proto_schema(
            src.as_bytes(),
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .unwrap()
    }
    #[cfg(feature = "fmt-avro")]
    pub(crate) fn avro_doc(src: &[u8]) -> SchemaDoc {
        load_avro_schema(src, &SchemaLoadOptions::default()).unwrap()
    }

    pub(crate) fn check_json(doc: &SchemaDoc, src: &[u8]) -> ValidationReport {
        validate_json_bytes(
            doc,
            src,
            &ValidateOptions::default(),
            &mut ValidateScratch::new(),
        )
    }
    pub(crate) fn check_json_opts(
        doc: &SchemaDoc,
        src: &[u8],
        opts: &ValidateOptions,
    ) -> ValidationReport {
        validate_json_bytes(doc, src, opts, &mut ValidateScratch::new())
    }
    pub(crate) fn check_json_cancel(
        doc: &SchemaDoc,
        src: &[u8],
        opts: &ValidateOptions,
        cancel: &dyn CancelToken,
    ) -> ValidationReport {
        validate_json_bytes_with_cancel(doc, src, opts, &mut ValidateScratch::new(), Some(cancel))
    }
    #[cfg(feature = "fmt-xml")]
    pub(crate) fn check_xml(doc: &SchemaDoc, src: &[u8]) -> ValidationReport {
        validate_xml_bytes(
            doc,
            src,
            &ValidateOptions::default(),
            &mut ValidateScratch::new(),
        )
    }
    #[cfg(feature = "fmt-xml")]
    pub(crate) fn check_xml_opts(
        doc: &SchemaDoc,
        src: &[u8],
        opts: &ValidateOptions,
    ) -> ValidationReport {
        validate_xml_bytes(doc, src, opts, &mut ValidateScratch::new())
    }
    #[cfg(feature = "fmt-xml")]
    pub(crate) fn check_xml_cancel(
        doc: &SchemaDoc,
        src: &[u8],
        opts: &ValidateOptions,
        cancel: &dyn CancelToken,
    ) -> ValidationReport {
        validate_xml_bytes_with_cancel(doc, src, opts, &mut ValidateScratch::new(), Some(cancel))
    }
    pub(crate) fn check_tape(doc: &SchemaDoc, tape: &TreeTape<'_>) -> ValidationReport {
        validate_tape(
            doc,
            tape,
            &ValidateOptions::default(),
            &mut ValidateScratch::new(),
        )
    }
    #[cfg(feature = "__columnar")]
    pub(crate) fn check_batch(
        doc: &SchemaDoc,
        batch: &crate::model::columnar::VectorBatch<'_>,
        names: &[&str],
        opts: &ValidateOptions,
    ) -> ValidationReport {
        validate_batch_named(doc, batch, names, opts, &mut ValidateScratch::new())
    }
    #[cfg(feature = "__columnar")]
    pub(crate) fn check_batch_def(
        doc: &SchemaDoc,
        batch: &crate::model::columnar::VectorBatch<'_>,
        names: &[&str],
    ) -> ValidationReport {
        check_batch(doc, batch, names, &ValidateOptions::default())
    }

    pub(crate) fn rules(rep: &ValidationReport) -> Vec<&'static str> {
        rep.details.iter().map(|d| d.rule_id).collect()
    }
    pub(crate) fn path_rules(rep: &ValidationReport) -> Vec<(&str, &'static str)> {
        rep.details
            .iter()
            .map(|d| (d.instance_path.as_str(), d.rule_id))
            .collect()
    }
    pub(crate) fn opts_steps(max_steps: usize) -> ValidateOptions {
        ValidateOptions {
            max_steps,
            ..ValidateOptions::default()
        }
    }
    pub(crate) fn opts_depth(max_depth: usize) -> ValidateOptions {
        ValidateOptions {
            max_depth,
            ..ValidateOptions::default()
        }
    }
    pub(crate) fn opts_nodes(max_nodes: usize) -> ValidateOptions {
        ValidateOptions::default().with_max_nodes(Some(max_nodes))
    }

    #[cfg(feature = "__columnar")]
    pub(crate) fn col_i64(vals: Vec<i64>) -> crate::model::columnar::ColumnVector<'static> {
        crate::model::columnar::ColumnVector::new(
            crate::model::columnar::LogicalType::Int64,
            crate::model::columnar::ColumnData::FlatI64(vals),
        )
    }
    #[cfg(feature = "__columnar")]
    pub(crate) fn col_f64(vals: Vec<f64>) -> crate::model::columnar::ColumnVector<'static> {
        crate::model::columnar::ColumnVector::new(
            crate::model::columnar::LogicalType::Float64,
            crate::model::columnar::ColumnData::FlatF64(vals),
        )
    }
    #[cfg(feature = "__columnar")]
    pub(crate) fn col_sv(vals: &[&str]) -> crate::model::columnar::ColumnVector<'static> {
        use crate::model::columnar::{
            BufferBacking, BufferBackingList, ColumnData, ColumnVector, LogicalType, StringView,
        };
        let mut heap = Vec::new();
        let mut views = Vec::with_capacity(vals.len());
        for s in vals {
            let b = s.as_bytes();
            if let Some(sv) = StringView::try_new_inline(b) {
                views.push(sv);
            } else {
                let off = heap.len() as u32;
                heap.extend_from_slice(b);
                views.push(StringView::new_outline(b, 0, off));
            }
        }
        let buffers = if heap.is_empty() {
            BufferBackingList::Empty
        } else {
            BufferBackingList::One(BufferBacking::from_vec(heap))
        };
        ColumnVector::new(LogicalType::Utf8, ColumnData::StringView { views, buffers })
    }
    #[cfg(feature = "__columnar")]
    pub(crate) fn col_const(
        ty: crate::model::columnar::LogicalType,
        value: crate::model::columnar::ScalarValue,
        len: usize,
    ) -> crate::model::columnar::ColumnVector<'static> {
        crate::model::columnar::ColumnVector::new(
            ty,
            crate::model::columnar::ColumnData::Constant { value, len },
        )
    }
    #[cfg(feature = "__columnar")]
    pub(crate) fn batch_one<'a>(
        col: crate::model::columnar::ColumnVector<'a>,
        len: usize,
    ) -> crate::model::columnar::VectorBatch<'a> {
        crate::model::columnar::VectorBatch::dense(alloc::vec![col], len, 0)
    }
}
