//! Direct single-pass, zero-CST XML 1.0 + Namespaces parser producing a document-order Markup
//! [`TreeTape`] and optional [`TreeFacts`] via [`XmlParser`] with [`TapePolicy`].

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;
use core::marker::PhantomData;

use super::cst::ns::{NsScopeStack, finalize_xml_tape, intern_ns_uri};
use super::cst::parse::{
    ContEv, DocEv, F_IN_BUF, F_N_ASC, F_N_COL, F_V_ASC, ParseCtx, ParsedAttr, Span, TH_APRES,
    TH_ASC, TH_COL, TH_EMPTY, TH_EPRES, TH_XMLNS, TagHead, TrailEv, XmlEnc, XmlModePolicy,
    XmlParser, scan_comment_end, scan_text_end, scan_trailing, sealed, skip_ws,
};
use super::cst::{MAX_XML_DEPTH, decode_xml_cdata_into, decode_xml_text_into, is_xml_ws};
use crate::model::diag::{CstLimitError, EditError as EE};
use crate::model::facts::{FactKind, FactSpan, NamespaceId, NamespaceTable, NsBinding, TreeFacts};
use crate::model::{
    DemandSink, NodeKind as NK, NodeRole as NR, SinkAction, TapeSink, TreeTape, hash_name16,
    node_flags as TF, node_ns, pack_element_lo, pack_span_meta,
};

/// Policy governing how XML mixed content (elements containing both non-whitespace text and
/// child elements) is projected when reading XML into a [`TreeTape`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum XmlMixedMode {
    /// Default mode. When no other object-projection options (`arrays`, `with_attrs`) are set,
    /// preserves the canonical document-order Markup [`TreeTape`] (`Document`/`Element`/`Attr`/
    /// `Text`). When projecting to an object/array [`TreeTape`], emits non-whitespace text runs
    /// under `"#text"` (string for a single run, array of strings for multiple runs) alongside
    /// child element keys.
    #[default]
    Preserve,
    /// Flatten mixed-content elements (elements having both non-whitespace text and child
    /// elements) into a single concatenated text string combining all descendant text in
    /// document order. When `with_attrs` is enabled and the element carries attributes, emits
    /// `{ "@attr": ..., "#text": "<concatenated>" }`.
    Text,
    /// Project mixed-content elements as an ordered array of single-key segment objects
    /// preserving exact document interleaving: `{ "#text": "..." }` for text runs and
    /// `{ "<tag>": <child> }` for child elements. When `with_attrs` is enabled and the element
    /// carries attributes, wraps the segment array under `"#children"` alongside the `"@attr"`
    /// keys.
    Structured,
}

/// Configuration options for parsing XML 1.0 + Namespaces documents into [`TreeTape`].
///
/// [`XmlReadOptions::default()`] takes the zero-overhead single-pass Markup [`TreeTape`] path
/// identical to [`parse_xml_to_tape`]. Enabling `arrays`, `with_attrs`, or a non-`Preserve`
/// `mixed_mode` projects the validated XML document into a canonical object/array [`TreeTape`]
/// (`{ "<root>": ... }`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XmlReadOptions {
    /// Element tag names forced to always project as arrays (`[...]`) even when only a single
    /// occurrence appears under a parent.
    pub arrays: Vec<String>,
    /// Policy for elements containing both non-whitespace text and child elements.
    pub mixed_mode: XmlMixedMode,
    /// When `true`, materialize XML attributes as `"@<name>"` keys on projected element objects.
    pub with_attrs: bool,
    /// Maximum XML element nesting depth (default: [`MAX_XML_DEPTH`]).
    pub max_depth: usize,
}

impl Default for XmlReadOptions {
    #[inline]
    fn default() -> Self {
        Self {
            arrays: Vec::new(),
            mixed_mode: XmlMixedMode::Preserve,
            with_attrs: false,
            max_depth: MAX_XML_DEPTH,
        }
    }
}

impl XmlReadOptions {
    #[inline]
    fn is_default_markup(&self) -> bool {
        self.arrays.is_empty() && self.mixed_mode == XmlMixedMode::Preserve && !self.with_attrs
    }

    #[inline]
    fn is_forced_array(&self, tag: &[u8]) -> bool {
        self.arrays.iter().any(|name| name.as_bytes() == tag)
    }
}

/// Parses UTF-8 XML 1.0 + Namespaces `src` directly into a document-order Markup [`TreeTape`]
/// and optional [`TreeFacts`] without building a CST, enforcing [`MAX_XML_DEPTH`].
///
/// Produces identical tape nodes, namespace scopes, semantic facts, and error verdicts as
/// [`super::cst::parse_xml_cst`] followed by [`super::cst::project_xml_tape`], except that
/// depth overflow returns [`CstLimitError::DepthExceeded`] (whereas `parse_xml_cst` keeps
/// [`CstLimitError::NodeLimitExceeded`]).
pub fn parse_xml_to_tape(src: &[u8]) -> Result<(TreeTape<'_>, Option<TreeFacts>), EE> {
    parse_xml_tape_with_options(src, &XmlReadOptions::default())
}

/// Parses UTF-8 XML 1.0 + Namespaces `src` into a [`TreeTape`] and optional [`TreeFacts`]
/// according to `opts`.
///
/// When `opts` uses default projection settings (`arrays` empty, `mixed_mode == Preserve`,
/// `with_attrs == false`), runs the zero-overhead single-pass Markup [`TreeTape`] parser
/// identical to [`parse_xml_to_tape_with_depth`]. Otherwise validates and parses XML with the
/// same strict XML 1.0 + Namespaces parser and projects the document into an object/array
/// [`TreeTape`] (`{ "<root>": ... }`) honoring `arrays`, `mixed_mode`, and `with_attrs`.
pub fn parse_xml_tape_with_options<'a>(
    src: &'a [u8],
    opts: &XmlReadOptions,
) -> Result<(TreeTape<'a>, Option<TreeFacts>), EE> {
    if opts.is_default_markup() {
        return parse_xml_to_tape_with_depth(src, opts.max_depth);
    }
    let (markup, _) = parse_xml_to_tape_with_depth(src, opts.max_depth)?;
    let tape = project_markup_with_options(&markup, src, opts)?;
    Ok((tape, None))
}

/// Strictly validates UTF-8 XML 1.0 + Namespaces `src` without allocating a CST, tape, or facts,
/// enforcing [`MAX_XML_DEPTH`].
pub fn validate_xml(src: &[u8]) -> Result<(), EE> {
    validate_xml_with_depth(src, MAX_XML_DEPTH)
}

/// Strictly validates UTF-8 XML 1.0 + Namespaces `src` without allocating a CST, tape, or facts,
/// enforcing `max_depth`.
pub fn validate_xml_with_depth(src: &[u8], max_depth: usize) -> Result<(), EE> {
    validate_xml_with_depth_offset(src, max_depth).map_err(|(e, _)| e)
}

pub(crate) fn validate_xml_with_depth_offset(
    src: &[u8],
    max_depth: usize,
) -> Result<(), (EE, usize)> {
    XmlParser::<ValidatePolicy<'_>>::new(src, max_depth, XmlEnc::Utf8 { has_bom: false }, 16)
        .parse_document_with_offset()
        .map(|_| ())
}

/// Parses UTF-8 XML 1.0 + Namespaces `src` directly into a [`TreeTape`] and optional
/// [`TreeFacts`] without building a CST, enforcing `max_depth`.
pub fn parse_xml_to_tape_with_depth(
    src: &[u8],
    max_depth: usize,
) -> Result<(TreeTape<'_>, Option<TreeFacts>), EE> {
    parse_xml_to_tape_with_depth_offset(src, max_depth).map_err(|(e, _)| e)
}

pub(crate) fn parse_xml_to_tape_with_depth_offset(
    src: &[u8],
    max_depth: usize,
) -> Result<(TreeTape<'_>, Option<TreeFacts>), (EE, usize)> {
    parse_xml_to_tape_with_limits_offset(src, max_depth, None)
}

/// Parses UTF-8 XML 1.0 + Namespaces `src` directly into a [`TreeTape`] and optional
/// [`TreeFacts`] without building a CST, enforcing both `max_depth` and an optional `max_nodes`
/// cap during parsing, returning the failing byte offset alongside any error.
pub(crate) fn parse_xml_to_tape_with_limits_offset(
    src: &[u8],
    max_depth: usize,
    max_nodes: Option<usize>,
) -> Result<(TreeTape<'_>, Option<TreeFacts>), (EE, usize)> {
    let mut sink = match max_nodes {
        Some(limit) => TapeSink::with_max_nodes(src, limit),
        None => TapeSink::with_capacity(src, (src.len() >> 4).min(32_768)),
    };
    let regs = sink.init_regs();
    let st = TapeState {
        src,
        sink,
        regs,
        aux: TapeAux {
            max_nodes: max_nodes.map_or(u32::MAX, |n| n.min(u32::MAX as usize) as u32),
            ..TapeAux::default()
        },
    };
    let done = XmlParser::<TapePolicy<'_>>::new(st, max_depth, XmlEnc::Utf8 { has_bom: false }, 16)
        .parse_document_with_offset()?;
    finalize_xml_tape(
        done.sink,
        done.regs,
        done.aux.facts,
        done.aux.scopes,
        src.len() as u64,
    )
    .map_err(|e| (e, 0))
}

struct TapePolicy<'a>(PhantomData<&'a [u8]>);
impl sealed::Sealed for TapePolicy<'_> {}

struct TapeAux {
    nodes: u32,
    max_nodes: u32,
    facts: TreeFacts,
    ns_stack: Vec<NsBinding>,
    scopes: Vec<(u32, u32, Vec<NsBinding>)>,
    text_span: Option<(usize, usize, bool, bool)>,
    text_buf_start: Option<usize>,
    cdata: Vec<FactSpan>,
    text_buf: Vec<u8>,
    comments: Vec<Span>,
}

impl Default for TapeAux {
    fn default() -> Self {
        Self {
            nodes: 0,
            max_nodes: u32::MAX,
            facts: TreeFacts::default(),
            ns_stack: Vec::new(),
            scopes: Vec::new(),
            text_span: None,
            text_buf_start: None,
            cdata: Vec::new(),
            text_buf: Vec::new(),
            comments: Vec::new(),
        }
    }
}

struct TapeState<'a> {
    src: &'a [u8],
    sink: TapeSink<'a>,
    regs: <TapeSink<'a> as DemandSink>::Regs,
    aux: TapeAux,
}

#[inline(always)]
const fn fl_if(c: bool, b: u16) -> u16 {
    if c { b } else { 0 }
}

impl<'a> TapeState<'a> {
    #[inline(always)]
    fn chk(&mut self, (r, a): (<TapeSink<'a> as DemandSink>::Regs, SinkAction)) -> Result<(), EE> {
        self.regs = r;
        (a == SinkAction::Continue)
            .then_some(())
            .ok_or(EE::Limit(CstLimitError::NodeLimitExceeded))
    }
    #[inline(always)]
    fn next_idx(&mut self) -> Result<u32, EE> {
        let i = self.aux.nodes;
        if i >= self.aux.max_nodes {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        self.aux.nodes = i + 1;
        Ok(i)
    }
    #[inline(always)]
    fn emit(&mut self, lo: u64, l: usize, k: NK, role: NR, fl: u16) -> Result<u32, EE> {
        let i = self.next_idx()?;
        let r = self.sink.on_scalar(self.regs, lo, l as u32, k, role, fl);
        self.chk(r)?;
        Ok(i)
    }
    #[inline(always)]
    fn emit_meta(&mut self, s: Span, k: NK, role: NR, fl: u16, ns: u8, h: u16) -> Result<(), EE> {
        self.emit(pack_span_meta(s.0 as u64, ns, h), s.1 - s.0, k, role, fl)
            .map(|_| ())
    }
    #[inline(always)]
    fn emit_attr(
        &mut self,
        buf: &[u8],
        &(nm, vl, af, _): &ParsedAttr<()>,
        ns: u8,
        h: u16,
    ) -> Result<(), EE> {
        self.emit_meta(
            nm,
            NK::String,
            NR::Key,
            fl_if((af & F_N_ASC) != 0, TF::PURE_ASCII),
            ns,
            h,
        )?;
        let fl =
            fl_if((af & F_V_ASC) != 0, TF::PURE_ASCII) | fl_if(ns == node_ns::HTML, TF::IS_HTML_NS);
        if (af & F_IN_BUF) != 0 {
            let vi = self.next_idx()?;
            let r = self
                .sink
                .on_scalar_bytes(self.regs, &buf[vl.0..vl.1], NK::Attr, NR::Value, fl);
            self.chk(r)?;
            self.sink.set_node_meta(self.regs, vi, ns, h);
            Ok(())
        } else {
            self.emit_meta(vl, NK::Attr, NR::Value, fl, ns, h)
        }
    }
    #[inline]
    fn emit_comment(&mut self, s: usize, l: usize) -> Result<(), EE> {
        self.emit(
            s as u64,
            l,
            NK::Comment,
            NR::Value,
            fl_if(self.src[s..s + l].is_ascii(), TF::PURE_ASCII),
        )
        .map(|_| ())
    }
    #[inline(always)]
    fn close_scope(&mut self, elem_idx: u32, ns_lo: u32) {
        if self.aux.ns_stack.len() > ns_lo as usize {
            let b = self.aux.ns_stack.split_off(ns_lo as usize);
            self.aux.scopes.push((elem_idx, self.aux.nodes, b));
        }
    }
    #[inline(always)]
    fn push_text(
        &mut self,
        lo: usize,
        hi: usize,
        asc: bool,
        amp_cr: bool,
        ws: bool,
    ) -> Result<(), EE> {
        if !(self.aux.text_span.is_some() || self.aux.text_buf_start.is_some() || amp_cr) {
            if self.src.get(hi + 1) != Some(&b'!') {
                let fl = fl_if(asc, TF::PURE_ASCII) | fl_if(ws, TF::IS_WS_ONLY);
                return self
                    .emit(lo as u64, hi - lo, NK::Text, NR::Value, fl)
                    .map(|_| ());
            }
            self.aux.text_span = Some((lo, hi - lo, asc, ws));
        } else {
            self.promote_text(lo);
            decode_xml_text_into(&self.src[lo..hi], &mut self.aux.text_buf)?;
        }
        Ok(())
    }
    #[inline(always)]
    fn flush_text(&mut self, pos: &mut usize) -> Result<(), EE> {
        if let Some((o, l, asc, ws)) = self.aux.text_span.take() {
            return self
                .emit(
                    o as u64,
                    l,
                    NK::Text,
                    NR::Value,
                    fl_if(asc, TF::PURE_ASCII) | fl_if(ws, TF::IS_WS_ONLY),
                )
                .map(|_| ())
                .inspect_err(|err| {
                    if matches!(err, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                        *pos = o;
                    }
                });
        }
        if let Some(o) = self.aux.text_buf_start.take() {
            return self.flush_buffered_text().inspect_err(|err| {
                if matches!(err, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                    *pos = o;
                }
            });
        }
        Ok(())
    }
    #[cold]
    fn flush_buffered_text(&mut self) -> Result<(), EE> {
        let idx = self.next_idx()?;
        for span in self.aux.cdata.drain(..) {
            self.aux.facts.push(idx, FactKind::XmlCdata(span));
        }
        let fl = fl_if(self.aux.text_buf.is_ascii(), TF::PURE_ASCII)
            | fl_if(
                self.aux.text_buf.iter().all(|&b| is_xml_ws(b)),
                TF::IS_WS_ONLY,
            );
        let r = self
            .sink
            .on_scalar_bytes(self.regs, &self.aux.text_buf, NK::Text, NR::Value, fl);
        self.aux.text_buf.clear();
        self.chk(r)
    }
    #[cold]
    fn promote_text(&mut self, lo: usize) {
        if self.aux.text_buf_start.is_none() {
            self.aux.text_buf.clear();
            let start = if let Some((o, l, _, _)) = self.aux.text_span.take() {
                self.aux.text_buf.extend_from_slice(&self.src[o..o + l]);
                o
            } else {
                lo
            };
            self.aux.text_buf_start = Some(start);
        }
    }
    #[cold]
    fn collect_ns(
        &mut self,
        ns: &NsScopeStack,
        name: Span,
        attrs: &[ParsedAttr<()>],
        buf: &[u8],
    ) -> (usize, u8, u16) {
        let mut cnt = 0usize;
        for &(nm, vl, af, _) in attrs {
            let an = &self.src[nm.0..nm.1];
            if an.starts_with(b"xmlns")
                && let Some(dp) = NamespaceTable::xmlns_prefix(an)
            {
                let av = if (af & F_IN_BUF) != 0 {
                    &buf[vl.0..vl.1]
                } else {
                    &self.src[vl.0..vl.1]
                };
                let t = self.aux.facts.namespaces_mut();
                let (prefix, uri) = (t.intern_prefix(dp), t.intern_uri(av));
                self.aux.ns_stack.push(NsBinding { prefix, uri });
            } else {
                cnt += 1;
            }
        }
        let (pfx, local) = NamespaceTable::split_qname(&self.src[name.0..name.1]);
        let uri = if pfx.is_empty() {
            ns.resolve_default()
        } else {
            ns.resolve_prefix(pfx)
        };
        (
            cnt,
            intern_ns_uri(&mut self.aux.facts, uri),
            hash_name16(local),
        )
    }
}

impl<'a> XmlModePolicy for TapePolicy<'a> {
    const FAST_PATH: bool = true;
    const DEPTH_ERR: CstLimitError = CstLimitError::DepthExceeded;
    type Sink = TapeState<'a>;
    type AttrExtra = ();
    type FrameExtra = (u32, u32);

    #[inline(always)]
    fn bytes(s: &Self::Sink) -> &[u8] {
        s.src
    }
    #[inline(always)]
    fn doc(s: &mut Self::Sink, pos: &mut usize, ev: DocEv) -> Result<(), EE> {
        match ev {
            DocEv::Start(_) => Ok(()),
            DocEv::Decl(lo, _) => {
                let res = (|| -> Result<(), EE> {
                    let _ = s.next_idx()?;
                    let r = s.sink.on_open(s.regs, lo as u64, NK::Document, NR::Value);
                    s.chk(r)
                })();
                if let Err(err) = res {
                    if matches!(err, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                        *pos = lo;
                    }
                    return Err(err);
                }
                scan_trailing::<Self>(s, pos)
            }
            DocEv::NoDecl => {
                loop {
                    skip_ws(s.src, pos);
                    if !s.src[*pos..].starts_with(b"<!--") {
                        break;
                    }
                    let end = scan_comment_end(s.src, *pos)?;
                    s.aux.comments.push((*pos + 4, end - *pos - 7));
                    *pos = end;
                }
                if *pos >= s.src.len() || s.src[*pos..].starts_with(b"<!") {
                    return Err(EE::SyntaxError);
                }
                let _ = s.next_idx()?;
                let r = s.sink.on_open(s.regs, *pos as u64, NK::Document, NR::Value);
                s.chk(r)?;
                for i in 0..s.aux.comments.len() {
                    let (cs, cl) = s.aux.comments[i];
                    if let Err(e) = s.emit_comment(cs, cl) {
                        if matches!(e, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                            *pos = cs - 4;
                        }
                        return Err(e);
                    }
                }
                s.aux.comments.clear();
                Ok(())
            }
            DocEv::End(_) => {
                let r = s.sink.on_close(s.regs, s.src.len() as u64, NK::Document);
                s.chk(r)
            }
            DocEv::Ws => {
                skip_ws(s.src, pos);
                Ok(())
            }
            DocEv::Comment(lo, hi) => s.emit_comment(lo + 4, hi - lo - 7),
            DocEv::Pi(lo, te, hi, ds, asc, pres) => {
                let (ts, dl) = (lo + 2, (hi - 2) - ds);
                let res = (|| -> Result<(), EE> {
                    s.emit(
                        ts as u64,
                        te - ts,
                        NK::String,
                        NR::Key,
                        fl_if(asc, TF::PURE_ASCII),
                    )?;
                    s.emit(
                        ds as u64,
                        dl,
                        NK::Pi,
                        NR::Value,
                        fl_if(s.src[ds..ds + dl].is_ascii(), TF::PURE_ASCII),
                    )?;
                    Ok(())
                })();
                if let Err(err) = res {
                    if matches!(err, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                        *pos = lo;
                    }
                    return Err(err);
                }
                if !pres {
                    scan_trailing::<Self>(s, pos)?;
                }
                Ok(())
            }
        }
    }
    #[inline(always)]
    fn trail(s: &mut Self::Sink, pos: &mut usize, ev: TrailEv) -> Result<usize, EE> {
        match ev {
            TrailEv::Lf(_) | TrailEv::Nl(_, _) => {}
            TrailEv::Mark => return Ok(s.aux.comments.len()),
            TrailEv::Trunc(m) => s.aux.comments.truncate(m),
            TrailEv::Hws => {
                while matches!(s.src.get(*pos), Some(b' ' | b'\t')) {
                    *pos += 1;
                }
                return Ok(s.aux.comments.len());
            }
            TrailEv::Comment(lo, hi) => s.aux.comments.push((lo + 4, hi - lo - 7)),
            TrailEv::Finish(m) => {
                for i in m..s.aux.comments.len() {
                    let (cs, cl) = s.aux.comments[i];
                    if let Err(e) = s.emit_comment(cs, cl) {
                        if matches!(e, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                            *pos = cs - 4;
                        }
                        return Err(e);
                    }
                }
                s.aux.comments.truncate(m);
            }
        }
        Ok(0)
    }
    #[inline(always)]
    fn mk_attr(_: Span, _: Span, _: usize, _: Span, _: Span, _: bool) {}
    #[inline(always)]
    fn fast_start(
        s: &mut Self::Sink,
        cx: &mut ParseCtx<Self>,
        name: Span,
        asc: bool,
    ) -> Result<bool, EE> {
        let lt = name.0 - 1;
        let tb = &s.src[name.0..name.1];
        let elem_idx = match (|| -> Result<u32, EE> {
            let (h16, elem_idx) = (hash_name16(tb), s.next_idx()?);
            let r = s.sink.on_open(
                s.regs,
                pack_element_lo(0, 0, node_ns::NONE, h16),
                NK::Element,
                NR::Value,
            );
            s.chk(r)?;
            s.emit_meta(
                name,
                NK::String,
                NR::Key,
                fl_if(asc, TF::PURE_ASCII),
                node_ns::NONE,
                h16,
            )?;
            Ok(elem_idx)
        })() {
            Ok(v) => v,
            Err(e) => {
                if matches!(e, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                    cx.pos = lt;
                }
                return Err(e);
            }
        };
        cx.pos += 1;
        let pres = cx.frames.last().is_some_and(|f| f.1);
        if let Some(&b0) = s.src.get(cx.pos)
            && !matches!(b0, b'<' | b' ' | b'\t' | b'\r' | b'\n')
        {
            let ts = cx.pos;
            let (te, t_asc, amp_cr, _) = scan_text_end(s.src, ts)?;
            let (cs, cgt) = (te + 2, te + 2 + tb.len());
            if !amp_cr
                && s.src.get(te..cs) == Some(b"</")
                && s.src.get(cs..cgt) == Some(tb)
                && s.src.get(cgt) == Some(&b'>')
            {
                s.emit(
                    ts as u64,
                    te - ts,
                    NK::Text,
                    NR::Value,
                    fl_if(t_asc, TF::PURE_ASCII),
                )
                .inspect_err(|e| {
                    if matches!(e, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                        cx.pos = ts;
                    }
                })?;
                cx.pos = cgt + 1;
                let r = s.sink.on_close(s.regs, cx.pos as u64, NK::Element);
                s.chk(r)?;
                if !pres {
                    scan_trailing::<Self>(s, &mut cx.pos)?;
                }
                return Ok(true);
            }
            cx.pos = te;
            cx.ns.enter_plain();
            cx.frames
                .push((name, pres, (elem_idx, s.aux.ns_stack.len() as u32)));
            s.push_text(ts, te, t_asc, amp_cr, false).inspect_err(|e| {
                if matches!(e, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                    cx.pos = ts;
                }
            })?;
            return Ok(true);
        }
        cx.ns.enter_plain();
        cx.frames
            .push((name, pres, (elem_idx, s.aux.ns_stack.len() as u32)));
        if !pres {
            scan_trailing::<Self>(s, &mut cx.pos)?;
        }
        Ok(true)
    }
    fn start_tag(s: &mut Self::Sink, cx: &mut ParseCtx<Self>, h: TagHead) -> Result<(), EE> {
        let res = (|| -> Result<(), EE> {
            let ns_lo = s.aux.ns_stack.len() as u32;
            let (has_ns, has_col) = (h.bit(TH_XMLNS), h.bit(TH_COL));
            let (cnt, ens, eh16) = if !has_ns && !has_col {
                let id = if cx.ns.is_empty() {
                    node_ns::NONE
                } else {
                    intern_ns_uri(&mut s.aux.facts, cx.ns.resolve_default())
                };
                (cx.attrs.len(), id, hash_name16(&s.src[h.name.0..h.name.1]))
            } else {
                s.collect_ns(&cx.ns, h.name, &cx.attrs, &cx.attr_buf)
            };
            let lo = pack_element_lo(
                cnt.min(u16::MAX as usize) as u16,
                (s.aux.ns_stack.len() - ns_lo as usize).min(u16::MAX as usize) as u16,
                ens,
                eh16,
            );
            let elem_idx = s.next_idx()?;
            let r = s.sink.on_open(s.regs, lo, NK::Element, NR::Value);
            s.chk(r)?;
            s.emit_meta(
                h.name,
                NK::String,
                NR::Key,
                fl_if(h.bit(TH_ASC), TF::PURE_ASCII),
                ens,
                eh16,
            )?;
            for a in &cx.attrs {
                let an = &s.src[a.0.0..a.0.1];
                if has_ns && an.starts_with(b"xmlns") && NamespaceTable::xmlns_prefix(an).is_some()
                {
                    continue;
                }
                let (ans, ah) = if !has_col || (a.2 & F_N_COL) == 0 {
                    (NamespaceId::EMPTY.compact_u8(), hash_name16(an))
                } else {
                    let (pfx, local) = NamespaceTable::split_qname(an);
                    (
                        intern_ns_uri(&mut s.aux.facts, cx.ns.resolve_prefix(pfx)),
                        hash_name16(local),
                    )
                };
                s.emit_attr(&cx.attr_buf, a, ans, ah)?;
            }
            if h.bit(TH_EMPTY) {
                let r = s.sink.on_close(s.regs, cx.pos as u64, NK::Element);
                s.chk(r)?;
                if has_ns || has_col {
                    cx.ns.pop();
                }
                s.close_scope(elem_idx, ns_lo);
            } else {
                cx.frames.push((h.name, h.bit(TH_EPRES), (elem_idx, ns_lo)));
            }
            Ok(())
        })();
        if let Err(err) = res {
            if matches!(err, EE::Limit(CstLimitError::NodeLimitExceeded)) {
                cx.pos = h.lt;
            }
            return Err(err);
        }
        if !h.bit(TH_APRES) {
            scan_trailing::<Self>(s, &mut cx.pos)?;
        }
        Ok(())
    }
    #[inline(always)]
    fn in_cd(s: &Self::Sink, _: &ParseCtx<Self>) -> bool {
        s.aux.text_span.is_some() || s.aux.text_buf_start.is_some()
    }
    #[inline(always)]
    fn content(s: &mut Self::Sink, cx: &mut ParseCtx<Self>, ev: ContEv) -> Result<(), EE> {
        match ev {
            ContEv::Ws(_) => Ok(()),
            ContEv::Text(lo, hi, asc, amp_cr, ws) => s.push_text(lo, hi, asc, amp_cr, ws),
            ContEv::Break => s.flush_text(&mut cx.pos),
            ContEv::Cdata(lo, hi) => {
                let inner = lo + 9;
                s.aux
                    .cdata
                    .push(FactSpan::source(inner as u64, (hi - 3 - inner) as u32));
                s.promote_text(lo);
                decode_xml_cdata_into(&s.src[inner..hi - 3], &mut s.aux.text_buf);
                Ok(())
            }
        }
    }
    #[inline(always)]
    fn close_tag(
        s: &mut Self::Sink,
        cx: &mut ParseCtx<Self>,
        _: (usize, Span, usize),
        (idx, ns_lo): (u32, u32),
        _: bool,
    ) -> Result<(), EE> {
        let r = s.sink.on_close(s.regs, cx.pos as u64, NK::Element);
        s.chk(r)?;
        s.close_scope(idx, ns_lo);
        if !cx.frames.last().is_some_and(|f| f.1) {
            scan_trailing::<Self>(s, &mut cx.pos)?;
        }
        Ok(())
    }
}

struct ValidatePolicy<'a>(PhantomData<&'a [u8]>);
impl sealed::Sealed for ValidatePolicy<'_> {}

#[inline]
fn validate_xml_refs(mut raw: &[u8]) -> Result<(), EE> {
    while let Some(i) = memchr::memchr(b'&', raw) {
        let (_, len) = super::cst::decode_xml_ref(&raw[i..])?;
        raw = &raw[i + len..];
    }
    Ok(())
}

impl<'a> XmlModePolicy for ValidatePolicy<'a> {
    const FAST_PATH: bool = true;
    const DEPTH_ERR: CstLimitError = CstLimitError::DepthExceeded;
    type Sink = &'a [u8];
    type AttrExtra = ();
    type FrameExtra = ();

    #[inline(always)]
    fn bytes(s: &Self::Sink) -> &[u8] {
        s
    }
    #[inline(always)]
    fn doc(s: &mut Self::Sink, pos: &mut usize, ev: DocEv) -> Result<(), EE> {
        if matches!(ev, DocEv::Ws) {
            skip_ws(s, pos);
        }
        Ok(())
    }
    #[inline(always)]
    fn trail(_: &mut Self::Sink, _: &mut usize, _: TrailEv) -> Result<usize, EE> {
        Ok(0)
    }
    #[inline(always)]
    fn mk_attr(_: Span, _: Span, _: usize, _: Span, _: Span, _: bool) {}
    #[inline(always)]
    fn fast_start(
        s: &mut Self::Sink,
        cx: &mut ParseCtx<Self>,
        name: Span,
        _: bool,
    ) -> Result<bool, EE> {
        cx.pos += 1;
        let tb = &s[name.0..name.1];
        let pres = cx.frames.last().is_some_and(|f| f.1);
        if let Some(&b0) = s.get(cx.pos)
            && !matches!(b0, b'<' | b' ' | b'\t' | b'\r' | b'\n')
        {
            let ts = cx.pos;
            let (te, _, amp_cr, _) = scan_text_end(s, ts)?;
            let (cs, cgt) = (te + 2, te + 2 + tb.len());
            if !amp_cr
                && s.get(te..cs) == Some(b"</")
                && s.get(cs..cgt) == Some(tb)
                && s.get(cgt) == Some(&b'>')
            {
                cx.pos = cgt + 1;
                return Ok(true);
            }
            if amp_cr {
                validate_xml_refs(&s[ts..te])?;
            }
            cx.pos = te;
            cx.ns.enter_plain();
            cx.frames.push((name, pres, ()));
            return Ok(true);
        }
        cx.ns.enter_plain();
        cx.frames.push((name, pres, ()));
        Ok(true)
    }
    #[inline(always)]
    fn start_tag(_: &mut Self::Sink, cx: &mut ParseCtx<Self>, h: TagHead) -> Result<(), EE> {
        if h.bit(TH_EMPTY) {
            if h.bit(TH_XMLNS) || h.bit(TH_COL) {
                cx.ns.pop();
            }
        } else {
            cx.frames.push((h.name, h.bit(TH_EPRES), ()));
        }
        Ok(())
    }
    #[inline(always)]
    fn in_cd(_: &Self::Sink, _: &ParseCtx<Self>) -> bool {
        false
    }
    #[inline(always)]
    fn content(s: &mut Self::Sink, _: &mut ParseCtx<Self>, ev: ContEv) -> Result<(), EE> {
        if let ContEv::Text(lo, hi, _, true, _) = ev {
            return validate_xml_refs(&s[lo..hi]);
        }
        Ok(())
    }
    #[inline(always)]
    fn close_tag(
        _: &mut Self::Sink,
        _: &mut ParseCtx<Self>,
        _: (usize, Span, usize),
        _: (),
        _: bool,
    ) -> Result<(), EE> {
        Ok(())
    }
}

struct ProjEmitter<'a> {
    sink: TapeSink<'a>,
    regs: <TapeSink<'a> as DemandSink>::Regs,
}

impl<'a> ProjEmitter<'a> {
    #[inline]
    fn chk(&mut self, (r, a): (<TapeSink<'a> as DemandSink>::Regs, SinkAction)) -> Result<(), EE> {
        self.regs = r;
        if a == SinkAction::Continue {
            Ok(())
        } else {
            self.sink.finish_regs(self.regs);
            Err(EE::Limit(CstLimitError::NodeLimitExceeded))
        }
    }

    #[inline]
    fn open(&mut self, kind: NK) -> Result<(), EE> {
        let r = self.sink.on_open(self.regs, 0, kind, NR::Value);
        self.chk(r)
    }

    #[inline]
    fn close(&mut self, kind: NK) -> Result<(), EE> {
        let r = self.sink.on_close(self.regs, 0, kind);
        self.chk(r)
    }

    #[inline]
    fn emit_str(&mut self, bytes: &[u8], role: NR) -> Result<(), EE> {
        let fl = fl_if(bytes.is_ascii(), TF::PURE_ASCII);
        let r = self
            .sink
            .on_scalar_bytes(self.regs, bytes, NK::String, role, fl);
        self.chk(r)
    }

    #[inline]
    fn emit_null(&mut self) -> Result<(), EE> {
        let r = self.sink.on_scalar(self.regs, 0, 0, NK::Null, NR::Value, 0);
        self.chk(r)
    }

    fn emit_attrs(&mut self, attrs: &[(&[u8], &[u8])], key_buf: &mut Vec<u8>) -> Result<(), EE> {
        for &(name, val) in attrs {
            key_buf.clear();
            key_buf.push(b'@');
            key_buf.extend_from_slice(name);
            self.emit_str(key_buf, NR::Key)?;
            self.emit_str(val, NR::Value)?;
        }
        Ok(())
    }
}

enum ProjAction<'m> {
    Elem(usize),
    OpenObj,
    CloseObj,
    OpenArr,
    CloseArr,
    Key(&'m [u8]),
    StrVal(Cow<'m, [u8]>),
}

enum MixedItem<'m> {
    Text(Cow<'m, [u8]>),
    Elem(usize, &'m [u8]),
}

fn project_markup_with_options<'a>(
    markup: &TreeTape<'a>,
    src: &'a [u8],
    opts: &XmlReadOptions,
) -> Result<TreeTape<'a>, EE> {
    let nodes = markup.nodes();
    let root_elem = match nodes.first().and_then(|n| n.kind()) {
        Some(NK::Element) => 0,
        Some(NK::Document) => {
            let end = (nodes[0].n() as usize).min(nodes.len());
            let mut cur = 1;
            let mut found = None;
            while cur < end {
                if nodes[cur].kind() == Some(NK::Element) {
                    found = Some(cur);
                    break;
                }
                cur = markup.next_sibling(cur);
            }
            found.ok_or(EE::SyntaxError)?
        }
        _ => return Err(EE::SyntaxError),
    };
    let root_tag = nodes
        .get(root_elem + 1)
        .and_then(|n| markup.raw_bytes(*n))
        .ok_or(EE::SyntaxError)?;

    let mut sink = TapeSink::with_capacity(src, nodes.len());
    let regs = sink.init_regs();
    let mut em = ProjEmitter { sink, regs };

    em.open(NK::Object)?;
    let mut stack: Vec<ProjAction<'_>> = Vec::with_capacity(32);
    stack.push(ProjAction::CloseObj);
    if opts.is_forced_array(root_tag) {
        stack.push(ProjAction::CloseArr);
        stack.push(ProjAction::Elem(root_elem));
        stack.push(ProjAction::OpenArr);
    } else {
        stack.push(ProjAction::Elem(root_elem));
    }
    stack.push(ProjAction::Key(root_tag));

    let mut attr_key_buf = Vec::with_capacity(32);
    let mut text_scratch = Vec::new();

    while let Some(act) = stack.pop() {
        match act {
            ProjAction::OpenObj => em.open(NK::Object)?,
            ProjAction::CloseObj => em.close(NK::Object)?,
            ProjAction::OpenArr => em.open(NK::Array)?,
            ProjAction::CloseArr => em.close(NK::Array)?,
            ProjAction::Key(k) => em.emit_str(k, NR::Key)?,
            ProjAction::StrVal(v) => em.emit_str(&v, NR::Value)?,
            ProjAction::Elem(idx) => {
                let end = idx.saturating_add(nodes[idx].n() as usize).min(nodes.len());
                let mut attrs: Vec<(&[u8], &[u8])> = Vec::new();
                let mut grouped: Vec<(&[u8], Vec<usize>)> = Vec::new();
                let mut tag_index: Option<BTreeMap<&[u8], usize>> = None;
                let mut items: Vec<MixedItem<'_>> = Vec::new();
                let mut text_runs: Vec<Cow<'_, [u8]>> = Vec::new();
                let mut has_non_ws_text = false;
                let mut has_any_text = false;
                let mut in_text_run = false;

                let mut cur = idx + 2;
                while cur < end {
                    let n = nodes[cur];
                    match n.kind() {
                        Some(NK::String) if n.role() == Some(NR::Key) => {
                            if cur + 1 < end && nodes[cur + 1].kind() == Some(NK::Attr) {
                                if opts.with_attrs {
                                    let an = markup.raw_bytes(n).unwrap_or(&[]);
                                    let av = markup.raw_bytes(nodes[cur + 1]).unwrap_or(&[]);
                                    attrs.push((an, av));
                                }
                                cur += 2;
                            } else if cur + 1 < end && nodes[cur + 1].kind() == Some(NK::Pi) {
                                cur += 2;
                            } else {
                                cur += 1;
                            }
                        }
                        Some(NK::Element) => {
                            in_text_run = false;
                            let tag = nodes
                                .get(cur + 1)
                                .and_then(|tn| markup.raw_bytes(*tn))
                                .ok_or(EE::SyntaxError)?;
                            if let Some(map) = tag_index.as_mut() {
                                if let Some(&pos) = map.get(tag) {
                                    grouped[pos].1.push(cur);
                                } else {
                                    let pos = grouped.len();
                                    grouped.push((tag, alloc::vec![cur]));
                                    map.insert(tag, pos);
                                }
                            } else if let Some((_, list)) =
                                grouped.iter_mut().find(|(t, _)| *t == tag)
                            {
                                list.push(cur);
                            } else {
                                grouped.push((tag, alloc::vec![cur]));
                                if grouped.len() == 16 {
                                    let mut map = BTreeMap::new();
                                    for (i, &(t, _)) in grouped.iter().enumerate() {
                                        map.insert(t, i);
                                    }
                                    tag_index = Some(map);
                                }
                            }
                            if opts.mixed_mode == XmlMixedMode::Structured {
                                items.push(MixedItem::Elem(cur, tag));
                            }
                            cur = markup.next_sibling(cur);
                        }
                        Some(NK::Text) => {
                            has_any_text = true;
                            if !n.is_ws_only() {
                                has_non_ws_text = true;
                            }
                            let raw = markup.raw_bytes(n).unwrap_or(&[]);
                            if !in_text_run {
                                text_runs.push(Cow::Borrowed(raw));
                                in_text_run = true;
                            } else if let Some(last) = text_runs.last_mut() {
                                last.to_mut().extend_from_slice(raw);
                            }
                            if opts.mixed_mode == XmlMixedMode::Structured {
                                if let Some(MixedItem::Text(prev)) = items.last_mut() {
                                    prev.to_mut().extend_from_slice(raw);
                                } else {
                                    items.push(MixedItem::Text(Cow::Borrowed(raw)));
                                }
                            }
                            cur += 1;
                        }
                        Some(NK::Comment) => {
                            cur += 1;
                        }
                        _ => {
                            cur = markup.next_sibling(cur);
                        }
                    }
                }

                let has_children = !grouped.is_empty();
                let is_mixed = has_children && has_non_ws_text;

                if !has_children {
                    if attrs.is_empty() {
                        if !has_any_text {
                            em.emit_null()?;
                        } else if text_runs.len() == 1 {
                            em.emit_str(&text_runs[0], NR::Value)?;
                        } else {
                            text_scratch.clear();
                            for r in &text_runs {
                                text_scratch.extend_from_slice(r);
                            }
                            em.emit_str(&text_scratch, NR::Value)?;
                        }
                    } else {
                        em.open(NK::Object)?;
                        em.emit_attrs(&attrs, &mut attr_key_buf)?;
                        if has_non_ws_text {
                            em.emit_str(b"#text", NR::Key)?;
                            if text_runs.len() == 1 {
                                em.emit_str(&text_runs[0], NR::Value)?;
                            } else {
                                text_scratch.clear();
                                for r in &text_runs {
                                    text_scratch.extend_from_slice(r);
                                }
                                em.emit_str(&text_scratch, NR::Value)?;
                            }
                        }
                        em.close(NK::Object)?;
                    }
                    continue;
                }

                if is_mixed && opts.mixed_mode == XmlMixedMode::Text {
                    text_scratch.clear();
                    let first = markup.first_content(idx as u32).min(end);
                    for n in &nodes[first..end] {
                        if n.kind() == Some(NK::Text)
                            && let Some(raw) = markup.raw_bytes(*n)
                        {
                            text_scratch.extend_from_slice(raw);
                        }
                    }
                    if attrs.is_empty() {
                        em.emit_str(&text_scratch, NR::Value)?;
                    } else {
                        em.open(NK::Object)?;
                        em.emit_attrs(&attrs, &mut attr_key_buf)?;
                        em.emit_str(b"#text", NR::Key)?;
                        em.emit_str(&text_scratch, NR::Value)?;
                        em.close(NK::Object)?;
                    }
                    continue;
                }

                if is_mixed && opts.mixed_mode == XmlMixedMode::Structured {
                    if !attrs.is_empty() {
                        em.open(NK::Object)?;
                        em.emit_attrs(&attrs, &mut attr_key_buf)?;
                        em.emit_str(b"#children", NR::Key)?;
                        stack.push(ProjAction::CloseObj);
                    }
                    em.open(NK::Array)?;
                    stack.push(ProjAction::CloseArr);
                    for item in items.into_iter().rev() {
                        match item {
                            MixedItem::Text(bytes) => {
                                if bytes.is_empty() {
                                    continue;
                                }
                                stack.push(ProjAction::CloseObj);
                                stack.push(ProjAction::StrVal(bytes));
                                stack.push(ProjAction::Key(b"#text"));
                                stack.push(ProjAction::OpenObj);
                            }
                            MixedItem::Elem(ci, tag) => {
                                stack.push(ProjAction::CloseObj);
                                stack.push(ProjAction::Elem(ci));
                                stack.push(ProjAction::Key(tag));
                                stack.push(ProjAction::OpenObj);
                            }
                        }
                    }
                    continue;
                }

                // Standard object projection (non-mixed element container, or mixed under
                // `XmlMixedMode::Preserve`).
                em.open(NK::Object)?;
                em.emit_attrs(&attrs, &mut attr_key_buf)?;
                if is_mixed {
                    let non_empty_runs: Vec<&[u8]> = text_runs
                        .iter()
                        .map(|r| r.as_ref())
                        .filter(|r| !r.is_empty())
                        .collect();
                    if !non_empty_runs.is_empty() {
                        em.emit_str(b"#text", NR::Key)?;
                        if non_empty_runs.len() == 1 {
                            em.emit_str(non_empty_runs[0], NR::Value)?;
                        } else {
                            em.open(NK::Array)?;
                            for run in non_empty_runs {
                                em.emit_str(run, NR::Value)?;
                            }
                            em.close(NK::Array)?;
                        }
                    }
                }
                stack.push(ProjAction::CloseObj);
                for (tag, indices) in grouped.into_iter().rev() {
                    if indices.len() > 1 || opts.is_forced_array(tag) {
                        stack.push(ProjAction::CloseArr);
                        for ci in indices.into_iter().rev() {
                            stack.push(ProjAction::Elem(ci));
                        }
                        stack.push(ProjAction::OpenArr);
                    } else {
                        stack.push(ProjAction::Elem(indices[0]));
                    }
                    stack.push(ProjAction::Key(tag));
                }
            }
        }
    }

    em.sink.finish_regs(em.regs);
    em.sink
        .finish(src.len() as u64)
        .map_err(|_| EE::Limit(CstLimitError::NodeLimitExceeded))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "cst")]
    use crate::formats::xml::cst::{parse_xml_cst, parse_xml_cst_with_depth, project_xml_tape};
    #[cfg(feature = "cst")]
    use crate::model::cst::source::SourceBuf;

    fn assert_matches_cst(xml: &[u8]) {
        let direct_res = parse_xml_to_tape(xml);
        let val_res = validate_xml(xml);
        assert_eq!(
            val_res.is_ok(),
            direct_res.is_ok(),
            "validate_xml mismatch for {:?}",
            core::str::from_utf8(xml)
        );
        #[cfg(feature = "cst")]
        {
            let cst_res = SourceBuf::from_utf8(xml.to_vec())
                .map_err(|_| EE::SyntaxError)
                .and_then(|src| {
                    let tree = parse_xml_cst(src)?;
                    let (tape, facts, _) = project_xml_tape(&tree)?;
                    let nodes = tape.nodes().to_vec();
                    let counts: Vec<(u32, u32)> = (0..nodes.len() as u32)
                        .filter_map(|i| tape.container_len(i).map(|c| (i, c)))
                        .collect();
                    let raw_slices: Vec<Option<Vec<u8>>> = nodes
                        .iter()
                        .map(|&n| tape.raw_bytes(n).map(<[u8]>::to_vec))
                        .collect();
                    Ok((
                        nodes,
                        counts,
                        raw_slices,
                        tape.ns_scopes().cloned(),
                        tape.root_close(),
                        facts,
                    ))
                });
            match (cst_res, direct_res) {
                (Err(_), Err(_)) => {}
                (Ok((c_nodes, c_counts, c_raw, c_ns, c_rc, c_facts)), Ok((d_tape, d_facts))) => {
                    let d_nodes = d_tape.nodes();
                    assert_eq!(d_nodes.len(), c_nodes.len());
                    for (i, (&cn, &dn)) in c_nodes.iter().zip(d_nodes.iter()).enumerate() {
                        assert_eq!(
                            (
                                dn.kind(),
                                dn.role(),
                                dn.flags(),
                                dn.n(),
                                dn.ns_id(),
                                dn.name_hash16()
                            ),
                            (
                                cn.kind(),
                                cn.role(),
                                cn.flags(),
                                cn.n(),
                                cn.ns_id(),
                                cn.name_hash16()
                            ),
                            "node {i} meta mismatch"
                        );
                        if (dn.flags() & TF::IN_ARENA) == 0 && (cn.flags() & TF::IN_ARENA) == 0 {
                            assert_eq!(dn.lo, cn.lo, "node {i} lo mismatch");
                        }
                        assert_eq!(d_tape.raw_bytes(dn).map(<[u8]>::to_vec), c_raw[i]);
                    }
                    let d_counts: Vec<(u32, u32)> = (0..d_nodes.len() as u32)
                        .filter_map(|i| d_tape.container_len(i).map(|c| (i, c)))
                        .collect();
                    assert_eq!(d_counts, c_counts);
                    assert_eq!(d_tape.root_close(), c_rc);
                    assert_eq!(d_tape.ns_scopes().cloned(), c_ns);
                    assert_eq!(d_facts, c_facts);
                }
                (c, d) => panic!(
                    "verdict mismatch for {:?}: cst={:?}, direct={:?}",
                    core::str::from_utf8(xml),
                    c.err(),
                    d.err()
                ),
            }
        }
    }

    #[test]
    fn direct_xml_tape_matches_cst_corpus() {
        let valid_cases: &[&[u8]] = &[
            b"<a/>",
            b"<a></a>",
            b"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!-- prolog -->\n<root xmlns=\"http://d\" xmlns:a=\"http://u\" x=\"1\" a:x=\"2\">\n  <item id='1'>a &amp; b</item>\n  <item id='2'><![CDATA[x < y]]></item>\n</root>\n",
            b"\xEF\xBB\xBF<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><r/>",
            b"<!-- c1 --><?pi target data?><!-- c2 --><root><!-- inner -->text<![CDATA[cd\r\n]]>more&#32;&#x41;</root><!-- epi --><?pi2?>",
            b"<root xml:space=\"preserve\">  \n  <a>\t</a>  </root>",
            b"<root xml:space=\"preserve\">  <a xml:space=\"default\">  <b>\n  hi</b>  </a>  </root>",
            b"<root>\n  hello</root>",
            b"<root>   hello</root>",
            b"<root>  <!-- c -->  hello</root>",
            b"<root>  <!-- c -->\n  hello</root>",
            b"<root><!-- c -->\n  hello</root>",
            b"<root>  <a/>  <!-- c -->  </root>",
            b"<root><![CDATA[]]></root>",
            b"<root>&#32;</root>",
            b"<root a=\"a&#10;b\t\r\nc\" b='x&apos;y' xmlns:h=\"http://www.w3.org/1999/xhtml\" h:class=\"btn\"/>",
            b"<ns:root xmlns:ns=\"urn:1\"><ns:child xmlns=\"urn:2\"><leaf/><un xmlns=\"\"/></ns:child></ns:root>",
            "<\u{03B1} \u{03B2}=\"\u{03B3}\">\u{65E5}\u{672C}\u{8A9E}<!-- \u{00E9} --><![CDATA[\u{1F600}]]></\u{03B1}>".as_bytes(),
            b"<root>a\r\nb\rc</root>",
            b"<r a1='1' a2='2' a3='3' a4='4' a5='5' a6='6' a7='7' a8='8' a9='9' a10='10'/>",
            b"<r xmlns:p1='u1' xmlns:p2='u2' p1:a='1' p2:a='2' p1:b='3' p2:b='4' a='5' b='6' c='7' d='8' e='9'/>",
            b"<r><a/></r>",
            b"<r><a>  </a></r>",
            b"<r><a   >x</a   ></r>",
            b"<r xmlns='http://www.w3.org/1999/xhtml'><div class='x'/></r>",
        ];
        for &xml in valid_cases {
            assert_matches_cst(xml);
        }

        let invalid_cases: &[&[u8]] = &[
            b"",
            b"   \n\t ",
            b"<!-- only comment -->",
            b"<?xml version=\"2.0\"?><a/>",
            b"\xEF\xBB\xBF<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><a/>",
            b"<!DOCTYPE html><a/>",
            b"<a></b>",
            b"<a>",
            b"<a/><b/>",
            b"<a x='1' x='2'/>",
            b"<p:a/>",
            b"<a xmlns:p='u' xmlns:q='u' p:x='1' q:x='2'/>",
            b"<a xmlns:p=''/>",
            b"<a>]]></a>",
            b"<a>&unknown;</a>",
            b"<a>&#0;</a>",
            b"<a><!-- bad -- comment --></a>",
            b"<a><?xml bad?></a>",
            b"<a><?bad:pi?></a>",
            b"<a x='<'></a>",
            b"<a>\xFF\xFE</a>",
            b"<a>\x01</a>",
        ];
        for &xml in invalid_cases {
            assert_matches_cst(xml);
            assert!(parse_xml_to_tape(xml).is_err());
        }

        let deep = b"<a><b><c/></b></a>";
        assert!(parse_xml_to_tape_with_depth(deep, 3).is_ok());
        assert!(parse_xml_to_tape_with_depth(deep, 2).is_err());
        assert!(validate_xml_with_depth(deep, 3).is_ok());
        assert!(validate_xml_with_depth(deep, 2).is_err());
        #[cfg(feature = "cst")]
        assert!(parse_xml_cst_with_depth(SourceBuf::from_utf8(deep.to_vec()).unwrap(), 2).is_err());
    }

    #[test]
    fn many_attributes_duplicate_check_is_non_quadratic() {
        use alloc::format;
        use alloc::string::String;

        let n_attrs = if cfg!(miri) { 64usize } else { 2_000usize };
        let mut plain = String::from("<r");
        for i in 0..n_attrs {
            plain.push_str(&format!(" a{i}=\"{i}\""));
        }
        plain.push_str("/>");
        assert_matches_cst(plain.as_bytes());

        let mut plain_dup = plain.clone();
        plain_dup.truncate(plain_dup.len() - 2);
        plain_dup.push_str(" a0=\"dup\"/>");
        assert!(parse_xml_to_tape(plain_dup.as_bytes()).is_err());
        #[cfg(feature = "cst")]
        assert!(parse_xml_cst(SourceBuf::from_utf8(plain_dup.into_bytes()).unwrap()).is_err());

        let mut ns = String::from("<r");
        for i in 0..n_attrs {
            ns.push_str(&format!(" xmlns:p{i}=\"urn:{i}\" p{i}:k=\"v\""));
        }
        ns.push_str("/>");
        assert_matches_cst(ns.as_bytes());

        let mut ns_dup = ns.clone();
        ns_dup.truncate(ns_dup.len() - 2);
        ns_dup.push_str(" xmlns:dup=\"urn:0\" dup:k=\"v\"/>");
        assert!(parse_xml_to_tape(ns_dup.as_bytes()).is_err());
        #[cfg(feature = "cst")]
        assert!(parse_xml_cst(SourceBuf::from_utf8(ns_dup.into_bytes()).unwrap()).is_err());
    }

    fn tape_to_compact_json(tape: &TreeTape<'_>) -> String {
        use crate::model::write::{JsonSink, write_tape_json};

        let mut out = Vec::new();
        let mut scratch = Vec::new();
        let mut sink = JsonSink::compact_to(&mut out, false);
        write_tape_json(tape, &mut sink, &mut scratch, false).unwrap();
        sink.flush_buf().unwrap();
        String::from_utf8(out).unwrap()
    }

    #[test]
    fn xml_read_options_default_matches_markup_fast_path() {
        let xml = br#"<root id="1"><item>a</item></root>"#;
        let (t1, f1) = parse_xml_to_tape(xml).unwrap();
        let (t2, f2) = parse_xml_tape_with_options(xml, &XmlReadOptions::default()).unwrap();
        assert_eq!(t1.nodes().len(), t2.nodes().len());
        assert_eq!(t1.nodes()[0].kind(), Some(NK::Document));
        assert_eq!(t2.nodes()[0].kind(), Some(NK::Document));
        assert_eq!(f1, f2);
    }

    #[test]
    fn xml_read_options_forced_arrays() {
        let xml = br#"<root><meta>ok</meta><item>only-one</item></root>"#;
        let opts = XmlReadOptions {
            arrays: alloc::vec![String::from("item")],
            ..XmlReadOptions::default()
        };
        let (tape, facts) = parse_xml_tape_with_options(xml, &opts).unwrap();
        assert!(facts.is_none());
        assert_eq!(tape.nodes()[0].kind(), Some(NK::Object));
        assert_eq!(
            tape_to_compact_json(&tape),
            r#"{"root":{"meta":"ok","item":["only-one"]}}"#
        );

        // Multiple occurrences are NOT double-wrapped.
        let xml_multi = br#"<root><item>a</item><item>b</item></root>"#;
        let (tape_multi, _) = parse_xml_tape_with_options(xml_multi, &opts).unwrap();
        assert_eq!(
            tape_to_compact_json(&tape_multi),
            r#"{"root":{"item":["a","b"]}}"#
        );

        // Forcing the root element tag wraps the root value in a single-element array.
        let opts_root = XmlReadOptions {
            arrays: alloc::vec![String::from("item")],
            ..XmlReadOptions::default()
        };
        let (tape_root, _) = parse_xml_tape_with_options(b"<item>solo</item>", &opts_root).unwrap();
        assert_eq!(tape_to_compact_json(&tape_root), r#"{"item":["solo"]}"#);
    }

    #[test]
    fn xml_read_options_with_attrs() {
        let opts = XmlReadOptions {
            with_attrs: true,
            ..XmlReadOptions::default()
        };
        let cases: &[(&[u8], &str)] = &[
            (br#"<r a="1"><c>hi</c></r>"#, r#"{"r":{"@a":"1","c":"hi"}}"#),
            (
                br#"<r a="1" b="2">hi</r>"#,
                r##"{"r":{"@a":"1","@b":"2","#text":"hi"}}"##,
            ),
            (br#"<r a="1"/>"#, r#"{"r":{"@a":"1"}}"#),
            (
                br#"<r a="x &amp; y" b=""><c d="1">v1</c><c d="2">v2</c></r>"#,
                r##"{"r":{"@a":"x & y","@b":"","c":[{"@d":"1","#text":"v1"},{"@d":"2","#text":"v2"}]}}"##,
            ),
            (br#"<r><c>plain</c></r>"#, r#"{"r":{"c":"plain"}}"#),
            (br#"<r><empty/></r>"#, r#"{"r":{"empty":null}}"#),
        ];
        for &(xml, want) in cases {
            let (tape, _) = parse_xml_tape_with_options(xml, &opts).unwrap();
            assert_eq!(
                tape_to_compact_json(&tape),
                want,
                "xml={}",
                core::str::from_utf8(xml).unwrap()
            );
        }

        // Combining `with_attrs` and `arrays`.
        let combo = XmlReadOptions {
            arrays: alloc::vec![String::from("c")],
            with_attrs: true,
            ..XmlReadOptions::default()
        };
        let (tape, _) =
            parse_xml_tape_with_options(br#"<r id="7"><c k="v">x</c></r>"#, &combo).unwrap();
        assert_eq!(
            tape_to_compact_json(&tape),
            r##"{"r":{"@id":"7","c":[{"@k":"v","#text":"x"}]}}"##
        );
    }

    #[test]
    fn xml_read_options_mixed_modes() {
        let xml = br#"<doc><title>T</title><p id="1">Hello <b class="x">world</b>!</p></doc>"#;

        // Preserve (object projection triggered by `with_attrs`): preserves `#text` runs alongside child elements.
        let (t_pres, _) = parse_xml_tape_with_options(
            xml,
            &XmlReadOptions {
                mixed_mode: XmlMixedMode::Preserve,
                with_attrs: true,
                ..XmlReadOptions::default()
            },
        )
        .unwrap();
        assert_eq!(
            tape_to_compact_json(&t_pres),
            r##"{"doc":{"title":"T","p":{"@id":"1","#text":["Hello ","!"],"b":{"@class":"x","#text":"world"}}}}"##
        );

        // Text mode (without attrs): flattens mixed element `<p>` into concatenated descendant text
        // while keeping non-mixed `<doc>` structured.
        let (t_text, _) = parse_xml_tape_with_options(
            xml,
            &XmlReadOptions {
                mixed_mode: XmlMixedMode::Text,
                ..XmlReadOptions::default()
            },
        )
        .unwrap();
        assert_eq!(
            tape_to_compact_json(&t_text),
            r#"{"doc":{"title":"T","p":"Hello world!"}}"#
        );

        // Text mode with `with_attrs`: preserves `@id` on `<p>` alongside flattened `#text`.
        let (t_text_attrs, _) = parse_xml_tape_with_options(
            xml,
            &XmlReadOptions {
                mixed_mode: XmlMixedMode::Text,
                with_attrs: true,
                ..XmlReadOptions::default()
            },
        )
        .unwrap();
        assert_eq!(
            tape_to_compact_json(&t_text_attrs),
            r##"{"doc":{"title":"T","p":{"@id":"1","#text":"Hello world!"}}}"##
        );

        // Structured mode (without attrs): preserves exact interleaving order.
        let (t_struct, _) = parse_xml_tape_with_options(
            xml,
            &XmlReadOptions {
                mixed_mode: XmlMixedMode::Structured,
                ..XmlReadOptions::default()
            },
        )
        .unwrap();
        assert_eq!(
            tape_to_compact_json(&t_struct),
            r##"{"doc":{"title":"T","p":[{"#text":"Hello "},{"b":"world"},{"#text":"!"}]}}"##
        );

        // Structured mode with `with_attrs`: preserves `@id` and `#children` plus nested `@class`.
        let (t_struct_attrs, _) = parse_xml_tape_with_options(
            xml,
            &XmlReadOptions {
                mixed_mode: XmlMixedMode::Structured,
                with_attrs: true,
                ..XmlReadOptions::default()
            },
        )
        .unwrap();
        assert_eq!(
            tape_to_compact_json(&t_struct_attrs),
            r##"{"doc":{"title":"T","p":{"@id":"1","#children":[{"#text":"Hello "},{"b":{"@class":"x","#text":"world"}},{"#text":"!"}]}}}"##
        );

        // Comment-split text runs inside mixed content coalesce cleanly in Structured mode.
        let (t_comment, _) = parse_xml_tape_with_options(
            br#"<p>a<!-- c -->b<b>x</b></p>"#,
            &XmlReadOptions {
                mixed_mode: XmlMixedMode::Structured,
                ..XmlReadOptions::default()
            },
        )
        .unwrap();
        assert_eq!(
            tape_to_compact_json(&t_comment),
            r##"{"p":[{"#text":"ab"},{"b":"x"}]}"##
        );

        // Depth limits and syntax errors still apply under non-default options.
        let deep = b"<a><b><c/></b></a>";
        assert!(
            parse_xml_tape_with_options(
                deep,
                &XmlReadOptions {
                    with_attrs: true,
                    max_depth: 2,
                    ..XmlReadOptions::default()
                },
            )
            .is_err()
        );
    }

    #[test]
    fn xml_node_limit_exceeded_offsets() {
        let cases: &[(&str, &[u8], usize, usize)] = &[
            ("xml-decl", br#"<?xml version="1.0"?><a/>"#, 0, 0),
            (
                "xml-decl-bom",
                b"\xEF\xBB\xBF<?xml version=\"1.0\"?><a/>",
                0,
                3,
            ),
            (
                "prolog-comment-1-nodecl",
                b"  <!-- p1 --> <!-- p2 --><a/>",
                1,
                2,
            ),
            (
                "prolog-comment-2-nodecl",
                b"  <!-- p1 --> <!-- p2 --><a/>",
                2,
                14,
            ),
            (
                "prolog-comment-misc",
                b"<?xml version=\"1.0\"?>\n<!-- p -->\n<a/>",
                1,
                22,
            ),
            ("epilog-comment-misc", b"<a/>\n<!-- epi -->", 3, 5),
            ("pi-target", b"<a/>\n<?pi data?>", 3, 5),
            ("pi-data", b"<a/>\n<?pi data?>", 4, 5),
            (
                "trailing-comment-after-decl",
                b"<?xml version=\"1.0\"?> <!-- t -->\n<a/>",
                1,
                22,
            ),
            (
                "trailing-comment-after-pi",
                b"<a/>\n<?pi?> <!-- t -->\n",
                5,
                12,
            ),
            (
                "trailing-comment-after-start-tag",
                br#"<a x="1"/> <!-- t -->"#,
                5,
                11,
            ),
            (
                "trailing-comment-after-close-tag",
                b"<a></a> <!-- t -->\n",
                3,
                8,
            ),
            ("start-tag-attr", br#"<a x="1"/>"#, 3, 0),
            ("fast-start-leaf-text", b"<a>hello</a>", 3, 3),
            ("fast-start-nonleaf-text", b"<a>hello<b/></a>", 3, 3),
            ("cont-ev-text", br#"<a x="1">hello</a>"#, 5, 9),
            ("flush-text-span", b"<a>hello<!-- c --></a>", 3, 3),
            ("flush-text-buf-entity", b"<a>hi&amp;there</a>", 3, 3),
            ("flush-text-buf-cdata", b"<a><![CDATA[cd]]></a>", 3, 3),
        ];

        for &(name, xml, max_nodes, expected_offset) in cases {
            let err = parse_xml_to_tape_with_limits_offset(xml, MAX_XML_DEPTH, Some(max_nodes))
                .expect_err(name);
            assert_eq!(
                err,
                (EE::Limit(CstLimitError::NodeLimitExceeded), expected_offset),
                "case {name} (max_nodes={max_nodes}, xml={:?})",
                core::str::from_utf8(xml)
            );
        }
    }

    #[test]
    fn xml_tape_aux_max_nodes_boundaries() {
        let xml = b"<a/>";
        assert_eq!(TapeAux::default().max_nodes, u32::MAX);
        assert_eq!(
            parse_xml_to_tape_with_limits_offset(xml, MAX_XML_DEPTH, Some(0)).unwrap_err(),
            (EE::Limit(CstLimitError::NodeLimitExceeded), 0)
        );
        assert!(
            parse_xml_to_tape_with_limits_offset(xml, MAX_XML_DEPTH, Some(u32::MAX as usize))
                .is_ok()
        );
        assert!(parse_xml_to_tape_with_limits_offset(xml, MAX_XML_DEPTH, None).is_ok());

        let make_state = |max_nodes: Option<usize>, nodes: u32| {
            let mut sink = TapeSink::with_capacity(xml, 4);
            let regs = sink.init_regs();
            TapeState {
                src: xml,
                sink,
                regs,
                aux: TapeAux {
                    nodes,
                    max_nodes: max_nodes.map_or(u32::MAX, |n| n.min(u32::MAX as usize) as u32),
                    ..TapeAux::default()
                },
            }
        };

        let mut st_zero = make_state(Some(0), 0);
        assert_eq!(
            st_zero.next_idx(),
            Err(EE::Limit(CstLimitError::NodeLimitExceeded))
        );
        assert_eq!(st_zero.aux.nodes, 0);

        for cap in [Some(u32::MAX as usize), Some(usize::MAX), None] {
            let mut st = make_state(cap, u32::MAX - 1);
            assert_eq!(st.next_idx(), Ok(u32::MAX - 1));
            assert_eq!(st.aux.nodes, u32::MAX);
            assert_eq!(
                st.next_idx(),
                Err(EE::Limit(CstLimitError::NodeLimitExceeded))
            );
            assert_eq!(st.aux.nodes, u32::MAX);
        }
    }
}
