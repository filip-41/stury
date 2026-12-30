//! Lossless, byte-preserving HTML5 byte-span editor (`no_std + alloc`, `#![forbid(unsafe_code)]`,
//! zero dependency on `feature = "cst"`).
//!
//! Parses HTML5 source bytes into an element tree annotated with exact source byte spans
//! (start tags, attribute whitespace/name/quote/value spans, inner spans, explicit or omitted end
//! tags), preserving 100% of untouched bytes verbatim on [`HtmlEditor::commit`] — including
//! unclosed `<li>`/`<p>` tags, original quote styles, comments, DOCTYPE, CDATA, whitespace,
//! CRLF line endings, and `<script>`/`<style>` rawtext blocks.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use core::fmt;

use super::atoms::{
    Namespace, TagAtom, adjust_foreign_attr, adjust_mathml_attr_name, adjust_svg_attr_name,
    canon_tag_name, html_start_ns, is_font_breakout_attr, is_html_integration_encoding,
    is_mathml_text_integration_point, is_special_foreign, is_svg_html_integration, meta,
};
use super::tokenizer::{is_html_ws, is_script_delim_tag, is_tag_delimiter};
use super::{HtmlParseOptions, parse_html};
use crate::model::html_entities::decode_attr_entities;

/// Half-open byte range `[start, end)` within the original HTML source bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct ByteSpan {
    /// Inclusive start byte offset.
    pub start: usize,
    /// Exclusive end byte offset.
    pub end: usize,
}

impl ByteSpan {
    /// Constructs a new [`ByteSpan`].
    #[inline]
    #[must_use]
    pub const fn new(start: usize, end: usize) -> Self {
        Self { start, end }
    }

    /// Length of this span in bytes.
    #[inline]
    #[must_use]
    pub const fn len(self) -> usize {
        self.end.saturating_sub(self.start)
    }

    /// Returns `true` when `start == end`.
    #[inline]
    #[must_use]
    pub const fn is_empty(self) -> bool {
        self.start >= self.end
    }

    /// Slices `src` by this span, returning an empty slice if out of bounds.
    #[inline]
    #[must_use]
    pub fn as_bytes(self, src: &[u8]) -> &[u8] {
        src.get(self.start..self.end).unwrap_or(&[])
    }
}

/// Stable handle identifying a document or element node inside an [`HtmlEditor`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
#[repr(transparent)]
pub struct HtmlNodeId(pub u32);

impl HtmlNodeId {
    /// Virtual document root node owning all top-level HTML elements.
    pub const DOCUMENT: Self = Self(0);

    /// Returns `true` if this handle refers to [`Self::DOCUMENT`].
    #[inline]
    #[must_use]
    pub const fn is_document(self) -> bool {
        self.0 == 0
    }
}

/// Quoting style observed on an HTML attribute in source.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AttrQuote {
    /// Double-quoted value (`name="value"`).
    Double,
    /// Single-quoted value (`name='value'`).
    Single,
    /// Unquoted value (`name=value`).
    Unquoted,
    /// Valueless boolean attribute (`disabled`) or empty trailing `=` (`name=`).
    Boolean,
}

/// Source byte spans for a single parsed HTML start-tag attribute.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HtmlAttrSpan {
    /// Start byte offset of leading separator whitespace preceding the attribute name.
    pub ws_start: usize,
    /// Raw attribute name bytes in source.
    pub name: ByteSpan,
    /// Byte offset of `=` if present.
    pub eq_pos: Option<usize>,
    /// Outer attribute value span (including surrounding quotes when quoted).
    pub value_raw: Option<ByteSpan>,
    /// Inner attribute value span (excluding surrounding quotes when quoted).
    pub value_inner: Option<ByteSpan>,
    /// Observed quote style.
    pub quote: AttrQuote,
    /// Full span from `ws_start` through the end of this attribute token.
    pub full: ByteSpan,
}

/// Source byte-span summary for a parsed HTML element.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HtmlElementSpan {
    /// Element handle.
    pub id: HtmlNodeId,
    /// Parent node handle (`Some(HtmlNodeId::DOCUMENT)` for top-level elements).
    pub parent: Option<HtmlNodeId>,
    /// Markup namespace (`Html`, `Svg`, or `MathMl`).
    pub namespace: Namespace,
    /// Exact `<tag ...>` or `<tag .../>` start-tag span.
    pub start_tag: ByteSpan,
    /// Exact raw tag name span inside the start tag.
    pub tag_name: ByteSpan,
    /// Exact inner content span (`start_tag.end..close_pos`).
    pub inner: ByteSpan,
    /// Explicit `</tag>` end-tag span, or `None` for void, self-closing, or implicitly closed tags.
    pub end_tag: Option<ByteSpan>,
    /// Full outer element span from `start_tag.start` to the end of the element.
    pub outer: ByteSpan,
    /// Whether this element is an HTML5 void element (`<img>`, `<br>`, `<input>`, etc.).
    pub is_void: bool,
    /// Whether this element used foreign self-closing `/>` syntax.
    pub self_closing: bool,
}

/// Single minimal byte-range replacement relative to the original HTML source.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HtmlSplice {
    /// Inclusive start byte offset in the original source.
    pub start: usize,
    /// Exclusive end byte offset in the original source.
    pub end: usize,
    /// Replacement UTF-8 bytes.
    pub replacement: Vec<u8>,
}

/// Result of [`HtmlEditor::commit`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HtmlCommitResult {
    /// Final HTML output bytes with all untouched bytes preserved verbatim.
    pub bytes: Vec<u8>,
    /// Minimal, strictly sorted, non-overlapping splices relative to the original source.
    pub splices: Vec<HtmlSplice>,
}

/// Insertion position relative to a parent element's live children.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HtmlInsertPos {
    /// Insert before the first live child (or at the start of inner content).
    First,
    /// Insert after the last live child (or at the end of inner content).
    Last,
    /// Insert at logical live child index `0..=children.len()`.
    At(usize),
    /// Insert immediately before `node` (must be a live child of the target parent).
    Before(HtmlNodeId),
    /// Insert immediately after `node` (must be a live child of the target parent).
    After(HtmlNodeId),
}

/// Payload describing a new child or replacement node for [`HtmlEditor::insert_child`] or
/// [`HtmlEditor::replace_element`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HtmlChildSpec {
    /// Structured HTML element (tag name, attribute list, optional text content).
    Element {
        /// Element tag name.
        tag: String,
        /// Initial attributes (`(name, logical_value)`).
        attrs: Vec<(String, String)>,
        /// Optional logical inner text (escaped per element context).
        text: Option<String>,
    },
    /// Logical text content (escaped safely for the enclosing element).
    Text(String),
    /// Raw pre-formatted HTML bytes spliced verbatim (checked for rawtext breakout).
    RawHtml(String),
}

/// Declarative edit operation executable via [`HtmlEditor::apply`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HtmlEditOp {
    /// Updates an existing attribute (preserving quote style & whitespace) or inserts a new one.
    SetAttribute {
        /// Target element.
        node: HtmlNodeId,
        /// Attribute name.
        name: String,
        /// Logical UTF-8 attribute value.
        value: String,
    },
    /// Removes an attribute and its leading separator cleanly.
    RemoveAttribute {
        /// Target element.
        node: HtmlNodeId,
        /// Attribute name.
        name: String,
    },
    /// Renames an attribute in place, preserving its quote style and value.
    RenameAttribute {
        /// Target element.
        node: HtmlNodeId,
        /// Existing attribute name.
        old_name: String,
        /// Replacement attribute name.
        new_name: String,
    },
    /// Replaces an element's inner content with safely escaped (or rawtext-validated) text.
    SetText {
        /// Target element.
        node: HtmlNodeId,
        /// Logical UTF-8 text.
        text: String,
    },
    /// Alias for [`Self::SetText`].
    SetValue {
        /// Target element.
        node: HtmlNodeId,
        /// Logical UTF-8 text value.
        value: String,
    },
    /// Removes an element's exact outer byte span.
    RemoveElement {
        /// Target element.
        node: HtmlNodeId,
    },
    /// Inserts a child node inside `parent` at `pos`.
    InsertChild {
        /// Target container element or [`HtmlNodeId::DOCUMENT`].
        parent: HtmlNodeId,
        /// Insertion position.
        pos: HtmlInsertPos,
        /// Child specification.
        child: HtmlChildSpec,
    },
    /// Replaces an element's exact outer byte span with `replacement`.
    ReplaceElement {
        /// Target element.
        node: HtmlNodeId,
        /// Replacement specification.
        replacement: HtmlChildSpec,
    },
    /// Renames an element's start tag (and explicit end tag, if present).
    RenameElement {
        /// Target element.
        node: HtmlNodeId,
        /// Replacement tag name.
        new_tag: String,
    },
}

/// Error returned by [`HtmlEditor`] parsing, mutations, or commit verification.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum HtmlEditError {
    /// Input bytes are not valid UTF-8.
    InvalidUtf8,
    /// Target node handle does not exist or was already removed.
    NodeNotFound,
    /// Target attribute was not found on the element.
    AttributeNotFound,
    /// Supplied element tag name is invalid or unsafe.
    InvalidTagName,
    /// Supplied attribute name is invalid or unsafe.
    InvalidAttributeName,
    /// Operation cannot set inner content or insert children into an HTML void element.
    VoidElement,
    /// Supplied text would break out of a rawtext element (e.g. `</script>` or `</style>`).
    UnsafeRawText,
    /// Operation is invalid for the selected target (e.g. deleting the document root).
    InvalidTarget,
    /// Element nesting depth exceeded [`HtmlParseOptions::max_depth`].
    DepthExceeded,
    /// Node count exceeded [`HtmlParseOptions::max_nodes`].
    NodeLimitExceeded,
    /// Allocation failed.
    OutOfMemory,
    /// Post-commit verification failed.
    VerificationFailed,
}

impl fmt::Display for HtmlEditError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::InvalidUtf8 => "HTML input is not valid UTF-8",
            Self::NodeNotFound => "HTML node not found",
            Self::AttributeNotFound => "HTML attribute not found",
            Self::InvalidTagName => "invalid HTML element tag name",
            Self::InvalidAttributeName => "invalid HTML attribute name",
            Self::VoidElement => "cannot set content or insert children in void HTML element",
            Self::UnsafeRawText => {
                "text would prematurely close rawtext HTML element (e.g. </script> or </style>)"
            }
            Self::InvalidTarget => "invalid target for HTML edit operation",
            Self::DepthExceeded => "HTML nesting depth limit exceeded",
            Self::NodeLimitExceeded => "HTML node limit exceeded",
            Self::OutOfMemory => "HTML editor out of memory",
            Self::VerificationFailed => "edited HTML failed verification",
        })
    }
}

impl core::error::Error for HtmlEditError {}

// ================================================================================================
// Validation, Escaping & Rawtext Helpers
// ================================================================================================

#[inline]
const fn is_bad_name_byte(b: u8) -> bool {
    b < 0x20 || b == 0x7F || is_html_ws(b) || matches!(b, b'<' | b'>' | b'/' | b'=' | b'"' | b'\'')
}

#[inline]
fn is_valid_attr_name_strict(name: &str) -> bool {
    !name.is_empty() && !name.bytes().any(is_bad_name_byte)
}

#[inline]
fn is_valid_tag_name_strict(name: &str) -> bool {
    name.as_bytes().first().is_some_and(u8::is_ascii_alphabetic) && is_valid_attr_name_strict(name)
}

#[inline]
fn is_safe_unquoted_attr(val: &str) -> bool {
    !val.is_empty()
        && !val
            .bytes()
            .any(|b| is_html_ws(b) || matches!(b, b'"' | b'\'' | b'=' | b'<' | b'>' | b'`' | b'&'))
}

/// Escapes `val` into `out`. `quote == 0` escapes text (`&`, `<`, `>`); `quote == b'"'` or `b'\''`
/// escapes attribute values for that quote character.
fn escape_html(val: &str, quote: u8, out: &mut Vec<u8>) {
    let bytes = val.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let rep: Option<&[u8]> = match b {
            b'&' => Some(b"&amp;"),
            b'<' if quote == 0 => Some(b"&lt;"),
            b'>' if quote == 0 => Some(b"&gt;"),
            b'"' if quote == b'"' => Some(b"&quot;"),
            b'\'' if quote == b'\'' => Some(b"&#39;"),
            _ => None,
        };
        if let Some(r) = rep {
            out.extend_from_slice(&bytes[start..i]);
            out.extend_from_slice(r);
            start = i + 1;
        }
    }
    out.extend_from_slice(&bytes[start..]);
}

fn write_attr_kv(k: &str, v: &str, out: &mut Vec<u8>) {
    out.push(b' ');
    out.extend_from_slice(k.as_bytes());
    out.extend_from_slice(b"=\"");
    escape_html(v, b'"', out);
    out.push(b'"');
}

fn write_open_tag(tag: &str, attrs: &[(String, String)], out: &mut Vec<u8>) {
    out.push(b'<');
    out.extend_from_slice(tag.as_bytes());
    for (k, v) in attrs {
        write_attr_kv(k, v, out);
    }
    out.push(b'>');
}

/// Scans `bytes` for an unescaped closing `</tag_lower` delimiter, tracking WHATWG script
/// escaped/double-escaped comment states when `is_script` is true.
/// Returns `(matching_end_tag_offset, ended_double_escaped)`.
fn find_rawtext_end(
    bytes: &[u8],
    tag_lower: &[u8],
    is_script: bool,
    match_eof: bool,
) -> (Option<usize>, bool) {
    let (mut pos, mut esc, mut dbl, n) = (0usize, false, false, tag_lower.len());
    while pos < bytes.len() {
        let Some(off) = (if is_script && (esc || dbl) {
            memchr::memchr2(b'<', b'-', &bytes[pos..])
        } else {
            memchr::memchr(b'<', &bytes[pos..])
        }) else {
            break;
        };
        pos += off;
        if bytes[pos] == b'-' {
            if bytes[pos..].starts_with(b"-->") {
                (esc, dbl) = (false, false);
                pos += 3;
            } else {
                pos += 1;
            }
            continue;
        }
        let rem = &bytes[pos..];
        if is_script && !esc && rem.starts_with(b"<!--") {
            let j = 4 + rem[4..].iter().take_while(|&&b| b == b'-').count();
            esc = rem.get(j) != Some(&b'>');
            pos += j + usize::from(!esc);
            continue;
        }
        if is_script && esc && is_script_delim_tag(rem, dbl) {
            pos += 7 + usize::from(dbl);
            dbl = !dbl;
            continue;
        }
        if !dbl
            && rem.len() >= 2 + n
            && rem[1] == b'/'
            && rem[2..2 + n].eq_ignore_ascii_case(tag_lower)
            && rem.get(2 + n).map_or(match_eof, |&b| is_tag_delimiter(b))
        {
            return (Some(pos), dbl);
        }
        pos += 1;
    }
    (None, dbl)
}

fn validate_rawtext_content(tag_lower: &str, text: &str) -> Result<(), HtmlEditError> {
    let (end, dbl) = find_rawtext_end(
        text.as_bytes(),
        tag_lower.as_bytes(),
        tag_lower == "script",
        true,
    );
    if end.is_some() || dbl {
        Err(HtmlEditError::UnsafeRawText)
    } else {
        Ok(())
    }
}

#[inline]
const fn is_rawtext_tag(ns: Namespace, atom: TagAtom) -> bool {
    matches!(ns, Namespace::Html)
        && matches!(
            atom,
            TagAtom::Script
                | TagAtom::Style
                | TagAtom::Xmp
                | TagAtom::Iframe
                | TagAtom::Noembed
                | TagAtom::Noframes
        )
}

#[inline]
const fn is_rcdata_tag(ns: Namespace, atom: TagAtom) -> bool {
    matches!(ns, Namespace::Html) && matches!(atom, TagAtom::Title | TagAtom::Textarea)
}

#[inline]
const fn strips_leading_newline(ns: Namespace, atom: TagAtom) -> bool {
    matches!(ns, Namespace::Html)
        && matches!(atom, TagAtom::Pre | TagAtom::Textarea | TagAtom::Listing)
}

fn format_text_for_context(
    ns: Namespace,
    atom: TagAtom,
    tag_lower: &str,
    text: &str,
) -> Result<Vec<u8>, HtmlEditError> {
    if ns == Namespace::Html && atom == TagAtom::Plaintext {
        return Ok(text.as_bytes().to_vec());
    }
    if is_rawtext_tag(ns, atom) {
        validate_rawtext_content(tag_lower, text)?;
        return Ok(text.as_bytes().to_vec());
    }
    let mut out = Vec::with_capacity(text.len());
    if strips_leading_newline(ns, atom) && text.starts_with('\n') {
        out.push(b'\n');
    }
    escape_html(text, 0, &mut out);
    Ok(out)
}

// ================================================================================================
// Internal Node Representation
// ================================================================================================

#[derive(Debug, Clone)]
enum ExistingAttrEdit {
    Unchanged,
    Removed,
    Modified {
        new_name: Option<String>,
        new_value: Option<String>,
    },
}

#[derive(Debug, Clone, Default)]
struct SourceElem {
    ns: Namespace,
    atom: TagAtom,
    canon_name: String,
    start_tag: ByteSpan,
    tag_name: ByteSpan,
    close_delim_len: u8,
    attr_insert_pos: usize,
    is_void: bool,
    self_closing: bool,
    attrs: Vec<HtmlAttrSpan>,
    inner: ByteSpan,
    end_tag: Option<ByteSpan>,
    end_tag_name: Option<ByteSpan>,
    outer: ByteSpan,
    replaced_outer: Option<Vec<u8>>,
    renamed_tag: Option<String>,
    attr_edits: Vec<ExistingAttrEdit>,
    added_attrs: Vec<(String, String)>,
    inner_replaced: bool,
}

impl SourceElem {
    fn attr_name_at<'a>(&'a self, src: &'a [u8], i: usize) -> Option<&'a [u8]> {
        match self.attr_edits.get(i) {
            Some(ExistingAttrEdit::Removed) => None,
            Some(ExistingAttrEdit::Modified {
                new_name: Some(nn), ..
            }) => Some(nn.as_bytes()),
            _ => Some(self.attrs[i].name.as_bytes(src)),
        }
    }

    fn find_attr_idx(&self, src: &[u8], name: &[u8]) -> Option<usize> {
        (0..self.attrs.len()).find(|&i| {
            self.attr_name_at(src, i)
                .is_some_and(|cur| attr_name_matches(self.ns, cur, name))
        })
    }

    fn set_attr_edit(&mut self, i: usize, new_name: Option<String>, new_value: Option<String>) {
        match &mut self.attr_edits[i] {
            ExistingAttrEdit::Modified {
                new_name: nn,
                new_value: nv,
            } => {
                if new_name.is_some() {
                    *nn = new_name;
                }
                if new_value.is_some() {
                    *nv = new_value;
                }
            }
            slot => {
                *slot = ExistingAttrEdit::Modified {
                    new_name,
                    new_value,
                }
            }
        }
    }

    fn ensure_edits(&mut self) -> &mut [ExistingAttrEdit] {
        if self.attr_edits.is_empty() && !self.attrs.is_empty() {
            self.attr_edits = vec![ExistingAttrEdit::Unchanged; self.attrs.len()];
        }
        &mut self.attr_edits
    }
}

#[derive(Debug, Clone)]
enum EditNodeKind {
    Document,
    Source(SourceElem),
    SynthElem {
        ns: Namespace,
        atom: TagAtom,
        tag: String,
        canon_name: String,
        attrs: Vec<(String, String)>,
        is_void: bool,
    },
    RawBytes(Vec<u8>),
}

#[derive(Debug, Clone)]
struct EditorNode {
    parent: Option<HtmlNodeId>,
    children: Vec<HtmlNodeId>,
    deleted: bool,
    kind: EditNodeKind,
}

impl EditorNode {
    #[inline]
    fn elem_meta(&self) -> Option<(Namespace, TagAtom, &str, bool)> {
        match &self.kind {
            EditNodeKind::Source(s) => Some((
                s.ns,
                s.atom,
                s.renamed_tag.as_deref().unwrap_or(&s.canon_name),
                s.is_void,
            )),
            EditNodeKind::SynthElem {
                ns,
                atom,
                canon_name,
                is_void,
                ..
            } => Some((*ns, *atom, canon_name, *is_void)),
            EditNodeKind::Document | EditNodeKind::RawBytes(_) => None,
        }
    }

    #[inline]
    fn is_element(&self) -> bool {
        self.elem_meta().is_some()
    }

    #[inline]
    fn is_source(&self) -> bool {
        matches!(self.kind, EditNodeKind::Source(_))
    }

    #[inline]
    fn canon_name(&self) -> Option<&str> {
        self.elem_meta().map(|m| m.2)
    }
}

// ================================================================================================
// Byte-Span HTML5 Parser
// ================================================================================================

#[derive(Debug, Clone, Copy)]
struct OpenFrame {
    id: HtmlNodeId,
    ns: Namespace,
    atom: TagAtom,
    html_integration: bool,
}

struct SpanParser<'a> {
    src: &'a [u8],
    pos: usize,
    nodes: Vec<EditorNode>,
    stack: Vec<OpenFrame>,
    max_depth: usize,
    max_nodes: usize,
}

impl<'a> SpanParser<'a> {
    fn new(src: &'a [u8], opts: &HtmlParseOptions) -> Result<Self, HtmlEditError> {
        let mut nodes = Vec::new();
        nodes
            .try_reserve((src.len() / 48).clamp(8, 65_536).min(opts.max_nodes.max(1)))
            .map_err(|_| HtmlEditError::OutOfMemory)?;
        nodes.push(EditorNode {
            parent: None,
            children: Vec::new(),
            deleted: false,
            kind: EditNodeKind::Document,
        });
        Ok(Self {
            src,
            pos: usize::from(src.starts_with(&[0xEF, 0xBB, 0xBF])) * 3,
            nodes,
            stack: Vec::with_capacity(32),
            max_depth: opts.max_depth.max(1),
            max_nodes: opts.max_nodes.max(1),
        })
    }

    fn parse(mut self) -> Result<Vec<EditorNode>, HtmlEditError> {
        while let Some(off) = memchr::memchr(b'<', &self.src[self.pos..]) {
            let lt = self.pos + off;
            match self.src.get(lt + 1).copied() {
                Some(b) if b.is_ascii_alphabetic() => self.scan_start_tag(lt)?,
                Some(b'/') => match self.src.get(lt + 2).copied() {
                    Some(b) if b.is_ascii_alphabetic() => self.scan_end_tag(lt),
                    None => self.pos = self.src.len(),
                    Some(b'>') => self.pos = lt + 3,
                    Some(_) => {
                        self.pos = lt + 2;
                        self.skip_bogus_comment();
                    }
                },
                Some(b'!') => {
                    self.pos = lt + 2;
                    self.skip_markup_decl();
                }
                Some(b'?') => {
                    self.pos = lt + 2;
                    self.skip_bogus_comment();
                }
                _ => self.pos = lt + 1,
            }
        }
        let eof = self.src.len();
        while let Some(frame) = self.stack.pop() {
            self.close_implicit(frame.id, eof);
        }
        Ok(self.nodes)
    }

    #[inline]
    fn current_parent(&self) -> HtmlNodeId {
        self.stack.last().map_or(HtmlNodeId::DOCUMENT, |f| f.id)
    }

    #[inline]
    fn in_foreign_content(&self) -> bool {
        self.stack
            .last()
            .is_some_and(|f| f.ns != Namespace::Html && !f.html_integration)
    }

    #[inline]
    fn close_implicit(&mut self, id: HtmlNodeId, close_pos: usize) {
        if let EditNodeKind::Source(ref mut s) = self.nodes[id.0 as usize].kind {
            s.inner.end = close_pos;
            s.outer.end = close_pos;
            s.end_tag = None;
            s.end_tag_name = None;
        }
    }

    #[inline]
    fn close_explicit(&mut self, id: HtmlNodeId, end_lo: usize, end_hi: usize, end_name: ByteSpan) {
        if let EditNodeKind::Source(ref mut s) = self.nodes[id.0 as usize].kind {
            s.inner.end = end_lo;
            s.end_tag = Some(ByteSpan::new(end_lo, end_hi));
            s.end_tag_name = Some(end_name);
            s.outer.end = end_hi;
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.src.len() && is_html_ws(self.src[self.pos]) {
            self.pos += 1;
        }
    }

    fn skip_until(&mut self, needle: u8, d1: &[u8], d2: Option<&[u8]>) -> bool {
        let mut cur = self.pos;
        while let Some(off) = memchr::memchr(needle, &self.src[cur..]) {
            cur += off;
            for d in core::iter::once(d1).chain(d2) {
                if self.src[cur..].starts_with(d) {
                    self.pos = cur + d.len();
                    return true;
                }
            }
            cur += 1;
        }
        self.pos = self.src.len();
        false
    }

    fn skip_bogus_comment(&mut self) {
        self.pos = memchr::memchr(b'>', &self.src[self.pos..])
            .map_or(self.src.len(), |off| self.pos + off + 1);
    }

    fn skip_markup_decl(&mut self) {
        let rem = &self.src[self.pos..];
        if rem.starts_with(b"--") {
            self.pos += 2;
            if self.src.get(self.pos) == Some(&b'>') {
                self.pos += 1;
            } else if self.src[self.pos..].starts_with(b"->") {
                self.pos += 2;
            } else {
                self.skip_until(b'-', b"-->", Some(b"--!>"));
            }
        } else if rem.len() >= 7 && rem[..7].eq_ignore_ascii_case(b"doctype") {
            self.pos += 7;
            self.skip_doctype();
        } else if rem.starts_with(b"[CDATA[") && self.in_foreign_content() {
            self.pos += 7;
            self.skip_until(b']', b"]]>", None);
        } else {
            self.skip_bogus_comment();
        }
    }

    fn skip_doctype(&mut self) {
        while let Some(off) = memchr::memchr3(b'>', b'"', b'\'', &self.src[self.pos..]) {
            let b = self.src[self.pos + off];
            self.pos += off + 1;
            if b == b'>' {
                return;
            }
            let Some(q_off) = memchr::memchr2(b, b'>', &self.src[self.pos..]) else {
                self.pos = self.src.len();
                return;
            };
            let hit = self.src[self.pos + q_off];
            self.pos += q_off + 1;
            if hit == b'>' {
                return;
            }
        }
        self.pos = self.src.len();
    }

    fn scan_tag_name_end(&self, mut p: usize) -> usize {
        while p < self.src.len() && !is_tag_delimiter(self.src[p]) {
            p += 1;
        }
        p
    }

    fn scan_start_tag(&mut self, lt: usize) -> Result<(), HtmlEditError> {
        let name_lo = lt + 1;
        let name_hi = self.scan_tag_name_end(name_lo);
        let lower_name: Vec<u8> = self.src[name_lo..name_hi]
            .iter()
            .map(u8::to_ascii_lowercase)
            .collect();
        let atom = TagAtom::from_lower(&lower_name);

        let mut attrs = Vec::new();
        self.pos = name_hi;
        let (self_closing, close_delim_len) = loop {
            let ws_start = self.pos;
            self.skip_ws();
            match self.src.get(self.pos).copied() {
                None => return Ok(()),
                Some(b'>') => {
                    self.pos += 1;
                    break (false, 1u8);
                }
                Some(b'/') => {
                    self.pos += 1;
                    if self.src.get(self.pos) == Some(&b'>') {
                        self.pos += 1;
                        break (true, 2u8);
                    }
                }
                Some(_) => {
                    let Some(attr) = self.scan_one_attr(ws_start) else {
                        return Ok(());
                    };
                    attrs.push(attr);
                }
            }
        };
        let start_tag_hi = self.pos;
        let floor = attrs.last().map_or(name_hi, |a| a.full.end);
        let mut attr_insert_pos = start_tag_hi - usize::from(close_delim_len);
        while attr_insert_pos > floor && is_html_ws(self.src[attr_insert_pos - 1]) {
            attr_insert_pos -= 1;
        }

        // Foreign breakout + namespace determination inside SVG/MathML non-integration context.
        let stay_foreign = |top: OpenFrame| {
            top.ns != Namespace::Html
                && !top.html_integration
                && (!is_mathml_text_integration_point(top.ns, top.atom)
                    || matches!(atom, TagAtom::Mglyph | TagAtom::Malignmark))
        };
        if let Some(&top) = self.stack.last()
            && stay_foreign(top)
            && ((atom.flags() & meta::FOREIGN_BREAKOUT) != 0
                || (atom == TagAtom::Font
                    && attrs
                        .iter()
                        .any(|a| is_font_breakout_attr(a.name.as_bytes(self.src)))))
        {
            while let Some(&f) = self.stack.last() {
                if f.ns == Namespace::Html
                    || f.html_integration
                    || is_mathml_text_integration_point(f.ns, f.atom)
                {
                    break;
                }
                self.stack.pop();
                self.close_implicit(f.id, lt);
            }
        }
        let ns = self
            .stack
            .last()
            .copied()
            .filter(|&top| stay_foreign(top))
            .map_or_else(|| html_start_ns(atom), |top| top.ns);

        if ns == Namespace::Html {
            self.apply_implicit_closes(atom, lt);
        }
        if self.nodes.len() >= self.max_nodes {
            return Err(HtmlEditError::NodeLimitExceeded);
        }
        if self.stack.len() >= self.max_depth {
            return Err(HtmlEditError::DepthExceeded);
        }

        let is_void = ns == Namespace::Html && atom.is_serialize_void();
        let foreign_self_close = ns != Namespace::Html && self_closing;
        let parent = self.current_parent();
        let id = HtmlNodeId(self.nodes.len() as u32);
        let html_integration = match ns {
            Namespace::Svg => is_svg_html_integration(atom),
            Namespace::MathMl if atom == TagAtom::AnnotationXml => attrs.iter().any(|a| {
                a.name.as_bytes(self.src).eq_ignore_ascii_case(b"encoding")
                    && a.value_inner
                        .is_some_and(|v| is_html_integration_encoding(v.as_bytes(self.src)))
            }),
            _ => false,
        };

        self.nodes.push(EditorNode {
            parent: Some(parent),
            children: Vec::new(),
            deleted: false,
            kind: EditNodeKind::Source(SourceElem {
                ns,
                atom,
                canon_name: canon_tag_name(ns, &lower_name),
                start_tag: ByteSpan::new(lt, start_tag_hi),
                tag_name: ByteSpan::new(name_lo, name_hi),
                close_delim_len,
                attr_insert_pos,
                is_void,
                self_closing: foreign_self_close,
                attrs,
                inner: ByteSpan::new(start_tag_hi, start_tag_hi),
                outer: ByteSpan::new(lt, start_tag_hi),
                ..Default::default()
            }),
        });
        self.nodes[parent.0 as usize].children.push(id);

        if is_void || foreign_self_close {
            return Ok(());
        }
        if ns == Namespace::Html && atom == TagAtom::Plaintext {
            self.pos = self.src.len();
            self.close_implicit(id, self.src.len());
            return Ok(());
        }
        if is_rawtext_tag(ns, atom) || is_rcdata_tag(ns, atom) {
            self.scan_rawtext_body(id, &lower_name, atom == TagAtom::Script);
            return Ok(());
        }
        self.stack.push(OpenFrame {
            id,
            ns,
            atom,
            html_integration,
        });
        Ok(())
    }

    fn scan_one_attr(&mut self, ws_start: usize) -> Option<HtmlAttrSpan> {
        let name_lo = self.pos;
        self.pos += usize::from(self.pos < self.src.len());
        while self.pos < self.src.len()
            && !is_tag_delimiter(self.src[self.pos])
            && self.src[self.pos] != b'='
        {
            self.pos += 1;
        }
        let name = ByteSpan::new(name_lo, self.pos);
        let after_name = self.pos;
        self.skip_ws();
        let make = |eq_pos, value_raw, value_inner, quote, end| {
            Some(HtmlAttrSpan {
                ws_start,
                name,
                eq_pos,
                value_raw,
                value_inner,
                quote,
                full: ByteSpan::new(ws_start, end),
            })
        };
        if self.src.get(self.pos) != Some(&b'=') {
            self.pos = after_name;
            return make(None, None, None, AttrQuote::Boolean, name.end);
        }
        let eq = self.pos;
        self.pos += 1;
        self.skip_ws();
        let &b = self.src.get(self.pos)?;
        if b == b'"' || b == b'\'' {
            let raw_lo = self.pos;
            let inner_hi = raw_lo + 1 + memchr::memchr(b, &self.src[raw_lo + 1..])?;
            self.pos = inner_hi + 1;
            let q = if b == b'"' {
                AttrQuote::Double
            } else {
                AttrQuote::Single
            };
            return make(
                Some(eq),
                Some(ByteSpan::new(raw_lo, self.pos)),
                Some(ByteSpan::new(raw_lo + 1, inner_hi)),
                q,
                self.pos,
            );
        }
        if b == b'>' {
            return make(Some(eq), None, None, AttrQuote::Boolean, self.pos);
        }
        let raw_lo = self.pos;
        while self.pos < self.src.len()
            && !is_html_ws(self.src[self.pos])
            && self.src[self.pos] != b'>'
        {
            self.pos += 1;
        }
        if self.pos >= self.src.len() {
            return None;
        }
        let span = ByteSpan::new(raw_lo, self.pos);
        make(
            Some(eq),
            Some(span),
            Some(span),
            AttrQuote::Unquoted,
            self.pos,
        )
    }

    fn scan_rawtext_body(&mut self, id: HtmlNodeId, tag_lower: &[u8], is_script: bool) {
        let base = self.pos;
        if let (Some(off), _) = find_rawtext_end(&self.src[base..], tag_lower, is_script, false) {
            let end_lo = base + off;
            let end_name_hi = end_lo + 2 + tag_lower.len();
            let end_hi = memchr::memchr(b'>', &self.src[end_name_hi..])
                .map_or(self.src.len(), |o| end_name_hi + o + 1);
            self.pos = end_hi;
            self.close_explicit(id, end_lo, end_hi, ByteSpan::new(end_lo + 2, end_name_hi));
        } else {
            self.pos = self.src.len();
            self.close_implicit(id, self.src.len());
        }
    }

    fn pop_html_if(&mut self, lt: usize, multi: bool, pred: impl Fn(TagAtom) -> bool) {
        while let Some(f) = self
            .stack
            .pop_if(|f| f.ns == Namespace::Html && pred(f.atom))
        {
            self.close_implicit(f.id, lt);
            if !multi {
                break;
            }
        }
    }

    fn apply_implicit_closes(&mut self, incoming: TagAtom, lt: usize) {
        use TagAtom::*;
        if (incoming.flags() & meta::P_CLOSER) != 0 {
            self.close_in_scope(&[P], &[], meta::BARRIER_DEFAULT | meta::BARRIER_BUTTON, lt);
        }
        match incoming {
            Li => self.close_in_scope(&[Li], &[], meta::BARRIER_DEFAULT | meta::BARRIER_LIST, lt),
            Dd | Dt => self.close_in_scope(&[Dd, Dt], &[Dl], meta::BARRIER_DEFAULT, lt),
            Option => self.pop_html_if(lt, false, |a| a == Option),
            Optgroup => self.pop_html_if(lt, true, |a| matches!(a, Option | Optgroup)),
            a if a.is_heading() => self.pop_html_if(lt, false, TagAtom::is_heading),
            Body | Frameset => self.close_in_scope(&[Head], &[], meta::BARRIER_DEFAULT, lt),
            Td | Th => self.close_in_scope(
                &[Td, Th],
                &[Tr, Tbody, Thead, Tfoot, Table, Template],
                0,
                lt,
            ),
            Tr => self.close_in_scope(
                &[Tr, Td, Th],
                &[Tbody, Thead, Tfoot, Table, Template],
                0,
                lt,
            ),
            Tbody | Thead | Tfoot | Caption | Colgroup => self.close_in_scope(
                &[Tbody, Thead, Tfoot, Tr, Td, Th, Caption, Colgroup],
                &[Table, Template],
                0,
                lt,
            ),
            Rb | Rtc => self.close_in_scope(&[Rb, Rt, Rtc, Rp], &[Ruby], meta::BARRIER_DEFAULT, lt),
            Rt | Rp => self.close_in_scope(&[Rb, Rt, Rp], &[Ruby], meta::BARRIER_DEFAULT, lt),
            _ => {}
        }
        if !matches!(incoming, Col | Template) {
            self.pop_html_if(lt, false, |a| a == Colgroup);
        }
    }

    fn close_in_scope(
        &mut self,
        targets: &[TagAtom],
        barriers: &[TagAtom],
        barrier_mask: u32,
        lt: usize,
    ) {
        let mut match_idx = None;
        for (i, f) in self.stack.iter().enumerate().rev() {
            if f.ns != Namespace::Html {
                if is_special_foreign(f.ns, f.atom) {
                    break;
                }
                continue;
            }
            if targets.contains(&f.atom) {
                match_idx = Some(i);
                break;
            }
            if barriers.contains(&f.atom) || (f.atom.flags() & barrier_mask) != 0 {
                break;
            }
        }
        if let Some(idx) = match_idx {
            while self.stack.len() > idx {
                let f = self.stack.pop().unwrap();
                self.close_implicit(f.id, lt);
            }
        }
    }

    fn scan_end_tag(&mut self, lt: usize) {
        let name_lo = lt + 2;
        let name_hi = self.scan_tag_name_end(name_lo);
        let Some(gt_off) = memchr::memchr(b'>', &self.src[name_hi..]) else {
            self.pos = self.src.len();
            return;
        };
        let end_hi = name_hi + gt_off + 1;
        self.pos = end_hi;

        let raw_name = &self.src[name_lo..name_hi];
        let is_doc_close = matches!(
            TagAtom::from_ascii_ci(raw_name),
            TagAtom::Body | TagAtom::Html
        );
        for i in (0..self.stack.len()).rev() {
            let f = self.stack[i];
            if let EditNodeKind::Source(s) = &self.nodes[f.id.0 as usize].kind
                && s.tag_name.as_bytes(self.src).eq_ignore_ascii_case(raw_name)
            {
                while self.stack.len() > i + 1 {
                    let popped = self.stack.pop().unwrap();
                    self.close_implicit(popped.id, lt);
                }
                let matched = self.stack.pop().unwrap();
                self.close_explicit(matched.id, lt, end_hi, ByteSpan::new(name_lo, name_hi));
                return;
            }
            let barrier = if f.ns == Namespace::Html {
                matches!(
                    f.atom,
                    TagAtom::Table | TagAtom::Template | TagAtom::Html | TagAtom::Body
                )
            } else {
                is_special_foreign(f.ns, f.atom)
            };
            if !is_doc_close && barrier {
                return;
            }
        }
    }
}

// ================================================================================================
// HtmlEditor
// ================================================================================================

struct PreparedElem {
    ns: Namespace,
    atom: TagAtom,
    canon_name: String,
    is_void: bool,
    text_bytes: Option<Vec<u8>>,
}

fn prepare_elem_spec(
    parent_ns: Namespace,
    tag: &str,
    attrs: &[(String, String)],
    text: Option<&str>,
) -> Result<PreparedElem, HtmlEditError> {
    if !is_valid_tag_name_strict(tag) {
        return Err(HtmlEditError::InvalidTagName);
    }
    if attrs.iter().any(|(k, _)| !is_valid_attr_name_strict(k)) {
        return Err(HtmlEditError::InvalidAttributeName);
    }
    let lower = tag.to_ascii_lowercase();
    let atom = TagAtom::from_lower(lower.as_bytes());
    let ns = match (parent_ns, atom) {
        (Namespace::Html, TagAtom::Svg) => Namespace::Svg,
        (Namespace::Html, TagAtom::Math) => Namespace::MathMl,
        _ => parent_ns,
    };
    let is_void = ns == Namespace::Html && atom.is_serialize_void();
    let text_bytes = match text {
        Some(t) if !t.is_empty() => {
            if is_void {
                return Err(HtmlEditError::VoidElement);
            }
            Some(format_text_for_context(ns, atom, &lower, t)?)
        }
        _ => None,
    };
    Ok(PreparedElem {
        ns,
        atom,
        canon_name: canon_tag_name(ns, lower.as_bytes()),
        is_void,
        text_bytes,
    })
}

fn upsert_attr(attrs: &mut Vec<(String, String)>, ns: Namespace, name: &str, value: &str) {
    if let Some((_, v)) = attrs
        .iter_mut()
        .find(|(k, _)| attr_name_matches(ns, k.as_bytes(), name.as_bytes()))
    {
        *v = String::from(value);
    } else {
        attrs.push((String::from(name), String::from(value)));
    }
}

/// Lossless, byte-preserving HTML5 byte-span editor.
#[derive(Debug, Clone)]
pub struct HtmlEditor {
    src: Vec<u8>,
    nodes: Vec<EditorNode>,
    reordered_parents: BTreeMap<HtmlNodeId, Vec<ByteSpan>>,
    dirty: bool,
}

impl HtmlEditor {
    /// Parses UTF-8 HTML5 bytes into a lossless [`HtmlEditor`] using default [`HtmlParseOptions`].
    pub fn parse(src: &[u8]) -> Result<Self, HtmlEditError> {
        Self::parse_with_options(src, &HtmlParseOptions::default())
    }

    /// Parses UTF-8 HTML5 bytes with explicit [`HtmlParseOptions`].
    pub fn parse_with_options(src: &[u8], opts: &HtmlParseOptions) -> Result<Self, HtmlEditError> {
        Self::from_utf8_vec_with_options(src.to_vec(), opts)
    }

    /// Parses an owned UTF-8 byte vector without copying `src`.
    pub fn from_utf8_vec(src: Vec<u8>) -> Result<Self, HtmlEditError> {
        Self::from_utf8_vec_with_options(src, &HtmlParseOptions::default())
    }

    fn from_utf8_vec_with_options(
        src: Vec<u8>,
        opts: &HtmlParseOptions,
    ) -> Result<Self, HtmlEditError> {
        core::str::from_utf8(&src).map_err(|_| HtmlEditError::InvalidUtf8)?;
        let nodes = SpanParser::new(&src, opts)?.parse()?;
        Ok(Self {
            src,
            nodes,
            reordered_parents: BTreeMap::new(),
            dirty: false,
        })
    }

    /// Original epoch-0 UTF-8 source bytes.
    #[inline]
    #[must_use]
    pub fn source(&self) -> &[u8] {
        &self.src
    }

    /// Returns the virtual document root handle ([`HtmlNodeId::DOCUMENT`]).
    #[inline]
    #[must_use]
    pub const fn root(&self) -> HtmlNodeId {
        HtmlNodeId::DOCUMENT
    }

    /// Returns `true` if no mutations have been applied since parsing.
    #[inline]
    #[must_use]
    pub const fn is_clean(&self) -> bool {
        !self.dirty
    }

    #[inline]
    fn get_live(&self, id: HtmlNodeId) -> Option<&EditorNode> {
        self.nodes.get(id.0 as usize).filter(|n| !n.deleted)
    }

    #[inline]
    fn get_live_mut(&mut self, id: HtmlNodeId) -> Option<&mut EditorNode> {
        self.nodes.get_mut(id.0 as usize).filter(|n| !n.deleted)
    }

    fn node_context(
        &self,
        id: HtmlNodeId,
        allow_doc: bool,
    ) -> Result<(Namespace, TagAtom, String, bool, bool), HtmlEditError> {
        let n = self.get_live(id).ok_or(HtmlEditError::NodeNotFound)?;
        let (ns, atom, cn, is_void) = match n.elem_meta() {
            Some(m) => m,
            None if allow_doc => (Namespace::Html, TagAtom::Other, "", false),
            None => return Err(HtmlEditError::InvalidTarget),
        };
        let replaced = matches!(&n.kind, EditNodeKind::Source(s) if s.replaced_outer.is_some());
        Ok((ns, atom, cn.to_ascii_lowercase(), is_void, replaced))
    }

    fn walk_elements(&self, mut visit: impl FnMut(HtmlNodeId, &EditorNode) -> bool) {
        let mut stack = vec![HtmlNodeId::DOCUMENT];
        while let Some(id) = stack.pop() {
            let Some(n) = self.get_live(id) else {
                continue;
            };
            if n.is_element() && !visit(id, n) {
                return;
            }
            for &cid in n.children.iter().rev() {
                stack.push(cid);
            }
        }
    }

    /// Returns source byte spans for a live parsed element (`None` for document or synthetic nodes).
    #[cfg_attr(not(feature = "cst"), allow(dead_code))]
    #[must_use]
    pub(crate) fn element_span(&self, id: HtmlNodeId) -> Option<HtmlElementSpan> {
        let node = self.get_live(id)?;
        let EditNodeKind::Source(s) = &node.kind else {
            return None;
        };
        Some(HtmlElementSpan {
            id,
            parent: node.parent,
            namespace: s.ns,
            start_tag: s.start_tag,
            tag_name: s.tag_name,
            inner: s.inner,
            end_tag: s.end_tag,
            outer: s.outer,
            is_void: s.is_void,
            self_closing: s.self_closing,
        })
    }

    /// Returns the canonical (lowercased or SVG-adjusted) tag name for a live element.
    #[must_use]
    pub fn tag_name(&self, id: HtmlNodeId) -> Option<&str> {
        self.get_live(id)?.canon_name()
    }

    /// Returns the original-casing tag name for a live element.
    #[must_use]
    pub fn raw_tag_name(&self, id: HtmlNodeId) -> Option<&str> {
        match &self.get_live(id)?.kind {
            EditNodeKind::Source(s) => s
                .renamed_tag
                .as_deref()
                .or_else(|| core::str::from_utf8(s.tag_name.as_bytes(&self.src)).ok()),
            EditNodeKind::SynthElem { tag, .. } => Some(tag),
            EditNodeKind::Document | EditNodeKind::RawBytes(_) => None,
        }
    }

    /// Returns the namespace of a live element.
    #[must_use]
    pub fn namespace(&self, id: HtmlNodeId) -> Option<Namespace> {
        self.get_live(id)?.elem_meta().map(|m| m.0)
    }

    /// Returns the parent node of a live node.
    #[must_use]
    pub fn parent(&self, id: HtmlNodeId) -> Option<HtmlNodeId> {
        self.get_live(id)?.parent
    }

    /// Returns all live direct child element handles of `node` in document order.
    #[must_use]
    pub fn children(&self, node: HtmlNodeId) -> Vec<HtmlNodeId> {
        let Some(n) = self.get_live(node) else {
            return Vec::new();
        };
        n.children
            .iter()
            .copied()
            .filter(|&cid| self.get_live(cid).is_some_and(EditorNode::is_element))
            .collect()
    }

    /// Returns the current logical attribute value on `id` (reflecting pending edits).
    #[must_use]
    pub fn get_attribute(&self, id: HtmlNodeId, name: &str) -> Option<String> {
        match &self.get_live(id)?.kind {
            EditNodeKind::Source(s) => {
                if let Some(i) = s.find_attr_idx(&self.src, name.as_bytes()) {
                    return Some(match s.attr_edits.get(i) {
                        Some(ExistingAttrEdit::Modified {
                            new_value: Some(nv),
                            ..
                        }) => nv.clone(),
                        _ => s.attrs[i]
                            .value_inner
                            .map(|v| {
                                decode_attr_entities(v.as_bytes(&self.src), false, &mut Vec::new())
                            })
                            .unwrap_or_default(),
                    });
                }
                s.added_attrs
                    .iter()
                    .find(|(k, _)| attr_name_matches(s.ns, k.as_bytes(), name.as_bytes()))
                    .map(|(_, v)| v.clone())
            }
            EditNodeKind::SynthElem { ns, attrs, .. } => attrs
                .iter()
                .find(|(k, _)| attr_name_matches(*ns, k.as_bytes(), name.as_bytes()))
                .map(|(_, v)| v.clone()),
            EditNodeKind::Document | EditNodeKind::RawBytes(_) => None,
        }
    }

    /// Returns `true` if `id` currently has an attribute matching `name`.
    #[must_use]
    pub fn has_attribute(&self, id: HtmlNodeId, name: &str) -> bool {
        self.get_attribute(id, name).is_some()
    }

    /// Finds all live elements matching `tag` (ASCII case-insensitive) in document order.
    #[must_use]
    pub fn find_elements_by_tag(&self, tag: &str) -> Vec<HtmlNodeId> {
        let mut out = Vec::new();
        self.walk_elements(|id, n| {
            if n.canon_name()
                .is_some_and(|cn| cn.eq_ignore_ascii_case(tag))
            {
                out.push(id);
            }
            true
        });
        out
    }

    /// Finds the first live element with `id == want` in document order.
    #[must_use]
    pub fn find_element_by_id(&self, want: &str) -> Option<HtmlNodeId> {
        let mut found = None;
        self.walk_elements(|id, _| {
            if self.get_attribute(id, "id").as_deref() == Some(want) {
                found = Some(id);
                return false;
            }
            true
        });
        found
    }

    fn matching_children<'a>(
        &'a self,
        parent: HtmlNodeId,
        tag: &'a str,
    ) -> impl Iterator<Item = HtmlNodeId> + 'a {
        self.get_live(parent)
            .into_iter()
            .flat_map(|p| p.children.iter().copied())
            .filter(move |&cid| {
                self.get_live(cid)
                    .and_then(EditorNode::canon_name)
                    .is_some_and(|cn| cn.eq_ignore_ascii_case(tag))
            })
    }

    /// Finds the first live direct child element of `parent` matching `tag` (ASCII CI).
    #[must_use]
    pub fn find_child_by_tag(&self, parent: HtmlNodeId, tag: &str) -> Option<HtmlNodeId> {
        self.matching_children(parent, tag).next()
    }

    /// Returns all live sibling elements (including `node`) sharing `node`'s tag name (ASCII CI).
    #[must_use]
    pub fn same_name_siblings(&self, node: HtmlNodeId) -> Vec<HtmlNodeId> {
        let Some(n) = self.get_live(node) else {
            return Vec::new();
        };
        let (Some(parent), Some(want)) = (n.parent, n.canon_name()) else {
            return Vec::new();
        };
        self.matching_children(parent, want).collect()
    }

    /// Applies a single [`HtmlEditOp`].
    pub fn apply(&mut self, op: HtmlEditOp) -> Result<(), HtmlEditError> {
        match op {
            HtmlEditOp::SetAttribute { node, name, value } => {
                self.set_attribute(node, &name, &value)
            }
            HtmlEditOp::RemoveAttribute { node, name } => self.remove_attribute(node, &name),
            HtmlEditOp::RenameAttribute {
                node,
                old_name,
                new_name,
            } => self.rename_attribute(node, &old_name, &new_name),
            HtmlEditOp::SetText { node, text } => self.set_text(node, &text),
            HtmlEditOp::SetValue { node, value } => self.set_value(node, &value),
            HtmlEditOp::RemoveElement { node } => self.remove_element(node),
            HtmlEditOp::InsertChild { parent, pos, child } => {
                self.insert_child(parent, pos, child).map(|_| ())
            }
            HtmlEditOp::ReplaceElement { node, replacement } => {
                self.replace_element(node, replacement)
            }
            HtmlEditOp::RenameElement { node, new_tag } => self.rename_element(node, &new_tag),
        }
    }

    /// Applies a sequence of [`HtmlEditOp`]s in order.
    pub fn apply_all(
        &mut self,
        ops: impl IntoIterator<Item = HtmlEditOp>,
    ) -> Result<(), HtmlEditError> {
        for op in ops {
            self.apply(op)?;
        }
        Ok(())
    }

    #[inline]
    fn live_elem_mut(
        &mut self,
        id: HtmlNodeId,
    ) -> Result<(&[u8], &mut EditNodeKind), HtmlEditError> {
        let en = self
            .nodes
            .get_mut(id.0 as usize)
            .filter(|n| !n.deleted)
            .ok_or(HtmlEditError::NodeNotFound)?;
        match &en.kind {
            EditNodeKind::Source(s) if s.replaced_outer.is_none() => Ok((&self.src, &mut en.kind)),
            EditNodeKind::SynthElem { .. } => Ok((&self.src, &mut en.kind)),
            _ => Err(HtmlEditError::InvalidTarget),
        }
    }

    /// Updates an existing attribute (preserving quote style and surrounding whitespace) or
    /// inserts a new attribute cleanly before `>` / `/>`.
    pub fn set_attribute(
        &mut self,
        node: HtmlNodeId,
        name: &str,
        value: &str,
    ) -> Result<(), HtmlEditError> {
        if !is_valid_attr_name_strict(name) {
            return Err(HtmlEditError::InvalidAttributeName);
        }
        let (src, kind) = self.live_elem_mut(node)?;
        match kind {
            EditNodeKind::Source(s) => {
                s.ensure_edits();
                if let Some(i) = s.find_attr_idx(src, name.as_bytes()).or_else(|| {
                    (0..s.attrs.len()).find(|&i| {
                        matches!(s.attr_edits[i], ExistingAttrEdit::Removed)
                            && attr_name_matches(
                                s.ns,
                                s.attrs[i].name.as_bytes(src),
                                name.as_bytes(),
                            )
                    })
                }) {
                    s.set_attr_edit(i, None, Some(String::from(value)));
                } else {
                    upsert_attr(&mut s.added_attrs, s.ns, name, value);
                }
            }
            EditNodeKind::SynthElem { ns, attrs, .. } => upsert_attr(attrs, *ns, name, value),
            _ => unreachable!(),
        }
        self.dirty = true;
        Ok(())
    }

    /// Removes all occurrences of `name` on `node` along with its leading separator cleanly.
    pub fn remove_attribute(&mut self, node: HtmlNodeId, name: &str) -> Result<(), HtmlEditError> {
        if !is_valid_attr_name_strict(name) {
            return Err(HtmlEditError::InvalidAttributeName);
        }
        let (src, kind) = self.live_elem_mut(node)?;
        let (ns, extra, mut found) = match kind {
            EditNodeKind::Source(s) => {
                s.ensure_edits();
                let mut hit = false;
                for i in 0..s.attrs.len() {
                    if s.attr_name_at(src, i)
                        .is_some_and(|cur| attr_name_matches(s.ns, cur, name.as_bytes()))
                    {
                        s.attr_edits[i] = ExistingAttrEdit::Removed;
                        hit = true;
                    }
                }
                (s.ns, &mut s.added_attrs, hit)
            }
            EditNodeKind::SynthElem { ns, attrs, .. } => (*ns, attrs, false),
            _ => unreachable!(),
        };
        let before = extra.len();
        extra.retain(|(k, _)| !attr_name_matches(ns, k.as_bytes(), name.as_bytes()));
        found |= extra.len() != before;
        if !found {
            return Err(HtmlEditError::AttributeNotFound);
        }
        self.dirty = true;
        Ok(())
    }

    /// Renames an existing attribute on `node` in place, preserving its quote style and value.
    pub fn rename_attribute(
        &mut self,
        node: HtmlNodeId,
        old_name: &str,
        new_name: &str,
    ) -> Result<(), HtmlEditError> {
        if !is_valid_attr_name_strict(old_name) || !is_valid_attr_name_strict(new_name) {
            return Err(HtmlEditError::InvalidAttributeName);
        }
        let (src, kind) = self.live_elem_mut(node)?;
        let (ns, extra) = match kind {
            EditNodeKind::Source(s) => {
                s.ensure_edits();
                if let Some(i) = s.find_attr_idx(src, old_name.as_bytes()) {
                    s.set_attr_edit(i, Some(String::from(new_name)), None);
                    self.dirty = true;
                    return Ok(());
                }
                (s.ns, &mut s.added_attrs)
            }
            EditNodeKind::SynthElem { ns, attrs, .. } => (*ns, attrs),
            _ => unreachable!(),
        };
        let Some((k, _)) = extra
            .iter_mut()
            .find(|(k, _)| attr_name_matches(ns, k.as_bytes(), old_name.as_bytes()))
        else {
            return Err(HtmlEditError::AttributeNotFound);
        };
        *k = String::from(new_name);
        self.dirty = true;
        Ok(())
    }

    fn set_inner_content_impl(
        &mut self,
        node: HtmlNodeId,
        content: &str,
        is_raw: bool,
    ) -> Result<(), HtmlEditError> {
        let (ns, atom, tag_lower, is_void, replaced) = self.node_context(node, false)?;
        if is_void {
            return Err(HtmlEditError::VoidElement);
        }
        if replaced {
            return Err(HtmlEditError::InvalidTarget);
        }
        let raw_bytes = spec_raw_bytes(ns, atom, &tag_lower, is_raw, content)?;
        let old_children = core::mem::take(&mut self.nodes[node.0 as usize].children);
        for cid in old_children {
            self.mark_subtree_deleted(cid);
        }
        let synth_id = (!raw_bytes.is_empty()).then(|| self.push_raw_node(node, raw_bytes));
        let en = &mut self.nodes[node.0 as usize];
        if let EditNodeKind::Source(s) = &mut en.kind {
            s.inner_replaced = true;
        }
        if let Some(sid) = synth_id {
            en.children.push(sid);
        }
        self.dirty = true;
        Ok(())
    }

    /// Replaces `node`'s inner content with safely escaped text (or validated rawtext for
    /// `<script>` / `<style>`).
    pub fn set_text(&mut self, node: HtmlNodeId, text: &str) -> Result<(), HtmlEditError> {
        self.set_inner_content_impl(node, text, false)
    }

    /// Alias for [`Self::set_text`].
    #[inline]
    pub fn set_value(&mut self, node: HtmlNodeId, value: &str) -> Result<(), HtmlEditError> {
        self.set_text(node, value)
    }

    /// Replaces `node`'s inner content with raw HTML bytes (validating rawtext breakout if
    /// `node` is a `<script>` / `<style>` element).
    pub fn set_inner_html(
        &mut self,
        node: HtmlNodeId,
        raw_html: &str,
    ) -> Result<(), HtmlEditError> {
        self.set_inner_content_impl(node, raw_html, true)
    }

    fn push_raw_node(&mut self, parent: HtmlNodeId, bytes: Vec<u8>) -> HtmlNodeId {
        let id = HtmlNodeId(self.nodes.len() as u32);
        self.nodes.push(EditorNode {
            parent: Some(parent),
            children: Vec::new(),
            deleted: false,
            kind: EditNodeKind::RawBytes(bytes),
        });
        id
    }

    fn mark_subtree_deleted(&mut self, root: HtmlNodeId) {
        let mut stack = vec![root];
        while let Some(id) = stack.pop() {
            if let Some(n) = self.nodes.get_mut(id.0 as usize) {
                n.deleted = true;
                stack.extend(n.children.iter().copied());
            }
        }
    }

    /// Removes `node`'s exact outer byte span, leaving all sibling tags and untouched formatting
    /// 100% verbatim.
    pub fn remove_element(&mut self, node: HtmlNodeId) -> Result<(), HtmlEditError> {
        if node.is_document() {
            return Err(HtmlEditError::InvalidTarget);
        }
        let _ = self.get_live(node).ok_or(HtmlEditError::NodeNotFound)?;
        self.mark_subtree_deleted(node);
        self.dirty = true;
        Ok(())
    }

    /// Inserts a child node inside `parent` at `pos`, returning the new node's [`HtmlNodeId`].
    pub fn insert_child(
        &mut self,
        parent: HtmlNodeId,
        pos: HtmlInsertPos,
        child: HtmlChildSpec,
    ) -> Result<HtmlNodeId, HtmlEditError> {
        let (parent_ns, parent_atom, parent_lower, is_void, replaced) =
            self.node_context(parent, true)?;
        if is_void {
            return Err(HtmlEditError::VoidElement);
        }
        if replaced {
            return Err(HtmlEditError::InvalidTarget);
        }
        let slot = self.resolve_insert_slot(parent, pos)?;
        let new_id = self.alloc_child_spec(parent, parent_ns, parent_atom, &parent_lower, child)?;
        self.nodes[parent.0 as usize].children.insert(slot, new_id);
        self.dirty = true;
        Ok(new_id)
    }

    /// Replaces `node`'s exact outer byte span with `replacement`.
    pub fn replace_element(
        &mut self,
        node: HtmlNodeId,
        replacement: HtmlChildSpec,
    ) -> Result<(), HtmlEditError> {
        if node.is_document() {
            return Err(HtmlEditError::InvalidTarget);
        }
        let parent = self
            .get_live(node)
            .ok_or(HtmlEditError::NodeNotFound)?
            .parent
            .unwrap_or(HtmlNodeId::DOCUMENT);
        let (parent_ns, parent_atom, parent_lower, _, _) = self.node_context(parent, true)?;
        let rendered =
            render_child_spec_bytes(parent_ns, parent_atom, &parent_lower, &replacement)?;
        let old_children = core::mem::take(&mut self.nodes[node.0 as usize].children);
        for cid in old_children {
            self.mark_subtree_deleted(cid);
        }
        let en = self.get_live_mut(node).ok_or(HtmlEditError::NodeNotFound)?;
        match &mut en.kind {
            EditNodeKind::Source(s) => s.replaced_outer = Some(rendered),
            _ => en.kind = EditNodeKind::RawBytes(rendered),
        }
        self.dirty = true;
        Ok(())
    }

    /// Renames `node`'s start tag name (and explicit end tag name, if present).
    pub fn rename_element(&mut self, node: HtmlNodeId, new_tag: &str) -> Result<(), HtmlEditError> {
        if node.is_document() {
            return Err(HtmlEditError::InvalidTarget);
        }
        if !is_valid_tag_name_strict(new_tag) {
            return Err(HtmlEditError::InvalidTagName);
        }
        let lower = new_tag.to_ascii_lowercase();
        let new_atom = TagAtom::from_lower(lower.as_bytes());
        let (ns, new_is_void) = {
            let en = self.get_live(node).ok_or(HtmlEditError::NodeNotFound)?;
            match &en.kind {
                EditNodeKind::Source(s) if s.replaced_outer.is_none() => {
                    let nv = s.ns == Namespace::Html && new_atom.is_serialize_void();
                    if s.is_void != nv {
                        return Err(HtmlEditError::InvalidTarget);
                    }
                    (s.ns, nv)
                }
                EditNodeKind::SynthElem { ns, .. } => {
                    let nv = *ns == Namespace::Html && new_atom.is_serialize_void();
                    if nv
                        && en
                            .children
                            .iter()
                            .any(|&cid| !self.nodes[cid.0 as usize].deleted)
                    {
                        return Err(HtmlEditError::VoidElement);
                    }
                    (*ns, nv)
                }
                _ => return Err(HtmlEditError::InvalidTarget),
            }
        };
        if !new_is_void && (is_rawtext_tag(ns, new_atom) || is_rcdata_tag(ns, new_atom)) {
            let inner_bytes = self.render_element_inner_bytes(node)?;
            let inner_str =
                core::str::from_utf8(&inner_bytes).map_err(|_| HtmlEditError::UnsafeRawText)?;
            validate_rawtext_content(&lower, inner_str)?;
        }
        let en = self.get_live_mut(node).ok_or(HtmlEditError::NodeNotFound)?;
        match &mut en.kind {
            EditNodeKind::Source(s) if s.replaced_outer.is_none() => {
                s.renamed_tag = Some(String::from(new_tag));
                s.atom = new_atom;
                s.canon_name = canon_tag_name(s.ns, lower.as_bytes());
            }
            EditNodeKind::SynthElem {
                ns,
                atom,
                tag,
                canon_name,
                is_void,
                ..
            } => {
                *tag = String::from(new_tag);
                *atom = new_atom;
                *is_void = new_is_void;
                *canon_name = canon_tag_name(*ns, lower.as_bytes());
            }
            _ => return Err(HtmlEditError::InvalidTarget),
        }
        self.dirty = true;
        Ok(())
    }

    fn resolve_insert_slot(
        &self,
        parent: HtmlNodeId,
        pos: HtmlInsertPos,
    ) -> Result<usize, HtmlEditError> {
        let kids = &self.nodes[parent.0 as usize].children;
        let find_live = |anchor: HtmlNodeId| {
            kids.iter()
                .position(|&cid| cid == anchor && !self.nodes[cid.0 as usize].deleted)
                .ok_or(HtmlEditError::NodeNotFound)
        };
        match pos {
            HtmlInsertPos::First => Ok(kids
                .iter()
                .position(|&cid| !self.nodes[cid.0 as usize].deleted)
                .unwrap_or(0)),
            HtmlInsertPos::Last => Ok(kids.len()),
            HtmlInsertPos::At(target_idx) => {
                let mut live_seen = 0usize;
                for (raw_i, &cid) in kids.iter().enumerate() {
                    let n = &self.nodes[cid.0 as usize];
                    if n.deleted || !n.is_element() {
                        continue;
                    }
                    if live_seen == target_idx {
                        return Ok(raw_i);
                    }
                    live_seen += 1;
                }
                (live_seen == target_idx)
                    .then_some(kids.len())
                    .ok_or(HtmlEditError::NodeNotFound)
            }
            HtmlInsertPos::Before(anchor) => find_live(anchor),
            HtmlInsertPos::After(anchor) => find_live(anchor).map(|i| i + 1),
        }
    }

    fn alloc_child_spec(
        &mut self,
        parent: HtmlNodeId,
        parent_ns: Namespace,
        parent_atom: TagAtom,
        parent_lower: &str,
        spec: HtmlChildSpec,
    ) -> Result<HtmlNodeId, HtmlEditError> {
        match spec {
            HtmlChildSpec::Element { tag, attrs, text } => {
                let prep = prepare_elem_spec(parent_ns, &tag, &attrs, text.as_deref())?;
                let elem_id = HtmlNodeId(self.nodes.len() as u32);
                self.nodes.push(EditorNode {
                    parent: Some(parent),
                    children: Vec::new(),
                    deleted: false,
                    kind: EditNodeKind::SynthElem {
                        ns: prep.ns,
                        atom: prep.atom,
                        tag,
                        canon_name: prep.canon_name,
                        attrs,
                        is_void: prep.is_void,
                    },
                });
                if let Some(tb) = prep.text_bytes {
                    let tid = self.push_raw_node(elem_id, tb);
                    self.nodes[elem_id.0 as usize].children.push(tid);
                }
                Ok(elem_id)
            }
            HtmlChildSpec::Text(text) => {
                let bytes = spec_raw_bytes(parent_ns, parent_atom, parent_lower, false, &text)?;
                Ok(self.push_raw_node(parent, bytes))
            }
            HtmlChildSpec::RawHtml(raw) => {
                let bytes = spec_raw_bytes(parent_ns, parent_atom, parent_lower, true, &raw)?;
                Ok(self.push_raw_node(parent, bytes))
            }
        }
    }

    fn render_synthetic_node(&self, id: HtmlNodeId, out: &mut Vec<u8>) {
        let mut stack = vec![(id, false)];
        while let Some((nid, closing)) = stack.pop() {
            let node = &self.nodes[nid.0 as usize];
            if node.deleted {
                continue;
            }
            match &node.kind {
                EditNodeKind::RawBytes(b) if !closing => out.extend_from_slice(b),
                EditNodeKind::SynthElem {
                    tag,
                    attrs,
                    is_void,
                    ..
                } => {
                    if closing {
                        out.extend_from_slice(b"</");
                        out.extend_from_slice(tag.as_bytes());
                        out.push(b'>');
                    } else {
                        write_open_tag(tag, attrs, out);
                        if !*is_void {
                            stack.push((nid, true));
                            for &cid in node.children.iter().rev() {
                                stack.push((cid, false));
                            }
                        }
                    }
                }
                _ => {}
            }
        }
    }

    /// Reorders the live direct children of `parent` according to permutation `new_order`,
    /// preserving live child [`HtmlNodeId`] handles, deleted sibling tombstones, document
    /// preamble/DOCTYPE, `RawBytes` children, and untouched interstitial bytes.
    pub fn reorder_children(
        &mut self,
        parent: HtmlNodeId,
        new_order: &[usize],
    ) -> Result<(), HtmlEditError> {
        let (_, _, _, is_void, replaced) = self.node_context(parent, true)?;
        if is_void || replaced {
            return Err(HtmlEditError::InvalidTarget);
        }
        let live = self.children(parent);
        let len = live.len();
        if new_order.len() != len {
            return Err(HtmlEditError::InvalidTarget);
        }
        let mut seen = vec![false; len];
        for &idx in new_order {
            if idx >= len || seen[idx] {
                return Err(HtmlEditError::InvalidTarget);
            }
            seen[idx] = true;
        }
        if new_order.iter().enumerate().all(|(i, &p)| i == p) {
            return Ok(());
        }

        // Capture the original live source element spans on the first reorder of `parent` so
        // repeated reorders and later edits/deletions never resurrect deleted siblings or touch
        // interstitial preamble/DOCTYPE bytes.
        let src_slots: Vec<ByteSpan> = live
            .iter()
            .filter_map(|&cid| match &self.nodes[cid.0 as usize].kind {
                EditNodeKind::Source(cs) => Some(cs.outer),
                _ => None,
            })
            .collect();
        if !src_slots.is_empty() {
            self.reordered_parents.entry(parent).or_insert(src_slots);
        }

        // Place reordered live children into the existing live element slots of `node.children`,
        // keeping deleted tombstones and non-element (`RawBytes`/text) siblings undisturbed.
        let reordered: Vec<HtmlNodeId> = new_order.iter().map(|&idx| live[idx]).collect();
        let mut r_iter = reordered.into_iter();
        let mut kids = core::mem::take(&mut self.nodes[parent.0 as usize].children);
        for slot in &mut kids {
            let n = &self.nodes[slot.0 as usize];
            if !n.deleted
                && n.is_element()
                && let Some(next_id) = r_iter.next()
            {
                *slot = next_id;
            }
        }
        self.nodes[parent.0 as usize].children = kids;
        self.dirty = true;
        Ok(())
    }

    fn render_subtree_bytes(&self, node: HtmlNodeId) -> Result<Vec<u8>, HtmlEditError> {
        match &self.nodes[node.0 as usize].kind {
            EditNodeKind::Source(s) => {
                if self.nodes[node.0 as usize].deleted {
                    return Ok(Vec::new());
                }
                if let Some(ref repl) = s.replaced_outer {
                    return Ok(repl.clone());
                }
                let (lo, hi) = (s.outer.start, s.outer.end);
                let mut raw: Vec<(usize, usize, Vec<u8>)> = Vec::new();
                self.collect_splices(node, &mut raw)?;
                let mut local = Vec::with_capacity(raw.len());
                for (a, b, r) in raw {
                    if a >= lo && b <= hi {
                        local.push((a - lo, b - lo, r));
                    }
                }
                let (bytes, _) = normalize_and_apply_splices(&self.src[lo..hi], local)?;
                Ok(bytes)
            }
            _ => {
                let mut buf = Vec::new();
                self.render_synthetic_node(node, &mut buf);
                Ok(buf)
            }
        }
    }

    fn render_element_inner_bytes(&self, node: HtmlNodeId) -> Result<Vec<u8>, HtmlEditError> {
        let en = &self.nodes[node.0 as usize];
        if en.deleted {
            return Ok(Vec::new());
        }
        match &en.kind {
            EditNodeKind::Source(s) => {
                if s.is_void {
                    return Ok(Vec::new());
                }
                if s.self_closing || s.inner_replaced {
                    let mut buf = Vec::new();
                    self.render_nodes(&en.children, &mut buf);
                    return Ok(buf);
                }
                let (lo, hi) = (s.inner.start, s.inner.end);
                let mut raw: Vec<(usize, usize, Vec<u8>)> = Vec::new();
                self.collect_splices(node, &mut raw)?;
                let mut local = Vec::new();
                for (a, b, r) in raw {
                    if a >= lo && b <= hi {
                        local.push((a - lo, b - lo, r));
                    }
                }
                let (bytes, _) = normalize_and_apply_splices(&self.src[lo..hi], local)?;
                Ok(bytes)
            }
            EditNodeKind::SynthElem { is_void, .. } => {
                if *is_void {
                    return Ok(Vec::new());
                }
                let mut buf = Vec::new();
                self.render_nodes(&en.children, &mut buf);
                Ok(buf)
            }
            _ => Ok(Vec::new()),
        }
    }

    fn has_edited_inner(&self, root: HtmlNodeId) -> bool {
        let en = &self.nodes[root.0 as usize];
        match &en.kind {
            EditNodeKind::SynthElem { .. } => return true,
            EditNodeKind::Source(s) => {
                if s.renamed_tag.is_some()
                    || s.inner_replaced
                    || self.reordered_parents.contains_key(&root)
                {
                    return true;
                }
            }
            _ => return false,
        }
        let mut stack: Vec<HtmlNodeId> = en.children.clone();
        while let Some(cid) = stack.pop() {
            let cn = &self.nodes[cid.0 as usize];
            if cn.deleted {
                return true;
            }
            match &cn.kind {
                EditNodeKind::Source(cs) => {
                    if cs.replaced_outer.is_some()
                        || cs.renamed_tag.is_some()
                        || cs.inner_replaced
                        || !cs.added_attrs.is_empty()
                        || cs
                            .attr_edits
                            .iter()
                            .any(|e| !matches!(e, ExistingAttrEdit::Unchanged))
                        || self.reordered_parents.contains_key(&cid)
                    {
                        return true;
                    }
                    stack.extend(cn.children.iter().copied());
                }
                EditNodeKind::SynthElem { .. } | EditNodeKind::RawBytes(_) => return true,
                EditNodeKind::Document => {}
            }
        }
        false
    }

    fn validate_edited_rawtext_elements(&self) -> Result<(), HtmlEditError> {
        let mut stack = vec![HtmlNodeId::DOCUMENT];
        while let Some(nid) = stack.pop() {
            let en = &self.nodes[nid.0 as usize];
            if en.deleted {
                continue;
            }
            let raw_ctx = match &en.kind {
                EditNodeKind::Source(s) if s.replaced_outer.is_none() && !s.is_void => {
                    if is_rawtext_tag(s.ns, s.atom) || is_rcdata_tag(s.ns, s.atom) {
                        Some(s.canon_name.to_ascii_lowercase())
                    } else {
                        None
                    }
                }
                EditNodeKind::SynthElem {
                    ns,
                    atom,
                    canon_name,
                    is_void,
                    ..
                } if !*is_void && (is_rawtext_tag(*ns, *atom) || is_rcdata_tag(*ns, *atom)) => {
                    Some(canon_name.to_ascii_lowercase())
                }
                _ => None,
            };
            if let Some(lower) = raw_ctx
                && self.has_edited_inner(nid)
            {
                let inner_bytes = self.render_element_inner_bytes(nid)?;
                let inner_str =
                    core::str::from_utf8(&inner_bytes).map_err(|_| HtmlEditError::UnsafeRawText)?;
                validate_rawtext_content(&lower, inner_str)?;
            }
            if !matches!(&en.kind, EditNodeKind::Source(s) if s.replaced_outer.is_some()) {
                stack.extend(en.children.iter().copied());
            }
        }
        Ok(())
    }

    /// Commits all pending edits into final HTML bytes and minimal sorted non-overlapping splices.
    ///
    /// Untouched regions of the original document are preserved 100% byte-for-byte.
    pub fn commit(&self) -> Result<HtmlCommitResult, HtmlEditError> {
        if !self.dirty {
            return Ok(HtmlCommitResult {
                bytes: self.src.clone(),
                splices: Vec::new(),
            });
        }
        self.validate_edited_rawtext_elements()?;
        let mut raw: Vec<(usize, usize, Vec<u8>)> = Vec::new();
        self.collect_splices(HtmlNodeId::DOCUMENT, &mut raw)?;
        let (bytes, splices) = normalize_and_apply_splices(&self.src, raw)?;
        Ok(HtmlCommitResult { bytes, splices })
    }

    /// Commits pending edits and returns only the final UTF-8 bytes.
    pub fn commit_bytes(&self) -> Result<Vec<u8>, HtmlEditError> {
        self.commit().map(|r| r.bytes)
    }

    /// Commits pending edits and verifies splice integrity plus valid HTML5 re-parse.
    pub fn commit_verified(&self) -> Result<HtmlCommitResult, HtmlEditError> {
        let res = self.commit()?;
        let mut prev_end = 0usize;
        for sp in &res.splices {
            if sp.start > sp.end || sp.end > self.src.len() || sp.start < prev_end {
                return Err(HtmlEditError::VerificationFailed);
            }
            prev_end = sp.end;
        }
        if apply_splices(&self.src, &res.splices) != res.bytes {
            return Err(HtmlEditError::VerificationFailed);
        }
        let _ = parse_html(&res.bytes).map_err(|_| HtmlEditError::VerificationFailed)?;
        Ok(res)
    }

    fn render_nodes(&self, ids: &[HtmlNodeId], out: &mut Vec<u8>) {
        for &id in ids {
            self.render_synthetic_node(id, out);
        }
    }

    fn collect_splices(
        &self,
        root: HtmlNodeId,
        out: &mut Vec<(usize, usize, Vec<u8>)>,
    ) -> Result<(), HtmlEditError> {
        enum Task {
            Visit(HtmlNodeId),
            EmitSynthAt(usize, Vec<HtmlNodeId>),
        }
        let mut stack = vec![Task::Visit(root)];
        while let Some(task) = stack.pop() {
            match task {
                Task::EmitSynthAt(anchor, ids) => {
                    let mut buf = Vec::new();
                    self.render_nodes(&ids, &mut buf);
                    if !buf.is_empty() {
                        out.push((anchor, anchor, buf));
                    }
                }
                Task::Visit(nid) => {
                    let node = &self.nodes[nid.0 as usize];
                    let inner_end = match &node.kind {
                        EditNodeKind::Document => self.src.len(),
                        EditNodeKind::Source(s) => {
                            if node.deleted {
                                out.push((s.outer.start, s.outer.end, Vec::new()));
                                continue;
                            }
                            if let Some(ref repl) = s.replaced_outer {
                                out.push((s.outer.start, s.outer.end, repl.clone()));
                                continue;
                            }
                            self.emit_start_tag_splices(s, out);
                            if !s.self_closing
                                && let (Some(ren), Some(end_name)) =
                                    (&s.renamed_tag, s.end_tag_name)
                            {
                                out.push((end_name.start, end_name.end, ren.as_bytes().to_vec()));
                            }
                            if s.inner_replaced || s.self_closing {
                                if s.self_closing {
                                    let live: Vec<HtmlNodeId> = node
                                        .children
                                        .iter()
                                        .copied()
                                        .filter(|&cid| !self.nodes[cid.0 as usize].deleted)
                                        .collect();
                                    if s.inner_replaced || !live.is_empty() {
                                        let mut buf = vec![b'>'];
                                        self.render_nodes(&live, &mut buf);
                                        buf.extend_from_slice(b"</");
                                        buf.extend_from_slice(
                                            s.renamed_tag.as_deref().map_or_else(
                                                || s.tag_name.as_bytes(&self.src),
                                                str::as_bytes,
                                            ),
                                        );
                                        buf.push(b'>');
                                        let slash_pos = s
                                            .start_tag
                                            .end
                                            .saturating_sub(usize::from(s.close_delim_len));
                                        out.push((slash_pos, s.start_tag.end, buf));
                                    }
                                } else {
                                    let mut buf = Vec::new();
                                    self.render_nodes(&node.children, &mut buf);
                                    out.push((s.inner.start, s.inner.end, buf));
                                }
                                continue;
                            }
                            s.inner.end
                        }
                        _ => continue,
                    };

                    let kids = &node.children;
                    if let Some(slots) = self.reordered_parents.get(&nid)
                        && !slots.is_empty()
                    {
                        // Keep pre-existing deleted source tombstones deleted without overlapping
                        // the recorded live reorder slots.
                        for &cid in kids {
                            if self.nodes[cid.0 as usize].deleted
                                && let EditNodeKind::Source(cs) = &self.nodes[cid.0 as usize].kind
                                && slots
                                    .binary_search_by_key(&cs.outer.start, |s| s.start)
                                    .is_err()
                            {
                                out.push((cs.outer.start, cs.outer.end, Vec::new()));
                            }
                        }
                        let live: Vec<HtmlNodeId> = kids
                            .iter()
                            .copied()
                            .filter(|&cid| !self.nodes[cid.0 as usize].deleted)
                            .collect();
                        let last_slot = slots.len() - 1;
                        for (k, slot) in slots.iter().enumerate() {
                            let mut buf = Vec::new();
                            if k < last_slot {
                                if let Some(&cid) = live.get(k) {
                                    buf = self.render_subtree_bytes(cid)?;
                                }
                            } else {
                                for &cid in live.get(k..).unwrap_or(&[]) {
                                    buf.extend_from_slice(&self.render_subtree_bytes(cid)?);
                                }
                            }
                            out.push((slot.start, slot.end, buf));
                        }
                        continue;
                    }
                    let (mut child_tasks, mut i, mut last_src_end) = (Vec::new(), 0usize, None);
                    while i < kids.len() {
                        if let EditNodeKind::Source(cs) = &self.nodes[kids[i].0 as usize].kind {
                            last_src_end = Some(cs.outer.end);
                            child_tasks.push(Task::Visit(kids[i]));
                            i += 1;
                            continue;
                        }
                        let mut run = Vec::new();
                        while i < kids.len() && !self.nodes[kids[i].0 as usize].is_source() {
                            if !self.nodes[kids[i].0 as usize].deleted {
                                run.push(kids[i]);
                            }
                            i += 1;
                        }
                        if !run.is_empty() {
                            let next_src =
                                kids.get(i)
                                    .and_then(|&id| match &self.nodes[id.0 as usize].kind {
                                        EditNodeKind::Source(cs) => Some(cs.outer.start),
                                        _ => None,
                                    });
                            child_tasks.push(Task::EmitSynthAt(
                                next_src.or(last_src_end).unwrap_or(inner_end),
                                run,
                            ));
                        }
                    }
                    stack.extend(child_tasks.into_iter().rev());
                }
            }
        }
        Ok(())
    }

    fn emit_start_tag_splices(&self, s: &SourceElem, out: &mut Vec<(usize, usize, Vec<u8>)>) {
        if let Some(ref ren) = s.renamed_tag {
            out.push((s.tag_name.start, s.tag_name.end, ren.as_bytes().to_vec()));
        }
        for (i, attr) in s.attrs.iter().enumerate() {
            match s.attr_edits.get(i) {
                None | Some(ExistingAttrEdit::Unchanged) => {}
                Some(ExistingAttrEdit::Removed) => {
                    let next_live = ((i + 1)..s.attrs.len())
                        .find(|&j| !matches!(s.attr_edits[j], ExistingAttrEdit::Removed));
                    let needs_sep = next_live.is_some_and(|j| {
                        s.attrs[j].ws_start == s.attrs[j].name.start
                            && attr.ws_start > 0
                            && !is_html_ws(self.src[attr.ws_start - 1])
                    });
                    out.push((
                        attr.ws_start,
                        attr.full.end,
                        if needs_sep { b" ".to_vec() } else { Vec::new() },
                    ));
                }
                Some(ExistingAttrEdit::Modified {
                    new_name,
                    new_value,
                }) => {
                    if let Some(nn) = new_name {
                        out.push((attr.name.start, attr.name.end, nn.as_bytes().to_vec()));
                    }
                    let Some(nv) = new_value else { continue };
                    let quoted = |prefix: &[u8]| {
                        let mut buf = Vec::with_capacity(nv.len() + prefix.len() + 2);
                        buf.extend_from_slice(prefix);
                        buf.push(b'"');
                        escape_html(nv, b'"', &mut buf);
                        buf.push(b'"');
                        buf
                    };
                    let (span, repl) = match attr.quote {
                        AttrQuote::Double | AttrQuote::Single => {
                            let q = if attr.quote == AttrQuote::Double {
                                b'"'
                            } else {
                                b'\''
                            };
                            let mut buf = Vec::with_capacity(nv.len());
                            escape_html(nv, q, &mut buf);
                            (attr.value_inner.unwrap(), buf)
                        }
                        AttrQuote::Unquoted => {
                            let r = if is_safe_unquoted_attr(nv) {
                                nv.as_bytes().to_vec()
                            } else {
                                quoted(b"")
                            };
                            (attr.value_raw.unwrap(), r)
                        }
                        AttrQuote::Boolean => match attr.eq_pos {
                            Some(eq) => (ByteSpan::new(eq + 1, attr.full.end), quoted(b"")),
                            None if !nv.is_empty() => {
                                (ByteSpan::new(attr.name.end, attr.name.end), quoted(b"="))
                            }
                            None => continue,
                        },
                    };
                    out.push((span.start, span.end, repl));
                }
            }
        }
        if !s.added_attrs.is_empty() {
            let mut buf = Vec::new();
            for (k, v) in &s.added_attrs {
                write_attr_kv(k, v, &mut buf);
            }
            out.push((s.attr_insert_pos, s.attr_insert_pos, buf));
        }
    }
}

fn spec_raw_bytes(
    ns: Namespace,
    atom: TagAtom,
    lower: &str,
    is_raw: bool,
    content: &str,
) -> Result<Vec<u8>, HtmlEditError> {
    if !is_raw {
        return format_text_for_context(ns, atom, lower, content);
    }
    if is_rawtext_tag(ns, atom) || is_rcdata_tag(ns, atom) {
        validate_rawtext_content(lower, content)?;
    }
    Ok(content.as_bytes().to_vec())
}

fn render_child_spec_bytes(
    parent_ns: Namespace,
    parent_atom: TagAtom,
    parent_lower: &str,
    spec: &HtmlChildSpec,
) -> Result<Vec<u8>, HtmlEditError> {
    match spec {
        HtmlChildSpec::Element { tag, attrs, text } => {
            let prep = prepare_elem_spec(parent_ns, tag, attrs, text.as_deref())?;
            let mut out = Vec::with_capacity(tag.len() * 2 + 16);
            write_open_tag(tag, attrs, &mut out);
            if !prep.is_void {
                if let Some(tb) = prep.text_bytes {
                    out.extend_from_slice(&tb);
                }
                out.extend_from_slice(b"</");
                out.extend_from_slice(tag.as_bytes());
                out.push(b'>');
            }
            Ok(out)
        }
        HtmlChildSpec::Text(s) => spec_raw_bytes(parent_ns, parent_atom, parent_lower, false, s),
        HtmlChildSpec::RawHtml(s) => spec_raw_bytes(parent_ns, parent_atom, parent_lower, true, s),
    }
}

fn attr_name_matches(ns: Namespace, existing: &[u8], query: &[u8]) -> bool {
    if existing.eq_ignore_ascii_case(query) {
        return true;
    }
    if ns == Namespace::Html {
        return false;
    }
    let e_low: Vec<u8> = existing.iter().map(u8::to_ascii_lowercase).collect();
    let q_low: Vec<u8> = query.iter().map(u8::to_ascii_lowercase).collect();
    let adj = |low: &[u8]| match ns {
        Namespace::Svg => {
            adjust_svg_attr_name(low).or_else(|| adjust_foreign_attr(low).map(|(n, _)| n))
        }
        Namespace::MathMl => {
            adjust_mathml_attr_name(low).or_else(|| adjust_foreign_attr(low).map(|(n, _)| n))
        }
        Namespace::Html => None,
    };
    adj(&e_low).is_some_and(|a| a.as_bytes() == query)
        || adj(&q_low).is_some_and(|a| a.as_bytes() == existing)
}

fn normalize_and_apply_splices(
    src: &[u8],
    mut raw: Vec<(usize, usize, Vec<u8>)>,
) -> Result<(Vec<u8>, Vec<HtmlSplice>), HtmlEditError> {
    if raw.is_empty() {
        return Ok((src.to_vec(), Vec::new()));
    }
    crate::model::sort_by_cold(&mut raw, &mut |a, b| (a.0, a.1).cmp(&(b.0, b.1)));

    let mut merged: Vec<(usize, usize, Vec<u8>)> = Vec::with_capacity(raw.len());
    for (start, end, repl) in raw {
        if start > end || end > src.len() {
            return Err(HtmlEditError::InvalidTarget);
        }
        if let Some(last) = merged.last_mut() {
            if start < last.1 {
                return Err(HtmlEditError::InvalidTarget);
            }
            if start == last.1 {
                last.1 = end;
                last.2.extend_from_slice(&repl);
                continue;
            }
        }
        merged.push((start, end, repl));
    }

    let is_cont = |b: Option<&u8>| b.is_some_and(|&x| (x & 0xC0) == 0x80);
    let mut splices = Vec::with_capacity(merged.len());
    for (mut start, mut end, mut repl) in merged {
        if let Some(orig) = src.get(start..end) {
            let mut pfx = orig.iter().zip(&repl).take_while(|(a, b)| a == b).count();
            while pfx > 0 && (is_cont(orig.get(pfx)) || is_cont(repl.get(pfx))) {
                pfx -= 1;
            }
            start += pfx;
            repl.drain(..pfx);

            let orig = &src[start..end];
            let mut sfx = orig
                .iter()
                .rev()
                .zip(repl.iter().rev())
                .take_while(|(a, b)| a == b)
                .count();
            while sfx > 0
                && (is_cont(orig.get(orig.len() - sfx)) || is_cont(repl.get(repl.len() - sfx)))
            {
                sfx -= 1;
            }
            end -= sfx;
            repl.truncate(repl.len() - sfx);
        }
        if start != end || !repl.is_empty() {
            splices.push(HtmlSplice {
                start,
                end,
                replacement: repl,
            });
        }
    }

    let bytes = apply_splices(src, &splices);
    Ok((bytes, splices))
}

fn apply_splices(src: &[u8], splices: &[HtmlSplice]) -> Vec<u8> {
    let final_len = splices.iter().fold(src.len(), |acc, sp| {
        acc.saturating_sub(sp.end - sp.start) + sp.replacement.len()
    });
    let mut out = Vec::with_capacity(final_len);
    let mut cursor = 0usize;
    for sp in splices {
        out.extend_from_slice(&src[cursor..sp.start]);
        out.extend_from_slice(&sp.replacement);
        cursor = sp.end;
    }
    out.extend_from_slice(&src[cursor..]);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lossless_href_update_preserves_unclosed_li_comments_quotes_and_script_verbatim() {
        let html = concat!(
            "<!DOCTYPE html>\r\n",
            "<HTML lang=\"en\">\r\n",
            "<body>\r\n",
            "  <!-- keep me verbatim -->\r\n",
            "  <ul>\r\n",
            "    <li>one\r\n",
            "    <li>two\r\n",
            "  </ul>\r\n",
            "  <a class=\"ad\"  href='/old'>Buy &amp; Save</a>\r\n",
            "  <script>if (a < b) { const s = \"<a href='/fake'>\"; }</script>\r\n",
            "</body>\r\n",
            "</HTML>\r\n",
        );

        let mut ed = HtmlEditor::parse(html.as_bytes()).expect("parse");
        let links = ed.find_elements_by_tag("a");
        assert_eq!(links.len(), 1, "must not parse <a> inside <script>");
        let a = links[0];
        assert_eq!(ed.get_attribute(a, "href").as_deref(), Some("/old"));
        assert_eq!(ed.get_attribute(a, "class").as_deref(), Some("ad"));

        ed.set_attribute(a, "href", "/sale").expect("set href");
        let res = ed.commit_verified().expect("commit verified");
        let out = core::str::from_utf8(&res.bytes).unwrap();

        let expected = html.replace("href='/old'", "href='/sale'");
        assert_eq!(out, expected);
        // Only the 3-byte diff "old" -> "sale" should be spliced!
        assert_eq!(res.splices.len(), 1);
        assert_eq!(res.splices[0].replacement, b"sale");
        assert_eq!(
            &html.as_bytes()[res.splices[0].start..res.splices[0].end],
            b"old"
        );
    }

    #[test]
    fn add_update_and_remove_attributes_preserve_spacing_and_quotes() {
        let html = r#"<div  id="box"  data-x='1'  disabled><img src="a.png" /></div>"#;
        let mut ed = HtmlEditor::parse(html.as_bytes()).expect("parse");
        let div = ed.find_elements_by_tag("div")[0];
        let img = ed.find_elements_by_tag("img")[0];

        // Update single-quoted attr with special chars (& and ')
        ed.set_attribute(div, "data-x", "a&b'c\"d").unwrap();
        // Remove middle-ish attr cleanly
        ed.remove_attribute(div, "id").unwrap();
        // Add new attr before `>`
        ed.set_attribute(div, "title", r#"hi "there" & all"#)
            .unwrap();
        // Add attr on void element before ` />`
        ed.set_attribute(img, "alt", "logo").unwrap();

        let res = ed.commit_verified().unwrap();
        let out = core::str::from_utf8(&res.bytes).unwrap();
        assert_eq!(
            out,
            r#"<div  data-x='a&amp;b&#39;c"d'  disabled title="hi &quot;there&quot; &amp; all"><img src="a.png" alt="logo" /></div>"#
        );
    }

    #[test]
    fn remove_attribute_between_glued_attributes_inserts_separator() {
        let html = r#"<a class="x"href="/old">go</a>"#;
        let mut ed = HtmlEditor::parse(html.as_bytes()).unwrap();
        let a = ed.find_elements_by_tag("a")[0];
        ed.remove_attribute(a, "class").unwrap();
        let out = String::from_utf8(ed.commit_bytes().unwrap()).unwrap();
        assert_eq!(out, r#"<a href="/old">go</a>"#);
    }

    #[test]
    fn set_text_escapes_normal_elements_and_guards_rawtext_script_style() {
        let html =
            "<p>old</p><script>var x = 1;</script><style>.a{color:red}</style><title>t</title>";
        let mut ed = HtmlEditor::parse(html.as_bytes()).unwrap();
        let p = ed.find_elements_by_tag("p")[0];
        let script = ed.find_elements_by_tag("script")[0];
        let style = ed.find_elements_by_tag("style")[0];
        let title = ed.find_elements_by_tag("title")[0];

        // Unsafe rawtext breakout must be refused!
        assert_eq!(
            ed.set_text(script, "alert(1)</script><img onerror=1>"),
            Err(HtmlEditError::UnsafeRawText)
        );
        assert_eq!(
            ed.set_text(script, "<!-- <script>"),
            Err(HtmlEditError::UnsafeRawText)
        );
        assert_eq!(
            ed.set_text(style, "body{} </STYLE>"),
            Err(HtmlEditError::UnsafeRawText)
        );

        // Valid rawtext with `<` and `&` stays unescaped in script/style, escaped in p/title
        ed.set_text(p, "1 < 2 & 3 > 0").unwrap();
        ed.set_text(script, "if (a < b && c > d) {}").unwrap();
        ed.set_text(style, "a > b { content: '&'; }").unwrap();
        ed.set_text(title, "A & B <title>").unwrap();

        let out = String::from_utf8(ed.commit_verified().unwrap().bytes).unwrap();
        assert_eq!(
            out,
            "<p>1 &lt; 2 &amp; 3 &gt; 0</p><script>if (a < b && c > d) {}</script><style>a > b { content: '&'; }</style><title>A &amp; B &lt;title&gt;</title>"
        );
    }

    #[test]
    fn remove_element_leaves_unclosed_sibling_li_and_p_untouched() {
        let html = "<ul><li>one<li>two<li>three</ul><p>alpha<p>beta";
        let mut ed = HtmlEditor::parse(html.as_bytes()).unwrap();
        let lis = ed.find_elements_by_tag("li");
        assert_eq!(lis.len(), 3);
        let ps = ed.find_elements_by_tag("p");
        assert_eq!(ps.len(), 2);

        ed.remove_element(lis[1]).unwrap();
        ed.set_text(ps[0], "ALPHA").unwrap();
        let out = String::from_utf8(ed.commit_verified().unwrap().bytes).unwrap();
        assert_eq!(out, "<ul><li>one<li>three</ul><p>ALPHA<p>beta");
    }

    #[test]
    fn insert_child_replace_element_and_multi_edit_ordering() {
        let html = "<div><p>first</p><!-- c --><p>second</p></div>";
        let mut ed = HtmlEditor::parse(html.as_bytes()).unwrap();
        let div = ed.find_elements_by_tag("div")[0];
        let ps = ed.find_elements_by_tag("p");

        let inserted = ed
            .insert_child(
                div,
                HtmlInsertPos::Last,
                HtmlChildSpec::Element {
                    tag: String::from("span"),
                    attrs: vec![(String::from("class"), String::from("end"))],
                    text: Some(String::from("3 < 4")),
                },
            )
            .unwrap();
        // Mutating the newly inserted synthetic child before commit works too!
        ed.set_attribute(inserted, "id", "s1").unwrap();

        ed.replace_element(
            ps[0],
            HtmlChildSpec::Element {
                tag: String::from("h1"),
                attrs: Vec::new(),
                text: Some(String::from("Title")),
            },
        )
        .unwrap();

        let out = String::from_utf8(ed.commit_verified().unwrap().bytes).unwrap();
        assert_eq!(
            out,
            r#"<div><h1>Title</h1><!-- c --><p>second</p><span class="end" id="s1">3 &lt; 4</span></div>"#
        );
    }

    #[test]
    fn void_element_rejects_set_text_and_insert_child() {
        let html = r#"<div><img src="x.png"><br></div>"#;
        let mut ed = HtmlEditor::parse(html.as_bytes()).unwrap();
        let img = ed.find_elements_by_tag("img")[0];
        assert_eq!(ed.set_text(img, "nope"), Err(HtmlEditError::VoidElement));
        assert_eq!(
            ed.insert_child(
                img,
                HtmlInsertPos::Last,
                HtmlChildSpec::Text(String::from("x"))
            ),
            Err(HtmlEditError::VoidElement)
        );
    }

    #[test]
    fn foreign_svg_self_closing_and_cdata_preserved() {
        let html = r#"<div><svg viewBox="0 0 10 10"><rect width="5"/><script><![CDATA[if (a < b) {}]]></script></svg></div>"#;
        let mut ed = HtmlEditor::parse(html.as_bytes()).unwrap();
        let svg = ed.find_elements_by_tag("svg")[0];
        let rect = ed.find_elements_by_tag("rect")[0];
        assert_eq!(ed.namespace(svg), Some(Namespace::Svg));
        assert_eq!(ed.namespace(rect), Some(Namespace::Svg));
        assert_eq!(
            ed.get_attribute(svg, "viewBox").as_deref(),
            Some("0 0 10 10")
        );

        ed.set_attribute(rect, "fill", "red").unwrap();
        ed.set_text(rect, "ok").unwrap();
        let out = String::from_utf8(ed.commit_verified().unwrap().bytes).unwrap();
        assert_eq!(
            out,
            r#"<div><svg viewBox="0 0 10 10"><rect width="5" fill="red">ok</rect><script><![CDATA[if (a < b) {}]]></script></svg></div>"#
        );
    }

    #[test]
    fn malformed_and_unclosed_tags_handled_gracefully() {
        let html = "<div><span>unclosed<i>nested</div><p>after</span>stray";
        let mut ed = HtmlEditor::parse(html.as_bytes()).unwrap();
        let i_node = ed.find_elements_by_tag("i")[0];
        let p_node = ed.find_elements_by_tag("p")[0];
        ed.set_text(i_node, "fixed").unwrap();
        ed.set_attribute(p_node, "class", "ok").unwrap();
        let out = String::from_utf8(ed.commit_verified().unwrap().bytes).unwrap();
        assert_eq!(
            out,
            r#"<div><span>unclosed<i>fixed</div><p class="ok">after</span>stray"#
        );
    }

    #[test]
    fn rename_element_and_attribute_preserves_formatting() {
        let html = r#"<DIV  data-old = 'val' >hello</DIV>"#;
        let mut ed = HtmlEditor::parse(html.as_bytes()).unwrap();
        let div = ed.find_elements_by_tag("div")[0];
        ed.rename_attribute(div, "data-old", "data-new").unwrap();
        ed.rename_element(div, "section").unwrap();
        let out = String::from_utf8(ed.commit_verified().unwrap().bytes).unwrap();
        assert_eq!(out, r#"<section  data-new = 'val' >hello</section>"#);
    }

    #[test]
    fn reorder_children_preserves_live_raw_bytes_sibling() {
        let html = b"<ul><li>a</li><li>b</li></ul>";
        let mut ed = HtmlEditor::parse(html).unwrap();
        let ul = ed.find_elements_by_tag("ul")[0];
        let _ = ed
            .insert_child(
                ul,
                HtmlInsertPos::At(1),
                HtmlChildSpec::RawHtml(String::from("<!--mid-->")),
            )
            .unwrap();
        ed.reorder_children(ul, &[1, 0]).unwrap();
        let out = String::from_utf8(ed.commit_verified().unwrap().bytes).unwrap();
        assert_eq!(out, "<ul><li>b</li><!--mid--><li>a</li></ul>");
        assert_eq!(ed.children(ul).len(), 2);
    }

    #[test]
    fn rename_element_void_guard_and_rawtext_rcdata_breakout_protection() {
        // 1. Reject void <-> non-void renames on Source nodes.
        let mut ed = HtmlEditor::parse(b"<div>hi</div><br>").unwrap();
        let div = ed.find_elements_by_tag("div")[0];
        let br = ed.find_elements_by_tag("br")[0];
        assert_eq!(
            ed.rename_element(div, "br"),
            Err(HtmlEditError::InvalidTarget)
        );
        assert_eq!(
            ed.rename_element(br, "span"),
            Err(HtmlEditError::InvalidTarget)
        );

        // 2. Reject renaming an element to script/title when its inner content breaks out.
        let mut ed2 =
            HtmlEditor::parse(b"<div>x</script><img onerror=1></div><p>a</title>b</p>").unwrap();
        let d2 = ed2.find_elements_by_tag("div")[0];
        let p2 = ed2.find_elements_by_tag("p")[0];
        assert_eq!(
            ed2.rename_element(d2, "script"),
            Err(HtmlEditError::UnsafeRawText)
        );
        assert_eq!(
            ed2.rename_element(p2, "title"),
            Err(HtmlEditError::UnsafeRawText)
        );

        // Safe rename to rawtext/RCDATA succeeds.
        let mut ed_ok = HtmlEditor::parse(b"<div>var x = 1;</div>").unwrap();
        let d_ok = ed_ok.find_elements_by_tag("div")[0];
        ed_ok.rename_element(d_ok, "script").unwrap();
        assert_eq!(
            String::from_utf8(ed_ok.commit_verified().unwrap().bytes).unwrap(),
            "<script>var x = 1;</script>"
        );

        // 3. Reject RawHtml RCDATA breakout directly in spec_raw_bytes.
        let mut ed3 = HtmlEditor::parse(b"<title>ok</title><textarea>hi</textarea>").unwrap();
        let title = ed3.find_elements_by_tag("title")[0];
        let ta = ed3.find_elements_by_tag("textarea")[0];
        assert_eq!(
            ed3.insert_child(
                title,
                HtmlInsertPos::Last,
                HtmlChildSpec::RawHtml(String::from("</title><script>1</script>")),
            ),
            Err(HtmlEditError::UnsafeRawText)
        );
        assert_eq!(
            ed3.insert_child(
                ta,
                HtmlInsertPos::Last,
                HtmlChildSpec::RawHtml(String::from("</textarea><img src=x>")),
            ),
            Err(HtmlEditError::UnsafeRawText)
        );

        // 4. Split-child concatenation breakout inside <script> and <title> caught on commit().
        let mut ed4 = HtmlEditor::parse(b"<script></script>").unwrap();
        let sc = ed4.find_elements_by_tag("script")[0];
        ed4.insert_child(
            sc,
            HtmlInsertPos::Last,
            HtmlChildSpec::Text(String::from("</scr")),
        )
        .unwrap();
        ed4.insert_child(
            sc,
            HtmlInsertPos::Last,
            HtmlChildSpec::Text(String::from("ipt><img onerror=1>")),
        )
        .unwrap();
        assert_eq!(ed4.commit(), Err(HtmlEditError::UnsafeRawText));

        let mut ed5 = HtmlEditor::parse(b"<title></title>").unwrap();
        let ti = ed5.find_elements_by_tag("title")[0];
        ed5.insert_child(
            ti,
            HtmlInsertPos::Last,
            HtmlChildSpec::RawHtml(String::from("</tit")),
        )
        .unwrap();
        ed5.insert_child(
            ti,
            HtmlInsertPos::Last,
            HtmlChildSpec::RawHtml(String::from("le><b>x</b>")),
        )
        .unwrap();
        assert_eq!(ed5.commit(), Err(HtmlEditError::UnsafeRawText));
    }
}
