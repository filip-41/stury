//! Streaming `.xlsx`/`.xlsm` (OOXML) and `.ods` (OpenDocument) spreadsheet reader, formula
//! engine, and surgical archive writeback (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

/// Proleptic Gregorian calendar, Excel 1900/1904 serial date conversion, and ISO-8601 parsing.
#[doc(hidden)]
pub mod dates;
/// Excel/ODS formula parser, evaluator, dependency DAG, cycle detector, and recalculator.
#[doc(hidden)]
pub mod formula;
mod ods;
/// Surgical OOXML/ODS writeback and fresh `.xlsx`/`.ods` workbook writers.
mod write;
mod xlsx;

/// Streaming ZIP / ZIP64 archive reader and writer backed by [`crate::io::zip`].
#[doc(hidden)]
pub mod zip {
    use alloc::vec::Vec;

    pub use crate::io::zip::{METHOD_STORE, ZipEntry, crc32_ieee};

    use super::{SheetError, SheetLimits};

    /// Validated zero-copy ZIP / ZIP64 archive reader with spreadsheet error mapping.
    pub struct ZipArchive<'a>(pub(crate) crate::io::zip::ZipArchive<'a>);
    impl<'a> core::ops::Deref for ZipArchive<'a> {
        type Target = crate::io::zip::ZipArchive<'a>;
        #[inline]
        fn deref(&self) -> &Self::Target {
            &self.0
        }
    }
    impl<'a> ZipArchive<'a> {
        /// Opens and validates a ZIP or ZIP64 archive in `src` under `limits`.
        pub fn open(src: &'a [u8], limits: &SheetLimits) -> Result<Self, SheetError> {
            Ok(Self(crate::io::zip::ZipArchive::open(
                src,
                limits.zip_limits(),
            )?))
        }
        /// Reads, decompresses, and CRC-32-verifies `entry` under the archive budget.
        pub fn read_entry(&self, entry: &ZipEntry) -> Result<Vec<u8>, SheetError> {
            Ok(self.0.read_entry(entry)?)
        }
        /// Reads an entry by path name, returning `Ok(None)` if absent.
        pub fn read_entry_by_name(&self, name: &str) -> Result<Option<Vec<u8>>, SheetError> {
            Ok(self.0.read_entry_by_name(name)?)
        }
    }

    /// Streaming ZIP / ZIP64 archive writer with spreadsheet error mapping.
    #[derive(Default)]
    pub struct ZipWriter(crate::io::zip::ZipWriter);
    impl ZipWriter {
        /// Creates a new empty [`ZipWriter`].
        #[must_use]
        pub fn new() -> Self {
            Self::default()
        }
        /// Creates a new [`ZipWriter`] with pre-allocated output capacity.
        #[must_use]
        pub fn with_capacity(cap: usize) -> Self {
            Self(crate::io::zip::ZipWriter::with_capacity(cap))
        }
        /// Appends an uncompressed (`STORED`) entry.
        pub fn add_stored(&mut self, name: &str, data: &[u8]) -> Result<(), SheetError> {
            Ok(self.0.add_stored(name, data)?)
        }
        /// Appends a raw-DEFLATE compressed entry.
        pub fn add_deflated(&mut self, name: &str, data: &[u8]) -> Result<(), SheetError> {
            Ok(self.0.add_deflated(name, data)?)
        }
        /// Copies an untouched entry from `archive` byte-for-byte.
        pub fn copy_raw_entry(
            &mut self,
            archive: &ZipArchive<'_>,
            e: &ZipEntry,
        ) -> Result<(), SheetError> {
            Ok(self.0.copy_raw_entry(&archive.0, e)?)
        }
        /// Finalizes the ZIP archive and returns the finished bytes.
        pub fn finish(self) -> Result<Vec<u8>, SheetError> {
            Ok(self.0.finish()?)
        }
    }
}

use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::fmt;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::formats::xml::scan::{XmlEvent, XmlScanError, XmlScanner};
use crate::host::{CancelToken, IoError};
use crate::io::compress::CompressError;
use crate::io::zip::{ZipArchive as IoZipArchive, ZipError, ZipLimits};
use crate::model::columnar::builders::{BytesColBuilder, PackError, PackGrowth, PrimColBuilder};
use crate::model::columnar::{
    BATCH_SIZE, BufferBacking, BufferBackingList, ColumnData, ColumnPredicate, ColumnVector,
    LogicalType, MorselSource, OwnedBatch, ScalarValue, ScanPredicate, StringView, TimeUnit,
    VectorBatch,
};
use crate::model::{
    DemandSink, NodeKind, NodeRole, ParseError, SinkAction, SourceError, SourceErrorKind, TapeSink,
    TreeTape,
};

use dates::{format_date32_iso, format_timestamp_us_iso};
use formula::recalculate_workbook;
use ods::{open_ods_content, parse_ods_content_xml, read_ods_batches_bytes_checked};
use xlsx::{parse_workbook_meta, read_xlsx_single_sheet, read_xlsx_workbook};

pub use formula::{BinaryOp, CellRef, Expr, UnaryOp, eval_expr, parse_formula};
#[cfg(feature = "__columnar")]
pub use write::parse_cell_edits_scalars;
pub use write::{
    CellEdit, PatchOptions, SheetBatchWriter, SheetTarget, SheetWriteOptions, XlsxWriteOptions,
    patch_ods, patch_workbook, patch_xlsx, patch_xlsx_with_strip_signatures, write_ods_batches,
    write_ods_batches_with_options, write_ods_workbook, write_xlsx_batches,
    write_xlsx_batches_with_options, write_xlsx_workbook, write_xlsx_workbook_with_options,
};

/// Default cumulative decompression budget (`256 MiB`).
const DEFAULT_MAX_UNCOMPRESSED_BYTES: usize = 256 * 1024 * 1024;
/// Default maximum ZIP archive entries (`4096`).
const DEFAULT_MAX_ENTRIES: usize = 4096;
/// Default maximum XML element nesting depth (`256`).
const DEFAULT_MAX_XML_DEPTH: usize = 256;
/// Default maximum worksheet rows (`1_048_576`, matching Excel's limit).
const DEFAULT_MAX_ROWS: usize = 1_048_576;
/// Default maximum worksheet columns (`16_384`, matching Excel's XFD limit).
const DEFAULT_MAX_COLS: usize = 16_384;
/// Default maximum non-empty repeated cell expansions in ODS (`65_536`).
const DEFAULT_MAX_REPEAT_CELLS: usize = 65_536;
/// Default maximum formula expression nesting depth (`64`).
const DEFAULT_MAX_FORMULA_DEPTH: usize = 64;
/// Default maximum dense cells materialized during batch / tree-tape projection (`16_777_216`).
const DEFAULT_MAX_DENSE_CELLS: usize = 16_777_216;

/// Error returned while reading, evaluating, patching, or writing `.xlsx`/`.xlsm`/`.ods` files.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum SheetError {
    /// Underlying [`crate::host::IoError`].
    Io(IoError),
    /// Underlying [`crate::model::ParseError`] while projecting to [`TreeTape`].
    Parse(ParseError),
    /// Malformed, truncated, checksum-failing, or unsafe ZIP / ZIP64 archive.
    InvalidZip(&'static str),
    /// Malformed XML payload inside the spreadsheet archive.
    InvalidXml(&'static str),
    /// Malformed OOXML or ODF spreadsheet structure or cell value.
    InvalidFormat(&'static str),
    /// Invalid or unsupported formula expression.
    Formula(&'static str),
    /// Requested worksheet name or index does not exist.
    SheetNotFound(String),
    /// Resource, nesting, row/column, or decompression-bomb safety limit exceeded.
    LimitExceeded(&'static str),
    /// Valid spreadsheet feature outside the supported subset (e.g. encrypted OLE2 `.xls`).
    Unsupported(&'static str),
    /// Heap allocation failed.
    OutOfMemory,
    /// Operation was cooperatively cancelled via [`CancelToken`].
    Cancelled,
}

impl fmt::Display for SheetError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "spreadsheet I/O error: {e}"),
            Self::Parse(e) => write!(f, "spreadsheet tape build error: {e}"),
            Self::InvalidZip(m) => write!(f, "invalid spreadsheet ZIP archive: {m}"),
            Self::InvalidXml(m) => write!(f, "invalid spreadsheet XML: {m}"),
            Self::InvalidFormat(m) => write!(f, "invalid spreadsheet format: {m}"),
            Self::Formula(m) => write!(f, "spreadsheet formula error: {m}"),
            Self::SheetNotFound(n) => write!(f, "worksheet not found: {n}"),
            Self::LimitExceeded(m) => write!(f, "spreadsheet safety limit exceeded: {m}"),
            Self::Unsupported(m) => write!(f, "unsupported spreadsheet feature: {m}"),
            Self::OutOfMemory => f.write_str("spreadsheet allocation failed"),
            Self::Cancelled => f.write_str("spreadsheet scan cancelled"),
        }
    }
}

impl core::error::Error for SheetError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            Self::Parse(e) => Some(e),
            _ => None,
        }
    }
}

impl From<IoError> for SheetError {
    #[inline]
    fn from(err: IoError) -> Self {
        match err {
            IoError::OutOfMemory => Self::OutOfMemory,
            other => Self::Io(other),
        }
    }
}

impl From<CompressError> for SheetError {
    #[inline]
    fn from(err: CompressError) -> Self {
        match err {
            CompressError::Corrupt(m) => Self::InvalidZip(m),
            CompressError::Unsupported(m) => Self::Unsupported(m),
            CompressError::OutOfMemory => Self::OutOfMemory,
        }
    }
}

impl From<ParseError> for SheetError {
    #[inline]
    fn from(err: ParseError) -> Self {
        Self::Parse(err)
    }
}

impl From<ZipError> for SheetError {
    #[inline]
    fn from(err: ZipError) -> Self {
        match err {
            ZipError::Invalid(m) => Self::InvalidZip(m),
            ZipError::LimitExceeded(m) => Self::LimitExceeded(m),
            ZipError::Unsupported(m) => Self::Unsupported(m),
            ZipError::OutOfMemory => Self::OutOfMemory,
            ZipError::Io(e) => Self::Io(e),
        }
    }
}

impl From<XmlScanError> for SheetError {
    #[inline]
    fn from(err: XmlScanError) -> Self {
        match err {
            XmlScanError::Invalid(m) => Self::InvalidXml(m),
            XmlScanError::LimitExceeded(m) => Self::LimitExceeded(m),
        }
    }
}

#[inline]
pub(crate) fn scan_xml<'a>(
    raw: &'a [u8],
    max_depth: usize,
    on_ev: impl FnMut(XmlEvent<'a, '_>, usize) -> Result<(), SheetError>,
) -> Result<(), SheetError> {
    XmlScanner::scan_filtered(raw, max_depth, |_| true, on_ev)
}

#[inline]
pub(crate) fn scan_xml_filtered<'a>(
    raw: &'a [u8],
    max_depth: usize,
    want_attrs: impl FnMut(&'a str) -> bool,
    on_ev: impl FnMut(XmlEvent<'a, '_>, usize) -> Result<(), SheetError>,
) -> Result<(), SheetError> {
    XmlScanner::scan_filtered(raw, max_depth, want_attrs, on_ev)
}

impl From<SheetError> for SourceError {
    fn from(err: SheetError) -> Self {
        let kind = match &err {
            SheetError::Cancelled => SourceErrorKind::Cancelled,
            SheetError::OutOfMemory | SheetError::LimitExceeded(_) => SourceErrorKind::OutOfMemory,
            SheetError::Io(e) => SourceErrorKind::Io(*e),
            SheetError::SheetNotFound(_) => SourceErrorKind::InvalidArgument,
            SheetError::Unsupported(_) => SourceErrorKind::Unsupported,
            _ => SourceErrorKind::Corrupt,
        };
        Self::new("sheet", kind, format!("{err}"))
    }
}

/// Spreadsheet container format.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SheetFormat {
    /// Office Open XML workbook (`.xlsx` or macro-enabled `.xlsm`).
    Xlsx,
    /// OpenDocument Spreadsheet (`.ods`).
    Ods,
}

/// Configurable DoS and memory safety limits enforced during archive and XML parsing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SheetLimits {
    /// Cumulative maximum uncompressed bytes allowed across all read ZIP entries.
    pub max_uncompressed_bytes: usize,
    /// Maximum number of entries allowed in a ZIP archive.
    pub max_entries: usize,
    /// Maximum XML element nesting depth.
    pub max_xml_depth: usize,
    /// Maximum zero-based row count.
    pub max_rows: usize,
    /// Maximum zero-based column count.
    pub max_cols: usize,
    /// Maximum non-empty repeated cells expanded from ODS repeat attributes.
    pub max_repeat_cells: usize,
    /// Maximum formula AST recursion depth.
    pub max_formula_depth: usize,
    /// Maximum dense grid cells (`rows * cols`) materialized by batch or tree-tape projection.
    pub max_dense_cells: usize,
}

impl SheetLimits {
    #[inline]
    pub(crate) const fn zip_limits(&self) -> ZipLimits {
        ZipLimits {
            max_uncompressed_bytes: self.max_uncompressed_bytes,
            max_entries: self.max_entries,
        }
    }
}

impl Default for SheetLimits {
    fn default() -> Self {
        Self {
            max_uncompressed_bytes: DEFAULT_MAX_UNCOMPRESSED_BYTES,
            max_entries: DEFAULT_MAX_ENTRIES,
            max_xml_depth: DEFAULT_MAX_XML_DEPTH,
            max_rows: DEFAULT_MAX_ROWS,
            max_cols: DEFAULT_MAX_COLS,
            max_repeat_cells: DEFAULT_MAX_REPEAT_CELLS,
            max_formula_depth: DEFAULT_MAX_FORMULA_DEPTH,
            max_dense_cells: DEFAULT_MAX_DENSE_CELLS,
        }
    }
}

/// Selects which worksheet(s) to read from a workbook.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum SheetSelector {
    /// First worksheet in workbook order (default).
    #[default]
    First,
    /// Zero-based worksheet index.
    Index(usize),
    /// Worksheet name (matched case-insensitively like Excel).
    Name(String),
    /// All worksheets in workbook order (projects into `{ "<sheet>": [ <rows...> ] }`).
    All,
}

/// Configuration options for reading sheets into columnar batches or [`TreeTape`].
#[derive(Debug, Clone)]
pub struct SheetReadOptions {
    /// Target worksheet(s) for tabular or tree-tape reads.
    pub sheet: SheetSelector,
    /// Treat the header row (row 0, or `header_row` when set) as column header names
    /// (default: `true`).
    pub has_header: bool,
    /// Optional zero-based header row index (`None` defaults to row `0` when `has_header` is
    /// `true`). Rows before `header_row` are skipped.
    pub header_row: Option<u32>,
    /// Re-evaluate formulas through the dependency DAG instead of trusting cached XML values.
    /// Ignored when `values_only` is `true`.
    pub evaluate_formulas: bool,
    /// When `true`, skips formula evaluation and strips formula metadata/strings
    /// (`CellData.formula` is `None`), emitting purely cached/literal values.
    pub values_only: bool,
    /// Optional override for XLSX 1904 date epoch (`None` uses `workbook.xml`'s `date1904`).
    pub date_1904_override: Option<bool>,
    /// Propagate top-left cell values across merged cell regions (`<mergeCells>` in XLSX,
    /// `table:number-columns-spanned` / `table:number-rows-spanned` in ODS).
    pub fill_merged: bool,
    /// Skip hidden worksheets (`state="hidden"` / `"veryHidden"` in XLSX, hidden tables in ODS).
    pub skip_hidden_sheets: bool,
    /// Skip hidden rows (`hidden="1"` in XLSX, collapsed/filtered rows in ODS) and compact rows.
    pub skip_hidden_rows: bool,
    /// Skip hidden columns (`<col hidden="1"/>` in XLSX, collapsed/filtered cols in ODS) and
    /// compact columns.
    pub skip_hidden_cols: bool,
    /// Resource and anti-DoS safety limits.
    pub limits: SheetLimits,
}

impl Default for SheetReadOptions {
    fn default() -> Self {
        Self {
            sheet: SheetSelector::First,
            has_header: true,
            header_row: None,
            evaluate_formulas: false,
            values_only: false,
            date_1904_override: None,
            fill_merged: false,
            skip_hidden_sheets: false,
            skip_hidden_rows: false,
            skip_hidden_cols: false,
            limits: SheetLimits::default(),
        }
    }
}

/// Compact internal parse flags threaded through XLSX and ODS worksheet parsers.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct SheetParseFlags {
    pub values_only: bool,
    pub fill_merged: bool,
    pub skip_hidden_rows: bool,
    pub skip_hidden_cols: bool,
}

impl SheetParseFlags {
    #[inline]
    pub(crate) const fn from_opts(o: &SheetReadOptions) -> Self {
        Self {
            values_only: o.values_only,
            fill_merged: o.fill_merged,
            skip_hidden_rows: o.skip_hidden_rows,
            skip_hidden_cols: o.skip_hidden_cols,
        }
    }
    #[inline]
    pub(crate) const fn any_transform(self) -> bool {
        self.fill_merged || self.skip_hidden_rows || self.skip_hidden_cols
    }
}

pub(crate) fn charge_sheet_bytes(
    total: &mut usize,
    add: usize,
    limit: usize,
    msg: &'static str,
) -> Result<(), SheetError> {
    *total = total.saturating_add(add);
    (*total <= limit)
        .then_some(())
        .ok_or(SheetError::LimitExceeded(msg))
}

#[inline]
pub(crate) fn vec1_batch<T>(x: T) -> Vec<T> {
    let mut v = Vec::with_capacity(BATCH_SIZE);
    v.push(x);
    v
}

pub(crate) enum FastCol {
    Bool(Vec<u8>),
    I64(Vec<i64>),
    F64(Vec<f64>),
    Str {
        views: Vec<StringView>,
        slab: Vec<u8>,
        has_sst: bool,
    },
}

impl FastCol {
    #[inline(always)]
    pub(crate) fn push_bool(cols: &mut Vec<Self>, ci: usize, init: bool, t: &[u8]) -> bool {
        if t.is_empty() {
            return false;
        }
        let b = u8::from(t == b"1" || t.eq_ignore_ascii_case(b"true"));
        match cols.get_mut(ci) {
            None if init => {
                cols.push(Self::Bool(vec1_batch(b)));
                true
            }
            Some(Self::Bool(v)) => {
                v.push(b);
                true
            }
            _ => false,
        }
    }

    #[inline(always)]
    pub(crate) fn push_num(
        cols: &mut Vec<Self>,
        ci: usize,
        init: bool,
        can_promote: bool,
        t: &[u8],
        parse_f: impl Fn(&[u8]) -> Option<f64>,
    ) -> bool {
        use crate::model::columnar::parse_num::parse_i64_fast;
        if t.is_empty() {
            return false;
        }
        match cols.get_mut(ci) {
            None if init => parse_i64_fast(t)
                .map(|x| Self::I64(vec1_batch(x)))
                .or_else(|| parse_f(t).map(|x| Self::F64(vec1_batch(x))))
                .map(|c| cols.push(c))
                .is_some(),
            Some(Self::I64(v)) => {
                if let Some(x) = parse_i64_fast(t) {
                    v.push(x);
                    true
                } else if can_promote && let Some(x) = parse_f(t) {
                    let mut fv = Vec::with_capacity(BATCH_SIZE);
                    fv.extend(v.iter().map(|&i| i as f64));
                    fv.push(x);
                    cols[ci] = Self::F64(fv);
                    true
                } else {
                    false
                }
            }
            Some(Self::F64(v)) => parse_f(t).map(|x| v.push(x)).is_some(),
            _ => false,
        }
    }

    #[inline(always)]
    pub(crate) fn push_str(cols: &mut Vec<Self>, ci: usize, init: bool, raw: &[u8]) -> bool {
        match cols.get_mut(ci) {
            Some(Self::Str {
                views,
                slab,
                has_sst,
            }) => {
                if raw.len() > 12
                    && (*has_sst || slab.len().saturating_add(raw.len()) > i32::MAX as usize)
                {
                    return false;
                }
                views.push(pack_sv(raw, slab));
                true
            }
            None if init => {
                if raw.len() > i32::MAX as usize {
                    return false;
                }
                let mut slab = Vec::new();
                let sv = pack_sv(raw, &mut slab);
                cols.push(Self::Str {
                    views: vec1_batch(sv),
                    slab,
                    has_sst: false,
                });
                true
            }
            _ => false,
        }
    }

    #[inline]
    pub(crate) fn flush_batch(
        cols: &mut [Self],
        len: &mut usize,
        batches: &mut Vec<OwnedBatch>,
        cap: usize,
        sst_bk: Option<&BufferBacking<'static>>,
    ) {
        let columns = cols
            .iter_mut()
            .map(|c| match c {
                Self::Bool(v) => ColumnVector::new(
                    LogicalType::Bool,
                    ColumnData::FlatBool(core::mem::replace(v, Vec::with_capacity(cap))),
                ),
                Self::I64(v) => ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(core::mem::replace(v, Vec::with_capacity(cap))),
                ),
                Self::F64(v) => ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64(core::mem::replace(v, Vec::with_capacity(cap))),
                ),
                Self::Str {
                    views,
                    slab,
                    has_sst,
                } => {
                    let slab_vec = core::mem::take(slab);
                    let used_sst = core::mem::take(has_sst);
                    let buffers = match (used_sst, sst_bk, slab_vec.is_empty()) {
                        (true, Some(sb), true) => BufferBackingList::One(sb.clone()),
                        (false, _, false) => {
                            BufferBackingList::One(BufferBacking::from_vec(slab_vec))
                        }
                        _ => BufferBackingList::Empty,
                    };
                    ColumnVector::new(
                        LogicalType::Utf8,
                        ColumnData::StringView {
                            views: core::mem::replace(views, Vec::with_capacity(cap)),
                            buffers,
                        },
                    )
                }
            })
            .collect();
        let (batch_len, seq) = (core::mem::take(len), batches.len() as u64);
        batches.push(make_batch(columns, batch_len, seq, None));
    }
}

pub(crate) fn finalize_fast_schema(
    sheet_name: &str,
    hdr: bool,
    headers: &[String],
    ncols: usize,
    batches: &[OwnedBatch],
) -> SheetSchema {
    let columns = (0..ncols.max(headers.len()))
        .map(|c| SheetColumn {
            name: headers
                .get(c)
                .filter(|h| !h.is_empty())
                .cloned()
                .unwrap_or_else(|| col_to_letters(c as u32)),
            logical_type: batches
                .first()
                .map_or(LogicalType::Null, |b| b.columns[c].logical_type.clone()),
        })
        .collect();
    SheetSchema {
        sheet_name: sheet_name.to_string(),
        columns,
        has_header: hdr,
    }
}

pub(crate) fn apply_merge_ranges(
    cells: &mut BTreeMap<CellCoord, CellData>,
    max_row: &mut u32,
    max_col: &mut u32,
    merges: &[(CellCoord, CellCoord)],
    total_mat_bytes: &mut usize,
    mat_limit: usize,
    limits: &SheetLimits,
) -> Result<(), SheetError> {
    let mut filled = 0u64;
    for &(tl, br) in merges {
        let Some(val) = (tl.row <= br.row && tl.col <= br.col)
            .then(|| cells.get(&tl))
            .flatten()
            .filter(|cd| !matches!(cd.value, CellValue::Empty))
            .map(|cd| cd.value.clone())
        else {
            continue;
        };
        if br.row as usize >= limits.max_rows || br.col as usize >= limits.max_cols {
            return Err(SheetError::LimitExceeded("merged range exceeds limits"));
        }
        let area = (u64::from(br.row - tl.row) + 1)
            .saturating_mul(u64::from(br.col - tl.col) + 1)
            .saturating_sub(1);
        filled = filled.saturating_add(area);
        if filled > limits.max_dense_cells as u64 {
            return Err(SheetError::LimitExceeded(
                "merged range exceeds max_dense_cells",
            ));
        }
        let per_cell = 112usize.saturating_add(match &val {
            CellValue::Str(s) | CellValue::Error(s) => s.len(),
            _ => 0,
        });
        for r in tl.row..=br.row {
            for c in tl.col..=br.col {
                let dst = CellCoord::new(r, c);
                if dst == tl
                    || cells.get(&dst).is_some_and(|cd| {
                        !matches!(cd.value, CellValue::Empty) || cd.formula.is_some()
                    })
                {
                    continue;
                }
                charge_sheet_bytes(
                    total_mat_bytes,
                    per_cell,
                    mat_limit,
                    "merged range exceeds memory budget",
                )?;
                (*max_row, *max_col) = ((*max_row).max(r + 1), (*max_col).max(c + 1));
                cells.insert(dst, CellData::value(val.clone()));
            }
        }
    }
    Ok(())
}

fn merge_ranges(ranges: &mut Vec<(u32, u32)>) {
    ranges.sort_unstable();
    let mut w = 0usize;
    for i in 1..ranges.len() {
        let (lo, hi) = ranges[i];
        if lo <= ranges[w].1.saturating_add(1) {
            ranges[w].1 = ranges[w].1.max(hi);
        } else {
            w += 1;
            ranges[w] = (lo, hi);
        }
    }
    ranges.truncate((w + 1).min(ranges.len()));
}

#[inline]
fn remap_coord(x: u32, hidden: &[(u32, u32)]) -> Option<u32> {
    let mut shift = 0u32;
    for &(lo, hi) in hidden {
        if x < lo {
            break;
        }
        if x <= hi {
            return None;
        }
        shift = shift.saturating_add(hi - lo + 1);
    }
    Some(x - shift)
}

pub(crate) fn compact_hidden_ranges(
    cells: &mut BTreeMap<CellCoord, CellData>,
    max_row: &mut u32,
    max_col: &mut u32,
    hidden_rows: &mut Vec<(u32, u32)>,
    hidden_cols: &mut Vec<(u32, u32)>,
) {
    if hidden_rows.is_empty() && hidden_cols.is_empty() {
        return;
    }
    merge_ranges(hidden_rows);
    merge_ranges(hidden_cols);
    let (mut next, mut nr_max, mut nc_max) = (BTreeMap::new(), 0u32, 0u32);
    for (coord, cd) in core::mem::take(cells) {
        if let (Some(r), Some(c)) = (
            remap_coord(coord.row, hidden_rows),
            remap_coord(coord.col, hidden_cols),
        ) {
            (nr_max, nc_max) = (nr_max.max(r + 1), nc_max.max(c + 1));
            next.insert(CellCoord::new(r, c), cd);
        }
    }
    (*cells, *max_row, *max_col) = (next, nr_max, nc_max);
}

/// Zero-based `(row, col)` cell coordinate ordered in row-major order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct CellCoord {
    /// Zero-based row index (`0` = Excel row `1`).
    pub row: u32,
    /// Zero-based column index (`0` = column `A`).
    pub col: u32,
}

impl CellCoord {
    /// Creates a new zero-based [`CellCoord`].
    #[inline]
    #[must_use]
    pub const fn new(row: u32, col: u32) -> Self {
        Self { row, col }
    }
}

/// Converts a zero-based column index (`0` -> `"A"`, `26` -> `"AA"`) to Excel column letters.
#[must_use]
fn col_to_letters(mut col: u32) -> String {
    let (mut buf, mut len) = ([0u8; 8], 0usize);
    loop {
        buf[len] = b'A' + (col % 26) as u8;
        len += 1;
        if col < 26 {
            break;
        }
        col = col / 26 - 1;
    }
    buf[..len].reverse();
    String::from_utf8(buf[..len].to_vec()).unwrap_or_default()
}

/// Parses Excel column letters (`"A"` -> `0`, `"XFD"` -> `16383`).
#[doc(hidden)]
#[must_use]
pub fn letters_to_col(letters: &str) -> Option<u32> {
    if letters.is_empty() || letters.len() > 3 {
        return None;
    }
    let mut acc = 0u32;
    for b in letters.bytes() {
        let up = b.to_ascii_uppercase();
        if !up.is_ascii_uppercase() {
            return None;
        }
        acc = acc.checked_mul(26)?.checked_add(u32::from(up - b'A') + 1)?;
    }
    acc.checked_sub(1)
}

/// Parses an Excel A1 reference (`"A1"`, `"$B$12"`, `"XFD1048576"`) into a [`CellCoord`].
#[must_use]
pub fn parse_a1(s: &str) -> Option<CellCoord> {
    formula::parse_cell_ref_token(s, None).map(|c| CellCoord::new(c.row, c.col))
}

/// Formats a zero-based [`CellCoord`] as an Excel A1 reference (`(0, 0)` -> `"A1"`).
#[doc(hidden)]
#[must_use]
pub fn format_a1(coord: CellCoord) -> String {
    let mut out = col_to_letters(coord.col);
    out.push_str(&(u64::from(coord.row) + 1).to_string());
    out
}

/// Typed value stored in a spreadsheet cell.
#[derive(Debug, Clone, PartialEq)]
pub enum CellValue {
    /// Empty / null cell.
    Empty,
    /// Boolean value (`TRUE` / `FALSE`).
    Bool(bool),
    /// Exact 64-bit signed integer.
    Int(i64),
    /// IEEE-754 64-bit floating-point number.
    Float(f64),
    /// UTF-8 text string.
    Str(String),
    /// Calendar date as days since `1970-01-01` (Arrow `Date32`).
    Date(i32),
    /// Timestamp as microseconds since `1970-01-01T00:00:00` (Arrow `Timestamp64(Microsecond, 0)`).
    Timestamp(i64),
    /// Spreadsheet error value (e.g. `#DIV/0!`, `#REF!`, `#CYCLE!`).
    Error(String),
}

/// Complete cell payload combining cached value, optional formula, and optional XLSX style ID.
#[derive(Debug, Clone, PartialEq)]
pub struct CellData {
    /// Cached or literal cell value.
    pub value: CellValue,
    /// Optional normalized formula body (without leading `=`).
    pub formula: Option<String>,
    /// Optional original XLSX `<cellXfs>` style index (`s="..."`).
    pub style_id: Option<u32>,
}

impl CellData {
    /// Creates a plain literal value cell with no formula or style.
    #[inline]
    #[must_use]
    pub const fn value(value: CellValue) -> Self {
        Self {
            value,
            formula: None,
            style_id: None,
        }
    }

    /// Creates a formula cell with an optional precomputed cached value.
    #[inline]
    #[must_use]
    pub fn formula(formula: impl Into<String>, cached: CellValue) -> Self {
        Self {
            value: cached,
            formula: Some(formula.into()),
            style_id: None,
        }
    }
}

/// Worksheet metadata discovered from `xl/workbook.xml` or ODS `content.xml`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SheetInfo {
    /// Worksheet display name.
    pub name: String,
    /// Archive member path (e.g. `xl/worksheets/sheet1.xml` or `content.xml`).
    pub path: String,
    /// Zero-based worksheet index in workbook order.
    pub index: usize,
    /// Whether the worksheet is marked hidden or veryHidden.
    pub hidden: bool,
}

/// Sparse worksheet grid containing all non-empty or formula-bearing cells.
#[derive(Debug, Clone, PartialEq)]
pub struct SheetData {
    /// Worksheet display name.
    pub name: String,
    /// Non-empty / formula cells keyed by zero-based `(row, col)` coordinate.
    pub cells: BTreeMap<CellCoord, CellData>,
    /// Row count (`max_row + 1`, `0` if empty).
    pub num_rows: u32,
    /// Column count (`max_col + 1`, `0` if empty).
    pub num_cols: u32,
}

impl SheetData {
    /// Creates an empty worksheet named `name`.
    #[must_use]
    pub fn new(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            cells: BTreeMap::new(),
            num_rows: 0,
            num_cols: 0,
        }
    }

    /// Looks up cell data at zero-based `(row, col)`.
    #[inline]
    #[must_use]
    pub fn get(&self, row: u32, col: u32) -> Option<&CellData> {
        self.cells.get(&CellCoord { row, col })
    }

    /// Looks up cell value at zero-based `(row, col)`, returning [`CellValue::Empty`] when absent.
    #[inline]
    #[must_use]
    pub fn value_at(&self, row: u32, col: u32) -> &CellValue {
        self.get(row, col).map_or(&CellValue::Empty, |c| &c.value)
    }

    /// Inserts or replaces a cell at `(row, col)`, updating `num_rows` and `num_cols`.
    pub fn set(&mut self, row: u32, col: u32, cell: CellData) {
        self.num_rows = self.num_rows.max(row.saturating_add(1));
        self.num_cols = self.num_cols.max(col.saturating_add(1));
        self.cells.insert(CellCoord { row, col }, cell);
    }
}

/// In-memory workbook model shared across readers, formula recalculation, and fresh writers.
#[derive(Debug, Clone, PartialEq)]
pub struct WorkbookData {
    /// Source or target format (`Xlsx` or `Ods`).
    pub format: SheetFormat,
    /// Whether XLSX 1904 serial date epoch is active.
    pub date_1904: bool,
    /// Ordered worksheets in the workbook.
    pub sheets: Vec<SheetData>,
}

impl WorkbookData {
    /// Creates an empty workbook for `format`.
    #[must_use]
    pub fn new(format: SheetFormat) -> Self {
        Self {
            format,
            date_1904: false,
            sheets: Vec::new(),
        }
    }
}

/// Column header name and inferred Arrow [`LogicalType`] in a [`SheetSchema`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SheetColumn {
    /// Column name (from row 0 when `has_header` is true, or `A`, `B`, `C`, ... otherwise).
    pub name: String,
    /// Inferred columnar [`LogicalType`].
    pub logical_type: LogicalType,
}

/// Resolved tabular schema for a worksheet scan.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SheetSchema {
    /// Source worksheet name.
    pub sheet_name: String,
    /// Ordered columns.
    pub columns: Vec<SheetColumn>,
    /// Whether row 0 was consumed as header names.
    pub has_header: bool,
}

/// Detects whether a ZIP byte slice is an `.xlsx`/`.xlsm` or `.ods` workbook.
fn detect_format(bytes: &[u8], limits: &SheetLimits) -> Result<SheetFormat, SheetError> {
    let archive = IoZipArchive::open(bytes, limits.zip_limits())?;
    if archive.find_entry("xl/workbook.xml").is_some() {
        Ok(SheetFormat::Xlsx)
    } else if archive.find_entry("content.xml").is_some() {
        Ok(SheetFormat::Ods)
    } else {
        Err(SheetError::InvalidFormat(
            "ZIP archive is neither XLSX (missing xl/workbook.xml) nor ODS (missing content.xml)",
        ))
    }
}

/// Streaming reader for `.xlsx`, `.xlsm`, and `.ods` workbooks.
pub struct SheetReader<'a> {
    archive: IoZipArchive<'a>,
    format: SheetFormat,
    date_1904: bool,
    sheets: Vec<SheetInfo>,
    ods_content: Option<Vec<u8>>,
    limits: SheetLimits,
}

impl<'a> SheetReader<'a> {
    /// Opens an `.xlsx`, `.xlsm`, or `.ods` workbook with default [`SheetLimits`].
    pub fn open(bytes: &'a [u8]) -> Result<Self, SheetError> {
        Self::open_with_limits(bytes, SheetLimits::default())
    }

    /// Opens an `.xlsx`, `.xlsm`, or `.ods` workbook with explicit [`SheetLimits`].
    pub fn open_with_limits(bytes: &'a [u8], limits: SheetLimits) -> Result<Self, SheetError> {
        let archive = IoZipArchive::open(bytes, limits.zip_limits())?;
        let (format, date_1904, sheets, ods_content) =
            if archive.find_entry("xl/workbook.xml").is_some() {
                let (d, s) = parse_workbook_meta(&archive, &limits)?;
                (SheetFormat::Xlsx, d, s, None)
            } else if archive.find_entry("content.xml").is_some() {
                let (content, s) = open_ods_content(&archive, &limits)?;
                (SheetFormat::Ods, false, s, Some(content))
            } else {
                return Err(SheetError::InvalidFormat(
                    "ZIP archive is neither XLSX nor ODS",
                ));
            };
        Ok(Self {
            archive,
            format,
            date_1904,
            sheets,
            ods_content,
            limits,
        })
    }

    /// Detected container format (`Xlsx` or `Ods`).
    #[inline]
    #[must_use]
    pub const fn format(&self) -> SheetFormat {
        self.format
    }

    /// Whether the workbook declares the Excel 1904 serial date epoch.
    #[inline]
    #[must_use]
    pub const fn date_1904(&self) -> bool {
        self.date_1904
    }

    /// Discovered worksheet metadata entries in workbook order.
    #[inline]
    #[must_use]
    pub fn sheets(&self) -> &[SheetInfo] {
        &self.sheets
    }

    /// Returns worksheet display names in workbook order.
    #[must_use]
    pub fn sheet_names(&self) -> Vec<&str> {
        self.sheets.iter().map(|s| s.name.as_str()).collect()
    }

    /// Resolves a [`SheetSelector`] to its zero-based worksheet index.
    pub fn resolve_sheet(&self, sel: &SheetSelector) -> Result<usize, SheetError> {
        self.resolve_sheet_inner(sel, false)
    }

    fn resolve_sheet_inner(
        &self,
        sel: &SheetSelector,
        skip_hidden: bool,
    ) -> Result<usize, SheetError> {
        let visible = || {
            self.sheets
                .iter()
                .enumerate()
                .filter(|(_, s)| !skip_hidden || !s.hidden)
        };
        let not_found = |req: String| {
            let names: Vec<&str> = visible().map(|(_, s)| s.name.as_str()).collect();
            if names.is_empty() {
                SheetError::SheetNotFound(format!("{req} (workbook has no visible sheets)"))
            } else {
                SheetError::SheetNotFound(format!("{req} (available: {})", names.join(", ")))
            }
        };
        match sel {
            SheetSelector::First | SheetSelector::All => visible()
                .next()
                .map(|(i, _)| i)
                .ok_or_else(|| not_found(String::from("first sheet"))),
            SheetSelector::Index(i) => visible()
                .nth(*i)
                .map(|(idx, _)| idx)
                .ok_or_else(|| not_found(format!("index {i}"))),
            SheetSelector::Name(name) => visible()
                .find(|(_, s)| s.name.eq_ignore_ascii_case(name))
                .map(|(i, _)| i)
                .ok_or_else(|| not_found(name.clone())),
        }
    }

    fn ods_content_checked(&self, limits: &SheetLimits) -> Result<&[u8], SheetError> {
        let bytes = self
            .ods_content
            .as_deref()
            .ok_or(SheetError::InvalidFormat("ODS archive missing content.xml"))?;
        if bytes.len() > limits.max_uncompressed_bytes {
            return Err(SheetError::LimitExceeded(
                "ODS content.xml exceeds decompression budget",
            ));
        }
        Ok(bytes)
    }

    /// Reads all worksheets in the workbook (optionally evaluating formulas unless
    /// `opts.values_only` is `true`, and filtering hidden sheets when `opts.skip_hidden_sheets`
    /// is `true`).
    pub fn read_workbook(&self, opts: &SheetReadOptions) -> Result<WorkbookData, SheetError> {
        let flags = SheetParseFlags::from_opts(opts);
        let will_recalc = opts.evaluate_formulas && !opts.values_only;
        let skip_xlsx = opts.skip_hidden_sheets && !will_recalc && self.format == SheetFormat::Xlsx;
        let mut wb = match self.format {
            SheetFormat::Xlsx => read_xlsx_workbook(
                &self.archive,
                opts.date_1904_override,
                flags,
                skip_xlsx,
                &opts.limits,
            )?,
            SheetFormat::Ods => WorkbookData {
                format: SheetFormat::Ods,
                date_1904: false,
                sheets: parse_ods_content_xml(
                    self.ods_content_checked(&opts.limits)?,
                    None,
                    flags,
                    &opts.limits,
                )?,
            },
        };
        if will_recalc {
            let _ = recalculate_workbook(&mut wb, None, &opts.limits)?;
        }
        if opts.skip_hidden_sheets && !skip_xlsx {
            let mut keep = self.sheets.iter().map(|s| !s.hidden);
            wb.sheets.retain(|_| keep.next().unwrap_or(true));
        }
        Ok(wb)
    }

    /// Reads the single worksheet selected by `opts.sheet`.
    pub fn read_sheet(&self, opts: &SheetReadOptions) -> Result<SheetData, SheetError> {
        let idx = self.resolve_sheet_inner(&opts.sheet, opts.skip_hidden_sheets)?;
        if opts.evaluate_formulas && !opts.values_only {
            let mut full = opts.clone();
            full.skip_hidden_sheets = false;
            return Ok(self.read_workbook(&full)?.sheets.swap_remove(idx));
        }
        let flags = SheetParseFlags::from_opts(opts);
        match self.format {
            SheetFormat::Xlsx => read_xlsx_single_sheet(
                &self.archive,
                &self.sheets[idx],
                opts.date_1904_override.unwrap_or(self.date_1904),
                flags,
                &opts.limits,
            ),
            SheetFormat::Ods => {
                let bytes = self.ods_content_checked(&opts.limits)?;
                parse_ods_content_xml(bytes, Some(idx), flags, &opts.limits)?
                    .pop()
                    .ok_or_else(|| SheetError::SheetNotFound(format!("index {idx}")))
            }
        }
    }

    /// Reads the selected worksheet directly into inferred [`SheetSchema`] + Arrow [`OwnedBatch`]es.
    pub fn read_batches(
        &self,
        opts: &SheetReadOptions,
    ) -> Result<(SheetSchema, Vec<OwnedBatch>), SheetError> {
        if !opts.evaluate_formulas || opts.values_only {
            let idx = self.resolve_sheet_inner(&opts.sheet, opts.skip_hidden_sheets)?;
            let flags = SheetParseFlags::from_opts(opts);
            match self.format {
                SheetFormat::Xlsx => {
                    return xlsx::read_xlsx_batches(
                        &self.archive,
                        &self.sheets[idx],
                        opts.date_1904_override.unwrap_or(self.date_1904),
                        opts.has_header,
                        opts.header_row,
                        flags,
                        &opts.limits,
                    );
                }
                SheetFormat::Ods => {
                    let bytes = self.ods_content_checked(&opts.limits)?;
                    return read_ods_batches_bytes_checked(
                        bytes,
                        idx,
                        &self.sheets[idx].name,
                        opts.has_header,
                        opts.header_row,
                        flags,
                        &opts.limits,
                        true,
                    );
                }
            }
        }
        let sheet = self.read_sheet(opts)?;
        sheet_to_batches_with_options(&sheet, opts)
    }

    /// Validates all worksheets (or the single selected worksheet) using the streaming batch path
    /// whenever formula evaluation is not requested, avoiding full DOM workbook materialization.
    pub fn validate(&self, opts: &SheetReadOptions, all_sheets: bool) -> Result<(), SheetError> {
        if opts.evaluate_formulas && !opts.values_only {
            return if all_sheets {
                self.read_workbook(opts).map(|_| ())
            } else {
                self.read_sheet(opts).map(|_| ())
            };
        }
        if !all_sheets {
            return self.read_batches(opts).map(|_| ());
        }
        let flags = SheetParseFlags::from_opts(opts);
        if self.format == SheetFormat::Ods && self.sheets.len() > 1 {
            let bytes = self.ods_content_checked(&opts.limits)?;
            return parse_ods_content_xml(bytes, None, flags, &opts.limits).map(|_| ());
        }
        for (idx, info) in self.sheets.iter().enumerate() {
            if opts.skip_hidden_sheets && info.hidden {
                continue;
            }
            match self.format {
                SheetFormat::Xlsx => {
                    xlsx::read_xlsx_batches(
                        &self.archive,
                        info,
                        opts.date_1904_override.unwrap_or(self.date_1904),
                        opts.has_header,
                        opts.header_row,
                        flags,
                        &opts.limits,
                    )?;
                }
                SheetFormat::Ods => {
                    let bytes = self.ods_content_checked(&opts.limits)?;
                    read_ods_batches_bytes_checked(
                        bytes,
                        idx,
                        &info.name,
                        opts.has_header,
                        opts.header_row,
                        flags,
                        &opts.limits,
                        true,
                    )?;
                }
            }
        }
        Ok(())
    }

    /// Builds a [`SheetTableSource`] over the selected worksheet.
    pub fn to_table_source(&self, opts: &SheetReadOptions) -> Result<SheetTableSource, SheetError> {
        let (schema, batches) = self.read_batches(opts)?;
        Ok(SheetTableSource::new(schema, batches))
    }

    /// Projects the workbook (or the single worksheet selected by `opts.sheet` when
    /// [`SheetSelector::Index`] or [`SheetSelector::Name`]) into a flat preorder [`TreeTape`]
    /// (`{ "<sheet>": [ <rows...> ] }`).
    pub fn to_tree_tape(&self, opts: &SheetReadOptions) -> Result<TreeTape<'static>, SheetError> {
        let wb = match opts.sheet {
            SheetSelector::First | SheetSelector::All => self.read_workbook(opts)?,
            SheetSelector::Index(_) | SheetSelector::Name(_) => WorkbookData {
                format: self.format,
                sheets: vec![self.read_sheet(opts)?],
                date_1904: self.date_1904,
            },
        };
        workbook_to_tree_tape_with_options(&wb, opts)
    }

    /// Reads all worksheets in workbook order into a single multi-sheet [`TreeTape`]
    /// (`{ "<sheet1>": [ <rows...> ], "<sheet2>": [ <rows...> ] }`), ignoring `opts.sheet` and
    /// honoring `has_header`, `header_row`, `values_only`, `evaluate_formulas`,
    /// `date_1904_override`, and `limits`.
    pub fn read_all_sheets_tape(
        &self,
        opts: &SheetReadOptions,
    ) -> Result<TreeTape<'static>, SheetError> {
        let wb = self.read_workbook(opts)?;
        workbook_to_tree_tape_with_options(&wb, opts)
    }

    /// Parses an optional worksheet specifier (preferring a matching sheet name, falling back to
    /// a zero-based numeric index) into a [`SheetSelector`].
    #[must_use]
    pub fn select_sheet(&self, spec: Option<&str>) -> SheetSelector {
        let Some(name) = spec else {
            return SheetSelector::First;
        };
        let by_name = SheetSelector::Name(String::from(name));
        if self.resolve_sheet(&by_name).is_ok() {
            by_name
        } else if let Ok(idx) = name.parse::<usize>() {
            SheetSelector::Index(idx)
        } else {
            by_name
        }
    }

    /// Returns the active [`SheetLimits`] attached to this reader.
    #[inline]
    #[must_use]
    pub const fn limits(&self) -> SheetLimits {
        self.limits
    }
}

/// Columnar [`MorselSource`] streaming typed Arrow [`OwnedBatch`]es read from a spreadsheet sheet.
pub struct SheetTableSource {
    schema: SheetSchema,
    logical_schema: Vec<LogicalType>,
    batches: Arc<[OwnedBatch]>,
    predicates: ColumnPredicate,
    row_count: usize,
    next_idx: AtomicUsize,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<SheetTableSource>();
};

impl SheetTableSource {
    /// Constructs a [`SheetTableSource`] from a resolved [`SheetSchema`] and [`OwnedBatch`]es.
    #[must_use]
    pub fn new(schema: SheetSchema, batches: Vec<OwnedBatch>) -> Self {
        let logical_schema = schema
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        let row_count = batches.iter().map(VectorBatch::len).sum();
        Self {
            schema,
            logical_schema,
            batches: Arc::from(batches),
            predicates: ColumnPredicate::default(),
            row_count,
            next_idx: AtomicUsize::new(0),
        }
    }

    /// Attaches pushed [`ScanPredicate`] filters evaluated per batch during [`MorselSource`] scans.
    #[must_use]
    pub fn with_predicates(mut self, predicates: Vec<ScanPredicate>) -> Self {
        self.predicates = ColumnPredicate::new(predicates);
        self
    }

    /// Returns the resolved [`SheetSchema`].
    #[inline]
    #[must_use]
    pub fn sheet_schema(&self) -> &SheetSchema {
        &self.schema
    }

    /// Returns the total row count across all batches.
    #[inline]
    #[must_use]
    pub const fn row_count(&self) -> usize {
        self.row_count
    }

    /// Returns all materialized [`OwnedBatch`]es.
    #[inline]
    #[must_use]
    pub fn batches(&self) -> &[OwnedBatch] {
        &self.batches
    }

    /// Returns a projected [`SheetTableSource`] retaining only the requested zero-based columns.
    pub fn project(&self, projection: &[usize]) -> Result<Self, SheetError> {
        let columns: Vec<_> = projection
            .iter()
            .map(|&idx| {
                self.schema
                    .columns
                    .get(idx)
                    .cloned()
                    .ok_or(SheetError::InvalidFormat("projection column out of bounds"))
            })
            .collect::<Result<_, _>>()?;
        let proj_batches = self
            .batches
            .iter()
            .map(|b| {
                let cols = projection.iter().map(|&i| b.columns[i].clone()).collect();
                make_batch(cols, b.raw_len, b.batch_seq, b.sel.clone())
            })
            .collect();
        Ok(Self::new(
            SheetSchema {
                sheet_name: self.schema.sheet_name.clone(),
                columns,
                has_header: self.schema.has_header,
            },
            proj_batches,
        ))
    }
}

impl MorselSource<'static> for SheetTableSource {
    type Morsel = Option<usize>;
    type WorkerState = ();

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.logical_schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.batches.len().max(1)
    }
    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next_idx.fetch_add(1, Ordering::Relaxed);
        (idx < self.batches.len()).then_some(Some(idx))
    }
    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {}

    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        _state: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if cancel.is_cancelled() {
            return Err(SheetError::Cancelled.into());
        }
        let Some(idx) = morsel.take() else {
            return Ok(false);
        };
        let mut batch = self.batches[idx].clone();
        let mut sel_buf = Vec::new();
        self.predicates.apply_to_batch(&mut batch, &mut sel_buf);
        *out = batch;
        Ok(!out.is_empty())
    }
}

/// Opens an `.xlsx`, `.xlsm`, or `.ods` workbook from `bytes` and reads all worksheets in
/// workbook order into a single multi-sheet [`TreeTape`] (`{ "<sheet1>": [ <rows...> ], ... }`).
pub fn read_all_sheets_tape(
    bytes: &[u8],
    opts: &SheetReadOptions,
) -> Result<TreeTape<'static>, SheetError> {
    SheetReader::open_with_limits(bytes, opts.limits)?.read_all_sheets_tape(opts)
}

#[inline]
fn sheet_effective_cols(sheet: &SheetData, start_row: u32) -> usize {
    if start_row == 0 {
        return sheet.num_cols as usize;
    }
    let mut max_col = 0u32;
    for coord in sheet.cells.keys() {
        if coord.row >= start_row {
            max_col = max_col.max(coord.col.saturating_add(1));
        }
    }
    max_col as usize
}

/// Converts a [`SheetData`] into an inferred [`SheetSchema`] and chunked Arrow [`OwnedBatch`]es.
pub fn sheet_to_batches(
    sheet: &SheetData,
    has_header: bool,
    limits: &SheetLimits,
) -> Result<(SheetSchema, Vec<OwnedBatch>), SheetError> {
    sheet_to_batches_with_header_row(sheet, has_header, None, limits)
}

/// Converts a [`SheetData`] into an inferred [`SheetSchema`] and chunked Arrow [`OwnedBatch`]es
/// honoring `opts.has_header`, `opts.header_row`, and `opts.limits`.
pub fn sheet_to_batches_with_options(
    sheet: &SheetData,
    opts: &SheetReadOptions,
) -> Result<(SheetSchema, Vec<OwnedBatch>), SheetError> {
    sheet_to_batches_with_header_row(sheet, opts.has_header, opts.header_row, &opts.limits)
}

pub(crate) fn sheet_to_batches_with_header_row(
    sheet: &SheetData,
    has_header: bool,
    header_row: Option<u32>,
    limits: &SheetLimits,
) -> Result<(SheetSchema, Vec<OwnedBatch>), SheetError> {
    let start_row = header_row.unwrap_or(0);
    let ncols = sheet_effective_cols(sheet, start_row);
    let data_start_u64 = if has_header {
        u64::from(start_row) + 1
    } else {
        u64::from(start_row)
    };
    let data_rows = u64::from(sheet.num_rows).saturating_sub(data_start_u64) as usize;
    if (data_rows as u64).saturating_mul(ncols as u64) > limits.max_dense_cells as u64 {
        return Err(SheetError::LimitExceeded(
            "dense worksheet grid exceeds max_dense_cells budget",
        ));
    }
    let mut col_types = vec![LogicalType::Null; ncols];
    if data_rows > 0 {
        let data_start_row = data_start_u64 as u32;
        for (&coord, cd) in &sheet.cells {
            if coord.row >= data_start_row && (coord.col as usize) < ncols {
                col_types[coord.col as usize] =
                    merge_logical_type(&col_types[coord.col as usize], &cd.value);
            }
        }
    }
    let columns = col_types
        .iter()
        .enumerate()
        .map(|(c, logical_type)| SheetColumn {
            name: if has_header && sheet.num_rows > start_row {
                header_name_at(sheet, start_row, c as u32)
            } else {
                col_to_letters(c as u32)
            },
            logical_type: logical_type.clone(),
        })
        .collect();
    let schema = SheetSchema {
        sheet_name: sheet.name.clone(),
        columns,
        has_header,
    };
    if data_rows == 0 || ncols == 0 {
        return Ok((schema, Vec::new()));
    }
    let data_start_row = data_start_u64 as u32;
    let (mut batches, mut row_off) = (Vec::new(), 0usize);
    while row_off < data_rows {
        let chunk_len = (data_rows - row_off).min(BATCH_SIZE);
        let vecs = col_types
            .iter()
            .enumerate()
            .map(|(ci, ty)| {
                build_column_vector(
                    sheet,
                    data_start_row + row_off as u32,
                    chunk_len,
                    ci as u32,
                    ty,
                )
            })
            .collect();
        batches.push(make_batch(vecs, chunk_len, batches.len() as u64, None));
        row_off += chunk_len;
    }
    Ok((schema, batches))
}

const SHEET_TS_US: LogicalType = LogicalType::Timestamp64 {
    unit: TimeUnit::Microsecond,
    tz_id: 0,
};

pub(crate) fn make_batch(
    columns: Vec<ColumnVector<'static>>,
    raw_len: usize,
    batch_seq: u64,
    sel: Option<Vec<u32>>,
) -> OwnedBatch {
    VectorBatch {
        columns,
        sel,
        raw_len,
        batch_seq,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    }
}

pub(crate) fn format_cell_value(v: &CellValue, upper_bool: bool) -> String {
    match v {
        CellValue::Empty => String::new(),
        CellValue::Bool(b) => String::from(match (*b, upper_bool) {
            (true, true) => "TRUE",
            (false, true) => "FALSE",
            (true, false) => "true",
            (false, false) => "false",
        }),
        CellValue::Int(i) => format!("{i}"),
        CellValue::Float(f) => format!("{f}"),
        CellValue::Str(s) | CellValue::Error(s) => s.clone(),
        CellValue::Date(d) => format_date32_iso(*d),
        CellValue::Timestamp(us) => format_timestamp_us_iso(*us),
    }
}

fn header_name_at(sheet: &SheetData, row: u32, col: u32) -> String {
    let s = format_cell_value(sheet.value_at(row, col), false);
    if s.is_empty() { col_to_letters(col) } else { s }
}

fn merge_logical_type(cur: &LogicalType, val: &CellValue) -> LogicalType {
    let inc = match val {
        CellValue::Empty => return cur.clone(),
        CellValue::Bool(_) => LogicalType::Bool,
        CellValue::Int(_) => LogicalType::Int64,
        CellValue::Float(_) => LogicalType::Float64,
        CellValue::Date(_) => LogicalType::Date32,
        CellValue::Timestamp(_) => SHEET_TS_US,
        CellValue::Str(_) | CellValue::Error(_) => LogicalType::Utf8,
    };
    match (cur, &inc) {
        (LogicalType::Null, _) => inc,
        (a, b) if a == b => inc,
        (LogicalType::Int64, LogicalType::Float64) | (LogicalType::Float64, LogicalType::Int64) => {
            LogicalType::Float64
        }
        (LogicalType::Date32, LogicalType::Timestamp64 { .. })
        | (LogicalType::Timestamp64 { .. }, LogicalType::Date32) => SHEET_TS_US,
        _ => LogicalType::Utf8,
    }
}

fn build_column_vector(
    sheet: &SheetData,
    start_row: u32,
    len: usize,
    col: u32,
    ty: &LogicalType,
) -> ColumnVector<'static> {
    let fallback = |target: LogicalType| {
        ColumnVector::new(
            target,
            ColumnData::Constant {
                value: ScalarValue::Null,
                len,
            },
        )
    };
    let build_prim = |target: LogicalType| -> Result<ColumnVector<'static>, PackError> {
        macro_rules! prim_col {
            ($elem:ty, $wrap:path, |$v:ident| $map:expr) => {{
                let mut b = PrimColBuilder::<$elem>::new(len, None)?;
                for i in 0..len {
                    match sheet.value_at(start_row + i as u32, col) {
                        CellValue::Empty => b.push_null(),
                        $v => b.push($map),
                    }
                }
                Ok(b.finish(target, $wrap))
            }};
        }
        match target {
            LogicalType::Null => Ok(fallback(LogicalType::Null)),
            LogicalType::Bool => prim_col!(u8, ColumnData::FlatBool, |v| {
                u8::from(matches!(v, CellValue::Bool(true)))
            }),
            LogicalType::Int64 => prim_col!(i64, ColumnData::FlatI64, |v| match *v {
                CellValue::Int(x) => x,
                _ => 0,
            }),
            LogicalType::Float64 => prim_col!(f64, ColumnData::FlatF64, |v| match *v {
                CellValue::Float(x) => x,
                CellValue::Int(x) => x as f64,
                _ => 0.0,
            }),
            LogicalType::Date32 => prim_col!(i32, ColumnData::FlatI32, |v| match *v {
                CellValue::Date(d) => d,
                _ => 0,
            }),
            LogicalType::Timestamp64 { unit, .. } => {
                prim_col!(i64, ColumnData::FlatI64, |v| match *v {
                    CellValue::Timestamp(us) => TimeUnit::Microsecond
                        .convert_ticks(us, unit)
                        .unwrap_or(if us < 0 { i64::MIN } else { i64::MAX }),
                    CellValue::Date(d) => TimeUnit::Second
                        .convert_ticks(i64::from(d) * 86_400, unit)
                        .unwrap_or(if d < 0 { i64::MIN } else { i64::MAX }),
                    _ => 0,
                })
            }
            _ => {
                let mut b = BytesColBuilder::new(len, PackGrowth::DEFAULT_FIXED_1M, None)?;
                for i in 0..len {
                    match sheet.value_at(start_row + i as u32, col) {
                        CellValue::Empty => b.push_null(),
                        CellValue::Str(s) | CellValue::Error(s) => b.push_bytes(s.as_bytes())?,
                        v => b.push_bytes(format_cell_value(v, false).as_bytes())?,
                    }
                }
                b.finish(LogicalType::Utf8)
            }
        }
    };
    let target = match ty {
        LogicalType::Null
        | LogicalType::Bool
        | LogicalType::Int64
        | LogicalType::Float64
        | LogicalType::Date32
        | LogicalType::Timestamp64 { .. } => ty.clone(),
        _ => LogicalType::Utf8,
    };
    build_prim(target.clone()).unwrap_or_else(|_| fallback(target))
}

pub(crate) fn pack_sv(b: &[u8], slab: &mut Vec<u8>) -> StringView {
    StringView::try_new_inline(b).unwrap_or_else(|| {
        let off = slab.len() as u32;
        slab.extend_from_slice(b);
        StringView::new_outline(b, 0, off)
    })
}

/// Projects a [`WorkbookData`] into a flat preorder [`TreeTape`] (`{ "<sheet>": [ <rows...> ] }`).
pub fn workbook_to_tree_tape(
    wb: &WorkbookData,
    has_header: bool,
    limits: &SheetLimits,
) -> Result<TreeTape<'static>, SheetError> {
    workbook_to_tree_tape_with_header_row(wb, has_header, None, limits)
}

/// Projects a [`WorkbookData`] into a flat preorder [`TreeTape`] (`{ "<sheet>": [ <rows...> ] }`)
/// honoring `opts.has_header`, `opts.header_row`, and `opts.limits`.
pub fn workbook_to_tree_tape_with_options(
    wb: &WorkbookData,
    opts: &SheetReadOptions,
) -> Result<TreeTape<'static>, SheetError> {
    workbook_to_tree_tape_with_header_row(wb, opts.has_header, opts.header_row, &opts.limits)
}

fn workbook_to_tree_tape_with_header_row(
    wb: &WorkbookData,
    has_header: bool,
    header_row: Option<u32>,
    limits: &SheetLimits,
) -> Result<TreeTape<'static>, SheetError> {
    let max_bytes = limits.max_uncompressed_bytes;
    let start_row = header_row.unwrap_or(0);
    let data_start_u64 = if has_header {
        u64::from(start_row) + 1
    } else {
        u64::from(start_row)
    };
    let mut total_cells = 0u64;
    let mut est_bytes = 16usize; // root Object node
    let mut sheet_meta: Vec<(usize, u32, Vec<String>)> = Vec::with_capacity(wb.sheets.len());
    for sh in &wb.sheets {
        let ncols = sheet_effective_cols(sh, start_row);
        let data_rows = u64::from(sh.num_rows).saturating_sub(data_start_u64) as u32;
        let cells = u64::from(data_rows).saturating_mul(ncols as u64);
        total_cells = total_cells.saturating_add(cells);
        if total_cells > limits.max_dense_cells as u64 {
            return Err(SheetError::LimitExceeded(
                "workbook dense grid exceeds max_dense_cells budget",
            ));
        }
        let headers: Vec<String> = if has_header && sh.num_rows > start_row {
            (0..ncols)
                .map(|c| header_name_at(sh, start_row, c as u32))
                .collect()
        } else {
            Vec::new()
        };
        let header_row_bytes: usize = headers
            .iter()
            .map(|h| 16usize.saturating_add(h.len()))
            .fold(0, usize::saturating_add);
        let row_overhead = 16usize
            .saturating_add(header_row_bytes)
            .saturating_add(ncols.saturating_mul(16));
        let sheet_est = (data_rows as usize)
            .checked_mul(row_overhead)
            .and_then(|b| b.checked_add(32usize.saturating_add(sh.name.len())))
            .ok_or(SheetError::LimitExceeded(
                "workbook tree tape exceeds byte budget",
            ))?;
        est_bytes = est_bytes
            .checked_add(sheet_est)
            .filter(|&b| b <= max_bytes)
            .ok_or(SheetError::LimitExceeded(
                "workbook tree tape exceeds byte budget",
            ))?;
        sheet_meta.push((ncols, data_rows, headers));
    }

    let mut sink = TapeSink::new(&[]);
    let mut regs = sink.init_regs();
    let mut emitted_bytes = 0usize;
    let res = (|| -> Result<(), SheetError> {
        let mut charge = |n: usize| -> Result<(), SheetError> {
            emitted_bytes = emitted_bytes.saturating_add(n);
            (emitted_bytes <= max_bytes)
                .then_some(())
                .ok_or(SheetError::LimitExceeded(
                    "workbook tree tape exceeds byte budget",
                ))
        };
        macro_rules! step {
            ($call:expr) => {{
                let (r, act) = $call;
                regs = r;
                if act != SinkAction::Continue {
                    return Err(SheetError::OutOfMemory);
                }
            }};
        }
        charge(16)?;
        step!(sink.on_open(regs, 0, NodeKind::Object, NodeRole::Value));
        for (sh, (ncols, data_rows, headers)) in wb.sheets.iter().zip(sheet_meta.iter()) {
            charge(32usize.saturating_add(sh.name.len()))?;
            step!(sink.on_scalar_bytes(
                regs,
                sh.name.as_bytes(),
                NodeKind::String,
                NodeRole::Key,
                0
            ));
            step!(sink.on_open(regs, 0, NodeKind::Array, NodeRole::Value));
            if *data_rows > 0 {
                let row_kind = if has_header {
                    NodeKind::Object
                } else {
                    NodeKind::Array
                };
                for row in (data_start_u64 as u32)..sh.num_rows {
                    charge(16)?;
                    step!(sink.on_open(regs, 0, row_kind, NodeRole::Value));
                    for col in 0..(*ncols as u32) {
                        if has_header {
                            let h = &headers[col as usize];
                            charge(16usize.saturating_add(h.len()))?;
                            step!(sink.on_scalar_bytes(
                                regs,
                                h.as_bytes(),
                                NodeKind::String,
                                NodeRole::Key,
                                0
                            ));
                        }
                        match sh.value_at(row, col) {
                            CellValue::Str(s) | CellValue::Error(s) => {
                                charge(16usize.saturating_add(s.len()))?;
                                step!(sink.on_scalar_bytes(
                                    regs,
                                    s.as_bytes(),
                                    NodeKind::String,
                                    NodeRole::Value,
                                    0
                                ));
                            }
                            other => {
                                charge(16)?;
                                let (d, aux, k) = match other {
                                    CellValue::Empty => (0, 0, NodeKind::Null),
                                    CellValue::Bool(b) => {
                                        (0, 0, if *b { NodeKind::True } else { NodeKind::False })
                                    }
                                    CellValue::Int(i) => (*i as u64, 0, NodeKind::Int),
                                    CellValue::Float(f) => (f.to_bits(), 0, NodeKind::Float),
                                    CellValue::Date(d) => {
                                        (i64::from(*d) as u64, 0, NodeKind::Date32)
                                    }
                                    CellValue::Timestamp(us) => (
                                        *us as u64,
                                        (TimeUnit::Microsecond as u32) << 16,
                                        NodeKind::Timestamp64,
                                    ),
                                    CellValue::Str(_) | CellValue::Error(_) => unreachable!(),
                                };
                                step!(sink.on_typed_scalar(regs, d, aux, k, NodeRole::Value, 0));
                            }
                        }
                    }
                    step!(sink.on_close(regs, 0, row_kind));
                }
            }
            step!(sink.on_close(regs, 0, NodeKind::Array));
        }
        step!(sink.on_close(regs, 0, NodeKind::Object));
        Ok(())
    })();
    sink.finish_regs(regs);
    res?;
    Ok(sink.finish(0)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set_str(sh: &mut SheetData, r: u32, c: u32, s: &str) {
        sh.set(r, c, CellData::value(CellValue::Str(s.into())));
    }

    fn set_int(sh: &mut SheetData, r: u32, c: u32, n: i64) {
        sh.set(r, c, CellData::value(CellValue::Int(n)));
    }

    fn cell_sc(b: &OwnedBatch, col: usize, row: usize) -> ScalarValue {
        b.columns[col].slice_row_typed_scalar(row)
    }

    fn build_banner_and_formula_workbook(fmt: SheetFormat) -> Vec<u8> {
        let mut wb = WorkbookData::new(fmt);

        // Sheet 1 ("Sales"): 2 banner rows (rows 0..2), header on row 2, data on rows 3..5.
        let mut s1 = SheetData::new("Sales");
        set_str(&mut s1, 0, 0, "Quarterly Report");
        set_str(&mut s1, 0, 3, "Banner Note");
        set_str(&mut s1, 2, 0, "item");
        set_str(&mut s1, 2, 1, "qty");
        set_str(&mut s1, 2, 2, "total");
        set_str(&mut s1, 3, 0, "apple");
        set_int(&mut s1, 3, 1, 10);
        s1.set(3, 2, CellData::formula("B4*2", CellValue::Int(999)));
        set_str(&mut s1, 4, 0, "pear");
        set_int(&mut s1, 4, 1, 5);
        s1.set(4, 2, CellData::formula("B5*2", CellValue::Empty));
        wb.sheets.push(s1);

        // Sheet 2 ("Summary"): 2 banner rows, header on row 2, 1 data row on row 3.
        let mut s2 = SheetData::new("Summary");
        set_str(&mut s2, 0, 0, "Summary Banner");
        set_str(&mut s2, 2, 0, "metric");
        set_str(&mut s2, 2, 1, "val");
        set_str(&mut s2, 3, 0, "count");
        set_int(&mut s2, 3, 1, 2);
        wb.sheets.push(s2);

        match fmt {
            SheetFormat::Xlsx => write_xlsx_workbook(&wb).unwrap(),
            SheetFormat::Ods => write_ods_workbook(&wb).unwrap(),
        }
    }

    #[test]
    fn sheet_read_options_header_row_xlsx_and_ods() {
        for fmt in [SheetFormat::Xlsx, SheetFormat::Ods] {
            let bytes = build_banner_and_formula_workbook(fmt);
            let reader = SheetReader::open(&bytes).unwrap();

            let opts = SheetReadOptions {
                header_row: Some(2),
                ..Default::default()
            };
            let (schema, batches) = reader.read_batches(&opts).unwrap();
            let col_names: Vec<&str> = schema.columns.iter().map(|c| c.name.as_str()).collect();
            assert_eq!(col_names, vec!["item", "qty", "total"], "fmt={fmt:?}");
            assert_eq!(batches.len(), 1, "fmt={fmt:?}");
            assert_eq!(batches[0].len(), 2, "fmt={fmt:?}");
            assert_eq!(
                cell_sc(&batches[0], 0, 0),
                ScalarValue::Utf8("apple".into())
            );
            assert_eq!(cell_sc(&batches[0], 1, 0), ScalarValue::Int64(10));
            assert_eq!(cell_sc(&batches[0], 0, 1), ScalarValue::Utf8("pear".into()));
            assert_eq!(cell_sc(&batches[0], 1, 1), ScalarValue::Int64(5));

            let opts_nohdr = SheetReadOptions {
                has_header: false,
                header_row: Some(2),
                ..Default::default()
            };
            let (nohdr_schema, nohdr_batches) = reader.read_batches(&opts_nohdr).unwrap();
            let nohdr_names: Vec<&str> = nohdr_schema
                .columns
                .iter()
                .map(|c| c.name.as_str())
                .collect();
            assert_eq!(nohdr_names, vec!["A", "B", "C"], "fmt={fmt:?}");
            assert_eq!(nohdr_batches[0].len(), 3, "fmt={fmt:?}");
            assert_eq!(
                cell_sc(&nohdr_batches[0], 0, 0),
                ScalarValue::Utf8("item".into())
            );

            for past in [10u32, u32::MAX] {
                let (s_empty, b_empty) = reader
                    .read_batches(&SheetReadOptions {
                        header_row: Some(past),
                        ..Default::default()
                    })
                    .unwrap();
                assert!(s_empty.columns.is_empty(), "fmt={fmt:?} past={past}");
                assert!(b_empty.is_empty(), "fmt={fmt:?} past={past}");
            }
        }
    }

    #[test]
    fn sheet_read_options_values_only_xlsx_and_ods() {
        for fmt in [SheetFormat::Xlsx, SheetFormat::Ods] {
            let bytes = build_banner_and_formula_workbook(fmt);
            let reader = SheetReader::open(&bytes).unwrap();

            let evaluated = reader
                .read_sheet(&SheetReadOptions {
                    evaluate_formulas: true,
                    ..Default::default()
                })
                .unwrap();
            assert_eq!(
                evaluated.get(3, 2).unwrap().formula.as_deref(),
                Some("B4*2")
            );
            assert_eq!(evaluated.value_at(3, 2), &CellValue::Int(20), "fmt={fmt:?}");
            assert_eq!(evaluated.value_at(4, 2), &CellValue::Int(10), "fmt={fmt:?}");

            let val_only_opts = SheetReadOptions {
                evaluate_formulas: true,
                values_only: true,
                header_row: Some(2),
                ..Default::default()
            };
            let sh = reader.read_sheet(&val_only_opts).unwrap();
            assert!(
                sh.cells.values().all(|cd| cd.formula.is_none()),
                "formula should be stripped under values_only (fmt={fmt:?})"
            );
            assert_eq!(sh.value_at(3, 2), &CellValue::Int(999), "fmt={fmt:?}");
            assert_eq!(sh.value_at(4, 2), &CellValue::Empty, "fmt={fmt:?}");

            let (_, batches) = reader.read_batches(&val_only_opts).unwrap();
            assert_eq!(
                cell_sc(&batches[0], 2, 0),
                ScalarValue::Int64(999),
                "fmt={fmt:?}"
            );
            assert_eq!(cell_sc(&batches[0], 2, 1), ScalarValue::Null, "fmt={fmt:?}");
        }
    }

    #[test]
    fn sheet_read_options_all_sheets_tape_xlsx_and_ods() {
        for fmt in [SheetFormat::Xlsx, SheetFormat::Ods] {
            let bytes = build_banner_and_formula_workbook(fmt);
            let opts = SheetReadOptions {
                sheet: SheetSelector::All,
                header_row: Some(2),
                values_only: true,
                ..Default::default()
            };

            let tape_via_selector = SheetReader::open(&bytes)
                .unwrap()
                .to_tree_tape(&opts)
                .unwrap();
            let tape_via_helper = read_all_sheets_tape(&bytes, &opts).unwrap();

            for tape in [&tape_via_selector, &tape_via_helper] {
                let ScalarValue::Struct(sheets) = tape.to_scalar(0) else {
                    panic!("expected multi-sheet Struct root for {fmt:?}");
                };
                assert_eq!(sheets.len(), 2, "fmt={fmt:?}");
                assert_eq!(&*sheets[0].0, "Sales");
                assert_eq!(&*sheets[1].0, "Summary");

                let ScalarValue::List(sales_rows) = &sheets[0].1 else {
                    panic!("expected Sales row list");
                };
                assert_eq!(
                    sales_rows,
                    &vec![
                        ScalarValue::Struct(vec![
                            ("item".into(), ScalarValue::Utf8("apple".into())),
                            ("qty".into(), ScalarValue::Int64(10)),
                            ("total".into(), ScalarValue::Int64(999)),
                        ]),
                        ScalarValue::Struct(vec![
                            ("item".into(), ScalarValue::Utf8("pear".into())),
                            ("qty".into(), ScalarValue::Int64(5)),
                            ("total".into(), ScalarValue::Null),
                        ]),
                    ],
                    "fmt={fmt:?}"
                );

                let ScalarValue::List(summary_rows) = &sheets[1].1 else {
                    panic!("expected Summary row list");
                };
                assert_eq!(
                    summary_rows,
                    &vec![ScalarValue::Struct(vec![
                        ("metric".into(), ScalarValue::Utf8("count".into())),
                        ("val".into(), ScalarValue::Int64(2)),
                    ])],
                    "fmt={fmt:?}"
                );
            }
        }
    }

    pub(super) fn build_raw_xlsx(
        wb_xml: &[u8],
        rels_xml: &[u8],
        styles_xml: Option<&[u8]>,
        sheets: &[(&str, &[u8])],
    ) -> Vec<u8> {
        let mut zw = zip::ZipWriter::new();
        let mut ct = String::from(
            r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>"#,
        );
        if styles_xml.is_some() {
            ct.push_str(r#"<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>"#);
        }
        for (p, _) in sheets {
            ct.push_str(&format!(
                r#"<Override PartName="/{p}" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>"#
            ));
        }
        ct.push_str("</Types>");
        zw.add_deflated("[Content_Types].xml", ct.as_bytes())
            .unwrap();
        zw.add_deflated(
            "_rels/.rels",
            br#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>"#,
        ).unwrap();
        zw.add_deflated("xl/workbook.xml", wb_xml).unwrap();
        zw.add_deflated("xl/_rels/workbook.xml.rels", rels_xml)
            .unwrap();
        if let Some(s) = styles_xml {
            zw.add_deflated("xl/styles.xml", s).unwrap();
        }
        for (p, b) in sheets {
            zw.add_deflated(p, b).unwrap();
        }
        zw.finish().unwrap()
    }

    fn build_raw_ods(content_xml: &[u8]) -> Vec<u8> {
        let mut zw = zip::ZipWriter::new();
        zw.add_stored(
            "mimetype",
            b"application/vnd.oasis.opendocument.spreadsheet",
        )
        .unwrap();
        zw.add_deflated(
            "META-INF/manifest.xml",
            br#"<?xml version="1.0" encoding="UTF-8"?><manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2"><manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.spreadsheet"/><manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/></manifest:manifest>"#,
        ).unwrap();
        zw.add_deflated("content.xml", content_xml).unwrap();
        zw.finish().unwrap()
    }

    #[test]
    fn sheet_read_options_fill_merged_xlsx_and_ods() {
        let xlsx = build_raw_xlsx(
            br#"<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="M" sheetId="1" r:id="rId1"/></sheets></workbook>"#,
            br#"<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>"#,
            None,
            &[(
                "xl/worksheets/sheet1.xml",
                br#"<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>region</t></is></c><c r="B1" t="inlineStr"><is><t>q1</t></is></c><c r="C1" t="inlineStr"><is><t>q2</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>North</t></is></c><c r="B2"><v>10</v></c></row><row r="3"><c r="B3"><v>20</v></c><c r="C3"><v>30</v></c></row></sheetData><mergeCells count="2"><mergeCell ref="A2:A3"/><mergeCell ref="B2:C2"/></mergeCells></worksheet>"#,
            )],
        );
        let ods = build_raw_ods(
            br#"<?xml version="1.0" encoding="UTF-8"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:spreadsheet><table:table table:name="M"><table:table-row><table:table-cell office:value-type="string"><text:p>region</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>q1</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>q2</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="string" table:number-rows-spanned="2"><text:p>North</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="10" table:number-columns-spanned="2"><text:p>10</text:p></table:table-cell><table:covered-table-cell/></table:table-row><table:table-row><table:covered-table-cell/><table:table-cell office:value-type="float" office:value="20"><text:p>20</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="30"><text:p>30</text:p></table:table-cell></table:table-row></table:table></office:spreadsheet></office:body></office:document-content>"#,
        );

        for (label, bytes) in [("xlsx", &xlsx), ("ods", &ods)] {
            let reader = SheetReader::open(bytes).unwrap();
            let raw = reader.read_sheet(&SheetReadOptions::default()).unwrap();
            assert_eq!(raw.value_at(2, 0), &CellValue::Empty, "{label}");
            assert_eq!(raw.value_at(1, 2), &CellValue::Empty, "{label}");

            let opts = SheetReadOptions {
                fill_merged: true,
                ..Default::default()
            };
            let filled = reader.read_sheet(&opts).unwrap();
            assert_eq!(
                filled.value_at(2, 0),
                &CellValue::Str("North".into()),
                "{label}"
            );
            assert_eq!(filled.value_at(1, 2), &CellValue::Int(10), "{label}");

            let (_, batches) = reader.read_batches(&opts).unwrap();
            assert_eq!(
                cell_sc(&batches[0], 0, 1),
                ScalarValue::Utf8("North".into()),
                "{label}"
            );
            assert_eq!(
                cell_sc(&batches[0], 2, 0),
                ScalarValue::Int64(10),
                "{label}"
            );
        }
    }

    #[test]
    fn sheet_read_options_skip_hidden_sheets_rows_cols_xlsx_and_ods() {
        let xlsx = build_raw_xlsx(
            br#"<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Secret" sheetId="1" state="hidden" r:id="rId1"/><sheet name="VerySecret" sheetId="2" state="veryHidden" r:id="rId2"/><sheet name="Data" sheetId="3" r:id="rId3"/></sheets></workbook>"#,
            br#"<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet3.xml"/></Relationships>"#,
            None,
            &[
                (
                    "xl/worksheets/sheet1.xml",
                    br#"<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1"><v>1</v></c></row></sheetData></worksheet>"#,
                ),
                (
                    "xl/worksheets/sheet2.xml",
                    br#"<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1"><v>2</v></c></row></sheetData></worksheet>"#,
                ),
                (
                    "xl/worksheets/sheet3.xml",
                    br#"<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><cols><col min="2" max="2" width="10" hidden="1"/></cols><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>id</t></is></c><c r="B1" t="inlineStr"><is><t>hid_col</t></is></c><c r="C1" t="inlineStr"><is><t>val</t></is></c></row><row r="2" hidden="1"><c r="A2"><v>99</v></c><c r="B2"><v>999</v></c><c r="C2"><v>9999</v></c></row><row r="3"><c r="A3"><v>7</v></c><c r="B3"><v>8</v></c><c r="C3"><v>42</v></c></row></sheetData></worksheet>"#,
                ),
            ],
        );
        let ods = build_raw_ods(
            br#"<?xml version="1.0" encoding="UTF-8"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:automatic-styles><style:style style:name="ta_hid" style:family="table"><style:table-properties table:display="false"/></style:style></office:automatic-styles><office:body><office:spreadsheet><table:table table:name="Secret" table:style-name="ta_hid"><table:table-row><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row></table:table><table:table table:name="Data"><table:table-column/><table:table-column table:visibility="collapse"/><table:table-column/><table:table-row><table:table-cell office:value-type="string"><text:p>id</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>hid_col</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>val</text:p></table:table-cell></table:table-row><table:table-row table:visibility="filter"><table:table-cell office:value-type="float" office:value="99"><text:p>99</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="999"><text:p>999</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="9999"><text:p>9999</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="7"><text:p>7</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="8"><text:p>8</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="42"><text:p>42</text:p></table:table-cell></table:table-row></table:table></office:spreadsheet></office:body></office:document-content>"#,
        );

        for (label, bytes) in [("xlsx", &xlsx), ("ods", &ods)] {
            let reader = SheetReader::open(bytes).unwrap();
            assert!(reader.sheets()[0].hidden, "{label}");

            let opts = SheetReadOptions {
                skip_hidden_sheets: true,
                skip_hidden_rows: true,
                skip_hidden_cols: true,
                ..Default::default()
            };
            let wb = reader.read_workbook(&opts).unwrap();
            assert_eq!(wb.sheets.len(), 1, "{label}");
            assert_eq!(wb.sheets[0].name, "Data", "{label}");

            let miss = reader.read_sheet(&SheetReadOptions {
                sheet: SheetSelector::Name("Secret".into()),
                skip_hidden_sheets: true,
                ..Default::default()
            });
            assert!(matches!(miss, Err(SheetError::SheetNotFound(_))), "{label}");

            let (schema, batches) = reader.read_batches(&opts).unwrap();
            assert_eq!(schema.sheet_name, "Data", "{label}");
            let names: Vec<&str> = schema.columns.iter().map(|c| c.name.as_str()).collect();
            assert_eq!(names, vec!["id", "val"], "{label}");
            assert_eq!(batches.len(), 1, "{label}");
            assert_eq!(batches[0].len(), 1, "{label}");
            assert_eq!(cell_sc(&batches[0], 0, 0), ScalarValue::Int64(7), "{label}");
            assert_eq!(
                cell_sc(&batches[0], 1, 0),
                ScalarValue::Int64(42),
                "{label}"
            );

            let tape = reader
                .to_tree_tape(&SheetReadOptions {
                    sheet: SheetSelector::All,
                    ..opts
                })
                .unwrap();
            let ScalarValue::Struct(entries) = tape.to_scalar(0) else {
                panic!("expected struct tape");
            };
            assert_eq!(entries.len(), 1, "{label}");
            assert_eq!(&*entries[0].0, "Data", "{label}");
        }
    }
}
