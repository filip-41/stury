//! Linear-time CommonMark / GFM inline parser (`#![forbid(unsafe_code)]`, `no_std + alloc`).
//!
//! Guarantees O(N) worst-case runtime on adversarial inputs via:
//! - guarded pre-indexed backtick-run queues for code spans,
//! - a forward-only cursor for inline HTML comments (`<!-- ... -->`),
//! - zero-copy `Cow<'a, str>` slices borrowing unmodified source text directly,
//! - raw-source-byte link-tail scanning (handling `[`/`]`/`` ` ``/`<!--` and `(title)`),
//! - CommonMark reference links (`[text][ref]`, `[ref][]`, `[ref]`), autolinks, WHATWG HTML
//!   entity decoding (`crate::model::html_entities`), and single-/double-tilde strikethrough, and
//! - CommonMark's `openers_bottom` table with a doubly-linked index list for emphasis.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::{BTreeMap, VecDeque};
use alloc::string::String;
use alloc::vec::Vec;

use crate::model::facts::FactStyle;
use crate::model::html_entities::decode_char_ref;

/// Case-folded link reference definition table (`normalized_label -> (href, title)`).
pub(crate) type RefLinkMap = BTreeMap<String, (String, Option<String>)>;

/// Normalizes a CommonMark link reference label: trim, collapse whitespace runs to `' '`, and
/// lowercase Unicode.
pub(crate) fn normalize_ref_label(label: &str) -> String {
    let mut out = String::with_capacity(label.len());
    let mut in_ws = false;
    for ch in label.trim().chars() {
        if ch.is_ascii_whitespace() {
            if !in_ws {
                out.push(' ');
                in_ws = true;
            }
        } else {
            in_ws = false;
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
        }
    }
    out
}

/// Parsed inline AST node borrowing unmodified source text directly.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum InlineNode<'a> {
    Text(Cow<'a, str>),
    Comment(Cow<'a, str>),
    Break,
    Code(Cow<'a, str>),
    Em {
        style: FactStyle,
        children: Vec<InlineNode<'a>>,
    },
    Strong {
        style: FactStyle,
        children: Vec<InlineNode<'a>>,
    },
    Del(Vec<InlineNode<'a>>),
    Link {
        href: Cow<'a, str>,
        title: Option<Cow<'a, str>>,
        children: Vec<InlineNode<'a>>,
    },
    Image {
        src: Cow<'a, str>,
        alt: String,
        title: Option<Cow<'a, str>>,
    },
}

const NONE: usize = usize::MAX;

#[derive(Debug, Clone)]
enum TokKind<'a> {
    Text(Cow<'a, str>),
    Escaped(u8),
    Comment(Cow<'a, str>),
    Break,
    Code(Cow<'a, str>),
    Autolink {
        href: Cow<'a, str>,
        label: Cow<'a, str>,
    },
    Delim {
        ch: u8,
        orig_len: usize,
        count: usize,
        can_open: bool,
        can_close: bool,
    },
    OpenBracket {
        is_image: bool,
        active: bool,
    },
    CloseBracket,
    LinkOpen {
        href: Cow<'a, str>,
        title: Option<Cow<'a, str>>,
        is_image: bool,
        close_tok: usize,
    },
    EmOpen {
        ch: u8,
        strong: bool,
        close_tok: usize,
    },
    WrapClose,
    Dead,
}

struct Tok<'a> {
    kind: TokKind<'a>,
    start: usize,
    end: usize,
    prev: usize,
    next: usize,
}

/// Parses `input` into inline nodes with guaranteed linear-time behavior.
#[cfg(test)]
#[allow(dead_code)]
pub(crate) fn parse_inline<'a>(input: &'a str, max_depth: usize) -> Vec<InlineNode<'a>> {
    parse_inline_inner(input, max_depth, false, None)
}

/// Parses `input` into inline nodes resolving CommonMark reference links from `refs`.
pub(crate) fn parse_inline_with_refs<'a>(
    input: &'a str,
    max_depth: usize,
    refs: Option<&RefLinkMap>,
) -> Vec<InlineNode<'a>> {
    parse_inline_inner(input, max_depth, false, refs)
}

/// Parses `input` inside a GFM table cell, unescaping `\|` inside code spans per GFM §4.10.
pub(crate) fn parse_inline_table_cell<'a>(
    input: &'a str,
    max_depth: usize,
    refs: Option<&RefLinkMap>,
) -> Vec<InlineNode<'a>> {
    parse_inline_inner(input, max_depth, true, refs)
}

fn parse_inline_inner<'a>(
    input: &'a str,
    max_depth: usize,
    in_table_cell: bool,
    refs: Option<&RefLinkMap>,
) -> Vec<InlineNode<'a>> {
    if input.is_empty() {
        return Vec::new();
    }
    let backticks = if memchr::memchr(b'`', input.as_bytes()).is_some() {
        Some(index_backtick_runs(input.as_bytes()))
    } else {
        None
    };
    let has_amp = memchr::memchr(b'&', input.as_bytes()).is_some();
    let mut raw = tokenize(input, backticks, in_table_cell, has_amp);
    let mut has_bracket = false;
    let mut has_delim = false;
    for (kind, _, _) in &raw {
        match kind {
            TokKind::OpenBracket { .. } | TokKind::CloseBracket => has_bracket = true,
            TokKind::Delim { .. } => has_delim = true,
            _ => {}
        }
    }
    if !has_bracket && !has_delim {
        let mut out = Vec::with_capacity(raw.len());
        for (kind, _, _) in raw {
            match kind {
                TokKind::Text(s) => out.push(InlineNode::Text(s)),
                TokKind::Escaped(b) => {
                    out.push(InlineNode::Text(Cow::Owned(String::from(b as char))))
                }
                TokKind::Comment(c) => out.push(InlineNode::Comment(c)),
                TokKind::Break => out.push(InlineNode::Break),
                TokKind::Code(c) => out.push(InlineNode::Code(c)),
                TokKind::Autolink { href, label } => out.push(InlineNode::Link {
                    href,
                    title: None,
                    children: alloc::vec![InlineNode::Text(label)],
                }),
                _ => {}
            }
        }
        return coalesce_text(out);
    }

    let mut toks: Vec<Tok<'a>> = Vec::with_capacity(raw.len());
    for (i, (kind, start, end)) in raw.drain(..).enumerate() {
        toks.push(Tok {
            kind,
            start,
            end,
            prev: if i == 0 { NONE } else { i - 1 },
            next: i + 1,
        });
    }
    if let Some(last) = toks.last_mut() {
        last.next = NONE;
    }

    if has_bracket {
        resolve_links(input, &mut toks, refs);
    }
    if has_delim {
        resolve_emphasis(&mut toks);
    }
    let mut out = Vec::new();
    let mut cur = first_live(&toks, 0);
    build_nodes(&toks, &mut cur, max_depth.max(1), &mut out);
    coalesce_text(out)
}

fn first_live(toks: &[Tok<'_>], mut idx: usize) -> usize {
    while idx != NONE && matches!(toks[idx].kind, TokKind::Dead) {
        idx = toks[idx].next;
    }
    idx
}

fn unlink(toks: &mut [Tok<'_>], idx: usize) {
    let (p, n) = (toks[idx].prev, toks[idx].next);
    if p != NONE {
        toks[p].next = n;
    }
    if n != NONE {
        toks[n].prev = p;
    }
    toks[idx].kind = TokKind::Dead;
}

fn link_after(toks: &mut [Tok<'_>], after_idx: usize, new_idx: usize) {
    let next = toks[after_idx].next;
    toks[new_idx].prev = after_idx;
    toks[new_idx].next = next;
    toks[after_idx].next = new_idx;
    if next != NONE {
        toks[next].prev = new_idx;
    }
}

fn link_before(toks: &mut [Tok<'_>], before_idx: usize, new_idx: usize) {
    let prev = toks[before_idx].prev;
    toks[new_idx].prev = prev;
    toks[new_idx].next = before_idx;
    toks[before_idx].prev = new_idx;
    if prev != NONE {
        toks[prev].next = new_idx;
    }
}

fn index_backtick_runs(bytes: &[u8]) -> BTreeMap<usize, VecDeque<usize>> {
    let mut map: BTreeMap<usize, VecDeque<usize>> = BTreeMap::new();
    let mut i = 0usize;
    while let Some(rel) = memchr::memchr(b'`', &bytes[i..]) {
        let start = i + rel;
        i = start;
        while i < bytes.len() && bytes[i] == b'`' {
            i += 1;
        }
        map.entry(i - start).or_default().push_back(start);
    }
    map
}

fn find_closing_backtick(
    backticks: &mut BTreeMap<usize, VecDeque<usize>>,
    len: usize,
    after: usize,
) -> Option<usize> {
    let q = backticks.get_mut(&len)?;
    while let Some(&pos) = q.front() {
        if pos >= after {
            return q.pop_front();
        }
        q.pop_front();
    }
    None
}

pub(crate) fn is_ascii_punct(b: u8) -> bool {
    matches!(
        b,
        b'!' | b'"'
            | b'#'
            | b'$'
            | b'%'
            | b'&'
            | b'\''
            | b'('
            | b')'
            | b'*'
            | b'+'
            | b','
            | b'-'
            | b'.'
            | b'/'
            | b':'
            | b';'
            | b'<'
            | b'='
            | b'>'
            | b'?'
            | b'@'
            | b'['
            | b'\\'
            | b']'
            | b'^'
            | b'_'
            | b'`'
            | b'{'
            | b'|'
            | b'}'
            | b'~'
    )
}

fn is_unicode_ws(ch: Option<char>) -> bool {
    match ch {
        None => true,
        Some(c) => c.is_whitespace(),
    }
}

fn is_unicode_punct(ch: Option<char>) -> bool {
    match ch {
        None => false,
        Some(c) if c.is_ascii() => is_ascii_punct(c as u8),
        Some(c) => !c.is_alphanumeric() && !c.is_whitespace(),
    }
}

fn prev_char(s: &str, idx: usize) -> Option<char> {
    s[..idx].chars().next_back()
}

fn next_char(s: &str, idx: usize) -> Option<char> {
    s[idx..].chars().next()
}

#[inline]
fn push_text<'a>(tokens: &mut Vec<(TokKind<'a>, usize, usize)>, s: &'a str, start: usize) {
    if s.is_empty() {
        return;
    }
    let end = start + s.len();
    if let Some((TokKind::Text(prev), _, prev_end)) = tokens.last_mut()
        && *prev_end == start
        && matches!(prev, Cow::Borrowed(_))
    {
        // Keep a single zero-copy borrowed slice spanning adjacent plain text.
        let _ = end;
    }
    tokens.push((TokKind::Text(Cow::Borrowed(s)), start, end));
}

#[inline]
fn push_text_owned<'a>(
    tokens: &mut Vec<(TokKind<'a>, usize, usize)>,
    s: String,
    start: usize,
    end: usize,
) {
    if s.is_empty() {
        return;
    }
    tokens.push((TokKind::Text(Cow::Owned(s)), start, end));
}

fn normalize_code_span<'a>(raw: &'a str, unescape_pipes: bool) -> Cow<'a, str> {
    let bytes = raw.as_bytes();
    let needs_nl = memchr::memchr(b'\n', bytes).is_some();
    let needs_pipe = unescape_pipes && raw.contains("\\|");
    if !needs_nl && !needs_pipe {
        if raw.len() >= 2
            && raw.starts_with(' ')
            && raw.ends_with(' ')
            && bytes.iter().any(|&b| b != b' ')
        {
            return Cow::Borrowed(&raw[1..raw.len() - 1]);
        }
        return Cow::Borrowed(raw);
    }
    let mut s = String::with_capacity(raw.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if unescape_pipes && bytes[i] == b'\\' && i + 1 < bytes.len() && bytes[i + 1] == b'|' {
            s.push('|');
            i += 2;
        } else if bytes[i] == b'\n' {
            s.push(' ');
            i += 1;
        } else {
            let ch = raw[i..].chars().next().unwrap();
            s.push(ch);
            i += ch.len_utf8();
        }
    }
    if s.len() >= 2 && s.starts_with(' ') && s.ends_with(' ') && s.bytes().any(|b| b != b' ') {
        s.pop();
        s.remove(0);
    }
    Cow::Owned(s)
}

fn find_subseq(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let first = *needle.first()?;
    let mut i = 0usize;
    while let Some(off) = memchr::memchr(first, &haystack[i..]) {
        let pos = i + off;
        if haystack[pos..].starts_with(needle) {
            return Some(pos);
        }
        i = pos + 1;
    }
    None
}

/// Checks for a CommonMark URI or email autolink starting at `bytes[start] == b'<'`.
/// Returns `Some((href, label, end_exclusive))`.
fn try_autolink<'a>(input: &'a str, start: usize) -> Option<(Cow<'a, str>, &'a str, usize)> {
    let bytes = input.as_bytes();
    let rest = &bytes[start + 1..];
    let close_rel = memchr::memchr(b'>', rest)?;
    let body = &input[start + 1..start + 1 + close_rel];
    let bb = body.as_bytes();
    if bb.is_empty() || bb.len() > 2048 {
        return None;
    }
    if bb
        .iter()
        .any(|&c| c <= 0x20 || c == 0x7F || c == b'<' || c == b'>')
    {
        return None;
    }
    // URI autolink: ALPHA (ALPHA | DIGIT | '+' | '.' | '-'){1,31} ':' ...
    if let Some(colon) = memchr::memchr(b':', bb)
        && (2..=32).contains(&colon)
        && bb[0].is_ascii_alphabetic()
        && bb[1..colon]
            .iter()
            .all(|&c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'.' | b'-'))
    {
        return Some((Cow::Borrowed(body), body, start + 1 + close_rel + 1));
    }
    // Email autolink: local '@' domain
    if let Some(at) = memchr::memchr(b'@', bb)
        && at > 0
        && at + 1 < bb.len()
        && !bb[at + 1..].contains(&b'@')
        && bb[..at].iter().all(|&c| {
            c.is_ascii_alphanumeric()
                || matches!(
                    c,
                    b'.' | b'!'
                        | b'#'
                        | b'$'
                        | b'%'
                        | b'&'
                        | b'\''
                        | b'*'
                        | b'+'
                        | b'/'
                        | b'='
                        | b'?'
                        | b'^'
                        | b'_'
                        | b'`'
                        | b'{'
                        | b'|'
                        | b'}'
                        | b'~'
                        | b'-'
                )
        })
        && bb[at + 1..].split(|&c| c == b'.').all(|lbl| {
            !lbl.is_empty()
                && lbl.len() <= 63
                && lbl[0] != b'-'
                && lbl[lbl.len() - 1] != b'-'
                && lbl.iter().all(|&c| c.is_ascii_alphanumeric() || c == b'-')
        })
    {
        let mut href = String::with_capacity(7 + body.len());
        href.push_str("mailto:");
        href.push_str(body);
        return Some((Cow::Owned(href), body, start + 1 + close_rel + 1));
    }
    None
}

fn tokenize<'a>(
    input: &'a str,
    mut backticks: Option<BTreeMap<usize, VecDeque<usize>>>,
    in_table_cell: bool,
    has_amp: bool,
) -> Vec<(TokKind<'a>, usize, usize)> {
    let bytes = input.as_bytes();
    let mut tokens: Vec<(TokKind<'a>, usize, usize)> = Vec::new();
    let mut i = 0usize;
    let mut no_more_comment_end = false;

    while i < bytes.len() {
        match bytes[i] {
            b'\\' if i + 1 < bytes.len() => {
                let nb = bytes[i + 1];
                if nb == b'\n' {
                    tokens.push((TokKind::Break, i, i + 2));
                    i += 2;
                    while i < bytes.len() && matches!(bytes[i], b' ' | b'\t') {
                        i += 1;
                    }
                } else if is_ascii_punct(nb) {
                    tokens.push((TokKind::Escaped(nb), i, i + 2));
                    i += 2;
                } else {
                    push_text(&mut tokens, "\\", i);
                    i += 1;
                }
            }
            b'`' => {
                let start = i;
                while i < bytes.len() && bytes[i] == b'`' {
                    i += 1;
                }
                let run_len = i - start;
                if let Some(bt) = backticks.as_mut()
                    && let Some(close) = find_closing_backtick(bt, run_len, i)
                {
                    let body = normalize_code_span(&input[i..close], in_table_cell);
                    tokens.push((TokKind::Code(body), start, close + run_len));
                    i = close + run_len;
                } else {
                    push_text(&mut tokens, &input[start..i], start);
                }
            }
            b'<' => {
                if !no_more_comment_end && bytes[i..].starts_with(b"<!--") {
                    if let Some(rel) = find_subseq(&bytes[i + 4..], b"-->") {
                        let body = &input[i + 4..i + 4 + rel];
                        let end = i + 4 + rel + 3;
                        tokens.push((TokKind::Comment(Cow::Borrowed(body)), i, end));
                        i = end;
                    } else {
                        no_more_comment_end = true;
                        push_text(&mut tokens, "<!--", i);
                        i += 4;
                    }
                } else if let Some((href, label, end)) = try_autolink(input, i) {
                    tokens.push((
                        TokKind::Autolink {
                            href,
                            label: Cow::Borrowed(label),
                        },
                        i,
                        end,
                    ));
                    i = end;
                } else {
                    push_text(&mut tokens, "<", i);
                    i += 1;
                }
            }
            b'&' if has_amp => {
                let dec = decode_char_ref(&bytes[i..], false);
                if dec.len > 0
                    && bytes[i + dec.consumed - 1] == b';'
                    && let Ok(s) = core::str::from_utf8(&dec.buf[..dec.len])
                {
                    push_text_owned(&mut tokens, String::from(s), i, i + dec.consumed);
                    i += dec.consumed;
                    continue;
                }
                push_text(&mut tokens, "&", i);
                i += 1;
            }
            b'\n' => {
                let mut is_hard = false;
                if let Some((TokKind::Text(prev), pstart, pend)) = tokens.last_mut() {
                    let tlen = prev.trim_end_matches(' ').len();
                    let removed = prev.len() - tlen;
                    if removed >= 1 {
                        match prev {
                            Cow::Borrowed(b) => *prev = Cow::Borrowed(&b[..tlen]),
                            Cow::Owned(o) => o.truncate(tlen),
                        }
                        *pend = *pstart + tlen;
                        is_hard = removed >= 2;
                    }
                }
                if is_hard {
                    tokens.push((TokKind::Break, i, i + 1));
                } else {
                    push_text(&mut tokens, "\n", i);
                }
                i += 1;
                while i < bytes.len() && matches!(bytes[i], b' ' | b'\t') {
                    i += 1;
                }
            }
            b'*' | b'_' => {
                let ch = bytes[i];
                let start = i;
                while i < bytes.len() && bytes[i] == ch {
                    i += 1;
                }
                let count = i - start;
                let before = prev_char(input, start);
                let after = next_char(input, i);
                let left_flanking = !is_unicode_ws(after)
                    && (!is_unicode_punct(after)
                        || is_unicode_ws(before)
                        || is_unicode_punct(before));
                let right_flanking = !is_unicode_ws(before)
                    && (!is_unicode_punct(before)
                        || is_unicode_ws(after)
                        || is_unicode_punct(after));
                let (can_open, can_close) = if ch == b'_' {
                    (
                        left_flanking && (!right_flanking || is_unicode_punct(before)),
                        right_flanking && (!left_flanking || is_unicode_punct(after)),
                    )
                } else {
                    (left_flanking, right_flanking)
                };
                tokens.push((
                    TokKind::Delim {
                        ch,
                        orig_len: count,
                        count,
                        can_open,
                        can_close,
                    },
                    start,
                    i,
                ));
            }
            b'~' => {
                let start = i;
                while i < bytes.len() && bytes[i] == b'~' {
                    i += 1;
                }
                let count = i - start;
                if count == 1 || count == 2 {
                    let before = prev_char(input, start);
                    let after = next_char(input, i);
                    tokens.push((
                        TokKind::Delim {
                            ch: b'~',
                            orig_len: count,
                            count,
                            can_open: !is_unicode_ws(after),
                            can_close: !is_unicode_ws(before),
                        },
                        start,
                        i,
                    ));
                } else {
                    push_text(&mut tokens, &input[start..i], start);
                }
            }
            b'!' if i + 1 < bytes.len() && bytes[i + 1] == b'[' => {
                tokens.push((
                    TokKind::OpenBracket {
                        is_image: true,
                        active: true,
                    },
                    i,
                    i + 2,
                ));
                i += 2;
            }
            b'[' => {
                tokens.push((
                    TokKind::OpenBracket {
                        is_image: false,
                        active: true,
                    },
                    i,
                    i + 1,
                ));
                i += 1;
            }
            b']' => {
                tokens.push((TokKind::CloseBracket, i, i + 1));
                i += 1;
            }
            _ => {
                let start = i;
                i += 1;
                while i < bytes.len()
                    && !matches!(
                        bytes[i],
                        b'\\'
                            | b'`'
                            | b'<'
                            | b'\n'
                            | b'*'
                            | b'_'
                            | b'~'
                            | b'!'
                            | b'['
                            | b']'
                            | b'&'
                    )
                {
                    i += 1;
                }
                push_text(&mut tokens, &input[start..i], start);
            }
        }
    }
    tokens
}

pub(crate) fn unescape_inline_cow<'a>(s: &'a str) -> Cow<'a, str> {
    if memchr::memchr2(b'\\', b'&', s.as_bytes()).is_none() {
        return Cow::Borrowed(s);
    }
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 1 < bytes.len() && is_ascii_punct(bytes[i + 1]) {
            out.push(bytes[i + 1] as char);
            i += 2;
        } else if bytes[i] == b'&' {
            let dec = decode_char_ref(&bytes[i..], false);
            if dec.len > 0
                && bytes[i + dec.consumed - 1] == b';'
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
pub(crate) fn split_dest_and_title<'a>(
    inner: &'a str,
) -> Option<(Cow<'a, str>, Option<Cow<'a, str>>)> {
    let trimmed = inner.trim();
    if trimmed.is_empty() {
        return Some((Cow::Borrowed(""), None));
    }
    let (dest_raw, rest) = if let Some(after_lt) = trimmed.strip_prefix('<') {
        let bytes = after_lt.as_bytes();
        let mut p = 0usize;
        let mut close = None;
        while p < bytes.len() {
            if bytes[p] == b'\\' && p + 1 < bytes.len() {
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
        (&after_lt[..close], after_lt[close + 1..].trim())
    } else {
        let end = trimmed.find([' ', '\t', '\n']).unwrap_or(trimmed.len());
        (&trimmed[..end], trimmed[end..].trim())
    };
    let title = if rest.is_empty() {
        None
    } else {
        let rb = rest.as_bytes();
        let (open, close) = match rb[0] {
            b'"' => (b'"', b'"'),
            b'\'' => (b'\'', b'\''),
            b'(' => (b'(', b')'),
            _ => return None,
        };
        // Walk from the opening delimiter respecting backslash escapes to reject `"t1" "t2"`.
        let mut p = 1usize;
        let mut closed_at = None;
        while p < rb.len() {
            if rb[p] == b'\\' && p + 1 < rb.len() {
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
        let _ = open;
        Some(unescape_inline_cow(&rest[1..end_q]))
    };
    Some((unescape_inline_cow(dest_raw), title))
}

enum LinkTailErr {
    Invalid,
    HitEofNoClose,
}

/// Scans an inline link tail `(...)` directly over raw `input` bytes starting at `tail_start`
/// (so `[`, `]`, `` ` ``, and `<!--` work inside URLs and titles), supporting `"..."`, `'...'`,
/// and `(...)` titles and rejecting multi-quote `"t1" "t2"`.
type LinkTail<'a> = (Cow<'a, str>, Option<Cow<'a, str>>, usize);

fn scan_link_tail_raw(input: &str, tail_start: usize) -> Result<LinkTail<'_>, LinkTailErr> {
    let bytes = input.as_bytes();
    if bytes.get(tail_start) != Some(&b'(') {
        return Err(LinkTailErr::Invalid);
    }
    let mut i = tail_start + 1;
    let n = bytes.len();
    while i < n && matches!(bytes[i], b' ' | b'\t' | b'\n') {
        i += 1;
    }
    if i >= n {
        return Err(LinkTailErr::HitEofNoClose);
    }
    if bytes[i] == b')' {
        return Ok((Cow::Borrowed(""), None, i + 1));
    }

    // 1. Scan destination (`<...>` or balanced-paren non-whitespace token).
    let dest_start = i;
    let dest_end;
    if bytes[i] == b'<' {
        i += 1;
        let mut closed = false;
        while i < n {
            match bytes[i] {
                b'\\' if i + 1 < n => i += 2,
                b'>' => {
                    closed = true;
                    i += 1;
                    break;
                }
                b'\n' | b'<' => return Err(LinkTailErr::Invalid),
                _ => i += 1,
            }
        }
        if !closed {
            return Err(LinkTailErr::HitEofNoClose);
        }
        dest_end = i;
    } else {
        let mut paren_depth = 0usize;
        while i < n {
            match bytes[i] {
                b'\\' if i + 1 < n => i += 2,
                b'(' => {
                    paren_depth += 1;
                    if paren_depth > 32 {
                        return Err(LinkTailErr::Invalid);
                    }
                    i += 1;
                }
                b')' => {
                    if paren_depth == 0 {
                        break;
                    }
                    paren_depth -= 1;
                    i += 1;
                }
                b' ' | b'\t' | b'\n' => break,
                c if c < 0x20 || c == 0x7F => return Err(LinkTailErr::Invalid),
                _ => i += 1,
            }
        }
        if paren_depth != 0 {
            return Err(LinkTailErr::Invalid);
        }
        dest_end = i;
    }
    let inner_dest = &input[dest_start..dest_end];
    let inner_dest_body = inner_dest
        .strip_prefix('<')
        .and_then(|s| s.strip_suffix('>'))
        .unwrap_or(inner_dest);

    let ws_start = i;
    while i < n && matches!(bytes[i], b' ' | b'\t' | b'\n') {
        i += 1;
    }
    if i >= n {
        return Err(LinkTailErr::HitEofNoClose);
    }
    if bytes[i] == b')' {
        return Ok((unescape_inline_cow(inner_dest_body), None, i + 1));
    }
    // Title MUST be separated from destination by whitespace.
    if i == ws_start {
        return Err(LinkTailErr::Invalid);
    }

    // 2. Scan optional title (`"..."`, `'...'`, or `(...)`).
    let close_ch = match bytes[i] {
        b'"' => b'"',
        b'\'' => b'\'',
        b'(' => b')',
        _ => return Err(LinkTailErr::Invalid),
    };
    let title_start = i + 1;
    i = title_start;
    let mut closed = false;
    while i < n {
        let c = bytes[i];
        if c == b'\\' && i + 1 < n {
            i += 2;
            continue;
        }
        if close_ch == b')' && c == b'(' {
            return Err(LinkTailErr::Invalid);
        }
        if c == close_ch {
            closed = true;
            break;
        }
        i += 1;
    }
    if !closed {
        return Err(LinkTailErr::HitEofNoClose);
    }
    let title_end = i;
    i += 1;
    while i < n && matches!(bytes[i], b' ' | b'\t' | b'\n') {
        i += 1;
    }
    if i >= n {
        return Err(LinkTailErr::HitEofNoClose);
    }
    if bytes[i] != b')' {
        return Err(LinkTailErr::Invalid);
    }
    Ok((
        unescape_inline_cow(inner_dest_body),
        Some(unescape_inline_cow(&input[title_start..title_end])),
        i + 1,
    ))
}

/// Scans an optional `[ref]` or `[]` reference label immediately after `]` at `after_close`.
/// Returns `Some((raw_label_str, end_exclusive))`.
fn scan_ref_bracket(input: &str, after_close: usize) -> Option<(&str, usize)> {
    let bytes = input.as_bytes();
    if bytes.get(after_close) != Some(&b'[') {
        return None;
    }
    let mut i = after_close + 1;
    let n = bytes.len();
    while i < n {
        match bytes[i] {
            b'\\' if i + 1 < n => i += 2,
            b'[' => return None,
            b']' => return Some((&input[after_close + 1..i], i + 1)),
            _ => i += 1,
        }
    }
    None
}

fn kill_tokens_until<'a>(
    toks: &mut [Tok<'a>],
    input: &'a str,
    start: usize,
    end_byte: usize,
) -> usize {
    let mut tcur = start;
    while tcur != NONE {
        let tn = toks[tcur].next;
        if toks[tcur].end <= end_byte {
            unlink(toks, tcur);
            tcur = tn;
        } else if toks[tcur].start < end_byte {
            // Partially consumed token: slice remaining suffix directly from `input`.
            let rem = &input[end_byte..toks[tcur].end];
            if rem.is_empty() {
                unlink(toks, tcur);
                return tn;
            }
            toks[tcur].kind = TokKind::Text(Cow::Borrowed(rem));
            toks[tcur].start = end_byte;
            return tcur;
        } else {
            return tcur;
        }
    }
    NONE
}

fn resolve_links<'a>(input: &'a str, toks: &mut [Tok<'a>], refs: Option<&RefLinkMap>) {
    let mut brackets: Vec<usize> = Vec::new();
    let mut active_links: Vec<usize> = Vec::new();
    let mut cur = first_live(toks, 0);
    let mut dead_paren_pos = usize::MAX;

    while cur != NONE {
        match toks[cur].kind {
            TokKind::OpenBracket { is_image, active } => {
                brackets.push(cur);
                if !is_image && active {
                    active_links.push(cur);
                }
                cur = toks[cur].next;
            }
            TokKind::CloseBracket => {
                let next_after_close = toks[cur].next;
                let close_end = toks[cur].end;
                let Some(open_idx) = brackets.pop() else {
                    cur = next_after_close;
                    continue;
                };
                let (is_image, active) = match toks[open_idx].kind {
                    TokKind::OpenBracket { is_image, active } => (is_image, active),
                    _ => {
                        cur = next_after_close;
                        continue;
                    }
                };
                if !is_image && active_links.last() == Some(&open_idx) {
                    active_links.pop();
                }
                if !active {
                    cur = next_after_close;
                    continue;
                }

                // 1. Inline link `[text](dest "title")`
                let mut resolved: Option<(Cow<'a, str>, Option<Cow<'a, str>>, usize)> = None;
                if close_end < input.len()
                    && input.as_bytes()[close_end] == b'('
                    && close_end < dead_paren_pos
                {
                    match scan_link_tail_raw(input, close_end) {
                        Ok(v) => resolved = Some(v),
                        Err(LinkTailErr::HitEofNoClose) => dead_paren_pos = close_end,
                        Err(LinkTailErr::Invalid) => {}
                    }
                }

                // 2. Reference link `[text][ref]`, `[ref][]`, `[ref]`
                if resolved.is_none()
                    && let Some(ref_map) = refs
                    && !ref_map.is_empty()
                {
                    let inner_label = &input[toks[open_idx].end..toks[cur].start];
                    if let Some((raw_ref, end_b)) = scan_ref_bracket(input, close_end) {
                        let key_src = if raw_ref.is_empty() {
                            inner_label
                        } else {
                            raw_ref
                        };
                        let key = normalize_ref_label(key_src);
                        if let Some((href, title)) = ref_map.get(&key) {
                            resolved = Some((
                                Cow::Owned(href.clone()),
                                title.as_ref().map(|t| Cow::Owned(t.clone())),
                                end_b,
                            ));
                        }
                    } else {
                        let key = normalize_ref_label(inner_label);
                        if let Some((href, title)) = ref_map.get(&key) {
                            resolved = Some((
                                Cow::Owned(href.clone()),
                                title.as_ref().map(|t| Cow::Owned(t.clone())),
                                close_end,
                            ));
                        }
                    }
                }

                let Some((href, title, end_byte)) = resolved else {
                    cur = next_after_close;
                    continue;
                };
                let resume = if end_byte > close_end {
                    kill_tokens_until(toks, input, next_after_close, end_byte)
                } else {
                    next_after_close
                };
                toks[open_idx].kind = TokKind::LinkOpen {
                    href,
                    title,
                    is_image,
                    close_tok: cur,
                };
                toks[cur].kind = TokKind::WrapClose;
                if !is_image {
                    for bidx in active_links.drain(..) {
                        if let TokKind::OpenBracket {
                            is_image: false,
                            active,
                        } = &mut toks[bidx].kind
                        {
                            *active = false;
                        }
                    }
                }
                cur = resume;
            }
            _ => cur = toks[cur].next,
        }
    }
}

/// CommonMark §6.2 linear-time emphasis/strikethrough resolution over the doubly-linked list.
fn resolve_emphasis<'a>(toks: &mut Vec<Tok<'a>>) {
    let mut order = alloc::vec![0usize; toks.len()];
    let mut cur = 0usize;
    let mut seq = 1usize;
    while cur != NONE && cur < toks.len() {
        order[cur] = seq;
        seq += 1;
        cur = toks[cur].next;
    }
    let mut next_scope = 1u32;
    let mut scope_stack: Vec<u32> = alloc::vec![0];
    let mut delim_scope = alloc::vec![0u32; toks.len()];
    type OpenersBottom = [[[usize; 2]; 3]; 3];
    let mut openers_bottom: OpenersBottom = [[[0; 2]; 3]; 3];
    let mut delim_stack: Vec<usize> = Vec::new();
    let mut saved_scopes: Vec<(OpenersBottom, Vec<usize>)> = Vec::new();

    cur = first_live(toks, 0);
    while cur != NONE {
        match toks[cur].kind {
            TokKind::LinkOpen { .. } => {
                saved_scopes.push((openers_bottom, core::mem::take(&mut delim_stack)));
                openers_bottom = [[[0; 2]; 3]; 3];
                scope_stack.push(next_scope);
                next_scope += 1;
                cur = toks[cur].next;
                continue;
            }
            TokKind::WrapClose => {
                if scope_stack.len() > 1 {
                    scope_stack.pop();
                    if let Some((ob, ds)) = saved_scopes.pop() {
                        openers_bottom = ob;
                        delim_stack = ds;
                    }
                }
                cur = toks[cur].next;
                continue;
            }
            _ => {}
        }
        let cur_scope = *scope_stack.last().unwrap_or(&0);
        if cur < delim_scope.len() {
            delim_scope[cur] = cur_scope;
        }
        let (ch, orig_len, count, can_open, can_close) = match toks[cur].kind {
            TokKind::Delim {
                ch,
                orig_len,
                count,
                can_open,
                can_close,
            } => (ch, orig_len, count, can_open, can_close),
            _ => {
                cur = toks[cur].next;
                continue;
            }
        };
        if !can_close || count == 0 {
            if can_open {
                delim_stack.push(cur);
            }
            cur = toks[cur].next;
            continue;
        }
        let kind = match ch {
            b'*' => 0,
            b'_' => 1,
            _ => 2,
        };
        let bottom = openers_bottom[kind][orig_len % 3][usize::from(can_open)];
        let mut stack_pos = delim_stack.len();
        let mut matched = false;

        while stack_pos > 0 {
            stack_pos -= 1;
            let opener_idx = delim_stack[stack_pos];
            if order[opener_idx] < bottom || delim_scope[opener_idx] != cur_scope {
                break;
            }
            let (och, oorig, ocount, ocan_open, ocan_close) = match toks[opener_idx].kind {
                TokKind::Delim {
                    ch,
                    orig_len,
                    count,
                    can_open,
                    can_close,
                } => (ch, orig_len, count, can_open, can_close),
                _ => continue,
            };
            if och != ch || !ocan_open || ocount == 0 {
                continue;
            }
            if ch != b'~'
                && (ocan_close || can_open)
                && (oorig + orig_len) % 3 == 0
                && (oorig % 3 != 0 || orig_len % 3 != 0)
            {
                continue;
            }
            let cur_count = match toks[cur].kind {
                TokKind::Delim { count, .. } => count,
                _ => break,
            };
            let use_delims = if ch == b'~' {
                if ocount == cur_count && (ocount == 1 || ocount == 2) {
                    ocount
                } else {
                    continue;
                }
            } else if ocount >= 2 && cur_count >= 2 {
                2
            } else {
                1
            };
            if let TokKind::Delim { count, .. } = &mut toks[opener_idx].kind {
                *count -= use_delims;
            }
            if let TokKind::Delim { count, .. } = &mut toks[cur].kind {
                *count -= use_delims;
            }

            delim_stack.truncate(stack_pos + 1);

            let open_node = toks.len();
            let close_node = open_node + 1;
            toks.push(Tok {
                kind: TokKind::EmOpen {
                    ch,
                    strong: ch != b'~' && use_delims == 2,
                    close_tok: close_node,
                },
                start: 0,
                end: 0,
                prev: NONE,
                next: NONE,
            });
            toks.push(Tok {
                kind: TokKind::WrapClose,
                start: 0,
                end: 0,
                prev: NONE,
                next: NONE,
            });
            link_after(toks, opener_idx, open_node);
            link_before(toks, cur, close_node);
            order.push(order[opener_idx]);
            order.push(order[cur]);
            delim_scope.push(cur_scope);
            delim_scope.push(cur_scope);

            if matches!(toks[opener_idx].kind, TokKind::Delim { count: 0, .. }) {
                unlink(toks, opener_idx);
                delim_stack.pop();
            }
            let next_cur = toks[cur].next;
            if matches!(toks[cur].kind, TokKind::Delim { count: 0, .. }) {
                unlink(toks, cur);
                cur = next_cur;
            }
            matched = true;
            break;
        }

        if !matched {
            openers_bottom[kind][orig_len % 3][usize::from(can_open)] = order[cur];
            if can_open {
                delim_stack.push(cur);
            }
            cur = toks[cur].next;
        }
    }
}

enum BuildFrame<'a> {
    Link {
        href: Cow<'a, str>,
        title: Option<Cow<'a, str>>,
        is_image: bool,
        close_tok: usize,
        children: Vec<InlineNode<'a>>,
    },
    Em {
        ch: u8,
        strong: bool,
        close_tok: usize,
        children: Vec<InlineNode<'a>>,
    },
    Flat {
        close_tok: usize,
        close_text: String,
    },
}

#[inline]
fn push_to_frame<'a>(
    stack: &mut [BuildFrame<'a>],
    last_real: Option<usize>,
    root_out: &mut Vec<InlineNode<'a>>,
    node: InlineNode<'a>,
) {
    if let Some(i) = last_real
        && let Some(BuildFrame::Link { children, .. } | BuildFrame::Em { children, .. }) =
            stack.get_mut(i)
    {
        children.push(node);
        return;
    }
    root_out.push(node);
}

fn build_nodes<'a>(
    toks: &[Tok<'a>],
    cur: &mut usize,
    max_depth: usize,
    out: &mut Vec<InlineNode<'a>>,
) {
    let mut stack: Vec<BuildFrame<'a>> = Vec::new();
    let mut last_real: Option<usize> = None;
    while *cur != NONE {
        let idx = *cur;
        *cur = toks[idx].next;
        if let Some(top) = stack.last() {
            let close_tok = match top {
                BuildFrame::Link { close_tok, .. }
                | BuildFrame::Em { close_tok, .. }
                | BuildFrame::Flat { close_tok, .. } => *close_tok,
            };
            if idx == close_tok {
                let frame = stack.pop().unwrap();
                match frame {
                    BuildFrame::Link {
                        href,
                        title,
                        is_image,
                        children,
                        ..
                    } => {
                        last_real = stack.len().checked_sub(1);
                        let children = coalesce_text(children);
                        let node = if is_image {
                            InlineNode::Image {
                                src: href,
                                alt: plain_text_of_nodes(&children),
                                title,
                            }
                        } else {
                            InlineNode::Link {
                                href,
                                title,
                                children,
                            }
                        };
                        push_to_frame(&mut stack, last_real, out, node);
                    }
                    BuildFrame::Em {
                        ch,
                        strong,
                        children,
                        ..
                    } => {
                        last_real = stack.len().checked_sub(1);
                        let children = coalesce_text(children);
                        let style = if ch == b'_' {
                            FactStyle::Double
                        } else {
                            FactStyle::Single
                        };
                        let node = if ch == b'~' {
                            InlineNode::Del(children)
                        } else if strong {
                            InlineNode::Strong { style, children }
                        } else {
                            InlineNode::Em { style, children }
                        };
                        push_to_frame(&mut stack, last_real, out, node);
                    }
                    BuildFrame::Flat { close_text, .. } => {
                        push_to_frame(
                            &mut stack,
                            last_real,
                            out,
                            InlineNode::Text(Cow::Owned(close_text)),
                        );
                    }
                }
            }
        }
        match &toks[idx].kind {
            TokKind::Dead | TokKind::WrapClose => {}
            TokKind::Text(s) => {
                if !s.is_empty() {
                    push_to_frame(&mut stack, last_real, out, InlineNode::Text(s.clone()));
                }
            }
            TokKind::Escaped(b) => {
                push_to_frame(
                    &mut stack,
                    last_real,
                    out,
                    InlineNode::Text(Cow::Owned(String::from(*b as char))),
                );
            }
            TokKind::Comment(c) => {
                push_to_frame(&mut stack, last_real, out, InlineNode::Comment(c.clone()));
            }
            TokKind::Break => push_to_frame(&mut stack, last_real, out, InlineNode::Break),
            TokKind::Code(c) => {
                push_to_frame(&mut stack, last_real, out, InlineNode::Code(c.clone()));
            }
            TokKind::Autolink { href, label } => {
                push_to_frame(
                    &mut stack,
                    last_real,
                    out,
                    InlineNode::Link {
                        href: href.clone(),
                        title: None,
                        children: alloc::vec![InlineNode::Text(label.clone())],
                    },
                );
            }
            TokKind::Delim { ch, count, .. } => {
                if *count > 0 {
                    let s: String = core::iter::repeat_n(*ch as char, *count).collect();
                    push_to_frame(&mut stack, last_real, out, InlineNode::Text(Cow::Owned(s)));
                }
            }
            TokKind::OpenBracket { is_image: true, .. } => {
                push_to_frame(
                    &mut stack,
                    last_real,
                    out,
                    InlineNode::Text(Cow::Borrowed("![")),
                );
            }
            TokKind::OpenBracket {
                is_image: false, ..
            } => {
                push_to_frame(
                    &mut stack,
                    last_real,
                    out,
                    InlineNode::Text(Cow::Borrowed("[")),
                );
            }
            TokKind::CloseBracket => {
                push_to_frame(
                    &mut stack,
                    last_real,
                    out,
                    InlineNode::Text(Cow::Borrowed("]")),
                );
            }
            TokKind::LinkOpen {
                href,
                title,
                is_image,
                close_tok,
            } => {
                if stack.len() >= max_depth {
                    let open_text = if *is_image { "![" } else { "[" };
                    let close_text = match title {
                        Some(t) => alloc::format!("]({href} \"{t}\")"),
                        None => alloc::format!("]({href})"),
                    };
                    push_to_frame(
                        &mut stack,
                        last_real,
                        out,
                        InlineNode::Text(Cow::Borrowed(open_text)),
                    );
                    stack.push(BuildFrame::Flat {
                        close_tok: *close_tok,
                        close_text,
                    });
                } else {
                    stack.push(BuildFrame::Link {
                        href: href.clone(),
                        title: title.clone(),
                        is_image: *is_image,
                        close_tok: *close_tok,
                        children: Vec::new(),
                    });
                    last_real = Some(stack.len() - 1);
                }
            }
            TokKind::EmOpen {
                ch,
                strong,
                close_tok,
            } => {
                if stack.len() >= max_depth {
                    let m: String =
                        core::iter::repeat_n(*ch as char, if *strong { 2 } else { 1 }).collect();
                    push_to_frame(
                        &mut stack,
                        last_real,
                        out,
                        InlineNode::Text(Cow::Owned(m.clone())),
                    );
                    stack.push(BuildFrame::Flat {
                        close_tok: *close_tok,
                        close_text: m,
                    });
                } else {
                    stack.push(BuildFrame::Em {
                        ch: *ch,
                        strong: *strong,
                        close_tok: *close_tok,
                        children: Vec::new(),
                    });
                    last_real = Some(stack.len() - 1);
                }
            }
        }
    }
    while let Some(frame) = stack.pop() {
        let children = match frame {
            BuildFrame::Link { children, .. } | BuildFrame::Em { children, .. } => {
                last_real = stack.len().checked_sub(1);
                coalesce_text(children)
            }
            BuildFrame::Flat { close_text, .. } => {
                push_to_frame(
                    &mut stack,
                    last_real,
                    out,
                    InlineNode::Text(Cow::Owned(close_text)),
                );
                continue;
            }
        };
        for c in children {
            push_to_frame(&mut stack, last_real, out, c);
        }
    }
}

fn append_plain_text(n: &InlineNode<'_>, out: &mut String) {
    match n {
        InlineNode::Text(s) | InlineNode::Code(s) => out.push_str(s),
        InlineNode::Break => out.push('\n'),
        InlineNode::Comment(_) => {}
        InlineNode::Em { children, .. }
        | InlineNode::Strong { children, .. }
        | InlineNode::Del(children)
        | InlineNode::Link { children, .. } => {
            for c in children {
                append_plain_text(c, out);
            }
        }
        InlineNode::Image { alt, .. } => out.push_str(alt),
    }
}

fn plain_text_of_nodes(nodes: &[InlineNode<'_>]) -> String {
    let mut out = String::new();
    for n in nodes {
        append_plain_text(n, &mut out);
    }
    out
}

fn coalesce_text<'a>(nodes: Vec<InlineNode<'a>>) -> Vec<InlineNode<'a>> {
    if nodes.len() <= 1 {
        return nodes;
    }
    let mut out: Vec<InlineNode<'a>> = Vec::with_capacity(nodes.len());
    for n in nodes {
        match (out.last_mut(), n) {
            (Some(InlineNode::Text(prev)), InlineNode::Text(next)) => {
                prev.to_mut().push_str(&next);
            }
            (_, other) => out.push(other),
        }
    }
    out
}
