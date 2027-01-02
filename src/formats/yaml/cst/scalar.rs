//! YAML 1.2 scalar decoders (plain, single-quoted, double-quoted, literal `|`, folded `>`),
//! Core Schema resolution, resolved-key comparison, and `Yaml11Safe` / `Yaml12Strict` quoting.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::vec::Vec;

use super::{
    TF, TK, count_leading_spaces, has_nl_byte, is_flow_indicator, is_hws, is_nl,
    is_yaml_anchor_char,
};
use crate::formats::yaml::YamlSchema;
use crate::model::diag::{EditError as EE, canonical_decimal, eol_len, radix_to_decimal};
use crate::model::hex_nibble;

const MAX_RADIX_INT_DIGITS: usize = 128;

const DQ_ESCAPES: &[(u8, char)] = &[
    (b'0', '\0'),
    (b'a', '\x07'),
    (b'b', '\x08'),
    (b't', '\t'),
    (b'n', '\n'),
    (b'v', '\x0B'),
    (b'f', '\x0C'),
    (b'r', '\r'),
    (b'e', '\x1B'),
    (b'"', '"'),
    (b'\\', '\\'),
    (b'N', '\u{0085}'),
    (b'_', '\u{00A0}'),
    (b'L', '\u{2028}'),
    (b'P', '\u{2029}'),
];

/// YAML scalar spelling style.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum YamlScalarStyle {
    /// Unquoted plain scalar.
    Plain,
    /// Single-quoted scalar (`'...'`).
    Single,
    /// Double-quoted scalar (`"..."`).
    Double,
    /// Literal block scalar (`|`).
    Literal,
    /// Folded block scalar (`>`).
    Folded,
}

/// String quoting policy used when emitting YAML string scalars.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum QuotingPolicy {
    /// Quotes YAML 1.1 boolean/octal/sexagesimal/timestamp traps plus YAML 1.2 hazards.
    #[default]
    Yaml11Safe,
    /// Quotes only strings that are invalid plain scalars or resolve to non-strings under YAML 1.2.
    Yaml12Strict,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum YamlNumStyle {
    Decimal,
    Hex,
    Octal,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum YamlScalarValue<'a> {
    Null,
    Bool(bool),
    Int(Cow<'a, [u8]>, YamlNumStyle),
    Float(Cow<'a, [u8]>),
    NonFinite(f64),
    Bytes(Vec<u8>),
    String(Cow<'a, [u8]>),
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) enum ResolvedKey<'a> {
    Null,
    Bool(bool),
    Int(Cow<'a, [u8]>),
    Float(Cow<'a, [u8]>),
    String(Cow<'a, [u8]>),
    Complex(Cow<'a, [u8]>),
}

impl<'a> ResolvedKey<'a> {
    #[must_use]
    pub(crate) fn from_scalar(val: &YamlScalarValue<'a>) -> Self {
        match val {
            YamlScalarValue::Null => Self::Null,
            YamlScalarValue::Bool(b) => Self::Bool(*b),
            YamlScalarValue::Int(d, _) => Self::Int(d.clone()),
            YamlScalarValue::Float(d) => Self::Float(Cow::Owned(canonical_float_key(d))),
            YamlScalarValue::NonFinite(f) if f.is_nan() => Self::Float(Cow::Borrowed(b"nan")),
            YamlScalarValue::NonFinite(f) if f.is_sign_negative() => {
                Self::Float(Cow::Borrowed(b"-inf"))
            }
            YamlScalarValue::NonFinite(_) => Self::Float(Cow::Borrowed(b"inf")),
            YamlScalarValue::Bytes(b) => Self::String(Cow::Owned(b.clone())),
            YamlScalarValue::String(s) => Self::String(s.clone()),
        }
    }
}

/// Decoded YAML scalar text together with an optional block-scalar header comment range.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecodedBlockScalar {
    /// Decoded UTF-8 scalar bytes.
    pub bytes: Vec<u8>,
    /// Byte range `(lo, hi)` of an inline `# comment` on the `|` / `>` header line, if present.
    pub header_comment: Option<(usize, usize)>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Chomping {
    Clip,
    Strip,
    Keep,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct BlockScalarHeader {
    pub is_folded: bool,
    pub explicit_indent: Option<usize>,
    pub chomp: Chomping,
    pub body_start: usize,
    pub header_comment: Option<(usize, usize)>,
}

#[inline]
#[must_use]
pub(crate) fn decode_plain_scalar_cow(raw: &[u8]) -> Cow<'_, [u8]> {
    if !has_nl_byte(raw) {
        return Cow::Borrowed(raw);
    }
    let (mut out, mut i) = (Vec::with_capacity(raw.len()), 0);
    while i < raw.len() {
        if is_nl(raw[i]) {
            fold_break_at(raw, &mut i, &mut out, 0);
        } else {
            out.push(raw[i]);
            i += 1;
        }
    }
    while out.last().is_some_and(|&b| is_hws(b)) {
        out.pop();
    }
    Cow::Owned(out)
}

pub(crate) fn decode_single_quoted_cow(raw: &[u8]) -> Result<Cow<'_, [u8]>, EE> {
    let inner = raw
        .strip_prefix(b"'")
        .and_then(|s| s.strip_suffix(b"'"))
        .ok_or(EE::SyntaxError)?;
    if memchr::memchr3(b'\'', b'\n', b'\r', inner).is_none() {
        return Ok(Cow::Borrowed(inner));
    }
    let (mut out, mut i) = (Vec::with_capacity(inner.len()), 0);
    while i < inner.len() {
        match inner[i] {
            b'\'' if inner.get(i + 1) == Some(&b'\'') => {
                out.push(b'\'');
                i += 2;
            }
            b'\'' => return Err(EE::SyntaxError),
            b'\n' | b'\r' => fold_break_at(inner, &mut i, &mut out, 0),
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    Ok(Cow::Owned(out))
}

/// Decodes a YAML 1.2 single-quoted scalar (`'...'`, unescaping `''` -> `'` and folding lines).
pub fn decode_single_quoted(raw: &[u8]) -> Result<Vec<u8>, EE> {
    decode_single_quoted_cow(raw).map(Cow::into_owned)
}

pub(crate) fn decode_double_quoted_cow(raw: &[u8]) -> Result<Cow<'_, [u8]>, EE> {
    let inner = raw
        .strip_prefix(b"\"")
        .and_then(|s| s.strip_suffix(b"\""))
        .ok_or(EE::SyntaxError)?;
    if memchr::memchr3(b'\\', b'\n', b'\r', inner).is_none() {
        return Ok(Cow::Borrowed(inner));
    }
    let (mut out, mut i, mut escaped_end, mut cbuf) =
        (Vec::with_capacity(inner.len()), 0, 0usize, [0u8; 4]);
    while i < inner.len() {
        match inner[i] {
            b'\\' => {
                i += 1;
                let esc = *inner.get(i).ok_or(EE::SyntaxError)?;
                i += 1;
                if let Some(&(_, ch)) = DQ_ESCAPES.iter().find(|&&(k, _)| k == esc) {
                    out.extend_from_slice(ch.encode_utf8(&mut cbuf).as_bytes());
                } else {
                    match esc {
                        b' ' | b'/' | b'\t' => out.push(esc),
                        b'x' | b'u' | b'U' => {
                            let digits = match esc {
                                b'x' => 2,
                                b'u' => 4,
                                _ => 8,
                            };
                            let ch = char::from_u32(parse_hex_exact(inner, i, digits)?)
                                .ok_or(EE::SyntaxError)?;
                            out.extend_from_slice(ch.encode_utf8(&mut cbuf).as_bytes());
                            i += digits;
                        }
                        b'\r' | b'\n' => {
                            if esc == b'\r' && inner.get(i) == Some(&b'\n') {
                                i += 1;
                            }
                            while i < inner.len() && is_hws(inner[i]) {
                                i += 1;
                            }
                            while i < inner.len() && is_nl(inner[i]) {
                                i += eol_len(inner, i);
                                out.push(b'\n');
                                while i < inner.len() && is_hws(inner[i]) {
                                    i += 1;
                                }
                            }
                        }
                        _ => return Err(EE::SyntaxError),
                    }
                }
                escaped_end = out.len();
            }
            b'\n' | b'\r' => fold_break_at(inner, &mut i, &mut out, escaped_end),
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    Ok(Cow::Owned(out))
}

/// Decodes a YAML 1.2 double-quoted scalar (`"..."`).
pub fn decode_double_quoted(raw: &[u8]) -> Result<Vec<u8>, EE> {
    decode_double_quoted_cow(raw).map(Cow::into_owned)
}

pub(super) fn parse_block_scalar_header(raw: &[u8]) -> Result<BlockScalarHeader, EE> {
    let is_folded = match raw.first().copied() {
        Some(b'|') => false,
        Some(b'>') => true,
        _ => return Err(EE::SyntaxError),
    };
    let (mut i, mut explicit_indent, mut chomp) = (1usize, None, None);
    while i < raw.len() {
        match raw[i] {
            b'1'..=b'9' if explicit_indent.is_none() => {
                explicit_indent = Some((raw[i] - b'0') as usize)
            }
            b'-' if chomp.is_none() => chomp = Some(Chomping::Strip),
            b'+' if chomp.is_none() => chomp = Some(Chomping::Keep),
            b' ' | b'\t' | b'\r' | b'\n' => break,
            _ => return Err(EE::SyntaxError),
        }
        i += 1;
    }
    let ws_start = i;
    while i < raw.len() && is_hws(raw[i]) {
        i += 1;
    }
    let header_comment = if raw.get(i) == Some(&b'#') {
        if i == ws_start {
            return Err(EE::SyntaxError);
        }
        let c_start = i;
        while i < raw.len() && !is_nl(raw[i]) {
            i += 1;
        }
        Some((c_start, i))
    } else {
        None
    };
    let body_start = match raw.get(i) {
        None => i,
        Some(&b) if is_nl(b) => i + eol_len(raw, i),
        _ => return Err(EE::SyntaxError),
    };
    Ok(BlockScalarHeader {
        is_folded,
        explicit_indent,
        chomp: chomp.unwrap_or(Chomping::Clip),
        body_start,
        header_comment,
    })
}

pub(super) fn for_each_block_line<'a>(body: &'a [u8], mut f: impl FnMut(&'a [u8]) -> bool) {
    let mut pos = 0;
    while pos < body.len() {
        let rel = body[pos..]
            .iter()
            .position(|&b| is_nl(b))
            .unwrap_or(body.len() - pos);
        if !f(&body[pos..pos + rel]) {
            break;
        }
        pos += rel;
        if pos < body.len() {
            pos += eol_len(body, pos);
        }
    }
}

pub(super) fn detect_block_indent(body: &[u8]) -> Result<Option<usize>, EE> {
    let mut max_empty = 0usize;
    let mut found = None;
    for_each_block_line(body, |l| {
        let sp = count_leading_spaces(l);
        if sp < l.len() {
            found = Some(sp);
            return false;
        }
        max_empty = max_empty.max(sp);
        true
    });
    if let Some(sp) = found {
        if max_empty > sp {
            return Err(EE::SyntaxError);
        }
        Ok(Some(sp))
    } else {
        Ok(Some(max_empty).filter(|&m| m > 0))
    }
}

/// Decodes a YAML 1.2 literal (`|`) or folded (`>`) block scalar.
pub fn decode_block_scalar(raw: &[u8], parent_indent: usize) -> Result<DecodedBlockScalar, EE> {
    let hdr = parse_block_scalar_header(raw)?;
    let body = &raw[hdr.body_start..];
    let mut lines = Vec::new();
    for_each_block_line(body, |l| {
        lines.push(l);
        true
    });
    let content_indent = match hdr.explicit_indent {
        Some(m) => parent_indent + m,
        None => detect_block_indent(body)?.unwrap_or(0),
    };
    let is_empty = |l: &[u8]| {
        let sp = count_leading_spaces(l);
        sp == l.len() && sp <= content_indent
    };
    let mut last_content = lines.len();
    while last_content > 0 && is_empty(lines[last_content - 1]) {
        last_content -= 1;
    }
    let (trailing_empty, content_lines) = (lines.len() - last_content, &lines[..last_content]);
    let mut out = Vec::with_capacity(body.len());
    if content_lines.is_empty() {
        if !body.is_empty() && hdr.chomp == Chomping::Keep {
            out.resize(trailing_empty, b'\n');
        }
        return Ok(DecodedBlockScalar {
            bytes: out,
            header_comment: hdr.header_comment,
        });
    }
    if !hdr.is_folded {
        for (idx, &l) in content_lines.iter().enumerate() {
            if idx > 0 {
                out.push(b'\n');
            }
            out.extend_from_slice(&l[count_leading_spaces(l).min(content_indent)..]);
        }
    } else {
        let (mut prev_more, mut empty_run, mut had_any) = (false, 0usize, false);
        for &l in content_lines {
            if is_empty(l) {
                empty_run += 1;
                continue;
            }
            let stripped = &l[count_leading_spaces(l).min(content_indent)..];
            let more = stripped.first().is_some_and(|&b| is_hws(b));
            if !had_any {
                out.resize(out.len() + empty_run, b'\n');
            } else if prev_more || more || empty_run > 0 {
                out.resize(
                    out.len() + empty_run + usize::from(prev_more || more),
                    b'\n',
                );
            } else {
                out.push(b' ');
            }
            out.extend_from_slice(stripped);
            (had_any, prev_more, empty_run) = (true, more, 0);
        }
    }
    if trailing_empty > 0 || body.last().is_some_and(|&b| is_nl(b)) {
        match hdr.chomp {
            Chomping::Clip => out.push(b'\n'),
            Chomping::Keep => out.resize(out.len() + 1 + trailing_empty, b'\n'),
            Chomping::Strip => {}
        }
    }
    Ok(DecodedBlockScalar {
        bytes: out,
        header_comment: hdr.header_comment,
    })
}

enum NumClass<'a> {
    NonFinite(f64),
    DecInt(bool, &'a [u8], bool),
    RadixInt(&'a [u8], u32, YamlNumStyle),
    Float(bool, &'a [u8], Option<&'a [u8]>, Option<&'a [u8]>, bool),
}

#[inline]
fn classify_core_num(s: &[u8]) -> Option<NumClass<'_>> {
    match s {
        b".inf" | b".Inf" | b".INF" | b"+.inf" | b"+.Inf" | b"+.INF" => {
            return Some(NumClass::NonFinite(f64::INFINITY));
        }
        b"-.inf" | b"-.Inf" | b"-.INF" => return Some(NumClass::NonFinite(f64::NEG_INFINITY)),
        b".nan" | b".NaN" | b".NAN" => return Some(NumClass::NonFinite(f64::NAN)),
        _ => {}
    }
    if let Some((digits, base, style)) = s
        .strip_prefix(b"0o")
        .map(|d| (d, 8, YamlNumStyle::Octal))
        .or_else(|| s.strip_prefix(b"0x").map(|d| (d, 16, YamlNumStyle::Hex)))
    {
        let trimmed = trim_leading_zeros(digits);
        let ok = !digits.is_empty()
            && trimmed.len() <= MAX_RADIX_INT_DIGITS
            && digits.iter().all(|&b| {
                if base == 8 {
                    matches!(b, b'0'..=b'7')
                } else {
                    b.is_ascii_hexdigit()
                }
            });
        return ok.then_some(NumClass::RadixInt(trimmed, base, style));
    }
    let (neg, body) = match *s.first()? {
        b'-' => (true, &s[1..]),
        b'+' => (false, &s[1..]),
        _ => (false, s),
    };
    if body.is_empty() {
        return None;
    }
    let is_digits = |b: &[u8]| b.iter().all(u8::is_ascii_digit);
    if is_digits(body) {
        let canonical =
            !s.starts_with(b"+") && (body.len() == 1 || body[0] != b'0') && !(neg && body == b"0");
        return Some(NumClass::DecInt(neg, body, canonical));
    }
    let e_pos = body.iter().position(|&b| matches!(b, b'e' | b'E'));
    let mantissa = e_pos.map_or(body, |p| &body[..p]);
    let dot_pos = mantissa.iter().position(|&b| b == b'.');
    if dot_pos.is_none() && e_pos.is_none() {
        return None;
    }
    let (int_p, frac_p) = dot_pos.map_or((mantissa, None), |p| {
        (&mantissa[..p], Some(&mantissa[p + 1..]))
    });
    if (int_p.is_empty() && frac_p.is_none_or(<[u8]>::is_empty))
        || !is_digits(int_p)
        || frac_p.is_some_and(|f| !is_digits(f))
    {
        return None;
    }
    let exp_p = match e_pos {
        Some(p) => {
            let ep = &body[p + 1..];
            let d = ep
                .strip_prefix(b"+")
                .or_else(|| ep.strip_prefix(b"-"))
                .unwrap_or(ep);
            Some((!d.is_empty() && is_digits(d)).then_some(&body[p..])?)
        }
        None => None,
    };
    let canonical = !s.starts_with(b"+")
        && !int_p.is_empty()
        && (int_p.len() == 1 || int_p[0] != b'0')
        && frac_p.is_none_or(|f| !f.is_empty());
    Some(NumClass::Float(neg, int_p, frac_p, exp_p, canonical))
}

fn int_class_bytes(nc: &NumClass<'_>) -> Option<(Vec<u8>, YamlNumStyle)> {
    match *nc {
        NumClass::DecInt(neg, body, _) => {
            let trimmed = trim_leading_zeros(body);
            let mut out = Vec::with_capacity(trimmed.len() + usize::from(neg));
            if neg && trimmed != b"0" {
                out.push(b'-');
            }
            out.extend_from_slice(trimmed);
            Some((out, YamlNumStyle::Decimal))
        }
        NumClass::RadixInt(d, base, st) => {
            if d.len() > MAX_RADIX_INT_DIGITS {
                return None;
            }
            let mut out = Vec::with_capacity(d.len() + 8);
            radix_to_decimal(d, base, &mut out).ok()?;
            Some((out, st))
        }
        _ => None,
    }
}

fn format_core_float(
    neg: bool,
    int_p: &[u8],
    frac_p: Option<&[u8]>,
    exp_p: Option<&[u8]>,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(int_p.len() + frac_p.map_or(0, <[u8]>::len) + 8);
    if neg {
        out.push(b'-');
    }
    out.extend_from_slice(if int_p.is_empty() {
        b"0"
    } else {
        trim_leading_zeros(int_p)
    });
    if let Some(frac) = frac_p {
        out.push(b'.');
        out.extend_from_slice(if frac.is_empty() { b"0" } else { frac });
    }
    if let Some(exp) = exp_p {
        out.extend_from_slice(exp);
    }
    out
}

pub(crate) fn resolve_yaml_scalar_with_schema<'a>(
    decoded: Cow<'a, [u8]>,
    style: YamlScalarStyle,
    resolved_tag: Option<&str>,
    schema: YamlSchema,
) -> Result<YamlScalarValue<'a>, EE> {
    if schema == YamlSchema::Failsafe {
        return Ok(YamlScalarValue::String(decoded));
    }
    let Some(tag) = resolved_tag else {
        return Ok(if style != YamlScalarStyle::Plain {
            YamlScalarValue::String(decoded)
        } else {
            classify_plain_for_schema(decoded, schema)
        });
    };
    match tag {
        "!" | "!!str" | "tag:yaml.org,2002:str" => Ok(YamlScalarValue::String(decoded)),
        "!!null" | "tag:yaml.org,2002:null" => match schema {
            YamlSchema::Json => (decoded.as_ref() == b"null")
                .then_some(YamlScalarValue::Null)
                .ok_or(EE::SyntaxError),
            YamlSchema::Core | YamlSchema::Yaml11 => (decoded.is_empty()
                || matches!(classify_core_keyword(&decoded), Some(YamlScalarValue::Null)))
            .then_some(YamlScalarValue::Null)
            .ok_or(EE::SyntaxError),
            YamlSchema::Failsafe => unreachable!(),
        },
        "!!bool" | "tag:yaml.org,2002:bool" => {
            let kw = match schema {
                YamlSchema::Json => match decoded.as_ref() {
                    b"true" => Some(YamlScalarValue::Bool(true)),
                    b"false" => Some(YamlScalarValue::Bool(false)),
                    _ => None,
                },
                YamlSchema::Core => classify_core_keyword(&decoded),
                YamlSchema::Yaml11 => classify_yaml11_keyword(&decoded),
                YamlSchema::Failsafe => unreachable!(),
            };
            match kw {
                Some(v @ YamlScalarValue::Bool(_)) => Ok(v),
                _ => Err(EE::SyntaxError),
            }
        }
        "!!int" | "tag:yaml.org,2002:int" => match schema {
            YamlSchema::Json => {
                if classify_json_int(&decoded) {
                    Ok(YamlScalarValue::Int(decoded, YamlNumStyle::Decimal))
                } else {
                    Err(EE::SyntaxError)
                }
            }
            YamlSchema::Core => classify_core_num(&decoded)
                .and_then(|nc| int_class_bytes(&nc))
                .map(|(b, st)| YamlScalarValue::Int(Cow::Owned(b), st))
                .ok_or(EE::SyntaxError),
            YamlSchema::Yaml11 => classify_yaml11_num(&decoded)
                .and_then(|v| matches!(v, YamlScalarValue::Int(_, _)).then_some(v))
                .ok_or(EE::SyntaxError),
            YamlSchema::Failsafe => unreachable!(),
        },
        "!!float" | "tag:yaml.org,2002:float" => match schema {
            YamlSchema::Json => {
                if classify_json_float(&decoded) {
                    Ok(YamlScalarValue::Float(decoded))
                } else if classify_json_int(&decoded) {
                    let mut d = decoded.into_owned();
                    d.extend_from_slice(b".0");
                    Ok(YamlScalarValue::Float(Cow::Owned(d)))
                } else {
                    Err(EE::SyntaxError)
                }
            }
            YamlSchema::Core => match classify_core_num(&decoded) {
                Some(NumClass::NonFinite(f)) => Ok(YamlScalarValue::NonFinite(f)),
                Some(NumClass::Float(neg, int_p, frac_p, exp_p, _)) => Ok(YamlScalarValue::Float(
                    Cow::Owned(format_core_float(neg, int_p, frac_p, exp_p)),
                )),
                Some(other) => {
                    let (mut d, _) = int_class_bytes(&other).ok_or(EE::SyntaxError)?;
                    d.extend_from_slice(b".0");
                    Ok(YamlScalarValue::Float(Cow::Owned(d)))
                }
                None => Err(EE::SyntaxError),
            },
            YamlSchema::Yaml11 => match classify_yaml11_num(&decoded) {
                Some(v @ (YamlScalarValue::Float(_) | YamlScalarValue::NonFinite(_))) => Ok(v),
                Some(YamlScalarValue::Int(d, _)) => {
                    let mut out = d.into_owned();
                    out.extend_from_slice(b".0");
                    Ok(YamlScalarValue::Float(Cow::Owned(out)))
                }
                _ => Err(EE::SyntaxError),
            },
            YamlSchema::Failsafe => unreachable!(),
        },
        "!!binary" | "tag:yaml.org,2002:binary" => {
            crate::model::write::decode_base64_bytes(&decoded, true)
                .map(YamlScalarValue::Bytes)
                .ok_or(EE::SyntaxError)
        }
        _ => Ok(YamlScalarValue::String(decoded)),
    }
}

#[inline]
fn classify_json_int(s: &[u8]) -> bool {
    !s.starts_with(b"+")
        && matches!(
            classify_core_num(s),
            Some(NumClass::DecInt(_, body, _)) if body.len() == 1 || body[0] != b'0'
        )
}

#[inline]
fn classify_json_float(s: &[u8]) -> bool {
    matches!(
        classify_core_num(s),
        Some(NumClass::Float(_, _, _, _, true))
    )
}

#[inline]
fn classify_yaml11_keyword(s: &[u8]) -> Option<YamlScalarValue<'static>> {
    match s {
        b"~" | b"null" | b"Null" | b"NULL" => Some(YamlScalarValue::Null),
        b"y" | b"Y" | b"yes" | b"Yes" | b"YES" | b"true" | b"True" | b"TRUE" | b"on" | b"On"
        | b"ON" => Some(YamlScalarValue::Bool(true)),
        b"n" | b"N" | b"no" | b"No" | b"NO" | b"false" | b"False" | b"FALSE" | b"off" | b"Off"
        | b"OFF" => Some(YamlScalarValue::Bool(false)),
        _ => None,
    }
}

fn classify_yaml11_num(s: &[u8]) -> Option<YamlScalarValue<'static>> {
    if let Some(NumClass::NonFinite(f)) = classify_core_num(s) {
        return Some(YamlScalarValue::NonFinite(f));
    }
    let (neg, body) = match *s.first()? {
        b'-' => (true, &s[1..]),
        b'+' => (false, &s[1..]),
        _ => (false, s),
    };
    if body.is_empty() || !matches!(body[0], b'0'..=b'9' | b'.') {
        return None;
    }
    let mut clean = Vec::with_capacity(body.len() + usize::from(neg));
    if let Some((raw, base, st)) = body
        .strip_prefix(b"0b")
        .map(|d| (d, 2u32, YamlNumStyle::Decimal))
        .or_else(|| body.strip_prefix(b"0x").map(|d| (d, 16, YamlNumStyle::Hex)))
        .or_else(|| {
            (body.len() > 1
                && body[0] == b'0'
                && body[1..]
                    .iter()
                    .all(|&b| b == b'_' || matches!(b, b'0'..=b'7')))
            .then_some((&body[1..], 8, YamlNumStyle::Octal))
        })
    {
        let valid_digit = |b: u8| match base {
            2 => matches!(b, b'0' | b'1'),
            8 => matches!(b, b'0'..=b'7'),
            _ => b.is_ascii_hexdigit(),
        };
        if raw.is_empty() || !raw.iter().all(|&b| b == b'_' || valid_digit(b)) {
            return None;
        }
        clean.extend(raw.iter().copied().filter(|&b| b != b'_'));
        let trimmed = trim_leading_zeros(&clean);
        if clean.is_empty() || trimmed.len() > MAX_RADIX_INT_DIGITS {
            return None;
        }
        let mut dec = Vec::with_capacity(trimmed.len() + 8);
        if neg && trimmed != b"0" {
            dec.push(b'-');
        }
        radix_to_decimal(trimmed, base, &mut dec).ok()?;
        return Some(YamlScalarValue::Int(Cow::Owned(dec), st));
    }
    let e_pos = body.iter().position(|&b| matches!(b, b'e' | b'E'));
    let mantissa = e_pos.map_or(body, |p| &body[..p]);
    if neg {
        clean.push(b'-');
    }
    clean.extend(mantissa.iter().copied().filter(|&b| b != b'_'));
    if let Some(p) = e_pos {
        clean.extend_from_slice(&body[p..]);
    }
    match classify_core_num(&clean)? {
        NumClass::DecInt(n, digits, _) => {
            if body.len() > 1 && body[0] == b'0' {
                return None;
            }
            let (out, st) = int_class_bytes(&NumClass::DecInt(n, digits, false))?;
            Some(YamlScalarValue::Int(Cow::Owned(out), st))
        }
        NumClass::Float(n, ip, fp, ep, _) => Some(YamlScalarValue::Float(Cow::Owned(
            format_core_float(n, ip, fp, ep),
        ))),
        _ => None,
    }
}

#[inline]
pub(crate) fn classify_plain_for_schema<'a>(
    decoded: Cow<'a, [u8]>,
    schema: YamlSchema,
) -> YamlScalarValue<'a> {
    match schema {
        YamlSchema::Core => classify_core_plain(decoded),
        YamlSchema::Failsafe => YamlScalarValue::String(decoded),
        YamlSchema::Json => {
            let s = decoded.as_ref();
            match s {
                b"null" => YamlScalarValue::Null,
                b"true" => YamlScalarValue::Bool(true),
                b"false" => YamlScalarValue::Bool(false),
                _ if classify_json_int(s) => YamlScalarValue::Int(decoded, YamlNumStyle::Decimal),
                _ if classify_json_float(s) => YamlScalarValue::Float(decoded),
                _ => YamlScalarValue::String(decoded),
            }
        }
        YamlSchema::Yaml11 => {
            let s = decoded.as_ref();
            if s.is_empty() {
                return YamlScalarValue::Null;
            }
            if let Some(kw) = classify_yaml11_keyword(s) {
                return kw;
            }
            classify_yaml11_num(s).unwrap_or(YamlScalarValue::String(decoded))
        }
    }
}

#[inline(always)]
fn classify_core_keyword(s: &[u8]) -> Option<YamlScalarValue<'static>> {
    match s.len() {
        1 => (s[0] == b'~').then_some(YamlScalarValue::Null),
        4 => match s {
            b"true" | b"True" | b"TRUE" => Some(YamlScalarValue::Bool(true)),
            b"null" | b"Null" | b"NULL" => Some(YamlScalarValue::Null),
            _ => None,
        },
        5 => matches!(s, b"false" | b"False" | b"FALSE").then_some(YamlScalarValue::Bool(false)),
        _ => None,
    }
}

#[inline]
#[must_use]
pub(crate) fn classify_plain_token_kind_fast(raw: &[u8]) -> TK {
    let Some(&first) = raw.first() else {
        return TK::NULL;
    };
    if let Some(kw) = classify_core_keyword(raw) {
        return if matches!(kw, YamlScalarValue::Null) {
            TK::NULL
        } else {
            TK::BOOL
        };
    }
    if matches!(first, b'0'..=b'9' | b'+' | b'-' | b'.')
        && !has_nl_byte(raw)
        && classify_core_num(raw).is_some()
    {
        return TK::NUMBER;
    }
    TK::SCALAR
}

#[inline(always)]
pub(crate) fn classify_core_plain<'a>(decoded: Cow<'a, [u8]>) -> YamlScalarValue<'a> {
    let s = decoded.as_ref();
    let Some(&first) = s.first() else {
        return YamlScalarValue::Null;
    };
    if first.is_ascii_digit() {
        if (s.len() == 1 || first != b'0') && s[1..].iter().all(u8::is_ascii_digit) {
            return YamlScalarValue::Int(decoded, YamlNumStyle::Decimal);
        }
    } else if !matches!(
        first,
        b'~' | b'n' | b'N' | b't' | b'T' | b'f' | b'F' | b'+' | b'-' | b'.'
    ) {
        return YamlScalarValue::String(decoded);
    } else if let Some(kw) = classify_core_keyword(s) {
        return kw;
    } else if !matches!(first, b'+' | b'-' | b'.') {
        return YamlScalarValue::String(decoded);
    }
    match classify_core_num(s) {
        Some(NumClass::NonFinite(f)) => YamlScalarValue::NonFinite(f),
        Some(NumClass::DecInt(_, _, true)) => YamlScalarValue::Int(decoded, YamlNumStyle::Decimal),
        Some(NumClass::Float(_, _, _, _, true)) => YamlScalarValue::Float(decoded),
        Some(NumClass::Float(neg, int_p, frac_p, exp_p, false)) => {
            YamlScalarValue::Float(Cow::Owned(format_core_float(neg, int_p, frac_p, exp_p)))
        }
        Some(other) => {
            let (b, st) = int_class_bytes(&other).unwrap();
            YamlScalarValue::Int(Cow::Owned(b), st)
        }
        None => YamlScalarValue::String(decoded),
    }
}

#[inline]
fn trim_leading_zeros(b: &[u8]) -> &[u8] {
    b.iter().position(|&c| c != b'0').map_or(b"0", |p| &b[p..])
}

fn is_yaml11_num(s: &[u8]) -> bool {
    if matches!(classify_core_num(s), Some(NumClass::NonFinite(_))) {
        return true;
    }
    let Some(&first) = s.first() else {
        return false;
    };
    let body = if matches!(first, b'-' | b'+') {
        &s[1..]
    } else {
        s
    };
    if body.is_empty() || !matches!(body[0], b'0'..=b'9' | b'.') {
        return false;
    }
    if let Some((raw, base)) = body
        .strip_prefix(b"0b")
        .map(|d| (d, 2u32))
        .or_else(|| body.strip_prefix(b"0x").map(|d| (d, 16u32)))
        .or_else(|| {
            (body.len() > 1
                && body[0] == b'0'
                && body[1..]
                    .iter()
                    .all(|&b| b == b'_' || matches!(b, b'0'..=b'7')))
            .then_some((&body[1..], 8u32))
        })
    {
        if raw.is_empty() {
            return false;
        }
        let mut nonzero_digits = 0usize;
        let mut any_digit = false;
        for &b in raw {
            if b == b'_' {
                continue;
            }
            let valid = match base {
                2 => matches!(b, b'0' | b'1'),
                8 => matches!(b, b'0'..=b'7'),
                _ => b.is_ascii_hexdigit(),
            };
            if !valid {
                return false;
            }
            any_digit = true;
            if nonzero_digits > 0 || b != b'0' {
                nonzero_digits += 1;
            }
        }
        return any_digit && nonzero_digits.max(1) <= MAX_RADIX_INT_DIGITS;
    }
    // Decimal integer or float (with optional underscores in mantissa only).
    let e_pos = body.iter().position(|&b| matches!(b, b'e' | b'E'));
    let mantissa = e_pos.map_or(body, |p| &body[..p]);
    let mut stack = [0u8; 128];
    let mut heap;
    let clean: &[u8] = if !mantissa.contains(&b'_') {
        body
    } else {
        let len = body.len() - mantissa.iter().filter(|&&b| b == b'_').count();
        let buf: &mut [u8] = if len <= stack.len() {
            &mut stack[..len]
        } else {
            heap = alloc::vec![0; len];
            &mut heap[..]
        };
        let mut k = 0usize;
        for &b in mantissa {
            if b != b'_' {
                buf[k] = b;
                k += 1;
            }
        }
        if let Some(p) = e_pos {
            buf[k..k + body.len() - p].copy_from_slice(&body[p..]);
        }
        buf
    };
    match classify_core_num(clean) {
        Some(NumClass::DecInt(..)) => !(body.len() > 1 && body[0] == b'0'),
        Some(NumClass::Float(..)) => true,
        _ => false,
    }
}

fn canonical_float_key(raw: &[u8]) -> Vec<u8> {
    let Some((neg, sig, exp)) = canonical_decimal(raw) else {
        return raw.to_vec();
    };
    if sig.is_empty() {
        return b"0.0".to_vec();
    }
    let mut out = Vec::with_capacity(sig.len() + 16);
    if neg {
        out.push(b'-');
    }
    out.extend_from_slice(&sig);
    out.push(b'e');
    let mut ebuf = [0u8; 40];
    let mut pos = ebuf.len();
    let mut mag = exp.unsigned_abs();
    if mag == 0 {
        pos -= 1;
        ebuf[pos] = b'0';
    } else {
        while mag > 0 {
            pos -= 1;
            ebuf[pos] = b'0' + (mag % 10) as u8;
            mag /= 10;
        }
        if exp < 0 {
            pos -= 1;
            ebuf[pos] = b'-';
        }
    }
    out.extend_from_slice(&ebuf[pos..]);
    out
}

/// Returns `true` if `s` must be quoted when emitted as a YAML scalar under `policy`.
#[must_use]
pub fn needs_quoting(s: &str, flow: bool, is_key: bool, policy: QuotingPolicy) -> bool {
    needs_quoting_for_schema(s, flow, is_key, policy, YamlSchema::Core)
}

/// Returns `true` if `s` must be quoted when emitted as a YAML scalar under `schema` and `policy`.
#[must_use]
pub(crate) fn needs_quoting_for_schema(
    s: &str,
    flow: bool,
    is_key: bool,
    policy: QuotingPolicy,
    schema: YamlSchema,
) -> bool {
    let b = s.as_bytes();
    let sep_at = |idx: usize| {
        b.get(idx)
            .is_none_or(|&c| is_hws(c) || (flow && is_flow_indicator(c)))
    };
    if b.is_empty()
        || (is_key && (b.len() > 1024 || b == b"<<"))
        || b" \t,[]{}#&*!|>'\"%@`".contains(&b[0])
        || matches!(b[b.len() - 1], b' ' | b'\t' | b':')
        || (matches!(b[0], b'-' | b'?' | b':') && sep_at(1))
        || ((b.starts_with(b"---") || b.starts_with(b"...")) && b.get(3).is_none_or(|&c| is_hws(c)))
    {
        return true;
    }
    let mut non_ascii = false;
    for (i, &c) in b.iter().enumerate() {
        if c < 0x20
            || c == 0x7F
            || (flow && is_flow_indicator(c))
            || (c == b':' && sep_at(i + 1))
            || (c == b'#' && i > 0 && is_hws(b[i - 1]))
        {
            return true;
        }
        non_ascii |= c >= 0x80;
    }
    if non_ascii && s.chars().any(|ch| !is_yaml_printable_char(ch)) {
        return true;
    }
    const Y11_TRAPS: &[&str] = &[
        "y", "n", "yes", "no", "on", "off", "true", "false", "null", "=", "<<",
    ];
    let is_y11_trap = || {
        (b.len() <= 5 && Y11_TRAPS.iter().any(|t| s.eq_ignore_ascii_case(t)))
            || is_yaml11_num(b)
            || looks_sexagesimal(b)
            || looks_iso_timestamp(b)
    };
    match schema {
        YamlSchema::Failsafe => false,
        YamlSchema::Json => !matches!(
            classify_plain_for_schema(Cow::Borrowed(b), YamlSchema::Json),
            YamlScalarValue::String(_)
        ),
        YamlSchema::Core => {
            !matches!(
                classify_core_plain(Cow::Borrowed(b)),
                YamlScalarValue::String(_)
            ) || (policy == QuotingPolicy::Yaml11Safe && is_y11_trap())
        }
        YamlSchema::Yaml11 => {
            !matches!(
                classify_core_plain(Cow::Borrowed(b)),
                YamlScalarValue::String(_)
            ) || is_y11_trap()
        }
    }
}

fn looks_sexagesimal(b: &[u8]) -> bool {
    let body = b
        .strip_prefix(b"+")
        .or_else(|| b.strip_prefix(b"-"))
        .unwrap_or(b);
    let mut i = body
        .iter()
        .take_while(|&&c| c.is_ascii_digit() || c == b'_')
        .count();
    if i == 0 || body[0] == b'_' || body.get(i) != Some(&b':') {
        return false;
    }
    while body.get(i) == Some(&b':') {
        let n = body[i + 1..body.len().min(i + 3)]
            .iter()
            .take_while(|c| c.is_ascii_digit())
            .count();
        if n == 0 {
            return false;
        }
        i += 1 + n;
    }
    if body.get(i) == Some(&b'.') {
        i += 1 + body[i + 1..]
            .iter()
            .take_while(|&&c| c.is_ascii_digit() || c == b'_')
            .count();
    }
    i == body.len()
}

fn looks_iso_timestamp(b: &[u8]) -> bool {
    let digits = |s: &[u8]| s.iter().take_while(|c| c.is_ascii_digit()).count();
    if b.len() < 8 || b[4] != b'-' || digits(&b[..4]) != 4 {
        return false;
    }
    let rest = &b[5..];
    let m = digits(rest);
    if !(1..=2).contains(&m) || rest.get(m) != Some(&b'-') {
        return false;
    }
    let d_part = &rest[m + 1..];
    let d = digits(d_part);
    (1..=2).contains(&d) && (d == d_part.len() || matches!(d_part[d], b'T' | b't' | b' '))
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct ScalarFmtCtx<'a> {
    pub flow: bool,
    pub policy: QuotingPolicy,
    pub block_indent: usize,
    pub indent_step: usize,
    pub nl: &'a [u8],
}

/// Formats a UTF-8 string as a YAML scalar token `(TokenKind, token_flags, bytes)`.
#[cfg(feature = "cst")]
#[must_use]
pub fn format_yaml_string(
    s: &str,
    preferred: Option<YamlScalarStyle>,
    flow: bool,
    is_key: bool,
    policy: QuotingPolicy,
    block_indent: usize,
    nl: &[u8],
) -> (TK, u8, Vec<u8>) {
    let ctx = ScalarFmtCtx {
        flow,
        policy,
        block_indent,
        indent_step: 2,
        nl,
    };
    format_yaml_string_ctx(s, preferred, is_key, ctx)
}

#[must_use]
pub(crate) fn format_yaml_string_ctx(
    s: &str,
    preferred: Option<YamlScalarStyle>,
    is_key: bool,
    ctx: ScalarFmtCtx<'_>,
) -> (TK, u8, Vec<u8>) {
    let mut out = Vec::with_capacity(s.len() + 2);
    let (tk, flags) = format_yaml_string_ctx_into(s, preferred, is_key, ctx, &mut out);
    (tk, flags, out)
}

pub(crate) fn format_yaml_string_ctx_into(
    s: &str,
    preferred: Option<YamlScalarStyle>,
    is_key: bool,
    ctx: ScalarFmtCtx<'_>,
    out: &mut Vec<u8>,
) -> (TK, u8) {
    if !ctx.flow
        && !is_key
        && matches!(
            preferred,
            Some(YamlScalarStyle::Literal | YamlScalarStyle::Folded)
        )
        && !s.contains('\r')
        && s.chars()
            .all(|c| matches!(c, '\n' | '\t') || is_yaml_printable_char(c))
        && format_literal_block_scalar_into(s, ctx.block_indent, ctx.indent_step, ctx.nl, out)
    {
        return (TK::SCALAR, TF::BLOCK_SCALAR);
    }
    let needs_q = needs_quoting(s, ctx.flow, is_key, ctx.policy);
    let has_ctrl = s
        .chars()
        .any(|c| matches!(c, '\n' | '\r' | '\t') || !is_yaml_printable_char(c));
    if !has_ctrl
        && (matches!(preferred, Some(YamlScalarStyle::Single))
            || (!matches!(preferred, Some(YamlScalarStyle::Double))
                && needs_q
                && s.contains('"')
                && !s.contains('\'')))
    {
        format_single_quoted_into(s, out);
        return (TK::STRING, TF::SINGLE_QUOTED);
    }
    if !matches!(preferred, Some(YamlScalarStyle::Double)) && !needs_q {
        out.extend_from_slice(s.as_bytes());
        return (TK::SCALAR, 0);
    }
    format_double_quoted_into(s, false, out);
    (TK::STRING, TF::DOUBLE_QUOTED)
}

#[must_use]
fn is_valid_yaml_uri(bytes: &[u8], tag_char_only: bool) -> bool {
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'%' {
            if !bytes.get(i + 1).is_some_and(u8::is_ascii_hexdigit)
                || !bytes.get(i + 2).is_some_and(u8::is_ascii_hexdigit)
            {
                return false;
            }
            i += 3;
        } else if !matches!(b, 0x21..=0x7E)
            || matches!(
                b,
                b'<' | b'>' | b'"' | b'\\' | b'`' | b'^' | b'|' | b'{' | b'}'
            )
            || (tag_char_only && matches!(b, b'!' | b',' | b'[' | b']'))
        {
            return false;
        } else {
            i += 1;
        }
    }
    !bytes.is_empty()
}

#[must_use]
pub(crate) fn is_valid_yaml_tag(raw: &[u8]) -> bool {
    if raw == b"!" {
        return true;
    }
    let Some(rest) = raw.strip_prefix(b"!") else {
        return is_valid_yaml_uri(raw, true);
    };
    if let Some(inner) = rest.strip_prefix(b"<").and_then(|s| s.strip_suffix(b">")) {
        return is_valid_yaml_uri(inner, false);
    }
    let suffix = if let Some(suf) = rest.strip_prefix(b"!") {
        suf
    } else if let Some(bang) = rest.iter().position(|&b| b == b'!') {
        let h = &rest[..bang];
        if h.is_empty() || !h.iter().all(|&b| b.is_ascii_alphanumeric() || b == b'-') {
            return false;
        }
        &rest[bang + 1..]
    } else {
        rest
    };
    is_valid_yaml_uri(suffix, true)
}

fn format_single_quoted_into(s: &str, out: &mut Vec<u8>) {
    out.reserve(s.len() + 2);
    out.push(b'\'');
    for &b in s.as_bytes() {
        if b == b'\'' {
            out.extend_from_slice(b"''");
        } else {
            out.push(b);
        }
    }
    out.push(b'\'');
}

#[must_use]
pub(crate) fn format_double_quoted(s: &str, ascii: bool) -> Vec<u8> {
    let mut out = Vec::with_capacity(s.len() + 2);
    format_double_quoted_into(s, ascii, &mut out);
    out
}

pub(crate) fn format_double_quoted_into(s: &str, ascii: bool, out: &mut Vec<u8>) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut cbuf = [0u8; 4];
    out.reserve(s.len() + 2);
    out.push(b'"');
    for ch in s.chars() {
        if let Some(&(esc, _)) = DQ_ESCAPES.iter().find(|&&(_, c)| c == ch) {
            out.extend_from_slice(&[b'\\', esc]);
        } else if !is_yaml_printable_char(ch) || (ascii && !ch.is_ascii()) {
            let cp = ch as u32;
            let (pfx, digits) = if cp <= 0xFF {
                (b'x', 2)
            } else if cp <= 0xFFFF {
                (b'u', 4)
            } else {
                (b'U', 8)
            };
            out.extend_from_slice(&[b'\\', pfx]);
            for sh in (0..digits).rev() {
                out.push(HEX[((cp >> (sh * 4)) & 0xF) as usize]);
            }
        } else {
            out.extend_from_slice(ch.encode_utf8(&mut cbuf).as_bytes());
        }
    }
    out.push(b'"');
}

fn format_literal_block_scalar_into(
    s: &str,
    content_indent: usize,
    indent_step: usize,
    nl: &[u8],
    out: &mut Vec<u8>,
) -> bool {
    let start = out.len();
    out.reserve(s.len() + 16);
    out.push(b'|');
    if s.is_empty() {
        out.push(b'-');
        out.extend_from_slice(nl);
        return true;
    }
    if s.bytes().all(|b| b == b'\n') {
        out.push(b'+');
        for _ in 0..=s.len() {
            out.extend_from_slice(nl);
        }
        return true;
    }
    if content_indent == 0 {
        if s.split('\n').any(|l| {
            let b = l.as_bytes();
            (b.starts_with(b"---") || b.starts_with(b"..."))
                && b.get(3).is_none_or(|&c| c == b' ' || c == b'\t')
        }) || s
            .split('\n')
            .find(|l| !l.is_empty())
            .is_some_and(|l| l.starts_with([' ', '#']))
        {
            out.truncate(start);
            return false;
        }
    } else if s
        .split('\n')
        .find(|l| !l.is_empty())
        .is_some_and(|l| l.starts_with(' '))
    {
        if !(1..=9).contains(&indent_step) {
            out.truncate(start);
            return false;
        }
        out.push(b'0' + indent_step as u8);
    }
    let body = match s.strip_suffix('\n') {
        Some(stripped) => {
            if stripped.ends_with('\n') {
                out.push(b'+');
            }
            stripped
        }
        None => {
            out.push(b'-');
            s
        }
    };
    out.extend_from_slice(nl);
    for line in body.split('\n') {
        if !line.is_empty() {
            out.resize(out.len() + content_indent, b' ');
            out.extend_from_slice(line.as_bytes());
        }
        out.extend_from_slice(nl);
    }
    true
}

/// Formats a YAML 1.2 float into `buf` (`.nan`, `.inf`, `-.inf`, or decimal with `.0` suffix
/// when no `.`/`e`/`E` is present).
pub(crate) fn write_yaml_f64_bytes(v: f64, buf: &mut Vec<u8>) {
    if !v.is_finite() {
        buf.extend_from_slice(if v.is_nan() {
            b".nan"
        } else if v.is_sign_negative() {
            b"-.inf"
        } else {
            b".inf"
        });
        return;
    }
    let start = buf.len();
    crate::model::write::write_f64_display_bytes(v, buf);
    if !buf[start..]
        .iter()
        .any(|&b| matches!(b, b'.' | b'e' | b'E'))
    {
        buf.extend_from_slice(b".0");
    }
}

/// Returns `true` when `s` is a valid non-empty YAML 1.2 anchor name.
#[inline]
pub(crate) fn is_valid_yaml_anchor_str(s: &str) -> bool {
    !s.is_empty() && s.chars().all(is_yaml_anchor_char)
}

/// Returns `true` when `s` contains only YAML 1.2 comment-safe printable characters
/// (rejecting C0/C1 controls other than `\t`/`\n`/`\r`, `U+2028`/`U+2029`, and BOM/noncharacters).
#[inline]
pub(crate) fn is_valid_yaml_comment_str(s: &str) -> bool {
    !s.chars().any(|c| {
        ((c as u32) < 0x20 && !matches!(c, '\t' | '\n' | '\r'))
            || matches!(
                c,
                '\x7F'
                    ..='\u{009F}' | '\u{2028}' | '\u{2029}' | '\u{FEFF}' | '\u{FFFE}' | '\u{FFFF}'
            )
    })
}

fn fold_break_at(raw: &[u8], i: &mut usize, out: &mut Vec<u8>, min_trim: usize) {
    while out.len() > min_trim && out.last().is_some_and(|&b| is_hws(b)) {
        out.pop();
    }
    let mut breaks = 0usize;
    while *i < raw.len() {
        match raw[*i] {
            b'\r' | b'\n' => {
                *i += eol_len(raw, *i);
                breaks += 1;
            }
            b' ' | b'\t' => *i += 1,
            _ => break,
        }
    }
    if breaks == 1 {
        out.push(b' ');
    } else {
        out.resize(out.len() + breaks - 1, b'\n');
    }
}

fn parse_hex_exact(src: &[u8], start: usize, digits: usize) -> Result<u32, EE> {
    let mut acc = 0u32;
    for &b in src.get(start..start + digits).ok_or(EE::SyntaxError)? {
        let nib = hex_nibble(b);
        if nib >= 16 {
            return Err(EE::SyntaxError);
        }
        acc = (acc << 4) | u32::from(nib);
    }
    Ok(acc)
}

#[inline]
fn is_yaml_printable_char(ch: char) -> bool {
    let cp = ch as u32;
    (0x20..=0x7E).contains(&cp)
        || ((0xA1..=0xD7FF).contains(&cp) && !matches!(cp, 0x2028 | 0x2029))
        || ((0xE000..=0xFFFD).contains(&cp) && cp != 0xFEFF)
        || (0x1_0000..=0x10_FFFF).contains(&cp)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn double_quoted_escaped_newline_with_empty_lines() {
        assert_eq!(decode_double_quoted(b"\"a\\\nb\"").unwrap(), b"ab");
        assert_eq!(decode_double_quoted(b"\"a\\\n\nb\"").unwrap(), b"a\nb");
        assert_eq!(decode_double_quoted(b"\"a\\\n\n\nb\"").unwrap(), b"a\n\nb");
        assert_eq!(decode_double_quoted(b"\"a\\\n  \n  b\"").unwrap(), b"a\nb");
        assert_eq!(decode_double_quoted(b"\"a\\\r\n\r\nb\"").unwrap(), b"a\nb");
    }

    #[test]
    fn standalone_block_scalar_rejects_overindented_leading_empty_line() {
        assert!(decode_block_scalar(b"|\n  \n x\n", 0).is_err());
        assert!(decode_block_scalar(b"|\n \n  x\n", 0).is_ok());
    }

    #[test]
    fn yaml11_safe_quotes_leading_zero_underscore_floats() {
        for s in ["0_0.5", "0_.5", "0_e1", "+0_0.5", "-0_.5"] {
            assert!(
                needs_quoting(s, false, false, QuotingPolicy::Yaml11Safe),
                "{s:?} must be quoted under Yaml11Safe"
            );
        }
        assert!(
            !needs_quoting("0_8", false, false, QuotingPolicy::Yaml11Safe),
            "leading-zero non-octal integer 0_8 is not a YAML 1.1 number"
        );
    }
}
