//! Lossless Dotenv CST parser, escape decoder, optional `$VAR` expander, and tape projector.

#![forbid(unsafe_code)]

use alloc::{borrow::Cow, collections::BTreeMap, string::String, vec::Vec};

use super::{DotenvOptions, root_value_node};
use crate::model::cst::editor::TapeProvenance;
use crate::model::cst::helpers::{
    AdaptiveNameIndex, CstTapeProjector, check_direct_utf8, check_node_limit, decode_common_esc,
    decode_quoted_value, dedup_entries_by_key, emit_kv_tape, eol_len, finish_root_object_cst,
    is_hws, next_utf8_char, push_eol_trivia, push_hws_trivia, push_line_comment_trivia,
    push_src_leaf, push_src_tok, quoted_fact_style, scan_quoted_kv_val, scan_quoted_token,
    skip_blank_and_comment_lines, start_root_object_cst, trim_hws_end,
};
use crate::model::cst::layout::EditError as EE;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId, token_flags as TF};
use crate::model::cst::{CstLimitError, FormatId, SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::{FactKind, TreeFacts};
use crate::model::format::Duplicates;
use crate::model::{NodeKind as NK, NodeRole as NR, TreeTape};

pub(crate) const FLAG_BACKTICK: u8 = TF::BLOCK_SCALAR;
const MAX_EXPAND_DEPTH: usize = 32;
const MAX_EXPAND_BYTES: usize = 16 * 1024 * 1024;

macro_rules! env_p_helpers {
    ($($vis:vis fn $name:ident $(<$lt:lifetime>)? ($($a:ident : $t:ty),*) -> $r:ty = $b:expr;)*) => {$( $vis fn $name $(<$lt>)? ($($a: $t),*) -> $r { $b } )*};
}
env_p_helpers!(
    fn is_key_start(b: u8) -> bool = b.is_ascii_alphabetic() || b == b'_';
    fn is_key_cont(b: u8) -> bool = b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-');
    pub(crate) fn is_valid_key(key: &str) -> bool = { let b = key.as_bytes(); !b.is_empty() && is_key_start(b[0]) && b[1..].iter().all(|&c| is_key_cont(c)) };
    fn push_checked(out: &mut Vec<u8>, chunk: &[u8], budget: &mut usize) -> Result<(), EE> = { if chunk.len() > *budget { return Err(EE::Limit(CstLimitError::NodeLimitExceeded)); } *budget -= chunk.len(); out.extend_from_slice(chunk); Ok(()) };
    pub(crate) fn member_has_export(t: &CstTree, m: NodeId) -> bool = t.children_of(m).first().and_then(|c| c.as_token()).is_some_and(|tk| t.is_tok_kind(tk, TK::DIRECTIVE));
    pub(crate) fn member_key_token(t: &CstTree, m: NodeId) -> Option<TokenId> = t.children_of(m).get(usize::from(member_has_export(t, m)))?.as_token();
    pub(crate) fn member_val_node(t: &CstTree, m: NodeId) -> Option<NodeId> = t.children_of(m).get(2 + usize::from(member_has_export(t, m)))?.as_node();
);

fn decode_esc(b: &[u8], i: usize) -> Result<(char, usize), EE> {
    if let Some(res) = decode_common_esc(b, i) {
        return res;
    }
    match *b.get(i + 1).ok_or(EE::SyntaxError)? {
        b'v' => Ok(('\u{000B}', 2)),
        c if c < 0x80 => Ok((char::from(c), 2)),
        _ => {
            let c = next_utf8_char(b, i + 1).ok_or(EE::SyntaxError)?;
            Ok((c, 1 + c.len_utf8()))
        }
    }
}

/// Decodes a raw Dotenv value token (double-quoted, single-quoted, backtick, or bare).
pub fn decode_dotenv_value(raw: &[u8], flags: u8) -> Result<Cow<'_, [u8]>, EE> {
    let q = match flags & (TF::SINGLE_QUOTED | FLAG_BACKTICK | TF::DOUBLE_QUOTED) {
        f if (f & TF::SINGLE_QUOTED) != 0 => b'\'',
        f if (f & FLAG_BACKTICK) != 0 => b'`',
        f if (f & TF::DOUBLE_QUOTED) != 0 => b'"',
        _ => return Ok(Cow::Borrowed(raw)),
    };
    decode_quoted_value(raw, q, decode_esc)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ExpandMode {
    Bare,
    EscDollar,
    DoubleQuoted,
}

fn expand_bytes(
    b: &[u8],
    env: &BTreeMap<String, String>,
    mode: ExpandMode,
    depth: usize,
    budget: &mut usize,
    out: &mut Vec<u8>,
) -> Result<(), EE> {
    if depth > MAX_EXPAND_DEPTH {
        return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
    }
    let (mut i, mut cbuf, mut no_closing_brace) = (0usize, [0u8; 4], false);
    while i < b.len() {
        if mode == ExpandMode::DoubleQuoted && b[i] == b'\\' {
            let (ch, step) = decode_esc(b, i)?;
            push_checked(out, ch.encode_utf8(&mut cbuf).as_bytes(), budget)?;
            i += step;
        } else if mode == ExpandMode::EscDollar && b[i] == b'\\' && b.get(i + 1) == Some(&b'$') {
            push_checked(out, b"$", budget)?;
            i += 2;
        } else if b[i] != b'$' {
            let s = i;
            i += 1;
            while i < b.len() && b[i] != b'$' && !(mode != ExpandMode::Bare && b[i] == b'\\') {
                i += 1;
            }
            push_checked(out, &b[s..i], budget)?;
        } else if b.get(i + 1) == Some(&b'{') {
            if no_closing_brace {
                push_checked(out, b"$", budget)?;
                i += 1;
                continue;
            }
            let (mut d, mut j, mut saw_rbrace) = (1usize, i + 2, false);
            while j < b.len() && d > 0 {
                if mode == ExpandMode::DoubleQuoted && b[j] == b'\\' && j + 1 < b.len() {
                    j += decode_esc(b, j)?.1;
                    continue;
                }
                if mode == ExpandMode::EscDollar && b[j] == b'\\' && b.get(j + 1) == Some(&b'$') {
                    j += 2;
                    continue;
                }
                if b[j] == b'}' {
                    saw_rbrace = true;
                }
                d = d + usize::from(b[j] == b'{') - usize::from(b[j] == b'}');
                j += 1;
            }
            if d != 0 {
                if !saw_rbrace {
                    no_closing_brace = true;
                } else {
                    let scanned = j - (i + 2);
                    if scanned > *budget {
                        return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                    }
                    *budget -= scanned;
                }
                push_checked(out, b"$", budget)?;
                i += 1;
                continue;
            }
            let expr = &b[i + 2..j - 1];
            let k = expr
                .iter()
                .take_while(|&&c| c.is_ascii_alphanumeric() || c == b'_')
                .count();
            let (name, rest) = expr.split_at(k);
            let val = core::str::from_utf8(name)
                .ok()
                .and_then(|ns| env.get(ns))
                .map(String::as_str);
            let non_empty = val.is_some_and(|v| !v.is_empty());
            if let Some((use_val, def)) = rest
                .strip_prefix(b":-")
                .map(|d| (non_empty, d))
                .or_else(|| rest.strip_prefix(b"-").map(|d| (val.is_some(), d)))
            {
                if use_val && let Some(v) = val {
                    push_checked(out, v.as_bytes(), budget)?;
                } else {
                    expand_bytes(def, env, mode, depth + 1, budget, out)?;
                }
            } else if let Some(alt) = rest
                .strip_prefix(b":+")
                .filter(|_| non_empty)
                .or_else(|| rest.strip_prefix(b"+").filter(|_| val.is_some()))
            {
                expand_bytes(alt, env, mode, depth + 1, budget, out)?;
            } else if let Some(v) = val.filter(|_| rest.is_empty()) {
                push_checked(out, v.as_bytes(), budget)?;
            }
            i = j;
        } else if b.get(i + 1).is_some_and(|&c| is_key_start(c)) {
            let j = i
                + 2
                + b[i + 2..]
                    .iter()
                    .take_while(|&&c| c.is_ascii_alphanumeric() || c == b'_')
                    .count();
            if let Some(v) = core::str::from_utf8(&b[i + 1..j])
                .ok()
                .and_then(|ns| env.get(ns))
            {
                push_checked(out, v.as_bytes(), budget)?;
            }
            i = j;
        } else {
            push_checked(out, b"$", budget)?;
            i += 1;
        }
    }
    Ok(())
}

/// Expands `$VAR`, `${VAR}`, `${VAR:-default}`, `${VAR-default}`, `${VAR:+alt}`, and `${VAR+alt}`
/// references in `input` using `env` (preserving `\$` escapes when `honor_backslash_dollar`).
#[must_use]
pub fn expand_dotenv_vars(
    input: &str,
    env: &BTreeMap<String, String>,
    honor_backslash_dollar: bool,
) -> String {
    let (mut out, mut budget) = (Vec::with_capacity(input.len()), MAX_EXPAND_BYTES);
    let mode = if honor_backslash_dollar {
        ExpandMode::EscDollar
    } else {
        ExpandMode::Bare
    };
    let _ = expand_bytes(input.as_bytes(), env, mode, 0, &mut budget, &mut out);
    String::from_utf8(out).unwrap_or_default()
}

/// Parses `src` into a lossless Dotenv [`CstTree`] with default options.
pub fn parse_dotenv_cst(src: SourceBuf) -> Result<CstTree, EE> {
    parse_dotenv_cst_with_options(src, DotenvOptions::default())
}

/// Parses `src` into a lossless Dotenv [`CstTree`] under `opts`.
pub fn parse_dotenv_cst_with_options(src: SourceBuf, opts: DotenvOptions) -> Result<CstTree, EE> {
    parse_dotenv_cst_with_options_offset(src, opts).map_err(|(e, _)| e)
}

pub(crate) fn parse_dotenv_cst_with_options_offset(
    src: SourceBuf,
    opts: DotenvOptions,
) -> Result<CstTree, (EE, usize)> {
    let mut err_pos = 0usize;
    parse_dotenv_cst_inner(src, opts, &mut err_pos).map_err(|e| (e, err_pos))
}

fn parse_dotenv_cst_inner(
    src: SourceBuf,
    opts: DotenvOptions,
    err_pos: &mut usize,
) -> Result<CstTree, EE> {
    let (mut builder, n, mut pos) = start_root_object_cst(FormatId::Dotenv, src)?;
    let (mut count, mut l0) = (0usize, 0u32);
    let (l0, l1) = loop {
        *err_pos = pos;
        pos = skip_blank_and_comment_lines(&mut builder, pos, b"#")?;
        *err_pos = pos;
        let mut l1 = builder.mark_trivia();
        if pos >= n {
            break (l0, l1);
        }
        check_node_limit(&mut count, opts.max_nodes)?;
        builder.start_node(SK::MEMBER, 0, 0)?;
        let b = builder.source_bytes();
        if b[pos..].starts_with(b"export") && b.get(pos + 6).is_some_and(|&c| is_hws(c)) {
            let next = pos + 6 + b[pos + 6..].iter().take_while(|&&c| is_hws(c)).count();
            if next < n && b[next] != b'=' {
                let _ = push_hws_trivia(&mut builder, pos + 6)?;
                let e1 = builder.mark_trivia();
                push_src_tok(&mut builder, TK::DIRECTIVE, 0, pos, pos + 6, (l0, l1, e1))?;
                (l0, l1, pos) = (e1, e1, next);
            }
        }
        *err_pos = pos;
        let b = builder.source_bytes();
        if pos >= n || !is_key_start(b[pos]) {
            return Err(EE::SyntaxError);
        }
        let key_lo = pos;
        pos += 1 + b[pos + 1..].iter().take_while(|&&c| is_key_cont(c)).count();
        let key_hi = pos;
        pos = push_hws_trivia(&mut builder, pos)?;
        *err_pos = pos;
        let k1 = builder.mark_trivia();
        if pos >= n || builder.source_bytes()[pos] != b'=' {
            return Err(EE::SyntaxError);
        }
        let eq_pos = pos;
        let val_lo = push_hws_trivia(&mut builder, eq_pos + 1)?;
        *err_pos = val_lo;
        let eq1 = builder.mark_trivia();
        push_src_tok(&mut builder, TK::IDENT, 0, key_lo, key_hi, (l0, l1, k1))?;
        push_src_tok(
            &mut builder,
            TK::PUNCT,
            0,
            eq_pos,
            eq_pos + 1,
            (k1, k1, eq1),
        )?;
        let (tk, fl, val_hi) = if val_lo >= n
            || matches!(builder.source_bytes()[val_lo], b'\n' | b'\r')
        {
            pos = push_eol_trivia(&mut builder, val_lo)?;
            (TK::SCALAR, 0, val_lo)
        } else if matches!(builder.source_bytes()[val_lo], b'"' | b'\'' | b'`') {
            let (tk, fl, hi, np) =
                scan_quoted_kv_val(&mut builder, val_lo, false, b"#", FLAG_BACKTICK, decode_esc)?;
            pos = np;
            (tk, fl, hi)
        } else if builder.source_bytes()[val_lo] == b'#' && val_lo > eq_pos + 1 {
            pos = push_line_comment_trivia(&mut builder, val_lo)?;
            (TK::SCALAR, 0, val_lo)
        } else {
            let b = builder.source_bytes();
            let (mut vp, mut c_at) = (val_lo, None);
            while vp < n && !matches!(b[vp], b'\n' | b'\r') {
                if b[vp] == b'#' && vp > val_lo && is_hws(b[vp - 1]) {
                    c_at = Some(vp);
                    break;
                }
                vp += 1;
            }
            let hi = trim_hws_end(b, val_lo, c_at.unwrap_or(vp));
            push_hws_trivia(&mut builder, hi)?;
            pos = match c_at {
                Some(cp) => push_line_comment_trivia(&mut builder, cp)?,
                None => push_eol_trivia(&mut builder, vp)?,
            };
            (TK::SCALAR, 0, hi)
        };
        push_src_leaf(&mut builder, tk, fl, val_lo, val_hi, eq1)?;
        builder.finish_node()?;
        l0 = builder.mark_trivia();
    };
    finish_root_object_cst(&mut builder, n, l0, l1)?;
    Ok(builder.finish()?)
}

/// Fast zero-CST validator for Dotenv bytes (supports all options).
pub(crate) fn validate_dotenv_with_options_offset(
    src: &[u8],
    opts: DotenvOptions,
) -> Result<(), (EE, usize)> {
    parse_dotenv_direct::<true>(src, opts).map(|_| ())
}

/// Direct zero-CST [`TreeTape`] parser for Dotenv bytes when `opts.expand` is `false`.
pub(crate) fn parse_dotenv_tape_fast_offset<'a>(
    src: &'a [u8],
    opts: DotenvOptions,
) -> Option<Result<TreeTape<'a>, (EE, usize)>> {
    if opts.expand {
        return None;
    }
    Some(parse_dotenv_direct::<false>(src, opts).map(|t| t.unwrap()))
}

fn parse_dotenv_direct<'a, const VALIDATE_ONLY: bool>(
    src: &'a [u8],
    opts: DotenvOptions,
) -> Result<Option<TreeTape<'a>>, (EE, usize)> {
    check_direct_utf8(src)?;
    let (n, mut pos, mut count) = (
        src.len(),
        usize::from(src.starts_with(&[0xEF, 0xBB, 0xBF])) * 3,
        0usize,
    );
    type DotenvSpanEntry<'b> = (&'b [u8], usize, (usize, usize), u8);
    let mut entries: Vec<DotenvSpanEntry<'a>> = Vec::new();
    let skip_tail = |mut i: usize| -> Result<usize, EE> {
        while i < n && is_hws(src[i]) {
            i += 1;
        }
        if i < n && src[i] == b'#' {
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
            if pos < n && (matches!(src[pos], b'\n' | b'\r') || src[pos] == b'#') {
                pos = skip_tail(pos).map_err(|e| (e, pos))?;
            } else {
                break;
            }
        }
        if pos >= n {
            break;
        }
        check_node_limit(&mut count, opts.max_nodes).map_err(|e| (e, pos))?;
        if src[pos..].starts_with(b"export") && src.get(pos + 6).is_some_and(|&c| is_hws(c)) {
            let mut next = pos + 6;
            while next < n && is_hws(src[next]) {
                next += 1;
            }
            if next < n && src[next] != b'=' {
                pos = next;
            }
        }
        if pos >= n || !is_key_start(src[pos]) {
            return Err((EE::SyntaxError, pos));
        }
        let key_lo = pos;
        pos += 1;
        while pos < n && is_key_cont(src[pos]) {
            pos += 1;
        }
        let key_hi = pos;
        while pos < n && is_hws(src[pos]) {
            pos += 1;
        }
        if pos >= n || src[pos] != b'=' {
            return Err((EE::SyntaxError, pos));
        }
        let eq_pos = pos;
        pos += 1;
        while pos < n && is_hws(src[pos]) {
            pos += 1;
        }
        let val_lo = pos;
        let (fl, val_hi) = if val_lo >= n || matches!(src[val_lo], b'\n' | b'\r') {
            if val_lo < n {
                pos = val_lo + eol_len(src, val_lo);
            }
            (0u8, val_lo)
        } else if matches!(src[val_lo], b'"' | b'\'' | b'`') {
            let q = src[val_lo];
            let vp = scan_quoted_token(src, val_lo, false, decode_esc).map_err(|e| (e, val_lo))?;
            pos = skip_tail(vp + 1).map_err(|e| (e, vp + 1))?;
            (
                match q {
                    b'"' => TF::DOUBLE_QUOTED,
                    b'\'' => TF::SINGLE_QUOTED,
                    _ => FLAG_BACKTICK,
                },
                vp + 1,
            )
        } else if src[val_lo] == b'#' && val_lo > eq_pos + 1 {
            pos = skip_tail(val_lo).map_err(|e| (e, val_lo))?;
            (0u8, val_lo)
        } else {
            let eol = memchr::memchr2(b'\n', b'\r', &src[val_lo..]).map_or(n, |r| val_lo + r);
            let (mut c_at, mut s) = (None, val_lo);
            while let Some(rel) = memchr::memchr(b'#', &src[s..eol]) {
                let p = s + rel;
                if p > val_lo && is_hws(src[p - 1]) {
                    c_at = Some(p);
                    break;
                }
                s = p + 1;
            }
            let hi = trim_hws_end(src, val_lo, c_at.unwrap_or(eol));
            pos = if eol < n { eol + eol_len(src, eol) } else { n };
            (0u8, hi)
        };
        if !VALIDATE_ONLY || opts.duplicates == Duplicates::Refuse {
            entries.push((&src[key_lo..key_hi], key_lo, (val_lo, val_hi), fl));
        }
    }
    if VALIDATE_ONLY {
        if opts.duplicates == Duplicates::Refuse {
            dedup_entries_by_key(entries, opts.duplicates, |e| e.0).map_err(|e| (e, n))?;
        }
        return Ok(None);
    }
    let kept = dedup_entries_by_key(entries, opts.duplicates, |e| e.0).map_err(|e| (e, n))?;
    emit_kv_tape(src, kept.len().saturating_mul(2).saturating_add(2), |w| {
        w.open_obj(0)?;
        for (kb, kl, (vl, vh), fl) in kept {
            w.str_cow(kl, &Cow::Borrowed(kb), NR::Key)?;
            let dec = decode_dotenv_value(&src[vl..vh], fl)?;
            let off = vl
                + usize::from((fl & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED | FLAG_BACKTICK)) != 0);
            w.str_cow(off, &dec, NR::Value)?;
        }
        w.close_obj(n)
    })
    .map(Some)
}

/// Projects a [`TreeTape`], optional [`TreeFacts`], and provenance map from a Dotenv [`CstTree`].
pub fn project_dotenv_tape(
    tree: &CstTree,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_dotenv_tape_with_options(tree, DotenvOptions::default())
}

/// Projects a [`TreeTape`], optional [`TreeFacts`], and provenance map from a Dotenv [`CstTree`] under `opts`.
pub fn project_dotenv_tape_with_options(
    tree: &CstTree,
    opts: DotenvOptions,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    let root_obj = root_value_node(tree).ok_or(EE::InvalidTarget)?;
    let (mut env, mut expanded, mut keys, mut key_idx, mut kept, mut budget) = (
        BTreeMap::<String, String>::new(),
        BTreeMap::<NodeId, Vec<u8>>::new(),
        Vec::<&[u8]>::new(),
        AdaptiveNameIndex::new(),
        Vec::<NodeId>::new(),
        MAX_EXPAND_BYTES,
    );
    for &c in tree.children_of(root_obj) {
        let Some(mn) = c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::MEMBER)) else {
            continue;
        };
        let kb = tree.token_bytes(member_key_token(tree, mn).ok_or(EE::InvalidTarget)?);
        let dup_pos = (opts.duplicates != Duplicates::All)
            .then(|| key_idx.find(keys.len(), kb, |i| keys[i]))
            .flatten();
        if dup_pos.is_some() && opts.duplicates == Duplicates::Refuse {
            return Err(EE::SyntaxError);
        }
        let mut exp_val = None;
        if opts.expand {
            let vt = tree
                .first_token(member_val_node(tree, mn).ok_or(EE::InvalidTarget)?)
                .ok_or(EE::InvalidTarget)?;
            let (vtok, vraw) = (
                tree.token(vt).ok_or(EE::InvalidTarget)?,
                tree.token_bytes(vt),
            );
            let mut vb = Vec::new();
            if (vtok.flags & (TF::SINGLE_QUOTED | FLAG_BACKTICK)) != 0 {
                let dec = decode_dotenv_value(vraw, vtok.flags)?;
                push_checked(&mut vb, &dec, &mut budget)?;
            } else if vtok.has_flag(TF::DOUBLE_QUOTED) {
                let inner = vraw
                    .strip_prefix(b"\"")
                    .and_then(|s| s.strip_suffix(b"\""))
                    .ok_or(EE::SyntaxError)?;
                expand_bytes(
                    inner,
                    &env,
                    ExpandMode::DoubleQuoted,
                    0,
                    &mut budget,
                    &mut vb,
                )?;
            } else {
                expand_bytes(vraw, &env, ExpandMode::Bare, 0, &mut budget, &mut vb)?;
            }
            if let (Ok(ks), Ok(vs)) = (core::str::from_utf8(kb), core::str::from_utf8(&vb))
                && (opts.duplicates != Duplicates::First || !env.contains_key(ks))
            {
                env.insert(String::from(ks), String::from(vs));
            }
            exp_val = Some(vb);
        }
        match dup_pos {
            None => {
                if opts.duplicates != Duplicates::All {
                    keys.push(kb);
                    key_idx.record(keys.len(), |i| keys[i]);
                }
                kept.push(mn);
                if let Some(vb) = exp_val {
                    expanded.insert(mn, vb);
                }
            }
            Some(p) if opts.duplicates == Duplicates::Last => {
                let prev = core::mem::replace(&mut kept[p], mn);
                expanded.remove(&prev);
                if let Some(vb) = exp_val {
                    expanded.insert(mn, vb);
                }
            }
            Some(_) => {}
        }
    }
    let end = tree.source().as_bytes().len() as u64;
    let mut p = CstTapeProjector::new(tree, kept.len() * 2 + 1);
    p.open(0, NK::Object, ChildId::node(root_obj)?)?;
    for mn in kept {
        let (ft, kt) = (
            tree.first_token(mn).ok_or(EE::InvalidTarget)?,
            member_key_token(tree, mn).ok_or(EE::InvalidTarget)?,
        );
        let ki = p.prov.len() as u32;
        p.comments(ft, ki);
        if ft != kt {
            p.comments(kt, ki);
        }
        p.emit_token_key(kt)?;
        let vn = member_val_node(tree, mn).ok_or(EE::InvalidTarget)?;
        let vt = tree.first_token(vn).ok_or(EE::InvalidTarget)?;
        let vtok = tree.token(vt).ok_or(EE::InvalidTarget)?;
        let vi = p.prov.len() as u32;
        p.comments(vt, vi);
        p.facts.push(
            vi,
            FactKind::Style(quoted_fact_style(vtok.flags, FLAG_BACKTICK)),
        );
        if let Some(exp) = expanded.get(&mn) {
            p.str_val(None, exp, NR::Value, 0, ChildId::node(vn)?)?;
        } else {
            let dec = decode_dotenv_value(tree.token_bytes(vt), vtok.flags)?;
            let q = (vtok.flags & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED | FLAG_BACKTICK)) != 0;
            p.emit_decoded_str(vt, vn, &dec, matches!(dec, Cow::Borrowed(_)), q)?;
        }
    }
    p.close(end, NK::Object)?;
    p.finish(end)
}
