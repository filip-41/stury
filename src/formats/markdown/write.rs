//! Streaming CommonMark / GFM serializer implementing [`crate::model::write::FormatWriter`] and
//! (with `__columnar`) [`crate::model::write::FormatBatchWriter`] (`#![forbid(unsafe_code)]`,
//! `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;

use crate::host::ByteWrite;
#[cfg(feature = "__columnar")]
use crate::model::facts::FactMask;
use crate::model::facts::{FactKind, FactStyle, TreeFacts};
use crate::model::format::FormatId;
#[cfg(not(feature = "__columnar"))]
use crate::model::write::write_quoted_escaped_str;
use crate::model::write::{
    FormatWriter, WriteError, WriteOptions, WriteReport, decode_tape_str_bytes,
    encode_base64_std_sink, finish_report, present_facts, validate_indent, write_f64_display_bytes,
    write_single_doc, write_tape_num_bool, write_tape_temporal,
};
use crate::model::{DEFAULT_MAX_DEPTH, NodeKind, NodeRole, TreeTape, node_flags};

use super::inline::BacktickLastPos;

#[cfg(feature = "__columnar")]
use crate::model::columnar::{ColumnData, LogicalType, ScalarValue, VectorBatch};
#[cfg(feature = "__columnar")]
use crate::model::write::{
    BatchColLayout, FormatBatchWriter, format_scalar_json, scalar_to_tape, write_i64_bytes,
    write_u64_bytes,
};

/// Options controlling [`MarkdownWriter`] serialization.
#[derive(Debug, Clone)]
pub struct MarkdownWriteOptions {
    /// Base streaming writer options (`sort_keys`, `facts_policy`, etc.).
    pub base: WriteOptions,
    /// Honor [`FactStyle`] hints in [`TreeFacts`] (ATX vs Setext, `` ``` `` vs `~~~` vs indented,
    /// tight vs loose lists, `*` vs `_` emphasis).
    pub preserve_styles: bool,
    /// Optional maximum line width for wrapping paragraph prose at word boundaries (never breaks
    /// code fences, tables, headings, links, or raw HTML).
    pub max_width: Option<usize>,
}

impl Default for MarkdownWriteOptions {
    fn default() -> Self {
        Self {
            base: WriteOptions::default(),
            preserve_styles: true,
            max_width: None,
        }
    }
}

/// Streaming CommonMark / GFM serializer targeting any [`ByteWrite`].
#[derive(Debug, Clone)]
pub struct MarkdownWriter {
    opts: MarkdownWriteOptions,
    bytes_written: u64,
}

impl MarkdownWriter {
    /// Creates a new [`MarkdownWriter`] with the given [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        validate_indent(&opts)?;
        Ok(Self {
            opts: MarkdownWriteOptions {
                base: opts,
                preserve_styles: true,
                max_width: None,
            },
            bytes_written: 0,
        })
    }

    /// Creates a new [`MarkdownWriter`] with explicit [`MarkdownWriteOptions`].
    pub fn with_options(opts: MarkdownWriteOptions) -> Result<Self, WriteError> {
        validate_indent(&opts.base)?;
        Ok(Self {
            opts,
            bytes_written: 0,
        })
    }
}

/// Serializes `tape` (with optional [`TreeFacts`]) as Markdown bytes into a newly allocated [`Vec`].
pub fn write_markdown(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    opts: &WriteOptions,
) -> Result<Vec<u8>, WriteError> {
    let mut out = Vec::with_capacity(tape.src().len().max(64));
    write_single_doc(MarkdownWriter::new(opts.clone())?, tape, facts, &mut out)?;
    Ok(out)
}

/// Serializes the subtree rooted at node index `idx` in `tape` (with optional [`TreeFacts`]) as
/// Markdown directly into `out`.
pub fn write_markdown_at(
    tape: &TreeTape<'_>,
    idx: usize,
    facts: Option<&TreeFacts>,
    opts: &MarkdownWriteOptions,
    out: &mut dyn ByteWrite,
) -> Result<WriteReport, WriteError> {
    validate_indent(&opts.base)?;
    let present = present_facts(tape, facts);
    let dropped = present - FormatId::Markdown.caps().native_facts;
    let nodes = tape.nodes();
    let mut buf = String::with_capacity(tape.src().len().clamp(64, 64 * 1024));
    match nodes.get(idx).and_then(|n| n.kind()) {
        Some(NodeKind::Document | NodeKind::Element | NodeKind::Text | NodeKind::Comment) => {
            let mut ctx = MarkupSerializer {
                tape,
                facts: if opts.preserve_styles { facts } else { None },
                out: &mut buf,
                writer: out,
                bytes_written: 0,
                io_err: None,
                max_depth: DEFAULT_MAX_DEPTH,
                max_width: opts.max_width,
                prefix_stack: Vec::new(),
            };
            ctx.emit_root(idx);
            if let Some(e) = ctx.io_err {
                return Err(e);
            }
            ctx.flush();
            if let Some(e) = ctx.io_err {
                return Err(e);
            }
            Ok(WriteReport {
                bytes_written: ctx.bytes_written,
                dropped_facts: dropped,
            })
        }
        Some(NodeKind::Array | NodeKind::Object) => {
            render_structured_table(tape, idx, opts.base.sort_keys, &mut buf);
            let bytes = buf.as_bytes();
            out.write_all(bytes).map_err(WriteError::Io)?;
            Ok(WriteReport {
                bytes_written: bytes.len() as u64,
                dropped_facts: dropped,
            })
        }
        Some(_) => {
            scalar_node_to_string(tape, idx, &mut buf);
            if !buf.is_empty() && !buf.ends_with('\n') {
                buf.push('\n');
            }
            let bytes = buf.as_bytes();
            out.write_all(bytes).map_err(WriteError::Io)?;
            Ok(WriteReport {
                bytes_written: bytes.len() as u64,
                dropped_facts: dropped,
            })
        }
        None => Ok(WriteReport {
            bytes_written: 0,
            dropped_facts: dropped,
        }),
    }
}

/// Serializes multiple matched `TreeTape` node handles (e.g. from CSS/XPath queries) as Markdown:
/// 1. Deduplicates ancestor-subsumed matches in strict document order (suppressing any match whose
///    subtree interval lies inside an already-emitted match).
/// 2. Reconstructs and prepends the enclosing `<thead>` + GFM alignment separator row when emitting
///    standalone `<tr>` matches so extracted rows remain valid GFM tables without duplicating header
///    rows.
pub fn write_markdown_matches(
    tape: &TreeTape<'_>,
    handles: &[u32],
    facts: Option<&TreeFacts>,
    opts: &MarkdownWriteOptions,
    out: &mut dyn ByteWrite,
) -> Result<WriteReport, WriteError> {
    write_markdown_matches_counted(tape, handles, facts, opts, out).map(|(rep, _)| rep)
}

/// Variant of [`write_markdown_matches`] that also returns the number of deduplicated non-empty
/// matched nodes emitted.
pub fn write_markdown_matches_counted(
    tape: &TreeTape<'_>,
    handles: &[u32],
    facts: Option<&TreeFacts>,
    opts: &MarkdownWriteOptions,
    out: &mut dyn ByteWrite,
) -> Result<(WriteReport, usize), WriteError> {
    validate_indent(&opts.base)?;
    let present = present_facts(tape, facts);
    let dropped = present - FormatId::Markdown.caps().native_facts;
    let nodes = tape.nodes();

    // Sort in document order and deduplicate ancestor-subsumed matches.
    let mut sorted: Vec<usize> = handles
        .iter()
        .map(|&h| h as usize)
        .filter(|&i| i < nodes.len())
        .collect();
    sorted.sort_unstable();
    let mut kept: Vec<usize> = Vec::with_capacity(sorted.len());
    let mut covered_end: usize = 0;
    for idx in sorted {
        if !kept.is_empty() && idx < covered_end {
            continue;
        }
        let end = tape
            .next_sibling(idx)
            .max(idx.saturating_add(1))
            .min(nodes.len());
        kept.push(idx);
        covered_end = end;
    }

    if kept.is_empty() {
        return Ok((
            WriteReport {
                bytes_written: 0,
                dropped_facts: dropped,
            },
            0,
        ));
    }

    let elem_tag = |idx: usize| -> &[u8] {
        nodes
            .get(idx + 1)
            .and_then(|&tn| tape.raw_bytes(tn))
            .unwrap_or(b"")
    };
    let is_tr = |idx: usize| {
        nodes[idx].kind() == Some(NodeKind::Element) && elem_tag(idx).eq_ignore_ascii_case(b"tr")
    };
    let is_inline_match = |idx: usize| {
        nodes[idx].kind() == Some(NodeKind::Element)
            && tag_is_any(
                elem_tag(idx),
                &[
                    b"a", b"img", b"code", b"em", b"i", b"strong", b"b", b"del", b"s", b"sup",
                    b"br",
                ],
            )
    };

    // Single two-pointer sweep over sorted `kept` instead of a full-tape BTreeMap.
    let tr_tables: Vec<Option<usize>> = if kept.iter().any(|&i| is_tr(i)) {
        let mut tables = alloc::vec![None; kept.len()];
        let mut table_stack: Vec<(usize, usize)> = Vec::new();
        let mut k_ptr = 0usize;
        let mut i = 0usize;
        while i < nodes.len() && k_ptr < kept.len() {
            while let Some(&(_, end)) = table_stack.last() {
                if i >= end {
                    table_stack.pop();
                } else {
                    break;
                }
            }
            if nodes[i].kind() == Some(NodeKind::Element)
                && elem_tag(i).eq_ignore_ascii_case(b"table")
            {
                let tbl_end = tape
                    .next_sibling(i)
                    .max(i.saturating_add(1))
                    .min(nodes.len());
                table_stack.push((i, tbl_end));
            }
            if kept[k_ptr] == i {
                if is_tr(i)
                    && let Some(&(tbl_idx, _)) = table_stack.last()
                {
                    tables[k_ptr] = Some(tbl_idx);
                }
                k_ptr += 1;
            }
            i += 1;
        }
        tables
    } else {
        Vec::new()
    };

    let mut buf = String::with_capacity(tape.src().len().clamp(64, 64 * 1024));
    let mut ctx = MarkupSerializer {
        tape,
        facts: if opts.preserve_styles { facts } else { None },
        out: &mut buf,
        writer: out,
        bytes_written: 0,
        io_err: None,
        max_depth: DEFAULT_MAX_DEPTH,
        max_width: opts.max_width,
        prefix_stack: Vec::new(),
    };

    let mut cell_scratch = String::new();
    let mut row_cells: Vec<String> = Vec::new();
    let mut inline_buf = String::new();
    // (tbl_idx, header_tr_idx, ncols)
    let mut active_table: Option<(usize, Option<usize>, usize)> = None;
    let mut emitted_any = false;
    let mut matches_written = 0usize;

    for (k_idx, &idx) in kept.iter().enumerate() {
        if is_tr(idx)
            && let Some(tbl_idx) = tr_tables.get(k_idx).copied().flatten()
            && let Some(rv) = ctx.elem_view(idx)
        {
            let (_, header_tr_idx, ncols) = match active_table {
                Some(entry) if entry.0 == tbl_idx => entry,
                _ => {
                    if emitted_any {
                        ctx.write_line_sep();
                    }
                    let hdr_info = ctx
                        .elem_view(tbl_idx)
                        .and_then(|tv| emit_table_header_for_row(&mut ctx, tv, &mut cell_scratch));
                    if hdr_info.is_some() {
                        emitted_any = true;
                    }
                    let entry = (tbl_idx, hdr_info.map(|h| h.0), hdr_info.map_or(0, |h| h.1));
                    active_table = Some(entry);
                    entry
                }
            };
            if header_tr_idx == Some(idx) {
                matches_written += 1;
                continue;
            }
            row_cells.clear();
            ctx.collect_row_cells(rv, 1, &mut cell_scratch, &mut row_cells);
            let width = ncols.max(row_cells.len());
            ctx.write_pipe_row(&row_cells, width);
            emitted_any = true;
            matches_written += 1;
            ctx.maybe_flush();
            continue;
        }

        let before_len = ctx.out.len();
        let before_bw = ctx.bytes_written;
        active_table = None;
        if emitted_any {
            ctx.out.push('\n');
        }
        let after_sep_len = ctx.out.len();
        let after_sep_bw = ctx.bytes_written;

        if is_inline_match(idx) {
            let end = tape
                .next_sibling(idx)
                .max(idx.saturating_add(1))
                .min(nodes.len());
            inline_buf.clear();
            ctx.render_inlines_into(idx, end, 0, false, &mut inline_buf);
            if !inline_buf.is_empty() {
                ctx.out.push_str(&inline_buf);
                if !inline_buf.ends_with('\n') {
                    ctx.write_line_sep();
                }
            }
        } else {
            match nodes[idx].kind() {
                Some(
                    NodeKind::Document | NodeKind::Element | NodeKind::Text | NodeKind::Comment,
                ) => {
                    ctx.emit_root(idx);
                }
                Some(NodeKind::Array | NodeKind::Object) => {
                    render_structured_table(tape, idx, opts.base.sort_keys, ctx.out);
                }
                Some(_) => {
                    inline_buf.clear();
                    scalar_node_to_string(tape, idx, &mut inline_buf);
                    if !inline_buf.is_empty() {
                        ctx.out.push_str(&inline_buf);
                        if !inline_buf.ends_with('\n') {
                            ctx.write_line_sep();
                        }
                    }
                }
                None => {}
            }
        }

        if ctx.out.len() == after_sep_len && ctx.bytes_written == after_sep_bw {
            if ctx.bytes_written == before_bw {
                ctx.out.truncate(before_len);
            }
        } else {
            emitted_any = true;
            matches_written += 1;
            ctx.maybe_flush();
        }
    }

    if let Some(e) = ctx.io_err {
        return Err(e);
    }
    ctx.flush();
    if let Some(e) = ctx.io_err {
        return Err(e);
    }
    Ok((
        WriteReport {
            bytes_written: ctx.bytes_written,
            dropped_facts: dropped,
        },
        matches_written,
    ))
}

/// Emits the header + GFM alignment separator row for `tv` when present, returning
/// `Some((header_tr_idx, ncols))`.
fn emit_table_header_for_row(
    ctx: &mut MarkupSerializer<'_, '_>,
    tv: ElemView<'_>,
    scratch: &mut String,
) -> Option<(usize, usize)> {
    let mut header: Vec<(String, &'static str)> = Vec::new();
    let mut header_tr_idx: Option<usize> = None;
    let mut cur = tv.children_start;
    while cur < tv.end {
        if let Some(sv) = ctx.elem_view(cur) {
            if sv.tag.eq_ignore_ascii_case(b"thead") {
                let mut rc = sv.children_start;
                while rc < sv.end {
                    if let Some(rv) = ctx.elem_view(rc)
                        && rv.tag.eq_ignore_ascii_case(b"tr")
                    {
                        ctx.collect_header_cells(rv, 1, scratch, &mut header);
                        header_tr_idx = Some(rc);
                        break;
                    }
                    rc = ctx.next_child(rc);
                }
                break;
            } else if sv.tag.eq_ignore_ascii_case(b"tr") {
                let mut row = Vec::new();
                let has_th = ctx.collect_header_cells_check_th(sv, 1, scratch, &mut row);
                if has_th {
                    header = row;
                    header_tr_idx = Some(cur);
                    break;
                }
            }
        }
        cur = ctx.next_child(cur);
    }
    if header.is_empty() {
        return None;
    }
    ctx.write_pipe_header(&header);
    Some((header_tr_idx?, header.len()))
}

impl FormatWriter for MarkdownWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Markdown
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let rep = write_markdown_at(tape, 0, facts, &self.opts, out)?;
        self.bytes_written += rep.bytes_written;
        Ok(rep)
    }

    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let tape = scalar_to_tape(value, false)?;
        self.write_tree(&tape, None, out)
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        finish_report(out, self.bytes_written)
    }
}

/// Streaming GFM pipe-table writer implementing [`FormatBatchWriter`] over [`VectorBatch`]es.
#[cfg(feature = "__columnar")]
#[derive(Debug, Clone)]
pub struct MarkdownBatchWriter {
    opts: WriteOptions,
    cols: BatchColLayout,
    header_written: bool,
    bytes_written: u64,
}

#[cfg(feature = "__columnar")]
impl MarkdownBatchWriter {
    /// Creates a new [`MarkdownBatchWriter`] with the given [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        validate_indent(&opts)?;
        Ok(Self {
            opts,
            cols: BatchColLayout::default(),
            header_written: false,
            bytes_written: 0,
        })
    }

    fn write_str(&mut self, s: &str, out: &mut dyn ByteWrite) -> Result<(), WriteError> {
        let b = s.as_bytes();
        out.write_all(b).map_err(WriteError::Io)?;
        self.bytes_written += b.len() as u64;
        Ok(())
    }

    fn write_header_if_needed(&mut self, out: &mut dyn ByteWrite) -> Result<(), WriteError> {
        if self.header_written || !self.opts.write_header || self.cols.order.is_empty() {
            return Ok(());
        }
        let mut hdr = String::new();
        hdr.push('|');
        for &ci in &self.cols.order {
            hdr.push(' ');
            push_escaped_cell_inner(&mut hdr, &self.cols.names[ci], true);
            hdr.push_str(" |");
        }
        hdr.push('\n');
        hdr.push('|');
        for _ in &self.cols.order {
            hdr.push_str(" --- |");
        }
        hdr.push('\n');
        self.header_written = true;
        self.write_str(&hdr, out)
    }
}

#[cfg(feature = "__columnar")]
impl FormatBatchWriter for MarkdownBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Markdown
    }

    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        self.cols.ensure_validated(
            column_names,
            column_names.len().max(schema.len()),
            self.opts.sort_keys,
            |_| Ok(()),
        )?;
        self.write_header_if_needed(out)
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        let ncols = batch.columns.len();
        self.cols
            .ensure_validated(&[], ncols, self.opts.sort_keys, |_| Ok(()))?;
        if self.cols.order.is_empty() {
            return Ok(());
        }
        self.write_header_if_needed(out)?;
        let mut buf = String::with_capacity(
            batch
                .len()
                .saturating_mul(self.cols.order.len().saturating_mul(8))
                .min(32 * 1024),
        );
        let mut scratch = Vec::with_capacity(32);
        let sel = batch.sel.as_deref();
        for row in 0..batch.len() {
            let phys = sel.map_or(row, |s| s[row] as usize);
            buf.push('|');
            for &ci in &self.cols.order {
                buf.push(' ');
                if let Some(col) = batch.columns.get(ci)
                    && col.is_valid(phys)
                {
                    match (&col.logical_type, &col.data) {
                        (LogicalType::Int32, ColumnData::FlatI32(v)) => {
                            scratch.clear();
                            write_i64_bytes(i64::from(v[phys]), &mut scratch);
                            if let Ok(s) = core::str::from_utf8(&scratch) {
                                buf.push_str(s);
                            }
                        }
                        (LogicalType::Int64, ColumnData::FlatI64(v)) => {
                            scratch.clear();
                            write_i64_bytes(v[phys], &mut scratch);
                            if let Ok(s) = core::str::from_utf8(&scratch) {
                                buf.push_str(s);
                            }
                        }
                        (LogicalType::UInt64, ColumnData::FlatU64(v)) => {
                            scratch.clear();
                            write_u64_bytes(v[phys], &mut scratch);
                            if let Ok(s) = core::str::from_utf8(&scratch) {
                                buf.push_str(s);
                            }
                        }
                        (LogicalType::Float64, ColumnData::FlatF64(v)) => {
                            scratch.clear();
                            write_f64_display_bytes(v[phys], &mut scratch);
                            if let Ok(s) = core::str::from_utf8(&scratch) {
                                buf.push_str(s);
                            }
                        }
                        (LogicalType::Bool, ColumnData::FlatBool(bits)) => {
                            buf.push_str(if bits[phys] != 0 { "true" } else { "false" });
                        }
                        (LogicalType::Utf8, ColumnData::StringView { views, buffers }) => {
                            let bytes = views[phys].as_bytes(buffers.as_slice());
                            if let Ok(s) = core::str::from_utf8(bytes) {
                                push_escaped_cell_inner(&mut buf, s, true);
                            }
                        }
                        _ => {
                            let val = col.slice_row_typed_scalar(phys);
                            push_scalar_data_cell(&mut buf, &val, &mut scratch);
                        }
                    }
                }
                buf.push_str(" |");
            }
            buf.push('\n');
            if buf.len() >= 32 * 1024 {
                self.write_str(&buf, out)?;
                buf.clear();
            }
        }
        if !buf.is_empty() {
            self.write_str(&buf, out)?;
        }
        Ok(())
    }

    fn finish(&mut self, _out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        Ok(WriteReport {
            bytes_written: self.bytes_written,
            dropped_facts: FactMask::NONE,
        })
    }
}

const FLUSH_THRESHOLD: usize = 32 * 1024;

struct MarkupSerializer<'a, 'w> {
    tape: &'a TreeTape<'a>,
    facts: Option<&'a TreeFacts>,
    out: &'a mut String,
    writer: &'w mut dyn ByteWrite,
    bytes_written: u64,
    io_err: Option<WriteError>,
    max_depth: usize,
    max_width: Option<usize>,
    /// Active line prefixes for blockquotes/lists/footnotes as `(cont_prefix, pending_first_prefix)`
    /// so nested lists and blockquotes stream in `O(depth)` memory with zero nested serializers.
    prefix_stack: Vec<(String, Option<String>)>,
}

#[derive(Clone, Copy)]
struct ElemView<'a> {
    tag: &'a [u8],
    attrs_start: usize,
    attrs_end: usize,
    children_start: usize,
    end: usize,
}

impl<'a> MarkupSerializer<'a, '_> {
    #[inline]
    fn maybe_flush(&mut self) {
        if self.out.len() >= FLUSH_THRESHOLD {
            self.flush();
        }
    }

    fn flush(&mut self) {
        if self.io_err.is_some() || self.out.is_empty() {
            return;
        }
        let b = self.out.as_bytes();
        match self.writer.write_all(b) {
            Ok(()) => self.bytes_written += b.len() as u64,
            Err(e) => self.io_err = Some(WriteError::Io(e)),
        }
        self.out.clear();
    }

    fn style_of(&self, idx: usize) -> Option<FactStyle> {
        let f = self.facts?;
        let ni = u32::try_from(idx).ok()?;
        for e in f.facts_for(ni) {
            if let FactKind::Style(st) = e.kind {
                return Some(st);
            }
        }
        None
    }

    fn elem_view(&self, idx: usize) -> Option<ElemView<'a>> {
        let nodes = self.tape.nodes();
        let n = *nodes.get(idx)?;
        if n.kind() != Some(NodeKind::Element) {
            return None;
        }
        let end = idx.saturating_add(n.n().max(1) as usize).min(nodes.len());
        let attr_count = (n.lo() & 0xFFFF) as usize;
        let tag_idx = idx + 1;
        let tag_node = *nodes.get(tag_idx)?;
        let tag = self.tape.raw_bytes(tag_node).unwrap_or(&[]);
        let attrs_start = tag_idx + 1;
        let mut cursor = attrs_start;
        for _ in 0..attr_count {
            if cursor + 1 >= end {
                break;
            }
            let kn = nodes[cursor];
            let vn = nodes[cursor + 1];
            if kn.role() == Some(NodeRole::Key) && vn.kind() == Some(NodeKind::Attr) {
                cursor += 2;
            } else {
                break;
            }
        }
        Some(ElemView {
            tag,
            attrs_start,
            attrs_end: cursor,
            children_start: cursor,
            end,
        })
    }

    #[inline]
    fn attr_get(&self, ev: ElemView<'a>, name: &[u8]) -> Option<&'a [u8]> {
        let nodes = self.tape.nodes();
        let mut cur = ev.attrs_start;
        while cur + 1 < ev.attrs_end {
            let kn = nodes[cur];
            let vn = nodes[cur + 1];
            if self
                .tape
                .raw_bytes(kn)
                .is_some_and(|k| k.eq_ignore_ascii_case(name))
            {
                return Some(self.tape.raw_bytes(vn).unwrap_or(&[]));
            }
            cur += 2;
        }
        None
    }

    #[inline]
    fn align_sep(&self, ev: ElemView<'a>) -> &'static str {
        match self.attr_get(ev, b"align") {
            Some(b"left") => ":---",
            Some(b"center") => ":---:",
            Some(b"right") => "---:",
            _ => "---",
        }
    }

    #[inline]
    fn next_child(&self, idx: usize) -> usize {
        let nodes = self.tape.nodes();
        let n = nodes[idx];
        if n.is_container() {
            idx.saturating_add(n.n().max(1) as usize).min(nodes.len())
        } else {
            idx + 1
        }
    }

    fn write_prefix(&mut self) {
        for (cont, pending) in &mut self.prefix_stack {
            if let Some(first) = pending.take() {
                self.out.push_str(&first);
            } else {
                self.out.push_str(cont);
            }
        }
    }

    fn active_prefix_width(&self) -> usize {
        self.prefix_stack
            .iter()
            .map(|(cont, _)| cont.chars().count())
            .sum()
    }

    fn write_line_sep(&mut self) {
        self.out.push('\n');
        self.maybe_flush();
    }

    fn emit_blank_sep(&mut self, flush: bool) {
        if self.prefix_stack.is_empty() {
            self.out.push('\n');
        } else {
            // Trim trailing spaces on bare blockquote/list markers (`> ` -> `>`, `  ` -> ``).
            let mut full = String::new();
            for (cont, _) in &self.prefix_stack {
                full.push_str(cont);
            }
            self.out.push_str(full.trim_end_matches(' '));
            self.out.push('\n');
        }
        if flush {
            self.maybe_flush();
        }
    }

    fn emit_root(&mut self, idx: usize) {
        let nodes = self.tape.nodes();
        let Some(&n) = nodes.get(idx) else {
            return;
        };
        match n.kind() {
            Some(NodeKind::Document) => {
                let end = idx.saturating_add(n.n().max(1) as usize).min(nodes.len());
                self.emit_blocks_range(idx + 1, end, 0, false);
            }
            Some(NodeKind::Element | NodeKind::Text | NodeKind::Comment) => {
                let _ = self.emit_block(idx, 0, false);
            }
            _ => {}
        }
    }

    fn is_ws_text(&self, idx: usize) -> bool {
        let nodes = self.tape.nodes();
        nodes[idx].kind() == Some(NodeKind::Text)
            && (nodes[idx].flags() & node_flags::IS_RAW_HTML) == 0
            && self
                .tape
                .raw_bytes(nodes[idx])
                .is_none_or(|b| b.iter().all(|c| c.is_ascii_whitespace()))
    }

    fn emit_blocks_range(&mut self, start: usize, end: usize, depth: usize, tight_list_item: bool) {
        if depth > self.max_depth || self.io_err.is_some() {
            return;
        }
        let nodes = self.tape.nodes();
        let mut cur = start;
        let mut emitted_any = false;
        let mut prev_was_list = false;
        while cur < end && self.io_err.is_none() {
            let kind = nodes[cur].kind();
            if matches!(kind, Some(NodeKind::Doctype | NodeKind::Pi)) || self.is_ws_text(cur) {
                cur = self.next_child(cur);
                continue;
            }
            let cur_is_list = kind == Some(NodeKind::Element)
                && self
                    .elem_view(cur)
                    .is_some_and(|ev| tag_is_any(ev.tag, &[b"ul", b"ol"]));
            let before = self.out.len();
            let before_bw = self.bytes_written;
            if emitted_any && !(tight_list_item && cur_is_list) {
                self.emit_blank_sep(false);
            }
            let wrote = self.emit_block(cur, depth, prev_was_list);
            if !wrote && emitted_any && self.bytes_written == before_bw {
                self.out.truncate(before);
            } else if wrote {
                emitted_any = true;
                prev_was_list = cur_is_list;
                self.maybe_flush();
            }
            cur = self.next_child(cur);
        }
    }

    /// Emits a block node directly into `self.out` (streaming flush). Returns `true` if any
    /// non-empty output was emitted.
    fn emit_block(&mut self, idx: usize, depth: usize, prev_was_list: bool) -> bool {
        if depth > self.max_depth || self.io_err.is_some() {
            return false;
        }
        let nodes = self.tape.nodes();
        let n = nodes[idx];
        match n.kind() {
            Some(NodeKind::Comment) => {
                let raw = self.tape.raw_bytes(n).unwrap_or(&[]);
                let text = core::str::from_utf8(raw).unwrap_or("");
                let clean = sanitize_md_comment(text);
                self.write_prefixed_lines(&alloc::format!("<!--{clean}-->"));
                true
            }
            Some(NodeKind::Text) => {
                let raw = self.tape.raw_bytes(n).unwrap_or(&[]);
                let text = core::str::from_utf8(raw).unwrap_or("");
                if (n.flags() & node_flags::IS_RAW_HTML) != 0 {
                    let body = text.strip_suffix('\n').unwrap_or(text);
                    if body.is_empty() {
                        return false;
                    }
                    self.write_prefixed_lines(body);
                    return true;
                }
                let trimmed = text.trim();
                if trimmed.is_empty() {
                    return false;
                }
                let mut escaped = String::with_capacity(trimmed.len());
                push_escaped_md_text(
                    &mut escaped,
                    trimmed,
                    EscapeCtx {
                        in_link_label: false,
                        at_line_start: true,
                        has_later_link_close: false,
                    },
                );
                self.write_prefixed_lines(&escaped);
                true
            }
            Some(NodeKind::Element) => {
                let Some(ev) = self.elem_view(idx) else {
                    return false;
                };
                if ev.tag.eq_ignore_ascii_case(b"frontmatter") {
                    let lang = self.attr_get(ev, b"lang").unwrap_or(b"yaml");
                    let body = self.collect_raw_text(ev.children_start, ev.end);
                    let primary = match lang {
                        b"toml" => "+++",
                        b"json" => ";;;",
                        _ => "---",
                    };
                    let has_collision = |d: &str| {
                        body.lines().any(|l| {
                            let t = l.trim_end_matches([' ', '\t']);
                            t == d || (d == "---" && t == "...")
                        })
                    };
                    if !has_collision(primary) {
                        self.write_prefix();
                        self.out.push_str(primary);
                        self.write_line_sep();
                        if !body.is_empty() {
                            self.write_prefixed_lines(body.strip_suffix('\n').unwrap_or(&body));
                        }
                        self.write_prefix();
                        self.out.push_str(primary);
                        self.write_line_sep();
                    } else if lang == b"json" && !has_collision("---") {
                        self.write_prefix();
                        self.out.push_str("---json");
                        self.write_line_sep();
                        if !body.is_empty() {
                            self.write_prefixed_lines(body.strip_suffix('\n').unwrap_or(&body));
                        }
                        self.write_prefix();
                        self.out.push_str("---");
                        self.write_line_sep();
                    } else {
                        // Never silently drop `<frontmatter>`; emit as safe HTML comment.
                        let lang_s = core::str::from_utf8(lang).unwrap_or("yaml");
                        let clean = sanitize_md_comment(&body);
                        self.write_prefixed_lines(&alloc::format!(
                            "<!-- frontmatter({lang_s}):\n{clean}\n-->"
                        ));
                    }
                    true
                } else if ev.tag.len() == 2
                    && ev.tag[0].eq_ignore_ascii_case(&b'h')
                    && (b'1'..=b'6').contains(&ev.tag[1])
                {
                    let lvl = (ev.tag[1] - b'0') as usize;
                    let mut content = String::new();
                    self.render_inlines_into(
                        ev.children_start,
                        ev.end,
                        depth + 1,
                        false,
                        &mut content,
                    );
                    let content_trim = content.trim();
                    if self.style_of(idx) == Some(FactStyle::Setext)
                        && lvl <= 2
                        && !content_trim.is_empty()
                    {
                        let escaped_setext = escape_trimmed_block_start(content_trim);
                        let underline = if lvl == 1 { '=' } else { '-' };
                        let ulen = escaped_setext
                            .lines()
                            .map(|l| l.chars().count())
                            .max()
                            .unwrap_or(3)
                            .max(3);
                        self.write_prefixed_lines(&escaped_setext);
                        self.write_prefix();
                        for _ in 0..ulen {
                            self.out.push(underline);
                        }
                        self.write_line_sep();
                    } else {
                        self.write_prefix();
                        for _ in 0..lvl {
                            self.out.push('#');
                        }
                        if !content_trim.is_empty() {
                            self.out.push(' ');
                            if content_trim.contains('\n') {
                                for (li, seg) in content_trim.split('\n').enumerate() {
                                    if li > 0 {
                                        self.out.push(' ');
                                    }
                                    self.out.push_str(seg.trim());
                                }
                            } else {
                                self.out.push_str(content_trim);
                            }
                        }
                        self.write_line_sep();
                    }
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"p") {
                    let mut content = String::new();
                    self.render_inlines_into(
                        ev.children_start,
                        ev.end,
                        depth + 1,
                        false,
                        &mut content,
                    );
                    let trimmed = content.trim();
                    if trimmed.is_empty() {
                        return false;
                    }
                    let escaped = escape_trimmed_block_start(trimmed);
                    if let Some(mw) = self.max_width
                        && mw > 0
                    {
                        let avail = mw.saturating_sub(self.active_prefix_width()).max(1);
                        let wrapped = wrap_markdown_paragraph(&escaped, avail);
                        self.write_prefixed_lines(&wrapped);
                    } else {
                        self.write_prefixed_lines(&escaped);
                    }
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"hr") {
                    self.write_prefix();
                    self.out.push_str("---");
                    self.write_line_sep();
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"pre") {
                    self.emit_pre(idx, ev, prev_was_list);
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"blockquote") {
                    let callout = self
                        .attr_get(ev, b"data-callout")
                        .and_then(|b| core::str::from_utf8(b).ok())
                        .filter(|s| !s.is_empty());
                    self.prefix_stack.push((String::from("> "), None));
                    if let Some(kind) = callout {
                        self.write_prefix();
                        self.out.push_str("[!");
                        for ch in kind.chars() {
                            for uc in ch.to_uppercase() {
                                self.out.push(uc);
                            }
                        }
                        self.out.push(']');
                        self.write_line_sep();
                    }
                    self.emit_blocks_range(ev.children_start, ev.end, depth + 1, false);
                    self.prefix_stack.pop();
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"ul") {
                    self.emit_list(idx, ev, false, depth + 1);
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"ol") {
                    self.emit_list(idx, ev, true, depth + 1);
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"table") {
                    self.emit_table(ev, depth + 1)
                } else if ev.tag.eq_ignore_ascii_case(b"div")
                    && let Some(label_b) = self.attr_get(ev, b"data-footnote-def")
                    && let Ok(label) = core::str::from_utf8(label_b)
                    && !label.is_empty()
                {
                    let first = alloc::format!("[^{label}]: ");
                    self.prefix_stack.push((String::from("    "), Some(first)));
                    if self.has_block_child(ev.children_start, ev.end) {
                        self.emit_blocks_range(ev.children_start, ev.end, depth + 1, false);
                    } else {
                        let mut inner = String::new();
                        self.render_inlines_into(
                            ev.children_start,
                            ev.end,
                            depth + 1,
                            false,
                            &mut inner,
                        );
                        let trimmed = inner.trim();
                        if !trimmed.is_empty() {
                            let escaped = escape_trimmed_block_start(trimmed);
                            self.write_prefixed_lines(&escaped);
                        }
                    }
                    if self.prefix_stack.last().is_some_and(|(_, p)| p.is_some()) {
                        self.write_prefix();
                        self.write_line_sep();
                    }
                    self.prefix_stack.pop();
                    true
                } else if tag_is_any(ev.tag, &[b"script", b"style", b"head", b"title"]) {
                    false
                } else if tag_is_any(
                    ev.tag,
                    &[
                        b"html",
                        b"body",
                        b"main",
                        b"article",
                        b"section",
                        b"div",
                        b"header",
                        b"footer",
                        b"nav",
                        b"aside",
                        b"figure",
                        b"figcaption",
                        b"span",
                    ],
                ) || self.has_block_child(ev.children_start, ev.end)
                {
                    let before = self.out.len();
                    let bw = self.bytes_written;
                    self.emit_blocks_range(ev.children_start, ev.end, depth + 1, false);
                    self.out.len() != before || self.bytes_written != bw
                } else {
                    let mut content = String::new();
                    self.render_inlines_into(
                        ev.children_start,
                        ev.end,
                        depth + 1,
                        false,
                        &mut content,
                    );
                    let trimmed = content.trim();
                    if trimmed.is_empty() {
                        return false;
                    }
                    let escaped = escape_trimmed_block_start(trimmed);
                    self.write_prefixed_lines(&escaped);
                    true
                }
            }
            _ => false,
        }
    }

    fn write_prefixed_lines(&mut self, text: &str) {
        for line in text.split('\n') {
            if line.is_empty() {
                if self.prefix_stack.iter().any(|(_, p)| p.is_some()) {
                    self.write_prefix();
                    self.write_line_sep();
                } else {
                    self.emit_blank_sep(true);
                }
            } else {
                self.write_prefix();
                self.out.push_str(line);
                self.write_line_sep();
            }
        }
    }

    fn emit_pre(&mut self, idx: usize, ev: ElemView<'a>, prev_was_list: bool) {
        let mut lang_raw = "";
        let mut extra_raw = "";
        let mut body = String::new();
        let mut cur = ev.children_start;
        while cur < ev.end {
            if let Some(cv) = self.elem_view(cur)
                && cv.tag.eq_ignore_ascii_case(b"code")
            {
                if let Some(dl) = self.attr_get(cv, b"data-lang")
                    && let Ok(s) = core::str::from_utf8(dl)
                    && !s.is_empty()
                {
                    lang_raw = s;
                } else if let Some(cls) = self.attr_get(cv, b"class")
                    && let Some(rest) = cls.strip_prefix(b"language-")
                {
                    lang_raw = core::str::from_utf8(rest).unwrap_or("");
                }
                if let Some(info) = self.attr_get(cv, b"data-info") {
                    extra_raw = core::str::from_utf8(info).unwrap_or("");
                }
                body = self.collect_raw_text(cv.children_start, cv.end);
                break;
            }
            cur = self.next_child(cur);
        }
        if body.is_empty() && cur >= ev.end {
            body = self.collect_raw_text(ev.children_start, ev.end);
        }
        // Guard fence info against embedded CR/LF so it cannot break out of the opening fence.
        let sanitize_info = |s: &str| -> String {
            if s.contains(['\r', '\n']) {
                s.replace(['\r', '\n'], " ")
            } else {
                String::from(s)
            }
        };
        let lang = sanitize_info(lang_raw);
        let extra = sanitize_info(extra_raw);
        let style = self.style_of(idx);
        if style == Some(FactStyle::IndentedCode)
            && !prev_was_list
            && lang.is_empty()
            && extra.is_empty()
            && !body.is_empty()
        {
            for line in body.strip_suffix('\n').unwrap_or(&body).split('\n') {
                self.write_prefix();
                self.out.push_str("    ");
                self.out.push_str(line);
                self.write_line_sep();
            }
            return;
        }
        let info_has_backtick = lang.contains('`') || extra.contains('`');
        let fence_ch = if style == Some(FactStyle::TildeFence) || info_has_backtick {
            '~'
        } else {
            '`'
        };
        let fence_len = max_run_len(&body, fence_ch as u8).max(2) + 1;
        self.write_prefix();
        for _ in 0..fence_len {
            self.out.push(fence_ch);
        }
        if !lang.is_empty() {
            self.out.push_str(&lang);
            if !extra.is_empty() {
                self.out.push(' ');
                self.out.push_str(&extra);
            }
        } else if !extra.is_empty() {
            self.out.push_str(&extra);
        }
        self.write_line_sep();
        if !body.is_empty() {
            for line in body.strip_suffix('\n').unwrap_or(&body).split('\n') {
                self.write_prefix();
                self.out.push_str(line);
                self.write_line_sep();
            }
        }
        self.write_prefix();
        for _ in 0..fence_len {
            self.out.push(fence_ch);
        }
        self.write_line_sep();
    }

    fn emit_list(&mut self, idx: usize, ev: ElemView<'a>, ordered: bool, depth: usize) {
        if depth > self.max_depth {
            return;
        }
        let loose = self.style_of(idx) == Some(FactStyle::LooseList);
        let mut num = if ordered {
            self.attr_get(ev, b"start")
                .and_then(|b| core::str::from_utf8(b).ok())
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(1)
        } else {
            1
        };
        let mut cur = ev.children_start;
        let mut first = true;
        while cur < ev.end && self.io_err.is_none() {
            let Some(lv) = self.elem_view(cur) else {
                cur = self.next_child(cur);
                continue;
            };
            if !lv.tag.eq_ignore_ascii_case(b"li") {
                cur = self.next_child(cur);
                continue;
            }
            if !first && loose {
                self.emit_blank_sep(true);
            }
            first = false;
            let prefix = if ordered {
                let p = alloc::format!("{num}. ");
                num = num.saturating_add(1);
                p
            } else {
                String::from("- ")
            };
            let indent = " ".repeat(prefix.len());
            let mut body_start = lv.children_start;
            let mut task_prefix = "";
            if body_start < lv.end
                && let Some(iv) = self.elem_view(body_start)
                && iv.tag.eq_ignore_ascii_case(b"input")
                && self.attr_get(iv, b"type") == Some(b"checkbox")
            {
                let is_checked = match self.attr_get(iv, b"checked") {
                    Some(v) => !v.eq_ignore_ascii_case(b"false"),
                    None => false,
                };
                task_prefix = if is_checked { "[x] " } else { "[ ] " };
                body_start = self.next_child(body_start);
            } else if let Some(dt) = self.attr_get(lv, b"data-task") {
                task_prefix = if dt.eq_ignore_ascii_case(b"checked") {
                    "[x] "
                } else {
                    "[ ] "
                };
            }
            let first_prefix = if task_prefix.is_empty() {
                prefix
            } else {
                let mut fp = prefix;
                fp.push_str(task_prefix);
                fp
            };
            self.prefix_stack.push((indent, Some(first_prefix)));
            if self.has_block_child(body_start, lv.end) {
                self.emit_blocks_range(body_start, lv.end, depth + 1, !loose);
            } else {
                let mut inner = String::new();
                self.render_inlines_into(body_start, lv.end, depth + 1, false, &mut inner);
                let trimmed = inner.trim_end_matches('\n');
                let mut lines = trimmed.split('\n');
                if let Some(first_line) = lines.next() {
                    let first_clean = first_line.trim_start();
                    if !first_clean.is_empty() || trimmed.contains('\n') {
                        let escaped_first = escape_trimmed_block_start(first_clean);
                        self.write_prefix();
                        self.out.push_str(&escaped_first);
                        self.write_line_sep();
                        for cont in lines {
                            if cont.is_empty() {
                                self.emit_blank_sep(true);
                            } else {
                                self.write_prefix();
                                self.out.push_str(cont);
                                self.write_line_sep();
                            }
                        }
                    }
                }
            }
            if self.prefix_stack.last().is_some_and(|(_, p)| p.is_some()) {
                self.write_prefix();
                self.write_line_sep();
            }
            self.prefix_stack.pop();
            cur = self.next_child(cur);
        }
    }

    fn collect_row_cells(
        &self,
        rv: ElemView<'a>,
        depth: usize,
        scratch: &mut String,
        out: &mut Vec<String>,
    ) {
        let mut cc = rv.children_start;
        while cc < rv.end {
            if let Some(cv) = self.elem_view(cc)
                && tag_is_any(cv.tag, &[b"td", b"th"])
            {
                scratch.clear();
                self.render_inlines_into(cv.children_start, cv.end, depth, false, scratch);
                out.push(String::from(scratch.trim()));
            }
            cc = self.next_child(cc);
        }
    }

    fn collect_header_cells(
        &self,
        rv: ElemView<'a>,
        depth: usize,
        scratch: &mut String,
        out: &mut Vec<(String, &'static str)>,
    ) {
        let _ = self.collect_header_cells_check_th(rv, depth, scratch, out);
    }

    fn collect_header_cells_check_th(
        &self,
        rv: ElemView<'a>,
        depth: usize,
        scratch: &mut String,
        out: &mut Vec<(String, &'static str)>,
    ) -> bool {
        let mut has_th = false;
        let mut cc = rv.children_start;
        while cc < rv.end {
            if let Some(cv) = self.elem_view(cc)
                && tag_is_any(cv.tag, &[b"th", b"td"])
            {
                if cv.tag.eq_ignore_ascii_case(b"th") {
                    has_th = true;
                }
                scratch.clear();
                self.render_inlines_into(cv.children_start, cv.end, depth, false, scratch);
                out.push((String::from(scratch.trim()), self.align_sep(cv)));
            }
            cc = self.next_child(cc);
        }
        has_th
    }

    fn write_pipe_header(&mut self, header: &[(String, &'static str)]) {
        self.write_prefix();
        self.out.push('|');
        for (h, _) in header {
            self.out.push(' ');
            push_escaped_cell_inner(self.out, h, false);
            self.out.push_str(" |");
        }
        self.write_line_sep();
        self.write_prefix();
        self.out.push('|');
        for (_, sep) in header {
            self.out.push(' ');
            self.out.push_str(sep);
            self.out.push_str(" |");
        }
        self.write_line_sep();
    }

    fn write_pipe_row(&mut self, row: &[String], ncols: usize) {
        self.write_prefix();
        self.out.push('|');
        for ci in 0..ncols {
            self.out.push(' ');
            if let Some(cell) = row.get(ci) {
                push_escaped_cell_inner(self.out, cell, false);
            }
            self.out.push_str(" |");
        }
        self.write_line_sep();
    }

    fn emit_table(&mut self, ev: ElemView<'a>, depth: usize) -> bool {
        let mut header: Vec<(String, &'static str)> = Vec::new();
        let mut body_rows: Vec<Vec<String>> = Vec::new();
        let mut scratch = String::new();
        let mut cur = ev.children_start;
        while cur < ev.end {
            let Some(sv) = self.elem_view(cur) else {
                cur = self.next_child(cur);
                continue;
            };
            if sv.tag.eq_ignore_ascii_case(b"thead") {
                let mut rc = sv.children_start;
                while rc < sv.end {
                    if let Some(rv) = self.elem_view(rc)
                        && rv.tag.eq_ignore_ascii_case(b"tr")
                    {
                        self.collect_header_cells(rv, depth + 1, &mut scratch, &mut header);
                        break;
                    }
                    rc = self.next_child(rc);
                }
            } else if tag_is_any(sv.tag, &[b"tbody", b"tfoot"]) {
                let mut rc = sv.children_start;
                while rc < sv.end {
                    if let Some(rv) = self.elem_view(rc)
                        && rv.tag.eq_ignore_ascii_case(b"tr")
                    {
                        let mut row = Vec::new();
                        self.collect_row_cells(rv, depth + 1, &mut scratch, &mut row);
                        body_rows.push(row);
                    }
                    rc = self.next_child(rc);
                }
            } else if sv.tag.eq_ignore_ascii_case(b"tr") {
                let mut row = Vec::new();
                let is_hdr =
                    self.collect_header_cells_check_th(sv, depth + 1, &mut scratch, &mut row);
                if header.is_empty() && (is_hdr || body_rows.is_empty()) {
                    header = row;
                } else {
                    body_rows.push(row.into_iter().map(|(t, _)| t).collect());
                }
            }
            cur = self.next_child(cur);
        }
        if header.is_empty() {
            if body_rows.is_empty() {
                return false;
            }
            header = body_rows
                .remove(0)
                .into_iter()
                .map(|t| (t, "---"))
                .collect();
        }
        let ncols = header.len();
        self.write_pipe_header(&header);
        for row in &body_rows {
            self.write_pipe_row(row, ncols);
        }
        true
    }

    fn has_block_child(&self, start: usize, end: usize) -> bool {
        let mut cur = start;
        while cur < end {
            if let Some(ev) = self.elem_view(cur)
                && tag_is_any(
                    ev.tag,
                    &[
                        b"p",
                        b"h1",
                        b"h2",
                        b"h3",
                        b"h4",
                        b"h5",
                        b"h6",
                        b"pre",
                        b"blockquote",
                        b"ul",
                        b"ol",
                        b"table",
                        b"hr",
                        b"div",
                        b"section",
                        b"article",
                        b"frontmatter",
                    ],
                )
            {
                return true;
            }
            cur = self.next_child(cur);
        }
        false
    }

    fn footnote_ref_label(&self, start: usize, end: usize) -> Option<&'a str> {
        let mut cur = start;
        let mut found: Option<&'a str> = None;
        while cur < end {
            if self.is_ws_text(cur) {
                cur = self.next_child(cur);
                continue;
            }
            if found.is_some() {
                return None;
            }
            let ev = self.elem_view(cur)?;
            if !ev.tag.eq_ignore_ascii_case(b"a") {
                return None;
            }
            let lbl = self
                .attr_get(ev, b"data-footnote-ref")
                .and_then(|b| core::str::from_utf8(b).ok())
                .filter(|s| !s.is_empty())?;
            found = Some(lbl);
            cur = self.next_child(cur);
        }
        found
    }

    fn find_last_cross_link_close(&self, start: usize, end: usize, depth: usize) -> Option<usize> {
        let nodes = self.tape.nodes();
        if start >= end || (nodes[start].kind() == Some(NodeKind::Text) && start + 1 == end) {
            return None;
        }
        let mut last_close: Option<usize> = None;
        let mut prev_ended_rbracket = false;
        self.scan_cross_link_close(start, end, depth, &mut prev_ended_rbracket, &mut last_close);
        last_close
    }

    fn scan_cross_link_close(
        &self,
        start: usize,
        end: usize,
        depth: usize,
        prev_ended_rbracket: &mut bool,
        last_close: &mut Option<usize>,
    ) {
        if depth > self.max_depth {
            return;
        }
        let nodes = self.tape.nodes();
        let mut cur = start;
        while cur < end {
            match nodes[cur].kind() {
                Some(NodeKind::Text) => {
                    if (nodes[cur].flags() & node_flags::IS_RAW_HTML) != 0 {
                        *prev_ended_rbracket = false;
                    } else if let Some(raw) = self.tape.raw_bytes(nodes[cur])
                        && let Ok(t) = core::str::from_utf8(raw)
                        && !t.is_empty()
                    {
                        if (*prev_ended_rbracket && t.starts_with(['(', '[', ':']))
                            || t.contains("](")
                            || t.contains("][")
                            || t.contains("]:")
                        {
                            *last_close = Some(cur);
                        }
                        *prev_ended_rbracket = t.ends_with(']');
                    }
                }
                Some(NodeKind::Comment) => {
                    *prev_ended_rbracket = false;
                }
                Some(NodeKind::Element) => {
                    if let Some(ev) = self.elem_view(cur) {
                        if ev.tag.eq_ignore_ascii_case(b"a")
                            || (ev.tag.eq_ignore_ascii_case(b"sup")
                                && self.footnote_ref_label(ev.children_start, ev.end).is_some())
                        {
                            // `<a>` and footnote `<sup>` emit `[...` which creates `][` after `]`.
                            if *prev_ended_rbracket {
                                *last_close = Some(cur);
                            }
                            *prev_ended_rbracket = false;
                        } else if tag_is_any(ev.tag, &[b"br", b"code", b"img", b"sup"]) {
                            *prev_ended_rbracket = false;
                        } else if tag_is_any(ev.tag, &[b"em", b"i", b"strong", b"b", b"del", b"s"])
                        {
                            *prev_ended_rbracket = false;
                            let mut inner_rb = false;
                            self.scan_cross_link_close(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                &mut inner_rb,
                                last_close,
                            );
                            *prev_ended_rbracket = false;
                        } else {
                            self.scan_cross_link_close(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                prev_ended_rbracket,
                                last_close,
                            );
                        }
                    }
                }
                _ => {}
            }
            cur = self.next_child(cur);
        }
    }

    fn render_inlines_into(
        &self,
        start: usize,
        end: usize,
        depth: usize,
        in_link_label: bool,
        buf: &mut String,
    ) {
        let last_cross_close = if in_link_label {
            None
        } else {
            self.find_last_cross_link_close(start, end, depth)
        };
        self.render_inlines_inner(start, end, depth, in_link_label, last_cross_close, buf);
    }

    fn render_inlines_inner(
        &self,
        start: usize,
        end: usize,
        depth: usize,
        in_link_label: bool,
        last_cross_close: Option<usize>,
        buf: &mut String,
    ) {
        if depth > self.max_depth {
            return;
        }
        let nodes = self.tape.nodes();
        let mut cur = start;
        while cur < end {
            match nodes[cur].kind() {
                Some(NodeKind::Text) => {
                    let raw = self.tape.raw_bytes(nodes[cur]).unwrap_or(&[]);
                    if let Ok(t) = core::str::from_utf8(raw) {
                        if (nodes[cur].flags() & node_flags::IS_RAW_HTML) != 0 {
                            buf.push_str(t);
                        } else {
                            let at_line_start = buf.is_empty() || buf.ends_with('\n');
                            let has_later_link_close =
                                last_cross_close.is_some_and(|close_idx| cur < close_idx);
                            push_escaped_md_text(
                                buf,
                                t,
                                EscapeCtx {
                                    in_link_label,
                                    at_line_start,
                                    has_later_link_close,
                                },
                            );
                        }
                    }
                }
                Some(NodeKind::Comment) => {
                    let raw = self.tape.raw_bytes(nodes[cur]).unwrap_or(&[]);
                    let t = core::str::from_utf8(raw).unwrap_or("");
                    buf.push_str("<!--");
                    buf.push_str(&sanitize_md_comment(t));
                    buf.push_str("-->");
                }
                Some(NodeKind::Element) => {
                    if let Some(ev) = self.elem_view(cur) {
                        if ev.tag.eq_ignore_ascii_case(b"br") {
                            buf.push_str("  \n");
                        } else if tag_is_any(ev.tag, &[b"em", b"i"]) {
                            let m = if self.style_of(cur) == Some(FactStyle::Underscore) {
                                "_"
                            } else {
                                "*"
                            };
                            buf.push_str(m);
                            self.render_inlines_inner(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                in_link_label,
                                last_cross_close,
                                buf,
                            );
                            buf.push_str(m);
                        } else if tag_is_any(ev.tag, &[b"strong", b"b"]) {
                            let m = if self.style_of(cur) == Some(FactStyle::Underscore) {
                                "__"
                            } else {
                                "**"
                            };
                            buf.push_str(m);
                            self.render_inlines_inner(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                in_link_label,
                                last_cross_close,
                                buf,
                            );
                            buf.push_str(m);
                        } else if tag_is_any(ev.tag, &[b"del", b"s"]) {
                            buf.push_str("~~");
                            self.render_inlines_inner(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                in_link_label,
                                last_cross_close,
                                buf,
                            );
                            buf.push_str("~~");
                        } else if ev.tag.eq_ignore_ascii_case(b"code") {
                            let body = self.collect_raw_text(ev.children_start, ev.end);
                            let ticks = max_run_len(&body, b'`') + 1;
                            for _ in 0..ticks {
                                buf.push('`');
                            }
                            let needs_pad = body.starts_with('`')
                                || body.ends_with('`')
                                || (body.starts_with(' ')
                                    && body.ends_with(' ')
                                    && body.bytes().any(|b| b != b' '));
                            if needs_pad {
                                buf.push(' ');
                                buf.push_str(&body);
                                buf.push(' ');
                            } else {
                                buf.push_str(&body);
                            }
                            for _ in 0..ticks {
                                buf.push('`');
                            }
                        } else if ev.tag.eq_ignore_ascii_case(b"sup")
                            && let Some(label) = self.footnote_ref_label(ev.children_start, ev.end)
                        {
                            buf.push_str("[^");
                            buf.push_str(label);
                            buf.push(']');
                        } else if ev.tag.eq_ignore_ascii_case(b"a") {
                            if let Some(label_b) = self.attr_get(ev, b"data-footnote-ref")
                                && let Ok(label) = core::str::from_utf8(label_b)
                                && !label.is_empty()
                            {
                                buf.push_str("[^");
                                buf.push_str(label);
                                buf.push(']');
                            } else {
                                let href = self
                                    .attr_get(ev, b"href")
                                    .and_then(|b| core::str::from_utf8(b).ok())
                                    .unwrap_or("");
                                let title = self
                                    .attr_get(ev, b"title")
                                    .and_then(|b| core::str::from_utf8(b).ok());
                                buf.push('[');
                                self.render_inlines_inner(
                                    ev.children_start,
                                    ev.end,
                                    depth + 1,
                                    true,
                                    None,
                                    buf,
                                );
                                buf.push_str("](");
                                push_md_url(buf, href, title.is_some());
                                if let Some(t) = title {
                                    buf.push_str(" \"");
                                    push_escaped_title(buf, t);
                                    buf.push('"');
                                }
                                buf.push(')');
                            }
                        } else if ev.tag.eq_ignore_ascii_case(b"img") {
                            let src = self
                                .attr_get(ev, b"src")
                                .and_then(|b| core::str::from_utf8(b).ok())
                                .unwrap_or("");
                            let alt = self
                                .attr_get(ev, b"alt")
                                .and_then(|b| core::str::from_utf8(b).ok())
                                .unwrap_or("");
                            let title = self
                                .attr_get(ev, b"title")
                                .and_then(|b| core::str::from_utf8(b).ok());
                            buf.push_str("![");
                            push_escaped_alt(buf, alt);
                            buf.push_str("](");
                            push_md_url(buf, src, title.is_some());
                            if let Some(t) = title {
                                buf.push_str(" \"");
                                push_escaped_title(buf, t);
                                buf.push('"');
                            }
                            buf.push(')');
                        } else {
                            self.render_inlines_inner(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                in_link_label,
                                last_cross_close,
                                buf,
                            );
                        }
                    }
                }
                _ => {}
            }
            cur = self.next_child(cur);
        }
    }

    fn collect_raw_text(&self, start: usize, end: usize) -> String {
        let mut s = String::new();
        let nodes = self.tape.nodes();
        for n in &nodes[start..end] {
            if n.kind() == Some(NodeKind::Text)
                && let Some(raw) = self.tape.raw_bytes(*n)
                && let Ok(t) = core::str::from_utf8(raw)
            {
                s.push_str(t);
            }
        }
        s
    }
}

#[derive(Clone, Copy)]
struct EscapeCtx {
    in_link_label: bool,
    at_line_start: bool,
    has_later_link_close: bool,
}

#[inline]
fn tag_is_any(tag: &[u8], names: &[&[u8]]) -> bool {
    names.iter().any(|n| tag.eq_ignore_ascii_case(n))
}

fn sanitize_md_comment(raw: &str) -> String {
    let mut s = raw.replace("-->", "-- >").replace("--!>", "--! >");
    if s.starts_with('>') || s.starts_with("->") {
        s.insert(0, ' ');
    }
    if s.ends_with('-') {
        s.push(' ');
    }
    s
}

#[inline]
fn is_thematic_break_line(rest: &[u8], marker: u8) -> bool {
    let mut count = 0usize;
    for &b in rest {
        if b == b'\n' || b == b'\r' {
            break;
        }
        if b == marker {
            count += 1;
        } else if b != b' ' && b != b'\t' {
            return false;
        }
    }
    count >= 3
}

/// Returns `true` when byte index `pos` sits after 0..=3 spaces at the start of a line.
#[inline]
fn is_at_line_start(bytes: &[u8], pos: usize, text_at_line_start: bool) -> bool {
    let mut p = pos;
    let mut spaces = 0usize;
    while p > 0 && bytes[p - 1] == b' ' && spaces < 3 {
        p -= 1;
        spaces += 1;
    }
    if p == 0 {
        text_at_line_start
    } else {
        matches!(bytes[p - 1], b'\n' | b'\r')
    }
}

/// Single O(N) stack-based bracket-matching pass determining which `[` occurrences (indexed by
/// bracket ordinal) must be escaped to avoid forming links, references, or footnotes.
fn compute_escaped_lbrackets(
    bytes: &[u8],
    text_at_line_start: bool,
    has_later_link_close: bool,
) -> Vec<bool> {
    let last_rbracket = memchr::memrchr(b']', bytes);
    if (last_rbracket.is_none() && !has_later_link_close) || memchr::memchr(b'[', bytes).is_none() {
        return Vec::new();
    }
    let mut stack: Vec<(usize, usize)> = Vec::new();
    let mut escape: Vec<bool> = Vec::new();
    for (pos, &b) in bytes.iter().enumerate() {
        if b == b'[' {
            let ord = escape.len();
            // (d) Footnote-style `[^...]` with any later `]`.
            let is_fn =
                bytes.get(pos + 1) == Some(&b'^') && last_rbracket.is_some_and(|rb| rb > pos);
            escape.push(is_fn);
            stack.push((ord, pos));
        } else if b == b']'
            && let Some((open_ord, open_pos)) = stack.pop()
        {
            let next = bytes.get(pos + 1).copied();
            // (a) Matched `]` followed by `(` or `[`, or (b) at text end with later cross-node close.
            let is_link_trigger = matches!(next, Some(b'(' | b'['))
                || (has_later_link_close && pos + 1 == bytes.len());
            if is_link_trigger {
                escape[open_ord] = true;
                // Escaping the inner `[` could expose any enclosing open `[` to pair with this `]`.
                for (outer_ord, _) in stack.drain(..) {
                    escape[outer_ord] = true;
                }
            } else if next == Some(b':') && is_at_line_start(bytes, open_pos, text_at_line_start) {
                // (a) Line-start `[label]:` reference definition.
                escape[open_ord] = true;
            }
        }
    }
    // (c) Any `[` remaining unmatched when a later sibling supplies `](` / `][` / `]:`.
    if has_later_link_close {
        for (open_ord, _) in stack {
            escape[open_ord] = true;
        }
    }
    escape
}

/// Checks if `<` at `i` in `bytes` could start an HTML tag, comment, PI, declaration, or autolink.
fn lt_needs_escape(bytes: &[u8], i: usize) -> bool {
    let Some(&next) = bytes.get(i + 1) else {
        return false;
    };
    if next.is_ascii_alphabetic() || matches!(next, b'/' | b'!' | b'?') {
        return true;
    }
    // Check for email autolink starting with digit or symbol (e.g. `<123@example.com>`).
    let mut j = i + 1;
    let mut saw_at = false;
    while j < bytes.len() {
        let b = bytes[j];
        if b == b'>' {
            return saw_at;
        }
        if matches!(b, b' ' | b'\t' | b'\r' | b'\n' | b'<') {
            return false;
        }
        if b == b'@' {
            saw_at = true;
        }
        j += 1;
    }
    false
}

/// Context-aware Markdown text escaping preserving natural prose (`snake_case_id`, `2 * 3`,
/// `arr[0]`, `x < y`) while escaping line-start block markers and active inline syntax.
fn push_escaped_md_text(out: &mut String, text: &str, ctx: EscapeCtx) {
    let bytes = text.as_bytes();
    let escaped_lbrackets = if ctx.in_link_label {
        Vec::new()
    } else {
        compute_escaped_lbrackets(bytes, ctx.at_line_start, ctx.has_later_link_close)
    };
    let mut lbracket_ord = 0usize;
    let mut at_ls = ctx.at_line_start;
    let mut ls_spaces = 0usize;
    let mut ordered_punct_pos: Option<usize> = None;
    let mut prev_ch: Option<char> = None;

    let mut iter = text.char_indices().peekable();
    while let Some((i, ch)) = iter.next() {
        let next_ch = iter.peek().map(|&(_, c)| c);

        // Track 0..=3 leading spaces at line start for block-marker detection.
        let mut line_start_escape = false;
        let mut at_content_line_start = false;
        if at_ls {
            if ch == ' ' && ls_spaces < 3 {
                ls_spaces += 1;
                out.push(' ');
                prev_ch = Some(' ');
                continue;
            }
            at_ls = false;
            at_content_line_start = true;
            ls_spaces = 0;
            match ch {
                '#' => {
                    let mut j = i;
                    while j < bytes.len() && bytes[j] == b'#' && j - i < 6 {
                        j += 1;
                    }
                    if j == bytes.len() || matches!(bytes[j], b' ' | b'\t' | b'\n' | b'\r') {
                        line_start_escape = true;
                    }
                }
                '>' => {
                    line_start_escape = true;
                }
                '-' | '+' | '*' => {
                    let nb = bytes.get(i + 1).copied();
                    if nb.is_none_or(|b| matches!(b, b' ' | b'\t' | b'\n' | b'\r'))
                        || (ch != '+' && is_thematic_break_line(&bytes[i..], ch as u8))
                    {
                        line_start_escape = true;
                    } else if ch == '-' {
                        let mut j = i;
                        while j < bytes.len() && bytes[j] == b'-' {
                            j += 1;
                        }
                        while j < bytes.len() && matches!(bytes[j], b' ' | b'\t') {
                            j += 1;
                        }
                        if j == bytes.len() || matches!(bytes[j], b'\n' | b'\r') {
                            line_start_escape = true;
                        } else {
                            let line_end = memchr::memchr2(b'\n', b'\r', &bytes[i..])
                                .map_or(bytes.len(), |rel| i + rel);
                            if super::block::parse_table_delim(&text[i..line_end]).is_some() {
                                line_start_escape = true;
                            }
                        }
                    }
                }
                '|' | ':' => {
                    let line_end = memchr::memchr2(b'\n', b'\r', &bytes[i..])
                        .map_or(bytes.len(), |rel| i + rel);
                    if super::block::parse_table_delim(&text[i..line_end]).is_some() {
                        line_start_escape = true;
                    }
                }
                '=' => {
                    let mut j = i;
                    while j < bytes.len() && bytes[j] == b'=' {
                        j += 1;
                    }
                    while j < bytes.len() && matches!(bytes[j], b' ' | b'\t') {
                        j += 1;
                    }
                    if j == bytes.len() || matches!(bytes[j], b'\n' | b'\r') {
                        line_start_escape = true;
                    }
                }
                '_' => {
                    if is_thematic_break_line(&bytes[i..], b'_') {
                        line_start_escape = true;
                    }
                }
                '0'..='9' => {
                    let mut j = i;
                    while j < bytes.len() && bytes[j].is_ascii_digit() && j - i < 9 {
                        j += 1;
                    }
                    if j < bytes.len()
                        && matches!(bytes[j], b'.' | b')')
                        && bytes
                            .get(j + 1)
                            .is_none_or(|&b| matches!(b, b' ' | b'\t' | b'\n' | b'\r'))
                    {
                        ordered_punct_pos = Some(j);
                    }
                }
                '~' if bytes[i..].starts_with(b"~~~") => {
                    line_start_escape = true;
                }
                _ => {}
            }
        }

        if line_start_escape {
            out.push('\\');
            out.push(ch);
            prev_ch = Some(ch);
            continue;
        }
        if ordered_punct_pos == Some(i) {
            ordered_punct_pos = None;
            out.push('\\');
            out.push(ch);
            prev_ch = Some(ch);
            continue;
        }

        match ch {
            '\n' => {
                out.push('\n');
                at_ls = true;
                ls_spaces = 0;
                ordered_punct_pos = None;
            }
            '\\' => {
                let nb = bytes.get(i + 1).copied();
                if nb.is_none_or(|b| b.is_ascii_punctuation() || b == b'\n' || b == b'\r') {
                    out.push('\\');
                }
                out.push('\\');
            }
            '`' => {
                out.push('\\');
                out.push('`');
            }
            '*' => {
                let isolated = prev_ch.is_some_and(char::is_whitespace)
                    && next_ch.is_some_and(char::is_whitespace);
                if !isolated {
                    out.push('\\');
                }
                out.push('*');
            }
            '_' => {
                // Intraword underscores (alphanumeric immediately before and after the `_` run)
                // cannot open or close CommonMark emphasis, keeping `snake_case_id` clean.
                let mut end_run = i + 1;
                while end_run < bytes.len() && bytes[end_run] == b'_' {
                    end_run += 1;
                }
                let after_run = text[end_run..].chars().next();
                let intraword = prev_ch.is_some_and(char::is_alphanumeric)
                    && after_run.is_some_and(char::is_alphanumeric);
                if intraword {
                    for _ in i..end_run {
                        out.push('_');
                    }
                    // Advance iterator past remaining underscores in this run.
                    for _ in (i + 1)..end_run {
                        let _ = iter.next();
                    }
                } else {
                    out.push('\\');
                    out.push('_');
                }
            }
            '~' => {
                let isolated = prev_ch.is_some_and(char::is_whitespace)
                    && next_ch.is_some_and(char::is_whitespace);
                if !isolated {
                    out.push('\\');
                }
                out.push('~');
            }
            '[' => {
                let ls_special = at_content_line_start
                    && (bytes.get(i + 1) == Some(&b'!')
                        || (bytes.len() >= i + 3
                            && matches!(bytes[i + 1], b' ' | b'x' | b'X')
                            && bytes[i + 2] == b']'
                            && bytes
                                .get(i + 3)
                                .is_none_or(|&b| matches!(b, b' ' | b'\t' | b'\n' | b'\r'))));
                let balanced_escape = escaped_lbrackets
                    .get(lbracket_ord)
                    .copied()
                    .unwrap_or(false);
                lbracket_ord += 1;
                if ctx.in_link_label || ls_special || balanced_escape {
                    out.push('\\');
                }
                out.push('[');
            }
            ']' => {
                if ctx.in_link_label {
                    out.push('\\');
                }
                out.push(']');
            }
            '<' => {
                if lt_needs_escape(bytes, i) {
                    out.push('\\');
                }
                out.push('<');
            }
            '&' => {
                if is_entity_leading_amp(bytes, i) {
                    out.push('\\');
                }
                out.push('&');
            }
            c => out.push(c),
        }
        prev_ch = Some(ch);
    }
}

/// Escapes a block marker, task-list prefix (`[ ]`/`[x]`/`[X]`), or GFM callout marker
/// (`[!NOTE]`..`[!CAUTION]`) exposed at column 0 of the first line after trimming leading
/// whitespace from rendered inline output.
fn escape_trimmed_block_start<'a>(text: &'a str) -> Cow<'a, str> {
    let first_line = text.split('\n').next().unwrap_or("");
    if first_line.is_empty() || first_line.starts_with('<') {
        return Cow::Borrowed(text);
    }
    match super::block::classify_line_start(first_line) {
        super::block::LineStartKind::OrderedList(j) => {
            let mut s = String::with_capacity(text.len() + 1);
            s.push_str(&text[..j]);
            s.push('\\');
            s.push_str(&text[j..]);
            return Cow::Owned(s);
        }
        super::block::LineStartKind::BlockMarker => {
            let mut s = String::with_capacity(text.len() + 1);
            s.push('\\');
            s.push_str(text);
            return Cow::Owned(s);
        }
        super::block::LineStartKind::Plain => {}
    }
    let fb = first_line.as_bytes();
    let is_task = fb.len() >= 3
        && fb[0] == b'['
        && matches!(fb[1], b' ' | b'x' | b'X')
        && fb[2] == b']'
        && fb.get(3).is_none_or(|&b| matches!(b, b' ' | b'\t' | b'\r'));
    let is_callout = first_line
        .trim_end_matches([' ', '\t', '\r'])
        .strip_prefix("[!")
        .and_then(|s| s.strip_suffix(']'))
        .is_some_and(|k| {
            k.eq_ignore_ascii_case("note")
                || k.eq_ignore_ascii_case("tip")
                || k.eq_ignore_ascii_case("important")
                || k.eq_ignore_ascii_case("warning")
                || k.eq_ignore_ascii_case("caution")
        });
    if is_task || is_callout {
        let mut s = String::with_capacity(text.len() + 1);
        s.push('\\');
        s.push_str(text);
        return Cow::Owned(s);
    }
    Cow::Borrowed(text)
}

/// Escapes Markdown block markers (`1. `, `1) `, `- `, `* `, `+ `, `# `, `> `, `---`, `===`,
/// `` ``` ``, `~~~`, `[ref]:`, `[^fn]:`, raw HTML block starts) via `block::classify_line_start`
/// when a wrapped line begins at column 0.
fn push_wrapped_line_escaped(out: &mut String, line: &str) {
    if line.starts_with('<') {
        // Stage-1 text escaping already turned literal HTML-like `<tag` into `\<tag`;
        // any remaining leading `<` is raw inline HTML that must not be escaped.
        out.push_str(line);
        return;
    }
    match super::block::classify_line_start(line) {
        super::block::LineStartKind::Plain => out.push_str(line),
        super::block::LineStartKind::OrderedList(j) => {
            out.push_str(&line[..j]);
            out.push('\\');
            out.push_str(&line[j..]);
        }
        super::block::LineStartKind::BlockMarker => {
            out.push('\\');
            out.push_str(line);
        }
    }
}

/// Wraps a rendered Markdown paragraph at word boundaries to at most `max_width` characters per
/// line without breaking code spans, links/images, HTML tags, or explicit hard line breaks.
fn wrap_markdown_paragraph(text: &str, max_width: usize) -> String {
    let mut out = String::with_capacity(text.len() + 16);
    let mut line_buf = String::new();
    for (li, raw_line) in text.split('\n').enumerate() {
        if li > 0 {
            out.push('\n');
        }
        if raw_line.chars().count() <= max_width {
            out.push_str(raw_line);
            continue;
        }
        let had_hard_break = raw_line.ends_with("  ");
        let work = if had_hard_break {
            &raw_line[..raw_line.len() - 2]
        } else {
            raw_line
        };
        let tokens = split_md_wrap_tokens(work);
        let mut cur_len = 0usize;
        let mut wrapped_line_idx = 0usize;
        line_buf.clear();
        for tok in tokens {
            let tlen = tok.chars().count();
            if cur_len == 0 {
                line_buf.push_str(tok);
                cur_len = tlen;
            } else if cur_len + 1 + tlen <= max_width {
                line_buf.push(' ');
                line_buf.push_str(tok);
                cur_len += 1 + tlen;
            } else {
                if wrapped_line_idx == 0 {
                    out.push_str(&line_buf);
                } else {
                    push_wrapped_line_escaped(&mut out, &line_buf);
                }
                out.push('\n');
                line_buf.clear();
                line_buf.push_str(tok);
                cur_len = tlen;
                wrapped_line_idx += 1;
            }
        }
        if !line_buf.is_empty() {
            if wrapped_line_idx == 0 {
                out.push_str(&line_buf);
            } else {
                push_wrapped_line_escaped(&mut out, &line_buf);
            }
        }
        if had_hard_break {
            out.push_str("  ");
        }
    }
    out
}

fn has_closing_angle_token(
    bytes: &[u8],
    start: usize,
    last_gt: Option<usize>,
    cached_gt: &mut usize,
) -> bool {
    let Some(last) = last_gt else {
        return false;
    };
    if start >= last {
        return false;
    }
    let Some(&next) = bytes.get(start + 1) else {
        return false;
    };
    if next.is_ascii_alphabetic() || matches!(next, b'/' | b'!' | b'?') {
        return true;
    }
    let gt_pos = if *cached_gt == usize::MAX {
        return false;
    } else if *cached_gt > start + 1 {
        *cached_gt - 1
    } else {
        match memchr::memchr(b'>', &bytes[start + 1..=last]) {
            Some(rel) => {
                let pos = start + 1 + rel;
                *cached_gt = pos + 1;
                pos
            }
            None => {
                *cached_gt = usize::MAX;
                return false;
            }
        }
    };
    let mut saw_colon_or_at = false;
    for &c in &bytes[start + 1..gt_pos] {
        if c <= 0x20 || c == b'<' {
            return false;
        }
        if c == b':' || c == b'@' {
            saw_colon_or_at = true;
        }
    }
    saw_colon_or_at
}

/// Splits a Markdown line on ASCII spaces outside code spans, links/images, and HTML tags.
fn split_md_wrap_tokens(line: &str) -> Vec<&str> {
    let bytes = line.as_bytes();
    let last_gt = memchr::memrchr(b'>', bytes);
    let last_rbracket = memchr::memrchr(b']', bytes);
    let mut cached_gt = 0usize;
    let mut backticks: Option<BacktickLastPos> = None;
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < bytes.len() {
        while i < bytes.len() && bytes[i] == b' ' {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let start = i;
        let mut code_ticks = 0usize;
        let mut bracket_depth = 0usize;
        let mut paren_depth = 0usize;
        let mut in_angle = false;
        while i < bytes.len() {
            let b = bytes[i];
            if code_ticks > 0 {
                if b == b'`' {
                    let mut r = 0usize;
                    while i + r < bytes.len() && bytes[i + r] == b'`' {
                        r += 1;
                    }
                    i += r;
                    if r == code_ticks {
                        code_ticks = 0;
                    }
                    continue;
                }
                i += 1;
                continue;
            }
            if b == b'\\' && i + 1 < bytes.len() {
                i += 2;
                continue;
            }
            if b == b'`' {
                let mut r = 0usize;
                while i + r < bytes.len() && bytes[i + r] == b'`' {
                    r += 1;
                }
                let bt = backticks.get_or_insert_with(|| BacktickLastPos::build(bytes));
                if bt.has_closing(i + r, r) {
                    code_ticks = r;
                }
                i += r;
                continue;
            }
            if b == b'<' && has_closing_angle_token(bytes, i, last_gt, &mut cached_gt) {
                in_angle = true;
            } else if b == b'>' && in_angle {
                in_angle = false;
            } else if b == b'[' && last_rbracket.is_some_and(|rb| i < rb) {
                bracket_depth += 1;
            } else if b == b']' && bracket_depth > 0 {
                bracket_depth -= 1;
                if bytes.get(i + 1) == Some(&b'(') {
                    paren_depth += 1;
                    i += 2;
                    continue;
                }
            } else if b == b'(' && paren_depth > 0 {
                paren_depth += 1;
            } else if b == b')' && paren_depth > 0 {
                paren_depth -= 1;
            } else if b == b' ' && bracket_depth == 0 && paren_depth == 0 && !in_angle {
                break;
            }
            i += 1;
        }
        out.push(&line[start..i]);
    }
    out
}

fn has_unbalanced_parens(s: &str) -> bool {
    let mut depth = 0i32;
    for b in s.bytes() {
        match b {
            b'(' => {
                depth += 1;
                if depth > 32 {
                    return true;
                }
            }
            b')' => {
                depth -= 1;
                if depth < 0 {
                    return true;
                }
            }
            _ => {}
        }
    }
    depth != 0
}

fn push_md_url(out: &mut String, url: &str, has_title: bool) {
    let needs_angle = (url.is_empty() && has_title)
        || url.starts_with('<')
        || url.contains([' ', '\t', '\r', '\n'])
        || has_unbalanced_parens(url)
        || url.contains('\\')
        || url.bytes().any(|b| b <= 0x1F || b == 0x7F);
    let bytes = url.as_bytes();
    if needs_angle {
        out.push('<');
        for (i, ch) in url.char_indices() {
            match ch {
                '<' | '>' | '\\' => {
                    out.push('\\');
                    out.push(ch);
                }
                '&' if is_entity_leading_amp(bytes, i) => {
                    out.push_str("\\&");
                }
                '\r' => out.push_str("%0D"),
                '\n' => out.push_str("%0A"),
                c => out.push(c),
            }
        }
        out.push('>');
    } else if memchr::memchr(b'&', bytes).is_some() {
        for (i, ch) in url.char_indices() {
            if ch == '&' && is_entity_leading_amp(bytes, i) {
                out.push('\\');
            }
            out.push(ch);
        }
    } else {
        out.push_str(url);
    }
}

fn is_entity_leading_amp(bytes: &[u8], i: usize) -> bool {
    super::inline::decode_md_char_ref(&bytes[i..]).is_some()
}

pub(super) fn push_escaped_title_quoted(out: &mut String, title: &str, close_q: char) {
    let bytes = title.as_bytes();
    for (i, ch) in title.char_indices() {
        if ch == '\n' {
            out.push_str("&#10;");
            continue;
        }
        if ch == '\r' {
            out.push_str("&#13;");
            continue;
        }
        if ch == close_q || ch == '\\' || (ch == '&' && is_entity_leading_amp(bytes, i)) {
            out.push('\\');
        }
        out.push(ch);
    }
}

fn push_escaped_title(out: &mut String, title: &str) {
    push_escaped_title_quoted(out, title, '"');
}

fn push_escaped_alt(out: &mut String, alt: &str) {
    let bytes = alt.as_bytes();
    for (i, ch) in alt.char_indices() {
        if ch == '\n' {
            out.push_str("&#10;");
            continue;
        }
        if ch == '\r' {
            out.push_str("&#13;");
            continue;
        }
        let needs_escape = match ch {
            '*' | '_' | '`' | '~' | '[' | ']' | '\\' | '<' => true,
            '&' => is_entity_leading_amp(bytes, i),
            _ => false,
        };
        if needs_escape {
            out.push('\\');
        }
        out.push(ch);
    }
}

fn max_run_len(s: &str, ch: u8) -> usize {
    let (mut best, mut cur) = (0usize, 0usize);
    for b in s.bytes() {
        if b == ch {
            cur += 1;
            if cur > best {
                best = cur;
            }
        } else {
            cur = 0;
        }
    }
    best
}

pub(super) fn push_escaped_cell_inner(out: &mut String, cell: &str, escape_html: bool) {
    if !escape_html {
        for ch in cell.chars() {
            match ch {
                '|' => out.push_str("\\|"),
                '\n' => out.push_str("<br>"),
                '\r' => {}
                c => out.push(c),
            }
        }
        return;
    }
    let bytes = cell.as_bytes();
    for (i, ch) in cell.char_indices() {
        match ch {
            '\\' => {
                let nb = bytes.get(i + 1).copied();
                if nb.is_none_or(|b| b.is_ascii_punctuation() || b == b'\n' || b == b'\r') {
                    out.push('\\');
                }
                out.push('\\');
            }
            '|' => out.push_str("\\|"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '\n' => out.push_str("<br>"),
            '\r' => {}
            c => out.push(c),
        }
    }
}

#[cfg(feature = "__columnar")]
fn push_scalar_data_cell(out: &mut String, val: &ScalarValue, scratch: &mut Vec<u8>) {
    match val {
        ScalarValue::Null => {}
        ScalarValue::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        ScalarValue::Int64(v) => {
            scratch.clear();
            write_i64_bytes(*v, scratch);
            if let Ok(s) = core::str::from_utf8(scratch) {
                out.push_str(s);
            }
        }
        ScalarValue::UInt64(v) => {
            scratch.clear();
            write_u64_bytes(*v, scratch);
            if let Ok(s) = core::str::from_utf8(scratch) {
                out.push_str(s);
            }
        }
        ScalarValue::Float64(v) => {
            scratch.clear();
            write_f64_display_bytes(*v, scratch);
            if let Ok(s) = core::str::from_utf8(scratch) {
                out.push_str(s);
            }
        }
        ScalarValue::Utf8(s) => push_escaped_cell_inner(out, s, true),
        other => {
            let mut j = String::new();
            format_scalar_json(other, &mut j);
            push_escaped_cell_inner(out, &j, true);
        }
    }
}

fn render_structured_table(tape: &TreeTape<'_>, root: usize, sort_keys: bool, s: &mut String) {
    let nodes = tape.nodes();
    let n = nodes[root];
    let end = root.saturating_add(n.n().max(1) as usize).min(nodes.len());
    match n.kind() {
        Some(NodeKind::Object) => {
            let pairs = collect_object_fields(tape, root, end, sort_keys);
            if pairs.is_empty() {
                return;
            }
            s.push('|');
            for (k, _) in &pairs {
                s.push(' ');
                push_escaped_cell_inner(s, k, true);
                s.push_str(" |");
            }
            s.push('\n');
            s.push('|');
            for _ in &pairs {
                s.push_str(" --- |");
            }
            s.push('\n');
            s.push('|');
            for (_, v) in &pairs {
                s.push(' ');
                push_escaped_cell_inner(s, v, true);
                s.push_str(" |");
            }
            s.push('\n');
        }
        Some(NodeKind::Array) => {
            let mut cur = root + 1;
            let mut elems = Vec::new();
            while cur < end {
                elems.push(cur);
                let cn = nodes[cur];
                cur = if cn.is_container() {
                    cur.saturating_add(cn.n().max(1) as usize).min(end)
                } else {
                    cur + 1
                };
            }
            if elems.is_empty() {
                return;
            }
            let all_objects = elems
                .iter()
                .all(|&e| nodes[e].kind() == Some(NodeKind::Object));
            if !all_objects {
                s.push_str("| value |\n| --- |\n");
                let mut cell = String::new();
                for e in elems {
                    cell.clear();
                    scalar_node_to_string(tape, e, &mut cell);
                    s.push_str("| ");
                    push_escaped_cell_inner(s, &cell, true);
                    s.push_str(" |\n");
                }
                return;
            }
            let mut cols: Vec<String> = Vec::new();
            let mut col_idx: BTreeMap<String, usize> = BTreeMap::new();
            let mut rows: Vec<Vec<(String, String)>> = Vec::with_capacity(elems.len());
            for e in elems {
                let eend = e
                    .saturating_add(nodes[e].n().max(1) as usize)
                    .min(nodes.len());
                let pairs = collect_object_fields(tape, e, eend, false);
                for (k, _) in &pairs {
                    if !col_idx.contains_key(k) {
                        col_idx.insert(k.clone(), cols.len());
                        cols.push(k.clone());
                    }
                }
                rows.push(pairs);
            }
            if sort_keys {
                cols.sort();
                col_idx.clear();
                for (i, c) in cols.iter().enumerate() {
                    col_idx.insert(c.clone(), i);
                }
            }
            if cols.is_empty() {
                return;
            }
            s.push('|');
            for c in &cols {
                s.push(' ');
                push_escaped_cell_inner(s, c, true);
                s.push_str(" |");
            }
            s.push('\n');
            s.push('|');
            for _ in &cols {
                s.push_str(" --- |");
            }
            s.push('\n');
            for r in rows {
                let mut cells = alloc::vec![String::new(); cols.len()];
                for (k, v) in r {
                    if let Some(&ci) = col_idx.get(&k) {
                        cells[ci] = v;
                    }
                }
                s.push('|');
                for cell in cells {
                    s.push(' ');
                    push_escaped_cell_inner(s, &cell, true);
                    s.push_str(" |");
                }
                s.push('\n');
            }
        }
        _ => {}
    }
}

fn collect_object_fields(
    tape: &TreeTape<'_>,
    root: usize,
    end: usize,
    sort_keys: bool,
) -> Vec<(String, String)> {
    let nodes = tape.nodes();
    let mut pairs = Vec::new();
    let mut cur = root + 1;
    let mut scratch = Vec::new();
    while cur + 1 < end {
        let kn = nodes[cur];
        let k = String::from_utf8_lossy(decode_tape_str_bytes(tape, kn, &mut scratch)).into_owned();
        let val_idx = cur + 1;
        let mut v = String::new();
        scalar_node_to_string(tape, val_idx, &mut v);
        pairs.push((k, v));
        let vn = nodes[val_idx];
        cur = if vn.is_container() {
            val_idx.saturating_add(vn.n().max(1) as usize).min(end)
        } else {
            val_idx + 1
        };
    }
    if sort_keys {
        crate::model::sort_by_cold(&mut pairs, &mut |a, b| a.0.cmp(&b.0));
    }
    pairs
}

fn scalar_node_to_string(tape: &TreeTape<'_>, idx: usize, out: &mut String) {
    let nodes = tape.nodes();
    let Some(&n) = nodes.get(idx) else {
        return;
    };
    let mut buf = Vec::new();
    match n.kind() {
        Some(NodeKind::Null) => {}
        Some(NodeKind::True) => out.push_str("true"),
        Some(NodeKind::False) => out.push_str("false"),
        Some(NodeKind::String | NodeKind::Text | NodeKind::Attr | NodeKind::Number) => {
            let mut sc = Vec::new();
            let b = decode_tape_str_bytes(tape, n, &mut sc);
            out.push_str(&String::from_utf8_lossy(b));
        }
        Some(NodeKind::Bytes) => {
            let raw = tape.raw_bytes(n).unwrap_or(&[]);
            encode_base64_std_sink(raw, &mut buf);
            out.push_str(&String::from_utf8_lossy(&buf));
        }
        Some(NodeKind::Float) => {
            let f = f64::from_bits(n.lo());
            write_f64_display_bytes(f, &mut buf);
            out.push_str(&String::from_utf8_lossy(&buf));
        }
        Some(NodeKind::Int | NodeKind::Uint | NodeKind::Decimal64) => {
            write_tape_num_bool(n, true, &mut buf);
            out.push_str(&String::from_utf8_lossy(&buf));
        }
        Some(NodeKind::Date32 | NodeKind::Timestamp64) => {
            write_tape_temporal(n, false, &mut buf);
            out.push_str(&String::from_utf8_lossy(&buf));
        }
        Some(NodeKind::Array | NodeKind::Object) => {
            #[cfg(feature = "__columnar")]
            {
                let sv = tape.to_scalar(idx);
                format_scalar_json(&sv, out);
            }
            #[cfg(not(feature = "__columnar"))]
            {
                write_tape_json_no_col(tape, idx, 0, &mut buf);
                out.push_str(&String::from_utf8_lossy(&buf));
            }
        }
        _ => {}
    }
}

#[cfg(not(feature = "__columnar"))]
fn write_tape_json_no_col(tape: &TreeTape<'_>, idx: usize, depth: usize, out: &mut Vec<u8>) {
    if depth > DEFAULT_MAX_DEPTH {
        return;
    }
    let nodes = tape.nodes();
    let Some(&n) = nodes.get(idx) else {
        return;
    };
    match n.kind() {
        Some(NodeKind::Null) => out.extend_from_slice(b"null"),
        Some(NodeKind::True) => out.extend_from_slice(b"true"),
        Some(NodeKind::False) => out.extend_from_slice(b"false"),
        Some(NodeKind::Number) => out.extend_from_slice(tape.raw_bytes(n).unwrap_or(b"0")),
        Some(NodeKind::Float) => write_f64_display_bytes(f64::from_bits(n.lo()), out),
        Some(NodeKind::String | NodeKind::Text) => {
            let mut sc = Vec::new();
            let raw = decode_tape_str_bytes(tape, n, &mut sc);
            write_quoted_escaped_str(raw, b'"', false, out);
        }
        Some(NodeKind::Bytes) => {
            let raw = tape.raw_bytes(n).unwrap_or(&[]);
            out.push(b'"');
            encode_base64_std_sink(raw, out);
            out.push(b'"');
        }
        Some(NodeKind::Array) => {
            out.push(b'[');
            let end = idx.saturating_add(n.n().max(1) as usize).min(nodes.len());
            let mut cur = idx + 1;
            let mut first = true;
            while cur < end {
                if !first {
                    out.push(b',');
                }
                first = false;
                write_tape_json_no_col(tape, cur, depth + 1, out);
                cur = if nodes[cur].is_container() {
                    cur.saturating_add(nodes[cur].n().max(1) as usize).min(end)
                } else {
                    cur + 1
                };
            }
            out.push(b']');
        }
        Some(NodeKind::Object) => {
            out.push(b'{');
            let end = idx.saturating_add(n.n().max(1) as usize).min(nodes.len());
            let mut ki = idx + 1;
            let mut first = true;
            while ki + 1 < end {
                let vi = ki + 1;
                if !first {
                    out.push(b',');
                }
                first = false;
                let mut sc = Vec::new();
                let kb = decode_tape_str_bytes(tape, nodes[ki], &mut sc);
                write_quoted_escaped_str(kb, b'"', false, out);
                out.push(b':');
                write_tape_json_no_col(tape, vi, depth + 1, out);
                ki = if nodes[vi].is_container() {
                    vi.saturating_add(nodes[vi].n().max(1) as usize).min(end)
                } else {
                    vi + 1
                };
            }
            out.push(b'}');
        }
        _ => {
            if !write_tape_num_bool(n, true, out) && !write_tape_temporal(n, true, out) {
                out.extend_from_slice(b"null");
            }
        }
    }
}
