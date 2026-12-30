//! Zero-scan O(1) container metadata, schema, compression, encoding, and sniffer inspection
//! (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`, Layer 9).
//!
//! Provides a single shared implementation backing CLI `stury inspect`, MCP `op_inspect`, and C/FFI
//! `stury_inspect`, with zero ambient OS I/O (all inputs arrive as slices or [`crate::host::ReadAt`]).

#![forbid(unsafe_code)]

#[cfg(feature = "__columnar")]
use alloc::boxed::Box;
#[cfg(feature = "__columnar")]
use alloc::format;
#[cfg(feature = "__columnar")]
use alloc::string::String;
#[cfg(feature = "__columnar")]
use alloc::sync::Arc;
#[cfg(feature = "__columnar")]
use alloc::vec;
#[cfg(feature = "__columnar")]
use alloc::vec::Vec;
use core::fmt;

#[cfg(feature = "__columnar")]
use crate::formats::detect::sniff_bytes;
use crate::formats::detect::{CompressionKind, SniffConfidence, SniffResult, TextEncoding};
use crate::formats::dispatch::ReadOptions;
#[cfg(any(
    all(feature = "__columnar", feature = "fmt-arrow"),
    all(feature = "__columnar", feature = "fmt-avro")
))]
use crate::host::ReadAtByteRead;
#[cfg(feature = "__columnar")]
use crate::host::{CancelToken, OwnedReadAt, ReadAt};
use crate::model::SourceError;
#[cfg(feature = "__columnar")]
use crate::model::SourceErrorKind;
#[cfg(feature = "__columnar")]
use crate::model::columnar::{LogicalType, ScalarValue};
#[cfg(feature = "__columnar")]
use crate::model::format::FormatId;

/// Options controlling `inspect_read_at` and `inspect_bytes`.
#[derive(Debug, Clone, Default)]
pub struct InspectOptions {
    /// Format-specific reader options (CSV delimiter/quote/header, logfmt mode, depth/node caps).
    pub read: ReadOptions,
    /// Optional pre-computed outer compression detected by the caller.
    pub compression: Option<CompressionKind>,
    /// Optional pre-computed sniffer diagnostic attached by the caller.
    pub sniff: Option<SniffResult>,
    /// Optional display label emitted as `"file"` when `InspectScalarStyle::Full` is used.
    #[cfg(feature = "__columnar")]
    pub file_label: Option<String>,
    /// Optional byte cap when materializing non-random-access formats (`Xlsx`, `Ods`, `Logfmt`,
    /// `Markdown`) from a [`crate::host::ReadAt`] handle.
    pub max_bytes: Option<usize>,
    /// When `true`, omit the top-level `"bytes"` field (e.g. for unseekable stdin streams).
    pub omit_bytes: bool,
}

/// Errors produced while inspecting a document or columnar container.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum InspectError {
    /// Underlying format parsing, container header decoding, or I/O failed.
    Source(SourceError),
    /// Cooperative cancellation was triggered via [`crate::host::CancelToken`].
    Cancelled,
    /// Input exceeded [`InspectOptions::max_bytes`].
    SizeLimitExceeded {
        /// Actual input byte length.
        actual: u64,
        /// Configured ceiling in bytes.
        limit: usize,
    },
}

impl fmt::Display for InspectError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Source(e) => fmt::Display::fmt(e, f),
            Self::Cancelled => f.write_str("inspect cancelled"),
            Self::SizeLimitExceeded { actual, limit } => {
                write!(
                    f,
                    "input size {actual} bytes exceeds inspect limit of {limit} bytes"
                )
            }
        }
    }
}

impl core::error::Error for InspectError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Source(e) => Some(e),
            Self::Cancelled | Self::SizeLimitExceeded { .. } => None,
        }
    }
}

impl From<SourceError> for InspectError {
    #[inline]
    fn from(e: SourceError) -> Self {
        Self::Source(e)
    }
}

/// Canonical lowercase name for a [`TextEncoding`].
#[must_use]
pub const fn encoding_name(enc: TextEncoding) -> &'static str {
    match enc {
        TextEncoding::Utf8 => "utf-8",
        TextEncoding::Utf8Bom => "utf-8-bom",
        TextEncoding::Utf16Le => "utf-16le",
        TextEncoding::Utf16Be => "utf-16be",
        TextEncoding::Utf32Le => "utf-32le",
        TextEncoding::Utf32Be => "utf-32be",
        TextEncoding::Binary => "binary",
    }
}

/// Canonical lowercase name for a [`SniffConfidence`].
#[must_use]
pub const fn confidence_name(conf: SniffConfidence) -> &'static str {
    match conf {
        SniffConfidence::Unknown => "unknown",
        SniffConfidence::Low => "low",
        SniffConfidence::Medium => "medium",
        SniffConfidence::High => "high",
        SniffConfidence::Definite => "definite",
    }
}

/// Canonical lowercase name for a [`CompressionKind`].
#[must_use]
pub const fn compression_name(comp: CompressionKind) -> &'static str {
    match comp {
        CompressionKind::None => "none",
        CompressionKind::Gzip => "gzip",
        CompressionKind::Zstd => "zstd",
        CompressionKind::Lz4 => "lz4",
        CompressionKind::Bzip2 => "bzip2",
        CompressionKind::Xz => "xz",
        CompressionKind::Brotli => "brotli",
    }
}

/// Output schema style for [`inspect_read_at`] and [`inspect_bytes`].
#[cfg(feature = "__columnar")]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum InspectScalarStyle {
    /// Full CLI `stury inspect` schema (includes `file`, `column_stats`, `row_group_details`,
    /// `delimiter`, `quote`, `avro_type`, `indexes`, etc.).
    #[default]
    Full,
    /// Compact C/FFI `stury_inspect` schema (includes `caps` bitmask and omits verbose stats).
    Compact,
}

/// Formats a [`LogicalType`] into a human-readable inspect label with bounded recursion depth.
#[cfg(feature = "__columnar")]
#[must_use]
pub fn format_logical_type_inspect(ty: &LogicalType) -> String {
    fn inner(t: &LogicalType, depth: usize) -> String {
        if depth >= 32 {
            return String::from("...");
        }
        match t {
            LogicalType::Null => String::from("null"),
            LogicalType::Bool => String::from("bool"),
            LogicalType::Int32 => String::from("int32"),
            LogicalType::Int64 => String::from("int64"),
            LogicalType::UInt64 => String::from("uint64"),
            LogicalType::Float64 => String::from("float64"),
            LogicalType::Decimal { precision, scale } => format!("decimal({precision},{scale})"),
            LogicalType::Utf8 => String::from("utf8"),
            LogicalType::Binary => String::from("binary"),
            LogicalType::Date32 => String::from("date32"),
            LogicalType::Timestamp64 { .. } => String::from("timestamp64"),
            LogicalType::Dict { value_type, .. } => {
                format!("dict({})", inner(value_type, depth + 1))
            }
            LogicalType::List(el) => format!("list({})", inner(el, depth + 1)),
            LogicalType::Struct(fs) => format!("struct({} fields)", fs.len()),
            LogicalType::Variant => String::from("variant"),
        }
    }
    inner(ty, 0)
}

/// Builds a column metadata [`ScalarValue::Struct`] (`{name, type[, nullable]}`).
#[cfg(feature = "__columnar")]
#[must_use]
pub fn col_meta_scalar(
    name: impl Into<String>,
    ty: &LogicalType,
    nullable: Option<bool>,
    full: bool,
) -> ScalarValue {
    let ty_str = if full {
        format_logical_type_inspect(ty)
    } else {
        format!("{ty:?}")
    };
    let mut fs = vec![ss("name", name), ss("type", ty_str)];
    if full && let Some(n) = nullable {
        fs.push(sb("nullable", n));
    }
    ScalarValue::Struct(fs)
}

/// Classifies the root shape of a decoded [`ScalarValue`] (`root_kind`, `len`, `keys`), backing
/// MCP/RPC `inspect`.
#[cfg(feature = "__columnar")]
#[must_use]
pub fn inspect_scalar_shape(val: &ScalarValue, fmt: FormatId, byte_len: u64) -> ScalarValue {
    let (kind, len) = match val {
        ScalarValue::Struct(fs) => ("object", Some(fs.len() as u64)),
        ScalarValue::List(xs) => ("array", Some(xs.len() as u64)),
        ScalarValue::Utf8(_) => ("string", None),
        ScalarValue::Int32(_)
        | ScalarValue::Int64(_)
        | ScalarValue::UInt64(_)
        | ScalarValue::Int128(_)
        | ScalarValue::Float64(_)
        | ScalarValue::Decimal128 { .. } => ("number", None),
        ScalarValue::Bool(_) => ("boolean", None),
        ScalarValue::Null => ("null", None),
        _ => ("other", None),
    };
    let mut fs = vec![
        ss("format", fmt.name()),
        su("bytes", byte_len),
        ss("root_kind", kind),
    ];
    if let Some(n) = len {
        fs.push(su("len", n));
    }
    if let ScalarValue::Struct(kvs) = val {
        fs.push(sf(
            "keys",
            ScalarValue::List(
                kvs.iter()
                    .map(|(k, _)| ScalarValue::Utf8(String::from(k.as_ref())))
                    .collect(),
            ),
        ));
    }
    ScalarValue::Struct(fs)
}

#[cfg(feature = "__columnar")]
#[inline]
fn sf(k: &str, v: ScalarValue) -> (Box<str>, ScalarValue) {
    (Box::from(k), v)
}
#[cfg(feature = "__columnar")]
#[inline]
fn ss(k: &str, v: impl Into<String>) -> (Box<str>, ScalarValue) {
    sf(k, ScalarValue::Utf8(v.into()))
}
#[cfg(feature = "__columnar")]
#[inline]
fn su(k: &str, v: u64) -> (Box<str>, ScalarValue) {
    sf(k, ScalarValue::UInt64(v))
}
#[cfg(feature = "__columnar")]
#[inline]
fn sb(k: &str, v: bool) -> (Box<str>, ScalarValue) {
    sf(k, ScalarValue::Bool(v))
}

#[cfg(all(feature = "__columnar", feature = "fmt-parquet"))]
const fn pq_codec_name(c: crate::formats::parquet::CompressionCodec) -> &'static str {
    use crate::formats::parquet::CompressionCodec as CC;
    match c {
        CC::Uncompressed => "uncompressed",
        CC::Snappy => "snappy",
        CC::Gzip => "gzip",
        CC::Lzo => "lzo",
        CC::Brotli => "brotli",
        CC::Lz4 => "lz4",
        CC::Zstd => "zstd",
        CC::Lz4Raw => "lz4_raw",
    }
}

#[cfg(all(
    feature = "__columnar",
    any(
        feature = "fmt-sheet",
        feature = "fmt-logfmt",
        feature = "fmt-markdown"
    )
))]
fn read_all_bounded(
    ra: &dyn ReadAt,
    format: FormatId,
    max_bytes: Option<usize>,
) -> Result<Vec<u8>, InspectError> {
    let total = ra.len();
    if let Some(limit) = max_bytes
        && total > limit as u64
    {
        return Err(InspectError::SizeLimitExceeded {
            actual: total,
            limit,
        });
    }
    if let Some(sl) = ra.as_slice() {
        return Ok(sl.to_vec());
    }
    let len = usize::try_from(total).map_err(|_| {
        InspectError::Source(SourceError::new(
            format.name(),
            SourceErrorKind::OutOfMemory,
            "input length exceeds addressable memory",
        ))
    })?;
    let mut buf = vec![0u8; len];
    if len > 0 {
        ra.read_exact_at(0, &mut buf).map_err(|e| {
            InspectError::Source(SourceError::new(
                format.name(),
                SourceErrorKind::Io(e),
                format!("{e}"),
            ))
        })?;
    }
    Ok(buf)
}

#[cfg(feature = "__columnar")]
#[allow(dead_code)]
#[inline]
fn map_fmt_err(format: FormatId, err: impl fmt::Display) -> InspectError {
    InspectError::Source(SourceError::new(
        format.name(),
        SourceErrorKind::Corrupt,
        format!("{err}"),
    ))
}

#[cfg(feature = "__columnar")]
fn build_header_fields(
    format: FormatId,
    byte_len: Option<u64>,
    compression: CompressionKind,
    sniff: Option<&SniffResult>,
    file_label: Option<&str>,
    full: bool,
) -> Vec<(Box<str>, ScalarValue)> {
    let mut fields = Vec::new();
    if full && let Some(label) = file_label {
        fields.push(ss("file", label));
    }
    fields.push(ss("format", format.name()));
    if !full && let Some(len) = byte_len {
        fields.push(su("bytes", len));
    }
    fields.push(ss("compression", compression_name(compression)));
    if full && let Some(len) = byte_len {
        fields.push(su("bytes", len));
    }
    if let Some(sn) = sniff {
        let enc = if full {
            String::from(encoding_name(sn.encoding))
        } else {
            format!("{:?}", sn.encoding).to_ascii_lowercase()
        };
        fields.extend([
            ss("encoding", enc),
            ss("confidence", confidence_name(sn.confidence)),
            sf("score", ScalarValue::Int64(i64::from(sn.score))),
        ]);
        if full && !sn.alternatives.is_empty() {
            let alts = sn
                .alternatives
                .iter()
                .map(|(af, sc)| {
                    ScalarValue::Struct(vec![
                        ss("format", af.name()),
                        sf("score", ScalarValue::Int64(i64::from(*sc))),
                    ])
                })
                .collect();
            fields.push(sf("alternatives", ScalarValue::List(alts)));
        }
    }
    if !full {
        fields.push(su("caps", u64::from(format.caps().flags.bits())));
    }
    fields
}

/// Returns `true` when `format` has container, tabular, or document-summary metadata beyond the
/// base header (`format`, `compression`, `bytes`, sniffer fields).
#[cfg(feature = "__columnar")]
#[must_use]
pub const fn format_has_detail(format: FormatId) -> bool {
    match format {
        #[cfg(feature = "fmt-orc")]
        FormatId::Orc => true,
        #[cfg(feature = "fmt-parquet")]
        FormatId::Parquet => true,
        #[cfg(feature = "fmt-arrow")]
        FormatId::ArrowIpc => true,
        #[cfg(feature = "fmt-avro")]
        FormatId::Avro => true,
        #[cfg(feature = "fmt-sty")]
        FormatId::Sty => true,
        #[cfg(feature = "fmt-sqlite")]
        FormatId::Sqlite => true,
        #[cfg(feature = "fmt-sheet")]
        FormatId::Xlsx | FormatId::Ods => true,
        #[cfg(feature = "fmt-csv")]
        FormatId::Csv | FormatId::Tsv => true,
        #[cfg(feature = "fmt-logfmt")]
        FormatId::Logfmt => true,
        #[cfg(feature = "fmt-markdown")]
        FormatId::Markdown => true,
        _ => false,
    }
}

/// Builds the header-only inspection struct (`format`, `compression`, `bytes`, sniffer fields)
/// without reading format-specific container metadata.
#[cfg(feature = "__columnar")]
#[must_use]
pub fn inspect_header(
    format: FormatId,
    byte_len: Option<u64>,
    opts: &InspectOptions,
    style: InspectScalarStyle,
) -> ScalarValue {
    let comp = opts.compression.unwrap_or_else(|| {
        opts.sniff
            .as_ref()
            .map_or(CompressionKind::None, |s| s.compression)
    });
    let eff_len = (!opts.omit_bytes).then_some(byte_len).flatten();
    ScalarValue::Struct(build_header_fields(
        format,
        eff_len,
        comp,
        opts.sniff.as_ref(),
        opts.file_label.as_deref(),
        style == InspectScalarStyle::Full,
    ))
}

/// Inspects a random-access input (`ReadAt`) for `format`, returning a structured
/// [`ScalarValue::Struct`] formatted according to `style`.
#[cfg(feature = "__columnar")]
pub fn inspect_read_at(
    ra: Arc<dyn ReadAt>,
    format: FormatId,
    opts: &InspectOptions,
    style: InspectScalarStyle,
    cancel: &dyn CancelToken,
) -> Result<ScalarValue, InspectError> {
    if cancel.is_cancelled() {
        return Err(InspectError::Cancelled);
    }
    let total_len = ra.len();
    let sniff = opts.sniff.clone().or_else(|| {
        let mut head = [0u8; 4096];
        let want = (total_len as usize).min(head.len());
        if want > 0 && ra.read_exact_at(0, &mut head[..want]).is_ok() {
            Some(sniff_bytes(&head[..want]))
        } else {
            Some(sniff_bytes(&[]))
        }
    });
    let comp = opts.compression.unwrap_or_else(|| {
        sniff
            .as_ref()
            .map_or(CompressionKind::None, |s| s.compression)
    });
    let full = style == InspectScalarStyle::Full;
    let mut fields = build_header_fields(
        format,
        (!opts.omit_bytes).then_some(total_len),
        comp,
        sniff.as_ref(),
        opts.file_label.as_deref(),
        full,
    );
    append_detail_read_at(&mut fields, ra, format, opts, full, cancel)?;
    Ok(ScalarValue::Struct(fields))
}

/// Inspects raw in-memory `bytes` for `format`, returning a structured [`ScalarValue::Struct`].
#[cfg(feature = "__columnar")]
pub fn inspect_bytes(
    bytes: &[u8],
    format: FormatId,
    opts: &InspectOptions,
    style: InspectScalarStyle,
    cancel: &dyn CancelToken,
) -> Result<ScalarValue, InspectError> {
    inspect_bytes_with_read_at(bytes, format, opts, style, cancel, || {
        Arc::new(OwnedReadAt::from_vec(bytes.to_vec()))
    })
}

/// Inspects raw in-memory `bytes` using a caller-supplied [`ReadAt`] factory so bindings owning
/// a reference-counted buffer avoid copying `bytes` for random-access containers.
#[cfg(feature = "__columnar")]
pub fn inspect_bytes_with_read_at(
    bytes: &[u8],
    format: FormatId,
    opts: &InspectOptions,
    style: InspectScalarStyle,
    cancel: &dyn CancelToken,
    make_read_at: impl FnOnce() -> Arc<dyn ReadAt>,
) -> Result<ScalarValue, InspectError> {
    if cancel.is_cancelled() {
        return Err(InspectError::Cancelled);
    }
    let sniff = opts.sniff.clone().unwrap_or_else(|| sniff_bytes(bytes));
    let comp = opts.compression.unwrap_or(sniff.compression);
    let full = style == InspectScalarStyle::Full;
    let mut fields = build_header_fields(
        format,
        (!opts.omit_bytes).then_some(bytes.len() as u64),
        comp,
        Some(&sniff),
        opts.file_label.as_deref(),
        full,
    );
    match format {
        #[cfg(feature = "fmt-sheet")]
        FormatId::Xlsx | FormatId::Ods => append_sheet(&mut fields, bytes, format, full)?,
        #[cfg(feature = "fmt-logfmt")]
        FormatId::Logfmt => append_logfmt(&mut fields, bytes, opts)?,
        #[cfg(feature = "fmt-markdown")]
        FormatId::Markdown => append_markdown(&mut fields, bytes)?,
        #[cfg(feature = "fmt-csv")]
        FormatId::Csv | FormatId::Tsv => append_csv(
            &mut fields,
            &crate::host::SliceReadAt::new(bytes),
            format,
            opts,
            full,
        )?,
        #[cfg(feature = "fmt-sqlite")]
        FormatId::Sqlite => append_sqlite(
            &mut fields,
            crate::host::SliceReadAt::new(bytes),
            format,
            full,
        )?,
        _ => append_detail_read_at(&mut fields, make_read_at(), format, opts, full, cancel)?,
    }
    Ok(ScalarValue::Struct(fields))
}

#[cfg(all(feature = "__columnar", feature = "fmt-sheet"))]
fn append_sheet(
    fields: &mut Vec<(Box<str>, ScalarValue)>,
    bytes: &[u8],
    format: FormatId,
    full: bool,
) -> Result<(), InspectError> {
    let r = crate::formats::sheet::SheetReader::open(bytes).map_err(|e| map_fmt_err(format, e))?;
    let sheets: Vec<ScalarValue> = r
        .sheets()
        .iter()
        .map(|sh| {
            ScalarValue::Struct(vec![
                su("index", sh.index as u64),
                ss("name", &sh.name),
                sb("hidden", sh.hidden),
            ])
        })
        .collect();
    if full {
        fields.push(sb("date_1904", r.date_1904()));
        fields.push(su("sheet_count", sheets.len() as u64));
    }
    fields.push(sf("sheets", ScalarValue::List(sheets)));
    Ok(())
}

#[cfg(all(feature = "__columnar", feature = "fmt-csv"))]
fn append_csv(
    fields: &mut Vec<(Box<str>, ScalarValue)>,
    ra: &dyn ReadAt,
    format: FormatId,
    opts: &InspectOptions,
    full: bool,
) -> Result<(), InspectError> {
    let co = crate::formats::csv::CsvOptions {
        delimiter: opts
            .read
            .delimiter
            .or((format == FormatId::Tsv).then_some(b'\t')),
        quote: opts.read.csv_quote.unwrap_or(b'"'),
        has_header: opts.read.csv_header,
        all_strings: opts.read.csv_all_strings,
        comment: opts.read.csv_comment,
        ..Default::default()
    };
    let sh = crate::formats::csv::sniff_csv_read_at(ra, &co).map_err(|e| map_fmt_err(format, e))?;
    if full {
        let d = if sh.delimiter == b'\t' {
            String::from("\\t")
        } else {
            String::from(sh.delimiter as char)
        };
        fields.extend([
            ss("delimiter", d),
            ss("quote", String::from(sh.quote as char)),
        ]);
    }
    let cols = sh
        .columns
        .into_iter()
        .map(|c| col_meta_scalar(c.name, &c.logical_type, None, full))
        .collect();
    fields.extend([
        sb("has_header", sh.has_header),
        sf("columns", ScalarValue::List(cols)),
    ]);
    Ok(())
}

#[cfg(all(feature = "__columnar", feature = "fmt-sqlite"))]
fn append_sqlite<R: ReadAt>(
    fields: &mut Vec<(Box<str>, ScalarValue)>,
    ra: R,
    format: FormatId,
    full: bool,
) -> Result<(), InspectError> {
    let db = crate::formats::sqlite::SqliteReader::open(ra).map_err(|e| map_fmt_err(format, e))?;
    let h = db.header();
    fields.push(su("page_size", u64::from(h.page_size)));
    if full {
        fields.push(su("usable_size", u64::from(h.usable_size)));
    }
    fields.extend([
        su("page_count", u64::from(db.page_count())),
        ss("text_encoding", h.text_encoding.name()),
        sb("wal_mode", h.is_wal_mode),
    ]);
    if full {
        fields.extend([
            su("schema_cookie", u64::from(h.schema_cookie)),
            su("user_version", u64::from(h.user_version)),
        ]);
    }
    let tables = db
        .tables()
        .iter()
        .filter(|t| !t.is_internal)
        .map(|t| {
            let cols = ScalarValue::List(
                t.columns
                    .iter()
                    .map(|c| {
                        if full {
                            let mut cf = vec![
                                ss("name", &c.name),
                                ss("declared_type", &c.declared_type),
                                ss("affinity", c.affinity.name()),
                                sb("not_null", c.not_null),
                                sb("primary_key", c.is_primary_key),
                            ];
                            if c.is_rowid_alias {
                                cf.push(sb("rowid_alias", true));
                            }
                            ScalarValue::Struct(cf)
                        } else {
                            let lt = crate::formats::sqlite::affinity_default_type(c.affinity);
                            col_meta_scalar(&c.name, &lt, None, false)
                        }
                    })
                    .collect(),
            );
            let mut tf = vec![ss("name", &t.name)];
            if full {
                tf.push(su("root_page", u64::from(t.root_page)));
            }
            tf.push(sb("without_rowid", t.without_rowid));
            if full {
                tf.push(sb("strict", t.strict));
            }
            tf.push(sf("columns", cols));
            ScalarValue::Struct(tf)
        })
        .collect();
    fields.push(sf("tables", ScalarValue::List(tables)));
    if full {
        let indexes = db
            .indexes()
            .iter()
            .map(|ix| {
                ScalarValue::Struct(vec![
                    ss("name", &ix.name),
                    ss("table", &ix.table_name),
                    su("root_page", u64::from(ix.root_page)),
                ])
            })
            .collect();
        fields.push(sf("indexes", ScalarValue::List(indexes)));
    }
    Ok(())
}

#[cfg(all(feature = "__columnar", feature = "fmt-logfmt"))]
fn append_logfmt(
    fields: &mut Vec<(Box<str>, ScalarValue)>,
    bytes: &[u8],
    opts: &InspectOptions,
) -> Result<(), InspectError> {
    let lo = crate::formats::logfmt::LogfmtOptions {
        mode: opts.read.logfmt_mode.unwrap_or_default(),
        max_depth: opts
            .read
            .max_depth
            .unwrap_or(crate::model::DEFAULT_MAX_DEPTH),
        max_nodes: opts.read.max_nodes.unwrap_or(0),
        ..Default::default()
    };
    let sum = crate::formats::logfmt::inspect_logfmt(bytes, lo)
        .map_err(|e| map_fmt_err(FormatId::Logfmt, e))?;
    let dialect = if sum.clf_records > 0 && sum.logfmt_records == 0 {
        "clf"
    } else if sum.logfmt_records > 0 && sum.clf_records == 0 {
        "logfmt"
    } else if sum.records == 0 {
        "empty"
    } else {
        "mixed"
    };
    let cols = sum
        .columns
        .into_iter()
        .map(|(k, ty)| ScalarValue::Struct(vec![ss("name", k), ss("type", ty)]))
        .collect();
    fields.extend([
        ss("dialect", dialect),
        su("records", sum.records),
        su("clf_records", sum.clf_records),
        su("logfmt_records", sum.logfmt_records),
        su("comments", sum.comments),
        sf("columns", ScalarValue::List(cols)),
    ]);
    Ok(())
}

#[cfg(all(feature = "__columnar", feature = "fmt-markdown"))]
fn append_markdown(
    fields: &mut Vec<(Box<str>, ScalarValue)>,
    bytes: &[u8],
) -> Result<(), InspectError> {
    let sum = crate::formats::markdown::inspect_markdown(bytes)
        .map_err(|e| map_fmt_err(FormatId::Markdown, e))?;
    if let Some(lang) = sum.frontmatter_lang {
        fields.push(ss("frontmatter", lang));
    }
    let headings = sum
        .headings
        .iter()
        .enumerate()
        .map(|(i, &c)| {
            (
                Box::from(format!("h{}", i + 1)),
                ScalarValue::UInt64(c as u64),
            )
        })
        .collect();
    fields.extend([
        sf("headings", ScalarValue::Struct(headings)),
        su("tables", sum.tables as u64),
        su("code_blocks", sum.code_blocks as u64),
        sf(
            "code_languages",
            ScalarValue::List(sum.code_langs.into_iter().map(ScalarValue::Utf8).collect()),
        ),
    ]);
    if sum.tasks_checked > 0 || sum.tasks_unchecked > 0 {
        fields.push(sf(
            "tasks",
            ScalarValue::Struct(vec![
                su("checked", sum.tasks_checked as u64),
                su("unchecked", sum.tasks_unchecked as u64),
            ]),
        ));
    }
    Ok(())
}

#[cfg(feature = "__columnar")]
fn append_detail_read_at(
    fields: &mut Vec<(Box<str>, ScalarValue)>,
    ra: Arc<dyn ReadAt>,
    format: FormatId,
    opts: &InspectOptions,
    full: bool,
    cancel: &dyn CancelToken,
) -> Result<(), InspectError> {
    let _ = (&fields, &ra, opts, full, cancel);
    match format {
        #[cfg(feature = "fmt-orc")]
        FormatId::Orc => {
            let orc = crate::formats::orc::OrcSource::new(ra, None, Vec::new(), None)
                .map_err(|e| map_fmt_err(format, e))?;
            let meta = orc.file_meta();
            if full {
                let mut ver = String::new();
                for (i, v) in meta.version().iter().enumerate() {
                    if i > 0 {
                        ver.push('.');
                    }
                    ver.push_str(&format!("{v}"));
                }
                fields.extend([ss("orc_version", ver), ss("orc_codec", meta.codec().name())]);
            }
            let cols = orc
                .file_schema()
                .iter()
                .map(|c| {
                    col_meta_scalar(
                        &c.name,
                        &c.logical_type,
                        meta.column_has_null(c.type_id),
                        full,
                    )
                })
                .collect();
            fields.extend([
                su("rows", orc.num_rows()),
                su("stripes", orc.num_stripes() as u64),
                sf("columns", ScalarValue::List(cols)),
            ]);
            if full {
                let stats_list = orc
                    .file_schema()
                    .iter()
                    .filter_map(|c| {
                        let st = meta.footer.statistics.get(c.type_id)?;
                        let mut v = vec![ss("name", &c.name)];
                        if let Some(nv) = st.number_of_values {
                            v.push(su("values", nv));
                        }
                        if let Some(hn) = st.has_null {
                            v.push(sb("has_null", hn));
                        }
                        if let Some(i) = st.int_stats {
                            if let Some(lo) = i.minimum {
                                v.push(sf("min", ScalarValue::Int64(lo)));
                            }
                            if let Some(hi) = i.maximum {
                                v.push(sf("max", ScalarValue::Int64(hi)));
                            }
                        } else if let Some(d) = st.double_stats {
                            if let Some(lo) = d.minimum {
                                v.push(sf("min", ScalarValue::Float64(lo)));
                            }
                            if let Some(hi) = d.maximum {
                                v.push(sf("max", ScalarValue::Float64(hi)));
                            }
                        } else if let Some(ref s) = st.string_stats {
                            if let Some(ref lo) = s.minimum {
                                v.push(ss("min", lo));
                            }
                            if let Some(ref hi) = s.maximum {
                                v.push(ss("max", hi));
                            }
                        } else if let Some(dt) = st.date_stats {
                            if let Some(lo) = dt.minimum {
                                v.push(sf("min", ScalarValue::Date32(lo)));
                            }
                            if let Some(hi) = dt.maximum {
                                v.push(sf("max", ScalarValue::Date32(hi)));
                            }
                        } else if let Some(ref dec) = st.decimal_stats {
                            if let Some(ref lo) = dec.minimum {
                                v.push(ss("min", lo));
                            }
                            if let Some(ref hi) = dec.maximum {
                                v.push(ss("max", hi));
                            }
                        }
                        Some(ScalarValue::Struct(v))
                    })
                    .collect();
                fields.push(sf("column_stats", ScalarValue::List(stats_list)));
            }
        }
        #[cfg(feature = "fmt-parquet")]
        FormatId::Parquet => {
            let pq = crate::formats::parquet::ParquetSource::new(ra, None, Vec::new(), None)
                .map_err(|e| map_fmt_err(format, e))?;
            let cols = pq
                .file_schema()
                .iter()
                .map(|c| col_meta_scalar(&c.name, &c.logical_type, Some(c.max_def_level > 0), full))
                .collect();
            fields.extend([
                su("rows", pq.num_rows()),
                su("row_groups", pq.num_row_groups() as u64),
                sf("columns", ScalarValue::List(cols)),
            ]);
            if full {
                let rgs = pq
                    .row_groups_meta()
                    .into_iter()
                    .map(|rg| {
                        let chunks = rg
                            .columns
                            .into_iter()
                            .map(|ch| {
                                let mut cf = vec![
                                    ss("name", ch.name),
                                    ss("codec", pq_codec_name(ch.codec)),
                                    su("compressed_bytes", ch.compressed_size),
                                ];
                                if let Some(st) = ch.stats {
                                    if let Some(nc) = st.null_count {
                                        cf.push(su("null_count", nc));
                                    }
                                    if let Some(lo) = st.min {
                                        cf.push(sf("min", lo));
                                    }
                                    if let Some(hi) = st.max {
                                        cf.push(sf("max", hi));
                                    }
                                }
                                ScalarValue::Struct(cf)
                            })
                            .collect();
                        ScalarValue::Struct(vec![
                            su("index", rg.index as u64),
                            su("rows", rg.num_rows),
                            su("compressed_bytes", rg.total_compressed_size),
                            sf("columns", ScalarValue::List(chunks)),
                        ])
                    })
                    .collect();
                fields.push(sf("row_group_details", ScalarValue::List(rgs)));
            }
        }
        #[cfg(feature = "fmt-arrow")]
        FormatId::ArrowIpc => {
            let mut head = [0u8; 6];
            let is_file =
                ra.len() >= 6 && ra.read_exact_at(0, &mut head).is_ok() && &head == b"ARROW1";
            let cols_for = |schema: &crate::formats::arrow::ArrowSchema| {
                ScalarValue::List(
                    schema
                        .fields
                        .iter()
                        .map(|f| {
                            col_meta_scalar(&f.name, &f.logical_type(), Some(f.nullable), full)
                        })
                        .collect(),
                )
            };
            if is_file {
                let arrow = crate::formats::arrow::ArrowFileSource::new(
                    ra,
                    crate::formats::arrow::ArrowReadOptions::default(),
                )
                .map_err(|e| map_fmt_err(format, e))?;
                if full {
                    fields.push(ss("arrow_framing", "file"));
                }
                fields.extend([
                    su("batches", arrow.num_batches() as u64),
                    sf("columns", cols_for(arrow.arrow_schema())),
                ]);
            } else {
                let stream = crate::formats::arrow::ArrowStreamReader::try_new(
                    ReadAtByteRead::new(ra),
                    crate::formats::arrow::ArrowReadOptions::default(),
                )
                .map_err(|e| map_fmt_err(format, e))?;
                if full {
                    fields.push(ss("arrow_framing", "stream"));
                }
                fields.push(sf("columns", cols_for(stream.schema())));
            }
        }
        #[cfg(feature = "fmt-avro")]
        FormatId::Avro => {
            let mut reader = crate::formats::avro::AvroStreamReader::try_new(
                ReadAtByteRead::new(ra),
                crate::formats::avro::AvroReadOptions::default(),
            )
            .map_err(|e| map_fmt_err(format, e))?;
            let (blocks, rows) = reader
                .count_blocks_and_rows(cancel)
                .map_err(|e| map_fmt_err(format, e))?;
            let meta = reader.meta();
            let cols = meta
                .schema
                .columns()
                .into_iter()
                .map(|(n, ty)| {
                    let mut sv = col_meta_scalar(
                        n,
                        &ty.logical_type(),
                        Some(ty.as_nullable_union().is_some()),
                        full,
                    );
                    if full && let ScalarValue::Struct(ref mut fs) = sv {
                        fs.push(ss("avro_type", ty.display_name()));
                    }
                    sv
                })
                .collect();
            fields.extend([
                ss("codec", meta.codec.as_str()),
                su("blocks", blocks),
                su("rows", rows),
            ]);
            if full {
                let ks = meta
                    .metadata
                    .iter()
                    .map(|(k, _)| ScalarValue::Utf8(k.clone()))
                    .collect();
                fields.push(sf("metadata_keys", ScalarValue::List(ks)));
            }
            fields.push(sf("columns", ScalarValue::List(cols)));
        }
        #[cfg(feature = "fmt-sty")]
        FormatId::Sty => {
            let sty = crate::formats::sty::StyReader::open(
                ra,
                &crate::formats::sty::StyReadOptions::default(),
            )
            .map_err(|e| map_fmt_err(format, e))?;
            let m = sty.meta();
            fields.extend([
                su("rows", m.row_count()),
                su("stripes", m.stripe_count() as u64),
            ]);
            if full {
                fields.extend([
                    su("raw_bytes", m.table_raw_bytes()),
                    su("stored_bytes", m.table_stored_bytes()),
                ]);
            }
            let cols = m
                .column_names()
                .into_iter()
                .zip(m.logical_types())
                .map(|(n, ty)| col_meta_scalar(n, &ty, None, full))
                .collect();
            fields.push(sf("columns", ScalarValue::List(cols)));
        }
        #[cfg(feature = "fmt-sqlite")]
        FormatId::Sqlite => append_sqlite(fields, ra, format, full)?,
        #[cfg(feature = "fmt-sheet")]
        FormatId::Xlsx | FormatId::Ods => {
            let raw = read_all_bounded(ra.as_ref(), format, opts.max_bytes)?;
            append_sheet(fields, &raw, format, full)?;
        }
        #[cfg(feature = "fmt-csv")]
        FormatId::Csv | FormatId::Tsv => append_csv(fields, ra.as_ref(), format, opts, full)?,
        #[cfg(feature = "fmt-logfmt")]
        FormatId::Logfmt => {
            let raw = read_all_bounded(ra.as_ref(), format, opts.max_bytes)?;
            append_logfmt(fields, &raw, opts)?;
        }
        #[cfg(feature = "fmt-markdown")]
        FormatId::Markdown => {
            let raw = read_all_bounded(ra.as_ref(), format, opts.max_bytes)?;
            append_markdown(fields, &raw)?;
        }
        _ => {}
    }
    Ok(())
}
