//! Lossless INI CST parser, escape/continuation decoder, and `TreeTape`/`TreeFacts` projector.

#![forbid(unsafe_code)]

use alloc::{borrow::Cow, vec, vec::Vec};

use super::{IniOptions, root_value_node};
use crate::model::cst::editor::TapeProvenance;
use crate::model::cst::helpers::{
    AdaptiveNameIndex, CstTapeProjector, DirectKvTape, check_direct_utf8, check_node_limit,
    decode_common_esc, decode_quoted_value, dedup_entries_by_key, emit_kv_tape, eol_len,
    finish_root_object_cst, is_hws, parse_hex_u32, push_hws_trivia, push_src_leaf, push_src_tok,
    quoted_fact_style, scan_line_tail, scan_quoted_kv_val, scan_quoted_token,
    skip_blank_and_comment_lines, start_root_object_cst, trim_hws_end,
};
use crate::model::cst::layout::EditError as EE;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstBuilder, CstTree, NodeId, TokenId, token_flags as TF};
use crate::model::cst::{FormatId, SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::{FactKind, FactStyle, TreeFacts};
use crate::model::format::Duplicates;
use crate::model::{NodeKind as NK, NodeRole as NR, TreeTape};

pub(crate) const FLAG_CONT: u8 = TF::BLOCK_SCALAR;
type KeyEntry<'a> = (&'a [u8], NodeId);
type SecGroup<'a> = (&'a [u8], Vec<NodeId>, Vec<KeyEntry<'a>>);

macro_rules! ini_p_helpers {
    ($($vis:vis fn $name:ident $(<$lt:lifetime>)? ($($a:ident : $t:ty),*) -> $r:ty = $b:expr;)*) => {$( $vis fn $name $(<$lt>)? ($($a: $t),*) -> $r { $b } )*};
}
ini_p_helpers!(
    fn scan_name(b: &[u8], lo: usize, stop: fn(u8) -> bool) -> Result<(usize, usize), EE> = { let mut p = lo; while p < b.len() && !stop(b[p]) { if (b[p] < 0x20 && b[p] != b'\t') || b[p] == 0x7F { return Err(EE::SyntaxError); } p += 1; } let hi = trim_hws_end(b, lo, p); (p < b.len() && hi > lo).then_some((hi, p)).ok_or(EE::SyntaxError) };
    pub(crate) fn section_name_token(t: &CstTree, s: NodeId) -> Option<TokenId> = t.children_of(s).get(1)?.as_token();
    pub(crate) fn member_key_token(t: &CstTree, m: NodeId) -> Option<TokenId> = t.children_of(m).first()?.as_token();
    pub(crate) fn member_sep_token(t: &CstTree, m: NodeId) -> Option<TokenId> = t.children_of(m).get(1)?.as_token();
    pub(crate) fn member_val_node(t: &CstTree, m: NodeId) -> Option<NodeId> = t.children_of(m).get(2)?.as_node();
    fn filter_dups(entries: Vec<KeyEntry<'_>>, dups: Duplicates) -> Result<Vec<NodeId>, EE> = Ok(dedup_entries_by_key(entries, dups, |e| e.0)?.into_iter().map(|(_, n)| n).collect());
);

fn decode_esc(b: &[u8], i: usize) -> Result<(char, usize), EE> {
    if let Some(res) = decode_common_esc(b, i) {
        return res;
    }
    match *b.get(i + 1).ok_or(EE::SyntaxError)? {
        c @ (b'"' | b'\\' | b'\'' | b';' | b'#') => Ok((char::from(c), 2)),
        b'x' => Ok((
            char::from(parse_hex_u32(&b[i + 2..], 2).ok_or(EE::SyntaxError)? as u8),
            4,
        )),
        b'U' => Ok((
            char::from_u32(parse_hex_u32(&b[i + 2..], 8).ok_or(EE::SyntaxError)?)
                .ok_or(EE::SyntaxError)?,
            10,
        )),
        _ => Err(EE::SyntaxError),
    }
}

/// Decodes a raw INI value token (double-quoted, single-quoted, or unquoted with continuations).
pub fn decode_ini_value(raw: &[u8], flags: u8) -> Result<Cow<'_, [u8]>, EE> {
    if (flags & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED)) != 0 {
        let q = if (flags & TF::SINGLE_QUOTED) != 0 {
            b'\''
        } else {
            b'"'
        };
        return decode_quoted_value(raw, q, decode_esc);
    }
    if (flags & FLAG_CONT) == 0 {
        return Ok(Cow::Borrowed(raw));
    }
    let mut tr = raw;
    loop {
        tr = &tr[..trim_hws_end(tr, 0, tr.len())];
        let Some(r) = tr
            .strip_suffix(b"\\\r\n")
            .or_else(|| tr.strip_suffix(b"\\\n"))
            .or_else(|| tr.strip_suffix(b"\\\r"))
        else {
            break;
        };
        tr = r;
    }
    let (mut out, mut i) = (Vec::with_capacity(tr.len()), 0);
    while i < tr.len() {
        if tr[i] == b'\\' && tr.get(i + 1).is_some_and(|&c| matches!(c, b'\n' | b'\r')) {
            i += 1 + eol_len(tr, i + 1);
            i += tr[i..].iter().take_while(|&&c| is_hws(c)).count();
        } else {
            out.push(tr[i]);
            i += 1;
        }
    }
    Ok(Cow::Owned(out))
}

/// Checks whether `b` is a canonical RFC 8259 JSON number (excluding `-0`).
pub(crate) fn is_ini_number(b: &[u8]) -> Option<u16> {
    (b != b"-0")
        .then(|| crate::model::num::classify_strict_json_number(b))
        .flatten()
}

/// Parses `src` into a lossless INI [`CstTree`] with default options.
pub fn parse_ini_cst(src: SourceBuf) -> Result<CstTree, EE> {
    parse_ini_cst_with_options(src, IniOptions::default())
}

/// Parses `src` into a lossless INI [`CstTree`] under `opts`.
pub fn parse_ini_cst_with_options(src: SourceBuf, opts: IniOptions) -> Result<CstTree, EE> {
    parse_ini_cst_with_options_offset(src, opts).map_err(|(e, _)| e)
}

pub(crate) fn parse_ini_cst_with_options_offset(
    src: SourceBuf,
    opts: IniOptions,
) -> Result<CstTree, (EE, usize)> {
    let mut err_pos = 0usize;
    parse_ini_cst_inner(src, opts, &mut err_pos).map_err(|e| (e, err_pos))
}

fn parse_ini_cst_inner(
    src: SourceBuf,
    opts: IniOptions,
    err_pos: &mut usize,
) -> Result<CstTree, EE> {
    let (mut builder, n, mut pos) = start_root_object_cst(FormatId::Ini, src)?;
    let (mut in_sec, mut count, mut l0) = (false, 0usize, 0u32);
    let (l0, l1) = loop {
        *err_pos = pos;
        pos = skip_blank_and_comment_lines(&mut builder, pos, b";#")?;
        *err_pos = pos;
        let l1 = builder.mark_trivia();
        if pos >= n {
            break (l0, l1);
        }
        check_node_limit(&mut count, opts.max_nodes)?;
        let ch = builder.source_bytes()[pos];
        if ch == b'[' {
            if in_sec {
                builder.finish_node()?;
            }
            builder.start_node(SK::MAPPING, 0, 0)?;
            in_sec = true;
            let name_lo = push_hws_trivia(&mut builder, pos + 1)?;
            let o1 = builder.mark_trivia();
            push_src_tok(&mut builder, TK::PUNCT, 0, pos, pos + 1, (l0, l1, o1))?;
            *err_pos = name_lo;
            let (name_hi, p) = scan_name(builder.source_bytes(), name_lo, |c| c == b']')?;
            push_hws_trivia(&mut builder, name_hi)?;
            let n1 = builder.mark_trivia();
            push_src_tok(&mut builder, TK::SCALAR, 0, name_lo, name_hi, (o1, o1, n1))?;
            *err_pos = p + 1;
            pos = scan_line_tail(&mut builder, p + 1, b";#")?;
            l0 = builder.mark_trivia();
            push_src_tok(&mut builder, TK::PUNCT, 0, p, p + 1, (n1, n1, l0))?;
            continue;
        }
        if ch < 0x20 || ch == 0x7F {
            return Err(EE::SyntaxError);
        }
        *err_pos = pos;
        let (key_hi, p) = scan_name(builder.source_bytes(), pos, |c| matches!(c, b'=' | b':'))?;
        push_hws_trivia(&mut builder, key_hi)?;
        let k1 = builder.mark_trivia();
        let val_lo = push_hws_trivia(&mut builder, p + 1)?;
        *err_pos = val_lo;
        let s1 = builder.mark_trivia();
        builder.start_node(SK::MEMBER, 0, 0)?;
        push_src_tok(&mut builder, TK::SCALAR, 0, pos, key_hi, (l0, l1, k1))?;
        push_src_tok(&mut builder, TK::PUNCT, 0, p, p + 1, (k1, k1, s1))?;
        let (tk, fl, val_hi) =
            if val_lo < n && matches!(builder.source_bytes()[val_lo], b'"' | b'\'') {
                let (tk, fl, hi, np) =
                    scan_quoted_kv_val(&mut builder, val_lo, true, b";#", 0, decode_esc)?;
                pos = np;
                (tk, fl, hi)
            } else {
                let (val_hi, cont, np) = scan_unquoted(&mut builder, val_lo, val_lo > p + 1)?;
                pos = np;
                let rv = &builder.source_bytes()[val_lo..val_hi];
                let (tk, fl) = if cont {
                    (TK::SCALAR, FLAG_CONT)
                } else if rv == b"true" || rv == b"false" {
                    (TK::BOOL, 0)
                } else if is_ini_number(rv).is_some() {
                    (TK::NUMBER, 0)
                } else {
                    (TK::SCALAR, 0)
                };
                (tk, fl, val_hi)
            };
        push_src_leaf(&mut builder, tk, fl, val_lo, val_hi, s1)?;
        builder.finish_node()?;
        l0 = builder.mark_trivia();
    };
    if in_sec {
        builder.finish_node()?;
    }
    finish_root_object_cst(&mut builder, n, l0, l1)?;
    Ok(builder.finish()?)
}

fn scan_unquoted(
    builder: &mut CstBuilder,
    val_lo: usize,
    prec_ws: bool,
) -> Result<(usize, bool, usize), EE> {
    let b = builder.source_bytes();
    let (n, mut line_lo, mut seg_lo, mut p) = (b.len(), val_lo, val_lo, val_lo);
    let (mut cont, mut prior, mut seg_ws) = (false, false, prec_ws);
    let hi = 'scan: loop {
        while p < n && !matches!(b[p], b'\n' | b'\r') {
            let ch = b[p];
            if matches!(ch, b';' | b'#') {
                let aws = if p > seg_lo { is_hws(b[p - 1]) } else { seg_ws };
                let is_c = if ch == b';' {
                    aws || (!prior && p == seg_lo)
                } else {
                    aws && (prior
                        || p > seg_lo
                        || p + 1 >= n
                        || is_hws(b[p + 1])
                        || matches!(b[p + 1], b'\n' | b'\r'))
                };
                if is_c {
                    break 'scan trim_hws_end(b, line_lo, p).max(val_lo);
                }
            } else if (ch < 0x20 && ch != b'\t') || ch == 0x7F {
                return Err(EE::SyntaxError);
            }
            p += 1;
        }
        if p < n && p > seg_lo && b[p - 1] == b'\\' {
            (cont, prior, line_lo) = (true, prior | (p - 1 > seg_lo), p + eol_len(b, p));
            let s = line_lo + b[line_lo..].iter().take_while(|&&c| is_hws(c)).count();
            (seg_lo, seg_ws, p) = (s, s > line_lo, s);
            continue;
        }
        break trim_hws_end(b, line_lo, p).max(val_lo);
    };
    Ok((hi, cont, scan_line_tail(builder, hi, b";#")?))
}

fn project_ini_member(p: &mut CstTapeProjector<'_>, mn: NodeId) -> Result<(), EE> {
    let kt = member_key_token(p.tree, mn).ok_or(EE::InvalidTarget)?;
    p.comments(kt, p.prov.len() as u32);
    p.emit_token_key(kt)?;
    let vn = member_val_node(p.tree, mn).ok_or(EE::InvalidTarget)?;
    let vt = p.tree.first_token(vn).ok_or(EE::InvalidTarget)?;
    let (vtok, raw, vi, vcid) = (
        p.tree.token(vt).ok_or(EE::InvalidTarget)?,
        p.tree.token_bytes(vt),
        p.prov.len() as u32,
        ChildId::node(vn)?,
    );
    p.comments(vt, vi);
    let off = p.token_src_offset(vt);
    if (vtok.flags & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED | FLAG_CONT)) != 0 {
        p.facts
            .push(vi, FactKind::Style(quoted_fact_style(vtok.flags, 0)));
        let dec = decode_ini_value(raw, vtok.flags)?;
        p.emit_decoded_str(
            vt,
            vn,
            &dec,
            matches!(dec, Cow::Borrowed(_)),
            !vtok.has_flag(FLAG_CONT),
        )?;
    } else if raw == b"true" || raw == b"false" {
        p.emit(
            off,
            raw,
            if raw == b"true" { NK::True } else { NK::False },
            NR::Value,
            0,
            vcid,
        )?;
    } else if let Some(nfl) = is_ini_number(raw) {
        p.emit(off, raw, NK::Number, NR::Value, nfl, vcid)?;
    } else {
        p.facts.push(vi, FactKind::Style(FactStyle::Plain));
        p.str_val(off, raw, NR::Value, 0, vcid)?;
    }
    Ok(())
}

/// Fast zero-CST validator for INI bytes.
pub(crate) fn validate_ini_with_options_offset(
    src: &[u8],
    opts: IniOptions,
) -> Result<(), (EE, usize)> {
    parse_ini_direct::<true>(src, opts).map(|_| ())
}

/// Direct zero-CST [`TreeTape`] parser for INI bytes.
pub(crate) fn parse_ini_tape_with_options_offset<'a>(
    src: &'a [u8],
    opts: IniOptions,
) -> Result<TreeTape<'a>, (EE, usize)> {
    parse_ini_direct::<false>(src, opts).map(|t| t.unwrap())
}

fn parse_ini_direct<'a, const VALIDATE_ONLY: bool>(
    src: &'a [u8],
    opts: IniOptions,
) -> Result<Option<TreeTape<'a>>, (EE, usize)> {
    check_direct_utf8(src)?;
    let (n, mut pos, mut count) = (
        src.len(),
        usize::from(src.starts_with(&[0xEF, 0xBB, 0xBF])) * 3,
        0usize,
    );
    type IniSpanEntry<'b> = (&'b [u8], usize, (usize, usize), u8);
    type IniSecEntry<'b> = ((usize, usize), Vec<IniSpanEntry<'b>>);
    let (mut globals, mut gkeys, mut gidx): (
        Vec<IniSpanEntry<'a>>,
        Vec<&'a [u8]>,
        AdaptiveNameIndex,
    ) = (Vec::new(), Vec::new(), AdaptiveNameIndex::new());
    let (mut secs, mut sidx): (Vec<IniSecEntry<'a>>, AdaptiveNameIndex) =
        (Vec::new(), AdaptiveNameIndex::new());
    let mut cur_sec: Option<usize> = None;
    let skip_tail = |mut i: usize| -> Result<usize, EE> {
        while i < n && is_hws(src[i]) {
            i += 1;
        }
        if i < n && matches!(src[i], b';' | b'#') {
            i = memchr::memchr2(b'\n', b'\r', &src[i..]).map_or(n, |r| i + r);
        } else if i < n && !matches!(src[i], b'\n' | b'\r') {
            return Err(EE::SyntaxError);
        }
        if i < n && matches!(src[i], b'\n' | b'\r') {
            i += eol_len(src, i);
        }
        Ok(i)
    };
    while pos < n {
        loop {
            while pos < n && is_hws(src[pos]) {
                pos += 1;
            }
            if pos < n && matches!(src[pos], b'\n' | b'\r' | b';' | b'#') {
                pos = skip_tail(pos).map_err(|e| (e, pos))?;
            } else {
                break;
            }
        }
        if pos >= n {
            break;
        }
        check_node_limit(&mut count, opts.max_nodes).map_err(|e| (e, pos))?;
        let ch = src[pos];
        if ch == b'[' {
            let mut nlo = pos + 1;
            while nlo < n && is_hws(src[nlo]) {
                nlo += 1;
            }
            let (nhi, p) = scan_name(src, nlo, |c| c == b']').map_err(|e| (e, nlo))?;
            pos = skip_tail(p + 1).map_err(|e| (e, p + 1))?;
            let sb = &src[nlo..nhi];
            if gidx.find(gkeys.len(), sb, |i| gkeys[i]).is_some() {
                return Err((EE::SyntaxError, nlo));
            }
            cur_sec = Some(
                if let Some(i) = sidx.find(secs.len(), sb, |i| &src[secs[i].0.0..secs[i].0.1]) {
                    i
                } else {
                    let idx = secs.len();
                    secs.push(((nlo, nhi), Vec::new()));
                    sidx.record(secs.len(), |i| &src[secs[i].0.0..secs[i].0.1]);
                    idx
                },
            );
            continue;
        }
        if ch < 0x20 || ch == 0x7F {
            return Err((EE::SyntaxError, pos));
        }
        let klo = pos;
        let (khi, p) = scan_name(src, klo, |c| matches!(c, b'=' | b':')).map_err(|e| (e, klo))?;
        let mut vlo = p + 1;
        while vlo < n && is_hws(src[vlo]) {
            vlo += 1;
        }
        let (fl, vhi) = if vlo < n && matches!(src[vlo], b'"' | b'\'') {
            let q = src[vlo];
            let vp = scan_quoted_token(src, vlo, true, decode_esc).map_err(|e| (e, vlo))?;
            pos = skip_tail(vp + 1).map_err(|e| (e, vp + 1))?;
            (
                if q == b'"' {
                    TF::DOUBLE_QUOTED
                } else {
                    TF::SINGLE_QUOTED
                },
                vp + 1,
            )
        } else {
            let (mut line_lo, mut seg_lo, mut q, mut cont, mut prior, mut seg_ws) =
                (vlo, vlo, vlo, false, false, vlo > p + 1);
            let hi = 'scan: loop {
                while q < n && !matches!(src[q], b'\n' | b'\r') {
                    let c = src[q];
                    if matches!(c, b';' | b'#') {
                        let aws = if q > seg_lo {
                            is_hws(src[q - 1])
                        } else {
                            seg_ws
                        };
                        let is_c = if c == b';' {
                            aws || (!prior && q == seg_lo)
                        } else {
                            aws && (prior
                                || q > seg_lo
                                || q + 1 >= n
                                || is_hws(src[q + 1])
                                || matches!(src[q + 1], b'\n' | b'\r'))
                        };
                        if is_c {
                            break 'scan trim_hws_end(src, line_lo, q).max(vlo);
                        }
                    } else if (c < 0x20 && c != b'\t') || c == 0x7F {
                        return Err((EE::SyntaxError, q));
                    }
                    q += 1;
                }
                if q < n && q > seg_lo && src[q - 1] == b'\\' {
                    (cont, prior, line_lo) = (true, prior | (q - 1 > seg_lo), q + eol_len(src, q));
                    let mut s = line_lo;
                    while s < n && is_hws(src[s]) {
                        s += 1;
                    }
                    (seg_lo, seg_ws, q) = (s, s > line_lo, s);
                    continue;
                }
                break trim_hws_end(src, line_lo, q).max(vlo);
            };
            pos = skip_tail(hi).map_err(|e| (e, hi))?;
            (if cont { FLAG_CONT } else { 0 }, hi)
        };
        let kb = &src[klo..khi];
        if let Some(si) = cur_sec {
            if !VALIDATE_ONLY || opts.duplicates == Duplicates::Refuse {
                secs[si].1.push((kb, klo, (vlo, vhi), fl));
            }
        } else {
            if sidx
                .find(secs.len(), kb, |i| &src[secs[i].0.0..secs[i].0.1])
                .is_some()
            {
                return Err((EE::SyntaxError, klo));
            }
            if gidx.find(gkeys.len(), kb, |i| gkeys[i]).is_none() {
                gkeys.push(kb);
                gidx.record(gkeys.len(), |i| gkeys[i]);
            }
            if !VALIDATE_ONLY || opts.duplicates == Duplicates::Refuse {
                globals.push((kb, klo, (vlo, vhi), fl));
            }
        }
    }
    if VALIDATE_ONLY {
        if opts.duplicates == Duplicates::Refuse {
            dedup_entries_by_key(globals, opts.duplicates, |e| e.0).map_err(|e| (e, n))?;
            for (_, ms) in secs {
                dedup_entries_by_key(ms, opts.duplicates, |e| e.0).map_err(|e| (e, n))?;
            }
        }
        return Ok(None);
    }
    let kept_globals =
        dedup_entries_by_key(globals, opts.duplicates, |e| e.0).map_err(|e| (e, n))?;
    let (mut kept_secs, mut est) = (Vec::with_capacity(secs.len()), kept_globals.len() * 2 + 2);
    for (sp, ms) in secs {
        let km = dedup_entries_by_key(ms, opts.duplicates, |e| e.0).map_err(|e| (e, n))?;
        est += km.len() * 2 + 2;
        kept_secs.push((sp, km));
    }
    let emit_m =
        |w: &mut DirectKvTape<'a>, (kb, kl, (vl, vh), fl): IniSpanEntry<'a>| -> Result<(), EE> {
            w.str_cow(kl, &Cow::Borrowed(kb), NR::Key)?;
            let raw = &src[vl..vh];
            if (fl & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED | FLAG_CONT)) != 0 {
                let off = vl + usize::from((fl & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED)) != 0);
                w.str_cow(off, &decode_ini_value(raw, fl)?, NR::Value)
            } else if raw == b"true" || raw == b"false" {
                w.scalar(
                    vl,
                    raw.len(),
                    if raw == b"true" { NK::True } else { NK::False },
                    NR::Value,
                    0,
                )
            } else if let Some(nfl) = is_ini_number(raw) {
                w.scalar(vl, raw.len(), NK::Number, NR::Value, nfl)
            } else {
                w.str_cow(vl, &Cow::Borrowed(raw), NR::Value)
            }
        };
    emit_kv_tape(src, est, |w| {
        w.open_obj(0)?;
        for m in kept_globals {
            emit_m(w, m)?;
        }
        for ((sl, sh), ms) in kept_secs {
            w.str_cow(sl, &Cow::Borrowed(&src[sl..sh]), NR::Key)?;
            w.open_obj(sl)?;
            for m in ms {
                emit_m(w, m)?;
            }
            w.close_obj(sh)?;
        }
        w.close_obj(n)
    })
    .map(Some)
}

/// Projects a [`TreeTape`], optional [`TreeFacts`], and provenance map from an INI [`CstTree`].
pub fn project_ini_tape(
    tree: &CstTree,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_ini_tape_with_options(tree, IniOptions::default())
}

/// Projects a [`TreeTape`], optional [`TreeFacts`], and provenance map from an INI [`CstTree`] under `opts`.
pub fn project_ini_tape_with_options(
    tree: &CstTree,
    opts: IniOptions,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    let root_obj = root_value_node(tree).ok_or(EE::InvalidTarget)?;
    let (mut globals, mut global_keys, mut global_idx): (
        Vec<KeyEntry<'_>>,
        Vec<&[u8]>,
        AdaptiveNameIndex,
    ) = (Vec::new(), Vec::new(), AdaptiveNameIndex::new());
    let (mut sections, mut sec_idx): (Vec<SecGroup<'_>>, AdaptiveNameIndex) =
        (Vec::new(), AdaptiveNameIndex::new());
    for &c in tree.children_of(root_obj) {
        let Some(nid) = c.as_node() else { continue };
        match tree.kind_of(nid) {
            Some(SK::MEMBER) => {
                let kb = tree.token_bytes(member_key_token(tree, nid).ok_or(EE::InvalidTarget)?);
                if sec_idx
                    .find(sections.len(), kb, |i| sections[i].0)
                    .is_some()
                {
                    return Err(EE::SyntaxError);
                }
                if global_idx
                    .find(global_keys.len(), kb, |i| global_keys[i])
                    .is_none()
                {
                    global_keys.push(kb);
                    global_idx.record(global_keys.len(), |i| global_keys[i]);
                }
                globals.push((kb, nid));
            }
            Some(SK::MAPPING) => {
                let sb = tree.token_bytes(section_name_token(tree, nid).ok_or(EE::InvalidTarget)?);
                if global_idx
                    .find(global_keys.len(), sb, |i| global_keys[i])
                    .is_some()
                {
                    return Err(EE::SyntaxError);
                }
                let si = if let Some(i) = sec_idx.find(sections.len(), sb, |i| sections[i].0) {
                    sections[i].1.push(nid);
                    i
                } else {
                    let idx = sections.len();
                    sections.push((sb, vec![nid], Vec::new()));
                    sec_idx.record(sections.len(), |i| sections[i].0);
                    idx
                };
                for &mc in tree.children_of(nid) {
                    if let Some(mn) = mc
                        .as_node()
                        .filter(|&n| tree.kind_of(n) == Some(SK::MEMBER))
                    {
                        sections[si].2.push((
                            tree.token_bytes(member_key_token(tree, mn).ok_or(EE::InvalidTarget)?),
                            mn,
                        ));
                    }
                }
            }
            _ => {}
        }
    }
    let kept_globals = filter_dups(globals, opts.duplicates)?;
    let kept_secs: Vec<_> = sections
        .into_iter()
        .map(|(_, hs, ms)| Ok((hs, filter_dups(ms, opts.duplicates)?)))
        .collect::<Result<_, EE>>()?;
    let end = tree.source().as_bytes().len() as u64;
    let mut p = CstTapeProjector::new(tree, tree.nodes().len());
    p.open(0, NK::Object, ChildId::node(root_obj)?)?;
    for mn in kept_globals {
        project_ini_member(&mut p, mn)?;
    }
    for (sec_nodes, members) in kept_secs {
        let (first_sn, last_sn) = (sec_nodes[0], *sec_nodes.last().unwrap_or(&sec_nodes[0]));
        let nt = section_name_token(tree, first_sn).ok_or(EE::InvalidTarget)?;
        let ki = p.prov.len() as u32;
        for &sn in &sec_nodes {
            for idx in [0usize, 2] {
                if let Some(t) = tree.children_of(sn).get(idx).and_then(|c| c.as_token()) {
                    p.comments(t, ki);
                }
            }
        }
        p.emit_token_key(nt)?;
        let oo = tree
            .first_token(first_sn)
            .and_then(|t| tree.token(t))
            .map_or(0, |t| u64::from(t.span.offset()));
        p.open(oo, NK::Object, ChildId::node(first_sn)?)?;
        for mn in members {
            project_ini_member(&mut p, mn)?;
        }
        let co = tree
            .last_token(last_sn)
            .and_then(|t| tree.token(t))
            .map_or(0, |t| t.span.end() as u64);
        p.close(co, NK::Object)?;
    }
    p.close(end, NK::Object)?;
    p.finish(end)
}
