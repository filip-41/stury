//! Explicit-schema sniffing, raw-byte predicate evaluation, and projected column builders.

use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec::Vec;

use super::super::clf::{DetectedLogFormat, sniff_log_format};
use super::super::parse::{
    RawValSpan, is_blank_or_comment, load_u64_masked, visit_logfmt_record_fields_with_bom,
};
use super::super::{LogfmtMode, LogfmtOptions};
use super::{
    PACK_LIMIT, is_strict_json_int, match_masked_key, oom_err, pack_string_view_from_buf,
    pack_string_view_into, resolve_string_view, widen_col_type,
};
use crate::host::ReadAt;
use crate::model::columnar::builders::F64_EXACT_INT_LIMIT;
use crate::model::columnar::parse_num::{parse_f64_fast, parse_i64_fast};
use crate::model::columnar::{
    BudgetAccount, BufferBacking, BufferBackingList, CmpOp, ColumnData, ColumnVector, LogicalType,
    PredicateOp, ScalarValue, ScanPredicate, StringView, ValidityBitmap, coerce_scalar_to_type,
};
use crate::model::{NodeKind as NK, SourceError, node_flags};

/// Precompiled masked-word descriptor for zero-hash projected key matching.
#[derive(Clone)]
pub(super) struct ProjectedKeySlot {
    word0: u64,
    word1: u64,
    len: usize,
    pub(super) raw: Vec<u8>,
}

impl ProjectedKeySlot {
    pub(super) fn new(name: &str) -> Self {
        let bytes = name.as_bytes();
        let len = bytes.len();
        let word0 = if len > 0 && len <= 16 {
            load_u64_masked(bytes, 0, len.min(8))
        } else {
            0
        };
        let word1 = if len > 8 && len <= 16 {
            load_u64_masked(bytes, 8, len - 8)
        } else {
            0
        };
        let raw = if len <= 16 {
            Vec::new()
        } else {
            bytes.to_vec()
        };
        Self {
            word0,
            word1,
            len,
            raw,
        }
    }

    #[inline(always)]
    pub(super) fn matches(&self, buf: &[u8], off: usize, len: usize) -> bool {
        if len <= 16 {
            match_masked_key(buf, off, len, self.word0, self.word1, self.len)
        } else {
            self.len == len && &buf[off..off + len] == self.raw.as_slice()
        }
    }
}

// ---------------------------------------------------------------------------
// Explicit-schema sniffing & raw-byte projected reader (backs LogfmtTableSource)
// ---------------------------------------------------------------------------

/// Infers `(names, types)` from up to 64 leading non-blank, non-comment records in `slice`.
pub fn sniff_logfmt_schema(
    slice: &[u8],
    opts: LogfmtOptions,
) -> Result<(Vec<String>, Vec<LogicalType>), SourceError> {
    let mut names: Vec<String> = Vec::new();
    let mut tys: Vec<LogicalType> = Vec::new();
    let mut has_gt_2p53: Vec<bool> = Vec::new();
    let mut pos = if slice.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    let mut sampled = 0usize;
    while pos < slice.len() && sampled < 64 {
        let nl = memchr::memchr(b'\n', &slice[pos..]).map_or(slice.len(), |r| pos + r);
        let line = &slice[pos..nl];
        let had_fields = visit_logfmt_record_fields_with_bom(
            line,
            pos,
            opts,
            false,
            |key, kind, raw| {
                let (ty, gt_2p53) = match kind {
                    NK::Null => (LogicalType::Null, false),
                    NK::True | NK::False => (LogicalType::Bool, false),
                    NK::Number => {
                        let s = core::str::from_utf8(raw).unwrap_or("");
                        let (lt, sv) = super::super::parse::classify_logfmt_number(
                            s,
                            s.contains(['.', 'e', 'E']),
                        );
                        let big = matches!(sv, ScalarValue::Int64(v) if v.unsigned_abs() > F64_EXACT_INT_LIMIT)
                            || matches!(sv, ScalarValue::UInt64(v) if v > F64_EXACT_INT_LIMIT);
                        (lt, big)
                    }
                    _ => (LogicalType::Utf8, false),
                };
                if let Some(idx) = names.iter().position(|n| n == key) {
                    if gt_2p53 {
                        has_gt_2p53[idx] = true;
                    }
                    tys[idx] = widen_col_type(&tys[idx], &ty, has_gt_2p53[idx]);
                } else {
                    names.push(String::from(key));
                    tys.push(ty);
                    has_gt_2p53.push(gt_2p53);
                }
            },
        )?;
        if had_fields {
            sampled += 1;
        }
        pos = if nl < slice.len() {
            nl + 1
        } else {
            slice.len()
        };
    }
    for t in &mut tys {
        if *t == LogicalType::Null {
            *t = LogicalType::Utf8;
        }
    }
    Ok((names, tys))
}

#[inline]
fn is_compatible_for_schema(target: &LogicalType, actual: &LogicalType) -> bool {
    if *actual == LogicalType::Null || target == actual {
        return true;
    }
    match (target, actual) {
        (LogicalType::Variant, _) => true,
        (
            LogicalType::Decimal {
                precision,
                scale: 0,
            },
            LogicalType::Int64,
        ) => *precision >= 19,
        (
            LogicalType::Decimal {
                precision,
                scale: 0,
            },
            LogicalType::UInt64,
        ) => *precision >= 20,
        _ => false,
    }
}

pub(super) enum ProjColBuilder {
    I64 {
        vals: Vec<i64>,
        valid: ValidityBitmap,
    },
    U64 {
        vals: Vec<u64>,
        valid: ValidityBitmap,
    },
    F64 {
        vals: Vec<f64>,
        valid: ValidityBitmap,
    },
    Bool {
        vals: Vec<u8>,
        valid: ValidityBitmap,
    },
    Utf8 {
        views: Vec<StringView>,
        valid: ValidityBitmap,
        buffers: BufferBackingList<'static>,
        pack: Vec<u8>,
        buf_idx: u32,
    },
    Other {
        ty: LogicalType,
        vals: Vec<ScalarValue>,
    },
}

impl ProjColBuilder {
    pub(super) fn new(ty: &LogicalType, cap: usize, pack_cap: usize) -> Self {
        match ty {
            LogicalType::Int64 => Self::I64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::UInt64 => Self::U64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Float64 => Self::F64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Bool => Self::Bool {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Utf8 => Self::Utf8 {
                views: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
                buffers: BufferBackingList::Empty,
                pack: if pack_cap > 0 {
                    Vec::with_capacity(pack_cap)
                } else {
                    Vec::new()
                },
                buf_idx: 0,
            },
            other => Self::Other {
                ty: other.clone(),
                vals: Vec::with_capacity(cap),
            },
        }
    }

    #[inline(always)]
    pub(super) fn push_null(&mut self) {
        match self {
            Self::I64 { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::U64 { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::F64 { vals, valid } => {
                vals.push(0.0);
                valid.push(false);
            }
            Self::Bool { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::Utf8 { views, valid, .. } => {
                views.push(StringView::EMPTY);
                valid.push(false);
            }
            Self::Other { vals, .. } => vals.push(ScalarValue::Null),
        }
    }

    #[inline(never)]
    pub(super) fn pop_last(&mut self) {
        match self {
            Self::I64 { vals, valid } => {
                vals.pop();
                valid.pop();
            }
            Self::U64 { vals, valid } => {
                vals.pop();
                valid.pop();
            }
            Self::F64 { vals, valid } => {
                vals.pop();
                valid.pop();
            }
            Self::Bool { vals, valid } => {
                vals.pop();
                valid.pop();
            }
            Self::Utf8 {
                views,
                valid,
                buffers,
                pack,
                buf_idx,
            } => {
                if let Some(sv) = views.pop() {
                    if sv.buf_idx() == Some(*buf_idx)
                        && let Some(off) = sv.offset()
                        && (off as usize).saturating_add(sv.len()) == pack.len()
                    {
                        pack.truncate(off as usize);
                    } else if sv.len() > PACK_LIMIT
                        && sv.offset() == Some(0)
                        && pack.is_empty()
                        && *buf_idx > 0
                        && sv.buf_idx() == Some(*buf_idx - 1)
                    {
                        debug_assert_eq!(buffers.len(), *buf_idx as usize);
                        let _ = buffers.pop();
                        *buf_idx -= 1;
                    }
                }
                valid.pop();
            }
            Self::Other { vals, .. } => {
                vals.pop();
            }
        }
    }

    #[inline(never)]
    pub(super) fn row_matches_pred(&self, ri: usize, pred: &ScanPredicate) -> bool {
        let is_null = match self {
            Self::I64 { valid, .. }
            | Self::U64 { valid, .. }
            | Self::F64 { valid, .. }
            | Self::Bool { valid, .. }
            | Self::Utf8 { valid, .. } => !valid.is_valid(ri),
            Self::Other { vals, .. } => matches!(vals[ri], ScalarValue::Null),
        };
        match &pred.op {
            PredicateOp::IsNull => is_null,
            PredicateOp::IsNotNull => !is_null,
            PredicateOp::Cmp(op, ScalarValue::Int64(rhs)) => {
                if is_null {
                    return false;
                }
                match self {
                    Self::I64 { vals, .. } => op.matches(vals[ri].cmp(rhs)),
                    _ => true,
                }
            }
            PredicateOp::Cmp(op, ScalarValue::Utf8(rhs)) => {
                if is_null {
                    return false;
                }
                match self {
                    Self::Utf8 {
                        views,
                        buffers,
                        pack,
                        ..
                    } => {
                        let s = resolve_string_view(&views[ri], buffers, pack);
                        op.matches(s.cmp(rhs.as_bytes()))
                    }
                    _ => true,
                }
            }
            PredicateOp::Prefix(pfx) => {
                if is_null {
                    return false;
                }
                match self {
                    Self::Utf8 {
                        views,
                        buffers,
                        pack,
                        ..
                    } => {
                        let s = resolve_string_view(&views[ri], buffers, pack);
                        s.starts_with(pfx.as_bytes())
                    }
                    _ => true,
                }
            }
            _ => true,
        }
    }

    #[inline(always)]
    fn classify_other_scalar(kind: NK, raw: &[u8], flags: u16) -> (LogicalType, ScalarValue) {
        match kind {
            NK::True => (LogicalType::Bool, ScalarValue::Bool(true)),
            NK::False => (LogicalType::Bool, ScalarValue::Bool(false)),
            NK::Number => {
                let s = core::str::from_utf8(raw).unwrap_or("0");
                super::super::parse::classify_logfmt_number(
                    s,
                    (flags & node_flags::HAS_FRAC_OR_EXP) != 0,
                )
            }
            _ => (
                LogicalType::Utf8,
                ScalarValue::Utf8(core::str::from_utf8(raw).unwrap_or("").into()),
            ),
        }
    }

    #[inline(always)]
    fn parse_f64_checked(raw: &[u8], flags: u16) -> Result<f64, &'static str> {
        if (flags & node_flags::HAS_FRAC_OR_EXP) == 0 {
            if let Some(v) = parse_i64_fast(raw) {
                return if v.unsigned_abs() <= F64_EXACT_INT_LIMIT {
                    Ok(v as f64)
                } else {
                    Err("Int64(>2^53)")
                };
            }
            if let Ok(s) = core::str::from_utf8(raw)
                && s.parse::<u64>().is_ok()
            {
                return Err("UInt64(>2^53)");
            }
        }
        if let Some(v) = parse_f64_fast(raw)
            && v.is_finite()
        {
            return Ok(v);
        }
        Err("overflow")
    }

    /// Validates that `(kind, raw, flags)` conforms to this column's schema without appending a
    /// row (used to catch schema drift on unvisited projected keys in rejected rows).
    #[inline(never)]
    pub(super) fn check_typed(&self, kind: NK, raw: &[u8], flags: u16) -> Result<(), &'static str> {
        if kind == NK::Null {
            return Ok(());
        }
        match self {
            Self::I64 { .. } => {
                if kind == NK::Number
                    && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                    && parse_i64_fast(raw).is_some()
                {
                    Ok(())
                } else {
                    Err(if kind == NK::Number {
                        "number"
                    } else {
                        "non-int64"
                    })
                }
            }
            Self::U64 { .. } => {
                if kind == NK::Number
                    && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                    && core::str::from_utf8(raw).is_ok_and(|s| s.parse::<u64>().is_ok())
                {
                    Ok(())
                } else {
                    Err(if kind == NK::Number {
                        "number"
                    } else {
                        "non-uint64"
                    })
                }
            }
            Self::F64 { .. } => {
                if kind == NK::Number {
                    Self::parse_f64_checked(raw, flags).map(|_| ())
                } else {
                    Err("non-float64")
                }
            }
            Self::Bool { .. } => match kind {
                NK::True | NK::False => Ok(()),
                _ => Err("non-bool"),
            },
            Self::Utf8 { .. } => Ok(()),
            Self::Other { ty, .. } => {
                let (vty, _) = Self::classify_other_scalar(kind, raw, flags);
                if is_compatible_for_schema(ty, &vty) {
                    Ok(())
                } else {
                    Err("incompatible")
                }
            }
        }
    }

    #[inline(always)]
    fn set_null_at(&mut self, ri: usize) {
        match self {
            Self::I64 { valid, .. }
            | Self::U64 { valid, .. }
            | Self::F64 { valid, .. }
            | Self::Bool { valid, .. } => valid.set_null(ri),
            Self::Utf8 { views, valid, .. } => {
                views[ri] = StringView::EMPTY;
                valid.set_null(ri);
            }
            Self::Other { vals, .. } => vals[ri] = ScalarValue::Null,
        }
    }

    #[inline]
    pub(super) fn write_typed_from_buf(
        &mut self,
        ri: usize,
        kind: NK,
        buf: &[u8],
        span: (usize, usize),
        flags: u16,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), &'static str> {
        let (off, len) = span;
        if kind == NK::Null {
            self.set_null_at(ri);
            return Ok(());
        }
        if let Self::Utf8 {
            views,
            valid,
            buffers,
            pack,
            buf_idx,
        } = self
        {
            let sv = match kind {
                NK::True => StringView::new_inline(b"true"),
                NK::False => StringView::new_inline(b"false"),
                _ => pack_string_view_from_buf(buf, off, len, buffers, pack, buf_idx, budget)
                    .ok_or("__oom__")?,
            };
            views[ri] = sv;
            valid.set_valid(ri);
            return Ok(());
        }
        self.write_typed(ri, kind, &buf[off..off + len], flags, budget)
    }

    #[inline]
    pub(super) fn write_typed(
        &mut self,
        ri: usize,
        kind: NK,
        raw: &[u8],
        flags: u16,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), &'static str> {
        if kind == NK::Null {
            self.set_null_at(ri);
            return Ok(());
        }
        match self {
            Self::I64 { vals, valid } => {
                if kind == NK::Number
                    && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                    && let Some(v) = parse_i64_fast(raw)
                {
                    vals[ri] = v;
                    valid.set_valid(ri);
                    return Ok(());
                }
                Err(if kind == NK::Number {
                    "number"
                } else {
                    "non-int64"
                })
            }
            Self::U64 { vals, valid } => {
                if kind == NK::Number
                    && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                    && let Ok(s) = core::str::from_utf8(raw)
                    && let Ok(v) = s.parse::<u64>()
                {
                    vals[ri] = v;
                    valid.set_valid(ri);
                    return Ok(());
                }
                Err(if kind == NK::Number {
                    "number"
                } else {
                    "non-uint64"
                })
            }
            Self::F64 { vals, valid } => {
                if kind == NK::Number {
                    let v = Self::parse_f64_checked(raw, flags)?;
                    vals[ri] = v;
                    valid.set_valid(ri);
                    return Ok(());
                }
                Err("non-float64")
            }
            Self::Bool { vals, valid } => match kind {
                NK::True => {
                    vals[ri] = 1;
                    valid.set_valid(ri);
                    Ok(())
                }
                NK::False => {
                    vals[ri] = 0;
                    valid.set_valid(ri);
                    Ok(())
                }
                _ => Err("non-bool"),
            },
            Self::Utf8 {
                views,
                valid,
                buffers,
                pack,
                buf_idx,
            } => {
                let bytes: &[u8] = match kind {
                    NK::True => b"true",
                    NK::False => b"false",
                    _ => raw,
                };
                let sv = pack_string_view_into(bytes, buffers, pack, buf_idx, budget)
                    .ok_or("__oom__")?;
                views[ri] = sv;
                valid.set_valid(ri);
                Ok(())
            }
            Self::Other { ty, vals } => {
                let (vty, sv) = Self::classify_other_scalar(kind, raw, flags);
                if !is_compatible_for_schema(ty, &vty) {
                    return Err("incompatible");
                }
                vals[ri] = coerce_scalar_to_type(ty, sv);
                Ok(())
            }
        }
    }

    pub(super) fn finish(
        self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(ColumnVector<'static>, usize), SourceError> {
        match self {
            Self::I64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(vals),
                        validity,
                    ),
                    0,
                ))
            }
            Self::U64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::UInt64,
                        ColumnData::FlatU64(vals),
                        validity,
                    ),
                    0,
                ))
            }
            Self::F64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::Float64,
                        ColumnData::FlatF64(vals),
                        validity,
                    ),
                    0,
                ))
            }
            Self::Bool { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::Bool,
                        ColumnData::FlatBool(vals),
                        validity,
                    ),
                    0,
                ))
            }
            Self::Utf8 {
                views,
                valid,
                mut buffers,
                pack,
                ..
            } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                let pack_bytes = pack.len();
                if !pack.is_empty() {
                    let backing =
                        BufferBacking::from_vec_with_budget(pack, budget).ok_or_else(oom_err)?;
                    buffers.push(backing);
                }
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::Utf8,
                        ColumnData::StringView { views, buffers },
                        validity,
                    ),
                    pack_bytes,
                ))
            }
            Self::Other { ty, vals } => ColumnVector::try_from_scalars(ty, &vals)
                .map(|cv| (cv, 0))
                .ok_or_else(oom_err),
        }
    }
}

/// Evaluates a simple raw-byte [`ScanPredicate`] directly against a staged [`RawValSpan`] before
/// `StringView` packing. Returns `None` if the predicate cannot be decided purely from raw bytes
/// (e.g. non-strict int drift needing `TypeMismatch`, or unsupported ops).
#[inline(always)]
pub(super) fn eval_raw_predicate(
    buf: &[u8],
    span: Option<RawValSpan>,
    pred: &ScanPredicate,
    typed_scalars: bool,
) -> Option<bool> {
    let sp = match span {
        None => {
            return match pred.op {
                PredicateOp::IsNull => Some(true),
                PredicateOp::IsNotNull => Some(false),
                PredicateOp::Cmp(..) => Some(false),
                PredicateOp::Prefix(_) => Some(false),
                _ => None,
            };
        }
        Some(s) => s,
    };
    debug_assert!(!sp.has_escape());
    let raw: &[u8] = if sp.is_bare() {
        b"true"
    } else {
        &buf[sp.start()..sp.end()]
    };
    let is_null = typed_scalars && !sp.is_quoted() && !sp.is_bare() && raw == b"null";
    match &pred.op {
        PredicateOp::IsNull => Some(is_null),
        PredicateOp::IsNotNull => Some(!is_null),
        PredicateOp::Cmp(op, ScalarValue::Int64(rhs)) => {
            if is_null {
                return Some(false);
            }
            if !typed_scalars || sp.is_quoted() || sp.is_bare() {
                return None;
            }
            // Fast branchless 3-digit non-negative ASCII check (e.g., HTTP status >= 500).
            if raw.len() == 3
                && *rhs == 500
                && *op == CmpOp::Ge
                && raw[0].wrapping_sub(b'1') <= 8
                && raw[1].wrapping_sub(b'0') < 10
                && raw[2].wrapping_sub(b'0') < 10
            {
                return Some(raw[0] >= b'5');
            }
            if !is_strict_json_int(raw) {
                return None;
            }
            let v = parse_i64_fast(raw)?;
            Some(op.matches(v.cmp(rhs)))
        }
        PredicateOp::Cmp(op, ScalarValue::Utf8(rhs)) => {
            if is_null {
                return Some(false);
            }
            Some(op.matches(raw.cmp(rhs.as_bytes())))
        }
        PredicateOp::Prefix(pfx) => {
            if is_null {
                return Some(false);
            }
            Some(raw.starts_with(pfx.as_bytes()))
        }
        _ => None,
    }
}

/// Sniffs `LogfmtMode::Auto` on a non-slice [`ReadAt`] reader by reading 4 KiB chunks (up to
/// 64 KiB) until 8 complete content lines are buffered or at least one complete content line and
/// every line starting before byte 4,096 is complete (matching `sniff_log_format_with_bom`).
pub(super) fn sniff_log_format_read_at(
    reader: &dyn ReadAt,
    opts: LogfmtOptions,
) -> DetectedLogFormat {
    match opts.mode {
        LogfmtMode::Logfmt => return DetectedLogFormat::Logfmt,
        LogfmtMode::Clf => return DetectedLogFormat::ApacheClf,
        LogfmtMode::Auto => {}
    }
    const INITIAL_SNIFF_LIMIT: usize = 4096;
    const MAX_COMMENT_SNIFF_LIMIT: usize = 64 * 1024;
    let total = reader.len().min(MAX_COMMENT_SNIFF_LIMIT as u64) as usize;
    if total == 0 {
        return DetectedLogFormat::Logfmt;
    }
    let mut prefix = Vec::with_capacity(total.min(INITIAL_SNIFF_LIMIT));
    let mut off = 0usize;
    let mut pos = 0usize;
    let mut sampled = 0u32;
    let mut bom_checked = false;
    while off < total {
        let step = (total - off).min(INITIAL_SNIFF_LIMIT);
        let base = prefix.len();
        prefix.resize(base + step, 0);
        if reader
            .read_exact_at(off as u64, &mut prefix[base..base + step])
            .is_err()
        {
            prefix.truncate(base);
            break;
        }
        off += step;
        if !bom_checked {
            bom_checked = true;
            if prefix.starts_with(b"\xEF\xBB\xBF") {
                pos = 3;
            }
        }
        while pos < prefix.len() && sampled < 8 {
            if sampled > 0 && pos >= INITIAL_SNIFF_LIMIT {
                break;
            }
            let nl = match memchr::memchr(b'\n', &prefix[pos..]) {
                Some(r) => pos + r,
                None if off >= total => prefix.len(),
                None => break,
            };
            let raw_line = &prefix[pos..nl];
            let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
            pos = if nl < prefix.len() {
                nl + 1
            } else {
                prefix.len()
            };
            if !is_blank_or_comment(line, opts.allow_comments) {
                sampled += 1;
            }
        }
        if sampled >= 8 || (sampled > 0 && pos >= INITIAL_SNIFF_LIMIT) {
            break;
        }
    }
    sniff_log_format(&prefix, opts.mode, opts.allow_comments)
}

/// Returns `true` when `pred` can be safely evaluated on raw bytes inside the projection fast
/// path.
#[inline]
pub fn supports_raw_byte_predicate(pred: &ScanPredicate, schema: &[LogicalType]) -> bool {
    let Some(ty) = schema.get(pred.col) else {
        return false;
    };
    match &pred.op {
        PredicateOp::IsNull | PredicateOp::IsNotNull => true,
        PredicateOp::Cmp(_, ScalarValue::Int64(_)) => *ty == LogicalType::Int64,
        PredicateOp::Cmp(_, ScalarValue::Utf8(_)) | PredicateOp::Prefix(_) => {
            *ty == LogicalType::Utf8
        }
        _ => false,
    }
}
