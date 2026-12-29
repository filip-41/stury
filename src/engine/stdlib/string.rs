//! UTF-8 string manipulation and pattern matching (`LIKE`, `ILIKE`, `SIMILAR TO`) kernels.

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;

use regex_automata::nfa::thompson::{self, pikevm::PikeVM};
use regex_automata::util::syntax;
use regex_automata::{Anchored, Input, PatternID};

use crate::ir::{BuiltinId, EvalDialect};
use crate::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, DecodedSlice, LogicalType, ScalarValue, StringView,
};
use crate::model::value_view::ValueView;

use super::{
    EvalContext, RowState, ViewErr, check_args_valid, eval_view_bool_rows, eval_view_flat_rows,
    mark_null, push_view_str, row_state, unbox_view, view_req_bytes, view_req_i64, view_req_str,
    view_str,
};
use crate::engine::EngineError;
use crate::engine::filter::{ErrorPolicy, EvalErrorCode};
use crate::engine::row_store::{append_arena_view, flush_arena_chunk};

const MAX_STRING_GROWTH_BYTES: usize = 4 * 1024 * 1024;

#[inline]
fn utf8_char_len(b: &[u8]) -> usize {
    if b.is_ascii() {
        b.len()
    } else {
        core::str::from_utf8(b).map_or(b.len(), |s| s.chars().count())
    }
}

#[inline]
fn str_len_view(v: ValueView<'_>, byte_len: bool) -> Result<i64, EvalErrorCode> {
    match unbox_view(v) {
        ValueView::Utf8(b) => Ok(if byte_len { b.len() } else { utf8_char_len(b) } as i64),
        ValueView::Binary(b) => Ok(b.len() as i64),
        _ => Err(EvalErrorCode::TypeMismatch),
    }
}

#[inline]
fn opt_escape_view(v: &[ValueView<'_>]) -> Result<Option<char>, EvalErrorCode> {
    Ok(if v.len() == 3 {
        view_req_str(v[2])?.chars().next()
    } else {
        None
    })
}

pub(super) fn eval_concat_view(
    b: BuiltinId,
    args: &[ValueView<'_>],
) -> Result<ScalarValue, EngineError> {
    let (sep, items) = if b == BuiltinId::ConcatWs {
        let s0 = unbox_view(args[0]);
        if s0.is_null_or_absent() {
            return Ok(ScalarValue::Null);
        }
        (
            Some(view_req_str(s0).map_err(EvalErrorCode::into_engine_error)?),
            &args[1..],
        )
    } else {
        (None, args)
    };
    let (mut buf, mut first) = (String::new(), true);
    for v in items
        .iter()
        .map(|&raw| unbox_view(raw))
        .filter(|v| !v.is_null_or_absent())
    {
        if let Some(sp) = sep
            && !first
        {
            buf.push_str(sp);
        }
        first = false;
        push_view_str(&mut buf, v);
    }
    Ok(ScalarValue::Utf8(buf))
}

pub(super) fn try_eval_view(
    b: BuiltinId,
    args: &[ValueView<'_>],
    dialect: EvalDialect,
) -> Result<Option<ScalarValue>, ViewErr> {
    use BuiltinId as B;
    Ok(Some(match b {
        B::StrLen | B::OctetLen => ScalarValue::Int64(str_len_view(args[0], b == B::OctetLen)?),
        B::Lower => ScalarValue::Utf8(view_req_str(args[0])?.to_lowercase()),
        B::Upper => ScalarValue::Utf8(view_req_str(args[0])?.to_uppercase()),
        B::Reverse => ScalarValue::Utf8(view_req_str(args[0])?.chars().rev().collect()),
        B::Trim | B::LTrim | B::RTrim => {
            let (l, r, s) = (b != B::RTrim, b != B::LTrim, view_req_str(args[0])?);
            let out = if args.len() == 2 {
                let cs = view_req_str(args[1])?;
                let pred = |ch| cs.contains(ch);
                let s = if l { s.trim_start_matches(pred) } else { s };
                if r { s.trim_end_matches(pred) } else { s }
            } else {
                let s = if l { s.trim_start() } else { s };
                if r { s.trim_end() } else { s }
            };
            ScalarValue::Utf8(String::from(out))
        }
        B::Substr => {
            let (s, raw_start) = (view_req_str(args[0])?, view_req_i64(args[1])?);
            let clen = s.chars().count();
            let signed_start = if raw_start < 0 {
                (clen as i64).saturating_add(raw_start)
            } else if dialect.config().index_base == 1 {
                raw_start.saturating_sub(1)
            } else {
                raw_start
            };
            let start = usize::try_from(signed_start.max(0))
                .unwrap_or(usize::MAX)
                .min(clen);
            let take = if args.len() == 3 {
                let n = view_req_i64(args[2])?;
                let adj = if signed_start < 0 {
                    n.saturating_add(signed_start)
                } else {
                    n
                }
                .max(0);
                usize::try_from(adj).unwrap_or(usize::MAX).min(clen)
            } else {
                clen
            };
            ScalarValue::Utf8(s.chars().skip(start).take(take).collect())
        }
        B::Replace => {
            let (s, from, to) = (
                view_req_str(args[0])?,
                view_req_str(args[1])?,
                view_req_str(args[2])?,
            );
            if from.is_empty() {
                return Ok(Some(ScalarValue::Utf8(String::from(s))));
            }
            let limit = MAX_STRING_GROWTH_BYTES.max(s.len());
            let (mut out, mut last) = (String::with_capacity(s.len().min(limit)), 0usize);
            for (idx, _) in s.match_indices(from) {
                let chunk = &s[last..idx];
                if out
                    .len()
                    .saturating_add(chunk.len())
                    .saturating_add(to.len())
                    > limit
                {
                    return Err(ViewErr::Oom);
                }
                out.push_str(chunk);
                out.push_str(to);
                last = idx + from.len();
            }
            let tail = &s[last..];
            if out.len().saturating_add(tail.len()) > limit {
                return Err(ViewErr::Oom);
            }
            out.push_str(tail);
            ScalarValue::Utf8(out)
        }
        B::SplitPart => {
            let (s, d, idx) = (
                view_req_str(args[0])?,
                view_req_str(args[1])?,
                view_req_i64(args[2])?,
            );
            let part = if idx == 0 {
                ""
            } else if d.is_empty() {
                if idx == 1 || idx == -1 { s } else { "" }
            } else if idx > 0 {
                usize::try_from(idx - 1)
                    .ok()
                    .and_then(|n| s.split(d).nth(n))
                    .unwrap_or("")
            } else {
                let parts: Vec<&str> = s.split(d).collect();
                match usize::try_from(idx.unsigned_abs()) {
                    Ok(neg) if neg <= parts.len() => parts[parts.len() - neg],
                    _ => "",
                }
            };
            ScalarValue::Utf8(String::from(part))
        }
        B::StringSplit => {
            let (s, delim) = (view_req_str(args[0])?, view_req_str(args[1])?);
            ScalarValue::List(if delim.is_empty() {
                s.chars()
                    .map(|ch| ScalarValue::Utf8(String::from(ch)))
                    .collect()
            } else {
                s.split(delim)
                    .map(|p| ScalarValue::Utf8(String::from(p)))
                    .collect()
            })
        }
        B::ConcatStrict => {
            let mut buf = String::new();
            for &v in args {
                push_view_str(&mut buf, v);
            }
            ScalarValue::Utf8(buf)
        }
        B::Instr => {
            let (hay, needle) = (view_req_str(args[0])?, view_req_str(args[1])?);
            ScalarValue::Int64(
                hay.find(needle)
                    .map_or(0, |i| (hay[..i].chars().count() + 1) as i64),
            )
        }
        B::StartsWith | B::EndsWith | B::Contains => {
            let (s, t) = (view_req_str(args[0])?, view_req_str(args[1])?);
            ScalarValue::Bool(match b {
                B::StartsWith => s.starts_with(t),
                B::EndsWith => s.ends_with(t),
                _ => s.contains(t),
            })
        }
        B::Left | B::Right => {
            let (s, n) = (view_req_str(args[0])?, view_req_i64(args[1])?);
            let chars: Vec<char> = s.chars().collect();
            let clen = chars.len() as i64;
            let cnt = if n >= 0 {
                n.min(clen)
            } else {
                clen.saturating_add(n).max(0)
            } as usize;
            let slice = if b == B::Left {
                &chars[..cnt]
            } else {
                &chars[chars.len() - cnt..]
            };
            ScalarValue::Utf8(slice.iter().collect())
        }
        B::LPad | B::RPad => {
            let (s, wi) = (view_req_str(args[0])?, view_req_i64(args[1])?);
            let pad = if args.len() == 3 {
                view_req_str(args[2])?
            } else {
                " "
            };
            let w = wi.clamp(0, (MAX_STRING_GROWTH_BYTES / 4) as i64) as usize;
            let chars: Vec<char> = s.chars().collect();
            ScalarValue::Utf8(if w <= chars.len() {
                chars[..w].iter().collect()
            } else if pad.is_empty() {
                String::from(s)
            } else {
                let pchars: Vec<char> = pad.chars().collect();
                let mut out = String::with_capacity(w);
                if b == B::RPad {
                    out.push_str(s);
                }
                for i in 0..(w - chars.len()) {
                    out.push(pchars[i % pchars.len()]);
                }
                if b == B::LPad {
                    out.push_str(s);
                }
                out
            })
        }
        B::Repeat => {
            let (s, n) = (view_req_str(args[0])?, view_req_i64(args[1])?);
            if n <= 0 || s.is_empty() {
                return Ok(Some(ScalarValue::Utf8(String::new())));
            }
            if (n as u64) > ((MAX_STRING_GROWTH_BYTES / s.len()) as u64) {
                return Err(ViewErr::Oom);
            }
            ScalarValue::Utf8(s.repeat(n as usize))
        }
        B::Like | B::ILike => ScalarValue::Bool(match_like(
            view_req_str(args[0])?,
            view_req_str(args[1])?,
            opt_escape_view(args)?,
            b == B::ILike,
        )),
        B::SimilarTo => ScalarValue::Bool(match_similar_to(
            view_req_str(args[0])?,
            view_req_str(args[1])?,
            opt_escape_view(args)?,
        )),
        B::Search => {
            let (hay, q) = (view_req_str(args[0])?, view_req_str(args[1])?);
            let (mut q_toks, mut hit, mut buf) = (Vec::new(), Vec::new(), String::new());
            tokenize_search_query(q, &mut buf, &mut q_toks);
            ScalarValue::Bool(match_search(hay, &q_toks, &mut hit, &mut buf))
        }
        B::RegexpMatches => {
            let (s, pat) = (view_req_str(args[0])?, view_req_str(args[1])?);
            let flags = args
                .get(2)
                .map(|&v| view_req_str(v))
                .transpose()?
                .unwrap_or("");
            let (vm, _) = compile_user_regex(pat, flags, false)
                .map_err(|_| ViewErr::Code(EvalErrorCode::InvalidCast))?;
            let mut cache = vm.create_cache();
            ScalarValue::Bool(vm.is_match(&mut cache, Input::new(s.as_bytes())))
        }
        B::RegexpReplace => {
            let (s, pat, repl) = (
                view_req_str(args[0])?,
                view_req_str(args[1])?,
                view_req_str(args[2])?,
            );
            let flags = args
                .get(3)
                .map(|&v| view_req_str(v))
                .transpose()?
                .unwrap_or("");
            let (vm, global) = compile_user_regex(pat, flags, true)
                .map_err(|_| ViewErr::Code(EvalErrorCode::InvalidCast))?;
            let mut cache = vm.create_cache();
            ScalarValue::Utf8(regexp_replace_one(&vm, &mut cache, s, repl, global)?)
        }
        B::RegexpExtract => {
            let (s, pat) = (view_req_str(args[0])?, view_req_str(args[1])?);
            let group = match args.get(2) {
                Some(&g) => {
                    let gi = view_req_i64(g)?;
                    usize::try_from(gi).map_err(|_| ViewErr::Code(EvalErrorCode::InvalidCast))?
                }
                None => 0,
            };
            let flags = args
                .get(3)
                .map(|&v| view_req_str(v))
                .transpose()?
                .unwrap_or("");
            let (vm, _) = compile_user_regex(pat, flags, false)
                .map_err(|_| ViewErr::Code(EvalErrorCode::InvalidCast))?;
            let mut cache = vm.create_cache();
            ScalarValue::Utf8(String::from(regexp_extract_one(&vm, &mut cache, s, group)?))
        }
        B::RegexpSplitToArray => {
            let (s, pat) = (view_req_str(args[0])?, view_req_str(args[1])?);
            let flags = args
                .get(2)
                .map(|&v| view_req_str(v))
                .transpose()?
                .unwrap_or("");
            let (vm, _) = compile_user_regex(pat, flags, false)
                .map_err(|_| ViewErr::Code(EvalErrorCode::InvalidCast))?;
            let mut cache = vm.create_cache();
            let mut out = Vec::new();
            regexp_split_into(&vm, &mut cache, s, |part| {
                out.push(ScalarValue::Utf8(String::from(part)));
                Ok(())
            })?;
            ScalarValue::List(out)
        }
        _ => return Ok(None),
    }))
}

pub(super) fn eval_len_mode(
    a: &[ColumnVector<'_>],
    c: &EvalContext<'_>,
    p: &mut ErrorPolicy<'_>,
    byte_len: bool,
) -> Result<ColumnVector<'static>, EngineError> {
    let as_bytes = byte_len || matches!(a[0].logical_type, LogicalType::Binary);
    if c.arg_errors.is_empty()
        && a[0].is_fast_all_valid()
        && let ColumnData::StringView { views, buffers } = &a[0].data
    {
        let bufs = buffers.as_slice();
        let out: Vec<i64> = if as_bytes {
            views.iter().map(|v| v.len() as i64).collect()
        } else {
            views
                .iter()
                .map(|v| utf8_char_len(v.as_bytes(bufs)) as i64)
                .collect()
        };
        return Ok(ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(out),
        ));
    }
    eval_view_flat_rows(a, c, p, LogicalType::Int64, ColumnData::FlatI64, |v| {
        if as_bytes {
            view_req_bytes(v[0]).map(|b| b.len() as i64)
        } else {
            str_len_view(v[0], false)
        }
    })
}

pub(super) fn eval_str_binary_pred(
    a: &[ColumnVector<'_>],
    c: &EvalContext<'_>,
    p: &mut ErrorPolicy<'_>,
    mut f: impl FnMut(&str, &str) -> bool,
) -> Result<ColumnVector<'static>, EngineError> {
    if c.arg_errors.is_empty()
        && a[0].is_fast_all_valid()
        && a[1].is_fast_all_valid()
        && let (
            ColumnData::StringView { views, buffers },
            ColumnData::Constant {
                value: ScalarValue::Utf8(needle),
                ..
            },
        ) = (&a[0].data, &a[1].data)
        && let Some(out) = views
            .iter()
            .map(|v| {
                core::str::from_utf8(v.as_bytes(buffers.as_slice()))
                    .ok()
                    .map(|s| u8::from(f(s, needle)))
            })
            .collect::<Option<Vec<u8>>>()
    {
        return Ok(ColumnVector::new(
            LogicalType::Bool,
            ColumnData::FlatBool(out),
        ));
    }
    eval_view_bool_rows(a, c, p, |v| Ok(f(view_req_str(v[0])?, view_req_str(v[1])?)))
}

pub(super) fn eval_string_split(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let len = ctx.row_count;
    let (mut offsets, mut views, mut owned, mut buffers, mut val_bm, mut abs_bm) = (
        Vec::with_capacity(len + 1),
        Vec::new(),
        Vec::new(),
        BufferBackingList::Empty,
        None,
        None,
    );
    let (d0, d1) = (args[0].decode(), args[1].decode());
    offsets.push(0u32);
    for row in 0..len {
        if check_args_valid(args, ctx, row, policy, &mut val_bm, &mut abs_bm)? {
            let (Some(s), Some(delim)) = (
                d0.row_view(row).and_then(view_str),
                d1.row_view(row).and_then(view_str),
            ) else {
                policy.record(row, EvalErrorCode::TypeMismatch)?;
                mark_null(&mut val_bm, len, row);
                offsets.push(views.len() as u32);
                continue;
            };
            if delim.is_empty() {
                for ch in s.chars() {
                    let mut tmp = [0u8; 4];
                    views.push(append_arena_view(
                        ch.encode_utf8(&mut tmp).as_bytes(),
                        &mut owned,
                        &mut buffers,
                        None,
                    )?);
                }
            } else {
                for part in s.split(delim) {
                    views.push(append_arena_view(
                        part.as_bytes(),
                        &mut owned,
                        &mut buffers,
                        None,
                    )?);
                }
            }
        }
        offsets.push(views.len() as u32);
    }
    flush_arena_chunk(&mut owned, &mut buffers, None)?;
    Ok(ColumnVector::with_validity_and_absent(
        LogicalType::List(Box::new(LogicalType::Utf8)),
        ColumnData::List {
            offsets,
            values: Box::new(ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: buffers.into_owned(),
                },
            )),
        },
        val_bm,
        abs_bm,
    ))
}

#[inline]
fn push_col_view_str(buf: &mut String, dec: DecodedSlice<'_>, col: &ColumnVector<'_>, row: usize) {
    match dec.row_view(row) {
        Some(v) => push_view_str(buf, v),
        None => push_view_str(buf, col.slice_row_typed_scalar(row).as_view()),
    }
}

pub(super) fn eval_concat_inner(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    mode: u8,
) -> Result<ColumnVector<'static>, EngineError> {
    let (with_sep, strict, len) = (mode == 1, mode == 2, ctx.row_count);
    let (mut views, mut owned, mut buffers, mut val_bm, mut abs_bm, mut buf) = (
        Vec::with_capacity(len),
        Vec::new(),
        BufferBackingList::Empty,
        None,
        None,
        String::new(),
    );
    let decs: Vec<DecodedSlice<'_>> = args.iter().map(ColumnVector::decode).collect();
    for row in 0..len {
        let (mut errored, mut sep) = (false, None);
        if strict {
            if !check_args_valid(args, ctx, row, policy, &mut val_bm, &mut abs_bm)? {
                views.push(StringView::EMPTY);
                continue;
            }
        } else if with_sep {
            if let Some(code) = ctx.arg_errors.first().and_then(|m| m.code_at(row)) {
                policy.record(row, code)?;
                errored = true;
            } else if row_state(&args[0], row) != RowState::Valid {
                errored = true;
            } else if let Some(s) = decs[0].row_view(row).and_then(view_str) {
                sep = Some(s);
            } else {
                policy.record(row, EvalErrorCode::TypeMismatch)?;
                errored = true;
            }
        }
        if !errored {
            buf.clear();
            let mut first = true;
            for (ai, col) in args.iter().enumerate().skip(usize::from(with_sep)) {
                if !strict {
                    if let Some(code) = ctx.arg_errors.get(ai).and_then(|m| m.code_at(row)) {
                        policy.record(row, code)?;
                        errored = true;
                        break;
                    }
                    if row_state(col, row) != RowState::Valid {
                        continue;
                    }
                }
                if let Some(sp) = sep
                    && !first
                {
                    buf.push_str(sp);
                }
                first = false;
                push_col_view_str(&mut buf, decs[ai], col, row);
            }
        }
        if errored {
            mark_null(&mut val_bm, len, row);
            views.push(StringView::EMPTY);
        } else {
            views.push(append_arena_view(
                buf.as_bytes(),
                &mut owned,
                &mut buffers,
                None,
            )?);
        }
    }
    flush_arena_chunk(&mut owned, &mut buffers, None)?;
    Ok(ColumnVector::with_validity_and_absent(
        LogicalType::Utf8,
        ColumnData::StringView {
            views,
            buffers: buffers.into_owned(),
        },
        val_bm,
        abs_bm,
    ))
}

#[inline]
fn match_like_slice<T: Copy + Eq>(
    text: &[T],
    pat: &[T],
    pct: T,
    under: T,
    esc: Option<T>,
    eq: impl Fn(T, T) -> bool,
) -> bool {
    let is_esc_pct = |pi: usize| esc.is_some_and(|e| eq(pct, e)) && pi + 1 < pat.len();
    let (mut ti, mut pi, mut star_pi, mut star_ti) = (0usize, 0usize, None, 0usize);
    while ti < text.len() {
        if pi < pat.len() {
            let p = pat[pi];
            if esc.is_some_and(|e| eq(p, e)) && pi + 1 < pat.len() {
                if eq(text[ti], pat[pi + 1]) {
                    ti += 1;
                    pi += 2;
                    continue;
                }
            } else if p == pct {
                while pi < pat.len() && pat[pi] == pct && !is_esc_pct(pi) {
                    pi += 1;
                }
                (star_pi, star_ti) = (Some(pi), ti);
                continue;
            } else if p == under || eq(text[ti], p) {
                ti += 1;
                pi += 1;
                continue;
            }
        }
        if let Some(sp) = star_pi {
            star_ti += 1;
            (ti, pi) = (star_ti, sp);
        } else {
            return false;
        }
    }
    while pi < pat.len() && pat[pi] == pct && !is_esc_pct(pi) {
        pi += 1;
    }
    pi == pat.len()
}

/// Linear O(n + m) SQL `LIKE` / `ILIKE` matcher supporting `%`, `_`, and optional `ESCAPE` char.
#[must_use]
pub(crate) fn match_like(
    text: &str,
    pattern: &str,
    escape: Option<char>,
    case_insensitive: bool,
) -> bool {
    if text.is_ascii() && pattern.is_ascii() && escape.is_none_or(|c| c.is_ascii()) {
        return match_like_slice(
            text.as_bytes(),
            pattern.as_bytes(),
            b'%',
            b'_',
            escape.map(|c| c as u8),
            |a, b| {
                if case_insensitive {
                    a.eq_ignore_ascii_case(&b)
                } else {
                    a == b
                }
            },
        );
    }
    let norm = |s: &str| -> Vec<char> {
        if case_insensitive {
            s.chars().flat_map(char::to_lowercase).collect()
        } else {
            s.chars().collect()
        }
    };
    let (t, p) = (norm(text), norm(pattern));
    let esc = escape.map(|c| {
        if case_insensitive {
            c.to_lowercase().next().unwrap_or(c)
        } else {
            c
        }
    });
    match_like_slice(&t, &p, '%', '_', esc, |a, b| a == b)
}

fn push_escaped(out: &mut String, c: char, specials: &str) {
    if specials.contains(c) {
        out.push('\\');
    }
    out.push(c);
}

const REGEX_LIT_SPECIALS: &str = r"\.+*?()|[]{}^$";
const REGEX_CC_SPECIALS: &str = r"\[]-^&~";

/// Translates a SQL `SIMILAR TO` pattern to an anchored `regex-automata` pattern.
fn similar_to_to_regex(pattern: &str, esc: Option<char>) -> Option<String> {
    let mut out = String::with_capacity(pattern.len() + 10);
    out.push_str(r"\A(?:");
    let mut chars = pattern.chars().peekable();
    let (mut depth, mut can_quant) = (0usize, false);
    while let Some(ch) = chars.next() {
        if esc == Some(ch) {
            push_escaped(&mut out, chars.next().unwrap_or(ch), REGEX_LIT_SPECIALS);
            can_quant = true;
            continue;
        }
        can_quant = match ch {
            '%' => {
                out.push_str("(?:.*)");
                true
            }
            '_' => {
                out.push('.');
                true
            }
            '(' => {
                if depth >= 32 {
                    return None;
                }
                depth += 1;
                out.push_str("(?:");
                false
            }
            ')' => {
                depth = depth.checked_sub(1)?;
                out.push(')');
                true
            }
            '|' => {
                out.push('|');
                false
            }
            '*' | '+' | '?' if can_quant => {
                out.push(ch);
                false
            }
            '[' => {
                let negated = chars.next_if_eq(&'^').is_some();
                let (mut body, mut closed, mut has_item) = (String::new(), false, false);
                while let Some(c) = chars.next() {
                    if c == ']' {
                        closed = true;
                        break;
                    }
                    let lo = if esc == Some(c) { chars.next()? } else { c };
                    if chars.peek() == Some(&'-') {
                        let mut look = chars.clone();
                        look.next();
                        if !matches!(look.peek(), None | Some(&']')) {
                            chars.next();
                            let c2 = chars.next()?;
                            let hi = if esc == Some(c2) { chars.next()? } else { c2 };
                            if lo <= hi {
                                push_escaped(&mut body, lo, REGEX_CC_SPECIALS);
                                body.push('-');
                                push_escaped(&mut body, hi, REGEX_CC_SPECIALS);
                                has_item = true;
                            }
                            continue;
                        }
                    }
                    push_escaped(&mut body, lo, REGEX_CC_SPECIALS);
                    has_item = true;
                }
                if !closed {
                    return None;
                }
                if has_item {
                    out.push('[');
                    if negated {
                        out.push('^');
                    }
                    out.push_str(&body);
                    out.push(']');
                } else {
                    out.push_str(if negated { "." } else { r"[^\s\S]" });
                }
                true
            }
            c => {
                push_escaped(&mut out, c, REGEX_LIT_SPECIALS);
                true
            }
        };
    }
    (depth == 0).then(|| {
        out.push_str(r")\z");
        out
    })
}

fn compile_similar_to(pattern: &str, esc: Option<char>) -> Option<PikeVM> {
    let re_src = similar_to_to_regex(pattern, esc)?;
    PikeVM::builder()
        .syntax(
            syntax::Config::new()
                .dot_matches_new_line(true)
                .nest_limit(32),
        )
        .thompson(thompson::Config::new().nfa_size_limit(Some(256 * 1024)))
        .build(&re_src)
        .ok()
}

/// SQL `SIMILAR TO` full-string linear-time matcher supporting `%`, `_`, `|`, `*`, `+`, `?`,
/// grouping `(...)`, character classes `[...]`, and optional `ESCAPE`.
#[must_use]
pub(crate) fn match_similar_to(text: &str, pattern: &str, escape: Option<char>) -> bool {
    let Some(vm) = compile_similar_to(pattern, escape) else {
        return false;
    };
    let mut cache = vm.create_cache();
    vm.is_match(
        &mut cache,
        Input::new(text.as_bytes()).anchored(Anchored::Yes),
    )
}

pub(super) fn eval_similar_to(
    a: &[ColumnVector<'_>],
    c: &EvalContext<'_>,
    p: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    fn const_utf8<'a>(col: &'a ColumnVector<'_>) -> Option<&'a str> {
        match &col.data {
            ColumnData::Constant {
                value: crate::model::columnar::ScalarValue::Utf8(s),
                ..
            } => Some(s.as_str()),
            _ => None,
        }
    }
    let const_esc = match a.get(2) {
        None => Some(None),
        Some(col) => const_utf8(col).map(|s| s.chars().next()),
    };
    if let (Some(pat), Some(esc)) = (const_utf8(&a[1]), const_esc) {
        let mut compiled = compile_similar_to(pat, esc).map(|vm| {
            let cache = vm.create_cache();
            (vm, cache)
        });
        return eval_view_bool_rows(a, c, p, |v| {
            let s = view_req_str(v[0])?;
            Ok(compiled.as_mut().is_some_and(|(vm, cache)| {
                vm.is_match(cache, Input::new(s.as_bytes()).anchored(Anchored::Yes))
            }))
        });
    }
    eval_view_bool_rows(a, c, p, |v| {
        Ok(match_similar_to(
            view_req_str(v[0])?,
            view_req_str(v[1])?,
            opt_escape_view(v)?,
        ))
    })
}

const MAX_SEARCH_TOKEN_BYTES: usize = 128;

fn for_each_search_token(s: &str, buf: &mut String, mut on_tok: impl FnMut(&str) -> bool) -> bool {
    buf.clear();
    for ch in s.chars() {
        if ch.is_alphanumeric() {
            buf.extend(ch.to_lowercase());
        } else if !buf.is_empty() {
            let stop = buf.len() <= MAX_SEARCH_TOKEN_BYTES && on_tok(buf.as_str());
            buf.clear();
            if stop {
                return true;
            }
        }
    }
    !buf.is_empty() && buf.len() <= MAX_SEARCH_TOKEN_BYTES && on_tok(buf.as_str())
}

fn match_search(hay: &str, q_toks: &[String], hit: &mut Vec<bool>, buf: &mut String) -> bool {
    if q_toks.is_empty() {
        return false;
    }
    hit.clear();
    hit.resize(q_toks.len(), false);
    let mut rem = q_toks.len();
    for_each_search_token(hay, buf, |t| {
        if let Ok(i) = q_toks.binary_search_by(|q| q.as_str().cmp(t))
            && !hit[i]
        {
            hit[i] = true;
            rem -= 1;
        }
        rem == 0
    })
}

fn tokenize_search_query(q: &str, buf: &mut String, out: &mut Vec<String>) {
    out.clear();
    for_each_search_token(q, buf, |t| {
        out.push(String::from(t));
        false
    });
    out.sort();
    out.dedup();
}

pub(super) fn eval_search(
    a: &[ColumnVector<'_>],
    c: &EvalContext<'_>,
    p: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let (mut q_toks, mut hit, mut buf) = (Vec::new(), Vec::new(), String::new());
    if let ColumnData::Constant {
        value: ScalarValue::Utf8(q),
        ..
    } = &a[1].data
    {
        tokenize_search_query(q, &mut buf, &mut q_toks);
        return eval_view_bool_rows(a, c, p, |v| {
            Ok(match_search(
                view_req_str(v[0])?,
                &q_toks,
                &mut hit,
                &mut buf,
            ))
        });
    }
    eval_view_bool_rows(a, c, p, |v| {
        let (hay, q) = (view_req_str(v[0])?, view_req_str(v[1])?);
        tokenize_search_query(q, &mut buf, &mut q_toks);
        Ok(match_search(hay, &q_toks, &mut hit, &mut buf))
    })
}

const MAX_REGEX_CACHE_ENTRIES: usize = 64;

fn parse_regex_flags(flags: &str, allow_g: bool) -> Result<(bool, bool, bool, bool), EngineError> {
    let (mut ci, mut dot_all, mut multi, mut global) = (false, false, false, false);
    for ch in flags.chars() {
        match ch {
            'i' => ci = true,
            'c' => ci = false,
            's' => dot_all = true,
            'm' => multi = true,
            'g' if allow_g => global = true,
            _ => {
                return Err(EngineError::InvalidPlan("invalid regular expression flag"));
            }
        }
    }
    Ok((ci, dot_all, multi, global))
}

fn compile_user_regex(
    pattern: &str,
    flags: &str,
    allow_g: bool,
) -> Result<(PikeVM, bool), EngineError> {
    let (ci, dot_all, multi, global) = parse_regex_flags(flags, allow_g)?;
    let vm = PikeVM::builder()
        .syntax(
            syntax::Config::new()
                .case_insensitive(ci)
                .dot_matches_new_line(dot_all)
                .multi_line(multi)
                .nest_limit(32),
        )
        .thompson(thompson::Config::new().nfa_size_limit(Some(256 * 1024)))
        .build(pattern)
        .map_err(|_| EngineError::InvalidPlan("invalid or too-complex regular expression"))?;
    Ok((vm, global))
}

struct BatchRegexCache {
    entries: alloc::collections::BTreeMap<(String, String), (PikeVM, bool)>,
    cache: Option<regex_automata::nfa::thompson::pikevm::Cache>,
}

impl BatchRegexCache {
    const fn new() -> Self {
        Self {
            entries: alloc::collections::BTreeMap::new(),
            cache: None,
        }
    }

    fn get_or_compile(
        &mut self,
        pattern: &str,
        flags: &str,
        allow_g: bool,
    ) -> Result<
        (
            PikeVM,
            bool,
            &mut regex_automata::nfa::thompson::pikevm::Cache,
        ),
        EngineError,
    > {
        let key = (String::from(pattern), String::from(flags));
        let compiled = if let Some(hit) = self.entries.get(&key) {
            hit.clone()
        } else {
            let c = compile_user_regex(pattern, flags, allow_g)?;
            if self.entries.len() < MAX_REGEX_CACHE_ENTRIES {
                self.entries.insert(key, c.clone());
            }
            c
        };
        let cache = match &mut self.cache {
            Some(c) => {
                c.reset(&compiled.0);
                c
            }
            slot @ None => slot.insert(compiled.0.create_cache()),
        };
        Ok((compiled.0, compiled.1, cache))
    }
}

fn push_bounded(out: &mut String, piece: &str, limit: usize) -> Result<(), ViewErr> {
    if out.len().saturating_add(piece.len()) > limit {
        return Err(ViewErr::Oom);
    }
    out.push_str(piece);
    Ok(())
}

fn push_replacement(
    out: &mut String,
    repl: &str,
    hay: &str,
    caps: &regex_automata::util::captures::Captures,
    limit: usize,
) -> Result<(), ViewErr> {
    let mut chars = repl.chars().peekable();
    let mut buf = [0u8; 4];
    while let Some(ch) = chars.next() {
        if (ch == '\\' || ch == '$')
            && let Some(&next) = chars.peek()
        {
            if next == ch {
                chars.next();
                push_bounded(out, ch.encode_utf8(&mut buf), limit)?;
                continue;
            }
            if next.is_ascii_digit() {
                chars.next();
                let mut g = (next as u8 - b'0') as usize;
                if let Some(&d2) = chars.peek()
                    && d2.is_ascii_digit()
                {
                    let cand = g * 10 + (d2 as u8 - b'0') as usize;
                    if cand < caps.group_len() {
                        chars.next();
                        g = cand;
                    }
                }
                if let Some(sp) = caps.get_group(g) {
                    push_bounded(out, &hay[sp.start..sp.end], limit)?;
                }
                continue;
            }
        }
        push_bounded(out, ch.encode_utf8(&mut buf), limit)?;
    }
    Ok(())
}

fn regexp_replace_one(
    vm: &PikeVM,
    cache: &mut regex_automata::nfa::thompson::pikevm::Cache,
    hay: &str,
    repl: &str,
    global: bool,
) -> Result<String, ViewErr> {
    let limit = MAX_STRING_GROWTH_BYTES.max(hay.len());
    let mut out = String::with_capacity(hay.len().min(limit));
    let mut caps = vm.create_captures();
    let mut pos = 0usize;
    while pos <= hay.len() {
        vm.captures(
            cache,
            Input::new(hay.as_bytes()).span(pos..hay.len()),
            &mut caps,
        );
        let Some(m) = caps.get_match() else {
            break;
        };
        push_bounded(&mut out, &hay[pos..m.start()], limit)?;
        push_replacement(&mut out, repl, hay, &caps, limit)?;
        if !global {
            pos = m.end();
            break;
        }
        if m.start() == m.end() {
            if m.end() >= hay.len() {
                pos = hay.len();
                break;
            }
            let ch = hay[m.end()..].chars().next().unwrap();
            let next_pos = m.end() + ch.len_utf8();
            push_bounded(&mut out, &hay[m.end()..next_pos], limit)?;
            pos = next_pos;
        } else {
            pos = m.end();
        }
    }
    push_bounded(&mut out, &hay[pos..], limit)?;
    Ok(out)
}

fn regexp_extract_one<'a>(
    vm: &PikeVM,
    cache: &mut regex_automata::nfa::thompson::pikevm::Cache,
    hay: &'a str,
    group: usize,
) -> Result<&'a str, EvalErrorCode> {
    if group >= vm.get_nfa().group_info().group_len(PatternID::ZERO) {
        return Err(EvalErrorCode::InvalidCast);
    }
    let mut caps = vm.create_captures();
    vm.captures(cache, Input::new(hay.as_bytes()), &mut caps);
    Ok(caps
        .get_group(group)
        .map_or("", |sp| &hay[sp.start..sp.end]))
}

fn regexp_split_into<'a>(
    vm: &PikeVM,
    cache: &mut regex_automata::nfa::thompson::pikevm::Cache,
    hay: &'a str,
    mut on_part: impl FnMut(&'a str) -> Result<(), ViewErr>,
) -> Result<(), ViewErr> {
    let mut last = 0usize;
    let mut search_from = 0usize;
    let mut last_was_nonempty_match = false;
    while search_from <= hay.len() {
        let Some(m) = vm.find(
            cache,
            Input::new(hay.as_bytes()).span(search_from..hay.len()),
        ) else {
            break;
        };
        if m.start() == m.end() {
            if m.end() >= hay.len() {
                break;
            }
            let ch = hay[m.end()..].chars().next().unwrap();
            let next_pos = m.end() + ch.len_utf8();
            if (m.start() == 0 && search_from == 0)
                || (last_was_nonempty_match && m.start() == last)
            {
                last_was_nonempty_match = false;
                search_from = next_pos;
                continue;
            }
            on_part(&hay[last..m.start()])?;
            last = m.end();
            search_from = next_pos;
            last_was_nonempty_match = false;
        } else {
            on_part(&hay[last..m.start()])?;
            last = m.end();
            search_from = m.end();
            last_was_nonempty_match = true;
        }
    }
    on_part(&hay[last..])
}

fn const_str_arg<'a>(
    args: &'a [ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    idx: usize,
) -> Option<&'a str> {
    let col = args.get(idx)?;
    if !col.is_fast_all_valid() || ctx.arg_errors.get(idx).is_some_and(|m| m.any_error()) {
        return None;
    }
    match &col.data {
        ColumnData::Constant {
            value: ScalarValue::Utf8(s),
            ..
        } => Some(s.as_str()),
        _ => None,
    }
}

pub(super) fn eval_regexp_matches(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let const_flags = if args.len() <= 2 {
        Some("")
    } else {
        const_str_arg(args, ctx, 2)
    };
    if let (Some(pat), Some(fl)) = (const_str_arg(args, ctx, 1), const_flags) {
        match compile_user_regex(pat, fl, false) {
            Ok((vm, _)) => {
                let mut cache = vm.create_cache();
                return eval_view_bool_rows(args, ctx, policy, |v| {
                    let s = view_req_str(v[0])?;
                    Ok(vm.is_match(&mut cache, Input::new(s.as_bytes())))
                });
            }
            Err(e) if matches!(policy, ErrorPolicy::FailFast) => return Err(e),
            Err(_) => {}
        }
    }
    let mut bcache = BatchRegexCache::new();
    let (mut val_bm, mut abs_bm) = (None, None);
    let mut out = Vec::with_capacity(ctx.row_count);
    let decs: Vec<_> = args.iter().map(ColumnVector::decode).collect();
    let mut row_views = Vec::with_capacity(args.len());
    for row in 0..ctx.row_count {
        if check_args_valid(args, ctx, row, policy, &mut val_bm, &mut abs_bm)? {
            row_views.clear();
            for d in &decs {
                row_views.push(d.row_view(row).unwrap_or(ValueView::Null));
            }
            let (Some(s), Some(pat)) = (
                view_str(unbox_view(row_views[0])),
                view_str(unbox_view(row_views[1])),
            ) else {
                policy.record(row, EvalErrorCode::TypeMismatch)?;
                mark_null(&mut val_bm, ctx.row_count, row);
                out.push(0);
                continue;
            };
            let fl = match row_views.get(2) {
                None => "",
                Some(&fv) => match view_str(unbox_view(fv)) {
                    Some(x) => x,
                    None => {
                        policy.record(row, EvalErrorCode::TypeMismatch)?;
                        mark_null(&mut val_bm, ctx.row_count, row);
                        out.push(0);
                        continue;
                    }
                },
            };
            let Ok((vm, _, cache)) = bcache.get_or_compile(pat, fl, false) else {
                policy.record(row, EvalErrorCode::InvalidCast)?;
                mark_null(&mut val_bm, ctx.row_count, row);
                out.push(0);
                continue;
            };
            out.push(u8::from(vm.is_match(cache, Input::new(s.as_bytes()))));
        } else {
            out.push(0);
        }
    }
    Ok(ColumnVector::with_validity_and_absent(
        LogicalType::Bool,
        ColumnData::FlatBool(out),
        val_bm,
        abs_bm,
    ))
}

pub(super) fn eval_regexp_replace(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let const_flags = if args.len() <= 3 {
        Some("")
    } else {
        const_str_arg(args, ctx, 3)
    };
    let mut fixed = if let (Some(pat), Some(fl)) = (const_str_arg(args, ctx, 1), const_flags) {
        match compile_user_regex(pat, fl, true) {
            Ok((vm, global)) => {
                let cache = vm.create_cache();
                Some((vm, cache, global))
            }
            Err(e) if matches!(policy, ErrorPolicy::FailFast) => return Err(e),
            Err(_) => None,
        }
    } else {
        None
    };
    let mut bcache = BatchRegexCache::new();
    let (mut views, mut owned, mut buffers, mut val_bm, mut abs_bm) = (
        Vec::with_capacity(ctx.row_count),
        Vec::new(),
        BufferBackingList::Empty,
        None,
        None,
    );
    let decs: Vec<_> = args.iter().map(ColumnVector::decode).collect();
    for row in 0..ctx.row_count {
        if check_args_valid(args, ctx, row, policy, &mut val_bm, &mut abs_bm)? {
            let (Some(s), Some(pat), Some(repl)) = (
                decs[0].row_view(row).and_then(|v| view_str(unbox_view(v))),
                decs[1].row_view(row).and_then(|v| view_str(unbox_view(v))),
                decs[2].row_view(row).and_then(|v| view_str(unbox_view(v))),
            ) else {
                policy.record(row, EvalErrorCode::TypeMismatch)?;
                mark_null(&mut val_bm, ctx.row_count, row);
                views.push(StringView::EMPTY);
                continue;
            };
            let replaced = if let Some((vm, cache, global)) = fixed.as_mut() {
                regexp_replace_one(vm, cache, s, repl, *global)
            } else {
                let fl = match decs.get(3) {
                    None => "",
                    Some(d) => match d.row_view(row).and_then(|v| view_str(unbox_view(v))) {
                        Some(x) => x,
                        None => {
                            policy.record(row, EvalErrorCode::TypeMismatch)?;
                            mark_null(&mut val_bm, ctx.row_count, row);
                            views.push(StringView::EMPTY);
                            continue;
                        }
                    },
                };
                let Ok((vm, global, cache)) = bcache.get_or_compile(pat, fl, true) else {
                    policy.record(row, EvalErrorCode::InvalidCast)?;
                    mark_null(&mut val_bm, ctx.row_count, row);
                    views.push(StringView::EMPTY);
                    continue;
                };
                regexp_replace_one(&vm, cache, s, repl, global)
            }
            .map_err(ViewErr::into_engine_error)?;
            views.push(append_arena_view(
                replaced.as_bytes(),
                &mut owned,
                &mut buffers,
                None,
            )?);
        } else {
            views.push(StringView::EMPTY);
        }
    }
    flush_arena_chunk(&mut owned, &mut buffers, None)?;
    Ok(ColumnVector::with_validity_and_absent(
        LogicalType::Utf8,
        ColumnData::StringView {
            views,
            buffers: buffers.into_owned(),
        },
        val_bm,
        abs_bm,
    ))
}

pub(super) fn eval_regexp_extract(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let const_flags = if args.len() <= 3 {
        Some("")
    } else {
        const_str_arg(args, ctx, 3)
    };
    let mut fixed = if let (Some(pat), Some(fl)) = (const_str_arg(args, ctx, 1), const_flags) {
        match compile_user_regex(pat, fl, false) {
            Ok((vm, _)) => {
                let cache = vm.create_cache();
                Some((vm, cache))
            }
            Err(e) if matches!(policy, ErrorPolicy::FailFast) => return Err(e),
            Err(_) => None,
        }
    } else {
        None
    };
    let mut bcache = BatchRegexCache::new();
    let (mut views, mut owned, mut buffers, mut val_bm, mut abs_bm) = (
        Vec::with_capacity(ctx.row_count),
        Vec::new(),
        BufferBackingList::Empty,
        None,
        None,
    );
    let decs: Vec<_> = args.iter().map(ColumnVector::decode).collect();
    for row in 0..ctx.row_count {
        if check_args_valid(args, ctx, row, policy, &mut val_bm, &mut abs_bm)? {
            let (Some(s), Some(pat)) = (
                decs[0].row_view(row).and_then(|v| view_str(unbox_view(v))),
                decs[1].row_view(row).and_then(|v| view_str(unbox_view(v))),
            ) else {
                policy.record(row, EvalErrorCode::TypeMismatch)?;
                mark_null(&mut val_bm, ctx.row_count, row);
                views.push(StringView::EMPTY);
                continue;
            };
            let group = match decs.get(2) {
                None => 0usize,
                Some(d) => match d
                    .row_view(row)
                    .and_then(|v| view_req_i64(unbox_view(v)).ok())
                {
                    Some(gi) => match usize::try_from(gi) {
                        Ok(g) => g,
                        Err(_) => {
                            policy.record(row, EvalErrorCode::InvalidCast)?;
                            mark_null(&mut val_bm, ctx.row_count, row);
                            views.push(StringView::EMPTY);
                            continue;
                        }
                    },
                    None => {
                        policy.record(row, EvalErrorCode::TypeMismatch)?;
                        mark_null(&mut val_bm, ctx.row_count, row);
                        views.push(StringView::EMPTY);
                        continue;
                    }
                },
            };
            let extracted = if let Some((vm, cache)) = fixed.as_mut() {
                match regexp_extract_one(vm, cache, s, group) {
                    Ok(slice) => slice,
                    Err(code) => {
                        policy.record(row, code)?;
                        mark_null(&mut val_bm, ctx.row_count, row);
                        views.push(StringView::EMPTY);
                        continue;
                    }
                }
            } else {
                let fl = match decs.get(3) {
                    None => "",
                    Some(d) => match d.row_view(row).and_then(|v| view_str(unbox_view(v))) {
                        Some(x) => x,
                        None => {
                            policy.record(row, EvalErrorCode::TypeMismatch)?;
                            mark_null(&mut val_bm, ctx.row_count, row);
                            views.push(StringView::EMPTY);
                            continue;
                        }
                    },
                };
                let Ok((vm, _, cache)) = bcache.get_or_compile(pat, fl, false) else {
                    policy.record(row, EvalErrorCode::InvalidCast)?;
                    mark_null(&mut val_bm, ctx.row_count, row);
                    views.push(StringView::EMPTY);
                    continue;
                };
                match regexp_extract_one(&vm, cache, s, group) {
                    Ok(slice) => {
                        views.push(append_arena_view(
                            slice.as_bytes(),
                            &mut owned,
                            &mut buffers,
                            None,
                        )?);
                    }
                    Err(code) => {
                        policy.record(row, code)?;
                        mark_null(&mut val_bm, ctx.row_count, row);
                        views.push(StringView::EMPTY);
                    }
                }
                continue;
            };
            views.push(append_arena_view(
                extracted.as_bytes(),
                &mut owned,
                &mut buffers,
                None,
            )?);
        } else {
            views.push(StringView::EMPTY);
        }
    }
    flush_arena_chunk(&mut owned, &mut buffers, None)?;
    Ok(ColumnVector::with_validity_and_absent(
        LogicalType::Utf8,
        ColumnData::StringView {
            views,
            buffers: buffers.into_owned(),
        },
        val_bm,
        abs_bm,
    ))
}

pub(super) fn eval_regexp_split_to_array(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let const_flags = if args.len() <= 2 {
        Some("")
    } else {
        const_str_arg(args, ctx, 2)
    };
    let mut fixed = if let (Some(pat), Some(fl)) = (const_str_arg(args, ctx, 1), const_flags) {
        match compile_user_regex(pat, fl, false) {
            Ok((vm, _)) => {
                let cache = vm.create_cache();
                Some((vm, cache))
            }
            Err(e) if matches!(policy, ErrorPolicy::FailFast) => return Err(e),
            Err(_) => None,
        }
    } else {
        None
    };
    let mut bcache = BatchRegexCache::new();
    let len = ctx.row_count;
    let (mut offsets, mut views, mut owned, mut buffers, mut val_bm, mut abs_bm) = (
        Vec::with_capacity(len + 1),
        Vec::new(),
        Vec::new(),
        BufferBackingList::Empty,
        None,
        None,
    );
    let decs: Vec<_> = args.iter().map(ColumnVector::decode).collect();
    offsets.push(0u32);
    for row in 0..len {
        if check_args_valid(args, ctx, row, policy, &mut val_bm, &mut abs_bm)? {
            let (Some(s), Some(pat)) = (
                decs[0].row_view(row).and_then(|v| view_str(unbox_view(v))),
                decs[1].row_view(row).and_then(|v| view_str(unbox_view(v))),
            ) else {
                policy.record(row, EvalErrorCode::TypeMismatch)?;
                mark_null(&mut val_bm, len, row);
                offsets.push(views.len() as u32);
                continue;
            };
            let mut push_err: Option<EngineError> = None;
            if let Some((vm, cache)) = fixed.as_mut() {
                let _ = regexp_split_into(vm, cache, s, |part| {
                    match append_arena_view(part.as_bytes(), &mut owned, &mut buffers, None) {
                        Ok(sv) => {
                            views.push(sv);
                            Ok(())
                        }
                        Err(e) => {
                            push_err = Some(e);
                            Err(ViewErr::Oom)
                        }
                    }
                });
            } else {
                let fl = match decs.get(2) {
                    None => "",
                    Some(d) => match d.row_view(row).and_then(|v| view_str(unbox_view(v))) {
                        Some(x) => x,
                        None => {
                            policy.record(row, EvalErrorCode::TypeMismatch)?;
                            mark_null(&mut val_bm, len, row);
                            offsets.push(views.len() as u32);
                            continue;
                        }
                    },
                };
                let Ok((vm, _, cache)) = bcache.get_or_compile(pat, fl, false) else {
                    policy.record(row, EvalErrorCode::InvalidCast)?;
                    mark_null(&mut val_bm, len, row);
                    offsets.push(views.len() as u32);
                    continue;
                };
                let _ = regexp_split_into(&vm, cache, s, |part| {
                    match append_arena_view(part.as_bytes(), &mut owned, &mut buffers, None) {
                        Ok(sv) => {
                            views.push(sv);
                            Ok(())
                        }
                        Err(e) => {
                            push_err = Some(e);
                            Err(ViewErr::Oom)
                        }
                    }
                });
            }
            if let Some(e) = push_err {
                return Err(e);
            }
        }
        offsets.push(views.len() as u32);
    }
    flush_arena_chunk(&mut owned, &mut buffers, None)?;
    Ok(ColumnVector::with_validity_and_absent(
        LogicalType::List(Box::new(LogicalType::Utf8)),
        ColumnData::List {
            offsets,
            values: Box::new(ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: buffers.into_owned(),
                },
            )),
        },
        val_bm,
        abs_bm,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::stdlib::dispatch_builtin;
    use crate::ir::EvalDialect;
    use crate::model::columnar::ScalarValue;

    fn row_str<'a>(col: &'a ColumnVector<'_>, row: usize) -> Option<&'a str> {
        view_str(col.row_view(row)?)
    }

    #[test]
    fn replace_growth_bomb_returns_oom_without_huge_alloc() {
        let a_big = "a".repeat(100_000);
        let b_big = "b".repeat(100_000);
        let args = [
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::Constant {
                    value: ScalarValue::Utf8(a_big),
                    len: 1,
                },
            ),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::Constant {
                    value: ScalarValue::Utf8(String::from("a")),
                    len: 1,
                },
            ),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::Constant {
                    value: ScalarValue::Utf8(b_big),
                    len: 1,
                },
            ),
        ];
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 1,
            arg_errors: &[],
            intervals: &[],
        };
        let mut pol = ErrorPolicy::FailFast;
        assert!(matches!(
            dispatch_builtin(BuiltinId::Replace, &args, &ctx, &mut pol),
            Err(EngineError::OutOfMemory)
        ));
    }

    #[test]
    fn match_like_escape_percent_trailing_wildcards() {
        for ci in [false, true] {
            assert!(!match_like("x", "x%%", Some('%'), ci));
            assert!(match_like("x%", "x%%", Some('%'), ci));
            assert!(match_like("x", "x%", Some('%'), ci));
            assert!(!match_like("x", "x%%%", Some('%'), ci));
            assert!(match_like("x%", "x%%%", Some('%'), ci));
            assert!(match_like("x%abc", "x%%%", Some('%'), ci));
            assert!(!match_like("é", "é%%", Some('%'), ci));
            assert!(match_like("é%", "é%%", Some('%'), ci));
            assert!(match_like("é", "é%", Some('%'), ci));
        }
    }

    #[test]
    fn string_builtins_large_i64_indices_and_repeat_cap() {
        let mk_str = |s: &str| {
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::Constant {
                    value: ScalarValue::Utf8(String::from(s)),
                    len: 1,
                },
            )
        };
        let mk_i64 = |v: i64| {
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::Constant {
                    value: ScalarValue::Int64(v),
                    len: 1,
                },
            )
        };
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 1,
            arg_errors: &[],
            intervals: &[],
        };
        let mut pol = ErrorPolicy::FailFast;

        let big = (1i64 << 32) + 1;
        assert!(matches!(
            dispatch_builtin(
                BuiltinId::Repeat,
                &[mk_str("a"), mk_i64(big)],
                &ctx,
                &mut pol
            ),
            Err(EngineError::OutOfMemory)
        ));

        let sub = dispatch_builtin(
            BuiltinId::Substr,
            &[mk_str("abc"), mk_i64(big), mk_i64(2)],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(row_str(&sub, 0), Some(""));

        let sub_take = dispatch_builtin(
            BuiltinId::Substr,
            &[mk_str("abc"), mk_i64(1), mk_i64(1i64 << 32)],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(row_str(&sub_take, 0), Some("abc"));

        let sp_pos = dispatch_builtin(
            BuiltinId::SplitPart,
            &[mk_str("a,b,c"), mk_str(","), mk_i64(big)],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(row_str(&sp_pos, 0), Some(""));

        let sp_neg = dispatch_builtin(
            BuiltinId::SplitPart,
            &[mk_str("a,b,c"), mk_str(","), mk_i64(-big)],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(row_str(&sp_neg, 0), Some(""));
    }

    #[test]
    fn eval_search_unicode_case_fold_and_null_propagation() {
        let docs = ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8(String::from("Rust-2026: Über fast engine")),
                ScalarValue::Utf8(String::from("rust only")),
                ScalarValue::Null,
            ],
        )
        .unwrap();
        let query = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8(String::from("RUST über 2026")),
                len: 3,
            },
        );
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 3,
            arg_errors: &[],
            intervals: &[],
        };
        let mut pol = ErrorPolicy::FailFast;
        let out = eval_search(&[docs.clone(), query], &ctx, &mut pol).unwrap();
        assert_eq!(out.slice_row_typed_scalar(0), ScalarValue::Bool(true));
        assert_eq!(out.slice_row_typed_scalar(1), ScalarValue::Bool(false));
        assert_eq!(out.slice_row_typed_scalar(2), ScalarValue::Null);

        let empty_q = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8(String::from("!!!")),
                len: 3,
            },
        );
        let out_empty = eval_search(&[docs, empty_q], &ctx, &mut pol).unwrap();
        assert_eq!(
            out_empty.slice_row_typed_scalar(0),
            ScalarValue::Bool(false)
        );
        assert_eq!(
            out_empty.slice_row_typed_scalar(1),
            ScalarValue::Bool(false)
        );
        assert_eq!(out_empty.slice_row_typed_scalar(2), ScalarValue::Null);
    }

    #[test]
    fn eval_regexp_nullable_const_and_dynamic_cache_reuse() {
        use crate::model::columnar::ValidityBitmap;

        let hay = ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8(String::from("a1-b2")),
                ScalarValue::Utf8(String::from("x,y")),
            ],
        )
        .unwrap();
        // Constant column with all-null validity bitmap carrying an invalid regex payload
        // must NOT fail eager compilation in `const_str_arg`.
        let null_const_pat = ColumnVector::with_validity(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8(String::from("[unclosed")),
                len: 2,
            },
            Some(ValidityBitmap::all_null(2)),
        );
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 2,
            arg_errors: &[],
            intervals: &[],
        };
        let mut pol = ErrorPolicy::FailFast;
        let m_null = eval_regexp_matches(&[hay.clone(), null_const_pat], &ctx, &mut pol).unwrap();
        assert_eq!(m_null.slice_row_typed_scalar(0), ScalarValue::Null);
        assert_eq!(m_null.slice_row_typed_scalar(1), ScalarValue::Null);

        // Dynamic patterns across rows reuse `BatchRegexCache`'s PikeVM Cache via `reset`.
        let dyn_pat = ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8(String::from("([a-z])([0-9])")),
                ScalarValue::Utf8(String::from(",*")),
            ],
        )
        .unwrap();
        let m_dyn = eval_regexp_matches(&[hay.clone(), dyn_pat.clone()], &ctx, &mut pol).unwrap();
        assert_eq!(m_dyn.slice_row_typed_scalar(0), ScalarValue::Bool(true));
        assert_eq!(m_dyn.slice_row_typed_scalar(1), ScalarValue::Bool(true));

        let sp_dyn = eval_regexp_split_to_array(&[hay, dyn_pat], &ctx, &mut pol).unwrap();
        assert_eq!(
            sp_dyn.slice_row_typed_scalar(1),
            ScalarValue::List(alloc::vec![
                ScalarValue::Utf8(String::from("x")),
                ScalarValue::Utf8(String::from("y")),
            ])
        );
    }

    #[test]
    fn eval_regexp_honors_arg_errors_and_capture_policy() {
        use crate::engine::filter::ErrorMask;

        let hay = ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8(String::from("abc")),
                ScalarValue::Utf8(String::from("def")),
            ],
        )
        .unwrap();
        let bad_pat = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8(String::from("[bad")),
                len: 2,
            },
        );
        // Upstream error on constant pattern arg row 0 must disable eager const compilation
        // and propagate row 0's upstream error code while capturing row 1's invalid regex.
        let mut pat_err = ErrorMask::new(2);
        pat_err.set_error(0, EvalErrorCode::DivisionByZero);
        let arg_errors = [ErrorMask::new(2), pat_err];
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 2,
            arg_errors: &arg_errors,
            intervals: &[],
        };
        let mut out_err = ErrorMask::new(2);
        let mut pol = ErrorPolicy::Capture(&mut out_err);
        let out = eval_regexp_matches(&[hay, bad_pat], &ctx, &mut pol).unwrap();
        assert_eq!(out.slice_row_typed_scalar(0), ScalarValue::Null);
        assert_eq!(out.slice_row_typed_scalar(1), ScalarValue::Null);
        assert_eq!(out_err.code_at(0), Some(EvalErrorCode::DivisionByZero));
        assert_eq!(out_err.code_at(1), Some(EvalErrorCode::InvalidCast));
    }
}
