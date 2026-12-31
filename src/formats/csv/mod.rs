//! Parallel SIMD RFC 4180 CSV/TSV reader with schema sniffing, projection, and filter pushdown.
//!
//! Built on stateless 64-byte SIMD structural kernels (`crate::kern::csv`) and Arrow-compatible
//! [`crate::model::columnar::VectorBatch`]es, with zero external dependencies and full
//! `no_std + alloc` / WebAssembly / Miri compatibility.

mod decode;
mod reader;
mod scan;
mod sniffer;
/// Streaming RFC 4180 CSV/TSV batch writer.
#[doc(hidden)]
pub mod write;

use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::host::IoError;
use crate::model::columnar::LogicalType;

#[doc(hidden)]
pub use reader::{CsvMorsel, CsvReadAtMorsel, CsvReadAtWorkerState, CsvWorkerState};
pub use reader::{
    CsvReadAtSource, CsvSource, read_csv_batches, read_csv_batches_with_schema,
    read_csv_read_at_batches,
};
pub use sniffer::{sniff_csv, sniff_csv_read_at};
pub use write::CsvBatchWriter;

/// Validates raw CSV/TSV bytes using default [`CsvOptions`].
pub fn validate(src: &[u8]) -> Result<(), CsvError> {
    validate_with_options(
        src,
        CsvOptions::default(),
        &crate::host::InlineExecutor,
        &crate::host::NeverCancel,
    )
}

/// Validates RFC 4180 CSV/TSV bytes (UTF-8, dialect, quoting, and strict column-count check)
/// without allocating or decoding `VectorBatch` columns.
pub fn validate_with_options(
    src: &[u8],
    opts: CsvOptions,
    exec: &dyn crate::host::Executor,
    cancel: &dyn crate::host::CancelToken,
) -> Result<(), CsvError> {
    if cancel.is_cancelled() {
        return Err(CsvError::Cancelled);
    }
    if !crate::kern::utf8::validate_utf8(src) {
        let offset = core::str::from_utf8(src).map_or_else(|e| e.valid_up_to(), |_| 0);
        return Err(CsvError::InvalidUtf8 { offset });
    }
    let sniff_opts = CsvOptions {
        all_strings: true,
        ..opts
    };
    let schema = sniff_csv(src, &sniff_opts)?;
    let expected = schema.columns.len();
    let data = &src[schema.data_start..];
    if expected == 0 || data.is_empty() {
        return Ok(());
    }
    if sniff_opts.comment.is_none()
        && data.len() <= crate::model::MAX_SCALAR_LEN
        && memchr::memchr(schema.quote, data).is_none()
    {
        if !sniff_opts.reject_errors {
            return Ok(());
        }
        return validate_quote_free_rows(
            data,
            schema.data_start,
            schema.delimiter,
            expected,
            cancel,
        );
    }
    read_csv_batches_with_schema(src, schema, sniff_opts, Some(&[]), Vec::new(), exec, cancel)
        .map(|_| ())
}

fn validate_quote_free_rows(
    data: &[u8],
    base_off: usize,
    delim: u8,
    expected: usize,
    cancel: &dyn crate::host::CancelToken,
) -> Result<(), CsvError> {
    let tier = crate::kern::ClampedTier::detect();
    let mut off = 0usize;
    let mut row_start = 0usize;
    let mut delims = 0usize;
    while off < data.len() {
        if (off & 0xFFFF) == 0 && cancel.is_cancelled() {
            return Err(CsvError::Cancelled);
        }
        let masks = crate::kern::csv::scan_csv_block_quote_free_clamped(data, off, delim, tier);
        let mut nl = masks.nl;
        if nl == 0 {
            delims += masks.delim.count_ones() as usize;
        } else {
            let mut prev_bit = 0u32;
            while nl != 0 {
                let b = nl.trailing_zeros();
                let seg_mask = ((1u64 << b) - 1) & !((1u64 << prev_bit) - 1);
                let found = delims + (masks.delim & seg_mask).count_ones() as usize + 1;
                if found != expected {
                    return Err(CsvError::ColumnCountMismatch {
                        offset: base_off + row_start,
                        expected,
                        found,
                    });
                }
                row_start = off + b as usize + 1;
                delims = 0;
                prev_bit = b + 1;
                nl &= nl - 1;
            }
            if prev_bit < 64 {
                delims = (masks.delim & !((1u64 << prev_bit) - 1)).count_ones() as usize;
            }
        }
        off += 64;
    }
    if row_start < data.len() {
        let found = delims + 1;
        if found != expected {
            return Err(CsvError::ColumnCountMismatch {
                offset: base_off + row_start,
                expected,
                found,
            });
        }
    }
    Ok(())
}

/// Default parallel morsel chunk size (`2 MiB`).
#[doc(hidden)]
pub const DEFAULT_CHUNK_SIZE: usize = 2 << 20;

/// Maximum number of columns accepted during CSV sniffing and scanning.
pub(crate) const MAX_CSV_COLUMNS: usize = 16_384;

/// Validates that a CSV `(delimiter, quote)` pair is distinct and neither is a line break.
#[inline]
pub(crate) fn validate_csv_dialect(delimiter: u8, quote: u8) -> Result<(), CsvError> {
    if delimiter == quote || matches!(delimiter, b'\n' | b'\r') || matches!(quote, b'\n' | b'\r') {
        return Err(CsvError::Io(IoError::InvalidInput));
    }
    Ok(())
}

/// Configuration options for CSV/TSV sniffing and parallel scanning.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CsvOptions {
    /// Column delimiter byte (`None` auto-sniffs from `,`, `\t`, `;`, `|`).
    pub delimiter: Option<u8>,
    /// Field quote byte (default: `b'"'`).
    pub quote: u8,
    /// Whether the first row is a header (`None` auto-sniffs).
    pub has_header: Option<bool>,
    /// Strict RFC 4180 validation: `true` rejects malformed quotes, ragged rows, invalid UTF-8,
    /// and type parse errors; `false` coerces bad cells to `NULL` and pads/truncates ragged rows.
    pub reject_errors: bool,
    /// Target byte size per parallel morsel chunk (default: `2 << 20` = 2 MiB).
    pub chunk_size: usize,
    /// Disable automatic type inference and treat every column as `Utf8` strings (default: `false`).
    pub all_strings: bool,
    /// Optional single-byte line-comment prefix (e.g. `Some(b'#')`) skipped during sniffing
    /// (default: `None`, zero cost on the SIMD scan path).
    pub comment: Option<u8>,
}

impl Default for CsvOptions {
    #[inline]
    fn default() -> Self {
        Self {
            delimiter: None,
            quote: b'"',
            has_header: None,
            reject_errors: true,
            chunk_size: DEFAULT_CHUNK_SIZE,
            all_strings: false,
            comment: None,
        }
    }
}

/// Column name and logical type metadata in a [`CsvSchema`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CsvColumn {
    /// Column header name (or synthesized `column0`, `column1`, ... when headerless).
    pub name: String,
    /// Logical columnar type.
    pub logical_type: LogicalType,
}

/// Resolved CSV/TSV dialect and column schema produced by [`sniff_csv`] or provided explicitly.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CsvSchema {
    /// Ordered column definitions.
    pub columns: Vec<CsvColumn>,
    /// Resolved field delimiter byte.
    pub delimiter: u8,
    /// Resolved quote byte.
    pub quote: u8,
    /// `true` if row 0 was consumed as a header row.
    pub has_header: bool,
    /// Byte offset in `src` where data rows start (immediately after BOM and optional header line).
    pub data_start: usize,
}

/// Error returned by CSV sniffing or scanning.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum CsvError {
    /// Input reached EOF inside an unclosed quoted field.
    UnclosedQuote {
        /// Byte offset of the unclosed field.
        offset: usize,
    },
    /// Unexpected quote or trailing characters outside RFC 4180 framing.
    MalformedQuote {
        /// Byte offset of the malformed quote or field.
        offset: usize,
    },
    /// A row had a different number of columns than the schema.
    ColumnCountMismatch {
        /// Byte offset of the row start.
        offset: usize,
        /// Expected column count from the schema.
        expected: usize,
        /// Actual field count found in the row.
        found: usize,
    },
    /// A non-empty cell could not be parsed as the column's [`LogicalType`].
    TypeParseError {
        /// Byte offset of the cell.
        offset: usize,
        /// Zero-based schema column index.
        column: usize,
        /// Expected logical type.
        expected: LogicalType,
    },
    /// Invalid UTF-8 bytes in a header or `Utf8` column.
    InvalidUtf8 {
        /// Byte offset of the invalid field.
        offset: usize,
    },
    /// Projection or predicate referenced a column index out of bounds.
    InvalidColumnIndex {
        /// Out-of-bounds index.
        index: usize,
        /// Available column count.
        num_columns: usize,
    },
    /// Field or decode buffer exceeded Arrow's 2 GiB - 1 (`i32::MAX`) limit.
    ScalarTooLarge {
        /// Byte offset of the oversized field.
        offset: usize,
    },
    /// Underlying [`crate::host::ReadAt`] I/O failure.
    Io(IoError),
    /// Allocation failed or exceeded the configured [`crate::model::columnar::BudgetAccount`].
    OutOfMemory,
    /// Scan was cancelled via [`crate::host::CancelToken`].
    Cancelled,
}

impl CsvError {
    #[inline]
    pub(crate) fn add_offset(self, base: usize) -> Self {
        if base == 0 {
            return self;
        }
        match self {
            Self::UnclosedQuote { offset } => Self::UnclosedQuote {
                offset: offset.saturating_add(base),
            },
            Self::MalformedQuote { offset } => Self::MalformedQuote {
                offset: offset.saturating_add(base),
            },
            Self::ColumnCountMismatch {
                offset,
                expected,
                found,
            } => Self::ColumnCountMismatch {
                offset: offset.saturating_add(base),
                expected,
                found,
            },
            Self::TypeParseError {
                offset,
                column,
                expected,
            } => Self::TypeParseError {
                offset: offset.saturating_add(base),
                column,
                expected,
            },
            Self::InvalidUtf8 { offset } => Self::InvalidUtf8 {
                offset: offset.saturating_add(base),
            },
            Self::ScalarTooLarge { offset } => Self::ScalarTooLarge {
                offset: offset.saturating_add(base),
            },
            other => other,
        }
    }
}

impl From<IoError> for CsvError {
    #[inline]
    fn from(err: IoError) -> Self {
        match err {
            IoError::OutOfMemory => Self::OutOfMemory,
            other => Self::Io(other),
        }
    }
}

fn fmt_logical_type_name(f: &mut fmt::Formatter<'_>, ty: &LogicalType) -> fmt::Result {
    match ty.unwrap_dict() {
        LogicalType::Null => f.write_str("null"),
        LogicalType::Bool => f.write_str("boolean"),
        LogicalType::Int32 | LogicalType::Int64 => f.write_str("integer"),
        LogicalType::UInt64 => f.write_str("unsigned integer"),
        LogicalType::Float64 => f.write_str("float"),
        LogicalType::Decimal { precision, scale } => write!(f, "decimal({precision}, {scale})"),
        LogicalType::Date32 => f.write_str("date"),
        LogicalType::Timestamp64 { .. } => f.write_str("timestamp"),
        LogicalType::Utf8 => f.write_str("string"),
        LogicalType::Binary => f.write_str("binary"),
        LogicalType::Variant => f.write_str("variant"),
        LogicalType::Struct(_) => f.write_str("struct"),
        LogicalType::List(_) => f.write_str("list"),
        LogicalType::Dict { .. } => unreachable!("unwrap_dict strips Dict"),
    }
}

impl fmt::Display for CsvError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnclosedQuote { offset } => {
                write!(f, "unclosed quoted CSV field at byte offset {offset}")
            }
            Self::MalformedQuote { offset } => {
                write!(f, "malformed CSV quote at byte offset {offset}")
            }
            Self::ColumnCountMismatch {
                offset,
                expected,
                found,
            } => write!(
                f,
                "CSV row at byte offset {offset} has {found} columns, expected {expected}"
            ),
            Self::TypeParseError {
                offset,
                column,
                expected,
            } => {
                write!(
                    f,
                    "CSV cell at byte offset {offset} (column {column}) failed to parse as "
                )?;
                fmt_logical_type_name(f, expected)
            }
            Self::InvalidUtf8 { offset } => {
                write!(f, "invalid UTF-8 in CSV field at byte offset {offset}")
            }
            Self::InvalidColumnIndex { index, num_columns } => write!(
                f,
                "CSV column index {index} out of bounds for {num_columns} columns"
            ),
            Self::ScalarTooLarge { offset } => {
                write!(f, "CSV field at byte offset {offset} exceeds 2 GiB limit")
            }
            Self::Io(e) => write!(f, "CSV I/O error: {e}"),
            Self::OutOfMemory => f.write_str("CSV memory budget exceeded"),
            Self::Cancelled => f.write_str("CSV scan cancelled"),
        }
    }
}

impl core::error::Error for CsvError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<CsvError> for crate::model::SourceError {
    fn from(err: CsvError) -> Self {
        use crate::model::SourceErrorKind;
        let kind = match &err {
            CsvError::Cancelled => SourceErrorKind::Cancelled,
            CsvError::OutOfMemory => SourceErrorKind::OutOfMemory,
            CsvError::Io(e) => SourceErrorKind::Io(*e),
            CsvError::InvalidColumnIndex { .. } => SourceErrorKind::InvalidArgument,
            CsvError::TypeParseError { .. } => SourceErrorKind::TypeMismatch,
            CsvError::UnclosedQuote { .. }
            | CsvError::MalformedQuote { .. }
            | CsvError::ColumnCountMismatch { .. }
            | CsvError::InvalidUtf8 { .. }
            | CsvError::ScalarTooLarge { .. } => SourceErrorKind::Corrupt,
        };
        Self::new("csv", kind, alloc::format!("{err}"))
    }
}

crate::model::columnar::impl_format_morsel_source!(
    CsvSource<'src>, 'src, CsvMorsel, CsvWorkerState,
    |s, m, st, o, c| {
        if c.is_cancelled() { return Err(CsvError::Cancelled.into()); }
        CsvSource::next_batch(s, m, st, o).map_err(Into::into)
    };
    lt = 'src
);
impl crate::model::columnar::MorselSource<'static> for CsvReadAtSource {
    type Morsel = CsvReadAtMorsel;
    type WorkerState = CsvReadAtWorkerState;

    #[inline]
    fn schema(&self) -> &[crate::model::columnar::LogicalType] {
        self.projected_types()
    }

    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.budgeted_parallelism()
    }

    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        Self::claim_morsel(self)
    }

    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {
        Self::new_worker_state(self)
    }

    #[inline]
    fn next_batch(
        &self,
        m: &mut Self::Morsel,
        s: &mut Self::WorkerState,
        o: &mut crate::model::columnar::VectorBatch<'static>,
        c: &dyn crate::host::CancelToken,
    ) -> Result<bool, crate::model::SourceError> {
        Self::next_batch(self, m, s, o, c).map_err(Into::into)
    }

    #[inline]
    fn release_idle_memory(&self) {
        Self::release_idle_memory(self);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{AtomicCancelToken, InlineExecutor, NeverCancel, ReadAt};
    use crate::model::columnar::{
        CmpOp, PredicateOp, ScalarValue, ScanPredicate, TestBudget, VectorBatch,
    };
    use alloc::format;
    use alloc::string::String;
    use alloc::sync::Arc;
    use alloc::vec;
    use core::sync::atomic::{AtomicUsize, Ordering};

    fn read_slice_at(data: &[u8], offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        let s = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let e = s.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
        buf.copy_from_slice(data.get(s..e).ok_or(IoError::UnexpectedEof)?);
        Ok(())
    }

    struct TestReadAt {
        data: Vec<u8>,
        max_read: AtomicUsize,
    }
    impl TestReadAt {
        fn new(data: Vec<u8>) -> Self {
            Self {
                data,
                max_read: AtomicUsize::new(0),
            }
        }
    }
    impl ReadAt for TestReadAt {
        fn len(&self) -> u64 {
            self.data.len() as u64
        }
        fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
            read_slice_at(&self.data, offset, buf)?;
            self.max_read.fetch_max(buf.len(), Ordering::Relaxed);
            Ok(())
        }
    }

    fn read_csv<'a>(
        src: &'a [u8],
        opts: CsvOptions,
    ) -> Result<(CsvSchema, Vec<VectorBatch<'a>>), CsvError> {
        read_csv_batches(src, opts, None, Vec::new(), &InlineExecutor, &NeverCancel)
    }

    fn simple_schema(cols: impl IntoIterator<Item = (String, LogicalType)>) -> CsvSchema {
        CsvSchema {
            columns: cols
                .into_iter()
                .map(|(name, logical_type)| CsvColumn { name, logical_type })
                .collect(),
            delimiter: b',',
            quote: b'"',
            has_header: false,
            data_start: 0,
        }
    }

    fn read_with_schema<'a>(
        src: &'a [u8],
        schema: CsvSchema,
        reject_errors: bool,
    ) -> Result<Vec<VectorBatch<'a>>, CsvError> {
        read_csv_batches_with_schema(
            src,
            schema,
            CsvOptions {
                reject_errors,
                ..CsvOptions::default()
            },
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        )
    }

    fn open_ra_src(
        reader: Arc<dyn ReadAt>,
        schema: CsvSchema,
        opts: CsvOptions,
        proj: Option<&[usize]>,
        budget: &Arc<TestBudget>,
    ) -> CsvReadAtSource {
        CsvReadAtSource::new(
            reader,
            schema,
            opts,
            proj,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap()
        .with_budget(budget.as_account())
    }

    fn collect_rows(batches: &[VectorBatch<'_>]) -> Vec<Vec<ScalarValue>> {
        batches
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    let phys = b.sel.as_ref().map_or(r, |s| s[r] as usize);
                    b.columns.iter().map(|c| c.slice_row_scalar(phys)).collect()
                })
            })
            .collect()
    }

    #[test]
    fn sniff_and_read_multi_type_bom_crlf_and_quotes() {
        let input = "\u{FEFF}id,name,score,active,created\r\n\
1,\"Alice, \"\"The Great\"\"\",98.5,true,2024-02-29\r\n\
2,\"Bob\r\nMultiline\",,FALSE,1970-01-01\r\n\
3,\"\",-12.25,true,\r\n";

        let (schema, batches) =
            read_csv(input.as_bytes(), CsvOptions::default()).expect("read csv");
        assert_eq!((schema.delimiter, schema.has_header), (b',', true));
        assert_eq!(schema.columns[0].name, "id");
        let types: Vec<_> = schema
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        assert_eq!(
            types,
            vec![
                LogicalType::Int64,
                LogicalType::Utf8,
                LogicalType::Float64,
                LogicalType::Bool,
                LogicalType::Date32,
            ]
        );
        assert_eq!(
            collect_rows(&batches),
            vec![
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Utf8(String::from("Alice, \"The Great\"")),
                    ScalarValue::Float64(98.5),
                    ScalarValue::Bool(true),
                    ScalarValue::Int32(19782),
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Utf8(String::from("Bob\r\nMultiline")),
                    ScalarValue::Null,
                    ScalarValue::Bool(false),
                    ScalarValue::Int32(0),
                ],
                vec![
                    ScalarValue::Int64(3),
                    ScalarValue::Utf8(String::new()),
                    ScalarValue::Float64(-12.25),
                    ScalarValue::Bool(true),
                    ScalarValue::Null,
                ],
            ]
        );
    }

    #[test]
    fn sniff_delimiters_and_headerless_and_empty_and_single_col() {
        for (src, delim, has_hdr, first_name, types) in [
            (
                b"a\tb\tc\n1\t2.5\tfoo\n3\t4.0\tbar\n".as_slice(),
                b'\t',
                true,
                "a",
                vec![LogicalType::Int64, LogicalType::Float64, LogicalType::Utf8],
            ),
            (
                b"10;true;2020-01-01\n20;false;2020-01-02\n",
                b';',
                false,
                "column0",
                vec![LogicalType::Int64, LogicalType::Bool, LogicalType::Date32],
            ),
            (
                b"k|v\nx|100\ny|200\n",
                b'|',
                true,
                "k",
                vec![LogicalType::Utf8, LogicalType::Int64],
            ),
        ] {
            let s = sniff_csv(src, &CsvOptions::default()).unwrap();
            assert_eq!((s.delimiter, s.has_header), (delim, has_hdr));
            assert_eq!(s.columns[0].name, first_name);
            let got: Vec<_> = s.columns.iter().map(|c| c.logical_type.clone()).collect();
            assert_eq!(got, types);
            if !has_hdr {
                assert_eq!(s.data_start, 0);
            }
        }

        for (src, start) in [(b"".as_slice(), 0usize), (b"\xEF\xBB\xBF", 3)] {
            let (s, b) = read_csv(src, CsvOptions::default()).unwrap();
            assert!(s.columns.is_empty() && b.is_empty() && s.data_start == start);
        }

        let (s_one, b_one) = read_csv(b"num\n10\n\n30", CsvOptions::default()).unwrap();
        assert_eq!(s_one.columns.len(), 1);
        assert_eq!(s_one.columns[0].logical_type, LogicalType::Int64);
        assert_eq!(
            collect_rows(&b_one),
            vec![
                vec![ScalarValue::Int64(10)],
                vec![ScalarValue::Null],
                vec![ScalarValue::Int64(30)],
            ]
        );
    }

    #[test]
    fn projection_and_filter_before_parse_parity() {
        let mut csv = String::from("id,tag,amount,note\n");
        for i in 0..120i64 {
            let tag = match i % 3 {
                0 => "\"alpha\"\"quoted\"\"long_payload\"",
                1 => "beta",
                _ => "gamma_long_borrowed_string",
            };
            csv.push_str(&format!("{i},{tag},{}.5,row_{i}_payload_long\n", i * 10));
        }
        let bytes = csv.as_bytes();
        let proj = [3usize, 0, 1];
        let preds = vec![
            ScanPredicate {
                col: 1,
                op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(50)),
            },
            ScanPredicate {
                col: 2,
                op: PredicateOp::Cmp(
                    CmpOp::Eq,
                    ScalarValue::Utf8(String::from("alpha\"quoted\"long_payload")),
                ),
            },
        ];

        let (_, filtered) = read_csv_batches(
            bytes,
            CsvOptions::default(),
            Some(&proj),
            preds,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let (_, full) = read_csv_batches(
            bytes,
            CsvOptions::default(),
            Some(&proj),
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let expected: Vec<_> = collect_rows(&full)
            .into_iter()
            .filter(|row| {
                matches!(&row[1], ScalarValue::Int64(v) if *v >= 50)
                    && matches!(&row[2], ScalarValue::Utf8(s) if s == "alpha\"quoted\"long_payload")
            })
            .collect();
        assert_eq!(collect_rows(&filtered), expected);
        assert!(!expected.is_empty());

        let (_, count_batches) = read_csv_batches(
            bytes,
            CsvOptions::default(),
            Some(&[]),
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(
            count_batches.iter().map(VectorBatch::len).sum::<usize>(),
            120
        );
    }

    #[test]
    fn reject_errors_strict_vs_lenient_and_cancel() {
        let schema = simple_schema([
            (String::from("a"), LogicalType::Int64),
            (String::from("b"), LogicalType::Utf8),
        ]);
        let type_err = read_with_schema(b"1,ok\nbad,row2\n", schema.clone(), true).unwrap_err();
        assert!(matches!(
            type_err,
            CsvError::TypeParseError { column: 0, .. }
        ));

        let col_err = read_with_schema(b"1,ok\n3\n", schema.clone(), true).unwrap_err();
        assert!(matches!(
            col_err,
            CsvError::ColumnCountMismatch {
                expected: 2,
                found: 1,
                ..
            }
        ));

        let lenient = read_with_schema(b"1,ok\nbad,row2\n3\n", schema, false).unwrap();
        assert_eq!(
            collect_rows(&lenient),
            vec![
                vec![ScalarValue::Int64(1), ScalarValue::Utf8(String::from("ok"))],
                vec![ScalarValue::Null, ScalarValue::Utf8(String::from("row2"))],
                vec![ScalarValue::Int64(3), ScalarValue::Null],
            ]
        );

        assert!(matches!(
            read_csv(b"a,b\n1,\"unclosed\n", CsvOptions::default()).unwrap_err(),
            CsvError::UnclosedQuote { .. }
        ));
        assert!(matches!(
            read_csv(b"a,b\n1,\"hi\"oops\n", CsvOptions::default()).unwrap_err(),
            CsvError::MalformedQuote { .. }
        ));

        let cancel = AtomicCancelToken::new();
        cancel.cancel();
        let err = read_csv_batches(
            b"a,b\n1,2\n",
            CsvOptions::default(),
            None,
            Vec::new(),
            &InlineExecutor,
            &cancel,
        )
        .unwrap_err();
        assert_eq!(err, CsvError::Cancelled);
    }

    #[test]
    fn embedded_newlines_straddling_64b_and_chunk_boundaries_miri_safe() {
        let mut csv = String::from("id,body,val\n");
        for pad in 50..72usize {
            let prefix = "x".repeat(pad);
            csv.push_str(&format!(
                "{pad},\"{prefix}\nline2\r\n\"\"q\"\"end\",{pad}\n"
            ));
        }
        let bytes = csv.as_bytes();
        let (_, base) = read_csv(bytes, CsvOptions::default()).unwrap();
        let want = collect_rows(&base);
        assert_eq!(want.len(), 22);

        for chunk_size in [64usize, 128, 256] {
            let (_, got) = read_csv(
                bytes,
                CsvOptions {
                    chunk_size,
                    ..CsvOptions::default()
                },
            )
            .unwrap();
            assert_eq!(collect_rows(&got), want, "chunk_size={chunk_size} mismatch");
        }
    }

    #[test]
    fn read_at_source_miri_safe_non_slice_and_budget() {
        let mut csv = String::from("id,tag,long_note\n");
        for i in 0..24i64 {
            csv.push_str(&format!(
                "{i},t{i},\"row_{i}\n\"\"quoted\"\"_payload_exceeding_12_bytes\"\n"
            ));
        }
        let bytes = csv.as_bytes();
        let (schema_ref, base) = read_csv(bytes, CsvOptions::default()).unwrap();
        let want = collect_rows(&base);

        let reader_raw = Arc::new(TestReadAt::new(bytes.to_vec()));
        let reader: Arc<dyn ReadAt> = Arc::clone(&reader_raw) as Arc<dyn ReadAt>;
        let sniffed = sniff_csv_read_at(reader.as_ref(), &CsvOptions::default()).unwrap();
        assert_eq!(sniffed, schema_ref);

        for chunk_size in [64usize, 128, 256] {
            reader_raw.max_read.store(0, Ordering::Relaxed);
            let (_, got) = read_csv_read_at_batches(
                Arc::clone(&reader),
                CsvOptions {
                    chunk_size,
                    ..CsvOptions::default()
                },
                None,
                Vec::new(),
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(collect_rows(&got), want, "read_at chunk_size={chunk_size}");
            assert!(reader_raw.max_read.load(Ordering::Relaxed) <= bytes.len().min(32 * 1024 + 3));
        }

        let opts_128 = CsvOptions {
            chunk_size: 128,
            ..CsvOptions::default()
        };

        // Full projection reserves budget for >12B strings and releases exact bytes on drop.
        let budget = TestBudget::with_limit(64 * 1024);
        let src = open_ra_src(
            Arc::clone(&reader),
            sniffed.clone(),
            opts_128.clone(),
            None,
            &budget,
        );
        let (mut st, mut batch) = (src.new_worker_state(), src.new_batch());
        while let Some(mut m) = src.claim_morsel() {
            while src
                .next_batch(&mut m, &mut st, &mut batch, &NeverCancel)
                .unwrap()
            {
                assert!(budget.used() > 0);
            }
        }
        drop(batch);
        assert!(budget.used() > 0);
        drop((st, src));
        assert_eq!(budget.used(), 0);

        // Inline-only projection (`[0, 1]`) allocates zero StringView buffers; slab pool uses 128B.
        let slab_budget = TestBudget::with_limit(128);
        let src_in = open_ra_src(
            Arc::clone(&reader),
            sniffed.clone(),
            opts_128.clone(),
            Some(&[0, 1]),
            &slab_budget,
        );
        let (mut st_in, mut b_in) = (src_in.new_worker_state(), src_in.new_batch());
        while let Some(mut m) = src_in.claim_morsel() {
            while src_in
                .next_batch(&mut m, &mut st_in, &mut b_in, &NeverCancel)
                .unwrap()
            {
                assert!(b_in.columns.iter().all(|c| match &c.data {
                    crate::model::columnar::ColumnData::StringView { buffers, .. } => {
                        buffers.is_empty()
                    }
                    _ => true,
                }));
            }
        }
        assert_eq!(slab_budget.used(), 128);
        drop((b_in, st_in, src_in));
        assert_eq!(slab_budget.used(), 0);

        // Zero-byte budget rejects both slab acquisition and out-of-line >12B strings with OOM.
        let zero = TestBudget::with_limit(0);
        for (proj, opts) in [(Some(&[0, 1][..]), opts_128), (None, CsvOptions::default())] {
            let src_oom = open_ra_src(Arc::clone(&reader), sniffed.clone(), opts, proj, &zero);
            let (mut s, mut b, mut m) = (
                src_oom.new_worker_state(),
                src_oom.new_batch(),
                src_oom.claim_morsel().unwrap(),
            );
            assert_eq!(
                src_oom.next_batch(&mut m, &mut s, &mut b, &NeverCancel),
                Err(CsvError::OutOfMemory)
            );
            drop((b, s, src_oom));
            assert_eq!(zero.used(), 0);
        }
    }

    #[cfg(not(miri))]
    #[test]
    fn sniff_csv_read_at_large_row0_and_bom_parity() {
        let mut unquoted_40k = String::with_capacity(42 * 1024);
        for i in 0..4000usize {
            if i > 0 {
                unquoted_40k.push(',');
            }
            unquoted_40k.push_str(&format!("col_{i:06}"));
        }
        unquoted_40k.push('\n');
        for i in 0..4000usize {
            if i > 0 {
                unquoted_40k.push(',');
            }
            unquoted_40k.push('1');
        }
        unquoted_40k.push('\n');

        let mut quoted_40k = String::with_capacity(46 * 1024);
        quoted_40k.push_str("id,\"");
        for _ in 0..5000 {
            quoted_40k.push_str("abcd\"\"ef\n");
        }
        quoted_40k.push_str("\",val\n1,hello,2.5\n");

        let mut bom_csv = vec![0xEFu8, 0xBB, 0xBF];
        bom_csv.extend_from_slice(b"k,v\n");
        while bom_csv.len() < 32 * 1024 - 4 {
            bom_csv.extend_from_slice(b"1,2\n");
        }
        bom_csv.extend_from_slice(b"1,3.5\n1,4\n");

        for bytes in [unquoted_40k.into_bytes(), quoted_40k.into_bytes(), bom_csv] {
            assert!(bytes.len() > 32 * 1024 + 3);
            let r = TestReadAt::new(bytes.clone());
            assert_eq!(
                sniff_csv_read_at(&r, &CsvOptions::default()).unwrap(),
                sniff_csv(&bytes, &CsvOptions::default()).unwrap()
            );
        }
    }

    #[test]
    fn read_at_streaming_single_mid_scan_cancellation() {
        struct CancelAfterReads {
            data: Vec<u8>,
            reads: AtomicUsize,
            cancel_on_read: usize,
            token: Arc<AtomicCancelToken>,
        }
        impl ReadAt for CancelAfterReads {
            fn len(&self) -> u64 {
                self.data.len() as u64
            }
            fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
                if self.reads.fetch_add(1, Ordering::SeqCst) + 1 >= self.cancel_on_read {
                    self.token.cancel();
                }
                read_slice_at(&self.data, offset, buf)
            }
        }

        let mut csv = String::with_capacity(320 * 1024);
        csv.push_str("a,b\n");
        for i in 0..(if cfg!(miri) { 100usize } else { 20_000usize }) {
            csv.push_str(&format!("{i},payload_{i:06}\n"));
        }
        if !cfg!(miri) {
            assert!(csv.len() > 300 * 1024);
        }

        let token = Arc::new(AtomicCancelToken::new());
        let reader: Arc<dyn ReadAt> = Arc::new(CancelAfterReads {
            data: csv.into_bytes(),
            reads: AtomicUsize::new(0),
            cancel_on_read: 2,
            token: Arc::clone(&token),
        });
        let opts = CsvOptions {
            chunk_size: if cfg!(miri) { 256 } else { 256 * 1024 },
            ..CsvOptions::default()
        };
        assert_eq!(
            read_csv_read_at_batches(
                reader,
                opts,
                None,
                Vec::new(),
                &InlineExecutor,
                token.as_ref()
            )
            .unwrap_err(),
            CsvError::Cancelled
        );
    }

    #[test]
    fn sniffer_skips_leading_blanks_and_fixes_single_row_and_text_headers() {
        let (schema, batches) =
            read_csv(b"\n\r\n\nid,val\n1,10\n2,20\n", CsvOptions::default()).unwrap();
        assert!(schema.has_header && schema.columns.len() == 2);
        assert_eq!(
            (&schema.columns[0].name, &schema.columns[1].name),
            (&String::from("id"), &String::from("val"))
        );
        assert_eq!(collect_rows(&batches).len(), 2);

        let (s_single, b_single) = read_csv(b"alice,bob\n", CsvOptions::default()).unwrap();
        assert!(!s_single.has_header && collect_rows(&b_single).len() == 1);

        for (src, expect_hdr) in [
            (b"foo,foo\nbar,baz\n".as_slice(), false),
            (b"123abc,hello!\nbar,baz\n", false),
            (b"first_name,last_name\nalice,smith\nbob,jones\n", true),
        ] {
            let s = sniff_csv(src, &CsvOptions::default()).unwrap();
            assert_eq!(s.has_header, expect_hdr);
            if expect_hdr {
                assert_eq!(s.columns[0].name, "first_name");
            }
        }
    }

    #[test]
    fn streaming_read_at_unclosed_quote_respects_budget_cap() {
        let opts = CsvOptions {
            chunk_size: 256 * 1024,
            ..CsvOptions::default()
        };

        let mut raw = Vec::with_capacity(300 * 1024);
        raw.extend_from_slice(b"a,b\n1,\"unclosed_stray_quote");
        raw.resize(300 * 1024, b'x');
        let reader: Arc<dyn ReadAt> = Arc::new(TestReadAt::new(raw));
        let budget = TestBudget::with_limit(256 * 1024 + 8 * 1024);
        let schema = sniff_csv_read_at(reader.as_ref(), &opts).unwrap();
        let src = open_ra_src(reader, schema, opts.clone(), None, &budget);
        let (mut st, mut batch, mut m) = (
            src.new_worker_state(),
            src.new_batch(),
            src.claim_morsel().unwrap(),
        );
        assert_eq!(
            src.next_batch(&mut m, &mut st, &mut batch, &NeverCancel)
                .unwrap_err(),
            CsvError::OutOfMemory
        );
        assert_eq!(budget.used(), 0);

        let mut big_row = Vec::with_capacity(280 * 1024);
        big_row.extend_from_slice(b"a,b\n1,\"");
        big_row.resize(272 * 1024, b'y');
        big_row.extend_from_slice(b"\"\n");
        let ext_reader: Arc<dyn ReadAt> = Arc::new(TestReadAt::new(big_row));
        let ext_budget = TestBudget::with_limit(256 * 1024 + 64 * 1024);
        let ext_schema = sniff_csv_read_at(ext_reader.as_ref(), &opts).unwrap();
        let ext_src = open_ra_src(ext_reader, ext_schema, opts, Some(&[0]), &ext_budget);
        let (mut ext_st, mut ext_batch, mut ext_m) = (
            ext_src.new_worker_state(),
            ext_src.new_batch(),
            ext_src.claim_morsel().unwrap(),
        );
        assert!(
            ext_src
                .next_batch(&mut ext_m, &mut ext_st, &mut ext_batch, &NeverCancel)
                .unwrap()
        );
        assert!(ext_budget.used() >= 256 * 1024 + 12 * 1024);
        drop(ext_batch);
        assert!(ext_budget.used() >= 256 * 1024 + 12 * 1024);
        drop((ext_st, ext_src));
        assert_eq!(ext_budget.used(), 0);
    }

    #[test]
    fn csv_error_source_and_type_parse_display() {
        assert!(core::error::Error::source(&CsvError::Io(IoError::UnexpectedEof)).is_some());
        assert!(core::error::Error::source(&CsvError::Cancelled).is_none());

        for (offset, column, expected, label) in [
            (10, 1, LogicalType::Int64, "integer"),
            (
                20,
                2,
                LogicalType::Timestamp64 {
                    unit: crate::model::columnar::TimeUnit::Microsecond,
                    tz_id: 0,
                },
                "timestamp",
            ),
            (30, 3, LogicalType::Float64, "float"),
            (40, 4, LogicalType::Bool, "boolean"),
            (50, 5, LogicalType::Date32, "date"),
        ] {
            let err = CsvError::TypeParseError {
                offset,
                column,
                expected,
            };
            assert_eq!(
                format!("{err}"),
                format!(
                    "CSV cell at byte offset {offset} (column {column}) failed to parse as {label}"
                )
            );
        }
    }

    #[test]
    fn wide_schema_scales_batch_rows_and_caps_worker_spans() {
        let mk_schema =
            |ncols: usize| simple_schema((0..ncols).map(|i| (format!("c{i}"), LogicalType::Int64)));
        let normal_plan =
            decode::CsvScanPlan::new(mk_schema(32), CsvOptions::default(), None, Vec::new())
                .unwrap();
        assert_eq!(normal_plan.batch_rows, crate::model::columnar::BATCH_SIZE);
        assert_eq!(normal_plan.new_worker_state().spans.len(), 32 * 2048);

        let wide_cols = if cfg!(miri) { 256 } else { MAX_CSV_COLUMNS };
        let expected_rows = (65_536 / wide_cols).clamp(1, crate::model::columnar::BATCH_SIZE);
        let wide_plan = decode::CsvScanPlan::new(
            mk_schema(wide_cols),
            CsvOptions::default(),
            None,
            Vec::new(),
        )
        .unwrap();
        assert_eq!(wide_plan.batch_rows, expected_rows);
        assert_eq!(
            wide_plan.new_worker_state().spans.len(),
            expected_rows * wide_cols
        );
        assert_eq!(wide_plan.new_batch().columns.len(), wide_cols);
    }

    #[test]
    fn csv_comment_lines_skipped_during_decode_including_odd_quotes() {
        let csv = concat!(
            "# leading comment with unmatched \" quote\n",
            "id,name\n",
            "1,alice\n",
            "# mid-file comment with \" unmatched quote\n",
            "2,\"bob\n# not a comment inside quotes\"\n",
            "# trailing comment\n",
            "3,carol\n",
        )
        .as_bytes();
        let opts = CsvOptions {
            comment: Some(b'#'),
            chunk_size: 64,
            ..CsvOptions::default()
        };
        let (schema, batches) = read_csv(csv, opts.clone()).unwrap();
        assert_eq!(schema.columns.len(), 2);
        let rows = collect_rows(&batches);
        assert_eq!(
            rows,
            vec![
                vec![ScalarValue::Int64(1), ScalarValue::Utf8("alice".into())],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Utf8("bob\n# not a comment inside quotes".into())
                ],
                vec![ScalarValue::Int64(3), ScalarValue::Utf8("carol".into())],
            ]
        );
        let rd: Arc<dyn ReadAt> = Arc::new(crate::host::OwnedReadAt::from_vec(csv.to_vec()));
        let (_, ra_batches) =
            read_csv_read_at_batches(rd, opts, None, Vec::new(), &InlineExecutor, &NeverCancel)
                .unwrap();
        assert_eq!(collect_rows(&ra_batches), rows);
    }
}
