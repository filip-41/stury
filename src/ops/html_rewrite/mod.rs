//! Constant-RAM streaming token-level HTML5 rewriter (`lol_html`-style) with CSS4 selector
//! matching powered by [`crate::lang::css`] and byte-exact preservation of untouched regions
//! (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

mod selector;
mod tokens;

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::formats::html::atoms::{
    Namespace, TagAtom, adjust_svg_tag_name, html_start_ns, is_font_breakout_attr,
    is_html_integration_encoding, is_mathml_text_integration_point, is_special_foreign,
    is_svg_html_integration, meta,
};
use crate::formats::html::tokenizer::{is_script_delim_tag, is_tag_delimiter};
use crate::formats::html::write::{
    is_valid_html_attr_name, is_valid_html_tag_name, write_html_escaped, write_html_escaped_all,
};
use crate::host::{ByteWrite, IoError};

use selector::{
    AttrsRef, ElementView, StreamingSelectorList, TagFilter, compile_streaming_selector, find_attr,
};
use tokens::{
    AttrSpan, TagScanState, parse_raw_end_tag_name, parse_raw_start_attrs,
    parse_raw_start_tag_name, scan_delim_inc, scan_gt_inc, step_tag_scan,
};

/// Default maximum open-element nesting depth tracked by [`HtmlRewriter`].
const DEFAULT_REWRITER_MAX_DEPTH: usize = 512;

/// Default maximum unclosed-token carry buffer size (`1 MiB`) for [`HtmlRewriter`].
const DEFAULT_REWRITER_MAX_BUFFER_BYTES: usize = 1024 * 1024;

/// Content insertion mode for [`RewriterElement`] mutation methods.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContentType {
    /// Insert bytes as raw HTML markup without escaping.
    Html,
    /// Escape `&`, `<`, and `>` so the inserted string renders as literal text.
    Text,
}

/// Error returned by [`HtmlRewriter`].
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum RewriterError {
    /// Invalid or non-streamable CSS selector in a handler registration.
    InvalidSelector(String),
    /// Element nesting exceeded [`RewriterConfig::max_depth`].
    DepthExceeded,
    /// An unclosed tag/comment/DOCTYPE exceeded [`RewriterConfig::max_buffer_bytes`].
    BufferExceeded,
    /// Output sink I/O error.
    Io(IoError),
    /// A user element callback returned an error message.
    Handler(String),
    /// Rewriter already finished via [`HtmlRewriter::end`].
    AlreadyEnded,
}

impl fmt::Display for RewriterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidSelector(msg) => write!(f, "invalid rewriter selector: {msg}"),
            Self::DepthExceeded => f.write_str("HTML rewriter nesting depth limit exceeded"),
            Self::BufferExceeded => f.write_str("HTML rewriter token buffer limit exceeded"),
            Self::Io(e) => write!(f, "HTML rewriter I/O error: {e}"),
            Self::Handler(msg) => write!(f, "HTML rewriter handler error: {msg}"),
            Self::AlreadyEnded => f.write_str("HTML rewriter already ended"),
        }
    }
}

impl core::error::Error for RewriterError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<IoError> for RewriterError {
    #[inline]
    fn from(err: IoError) -> Self {
        Self::Io(err)
    }
}

/// Element callback type invoked whenever a start tag matches a registered selector.
pub type ElementHandler<'h> =
    Box<dyn FnMut(&mut RewriterElement) -> Result<(), RewriterError> + Send + 'h>;

/// Configuration for [`HtmlRewriter`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RewriterConfig {
    /// Maximum element stack depth (default `512`).
    pub max_depth: usize,
    /// Maximum buffered bytes for an incomplete streaming token (default `1 MiB`).
    pub max_buffer_bytes: usize,
}

impl Default for RewriterConfig {
    #[inline]
    fn default() -> Self {
        Self {
            max_depth: DEFAULT_REWRITER_MAX_DEPTH,
            max_buffer_bytes: DEFAULT_REWRITER_MAX_BUFFER_BYTES,
        }
    }
}

// ================================================================================================
// Element Handle & Mutation Buffer
// ================================================================================================

macro_rules! push_ins_methods {
    ($($(#[$doc:meta])* $name:ident),* $(,)?) => {$(
        $(#[$doc])*
        pub fn $name(&mut self, content: &str, kind: ContentType) {
            self.$name.push((String::from(content), kind));
        }
    )*};
}

type Insertion = (String, ContentType);

/// Mutable view of a matched HTML element inside an [`HtmlRewriter`] callback.
#[derive(Debug, Default)]
pub struct RewriterElement {
    tag_name: String,
    emit_tag_name: String,
    attrs: Vec<(String, String)>,
    attr_pool: Vec<(String, String)>,
    orig_attr_count: usize,
    raw_append_only: bool,
    is_void: bool,
    self_closing: bool,
    in_foreign: bool,
    dirty_tag: bool,
    tag_name_changed: bool,
    before: Vec<Insertion>,
    after: Vec<Insertion>,
    prepend: Vec<Insertion>,
    append: Vec<Insertion>,
    inner_override: Option<Insertion>,
    replace_override: Option<Insertion>,
    removed: bool,
    remove_keep_content: bool,
    invalid_mutation: Option<&'static str>,
}

#[inline]
fn push_str_maybe_lower(dst: &mut String, src: &str, preserve_case: bool) {
    dst.clear();
    if preserve_case || !src.bytes().any(|b| b.is_ascii_uppercase()) {
        dst.push_str(src);
    } else {
        dst.reserve(src.len());
        for b in src.bytes() {
            dst.push(b.to_ascii_lowercase() as char);
        }
    }
}

#[inline]
fn push_bytes_maybe_lower(dst: &mut String, src: &[u8], preserve_case: bool, has_upper: bool) {
    dst.clear();
    let s = core::str::from_utf8(src).expect("pre-validated utf8 attr name");
    if preserve_case || !has_upper {
        dst.push_str(s);
    } else {
        dst.reserve(src.len());
        for &b in src {
            dst.push(b.to_ascii_lowercase() as char);
        }
    }
}

const MAX_ATTR_POOL_LEN: usize = 32;
const MAX_ATTR_POOL_STR_CAP: usize = 256;

#[inline]
fn frame_attr_bytes(attrs: &[(String, String)]) -> usize {
    attrs.iter().fold(0usize, |acc, (k, v)| {
        acc.saturating_add(k.len()).saturating_add(v.len())
    })
}

impl RewriterElement {
    fn recycle_attr_pair(&mut self, mut pair: (String, String)) {
        if self.attr_pool.len() < MAX_ATTR_POOL_LEN
            && pair.0.capacity() <= MAX_ATTR_POOL_STR_CAP
            && pair.1.capacity() <= MAX_ATTR_POOL_STR_CAP
        {
            pair.0.clear();
            pair.1.clear();
            self.attr_pool.push(pair);
        }
    }

    fn reset_for_reuse(&mut self, is_void: bool, self_closing: bool, in_foreign: bool) {
        let attrs = core::mem::take(&mut self.attrs);
        for pair in attrs {
            self.recycle_attr_pair(pair);
        }
        self.tag_name.clear();
        self.emit_tag_name.clear();
        self.orig_attr_count = 0;
        self.raw_append_only = false;
        self.is_void = is_void;
        self.self_closing = self_closing;
        self.in_foreign = in_foreign;
        self.dirty_tag = false;
        self.tag_name_changed = false;
        self.before.clear();
        self.after.clear();
        self.prepend.clear();
        self.append.clear();
        self.inner_override = None;
        self.replace_override = None;
        self.removed = false;
        self.remove_keep_content = false;
        self.invalid_mutation = None;
    }

    crate::model::ref_getters! {
        /// Returns the element's current lowercased tag name.
        fn tag_name -> &str = |s| &s.tag_name;
        /// Returns `true` if this element is an HTML5 void or obsolete void-serialized element.
        fn is_void -> bool = |s| s.is_void;
        /// Returns `true` if the start tag ended with `/>`.
        fn is_self_closing -> bool = |s| s.self_closing;
        /// Returns all current `(name, value)` attribute pairs.
        fn attributes -> &[(String, String)] = |s| &s.attrs;
    }

    /// Renames this element's start and matching end tags.
    pub fn set_tag_name(&mut self, name: &str) {
        if !is_valid_html_tag_name(name.as_bytes()) {
            self.invalid_mutation = Some("invalid HTML tag name in rewriter");
            return;
        }
        self.tag_name.clear();
        self.tag_name.push_str(name);
        self.emit_tag_name.clear();
        self.dirty_tag = true;
        self.tag_name_changed = true;
        self.raw_append_only = false;
    }

    /// Returns the decoded value of attribute `name` (ASCII case-insensitive), if present.
    #[must_use]
    pub fn get_attribute(&self, name: &str) -> Option<&str> {
        find_attr(&self.attrs, name)
    }

    /// Returns `true` if attribute `name` (ASCII case-insensitive) is present.
    #[must_use]
    pub fn has_attribute(&self, name: &str) -> bool {
        self.get_attribute(name).is_some()
    }

    /// Sets attribute `name` to `value`, preserving camelCase inside foreign SVG/MathML elements.
    pub fn set_attribute(&mut self, name: &str, value: &str) {
        if !is_valid_html_attr_name(name.as_bytes()) {
            self.invalid_mutation = Some("invalid HTML attribute name in rewriter");
            return;
        }
        self.dirty_tag = true;
        if let Some((k, v)) = self
            .attrs
            .iter_mut()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
        {
            self.raw_append_only = false;
            if self.in_foreign {
                k.clear();
                k.push_str(name);
            }
            v.clear();
            v.push_str(value);
        } else {
            let mut pair = self.attr_pool.pop().unwrap_or_default();
            push_str_maybe_lower(&mut pair.0, name, self.in_foreign);
            pair.1.clear();
            pair.1.push_str(value);
            self.attrs.push(pair);
        }
    }

    /// Removes attribute `name` (ASCII case-insensitive) if present.
    pub fn remove_attribute(&mut self, name: &str) {
        let mut i = 0;
        let mut removed = false;
        while i < self.attrs.len() {
            if self.attrs[i].0.eq_ignore_ascii_case(name) {
                let pair = self.attrs.remove(i);
                self.recycle_attr_pair(pair);
                removed = true;
            } else {
                i += 1;
            }
        }
        if removed {
            self.dirty_tag = true;
            self.raw_append_only = false;
        }
    }

    push_ins_methods!(
        /// Inserts `content` immediately before the element's start tag.
        before,
        /// Inserts `content` immediately after the element's end tag (or after a void start tag).
        after,
        /// Inserts `content` immediately after the element's start tag (before existing children).
        prepend,
        /// Inserts `content` immediately before the element's closing tag (after existing children).
        append,
    );

    /// Replaces the element's inner children with `content`, preserving its start and end tags.
    pub fn set_inner_content(&mut self, content: &str, kind: ContentType) {
        self.inner_override = Some((String::from(content), kind));
    }

    /// Replaces the entire element (start tag, children, and end tag) with `content`.
    pub fn replace(&mut self, content: &str, kind: ContentType) {
        self.replace_override = Some((String::from(content), kind));
        self.removed = true;
        self.remove_keep_content = false;
    }

    /// Removes the entire element and all of its descendant content.
    pub fn remove(&mut self) {
        self.removed = true;
        self.remove_keep_content = false;
        self.replace_override = None;
    }

    /// Removes the element's start and end tags while preserving its inner content verbatim.
    pub fn remove_and_keep_content(&mut self) {
        self.removed = true;
        self.remove_keep_content = true;
        self.replace_override = None;
    }
}

// ================================================================================================
// Streaming Rewriter State Machine
// ================================================================================================

struct RegisteredHandler<'h> {
    tag_filter: TagFilter,
    selector: StreamingSelectorList,
    handler: ElementHandler<'h>,
}

#[derive(Default)]
pub(super) struct OpenFrame {
    pub(super) atom: TagAtom,
    pub(super) custom_tag: Option<Box<str>>,
    pub(super) attrs: Vec<(String, String)>,
    pub(super) ns: Namespace,
    html_integration: bool,
    pub(super) child_index: u32,
    child_elem_count: u32,
    saw_legend: bool,
    pub(super) is_first_legend: bool,
    renamed_tag: Option<Box<str>>,
    append: Vec<Insertion>,
    after: Vec<Insertion>,
    suppress_inner: bool,
    suppress_end_tag: bool,
}

impl OpenFrame {
    #[inline(always)]
    pub(super) fn tag_lower_bytes(&self) -> &[u8] {
        if self.atom != TagAtom::Other {
            self.atom.as_bytes()
        } else {
            self.custom_tag.as_deref().map_or(b"", str::as_bytes)
        }
    }

    #[inline(always)]
    fn matches_tag(&self, atom: TagAtom, custom_lower: &[u8]) -> bool {
        if atom != TagAtom::Other {
            self.atom == atom
        } else {
            self.atom == TagAtom::Other && self.tag_lower_bytes() == custom_lower
        }
    }
}

#[inline(always)]
const fn auto_close_slot(atom: TagAtom) -> Option<usize> {
    use TagAtom::*;
    match atom {
        P => Some(0),
        Caption => Some(1),
        Li => Some(2),
        Dt | Dd => Some(3),
        Option => Some(4),
        Optgroup => Some(5),
        Select => Some(6),
        Td | Th => Some(7),
        Tr => Some(8),
        Thead | Tbody | Tfoot => Some(9),
        _ => None,
    }
}

#[inline(always)]
fn tag_atom_from_raw(raw: &[u8], has_upper: bool) -> TagAtom {
    if raw.len() > 20 {
        TagAtom::Other
    } else if !has_upper {
        TagAtom::from_lower(raw)
    } else {
        TagAtom::from_ascii_ci(raw)
    }
}

fn fill_lower_lossy(dst: &mut String, raw: &[u8], has_upper: bool) {
    dst.clear();
    if !has_upper && let Ok(s) = core::str::from_utf8(raw) {
        dst.push_str(s);
        return;
    }
    let lossy = String::from_utf8_lossy(raw);
    dst.reserve(lossy.len());
    for ch in lossy.chars() {
        dst.push(ch.to_ascii_lowercase());
    }
}

/// Tracks a contiguous untouched span inside the active `process_buffer` slice so adjacent
/// unmodified tokens coalesce into a single `sink.write_all` call.
struct RawFlush<'a> {
    buf: &'a [u8],
    from: usize,
    cur: usize,
    enabled: bool,
    active: bool,
}

impl<'a> RawFlush<'a> {
    #[inline(always)]
    const fn disabled() -> Self {
        Self {
            buf: b"",
            from: 0,
            cur: 0,
            enabled: false,
            active: false,
        }
    }

    #[inline(always)]
    const fn new(buf: &'a [u8], active: bool) -> Self {
        Self {
            buf,
            from: 0,
            cur: 0,
            enabled: true,
            active,
        }
    }

    #[inline]
    fn flush_to_cur(&mut self, sink: &mut impl ByteWrite) -> Result<(), RewriterError> {
        if self.active && self.from < self.cur {
            sink.write_all(&self.buf[self.from..self.cur])?;
        }
        self.from = self.cur;
        Ok(())
    }

    #[inline(always)]
    fn reset_after(&mut self, next: usize, active: bool) {
        self.from = next;
        self.cur = next;
        self.active = self.enabled && active;
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RawScanMode {
    Data,
    Rawtext,
    ScriptData,
    Rcdata,
    Plaintext,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DelimKind {
    Gt,
    Comment,
    Cdata,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TagKind {
    Start,
    End,
    RawEnd,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PendingScan {
    None,
    Start,
    BangPrefix,
    Delim(DelimKind, usize),
    Tag {
        kind: TagKind,
        offset: usize,
        state: TagScanState,
    },
    RawPrefix,
}

/// Constant-RAM streaming token-level HTML rewriter.
pub struct HtmlRewriter<'h, W: ByteWrite> {
    config: RewriterConfig,
    scripting: bool,
    sink: W,
    handlers: Vec<RegisteredHandler<'h>>,
    global_tag_filter: TagFilter,
    needs_ancestor_attrs: bool,
    ancestor_attr_names: alloc::collections::BTreeSet<Box<str>>,
    ancestor_attr_bytes: usize,
    carry: Vec<u8>,
    pending: PendingScan,
    stack: Vec<OpenFrame>,
    open_autoclose: [u32; 10],
    open_noscript_html: u32,
    root_elem_count: u32,
    suppress_depth: usize,
    raw_mode: RawScanMode,
    raw_end_tag: &'static [u8],
    script_escaped: bool,
    script_double_escaped: bool,
    attr_spans: Vec<AttrSpan>,
    attr_dec: Vec<u8>,
    attr_tmp_dec: Vec<u8>,
    tag_lower_buf: String,
    tag_out: Vec<u8>,
    scratch_el: RewriterElement,
}

impl<'h, W: ByteWrite> HtmlRewriter<'h, W> {
    /// Creates a new [`HtmlRewriter`] writing rewritten HTML bytes to `sink`.
    ///
    /// Scripting is enabled by default so `<noscript>` is scanned as rawtext, matching browsers
    /// and preventing sanitizer/browser parser differentials.
    #[must_use]
    pub fn new(config: RewriterConfig, sink: W) -> Self {
        Self {
            config,
            scripting: true,
            sink,
            handlers: Vec::new(),
            global_tag_filter: TagFilter::default(),
            needs_ancestor_attrs: false,
            ancestor_attr_names: alloc::collections::BTreeSet::new(),
            ancestor_attr_bytes: 0,
            carry: Vec::new(),
            pending: PendingScan::None,
            stack: Vec::with_capacity(32),
            open_autoclose: [0; 10],
            open_noscript_html: 0,
            root_elem_count: 0,
            suppress_depth: 0,
            raw_mode: RawScanMode::Data,
            raw_end_tag: b"",
            script_escaped: false,
            script_double_escaped: false,
            attr_spans: Vec::new(),
            attr_dec: Vec::new(),
            attr_tmp_dec: Vec::new(),
            tag_lower_buf: String::new(),
            tag_out: Vec::new(),
            scratch_el: RewriterElement::default(),
        }
    }

    /// Configures whether `<noscript>` is parsed as rawtext (`true` by default, matching
    /// scripting-enabled browsers).
    #[must_use]
    pub fn with_scripting(mut self, enabled: bool) -> Self {
        self.scripting = enabled;
        self
    }

    /// Sets whether `<noscript>` is parsed as rawtext (`true` by default).
    pub fn set_scripting(&mut self, enabled: bool) -> &mut Self {
        self.scripting = enabled;
        self
    }

    /// Registers an element handler for a CSS4 selector.
    ///
    /// Supports type/universal selectors, `#id`, `.class`, all 7 attribute operators (`[a]`, `=`,
    /// `~=`, `|=`, `^=`, `$=`, `*=`) with `i`/`s` flags, descendant (` `) and child (`>`)
    /// combinators, `:root`, `:first-child`, `:nth-child(An+B)`, `:checked`, `:disabled`,
    /// `:enabled`, `:is()`, `:where()`, `:not()`, and comma-separated selector lists.
    pub fn on_element<F>(&mut self, selector: &str, handler: F) -> Result<&mut Self, RewriterError>
    where
        F: FnMut(&mut RewriterElement) -> Result<(), RewriterError> + Send + 'h,
    {
        let compiled = compile_streaming_selector(selector)?;
        let tag_filter = compiled.tag_filter();
        self.global_tag_filter.merge(tag_filter);
        self.needs_ancestor_attrs |= compiled.needs_ancestor_attrs();
        for name in compiled.ancestor_attr_names() {
            self.ancestor_attr_names.insert(name.clone());
        }
        self.handlers.push(RegisteredHandler {
            tag_filter,
            selector: compiled,
            handler: Box::new(handler),
        });
        Ok(self)
    }

    /// Feeds the next chunk of HTML bytes into the streaming rewriter.
    pub fn write(&mut self, mut chunk: &[u8]) -> Result<(), RewriterError> {
        if chunk.is_empty() {
            return Ok(());
        }
        while !self.carry.is_empty() && !chunk.is_empty() {
            let old_len = self.carry.len();
            let room = self
                .config
                .max_buffer_bytes
                .saturating_add(1)
                .saturating_sub(old_len);
            if room == 0 {
                return self.fail_buffer_exceeded();
            }
            let take = match self.pending {
                PendingScan::RawPrefix => chunk.len().min(32).min(room),
                _ => chunk.len().min(room),
            };
            self.carry
                .try_reserve(take)
                .map_err(|_| RewriterError::BufferExceeded)?;
            self.carry.extend_from_slice(&chunk[..take]);
            let Some(consumed) = self.step_pending_carry(false)? else {
                if self.carry.len() > self.config.max_buffer_bytes {
                    return self.fail_buffer_exceeded();
                }
                chunk = &chunk[take..];
                continue;
            };
            if consumed >= old_len {
                self.carry.clear();
                self.pending = PendingScan::None;
                chunk = &chunk[consumed - old_len..];
            } else {
                self.carry.drain(..consumed);
                chunk = &chunk[take..];
            }
        }
        if chunk.is_empty() {
            return Ok(());
        }
        let (consumed, pending) = self.process_buffer(chunk, false)?;
        let rem = chunk.len() - consumed;
        if rem > self.config.max_buffer_bytes {
            return Err(RewriterError::BufferExceeded);
        }
        if rem > 0 {
            self.carry
                .try_reserve(rem)
                .map_err(|_| RewriterError::BufferExceeded)?;
            self.carry.extend_from_slice(&chunk[consumed..]);
            self.pending = pending;
        }
        Ok(())
    }

    /// Flushes remaining buffered bytes and returns the underlying sink.
    pub fn end(mut self) -> Result<W, RewriterError> {
        if !self.carry.is_empty() {
            let consumed = self.step_pending_carry(true)?;
            let tail = core::mem::take(&mut self.carry);
            self.pending = PendingScan::None;
            match consumed {
                Some(c) if c < tail.len() => {
                    let (more, _) = self.process_buffer(&tail[c..], true)?;
                    self.emit_raw(&tail[c + more..])?;
                }
                Some(_) => {}
                None => self.emit_raw(&tail)?,
            }
        }
        while let Some(frame) = self.pop_frame() {
            self.finish_frame_unclosed(frame)?;
        }
        self.sink.flush()?;
        Ok(self.sink)
    }

    fn fail_buffer_exceeded(&mut self) -> Result<(), RewriterError> {
        self.carry.clear();
        self.pending = PendingScan::None;
        Err(RewriterError::BufferExceeded)
    }

    #[inline(always)]
    fn in_noscript_html(&self) -> bool {
        self.open_noscript_html > 0
    }

    fn step_pending_carry(&mut self, is_eof: bool) -> Result<Option<usize>, RewriterError> {
        let carry = core::mem::take(&mut self.carry);
        let res = self.resume_pending(&carry, 0, is_eof);
        self.carry = carry;
        res
    }

    fn pause_prefix(
        &mut self,
        buf: &[u8],
        pos: usize,
        limit: usize,
        is_eof: bool,
        pend: PendingScan,
    ) -> Result<Option<usize>, RewriterError> {
        if is_eof && limit == buf.len() {
            self.emit_raw(&buf[pos..limit])?;
            self.pending = PendingScan::None;
            return Ok(Some(limit));
        }
        self.pause_or_overflow(limit, buf.len(), pend)
    }

    fn pause_or_overflow(
        &mut self,
        limit: usize,
        buf_len: usize,
        next: PendingScan,
    ) -> Result<Option<usize>, RewriterError> {
        if limit < buf_len {
            Err(RewriterError::BufferExceeded)
        } else {
            self.pending = next;
            Ok(None)
        }
    }

    fn exit_raw_end_tag(&mut self, raw: &[u8]) -> Result<(), RewriterError> {
        self.raw_mode = RawScanMode::Data;
        (self.script_escaped, self.script_double_escaped) = (false, false);
        let mut flush = RawFlush::disabled();
        self.handle_end_tag(raw, &mut flush)
    }

    fn resume_pending(
        &mut self,
        buf: &[u8],
        pos: usize,
        is_eof: bool,
    ) -> Result<Option<usize>, RewriterError> {
        let mut flush = RawFlush::disabled();
        self.resume_pending_with_flush(buf, pos, is_eof, &mut flush)
    }

    fn resume_pending_with_flush(
        &mut self,
        buf: &[u8],
        pos: usize,
        is_eof: bool,
        flush: &mut RawFlush<'_>,
    ) -> Result<Option<usize>, RewriterError> {
        let limit = buf
            .len()
            .min(pos.saturating_add(self.config.max_buffer_bytes));
        let capped_eof = is_eof && limit == buf.len();
        match self.pending {
            PendingScan::None | PendingScan::Start | PendingScan::BangPrefix => {
                self.dispatch_one_data_token(buf, pos, is_eof, flush)
            }
            PendingScan::Delim(kind, rel) => {
                let mut off = pos + rel;
                let found = match kind {
                    DelimKind::Gt => scan_gt_inc(&buf[..limit], &mut off, capped_eof),
                    DelimKind::Comment => scan_delim_inc(
                        &buf[..limit],
                        &mut off,
                        b'-',
                        b"-->",
                        Some(b"--!>"),
                        capped_eof,
                    ),
                    DelimKind::Cdata => {
                        scan_delim_inc(&buf[..limit], &mut off, b']', b"]]>", None, capped_eof)
                    }
                };
                if let Some(end) = found {
                    if !flush.active {
                        self.emit_raw(&buf[pos..end])?;
                    }
                    self.pending = PendingScan::None;
                    Ok(Some(end))
                } else {
                    self.pause_or_overflow(limit, buf.len(), PendingScan::Delim(kind, off - pos))
                }
            }
            PendingScan::Tag {
                kind,
                offset,
                mut state,
            } => {
                let mut off = pos + offset;
                if let Some(end) = step_tag_scan(&buf[..limit], &mut off, &mut state) {
                    match kind {
                        TagKind::Start => self.handle_start_tag(&buf[pos..end], flush)?,
                        TagKind::End => self.handle_end_tag(&buf[pos..end], flush)?,
                        TagKind::RawEnd => {
                            flush.flush_to_cur(&mut self.sink)?;
                            self.exit_raw_end_tag(&buf[pos..end])?;
                            flush.reset_after(end, self.suppress_depth == 0);
                        }
                    }
                    self.pending = PendingScan::None;
                    Ok(Some(end))
                } else if capped_eof {
                    if kind == TagKind::RawEnd {
                        flush.flush_to_cur(&mut self.sink)?;
                        self.exit_raw_end_tag(&buf[pos..])?;
                        flush.reset_after(buf.len(), self.suppress_depth == 0);
                    } else if !flush.active {
                        self.emit_raw(&buf[pos..])?;
                    }
                    self.pending = PendingScan::None;
                    Ok(Some(buf.len()))
                } else {
                    self.pause_or_overflow(
                        limit,
                        buf.len(),
                        PendingScan::Tag {
                            kind,
                            offset: off - pos,
                            state,
                        },
                    )
                }
            }
            PendingScan::RawPrefix => {
                flush.flush_to_cur(&mut self.sink)?;
                let (next, pend) = self.step_raw_mode(buf, pos, is_eof)?;
                if let Some(n) = next {
                    flush.reset_after(n, self.suppress_depth == 0);
                }
                self.pending = pend;
                Ok(next)
            }
        }
    }

    #[inline]
    fn in_foreign(&self) -> bool {
        self.stack.last().is_some_and(|f| f.ns != Namespace::Html)
    }

    fn should_use_foreign_start(&self, atom: TagAtom) -> bool {
        let Some(top) = self.stack.last() else {
            return false;
        };
        top.ns != Namespace::Html
            && !top.html_integration
            && (!is_mathml_text_integration_point(top.ns, top.atom)
                || matches!(atom, TagAtom::Mglyph | TagAtom::Malignmark))
            && !(top.ns == Namespace::MathMl
                && top.atom == TagAtom::AnnotationXml
                && atom == TagAtom::Svg)
    }

    fn pop_to_html_or_integration(
        &mut self,
        flush: &mut RawFlush<'_>,
    ) -> Result<(), RewriterError> {
        while let Some(top) = self.stack.last() {
            if top.ns == Namespace::Html
                || top.html_integration
                || is_mathml_text_integration_point(top.ns, top.atom)
            {
                break;
            }
            let frame = self.pop_frame().expect("frame");
            self.finish_frame_unclosed_flush(frame, flush)?;
        }
        Ok(())
    }

    #[inline]
    fn emit_raw(&mut self, slice: &[u8]) -> Result<(), RewriterError> {
        if !slice.is_empty() && self.suppress_depth == 0 {
            self.sink.write_all(slice)?;
        }
        Ok(())
    }

    #[inline]
    fn finish_frame_unclosed_flush(
        &mut self,
        frame: OpenFrame,
        flush: &mut RawFlush<'_>,
    ) -> Result<(), RewriterError> {
        let will_emit =
            self.suppress_depth == 0 && (!frame.append.is_empty() || !frame.after.is_empty());
        if will_emit {
            flush.flush_to_cur(&mut self.sink)?;
        }
        let was_suppressed = self.suppress_depth > 0;
        self.finish_frame_unclosed(frame)?;
        if was_suppressed && self.suppress_depth == 0 {
            flush.reset_after(flush.cur, true);
        }
        Ok(())
    }

    fn finish_frame_unclosed(&mut self, frame: OpenFrame) -> Result<(), RewriterError> {
        if frame.suppress_inner {
            self.suppress_depth = self.suppress_depth.saturating_sub(1);
        }
        if self.suppress_depth == 0 {
            if !frame.append.is_empty() {
                write_insertions(&mut self.sink, &frame.append)?;
            }
            if !frame.after.is_empty() {
                write_insertions(&mut self.sink, &frame.after)?;
            }
        }
        Ok(())
    }

    fn enter_raw_if_needed(&mut self, atom: TagAtom) {
        self.raw_mode = match atom {
            TagAtom::Script => RawScanMode::ScriptData,
            TagAtom::Style
            | TagAtom::Xmp
            | TagAtom::Iframe
            | TagAtom::Noembed
            | TagAtom::Noframes => RawScanMode::Rawtext,
            TagAtom::Noscript if self.scripting => RawScanMode::Rawtext,
            TagAtom::Title | TagAtom::Textarea => RawScanMode::Rcdata,
            TagAtom::Plaintext => RawScanMode::Plaintext,
            _ => return,
        };
        self.raw_end_tag = atom.as_bytes();
        (self.script_escaped, self.script_double_escaped) = (false, false);
    }

    #[inline]
    fn pop_frame(&mut self) -> Option<OpenFrame> {
        let frame = self.stack.pop()?;
        self.ancestor_attr_bytes = self
            .ancestor_attr_bytes
            .saturating_sub(frame_attr_bytes(&frame.attrs));
        if frame.ns == Namespace::Html {
            if let Some(slot) = auto_close_slot(frame.atom) {
                self.open_autoclose[slot] -= 1;
            }
            if frame.atom == TagAtom::Noscript {
                self.open_noscript_html -= 1;
            }
        }
        Some(frame)
    }

    fn push_frame(&mut self, frame: OpenFrame) -> Result<(), RewriterError> {
        if self.stack.len() >= self.config.max_depth {
            return Err(RewriterError::DepthExceeded);
        }
        let added_attr_bytes = frame_attr_bytes(&frame.attrs);
        if self.ancestor_attr_bytes.saturating_add(added_attr_bytes) > self.config.max_buffer_bytes
        {
            return Err(RewriterError::BufferExceeded);
        }
        self.ancestor_attr_bytes += added_attr_bytes;
        let (atom, is_html) = (frame.atom, frame.ns == Namespace::Html);
        if frame.suppress_inner {
            self.suppress_depth += 1;
        }
        if is_html {
            if let Some(slot) = auto_close_slot(atom) {
                self.open_autoclose[slot] += 1;
            }
            if atom == TagAtom::Noscript {
                self.open_noscript_html += 1;
            }
        }
        self.stack.push(frame);
        if is_html {
            self.enter_raw_if_needed(atom);
        }
        Ok(())
    }

    fn close_in_scope(
        &mut self,
        targets: &[TagAtom],
        barriers: &[TagAtom],
        flush: &mut RawFlush<'_>,
    ) -> Result<(), RewriterError> {
        for (i, f) in self.stack.iter().enumerate().rev() {
            if f.ns != Namespace::Html || barriers.contains(&f.atom) {
                return Ok(());
            }
            if targets.contains(&f.atom) {
                while self.stack.len() > i {
                    let frame = self.pop_frame().expect("frame");
                    self.finish_frame_unclosed_flush(frame, flush)?;
                }
                return Ok(());
            }
        }
        Ok(())
    }

    fn auto_close_for_start_tag(
        &mut self,
        atom: TagAtom,
        flush: &mut RawFlush<'_>,
    ) -> Result<(), RewriterError> {
        use TagAtom::*;
        if self.open_autoclose[0] > 0
            && ((atom.flags() & meta::P_CLOSER) != 0
                || matches!(atom, Table | Form | Xmp | Li | Dt | Dd))
        {
            self.close_in_scope(
                &[P],
                &[
                    Button, Table, Td, Th, Caption, Template, Object, Applet, Marquee, Html,
                ],
                flush,
            )?;
        }
        if self.open_autoclose[1] > 0
            && matches!(
                atom,
                Caption | Colgroup | Col | Thead | Tbody | Tfoot | Tr | Td | Th
            )
        {
            self.close_in_scope(&[Caption], &[Table, Template, Html], flush)?;
        }
        let (has_open, targets, barriers): (bool, &[TagAtom], &[TagAtom]) = match atom {
            Li => (
                self.open_autoclose[2] > 0,
                &[Li],
                &[Ul, Ol, Menu, Dir, Table, Td, Th, Template, Html],
            ),
            Dt | Dd => (
                self.open_autoclose[3] > 0,
                &[Dt, Dd],
                &[Dl, Table, Td, Th, Template, Html],
            ),
            Option => (
                self.open_autoclose[4] > 0,
                &[Option],
                &[Select, Optgroup, Table, Td, Th, Template, Html],
            ),
            Optgroup => (
                self.open_autoclose[4] > 0 || self.open_autoclose[5] > 0,
                &[Option, Optgroup],
                &[Select, Table, Td, Th, Template, Html],
            ),
            Select => (
                self.open_autoclose[6] > 0,
                &[Select],
                &[Table, Td, Th, Caption, Template, Html],
            ),
            Td | Th => (
                self.open_autoclose[7] > 0,
                &[Td, Th],
                &[Tr, Table, Thead, Tbody, Tfoot, Template, Html],
            ),
            Tr => (
                self.open_autoclose[8] > 0,
                &[Tr],
                &[Table, Thead, Tbody, Tfoot, Template, Html],
            ),
            Thead | Tbody | Tfoot => (
                self.open_autoclose[9] > 0,
                &[Thead, Tbody, Tfoot],
                &[Table, Template, Html],
            ),
            _ => return Ok(()),
        };
        if has_open {
            self.close_in_scope(targets, barriers, flush)?;
        }
        Ok(())
    }

    fn dispatch_one_data_token(
        &mut self,
        buf: &[u8],
        pos: usize,
        is_eof: bool,
        flush: &mut RawFlush<'_>,
    ) -> Result<Option<usize>, RewriterError> {
        let limit = buf
            .len()
            .min(pos.saturating_add(self.config.max_buffer_bytes));
        let Some(&next) = buf.get(pos + 1) else {
            return self.pause_prefix(buf, pos, limit, is_eof, PendingScan::Start);
        };
        let pend = match next {
            b'!' => {
                let rem = &buf[pos..limit];
                if rem.len() < 4 {
                    return self.pause_prefix(buf, pos, limit, is_eof, PendingScan::BangPrefix);
                }
                if rem.starts_with(b"<!--") {
                    if rem.len() == 4 || (rem.len() == 5 && rem[4] == b'-') {
                        return self.pause_prefix(buf, pos, limit, is_eof, PendingScan::BangPrefix);
                    }
                    if rem.starts_with(b"<!-->") || rem.starts_with(b"<!--->") {
                        let end = pos + 5 + usize::from(rem[4] == b'-');
                        if !flush.active {
                            self.emit_raw(&buf[pos..end])?;
                        }
                        self.pending = PendingScan::None;
                        return Ok(Some(end));
                    }
                    PendingScan::Delim(DelimKind::Comment, 4)
                } else if self.in_foreign() && rem.len() < 9 && b"<![CDATA[".starts_with(rem) {
                    return self.pause_prefix(buf, pos, limit, is_eof, PendingScan::BangPrefix);
                } else if self.in_foreign() && rem.starts_with(b"<![CDATA[") {
                    PendingScan::Delim(DelimKind::Cdata, 9)
                } else {
                    PendingScan::Delim(DelimKind::Gt, 2)
                }
            }
            b'?' => PendingScan::Delim(DelimKind::Gt, 2),
            b'/' => match buf.get(pos + 2) {
                None => return self.pause_prefix(buf, pos, limit, is_eof, PendingScan::Start),
                Some(b) if b.is_ascii_alphabetic() => PendingScan::Tag {
                    kind: TagKind::End,
                    offset: 2,
                    state: TagScanState::TagName,
                },
                Some(_) => PendingScan::Delim(DelimKind::Gt, 2),
            },
            b if b.is_ascii_alphabetic() => PendingScan::Tag {
                kind: TagKind::Start,
                offset: 1,
                state: TagScanState::TagName,
            },
            _ => {
                if !flush.active {
                    self.emit_raw(b"<")?;
                }
                self.pending = PendingScan::None;
                return Ok(Some(pos + 1));
            }
        };
        self.pending = pend;
        self.resume_pending_with_flush(buf, pos, is_eof, flush)
    }

    fn process_buffer(
        &mut self,
        buf: &[u8],
        is_eof: bool,
    ) -> Result<(usize, PendingScan), RewriterError> {
        let mut pos = 0;
        let mut flush = RawFlush::new(buf, self.suppress_depth == 0);
        while pos < buf.len() {
            if self.raw_mode != RawScanMode::Data {
                flush.cur = pos;
                flush.flush_to_cur(&mut self.sink)?;
                let (next, pend) = self.step_raw_mode(buf, pos, is_eof)?;
                let Some(n) = next else {
                    return Ok((pos, pend));
                };
                pos = n;
                flush.reset_after(pos, self.suppress_depth == 0);
                if pend != PendingScan::None {
                    return Ok((pos, pend));
                }
                continue;
            }
            if buf[pos] != b'<' {
                let mut stop = pos + 1;
                let scan_end = buf.len().min(pos + 32);
                while stop < scan_end && buf[stop] != b'<' {
                    stop += 1;
                }
                if stop == scan_end && stop < buf.len() {
                    stop = memchr::memchr(b'<', &buf[stop..]).map_or(buf.len(), |o| stop + o);
                }
                pos = stop;
                continue;
            }
            flush.cur = pos;
            match self.dispatch_one_data_token(buf, pos, is_eof, &mut flush)? {
                Some(next) => pos = next,
                None => {
                    flush.flush_to_cur(&mut self.sink)?;
                    return Ok((pos, self.pending));
                }
            }
        }
        flush.cur = pos;
        flush.flush_to_cur(&mut self.sink)?;
        Ok((pos, PendingScan::None))
    }

    fn pause_raw(
        &mut self,
        buf: &[u8],
        pos: usize,
        emit_from: usize,
        cur: usize,
    ) -> Result<(Option<usize>, PendingScan), RewriterError> {
        self.emit_raw(&buf[emit_from..cur])?;
        Ok(((cur > pos).then_some(cur), PendingScan::RawPrefix))
    }

    fn step_raw_mode(
        &mut self,
        buf: &[u8],
        pos: usize,
        is_eof: bool,
    ) -> Result<(Option<usize>, PendingScan), RewriterError> {
        if self.raw_mode == RawScanMode::Plaintext {
            self.emit_raw(&buf[pos..])?;
            return Ok((Some(buf.len()), PendingScan::None));
        }
        let end_len = self.raw_end_tag.len();
        let (mut emit_from, mut cur) = (pos, pos);
        while cur < buf.len() {
            let Some(off) = (if self.raw_mode == RawScanMode::ScriptData
                && (self.script_escaped || self.script_double_escaped)
            {
                memchr::memchr2(b'<', b'-', &buf[cur..])
            } else {
                memchr::memchr(b'<', &buf[cur..])
            }) else {
                break;
            };
            cur += off;
            if buf[cur] == b'-' {
                if cur + 3 > buf.len() && !is_eof {
                    return self.pause_raw(buf, pos, emit_from, cur);
                }
                if buf[cur..].starts_with(b"-->") {
                    (self.script_escaped, self.script_double_escaped) = (false, false);
                    cur += 3;
                    self.emit_raw(&buf[emit_from..cur])?;
                    emit_from = cur;
                } else {
                    cur += 1;
                }
                continue;
            }
            if self.raw_mode == RawScanMode::ScriptData {
                let rem = &buf[cur..];
                let need = if !self.script_escaped {
                    4
                } else {
                    8 + usize::from(self.script_double_escaped)
                };
                if rem.len() < need && !is_eof {
                    return self.pause_raw(buf, pos, emit_from, cur);
                }
                if !self.script_escaped && rem.starts_with(b"<!--") {
                    self.script_escaped = true;
                    cur += 2;
                    self.emit_raw(&buf[emit_from..cur])?;
                    emit_from = cur;
                    continue;
                }
                if self.script_escaped && is_script_delim_tag(rem, self.script_double_escaped) {
                    self.script_double_escaped = !self.script_double_escaped;
                    cur += need - 1;
                    self.emit_raw(&buf[emit_from..cur])?;
                    emit_from = cur;
                    continue;
                }
            }
            if cur + 2 + end_len >= buf.len() {
                if !is_eof {
                    return self.pause_raw(buf, pos, emit_from, cur);
                }
                cur += 1;
                continue;
            }
            if !self.script_double_escaped
                && buf[cur + 1] == b'/'
                && buf[cur + 2..cur + 2 + end_len].eq_ignore_ascii_case(self.raw_end_tag)
                && is_tag_delimiter(buf[cur + 2 + end_len])
            {
                self.emit_raw(&buf[emit_from..cur])?;
                let limit = buf
                    .len()
                    .min(cur.saturating_add(self.config.max_buffer_bytes));
                let (mut off, mut st) = (cur + 2, TagScanState::TagName);
                if let Some(end) = step_tag_scan(&buf[..limit], &mut off, &mut st)
                    .or_else(|| (limit == buf.len() && is_eof).then_some(buf.len()))
                {
                    self.exit_raw_end_tag(&buf[cur..end])?;
                    return Ok((Some(end), PendingScan::None));
                }
                if limit < buf.len() {
                    return Err(RewriterError::BufferExceeded);
                }
                return Ok((
                    (cur > pos).then_some(cur),
                    PendingScan::Tag {
                        kind: TagKind::RawEnd,
                        offset: off - cur,
                        state: st,
                    },
                ));
            }
            cur += 1;
        }
        self.emit_raw(&buf[emit_from..])?;
        Ok((Some(buf.len()), PendingScan::None))
    }

    fn handle_start_tag(
        &mut self,
        raw: &[u8],
        flush: &mut RawFlush<'_>,
    ) -> Result<(), RewriterError> {
        let (name_raw, attr_start, has_upper) = parse_raw_start_tag_name(raw);
        let atom = tag_atom_from_raw(name_raw, has_upper);
        let mut use_foreign = self.should_use_foreign_start(atom);
        let mut breakout = use_foreign && (atom.flags() & meta::FOREIGN_BREAKOUT) != 0;
        let mut preserve_case =
            !breakout && (use_foreign || matches!(atom, TagAtom::Svg | TagAtom::Math));
        let pre_ns = if breakout {
            Namespace::Html
        } else if use_foreign {
            self.stack.last().expect("foreign parent").ns
        } else {
            html_start_ns(atom)
        };
        let mut may_match = self.suppress_depth == 0 && self.global_tag_filter.accepts(atom);
        let parsed_attrs = may_match
            || (self.suppress_depth == 0 && self.needs_ancestor_attrs)
            || (use_foreign && !breakout && atom == TagAtom::Font)
            || (pre_ns != Namespace::Html)
            || (pre_ns == Namespace::MathMl && atom == TagAtom::AnnotationXml);
        let (mut self_closing, mut can_append_raw) = if parsed_attrs {
            parse_raw_start_attrs(
                raw,
                attr_start,
                preserve_case,
                &mut self.attr_spans,
                &mut self.attr_dec,
                &mut self.attr_tmp_dec,
            )
        } else {
            self.attr_spans.clear();
            (false, false)
        };
        if use_foreign
            && !breakout
            && atom == TagAtom::Font
            && self
                .attr_spans
                .iter()
                .any(|s| is_font_breakout_attr(s.name_bytes(raw, &self.attr_dec)))
        {
            breakout = true;
            preserve_case = false;
            can_append_raw = false;
        }
        if breakout {
            self.pop_to_html_or_integration(flush)?;
            use_foreign = false;
        }
        let elem_ns = if use_foreign {
            self.stack.last().expect("foreign parent").ns
        } else {
            html_start_ns(atom)
        };
        let is_foreign_elem = elem_ns != Namespace::Html;
        let html_integration = match elem_ns {
            Namespace::Svg => is_svg_html_integration(atom),
            Namespace::MathMl if atom == TagAtom::AnnotationXml => {
                self.attr_spans.iter().any(|s| {
                    s.name_bytes(raw, &self.attr_dec)
                        .eq_ignore_ascii_case(b"encoding")
                        && is_html_integration_encoding(s.val_bytes(raw, &self.attr_dec))
                })
            }
            _ => false,
        };
        if !is_foreign_elem {
            self.auto_close_for_start_tag(atom, flush)?;
        }
        may_match = self.suppress_depth == 0 && self.global_tag_filter.accepts(atom);
        if !parsed_attrs && (may_match || (self.suppress_depth == 0 && self.needs_ancestor_attrs)) {
            (self_closing, can_append_raw) = parse_raw_start_attrs(
                raw,
                attr_start,
                preserve_case,
                &mut self.attr_spans,
                &mut self.attr_dec,
                &mut self.attr_tmp_dec,
            );
        }
        let (child_index, is_first_legend) = if let Some(parent) = self.stack.last_mut() {
            parent.child_elem_count = parent.child_elem_count.saturating_add(1);
            let first_leg = !is_foreign_elem
                && atom == TagAtom::Other
                && name_raw.eq_ignore_ascii_case(b"legend")
                && parent.ns == Namespace::Html
                && parent.atom == TagAtom::Fieldset
                && !parent.saw_legend;
            parent.saw_legend |= first_leg;
            (parent.child_elem_count, first_leg)
        } else {
            self.root_elem_count = self.root_elem_count.saturating_add(1);
            (self.root_elem_count, false)
        };
        let is_void = !is_foreign_elem && atom.is_serialize_void();
        let closes = is_void || (is_foreign_elem && self_closing);

        let cur_tag_bytes = if atom != TagAtom::Other {
            atom.as_bytes()
        } else if !has_upper && core::str::from_utf8(name_raw).is_ok() {
            name_raw
        } else {
            fill_lower_lossy(&mut self.tag_lower_buf, name_raw, has_upper);
            self.tag_lower_buf.as_bytes()
        };

        let mut matched_inline = [0usize; 8];
        let mut matched_len = 0usize;
        let mut matched_heap: Vec<usize> = Vec::new();
        if may_match {
            let cur_view = ElementView {
                atom,
                tag_lower: cur_tag_bytes,
                attrs: AttrsRef::Spans {
                    raw,
                    dec: &self.attr_dec,
                    spans: &self.attr_spans,
                },
                ns: elem_ns,
                child_index,
                is_first_legend,
            };
            for (i, h) in self.handlers.iter().enumerate() {
                if h.tag_filter.accepts(atom) && h.selector.matches(&self.stack, &cur_view) {
                    if matched_len < matched_inline.len() {
                        matched_inline[matched_len] = i;
                        matched_len += 1;
                    } else {
                        matched_heap.push(i);
                    }
                }
            }
        }

        if matched_len == 0 {
            if !flush.active && self.suppress_depth == 0 {
                self.sink.write_all(raw)?;
            }
            if !closes {
                let custom_tag = (atom == TagAtom::Other).then(|| {
                    Box::<str>::from(core::str::from_utf8(cur_tag_bytes).expect("utf8 tag"))
                });
                let owned_attrs = if self.needs_ancestor_attrs {
                    self.materialize_owned_attrs(raw, preserve_case)?
                } else {
                    Vec::new()
                };
                self.push_frame(OpenFrame {
                    atom,
                    custom_tag,
                    attrs: owned_attrs,
                    ns: elem_ns,
                    html_integration,
                    child_index,
                    is_first_legend,
                    ..Default::default()
                })?;
            }
            return Ok(());
        }

        flush.flush_to_cur(&mut self.sink)?;
        let escape_attr_angle =
            self.in_noscript_html() || (!is_foreign_elem && atom == TagAtom::Noscript);
        let mut el = core::mem::take(&mut self.scratch_el);
        el.reset_for_reuse(is_void, self_closing, is_foreign_elem);
        el.tag_name
            .push_str(core::str::from_utf8(cur_tag_bytes).expect("utf8 tag"));
        if preserve_case {
            if elem_ns == Namespace::Svg
                && let Some(adj) = adjust_svg_tag_name(cur_tag_bytes)
            {
                el.emit_tag_name.push_str(adj);
            } else if let Ok(s) = core::str::from_utf8(name_raw) {
                el.emit_tag_name.push_str(s);
            }
        }
        el.raw_append_only = can_append_raw && !escape_attr_angle;
        self.fill_element_attrs(&mut el, raw, preserve_case);
        el.orig_attr_count = el.attrs.len();

        let run_res = (|| -> Result<(), RewriterError> {
            for &idx in &matched_inline[..matched_len] {
                (self.handlers[idx].handler)(&mut el)?;
            }
            for &idx in &matched_heap {
                (self.handlers[idx].handler)(&mut el)?;
            }
            Ok(())
        })();
        if let Err(e) = run_res {
            self.scratch_el = el;
            return Err(e);
        }
        if let Some(msg) = el.invalid_mutation {
            self.scratch_el = el;
            return Err(RewriterError::Handler(String::from(msg)));
        }

        if !el.before.is_empty() {
            write_insertions(&mut self.sink, &el.before)?;
        }
        let suppress_inner = el.inner_override.is_some() || (el.removed && !el.remove_keep_content);
        if let Some(ref rep) = el.replace_override {
            write_insertions(&mut self.sink, core::slice::from_ref(rep))?;
        } else if !el.removed || el.remove_keep_content {
            if !el.removed {
                if !el.dirty_tag {
                    self.sink.write_all(raw)?;
                } else {
                    self.tag_out.clear();
                    if el.raw_append_only && raw.ends_with(b">") {
                        self.tag_out.extend_from_slice(&raw[..raw.len() - 1]);
                        for (k, v) in &el.attrs[el.orig_attr_count..] {
                            self.tag_out.push(b' ');
                            self.tag_out.extend_from_slice(k.as_bytes());
                            self.tag_out.extend_from_slice(b"=\"");
                            write_attr_val_escaped(&mut self.tag_out, v.as_bytes(), false)?;
                            self.tag_out.push(b'"');
                        }
                        self.tag_out.push(b'>');
                    } else {
                        write_rebuilt_start_tag(&mut self.tag_out, &el, escape_attr_angle)?;
                    }
                    self.sink.write_all(&self.tag_out)?;
                }
            }
            if !closes {
                if !el.prepend.is_empty() {
                    write_insertions(&mut self.sink, &el.prepend)?;
                }
                if let Some(ref inner) = el.inner_override {
                    write_insertions(&mut self.sink, core::slice::from_ref(inner))?;
                }
            }
        }
        if closes {
            if !el.after.is_empty() {
                write_insertions(&mut self.sink, &el.after)?;
            }
        } else {
            let renamed_tag = (!el.removed && el.tag_name_changed)
                .then(|| Box::<str>::from(el.tag_name.as_str()));
            let custom_tag = (atom == TagAtom::Other)
                .then(|| Box::<str>::from(core::str::from_utf8(cur_tag_bytes).expect("utf8 tag")));
            let frame_attrs = if self.needs_ancestor_attrs {
                let all_attrs = core::mem::take(&mut el.attrs);
                let mut kept = Vec::new();
                for pair in all_attrs {
                    if self.wants_ancestor_attr_name(pair.0.as_bytes()) {
                        kept.push(pair);
                    } else {
                        el.recycle_attr_pair(pair);
                    }
                }
                kept
            } else {
                Vec::new()
            };
            let append = if (!el.removed || el.remove_keep_content) && !el.append.is_empty() {
                core::mem::take(&mut el.append)
            } else {
                Vec::new()
            };
            let after = if !el.after.is_empty() {
                core::mem::take(&mut el.after)
            } else {
                Vec::new()
            };
            let push_res = self.push_frame(OpenFrame {
                atom,
                custom_tag,
                attrs: frame_attrs,
                ns: elem_ns,
                html_integration,
                child_index,
                is_first_legend,
                renamed_tag,
                append,
                after,
                suppress_inner,
                suppress_end_tag: el.removed,
                ..Default::default()
            });
            self.scratch_el = el;
            push_res?;
            flush.reset_after(flush.cur + raw.len(), self.suppress_depth == 0);
            return Ok(());
        }
        self.scratch_el = el;
        flush.reset_after(flush.cur + raw.len(), self.suppress_depth == 0);
        Ok(())
    }

    fn fill_element_attrs(&self, el: &mut RewriterElement, raw: &[u8], preserve_case: bool) {
        el.attrs.reserve(self.attr_spans.len());
        for s in &self.attr_spans {
            let mut pair = el.attr_pool.pop().unwrap_or_default();
            push_bytes_maybe_lower(
                &mut pair.0,
                s.name_bytes(raw, &self.attr_dec),
                preserve_case,
                s.has_upper_name,
            );
            pair.1.clear();
            let v = core::str::from_utf8(s.val_bytes(raw, &self.attr_dec))
                .expect("pre-validated utf8 attr value");
            pair.1.push_str(v);
            el.attrs.push(pair);
        }
    }

    fn wants_ancestor_attr_name(&self, raw_name: &[u8]) -> bool {
        if self.ancestor_attr_names.is_empty() {
            return false;
        }
        let check = |slice: &[u8]| {
            if slice.iter().any(u8::is_ascii_uppercase) {
                if slice.len() <= 64 {
                    let mut buf = [0u8; 64];
                    for (dst, &b) in buf.iter_mut().zip(slice) {
                        *dst = b.to_ascii_lowercase();
                    }
                    core::str::from_utf8(&buf[..slice.len()])
                        .is_ok_and(|s| self.ancestor_attr_names.contains(s))
                } else {
                    let low = slice.to_ascii_lowercase();
                    core::str::from_utf8(&low).is_ok_and(|s| self.ancestor_attr_names.contains(s))
                }
            } else {
                core::str::from_utf8(slice).is_ok_and(|s| self.ancestor_attr_names.contains(s))
            }
        };
        if check(raw_name) {
            return true;
        }
        if let Some(colon) = raw_name.iter().position(|&b| b == b':') {
            return check(&raw_name[colon + 1..]);
        }
        false
    }

    fn materialize_owned_attrs(
        &self,
        raw: &[u8],
        preserve_case: bool,
    ) -> Result<Vec<(String, String)>, RewriterError> {
        let mut out = Vec::new();
        let mut added = 0usize;
        for s in &self.attr_spans {
            let name_bytes = s.name_bytes(raw, &self.attr_dec);
            if !self.wants_ancestor_attr_name(name_bytes) {
                continue;
            }
            let val_bytes = s.val_bytes(raw, &self.attr_dec);
            added = added
                .saturating_add(name_bytes.len())
                .saturating_add(val_bytes.len());
            if self.ancestor_attr_bytes.saturating_add(added) > self.config.max_buffer_bytes {
                return Err(RewriterError::BufferExceeded);
            }
            let mut k = String::new();
            push_bytes_maybe_lower(&mut k, name_bytes, preserve_case, s.has_upper_name);
            let v = String::from(
                core::str::from_utf8(val_bytes).expect("pre-validated utf8 attr value"),
            );
            out.push((k, v));
        }
        Ok(out)
    }

    fn find_end_tag_target(&self, atom: TagAtom, custom_lower: &[u8]) -> Option<usize> {
        if self.in_foreign() {
            for i in (0..self.stack.len()).rev() {
                if self.stack[i].ns != Namespace::Html
                    && self.stack[i].matches_tag(atom, custom_lower)
                {
                    return Some(i);
                }
                if i == 0 || self.stack[i - 1].ns == Namespace::Html {
                    break;
                }
            }
        }
        for (i, f) in self.stack.iter().enumerate().rev() {
            if is_special_foreign(f.ns, f.atom) {
                return None;
            }
            if f.ns == Namespace::Html && f.matches_tag(atom, custom_lower) {
                return Some(i);
            }
        }
        None
    }

    fn handle_end_tag(
        &mut self,
        raw: &[u8],
        flush: &mut RawFlush<'_>,
    ) -> Result<(), RewriterError> {
        let (name_raw, has_upper) = parse_raw_end_tag_name(raw);
        let atom = tag_atom_from_raw(name_raw, has_upper);
        if self.in_foreign() && matches!(atom, TagAtom::Br | TagAtom::P) {
            self.pop_to_html_or_integration(flush)?;
        }
        let custom_lower = if atom == TagAtom::Other {
            if !has_upper && core::str::from_utf8(name_raw).is_ok() {
                name_raw
            } else {
                fill_lower_lossy(&mut self.tag_lower_buf, name_raw, has_upper);
                self.tag_lower_buf.as_bytes()
            }
        } else {
            b""
        };
        let Some(pos) = self.find_end_tag_target(atom, custom_lower) else {
            if !flush.active {
                self.emit_raw(raw)?;
            }
            return Ok(());
        };
        let needs_custom_emit = self.stack[pos..].iter().any(|f| {
            f.suppress_inner
                || f.suppress_end_tag
                || f.renamed_tag.is_some()
                || !f.append.is_empty()
                || !f.after.is_empty()
        });
        if !needs_custom_emit {
            while self.stack.len() > pos {
                let _ = self.pop_frame();
            }
            if !flush.active {
                self.emit_raw(raw)?;
            }
            return Ok(());
        }
        flush.flush_to_cur(&mut self.sink)?;
        while self.stack.len() > pos + 1 {
            let inner = self.pop_frame().expect("frame");
            self.finish_frame_unclosed(inner)?;
        }
        let frame = self.pop_frame().expect("frame");
        if frame.suppress_inner {
            self.suppress_depth = self.suppress_depth.saturating_sub(1);
        }
        if self.suppress_depth == 0 {
            if !frame.append.is_empty() {
                write_insertions(&mut self.sink, &frame.append)?;
            }
            if !frame.suppress_end_tag {
                if let Some(ref renamed) = frame.renamed_tag {
                    self.tag_out.clear();
                    self.tag_out.extend_from_slice(b"</");
                    self.tag_out.extend_from_slice(renamed.as_bytes());
                    self.tag_out.push(b'>');
                    self.sink.write_all(&self.tag_out)?;
                } else {
                    self.sink.write_all(raw)?;
                }
            }
            if !frame.after.is_empty() {
                write_insertions(&mut self.sink, &frame.after)?;
            }
        }
        flush.reset_after(flush.cur + raw.len(), self.suppress_depth == 0);
        Ok(())
    }
}

/// Convenience one-shot helper rewriting `html` into a [`Vec<u8>`].
pub fn rewrite_html<F>(
    html: &[u8],
    config: RewriterConfig,
    setup: F,
) -> Result<Vec<u8>, RewriterError>
where
    F: FnOnce(&mut HtmlRewriter<'_, Vec<u8>>) -> Result<(), RewriterError>,
{
    let mut rw = HtmlRewriter::new(config, Vec::with_capacity(html.len()));
    setup(&mut rw)?;
    rw.write(html)?;
    rw.end()
}

fn write_insertions(sink: &mut impl ByteWrite, list: &[Insertion]) -> Result<(), RewriterError> {
    for (content, kind) in list {
        match kind {
            ContentType::Html => sink.write_all(content.as_bytes())?,
            ContentType::Text => write_html_escaped(sink, content.as_bytes(), false, false)?,
        }
    }
    Ok(())
}

#[inline]
fn write_attr_val_escaped(
    out: &mut Vec<u8>,
    bytes: &[u8],
    escape_attr_angle: bool,
) -> Result<(), RewriterError> {
    if bytes.len() <= 32 {
        let mut needs_escape = false;
        if escape_attr_angle {
            for &b in bytes {
                needs_escape |= matches!(b, b'&' | b'"' | b'<' | b'>');
            }
        } else {
            for &b in bytes {
                needs_escape |= matches!(b, b'&' | b'"');
            }
        }
        if !needs_escape {
            out.extend_from_slice(bytes);
            return Ok(());
        }
    }
    if escape_attr_angle {
        write_html_escaped_all(out, bytes, false)?;
    } else {
        write_html_escaped(out, bytes, true, false)?;
    }
    Ok(())
}

fn write_rebuilt_start_tag(
    out: &mut Vec<u8>,
    el: &RewriterElement,
    escape_attr_angle: bool,
) -> Result<(), RewriterError> {
    let tag = if el.emit_tag_name.is_empty() {
        el.tag_name.as_bytes()
    } else {
        el.emit_tag_name.as_bytes()
    };
    out.push(b'<');
    out.extend_from_slice(tag);
    for (k, v) in &el.attrs {
        out.push(b' ');
        out.extend_from_slice(k.as_bytes());
        out.extend_from_slice(b"=\"");
        write_attr_val_escaped(out, v.as_bytes(), escape_attr_angle)?;
        out.push(b'"');
    }
    out.extend_from_slice(if el.self_closing { b" />" } else { b">" });
    Ok(())
}

#[cfg(test)]
mod tests {
    use alloc::format;
    use alloc::string::String;
    use alloc::vec::Vec;
    use core::error::Error as _;

    use super::{ContentType, HtmlRewriter, RewriterConfig, RewriterError, rewrite_html};
    use crate::host::IoError;

    #[test]
    fn error_source_and_display() {
        let r_err = RewriterError::Io(IoError::BrokenPipe);
        assert!(r_err.source().is_some());
        assert!(RewriterError::DepthExceeded.source().is_none());
        assert!(format!("{r_err}").contains("I/O"));
    }

    #[test]
    fn verbatim_preservation_and_mutations() {
        // Untouched document (including quirky whitespace, single quotes, uppercase, comments, rawtext)
        // MUST round-trip byte-for-byte identically.
        let quirky = b"<!DOCTYPE HTML>\n<!-- keep  me -->\n<DIV   CLASS = 'hero'  data-x=1 >\n  Hello   &amp;  world\n  <IMG SRC='a.jpg' />\n  <script>var html = '<a href=\"unmodified\">hi</a>';</script>\n</DIV>\n";
        let untouched = rewrite_html(quirky, RewriterConfig::default(), |rw| {
            rw.on_element("span.never-matches", |el| {
                el.remove();
                Ok(())
            })?;
            Ok(())
        })
        .expect("verbatim rewrite");
        assert_eq!(
            untouched, quirky,
            "untouched HTML must be byte-for-byte identical"
        );

        // Targeted mutations: untouched siblings keep exact original spelling.
        let page = b"<!DOCTYPE html><main><DIV  class='keep'>Keep</DIV><a id=\"cta\" class=\"btn primary\" href=\"http://old.example/x\" data-drop=\"1\">Click</a><p class=\"note\">old</p><div class=\"ad\"><span>bye</span></div><div class=\"wrap\"><em>kept</em></div></main>";
        let out = rewrite_html(page, RewriterConfig::default(), |rw| {
            rw.on_element("main > a#cta.btn.primary[href^=\"http://\"]", |el| {
                assert_eq!(el.tag_name(), "a");
                assert_eq!(el.get_attribute("href"), Some("http://old.example/x"));
                el.set_attribute("href", "https://new.example/x?a=1&b=\"2\"");
                el.remove_attribute("data-drop");
                el.set_attribute("rel", "noopener");
                el.before("<!-- cta -->", ContentType::Html);
                el.prepend("[", ContentType::Text);
                el.append("]", ContentType::Text);
                el.after("!", ContentType::Text);
                Ok(())
            })?;
            rw.on_element("p.note", |el| {
                el.set_inner_content("a < b & c", ContentType::Text);
                Ok(())
            })?;
            rw.on_element("div.ad", |el| {
                el.remove();
                Ok(())
            })?;
            rw.on_element("div.wrap", |el| {
                el.remove_and_keep_content();
                Ok(())
            })?;
            Ok(())
        })
        .expect("mutated rewrite");
        let got = String::from_utf8(out).expect("utf8");
        assert_eq!(
            got,
            "<!DOCTYPE html><main><DIV  class='keep'>Keep</DIV><!-- cta --><a id=\"cta\" class=\"btn primary\" href=\"https://new.example/x?a=1&amp;b=&quot;2&quot;\" rel=\"noopener\">[Click]</a>!<p class=\"note\">a &lt; b &amp; c</p><em>kept</em></main>"
        );

        // Replace + rename + void element mutations.
        let snippet = b"<section><h2 class=\"t\">Title</h2><img src=\"a.png\"><b class=\"kill\">gone</b></section>";
        let out2 = rewrite_html(snippet, RewriterConfig::default(), |rw| {
            rw.on_element("section h2.t", |el| {
                el.set_tag_name("h3");
                Ok(())
            })?;
            rw.on_element("img[src$=\".png\"]", |el| {
                assert!(el.is_void());
                el.set_attribute("loading", "lazy");
                el.after("<figcaption>pic</figcaption>", ContentType::Html);
                Ok(())
            })?;
            rw.on_element("b.kill", |el| {
                el.replace("<span>replaced</span>", ContentType::Html);
                Ok(())
            })?;
            Ok(())
        })
        .expect("replace/rename");
        assert_eq!(
            String::from_utf8(out2).unwrap(),
            "<section><h3 class=\"t\">Title</h3><img src=\"a.png\" loading=\"lazy\"><figcaption>pic</figcaption><span>replaced</span></section>"
        );
    }

    #[test]
    fn chunked_streaming_equivalence_and_limits() {
        let input = b"<!DOCTYPE html><!-- multi-chunk comment --><html><body>\
            <ul class=\"list\">\
                <li data-k=\"a-1\">First</li>\
                <li data-k=\"b-2\">Second</li>\
            </ul>\
            <script>const x = \"<li data-k='a-1'>not real</li>\"; <!-- </li> --></script>\
            <p class=\"tail\">done</p>\
        </body></html>";

        let run_with_chunk_size = |chunk_sz: usize| -> Vec<u8> {
            let mut rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
            rw.on_element("ul.list > li[data-k|=\"a\"], p.tail", |el| {
                el.set_attribute("data-hit", "yes");
                el.prepend("*", ContentType::Text);
                Ok(())
            })
            .unwrap();
            for chunk in input.chunks(chunk_sz) {
                rw.write(chunk).unwrap();
            }
            rw.end().unwrap()
        };

        let whole = run_with_chunk_size(input.len());
        let expected = "<!DOCTYPE html><!-- multi-chunk comment --><html><body>\
            <ul class=\"list\">\
                <li data-k=\"a-1\" data-hit=\"yes\">*First</li>\
                <li data-k=\"b-2\">Second</li>\
            </ul>\
            <script>const x = \"<li data-k='a-1'>not real</li>\"; <!-- </li> --></script>\
            <p class=\"tail\" data-hit=\"yes\">*done</p>\
        </body></html>";
        assert_eq!(String::from_utf8(whole.clone()).unwrap(), expected);

        for sz in [1, 2, 3, 5, 7, 13] {
            assert_eq!(
                run_with_chunk_size(sz),
                whole,
                "chunk size {sz} diverged from whole-buffer output"
            );
        }

        // Invalid and non-streamable selectors rejected cleanly.
        let mut bad_rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
        for bad in [
            "",
            "div,",
            "#",
            ".",
            "[attr",
            "div >",
            "div + p",
            "div ~ p",
            "div:last-child",
            "div:has(p)",
            "div:empty",
            "div text{}",
        ] {
            assert!(
                matches!(
                    bad_rw.on_element(bad, |_| Ok(())),
                    Err(RewriterError::InvalidSelector(_))
                ),
                "expected InvalidSelector for {bad:?}"
            );
        }

        // Depth limit enforced.
        let mut depth_rw = HtmlRewriter::new(
            RewriterConfig {
                max_depth: 8,
                ..Default::default()
            },
            Vec::new(),
        );
        assert_eq!(
            depth_rw.write("<div>".repeat(20).as_bytes()),
            Err(RewriterError::DepthExceeded)
        );

        // Unclosed-token carry buffer limit enforced.
        let mut buf_rw = HtmlRewriter::new(
            RewriterConfig {
                max_buffer_bytes: 32,
                ..Default::default()
            },
            Vec::new(),
        );
        assert_eq!(
            buf_rw.write(b"<div class=\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
            Err(RewriterError::BufferExceeded)
        );

        // Multi-byte UTF-8 attribute selector prefix/suffix/escape safety + script double-escaped.
        let utf8_doc =
            "<p title=\"é\" data-lang=\"é-1\">ok</p><script><!-- <script></script> <p title=\"é\"></p> --></script>".as_bytes();
        let utf8_out = rewrite_html(utf8_doc, RewriterConfig::default(), |rw| {
            rw.on_element(
                r#"p[title^="a"], p[title$="a"], p[data-lang|="a"], p[title="\é"]"#,
                |el| {
                    el.set_attribute("data-utf8", "1");
                    Ok(())
                },
            )?;
            Ok(())
        })
        .expect("utf8 rewriter");
        assert_eq!(
            String::from_utf8(utf8_out).unwrap(),
            "<p title=\"é\" data-lang=\"é-1\" data-utf8=\"1\">ok</p><script><!-- <script></script> <p title=\"é\"></p> --></script>"
        );

        // Overly deep CSS selector rejected cleanly.
        let deep_sel = "div ".repeat(100) + "span";
        let mut deep_sel_rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
        assert!(matches!(
            deep_sel_rw.on_element(&deep_sel, |_| Ok(())),
            Err(RewriterError::InvalidSelector(_))
        ));
    }

    #[test]
    fn chunked_script_double_escaped_state_consistency() {
        let input = b"<script><!-- 1234567890123<script>a</script><p class=\"x\">INSIDE</p> --></script><p class=\"x\">OUTSIDE</p>";
        let run = |src: &[u8], chunk_sz: usize| -> String {
            let mut rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
            rw.on_element("p.x", |el| {
                el.set_attribute("data-hit", "1");
                Ok(())
            })
            .unwrap();
            for c in src.chunks(chunk_sz) {
                rw.write(c).unwrap();
            }
            String::from_utf8(rw.end().unwrap()).unwrap()
        };
        let expected = "<script><!-- 1234567890123<script>a</script><p class=\"x\">INSIDE</p> --></script><p class=\"x\" data-hit=\"1\">OUTSIDE</p>";
        for sz in [1, 2, 3, 5, 7, 13, 17, input.len()] {
            assert_eq!(run(input, sz), expected, "chunk size {sz}");
        }

        // Script comment dash-dash close (`<!-->`, `<!--->`, `<!---->`) exits comment state immediately.
        for prefix in [
            &b"<script><!--><script></script><p class=\"x\">real</p>"[..],
            b"<script><!---><script></script><p class=\"x\">real</p>",
            b"<script><!----><script></script><p class=\"x\">real</p>",
        ] {
            let want_rw = String::from_utf8_lossy(prefix)
                .replace("<p class=\"x\">", "<p class=\"x\" data-hit=\"1\">");
            for sz in [1, 2, 3, 5, prefix.len()] {
                assert_eq!(run(prefix, sz), want_rw, "dash-dash chunk size {sz}");
            }
        }
    }

    #[test]
    fn unquoted_attribute_and_end_tag_quote_boundaries() {
        let run = |src: &[u8], chunk_sz: usize| -> String {
            let mut rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
            rw.on_element("p.x", |el| {
                el.set_attribute("data-ok", "1");
                Ok(())
            })
            .unwrap();
            for c in src.chunks(chunk_sz) {
                rw.write(c).unwrap();
            }
            String::from_utf8(rw.end().unwrap()).unwrap()
        };

        let unquoted =
            b"<a data-x=it's data-y=a\"b data-z'w=1 href=\"/home\"><p class=\"x\">Secret</p></a>";
        assert_eq!(
            run(unquoted, unquoted.len()),
            "<a data-x=it's data-y=a\"b data-z'w=1 href=\"/home\"><p class=\"x\" data-ok=\"1\">Secret</p></a>"
        );
        assert_eq!(run(unquoted, 1), run(unquoted, unquoted.len()));

        let end_q = b"<div><p class=\"x\">in</p></div data-a=\"1>2\"><p class=\"x\">out</p>";
        assert_eq!(
            run(end_q, end_q.len()),
            "<div><p class=\"x\" data-ok=\"1\">in</p></div data-a=\"1>2\"><p class=\"x\" data-ok=\"1\">out</p>"
        );

        let script_end_q = b"<script>var a=1;</script data-a=\"1>2\"><p class=\"x\">out</p>";
        let want_sq =
            "<script>var a=1;</script data-a=\"1>2\"><p class=\"x\" data-ok=\"1\">out</p>";
        for sz in [1, 3, 7, script_end_q.len()] {
            assert_eq!(run(script_end_q, sz), want_sq, "script end quote sz {sz}");
        }
    }

    #[test]
    fn wide_attributes_and_deep_descendant_selector_linear_matching() {
        let mut wide = String::from("<div a0=\"first\"");
        for i in 0..4_000usize {
            use core::fmt::Write as _;
            let _ = write!(wide, " a{i}=\"{i}\"");
        }
        wide.push_str("></div>");
        let mut attr_count = 0usize;
        {
            let mut rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
            rw.on_element("div", |el| {
                attr_count = el.attributes().len();
                assert_eq!(el.get_attribute("a0"), Some("first"));
                assert_eq!(el.get_attribute("a3999"), Some("3999"));
                Ok(())
            })
            .unwrap();
            rw.write(wide.as_bytes()).unwrap();
            let _ = rw.end().unwrap();
        }
        assert_eq!(attr_count, 4_000);

        let deep = format!("{}<a></a>", "<div>".repeat(40));
        let mut sel = String::from("span");
        for _ in 0..19 {
            sel.push_str(" div");
        }
        sel.push_str(" a");
        let mut hits = 0usize;
        let out = {
            let mut rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
            rw.on_element(&sel, |_| {
                hits += 1;
                Ok(())
            })
            .unwrap();
            rw.write(deep.as_bytes()).unwrap();
            rw.end().unwrap()
        };
        assert_eq!(hits, 0);
        assert_eq!(out, deep.as_bytes());

        let doc = b"<div><section><article><div><ul><li><a id=\"y\">ok</a></li></ul></div></article></section></div>";
        let out_mixed = rewrite_html(doc, RewriterConfig::default(), |rw| {
            rw.on_element("div > section div > ul > li a", |el| {
                el.set_attribute("data-match", "yes");
                Ok(())
            })?;
            rw.on_element("div > article a", |el| {
                el.set_attribute("data-wrong", "1");
                Ok(())
            })?;
            Ok(())
        })
        .expect("mixed combinators");
        let mixed_str = String::from_utf8(out_mixed).unwrap();
        assert!(mixed_str.contains("data-match=\"yes\""), "{mixed_str}");
        assert!(!mixed_str.contains("data-wrong"), "{mixed_str}");
    }

    #[test]
    fn html5_semantics_and_mutation_combinations() {
        let self_close = b"<script/><p class=\"x\">in script</p></script><div class=\"a\"/>secret</div><svg viewBox=\"0 0 10 10\"><rect width=\"10\"/><p class=\"x\">after rect</p></svg>";
        let out1 = rewrite_html(self_close, RewriterConfig::default(), |rw| {
            rw.on_element("p.x", |el| {
                el.set_attribute("data-hit", "1");
                Ok(())
            })?;
            rw.on_element("div.a", |el| {
                el.remove();
                Ok(())
            })?;
            rw.on_element("svg", |el| {
                el.set_attribute("viewBox", "0 0 20 20");
                Ok(())
            })?;
            Ok(())
        })
        .expect("self-closing semantics");
        assert_eq!(
            String::from_utf8(out1).unwrap(),
            "<script/><p class=\"x\">in script</p></script><svg viewBox=\"0 0 20 20\"><rect width=\"10\"/><p class=\"x\" data-hit=\"1\">after rect</p></svg>"
        );

        let plain = b"<p class=\"x\">before</p><plaintext><p class=\"x\">plain</p></plaintext><p class=\"x\">still plain</p>";
        let out2 = rewrite_html(plain, RewriterConfig::default(), |rw| {
            rw.on_element("p.x", |el| {
                el.set_attribute("data-hit", "1");
                Ok(())
            })?;
            Ok(())
        })
        .expect("plaintext");
        assert_eq!(
            String::from_utf8(out2).unwrap(),
            "<p class=\"x\" data-hit=\"1\">before</p><plaintext><p class=\"x\">plain</p></plaintext><p class=\"x\">still plain</p>"
        );

        let cdata = b"<![CDATA[ > <p class=\"x\">html</p> ]]><svg><g><![CDATA[ > <p class=\"x\">svg</p> ]]></g></svg>";
        let out3 = rewrite_html(cdata, RewriterConfig::default(), |rw| {
            rw.on_element("p.x", |el| {
                el.set_attribute("data-hit", "1");
                Ok(())
            })?;
            Ok(())
        })
        .expect("cdata gating");
        assert_eq!(
            String::from_utf8(out3).unwrap(),
            "<![CDATA[ > <p class=\"x\" data-hit=\"1\">html</p> ]]><svg><g><![CDATA[ > <p class=\"x\">svg</p> ]]></g></svg>"
        );

        let implicit =
            b"<ul><li>a<li>b</ul><p class=\"rm\">one<p class=\"keep\">two</p><p>rest</p>";
        let out4 = rewrite_html(implicit, RewriterConfig::default(), |rw| {
            rw.on_element("ul > li", |el| {
                el.set_attribute("data-li", "1");
                Ok(())
            })?;
            rw.on_element("p.rm", |el| {
                el.remove();
                Ok(())
            })?;
            Ok(())
        })
        .expect("implicit closing");
        assert_eq!(
            String::from_utf8(out4).unwrap(),
            "<ul><li data-li=\"1\">a<li data-li=\"1\">b</ul><p class=\"keep\">two</p><p>rest</p>"
        );

        let combo = b"<div class=\"a\">OLD</div><div class=\"b\">MID</div>";
        let out5 = rewrite_html(combo, RewriterConfig::default(), |rw| {
            rw.on_element("div.a", |el| {
                el.remove_and_keep_content();
                el.replace("<span>NEW</span>", ContentType::Html);
                Ok(())
            })?;
            rw.on_element("div.b", |el| {
                el.remove_and_keep_content();
                el.prepend("[", ContentType::Text);
                el.append("]", ContentType::Text);
                Ok(())
            })?;
            Ok(())
        })
        .expect("mutation combos");
        assert_eq!(String::from_utf8(out5).unwrap(), "<span>NEW</span>[MID]");
    }

    #[test]
    fn foreign_breakout_autoclose_inner_keep_and_long_script_dashes() {
        let breakout_cases = [
            "<svg><div><script>var s = \"<p class='x'>XSS</p>\";</script></div></svg>",
            "<math><font color=\"red\"><script>var s = \"<p class='x'>XSS</p>\";</script></font></math>",
            "<svg><foreignObject><svg><div><script>var s = \"<p class='x'>XSS</p>\";</script></div></svg></foreignObject></svg>",
        ];
        for src in breakout_cases {
            let out = rewrite_html(src.as_bytes(), RewriterConfig::default(), |rw| {
                rw.on_element("p.x", |el| {
                    el.set_attribute("data-pwn", "1");
                    Ok(())
                })?;
                Ok(())
            })
            .expect("foreign breakout");
            assert_eq!(String::from_utf8(out).unwrap(), src, "case: {src}");
        }

        let fo_src =
            b"<svg><foreignObject><svg><div class=\"in\">ok</div></svg></foreignObject></svg>";
        let fo_out = rewrite_html(fo_src, RewriterConfig::default(), |rw| {
            rw.on_element("svg > foreignObject > div.in", |el| {
                el.set_attribute("data-ok", "1");
                Ok(())
            })?;
            Ok(())
        })
        .expect("foreignObject integration");
        assert_eq!(
            String::from_utf8(fo_out).unwrap(),
            "<svg><foreignObject><svg><div class=\"in\" data-ok=\"1\">ok</div></svg></foreignObject></svg>"
        );

        let c1 = rewrite_html(
            b"<table><caption class=\"rm\">Cap<tr><td>Keep</td></tr></table>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("caption.rm", |el| {
                    el.remove();
                    Ok(())
                })?;
                Ok(())
            },
        )
        .expect("caption autoclose");
        assert_eq!(
            String::from_utf8(c1).unwrap(),
            "<table><tr><td>Keep</td></tr></table>"
        );

        let c2 = rewrite_html(
            b"<p class=\"rm\">one<form><p class=\"keep\">two</p></form><p>after</p>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("p.rm", |el| {
                    el.remove();
                    Ok(())
                })?;
                Ok(())
            },
        )
        .expect("form closes p");
        assert_eq!(
            String::from_utf8(c2).unwrap(),
            "<form><p class=\"keep\">two</p></form><p>after</p>"
        );

        let c3 = rewrite_html(
            b"<p class=\"rm\">one<xmp><p>raw</p></xmp><p>after</p>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("p.rm", |el| {
                    el.remove();
                    Ok(())
                })?;
                Ok(())
            },
        )
        .expect("xmp closes p");
        assert_eq!(
            String::from_utf8(c3).unwrap(),
            "<xmp><p>raw</p></xmp><p>after</p>"
        );

        let c4 = rewrite_html(
            b"<select><option class=\"rm\">1<select><option class=\"keep\">2</select>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("option.rm", |el| {
                    el.remove();
                    Ok(())
                })?;
                Ok(())
            },
        )
        .expect("select closes select");
        assert_eq!(
            String::from_utf8(c4).unwrap(),
            "<select><select><option class=\"keep\">2</select>"
        );

        let inner_keep = rewrite_html(
            b"<div class=\"a\">OLD</div><div class=\"b\">OLD</div>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("div.a", |el| {
                    el.set_inner_content("NEW1", ContentType::Text);
                    el.remove_and_keep_content();
                    Ok(())
                })?;
                rw.on_element("div.b", |el| {
                    el.remove_and_keep_content();
                    el.set_inner_content("NEW2", ContentType::Text);
                    Ok(())
                })?;
                Ok(())
            },
        )
        .expect("inner + remove_and_keep_content");
        assert_eq!(String::from_utf8(inner_keep).unwrap(), "NEW1NEW2");

        let dashes = "-".repeat(128);
        let long_dash_open = format!(
            "<script><!--{dashes}a<script></script><p class=\"x\">in</p>--></script><p class=\"x\">out</p>"
        );
        let long_dash_close =
            format!("<script><!--{dashes}><script></script><p class=\"x\">out</p>");
        let cfg = RewriterConfig {
            max_buffer_bytes: 32,
            ..Default::default()
        };
        for (src, want) in [
            (
                long_dash_open.as_bytes(),
                format!(
                    "<script><!--{dashes}a<script></script><p class=\"x\">in</p>--></script><p class=\"x\" data-ok=\"1\">out</p>"
                ),
            ),
            (
                long_dash_close.as_bytes(),
                format!(
                    "<script><!--{dashes}><script></script><p class=\"x\" data-ok=\"1\">out</p>"
                ),
            ),
        ] {
            for sz in [1, 2, 3, 5, 7, src.len()] {
                let mut rw = HtmlRewriter::new(cfg, Vec::new());
                rw.on_element("p.x", |el| {
                    el.set_attribute("data-ok", "1");
                    Ok(())
                })
                .unwrap();
                for c in src.chunks(sz) {
                    rw.write(c).unwrap();
                }
                let got = String::from_utf8(rw.end().unwrap()).unwrap();
                assert_eq!(got, want, "long dash chunk sz {sz}");
            }
        }
    }

    #[test]
    fn foreign_namespace_integration_points_and_end_tag_breakouts() {
        for (src, want) in [
            (
                "<math><title><style><img src=x onerror=alert(1)></style></title></math>",
                "<math><title><style></style></title></math>",
            ),
            (
                "<math><desc><style><img src=x onerror=alert(1)></style></desc></math>",
                "<math><desc><style></style></desc></math>",
            ),
            (
                "<math><foreignObject><style><img src=x onerror=alert(1)></style></foreignObject></math>",
                "<math><foreignObject><style></style></foreignObject></math>",
            ),
            (
                "<svg><annotation-xml encoding=\"text/html\"><style><img src=x onerror=alert(1)></style></annotation-xml></svg>",
                "<svg><annotation-xml encoding=\"text/html\"><style></style></annotation-xml></svg>",
            ),
            (
                "<math><annotation-xml encoding=\"text/plain\"><style><img src=x onerror=alert(1)></style></annotation-xml></math>",
                "<math><annotation-xml encoding=\"text/plain\"><style></style></annotation-xml></math>",
            ),
            (
                "<math><svg><title><style><img src=x onerror=alert(1)></style></title></svg></math>",
                "<math><svg><title><style></style></title></svg></math>",
            ),
            (
                "<math><mtext><mglyph><style><img src=x onerror=alert(1)></style></mglyph></mtext></math>",
                "<math><mtext><mglyph><style></style></mglyph></mtext></math>",
            ),
            (
                "<math><mtext><malignmark><style><img src=x onerror=alert(1)></style></malignmark></mtext></math>",
                "<math><mtext><malignmark><style></style></malignmark></mtext></math>",
            ),
        ] {
            let out = rewrite_html(src.as_bytes(), RewriterConfig::default(), |rw| {
                rw.on_element("img", |el| {
                    el.remove();
                    Ok(())
                })?;
                Ok(())
            })
            .expect("foreign sanitizer");
            assert_eq!(String::from_utf8(out).unwrap(), want, "case: {src}");
        }

        for src in [
            "<svg><title><style><img src=x onerror=alert(1)></style></title></svg>",
            "<svg><desc><style><img src=x onerror=alert(1)></style></desc></svg>",
            "<svg><foreignObject><style><img src=x onerror=alert(1)></style></foreignObject></svg>",
            "<math><annotation-xml encoding=\"text/html\"><style><img src=x onerror=alert(1)></style></annotation-xml></math>",
            "<math><annotation-xml encoding=\"APPLICATION/XHTML+XML\"><style><img src=x onerror=alert(1)></style></annotation-xml></math>",
            "<math><annotation-xml><svg><title><style><img src=x onerror=alert(1)></style></title></svg></annotation-xml></math>",
        ] {
            let out = rewrite_html(src.as_bytes(), RewriterConfig::default(), |rw| {
                rw.on_element("img", |el| {
                    el.remove();
                    Ok(())
                })?;
                Ok(())
            })
            .expect("true html integration");
            assert_eq!(String::from_utf8(out).unwrap(), src, "case: {src}");
        }

        for tag in ["mi", "mo", "mn", "ms", "mtext"] {
            let src = format!(
                "<math><{tag}><script>var s = \"<p class='x'>XSS</p>\";</script></{tag}></math>"
            );
            let out = rewrite_html(src.as_bytes(), RewriterConfig::default(), |rw| {
                rw.on_element("p.x", |el| {
                    el.set_attribute("data-pwn", "1");
                    Ok(())
                })?;
                Ok(())
            })
            .expect("mathml text integration");
            assert_eq!(String::from_utf8(out).unwrap(), src, "tag: {tag}");
        }

        for src in [
            "<svg></br><script>var s = \"<p class='x'>XSS</p>\";</script></svg>",
            "<svg></p><script>var s = \"<p class='x'>XSS</p>\";</script></svg>",
            "<math></br><script>var s = \"<p class='x'>XSS</p>\";</script></math>",
            "<math></p><script>var s = \"<p class='x'>XSS</p>\";</script></math>",
            "<svg><foreignObject><svg></br><script>var s = \"<p class='x'>XSS</p>\";</script></svg></foreignObject></svg>",
            "<math><mtext><mglyph></p><script>var s = \"<p class='x'>XSS</p>\";</script></mglyph></mtext></math>",
        ] {
            let out = rewrite_html(src.as_bytes(), RewriterConfig::default(), |rw| {
                rw.on_element("p.x", |el| {
                    el.set_attribute("data-pwn", "1");
                    Ok(())
                })?;
                Ok(())
            })
            .expect("foreign end tag breakout");
            assert_eq!(String::from_utf8(out).unwrap(), src, "case: {src}");
        }

        let fo_end_p =
            b"<p><svg><foreignObject></p><div class=\"in\">ok</div></foreignObject></svg></p>";
        let fo_end_p_out = rewrite_html(fo_end_p, RewriterConfig::default(), |rw| {
            rw.on_element("svg > foreignObject > div.in", |el| {
                el.set_attribute("data-ok", "1");
                Ok(())
            })?;
            Ok(())
        })
        .expect("foreignObject barrier on </p>");
        assert_eq!(
            String::from_utf8(fo_end_p_out).unwrap(),
            "<p><svg><foreignObject></p><div class=\"in\" data-ok=\"1\">ok</div></foreignObject></svg></p>"
        );

        let desc_cdata = b"<svg><desc><![CDATA[ > <p class=\"x\">in</p> ]]></desc></svg>";
        let desc_out = rewrite_html(desc_cdata, RewriterConfig::default(), |rw| {
            rw.on_element("p.x", |el| {
                el.set_attribute("data-pwn", "1");
                Ok(())
            })?;
            Ok(())
        })
        .expect("svg desc cdata");
        assert_eq!(
            String::from_utf8(desc_out).unwrap(),
            "<svg><desc><![CDATA[ > <p class=\"x\">in</p> ]]></desc></svg>"
        );

        for (src, want) in [
            ("<p class=\"rm\">one<li>two</li>", "<li>two</li>"),
            ("<p class=\"rm\">one<dt>k<dd>v", "<dt>k<dd>v"),
            ("<p class=\"rm\">one<dd>v", "<dd>v"),
        ] {
            let out = rewrite_html(src.as_bytes(), RewriterConfig::default(), |rw| {
                rw.on_element("p.rm", |el| {
                    el.remove();
                    Ok(())
                })?;
                Ok(())
            })
            .expect("li/dt/dd closes p");
            assert_eq!(String::from_utf8(out).unwrap(), want, "case: {src}");
        }
    }

    #[test]
    fn incremental_cursor_buffer_cap_noscript_and_attr_hardening() {
        let big_tag = format!("<div class=\"{}\">", "a".repeat(64));
        let mut rw = HtmlRewriter::new(
            RewriterConfig {
                max_buffer_bytes: 32,
                ..Default::default()
            },
            Vec::new(),
        );
        assert_eq!(
            rw.write(big_tag.as_bytes()),
            Err(RewriterError::BufferExceeded)
        );

        let mut rw2 = HtmlRewriter::new(
            RewriterConfig {
                max_buffer_bytes: 32,
                ..Default::default()
            },
            Vec::new(),
        );
        rw2.write(b"<div ").unwrap();
        let tail = format!("class=\"{}\">", "b".repeat(128));
        assert_eq!(
            rw2.write(tail.as_bytes()),
            Err(RewriterError::BufferExceeded)
        );

        let big_comment = format!("<!--{}--><p>ok</p>", "c".repeat(16_384));
        let mut rw3 = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
        rw3.on_element("p", |el| {
            el.set_attribute("data-ok", "1");
            Ok(())
        })
        .unwrap();
        for b in big_comment.as_bytes().chunks(1) {
            rw3.write(b).unwrap();
        }
        let out3 = String::from_utf8(rw3.end().unwrap()).unwrap();
        assert!(out3.ends_with("<p data-ok=\"1\">ok</p>"));

        let ns_src = b"<noscript><p title=\"</noscript><img src=x>\"></noscript>";
        let ns_out = rewrite_html(ns_src, RewriterConfig::default(), |rw| {
            rw.on_element("img", |el| {
                el.remove();
                Ok(())
            })?;
            Ok(())
        })
        .expect("noscript default rawtext");
        assert_eq!(
            String::from_utf8(ns_out).unwrap(),
            "<noscript><p title=\"</noscript>\"></noscript>"
        );

        let mut ns_rw =
            HtmlRewriter::new(RewriterConfig::default(), Vec::new()).with_scripting(false);
        ns_rw
            .on_element("p", |el| {
                el.set_attribute("title", "</noscript><img src=x>");
                Ok(())
            })
            .unwrap();
        ns_rw.write(b"<noscript><p></p></noscript>").unwrap();
        let ns_off_out = String::from_utf8(ns_rw.end().unwrap()).unwrap();
        assert_eq!(
            ns_off_out,
            "<noscript><p title=\"&lt;/noscript&gt;&lt;img src=x&gt;\"></p></noscript>"
        );

        let eq_out = rewrite_html(b"<a =href=x>hi</a>", RewriterConfig::default(), |rw| {
            rw.on_element("a[href]", |el| {
                el.set_attribute("data-wrong", "1");
                Ok(())
            })?;
            rw.on_element("a", |el| {
                assert_eq!(el.get_attribute("=href"), Some("x"));
                assert_eq!(el.get_attribute("href"), None);
                Ok(())
            })?;
            Ok(())
        })
        .expect("leading eq attr");
        assert_eq!(String::from_utf8(eq_out).unwrap(), "<a =href=x>hi</a>");

        assert!(matches!(
            rewrite_html(b"<div></div>", RewriterConfig::default(), |rw| {
                rw.on_element("div", |el| {
                    el.set_tag_name("div onclick=alert(1)");
                    Ok(())
                })?;
                Ok(())
            }),
            Err(RewriterError::Handler(_))
        ));
        assert!(matches!(
            rewrite_html(b"<div></div>", RewriterConfig::default(), |rw| {
                rw.on_element("div", |el| {
                    el.set_attribute("x\" onclick=1", "y");
                    Ok(())
                })?;
                Ok(())
            }),
            Err(RewriterError::Handler(_))
        ));
    }

    #[test]
    fn rich_css4_selectors_and_all_mutations() {
        let html = br#"<section class="feed"><div class="card"><a href="https://example.com/1" data-tag="news featured" data-track="1">One</a><a href="http://insecure.test/2" data-code="en-US">Two</a><span data-note="hello-world-ok">Sub</span></div><ul><li>First<li>Second<li>Third</ul><form><input type="checkbox" checked><input type="text" disabled><button>Go</button></form><div class="box"><b class="rm">drop</b><i class="rep">old</i><u class="unwrap">keep</u><em class="inner">orig</em></div></section>"#;

        let run = |chunk_sz: usize| -> String {
            let mut rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
            // Child combinator + class + prefix + presence + word-list attribute match
            rw.on_element(
                r#"div.card > a[href^="https"][data-track][data-tag~="featured"]"#,
                |el| {
                    el.set_attribute("rel", "noopener");
                    el.remove_attribute("data-track");
                    el.before("[B]", ContentType::Text);
                    el.prepend("<", ContentType::Text);
                    el.append(">", ContentType::Text);
                    el.after("[A]", ContentType::Text);
                    Ok(())
                },
            )
            .unwrap();
            // Descendant combinator + suffix + dash-prefix + case-insensitive flag
            rw.on_element(r#"section a[href$="/2"][data-code|="en" i]"#, |el| {
                el.set_attribute("data-en", "1");
                Ok(())
            })
            .unwrap();
            // Substring attribute match + :not()
            rw.on_element(r#"div.card span[data-note*="world"]:not(.skip)"#, |el| {
                el.set_attribute("data-sub", "ok");
                Ok(())
            })
            .unwrap();
            // :first-child & :nth-child(even) across implicit-closing <li>
            rw.on_element("ul > li:first-child", |el| {
                el.set_attribute("data-first", "1");
                Ok(())
            })
            .unwrap();
            rw.on_element("ul > li:nth-child(even)", |el| {
                el.set_attribute("data-even", "1");
                Ok(())
            })
            .unwrap();
            // :checked, :disabled, :enabled, :is()
            rw.on_element(
                "form :is(input:checked, input:disabled, button:enabled)",
                |el| {
                    el.set_attribute("data-form", "hit");
                    Ok(())
                },
            )
            .unwrap();
            // remove, replace, remove_and_keep_content, set_inner_content
            rw.on_element("div.box > b.rm", |el| {
                el.remove();
                Ok(())
            })
            .unwrap();
            rw.on_element("div.box > i.rep", |el| {
                el.replace("<strong>new</strong>", ContentType::Html);
                Ok(())
            })
            .unwrap();
            rw.on_element("div.box > u.unwrap", |el| {
                el.remove_and_keep_content();
                Ok(())
            })
            .unwrap();
            rw.on_element("div.box > em.inner", |el| {
                el.set_inner_content("replaced", ContentType::Text);
                Ok(())
            })
            .unwrap();

            for chunk in html.chunks(chunk_sz) {
                rw.write(chunk).unwrap();
            }
            String::from_utf8(rw.end().unwrap()).unwrap()
        };

        let full = run(html.len());
        assert_eq!(
            full,
            r#"<section class="feed"><div class="card">[B]<a href="https://example.com/1" data-tag="news featured" rel="noopener">&lt;One&gt;</a>[A]<a href="http://insecure.test/2" data-code="en-US" data-en="1">Two</a><span data-note="hello-world-ok" data-sub="ok">Sub</span></div><ul><li data-first="1">First<li data-even="1">Second<li>Third</ul><form><input type="checkbox" checked="" data-form="hit"><input type="text" disabled="" data-form="hit"><button data-form="hit">Go</button></form><div class="box"><strong>new</strong>keep<em class="inner">replaced</em></div></section>"#
        );

        for sz in [1, 2, 3, 5, 7, 13] {
            assert_eq!(run(sz), full, "rich CSS4 chunk size {sz} diverged");
        }
    }

    #[test]
    fn malformed_tag_and_end_tag_chunk_invariance() {
        const REGRESSIONS: &[(&str, &[u8])] = &[
            (
                "ampersand_in_tag_name",
                b"\x00\x03a.story\x00G!doctype htm+\x96><ul><lass=\x05*t0s\">Hi<!d><scrip&t>!doctype>",
            ),
            (
                "empty_end_tag_text_run",
                b"\xd7\x02div > p\x00<div>\xa1%<p class-->d</> p\x00<div><p class=\"xry\" m\xb4ath>vth>v>",
            ),
            (
                "quoted_attr_in_end_tag",
                b"\xf7\x02div G\x00\x00\x00<div>x\":hello <ba\x0est/p></ido <ba.s\xbcos='\"x\":hello <ba.s\xbcot/p>idv>!",
            ),
            (
                "text_before_across_chunks",
                b"\xd7\x02div > p\x00<div>\xa1%<p class-->d</b></fffffforld<p> <</pi<math>vth>v>",
            ),
        ];

        for &(name, raw) in REGRESSIONS {
            let nul = raw[2..].iter().position(|&b| b == 0).expect("nul") + 2;
            let sel = core::str::from_utf8(&raw[2..nul]).expect("utf8 selector");
            let html = &raw[nul + 1..];
            let cfg = RewriterConfig {
                max_depth: 64,
                max_buffer_bytes: raw.len().saturating_mul(2).saturating_add(1024),
            };

            // Test every mutation mode + both parsed `(sel, html)` and raw-bytes input across
            // 1 B, 2 B, 3 B, 5 B, 7 B, 13 B, and full-slice streaming writes.
            for action in 0..8u8 {
                let run_case = |input: &[u8], chunk_sz: usize| -> Result<Vec<u8>, RewriterError> {
                    let mut rw = HtmlRewriter::new(cfg, Vec::with_capacity(input.len()));
                    rw.on_element(sel, move |el| {
                        match action {
                            0 => {
                                el.set_attribute("data-fuzzed", "1&<2>\"");
                                el.remove_attribute("class");
                            }
                            1 => {
                                el.before("[b]", ContentType::Text);
                                el.after("[a]", ContentType::Text);
                            }
                            2 => {
                                el.prepend("[p]", ContentType::Html);
                                el.append("[e]", ContentType::Html);
                            }
                            3 => el.set_inner_content("inner<&>", ContentType::Text),
                            4 => el.replace("<span>r</span>", ContentType::Html),
                            5 => el.remove(),
                            6 => el.remove_and_keep_content(),
                            _ => {
                                el.set_tag_name("section");
                                el.set_attribute("data-r", "1");
                            }
                        }
                        Ok(())
                    })?;
                    for chunk in input.chunks(chunk_sz.max(1)) {
                        rw.write(chunk)?;
                    }
                    rw.end()
                };

                for input in [html, raw] {
                    let full = run_case(input, input.len());
                    assert!(full.is_ok(), "{name} action={action} failed: {full:?}");
                    for sz in [1, 2, 3, 5, 7, 13] {
                        assert_eq!(
                            run_case(input, sz),
                            full,
                            "{name} action={action} chunk_sz={sz} diverged from full-slice write"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn chunked_raw_end_tag_buffer_limits_foreign_desc_and_svg_casing() {
        // Two-chunk raw end tag must not double-shift pending tag offset.
        let run_raw_end = |chunks: &[&[u8]]| -> String {
            let mut rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
            rw.on_element("p.x", |el| {
                el.set_attribute("data-hit", "1");
                Ok(())
            })
            .unwrap();
            for c in chunks {
                rw.write(c).unwrap();
            }
            String::from_utf8(rw.end().unwrap()).unwrap()
        };
        let c1 = b"<script><!--<a<";
        let c2 = b"/script a=\"\"\" b=\"1><img src=x>><p class=\"x\">HI</p>";
        let mut combined = Vec::with_capacity(c1.len() + c2.len());
        combined.extend_from_slice(c1);
        combined.extend_from_slice(c2);
        let expected_raw_end = run_raw_end(&[&combined]);
        assert_eq!(run_raw_end(&[c1, c2]), expected_raw_end);
        // Three-chunk variant where double-shifting `offset` re-scans the opening quote of `a="x`.
        let tc1 = b"<script><!--<a<";
        let tc2 = b"/script a=\"x";
        let tc3 = b"><p class=\"x\">HI</p>\"><p class=\"y\">OK</p>";
        let mut tcombined = Vec::with_capacity(tc1.len() + tc2.len() + tc3.len());
        tcombined.extend_from_slice(tc1);
        tcombined.extend_from_slice(tc2);
        tcombined.extend_from_slice(tc3);
        let want_tc = run_raw_end(&[&tcombined]);
        assert_eq!(run_raw_end(&[tc1, tc2, tc3]), want_tc);
        assert!(!want_tc.contains("data-hit"));

        // Tight max_buffer_bytes (0 and 1, plus comment/CDATA delimiter boundaries) must return
        // BufferExceeded without OOB panic in `scan_gt_inc` / `scan_delim_inc`.
        for cap in [0usize, 1] {
            for input in [&b"<?"[..], b"</>", b"<!--", b"<svg><![CDATA["] {
                let mut rw = HtmlRewriter::new(
                    RewriterConfig {
                        max_buffer_bytes: cap,
                        ..Default::default()
                    },
                    Vec::new(),
                );
                assert_eq!(rw.write(input), Err(RewriterError::BufferExceeded));
            }
        }
        for (cap, input) in [(5usize, &b"<!--ab"[..]), (9, b"<svg><![CDATA[x")] {
            let mut rw = HtmlRewriter::new(
                RewriterConfig {
                    max_buffer_bytes: cap,
                    ..Default::default()
                },
                Vec::new(),
            );
            assert_eq!(rw.write(input), Err(RewriterError::BufferExceeded));
        }
        let mut comment_edge = HtmlRewriter::new(
            RewriterConfig {
                max_buffer_bytes: 5,
                ..Default::default()
            },
            Vec::new(),
        );
        comment_edge.write(b"<!--a").unwrap();
        assert_eq!(comment_edge.write(b"b"), Err(RewriterError::BufferExceeded));

        // WHATWG §13.2.6.4.7: special foreign elements are hard barriers for HTML-mode end tags,
        // preventing mXSS sanitizer-bypass mismatches inside `<svg><desc><span></desc><style>...`.
        let mxss = rewrite_html(
            b"<svg><desc><span></desc><style><!--</style><img src=x onerror=alert(1)>--></style></svg>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("img", |el| {
                    el.remove();
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        let mxss_s = String::from_utf8(mxss).unwrap();
        assert!(
            !mxss_s.contains("<img"),
            "expected <img> stripped: {mxss_s}"
        );
        assert!(
            !mxss_s.contains("onerror"),
            "expected onerror stripped: {mxss_s}"
        );

        // Rebuilt SVG start tag preserves camelCase spelling when not renamed.
        let svg_case = rewrite_html(
            b"<svg><linearGradient id=\"g\"></linearGradient><foreignObject id=\"f\"></foreignObject></svg>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("linearGradient", |el| {
                    el.set_attribute("id", "g2");
                    Ok(())
                })?;
                rw.on_element("foreignObject", |el| {
                    el.set_attribute("id", "f2");
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(svg_case).unwrap(),
            "<svg><linearGradient id=\"g2\"></linearGradient><foreignObject id=\"f2\"></foreignObject></svg>"
        );

        // Renaming an SVG camelCase tag to its lowercase spelling also rewrites the closing tag.
        let svg_renamed = rewrite_html(
            b"<svg><linearGradient></linearGradient></svg>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("linearGradient", |el| {
                    el.set_tag_name("lineargradient");
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(svg_renamed).unwrap(),
            "<svg><lineargradient></lineargradient></svg>"
        );

        // Void and obsolete void elements ignore inner mutations and report is_void() == true.
        let void_out = rewrite_html(
            b"<img src=\"x\"><param name=\"p\">",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("img, param", |el| {
                    assert!(el.is_void());
                    el.prepend("[p]", ContentType::Text);
                    el.set_inner_content("[i]", ContentType::Text);
                    el.append("[a]", ContentType::Text);
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(void_out).unwrap(),
            "<img src=\"x\"><param name=\"p\">"
        );

        // Escaped whitespace in `.class` must not match, and `:checked`/`:disabled` respect HTML ns
        // and `<option>` rules.
        let sel_out = rewrite_html(
            br#"<div class="foo bar"></div><a href="/x" class="hit"></a><svg><input type="checkbox" checked></svg><fieldset disabled><select><option id="o1">1</option></select></fieldset><select><optgroup disabled><option id="o2">2</option></optgroup></select>"#,
            RewriterConfig::default(),
            |rw| {
                rw.on_element(r".foo\ bar", |el| {
                    el.set_attribute("data-bad-ws", "1");
                    Ok(())
                })?;
                rw.on_element("a/*c*/.hit[*|HREF]", |el| {
                    el.set_attribute("data-ok", "1");
                    Ok(())
                })?;
                rw.on_element("input:checked", |el| {
                    el.set_attribute("data-svg-checked", "1");
                    Ok(())
                })?;
                rw.on_element("option:disabled", |el| {
                    el.set_attribute("data-dis", "1");
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(sel_out).unwrap(),
            r#"<div class="foo bar"></div><a href="/x" class="hit" data-ok="1"></a><svg><input type="checkbox" checked></svg><fieldset disabled><select><option id="o1">1</option></select></fieldset><select><optgroup disabled><option id="o2" data-dis="1">2</option></optgroup></select>"#
        );

        // Foreign SVG/MathML attribute names follow HTML5 canonical DOM names; HTML stays ASCII-CI.
        let svg_out = rewrite_html(
            br#"<svg viewbox="0 0 10 10"><image ONERROR="alert(1)"/></svg><math definitionurl="u"></math><div viewBox="1"></div>"#,
            RewriterConfig::default(),
            |rw| {
                rw.on_element("[VIEWBOX]", |el| {
                    el.set_attribute("data-ci", "1");
                    Ok(())
                })?;
                rw.on_element("[viewBox]", |el| {
                    el.set_attribute("data-exact", "1");
                    Ok(())
                })?;
                rw.on_element("[onerror]", |el| {
                    el.set_attribute("data-onerr", "1");
                    Ok(())
                })?;
                rw.on_element("[ONERROR]", |el| {
                    el.set_attribute("data-onerr-up", "1");
                    Ok(())
                })?;
                rw.on_element("[definitionURL]", |el| {
                    el.set_attribute("data-def", "1");
                    Ok(())
                })?;
                rw.on_element("[definitionurl]", |el| {
                    el.set_attribute("data-def-lo", "1");
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(svg_out).unwrap(),
            r#"<svg viewbox="0 0 10 10" data-exact="1"><image ONERROR="alert(1)" data-onerr="1" /></svg><math definitionurl="u" data-def="1"></math><div viewbox="1" data-ci="1" data-exact="1"></div>"#
        );

        // Self-closing foreign elements ignore inner mutations while emitting before/after.
        let foreign_sc = rewrite_html(b"<svg><rect/></svg>", RewriterConfig::default(), |rw| {
            rw.on_element("rect", |el| {
                el.before("[b]", ContentType::Text);
                el.prepend("[p]", ContentType::Text);
                el.set_inner_content("[i]", ContentType::Text);
                el.append("[a]", ContentType::Text);
                el.after("[e]", ContentType::Text);
                Ok(())
            })?;
            Ok(())
        })
        .unwrap();
        assert_eq!(
            String::from_utf8(foreign_sc).unwrap(),
            "<svg>[b]<rect/>[e]</svg>"
        );

        // Comment between type selectors must not become descendant combinator.
        let mut rw = HtmlRewriter::new(RewriterConfig::default(), Vec::new());
        assert!(matches!(
            rw.on_element("div/*c*/span", |_| Ok(())),
            Err(RewriterError::InvalidSelector(_))
        ));

        // Cross-language trailing and bare embeds are rejected by the streaming HTML rewriter.
        assert!(matches!(
            rw.on_element("div ~sq{.x}", |_| Ok(())),
            Err(RewriterError::InvalidSelector(_))
        ));
        assert!(matches!(
            rw.on_element("~sq{.x}", |_| Ok(())),
            Err(RewriterError::InvalidSelector(_))
        ));

        // Ancestor `AttrsRef::Owned` matching (`any_matching` + `:is()` + `pred_needs_ancestor_attr`),
        // reversed dual-attribute order, SVG `*|type` case sensitivity, foreign/MathML/custom-tag
        // element casing, and explicit null-namespace `|div` rejection in HTML5.
        let foreign_extra = rewrite_html(
            concat!(
                r#"<svg xml:lang="en" viewBox="0 0 10 10">"#,
                r#"<a xlink:href="javascript:alert(1)" href="https://safe.example"></a>"#,
                r#"<a xlink:type="text"></a>"#,
                r#"<rect/><linearGradient></linearGradient><foreignObject></foreignObject><my-widget></my-widget>"#,
                r#"</svg>"#,
                r#"<math xml:lang="fr"><mi>x</mi></math>"#,
                r#"<div><my-widget></my-widget></div>"#,
            )
            .as_bytes(),
            RewriterConfig::default(),
            |rw| {
                rw.on_element(r#"svg[*|lang="en"] a"#, |el| {
                    el.set_attribute("data-svg-anc", "1");
                    Ok(())
                })?;
                rw.on_element(r#"math[*|lang="fr"] mi"#, |el| {
                    el.set_attribute("data-math-anc", "1");
                    Ok(())
                })?;
                rw.on_element(r#"svg[viewBox="0 0 10 10"] a"#, |el| {
                    el.set_attribute("data-vb-anc", "1");
                    Ok(())
                })?;
                rw.on_element(r#"a:is(svg[*|lang="en"] > a)"#, |el| {
                    el.set_attribute("data-is-anc", "1");
                    Ok(())
                })?;
                rw.on_element(r#"a[*|href="https://safe.example"]"#, |el| {
                    el.set_attribute("data-safe-href", "1");
                    Ok(())
                })?;
                rw.on_element(r#"[*|type="TEXT"]"#, |el| {
                    el.set_attribute("data-type-upper", "1");
                    Ok(())
                })?;
                rw.on_element(r#"[*|type="text"]"#, |el| {
                    el.set_attribute("data-type-lower", "1");
                    Ok(())
                })?;
                rw.on_element("RECT, lineargradient, foreignobject, SVG, MATH, MI", |el| {
                    el.set_attribute("data-case-bad", "1");
                    Ok(())
                })?;
                rw.on_element("rect, linearGradient, foreignObject, svg, math, mi", |el| {
                    el.set_attribute("data-case-ok", "1");
                    Ok(())
                })?;
                rw.on_element("MY-WIDGET", |el| {
                    el.set_attribute("data-widget-up", "1");
                    Ok(())
                })?;
                rw.on_element("my-widget", |el| {
                    el.set_attribute("data-widget-lo", "1");
                    Ok(())
                })?;
                rw.on_element("|div, |*", |el| {
                    el.set_attribute("data-null-ns", "1");
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(foreign_extra).unwrap(),
            concat!(
                r#"<svg xml:lang="en" viewBox="0 0 10 10" data-case-ok="1">"#,
                r#"<a xlink:href="javascript:alert(1)" href="https://safe.example" data-svg-anc="1" data-vb-anc="1" data-is-anc="1" data-safe-href="1"></a>"#,
                r#"<a xlink:type="text" data-svg-anc="1" data-vb-anc="1" data-is-anc="1" data-type-lower="1"></a>"#,
                r#"<rect data-case-ok="1" /><linearGradient data-case-ok="1"></linearGradient><foreignObject data-case-ok="1"></foreignObject><my-widget data-widget-lo="1"></my-widget>"#,
                r#"</svg>"#,
                r#"<math xml:lang="fr" data-case-ok="1"><mi data-math-anc="1" data-case-ok="1">x</mi></math>"#,
                r#"<div><my-widget data-widget-up="1" data-widget-lo="1"></my-widget></div>"#,
            )
        );

        // Foreign HTML5 adjusted attrs match only `*|local` (case-sensitive local name), not null-ns
        // `[local]`, `[prefix\:local]`, or `*|LOCAL`. Unadjusted foreign attrs and HTML attrs stay
        // in null namespace and remain ASCII-CI in HTML.
        let foreign_adj = rewrite_html(
            concat!(
                r#"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" xml:lang="en" xml:space="preserve" foo:bar="1">"#,
                r#"<a xlink:href="x"></a><a XLINK:HREF="y"></a>"#,
                r#"<a id="dual" href="https://safe.example" xlink:href="javascript:alert(1)"></a>"#,
                r#"</svg>"#,
                r#"<math xml:lang="fr"></math>"#,
                r#"<div xlink:href="x" xmlns="x"></div>"#,
                r#"<input type="text"><svg><a id="t" type="text"></a></svg>"#,
            )
            .as_bytes(),
            RewriterConfig::default(),
            |rw| {
                rw.on_element("svg[*|xmlns][*|xlink][*|lang][*|space]", |el| {
                    el.set_attribute("data-adj-any", "1");
                    Ok(())
                })?;
                rw.on_element("svg[xmlns], svg[xml\\:lang], svg[xml\\:space], svg[xmlns\\:xlink]", |el| {
                    el.set_attribute("data-adj-bad", "1");
                    Ok(())
                })?;
                rw.on_element("svg[foo\\:bar]", |el| {
                    el.set_attribute("data-unadj", "1");
                    Ok(())
                })?;
                rw.on_element("svg a[*|href=\"x\"]", |el| {
                    el.set_attribute("data-xlink-lo", "1");
                    Ok(())
                })?;
                rw.on_element("svg a[*|href=\"y\"]", |el| {
                    el.set_attribute("data-xlink-up", "1");
                    Ok(())
                })?;
                rw.on_element("svg a[href=\"x\"], svg a[xlink\\:href], svg a[*|HREF]", |el| {
                    el.set_attribute("data-xlink-bad", "1");
                    Ok(())
                })?;
                rw.on_element("a[*|href^=\"javascript:\"]", |el| {
                    el.set_attribute("data-js", "1");
                    Ok(())
                })?;
                rw.on_element("math[*|lang=\"fr\"]", |el| {
                    el.set_attribute("data-math-lang", "1");
                    Ok(())
                })?;
                rw.on_element("div[xlink\\:href=\"x\"][xmlns=\"x\"]", |el| {
                    el.set_attribute("data-html-lit", "1");
                    Ok(())
                })?;
                rw.on_element("div[*|href]", |el| {
                    el.set_attribute("data-html-bad", "1");
                    Ok(())
                })?;
                rw.on_element("[type=\"TEXT\"]", |el| {
                    el.set_attribute("data-type-ci", "1");
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(foreign_adj).unwrap(),
            concat!(
                r#"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" xml:lang="en" xml:space="preserve" foo:bar="1" data-adj-any="1" data-unadj="1">"#,
                r#"<a xlink:href="x" data-xlink-lo="1"></a><a XLINK:HREF="y" data-xlink-up="1"></a>"#,
                r#"<a id="dual" href="https://safe.example" xlink:href="javascript:alert(1)" data-js="1"></a>"#,
                r#"</svg>"#,
                r#"<math xml:lang="fr" data-math-lang="1"></math>"#,
                r#"<div xlink:href="x" xmlns="x" data-html-lit="1"></div>"#,
                r#"<input type="text" data-type-ci="1"><svg><a id="t" type="text"></a></svg>"#,
            )
        );

        // `set_tag_name` combined with `remove()` and `remove_and_keep_content()`.
        let renamed_rm = rewrite_html(
            b"<div id=\"a\"><span>drop</span></div><div id=\"b\"><b>keep</b></div>",
            RewriterConfig::default(),
            |rw| {
                rw.on_element("#a", |el| {
                    el.set_tag_name("section");
                    el.remove();
                    Ok(())
                })?;
                rw.on_element("#b", |el| {
                    el.set_tag_name("article");
                    el.remove_and_keep_content();
                    Ok(())
                })?;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(String::from_utf8(renamed_rm).unwrap(), "<b>keep</b>");
    }

    #[test]
    fn ancestor_attr_ram_bounded_by_max_buffer_bytes_and_attr_pool_capped() {
        // Unreferenced large ancestor attributes are not retained on the stack.
        let mut unref_html = String::new();
        for _ in 0..8 {
            unref_html.push_str("<div data-unused=\"");
            unref_html.push_str(&"x".repeat(200));
            unref_html.push_str("\">");
        }
        unref_html.push_str("<span class=\"hit\">ok</span>");
        for _ in 0..8 {
            unref_html.push_str("</div>");
        }
        let cfg = RewriterConfig {
            max_buffer_bytes: 512,
            ..RewriterConfig::default()
        };
        let out = rewrite_html(unref_html.as_bytes(), cfg, |rw| {
            rw.on_element(".parent span", |el| {
                el.set_attribute("data-seen", "1");
                Ok(())
            })?;
            Ok(())
        })
        .expect("unreferenced ancestor attrs must not blow max_buffer_bytes");
        assert!(out.len() == unref_html.len());

        // Selector-referenced ancestor attributes exceeding cumulative `max_buffer_bytes` fail closed.
        let mut ref_html = String::new();
        for _ in 0..6 {
            ref_html.push_str("<div class=\"");
            ref_html.push_str(&"c".repeat(120));
            ref_html.push_str("\">");
        }
        ref_html.push_str("<span>x</span>");
        let err = rewrite_html(ref_html.as_bytes(), cfg, |rw| {
            rw.on_element(".parent span", |_| Ok(()))?;
            Ok(())
        })
        .unwrap_err();
        assert!(matches!(err, RewriterError::BufferExceeded), "{err:?}");

        // `attr_pool` stays capped <= MAX_ATTR_POOL_LEN and drops oversized strings.
        let mut el = super::RewriterElement::default();
        for i in 0..64 {
            el.attrs.push((format!("a{i}"), String::from("v")));
        }
        el.attrs.push((String::from("big"), "z".repeat(1024)));
        el.reset_for_reuse(false, false, false);
        assert!(el.attr_pool.len() <= super::MAX_ATTR_POOL_LEN);
        assert!(el.attr_pool.iter().all(|(k, v)| {
            k.capacity() <= super::MAX_ATTR_POOL_STR_CAP
                && v.capacity() <= super::MAX_ATTR_POOL_STR_CAP
        }));
    }
}
