//! Apache ORC v0.12 file layout, tail/PostScript/Metadata/Footer parsing, validated type tree,
//! logical type mapping, and stripe-level zone-map pruning.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::ReadAt;
use crate::model::columnar::{
    CmpOp, DynamicFilter, LogicalType, PredicateOp, ScalarValue, ScanPredicate, TimeUnit,
    TimezoneTable,
};

use super::OrcError;
use super::compression::{
    DEFAULT_MAX_DECOMPRESSED_BYTES, decompress_orc_stream, validate_block_size,
};
use super::proto::{
    MAX_ORC_TYPES, OrcCodec, OrcColumnStats, OrcFooter, OrcMetadata, OrcPostScript, OrcStripeInfo,
    OrcType, OrcTypeKind, decode_footer, decode_metadata_bounded, decode_postscript,
};

/// File header and PostScript magic bytes.
pub(crate) const ORC_MAGIC: &[u8; 3] = b"ORC";

/// Maximum permitted nesting depth inside an ORC `Footer.types` schema tree.
pub(crate) const MAX_ORC_TYPE_DEPTH: usize = 64;

/// Hard ceiling on decoded rows per single stripe to block OOM amplification from corrupt headers.
pub(crate) const MAX_STRIPE_ROWS: usize = 67_108_864;

/// Maximum permitted compressed `Footer` or `Metadata` tail size (`64 MiB`).
const MAX_ORC_TAIL_SECTION_BYTES: u64 = 64 * 1024 * 1024;

/// ORC timestamp epoch offset from Unix epoch (`2015-01-01 00:00:00 UTC` in seconds).
pub(crate) const ORC_EPOCH_SECONDS: i64 = 1_420_070_400;

/// ORC timestamp epoch offset from Unix epoch (`2015-01-01 00:00:00 UTC` in milliseconds).
pub(crate) const ORC_EPOCH_MS: i64 = ORC_EPOCH_SECONDS * 1000;

/// Minimum file size before coalescing tail metadata into a single 16 KiB prefetch read.
/// Smaller files read exact metadata slices so prefetching never touches stripe/index bytes.
const ORC_TAIL_PREFETCH_MIN_FILE: u64 = 64 * 1024;

/// Default tail read prefetch window (`16 KiB`) to coalesce `PostScript`, `Footer`, and `Metadata`.
const ORC_TAIL_PREFETCH_BYTES: usize = 16 * 1024;

/// Validates and resolves ORC `DECIMAL` `(precision, scale)`:
/// - If both `precision` and `scale` are omitted, defaults to Hive legacy `(38, 10)`.
/// - If `precision` is specified and `scale` is omitted, `scale` defaults to `0`.
pub(crate) fn orc_decimal_params(ty: &OrcType) -> Result<(u8, i8), OrcError> {
    let (p, s) = match (ty.precision, ty.scale) {
        (None, None) => (38, 10),
        (Some(p), s) => (p, s.unwrap_or(0)),
        (None, Some(s)) => (38, s),
    };
    if p == 0 || p > 38 || s > p {
        return Err(OrcError::Corrupt(
            "ORC Decimal requires 1 <= precision <= 38 and scale <= precision",
        ));
    }
    Ok((p as u8, s as i8))
}

fn read_range_fallible<'a>(
    reader: &'a dyn ReadAt,
    offset: u64,
    len: usize,
    tail_start: u64,
    tail: &'a [u8],
) -> Result<alloc::borrow::Cow<'a, [u8]>, OrcError> {
    if offset >= tail_start {
        let rel = (offset - tail_start) as usize;
        if let Some(slice) = rel.checked_add(len).and_then(|end| tail.get(rel..end)) {
            return Ok(alloc::borrow::Cow::Borrowed(slice));
        }
    }
    let mut buf = Vec::new();
    buf.try_reserve_exact(len)
        .map_err(|_| OrcError::OutOfMemory)?;
    buf.resize(len, 0);
    reader.read_exact_at(offset, &mut buf)?;
    Ok(alloc::borrow::Cow::Owned(buf))
}

/// Fast non-allocating check verifying both the leading `b"ORC"` header magic AND a valid
/// trailing `PostScript` whose `magic` field equals `"ORC"`.
///
/// Plain text files beginning with `"ORC"` are rejected so format detection never misclassifies
/// them as Apache ORC.
#[must_use]
pub fn has_orc_magic_and_tail(bytes: &[u8]) -> bool {
    if bytes.len() < 10 || &bytes[..3] != ORC_MAGIC {
        return false;
    }
    let ps_len = usize::from(bytes[bytes.len() - 1]);
    if ps_len < 5 {
        return false;
    }
    let Some(ps_start) = bytes.len().checked_sub(1 + ps_len) else {
        return false;
    };
    if ps_start < 3 {
        return false;
    }
    decode_postscript(&bytes[ps_start..bytes.len() - 1]).is_ok()
}

/// Top-level column metadata exposed by an ORC file's root `STRUCT`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrcColumnMeta {
    /// Field name in the root `STRUCT`.
    pub name: String,
    /// Schema `type_id` index into `Footer.types`.
    pub type_id: usize,
    /// ORC physical/logical type kind.
    pub kind: OrcTypeKind,
    /// Mapped stury columnar [`LogicalType`].
    pub logical_type: LogicalType,
}

/// Validated, immutable ORC file metadata shared across parallel worker threads.
#[derive(Debug, Clone)]
pub struct OrcFileMeta {
    /// Parsed `PostScript`.
    pub postscript: OrcPostScript,
    /// Validated `compression_block_size` in bytes.
    pub block_size: usize,
    /// Parsed `Footer`.
    pub footer: OrcFooter,
    /// Per-stripe column statistics decoded from the optional `Metadata` section.
    pub stripe_stats: Vec<Vec<OrcColumnStats>>,
    /// Top-level columns exposed by this table.
    pub columns: Vec<OrcColumnMeta>,
    /// Backing file byte length at open time.
    pub file_len: u64,
}

impl OrcFileMeta {
    /// Total rows recorded in `Footer.number_of_rows`.
    #[inline]
    #[must_use]
    pub const fn num_rows(&self) -> u64 {
        self.footer.number_of_rows
    }

    /// Number of stripes in this file.
    #[inline]
    #[must_use]
    pub fn num_stripes(&self) -> usize {
        self.footer.stripes.len()
    }

    /// ORC compression codec used for metadata and stripe streams.
    #[inline]
    #[must_use]
    pub const fn codec(&self) -> OrcCodec {
        self.postscript.compression
    }

    /// Returns the `ColumnStatistics` for `(stripe_idx, type_id)` if present.
    #[inline]
    #[must_use]
    pub fn stripe_col_stats(&self, stripe_idx: usize, type_id: usize) -> Option<&OrcColumnStats> {
        self.stripe_stats.get(stripe_idx)?.get(type_id)
    }

    /// Collects all `type_id`s in the subtree rooted at `root_type_id` (inclusive).
    pub(crate) fn collect_subtree_ids(&self, root_type_id: usize, mask: &mut [bool]) {
        let mut stack = vec![root_type_id];
        while let Some(id) = stack.pop() {
            if let Some(slot) = mask.get_mut(id) {
                if *slot {
                    continue;
                }
                *slot = true;
                for &child in &self.footer.types[id].subtypes {
                    stack.push(child as usize);
                }
            }
        }
    }
}

/// Parses and validates an ORC file's header magic, `PostScript`, `Metadata`, `Footer`, type
/// tree (cycle/depth/bounds safe), and stripe offsets using `reader` with coalesced tail I/O.
pub(crate) fn open_orc_meta(reader: &dyn ReadAt) -> Result<OrcFileMeta, OrcError> {
    let file_len = reader.len();
    if file_len < 10 {
        return Err(OrcError::Corrupt("ORC file is too small"));
    }
    let mut head = [0u8; 3];
    reader.read_exact_at(0, &mut head)?;
    if &head != ORC_MAGIC {
        return Err(OrcError::Corrupt("missing ORC header magic"));
    }
    // Coalesce PostScript length, PostScript, Footer, and Metadata into one tail read on
    // large files; read exact metadata spans on small files so prefetching never overlaps
    // `RowIndex` or unprojected column bytes.
    let (tail_start, tail, ps_len) = if file_len >= ORC_TAIL_PREFETCH_MIN_FILE {
        let tail_len = (file_len as usize).min(ORC_TAIL_PREFETCH_BYTES);
        let ts = file_len - tail_len as u64;
        let mut t = Vec::new();
        t.try_reserve_exact(tail_len)
            .map_err(|_| OrcError::OutOfMemory)?;
        t.resize(tail_len, 0);
        reader.read_exact_at(ts, &mut t)?;
        let pl = u64::from(t[t.len() - 1]);
        (ts, t, pl)
    } else {
        let mut tail_len_buf = [0u8; 1];
        reader.read_exact_at(file_len - 1, &mut tail_len_buf)?;
        (file_len, Vec::new(), u64::from(tail_len_buf[0]))
    };
    if ps_len < 5 || ps_len > file_len.saturating_sub(4) {
        return Err(OrcError::Corrupt("invalid ORC PostScript length"));
    }
    let ps_offset = file_len - 1 - ps_len;
    let ps_bytes = read_range_fallible(reader, ps_offset, ps_len as usize, tail_start, &tail)?;
    let postscript = decode_postscript(&ps_bytes)?;
    let block_size = validate_block_size(postscript.compression_block_size)?;

    let footer_len = postscript.footer_length;
    if footer_len == 0 || footer_len > MAX_ORC_TAIL_SECTION_BYTES || footer_len > ps_offset - 3 {
        return Err(OrcError::Corrupt("invalid ORC Footer length"));
    }
    let footer_offset = ps_offset - footer_len;
    let footer_raw = read_range_fallible(
        reader,
        footer_offset,
        footer_len as usize,
        tail_start,
        &tail,
    )?;
    let footer_plain = decompress_orc_stream(
        &footer_raw,
        postscript.compression,
        block_size,
        DEFAULT_MAX_DECOMPRESSED_BYTES,
    )?;
    let footer = decode_footer(&footer_plain)?;

    let meta_len = postscript.metadata_length;
    let stripe_stats = if meta_len > 0 {
        if meta_len > MAX_ORC_TAIL_SECTION_BYTES || meta_len > footer_offset.saturating_sub(3) {
            return Err(OrcError::Corrupt("invalid ORC Metadata length"));
        }
        let meta_offset = footer_offset - meta_len;
        let meta_raw =
            read_range_fallible(reader, meta_offset, meta_len as usize, tail_start, &tail)?;
        let meta_plain = decompress_orc_stream(
            &meta_raw,
            postscript.compression,
            block_size,
            DEFAULT_MAX_DECOMPRESSED_BYTES,
        )?;
        let meta: OrcMetadata = decode_metadata_bounded(
            &meta_plain,
            footer.stripes.len().max(1),
            footer.types.len().max(1),
        )?;
        meta.stripe_stats
    } else {
        Vec::new()
    };

    let data_end = footer_offset.saturating_sub(meta_len);
    validate_stripes(&footer.stripes, data_end, footer.number_of_rows)?;
    validate_type_tree(&footer.types)?;
    let columns = build_top_level_columns(&footer.types)?;

    Ok(OrcFileMeta {
        postscript,
        block_size,
        footer,
        stripe_stats,
        columns,
        file_len,
    })
}

fn validate_stripes(
    stripes: &[OrcStripeInfo],
    data_end: u64,
    footer_rows: u64,
) -> Result<(), OrcError> {
    let mut sum_rows = 0u64;
    for s in stripes {
        if s.offset < 3 {
            return Err(OrcError::Corrupt("ORC stripe offset overlaps header"));
        }
        if !usize::try_from(s.number_of_rows).is_ok_and(|r| r <= MAX_STRIPE_ROWS) {
            return Err(OrcError::Corrupt("ORC stripe row count exceeds limit"));
        }
        sum_rows = sum_rows
            .checked_add(s.number_of_rows)
            .ok_or(OrcError::Corrupt("ORC total stripe row count overflow"))?;
        let end = s
            .offset
            .checked_add(s.index_length)
            .and_then(|v| v.checked_add(s.data_length))
            .and_then(|v| v.checked_add(s.footer_length))
            .ok_or(OrcError::Corrupt("ORC stripe byte range overflow"))?;
        if end > data_end {
            return Err(OrcError::Corrupt("ORC stripe extends past metadata"));
        }
    }
    if sum_rows != footer_rows {
        return Err(OrcError::Corrupt(
            "ORC stripe row count sum does not match Footer.number_of_rows",
        ));
    }
    Ok(())
}

/// Validates that `types` forms a strict acyclic tree rooted at node `0` with bounded depth and
/// valid subtype arities (preventing stack overflow or infinite loops on cyclic `Type.subtypes`).
fn validate_type_tree(types: &[OrcType]) -> Result<(), OrcError> {
    if types.is_empty() || types.len() > MAX_ORC_TYPES {
        return Err(OrcError::Corrupt("ORC Footer missing or oversized schema"));
    }
    let n = types.len();
    // 0 = unvisited, 1 = visiting (on stack), 2 = finished
    let mut state = vec![0u8; n];
    // Iterative DFS: (node_id, depth, next_child_idx)
    let mut stack: Vec<(usize, usize, usize)> = vec![(0, 0, 0)];
    state[0] = 1;
    while let Some((id, depth, ci)) = stack.last_mut() {
        let node_id = *id;
        let node_depth = *depth;
        if node_depth > MAX_ORC_TYPE_DEPTH {
            return Err(OrcError::Corrupt("ORC schema nesting depth exceeds limit"));
        }
        let ty = &types[node_id];
        if *ci == 0 {
            check_type_arity(ty, n)?;
        }
        if *ci < ty.subtypes.len() {
            let child = ty.subtypes[*ci] as usize;
            *ci += 1;
            if child >= n {
                return Err(OrcError::Corrupt("ORC Type subtype index out of bounds"));
            }
            match state[child] {
                0 => {
                    state[child] = 1;
                    stack.push((child, node_depth + 1, 0));
                }
                _ => {
                    return Err(OrcError::Corrupt(
                        "ORC Type schema contains a cycle or shared node",
                    ));
                }
            }
        } else {
            state[node_id] = 2;
            stack.pop();
        }
    }
    Ok(())
}

fn check_type_arity(ty: &OrcType, total_types: usize) -> Result<(), OrcError> {
    match ty.kind {
        OrcTypeKind::Struct => {
            if ty.subtypes.len() != ty.field_names.len() {
                return Err(OrcError::Corrupt(
                    "ORC Struct subtypes and field_names length mismatch",
                ));
            }
            let mut seen = alloc::collections::BTreeSet::new();
            for name in &ty.field_names {
                if !seen.insert(name.as_str()) {
                    return Err(OrcError::Corrupt(
                        "ORC Struct contains duplicate field name",
                    ));
                }
            }
        }
        OrcTypeKind::List => {
            if ty.subtypes.len() != 1 {
                return Err(OrcError::Corrupt("ORC List must have exactly 1 subtype"));
            }
        }
        OrcTypeKind::Map => {
            if ty.subtypes.len() != 2 {
                return Err(OrcError::Corrupt("ORC Map must have exactly 2 subtypes"));
            }
        }
        OrcTypeKind::Union => {
            if ty.subtypes.is_empty() || ty.subtypes.len() > 256 {
                return Err(OrcError::Corrupt("ORC Union subtype count out of range"));
            }
        }
        OrcTypeKind::Decimal => {
            let _ = orc_decimal_params(ty)?;
        }
        _ => {
            if !ty.subtypes.is_empty() {
                return Err(OrcError::Corrupt("ORC primitive type cannot have subtypes"));
            }
        }
    }
    for &sub in &ty.subtypes {
        if sub as usize >= total_types {
            return Err(OrcError::Corrupt("ORC subtype index out of bounds"));
        }
    }
    Ok(())
}

pub(crate) fn map_orc_logical_type(
    types: &[OrcType],
    type_id: usize,
) -> Result<LogicalType, OrcError> {
    let ty = types
        .get(type_id)
        .ok_or(OrcError::Corrupt("ORC type index out of bounds"))?;
    Ok(match ty.kind {
        OrcTypeKind::Boolean => LogicalType::Bool,
        OrcTypeKind::Byte | OrcTypeKind::Short | OrcTypeKind::Int => LogicalType::Int32,
        OrcTypeKind::Long => LogicalType::Int64,
        OrcTypeKind::Float | OrcTypeKind::Double => LogicalType::Float64,
        OrcTypeKind::String | OrcTypeKind::Varchar | OrcTypeKind::Char => LogicalType::Utf8,
        OrcTypeKind::Binary => LogicalType::Binary,
        OrcTypeKind::Date => LogicalType::Date32,
        OrcTypeKind::Timestamp => LogicalType::Timestamp64 {
            unit: TimeUnit::Nanosecond,
            tz_id: TimezoneTable::NAIVE,
        },
        OrcTypeKind::TimestampInstant => LogicalType::Timestamp64 {
            unit: TimeUnit::Nanosecond,
            tz_id: TimezoneTable::UTC,
        },
        OrcTypeKind::Decimal => {
            let (precision, scale) = orc_decimal_params(ty)?;
            LogicalType::Decimal { precision, scale }
        }
        OrcTypeKind::List => {
            let child = map_orc_logical_type(types, ty.subtypes[0] as usize)?;
            LogicalType::List(Box::new(child))
        }
        OrcTypeKind::Map => {
            let key_ty = map_orc_logical_type(types, ty.subtypes[0] as usize)?;
            let val_ty = map_orc_logical_type(types, ty.subtypes[1] as usize)?;
            let entry = LogicalType::Struct(Arc::from([
                (Box::from("key"), key_ty),
                (Box::from("value"), val_ty),
            ]));
            LogicalType::List(Box::new(entry))
        }
        OrcTypeKind::Struct => {
            let mut fields = Vec::with_capacity(ty.subtypes.len());
            for (name, &sub) in ty.field_names.iter().zip(&ty.subtypes) {
                fields.push((
                    Box::from(name.as_str()),
                    map_orc_logical_type(types, sub as usize)?,
                ));
            }
            LogicalType::Struct(Arc::from(fields))
        }
        OrcTypeKind::Union => LogicalType::Variant,
    })
}

fn build_top_level_columns(types: &[OrcType]) -> Result<Vec<OrcColumnMeta>, OrcError> {
    let root = &types[0];
    if root.kind != OrcTypeKind::Struct {
        let lt = map_orc_logical_type(types, 0)?;
        return Ok(vec![OrcColumnMeta {
            name: String::from("_col0"),
            type_id: 0,
            kind: root.kind,
            logical_type: lt,
        }]);
    }
    let mut cols = Vec::with_capacity(root.subtypes.len());
    for (name, &sub) in root.field_names.iter().zip(&root.subtypes) {
        let id = sub as usize;
        let lt = map_orc_logical_type(types, id)?;
        cols.push(OrcColumnMeta {
            name: name.clone(),
            type_id: id,
            kind: types[id].kind,
            logical_type: lt,
        });
    }
    Ok(cols)
}

/// Evaluates whether stripe `stripe_idx` may satisfy `predicates` and `dynamic_filters`.
///
/// Always returns `true` (never skips the stripe) when statistics are missing, incomplete,
/// contain floats with potential `NaN`, or when a predicate is non-monotone.
pub(crate) fn stripe_may_match(
    meta: &OrcFileMeta,
    stripe_idx: usize,
    projection: &[usize],
    predicates: &[ScanPredicate],
    dynamic_filters: Option<&[Arc<DynamicFilter>]>,
) -> bool {
    let rows = meta.footer.stripes[stripe_idx].number_of_rows;
    if rows == 0 {
        return false;
    }
    for pred in predicates {
        let Some(&file_col) = projection.get(pred.col) else {
            continue;
        };
        let Some(col_meta) = meta.columns.get(file_col) else {
            continue;
        };
        let Some(stats) = meta.stripe_col_stats(stripe_idx, col_meta.type_id) else {
            continue;
        };
        if !col_stats_may_match(stats, col_meta, &pred.op) {
            return false;
        }
    }
    if let Some(filters) = dynamic_filters {
        for df in filters {
            let Some(&file_col) = projection.get(df.col()) else {
                continue;
            };
            let Some(col_meta) = meta.columns.get(file_col) else {
                continue;
            };
            let Some(stats) = meta.stripe_col_stats(stripe_idx, col_meta.type_id) else {
                continue;
            };
            let Some((lo, hi)) = dynamic_filter_bounds(df) else {
                continue;
            };
            let (Some(smin), Some(smax)) = extract_orc_min_max(stats, col_meta) else {
                continue;
            };
            if !ranges_overlap(&smin, &smax, &lo, &hi) {
                return false;
            }
        }
    }
    true
}

fn dynamic_filter_bounds(df: &DynamicFilter) -> Option<(ScalarValue, ScalarValue)> {
    for pred in df.to_scan_predicates() {
        match pred.op {
            PredicateOp::Between { lo, hi, .. } => return Some((lo, hi)),
            PredicateOp::Cmp(CmpOp::Eq, v) => return Some((v.clone(), v)),
            _ => {}
        }
    }
    None
}

fn ranges_overlap(
    smin: &ScalarValue,
    smax: &ScalarValue,
    qlo: &ScalarValue,
    qhi: &ScalarValue,
) -> bool {
    let (Some(o1), Some(o2)) = (cmp_stat_scalar(smax, qlo), cmp_stat_scalar(smin, qhi)) else {
        return true;
    };
    o1 != core::cmp::Ordering::Less && o2 != core::cmp::Ordering::Greater
}

/// Exact decimal string comparator supporting arbitrary precision and scale without losing
/// digits or overflowing `i128` (handles `Decimal(38, 0) >= 10^20` and `Decimal(38, 20)`).
pub(crate) fn cmp_decimal_strings(a: &str, b: &str) -> Option<core::cmp::Ordering> {
    use core::cmp::Ordering;
    fn split_dec(s: &str) -> Option<(bool, &str, &str)> {
        let s = s.trim();
        if s.is_empty() {
            return None;
        }
        let (neg, body) = match s.strip_prefix('-') {
            Some(r) => (true, r),
            None => (false, s.strip_prefix('+').unwrap_or(s)),
        };
        let (int_p, frac_p) = body.split_once('.').unwrap_or((body, ""));
        if (int_p.is_empty() && frac_p.is_empty())
            || !int_p.bytes().all(|c| c.is_ascii_digit())
            || !frac_p.bytes().all(|c| c.is_ascii_digit())
        {
            return None;
        }
        let int_trim = int_p.trim_start_matches('0');
        let frac_trim = frac_p.trim_end_matches('0');
        let is_zero = int_trim.is_empty() && frac_trim.is_empty();
        Some((neg && !is_zero, int_trim, frac_trim))
    }
    let (na, ia, fa) = split_dec(a)?;
    let (nb, ib, fb) = split_dec(b)?;
    match (na, nb) {
        (true, false) => return Some(Ordering::Less),
        (false, true) => return Some(Ordering::Greater),
        _ => {}
    }
    let mag_ord = ia
        .len()
        .cmp(&ib.len())
        .then_with(|| ia.cmp(ib))
        .then_with(|| fa.cmp(fb));
    Some(if na { mag_ord.reverse() } else { mag_ord })
}

/// Parses a decimal string (e.g. `"-123.45"`) into scaled `i128` at `target_scale`,
/// reusing the shared exact base-10 decimal parser.
pub(crate) fn parse_decimal_scaled(s: &str, target_scale: i8) -> Option<i128> {
    crate::model::columnar::parse_num::parse_decimal128_exact(s.trim().as_bytes(), 38, target_scale)
}

fn extract_orc_min_max(
    stats: &OrcColumnStats,
    col: &OrcColumnMeta,
) -> (Option<ScalarValue>, Option<ScalarValue>) {
    match col.kind {
        OrcTypeKind::Byte | OrcTypeKind::Short | OrcTypeKind::Int | OrcTypeKind::Long => stats
            .int_stats
            .map(|i| {
                (
                    i.minimum.map(ScalarValue::Int64),
                    i.maximum.map(ScalarValue::Int64),
                )
            })
            .unwrap_or((None, None)),
        OrcTypeKind::Float | OrcTypeKind::Double => stats
            .double_stats
            .map(|d| {
                let lo = d.minimum.filter(|v| !v.is_nan()).map(ScalarValue::Float64);
                let hi = d.maximum.filter(|v| !v.is_nan()).map(ScalarValue::Float64);
                (lo, hi)
            })
            .unwrap_or((None, None)),
        OrcTypeKind::String | OrcTypeKind::Varchar | OrcTypeKind::Char => stats
            .string_stats
            .as_ref()
            .map(|s| {
                let lo = s.minimum.clone().or_else(|| s.lower_bound.clone());
                let hi = s.maximum.clone().or_else(|| s.upper_bound.clone());
                (lo.map(ScalarValue::Utf8), hi.map(ScalarValue::Utf8))
            })
            .unwrap_or((None, None)),
        OrcTypeKind::Date => stats
            .date_stats
            .map(|d| {
                (
                    d.minimum.map(ScalarValue::Date32),
                    d.maximum.map(ScalarValue::Date32),
                )
            })
            .unwrap_or((None, None)),
        OrcTypeKind::Decimal => {
            let LogicalType::Decimal { precision, scale } = col.logical_type else {
                return (None, None);
            };
            stats
                .decimal_stats
                .as_ref()
                .map(|d| {
                    let lo = d
                        .minimum
                        .as_deref()
                        .and_then(|s| parse_decimal_scaled(s, scale))
                        .map(|value| ScalarValue::Decimal128 {
                            value,
                            precision,
                            scale,
                        });
                    let hi = d
                        .maximum
                        .as_deref()
                        .and_then(|s| parse_decimal_scaled(s, scale))
                        .map(|value| ScalarValue::Decimal128 {
                            value,
                            precision,
                            scale,
                        });
                    (lo, hi)
                })
                .unwrap_or((None, None))
        }
        _ => (None, None),
    }
}

fn cmp_stat_scalar(a: &ScalarValue, b: &ScalarValue) -> Option<core::cmp::Ordering> {
    use core::cmp::Ordering;
    match (a, b) {
        (ScalarValue::Int64(x), ScalarValue::Int64(y)) => Some(x.cmp(y)),
        (ScalarValue::Int64(x), ScalarValue::Int32(y)) => Some((*x).cmp(&i64::from(*y))),
        (ScalarValue::Int32(x), ScalarValue::Int64(y)) => Some(i64::from(*x).cmp(y)),
        (ScalarValue::Int32(x), ScalarValue::Int32(y)) => Some(x.cmp(y)),
        (ScalarValue::UInt64(x), ScalarValue::UInt64(y)) => Some(x.cmp(y)),
        (ScalarValue::Int64(x), ScalarValue::UInt64(y)) => {
            if *x < 0 {
                Some(Ordering::Less)
            } else {
                Some((*x as u64).cmp(y))
            }
        }
        (ScalarValue::UInt64(x), ScalarValue::Int64(y)) => {
            if *y < 0 {
                Some(Ordering::Greater)
            } else {
                Some((*x).cmp(&(*y as u64)))
            }
        }
        (ScalarValue::Float64(x), ScalarValue::Float64(y)) => x.partial_cmp(y),
        (ScalarValue::Int64(x), ScalarValue::Float64(y)) => {
            if y.is_nan() {
                None
            } else {
                crate::model::columnar::cmp_i64_f64(*x, *y)
            }
        }
        (ScalarValue::Float64(x), ScalarValue::Int64(y)) => {
            if x.is_nan() {
                None
            } else {
                crate::model::columnar::cmp_i64_f64(*y, *x).map(Ordering::reverse)
            }
        }
        (ScalarValue::Int32(x), ScalarValue::Float64(y)) => {
            if y.is_nan() {
                None
            } else {
                crate::model::columnar::cmp_i64_f64(i64::from(*x), *y)
            }
        }
        (ScalarValue::Float64(x), ScalarValue::Int32(y)) => {
            if x.is_nan() {
                None
            } else {
                crate::model::columnar::cmp_i64_f64(i64::from(*y), *x).map(Ordering::reverse)
            }
        }
        (ScalarValue::Utf8(x), ScalarValue::Utf8(y)) => Some(x.as_bytes().cmp(y.as_bytes())),
        (ScalarValue::Date32(x), ScalarValue::Date32(y)) => Some(x.cmp(y)),
        (
            ScalarValue::Decimal128 {
                value: x,
                scale: sx,
                ..
            },
            ScalarValue::Decimal128 {
                value: y,
                scale: sy,
                ..
            },
        ) if sx == sy => Some(x.cmp(y)),
        _ => None,
    }
}

fn col_stats_may_match(stats: &OrcColumnStats, col: &OrcColumnMeta, op: &PredicateOp) -> bool {
    match op {
        PredicateOp::Or(ops) => ops.iter().any(|sub| col_stats_may_match(stats, col, sub)),
        PredicateOp::IsNull => stats.has_null.unwrap_or(true),
        PredicateOp::IsNotNull => {
            if let Some(nv) = stats.number_of_values {
                nv > 0
            } else {
                true
            }
        }
        PredicateOp::Prefix(_) => true,
        _ => {
            if stats.number_of_values == Some(0) {
                return false;
            }
            // ORC omits `NaN` from Float/Double min/max statistics, so a stripe with non-null
            // values may still hold `NaN`. Under SQL 3VL total order (`-inf < finite < +inf < NaN`)
            // and IEEE-754 (`NaN != x`), never prune `!=`, `>`, or `>=` on floating-point columns.
            if matches!(col.kind, OrcTypeKind::Float | OrcTypeKind::Double)
                && matches!(op, PredicateOp::Cmp(CmpOp::Ne | CmpOp::Gt | CmpOp::Ge, _))
            {
                return true;
            }
            let (Some(min_v), Some(max_v)) = extract_orc_min_max(stats, col) else {
                return true;
            };
            match op {
                PredicateOp::Cmp(cmp, target) => {
                    if target.is_null_or_absent() {
                        return true;
                    }
                    let (Some(lo_ord), Some(hi_ord)) = (
                        cmp_stat_scalar(&min_v, target),
                        cmp_stat_scalar(&max_v, target),
                    ) else {
                        return true;
                    };
                    use core::cmp::Ordering;
                    match cmp {
                        CmpOp::Eq => lo_ord != Ordering::Greater && hi_ord != Ordering::Less,
                        CmpOp::Ne => {
                            // Truncated string `lower_bound`/`upper_bound` cannot prove all rows
                            // equal `target`; only prune `!=` on exact `minimum`/`maximum`.
                            let exact_str = matches!(
                                col.kind,
                                OrcTypeKind::String | OrcTypeKind::Varchar | OrcTypeKind::Char
                            ) && stats
                                .string_stats
                                .as_ref()
                                .is_some_and(|s| s.minimum.is_some() && s.maximum.is_some());
                            let can_prune_ne = !matches!(
                                col.kind,
                                OrcTypeKind::String | OrcTypeKind::Varchar | OrcTypeKind::Char
                            ) || exact_str;
                            !(can_prune_ne
                                && lo_ord == Ordering::Equal
                                && hi_ord == Ordering::Equal)
                        }
                        CmpOp::Lt => lo_ord == Ordering::Less,
                        CmpOp::Le => lo_ord != Ordering::Greater,
                        CmpOp::Gt => hi_ord == Ordering::Greater,
                        CmpOp::Ge => hi_ord != Ordering::Less,
                    }
                }
                PredicateOp::Between {
                    lo,
                    hi,
                    lo_inclusive,
                    hi_inclusive,
                } => {
                    let (Some(max_vs_lo), Some(min_vs_hi)) =
                        (cmp_stat_scalar(&max_v, lo), cmp_stat_scalar(&min_v, hi))
                    else {
                        return true;
                    };
                    use core::cmp::Ordering;
                    let ok_lo = if *lo_inclusive {
                        max_vs_lo != Ordering::Less
                    } else {
                        max_vs_lo == Ordering::Greater
                    };
                    let ok_hi = if *hi_inclusive {
                        min_vs_hi != Ordering::Greater
                    } else {
                        min_vs_hi == Ordering::Less
                    };
                    ok_lo && ok_hi
                }
                PredicateOp::InList(vals) => vals.iter().any(|v| {
                    col_stats_may_match(stats, col, &PredicateOp::Cmp(CmpOp::Eq, v.clone()))
                }),
                PredicateOp::IsNull
                | PredicateOp::IsNotNull
                | PredicateOp::Prefix(_)
                | PredicateOp::Or(_) => true,
            }
        }
    }
}
