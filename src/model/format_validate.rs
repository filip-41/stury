//! RFC-compliant string format validators and RFC 3986 URI resolution helpers (`no_std + alloc`).

#![forbid(unsafe_code)]
#![deny(missing_docs)]

use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;
use core::net::{Ipv4Addr, Ipv6Addr};

use super::{datetime, pointer};

/// Syntactic components of an RFC 3986 URI reference returned by [`split_uri`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UriParts<'a> {
    /// Optional URI scheme without trailing `:`.
    pub scheme: Option<&'a str>,
    /// Optional authority component without leading `//`.
    pub authority: Option<&'a str>,
    /// Path component (may be empty).
    pub path: &'a str,
    /// Optional query component without leading `?`.
    pub query: Option<&'a str>,
    /// Optional fragment component without leading `#`.
    pub fragment: Option<&'a str>,
}

/// Validates an RFC 1123 hostname (or IDN hostname when `unicode` is `true`).
#[must_use]
pub fn valid_host(s: &str, unicode: bool) -> bool {
    let t = s.strip_suffix('.').unwrap_or(s);
    let ok_ch = |c: char| {
        c.is_ascii_alphanumeric() || c == '-' || (unicode && !c.is_ascii() && !c.is_control())
    };
    !t.is_empty()
        && s.len() <= 253
        && t.split('.').all(|l| {
            (1..=63).contains(&l.len())
                && !l.starts_with('-')
                && !l.ends_with('-')
                && l.chars().all(ok_ch)
        })
}

/// Validates an RFC 5321 / 5322 email address (or SMTPUTF8 address when `unicode` is `true`).
#[must_use]
pub fn valid_email(s: &str, unicode: bool) -> bool {
    let Some((loc, dom)) = s.rsplit_once('@') else {
        return false;
    };
    if s.len() > 254 || !(1..=64).contains(&loc.len()) || dom.is_empty() {
        return false;
    }
    let lok = if let Some(inner) = loc.strip_prefix('"').and_then(|x| x.strip_suffix('"')) {
        let mut esc = false;
        inner.chars().all(|c| {
            if esc {
                esc = false;
                !c.is_control()
            } else if c == '\\' {
                esc = true;
                true
            } else {
                c != '"' && !c.is_control()
            }
        }) && !esc
    } else {
        !loc.starts_with('.')
            && !loc.ends_with('.')
            && !loc.contains("..")
            && loc.chars().all(|c| {
                c.is_ascii_alphanumeric()
                    || "!#$%&'*+-/=?^_`{|}~.".contains(c)
                    || (unicode && !c.is_ascii() && !c.is_control())
            })
    };
    let dok = match dom.strip_prefix('[').and_then(|d| d.strip_suffix(']')) {
        None => valid_host(dom, unicode),
        Some(ip) => ip
            .strip_prefix("IPv6:")
            .map_or_else(|| valid_ipv4(ip), valid_ipv6),
    };
    lok && dok
}

/// Validates a dotted-quad IPv4 address using [`core::net::Ipv4Addr`].
#[inline]
#[must_use]
pub fn valid_ipv4(s: &str) -> bool {
    s.parse::<Ipv4Addr>().is_ok()
}

/// Validates an IPv6 address (rejecting `%` zone identifiers) using [`core::net::Ipv6Addr`].
#[inline]
#[must_use]
pub fn valid_ipv6(s: &str) -> bool {
    !s.contains('%') && s.parse::<Ipv6Addr>().is_ok()
}

/// Validates a canonical hyphenated 36-byte RFC 4122/9562 UUID string.
#[must_use]
pub fn valid_uuid(s: &str) -> bool {
    s.len() == 36
        && s.bytes().enumerate().all(|(i, c)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                c == b'-'
            } else {
                c.is_ascii_hexdigit()
            }
        })
}

/// Returns `true` when `s` is a syntactically valid RFC 3986 URI scheme (`ALPHA *(ALPHA/DIGIT/+/-/. )`).
#[must_use]
pub fn is_valid_scheme(s: &str) -> bool {
    let mut sb = s.bytes();
    sb.next().is_some_and(|b| b.is_ascii_alphabetic())
        && sb.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

/// Validates an RFC 3986 URI (or IRI when `unicode` is `true`).
#[must_use]
pub fn valid_uri(s: &str, allow_relative: bool, unicode: bool) -> bool {
    let (bs, mut i) = (s.as_bytes(), 0);
    while i < bs.len() {
        let b = bs[i];
        if b == b'%' {
            if bs
                .get(i + 1..i + 3)
                .is_none_or(|h| !h[0].is_ascii_hexdigit() || !h[1].is_ascii_hexdigit())
            {
                return false;
            }
            i += 3;
        } else if b <= 0x20 || b"<>\"{}|\\^`".contains(&b) || (!unicode && b >= 0x7F) {
            return false;
        } else {
            i += 1;
        }
    }
    if s.chars().any(char::is_control) {
        return false;
    }
    let rest = match s.split_once(':') {
        Some((sch, r)) if is_valid_scheme(sch) => r,
        _ if !allow_relative => return false,
        _ => s,
    };
    let (before_frag, frag) = rest.split_once('#').map_or((rest, ""), |(a, b)| (a, b));
    let (hier, query) = before_frag
        .split_once('?')
        .map_or((before_frag, ""), |(h, q)| (h, q));
    if frag.contains(['#', '[', ']']) || query.contains(['[', ']']) {
        return false;
    }
    let Some(after_slashes) = hier.strip_prefix("//") else {
        return !hier.contains(['[', ']']);
    };
    let (auth, path) = after_slashes.split_once('/').unwrap_or((after_slashes, ""));
    let (user, hostport) = auth.rsplit_once('@').unwrap_or(("", auth));
    if path.contains(['[', ']']) || user.contains(['[', ']']) {
        return false;
    }
    let Some(after_lb) = hostport.strip_prefix('[') else {
        return !hostport.contains(['[', ']']);
    };
    let Some((lit, tail)) = after_lb.split_once(']') else {
        return false;
    };
    if lit.contains(['[', ']'])
        || tail.contains(['[', ']'])
        || (!tail.is_empty()
            && !tail
                .strip_prefix(':')
                .is_some_and(|p| p.bytes().all(|b| b.is_ascii_digit())))
    {
        return false;
    }
    if let Some(v) = lit.strip_prefix(['v', 'V']) {
        v.split_once('.').is_some_and(|(hx, b)| {
            !hx.is_empty()
                && hx.bytes().all(|c| c.is_ascii_hexdigit())
                && !b.is_empty()
                && b.bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"-._~!$&'()*+,;=:".contains(&c))
        })
    } else {
        valid_ipv6(lit)
    }
}

/// Validates an RFC 3986 URI reference (or IRI reference when `unicode` is `true`).
#[inline]
#[must_use]
pub fn valid_uri_ref(s: &str, unicode: bool) -> bool {
    valid_uri(s, true, unicode)
}

/// Validates an RFC 6570 URI template expression structure.
#[must_use]
pub fn valid_uri_tpl(s: &str) -> bool {
    let (mut in_expr, mut len) = (false, 0u32);
    for c in s.chars() {
        match c {
            c if c.is_control() || c == ' ' => return false,
            '{' if !in_expr => (in_expr, len) = (true, 0),
            '}' if in_expr && len > 0 => in_expr = false,
            '{' | '}' => return false,
            _ if in_expr => len += 1,
            _ => {}
        }
    }
    !in_expr
}

/// Canonical list of standard JSON Schema format names accepted by [`valid_format_name`].
pub const KNOWN_FORMAT_NAMES: &[&str] = &[
    "hostname",
    "idn-hostname",
    "ipv4",
    "ipv6",
    "date",
    "time",
    "date-time",
    "duration",
    "email",
    "idn-email",
    "uuid",
    "uri",
    "uri-reference",
    "iri",
    "iri-reference",
    "uri-template",
    "json-pointer",
];

/// Returns `true` if `format` is a recognized JSON Schema format name in [`KNOWN_FORMAT_NAMES`].
#[inline]
#[must_use]
pub fn is_known_format_name(format: &str) -> bool {
    KNOWN_FORMAT_NAMES.contains(&format)
}

/// Validates `val` against a standard JSON Schema format name (RFC / ISO-8601 / RFC 6901).
#[must_use]
pub fn valid_format_name(val: &str, format: &str) -> bool {
    match format {
        "hostname" => valid_host(val, false),
        "idn-hostname" => valid_host(val, true),
        "ipv4" => valid_ipv4(val),
        "ipv6" => valid_ipv6(val),
        "date" => datetime::valid_date(val, false),
        "time" => datetime::valid_time(val, false),
        "date-time" => datetime::valid_date_time(val, false),
        "duration" => datetime::valid_duration(val, false),
        "email" => valid_email(val, false),
        "idn-email" => valid_email(val, true),
        "uuid" => valid_uuid(val),
        "uri" => valid_uri(val, false, false),
        "uri-reference" => valid_uri_ref(val, false),
        "iri" => valid_uri(val, false, true),
        "iri-reference" => valid_uri_ref(val, true),
        "uri-template" => valid_uri_tpl(val),
        "json-pointer" => pointer::is_valid(val),
        _ => false,
    }
}

/// Splits `uri` into `(base, optional_fragment)`.
#[inline]
#[must_use]
pub fn strip_fragment(uri: &str) -> (&str, Option<&str>) {
    uri.split_once('#')
        .map_or((uri, None), |(a, b)| (a, Some(b)))
}

/// Parses `uri` into its RFC 3986 [`UriParts`].
#[must_use]
pub fn split_uri(uri: &str) -> UriParts<'_> {
    let (no_frag, fragment) = strip_fragment(uri);
    let (no_q, query) = no_frag
        .split_once('?')
        .map_or((no_frag, None), |(a, b)| (a, Some(b)));
    let (scheme, rest) = match no_q.find(':') {
        Some(c) if c > 0 && is_valid_scheme(&no_q[..c]) => (Some(&no_q[..c]), &no_q[c + 1..]),
        _ => (None, no_q),
    };
    let (authority, path) = if let Some(s) = rest.strip_prefix("//") {
        s.find('/')
            .map_or((Some(s), ""), |i| (Some(&s[..i]), &s[i..]))
    } else {
        (None, rest)
    };
    UriParts {
        scheme,
        authority,
        path,
        query,
        fragment,
    }
}

/// Applies RFC 3986 §5.2.4 dot-segment removal to `path`.
#[must_use]
pub fn remove_dot_segments(path: &str) -> String {
    let leading = path.starts_with('/');
    let mut out: Vec<&str> = Vec::new();
    let mut trailing = path.ends_with('/')
        || path.ends_with("/.")
        || path.ends_with("/..")
        || path == "."
        || path == "..";
    for seg in path.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                out.pop();
            }
            s => out.push(s),
        }
    }
    if out.is_empty() {
        trailing = false;
    }
    let mut res = String::from(if leading { "/" } else { "" });
    res.push_str(&out.join("/"));
    if trailing && !res.ends_with('/') {
        res.push('/');
    }
    res
}

/// Resolves URI `reference` against `base` per RFC 3986 §5.2.
#[must_use]
pub fn resolve_uri(base: &str, reference: &str) -> String {
    let (b, r) = (split_uri(base), split_uri(reference));
    let (scheme, authority, path, query) = if r.scheme.is_some() {
        (r.scheme, r.authority, remove_dot_segments(r.path), r.query)
    } else if r.authority.is_some() {
        (b.scheme, r.authority, remove_dot_segments(r.path), r.query)
    } else if r.path.is_empty() {
        (
            b.scheme,
            b.authority,
            String::from(b.path),
            r.query.or(b.query),
        )
    } else {
        let merged = if r.path.starts_with('/') {
            remove_dot_segments(r.path)
        } else {
            let pfx = if b.authority.is_some() && b.path.is_empty() {
                "/"
            } else if let Some(s) = b.path.rfind('/') {
                &b.path[..=s]
            } else {
                ""
            };
            remove_dot_segments(&format!("{pfx}{}", r.path))
        };
        (b.scheme, b.authority, merged, r.query)
    };
    let mut out = String::new();
    if let Some(s) = scheme {
        out.push_str(s);
        out.push(':');
    }
    if let Some(a) = authority {
        out.push_str("//");
        out.push_str(a);
    }
    out.push_str(&path);
    if let Some(q) = query {
        out.push('?');
        out.push_str(q);
    }
    if let Some(f) = r.fragment {
        out.push('#');
        out.push_str(f);
    }
    out
}

/// Error returned by [`percent_decode_bytes`] when strict validation or NUL rejection fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PercentDecodeError {
    /// Input contained a literal NUL (`0x00`) byte.
    RawNul,
    /// Input contained an encoded NUL (`%00`) sequence.
    EncodedNul,
    /// Input contained a malformed or truncated `%` escape sequence.
    InvalidEscape,
}

/// Percent-encodes any byte outside `[A-Za-z0-9._-]` and `extra_safe` using uppercase `%XX`
/// escapes.
#[must_use]
pub fn percent_encode_bytes(bytes: &[u8], extra_safe: &[u8]) -> Vec<u8> {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = Vec::with_capacity(bytes.len());
    for &b in bytes {
        if b.is_ascii_alphanumeric()
            || matches!(b, b'-' | b'_' | b'.')
            || (b.is_ascii() && extra_safe.contains(&b))
        {
            out.push(b);
        } else {
            out.extend_from_slice(&[b'%', HEX[(b >> 4) as usize], HEX[(b & 0x0F) as usize]]);
        }
    }
    out
}

/// Percent-encodes `s` keeping `[A-Za-z0-9._-]` and `extra_safe` unescaped.
#[must_use]
pub fn percent_encode(s: &str, extra_safe: &[u8]) -> String {
    let encoded = percent_encode_bytes(s.as_bytes(), extra_safe);
    // SAFETY: `percent_encode_bytes` emits only ASCII unreserved bytes, `extra_safe`, and `%XX`.
    // Use checked UTF-8 conversion to remain `#![forbid(unsafe_code)]`.
    String::from_utf8(encoded).expect("percent_encode output is valid UTF-8")
}

/// Percent-decodes `%XX` byte escapes in `bytes`.
///
/// When `strict` is `true`, malformed or truncated `%` escapes return
/// [`PercentDecodeError::InvalidEscape`]. When `reject_nul` is `true`, literal `0x00` and `%00`
/// return [`PercentDecodeError::RawNul`] or [`PercentDecodeError::EncodedNul`].
pub fn percent_decode_bytes(
    bytes: &[u8],
    strict: bool,
    reject_nul: bool,
) -> Result<Vec<u8>, PercentDecodeError> {
    let (mut out, mut i) = (Vec::with_capacity(bytes.len()), 0usize);
    while i < bytes.len() {
        let b = bytes[i];
        if reject_nul && b == 0 {
            return Err(PercentDecodeError::RawNul);
        }
        if b == b'%' {
            if let Some(&[_, h0, h1]) = bytes.get(i..i + 3) {
                let (hi, lo) = (super::hex_nibble(h0), super::hex_nibble(h1));
                if (hi | lo) & 0xF0 == 0 {
                    let dec = (hi << 4) | lo;
                    if reject_nul && dec == 0 {
                        return Err(PercentDecodeError::EncodedNul);
                    }
                    out.push(dec);
                    i += 3;
                    continue;
                }
            }
            if strict {
                return Err(PercentDecodeError::InvalidEscape);
            }
        }
        out.push(b);
        i += 1;
    }
    Ok(out)
}

/// Percent-decodes valid `%XX` byte escapes in `s` (UTF-8 lossy on arbitrary byte sequences).
#[must_use]
pub fn percent_decode(s: &str) -> String {
    let out = percent_decode_bytes(s.as_bytes(), false, false)
        .expect("non-strict percent_decode_bytes cannot fail");
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_hosts_ips_uris_and_resolution() {
        assert!(valid_host("api-1.example.com", false));
        assert!(!valid_host("-bad.example.com", false));
        assert!(valid_ipv4("192.168.0.1"));
        assert!(!valid_ipv4("192.168.01.1"));
        assert!(valid_ipv6("::ffff:192.0.2.128"));
        assert!(!valid_ipv6("fe80::1%eth0"));
        assert!(valid_email("ada@example.com", false));
        assert!(valid_uuid("550e8400-e29b-41d4-a716-446655440000"));
        assert_eq!(
            resolve_uri("https://example.com/a/b/c.json", "../d.json#x"),
            "https://example.com/a/d.json#x"
        );
        assert_eq!(percent_decode("a%2Fb%7E0"), "a/b~0");
        assert_eq!(percent_encode("aé", &[0xC3]), "a%C3%A9");
        assert!(valid_format_name("https://stury.dev/docs", "uri"));
        assert!(!valid_format_name("bad", "unknown-fmt"));
        for &name in KNOWN_FORMAT_NAMES {
            assert!(is_known_format_name(name), "missing {name}");
        }
        assert!(!is_known_format_name("not-a-format"));
    }
}
