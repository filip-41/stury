//! Dual-mode YAML 1.2 parser (`YamlModePolicy`) driving lossless Concrete Syntax Tree
//! construction (`CstPolicy`), zero-CST `TreeTape` projection (`TapePolicy`), and zero-alloc
//! validation (`ValidatePolicy`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::vec::Vec;

use super::project::decode_scalar_token_cow;
use super::scalar::{
    YamlScalarStyle as YSS, classify_plain_token_kind_fast, decode_double_quoted_cow,
    parse_block_scalar_header, resolve_yaml_scalar_with_schema,
};
use super::{
    SK, TF, TK, TrK, TriviaPiece, count_leading_spaces, has_nl_byte, is_anchor_byte,
    is_flow_indicator, is_hws, is_nl, is_yaml_anchor_char, pack_yaml_meta,
};
use crate::formats::yaml::YamlSchema;
#[cfg(feature = "cst")]
use crate::model::cst::FormatId;
#[cfg(feature = "cst")]
use crate::model::cst::source::{SourceBuf, SpanRef};
#[cfg(feature = "cst")]
use crate::model::cst::tree::{CstBuilder, CstTree, NodeId, node_flags as NF};
use crate::model::diag::{CstLimitError, EditError as EE, eol_len};

#[inline(always)]
fn push_trivia(
    out: &mut Vec<TriviaPiece>,
    kind: TrK,
    start: usize,
    len: usize,
) -> Result<(), CstLimitError> {
    #[cfg(feature = "cst")]
    {
        TriviaPiece::push_split(out, kind, false, start, len)
    }
    #[cfg(not(feature = "cst"))]
    {
        let _ = (out, kind, start, len);
        Ok(())
    }
}

pub(crate) const DEFAULT_YAML_MAX_DEPTH: usize = 128;
pub(crate) const MAX_TAG_HANDLES_PER_DOC: usize = 64;
pub(crate) const MAX_TAG_PREFIX_BYTES: usize = 4096;

/// Stack-allocated anchor/tag spans used by zero-CST [`YamlModePolicy`] implementations.
#[derive(Clone, Copy, Default)]
pub(super) struct FastProps {
    pub(super) anchor: Option<(u32, u32)>,
    pub(super) tag: Option<(u32, u32)>,
    pub(super) first_start: Option<u32>,
    pub(super) last_ended_line: bool,
}

macro_rules! impl_fast_props_policy {
    () => {
        type Props = $crate::formats::yaml::cst::parse::FastProps;
        #[inline(always)]
        fn empty_props() -> Self::Props {
            $crate::formats::yaml::cst::parse::FastProps::default()
        }
        #[inline(always)]
        fn props_is_empty(p: &Self::Props) -> bool {
            p.anchor.is_none() && p.tag.is_none()
        }
        #[inline(always)]
        fn props_last_ended_line(p: &Self::Props) -> bool {
            p.last_ended_line
        }
        #[inline(always)]
        fn push_prop(
            p: &mut Self::Props,
            kind: $crate::formats::yaml::cst::TK,
            start: usize,
            end: usize,
            _: alloc::vec::Vec<$crate::formats::yaml::cst::TriviaPiece>,
            _: alloc::vec::Vec<$crate::formats::yaml::cst::TriviaPiece>,
            ended_line: bool,
        ) -> Result<(), $crate::model::diag::EditError> {
            $crate::formats::yaml::cst::parse::push_fast_prop(p, kind, start, end, ended_line)
        }
    };
}
pub(super) use impl_fast_props_policy;

/// ZST mode policy specializing [`YamlParser`] across lossless CST, zero-CST tape, and validation.
pub(super) trait YamlModePolicy: Sized {
    const COLLECT_TRIVIA: bool;
    const DEPTH_ERR: CstLimitError = CstLimitError::NodeLimitExceeded;
    type Sink;
    type NodeRef: Copy;
    type Props;

    fn src(s: &Self::Sink) -> &[u8];
    #[inline(always)]
    fn tag_limits(_s: &Self::Sink) -> (usize, usize) {
        (MAX_TAG_HANDLES_PER_DOC, MAX_TAG_PREFIX_BYTES)
    }
    fn empty_props() -> Self::Props;
    fn props_is_empty(p: &Self::Props) -> bool;
    fn props_last_ended_line(p: &Self::Props) -> bool;
    fn push_prop(
        p: &mut Self::Props,
        kind: TK,
        start: usize,
        end: usize,
        lead: Vec<TriviaPiece>,
        trail: Vec<TriviaPiece>,
        ended_line: bool,
    ) -> Result<(), EE>;

    #[inline(always)]
    fn start_root(_: &mut Self::Sink) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn finish_root(_: &mut Self::Sink, _: usize, _: &mut Vec<TriviaPiece>) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn start_doc(_: &mut Self::Sink) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn finish_doc(_: &mut Self::Sink) -> Result<bool, EE> {
        Ok(true)
    }
    fn on_directive(
        s: &mut Self::Sink,
        start: usize,
        end: usize,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE>;

    fn start_container(
        s: &mut Self::Sink,
        kind: SK,
        flow: bool,
        meta: u32,
        open_pos: usize,
        props: Self::Props,
    ) -> Result<Self::NodeRef, EE>;
    #[inline(always)]
    fn finish_container(_: &mut Self::Sink, _: usize) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn start_item(_: &mut Self::Sink, _: bool) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn finish_item(_: &mut Self::Sink) -> Result<(), EE> {
        Ok(())
    }
    fn start_entry(s: &mut Self::Sink, flow: bool) -> Result<Self::NodeRef, EE>;
    #[inline(always)]
    fn finish_entry(_: &mut Self::Sink) -> Result<(), EE> {
        Ok(())
    }
    fn mark_merge_key(s: &mut Self::Sink, entry: Self::NodeRef, map: Self::NodeRef, flow: bool);

    #[inline(always)]
    fn on_punct(
        _: &mut Self::Sink,
        _: usize,
        _: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        Ok(())
    }

    fn on_empty_null(
        s: &mut Self::Sink,
        props: Self::Props,
        pos: usize,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE>;

    fn on_alias(
        s: &mut Self::Sink,
        flow: bool,
        start: usize,
        end: usize,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE>;

    #[allow(clippy::too_many_arguments)]
    fn on_scalar(
        s: &mut Self::Sink,
        flow: bool,
        kind: TK,
        flags: u8,
        parent_indent: usize,
        start: usize,
        end: usize,
        props: Self::Props,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE>;

    #[allow(clippy::too_many_arguments)]
    #[inline(always)]
    fn on_plain_kv(
        s: &mut Self::Sink,
        ks: usize,
        ke: usize,
        vs: usize,
        ve: usize,
        _: bool,
        _: bool,
    ) -> Result<(), EE> {
        let _ = Self::start_entry(s, false)?;
        let mut e = Vec::new();
        Self::on_scalar(
            s,
            false,
            TK::SCALAR,
            0,
            0,
            ks,
            ke,
            Self::empty_props(),
            &mut e,
            &[],
        )?;
        Self::on_scalar(
            s,
            false,
            TK::SCALAR,
            0,
            0,
            vs,
            ve,
            Self::empty_props(),
            &mut e,
            &[],
        )?;
        Self::finish_entry(s)
    }

    #[inline(always)]
    fn on_plain_scalar_fast(
        s: &mut Self::Sink,
        start: usize,
        end: usize,
        _: bool,
    ) -> Result<(), EE> {
        let mut e = Vec::new();
        Self::on_scalar(
            s,
            false,
            TK::SCALAR,
            0,
            0,
            start,
            end,
            Self::empty_props(),
            &mut e,
            &[],
        )
    }
}

pub(super) fn record_fast_tag_directive<'a>(
    src: &'a [u8],
    start: usize,
    end: usize,
    handles: &mut BTreeMap<&'a str, &'a str>,
    max_handles: usize,
    max_prefix_bytes: usize,
) -> Result<(), EE> {
    if let Ok(text) = core::str::from_utf8(&src[start..end])
        && let Some((handle, pfx)) = parse_tag_directive(text, max_prefix_bytes)?
    {
        if handles.len() >= max_handles {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        if handles.insert(handle, pfx).is_some() {
            return Err(EE::SyntaxError);
        }
    }
    Ok(())
}

const FAST_PLAIN_START: [bool; 256] = {
    let mut t = [false; 256];
    let mut i = 0x21usize;
    while i < 256 {
        t[i] = !matches!(
            i as u8,
            b'@' | b'`'
                | b'%'
                | b','
                | b'['
                | b']'
                | b'{'
                | b'}'
                | b'|'
                | b'>'
                | b'#'
                | b'&'
                | b'*'
                | b'!'
                | b'\''
                | b'"'
                | b'-'
                | b'?'
                | b':'
                | 0x7F
        );
        i += 1;
    }
    t
};

const FAST_PLAIN_STOP: [bool; 256] = {
    let mut t = [false; 256];
    let (mut i, stops) = (0, *b"\n\r \t:#");
    while i < stops.len() {
        t[stops[i] as usize] = true;
        i += 1;
    }
    t
};

#[inline]
fn check_ctrl_byte(src: &[u8], b: u8) -> Result<(), EE> {
    if (b < 0x20 && !matches!(b, b'\t' | b'\n' | b'\r')) || b == 0x7F {
        if !crate::kern::utf8::validate_utf8(src) {
            return Err(EE::Limit(CstLimitError::InvalidUtf8));
        }
        return Err(EE::SyntaxError);
    }
    Ok(())
}

#[inline]
fn scan_yaml_bytes_swar(src: &[u8]) -> Result<bool, EE> {
    const HI: u64 = 0x8080_8080_8080_8080;
    const LO: u64 = 0x0101_0101_0101_0101;
    const SP: u64 = 0x2020_2020_2020_2020;
    const NL: u64 = 0x0A0A_0A0A_0A0A_0A0A;

    let (mut has_non_ascii, (chunks, rem)) = (false, src.as_chunks::<8>());
    for c in chunks {
        let w = u64::from_ne_bytes(*c);
        if (w & HI) == 0 {
            let lt20 = !((w | HI).wrapping_sub(SP)) & HI;
            let is_nl = !(((w ^ NL) | HI).wrapping_sub(LO)) & HI;
            if ((lt20 & !is_nl) | (w.wrapping_add(LO) & HI)) == 0 {
                continue;
            }
        } else {
            has_non_ascii = true;
        }
        for &b in c {
            check_ctrl_byte(src, b)?;
        }
    }
    for &b in rem {
        if b >= 0x80 {
            has_non_ascii = true;
        } else {
            check_ctrl_byte(src, b)?;
        }
    }
    Ok(has_non_ascii)
}

#[inline]
pub(super) fn check_yaml_input_bytes(src: &[u8]) -> Result<(), EE> {
    if src.len() > u32::MAX as usize {
        return Err(EE::Limit(CstLimitError::SourceTooLarge));
    }
    if scan_yaml_bytes_swar(src)? && !crate::kern::utf8::validate_utf8(src) {
        return Err(EE::Limit(CstLimitError::InvalidUtf8));
    }
    Ok(())
}

#[inline]
pub(super) fn push_fast_prop(
    p: &mut FastProps,
    kind: TK,
    start: usize,
    end: usize,
    ended_line: bool,
) -> Result<(), EE> {
    let s = u32::try_from(start).map_err(|_| EE::Limit(CstLimitError::SourceTooLarge))?;
    let e = u32::try_from(end).map_err(|_| EE::Limit(CstLimitError::SourceTooLarge))?;
    if p.first_start.is_none() {
        p.first_start = Some(s);
    }
    if kind == TK::ANCHOR {
        p.anchor = Some((s, e));
    } else {
        p.tag = Some((s, e));
    }
    p.last_ended_line = ended_line;
    Ok(())
}

pub(super) fn resolve_fast_tag<'a>(
    raw: &'a str,
    tag_handles: &BTreeMap<&'a str, &'a str>,
    expanded_tag_bytes: &mut usize,
    max_expanded_tag_bytes: usize,
) -> Result<Cow<'a, str>, EE> {
    let borrowed = if let Some(inner) = raw.strip_prefix("!<").and_then(|s| s.strip_suffix('>')) {
        inner
    } else if raw == "!" {
        raw
    } else {
        let rest = raw.strip_prefix('!').ok_or(EE::SyntaxError)?;
        let (handle, suffix, named) = match rest.find('!') {
            Some(b2) => (&raw[..=b2 + 1], &rest[b2 + 1..], true),
            None => ("!", rest, false),
        };
        if let Some(&pfx) = tag_handles.get(handle) {
            let total = pfx.len().saturating_add(suffix.len());
            let next = expanded_tag_bytes.saturating_add(total);
            if next > max_expanded_tag_bytes {
                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
            }
            *expanded_tag_bytes = next;
            let mut full = alloc::string::String::with_capacity(total);
            full.push_str(pfx);
            full.push_str(suffix);
            return Ok(Cow::Owned(full));
        }
        if named && handle != "!!" {
            return Err(EE::SyntaxError);
        }
        raw
    };
    let next = expanded_tag_bytes.saturating_add(borrowed.len());
    if next > max_expanded_tag_bytes {
        return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
    }
    *expanded_tag_bytes = next;
    Ok(Cow::Borrowed(borrowed))
}

pub(super) type YamlPolicyResult<S> = Result<(S, usize, bool), (EE, usize, S)>;

pub(super) fn parse_yaml_with_policy_offset<P: YamlModePolicy>(
    sink: P::Sink,
    max_depth: usize,
) -> YamlPolicyResult<P::Sink> {
    let mut p = YamlParser::<P> {
        st: YamlState::new(P::COLLECT_TRIVIA, max_depth),
        sink,
    };
    let res = (|| -> Result<(), EE> {
        P::start_root(&mut p.sink)?;
        let (mut doc_idx, mut prev_had_end) = (0usize, false);
        loop {
            while {
                let la_bom = p.peek_next_content();
                !la_bom.eof
                    && la_bom.at_col0
                    && p.st.last_bom_end != Some(la_bom.pos)
                    && p.src().get(la_bom.pos..la_bom.pos + 3) == Some(b"\xEF\xBB\xBF")
                    && ((doc_idx == 0 && la_bom.pos == 0)
                        || prev_had_end
                        || yaml_is_doc_marker_at(p.src(), la_bom.pos + 3, 0, b"---"))
            } {
                p.eat_leading_trivia(false)?;
                if P::COLLECT_TRIVIA {
                    push_trivia(&mut p.st.pending, TrK::Other, p.st.pos, 3)?;
                }
                p.st.has_pending = true;
                p.st.pos += 3;
                p.st.last_bom_end = Some(p.st.pos);
                p.st.col = 0;
                p.st.at_line_start = true;
            }
            if p.peek_next_content().eof {
                if doc_idx == 0 {
                    P::start_doc(&mut p.sink)?;
                    p.eat_leading_trivia(false)?;
                    p.emit_empty_null(P::empty_props(), false)?;
                    if !P::finish_doc(&mut p.sink)? {
                        return Ok(());
                    }
                }
                break;
            }
            let (had_end, cont) = p.parse_document(doc_idx, prev_had_end)?;
            prev_had_end = had_end;
            if !cont {
                return Ok(());
            }
            doc_idx += 1;
        }
        p.eat_leading_trivia(false)?;
        let eof = p.st.pos;
        p.st.has_pending = false;
        P::finish_root(&mut p.sink, eof, &mut p.st.pending)?;
        Ok(())
    })();
    match res {
        Ok(()) => Ok((p.sink, p.st.pos, p.st.pending.is_empty())),
        Err(e) => Err((e, p.st.pos, p.sink)),
    }
}

/// Parses a YAML 1.2 document or multi-document stream into a lossless [`CstTree`].
#[cfg(feature = "cst")]
pub fn parse_yaml_cst(src: SourceBuf) -> Result<CstTree, EE> {
    parse_yaml_cst_with_depth(src, DEFAULT_YAML_MAX_DEPTH)
}

/// Parses a YAML 1.2 document or stream with an explicit maximum container nesting `max_depth`.
#[cfg(feature = "cst")]
pub fn parse_yaml_cst_with_depth(src: SourceBuf, max_depth: usize) -> Result<CstTree, EE> {
    parse_yaml_cst_with_depth_offset(src, max_depth).map_err(|(e, _)| e)
}

#[cfg(feature = "cst")]
pub(crate) fn parse_yaml_cst_with_depth_offset(
    src: SourceBuf,
    max_depth: usize,
) -> Result<CstTree, (EE, usize)> {
    let _ = scan_yaml_bytes_swar(src.as_bytes()).map_err(|e| (e, 0))?;
    let expected_len = src.len();
    let (builder, end_pos, pending_empty) =
        parse_yaml_with_policy_offset::<CstPolicy>(CstBuilder::new(FormatId::Yaml, src), max_depth)
            .map_err(|(e, off, _)| (e, off))?;
    let tree = builder.finish().map_err(|e| (EE::from(e), 0))?;
    debug_assert_eq!(end_pos, expected_len, "lossless YAML parser dropped bytes");
    debug_assert!(pending_empty, "unattached YAML trivia at EOF");
    Ok(tree)
}

/// Strictly validates a YAML 1.2 document or multi-document stream without building a CST or
/// tape, enforcing the default maximum container nesting depth (`128`).
pub fn validate_yaml(src: &[u8]) -> Result<(), EE> {
    validate_yaml_with_depth(src, DEFAULT_YAML_MAX_DEPTH)
}

/// Strictly validates a YAML 1.2 document or multi-document stream without building a CST or
/// tape, enforcing `max_depth`.
pub fn validate_yaml_with_depth(src: &[u8], max_depth: usize) -> Result<(), EE> {
    validate_yaml_with_depth_and_schema(src, max_depth, YamlSchema::Core)
}

/// Strictly validates a YAML document or multi-document stream under `schema`, enforcing
/// `max_depth`.
pub fn validate_yaml_with_depth_and_schema(
    src: &[u8],
    max_depth: usize,
    schema: YamlSchema,
) -> Result<(), EE> {
    validate_yaml_with_depth_schema_dups_offset(
        src,
        max_depth,
        super::project::DuplicateKeyPolicy::Last,
        schema,
    )
    .map_err(|e| e.err)
}

/// Strictly validates a YAML 1.2 document or stream with explicit [`super::YamlProjectionLimits`].
pub fn validate_yaml_with_limits(
    src: &[u8],
    limits: super::project::YamlProjectionLimits,
) -> Result<(), EE> {
    validate_yaml_with_limits_and_schema(src, limits, YamlSchema::Core)
}

/// Strictly validates a YAML document or stream with explicit [`super::YamlProjectionLimits`]
/// and `schema`.
pub fn validate_yaml_with_limits_and_schema(
    src: &[u8],
    limits: super::project::YamlProjectionLimits,
    schema: YamlSchema,
) -> Result<(), EE> {
    validate_yaml_with_limits_schema_dups_offset(
        src,
        limits,
        super::project::DuplicateKeyPolicy::Last,
        schema,
    )
    .map_err(|e| e.err)
}

pub(crate) fn validate_yaml_with_depth_schema_dups_offset(
    src: &[u8],
    max_depth: usize,
    dup_policy: super::project::DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<(), super::project::YamlErrorInfo> {
    let limits = super::project::YamlProjectionLimits {
        max_depth,
        ..super::project::YamlProjectionLimits::for_source_len(src.len())
    };
    validate_yaml_with_limits_schema_dups_offset(src, limits, dup_policy, schema)
}

pub(crate) fn validate_yaml_with_depth_schema_dups_and_seed_offset(
    src: &[u8],
    max_depth: usize,
    dup_policy: super::project::DuplicateKeyPolicy,
    schema: YamlSchema,
    seed: u64,
) -> Result<(), super::project::YamlErrorInfo> {
    let limits = super::project::YamlProjectionLimits {
        max_depth,
        ..super::project::YamlProjectionLimits::for_source_len(src.len())
    };
    validate_yaml_with_limits_schema_dups_and_seed_offset(src, limits, dup_policy, schema, seed)
}

fn validate_yaml_with_limits_schema_dups_offset(
    src: &[u8],
    limits: super::project::YamlProjectionLimits,
    dup_policy: super::project::DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<(), super::project::YamlErrorInfo> {
    validate_yaml_with_limits_schema_dups_and_seed_offset(
        src,
        limits,
        dup_policy,
        schema,
        0x9E37_79B9_7F4A_7C15,
    )
}

fn validate_yaml_with_limits_schema_dups_and_seed_offset(
    src: &[u8],
    limits: super::project::YamlProjectionLimits,
    dup_policy: super::project::DuplicateKeyPolicy,
    schema: YamlSchema,
    seed: u64,
) -> Result<(), super::project::YamlErrorInfo> {
    if dup_policy == super::project::DuplicateKeyPolicy::Refuse {
        return super::project::validate_yaml_refuse_dups_with_limits_and_seed_offset(
            src, limits, schema, seed,
        );
    }
    check_yaml_input_bytes(src).map_err(|err| super::project::YamlErrorInfo::syntax(err, 0))?;
    let st = ValidateState {
        src,
        tag_handles: BTreeMap::new(),
        expanded_tag_bytes: 0,
        max_tag_handles: limits.max_tag_handles,
        max_tag_prefix_bytes: limits.max_tag_prefix_bytes,
        max_expanded_tag_bytes: limits.max_expanded_tag_bytes,
        allow_aliases: limits.allow_aliases,
        needs_full_resolve: false,
        schema,
    };
    let (done, _, _) = parse_yaml_with_policy_offset::<ValidatePolicy<'_>>(st, limits.max_depth)
        .map_err(|(err, offset, _)| super::project::YamlErrorInfo::syntax(err, offset))?;
    if done.needs_full_resolve {
        super::project::validate_yaml_docs_fast_with_limits_and_seed_offset(
            src, limits, dup_policy, schema, seed,
        )?;
    }
    Ok(())
}

#[cfg(feature = "cst")]
struct PendingProp(TK, SpanRef, Vec<TriviaPiece>, Vec<TriviaPiece>, bool);

#[cfg(feature = "cst")]
struct CstPolicy;

#[cfg(feature = "cst")]
impl CstPolicy {
    fn emit_props(b: &mut CstBuilder, props: Vec<PendingProp>) -> Result<(), EE> {
        for PendingProp(kind, span, lead, trail, _) in props {
            b.push_token(kind, 0, span, &lead, &trail)?;
        }
        Ok(())
    }
}

#[cfg(feature = "cst")]
impl YamlModePolicy for CstPolicy {
    const COLLECT_TRIVIA: bool = true;
    type Sink = CstBuilder;
    type NodeRef = NodeId;
    type Props = Vec<PendingProp>;

    #[inline]
    fn src(s: &Self::Sink) -> &[u8] {
        s.source_bytes()
    }
    #[inline]
    fn empty_props() -> Self::Props {
        Vec::new()
    }
    #[inline]
    fn props_is_empty(p: &Self::Props) -> bool {
        p.is_empty()
    }
    #[inline]
    fn props_last_ended_line(p: &Self::Props) -> bool {
        p.last().is_some_and(|x| x.4)
    }
    fn push_prop(
        p: &mut Self::Props,
        kind: TK,
        start: usize,
        end: usize,
        lead: Vec<TriviaPiece>,
        trail: Vec<TriviaPiece>,
        ended_line: bool,
    ) -> Result<(), EE> {
        p.push(PendingProp(
            kind,
            SpanRef::source(start, end - start)?,
            lead,
            trail,
            ended_line,
        ));
        Ok(())
    }
    fn start_root(s: &mut Self::Sink) -> Result<(), EE> {
        s.start_node(SK::ROOT, 0, 0)?;
        Ok(())
    }
    fn finish_root(
        s: &mut Self::Sink,
        eof: usize,
        pending: &mut Vec<TriviaPiece>,
    ) -> Result<(), EE> {
        s.push_token(TK::EOF, 0, SpanRef::source(eof, 0)?, pending, &[])?;
        pending.clear();
        s.finish_node()?;
        Ok(())
    }
    fn start_doc(s: &mut Self::Sink) -> Result<(), EE> {
        s.start_node(SK::YAML_DOCUMENT, 0, 0)?;
        Ok(())
    }
    fn finish_doc(s: &mut Self::Sink) -> Result<bool, EE> {
        s.finish_node()?;
        Ok(true)
    }
    fn on_directive(
        s: &mut Self::Sink,
        start: usize,
        end: usize,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE> {
        s.start_node(SK::YAML_DIRECTIVE, 0, 0)?;
        s.push_token(
            TK::DIRECTIVE,
            0,
            SpanRef::source(start, end - start)?,
            pending,
            trail,
        )?;
        pending.clear();
        s.finish_node()?;
        Ok(())
    }
    fn start_container(
        s: &mut Self::Sink,
        kind: SK,
        flow: bool,
        meta: u32,
        _open_pos: usize,
        props: Self::Props,
    ) -> Result<Self::NodeRef, EE> {
        let nid = s.start_node(kind, if flow { NF::FLOW } else { 0 }, meta)?;
        Self::emit_props(s, props)?;
        Ok(nid)
    }
    fn finish_container(s: &mut Self::Sink, _end_pos: usize) -> Result<(), EE> {
        s.finish_node()?;
        Ok(())
    }
    fn start_item(s: &mut Self::Sink, flow: bool) -> Result<(), EE> {
        s.start_node(SK::ITEM, if flow { NF::FLOW } else { 0 }, 0)?;
        Ok(())
    }
    fn finish_item(s: &mut Self::Sink) -> Result<(), EE> {
        s.finish_node()?;
        Ok(())
    }
    fn start_entry(s: &mut Self::Sink, flow: bool) -> Result<Self::NodeRef, EE> {
        Ok(s.start_node(SK::ENTRY, if flow { NF::FLOW } else { 0 }, 0)?)
    }
    fn finish_entry(s: &mut Self::Sink) -> Result<(), EE> {
        s.finish_node()?;
        Ok(())
    }
    fn mark_merge_key(s: &mut Self::Sink, entry: Self::NodeRef, map: Self::NodeRef, flow: bool) {
        s.set_node_kind(entry, SK::YAML_MERGE_KEY);
        s.set_node_flags(map, (if flow { NF::FLOW } else { 0 }) | NF::MERGED_MAP);
    }
    fn on_punct(
        s: &mut Self::Sink,
        start: usize,
        end: usize,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE> {
        s.push_token(
            TK::PUNCT,
            0,
            SpanRef::source(start, end - start)?,
            pending,
            trail,
        )?;
        pending.clear();
        Ok(())
    }
    fn on_empty_null(
        s: &mut Self::Sink,
        props: Self::Props,
        pos: usize,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE> {
        s.start_node(SK::SCALAR, 0, 0)?;
        Self::emit_props(s, props)?;
        s.push_token(TK::NULL, 0, SpanRef::source(pos, 0)?, pending, trail)?;
        pending.clear();
        s.finish_node()?;
        Ok(())
    }
    fn on_alias(
        s: &mut Self::Sink,
        flow: bool,
        start: usize,
        end: usize,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE> {
        s.start_node(SK::YAML_ALIAS, if flow { NF::FLOW } else { 0 }, 0)?;
        s.push_token(
            TK::ALIAS,
            0,
            SpanRef::source(start, end - start)?,
            pending,
            trail,
        )?;
        pending.clear();
        s.finish_node()?;
        Ok(())
    }
    fn on_scalar(
        s: &mut Self::Sink,
        flow: bool,
        kind: TK,
        flags: u8,
        _parent_indent: usize,
        start: usize,
        end: usize,
        props: Self::Props,
        pending: &mut Vec<TriviaPiece>,
        trail: &[TriviaPiece],
    ) -> Result<(), EE> {
        s.start_node(SK::SCALAR, if flow { NF::FLOW } else { 0 }, 0)?;
        Self::emit_props(s, props)?;
        s.push_token(
            kind,
            flags,
            SpanRef::source(start, end - start)?,
            pending,
            trail,
        )?;
        pending.clear();
        s.finish_node()?;
        Ok(())
    }
}

struct ValidateState<'a> {
    src: &'a [u8],
    tag_handles: BTreeMap<&'a str, &'a str>,
    expanded_tag_bytes: usize,
    max_tag_handles: usize,
    max_tag_prefix_bytes: usize,
    max_expanded_tag_bytes: usize,
    allow_aliases: bool,
    needs_full_resolve: bool,
    schema: YamlSchema,
}

impl<'a> ValidateState<'a> {
    #[inline(never)]
    fn check_tag(&mut self, ts: u32, te: u32) -> Result<Cow<'a, str>, EE> {
        let raw = core::str::from_utf8(&self.src[ts as usize..te as usize])
            .map_err(|_| EE::SyntaxError)?;
        resolve_fast_tag(
            raw,
            &self.tag_handles,
            &mut self.expanded_tag_bytes,
            self.max_expanded_tag_bytes,
        )
    }
}

struct ValidatePolicy<'a>(core::marker::PhantomData<&'a [u8]>);

impl<'a> YamlModePolicy for ValidatePolicy<'a> {
    const COLLECT_TRIVIA: bool = false;
    const DEPTH_ERR: CstLimitError = CstLimitError::DepthExceeded;
    type Sink = ValidateState<'a>;
    type NodeRef = ();
    impl_fast_props_policy!();

    #[inline(always)]
    fn src(s: &Self::Sink) -> &[u8] {
        s.src
    }
    #[inline(always)]
    fn tag_limits(s: &Self::Sink) -> (usize, usize) {
        (s.max_tag_handles, s.max_tag_prefix_bytes)
    }
    #[inline(always)]
    fn start_doc(s: &mut Self::Sink) -> Result<(), EE> {
        s.tag_handles.clear();
        Ok(())
    }
    fn on_directive(
        s: &mut Self::Sink,
        start: usize,
        end: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        record_fast_tag_directive(
            s.src,
            start,
            end,
            &mut s.tag_handles,
            s.max_tag_handles,
            s.max_tag_prefix_bytes,
        )
    }
    #[inline(always)]
    fn start_container(
        s: &mut Self::Sink,
        _: SK,
        _: bool,
        _: u32,
        _: usize,
        props: Self::Props,
    ) -> Result<(), EE> {
        if let Some((ts, te)) = props.tag {
            s.check_tag(ts, te)?;
        }
        Ok(())
    }
    #[inline(always)]
    fn start_entry(_: &mut Self::Sink, _: bool) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn mark_merge_key(s: &mut Self::Sink, _: (), _: (), _: bool) {
        s.needs_full_resolve = true;
    }
    #[inline(always)]
    fn on_empty_null(
        s: &mut Self::Sink,
        props: Self::Props,
        _: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        if let Some((ts, te)) = props.tag {
            let tag = s.check_tag(ts, te)?;
            resolve_yaml_scalar_with_schema(
                Cow::Borrowed(b""),
                YSS::Plain,
                Some(tag.as_ref()),
                s.schema,
            )?;
        }
        Ok(())
    }
    #[inline(always)]
    fn on_alias(
        s: &mut Self::Sink,
        _: bool,
        _: usize,
        _: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        if !s.allow_aliases {
            return Err(EE::SyntaxError);
        }
        s.needs_full_resolve = true;
        Ok(())
    }
    #[inline(always)]
    fn on_scalar(
        s: &mut Self::Sink,
        _: bool,
        _: TK,
        flags: u8,
        parent_indent: usize,
        start: usize,
        end: usize,
        props: Self::Props,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        if let Some((ts, te)) = props.tag {
            let tag = s.check_tag(ts, te)?;
            let raw = &s.src[start..end];
            let style = super::style_from_flags(flags, Some(raw));
            let (decoded, _) = decode_scalar_token_cow(raw, style, parent_indent)?;
            resolve_yaml_scalar_with_schema(decoded, style, Some(tag.as_ref()), s.schema)?;
        }
        Ok(())
    }
    #[inline(always)]
    fn on_plain_kv(
        _: &mut Self::Sink,
        _: usize,
        _: usize,
        _: usize,
        _: usize,
        _: bool,
        _: bool,
    ) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn on_plain_scalar_fast(_: &mut Self::Sink, _: usize, _: usize, _: bool) -> Result<(), EE> {
        Ok(())
    }
}

#[derive(Clone, Copy)]
struct Lookahead {
    pos: usize,
    col: usize,
    at_col0: bool,
    eof: bool,
    saw_tab: bool,
}

enum ParseFrame<P: YamlModePolicy> {
    BlockNode(isize, bool, bool, P::Props),
    BlockSeqLoop(usize),
    BlockMapLoop(P::NodeRef, usize),
    EntryValue(usize, bool),
    FlowLoop(Option<P::NodeRef>, bool),
    FlowAfterItem(Option<P::NodeRef>, bool),
    FlowPairAfterKey(P::NodeRef, P::NodeRef, u8, bool, bool),
    FlowNode(P::Props, bool, bool),
    FinishItem,
    FinishEntry,
    FinishContainer,
}

struct YamlState {
    pos: usize,
    col: usize,
    at_line_start: bool,
    has_pending: bool,
    last_token_end: usize,
    last_bom_end: Option<usize>,
    pending: Vec<TriviaPiece>,
    trail_scratch: Vec<TriviaPiece>,
    la_cache: Option<(usize, Lookahead)>,
    colon_cache: Option<(usize, bool)>,
    flow_close_cache: BTreeMap<usize, usize>,
    flow_unclosed_line_end: usize,
    flow_min_indent: isize,
    last_flow_plain_key: Option<(usize, usize)>,
    max_depth: usize,
    depth: usize,
}

impl YamlState {
    fn new(collect_trivia: bool, max_depth: usize) -> Self {
        Self {
            pos: 0,
            col: 0,
            at_line_start: true,
            has_pending: false,
            last_token_end: 0,
            last_bom_end: None,
            pending: if collect_trivia {
                Vec::with_capacity(16)
            } else {
                Vec::new()
            },
            trail_scratch: if collect_trivia {
                Vec::with_capacity(8)
            } else {
                Vec::new()
            },
            la_cache: None,
            colon_cache: None,
            flow_close_cache: BTreeMap::new(),
            flow_unclosed_line_end: 0,
            flow_min_indent: -1,
            last_flow_plain_key: None,
            max_depth,
            depth: 0,
        }
    }

    #[inline(always)]
    fn is_any_doc_marker(&self, src: &[u8], pos: usize, col: usize) -> bool {
        if col != 0 {
            return false;
        }
        if self.last_bom_end == Some(pos) && src.get(pos..pos + 3) == Some(b"\xEF\xBB\xBF") {
            return false;
        }
        yaml_is_any_doc_marker(src, pos, 0)
    }

    #[inline(always)]
    fn advance(&mut self, n: usize) {
        self.pos += n;
        self.col += n;
    }

    #[inline(always)]
    fn enter_depth(&mut self, err: CstLimitError) -> Result<(), EE> {
        if self.depth >= self.max_depth {
            return Err(EE::Limit(err));
        }
        self.depth += 1;
        Ok(())
    }

    fn eat_run<const TRIVIA: bool>(
        &mut self,
        src: &[u8],
        byte: u8,
        kind: TrK,
        out: &mut Vec<TriviaPiece>,
    ) -> Result<bool, EE> {
        let start = self.pos;
        while src.get(self.pos) == Some(&byte) {
            self.advance(1);
        }
        if self.pos > start {
            if TRIVIA {
                push_trivia(out, kind, start, self.pos - start)?;
            }
            Ok(true)
        } else {
            Ok(false)
        }
    }

    fn eat_newline_into<const TRIVIA: bool>(
        &mut self,
        src: &[u8],
        out: &mut Vec<TriviaPiece>,
    ) -> Result<bool, EE> {
        if !src.get(self.pos).is_some_and(|&b| is_nl(b)) {
            return Ok(false);
        }
        let (start, len) = (self.pos, eol_len(src, self.pos));
        self.pos += len;
        if TRIVIA {
            push_trivia(out, TrK::Newline, start, len)?;
        }
        (self.col, self.at_line_start) = (0, true);
        Ok(true)
    }

    fn eat_comment_into<const TRIVIA: bool>(
        &mut self,
        src: &[u8],
        out: &mut Vec<TriviaPiece>,
    ) -> Result<(), EE> {
        let (start, end) = (self.pos, yaml_skip_to_eol(src, self.pos));
        self.advance(end - start);
        if TRIVIA {
            push_trivia(out, TrK::LineComment, start, end - start)?;
        }
        Ok(())
    }

    #[inline(never)]
    fn eat_same_line_trailing<const TRIVIA: bool>(
        &mut self,
        src: &[u8],
        allow_nl: bool,
        out: &mut Vec<TriviaPiece>,
    ) -> Result<bool, EE> {
        let mut saw_ws = false;
        while self.eat_run::<TRIVIA>(src, b' ', TrK::Space, out)?
            || self.eat_run::<TRIVIA>(src, b'\t', TrK::Tab, out)?
        {
            saw_ws = true;
        }
        if allow_nl {
            if src.get(self.pos) == Some(&b'#') && (saw_ws || self.at_line_start || out.is_empty())
            {
                self.eat_comment_into::<TRIVIA>(src, out)?;
            }
            if self.eat_newline_into::<TRIVIA>(src, out)? {
                return Ok(true);
            }
        }
        Ok(self.pos >= src.len())
    }

    #[inline(never)]
    fn eat_leading_trivia<const TRIVIA: bool>(
        &mut self,
        src: &[u8],
        in_flow: bool,
    ) -> Result<(), EE> {
        if !TRIVIA
            && !in_flow
            && let Some((cp, la)) = self.la_cache
            && cp == self.pos
            && !la.saw_tab
            && !(la.pos == self.pos && src.get(self.pos) == Some(&b'#'))
        {
            self.has_pending |= la.pos > self.pos;
            self.pos = la.pos;
            self.col = la.col;
            self.at_line_start = la.eof;
            return Ok(());
        }
        let mut buf = if TRIVIA {
            core::mem::take(&mut self.pending)
        } else {
            Vec::new()
        };
        let mut pushed = self.has_pending;
        loop {
            let (line_start, mut saw_tab) = (self.pos, false);
            let line_spaces = if self.at_line_start {
                let s0 = self.pos;
                if self.eat_run::<TRIVIA>(
                    src,
                    b' ',
                    if in_flow { TrK::Space } else { TrK::Indent },
                    &mut buf,
                )? {
                    pushed = true;
                }
                Some(self.pos - s0)
            } else {
                None
            };
            while let Some(&b @ (b' ' | b'\t')) = src.get(self.pos) {
                saw_tab |= b == b'\t';
                if self.eat_run::<TRIVIA>(
                    src,
                    b,
                    if b == b'\t' { TrK::Tab } else { TrK::Space },
                    &mut buf,
                )? {
                    pushed = true;
                }
            }
            if src.get(self.pos) == Some(&b'#')
                && (self.pos > line_start
                    || self.at_line_start
                    || pushed
                    || self.pos.checked_sub(1).is_some_and(|p| is_hws(src[p])))
            {
                self.eat_comment_into::<TRIVIA>(src, &mut buf)?;
                pushed = true;
            }
            if self.eat_newline_into::<TRIVIA>(src, &mut buf)? {
                pushed = true;
                continue;
            }
            if TRIVIA {
                self.pending = buf;
            }
            self.has_pending = pushed;
            if self.pos < src.len() {
                if let Some(sp) = line_spaces {
                    if in_flow {
                        let is_close = matches!(src[self.pos], b']' | b'}');
                        let bad_indent = self.flow_min_indent >= 0
                            && if is_close && !saw_tab {
                                (sp as isize) < self.flow_min_indent
                            } else {
                                (sp as isize) <= self.flow_min_indent
                            };
                        if (sp == 0 && !saw_tab && self.is_any_doc_marker(src, self.pos, 0))
                            || bad_indent
                        {
                            return Err(EE::SyntaxError);
                        }
                    }
                    self.at_line_start = false;
                }
                if !in_flow && saw_tab {
                    let b = src[self.pos];
                    if (matches!(b, b'-' | b'?' | b':') && yaml_is_sep(src, self.pos + 1, false))
                        || self.line_has_block_mapping_colon_cached(src, self.pos)
                    {
                        return Err(EE::SyntaxError);
                    }
                }
            }
            return Ok(());
        }
    }

    #[inline(always)]
    fn peek_next_content(&mut self, src: &[u8]) -> Lookahead {
        if let Some((cp, la)) = self.la_cache
            && cp == self.pos
        {
            return la;
        }
        let la = yaml_peek_content_from(src, self.pos, self.col, self.at_line_start);
        self.la_cache = Some((self.pos, la));
        la
    }

    #[inline(always)]
    fn line_has_block_mapping_colon_cached(&mut self, src: &[u8], i: usize) -> bool {
        if let Some((cp, res)) = self.colon_cache
            && cp == i
        {
            return res;
        }
        let res = self.has_mapping_colon_ahead::<false>(src, i);
        self.colon_cache = Some((i, res));
        res
    }

    #[inline]
    fn is_rest_of_line_empty_or_comment(&self, src: &[u8]) -> bool {
        let i = yaml_skip_hws(src, self.pos);
        let ws = i > self.pos;
        src.get(i)
            .is_none_or(|&b| is_nl(b) || (b == b'#' && (ws || self.at_line_start)))
    }

    #[inline(never)]
    fn scan_directive(
        &mut self,
        src: &[u8],
        seen_yaml: &mut bool,
        seen_tags: &mut BTreeSet<Vec<u8>>,
        max_tag_handles: usize,
        max_tag_prefix_bytes: usize,
    ) -> Result<(usize, usize), EE> {
        let (start, mut end) = (self.pos, self.pos);
        while end < src.len()
            && !is_nl(src[end])
            && !(src[end] == b'#' && end > start && is_hws(src[end - 1]))
        {
            end += 1;
        }
        while end > start && is_hws(src[end - 1]) {
            end -= 1;
        }
        validate_directive(
            &src[start..end],
            seen_yaml,
            seen_tags,
            max_tag_handles,
            max_tag_prefix_bytes,
        )?;
        self.advance(end - start);
        self.at_line_start = false;
        self.last_token_end = end;
        Ok((start, end))
    }

    #[inline(never)]
    fn scan_quoted_scalar(
        &mut self,
        src: &[u8],
        min_indent: isize,
        double: bool,
    ) -> Result<(usize, usize), EE> {
        let (start, quote, mut closed, mut saw_esc_or_nl) =
            (self.pos, if double { b'"' } else { b'\'' }, false, false);
        self.advance(1);
        while self.pos < src.len() {
            if !double && let Some(rel) = memchr::memchr3(b'\'', b'\n', b'\r', &src[self.pos..]) {
                self.advance(rel);
            } else if !double {
                self.advance(src.len() - self.pos);
                break;
            }
            let b = src[self.pos];
            if double && b == b'\\' {
                saw_esc_or_nl = true;
                self.advance(1);
                if !is_nl(*src.get(self.pos).ok_or(EE::SyntaxError)?) {
                    self.advance(1);
                    continue;
                }
            } else if b == quote {
                let step = 1 + usize::from(!double && src.get(self.pos + 1) == Some(&b'\''));
                self.advance(step);
                if step == 1 {
                    closed = true;
                    break;
                }
                continue;
            } else if !is_nl(b) {
                self.advance(1);
                continue;
            }
            saw_esc_or_nl = true;
            self.pos += eol_len(src, self.pos);
            self.col = 0;
            if self.is_any_doc_marker(src, self.pos, 0) {
                return Err(EE::SyntaxError);
            }
            if min_indent >= 0 {
                let sp = count_leading_spaces(&src[self.pos..]);
                if src.get(self.pos + sp).is_some_and(|&c| !is_nl(c)) && (sp as isize) <= min_indent
                {
                    return Err(EE::SyntaxError);
                }
            }
        }
        if !closed {
            return Err(EE::SyntaxError);
        }
        let end = self.pos;
        if double && saw_esc_or_nl {
            decode_double_quoted_cow(&src[start..end])?;
        }
        Ok((start, end))
    }

    #[inline(never)]
    fn scan_block_scalar(
        &mut self,
        src: &[u8],
        parent_indent: isize,
    ) -> Result<(usize, usize), EE> {
        let start = self.pos;
        let after_hdr = yaml_next_line_start(src, start);
        let hdr = parse_block_scalar_header(&src[start..after_hdr])?;

        let (mut cur, mut end) = (after_hdr, after_hdr);
        let (mut content_indent, mut max_empty_sp) = (
            hdr.explicit_indent
                .map(|m| parent_indent.max(0) as usize + m),
            0usize,
        );
        while cur < src.len() && !self.is_any_doc_marker(src, cur, 0) {
            let sp = count_leading_spaces(&src[cur..]);
            cur += sp;
            if src.get(cur).is_none_or(|&b| is_nl(b)) {
                if content_indent.is_none() {
                    max_empty_sp = max_empty_sp.max(sp);
                }
                if cur < src.len() {
                    cur += eol_len(src, cur);
                }
                end = cur;
                continue;
            }
            let ci = match content_indent {
                Some(c) => c,
                None => {
                    if (sp as isize) <= parent_indent
                        || (parent_indent < 0 && sp == 0 && src[cur] == b'#')
                    {
                        if src[cur] == b'\t' {
                            return Err(EE::SyntaxError);
                        }
                        break;
                    }
                    if max_empty_sp > sp {
                        return Err(EE::SyntaxError);
                    }
                    content_indent = Some(sp);
                    sp
                }
            };
            if sp < ci {
                if src[cur] == b'\t' {
                    return Err(EE::SyntaxError);
                }
                break;
            }
            cur = yaml_next_line_start(src, cur);
            end = cur;
        }
        let ended_nl = end > start && is_nl(src[end - 1]);
        self.pos = end;
        (self.col, self.at_line_start) = if ended_nl {
            (0, true)
        } else {
            (self.col + end - start, false)
        };
        self.last_token_end = end;
        self.has_pending = false;
        Ok((start, end))
    }

    #[inline(never)]
    fn scan_plain_scalar(
        &mut self,
        src: &[u8],
        min_indent: isize,
        in_flow: bool,
        is_key: bool,
    ) -> Result<(usize, usize), EE> {
        let start = self.pos;
        let sep_next = yaml_is_sep(src, self.pos + 1, in_flow);
        if src.get(self.pos).is_some_and(|&b| {
            b"@`%,[]{}|>#&*!'\"".contains(&b) || (matches!(b, b'-' | b'?' | b':') && sep_next)
        }) {
            return Err(EE::SyntaxError);
        }
        let (mut last_non_ws, mut cur, mut cur_col) = (start, start, self.col);
        loop {
            while cur < src.len() {
                let b = src[cur];
                if is_nl(b)
                    || (in_flow && is_flow_indicator(b))
                    || (b == b'#' && cur > start && is_hws(src[cur - 1]))
                    || (b == b':' && yaml_is_sep(src, cur + 1, in_flow))
                {
                    break;
                }
                (cur, cur_col) = (cur + 1, cur_col + 1);
                if !is_hws(b) {
                    last_non_ws = cur;
                }
            }
            if is_key {
                break;
            }
            let next = yaml_skip_hws(src, cur);
            if src.get(next).is_none_or(|&b| b == b'#') {
                break;
            }
            let (mut scan, mut saw_nl) = (next, false);
            while src.get(scan).is_some_and(|&b| is_nl(b)) {
                (scan, saw_nl) = (scan + eol_len(src, scan), true);
                let ws_end = yaml_skip_hws(src, scan);
                if src.get(ws_end).is_some_and(|&b| is_nl(b)) {
                    scan = ws_end;
                } else {
                    break;
                }
            }
            if !saw_nl || scan >= src.len() {
                break;
            }
            let next_col = count_leading_spaces(&src[scan..]);
            scan += next_col;
            if scan >= src.len()
                || src[scan] == b'#'
                || self.is_any_doc_marker(src, scan, next_col)
                || (min_indent >= 0 && (next_col as isize) <= min_indent)
                || (in_flow && is_flow_indicator(src[scan]))
                || yaml_is_indicator_at(src, scan, b':', in_flow)
                || (!in_flow && self.has_mapping_colon_ahead::<false>(src, scan))
            {
                break;
            }
            (cur, cur_col) = (scan, next_col);
        }
        if last_non_ws == start {
            return Err(EE::SyntaxError);
        }
        self.pos = last_non_ws;
        self.col = cur_col.saturating_sub(cur.saturating_sub(last_non_ws));
        Ok((start, last_non_ws))
    }

    #[inline(never)]
    fn skip_balanced_flow(&mut self, src: &[u8], start: usize, same_line: bool) -> Option<usize> {
        if let Some(&end) = self.flow_close_cache.get(&start) {
            return (end != usize::MAX
                && (!same_line || !src[start..end].iter().any(|&b| is_nl(b))))
            .then_some(end);
        }
        if same_line && start < self.flow_unclosed_line_end {
            return None;
        }
        let (mut i, mut opens) = (start, Vec::new());
        while i < src.len() && (!same_line || !is_nl(src[i])) {
            match src[i] {
                b'[' | b'{' => {
                    opens.push(i);
                    i += 1;
                }
                b']' | b'}' => {
                    let open_pos = opens.pop()?;
                    let expect = if src[open_pos] == b'[' { b']' } else { b'}' };
                    if src[i] != expect {
                        opens.push(open_pos);
                        break;
                    }
                    i += 1;
                    self.flow_close_cache.insert(open_pos, i);
                    if opens.is_empty() {
                        return Some(i);
                    }
                }
                b'\'' | b'"' => i = yaml_skip_quoted_scan(src, i, same_line),
                b'#' if i == 0 || is_hws(src[i - 1]) || is_nl(src[i - 1]) => {
                    i = yaml_skip_to_eol(src, i);
                    if same_line {
                        break;
                    }
                }
                _ => i += 1,
            }
        }
        if !same_line {
            for open_pos in opens {
                self.flow_close_cache.insert(open_pos, usize::MAX);
            }
        } else {
            self.flow_unclosed_line_end = self.flow_unclosed_line_end.max(i);
        }
        None
    }

    #[inline(never)]
    fn has_mapping_colon_ahead<const IN_FLOW: bool>(&mut self, src: &[u8], mut i: usize) -> bool {
        for _ in 0..2 {
            match src.get(i).copied() {
                Some(b'&') => i = yaml_skip_hws(src, yaml_skip_anchor_bytes(src, i + 1)),
                Some(b'!') => {
                    i = yaml_skip_hws(src, yaml_scan_prop_end(src, i, false).unwrap_or(src.len()));
                }
                _ => break,
            }
        }
        match src.get(i).copied() {
            None => false,
            Some(b'\n' | b'\r' | b'#') if !IN_FLOW => false,
            Some(b']' | b'}' | b',') if IN_FLOW => false,
            Some(b'?') if IN_FLOW && yaml_is_sep(src, i + 1, true) => true,
            Some(b':') if yaml_is_sep(src, i + 1, IN_FLOW) => true,
            Some(b'-' | b'?' | b'|' | b'>') if !IN_FLOW && yaml_is_sep(src, i + 1, false) => false,
            Some(b'\'' | b'"') => {
                let p = yaml_skip_hws(src, yaml_skip_quoted_scan(src, i, !IN_FLOW));
                yaml_is_colon_at::<IN_FLOW>(src, p, true)
            }
            Some(b'[' | b'{') => self.skip_balanced_flow(src, i, !IN_FLOW).is_some_and(|p| {
                let q = yaml_skip_hws(src, p);
                yaml_is_colon_at::<IN_FLOW>(src, q, true)
            }),
            Some(b'*') => {
                let p = yaml_skip_hws(src, yaml_skip_anchor_bytes(src, i + 1));
                yaml_is_colon_at::<IN_FLOW>(src, p, false)
            }
            Some(_) => {
                let ks = i;
                while i < src.len() && !is_nl(src[i]) && (!IN_FLOW || !is_flow_indicator(src[i])) {
                    if src[i] == b'#' && i > ks && is_hws(src[i - 1]) {
                        return false;
                    }
                    if yaml_is_colon_at::<IN_FLOW>(src, i, false) {
                        return true;
                    }
                    i += 1;
                }
                false
            }
        }
    }
}

#[inline(always)]
fn yaml_is_sep(src: &[u8], i: usize, in_flow: bool) -> bool {
    src.get(i)
        .is_none_or(|&b| is_hws(b) || is_nl(b) || (in_flow && is_flow_indicator(b)))
}
#[inline(always)]
fn yaml_is_indicator_at(src: &[u8], pos: usize, ch: u8, in_flow: bool) -> bool {
    src.get(pos) == Some(&ch) && yaml_is_sep(src, pos + 1, in_flow)
}
#[inline(always)]
fn yaml_skip_hws(src: &[u8], mut i: usize) -> usize {
    while i < src.len() && is_hws(src[i]) {
        i += 1;
    }
    i
}
#[inline(always)]
fn yaml_skip_to_eol(src: &[u8], i: usize) -> usize {
    i + memchr::memchr2(b'\n', b'\r', &src[i..]).unwrap_or(src.len() - i)
}
fn yaml_next_line_start(src: &[u8], pos: usize) -> usize {
    let i = yaml_skip_to_eol(src, pos);
    if i < src.len() {
        i + eol_len(src, i)
    } else {
        i
    }
}
fn yaml_skip_anchor_bytes(src: &[u8], mut i: usize) -> usize {
    while i < src.len() {
        let b = src[i];
        if b < 0x80 {
            if !is_anchor_byte(b) {
                break;
            }
            i += 1;
        } else {
            let Ok(s) = core::str::from_utf8(&src[i..src.len().min(i + 4)])
                .or_else(|e| core::str::from_utf8(&src[i..i + e.valid_up_to()]))
            else {
                break;
            };
            let Some(ch) = s.chars().next() else { break };
            if !is_yaml_anchor_char(ch) {
                break;
            }
            i += ch.len_utf8();
        }
    }
    i
}
#[inline(always)]
fn yaml_is_doc_marker_at(src: &[u8], pos: usize, col: usize, m: &[u8; 3]) -> bool {
    col == 0 && src.get(pos..pos + 3) == Some(m.as_slice()) && yaml_is_sep(src, pos + 3, false)
}
#[inline(always)]
fn yaml_is_any_doc_marker(src: &[u8], pos: usize, col: usize) -> bool {
    if col != 0 {
        return false;
    }
    let Some(head) = src.get(pos..pos + 3) else {
        return false;
    };
    if matches!(head, b"---" | b"...") {
        return yaml_is_sep(src, pos + 3, false);
    }
    head == b"\xEF\xBB\xBF" && yaml_is_doc_marker_at(src, pos + 3, 0, b"---")
}
fn yaml_peek_content_from(src: &[u8], mut i: usize, mut col: usize, mut at_ls: bool) -> Lookahead {
    loop {
        let ls = i;
        let mut at_col0 = at_ls && col == 0;
        let (next, saw_tab) = if at_ls {
            let sp = count_leading_spaces(&src[i..]);
            col += sp;
            let end_hws = yaml_skip_hws(src, i + sp);
            if end_hws > i {
                at_col0 = false;
            }
            (end_hws, end_hws > i + sp)
        } else {
            let mut end_hws = i;
            let mut tab = false;
            while end_hws < src.len() {
                match src[end_hws] {
                    b' ' => end_hws += 1,
                    b'\t' => {
                        tab = true;
                        end_hws += 1;
                    }
                    _ => break,
                }
            }
            col += end_hws - i;
            if end_hws > i {
                at_col0 = false;
            }
            (end_hws, tab)
        };
        i = next;
        if src.get(i) == Some(&b'#') && (at_ls || i > ls) {
            i = yaml_skip_to_eol(src, i);
        }
        if src.get(i).is_some_and(|&b| is_nl(b)) {
            (i, col, at_ls) = (i + eol_len(src, i), 0, true);
            continue;
        }
        return Lookahead {
            pos: i,
            col,
            at_col0,
            eof: i >= src.len(),
            saw_tab,
        };
    }
}

#[inline(always)]
fn fast_peek_block_content(
    src: &[u8],
    mut i: usize,
    mut col: usize,
    at_ls: bool,
) -> (usize, usize, bool, bool) {
    loop {
        if !at_ls {
            let start = i;
            while i < src.len() && src[i] == b' ' {
                i += 1;
            }
            col += i - start;
            return match src.get(i).copied() {
                None => (src.len(), col, false, false),
                Some(b'\t' | b'#' | b'\n' | b'\r') => (i, col, false, true),
                Some(_) => (i, col, false, false),
            };
        }
        let sp = count_leading_spaces(&src[i..]);
        let j = i + sp;
        match src.get(j).copied() {
            None => return (src.len(), sp, sp == 0, false),
            Some(b'\n') => {
                i = j + 1;
                col = 0;
            }
            Some(b'\r') => {
                i = j + eol_len(src, j);
                col = 0;
            }
            Some(b'#') => {
                let e = yaml_skip_to_eol(src, j);
                i = if e < src.len() {
                    e + eol_len(src, e)
                } else {
                    e
                };
                col = 0;
            }
            Some(b'\t') => return (j, sp, false, true),
            Some(_) => return (j, sp, sp == 0, false),
        }
    }
}

/// Returns `true` if `after_eol` guarantees a single-line plain scalar cannot continue at
/// `min_col`, returning `Some((pos, col, at_col0))` when `after_eol` starts the next content line.
#[inline(always)]
fn plain_stops_at_eol(
    src: &[u8],
    after_eol: usize,
    min_col: usize,
    saw_comment: bool,
) -> (bool, Option<(usize, usize, bool)>) {
    if saw_comment || after_eol >= src.len() {
        return (true, None);
    }
    let nsp = count_leading_spaces(&src[after_eol..]);
    let next = after_eol + nsp;
    match src.get(next).copied() {
        None | Some(b'#') => (true, None),
        Some(b'\n' | b'\r' | b'\t') => (false, None),
        Some(_) if nsp <= min_col => (true, Some((next, nsp, nsp == 0))),
        Some(_) => (false, None),
    }
}

/// Scans a single-line plain scalar body starting at `start` (already verified valid start byte).
/// Stops at `\n`, `\r`, ` #` comment, or `: ` mapping colon.
/// Returns `(trimmed_end, stop_pos, saw_colon_sep, saw_comment, is_ascii)`.
#[inline(always)]
fn scan_fast_plain_line(src: &[u8], start: usize) -> (usize, usize, bool, bool, bool) {
    let mut i = start + 1;
    let mut acc = src[start];
    let mut end = i;
    loop {
        while i < src.len() && !FAST_PLAIN_STOP[src[i] as usize] {
            acc |= src[i];
            i += 1;
            end = i;
        }
        if i >= src.len() {
            return (end, i, false, false, acc < 0x80);
        }
        match src[i] {
            b'\n' | b'\r' => return (end, i, false, false, acc < 0x80),
            b':' => {
                if yaml_is_sep(src, i + 1, false) {
                    return (end, i, true, false, acc < 0x80);
                }
                i += 1;
                end = i;
            }
            b' ' | b'\t' => i += 1,
            b'#' => {
                if is_hws(src[i - 1]) {
                    return (end, yaml_skip_to_eol(src, i), false, true, acc < 0x80);
                }
                i += 1;
                end = i;
            }
            _ => unreachable!(),
        }
    }
}
fn yaml_scan_prop_end(src: &[u8], start: usize, is_anc: bool) -> Result<usize, EE> {
    let i = start + 1;
    if is_anc {
        let end = yaml_skip_anchor_bytes(src, i);
        return (end > i).then_some(end).ok_or(EE::SyntaxError);
    }
    if src.get(i) == Some(&b'<') {
        let rel = src[i + 1..]
            .iter()
            .position(|&b| b == b'>' || b <= 0x20)
            .ok_or(EE::SyntaxError)?;
        return (src[i + 1 + rel] == b'>')
            .then_some(i + 2 + rel)
            .ok_or(EE::SyntaxError);
    }
    Ok(yaml_skip_anchor_bytes(src, i))
}
fn yaml_skip_quoted_scan(src: &[u8], mut i: usize, same_line: bool) -> usize {
    let q = src[i];
    i += 1;
    while i < src.len() && (!same_line || !is_nl(src[i])) {
        if q == b'"' && src[i] == b'\\' {
            i = (i + 2).min(src.len());
        } else if src[i] == q {
            if q == b'\'' && src.get(i + 1) == Some(&b'\'') {
                i += 2;
            } else {
                return i + 1;
            }
        } else {
            i += 1;
        }
    }
    i
}
#[inline(always)]
fn yaml_is_colon_at<const IN_FLOW: bool>(src: &[u8], p: usize, json_key: bool) -> bool {
    src.get(p) == Some(&b':') && ((IN_FLOW && json_key) || yaml_is_sep(src, p + 1, IN_FLOW))
}

struct YamlParser<P: YamlModePolicy> {
    st: YamlState,
    sink: P::Sink,
}

impl<P: YamlModePolicy> YamlParser<P> {
    #[inline(always)]
    fn src(&self) -> &[u8] {
        P::src(&self.sink)
    }
    #[inline(always)]
    fn peek(&self) -> Option<u8> {
        self.src().get(self.st.pos).copied()
    }
    #[inline(always)]
    fn is_sep(&self, i: usize, in_flow: bool) -> bool {
        yaml_is_sep(self.src(), i, in_flow)
    }
    #[inline(always)]
    fn is_indicator_at(&self, pos: usize, ch: u8, in_flow: bool) -> bool {
        yaml_is_indicator_at(self.src(), pos, ch, in_flow)
    }
    #[inline(always)]
    fn is_doc_marker_la(&self, la: Lookahead, m: &[u8; 3]) -> bool {
        la.at_col0 && yaml_is_doc_marker_at(self.src(), la.pos, 0, m)
    }
    #[inline(always)]
    fn is_any_doc_marker_la(&self, la: Lookahead) -> bool {
        la.at_col0 && self.st.is_any_doc_marker(self.src(), la.pos, 0)
    }
    #[inline(always)]
    fn eat_same_line_trailing(
        &mut self,
        allow_nl: bool,
        out: &mut Vec<TriviaPiece>,
    ) -> Result<bool, EE> {
        let src = P::src(&self.sink);
        if P::COLLECT_TRIVIA {
            self.st.eat_same_line_trailing::<true>(src, allow_nl, out)
        } else {
            self.st.eat_same_line_trailing::<false>(src, allow_nl, out)
        }
    }
    #[inline(always)]
    fn eat_leading_trivia(&mut self, in_flow: bool) -> Result<(), EE> {
        let src = P::src(&self.sink);
        if P::COLLECT_TRIVIA {
            self.st.eat_leading_trivia::<true>(src, in_flow)
        } else {
            self.st.eat_leading_trivia::<false>(src, in_flow)
        }
    }
    #[inline(always)]
    fn peek_next_content(&mut self) -> Lookahead {
        let src = P::src(&self.sink);
        self.st.peek_next_content(src)
    }
    #[inline(always)]
    fn line_has_block_mapping_colon_cached(&mut self, i: usize) -> bool {
        let src = P::src(&self.sink);
        self.st.line_has_block_mapping_colon_cached(src, i)
    }
    #[inline(always)]
    fn is_rest_of_line_empty_or_comment(&self) -> bool {
        self.st.is_rest_of_line_empty_or_comment(self.src())
    }

    #[inline(always)]
    fn with_trail<R>(
        &mut self,
        eat_tr: bool,
        allow_nl: bool,
        f: impl FnOnce(&mut P::Sink, &mut Vec<TriviaPiece>, &[TriviaPiece]) -> Result<R, EE>,
    ) -> Result<R, EE> {
        let mut tr = if P::COLLECT_TRIVIA && eat_tr {
            core::mem::take(&mut self.st.trail_scratch)
        } else {
            Vec::new()
        };
        tr.clear();
        if eat_tr {
            self.eat_same_line_trailing(allow_nl, &mut tr)?;
        }
        self.st.has_pending = false;
        let res = f(&mut self.sink, &mut self.st.pending, &tr);
        if P::COLLECT_TRIVIA && eat_tr {
            tr.clear();
            self.st.trail_scratch = tr;
        }
        res
    }

    fn emit_punct(&mut self, len: usize, allow_eol: bool) -> Result<bool, EE> {
        let start = self.st.pos;
        self.st.advance(len);
        self.st.at_line_start = false;
        self.st.last_token_end = start + len;
        let eol = allow_eol && self.is_rest_of_line_empty_or_comment();
        self.with_trail(true, eol, |s, pend, tr| {
            P::on_punct(s, start, start + len, pend, tr)
        })?;
        Ok(eol)
    }

    fn emit_empty_null(&mut self, props: P::Props, eat_eol: bool) -> Result<(), EE> {
        let p = self.st.pos;
        self.st.last_token_end = p;
        self.with_trail(eat_eol, true, |s, pend, tr| {
            P::on_empty_null(s, props, p, pend, tr)
        })
    }

    fn parse_document(&mut self, doc_idx: usize, prev_had_end: bool) -> Result<(bool, bool), EE> {
        let la0 = self.peek_next_content();
        if doc_idx > 0 && !prev_had_end && !self.is_doc_marker_la(la0, b"---") {
            return Err(EE::SyntaxError);
        }
        P::start_doc(&mut self.sink)?;
        let (mut had_dir, mut seen_yaml, mut seen_tags) = (false, false, BTreeSet::new());
        while {
            let la = self.peek_next_content();
            !la.eof && la.at_col0 && self.src()[la.pos] == b'%'
        } {
            self.eat_leading_trivia(false)?;
            let (max_tag_handles, max_tag_prefix_bytes) = P::tag_limits(&self.sink);
            let (start, end) = self.st.scan_directive(
                P::src(&self.sink),
                &mut seen_yaml,
                &mut seen_tags,
                max_tag_handles,
                max_tag_prefix_bytes,
            )?;
            self.with_trail(true, true, |s, pend, tr| {
                P::on_directive(s, start, end, pend, tr)
            })?;
            had_dir = true;
        }
        let la = self.peek_next_content();
        let has_start = !la.eof && self.is_doc_marker_la(la, b"---");
        if had_dir && !has_start {
            return Err(EE::SyntaxError);
        }
        if has_start {
            self.eat_leading_trivia(false)?;
            self.emit_punct(3, true)?;
        }
        let la2 = self.peek_next_content();
        if la2.eof || self.is_any_doc_marker_la(la2) {
            self.emit_empty_null(P::empty_props(), false)?;
        } else {
            self.parse_block_node(-1, false, false, P::empty_props())?;
        }
        let la3 = self.peek_next_content();
        let had_end = if !la3.eof && self.is_doc_marker_la(la3, b"...") {
            self.eat_leading_trivia(false)?;
            if !self.emit_punct(3, true)? {
                return Err(EE::SyntaxError);
            }
            true
        } else {
            false
        };
        let cont = P::finish_doc(&mut self.sink)?;
        Ok((had_end, cont))
    }

    fn eat_node_properties(&mut self, in_flow: bool, min_indent: isize) -> Result<P::Props, EE> {
        let (mut props, mut has_anc, mut has_tag) = (P::empty_props(), false, false);
        loop {
            let la = self.peek_next_content();
            if la.eof
                || (!in_flow
                    && P::props_last_ended_line(&props)
                    && ((la.col as isize) <= min_indent
                        || self.line_has_block_mapping_colon_cached(la.pos)))
            {
                break;
            }
            let (kind, is_anc) = match self.src()[la.pos] {
                b'&' if !has_anc => (TK::ANCHOR, true),
                b'!' if !has_tag => (TK::TAG, false),
                _ => break,
            };
            self.eat_leading_trivia(in_flow)?;
            let lead = if P::COLLECT_TRIVIA {
                core::mem::take(&mut self.st.pending)
            } else {
                Vec::new()
            };
            self.st.has_pending = false;
            let start = self.st.pos;
            let end = yaml_scan_prop_end(self.src(), start, is_anc)?;
            self.st.advance(end - start);
            self.st.last_token_end = end;
            if is_anc {
                has_anc = true;
            } else {
                has_tag = true;
            }
            let sep_ok = self.peek().is_none_or(|b| is_hws(b) || is_nl(b))
                || (in_flow && matches!(self.peek(), Some(b',' | b']' | b'}')));
            if !sep_ok {
                return Err(EE::SyntaxError);
            }
            self.st.at_line_start = false;
            let mut trail = Vec::new();
            let eol = self.is_rest_of_line_empty_or_comment();
            let ended_line = self.eat_same_line_trailing(eol, &mut trail)?;
            P::push_prop(&mut props, kind, start, end, lead, trail, ended_line)?;
        }
        Ok(props)
    }

    fn finish_container(&mut self) -> Result<(), EE> {
        P::finish_container(&mut self.sink, self.st.last_token_end)?;
        self.st.depth -= 1;
        Ok(())
    }

    #[inline(always)]
    fn eat_opt_props(&mut self, in_flow: bool, min_indent: isize) -> Result<P::Props, EE> {
        if matches!(self.peek(), Some(b'&' | b'!')) {
            self.eat_node_properties(in_flow, min_indent)
        } else {
            Ok(P::empty_props())
        }
    }

    fn start_flow_pair_body(
        &mut self,
        map_nid: P::NodeRef,
        entry_nid: P::NodeRef,
        close_delim: u8,
        require_colon: bool,
        stack: &mut Vec<ParseFrame<P>>,
    ) -> Result<(), EE> {
        let mut has_q = false;
        if self.is_indicator_at(self.st.pos, b'?', true) {
            self.emit_punct(1, true)?;
            self.eat_leading_trivia(true)?;
            has_q = true;
        }
        let kprops = self.eat_opt_props(true, -1)?;
        if !P::props_is_empty(&kprops) {
            self.eat_leading_trivia(true)?;
        }
        let is_json_key = matches!(self.peek(), Some(b'"' | b'\'' | b'{' | b'['));
        let single_line_key = require_colon && !has_q;
        stack.push(ParseFrame::FlowPairAfterKey(
            map_nid,
            entry_nid,
            close_delim,
            require_colon && !has_q,
            is_json_key,
        ));
        if self.peek() == Some(b',') && !has_q && P::props_is_empty(&kprops) {
            return Err(EE::SyntaxError);
        }
        if self.is_indicator_at(self.st.pos, b':', true)
            || self.peek().is_some_and(|b| b == b',' || b == close_delim)
        {
            self.st.last_flow_plain_key = None;
            self.emit_empty_null(kprops, false)?;
        } else {
            stack.push(ParseFrame::FlowNode(kprops, true, single_line_key));
        }
        Ok(())
    }

    fn push_block_mapping_value(
        &mut self,
        map_col: usize,
        allow_inline_block: bool,
        stack: &mut Vec<ParseFrame<P>>,
    ) -> Result<(), EE> {
        let c_start = self.st.pos;
        self.st.advance(1);
        self.st.at_line_start = false;
        self.st.last_token_end = c_start + 1;
        let eol = self.is_rest_of_line_empty_or_comment();
        let has_nested = eol && {
            let src = self.src();
            let la = yaml_peek_content_from(src, yaml_next_line_start(src, self.st.pos), 0, true);
            !la.eof
                && (!la.at_col0 || !self.st.is_any_doc_marker(src, la.pos, 0))
                && (la.col > map_col
                    || (la.col == map_col && yaml_is_indicator_at(src, la.pos, b'-', false)))
        };
        self.with_trail(true, has_nested, |s, pend, tr| {
            P::on_punct(s, c_start, c_start + 1, pend, tr)
        })?;
        if eol && !has_nested {
            self.emit_empty_null(P::empty_props(), true)
        } else {
            stack.push(ParseFrame::BlockNode(
                map_col as isize,
                true,
                !eol && allow_inline_block,
                P::empty_props(),
            ));
            Ok(())
        }
    }

    fn parse_common_atom(
        &mut self,
        min_indent: isize,
        in_flow: bool,
        eat_eol: bool,
        props: P::Props,
        stack: &mut Vec<ParseFrame<P>>,
    ) -> Result<Option<P::Props>, EE> {
        match self.peek() {
            Some(b @ (b'{' | b'[')) => {
                self.st.enter_depth(P::DEPTH_ERR)?;
                if !in_flow {
                    self.st.flow_min_indent = min_indent;
                }
                let is_map = b == b'{';
                let nid = P::start_container(
                    &mut self.sink,
                    if is_map { SK::MAPPING } else { SK::SEQUENCE },
                    true,
                    0,
                    self.st.pos,
                    props,
                )?;
                self.emit_punct(1, true)?;
                stack.push(ParseFrame::FlowLoop(is_map.then_some(nid), eat_eol));
                Ok(None)
            }
            Some(b'*') => {
                if !P::props_is_empty(&props) {
                    return Err(EE::SyntaxError);
                }
                let start = self.st.pos;
                let end = yaml_scan_prop_end(self.src(), start, true)?;
                self.st.advance(end - start);
                self.emit_alias_leaf(in_flow, start, end, eat_eol)?;
                Ok(None)
            }
            Some(q @ (b'\'' | b'"')) => {
                let double = q == b'"';
                let q_indent = if in_flow {
                    self.st.flow_min_indent
                } else {
                    min_indent
                };
                let (start, end) =
                    self.st
                        .scan_quoted_scalar(P::src(&self.sink), q_indent, double)?;
                let tf = if double {
                    TF::DOUBLE_QUOTED
                } else {
                    TF::SINGLE_QUOTED
                };
                self.emit_scalar_leaf(
                    in_flow,
                    TK::STRING,
                    tf,
                    0,
                    start,
                    end,
                    eat_eol,
                    true,
                    props,
                )?;
                Ok(None)
            }
            _ => Ok(Some(props)),
        }
    }

    fn parse_block_node(
        &mut self,
        parent_indent: isize,
        allow_same_seq: bool,
        allow_inline_block: bool,
        props: P::Props,
    ) -> Result<(), EE> {
        let mut stack = Vec::with_capacity(32);
        stack.push(ParseFrame::BlockNode(
            parent_indent,
            allow_same_seq,
            allow_inline_block,
            props,
        ));
        while let Some(frame) = stack.pop() {
            match frame {
                ParseFrame::FinishItem => P::finish_item(&mut self.sink)?,
                ParseFrame::FinishEntry => P::finish_entry(&mut self.sink)?,
                ParseFrame::FinishContainer => self.finish_container()?,
                ParseFrame::BlockNode(
                    parent_indent,
                    allow_same_seq,
                    allow_inline_block,
                    mut props,
                ) => {
                    let la = self.peek_next_content();
                    if la.eof || self.is_any_doc_marker_la(la) {
                        self.emit_empty_null(props, false)?;
                        continue;
                    }
                    let b = self.src()[la.pos];
                    let is_seq = self.is_indicator_at(la.pos, b'-', false);
                    let is_map = !is_seq
                        && (self.line_has_block_mapping_colon_cached(la.pos)
                            || self.is_indicator_at(la.pos, b'?', false));
                    let min_col = parent_indent + isize::from(!(is_seq && allow_same_seq));
                    if (la.col as isize) < min_col {
                        self.emit_empty_null(props, false)?;
                        continue;
                    }
                    let inline_same_line = !self.st.at_line_start
                        && !self.src().get(self.st.pos..la.pos).is_some_and(has_nl_byte);
                    if is_seq || is_map {
                        if inline_same_line
                            && (!allow_inline_block
                                || self
                                    .src()
                                    .get(self.st.last_token_end..la.pos)
                                    .is_some_and(|g| g.contains(&b'\t')))
                        {
                            return Err(EE::SyntaxError);
                        }
                        self.st.enter_depth(P::DEPTH_ERR)?;
                        let (kind, off) = if is_seq {
                            let o = if parent_indent >= 0 {
                                (la.col as isize - parent_indent).max(0) as u16
                            } else {
                                0
                            };
                            (SK::SEQUENCE, o)
                        } else {
                            (SK::MAPPING, 0)
                        };
                        let nid = P::start_container(
                            &mut self.sink,
                            kind,
                            false,
                            pack_yaml_meta(la.col.min(u16::MAX as usize) as u16, off),
                            la.pos,
                            props,
                        )?;
                        stack.push(if is_seq {
                            ParseFrame::BlockSeqLoop(la.col)
                        } else {
                            ParseFrame::BlockMapLoop(nid, la.col)
                        });
                        continue;
                    }
                    if P::props_is_empty(&props) && matches!(b, b'&' | b'!') {
                        props = self.eat_node_properties(false, parent_indent)?;
                        if P::props_last_ended_line(&props) {
                            stack.push(ParseFrame::BlockNode(
                                parent_indent,
                                allow_same_seq,
                                false,
                                props,
                            ));
                            continue;
                        }
                        let la_after = self.peek_next_content();
                        if la_after.eof
                            || self.is_any_doc_marker_la(la_after)
                            || (la_after.col as isize) <= parent_indent
                        {
                            self.emit_empty_null(props, false)?;
                            continue;
                        }
                    }
                    self.eat_leading_trivia(false)?;
                    let Some(props) =
                        self.parse_common_atom(parent_indent, false, true, props, &mut stack)?
                    else {
                        continue;
                    };
                    match self.peek() {
                        None => self.emit_empty_null(props, false)?,
                        Some(b'|' | b'>') => {
                            let (start, end) = self
                                .st
                                .scan_block_scalar(P::src(&self.sink), parent_indent)?;
                            P::on_scalar(
                                &mut self.sink,
                                false,
                                TK::SCALAR,
                                TF::BLOCK_SCALAR,
                                parent_indent.max(0) as usize,
                                start,
                                end,
                                props,
                                &mut self.st.pending,
                                &[],
                            )?;
                        }
                        Some(_) => {
                            self.parse_plain_scalar_node(parent_indent, false, false, true, props)?;
                        }
                    }
                }
                ParseFrame::BlockSeqLoop(seq_col) => {
                    if !P::COLLECT_TRIVIA {
                        let mut handled = false;
                        let mut pre_peek: Option<(usize, usize, bool)> = None;
                        loop {
                            let src = P::src(&self.sink);
                            let (pos, col, at_col0, saw_tab) = match pre_peek.take() {
                                Some((p, c, c0)) => (p, c, c0, false),
                                None => fast_peek_block_content(
                                    src,
                                    self.st.pos,
                                    self.st.col,
                                    self.st.at_line_start,
                                ),
                            };
                            if saw_tab {
                                break;
                            }
                            if pos >= src.len()
                                || col != seq_col
                                || (at_col0 && self.st.is_any_doc_marker(src, pos, 0))
                                || !yaml_is_indicator_at(src, pos, b'-', false)
                            {
                                self.finish_container()?;
                                handled = true;
                                break;
                            }
                            let dash_end = pos + 1;
                            let mut after = dash_end;
                            while after < src.len() && src[after] == b' ' {
                                after += 1;
                            }
                            if after < src.len() && FAST_PLAIN_START[src[after] as usize] {
                                let item_col = col + (after - pos);
                                let (val_end, stop, has_colon, saw_comment, is_ascii) =
                                    scan_fast_plain_line(src, after);
                                if has_colon {
                                    self.st.pos = after;
                                    self.st.col = item_col;
                                    self.st.at_line_start = false;
                                    self.st.last_token_end = dash_end;
                                    self.st.has_pending = false;
                                    self.st.enter_depth(P::DEPTH_ERR)?;
                                    let nid = P::start_container(
                                        &mut self.sink,
                                        SK::MAPPING,
                                        false,
                                        pack_yaml_meta(item_col.min(u16::MAX as usize) as u16, 0),
                                        after,
                                        P::empty_props(),
                                    )?;
                                    stack.push(ParseFrame::BlockSeqLoop(seq_col));
                                    stack.push(ParseFrame::BlockMapLoop(nid, item_col));
                                    handled = true;
                                    break;
                                }
                                let ended_nl = stop < src.len();
                                let after_eol = if ended_nl {
                                    stop + eol_len(src, stop)
                                } else {
                                    stop
                                };
                                let (can_commit, next_peek) =
                                    plain_stops_at_eol(src, after_eol, seq_col, saw_comment);
                                if can_commit {
                                    P::on_plain_scalar_fast(
                                        &mut self.sink,
                                        after,
                                        val_end,
                                        is_ascii,
                                    )?;
                                    self.st.pos = after_eol;
                                    self.st.col = 0;
                                    self.st.at_line_start = ended_nl;
                                    self.st.last_token_end = val_end;
                                    self.st.has_pending = false;
                                    pre_peek = next_peek;
                                    continue;
                                }
                            }
                            self.st.pos = pos;
                            self.st.col = col;
                            self.st.at_line_start = false;
                            self.st.has_pending = false;
                            let eol = self.emit_punct(1, true)?;
                            stack.push(ParseFrame::BlockSeqLoop(seq_col));
                            stack.push(ParseFrame::BlockNode(
                                seq_col as isize,
                                false,
                                !eol,
                                P::empty_props(),
                            ));
                            handled = true;
                            break;
                        }
                        if handled {
                            continue;
                        }
                    }
                    let la = self.peek_next_content();
                    if la.eof
                        || la.col != seq_col
                        || self.is_any_doc_marker_la(la)
                        || !self.is_indicator_at(la.pos, b'-', false)
                    {
                        self.finish_container()?;
                        continue;
                    }
                    self.eat_leading_trivia(false)?;
                    P::start_item(&mut self.sink, false)?;
                    let eol = self.emit_punct(1, true)?;
                    stack.push(ParseFrame::BlockSeqLoop(seq_col));
                    if P::COLLECT_TRIVIA {
                        stack.push(ParseFrame::FinishItem);
                    }
                    stack.push(ParseFrame::BlockNode(
                        seq_col as isize,
                        false,
                        !eol,
                        P::empty_props(),
                    ));
                }
                ParseFrame::BlockMapLoop(map_nid, map_col) => {
                    if !P::COLLECT_TRIVIA {
                        let mut finished = false;
                        let mut pre_peek: Option<(usize, usize, bool)> = None;
                        loop {
                            let src = P::src(&self.sink);
                            let (pos, col, at_col0, saw_tab) = match pre_peek.take() {
                                Some((p, c, c0)) => (p, c, c0, false),
                                None => fast_peek_block_content(
                                    src,
                                    self.st.pos,
                                    self.st.col,
                                    self.st.at_line_start,
                                ),
                            };
                            if saw_tab {
                                break;
                            }
                            if pos >= src.len()
                                || col != map_col
                                || (at_col0 && self.st.is_any_doc_marker(src, pos, 0))
                            {
                                self.finish_container()?;
                                finished = true;
                                break;
                            }
                            if !FAST_PLAIN_START[src[pos] as usize] {
                                break;
                            }
                            let (ke, colon_pos, found_colon, _, key_ascii) =
                                scan_fast_plain_line(src, pos);
                            if !found_colon {
                                self.finish_container()?;
                                finished = true;
                                break;
                            }
                            if ke - pos == 2 && src[pos] == b'<' && src[pos + 1] == b'<' {
                                break;
                            }
                            let mut v = colon_pos + 1;
                            while v < src.len() && src[v] == b' ' {
                                v += 1;
                            }
                            let Some(&vb) = src.get(v) else {
                                break;
                            };
                            if !(FAST_PLAIN_START[vb as usize]
                                || (vb == b'-' && !yaml_is_sep(src, v + 1, false)))
                            {
                                break;
                            }
                            let (val_end, stop, bad_colon, saw_comment, val_ascii) =
                                scan_fast_plain_line(src, v);
                            if bad_colon {
                                break;
                            }
                            let ended_nl = stop < src.len();
                            let after_eol = if ended_nl {
                                stop + eol_len(src, stop)
                            } else {
                                stop
                            };
                            let (can_commit, next_peek) =
                                plain_stops_at_eol(src, after_eol, map_col, saw_comment);
                            if !can_commit {
                                break;
                            }
                            P::on_plain_kv(
                                &mut self.sink,
                                pos,
                                ke,
                                v,
                                val_end,
                                key_ascii,
                                val_ascii,
                            )?;
                            self.st.pos = after_eol;
                            self.st.col = 0;
                            self.st.at_line_start = ended_nl;
                            self.st.last_token_end = val_end;
                            self.st.has_pending = false;
                            pre_peek = next_peek;
                        }
                        if finished {
                            continue;
                        }
                    }
                    let la = self.peek_next_content();
                    if la.eof || la.col != map_col || self.is_any_doc_marker_la(la) {
                        self.finish_container()?;
                        continue;
                    }
                    let is_explicit = self.is_indicator_at(la.pos, b'?', false);
                    if !is_explicit && !self.line_has_block_mapping_colon_cached(la.pos) {
                        self.finish_container()?;
                        continue;
                    }
                    stack.push(ParseFrame::BlockMapLoop(map_nid, map_col));
                    self.eat_leading_trivia(false)?;
                    let entry_nid = P::start_entry(&mut self.sink, false)?;
                    if P::COLLECT_TRIVIA {
                        stack.push(ParseFrame::FinishEntry);
                    }
                    stack.push(ParseFrame::EntryValue(map_col, is_explicit));
                    if is_explicit {
                        let eol = self.emit_punct(1, true)?;
                        stack.push(ParseFrame::BlockNode(
                            map_col as isize,
                            true,
                            !eol,
                            P::empty_props(),
                        ));
                        continue;
                    }
                    let props = self.eat_opt_props(false, map_col as isize)?;
                    let Some(props) =
                        self.parse_common_atom(map_col as isize, false, false, props, &mut stack)?
                    else {
                        continue;
                    };
                    if self.is_indicator_at(self.st.pos, b':', false) {
                        self.emit_empty_null(props, false)?;
                    } else {
                        let no_props = P::props_is_empty(&props);
                        let span = self.parse_plain_scalar_node(
                            map_col as isize,
                            false,
                            true,
                            false,
                            props,
                        )?;
                        if no_props && &self.src()[span.0..span.1] == b"<<" {
                            P::mark_merge_key(&mut self.sink, entry_nid, map_nid, false);
                        }
                    }
                }
                ParseFrame::EntryValue(map_col, explicit) => {
                    if explicit {
                        let la = self.peek_next_content();
                        if la.eof || la.col != map_col || !self.is_indicator_at(la.pos, b':', false)
                        {
                            self.emit_empty_null(P::empty_props(), false)?;
                            continue;
                        }
                    }
                    self.eat_leading_trivia(false)?;
                    if !self.is_indicator_at(self.st.pos, b':', false) {
                        return Err(EE::SyntaxError);
                    }
                    self.push_block_mapping_value(map_col, explicit, &mut stack)?;
                }
                ParseFrame::FlowLoop(map_nid, eat_eol) => {
                    self.eat_leading_trivia(true)?;
                    let close = if map_nid.is_some() { b'}' } else { b']' };
                    match self.peek() {
                        Some(b) if b == close => {
                            if !self.emit_punct(1, eat_eol)? && eat_eol {
                                return Err(EE::SyntaxError);
                            }
                            self.finish_container()?;
                        }
                        None => return Err(EE::SyntaxError),
                        _ => {
                            stack.push(ParseFrame::FlowAfterItem(map_nid, eat_eol));
                            if let Some(mn) = map_nid {
                                let en = P::start_entry(&mut self.sink, true)?;
                                self.start_flow_pair_body(mn, en, b'}', false, &mut stack)?;
                            } else {
                                P::start_item(&mut self.sink, true)?;
                                if self.st.has_mapping_colon_ahead::<true>(
                                    P::src(&self.sink),
                                    self.st.pos,
                                ) {
                                    self.st.enter_depth(P::DEPTH_ERR)?;
                                    let mn = P::start_container(
                                        &mut self.sink,
                                        SK::MAPPING,
                                        true,
                                        0,
                                        self.st.pos,
                                        P::empty_props(),
                                    )?;
                                    let en = P::start_entry(&mut self.sink, true)?;
                                    stack.push(ParseFrame::FinishContainer);
                                    stack.push(ParseFrame::FinishEntry);
                                    self.start_flow_pair_body(mn, en, b']', true, &mut stack)?;
                                } else {
                                    let ip = self.eat_opt_props(true, -1)?;
                                    stack.push(ParseFrame::FlowNode(ip, false, false));
                                }
                            }
                        }
                    }
                }
                ParseFrame::FlowAfterItem(map_nid, eat_eol) => {
                    self.eat_leading_trivia(true)?;
                    let close = if map_nid.is_some() { b'}' } else { b']' };
                    if self.peek() == Some(b',') {
                        self.emit_punct(1, true)?;
                    } else if self.peek() != Some(close) {
                        return Err(EE::SyntaxError);
                    }
                    if map_nid.is_some() {
                        P::finish_entry(&mut self.sink)?;
                    } else {
                        P::finish_item(&mut self.sink)?;
                    }
                    stack.push(ParseFrame::FlowLoop(map_nid, eat_eol));
                }
                ParseFrame::FlowPairAfterKey(
                    map_nid,
                    entry_nid,
                    close_delim,
                    require_colon,
                    is_json_key,
                ) => {
                    if !is_json_key
                        && self
                            .st
                            .last_flow_plain_key
                            .take()
                            .is_some_and(|(s, e)| &self.src()[s..e] == b"<<")
                    {
                        P::mark_merge_key(&mut self.sink, entry_nid, map_nid, true);
                    }
                    self.eat_leading_trivia(true)?;
                    if self.peek() == Some(b':')
                        && (is_json_key || self.is_sep(self.st.pos + 1, true))
                    {
                        self.emit_punct(1, true)?;
                        self.eat_leading_trivia(true)?;
                        if self.peek().is_some_and(|b| b == b',' || b == close_delim) {
                            self.emit_empty_null(P::empty_props(), false)?;
                        } else {
                            let vp = self.eat_opt_props(true, -1)?;
                            stack.push(ParseFrame::FlowNode(vp, false, false));
                        }
                    } else if require_colon {
                        return Err(EE::SyntaxError);
                    } else {
                        self.emit_empty_null(P::empty_props(), false)?;
                    }
                }
                ParseFrame::FlowNode(props, is_key, single_line) => {
                    self.st.last_flow_plain_key = None;
                    self.eat_leading_trivia(true)?;
                    let Some(props) = self.parse_common_atom(-1, true, false, props, &mut stack)?
                    else {
                        continue;
                    };
                    if matches!(self.peek(), Some(b',' | b']' | b'}') | None) {
                        if P::props_is_empty(&props) {
                            return Err(EE::SyntaxError);
                        }
                        self.emit_empty_null(props, false)?;
                    } else {
                        let no_props = P::props_is_empty(&props);
                        let span = self.parse_plain_scalar_node(
                            self.st.flow_min_indent,
                            true,
                            single_line,
                            false,
                            props,
                        )?;
                        if is_key && no_props {
                            self.st.last_flow_plain_key = Some(span);
                        }
                    }
                }
            }
        }
        Ok(())
    }

    fn emit_alias_leaf(
        &mut self,
        in_flow: bool,
        start: usize,
        end: usize,
        eat_eol: bool,
    ) -> Result<(), EE> {
        self.st.at_line_start = false;
        self.st.last_token_end = end;
        let has_eol = eat_eol && self.is_rest_of_line_empty_or_comment();
        if eat_eol && !has_eol {
            return Err(EE::SyntaxError);
        }
        self.with_trail(has_eol, true, |s, pend, tr| {
            P::on_alias(s, in_flow, start, end, pend, tr)
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn emit_scalar_leaf(
        &mut self,
        in_flow: bool,
        kind: TK,
        flags: u8,
        parent_indent: usize,
        start: usize,
        end: usize,
        eat_eol: bool,
        require_eol: bool,
        props: P::Props,
    ) -> Result<(), EE> {
        self.st.at_line_start = false;
        self.st.last_token_end = end;
        let has_eol = eat_eol && self.is_rest_of_line_empty_or_comment();
        if eat_eol && require_eol && !has_eol {
            return Err(EE::SyntaxError);
        }
        self.with_trail(has_eol, true, |s, pend, tr| {
            P::on_scalar(
                s,
                in_flow,
                kind,
                flags,
                parent_indent,
                start,
                end,
                props,
                pend,
                tr,
            )
        })
    }

    fn parse_plain_scalar_node(
        &mut self,
        min_indent: isize,
        in_flow: bool,
        is_key: bool,
        eat_eol: bool,
        props: P::Props,
    ) -> Result<(usize, usize), EE> {
        let (start, last_non_ws) =
            self.st
                .scan_plain_scalar(P::src(&self.sink), min_indent, in_flow, is_key)?;
        let kind = if P::COLLECT_TRIVIA {
            classify_plain_token_kind_fast(&self.src()[start..last_non_ws])
        } else {
            TK::SCALAR
        };
        self.emit_scalar_leaf(
            in_flow,
            kind,
            0,
            0,
            start,
            last_non_ws,
            eat_eol,
            false,
            props,
        )?;
        Ok((start, last_non_ws))
    }
}

pub(crate) fn parse_tag_directive(
    text: &str,
    max_prefix: usize,
) -> Result<Option<(&str, &str)>, EE> {
    let Some(rest) = text
        .strip_prefix("%TAG")
        .filter(|r| r.starts_with([' ', '\t']))
    else {
        return Ok(None);
    };
    let mut parts = rest.split_ascii_whitespace();
    let (Some(handle), Some(pfx), None) = (parts.next(), parts.next(), parts.next()) else {
        return Err(EE::SyntaxError);
    };
    let valid_h = matches!(handle, "!" | "!!")
        || handle
            .strip_prefix('!')
            .and_then(|s| s.strip_suffix('!'))
            .is_some_and(|m| {
                !m.is_empty() && m.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            });
    if !valid_h || pfx.is_empty() || pfx.len() > max_prefix {
        return Err(EE::SyntaxError);
    }
    Ok(Some((handle, pfx)))
}

fn validate_directive(
    raw: &[u8],
    seen_yaml: &mut bool,
    seen_tags: &mut BTreeSet<Vec<u8>>,
    max_tag_handles: usize,
    max_tag_prefix_bytes: usize,
) -> Result<(), EE> {
    let text = core::str::from_utf8(raw).map_err(|_| EE::SyntaxError)?;
    let mut parts = text.split_ascii_whitespace();
    match parts.next() {
        Some("%YAML") => {
            if *seen_yaml {
                return Err(EE::SyntaxError);
            }
            let (Some(ver), None) = (parts.next(), parts.next()) else {
                return Err(EE::SyntaxError);
            };
            let (maj, min) = ver.split_once('.').ok_or(EE::SyntaxError)?;
            if ![maj, min]
                .iter()
                .all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()))
            {
                return Err(EE::SyntaxError);
            }
            *seen_yaml = true;
            Ok(())
        }
        Some("%TAG") => {
            let (handle, _) =
                parse_tag_directive(text, max_tag_prefix_bytes)?.ok_or(EE::SyntaxError)?;
            if seen_tags.len() >= max_tag_handles {
                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
            }
            seen_tags
                .insert(handle.as_bytes().to_vec())
                .then_some(())
                .ok_or(EE::SyntaxError)
        }
        _ => Ok(()),
    }
}
