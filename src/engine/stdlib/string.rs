//! UTF-8 string manipulation and pattern matching (`LIKE`, `ILIKE`, `SIMILAR TO`) kernels.

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;

use crate::engine::auto::regex::{CompiledRegex, RegexCache, RegexOptions, RegexScratch};

use crate::ir::{BuiltinId, EvalDialect};
use crate::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, DecodedSlice, LogicalType, ScalarValue, StringView,
};
use crate::model::value_view::ValueView;

use super::{
    EvalContext, NON_SCALAR_VIEW, RowState, ViewErr, check_args_valid, const_utf8_arg,
    eval_view_bool_rows, eval_view_flat_rows, eval_view_utf8_rows, mark_null, push_view_str,
    row_state, unbox_view, view_req_bytes, view_req_i64, view_req_str, view_str,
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

/// Returns `true` when `c` extends the preceding Unicode grapheme cluster (UAX #29 `Extend` /
/// `SpacingMark` / Emoji Modifiers / Variation Selectors / Tag characters).
#[inline]
const fn is_grapheme_extend(c: char) -> bool {
    let u = c as u32;
    matches!(
        u,
        0x0300..=0x036F   // Combining Diacritical Marks
        | 0x0483..=0x0489 // Cyrillic combining
        | 0x0591..=0x05BD | 0x05BF | 0x05C1..=0x05C2 | 0x05C4..=0x05C5 | 0x05C7 // Hebrew
        | 0x0610..=0x061A | 0x064B..=0x065F | 0x0670 | 0x06D6..=0x06DC | 0x06DF..=0x06E4 | 0x06E7..=0x06E8 | 0x06EA..=0x06ED // Arabic
        | 0x0711 | 0x0730..=0x074A | 0x07A6..=0x07B0 | 0x07EB..=0x07F3 | 0x07FD
        | 0x0900..=0x0903 | 0x093A..=0x094F | 0x0951..=0x0957 | 0x0962..=0x0963 // Devanagari
        | 0x0981..=0x0983 | 0x09BC | 0x09BE..=0x09C4 | 0x09C7..=0x09C8 | 0x09CB..=0x09CD | 0x09D7 | 0x09E2..=0x09E3
        | 0x0E31 | 0x0E34..=0x0E3A | 0x0E47..=0x0E4E // Thai
        | 0x1AB0..=0x1AFF // Combining Diacritical Marks Extended
        | 0x1DC0..=0x1DFF // Combining Diacritical Marks Supplement
        | 0x200C          // ZWNJ
        | 0x20D0..=0x20FF // Combining Diacritical Marks for Symbols (incl. U+20E3 keycap)
        | 0xFE00..=0xFE0F // Variation Selectors
        | 0xFE20..=0xFE2F // Combining Half Marks
        | 0xFF9E..=0xFF9F // Halfwidth voiced sound marks
        | 0x1F3FB..=0x1F3FF // Emoji Fitzpatrick skin-tone modifiers
        | 0xE0020..=0xE007F // Tag characters (subdivision flags)
        | 0xE0100..=0xE01EF // Variation Selectors Supplement
    )
}

#[inline]
const fn is_regional_indicator(c: char) -> bool {
    matches!(c as u32, 0x1F1E6..=0x1F1FF)
}

#[inline]
const fn is_hangul_l(c: char) -> bool {
    matches!(c as u32, 0x1100..=0x115F | 0xA960..=0xA97C)
}

#[inline]
const fn is_hangul_v(c: char) -> bool {
    matches!(c as u32, 0x1160..=0x11A7 | 0xD7B0..=0xD7C6)
}

#[inline]
const fn is_hangul_t(c: char) -> bool {
    matches!(c as u32, 0x11A8..=0x11FF | 0xD7CB..=0xD7FB)
}

#[inline]
#[allow(clippy::manual_is_multiple_of)]
const fn is_hangul_lv(c: char) -> bool {
    let u = c as u32;
    u >= 0xAC00 && u <= 0xD7A3 && (u - 0xAC00) % 28 == 0
}

#[inline]
#[allow(clippy::manual_is_multiple_of)]
const fn is_hangul_lvt(c: char) -> bool {
    let u = c as u32;
    u >= 0xAC00 && u <= 0xD7A3 && (u - 0xAC00) % 28 != 0
}

/// Counts UAX #29 extended grapheme clusters in a UTF-8 byte slice.
pub(crate) fn utf8_grapheme_len(b: &[u8]) -> usize {
    if b.is_ascii() {
        let mut count = b.len();
        for w in b.windows(2) {
            if w == b"\r\n" {
                count -= 1;
            }
        }
        return count;
    }
    let Ok(s) = core::str::from_utf8(b) else {
        return b.len();
    };
    let mut count = 0usize;
    let mut prev: Option<char> = None;
    let mut ri_odd = false;
    for c in s.chars() {
        let join = match prev {
            None => false,
            Some('\r') if c == '\n' => true,
            Some('\r' | '\n') => false,
            _ if c == '\r' || c == '\n' => false,
            Some('\u{200D}') => true, // ZWJ joins following emoji/character (GB11)
            Some(_) if c == '\u{200D}' || is_grapheme_extend(c) => true, // GB9 / GB9a
            Some(_) if is_regional_indicator(c) && ri_odd => true, // GB12 / GB13
            Some(p)
                if is_hangul_l(p)
                    && (is_hangul_l(c)
                        || is_hangul_v(c)
                        || is_hangul_lv(c)
                        || is_hangul_lvt(c)) =>
            {
                true
            }
            Some(p)
                if (is_hangul_lv(p) || is_hangul_v(p)) && (is_hangul_v(c) || is_hangul_t(c)) =>
            {
                true
            }
            Some(p) if (is_hangul_lvt(p) || is_hangul_t(p)) && is_hangul_t(c) => true,
            _ => false,
        };
        if !join {
            count += 1;
            ri_odd = is_regional_indicator(c);
        } else if is_regional_indicator(c) {
            ri_odd = false;
        }
        prev = Some(c);
    }
    count
}

#[inline]
fn str_len_view(v: ValueView<'_>, byte_len: bool) -> Result<i64, EvalErrorCode> {
    match unbox_view(v) {
        ValueView::Utf8(b) => Ok(if byte_len { b.len() } else { utf8_char_len(b) } as i64),
        ValueView::Binary(b) => Ok(b.len() as i64),
        ValueView::List(xs) if !byte_len => Ok(xs.len() as i64),
        ValueView::Variant(b) if !byte_len => {
            if let Some((meta, val)) = crate::model::columnar::decode_variant_framed(b)
                && let Some(crate::model::columnar::VariantRef::Array(a)) =
                    crate::model::columnar::VariantRef::decode(meta, val)
            {
                Ok(a.len() as i64)
            } else {
                Err(EvalErrorCode::TypeMismatch)
            }
        }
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
        B::GraphemeLen => match unbox_view(args[0]) {
            ValueView::Utf8(b) => ScalarValue::Int64(utf8_grapheme_len(b) as i64),
            _ => return Err(ViewErr::Code(EvalErrorCode::TypeMismatch)),
        },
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
                let adj = if dialect.config().index_base == 1 && signed_start < 0 {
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
        B::RegexpMatches | B::RegexpReplace | B::RegexpExtract | B::RegexpSplitToArray => {
            let s = view_req_str(args[0])?;
            let (repl, group, flags_idx, allow_g) = match b {
                B::RegexpReplace => (Some(view_req_str(args[2])?), 0, 3, true),
                B::RegexpExtract => {
                    let g = match args.get(2) {
                        Some(&g) => usize::try_from(view_req_i64(g)?)
                            .map_err(|_| ViewErr::Code(EvalErrorCode::InvalidCast))?,
                        None => 0,
                    };
                    (None, g, 3, false)
                }
                _ => (None, 0, 2, false),
            };
            let pat = view_req_str(args[1])?;
            let flags = args
                .get(flags_idx)
                .map(|&v| view_req_str(v))
                .transpose()?
                .unwrap_or("");
            let (opts, global) = regex_options(flags, allow_g)
                .map_err(|_| ViewErr::Code(EvalErrorCode::InvalidCast))?;
            let re = CompiledRegex::compile(pat, &opts)
                .map_err(|_| ViewErr::Code(EvalErrorCode::InvalidCast))?;
            let mut sc = re.new_scratch();
            let mut caps = Vec::new();
            match b {
                B::RegexpMatches => ScalarValue::Bool(re.is_match(s.as_bytes(), &mut sc)),
                B::RegexpReplace => ScalarValue::Utf8(regexp_replace_one(
                    &re,
                    &mut sc,
                    &mut caps,
                    s,
                    repl.unwrap(),
                    global,
                )?),
                B::RegexpExtract => ScalarValue::Utf8(String::from(regexp_extract_one(
                    &re, &mut sc, &mut caps, s, group,
                )?)),
                B::RegexpSplitToArray => {
                    let mut out = Vec::new();
                    regexp_split_into(&re, &mut sc, s, |part| {
                        out.push(ScalarValue::Utf8(String::from(part)));
                        Ok(())
                    })?;
                    ScalarValue::List(out)
                }
                _ => unreachable!(),
            }
        }
        _ => return Ok(None),
    }))
}

pub(super) fn eval_grapheme_len(
    a: &[ColumnVector<'_>],
    c: &EvalContext<'_>,
    p: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    if c.arg_errors.is_empty()
        && a[0].is_fast_all_valid()
        && let ColumnData::StringView { views, buffers } = &a[0].data
    {
        let bufs = buffers.as_slice();
        let out: Vec<i64> = views
            .iter()
            .map(|v| utf8_grapheme_len(v.as_bytes(bufs)) as i64)
            .collect();
        return Ok(ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(out),
        ));
    }
    eval_view_flat_rows(
        a,
        c,
        p,
        LogicalType::Int64,
        ColumnData::FlatI64,
        |v| match unbox_view(v[0]) {
            ValueView::Utf8(b) => Ok(utf8_grapheme_len(b) as i64),
            _ => Err(EvalErrorCode::TypeMismatch),
        },
    )
}

pub(super) fn eval_len_mode(
    a: &[ColumnVector<'_>],
    c: &EvalContext<'_>,
    p: &mut ErrorPolicy<'_>,
    byte_len: bool,
) -> Result<ColumnVector<'static>, EngineError> {
    if !byte_len && matches!(a[0].logical_type.unwrap_dict(), LogicalType::List(_)) {
        let len = c.row_count;
        let mut out = Vec::with_capacity(len);
        let (mut val_bm, mut abs_bm) = (None, None);
        for row in 0..len {
            if !check_args_valid(a, c, row, p, &mut val_bm, &mut abs_bm)? {
                out.push(0);
                continue;
            }
            match a[0].slice_row_scalar(row) {
                ScalarValue::List(xs) => out.push(xs.len() as i64),
                ScalarValue::Null => {
                    mark_null(&mut val_bm, len, row);
                    out.push(0);
                }
                _ => {
                    p.record(row, EvalErrorCode::TypeMismatch)?;
                    mark_null(&mut val_bm, len, row);
                    out.push(0);
                }
            }
        }
        return Ok(ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(out),
            val_bm,
            abs_bm,
        ));
    }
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

fn build_utf8_list_col(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    mut emit_row: impl FnMut(usize, &mut dyn FnMut(&str) -> Result<(), ViewErr>) -> Result<(), ViewErr>,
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
    offsets.push(0u32);
    for row in 0..len {
        if check_args_valid(args, ctx, row, policy, &mut val_bm, &mut abs_bm)? {
            let mut push_err: Option<EngineError> = None;
            let mut push = |part: &str| match append_arena_view(
                part.as_bytes(),
                &mut owned,
                &mut buffers,
                None,
            ) {
                Ok(sv) => {
                    views.push(sv);
                    Ok(())
                }
                Err(e) => {
                    push_err = Some(e);
                    Err(ViewErr::Oom)
                }
            };
            let res = emit_row(row, &mut push);
            if let Some(e) = push_err {
                return Err(e);
            }
            if let Err(err) = res {
                match err {
                    ViewErr::Code(code) => {
                        policy.record(row, code)?;
                        mark_null(&mut val_bm, len, row);
                    }
                    ViewErr::Oom => return Err(EngineError::OutOfMemory),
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

pub(super) fn eval_string_split(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let (d0, d1) = (args[0].decode(), args[1].decode());
    build_utf8_list_col(args, ctx, policy, |row, push| {
        let (Some(s), Some(delim)) = (
            d0.row_view(row).and_then(view_str),
            d1.row_view(row).and_then(view_str),
        ) else {
            return Err(EvalErrorCode::TypeMismatch.into());
        };
        if delim.is_empty() {
            for ch in s.chars() {
                let mut tmp = [0u8; 4];
                push(ch.encode_utf8(&mut tmp))?;
            }
        } else {
            for part in s.split(delim) {
                push(part)?;
            }
        }
        Ok(())
    })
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
fn match_like(text: &str, pattern: &str, escape: Option<char>, case_insensitive: bool) -> bool {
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

fn compile_similar_to(pattern: &str, esc: Option<char>) -> Option<CompiledRegex> {
    let re_src = similar_to_to_regex(pattern, esc)?;
    let opts = RegexOptions {
        unicode: true,
        dot_matches_new_line: true,
        nfa_size_limit: 256 * 1024,
        nest_limit: 32,
        ..RegexOptions::default()
    };
    CompiledRegex::compile_match_only(&re_src, &opts).ok()
}

/// SQL `SIMILAR TO` full-string linear-time matcher supporting `%`, `_`, `|`, `*`, `+`, `?`,
/// grouping `(...)`, character classes `[...]`, and optional `ESCAPE`.
#[must_use]
fn match_similar_to(text: &str, pattern: &str, escape: Option<char>) -> bool {
    let Some(re) = compile_similar_to(pattern, escape) else {
        return false;
    };
    let mut sc = re.new_scratch();
    re.is_match(text.as_bytes(), &mut sc)
}

pub(super) fn eval_similar_to(
    a: &[ColumnVector<'_>],
    c: &EvalContext<'_>,
    p: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let const_esc = if a.len() <= 2 {
        Some(None)
    } else {
        const_utf8_arg(a, c, 2).map(|s| s.chars().next())
    };
    if let (Some(pat), Some(esc)) = (const_utf8_arg(a, c, 1), const_esc) {
        let mut compiled = compile_similar_to(pat, esc).map(|re| {
            let sc = re.new_scratch();
            (re, sc)
        });
        return eval_view_bool_rows(a, c, p, |v| {
            let s = view_req_str(v[0])?;
            Ok(compiled
                .as_mut()
                .is_some_and(|(re, sc)| re.is_match(s.as_bytes(), sc)))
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
    if let Some(q) = const_utf8_arg(a, c, 1) {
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

fn regex_options(flags: &str, allow_g: bool) -> Result<(RegexOptions, bool), EngineError> {
    let (case_insensitive, dot_matches_new_line, multi_line, global) =
        parse_regex_flags(flags, allow_g)?;
    Ok((
        RegexOptions {
            unicode: true,
            case_insensitive,
            dot_matches_new_line,
            multi_line,
            nfa_size_limit: 256 * 1024,
            nest_limit: 32,
            ..RegexOptions::default()
        },
        global,
    ))
}

fn push_bounded(out: &mut String, piece: &str, limit: usize) -> Result<(), ViewErr> {
    if out.len().saturating_add(piece.len()) > limit {
        return Err(ViewErr::Oom);
    }
    out.push_str(piece);
    Ok(())
}

fn regexp_replace_one(
    re: &CompiledRegex,
    sc: &mut RegexScratch,
    caps: &mut Vec<Option<(usize, usize)>>,
    hay: &str,
    repl: &str,
    global: bool,
) -> Result<String, ViewErr> {
    let limit = MAX_STRING_GROWTH_BYTES.max(hay.len());
    let mut out = String::with_capacity(hay.len().min(limit));
    let mut pos = 0usize;
    while pos <= hay.len() {
        if !re.captures_at(hay.as_bytes(), pos, false, sc, caps) {
            break;
        }
        let Some((ms, me)) = caps.first().copied().flatten() else {
            break;
        };
        push_bounded(&mut out, &hay[pos..ms], limit)?;
        crate::engine::auto::regex::expand_replacement_template(
            repl,
            true,
            false,
            caps.len(),
            |g| caps.get(g).copied().flatten().map(|(s, e)| &hay[s..e]),
            |_| None,
            |piece| push_bounded(&mut out, piece, limit),
        )?;
        let (last, next_pos) =
            crate::engine::auto::regex::step_after_replace_match(hay, ms, me, global, |piece| {
                push_bounded(&mut out, piece, limit)
            })?;
        pos = last;
        if next_pos.is_none() {
            break;
        }
    }
    push_bounded(&mut out, &hay[pos..], limit)?;
    Ok(out)
}

fn regexp_extract_one<'a>(
    re: &CompiledRegex,
    sc: &mut RegexScratch,
    caps: &mut Vec<Option<(usize, usize)>>,
    hay: &'a str,
    group: usize,
) -> Result<&'a str, EvalErrorCode> {
    if group >= re.group_len() {
        return Err(EvalErrorCode::InvalidCast);
    }
    if !re.captures_at(hay.as_bytes(), 0, false, sc, caps) {
        return Ok("");
    }
    Ok(caps
        .get(group)
        .copied()
        .flatten()
        .map_or("", |(s, e)| &hay[s..e]))
}

fn regexp_split_into<'a>(
    re: &CompiledRegex,
    sc: &mut RegexScratch,
    hay: &'a str,
    mut on_part: impl FnMut(&'a str) -> Result<(), ViewErr>,
) -> Result<(), ViewErr> {
    let mut last = 0usize;
    let mut search_from = 0usize;
    let mut last_was_nonempty_match = false;
    while search_from <= hay.len() {
        let Some((ms, me)) = re.find_at(hay.as_bytes(), search_from, sc) else {
            break;
        };
        if ms == me {
            if me >= hay.len() {
                break;
            }
            let ch = hay[me..].chars().next().unwrap();
            let next_pos = me + ch.len_utf8();
            if (ms == 0 && search_from == 0) || (last_was_nonempty_match && ms == last) {
                last_was_nonempty_match = false;
                search_from = next_pos;
                continue;
            }
            on_part(&hay[last..ms])?;
            last = me;
            search_from = next_pos;
            last_was_nonempty_match = false;
        } else {
            on_part(&hay[last..ms])?;
            last = me;
            search_from = me;
            last_was_nonempty_match = true;
        }
    }
    on_part(&hay[last..])
}

#[allow(clippy::large_enum_variant)]
enum RowRegex {
    Fixed(CompiledRegex, RegexScratch, bool),
    Dynamic(RegexCache, RegexScratch),
}

impl RowRegex {
    fn prepare(
        args: &[ColumnVector<'_>],
        ctx: &EvalContext<'_>,
        policy: &ErrorPolicy<'_>,
        flags_idx: usize,
        allow_g: bool,
    ) -> Result<Self, EngineError> {
        let const_flags = if args.len() <= flags_idx {
            Some("")
        } else {
            const_utf8_arg(args, ctx, flags_idx)
        };
        if let (Some(pat), Some(fl)) = (const_utf8_arg(args, ctx, 1), const_flags) {
            match regex_options(fl, allow_g).and_then(|(opts, global)| {
                CompiledRegex::compile(pat, &opts)
                    .map(|re| (re, global))
                    .map_err(|_| {
                        EngineError::InvalidPlan("invalid or too-complex regular expression")
                    })
            }) {
                Ok((re, global)) => {
                    let sc = re.new_scratch();
                    return Ok(Self::Fixed(re, sc, global));
                }
                Err(e) if matches!(policy, ErrorPolicy::FailFast) => return Err(e),
                Err(_) => {}
            }
        }
        Ok(Self::Dynamic(
            RegexCache::new(MAX_REGEX_CACHE_ENTRIES),
            RegexScratch::new(),
        ))
    }

    #[inline]
    fn resolve<R>(
        &mut self,
        pat_arg: ValueView<'_>,
        flags_arg: Option<ValueView<'_>>,
        allow_g: bool,
        f: impl FnOnce(&CompiledRegex, &mut RegexScratch, bool) -> R,
    ) -> Result<R, EvalErrorCode> {
        match self {
            Self::Fixed(re, sc, global) => Ok(f(re, sc, *global)),
            Self::Dynamic(cache, sc) => {
                let pat = view_req_str(pat_arg)?;
                let fl = flags_arg.map(view_req_str).transpose()?.unwrap_or("");
                let (opts, global) =
                    regex_options(fl, allow_g).map_err(|_| EvalErrorCode::InvalidCast)?;
                let re = cache
                    .get_or_compile(pat, &opts)
                    .map_err(|_| EvalErrorCode::InvalidCast)?;
                Ok(f(&re, sc, global))
            }
        }
    }
}

pub(super) fn eval_regexp_matches(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let mut re = RowRegex::prepare(args, ctx, policy, 2, false)?;
    eval_view_bool_rows(args, ctx, policy, |v| {
        let s = view_req_str(v[0])?;
        re.resolve(v[1], v.get(2).copied(), false, |re, sc, _| {
            re.is_match(s.as_bytes(), sc)
        })
    })
}

pub(super) fn eval_regexp_replace(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let mut re = RowRegex::prepare(args, ctx, policy, 3, true)?;
    let mut caps = Vec::new();
    eval_view_utf8_rows(args, ctx, policy, |v| {
        let (s, repl) = (view_req_str(v[0])?, view_req_str(v[2])?);
        re.resolve(v[1], v.get(3).copied(), true, |re, sc, global| {
            regexp_replace_one(re, sc, &mut caps, s, repl, global)
        })?
    })
}

pub(super) fn eval_regexp_extract(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let mut re = RowRegex::prepare(args, ctx, policy, 3, false)?;
    let mut caps = Vec::new();
    eval_view_utf8_rows(args, ctx, policy, |v| {
        let s = view_req_str(v[0])?;
        let group = match v.get(2) {
            None => 0usize,
            Some(&g) => {
                usize::try_from(view_req_i64(g)?).map_err(|_| EvalErrorCode::InvalidCast)?
            }
        };
        Ok(re.resolve(v[1], v.get(3).copied(), false, |re, sc, _| {
            regexp_extract_one(re, sc, &mut caps, s, group)
        })??)
    })
}

pub(super) fn eval_regexp_split_to_array(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let mut re = RowRegex::prepare(args, ctx, policy, 2, false)?;
    let decs: Vec<_> = args.iter().map(ColumnVector::decode).collect();
    build_utf8_list_col(args, ctx, policy, |row, mut push| {
        let s = view_req_str(decs[0].row_view(row).unwrap_or(NON_SCALAR_VIEW))?;
        let pat = decs[1].row_view(row).unwrap_or(NON_SCALAR_VIEW);
        let fl = decs
            .get(2)
            .map(|d| d.row_view(row).unwrap_or(NON_SCALAR_VIEW));
        re.resolve(pat, fl, false, |re, sc, _| {
            regexp_split_into(re, sc, s, &mut push)
        })?
    })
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

    fn const_str(s: impl Into<String>, len: usize) -> ColumnVector<'static> {
        ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8(s.into()),
                len,
            },
        )
    }

    fn const_i64(v: i64, len: usize) -> ColumnVector<'static> {
        ColumnVector::new(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(v),
                len,
            },
        )
    }

    fn utf8_col(vals: &[Option<&str>]) -> ColumnVector<'static> {
        let scalars: Vec<ScalarValue> = vals
            .iter()
            .map(|o| match o {
                Some(s) => ScalarValue::Utf8(String::from(*s)),
                None => ScalarValue::Null,
            })
            .collect();
        ColumnVector::try_from_scalars(LogicalType::Utf8, &scalars).unwrap()
    }

    fn sql_ctx(row_count: usize) -> EvalContext<'static> {
        EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count,
            arg_errors: &[],
            intervals: &[],
        }
    }

    #[test]
    fn replace_growth_bomb_returns_oom_without_huge_alloc() {
        let args = [
            const_str("a".repeat(100_000), 1),
            const_str("a", 1),
            const_str("b".repeat(100_000), 1),
        ];
        let mut pol = ErrorPolicy::FailFast;
        assert!(matches!(
            dispatch_builtin(BuiltinId::Replace, &args, &sql_ctx(1), &mut pol),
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
        let ctx = sql_ctx(1);
        let mut pol = ErrorPolicy::FailFast;

        let big = (1i64 << 32) + 1;
        assert!(matches!(
            dispatch_builtin(
                BuiltinId::Repeat,
                &[const_str("a", 1), const_i64(big, 1)],
                &ctx,
                &mut pol
            ),
            Err(EngineError::OutOfMemory)
        ));

        let sub = dispatch_builtin(
            BuiltinId::Substr,
            &[const_str("abc", 1), const_i64(big, 1), const_i64(2, 1)],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(row_str(&sub, 0), Some(""));

        let sub_take = dispatch_builtin(
            BuiltinId::Substr,
            &[
                const_str("abc", 1),
                const_i64(1, 1),
                const_i64(1i64 << 32, 1),
            ],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(row_str(&sub_take, 0), Some("abc"));

        let sp_pos = dispatch_builtin(
            BuiltinId::SplitPart,
            &[const_str("a,b,c", 1), const_str(",", 1), const_i64(big, 1)],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(row_str(&sp_pos, 0), Some(""));

        let sp_neg = dispatch_builtin(
            BuiltinId::SplitPart,
            &[const_str("a,b,c", 1), const_str(",", 1), const_i64(-big, 1)],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(row_str(&sp_neg, 0), Some(""));
    }

    #[test]
    fn eval_search_unicode_case_fold_and_null_propagation() {
        let docs = utf8_col(&[Some("Rust-2026: Über fast engine"), Some("rust only"), None]);
        let ctx = sql_ctx(3);
        let mut pol = ErrorPolicy::FailFast;
        let out = eval_search(
            &[docs.clone(), const_str("RUST über 2026", 3)],
            &ctx,
            &mut pol,
        )
        .unwrap();
        assert_eq!(out.slice_row_typed_scalar(0), ScalarValue::Bool(true));
        assert_eq!(out.slice_row_typed_scalar(1), ScalarValue::Bool(false));
        assert_eq!(out.slice_row_typed_scalar(2), ScalarValue::Null);

        let out_empty = eval_search(&[docs, const_str("!!!", 3)], &ctx, &mut pol).unwrap();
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

        let hay = utf8_col(&[Some("a1-b2"), Some("x,y")]);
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
        let ctx = sql_ctx(2);
        let mut pol = ErrorPolicy::FailFast;
        let m_null = eval_regexp_matches(&[hay.clone(), null_const_pat], &ctx, &mut pol).unwrap();
        assert_eq!(m_null.slice_row_typed_scalar(0), ScalarValue::Null);
        assert_eq!(m_null.slice_row_typed_scalar(1), ScalarValue::Null);

        // Dynamic patterns across rows reuse `BatchRegexCache`'s PikeVM Cache via `reset`.
        let dyn_pat = utf8_col(&[Some("([a-z])([0-9])"), Some(",*")]);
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

        let hay = utf8_col(&[Some("abc"), Some("def")]);
        let bad_pat = const_str("[bad", 2);
        // Upstream error on constant pattern arg row 0 must disable eager const compilation
        // and propagate row 0's upstream error code while capturing row 1's invalid regex.
        let mut pat_err = ErrorMask::new(2);
        pat_err.set_error(0, EvalErrorCode::DivisionByZero);
        let arg_errors = [ErrorMask::new(2), pat_err];
        let ctx = EvalContext {
            arg_errors: &arg_errors,
            ..sql_ctx(2)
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
