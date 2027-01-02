//! Pure `no_std + alloc` canonical catalog-key codec and human-readable `EXPLAIN` display
//! formatter for SQL table functions (`read_*`).
//!
//! Keys are prefixed with [`TVF_KEY_PREFIX`] (`"\0tvf:"`) and encode all argument payloads in
//! strictly lowercase ASCII (with length-prefixed lowercase hex for strings/bytes) so the
//! resulting key is 100% injective under `.to_ascii_lowercase()` across [`crate::lang::sql::SqlCatalog`],
//! optimizer metadata maps, and pre-bind source extraction.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt::Write as _;

use crate::model::columnar::ScalarValue;

/// All 33 built-in SQL file/document table-function names.
pub const KNOWN_TABLE_FUNCS: &[&str] = &[
    "read_file",
    "read_docs",
    "read_json",
    "read_jsonc",
    "read_json5",
    "read_ndjson",
    "read_json_seq",
    "read_csv",
    "read_tsv",
    "read_parquet",
    "read_orc",
    "read_arrow",
    "read_avro",
    "read_sty",
    "read_sqlite",
    "read_logfmt",
    "read_yaml",
    "read_toml",
    "read_hcl",
    "read_xml",
    "read_html",
    "read_markdown",
    "read_sheet",
    "read_xlsx",
    "read_ods",
    "read_ini",
    "read_dotenv",
    "read_properties",
    "read_lua",
    "read_cbor",
    "read_msgpack",
    "read_protobuf",
    "read_textproto",
];

/// Internal catalog-key prefix for SQL table-function scans (`ScanSourceId::Named`).
///
/// Contains a leading NUL byte so it can never collide with any valid SQL table identifier or
/// filesystem path, and is filtered out of user-facing catalog listings and `EXPLAIN` output.
pub const TVF_KEY_PREFIX: &str = "\0tvf:";

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

#[doc(hidden)]
#[inline]
pub fn canonical_tvf_arg_name<'a>(func_name: &str, raw_key: &'a str) -> Cow<'a, str> {
    if raw_key.eq_ignore_ascii_case("with_filename") {
        Cow::Borrowed("filename")
    } else if raw_key.eq_ignore_ascii_case("null_missing_columns") {
        Cow::Borrowed("union_by_name")
    } else if raw_key.eq_ignore_ascii_case("table") && func_name.eq_ignore_ascii_case("read_sqlite")
    {
        Cow::Borrowed("sheet")
    } else if raw_key.bytes().any(|b| b.is_ascii_uppercase()) {
        Cow::Owned(raw_key.to_ascii_lowercase())
    } else {
        Cow::Borrowed(raw_key)
    }
}

fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    out.reserve(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX_LOWER[(b >> 4) as usize] as char);
        out.push(HEX_LOWER[(b & 0x0F) as usize] as char);
    }
}

fn encode_scalar(val: &ScalarValue, out: &mut String) {
    match val {
        ScalarValue::Utf8(s) => {
            let bytes = s.as_bytes();
            let _ = write!(out, "s{}:", bytes.len());
            push_hex_lower(out, bytes);
        }
        ScalarValue::Binary(b) => {
            let _ = write!(out, "b{}:", b.len());
            push_hex_lower(out, b);
        }
        ScalarValue::Bool(true) => out.push('t'),
        ScalarValue::Bool(false) => out.push('f'),
        ScalarValue::Int64(n) => {
            let _ = write!(out, "i{n}");
        }
        ScalarValue::Int32(n) => {
            let _ = write!(out, "i{n}");
        }
        ScalarValue::UInt64(n) => {
            let _ = write!(out, "u{n}");
        }
        ScalarValue::Float64(x) => {
            let _ = write!(out, "d{:016x}", x.to_bits());
        }
        ScalarValue::Null => out.push('n'),
        ScalarValue::List(xs) => {
            let _ = write!(out, "l{}:[", xs.len());
            for (i, item) in xs.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                encode_scalar(item, out);
            }
            out.push(']');
        }
        other => {
            let dbg = format!("{other:?}");
            let bytes = dbg.as_bytes();
            let _ = write!(out, "v{}:", bytes.len());
            push_hex_lower(out, bytes);
        }
    }
}

#[inline]
fn is_plain_tvf_key(k: &str) -> bool {
    !k.is_empty()
        && k.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}

fn encode_named_key(k: &str, out: &mut String) {
    if is_plain_tvf_key(k) {
        out.push_str(k);
    } else {
        let bytes = k.as_bytes();
        let _ = write!(out, "!{}:", bytes.len());
        push_hex_lower(out, bytes);
    }
}

/// Computes the canonical, lowercase-ASCII-invariant catalog key for a SQL table function call.
///
/// - Lowercases `func_name`.
/// - Normalizes option aliases (`with_filename` -> `filename`, `null_missing_columns` ->
///   `union_by_name`, and `table` -> `sheet` when `func_name == "read_sqlite"`).
/// - Sorts named arguments by canonical lowercased key.
/// - Encodes every argument payload using strictly lowercase ASCII so
///   `key == key.to_ascii_lowercase()` holds for all inputs (including case-sensitive strings
///   like `'Sales'` vs `'sales'`).
#[must_use]
pub fn canonical_tvf_key(
    func_name: &str,
    positional: &[ScalarValue],
    named: &[(String, ScalarValue)],
) -> String {
    let fname = func_name.to_ascii_lowercase();
    let mut norm_named: Vec<(Cow<'_, str>, &ScalarValue)> = named
        .iter()
        .map(|(k, v)| (canonical_tvf_arg_name(&fname, k), v))
        .collect();
    norm_named.sort_by(|a, b| a.0.cmp(&b.0));

    let mut out = String::with_capacity(TVF_KEY_PREFIX.len() + fname.len() + 32);
    out.push_str(TVF_KEY_PREFIX);
    out.push_str(&fname);
    out.push('(');
    for (i, val) in positional.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        encode_scalar(val, &mut out);
    }
    if !norm_named.is_empty() {
        out.push(';');
        for (i, (k, val)) in norm_named.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            encode_named_key(k, &mut out);
            out.push('=');
            encode_scalar(val, &mut out);
        }
    }
    out.push(')');
    out
}

fn decode_hex_bytes(hex: &str) -> Option<Vec<u8>> {
    let raw = hex.as_bytes();
    let (pairs, rem) = raw.as_chunks::<2>();
    if !rem.is_empty() {
        return None;
    }
    let mut out = Vec::with_capacity(pairs.len());
    for pair in pairs {
        let hi = crate::model::hex_nibble(pair[0]);
        let lo = crate::model::hex_nibble(pair[1]);
        if (hi | lo) >= 16 {
            return None;
        }
        out.push((hi << 4) | lo);
    }
    Some(out)
}

fn sanitize_display_str(s: &str, quote_single: bool) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '\0' => out.push_str("\\0"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\'' if quote_single => out.push_str("''"),
            c if c.is_control() => {
                let _ = write!(out, "\\u{{{:x}}}", c as u32);
            }
            c => out.push(c),
        }
    }
    out
}

struct KeyDecoder<'a> {
    src: &'a str,
    pos: usize,
}

impl<'a> KeyDecoder<'a> {
    fn new(src: &'a str) -> Self {
        Self { src, pos: 0 }
    }

    #[inline]
    fn rest(&self) -> &'a str {
        &self.src[self.pos..]
    }

    #[inline]
    fn peek(&self) -> Option<u8> {
        self.src.as_bytes().get(self.pos).copied()
    }

    #[inline]
    fn eat(&mut self, expected: u8) -> bool {
        if self.peek() == Some(expected) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    fn take_digits(&mut self) -> Option<&'a str> {
        let start = self.pos;
        while self.peek().is_some_and(|b| b.is_ascii_digit()) {
            self.pos += 1;
        }
        (self.pos > start).then_some(&self.src[start..self.pos])
    }

    fn parse_usize(&mut self) -> Option<usize> {
        self.take_digits()?.parse::<usize>().ok()
    }

    fn take_bytes_str(&mut self, len: usize) -> Option<&'a str> {
        let end = self.pos.checked_add(len)?;
        if end > self.src.len() || !self.src.is_char_boundary(end) {
            return None;
        }
        let slice = &self.src[self.pos..end];
        self.pos = end;
        Some(slice)
    }

    fn take_len_prefixed_hex(&mut self) -> Option<(usize, &'a str)> {
        let byte_len = self.parse_usize()?;
        if !self.eat(b':') {
            return None;
        }
        let hex = self.take_bytes_str(byte_len.checked_mul(2)?)?;
        Some((byte_len, hex))
    }

    fn take_len_prefixed_hex_bytes(&mut self) -> Option<Vec<u8>> {
        let (_, hex) = self.take_len_prefixed_hex()?;
        decode_hex_bytes(hex)
    }

    fn decode_value(&mut self, depth: usize) -> Option<String> {
        if depth > 16 {
            return None;
        }
        let tag = self.peek()?;
        self.pos += 1;
        match tag {
            b's' => {
                let raw = self.take_len_prefixed_hex_bytes()?;
                let text = String::from_utf8_lossy(&raw);
                Some(format!("'{}'", sanitize_display_str(&text, true)))
            }
            b'b' => {
                let (byte_len, hex) = self.take_len_prefixed_hex()?;
                if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return None;
                }
                Some(format!("<bytes({byte_len})>"))
            }
            b't' => Some(String::from("true")),
            b'f' => Some(String::from("false")),
            b'n' => Some(String::from("NULL")),
            b'i' => {
                let start = self.pos;
                let _ = self.eat(b'-');
                let _ = self.take_digits()?;
                Some(String::from(&self.src[start..self.pos]))
            }
            b'u' => Some(String::from(self.take_digits()?)),
            b'd' => {
                let hex = self.take_bytes_str(16)?;
                if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return None;
                }
                let bits = u64::from_str_radix(hex, 16).ok()?;
                Some(format!("{}", f64::from_bits(bits)))
            }
            b'l' => {
                let count = self.parse_usize()?;
                if !self.eat(b':') || !self.eat(b'[') {
                    return None;
                }
                let mut items = Vec::with_capacity(count.min(4));
                for i in 0..count {
                    if i > 0 && !self.eat(b',') {
                        return None;
                    }
                    let val = self.decode_value(depth + 1)?;
                    if items.len() < 2 {
                        items.push(val);
                    }
                }
                if !self.eat(b']') {
                    return None;
                }
                let rendered = match count {
                    0 => String::from("[]"),
                    1 => format!("[{}]", items[0]),
                    2 => format!("[{}, {}]", items[0], items[1]),
                    _ => format!("[{}, ...]", items[0]),
                };
                Some(rendered)
            }
            b'v' => {
                let raw = self.take_len_prefixed_hex_bytes()?;
                let text = String::from_utf8_lossy(&raw);
                Some(sanitize_display_str(&text, false))
            }
            _ => None,
        }
    }
}

/// Decodes an internal [`TVF_KEY_PREFIX`] catalog key into a clean, human-readable `EXPLAIN`
/// display string such as `read_csv('a.csv')` or `read_csv(['a.csv', ...])`.
///
/// Returns `None` when `key` does not start with [`TVF_KEY_PREFIX`]. Never emits NUL bytes or
/// raw hex payloads.
#[must_use]
pub fn format_tvf_display_name(key: &str) -> Option<String> {
    let body = key.strip_prefix(TVF_KEY_PREFIX)?;
    let Some(open) = body.find('(') else {
        return Some(format!("{}(...)", sanitize_display_str(body, false)));
    };
    let func_name = sanitize_display_str(&body[..open], false);
    let inner = &body[open + 1..];
    let mut dec = KeyDecoder::new(inner);
    let mut parts: Vec<String> = Vec::new();

    // Decode positional arguments until `;` or `)`.
    if dec.peek().is_some_and(|b| b != b';' && b != b')') {
        loop {
            let Some(val) = dec.decode_value(0) else {
                return Some(format!("{func_name}(...)"));
            };
            parts.push(val);
            if !dec.eat(b',') {
                break;
            }
        }
    }

    // Decode optional named arguments after `;`.
    if dec.eat(b';') {
        loop {
            let arg_name = if dec.eat(b'!') {
                let Some(raw) = dec.take_len_prefixed_hex_bytes() else {
                    return Some(format!("{func_name}(...)"));
                };
                if !dec.eat(b'=') {
                    return Some(format!("{func_name}(...)"));
                }
                let text = String::from_utf8_lossy(&raw);
                sanitize_display_str(&text, false)
            } else {
                let rest = dec.rest();
                let Some(eq_rel) = rest.find('=') else {
                    return Some(format!("{func_name}(...)"));
                };
                let raw_key = &rest[..eq_rel];
                if eq_rel == 0
                    || raw_key
                        .bytes()
                        .any(|b| matches!(b, b',' | b';' | b'(' | b')'))
                {
                    return Some(format!("{func_name}(...)"));
                }
                let name = sanitize_display_str(raw_key, false);
                dec.pos += eq_rel + 1;
                name
            };
            let Some(val) = dec.decode_value(0) else {
                return Some(format!("{func_name}(...)"));
            };
            parts.push(format!("{arg_name}={val}"));
            if !dec.eat(b',') {
                break;
            }
        }
    }

    if !dec.eat(b')') || !dec.rest().is_empty() {
        return Some(format!("{func_name}(...)"));
    }
    Some(format!("{func_name}({})", parts.join(", ")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn case_sensitive_strings_never_collide_after_lowercase() {
        let k_upper = canonical_tvf_key(
            "read_sheet",
            &[ScalarValue::Utf8(String::from("book.xlsx"))],
            &[(
                String::from("sheet"),
                ScalarValue::Utf8(String::from("Sales")),
            )],
        );
        let k_lower = canonical_tvf_key(
            "read_sheet",
            &[ScalarValue::Utf8(String::from("book.xlsx"))],
            &[(
                String::from("sheet"),
                ScalarValue::Utf8(String::from("sales")),
            )],
        );
        assert!(k_upper.starts_with(TVF_KEY_PREFIX));
        assert_eq!(k_upper, k_upper.to_ascii_lowercase());
        assert_eq!(k_lower, k_lower.to_ascii_lowercase());
        assert_ne!(k_upper, k_lower);
        assert_ne!(k_upper.to_ascii_lowercase(), k_lower.to_ascii_lowercase());
        assert_eq!(
            format_tvf_display_name(&k_upper).as_deref(),
            Some("read_sheet('book.xlsx', sheet='Sales')")
        );
        assert_eq!(
            format_tvf_display_name(&k_lower).as_deref(),
            Some("read_sheet('book.xlsx', sheet='sales')")
        );
    }

    #[test]
    fn alias_normalization_and_named_arg_sorting() {
        let k1 = canonical_tvf_key(
            "READ_CSV",
            &[ScalarValue::Utf8(String::from("a.csv"))],
            &[
                (String::from("with_filename"), ScalarValue::Bool(true)),
                (
                    String::from("null_missing_columns"),
                    ScalarValue::Bool(true),
                ),
            ],
        );
        let k2 = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::Utf8(String::from("a.csv"))],
            &[
                (String::from("union_by_name"), ScalarValue::Bool(true)),
                (String::from("FILENAME"), ScalarValue::Bool(true)),
            ],
        );
        assert_eq!(k1, k2);
        assert_eq!(
            format_tvf_display_name(&k1).as_deref(),
            Some("read_csv('a.csv', filename=true, union_by_name=true)")
        );

        let sq1 = canonical_tvf_key(
            "read_sqlite",
            &[ScalarValue::Utf8(String::from("db.sqlite"))],
            &[(
                String::from("table"),
                ScalarValue::Utf8(String::from("users")),
            )],
        );
        let sq2 = canonical_tvf_key(
            "read_sqlite",
            &[ScalarValue::Utf8(String::from("db.sqlite"))],
            &[(
                String::from("sheet"),
                ScalarValue::Utf8(String::from("users")),
            )],
        );
        assert_eq!(sq1, sq2);

        // `table` must NOT alias to `sheet` for non-sqlite functions.
        let other1 = canonical_tvf_key(
            "read_sheet",
            &[ScalarValue::Utf8(String::from("a.xlsx"))],
            &[(String::from("table"), ScalarValue::Utf8(String::from("s1")))],
        );
        let other2 = canonical_tvf_key(
            "read_sheet",
            &[ScalarValue::Utf8(String::from("a.xlsx"))],
            &[(String::from("sheet"), ScalarValue::Utf8(String::from("s1")))],
        );
        assert_ne!(other1, other2);
    }

    #[test]
    fn list_utf8_and_special_scalar_display_formatting() {
        let k_single = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::List(vec![ScalarValue::Utf8(String::from(
                "a.csv",
            ))])],
            &[],
        );
        assert_eq!(
            format_tvf_display_name(&k_single).as_deref(),
            Some("read_csv(['a.csv'])")
        );

        let k_two = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::List(vec![
                ScalarValue::Utf8(String::from("a.csv")),
                ScalarValue::Utf8(String::from("b.csv")),
            ])],
            &[],
        );
        assert_eq!(
            format_tvf_display_name(&k_two).as_deref(),
            Some("read_csv(['a.csv', 'b.csv'])")
        );

        let k_many = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::List(vec![
                ScalarValue::Utf8(String::from("a.csv")),
                ScalarValue::Utf8(String::from("b.csv")),
                ScalarValue::Utf8(String::from("c.csv")),
            ])],
            &[],
        );
        assert_eq!(
            format_tvf_display_name(&k_many).as_deref(),
            Some("read_csv(['a.csv', ...])")
        );

        let k_misc = canonical_tvf_key(
            "read_file",
            &[
                ScalarValue::Utf8(String::from("it's\0a,b;c)d.csv")),
                ScalarValue::Int64(-7),
                ScalarValue::UInt64(99),
                ScalarValue::Float64(1.5),
                ScalarValue::Binary(vec![0xDE, 0xAD]),
                ScalarValue::Null,
                ScalarValue::Date32(19000),
            ],
            &[],
        );
        assert_eq!(k_misc, k_misc.to_ascii_lowercase());
        let disp = format_tvf_display_name(&k_misc).unwrap();
        assert!(!disp.contains('\0'));
        assert!(
            disp.starts_with("read_file('it''s\\0a,b;c)d.csv', -7, 99, 1.5, <bytes(2)>, NULL, ")
        );

        assert!(format_tvf_display_name("regular_table").is_none());
        // Malformed `\0tvf:` keys still never leak NUL bytes.
        let malformed = format_tvf_display_name("\0tvf:read_csv(broken").unwrap();
        assert!(!malformed.contains('\0'));
        assert_eq!(malformed, "read_csv(...)");
    }

    #[test]
    fn negative_zero_and_float_bits_are_distinct_and_lowercase() {
        let k_pos = canonical_tvf_key("f", &[ScalarValue::Float64(0.0)], &[]);
        let k_neg = canonical_tvf_key("f", &[ScalarValue::Float64(-0.0)], &[]);
        assert_eq!(k_pos, k_pos.to_ascii_lowercase());
        assert_eq!(k_neg, k_neg.to_ascii_lowercase());
        assert_ne!(k_pos, k_neg);
    }

    #[test]
    fn malformed_display_keys_reject_invalid_hex_and_bad_named_keys() {
        for bad in [
            "\0tvf:f(b2:zzzz)",
            "\0tvf:f(d+000000000000000)",
            "\0tvf:f(dzzzzzzzzzzzzzzzz)",
            "\0tvf:f(;=t)",
            "\0tvf:f(;a,b=t)",
            "\0tvf:f(;a;b=t)",
            "\0tvf:f(;a(b=t)",
            "\0tvf:f(;a)b=t)",
            "\0tvf:f(;!2:zzzz=t)",
            "\0tvf:f(;!2:6162)",
            "\0tvf:f(;!x:61=t)",
        ] {
            assert_eq!(
                format_tvf_display_name(bad).as_deref(),
                Some("f(...)"),
                "key={bad:?}"
            );
        }
    }

    #[test]
    fn quoted_ident_named_keys_are_injective_and_display_cleanly() {
        let k_quoted = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::Utf8(String::from("a.csv"))],
            &[(String::from("filename=t,header"), ScalarValue::Bool(true))],
        );
        let k_two_args = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::Utf8(String::from("a.csv"))],
            &[
                (String::from("filename"), ScalarValue::Bool(true)),
                (String::from("header"), ScalarValue::Bool(true)),
            ],
        );
        assert_eq!(k_quoted, k_quoted.to_ascii_lowercase());
        assert_ne!(k_quoted, k_two_args);
        assert_eq!(
            format_tvf_display_name(&k_quoted).as_deref(),
            Some("read_csv('a.csv', filename=t,header=true)")
        );

        // Non-ASCII and empty named keys stay strictly lowercase ASCII and decode cleanly.
        let k_unicode = canonical_tvf_key(
            "read_csv",
            &[],
            &[
                (String::from("Écol"), ScalarValue::Int64(1)),
                (String::new(), ScalarValue::Bool(false)),
            ],
        );
        assert_eq!(k_unicode, k_unicode.to_ascii_lowercase());
        assert_eq!(
            format_tvf_display_name(&k_unicode).as_deref(),
            Some("read_csv(=false, Écol=1)")
        );
    }
}
