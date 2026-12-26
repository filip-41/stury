//! Dremel leaf chunk decoding and columnar assembly for nested Parquet columns (`Struct`,
//! `List`, `Map`, and bare `Repeated`).

use alloc::sync::Arc;
use alloc::vec::Vec;

use crate::model::columnar::encoding::bit_width_u32;
use crate::model::columnar::{
    BufferBacking, BufferBackingList, ColumnData, ColumnVector, StringView, ValidityBitmap,
};

use super::super::ParquetError;
use super::super::encoding::RleDecoder;
use super::super::prune::ColumnMeta;
use super::super::thrift::{
    ColumnMetaData, CompressionCodec, Encoding, PageHeader, PageType, PhysicalType,
};
use super::cursor::DictionaryState;
use super::metadata::column_chunk_bounds;
use super::page::{
    ActivePage, MAX_ROWS_PER_PAGE, PageReadCtx, build_active_page_values, data_page_info,
    decode_dict_page_at, decode_page_values_chunk, gather_from_dict, load_page_buf,
    page_needs_shared_buf, parse_v1_rle_slice, pos_usize, read_page_header_at,
    validate_v2_and_load, wrap_page_storage,
};
use super::schema::{SchemaNode, SchemaNodeKind, SchemaTree};

const MAX_ASSEMBLE_DEPTH: usize = 128;
const MAX_PREALLOC_ELEMS: usize = 32_768;

/// Dense non-null values for one leaf column chunk.
#[derive(Debug)]
enum LeafData {
    Values(ColumnVector<'static>),
    /// Pure `RLE_DICTIONARY` chunk: retains compact `u32` codes and gathers straight into output
    /// batch columns during assembly (avoiding an intermediate `ColumnVector` copy).
    Dict {
        dict: Arc<ColumnVector<'static>>,
        codes: Vec<u32>,
    },
}

impl LeafData {
    #[inline]
    fn len(&self) -> usize {
        match self {
            Self::Values(v) => v.len(),
            Self::Dict { codes, .. } => codes.len(),
        }
    }

    fn ensure_values_vec(
        &mut self,
        dict_state: Option<&DictionaryState>,
    ) -> Result<&mut ColumnVector<'static>, ParquetError> {
        if let Self::Dict { dict, codes } = self {
            let mut vec = ColumnVector::new_empty(dict.logical_type.clone(), codes.len());
            if !codes.is_empty() {
                if let Some(ds) = dict_state {
                    gather_from_dict(ds, codes, None, codes.len(), None, &mut vec)?;
                } else {
                    let tmp_ds = DictionaryState {
                        values: Arc::clone(dict),
                        filter: None,
                    };
                    gather_from_dict(&tmp_ds, codes, None, codes.len(), None, &mut vec)?;
                }
            }
            *self = Self::Values(vec);
        }
        let Self::Values(vec) = self else {
            unreachable!()
        };
        Ok(vec)
    }
}

/// Decoded Dremel stream for one physical leaf column within a single row group.
#[derive(Debug)]
pub(super) struct LeafStream {
    max_def: u8,
    max_rep: u8,
    /// `true` when every slot has `def == max_def` (either `max_def == 0` or all pages were
    /// constant `max_def`, leaving `defs` unallocated).
    all_max_def: bool,
    /// Definition levels (`defs.len() == num_slots` when `max_def > 0 && !all_max_def`).
    defs: Vec<u8>,
    /// Repetition levels (`reps.len() == num_slots` when `max_rep > 0`, empty when `max_rep == 0`).
    reps: Vec<u8>,
    /// Total Dremel slots decoded across all data pages in the column chunk.
    num_slots: usize,
    /// Dense non-null decoded values (one entry per slot where `def == max_def`).
    data: LeafData,
    /// Current Dremel slot cursor (`0..=num_slots`).
    slot_cursor: usize,
    /// Current dense value cursor (`0..=data.len()`).
    val_cursor: usize,
}

impl LeafStream {
    #[inline(always)]
    fn def_at(&self, slot: usize) -> u8 {
        if self.all_max_def {
            self.max_def
        } else {
            self.defs[slot]
        }
    }

    #[inline]
    fn peek_def(&self) -> Result<u8, ParquetError> {
        if self.slot_cursor >= self.num_slots {
            return Err(ParquetError::Corrupt(
                "unexpected end of nested leaf stream",
            ));
        }
        Ok(self.def_at(self.slot_cursor))
    }

    #[inline]
    fn peek_rep_continues(&self, inner_rep: u8) -> bool {
        self.slot_cursor < self.num_slots
            && self.max_rep > 0
            && self.reps[self.slot_cursor] >= inner_rep
    }

    #[inline]
    fn verify_row_start(&self) -> Result<(), ParquetError> {
        if self.slot_cursor >= self.num_slots {
            return Err(ParquetError::Corrupt(
                "nested leaf stream exhausted before row group end",
            ));
        }
        if self.max_rep > 0 && self.reps[self.slot_cursor] != 0 {
            return Err(ParquetError::Corrupt(
                "nested leaf row does not start at repetition level 0",
            ));
        }
        Ok(())
    }

    fn skip_rows(&mut self, rows: usize) -> Result<(), ParquetError> {
        if rows == 0 {
            return Ok(());
        }
        if self.max_rep == 0 {
            let end = self
                .slot_cursor
                .checked_add(rows)
                .filter(|&e| e <= self.num_slots)
                .ok_or(ParquetError::Corrupt("nested leaf skip out of bounds"))?;
            if self.all_max_def {
                self.val_cursor += rows;
            } else {
                let md = self.max_def;
                self.val_cursor += self.defs[self.slot_cursor..end]
                    .iter()
                    .filter(|&&d| d == md)
                    .count();
            }
            self.slot_cursor = end;
            return Ok(());
        }
        let md = self.max_def;
        let all_max = self.all_max_def;
        for _ in 0..rows {
            self.verify_row_start()?;
            loop {
                if all_max || self.defs[self.slot_cursor] == md {
                    self.val_cursor += 1;
                }
                self.slot_cursor += 1;
                if self.slot_cursor >= self.num_slots || self.reps[self.slot_cursor] == 0 {
                    break;
                }
            }
        }
        Ok(())
    }
}

/// Decoded Dremel state for one projected top-level nested column within a single morsel.
#[derive(Debug)]
pub(super) struct NestedColState {
    node_idx: usize,
    leaf_lo: usize,
    streams: Vec<LeafStream>,
}

impl NestedColState {
    /// Decodes all physical leaf column chunks belonging to top-level schema node `node_idx`.
    pub(super) fn decode_for_rg(
        tree: &SchemaTree,
        node_idx: usize,
        rg: &super::super::thrift::RowGroup,
        ctx: &mut PageReadCtx<'_, '_>,
    ) -> Result<Self, ParquetError> {
        let node = &tree.nodes[node_idx];
        let mut streams = Vec::with_capacity(node.leaf_hi - node.leaf_lo);
        for li in node.leaf_lo..node.leaf_hi {
            let leaf_meta = &tree.leaves[li];
            let max_rep = tree.leaf_max_rep[li];
            let col_md = rg
                .columns
                .get(li)
                .and_then(|c| c.meta_data.as_ref())
                .ok_or(ParquetError::Corrupt("missing nested leaf ColumnMetaData"))?;
            streams.push(decode_leaf_chunk(leaf_meta, max_rep, col_md, ctx)?);
        }
        Ok(Self {
            node_idx,
            leaf_lo: node.leaf_lo,
            streams,
        })
    }

    /// Advances all leaf cursors past `rows` top-level rows without materializing values.
    pub(super) fn skip_rows(&mut self, rows: usize) -> Result<(), ParquetError> {
        for s in &mut self.streams {
            s.skip_rows(rows)?;
        }
        Ok(())
    }

    /// Assembles `rows` top-level values directly into `out_col`.
    pub(super) fn assemble_rows(
        &mut self,
        tree: &SchemaTree,
        rows: usize,
        out_col: &mut ColumnVector<'static>,
    ) -> Result<(), ParquetError> {
        if rows == 0 {
            return Ok(());
        }
        let node = &tree.nodes[self.node_idx];
        if out_col.is_empty() {
            match node.kind {
                SchemaNodeKind::Struct
                    if try_assemble_flat_struct(tree, node, &mut self.streams, rows, out_col)? =>
                {
                    return Ok(());
                }
                SchemaNodeKind::List | SchemaNodeKind::Repeated
                    if try_assemble_list_of_leaf(tree, node, &mut self.streams, rows, out_col)? =>
                {
                    return Ok(());
                }
                SchemaNodeKind::Map
                    if try_assemble_map_of_leaves(
                        tree,
                        node,
                        &mut self.streams,
                        rows,
                        out_col,
                    )? =>
                {
                    return Ok(());
                }
                _ => {}
            }
        }
        for _ in 0..rows {
            for s in &self.streams {
                s.verify_row_start()?;
            }
            assemble_node(
                tree,
                self.node_idx,
                self.leaf_lo,
                &mut self.streams,
                out_col,
                0,
            )?;
        }
        Ok(())
    }
}

fn try_reserve_col_vec_geom(col: &mut ColumnVector<'_>, n: usize) -> Result<(), ParquetError> {
    macro_rules! res {
        ($($var:ident),*) => {
            match &mut col.data {
                $(ColumnData::$var(v) => v.try_reserve(n),)*
                ColumnData::StringView { views, .. } => views.try_reserve(n),
                _ => Ok(()),
            }
        };
    }
    res!(FlatBool, FlatI32, FlatI64, FlatU64, FlatI128, FlatF64)
        .map_err(|_| ParquetError::OutOfMemory)
}

fn materialize_all_max_defs(
    defs: &mut Vec<u8>,
    all_max_def: &mut bool,
    num_slots: usize,
    num_values: usize,
    max_def: u8,
) -> Result<(), ParquetError> {
    if *all_max_def {
        defs.try_reserve(num_slots.saturating_add(num_values))
            .map_err(|_| ParquetError::OutOfMemory)?;
        defs.resize(num_slots, max_def);
        *all_max_def = false;
    }
    Ok(())
}

fn decode_levels_rle_into(
    bytes: &[u8],
    max_level: u8,
    count: usize,
    out: &mut Vec<u8>,
) -> Result<(), ParquetError> {
    if count == 0 {
        return Ok(());
    }
    let max_u32 = u32::from(max_level);
    let mut rle = RleDecoder::new(bytes, bit_width_u32(max_u32))?;
    if let Some(c) = rle.try_take_constant(count)? {
        if c > max_u32 {
            return Err(ParquetError::Corrupt("Dremel level exceeds schema maximum"));
        }
        out.try_reserve(count)
            .map_err(|_| ParquetError::OutOfMemory)?;
        out.resize(out.len() + count, c as u8);
        return Ok(());
    }
    let start = out.len();
    out.try_reserve(count)
        .map_err(|_| ParquetError::OutOfMemory)?;
    out.resize(start + count, 0);
    let dst = &mut out[start..start + count];
    let mut tmp = [0u32; 256];
    let mut off = 0usize;
    let mut max_seen = 0u32;
    while off < count {
        let take = (count - off).min(tmp.len());
        rle.read_u32(&mut tmp[..take])?;
        for (d, &v) in dst[off..off + take].iter_mut().zip(&tmp[..take]) {
            max_seen = max_seen.max(v);
            *d = v as u8;
        }
        off += take;
    }
    if max_seen > max_u32 {
        out.truncate(start);
        return Err(ParquetError::Corrupt("Dremel level exceeds schema maximum"));
    }
    Ok(())
}

fn decode_defs_rle_page(
    bytes: &[u8],
    max_def: u8,
    num_slots: usize,
    num_values: usize,
    defs: &mut Vec<u8>,
    all_max_def: &mut bool,
) -> Result<usize, ParquetError> {
    if num_values == 0 {
        return Ok(0);
    }
    let max_u32 = u32::from(max_def);
    let mut rle = RleDecoder::new(bytes, bit_width_u32(max_u32))?;
    if let Some(c) = rle.try_take_constant(num_values)? {
        if c > max_u32 {
            return Err(ParquetError::Corrupt("Dremel level exceeds schema maximum"));
        }
        let b = c as u8;
        if b == max_def {
            if !*all_max_def {
                defs.try_reserve(num_values)
                    .map_err(|_| ParquetError::OutOfMemory)?;
                defs.resize(defs.len() + num_values, b);
            }
            return Ok(num_values);
        }
        materialize_all_max_defs(defs, all_max_def, num_slots, num_values, max_def)?;
        defs.try_reserve(num_values)
            .map_err(|_| ParquetError::OutOfMemory)?;
        defs.resize(defs.len() + num_values, b);
        return Ok(0);
    }
    materialize_all_max_defs(defs, all_max_def, num_slots, num_values, max_def)?;
    let start = defs.len();
    defs.try_reserve(num_values)
        .map_err(|_| ParquetError::OutOfMemory)?;
    defs.resize(start + num_values, 0);
    let dst = &mut defs[start..start + num_values];
    let mut tmp = [0u32; 256];
    let mut off = 0usize;
    let mut max_seen = 0u32;
    let mut valid = 0usize;
    while off < num_values {
        let take = (num_values - off).min(tmp.len());
        rle.read_u32(&mut tmp[..take])?;
        for (d, &v) in dst[off..off + take].iter_mut().zip(&tmp[..take]) {
            max_seen = max_seen.max(v);
            valid += usize::from(v == max_u32);
            *d = v as u8;
        }
        off += take;
    }
    if max_seen > max_u32 {
        defs.truncate(start);
        return Err(ParquetError::Corrupt("Dremel level exceeds schema maximum"));
    }
    Ok(valid)
}

fn decode_dict_codes_into(
    values_slice: &[u8],
    valid_count: usize,
    dict_len: usize,
    codes: &mut Vec<u32>,
) -> Result<(), ParquetError> {
    if valid_count == 0 {
        return Ok(());
    }
    if values_slice.is_empty() {
        return Err(ParquetError::Corrupt(
            "non-null in empty RLE_DICTIONARY page",
        ));
    }
    let bit_width = values_slice[0];
    if bit_width > 32 {
        return Err(ParquetError::Corrupt("RLE_DICTIONARY bit_width > 32"));
    }
    if dict_len == 0 {
        return Err(ParquetError::Corrupt("dictionary index out of bounds"));
    }
    let start = codes.len();
    codes
        .try_reserve(valid_count)
        .map_err(|_| ParquetError::OutOfMemory)?;
    codes.resize(start + valid_count, 0);
    let dst = &mut codes[start..start + valid_count];
    let mut rle = RleDecoder::new(&values_slice[1..], bit_width)?;
    rle.read_u32(dst)?;
    if (dst.iter().copied().fold(0u32, u32::max) as usize) >= dict_len {
        codes.truncate(start);
        return Err(ParquetError::Corrupt("dictionary index out of bounds"));
    }
    Ok(())
}

fn decode_leaf_chunk(
    meta: &ColumnMeta,
    max_rep: u8,
    col_md: &ColumnMetaData,
    ctx: &mut PageReadCtx<'_, '_>,
) -> Result<LeafStream, ParquetError> {
    if col_md.physical_type != meta.physical_type {
        return Err(ParquetError::Corrupt(
            "ColumnMetaData physical_type disagrees with SchemaElement",
        ));
    }
    if meta.physical_type == PhysicalType::Int96 {
        return Err(ParquetError::Unsupported(
            "deprecated INT96 physical type is not supported",
        ));
    }
    let declared_vals = usize::try_from(col_md.num_values)
        .map_err(|_| ParquetError::Corrupt("negative nested ColumnMetaData.num_values"))?;
    let (chunk_start, chunk_end) = column_chunk_bounds(col_md)?;
    let hint = declared_vals.min(MAX_PREALLOC_ELEMS);

    let mut dict: Option<DictionaryState> = None;
    let mut defs: Vec<u8> = Vec::new();
    let mut all_max_def = true;
    let mut reps: Vec<u8> = if max_rep > 0 && hint > 0 {
        let mut v = Vec::new();
        v.try_reserve(hint).map_err(|_| ParquetError::OutOfMemory)?;
        v
    } else {
        Vec::new()
    };
    let mut num_slots = 0usize;
    let mut data: Option<LeafData> = None;

    let mut pos = chunk_start;
    while pos < chunk_end {
        let (hdr, payload_offset, next_pos, comp_len) = read_page_header_at(ctx.view, pos)?;
        match hdr.page_type {
            PageType::DictionaryPage => {
                if dict.is_some() {
                    return Err(ParquetError::Corrupt(
                        "duplicate DictionaryPage in column chunk",
                    ));
                }
                let ds = decode_dict_page_at(
                    meta,
                    col_md.codec,
                    &hdr,
                    payload_offset,
                    comp_len,
                    &[],
                    &[],
                    ctx,
                )?;
                let mut codes = Vec::new();
                if hint > 0 {
                    codes
                        .try_reserve(hint)
                        .map_err(|_| ParquetError::OutOfMemory)?;
                }
                data = Some(LeafData::Dict {
                    dict: Arc::clone(&ds.values),
                    codes,
                });
                dict = Some(ds);
            }
            PageType::DataPage | PageType::DataPageV2 => {
                let leaf_data = data.get_or_insert_with(|| {
                    LeafData::Values(ColumnVector::new_empty(meta.logical_type.clone(), 0))
                });
                let page_vals = decode_nested_data_page(
                    meta,
                    max_rep,
                    col_md.codec,
                    &hdr,
                    ctx.view.exact_at(payload_offset, comp_len)?,
                    dict.as_ref(),
                    num_slots,
                    hint,
                    &mut defs,
                    &mut all_max_def,
                    &mut reps,
                    leaf_data,
                    ctx,
                )?;
                num_slots = num_slots
                    .checked_add(page_vals)
                    .ok_or(ParquetError::Corrupt("nested leaf value count overflow"))?;
            }
            PageType::IndexPage => {}
        }
        pos = next_pos;
    }

    if declared_vals > 0 && num_slots != declared_vals {
        return Err(ParquetError::Corrupt(
            "decoded nested leaf value count disagrees with ColumnMetaData.num_values",
        ));
    }

    let data = data
        .unwrap_or_else(|| LeafData::Values(ColumnVector::new_empty(meta.logical_type.clone(), 0)));
    Ok(LeafStream {
        max_def: meta.max_def_level,
        max_rep,
        all_max_def,
        defs,
        reps,
        num_slots,
        data,
        slot_cursor: 0,
        val_cursor: 0,
    })
}

#[allow(clippy::too_many_arguments)]
fn decode_nested_data_page(
    meta: &ColumnMeta,
    max_rep: u8,
    codec: CompressionCodec,
    hdr: &PageHeader,
    raw_payload: &[u8],
    dict: Option<&DictionaryState>,
    num_slots: usize,
    prealloc_hint: usize,
    defs: &mut Vec<u8>,
    all_max_def: &mut bool,
    reps: &mut Vec<u8>,
    leaf_data: &mut LeafData,
    ctx: &mut PageReadCtx<'_, '_>,
) -> Result<usize, ParquetError> {
    let uncomp_len = pos_usize(
        hdr.uncompressed_page_size,
        "negative uncompressed_page_size",
    )?;
    if uncomp_len > ctx.max_page_bytes {
        return Err(ParquetError::OutOfMemory);
    }
    let (num_values, encoding) = data_page_info(hdr, false)?;
    let max_page_vals = MAX_ROWS_PER_PAGE.min(ctx.max_page_bytes);
    if num_values > max_page_vals {
        return Err(ParquetError::OutOfMemory);
    }

    let needs_shared = page_needs_shared_buf(meta, encoding);
    let (page_buf, values_start, valid_count) = match hdr.page_type {
        PageType::DataPage => {
            let h1 = hdr.data_page_header.as_ref().unwrap();
            let uncomp = load_page_buf(ctx, codec, raw_payload, uncomp_len, needs_shared)?;
            let mut pos = 0usize;
            if max_rep > 0 {
                if h1.repetition_level_encoding != Encoding::Rle {
                    return Err(ParquetError::Unsupported("only RLE rep levels supported"));
                }
                let (rep_bytes, rend) = parse_v1_rle_slice(
                    &uncomp,
                    pos,
                    "truncated V1 rep level len",
                    "V1 rep levels exceed page",
                )?;
                decode_levels_rle_into(rep_bytes, max_rep, num_values, reps)?;
                pos = rend;
            }
            let valid_count = if meta.max_def_level > 0 {
                if h1.definition_level_encoding != Encoding::Rle {
                    return Err(ParquetError::Unsupported("only RLE def levels supported"));
                }
                let (def_bytes, dend) = parse_v1_rle_slice(
                    &uncomp,
                    pos,
                    "truncated V1 def level len",
                    "V1 def levels exceed page",
                )?;
                let vc = decode_defs_rle_page(
                    def_bytes,
                    meta.max_def_level,
                    num_slots,
                    num_values,
                    defs,
                    all_max_def,
                )?;
                pos = dend;
                vc
            } else {
                num_values
            };
            (
                wrap_page_storage(uncomp, needs_shared, ctx.budget)?,
                pos,
                valid_count,
            )
        }
        PageType::DataPageV2 => {
            let h2 = hdr.data_page_header_v2.as_ref().unwrap();
            let (rep_len, def_len, levels_len, storage) = validate_v2_and_load(
                ctx,
                codec,
                h2,
                raw_payload,
                uncomp_len,
                num_values,
                meta.max_def_level,
                needs_shared,
            )?;
            if max_rep > 0 {
                if rep_len == 0 {
                    if num_values > 0
                        && pos_usize(h2.num_rows, "negative V2 num_rows")? != num_values
                    {
                        return Err(ParquetError::Corrupt(
                            "V2 empty repetition levels with repeated values",
                        ));
                    }
                    reps.try_reserve(num_values)
                        .map_err(|_| ParquetError::OutOfMemory)?;
                    reps.resize(reps.len() + num_values, 0);
                } else {
                    decode_levels_rle_into(&raw_payload[..rep_len], max_rep, num_values, reps)?;
                }
            }
            let valid_count = if meta.max_def_level > 0 {
                if def_len == 0 {
                    if !*all_max_def {
                        defs.try_reserve(num_values)
                            .map_err(|_| ParquetError::OutOfMemory)?;
                        defs.resize(defs.len() + num_values, meta.max_def_level);
                    }
                    num_values
                } else {
                    decode_defs_rle_page(
                        &raw_payload[rep_len..levels_len],
                        meta.max_def_level,
                        num_slots,
                        num_values,
                        defs,
                        all_max_def,
                    )?
                }
            } else {
                num_values
            };
            (storage, 0, valid_count)
        }
        _ => unreachable!(),
    };

    if valid_count > 0 {
        if matches!(
            encoding,
            Encoding::RleDictionary | Encoding::PlainDictionary
        ) && let LeafData::Dict { dict: dvec, codes } = leaf_data
        {
            decode_dict_codes_into(
                &page_buf.as_slice()[values_start..],
                valid_count,
                dvec.len(),
                codes,
            )?;
            page_buf.recycle_into(ctx.scratch);
            return Ok(num_values);
        }
        let values_out = leaf_data.ensure_values_vec(dict)?;
        if values_out.is_empty() && prealloc_hint > valid_count {
            try_reserve_col_vec_geom(values_out, prealloc_hint)?;
        } else {
            try_reserve_col_vec_geom(values_out, valid_count)?;
        }
        let values = build_active_page_values(
            meta,
            encoding,
            &page_buf,
            values_start,
            num_values,
            valid_count,
            ctx,
        )?;
        let mut ap = ActivePage {
            page_buf,
            def_bitmap: None,
            def_pos: 0,
            rows_remaining: valid_count,
            values,
        };
        decode_page_values_chunk(
            meta,
            dict,
            &mut ap,
            valid_count,
            valid_count,
            None,
            values_out,
        )?;
        ap.page_buf.recycle_into(ctx.scratch);
    } else {
        page_buf.recycle_into(ctx.scratch);
    }
    Ok(num_values)
}

#[inline]
fn resolve_single_buf_idx(
    s_bufs: &BufferBackingList<'static>,
    d_bufs: &mut BufferBackingList<'static>,
) -> (u32, bool) {
    match s_bufs.as_slice() {
        [] => (0, true),
        [BufferBacking::Owned { buf, .. }] => (d_bufs.ensure_tracked(buf), true),
        [other] => (d_bufs.push(other.clone()), true),
        _ => (0, false),
    }
}

#[inline]
fn map_all_bufs(
    s_bufs: &BufferBackingList<'static>,
    d_bufs: &mut BufferBackingList<'static>,
) -> Vec<u32> {
    s_bufs
        .as_slice()
        .iter()
        .map(|b| match b {
            BufferBacking::Owned { buf, .. } => d_bufs.ensure_tracked(buf),
            other => d_bufs.push(other.clone()),
        })
        .collect()
}

fn copy_leaf_range(
    stream: &LeafStream,
    vi: usize,
    count: usize,
    dst: &mut ColumnVector<'static>,
) -> Result<(), ParquetError> {
    if count == 0 {
        return Ok(());
    }
    if vi.checked_add(count).is_none_or(|e| e > stream.data.len()) {
        return Err(ParquetError::Corrupt("nested leaf values exhausted"));
    }
    match &stream.data {
        LeafData::Dict { dict, codes } => {
            let codes = &codes[vi..vi + count];
            macro_rules! gather_flat {
                ($($var:ident),*) => {
                    match (&dict.data, &mut dst.data) {
                        $((ColumnData::$var(s), ColumnData::$var(d)) => {
                            d.reserve(count);
                            d.extend(codes.iter().map(|&c| s[c as usize]));
                        })*
                        (
                            ColumnData::StringView { views: s_views, buffers: s_bufs },
                            ColumnData::StringView { views: d_views, buffers: d_bufs },
                        ) => {
                            let (bi, single) = resolve_single_buf_idx(s_bufs, d_bufs);
                            d_views.reserve(count);
                            if single && bi == 0 {
                                d_views.extend(codes.iter().map(|&c| s_views[c as usize]));
                            } else if single {
                                d_views.extend(codes.iter().map(|&c| {
                                    let sv = s_views[c as usize];
                                    if sv.is_inline() {
                                        sv
                                    } else {
                                        sv.with_loc(bi, sv.offset().unwrap_or(0))
                                    }
                                }));
                            } else {
                                let map = map_all_bufs(s_bufs, d_bufs);
                                d_views.extend(codes.iter().map(|&c| {
                                    let sv = s_views[c as usize];
                                    if sv.is_inline() {
                                        sv
                                    } else {
                                        sv.with_loc(
                                            map[sv.buf_idx().unwrap_or(0) as usize],
                                            sv.offset().unwrap_or(0),
                                        )
                                    }
                                }));
                            }
                        }
                        (ColumnData::Constant { .. }, ColumnData::Constant { len, .. }) => {
                            *len += count;
                        }
                        _ => {
                            return Err(ParquetError::Corrupt(
                                "leaf stream / destination ColumnVector type mismatch",
                            ));
                        }
                    }
                };
            }
            gather_flat!(FlatBool, FlatI32, FlatI64, FlatU64, FlatI128, FlatF64);
        }
        LeafData::Values(src) => {
            macro_rules! copy_flat {
                ($($var:ident),*) => {
                    match (&src.data, &mut dst.data) {
                        $((ColumnData::$var(s), ColumnData::$var(d)) => {
                            d.extend_from_slice(&s[vi..vi + count]);
                        })*
                        (
                            ColumnData::StringView { views: s_views, buffers: s_bufs },
                            ColumnData::StringView { views: d_views, buffers: d_bufs },
                        ) => {
                            let sl = &s_views[vi..vi + count];
                            let (bi, single) = resolve_single_buf_idx(s_bufs, d_bufs);
                            d_views.reserve(count);
                            if single && bi == 0 {
                                d_views.extend_from_slice(sl);
                            } else if single {
                                d_views.extend(sl.iter().map(|&sv| {
                                    if sv.is_inline() {
                                        sv
                                    } else {
                                        sv.with_loc(bi, sv.offset().unwrap_or(0))
                                    }
                                }));
                            } else {
                                let map = map_all_bufs(s_bufs, d_bufs);
                                d_views.extend(sl.iter().map(|&sv| {
                                    if sv.is_inline() {
                                        sv
                                    } else {
                                        sv.with_loc(
                                            map[sv.buf_idx().unwrap_or(0) as usize],
                                            sv.offset().unwrap_or(0),
                                        )
                                    }
                                }));
                            }
                        }
                        (ColumnData::Constant { .. }, ColumnData::Constant { len, .. }) => {
                            *len += count;
                        }
                        _ => {
                            return Err(ParquetError::Corrupt(
                                "leaf stream / destination ColumnVector type mismatch",
                            ));
                        }
                    }
                };
            }
            copy_flat!(FlatBool, FlatI32, FlatI64, FlatU64, FlatI128, FlatF64);
        }
    }
    Ok(())
}

fn scatter_leaf_with_bm(
    stream: &LeafStream,
    mut vi: usize,
    rows: usize,
    bm: &ValidityBitmap,
    valid_count: usize,
    dst: &mut ColumnVector<'static>,
) -> Result<(), ParquetError> {
    if vi
        .checked_add(valid_count)
        .is_none_or(|e| e > stream.data.len())
    {
        return Err(ParquetError::Corrupt("nested leaf values exhausted"));
    }
    match &stream.data {
        LeafData::Dict { dict, codes } => {
            macro_rules! scatter_dict_flat {
                ($($var:ident => $z:expr),*) => {
                    match (&dict.data, &mut dst.data) {
                        $((ColumnData::$var(s), ColumnData::$var(d)) => {
                            d.reserve(rows);
                            for r in 0..rows {
                                if bm.is_valid(r) {
                                    d.push(s[codes[vi] as usize]);
                                    vi += 1;
                                } else {
                                    d.push($z);
                                }
                            }
                        })*
                        (
                            ColumnData::StringView { views: s_views, buffers: s_bufs },
                            ColumnData::StringView { views: d_views, buffers: d_bufs },
                        ) => {
                            let (bi, single) = resolve_single_buf_idx(s_bufs, d_bufs);
                            d_views.reserve(rows);
                            if single && bi == 0 {
                                for r in 0..rows {
                                    if bm.is_valid(r) {
                                        d_views.push(s_views[codes[vi] as usize]);
                                        vi += 1;
                                    } else {
                                        d_views.push(StringView::EMPTY);
                                    }
                                }
                            } else if single {
                                for r in 0..rows {
                                    if bm.is_valid(r) {
                                        let sv = s_views[codes[vi] as usize];
                                        vi += 1;
                                        d_views.push(if sv.is_inline() {
                                            sv
                                        } else {
                                            sv.with_loc(bi, sv.offset().unwrap_or(0))
                                        });
                                    } else {
                                        d_views.push(StringView::EMPTY);
                                    }
                                }
                            } else {
                                let map = map_all_bufs(s_bufs, d_bufs);
                                for r in 0..rows {
                                    if bm.is_valid(r) {
                                        let sv = s_views[codes[vi] as usize];
                                        vi += 1;
                                        d_views.push(if sv.is_inline() {
                                            sv
                                        } else {
                                            sv.with_loc(
                                                map[sv.buf_idx().unwrap_or(0) as usize],
                                                sv.offset().unwrap_or(0),
                                            )
                                        });
                                    } else {
                                        d_views.push(StringView::EMPTY);
                                    }
                                }
                            }
                        }
                        (ColumnData::Constant { .. }, ColumnData::Constant { len, .. }) => {
                            *len += rows;
                        }
                        _ => {
                            return Err(ParquetError::Corrupt(
                                "leaf stream / destination ColumnVector type mismatch",
                            ));
                        }
                    }
                };
            }
            scatter_dict_flat!(
                FlatBool => 0, FlatI32 => 0, FlatI64 => 0, FlatU64 => 0, FlatI128 => 0, FlatF64 => 0.0
            );
        }
        LeafData::Values(src) => {
            macro_rules! scatter_val_flat {
                ($($var:ident => $z:expr),*) => {
                    match (&src.data, &mut dst.data) {
                        $((ColumnData::$var(s), ColumnData::$var(d)) => {
                            d.reserve(rows);
                            for r in 0..rows {
                                if bm.is_valid(r) {
                                    d.push(s[vi]);
                                    vi += 1;
                                } else {
                                    d.push($z);
                                }
                            }
                        })*
                        (
                            ColumnData::StringView { views: s_views, buffers: s_bufs },
                            ColumnData::StringView { views: d_views, buffers: d_bufs },
                        ) => {
                            let (bi, single) = resolve_single_buf_idx(s_bufs, d_bufs);
                            d_views.reserve(rows);
                            if single && bi == 0 {
                                for r in 0..rows {
                                    if bm.is_valid(r) {
                                        d_views.push(s_views[vi]);
                                        vi += 1;
                                    } else {
                                        d_views.push(StringView::EMPTY);
                                    }
                                }
                            } else if single {
                                for r in 0..rows {
                                    if bm.is_valid(r) {
                                        let sv = s_views[vi];
                                        vi += 1;
                                        d_views.push(if sv.is_inline() {
                                            sv
                                        } else {
                                            sv.with_loc(bi, sv.offset().unwrap_or(0))
                                        });
                                    } else {
                                        d_views.push(StringView::EMPTY);
                                    }
                                }
                            } else {
                                let map = map_all_bufs(s_bufs, d_bufs);
                                for r in 0..rows {
                                    if bm.is_valid(r) {
                                        let sv = s_views[vi];
                                        vi += 1;
                                        d_views.push(if sv.is_inline() {
                                            sv
                                        } else {
                                            sv.with_loc(
                                                map[sv.buf_idx().unwrap_or(0) as usize],
                                                sv.offset().unwrap_or(0),
                                            )
                                        });
                                    } else {
                                        d_views.push(StringView::EMPTY);
                                    }
                                }
                            }
                        }
                        (ColumnData::Constant { .. }, ColumnData::Constant { len, .. }) => {
                            *len += rows;
                        }
                        _ => {
                            return Err(ParquetError::Corrupt(
                                "leaf stream / destination ColumnVector type mismatch",
                            ));
                        }
                    }
                };
            }
            scatter_val_flat!(
                FlatBool => 0, FlatI32 => 0, FlatI64 => 0, FlatU64 => 0, FlatI128 => 0, FlatF64 => 0.0
            );
        }
    }
    dst.set_arrow_validity(Some(bm.clone()));
    Ok(())
}

fn try_assemble_flat_struct(
    tree: &SchemaTree,
    node: &SchemaNode,
    streams: &mut [LeafStream],
    rows: usize,
    out_col: &mut ColumnVector<'static>,
) -> Result<bool, ParquetError> {
    if node.leaf_lo >= node.leaf_hi
        || !node
            .children
            .iter()
            .all(|&c| tree.nodes[c].kind == SchemaNodeKind::Leaf)
        || streams.iter().any(|s| s.max_rep != 0)
    {
        return Ok(false);
    }
    let ColumnData::Struct { fields, len } = &mut out_col.data else {
        return Err(ParquetError::Corrupt("expected Struct ColumnVector"));
    };
    if fields.len() != node.children.len() || streams.len() != fields.len() {
        return Err(ParquetError::Corrupt("Struct field count mismatch"));
    }
    for s in streams.iter() {
        if s.slot_cursor
            .checked_add(rows)
            .is_none_or(|e| e > s.num_slots)
        {
            return Err(ParquetError::Corrupt(
                "nested leaf stream exhausted before row group end",
            ));
        }
    }

    let all_non_null = streams.iter().all(|s| s.all_max_def);
    if all_non_null {
        for (s, (_, child_vec)) in streams.iter_mut().zip(fields.iter_mut()) {
            copy_leaf_range(s, s.val_cursor, rows, child_vec)?;
            s.slot_cursor += rows;
            s.val_cursor += rows;
        }
        *len += rows;
        return Ok(true);
    }

    // Fast path when every sibling shares identical definition levels and no row has a
    // field-level null inside a valid struct (so one ValidityBitmap covers struct + all fields).
    let s0 = &streams[0];
    if s0.all_max_def {
        return Ok(false);
    }
    let defs0 = &s0.defs[s0.slot_cursor..s0.slot_cursor + rows];
    let md0 = s0.max_def;
    let same_defs = streams[1..].iter().all(|s| {
        s.max_def == md0 && !s.all_max_def && &s.defs[s.slot_cursor..s.slot_cursor + rows] == defs0
    });
    if !same_defs {
        return Ok(false);
    }
    let struct_def = node.def_level;
    let mut bm: Option<ValidityBitmap> = None;
    let mut valid_count = 0usize;
    for (r, &d) in defs0.iter().enumerate() {
        if d >= struct_def {
            if d < md0 {
                return Ok(false);
            }
            valid_count += 1;
        } else {
            bm.get_or_insert_with(|| ValidityBitmap::all_valid(rows))
                .set_null(r);
        }
    }
    match bm {
        None => {
            for (s, (_, child_vec)) in streams.iter_mut().zip(fields.iter_mut()) {
                copy_leaf_range(s, s.val_cursor, rows, child_vec)?;
                s.slot_cursor += rows;
                s.val_cursor += rows;
            }
            *len += rows;
        }
        Some(bm) => {
            for (s, (_, child_vec)) in streams.iter_mut().zip(fields.iter_mut()) {
                scatter_leaf_with_bm(s, s.val_cursor, rows, &bm, valid_count, child_vec)?;
                s.slot_cursor += rows;
                s.val_cursor += valid_count;
            }
            *len += rows;
            out_col.set_arrow_validity(Some(bm));
        }
    }
    Ok(true)
}

fn scan_rep1_offsets(
    reps: &[u8],
    slot: usize,
    rows: usize,
    base_off: usize,
    offsets: &mut Vec<u32>,
) -> Result<usize, ParquetError> {
    let num_slots = reps.len();
    if slot >= num_slots {
        return Err(ParquetError::Corrupt(
            "nested leaf stream exhausted before row group end",
        ));
    }
    if reps[slot] != 0 {
        return Err(ParquetError::Corrupt(
            "nested leaf row does not start at repetition level 0",
        ));
    }
    let max_end = base_off
        .checked_add(num_slots - slot)
        .ok_or(ParquetError::Corrupt(
            "List element offset exceeds u32::MAX",
        ))?;
    if max_end > u32::MAX as usize {
        return Err(ParquetError::Corrupt(
            "List element offset exceeds u32::MAX",
        ));
    }
    let start_len = offsets.len();
    offsets.reserve(rows);
    offsets.resize(start_len + rows, 0);
    let dst = &mut offsets[start_len..start_len + rows];
    let base_u32 = base_off as u32;
    let mut pos = slot + 1;
    let mut r = 0usize;
    let mut cur = base_u32 + 1;
    while pos < num_slots && r < rows {
        dst[r] = cur;
        r += usize::from(reps[pos] == 0);
        cur += 1;
        pos += 1;
    }
    if r + 1 == rows && pos == num_slots {
        dst[r] = cur;
        r += 1;
    }
    if r != rows {
        offsets.truncate(start_len);
        return Err(ParquetError::Corrupt(
            "nested leaf stream exhausted before row group end",
        ));
    }
    Ok((dst[rows - 1] - base_u32) as usize)
}

fn try_assemble_list_of_leaf(
    tree: &SchemaTree,
    node: &SchemaNode,
    streams: &mut [LeafStream],
    rows: usize,
    out_col: &mut ColumnVector<'static>,
) -> Result<bool, ParquetError> {
    if node.leaf_lo >= node.leaf_hi
        || node.children.len() != 1
        || tree.nodes[node.children[0]].kind != SchemaNodeKind::Leaf
        || node.inner_rep != 1
        || streams.len() != 1
        || streams[0].max_rep != 1
        || !streams[0].all_max_def
    {
        return Ok(false);
    }
    let ColumnData::List { offsets, values } = &mut out_col.data else {
        return Err(ParquetError::Corrupt("expected List ColumnVector"));
    };
    let s = &mut streams[0];
    let count = scan_rep1_offsets(&s.reps, s.slot_cursor, rows, values.len(), offsets)?;
    copy_leaf_range(s, s.val_cursor, count, values)?;
    s.slot_cursor += count;
    s.val_cursor += count;
    Ok(true)
}

fn try_assemble_map_of_leaves(
    tree: &SchemaTree,
    node: &SchemaNode,
    streams: &mut [LeafStream],
    rows: usize,
    out_col: &mut ColumnVector<'static>,
) -> Result<bool, ParquetError> {
    if node.leaf_lo >= node.leaf_hi
        || node.children.len() != 2
        || streams.len() != 2
        || node.inner_rep != 1
        || tree.nodes[node.children[0]].kind != SchemaNodeKind::Leaf
        || tree.nodes[node.children[1]].kind != SchemaNodeKind::Leaf
        || streams[0].max_rep != 1
        || streams[1].max_rep != 1
        || !streams[0].all_max_def
        || !streams[1].all_max_def
    {
        return Ok(false);
    }
    let ColumnData::List { offsets, values } = &mut out_col.data else {
        return Err(ParquetError::Corrupt("expected List ColumnVector"));
    };
    let ColumnData::Struct { fields, len } = &mut values.data else {
        return Err(ParquetError::Corrupt(
            "expected Map entry Struct ColumnVector",
        ));
    };
    if fields.len() != 2 {
        return Err(ParquetError::Corrupt("Map entry field count mismatch"));
    }
    let slot0 = streams[0].slot_cursor;
    let slot1 = streams[1].slot_cursor;
    if slot1 >= streams[1].num_slots || streams[1].reps[slot1] != 0 {
        return Err(ParquetError::Corrupt(
            "nested leaf row does not start at repetition level 0",
        ));
    }
    let count = scan_rep1_offsets(&streams[0].reps, slot0, rows, *len, offsets)?;
    if slot1 + count > streams[1].num_slots
        || streams[1].reps[slot1..slot1 + count] != streams[0].reps[slot0..slot0 + count]
        || (slot1 + count < streams[1].num_slots && streams[1].reps[slot1 + count] != 0)
    {
        return Err(ParquetError::Corrupt(
            "sibling leaves disagree on repeated container boundary",
        ));
    }
    copy_leaf_range(&streams[0], streams[0].val_cursor, count, &mut fields[0].1)?;
    copy_leaf_range(&streams[1], streams[1].val_cursor, count, &mut fields[1].1)?;
    *len += count;
    streams[0].slot_cursor += count;
    streams[0].val_cursor += count;
    streams[1].slot_cursor += count;
    streams[1].val_cursor += count;
    Ok(true)
}

fn advance_subtree_null(
    streams: &mut [LeafStream],
    base_leaf: usize,
    leaf_lo: usize,
    leaf_hi: usize,
    threshold_def: u8,
) -> Result<(), ParquetError> {
    for li in leaf_lo..leaf_hi {
        let s = &mut streams[li - base_leaf];
        let d = s.peek_def()?;
        if d >= threshold_def {
            return Err(ParquetError::Corrupt(
                "sibling leaf definition level disagrees on null/empty container",
            ));
        }
        s.slot_cursor += 1;
    }
    Ok(())
}

fn repeated_group_continues(
    streams: &[LeafStream],
    base_leaf: usize,
    leaf_lo: usize,
    leaf_hi: usize,
    inner_rep: u8,
) -> Result<bool, ParquetError> {
    let cont = streams[leaf_lo - base_leaf].peek_rep_continues(inner_rep);
    for li in (leaf_lo + 1)..leaf_hi {
        if streams[li - base_leaf].peek_rep_continues(inner_rep) != cont {
            return Err(ParquetError::Corrupt(
                "sibling leaves disagree on repeated container boundary",
            ));
        }
    }
    Ok(cont)
}

fn push_null_to_vector(dst: &mut ColumnVector<'static>) -> Result<(), ParquetError> {
    macro_rules! push_flat {
        ($($var:ident => $z:expr),*) => {
            match &mut dst.data {
                $(ColumnData::$var(v) => {
                    v.push($z);
                    let row = v.len() - 1;
                    dst.set_null(row);
                })*
                ColumnData::StringView { views, .. } => {
                    views.push(StringView::EMPTY);
                    let row = views.len() - 1;
                    dst.set_null(row);
                }
                ColumnData::Constant { len, .. } => *len += 1,
                ColumnData::Struct { fields, len } => {
                    for (_, f) in fields.iter_mut() {
                        push_null_to_vector(f)?;
                    }
                    let row = *len;
                    *len += 1;
                    dst.set_null(row);
                }
                ColumnData::List { offsets, .. } => {
                    let cur = *offsets.last().unwrap_or(&0);
                    let row = offsets.len().saturating_sub(1);
                    offsets.push(cur);
                    dst.set_null(row);
                }
                _ => {
                    return Err(ParquetError::Corrupt(
                        "unexpected ColumnData variant in nested assembly",
                    ));
                }
            }
        };
    }
    push_flat!(FlatBool => 0, FlatI32 => 0, FlatI64 => 0, FlatU64 => 0, FlatI128 => 0, FlatF64 => 0.0);
    Ok(())
}

fn assemble_node(
    tree: &SchemaTree,
    node_idx: usize,
    base_leaf: usize,
    streams: &mut [LeafStream],
    dst: &mut ColumnVector<'static>,
    depth: usize,
) -> Result<(), ParquetError> {
    if depth > MAX_ASSEMBLE_DEPTH {
        return Err(ParquetError::Corrupt(
            "nested Parquet assembly depth limit exceeded",
        ));
    }
    let node = &tree.nodes[node_idx];
    match node.kind {
        SchemaNodeKind::Leaf => {
            let s = &mut streams[node.leaf_lo - base_leaf];
            let d = s.peek_def()?;
            s.slot_cursor += 1;
            if d == s.max_def {
                let vi = s.val_cursor;
                copy_leaf_range(s, vi, 1, dst)?;
                s.val_cursor += 1;
                dst.push_valid_row();
            } else {
                push_null_to_vector(dst)?;
            }
            Ok(())
        }
        SchemaNodeKind::Struct => {
            if node.leaf_lo >= node.leaf_hi {
                if let ColumnData::Struct { len, .. } = &mut dst.data {
                    *len += 1;
                    dst.push_valid_row();
                }
                return Ok(());
            }
            let d = streams[node.leaf_lo - base_leaf].peek_def()?;
            if d < node.def_level {
                advance_subtree_null(
                    streams,
                    base_leaf,
                    node.leaf_lo,
                    node.leaf_hi,
                    node.def_level,
                )?;
                push_null_to_vector(dst)?;
                return Ok(());
            }
            let ColumnData::Struct { fields, len } = &mut dst.data else {
                return Err(ParquetError::Corrupt("expected Struct ColumnVector"));
            };
            if fields.len() != node.children.len() {
                return Err(ParquetError::Corrupt("Struct field count mismatch"));
            }
            for (&cidx, (_, child_vec)) in node.children.iter().zip(fields.iter_mut()) {
                assemble_node(tree, cidx, base_leaf, streams, child_vec, depth + 1)?;
            }
            *len += 1;
            dst.push_valid_row();
            Ok(())
        }
        SchemaNodeKind::List | SchemaNodeKind::Repeated | SchemaNodeKind::Map => {
            if node.leaf_lo >= node.leaf_hi {
                if let ColumnData::List { offsets, .. } = &mut dst.data {
                    let cur = *offsets.last().unwrap_or(&0);
                    offsets.push(cur);
                    dst.push_valid_row();
                }
                return Ok(());
            }
            let d = streams[node.leaf_lo - base_leaf].peek_def()?;
            if matches!(node.kind, SchemaNodeKind::List | SchemaNodeKind::Map) && d < node.def_level
            {
                advance_subtree_null(
                    streams,
                    base_leaf,
                    node.leaf_lo,
                    node.leaf_hi,
                    node.def_level,
                )?;
                push_null_to_vector(dst)?;
                return Ok(());
            }
            if d < node.inner_def {
                advance_subtree_null(
                    streams,
                    base_leaf,
                    node.leaf_lo,
                    node.leaf_hi,
                    node.inner_def,
                )?;
                let ColumnData::List { offsets, .. } = &mut dst.data else {
                    return Err(ParquetError::Corrupt("expected List ColumnVector"));
                };
                let cur = *offsets.last().unwrap_or(&0);
                offsets.push(cur);
                dst.push_valid_row();
                return Ok(());
            }
            let ColumnData::List { offsets, values } = &mut dst.data else {
                return Err(ParquetError::Corrupt("expected List ColumnVector"));
            };
            loop {
                if node.kind == SchemaNodeKind::Map {
                    let ColumnData::Struct { fields, len } = &mut values.data else {
                        return Err(ParquetError::Corrupt(
                            "expected Map entry Struct ColumnVector",
                        ));
                    };
                    if fields.len() != node.children.len() {
                        return Err(ParquetError::Corrupt("Map entry field count mismatch"));
                    }
                    for (&cidx, (_, child_vec)) in node.children.iter().zip(fields.iter_mut()) {
                        assemble_node(tree, cidx, base_leaf, streams, child_vec, depth + 1)?;
                    }
                    *len += 1;
                    values.push_valid_row();
                } else {
                    assemble_node(
                        tree,
                        node.children[0],
                        base_leaf,
                        streams,
                        values,
                        depth + 1,
                    )?;
                }
                if !repeated_group_continues(
                    streams,
                    base_leaf,
                    node.leaf_lo,
                    node.leaf_hi,
                    node.inner_rep,
                )? {
                    break;
                }
            }
            let next_off = u32::try_from(values.len())
                .map_err(|_| ParquetError::Corrupt("List element offset exceeds u32::MAX"))?;
            offsets.push(next_off);
            dst.push_valid_row();
            Ok(())
        }
    }
}
