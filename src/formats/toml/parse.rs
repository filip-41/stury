//! Single-pass lossless TOML 1.0/1.1 Concrete Syntax Tree (CST) parser (`CstPolicy`) and
//! validation entrypoints built on [`super::tape::TomlParser`] (`no_std + alloc`,
//! `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

#[cfg(feature = "cst")]
use crate::model::cst::helpers::{push_hws_trivia, push_src_tok};
#[cfg(feature = "cst")]
use crate::model::cst::source::SourceBuf;
#[cfg(feature = "cst")]
use crate::model::cst::tree::{
    CstBuilder, CstTree, TriviaKind as TrK, node_flags as NF, token_flags as TF,
};
#[cfg(feature = "cst")]
use crate::model::cst::{FormatId, SyntaxKind as SK, TokenKind as TK};
#[cfg(feature = "cst")]
use crate::model::diag::CstLimitError;
use crate::model::diag::EditError;

use super::tape::validate_with_options;
#[cfg(feature = "cst")]
use super::tape::{
    KeyStyle, NodeEv, ScalarStyle, TomlModePolicy, TomlParser, default_seed, scan_comment_end,
    sealed,
};
#[cfg(feature = "cst")]
use super::{
    SK_ARRAY_TABLE_SECTION, SK_HEADER, SK_KEY_PATH, SK_KEY_SEG, SK_TABLE_SECTION, TF_MULTILINE,
    TF_TEMPORAL, TK_DATETIME,
};
use super::{TomlLimits, TomlParseOptions, TomlSpec};

/// Validates raw UTF-8 bytes as strict TOML 1.1 without building a CST.
pub fn validate(src: &[u8]) -> Result<(), EditError> {
    validate_with_spec(src, TomlSpec::V1_1)
}

/// Validates raw UTF-8 bytes as strict TOML under `spec` without building a CST.
pub fn validate_with_spec(src: &[u8], spec: TomlSpec) -> Result<(), EditError> {
    validate_with_options(
        src,
        &TomlParseOptions {
            spec,
            limits: TomlLimits::default(),
        },
    )
}

/// Parses a TOML 1.1 document into a lossless [`CstTree`] with default [`TomlLimits`].
#[cfg(feature = "cst")]
pub fn parse_toml_cst(src: SourceBuf) -> Result<CstTree, EditError> {
    parse_toml_cst_with_limits(src, TomlSpec::V1_1, TomlLimits::default())
}

/// Parses a TOML document under `spec` (`V1_0` or `V1_1`) into a lossless [`CstTree`].
#[cfg(feature = "cst")]
pub fn parse_toml_cst_with_spec(src: SourceBuf, spec: TomlSpec) -> Result<CstTree, EditError> {
    parse_toml_cst_with_limits(src, spec, TomlLimits::default())
}

/// Parses and strictly validates a TOML document in a single pass into a lossless [`CstTree`],
/// enforcing `spec` and `limits`.
#[cfg(feature = "cst")]
pub fn parse_toml_cst_with_limits(
    src: SourceBuf,
    spec: TomlSpec,
    limits: TomlLimits,
) -> Result<CstTree, EditError> {
    parse_toml_cst_with_limits_offset(src, spec, limits).map_err(|(e, _)| e)
}

#[cfg(feature = "cst")]
pub(crate) fn parse_toml_cst_with_limits_offset(
    src: SourceBuf,
    spec: TomlSpec,
    limits: TomlLimits,
) -> Result<CstTree, (EditError, usize)> {
    let seed = default_seed(src.as_bytes().len());
    parse_toml_cst_with_limits_and_seed_offset(src, spec, limits, seed)
}

#[cfg(feature = "cst")]
pub(crate) fn parse_toml_cst_with_limits_and_seed_offset(
    src: SourceBuf,
    spec: TomlSpec,
    limits: TomlLimits,
    seed: u64,
) -> Result<CstTree, (EditError, usize)> {
    let src_len = src.as_bytes().len();
    if src_len > u32::MAX as usize {
        return Err((EditError::Limit(CstLimitError::SourceTooLarge), 0));
    }
    let sink = CstSink {
        b: CstBuilder::new(FormatId::Toml, src),
        section_open: false,
    };
    let (done, _) =
        TomlParser::<CstPolicy>::new_with_seed(sink, spec, limits, seed).parse_with_offset()?;
    done.b.finish().map_err(|e| (EditError::from(e), 0))
}

#[cfg(feature = "cst")]
struct CstSink {
    b: CstBuilder,
    section_open: bool,
}

#[cfg(feature = "cst")]
impl CstSink {
    #[inline(always)]
    fn src(&self) -> &[u8] {
        self.b.source_bytes()
    }

    #[inline(always)]
    fn hws(&mut self, pos: &mut usize) -> Result<(), EditError> {
        *pos = push_hws_trivia(&mut self.b, *pos)?;
        Ok(())
    }

    #[inline(always)]
    fn tok(
        &mut self,
        tk: TK,
        tf: u8,
        s: usize,
        e: usize,
        l0: u32,
        l1: u32,
    ) -> Result<u32, EditError> {
        let t1 = self.b.mark_trivia();
        push_src_tok(&mut self.b, tk, tf, s, e, (l0, l1, t1))?;
        Ok(t1)
    }

    #[inline(always)]
    fn punct(&mut self, s: usize, len: usize, l0: u32, l1: u32) -> Result<u32, EditError> {
        self.tok(TK::PUNCT, 0, s, s + len, l0, l1)
    }

    fn scan_comment(&mut self, pos: &mut usize) -> Result<(), EditError> {
        if self.src().get(*pos) != Some(&b'#') {
            return Ok(());
        }
        let start = *pos;
        let end = scan_comment_end(self.src(), start)?;
        *pos = end;
        self.b
            .push_src_trivia(TrK::LineComment, start, end - start)?;
        Ok(())
    }

    fn scan_eol(&mut self, pos: &mut usize) -> Result<bool, EditError> {
        let step = match (self.src().get(*pos), self.src().get(*pos + 1)) {
            (Some(b'\n'), _) => 1,
            (Some(b'\r'), Some(b'\n')) => 2,
            (Some(b'\r'), _) => return Err(EditError::SyntaxError),
            _ => return Ok(false),
        };
        self.b.push_src_trivia(TrK::Newline, *pos, step)?;
        *pos += step;
        Ok(true)
    }

    fn collect_trail(&mut self, pos: &mut usize, nl: bool, req_eol: bool) -> Result<(), EditError> {
        self.hws(pos)?;
        if nl {
            self.scan_comment(pos)?;
            if !self.scan_eol(pos)? && req_eol && *pos < self.src().len() {
                return Err(EditError::SyntaxError);
            }
        }
        Ok(())
    }

    fn collect_inline_val_trail(
        &mut self,
        pos: &mut usize,
        allow_nl: bool,
    ) -> Result<(), EditError> {
        self.hws(pos)?;
        if !matches!(self.src().get(*pos), Some(b',' | b']' | b'}')) {
            self.collect_trail(pos, allow_nl, false)?;
        }
        Ok(())
    }
}

#[cfg(feature = "cst")]
struct CstPolicy;

#[cfg(feature = "cst")]
impl sealed::Sealed for CstPolicy {}

#[cfg(feature = "cst")]
impl TomlModePolicy for CstPolicy {
    const IS_CST: bool = true;
    const STORE_SCALARS: bool = false;
    type Sink = CstSink;
    type Lead = (u32, u32);

    #[inline(always)]
    fn bytes(s: &Self::Sink) -> &[u8] {
        s.src()
    }

    #[inline]
    fn node(s: &mut Self::Sink, ev: NodeEv) -> Result<(), EditError> {
        match ev {
            NodeEv::StartDoc(spec) => {
                s.b.start_node(SK::ROOT, 0, u32::from(spec.is_v11()))?;
            }
            NodeEv::StartEntry(flow) => {
                s.b.start_node(SK::ENTRY, if flow { NF::FLOW } else { 0 }, 0)?;
            }
            NodeEv::StartItem => {
                s.b.start_node(SK::ITEM, NF::FLOW, 0)?;
            }
            NodeEv::StartKeyPath => {
                s.b.start_node(SK_KEY_PATH, 0, 0)?;
            }
            NodeEv::Finish => {
                s.b.finish_node()?;
            }
        }
        Ok(())
    }

    #[inline]
    fn finish_doc(s: &mut Self::Sink, eof_pos: usize, lead: Self::Lead) -> Result<(), EditError> {
        if s.section_open {
            s.b.finish_node()?;
        }
        s.tok(TK::EOF, 0, eof_pos, eof_pos, lead.0, lead.1)?;
        s.b.finish_node()?;
        Ok(())
    }

    fn collect_lead(
        s: &mut Self::Sink,
        pos: &mut usize,
        allow_nl: bool,
    ) -> Result<Self::Lead, EditError> {
        let l0 = s.b.mark_trivia();
        loop {
            let before = *pos;
            s.hws(pos)?;
            if allow_nl {
                s.scan_comment(pos)?;
                let _ = s.scan_eol(pos)?;
            }
            if *pos == before {
                return Ok((l0, s.b.mark_trivia()));
            }
        }
    }

    #[inline(always)]
    fn skip_hws(s: &mut Self::Sink, pos: &mut usize) -> Result<(), EditError> {
        s.hws(pos)
    }

    #[inline]
    fn expect_eol(s: &mut Self::Sink, pos: &mut usize) -> Result<(), EditError> {
        s.collect_trail(pos, true, true)
    }

    fn open_header(
        s: &mut Self::Sink,
        pos: &mut usize,
        is_arr: bool,
        lead: Self::Lead,
    ) -> Result<Self::Lead, EditError> {
        if s.section_open {
            s.b.finish_node()?;
        }
        let start = *pos;
        let olen = 1 + usize::from(is_arr);
        let sk = if is_arr {
            SK_ARRAY_TABLE_SECTION
        } else {
            SK_TABLE_SECTION
        };
        s.b.start_node(sk, 0, 0)?;
        s.b.start_node(SK_HEADER, 0, 0)?;
        *pos += olen;
        s.hws(pos)?;
        let m = s.punct(start, olen, lead.0, lead.1)?;
        Ok((m, m))
    }

    fn close_header(s: &mut Self::Sink, pos: &mut usize, is_arr: bool) -> Result<(), EditError> {
        let close = *pos;
        let olen = 1 + usize::from(is_arr);
        let m = s.b.mark_trivia();
        *pos += olen;
        s.collect_trail(pos, true, true)?;
        s.punct(close, olen, m, m)?;
        s.b.finish_node()?;
        s.section_open = true;
        Ok(())
    }

    #[inline]
    fn emit_key_seg(
        s: &mut Self::Sink,
        seg_idx: u32,
        style: KeyStyle,
        start: usize,
        end: usize,
        lead: Self::Lead,
    ) -> Result<Self::Lead, EditError> {
        let (tk, tf) = match style {
            KeyStyle::Bare => (TK::IDENT, 0),
            KeyStyle::SingleQuoted => (TK::STRING, TF::SINGLE_QUOTED),
            KeyStyle::DoubleQuoted => (TK::STRING, TF::DOUBLE_QUOTED),
        };
        s.b.start_node(SK_KEY_SEG, 0, seg_idx)?;
        let m = s.tok(tk, tf, start, end, lead.0, lead.1)?;
        s.b.finish_node()?;
        Ok((m, m))
    }

    #[inline]
    fn emit_dot(
        s: &mut Self::Sink,
        dot_pos: usize,
        lead: Self::Lead,
    ) -> Result<Self::Lead, EditError> {
        let m = s.punct(dot_pos, 1, lead.0, lead.1)?;
        Ok((m, m))
    }

    #[inline]
    fn emit_equals(
        s: &mut Self::Sink,
        pos: &mut usize,
        _lead: Self::Lead,
    ) -> Result<Self::Lead, EditError> {
        let eq = *pos;
        let l = s.b.mark_trivia();
        *pos += 1;
        s.hws(pos)?;
        let m = s.punct(eq, 1, l, l)?;
        Ok((m, m))
    }

    fn finish_scalar(
        s: &mut Self::Sink,
        pos: &mut usize,
        style: ScalarStyle,
        start: usize,
        end: usize,
        lead: Self::Lead,
        inline_allow_nl: Option<bool>,
    ) -> Result<(), EditError> {
        match inline_allow_nl {
            None => s.collect_trail(pos, true, true)?,
            Some(allow_nl) => s.collect_inline_val_trail(pos, allow_nl)?,
        }
        let (tk, tf) = match style {
            ScalarStyle::String { lit, multi } => {
                let q = if lit {
                    TF::SINGLE_QUOTED
                } else {
                    TF::DOUBLE_QUOTED
                };
                (TK::STRING, q | if multi { TF_MULTILINE } else { 0 })
            }
            ScalarStyle::Bool => (TK::BOOL, 0),
            ScalarStyle::Number => (TK::NUMBER, 0),
            ScalarStyle::DateTime => (TK_DATETIME, TF_TEMPORAL),
        };
        s.b.start_node(SK::SCALAR, 0, 0)?;
        s.tok(tk, tf, start, end, lead.0, lead.1)?;
        s.b.finish_node()?;
        Ok(())
    }

    fn open_container(
        s: &mut Self::Sink,
        pos: &mut usize,
        is_array: bool,
        allow_nl: bool,
        lead: Self::Lead,
    ) -> Result<(), EditError> {
        let sk = if is_array { SK::ARRAY } else { SK::OBJECT };
        s.b.start_node(sk, NF::FLOW, 0)?;
        let op = *pos;
        *pos += 1;
        s.collect_trail(pos, allow_nl, false)?;
        s.punct(op, 1, lead.0, lead.1)?;
        Ok(())
    }

    fn on_comma(
        s: &mut Self::Sink,
        pos: &mut usize,
        allow_nl: bool,
        lead: Self::Lead,
    ) -> Result<(), EditError> {
        let cp = *pos;
        *pos += 1;
        s.collect_trail(pos, allow_nl, false)?;
        s.punct(cp, 1, lead.0, lead.1)?;
        s.b.finish_node()?;
        Ok(())
    }

    fn close_container(
        s: &mut Self::Sink,
        pos: &mut usize,
        close_child: bool,
        lead: Self::Lead,
        parent_allow_nl: Option<bool>,
    ) -> Result<(), EditError> {
        if close_child {
            s.b.finish_node()?;
        }
        let cp = *pos;
        *pos += 1;
        match parent_allow_nl {
            None => s.collect_trail(pos, true, true)?,
            Some(allow_nl) => s.collect_inline_val_trail(pos, allow_nl)?,
        }
        s.punct(cp, 1, lead.0, lead.1)?;
        s.b.finish_node()?;
        Ok(())
    }
}
