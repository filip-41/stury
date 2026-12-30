//! Compact columnar row store and lightweight index-heap [`TopKCollector`]
//! (`ORDER BY ... LIMIT k`).

use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;

use crate::ir::{CmpMode, SortKey};
use crate::model::columnar::hash::{f64_to_minmax_u64, f64_to_sortable_u64};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, BufferBackingList, ColumnData, ColumnVector, LogicalType,
    OwnedBatch, ScalarValue, StringView, ValidityBitmap, VectorBatch,
};

use super::super::EngineError;
use super::super::budget::MemoryReservation;
use super::super::row_store::{append_arena_view, flush_arena_chunk};
use super::super::unwrap_dict_type;
use super::gather::scalars_rows_to_owned_batch_with_budget;
use super::{
    check_sort_keys, cmp_col_row_vs_scalar, cmp_nulls, cmp_scalars, col_row_is_null, f64_sort_key,
};

const STATE_VALID: u8 = 0;
const STATE_NULL: u8 = 1;
const STATE_ABSENT: u8 = 2;
const INLINE_BYTES_LIMIT: usize = 12;
const MAX_ARENA_BYTES: usize = i32::MAX as usize;

#[inline(always)]
fn prefix4_be(b: &[u8]) -> u32 {
    let mut a = [0u8; 4];
    let n = b.len().min(4);
    a[..n].copy_from_slice(&b[..n]);
    u32::from_be_bytes(a)
}

#[derive(Debug)]
enum SlotKind {
    I64(Vec<i64>),
    U64(Vec<u64>),
    I32(Vec<i32>),
    I128(Vec<i128>),
    F64(Vec<f64>),
    Bool(Vec<u8>),
    Bytes {
        views: Vec<StringView>,
        arena: Vec<u8>,
        live_bytes: usize,
    },
    Other {
        vals: Vec<ScalarValue>,
        extra_bytes: usize,
    },
}

#[derive(Clone, Copy)]
enum ColSource<'a, 'b> {
    Col(&'a ColumnVector<'b>, usize),
    Slot(&'a SlotCol, usize),
}

#[derive(Clone, Copy)]
enum RowSource<'a, 'b> {
    Batch(&'a VectorBatch<'b>, usize),
    Store(&'a CompactRowStore, usize),
}

impl<'a, 'b> RowSource<'a, 'b> {
    #[inline(always)]
    fn col(self, c: usize) -> ColSource<'a, 'b> {
        match self {
            Self::Batch(batch, phys) => ColSource::Col(&batch.columns[c], phys),
            Self::Store(store, slot) => ColSource::Slot(&store.cols[c], slot),
        }
    }

    #[inline(always)]
    fn col_bytes_len(self, c: usize) -> usize {
        match self {
            Self::Batch(batch, phys) => col_bytes_len(&batch.columns[c], phys),
            Self::Store(store, slot) => {
                let src = &store.cols[c];
                if src.state_at(slot) == STATE_VALID {
                    src.bytes_at(slot).len()
                } else {
                    0
                }
            }
        }
    }

    #[inline(always)]
    fn with_col_bytes<R>(self, c: usize, f: impl FnOnce(&[u8]) -> R) -> R {
        match self {
            Self::Batch(batch, phys) => with_col_bytes(&batch.columns[c], phys, f),
            Self::Store(store, slot) => {
                let src = &store.cols[c];
                if src.state_at(slot) == STATE_VALID {
                    f(src.bytes_at(slot))
                } else {
                    f(&[])
                }
            }
        }
    }
}

#[derive(Debug)]
struct SlotCol {
    kind: SlotKind,
    /// Lazily allocated only when a null or absent value is stored (`0=valid, 1=null, 2=absent`).
    states: Option<Vec<u8>>,
}

impl SlotCol {
    fn new(ty: &LogicalType, cap: usize) -> Self {
        let kind = match ty.unwrap_dict() {
            LogicalType::Int64
            | LogicalType::Timestamp64 { .. }
            | LogicalType::Decimal {
                precision: 10..=18, ..
            } => SlotKind::I64(Vec::with_capacity(cap)),
            LogicalType::UInt64 => SlotKind::U64(Vec::with_capacity(cap)),
            LogicalType::Int32
            | LogicalType::Date32
            | LogicalType::Decimal {
                precision: 0..=9, ..
            } => SlotKind::I32(Vec::with_capacity(cap)),
            LogicalType::Decimal { .. } => SlotKind::I128(Vec::with_capacity(cap)),
            LogicalType::Float64 => SlotKind::F64(Vec::with_capacity(cap)),
            LogicalType::Bool => SlotKind::Bool(Vec::with_capacity(cap)),
            LogicalType::Utf8 | LogicalType::Binary => SlotKind::Bytes {
                views: Vec::with_capacity(cap),
                arena: Vec::new(),
                live_bytes: 0,
            },
            _ => SlotKind::Other {
                vals: Vec::with_capacity(cap),
                extra_bytes: 0,
            },
        };
        Self { kind, states: None }
    }

    #[inline]
    fn len(&self) -> usize {
        match &self.kind {
            SlotKind::I64(v) => v.len(),
            SlotKind::U64(v) => v.len(),
            SlotKind::I32(v) => v.len(),
            SlotKind::I128(v) => v.len(),
            SlotKind::F64(v) => v.len(),
            SlotKind::Bool(v) => v.len(),
            SlotKind::Bytes { views, .. } => views.len(),
            SlotKind::Other { vals, .. } => vals.len(),
        }
    }

    #[inline(always)]
    fn state_at(&self, slot: usize) -> u8 {
        self.states.as_ref().map_or(STATE_VALID, |s| s[slot])
    }

    #[inline(always)]
    fn is_null_or_absent(&self, slot: usize) -> bool {
        self.state_at(slot) != STATE_VALID
    }

    #[inline]
    fn set_state(&mut self, slot: usize, state: u8, total_len: usize) {
        if state == STATE_VALID {
            if let Some(st) = self.states.as_mut() {
                if st.len() < total_len {
                    st.resize(total_len, STATE_VALID);
                }
                st[slot] = STATE_VALID;
            }
        } else {
            let st = self
                .states
                .get_or_insert_with(|| vec![STATE_VALID; total_len]);
            if st.len() < total_len {
                st.resize(total_len, STATE_VALID);
            }
            st[slot] = state;
        }
    }

    #[inline]
    fn estimated_bytes(&self) -> usize {
        let base = match &self.kind {
            SlotKind::I64(v) => v.len().saturating_mul(8),
            SlotKind::U64(v) => v.len().saturating_mul(8),
            SlotKind::I32(v) => v.len().saturating_mul(4),
            SlotKind::I128(v) => v.len().saturating_mul(16),
            SlotKind::F64(v) => v.len().saturating_mul(8),
            SlotKind::Bool(v) => v.len(),
            SlotKind::Bytes { views, arena, .. } => views
                .len()
                .saturating_mul(core::mem::size_of::<StringView>())
                .saturating_add(arena.len()),
            SlotKind::Other { vals, extra_bytes } => vals
                .len()
                .saturating_mul(core::mem::size_of::<ScalarValue>())
                .saturating_add(*extra_bytes),
        };
        base.saturating_add(self.states.as_ref().map_or(0, Vec::len))
    }

    #[inline(always)]
    fn bytes_at(&self, slot: usize) -> &[u8] {
        match &self.kind {
            SlotKind::Bytes { views, arena, .. } => {
                let sv = views[slot];
                if let Some(inl) = sv.inline_bytes() {
                    // `inline_bytes` borrows from local `sv`; read from `views[slot]` instead.
                    let _ = inl;
                    views[slot].inline_bytes().unwrap()
                } else {
                    let off = sv.offset().unwrap_or(0) as usize;
                    &arena[off..off + sv.len()]
                }
            }
            _ => &[],
        }
    }

    fn store_bytes_into(
        views: &mut Vec<StringView>,
        arena: &mut Vec<u8>,
        live_bytes: &mut usize,
        slot: Option<usize>,
        bytes: &[u8],
        max_arena_bytes: usize,
        mut peak_ctx: Option<(&mut usize, usize)>,
    ) -> Result<(), EngineError> {
        let old_len = slot.map_or(0, |idx| {
            let old = views[idx];
            if old.is_inline() { 0 } else { old.len() }
        });
        let live_after_evict = live_bytes.saturating_sub(old_len);
        let sv = if let Some(inl) = StringView::try_new_inline(bytes) {
            inl
        } else {
            if live_after_evict
                .checked_add(bytes.len())
                .is_none_or(|end| end > max_arena_bytes)
            {
                return Err(EngineError::OutOfMemory);
            }
            if arena
                .len()
                .checked_add(bytes.len())
                .is_none_or(|end| end > max_arena_bytes)
            {
                debug_assert!(slot.is_none());
                return Err(EngineError::OutOfMemory);
            }
            let off = i32::try_from(arena.len())
                .map(|v| v as u32)
                .map_err(|_| EngineError::OutOfMemory)?;
            let sv = StringView::try_new_outline(bytes, 0, off).ok_or(EngineError::OutOfMemory)?;
            if slot.is_none() {
                arena
                    .try_reserve(bytes.len())
                    .map_err(|_| EngineError::OutOfMemory)?;
            } else {
                debug_assert!(arena.capacity() - arena.len() >= bytes.len());
            }
            arena.extend_from_slice(bytes);
            sv
        };
        if slot.is_some() {
            *live_bytes = live_after_evict;
        }
        if !sv.is_inline() {
            *live_bytes = live_bytes.saturating_add(bytes.len());
        }
        if let Some(idx) = slot {
            views[idx] = sv;
            if arena.len() > live_bytes.saturating_mul(2).saturating_add(4096) {
                Self::record_compact_peak(&mut peak_ctx, views.len(), arena.len(), *live_bytes);
                let _ = Self::compact_bytes_arena(views, arena, live_bytes);
            }
        } else {
            views.push(sv);
        }
        Ok(())
    }

    #[inline]
    fn record_compact_peak(
        peak_ctx: &mut Option<(&mut usize, usize)>,
        views_len: usize,
        arena_len: usize,
        live_bytes: usize,
    ) {
        if let Some((peak, base)) = peak_ctx.as_mut() {
            let used = base
                .saturating_add(views_len.saturating_mul(core::mem::size_of::<StringView>()))
                .saturating_add(arena_len.saturating_add(live_bytes));
            **peak = (**peak).max(used);
        }
    }

    #[inline(never)]
    fn build_compacted_with_overwrite(
        views: &[StringView],
        arena: &[u8],
        live_after_evict: usize,
        slot: usize,
        bytes: &[u8],
    ) -> Result<(Vec<StringView>, Vec<u8>, usize), EngineError> {
        let new_cap = live_after_evict
            .checked_add(bytes.len())
            .ok_or(EngineError::OutOfMemory)?;
        let mut new_views = super::try_vec_with_capacity(views.len())?;
        let mut new_arena = super::try_vec_with_capacity(new_cap)?;
        let mut new_live = 0usize;
        for (j, &sv) in views.iter().enumerate() {
            if j == slot {
                let off = i32::try_from(new_arena.len())
                    .map(|v| v as u32)
                    .map_err(|_| EngineError::OutOfMemory)?;
                new_arena.extend_from_slice(bytes);
                let new_sv =
                    StringView::try_new_outline(bytes, 0, off).ok_or(EngineError::OutOfMemory)?;
                new_views.push(new_sv);
                new_live = new_live.saturating_add(bytes.len());
            } else if sv.is_inline() {
                new_views.push(sv);
            } else {
                let off = sv.offset().unwrap_or(0) as usize;
                let len = sv.len();
                let new_off = i32::try_from(new_arena.len())
                    .map(|v| v as u32)
                    .map_err(|_| EngineError::OutOfMemory)?;
                new_arena.extend_from_slice(&arena[off..off + len]);
                new_views.push(sv.with_loc(0, new_off));
                new_live = new_live.saturating_add(len);
            }
        }
        Ok((new_views, new_arena, new_live))
    }

    #[inline(never)]
    fn compact_bytes_arena(
        views: &mut [StringView],
        arena: &mut Vec<u8>,
        live_bytes: &mut usize,
    ) -> Result<(), EngineError> {
        let mut new_arena = super::try_vec_with_capacity(*live_bytes)?;
        let mut live = 0usize;
        for sv in views.iter_mut() {
            if !sv.is_inline() {
                let off = sv.offset().unwrap_or(0) as usize;
                let len = sv.len();
                let new_off = i32::try_from(new_arena.len())
                    .map(|v| v as u32)
                    .map_err(|_| EngineError::OutOfMemory)?;
                new_arena.extend_from_slice(&arena[off..off + len]);
                *sv = sv.with_loc(0, new_off);
                live = live.saturating_add(len);
            }
        }
        *arena = new_arena;
        *live_bytes = live;
        Ok(())
    }

    fn prepare_bytes_overwrite(
        &mut self,
        col_idx: usize,
        slot: usize,
        bytes: &[u8],
        max_arena_bytes: usize,
        staged: &mut Vec<StagedBytesOverwrite>,
        peak_info: Option<(&mut usize, usize, &mut usize)>,
    ) -> Result<(), EngineError> {
        if bytes.len() <= INLINE_BYTES_LIMIT {
            return Ok(());
        }
        let SlotKind::Bytes {
            views,
            arena,
            live_bytes,
        } = &mut self.kind
        else {
            return Ok(());
        };
        let old = views[slot];
        let old_len = if old.is_inline() { 0 } else { old.len() };
        let live_after_evict = live_bytes.saturating_sub(old_len);
        let new_live = live_after_evict
            .checked_add(bytes.len())
            .filter(|&end| end <= max_arena_bytes)
            .ok_or(EngineError::OutOfMemory)?;
        if arena
            .len()
            .checked_add(bytes.len())
            .is_some_and(|end| end <= max_arena_bytes)
        {
            arena
                .try_reserve(bytes.len())
                .map_err(|_| EngineError::OutOfMemory)?;
            return Ok(());
        }
        let (new_views, new_arena, live) =
            Self::build_compacted_with_overwrite(views, arena, live_after_evict, slot, bytes)?;
        if let Some((peak, base_total, staged_bytes)) = peak_info {
            *staged_bytes = staged_bytes
                .saturating_add(
                    views
                        .len()
                        .saturating_mul(core::mem::size_of::<StringView>()),
                )
                .saturating_add(new_live);
            *peak = (*peak).max(base_total.saturating_add(*staged_bytes));
        }
        staged.push(StagedBytesOverwrite {
            col_idx,
            views: new_views,
            arena: new_arena,
            live_bytes: live,
        });
        Ok(())
    }

    fn apply_staged_bytes(&mut self, slot: usize, staged: StagedBytesOverwrite) {
        let SlotKind::Bytes {
            views,
            arena,
            live_bytes,
        } = &mut self.kind
        else {
            unreachable!("staged bytes overwrite on non-Bytes column");
        };
        *views = staged.views;
        *arena = staged.arena;
        *live_bytes = staged.live_bytes;
        let new_len = self.len();
        self.set_state(slot, STATE_VALID, new_len);
    }

    fn write_from_source(
        &mut self,
        dst_slot: Option<usize>,
        src: ColSource<'_, '_>,
        max_arena_bytes: usize,
        peak_ctx: Option<(&mut usize, usize)>,
    ) -> Result<(), EngineError> {
        let state = match src {
            ColSource::Col(col, phys) => {
                if col_row_is_null(col, phys) {
                    if col.is_absent(phys) {
                        STATE_ABSENT
                    } else {
                        STATE_NULL
                    }
                } else {
                    STATE_VALID
                }
            }
            ColSource::Slot(scol, src_slot) => scol.state_at(src_slot),
        };
        let write_idx = dst_slot.unwrap_or_else(|| self.len());
        macro_rules! write_val {
            ($dst:expr, $val:expr) => {
                if let Some(i) = dst_slot {
                    $dst[i] = $val;
                } else {
                    $dst.push($val);
                }
            };
        }
        macro_rules! write_prim {
            ($dst:expr, $var:ident, $read:ident, $zero:expr) => {{
                let val = match src {
                    ColSource::Col(col, phys) => {
                        if state == STATE_VALID {
                            $read(col, phys)
                        } else {
                            $zero
                        }
                    }
                    ColSource::Slot(scol, src_slot) => match &scol.kind {
                        SlotKind::$var(s) => s[src_slot],
                        _ => unreachable!("mismatched CompactRowStore column types"),
                    },
                };
                write_val!($dst, val);
            }};
        }
        match &mut self.kind {
            SlotKind::I64(dst) => write_prim!(dst, I64, read_col_i64, 0),
            SlotKind::U64(dst) => write_prim!(dst, U64, read_col_u64, 0),
            SlotKind::I32(dst) => write_prim!(dst, I32, read_col_i32, 0),
            SlotKind::I128(dst) => write_prim!(dst, I128, read_col_i128, 0),
            SlotKind::F64(dst) => write_prim!(dst, F64, read_col_f64, 0.0),
            SlotKind::Bool(dst) => write_prim!(dst, Bool, read_col_bool, 0),
            SlotKind::Bytes {
                views,
                arena,
                live_bytes,
            } => match src {
                ColSource::Col(col, phys) if state == STATE_VALID => {
                    write_col_bytes(
                        col,
                        phys,
                        views,
                        arena,
                        live_bytes,
                        dst_slot,
                        max_arena_bytes,
                        peak_ctx,
                    )?;
                }
                ColSource::Slot(scol, src_slot) if state == STATE_VALID => {
                    Self::store_bytes_into(
                        views,
                        arena,
                        live_bytes,
                        dst_slot,
                        scol.bytes_at(src_slot),
                        max_arena_bytes,
                        peak_ctx,
                    )?;
                }
                _ => {
                    Self::store_bytes_into(
                        views,
                        arena,
                        live_bytes,
                        dst_slot,
                        &[],
                        max_arena_bytes,
                        peak_ctx,
                    )?;
                }
            },
            SlotKind::Other { vals, extra_bytes } => {
                let sv = match src {
                    ColSource::Col(col, phys) => col.slice_row_typed_scalar(phys),
                    ColSource::Slot(scol, src_slot) => match &scol.kind {
                        SlotKind::Other { vals: src_vals, .. } => src_vals[src_slot].clone(),
                        _ => unreachable!("mismatched CompactRowStore column types"),
                    },
                };
                let add = sv.heap_bytes();
                if let Some(i) = dst_slot {
                    *extra_bytes = extra_bytes
                        .saturating_sub(vals[i].heap_bytes())
                        .saturating_add(add);
                    vals[i] = sv;
                } else {
                    *extra_bytes = extra_bytes.saturating_add(add);
                    vals.push(sv);
                }
            }
        }
        let new_len = self.len();
        self.set_state(write_idx, state, new_len);
        Ok(())
    }

    fn to_scalar(&self, slot: usize, ty: &LogicalType) -> ScalarValue {
        match self.state_at(slot) {
            STATE_NULL => return ScalarValue::Null,
            STATE_ABSENT => return ScalarValue::Absent,
            _ => {}
        }
        match (&self.kind, ty.unwrap_dict()) {
            (SlotKind::I64(v), LogicalType::Timestamp64 { unit, tz_id }) => {
                ScalarValue::Timestamp64 {
                    ticks: v[slot],
                    unit: *unit,
                    tz_id: *tz_id,
                }
            }
            (SlotKind::I64(v), LogicalType::Decimal { precision, scale }) => {
                ScalarValue::Decimal128 {
                    value: i128::from(v[slot]),
                    precision: *precision,
                    scale: *scale,
                }
            }
            (SlotKind::I64(v), _) => ScalarValue::Int64(v[slot]),
            (SlotKind::U64(v), _) => ScalarValue::UInt64(v[slot]),
            (SlotKind::I32(v), LogicalType::Date32) => ScalarValue::Date32(v[slot]),
            (SlotKind::I32(v), LogicalType::Decimal { precision, scale }) => {
                ScalarValue::Decimal128 {
                    value: i128::from(v[slot]),
                    precision: *precision,
                    scale: *scale,
                }
            }
            (SlotKind::I32(v), _) => ScalarValue::Int32(v[slot]),
            (SlotKind::I128(v), LogicalType::Decimal { precision, scale }) => {
                ScalarValue::Decimal128 {
                    value: v[slot],
                    precision: *precision,
                    scale: *scale,
                }
            }
            (SlotKind::I128(v), _) => ScalarValue::Int128(v[slot]),
            (SlotKind::F64(v), _) => ScalarValue::Float64(v[slot]),
            (SlotKind::Bool(v), _) => ScalarValue::Bool(v[slot] != 0),
            (SlotKind::Bytes { .. }, LogicalType::Binary) => {
                ScalarValue::Binary(self.bytes_at(slot).to_vec())
            }
            (SlotKind::Bytes { .. }, _) => ScalarValue::Utf8(
                alloc::string::String::from_utf8_lossy(self.bytes_at(slot)).into_owned(),
            ),
            (SlotKind::Other { vals, .. }, _) => vals[slot].clone(),
        }
    }
}

macro_rules! define_read_col_prim {
    ($name:ident, $ty:ty, $flat:ident, $flat_map:expr, $zero:expr, { $( $pat:pat => $expr:expr ),+ $(,)? }) => {
        #[inline(always)]
        fn $name(col: &ColumnVector<'_>, phys: usize) -> $ty {
            let from_scalar = |v: &ScalarValue| match v {
                $( $pat => $expr, )+
                _ => $zero,
            };
            match &col.data {
                ColumnData::$flat(v) => ($flat_map)(v[phys]),
                ColumnData::Dictionary { keys, values } => $name(values, keys.get(phys)),
                ColumnData::Constant { value, .. } => from_scalar(value),
                _ => from_scalar(&col.slice_row_typed_scalar(phys)),
            }
        }
    };
}

define_read_col_prim!(read_col_i64, i64, FlatI64, |x| x, 0, {
    ScalarValue::Int64(x) | ScalarValue::Timestamp64 { ticks: x, .. } => *x,
    ScalarValue::Decimal128 { value: x, .. } => *x as i64,
});
define_read_col_prim!(read_col_u64, u64, FlatU64, |x| x, 0, { ScalarValue::UInt64(x) => *x });
define_read_col_prim!(read_col_i32, i32, FlatI32, |x| x, 0, {
    ScalarValue::Int32(x) | ScalarValue::Date32(x) => *x,
    ScalarValue::Decimal128 { value: x, .. } => *x as i32,
});
define_read_col_prim!(read_col_i128, i128, FlatI128, |x| x, 0, {
    ScalarValue::Int128(x) | ScalarValue::Decimal128 { value: x, .. } => *x,
});
define_read_col_prim!(read_col_f64, f64, FlatF64, |x| x, 0.0, { ScalarValue::Float64(x) => *x });
define_read_col_prim!(read_col_bool, u8, FlatBool, |x| u8::from(x != 0), 0, {
    ScalarValue::Bool(x) => u8::from(*x),
});

#[inline]
fn col_bytes_len(col: &ColumnVector<'_>, phys: usize) -> usize {
    if col_row_is_null(col, phys) {
        return 0;
    }
    match &col.data {
        ColumnData::StringView { views, .. } => views[phys].len(),
        ColumnData::Dictionary { keys, values } => col_bytes_len(values, keys.get(phys)),
        ColumnData::Constant { value, .. } => match value {
            ScalarValue::Utf8(s) => s.len(),
            ScalarValue::Binary(b) => b.len(),
            _ => 0,
        },
        _ => match col.slice_row_typed_scalar(phys) {
            ScalarValue::Utf8(s) => s.len(),
            ScalarValue::Binary(b) => b.len(),
            _ => 0,
        },
    }
}

#[inline]
fn with_col_bytes<R>(col: &ColumnVector<'_>, phys: usize, f: impl FnOnce(&[u8]) -> R) -> R {
    if col_row_is_null(col, phys) {
        return f(&[]);
    }
    match &col.data {
        ColumnData::StringView { views, buffers } => f(views[phys].as_bytes(buffers)),
        ColumnData::Dictionary { keys, values } => with_col_bytes(values, keys.get(phys), f),
        ColumnData::Constant { value, .. } => match value {
            ScalarValue::Utf8(s) => f(s.as_bytes()),
            ScalarValue::Binary(b) => f(b),
            _ => f(&[]),
        },
        _ => match col.slice_row_typed_scalar(phys) {
            ScalarValue::Utf8(s) => f(s.as_bytes()),
            ScalarValue::Binary(b) => f(&b),
            _ => f(&[]),
        },
    }
}

#[allow(clippy::too_many_arguments)]
#[inline]
fn write_col_bytes(
    col: &ColumnVector<'_>,
    phys: usize,
    views: &mut Vec<StringView>,
    arena: &mut Vec<u8>,
    live_bytes: &mut usize,
    slot: Option<usize>,
    max_arena_bytes: usize,
    peak_ctx: Option<(&mut usize, usize)>,
) -> Result<(), EngineError> {
    with_col_bytes(col, phys, |bytes| {
        SlotCol::store_bytes_into(
            views,
            arena,
            live_bytes,
            slot,
            bytes,
            max_arena_bytes,
            peak_ctx,
        )
    })
}

#[inline]
fn cmp_slot_col_across(
    col_a: &SlotCol,
    a: usize,
    col_b: &SlotCol,
    b: usize,
    key: &SortKey,
    mode: CmpMode,
) -> Ordering {
    if let Some(ord) = cmp_nulls(
        col_a.is_null_or_absent(a),
        col_b.is_null_or_absent(b),
        key,
        mode,
    ) {
        return ord;
    }
    let ord = match (&col_a.kind, &col_b.kind) {
        (SlotKind::I64(va), SlotKind::I64(vb)) => va[a].cmp(&vb[b]),
        (SlotKind::U64(va), SlotKind::U64(vb)) => va[a].cmp(&vb[b]),
        (SlotKind::I32(va), SlotKind::I32(vb)) => va[a].cmp(&vb[b]),
        (SlotKind::I128(va), SlotKind::I128(vb)) => va[a].cmp(&vb[b]),
        (SlotKind::F64(va), SlotKind::F64(vb)) => {
            f64_sort_key(va[a], mode).cmp(&f64_sort_key(vb[b], mode))
        }
        (SlotKind::Bool(va), SlotKind::Bool(vb)) => (va[a] != 0).cmp(&(vb[b] != 0)),
        (SlotKind::Bytes { .. }, SlotKind::Bytes { .. }) => {
            col_a.bytes_at(a).cmp(col_b.bytes_at(b))
        }
        (SlotKind::Other { vals: va, .. }, SlotKind::Other { vals: vb, .. }) => {
            return cmp_scalars(&va[a], &vb[b], key, mode);
        }
        _ => unreachable!("mismatched CompactRowStore column types"),
    };
    if key.descending { ord.reverse() } else { ord }
}

#[inline]
fn cmp_batch_col_vs_slot(
    bcol: &ColumnVector<'_>,
    phys: usize,
    scol: &SlotCol,
    slot: usize,
    key: &SortKey,
    mode: CmpMode,
) -> Ordering {
    if let SlotKind::Other { vals, .. } = &scol.kind {
        return cmp_col_row_vs_scalar(bcol, phys, &vals[slot], key, mode);
    }
    if let Some(ord) = cmp_nulls(
        col_row_is_null(bcol, phys),
        scol.is_null_or_absent(slot),
        key,
        mode,
    ) {
        return ord;
    }
    let ord = match &scol.kind {
        SlotKind::I64(s) => read_col_i64(bcol, phys).cmp(&s[slot]),
        SlotKind::U64(s) => read_col_u64(bcol, phys).cmp(&s[slot]),
        SlotKind::I32(s) => read_col_i32(bcol, phys).cmp(&s[slot]),
        SlotKind::I128(s) => read_col_i128(bcol, phys).cmp(&s[slot]),
        SlotKind::F64(s) => {
            f64_sort_key(read_col_f64(bcol, phys), mode).cmp(&f64_sort_key(s[slot], mode))
        }
        SlotKind::Bool(s) => (read_col_bool(bcol, phys) != 0).cmp(&(s[slot] != 0)),
        SlotKind::Bytes { .. } => {
            let rhs = scol.bytes_at(slot);
            cmp_col_bytes_vs_slice(bcol, phys, rhs)
        }
        SlotKind::Other { .. } => unreachable!(),
    };
    if key.descending { ord.reverse() } else { ord }
}

#[inline]
fn cmp_col_bytes_vs_slice(col: &ColumnVector<'_>, phys: usize, rhs: &[u8]) -> Ordering {
    match &col.data {
        ColumnData::StringView { views, buffers } => views[phys].as_bytes(buffers).cmp(rhs),
        ColumnData::Dictionary { keys, values } => {
            cmp_col_bytes_vs_slice(values, keys.get(phys), rhs)
        }
        ColumnData::Constant { value, .. } => match value {
            ScalarValue::Utf8(s) => s.as_bytes().cmp(rhs),
            ScalarValue::Binary(b) => b.as_slice().cmp(rhs),
            _ => b"".as_slice().cmp(rhs),
        },
        _ => match col.slice_row_typed_scalar(phys) {
            ScalarValue::Utf8(s) => s.as_bytes().cmp(rhs),
            ScalarValue::Binary(b) => b.as_slice().cmp(rhs),
            _ => b"".as_slice().cmp(rhs),
        },
    }
}

struct StagedBytesOverwrite {
    col_idx: usize,
    views: Vec<StringView>,
    arena: Vec<u8>,
    live_bytes: usize,
}

enum AppliedCols {
    Empty,
    Inline([usize; 4], usize),
    Heap(Vec<usize>),
}

impl AppliedCols {
    #[inline]
    fn as_slice(&self) -> &[usize] {
        match self {
            Self::Empty => &[],
            Self::Inline(arr, len) => &arr[..*len],
            Self::Heap(v) => v.as_slice(),
        }
    }
}

/// Compact columnar slot store backing [`TopKCollector`] (zero per-row `Vec<ScalarValue>` / `Arc`
/// churn, reusing overwritten worst-row slots in place).
#[derive(Debug)]
struct CompactRowStore {
    cols: Vec<SlotCol>,
    len: usize,
    has_other: bool,
    has_bytes: bool,
    max_arena_bytes: usize,
}

impl CompactRowStore {
    fn new(schema: &[LogicalType], init_cap: usize) -> Self {
        let cols: Vec<SlotCol> = schema.iter().map(|ty| SlotCol::new(ty, init_cap)).collect();
        let has_other = cols
            .iter()
            .any(|c| matches!(c.kind, SlotKind::Other { .. }));
        let has_bytes = cols
            .iter()
            .any(|c| matches!(c.kind, SlotKind::Bytes { .. }));
        Self {
            cols,
            len: 0,
            has_other,
            has_bytes,
            max_arena_bytes: MAX_ARENA_BYTES,
        }
    }

    #[inline]
    fn estimated_bytes(&self) -> usize {
        self.cols
            .iter()
            .map(SlotCol::estimated_bytes)
            .fold(0usize, usize::saturating_add)
    }

    #[inline]
    fn has_clean_arenas(&self) -> bool {
        !self.has_bytes
            || self.cols.iter().all(|c| match &c.kind {
                SlotKind::Bytes {
                    arena, live_bytes, ..
                } => arena.len() == *live_bytes,
                _ => true,
            })
    }

    #[inline]
    fn check_source_bounds(&self, src: RowSource<'_, '_>) -> Result<(), EngineError> {
        if !self.has_bytes {
            return Ok(());
        }
        for (c, scol) in self.cols.iter().enumerate() {
            if let SlotKind::Bytes { live_bytes, .. } = &scol.kind {
                let blen = src.col_bytes_len(c);
                if blen > INLINE_BYTES_LIMIT
                    && live_bytes
                        .checked_add(blen)
                        .is_none_or(|end| end > self.max_arena_bytes)
                {
                    return Err(EngineError::OutOfMemory);
                }
            }
        }
        Ok(())
    }

    #[cold]
    #[inline(never)]
    fn rollback_push(&mut self, pushed_cols: usize, old_len: usize) {
        for scol in &mut self.cols[..pushed_cols] {
            match &mut scol.kind {
                SlotKind::I64(v) => {
                    v.pop();
                }
                SlotKind::U64(v) => {
                    v.pop();
                }
                SlotKind::I32(v) => {
                    v.pop();
                }
                SlotKind::I128(v) => {
                    v.pop();
                }
                SlotKind::F64(v) => {
                    v.pop();
                }
                SlotKind::Bool(v) => {
                    v.pop();
                }
                SlotKind::Bytes {
                    views,
                    arena,
                    live_bytes,
                } => {
                    if let Some(sv) = views.pop()
                        && !sv.is_inline()
                    {
                        *live_bytes = live_bytes.saturating_sub(sv.len());
                        if let Some(off) = sv.offset()
                            && (off as usize).saturating_add(sv.len()) == arena.len()
                        {
                            arena.truncate(off as usize);
                        }
                    }
                }
                SlotKind::Other { vals, extra_bytes } => {
                    if let Some(sv) = vals.pop() {
                        *extra_bytes = extra_bytes.saturating_sub(sv.heap_bytes());
                    }
                }
            }
            if let Some(st) = scol.states.as_mut() {
                st.truncate(old_len);
            }
        }
    }

    #[inline]
    fn write_col_tracked(
        col: &mut SlotCol,
        track_peak: bool,
        total_bytes: &mut usize,
        peak: Option<&mut usize>,
        heap_bytes: usize,
        write: impl FnOnce(&mut SlotCol, Option<(&mut usize, usize)>) -> Result<(), EngineError>,
    ) -> Result<(), EngineError> {
        if !track_peak {
            return write(col, None);
        }
        let before = col.estimated_bytes();
        let states_len = col.states.as_ref().map_or(0, Vec::len);
        let base = total_bytes
            .saturating_sub(before)
            .saturating_add(states_len)
            .saturating_add(heap_bytes);
        write(col, peak.map(|p| (p, base)))?;
        *total_bytes = total_bytes
            .saturating_sub(before)
            .saturating_add(col.estimated_bytes());
        Ok(())
    }

    #[inline]
    fn push_from_source(&mut self, src: RowSource<'_, '_>) -> Result<u32, EngineError> {
        let old_len = self.len;
        let slot = u32::try_from(old_len).map_err(|_| EngineError::Overflow)?;
        self.check_source_bounds(src)?;
        let max_arena = self.max_arena_bytes;
        for (c, scol) in self.cols.iter_mut().enumerate() {
            if let Err(e) = scol.write_from_source(None, src.col(c), max_arena, None) {
                self.rollback_push(c, old_len);
                return Err(e);
            }
        }
        self.len += 1;
        Ok(slot)
    }

    #[inline(never)]
    fn apply_staged_overwrites(
        &mut self,
        idx: usize,
        staged: Vec<StagedBytesOverwrite>,
        track_peak: bool,
        total_bytes: &mut usize,
    ) -> AppliedCols {
        let mut applied = if staged.len() <= 4 {
            AppliedCols::Inline([0; 4], 0)
        } else {
            AppliedCols::Heap(Vec::with_capacity(staged.len()))
        };
        for entry in staged {
            let c = entry.col_idx;
            let scol = &mut self.cols[c];
            let before = if track_peak {
                scol.estimated_bytes()
            } else {
                0
            };
            scol.apply_staged_bytes(idx, entry);
            if track_peak {
                *total_bytes = total_bytes
                    .saturating_sub(before)
                    .saturating_add(scol.estimated_bytes());
            }
            match &mut applied {
                AppliedCols::Inline(arr, len) => {
                    arr[*len] = c;
                    *len += 1;
                }
                AppliedCols::Heap(v) => v.push(c),
                AppliedCols::Empty => unreachable!(),
            }
        }
        applied
    }

    #[inline]
    fn prepare_bytes_overwrite(
        &mut self,
        idx: usize,
        src: RowSource<'_, '_>,
        mut peak: Option<&mut usize>,
        base_total: usize,
    ) -> Result<Vec<StagedBytesOverwrite>, EngineError> {
        let mut staged = Vec::new();
        if !self.has_bytes {
            return Ok(staged);
        }
        let max_arena = self.max_arena_bytes;
        let mut staged_bytes = 0usize;
        for (c, scol) in self.cols.iter_mut().enumerate() {
            if matches!(scol.kind, SlotKind::Bytes { .. }) {
                src.with_col_bytes(c, |bytes| {
                    scol.prepare_bytes_overwrite(
                        c,
                        idx,
                        bytes,
                        max_arena,
                        &mut staged,
                        peak.as_deref_mut()
                            .map(|p| (p, base_total, &mut staged_bytes)),
                    )
                })?;
            }
        }
        Ok(staged)
    }

    #[inline]
    fn overwrite_from_source(
        &mut self,
        slot: u32,
        src: RowSource<'_, '_>,
        mut peak: Option<&mut usize>,
        heap_bytes: usize,
    ) -> Result<Option<usize>, EngineError> {
        let idx = slot as usize;
        let track_peak = peak.is_some() && self.has_bytes;
        let mut total_bytes = if track_peak {
            self.estimated_bytes()
        } else {
            0
        };
        let staged = self.prepare_bytes_overwrite(
            idx,
            src,
            peak.as_deref_mut(),
            total_bytes.saturating_add(heap_bytes),
        )?;
        let applied = if staged.is_empty() {
            AppliedCols::Empty
        } else {
            self.apply_staged_overwrites(idx, staged, track_peak, &mut total_bytes)
        };
        let max_arena = self.max_arena_bytes;
        let applied = applied.as_slice();
        let mut applied_pos = 0usize;
        for (c, scol) in self.cols.iter_mut().enumerate() {
            if applied.get(applied_pos).copied() == Some(c) {
                applied_pos += 1;
                continue;
            }
            let col_src = src.col(c);
            Self::write_col_tracked(
                scol,
                track_peak,
                &mut total_bytes,
                peak.as_deref_mut(),
                heap_bytes,
                |dst, pk| dst.write_from_source(Some(idx), col_src, max_arena, pk),
            )?;
        }
        Ok(track_peak.then(|| total_bytes.saturating_add(heap_bytes)))
    }

    #[inline]
    fn cmp_slots(&self, a: u32, b: u32, keys: &[SortKey], mode: CmpMode) -> Ordering {
        for k in keys {
            let ord = cmp_slot_col_across(
                &self.cols[k.col],
                a as usize,
                &self.cols[k.col],
                b as usize,
                k,
                mode,
            );
            if ord != Ordering::Equal {
                return ord;
            }
        }
        Ordering::Equal
    }

    #[inline]
    fn cmp_slot_vs_other(
        &self,
        a: u32,
        other: &Self,
        b: u32,
        keys: &[SortKey],
        mode: CmpMode,
    ) -> Ordering {
        for k in keys {
            let ord = cmp_slot_col_across(
                &self.cols[k.col],
                a as usize,
                &other.cols[k.col],
                b as usize,
                k,
                mode,
            );
            if ord != Ordering::Equal {
                return ord;
            }
        }
        Ordering::Equal
    }

    #[inline]
    fn cmp_batch_row_vs_slot(
        &self,
        batch: &VectorBatch<'_>,
        phys: usize,
        slot: u32,
        keys: &[SortKey],
        mode: CmpMode,
    ) -> Ordering {
        for k in keys {
            let ord = cmp_batch_col_vs_slot(
                &batch.columns[k.col],
                phys,
                &self.cols[k.col],
                slot as usize,
                k,
                mode,
            );
            if ord != Ordering::Equal {
                return ord;
            }
        }
        Ordering::Equal
    }

    #[inline]
    fn extract_single_cutoff(
        &self,
        col_idx: usize,
        slot: u32,
        ty: &LogicalType,
        data: &ColumnData<'_>,
        mode: CmpMode,
    ) -> Option<SingleKeyCutoff> {
        let scol = &self.cols[col_idx];
        let s = slot as usize;
        if scol.is_null_or_absent(s) {
            return None;
        }
        match (ty, data, &scol.kind) {
            (LogicalType::Int64, ColumnData::FlatI64(_), SlotKind::I64(v)) => {
                Some(SingleKeyCutoff::I64(v[s]))
            }
            (LogicalType::UInt64, ColumnData::FlatU64(_), SlotKind::U64(v)) => {
                Some(SingleKeyCutoff::U64(v[s]))
            }
            (
                LogicalType::Int32 | LogicalType::Date32,
                ColumnData::FlatI32(_),
                SlotKind::I32(v),
            ) => Some(SingleKeyCutoff::I32(v[s])),
            (LogicalType::Float64, ColumnData::FlatF64(_), SlotKind::F64(v)) => {
                Some(SingleKeyCutoff::F64(f64_sort_key(v[s], mode)))
            }
            (
                LogicalType::Utf8 | LogicalType::Binary,
                ColumnData::StringView { .. },
                SlotKind::Bytes { .. },
            ) => Some(SingleKeyCutoff::BytesPrefix4(prefix4_be(scol.bytes_at(s)))),
            _ => None,
        }
    }

    fn gather_slots_to_batch(
        &self,
        slots: &[u32],
        schema: &[LogicalType],
        batch_seq: u64,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<OwnedBatch, EngineError> {
        let n = slots.len();
        if self.has_other {
            let rows: Vec<Vec<ScalarValue>> = slots
                .iter()
                .map(|&s| {
                    self.cols
                        .iter()
                        .zip(schema)
                        .map(|(c, ty)| c.to_scalar(s as usize, ty))
                        .collect()
                })
                .collect();
            return scalars_rows_to_owned_batch_with_budget(&rows, schema, batch_seq, budget);
        }

        let mut columns = Vec::with_capacity(self.cols.len());
        for (scol, ty) in self.cols.iter().zip(schema) {
            let (mut val_bm, mut abs_bm) = (None, None);
            if let Some(states) = scol.states.as_ref() {
                for (r, &slot) in slots.iter().enumerate() {
                    match states[slot as usize] {
                        STATE_VALID => {}
                        STATE_NULL => {
                            val_bm
                                .get_or_insert_with(|| ValidityBitmap::all_valid(n))
                                .set_null(r);
                        }
                        _ => {
                            val_bm
                                .get_or_insert_with(|| ValidityBitmap::all_valid(n))
                                .set_null(r);
                            abs_bm
                                .get_or_insert_with(|| Box::new(ValidityBitmap::all_null(n)))
                                .set_valid(r);
                        }
                    }
                }
            }
            macro_rules! gather_prim {
                ($src:expr, $var:ident) => {{
                    let mut v = Vec::with_capacity(n);
                    for &s in slots {
                        v.push($src[s as usize]);
                    }
                    ColumnData::$var(v)
                }};
            }
            let data = match &scol.kind {
                SlotKind::I64(src) => gather_prim!(src, FlatI64),
                SlotKind::U64(src) => gather_prim!(src, FlatU64),
                SlotKind::I32(src) => gather_prim!(src, FlatI32),
                SlotKind::I128(src) => gather_prim!(src, FlatI128),
                SlotKind::F64(src) => gather_prim!(src, FlatF64),
                SlotKind::Bool(src) => gather_prim!(src, FlatBool),
                SlotKind::Bytes { .. } => {
                    let mut views = Vec::with_capacity(n);
                    let mut buffers = BufferBackingList::Empty;
                    let mut str_arena = Vec::new();
                    for &s in slots {
                        let s = s as usize;
                        if scol.is_null_or_absent(s) {
                            views.push(StringView::EMPTY);
                        } else {
                            let bytes = scol.bytes_at(s);
                            views.push(append_arena_view(
                                bytes,
                                &mut str_arena,
                                &mut buffers,
                                budget,
                            )?);
                        }
                    }
                    flush_arena_chunk(&mut str_arena, &mut buffers, budget)?;
                    ColumnData::StringView { views, buffers }
                }
                SlotKind::Other { .. } => unreachable!(),
            };
            columns.push(ColumnVector::with_validity_and_absent(
                ty.clone(),
                data,
                val_bm,
                abs_bm,
            ));
        }
        Ok(VectorBatch::dense(columns, n, batch_seq))
    }
}

#[derive(Clone, Copy)]
enum SingleKeyCutoff {
    I64(i64),
    U64(u64),
    I32(i32),
    F64(u64),
    BytesPrefix4(u32),
}

/// Per-worker bounded binary-heap TopK collector (`ORDER BY ... LIMIT k`).
///
/// Backed by a compact columnar row store and a lightweight `u32` max-heap of slot indices:
/// rejects worse rows directly against the heap root without allocating and reuses evicted slots
/// in place, keeping memory strictly `O(limit)` per worker with zero per-insert `Vec`/`Arc` churn.
#[derive(Debug)]
pub struct TopKCollector {
    schema: Vec<LogicalType>,
    keys: Vec<SortKey>,
    limit: usize,
    cmp_mode: CmpMode,
    store: CompactRowStore,
    /// Max-heap of slot indices into `self.store` (`heap[0]` is always the worst retained row).
    heap: Vec<u32>,
    reservation: Option<MemoryReservation>,
    accepts_since_sync: u32,
    last_sync_bytes: usize,
}

impl TopKCollector {
    /// Creates a new bounded TopK collector retaining at most `limit` best rows.
    pub fn new(
        schema: Vec<LogicalType>,
        keys: Vec<SortKey>,
        limit: usize,
        cmp_mode: CmpMode,
    ) -> Result<Self, EngineError> {
        Self::new_with_opt_reservation(schema, keys, limit, cmp_mode, None)
    }

    /// Creates a new bounded TopK collector with an embedded RAII [`MemoryReservation`].
    pub fn with_reservation(
        schema: Vec<LogicalType>,
        keys: Vec<SortKey>,
        limit: usize,
        cmp_mode: CmpMode,
        reservation: MemoryReservation,
    ) -> Result<Self, EngineError> {
        Self::new_with_opt_reservation(schema, keys, limit, cmp_mode, Some(reservation))
    }

    fn new_with_opt_reservation(
        schema: Vec<LogicalType>,
        keys: Vec<SortKey>,
        limit: usize,
        cmp_mode: CmpMode,
        reservation: Option<MemoryReservation>,
    ) -> Result<Self, EngineError> {
        check_sort_keys(&keys, schema.len())?;
        let flat_schema: Vec<LogicalType> = schema.iter().map(unwrap_dict_type).collect();
        let init_cap = limit.min(256);
        let store = CompactRowStore::new(&flat_schema, init_cap);
        Ok(Self {
            schema: flat_schema,
            keys,
            limit,
            cmp_mode,
            store,
            heap: Vec::with_capacity(init_cap),
            reservation,
            accepts_since_sync: 0,
            last_sync_bytes: 0,
        })
    }

    #[inline]
    pub(crate) fn estimated_bytes(&self) -> usize {
        self.store
            .estimated_bytes()
            .saturating_add(self.heap.len().saturating_mul(4))
    }

    #[inline]
    pub(crate) fn heap_len(&self) -> usize {
        self.heap.len()
    }

    #[inline]
    pub(crate) fn shrink_reservation(&mut self) {
        if let Some(res) = self.reservation.as_mut() {
            res.shrink_to_fit();
        }
    }

    #[inline]
    fn has_bounded_reservation(&self) -> bool {
        self.reservation
            .as_ref()
            .is_some_and(|r| !r.pool().is_unbounded())
    }

    #[inline]
    fn sync_reservation_with_bytes(&mut self, used: usize) -> Result<(), EngineError> {
        if let Some(res) = self.reservation.as_mut() {
            res.set_usage(used)?;
        }
        self.accepts_since_sync = 0;
        self.last_sync_bytes = used;
        Ok(())
    }

    #[inline]
    fn sync_reservation(&mut self) -> Result<(), EngineError> {
        if self.reservation.is_none() {
            return Ok(());
        }
        let used = self.estimated_bytes();
        self.sync_reservation_with_bytes(used)
    }

    #[inline]
    fn sift_up(&mut self, mut pos: usize) {
        while pos > 0 {
            let parent = (pos - 1) >> 1;
            if self
                .store
                .cmp_slots(self.heap[pos], self.heap[parent], &self.keys, self.cmp_mode)
                == Ordering::Greater
            {
                self.heap.swap(pos, parent);
                pos = parent;
            } else {
                break;
            }
        }
    }

    #[inline]
    fn sift_down(&mut self, mut pos: usize) {
        let n = self.heap.len();
        loop {
            let left = (pos << 1) + 1;
            if left >= n {
                break;
            }
            let right = left + 1;
            let best = if right < n
                && self.store.cmp_slots(
                    self.heap[right],
                    self.heap[left],
                    &self.keys,
                    self.cmp_mode,
                ) == Ordering::Greater
            {
                right
            } else {
                left
            };
            if self
                .store
                .cmp_slots(self.heap[best], self.heap[pos], &self.keys, self.cmp_mode)
                == Ordering::Greater
            {
                self.heap.swap(pos, best);
                pos = best;
            } else {
                break;
            }
        }
    }

    #[inline]
    fn record_accept_reservation(
        &mut self,
        pre_compact_peak: usize,
        known_bytes: Option<usize>,
    ) -> Result<(), EngineError> {
        let Some(limit) = self
            .reservation
            .as_ref()
            .filter(|r| !r.pool().is_unbounded())
            .map(|r| r.pool().limit())
        else {
            return Ok(());
        };
        if let Some(kb) = known_bytes {
            debug_assert_eq!(kb, self.estimated_bytes());
        }
        if pre_compact_peak > 0 {
            let peak_err = self
                .reservation
                .as_mut()
                .and_then(|res| res.set_usage(pre_compact_peak).err());
            let used = known_bytes.unwrap_or_else(|| self.estimated_bytes());
            let sync_res = self.sync_reservation_with_bytes(used);
            if let Some(e) = peak_err {
                return Err(e);
            }
            sync_res?;
        } else {
            self.accepts_since_sync = self.accepts_since_sync.wrapping_add(1);
            let bytes_now = known_bytes.unwrap_or_else(|| self.estimated_bytes());
            let byte_thresh = (limit / 4).clamp(1024, 64 * 1024);
            if self.accepts_since_sync >= 64
                || bytes_now.saturating_sub(self.last_sync_bytes) >= byte_thresh
            {
                self.sync_reservation_with_bytes(bytes_now)?;
            }
        }
        Ok(())
    }

    #[inline]
    fn accept_source(&mut self, src: RowSource<'_, '_>) -> Result<(), EngineError> {
        let mut pre_compact_peak = 0usize;
        let store_res = if self.heap.len() < self.limit {
            match self.store.push_from_source(src) {
                Ok(slot) => {
                    let pos = self.heap.len();
                    self.heap.push(slot);
                    self.sift_up(pos);
                    Ok(None)
                }
                Err(e) => Err(e),
            }
        } else {
            let worst_slot = self.heap[0];
            let heap_bytes = self.heap.len().saturating_mul(4);
            let track_peak = self.has_bounded_reservation();
            match self.store.overwrite_from_source(
                worst_slot,
                src,
                track_peak.then_some(&mut pre_compact_peak),
                heap_bytes,
            ) {
                Ok(known_bytes) => {
                    self.sift_down(0);
                    Ok(known_bytes)
                }
                Err(e) => Err(e),
            }
        };
        let known_bytes = match store_res {
            Ok(kb) => kb,
            Err(e) => {
                let _ = self.sync_reservation();
                return Err(e);
            }
        };
        self.record_accept_reservation(pre_compact_peak, known_bytes)
    }

    #[inline]
    fn accept_batch_row(
        &mut self,
        batch: &VectorBatch<'_>,
        phys: usize,
    ) -> Result<(), EngineError> {
        self.accept_source(RowSource::Batch(batch, phys))
    }

    #[inline]
    fn accept_store_slot(
        &mut self,
        other: &CompactRowStore,
        other_slot: u32,
    ) -> Result<(), EngineError> {
        if self.heap.len() >= self.limit
            && other.cmp_slot_vs_other(
                other_slot,
                &self.store,
                self.heap[0],
                &self.keys,
                self.cmp_mode,
            ) != Ordering::Less
        {
            return Ok(());
        }
        self.accept_source(RowSource::Store(other, other_slot as usize))
    }

    /// Consumes a single row `phys` from `batch` into this bounded TopK heap.
    #[inline]
    fn push_single_row(&mut self, batch: &VectorBatch<'_>, phys: usize) -> Result<(), EngineError> {
        if self.limit == 0 {
            return Ok(());
        }
        if self.heap.len() >= self.limit
            && self.store.cmp_batch_row_vs_slot(
                batch,
                phys,
                self.heap[0],
                &self.keys,
                self.cmp_mode,
            ) != Ordering::Less
        {
            return Ok(());
        }
        self.accept_batch_row(batch, phys)
    }

    /// Consumes a batch into this worker's bounded TopK heap, enforcing any embedded
    /// [`MemoryReservation`].
    pub fn push_batch(&mut self, batch: &VectorBatch<'_>) -> Result<(), EngineError> {
        if batch.columns.len() != self.schema.len() {
            return Err(EngineError::InvalidPlan(
                "TopK batch column count does not match schema",
            ));
        }
        for (col, expected) in batch.columns.iter().zip(&self.schema) {
            let actual = col.logical_type.unwrap_dict();
            if actual != expected && !matches!(actual, LogicalType::Null) {
                return Err(EngineError::InvalidPlan(
                    "TopK batch column type does not match schema",
                ));
            }
        }
        if self.limit == 0 || batch.is_empty() {
            return Ok(());
        }

        let n = batch.len();
        let sel = batch.sel.as_deref();

        // Register-cached single-key non-null reject fast path.
        if self.keys.len() == 1 {
            let k0 = self.keys[0];
            let col = &batch.columns[k0.col];
            if col.is_fast_all_valid() {
                let desc = k0.descending;
                let cmp_mode = self.cmp_mode;
                let mut cutoff = (self.heap.len() >= self.limit)
                    .then(|| {
                        self.store.extract_single_cutoff(
                            k0.col,
                            self.heap[0],
                            &col.logical_type,
                            &col.data,
                            cmp_mode,
                        )
                    })
                    .flatten();

                macro_rules! fast_scalar_loop {
                    ($vals:expr, $variant:ident, $map:expr) => {{
                        for i in 0..n {
                            let phys = sel.map_or(i, |s| s[i] as usize);
                            if let Some(SingleKeyCutoff::$variant(c)) = cutoff {
                                let v = ($map)($vals[phys]);
                                if if desc { v <= c } else { v >= c } {
                                    continue;
                                }
                            } else if self.heap.len() >= self.limit
                                && cmp_batch_col_vs_slot(
                                    col,
                                    phys,
                                    &self.store.cols[k0.col],
                                    self.heap[0] as usize,
                                    &k0,
                                    cmp_mode,
                                ) != Ordering::Less
                            {
                                continue;
                            }
                            self.accept_batch_row(batch, phys)?;
                            if self.heap.len() >= self.limit {
                                cutoff = self.store.extract_single_cutoff(
                                    k0.col,
                                    self.heap[0],
                                    &col.logical_type,
                                    &col.data,
                                    cmp_mode,
                                );
                            }
                        }
                        self.sync_reservation()?;
                        return Ok(());
                    }};
                }

                match (&col.logical_type, &col.data) {
                    (LogicalType::Int64, ColumnData::FlatI64(vals)) => {
                        fast_scalar_loop!(vals, I64, |x| x);
                    }
                    (LogicalType::UInt64, ColumnData::FlatU64(vals)) => {
                        fast_scalar_loop!(vals, U64, |x| x);
                    }
                    (LogicalType::Int32 | LogicalType::Date32, ColumnData::FlatI32(vals)) => {
                        fast_scalar_loop!(vals, I32, |x| x);
                    }
                    (LogicalType::Float64, ColumnData::FlatF64(vals)) => match cmp_mode {
                        CmpMode::Sql3vl => fast_scalar_loop!(vals, F64, f64_to_minmax_u64),
                        CmpMode::JqTotalOrder => fast_scalar_loop!(vals, F64, f64_to_sortable_u64),
                    },
                    (
                        LogicalType::Utf8 | LogicalType::Binary,
                        ColumnData::StringView { views, buffers },
                    ) => {
                        for i in 0..n {
                            let phys = sel.map_or(i, |s| s[i] as usize);
                            if let Some(SingleKeyCutoff::BytesPrefix4(c_p4)) = cutoff {
                                let sv = views[phys];
                                let r_p4 = u32::from_be_bytes(sv.prefix());
                                if if desc { r_p4 < c_p4 } else { r_p4 > c_p4 } {
                                    continue;
                                }
                                if r_p4 == c_p4 {
                                    let w_bytes =
                                        self.store.cols[k0.col].bytes_at(self.heap[0] as usize);
                                    let r_bytes = sv.as_bytes(buffers);
                                    if if desc {
                                        r_bytes <= w_bytes
                                    } else {
                                        r_bytes >= w_bytes
                                    } {
                                        continue;
                                    }
                                }
                            } else if self.heap.len() >= self.limit
                                && cmp_batch_col_vs_slot(
                                    col,
                                    phys,
                                    &self.store.cols[k0.col],
                                    self.heap[0] as usize,
                                    &k0,
                                    cmp_mode,
                                ) != Ordering::Less
                            {
                                continue;
                            }
                            self.accept_batch_row(batch, phys)?;
                            if self.heap.len() >= self.limit {
                                cutoff = self.store.extract_single_cutoff(
                                    k0.col,
                                    self.heap[0],
                                    &col.logical_type,
                                    &col.data,
                                    cmp_mode,
                                );
                            }
                        }
                        self.sync_reservation()?;
                        return Ok(());
                    }
                    _ => {}
                }
            }
        }

        for i in 0..n {
            let phys = sel.map_or(i, |s| s[i] as usize);
            self.push_single_row(batch, phys)?;
        }

        self.sync_reservation()?;
        Ok(())
    }

    /// Merges another worker's [`TopKCollector`] into `self`, preserving the top `limit` rows
    /// and enforcing any embedded [`MemoryReservation`].
    pub fn merge(&mut self, mut other: Self) -> Result<(), EngineError> {
        if self.schema != other.schema {
            return Err(EngineError::InvalidPlan("TopK merge schema mismatch"));
        }
        if self.keys != other.keys || self.cmp_mode != other.cmp_mode {
            return Err(EngineError::InvalidPlan(
                "TopK merge sort specification mismatch",
            ));
        }
        if self.limit == 0 || other.heap.is_empty() {
            return Ok(());
        }
        if self.heap.is_empty()
            && other.heap.len() <= self.limit
            && self.store.max_arena_bytes == other.store.max_arena_bytes
            && (other.heap.len() == self.limit || other.store.has_clean_arenas())
        {
            let used = other.estimated_bytes();
            if let Some(other_res) = other.reservation.as_mut() {
                other_res.shrink_to_fit();
            }
            if let Some(self_res) = self.reservation.as_mut() {
                if let Some(other_res) = other.reservation.as_ref()
                    && other_res.can_transfer_to(self_res)
                {
                    self_res.shrink_to_fit();
                    let cur_self = self_res.used();
                    let cur_other = other_res.used();
                    let combined = cur_self.saturating_add(cur_other);
                    if used > combined {
                        self_res.track_add(used - combined)?;
                    }
                    other_res.transfer_to(cur_other, self_res);
                } else {
                    self_res.set_usage(used)?;
                }
            }
            self.store = other.store;
            self.heap = other.heap;
            if self.reservation.is_some() {
                self.sync_reservation_with_bytes(used)?;
            }
            return Ok(());
        }
        if let Some(other_res) = other.reservation.as_mut() {
            other_res.shrink_to_fit();
        }
        for &slot in &other.heap {
            self.accept_store_slot(&other.store, slot)?;
        }
        self.sync_reservation()?;
        Ok(())
    }

    fn into_sorted_slots(
        mut self,
    ) -> (
        CompactRowStore,
        Vec<LogicalType>,
        Vec<u32>,
        Option<MemoryReservation>,
    ) {
        let keys = &self.keys;
        let cmp_mode = self.cmp_mode;
        let store = &self.store;
        self.heap
            .sort_unstable_by(|&a, &b| store.cmp_slots(a, b, keys, cmp_mode));
        (self.store, self.schema, self.heap, self.reservation)
    }

    /// Emits the final sorted `<= limit` rows as [`OwnedBatch`]es, tracking newly allocated
    /// string backing buffers against `budget` when provided.
    pub(crate) fn finish_with_budget(
        self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        if self.heap.is_empty() {
            return Ok(Vec::new());
        }
        let (store, schema, sorted_slots, mut res) = self.into_sorted_slots();
        if let Some(r) = res.as_mut() {
            r.shrink_to_fit();
        }
        let mut out_batches = Vec::with_capacity(sorted_slots.len().div_ceil(BATCH_SIZE));
        for (seq, chunk) in sorted_slots.chunks(BATCH_SIZE).enumerate() {
            out_batches.push(store.gather_slots_to_batch(chunk, &schema, seq as u64, budget)?);
        }
        drop(store);
        drop(res);
        Ok(out_batches)
    }

    /// Emits the final sorted `<= limit` rows as [`OwnedBatch`]es.
    pub fn finish(self) -> Result<Vec<OwnedBatch>, EngineError> {
        self.finish_with_budget(None)
    }
}

/// Computes the sorted top `limit` rows across `batches` using a bounded `O(limit)` heap.
pub fn topk_batches(
    batches: &[VectorBatch<'_>],
    keys: &[SortKey],
    limit: usize,
    cmp_mode: CmpMode,
) -> Result<Vec<OwnedBatch>, EngineError> {
    let Some(first) = batches.iter().find(|b| !b.columns.is_empty()) else {
        return Ok(Vec::new());
    };
    let schema: Vec<LogicalType> = (0..first.columns.len())
        .map(|c| {
            batches
                .iter()
                .filter(|b| b.columns.len() > c)
                .map(|b| b.columns[c].logical_type.unwrap_dict())
                .find(|ty| !matches!(ty, LogicalType::Null))
                .cloned()
                .unwrap_or(LogicalType::Null)
        })
        .collect();
    let mut collector = TopKCollector::new(schema, keys.to_vec(), limit, cmp_mode)?;
    for b in batches {
        collector.push_batch(b)?;
    }
    collector.finish()
}

#[cfg(test)]
mod tests {
    use alloc::vec;

    use super::super::super::budget::BudgetPool;
    use super::*;
    use crate::engine::test_util::make_outline_utf8_col;
    use crate::model::columnar::{
        BufferBacking, BufferBackingList, ColumnVector, StringView, ValidityBitmap,
    };

    fn col_i64(vals: Vec<i64>) -> ColumnVector<'static> {
        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vals))
    }

    fn i64_batch(vals: Vec<i64>, seq: u64) -> OwnedBatch {
        let len = vals.len();
        VectorBatch::dense(vec![col_i64(vals)], len, seq)
    }

    fn null_batch(len: usize, seq: u64) -> OwnedBatch {
        VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Null,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len,
                },
            )],
            len,
            seq,
        )
    }

    fn wide_i64_batch(ncols: usize, start: i64, count: usize, mult: i64) -> OwnedBatch {
        let cols = (0..ncols)
            .map(|c| {
                col_i64(
                    (0..count)
                        .map(|r| {
                            let key = start + (count - 1 - r) as i64;
                            if c == 0 { key } else { key * mult + c as i64 }
                        })
                        .collect(),
                )
            })
            .collect();
        VectorBatch::dense(cols, count, 0)
    }

    fn new_budgeted(
        schema: Vec<LogicalType>,
        keys: Vec<SortKey>,
        limit: usize,
        pool: &BudgetPool,
    ) -> TopKCollector {
        TopKCollector::with_reservation(
            schema,
            keys,
            limit,
            CmpMode::Sql3vl,
            pool.register_reservation(0),
        )
        .unwrap()
    }

    fn col_utf8_str(b: &[u8]) -> ScalarValue {
        ScalarValue::Utf8(alloc::string::String::from_utf8(b.to_vec()).unwrap())
    }

    fn assert_4col_rows(out: &[OwnedBatch], expected: &[(i64, &[u8], &[u8])]) {
        assert_eq!(out[0].len(), expected.len());
        for (row, &(want_k, want_s1, want_s2)) in expected.iter().enumerate() {
            assert_eq!(
                out[0].columns[0].slice_row_typed_scalar(row),
                ScalarValue::Int64(want_k)
            );
            assert_eq!(
                out[0].columns[1].slice_row_typed_scalar(row),
                col_utf8_str(want_s1)
            );
            assert_eq!(
                out[0].columns[2].slice_row_typed_scalar(row),
                col_utf8_str(want_s2)
            );
            assert_eq!(
                out[0].columns[3].slice_row_typed_scalar(row),
                ScalarValue::Int64(want_k)
            );
        }
    }

    fn assert_heap_root_gt_child1(c: &TopKCollector) {
        assert_eq!(
            c.store.cmp_slots(c.heap[0], c.heap[1], &c.keys, c.cmp_mode),
            Ordering::Greater
        );
    }

    #[test]
    fn topk_single_key_cutoff_matches_full_sort_across_types() {
        let n = if cfg!(miri) { 40 } else { 200 };
        let i64s: Vec<i64> = (0..n).map(|i| ((i * 73 + 19) % 137) as i64 - 50).collect();
        let f64s: Vec<f64> = (0..n)
            .map(|i| match i {
                17 => f64::NAN,
                33 => -0.0,
                _ => ((i * 41 + 7) % 97) as f64 * 0.5 - 20.0,
            })
            .collect();
        let strs =
            (0..n).map(|i| alloc::format!("k{:02}_suffix_{:04}", (i * 13) % 11, (i * 37) % 199));
        let batch = VectorBatch::dense(
            vec![
                col_i64(i64s),
                ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(f64s)),
                make_outline_utf8_col(strs),
            ],
            n,
            0,
        );
        // Also prepend a batch containing NULLs to verify NULL worst-cutoff fallback.
        let mut bm = ValidityBitmap::all_valid(2);
        bm.set_null(0);
        let nb = VectorBatch::dense(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![0, 5]),
                    Some(bm.clone()),
                ),
                ColumnVector::with_validity(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vec![0.0, 1.0]),
                    Some(bm.clone()),
                ),
                ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views: vec![StringView::EMPTY, StringView::new_inline(b"k05_a")],
                        buffers: BufferBackingList::Empty,
                    },
                    Some(bm),
                ),
            ],
            2,
            0,
        );

        for col in [0usize, 1, 2] {
            for desc in [false, true] {
                for nulls_first in [false, true] {
                    let key = SortKey {
                        col,
                        descending: desc,
                        nulls_first,
                    };
                    let got =
                        topk_batches(&[nb.clone(), batch.clone()], &[key], 7, CmpMode::Sql3vl)
                            .unwrap();
                    let mut all_vals: Vec<ScalarValue> = [&nb, &batch]
                        .iter()
                        .flat_map(|b| {
                            (0..b.len()).map(|r| b.columns[col].slice_row_typed_scalar(r))
                        })
                        .collect();
                    all_vals.sort_by(|a, b| cmp_scalars(a, b, &key, CmpMode::Sql3vl));
                    all_vals.truncate(7);
                    let got_vals: Vec<ScalarValue> = got
                        .iter()
                        .flat_map(|b| {
                            (0..b.len()).map(|r| b.columns[col].slice_row_typed_scalar(r))
                        })
                        .collect();
                    assert_eq!(got_vals.len(), all_vals.len());
                    for (g, w) in got_vals.iter().zip(all_vals.iter()) {
                        assert_eq!(
                            cmp_scalars(g, w, &key, CmpMode::Sql3vl),
                            Ordering::Equal,
                            "TopK mismatch col={col} desc={desc} nf={nulls_first}: got={got_vals:?} want={all_vals:?}"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn topk_compaction_budget_error_leaves_no_torn_row() {
        let make_batch = |keys: &[i64], tags: &[u8]| -> OwnedBatch {
            VectorBatch::dense(
                vec![
                    col_i64(keys.to_vec()),
                    make_outline_utf8_col(tags.iter().map(|&t| vec![t; 2048])),
                    col_i64(keys.to_vec()),
                ],
                keys.len(),
                0,
            )
        };
        let schema = vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Int64];
        let key = SortKey::asc(0);

        // Case 1: limit=1, 2 KiB strings, 10 KiB cap -> row 4 fails compaction peak atomically.
        let batch1 = make_batch(&[100, 90, 80, 70, 60], b"abcde");
        let pool1 = BudgetPool::new(10 * 1024, None);
        let mut c1 = new_budgeted(schema.clone(), vec![key], 1, &pool1);
        assert_eq!(c1.push_batch(&batch1), Err(EngineError::OutOfMemory));
        assert_eq!(
            c1.reservation.as_ref().unwrap().used(),
            c1.estimated_bytes()
        );
        let out1 = c1.finish().unwrap();
        assert_eq!((out1.len(), out1[0].len()), (1, 1));
        assert_eq!(
            out1[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(60)
        );
        assert_eq!(
            out1[0].columns[2].slice_row_typed_scalar(0),
            ScalarValue::Int64(60)
        );
        assert_eq!(
            out1[0].columns[1].slice_row_typed_scalar(0),
            col_utf8_str(&[b'e'; 2048])
        );

        // Case 2: limit=2, 2 KiB strings, 14 KiB cap -> row 6 sifts down & fails compaction peak.
        let batch2 = make_batch(&[100, 90, 80, 70, 60, 50, 40], b"abcdefg");
        let pool2 = BudgetPool::new(14 * 1024, None);
        let mut c2 = new_budgeted(schema, vec![key], 2, &pool2);
        assert_eq!(c2.push_batch(&batch2), Err(EngineError::OutOfMemory));
        assert_eq!(
            c2.reservation.as_ref().unwrap().used(),
            c2.estimated_bytes()
        );
        assert_heap_root_gt_child1(&c2);
        let out2 = c2.finish().unwrap();
        assert_eq!((out2.len(), out2[0].len()), (1, 2));
        for (row, (want_k, want_ch)) in [(40i64, b'g'), (50i64, b'f')].into_iter().enumerate() {
            assert_eq!(
                out2[0].columns[0].slice_row_typed_scalar(row),
                ScalarValue::Int64(want_k)
            );
            assert_eq!(
                out2[0].columns[2].slice_row_typed_scalar(row),
                ScalarValue::Int64(want_k)
            );
            assert_eq!(
                out2[0].columns[1].slice_row_typed_scalar(row),
                col_utf8_str(&[want_ch; 2048])
            );
        }
    }

    #[test]
    fn topk_rejects_schema_mismatch_on_push_and_merge() {
        let key = SortKey::asc(0);
        let mut c =
            TopKCollector::new(vec![LogicalType::Int64], vec![key], 4, CmpMode::Sql3vl).unwrap();
        let bad_batch = VectorBatch::dense(vec![col_i64(vec![1, 2]), col_i64(vec![3, 4])], 2, 0);
        assert!(matches!(
            c.push_batch(&bad_batch),
            Err(EngineError::InvalidPlan(_))
        ));

        for other_schema in [
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![LogicalType::Float64],
        ] {
            let other = TopKCollector::new(other_schema, vec![key], 4, CmpMode::Sql3vl).unwrap();
            assert!(matches!(c.merge(other), Err(EngineError::InvalidPlan(_))));
        }

        let bad_float_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![1.0, 2.0]),
            )],
            2,
            0,
        );
        assert!(matches!(
            c.push_batch(&bad_float_batch),
            Err(EngineError::InvalidPlan(_))
        ));

        let bad_utf8_batch =
            VectorBatch::dense(vec![make_outline_utf8_col([b"a".as_slice()])], 1, 0);
        assert!(matches!(
            c.push_batch(&bad_utf8_batch),
            Err(EngineError::InvalidPlan(_))
        ));

        let mut c_dec = TopKCollector::new(
            vec![LogicalType::Decimal {
                precision: 18,
                scale: 2,
            }],
            vec![key],
            4,
            CmpMode::Sql3vl,
        )
        .unwrap();
        let bad_dec_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Decimal {
                    precision: 18,
                    scale: 4,
                },
                ColumnData::FlatI64(vec![100, 200]),
            )],
            2,
            0,
        );
        assert!(matches!(
            c_dec.push_batch(&bad_dec_batch),
            Err(EngineError::InvalidPlan(_))
        ));

        // Variant slots accept Variant and Null columns, but reject non-Variant typed columns.
        let mut c_var =
            TopKCollector::new(vec![LogicalType::Variant], vec![key], 4, CmpMode::Sql3vl).unwrap();
        assert!(matches!(
            c_var.push_batch(&i64_batch(vec![1, 2], 0)),
            Err(EngineError::InvalidPlan(_))
        ));
        let nb = null_batch(2, 0);
        c_var.push_batch(&nb).unwrap();
        let mut vc = crate::model::columnar::VariantColumn::new();
        vc.values
            .push(crate::model::columnar::VariantColumn::null_view());
        let var_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Variant,
                ColumnData::Variant(alloc::boxed::Box::new(vc)),
            )],
            1,
            0,
        );
        c_var.push_batch(&var_batch).unwrap();
        c.push_batch(&nb).unwrap();

        // Dictionary column is accepted into its unwrapped flat schema.
        let mut c_utf8 =
            TopKCollector::new(vec![LogicalType::Utf8], vec![key], 4, CmpMode::Sql3vl).unwrap();
        let dict_vals = Arc::new(make_outline_utf8_col([b"beta".as_slice(), b"alpha"]));
        let dict_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Dict {
                    key_bits: 16,
                    value_type: alloc::boxed::Box::new(LogicalType::Utf8),
                },
                ColumnData::Dictionary {
                    keys: crate::model::columnar::DictKeys::U16(vec![0, 1]),
                    values: dict_vals,
                },
            )],
            2,
            0,
        );
        c_utf8.push_batch(&dict_batch).unwrap();
        let dict_out = c_utf8.finish().unwrap();
        assert_eq!(dict_out[0].len(), 2);
        assert_eq!(
            dict_out[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(alloc::string::String::from("alpha"))
        );

        // Merge rejects keys and cmp_mode mismatches.
        for other in [
            TopKCollector::new(
                vec![LogicalType::Int64],
                vec![SortKey::desc(0)],
                4,
                CmpMode::Sql3vl,
            )
            .unwrap(),
            TopKCollector::new(
                vec![LogicalType::Int64],
                vec![key],
                4,
                CmpMode::JqTotalOrder,
            )
            .unwrap(),
        ] {
            assert!(matches!(c.merge(other), Err(EngineError::InvalidPlan(_))));
        }
    }

    #[test]
    fn topk_batches_infers_non_null_schema_after_leading_null_batch() {
        let out = topk_batches(
            &[null_batch(2, 0), i64_batch(vec![30, 10, 20], 1)],
            &[SortKey::asc(0)],
            4,
            CmpMode::Sql3vl,
        )
        .unwrap();
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].columns[0].logical_type, LogicalType::Int64);
        assert_eq!(out[0].len(), 4);
        let got: Vec<_> = (0..4)
            .map(|r| out[0].columns[0].slice_row_typed_scalar(r))
            .collect();
        assert_eq!(
            got,
            vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
                ScalarValue::Int64(30),
                ScalarValue::Null,
            ]
        );
    }

    #[test]
    fn topk_batches_limit_zero_validates_keys_and_schema() {
        let int_batch = i64_batch(vec![3, 1, 2], 0);
        assert!(
            topk_batches(
                core::slice::from_ref(&int_batch),
                &[SortKey::asc(0)],
                0,
                CmpMode::Sql3vl,
            )
            .unwrap()
            .is_empty()
        );
        assert_eq!(
            topk_batches(
                core::slice::from_ref(&int_batch),
                &[SortKey::asc(1)],
                0,
                CmpMode::Sql3vl,
            )
            .unwrap_err(),
            EngineError::ColumnOutOfBounds {
                index: 1,
                num_columns: 1,
            }
        );

        let two_col_batch =
            VectorBatch::dense(vec![col_i64(vec![4, 5]), col_i64(vec![6, 7])], 2, 1);
        let float_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![1.5, 2.5]),
            )],
            2,
            1,
        );
        for bad in [two_col_batch, float_batch] {
            assert!(matches!(
                topk_batches(
                    &[int_batch.clone(), bad],
                    &[SortKey::asc(0)],
                    0,
                    CmpMode::Sql3vl,
                ),
                Err(EngineError::InvalidPlan(_))
            ));
        }
    }

    #[test]
    fn topk_finish_with_budget_holds_store_reservation_across_gather() {
        let (str_len, n) = (4096usize, 4usize);
        let output_buf_bytes = n * str_len;
        let batch = VectorBatch::dense(
            vec![
                col_i64(vec![40, 10, 30, 20]),
                make_outline_utf8_col((0..n).map(|i| vec![b'a' + i as u8; str_len])),
            ],
            n,
            0,
        );
        let (schema, keys) = (
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![SortKey::asc(0)],
        );

        // Tight budget: fits store alone AND fits output_buf_bytes alone, but NOT store + output.
        let tight_limit = output_buf_bytes + 8 * 1024;
        let tight_pool = Arc::new(BudgetPool::new(tight_limit, None));
        let tight_acct: Arc<dyn BudgetAccount> = Arc::clone(&tight_pool) as _;
        let mut c_tight = new_budgeted(schema.clone(), keys.clone(), n, &tight_pool);
        c_tight.push_batch(&batch).unwrap();
        let store_bytes = c_tight.estimated_bytes();
        assert!(store_bytes < tight_limit && output_buf_bytes < tight_limit);
        assert!(store_bytes + output_buf_bytes > tight_limit);
        assert_eq!(
            c_tight.finish_with_budget(Some(&tight_acct)).unwrap_err(),
            EngineError::OutOfMemory
        );
        assert_eq!(tight_pool.used(), 0);

        // Sufficient budget: succeeds while accounting simultaneous store + output residency.
        let ok_pool = Arc::new(BudgetPool::new(output_buf_bytes * 3, None));
        let ok_acct: Arc<dyn BudgetAccount> = Arc::clone(&ok_pool) as _;
        let mut c_ok = new_budgeted(schema.clone(), keys.clone(), n, &ok_pool);
        c_ok.push_batch(&batch).unwrap();
        let out = c_ok.finish_with_budget(Some(&ok_acct)).unwrap();
        assert!(ok_pool.peak() >= store_bytes + output_buf_bytes);
        assert_eq!(ok_pool.used(), output_buf_bytes);
        assert_eq!((out.len(), out[0].len()), (1, n));
        assert_eq!(
            out[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(10)
        );
        assert_eq!(
            out[0].columns[0].slice_row_typed_scalar(3),
            ScalarValue::Int64(40)
        );
        drop(out);
        assert_eq!(ok_pool.used(), 0);

        // Exact-fit budget (`store_bytes + output_buf_bytes`): succeeds via `shrink_to_fit()`.
        let exact_limit = store_bytes + output_buf_bytes;
        let exact_pool = Arc::new(BudgetPool::new(exact_limit, None));
        let exact_acct: Arc<dyn BudgetAccount> = Arc::clone(&exact_pool) as _;
        let mut c_exact = new_budgeted(schema, keys, n, &exact_pool);
        c_exact.push_batch(&batch).unwrap();
        assert!(
            c_exact.reservation.as_ref().unwrap().reserved() > store_bytes,
            "reservation must hold coarse-chunk slack before finish_with_budget"
        );
        let out_exact = c_exact.finish_with_budget(Some(&exact_acct)).unwrap();
        assert_eq!(exact_pool.peak(), exact_limit);
        assert_eq!(exact_pool.used(), output_buf_bytes);
        assert_eq!((out_exact.len(), out_exact[0].len()), (1, n));
        drop(out_exact);
        assert_eq!(exact_pool.used(), 0);
    }

    #[test]
    fn topk_variant_byte_threshold_scales_with_budget_limit() {
        use crate::model::columnar::{VARIANT_EMPTY_METADATA, VariantColumn, variant_enc};

        let (mut arena, mut vals, mut enc) = (Vec::new(), Vec::with_capacity(2), Vec::new());
        for bytes in [vec![b'x'; 50 * 1024], vec![b'y'; 16]] {
            enc.clear();
            variant_enc::encode_str(&mut enc, &bytes);
            let off = arena.len() as u32;
            arena.extend_from_slice(&enc);
            vals.push(StringView::new_outline(&enc, 0, off));
        }
        let vc = VariantColumn::from_parts(
            VARIANT_EMPTY_METADATA.as_slice(),
            vals,
            BufferBackingList::One(BufferBacking::from_vec(arena)),
        );
        let batch = VectorBatch::dense(
            vec![
                col_i64(vec![20, 10]),
                ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(vc))),
            ],
            2,
            0,
        );
        let pool = BudgetPool::new(32 * 1024, None);
        let mut c = new_budgeted(
            vec![LogicalType::Int64, LogicalType::Variant],
            vec![SortKey::asc(0)],
            1,
            &pool,
        );
        assert_eq!(c.push_batch(&batch), Err(EngineError::OutOfMemory));
        drop(c);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn topk_merge_small_budgeted_sync_and_coexistence_oom() {
        let make_batch = |keys: &[i64], str_len: usize, fill: u8| -> OwnedBatch {
            VectorBatch::dense(
                vec![
                    col_i64(keys.to_vec()),
                    make_outline_utf8_col((0..keys.len()).map(|_| vec![fill; str_len])),
                ],
                keys.len(),
                0,
            )
        };
        let (schema, keys) = (
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![SortKey::asc(0)],
        );

        // 1. Merging two small budgeted collectors (< 64 rows, below byte threshold):
        let pool = BudgetPool::new(1 << 20, None);
        let mut c1 = new_budgeted(schema.clone(), keys.clone(), 8, &pool);
        let mut c2 = new_budgeted(schema.clone(), keys.clone(), 8, &pool);
        c1.push_batch(&make_batch(&[40, 20, 60, 80], 64, b'a'))
            .unwrap();
        c2.push_batch(&make_batch(&[30, 10, 50, 70], 64, b'b'))
            .unwrap();
        c1.merge(c2).unwrap();
        assert_eq!(c1.accepts_since_sync, 0);
        assert_eq!(
            c1.reservation.as_ref().unwrap().used(),
            c1.estimated_bytes()
        );
        let out = c1.finish().unwrap();
        assert_eq!((out.len(), out[0].len()), (1, 8));
        for (r, want) in [10i64, 20, 30, 40, 50, 60, 70, 80].into_iter().enumerate() {
            assert_eq!(
                out[0].columns[0].slice_row_typed_scalar(r),
                ScalarValue::Int64(want)
            );
        }
        assert_eq!(pool.used(), 0);

        // 2. Tight-budget OOM while `self` and `other` coexist during `merge`.
        let limit = 2_500usize;
        let pool = BudgetPool::new(limit, None);
        let mut c1 = new_budgeted(schema.clone(), keys.clone(), 8, &pool);
        let mut c2 = new_budgeted(schema, keys, 8, &pool);
        c1.push_batch(&make_batch(&[40, 20, 60, 80], 200, b'a'))
            .unwrap();
        c2.push_batch(&make_batch(&[30, 10, 50, 70], 200, b'b'))
            .unwrap();
        let (c1_init, c2_init) = (c1.estimated_bytes(), c2.estimated_bytes());
        assert!(c1_init + c2_init <= limit && c1_init + c2_init * 2 > limit);
        assert_eq!(c1.merge(c2), Err(EngineError::OutOfMemory));
        drop(c1);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn topk_wide_fixed_width_schema_fails_early_on_budget_oom() {
        let (ncols, nrows) = (128usize, 32usize);
        let dec_ty = LogicalType::Decimal {
            precision: 38,
            scale: 0,
        };
        let cols: Vec<_> = (0..ncols)
            .map(|c| {
                ColumnVector::new(
                    dec_ty.clone(),
                    ColumnData::FlatI128(
                        (0..nrows)
                            .map(|r| ((nrows - r) as i128) * 1000 + c as i128)
                            .collect(),
                    ),
                )
            })
            .collect();
        let batch = VectorBatch::dense(cols, nrows, 0);
        let pool = BudgetPool::new(8 * 1024, None);
        let mut c = new_budgeted(vec![dec_ty; ncols], vec![SortKey::asc(0)], 64, &pool);
        assert_eq!(c.push_batch(&batch), Err(EngineError::OutOfMemory));
        assert!(
            c.heap.len() <= 5,
            "expected early OOM via estimated_bytes byte_thresh, ingested {} rows",
            c.heap.len()
        );
        assert!(pool.peak() <= 8 * 1024);
        drop(c);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn topk_overwrite_near_arena_bounds_and_atomic_error_preserves_heap() {
        let batch2 = |ks: Vec<i64>, s1: &[&[u8]], seq: u64| {
            let len = ks.len();
            VectorBatch::dense(
                vec![col_i64(ks), make_outline_utf8_col(s1.iter().copied())],
                len,
                seq,
            )
        };
        let batch4 = |ks: Vec<i64>, s1: &[&[u8]], s2: &[&[u8]], seq: u64| {
            let len = ks.len();
            VectorBatch::dense(
                vec![
                    col_i64(ks.clone()),
                    make_outline_utf8_col(s1.iter().copied()),
                    make_outline_utf8_col(s2.iter().copied()),
                    col_i64(ks),
                ],
                len,
                seq,
            )
        };
        let keys = vec![SortKey::asc(0)];

        // 1. Overwriting worst_slot when arena is 100% full at `max_arena_bytes`.
        {
            let schema = vec![LogicalType::Int64, LogicalType::Utf8];
            let (a32, b32, c32, d32) = ([b'a'; 32], [b'b'; 32], [b'c'; 32], [b'd'; 32]);
            let mut c =
                TopKCollector::new(schema.clone(), keys.clone(), 2, CmpMode::Sql3vl).unwrap();
            c.store.max_arena_bytes = 64;
            c.push_batch(&batch2(vec![100, 50], &[&a32, &b32], 0))
                .unwrap();
            c.push_batch(&batch2(vec![25], &[&c32], 1)).unwrap();

            let mut other = TopKCollector::new(schema, keys.clone(), 2, CmpMode::Sql3vl).unwrap();
            other.push_batch(&batch2(vec![10], &[&d32], 2)).unwrap();
            c.merge(other).unwrap();

            let out = c.finish().unwrap();
            assert_eq!((out.len(), out[0].len()), (1, 2));
            for (row, (want_k, want_s)) in [(10i64, &d32), (25, &c32)].into_iter().enumerate() {
                assert_eq!(
                    out[0].columns[0].slice_row_typed_scalar(row),
                    ScalarValue::Int64(want_k)
                );
                assert_eq!(
                    out[0].columns[1].slice_row_typed_scalar(row),
                    col_utf8_str(want_s)
                );
            }
        }

        let schema4 = vec![
            LogicalType::Int64,
            LogicalType::Utf8,
            LogicalType::Utf8,
            LogicalType::Int64,
        ];

        // 2. Multi-column overwrite failing on column 2 leaves zero torn rows.
        {
            let (a32, b32, c32) = ([b'a'; 32], [b'b'; 32], [b'c'; 32]);
            let (x20, y40, z30) = ([b'x'; 20], [b'y'; 40], [b'z'; 30]);
            let mut c =
                TopKCollector::new(schema4.clone(), keys.clone(), 2, CmpMode::Sql3vl).unwrap();
            c.store.max_arena_bytes = 64;
            c.push_batch(&batch4(vec![100, 50], &[&a32, &b32], &[&x20, &y40], 0))
                .unwrap();
            let failing = batch4(vec![25], &[&c32], &[&z30], 1);

            let worst = c.heap[0] as usize;
            assert_eq!(
                c.store
                    .prepare_bytes_overwrite(worst, RowSource::Batch(&failing, 0), None, 0)
                    .err(),
                Some(EngineError::OutOfMemory)
            );
            assert_eq!(c.store.cols[1].bytes_at(worst), &a32);
            assert_eq!(c.store.cols[2].bytes_at(worst), &x20);

            assert_eq!(c.push_batch(&failing), Err(EngineError::OutOfMemory));
            assert_heap_root_gt_child1(&c);

            let mut other =
                TopKCollector::new(schema4.clone(), keys.clone(), 2, CmpMode::Sql3vl).unwrap();
            other.push_batch(&failing).unwrap();
            assert_eq!(c.merge(other), Err(EngineError::OutOfMemory));
            assert_heap_root_gt_child1(&c);

            let out = c.finish().unwrap();
            assert_eq!(out.len(), 1);
            assert_4col_rows(&out, &[(50, &b32, &y40), (100, &a32, &x20)]);
        }

        // 3. Budgeted `peak_info` enforcement for `SlotCol::prepare_bytes_overwrite`.
        {
            let (a512, b512, c512) = ([b'a'; 512], [b'b'; 512], [b'c'; 512]);
            let (x200, y200, z200, z900) = ([b'x'; 200], [b'y'; 200], [b'z'; 200], [b'z'; 900]);
            let init = batch4(vec![100, 50], &[&a512, &b512], &[&x200, &y200], 0);
            let repl = batch4(vec![25], &[&c512], &[&z200], 1);
            let (expected_peak, expected_post, tight_limit) = (1_528 + 32 + 1_024, 1_728, 2_200);

            // 3a. Tight budget below `pre_compact_peak`.
            assert!(expected_post < tight_limit && tight_limit < expected_peak);
            let tight_pool = BudgetPool::new(tight_limit, None);
            let mut c_tight = new_budgeted(schema4.clone(), keys.clone(), 2, &tight_pool);
            c_tight.store.max_arena_bytes = 1024;
            c_tight.push_batch(&init).unwrap();
            assert_eq!(c_tight.estimated_bytes(), 1_528);
            assert_eq!(c_tight.push_batch(&repl), Err(EngineError::OutOfMemory));
            assert!(tight_pool.peak() <= tight_limit);
            assert_eq!(c_tight.estimated_bytes(), expected_post);
            assert_eq!(
                c_tight.reservation.as_ref().unwrap().used(),
                c_tight.estimated_bytes()
            );
            assert_heap_root_gt_child1(&c_tight);
            let out_tight = c_tight.finish().unwrap();
            assert_eq!(out_tight.len(), 1);
            assert_4col_rows(&out_tight, &[(25, &c512, &z200), (50, &b512, &y200)]);
            assert_eq!(tight_pool.used(), 0);

            // 3b. Exact peak budget succeeds and settles back to `expected_post`.
            let exact_pool = BudgetPool::new(expected_peak, None);
            let mut c_exact = new_budgeted(schema4.clone(), keys.clone(), 2, &exact_pool);
            c_exact.store.max_arena_bytes = 1024;
            c_exact.push_batch(&init).unwrap();
            c_exact.push_batch(&repl).unwrap();
            assert_eq!(exact_pool.peak(), expected_peak);
            assert_eq!(
                c_exact.reservation.as_ref().unwrap().used(),
                c_exact.estimated_bytes()
            );
            drop(c_exact);
            assert_eq!(exact_pool.used(), 0);

            // 3c. Budgeted atomic `max_arena_bytes` failure on Col 2.
            let fail_col2 = batch4(vec![25], &[&c512], &[&z900], 2);
            let atomic_pool = BudgetPool::new(8 * 1024, None);
            let mut c_atomic = new_budgeted(schema4.clone(), keys.clone(), 2, &atomic_pool);
            c_atomic.store.max_arena_bytes = 1024;
            c_atomic.push_batch(&init).unwrap();
            assert_eq!(
                c_atomic.push_batch(&fail_col2),
                Err(EngineError::OutOfMemory)
            );
            assert_eq!(
                c_atomic.reservation.as_ref().unwrap().used(),
                c_atomic.estimated_bytes()
            );
            assert_heap_root_gt_child1(&c_atomic);
            let out_atomic = c_atomic.finish().unwrap();
            assert_4col_rows(&out_atomic, &[(50, &b512, &y200), (100, &a512, &x200)]);
            assert_eq!(atomic_pool.used(), 0);

            // 3d. Phase 2 staged-first ordering.
            let (c1_big, c1_small_a, c1_small_b) = (vec![b'p'; 4_500], [b'q'; 20], [b'r'; 20]);
            let (c2_a, c2_b, c2_c) = (vec![b'm'; 5_000], vec![b'n'; 5_000], vec![b'o'; 5_000]);
            let init_p2 = batch4(vec![100, 50], &[&c1_big, &c1_small_a], &[&c2_a, &c2_b], 0);
            let repl_p2 = batch4(vec![25], &[&c1_small_b], &[&c2_c], 1);
            let p2_peak_limit = 14_624 + 10_032;
            let p2_pool = BudgetPool::new(p2_peak_limit, None);
            let mut c_p2 = new_budgeted(schema4, keys, 2, &p2_pool);
            c_p2.store.max_arena_bytes = 10_000;
            c_p2.push_batch(&init_p2).unwrap();
            c_p2.push_batch(&repl_p2).unwrap();
            assert_eq!(p2_pool.peak(), p2_peak_limit);
            assert_eq!(
                c_p2.reservation.as_ref().unwrap().used(),
                c_p2.estimated_bytes()
            );
            let out_p2 = c_p2.finish().unwrap();
            assert_eq!(out_p2[0].len(), 2);
            assert_eq!(
                out_p2[0].columns[0].slice_row_typed_scalar(0),
                ScalarValue::Int64(25)
            );
            assert_eq!(
                out_p2[0].columns[0].slice_row_typed_scalar(1),
                ScalarValue::Int64(50)
            );
            assert_eq!(p2_pool.used(), 0);
        }
    }

    #[test]
    fn topk_merge_empty_self_zero_copy_and_unbounded_pool_accounting() {
        let (ncols, nrows, k) = (8usize, 96usize, 64usize);
        let (schema, keys) = (vec![LogicalType::Int64; ncols], vec![SortKey::asc(0)]);
        let make_batch = |start: i64, count: usize| wide_i64_batch(ncols, start, count, 10);

        // 1. Same-pool empty `self` merges `other` holding >50% of a tight budget.
        {
            let (limit, expected_bytes) = (6 * 1024usize, k * (ncols * 8 + 4));
            assert!(expected_bytes > limit / 2 && expected_bytes * 2 > limit);
            let pool = BudgetPool::new(limit, None);
            let mut empty = new_budgeted(schema.clone(), keys.clone(), k, &pool);
            let mut filled = new_budgeted(schema.clone(), keys.clone(), k, &pool);
            filled.push_batch(&make_batch(0, nrows)).unwrap();
            assert_eq!(filled.estimated_bytes(), expected_bytes);
            empty.merge(filled).unwrap();
            assert!(pool.peak() <= limit);
            assert_eq!(empty.estimated_bytes(), expected_bytes);
            assert_eq!(
                empty.reservation.as_ref().unwrap().used(),
                empty.estimated_bytes()
            );
            let out = empty.finish().unwrap();
            assert_eq!((out.len(), out[0].len()), (1, k));
            for r in 0..k {
                assert_eq!(
                    out[0].columns[0].slice_row_typed_scalar(r),
                    ScalarValue::Int64(r as i64)
                );
            }
            assert_eq!(pool.used(), 0);
        }

        // 2. Cross-pool empty `self` enforces `self`'s pool limit and releases `other`'s pool.
        {
            let (pool_a_small, pool_b) = (
                BudgetPool::new(2 * 1024, None),
                BudgetPool::new(16 * 1024, None),
            );
            let mut empty_small = new_budgeted(schema.clone(), keys.clone(), k, &pool_a_small);
            let mut filled = new_budgeted(schema.clone(), keys.clone(), k, &pool_b);
            filled.push_batch(&make_batch(0, nrows)).unwrap();
            assert_eq!(empty_small.merge(filled), Err(EngineError::OutOfMemory));
            assert_eq!(pool_b.used(), 0);
            drop(empty_small);
            assert_eq!(pool_a_small.used(), 0);

            let pool_a_ok = BudgetPool::new(16 * 1024, None);
            let mut empty_ok = new_budgeted(schema.clone(), keys.clone(), k, &pool_a_ok);
            let mut filled2 = new_budgeted(schema.clone(), keys.clone(), k, &pool_b);
            filled2.push_batch(&make_batch(0, nrows)).unwrap();
            empty_ok.merge(filled2).unwrap();
            assert_eq!(pool_b.used(), 0);
            assert_eq!(
                empty_ok.reservation.as_ref().unwrap().used(),
                empty_ok.estimated_bytes()
            );
            drop(empty_ok);
            assert_eq!(pool_a_ok.used(), 0);
        }

        // 3. `other.heap.len() > self.limit` falls back to normal merge and enforces `self.limit`.
        {
            let mut small_limit =
                TopKCollector::new(schema.clone(), keys.clone(), 4, CmpMode::Sql3vl).unwrap();
            let mut bigger =
                TopKCollector::new(schema.clone(), keys.clone(), 16, CmpMode::Sql3vl).unwrap();
            bigger.push_batch(&make_batch(0, 32)).unwrap();
            small_limit.merge(bigger).unwrap();
            let out = small_limit.finish().unwrap();
            assert_eq!(out[0].len(), 4);
            for r in 0..4 {
                assert_eq!(
                    out[0].columns[0].slice_row_typed_scalar(r),
                    ScalarValue::Int64(r as i64)
                );
            }
        }

        // 4. Same-pool mismatched spillability (`pinned` vs `spillable`) fast-path merge shrinks slack.
        {
            let (expected_bytes, limit) = (k * (ncols * 8 + 4), 16 * 1024usize);
            let pool = BudgetPool::new(limit, None);
            let held = pool.reserve(limit - expected_bytes * 2 - 256).unwrap();
            let mut empty_pinned = TopKCollector::with_reservation(
                schema.clone(),
                keys.clone(),
                k,
                CmpMode::Sql3vl,
                pool.register_pinned_reservation(),
            )
            .unwrap();
            let mut filled_spillable = new_budgeted(schema.clone(), keys.clone(), k, &pool);
            filled_spillable.push_batch(&make_batch(0, nrows)).unwrap();
            let other_res = filled_spillable.reservation.as_ref().unwrap();
            assert!(
                other_res.reserved() > other_res.used(),
                "other should hold coarse-chunk slack before merge"
            );
            assert!(
                pool.used() + expected_bytes > limit,
                "unshrunk slack on mismatched-spillable same-pool merge must exceed limit"
            );
            empty_pinned.merge(filled_spillable).unwrap();
            assert!(pool.peak() <= limit);
            assert_eq!(
                empty_pinned.reservation.as_ref().unwrap().used(),
                expected_bytes
            );
            assert_eq!(pool.spillable_bytes(), held.reserved());
            assert_eq!(
                pool.pinned_bytes(),
                empty_pinned.reservation.as_ref().unwrap().reserved()
            );
            drop(empty_pinned);
            drop(held);
            assert_eq!(pool.used(), 0);
        }

        // 5. Default unbounded pool bypasses per-row sync while spill-backed pool stays tracked.
        {
            let unbounded = BudgetPool::new(usize::MAX, None);
            let mut c1 = new_budgeted(schema.clone(), keys.clone(), 8, &unbounded);
            assert!(!c1.has_bounded_reservation());
            let mut c2 = new_budgeted(schema.clone(), keys.clone(), 8, &unbounded);
            c1.push_batch(&make_batch(10, 16)).unwrap();
            c2.push_batch(&make_batch(0, 16)).unwrap();
            assert_eq!(
                c1.reservation.as_ref().unwrap().used(),
                c1.estimated_bytes()
            );
            c1.merge(c2).unwrap();
            assert_eq!(
                c1.reservation.as_ref().unwrap().used(),
                c1.estimated_bytes()
            );
            let out = c1.finish().unwrap();
            assert_eq!(out[0].len(), 8);
            for r in 0..8 {
                assert_eq!(
                    out[0].columns[0].slice_row_typed_scalar(r),
                    ScalarValue::Int64(r as i64)
                );
            }

            let spill = Arc::new(crate::host::MemSpillIo::new(1 << 20));
            let with_spill = BudgetPool::new(usize::MAX, Some(spill));
            let c_sp = new_budgeted(schema, keys, 8, &with_spill);
            assert!(c_sp.has_bounded_reservation());
        }
    }

    #[test]
    fn topk_merge_unfilled_dirty_arena_falls_back_to_clean_copy() {
        let mk = |ks: Vec<i64>, s: &[&[u8]], seq: u64| {
            let len = ks.len();
            VectorBatch::dense(
                vec![col_i64(ks), make_outline_utf8_col(s.iter().copied())],
                len,
                seq,
            )
        };
        let (schema, keys) = (
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![SortKey::asc(0)],
        );
        let (a30, b30, c20, d20) = ([b'a'; 30], [b'b'; 30], [b'c'; 20], [b'd'; 20]);
        let init = mk(vec![100, 50], &[&a30, &b30], 0);
        let overwrite = mk(vec![25], &[&c20], 1);
        let fill_row = mk(vec![10], &[&d20], 2);

        let mut other =
            TopKCollector::new(schema.clone(), keys.clone(), 2, CmpMode::Sql3vl).unwrap();
        other.store.max_arena_bytes = 80;
        other.push_batch(&init).unwrap();
        other.push_batch(&overwrite).unwrap();
        assert!(!other.store.has_clean_arenas());

        let mut dst = TopKCollector::new(schema.clone(), keys.clone(), 3, CmpMode::Sql3vl).unwrap();
        dst.store.max_arena_bytes = 80;
        dst.merge(other).unwrap();
        assert_eq!(dst.heap_len(), 2);
        assert!(dst.store.has_clean_arenas());
        dst.push_batch(&fill_row).unwrap();
        let out = dst.finish().unwrap();
        assert_eq!((out.len(), out[0].len()), (1, 3));
        for (row, (want_k, want_s)) in [
            (10i64, d20.as_slice()),
            (25, c20.as_slice()),
            (50, b30.as_slice()),
        ]
        .into_iter()
        .enumerate()
        {
            assert_eq!(
                out[0].columns[0].slice_row_typed_scalar(row),
                ScalarValue::Int64(want_k)
            );
            assert_eq!(
                out[0].columns[1].slice_row_typed_scalar(row),
                col_utf8_str(want_s)
            );
        }

        // Filled fast path (`other.heap.len() == dst.limit == 2`) may steal a dirty arena safely.
        let mut other_full =
            TopKCollector::new(schema.clone(), keys.clone(), 2, CmpMode::Sql3vl).unwrap();
        other_full.store.max_arena_bytes = 80;
        other_full.push_batch(&init).unwrap();
        other_full.push_batch(&overwrite).unwrap();
        assert!(!other_full.store.has_clean_arenas());
        let mut dst_full = TopKCollector::new(schema, keys, 2, CmpMode::Sql3vl).unwrap();
        dst_full.store.max_arena_bytes = 80;
        dst_full.merge(other_full).unwrap();
        dst_full.push_batch(&fill_row).unwrap();
        let out_full = dst_full.finish().unwrap();
        assert_eq!(out_full[0].len(), 2);
        assert_eq!(
            out_full[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(10)
        );
        assert_eq!(
            out_full[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Int64(25)
        );
    }

    #[test]
    fn topk_overwrite_five_staged_bytes_cols_exercises_heap_applied_cols() {
        let schema = vec![
            LogicalType::Int64,
            LogicalType::Utf8,
            LogicalType::Utf8,
            LogicalType::Int64,
            LogicalType::Utf8,
            LogicalType::Utf8,
            LogicalType::Utf8,
        ];
        let keys = vec![SortKey::asc(0)];
        let mk5 = |tags: [u8; 5]| tags.map(|t| [t; 32]);
        let (a, b, c, d) = (
            mk5(*b"abcde"),
            mk5(*b"fghij"),
            mk5(*b"klmno"),
            mk5(*b"pqrst"),
        );
        let mk_batch = |ks: Vec<i64>, aux: Vec<i64>, rows: &[&[[u8; 32]; 5]], seq: u64| {
            let s_col = |j: usize| make_outline_utf8_col(rows.iter().map(|r| r[j].as_slice()));
            let len = ks.len();
            VectorBatch::dense(
                vec![
                    col_i64(ks),
                    s_col(0),
                    s_col(1),
                    col_i64(aux),
                    s_col(2),
                    s_col(3),
                    s_col(4),
                ],
                len,
                seq,
            )
        };
        let init = mk_batch(vec![100, 50], vec![1000, 500], &[&a, &b], 0);
        let repl = mk_batch(vec![25], vec![250], &[&c], 1);
        let merge_row = mk_batch(vec![10], vec![100], &[&d], 2);

        let expected_peak = 1_000usize;
        let pool = BudgetPool::new(expected_peak, None);
        let mut collector = new_budgeted(schema.clone(), keys.clone(), 2, &pool);
        collector.store.max_arena_bytes = 64;
        collector.push_batch(&init).unwrap();
        assert_eq!(collector.estimated_bytes(), 520);

        collector.push_batch(&repl).unwrap();
        assert_eq!(pool.peak(), expected_peak);
        assert_eq!(collector.estimated_bytes(), 520);

        let mut other = TopKCollector::new(schema, keys, 2, CmpMode::Sql3vl).unwrap();
        other.store.max_arena_bytes = 64;
        other.push_batch(&merge_row).unwrap();
        collector.merge(other).unwrap();
        assert_eq!(pool.peak(), expected_peak);
        assert_eq!(collector.estimated_bytes(), 520);

        let out = collector.finish().unwrap();
        assert_eq!((out.len(), out[0].len()), (1, 2));
        for (row, (want_k, want_aux, want_strs)) in [(10i64, 100i64, &d), (25i64, 250i64, &c)]
            .into_iter()
            .enumerate()
        {
            assert_eq!(
                out[0].columns[0].slice_row_typed_scalar(row),
                ScalarValue::Int64(want_k)
            );
            assert_eq!(
                out[0].columns[3].slice_row_typed_scalar(row),
                ScalarValue::Int64(want_aux)
            );
            for (s_idx, col_idx) in [1usize, 2, 4, 5, 6].into_iter().enumerate() {
                assert_eq!(
                    out[0].columns[col_idx].slice_row_typed_scalar(row),
                    col_utf8_str(&want_strs[s_idx])
                );
            }
        }
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn topk_merge_slow_path_shrinks_source_slack_under_tight_budget() {
        let (ncols, k, limit) = (32usize, 500usize, 160 * 1024usize);
        let (schema, keys) = (vec![LogicalType::Int64; ncols], vec![SortKey::asc(0)]);
        let pool = BudgetPool::new(limit, None);
        let mut c0 = new_budgeted(schema.clone(), keys.clone(), k, &pool);
        let mut c1 = new_budgeted(schema, keys, k, &pool);
        c0.push_batch(&wide_i64_batch(ncols, 1000, 236, 1)).unwrap();
        c1.push_batch(&wide_i64_batch(ncols, 0, 170, 1)).unwrap();
        let r0 = c0.reservation.as_ref().unwrap();
        let r1 = c1.reservation.as_ref().unwrap();
        let (c0_slack, c1_slack) = (r0.reserved() - r0.used(), r1.reserved() - r1.used());
        assert!(c1_slack > 0);
        assert!(
            pool.used() + (c1.estimated_bytes() - c0_slack) > limit,
            "without shrinking source slack, slow merge must exceed 160 KiB limit"
        );

        c0.merge(c1).unwrap();
        assert!(pool.peak() <= limit);
        assert_eq!(c0.heap_len(), 406);
        let out = c0.finish().unwrap();
        let got: Vec<i64> = out
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| match b.columns[0].slice_row_typed_scalar(r) {
                    ScalarValue::Int64(v) => v,
                    other => panic!("unexpected {other:?}"),
                })
            })
            .collect();
        let mut want: Vec<i64> = (0..170).chain(1000..1236).collect();
        want.sort_unstable();
        assert_eq!(got, want);
        assert_eq!(pool.used(), 0);
    }
}
