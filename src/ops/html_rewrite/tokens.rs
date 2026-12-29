//! Streaming HTML5 token boundary scanners and start-tag attribute parser
//! (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::collections::BTreeSet;
use alloc::string::String;
use alloc::vec::Vec;

use crate::formats::html::tokenizer::{is_html_ws, is_tag_delimiter};
use crate::model::html_entities::decode_attr_entities;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum TagScanState {
    TagName,
    BeforeName,
    Name,
    AfterName,
    BeforeVal,
    UnquotedVal,
    QuotedVal(u8),
}

/// Zero-allocation attribute slice descriptor referencing either the input tag buffer `raw` or the
/// rewriter's reusable decode buffer `dec`.
#[derive(Debug, Clone, Copy)]
pub(super) struct AttrSpan {
    pub(super) name_lo: usize,
    pub(super) name_len: usize,
    pub(super) name_in_dec: bool,
    pub(super) val_lo: usize,
    pub(super) val_len: usize,
    pub(super) val_in_dec: bool,
    pub(super) has_upper_name: bool,
}

impl AttrSpan {
    #[inline(always)]
    pub(super) fn name_bytes<'a>(&self, raw: &'a [u8], dec: &'a [u8]) -> &'a [u8] {
        let src = if self.name_in_dec { dec } else { raw };
        &src[self.name_lo..self.name_lo + self.name_len]
    }

    #[inline(always)]
    pub(super) fn val_bytes<'a>(&self, raw: &'a [u8], dec: &'a [u8]) -> &'a [u8] {
        let src = if self.val_in_dec { dec } else { raw };
        &src[self.val_lo..self.val_lo + self.val_len]
    }
}

pub(super) fn scan_gt_inc(buf: &[u8], off: &mut usize, is_eof: bool) -> Option<usize> {
    if *off >= buf.len() {
        *off = buf.len();
        return is_eof.then_some(buf.len());
    }
    if let Some(rel) = memchr::memchr(b'>', &buf[*off..]) {
        *off += rel + 1;
        return Some(*off);
    }
    *off = buf.len();
    is_eof.then_some(buf.len())
}

pub(super) fn scan_delim_inc(
    buf: &[u8],
    off: &mut usize,
    needle: u8,
    d1: &[u8],
    d2: Option<&[u8]>,
    is_eof: bool,
) -> Option<usize> {
    if *off >= buf.len() {
        *off = buf.len();
        return is_eof.then_some(buf.len());
    }
    let max_len = d2.map_or(d1.len(), |b| d1.len().max(b.len()));
    let mut cur = *off;
    while let Some(rel) = memchr::memchr(needle, &buf[cur..]) {
        cur += rel;
        for d in core::iter::once(d1).chain(d2) {
            if buf[cur..].starts_with(d) {
                *off = cur + d.len();
                return Some(*off);
            }
        }
        if cur + max_len > buf.len() && !is_eof {
            *off = cur;
            return None;
        }
        cur += 1;
    }
    *off = buf.len();
    is_eof.then_some(buf.len())
}

/// Incrementally advances a start or end tag scan across chunk boundaries using the WHATWG
/// §13.2.5.32–39 attribute state machine so quotes inside attribute names or unquoted values stay
/// literal and previously scanned bytes are never re-examined.
pub(super) fn step_tag_scan(buf: &[u8], i: &mut usize, st: &mut TagScanState) -> Option<usize> {
    use TagScanState::*;
    let len = buf.len();
    while *i < len {
        match *st {
            TagName => {
                while *i < len && !is_tag_delimiter(buf[*i]) {
                    *i += 1;
                }
                if *i < len {
                    *st = BeforeName;
                }
            }
            QuotedVal(q) => {
                let start = *i;
                let probe_end = len.min(start + 24);
                let mut j = start;
                while j < probe_end && buf[j] != q {
                    j += 1;
                }
                if j < probe_end {
                    *i = j + 1;
                    *st = BeforeName;
                } else if j == len {
                    *i = len;
                    return None;
                } else if let Some(rel) = memchr::memchr(q, &buf[j..]) {
                    *i = j + rel + 1;
                    *st = BeforeName;
                } else {
                    *i = len;
                    return None;
                }
            }
            BeforeName => {
                while *i < len {
                    let b = buf[*i];
                    if b == b'>' {
                        *i += 1;
                        return Some(*i);
                    }
                    *i += 1;
                    if !is_html_ws(b) && b != b'/' {
                        *st = Name;
                        break;
                    }
                }
            }
            Name => {
                while *i < len {
                    match buf[*i] {
                        b'>' => {
                            *i += 1;
                            return Some(*i);
                        }
                        b'=' => {
                            *st = BeforeVal;
                            *i += 1;
                            break;
                        }
                        b'/' => {
                            *st = BeforeName;
                            *i += 1;
                            break;
                        }
                        c if is_html_ws(c) => {
                            *st = AfterName;
                            *i += 1;
                            break;
                        }
                        _ => *i += 1,
                    }
                }
            }
            AfterName => {
                let b = buf[*i];
                if b == b'>' {
                    *i += 1;
                    return Some(*i);
                }
                *st = match b {
                    b'=' => BeforeVal,
                    b'/' => BeforeName,
                    c if is_html_ws(c) => AfterName,
                    _ => Name,
                };
                *i += 1;
            }
            BeforeVal => {
                let b = buf[*i];
                if b == b'>' {
                    *i += 1;
                    return Some(*i);
                }
                if !is_html_ws(b) {
                    *st = if matches!(b, b'"' | b'\'') {
                        QuotedVal(b)
                    } else {
                        UnquotedVal
                    };
                }
                *i += 1;
            }
            UnquotedVal => {
                while *i < len {
                    let b = buf[*i];
                    if b == b'>' {
                        *i += 1;
                        return Some(*i);
                    }
                    *i += 1;
                    if is_html_ws(b) {
                        *st = BeforeName;
                        break;
                    }
                }
            }
        }
    }
    None
}

#[inline(always)]
fn skip_ws(raw: &[u8], i: &mut usize, end: usize) {
    while *i < end && is_html_ws(raw[*i]) {
        *i += 1;
    }
}

#[inline(always)]
fn parse_tag_name_slice(raw: &[u8], mut i: usize, trim_ws: bool) -> (&[u8], usize, bool) {
    let end = raw.len() - usize::from(raw.ends_with(b">"));
    if trim_ws {
        skip_ws(raw, &mut i, end);
    }
    let start = i;
    let mut has_upper = false;
    while i < end {
        let b = raw[i];
        if is_html_ws(b) || b == b'/' {
            break;
        }
        has_upper |= b.is_ascii_uppercase();
        i += 1;
    }
    (&raw[start..i], i, has_upper)
}

#[inline(always)]
pub(super) fn parse_raw_start_tag_name(raw: &[u8]) -> (&[u8], usize, bool) {
    parse_tag_name_slice(raw, 1, false)
}

#[inline(always)]
pub(super) fn parse_raw_end_tag_name(raw: &[u8]) -> (&[u8], bool) {
    let (name, _, has_upper) = parse_tag_name_slice(raw, 2, true);
    (name, has_upper)
}

#[inline]
fn finish_attr_val(
    slice: &[u8],
    vstart: usize,
    dec: &mut Vec<u8>,
    tmp_dec: &mut Vec<u8>,
    can_append_raw: &mut bool,
) -> (usize, usize, bool) {
    if is_clean_attr_val(slice) {
        (vstart, slice.len(), false)
    } else {
        *can_append_raw = false;
        let decoded = decode_attr_entities(slice, true, tmp_dec);
        let lo = dec.len();
        dec.extend_from_slice(decoded.as_bytes());
        (lo, decoded.len(), true)
    }
}

fn parse_noncanonical_attr_val(
    raw: &[u8],
    i: &mut usize,
    end: usize,
    dec: &mut Vec<u8>,
    tmp_dec: &mut Vec<u8>,
) -> (usize, usize, bool) {
    skip_ws(raw, i, end);
    let vstart = if *i < end && matches!(raw[*i], b'"' | b'\'') {
        let q = raw[*i];
        *i += 1;
        let s = *i;
        while *i < end && raw[*i] != q {
            *i += 1;
        }
        let slice = &raw[s..*i];
        *i += usize::from(*i < end && raw[*i] == q);
        let mut ignored = false;
        return finish_attr_val(slice, s, dec, tmp_dec, &mut ignored);
    } else {
        *i
    };
    while *i < end && !is_html_ws(raw[*i]) {
        *i += 1;
    }
    let mut ignored = false;
    finish_attr_val(&raw[vstart..*i], vstart, dec, tmp_dec, &mut ignored)
}

#[inline]
fn is_clean_attr_val(slice: &[u8]) -> bool {
    if slice.len() <= 32 {
        let mut bad = false;
        for &b in slice {
            bad |= matches!(b, b'&' | b'\r' | 0) || b >= 0x80;
        }
        if !bad {
            return true;
        }
    }
    memchr::memchr3(b'&', b'\r', 0, slice).is_none()
        && (slice.is_ascii() || core::str::from_utf8(slice).is_ok())
}

/// Parses start-tag attributes into reusable zero-allocation [`AttrSpan`] descriptors with
/// WHATWG first-attribute-wins deduplication. Uses linear scan for `<= 16` attributes (zero extra
/// allocation) and promotes to a deterministic `BTreeSet` above 16 attributes for O(N log N)
/// scaling. Returns `(self_closing, can_append_raw)`.
pub(super) fn parse_raw_start_attrs(
    raw: &[u8],
    mut i: usize,
    preserve_case: bool,
    attrs: &mut Vec<AttrSpan>,
    dec: &mut Vec<u8>,
    tmp_dec: &mut Vec<u8>,
) -> (bool, bool) {
    attrs.clear();
    dec.clear();
    let end = raw.len() - usize::from(raw.ends_with(b">"));
    let mut seen: Option<BTreeSet<Vec<u8>>> = None;
    let mut self_closing = false;
    let mut can_append_raw = raw.ends_with(b">");

    while i < end {
        if raw[i] != b' ' || (i + 1 < end && is_html_ws(raw[i + 1])) {
            can_append_raw = false;
        }
        skip_ws(raw, &mut i, end);
        if i >= end {
            can_append_raw = false;
            break;
        }
        if raw[i] == b'/' {
            self_closing |= i + 1 == end;
            can_append_raw = false;
            i += 1;
            continue;
        }
        // WHATWG §13.2.5.32: a leading `=` in Before attribute name starts the attribute name.
        let nstart = i;
        if raw[i] == b'=' {
            can_append_raw = false;
            i += 1;
        }
        let mut has_upper_name = false;
        let mut has_non_ascii_name = false;
        while i < end {
            let b = raw[i];
            if is_html_ws(b) || matches!(b, b'=' | b'/') {
                break;
            }
            has_upper_name |= b.is_ascii_uppercase();
            has_non_ascii_name |= b >= 0x80;
            i += 1;
        }
        let name_slice = &raw[nstart..i];
        let (name_lo, name_len, name_in_dec) =
            if !has_non_ascii_name || core::str::from_utf8(name_slice).is_ok() {
                (nstart, name_slice.len(), false)
            } else {
                can_append_raw = false;
                let lossy = String::from_utf8_lossy(name_slice);
                let lo = dec.len();
                dec.extend_from_slice(lossy.as_bytes());
                (lo, lossy.len(), true)
            };
        if !preserve_case && has_upper_name {
            can_append_raw = false;
        }

        let val_span = if i < end && raw[i] == b'=' {
            i += 1;
            if i < end && raw[i] == b'"' {
                i += 1;
                let vstart = i;
                while i < end && raw[i] != b'"' {
                    i += 1;
                }
                let slice = &raw[vstart..i];
                if i < end {
                    i += 1;
                } else {
                    can_append_raw = false;
                }
                finish_attr_val(slice, vstart, dec, tmp_dec, &mut can_append_raw)
            } else {
                can_append_raw = false;
                parse_noncanonical_attr_val(raw, &mut i, end, dec, tmp_dec)
            }
        } else {
            can_append_raw = false;
            skip_ws(raw, &mut i, end);
            if i < end && raw[i] == b'=' {
                i += 1;
                parse_noncanonical_attr_val(raw, &mut i, end, dec, tmp_dec)
            } else {
                (0, 0, false)
            }
        };

        let name_bytes = if name_in_dec {
            &dec[name_lo..name_lo + name_len]
        } else {
            &raw[name_lo..name_lo + name_len]
        };
        let is_new = if let Some(ref mut set) = seen {
            set.insert(name_bytes.to_ascii_lowercase())
        } else if attrs
            .iter()
            .any(|a| a.name_bytes(raw, dec).eq_ignore_ascii_case(name_bytes))
        {
            false
        } else {
            if attrs.len() == 16 {
                let mut set: BTreeSet<Vec<u8>> = attrs
                    .iter()
                    .map(|a| a.name_bytes(raw, dec).to_ascii_lowercase())
                    .collect();
                set.insert(name_bytes.to_ascii_lowercase());
                seen = Some(set);
            }
            true
        };
        if is_new {
            attrs.push(AttrSpan {
                name_lo,
                name_len,
                name_in_dec,
                val_lo: val_span.0,
                val_len: val_span.1,
                val_in_dec: val_span.2,
                has_upper_name,
            });
        } else {
            can_append_raw = false;
        }
    }
    (self_closing, can_append_raw)
}
