//! Per-column streaming Parquet cursor handling page advancement, dictionary-code filtering,
//! zero-materialization dictionary emission, and batch decoding.

use alloc::sync::Arc;
use alloc::vec::Vec;

use crate::host::SyncLock;
use crate::model::columnar::{
    ColumnData, ColumnVector, DictKeys, DynamicFilter, LogicalType, ScanPredicate, ValidityBitmap,
};

use super::super::ParquetError;
use super::super::prune::{ColumnMeta, RowRange, column_bloom_may_match_slice};
use super::super::thrift::{
    ColumnMetaData, CompressionCodec, Encoding, OffsetIndex, PageHeader, PageType,
};
use super::metadata::{column_chunk_bounds, for_each_offset_page, pos_u64, ranges_overlap};
use super::page::{
    ActivePage, ActivePageValues, PageReadCtx, build_dict_filter, decode_dict_values_at,
    decode_page_values_chunk, gather_from_dict, open_data_page, page_encoding, page_num_rows,
    read_page_header_at, read_page_validity, read_rle_dict_codes, remaining_non_null_hint,
    skip_rows_in_page, try_gather_plain_selected,
};

#[derive(Debug, Clone)]
pub(super) struct DataPageDesc {
    pub(super) payload_offset: u64,
    pub(super) header: PageHeader,
    pub(super) row_start: u64,
    pub(super) row_end: u64,
}

#[derive(Debug)]
pub(super) struct DictPredicateFilter {
    pub(super) match_bits: Vec<u64>,
    pub(super) requires_null: bool,
    pub(super) any_dict_match: bool,
    pub(super) all_dict_match: bool,
    pub(super) always_false: bool,
}

#[derive(Debug)]
pub(super) struct DictionaryState {
    /// Self-contained `Arc<ColumnVector<'static>>` owning its own string buffers (shared zero-copy).
    pub(super) values: Arc<ColumnVector<'static>>,
    pub(super) filter: Option<Arc<DictPredicateFilter>>,
}

/// Row-group dictionary cache entry shared across sub-morsels belonging to the same row group so
/// dictionary pages are decoded once and all sub-morsels share one canonical `DictTag`.
#[derive(Debug, Clone)]
pub(super) struct SharedDictEntry {
    pub(super) values: Arc<ColumnVector<'static>>,
    pub(super) filter_gen: u64,
    pub(super) filter: Option<Arc<DictPredicateFilter>>,
}

/// Small dictionaries (`<= 1,024`) are always retained zero-copy as `DictKeys::U16`; medium
/// dictionaries (`<= 65,536`) are retained as `DictKeys::U16` when reused >= 2× across the row
/// group, and larger dictionaries (`65,537..=262,144`) as `DictKeys::U32` when reused >= 4×.
const DICT_U16_SMALL_LEN: usize = 1024;
const DICT_U16_MAX_LEN: usize = u16::MAX as usize + 1;
const DICT_U32_MAX_LEN: usize = 262_144;

#[derive(Clone, Copy, PartialEq, Eq)]
enum DictEmitMode {
    None,
    U16,
    U32,
}

#[derive(Debug)]
pub(super) struct ColumnCursor {
    meta: ColumnMeta,
    codec: CompressionCodec,
    rg_rows: u64,
    dict: Option<DictionaryState>,
    pages: Vec<DataPageDesc>,
    next_page_idx: usize,
    cur_row: u64,
    active: Option<ActivePage>,
    bloom_pruned: bool,
}

#[inline(always)]
fn prep_dict_keys<'a>(
    out_col: &'a mut ColumnVector<'static>,
    dict_values: &Arc<ColumnVector<'static>>,
    mode: DictEmitMode,
    reserve_len: usize,
) -> &'a mut DictKeys {
    let want_u16 = mode == DictEmitMode::U16;
    let reuse = matches!(
        (&out_col.data, want_u16),
        (
            ColumnData::Dictionary {
                keys: DictKeys::U16(_),
                ..
            },
            true
        ) | (
            ColumnData::Dictionary {
                keys: DictKeys::U32(_),
                ..
            },
            false
        )
    );
    if reuse {
        if let ColumnData::Dictionary { keys, values } = &mut out_col.data {
            keys.clear();
            match keys {
                DictKeys::U16(v) => v.reserve(reserve_len),
                DictKeys::U32(v) => v.reserve(reserve_len),
            }
            if !Arc::ptr_eq(values, dict_values) {
                *values = Arc::clone(dict_values);
            }
            return keys;
        }
        unreachable!()
    }
    let keys = if want_u16 {
        DictKeys::U16(Vec::with_capacity(reserve_len))
    } else {
        DictKeys::U32(Vec::with_capacity(reserve_len))
    };
    out_col.data = ColumnData::Dictionary {
        keys,
        values: Arc::clone(dict_values),
    };
    let ColumnData::Dictionary { keys, .. } = &mut out_col.data else {
        unreachable!()
    };
    keys
}

#[inline(always)]
fn append_dict_zeros(keys: &mut DictKeys, count: usize) {
    match keys {
        DictKeys::U16(v) => v.resize(v.len() + count, 0),
        DictKeys::U32(v) => v.resize(v.len() + count, 0),
    }
}

#[inline(always)]
fn append_dict_slice(keys: &mut DictKeys, slice: &[u32]) {
    match keys {
        DictKeys::U16(v) => v.extend(slice.iter().map(|&c| c as u16)),
        DictKeys::U32(v) => v.extend_from_slice(slice),
    }
}

#[inline(always)]
fn append_dict_nullable(keys: &mut DictKeys, take: usize, bm: &ValidityBitmap, slice: &[u32]) {
    let mut vi = 0usize;
    match keys {
        DictKeys::U16(v) => {
            for r in 0..take {
                if bm.is_valid(r) {
                    v.push(slice[vi] as u16);
                    vi += 1;
                } else {
                    v.push(0);
                }
            }
        }
        DictKeys::U32(v) => {
            for r in 0..take {
                if bm.is_valid(r) {
                    v.push(slice[vi]);
                    vi += 1;
                } else {
                    v.push(0);
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn resolve_shared_dict_entry(
    entry: &mut SharedDictEntry,
    col_preds: &[&ScanPredicate],
    col_dyn_filters: &[&DynamicFilter],
    dyn_filter_gen: u64,
) -> DictionaryState {
    let needs_filter = !col_preds.is_empty() || !col_dyn_filters.is_empty();
    if !needs_filter {
        return DictionaryState {
            values: Arc::clone(&entry.values),
            filter: None,
        };
    }
    if entry.filter.is_some() && entry.filter_gen == dyn_filter_gen {
        return DictionaryState {
            values: Arc::clone(&entry.values),
            filter: entry.filter.clone(),
        };
    }
    let built = Arc::new(build_dict_filter(&entry.values, col_preds, col_dyn_filters));
    if entry.filter.is_none() || dyn_filter_gen > entry.filter_gen {
        entry.filter_gen = dyn_filter_gen;
        entry.filter = Some(Arc::clone(&built));
    }
    DictionaryState {
        values: Arc::clone(&entry.values),
        filter: Some(built),
    }
}

#[allow(clippy::too_many_arguments)]
fn try_load_cached_dict(
    col_preds: &[&ScanPredicate],
    col_dyn_filters: &[&DynamicFilter],
    shared_dict: Option<&SyncLock<Option<SharedDictEntry>>>,
    dyn_filter_gen: u64,
) -> Option<DictionaryState> {
    shared_dict?.with(|g| {
        g.as_mut().map(|entry| {
            resolve_shared_dict_entry(entry, col_preds, col_dyn_filters, dyn_filter_gen)
        })
    })
}

#[allow(clippy::too_many_arguments)]
fn load_dict_page_at(
    meta: &ColumnMeta,
    codec: CompressionCodec,
    hdr: &PageHeader,
    payload_offset: u64,
    comp_len: usize,
    col_preds: &[&ScanPredicate],
    col_dyn_filters: &[&DynamicFilter],
    shared_dict: Option<&SyncLock<Option<SharedDictEntry>>>,
    dyn_filter_gen: u64,
    ctx: &mut PageReadCtx<'_, '_>,
) -> Result<DictionaryState, ParquetError> {
    if let Some(slot) = shared_dict {
        return slot.with(|g| {
            if let Some(entry) = g.as_mut() {
                return Ok(resolve_shared_dict_entry(
                    entry,
                    col_preds,
                    col_dyn_filters,
                    dyn_filter_gen,
                ));
            }
            let values = decode_dict_values_at(meta, codec, hdr, payload_offset, comp_len, ctx)?;
            let mut entry = SharedDictEntry {
                values,
                filter_gen: 0,
                filter: None,
            };
            let state =
                resolve_shared_dict_entry(&mut entry, col_preds, col_dyn_filters, dyn_filter_gen);
            *g = Some(entry);
            Ok(state)
        });
    }
    let values = decode_dict_values_at(meta, codec, hdr, payload_offset, comp_len, ctx)?;
    let filter = (!col_preds.is_empty() || !col_dyn_filters.is_empty())
        .then(|| Arc::new(build_dict_filter(&values, col_preds, col_dyn_filters)));
    Ok(DictionaryState { values, filter })
}

impl ColumnCursor {
    #[allow(clippy::too_many_arguments)]
    pub(super) fn new(
        meta: ColumnMeta,
        col_md: &ColumnMetaData,
        rg_rows: u64,
        offset_index: Option<&OffsetIndex>,
        row_ranges: &[RowRange],
        col_preds: &[&ScanPredicate],
        col_dyn_filters: &[&DynamicFilter],
        shared_dict: Option<&SyncLock<Option<SharedDictEntry>>>,
        dyn_filter_gen: u64,
        ctx: &mut PageReadCtx<'_, '_>,
    ) -> Result<Self, ParquetError> {
        if col_md.physical_type != meta.physical_type {
            return Err(ParquetError::Corrupt(
                "ColumnMetaData physical_type disagrees with SchemaElement",
            ));
        }
        // Algebraic 32-byte Parquet SBBF pruning: when a Bloom filter proves no row in this column
        // chunk can satisfy pushed `Eq`/`InList`/`DynamicFilter` predicates, skip dictionary decode
        // and all page header scans completely.
        if col_md.bloom_filter_offset.is_some()
            && (!col_preds.is_empty() || !col_dyn_filters.is_empty())
            && let Some(full) = ctx.view.full
            && !column_bloom_may_match_slice(full, col_md, &meta, col_preds, col_dyn_filters)
        {
            return Ok(Self {
                meta,
                codec: col_md.codec,
                rg_rows,
                dict: None,
                pages: Vec::new(),
                next_page_idx: 0,
                cur_row: row_ranges.first().map_or(0, |r| r.start),
                active: None,
                bloom_pruned: true,
            });
        }
        let (chunk_start, chunk_end) = column_chunk_bounds(col_md)?;
        let max_needed_row = row_ranges.last().map_or(0, |r| r.end);
        let mut dict: Option<DictionaryState> = None;
        let mut pages: Vec<DataPageDesc> = Vec::new();

        if let Some(oi) = offset_index
            && !oi.page_locations.is_empty()
        {
            let first_data_off = pos_u64(
                oi.page_locations[0].offset,
                "negative first data page offset",
            )?;
            if chunk_start < first_data_off {
                if let Some(cached) =
                    try_load_cached_dict(col_preds, col_dyn_filters, shared_dict, dyn_filter_gen)
                {
                    dict = Some(cached);
                } else {
                    let (hdr, payload_off, _, comp_len) =
                        read_page_header_at(ctx.view, chunk_start)?;
                    if hdr.page_type == PageType::DictionaryPage {
                        dict = Some(load_dict_page_at(
                            &meta,
                            col_md.codec,
                            &hdr,
                            payload_off,
                            comp_len,
                            col_preds,
                            col_dyn_filters,
                            shared_dict,
                            dyn_filter_gen,
                            ctx,
                        )?);
                    }
                }
            }
            for_each_offset_page(oi, rg_rows, row_ranges, true, |loc, p_start, p_end| {
                let off = pos_u64(loc.offset, "negative page offset")?;
                let loc_sz = pos_u64(
                    i64::from(loc.compressed_page_size),
                    "negative OffsetIndex compressed_page_size",
                )?;
                let (hdr, payload_offset, next_pos, _) = read_page_header_at(ctx.view, off)?;
                if next_pos - off > loc_sz {
                    return Err(ParquetError::Corrupt(
                        "PageHeader exceeds OffsetIndex compressed_page_size",
                    ));
                }
                if page_num_rows(&hdr)? as u64 != p_end - p_start {
                    return Err(ParquetError::Corrupt(
                        "OffsetIndex page row count disagrees with PageHeader",
                    ));
                }
                pages.push(DataPageDesc {
                    payload_offset,
                    header: hdr,
                    row_start: p_start,
                    row_end: p_end,
                });
                Ok(())
            })?;
        } else {
            // Sequential header scan across column chunk (zero decompression of skipped pages).
            let (mut pos, mut row_cursor) = (chunk_start, 0u64);
            while pos < chunk_end && row_cursor < max_needed_row {
                let (hdr, payload_offset, next_pos, comp_len) = read_page_header_at(ctx.view, pos)?;
                match hdr.page_type {
                    PageType::DictionaryPage => {
                        if dict.is_some() {
                            return Err(ParquetError::Corrupt(
                                "duplicate DictionaryPage in column chunk",
                            ));
                        }
                        dict = Some(load_dict_page_at(
                            &meta,
                            col_md.codec,
                            &hdr,
                            payload_offset,
                            comp_len,
                            col_preds,
                            col_dyn_filters,
                            shared_dict,
                            dyn_filter_gen,
                            ctx,
                        )?);
                    }
                    PageType::DataPage | PageType::DataPageV2 => {
                        let p_start = row_cursor;
                        let p_end = row_cursor + page_num_rows(&hdr)? as u64;
                        row_cursor = p_end;
                        if ranges_overlap(row_ranges, p_start, p_end) {
                            pages.push(DataPageDesc {
                                payload_offset,
                                header: hdr,
                                row_start: p_start,
                                row_end: p_end,
                            });
                        }
                    }
                    PageType::IndexPage => {}
                }
                pos = next_pos;
            }
        }

        let initial_row = pages.first().map_or(0, |p| p.row_start);
        Ok(Self {
            meta,
            codec: col_md.codec,
            rg_rows,
            dict,
            pages,
            next_page_idx: 0,
            cur_row: initial_row,
            active: None,
            bloom_pruned: false,
        })
    }

    #[inline]
    fn dict_emit_mode(&self, dict_len: usize) -> DictEmitMode {
        if dict_len == 0
            || !matches!(
                self.meta.logical_type,
                LogicalType::Utf8 | LogicalType::Binary
            )
        {
            return DictEmitMode::None;
        }
        if dict_len <= DICT_U16_SMALL_LEN
            || (dict_len <= DICT_U16_MAX_LEN && (dict_len as u64).saturating_mul(2) <= self.rg_rows)
        {
            DictEmitMode::U16
        } else if dict_len <= DICT_U32_MAX_LEN
            && (dict_len as u64).saturating_mul(4) <= self.rg_rows
        {
            DictEmitMode::U32
        } else {
            DictEmitMode::None
        }
    }

    #[inline]
    pub(super) fn will_emit_dict(&self) -> bool {
        self.dict
            .as_ref()
            .is_some_and(|d| self.dict_emit_mode(d.values.len()) != DictEmitMode::None)
    }

    fn can_emit_dict_across_pages(
        &mut self,
        total_rows: usize,
        ctx: &mut PageReadCtx<'_, '_>,
    ) -> Result<bool, ParquetError> {
        self.ensure_page_loaded(ctx)?;
        let Some(ap) = &self.active else {
            return Ok(false);
        };
        if !matches!(ap.values, ActivePageValues::RleDict { .. }) {
            return Ok(false);
        }
        let mut covered = ap.rows_remaining;
        let mut idx = self.next_page_idx;
        while covered < total_rows {
            let Some(p) = self.pages.get(idx) else {
                return Ok(false);
            };
            if !matches!(
                page_encoding(&p.header)?,
                Encoding::RleDictionary | Encoding::PlainDictionary
            ) {
                return Ok(false);
            }
            covered = covered.saturating_add((p.row_end - p.row_start) as usize);
            idx += 1;
        }
        Ok(true)
    }

    fn close_active_page(&mut self, decompress_scratch: &mut Vec<u8>) {
        if let Some(ap) = self.active.take() {
            ap.page_buf.recycle_into(decompress_scratch);
        }
    }

    fn ensure_page_loaded(&mut self, ctx: &mut PageReadCtx<'_, '_>) -> Result<(), ParquetError> {
        if let Some(ap) = &self.active
            && ap.rows_remaining > 0
        {
            return Ok(());
        }
        self.close_active_page(ctx.scratch);
        let desc = self
            .pages
            .get(self.next_page_idx)
            .ok_or(ParquetError::Corrupt("unexpected end of column pages"))?
            .clone();
        self.next_page_idx += 1;
        self.cur_row = desc.row_start;
        self.active = Some(open_data_page(&self.meta, self.codec, &desc, ctx)?);
        Ok(())
    }

    /// Advances this cursor to `target_row` (skipping whole pages without decompressing them).
    pub(super) fn advance_to(
        &mut self,
        target_row: u64,
        ctx: &mut PageReadCtx<'_, '_>,
    ) -> Result<(), ParquetError> {
        if self.bloom_pruned {
            self.cur_row = self.cur_row.max(target_row);
            return Ok(());
        }
        if self.cur_row >= target_row {
            return Ok(());
        }
        if let Some(ap) = &self.active {
            let active_end = self.cur_row + ap.rows_remaining as u64;
            if target_row >= active_end {
                self.cur_row = active_end;
                self.close_active_page(ctx.scratch);
            }
        }
        if self.active.is_none() {
            while let Some(p) = self.pages.get(self.next_page_idx) {
                if p.row_end <= target_row {
                    self.cur_row = p.row_end;
                    self.next_page_idx += 1;
                } else {
                    break;
                }
            }
        }
        let dict_len = self.dict.as_ref().map(|d| d.values.len());
        while self.cur_row < target_row {
            self.ensure_page_loaded(ctx)?;
            let ap = self.active.as_mut().unwrap();
            let skip_n = (target_row - self.cur_row).min(ap.rows_remaining as u64) as usize;
            skip_rows_in_page(&self.meta, dict_len, ap, skip_n)?;
            self.cur_row += skip_n as u64;
            if ap.rows_remaining == 0 {
                self.close_active_page(ctx.scratch);
            }
        }
        Ok(())
    }

    /// Returns `true` when the precomputed dictionary filter matches 100% of dictionary entries
    /// and the active `RleDict` page has no nulls, so the column can be decoded directly without
    /// allocating temporary code or selection buffers.
    pub(super) fn is_dict_filter_tautology(
        &mut self,
        batch_rows: usize,
        ctx: &mut PageReadCtx<'_, '_>,
    ) -> Result<bool, ParquetError> {
        if self.bloom_pruned {
            return Ok(false);
        }
        if !self
            .dict
            .as_ref()
            .and_then(|d| d.filter.as_ref())
            .is_some_and(|f| f.all_dict_match)
        {
            return Ok(false);
        }
        if self.active.is_none()
            && let Some(next) = self.pages.get(self.next_page_idx)
        {
            let enc = page_encoding(&next.header)?;
            let rows = next.row_end.saturating_sub(next.row_start) as usize;
            if matches!(enc, Encoding::RleDictionary | Encoding::PlainDictionary)
                && rows >= batch_rows
            {
                self.ensure_page_loaded(ctx)?;
            }
        }
        Ok(self.active.as_ref().is_some_and(|ap| {
            ap.def_bitmap.is_none()
                && ap.rows_remaining >= batch_rows
                && matches!(
                    ap.values,
                    ActivePageValues::RleDict {
                        all_null_page: false,
                        ..
                    }
                )
        }))
    }

    /// Returns `true` when the next `batch_rows` can be filtered directly via dictionary `u32`
    /// codes without materializing dictionary values.
    pub(super) fn can_filter_dict_codes(
        &mut self,
        batch_rows: usize,
        ctx: &mut PageReadCtx<'_, '_>,
    ) -> Result<bool, ParquetError> {
        if self.bloom_pruned {
            return Ok(true);
        }
        if self.dict.as_ref().and_then(|d| d.filter.as_ref()).is_none() {
            return Ok(false);
        }
        if let Some(ap) = &self.active
            && ap.rows_remaining >= batch_rows
        {
            return Ok(matches!(ap.values, ActivePageValues::RleDict { .. }));
        }
        if self.active.is_none()
            && let Some(next) = self.pages.get(self.next_page_idx)
        {
            let enc = page_encoding(&next.header)?;
            let rows = next.row_end.saturating_sub(next.row_start) as usize;
            if matches!(enc, Encoding::RleDictionary | Encoding::PlainDictionary)
                && rows >= batch_rows
            {
                self.ensure_page_loaded(ctx)?;
                return Ok(self.active.as_ref().is_some_and(|ap| {
                    ap.rows_remaining >= batch_rows
                        && matches!(ap.values, ActivePageValues::RleDict { .. })
                }));
            }
        }
        Ok(false)
    }

    /// Decodes dictionary `u32` codes + validity for `batch_rows` and evaluates the precomputed
    /// dictionary bitset filter directly into `sel_out`.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn decode_dict_codes_and_filter(
        &mut self,
        batch_rows: usize,
        sel_in: Option<&[u32]>,
        sel_out: &mut Vec<u32>,
        codes_out: &mut Vec<u32>,
        validity_out: &mut Option<ValidityBitmap>,
        code_scratch: &mut Vec<u32>,
        decompress_scratch: &mut Vec<u8>,
    ) -> Result<(), ParquetError> {
        sel_out.clear();
        if self.bloom_pruned {
            codes_out.clear();
            *validity_out = None;
            self.cur_row += batch_rows as u64;
            return Ok(());
        }
        let dict = self
            .dict
            .as_ref()
            .ok_or(ParquetError::Corrupt("missing dictionary"))?;
        let filter = dict
            .filter
            .as_ref()
            .ok_or(ParquetError::Corrupt("missing dictionary filter"))?;
        let dict_len = dict.values.len();
        let ap = self
            .active
            .as_mut()
            .ok_or(ParquetError::Corrupt("missing active dict page"))?;
        if ap.rows_remaining < batch_rows {
            return Err(ParquetError::Corrupt(
                "dictionary page has fewer remaining rows than requested batch",
            ));
        }

        let valid_count = read_page_validity(ap, batch_rows, validity_out)?;
        codes_out.clear();
        codes_out.resize(batch_rows, 0);

        if valid_count > 0 {
            if let Some(bm) = validity_out.as_ref() {
                code_scratch.clear();
                code_scratch.resize(valid_count, 0);
                read_rle_dict_codes(ap, dict_len, code_scratch)?;
                let mut vi = 0usize;
                for (r, slot) in codes_out.iter_mut().enumerate() {
                    if bm.is_valid(r) {
                        *slot = code_scratch[vi];
                        vi += 1;
                    }
                }
            } else {
                read_rle_dict_codes(ap, dict_len, &mut codes_out[..valid_count])?;
            }
        }
        ap.rows_remaining -= batch_rows;
        self.cur_row += batch_rows as u64;
        let finished_page = ap.rows_remaining == 0;
        let always_false = filter.always_false;
        let requires_null = filter.requires_null;
        let any_dict_match = filter.any_dict_match;
        let all_dict_match = filter.all_dict_match;

        if !always_false && requires_null {
            if let Some(bm) = validity_out.as_ref() {
                match sel_in {
                    None => sel_out.extend(
                        (0..batch_rows)
                            .filter(|&r| !bm.is_valid(r))
                            .map(|r| r as u32),
                    ),
                    Some(sel) => {
                        sel_out.extend(sel.iter().copied().filter(|&r| !bm.is_valid(r as usize)))
                    }
                }
            }
        } else if !always_false && all_dict_match {
            match (validity_out.as_ref(), sel_in) {
                (None, None) => sel_out.extend(0..batch_rows as u32),
                (None, Some(sel)) => sel_out.extend_from_slice(sel),
                (Some(bm), None) => sel_out.extend(
                    (0..batch_rows)
                        .filter(|&r| bm.is_valid(r))
                        .map(|r| r as u32),
                ),
                (Some(bm), Some(sel)) => {
                    sel_out.extend(sel.iter().copied().filter(|&r| bm.is_valid(r as usize)))
                }
            }
        } else if !always_false && any_dict_match {
            let bits = &filter.match_bits;
            let keep = |r: usize| -> bool {
                validity_out.as_ref().is_none_or(|bm| bm.is_valid(r))
                    && ((bits[codes_out[r] as usize >> 6] >> (codes_out[r] as usize & 63)) & 1) != 0
            };
            match sel_in {
                None => sel_out.extend((0..batch_rows).filter(|&r| keep(r)).map(|r| r as u32)),
                Some(sel) => sel_out.extend(sel.iter().copied().filter(|&r| keep(r as usize))),
            }
        }
        if finished_page {
            self.close_active_page(decompress_scratch);
        }
        Ok(())
    }

    /// Materializes `codes` (either all `0..raw_len` or only `sel` rows) from `self.dict` into
    /// `out_col`, retaining [`ColumnData::Dictionary`] with compact `DictKeys::U16` for
    /// low-cardinality non-null string/binary columns and sharing `Arc<ColumnVector>` zero-copy.
    pub(super) fn materialize_dict_codes(
        &mut self,
        codes: &[u32],
        validity: Option<&ValidityBitmap>,
        raw_len: usize,
        sel: Option<&[u32]>,
        out_col: &mut ColumnVector<'static>,
    ) -> Result<(), ParquetError> {
        let dict = self.dict.as_ref().ok_or(ParquetError::Corrupt(
            "missing dictionary for materialization",
        ))?;
        let count = sel.map_or(raw_len, |s| s.len());
        let dict_len = dict.values.len();
        let tiny_sel_large_dict = sel.is_some()
            && dict_len > DICT_U16_SMALL_LEN
            && (count < 64 || count.saturating_mul(1024) < dict_len);
        let mode = if count > 0 && !tiny_sel_large_dict {
            self.dict_emit_mode(dict_len)
        } else {
            DictEmitMode::None
        };
        if mode != DictEmitMode::None {
            let out_bm = match sel {
                None => validity.filter(|bm| !bm.all_are_valid()).cloned(),
                Some(ix) => validity.and_then(|bm| {
                    let c = bm.compact_by_sel(ix);
                    (!c.all_are_valid()).then_some(c)
                }),
            };
            let keys = prep_dict_keys(out_col, &dict.values, mode, count);
            match (keys, sel) {
                (DictKeys::U16(v), None) => v.extend(codes[..raw_len].iter().map(|&c| c as u16)),
                (DictKeys::U16(v), Some(ix)) => {
                    v.extend(ix.iter().map(|&r| codes[r as usize] as u16))
                }
                (DictKeys::U32(v), None) => v.extend_from_slice(&codes[..raw_len]),
                (DictKeys::U32(v), Some(ix)) => v.extend(ix.iter().map(|&r| codes[r as usize])),
            }
            out_col.set_arrow_validity(out_bm);
            return Ok(());
        }

        if matches!(out_col.data, ColumnData::Dictionary { .. }) {
            *out_col = ColumnVector::new_empty(self.meta.logical_type.clone(), raw_len);
        }
        gather_from_dict(dict, codes, validity, raw_len, sel, out_col)
    }

    /// Attempts a selected-row PLAIN fixed-width gather when `sel` is highly selective
    /// (`<= 25%` surviving) and the batch fits within a single non-null PLAIN page.
    /// Returns `Ok(true)` if the batch was decoded and compacted directly into `out_col`, or
    /// `Ok(false)` without advancing the cursor so the caller can fall back to `decode_rows`.
    pub(super) fn try_decode_rows_selected(
        &mut self,
        total_rows: usize,
        sel: &[u32],
        ctx: &mut PageReadCtx<'_, '_>,
        out_col: &mut ColumnVector<'static>,
    ) -> Result<bool, ParquetError> {
        if total_rows == 0
            || sel.len() * 4 > total_rows
            || matches!(out_col.data, ColumnData::Dictionary { .. })
        {
            return Ok(false);
        }
        self.ensure_page_loaded(ctx)?;
        let ap = self.active.as_mut().unwrap();
        if try_gather_plain_selected(&self.meta, ap, total_rows, sel, out_col)? {
            self.cur_row += total_rows as u64;
            if ap.rows_remaining == 0 {
                self.close_active_page(ctx.scratch);
            }
            return Ok(true);
        }
        Ok(false)
    }

    pub(super) fn decode_rows(
        &mut self,
        total_rows: usize,
        ctx: &mut PageReadCtx<'_, '_>,
        out_col: &mut ColumnVector<'static>,
    ) -> Result<(), ParquetError> {
        if self.bloom_pruned {
            // Defensive fallback if a dynamic filter generation changed mid-morsel: SBBF already
            // proved no row matches the column's non-null `Eq`/`InList`/`DynamicFilter`, so all-NULL
            // values guarantee downstream predicate evaluation yields an empty selection.
            out_col.data = ColumnData::Constant {
                value: crate::model::columnar::ScalarValue::Null,
                len: total_rows,
            };
            out_col.set_arrow_validity(None);
            self.cur_row += total_rows as u64;
            return Ok(());
        }
        let emit_mode = if total_rows > 0 {
            self.dict
                .as_ref()
                .map_or(DictEmitMode::None, |d| self.dict_emit_mode(d.values.len()))
        } else {
            DictEmitMode::None
        };
        if emit_mode != DictEmitMode::None && self.can_emit_dict_across_pages(total_rows, ctx)? {
            let dict_values = Arc::clone(&self.dict.as_ref().unwrap().values);
            let dict_len = dict_values.len();
            let keys = prep_dict_keys(out_col, &dict_values, emit_mode, total_rows);
            let (mut rem, mut combined_bm, mut rows_written) = (total_rows, None, 0usize);
            while rem > 0 {
                self.ensure_page_loaded(ctx)?;
                let ap = self.active.as_mut().unwrap();
                let take = rem.min(ap.rows_remaining);
                let mut page_bm = None;
                let valid_count = read_page_validity(ap, take, &mut page_bm)?;
                match (&mut combined_bm, &page_bm) {
                    (None, None) => {}
                    (None, Some(pbm)) => {
                        let mut bm = ValidityBitmap::all_valid(rows_written);
                        (0..take).for_each(|i| bm.push(pbm.is_valid(i)));
                        combined_bm = Some(bm);
                    }
                    (Some(bm), None) => (0..take).for_each(|_| bm.push(true)),
                    (Some(bm), Some(pbm)) => (0..take).for_each(|i| bm.push(pbm.is_valid(i))),
                }
                if valid_count == 0 {
                    append_dict_zeros(keys, take);
                } else {
                    let hint = remaining_non_null_hint(ap, valid_count);
                    let slice = ap.take_rle_dict_codes(
                        dict_len,
                        hint,
                        valid_count,
                        "RLE_DICTIONARY codes exhausted",
                    )?;
                    if let Some(bm) = &page_bm {
                        append_dict_nullable(keys, take, bm, slice);
                    } else {
                        append_dict_slice(keys, slice);
                    }
                }
                ap.rows_remaining -= take;
                self.cur_row += take as u64;
                rows_written += take;
                rem -= take;
                if ap.rows_remaining == 0 {
                    self.close_active_page(ctx.scratch);
                }
            }
            out_col.set_arrow_validity(combined_bm.filter(|bm| !bm.all_are_valid()));
            return Ok(());
        }

        if matches!(out_col.data, ColumnData::Dictionary { .. }) {
            *out_col = ColumnVector::new_empty(self.meta.logical_type.clone(), total_rows);
        }

        let (mut rem, mut combined_bm, mut rows_written) = (total_rows, None, 0usize);
        while rem > 0 {
            self.ensure_page_loaded(ctx)?;
            let ap = self.active.as_mut().unwrap();
            let take = rem.min(ap.rows_remaining);
            let mut page_bm = None;
            let valid_count = read_page_validity(ap, take, &mut page_bm)?;

            // Merge page validity into batch validity lazily (zero allocation when all valid).
            match (&mut combined_bm, &page_bm) {
                (None, None) => {}
                (None, Some(pbm)) => {
                    let mut bm = ValidityBitmap::all_valid(rows_written);
                    (0..take).for_each(|i| bm.push(pbm.is_valid(i)));
                    combined_bm = Some(bm);
                }
                (Some(bm), None) => (0..take).for_each(|_| bm.push(true)),
                (Some(bm), Some(pbm)) => (0..take).for_each(|i| bm.push(pbm.is_valid(i))),
            }

            decode_page_values_chunk(
                &self.meta,
                self.dict.as_ref(),
                ap,
                take,
                valid_count,
                page_bm.as_ref(),
                out_col,
            )?;

            ap.rows_remaining -= take;
            self.cur_row += take as u64;
            rows_written += take;
            rem -= take;
            if ap.rows_remaining == 0 {
                self.close_active_page(ctx.scratch);
            }
        }

        out_col.set_arrow_validity(combined_bm.filter(|bm| !bm.all_are_valid()));
        Ok(())
    }
}
