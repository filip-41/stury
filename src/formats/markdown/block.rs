//! Unified CommonMark 0.31.2 + GFM `BlockMachine<S: BlockSink>`, compact 16-byte
//! [`BlockEntry`] spine, chunk-aware `ReadAt` line framing, incremental §4.7 link-reference
//! definition state machine, flat 64-bit `GitHubSlugger` dedup table, and Stage-2
//! `classify_line_start` guard (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
#[cfg(feature = "__columnar")]
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;
use core::mem::size_of;

use crate::host::{CancelToken, ReadAt};
use crate::kern::markdown as kern_md;

use super::inline::{
    normalize_ref_label, parse_standalone_title, sanitize_nul_cow, split_dest_and_title,
    unescape_inline_cow,
};
use super::{MarkdownError, MarkdownOptions};

/// Maximum frontmatter lookahead window in bytes (64 KiB) so streaming and DOM modes agree.
pub(super) const MAX_FRONTMATTER_BYTES: usize = 64 * 1024;
/// Maximum 2-line `awaiting_dest` link-reference destination lookahead in bytes (64 KiB).
const MAX_REFDEF_LOOKAHEAD_BYTES: usize = 64 * 1024;
/// Maximum Unicode scalar values inside a CommonMark §4.7 link reference label.
pub(super) const MAX_REF_LABEL_SCALARS: usize = 999;
/// CommonMark §2.2 structural tab stop width.
pub(super) const TAB_SIZE: u32 = 4;

// ---------------------------------------------------------------------------
// Compact 16-byte Pass-1 Block Spine
// ---------------------------------------------------------------------------

/// Structural block kinds emitted by [`BlockMachine`] into `SpineData`.
#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum BlockKind {
    Section = 0,
    Heading = 1,
    Paragraph = 2,
    CodeBlock = 3,
    HtmlBlock = 4,
    HtmlComment = 5,
    BlockQuote = 6,
    Callout = 7,
    List = 8,
    ListItem = 9,
    Table = 10,
    FootnoteDef = 11,
    ThematicBreak = 12,
}

/// Flag: block is a container whose `end_or_count` is `end_block_idx: u32` for O(1) skip.
pub(super) const BLK_CONTAINER: u8 = 1 << 0;
/// Flag: leaf payload is a contiguous slice `start_or_aux..end_or_count` in source bytes.
pub(super) const BLK_CONTIGUOUS: u8 = 1 << 1;
/// Flag: leaf contains `\0` needing U+FFFD replacement per CommonMark §2.3.
pub(super) const BLK_HAS_NUL: u8 = 1 << 2;
/// Flag: list is tight (`FactStyle::LooseList` omitted).
pub(super) const BLK_IS_TIGHT: u8 = 1 << 3;
/// Flag: ordered list (`<ol>`) vs bullet (`<ul>`), or fenced code vs indented code.
pub(super) const BLK_ORDERED: u8 = 1 << 4;
/// Flag: GFM task list item (`- [ ]` or `- [x]`).
pub(super) const BLK_TASK_ITEM: u8 = 1 << 5;
/// Flag: checked GFM task list item (`- [x]` / `- [X]`).
pub(super) const BLK_TASK_CHECK: u8 = 1 << 6;
/// Flag: Setext heading (vs ATX) or tilde fence (vs backtick fence).
pub(super) const BLK_ALT_STYLE: u8 = 1 << 7;

/// Pass-1 Block Spine entry (exactly 16 bytes; 4 entries per 64-byte cache line).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub(super) struct BlockEntry {
    pub kind: BlockKind,
    pub flags: u8,
    /// Heading/Section level (`1..=6`), `CalloutKind`, `TableAlign`, or `FrontmatterKind`.
    pub aux_u8: u8,
    /// Contiguous leaf `span_start`, `first_line_span_idx`, or aux payload offset.
    pub start_or_aux: u32,
    /// Container `end_block_idx` (exclusive, for O(1) `SkipSubtree`!) or contiguous leaf `span_end`.
    pub end_or_count: u32,
    /// Extra metadata: line-span count, packed info `(start << 16 | len)`, list start, etc.
    pub extra: u32,
}

const _: () = assert!(size_of::<BlockEntry>() == 16);

/// Line slice entry populated only for multi-line container-prefixed or indented blocks.
/// MSB of `end` indicates the slice lives in `SpineData::arena` rather than `src`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub(super) struct LineSpan {
    pub start: u32,
    pub end_and_flag: u32,
}

const LINE_SPAN_IN_ARENA: u32 = 1 << 31;

const _: () = assert!(size_of::<LineSpan>() == 8);

impl LineSpan {
    #[inline(always)]
    pub(super) const fn from_src(start: u32, end: u32) -> Self {
        debug_assert!(end < LINE_SPAN_IN_ARENA);
        Self {
            start,
            end_and_flag: end,
        }
    }

    #[inline(always)]
    pub(super) const fn from_arena(start: u32, end: u32) -> Self {
        debug_assert!(end < LINE_SPAN_IN_ARENA);
        Self {
            start,
            end_and_flag: end | LINE_SPAN_IN_ARENA,
        }
    }

    #[inline(always)]
    pub(super) const fn in_arena(self) -> bool {
        (self.end_and_flag & LINE_SPAN_IN_ARENA) != 0
    }

    #[inline(always)]
    pub(super) const fn end(self) -> u32 {
        self.end_and_flag & !LINE_SPAN_IN_ARENA
    }
}

// ---------------------------------------------------------------------------
// GFM Callout, Frontmatter, HTML Block 0.31.2, and List Types
// ---------------------------------------------------------------------------

/// GFM callout alert kinds.
#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum CalloutKind {
    Note = 1,
    Tip = 2,
    Important = 3,
    Warning = 4,
    Caution = 5,
}

impl CalloutKind {
    #[inline]
    pub(super) fn as_bytes(self) -> &'static [u8] {
        match self {
            Self::Note => b"note",
            Self::Tip => b"tip",
            Self::Important => b"important",
            Self::Warning => b"warning",
            Self::Caution => b"caution",
        }
    }

    #[inline]
    pub(super) fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Note),
            2 => Some(Self::Tip),
            3 => Some(Self::Important),
            4 => Some(Self::Warning),
            5 => Some(Self::Caution),
            _ => None,
        }
    }
}

/// Checks if `line` (trimmed) is a GFM callout marker `[!NOTE|TIP|IMPORTANT|WARNING|CAUTION]`.
#[inline]
fn parse_callout_marker(line: &str) -> Option<CalloutKind> {
    let t = line.trim();
    let inner = t.strip_prefix("[!")?.strip_suffix(']')?;
    if inner.eq_ignore_ascii_case("note") {
        Some(CalloutKind::Note)
    } else if inner.eq_ignore_ascii_case("tip") {
        Some(CalloutKind::Tip)
    } else if inner.eq_ignore_ascii_case("important") {
        Some(CalloutKind::Important)
    } else if inner.eq_ignore_ascii_case("warning") {
        Some(CalloutKind::Warning)
    } else if inner.eq_ignore_ascii_case("caution") {
        Some(CalloutKind::Caution)
    } else {
        None
    }
}

/// Leading frontmatter flavor detected at byte offset 0.
#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum FrontmatterKind {
    Yaml = 0,
    Toml = 1,
    JsonSemicolon = 2,
    JsonDash = 3,
}

impl FrontmatterKind {
    #[inline]
    pub(super) fn lang(self) -> &'static str {
        match self {
            Self::Yaml => "yaml",
            Self::Toml => "toml",
            Self::JsonSemicolon | Self::JsonDash => "json",
        }
    }

    #[inline]
    pub(super) fn close_delims(self) -> (&'static str, &'static str) {
        match self {
            Self::Yaml => ("---", "..."),
            Self::Toml => ("+++", "+++"),
            Self::JsonSemicolon => (";;;", ";;;"),
            Self::JsonDash => ("---", "---"),
        }
    }

    #[inline]
    pub(super) fn open_match(line: &str) -> Option<Self> {
        let t = line.trim_end_matches([' ', '\t']);
        match t {
            "---" => Some(Self::Yaml),
            "+++" => Some(Self::Toml),
            ";;;" => Some(Self::JsonSemicolon),
            "---json" => Some(Self::JsonDash),
            _ => None,
        }
    }
}

/// CommonMark 0.31.2 §4.6 Table 63 block tag names (`search` added, `source` removed).
const HTML_BLOCK_TYPE6_TAGS: [&str; 63] = [
    "address",
    "article",
    "aside",
    "base",
    "basefont",
    "blockquote",
    "body",
    "caption",
    "center",
    "col",
    "colgroup",
    "dd",
    "details",
    "dialog",
    "dir",
    "div",
    "dl",
    "dt",
    "fieldset",
    "figcaption",
    "figure",
    "footer",
    "form",
    "frame",
    "frameset",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "head",
    "header",
    "hgroup",
    "hr",
    "html",
    "iframe",
    "legend",
    "li",
    "link",
    "main",
    "menu",
    "menuitem",
    "nav",
    "noframes",
    "ol",
    "optgroup",
    "option",
    "p",
    "param",
    "search",
    "section",
    "summary",
    "table",
    "tbody",
    "td",
    "tfoot",
    "th",
    "thead",
    "title",
    "tr",
    "track",
    "ul",
];

/// Checks if `line` (at `<= 3` leading spaces) opens a CommonMark 0.31.2 Type 1 HTML block
/// (`<pre>`, `<script>`, `<style>`, `<textarea>`).
#[inline]
fn is_html_block_type1_start(rest: &str) -> bool {
    let Some(after_lt) = rest.strip_prefix('<') else {
        return false;
    };
    let b = after_lt.as_bytes();
    for tag in [b"pre".as_slice(), b"script", b"style", b"textarea"] {
        if b.len() >= tag.len() && b[..tag.len()].eq_ignore_ascii_case(tag) {
            let term = b.get(tag.len()).copied();
            if term.is_none() || matches!(term, Some(b' ' | b'\t' | b'>')) {
                return true;
            }
        }
    }
    false
}

/// Checks if `line` contains any case-insensitive CommonMark 0.31.2 Type 1 end tag
/// (`</pre>`, `</script>`, `</style>`, `</textarea>` — cross-tag close allowed).
#[inline]
fn contains_html_block_type1_end(line: &str) -> bool {
    let bytes = line.as_bytes();
    let mut i = 0usize;
    while let Some(rel) = kern_md::memchr_byte(b'<', &bytes[i..]) {
        let p = i + rel;
        if bytes.get(p + 1) == Some(&b'/') {
            let after = &bytes[p + 2..];
            for tag in [b"pre>".as_slice(), b"script>", b"style>", b"textarea>"] {
                if after.len() >= tag.len() && after[..tag.len()].eq_ignore_ascii_case(tag) {
                    return true;
                }
            }
        }
        i = p + 1;
    }
    false
}

#[inline]
fn is_html_block_type6_start(rest: &str) -> bool {
    let Some(after_lt) = rest.strip_prefix('<') else {
        return false;
    };
    let after_slash = after_lt.strip_prefix('/').unwrap_or(after_lt);
    let bytes = after_slash.as_bytes();
    let mut end = 0usize;
    while end < bytes.len() && bytes[end].is_ascii_alphanumeric() {
        end += 1;
    }
    if end == 0 || end > 10 {
        return false;
    }
    let after = &bytes[end..];
    let ok_term =
        after.is_empty() || matches!(after[0], b' ' | b'\t' | b'>') || after.starts_with(b"/>");
    if !ok_term {
        return false;
    }
    let mut lower = [0u8; 10];
    for (i, &b) in bytes[..end].iter().enumerate() {
        lower[i] = b.to_ascii_lowercase();
    }
    let name = core::str::from_utf8(&lower[..end]).unwrap_or("");
    HTML_BLOCK_TYPE6_TAGS.binary_search(&name).is_ok()
}

/// CommonMark 0.31.2 §4.6 HTML block states (Types 1..=7).
#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum HtmlBlockType {
    Type1 = 1,
    Type2 = 2,
    Type3 = 3,
    Type4 = 4,
    Type5 = 5,
    Type6 = 6,
    Type7 = 7,
}

impl HtmlBlockType {
    /// Checks whether `line` (at `<= 3` leading spaces relative to `start_col`) opens an HTML block
    /// Types 1..=7. Returns `Some((kind, closes_on_this_line))`.
    #[inline]
    pub(super) fn match_start_at(
        line: &str,
        start_col: usize,
        allow_type7: bool,
    ) -> Option<(Self, bool)> {
        let (cols, idx) = leading_spaces_at(line, start_col);
        if cols > 3 {
            return None;
        }
        let rest = &line[idx..];
        if !rest.starts_with('<') {
            return None;
        }
        if let Some(after_c) = rest.strip_prefix("<!--") {
            let closes =
                after_c.starts_with('>') || after_c.starts_with("->") || after_c.contains("-->");
            return Some((Self::Type2, closes));
        }
        if is_html_block_type1_start(rest) {
            let closes = contains_html_block_type1_end(rest);
            return Some((Self::Type1, closes));
        }
        if rest.starts_with("<?") {
            return Some((Self::Type3, rest.contains("?>")));
        }
        if rest.starts_with("<![CDATA[") {
            return Some((Self::Type5, rest.contains("]]>")));
        }
        // CommonMark 0.31.2: Type 4 allows lowercase ASCII letters (`<!doctype html>`).
        if rest.len() >= 3 && rest.starts_with("<!") && rest.as_bytes()[2].is_ascii_alphabetic() {
            return Some((Self::Type4, rest.contains('>')));
        }
        if is_html_block_type6_start(rest) {
            return Some((Self::Type6, false));
        }
        if allow_type7 && super::inline::is_html_block_type7_line(rest) {
            return Some((Self::Type7, false));
        }
        None
    }

    #[inline]
    fn match_start(line: &str, allow_type7: bool) -> Option<(Self, bool)> {
        Self::match_start_at(line, 0, allow_type7)
    }

    /// Returns `true` if `line` terminates this open HTML block.
    #[inline]
    pub(super) fn is_end(self, line: &str) -> bool {
        match self {
            Self::Type1 => contains_html_block_type1_end(line),
            Self::Type2 => line.contains("-->"),
            Self::Type3 => line.contains("?>"),
            Self::Type4 => line.contains('>'),
            Self::Type5 => line.contains("]]>"),
            Self::Type6 | Self::Type7 => is_blank(line),
        }
    }
}

// ---------------------------------------------------------------------------
// Shared line/block syntax helpers
// ---------------------------------------------------------------------------

#[inline]
pub(super) fn is_blank(line: &str) -> bool {
    line.bytes().all(|b| matches!(b, b' ' | b'\t'))
}

#[inline]
fn leading_spaces_at(line: &str, start_col: usize) -> (usize, usize) {
    let (idx, cols) = kern_md::scan_indent(line.as_bytes(), (start_col & 3) as u32);
    (cols as usize, idx)
}

/// Strips up to `max_cols` virtual columns starting at `start_col`, returning
/// `(rem_spaces, tail, consumed_cols)` where `rem_spaces` (`0..=3`) is the number of virtual
/// spaces left over when a `\t` straddles the column boundary, and `tail` is the exact unconsumed
/// slice of `line` immediately after the consumed spaces/tabs.
#[inline]
pub(super) fn strip_indent_cols_parts(
    line: &str,
    start_col: usize,
    max_cols: usize,
) -> (u8, &str, usize) {
    if max_cols == 0 {
        return (0, line, 0);
    }
    let bytes = line.as_bytes();
    let base = start_col & 3;
    let mut col = base;
    let target = base.saturating_add(max_cols);
    let mut idx = 0usize;
    while idx < bytes.len() && col < target {
        match bytes[idx] {
            b' ' => {
                col += 1;
                idx += 1;
            }
            b'\t' => {
                let next_col = col + (4 - (col & 3));
                if next_col <= target {
                    col = next_col;
                    idx += 1;
                } else {
                    let rem_spaces = (next_col - target) as u8;
                    return (rem_spaces, &line[idx + 1..], max_cols);
                }
            }
            _ => break,
        }
    }
    (0, &line[idx..], col - base)
}

#[inline]
pub(super) fn strip_indent_cols_counted<'a>(
    line: &'a str,
    start_col: usize,
    max_cols: usize,
) -> (Cow<'a, str>, usize) {
    let (rem_spaces, tail, consumed) = strip_indent_cols_parts(line, start_col, max_cols);
    if rem_spaces == 0 {
        (Cow::Borrowed(tail), consumed)
    } else {
        let mut s = String::with_capacity(usize::from(rem_spaces) + tail.len());
        for _ in 0..rem_spaces {
            s.push(' ');
        }
        s.push_str(tail);
        (Cow::Owned(s), consumed)
    }
}

#[inline]
pub(super) fn strip_indent_cols<'a>(
    line: &'a str,
    start_col: usize,
    max_cols: usize,
) -> Cow<'a, str> {
    strip_indent_cols_counted(line, start_col, max_cols).0
}

#[inline]
fn parse_fence_open_at(line: &str, start_col: usize) -> Option<(u8, usize, usize, &str)> {
    let (cols, idx) = leading_spaces_at(line, start_col);
    if cols > 3 {
        return None;
    }
    let rest = &line[idx..];
    let bytes = rest.as_bytes();
    let ch = *bytes.first()?;
    if ch != b'`' && ch != b'~' {
        return None;
    }
    let len = kern_md::count_byte_run(bytes, ch);
    if len < 3 {
        return None;
    }
    let info = &rest[len..];
    if ch == b'`' && kern_md::memchr_byte(b'`', info.as_bytes()).is_some() {
        return None;
    }
    Some((ch, len, cols, info))
}

#[inline]
fn parse_fence_open(line: &str) -> Option<(u8, usize, usize, &str)> {
    parse_fence_open_at(line, 0)
}

#[inline]
fn is_fence_close_at(line: &str, start_col: usize, ch: u8, min_len: usize) -> bool {
    let (cols, idx) = leading_spaces_at(line, start_col);
    if cols > 3 {
        return false;
    }
    let bytes = &line.as_bytes()[idx..];
    let len = kern_md::count_byte_run(bytes, ch);
    len >= min_len && bytes[len..].iter().all(|&b| matches!(b, b' ' | b'\t'))
}

#[inline]
/// Parses an ATX heading returning `(level, content, title_byte_offset_in_line)`.
fn parse_atx_heading_with_off_at(line: &str, start_col: usize) -> Option<(u8, &str, usize)> {
    let (cols, idx) = leading_spaces_at(line, start_col);
    if cols > 3 {
        return None;
    }
    let rest = &line[idx..];
    let bytes = rest.as_bytes();
    if bytes.first() != Some(&b'#') {
        return None;
    }
    let level = kern_md::count_byte_run(bytes, b'#');
    if !(1..=6).contains(&level) {
        return None;
    }
    if level < bytes.len() && !matches!(bytes[level], b' ' | b'\t') {
        return None;
    }
    let after_hash = &rest[level..];
    let lead_trimmed = after_hash.trim_start_matches([' ', '\t']);
    let mut content = lead_trimmed.trim_end_matches([' ', '\t']);
    let trimmed_end = content.trim_end_matches('#');
    if trimmed_end.len() < content.len()
        && (trimmed_end.is_empty() || trimmed_end.ends_with([' ', '\t']))
    {
        content = trimmed_end.trim_end_matches([' ', '\t']);
    }
    let content_off = idx + level + (after_hash.len() - lead_trimmed.len());
    Some((level as u8, content, content_off))
}

fn parse_atx_heading_at(line: &str, start_col: usize) -> Option<(u8, &str)> {
    parse_atx_heading_with_off_at(line, start_col).map(|(lvl, content, _)| (lvl, content))
}

#[inline]
fn parse_setext_underline_at(line: &str, start_col: usize) -> Option<u8> {
    let (cols, idx) = leading_spaces_at(line, start_col);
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

#[inline]
fn parse_setext_underline(line: &str) -> Option<u8> {
    parse_setext_underline_at(line, 0)
}

#[inline]
fn is_thematic_break_at(line: &str, start_col: usize) -> bool {
    let (cols, idx) = leading_spaces_at(line, start_col);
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

#[inline]
fn is_thematic_break(line: &str) -> bool {
    is_thematic_break_at(line, 0)
}

#[inline]
pub(super) fn strip_blockquote_prefix_at(
    line: &str,
    start_col: usize,
) -> Option<(Cow<'_, str>, usize)> {
    let (cols, idx) = leading_spaces_at(line, start_col);
    if cols > 3 {
        return None;
    }
    let rest = line[idx..].strip_prefix('>')?;
    let after_gt_col = start_col + cols + 1;
    let (stripped, consumed) = strip_indent_cols_counted(rest, after_gt_col, 1);
    Some((stripped, after_gt_col + consumed))
}

#[inline]
fn strip_indent_cols_cow_counted<'a>(
    cur: Cow<'a, str>,
    start_col: usize,
    max_cols: usize,
) -> (Cow<'a, str>, usize) {
    match cur {
        Cow::Borrowed(s) => strip_indent_cols_counted(s, start_col, max_cols),
        Cow::Owned(s) => {
            let (sub, consumed) = strip_indent_cols_counted(&s, start_col, max_cols);
            let out = match sub {
                Cow::Borrowed(b) if b.len() == s.len() => Cow::Owned(s),
                other => Cow::Owned(other.into_owned()),
            };
            (out, consumed)
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct ListMarker {
    pub ordered: bool,
    pub delim: u8,
    pub start: u32,
    pub content_cols: usize,
    pub after_idx: usize,
    pub marker_end_idx: usize,
    pub marker_end_col: usize,
    pub strip_one_col: bool,
    pub next_col: usize,
}

#[inline]
pub(super) fn parse_list_marker_at(line: &str, start_col: usize) -> Option<ListMarker> {
    let (cols, idx) = leading_spaces_at(line, start_col);
    if cols > 3 {
        return None;
    }
    let rest = &line[idx..];
    let bytes = rest.as_bytes();
    let first = *bytes.first()?;
    if matches!(first, b'-' | b'+' | b'*') {
        if bytes.len() > 1 && !matches!(bytes[1], b' ' | b'\t') {
            return None;
        }
        let marker_end_col = start_col + cols + 1;
        let mut after_col = marker_end_col;
        let mut j = 1usize;
        while j < bytes.len() && matches!(bytes[j], b' ' | b'\t') {
            after_col += if bytes[j] == b' ' {
                1
            } else {
                4 - (after_col & 3)
            };
            j += 1;
        }
        let spaces = after_col - marker_end_col;
        let (content_cols, after_idx, strip_one_col, next_col) = if j == bytes.len() || spaces >= 5
        {
            (cols + 2, idx + 1, true, marker_end_col + 1)
        } else {
            (cols + 1 + spaces, idx + j, false, after_col)
        };
        return Some(ListMarker {
            ordered: false,
            delim: first,
            start: 1,
            content_cols,
            after_idx,
            marker_end_idx: idx + 1,
            marker_end_col,
            strip_one_col,
            next_col,
        });
    }
    if first.is_ascii_digit() {
        let mut dlen = 0usize;
        let mut val = 0u32;
        while dlen < bytes.len() && bytes[dlen].is_ascii_digit() && dlen < 9 {
            val = val * 10 + u32::from(bytes[dlen] - b'0');
            dlen += 1;
        }
        if dlen == 0 || dlen >= bytes.len() {
            return None;
        }
        let delim = bytes[dlen];
        if !matches!(delim, b'.' | b')') {
            return None;
        }
        if dlen + 1 < bytes.len() && !matches!(bytes[dlen + 1], b' ' | b'\t') {
            return None;
        }
        let marker_end_col = start_col + cols + dlen + 1;
        let mut after_col = marker_end_col;
        let mut j = dlen + 1;
        while j < bytes.len() && matches!(bytes[j], b' ' | b'\t') {
            after_col += if bytes[j] == b' ' {
                1
            } else {
                4 - (after_col & 3)
            };
            j += 1;
        }
        let spaces = after_col - marker_end_col;
        let (content_cols, after_idx, strip_one_col, next_col) = if j == bytes.len() || spaces >= 5
        {
            (cols + dlen + 2, idx + dlen + 1, true, marker_end_col + 1)
        } else {
            (cols + dlen + 1 + spaces, idx + j, false, after_col)
        };
        return Some(ListMarker {
            ordered: true,
            delim,
            start: val,
            content_cols,
            after_idx,
            marker_end_idx: idx + dlen + 1,
            marker_end_col,
            strip_one_col,
            next_col,
        });
    }
    None
}

/// Checks if `line` (at `<= 3` leading spaces relative to `start_col`) starts a GFM footnote
/// definition `[^label]: rest`, returning `(label, after_colon, after_colon_col)`.
#[inline]
fn parse_footnote_def_start_at(line: &str, start_col: usize) -> Option<(&str, &str, usize)> {
    let (cols, p) = leading_spaces_at(line, start_col);
    if cols > 3 {
        return None;
    }
    let rest = line[p..].strip_prefix("[^")?;
    let bytes = rest.as_bytes();
    let mut i = 0usize;
    let mut scalars = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b']' => {
                if i == 0 {
                    return None;
                }
                let after = rest[i + 1..].strip_prefix(':')?;
                let after_colon_col = start_col + cols + 2 + scalars + 2;
                return Some((&rest[..i], after, after_colon_col));
            }
            b' ' | b'\t' | b'\n' | b'\r' | b'[' => return None,
            b => {
                if (b & 0xC0) != 0x80 {
                    scalars += 1;
                    if scalars > MAX_REF_LABEL_SCALARS {
                        return None;
                    }
                }
                i += 1;
            }
        }
    }
    None
}

#[inline]
fn parse_footnote_def_start(line: &str) -> Option<(&str, &str)> {
    parse_footnote_def_start_at(line, 0).map(|(lbl, after, _)| (lbl, after))
}

/// Parses a CommonMark §4.7 `[label]:` prefix (excluding `[^...]` footnote definitions, capped
/// at 999 Unicode scalar values inside brackets). Returns `(normalized_label, tail_after_colon)`.
fn parse_ref_label_colon(rest: &str) -> Option<(String, &str)> {
    let after_open = rest.strip_prefix('[')?;
    if after_open.starts_with('^') {
        return None;
    }
    let bytes = after_open.as_bytes();
    let mut i = 0usize;
    let mut chars = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' if i + 1 < bytes.len() => {
                chars += 1;
                if (bytes[i + 1] & 0xC0) != 0x80 {
                    chars += 1;
                }
                i += 2;
                if chars > MAX_REF_LABEL_SCALARS {
                    return None;
                }
            }
            b'[' => return None,
            b']' => {
                let after_colon = after_open[i + 1..].strip_prefix(':')?;
                let norm = normalize_ref_label(&after_open[..i]);
                if norm.is_empty() {
                    return None;
                }
                return Some((norm, after_colon));
            }
            b => {
                if (b & 0xC0) != 0x80 {
                    chars += 1;
                    if chars > MAX_REF_LABEL_SCALARS {
                        return None;
                    }
                }
                i += 1;
            }
        }
    }
    None
}

/// Parses a GFM task list item prefix (`[ ] `, `[x] `, `[X] `).
#[inline]
pub(super) fn is_task_marker(line: &str) -> Option<(bool, &str)> {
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

/// Column alignment in a GFM pipe table.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum TableAlign {
    None = 0,
    Left = 1,
    Center = 2,
    Right = 3,
}

impl TableAlign {
    #[inline]
    pub(super) fn as_attr(self) -> Option<&'static [u8]> {
        match self {
            Self::None => None,
            Self::Left => Some(b"left"),
            Self::Center => Some(b"center"),
            Self::Right => Some(b"right"),
        }
    }
}

/// Splits a GFM table row slice into trimmed `(start, end)` byte spans per cell, honoring escaped
/// `\|` per GFM §4.10. Used by the lossless Markdown CST builder.
#[cfg(feature = "cst")]
pub(super) fn split_table_row_spans(bytes: &[u8]) -> Vec<(usize, usize)> {
    let mut lo = 0usize;
    let mut hi = bytes.len();
    while lo < hi && matches!(bytes[lo], b' ' | b'\t') {
        lo += 1;
    }
    while hi > lo && matches!(bytes[hi - 1], b' ' | b'\t') {
        hi -= 1;
    }
    if lo < hi && bytes[lo] == b'|' {
        lo += 1;
    }
    if hi > lo && bytes[hi - 1] == b'|' && !(hi >= lo + 2 && bytes[hi - 2] == b'\\') {
        hi -= 1;
    }
    let trim = |mut s: usize, mut e: usize| {
        while s < e && matches!(bytes[s], b' ' | b'\t') {
            s += 1;
        }
        while e > s && matches!(bytes[e - 1], b' ' | b'\t') {
            e -= 1;
        }
        (s, e)
    };
    let mut cells = Vec::new();
    let (mut cell_s, mut i) = (lo, lo);
    while i < hi {
        if bytes[i] == b'\\' && i + 1 < hi && bytes[i + 1] == b'|' {
            i += 2;
        } else if bytes[i] == b'|' {
            cells.push(trim(cell_s, i));
            i += 1;
            cell_s = i;
        } else {
            i += 1;
        }
    }
    cells.push(trim(cell_s, hi));
    cells
}

/// Splits a GFM table row into cell slices, honoring escaped `\|` per GFM §4.10 Example 200.
/// Uses a zero-allocation fast path when no `\` appears.
pub(super) fn split_table_row<'a>(line: &'a str) -> Vec<Cow<'a, str>> {
    let mut s = line.trim();
    if let Some(after) = s.strip_prefix('|') {
        s = after;
    }
    if let Some(before) = s.strip_suffix('|')
        && !before.ends_with('\\')
    {
        s = before;
    }
    let bytes = s.as_bytes();
    if kern_md::memchr_byte(b'\\', bytes).is_none() {
        return s.split('|').map(|c| Cow::Borrowed(c.trim())).collect();
    }
    // Split on unescaped `|` bytes per GFM §4.10 (`cmark-gfm`): ONLY `\|` escapes a pipe,
    // including inside backtick code spans; unescape `\|` -> `|` uniformly before inline parsing.
    let mut cells = Vec::new();
    let mut cur = String::new();
    let mut start = 0usize;
    let mut i = 0usize;
    let mut saw_pipe_escape = false;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 1 < bytes.len() && bytes[i + 1] == b'|' {
            saw_pipe_escape = true;
            i += 2;
        } else if bytes[i] == b'|' {
            if !saw_pipe_escape {
                cells.push(Cow::Borrowed(s[start..i].trim()));
            } else {
                push_unescaped_table_pipes(&s[start..i], &mut cur);
                cells.push(Cow::Owned(String::from(cur.trim())));
                cur.clear();
                saw_pipe_escape = false;
            }
            i += 1;
            start = i;
        } else {
            i += 1;
        }
    }
    if !saw_pipe_escape {
        cells.push(Cow::Borrowed(s[start..].trim()));
    } else {
        push_unescaped_table_pipes(&s[start..], &mut cur);
        cells.push(Cow::Owned(String::from(cur.trim())));
    }
    cells
}

/// Unescapes every `\|` -> `|` per GFM §4.10 (`cmark-gfm`) before inline parsing.
fn push_unescaped_table_pipes(cell: &str, out: &mut String) {
    let bytes = cell.as_bytes();
    let mut start = 0usize;
    let mut i = 0usize;
    while let Some(rel) = kern_md::memchr_byte(b'\\', &bytes[i..]) {
        let pos = i + rel;
        if bytes.get(pos + 1) == Some(&b'|') {
            out.push_str(&cell[start..pos]);
            out.push('|');
            i = pos + 2;
            start = i;
        } else {
            i = pos + 1;
        }
    }
    out.push_str(&cell[start..]);
}

/// Direct delimiter-first GFM table separator validator (zero heap allocation on non-tables).
pub(super) fn parse_table_delim(line: &str) -> Option<Vec<TableAlign>> {
    let bytes = line.as_bytes();
    // Fast reject: valid delimiter rows contain ONLY `|`, `-`, `:`, `' '`, `'\t'` and at least one `-`.
    let mut has_dash = false;
    let mut has_pipe = false;
    for &b in bytes {
        match b {
            b'-' => has_dash = true,
            b'|' => has_pipe = true,
            b':' | b' ' | b'\t' => {}
            _ => return None,
        }
    }
    if !has_dash {
        return None;
    }
    let mut s = line.trim_matches([' ', '\t']);
    if let Some(after) = s.strip_prefix('|') {
        s = after;
    }
    if let Some(before) = s.strip_suffix('|') {
        s = before;
    }
    if !has_pipe {
        // Single-column delimiter without `|` is NOT a GFM table.
        return None;
    }
    let mut aligns = Vec::new();
    for part in s.split('|') {
        let t = part.trim_matches([' ', '\t']);
        if t.is_empty() {
            return None;
        }
        let left = t.starts_with(':');
        let right = t.ends_with(':');
        let mut inner = if left { &t[1..] } else { t };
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
    (!aligns.is_empty()).then_some(aligns)
}

/// Counts GFM table header cells quickly without allocating a `Vec`.
#[inline]
fn count_table_cells(line: &str) -> usize {
    let mut s = line.trim();
    if s.is_empty() {
        return 0;
    }
    if let Some(after) = s.strip_prefix('|') {
        s = after;
    }
    if let Some(before) = s.strip_suffix('|')
        && !before.ends_with('\\')
    {
        s = before;
    }
    let bytes = s.as_bytes();
    let mut count = 1usize;
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 1 < bytes.len() && bytes[i + 1] == b'|' {
            i += 2;
        } else if bytes[i] == b'|' {
            count += 1;
            i += 1;
        } else {
            i += 1;
        }
    }
    count
}

/// Zero-allocation fast-path splitter for clean code-fence info strings (no `\`, `&`, `\0`, `,`).
#[inline]
pub(super) fn split_fence_info_fast(info: &str) -> Option<(&str, &str)> {
    let trimmed = info.trim_matches([' ', '\t']);
    if trimmed.is_empty() {
        return Some(("", ""));
    }
    let bytes = trimmed.as_bytes();
    if kern_md::memchr3_byte(b'\\', b'&', 0, bytes).is_some()
        || kern_md::memchr_byte(b',', bytes).is_some()
    {
        return None;
    }
    match kern_md::memchr2_byte(b' ', b'\t', bytes) {
        Some(ws) => Some((&trimmed[..ws], trimmed[ws..].trim_matches([' ', '\t']))),
        None => Some((trimmed, "")),
    }
}

/// Splits a code-fence info string into `(lang, extra)` after CommonMark unescaping,
/// splitting on both whitespace and commas (`"rust,no_run"` -> `("rust", "no_run")`).
pub(super) fn split_fence_info(info: &str) -> (String, String) {
    let trimmed = info.trim_matches([' ', '\t']);
    if trimmed.is_empty() {
        return (String::new(), String::new());
    }
    let unescaped = sanitize_nul_cow(unescape_inline_cow(trimmed));
    let s = unescaped.trim_matches([' ', '\t']);
    if s.is_empty() {
        return (String::new(), String::new());
    }
    let (head, ws_tail) = match s.find([' ', '\t']) {
        Some(ws) => (&s[..ws], s[ws..].trim_matches([' ', '\t'])),
        None => (s, ""),
    };
    if let Some(comma) = head.find(',') {
        let lang = &head[..comma];
        let after_comma = head[comma + 1..].trim_start_matches(',');
        let extra = match (after_comma.is_empty(), ws_tail.is_empty()) {
            (true, true) => String::new(),
            (false, true) => String::from(after_comma),
            (true, false) => String::from(ws_tail),
            (false, false) => {
                let mut e = String::with_capacity(after_comma.len() + 1 + ws_tail.len());
                e.push_str(after_comma);
                e.push(' ');
                e.push_str(ws_tail);
                e
            }
        };
        (String::from(lang), extra)
    } else {
        (String::from(head), String::from(ws_tail))
    }
}

/// Validates leading frontmatter payload bytes so thematic breaks are not misclassified.
pub(super) fn is_frontmatter_body_valid(lang: &str, body_lines: &[&str]) -> bool {
    if body_lines.is_empty() {
        return false;
    }
    let mut first_nonempty: Option<&str> = None;
    for &l in body_lines {
        if !is_blank(l) {
            first_nonempty = Some(l);
            break;
        }
    }
    let Some(first_ne) = first_nonempty else {
        return false;
    };
    match lang {
        "json" => first_ne.trim_start().starts_with(['{', '[']),
        "toml" => {
            let mut in_ml: Option<&str> = None;
            let mut bracket_depth: usize = 0;
            for &l in body_lines {
                if is_blank(l) {
                    continue;
                }
                if let Some(delim) = in_ml {
                    if l.contains(delim) {
                        in_ml = None;
                    }
                    continue;
                }
                let t = l.trim();
                let ok = bracket_depth > 0
                    || t.starts_with('#')
                    || (t.starts_with('[') && t.ends_with(']'))
                    || t.contains('=')
                    || matches!(t, "]" | "}" | "],")
                    || l.starts_with([' ', '\t']);
                if !ok {
                    return false;
                }
                let scan_part = if bracket_depth == 0 {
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
                        if in_ml.is_some() { "" } else { vt }
                    } else {
                        ""
                    }
                } else {
                    t
                };
                update_toml_bracket_depth(scan_part, &mut bracket_depth);
            }
            in_ml.is_none() && bracket_depth == 0
        }
        _ => {
            let mut saw_key = false;
            for &l in body_lines {
                if is_blank(l) {
                    continue;
                }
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

fn update_toml_bracket_depth(s: &str, depth: &mut usize) {
    let bytes = s.as_bytes();
    let mut i = 0usize;
    let mut quote = 0u8;
    while i < bytes.len() {
        let b = bytes[i];
        if quote != 0 {
            if quote == b'"' && b == b'\\' && i + 1 < bytes.len() {
                i += 2;
                continue;
            }
            if b == quote {
                quote = 0;
            }
            i += 1;
            continue;
        }
        match b {
            b'#' => break,
            b'"' | b'\'' => quote = b,
            b'[' | b'{' => *depth = depth.saturating_add(1),
            b']' | b'}' => *depth = depth.saturating_sub(1),
            _ => {}
        }
        i += 1;
    }
}

// ---------------------------------------------------------------------------
// Stage-2 Line-Start Classifier (shared by push_wrapped_line_escaped)
// ---------------------------------------------------------------------------

/// Classification of a wrapped continuation line start for Stage-2 post-wrap escaping.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum LineStartKind {
    Plain,
    /// Ordered list marker `1..=9` digits followed by `.` or `)` — byte index of delimiter.
    OrderedList(usize),
    /// Any other single-character leading block marker (`>`, `#`, `-`, `+`, `*`, `=`, `_`, `` ` ``, `~`, `[`, `<`).
    BlockMarker,
}

/// Classifies whether `line` at column 0 (after container prefixes) would trigger a Markdown
/// block construct or Setext underline if emitted unescaped. Used by `push_wrapped_line_escaped` Stage 2.
#[inline]
pub(super) fn classify_line_start(line: &str) -> LineStartKind {
    let bytes = line.as_bytes();
    if bytes.is_empty() {
        return LineStartKind::Plain;
    }
    if bytes[0].is_ascii_digit() {
        let mut j = 0usize;
        while j < bytes.len() && bytes[j].is_ascii_digit() && j < 9 {
            j += 1;
        }
        if j < bytes.len()
            && matches!(bytes[j], b'.' | b')')
            && bytes.get(j + 1).is_none_or(|&b| matches!(b, b' ' | b'\t'))
        {
            return LineStartKind::OrderedList(j);
        }
        return LineStartKind::Plain;
    }
    let needs = match bytes[0] {
        b'>' => true,
        b'#' => {
            let j = kern_md::count_byte_run(bytes, b'#');
            j <= 6 && (j == bytes.len() || matches!(bytes[j], b' ' | b'\t'))
        }
        b'-' => {
            bytes.get(1).is_none_or(|&b| matches!(b, b' ' | b'\t'))
                || is_thematic_break(line)
                || parse_setext_underline(line).is_some()
                || parse_table_delim(line).is_some()
        }
        b'|' | b':' => parse_table_delim(line).is_some(),
        b'+' => bytes.get(1).is_none_or(|&b| matches!(b, b' ' | b'\t')),
        b'*' => bytes.get(1).is_none_or(|&b| matches!(b, b' ' | b'\t')) || is_thematic_break(line),
        b'=' => parse_setext_underline(line).is_some(),
        b'_' => is_thematic_break(line),
        b'`' | b'~' => parse_fence_open(line).is_some(),
        b'[' => parse_ref_label_colon(line).is_some() || parse_footnote_def_start(line).is_some(),
        b'<' => HtmlBlockType::match_start(line, false).is_some(),
        _ => false,
    };
    if needs {
        LineStartKind::BlockMarker
    } else {
        LineStartKind::Plain
    }
}

// ---------------------------------------------------------------------------
// Fast flat 64-bit open-addressed GitHubSlugger dedup table
// ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct SlugSlot {
    hash: u64,
    off: u32,
    len: u32,
    /// Collision counter stored at the base slug's slot (0 = not yet collided).
    next_suffix: u32,
}

impl SlugSlot {
    const EMPTY: Self = Self {
        hash: 0,
        off: 0,
        len: 0,
        next_suffix: 0,
    };
}

#[inline(always)]
pub(super) fn derive_hash_seed(explicit: u64, len: usize, sample: &[u8]) -> u64 {
    if explicit != 0 {
        return splitmix64(explicit);
    }
    let mut s = 0x9E37_79B9_7F4A_7C15u64 ^ (len as u64);
    let n = sample.len().min(8);
    let mut buf = [0u8; 8];
    buf[..n].copy_from_slice(&sample[..n]);
    s ^= u64::from_le_bytes(buf);
    splitmix64(s)
}

#[inline(always)]
fn splitmix64(mut x: u64) -> u64 {
    x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
    x = (x ^ (x >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    x ^ (x >> 31)
}

/// Fast flat 64-bit open-addressed `github-slugger` deduplication table writing slug bytes
/// directly into a contiguous arena `Vec<u8>` with zero per-heading `String` allocations.
pub(super) struct SlugDedupTable {
    slots: Vec<SlugSlot>,
    count: usize,
    seed: u64,
    pub arena: Vec<u8>,
}

impl SlugDedupTable {
    pub(super) fn new(expected: usize, seed: u64) -> Self {
        let cap = (expected.max(16) * 2).next_power_of_two();
        Self {
            slots: alloc::vec![SlugSlot::EMPTY; cap],
            count: 0,
            seed: splitmix64(seed),
            arena: Vec::with_capacity(expected.saturating_mul(16)),
        }
    }

    #[inline(always)]
    fn hash_bytes(&self, bytes: &[u8]) -> u64 {
        let mut h = self.seed ^ (bytes.len() as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15);
        let (chunks, rem) = bytes.as_chunks::<8>();
        for &c in chunks {
            h ^= u64::from_le_bytes(c);
            h = h.rotate_left(27).wrapping_mul(0x94D0_49BB_1331_11EB);
        }
        if !rem.is_empty() {
            let mut tail = [0u8; 8];
            tail[..rem.len()].copy_from_slice(rem);
            h ^= u64::from_le_bytes(tail);
            h = h.rotate_left(27).wrapping_mul(0x94D0_49BB_1331_11EB);
        }
        let h = splitmix64(h);
        if h == 0 { 1 } else { h }
    }

    fn grow(&mut self) {
        let new_cap = (self.slots.len() * 2).max(32);
        let mut new_slots = alloc::vec![SlugSlot::EMPTY; new_cap];
        let mask = new_cap - 1;
        for &slot in &self.slots {
            if slot.hash != 0 {
                let mut i = (slot.hash as usize) & mask;
                while new_slots[i].hash != 0 {
                    i = (i + 1) & mask;
                }
                new_slots[i] = slot;
            }
        }
        self.slots = new_slots;
    }

    fn find_slot(&self, hash: u64, key: &[u8]) -> Option<usize> {
        let mask = self.slots.len() - 1;
        let mut i = (hash as usize) & mask;
        loop {
            let s = self.slots[i];
            if s.hash == 0 {
                return None;
            }
            if s.hash == hash {
                let off = s.off as usize;
                if self.arena.get(off..off + s.len as usize) == Some(key) {
                    return Some(i);
                }
            }
            i = (i + 1) & mask;
        }
    }

    fn insert_new(&mut self, hash: u64, off: u32, len: u32) {
        if self.count * 10 >= self.slots.len() * 7 {
            self.grow();
        }
        let mask = self.slots.len() - 1;
        let mut i = (hash as usize) & mask;
        while self.slots[i].hash != 0 {
            i = (i + 1) & mask;
        }
        self.slots[i] = SlugSlot {
            hash,
            off,
            len,
            next_suffix: 0,
        };
        self.count += 1;
    }

    /// Writes the base GFM slug for `title` into `self.arena`, deduplicates in O(1) expected time,
    /// and returns `(arena_off, len)` (guaranteed valid UTF-8).
    pub(super) fn intern_title(&mut self, title: &str) -> (u32, u32) {
        let base_off = self.arena.len();
        if title.is_ascii() {
            self.arena.reserve(title.len());
            for &b in title.as_bytes() {
                match b {
                    b'A'..=b'Z' => self.arena.push(b + 32),
                    b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' => self.arena.push(b),
                    b' ' => self.arena.push(b'-'),
                    _ => {}
                }
            }
        } else {
            for ch in title.chars() {
                if ch == ' ' {
                    self.arena.push(b'-');
                } else if ch == '-' || ch == '_' {
                    self.arena.push(ch as u8);
                } else if ch.is_alphanumeric() {
                    let mut enc = [0u8; 4];
                    for lc in ch.to_lowercase() {
                        self.arena
                            .extend_from_slice(lc.encode_utf8(&mut enc).as_bytes());
                    }
                }
            }
        }
        if self.arena.len() == base_off {
            self.arena.extend_from_slice(b"section");
        }
        let base_len = self.arena.len() - base_off;
        let base_hash = self.hash_bytes(&self.arena[base_off..]);
        if let Some(base_slot) = self.find_slot(base_hash, &self.arena[base_off..]) {
            let mut cnt = self.slots[base_slot].next_suffix;
            loop {
                cnt += 1;
                self.arena.truncate(base_off + base_len);
                self.arena.push(b'-');
                let mut num_buf = [0u8; 10];
                let num_s = fmt_u32_stack(cnt, &mut num_buf);
                self.arena.extend_from_slice(num_s);
                let cand_hash = self.hash_bytes(&self.arena[base_off..]);
                if self.find_slot(cand_hash, &self.arena[base_off..]).is_none() {
                    self.slots[base_slot].next_suffix = cnt;
                    let len = (self.arena.len() - base_off) as u32;
                    self.insert_new(cand_hash, base_off as u32, len);
                    return (base_off as u32, len);
                }
            }
        }
        self.insert_new(base_hash, base_off as u32, base_len as u32);
        (base_off as u32, base_len as u32)
    }

    #[inline(always)]
    pub(super) fn get_str(&self, off: u32, len: u32) -> &str {
        core::str::from_utf8(&self.arena[off as usize..off as usize + len as usize]).unwrap_or("")
    }
}

#[inline]
pub(super) fn fmt_u32_stack(mut v: u32, buf: &mut [u8; 10]) -> &[u8] {
    if v == 0 {
        buf[9] = b'0';
        return &buf[9..];
    }
    let mut i = 10usize;
    while v > 0 {
        i -= 1;
        buf[i] = b'0' + (v % 10) as u8;
        v /= 10;
    }
    &buf[i..]
}

/// Computes the base GFM anchor slug for `title` (ASCII fast-path).
#[must_use]
pub(super) fn slug_base(title: &str) -> String {
    if title.is_ascii() {
        let mut buf = Vec::with_capacity(title.len());
        for &b in title.as_bytes() {
            match b {
                b'A'..=b'Z' => buf.push(b + 32),
                b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' => buf.push(b),
                b' ' => buf.push(b'-'),
                _ => {}
            }
        }
        return String::from_utf8(buf).unwrap_or_default();
    }
    let mut out = String::with_capacity(title.len());
    for ch in title.chars() {
        if ch == ' ' {
            out.push('-');
        } else if ch == '-' || ch == '_' {
            out.push(ch);
        } else if ch.is_alphanumeric() {
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Unified BlockMachine<S: BlockSink>
// ---------------------------------------------------------------------------

/// Physical line metadata delivered to [`BlockMachine::feed_line`].
#[derive(Clone, Copy, Debug)]
pub(super) struct LineMeta {
    pub byte_start: u64,
    pub byte_end: u64,
    pub next_byte: u64,
    pub line_num: u32,
    pub has_nul: bool,
}

#[derive(Clone, Copy, Debug)]
pub(super) enum ContainerKind {
    BlockQuote,
    List {
        ordered: bool,
        delim: u8,
        start: u32,
        is_tight: bool,
        pending_blank_between_items: bool,
    },
    ListItem {
        required_indent: u16,
        empty_first_line: bool,
        empty_second_line_blocked: bool,
        saw_content: bool,
        pending_internal_blank: bool,
    },
    FootnoteDef,
}

#[derive(Clone, Copy, Debug)]
pub(super) struct ContainerFrame {
    pub kind: ContainerKind,
    pub id: u32,
}

/// Active leaf block state inside [`BlockMachine`].
#[derive(Clone, Copy, Debug)]
enum ActiveLeaf {
    None,
    FencedCode {
        fence_char: u8,
        fence_len: u32,
        strip_indent: u16,
    },
    IndentedCode {
        trailing_blank: bool,
    },
    HtmlBlock {
        kind: HtmlBlockType,
    },
    Table,
    Paragraph {
        /// Whether any visible (non-ref-def) line has been emitted in this paragraph.
        has_visible: bool,
        /// `true` while line 1+ could still be a CommonMark §4.7 link-reference definition.
        refdef_candidate: bool,
    },
}

/// Event callbacks emitted by [`BlockMachine`] to block-stream consumers.
pub(super) trait BlockSink {
    /// Called when a container (`BlockQuote`, `List`, `ListItem`, `FootnoteDef`) opens.
    /// Returns a sink-specific opaque container ID stored in `ContainerFrame::id`.
    fn on_container_open(
        &mut self,
        _kind: ContainerKind,
        _label: &str,
        _meta: LineMeta,
    ) -> Result<u32, MarkdownError> {
        Ok(0)
    }

    /// Called when a container closes.
    fn on_container_close(
        &mut self,
        _id: u32,
        _kind: ContainerKind,
        _end_byte: u64,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    /// Called when a blank line marks an enclosing `List` loose.
    fn on_list_loose(&mut self, _list_id: u32) {}

    /// Called when a top-level `BlockQuote` opens as a GFM callout on line 1.
    fn on_callout(&mut self, _bq_id: u32, _kind: CalloutKind) {}

    /// Called when a `ListItem`'s first paragraph line starts with a task checkbox marker.
    fn on_task_item(&mut self, _item_id: u32, _checked: bool, _meta: LineMeta) {}

    /// Called when a leaf block opens (`FencedCode`, `IndentedCode`, `HtmlBlock`, `Table`,
    /// `Paragraph`, `Heading`, `ThematicBreak`).
    fn on_atx_heading(
        &mut self,
        _depth: usize,
        _level: u8,
        _content: &str,
        _title_off: usize,
        _meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_thematic_break(&mut self, _depth: usize, _meta: LineMeta) -> Result<(), MarkdownError> {
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn on_fence_open(
        &mut self,
        _depth: usize,
        _containers: &[ContainerFrame],
        _findent: usize,
        _fence_char: u8,
        _fence_len: usize,
        _info: &str,
        _meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_fence_line(&mut self, _text: &str, _meta: LineMeta) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_fence_close(&mut self, _end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_indented_code_open(
        &mut self,
        _depth: usize,
        _containers: &[ContainerFrame],
        _first_line_body_off: usize,
        _first_line_lead_spaces: u8,
        _meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_indented_code_line(&mut self, _text: &str, _meta: LineMeta) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_indented_code_close(
        &mut self,
        _end_byte: u64,
        _end_line: u32,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_html_block_open(
        &mut self,
        _depth: usize,
        _kind: HtmlBlockType,
        _first_line: &str,
        _meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_html_block_line(&mut self, _text: &str, _meta: LineMeta) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_html_block_close(&mut self, _end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_paragraph_line(
        &mut self,
        _depth: usize,
        _text: &str,
        _meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_paragraph_close(&mut self, _end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_setext_heading(
        &mut self,
        _depth: usize,
        _level: u8,
        _meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_table_open(
        &mut self,
        _depth: usize,
        _delim_line: &str,
        _meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_table_row(&mut self, _text: &str, _meta: LineMeta) -> Result<(), MarkdownError> {
        Ok(())
    }

    fn on_table_close(&mut self, _end_byte: u64, _end_line: u32) -> Result<(), MarkdownError> {
        Ok(())
    }

    /// Returns `true` if this sink wants [`BlockMachine`] to parse link reference definitions
    /// directly inside `ActiveLeaf::Paragraph` and call [`Self::on_ref_def`].
    #[inline]
    fn wants_ref_defs(&self) -> bool {
        false
    }

    /// Called when a valid CommonMark §4.7 link reference definition is committed.
    fn on_ref_def(&mut self, _key: String, _dest: String, _title: Option<String>) {}

    /// Called once with the total number of physical lines fed to the block machine.
    fn on_line_count(&mut self, _lines: u32) {}
}

/// Incremental CommonMark §4.7 link-reference definition state machine embedded inside
/// [`ActiveLeaf::Paragraph`]. Enforces the 999-scalar label cap and 64 KiB lookahead bound.
#[derive(Default)]
struct ParagraphRefBuf {
    /// Raw stripped lines and their original `LineMeta`, buffered ONLY while `refdef_candidate`
    /// is still plausible.
    lines: Vec<(String, LineMeta)>,
    total_bytes: usize,
    pending_key: String,
    pending_dest: String,
    awaiting_dest: bool,
    awaiting_title: bool,
}

impl ParagraphRefBuf {
    fn clear(&mut self) {
        self.lines.clear();
        self.total_bytes = 0;
        self.pending_key.clear();
        self.pending_dest.clear();
        self.awaiting_dest = false;
        self.awaiting_title = false;
    }

    /// Attempts to start or advance a ref-def candidate on `line` at virtual column `start_col`.
    /// Returns `RefStep`.
    fn feed(&mut self, line: &str, start_col: usize, meta: LineMeta) -> RefStep {
        // Fast reject on line 0 when indented > 3 spaces or not starting with `[`.
        if self.lines.is_empty() && !self.awaiting_dest && !self.awaiting_title {
            if leading_spaces_at(line, start_col).0 > 3 {
                return RefStep::NotRefDef;
            }
            let trimmed_start = line.trim_start_matches([' ', '\t']);
            if !trimmed_start.starts_with('[') || trimmed_start.starts_with("[^") {
                return RefStep::NotRefDef;
            }
            if let Some((key, after_colon)) = parse_ref_label_colon(trimmed_start) {
                let after = after_colon.trim_matches([' ', '\t']);
                if after.is_empty() {
                    self.pending_key = key;
                    self.lines.push((String::from(line), meta));
                    self.total_bytes = line.len();
                    self.awaiting_dest = true;
                    return RefStep::NeedMore;
                }
                if let Some((dest, title)) = split_dest_and_title(after) {
                    if let Some(t) = title {
                        return RefStep::Committed {
                            key,
                            dest: dest.into_owned(),
                            title: Some(t.into_owned()),
                        };
                    }
                    self.pending_key = key;
                    self.pending_dest = dest.into_owned();
                    self.lines.push((String::from(line), meta));
                    self.total_bytes = line.len();
                    self.awaiting_title = true;
                    return RefStep::NeedMore;
                }
            }
            return RefStep::NotRefDef;
        }

        if self.awaiting_dest {
            if self.total_bytes.saturating_add(line.len()) > MAX_REFDEF_LOOKAHEAD_BYTES {
                return RefStep::FailFlush;
            }
            if let Some((dest, title)) = split_dest_and_title(line.trim_matches([' ', '\t'])) {
                if let Some(t) = title {
                    let key = core::mem::take(&mut self.pending_key);
                    self.clear();
                    return RefStep::Committed {
                        key,
                        dest: dest.into_owned(),
                        title: Some(t.into_owned()),
                    };
                }
                self.pending_dest = dest.into_owned();
                self.lines.push((String::from(line), meta));
                self.total_bytes += line.len();
                self.awaiting_dest = false;
                self.awaiting_title = true;
                return RefStep::NeedMore;
            }
            return RefStep::FailFlush;
        }

        if self.awaiting_title {
            if let Some(t) = parse_standalone_title(line) {
                let key = core::mem::take(&mut self.pending_key);
                let dest = core::mem::take(&mut self.pending_dest);
                self.clear();
                return RefStep::Committed {
                    key,
                    dest,
                    title: Some(t.into_owned()),
                };
            }
            // Commit title-less definition and ask caller to re-process `line` as fresh head.
            let key = core::mem::take(&mut self.pending_key);
            let dest = core::mem::take(&mut self.pending_dest);
            self.clear();
            return RefStep::CommittedNoTitleReprocess { key, dest };
        }

        RefStep::NotRefDef
    }

    fn flush_at_end(&mut self) -> Option<(String, String, Option<String>)> {
        if self.awaiting_title {
            let key = core::mem::take(&mut self.pending_key);
            let dest = core::mem::take(&mut self.pending_dest);
            self.clear();
            return Some((key, dest, None));
        }
        None
    }
}

enum RefStep {
    NotRefDef,
    NeedMore,
    Committed {
        key: String,
        dest: String,
        title: Option<String>,
    },
    CommittedNoTitleReprocess {
        key: String,
        dest: String,
    },
    FailFlush,
}

/// Non-generic core of [`BlockMachine`] driving any [`BlockSink`] through dynamic dispatch so
/// the entire CommonMark / GFM state machine is compiled once instead of monomorphized per sink.
struct BlockMachineCore {
    max_depth: usize,
    containers: Vec<ContainerFrame>,
    /// Active nesting depth counting `BlockQuote` + `List` + `FootnoteDef` frames.
    container_depth: usize,
    leaf: ActiveLeaf,
    last_end_byte: u64,
    last_end_line: u32,
    ref_buf: ParagraphRefBuf,
    /// Reusable previous-line buffer for delimiter-first GFM table promotion (zero per-line alloc).
    prev_para_buf: String,
    prev_para_meta: LineMeta,
    has_prev_para: bool,
    /// Tracks whether the current paragraph just opened on a `ListItem` (for task markers).
    fresh_list_item_id: Option<u32>,
    /// Tracks whether the current blockquote is waiting for its line-1 callout check.
    fresh_bq_id: Option<u32>,
}

/// Unified allocation-bounded CommonMark 0.31.2 + GFM block state machine driving all consumers.
pub(super) struct BlockMachine<S: BlockSink> {
    pub sink: S,
    core: BlockMachineCore,
}

impl<S: BlockSink> BlockMachine<S> {
    #[inline]
    pub(super) fn new(sink: S, max_depth: usize) -> Self {
        Self {
            sink,
            core: BlockMachineCore::new(max_depth),
        }
    }

    /// Directly closes a top-level fenced code block after a vectorized `find_closing_fence`
    /// leap without re-running container matching or block-starter dispatch.
    #[inline]
    pub(super) fn close_top_fence_direct(
        &mut self,
        end_byte: u64,
        end_line: u32,
    ) -> Result<(), MarkdownError> {
        self.core
            .close_top_fence_direct(&mut self.sink, end_byte, end_line)
    }

    /// Feeds one logical line (with trailing `\r\n`/`\n`/`\r` already stripped) through Phase 1
    /// container matching and Phase 2 leaf/block transitions.
    #[inline]
    pub(super) fn feed_line(&mut self, line: &str, meta: LineMeta) -> Result<(), MarkdownError> {
        self.core.feed_line(&mut self.sink, line, meta)
    }

    /// Flushes any open leaf and container frames at EOF.
    #[inline]
    pub(super) fn finish(mut self, eof_byte: u64) -> Result<S, MarkdownError> {
        self.core.finish(&mut self.sink, eof_byte)?;
        Ok(self.sink)
    }
}

impl BlockMachineCore {
    fn new(max_depth: usize) -> Self {
        Self {
            max_depth,
            containers: Vec::with_capacity(16),
            container_depth: 0,
            leaf: ActiveLeaf::None,
            last_end_byte: 0,
            last_end_line: 0,
            ref_buf: ParagraphRefBuf::default(),
            prev_para_buf: String::new(),
            prev_para_meta: LineMeta {
                byte_start: 0,
                byte_end: 0,
                next_byte: 0,
                line_num: 0,
                has_nul: false,
            },
            has_prev_para: false,
            fresh_list_item_id: None,
            fresh_bq_id: None,
        }
    }

    fn close_top_fence_direct(
        &mut self,
        sink: &mut dyn BlockSink,
        end_byte: u64,
        end_line: u32,
    ) -> Result<(), MarkdownError> {
        debug_assert!(self.containers.is_empty());
        debug_assert!(matches!(self.leaf, ActiveLeaf::FencedCode { .. }));
        self.leaf = ActiveLeaf::None;
        self.last_end_byte = end_byte;
        self.last_end_line = end_line;
        sink.on_fence_close(end_byte, end_line)
    }

    fn push_container(
        &mut self,
        sink: &mut dyn BlockSink,
        kind: ContainerKind,
        label: &str,
        meta: LineMeta,
    ) -> Result<u32, MarkdownError> {
        let adds_depth = !matches!(kind, ContainerKind::ListItem { .. });
        if adds_depth {
            if self.container_depth + 1 > self.max_depth {
                return Err(MarkdownError::DepthLimitExceeded);
            }
            self.container_depth += 1;
        }
        let id = sink.on_container_open(kind, label, meta)?;
        self.containers.push(ContainerFrame { kind, id });
        Ok(id)
    }

    #[inline]
    fn close_html_block_if_open(
        &mut self,
        sink: &mut dyn BlockSink,
        end_byte: u64,
        end_line: u32,
    ) -> Result<(), MarkdownError> {
        if matches!(self.leaf, ActiveLeaf::HtmlBlock { .. }) {
            self.leaf = ActiveLeaf::None;
            self.last_end_byte = end_byte;
            self.last_end_line = end_line;
            sink.on_html_block_close(end_byte, end_line)?;
        }
        Ok(())
    }

    fn pop_containers_to(
        &mut self,
        sink: &mut dyn BlockSink,
        keep: usize,
        end_byte: u64,
    ) -> Result<(), MarkdownError> {
        let mut popped_blank = false;
        while self.containers.len() > keep {
            let frame = self.containers.pop().unwrap();
            if !matches!(frame.kind, ContainerKind::ListItem { .. }) {
                self.container_depth -= 1;
            }
            match frame.kind {
                ContainerKind::List {
                    pending_blank_between_items,
                    ..
                } => {
                    popped_blank = popped_blank || pending_blank_between_items;
                }
                ContainerKind::ListItem {
                    pending_internal_blank,
                    ..
                } => {
                    popped_blank = popped_blank || pending_internal_blank;
                }
                ContainerKind::BlockQuote | ContainerKind::FootnoteDef => {
                    popped_blank = false;
                }
            }
            sink.on_container_close(frame.id, frame.kind, end_byte)?;
        }
        if popped_blank && let Some(top) = self.containers.last_mut() {
            match &mut top.kind {
                ContainerKind::ListItem {
                    pending_internal_blank,
                    ..
                } => *pending_internal_blank = true,
                ContainerKind::List {
                    pending_blank_between_items,
                    ..
                } => *pending_blank_between_items = true,
                _ => {}
            }
        }
        self.fresh_bq_id = None;
        self.fresh_list_item_id = None;
        Ok(())
    }

    fn close_leaf(
        &mut self,
        sink: &mut dyn BlockSink,
        end_byte: u64,
        end_line: u32,
    ) -> Result<(), MarkdownError> {
        match core::mem::replace(&mut self.leaf, ActiveLeaf::None) {
            ActiveLeaf::None => {}
            ActiveLeaf::FencedCode { .. } => sink.on_fence_close(end_byte, end_line)?,
            ActiveLeaf::IndentedCode { trailing_blank } => {
                sink.on_indented_code_close(end_byte, end_line)?;
                if trailing_blank {
                    let n = self.containers.len();
                    if n >= 1
                        && let ContainerKind::ListItem {
                            pending_internal_blank,
                            ..
                        } = &mut self.containers[n - 1].kind
                    {
                        *pending_internal_blank = true;
                        if n >= 2
                            && let ContainerKind::List {
                                pending_blank_between_items,
                                ..
                            } = &mut self.containers[n - 2].kind
                        {
                            *pending_blank_between_items = true;
                        }
                    }
                }
            }
            ActiveLeaf::HtmlBlock { .. } => sink.on_html_block_close(end_byte, end_line)?,
            ActiveLeaf::Table => sink.on_table_close(end_byte, end_line)?,
            ActiveLeaf::Paragraph { has_visible, .. } => {
                if sink.wants_ref_defs() {
                    if let Some((k, d, t)) = self.ref_buf.flush_at_end() {
                        sink.on_ref_def(k, d, t);
                    } else if !self.ref_buf.lines.is_empty() {
                        let buffered = core::mem::take(&mut self.ref_buf.lines);
                        self.ref_buf.clear();
                        for (bl, bm) in &buffered {
                            sink.on_paragraph_line(self.container_depth, bl, *bm)?;
                        }
                        sink.on_paragraph_close(end_byte, end_line)?;
                        self.has_prev_para = false;
                        return Ok(());
                    }
                }
                if has_visible || self.has_prev_para {
                    sink.on_paragraph_close(end_byte, end_line)?;
                }
                self.has_prev_para = false;
            }
        }
        Ok(())
    }

    fn mark_enclosing_list_loose(&mut self, sink: &mut dyn BlockSink) {
        for frame in self.containers.iter_mut().rev() {
            if let ContainerKind::List { is_tight, .. } = &mut frame.kind {
                if *is_tight {
                    *is_tight = false;
                    sink.on_list_loose(frame.id);
                }
                break;
            }
        }
    }

    fn feed_line(
        &mut self,
        sink: &mut dyn BlockSink,
        line: &str,
        meta: LineMeta,
    ) -> Result<(), MarkdownError> {
        let mut cur: Cow<'_, str> = Cow::Borrowed(line);
        let mut matched = 0usize;
        let mut all_matched = true;
        let cur_is_blank = is_blank(line);

        // Fast path: blank line when no containers are open (common between top-level sections).
        if cur_is_blank && self.containers.is_empty() {
            self.fresh_bq_id = None;
            self.fresh_list_item_id = None;
            match &mut self.leaf {
                ActiveLeaf::FencedCode { strip_indent, .. } => {
                    let stripped = strip_indent_cols(line, 0, *strip_indent as usize);
                    sink.on_fence_line(&stripped, meta)?;
                    self.last_end_byte = meta.byte_end;
                    self.last_end_line = meta.line_num;
                    return Ok(());
                }
                ActiveLeaf::HtmlBlock { kind }
                    if !matches!(kind, HtmlBlockType::Type6 | HtmlBlockType::Type7) =>
                {
                    sink.on_html_block_line(line, meta)?;
                    self.last_end_byte = meta.byte_end;
                    self.last_end_line = meta.line_num;
                    return Ok(());
                }
                ActiveLeaf::IndentedCode { trailing_blank } => {
                    *trailing_blank = true;
                    let stripped = strip_indent_cols(line, 0, 4);
                    sink.on_indented_code_line(&stripped, meta)?;
                    self.last_end_byte = meta.byte_end;
                    self.last_end_line = meta.line_num;
                    return Ok(());
                }
                _ => {
                    let end_b = self.last_end_byte;
                    let end_l = self.last_end_line;
                    self.close_leaf(sink, end_b, end_l)?;
                    self.last_end_byte = meta.byte_end;
                    self.last_end_line = meta.line_num;
                    return Ok(());
                }
            }
        }

        // Phase 1: Match open containers down `self.containers`.
        let mut col = 0usize;
        while matched < self.containers.len() {
            let kind = self.containers[matched].kind;
            match kind {
                ContainerKind::BlockQuote => match cur {
                    Cow::Borrowed(s) => {
                        if let Some((sub, next_col)) = strip_blockquote_prefix_at(s, col) {
                            cur = sub;
                            col = next_col;
                            matched += 1;
                        } else {
                            cur = Cow::Borrowed(s);
                            all_matched = false;
                            break;
                        }
                    }
                    Cow::Owned(s) => {
                        if let Some((sub, next_col)) = strip_blockquote_prefix_at(&s, col) {
                            cur = Cow::Owned(sub.into_owned());
                            col = next_col;
                            matched += 1;
                        } else {
                            cur = Cow::Owned(s);
                            all_matched = false;
                            break;
                        }
                    }
                },
                ContainerKind::List { .. } => {
                    matched += 1;
                }
                ContainerKind::ListItem {
                    required_indent,
                    empty_first_line,
                    empty_second_line_blocked,
                    saw_content,
                    ..
                } => {
                    if is_blank(&cur) {
                        if empty_first_line && !saw_content && empty_second_line_blocked {
                            all_matched = false;
                            break;
                        }
                        let has_inner_bq = self.containers[matched + 1..]
                            .iter()
                            .any(|f| matches!(f.kind, ContainerKind::BlockQuote));
                        let in_literal_leaf = !has_inner_bq
                            && matches!(
                                self.leaf,
                                ActiveLeaf::FencedCode { .. }
                                    | ActiveLeaf::HtmlBlock {
                                        kind: HtmlBlockType::Type1
                                            | HtmlBlockType::Type2
                                            | HtmlBlockType::Type3
                                            | HtmlBlockType::Type4
                                            | HtmlBlockType::Type5
                                    }
                                    | ActiveLeaf::IndentedCode { .. }
                            );
                        let has_inner_list = self
                            .containers
                            .get(matched + 1)
                            .is_some_and(|f| matches!(f.kind, ContainerKind::List { .. }));
                        if empty_first_line && !saw_content {
                            if let ContainerKind::ListItem {
                                empty_second_line_blocked: b,
                                ..
                            } = &mut self.containers[matched].kind
                            {
                                *b = true;
                            }
                        } else if !in_literal_leaf
                            && !has_inner_list
                            && let ContainerKind::ListItem {
                                pending_internal_blank: p,
                                ..
                            } = &mut self.containers[matched].kind
                        {
                            *p = true;
                        }
                        if in_literal_leaf {
                            let (next_cur, consumed) =
                                strip_indent_cols_cow_counted(cur, col, required_indent as usize);
                            cur = next_cur;
                            col += consumed;
                        } else {
                            cur = Cow::Borrowed("");
                        }
                        matched += 1;
                    } else {
                        let (lead_cols, _) = leading_spaces_at(&cur, col);
                        if lead_cols >= required_indent as usize {
                            if empty_second_line_blocked {
                                all_matched = false;
                                break;
                            }
                            let (next_cur, consumed) =
                                strip_indent_cols_cow_counted(cur, col, required_indent as usize);
                            cur = next_cur;
                            col += consumed;
                            matched += 1;
                        } else {
                            all_matched = false;
                            break;
                        }
                    }
                }
                ContainerKind::FootnoteDef => {
                    if is_blank(&cur) {
                        if matches!(
                            self.leaf,
                            ActiveLeaf::FencedCode { .. }
                                | ActiveLeaf::HtmlBlock {
                                    kind: HtmlBlockType::Type1
                                        | HtmlBlockType::Type2
                                        | HtmlBlockType::Type3
                                        | HtmlBlockType::Type4
                                        | HtmlBlockType::Type5
                                }
                                | ActiveLeaf::IndentedCode { .. }
                        ) {
                            let (next_cur, consumed) =
                                strip_indent_cols_cow_counted(cur, col, TAB_SIZE as usize);
                            cur = next_cur;
                            col += consumed;
                        } else {
                            cur = Cow::Borrowed("");
                        }
                        matched += 1;
                    } else if leading_spaces_at(&cur, col).0 >= TAB_SIZE as usize {
                        let (next_cur, consumed) =
                            strip_indent_cols_cow_counted(cur, col, TAB_SIZE as usize);
                        cur = next_cur;
                        col += consumed;
                        matched += 1;
                    } else {
                        all_matched = false;
                        break;
                    }
                }
            }
        }

        let maybe_lazy = !all_matched
            && matches!(
                self.leaf,
                ActiveLeaf::Paragraph {
                    has_visible: true,
                    ..
                }
            );
        let rem_blank = is_blank(&cur);

        // Handle active non-paragraph leaf continuation when all containers matched.
        if all_matched {
            match self.leaf {
                ActiveLeaf::FencedCode {
                    fence_char,
                    fence_len,
                    strip_indent,
                } => {
                    if is_fence_close_at(&cur, col, fence_char, fence_len as usize) {
                        self.leaf = ActiveLeaf::None;
                        sink.on_fence_close(meta.byte_end, meta.line_num)?;
                    } else {
                        let stripped = strip_indent_cols(&cur, col, strip_indent as usize);
                        sink.on_fence_line(&stripped, meta)?;
                    }
                    self.last_end_byte = meta.byte_end;
                    self.last_end_line = meta.line_num;
                    return Ok(());
                }
                ActiveLeaf::HtmlBlock { kind } => {
                    if matches!(kind, HtmlBlockType::Type6 | HtmlBlockType::Type7) && rem_blank {
                        let end_b = self.last_end_byte;
                        let end_l = self.last_end_line;
                        self.close_leaf(sink, end_b, end_l)?;
                    } else {
                        sink.on_html_block_line(&cur, meta)?;
                        if kind.is_end(&cur) {
                            self.leaf = ActiveLeaf::None;
                            sink.on_html_block_close(meta.byte_end, meta.line_num)?;
                        }
                        self.last_end_byte = meta.byte_end;
                        self.last_end_line = meta.line_num;
                        return Ok(());
                    }
                }
                ActiveLeaf::IndentedCode { .. } => {
                    if rem_blank {
                        let stripped = strip_indent_cols(&cur, col, 4);
                        sink.on_indented_code_line(&stripped, meta)?;
                        self.leaf = ActiveLeaf::IndentedCode {
                            trailing_blank: true,
                        };
                        self.last_end_byte = meta.byte_end;
                        self.last_end_line = meta.line_num;
                        return Ok(());
                    }
                    if leading_spaces_at(&cur, col).0 >= 4 {
                        let stripped = strip_indent_cols(&cur, col, 4);
                        sink.on_indented_code_line(&stripped, meta)?;
                        self.leaf = ActiveLeaf::IndentedCode {
                            trailing_blank: false,
                        };
                        self.last_end_byte = meta.byte_end;
                        self.last_end_line = meta.line_num;
                        return Ok(());
                    }
                    let end_b = self.last_end_byte;
                    let end_l = self.last_end_line;
                    self.close_leaf(sink, end_b, end_l)?;
                }
                ActiveLeaf::Table => {
                    if !rem_blank && !is_non_para_block_interrupt_at(&cur, col) {
                        sink.on_table_row(&cur, meta)?;
                        self.last_end_byte = meta.byte_end;
                        self.last_end_line = meta.line_num;
                        return Ok(());
                    }
                    let end_b = self.last_end_byte;
                    let end_l = self.last_end_line;
                    self.close_leaf(sink, end_b, end_l)?;
                }
                ActiveLeaf::None | ActiveLeaf::Paragraph { .. } => {}
            }
        }

        // Blank line after containers matched closes Paragraph / Table (preserving containers).
        if all_matched && rem_blank {
            self.fresh_bq_id = None;
            self.fresh_list_item_id = None;
            let end_b = self.last_end_byte;
            let end_l = self.last_end_line;
            self.close_leaf(sink, end_b, end_l)?;
            let n = self.containers.len();
            if n >= 2
                && matches!(self.containers[n - 1].kind, ContainerKind::ListItem { .. })
                && let ContainerKind::List {
                    pending_blank_between_items,
                    ..
                } = &mut self.containers[n - 2].kind
            {
                *pending_blank_between_items = true;
            }
            self.last_end_byte = meta.byte_end;
            self.last_end_line = meta.line_num;
            return Ok(());
        }

        // Check lazy continuation for Paragraph before closing unmatched containers.
        // Never lazy-continue into a sibling matching list marker (`1. a\n2. b\n`).
        // Without 2-line lookahead, a `<= 3`-space-indented `|` line also exits the unmatched
        // container so a following GFM table delimiter row can promote it to a top-level table.
        let is_sibling_list_item = matched > 0
            && matches!(
                self.containers[matched - 1].kind,
                ContainerKind::List { ordered, delim, .. }
                    if parse_list_marker_at(&cur, col)
                        .is_some_and(|m| m.ordered == ordered && m.delim == delim)
            );
        let lead = leading_spaces_at(&cur, col).0;
        let is_table_delim = lead <= 3 && parse_table_delim(&cur).is_some();
        let starts_pipe_table = lead <= 3 && cur.trim_start_matches([' ', '\t']).starts_with('|');
        if maybe_lazy
            && !rem_blank
            && !is_sibling_list_item
            && !is_para_block_interrupt_at(&cur, col)
            && !is_table_delim
            && !starts_pipe_table
        {
            self.feed_paragraph_line(sink, &cur, col, meta)?;
            self.last_end_byte = meta.byte_end;
            self.last_end_line = meta.line_num;
            return Ok(());
        }

        // Close unmatched leaf + containers.
        if !all_matched {
            let end_b = self.last_end_byte;
            let end_l = self.last_end_line;
            self.close_leaf(sink, end_b, end_l)?;
            // If next line starts a matching list item directly under the deepest matched List,
            // keep that List open; otherwise pop it.
            let mut keep = matched;
            let mut matched_same_list = false;
            if keep > 0
                && matches!(self.containers[keep - 1].kind, ContainerKind::List { .. })
                && let Some(m) = parse_list_marker_at(&cur, col)
                && let ContainerKind::List { ordered, delim, .. } = self.containers[keep - 1].kind
                && m.ordered == ordered
                && m.delim == delim
            {
                matched_same_list = true;
            } else if keep > 0
                && matches!(self.containers[keep - 1].kind, ContainerKind::List { .. })
            {
                keep -= 1;
            }
            self.pop_containers_to(sink, keep, end_b)?;
            if matched_same_list
                && keep > 0
                && matches!(
                    self.containers[keep - 1].kind,
                    ContainerKind::List {
                        pending_blank_between_items: true,
                        ..
                    }
                )
            {
                self.mark_enclosing_list_loose(sink);
            }
        }

        // Phase 2: Open new block starts in strict CommonMark 0.31.2 precedence order.
        loop {
            if is_blank(&cur) {
                break;
            }
            let in_para = matches!(self.leaf, ActiveLeaf::Paragraph { .. });
            // 1-byte fast path: ASCII letters (except `[` ref-def) cannot start any block or
            // table delimiter row!
            let b0 = cur.as_bytes()[0];
            if b0.is_ascii_alphabetic() {
                if self.feed_paragraph_line(sink, &cur, col, meta)? {
                    continue;
                }
                break;
            }

            // 1. Setext heading underline (including failed §4.7 ref-def waiting for destination).
            if in_para
                && matches!(b0, b'=' | b'-' | b' ' | b'\t')
                && let Some(lvl) = parse_setext_underline_at(&cur, col)
            {
                let has_vis = matches!(
                    self.leaf,
                    ActiveLeaf::Paragraph {
                        has_visible: true,
                        ..
                    }
                ) || self.has_prev_para;
                if has_vis {
                    self.leaf = ActiveLeaf::None;
                    self.has_prev_para = false;
                    self.ref_buf.clear();
                    sink.on_setext_heading(self.container_depth, lvl, meta)?;
                    self.last_end_byte = meta.byte_end;
                    self.last_end_line = meta.line_num;
                    return Ok(());
                }
                if sink.wants_ref_defs() && self.ref_buf.awaiting_dest {
                    let buffered = core::mem::take(&mut self.ref_buf.lines);
                    self.ref_buf.clear();
                    self.mark_item_saw_content(sink);
                    for (bl, bm) in &buffered {
                        sink.on_paragraph_line(self.container_depth, bl, *bm)?;
                    }
                    self.leaf = ActiveLeaf::None;
                    self.has_prev_para = false;
                    sink.on_setext_heading(self.container_depth, lvl, meta)?;
                    self.last_end_byte = meta.byte_end;
                    self.last_end_line = meta.line_num;
                    return Ok(());
                }
            }

            let lead = leading_spaces_at(&cur, col).0;

            // 2. GFM Table delimiter row inside Paragraph (delimiter-first!).
            if in_para
                && lead <= 3
                && self.has_prev_para
                && !self.prev_para_buf.trim().is_empty()
                && matches!(b0, b'|' | b':' | b'-' | b' ' | b'\t')
                && let Some(aligns) = parse_table_delim(&cur)
                && count_table_cells(&self.prev_para_buf) == aligns.len()
            {
                let prev_meta = self.prev_para_meta;
                self.has_prev_para = false;
                self.ref_buf.clear();
                self.leaf = ActiveLeaf::Table;
                self.fresh_bq_id = None;
                self.fresh_list_item_id = None;
                sink.on_table_open(self.container_depth, &cur, prev_meta)?;
                sink.on_table_row(&self.prev_para_buf, prev_meta)?;
                self.last_end_byte = meta.byte_end;
                self.last_end_line = meta.line_num;
                return Ok(());
            }

            // 3. Thematic break (checked BEFORE ListItem so `- - -` never adds depth!).
            if lead <= 3 && is_thematic_break_at(&cur, col) {
                let end_b = self.last_end_byte;
                let end_l = self.last_end_line;
                self.close_leaf(sink, end_b, end_l)?;
                self.fresh_bq_id = None;
                self.fresh_list_item_id = None;
                self.mark_item_saw_content(sink);
                sink.on_thematic_break(self.container_depth, meta)?;
                self.last_end_byte = meta.byte_end;
                self.last_end_line = meta.line_num;
                return Ok(());
            }

            // 4. ATX heading.
            if lead <= 3
                && let Some((lvl, content, title_off)) = parse_atx_heading_with_off_at(&cur, col)
            {
                let end_b = self.last_end_byte;
                let end_l = self.last_end_line;
                self.close_leaf(sink, end_b, end_l)?;
                self.fresh_bq_id = None;
                self.fresh_list_item_id = None;
                self.mark_item_saw_content(sink);
                sink.on_atx_heading(self.container_depth, lvl, content, title_off, meta)?;
                self.last_end_byte = meta.byte_end;
                self.last_end_line = meta.line_num;
                return Ok(());
            }

            // 5. Fenced code block.
            if lead <= 3
                && let Some((fc, flen, findent, info)) = parse_fence_open_at(&cur, col)
            {
                let end_b = self.last_end_byte;
                let end_l = self.last_end_line;
                self.close_leaf(sink, end_b, end_l)?;
                self.fresh_bq_id = None;
                self.fresh_list_item_id = None;
                self.mark_item_saw_content(sink);
                sink.on_fence_open(
                    self.container_depth,
                    &self.containers,
                    findent,
                    fc,
                    flen,
                    info,
                    meta,
                )?;
                self.leaf = ActiveLeaf::FencedCode {
                    fence_char: fc,
                    fence_len: flen as u32,
                    strip_indent: findent as u16,
                };
                self.last_end_byte = meta.byte_end;
                self.last_end_line = meta.line_num;
                return Ok(());
            }

            // 6. HTML Block Types 1..=7 (Type 7 forbidden when interrupting a paragraph).
            if lead <= 3
                && let Some((hkind, closes)) = HtmlBlockType::match_start_at(&cur, col, !in_para)
            {
                let end_b = self.last_end_byte;
                let end_l = self.last_end_line;
                self.close_leaf(sink, end_b, end_l)?;
                self.fresh_bq_id = None;
                self.fresh_list_item_id = None;
                self.mark_item_saw_content(sink);
                sink.on_html_block_open(self.container_depth, hkind, &cur, meta)?;
                if closes {
                    sink.on_html_block_close(meta.byte_end, meta.line_num)?;
                } else {
                    self.leaf = ActiveLeaf::HtmlBlock { kind: hkind };
                }
                self.last_end_byte = meta.byte_end;
                self.last_end_line = meta.line_num;
                return Ok(());
            }

            // 7. GFM Footnote definition container (`[^label]:`, interrupts paragraph).
            if lead <= 3
                && let Some((lbl, after_colon, after_colon_col)) =
                    parse_footnote_def_start_at(&cur, col)
            {
                let end_b = self.last_end_byte;
                let end_l = self.last_end_line;
                self.close_leaf(sink, end_b, end_l)?;
                self.fresh_bq_id = None;
                self.fresh_list_item_id = None;
                self.mark_item_saw_content(sink);
                self.push_container(sink, ContainerKind::FootnoteDef, lbl, meta)?;
                let (ws_cols, ws_idx) = leading_spaces_at(after_colon, after_colon_col);
                cur = Cow::Owned(String::from(&after_colon[ws_idx..]));
                col = after_colon_col + ws_cols;
                continue;
            }

            // 8. Blockquote container.
            if lead <= 3 && strip_blockquote_prefix_at(&cur, col).is_some() {
                let end_b = self.last_end_byte;
                let end_l = self.last_end_line;
                self.close_leaf(sink, end_b, end_l)?;
                self.fresh_bq_id = None;
                self.fresh_list_item_id = None;
                self.mark_item_saw_content(sink);
                let bq_id = self.push_container(sink, ContainerKind::BlockQuote, "", meta)?;
                if self.container_depth == 1 {
                    self.fresh_bq_id = Some(bq_id);
                }
                let (next_cur, next_col) = match cur {
                    Cow::Borrowed(s) => strip_blockquote_prefix_at(s, col).unwrap(),
                    Cow::Owned(s) => {
                        let (sub, nc) = strip_blockquote_prefix_at(&s, col).unwrap();
                        (Cow::Owned(sub.into_owned()), nc)
                    }
                };
                cur = next_cur;
                col = next_col;
                continue;
            }

            // 9. List item container (non-1 ordered lists and empty items do NOT interrupt Paragraph).
            if lead <= 3
                && let Some(m) = parse_list_marker_at(&cur, col)
            {
                let item_empty = is_blank(&cur[m.marker_end_idx..]);
                let can_interrupt = !in_para || (!item_empty && (!m.ordered || m.start == 1));
                if can_interrupt {
                    let end_b = self.last_end_byte;
                    let end_l = self.last_end_line;
                    self.close_leaf(sink, end_b, end_l)?;
                    self.mark_item_saw_content(sink);
                    // Reuse matching open List at top of stack if present.
                    let reuse_list = self.containers.last().is_some_and(|f| {
                        matches!(
                            f.kind,
                            ContainerKind::List { ordered, delim, .. }
                                if ordered == m.ordered && delim == m.delim
                        )
                    });
                    if !reuse_list {
                        self.push_container(
                            sink,
                            ContainerKind::List {
                                ordered: m.ordered,
                                delim: m.delim,
                                start: m.start,
                                is_tight: true,
                                pending_blank_between_items: false,
                            },
                            "",
                            meta,
                        )?;
                    } else if let Some(f) = self.containers.last_mut()
                        && let ContainerKind::List {
                            pending_blank_between_items,
                            ..
                        } = &mut f.kind
                    {
                        *pending_blank_between_items = false;
                    }
                    let item_id = self.push_container(
                        sink,
                        ContainerKind::ListItem {
                            required_indent: m.content_cols as u16,
                            empty_first_line: item_empty,
                            empty_second_line_blocked: false,
                            saw_content: !item_empty,
                            pending_internal_blank: false,
                        },
                        "",
                        meta,
                    )?;
                    self.fresh_bq_id = None;
                    self.fresh_list_item_id = Some(item_id);
                    let (next_cur, next_col) = match cur {
                        Cow::Borrowed(s) => {
                            if m.strip_one_col {
                                let (sub, consumed) = strip_indent_cols_counted(
                                    &s[m.marker_end_idx..],
                                    m.marker_end_col,
                                    1,
                                );
                                (sub, m.marker_end_col + consumed)
                            } else {
                                (Cow::Borrowed(&s[m.after_idx..]), m.next_col)
                            }
                        }
                        Cow::Owned(s) => {
                            if m.strip_one_col {
                                let (sub, consumed) = strip_indent_cols_counted(
                                    &s[m.marker_end_idx..],
                                    m.marker_end_col,
                                    1,
                                );
                                (Cow::Owned(sub.into_owned()), m.marker_end_col + consumed)
                            } else {
                                (Cow::Owned(String::from(&s[m.after_idx..])), m.next_col)
                            }
                        }
                    };
                    cur = next_cur;
                    col = next_col;
                    continue;
                }
            }

            // 10. Indented code block (cannot interrupt an open Paragraph).
            if !in_para && lead >= 4 {
                let end_b = self.last_end_byte;
                let end_l = self.last_end_line;
                self.close_leaf(sink, end_b, end_l)?;
                self.fresh_bq_id = None;
                self.fresh_list_item_id = None;
                self.mark_item_saw_content(sink);
                let (rem_spaces, tail, _) = strip_indent_cols_parts(&cur, col, 4);
                let stripped: Cow<'_, str> = if rem_spaces == 0 {
                    Cow::Borrowed(tail)
                } else {
                    let mut s = String::with_capacity(usize::from(rem_spaces) + tail.len());
                    for _ in 0..rem_spaces {
                        s.push(' ');
                    }
                    s.push_str(tail);
                    Cow::Owned(s)
                };
                let (first_line_body_off, first_line_lead_spaces) = if self.containers.is_empty() {
                    (0, 0)
                } else {
                    debug_assert!(line.ends_with(tail));
                    (line.len().saturating_sub(tail.len()), rem_spaces)
                };
                sink.on_indented_code_open(
                    self.container_depth,
                    &self.containers,
                    first_line_body_off,
                    first_line_lead_spaces,
                    meta,
                )?;
                sink.on_indented_code_line(&stripped, meta)?;
                self.leaf = ActiveLeaf::IndentedCode {
                    trailing_blank: false,
                };
                self.last_end_byte = meta.byte_end;
                self.last_end_line = meta.line_num;
                return Ok(());
            }

            // 11. Paragraph content line.
            if self.feed_paragraph_line(sink, &cur, col, meta)? {
                continue;
            }
            break;
        }

        self.last_end_byte = meta.byte_end;
        self.last_end_line = meta.line_num;
        Ok(())
    }

    fn mark_item_saw_content(&mut self, sink: &mut dyn BlockSink) {
        let mut need_loose = false;
        if let Some(frame) = self
            .containers
            .iter_mut()
            .rev()
            .find(|f| matches!(f.kind, ContainerKind::ListItem { .. }))
            && let ContainerKind::ListItem {
                empty_first_line,
                saw_content,
                pending_internal_blank,
                ..
            } = &mut frame.kind
        {
            if *saw_content && *pending_internal_blank {
                need_loose = true;
            }
            *empty_first_line = false;
            *saw_content = true;
            *pending_internal_blank = false;
        }
        if need_loose {
            self.mark_enclosing_list_loose(sink);
        }
    }

    /// Returns `Ok(true)` when the caller must re-run Phase 2 dispatch on `line` (after a
    /// title-less §4.7 ref-def commits and resets `self.leaf = ActiveLeaf::None`).
    fn feed_paragraph_line(
        &mut self,
        sink: &mut dyn BlockSink,
        line: &str,
        start_col: usize,
        meta: LineMeta,
    ) -> Result<bool, MarkdownError> {
        // Callout detection on line 1 of a top-level BlockQuote.
        if let Some(bq_id) = self.fresh_bq_id.take()
            && let Some(ck) = parse_callout_marker(line)
        {
            sink.on_callout(bq_id, ck);
            return Ok(false);
        }

        // GFM task checkbox detection on first line of a ListItem paragraph.
        let mut emit_line = line;
        let mut stripped_task = false;
        if let Some(item_id) = self.fresh_list_item_id.take()
            && let Some((checked, rest)) = is_task_marker(line)
        {
            sink.on_task_item(item_id, checked, meta);
            emit_line = rest;
            stripped_task = true;
        }

        // Run embedded CommonMark §4.7 ParagraphRefBuf when sink requests ref-defs.
        if !stripped_task && sink.wants_ref_defs() {
            let ref_cand = match self.leaf {
                ActiveLeaf::None => true,
                ActiveLeaf::Paragraph {
                    refdef_candidate, ..
                } => refdef_candidate,
                _ => false,
            };
            if ref_cand {
                match self.ref_buf.feed(emit_line, start_col, meta) {
                    RefStep::NotRefDef => {}
                    RefStep::NeedMore => {
                        self.leaf = ActiveLeaf::Paragraph {
                            has_visible: false,
                            refdef_candidate: true,
                        };
                        return Ok(false);
                    }
                    RefStep::Committed { key, dest, title } => {
                        sink.on_ref_def(key, dest, title);
                        self.leaf = ActiveLeaf::None;
                        return Ok(false);
                    }
                    RefStep::CommittedNoTitleReprocess { key, dest } => {
                        sink.on_ref_def(key, dest, None);
                        self.leaf = ActiveLeaf::None;
                        return Ok(true);
                    }
                    RefStep::FailFlush => {
                        let buffered = core::mem::take(&mut self.ref_buf.lines);
                        self.ref_buf.clear();
                        self.mark_item_saw_content(sink);
                        for (bl, bm) in &buffered {
                            sink.on_paragraph_line(self.container_depth, bl, *bm)?;
                        }
                    }
                }
            }
        }

        if !matches!(self.leaf, ActiveLeaf::Paragraph { .. }) {
            self.mark_item_saw_content(sink);
            self.leaf = ActiveLeaf::Paragraph {
                has_visible: true,
                refdef_candidate: false,
            };
        } else if let ActiveLeaf::Paragraph {
            has_visible,
            refdef_candidate,
        } = &mut self.leaf
        {
            *has_visible = true;
            *refdef_candidate = false;
        }
        if stripped_task {
            // A line whose leading task checkbox was stripped (`- [ ] | a | b |`) is already a
            // task-list paragraph line, not a bare pipe-table header; do not promote it to `<table>`.
            self.has_prev_para = false;
        } else {
            self.prev_para_buf.clear();
            self.prev_para_buf.push_str(emit_line);
            self.prev_para_meta = meta;
            self.has_prev_para = true;
        }
        sink.on_paragraph_line(self.container_depth, emit_line, meta)
            .map(|()| false)
    }

    fn finish(&mut self, sink: &mut dyn BlockSink, eof_byte: u64) -> Result<(), MarkdownError> {
        let end_b = self.last_end_byte.max(eof_byte);
        let end_l = self.last_end_line;
        self.close_leaf(sink, end_b, end_l)?;
        self.pop_containers_to(sink, 0, end_b)
    }
}

#[inline]
fn is_para_block_interrupt_at(line: &str, start_col: usize) -> bool {
    parse_fence_open_at(line, start_col).is_some()
        || parse_atx_heading_at(line, start_col).is_some()
        || is_thematic_break_at(line, start_col)
        || strip_blockquote_prefix_at(line, start_col).is_some()
        || parse_list_marker_at(line, start_col)
            .is_some_and(|m| (!m.ordered || m.start == 1) && !is_blank(&line[m.marker_end_idx..]))
        || HtmlBlockType::match_start_at(line, start_col, false).is_some()
        || parse_footnote_def_start_at(line, start_col).is_some()
}

#[inline]
fn is_non_para_block_interrupt_at(line: &str, start_col: usize) -> bool {
    parse_fence_open_at(line, start_col).is_some()
        || parse_atx_heading_at(line, start_col).is_some()
        || is_thematic_break_at(line, start_col)
        || strip_blockquote_prefix_at(line, start_col).is_some()
        || parse_list_marker_at(line, start_col).is_some()
        || HtmlBlockType::match_start_at(line, start_col, true).is_some()
        || parse_footnote_def_start_at(line, start_col).is_some()
}

// ---------------------------------------------------------------------------
// Chunked LineCursor driver over `ReadAt`
// ---------------------------------------------------------------------------

/// Runs `machine` over any `ReadAt` in bounded 64 KiB streaming windows with cross-chunk UTF-8
/// validation, offset-0 BOM handling, and deferred `\r\n` normalization.
#[inline]
pub(super) fn run_block_machine_read_at<S: BlockSink>(
    ra: &dyn ReadAt,
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
    mut machine: BlockMachine<S>,
    strip_bom: bool,
) -> Result<S, MarkdownError> {
    run_block_machine_read_at_dyn(
        ra,
        opts,
        cancel,
        &mut machine.core,
        &mut machine.sink,
        strip_bom,
    )?;
    Ok(machine.sink)
}

fn run_block_machine_read_at_dyn(
    ra: &dyn ReadAt,
    opts: &MarkdownOptions,
    cancel: &dyn CancelToken,
    core: &mut BlockMachineCore,
    sink: &mut dyn BlockSink,
    strip_bom: bool,
) -> Result<(), MarkdownError> {
    if cancel.is_cancelled() {
        return Err(MarkdownError::Cancelled);
    }
    let total_len = ra.len();
    if total_len > opts.max_bytes as u64 {
        return Err(MarkdownError::ByteLimitExceeded);
    }
    if let Some(all) = ra.as_slice() {
        let all_str = core::str::from_utf8(all).map_err(|_| MarkdownError::InvalidUtf8)?;
        let bom_off = if strip_bom && all.starts_with(b"\xEF\xBB\xBF") {
            3
        } else {
            0
        };
        let mut pos = bom_off;
        let mut line_num = 1u32;
        while pos < all.len() {
            if (line_num & 0x3FF) == 0 && cancel.is_cancelled() {
                return Err(MarkdownError::Cancelled);
            }
            let ls = kern_md::scan_line_end(&all[pos..]);
            let line = &all_str[pos..pos + ls.content_len];
            let meta = LineMeta {
                byte_start: pos as u64,
                byte_end: (pos + ls.content_len) as u64,
                next_byte: (pos + ls.total_len) as u64,
                line_num,
                has_nul: ls.has_nul,
            };
            core.feed_line(sink, line, meta)?;
            pos += ls.total_len;
            line_num = line_num.saturating_add(1);
        }
        sink.on_line_count(line_num.saturating_sub(1));
        return core.finish(sink, total_len);
    }

    const WIN: usize = 64 * 1024;
    const MAX_LINE_BUF: usize = 64 * 1024;
    let mut win = Vec::new();
    let win_len = total_len.min(WIN as u64) as usize;
    win.try_reserve_exact(win_len)
        .map_err(|_| MarkdownError::OutOfMemory)?;
    win.resize(win_len, 0);

    let mut utf8 = Utf8StreamChecker::new();
    let mut line_buf: Vec<u8> = Vec::new();
    let mut line_truncated = false;
    let mut html_trunc_kind: Option<HtmlBlockType> = None;
    let mut html_trunc_end = false;
    let mut html_tail = [0u8; 16];
    let mut html_tail_len = 0usize;
    let mut line_has_nul = false;
    let mut line_start = 0u64;
    let mut line_num = 1u32;
    let mut deferred_cr: Option<u64> = None;
    let mut bom_checked = false;
    let mut offset = 0u64;

    while offset < total_len {
        if cancel.is_cancelled() {
            return Err(MarkdownError::Cancelled);
        }
        let to_read = (total_len - offset).min(win.len() as u64) as usize;
        ra.read_exact_at(offset, &mut win[..to_read])
            .map_err(MarkdownError::Io)?;
        let chunk = &win[..to_read];
        utf8.feed(chunk)?;

        let mut i = 0usize;
        if let Some(cr_pos) = deferred_cr.take() {
            let (next_b, consume_lf) = if chunk.first() == Some(&b'\n') {
                (cr_pos + 2, 1)
            } else {
                (cr_pos + 1, 0)
            };
            let s = utf8_valid_prefix(&line_buf);
            core.feed_line(
                sink,
                s,
                LineMeta {
                    byte_start: line_start,
                    byte_end: cr_pos,
                    next_byte: next_b,
                    line_num,
                    has_nul: line_has_nul,
                },
            )?;
            if html_trunc_end {
                core.close_html_block_if_open(sink, cr_pos, line_num)?;
            }
            line_buf.clear();
            line_truncated = false;
            html_trunc_kind = None;
            html_trunc_end = false;
            html_tail_len = 0;
            line_has_nul = false;
            line_start = next_b;
            line_num = line_num.saturating_add(1);
            i = consume_lf;
        }
        if !bom_checked {
            bom_checked = true;
            if strip_bom && offset == 0 && chunk.starts_with(b"\xEF\xBB\xBF") {
                i = 3;
                line_start = 3;
            }
        }
        while i < chunk.len() {
            let ls = kern_md::scan_line_end(&chunk[i..]);
            let seg = &chunk[i..i + ls.content_len];
            line_has_nul |= ls.has_nul;
            let mut overflow_seg: &[u8] = &[];
            if !line_truncated {
                let rem = MAX_LINE_BUF.saturating_sub(line_buf.len());
                if seg.len() <= rem {
                    line_buf.extend_from_slice(seg);
                } else {
                    line_buf.extend_from_slice(&seg[..rem]);
                    overflow_seg = &seg[rem..];
                    let take = line_buf.len().min(16);
                    html_tail[..take].copy_from_slice(&line_buf[line_buf.len() - take..]);
                    html_tail_len = take;
                    line_truncated = true;
                    let (probed, probed_col, matched_all) = strip_container_prefixes_for_html_probe(
                        utf8_valid_prefix(&line_buf),
                        &core.containers,
                        core.max_depth,
                    );
                    html_trunc_kind = match core.leaf {
                        ActiveLeaf::HtmlBlock { kind } if matched_all => {
                            (!matches!(kind, HtmlBlockType::Type6 | HtmlBlockType::Type7))
                                .then_some(kind)
                        }
                        ActiveLeaf::FencedCode { .. } if matched_all => None,
                        _ => HtmlBlockType::match_start_at(&probed, probed_col, false).and_then(
                            |(k, closes)| {
                                if !closes
                                    && !matches!(k, HtmlBlockType::Type6 | HtmlBlockType::Type7)
                                {
                                    Some(k)
                                } else {
                                    None
                                }
                            },
                        ),
                    };
                }
            } else {
                overflow_seg = seg;
            }
            if line_truncated
                && !html_trunc_end
                && !overflow_seg.is_empty()
                && let Some(kind) = html_trunc_kind
            {
                if html_end_in_chunk(kind, &html_tail[..html_tail_len], overflow_seg) {
                    html_trunc_end = true;
                } else {
                    update_html_tail(&mut html_tail, &mut html_tail_len, overflow_seg);
                }
            }
            match ls.end {
                kern_md::LineEnd::Eof => {
                    i += ls.total_len;
                }
                kern_md::LineEnd::Cr
                    if i + ls.content_len + 1 == chunk.len()
                        && offset + to_read as u64 != total_len =>
                {
                    deferred_cr = Some(offset + (i + ls.content_len) as u64);
                    i += ls.total_len;
                }
                kern_md::LineEnd::Lf | kern_md::LineEnd::CrLf | kern_md::LineEnd::Cr => {
                    let abs_end = offset + (i + ls.content_len) as u64;
                    let abs_next = offset + (i + ls.total_len) as u64;
                    let s = utf8_valid_prefix(&line_buf);
                    core.feed_line(
                        sink,
                        s,
                        LineMeta {
                            byte_start: line_start,
                            byte_end: abs_end,
                            next_byte: abs_next,
                            line_num,
                            has_nul: line_has_nul,
                        },
                    )?;
                    if html_trunc_end {
                        core.close_html_block_if_open(sink, abs_end, line_num)?;
                    }
                    line_buf.clear();
                    line_truncated = false;
                    html_trunc_kind = None;
                    html_trunc_end = false;
                    html_tail_len = 0;
                    line_has_nul = false;
                    line_start = abs_next;
                    line_num = line_num.saturating_add(1);
                    if (line_num & 0x3FF) == 0 && cancel.is_cancelled() {
                        return Err(MarkdownError::Cancelled);
                    }
                    i += ls.total_len;
                }
            }
        }
        offset += to_read as u64;
    }

    utf8.finish()?;
    let total_lines = if let Some(cr_pos) = deferred_cr.take() {
        let s = utf8_valid_prefix(&line_buf);
        core.feed_line(
            sink,
            s,
            LineMeta {
                byte_start: line_start,
                byte_end: cr_pos,
                next_byte: cr_pos + 1,
                line_num,
                has_nul: line_has_nul,
            },
        )?;
        if html_trunc_end {
            core.close_html_block_if_open(sink, cr_pos, line_num)?;
        }
        line_num
    } else if !line_buf.is_empty() || line_truncated {
        let s = utf8_valid_prefix(&line_buf);
        core.feed_line(
            sink,
            s,
            LineMeta {
                byte_start: line_start,
                byte_end: total_len,
                next_byte: total_len,
                line_num,
                has_nul: line_has_nul,
            },
        )?;
        if html_trunc_end {
            core.close_html_block_if_open(sink, total_len, line_num)?;
        }
        line_num
    } else {
        line_num.saturating_sub(1)
    };
    sink.on_line_count(total_lines);
    core.finish(sink, total_len)
}

#[inline]
pub(super) fn find_subseq_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let Some(&first) = needle.first() else {
        return Some(0);
    };
    let mut i = 0usize;
    while let Some(rel) = kern_md::memchr_byte(first, &haystack[i..]) {
        let p = i + rel;
        if haystack[p..].starts_with(needle) {
            return Some(p);
        }
        i = p + 1;
    }
    None
}

#[inline]
fn html_end_bytes(kind: HtmlBlockType, bytes: &[u8]) -> bool {
    match kind {
        HtmlBlockType::Type1 => {
            let mut i = 0usize;
            while let Some(rel) = kern_md::memchr_byte(b'<', &bytes[i..]) {
                let p = i + rel;
                if bytes.get(p + 1) == Some(&b'/') {
                    let after = &bytes[p + 2..];
                    for tag in [b"pre>".as_slice(), b"script>", b"style>", b"textarea>"] {
                        if after.len() >= tag.len() && after[..tag.len()].eq_ignore_ascii_case(tag)
                        {
                            return true;
                        }
                    }
                }
                i = p + 1;
            }
            false
        }
        HtmlBlockType::Type2 => find_subseq_bytes(bytes, b"-->").is_some(),
        HtmlBlockType::Type3 => find_subseq_bytes(bytes, b"?>").is_some(),
        HtmlBlockType::Type4 => kern_md::memchr_byte(b'>', bytes).is_some(),
        HtmlBlockType::Type5 => find_subseq_bytes(bytes, b"]]>").is_some(),
        HtmlBlockType::Type6 | HtmlBlockType::Type7 => false,
    }
}

#[inline]
fn html_end_in_chunk(kind: HtmlBlockType, tail: &[u8], seg: &[u8]) -> bool {
    if !tail.is_empty() && !seg.is_empty() {
        let mut bridge = [0u8; 32];
        let tlen = tail.len().min(16);
        let slen = seg.len().min(16);
        bridge[..tlen].copy_from_slice(&tail[tail.len() - tlen..]);
        bridge[tlen..tlen + slen].copy_from_slice(&seg[..slen]);
        if html_end_bytes(kind, &bridge[..tlen + slen]) {
            return true;
        }
    }
    html_end_bytes(kind, seg)
}

#[inline]
fn update_html_tail(tail: &mut [u8; 16], tail_len: &mut usize, seg: &[u8]) {
    if seg.len() >= 16 {
        tail.copy_from_slice(&seg[seg.len() - 16..]);
        *tail_len = 16;
    } else {
        let keep = (*tail_len).min(16 - seg.len());
        if keep > 0 && keep < *tail_len {
            tail.copy_within(*tail_len - keep..*tail_len, 0);
        }
        tail[keep..keep + seg.len()].copy_from_slice(seg);
        *tail_len = keep + seg.len();
    }
}

/// Peels open container continuations and newly opened container prefixes (blockquotes, list
/// markers, footnote definitions) from a truncated >64 KiB streaming line so
/// `HtmlBlockType::match_start_at` detects single-line HTML blocks inside containers before
/// scanning overflow bytes. Returns `(probed_content, virtual_col, matched_all_open_containers)`.
fn strip_container_prefixes_for_html_probe<'a>(
    line: &'a str,
    containers: &[ContainerFrame],
    max_depth: usize,
) -> (Cow<'a, str>, usize, bool) {
    let mut cur: Cow<'a, str> = Cow::Borrowed(line);
    let mut col = 0usize;
    let mut matched_all = true;
    for frame in containers {
        match frame.kind {
            ContainerKind::BlockQuote => {
                if let Some((sub, next_col)) = strip_blockquote_prefix_at(&cur, col) {
                    cur = Cow::Owned(sub.into_owned());
                    col = next_col;
                } else {
                    matched_all = false;
                    break;
                }
            }
            ContainerKind::List { .. } => {}
            ContainerKind::ListItem {
                required_indent,
                empty_second_line_blocked,
                ..
            } => {
                if !empty_second_line_blocked
                    && leading_spaces_at(&cur, col).0 >= required_indent as usize
                {
                    let (sub, consumed) =
                        strip_indent_cols_counted(&cur, col, required_indent as usize);
                    cur = Cow::Owned(sub.into_owned());
                    col += consumed;
                } else {
                    matched_all = false;
                    break;
                }
            }
            ContainerKind::FootnoteDef => {
                if leading_spaces_at(&cur, col).0 >= TAB_SIZE as usize {
                    let (sub, consumed) = strip_indent_cols_counted(&cur, col, TAB_SIZE as usize);
                    cur = Cow::Owned(sub.into_owned());
                    col += consumed;
                } else {
                    matched_all = false;
                    break;
                }
            }
        }
    }
    let limit = max_depth.max(1);
    for _ in 0..limit {
        if leading_spaces_at(&cur, col).0 > 3 {
            break;
        }
        if let Some((sub, next_col)) = strip_blockquote_prefix_at(&cur, col) {
            cur = Cow::Owned(sub.into_owned());
            col = next_col;
            continue;
        }
        if let Some((_, after_colon, after_colon_col)) = parse_footnote_def_start_at(&cur, col) {
            let (ws_cols, ws_idx) = leading_spaces_at(after_colon, after_colon_col);
            cur = Cow::Owned(String::from(&after_colon[ws_idx..]));
            col = after_colon_col + ws_cols;
            continue;
        }
        if let Some(m) = parse_list_marker_at(&cur, col) {
            let (line_after, next_col) = if m.strip_one_col {
                let (sub, consumed) =
                    strip_indent_cols_counted(&cur[m.marker_end_idx..], m.marker_end_col, 1);
                (sub.into_owned(), m.marker_end_col + consumed)
            } else {
                (String::from(&cur[m.after_idx..]), m.next_col)
            };
            cur = Cow::Owned(line_after);
            col = next_col;
            continue;
        }
        break;
    }
    (cur, col, matched_all)
}

#[inline]
fn utf8_valid_prefix(buf: &[u8]) -> &str {
    let mut end = buf.len();
    for _ in 0..4 {
        if let Ok(s) = core::str::from_utf8(&buf[..end]) {
            return s;
        }
        if end == 0 {
            break;
        }
        end -= 1;
    }
    ""
}

struct Utf8StreamChecker {
    carry: [u8; 3],
    carry_len: usize,
}

impl Utf8StreamChecker {
    const fn new() -> Self {
        Self {
            carry: [0; 3],
            carry_len: 0,
        }
    }

    fn feed(&mut self, mut chunk: &[u8]) -> Result<(), MarkdownError> {
        if self.carry_len > 0 {
            let mut tmp = [0u8; 6];
            tmp[..self.carry_len].copy_from_slice(&self.carry[..self.carry_len]);
            let take = chunk.len().min(6 - self.carry_len);
            tmp[self.carry_len..self.carry_len + take].copy_from_slice(&chunk[..take]);
            let total = self.carry_len + take;
            match core::str::from_utf8(&tmp[..total]) {
                Ok(_) => {
                    self.carry_len = 0;
                    chunk = &chunk[take..];
                }
                Err(e) => {
                    if e.error_len().is_some() {
                        return Err(MarkdownError::InvalidUtf8);
                    }
                    let valid = e.valid_up_to();
                    if valid == 0 {
                        if total >= 4 {
                            return Err(MarkdownError::InvalidUtf8);
                        }
                        self.carry[..total].copy_from_slice(&tmp[..total]);
                        self.carry_len = total;
                        return Ok(());
                    }
                    let consumed = valid.saturating_sub(self.carry_len);
                    self.carry_len = 0;
                    chunk = &chunk[consumed..];
                }
            }
        }
        match core::str::from_utf8(chunk) {
            Ok(_) => Ok(()),
            Err(e) => {
                if e.error_len().is_some() {
                    return Err(MarkdownError::InvalidUtf8);
                }
                let rem = &chunk[e.valid_up_to()..];
                if rem.len() > 3 {
                    return Err(MarkdownError::InvalidUtf8);
                }
                self.carry[..rem.len()].copy_from_slice(rem);
                self.carry_len = rem.len();
                Ok(())
            }
        }
    }

    fn finish(self) -> Result<(), MarkdownError> {
        if self.carry_len != 0 {
            Err(MarkdownError::InvalidUtf8)
        } else {
            Ok(())
        }
    }
}

/// Fast O(1)-RAM validation sink driven by [`BlockMachine`].
pub(super) struct ValidateBlockSink;

impl BlockSink for ValidateBlockSink {}

/// Single-pass `RefDefMap` collector helper used by `table.rs`.
#[cfg(feature = "__columnar")]
pub(super) struct RefDefCollectSink {
    pub refs: BTreeMap<String, (String, Option<String>)>,
}

#[cfg(feature = "__columnar")]
impl RefDefCollectSink {
    pub(super) fn new() -> Self {
        Self {
            refs: BTreeMap::new(),
        }
    }
}

#[cfg(feature = "__columnar")]
impl BlockSink for RefDefCollectSink {
    #[inline]
    fn wants_ref_defs(&self) -> bool {
        true
    }

    #[inline]
    fn on_ref_def(&mut self, key: String, dest: String, title: Option<String>) {
        self.refs.entry(key).or_insert((dest, title));
    }
}
