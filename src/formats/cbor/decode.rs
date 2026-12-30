//! Iterative RFC 8949 CBOR validator and `TreeTape` + `TreeFacts` decoder.

#![forbid(unsafe_code)]

use alloc::vec::Vec;

use crate::model::binary_codec::{
    BinaryDecodeDriver, BinaryDecoder, BinaryErr, BinaryFrame, decode_be_u64,
    define_binary_decode_drivers, epoch_to_timestamp64, fail_binary, need, validate_utf8_slice,
};
use crate::model::facts::{FactKind, FactSpan, TreeFacts};
use crate::model::{DemandSink, NodeKind, NodeRole, TreeTape, ValidateSink, node_flags};

use super::{
    CborDocument, CborError, CborOptions, f16_to_f64_bits, format_be_bignum_decimal,
    parse_rfc3339_timestamp64, strip_leading_zeros,
};

const MAX_TAG_EMBED_DEPTH: u8 = 16;
type StrSpan = Option<(usize, usize)>;
type CborDec<'src, S, const TRACK_FACTS: bool> = BinaryDecoder<'src, CborDriver, S, TRACK_FACTS>;

#[inline]
fn bad_tag(pos: usize, m: &'static str) -> CborError {
    CborError::InvalidTagContent(pos as u64, m)
}

#[inline(always)]
fn cbor_float_bits(ai: u8, arg: u64) -> u64 {
    match ai {
        25 => f16_to_f64_bits(arg as u16),
        26 => f64::from(f32::from_bits(arg as u32)).to_bits(),
        _ => arg,
    }
}

define_binary_decode_drivers!(
    CborDriver,
    CborOptions,
    CborDocument,
    CborError,
    "RFC 8949 CBOR",
    "RFC 8742 CBOR sequence"
);

#[inline(always)]
pub(crate) fn read_head(src: &[u8], pos: usize) -> Result<(u8, u8, u64, usize), CborError> {
    let &ib = src.get(pos).ok_or(CborError::UnexpectedEof(pos as u64))?;
    let (mt, ai) = (ib >> 5, ib & 0x1F);
    let nb = match ai {
        0..=23 => return Ok((mt, ai, u64::from(ai), 1)),
        24..=27 => 1usize << (ai - 24),
        31 => return Ok((mt, ai, 0, 1)),
        _ => return Err(CborError::InvalidHeader(pos as u64)),
    };
    let s = src
        .get(pos + 1..pos + 1 + nb)
        .ok_or(CborError::UnexpectedEof(pos as u64))?;
    Ok((mt, ai, decode_be_u64(s), 1 + nb))
}

#[inline(always)]
fn read_arg(src: &[u8], pos: usize, ai: u8) -> Option<(u64, usize)> {
    let nb = match ai {
        0..=23 => return Some((u64::from(ai), 1)),
        24 => 1,
        25 => 2,
        26 => 4,
        27 => 8,
        31 => return Some((0, 1)),
        _ => return None,
    };
    let s = src.get(pos + 1..pos + 1 + nb)?;
    let arg = match ai {
        24 => u64::from(s[0]),
        25 => u64::from(u16::from_be_bytes([s[0], s[1]])),
        26 => u64::from(u32::from_be_bytes([s[0], s[1], s[2], s[3]])),
        _ => u64::from_be_bytes([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]]),
    };
    Some((arg, 1 + nb))
}

#[derive(Default)]
struct CborState {
    tags: Vec<u64>,
    allocated_bytes: usize,
    embed_depth: u8,
}

#[cold]
#[inline(never)]
fn flush_tags(tags: &mut Vec<u64>, facts: &mut TreeFacts, node_count: u32) {
    for &t in tags.iter() {
        facts.push(node_count, FactKind::CborTag(t));
    }
    tags.clear();
}

#[cold]
#[inline(never)]
fn decode_tagged<'src, S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'src, S, TRACK_FACTS>,
    stack_len: usize,
    mut pos: usize,
    role: NodeRole,
) -> Result<(usize, bool), CborError> {
    let item_start = pos;
    dec.state.tags.clear();
    loop {
        let (mt, ai, arg, hlen) = read_head(dec.src, pos)?;
        if mt != 6 {
            break;
        }
        need(ai != 31, CborError::InvalidHeader(pos as u64))?;
        need(
            dec.state.tags.len() < dec.opts.max_tag_chain,
            CborError::TagChainExceeded(pos as u64),
        )?;
        dec.state.tags.push(arg);
        pos += hlen;
        need(pos < dec.src.len(), CborError::UnexpectedEof(pos as u64))?;
    }
    if dec.opts.validate_tags {
        if dec.state.tags.len() > 1
            && dec.state.tags[..dec.state.tags.len() - 1]
                .iter()
                .any(|t| matches!(t, 0 | 1 | 2 | 3 | 4 | 24 | 37))
        {
            return Err(bad_tag(item_start, "semantic tag cannot wrap tag"));
        }
        if let Some(end) = match dec.state.tags.last().copied() {
            Some(0) => {
                let (end, sp) = read_tagged_str(dec, pos, 3, "tag 0 requires text")?;
                let b = span_slice(dec.src, &dec.scratch, sp);
                let (t, u, tz) = parse_rfc3339_timestamp64(b).ok_or(bad_tag(pos, "RFC 3339"))?;
                dec.emit_typed(
                    t as u64,
                    u32::from(tz) | (u << 16),
                    NodeKind::Timestamp64,
                    role,
                    pos,
                )?;
                Some(end)
            }
            Some(1) => Some(decode_tag1(dec, pos, role)?),
            Some(t @ (2 | 3)) => {
                let mut num = Vec::new();
                let (end, fsp) =
                    read_bignum_dec(dec, pos, t == 3, "tag 2/3 requires bytes", &mut num)?;
                if TRACK_FACTS {
                    dec.facts.push(dec.node_count, FactKind::RawBigInt(fsp));
                }
                dec.emit_span(None, Some(&num), NodeKind::Number, role, 0, pos)?;
                Some(end)
            }
            Some(4) => Some(decode_tag4(dec, pos, role)?),
            Some(24) => Some(decode_tag24(dec, stack_len, pos, role)?),
            Some(37) => Some(decode_tag37(dec, pos, role)?),
            _ => None,
        } {
            return Ok((end, true));
        }
    }
    Ok((pos, false))
}

#[cold]
#[inline(never)]
fn decode_nint_big<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    arg: u64,
    role: NodeRole,
    item_start: usize,
) -> Result<(), CborError> {
    let be = arg.to_be_bytes();
    if TRACK_FACTS && let Some(sp) = dec.facts.push_arena(strip_leading_zeros(&be)) {
        dec.facts.push(dec.node_count, FactKind::RawBigInt(sp));
    }
    dec.scratch.clear();
    format_be_bignum_decimal(&be, true, &mut dec.scratch);
    dec.emit_span(None, None, NodeKind::Number, role, 0, item_start)
}

#[cold]
#[inline(never)]
fn decode_str_indef<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    pos: usize,
    mt: u8,
    role: NodeRole,
    item_start: usize,
) -> Result<usize, CborError> {
    let (end, sp, ascii) = read_str_indef(dec, pos, mt)?;
    let k = [NodeKind::Bytes, NodeKind::String][usize::from(mt == 3)];
    let fl = if ascii { node_flags::PURE_ASCII } else { 0 };
    dec.emit_span(sp, None, k, role, fl, item_start)?;
    Ok(end)
}

struct CborDriver;

impl BinaryDecodeDriver for CborDriver {
    type Opts = CborOptions;
    type Err = CborError;
    type State = CborState;
    const SUPPORTS_INDEF: bool = true;

    #[inline(always)]
    fn clamp_opts(opts: &mut CborOptions) {
        opts.max_bytes = opts.max_bytes.min(u32::MAX as usize);
    }
    #[inline(always)]
    fn max_depth(opts: CborOptions) -> usize {
        opts.max_depth
    }
    #[inline(always)]
    fn err(kind: BinaryErr, pos: u64) -> CborError {
        match kind {
            BinaryErr::Eof => CborError::UnexpectedEof(pos),
            BinaryErr::Depth => CborError::DepthExceeded(pos),
            BinaryErr::Break => CborError::UnexpectedBreak(pos),
            BinaryErr::Limit => CborError::LimitExceeded(pos),
        }
    }
    #[inline(always)]
    fn reset_state(state: &mut CborState) {
        state.tags.clear();
        state.allocated_bytes = 0;
    }
    #[inline(always)]
    fn on_node_emitted(state: &mut CborState, facts: &mut TreeFacts, node_count: u32) {
        if !state.tags.is_empty() {
            flush_tags(&mut state.tags, facts, node_count);
        }
    }

    #[inline(always)]
    #[allow(clippy::too_many_arguments)]
    fn decode_item<'src, S: DemandSink, const TRACK_FACTS: bool>(
        dec: &mut CborDec<'src, S, TRACK_FACTS>,
        src: &'src [u8],
        opts: CborOptions,
        stack: &mut Vec<BinaryFrame>,
        mut pos: usize,
        mut lead: u8,
        role: NodeRole,
        err: &mut Option<Self::Err>,
    ) -> usize {
        if opts.max_nodes > 0 && (dec.node_count as usize) >= opts.max_nodes {
            return fail_binary(err, CborError::LimitExceeded(pos as u64));
        }
        let item_start = pos;
        if (lead >> 5) == 6 {
            match decode_tagged(dec, stack.len(), pos, role) {
                Ok((next, true)) => return next,
                Ok((next, false)) => {
                    pos = next;
                    lead = src[pos];
                }
                Err(e) => return fail_binary(err, e),
            }
        }
        let (mt, ai) = (lead >> 5, lead & 0x1F);
        let Some((arg, hlen)) = read_arg(src, pos, ai) else {
            let e = if (28..=30).contains(&ai) {
                CborError::InvalidHeader(pos as u64)
            } else {
                CborError::UnexpectedEof(pos as u64)
            };
            return fail_binary(err, e);
        };
        match mt {
            0 if ai != 31 => {
                let k = [NodeKind::Uint, NodeKind::Int][usize::from(arg <= i64::MAX as u64)];
                if !dec.emit_typed_ok(arg, 0, k, role) {
                    return fail_binary(err, CborError::LimitExceeded(item_start as u64));
                }
                pos + hlen
            }
            1 if ai != 31 => {
                if arg <= i64::MAX as u64 {
                    let v = (-1i64).wrapping_sub(arg as i64) as u64;
                    if !dec.emit_typed_ok(v, 0, NodeKind::Int, role) {
                        return fail_binary(err, CborError::LimitExceeded(item_start as u64));
                    }
                } else if let Err(e) = decode_nint_big(dec, arg, role, item_start) {
                    return fail_binary(err, e);
                }
                pos + hlen
            }
            2 | 3 => {
                if ai == 31 {
                    return match decode_str_indef(dec, pos, mt, role, item_start) {
                        Ok(end) => end,
                        Err(e) => fail_binary(err, e),
                    };
                }
                let (end, cs, clen, ascii) = match read_def_str(src, opts, pos, mt, arg, hlen) {
                    Ok(v) => v,
                    Err(e) => return fail_binary(err, e),
                };
                let k = [NodeKind::Bytes, NodeKind::String][usize::from(mt == 3)];
                let fl = if ascii { node_flags::PURE_ASCII } else { 0 };
                if !dec.emit_scalar_ok(cs, clen, k, role, fl) {
                    return fail_binary(err, CborError::LimitExceeded(item_start as u64));
                }
                end
            }
            4 | 5 => {
                let (payload_pos, count) = if ai == 31 {
                    (pos + 1, None)
                } else {
                    (pos + hlen, Some(arg))
                };
                if !dec.open_container(
                    src.len(),
                    opts,
                    stack,
                    item_start,
                    pos,
                    payload_pos,
                    mt == 5,
                    count,
                    err,
                ) {
                    return usize::MAX;
                }
                payload_pos
            }
            7 => {
                let (kind, payload) = match ai {
                    20 | 21 => ([NodeKind::False, NodeKind::True][(ai - 20) as usize], 0),
                    0..=19 | 22 | 23 => (NodeKind::Null, 0),
                    24 if arg >= 32 => (NodeKind::Null, 0),
                    25..=27 => (NodeKind::Float, cbor_float_bits(ai, arg)),
                    _ => return fail_binary(err, CborError::InvalidHeader(pos as u64)),
                };
                if !dec.emit_typed_ok(payload, 0, kind, role) {
                    return fail_binary(err, CborError::LimitExceeded(item_start as u64));
                }
                pos + hlen
            }
            _ => fail_binary(err, CborError::InvalidHeader(pos as u64)),
        }
    }
}

#[inline(always)]
fn span_slice<'a>(src: &'a [u8], scratch: &'a [u8], sp: StrSpan) -> &'a [u8] {
    sp.map_or(scratch, |(s, l)| &src[s..s + l])
}

#[inline(always)]
fn read_def_str(
    src: &[u8],
    opts: CborOptions,
    pos: usize,
    mt: u8,
    arg: u64,
    hlen: usize,
) -> Result<(usize, usize, usize, bool), CborError> {
    let clen = usize::try_from(arg).map_err(|_| CborError::LimitExceeded(pos as u64))?;
    let cs = pos + hlen;
    let end = cs
        .checked_add(clen)
        .filter(|&e| e <= src.len())
        .ok_or(CborError::UnexpectedEof(pos as u64))?;
    need(clen <= opts.max_bytes, CborError::LimitExceeded(pos as u64))?;
    let ascii = if mt == 3 {
        validate_utf8_slice(&src[cs..end], opts.strict_utf8, || {
            CborError::InvalidUtf8(cs as u64)
        })?
    } else {
        false
    };
    Ok((end, cs, clen, ascii))
}

#[cold]
#[inline(never)]
fn read_str_indef<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    pos: usize,
    mt: u8,
) -> Result<(usize, StrSpan, bool), CborError> {
    let (mut cur, mut empty, mut ascii) = (pos + 1, 0usize, mt == 3);
    dec.scratch.clear();
    loop {
        if *dec
            .src
            .get(cur)
            .ok_or(CborError::UnexpectedEof(cur as u64))?
            == 0xFF
        {
            return Ok((cur + 1, None, ascii));
        }
        let (cmt, cai, carg, chlen) = read_head(dec.src, cur)?;
        need(
            cmt == mt && cai != 31,
            CborError::InvalidIndefiniteChunk(cur as u64),
        )?;
        let (next, cs, clen, ca) = read_def_str(dec.src, dec.opts, cur, mt, carg, chlen)?;
        ascii &= ca;
        if clen == 0 {
            empty += 1;
            need(
                empty <= dec.opts.max_empty_chunks,
                CborError::ExcessiveEmptyChunks(cur as u64),
            )?;
        } else {
            empty = 0;
            dec.state.allocated_bytes = dec
                .state
                .allocated_bytes
                .checked_add(clen)
                .filter(|&n| n <= dec.opts.max_bytes)
                .ok_or(CborError::LimitExceeded(cur as u64))?;
            dec.scratch
                .try_reserve(clen)
                .map_err(|_| CborError::LimitExceeded(cur as u64))?;
            dec.scratch.extend_from_slice(&dec.src[cs..cs + clen]);
        }
        cur = next;
    }
}

#[cold]
fn read_tagged_str<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    pos: usize,
    expected_mt: u8,
    msg: &'static str,
) -> Result<(usize, StrSpan), CborError> {
    let (mt, ai, arg, hlen) = read_head(dec.src, pos)?;
    need(mt == expected_mt, bad_tag(pos, msg))?;
    if ai == 31 {
        let (end, sp, _) = read_str_indef(dec, pos, mt)?;
        Ok((end, sp))
    } else {
        let (end, cs, clen, _) = read_def_str(dec.src, dec.opts, pos, mt, arg, hlen)?;
        Ok((end, Some((cs, clen))))
    }
}

fn decode_tag1<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    pos: usize,
    role: NodeRole,
) -> Result<usize, CborError> {
    let (mt, ai, arg, hlen) = read_head(dec.src, pos)?;
    let (sec, nsec): (i128, u32) = match (mt, ai) {
        (0, 0..=27) => (i128::from(arg), 0),
        (1, 0..=27) => (-1i128 - i128::from(arg), 0),
        (7, 25..=27) => {
            let f = f64::from_bits(cbor_float_bits(ai, arg));
            need(
                f.is_finite() && (-9.22e18..=9.22e18).contains(&f),
                bad_tag(pos, "tag 1 float"),
            )?;
            let (mut w, mut fr) = (f as i128, f - (f as i128) as f64);
            if fr < 0.0 {
                (w, fr) = (w - 1, fr + 1.0);
            }
            let mut ns = ((fr * 1_000_000_000.0) + 0.5) as i64;
            if ns >= 1_000_000_000 {
                (w, ns) = (w + 1, ns - 1_000_000_000);
            }
            (w, ns.max(0) as u32)
        }
        _ => return Err(bad_tag(pos, "tag 1 requires number")),
    };
    let (t, u, tz) = epoch_to_timestamp64(sec, nsec).ok_or(bad_tag(pos, "tag 1 overflow"))?;
    dec.emit_typed(
        t as u64,
        u32::from(tz) | (u << 16),
        NodeKind::Timestamp64,
        role,
        pos,
    )?;
    Ok(pos + hlen)
}

fn read_bignum_dec<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    pos: usize,
    neg: bool,
    msg: &'static str,
    out: &mut Vec<u8>,
) -> Result<(usize, FactSpan), CborError> {
    let (end, sp) = read_tagged_str(dec, pos, 2, msg)?;
    let raw = span_slice(dec.src, &dec.scratch, sp);
    let s = strip_leading_zeros(raw);
    need(s.len() <= 4096, CborError::LimitExceeded(pos as u64))?;
    format_be_bignum_decimal(s, neg, out);
    let fsp = if !TRACK_FACTS {
        FactSpan::EMPTY
    } else {
        match sp {
            Some((o, _)) => FactSpan::source((o + raw.len() - s.len()) as u64, s.len() as u32),
            None => dec
                .facts
                .push_arena(s)
                .ok_or(CborError::LimitExceeded(pos as u64))?,
        }
    };
    Ok((end, fsp))
}

fn decode_tag4<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    pos: usize,
    role: NodeRole,
) -> Result<usize, CborError> {
    let (mt, ai, arg, hlen) = read_head(dec.src, pos)?;
    need(
        mt == 4 && (ai == 31 || arg == 2),
        bad_tag(pos, "tag 4 requires 2-array"),
    )?;
    let (indef, mut cur) = (ai == 31, pos + hlen);
    let (emt, eai, earg, ehlen) = read_head(dec.src, cur)?;
    need(emt <= 1 && eai != 31, bad_tag(cur, "tag 4 exp"))?;
    let exp = if emt == 0 {
        i128::from(earg)
    } else {
        -1i128 - i128::from(earg)
    };
    cur += ehlen;
    let (mmt, mai, marg, mhlen) = read_head(dec.src, cur)?;
    let mut num = Vec::new();
    let mant: Option<i64> = match mmt {
        0 if mai != 31 => {
            cur += mhlen;
            crate::model::write::write_u64_bytes(marg, &mut num);
            i64::try_from(marg).ok()
        }
        1 if mai != 31 => {
            cur += mhlen;
            if marg <= i64::MAX as u64 {
                let v = (-1i64).wrapping_sub(marg as i64);
                crate::model::write::write_i64_bytes(v, &mut num);
                Some(v)
            } else {
                format_be_bignum_decimal(&marg.to_be_bytes(), true, &mut num);
                None
            }
        }
        6 if mai != 31 && (marg == 2 || marg == 3) => {
            cur = read_bignum_dec(dec, cur + mhlen, marg == 3, "tag 4 bignum", &mut num)?.0;
            core::str::from_utf8(&num).ok().and_then(|t| t.parse().ok())
        }
        _ => return Err(bad_tag(cur, "tag 4 mantissa")),
    };
    if indef {
        need(dec.src.get(cur) == Some(&0xFF), bad_tag(cur, "tag 4 indef"))?;
        cur += 1;
    }
    if TRACK_FACTS {
        dec.facts.push(
            dec.node_count,
            FactKind::RawDecimal(FactSpan::source(pos as u64, (cur - pos) as u32)),
        );
    }
    if let (Some(m), Ok(sc)) = (mant, i8::try_from(-exp)) {
        dec.emit_typed(
            m as u64,
            18 | (u32::from(sc as u8) << 8),
            NodeKind::Decimal64,
            role,
            pos,
        )?;
    } else {
        if exp != 0 {
            num.push(b'e');
            crate::model::write::write_i128_bytes(exp, &mut num);
        }
        dec.emit_span(
            None,
            Some(&num),
            NodeKind::Number,
            role,
            node_flags::HAS_FRAC_OR_EXP,
            pos,
        )?;
    }
    Ok(cur)
}

#[cold]
fn decode_tag24<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    cur_depth: usize,
    pos: usize,
    role: NodeRole,
) -> Result<usize, CborError> {
    let (end, sp) = read_tagged_str(dec, pos, 2, "tag 24 requires bytes")?;
    need(
        dec.state.embed_depth < MAX_TAG_EMBED_DEPTH && dec.opts.max_depth > cur_depth + 1,
        CborError::DepthExceeded(pos as u64),
    )?;
    let bad = || bad_tag(pos, "invalid embedded CBOR");
    let sub = span_slice(dec.src, &dec.scratch, sp);
    need(!sub.is_empty(), bad())?;
    let sub_opts = CborOptions {
        max_depth: dec.opts.max_depth - cur_depth - 1,
        ..dec.opts
    };
    let mut sub_dec =
        BinaryDecoder::<CborDriver, ValidateSink, false>::new(sub, sub_opts, ValidateSink);
    sub_dec.state.embed_depth = dec.state.embed_depth + 1;
    let sub_end = sub_dec.decode_one(0).map_err(|e| match e {
        CborError::DepthExceeded(_)
        | CborError::LimitExceeded(_)
        | CborError::TagChainExceeded(_)
        | CborError::ExcessiveEmptyChunks(_) => e,
        _ => bad(),
    })?;
    need(sub_end == sub.len(), bad())?;
    dec.emit_span(sp, None, NodeKind::Bytes, role, 0, pos)?;
    Ok(end)
}

fn decode_tag37<S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut CborDec<'_, S, TRACK_FACTS>,
    pos: usize,
    role: NodeRole,
) -> Result<usize, CborError> {
    let (end, sp) = read_tagged_str(dec, pos, 2, "tag 37 requires bytes")?;
    let raw = span_slice(dec.src, &dec.scratch, sp);
    let bytes: &[u8; 16] = raw
        .try_into()
        .map_err(|_| bad_tag(pos, "tag 37 requires 16-byte UUID"))?;
    let uuid = format_uuid16(bytes);
    dec.emit_span(
        None,
        Some(&uuid),
        NodeKind::String,
        role,
        node_flags::PURE_ASCII,
        pos,
    )?;
    Ok(end)
}

#[inline]
fn format_uuid16(bytes: &[u8; 16]) -> [u8; 36] {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = [b'-'; 36];
    let mut di = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            di += 1;
        }
        out[di] = HEX[(b >> 4) as usize];
        out[di + 1] = HEX[(b & 0x0F) as usize];
        di += 2;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn cbor_tag37_uuid_decode_and_validation() {
        // Tag 37 (0xD8, 0x25) wrapping 16-byte bstr (0x50 + 16 bytes)
        let mut raw = vec![0xD8, 37, 0x50];
        raw.extend_from_slice(&[
            0x55, 0x0e, 0x84, 0x00, 0xe2, 0x9b, 0x41, 0xd4, 0xa7, 0x16, 0x44, 0x66, 0x55, 0x44,
            0x00, 0x00,
        ]);
        validate(&raw).unwrap();
        validate_stream(&raw).unwrap();
        let doc = parse(&raw).unwrap();
        let root = doc.tape.nodes()[0];
        assert_eq!(root.kind(), Some(NodeKind::String));
        assert_eq!(
            doc.tape.raw_bytes(root),
            Some(b"550e8400-e29b-41d4-a716-446655440000".as_slice())
        );
        assert!(
            doc.facts
                .facts_for(0)
                .iter()
                .any(|e| matches!(e.kind, FactKind::CborTag(37)))
        );

        // Wrong length (15 bytes) and wrong major type (text) must fail validation and parse.
        let mut short = vec![0xD8, 37, 0x4F];
        short.extend_from_slice(&[0u8; 15]);
        assert!(matches!(
            validate(&short),
            Err(CborError::InvalidTagContent(_, _))
        ));
        assert!(matches!(
            parse(&short),
            Err(CborError::InvalidTagContent(_, _))
        ));

        let text = [0xD8, 37, 0x61, b'a'];
        assert!(matches!(
            validate(&text),
            Err(CborError::InvalidTagContent(_, _))
        ));

        // Multi-doc stream validation
        let mut seq = raw.clone();
        seq.extend_from_slice(&raw);
        assert!(matches!(validate(&seq), Err(CborError::TrailingBytes(_))));
        validate_stream(&seq).unwrap();
        validate_stream(&[]).unwrap();

        // Tag 37 round-trip via CborWriter must emit Tag 37 + bstr(16) (valid CBOR), NOT tstr(36).
        let rt = super::super::to_bytes(&doc.tape, Some(&doc.facts), true).unwrap();
        assert_eq!(rt, raw, "Tag 37 UUID round-trip must preserve bstr(16)");
        validate(&rt).unwrap();
        let doc2 = parse(&rt).unwrap();
        assert_eq!(
            doc2.tape.raw_bytes(doc2.tape.nodes()[0]),
            Some(b"550e8400-e29b-41d4-a716-446655440000".as_slice())
        );

        // `max_nodes` enforced inside BinaryDecoder without building a full tape.
        let arr_5 = [0x85, 0x01, 0x02, 0x03, 0x04, 0x05]; // 6 nodes (1 array + 5 ints)
        let cap5 = CborOptions {
            max_nodes: 5,
            ..Default::default()
        };
        assert!(matches!(
            validate_with_options(&arr_5, cap5),
            Err(CborError::LimitExceeded(_))
        ));
        assert!(matches!(
            parse_with_options(&arr_5, cap5),
            Err(CborError::LimitExceeded(_))
        ));
        let cap6 = CborOptions {
            max_nodes: 6,
            ..Default::default()
        };
        validate_with_options(&arr_5, cap6).unwrap();
    }
}
