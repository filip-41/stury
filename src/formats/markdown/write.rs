//! Streaming CommonMark / GFM serializer implementing [`crate::model::write::FormatWriter`] and
//! (with `__columnar`) [`crate::model::write::FormatBatchWriter`] (`#![forbid(unsafe_code)]`,
//! `no_std + alloc`).

#![forbid(unsafe_code)]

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
use crate::model::{DEFAULT_MAX_DEPTH, NodeKind, NodeRole, TreeTape};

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
}

impl Default for MarkdownWriteOptions {
    fn default() -> Self {
        Self {
            base: WriteOptions::default(),
            preserve_styles: true,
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
        let present = present_facts(tape, facts);
        let dropped = present - FormatId::Markdown.caps().native_facts;
        let nodes = tape.nodes();
        let mut buf = String::with_capacity(tape.src().len().max(64));
        match nodes.first().and_then(|n| n.kind()) {
            Some(NodeKind::Document | NodeKind::Element) => {
                let mut ctx = MarkupSerializer {
                    tape,
                    facts: if self.opts.preserve_styles {
                        facts
                    } else {
                        None
                    },
                    out: &mut buf,
                    writer: out,
                    bytes_written: 0,
                    io_err: None,
                    max_depth: DEFAULT_MAX_DEPTH,
                    prefix_stack: Vec::new(),
                    scratch: Vec::new(),
                };
                ctx.emit_root(0);
                if let Some(e) = ctx.io_err {
                    return Err(e);
                }
                ctx.flush();
                if let Some(e) = ctx.io_err {
                    return Err(e);
                }
                self.bytes_written += ctx.bytes_written;
                return Ok(WriteReport {
                    bytes_written: ctx.bytes_written,
                    dropped_facts: dropped,
                });
            }
            Some(NodeKind::Array | NodeKind::Object) => {
                render_structured_table(tape, 0, self.opts.base.sort_keys, &mut buf);
            }
            Some(_) => {
                scalar_node_to_string(tape, 0, &mut buf);
                if !buf.is_empty() && !buf.ends_with('\n') {
                    buf.push('\n');
                }
            }
            None => {}
        }
        let bytes = buf.as_bytes();
        out.write_all(bytes).map_err(WriteError::Io)?;
        self.bytes_written += bytes.len() as u64;
        Ok(WriteReport {
            bytes_written: bytes.len() as u64,
            dropped_facts: dropped,
        })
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
    /// Active line prefixes for blockquotes/lists so streaming writes require zero nested `String`
    /// returns.
    prefix_stack: Vec<String>,
    scratch: Vec<u8>,
}

struct ElemView<'a> {
    tag: &'a [u8],
    attrs: Vec<(&'a [u8], &'a [u8])>,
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
        let mut cursor = tag_idx + 1;
        let mut attrs = Vec::with_capacity(attr_count);
        for _ in 0..attr_count {
            if cursor + 1 >= end {
                break;
            }
            let kn = nodes[cursor];
            let vn = nodes[cursor + 1];
            if kn.role() == Some(NodeRole::Key) && vn.kind() == Some(NodeKind::Attr) {
                let k = self.tape.raw_bytes(kn).unwrap_or(&[]);
                let v = self.tape.raw_bytes(vn).unwrap_or(&[]);
                attrs.push((k, v));
                cursor += 2;
            } else {
                break;
            }
        }
        Some(ElemView {
            tag,
            attrs,
            children_start: cursor,
            end,
        })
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
        for p in &self.prefix_stack {
            self.out.push_str(p);
        }
    }

    fn write_line_sep(&mut self) {
        self.out.push('\n');
        self.maybe_flush();
    }

    fn emit_blank_sep(&mut self, flush: bool) {
        if self.prefix_stack.is_empty() {
            self.out.push('\n');
        } else {
            // Trim trailing space on bare blockquote markers `> `.
            let mut full = String::new();
            for p in &self.prefix_stack {
                full.push_str(p);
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
                self.emit_blocks_range(idx + 1, end, 0);
            }
            Some(NodeKind::Element) => {
                let _ = self.emit_block(idx, 0);
            }
            _ => {}
        }
    }

    fn is_ws_text(&self, idx: usize) -> bool {
        let nodes = self.tape.nodes();
        nodes[idx].kind() == Some(NodeKind::Text)
            && self
                .tape
                .raw_bytes(nodes[idx])
                .is_none_or(|b| b.iter().all(|c| c.is_ascii_whitespace()))
    }

    fn emit_blocks_range(&mut self, start: usize, end: usize, depth: usize) {
        if depth > self.max_depth || self.io_err.is_some() {
            return;
        }
        let nodes = self.tape.nodes();
        let mut cur = start;
        let mut emitted_any = false;
        while cur < end && self.io_err.is_none() {
            let kind = nodes[cur].kind();
            if matches!(kind, Some(NodeKind::Doctype | NodeKind::Pi)) || self.is_ws_text(cur) {
                cur = self.next_child(cur);
                continue;
            }
            let before = self.out.len();
            let before_bw = self.bytes_written;
            if emitted_any {
                self.emit_blank_sep(false);
            }
            let wrote = self.emit_block(cur, depth);
            if !wrote && emitted_any && self.bytes_written == before_bw {
                self.out.truncate(before);
            } else if wrote {
                emitted_any = true;
                self.maybe_flush();
            }
            cur = self.next_child(cur);
        }
    }

    /// Emits a block node directly into `self.out` (streaming flush). Returns `true` if any
    /// non-empty output was emitted.
    fn emit_block(&mut self, idx: usize, depth: usize) -> bool {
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
                let text = core::str::from_utf8(raw).unwrap_or("").trim();
                if text.is_empty() {
                    return false;
                }
                self.write_prefixed_lines(text);
                true
            }
            Some(NodeKind::Element) => {
                let Some(ev) = self.elem_view(idx) else {
                    return false;
                };
                if ev.tag.eq_ignore_ascii_case(b"frontmatter") {
                    let lang = attr_get(&ev.attrs, b"lang").unwrap_or(b"yaml");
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
                            self.write_prefixed_lines(body.trim_end_matches('\n'));
                        }
                        self.write_prefix();
                        self.out.push_str(primary);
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
                    if matches!(self.style_of(idx), Some(FactStyle::Block))
                        && lvl <= 2
                        && !content_trim.is_empty()
                        && !content_trim.contains('\n')
                    {
                        let underline = if lvl == 1 { '=' } else { '-' };
                        let ulen = content_trim.chars().count().max(3);
                        self.write_prefix();
                        self.out.push_str(content_trim);
                        self.write_line_sep();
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
                            self.out.push_str(content_trim);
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
                    self.write_prefixed_lines(trimmed);
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"hr") {
                    self.write_prefix();
                    self.out.push_str("---");
                    self.write_line_sep();
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"pre") {
                    self.emit_pre(idx, &ev);
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"blockquote") {
                    self.prefix_stack.push(String::from("> "));
                    self.emit_blocks_range(ev.children_start, ev.end, depth + 1);
                    self.prefix_stack.pop();
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"ul") {
                    self.emit_list(idx, &ev, false, depth + 1);
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"ol") {
                    self.emit_list(idx, &ev, true, depth + 1);
                    true
                } else if ev.tag.eq_ignore_ascii_case(b"table") {
                    self.emit_table(&ev, depth + 1)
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
                    self.emit_blocks_range(ev.children_start, ev.end, depth + 1);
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
                    self.write_prefixed_lines(trimmed);
                    true
                }
            }
            _ => false,
        }
    }

    fn write_prefixed_lines(&mut self, text: &str) {
        for line in text.split('\n') {
            if line.is_empty() {
                self.emit_blank_sep(true);
            } else {
                self.write_prefix();
                self.out.push_str(line);
                self.write_line_sep();
            }
        }
    }

    fn emit_pre(&mut self, idx: usize, ev: &ElemView<'a>) {
        let mut lang_raw = "";
        let mut extra_raw = "";
        let mut body = String::new();
        let mut cur = ev.children_start;
        while cur < ev.end {
            if let Some(cv) = self.elem_view(cur)
                && cv.tag.eq_ignore_ascii_case(b"code")
            {
                if let Some(cls) = attr_get(&cv.attrs, b"class")
                    && let Some(rest) = cls.strip_prefix(b"language-")
                {
                    lang_raw = core::str::from_utf8(rest).unwrap_or("");
                }
                if let Some(info) = attr_get(&cv.attrs, b"data-info") {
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
        if style == Some(FactStyle::Block)
            && lang.is_empty()
            && extra.is_empty()
            && !body.is_empty()
        {
            for line in body.trim_end_matches('\n').split('\n') {
                self.write_prefix();
                self.out.push_str("    ");
                self.out.push_str(line);
                self.write_line_sep();
            }
            return;
        }
        let info_has_backtick = lang.contains('`') || extra.contains('`');
        let fence_ch = if style == Some(FactStyle::Folded) || info_has_backtick {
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
            for line in body.trim_end_matches('\n').split('\n') {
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

    fn emit_list(&mut self, idx: usize, ev: &ElemView<'a>, ordered: bool, depth: usize) {
        if depth > self.max_depth {
            return;
        }
        let loose = matches!(self.style_of(idx), Some(FactStyle::Block));
        let mut num = if ordered {
            attr_get(&ev.attrs, b"start")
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
                && attr_get(&iv.attrs, b"type") == Some(b"checkbox")
            {
                task_prefix = if iv.attrs.iter().any(|&(k, _)| k == b"checked") {
                    "[x] "
                } else {
                    "[ ] "
                };
                body_start = self.next_child(body_start);
            }
            if self.has_block_child(body_start, lv.end) {
                let mut inner = String::new();
                let mut sink_buf = Vec::new();
                {
                    let mut sub = MarkupSerializer {
                        tape: self.tape,
                        facts: self.facts,
                        out: &mut inner,
                        writer: &mut sink_buf,
                        bytes_written: 0,
                        io_err: None,
                        max_depth: self.max_depth,
                        prefix_stack: Vec::new(),
                        scratch: Vec::new(),
                    };
                    sub.emit_blocks_range(body_start, lv.end, depth + 1);
                }
                if !sink_buf.is_empty() {
                    let mut full = String::from_utf8_lossy(&sink_buf).into_owned();
                    full.push_str(&inner);
                    inner = full;
                }
                self.emit_list_item_lines(&prefix, &indent, task_prefix, &inner);
            } else {
                let mut inner = String::new();
                self.render_inlines_into(body_start, lv.end, depth + 1, false, &mut inner);
                self.emit_list_item_lines(&prefix, &indent, task_prefix, &inner);
            }
            cur = self.next_child(cur);
        }
    }

    fn emit_list_item_lines(&mut self, prefix: &str, indent: &str, task_prefix: &str, inner: &str) {
        let trimmed = inner.trim_end_matches('\n');
        let mut lines = trimmed.split('\n');
        if let Some(first_line) = lines.next() {
            self.write_prefix();
            self.out.push_str(prefix);
            self.out.push_str(task_prefix);
            self.out.push_str(first_line.trim_start());
            self.write_line_sep();
            for cont in lines {
                if cont.is_empty() {
                    self.emit_blank_sep(true);
                } else {
                    self.write_prefix();
                    self.out.push_str(indent);
                    self.out.push_str(cont);
                    self.write_line_sep();
                }
            }
        } else {
            self.write_prefix();
            self.out.push_str(prefix);
            self.out.push_str(task_prefix);
            self.write_line_sep();
        }
    }

    fn emit_table(&mut self, ev: &ElemView<'a>, depth: usize) -> bool {
        let mut header: Vec<(String, &'static str)> = Vec::new();
        let mut body_rows: Vec<Vec<String>> = Vec::new();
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
                        let mut cc = rv.children_start;
                        while cc < rv.end {
                            if let Some(cv) = self.elem_view(cc)
                                && tag_is_any(cv.tag, &[b"th", b"td"])
                            {
                                let mut txt = String::new();
                                self.render_inlines_into(
                                    cv.children_start,
                                    cv.end,
                                    depth + 1,
                                    false,
                                    &mut txt,
                                );
                                header.push((String::from(txt.trim()), align_sep(&cv.attrs)));
                            }
                            cc = self.next_child(cc);
                        }
                        break;
                    }
                    rc = self.next_child(rc);
                }
            } else if sv.tag.eq_ignore_ascii_case(b"tbody") {
                let mut rc = sv.children_start;
                while rc < sv.end {
                    if let Some(rv) = self.elem_view(rc)
                        && rv.tag.eq_ignore_ascii_case(b"tr")
                    {
                        let mut row = Vec::new();
                        let mut cc = rv.children_start;
                        while cc < rv.end {
                            if let Some(cv) = self.elem_view(cc)
                                && tag_is_any(cv.tag, &[b"td", b"th"])
                            {
                                let mut txt = String::new();
                                self.render_inlines_into(
                                    cv.children_start,
                                    cv.end,
                                    depth + 1,
                                    false,
                                    &mut txt,
                                );
                                row.push(String::from(txt.trim()));
                            }
                            cc = self.next_child(cc);
                        }
                        body_rows.push(row);
                    }
                    rc = self.next_child(rc);
                }
            } else if sv.tag.eq_ignore_ascii_case(b"tr") {
                let mut row = Vec::new();
                let mut cc = sv.children_start;
                let mut is_hdr = false;
                while cc < sv.end {
                    if let Some(cv) = self.elem_view(cc)
                        && tag_is_any(cv.tag, &[b"td", b"th"])
                    {
                        if cv.tag.eq_ignore_ascii_case(b"th") {
                            is_hdr = true;
                        }
                        let mut txt = String::new();
                        self.render_inlines_into(
                            cv.children_start,
                            cv.end,
                            depth + 1,
                            false,
                            &mut txt,
                        );
                        row.push((String::from(txt.trim()), align_sep(&cv.attrs)));
                    }
                    cc = self.next_child(cc);
                }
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
        self.write_prefix();
        self.out.push('|');
        for (h, _) in &header {
            self.out.push(' ');
            push_escaped_cell_inner(self.out, h, false);
            self.out.push_str(" |");
        }
        self.write_line_sep();
        self.write_prefix();
        self.out.push('|');
        for (_, sep) in &header {
            self.out.push(' ');
            self.out.push_str(sep);
            self.out.push_str(" |");
        }
        self.write_line_sep();
        for row in body_rows {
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

    fn render_inlines_into(
        &self,
        start: usize,
        end: usize,
        depth: usize,
        in_link_label: bool,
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
                        push_escaped_md_text(buf, t, in_link_label);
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
                            let m = if self.style_of(cur) == Some(FactStyle::Double) {
                                "_"
                            } else {
                                "*"
                            };
                            buf.push_str(m);
                            self.render_inlines_into(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                in_link_label,
                                buf,
                            );
                            buf.push_str(m);
                        } else if tag_is_any(ev.tag, &[b"strong", b"b"]) {
                            let m = if self.style_of(cur) == Some(FactStyle::Double) {
                                "__"
                            } else {
                                "**"
                            };
                            buf.push_str(m);
                            self.render_inlines_into(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                in_link_label,
                                buf,
                            );
                            buf.push_str(m);
                        } else if tag_is_any(ev.tag, &[b"del", b"s"]) {
                            buf.push_str("~~");
                            self.render_inlines_into(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                in_link_label,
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
                        } else if ev.tag.eq_ignore_ascii_case(b"a") {
                            let href = attr_get(&ev.attrs, b"href")
                                .and_then(|b| core::str::from_utf8(b).ok())
                                .unwrap_or("");
                            let title = attr_get(&ev.attrs, b"title")
                                .and_then(|b| core::str::from_utf8(b).ok());
                            buf.push('[');
                            self.render_inlines_into(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                true,
                                buf,
                            );
                            buf.push_str("](");
                            push_md_url(buf, href);
                            if let Some(t) = title {
                                buf.push_str(" \"");
                                push_escaped_title(buf, t);
                                buf.push('"');
                            }
                            buf.push(')');
                        } else if ev.tag.eq_ignore_ascii_case(b"img") {
                            let src = attr_get(&ev.attrs, b"src")
                                .and_then(|b| core::str::from_utf8(b).ok())
                                .unwrap_or("");
                            let alt = attr_get(&ev.attrs, b"alt")
                                .and_then(|b| core::str::from_utf8(b).ok())
                                .unwrap_or("");
                            let title = attr_get(&ev.attrs, b"title")
                                .and_then(|b| core::str::from_utf8(b).ok());
                            buf.push_str("![");
                            push_escaped_alt(buf, alt);
                            buf.push_str("](");
                            push_md_url(buf, src);
                            if let Some(t) = title {
                                buf.push_str(" \"");
                                push_escaped_title(buf, t);
                                buf.push('"');
                            }
                            buf.push(')');
                        } else {
                            self.render_inlines_into(
                                ev.children_start,
                                ev.end,
                                depth + 1,
                                in_link_label,
                                buf,
                            );
                        }
                    }
                }
                _ => {}
            }
            cur = self.next_child(cur);
        }
        let _ = &self.scratch;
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

fn align_sep(attrs: &[(&[u8], &[u8])]) -> &'static str {
    match attr_get(attrs, b"align") {
        Some(b"left") => ":---",
        Some(b"center") => ":---:",
        Some(b"right") => "---:",
        _ => "---",
    }
}

fn attr_get<'a>(attrs: &[(&'a [u8], &'a [u8])], name: &[u8]) -> Option<&'a [u8]> {
    attrs
        .iter()
        .find(|&&(k, _)| k.eq_ignore_ascii_case(name))
        .map(|&(_, v)| v)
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

/// Escapes Markdown metacharacters inside `NodeKind::Text` so literal `*`, `` ` ``, `[`, `]`,
/// `\`, `~`, and `<` survive Markdown roundtripping. Always escapes `]` inside link labels.
#[inline]
fn push_escaped_md_text(out: &mut String, text: &str, in_link_label: bool) {
    let bytes = text.as_bytes();
    let needs = bytes
        .iter()
        .any(|&b| matches!(b, b'\\' | b'*' | b'`' | b'[' | b']' | b'~' | b'<'));
    if !needs {
        out.push_str(text);
        return;
    }
    for ch in text.chars() {
        match ch {
            '\\' | '*' | '`' | '[' | ']' | '~' | '<' => {
                out.push('\\');
                out.push(ch);
            }
            c => out.push(c),
        }
    }
    let _ = in_link_label;
}

fn has_unbalanced_parens(s: &str) -> bool {
    let mut depth = 0i32;
    for b in s.bytes() {
        match b {
            b'(' => depth += 1,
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

fn push_md_url(out: &mut String, url: &str) {
    let needs_angle =
        url.starts_with('<') || url.contains([' ', '\t', '\r', '\n']) || has_unbalanced_parens(url);
    if needs_angle {
        out.push('<');
        for ch in url.chars() {
            match ch {
                '<' | '>' => {
                    out.push('\\');
                    out.push(ch);
                }
                '\r' => out.push_str("%0D"),
                '\n' => out.push_str("%0A"),
                c => out.push(c),
            }
        }
        out.push('>');
    } else {
        out.push_str(url);
    }
}

fn push_escaped_title(out: &mut String, title: &str) {
    for ch in title.chars() {
        if ch == '"' || ch == '\\' {
            out.push('\\');
        }
        out.push(ch);
    }
}

fn push_escaped_alt(out: &mut String, alt: &str) {
    for ch in alt.chars() {
        if ch == ']' || ch == '\\' {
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

fn push_escaped_cell_inner(out: &mut String, cell: &str, escape_html: bool) {
    let mut slashes = 0usize;
    for ch in cell.chars() {
        match ch {
            '\\' => {
                slashes += 1;
                out.push('\\');
            }
            '|' => {
                for _ in 0..slashes {
                    out.push('\\');
                }
                slashes = 0;
                out.push_str("\\|");
            }
            '<' if escape_html => {
                slashes = 0;
                out.push_str("&lt;");
            }
            '>' if escape_html => {
                slashes = 0;
                out.push_str("&gt;");
            }
            '\n' => {
                slashes = 0;
                out.push_str("<br>");
            }
            '\r' => {}
            c => {
                slashes = 0;
                out.push(c);
            }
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
        pairs.sort_by(|a, b| a.0.cmp(&b.0));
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
