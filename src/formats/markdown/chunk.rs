//! Leaf-scoped 9-field BM25F structural Markdown section chunker (`#![forbid(unsafe_code)]`,
//! `no_std + alloc`).
//!
//! Splits a Markdown document into minimal-scope section chunks (direct blocks only, never
//! duplicating nested child `<section>` text; level-0 `"_preamble"` for pre-heading prose),
//! populates the 9 BM25F fields with breadcrumb deduplication, hierarchical tag expansion, and
//! code identifier splitting, and sub-chunks oversized sections strictly at AST block boundaries
//! while repeating GFM table header + separator rows across split segments.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::BTreeSet;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::NeverCancel;
use crate::kern::markdown as kern_md;

use super::block::{parse_table_delim, split_table_row};
use super::frontmatter::{FmValue, parse_frontmatter, unquote_scalar};
use super::inline_fast::{InlineScratch, extract_plain_text};
use super::scan::{MarkdownIndex, scan_markdown_bytes};
use super::{MarkdownError, MarkdownOptions};

const MAX_FM_FIELD_BYTES: usize = 4096;
const MAX_TAG_EXPAND_DEPTH: usize = 16;

/// Recommended Robertson-Zaragoza BM25F saturation parameter `k1` for Markdown sections.
pub const BM25F_K1: f64 = 1.25;

/// Number of structured BM25F fields emitted per [`MarkdownSectionChunk`].
pub const BM25F_FIELD_COUNT: usize = 9;

/// Canonical BM25F field names in schema order.
pub const BM25F_FIELD_NAMES: [&str; BM25F_FIELD_COUNT] = [
    "doc_title",
    "frontmatter_tags",
    "section_heading",
    "heading_breadcrumb",
    "frontmatter_meta",
    "code_identifiers",
    "table_headers_cells",
    "link_anchors",
    "prose_body",
];

/// Default per-field BM25F weights `w_f` aligned with [`BM25F_FIELD_NAMES`].
pub const BM25F_FIELD_WEIGHTS: [f64; BM25F_FIELD_COUNT] =
    [4.0, 3.5, 3.2, 1.6, 1.5, 1.4, 1.3, 1.2, 1.0];

/// Default per-field BM25F length-normalization parameters `b_f` aligned with [`BM25F_FIELD_NAMES`].
pub const BM25F_FIELD_B: [f64; BM25F_FIELD_COUNT] =
    [0.25, 0.00, 0.30, 0.20, 0.35, 0.40, 0.50, 0.30, 0.65];

/// Default maximum UTF-8 byte length of a single leaf chunk (~1,200 tokens) before block-boundary
/// sub-chunking kicks in.
pub const DEFAULT_MAX_CHUNK_BYTES: usize = 4800;

/// Field indices matching [`BM25F_FIELD_NAMES`].
pub const FIELD_DOC_TITLE: usize = 0;
/// `frontmatter_tags` field index.
pub const FIELD_FRONTMATTER_TAGS: usize = 1;
/// `section_heading` field index.
pub const FIELD_SECTION_HEADING: usize = 2;
/// `heading_breadcrumb` field index.
pub const FIELD_HEADING_BREADCRUMB: usize = 3;
/// `frontmatter_meta` field index.
pub const FIELD_FRONTMATTER_META: usize = 4;
/// `code_identifiers` field index.
pub const FIELD_CODE_IDENTIFIERS: usize = 5;
/// `table_headers_cells` field index.
pub const FIELD_TABLE_HEADERS_CELLS: usize = 6;
/// `link_anchors` field index.
pub const FIELD_LINK_ANCHORS: usize = 7;
/// `prose_body` field index.
pub const FIELD_PROSE_BODY: usize = 8;

/// One leaf-scoped structural Markdown section chunk (or block-aligned sub-chunk) ready for
/// 9-field BM25F indexing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MarkdownSectionChunk {
    /// Section anchor slug (`"_preamble"` for level-0 pre-heading prose).
    pub slug: String,
    /// Heading rank (`0` for preamble, `1..=6` for H1..H6).
    pub level: u8,
    /// Zero-based index within the enclosing section's sub-chunks.
    pub chunk_index: u32,
    /// Total number of sub-chunks emitted for the enclosing section.
    pub chunk_count: u32,
    /// Zero-based UTF-8 byte start offset of this chunk in the source document.
    pub chunk_byte_start: u64,
    /// Exclusive UTF-8 byte end offset of this chunk in the source document.
    pub chunk_byte_end: u64,
    /// 1-based inclusive start line of this chunk.
    pub chunk_line_start: u32,
    /// 1-based inclusive end line of this chunk.
    pub chunk_line_end: u32,
    /// Zero-based UTF-8 byte start offset of the enclosing leaf section.
    pub section_byte_start: u64,
    /// Exclusive UTF-8 byte end offset of the enclosing leaf section.
    pub section_byte_end: u64,
    /// 1-based inclusive start line of the enclosing leaf section.
    pub section_line_start: u32,
    /// 1-based inclusive end line of the enclosing leaf section.
    pub section_line_end: u32,
    /// Nine populated BM25F fields aligned with [`BM25F_FIELD_NAMES`].
    pub fields: [String; BM25F_FIELD_COUNT],
    /// Raw direct Markdown content for this chunk (table headers repeated on split table segments).
    pub content: String,
}

/// Chunks a Markdown document into minimal-scope 9-field BM25F section chunks using
/// [`DEFAULT_MAX_CHUNK_BYTES`].
pub fn chunk_markdown_bytes(bytes: &[u8]) -> Result<Vec<MarkdownSectionChunk>, MarkdownError> {
    chunk_markdown_bytes_with_limit(bytes, DEFAULT_MAX_CHUNK_BYTES)
}

/// Chunks a Markdown document into minimal-scope 9-field BM25F section chunks with an explicit
/// `max_chunk_bytes` soft limit for oversized leaf sections.
pub fn chunk_markdown_bytes_with_limit(
    bytes: &[u8],
    max_chunk_bytes: usize,
) -> Result<Vec<MarkdownSectionChunk>, MarkdownError> {
    let md_opts = MarkdownOptions::default();
    let index = scan_markdown_bytes(bytes, &md_opts, &NeverCancel)?;
    Ok(chunk_markdown_with_index(bytes, &index, max_chunk_bytes))
}

/// Chunks a Markdown document reusing a pre-scanned [`MarkdownIndex`].
#[must_use]
pub fn chunk_markdown_with_index(
    bytes: &[u8],
    index: &MarkdownIndex,
    max_chunk_bytes: usize,
) -> Vec<MarkdownSectionChunk> {
    let text = match core::str::from_utf8(bytes) {
        Ok(s) => s,
        Err(_) => return Vec::new(),
    };
    let cap = max_chunk_bytes.max(1);
    let fm = parse_chunk_frontmatter(text, index);
    let first_h1 = index
        .headings
        .iter()
        .find(|h| h.level == 1)
        .map(|h| h.title.as_str());
    let doc_title = clean_zwsp(
        fm.title
            .as_deref()
            .filter(|t| !t.is_empty())
            .or(first_h1)
            .unwrap_or(""),
    );

    let mut out = Vec::new();
    let mut scratch = InlineScratch::new();
    let mut plain_buf = String::new();
    let mut ancestors: Vec<&str> = Vec::new();

    // Level-0 `_preamble` for non-whitespace content before the first heading (or full headingless doc).
    let bom_skip = if index.frontmatter.is_none() && text.starts_with('\u{FEFF}') {
        3usize
    } else {
        0usize
    };
    let pre_start = index
        .frontmatter
        .as_ref()
        .map_or(bom_skip, |f| (f.byte_end as usize).min(text.len()));
    let pre_end = index
        .headings
        .first()
        .map_or(text.len(), |h| (h.byte_start as usize).min(text.len()));
    if pre_start < pre_end
        && text
            .get(pre_start..pre_end)
            .is_some_and(|s| s.chars().any(|c| !c.is_whitespace()))
    {
        let pre_line_start = index
            .frontmatter
            .as_ref()
            .map_or(1u32, |f| f.line_end.saturating_add(1));
        let pre_line_end = index.headings.first().map_or(
            u32::try_from(index.stats.lines.max(1)).unwrap_or(u32::MAX),
            |h| h.line_start.saturating_sub(1).max(pre_line_start),
        );
        emit_leaf_section_chunks(
            text,
            pre_start,
            pre_start,
            pre_end,
            pre_line_start,
            pre_line_start,
            pre_line_end,
            "_preamble",
            0,
            "",
            &[],
            &doc_title,
            &fm.tags,
            &fm.meta,
            cap,
            &mut scratch,
            &mut plain_buf,
            &mut out,
        );
    }

    for (hi, h) in index.headings.iter().enumerate() {
        let sec_start = (h.byte_start as usize).min(text.len());
        let direct_end = index
            .headings
            .get(hi + 1)
            .map_or(text.len(), |nh| (nh.byte_start as usize).min(text.len()));
        let direct_body_start = (h.byte_end as usize).min(direct_end);
        if text.get(direct_body_start..direct_end).is_none() {
            continue;
        }
        let sec_line_start = h.line_start;
        let sec_line_end = index.headings.get(hi + 1).map_or(
            u32::try_from(index.stats.lines.max(u64::from(h.line_end))).unwrap_or(u32::MAX),
            |nh| nh.line_start.saturating_sub(1).max(h.line_end),
        );

        // Collect ancestor titles excluding self.
        ancestors.clear();
        let mut p = h.parent_idx;
        let mut guard = 0usize;
        while let Some(pi) = p {
            if guard >= 16 || pi >= index.headings.len() {
                break;
            }
            guard += 1;
            ancestors.push(index.headings[pi].title.as_str());
            p = index.headings[pi].parent_idx;
        }
        ancestors.reverse();

        emit_leaf_section_chunks(
            text,
            sec_start,
            direct_body_start,
            direct_end,
            sec_line_start,
            h.line_end,
            sec_line_end,
            &h.slug,
            h.level,
            &h.title,
            &ancestors,
            &doc_title,
            &fm.tags,
            &fm.meta,
            cap,
            &mut scratch,
            &mut plain_buf,
            &mut out,
        );
    }

    out
}

fn push_capped_token(dst: &mut String, tok: &str, capped: &mut bool) -> bool {
    if *capped {
        return false;
    }
    let sep = usize::from(!dst.is_empty());
    if dst.len().saturating_add(sep).saturating_add(tok.len()) > MAX_FM_FIELD_BYTES {
        *capped = true;
        return false;
    }
    if sep > 0 {
        dst.push(' ');
    }
    dst.push_str(tok);
    true
}

#[derive(Default)]
struct ChunkFrontmatter {
    title: Option<String>,
    tags: String,
    meta: String,
}

fn parse_chunk_frontmatter(text: &str, index: &MarkdownIndex) -> ChunkFrontmatter {
    let mut out = ChunkFrontmatter::default();
    let mut seen_tags: BTreeSet<String> = BTreeSet::new();
    let mut tags_capped = false;
    let mut meta_capped = false;
    let Some(fm) = &index.frontmatter else {
        return out;
    };
    let s = (fm.body_start as usize).min(text.len());
    let e = (fm.body_end as usize).min(text.len());
    let Some(fm_text) = text.get(s..e).filter(|t| !t.is_empty()) else {
        return out;
    };
    for entry in parse_frontmatter(fm_text, Some(fm.lang)) {
        let k = entry.key;
        if k.eq_ignore_ascii_case("title") {
            if let FmValue::Scalar { text: v, .. } = entry.value
                && out.title.is_none()
                && !v.is_empty()
            {
                out.title = Some(v);
            }
        } else if k.eq_ignore_ascii_case("tags") || k.eq_ignore_ascii_case("aliases") {
            match entry.value {
                FmValue::List(items) => {
                    for item in items {
                        if tags_capped {
                            break;
                        }
                        push_expanded_tag(&mut out.tags, &mut seen_tags, &mut tags_capped, &item);
                    }
                }
                FmValue::Scalar { text: v, .. } => {
                    push_expanded_tag(&mut out.tags, &mut seen_tags, &mut tags_capped, &v);
                }
                FmValue::Map(_) => {}
            }
        } else if let FmValue::Scalar { text: v, .. } = entry.value
            && !v.is_empty()
            && push_capped_token(&mut out.meta, &v, &mut meta_capped)
        {
            let sep = usize::from(!out.meta.is_empty());
            let kv_len = k.len().saturating_add(1).saturating_add(v.len());
            if out.meta.len().saturating_add(sep).saturating_add(kv_len) > MAX_FM_FIELD_BYTES {
                meta_capped = true;
            } else {
                if sep > 0 {
                    out.meta.push(' ');
                }
                out.meta.push_str(&k);
                out.meta.push(':');
                out.meta.push_str(&v);
            }
        }
    }
    out
}

fn clean_zwsp(s: &str) -> String {
    s.trim_start_matches('\u{200B}').trim().into()
}

fn push_expanded_tag(tags: &mut String, seen: &mut BTreeSet<String>, capped: &mut bool, raw: &str) {
    if *capped {
        return;
    }
    let cleaned = unquote_scalar(raw).0.trim().trim_start_matches('#');
    if cleaned.is_empty() {
        return;
    }
    // Expand hierarchical `#ops/k8s/prod` (and `/ops/k8s/prod`) -> `ops`, `ops/k8s`, `ops/k8s/prod`
    // up to `MAX_TAG_EXPAND_DEPTH` segments.
    let mut prefix = String::new();
    let mut depth = 0usize;
    for seg in cleaned.split('/') {
        let seg = seg.trim();
        if seg.is_empty() {
            continue;
        }
        if depth >= MAX_TAG_EXPAND_DEPTH {
            break;
        }
        depth += 1;
        if !prefix.is_empty() {
            prefix.push('/');
        }
        prefix.push_str(seg);
        if !seen.contains(&prefix) && push_capped_token(tags, &prefix, capped) {
            seen.insert(prefix.clone());
        }
        if *capped {
            break;
        }
    }
}

/// Splits `camelCase`, `PascalCase`, `snake_case`, `kebab-case`, `/`, and `::` while preserving
/// the raw identifier token.
fn expand_code_identifiers(raw: &str, out: &mut String) {
    let mut ranges: Vec<(usize, usize)> = Vec::new();
    let mut flush = |tok: &str, dst: &mut String| {
        if tok.is_empty() {
            return;
        }
        if !dst.is_empty() {
            dst.push(' ');
        }
        dst.push_str(tok);
        ranges.clear();
        collect_identifier_part_ranges(tok, &mut ranges);
        for &(s, e) in &ranges {
            let p = &tok[s..e];
            if p != tok {
                dst.push(' ');
                dst.push_str(p);
            }
        }
    };
    let mut tok_start: Option<usize> = None;
    for (idx, ch) in raw.char_indices() {
        if ch.is_alphanumeric() || matches!(ch, '_' | '-' | ':' | '/') {
            if tok_start.is_none() {
                tok_start = Some(idx);
            }
        } else if let Some(s) = tok_start.take() {
            flush(&raw[s..idx], out);
        }
    }
    if let Some(s) = tok_start {
        flush(&raw[s..], out);
    }
}

fn collect_identifier_part_ranges(tok: &str, parts: &mut Vec<(usize, usize)>) {
    const LINEAR_DEDUP_LIMIT: usize = 16;
    let mut large_seen: Option<BTreeSet<&str>> = None;
    let mut push_unique = |parts: &mut Vec<(usize, usize)>, s: usize, e: usize| {
        if s >= e {
            return;
        }
        let slice = &tok[s..e];
        if let Some(set) = &mut large_seen {
            if set.insert(slice) {
                parts.push((s, e));
            }
        } else if !parts.iter().any(|&(ps, pe)| &tok[ps..pe] == slice) {
            if parts.len() == LINEAR_DEDUP_LIMIT {
                let mut set: BTreeSet<&str> = parts.iter().map(|&(ps, pe)| &tok[ps..pe]).collect();
                set.insert(slice);
                large_seen = Some(set);
            }
            parts.push((s, e));
        }
    };
    let mut start: Option<usize> = None;
    let mut prev: Option<char> = None;
    let mut it = tok.char_indices().peekable();
    while let Some((idx, ch)) = it.next() {
        if matches!(ch, '_' | '-' | ':' | '/') {
            if let Some(s) = start.take() {
                push_unique(parts, s, idx);
            }
            prev = Some(ch);
            continue;
        }
        if ch.is_uppercase()
            && let Some(s) = start
            && let Some(pc) = prev
            && (pc.is_lowercase()
                || (pc.is_uppercase() && it.peek().is_some_and(|&(_, nc)| nc.is_lowercase())))
        {
            push_unique(parts, s, idx);
            start = Some(idx);
        } else if start.is_none() {
            start = Some(idx);
        }
        prev = Some(ch);
    }
    if let Some(s) = start {
        push_unique(parts, s, tok.len());
    }
}

fn build_deduped_breadcrumb(doc_title: &str, heading: &str, ancestors: &[&str]) -> String {
    if ancestors.is_empty() {
        return String::new();
    }
    let mut seen: BTreeSet<String> = BTreeSet::new();
    let add_tokens = |s: &str, set: &mut BTreeSet<String>| {
        for w in s.split(|c: char| !c.is_alphanumeric()) {
            if !w.is_empty() {
                set.insert(w.to_lowercase());
            }
        }
    };
    add_tokens(doc_title, &mut seen);
    add_tokens(heading, &mut seen);

    let mut out = String::new();
    for anc in ancestors {
        for w in anc.split(|c: char| !c.is_alphanumeric()) {
            if w.is_empty() {
                continue;
            }
            let lc = w.to_lowercase();
            if seen.insert(lc) {
                if !out.is_empty() {
                    out.push(' ');
                }
                out.push_str(w);
            }
        }
    }
    out
}

#[derive(Clone)]
struct RawBlock<'a> {
    start: usize,
    end: usize,
    line_start: u32,
    line_end: u32,
    is_table: bool,
    is_code: bool,
    code_lang: &'a str,
    code_body_range: (usize, usize),
    text: Cow<'a, str>,
}

fn parse_fence_start(trimmed: &str) -> Option<(u8, usize, &str)> {
    let bytes = trimmed.as_bytes();
    let fch = *bytes.first()?;
    if !matches!(fch, b'`' | b'~') {
        return None;
    }
    let flen = bytes.iter().take_while(|&&b| b == fch).count();
    if flen < 3 {
        return None;
    }
    let info = &trimmed[flen..];
    if fch == b'`' && info.contains('`') {
        return None;
    }
    Some((fch, flen, info))
}

fn parse_direct_blocks<'a>(body: &'a str, base_byte: usize, base_line: u32) -> Vec<RawBlock<'a>> {
    let mut blocks = Vec::new();
    if body.is_empty() {
        return blocks;
    }
    let bytes = body.as_bytes();
    let mut lines: Vec<(usize, usize, &'a str, u32)> = Vec::new();
    let mut off = 0usize;
    let mut line_idx = 0u32;
    while off < bytes.len() {
        let ls = kern_md::scan_line_end(&bytes[off..]);
        let content_end = off + ls.content_len;
        let end = off + ls.total_len;
        lines.push((
            off,
            end,
            &body[off..content_end],
            base_line.saturating_add(line_idx),
        ));
        off = end;
        line_idx = line_idx.saturating_add(1);
    }

    let mut i = 0usize;
    while i < lines.len() {
        let (ls, le, line_s, ln) = lines[i];
        let trimmed = line_s.trim_start();
        if trimmed.is_empty() {
            i += 1;
            continue;
        }
        // Fenced code block (per CommonMark §4.5, backtick fence info strings may not contain `` ` ``).
        if let Some((fch, flen, info)) = parse_fence_start(trimmed) {
            let lang = info
                .trim_start()
                .split(|c: char| c.is_whitespace() || c == ',')
                .next()
                .unwrap_or("");
            let b_start = ls;
            let l_start = ln;
            let inner_start = le;
            let mut inner_end = le;
            let mut b_end = le;
            let mut l_end = ln;
            i += 1;
            while i < lines.len() {
                let (cur_start, cur_end, cur_s, cur_ln) = lines[i];
                b_end = cur_end;
                l_end = cur_ln;
                let ct = cur_s.trim_start();
                let cflen = ct.bytes().take_while(|&b| b == fch).count();
                i += 1;
                if cflen >= flen && ct[cflen..].trim().is_empty() {
                    inner_end = cur_start;
                    break;
                }
                inner_end = cur_end;
            }
            blocks.push(RawBlock {
                start: base_byte + b_start,
                end: base_byte + b_end,
                line_start: l_start,
                line_end: l_end,
                is_table: false,
                is_code: true,
                code_lang: lang,
                code_body_range: (
                    inner_start.saturating_sub(b_start),
                    inner_end.saturating_sub(b_start),
                ),
                text: Cow::Borrowed(&body[b_start..b_end]),
            });
            continue;
        }
        // GFM pipe table (header row + delimiter row).
        if i + 1 < lines.len()
            && line_s.contains('|')
            && parse_table_delim(lines[i + 1].2).is_some()
        {
            let b_start = ls;
            let l_start = ln;
            let mut b_end = lines[i + 1].1;
            let mut l_end = lines[i + 1].3;
            i += 2;
            while i < lines.len() {
                let (_, cur_end, cur_s, cur_ln) = lines[i];
                if cur_s.trim().is_empty() || !cur_s.contains('|') {
                    break;
                }
                b_end = cur_end;
                l_end = cur_ln;
                i += 1;
            }
            blocks.push(RawBlock {
                start: base_byte + b_start,
                end: base_byte + b_end,
                line_start: l_start,
                line_end: l_end,
                is_table: true,
                is_code: false,
                code_lang: "",
                code_body_range: (0, 0),
                text: Cow::Borrowed(&body[b_start..b_end]),
            });
            continue;
        }
        // Regular prose / list / blockquote paragraph block up to blank line, fence, or table.
        let b_start = ls;
        let l_start = ln;
        let mut b_end = le;
        let mut l_end = ln;
        i += 1;
        while i < lines.len() {
            let (_, cur_end, cur_s, cur_ln) = lines[i];
            let ct = cur_s.trim_start();
            if ct.is_empty()
                || parse_fence_start(ct).is_some()
                || (i + 1 < lines.len()
                    && cur_s.contains('|')
                    && parse_table_delim(lines[i + 1].2).is_some())
            {
                break;
            }
            b_end = cur_end;
            l_end = cur_ln;
            i += 1;
        }
        blocks.push(RawBlock {
            start: base_byte + b_start,
            end: base_byte + b_end,
            line_start: l_start,
            line_end: l_end,
            is_table: false,
            is_code: false,
            code_lang: "",
            code_body_range: (0, 0),
            text: Cow::Borrowed(&body[b_start..b_end]),
        });
    }
    blocks
}

/// Scans `text` into `(start_off, end_off)` spans handling `\r\n`, `\n`, and `\r`.
fn scan_line_spans(text: &str) -> Vec<(usize, usize)> {
    let bytes = text.as_bytes();
    let mut spans = Vec::new();
    let mut off = 0usize;
    while off < bytes.len() {
        let ls = kern_md::scan_line_end(&bytes[off..]);
        let end = off + ls.total_len;
        spans.push((off, end));
        off = end;
    }
    spans
}

/// Splits an oversized GFM table block into segments `<= max_bytes`, repeating header + separator
/// rows at the top of every segment when the header is `< max_bytes / 2` (preventing quadratic
/// amplification bombs on pathological wide headers).
fn split_table_block<'a>(blk: &RawBlock<'a>, max_bytes: usize) -> Vec<RawBlock<'a>> {
    let raw = blk.text.as_ref();
    let spans = scan_line_spans(raw);
    if spans.len() <= 2 {
        return vec![blk.clone()];
    }
    let hdr_end_rel = spans[1].1;
    let hdr_prefix = &raw[spans[0].0..hdr_end_rel];
    let repeat_hdr = hdr_prefix.len() < max_bytes / 2;

    let mut out = Vec::new();
    let mut cur_text = String::from(hdr_prefix);
    let mut cur_start_byte = blk.start;
    let mut cur_start_line = blk.line_start;
    let mut byte_cursor = blk.start.saturating_add(hdr_end_rel);
    let mut line_cursor = blk.line_start.saturating_add(2);
    let mut rows_in_seg = 0usize;

    for &(rs, re) in &spans[2..] {
        let row_slice = &raw[rs..re];
        let row_len = re - rs;
        if rows_in_seg > 0 && cur_text.len().saturating_add(row_len) > max_bytes {
            out.push(RawBlock {
                start: cur_start_byte,
                end: byte_cursor.min(blk.end),
                line_start: cur_start_line,
                line_end: line_cursor.saturating_sub(1).max(cur_start_line),
                is_table: true,
                is_code: false,
                code_lang: "",
                code_body_range: (0, 0),
                text: Cow::Owned(cur_text),
            });
            cur_text = if repeat_hdr {
                String::from(hdr_prefix)
            } else {
                String::new()
            };
            cur_start_byte = byte_cursor;
            cur_start_line = line_cursor;
            rows_in_seg = 0;
        }
        cur_text.push_str(row_slice);
        byte_cursor = byte_cursor.saturating_add(row_len);
        line_cursor = line_cursor.saturating_add(1);
        rows_in_seg += 1;
    }
    if rows_in_seg > 0 {
        out.push(RawBlock {
            start: cur_start_byte,
            end: blk.end,
            line_start: cur_start_line,
            line_end: blk.line_end,
            is_table: true,
            is_code: false,
            code_lang: "",
            code_body_range: (0, 0),
            text: Cow::Owned(cur_text),
        });
    }
    out
}

#[allow(clippy::too_many_arguments)]
fn emit_leaf_section_chunks(
    full_text: &str,
    sec_start: usize,
    body_start: usize,
    body_end: usize,
    sec_line_start: u32,
    heading_line_end: u32,
    sec_line_end: u32,
    slug: &str,
    level: u8,
    heading: &str,
    ancestors: &[&str],
    doc_title: &str,
    tags_str: &str,
    fm_meta_str: &str,
    max_chunk_bytes: usize,
    scratch: &mut InlineScratch,
    plain_buf: &mut String,
    out: &mut Vec<MarkdownSectionChunk>,
) {
    let body = &full_text[body_start..body_end];
    let body_line_start = if level == 0 {
        sec_line_start
    } else {
        heading_line_end.saturating_add(1).min(sec_line_end)
    };
    let raw_blocks = parse_direct_blocks(body, body_start, body_line_start);

    let mut pieces: Vec<RawBlock<'_>> = Vec::new();
    for blk in raw_blocks {
        if blk.is_table && blk.text.len() > max_chunk_bytes {
            pieces.extend(split_table_block(&blk, max_chunk_bytes));
        } else {
            pieces.push(blk);
        }
    }

    // Group pieces into chunks <= max_chunk_bytes on block boundaries.
    let mut groups: Vec<Vec<RawBlock<'_>>> = Vec::new();
    let mut cur_group: Vec<RawBlock<'_>> = Vec::new();
    let mut cur_len = 0usize;
    for p in pieces {
        let p_len = p.text.len();
        if !cur_group.is_empty() && cur_len.saturating_add(p_len) > max_chunk_bytes {
            groups.push(core::mem::take(&mut cur_group));
            cur_len = 0;
        }
        cur_len = cur_len.saturating_add(p_len);
        cur_group.push(p);
    }
    if !cur_group.is_empty() {
        groups.push(cur_group);
    }
    if groups.is_empty() {
        groups.push(Vec::new());
    }

    let chunk_count = u32::try_from(groups.len()).unwrap_or(u32::MAX);
    let breadcrumb = build_deduped_breadcrumb(doc_title, heading, ancestors);
    let clean_heading = clean_zwsp(heading);

    // Collect inline body tags as well.
    for (ci, grp) in groups.into_iter().enumerate() {
        let mut content = String::new();
        let mut code_ids = String::new();
        let mut table_text = String::new();
        let mut link_anchors = String::new();
        let mut prose = String::new();
        let mut chunk_bstart = body_start as u64;
        let mut chunk_bend = body_end as u64;
        let mut chunk_lstart = sec_line_start;
        let mut chunk_lend = sec_line_end;
        let mut tags_field = String::from(tags_str);
        let mut seen_tags: Option<BTreeSet<String>> = None;

        if !grp.is_empty() {
            chunk_bstart = grp[0].start as u64;
            chunk_bend = grp[grp.len() - 1].end as u64;
            chunk_lstart = grp[0].line_start;
            chunk_lend = grp[grp.len() - 1].line_end;
            for blk in &grp {
                let btext = blk.text.as_ref();
                content.push_str(btext);
                if blk.is_code {
                    if !blk.code_lang.is_empty() {
                        if !code_ids.is_empty() {
                            code_ids.push(' ');
                        }
                        code_ids.push_str(blk.code_lang);
                    }
                    let (cs, ce) = blk.code_body_range;
                    let code_inner = btext.get(cs..ce).unwrap_or(btext);
                    expand_code_identifiers(code_inner, &mut code_ids);
                } else if blk.is_table {
                    let bbytes = btext.as_bytes();
                    let mut off = 0usize;
                    while off < bbytes.len() {
                        let ls = kern_md::scan_line_end(&bbytes[off..]);
                        let line = &btext[off..off + ls.content_len];
                        off += ls.total_len;
                        if parse_table_delim(line).is_some() {
                            continue;
                        }
                        for cell in split_table_row(line) {
                            let c = cell.trim();
                            if !c.is_empty() {
                                if !table_text.is_empty() {
                                    table_text.push(' ');
                                }
                                table_text.push_str(c);
                            }
                        }
                    }
                    extract_link_anchors(btext, &mut link_anchors);
                } else {
                    extract_link_anchors(btext, &mut link_anchors);
                    extract_inline_hash_tags(btext, &mut tags_field, &mut seen_tags);
                    plain_buf.clear();
                    extract_plain_text(scratch, btext, None, None, plain_buf);
                    let pt = plain_buf.trim();
                    if !pt.is_empty() {
                        if !prose.is_empty() {
                            prose.push(' ');
                        }
                        prose.push_str(pt);
                    }
                }
            }
        }

        let fields: [String; BM25F_FIELD_COUNT] = [
            String::from(doc_title),
            tags_field,
            clean_heading.clone(),
            breadcrumb.clone(),
            String::from(fm_meta_str),
            code_ids,
            table_text,
            link_anchors,
            prose,
        ];

        out.push(MarkdownSectionChunk {
            slug: String::from(slug),
            level,
            chunk_index: u32::try_from(ci).unwrap_or(u32::MAX),
            chunk_count,
            chunk_byte_start: chunk_bstart,
            chunk_byte_end: chunk_bend,
            chunk_line_start: chunk_lstart,
            chunk_line_end: chunk_lend,
            section_byte_start: sec_start as u64,
            section_byte_end: body_end as u64,
            section_line_start: sec_line_start,
            section_line_end: sec_line_end,
            fields,
            content,
        });
    }
}

fn extract_link_anchors(text: &str, out: &mut String) {
    let bytes = text.as_bytes();
    let mut i = 0usize;
    let mut no_more_wiki = false;
    let mut no_more_rparen = false;
    while let Some(rel_lb) = memchr::memchr(b'[', &bytes[i..]) {
        let pos = i + rel_lb;
        // Wikilinks [[target|alias]] or [[target]]
        if !no_more_wiki && bytes.get(pos + 1) == Some(&b'[') {
            if let Some(rel) = text[pos + 2..].find("]]") {
                let inner = &text[pos + 2..pos + 2 + rel];
                let push_parts = |s: &str, dst: &mut String| {
                    for seg in s.split(['/', '-', '_', '#']) {
                        let st = seg.trim();
                        if !st.is_empty() {
                            if !dst.is_empty() {
                                dst.push(' ');
                            }
                            dst.push_str(st);
                        }
                    }
                };
                if let Some((tgt, alias)) = inner.split_once('|') {
                    push_parts(tgt, out);
                    push_parts(alias, out);
                } else {
                    push_parts(inner, out);
                }
                i = pos + 2 + rel + 2;
                continue;
            }
            no_more_wiki = true;
        }
        if no_more_rparen {
            if no_more_wiki {
                break;
            }
            i = pos + 1;
            continue;
        }
        // Markdown links [text](url) and images ![alt](url)
        let Some(rel_rb) = memchr::memchr(b']', &bytes[pos + 1..]) else {
            break;
        };
        let r = pos + 1 + rel_rb;
        if bytes.get(r + 1) == Some(&b'(') {
            let Some(rel_rp) = memchr::memchr(b')', &bytes[r + 2..]) else {
                no_more_rparen = true;
                i = r + 2;
                continue;
            };
            let label = text[pos + 1..r].trim();
            if !label.is_empty() {
                if !out.is_empty() {
                    out.push(' ');
                }
                out.push_str(label);
            }
            i = r + 2 + rel_rp + 1;
        } else {
            i = r + 1;
        }
    }
}

fn extract_inline_hash_tags(
    text: &str,
    tags_field: &mut String,
    seen_tags: &mut Option<BTreeSet<String>>,
) {
    if tags_field.len() >= MAX_FM_FIELD_BYTES {
        return;
    }
    let bytes = text.as_bytes();
    let mut i = 0usize;
    while let Some(rel) = memchr::memchr(b'#', &bytes[i..]) {
        let pos = i + rel;
        if (pos == 0 || bytes[pos - 1].is_ascii_whitespace())
            && bytes.get(pos + 1).is_some_and(|b| b.is_ascii_alphabetic())
        {
            let start = pos + 1;
            let mut end = start;
            while end < bytes.len()
                && (bytes[end].is_ascii_alphanumeric() || matches!(bytes[end], b'/' | b'-' | b'_'))
            {
                end += 1;
            }
            let seen = seen_tags
                .get_or_insert_with(|| tags_field.split_whitespace().map(String::from).collect());
            let raw = &text[start..end];
            let mut capped = false;
            push_expanded_tag(tags_field, seen, &mut capped, raw);
            if capped || tags_field.len() >= MAX_FM_FIELD_BYTES {
                break;
            }
            i = end;
            continue;
        }
        i = pos + 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inline_hash_tag_seen_long_tag_near_cap_does_not_drop_short_new_tag() {
        let long_tag = "a".repeat(20);
        let filler_len = MAX_FM_FIELD_BYTES - 10 - long_tag.len() - 1;
        let mut tags_field = alloc::format!("{long_tag} {}", "b".repeat(filler_len));
        assert!(tags_field.len() < MAX_FM_FIELD_BYTES);
        assert!(tags_field.len() + 1 + long_tag.len() > MAX_FM_FIELD_BYTES);
        assert!(tags_field.len() + 1 + 2 <= MAX_FM_FIELD_BYTES);

        let mut seen_tags = None;
        let body = alloc::format!("#{long_tag} #ok");
        extract_inline_hash_tags(&body, &mut tags_field, &mut seen_tags);
        assert!(tags_field.ends_with(" ok"), "tags_field={tags_field:?}");
    }
}
