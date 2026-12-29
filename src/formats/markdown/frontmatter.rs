//! Lightweight zero-DAG YAML/TOML/JSON frontmatter parser shared across Markdown views, the
//! BM25F structural chunker, and the 4-stage Markdown outline engine (`#![forbid(unsafe_code)]`,
//! `no_std + alloc`).
//!
//! Parsing stays local to `formats::markdown` so `formats::markdown` never imports sibling format
//! parsers (`yaml`, `toml`, `json`), keeping the Module DAG strictly acyclic.

#![forbid(unsafe_code)]

use alloc::collections::BTreeSet;
use alloc::string::String;
use alloc::vec::Vec;

/// One top-level key/value entry extracted from a Markdown frontmatter block.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct FmEntry {
    pub(crate) key: String,
    pub(crate) value: FmValue,
}

/// Top-level value extracted from a Markdown frontmatter block.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum FmValue {
    /// Decoded/unquoted scalar string (`raw_quoted` is `true` when originally wrapped in quotes).
    Scalar { text: String, raw_quoted: bool },
    /// Ordered list of decoded/unquoted string items.
    List(Vec<String>),
    /// Summary of an inline/nested mapping carrying its top-level entry count.
    Map(usize),
}

/// Parses top-level `(key, value)` entries from a raw YAML, TOML, or JSON frontmatter body.
/// Preserves first-seen key order and ignores duplicate top-level keys (except block lists
/// attached to their immediately preceding empty key).
#[must_use]
pub(crate) fn parse_frontmatter(text: &str, lang: Option<&str>) -> Vec<FmEntry> {
    let trimmed = text.strip_prefix('\u{FEFF}').unwrap_or(text).trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    if trimmed.starts_with('{') && trimmed.ends_with('}') {
        parse_json_frontmatter(trimmed)
    } else {
        parse_kv_frontmatter(trimmed, lang == Some("toml"))
    }
}

/// Strips one matching pair of outer `'...'` or `"..."` quotes after trimming ASCII whitespace.
/// Returns `(unquoted_slice, was_quoted)`.
#[inline]
pub(super) fn unquote_scalar(s: &str) -> (&str, bool) {
    let t = s.trim();
    if t.len() >= 2
        && ((t.starts_with('"') && t.ends_with('"')) || (t.starts_with('\'') && t.ends_with('\'')))
    {
        (&t[1..t.len() - 1], true)
    } else {
        (t, false)
    }
}

/// Splits `s` on commas at nesting depth 0, ignoring commas inside `"..."`, `'...'`, `(...)`,
/// `[...]`, and `{...}`.
fn split_top_level_commas(s: &str) -> Vec<&str> {
    let mut parts = Vec::new();
    let bytes = s.as_bytes();
    let mut start = 0usize;
    let mut depth = 0usize;
    let mut quote: u8 = 0;
    let mut esc = false;
    let mut at_token_start = true;
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes[i];
        if quote != 0 {
            if esc {
                esc = false;
            } else if b == b'\\' && quote == b'"' {
                esc = true;
            } else if quote == b'\'' && b == b'\'' && bytes.get(i + 1) == Some(&b'\'') {
                i += 1;
            } else if b == quote {
                quote = 0;
                at_token_start = false;
            }
        } else {
            match b {
                b'"' => {
                    quote = b;
                    at_token_start = false;
                }
                b'\'' if at_token_start => {
                    quote = b;
                    at_token_start = false;
                }
                b'{' | b'[' | b'(' => {
                    depth += 1;
                    at_token_start = true;
                }
                b'}' | b']' | b')' => {
                    depth = depth.saturating_sub(1);
                    at_token_start = false;
                }
                b',' if depth == 0 => {
                    parts.push(&s[start..i]);
                    start = i + 1;
                    at_token_start = true;
                }
                b':' | b'=' | b',' => {
                    at_token_start = true;
                }
                b if b.is_ascii_whitespace() => {}
                _ => {
                    at_token_start = false;
                }
            }
        }
        i += 1;
    }
    if start <= s.len() {
        parts.push(&s[start..]);
    }
    parts
}

fn count_top_level_items(inner: &str) -> usize {
    let t = inner.trim();
    if t.is_empty() {
        return 0;
    }
    split_top_level_commas(t)
        .into_iter()
        .filter(|p| !p.trim().is_empty())
        .count()
}

fn parse_inline_list(inner: &str, allow_single_quotes: bool) -> Vec<String> {
    let mut items = Vec::new();
    if inner.trim().is_empty() {
        return items;
    }
    for part in split_top_level_commas(inner) {
        let pt = part.trim();
        if pt.is_empty() {
            continue;
        }
        if pt.starts_with('"') {
            let mut p = 0usize;
            if let Some(decoded) = read_json_str(pt, &mut p)
                && p == pt.len()
            {
                items.push(decoded);
                continue;
            }
            items.push(String::from(pt));
            continue;
        }
        if allow_single_quotes {
            items.push(String::from(unquote_scalar(pt).0.trim()));
        } else {
            items.push(String::from(pt));
        }
    }
    items
}

fn parse_kv_frontmatter(trimmed: &str, is_toml: bool) -> Vec<FmEntry> {
    let sep = if is_toml { '=' } else { ':' };
    let mut entries: Vec<FmEntry> = Vec::new();
    let mut seen_keys: BTreeSet<&str> = BTreeSet::new();
    let mut active_list_idx: Option<usize> = None;
    let mut active_list_indent: Option<usize> = None;

    for line in trimmed.lines() {
        let raw_t = line.trim();
        if raw_t.is_empty() || raw_t.starts_with('#') {
            continue;
        }
        if is_toml && raw_t.starts_with('[') {
            break;
        }
        let indent = line
            .bytes()
            .take_while(|&b| b == b' ' || b == b'\t')
            .count();
        if !is_toml
            && let Some(idx) = active_list_idx
            && let Some(item_raw) = raw_t.strip_prefix("- ")
        {
            if *active_list_indent.get_or_insert(indent) == indent {
                let item = unquote_scalar(item_raw).0.trim();
                if let FmValue::List(ref mut list) = entries[idx].value {
                    list.push(String::from(item));
                }
            }
            continue;
        }
        let indented = indent > 0;
        if indented {
            if active_list_indent.is_none() {
                active_list_idx = None;
            }
            continue;
        }
        active_list_idx = None;
        active_list_indent = None;
        let Some((k_raw, v_raw)) = raw_t.split_once(sep) else {
            continue;
        };
        let k_trimmed = k_raw.trim();
        let (k_unq, k_quoted) = unquote_scalar(k_trimmed);
        let k = k_unq.trim();
        if k.is_empty() || (k.contains(' ') && !k_quoted) {
            continue;
        }
        if !seen_keys.insert(k) {
            continue;
        }
        let v = v_raw.trim();
        let value = if v.is_empty() {
            active_list_idx = Some(entries.len());
            FmValue::List(Vec::new())
        } else if let Some(inner) = v.strip_prefix('[').and_then(|x| x.strip_suffix(']')) {
            FmValue::List(parse_inline_list(inner, true))
        } else if let Some(inner) = v.strip_prefix('{').and_then(|x| x.strip_suffix('}')) {
            FmValue::Map(count_top_level_items(inner))
        } else {
            let (unq, raw_quoted) = unquote_scalar(v);
            FmValue::Scalar {
                text: String::from(unq),
                raw_quoted,
            }
        };
        entries.push(FmEntry {
            key: String::from(k),
            value,
        });
    }
    entries
}

fn skip_ws(bytes: &[u8], p: &mut usize) {
    while *p < bytes.len() && bytes[*p].is_ascii_whitespace() {
        *p += 1;
    }
}

fn decode_hex4(bytes: &[u8], pos: usize) -> Option<u16> {
    let slice = bytes.get(pos..pos + 4)?;
    let mut val = 0u16;
    for &b in slice {
        let digit = match b {
            b'0'..=b'9' => u16::from(b - b'0'),
            b'a'..=b'f' => u16::from(b - b'a' + 10),
            b'A'..=b'F' => u16::from(b - b'A' + 10),
            _ => return None,
        };
        val = (val << 4) | digit;
    }
    Some(val)
}

/// Decodes a JSON double-quoted string starting at `*p` (advancing past the closing `"`).
/// Handles standard RFC 8259 escapes (`"`, `\`, `/`, `b`, `f`, `n`, `r`, `t`, `\uXXXX` including
/// UTF-16 surrogate pairs) and preserves unknown escaped UTF-8 codepoints without slicing mid-char.
fn read_json_str(s: &str, p: &mut usize) -> Option<String> {
    let bytes = s.as_bytes();
    skip_ws(bytes, p);
    if bytes.get(*p) != Some(&b'"') {
        return None;
    }
    *p += 1;
    let mut out = String::new();
    while *p < bytes.len() {
        let b = bytes[*p];
        if b == b'"' {
            *p += 1;
            return Some(out);
        }
        if b == b'\\' && *p + 1 < bytes.len() {
            *p += 1;
            match bytes[*p] {
                b'"' => {
                    out.push('"');
                    *p += 1;
                }
                b'\\' => {
                    out.push('\\');
                    *p += 1;
                }
                b'/' => {
                    out.push('/');
                    *p += 1;
                }
                b'b' => {
                    out.push('\x08');
                    *p += 1;
                }
                b'f' => {
                    out.push('\x0C');
                    *p += 1;
                }
                b'n' => {
                    out.push('\n');
                    *p += 1;
                }
                b'r' => {
                    out.push('\r');
                    *p += 1;
                }
                b't' => {
                    out.push('\t');
                    *p += 1;
                }
                b'u' => {
                    if let Some(u1) = decode_hex4(bytes, *p + 1) {
                        *p += 5;
                        if (0xD800..=0xDBFF).contains(&u1)
                            && bytes.get(*p..*p + 2) == Some(b"\\u")
                            && let Some(u2) = decode_hex4(bytes, *p + 2)
                            && (0xDC00..=0xDFFF).contains(&u2)
                        {
                            *p += 6;
                            let cp = 0x10000
                                + ((u32::from(u1) - 0xD800) << 10)
                                + (u32::from(u2) - 0xDC00);
                            if let Some(ch) = char::from_u32(cp) {
                                out.push(ch);
                                continue;
                            }
                        }
                        if let Some(ch) = char::from_u32(u32::from(u1)) {
                            out.push(ch);
                        } else {
                            out.push(char::REPLACEMENT_CHARACTER);
                        }
                    } else {
                        out.push('u');
                        *p += 1;
                    }
                }
                _ => {
                    let ch = s[*p..].chars().next()?;
                    out.push(ch);
                    *p += ch.len_utf8();
                }
            }
        } else {
            let ch = s[*p..].chars().next()?;
            out.push(ch);
            *p += ch.len_utf8();
        }
    }
    None
}

fn skip_json_val(bytes: &[u8], p: &mut usize) -> (usize, usize) {
    skip_ws(bytes, p);
    let start = *p;
    let mut depth = 0usize;
    let mut in_str = false;
    let mut esc = false;
    while *p < bytes.len() {
        let b = bytes[*p];
        if in_str {
            if esc {
                esc = false;
            } else if b == b'\\' {
                esc = true;
            } else if b == b'"' {
                in_str = false;
            }
        } else {
            match b {
                b'"' => in_str = true,
                b'{' | b'[' => depth += 1,
                b'}' | b']' if depth > 0 => depth -= 1,
                b',' | b'}' if depth == 0 => return (start, *p),
                _ => {}
            }
        }
        *p += 1;
    }
    (start, *p)
}

fn parse_json_frontmatter(s: &str) -> Vec<FmEntry> {
    let bytes = s.as_bytes();
    let mut entries: Vec<FmEntry> = Vec::new();
    let mut seen_keys: BTreeSet<String> = BTreeSet::new();
    let mut i = 1usize;
    loop {
        skip_ws(bytes, &mut i);
        if i >= bytes.len() || bytes[i] == b'}' {
            break;
        }
        let Some(key) = read_json_str(s, &mut i) else {
            break;
        };
        skip_ws(bytes, &mut i);
        if bytes.get(i) != Some(&b':') {
            break;
        }
        i += 1;
        let (vs, ve) = skip_json_val(bytes, &mut i);
        if !seen_keys.contains(&key) {
            let val_s = s[vs..ve].trim();
            let value = if val_s.starts_with('"') {
                let mut vp = 0usize;
                if let Some(text) = read_json_str(val_s, &mut vp)
                    && vp == val_s.len()
                {
                    FmValue::Scalar {
                        text,
                        raw_quoted: true,
                    }
                } else {
                    FmValue::Scalar {
                        text: String::from(val_s),
                        raw_quoted: true,
                    }
                }
            } else if let Some(inner) = val_s.strip_prefix('[').and_then(|x| x.strip_suffix(']')) {
                FmValue::List(parse_inline_list(inner, false))
            } else if let Some(inner) = val_s.strip_prefix('{').and_then(|x| x.strip_suffix('}')) {
                FmValue::Map(count_top_level_items(inner))
            } else {
                FmValue::Scalar {
                    text: String::from(val_s),
                    raw_quoted: false,
                }
            };
            seen_keys.insert(key.clone());
            entries.push(FmEntry { key, value });
        }
        skip_ws(bytes, &mut i);
        if bytes.get(i) == Some(&b',') {
            i += 1;
        } else {
            break;
        }
    }
    entries
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn column_zero_yaml_list_bom_json_and_malformed_item() {
        let yaml = "tags:\n- a\n- b\nother: ok\n";
        let entries = parse_frontmatter(yaml, Some("yaml"));
        assert_eq!(entries.len(), 2);
        assert_eq!(
            entries[0].value,
            FmValue::List(alloc::vec![String::from("a"), String::from("b")])
        );
        assert_eq!(
            entries[1].value,
            FmValue::Scalar {
                text: String::from("ok"),
                raw_quoted: false,
            }
        );

        let bom_json = "\u{FEFF}{\"title\": \"Hi\", \"items\": [\"ok\", \"a\" \"b\"]}";
        let jentries = parse_frontmatter(bom_json, Some("json"));
        assert_eq!(jentries.len(), 2);
        assert_eq!(
            jentries[0].value,
            FmValue::Scalar {
                text: String::from("Hi"),
                raw_quoted: true,
            }
        );
        assert_eq!(
            jentries[1].value,
            FmValue::List(alloc::vec![String::from("ok"), String::from("\"a\" \"b\"")])
        );

        let yaml_malformed = "tags: [\"a\" \"b\", 'c']\n";
        let yentries = parse_frontmatter(yaml_malformed, Some("yaml"));
        assert_eq!(
            yentries[0].value,
            FmValue::List(alloc::vec![String::from("\"a\" \"b\""), String::from("c")])
        );
    }

    #[test]
    fn nested_mapping_does_not_leak_list_and_apostrophes_do_not_merge_tags() {
        let yaml = "\
author:
  name: Alice
  roles:
    - admin
tags: [don't, stop]
items:
  - top
    - nested
  - second
";
        let entries = parse_frontmatter(yaml, Some("yaml"));
        assert_eq!(entries.len(), 3);
        assert_eq!(entries[0].key, "author");
        assert_eq!(entries[0].value, FmValue::List(Vec::new()));
        assert_eq!(entries[1].key, "tags");
        assert_eq!(
            entries[1].value,
            FmValue::List(alloc::vec![String::from("don't"), String::from("stop")])
        );
        assert_eq!(entries[2].key, "items");
        assert_eq!(
            entries[2].value,
            FmValue::List(alloc::vec![String::from("top"), String::from("second")])
        );

        let json = r#"{"title": "a" "b", "ok": "x"}"#;
        let jentries = parse_frontmatter(json, Some("json"));
        assert_eq!(jentries.len(), 2);
        assert_eq!(
            jentries[0].value,
            FmValue::Scalar {
                text: String::from("\"a\" \"b\""),
                raw_quoted: true,
            }
        );
        assert_eq!(
            jentries[1].value,
            FmValue::Scalar {
                text: String::from("x"),
                raw_quoted: true,
            }
        );
    }

    #[test]
    fn inline_map_single_quotes_escaped_quotes_and_toml_table_boundary() {
        let yaml = "meta: {a: 'x, y', b: 2}\ntags: ['it''s, ok', done]\n";
        let entries = parse_frontmatter(yaml, Some("yaml"));
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].key, "meta");
        assert_eq!(entries[0].value, FmValue::Map(2));
        assert_eq!(entries[1].key, "tags");
        assert_eq!(
            entries[1].value,
            FmValue::List(alloc::vec![String::from("it''s, ok"), String::from("done")])
        );

        let toml = "name = \"doc\"\n[author]\ntitle = \"Dr.\"\n";
        let tentries = parse_frontmatter(toml, Some("toml"));
        assert_eq!(tentries.len(), 1);
        assert_eq!(tentries[0].key, "name");
        assert_eq!(
            tentries[0].value,
            FmValue::Scalar {
                text: String::from("doc"),
                raw_quoted: true,
            }
        );
    }
}
