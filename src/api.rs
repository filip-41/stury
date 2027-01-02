//! Ergonomic top-level public facade (`stury::*`) (`no_std + alloc`, `#![forbid(unsafe_code)]`):
//!
//! - [`sniff`], [`validate`] / [`validate_stream`]: format detection and bounded-memory validation.
//! - [`convert`] / [`convert_stream`]: streaming cross-format conversion and formatting, including
//!   native `.sty` columnar container read/write via [`FormatId::Sty`] (`fmt-sty`).
//! - [`edit`] (`cst`): byte-preserving CST editing through [`EditSession`].
//! - [`diff_formats`], [`patch`], [`merge`] (`cst`): semantic diff, RFC 6902 patch
//!   application, and three-way merge.
//!
//! Every facade function returns [`Error`]; module errors (`.sty`, `.dbsty/`, schema, `serde`
//! bridge, edit, diff, query) convert into it with `?`, keeping the original as
//! [`core::error::Error::source`].

#![forbid(unsafe_code)]

#[cfg(feature = "cst")]
use alloc::string::String;
use alloc::{borrow::Cow, boxed::Box, vec::Vec};
use core::fmt;

#[cfg(feature = "cst")]
use crate::formats::dispatch;
use crate::formats::dispatch::{
    StreamConvertError, StreamConvertOutcome, effective_native_facts, for_each_doc_tape,
    make_tree_writer_for_src, try_convert_stream, validate_bytes, validate_stream_dyn,
    wrap_json_docs_array,
};
#[cfg(feature = "__columnar")]
use crate::formats::dispatch::{
    make_tree_writer, read_table_batches, serialize_batches, write_batches_to_tree,
};
#[cfg(any(
    all(test, feature = "fmt-json", feature = "fmt-csv"),
    all(feature = "cst", feature = "__columnar")
))]
use crate::host::NeverCancel;
use crate::host::{CancelToken, Executor, InlineExecutor, IoError};
use crate::model::facts::FactMask;
use crate::model::{SourceError, SourceErrorKind as SK, write::WriteError};

pub use crate::formats::detect::{CompressionKind, SniffConfidence, SniffResult, TextEncoding};
#[cfg(feature = "fmt-protobuf")]
pub use crate::formats::dispatch::ProtoReadOptions;
pub use crate::formats::dispatch::ReadOptions;
#[cfg(feature = "fmt-sheet")]
pub use crate::formats::sheet::{
    CellCoord, CellEdit, CellValue, PatchOptions as SheetPatchOptions, SheetError, SheetTarget,
    parse_a1, patch_workbook,
};
pub use crate::host::{ByteRead, ByteWrite};
#[cfg(feature = "__columnar")]
pub use crate::model::columnar::ScalarValue;
pub use crate::model::format::{CapFlags, Duplicates, FormatCaps, FormatId, RecordFraming};
pub use crate::model::write::{FactsPolicy, WriteOptions, WriteReport};
#[cfg(feature = "cst")]
pub use crate::ops::diff::{
    ConflictKind, ConflictStrategy, DiffError, DiffOp, DiffOptions, DiffValue, MergeConflict,
    MergeError, MergeOptions, MergeResult, PatchError, PatchOptions,
};
#[cfg(feature = "cst")]
pub use crate::ops::edit::{
    CommitResult, EditError, EditOptions, EditSession, EditStep, EditTarget, InsertSpec, Position,
    ValueSpec,
};
#[cfg(feature = "__columnar")]
pub use crate::ops::outline::outline_batches;
#[cfg(feature = "query-core")]
pub use crate::ops::outline::outline_table_source;
pub use crate::ops::outline::{
    OutlineColumn, OutlineEntry, OutlineError, OutlineKind, OutlineOptions, OutlineReport,
    PathStyle, outline_bytes, outline_tape, outline_tapes,
};
#[cfg(feature = "query-core")]
pub use crate::ops::query::{QueryEngine, TableSource};
#[cfg(all(feature = "schema-validate", feature = "fmt-xml"))]
pub use crate::ops::schema::validate_xml_bytes;
#[cfg(feature = "schema-validate")]
pub use crate::ops::schema::{
    EmptyResolver, MapResolver, SchemaDialect, SchemaDoc, SchemaError, SchemaLoadOptions,
    SchemaResolver, ValidateOptions, ValidateScratch, ValidationDetail, ValidationReport,
    load_schema, validate_json_bytes, validate_tape,
};

/// Coarse error classification returned by top-level [`crate`] facade functions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum ErrorKind {
    /// Input document violated format syntax or structural rules.
    Syntax,
    /// Requested operation is not supported for the given [`FormatId`].
    UnsupportedFormat,
    /// Required format or operation Cargo feature was not compiled in.
    UnsupportedFeature,
    /// Caller supplied an invalid or incompatible option.
    InvalidOption,
    /// Value or column type did not match the target format or operation.
    TypeMismatch,
    /// Nesting depth, node count, memory budget, or allocation limit was exceeded.
    LimitExceeded,
    /// Underlying byte stream or random-access I/O failure.
    Io,
    /// Operation was cancelled via a [`CancelToken`](crate::host::CancelToken).
    Cancelled,
    /// Semantic diff or patch operation failed.
    Diff,
    /// Byte-preserving CST edit failed.
    Edit,
    /// Query compilation or execution failed.
    Query,
    /// Native `.dbsty/` lock, catalog, read-only, or transaction conflict/constraint failure.
    Storage,
    /// Schema document is invalid, unresolvable, or uses an unsupported dialect feature.
    Schema,
}

/// Unified error returned by top-level [`crate`] facade functions.
#[derive(Debug)]
pub struct Error {
    kind: ErrorKind,
    format: Option<FormatId>,
    offset: Option<u64>,
    message: Cow<'static, str>,
    source: Option<Box<dyn core::error::Error + Send + Sync + 'static>>,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync + 'static>() {}
    assert_send_sync::<Error>();
    #[cfg(feature = "query-core")]
    assert_send_sync::<QueryEngine>();
    #[cfg(feature = "cst")]
    {
        assert_send_sync::<EditSession>();
        assert_send_sync::<crate::model::cst::CstTree>();
    }
    #[cfg(feature = "schema-validate")]
    assert_send_sync::<SchemaDoc>();
    #[cfg(feature = "dbsty")]
    {
        assert_send_sync::<crate::ops::store::DbEngine>();
        assert_send_sync::<crate::ops::store::ReadTx>();
        assert_send_sync::<crate::ops::store::OptimisticTx>();
    }
};

impl Error {
    fn msg(kind: ErrorKind, format: Option<FormatId>, message: &'static str) -> Self {
        Self {
            kind,
            format,
            offset: None,
            message: Cow::Borrowed(message),
            source: None,
        }
    }
    fn dropped_facts(format: FormatId, dropped: FactMask) -> Self {
        Self {
            kind: ErrorKind::TypeMismatch,
            format: Some(format),
            offset: None,
            message: Cow::Owned(alloc::format!(
                "conversion would drop semantic facts: {dropped}"
            )),
            source: None,
        }
    }
    fn tag(mut self, fmt: FormatId) -> Self {
        self.format = Some(fmt);
        self
    }
    /// Coarse [`ErrorKind`] classification.
    #[must_use]
    pub const fn kind(&self) -> ErrorKind {
        self.kind
    }
    /// Associated [`FormatId`], if any.
    #[must_use]
    pub const fn format(&self) -> Option<FormatId> {
        self.format
    }
    /// Associated byte offset, if known.
    #[must_use]
    pub const fn offset(&self) -> Option<u64> {
        self.offset
    }
    /// Human-readable error message.
    #[must_use]
    pub fn message(&self) -> &str {
        &self.message
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let has_off = self.message.contains("at byte ") || self.message.contains("at offset ");
        match (self.format, self.offset.filter(|_| !has_off)) {
            (Some(id), Some(off)) => write!(f, "{id} error at byte {off}: {}", self.message),
            (Some(id), None) => write!(f, "{id} error: {}", self.message),
            (None, Some(off)) => write!(f, "error at byte {off}: {}", self.message),
            (None, None) => f.write_str(&self.message),
        }
    }
}

impl core::error::Error for Error {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        self.source
            .as_deref()
            .map(|e| e as &(dyn core::error::Error + 'static))
    }
}

impl From<SourceError> for Error {
    fn from(err: SourceError) -> Self {
        use ErrorKind as E;
        let kind = match err.kind {
            SK::Corrupt => E::Syntax,
            SK::TypeMismatch => E::TypeMismatch,
            SK::Unsupported if err.message.contains("feature not enabled") => E::UnsupportedFeature,
            SK::Unsupported => E::UnsupportedFormat,
            SK::InvalidArgument => E::InvalidOption,
            SK::Io(_) => E::Io,
            SK::OutOfMemory => E::LimitExceeded,
            SK::Cancelled => E::Cancelled,
        };
        let off = err.offset.or_else(|| {
            ["at byte offset ", "at byte ", "at offset ", "at "]
                .iter()
                .find_map(|p| {
                    let tail = err.message.rsplit_once(p)?.1;
                    tail.split(|c: char| !c.is_ascii_digit())
                        .next()?
                        .parse()
                        .ok()
                })
        });
        let (format, message) = (
            FormatId::from_name(err.format),
            Cow::Owned(err.message.clone()),
        );
        Self {
            kind,
            format,
            offset: off,
            message,
            source: Some(Box::new(err)),
        }
    }
}

impl From<StreamConvertError> for Error {
    fn from(err: StreamConvertError) -> Self {
        match err {
            StreamConvertError::Source(s) => Error::from(s),
            #[cfg(any(
                feature = "fmt-json",
                feature = "fmt-logfmt",
                all(
                    feature = "__columnar",
                    any(feature = "fmt-csv", feature = "fmt-arrow", feature = "fmt-avro")
                )
            ))]
            StreamConvertError::Write(fmt, w) => Error::from(w).tag(fmt),
            StreamConvertError::Io(io) => Error::from(io),
        }
    }
}

macro_rules! err_from {
    (@opt) => { None };
    (@opt $x:expr) => { $x };
    ($($(#[$m:meta])* $ty:ty => |$e:ident| $k:expr $(, format $f:expr)? $(, offset $o:expr)?;)*) => {$(
        $(#[$m])* impl From<$ty> for Error {
            fn from($e: $ty) -> Self {
                Self {
                    kind: $k,
                    format: err_from!(@opt $($f)?),
                    offset: err_from!(@opt $($o)?),
                    message: Cow::Owned(alloc::format!("{}", $e)),
                    source: Some(Box::new($e)),
                }
            }
        }
    )*};
}

#[cfg(feature = "cst")]
const fn edit_kind(e: &EditError) -> ErrorKind {
    match e {
        EditError::SyntaxError
        | EditError::ForbiddenXmlEntity
        | EditError::Limit(crate::model::cst::CstLimitError::InvalidUtf8) => ErrorKind::Syntax,
        EditError::Limit(_) => ErrorKind::LimitExceeded,
        _ => ErrorKind::Edit,
    }
}

#[cfg(feature = "cst")]
const fn patch_kind(e: &PatchError) -> ErrorKind {
    match e {
        PatchError::DepthExceeded | PatchError::BudgetExceeded => ErrorKind::LimitExceeded,
        PatchError::InvalidPatchJson { .. } | PatchError::InvalidPointer { .. } => {
            ErrorKind::Syntax
        }
        PatchError::UnspellableValue(_) => ErrorKind::TypeMismatch,
        PatchError::CstEdit(ce) => match edit_kind(ce) {
            ErrorKind::Edit => ErrorKind::Diff,
            k => k,
        },
        _ => ErrorKind::Diff,
    }
}

#[cfg(feature = "fmt-sty")]
const fn sty_kind(e: &crate::formats::sty::StyError) -> ErrorKind {
    use crate::formats::sty::StyError as S;
    match e {
        S::Io(_) => ErrorKind::Io,
        S::UnsupportedCapability(_) => ErrorKind::UnsupportedFormat,
        S::AddressSpaceOverflow | S::OutOfMemory => ErrorKind::LimitExceeded,
        S::InvalidArgument(_) => ErrorKind::InvalidOption,
        S::Cancelled => ErrorKind::Cancelled,
        _ => ErrorKind::Syntax,
    }
}

#[cfg(feature = "fmt-sqlite")]
const fn sqlite_kind(e: &crate::formats::sqlite::SqliteError) -> ErrorKind {
    use crate::formats::sqlite::SqliteError as S;
    match e {
        S::Io(_) => ErrorKind::Io,
        S::Unsupported(_) => ErrorKind::UnsupportedFormat,
        S::OutOfMemory => ErrorKind::LimitExceeded,
        S::Cancelled => ErrorKind::Cancelled,
        _ => ErrorKind::Syntax,
    }
}

#[cfg(feature = "dbsty")]
const fn db_kind(e: &crate::ops::store::DbError) -> ErrorKind {
    use crate::ops::store::DbError as D;
    match e {
        D::Io(_) | D::IoPoisoned => ErrorKind::Io,
        D::Sty(s) => sty_kind(s),
        D::Locked | D::ReadOnly | D::NotFound(_) | D::AlreadyExists(_) => ErrorKind::Storage,
        D::InvalidArgument(_) => ErrorKind::InvalidOption,
        D::SchemaMismatch(_) => ErrorKind::TypeMismatch,
        D::OutOfMemory => ErrorKind::LimitExceeded,
        D::Cancelled => ErrorKind::Cancelled,
        _ => ErrorKind::Syntax,
    }
}

err_from! {
    WriteError => |e| match e {
        WriteError::Io(_) => ErrorKind::Io,
        WriteError::UnsupportedValue(_) => ErrorKind::TypeMismatch,
        WriteError::BadOption(m) if m.contains("feature not enabled") => ErrorKind::UnsupportedFeature,
        WriteError::BadOption(_) => ErrorKind::InvalidOption,
        WriteError::OutOfMemory => ErrorKind::LimitExceeded,
    };
    IoError => |e| if e == IoError::OutOfMemory { ErrorKind::LimitExceeded } else { ErrorKind::Io };
    #[cfg(feature = "cst")]
    EditError => |e| edit_kind(&e);
    #[cfg(feature = "cst")]
    DiffError => |e| if matches!(e, DiffError::DepthExceeded) { ErrorKind::LimitExceeded } else { ErrorKind::Diff };
    #[cfg(feature = "cst")]
    PatchError => |e| patch_kind(&e);
    #[cfg(feature = "cst")]
    MergeError => |e| match &e {
        MergeError::DepthExceeded => ErrorKind::LimitExceeded,
        MergeError::Patch(p) => patch_kind(p),
        MergeError::CstEdit(ce) => match edit_kind(ce) {
            ErrorKind::Edit => ErrorKind::Diff,
            k => k,
        },
        _ => ErrorKind::Diff,
    };
    #[cfg(feature = "query-core")]
    crate::ops::query::QueryError => |_e| ErrorKind::Query;
    #[cfg(feature = "fmt-sty")]
    crate::formats::sty::StyError => |e| sty_kind(&e), format Some(FormatId::Sty);
    #[cfg(feature = "fmt-sqlite")]
    crate::formats::sqlite::SqliteError => |e| sqlite_kind(&e), format Some(FormatId::Sqlite);
    #[cfg(feature = "dbsty")]
    crate::ops::store::DbError => |e| db_kind(&e);
    #[cfg(feature = "dbsty")]
    crate::ops::store::TxError => |e| match &e {
        crate::ops::store::TxError::IoPoisoned => ErrorKind::Io,
        crate::ops::store::TxError::Db(d) => db_kind(d),
        _ => ErrorKind::Storage,
    };
    #[cfg(feature = "schema-validate")]
    crate::ops::schema::SchemaError => |e| match e {
        crate::ops::schema::SchemaError::Syntax { .. } => ErrorKind::Syntax,
        crate::ops::schema::SchemaError::LimitExceeded { .. }
        | crate::ops::schema::SchemaError::OutOfMemory => ErrorKind::LimitExceeded,
        _ => ErrorKind::Schema,
    }, offset match e {
        crate::ops::schema::SchemaError::Syntax { offset, .. } => Some(offset as u64),
        _ => None,
    };
    #[cfg(feature = "serde")]
    crate::serde_bridge::BridgeError => |e| if e.offset().is_some() { ErrorKind::Syntax } else { ErrorKind::TypeMismatch }, offset e.offset();
}

/// Semantic diff result returned by [`diff_formats`].
#[cfg(feature = "cst")]
#[derive(Debug, Clone, PartialEq)]
pub struct DiffResult {
    /// Ordered RFC 6902 structural operations transforming `old` into `new`.
    pub ops: Vec<DiffOp>,
}

#[cfg(feature = "cst")]
impl DiffResult {
    /// Returns `true` when both documents are semantically equal.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.ops.is_empty()
    }
    /// Returns the number of emitted diff operations.
    #[must_use]
    pub fn len(&self) -> usize {
        self.ops.len()
    }
    /// Serializes the diff operations as an RFC 6902 JSON Patch string.
    pub fn to_json_patch(&self) -> Result<String, Error> {
        Ok(crate::ops::diff::diff_to_json_patch(&self.ops)?)
    }
}

fn default_convert_read_options(from: FormatId, to: FormatId, opts: &WriteOptions) -> ReadOptions {
    let (fc, tc) = (from.caps(), to.caps());
    ReadOptions {
        preserve_facts: opts.show_tags
            || (!fc.native_facts.is_empty()
                && (opts.facts_policy == FactsPolicy::Refuse || !tc.native_facts.is_empty())),
        ..Default::default()
    }
}

fn record_dropped_facts(
    to: FormatId,
    policy: FactsPolicy,
    dropped: FactMask,
    total: &mut FactMask,
) -> Result<(), Error> {
    if !dropped.is_empty() {
        if policy == FactsPolicy::Refuse {
            return Err(Error::dropped_facts(to, dropped));
        }
        *total |= dropped;
    }
    Ok(())
}

/// Inspects a byte prefix to detect its [`FormatId`], outer compression, and text encoding.
#[must_use]
pub fn sniff(bytes: &[u8]) -> SniffResult {
    crate::formats::detect::sniff_bytes(bytes)
}

/// Strictly validates `bytes` as `format` using explicit [`ReadOptions`], caller-owned [`Executor`],
/// and cooperative [`CancelToken`].
pub fn validate(
    bytes: &[u8],
    format: FormatId,
    read_opts: &ReadOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(), Error> {
    validate_bytes(bytes, format, read_opts, exec, cancel).map_err(Error::from)
}

/// Strictly validates a [`ByteRead`] stream as `format` using explicit [`ReadOptions`] and
/// cooperative [`CancelToken`], bounding buffered memory to `max_bytes`.
///
/// Streams record-by-record in `O(record)` memory for `Ndjson`, `Rfc7464`, `Csv`, `Tsv`, and
/// Arrow IPC streams (transparently decompressing LZ4/Gzip/Zstd text streams within `max_bytes`),
/// and buffers single-document formats up to `max_bytes`.
pub fn validate_stream<R: ByteRead>(
    reader: &mut R,
    format: FormatId,
    read_opts: &ReadOptions,
    max_bytes: usize,
    cancel: &dyn CancelToken,
) -> Result<(), Error> {
    validate_stream_dyn(
        reader,
        format,
        read_opts,
        max_bytes,
        &InlineExecutor,
        cancel,
    )
    .map_err(Error::from)
}

/// Converts a [`ByteRead`] stream from `from` into `to`, writing directly to `writer` while
/// bounding buffered memory to `max_bytes`.
///
/// When `read_opts` is `None`, fact preservation is inferred automatically from `(from, to, write_opts)`.
/// Streams record-by-record or batch-by-batch in bounded RAM for `Ndjson`, `Rfc7464`, `Csv`,
/// `Tsv`, and Arrow IPC streams where the target format supports streaming output, and
/// transparently handles single-document formats within `max_bytes`.
#[allow(clippy::too_many_arguments)]
pub fn convert_stream<R: ByteRead, W: ByteWrite>(
    reader: &mut R,
    from: FormatId,
    writer: &mut W,
    to: FormatId,
    read_opts: Option<&ReadOptions>,
    write_opts: &WriteOptions,
    max_bytes: usize,
    cancel: &dyn CancelToken,
) -> Result<(), Error> {
    let default_ro;
    let ro = match read_opts {
        Some(r) => r,
        None => {
            default_ro = default_convert_read_options(from, to, write_opts);
            &default_ro
        }
    };
    match try_convert_stream(
        reader,
        from,
        writer,
        to,
        ro,
        write_opts,
        max_bytes,
        &InlineExecutor,
        cancel,
    )? {
        #[cfg(any(
            feature = "fmt-json",
            feature = "fmt-logfmt",
            all(
                feature = "__columnar",
                any(feature = "fmt-csv", feature = "fmt-arrow", feature = "fmt-avro")
            )
        ))]
        StreamConvertOutcome::Done => Ok(()),
        StreamConvertOutcome::Buffered(bytes) => {
            let (out, _) = convert(
                &bytes,
                from,
                to,
                Some(ro),
                write_opts,
                &InlineExecutor,
                cancel,
            )?;
            writer.write_all(&out)?;
            writer.flush()?;
            Ok(())
        }
    }
}

/// Converts (or reformats when `from == to`) `bytes` from `from` into `to`, returning the encoded
/// output bytes together with a [`WriteReport`] recording bytes written and any dropped semantic
/// facts.
///
/// When `read_opts` is `None`, fact preservation is inferred automatically from `(from, to, write_opts)`.
pub fn convert(
    bytes: &[u8],
    from: FormatId,
    to: FormatId,
    read_opts: Option<&ReadOptions>,
    write_opts: &WriteOptions,
    #[cfg_attr(not(feature = "__columnar"), allow(unused_variables))] exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(Vec<u8>, WriteReport), Error> {
    let default_ro;
    let ro = match read_opts {
        Some(r) => r,
        None => {
            default_ro = default_convert_read_options(from, to, write_opts);
            &default_ro
        }
    };
    let opts = write_opts;
    let mk_report = |out: Vec<u8>, dropped_facts: FactMask| {
        let bytes_written = out.len() as u64;
        (
            out,
            WriteReport {
                bytes_written,
                dropped_facts,
            },
        )
    };
    if cancel.is_cancelled() {
        return Err(Error::msg(ErrorKind::Cancelled, Some(from), "cancelled"));
    }
    use CapFlags as C;
    let (fc, tc) = (from.caps(), to.caps());
    let (ff, tf) = (fc.flags, tc.flags);
    let werr = |e: WriteError| Error::from(e).tag(to);
    let mut dropped_total = FactMask::NONE;

    #[cfg(feature = "cst")]
    if let Some(formatted) =
        dispatch::try_format_json_cst(bytes, from, to, ro, opts).map_err(|e| match e {
            dispatch::CstFormatError::Source(s) => Error::from(s),
            dispatch::CstFormatError::Edit(fmt, ee) => Error::from(ee).tag(fmt),
        })?
    {
        return Ok(mk_report(formatted, FactMask::NONE));
    }

    if ff.contains(C::READ_TREE) && tf.contains(C::WRITE_TREE) {
        let mut w = make_tree_writer_for_src(Some(from), to, opts.clone()).map_err(werr)?;
        let wrap_json = to == FormatId::Json && ff.contains(C::MULTI_DOC);
        let (mut out, mut docs, mut doc_count) = (Vec::new(), Vec::new(), 0usize);
        for_each_doc_tape::<Error>(bytes, from, ro, |t, fa| {
            if cancel.is_cancelled() {
                return Err(Error::msg(ErrorKind::Cancelled, Some(from), "cancelled"));
            }
            let eff_fa = ro.preserve_facts.then_some(fa).flatten();
            doc_count += 1;
            if !wrap_json && doc_count > 1 && !tf.contains(C::MULTI_DOC) {
                return Err(Error::msg(
                    ErrorKind::TypeMismatch,
                    Some(to),
                    "target format does not support multiple documents",
                ));
            }
            let pre_drop = crate::model::write::present_facts(t, eff_fa)
                - effective_native_facts(to, opts.show_tags);
            record_dropped_facts(to, opts.facts_policy, pre_drop, &mut dropped_total)?;
            let rep = if wrap_json {
                let mut doc_buf = Vec::new();
                let r = w.write_tree(t, eff_fa, &mut doc_buf).map_err(werr)?;
                docs.push(doc_buf);
                r
            } else {
                w.write_tree(t, eff_fa, &mut out).map_err(werr)?
            };
            record_dropped_facts(to, opts.facts_policy, rep.dropped_facts, &mut dropped_total)
        })?;
        if wrap_json {
            let mut tail = Vec::new();
            w.finish(&mut tail).map_err(werr)?;
            return Ok(mk_report(wrap_json_docs_array(docs, opts), dropped_total));
        }
        w.finish(&mut out).map_err(werr)?;
        return Ok(mk_report(out, dropped_total));
    }

    #[cfg(feature = "__columnar")]
    if ff.contains(C::READ_TABLE) && tf.contains(C::WRITE_BATCH) && to != FormatId::Json {
        match read_table_batches(bytes, from, ro, exec, cancel) {
            Ok(t) => {
                let mut out = Vec::new();
                serialize_batches(
                    &t.names,
                    &t.schema,
                    &t.batches,
                    to,
                    opts.clone(),
                    t.timezones,
                    &mut out,
                )
                .map_err(werr)?;
                return Ok(mk_report(out, FactMask::NONE));
            }
            Err(e) if e.kind == SK::Unsupported && ff.contains(C::READ_TREE) => {}
            Err(e) => return Err(e.into()),
        }
    }

    #[cfg(feature = "__columnar")]
    if ff.contains(C::READ_TABLE) && tf.contains(C::WRITE_TREE) {
        let tbl = read_table_batches(bytes, from, ro, exec, cancel)?;
        let mut w = make_tree_writer(to, opts.clone()).map_err(werr)?;
        let mut out = Vec::new();
        write_batches_to_tree(
            &tbl.names,
            &tbl.batches,
            tf.contains(C::MULTI_DOC),
            w.as_mut(),
            &mut out,
        )
        .map_err(werr)?;
        w.finish(&mut out).map_err(werr)?;
        return Ok(mk_report(out, FactMask::NONE));
    }

    #[cfg(feature = "query-core")]
    if ff.contains(C::READ_TREE) && tf.contains(C::WRITE_BATCH) {
        use crate::ops::query::{BatchTableSource, QueryError, TableSource, UnionTableSource};
        use alloc::sync::Arc;
        let mut sources: Vec<Arc<dyn TableSource>> = Vec::new();
        for_each_doc_tape::<Error>(bytes, from, ro, |tape, fa| {
            if cancel.is_cancelled() {
                return Err(Error::msg(ErrorKind::Cancelled, Some(from), "cancelled"));
            }
            let dropped = crate::model::write::present_facts(tape, fa)
                - effective_native_facts(to, opts.show_tags);
            record_dropped_facts(to, opts.facts_policy, dropped, &mut dropped_total)?;
            let src = BatchTableSource::from_tree_tape(tape).map_err(QueryError::Engine)?;
            sources.push(Arc::new(src));
            Ok(())
        })?;
        let unified: Option<Arc<dyn TableSource>> = match sources.len() {
            0 => None,
            1 => Some(sources.pop().unwrap()),
            _ => Some(Arc::new(
                UnionTableSource::new_raw(sources, true).map_err(QueryError::Engine)?,
            )),
        };
        let (names, schema, batches) = match unified {
            Some(src) => {
                let (n, s): (Vec<_>, Vec<_>) = src
                    .table_schema()
                    .columns
                    .into_iter()
                    .map(|c| (c.name, c.logical_type))
                    .unzip();
                let bs = src
                    .scan(None, &[], exec, cancel)
                    .map_err(QueryError::Engine)?;
                (n, s, bs)
            }
            None => (Vec::new(), Vec::new(), Vec::new()),
        };
        let mut out = Vec::new();
        serialize_batches(&names, &schema, &batches, to, opts.clone(), None, &mut out)
            .map_err(werr)?;
        return Ok(mk_report(out, dropped_total));
    }

    let k = if (ff.contains(C::READ_TREE) || ff.contains(C::READ_TABLE))
        && (tf.contains(C::WRITE_TREE) || tf.contains(C::WRITE_BATCH))
    {
        ErrorKind::UnsupportedFeature
    } else {
        ErrorKind::UnsupportedFormat
    };
    Err(Error::msg(k, Some(to), "conversion not supported"))
}

#[cfg(feature = "cst")]
fn require_cst(format: FormatId, unsupported_msg: &'static str) -> Result<(), Error> {
    if !format.caps().flags.contains(CapFlags::HAS_CST) {
        return Err(Error::msg(
            ErrorKind::UnsupportedFormat,
            Some(format),
            unsupported_msg,
        ));
    }
    if dispatch::cst_driver(format).is_none() {
        return Err(Error::msg(
            ErrorKind::UnsupportedFeature,
            Some(format),
            "CST driver feature not enabled",
        ));
    }
    Ok(())
}

/// Opens a lossless byte-preserving [`EditSession`] for `bytes` in `format`, automatically
/// handling UTF-8, UTF-8 BOM, and UTF-16 LE/BE inputs.
#[cfg(feature = "cst")]
pub fn edit(bytes: &[u8], format: FormatId) -> Result<EditSession, Error> {
    require_cst(format, "no CST")?;
    EditSession::parse_encoded(bytes, None, format).map_err(|e| Error::from(e).tag(format))
}

#[cfg(feature = "cst")]
fn load_diff_value(bytes: &[u8], fmt: FormatId) -> Result<DiffValue, Error> {
    let fl = fmt.caps().flags;
    let ro = ReadOptions::default();
    if fl.contains(CapFlags::READ_TREE) {
        let mut docs = Vec::new();
        for_each_doc_tape::<Error>(bytes, fmt, &ro, |t, _| {
            docs.push(DiffValue::from_tape(t, 0));
            Ok(())
        })?;
        return Ok(if docs.len() == 1 {
            docs.pop().unwrap()
        } else {
            DiffValue::Array(docs)
        });
    }
    #[cfg(feature = "__columnar")]
    if fl.contains(CapFlags::READ_TABLE) {
        let tbl = read_table_batches(bytes, fmt, &ro, &InlineExecutor, &NeverCancel)?;
        return Ok(DiffValue::from_scalar(
            &dispatch::table_batches_to_scalar_list(&tbl.names, &tbl.batches),
        ));
    }
    Err(Error::msg(
        ErrorKind::UnsupportedFormat,
        Some(fmt),
        "diff not supported for format",
    ))
}

/// Computes a semantic structural diff between `old` (in `old_fmt`) and `new` (in `new_fmt`).
///
/// Supports cross-format comparisons, multi-document streams (`ndjson`, `yaml`, `cbor`, `msgpack`,
/// `json-seq`), and columnar tabular formats (`csv`, `tsv`, `parquet`, `arrow`, `xlsx`, `ods`).
#[cfg(feature = "cst")]
pub fn diff_formats(
    old: &[u8],
    old_fmt: FormatId,
    new: &[u8],
    new_fmt: FormatId,
    opts: &DiffOptions<'_>,
) -> Result<DiffResult, Error> {
    let (of, nf) = (old_fmt.caps().flags, new_fmt.caps().flags);
    if of.contains(CapFlags::READ_TREE)
        && nf.contains(CapFlags::READ_TREE)
        && !of.contains(CapFlags::MULTI_DOC)
        && !nf.contains(CapFlags::MULTI_DOC)
    {
        let ro = ReadOptions::default();
        return dispatch::with_doc_tape::<DiffResult, Error>(old, old_fmt, &ro, |a, _| {
            dispatch::with_doc_tape::<DiffResult, Error>(new, new_fmt, &ro, |b, _| {
                Ok(DiffResult {
                    ops: crate::ops::diff::diff_tapes(a, b, opts)?,
                })
            })
        });
    }
    let (a, b) = (
        load_diff_value(old, old_fmt)?,
        load_diff_value(new, new_fmt)?,
    );
    Ok(DiffResult {
        ops: crate::ops::diff::diff_values(&a, &b, opts)?,
    })
}

/// Performs a 3-way semantic merge of `(base, ours, theirs)` in `format`, preserving comments and
/// formatting losslessly for CST-backed formats.
#[cfg(feature = "cst")]
pub fn merge(
    base: &[u8],
    ours: &[u8],
    theirs: &[u8],
    format: FormatId,
    opts: &MergeOptions<'_>,
) -> Result<MergeResult, Error> {
    let fl = format.caps().flags;
    if fl.contains(CapFlags::HAS_CST) {
        require_cst(format, "merge requires CST")?;
        return crate::ops::diff::merge_cst(base, ours, theirs, format, opts)
            .map_err(|e| Error::from(e).tag(format));
    }
    #[cfg(feature = "__columnar")]
    if fl.contains(CapFlags::READ_TREE | CapFlags::WRITE_TREE) {
        let (vb, vo, vt) = (
            load_diff_value(base, format)?,
            load_diff_value(ours, format)?,
            load_diff_value(theirs, format)?,
        );
        let (merged, conflicts) = crate::ops::diff::merge_values(&vb, &vo, &vt, opts)
            .map_err(|e| Error::from(e).tag(format))?;
        if !conflicts.is_empty() {
            return Ok(MergeResult::Conflicts {
                output: Vec::new(),
                conflicts,
            });
        }
        let mut out = Vec::new();
        let werr = |e: WriteError| Error::from(e).tag(format);
        let mut w = make_tree_writer(format, WriteOptions::default()).map_err(werr)?;
        w.write_scalar(&merged.to_scalar(), &mut out)
            .map_err(werr)?;
        w.finish(&mut out).map_err(werr)?;
        return Ok(MergeResult::Clean(out));
    }
    Err(Error::msg(
        ErrorKind::UnsupportedFormat,
        Some(format),
        "merge not supported for format",
    ))
}

/// Applies RFC 6902 [`DiffOp`] patch operations losslessly onto `bytes` in `format`.
#[cfg(feature = "cst")]
pub fn patch(
    bytes: &[u8],
    format: FormatId,
    ops: &[DiffOp],
    opts: EditOptions,
) -> Result<CommitResult, Error> {
    require_cst(format, "patch requires a CST-backed format")?;
    crate::ops::diff::apply_patch_cst(bytes, format, ops, opts)
        .map_err(|e| Error::from(e).tag(format))
}

#[cfg(all(test, feature = "fmt-json", feature = "fmt-csv"))]
mod stream_facade_tests {
    use super::*;

    /// Test reader yielding tiny fixed-size slices to exercise multi-chunk boundary handling.
    struct ChunkedReader<'a> {
        data: &'a [u8],
        step: usize,
    }

    impl ByteRead for ChunkedReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
            let n = buf.len().min(self.step).min(self.data.len());
            buf[..n].copy_from_slice(&self.data[..n]);
            self.data = &self.data[n..];
            Ok(n)
        }
    }

    fn val_chunked(data: &[u8], step: usize, fmt: FormatId, max_bytes: usize) -> Result<(), Error> {
        validate_stream(
            &mut ChunkedReader { data, step },
            fmt,
            &ReadOptions::default(),
            max_bytes,
            &NeverCancel,
        )
    }

    fn conv_chunked(
        data: &[u8],
        step: usize,
        from: FormatId,
        to: FormatId,
        wo: &WriteOptions,
        max_bytes: usize,
    ) -> Vec<u8> {
        let mut out = Vec::new();
        convert_stream(
            &mut ChunkedReader { data, step },
            from,
            &mut out,
            to,
            None,
            wo,
            max_bytes,
            &NeverCancel,
        )
        .unwrap();
        out
    }

    fn fmt_chunked(
        data: &[u8],
        step: usize,
        fmt: FormatId,
        wo: &WriteOptions,
        max_bytes: usize,
    ) -> Vec<u8> {
        conv_chunked(data, step, fmt, fmt, wo, max_bytes)
    }

    #[test]
    fn validate_stream_ndjson_csv_json_and_limits() {
        let mut ndjson = Vec::new();
        for i in 0..40 {
            ndjson.extend_from_slice(
                alloc::format!("{{\"id\":{i},\"name\":\"user_{i}\"}}\n").as_bytes(),
            );
        }
        assert!(ndjson.len() > 512);
        val_chunked(&ndjson, 13, FormatId::Ndjson, 128).unwrap();

        let long_line = b"{\"payload\":\"0123456789abcdef0123456789abcdef\"}\n";
        assert_eq!(
            val_chunked(long_line, 7, FormatId::Ndjson, 16)
                .unwrap_err()
                .kind(),
            ErrorKind::LimitExceeded
        );

        let mut bad_nd = b"{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n".to_vec();
        let bad_off = bad_nd.len();
        bad_nd.extend_from_slice(b"{bad}\n");
        let err = val_chunked(&bad_nd, 5, FormatId::Ndjson, 16).unwrap_err();
        assert_eq!(err.kind(), ErrorKind::Syntax);
        assert!(
            err.offset().is_some_and(|o| o >= bad_off as u64),
            "expected offset >= {bad_off}, got {:?}",
            err.offset()
        );

        let mut csv = b"id,note\n".to_vec();
        for i in 0..25 {
            csv.extend_from_slice(alloc::format!("{i},\"line1\nline2_{i}\"\n").as_bytes());
        }
        assert!(csv.len() > 300);
        val_chunked(&csv, 11, FormatId::Csv, 96).unwrap();

        let json = br#"{"a":1,"b":[1,2,3]}"#;
        val_chunked(json, 4, FormatId::Json, 64).unwrap();
        assert_eq!(
            val_chunked(json, 4, FormatId::Json, 8).unwrap_err().kind(),
            ErrorKind::LimitExceeded
        );

        let mut lz4 = Vec::new();
        crate::io::compress::append_lz4_frame(&ndjson, &mut lz4).unwrap();
        val_chunked(&lz4, 17, FormatId::Ndjson, 128).unwrap();
    }

    #[test]
    fn convert_stream_ndjson_to_csv_and_csv_to_ndjson_chunked() {
        let (mut ndjson, mut expected_csv) = (Vec::new(), b"id,name\n".to_vec());
        for i in 0..30 {
            ndjson
                .extend_from_slice(alloc::format!("{{\"id\":{i},\"name\":\"u{i}\"}}\n").as_bytes());
            expected_csv.extend_from_slice(alloc::format!("{i},u{i}\n").as_bytes());
        }
        assert!(ndjson.len() > 400);

        let def = WriteOptions::default();
        let csv_out = conv_chunked(&ndjson, 19, FormatId::Ndjson, FormatId::Csv, &def, 128);
        assert_eq!(csv_out, expected_csv);
        assert_eq!(
            conv_chunked(&csv_out, 17, FormatId::Csv, FormatId::Ndjson, &def, 128),
            ndjson
        );

        let compact = WriteOptions {
            compact: true,
            ..def
        };
        let arr_out = conv_chunked(
            b"{\"k\":1}\n{\"k\":2}\n{\"k\":3}\n",
            5,
            FormatId::Ndjson,
            FormatId::Json,
            &compact,
            16,
        );
        assert_eq!(arr_out, b"[{\"k\":1},{\"k\":2},{\"k\":3}]\n");
    }

    #[test]
    fn format_stream_json_ndjson_and_std_io_wrappers() {
        let cs = WriteOptions {
            compact: true,
            sort_keys: true,
            ..WriteOptions::default()
        };
        assert_eq!(
            fmt_chunked(
                b"{ \"b\": 2, \"a\": 1 }\n{ \"b\": 4, \"a\": 3 }\n",
                7,
                FormatId::Ndjson,
                &cs,
                64
            ),
            b"{\"a\":1,\"b\":2}\n{\"a\":3,\"b\":4}\n"
        );
        assert_eq!(
            fmt_chunked(br#"{"b":2,"a":1}"#, 3, FormatId::Json, &cs, 64),
            b"{\"a\":1,\"b\":2}\n"
        );

        #[cfg(feature = "std")]
        {
            let csv = b"x,y\n1,hi\n2,ok\n";
            validate_stream(
                &mut crate::host::StdRead::new(&csv[..]),
                FormatId::Csv,
                &ReadOptions::default(),
                64,
                &NeverCancel,
            )
            .unwrap();
            let mut nd = Vec::new();
            convert_stream(
                &mut crate::host::StdRead::new(&csv[..]),
                FormatId::Csv,
                &mut crate::host::StdWrite::new(&mut nd),
                FormatId::Ndjson,
                None,
                &WriteOptions::default(),
                64,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(nd, b"{\"x\":1,\"y\":\"hi\"}\n{\"x\":2,\"y\":\"ok\"}\n");

            let mut formatted = Vec::new();
            convert_stream(
                &mut crate::host::StdRead::new(&br#"{"z":9,"a":1}"#[..]),
                FormatId::Json,
                &mut crate::host::StdWrite::new(&mut formatted),
                FormatId::Json,
                None,
                &cs,
                64,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(formatted, b"{\"a\":1,\"z\":9}\n");
        }
    }
}

#[cfg(all(
    test,
    feature = "fmt-json",
    feature = "fmt-csv",
    feature = "fmt-yaml",
    feature = "fmt-config",
    feature = "fmt-binary",
    feature = "fmt-parquet",
    feature = "fmt-arrow",
    feature = "fmt-sheet",
    feature = "cst",
    feature = "query-core"
))]
mod tests {
    use super::*;
    use alloc::vec;

    fn val(data: &[u8], fmt: FormatId) -> Result<(), Error> {
        validate(
            data,
            fmt,
            &ReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
    }

    fn conv_opts(
        data: &[u8],
        from: FormatId,
        to: FormatId,
        wo: &WriteOptions,
    ) -> Result<Vec<u8>, Error> {
        convert(data, from, to, None, wo, &InlineExecutor, &NeverCancel).map(|(b, _)| b)
    }

    fn conv(data: &[u8], from: FormatId, to: FormatId) -> Vec<u8> {
        conv_opts(data, from, to, &WriteOptions::default()).unwrap()
    }

    #[test]
    fn facade_sniff_validate_convert_diff_edit() {
        let json = br#"{"name":"ada","score":42}"#;
        assert_eq!(sniff(json).format, Some(FormatId::Json));
        val(json, FormatId::Json).unwrap();

        let toml = conv(json, FormatId::Json, FormatId::Toml);
        val(&toml, FormatId::Toml).unwrap();
        let mp = conv(
            &conv(&toml, FormatId::Toml, FormatId::Cbor),
            FormatId::Cbor,
            FormatId::MsgPack,
        );
        let back = conv_opts(
            &mp,
            FormatId::MsgPack,
            FormatId::Json,
            &WriteOptions {
                compact: true,
                sort_keys: true,
                ..WriteOptions::default()
            },
        )
        .unwrap();
        assert_eq!(back, b"{\"name\":\"ada\",\"score\":42}\n");

        let ndjson = b"{\"k\":1}\n{\"k\":2}\n{\"k\":3}\n";
        let mp_seq = conv(
            &conv(ndjson, FormatId::Ndjson, FormatId::Cbor),
            FormatId::Cbor,
            FormatId::MsgPack,
        );
        assert_eq!(conv(&mp_seq, FormatId::MsgPack, FormatId::Ndjson), ndjson);
        val(
            &conv(ndjson, FormatId::Ndjson, FormatId::Parquet),
            FormatId::Parquet,
        )
        .unwrap();

        let csv = b"id,name\n1,alice\n2,bob\n";
        let arrow = conv(
            &conv(csv, FormatId::Csv, FormatId::Parquet),
            FormatId::Parquet,
            FormatId::ArrowIpc,
        );
        assert_eq!(
            conv(
                &conv(&arrow, FormatId::ArrowIpc, FormatId::Xlsx),
                FormatId::Xlsx,
                FormatId::Csv
            ),
            csv
        );

        // Arrow -> Arrow convert & convert_stream must preserve named timestamp timezones.
        {
            use crate::formats::arrow::{
                ArrowBatchWriter, ArrowFormat, ArrowType, ArrowWriteOptions, read_arrow_file,
                read_arrow_stream,
            };
            use crate::model::columnar::{
                ColumnData, ColumnVector, LogicalType, TimeUnit, TimezoneTable, VectorBatch,
            };
            use crate::model::write::FormatBatchWriter;

            let mut tzs = TimezoneTable::new();
            let ny_id = tzs.try_intern(Some("America/New_York")).unwrap();
            let ts_ty = LogicalType::Timestamp64 {
                unit: TimeUnit::Microsecond,
                tz_id: ny_id,
            };
            let batch = VectorBatch::dense(
                alloc::vec![ColumnVector::new(
                    ts_ty.clone(),
                    ColumnData::FlatI64(alloc::vec![1_700_000_000_000_000]),
                )],
                1,
                0,
            );
            let mut file_bytes = Vec::new();
            let mut fw = ArrowBatchWriter::new(ArrowWriteOptions {
                format: ArrowFormat::File,
                timezones: tzs.clone(),
                ..ArrowWriteOptions::default()
            });
            fw.begin(&["ts"], core::slice::from_ref(&ts_ty), &mut file_bytes)
                .unwrap();
            fw.write_batch(&batch, &mut file_bytes).unwrap();
            fw.finish(&mut file_bytes).unwrap();

            let conv_file = conv(&file_bytes, FormatId::ArrowIpc, FormatId::ArrowIpc);
            let (out_sh, _) = read_arrow_file(
                alloc::sync::Arc::new(crate::host::OwnedReadAt::from_vec(conv_file)),
                Default::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(
                out_sh.fields[0].data_type,
                ArrowType::Timestamp {
                    unit: TimeUnit::Microsecond,
                    timezone: Some(alloc::string::String::from("America/New_York")),
                }
            );

            let mut stream_bytes = Vec::new();
            let mut sw = ArrowBatchWriter::new(ArrowWriteOptions {
                format: ArrowFormat::Stream,
                timezones: tzs,
                ..ArrowWriteOptions::default()
            });
            sw.begin(&["ts"], core::slice::from_ref(&ts_ty), &mut stream_bytes)
                .unwrap();
            sw.write_batch(&batch, &mut stream_bytes).unwrap();
            sw.finish(&mut stream_bytes).unwrap();

            let mut stream_out = Vec::new();
            convert_stream(
                &mut stream_bytes.as_slice(),
                FormatId::ArrowIpc,
                &mut stream_out,
                FormatId::ArrowIpc,
                None,
                &WriteOptions {
                    framing: Some(RecordFraming::Newline),
                    ..WriteOptions::default()
                },
                usize::MAX,
                &NeverCancel,
            )
            .unwrap();
            let (stream_sh, _) =
                read_arrow_stream(stream_out.as_slice(), Default::default()).unwrap();
            assert_eq!(
                stream_sh.fields[0].data_type,
                ArrowType::Timestamp {
                    unit: TimeUnit::Microsecond,
                    timezone: Some(alloc::string::String::from("America/New_York")),
                }
            );
        }

        val(
            &conv(
                br#"[{"id":1,"name":"alice"},{"id":2,"name":"bob"}]"#,
                FormatId::Json,
                FormatId::Parquet,
            ),
            FormatId::Parquet,
        )
        .unwrap();
        assert_eq!(
            conv(
                &conv(csv, FormatId::Csv, FormatId::Cbor),
                FormatId::Cbor,
                FormatId::Ndjson
            ),
            b"{\"id\":1,\"name\":\"alice\"}\n{\"id\":2,\"name\":\"bob\"}\n"
        );

        let d = diff_formats(
            br#"{"a":1,"b":2}"#,
            FormatId::Json,
            br#"{"a":1,"b":3}"#,
            FormatId::Json,
            &DiffOptions::default(),
        )
        .unwrap();
        assert!(d.len() == 1 && d.to_json_patch().unwrap().contains("\"replace\""));

        let mut sess = edit(br#"{"a": 1}"#, FormatId::Json).unwrap();
        sess.set(EditTarget::Path(&[EditStep::Key("a")]), ValueSpec::Int(9))
            .unwrap();
        assert_eq!(
            sess.commit(EditOptions::default()).unwrap().bytes,
            br#"{"a": 9}"#
        );

        let err = val(b"{bad", FormatId::Json).unwrap_err();
        assert_eq!(
            (err.kind(), err.format()),
            (ErrorKind::Syntax, Some(FormatId::Json))
        );
        assert!(err.offset().is_some() && core::error::Error::source(&err).is_some());
    }

    #[test]
    fn facade_diff_formats_merge_patch_and_csv_error_offset() {
        let def_d = DiffOptions::default();
        let d_jy = diff_formats(
            br#"{"a":1,"b":"hi"}"#,
            FormatId::Json,
            b"a: 1\nb: bye\n",
            FormatId::Yaml,
            &def_d,
        )
        .unwrap();
        assert!(d_jy.len() == 1 && d_jy.to_json_patch().unwrap().contains("\"replace\""));
        assert!(
            diff_formats(
                br#"{"k":10}"#,
                FormatId::Json,
                b"k = 10\n",
                FormatId::Toml,
                &def_d
            )
            .unwrap()
            .is_empty()
        );
        assert_eq!(
            diff_formats(
                b"{\"id\":1}\n{\"id\":2}\n",
                FormatId::Ndjson,
                b"{\"id\":1}\n{\"id\":3}\n",
                FormatId::Ndjson,
                &def_d
            )
            .unwrap()
            .len(),
            1
        );
        assert_eq!(
            diff_formats(
                b"id,name\n1,ada\n",
                FormatId::Csv,
                b"id,name\n1,grace\n",
                FormatId::Csv,
                &def_d
            )
            .unwrap()
            .len(),
            1
        );

        let base = b"// cfg\n{\n  \"a\": 1,\n  \"b\": 2\n}\n";
        let MergeResult::Clean(mbytes) = merge(
            base,
            b"// cfg\n{\n  \"a\": 10,\n  \"b\": 2\n}\n",
            b"// cfg\n{\n  \"a\": 1,\n  \"b\": 20\n}\n",
            FormatId::Jsonc,
            &MergeOptions::default(),
        )
        .unwrap() else {
            panic!("expected clean merge");
        };
        let ms = core::str::from_utf8(&mbytes).unwrap();
        assert!(
            ms.contains("// cfg") && ms.contains("\"a\": 10") && ms.contains("\"b\": 20"),
            "{ms}"
        );

        let ops = vec![DiffOp::Replace {
            path: "/b".into(),
            old_value: None,
            value: DiffValue::Int(99),
        }];
        let patched = patch(base, FormatId::Jsonc, &ops, EditOptions::default()).unwrap();
        let ps = core::str::from_utf8(&patched.bytes).unwrap();
        assert!(ps.contains("// cfg") && ps.contains("\"b\": 99"), "{ps}");

        assert_eq!(
            Error::from(PatchError::DepthExceeded).kind(),
            ErrorKind::LimitExceeded
        );
        assert_eq!(
            Error::from(MergeError::DepthExceeded).kind(),
            ErrorKind::LimitExceeded
        );

        let csv_err = val(b"a,b\n\"unclosed,1\n", FormatId::Csv).unwrap_err();
        assert_eq!(
            (csv_err.kind(), csv_err.format(), csv_err.offset()),
            (ErrorKind::Syntax, Some(FormatId::Csv), Some(4))
        );
    }

    #[test]
    fn facade_convert_multidoc_to_json_array_and_jsonc_comment_preserve() {
        let compact = WriteOptions {
            compact: true,
            ..WriteOptions::default()
        };
        let ndjson = b"{\"k\":1}\n{\"k\":2}\n{\"k\":3}\n";
        for (src, fmt, want) in [
            (
                ndjson.as_slice(),
                FormatId::Ndjson,
                b"[{\"k\":1},{\"k\":2},{\"k\":3}]\n".as_slice(),
            ),
            (
                b"---\na: 1\n---\na: 2\n",
                FormatId::Yaml,
                b"[{\"a\":1},{\"a\":2}]\n",
            ),
            (
                b"  \n\x1e{\"n\":1}\n\x1e{\"n\":2}\n",
                FormatId::Rfc7464,
                b"[{\"n\":1},{\"n\":2}]\n",
            ),
        ] {
            assert_eq!(conv_opts(src, fmt, FormatId::Json, &compact).unwrap(), want);
        }

        let pretty = conv(ndjson, FormatId::Ndjson, FormatId::Json);
        val(&pretty, FormatId::Json).unwrap();
        assert!(pretty.starts_with(b"[\n  {\n"));

        let jc_fmt = conv(
            b"// header\n{\"a\": 1, /* mid */ \"b\": 2}\n",
            FormatId::Jsonc,
            FormatId::Jsonc,
        );
        let jc_s = core::str::from_utf8(&jc_fmt).unwrap();
        assert!(
            jc_s.contains("// header") && jc_s.contains("/* mid */"),
            "{jc_s}"
        );
        val(&jc_fmt, FormatId::Jsonc).unwrap();

        let j5_fmt = conv(
            b"// cfg\n{a: 'hi', b: 0x10,}\n",
            FormatId::Json5,
            FormatId::Json5,
        );
        let j5_s = core::str::from_utf8(&j5_fmt).unwrap();
        assert!(j5_s.contains("// cfg") && j5_s.contains("'hi'"), "{j5_s}");
        val(&j5_fmt, FormatId::Json5).unwrap();
    }

    #[test]
    fn facade_symmetry_validate_options_edit_encoded_strict_facts_and_dotenv_expand() {
        let deep_yaml = b"a:\n  b:\n    c: 1\n";
        validate(
            deep_yaml,
            FormatId::Yaml,
            &ReadOptions {
                max_depth: Some(3),
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert!(
            validate(
                deep_yaml,
                FormatId::Yaml,
                &ReadOptions {
                    max_depth: Some(2),
                    ..Default::default()
                },
                &InlineExecutor,
                &NeverCancel,
            )
            .is_err()
        );

        let mut s_bom = edit(b"\xEF\xBB\xBF{\"a\": 1}", FormatId::Json).unwrap();
        s_bom
            .set(EditTarget::Path(&[EditStep::Key("a")]), ValueSpec::Int(2))
            .unwrap();
        let res_bom = s_bom.commit(EditOptions::default()).unwrap();
        assert_eq!(
            (
                res_bom.bytes.as_slice(),
                res_bom.render_original_encoding().as_slice()
            ),
            (
                b"{\"a\": 2}".as_slice(),
                b"\xEF\xBB\xBF{\"a\": 2}".as_slice()
            )
        );

        let enc = crate::model::cst::source::SourceEncoding::Utf16Le { has_bom: true };
        let utf16 = crate::model::cst::source::SourceBuf::encode_from_utf8(b"a: 1\n", enc).unwrap();
        let mut s16 = edit(&utf16, FormatId::Yaml).unwrap();
        s16.set(EditTarget::Path(&[EditStep::Key("a")]), ValueSpec::Int(7))
            .unwrap();
        let res16 = s16.commit(EditOptions::default()).unwrap();
        assert_eq!(res16.bytes, b"a: 7\n");
        assert!(res16.render_original_encoding().starts_with(&[0xFF, 0xFE]));

        let refuse = WriteOptions {
            facts_policy: FactsPolicy::Refuse,
            ..Default::default()
        };
        let err =
            conv_opts(b"# hello\na: 1\n", FormatId::Yaml, FormatId::Json, &refuse).unwrap_err();
        assert!(err.message().contains("comment"), "{}", err.message());

        let (env_json, _) = convert(
            b"BASE=/opt\nDIR=$BASE/bin\n",
            FormatId::Dotenv,
            FormatId::Json,
            Some(&ReadOptions {
                dotenv_expand: true,
                ..Default::default()
            }),
            &WriteOptions {
                compact: true,
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(env_json, b"{\"BASE\":\"/opt\",\"DIR\":\"/opt/bin\"}\n");

        let _sv: ScalarValue = ScalarValue::Int64(1);
        fn _assert_table_source<T: TableSource + ?Sized>() {}
        _assert_table_source::<dyn TableSource>();
    }
}

#[cfg(test)]
mod error_conversion_tests {
    use super::*;
    use core::error::Error as _;

    fn check<E>(err: E, kind: ErrorKind) -> Error
    where
        E: core::error::Error + Send + Sync + 'static,
        Error: From<E>,
    {
        let shown = alloc::format!("{err}");
        let out = Error::from(err);
        assert_eq!((out.kind(), out.message()), (kind, shown.as_str()));
        let src = out.source().expect("source preserved");
        assert_eq!(alloc::format!("{src}"), shown);
        assert!(src.downcast_ref::<E>().is_some());
        out
    }

    #[test]
    fn io_and_write_errors_convert() {
        check(IoError::OutOfMemory, ErrorKind::LimitExceeded);
        check(WriteError::BadOption("x"), ErrorKind::InvalidOption);
    }

    #[cfg(feature = "cst")]
    #[test]
    fn edit_error_converts() {
        check(EditError::SyntaxError, ErrorKind::Syntax);
        check(EditError::InvalidTarget, ErrorKind::Edit);
    }

    #[cfg(feature = "fmt-sty")]
    #[test]
    fn sty_error_converts() {
        use crate::formats::sty::StyError;
        let e = check(StyError::ChecksumMismatch("page"), ErrorKind::Syntax);
        assert!(
            e.format() == Some(FormatId::Sty) && alloc::format!("{e}").starts_with("sty error: ")
        );
        check(StyError::OutOfMemory, ErrorKind::LimitExceeded);
        check(StyError::InvalidArgument("x"), ErrorKind::InvalidOption);
        check(
            StyError::UnsupportedCapability("x"),
            ErrorKind::UnsupportedFormat,
        );
        check(StyError::Cancelled, ErrorKind::Cancelled);
    }

    #[cfg(feature = "dbsty")]
    #[test]
    fn db_and_tx_errors_convert() {
        use crate::formats::sty::StyError;
        use crate::ops::store::{DbError, TxError};
        check(DbError::Locked, ErrorKind::Storage);
        check(DbError::CorruptManifest("x"), ErrorKind::Syntax);
        check(
            DbError::Sty(StyError::OutOfMemory),
            ErrorKind::LimitExceeded,
        );
        check(DbError::InvalidArgument("x"), ErrorKind::InvalidOption);
        check(TxError::WriteConflict, ErrorKind::Storage);
        check(TxError::IoPoisoned, ErrorKind::Io);
        check(
            TxError::Db(DbError::SchemaMismatch("x".into())),
            ErrorKind::TypeMismatch,
        );
    }

    #[cfg(feature = "schema-validate")]
    #[test]
    fn schema_error_converts() {
        use crate::ops::schema::{SchemaDialect, SchemaError};
        let syntax = SchemaError::Syntax {
            dialect: SchemaDialect::JsonDraft202012,
            offset: 7,
            message: "bad".into(),
        };
        assert_eq!(check(syntax, ErrorKind::Syntax).offset(), Some(7));
        assert_eq!(
            check(
                SchemaError::UnresolvedRef { uri: "#/x".into() },
                ErrorKind::Schema
            )
            .offset(),
            None
        );
        check(SchemaError::OutOfMemory, ErrorKind::LimitExceeded);
    }

    #[cfg(feature = "serde")]
    #[test]
    fn bridge_error_converts() {
        use crate::model::{ParseError, ParseErrorKind};
        use crate::serde_bridge::BridgeError;
        let parse = BridgeError::from_parse(ParseError {
            offset: 3,
            kind: ParseErrorKind::UnexpectedByte,
        });
        assert_eq!(check(parse, ErrorKind::Syntax).offset(), Some(3));
        check(
            BridgeError::custom_msg("invalid type"),
            ErrorKind::TypeMismatch,
        );
    }

    #[cfg(all(feature = "derive", feature = "fmt-json"))]
    #[test]
    fn derive_enum_validation_tuple_redact_bare_default_crate_path_and_flat_deny_unknown() {
        use crate::formats::json::{from_json_slice, to_json_vec};
        use crate::model::typed_model::{DumpOptions, SturyModel, tape_node_to_compact_json};
        use stury_derive::{SturyDecode, SturyEncode, SturyModel};

        #[derive(Debug, PartialEq, SturyDecode, SturyEncode, SturyModel)]
        #[stury(crate = "crate")]
        enum Action {
            Named {
                #[stury(min_length = 3, pattern = "^::stury::[a-z]+$")]
                #[stury(rename = "::stury::key")]
                key: String,
            },
            Range(#[stury(minimum = 10)] i32),
        }
        let ok_a = Action::Named {
            key: String::from("::stury::abc"),
        };
        assert!(ok_a.validate_model().is_ok());
        assert!(
            String::from_utf8(to_json_vec(&ok_a))
                .unwrap()
                .contains("\"::stury::key\"")
        );
        assert!(
            Action::Named {
                key: String::from("x")
            }
            .validate_model()
            .is_err()
        );
        assert!(
            Action::Range(5).validate_model().is_err()
                && Action::Range(15).validate_model().is_ok()
        );

        #[derive(Debug, PartialEq, SturyEncode, SturyModel)]
        #[stury(crate = "crate")]
        struct PairSecret(String, #[stury(redact)] String);
        let ps = PairSecret(String::from("pub"), String::from("topsecret"));
        assert_eq!(
            tape_node_to_compact_json(&ps.to_dump_tape(&DumpOptions::default()).unwrap(), 0),
            r#"["pub","[REDACTED]"]"#
        );

        #[derive(Debug, PartialEq, SturyEncode)]
        #[stury(crate = "crate")]
        struct CustomPort(u16);
        impl Default for CustomPort {
            fn default() -> Self {
                Self(8080)
            }
        }
        #[derive(Debug, PartialEq, SturyEncode, SturyModel)]
        #[stury(crate = "crate")]
        struct ServerCfg {
            name: String,
            #[stury(default)]
            port: CustomPort,
        }
        let cfg = ServerCfg {
            name: String::from("api"),
            port: CustomPort(8080),
        };
        let opts = DumpOptions {
            exclude_defaults: true,
            ..DumpOptions::default()
        };
        assert_eq!(
            tape_node_to_compact_json(&cfg.to_dump_tape(&opts).unwrap(), 0),
            r#"{"name":"api"}"#
        );

        #[derive(Debug, PartialEq, SturyDecode)]
        #[stury(crate = "crate", deny_unknown_fields)]
        struct StrictInner {
            x: i32,
        }
        #[derive(Debug, PartialEq, SturyDecode)]
        #[stury(crate = "crate", tag = "type")]
        enum LooseOuter {
            A(StrictInner),
        }
        assert!(
            from_json_slice::<LooseOuter>(
                br#"{"type":"A","x":1}"#,
                crate::formats::json::ParseOptions::default()
            )
            .is_ok()
        );
        assert!(
            from_json_slice::<LooseOuter>(
                br#"{"x":1,"type":"A"}"#,
                crate::formats::json::ParseOptions::default()
            )
            .is_ok()
        );
        assert!(
            from_json_slice::<LooseOuter>(
                br#"{"type":"A","x":1,"extra":2}"#,
                crate::formats::json::ParseOptions::default()
            )
            .is_err()
        );
        assert!(
            from_json_slice::<LooseOuter>(
                br#"{"x":1,"type":"A","extra":2}"#,
                crate::formats::json::ParseOptions::default()
            )
            .is_err()
        );
    }
}
