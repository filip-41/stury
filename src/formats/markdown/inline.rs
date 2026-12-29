//! Shared CommonMark / GFM inline utility helpers (`#![forbid(unsafe_code)]`, `no_std + alloc`).
//!
//! All inline parsing runs through the zero-AST [`super::inline_fast::InlineScratch`] engine;
//! this module retains only the stateless label, escape, destination/title, and Type 7 HTML tag
//! utilities shared across `block.rs`, `inline_fast.rs`, and `parser.rs`.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::string::String;

use crate::kern::markdown as kern_md;
use crate::model::html_entities::{DecodedRef, decode_char_ref};

/// Last-occurrence index of maximal backtick runs by run length (`1`-based start offset, `0` =
/// absent), guaranteeing O(1) rejection of unmatched backtick spans (`O(N)` total per paragraph
/// or line).
pub(super) struct BacktickLastPos {
    small: [usize; 64],
    large: BTreeMap<usize, usize>,
}

impl BacktickLastPos {
    /// Builds a fresh last-occurrence index over `bytes[start..]` (recording absolute offsets in
    /// `bytes`).
    pub(super) fn build_from(bytes: &[u8], start: usize) -> Self {
        let mut out = Self {
            small: [0; 64],
            large: BTreeMap::new(),
        };
        out.rebuild_from(bytes, start);
        out
    }

    /// Builds a fresh last-occurrence index over all of `bytes`.
    #[inline]
    pub(super) fn build(bytes: &[u8]) -> Self {
        Self::build_from(bytes, 0)
    }

    /// Refills this index in place from `bytes[start..]` (reusing existing capacity).
    pub(super) fn rebuild_from(&mut self, bytes: &[u8], start: usize) {
        self.small = [0; 64];
        if !self.large.is_empty() {
            self.large.clear();
        }
        let mut i = start;
        while let Some(rel) = kern_md::memchr_byte(b'`', &bytes[i..]) {
            let p = i + rel;
            let run = kern_md::count_byte_run(&bytes[p..], b'`');
            let encoded = p + 1;
            if run < self.small.len() {
                self.small[run] = encoded;
            } else {
                self.large.insert(run, encoded);
            }
            i = p + run;
        }
    }

    /// Returns `true` if a maximal backtick run of exact length `run` starts at or after `after`.
    #[inline]
    pub(super) fn has_closing(&self, after: usize, run: usize) -> bool {
        let last_pos = if run < self.small.len() {
            self.small[run]
        } else {
            self.large.get(&run).copied().unwrap_or(0)
        };
        last_pos > after
    }
}

/// Case-folded link reference definition table (`normalized_label -> (href, title)`).
pub(super) type RefLinkMap = BTreeMap<String, (String, Option<String>)>;

/// Normalized GFM footnote definition label set (`normalized_label`).
pub(super) type FootnoteDefSet = BTreeSet<String>;

/// Normalizes a CommonMark link reference or footnote label: trim CommonMark ASCII whitespace,
/// collapse whitespace runs to `' '`, and lowercase Unicode.
pub(super) fn normalize_ref_label(label: &str) -> String {
    const CM_WS: [char; 6] = [' ', '\t', '\n', '\r', '\x0B', '\x0C'];
    let mut out = String::with_capacity(label.len());
    let mut in_ws = false;
    for ch in label.trim_matches(CM_WS).chars() {
        if matches!(ch, ' ' | '\t' | '\n' | '\r' | '\x0B' | '\x0C') {
            if !in_ws {
                out.push(' ');
                in_ws = true;
            }
        } else {
            in_ws = false;
            match ch {
                // CommonMark 0.31.2 section 4.7 Unicode case-fold: sharp s (U+00DF / U+1E9E) -> "ss".
                '\u{00DF}' | '\u{1E9E}' => out.push_str("ss"),
                _ => {
                    for lc in ch.to_lowercase() {
                        out.push(lc);
                    }
                }
            }
        }
    }
    out
}

/// Replaces any U+0000 NUL byte with U+FFFD per CommonMark §2.3 (zero allocation when absent).
#[inline]
pub(super) fn sanitize_nul_cow<'a>(s: Cow<'a, str>) -> Cow<'a, str> {
    if memchr::memchr(0, s.as_bytes()).is_none() {
        return s;
    }
    Cow::Owned(s.replace('\0', "\u{FFFD}"))
}

/// Returns `true` when `line` (trimmed of leading/trailing horizontal ws) is a single complete
/// CommonMark §4.6 Type 7 open or close HTML tag (excluding `<pre>`, `<script>`, `<style>`,
/// `<textarea>`).
pub(super) fn is_html_block_type7_line(line: &str) -> bool {
    let trimmed = line.trim_matches([' ', '\t']);
    if !trimmed.starts_with('<') || !trimmed.ends_with('>') || trimmed.len() < 3 {
        return false;
    }
    let second = trimmed.as_bytes()[1];
    if !(second.is_ascii_alphabetic() || second == b'/') {
        return false;
    }
    // Exclude Type 1 open tags (`<pre>`, `<script>`, `<style>`, `<textarea>`, including
    // self-closing forms like `<pre/>` or `<script/>`).
    if second != b'/' {
        let bytes = trimmed.as_bytes();
        let mut end = 1usize;
        while end < bytes.len() && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'-') {
            end += 1;
        }
        let tag = &bytes[1..end];
        if tag.eq_ignore_ascii_case(b"pre")
            || tag.eq_ignore_ascii_case(b"script")
            || tag.eq_ignore_ascii_case(b"style")
            || tag.eq_ignore_ascii_case(b"textarea")
        {
            return false;
        }
    }
    super::inline_fast::is_complete_raw_html_tag(trimmed)
}

/// Decodes a CommonMark 0.31.2 §2.5 entity or numeric character reference starting at
/// `bytes[0] == b'&'`. Enforces the mandatory trailing `;` and CommonMark numeric digit limits
/// (`1..=7` ASCII decimal digits for `&#...;`, `1..=6` ASCII hex digits for `&#x...;` / `&#X...;`).
pub(super) fn decode_md_char_ref(bytes: &[u8]) -> Option<DecodedRef> {
    debug_assert_eq!(bytes.first(), Some(&b'&'));
    let rest = bytes.get(1..)?;
    let &first = rest.first()?;
    if first == b'#' {
        let hex = rest.get(1).is_some_and(|&b| b == b'x' || b == b'X');
        let digit_start = 1 + usize::from(hex);
        let max_digits = if hex { 6 } else { 7 };
        let mut i = digit_start;
        let mut code: u32 = 0;
        while let Some(&b) = rest.get(i) {
            let d = match b {
                b'0'..=b'9' => (b - b'0') as u32,
                b'a'..=b'f' if hex => (b - b'a' + 10) as u32,
                b'A'..=b'F' if hex => (b - b'A' + 10) as u32,
                _ => break,
            };
            if i - digit_start >= max_digits {
                return None;
            }
            code = code * (if hex { 16 } else { 10 }) + d;
            i += 1;
        }
        if i == digit_start || rest.get(i) != Some(&b';') {
            return None;
        }
        let ch = if code == 0 {
            '\u{FFFD}'
        } else {
            char::from_u32(code).unwrap_or('\u{FFFD}')
        };
        let mut buf = [0u8; 8];
        let len = ch.encode_utf8(&mut buf).len();
        return Some(DecodedRef {
            buf,
            len,
            consumed: 1 + i + 1,
        });
    }
    if !first.is_ascii_alphabetic() {
        return None;
    }
    let end_lim = bytes.len().min(34);
    let slice = &bytes[..end_lim];
    memchr::memchr(b';', slice)?;
    let dec = decode_char_ref(slice, false);
    if dec.len > 0 && dec.consumed > 0 && slice[dec.consumed - 1] == b';' {
        Some(dec)
    } else {
        None
    }
}

/// Unescapes CommonMark ASCII-punctuation backslash escapes and §2.5 character references.
pub(super) fn unescape_inline_cow<'a>(s: &'a str) -> Cow<'a, str> {
    if memchr::memchr2(b'\\', b'&', s.as_bytes()).is_none() {
        return Cow::Borrowed(s);
    }
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 1 < bytes.len() && bytes[i + 1].is_ascii_punctuation() {
            out.push(bytes[i + 1] as char);
            i += 2;
        } else if bytes[i] == b'&' {
            if let Some(dec) = decode_md_char_ref(&bytes[i..])
                && let Ok(rep) = core::str::from_utf8(&dec.buf[..dec.len])
            {
                out.push_str(rep);
                i += dec.consumed;
                continue;
            }
            out.push('&');
            i += 1;
        } else {
            let ch = s[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    Cow::Owned(out)
}

/// Parses a link destination + optional title inside `(...)` or after `[ref]:`.
/// Supports `"..."`, `'...'`, and `(...)` titles per CommonMark §6.3, and rejects multi-quote
/// tails like `"t1" "t2"`.
pub(super) fn split_dest_and_title<'a>(
    inner: &'a str,
) -> Option<(Cow<'a, str>, Option<Cow<'a, str>>)> {
    let trimmed = inner.trim_matches([' ', '\t', '\n']);
    if trimmed.is_empty() {
        return None;
    }
    let (dest_raw, rest) = if let Some(after_lt) = trimmed.strip_prefix('<') {
        let bytes = after_lt.as_bytes();
        let mut p = 0usize;
        let mut close = None;
        while p < bytes.len() {
            if bytes[p] == b'\\' && p + 1 < bytes.len() && bytes[p + 1].is_ascii_punctuation() {
                p += 2;
                continue;
            }
            if bytes[p] == b'>' {
                close = Some(p);
                break;
            }
            if bytes[p] == b'\n' || bytes[p] == b'<' {
                return None;
            }
            p += 1;
        }
        let close = close?;
        let tail = &after_lt[close + 1..];
        if !tail.is_empty() && !tail.starts_with([' ', '\t', '\n']) {
            return None;
        }
        (&after_lt[..close], tail.trim_matches([' ', '\t', '\n']))
    } else {
        let end = trimmed.find([' ', '\t', '\n']).unwrap_or(trimmed.len());
        let dest = &trimmed[..end];
        // CommonMark §6.3: unbracketed destinations forbid ASCII control characters and require
        // balanced unescaped parentheses (bounded depth <= 32).
        let bytes = dest.as_bytes();
        let mut p = 0usize;
        let mut parens = 0usize;
        while p < bytes.len() {
            let b = bytes[p];
            if b <= 0x1F || b == 0x7F {
                return None;
            }
            if b == b'\\' && p + 1 < bytes.len() && bytes[p + 1].is_ascii_punctuation() {
                p += 2;
                continue;
            }
            if b == b'(' {
                if parens >= 32 {
                    return None;
                }
                parens += 1;
            } else if b == b')' {
                if parens == 0 {
                    return None;
                }
                parens -= 1;
            }
            p += 1;
        }
        if parens != 0 {
            return None;
        }
        (dest, trimmed[end..].trim_matches([' ', '\t', '\n']))
    };
    let title = if rest.is_empty() {
        None
    } else {
        let t = parse_standalone_title(rest)?;
        Some(t)
    };
    Some((unescape_inline_cow(dest_raw), title))
}

/// Parses a standalone CommonMark link title (`"..."`, `'...'`, or `(...)`) with no trailing junk.
pub(super) fn parse_standalone_title<'a>(raw: &'a str) -> Option<Cow<'a, str>> {
    let rest = raw.trim_matches([' ', '\t', '\n']);
    let rb = rest.as_bytes();
    if rb.len() < 2 {
        return None;
    }
    let (open, close) = match rb[0] {
        b'"' => (b'"', b'"'),
        b'\'' => (b'\'', b'\''),
        b'(' => (b'(', b')'),
        _ => return None,
    };
    let mut p = 1usize;
    let mut closed_at = None;
    while p < rb.len() {
        if rb[p] == b'\\' && p + 1 < rb.len() && rb[p + 1].is_ascii_punctuation() {
            p += 2;
            continue;
        }
        if open == b'(' && rb[p] == b'(' {
            return None;
        }
        if rb[p] == close {
            closed_at = Some(p);
            break;
        }
        p += 1;
    }
    let end_q = closed_at?;
    if end_q + 1 != rb.len() {
        return None;
    }
    Some(unescape_inline_cow(&rest[1..end_q]))
}
