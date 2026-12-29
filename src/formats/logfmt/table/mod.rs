//! Parallel morsel-driven columnar reader and raw-byte projection pushdown for `logfmt`/CLF logs.

#![forbid(unsafe_code)]

mod adaptive;
mod morsel;
mod project;
mod schema;
#[cfg(test)]
mod tests;

pub use morsel::{
    read_logfmt_table_batches, read_logfmt_table_batches_parallel,
    read_logfmt_table_batches_parallel_with_budget,
};
pub use project::{LogfmtProjectedCursor, LogfmtProjectedReader};
pub use schema::{sniff_logfmt_schema, supports_raw_byte_predicate};

use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec::Vec;

use super::parse::load_u64_masked;
use crate::model::columnar::builders::{PackGrowth, mark_null, try_new_inlined_view_fast};
use crate::model::columnar::{
    BudgetAccount, BufferBacking, BufferBackingList, LogicalType, OwnedBatch, StringView,
    ValidityBitmap, widen_logical_type,
};
use crate::model::{ParseError, SourceError, SourceErrorKind};

const PACK_LIMIT: usize = PackGrowth::DEFAULT_FIXED_1M.0;
const MIN_MORSEL_BYTES: usize = 64 * 1024;
const MAX_MORSEL_BYTES: usize = 256 * 1024;
const MAX_LOGFMT_LINE_BYTES: usize = 16 * 1024 * 1024;
const KEY_CACHE_SLOTS: usize = 16;

/// Result of reading an entire `logfmt`/CLF byte buffer into schema-reconciled [`OwnedBatch`]es.
#[derive(Debug)]
pub struct LogfmtTableResult {
    /// Discovered column names in order of first appearance.
    pub names: Vec<String>,
    /// Reconciled logical types aligned with `names`.
    pub schema: Vec<LogicalType>,
    /// Schema-reconciled columnar batches.
    pub batches: Vec<OwnedBatch>,
}

/// Shared masked 16-byte word key matcher used by `PredictedKey` and `ProjectedKeySlot`.
#[inline(always)]
fn match_masked_key(
    buf: &[u8],
    off: usize,
    len: usize,
    word0: u64,
    word1: u64,
    exp: usize,
) -> bool {
    if exp != len {
        return false;
    }
    if len <= 8 {
        load_u64_masked(buf, off, len) == word0
    } else {
        load_u64_masked(buf, off, 8) == word0 && load_u64_masked(buf, off + 8, len - 8) == word1
    }
}

/// Resolves a [`StringView`] against its owning `buffers` and active `pack` buffer.
#[inline(always)]
fn resolve_string_view<'a>(
    sv: &'a StringView,
    buffers: &'a BufferBackingList<'static>,
    pack: &'a [u8],
) -> &'a [u8] {
    if let Some(inl) = sv.inline_bytes() {
        inl
    } else {
        let bi = sv.buf_idx().unwrap_or(0) as usize;
        let off = sv.offset().unwrap_or(0) as usize;
        let bufs = buffers.as_slice();
        let slice = if bi < bufs.len() {
            bufs[bi].as_slice()
        } else {
            pack
        };
        &slice[off..off + sv.len()]
    }
}

/// Widens a column's [`LogicalType`] while guarding `Int64(>2^53) + Float64 -> Variant`.
#[inline(always)]
fn widen_col_type(current: &LogicalType, incoming: &LogicalType, has_gt_2p53: bool) -> LogicalType {
    let widened = widen_logical_type(current, incoming);
    if widened == LogicalType::Float64 && has_gt_2p53 {
        LogicalType::Variant
    } else {
        widened
    }
}

/// Validates strict RFC 8259 integer syntax (no `+`, no leading zeros like `007`/`0600`).
#[inline(always)]
fn is_strict_json_int(raw: &[u8]) -> bool {
    let Some(&b0) = raw.first() else {
        return false;
    };
    let digits = if b0 == b'-' { &raw[1..] } else { raw };
    let Some(&d0) = digits.first() else {
        return false;
    };
    if d0 == b'0' {
        digits.len() == 1
    } else if d0.is_ascii_digit() {
        digits[1..].iter().all(u8::is_ascii_digit)
    } else {
        false
    }
}

/// Builds an inline [`StringView`] (`len <= 12`) directly from `buf[off..off + len]` with a single
/// unaligned masked load when `off + 12 <= buf.len()` (zero `memcpy`).
#[inline(always)]
fn inline_string_view_from_buf(buf: &[u8], off: usize, len: usize) -> StringView {
    debug_assert!(len <= 12);
    if len == 0 {
        return StringView::EMPTY;
    }
    if off + 12 <= buf.len() {
        let lo = u32::from_le_bytes([buf[off], buf[off + 1], buf[off + 2], buf[off + 3]]);
        let hi = u64::from_le_bytes([
            buf[off + 4],
            buf[off + 5],
            buf[off + 6],
            buf[off + 7],
            buf[off + 8],
            buf[off + 9],
            buf[off + 10],
            buf[off + 11],
        ]);
        let (lo_m, hi_m) = if len <= 4 {
            (lo & (u32::MAX >> ((4 - len) * 8)), 0)
        } else if len < 12 {
            (lo, hi & ((1u64 << ((len - 4) * 8)) - 1))
        } else {
            (lo, hi)
        };
        StringView::from_inline_masked(len as u32, lo_m, hi_m)
    } else {
        try_new_inlined_view_fast(&buf[off..off + len]).expect("len <= 12")
    }
}

#[inline(always)]
fn bm_set_null(valid: &mut Option<ValidityBitmap>, cur_len: usize, ri: usize) {
    if ri < cur_len {
        let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(cur_len));
        bm.set_null(ri);
    } else {
        mark_null(valid, cur_len);
    }
}

#[inline(always)]
fn bm_set_valid(valid: &mut Option<ValidityBitmap>, cur_len: usize, ri: usize) {
    if let Some(bm) = valid {
        debug_assert!(ri < cur_len);
        if cur_len == 1 {
            *valid = None;
        } else {
            bm.set_valid(ri);
        }
    }
}

#[inline]
fn bm_pad_nulls(valid: &mut Option<ValidityBitmap>, cur: usize, add: usize) {
    let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(cur));
    for _ in 0..add {
        bm.push(false);
    }
}

#[inline(always)]
fn pack_string_view_outline(
    bytes: &[u8],
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    let len = bytes.len();
    if len > PACK_LIMIT {
        return pack_string_view_large(bytes, buffers, pack, buf_idx, budget);
    }
    if !pack.is_empty() && pack.len().saturating_add(len) > PACK_LIMIT {
        flush_pack_buf(buffers, pack, buf_idx, budget)?;
    }
    let off = u32::try_from(pack.len()).ok()?;
    if pack.capacity() - pack.len() < len {
        pack.try_reserve(len.max(4096)).ok()?;
    }
    let cur_bi = *buf_idx;
    if cur_bi > i32::MAX as u32 || off > i32::MAX as u32 {
        return None;
    }
    pack.extend_from_slice(bytes);
    let pfx = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    Some(StringView::from_inline_masked(
        len as u32,
        pfx,
        ((off as u64) << 32) | (cur_bi as u64),
    ))
}

#[inline(always)]
fn pack_string_view_into(
    bytes: &[u8],
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    if let Some(sv) = try_new_inlined_view_fast(bytes) {
        return Some(sv);
    }
    pack_string_view_outline(bytes, buffers, pack, buf_idx, budget)
}

#[inline(always)]
fn pack_string_view_from_buf(
    buf: &[u8],
    off: usize,
    len: usize,
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    if len <= 12 {
        return Some(inline_string_view_from_buf(buf, off, len));
    }
    pack_string_view_outline(&buf[off..off + len], buffers, pack, buf_idx, budget)
}

#[inline(never)]
fn flush_pack_buf(
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<()> {
    let data = core::mem::take(pack);
    let backing = BufferBacking::from_vec_with_budget(data, budget)?;
    let idx = buffers.push(backing);
    *buf_idx = idx.checked_add(1)?;
    Some(())
}

#[inline(never)]
fn pack_string_view_large(
    bytes: &[u8],
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    if !pack.is_empty() {
        flush_pack_buf(buffers, pack, buf_idx, budget)?;
    }
    let next_idx = *buf_idx;
    let sv = StringView::try_new_outline(bytes, next_idx, 0)?;
    let mut owned = Vec::new();
    owned.try_reserve_exact(bytes.len()).ok()?;
    owned.extend_from_slice(bytes);
    let backing = BufferBacking::from_vec_with_budget(owned, budget)?;
    let pushed_idx = buffers.push(backing);
    debug_assert_eq!(pushed_idx, next_idx);
    *buf_idx = pushed_idx.checked_add(1)?;
    Some(sv)
}

#[inline]
fn oom_err() -> SourceError {
    SourceError::new("logfmt", SourceErrorKind::OutOfMemory, "out of memory")
}

#[inline]
fn cancelled_err() -> SourceError {
    SourceError::new("logfmt", SourceErrorKind::Cancelled, "cancelled")
}

#[inline]
fn type_drift_err(name: &str, target: &LogicalType, actual: &str, foff: u64) -> SourceError {
    SourceError::new(
        "logfmt",
        SourceErrorKind::TypeMismatch,
        alloc::format!("column '{name}' drifted from {target:?} to {actual} at byte {foff}"),
    )
    .with_offset(foff)
}

#[inline]
fn parse_err_to_source(mut e: ParseError, base_off: u64) -> SourceError {
    e.offset = e.offset.saturating_add(base_off);
    let mut s = SourceError::from(e);
    s.format = "logfmt";
    s
}
