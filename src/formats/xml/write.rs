//! Streaming XML 1.0 + Namespaces writer implementing [`crate::model::write::FormatWriter`] and
//! [`crate::model::write::FormatBatchWriter`] directly over [`crate::host::ByteWrite`]
//! (`no_std + alloc`, `#![forbid(unsafe_code)]`, zero global state).

#![forbid(unsafe_code)]

use alloc::collections::BTreeSet;
use alloc::string::String;
use alloc::vec::Vec;

use crate::host::ByteWrite;
use crate::model::facts::{FactKind, FactMask, TreeFacts};
use crate::model::format::FormatId;
use crate::model::write::{
    BufferedWriteSink, FormatWriter, WriteError, WriteOptions, WriteReport,
    collect_obj_pairs_sorted, decode_tape_str_bytes as decode_tape_str, emit_writer_doc,
    encode_base64_std_sink, finish_report, for_each_ns_decl, for_each_obj_pair,
    impl_buf_sink_deref, present_facts, validate_indent, write_f64_display_bytes,
    write_tape_num_bool, write_tape_temporal,
};
use crate::model::{DocElemRoots, Node, NodeKind, NodeRole, TreeTape, node_flags};

use super::cst::{is_valid_ncname, is_valid_qname, is_xml_char};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{LogicalType, ScalarValue, VectorBatch};
#[cfg(feature = "__columnar")]
use crate::model::write::{BatchColLayout, FormatBatchWriter, scalar_to_tape, unwrap_dict};

const FLUSH_THRESHOLD: usize = 64 * 1024;
const MAX_XML_WRITE_DEPTH: usize = 512;
const EMPTY_LIST_ERR: &str = "empty list cannot be represented in XML";

/// ASCII XML name classes: `1` start (`A-Za-z_`), `2` cont (`0-9-.`), `0` invalid/colon/non-ASCII.
const XML_NAME_LUT: [u8; 256] = {
    let (mut t, mut i) = ([0u8; 256], 0usize);
    while i < 256 {
        t[i] = match i as u8 {
            b'A'..=b'Z' | b'a'..=b'z' | b'_' => 1,
            b'0'..=b'9' | b'-' | b'.' => 2,
            _ => 0,
        };
        i += 1;
    }
    t
};

/// XML escape classes: `0` plain in text+attr, `1` plain in text / escaped in attr (`"\n\t`),
/// `2` always escaped (`&<>\r`), `3` illegal ASCII control or non-ASCII (`>= 0x80`).
const XML_ESC_LUT: [u8; 256] = {
    let (mut t, mut i) = ([3u8; 256], 0usize);
    while i < 256 {
        t[i] = match i as u8 {
            b'&' | b'<' | b'>' | b'\r' => 2,
            b'"' | b'\n' | b'\t' => 1,
            0x20..=0x7F => 0,
            _ => 3,
        };
        i += 1;
    }
    t
};

#[inline(always)]
const fn swar_xml_esc_stop(w: u64) -> u64 {
    const HI: u64 = 0x8080_8080_8080_8080;
    const LO: u64 = 0x0101_0101_0101_0101;
    let amp = w ^ (LO * b'&' as u64);
    let lt = w ^ (LO * b'<' as u64);
    let gt = w ^ (LO * b'>' as u64);
    let qt = w ^ (LO * b'"' as u64);
    (w | w.wrapping_sub(LO * 0x20)
        | (amp.wrapping_sub(LO) & !amp)
        | (lt.wrapping_sub(LO) & !lt)
        | (gt.wrapping_sub(LO) & !gt)
        | (qt.wrapping_sub(LO) & !qt))
        & HI
}

/// Extended options for [`XmlWriter`] and [`XmlBatchWriter`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XmlWriteOptions {
    /// Shared format-agnostic writer options (`indent`, `tab`, `compact`, `sort_keys`).
    pub base: WriteOptions,
    /// Emit `<?xml version="1.0" encoding="UTF-8"?>` declaration before each document.
    pub xml_declaration: bool,
    /// Wrapper element tag used when serializing non-markup roots or columnar batches.
    pub root_tag: String,
    /// Row wrapper element tag used by [`XmlBatchWriter`] (default `"row"`).
    pub row_tag: String,
    /// Wrap empty or multi-element [`NodeKind::Document`] roots in `<{root_tag}>` instead of
    /// returning an error (default `false` for strict XML/HTML-fragment conformance).
    pub wrap_multi_root: bool,
}

impl Default for XmlWriteOptions {
    #[inline]
    fn default() -> Self {
        Self {
            base: WriteOptions::default(),
            xml_declaration: false,
            root_tag: String::from("root"),
            row_tag: String::from("row"),
            wrap_multi_root: false,
        }
    }
}

fn validate_xml_opts(opts: &XmlWriteOptions) -> Result<(), WriteError> {
    validate_indent(&opts.base)?;
    if !is_valid_ncname(&opts.root_tag) || !is_valid_ncname(&opts.row_tag) {
        return Err(WriteError::BadOption("invalid XML tag name"));
    }
    Ok(())
}

#[inline]
fn check_xml_name(name: &[u8], qname: bool) -> Result<(), WriteError> {
    if let Some(&b0) = name.first()
        && XML_NAME_LUT[b0 as usize] == 1
    {
        let mut i = 1;
        while i < name.len() {
            if XML_NAME_LUT[name[i] as usize] == 0 {
                return check_xml_name_slow(name, qname);
            }
            i += 1;
        }
        return Ok(());
    }
    check_xml_name_slow(name, qname)
}

#[cold]
fn check_xml_name_slow(name: &[u8], qname: bool) -> Result<(), WriteError> {
    let s = core::str::from_utf8(name)
        .map_err(|_| WriteError::UnsupportedValue("XML name is not valid UTF-8"))?;
    let ok = if qname {
        is_valid_qname(s)
    } else {
        is_valid_ncname(s)
    };
    ok.then_some(())
        .ok_or(WriteError::UnsupportedValue("invalid XML name"))
}

struct XmlSink<'a, 'b> {
    inner: &'a mut BufferedWriteSink<'b>,
    sort_keys: bool,
}

impl_buf_sink_deref!(XmlSink<'_, 'b>, 'b);

impl<'a, 'b> XmlSink<'a, 'b> {
    fn new(inner: &'a mut BufferedWriteSink<'b>, opts: &WriteOptions) -> Self {
        Self {
            inner,
            sort_keys: opts.sort_keys,
        }
    }

    #[inline]
    fn push_tag(&mut self, pfx: &[u8], tag: &[u8], sfx: &[u8]) -> Result<(), WriteError> {
        self.inner.push_wrapped(pfx, tag, sfx)
    }

    #[inline]
    fn emit_wrapped(
        &mut self,
        tag: &[u8],
        body: impl FnOnce(&mut Self) -> Result<(), WriteError>,
    ) -> Result<(), WriteError> {
        self.buf.reserve(tag.len() * 2 + 5);
        self.buf.push(b'<');
        self.buf.extend_from_slice(tag);
        self.buf.push(b'>');
        body(self)?;
        self.buf.extend_from_slice(b"</");
        self.buf.extend_from_slice(tag);
        self.buf.push(b'>');
        self.flush_if_full()
    }

    fn push_f64(&mut self, f: f64) -> Result<(), WriteError> {
        if f.is_nan() {
            self.push_bytes(b"NaN")
        } else if f.is_infinite() {
            self.push_bytes(if f.is_sign_negative() {
                b"-INF"
            } else {
                b"INF"
            })
        } else {
            self.emit_buf(|b| write_f64_display_bytes(f, b))
        }
    }

    #[inline]
    fn push_escaped_noflush(&mut self, raw: &[u8], is_attr: bool) -> Result<(), WriteError> {
        let max_plain = u8::from(!is_attr);
        let (chunks, _) = raw.as_chunks::<8>();
        let mut i = 0;
        for c in chunks {
            let m = swar_xml_esc_stop(u64::from_le_bytes(*c));
            if m != 0 {
                i += (m.trailing_zeros() >> 3) as usize;
                break;
            }
            i += 8;
        }
        while i < raw.len() && XML_ESC_LUT[raw[i] as usize] <= max_plain {
            i += 1;
        }
        if i == raw.len() {
            if is_attr {
                self.buf.reserve(raw.len() + 2);
                self.buf.push(b'"');
                self.buf.extend_from_slice(raw);
                self.buf.push(b'"');
            } else {
                self.buf.extend_from_slice(raw);
            }
            return Ok(());
        }
        self.push_escaped_slow(raw, i, is_attr)
    }

    #[inline]
    fn push_escaped(&mut self, raw: &[u8], is_attr: bool) -> Result<(), WriteError> {
        self.push_escaped_noflush(raw, is_attr)?;
        self.flush_if_full()
    }

    #[cold]
    fn push_escaped_slow(
        &mut self,
        raw: &[u8],
        first_special: usize,
        is_attr: bool,
    ) -> Result<(), WriteError> {
        let _ = Self::check_xml_str(&raw[first_special..], "XML string is not valid UTF-8")?;
        let max_plain = u8::from(!is_attr);
        self.buf.reserve(raw.len() + 16);
        if is_attr {
            self.buf.push(b'"');
        }
        self.buf.extend_from_slice(&raw[..first_special]);
        let (mut seg, mut i) = (first_special, first_special);
        while i < raw.len() {
            let b = raw[i];
            if XML_ESC_LUT[b as usize] <= max_plain || b >= 0x80 {
                i += 1;
                continue;
            }
            if i > seg {
                self.buf.extend_from_slice(&raw[seg..i]);
            }
            let esc: &[u8] = match b {
                b'&' => b"&amp;",
                b'<' => b"&lt;",
                b'>' => b"&gt;",
                b'\r' => b"&#13;",
                b'"' => b"&quot;",
                b'\n' => b"&#10;",
                b'\t' => b"&#9;",
                _ => unreachable!("validated by check_xml_str"),
            };
            self.buf.extend_from_slice(esc);
            i += 1;
            seg = i;
        }
        if seg < raw.len() {
            self.buf.extend_from_slice(&raw[seg..]);
        }
        if is_attr {
            self.buf.push(b'"');
        }
        self.flush_if_full()
    }

    fn check_xml_str<'s>(raw: &'s [u8], msg: &'static str) -> Result<&'s str, WriteError> {
        let s = core::str::from_utf8(raw).map_err(|_| WriteError::UnsupportedValue(msg))?;
        s.chars()
            .all(is_xml_char)
            .then_some(s)
            .ok_or(WriteError::UnsupportedValue("illegal XML 1.0 character"))
    }

    fn push_cdata(&mut self, raw: &[u8]) -> Result<(), WriteError> {
        if raw.contains(&b'\r') {
            return self.push_escaped(raw, false);
        }
        let _ = Self::check_xml_str(raw, "XML CDATA is not valid UTF-8")?;
        self.push_bytes(b"<![CDATA[")?;
        let mut rest = raw;
        while let Some(pos) = rest.windows(3).position(|w| w == b"]]>") {
            self.push_tag(b"", &rest[..pos], b"]]]]><![CDATA[>")?;
            rest = &rest[pos + 3..];
        }
        self.push_tag(b"", rest, b"]]>")
    }

    fn push_comment(&mut self, raw: &[u8]) -> Result<(), WriteError> {
        let s = Self::check_xml_str(raw, "XML comment is not valid UTF-8")?;
        if s.contains("--") || s.ends_with('-') {
            return Err(WriteError::UnsupportedValue("invalid XML 1.0 comment"));
        }
        self.push_tag(b"<!--", raw, b"-->")
    }

    fn push_pi(&mut self, target: &[u8], data: &[u8]) -> Result<(), WriteError> {
        let ts = Self::check_xml_str(target, "XML PI target is not valid UTF-8")?;
        let ds = Self::check_xml_str(data, "XML PI data is not valid UTF-8")?;
        if !is_valid_ncname(ts) || ts.eq_ignore_ascii_case("xml") || ds.contains("?>") {
            return Err(WriteError::UnsupportedValue("invalid XML PI"));
        }
        self.push_tag(b"<?", target, if data.is_empty() { b"?>" } else { b" " })?;
        if !data.is_empty() {
            self.push_tag(b"", data, b"?>")?;
        }
        Ok(())
    }

    fn push_doctype(&mut self, raw: &[u8]) -> Result<(), WriteError> {
        let _ = Self::check_xml_str(raw, "XML DOCTYPE is not valid UTF-8")?;
        let bad = || WriteError::UnsupportedValue("invalid XML DOCTYPE");
        let (has_hdr, body) = match raw.strip_prefix(b"<!DOCTYPE") {
            Some(r) => (
                true,
                r.strip_suffix(b">")
                    .filter(|s| s.first().is_some_and(u8::is_ascii_whitespace))
                    .ok_or_else(bad)?,
            ),
            None => (false, raw),
        };
        let trimmed = body.trim_ascii();
        let name_end = trimmed
            .iter()
            .position(|b| b.is_ascii_whitespace() || *b == b'[')
            .unwrap_or(trimmed.len());
        if name_end == 0 || check_xml_name(&trimmed[..name_end], true).is_err() {
            return Err(bad());
        }
        let (rest, mut i, mut quote, mut in_sub, mut after_sub) =
            (&trimmed[name_end..], 0usize, 0u8, false, false);
        while i < rest.len() {
            let b = rest[i];
            if quote != 0 {
                quote = if b == quote { 0 } else { quote };
                i += 1;
            } else if after_sub {
                if !b.is_ascii_whitespace() {
                    return Err(bad());
                }
                i += 1;
            } else if in_sub {
                if b.is_ascii_whitespace() {
                    i += 1;
                } else if b == b']' {
                    (in_sub, after_sub, i) = (false, true, i + 1);
                } else if let Some(after) = rest[i..].strip_prefix(b"<!--") {
                    let end = after.windows(3).position(|w| w == b"-->").ok_or_else(bad)?;
                    if after[..end].windows(2).any(|w| w == b"--") || after[..end].ends_with(b"-") {
                        return Err(bad());
                    }
                    i += 7 + end;
                } else if let Some(after) = rest[i..].strip_prefix(b"<?") {
                    let end = after
                        .windows(2)
                        .position(|w| w == b"?>")
                        .filter(|&e| e > 0)
                        .ok_or_else(bad)?;
                    let t_end = after[..end]
                        .iter()
                        .position(u8::is_ascii_whitespace)
                        .unwrap_or(end);
                    let target = core::str::from_utf8(&after[..t_end]).map_err(|_| bad())?;
                    if !is_valid_ncname(target) || target.eq_ignore_ascii_case("xml") {
                        return Err(bad());
                    }
                    i += 4 + end;
                } else {
                    return Err(bad());
                }
            } else {
                match b {
                    b'"' | b'\'' => quote = b,
                    b'[' => in_sub = true,
                    b'<' | b'>' | b']' => return Err(bad()),
                    _ => {}
                }
                i += 1;
            }
        }
        if quote != 0 || in_sub {
            return Err(bad());
        }
        if has_hdr {
            self.push_bytes(raw)
        } else {
            self.push_tag(b"<!DOCTYPE ", raw, b">")
        }
    }

    fn push_xml_decl(&mut self, enabled: bool) -> Result<(), WriteError> {
        if !enabled {
            return Ok(());
        }
        let decl: &[u8] = if self.compact {
            b"<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        } else {
            b"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        };
        self.push_bytes(decl)
    }
}

fn is_pi_at(nodes: &[Node], cur: usize, end: usize) -> bool {
    cur + 1 < end
        && nodes[cur].kind() == Some(NodeKind::String)
        && nodes[cur].role() == Some(NodeRole::Key)
        && nodes[cur + 1].kind() == Some(NodeKind::Pi)
}

struct SmallSeen<'a> {
    small: Vec<&'a [u8]>,
    large: Option<BTreeSet<&'a [u8]>>,
}

impl<'a> SmallSeen<'a> {
    #[inline]
    fn new() -> Self {
        Self {
            small: Vec::new(),
            large: None,
        }
    }

    #[inline]
    fn insert(&mut self, key: &'a [u8]) -> bool {
        if let Some(set) = self.large.as_mut() {
            return set.insert(key);
        }
        if self.small.contains(&key) {
            return false;
        }
        self.small.push(key);
        if self.small.len() > 16 {
            self.large = Some(self.small.iter().copied().collect());
        }
        true
    }
}

struct XmlTapeEmitter<'a, 'b, 'c, 'd> {
    tape: &'a TreeTape<'a>,
    facts: Option<&'a TreeFacts>,
    sink: &'b mut XmlSink<'c, 'd>,
    scratch: Vec<u8>,
    scratch2: Vec<u8>,
}

impl<'a, 'b, 'c, 'd> XmlTapeEmitter<'a, 'b, 'c, 'd> {
    fn new(
        tape: &'a TreeTape<'a>,
        facts: Option<&'a TreeFacts>,
        sink: &'b mut XmlSink<'c, 'd>,
    ) -> Self {
        Self {
            tape,
            facts,
            sink,
            scratch: Vec::new(),
            scratch2: Vec::new(),
        }
    }

    fn emit_ns_decls(&mut self, elem_idx: u32) -> Result<(), WriteError> {
        let (mut seen_def, mut seen_pfx) = (false, SmallSeen::new());
        for_each_ns_decl(
            self.tape,
            self.facts,
            elem_idx,
            false,
            |pfx, is_def, uri| {
                if is_def {
                    if core::mem::replace(&mut seen_def, true) {
                        return Err(WriteError::UnsupportedValue("duplicate XML namespace"));
                    }
                    self.sink.push_bytes(b" xmlns=")?;
                } else if let Some(p) = pfx {
                    check_xml_name(p, false)?;
                    if p == b"xmlns" || uri.is_empty() || !seen_pfx.insert(p) {
                        return Err(WriteError::UnsupportedValue(
                            "invalid XML namespace declaration",
                        ));
                    }
                    self.sink.push_tag(b" xmlns:", p, b"=")?;
                } else {
                    return Ok(());
                }
                self.sink.push_escaped(uri, true)
            },
        )
    }

    fn emit_markup_child(
        &mut self,
        range: (usize, usize),
        depth: usize,
        flags: (bool, bool, bool),
        emitted: &mut bool,
    ) -> Result<usize, WriteError> {
        let ((cur, end), (pretty, preserve_space, in_doc)) = (range, flags);
        let nodes = self.tape.nodes();
        let n = nodes[cur];
        let is_pi = is_pi_at(nodes, cur, end);
        let is_markup = (n.kind() == Some(NodeKind::Doctype) && in_doc)
            || matches!(n.kind(), Some(NodeKind::Comment | NodeKind::Element))
            || is_pi;
        if is_markup {
            if in_doc && *emitted && !self.sink.compact {
                self.sink.push_byte(b'\n')?;
            } else if !in_doc && pretty {
                self.sink.push_indent(depth)?;
            }
            *emitted = true;
        }
        match n.kind() {
            Some(NodeKind::Doctype) if in_doc => {
                self.sink
                    .push_doctype(self.tape.raw_bytes(n).unwrap_or(&[]))?;
                Ok(cur + 1)
            }
            Some(NodeKind::Comment) => {
                self.sink
                    .push_comment(self.tape.raw_bytes(n).unwrap_or(&[]))?;
                Ok(cur + 1)
            }
            _ if is_pi => {
                self.sink.push_pi(
                    self.tape.raw_bytes(n).unwrap_or(&[]),
                    self.tape.raw_bytes(nodes[cur + 1]).unwrap_or(&[]),
                )?;
                Ok(cur + 2)
            }
            Some(NodeKind::Element) => {
                self.emit_element(cur, depth, preserve_space)?;
                Ok(self.tape.next_sibling(cur))
            }
            Some(NodeKind::Text) if !in_doc => {
                if !(pretty && n.is_ws_only()) {
                    let tb = self.tape.raw_bytes(n).unwrap_or(&[]);
                    if !self.emit_cdata_if_exact(cur as u32, tb)? {
                        self.sink.push_escaped(tb, false)?;
                    }
                }
                Ok(cur + 1)
            }
            _ => Ok(self.tape.next_sibling(cur)),
        }
    }

    fn emit_document(
        &mut self,
        doc_idx: usize,
        root_tag: &str,
        wrap_multi_root: bool,
    ) -> Result<(), WriteError> {
        let nodes = self.tape.nodes();
        let end = doc_idx
            .saturating_add(nodes[doc_idx].n() as usize)
            .min(nodes.len());
        if !wrap_multi_root {
            let (mut scan, mut elem_count) = (doc_idx + 1, 0usize);
            while scan < end {
                if nodes[scan].kind() == Some(NodeKind::Element) {
                    elem_count += 1;
                }
                scan = if is_pi_at(nodes, scan, end) {
                    scan + 2
                } else {
                    self.tape.next_sibling(scan)
                };
            }
            if elem_count != 1 {
                return Err(WriteError::UnsupportedValue(
                    "XML document must have exactly one root element",
                ));
            }
            let (mut cur, mut emitted) = (doc_idx + 1, false);
            while cur < end {
                cur = self.emit_markup_child((cur, end), 0, (false, false, true), &mut emitted)?;
            }
            return Ok(());
        }

        if matches!(
            self.tape.doc_element_roots(doc_idx),
            DocElemRoots::Single(_)
        ) {
            let (mut cur, mut emitted) = (doc_idx + 1, false);
            while cur < end {
                cur = self.emit_markup_child((cur, end), 0, (false, false, true), &mut emitted)?;
            }
            return Ok(());
        }

        let (mut cur, mut emitted) = (doc_idx + 1, false);
        while cur < end {
            let n = nodes[cur];
            if matches!(n.kind(), Some(NodeKind::Doctype | NodeKind::Comment))
                || is_pi_at(nodes, cur, end)
            {
                cur = self.emit_markup_child((cur, end), 0, (false, false, true), &mut emitted)?;
            } else if n.kind() == Some(NodeKind::Text) && n.is_ws_only() {
                cur += 1;
            } else {
                break;
            }
        }
        if emitted && !self.sink.compact {
            self.sink.push_byte(b'\n')?;
        }

        let mut scan = cur;
        let (mut has_markup, mut has_text, mut has_any) = (false, false, false);
        while scan < end {
            let n = nodes[scan];
            if is_pi_at(nodes, scan, end) {
                (has_markup, has_any, scan) = (true, true, scan + 2);
            } else if matches!(n.kind(), Some(NodeKind::Element | NodeKind::Comment)) {
                (has_markup, has_any, scan) = (true, true, self.tape.next_sibling(scan));
            } else if n.kind() == Some(NodeKind::Text) && !n.is_ws_only() {
                (has_text, has_any, scan) = (true, true, scan + 1);
            } else {
                scan = self.tape.next_sibling(scan);
            }
        }
        let tag = root_tag.as_bytes();
        if !has_any {
            return self.sink.push_tag(b"<", tag, b"/>");
        }
        self.sink.push_tag(b"<", tag, b">")?;
        let pretty = !self.sink.compact && has_markup && !has_text;
        let mut body_emitted = false;
        while cur < end {
            cur =
                self.emit_markup_child((cur, end), 1, (pretty, false, false), &mut body_emitted)?;
        }
        if pretty {
            self.sink.push_indent(0)?;
        }
        self.sink.push_tag(b"</", tag, b">")
    }

    fn check_qname_prefix(&self, elem_idx: u32, name: &[u8]) -> Result<(), WriteError> {
        let Some(colon) = name.iter().position(|&b| b == b':') else {
            return Ok(());
        };
        let pfx = &name[..colon];
        if pfx == b"xml" {
            return Ok(());
        }
        let bound = if let Some(facts) = self.facts {
            facts.namespaces().resolve_in_scope(elem_idx, pfx).is_some()
        } else if let Some(ns) = self.tape.ns_scopes() {
            ns.resolve_in_scope(elem_idx, pfx).is_some()
        } else {
            false
        };
        if !bound {
            return Err(WriteError::UnsupportedValue("unbound XML namespace prefix"));
        }
        Ok(())
    }

    #[inline]
    fn emit_element_attr(
        &mut self,
        elem_idx: u32,
        k_idx: usize,
        v_idx: usize,
        seen_attrs: &mut SmallSeen<'a>,
        elem_preserve: &mut bool,
    ) -> Result<(), WriteError> {
        let nodes = self.tape.nodes();
        let an = self.tape.raw_bytes(nodes[k_idx]).unwrap_or(&[]);
        check_xml_name(an, true)?;
        if an == b"xmlns" || an.starts_with(b"xmlns:") || !seen_attrs.insert(an) {
            return Err(WriteError::UnsupportedValue(
                "invalid or duplicate XML attribute",
            ));
        }
        self.check_qname_prefix(elem_idx, an)?;
        let av = self.tape.raw_bytes(nodes[v_idx]).unwrap_or(&[]);
        if an == b"xml:space" {
            match av {
                b"preserve" => *elem_preserve = true,
                b"default" => *elem_preserve = false,
                _ => {}
            }
        }
        self.sink.push_tag(b" ", an, b"=")?;
        self.sink.push_escaped(av, true)
    }

    fn emit_element(
        &mut self,
        idx: usize,
        depth: usize,
        preserve_space: bool,
    ) -> Result<(), WriteError> {
        if depth > MAX_XML_WRITE_DEPTH {
            return Err(WriteError::UnsupportedValue(
                "XML nesting depth limit exceeded",
            ));
        }
        let nodes = self.tape.nodes();
        let end = idx.saturating_add(nodes[idx].n() as usize).min(nodes.len());
        let tag = nodes
            .get(idx + 1)
            .and_then(|n| self.tape.raw_bytes(*n))
            .ok_or(WriteError::UnsupportedValue("XML element missing tag name"))?;
        check_xml_name(tag, true)?;
        if tag.starts_with(b"xmlns:") {
            return Err(WriteError::UnsupportedValue("illegal xmlns element prefix"));
        }
        self.check_qname_prefix(idx as u32, tag)?;
        self.sink.push_tag(b"<", tag, b"")?;
        self.emit_ns_decls(idx as u32)?;

        let mut attr_end = idx + 2;
        while attr_end + 1 < end
            && nodes[attr_end].role() == Some(NodeRole::Key)
            && nodes[attr_end + 1].kind() == Some(NodeKind::Attr)
        {
            attr_end += 2;
        }
        let (mut elem_preserve, mut seen_attrs) = (preserve_space, SmallSeen::new());
        if !self.sink.sort_keys {
            for k in (idx + 2..attr_end).step_by(2) {
                self.emit_element_attr(idx as u32, k, k + 1, &mut seen_attrs, &mut elem_preserve)?;
            }
        } else {
            let mut attrs: Vec<usize> = (idx + 2..attr_end).step_by(2).collect();
            crate::model::sort_by_cold(&mut attrs, &mut |&ka, &kb| {
                self.tape
                    .raw_bytes(nodes[ka])
                    .cmp(&self.tape.raw_bytes(nodes[kb]))
                    .then_with(|| ka.cmp(&kb))
            });
            for k in attrs {
                self.emit_element_attr(idx as u32, k, k + 1, &mut seen_attrs, &mut elem_preserve)?;
            }
        }
        let mut cur = attr_end;

        let mut nodes_cur = cur;
        let (mut has_markup, mut has_text, mut has_any) = (false, false, false);
        while nodes_cur < end {
            let n = nodes[nodes_cur];
            if is_pi_at(nodes, nodes_cur, end) {
                (has_markup, has_any, nodes_cur) = (true, true, nodes_cur + 2);
            } else if matches!(n.kind(), Some(NodeKind::Element | NodeKind::Comment)) {
                (has_markup, has_any, nodes_cur) = (true, true, self.tape.next_sibling(nodes_cur));
            } else if n.kind() == Some(NodeKind::Text) {
                (has_text, has_any, nodes_cur) = (has_text || !n.is_ws_only(), true, nodes_cur + 1);
            } else {
                nodes_cur = self.tape.next_sibling(nodes_cur);
            }
        }
        if !has_any {
            return self.sink.push_bytes(b"/>");
        }
        self.sink.push_byte(b'>')?;
        let pretty = !self.sink.compact && !elem_preserve && has_markup && !has_text;
        let mut emitted = false;
        while cur < end {
            cur = self.emit_markup_child(
                (cur, end),
                depth + 1,
                (pretty, elem_preserve, false),
                &mut emitted,
            )?;
        }
        if pretty {
            self.sink.push_indent(depth)?;
        }
        self.sink.push_tag(b"</", tag, b">")
    }

    fn emit_cdata_if_exact(&mut self, node_idx: u32, text: &[u8]) -> Result<bool, WriteError> {
        let Some(facts) = self.facts.filter(|_| !text.contains(&b'\r')) else {
            return Ok(false);
        };
        let mut matched = None;
        for e in facts.facts_for(node_idx) {
            if let FactKind::XmlCdata(sp) = e.kind
                && let Some(b) = facts.resolve_span(sp, self.tape.src())
                && matched.replace(b).is_some()
            {
                return Ok(false);
            }
        }
        if matched == Some(text) {
            self.sink.push_cdata(text)?;
            return Ok(true);
        }
        Ok(false)
    }

    fn emit_data_root(&mut self, root_tag: &str) -> Result<(), WriteError> {
        let nodes = self.tape.nodes();
        let Some(&root) = nodes.first() else {
            return self.sink.push_tag(b"<", root_tag.as_bytes(), b"/>");
        };
        if root.kind() == Some(NodeKind::Object) {
            let end = (root.n() as usize).min(nodes.len());
            if 1 < end {
                let vi = self.tape.next_sibling(1);
                if vi < end
                    && self.tape.next_sibling(vi) >= end
                    && nodes[vi].kind() != Some(NodeKind::Array)
                {
                    let key = decode_tape_str(self.tape, nodes[1], &mut self.scratch).to_vec();
                    if check_xml_name(&key, false).is_ok() {
                        return self.emit_named_data(&key, vi, 0, true);
                    }
                }
            }
        }
        self.emit_named_data(root_tag.as_bytes(), 0, 0, true)
    }

    #[inline]
    fn emit_obj_field(&mut self, ki: usize, vi: usize, depth: usize) -> Result<(), WriteError> {
        let kn = self.tape.nodes()[ki];
        self.sink.push_indent_noflush(depth);
        if (kn.flags() & node_flags::NEEDS_DECODE) == 0 {
            let k = self.tape.raw_bytes(kn).unwrap_or(&[]);
            self.emit_named_data(k, vi, depth, false)
        } else {
            let k = decode_tape_str(self.tape, kn, &mut self.scratch).to_vec();
            self.emit_named_data(&k, vi, depth, false)
        }
    }

    fn emit_named_data(
        &mut self,
        tag: &[u8],
        idx: usize,
        depth: usize,
        wrap_array: bool,
    ) -> Result<(), WriteError> {
        check_xml_name(tag, false)?;
        self.emit_named_data_checked(tag, idx, depth, wrap_array)
    }

    fn emit_named_data_checked(
        &mut self,
        tag: &[u8],
        idx: usize,
        depth: usize,
        wrap_array: bool,
    ) -> Result<(), WriteError> {
        if depth > MAX_XML_WRITE_DEPTH {
            return Err(WriteError::UnsupportedValue(
                "XML nesting depth limit exceeded",
            ));
        }
        let nodes = self.tape.nodes();
        let node = nodes[idx];
        match node.kind() {
            Some(NodeKind::Array) => {
                let end = idx.saturating_add(node.n() as usize).min(nodes.len());
                if idx + 1 >= end {
                    return Err(WriteError::UnsupportedValue(EMPTY_LIST_ERR));
                }
                if wrap_array {
                    self.sink.push_tag(b"<", tag, b">")?;
                }
                let (mut cur, mut first) = (idx + 1, true);
                while cur < end {
                    if wrap_array {
                        self.sink.push_indent_noflush(depth + 1);
                        self.emit_named_data_checked(b"item", cur, depth + 1, true)?;
                    } else {
                        if !first {
                            self.sink.push_indent_noflush(depth);
                        }
                        self.emit_named_data_checked(tag, cur, depth, true)?;
                    }
                    first = false;
                    cur = self.tape.next_sibling(cur);
                }
                if wrap_array {
                    self.sink.push_indent_noflush(depth);
                    self.sink.push_tag(b"</", tag, b">")?;
                }
                Ok(())
            }
            Some(NodeKind::Object) => {
                let end = idx.saturating_add(node.n() as usize).min(nodes.len());
                if idx + 1 >= end || self.tape.next_sibling(idx + 1) >= end {
                    return self.sink.push_tag(b"<", tag, b"/>");
                }
                self.sink.push_tag(b"<", tag, b">")?;
                if !self.sink.sort_keys {
                    for_each_obj_pair(self.tape, idx, |ki, vi| {
                        self.emit_obj_field(ki, vi, depth + 1)
                    })?;
                } else {
                    for (ki, vi) in collect_obj_pairs_sorted(
                        self.tape,
                        idx,
                        true,
                        &mut self.scratch,
                        &mut self.scratch2,
                    ) {
                        self.emit_obj_field(ki, vi, depth + 1)?;
                    }
                }
                self.sink.push_indent_noflush(depth);
                self.sink.push_tag(b"</", tag, b">")
            }
            Some(NodeKind::Null) => self.sink.push_tag(b"<", tag, b"/>"),
            _ => self.sink.emit_wrapped(tag, |s| {
                if write_tape_num_bool(node, true, &mut s.buf)
                    || write_tape_temporal(node, true, &mut s.buf)
                {
                    return Ok(());
                }
                match node.kind() {
                    Some(NodeKind::Number) => {
                        s.buf
                            .extend_from_slice(self.tape.raw_bytes(node).unwrap_or(b"0"));
                        Ok(())
                    }
                    Some(NodeKind::Float) => s.push_f64(f64::from_bits(node.lo())),
                    Some(NodeKind::Bytes) => {
                        encode_base64_std_sink(
                            self.tape.raw_bytes(node).unwrap_or(&[]),
                            &mut s.buf,
                        );
                        Ok(())
                    }
                    Some(NodeKind::String | NodeKind::Text) => {
                        if (node.flags() & node_flags::NEEDS_DECODE) == 0 {
                            s.push_escaped_noflush(self.tape.raw_bytes(node).unwrap_or(&[]), false)
                        } else {
                            self.scratch.clear();
                            let _ = self.tape.decode_string(node, &mut self.scratch);
                            s.push_escaped_noflush(&self.scratch, false)
                        }
                    }
                    _ => Ok(()),
                }
            }),
        }
    }
}

/// Streaming XML 1.0 + Namespaces document writer implementing [`FormatWriter`].
#[derive(Debug, Clone)]
pub struct XmlWriter {
    opts: XmlWriteOptions,
    bytes_written: u64,
}

impl XmlWriter {
    /// Creates a new [`XmlWriter`] from shared [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        Self::with_options(XmlWriteOptions {
            base: opts,
            ..Default::default()
        })
    }

    /// Creates a new [`XmlWriter`] with full [`XmlWriteOptions`].
    pub fn with_options(opts: XmlWriteOptions) -> Result<Self, WriteError> {
        validate_xml_opts(&opts)?;
        Ok(Self {
            opts,
            bytes_written: 0,
        })
    }

    fn write_doc(
        &mut self,
        out: &mut dyn ByteWrite,
        dropped_facts: FactMask,
        body: impl FnOnce(&mut XmlSink<'_, '_>) -> Result<(), WriteError>,
    ) -> Result<WriteReport, WriteError> {
        let (base, decl) = (&self.opts.base, self.opts.xml_declaration);
        emit_writer_doc(
            out,
            base,
            &mut self.bytes_written,
            FLUSH_THRESHOLD,
            FLUSH_THRESHOLD,
            |buf| {
                let mut sink = XmlSink::new(buf, base);
                sink.push_xml_decl(decl)?;
                body(&mut sink)?;
                sink.push_byte(b'\n')?;
                Ok(dropped_facts)
            },
        )
    }
}

impl FormatWriter for XmlWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Xml
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let dropped = present_facts(tape, facts) - FormatId::Xml.caps().native_facts;
        let root_tag = self.opts.root_tag.clone();
        let wrap_multi_root = self.opts.wrap_multi_root;
        self.write_doc(out, dropped, |sink| {
            let mut em = XmlTapeEmitter::new(tape, facts, sink);
            match tape.nodes().first().and_then(|n| n.kind()) {
                Some(NodeKind::Document) => em.emit_document(0, &root_tag, wrap_multi_root),
                Some(NodeKind::Element) => em.emit_element(0, 0, false),
                _ => em.emit_data_root(&root_tag),
            }
        })
    }

    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let tape = scalar_to_tape(value, true)?;
        let root_tag = self.opts.root_tag.clone();
        self.write_doc(out, FactMask::NONE, |sink| {
            XmlTapeEmitter::new(&tape, None, sink).emit_named_data(root_tag.as_bytes(), 0, 0, true)
        })
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        finish_report(out, self.bytes_written)
    }
}

/// Streaming columnar XML 1.0 batch writer implementing [`FormatBatchWriter`], emitting
/// `<rows><row><col>...</col></row>...</rows>`.
#[cfg(feature = "__columnar")]
#[derive(Debug, Clone)]
pub struct XmlBatchWriter {
    opts: XmlWriteOptions,
    cols: BatchColLayout,
    started: bool,
    finished: bool,
    bytes_written: u64,
}

#[cfg(feature = "__columnar")]
impl XmlBatchWriter {
    /// Creates a new [`XmlBatchWriter`] from shared [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        Self::with_options(XmlWriteOptions {
            base: opts,
            root_tag: String::from("rows"),
            ..XmlWriteOptions::default()
        })
    }

    /// Creates a new [`XmlBatchWriter`] with full [`XmlWriteOptions`].
    pub fn with_options(opts: XmlWriteOptions) -> Result<Self, WriteError> {
        validate_xml_opts(&opts)?;
        Ok(Self {
            opts,
            cols: BatchColLayout::default(),
            started: false,
            finished: false,
            bytes_written: 0,
        })
    }

    fn ensure_cols(&mut self, column_names: &[&str], ncols: usize) -> Result<(), WriteError> {
        self.cols
            .ensure_validated(column_names, ncols, self.opts.base.sort_keys, |name| {
                check_xml_name(name.as_bytes(), false)
            })?;
        Ok(())
    }

    fn with_sink(
        &mut self,
        out: &mut dyn ByteWrite,
        f: impl FnOnce(&mut Self, &mut XmlSink<'_, '_>) -> Result<(), WriteError>,
    ) -> Result<(), WriteError> {
        let mut buf =
            BufferedWriteSink::new(out, &self.opts.base, FLUSH_THRESHOLD, FLUSH_THRESHOLD);
        let mut sink = XmlSink::new(&mut buf, &self.opts.base);
        if !self.started {
            sink.push_xml_decl(self.opts.xml_declaration)?;
            sink.push_tag(b"<", self.opts.root_tag.as_bytes(), b">")?;
            self.started = true;
        }
        f(self, &mut sink)?;
        buf.flush()?;
        self.bytes_written += buf.written;
        Ok(())
    }
}

#[cfg(feature = "__columnar")]
impl FormatBatchWriter for XmlBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Xml
    }

    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if self.finished {
            return Err(WriteError::BadOption(
                "cannot begin finished XmlBatchWriter",
            ));
        }
        self.ensure_cols(column_names, column_names.len().max(schema.len()))?;
        self.with_sink(out, |_, _| Ok(()))
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if self.finished {
            return Err(WriteError::BadOption(
                "cannot write to finished XmlBatchWriter",
            ));
        }
        let ncols = batch.columns.len();
        self.ensure_cols(&[], ncols)?;
        let sel = batch.sel.as_deref();
        self.with_sink(out, |this, sink| {
            for row in 0..batch.len() {
                let phys = sel.map_or(row, |s| s[row] as usize);
                sink.push_indent(1)?;
                sink.emit_wrapped(this.opts.row_tag.as_bytes(), |s| {
                    for &ci in &this.cols.order {
                        if ci < ncols
                            && let Some((col, r)) = unwrap_dict(
                                &batch.columns[ci],
                                phys,
                                MAX_XML_WRITE_DEPTH,
                                "XML dictionary nesting depth limit exceeded",
                            )?
                        {
                            let tape = scalar_to_tape(&col.slice_row_typed_scalar(r), true)?;
                            s.push_indent(2)?;
                            XmlTapeEmitter::new(&tape, None, s).emit_named_data(
                                this.cols.names[ci].as_bytes(),
                                0,
                                2,
                                false,
                            )?;
                        }
                    }
                    s.push_indent(1)
                })?;
            }
            Ok(())
        })
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        if self.finished {
            return Ok(WriteReport {
                bytes_written: self.bytes_written,
                dropped_facts: FactMask::NONE,
            });
        }
        self.with_sink(out, |this, sink| {
            sink.push_indent(0)?;
            sink.push_tag(b"</", this.opts.root_tag.as_bytes(), b">\n")
        })?;
        self.finished = true;
        finish_report(out, self.bytes_written)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{DemandSink, TapeSink, hash_name16, node_ns, pack_element_lo};

    #[test]
    fn wrap_multi_root_preserves_doctype_after_prolog_comment() {
        let mut sink = TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_scalar_bytes(regs, b" c ", NodeKind::Comment, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"html", NodeKind::Doctype, NodeRole::Value, 0);
        for (tag, text) in [(b"p".as_slice(), b"a".as_slice()), (b"p", b"b")] {
            (regs, _) = sink.on_open(
                regs,
                pack_element_lo(0, 0, node_ns::NONE, hash_name16(tag)),
                NodeKind::Element,
                NodeRole::Value,
            );
            (regs, _) = sink.on_scalar_bytes(regs, tag, NodeKind::String, NodeRole::Key, 0);
            (regs, _) = sink.on_scalar_bytes(regs, text, NodeKind::Text, NodeRole::Value, 0);
            (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        }
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let tape = sink.finish(0).unwrap();

        let opts = XmlWriteOptions {
            base: WriteOptions {
                compact: true,
                ..WriteOptions::default()
            },
            root_tag: String::from("document"),
            wrap_multi_root: true,
            ..XmlWriteOptions::default()
        };
        let mut writer = XmlWriter::with_options(opts).unwrap();
        let mut out = Vec::new();
        writer.write_tree(&tape, None, &mut out).unwrap();
        let xml = core::str::from_utf8(&out).unwrap();
        assert_eq!(
            xml,
            "<!-- c --><!DOCTYPE html><document><p>a</p><p>b</p></document>\n"
        );
    }
}
