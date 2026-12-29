//! CommonMark / GFM block parser emitting directly into `MARKUP_TREE` [`TreeTape`] + sparse
//! [`TreeFacts`] (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::string::String;
use alloc::vec::Vec;

use crate::host::CancelToken;
use crate::model::facts::{FactKind, FactStyle, TreeFacts};
use crate::model::{
    DemandSink, MAX_SCALAR_LEN, NodeKind, NodeRole, ParseErrorKind, SinkAction, TapeSink, TreeTape,
    hash_name16, node_flags, node_ns, pack_element_lo,
};

use super::inline::{
    InlineNode, RefLinkMap, normalize_ref_label, parse_inline_table_cell, parse_inline_with_refs,
    split_dest_and_title,
};
use super::{MarkdownError, MarkdownOptions};

struct TapeOut<'src> {
    src: &'src [u8],
    sink: TapeSink<'src>,
    regs: <TapeSink<'src> as DemandSink>::Regs,
    count: u32,
    max_nodes: usize,
    facts: TreeFacts,
    finished: bool,
}

impl Drop for TapeOut<'_> {
    fn drop(&mut self) {
        if !self.finished {
            self.sink.finish_regs(self.regs);
        }
    }
}

impl<'src> TapeOut<'src> {
    fn new(src: &'src [u8], max_nodes: usize) -> Self {
        let mut sink = TapeSink::new(src);
        let regs = sink.init_regs();
        Self {
            src,
            sink,
            regs,
            count: 0,
            max_nodes,
            facts: TreeFacts::new(),
            finished: false,
        }
    }

    #[inline]
    fn src_offset(&self, bytes: &[u8]) -> Option<usize> {
        if bytes.is_empty() {
            return Some(0);
        }
        let base = self.src.as_ptr().addr();
        let ptr = bytes.as_ptr().addr();
        let end = ptr.checked_add(bytes.len())?;
        if ptr >= base && end <= base + self.src.len() {
            let off = ptr - base;
            debug_assert_eq!(&self.src[off..off + bytes.len()], bytes);
            Some(off)
        } else {
            None
        }
    }

    #[inline]
    fn check(&self, act: SinkAction) -> Result<(), MarkdownError> {
        if act == SinkAction::Continue {
            Ok(())
        } else {
            Err(match self.sink.failure_kind() {
                Some(ParseErrorKind::OutOfMemory) => MarkdownError::OutOfMemory,
                _ => MarkdownError::NodeLimitExceeded,
            })
        }
    }

    fn open_doc(&mut self) -> Result<u32, MarkdownError> {
        let idx = self.count;
        if (idx as usize) >= self.max_nodes {
            return Err(MarkdownError::NodeLimitExceeded);
        }
        let (r, act) = self
            .sink
            .on_open(self.regs, 0, NodeKind::Document, NodeRole::Value);
        self.regs = r;
        self.check(act)?;
        self.count = idx + 1;
        Ok(idx)
    }

    fn close_doc(&mut self, off: u64) -> Result<(), MarkdownError> {
        let (r, act) = self.sink.on_close(self.regs, off, NodeKind::Document);
        self.regs = r;
        self.check(act)
    }

    fn open_elem(&mut self, tag: &[u8], attrs: &[(&[u8], &[u8])]) -> Result<u32, MarkdownError> {
        let attr_count = attrs.len().min(u16::MAX as usize) as u16;
        let h16 = hash_name16(tag);
        let lo = pack_element_lo(attr_count, 0, node_ns::NONE, h16);
        let idx = self.count;
        if (idx as usize) >= self.max_nodes {
            return Err(MarkdownError::NodeLimitExceeded);
        }
        let (r, act) = self
            .sink
            .on_open(self.regs, lo, NodeKind::Element, NodeRole::Value);
        self.regs = r;
        self.check(act)?;
        self.count = idx + 1;

        self.emit_scalar(tag, NodeKind::String, NodeRole::Key, 0, h16)?;
        for &(k, v) in &attrs[..attr_count as usize] {
            let ah = hash_name16(k);
            self.emit_scalar(k, NodeKind::String, NodeRole::Key, 0, ah)?;
            self.emit_scalar(v, NodeKind::Attr, NodeRole::Value, 0, ah)?;
        }
        Ok(idx)
    }

    fn close_elem(&mut self, off: u64) -> Result<(), MarkdownError> {
        let (r, act) = self.sink.on_close(self.regs, off, NodeKind::Element);
        self.regs = r;
        self.check(act)
    }

    #[inline]
    fn set_style(&mut self, elem_idx: u32, style: FactStyle) {
        self.facts.push(elem_idx, FactKind::Style(style));
    }

    /// Zero-copy scalar emission when `bytes` points inside `self.src`; otherwise copies into
    /// the tape arena.
    #[inline]
    fn emit_scalar(
        &mut self,
        bytes: &[u8],
        kind: NodeKind,
        role: NodeRole,
        extra_flags: u16,
        h16: u16,
    ) -> Result<u32, MarkdownError> {
        if bytes.len() > MAX_SCALAR_LEN {
            return Err(MarkdownError::ScalarTooLong);
        }
        let idx = self.count;
        if (idx as usize) >= self.max_nodes {
            return Err(MarkdownError::NodeLimitExceeded);
        }
        let fl = extra_flags
            | if crate::kern::utf8::is_all_ascii(bytes) {
                node_flags::PURE_ASCII
            } else {
                0
            };
        let (r, act) = if let Some(off) = self.src_offset(bytes) {
            self.sink
                .on_scalar(self.regs, off as u64, bytes.len() as u32, kind, role, fl)
        } else {
            self.sink.on_scalar_bytes(self.regs, bytes, kind, role, fl)
        };
        self.regs = r;
        self.check(act)?;
        if h16 != 0 {
            self.sink.set_node_meta(self.regs, idx, node_ns::NONE, h16);
        }
        self.count = idx + 1;
        Ok(idx)
    }

    #[inline]
    fn emit_text(&mut self, bytes: &[u8]) -> Result<u32, MarkdownError> {
        let ws = if bytes
            .iter()
            .all(|&b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
        {
            node_flags::IS_WS_ONLY
        } else {
            0
        };
        self.emit_scalar(bytes, NodeKind::Text, NodeRole::Value, ws, 0)
    }

    #[inline]
    fn emit_comment(&mut self, bytes: &[u8]) -> Result<u32, MarkdownError> {
        self.emit_scalar(bytes, NodeKind::Comment, NodeRole::Value, 0, 0)
    }

    fn finish(
        mut self,
        close_off: u64,
    ) -> Result<(TreeTape<'src>, Option<TreeFacts>), MarkdownError> {
        self.finished = true;
        self.sink.finish_regs(self.regs);
        let mut dummy = TapeSink::new(&[]);
        core::mem::swap(&mut self.sink, &mut dummy);
        let tape = dummy.finish(close_off).map_err(|e| match e.kind {
            ParseErrorKind::OutOfMemory => MarkdownError::OutOfMemory,
            _ => MarkdownError::NodeLimitExceeded,
        })?;
        self.facts.finalize();
        let facts = core::mem::take(&mut self.facts);
        Ok((tape, (!facts.is_empty()).then_some(facts)))
    }
}

pub(crate) fn parse_markdown_tape<'src>(
    src: &'src [u8],
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
) -> Result<(TreeTape<'src>, Option<TreeFacts>), MarkdownError> {
    if cancel.is_cancelled() {
        return Err(MarkdownError::Cancelled);
    }
    if src.len() > opts.max_bytes {
        return Err(MarkdownError::ByteLimitExceeded);
    }
    let text_full = core::str::from_utf8(src).map_err(|_| MarkdownError::InvalidUtf8)?;
    // Strip optional leading UTF-8 BOM without losing `src` slice provenance.
    let text = text_full.strip_prefix('\u{FEFF}').unwrap_or(text_full);
    let lines = split_lines(text);
    let mut out = TapeOut::new(src, opts.max_nodes);
    out.open_doc()?;

    let mut pos = 0usize;
    if opts.frontmatter
        && let Some((lang, body, next_pos)) = parse_frontmatter(&lines)
    {
        out.open_elem(b"frontmatter", &[(b"lang", lang.as_bytes())])?;
        if !body.is_empty() {
            out.emit_text(body.as_bytes())?;
        }
        out.close_elem(0)?;
        pos = next_pos;
    }

    // Collect CommonMark link reference definitions (`[ref]: url "title"`) in a single pass
    // (skipping fenced code blocks).
    let (refs, is_ref_line) = collect_ref_defs(&lines[pos..]);
    let body_lines: Vec<&str> = if refs.is_empty() {
        Vec::new()
    } else {
        lines[pos..]
            .iter()
            .enumerate()
            .filter(|(idx, _)| !is_ref_line[*idx])
            .map(|(_, &l)| l)
            .collect()
    };
    let active_lines: &[&str] = if refs.is_empty() {
        &lines[pos..]
    } else {
        &body_lines
    };
    parse_blocks(active_lines, 0, opts, cancel, &refs, &mut out)?;
    out.close_doc(src.len() as u64)?;
    out.finish(src.len() as u64)
}

#[inline]
fn has_inline_markup(s: &str) -> bool {
    s.as_bytes().iter().any(|&b| {
        matches!(
            b,
            b'\\' | b'`' | b'<' | b'\n' | b'*' | b'_' | b'~' | b'!' | b'[' | b']' | b'&'
        )
    })
}

#[inline]
fn emit_inline_fast(
    input: &str,
    max_depth: usize,
    in_table_cell: bool,
    refs: Option<&RefLinkMap>,
    out: &mut TapeOut<'_>,
) -> Result<(), MarkdownError> {
    if input.is_empty() {
        return Ok(());
    }
    if !has_inline_markup(input) {
        out.emit_text(input.as_bytes())?;
        return Ok(());
    }
    let inlines = if in_table_cell {
        parse_inline_table_cell(input, max_depth, refs)
    } else {
        parse_inline_with_refs(input, max_depth, refs)
    };
    emit_inlines(&inlines, out)
}

fn collect_ref_defs(lines: &[&str]) -> (RefLinkMap, Vec<bool>) {
    let mut refs = RefLinkMap::new();
    let mut consumed = Vec::new();
    let mut in_fence: Option<(u8, usize)> = None;
    let mut i = 0usize;
    while i < lines.len() {
        let l = lines[i];
        let b = l.as_bytes();
        if let Some((fc, flen)) = in_fence {
            if is_fence_close(l, fc, flen) {
                in_fence = None;
            }
            i += 1;
            continue;
        }
        // O(1) first-byte filter: only lines starting with (<=3 spaces +) `` ` ``, `~`, or `[`
        // can open a fence or define a link reference.
        let mut p = 0usize;
        while p < b.len() && p < 3 && b[p] == b' ' {
            p += 1;
        }
        let Some(&first) = b.get(p) else {
            i += 1;
            continue;
        };
        if matches!(first, b'`' | b'~')
            && let Some((fc, flen, _, _)) = parse_fence_open(l)
        {
            in_fence = Some((fc, flen));
            i += 1;
            continue;
        }
        if first == b'['
            && let Some(after_open) = l[p..].strip_prefix('[')
            && let Some((label, rest)) = parse_ref_def_label(after_open)
            && let Some(after_colon) = rest.strip_prefix(':')
        {
            let trimmed = after_colon.trim();
            if !trimmed.is_empty()
                && let Some((dest, title)) = split_dest_and_title(trimmed)
                && !dest.is_empty()
            {
                let key = normalize_ref_label(label);
                if !key.is_empty() {
                    if consumed.is_empty() {
                        consumed.resize(lines.len(), false);
                    }
                    consumed[i] = true;
                    refs.entry(key)
                        .or_insert_with(|| (dest.into_owned(), title.map(Cow::into_owned)));
                    i += 1;
                    continue;
                }
            }
        }
        i += 1;
    }
    (refs, consumed)
}

fn parse_ref_def_label(s: &str) -> Option<(&str, &str)> {
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' if i + 1 < bytes.len() => i += 2,
            b'[' => return None,
            b']' => return Some((&s[..i], &s[i + 1..])),
            _ => i += 1,
        }
    }
    None
}

fn split_lines(text: &str) -> Vec<&str> {
    if text.is_empty() {
        return Vec::new();
    }
    text.split('\n')
        .map(|l| l.strip_suffix('\r').unwrap_or(l))
        .collect()
}

fn leading_spaces(line: &str) -> (usize, usize) {
    let mut cols = 0usize;
    let mut idx = 0usize;
    for b in line.bytes() {
        match b {
            b' ' => {
                cols += 1;
                idx += 1;
            }
            b'\t' => {
                cols += 4 - (cols % 4);
                idx += 1;
            }
            _ => break,
        }
    }
    (cols, idx)
}

fn strip_indent_cols<'a>(line: &'a str, start_col: usize, max_cols: usize) -> Cow<'a, str> {
    let mut cols = start_col;
    let mut idx = 0usize;
    let bytes = line.as_bytes();
    let target = start_col + max_cols;
    while idx < bytes.len() && cols < target {
        match bytes[idx] {
            b' ' => {
                cols += 1;
                idx += 1;
            }
            b'\t' => {
                let next = cols + (4 - (cols % 4));
                if next > target {
                    let rem = next - target;
                    let mut s = String::with_capacity(rem + line.len() - (idx + 1));
                    for _ in 0..rem {
                        s.push(' ');
                    }
                    s.push_str(&line[idx + 1..]);
                    return Cow::Owned(s);
                }
                cols = next;
                idx += 1;
            }
            _ => break,
        }
    }
    Cow::Borrowed(&line[idx..])
}

#[inline]
fn is_blank(line: &str) -> bool {
    line.bytes().all(|b| matches!(b, b' ' | b'\t'))
}

fn is_frontmatter_body_valid(lang: &str, body_lines: &[&str]) -> bool {
    if body_lines.is_empty() || is_blank(body_lines[0]) {
        return false;
    }
    let nonempty: Vec<&str> = body_lines
        .iter()
        .copied()
        .filter(|l| !is_blank(l))
        .collect();
    if nonempty.is_empty() {
        return false;
    }
    match lang {
        "json" => nonempty[0].trim_start().starts_with(['{', '[']),
        "toml" => {
            let mut in_ml: Option<&str> = None;
            for &l in &nonempty {
                if let Some(delim) = in_ml {
                    if l.contains(delim) {
                        in_ml = None;
                    }
                    continue;
                }
                let t = l.trim();
                let ok = t.starts_with('#')
                    || (t.starts_with('[') && t.ends_with(']'))
                    || t.contains('=')
                    || matches!(t, "]" | "}" | "],")
                    || l.starts_with([' ', '\t']);
                if !ok {
                    return false;
                }
                if let Some((_, val)) = t.split_once('=') {
                    let vt = val.trim_start();
                    for delim in ["\"\"\"", "'''"] {
                        if let Some(rest) = vt.strip_prefix(delim)
                            && !rest.contains(delim)
                        {
                            in_ml = Some(delim);
                            break;
                        }
                    }
                }
            }
            in_ml.is_none()
        }
        _ => {
            let mut saw_key = false;
            for &l in &nonempty {
                let t = l.trim();
                if t.starts_with('#') {
                    continue;
                }
                let is_indented = l.starts_with([' ', '\t']);
                let is_seq = t == "-" || t.starts_with("- ");
                let is_kv = t.split_once(':').is_some_and(|(k, v)| {
                    !k.is_empty()
                        && !k.starts_with(['#', '-', '>', '`'])
                        && (v.is_empty() || v.starts_with([' ', '\t']))
                });
                if is_kv {
                    saw_key = true;
                } else if !is_indented && !is_seq {
                    return false;
                }
            }
            saw_key
        }
    }
}

fn parse_frontmatter(lines: &[&str]) -> Option<(&'static str, String, usize)> {
    let first = lines.first()?.trim_end_matches([' ', '\t']);
    let (lang, close_a, close_b) = match first {
        "---" => ("yaml", "---", "..."),
        "+++" => ("toml", "+++", "+++"),
        ";;;" => ("json", ";;;", ";;;"),
        "---json" => ("json", "---", "---"),
        _ => return None,
    };
    for (idx, line) in lines.iter().enumerate().skip(1) {
        let t = line.trim_end_matches([' ', '\t']);
        if t == close_a || t == close_b {
            let body_lines = &lines[1..idx];
            if !is_frontmatter_body_valid(lang, body_lines) {
                return None;
            }
            return Some((lang, body_lines.join("\n"), idx + 1));
        }
    }
    None
}

fn parse_fence_open(line: &str) -> Option<(u8, usize, usize, &str)> {
    let (cols, idx) = leading_spaces(line);
    if cols > 3 {
        return None;
    }
    let rest = &line[idx..];
    let bytes = rest.as_bytes();
    let ch = *bytes.first()?;
    if ch != b'`' && ch != b'~' {
        return None;
    }
    let mut len = 0usize;
    while len < bytes.len() && bytes[len] == ch {
        len += 1;
    }
    if len < 3 {
        return None;
    }
    let info = rest[len..].trim();
    if ch == b'`' && info.contains('`') {
        return None;
    }
    Some((ch, len, cols, info))
}

fn is_fence_close(line: &str, ch: u8, min_len: usize) -> bool {
    let (cols, idx) = leading_spaces(line);
    if cols > 3 {
        return false;
    }
    let bytes = &line.as_bytes()[idx..];
    let mut len = 0usize;
    while len < bytes.len() && bytes[len] == ch {
        len += 1;
    }
    len >= min_len && bytes[len..].iter().all(|&b| matches!(b, b' ' | b'\t'))
}

fn split_fence_info(info: &str) -> (&str, &str) {
    let trimmed = info.trim();
    if trimmed.is_empty() {
        return ("", "");
    }
    if let Some(ws) = trimmed.find([' ', '\t']) {
        (&trimmed[..ws], trimmed[ws..].trim())
    } else {
        (trimmed, "")
    }
}

fn parse_atx_heading(line: &str) -> Option<(u8, &str)> {
    let (cols, idx) = leading_spaces(line);
    if cols > 3 {
        return None;
    }
    let rest = &line[idx..];
    let bytes = rest.as_bytes();
    let mut level = 0usize;
    while level < bytes.len() && bytes[level] == b'#' {
        level += 1;
    }
    if !(1..=6).contains(&level) {
        return None;
    }
    if level < bytes.len() && !matches!(bytes[level], b' ' | b'\t') {
        return None;
    }
    let mut content = rest[level..].trim_matches([' ', '\t']);
    let trimmed_end = content.trim_end_matches('#');
    if trimmed_end.len() < content.len()
        && (trimmed_end.is_empty() || trimmed_end.ends_with([' ', '\t']))
    {
        content = trimmed_end.trim_end_matches([' ', '\t']);
    }
    Some((level as u8, content))
}

fn parse_setext_underline(line: &str) -> Option<u8> {
    let (cols, idx) = leading_spaces(line);
    if cols > 3 {
        return None;
    }
    let rest = line[idx..].trim_end_matches([' ', '\t']);
    let ch = *rest.as_bytes().first()?;
    if ch != b'=' && ch != b'-' {
        return None;
    }
    if rest.bytes().all(|b| b == ch) {
        Some(if ch == b'=' { 1 } else { 2 })
    } else {
        None
    }
}

fn is_thematic_break(line: &str) -> bool {
    let (cols, idx) = leading_spaces(line);
    if cols > 3 {
        return false;
    }
    let mut marker = 0u8;
    let mut count = 0usize;
    for b in line[idx..].bytes() {
        match b {
            b' ' | b'\t' => {}
            b'-' | b'*' | b'_' => {
                if marker == 0 {
                    marker = b;
                } else if marker != b {
                    return false;
                }
                count += 1;
            }
            _ => return false,
        }
    }
    count >= 3
}

fn strip_blockquote_prefix(line: &str) -> Option<Cow<'_, str>> {
    let (cols, idx) = leading_spaces(line);
    if cols > 3 {
        return None;
    }
    let rest = line[idx..].strip_prefix('>')?;
    Some(strip_indent_cols(rest, cols + 1, 1))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ListMarker {
    ordered: bool,
    delim: u8,
    start: u64,
    content_cols: usize,
    after_idx: usize,
    marker_end_idx: usize,
    marker_end_col: usize,
    strip_one_col: bool,
}

fn parse_list_marker(line: &str) -> Option<ListMarker> {
    let (cols, idx) = leading_spaces(line);
    if cols > 3 {
        return None;
    }
    let rest = &line[idx..];
    let bytes = rest.as_bytes();
    let &first = bytes.first()?;
    if matches!(first, b'-' | b'+' | b'*') {
        if is_thematic_break(line) {
            return None;
        }
        let after = idx + 1;
        let (sp_cols, after_sp) = leading_spaces_from(line, after, cols + 1);
        if after_sp == line.len() {
            return Some(ListMarker {
                ordered: false,
                delim: first,
                start: 1,
                content_cols: cols + 2,
                after_idx: line.len(),
                marker_end_idx: after,
                marker_end_col: cols + 1,
                strip_one_col: false,
            });
        }
        if sp_cols == 0 {
            return None;
        }
        let (content_cols, after_idx, strip_one_col) = if sp_cols > 4 {
            (cols + 2, after, true)
        } else {
            (cols + 1 + sp_cols, after_sp, false)
        };
        return Some(ListMarker {
            ordered: false,
            delim: first,
            start: 1,
            content_cols,
            after_idx,
            marker_end_idx: after,
            marker_end_col: cols + 1,
            strip_one_col,
        });
    }
    if first.is_ascii_digit() {
        let mut dlen = 0usize;
        while dlen < bytes.len() && bytes[dlen].is_ascii_digit() && dlen < 9 {
            dlen += 1;
        }
        if dlen == 0 || dlen >= bytes.len() {
            return None;
        }
        let delim = bytes[dlen];
        if delim != b'.' && delim != b')' {
            return None;
        }
        let start = rest[..dlen].parse::<u64>().ok()?;
        let after = idx + dlen + 1;
        let (sp_cols, after_sp) = leading_spaces_from(line, after, cols + dlen + 1);
        if after_sp == line.len() {
            return Some(ListMarker {
                ordered: true,
                delim,
                start,
                content_cols: cols + dlen + 2,
                after_idx: line.len(),
                marker_end_idx: after,
                marker_end_col: cols + dlen + 1,
                strip_one_col: false,
            });
        }
        if sp_cols == 0 {
            return None;
        }
        let (content_cols, after_idx, strip_one_col) = if sp_cols > 4 {
            (cols + dlen + 2, after, true)
        } else {
            (cols + dlen + 1 + sp_cols, after_sp, false)
        };
        return Some(ListMarker {
            ordered: true,
            delim,
            start,
            content_cols,
            after_idx,
            marker_end_idx: after,
            marker_end_col: cols + dlen + 1,
            strip_one_col,
        });
    }
    None
}

fn leading_spaces_from(line: &str, start_idx: usize, start_col: usize) -> (usize, usize) {
    let mut col = start_col;
    let mut idx = start_idx;
    let bytes = line.as_bytes();
    while idx < bytes.len() {
        match bytes[idx] {
            b' ' => {
                col += 1;
                idx += 1;
            }
            b'\t' => {
                col += 4 - (col % 4);
                idx += 1;
            }
            _ => break,
        }
    }
    (col - start_col, idx)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TableAlign {
    None,
    Left,
    Center,
    Right,
}

impl TableAlign {
    fn as_attr(self) -> Option<&'static [u8]> {
        match self {
            Self::None => None,
            Self::Left => Some(b"left"),
            Self::Center => Some(b"center"),
            Self::Right => Some(b"right"),
        }
    }
}

fn split_table_row<'a>(line: &'a str) -> Vec<Cow<'a, str>> {
    let mut s = line.trim();
    if let Some(after) = s.strip_prefix('|') {
        s = after;
    }
    if s.ends_with('|') {
        let before = &s[..s.len() - 1];
        let slashes = before.bytes().rev().take_while(|&b| b == b'\\').count();
        if slashes % 2 == 0 {
            s = before;
        }
    }
    let bytes = s.as_bytes();
    let has_backtick = memchr::memchr(b'`', bytes).is_some();
    let has_backslash = memchr::memchr(b'\\', bytes).is_some();
    if !has_backtick && !has_backslash {
        return s.split('|').map(|c| Cow::Borrowed(c.trim())).collect();
    }
    let mut bt_runs: alloc::collections::BTreeMap<usize, alloc::collections::VecDeque<usize>> =
        alloc::collections::BTreeMap::new();
    if has_backtick {
        let mut p = 0usize;
        while let Some(rel) = memchr::memchr(b'`', &bytes[p..]) {
            let st = p + rel;
            p = st;
            while p < bytes.len() && bytes[p] == b'`' {
                p += 1;
            }
            bt_runs.entry(p - st).or_default().push_back(st);
        }
    }

    let mut cells = Vec::new();
    let mut cur = String::new();
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' if i + 1 < bytes.len() => {
                if bytes[i + 1] == b'|' {
                    cur.push('|');
                    i += 2;
                } else {
                    cur.push('\\');
                    let ch = s[i + 1..].chars().next().unwrap();
                    cur.push(ch);
                    i += 1 + ch.len_utf8();
                }
            }
            b'`' if has_backtick => {
                let st = i;
                while i < bytes.len() && bytes[i] == b'`' {
                    i += 1;
                }
                let rlen = i - st;
                let close = bt_runs.get_mut(&rlen).and_then(|q| {
                    while let Some(&pos) = q.front() {
                        if pos >= i {
                            return q.pop_front();
                        }
                        q.pop_front();
                    }
                    None
                });
                if let Some(c) = close {
                    cur.push_str(&s[st..c + rlen]);
                    i = c + rlen;
                } else {
                    cur.push_str(&s[st..i]);
                }
            }
            b'|' => {
                cells.push(Cow::Owned(String::from(cur.trim())));
                cur.clear();
                i += 1;
            }
            _ => {
                let ch = s[i..].chars().next().unwrap();
                cur.push(ch);
                i += ch.len_utf8();
            }
        }
    }
    cells.push(Cow::Owned(String::from(cur.trim())));
    cells
}

fn parse_table_delim(line: &str) -> Option<Vec<TableAlign>> {
    if !line.contains('-') {
        return None;
    }
    let cells = split_table_row(line);
    if cells.is_empty() || (cells.len() == 1 && !line.contains('|')) {
        return None;
    }
    let mut aligns = Vec::with_capacity(cells.len());
    for c in cells {
        let t = c.trim();
        let left = t.starts_with(':');
        let right = t.ends_with(':');
        let mut inner = t;
        if left {
            inner = &inner[1..];
        }
        if right && !inner.is_empty() {
            inner = &inner[..inner.len() - 1];
        }
        if inner.is_empty() || !inner.bytes().all(|b| b == b'-') {
            return None;
        }
        aligns.push(match (left, right) {
            (true, true) => TableAlign::Center,
            (true, false) => TableAlign::Left,
            (false, true) => TableAlign::Right,
            (false, false) => TableAlign::None,
        });
    }
    Some(aligns)
}

fn is_task_marker(line: &str) -> Option<(bool, &str)> {
    let bytes = line.as_bytes();
    if bytes.len() >= 3 && bytes[0] == b'[' && bytes[2] == b']' {
        let checked = match bytes[1] {
            b' ' => false,
            b'x' | b'X' => true,
            _ => return None,
        };
        if bytes.len() == 3 {
            return Some((checked, ""));
        }
        if matches!(bytes[3], b' ' | b'\t') {
            return Some((checked, &line[4..]));
        }
    }
    None
}

fn heading_tag(level: u8) -> &'static [u8] {
    match level {
        1 => b"h1",
        2 => b"h2",
        3 => b"h3",
        4 => b"h4",
        5 => b"h5",
        _ => b"h6",
    }
}

/// Shared block-interrupt predicate (CommonMark §4–5).
/// When `for_paragraph` is `true`, non-`1.` ordered lists do NOT interrupt paragraphs.
#[inline]
fn is_block_interrupt(line: &str, for_paragraph: bool) -> bool {
    parse_fence_open(line).is_some()
        || parse_atx_heading(line).is_some()
        || is_thematic_break(line)
        || strip_blockquote_prefix(line).is_some()
        || parse_list_marker(line).is_some_and(|m| !for_paragraph || !m.ordered || m.start == 1)
        || (leading_spaces(line).0 <= 3 && line.trim_start().starts_with("<!--"))
}

#[inline]
fn is_block_start(lines: &[&str], idx: usize) -> bool {
    let line = lines[idx];
    is_blank(line)
        || is_block_interrupt(line, true)
        || (idx + 1 < lines.len()
            && line.contains('|')
            && parse_table_delim(lines[idx + 1])
                .is_some_and(|a| a.len() == split_table_row(line).len()))
}

fn parse_blocks(
    lines: &[&str],
    depth: usize,
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
    refs: &RefLinkMap,
    out: &mut TapeOut<'_>,
) -> Result<(), MarkdownError> {
    if depth > opts.max_depth {
        return Err(MarkdownError::DepthLimitExceeded);
    }
    let ref_opt = (!refs.is_empty()).then_some(refs);
    let mut i = 0usize;
    while i < lines.len() {
        if cancel.is_cancelled() {
            return Err(MarkdownError::Cancelled);
        }
        let line = lines[i];
        if is_blank(line) {
            i += 1;
            continue;
        }

        // 1. Block-level HTML comment (`<!-- ... -->`)
        if let Some(after_ws) = line.trim_start().strip_prefix("<!--")
            && leading_spaces(line).0 <= 3
        {
            let abrupt = after_ws.strip_prefix('>').map(|r| ("", r));
            let single = abrupt.or_else(|| {
                after_ws.strip_prefix("->").map(|r| ("", r)).or_else(|| {
                    after_ws
                        .find("-->")
                        .map(|e| (&after_ws[..e], &after_ws[e + 3..]))
                })
            });
            if let Some((comment_body, rest)) = single {
                out.emit_comment(comment_body.as_bytes())?;
                let trailing = rest.trim();
                if !trailing.is_empty() {
                    out.open_elem(b"p", &[])?;
                    let inlines = parse_inline_with_refs(
                        trailing,
                        opts.max_depth.saturating_sub(depth),
                        ref_opt,
                    );
                    emit_inlines(&inlines, out)?;
                    out.close_elem(0)?;
                }
                i += 1;
                continue;
            }
            let mut body = String::from(after_ws);
            let mut trailing = "";
            i += 1;
            while i < lines.len() {
                if cancel.is_cancelled() {
                    return Err(MarkdownError::Cancelled);
                }
                if let Some(end_rel) = lines[i].find("-->") {
                    body.push('\n');
                    body.push_str(&lines[i][..end_rel]);
                    trailing = lines[i][end_rel + 3..].trim();
                    i += 1;
                    break;
                }
                body.push('\n');
                body.push_str(lines[i]);
                i += 1;
            }
            out.emit_comment(body.as_bytes())?;
            if !trailing.is_empty() {
                out.open_elem(b"p", &[])?;
                let inlines =
                    parse_inline_with_refs(trailing, opts.max_depth.saturating_sub(depth), ref_opt);
                emit_inlines(&inlines, out)?;
                out.close_elem(0)?;
            }
            continue;
        }

        // 2. Fenced code block (omit default backtick `Literal` style from `TreeFacts`)
        if let Some((fence_ch, fence_len, fence_indent, info)) = parse_fence_open(line) {
            let mut body = String::new();
            i += 1;
            let mut first = true;
            while i < lines.len() {
                if is_fence_close(lines[i], fence_ch, fence_len) {
                    i += 1;
                    break;
                }
                if !first {
                    body.push('\n');
                }
                first = false;
                body.push_str(&strip_indent_cols(lines[i], 0, fence_indent));
                i += 1;
            }
            if !first {
                body.push('\n');
            }
            let pre_idx = out.open_elem(b"pre", &[])?;
            if fence_ch != b'`' {
                out.set_style(pre_idx, FactStyle::Folded);
            }
            let (lang, extra) = split_fence_info(info);
            let mut cls = String::new();
            let mut code_attrs: [(&[u8], &[u8]); 2] = [(b"", b""), (b"", b"")];
            let mut na = 0usize;
            if !lang.is_empty() {
                cls.push_str("language-");
                cls.push_str(lang);
                code_attrs[na] = (b"class", cls.as_bytes());
                na += 1;
            }
            if !extra.is_empty() {
                code_attrs[na] = (b"data-info", extra.as_bytes());
                na += 1;
            }
            out.open_elem(b"code", &code_attrs[..na])?;
            if !body.is_empty() {
                out.emit_text(body.as_bytes())?;
            }
            out.close_elem(0)?;
            out.close_elem(0)?;
            continue;
        }

        // 3. ATX heading (omit default `Plain` style from `TreeFacts`)
        if let Some((level, content)) = parse_atx_heading(line) {
            out.open_elem(heading_tag(level), &[])?;
            emit_inline_fast(
                content,
                opts.max_depth.saturating_sub(depth),
                false,
                ref_opt,
                out,
            )?;
            out.close_elem(0)?;
            i += 1;
            continue;
        }

        // 4. Thematic break
        if is_thematic_break(line) {
            out.open_elem(b"hr", &[])?;
            out.close_elem(0)?;
            i += 1;
            continue;
        }

        // 5. Blockquote (with CommonMark §5.1 lazy continuation)
        if let Some(first_inner) = strip_blockquote_prefix(line) {
            if depth + 1 > opts.max_depth {
                return Err(MarkdownError::DepthLimitExceeded);
            }
            let mut inner_lines: Vec<Cow<'_, str>> = Vec::new();
            let mut prev_is_para =
                !is_blank(&first_inner) && !is_block_interrupt(&first_inner, true);
            inner_lines.push(first_inner);
            i += 1;
            while i < lines.len() {
                if cancel.is_cancelled() {
                    return Err(MarkdownError::Cancelled);
                }
                if let Some(sub) = strip_blockquote_prefix(lines[i]) {
                    prev_is_para = !is_blank(&sub) && !is_block_interrupt(&sub, true);
                    inner_lines.push(sub);
                    i += 1;
                } else if prev_is_para
                    && !is_block_start(lines, i)
                    && leading_spaces(lines[i]).0 < 4
                {
                    // Lazy continuation line belonging to the open paragraph inside blockquote.
                    inner_lines.push(Cow::Borrowed(lines[i]));
                    i += 1;
                } else {
                    break;
                }
            }
            let inner_refs: Vec<&str> = inner_lines.iter().map(Cow::as_ref).collect();
            out.open_elem(b"blockquote", &[])?;
            parse_blocks(&inner_refs, depth + 1, opts, cancel, refs, out)?;
            out.close_elem(0)?;
            continue;
        }

        // 6. Indented code block
        let (ind_cols, _) = leading_spaces(line);
        if ind_cols >= 4 {
            let mut body_lines: Vec<Cow<'_, str>> = Vec::new();
            while i < lines.len() {
                if is_blank(lines[i]) {
                    body_lines.push(Cow::Borrowed(""));
                    i += 1;
                } else if leading_spaces(lines[i]).0 >= 4 {
                    body_lines.push(strip_indent_cols(lines[i], 0, 4));
                    i += 1;
                } else {
                    break;
                }
            }
            while body_lines.last().is_some_and(|l| l.is_empty()) {
                body_lines.pop();
            }
            let mut body = String::new();
            for (bi, bl) in body_lines.iter().enumerate() {
                if bi > 0 {
                    body.push('\n');
                }
                body.push_str(bl);
            }
            if !body.is_empty() {
                body.push('\n');
            }
            let pre_idx = out.open_elem(b"pre", &[])?;
            out.set_style(pre_idx, FactStyle::Block);
            out.open_elem(b"code", &[])?;
            if !body.is_empty() {
                out.emit_text(body.as_bytes())?;
            }
            out.close_elem(0)?;
            out.close_elem(0)?;
            continue;
        }

        // 7. GFM Pipe Table (streaming body rows directly into `TapeOut`)
        if i + 1 < lines.len()
            && line.contains('|')
            && let Some(aligns) = parse_table_delim(lines[i + 1])
        {
            let headers = split_table_row(line);
            if headers.len() == aligns.len() {
                let col_count = aligns.len();
                out.open_elem(b"table", &[])?;
                out.open_elem(b"thead", &[])?;
                out.open_elem(b"tr", &[])?;
                for (ci, hcell) in headers.iter().enumerate() {
                    let mut attrs: Vec<(&[u8], &[u8])> = Vec::new();
                    if let Some(a) = aligns[ci].as_attr() {
                        attrs.push((b"align", a));
                    }
                    out.open_elem(b"th", &attrs)?;
                    emit_inline_fast(
                        hcell,
                        opts.max_depth.saturating_sub(depth),
                        true,
                        ref_opt,
                        out,
                    )?;
                    out.close_elem(0)?;
                }
                out.close_elem(0)?; // tr
                out.close_elem(0)?; // thead

                i += 2;
                let mut tbody_open = false;
                while i < lines.len() && !is_blank(lines[i]) {
                    if cancel.is_cancelled() {
                        return Err(MarkdownError::Cancelled);
                    }
                    if leading_spaces(lines[i]).0 >= 4 || is_block_interrupt(lines[i], false) {
                        break;
                    }
                    if !tbody_open {
                        out.open_elem(b"tbody", &[])?;
                        tbody_open = true;
                    }
                    let row = split_table_row(lines[i]);
                    out.open_elem(b"tr", &[])?;
                    for (ci, align) in aligns.iter().enumerate().take(col_count) {
                        let mut attrs: Vec<(&[u8], &[u8])> = Vec::new();
                        if let Some(a) = align.as_attr() {
                            attrs.push((b"align", a));
                        }
                        out.open_elem(b"td", &attrs)?;
                        if let Some(cell) = row.get(ci) {
                            emit_inline_fast(
                                cell,
                                opts.max_depth.saturating_sub(depth),
                                true,
                                ref_opt,
                                out,
                            )?;
                        }
                        out.close_elem(0)?;
                    }
                    out.close_elem(0)?;
                    i += 1;
                }
                if tbody_open {
                    out.close_elem(0)?;
                }
                out.close_elem(0)?; // table
                continue;
            }
        }

        // 8. Ordered / Unordered List (omit default tight `Plain` style from `TreeFacts`)
        if let Some(first_marker) = parse_list_marker(line) {
            if depth + 1 > opts.max_depth {
                return Err(MarkdownError::DepthLimitExceeded);
            }
            let mut items: Vec<Vec<Cow<'_, str>>> = Vec::new();
            let mut loose = false;
            while i < lines.len() {
                if cancel.is_cancelled() {
                    return Err(MarkdownError::Cancelled);
                }
                let Some(m) = parse_list_marker(lines[i]) else {
                    break;
                };
                if m.ordered != first_marker.ordered || m.delim != first_marker.delim {
                    break;
                }
                let mut item_lines: Vec<Cow<'_, str>> = Vec::new();
                if m.strip_one_col {
                    item_lines.push(strip_indent_cols(
                        &lines[i][m.marker_end_idx..],
                        m.marker_end_col,
                        1,
                    ));
                } else {
                    item_lines.push(Cow::Borrowed(&lines[i][m.after_idx..]));
                }
                i += 1;
                let mut saw_blank_in_item = false;
                while i < lines.len() {
                    if is_blank(lines[i]) {
                        let mut j = i + 1;
                        while j < lines.len() && is_blank(lines[j]) {
                            j += 1;
                        }
                        if j >= lines.len() {
                            i = j;
                            break;
                        }
                        if leading_spaces(lines[j]).0 >= m.content_cols {
                            item_lines.resize(item_lines.len() + (j - i), Cow::Borrowed(""));
                            saw_blank_in_item = true;
                            i = j;
                            continue;
                        }
                        if let Some(next_m) = parse_list_marker(lines[j])
                            && next_m.ordered == first_marker.ordered
                            && next_m.delim == first_marker.delim
                        {
                            loose = true;
                            i = j;
                            break;
                        }
                        i = j;
                        break;
                    }
                    if leading_spaces(lines[i]).0 >= m.content_cols {
                        item_lines.push(strip_indent_cols(lines[i], 0, m.content_cols));
                        i += 1;
                    } else if is_block_interrupt(lines[i], false)
                        || (i + 1 < lines.len()
                            && lines[i].contains('|')
                            && parse_table_delim(lines[i + 1])
                                .is_some_and(|a| a.len() == split_table_row(lines[i]).len()))
                    {
                        break;
                    } else {
                        if saw_blank_in_item {
                            break;
                        }
                        item_lines.push(Cow::Borrowed(lines[i].trim_start()));
                        i += 1;
                    }
                }
                if saw_blank_in_item {
                    loose = true;
                }
                items.push(item_lines);
            }

            let start_buf;
            let list_idx = if first_marker.ordered {
                let mut attrs: Vec<(&[u8], &[u8])> = Vec::new();
                if first_marker.start != 1 {
                    start_buf = alloc::format!("{}", first_marker.start);
                    attrs.push((b"start", start_buf.as_bytes()));
                }
                out.open_elem(b"ol", &attrs)?
            } else {
                out.open_elem(b"ul", &[])?
            };
            if loose {
                out.set_style(list_idx, FactStyle::Block);
            }

            for item in items {
                out.open_elem(b"li", &[])?;
                let mut refs_l: Vec<&str> = item.iter().map(Cow::as_ref).collect();
                let mut task: Option<bool> = None;
                if let Some(first_l) = refs_l.first().copied()
                    && let Some((checked, rest)) = is_task_marker(first_l)
                {
                    task = Some(checked);
                    refs_l[0] = rest;
                }
                if let Some(checked) = task {
                    if checked {
                        out.open_elem(
                            b"input",
                            &[
                                (b"type", b"checkbox"),
                                (b"disabled", b""),
                                (b"checked", b""),
                            ],
                        )?;
                    } else {
                        out.open_elem(b"input", &[(b"type", b"checkbox"), (b"disabled", b"")])?;
                    }
                    out.close_elem(0)?;
                }
                // Tight single-paragraph list item (including multi-line paragraphs!).
                let is_tight_single_para = !loose
                    && !refs_l.is_empty()
                    && !refs_l.iter().any(|l| is_blank(l))
                    && leading_spaces(refs_l[0]).0 < 4
                    && !is_block_interrupt(refs_l[0], false)
                    && refs_l[1..].iter().all(|l| !is_block_interrupt(l, true));
                if is_tight_single_para {
                    let joined: Cow<'_, str> = if refs_l.len() == 1 {
                        Cow::Borrowed(refs_l[0].trim())
                    } else {
                        let mut s = String::new();
                        for (li, ll) in refs_l.iter().enumerate() {
                            if li > 0 {
                                s.push('\n');
                            }
                            let t = ll.trim_start_matches([' ', '\t']);
                            if li + 1 == refs_l.len() {
                                s.push_str(t.trim_end_matches([' ', '\t']));
                            } else {
                                s.push_str(t);
                            }
                        }
                        Cow::Owned(s)
                    };
                    emit_inline_fast(
                        &joined,
                        opts.max_depth.saturating_sub(depth + 1),
                        false,
                        ref_opt,
                        out,
                    )?;
                } else {
                    parse_blocks(&refs_l, depth + 1, opts, cancel, refs, out)?;
                }
                out.close_elem(0)?; // li
            }
            out.close_elem(0)?; // ul/ol
            continue;
        }

        // 9. Paragraph or Setext heading.
        // Preserve trailing spaces on non-final lines so CommonMark §4.8 two-space `<br>` hard
        // breaks work and roundtrip losslessly; strip trailing spaces only on the final line.
        let first_line = line.trim_start_matches([' ', '\t']);
        let mut setext_level: Option<u8> = None;
        let mut extra_lines: Vec<&str> = Vec::new();
        i += 1;
        while i < lines.len() && !is_blank(lines[i]) {
            if let Some(lvl) = parse_setext_underline(lines[i]) {
                setext_level = Some(lvl);
                i += 1;
                break;
            }
            if is_block_start(lines, i) {
                break;
            }
            extra_lines.push(lines[i].trim_start_matches([' ', '\t']));
            i += 1;
        }
        let para_text: Cow<'_, str> = if extra_lines.is_empty() {
            Cow::Borrowed(first_line.trim_end_matches([' ', '\t']))
        } else {
            let mut s = String::with_capacity(
                first_line.len() + extra_lines.iter().map(|l| l.len() + 1).sum::<usize>(),
            );
            s.push_str(first_line);
            for (ei, el) in extra_lines.iter().enumerate() {
                s.push('\n');
                if ei + 1 == extra_lines.len() {
                    s.push_str(el.trim_end_matches([' ', '\t']));
                } else {
                    s.push_str(el);
                }
            }
            Cow::Owned(s)
        };
        if let Some(lvl) = setext_level {
            let h = out.open_elem(heading_tag(lvl), &[])?;
            out.set_style(h, FactStyle::Block);
        } else {
            out.open_elem(b"p", &[])?;
        }
        emit_inline_fast(
            &para_text,
            opts.max_depth.saturating_sub(depth),
            false,
            ref_opt,
            out,
        )?;
        out.close_elem(0)?;
    }
    Ok(())
}

fn emit_inlines(nodes: &[InlineNode<'_>], out: &mut TapeOut<'_>) -> Result<(), MarkdownError> {
    for node in nodes {
        match node {
            InlineNode::Text(s) => {
                if !s.is_empty() {
                    out.emit_text(s.as_bytes())?;
                }
            }
            InlineNode::Comment(c) => {
                out.emit_comment(c.as_bytes())?;
            }
            InlineNode::Break => {
                out.open_elem(b"br", &[])?;
                out.close_elem(0)?;
            }
            InlineNode::Code(c) => {
                out.open_elem(b"code", &[])?;
                if !c.is_empty() {
                    out.emit_text(c.as_bytes())?;
                }
                out.close_elem(0)?;
            }
            InlineNode::Em { style, children } => {
                let idx = out.open_elem(b"em", &[])?;
                if *style == FactStyle::Double {
                    out.set_style(idx, FactStyle::Double);
                }
                emit_inlines(children, out)?;
                out.close_elem(0)?;
            }
            InlineNode::Strong { style, children } => {
                let idx = out.open_elem(b"strong", &[])?;
                if *style == FactStyle::Double {
                    out.set_style(idx, FactStyle::Double);
                }
                emit_inlines(children, out)?;
                out.close_elem(0)?;
            }
            InlineNode::Del(children) => {
                out.open_elem(b"del", &[])?;
                emit_inlines(children, out)?;
                out.close_elem(0)?;
            }
            InlineNode::Link {
                href,
                title,
                children,
            } => {
                let mut attrs: [(&[u8], &[u8]); 2] = [(b"href", href.as_bytes()), (b"", b"")];
                let na = if let Some(t) = title {
                    attrs[1] = (b"title", t.as_bytes());
                    2
                } else {
                    1
                };
                out.open_elem(b"a", &attrs[..na])?;
                emit_inlines(children, out)?;
                out.close_elem(0)?;
            }
            InlineNode::Image { src, alt, title } => {
                let mut attrs: [(&[u8], &[u8]); 3] = [
                    (b"src", src.as_bytes()),
                    (b"alt", alt.as_bytes()),
                    (b"", b""),
                ];
                let na = if let Some(t) = title {
                    attrs[2] = (b"title", t.as_bytes());
                    3
                } else {
                    2
                };
                out.open_elem(b"img", &attrs[..na])?;
                out.close_elem(0)?;
            }
        }
    }
    Ok(())
}
