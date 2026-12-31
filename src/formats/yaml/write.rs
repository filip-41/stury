//! Streaming YAML 1.2 writer implementing [`crate::model::write::FormatWriter`] and
//! [`crate::model::write::FormatBatchWriter`] directly over [`crate::host::ByteWrite`]
//! (`no_std + alloc`, `#![forbid(unsafe_code)]`, zero global state).

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::vec::Vec;

use crate::host::ByteWrite;
use crate::model::facts::{FactKind, FactMask, FactStyle, TreeFacts};
use crate::model::format::FormatId;
use crate::model::write::{
    BufferedWriteSink, FormatWriter, WriteError, WriteOptions, WriteReport, check_facts_policy,
    collect_obj_pairs_sorted, decode_tape_str_bytes as decode_tape_str, emit_writer_doc,
    encode_base64_std_sink, finish_report, impl_buf_sink_deref, present_facts, validate_indent,
    write_tape_num_bool, write_tape_temporal,
};
use crate::model::{DocElemRoots, MarkupField, Node, NodeKind, NodeRole, TreeTape, node_flags};

use super::cst::{
    QuotingPolicy, ScalarFmtCtx, YamlScalarStyle, format_double_quoted, format_yaml_string_ctx,
    is_valid_yaml_anchor_str, is_valid_yaml_comment_str, is_valid_yaml_tag,
    needs_quoting_for_schema, write_yaml_f64_bytes,
};

#[cfg(feature = "__columnar")]
use crate::model::columnar::{LogicalType, ScalarValue, VectorBatch};
#[cfg(feature = "__columnar")]
use crate::model::write::{
    BatchColLayout, FormatBatchWriter, scalar_to_tape, unwrap_dict as unwrap_dict_shared,
};

const FLUSH_THRESHOLD: usize = 64 * 1024;
const MAX_YAML_WRITE_DEPTH: usize = 512;

#[inline]
fn is_fast_plain_ascii(b: &[u8], is_key: bool) -> bool {
    let Some(&c0) = b.first() else { return false };
    !(is_key && b.len() > 1024)
        && (c0.is_ascii_alphabetic() || c0 == b'_')
        && !matches!(
            (c0 | 0x20, b.len()),
            (b't', 4) | (b'f', 5) | (b'n', 1 | 2 | 4) | (b'y', 1 | 3) | (b'o', 2 | 3)
        )
        && b[1..]
            .iter()
            .all(|&c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-' | b'.' | b'/'))
}

pub use super::YamlSchema;
pub use crate::model::write::FactsPolicy;

/// Extended options for [`YamlWriter`] and [`YamlBatchWriter`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct YamlWriteOptions {
    /// Shared format-agnostic writer options (`indent`, `compact`, `sort_keys`, `ascii`, ...).
    pub base: WriteOptions,
    /// String quoting policy (`Yaml11Safe` default or `Yaml12Strict`).
    pub quoting: QuotingPolicy,
    /// Target YAML schema dialect (`Core` default).
    pub schema: YamlSchema,
    /// Emit an explicit `---` document start marker before the first document as well as
    /// subsequent documents (multi-doc streams always separate documents with `---`).
    pub explicit_doc_start: bool,
    /// Policy for semantic facts outside YAML's native [`FactMask`].
    pub facts_policy: FactsPolicy,
}

impl Default for YamlWriteOptions {
    #[inline]
    fn default() -> Self {
        Self {
            base: WriteOptions::default(),
            quoting: QuotingPolicy::Yaml11Safe,
            schema: YamlSchema::Core,
            explicit_doc_start: false,
            facts_policy: FactsPolicy::Drop,
        }
    }
}

impl YamlWriteOptions {
    fn from_base(base: WriteOptions) -> Self {
        let facts_policy = base.facts_policy;
        Self {
            base,
            facts_policy,
            ..Default::default()
        }
    }
}

fn validate_yaml_opts(opts: &WriteOptions) -> Result<(), WriteError> {
    if opts.tab {
        return Err(WriteError::BadOption(
            "YAML does not allow tab indentation (--tab)",
        ));
    }
    validate_indent(opts)
}

#[derive(Clone, Copy)]
struct YamlFmtCfg {
    indent_step: usize,
    compact: bool,
    sort_keys: bool,
    ascii: bool,
    quoting: QuotingPolicy,
    schema: YamlSchema,
}

impl YamlFmtCfg {
    fn from_opts(opts: &YamlWriteOptions) -> Self {
        let quoting = match opts.schema {
            YamlSchema::Yaml11 => QuotingPolicy::Yaml11Safe,
            YamlSchema::Json => QuotingPolicy::Yaml12Strict,
            YamlSchema::Core | YamlSchema::Failsafe => opts.quoting,
        };
        Self {
            indent_step: usize::from(opts.base.indent).max(1),
            compact: opts.base.compact,
            sort_keys: opts.base.sort_keys,
            ascii: opts.base.ascii,
            quoting,
            schema: opts.schema,
        }
    }
}

struct YamlSink<'a, 'b> {
    inner: &'a mut BufferedWriteSink<'b>,
    cfg: YamlFmtCfg,
}

impl_buf_sink_deref!(YamlSink<'_, 'b>, 'b);

impl<'a, 'b> YamlSink<'a, 'b> {
    fn new(inner: &'a mut BufferedWriteSink<'b>, opts: &YamlWriteOptions) -> Self {
        Self {
            inner,
            cfg: YamlFmtCfg::from_opts(opts),
        }
    }

    #[inline]
    fn buf_pad(&mut self, nl: bool, cols: usize) {
        self.inner.push_pad(nl, cols, false);
    }

    #[inline]
    fn push_spaces(&mut self, cols: usize) -> Result<(), WriteError> {
        self.inner.push_pad(false, cols, false);
        self.inner.flush_if_full()
    }

    fn push_sep(
        &mut self,
        blk: bool,
        b_sep: &[u8],
        i_sep: &[u8],
        ind: usize,
    ) -> Result<(), WriteError> {
        self.inner
            .buf
            .extend_from_slice(if blk { b_sep } else { i_sep });
        if blk { self.push_spaces(ind) } else { Ok(()) }
    }

    fn emit_buf_str(
        &mut self,
        flow: bool,
        k: bool,
        ind: usize,
        f: impl FnOnce(&mut Vec<u8>),
    ) -> Result<(), WriteError> {
        let mut tmp = Vec::with_capacity(32);
        f(&mut tmp);
        self.emit_string(&tmp, flow, k, ind, None)
    }

    fn emit_binary(
        &mut self,
        raw: &[u8],
        flow: bool,
        k: bool,
        ind: usize,
    ) -> Result<(), WriteError> {
        self.push_bytes(b"!!binary ")?;
        self.emit_buf_str(flow, k, ind, |b| encode_base64_std_sink(raw, b))
    }

    fn emit_f64(&mut self, f: f64) -> Result<(), WriteError> {
        if !f.is_finite() && self.cfg.schema == YamlSchema::Json {
            return Err(WriteError::UnsupportedValue(
                "YAML JSON schema does not support non-finite floats",
            ));
        }
        self.emit_buf(|buf| write_yaml_f64_bytes(f, buf))
    }

    fn emit_comments(
        &mut self,
        comments: &[&[u8]],
        indent: usize,
        mut at_ind: bool,
    ) -> Result<(), WriteError> {
        for &raw in comments {
            validate_yaml_comment(raw)?;
            let mut rest = raw.trim_ascii_end();
            loop {
                let pos = rest.iter().position(|&b| matches!(b, b'\n' | b'\r'));
                let line = pos.map_or(rest, |p| &rest[..p]);
                if !core::mem::take(&mut at_ind) {
                    self.push_spaces(indent)?;
                }
                if !line.starts_with(b"#") {
                    self.push_bytes(b"# ")?;
                }
                self.push_bytes(line)?;
                self.push_byte(b'\n')?;
                let Some(p) = pos else { break };
                rest = &rest
                    [p + 1 + usize::from(rest[p] == b'\r' && rest.get(p + 1) == Some(&b'\n'))..];
            }
        }
        Ok(())
    }

    fn emit_string(
        &mut self,
        bytes: &[u8],
        flow: bool,
        is_key: bool,
        content_indent: usize,
        preferred: Option<YamlScalarStyle>,
    ) -> Result<(), WriteError> {
        if preferred.is_none_or(|st| st == YamlScalarStyle::Plain)
            && is_fast_plain_ascii(bytes, is_key)
        {
            return self.push_bytes(bytes);
        }
        let Ok(s) = core::str::from_utf8(bytes) else {
            return Err(WriteError::UnsupportedValue("invalid UTF-8 string in YAML"));
        };
        if self.cfg.ascii && !s.is_ascii() {
            let dq = format_double_quoted(s, true);
            return self.push_bytes(&dq);
        }
        let eff = (!flow && !is_key && preferred.is_none() && s.contains('\n'))
            .then_some(YamlScalarStyle::Literal)
            .or(preferred);
        if eff.is_none_or(|st| st == YamlScalarStyle::Plain)
            && !needs_quoting_for_schema(s, flow, is_key, self.cfg.quoting, self.cfg.schema)
        {
            return self.push_bytes(bytes);
        }
        let fmt = format_yaml_string_ctx(
            s,
            eff,
            is_key,
            ScalarFmtCtx {
                flow,
                policy: self.cfg.quoting,
                block_indent: content_indent,
                indent_step: self.cfg.indent_step,
                nl: b"\n",
            },
        )
        .2;
        if fmt.starts_with(b"|") {
            return self.push_bytes(fmt.strip_suffix(b"\n").unwrap_or(&fmt));
        }
        self.push_bytes(&fmt)
    }

    fn emit_key_str(&mut self, bytes: &[u8], flow: bool, indent: usize) -> Result<(), WriteError> {
        let start = self.buf.len();
        let prev = self.set_flush_threshold(usize::MAX);
        let res = self.emit_string(bytes, flow, true, indent, None);
        self.set_flush_threshold(prev);
        res?;
        if self.buf[start..].len() > 1024 || self.buf[start..].contains(&b'\n') {
            self.buf.splice(start..start, *b"? ");
            if !flow {
                self.buf_pad(true, indent);
            }
        }
        self.flush_if_full()
    }
}

fn validate_yaml_comment(raw: &[u8]) -> Result<(), WriteError> {
    let Ok(s) = core::str::from_utf8(raw) else {
        return Err(WriteError::UnsupportedValue(
            "invalid UTF-8 in YAML comment",
        ));
    };
    if !is_valid_yaml_comment_str(s) {
        return Err(WriteError::UnsupportedValue(
            "YAML comment contains forbidden control character",
        ));
    }
    Ok(())
}

fn is_valid_yaml_anchor(raw: &[u8]) -> bool {
    core::str::from_utf8(raw).is_ok_and(is_valid_yaml_anchor_str)
}

#[derive(Default)]
struct NodeDec<'a> {
    comments: Vec<&'a [u8]>,
    tag: Option<&'a [u8]>,
    anchor: Option<&'a [u8]>,
    alias: Option<&'a [u8]>,
    is_flow: bool,
    scalar_style: Option<YamlScalarStyle>,
}

fn inspect_facts<'a>(facts: Option<&'a TreeFacts>, src: &'a [u8], idx: usize) -> NodeDec<'a> {
    let mut dec = NodeDec::default();
    let Some(f) = facts else { return dec };
    for entry in f.facts_for(idx as u32) {
        match entry.kind {
            FactKind::Comment(sp) => dec.comments.extend(f.resolve_span(sp, src)),
            FactKind::YamlTag(sp) => dec.tag = f.resolve_span(sp, src),
            FactKind::YamlAnchor(sp) => dec.anchor = f.resolve_span(sp, src),
            FactKind::YamlAlias(sp) => dec.alias = f.resolve_span(sp, src),
            FactKind::Style(FactStyle::Flow) => dec.is_flow = true,
            FactKind::Style(FactStyle::Plain) => dec.scalar_style = Some(YamlScalarStyle::Plain),
            FactKind::Style(FactStyle::Single) => dec.scalar_style = Some(YamlScalarStyle::Single),
            FactKind::Style(FactStyle::Double) => dec.scalar_style = Some(YamlScalarStyle::Double),
            FactKind::Style(FactStyle::Literal) => {
                dec.scalar_style = Some(YamlScalarStyle::Literal);
            }
            FactKind::Style(FactStyle::Folded) => dec.scalar_style = Some(YamlScalarStyle::Folded),
            _ => {}
        }
    }
    dec
}

struct TapeEmitter<'a, 'b, 'c, 'd> {
    tape: &'a TreeTape<'a>,
    facts: Option<&'a TreeFacts>,
    sink: &'b mut YamlSink<'c, 'd>,
    scratch: Vec<u8>,
    scratch2: Vec<u8>,
    emitted_anchors: BTreeMap<&'a [u8], usize>,
    fact_anchors: BTreeMap<&'a [u8], Vec<usize>>,
    dropped_extra: FactMask,
}

impl<'a, 'b, 'c, 'd> TapeEmitter<'a, 'b, 'c, 'd> {
    fn new(
        tape: &'a TreeTape<'a>,
        facts: Option<&'a TreeFacts>,
        sink: &'b mut YamlSink<'c, 'd>,
        fact_anchors: BTreeMap<&'a [u8], Vec<usize>>,
    ) -> Self {
        Self {
            tape,
            facts,
            sink,
            scratch: Vec::new(),
            scratch2: Vec::new(),
            emitted_anchors: BTreeMap::new(),
            fact_anchors,
            dropped_extra: FactMask::NONE,
        }
    }

    fn can_emit_alias(&self, alias_node: usize, clean: &[u8]) -> bool {
        let Some(nodes) = self.fact_anchors.get(clean) else {
            return false;
        };
        let p = nodes.partition_point(|&n| n < alias_node);
        p.checked_sub(1)
            .is_some_and(|i| self.emitted_anchors.get(clean) == Some(&nodes[i]))
    }

    fn emit_props(
        &mut self,
        node_idx: usize,
        dec: Option<&NodeDec<'a>>,
        trail_sp: bool,
    ) -> Result<bool, WriteError> {
        let Some(dec) = dec else { return Ok(false) };
        let mut wrote = false;
        if let Some(raw) = dec.anchor {
            let clean = raw.strip_prefix(b"&").unwrap_or(raw);
            if !is_valid_yaml_anchor(clean) {
                return Err(WriteError::UnsupportedValue("invalid YAML anchor name"));
            }
            self.sink.push_byte(b'&')?;
            self.sink.push_bytes(clean)?;
            self.emitted_anchors.insert(clean, node_idx);
            wrote = true;
        }
        if let Some(tag) = dec.tag {
            if !is_valid_yaml_tag(tag) {
                return Err(WriteError::UnsupportedValue("invalid YAML tag property"));
            }
            if wrote {
                self.sink.push_byte(b' ')?;
            }
            if !tag.starts_with(b"!") {
                self.sink.push_byte(b'!')?;
            }
            self.sink.push_bytes(tag)?;
            wrote = true;
        }
        if wrote && trail_sp {
            self.sink.push_byte(b' ')?;
        }
        Ok(wrote)
    }

    fn emit_node(
        &mut self,
        idx: usize,
        indent: usize,
        flow: bool,
        depth: usize,
    ) -> Result<(), WriteError> {
        if depth > MAX_YAML_WRITE_DEPTH {
            return Err(WriteError::UnsupportedValue(
                "YAML nesting depth limit exceeded",
            ));
        }
        let nodes = self.tape.nodes();
        let Some(&node) = nodes.get(idx) else {
            return self.sink.push_bytes(b"null");
        };
        if self.facts.is_none() {
            let nf = flow || self.sink.cfg.compact;
            match node.kind() {
                Some(NodeKind::Array) => return self.emit_array(idx, indent, nf, depth, None),
                Some(NodeKind::Object) => return self.emit_object(idx, indent, nf, depth, None),
                Some(NodeKind::Document | NodeKind::Element) => {}
                _ => return self.emit_scalar(node, nf, false, indent, None),
            }
        }
        let dec = inspect_facts(self.facts, self.tape.src(), idx);
        if let Some(alias) = dec.alias {
            let clean = alias.strip_prefix(b"*").unwrap_or(alias);
            if !is_valid_yaml_anchor(clean) {
                return Err(WriteError::UnsupportedValue("invalid YAML alias name"));
            }
            if self.can_emit_alias(idx, clean) {
                self.sink.push_byte(b'*')?;
                return self.sink.push_bytes(clean);
            }
            self.dropped_extra.insert(FactMask::YAML_ALIAS);
        }
        let node_flow = flow || self.sink.cfg.compact || dec.is_flow;
        match node.kind() {
            Some(NodeKind::Array) => self.emit_array(idx, indent, node_flow, depth, Some(&dec)),
            Some(NodeKind::Object) => self.emit_object(idx, indent, node_flow, depth, Some(&dec)),
            Some(NodeKind::Document) => match self.tape.doc_element_roots(idx) {
                DocElemRoots::Multi => {
                    self.emit_markup_container(idx, true, indent, node_flow, depth)
                }
                DocElemRoots::Single(el) => {
                    self.record_dropped_doc_comments(idx, node);
                    self.emit_element(el, indent, node_flow, depth)
                }
                DocElemRoots::Empty => {
                    self.record_dropped_doc_comments(idx, node);
                    self.sink.push_bytes(b"null")
                }
            },
            Some(NodeKind::Element) => self.emit_element(idx, indent, node_flow, depth),
            _ => {
                self.emit_props(idx, Some(&dec), true)?;
                self.emit_scalar(node, node_flow, false, indent, dec.scalar_style)
            }
        }
    }

    fn record_dropped_doc_comments(&mut self, idx: usize, node: Node) {
        let nodes = self.tape.nodes();
        let (mut cur, end) = (
            idx + 1,
            idx.saturating_add(node.n() as usize).min(nodes.len()),
        );
        while cur < end {
            if nodes[cur].kind() == Some(NodeKind::Comment) {
                self.dropped_extra.insert(FactMask::COMMENT);
            }
            cur = if nodes[cur].role() == Some(NodeRole::Key) {
                cur + 2
            } else {
                self.tape.next_sibling(cur)
            };
        }
    }

    #[inline]
    fn emit_scalar(
        &mut self,
        node: Node,
        flow: bool,
        is_key: bool,
        indent: usize,
        preferred: Option<YamlScalarStyle>,
    ) -> Result<(), WriteError> {
        if self.sink.cfg.schema == YamlSchema::Failsafe
            && !matches!(node.kind(), Some(NodeKind::String | NodeKind::Text))
        {
            return Err(WriteError::UnsupportedValue(
                "YAML failsafe schema only supports string scalars",
            ));
        }
        if write_tape_num_bool(node, true, &mut self.sink.buf) {
            return self.sink.flush_if_full();
        }
        match node.kind() {
            Some(NodeKind::Null) => self.sink.push_bytes(b"null"),
            Some(NodeKind::Number) => self
                .sink
                .push_bytes(self.tape.raw_bytes(node).unwrap_or(b"0")),
            Some(NodeKind::Float) => self.sink.emit_f64(f64::from_bits(node.lo())),
            Some(NodeKind::Date32 | NodeKind::Timestamp64) => {
                self.sink.emit_buf_str(flow, is_key, indent, |b| {
                    write_tape_temporal(node, true, b);
                })
            }
            Some(NodeKind::Bytes) => self.sink.emit_binary(
                self.tape.raw_bytes(node).unwrap_or(&[]),
                flow,
                is_key,
                indent,
            ),
            Some(NodeKind::String | NodeKind::Text) => {
                let s = decode_tape_str(self.tape, node, &mut self.scratch);
                self.sink.emit_string(s, flow, is_key, indent, preferred)
            }
            _ => self.sink.push_bytes(b"null"),
        }
    }

    fn emit_block_lead(
        &mut self,
        first: bool,
        had_props: bool,
        indent: usize,
        comments: &[&[u8]],
    ) -> Result<(), WriteError> {
        let nl = !first || had_props;
        if nl {
            self.sink.push_byte(b'\n')?;
        }
        if !comments.is_empty() {
            self.sink.emit_comments(comments, indent, !nl)?;
        }
        if nl || !comments.is_empty() {
            self.sink.push_spaces(indent)
        } else {
            Ok(())
        }
    }

    fn emit_array(
        &mut self,
        idx: usize,
        indent: usize,
        flow: bool,
        depth: usize,
        dec: Option<&NodeDec<'a>>,
    ) -> Result<(), WriteError> {
        let end = idx
            .saturating_add(self.tape.nodes()[idx].n() as usize)
            .min(self.tape.nodes().len());
        if idx + 1 >= end {
            self.emit_props(idx, dec, true)?;
            return self.sink.push_bytes(b"[]");
        }
        let had_props = self.emit_props(idx, dec, flow)?;
        if flow {
            self.sink.push_byte(b'[')?;
        }
        let (mut cur, mut first, child_ind) = (idx + 1, true, indent + self.sink.cfg.indent_step);
        while cur < end {
            if flow {
                let item_dec = inspect_facts(self.facts, self.tape.src(), cur);
                if !item_dec.comments.is_empty() {
                    self.dropped_extra.insert(FactMask::COMMENT);
                }
                if !first {
                    self.sink.push_bytes(b", ")?;
                }
                self.emit_node(cur, indent, true, depth + 1)?;
            } else {
                if self.facts.is_some() {
                    let item_dec = inspect_facts(self.facts, self.tape.src(), cur);
                    self.emit_block_lead(first, had_props, indent, &item_dec.comments)?;
                } else if !first {
                    self.sink.buf_pad(true, indent);
                }
                self.sink
                    .push_sep(self.is_nonempty_block(cur), b"-\n", b"- ", child_ind)?;
                self.emit_node(cur, child_ind, false, depth + 1)?;
            }
            first = false;
            cur = self.tape.next_sibling(cur);
        }
        if flow {
            self.sink.push_byte(b']')
        } else {
            Ok(())
        }
    }

    fn emit_object(
        &mut self,
        idx: usize,
        indent: usize,
        flow: bool,
        depth: usize,
        dec: Option<&NodeDec<'a>>,
    ) -> Result<(), WriteError> {
        let nodes = self.tape.nodes();
        let end = idx.saturating_add(nodes[idx].n() as usize).min(nodes.len());
        let child_ind = indent + self.sink.cfg.indent_step;
        if self.facts.is_none() && !flow && !self.sink.cfg.sort_keys {
            let (mut ki, mut first) = (idx + 1, true);
            while ki < end {
                let vi = self.tape.next_sibling(ki);
                if vi >= end {
                    break;
                }
                if !first {
                    self.sink.buf_pad(true, indent);
                }
                first = false;
                if self.emit_key(ki, false, indent, depth, None)? {
                    self.sink.buf_pad(true, indent);
                }
                let (vnode, blk) = (nodes[vi], self.is_nonempty_block(vi));
                self.sink.push_sep(blk, b":\n", b": ", child_ind)?;
                if !blk && !vnode.is_container() && depth < MAX_YAML_WRITE_DEPTH {
                    self.emit_scalar(vnode, false, false, child_ind, None)?;
                } else {
                    self.emit_node(vi, child_ind, false, depth + 1)?;
                }
                ki = self.tape.next_sibling(vi);
            }
            return if first {
                self.sink.push_bytes(b"{}")
            } else {
                Ok(())
            };
        }
        let pairs = collect_obj_pairs_sorted(
            self.tape,
            idx,
            self.sink.cfg.sort_keys,
            &mut self.scratch,
            &mut self.scratch2,
        );
        if pairs.is_empty() {
            self.emit_props(idx, dec, true)?;
            return self.sink.push_bytes(b"{}");
        }
        let had_props = self.emit_props(idx, dec, flow)?;
        if flow {
            self.sink.push_byte(b'{')?;
        }
        for (i, &(k_idx, v_idx)) in pairs.iter().enumerate() {
            let (kdec, vdec) = (
                inspect_facts(self.facts, self.tape.src(), k_idx),
                inspect_facts(self.facts, self.tape.src(), v_idx),
            );
            if flow {
                if !kdec.comments.is_empty() || !vdec.comments.is_empty() {
                    self.dropped_extra.insert(FactMask::COMMENT);
                }
                if i > 0 {
                    self.sink.push_bytes(b", ")?;
                }
                self.emit_key(k_idx, true, indent, depth, Some(&kdec))?;
                self.sink.push_bytes(b": ")?;
                self.emit_node(v_idx, indent, true, depth + 1)?;
                continue;
            }
            self.emit_block_lead(i == 0, had_props, indent, &kdec.comments)?;
            if self.emit_key(k_idx, false, indent, depth, Some(&kdec))? {
                self.sink.buf_pad(true, indent);
            }
            if self.is_nonempty_block(v_idx) {
                self.sink.push_bytes(b":\n")?;
                if !vdec.comments.is_empty() {
                    self.sink.emit_comments(&vdec.comments, child_ind, false)?;
                }
                self.sink.push_spaces(child_ind)?;
                self.emit_node(v_idx, child_ind, false, depth + 1)?;
            } else {
                self.sink.push_bytes(b": ")?;
                let (vstart, wbefore) = (self.sink.buf.len(), self.sink.written);
                self.emit_node(v_idx, child_ind, false, depth + 1)?;
                if !vdec.comments.is_empty() {
                    for &c in &vdec.comments {
                        validate_yaml_comment(c)?;
                    }
                    let t = vdec.comments[0].trim_ascii_end();
                    let ok = self.sink.written == wbefore
                        && !self.sink.buf[vstart..].contains(&b'\n')
                        && vdec.comments.len() == 1
                        && !t.iter().any(|&b| matches!(b, b'\n' | b'\r'));
                    if !ok {
                        self.dropped_extra.insert(FactMask::COMMENT);
                    } else if !t.is_empty() {
                        let pfx = if t.starts_with(b"#") {
                            b" ".as_slice()
                        } else {
                            b" # "
                        };
                        self.sink.push_wrapped(pfx, t, b"")?;
                    }
                }
            }
        }
        if flow {
            self.sink.push_byte(b'}')
        } else {
            Ok(())
        }
    }

    fn emit_key(
        &mut self,
        k_idx: usize,
        flow: bool,
        indent: usize,
        depth: usize,
        dec: Option<&NodeDec<'a>>,
    ) -> Result<bool, WriteError> {
        let node = self.tape.nodes()[k_idx];
        if dec.is_none()
            && node.kind() == Some(NodeKind::String)
            && (node.flags() & node_flags::NEEDS_DECODE) == 0
            && let Some(raw) = self.tape.raw_bytes(node)
            && is_fast_plain_ascii(raw, true)
        {
            self.sink.buf.extend_from_slice(raw);
            return Ok(false);
        }
        if let Some(alias) = dec.and_then(|d| d.alias) {
            let clean = alias.strip_prefix(b"*").unwrap_or(alias);
            if !is_valid_yaml_anchor(clean) {
                return Err(WriteError::UnsupportedValue("invalid YAML alias name"));
            }
            if self.can_emit_alias(k_idx, clean) {
                let explicit = clean.len() + 1 > 1024;
                if explicit {
                    self.sink.push_bytes(b"? ")?;
                }
                self.sink.push_byte(b'*')?;
                self.sink.push_bytes(clean)?;
                if flow || !explicit {
                    self.sink.push_byte(b' ')?;
                }
                return Ok(explicit);
            }
            self.dropped_extra.insert(FactMask::YAML_ALIAS);
        }
        if matches!(
            node.kind(),
            Some(NodeKind::Array | NodeKind::Object | NodeKind::Document | NodeKind::Element)
        ) {
            if flow {
                self.emit_node(k_idx, indent, true, depth + 1)?;
                return Ok(false);
            }
            let child_ind = indent + self.sink.cfg.indent_step;
            self.sink
                .push_sep(self.is_nonempty_block(k_idx), b"?\n", b"? ", child_ind)?;
            self.emit_node(k_idx, child_ind, false, depth + 1)?;
            return Ok(true);
        }
        let start = self.sink.buf.len();
        let prev = self.sink.set_flush_threshold(usize::MAX);
        let res = self.emit_props(k_idx, dec, true).and_then(|_| {
            self.emit_scalar(node, flow, true, indent, dec.and_then(|d| d.scalar_style))
        });
        self.sink.set_flush_threshold(prev);
        res?;
        let slice = &self.sink.buf[start..];
        let explicit = slice.len() > 1024 || slice.contains(&b'\n');
        if explicit {
            self.sink.buf.splice(start..start, *b"? ");
        }
        self.sink.flush_if_full()?;
        Ok(explicit)
    }

    fn element_has_child_elements(&self, idx: usize) -> bool {
        let nodes = self.tape.nodes();
        let (mut cur, end) = (
            idx + 2,
            idx.saturating_add(nodes[idx].n() as usize).min(nodes.len()),
        );
        while cur < end {
            if nodes[cur].kind() == Some(NodeKind::Element) {
                return true;
            }
            cur = if nodes[cur].kind() == Some(NodeKind::String)
                && nodes[cur].role() == Some(NodeRole::Key)
            {
                cur + 2
            } else {
                self.tape.next_sibling(cur)
            };
        }
        false
    }

    fn emit_element(
        &mut self,
        idx: usize,
        indent: usize,
        flow: bool,
        depth: usize,
    ) -> Result<(), WriteError> {
        self.emit_markup_container(idx, false, indent, flow, depth)
    }

    fn emit_markup_container(
        &mut self,
        idx: usize,
        is_doc: bool,
        indent: usize,
        flow: bool,
        depth: usize,
    ) -> Result<(), WriteError> {
        if depth > MAX_YAML_WRITE_DEPTH {
            return Err(WriteError::UnsupportedValue(
                "YAML nesting depth limit exceeded",
            ));
        }
        let (res, has_comment) = self.tape.collect_markup_fields(
            idx,
            is_doc,
            Some(b"item"),
            true,
            self.sink.cfg.sort_keys,
        );
        if has_comment {
            self.dropped_extra.insert(FactMask::COMMENT);
        }
        let fields = match res {
            Err(text) => return self.sink.emit_string(&text, flow, false, indent, None),
            Ok(f) => f,
        };
        if !fields
            .iter()
            .any(|f| matches!(f, MarkupField::Child(..) | MarkupField::Children(..)))
        {
            let text = fields
                .into_iter()
                .find_map(|f| match f {
                    MarkupField::Text(t) => Some(t),
                    _ => None,
                })
                .unwrap_or_default();
            return self.sink.emit_string(&text, flow, false, indent, None);
        }
        let step = self.sink.cfg.indent_step;
        let child_ind = indent + step;
        if flow {
            self.sink.push_byte(b'{')?;
        }
        let mut emitted = false;
        for field in fields {
            let key: &[u8] = match &field {
                MarkupField::Attr { .. } => continue,
                MarkupField::Text(t) if !is_doc || t.is_empty() => continue,
                MarkupField::Text(_) => b"#text",
                MarkupField::Child(tag, _) | MarkupField::Children(tag, _) => tag,
            };
            if emitted {
                self.sink.push_sep(!flow, b"\n", b", ", indent)?;
            }
            emitted = true;
            self.sink.emit_key_str(key, flow, indent)?;
            match field {
                MarkupField::Text(text) => {
                    self.sink.push_bytes(b": ")?;
                    let ti = if flow { indent } else { child_ind };
                    self.sink.emit_string(&text, flow, false, ti, None)?;
                }
                MarkupField::Child(_, c) => {
                    let ci = if flow { indent } else { child_ind };
                    let blk = !flow && self.element_has_child_elements(c);
                    self.sink.push_sep(blk, b":\n", b": ", child_ind)?;
                    self.emit_element(c, ci, flow, depth + 1)?;
                }
                MarkupField::Children(_, list) => {
                    self.sink.push_bytes(if flow { b": [" } else { b":\n" })?;
                    let ci = if flow { indent } else { child_ind + step };
                    for (j, c) in list.into_iter().enumerate() {
                        if j > 0 {
                            self.sink.push_bytes(if flow { b", " } else { b"\n" })?;
                        }
                        if !flow {
                            self.sink.push_spaces(child_ind)?;
                            let blk = self.element_has_child_elements(c);
                            self.sink.push_sep(blk, b"-\n", b"- ", ci)?;
                        }
                        self.emit_element(c, ci, flow, depth + 1)?;
                    }
                    if flow {
                        self.sink.push_byte(b']')?;
                    }
                }
                MarkupField::Attr { .. } => unreachable!(),
            }
        }
        if flow {
            self.sink.push_byte(b'}')
        } else {
            Ok(())
        }
    }

    fn is_nonempty_block(&self, idx: usize) -> bool {
        if self.sink.cfg.compact {
            return false;
        }
        let nodes = self.tape.nodes();
        let Some(&node) = nodes.get(idx) else {
            return false;
        };
        if !matches!(node.kind(), Some(NodeKind::Array | NodeKind::Object))
            || idx + 1 >= idx.saturating_add(node.n() as usize).min(nodes.len())
        {
            return false;
        }
        self.facts.is_none() || {
            let dec = inspect_facts(self.facts, self.tape.src(), idx);
            !dec.is_flow
                && !dec
                    .alias
                    .is_some_and(|a| self.can_emit_alias(idx, a.strip_prefix(b"*").unwrap_or(a)))
        }
    }
}

/// Streaming YAML 1.2 document writer implementing [`FormatWriter`].
#[derive(Debug, Clone)]
pub struct YamlWriter {
    opts: YamlWriteOptions,
    docs_written: u64,
    bytes_written: u64,
}

impl YamlWriter {
    /// Creates a new [`YamlWriter`] from shared [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        Self::with_options(YamlWriteOptions::from_base(opts))
    }

    /// Creates a new [`YamlWriter`] with full [`YamlWriteOptions`].
    pub fn with_options(opts: YamlWriteOptions) -> Result<Self, WriteError> {
        validate_yaml_opts(&opts.base)?;
        Ok(Self {
            opts,
            docs_written: 0,
            bytes_written: 0,
        })
    }

    fn write_doc(
        &mut self,
        out: &mut dyn ByteWrite,
        f: impl FnOnce(&mut YamlSink<'_, '_>) -> Result<FactMask, WriteError>,
    ) -> Result<WriteReport, WriteError> {
        let doc_start = self.docs_written > 0 || self.opts.explicit_doc_start;
        let opts = &self.opts;
        let rep = emit_writer_doc(
            out,
            &opts.base,
            &mut self.bytes_written,
            FLUSH_THRESHOLD + 4096,
            FLUSH_THRESHOLD,
            |buf| {
                let mut sink = YamlSink::new(buf, opts);
                if doc_start {
                    sink.push_bytes(b"---\n")?;
                }
                let dropped_facts = f(&mut sink)?;
                sink.push_byte(b'\n')?;
                Ok(dropped_facts)
            },
        )?;
        self.docs_written += 1;
        Ok(rep)
    }
}

impl FormatWriter for YamlWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Yaml
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let present = present_facts(tape, facts);
        let mut dropped = present - FormatId::Yaml.caps().native_facts;
        if self.opts.base.compact && present.contains(FactMask::COMMENT) {
            dropped.insert(FactMask::COMMENT);
        }
        let policy = self.opts.facts_policy;
        check_facts_policy(
            policy,
            dropped,
            "cannot represent non-YAML facts under strict facts policy",
        )?;
        self.write_doc(out, |sink| {
            let root_dec = inspect_facts(facts, tape.src(), 0);
            if !sink.cfg.compact && !root_dec.comments.is_empty() {
                sink.emit_comments(&root_dec.comments, 0, false)?;
            }
            let mut fact_anchors: BTreeMap<&[u8], Vec<usize>> = BTreeMap::new();
            if let Some(f) = facts
                && f.mask().contains(FactMask::YAML_ALIAS)
            {
                let src = tape.src();
                for e in f.entries() {
                    if let FactKind::YamlAnchor(sp) = e.kind
                        && let Some(raw) = f.resolve_span(sp, src)
                    {
                        let clean = raw.strip_prefix(b"&").unwrap_or(raw);
                        fact_anchors.entry(clean).or_default().push(e.node as usize);
                    }
                }
            }
            let mut em = TapeEmitter::new(tape, facts, sink, fact_anchors);
            em.emit_node(0, 0, em.sink.cfg.compact, 0)?;
            let dropped = dropped | em.dropped_extra;
            check_facts_policy(
                policy,
                dropped,
                "cannot preserve YAML facts under strict facts policy",
            )?;
            Ok(dropped)
        })
    }

    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let tape = scalar_to_tape(value, true)?;
        self.write_tree(&tape, None, out)
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        finish_report(out, self.bytes_written)
    }
}

/// Streaming columnar YAML 1.2 batch writer implementing [`FormatBatchWriter`], emitting each row
/// as a YAML mapping document separated by `---`.
#[cfg(feature = "__columnar")]
#[derive(Debug, Clone)]
pub struct YamlBatchWriter {
    opts: YamlWriteOptions,
    cols: BatchColLayout,
    rows_written: u64,
    bytes_written: u64,
}

#[cfg(feature = "__columnar")]
impl YamlBatchWriter {
    /// Creates a new [`YamlBatchWriter`] from shared [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        Self::with_options(YamlWriteOptions::from_base(opts))
    }

    /// Creates a new [`YamlBatchWriter`] with full [`YamlWriteOptions`].
    pub fn with_options(opts: YamlWriteOptions) -> Result<Self, WriteError> {
        validate_yaml_opts(&opts.base)?;
        Ok(Self {
            opts,
            cols: BatchColLayout::default(),
            rows_written: 0,
            bytes_written: 0,
        })
    }

    fn ensure_cols(&mut self, column_names: &[&str], ncols: usize) {
        self.cols
            .ensure(column_names, ncols, self.opts.base.sort_keys);
    }
}

#[cfg(feature = "__columnar")]
impl FormatBatchWriter for YamlBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Yaml
    }

    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        _out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        self.ensure_cols(column_names, column_names.len().max(schema.len()));
        Ok(())
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        let ncols = batch.columns.len();
        self.ensure_cols(&[], ncols);
        let mut buf = BufferedWriteSink::new(
            out,
            &self.opts.base,
            FLUSH_THRESHOLD + 4096,
            FLUSH_THRESHOLD,
        );
        let mut sink = YamlSink::new(&mut buf, &self.opts);
        let (compact, child_ind, sel) =
            (sink.cfg.compact, sink.cfg.indent_step, batch.sel.as_deref());
        for row in 0..batch.len() {
            let phys = sel.map_or(row, |s| s[row] as usize);
            if self.rows_written > 0 || self.opts.explicit_doc_start {
                sink.push_bytes(b"---\n")?;
            }
            if ncols == 0 {
                sink.push_bytes(b"{}\n")?;
                self.rows_written += 1;
                continue;
            }
            if compact {
                sink.push_byte(b'{')?;
            }
            let mut first = true;
            for &ci in &self.cols.order {
                if ci >= ncols {
                    continue;
                }
                if !first && compact {
                    sink.push_bytes(b", ")?;
                }
                first = false;
                sink.emit_key_str(self.cols.names[ci].as_bytes(), compact, 0)?;
                if let Some((col, r)) = unwrap_dict_shared(
                    &batch.columns[ci],
                    phys,
                    MAX_YAML_WRITE_DEPTH,
                    "YAML dictionary nesting depth limit exceeded",
                )? {
                    let tape = scalar_to_tape(&col.slice_row_typed_scalar(r), true)?;
                    let mut em = TapeEmitter::new(&tape, None, &mut sink, BTreeMap::new());
                    let blk = !compact && em.is_nonempty_block(0);
                    em.sink.push_sep(blk, b":\n", b": ", child_ind)?;
                    em.emit_node(0, if compact { 0 } else { child_ind }, compact, 1)?;
                } else {
                    if sink.cfg.schema == YamlSchema::Failsafe {
                        return Err(WriteError::UnsupportedValue(
                            "YAML failsafe schema only supports string scalars",
                        ));
                    }
                    sink.push_bytes(b": null")?;
                }
                if !compact {
                    sink.push_byte(b'\n')?;
                }
            }
            if compact {
                sink.push_bytes(b"}\n")?;
            }
            self.rows_written += 1;
        }
        buf.flush()?;
        self.bytes_written += buf.written;
        Ok(())
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        finish_report(out, self.bytes_written)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{DemandSink, TapeSink};

    #[test]
    fn inline_comment_sanitization_rejects_control_and_line_sep() {
        let mut sink = TapeSink::new(b"");
        let r = sink.init_regs();
        let (r, _) = sink.on_open(r, 0, NodeKind::Object, NodeRole::Value);
        let (r, _) = sink.on_scalar_bytes(r, b"a", NodeKind::String, NodeRole::Key, 0);
        let (r, _) = sink.on_scalar(r, 0, 0, NodeKind::True, NodeRole::Value, 0);
        let (r, _) = sink.on_close(r, 0, NodeKind::Object);
        sink.finish_regs(r);
        let tape = sink.finish(0).unwrap();

        for bad in [
            b"# bad\x00note".as_slice(),
            b"# bad\x0C".as_slice(),
            "# bad\u{0080}note".as_bytes(),
            "# bad\u{0085}note".as_bytes(),
            "# bad\u{009F}note".as_bytes(),
            "# bad\u{2028}note".as_bytes(),
            "# bad\u{FEFF}note".as_bytes(),
            "# bad\u{FFFE}note".as_bytes(),
            "# bad\u{FFFF}note".as_bytes(),
        ] {
            let mut facts = TreeFacts::new();
            let sp = facts.push_arena(bad).unwrap();
            facts.push(2, FactKind::Comment(sp));
            facts.finalize();
            let mut out = Vec::new();
            let mut w = YamlWriter::new(WriteOptions::default()).unwrap();
            let res = w
                .write_tree(&tape, Some(&facts), &mut out)
                .and_then(|_| w.finish(&mut out));
            assert!(
                res.is_err(),
                "expected error for bad inline comment {:?}",
                bad
            );

            // Bad comment in a secondary (`vdec.comments[1..]`) slot must also be rejected
            // rather than silently ignored when multi-comment inline slots are dropped.
            let mut multi_bad = TreeFacts::new();
            let ok_sp = multi_bad.push_arena(b"# ok").unwrap();
            let bad_sp = multi_bad.push_arena(bad).unwrap();
            multi_bad.push(2, FactKind::Comment(ok_sp));
            multi_bad.push(2, FactKind::Comment(bad_sp));
            multi_bad.finalize();
            let mut out2 = Vec::new();
            let mut w2 = YamlWriter::new(WriteOptions::default()).unwrap();
            let res2 = w2
                .write_tree(&tape, Some(&multi_bad), &mut out2)
                .and_then(|_| w2.finish(&mut out2));
            assert!(
                res2.is_err(),
                "expected error for bad secondary inline comment {:?}",
                bad
            );
        }

        // Valid multi-comment inline slots succeed and drop comments cleanly.
        let mut multi_ok = TreeFacts::new();
        let sp1 = multi_ok.push_arena(b"# ok1").unwrap();
        let sp2 = multi_ok.push_arena(b"# ok2").unwrap();
        multi_ok.push(2, FactKind::Comment(sp1));
        multi_ok.push(2, FactKind::Comment(sp2));
        multi_ok.finalize();
        let mut out = Vec::new();
        let mut w = YamlWriter::new(WriteOptions::default()).unwrap();
        let rep = w
            .write_tree(&tape, Some(&multi_ok), &mut out)
            .expect("valid multi-comment inline slot must succeed");
        w.finish(&mut out).expect("finish");
        assert_eq!(out, b"a: true\n");
        assert!(rep.dropped_facts.contains(FactMask::COMMENT));
    }

    #[test]
    fn block_comment_sanitization_rejects_control_and_line_sep() {
        let mut sink = TapeSink::new(b"");
        let r = sink.init_regs();
        let (r, _) = sink.on_open(r, 0, NodeKind::Object, NodeRole::Value);
        let (r, _) = sink.on_scalar_bytes(r, b"a", NodeKind::String, NodeRole::Key, 0);
        let (r, _) = sink.on_scalar(r, 0, 0, NodeKind::True, NodeRole::Value, 0);
        let (r, _) = sink.on_close(r, 0, NodeKind::Object);
        sink.finish_regs(r);
        let tape = sink.finish(0).unwrap();

        // Node 0 = root block comment (`write_tree` -> `emit_comments`),
        // Node 1 = key block comment (`emit_block_lead` -> `emit_comments`).
        for node_idx in [0u32, 1u32] {
            let mut ok_facts = TreeFacts::new();
            let sp = ok_facts.push_arena(b"# good comment").unwrap();
            ok_facts.push(node_idx, FactKind::Comment(sp));
            ok_facts.finalize();
            let mut out = Vec::new();
            let mut w = YamlWriter::new(WriteOptions::default()).unwrap();
            w.write_tree(&tape, Some(&ok_facts), &mut out)
                .and_then(|_| w.finish(&mut out))
                .expect("valid block comment must succeed");
            assert!(
                core::str::from_utf8(&out)
                    .unwrap()
                    .contains("# good comment")
            );

            for bad in [
                b"# bad\x00note".as_slice(),
                b"# bad\x0C".as_slice(),
                b"# ok\n# bad\x0C".as_slice(),
                "# bad\u{0080}note".as_bytes(),
                "# bad\u{0085}note".as_bytes(),
                "# bad\u{009F}note".as_bytes(),
                "# bad\u{2028}note".as_bytes(),
                "# bad\u{FEFF}note".as_bytes(),
                "# bad\u{FFFE}note".as_bytes(),
                "# bad\u{FFFF}note".as_bytes(),
            ] {
                let mut facts = TreeFacts::new();
                let sp = facts.push_arena(bad).unwrap();
                facts.push(node_idx, FactKind::Comment(sp));
                facts.finalize();
                let mut out = Vec::new();
                let mut w = YamlWriter::new(WriteOptions::default()).unwrap();
                let res = w
                    .write_tree(&tape, Some(&facts), &mut out)
                    .and_then(|_| w.finish(&mut out));
                assert!(
                    res.is_err(),
                    "expected error for bad block comment {:?} on node {node_idx}",
                    bad
                );
            }
        }
    }
}
