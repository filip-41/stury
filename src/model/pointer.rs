//! Canonical RFC 6901 JSON Pointer encoding, single-pass decoding, validation, prefix matching,
//! and direct [`TreeTape`] lookup (`no_std + alloc`).

#![forbid(unsafe_code)]
#![deny(missing_docs)]

use alloc::borrow::Cow;
use alloc::string::String;
use alloc::vec::Vec;

use super::{NodeKind, TreeTape};

/// Escapes one RFC 6901 reference token (`~` -> `~0`, `/` -> `~1`), borrowing when unmodified.
#[must_use]
pub fn encode_seg(seg: &str) -> Cow<'_, str> {
    if seg.bytes().any(|b| b == b'~' || b == b'/') {
        let mut out = String::with_capacity(seg.len() + 2);
        for ch in seg.chars() {
            match ch {
                '~' => out.push_str("~0"),
                '/' => out.push_str("~1"),
                c => out.push(c),
            }
        }
        Cow::Owned(out)
    } else {
        Cow::Borrowed(seg)
    }
}

/// Appends `/` followed by the RFC 6901-escaped `seg` onto `out`.
#[inline]
pub fn push_seg(out: &mut String, seg: &str) {
    out.push('/');
    out.push_str(&encode_seg(seg));
}

/// Returns `prefix` joined with one RFC 6901-escaped segment `seg`.
#[must_use]
pub fn join(prefix: &str, seg: &str) -> String {
    let mut out = String::with_capacity(prefix.len() + seg.len() + 1);
    out.push_str(prefix);
    push_seg(&mut out, seg);
    out
}

/// Encodes a slice of unescaped segments into an RFC 6901 JSON Pointer string.
#[must_use]
pub fn encode<S: AsRef<str>>(segments: &[S]) -> String {
    let mut out = String::new();
    for seg in segments {
        push_seg(&mut out, seg.as_ref());
    }
    out
}

/// Decodes one RFC 6901 reference token in a single pass (`~0` -> `~`, `~1` -> `/`), returning
/// `None` on any invalid `~` escape sequence (never mis-decoding `~01`).
#[must_use]
pub fn decode_seg(raw: &str) -> Option<String> {
    if !raw.as_bytes().contains(&b'~') {
        return Some(String::from(raw));
    }
    let mut out = String::with_capacity(raw.len());
    let mut chars = raw.chars();
    while let Some(ch) = chars.next() {
        if ch == '~' {
            match chars.next() {
                Some('0') => out.push('~'),
                Some('1') => out.push('/'),
                _ => return None,
            }
        } else {
            out.push(ch);
        }
    }
    Some(out)
}

/// Lazily iterates over decoded RFC 6901 reference tokens of `pointer`, yielding `None` for the
/// outer result when `pointer` is non-empty and does not begin with `'/'`, and `Some(None)` on
/// any token containing an invalid `~` escape.
#[must_use]
pub fn decode_iter(pointer: &str) -> Option<impl Iterator<Item = Option<String>> + '_> {
    let rest = if pointer.is_empty() {
        None
    } else {
        Some(pointer.strip_prefix('/')?)
    };
    Some(rest.into_iter().flat_map(|s| s.split('/')).map(decode_seg))
}

/// Parses and validates an RFC 6901 JSON Pointer into owned unescaped segments.
#[must_use]
pub fn parse_segments(pointer: &str) -> Option<Vec<String>> {
    decode_iter(pointer)?.collect()
}

/// Returns `true` when `s` is a syntactically valid RFC 6901 JSON Pointer.
#[must_use]
pub fn is_valid(s: &str) -> bool {
    let (b, mut i) = (s.as_bytes(), 0);
    if !b.is_empty() && b[0] != b'/' {
        return false;
    }
    while i < b.len() {
        if b[i] == b'~' && !matches!(b.get(i + 1), Some(b'0' | b'1')) {
            return false;
        }
        i += 1 + usize::from(b[i] == b'~');
    }
    true
}

/// Returns `true` when `target_ptr` equals `prefix_ptr` or addresses a descendant beneath it.
#[inline]
#[must_use]
pub fn matches_prefix(target_ptr: &str, prefix_ptr: &str) -> bool {
    prefix_ptr.is_empty()
        || target_ptr == prefix_ptr
        || target_ptr
            .strip_prefix(prefix_ptr)
            .is_some_and(|r| r.starts_with('/'))
}

/// Returns `true` when two RFC 6901 pointers refer to the same node or one is an ancestor of the other.
#[inline]
#[must_use]
pub fn overlaps(a: &str, b: &str) -> bool {
    matches_prefix(a, b) || matches_prefix(b, a)
}

/// Parses an RFC 6901 canonical non-negative array index (`"0"` or digits with no leading `'0'`).
#[inline]
#[must_use]
pub fn parse_array_index(seg: &str) -> Option<usize> {
    if seg == "0" {
        return Some(0);
    }
    if seg.is_empty() || seg.starts_with('0') || !seg.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    seg.parse::<usize>().ok()
}

/// Resolves an RFC 6901 JSON Pointer directly against `tape`, returning the target node index.
#[must_use]
pub fn lookup_tape(tape: &TreeTape<'_>, pointer: &str) -> Option<usize> {
    let ns = tape.nodes();
    if ns.is_empty() {
        return None;
    }
    let mut cur = 0usize;
    let mut tmp = Vec::new();
    for seg_opt in decode_iter(pointer)? {
        let seg = seg_opt?;
        let end = tape.next_sibling(cur).min(ns.len());
        match ns[cur].kind() {
            Some(NodeKind::Object) => {
                let (mut ki, mut found) = (cur + 1, None);
                while ki < end {
                    let vi = tape.next_sibling(ki);
                    if vi < end && tape.decode_string_lossy(ns[ki], &mut tmp) == seg {
                        found = Some(vi);
                    }
                    ki = tape.next_sibling(vi);
                }
                cur = found?;
            }
            Some(NodeKind::Array) => {
                let target = parse_array_index(&seg)?;
                let (mut ci, mut idx, mut found) = (cur + 1, 0usize, None);
                while ci < end {
                    if idx == target {
                        found = Some(ci);
                        break;
                    }
                    ci = tape.next_sibling(ci);
                    idx += 1;
                }
                cur = found?;
            }
            _ => return None,
        }
    }
    Some(cur)
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn encode_decode_single_pass_and_overlap() {
        assert_eq!(decode_seg("~01").as_deref(), Some("~1"));
        assert_eq!(decode_seg("~1").as_deref(), Some("/"));
        assert_eq!(decode_seg("~2"), None);
        assert_eq!(decode_seg("abc~"), None);
        assert_eq!(
            parse_segments("/a~1b/c~0d"),
            Some(vec![String::from("a/b"), String::from("c~d")])
        );
        assert_eq!(encode(&["a/b", "c~d"]), "/a~1b/c~0d");
        assert_eq!(join("/root", "x/y"), "/root/x~1y");
        assert!(is_valid(""));
        assert!(is_valid("/a~0/b~1c"));
        assert!(!is_valid("no-slash"));
        assert!(!is_valid("/bad~2"));
        assert!(overlaps("/a", "/a/b"));
        assert!(!overlaps("/a", "/ab"));
        assert_eq!(parse_array_index("0"), Some(0));
        assert_eq!(parse_array_index("01"), None);
        assert_eq!(parse_array_index("42"), Some(42));
    }
}
