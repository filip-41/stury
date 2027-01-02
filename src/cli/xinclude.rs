//! Sandboxed filesystem W3C XInclude 1.0 expander (`--xinclude` / `--xinclude-base DIR`).
//!
//! Enforces zero URI schemes, lexical + canonical symlink-resolved root-jail containment
//! (including dangling symlink detection before canonicalize), cycle detection, direct-child
//! `<xi:fallback>` on contained missing files only, and depth/include/live+output byte caps.

#![forbid(unsafe_code)]

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use stury::model::format::FormatId;

use super::args::CliOptions;
use super::diag::CliError as E;
use super::io::{canonicalize_no_verbatim, has_uri_scheme, percent_decode_lossy};
use super::jail::{JailError, JailPolicy, JailedWorkspace};

const XINCLUDE_NS: &str = "http://www.w3.org/2001/XInclude";
const DEFAULT_MAX_DEPTH: usize = 32;
const DEFAULT_MAX_INCLUDES: usize = 256;
const DEFAULT_MAX_BYTES: usize = 16 * 1024 * 1024;

#[derive(Clone, Copy, PartialEq, Eq)]
enum LoadStatus {
    NotFound,
    Forbidden,
    LimitExceeded,
    IoError,
}

struct XIncludeCtx {
    jail: JailedWorkspace,
    max_bytes: usize,
    includes_seen: usize,
    total_bytes: usize,
    live_read_bytes: usize,
    active_stack: Vec<PathBuf>,
}

impl XIncludeCtx {
    fn remaining_bytes(&self) -> usize {
        self.max_bytes
            .saturating_sub(self.total_bytes.saturating_add(self.live_read_bytes))
    }

    fn push_bounded(&mut self, out: &mut String, s: &str) -> Result<(), String> {
        self.total_bytes = self.total_bytes.saturating_add(s.len());
        if self.total_bytes.saturating_add(self.live_read_bytes) > self.max_bytes {
            return Err("expansion or memory limit exceeded".into());
        }
        out.push_str(s);
        Ok(())
    }

    fn push_xml_escaped_bounded(&mut self, out: &mut String, s: &str) -> Result<(), String> {
        let mut plain = 0usize;
        for (i, ch) in s.char_indices() {
            let esc = match ch {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '\r' => "&#13;",
                _ => continue,
            };
            if i > plain {
                self.push_bounded(out, &s[plain..i])?;
            }
            self.push_bounded(out, esc)?;
            plain = i + ch.len_utf8();
        }
        if plain < s.len() {
            self.push_bounded(out, &s[plain..])?;
        }
        Ok(())
    }
}

/// Expands `<xi:include>` directives in `src` when `--xinclude` is enabled and `fmt == Xml`.
pub(crate) fn maybe_expand_xinclude(
    src: Vec<u8>,
    path: Option<&str>,
    fmt: FormatId,
    o: &CliOptions,
) -> Result<Vec<u8>, E> {
    if !o.xinclude || fmt != FormatId::Xml || src.is_empty() {
        return Ok(src);
    }
    let file_path = path.filter(|&p| p != "-");
    let disp = file_path.unwrap_or("<stdin>");
    let root_raw = match (&o.xinclude_base, file_path) {
        (Some(b), _) => PathBuf::from(b),
        (None, Some(p)) => Path::new(p)
            .parent()
            .filter(|d| !d.as_os_str().is_empty())
            .map_or_else(|| PathBuf::from("."), Path::to_path_buf),
        (None, None) => std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")),
    };
    let canon_root = canonicalize_no_verbatim(&root_raw).map_err(|_| {
        E::runtime(format!(
            "stury: {disp}: xinclude base directory '{}' cannot be resolved",
            root_raw.display()
        ))
    })?;
    if !canon_root.is_dir() {
        return Err(E::runtime(format!(
            "stury: {disp}: xinclude base '{}' is not a directory",
            root_raw.display()
        )));
    }
    let base_uri = file_path
        .and_then(|p| canonicalize_no_verbatim(Path::new(p)).ok())
        .filter(|p| p.starts_with(&canon_root))
        .unwrap_or_else(|| canon_root.clone());
    let max_bytes = o
        .max_memory
        .map_or(DEFAULT_MAX_BYTES, |m| DEFAULT_MAX_BYTES.min(m));
    let mut ctx = XIncludeCtx {
        jail: JailedWorkspace::from_canon_and_raw(canon_root, None),
        max_bytes,
        includes_seen: 0,
        total_bytes: 0,
        live_read_bytes: 0,
        active_stack: base_uri
            .is_file()
            .then(|| base_uri.clone())
            .into_iter()
            .collect(),
    };
    let text = core::str::from_utf8(&src)
        .map_err(|_| E::runtime(format!("stury: {disp}: xinclude requires UTF-8 XML input")))?;
    let mut out = String::with_capacity(text.len().min(max_bytes));
    expand_doc(&mut ctx, text, &base_uri, 0, &mut out)
        .map_err(|msg| E::runtime(format!("stury: {disp}: xinclude: {msg}")))?;
    Ok(out.into_bytes())
}

fn has_forbidden_scheme_or_nul(href: &str) -> bool {
    href.is_empty()
        || href.as_bytes().contains(&0)
        || href.contains("://")
        || href.starts_with("\\\\")
        || href.starts_with("//")
        || has_uri_scheme(href)
}

fn load_contained_file(
    ctx: &mut XIncludeCtx,
    base_uri: &Path,
    href: &str,
) -> Result<(Vec<u8>, PathBuf), (LoadStatus, String)> {
    use LoadStatus as LS;
    if has_forbidden_scheme_or_nul(href) {
        return Err((
            LS::Forbidden,
            format!("forbidden href '{href}' (URI schemes and NUL bytes are disallowed)"),
        ));
    }
    let decoded = percent_decode_lossy(href);
    if decoded != href && has_forbidden_scheme_or_nul(&decoded) {
        return Err((LS::Forbidden, format!("forbidden href '{href}'")));
    }
    let dir = if base_uri.is_dir() {
        base_uri
    } else {
        base_uri.parent().unwrap_or(ctx.jail.canon_root())
    };
    let canon = ctx
        .jail
        .resolve_existing_from(dir, &decoded, JailPolicy::XINCLUDE)
        .map_err(|e| match e {
            JailError::NotFound(_) => (LS::NotFound, format!("included file not found: '{href}'")),
            JailError::Io(m) => (LS::IoError, m),
            JailError::InvalidPath(m)
            | JailError::EscapesRoot(m)
            | JailError::SensitivePath(m)
            | JailError::SymlinkViolation(m)
            | JailError::NotRegular(m)
            | JailError::TooLarge(m) => (LS::Forbidden, format!("forbidden: {m}")),
        })?;
    if ctx.active_stack.contains(&canon) {
        return Err((
            LS::Forbidden,
            format!("circular xinclude cycle detected for '{href}'"),
        ));
    }
    let buf = ctx
        .jail
        .read_resolved_capped(&canon, href, ctx.remaining_bytes() as u64)
        .map_err(|e| match e {
            JailError::TooLarge(_) => (
                LS::LimitExceeded,
                "expansion or memory limit exceeded".into(),
            ),
            JailError::NotFound(_) => (LS::NotFound, format!("included file not found: '{href}'")),
            JailError::Io(m) => (LS::IoError, m),
            _ => (LS::Forbidden, format!("forbidden: {e}")),
        })?;
    ctx.live_read_bytes = ctx.live_read_bytes.saturating_add(buf.len());
    Ok((buf, canon))
}

/// Shared low-level XML/HTML token emitted by [`scan_xml_tok`] for XInclude, syntax highlighting,
/// and LSP cursor resolution.
pub(crate) enum XmlRawTok<'a> {
    Text(&'a str),
    Comment {
        raw: &'a str,
        closed: bool,
    },
    Cdata {
        raw: &'a str,
        closed: bool,
    },
    Pi {
        raw: &'a str,
        closed: bool,
    },
    Decl {
        raw: &'a str,
        closed: bool,
    },
    EndTag {
        raw: &'a str,
        name: &'a str,
        closed: bool,
    },
    StartTag {
        raw: &'a str,
        body: &'a str,
        self_closing: bool,
        closed: bool,
    },
}

/// Scans the next raw XML/HTML token starting at `*pos`, always advancing `*pos` to the end of
/// the token (or `src.len()` if unclosed, with `closed == false`).
pub(crate) fn scan_xml_tok<'a>(src: &'a str, pos: &mut usize) -> Option<XmlRawTok<'a>> {
    let i = *pos;
    if i >= src.len() {
        return None;
    }
    let tail = &src[i..];
    if !tail.starts_with('<') {
        let len = tail.find('<').unwrap_or(tail.len());
        *pos = i + len;
        return Some(XmlRawTok::Text(&tail[..len]));
    }
    let scan_delim = |open: &str, close: &str| -> Option<(&'a str, bool, usize)> {
        tail.starts_with(open)
            .then(|| match tail[open.len()..].find(close) {
                Some(r) => {
                    let end = open.len() + r + close.len();
                    (&tail[..end], true, i + end)
                }
                None => (tail, false, src.len()),
            })
    };
    if let Some((raw, closed, next)) = scan_delim("<!--", "-->") {
        *pos = next;
        return Some(XmlRawTok::Comment { raw, closed });
    }
    if let Some((raw, closed, next)) = scan_delim("<![CDATA[", "]]>") {
        *pos = next;
        return Some(XmlRawTok::Cdata { raw, closed });
    }
    if let Some((raw, closed, next)) = scan_delim("<?", "?>") {
        *pos = next;
        return Some(XmlRawTok::Pi { raw, closed });
    }
    if tail.starts_with("<!") {
        let (end, closed) = find_doctype_end(tail).map_or((tail.len(), false), |e| (e, true));
        *pos = i + end;
        return Some(XmlRawTok::Decl {
            raw: &tail[..end],
            closed,
        });
    }
    if tail.starts_with("</") {
        let (end, closed) = find_tag_end(src, i + 2).map_or((src.len(), false), |e| (e, true));
        *pos = end;
        let inner_end = if closed { end - 1 } else { end };
        return Some(XmlRawTok::EndTag {
            raw: &src[i..end],
            name: src[i + 2..inner_end].trim(),
            closed,
        });
    }
    let (end, closed) = find_tag_end(src, i + 1).map_or((src.len(), false), |e| (e, true));
    let inner_end = if closed { end - 1 } else { end };
    let body = &src[i + 1..inner_end];
    *pos = end;
    Some(XmlRawTok::StartTag {
        raw: &src[i..end],
        body,
        self_closing: closed && body.trim_end().ends_with('/'),
        closed,
    })
}

enum XmlTok<'a> {
    Text(&'a str),
    Misc(&'a str),
    EndTag {
        raw: &'a str,
        name: &'a str,
    },
    StartTag {
        raw: &'a str,
        body: &'a str,
        self_closing: bool,
    },
}

fn next_xml_tok<'a>(src: &'a str, pos: &mut usize) -> Result<Option<XmlTok<'a>>, String> {
    let Some(tok) = scan_xml_tok(src, pos) else {
        return Ok(None);
    };
    let check = |closed: bool, msg: &str| closed.then_some(()).ok_or_else(|| msg.to_owned());
    Ok(Some(match tok {
        XmlRawTok::Text(s) => XmlTok::Text(s),
        XmlRawTok::Comment { raw, closed } => {
            check(closed, "unclosed XML comment")?;
            XmlTok::Misc(raw)
        }
        XmlRawTok::Cdata { raw, closed } => {
            check(closed, "unclosed CDATA section")?;
            XmlTok::Misc(raw)
        }
        XmlRawTok::Pi { raw, closed } => {
            check(closed, "unclosed processing instruction")?;
            XmlTok::Misc(raw)
        }
        XmlRawTok::Decl { raw, closed } => {
            check(closed, "unclosed declaration")?;
            XmlTok::Misc(raw)
        }
        XmlRawTok::EndTag { raw, name, closed } => {
            check(closed, "unclosed end tag")?;
            XmlTok::EndTag { raw, name }
        }
        XmlRawTok::StartTag {
            raw,
            body,
            self_closing,
            closed,
        } => {
            check(closed, "unclosed start tag")?;
            XmlTok::StartTag {
                raw,
                body,
                self_closing,
            }
        }
    }))
}

fn xml_unescape_attr(s: &str) -> Result<String, String> {
    if !s.contains('&') {
        return Ok(s.to_owned());
    }
    let (mut out, mut rest) = (String::with_capacity(s.len()), s);
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        rest = &rest[amp + 1..];
        let Some(semi) = rest.find(';') else {
            out.push('&');
            continue;
        };
        let ent = &rest[..semi];
        let decoded = match ent {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            _ if ent.starts_with('#') => {
                let (r, d) = ent
                    .strip_prefix("#x")
                    .or_else(|| ent.strip_prefix("#X"))
                    .map_or((10, &ent[1..]), |h| (16, h));
                let ch = u32::from_str_radix(d, r)
                    .ok()
                    .and_then(char::from_u32)
                    .ok_or_else(|| format!("invalid numeric character reference '&{ent};'"))?;
                Some(ch)
            }
            _ => None,
        };
        if let Some(c) = decoded {
            out.push(c);
        } else {
            out.push('&');
            out.push_str(ent);
            out.push(';');
        }
        rest = &rest[semi + 1..];
    }
    out.push_str(rest);
    Ok(out)
}

fn strip_xml_prolog(src: &str) -> &str {
    let s = src.strip_prefix('\u{FEFF}').unwrap_or(src);
    let (mut i, mut cut) = (0usize, 0usize);
    while i < s.len() {
        i += s[i..].len() - s[i..].trim_start().len();
        let t = &s[i..];
        if let Some(after) = t.strip_prefix("<?xml")
            && after.starts_with(|c: char| c.is_ascii_whitespace() || c == '?')
            && let Some(end) = t.find("?>")
        {
            (i, cut) = (i + end + 2, i + end + 2);
        } else if t.starts_with("<!DOCTYPE")
            && let Some(end) = find_doctype_end(t)
        {
            (i, cut) = (i + end, i + end);
        } else if let Some(end) = [("<!--", "-->"), ("<?", "?>")]
            .into_iter()
            .find_map(|(o, c)| {
                t.starts_with(o)
                    .then(|| t.find(c).map(|e| e + c.len()))
                    .flatten()
            })
        {
            i += end;
        } else {
            break;
        }
    }
    &s[cut..]
}

fn find_doctype_end(s: &str) -> Option<usize> {
    let (b, mut i, mut bracket, mut quote) = (s.as_bytes(), 0, 0usize, 0u8);
    while i < b.len() {
        if quote != 0 {
            if b[i] == quote {
                quote = 0;
            }
            i += 1;
            continue;
        }
        if b[i..].starts_with(b"<!--") {
            i += 4 + s[i + 4..].find("-->")? + 3;
            continue;
        }
        if b[i..].starts_with(b"<?") {
            i += 2 + s[i + 2..].find("?>")? + 2;
            continue;
        }
        match b[i] {
            b'"' | b'\'' => quote = b[i],
            b'[' => bracket += 1,
            b']' => bracket = bracket.saturating_sub(1),
            b'>' if bracket == 0 => return Some(i + 1),
            _ => {}
        }
        i += 1;
    }
    None
}

fn find_tag_end(s: &str, start: usize) -> Option<usize> {
    let mut quote = 0u8;
    for (i, &c) in s.as_bytes().iter().enumerate().skip(start) {
        if quote != 0 {
            if c == quote {
                quote = 0;
            }
        } else if matches!(c, b'"' | b'\'') {
            quote = c;
        } else if c == b'>' {
            return Some(i + 1);
        }
    }
    None
}

type ParsedTag<'a> = (&'a str, Vec<(String, String)>);

fn parse_tag_attrs(tag_inner: &str) -> Result<ParsedTag<'_>, String> {
    let trimmed = tag_inner.trim();
    let name_end = trimmed
        .find(|c: char| c.is_ascii_whitespace() || matches!(c, '/' | '>'))
        .unwrap_or(trimmed.len());
    let (name, mut rest, mut attrs) = (
        &trimmed[..name_end],
        trimmed[name_end..].trim_start(),
        Vec::new(),
    );
    while !rest.is_empty() && !rest.starts_with('/') {
        let k_end = rest
            .find(|c: char| c.is_ascii_whitespace() || matches!(c, '=' | '/'))
            .unwrap_or(rest.len());
        let key = &rest[..k_end];
        let Some(after_eq) = (!key.is_empty())
            .then(|| rest[k_end..].trim_start().strip_prefix('='))
            .flatten()
        else {
            break;
        };
        rest = after_eq.trim_start();
        let q = rest.as_bytes().first().copied().unwrap_or(0);
        if matches!(q, b'"' | b'\'')
            && let Some(ve) = rest[1..].find(q as char)
        {
            attrs.push((key.to_owned(), xml_unescape_attr(&rest[1..1 + ve])?));
            rest = rest[2 + ve..].trim_start();
            continue;
        }
        break;
    }
    Ok((name, attrs))
}

fn is_xi_element(qname: &str, local_want: &str, ns_stack: &[BTreeMap<String, String>]) -> bool {
    let (pfx, local) = qname.split_once(':').unwrap_or(("", qname));
    local == local_want
        && ns_stack
            .iter()
            .rev()
            .find_map(|f| f.get(pfx))
            .is_some_and(|u| u == XINCLUDE_NS)
}

fn extract_ns_frame(attrs: &[(String, String)]) -> BTreeMap<String, String> {
    attrs
        .iter()
        .filter_map(|(k, v)| {
            if k == "xmlns" {
                Some((String::new(), v.clone()))
            } else {
                k.strip_prefix("xmlns:").map(|p| (p.to_owned(), v.clone()))
            }
        })
        .collect()
}

fn find_matching_close<'a>(
    src: &'a str,
    after_open: usize,
    open_qname: &str,
) -> Result<(&'a str, usize), String> {
    let (mut depth, mut pos) = (1usize, after_open);
    while let Some(tok) = next_xml_tok(src, &mut pos)? {
        match tok {
            XmlTok::EndTag { raw, name } if name == open_qname => {
                depth -= 1;
                if depth == 0 {
                    return Ok((&src[after_open..pos - raw.len()], pos));
                }
            }
            XmlTok::StartTag {
                body, self_closing, ..
            } if !self_closing && parse_tag_attrs(body)?.0 == open_qname => depth += 1,
            _ => {}
        }
    }
    Err(format!("unclosed <{open_qname}> element"))
}

fn find_fallback_inner<'a>(
    inner: &'a str,
    ns_stack: &[BTreeMap<String, String>],
) -> Result<Option<&'a str>, String> {
    let (mut ns, mut child_depth, mut pos) = (ns_stack.to_vec(), 0usize, 0usize);
    while let Some(tok) = next_xml_tok(inner, &mut pos)? {
        match tok {
            XmlTok::StartTag {
                body, self_closing, ..
            } => {
                let (tname, attrs) = parse_tag_attrs(body)?;
                ns.push(extract_ns_frame(&attrs));
                if child_depth == 0 && is_xi_element(tname, "fallback", &ns) {
                    return Ok(Some(if self_closing {
                        ""
                    } else {
                        find_matching_close(inner, pos, tname)?.0
                    }));
                }
                if self_closing {
                    ns.pop();
                } else {
                    child_depth += 1;
                }
            }
            XmlTok::EndTag { .. } if child_depth > 0 => {
                child_depth -= 1;
                ns.pop();
            }
            _ => {}
        }
    }
    Ok(None)
}

fn expand_doc(
    ctx: &mut XIncludeCtx,
    src: &str,
    base_uri: &Path,
    depth: usize,
    out: &mut String,
) -> Result<(), String> {
    if depth > DEFAULT_MAX_DEPTH {
        return Err(format!(
            "maximum xinclude depth ({DEFAULT_MAX_DEPTH}) exceeded"
        ));
    }
    let (mut ns_stack, mut pos) = (Vec::<BTreeMap<String, String>>::new(), 0usize);
    while let Some(tok) = next_xml_tok(src, &mut pos)? {
        match tok {
            XmlTok::Text(s) | XmlTok::Misc(s) => ctx.push_bounded(out, s)?,
            XmlTok::EndTag { raw, .. } => {
                ctx.push_bounded(out, raw)?;
                ns_stack.pop();
            }
            XmlTok::StartTag {
                raw,
                body,
                self_closing,
            } => {
                let (tname, attrs) = parse_tag_attrs(body)?;
                ns_stack.push(extract_ns_frame(&attrs));
                if !is_xi_element(tname, "include", &ns_stack) {
                    ctx.push_bounded(out, raw)?;
                    if self_closing {
                        ns_stack.pop();
                    }
                    continue;
                }
                let (inner, next_pos) = if self_closing {
                    ("", pos)
                } else {
                    find_matching_close(src, pos, tname)?
                };
                ctx.includes_seen += 1;
                if ctx.includes_seen > DEFAULT_MAX_INCLUDES {
                    return Err(format!(
                        "maximum xinclude count ({DEFAULT_MAX_INCLUDES}) exceeded"
                    ));
                }
                let attr = |k: &str| {
                    attrs
                        .iter()
                        .find(|(ak, _)| ak == k)
                        .map(|(_, v)| v.as_str())
                };
                if attr("xpointer").is_some() {
                    return Err("xinclude xpointer attribute is not supported".into());
                }
                let (href, parse_mode) =
                    (attr("href").unwrap_or(""), attr("parse").unwrap_or("xml"));
                if !matches!(parse_mode, "xml" | "text") {
                    return Err(format!(
                        "invalid xinclude parse attribute '{parse_mode}' (expected 'xml' or 'text')"
                    ));
                }
                if let Some(enc) = attr("encoding")
                    && !matches!(
                        enc.to_ascii_lowercase().as_str(),
                        "utf-8" | "utf8" | "us-ascii" | "ascii"
                    )
                {
                    return Err(format!(
                        "unsupported xinclude encoding '{enc}' (only UTF-8 is supported)"
                    ));
                }
                if href.is_empty() {
                    return Err("xi:include requires a non-empty href attribute".into());
                }
                match load_contained_file(ctx, base_uri, href) {
                    Ok((bytes, resolved)) => {
                        let byte_len = bytes.len();
                        let res = if parse_mode == "text" {
                            let body = bytes.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(&bytes);
                            core::str::from_utf8(body)
                                .map_err(|_| "included text file is not valid UTF-8".to_owned())
                                .and_then(|s| ctx.push_xml_escaped_bounded(out, s))
                        } else {
                            core::str::from_utf8(&bytes)
                                .map_err(|_| {
                                    format!("included XML file '{href}' is not valid UTF-8")
                                })
                                .and_then(|s| {
                                    ctx.active_stack.push(resolved.clone());
                                    let r = expand_doc(
                                        ctx,
                                        strip_xml_prolog(s),
                                        &resolved,
                                        depth + 1,
                                        out,
                                    );
                                    ctx.active_stack.pop();
                                    r
                                })
                        };
                        drop(bytes);
                        ctx.live_read_bytes = ctx.live_read_bytes.saturating_sub(byte_len);
                        res?;
                    }
                    Err((LoadStatus::NotFound, err_msg)) => {
                        let Some(fb) = find_fallback_inner(inner, &ns_stack)? else {
                            return Err(err_msg);
                        };
                        expand_doc(ctx, fb, base_uri, depth + 1, out)?;
                    }
                    Err((_, err_msg)) => return Err(err_msg),
                }
                ns_stack.pop();
                pos = next_pos;
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backslash_absolute_href_is_forbidden_and_does_not_trigger_fallback() {
        let dir = crate::cli::test_util::TempDir::new("xi_bs");
        let src = br#"<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="\etc\passwd"><xi:fallback>fb</xi:fallback></xi:include></root>"#;
        let o = CliOptions {
            xinclude: true,
            xinclude_base: Some(dir.to_string_lossy().into_owned()),
            ..Default::default()
        };
        let err = maybe_expand_xinclude(src.to_vec(), None, FormatId::Xml, &o).unwrap_err();
        assert!(err.message.contains("forbidden"), "got: {}", err.message);
    }

    #[test]
    fn xml_unescape_attr_rejects_invalid_numeric_refs() {
        assert_eq!(xml_unescape_attr("a&#65;b&#x42;c").unwrap(), "aAbBc");
        assert!(xml_unescape_attr("&#xZZ;").is_err());
        assert!(xml_unescape_attr("&#x110000;").is_err());
        assert!(xml_unescape_attr("&#xD800;").is_err());
        assert!(xml_unescape_attr("&#;").is_err());
    }
}
