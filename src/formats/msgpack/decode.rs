//! Iterative MessagePack validator and `TreeTape` + `TreeFacts` decoder.

#![forbid(unsafe_code)]

use alloc::vec::Vec;

use crate::model::binary_codec::{
    BinaryDecodeDriver, BinaryDecoder, BinaryErr, BinaryFrame, decode_be_u64,
    define_binary_decode_drivers, fail_binary, validate_utf8_slice,
};
use crate::model::facts::{FactKind, FactSpan, TreeFacts};
use crate::model::{DemandSink, NodeKind, NodeRole, TreeTape, node_flags};

use super::{
    MsgPackDocument, MsgPackError, MsgPackOptions, decode_timestamp, timestamp_to_node_parts,
};

define_binary_decode_drivers!(
    MsgPackDriver,
    MsgPackOptions,
    MsgPackDocument,
    MsgPackError,
    "MessagePack",
    "concatenated MessagePack multi-document stream"
);

#[inline(always)]
fn take_bytes(src: &[u8], pos: usize, n: usize) -> Option<&[u8]> {
    src.get(pos..pos.checked_add(n)?)
}

#[inline(always)]
fn read_be(src: &[u8], pos: usize, n: usize) -> Option<u64> {
    Some(decode_be_u64(take_bytes(src, pos, n)?))
}

#[cold]
#[inline(never)]
fn decode_ext<'src, S: DemandSink, const TRACK_FACTS: bool>(
    dec: &mut BinaryDecoder<'src, MsgPackDriver, S, TRACK_FACTS>,
    src: &'src [u8],
    opts: MsgPackOptions,
    pos: usize,
    b: u8,
    role: NodeRole,
) -> Result<usize, MsgPackError> {
    let (len, ty_off) = match b {
        0xC7 => (
            read_be(src, pos + 1, 1).ok_or(MsgPackError::UnexpectedEof(pos as u64))? as usize,
            pos + 2,
        ),
        0xC8 => (
            read_be(src, pos + 1, 2).ok_or(MsgPackError::UnexpectedEof(pos as u64))? as usize,
            pos + 3,
        ),
        0xC9 => (
            read_be(src, pos + 1, 4).ok_or(MsgPackError::UnexpectedEof(pos as u64))? as usize,
            pos + 5,
        ),
        _ => (1usize << (b - 0xD4), pos + 1),
    };
    if len > opts.max_bytes {
        return Err(MsgPackError::LimitExceeded(pos as u64));
    }
    let ext_type =
        take_bytes(src, ty_off, 1).ok_or(MsgPackError::UnexpectedEof(pos as u64))?[0] as i8;
    let ds = ty_off + 1;
    let payload = take_bytes(src, ds, len).ok_or(MsgPackError::UnexpectedEof(pos as u64))?;
    if TRACK_FACTS {
        let sp = FactSpan::source(ds as u64, len as u32);
        dec.facts
            .push(dec.node_count, FactKind::MsgPackExt { ext_type, data: sp });
    }
    if ext_type == -1 && opts.validate_timestamps {
        let (sec, nsec) =
            decode_timestamp(payload).map_err(|_| MsgPackError::InvalidTimestamp(pos as u64))?;
        let (t, u, tz) = timestamp_to_node_parts(sec, nsec);
        dec.emit_typed(
            t as u64,
            u32::from(tz) | (u << 16),
            NodeKind::Timestamp64,
            role,
            pos,
        )?;
    } else if !dec.emit_scalar_ok(ds, len, NodeKind::Bytes, role, 0) {
        return Err(MsgPackError::LimitExceeded(pos as u64));
    }
    Ok(ds + len)
}

struct MsgPackDriver;

impl BinaryDecodeDriver for MsgPackDriver {
    type Opts = MsgPackOptions;
    type Err = MsgPackError;
    type State = ();

    #[inline(always)]
    fn clamp_opts(opts: &mut MsgPackOptions) {
        opts.max_bytes = opts.max_bytes.min(u32::MAX as usize);
    }
    #[inline(always)]
    fn max_depth(opts: MsgPackOptions) -> usize {
        opts.max_depth
    }
    #[inline(always)]
    fn err(kind: BinaryErr, pos: u64) -> MsgPackError {
        match kind {
            BinaryErr::Eof => MsgPackError::UnexpectedEof(pos),
            BinaryErr::Depth => MsgPackError::DepthExceeded(pos),
            _ => MsgPackError::LimitExceeded(pos),
        }
    }

    #[inline(always)]
    #[allow(clippy::too_many_arguments)]
    fn decode_item<'src, S: DemandSink, const TRACK_FACTS: bool>(
        dec: &mut BinaryDecoder<'src, Self, S, TRACK_FACTS>,
        src: &'src [u8],
        opts: MsgPackOptions,
        stack: &mut Vec<BinaryFrame>,
        pos: usize,
        b: u8,
        role: NodeRole,
        err: &mut Option<Self::Err>,
    ) -> usize {
        if opts.max_nodes > 0 && (dec.node_count as usize) >= opts.max_nodes {
            return fail_binary(err, MsgPackError::LimitExceeded(pos as u64));
        }
        match b {
            0x00..=0x7F | 0xE0..=0xFF => {
                if !dec.emit_typed_ok(i64::from(b as i8) as u64, 0, NodeKind::Int, role) {
                    return fail_binary(err, MsgPackError::LimitExceeded(pos as u64));
                }
                pos + 1
            }
            0x80..=0x9F | 0xDC..=0xDF => {
                let is_map = matches!(b, 0x80..=0x8F | 0xDE | 0xDF);
                let (count, hlen) = match b {
                    0x80..=0x9F => (u64::from(b & 0x0F), 1usize),
                    0xDC | 0xDE => match read_be(src, pos + 1, 2) {
                        Some(v) => (v, 3),
                        None => return fail_binary(err, MsgPackError::UnexpectedEof(pos as u64)),
                    },
                    _ => match read_be(src, pos + 1, 4) {
                        Some(v) => (v, 5),
                        None => return fail_binary(err, MsgPackError::UnexpectedEof(pos as u64)),
                    },
                };
                let payload_pos = pos + hlen;
                if !dec.open_container(
                    src.len(),
                    opts,
                    stack,
                    pos,
                    pos,
                    payload_pos,
                    is_map,
                    Some(count),
                    err,
                ) {
                    return usize::MAX;
                }
                payload_pos
            }
            0xA0..=0xBF | 0xD9..=0xDB | 0xC4..=0xC6 => {
                let is_str = !matches!(b, 0xC4..=0xC6);
                let (len, hlen) = match b {
                    0xA0..=0xBF => (usize::from(b & 0x1F), 1usize),
                    0xD9 | 0xC4 => match read_be(src, pos + 1, 1) {
                        Some(v) => (v as usize, 2),
                        None => return fail_binary(err, MsgPackError::UnexpectedEof(pos as u64)),
                    },
                    0xDA | 0xC5 => match read_be(src, pos + 1, 2) {
                        Some(v) => (v as usize, 3),
                        None => return fail_binary(err, MsgPackError::UnexpectedEof(pos as u64)),
                    },
                    _ => match read_be(src, pos + 1, 4) {
                        Some(v) => (v as usize, 5),
                        None => return fail_binary(err, MsgPackError::UnexpectedEof(pos as u64)),
                    },
                };
                if len > opts.max_bytes {
                    return fail_binary(err, MsgPackError::LimitExceeded(pos as u64));
                }
                let start = pos + hlen;
                let Some(bytes) = take_bytes(src, start, len) else {
                    return fail_binary(err, MsgPackError::UnexpectedEof(pos as u64));
                };
                let (k, fl) = if is_str {
                    let ascii = match validate_utf8_slice(bytes, opts.strict_utf8, || {
                        MsgPackError::InvalidUtf8(start as u64)
                    }) {
                        Ok(a) => a,
                        Err(e) => return fail_binary(err, e),
                    };
                    (
                        NodeKind::String,
                        if ascii { node_flags::PURE_ASCII } else { 0 },
                    )
                } else {
                    (NodeKind::Bytes, 0)
                };
                if !dec.emit_scalar_ok(start, len, k, role, fl) {
                    return fail_binary(err, MsgPackError::LimitExceeded(pos as u64));
                }
                start + len
            }
            0xC0 | 0xC2 | 0xC3 => {
                let k = [
                    NodeKind::Null,
                    NodeKind::Null,
                    NodeKind::False,
                    NodeKind::True,
                ][(b - 0xC0) as usize];
                if !dec.emit_typed_ok(0, 0, k, role) {
                    return fail_binary(err, MsgPackError::LimitExceeded(pos as u64));
                }
                pos + 1
            }
            0xC1 => fail_binary(err, MsgPackError::ReservedByte(pos as u64)),
            0xC7..=0xC9 | 0xD4..=0xD8 => match decode_ext(dec, src, opts, pos, b, role) {
                Ok(next) => next,
                Err(e) => fail_binary(err, e),
            },
            0xCA | 0xCB => {
                let nb = 4 << usize::from(b == 0xCB);
                let Some(raw) = read_be(src, pos + 1, nb) else {
                    return fail_binary(err, MsgPackError::UnexpectedEof(pos as u64));
                };
                let bits = if b == 0xCA {
                    f64::from(f32::from_bits(raw as u32)).to_bits()
                } else {
                    raw
                };
                if !dec.emit_typed_ok(bits, 0, NodeKind::Float, role) {
                    return fail_binary(err, MsgPackError::LimitExceeded(pos as u64));
                }
                pos + 1 + nb
            }
            0xCC..=0xD3 => {
                let nb = 1usize << ((b - 0xCC) & 3);
                let Some(raw) = read_be(src, pos + 1, nb) else {
                    return fail_binary(err, MsgPackError::UnexpectedEof(pos as u64));
                };
                let (v, k) = if b <= 0xCF {
                    (
                        raw,
                        [NodeKind::Uint, NodeKind::Int][usize::from(raw <= i64::MAX as u64)],
                    )
                } else {
                    let s = match nb {
                        1 => i64::from(raw as i8),
                        2 => i64::from(raw as i16),
                        4 => i64::from(raw as i32),
                        _ => raw as i64,
                    };
                    (s as u64, NodeKind::Int)
                };
                if !dec.emit_typed_ok(v, 0, k, role) {
                    return fail_binary(err, MsgPackError::LimitExceeded(pos as u64));
                }
                pos + 1 + nb
            }
        }
    }
}
