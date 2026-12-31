//! Streaming HTML5 serializer implementing [`crate::model::write::FormatWriter`] directly over
//! [`crate::host::ByteWrite`] (`no_std + alloc`, zero `unsafe`, zero recursion).

#![forbid(unsafe_code)]

use alloc::vec::Vec;

use super::atoms::{MATHML_NS_URI, SVG_NS_URI, TagAtom, XLINK_NS_URI};
use super::tokenizer::{is_html_ws, is_tag_delimiter};
use crate::host::{ByteWrite, IoError};
use crate::model::facts::{FactKind, FactMask, TreeFacts};
use crate::model::format::FormatId;
use crate::model::write::{
    BufferedWriteSink, FormatWriter, WriteError, WriteOptions, WriteReport,
    collect_obj_pairs_sorted, decode_tape_str_bytes, emit_writer_doc, escape_html, finish_report,
    for_each_ns_decl, present_facts, validate_indent, write_f64_display_bytes, write_single_doc,
    write_tape_num_bool, write_tape_temporal,
};
use crate::model::{NodeKind, NodeRole, TreeTape, node_flags, node_ns};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{ScalarValue, VectorBatch};
#[cfg(feature = "__columnar")]
use crate::model::write::{BatchColLayout, FormatBatchWriter, format_scalar_json, scalar_to_tape};

const FLUSH_THRESHOLD: usize = 32 * 1024;
const MAX_SCALAR_DEPTH: usize = 512;

/// Shared HTML text/attribute escaper (`&`, `<`/`>` or `"`, and optionally U+00A0 -> `&nbsp;`).
pub(crate) fn write_html_escaped(
    out: &mut impl ByteWrite,
    bytes: &[u8],
    is_attr: bool,
    escape_nbsp: bool,
) -> Result<(), IoError> {
    escape_html(out, bytes, is_attr, !is_attr, escape_nbsp)
}

/// Escapes `&`, `"`, `<`, and `>` (and optionally U+00A0 -> `&nbsp;`) for attribute values in
/// contexts like `<noscript>` where raw `<`/`>` can cause scripting-differential mXSS.
pub(crate) fn write_html_escaped_all(
    out: &mut impl ByteWrite,
    bytes: &[u8],
    escape_nbsp: bool,
) -> Result<(), IoError> {
    escape_html(out, bytes, true, true, escape_nbsp)
}

/// Returns `true` if `name` is safe to serialize as an HTML attribute name without markup or
/// control-character injection (strict `< 0x20 | 0x7F` + HTML delimiters rule).
#[inline]
pub(crate) fn is_valid_html_attr_name(name: &[u8]) -> bool {
    !name.is_empty()
        && !name.iter().any(|&b| {
            b < 0x20
                || b == 0x7F
                || is_html_ws(b)
                || matches!(b, b'<' | b'>' | b'/' | b'=' | b'"' | b'\'')
        })
}

/// Returns `true` if `name` is safe to serialize as an HTML tag name without markup injection.
#[inline]
pub(crate) fn is_valid_html_tag_name(name: &[u8]) -> bool {
    name.first().is_some_and(u8::is_ascii_alphabetic) && is_valid_html_attr_name(name)
}

/// Streaming HTML5 serializer targeting any [`ByteWrite`] (`FormatWriter`).
#[derive(Debug, Clone)]
pub struct HtmlWriter {
    opts: WriteOptions,
    bytes_written: u64,
}

impl HtmlWriter {
    /// Creates a new [`HtmlWriter`] with the given [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        validate_indent(&opts)?;
        Ok(Self {
            opts,
            bytes_written: 0,
        })
    }
}

/// Serializes `tape` (with optional [`TreeFacts`]) as HTML5 bytes into a newly allocated [`Vec`].
pub fn write_html(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    opts: &WriteOptions,
) -> Result<Vec<u8>, WriteError> {
    let mut out = Vec::with_capacity(tape.src().len().max(64));
    write_single_doc(HtmlWriter::new(opts.clone())?, tape, facts, &mut out)?;
    Ok(out)
}

impl FormatWriter for HtmlWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Html
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let present = present_facts(tape, facts);
        let mut dropped = present - FormatId::Html.caps().native_facts;
        if present.contains(FactMask::XML_CDATA) {
            dropped.insert(FactMask::XML_CDATA);
        }
        let opts = &self.opts;
        let sort_keys = opts.sort_keys;
        emit_writer_doc(
            out,
            opts,
            &mut self.bytes_written,
            4096,
            FLUSH_THRESHOLD,
            |sink| Ok(dropped | serialize_tape(tape, facts, sort_keys, sink)?),
        )
    }

    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let tape = scalar_to_tape(value, false)?;
        self.write_tree(&tape, None, out)
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        finish_report(out, self.bytes_written)
    }
}

fn push_html_escaped(
    sink: &mut BufferedWriteSink<'_>,
    bytes: &[u8],
    is_attr: bool,
) -> Result<(), WriteError> {
    write_html_escaped(&mut sink.buf, bytes, is_attr, true)?;
    sink.flush_if_full()
}

fn push_html_attr_val(
    sink: &mut BufferedWriteSink<'_>,
    bytes: &[u8],
    in_noscript: bool,
) -> Result<(), WriteError> {
    if in_noscript {
        write_html_escaped_all(&mut sink.buf, bytes, true)?;
    } else {
        write_html_escaped(&mut sink.buf, bytes, true, true)?;
    }
    sink.push_byte(b'"')
}

#[inline]
fn emit_html_attr<'a>(
    sink: &mut BufferedWriteSink<'_>,
    k: &'a [u8],
    val: &[u8],
    in_noscript: bool,
    seen_xmlns: &mut Vec<&'a [u8]>,
) -> Result<(), WriteError> {
    if !is_valid_html_attr_name(k) {
        return Err(WriteError::UnsupportedValue("invalid HTML attribute name"));
    }
    if k == b"xmlns" || k.starts_with(b"xmlns:") {
        seen_xmlns.push(k);
    }
    sink.push_wrapped(b" ", k, b"=\"")?;
    push_html_attr_val(sink, val, in_noscript)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ScriptTagMatch {
    Close,
    EscapedClose,
    DoubleStart,
    DoubleEnd,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum ScriptState {
    #[default]
    Data,
    LessThan,
    EscapeStart,
    EscapeStartDash,
    Escaped,
    EscapedDash(bool),
    EscapedLessThan,
    DoubleEscaped,
    DoubleEscapedDash(bool),
    DoubleEscapedLessThan,
    TagMatch(ScriptTagMatch, u8),
}

impl ScriptState {
    #[inline]
    const fn is_double_escaped(self) -> bool {
        matches!(
            self,
            Self::DoubleEscaped
                | Self::DoubleEscapedDash(_)
                | Self::DoubleEscapedLessThan
                | Self::TagMatch(ScriptTagMatch::DoubleEnd, _)
        )
    }
}

#[derive(Default)]
struct WriteFrame<'a> {
    tag: &'a [u8],
    end: usize,
    cur: usize,
    depth: usize,
    raw_text: bool,
    raw_atom: TagAtom,
    in_noscript: bool,
    script_state: ScriptState,
    raw_tail: [u8; 16],
    raw_tail_len: u8,
    preserve_ws: bool,
    pretty_children: bool,
    emitted_any: bool,
}

fn emit_sanitized_fact_comment(
    raw: &[u8],
    in_noscript: bool,
    sink: &mut BufferedWriteSink<'_>,
) -> Result<bool, WriteError> {
    if in_noscript && contains_ci_closing_tag(raw, b"noscript") {
        return Ok(false);
    }
    let mut clean = Vec::with_capacity(raw.len() + 2);
    let mut prev_dash = false;
    for &b in raw {
        let c = if b == 0 { b' ' } else { b };
        if c == b'-' && prev_dash {
            clean.push(b' ');
        }
        clean.push(c);
        prev_dash = c == b'-';
    }
    if clean.starts_with(b">") || clean.starts_with(b"->") {
        clean.insert(0, b' ');
    }
    if clean.ends_with(b"-") {
        clean.push(b' ');
    }
    sink.push_wrapped(b"<!--", &clean, b"-->")?;
    Ok(true)
}

fn emit_fact_comments_for(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    idx: usize,
    indent: Option<usize>,
    in_noscript: bool,
    sink: &mut BufferedWriteSink<'_>,
    emitted: &mut usize,
) -> Result<bool, WriteError> {
    let Some(f) = facts else { return Ok(false) };
    let Ok(ni) = u32::try_from(idx) else {
        return Ok(false);
    };
    let mut wrote = false;
    for e in f.facts_for(ni) {
        if let FactKind::Comment(sp) = e.kind
            && let Some(raw) = f.resolve_span(sp, tape.src())
        {
            if let Some(d) = indent {
                sink.push_indent(d)?;
            }
            if emit_sanitized_fact_comment(raw, in_noscript, sink)? {
                *emitted += 1;
                wrote = true;
            }
        }
    }
    Ok(wrote)
}

#[allow(clippy::too_many_arguments)]
fn emit_element_ns_decls(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    elem_idx: u32,
    tag: &[u8],
    is_html: bool,
    seen_xmlns: &[&[u8]],
    in_noscript: bool,
    sink: &mut BufferedWriteSink<'_>,
) -> Result<(), WriteError> {
    for_each_ns_decl(tape, facts, elem_idx, true, |prefix, is_default, uri| {
        if is_default {
            if (is_html && uri.is_empty())
                || (uri == SVG_NS_URI && tag.eq_ignore_ascii_case(b"svg"))
                || (uri == MATHML_NS_URI && tag.eq_ignore_ascii_case(b"math"))
                || seen_xmlns.contains(&b"xmlns".as_slice())
            {
                return Ok(());
            }
            sink.push_bytes(b" xmlns=\"")?;
        } else {
            let Some(pfx) = prefix.filter(|p| !p.is_empty()) else {
                return Ok(());
            };
            if (!is_html && pfx == b"xlink" && uri == XLINK_NS_URI)
                || !is_valid_html_attr_name(pfx)
                || seen_xmlns
                    .iter()
                    .any(|k| k.strip_prefix(b"xmlns:").is_some_and(|rest| rest == pfx))
            {
                return Ok(());
            }
            sink.push_wrapped(b" xmlns:", pfx, b"=\"")?;
        }
        push_html_attr_val(sink, uri, in_noscript)
    })
}

fn serialize_tape(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    sort_keys: bool,
    sink: &mut BufferedWriteSink<'_>,
) -> Result<FactMask, WriteError> {
    let nodes = tape.nodes();
    let Some(&first) = nodes.first() else {
        return Ok(FactMask::NONE);
    };
    let total_fact_comments = facts.map_or(0, |f| {
        f.entries()
            .iter()
            .filter(|e| {
                matches!(e.kind, FactKind::Comment(_))
                    && nodes.get(e.node as usize).and_then(|n| n.kind()) != Some(NodeKind::Comment)
            })
            .count()
    });
    let mut emitted_fact_comments = 0usize;
    let mut dropped_extra = FactMask::NONE;
    let mut stack: Vec<WriteFrame<'_>> = Vec::with_capacity(32);
    let mut attrs_buf: Vec<(&[u8], usize)> = Vec::new();
    match first.kind() {
        Some(NodeKind::Document | NodeKind::Element) => {
            let is_doc = first.kind() == Some(NodeKind::Document);
            let end = (first.n().max(1) as usize).min(nodes.len());
            let mut emitted = false;
            if is_doc
                && !nodes[1..end]
                    .iter()
                    .any(|n| n.kind() == Some(NodeKind::Doctype))
                && let Some(f) = facts
            {
                for e in f.facts_for(0) {
                    if let FactKind::XmlDoctype(span) = e.kind
                        && let Some(raw) = f.resolve_span(span, tape.src())
                    {
                        emit_doctype_raw(raw, sink)?;
                        emitted = true;
                    }
                }
            }
            if is_doc
                && emit_fact_comments_for(
                    tape,
                    facts,
                    0,
                    (!sink.compact && emitted).then_some(0),
                    false,
                    sink,
                    &mut emitted_fact_comments,
                )?
            {
                emitted = true;
            }
            stack.push(WriteFrame {
                end,
                cur: usize::from(is_doc),
                pretty_children: !sink.compact,
                emitted_any: emitted,
                ..Default::default()
            });
        }
        _ => {
            serialize_data_tape(tape, facts, sort_keys, sink, &mut emitted_fact_comments)?;
            let mut extra = FactMask::NONE;
            if emitted_fact_comments < total_fact_comments {
                extra.insert(FactMask::COMMENT);
            }
            if let Some(f) = facts {
                extra |= f.mask()
                    & (FactMask::XML_NAMESPACE
                        | FactMask::XML_DOCTYPE
                        | FactMask::XML_PI
                        | FactMask::XML_ATTR);
            }
            return Ok(extra);
        }
    }

    while let Some(top) = stack.len().checked_sub(1) {
        if stack[top].cur >= stack[top].end {
            let done = stack.pop().expect("frame");
            if done.raw_text
                && done.raw_atom == TagAtom::Script
                && done.script_state.is_double_escaped()
            {
                return Err(WriteError::UnsupportedValue(
                    "HTML script content leaves unclosed double-escaped comment",
                ));
            }
            if !done.tag.is_empty() && done.raw_atom != TagAtom::Plaintext {
                sink.indent_if(
                    done.pretty_children && done.emitted_any && !done.preserve_ws,
                    done.depth,
                )?;
                sink.push_wrapped(b"</", done.tag, b">")?;
            }
            continue;
        }
        let frame = &mut stack[top];
        let idx = frame.cur;
        let node = nodes[idx];
        let child_depth = if frame.tag.is_empty() {
            0
        } else {
            frame.depth + 1
        };
        let (raw_text, preserve_ws, pretty_parent, had_prev, in_noscript) = (
            frame.raw_text,
            frame.preserve_ws,
            frame.pretty_children,
            frame.emitted_any,
            frame.in_noscript,
        );
        let indent_child = pretty_parent && !preserve_ws && (had_prev || !frame.tag.is_empty());

        let is_pi = node.kind() == Some(NodeKind::String)
            && node.role() == Some(NodeRole::Key)
            && idx + 1 < frame.end
            && nodes[idx + 1].kind() == Some(NodeKind::Pi);
        if raw_text
            && (is_pi
                || matches!(
                    node.kind(),
                    Some(NodeKind::Doctype | NodeKind::Comment | NodeKind::Element)
                ))
        {
            return Err(WriteError::UnsupportedValue(
                "HTML rawtext element cannot contain non-text nodes",
            ));
        }
        match node.kind() {
            Some(NodeKind::Doctype) => {
                frame.cur = idx + 1;
                sink.indent_if(pretty_parent && had_prev, child_depth)?;
                emit_doctype_raw(tape.raw_bytes(node).unwrap_or(b"DOCTYPE html"), sink)?;
                frame.emitted_any = true;
            }
            Some(NodeKind::Comment) => {
                frame.cur = idx + 1;
                let body = tape.raw_bytes(node).unwrap_or(&[]);
                validate_html_comment(body, in_noscript)?;
                sink.indent_if(indent_child, child_depth)?;
                sink.push_wrapped(b"<!--", body, b"-->")?;
                frame.emitted_any = true;
            }
            _ if is_pi => {
                frame.cur = idx + 2;
                let target = tape.raw_bytes(node).unwrap_or(&[]);
                let data = tape.raw_bytes(nodes[idx + 1]).unwrap_or(&[]);
                validate_html_pi(target, data, in_noscript)?;
                sink.indent_if(indent_child, child_depth)?;
                sink.push_wrapped(b"<?", target, b"")?;
                sink.push_wrapped(if data.is_empty() { b"" } else { b" " }, data, b"?>")?;
                frame.emitted_any = true;
            }
            Some(NodeKind::Text) => {
                frame.cur = idx + 1;
                if let Some(raw) = tape.raw_bytes(node)
                    && !(!preserve_ws && pretty_parent && node.is_ws_only())
                {
                    if raw_text {
                        validate_rawtext_chunk(frame, raw)?;
                        sink.push_bytes(raw)?;
                    } else if (node.flags() & node_flags::IS_RAW_HTML) != 0 && !in_noscript {
                        sink.indent_if(indent_child, child_depth)?;
                        sink.push_bytes(raw)?;
                    } else {
                        push_html_escaped(sink, raw, false)?;
                    }
                    frame.emitted_any = true;
                }
            }
            Some(NodeKind::Element) => {
                let elem_end = idx
                    .saturating_add(node.n().max(1) as usize)
                    .min(nodes.len());
                frame.cur = elem_end;
                let tag = nodes
                    .get(idx + 1)
                    .and_then(|&n| tape.raw_bytes(n))
                    .unwrap_or(b"");
                if frame.tag.is_empty()
                    && tag.eq_ignore_ascii_case(b"frontmatter")
                    && !node.is_html_ns()
                {
                    dropped_extra.insert(FactMask::FRONTMATTER);
                    continue;
                }
                frame.emitted_any = true;
                if !is_valid_html_tag_name(tag) {
                    return Err(WriteError::UnsupportedValue("invalid HTML tag name"));
                }
                let is_html = node.is_html_ns() || node.ns_id() == node_ns::NONE;
                let atom = if is_html {
                    TagAtom::from_ascii_ci(tag)
                } else {
                    TagAtom::Other
                };
                if is_html && atom == TagAtom::Plaintext && stack.iter().any(|f| f.cur < f.end) {
                    return Err(WriteError::UnsupportedValue(
                        "HTML plaintext element cannot precede sibling nodes",
                    ));
                }
                let child_in_noscript = in_noscript || (is_html && atom == TagAtom::Noscript);
                let _ = emit_fact_comments_for(
                    tape,
                    facts,
                    idx,
                    indent_child.then_some(child_depth),
                    in_noscript,
                    sink,
                    &mut emitted_fact_comments,
                )?;
                sink.indent_if(indent_child, child_depth)?;
                sink.push_wrapped(b"<", tag, b"")?;
                let fc = tape.first_content(idx as u32).min(elem_end);
                let mut seen_xmlns: Vec<&[u8]> = Vec::new();
                let mut acur = idx + 2;
                if sort_keys {
                    attrs_buf.clear();
                    while acur + 1 < fc {
                        if let Some(k) = tape.raw_bytes(nodes[acur]) {
                            attrs_buf.push((k, acur + 1));
                        }
                        acur += 2;
                    }
                    if attrs_buf.len() > 1 {
                        crate::model::sort_by_cold(&mut attrs_buf, &mut |a, b| a.0.cmp(b.0));
                    }
                    for &(k, vi) in &attrs_buf {
                        emit_html_attr(
                            sink,
                            k,
                            tape.raw_bytes(nodes[vi]).unwrap_or(&[]),
                            child_in_noscript,
                            &mut seen_xmlns,
                        )?;
                    }
                } else {
                    while acur + 1 < fc {
                        if let Some(k) = tape.raw_bytes(nodes[acur]) {
                            emit_html_attr(
                                sink,
                                k,
                                tape.raw_bytes(nodes[acur + 1]).unwrap_or(&[]),
                                child_in_noscript,
                                &mut seen_xmlns,
                            )?;
                        }
                        acur += 2;
                    }
                }
                emit_element_ns_decls(
                    tape,
                    facts,
                    idx as u32,
                    tag,
                    is_html,
                    &seen_xmlns,
                    child_in_noscript,
                    sink,
                )?;
                sink.push_byte(b'>')?;
                if is_html && atom.is_serialize_void() {
                    continue;
                }
                if is_html
                    && matches!(atom, TagAtom::Pre | TagAtom::Textarea | TagAtom::Listing)
                    && fc < elem_end
                    && nodes[fc].kind() == Some(NodeKind::Text)
                    && tape
                        .raw_bytes(nodes[fc])
                        .is_some_and(|b| b.starts_with(b"\n"))
                {
                    sink.push_byte(b'\n')?;
                }
                let child_preserve = preserve_ws || (is_html && atom.preserves_ws());
                stack.push(WriteFrame {
                    tag,
                    end: elem_end,
                    cur: fc,
                    depth: child_depth,
                    raw_text: is_html && atom.is_raw_serialize(),
                    raw_atom: if is_html { atom } else { TagAtom::Other },
                    in_noscript: child_in_noscript,
                    preserve_ws: child_preserve,
                    pretty_children: !sink.compact
                        && !child_preserve
                        && should_pretty_children(tape, fc, elem_end),
                    ..Default::default()
                });
            }
            _ => frame.cur = tape.next_sibling(idx),
        }
    }
    if emitted_fact_comments < total_fact_comments {
        dropped_extra.insert(FactMask::COMMENT);
    }
    Ok(dropped_extra)
}

fn should_pretty_children(tape: &TreeTape<'_>, first_content: usize, elem_end: usize) -> bool {
    let nodes = tape.nodes();
    let (mut cur, mut saw_elem) = (first_content, false);
    while cur < elem_end {
        let n = nodes[cur];
        match n.kind() {
            Some(NodeKind::Element) => {
                if n.is_html_ns() || n.ns_id() == node_ns::NONE {
                    let tag = nodes
                        .get(cur + 1)
                        .and_then(|&tn| tape.raw_bytes(tn))
                        .unwrap_or(b"");
                    if !TagAtom::from_ascii_ci(tag).is_pretty_block() {
                        return false;
                    }
                }
                saw_elem = true;
                cur = cur.saturating_add(n.n().max(1) as usize);
            }
            Some(NodeKind::Text) if !n.is_ws_only() => return false,
            _ => cur = tape.next_sibling(cur),
        }
    }
    saw_elem
}

fn contains_ci_closing_tag(haystack: &[u8], tag: &[u8]) -> bool {
    let need = 2 + tag.len();
    if haystack.len() <= need {
        return false;
    }
    let mut cur = 0;
    while let Some(off) = memchr::memchr(b'<', &haystack[cur..]) {
        cur += off;
        if cur + need < haystack.len()
            && haystack[cur + 1] == b'/'
            && haystack[cur + 2..cur + need].eq_ignore_ascii_case(tag)
            && is_tag_delimiter(haystack[cur + need])
        {
            return true;
        }
        cur += 1;
    }
    false
}

fn advance_script_state(state: &mut ScriptState, slice: &[u8]) -> Result<(), WriteError> {
    use ScriptState::*;
    use ScriptTagMatch as M;
    let mut i = 0;
    while i < slice.len() {
        match *state {
            Data => {
                let Some(off) = memchr::memchr(b'<', &slice[i..]) else {
                    break;
                };
                i += off + 1;
                *state = LessThan;
                continue;
            }
            Escaped | DoubleEscaped => {
                let Some(off) = memchr::memchr2(b'<', b'-', &slice[i..]) else {
                    break;
                };
                i += off;
                let dbl = *state == DoubleEscaped;
                *state = match (dbl, slice[i] == b'<') {
                    (false, true) => EscapedLessThan,
                    (false, false) => EscapedDash(false),
                    (true, true) => DoubleEscapedLessThan,
                    (true, false) => DoubleEscapedDash(false),
                };
                i += 1;
                continue;
            }
            _ => {}
        }
        let b = slice[i];
        match *state {
            LessThan => match b {
                b'!' => (*state, i) = (EscapeStart, i + 1),
                b'/' => (*state, i) = (TagMatch(M::Close, 0), i + 1),
                _ => *state = Data,
            },
            EscapeStart => match b {
                b'-' => (*state, i) = (EscapeStartDash, i + 1),
                _ => *state = Data,
            },
            EscapeStartDash => match b {
                b'-' => (*state, i) = (EscapedDash(true), i + 1),
                _ => *state = Data,
            },
            EscapedDash(dd) => match b {
                b'-' => (*state, i) = (EscapedDash(true), i + 1),
                b'>' if dd => (*state, i) = (Data, i + 1),
                _ => *state = Escaped,
            },
            EscapedLessThan => match b {
                b'/' => (*state, i) = (TagMatch(M::EscapedClose, 0), i + 1),
                b's' | b'S' => (*state, i) = (TagMatch(M::DoubleStart, 1), i + 1),
                _ => *state = Escaped,
            },
            DoubleEscapedDash(dd) => match b {
                b'-' => (*state, i) = (DoubleEscapedDash(true), i + 1),
                b'>' if dd => (*state, i) = (Data, i + 1),
                _ => *state = DoubleEscaped,
            },
            DoubleEscapedLessThan => match b {
                b'/' => (*state, i) = (TagMatch(M::DoubleEnd, 0), i + 1),
                _ => *state = DoubleEscaped,
            },
            TagMatch(kind, n) => {
                if (n as usize) < 6 && b.eq_ignore_ascii_case(&b"script"[n as usize]) {
                    (*state, i) = (TagMatch(kind, n + 1), i + 1);
                } else if n == 6 && is_tag_delimiter(b) {
                    match kind {
                        M::Close | M::EscapedClose => {
                            return Err(WriteError::UnsupportedValue(
                                "HTML script content contains closing </script> tag",
                            ));
                        }
                        M::DoubleStart => *state = DoubleEscaped,
                        M::DoubleEnd => *state = Escaped,
                    }
                    i += 1;
                } else {
                    *state = match kind {
                        M::Close => Data,
                        M::EscapedClose | M::DoubleStart => Escaped,
                        M::DoubleEnd => DoubleEscaped,
                    };
                }
            }
            Data | Escaped | DoubleEscaped => unreachable!(),
        }
    }
    Ok(())
}

fn validate_rawtext_chunk(frame: &mut WriteFrame<'_>, raw: &[u8]) -> Result<(), WriteError> {
    if raw.is_empty() {
        return Ok(());
    }
    if frame.raw_atom == TagAtom::Script {
        advance_script_state(&mut frame.script_state, raw)?;
    }
    let check_self_close = !matches!(frame.raw_atom, TagAtom::Script | TagAtom::Plaintext);
    if !check_self_close && !frame.in_noscript {
        return Ok(());
    }
    let check_closing = |s: &[u8]| {
        if check_self_close && contains_ci_closing_tag(s, frame.tag) {
            return Err(WriteError::UnsupportedValue(
                "HTML rawtext content contains closing tag sequence",
            ));
        }
        if frame.in_noscript && contains_ci_closing_tag(s, b"noscript") {
            return Err(WriteError::UnsupportedValue(
                "HTML rawtext inside <noscript> cannot contain </noscript>",
            ));
        }
        Ok(())
    };
    let tail_len = usize::from(frame.raw_tail_len);
    if tail_len > 0 {
        let mut bridge = [0u8; 32];
        let take = raw.len().min(16);
        bridge[..tail_len].copy_from_slice(&frame.raw_tail[..tail_len]);
        bridge[tail_len..tail_len + take].copy_from_slice(&raw[..take]);
        check_closing(&bridge[..tail_len + take])?;
    }
    check_closing(raw)?;
    let keep = raw.len().min(frame.raw_tail.len());
    if keep == frame.raw_tail.len() {
        frame.raw_tail.copy_from_slice(&raw[raw.len() - keep..]);
        frame.raw_tail_len = keep as u8;
    } else {
        let prev_keep = tail_len.min(frame.raw_tail.len() - keep);
        frame
            .raw_tail
            .copy_within(tail_len - prev_keep..tail_len, 0);
        frame.raw_tail[prev_keep..prev_keep + keep].copy_from_slice(&raw[raw.len() - keep..]);
        frame.raw_tail_len = (prev_keep + keep) as u8;
    }
    Ok(())
}

fn validate_html_comment(body: &[u8], in_noscript: bool) -> Result<(), WriteError> {
    if body.starts_with(b">")
        || body.starts_with(b"->")
        || body.ends_with(b"-")
        || body.ends_with(b"--!")
        || memchr::memchr(0, body).is_some()
        || body.windows(2).any(|w| w == b"--")
    {
        return Err(WriteError::UnsupportedValue(
            "HTML comment contains invalid delimiter sequence",
        ));
    }
    if in_noscript && contains_ci_closing_tag(body, b"noscript") {
        return Err(WriteError::UnsupportedValue(
            "HTML comment inside <noscript> cannot contain </noscript>",
        ));
    }
    Ok(())
}

fn validate_html_pi(target: &[u8], data: &[u8], in_noscript: bool) -> Result<(), WriteError> {
    if target.is_empty()
        || !(target[0].is_ascii_alphabetic() || target[0] == b'_')
        || target.eq_ignore_ascii_case(b"xml")
        || target.eq_ignore_ascii_case(b"xml-stylesheet")
        || !target[1..]
            .iter()
            .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return Err(WriteError::UnsupportedValue(
            "HTML processing instruction has invalid target",
        ));
    }
    if memchr::memchr2(b'>', 0, data).is_some() {
        return Err(WriteError::UnsupportedValue(
            "HTML processing instruction data cannot contain '>' or NUL",
        ));
    }
    if in_noscript && contains_ci_closing_tag(data, b"noscript") {
        return Err(WriteError::UnsupportedValue(
            "HTML processing instruction inside <noscript> cannot contain </noscript>",
        ));
    }
    Ok(())
}

fn emit_doctype_raw(raw: &[u8], sink: &mut BufferedWriteSink<'_>) -> Result<(), WriteError> {
    let inner = if let Some(rest) = raw.strip_prefix(b"<!") {
        rest.strip_suffix(b">").ok_or(WriteError::UnsupportedValue(
            "HTML DOCTYPE missing closing '>'",
        ))?
    } else {
        raw
    };
    if inner.len() < 7
        || !inner[..7].eq_ignore_ascii_case(b"doctype")
        || inner.get(7).is_some_and(|&b| !is_html_ws(b))
    {
        return Err(WriteError::UnsupportedValue("invalid HTML DOCTYPE"));
    }
    let mut quote = 0u8;
    for &b in &inner[7..] {
        if matches!(b, b'<' | b'>' | 0) {
            return Err(WriteError::UnsupportedValue(
                "HTML DOCTYPE contains invalid character",
            ));
        }
        if quote != 0 {
            if b == quote {
                quote = 0;
            }
        } else if matches!(b, b'"' | b'\'') {
            quote = b;
        } else if matches!(b, b'[' | b']') {
            return Err(WriteError::UnsupportedValue(
                "HTML DOCTYPE cannot contain internal subset",
            ));
        }
    }
    sink.push_wrapped(b"<!", inner, b">")
}

fn serialize_data_tape(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    sort_keys: bool,
    sink: &mut BufferedWriteSink<'_>,
    emitted_fact_comments: &mut usize,
) -> Result<(), WriteError> {
    enum Act {
        Node(usize, usize),
        Tag(&'static [u8]),
    }
    let nodes = tape.nodes();
    let mut stack = alloc::vec![Act::Node(0, 0)];
    let (mut scratch, mut s1, mut s2) = (Vec::new(), Vec::new(), Vec::new());
    while let Some(act) = stack.pop() {
        match act {
            Act::Tag(tag) => sink.push_bytes(tag)?,
            Act::Node(idx, depth) => {
                if depth > MAX_SCALAR_DEPTH {
                    return Err(WriteError::UnsupportedValue(
                        "HTML serialization depth limit exceeded",
                    ));
                }
                let Some(&node) = nodes.get(idx) else {
                    continue;
                };
                let _ = emit_fact_comments_for(
                    tape,
                    facts,
                    idx,
                    None,
                    false,
                    sink,
                    emitted_fact_comments,
                )?;
                if write_tape_num_bool(node, true, &mut sink.buf)
                    || write_tape_temporal(node, false, &mut sink.buf)
                {
                    sink.flush_if_full()?;
                    continue;
                }
                match node.kind() {
                    Some(NodeKind::Object) => {
                        let pairs =
                            collect_obj_pairs_sorted(tape, idx, sort_keys, &mut s1, &mut s2);
                        sink.push_bytes(b"<dl>")?;
                        stack.push(Act::Tag(b"</dl>"));
                        for (ki, vi) in pairs.into_iter().rev() {
                            stack.push(Act::Tag(b"</dd>"));
                            stack.push(Act::Node(vi, depth + 1));
                            stack.push(Act::Tag(b"</dt><dd>"));
                            stack.push(Act::Node(ki, depth + 1));
                            stack.push(Act::Tag(b"<dt>"));
                        }
                    }
                    Some(NodeKind::Array) => {
                        let end = idx.saturating_add(node.n() as usize).min(nodes.len());
                        let mut items = Vec::new();
                        let mut cur = idx + 1;
                        while cur < end {
                            items.push(cur);
                            cur = tape.next_sibling(cur);
                        }
                        sink.push_bytes(b"<ul>")?;
                        stack.push(Act::Tag(b"</ul>"));
                        for item in items.into_iter().rev() {
                            stack.push(Act::Tag(b"</li>"));
                            stack.push(Act::Node(item, depth + 1));
                            stack.push(Act::Tag(b"<li>"));
                        }
                    }
                    Some(NodeKind::String | NodeKind::Text | NodeKind::Attr) => {
                        push_html_escaped(
                            sink,
                            decode_tape_str_bytes(tape, node, &mut scratch),
                            false,
                        )?;
                    }
                    Some(NodeKind::Number) => {
                        push_html_escaped(sink, tape.raw_bytes(node).unwrap_or(&[]), false)?;
                    }
                    Some(NodeKind::Null) => {}
                    Some(NodeKind::Float) => {
                        sink.emit_buf(|b| write_f64_display_bytes(f64::from_bits(node.lo()), b))?;
                    }
                    _ => {
                        if let Some(raw) = tape.raw_bytes(node) {
                            push_html_escaped(sink, raw, false)?;
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

/// Streaming columnar HTML `<table>` writer implementing [`FormatBatchWriter`].
#[cfg(feature = "__columnar")]
pub struct HtmlBatchWriter {
    opts: WriteOptions,
    cols: BatchColLayout,
    started: bool,
    finished: bool,
    bytes_written: u64,
}

#[cfg(feature = "__columnar")]
impl HtmlBatchWriter {
    /// Creates a new [`HtmlBatchWriter`] from shared [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        validate_indent(&opts)?;
        Ok(Self {
            opts,
            cols: BatchColLayout::default(),
            started: false,
            finished: false,
            bytes_written: 0,
        })
    }

    fn write_header_if_needed(&mut self, out: &mut dyn ByteWrite) -> Result<(), WriteError> {
        if self.started {
            return Ok(());
        }
        let mut buf = BufferedWriteSink::new(out, &self.opts, FLUSH_THRESHOLD, FLUSH_THRESHOLD);
        buf.push_bytes(b"<table><thead><tr>")?;
        for &ci in &self.cols.order {
            buf.push_bytes(b"<th>")?;
            buf.emit_buf(|v| {
                let _ = escape_html(v, self.cols.names[ci].as_bytes(), false, true, false);
            })?;
            buf.push_bytes(b"</th>")?;
        }
        buf.push_bytes(b"</tr></thead><tbody>")?;
        buf.flush()?;
        self.bytes_written += buf.written;
        self.started = true;
        Ok(())
    }
}

#[cfg(feature = "__columnar")]
impl FormatBatchWriter for HtmlBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Html
    }

    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[crate::model::columnar::LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        let ncols = column_names.len().max(schema.len());
        self.cols
            .ensure_validated(column_names, ncols, self.opts.sort_keys, |_| Ok(()))?;
        if !self.cols.order.is_empty() {
            self.write_header_if_needed(out)?;
        }
        Ok(())
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        let ncols = batch.columns.len();
        self.cols
            .ensure_validated(&[], ncols, self.opts.sort_keys, |_| Ok(()))?;
        if self.cols.order.is_empty() {
            return Ok(());
        }
        self.write_header_if_needed(out)?;
        let mut buf = BufferedWriteSink::new(out, &self.opts, FLUSH_THRESHOLD, FLUSH_THRESHOLD);
        let sel = batch.sel.as_deref();
        let mut tmp = alloc::string::String::new();
        for row in 0..batch.len() {
            let phys = sel.map_or(row, |s| s[row] as usize);
            buf.push_bytes(b"<tr>")?;
            for &ci in &self.cols.order {
                buf.push_bytes(b"<td>")?;
                if let Some(col) = batch.columns.get(ci)
                    && col.is_valid(phys)
                {
                    match col.slice_row_scalar(phys) {
                        ScalarValue::Null => {}
                        ScalarValue::Utf8(s) => {
                            buf.emit_buf(|v| {
                                let _ = escape_html(v, s.as_bytes(), false, true, false);
                            })?;
                        }
                        other => {
                            tmp.clear();
                            format_scalar_json(&other, &mut tmp);
                            buf.emit_buf(|v| {
                                let _ = escape_html(v, tmp.as_bytes(), false, true, false);
                            })?;
                        }
                    }
                }
                buf.push_bytes(b"</td>")?;
            }
            buf.push_bytes(b"</tr>")?;
        }
        buf.flush()?;
        self.bytes_written += buf.written;
        Ok(())
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        if !self.finished {
            self.finished = true;
            if self.started {
                let mut buf =
                    BufferedWriteSink::new(out, &self.opts, FLUSH_THRESHOLD, FLUSH_THRESHOLD);
                buf.push_bytes(b"</tbody></table>\n")?;
                buf.flush()?;
                self.bytes_written += buf.written;
            }
        }
        finish_report(out, self.bytes_written)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{DemandSink as _, TapeSink};

    fn write_chunks(
        outer: Option<&[u8]>,
        tag: &[u8],
        chunks: &[&[u8]],
    ) -> Result<Vec<u8>, WriteError> {
        let mut sink = TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        if let Some(o) = outer {
            (regs, _) = sink.on_open(regs, 0, NodeKind::Element, NodeRole::Value);
            (regs, _) = sink.on_scalar_bytes(regs, o, NodeKind::String, NodeRole::Key, 0);
        }
        (regs, _) = sink.on_open(regs, 0, NodeKind::Element, NodeRole::Value);
        (regs, _) = sink.on_scalar_bytes(regs, tag, NodeKind::String, NodeRole::Key, 0);
        for &c in chunks {
            (regs, _) = sink.on_scalar_bytes(regs, c, NodeKind::Text, NodeRole::Value, 0);
        }
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        if outer.is_some() {
            (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        }
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let tape = sink.finish(0).expect("tape");
        write_html(
            &tape,
            None,
            &WriteOptions {
                compact: true,
                ..WriteOptions::default()
            },
        )
    }

    #[test]
    fn multichunk_script_state_and_noscript_cross_chunk_bridge() {
        // Valid multi-chunk `<script>` preserves exact escaped/double-escaped state.
        assert_eq!(
            write_chunks(None, b"script", &[b"<!-- <script>", b"</script> -->"]).unwrap(),
            b"<script><!-- <script></script> --></script>"
        );
        let payload = b"<!-- <script></script> -->";
        let byte_chunks: Vec<&[u8]> = payload.chunks(1).collect();
        assert_eq!(
            write_chunks(None, b"script", &byte_chunks).unwrap(),
            b"<script><!-- <script></script> --></script>"
        );
        for bad in [
            [b"<!-- <scr".as_slice(), b"ipt>unclosed"].as_slice(),
            &[b"<!--", b">", b"<script>", b"</script>"],
            &[b"var x = 1;</scr", b"ipt>"],
        ] {
            assert!(matches!(
                write_chunks(None, b"script", bad),
                Err(WriteError::UnsupportedValue(_))
            ));
        }

        // Cross-chunk `</noscript>` rejected in all rawtext elements under `<noscript>`.
        for tag in [b"style".as_slice(), b"script", b"xmp", b"plaintext"] {
            assert!(matches!(
                write_chunks(Some(b"noscript"), tag, &[b"a</nos", b"cript><img src=x>"]),
                Err(WriteError::UnsupportedValue(_))
            ));
        }
    }

    #[test]
    fn html_writer_sort_keys_orders_attributes_and_object_keys() {
        let (tape, facts) =
            super::super::parse_html(br#"<div z="3" a="1" m="2">ok</div>"#).unwrap();
        let out = write_html(
            &tape,
            facts.as_ref(),
            &WriteOptions {
                compact: true,
                sort_keys: true,
                ..WriteOptions::default()
            },
        )
        .unwrap();
        assert_eq!(
            out,
            br#"<html><head></head><body><div a="1" m="2" z="3">ok</div></body></html>"#
        );

        let mut sink = TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Object, NodeRole::Value);
        for (k, v) in [(b"z", b"1"), (b"a", b"2"), (b"m", b"3")] {
            (regs, _) = sink.on_scalar_bytes(regs, k, NodeKind::String, NodeRole::Key, 0);
            (regs, _) = sink.on_scalar_bytes(regs, v, NodeKind::Number, NodeRole::Value, 0);
        }
        (regs, _) = sink.on_close(regs, 0, NodeKind::Object);
        sink.finish_regs(regs);
        let data_tape = sink.finish(0).expect("data tape");
        let data_out = write_html(
            &data_tape,
            None,
            &WriteOptions {
                compact: true,
                sort_keys: true,
                ..WriteOptions::default()
            },
        )
        .unwrap();
        assert_eq!(
            data_out,
            b"<dl><dt>a</dt><dd>2</dd><dt>m</dt><dd>3</dd><dt>z</dt><dd>1</dd></dl>"
        );
    }
}
