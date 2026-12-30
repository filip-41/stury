//! Zero-allocation streaming validators for JSONC (comments + trailing commas) and JSON5.
//!
//! Avoids cloning into [`SourceBuf`](crate::model::cst::source::SourceBuf) or building a
//! lossless [`CstTree`](crate::model::cst::tree::CstTree) when only syntax validation is needed.

#![forbid(unsafe_code)]

use alloc::vec::Vec;

use super::{cursor_scan_number, cursor_scan_string};
use crate::kern::IsaTier;
use crate::model::{ParseError, ParseErrorKind, hex_nibble};

const INLINE_STACK: usize = 64;
const FRAME_OBJ: u8 = 1;
const FRAME_ARR: u8 = 2;

#[inline(always)]
fn err(pos: usize, kind: ParseErrorKind) -> ParseError {
    ParseError::new(pos, kind)
}

/// Skips JSONC / JSON5 whitespace and `//` / `/* ... */` comments.
/// When `JSON5` is `true`, returns `Ok(None)` if a non-ASCII byte is encountered in whitespace
/// or a `//` comment so the caller falls back to the full Unicode-aware JSON5 CST parser.
#[inline]
fn skip_ws<const JSON5: bool>(src: &[u8], mut p: usize) -> Result<Option<usize>, ParseError> {
    let len = src.len();
    while p < len {
        match src[p] {
            b' ' | b'\t' | b'\n' | b'\r' => p += 1,
            0x0B | 0x0C if JSON5 => p += 1,
            b'/' => {
                let next = *src
                    .get(p + 1)
                    .ok_or_else(|| err(p, ParseErrorKind::UnexpectedByte))?;
                if next == b'/' {
                    if JSON5 {
                        let mut q = p + 2;
                        while q < len {
                            let b = src[q];
                            if b == b'\n' || b == b'\r' {
                                q += 1;
                                break;
                            }
                            if b >= 0x80 {
                                // U+2028 / U+2029 line terminators in JSON5: defer to full parser.
                                return Ok(None);
                            }
                            q += 1;
                        }
                        p = q;
                    } else {
                        p = match memchr::memchr2(b'\n', b'\r', &src[p + 2..]) {
                            Some(rel) => p + 2 + rel + 1,
                            None => len,
                        };
                    }
                } else if next == b'*' {
                    let mut q = p + 2;
                    loop {
                        let Some(rel) = memchr::memchr(b'*', &src[q..]) else {
                            return Err(err(p, ParseErrorKind::UnexpectedEof));
                        };
                        q += rel + 1;
                        if src.get(q) == Some(&b'/') {
                            p = q + 1;
                            break;
                        }
                    }
                } else {
                    return Err(err(p, ParseErrorKind::UnexpectedByte));
                }
            }
            b if JSON5 && b >= 0x80 => return Ok(None),
            _ => break,
        }
    }
    Ok(Some(p))
}

/// Validates a JSON5 string delimited by `quote` (`"` or `'`).
/// Returns `Ok(None)` if an exotic escape or non-ASCII line terminator needs full CST validation.
fn scan_json5_string(src: &[u8], start: usize, quote: u8) -> Result<Option<usize>, ParseError> {
    let mut p = start;
    let len = src.len();
    while p < len {
        let Some(rel) = memchr::memchr2(quote, b'\\', &src[p..]) else {
            return Err(err(start.saturating_sub(1), ParseErrorKind::UnexpectedEof));
        };
        // Reject raw unescaped CR/LF (and defer non-ASCII U+2028/U+2029 checks to full parser).
        for &ch in &src[p..p + rel] {
            if ch == b'\n' || ch == b'\r' {
                return Err(err(p, ParseErrorKind::UnexpectedByte));
            }
            if ch >= 0x80 {
                return Ok(None);
            }
        }
        p += rel;
        if src[p] == quote {
            return Ok(Some(p + 1));
        }
        // Backslash escape
        p += 1;
        let Some(&esc) = src.get(p) else {
            return Err(err(p, ParseErrorKind::UnexpectedEof));
        };
        match esc {
            b'\n' => p += 1,
            b'\r' => {
                p += 1;
                if src.get(p) == Some(&b'\n') {
                    p += 1;
                }
            }
            b'x' => {
                if p + 2 >= len || (hex_nibble(src[p + 1]) | hex_nibble(src[p + 2])) >= 16 {
                    return Err(err(p, ParseErrorKind::InvalidEscape));
                }
                p += 3;
            }
            b'u' => {
                if p + 4 >= len {
                    return Err(err(p, ParseErrorKind::InvalidEscape));
                }
                let (d0, d1, d2, d3) = (
                    hex_nibble(src[p + 1]),
                    hex_nibble(src[p + 2]),
                    hex_nibble(src[p + 3]),
                    hex_nibble(src[p + 4]),
                );
                if (d0 | d1 | d2 | d3) >= 16 {
                    return Err(err(p, ParseErrorKind::InvalidEscape));
                }
                // Defer surrogate validation (0xD800..=0xDFFF) to full parser.
                if d0 == 0xD && d1 >= 8 {
                    return Ok(None);
                }
                p += 5;
            }
            b'0' => {
                if src.get(p + 1).is_some_and(u8::is_ascii_digit) {
                    return Err(err(p, ParseErrorKind::InvalidEscape));
                }
                p += 1;
            }
            b'1'..=b'9' => return Err(err(p, ParseErrorKind::InvalidEscape)),
            b if b < 0x80 => p += 1,
            _ => return Ok(None),
        }
    }
    Err(err(start.saturating_sub(1), ParseErrorKind::UnexpectedEof))
}

/// Validates a JSON5 number (hex `0x...`, `+`/`.`/`Infinity`/`NaN`, or standard decimal).
fn scan_json5_number(src: &[u8], start: usize) -> Result<usize, ParseError> {
    let mut p = start + usize::from(matches!(src.get(start), Some(b'+' | b'-')));
    let len = src.len();
    if p >= len {
        return Err(err(start, ParseErrorKind::InvalidNumber));
    }
    if src[p..].starts_with(b"Infinity") {
        return Ok(p + 8);
    }
    if src[p..].starts_with(b"NaN") {
        return Ok(p + 3);
    }
    if src[p] == b'0' && matches!(src.get(p + 1), Some(b'x' | b'X')) {
        p += 2;
        let d0 = p;
        while p < len && src[p].is_ascii_hexdigit() {
            p += 1;
        }
        if p == d0 {
            return Err(err(start, ParseErrorKind::InvalidNumber));
        }
        let mut nz = d0;
        while nz < p && src[nz] == b'0' {
            nz += 1;
        }
        if p - nz > crate::model::diag::MAX_RADIX_DIGITS {
            return Err(err(start, ParseErrorKind::InvalidNumber));
        }
        return Ok(p);
    }
    let mut has_digits = false;
    if src[p] == b'0' {
        has_digits = true;
        p += 1;
        if src.get(p).is_some_and(u8::is_ascii_digit) {
            return Err(err(start, ParseErrorKind::InvalidNumber));
        }
    } else if src[p].is_ascii_digit() {
        has_digits = true;
        while p < len && src[p].is_ascii_digit() {
            p += 1;
        }
    }
    if p < len && src[p] == b'.' {
        p += 1;
        let f0 = p;
        while p < len && src[p].is_ascii_digit() {
            p += 1;
        }
        has_digits |= p > f0;
    }
    if !has_digits {
        return Err(err(start, ParseErrorKind::InvalidNumber));
    }
    if p < len && matches!(src[p], b'e' | b'E') {
        p += 1 + usize::from(matches!(src.get(p + 1), Some(b'+' | b'-')));
        let e0 = p;
        while p < len && src[p].is_ascii_digit() {
            p += 1;
        }
        if p == e0 {
            return Err(err(start, ParseErrorKind::InvalidNumber));
        }
    }
    Ok(p)
}

#[inline(always)]
fn is_ident_start_ascii(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_' || b == b'$'
}

#[inline(always)]
fn is_ident_cont_ascii(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'$'
}

struct DepthStack {
    inline: [u8; INLINE_STACK],
    ovf: Vec<u8>,
    depth: usize,
    max_depth: usize,
}

impl DepthStack {
    #[inline]
    fn new(max_depth: usize) -> Self {
        Self {
            inline: [0; INLINE_STACK],
            ovf: Vec::new(),
            depth: 0,
            max_depth,
        }
    }
    #[inline(always)]
    fn push(&mut self, frame: u8, pos: usize) -> Result<(), ParseError> {
        if self.depth >= self.max_depth {
            return Err(err(pos, ParseErrorKind::DepthExceeded));
        }
        if self.depth < INLINE_STACK {
            self.inline[self.depth] = frame;
        } else {
            self.ovf.push(frame);
        }
        self.depth += 1;
        Ok(())
    }
    #[inline(always)]
    fn top(&self) -> Option<u8> {
        if self.depth == 0 {
            None
        } else if self.depth <= INLINE_STACK {
            Some(self.inline[self.depth - 1])
        } else {
            self.ovf.last().copied()
        }
    }
    #[inline(always)]
    fn pop(&mut self) {
        if self.depth > INLINE_STACK {
            self.ovf.pop();
        }
        self.depth -= 1;
    }
}

#[inline]
fn scan_obj_key<const JSON5: bool>(
    src: &[u8],
    p: usize,
    tier: IsaTier,
) -> Option<Result<usize, ParseError>> {
    if !JSON5 {
        if src[p] != b'"' {
            return Some(Err(err(p, ParseErrorKind::UnexpectedByte)));
        }
        return Some(cursor_scan_string(src, p + 1, tier).map(|(end, _)| end + 1));
    }
    match src[p] {
        q @ (b'"' | b'\'') => scan_json5_string(src, p + 1, q).transpose(),
        b if is_ident_start_ascii(b) => {
            let mut q = p + 1;
            while q < src.len() && is_ident_cont_ascii(src[q]) {
                q += 1;
            }
            if matches!(src.get(q), Some(&c) if c == b'\\' || c >= 0x80) {
                return None;
            }
            Some(Ok(q))
        }
        b'\\' | 0x80..=0xFF => None,
        _ => Some(Err(err(p, ParseErrorKind::UnexpectedByte))),
    }
}

fn validate_json_ext<const JSON5: bool>(
    src: &[u8],
    max_depth: usize,
) -> Option<Result<(), ParseError>> {
    if !crate::kern::utf8::validate_utf8(src) {
        return Some(Err(err(0, ParseErrorKind::InvalidUtf8)));
    }
    let tier = crate::kern::detect_tier();
    let mut p = usize::from(src.starts_with(&[0xEF, 0xBB, 0xBF])) * 3;
    let mut st = DepthStack::new(max_depth);

    macro_rules! ws {
        ($pos:expr) => {
            match skip_ws::<JSON5>(src, $pos) {
                Ok(Some(np)) => np,
                Ok(None) => return None,
                Err(e) => return Some(Err(e)),
            }
        };
    }
    macro_rules! key_colon_val {
        () => {
            p = match scan_obj_key::<JSON5>(src, p, tier)? {
                Ok(np) => np,
                Err(e) => return Some(Err(e)),
            };
            p = ws!(p);
            if src.get(p) != Some(&b':') {
                return Some(Err(err(p, ParseErrorKind::UnexpectedByte)));
            }
            p = ws!(p + 1);
            if p >= src.len() {
                return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
            }
        };
    }

    p = ws!(p);
    if p >= src.len() {
        return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
    }

    'val: loop {
        match src[p] {
            b'{' => {
                if let Err(e) = st.push(FRAME_OBJ, p) {
                    return Some(Err(e));
                }
                p = ws!(p + 1);
                if p >= src.len() {
                    return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
                }
                if src[p] == b'}' {
                    st.pop();
                    p += 1;
                } else {
                    key_colon_val!();
                    continue 'val;
                }
            }
            b'[' => {
                if let Err(e) = st.push(FRAME_ARR, p) {
                    return Some(Err(e));
                }
                p = ws!(p + 1);
                if p >= src.len() {
                    return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
                }
                if src[p] == b']' {
                    st.pop();
                    p += 1;
                } else {
                    continue 'val;
                }
            }
            b'"' if !JSON5 => match cursor_scan_string(src, p + 1, tier) {
                Ok((end, _)) => p = end + 1,
                Err(e) => return Some(Err(e)),
            },
            q @ (b'"' | b'\'') if JSON5 => match scan_json5_string(src, p + 1, q) {
                Ok(Some(np)) => p = np,
                Ok(None) => return None,
                Err(e) => return Some(Err(e)),
            },
            b'-' | b'0'..=b'9' if !JSON5 => match cursor_scan_number(src, p) {
                Ok((end, _, _)) => p = end,
                Err(e) => return Some(Err(e)),
            },
            b'-' | b'+' | b'.' | b'0'..=b'9' | b'I' | b'N' if JSON5 => {
                match scan_json5_number(src, p) {
                    Ok(np) => p = np,
                    Err(e) => return Some(Err(e)),
                }
            }
            b't' if src[p..].starts_with(b"true") => p += 4,
            b'f' if src[p..].starts_with(b"false") => p += 5,
            b'n' if src[p..].starts_with(b"null") => p += 4,
            _ => return Some(Err(err(p, ParseErrorKind::UnexpectedByte))),
        }

        // After completing a value, pop closing containers or advance to next sibling.
        loop {
            p = ws!(p);
            let Some(frame) = st.top() else {
                return Some(if p == src.len() {
                    Ok(())
                } else {
                    Err(err(p, ParseErrorKind::TrailingBytes))
                });
            };
            if p >= src.len() {
                return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
            }
            let close = if frame == FRAME_OBJ { b'}' } else { b']' };
            if src[p] == close {
                st.pop();
                p += 1;
                continue;
            }
            if src[p] != b',' {
                return Some(Err(err(p, ParseErrorKind::UnexpectedByte)));
            }
            p = ws!(p + 1);
            if p >= src.len() {
                return Some(Err(err(p, ParseErrorKind::UnexpectedEof)));
            }
            if src[p] == close {
                // Trailing comma allowed in JSONC and JSON5.
                st.pop();
                p += 1;
                continue;
            }
            if frame == FRAME_OBJ {
                key_colon_val!();
            }
            continue 'val;
        }
    }
}

/// Strictly validates UTF-8 JSONC (RFC 8259 + `//`/`/* */` comments + trailing commas) without
/// building a CST or tape.
pub(crate) fn validate_jsonc(src: &[u8], max_depth: usize) -> Result<(), ParseError> {
    validate_json_ext::<false>(src, max_depth).unwrap_or(Ok(()))
}

/// Fast-path zero-CST validator for ASCII-identifier JSON5 documents.
///
/// Returns `None` if the input uses non-ASCII Unicode identifiers, Unicode whitespace/line
/// terminators, or surrogate escapes so the caller falls back to the full JSON5 CST parser.
pub(crate) fn validate_json5_fast(src: &[u8], max_depth: usize) -> Option<Result<(), ParseError>> {
    validate_json_ext::<true>(src, max_depth)
}

#[cfg(test)]
mod tests {
    use super::{validate_json5_fast, validate_jsonc};

    #[test]
    fn jsonc_valid_and_invalid_edge_cases() {
        assert!(
            validate_jsonc(
                b"// lead\n{\"a\": 1, /* mid */ \"b\": [true, false, null,],}\n",
                64
            )
            .is_ok()
        );
        assert!(validate_jsonc(b"\xEF\xBB\xBF{}", 64).is_ok());
        assert!(validate_jsonc(b"/* unclosed", 64).is_err());
        assert!(validate_jsonc(b"{\"a\": 01}", 64).is_err());
        assert!(validate_jsonc(b"{\"a\": 1} extra", 64).is_err());
        assert!(validate_jsonc(b"{a: 1}", 64).is_err());
        assert!(validate_jsonc(b"[[[1]]]", 2).is_err());
    }

    #[test]
    fn json5_valid_invalid_and_unicode_fallback() {
        assert_eq!(
            validate_json5_fast(
                b"// head\n{ $k: 'hi\\x20there', _n: +0x2a, f: .5, g: 5., inf: -Infinity, nan: +NaN, arr: [1,], }\n",
                64
            )
            .map(|r| r.is_ok()),
            Some(true)
        );
        assert_eq!(
            validate_json5_fast(b"{ a: 'unterminated }", 64).map(|r| r.is_err()),
            Some(true)
        );
        assert_eq!(
            validate_json5_fast(b"{ a: 01 }", 64).map(|r| r.is_err()),
            Some(true)
        );
        // Non-ASCII identifier key defers to full Unicode JSON5 CST parser.
        assert!(validate_json5_fast("{\u{00E9}: 1}".as_bytes(), 64).is_none());

        // CR-only `//` comment terminates at `\r` in JSONC just like CST parser.
        assert!(validate_jsonc(b"// note\r{\"a\": 1}", 64).is_ok());

        // JSON5 hex digits exceeding MAX_RADIX_DIGITS (256) rejected by fast validator.
        let mut big_hex = alloc::vec::Vec::from(&b"0x"[..]);
        big_hex.resize(2 + crate::model::diag::MAX_RADIX_DIGITS + 1, b'f');
        assert_eq!(
            validate_json5_fast(&big_hex, 64).map(|r| r.is_err()),
            Some(true)
        );

        #[cfg(feature = "cst")]
        {
            use super::super::cst::{JsonDialect, parse_json_cst};
            use crate::model::cst::source::SourceBuf;
            let bom_jsonc = b"\xEF\xBB\xBF// lead\r{\"a\": 1}\n";
            let tree = parse_json_cst(
                SourceBuf::from_utf8(bom_jsonc.to_vec()).unwrap(),
                JsonDialect::Jsonc,
            )
            .expect("JSONC CST must accept leading UTF-8 BOM matching validate_jsonc");
            assert_eq!(tree.render(), bom_jsonc);
        }
    }
}
