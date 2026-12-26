//! Zero-per-tag-allocation byte-span XML 1.0 pull scanner and tag/entity helpers shared by
//! sibling XML-container formats (such as `formats::sheet` for OOXML and ODF).

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::vec::Vec;

pub(crate) use super::cst::is_xml_ws;
use super::cst::parse::skip_ws;

const MAX_XML_ATTRS_PER_TAG: usize = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum XmlScanError {
    Invalid(&'static str),
    LimitExceeded(&'static str),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct XmlAttr<'a> {
    pub name: &'a str,
    pub raw_value: &'a str,
    pub val_start: usize,
    pub val_end: usize,
}

impl<'a> XmlAttr<'a> {
    #[inline]
    #[must_use]
    pub fn local_name(&self) -> &'a str {
        xml_local_name(self.name)
    }

    pub fn decode(&self) -> Result<String, XmlScanError> {
        let mut s = String::new();
        unescape_xml_append(self.raw_value, &mut s)?;
        Ok(s)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum XmlEvent<'a, 'b> {
    Start {
        name: &'a str,
        attrs: &'b [XmlAttr<'a>],
        self_closing: bool,
        start: usize,
        end: usize,
    },
    End {
        name: &'a str,
        start: usize,
        end: usize,
    },
    Text {
        raw: &'a str,
        is_cdata: bool,
    },
}

/// Streaming byte-span-preserving XML 1.0 pull scanner with nesting-depth and DTD protection.
pub(crate) struct XmlScanner<'a> {
    src: &'a str,
    pos: usize,
}

impl<'a> XmlScanner<'a> {
    #[inline]
    pub fn scan_filtered<E: From<XmlScanError>>(
        raw: &'a [u8],
        max_depth: usize,
        want_attrs: impl FnMut(&'a str) -> bool,
        on_ev: impl FnMut(XmlEvent<'a, '_>, usize) -> Result<(), E>,
    ) -> Result<(), E> {
        Self::scan_inner(raw, max_depth, true, want_attrs, on_ev).map(|_| ())
    }

    #[inline]
    fn scan_inner<E: From<XmlScanError>>(
        raw: &'a [u8],
        max_depth: usize,
        require_closed_eof: bool,
        mut want_attrs: impl FnMut(&'a str) -> bool,
        mut on_ev: impl FnMut(XmlEvent<'a, '_>, usize) -> Result<(), E>,
    ) -> Result<usize, E> {
        let inv = |m| E::from(XmlScanError::Invalid(m));
        let lim = |m| E::from(XmlScanError::LimitExceeded(m));
        let src = core::str::from_utf8(raw).map_err(|_| inv("XML payload is not valid UTF-8"))?;
        let (bytes, max_depth) = (src.as_bytes(), max_depth.max(1));
        let mut sc = Self {
            src,
            pos: usize::from(src.starts_with('\u{FEFF}')) * 3,
        };
        let (mut open_tags, mut attrs) = (Vec::<&'a str>::with_capacity(16), Vec::new());

        while sc.pos < bytes.len() {
            if bytes[sc.pos] != b'<' {
                let start = sc.pos;
                sc.pos = memchr::memchr(b'<', &bytes[sc.pos..]).map_or(bytes.len(), |r| sc.pos + r);
                on_ev(
                    XmlEvent::Text {
                        raw: &src[start..sc.pos],
                        is_cdata: false,
                    },
                    open_tags.len(),
                )?;
                continue;
            }
            let (tag_start, rest) = (sc.pos, &bytes[sc.pos..]);
            if rest.starts_with(b"<!--") {
                sc.skip_delim(4, b"-->", "unterminated XML comment")?;
            } else if rest.starts_with(b"<![CDATA[") {
                let ts = sc.pos + 9;
                let rel = find_bytes(&rest[9..], b"]]>")
                    .ok_or_else(|| inv("unterminated CDATA section"))?;
                sc.pos = ts + rel + 3;
                on_ev(
                    XmlEvent::Text {
                        raw: &src[ts..ts + rel],
                        is_cdata: true,
                    },
                    open_tags.len(),
                )?;
            } else if rest.starts_with(b"<?") {
                sc.skip_delim(2, b"?>", "unterminated XML PI")?;
            } else if rest.starts_with(b"<!DOCTYPE") || rest.starts_with(b"<!doctype") {
                sc.skip_doctype()?;
            } else if rest.starts_with(b"</") {
                sc.pos += 2;
                let name = sc.read_name()?;
                skip_ws(bytes, &mut sc.pos);
                if bytes.get(sc.pos) != Some(&b'>') {
                    return Err(inv("expected '>' in closing tag"));
                }
                sc.pos += 1;
                if open_tags.pop() != Some(name) {
                    return Err(inv("mismatched XML closing tag"));
                }
                on_ev(
                    XmlEvent::End {
                        name,
                        start: tag_start,
                        end: sc.pos,
                    },
                    open_tags.len(),
                )?;
            } else {
                sc.pos += 1;
                let (name, mut attr_count) = (sc.read_name()?, 0usize);
                let collect = want_attrs(name);
                attrs.clear();
                let self_closing = loop {
                    let ws_start = sc.pos;
                    skip_ws(bytes, &mut sc.pos);
                    match bytes.get(sc.pos) {
                        None => return Err(inv("unterminated start tag")),
                        Some(&b'>') => {
                            sc.pos += 1;
                            break false;
                        }
                        Some(&b'/') if bytes.get(sc.pos + 1) == Some(&b'>') => {
                            sc.pos += 2;
                            break true;
                        }
                        Some(&b'/') => return Err(inv("expected '/>' in empty tag")),
                        _ => {
                            if attr_count > 0 && sc.pos == ws_start {
                                return Err(inv("expected whitespace before attribute"));
                            }
                            if attr_count >= MAX_XML_ATTRS_PER_TAG {
                                return Err(lim("XML start tag attribute count exceeded"));
                            }
                            attr_count += 1;
                            let attr = sc.read_attr()?;
                            if collect {
                                attrs.push(attr);
                            }
                        }
                    }
                };
                if !self_closing {
                    if open_tags.len() >= max_depth {
                        return Err(lim("XML nesting depth exceeded"));
                    }
                    open_tags.push(name);
                }
                on_ev(
                    XmlEvent::Start {
                        name,
                        attrs: &attrs,
                        self_closing,
                        start: tag_start,
                        end: sc.pos,
                    },
                    open_tags.len(),
                )?;
            }
        }
        if require_closed_eof && !open_tags.is_empty() {
            return Err(inv("unclosed XML element at EOF"));
        }
        Ok(open_tags.len())
    }

    fn skip_doctype(&mut self) -> Result<(), XmlScanError> {
        let (bytes, mut quote) = (self.src.as_bytes(), 0u8);
        self.pos += 9;
        while let Some(&b) = bytes.get(self.pos) {
            self.pos += 1;
            match b {
                _ if quote != 0 => quote = if b == quote { 0 } else { quote },
                b'"' | b'\'' => quote = b,
                b'[' => {
                    return Err(XmlScanError::Invalid(
                        "XML DOCTYPE internal subset forbidden",
                    ));
                }
                b'>' => return Ok(()),
                _ => {}
            }
        }
        Err(XmlScanError::Invalid("unterminated XML DOCTYPE"))
    }

    #[inline]
    fn read_attr(&mut self) -> Result<XmlAttr<'a>, XmlScanError> {
        let bytes = self.src.as_bytes();
        let name = self.read_name()?;
        skip_ws(bytes, &mut self.pos);
        if bytes.get(self.pos) != Some(&b'=') {
            return Err(XmlScanError::Invalid("expected '=' after attribute name"));
        }
        self.pos += 1;
        skip_ws(bytes, &mut self.pos);
        let Some(&q @ (b'"' | b'\'')) = bytes.get(self.pos) else {
            return Err(XmlScanError::Invalid("attribute value must be quoted"));
        };
        let val_start = self.pos + 1;
        let val_end = val_start
            + memchr::memchr(q, &bytes[val_start..])
                .ok_or(XmlScanError::Invalid("unterminated attribute value"))?;
        self.pos = val_end + 1;
        Ok(XmlAttr {
            name,
            raw_value: &self.src[val_start..val_end],
            val_start,
            val_end,
        })
    }

    fn skip_delim(
        &mut self,
        pfx: usize,
        pat: &[u8],
        err: &'static str,
    ) -> Result<(), XmlScanError> {
        let rel = find_bytes(&self.src.as_bytes()[self.pos + pfx..], pat)
            .ok_or(XmlScanError::Invalid(err))?;
        self.pos += pfx + rel + pat.len();
        Ok(())
    }

    #[inline(always)]
    fn read_name(&mut self) -> Result<&'a str, XmlScanError> {
        let (b, start) = (self.src.as_bytes(), self.pos);
        while self.pos < b.len()
            && !is_xml_ws(b[self.pos])
            && !matches!(b[self.pos], b'>' | b'/' | b'=' | b'<' | b'"' | b'\'')
        {
            self.pos += 1;
        }
        (self.pos > start)
            .then(|| &self.src[start..self.pos])
            .ok_or(XmlScanError::Invalid("empty XML tag or attribute name"))
    }
}

#[inline]
pub(crate) fn validate_xml_wellformed(raw: &[u8], max_depth: usize) -> bool {
    XmlScanner::scan_inner::<XmlScanError>(raw, max_depth, true, |_| false, |_, _| Ok(())).is_ok()
}

#[inline]
pub(crate) fn scan_prefix_depth(
    prefix: &[u8],
    max_depth: usize,
    mut allow_tag: impl FnMut(&str) -> bool,
) -> Option<usize> {
    XmlScanner::scan_inner::<XmlScanError>(
        prefix,
        max_depth,
        false,
        |_| false,
        |ev, _| match ev {
            XmlEvent::Start { name, .. } if !allow_tag(name) => Err(XmlScanError::Invalid("")),
            _ => Ok(()),
        },
    )
    .ok()
}

#[inline(always)]
pub(crate) fn trim_xml_ws_start(b: &[u8]) -> &[u8] {
    &b[b.iter().position(|&c| !is_xml_ws(c)).unwrap_or(b.len())..]
}

#[inline(always)]
pub(crate) fn trim_xml_ws(b: &[u8]) -> &[u8] {
    let b = trim_xml_ws_start(b);
    &b[..b.iter().rposition(|&c| !is_xml_ws(c)).map_or(0, |p| p + 1)]
}

/// Fast zero-allocation byte-slice start-tag parser for hot streaming sheet paths.
#[inline(always)]
pub(crate) fn open_tag<'a>(
    s: &'a [u8],
    tag: &[u8],
    allow_colon: bool,
    mut f: impl FnMut(&'a [u8], &'a [u8]) -> Option<()>,
) -> Option<&'a [u8]> {
    let s = s.strip_prefix(tag)?;
    let first = *s.first()?;
    if first == b'>' {
        return Some(&s[1..]);
    }
    if !is_xml_ws(first) {
        return None;
    }
    let gt = memchr::memchr(b'>', s)?;
    let (mut a, after) = (&s[..gt], &s[gt + 1..]);
    let (mut seen, mut n) = ([b"".as_slice(); 8], 0usize);
    while {
        a = trim_xml_ws_start(a);
        !a.is_empty()
    } {
        let eq = memchr::memchr(b'=', a)?;
        let (an, r) = (trim_xml_ws(&a[..eq]), trim_xml_ws_start(&a[eq + 1..]));
        let q = *r.first().filter(|&&b| b == b'"' || b == b'\'')?;
        let ve = memchr::memchr(q, &r[1..])?;
        let val = &r[1..1 + ve];
        let bad_name = an.is_empty()
            || an.iter().any(|&c| {
                is_xml_ws(c)
                    || matches!(c, b'\x0C' | b'/' | b'<' | b'"' | b'\'')
                    || (!allow_colon && c == b':')
            });
        if bad_name || memchr::memchr(b'&', val).is_some() || n == 8 || seen[..n].contains(&an) {
            return None;
        }
        (seen[n], n) = (an, n + 1);
        f(an, val)?;
        a = &r[2 + ve..];
        if !a.is_empty() && !is_xml_ws(a[0]) {
            return None;
        }
    }
    Some(after)
}

#[inline]
pub(crate) fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let (&first, mut off) = (needle.first()?, 0usize);
    while off + needle.len() <= haystack.len() {
        let pos = off + memchr::memchr(first, &haystack[off..])?;
        if haystack.get(pos..pos + needle.len()) == Some(needle) {
            return Some(pos);
        }
        off = pos + 1;
    }
    None
}

#[inline]
#[must_use]
pub(crate) fn xml_local_name(name: &str) -> &str {
    name.split_once(':').map_or(name, |(_, l)| l)
}

#[inline]
#[must_use]
pub(crate) fn xml_prefix(name: &str) -> &str {
    name.find(':').map_or("", |i| &name[..=i])
}

#[inline]
#[must_use]
pub(crate) fn find_attr<'a>(attrs: &[XmlAttr<'a>], exact: &str) -> Option<XmlAttr<'a>> {
    attrs
        .iter()
        .copied()
        .find(|a| a.name == exact || a.local_name() == exact)
}

#[inline]
pub(crate) fn attr_opt(attrs: &[XmlAttr<'_>], name: &str) -> Result<Option<String>, XmlScanError> {
    find_attr(attrs, name).map(|a| a.decode()).transpose()
}

#[inline]
pub(crate) fn attr_str(attrs: &[XmlAttr<'_>], name: &str) -> Result<String, XmlScanError> {
    Ok(attr_opt(attrs, name)?.unwrap_or_default())
}

#[inline]
pub(crate) fn attr_u32(attrs: &[XmlAttr<'_>], name: &str) -> Option<u32> {
    find_attr(attrs, name)?.decode().ok()?.trim().parse().ok()
}

#[inline]
pub(crate) fn append_xml_text(
    raw: &str,
    is_cdata: bool,
    out: &mut String,
) -> Result<(), XmlScanError> {
    if is_cdata {
        out.push_str(raw);
        Ok(())
    } else {
        unescape_xml_append(raw, out)
    }
}

#[inline]
pub(crate) fn unescape_xml_append(raw: &str, out: &mut String) -> Result<(), XmlScanError> {
    let (bytes, mut pos) = (raw.as_bytes(), 0usize);
    while let Some(rel) = memchr::memchr(b'&', &bytes[pos..]) {
        out.push_str(&raw[pos..pos + rel]);
        let amp = pos + rel;
        let (ch, len) = super::cst::decode_xml_ref(&bytes[amp..])
            .map_err(|_| XmlScanError::Invalid("invalid XML entity reference"))?;
        out.push(ch);
        pos = amp + len;
    }
    out.push_str(&raw[pos..]);
    Ok(())
}
