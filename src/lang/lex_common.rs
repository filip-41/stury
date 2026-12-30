//! Shared low-level lexical scanning primitives reused across `sql`, `jq`, `sq`, and `~lang{...}`.

#![forbid(unsafe_code)]

#[cfg(any(
    feature = "query-core",
    feature = "__sql_lex",
    feature = "query-nav",
    feature = "query-peg"
))]
use alloc::string::String;

#[cfg(feature = "query-core")]
use crate::lang::decode_json_unicode_escape;

#[cfg(any(feature = "query-core", feature = "__sql_lex", feature = "query-peg"))]
#[inline]
pub(crate) const fn is_ident_start(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_'
}

#[cfg(any(feature = "query-core", feature = "__sql_lex", feature = "query-peg"))]
#[inline]
pub(crate) const fn is_ident_cont(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

#[inline]
pub(crate) fn scan_while(bytes: &[u8], i: &mut usize, pred: impl Fn(u8) -> bool) {
    while *i < bytes.len() && pred(bytes[*i]) {
        *i += 1;
    }
}

#[cfg(any(
    feature = "query-core",
    feature = "__sql_lex",
    feature = "query-nav",
    feature = "query-peg"
))]
#[inline]
pub(crate) fn push_utf8_char(src: &str, i: &mut usize, out: &mut String) {
    let ch = src[*i..].chars().next().unwrap();
    out.push(ch);
    *i += ch.len_utf8();
}

/// Scans a `/.../` regex (or glob) literal starting immediately after the opening `/`.
///
/// Honors `[...]` character classes (including a literal leading `]` or `^]`), optional
/// `\/` unescaping inside/outside character classes, and optional `(...)` nesting depth cap.
/// Returns `Ok((pattern, end_after_slash))`, or `Err(Some(offset))` on paren depth overflow,
/// or `Err(None)` if unterminated.
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) fn scan_slash_regex(
    src: &str,
    mut i: usize,
    track_char_class: bool,
    keep_other_backslash: bool,
    unescape_slash_in_class: bool,
    max_paren_depth: Option<usize>,
) -> Result<(String, usize), Option<usize>> {
    let bytes = src.as_bytes();
    let mut pat = String::new();
    let (mut in_class, mut class_first, mut pdepth) = (false, false, 0usize);
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'\\' {
            if i + 1 >= bytes.len() {
                return Err(None);
            }
            if bytes[i + 1] == b'/' && (!in_class || unescape_slash_in_class) {
                pat.push('/');
                i += 2;
            } else {
                if keep_other_backslash {
                    pat.push('\\');
                }
                i += 1;
                push_utf8_char(src, &mut i, &mut pat);
            }
            class_first = false;
            continue;
        }
        if in_class {
            if b == b']' && !class_first {
                in_class = false;
            } else {
                class_first = false;
            }
            push_utf8_char(src, &mut i, &mut pat);
            continue;
        }
        if b == b'/' {
            return Ok((pat, i + 1));
        }
        if track_char_class && b == b'[' {
            in_class = true;
            class_first = true;
            pat.push('[');
            i += 1;
            if bytes.get(i) == Some(&b'^') {
                pat.push('^');
                i += 1;
            }
            continue;
        }
        if let Some(max_d) = max_paren_depth {
            if b == b'(' {
                pdepth += 1;
                if pdepth > max_d {
                    return Err(Some(i));
                }
            } else if b == b')' {
                pdepth = pdepth.saturating_sub(1);
            }
        }
        push_utf8_char(src, &mut i, &mut pat);
    }
    Err(None)
}

/// Scans a doubled-delimiter quoted literal (`''`, `""`, `` `` ``, `]]`) after its opening byte.
#[cfg(any(feature = "query-core", feature = "__sql_lex"))]
pub(crate) fn scan_doubled_quote(src: &str, i: &mut usize, end_b: u8) -> Option<String> {
    let (bytes, mut out) = (src.as_bytes(), String::new());
    while *i < bytes.len() {
        if bytes[*i] == end_b {
            if bytes.get(*i + 1) != Some(&end_b) {
                *i += 1;
                return Some(out);
            }
            out.push(end_b as char);
            *i += 2;
        } else {
            push_utf8_char(src, i, &mut out);
        }
    }
    None
}

/// Bitmask for [`scan_balanced`] / [`skip_quoted_lit`]: bit 0 = `'` doubled, bit 1 = `"` doubled.
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) const Q_SQ: u8 = 1;
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) const Q_SQL: u8 = 3;
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) const Q_BS: u8 = 0;

/// Skips a single- or double-quoted literal starting at `bytes[*i]`.
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) fn skip_quoted_lit(bytes: &[u8], i: &mut usize, qmask: u8) {
    let q = bytes[*i];
    let doubled = (qmask & if q == b'\'' { 1 } else { 2 }) != 0;
    *i += 1;
    while *i < bytes.len() {
        if bytes[*i] == q {
            let esc = doubled && bytes.get(*i + 1) == Some(&q);
            *i += 1 + usize::from(esc);
            if !esc {
                return;
            }
        } else {
            *i += 1 + usize::from(!doubled && bytes[*i] == b'\\' && *i + 1 < bytes.len());
        }
    }
}

/// Scans balanced `open`/`close` delimiters starting after `open`, leaving `*i` on `close`.
/// Returns `Err(true)` on depth overflow, `Err(false)` if unterminated.
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) fn scan_balanced(
    bytes: &[u8],
    i: &mut usize,
    pair: (u8, u8),
    max_depth: usize,
    qmask: u8,
) -> Result<(), bool> {
    let mut depth = 1usize;
    while *i < bytes.len() {
        let b = bytes[*i];
        if b == pair.0 {
            depth += 1;
            if depth > max_depth {
                return Err(true);
            }
            *i += 1;
        } else if b == pair.1 {
            depth -= 1;
            if depth == 0 {
                return Ok(());
            }
            *i += 1;
        } else if matches!(b, b'\'' | b'"') {
            skip_quoted_lit(bytes, i, qmask);
        } else {
            *i += 1;
        }
    }
    Err(false)
}

/// Skips a nested `/* ... */` block comment starting immediately after `/*`.
#[cfg(any(feature = "query-core", feature = "__sql_lex"))]
pub(crate) fn skip_block_comment(bytes: &[u8], i: &mut usize) -> bool {
    let mut depth = 1usize;
    while *i < bytes.len() && depth > 0 {
        match (bytes[*i], bytes.get(*i + 1)) {
            (b'/', Some(&b'*')) => (depth, *i) = (depth + 1, *i + 2),
            (b'*', Some(&b'/')) => (depth, *i) = (depth - 1, *i + 2),
            _ => *i += 1,
        }
    }
    depth == 0
}

/// Decodes a JSON double-quoted escape starting immediately after `\`.
#[cfg(feature = "query-core")]
pub(crate) fn decode_json_escape(
    bytes: &[u8],
    i: &mut usize,
    jq_mode: bool,
) -> Result<char, String> {
    let &esc = bytes.get(*i).ok_or_else(|| {
        String::from(if jq_mode {
            "unterminated string escape"
        } else {
            "unterminated escape sequence"
        })
    })?;
    *i += 1;
    match esc {
        b'"' | b'\\' | b'/' => Ok(esc as char),
        b'b' => Ok('\x08'),
        b'f' => Ok('\x0C'),
        b'n' => Ok('\n'),
        b'r' => Ok('\r'),
        b't' => Ok('\t'),
        b'u' => decode_json_unicode_escape(bytes, i, jq_mode).map_err(String::from),
        other => {
            let p = if jq_mode {
                "Invalid escape"
            } else {
                "invalid string escape"
            };
            Err(alloc::format!("{p} '\\{}'", other as char))
        }
    }
}

/// Scans a decimal integer or floating-point literal starting at `*i`, returning `is_float`.
#[cfg(any(feature = "query-core", feature = "__sql_lex"))]
pub(crate) fn scan_number_span(
    bytes: &[u8],
    i: &mut usize,
    dot_needs_digit: bool,
    strict_exp: bool,
    no_lead_zero: bool,
) -> Result<bool, &'static str> {
    let start = *i;
    scan_while(bytes, i, |c| c.is_ascii_digit());
    if no_lead_zero && bytes[start] == b'0' && *i - start > 1 {
        return Err("leading zeros are not allowed in numeric literals");
    }
    let mut is_float = false;
    let after_dot = bytes.get(*i + 1);
    let ok_dot = if dot_needs_digit {
        after_dot.is_some_and(u8::is_ascii_digit)
    } else {
        after_dot != Some(&b'.')
    };
    if bytes.get(*i) == Some(&b'.') && ok_dot {
        (is_float, *i) = (true, *i + 1);
        scan_while(bytes, i, |c| c.is_ascii_digit());
    }
    if matches!(bytes.get(*i), Some(b'e' | b'E')) {
        let sign = usize::from(matches!(bytes.get(*i + 1), Some(b'+' | b'-')));
        if bytes.get(*i + 1 + sign).is_some_and(u8::is_ascii_digit) {
            (is_float, *i) = (true, *i + 1 + sign);
            scan_while(bytes, i, |c| c.is_ascii_digit());
        } else if strict_exp {
            return Err("invalid exponent in numeric literal");
        }
    }
    Ok(is_float)
}

/// Parsed numeric literal shared by `jq` and `sq`.
#[cfg(feature = "query-core")]
pub(crate) enum ScannedNum {
    Int(i64),
    BigInt(String),
    Float(f64),
}

/// Scans and parses a decimal number for `jq` (`strict == false`) or `sq` (`strict == true`).
#[cfg(feature = "query-core")]
pub(crate) fn scan_jq_sq_number(
    src: &str,
    i: &mut usize,
    strict: bool,
) -> Result<ScannedNum, &'static str> {
    let start = *i;
    let is_float = scan_number_span(src.as_bytes(), i, true, strict, strict)?;
    let text = &src[start..*i];
    if !is_float {
        return Ok(text
            .parse::<i64>()
            .map_or_else(|_| ScannedNum::BigInt(String::from(text)), ScannedNum::Int));
    }
    let f: f64 = text.parse().map_err(|_| {
        if strict {
            "invalid float literal"
        } else {
            "invalid numeric literal"
        }
    })?;
    if strict && !f.is_finite() {
        return Err("non-finite float literal");
    }
    Ok(ScannedNum::Float(f))
}
