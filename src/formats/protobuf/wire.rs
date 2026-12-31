//! Pure-Rust Protocol Buffers binary wire decoder/encoder (`TreeTape` + `FormatWriter`) with
//! strict DoS guards, borrowed zero-copy decoding, pooled scratch encoding, proto3 default
//! omission, proto2 groups, typed schema mode, and schemaless fallback (`#![forbid(unsafe_code)]`,
//! `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec::Vec;

use crate::host::ByteWrite;
use crate::model::facts::TreeFacts;
use crate::model::format::FormatId;
use crate::model::typed_model::TapeBuilder;
use crate::model::wire::{
    PbWireCursor, write_uleb128, zigzag_decode_32, zigzag_decode_64, zigzag_encode_32,
    zigzag_encode_64,
};
use crate::model::write::{FormatWriter, WriteError, WriteOptions, WriteReport};
use crate::model::{
    DemandSink, MAX_SCALAR_LEN, NodeKind, NodeRole, SinkAction, TapeSink, TreeTape, node_flags,
};

use super::proto::{
    MAX_FIELD_NUMBER, ProtoDefaultValue, ProtoField, ProtoFieldLabel, ProtoFieldType, ProtoMessage,
    ProtoScalarType, ProtoSchema,
};
use super::{ProtobufError, ProtobufOptions};

const WIRE_VARINT: u8 = 0;
const WIRE_I64: u8 = 1;
const WIRE_LEN: u8 = 2;
const WIRE_START_GROUP: u8 = 3;
const WIRE_END_GROUP: u8 = 4;
const WIRE_I32: u8 = 5;

#[inline]
fn read_varint(buf: &[u8], pos: &mut usize, base_off: usize) -> Result<u64, ProtobufError> {
    let mut cur = PbWireCursor::new(&buf[*pos..]);
    if let Some(v) = cur.read_varint() {
        *pos += cur.pos();
        return Ok(v);
    }
    let tail = &buf[*pos..];
    if tail.len() < 10 && tail.iter().all(|&b| (b & 0x80) != 0) {
        Err(ProtobufError::UnexpectedEof((base_off + buf.len()) as u64))
    } else {
        Err(ProtobufError::InvalidVarint((base_off + *pos) as u64))
    }
}

#[inline(always)]
fn read_tag(buf: &[u8], pos: &mut usize, base_off: usize) -> Result<(u32, u8), ProtobufError> {
    if let Some(&b) = buf.get(*pos)
        && b < 0x80
        && (b >> 3) != 0
        && (b & 7) <= WIRE_I32
    {
        *pos += 1;
        return Ok((u32::from(b >> 3), b & 7));
    }
    let mut cur = PbWireCursor::new(&buf[*pos..]);
    if let Some(tag) = cur.read_tag() {
        *pos += cur.pos();
        return Ok(tag);
    }
    let start = (base_off + *pos) as u64;
    let raw = read_varint(buf, pos, base_off)?;
    let wt = (raw & 0x07) as u8;
    if wt > WIRE_I32 {
        Err(ProtobufError::InvalidWireType(start, wt))
    } else {
        Err(ProtobufError::InvalidFieldNumber(start, raw >> 3))
    }
}

#[inline]
fn read_fixed<const N: usize>(
    buf: &[u8],
    pos: &mut usize,
    base_off: usize,
) -> Result<[u8; N], ProtobufError> {
    let slice = buf
        .get(*pos..pos.saturating_add(N))
        .filter(|s| s.len() == N)
        .ok_or(ProtobufError::UnexpectedEof((base_off + *pos) as u64))?;
    *pos += N;
    Ok(slice.as_chunks::<N>().0[0])
}

#[inline]
fn read_len_delimited<'a>(
    buf: &'a [u8],
    pos: &mut usize,
    opts: ProtobufOptions,
    base_off: usize,
) -> Result<&'a [u8], ProtobufError> {
    let start = (base_off + *pos) as u64;
    let len = usize::try_from(read_varint(buf, pos, base_off)?)
        .ok()
        .filter(|&l| l <= opts.max_bytes.min(MAX_SCALAR_LEN))
        .ok_or(ProtobufError::InvalidLength(start))?;
    let end = pos
        .checked_add(len)
        .filter(|&e| e <= buf.len())
        .ok_or(ProtobufError::InvalidLength(start))?;
    let slice = &buf[*pos..end];
    *pos = end;
    Ok(slice)
}

#[inline]
fn write_tag(field_num: u32, wt: u8, out: &mut Vec<u8>) {
    write_uleb128(out, (u64::from(field_num) << 3) | u64::from(wt));
}

#[inline]
fn check_scalar_len(len: usize, opts: ProtobufOptions) -> Result<(), ProtobufError> {
    if len > opts.max_bytes.min(MAX_SCALAR_LEN) {
        return Err(ProtobufError::LimitExceeded(
            0,
            "encoded payload exceeds max_bytes/MAX_SCALAR_LEN",
        ));
    }
    Ok(())
}

#[inline]
fn write_len_bytes(
    bytes: &[u8],
    opts: ProtobufOptions,
    out: &mut Vec<u8>,
) -> Result<(), ProtobufError> {
    check_scalar_len(bytes.len(), opts)?;
    write_uleb128(out, bytes.len() as u64);
    out.extend_from_slice(bytes);
    Ok(())
}

#[inline]
fn check_nodes(
    count: &mut usize,
    opts: ProtobufOptions,
    abs_pos: usize,
) -> Result<(), ProtobufError> {
    *count += 1;
    if opts.max_nodes != 0 && *count > opts.max_nodes {
        return Err(ProtobufError::LimitExceeded(
            abs_pos as u64,
            "node count exceeds max_nodes",
        ));
    }
    Ok(())
}

/// Validates wire binary bytes strictly without building a [`TreeTape`].
pub fn validate_wire(bytes: &[u8]) -> Result<(), ProtobufError> {
    validate_wire_with_options(bytes, ProtobufOptions::default())
}

/// Validates wire binary bytes strictly under `opts`.
pub fn validate_wire_with_options(
    bytes: &[u8],
    opts: ProtobufOptions,
) -> Result<(), ProtobufError> {
    let mut nodes = 0usize;
    let _ = validate_fields(bytes, opts, 0, None, &mut nodes, 0)?;
    Ok(())
}

fn validate_fields(
    buf: &[u8],
    opts: ProtobufOptions,
    depth: usize,
    expected_end_group: Option<u32>,
    nodes: &mut usize,
    base_off: usize,
) -> Result<usize, ProtobufError> {
    if depth > opts.max_depth {
        return Err(ProtobufError::DepthExceeded(base_off as u64));
    }
    let mut pos = 0usize;
    while pos < buf.len() {
        let abs_tag = base_off + pos;
        let (field_num, wt) = read_tag(buf, &mut pos, base_off)?;
        if wt == WIRE_END_GROUP {
            return (expected_end_group == Some(field_num))
                .then_some(pos)
                .ok_or(ProtobufError::InvalidGroup(abs_tag as u64));
        }
        check_nodes(nodes, opts, abs_tag)?;
        match wt {
            WIRE_VARINT => {
                let _ = read_varint(buf, &mut pos, base_off)?;
            }
            WIRE_I64 => {
                let _ = read_fixed::<8>(buf, &mut pos, base_off)?;
            }
            WIRE_LEN => {
                let _ = read_len_delimited(buf, &mut pos, opts, base_off)?;
            }
            WIRE_I32 => {
                let _ = read_fixed::<4>(buf, &mut pos, base_off)?;
            }
            WIRE_START_GROUP => {
                pos += validate_fields(
                    &buf[pos..],
                    opts,
                    depth + 1,
                    Some(field_num),
                    nodes,
                    base_off + pos,
                )?;
            }
            _ => return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt)),
        }
    }
    if expected_end_group.is_some() {
        return Err(ProtobufError::InvalidGroup((base_off + pos) as u64));
    }
    Ok(pos)
}

/// Decodes raw protobuf wire bytes without a schema into a [`TreeTape<'static>`].
pub fn parse_wire(bytes: &[u8]) -> Result<TreeTape<'static>, ProtobufError> {
    parse_wire_with_options(bytes, ProtobufOptions::default())
}

/// Decodes raw protobuf wire bytes without a schema under `opts`.
pub fn parse_wire_with_options(
    bytes: &[u8],
    opts: ProtobufOptions,
) -> Result<TreeTape<'static>, ProtobufError> {
    let (arena, head, len, order) = decode_raw_root(bytes, opts)?;
    let mut tb = TapeBuilder::with_capacity(arena.len().saturating_mul(2).saturating_add(2));
    emit_raw_entries_out(&arena, bytes, head, len, order, &mut tb)?;
    Ok(tb.finish()?)
}

/// Decodes raw protobuf wire bytes without a schema into a zero-copy [`TreeTape<'a>`].
pub(crate) fn parse_wire_tape_with_options<'a>(
    bytes: &'a [u8],
    opts: ProtobufOptions,
) -> Result<TreeTape<'a>, ProtobufError> {
    let (arena, head, len, order) = decode_raw_root(bytes, opts)?;
    let mut sink = TapeSink::with_capacity(bytes, arena.len().saturating_mul(2).saturating_add(2));
    let mut interned = [u32::MAX; 33];
    for (num, slot) in interned.iter_mut().enumerate().skip(1) {
        let mut kb = [0u8; 10];
        if let Some(off) = sink.intern_arena_bytes(write_u32_key_bytes(num as u32, &mut kb)) {
            *slot = off;
        }
    }
    let mut regs = sink.init_regs();
    let res = {
        let mut out = DirectWireSink {
            sink: &mut sink,
            regs: &mut regs,
            interned,
        };
        emit_raw_entries_out(&arena, bytes, head, len, order, &mut out)
    };
    sink.finish_regs(regs);
    res?;
    Ok(sink.finish(bytes.len() as u64)?)
}

fn decode_raw_root<'a>(
    bytes: &'a [u8],
    opts: ProtobufOptions,
) -> Result<(Vec<RawEntry<'a>>, u32, u32, u8), ProtobufError> {
    let mut nodes = 0usize;
    let mut arena_cap = (bytes.len() / 6).clamp(16, 1 << 20);
    if opts.max_nodes > 0 {
        arena_cap = arena_cap.min(opts.max_nodes);
    }
    let mut arena: Vec<RawEntry<'a>> = Vec::with_capacity(arena_cap);
    let ((head, len, order), _) =
        decode_raw_fields(bytes, opts, 0, None, &mut nodes, 0, false, &mut arena)?;
    Ok((arena, head, len, order))
}

const NONE: u32 = u32::MAX;
const ORD_ALL_SAME: u8 = 1;
const ORD_STRICT_INC: u8 = 2;
const ORD_NON_DEC: u8 = 4;

#[derive(Clone, Copy)]
enum RawVal<'a> {
    Varint(u64),
    Fixed64(u64),
    Fixed32(u32),
    String { off: u32, len: u32, ascii: bool },
    Bytes { off: u32, len: u32 },
    BytesSlice(&'a [u8]),
    Msg { head: u32, len: u32, order: u8 },
}

#[derive(Clone, Copy)]
struct RawEntry<'a> {
    field_num: u32,
    next: u32,
    val: RawVal<'a>,
}

enum LenBytesClass {
    PrintableNoNonTabCtrl(bool),
    PrintableWithNonTabCtrl(bool),
    Binary,
}

/// Single-pass ASCII-first UTF-8 + control-character classifier: rejects binary/nested-message
/// fields on the first control byte without calling `core::str::from_utf8`.
#[inline]
fn classify_len_bytes(b: &[u8]) -> LenBytesClass {
    let (mut has_non_tab_ctrl, mut i) = (false, 0usize);
    while i < b.len() {
        let ch = b[i];
        if (0x20..=0x7E).contains(&ch) || ch == b'\t' {
            i += 1;
        } else if ch == b'\n' || ch == b'\r' {
            has_non_tab_ctrl = true;
            i += 1;
        } else if ch < 0x20 || ch == 0x7F {
            return LenBytesClass::Binary;
        } else {
            let Ok(tail) = core::str::from_utf8(&b[i..]) else {
                return LenBytesClass::Binary;
            };
            for c in tail.chars() {
                if c.is_control() && c != '\t' {
                    if matches!(c, '\n' | '\r') {
                        has_non_tab_ctrl = true;
                    } else {
                        return LenBytesClass::Binary;
                    }
                }
            }
            return if has_non_tab_ctrl {
                LenBytesClass::PrintableWithNonTabCtrl(false)
            } else {
                LenBytesClass::PrintableNoNonTabCtrl(false)
            };
        }
    }
    if has_non_tab_ctrl {
        LenBytesClass::PrintableWithNonTabCtrl(true)
    } else {
        LenBytesClass::PrintableNoNonTabCtrl(true)
    }
}

/// Single-pass heuristic nested-message decode into shared `arena`: propagates `LimitExceeded`
/// and `DepthExceeded` immediately, rolling back `arena` and `*nodes` in O(1) on parse failure.
fn try_decode_heuristic_msg<'a>(
    b: &'a [u8],
    opts: ProtobufOptions,
    depth: usize,
    nodes: &mut usize,
    base_off: usize,
    arena: &mut Vec<RawEntry<'a>>,
) -> Result<Option<(u32, u32, u8)>, ProtobufError> {
    if b.is_empty() || depth > opts.max_depth {
        return Ok(None);
    }
    let saved_nodes = *nodes;
    let saved_len = arena.len();
    match decode_raw_fields(b, opts, depth, None, nodes, base_off, true, arena) {
        Ok(((head, len, order), _)) if len > 0 => Ok(Some((head, len, order))),
        Ok(_) => {
            *nodes = saved_nodes;
            arena.truncate(saved_len);
            Ok(None)
        }
        Err(e @ (ProtobufError::LimitExceeded(_, _) | ProtobufError::DepthExceeded(_))) => Err(e),
        Err(_) => {
            *nodes = saved_nodes;
            arena.truncate(saved_len);
            Ok(None)
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn decode_raw_fields<'a>(
    buf: &'a [u8],
    opts: ProtobufOptions,
    depth: usize,
    expected_end_group: Option<u32>,
    nodes: &mut usize,
    base_off: usize,
    heuristic: bool,
    arena: &mut Vec<RawEntry<'a>>,
) -> Result<((u32, u32, u8), usize), ProtobufError> {
    if depth > opts.max_depth {
        return Err(ProtobufError::DepthExceeded(base_off as u64));
    }
    let (mut head, mut tail, mut len, mut pos) = (NONE, NONE, 0u32, 0usize);
    let (mut first_fn, mut prev_fn, mut all_same, mut strict_inc, mut non_dec) =
        (0u32, 0u32, true, true, true);
    let make_ord = |all_same: bool, strict_inc: bool, non_dec: bool| -> u8 {
        (if all_same { ORD_ALL_SAME } else { 0 })
            | (if strict_inc { ORD_STRICT_INC } else { 0 })
            | (if non_dec { ORD_NON_DEC } else { 0 })
    };
    while pos < buf.len() {
        let abs_tag = base_off + pos;
        let (field_num, wt) = read_tag(buf, &mut pos, base_off)?;
        if wt == WIRE_END_GROUP {
            return if expected_end_group == Some(field_num) {
                Ok(((head, len, make_ord(all_same, strict_inc, non_dec)), pos))
            } else {
                Err(ProtobufError::InvalidGroup(abs_tag as u64))
            };
        }
        if heuristic && (field_num > 10_000 || wt == WIRE_START_GROUP) {
            return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
        }
        check_nodes(nodes, opts, abs_tag)?;
        let val = match wt {
            WIRE_VARINT => RawVal::Varint(read_varint(buf, &mut pos, base_off)?),
            WIRE_I64 => RawVal::Fixed64(u64::from_le_bytes(read_fixed::<8>(
                buf, &mut pos, base_off,
            )?)),
            WIRE_I32 => RawVal::Fixed32(u32::from_le_bytes(read_fixed::<4>(
                buf, &mut pos, base_off,
            )?)),
            WIRE_LEN => {
                let payload = read_len_delimited(buf, &mut pos, opts, base_off)?;
                let data_off = base_off + pos - payload.len();
                let off32 = u32::try_from(data_off).map_err(|_| {
                    ProtobufError::LimitExceeded(data_off as u64, "wire offset exceeds 4 GiB")
                })?;
                let len32 = payload.len() as u32;
                if payload.is_empty() {
                    RawVal::String {
                        off: off32,
                        len: 0,
                        ascii: true,
                    }
                } else {
                    match classify_len_bytes(payload) {
                        LenBytesClass::PrintableNoNonTabCtrl(ascii) => RawVal::String {
                            off: off32,
                            len: len32,
                            ascii,
                        },
                        LenBytesClass::PrintableWithNonTabCtrl(ascii) => {
                            if let Some((sh, sl, so)) = try_decode_heuristic_msg(
                                payload,
                                opts,
                                depth + 1,
                                nodes,
                                data_off,
                                arena,
                            )? {
                                RawVal::Msg {
                                    head: sh,
                                    len: sl,
                                    order: so,
                                }
                            } else {
                                RawVal::String {
                                    off: off32,
                                    len: len32,
                                    ascii,
                                }
                            }
                        }
                        LenBytesClass::Binary => {
                            if let Some((sh, sl, so)) = try_decode_heuristic_msg(
                                payload,
                                opts,
                                depth + 1,
                                nodes,
                                data_off,
                                arena,
                            )? {
                                RawVal::Msg {
                                    head: sh,
                                    len: sl,
                                    order: so,
                                }
                            } else {
                                RawVal::Bytes {
                                    off: off32,
                                    len: len32,
                                }
                            }
                        }
                    }
                }
            }
            WIRE_START_GROUP => {
                let ((sh, sl, so), consumed) = decode_raw_fields(
                    &buf[pos..],
                    opts,
                    depth + 1,
                    Some(field_num),
                    nodes,
                    base_off + pos,
                    false,
                    arena,
                )?;
                pos += consumed;
                RawVal::Msg {
                    head: sh,
                    len: sl,
                    order: so,
                }
            }
            _ => return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt)),
        };
        if arena.len() >= NONE as usize {
            return Err(ProtobufError::LimitExceeded(
                abs_tag as u64,
                "arena overflow",
            ));
        }
        let idx = arena.len() as u32;
        arena.push(RawEntry {
            field_num,
            next: NONE,
            val,
        });
        if tail == NONE {
            head = idx;
            first_fn = field_num;
        } else {
            arena[tail as usize].next = idx;
            if field_num != first_fn {
                all_same = false;
            }
            if field_num <= prev_fn {
                strict_inc = false;
            }
            if field_num < prev_fn {
                non_dec = false;
            }
        }
        prev_fn = field_num;
        tail = idx;
        len += 1;
    }
    if expected_end_group.is_some() {
        return Err(ProtobufError::InvalidGroup((base_off + pos) as u64));
    }
    Ok(((head, len, make_ord(all_same, strict_inc, non_dec)), pos))
}

trait RawTapeOut {
    fn open(&mut self, k: NodeKind) -> Result<(), ProtobufError>;
    fn close(&mut self, k: NodeKind) -> Result<(), ProtobufError>;
    fn key_u32(&mut self, fnum: u32) -> Result<(), ProtobufError>;
    fn i64(&mut self, v: i64) -> Result<(), ProtobufError>;
    fn u64(&mut self, v: u64) -> Result<(), ProtobufError>;
    fn str_span(
        &mut self,
        root: &[u8],
        off: u32,
        len: u32,
        ascii: bool,
    ) -> Result<(), ProtobufError>;
    fn bytes_span(&mut self, root: &[u8], off: u32, len: u32) -> Result<(), ProtobufError>;
    fn bytes_slice(&mut self, bytes: &[u8]) -> Result<(), ProtobufError>;
}

impl RawTapeOut for TapeBuilder {
    #[inline]
    fn open(&mut self, k: NodeKind) -> Result<(), ProtobufError> {
        if k == NodeKind::Object {
            self.begin_object();
        } else {
            self.begin_array();
        }
        Ok(())
    }
    #[inline]
    fn close(&mut self, k: NodeKind) -> Result<(), ProtobufError> {
        if k == NodeKind::Object {
            self.end_object();
        } else {
            self.end_array();
        }
        Ok(())
    }
    #[inline]
    fn key_u32(&mut self, fnum: u32) -> Result<(), ProtobufError> {
        let mut kb = [0u8; 10];
        self.key(write_u32_key(fnum, &mut kb));
        Ok(())
    }
    #[inline]
    fn i64(&mut self, v: i64) -> Result<(), ProtobufError> {
        self.i64(v);
        Ok(())
    }
    #[inline]
    fn u64(&mut self, v: u64) -> Result<(), ProtobufError> {
        self.u64(v);
        Ok(())
    }
    #[inline]
    fn str_span(&mut self, root: &[u8], off: u32, len: u32, _: bool) -> Result<(), ProtobufError> {
        self.str(
            core::str::from_utf8(&root[off as usize..off as usize + len as usize]).unwrap_or(""),
        );
        Ok(())
    }
    #[inline]
    fn bytes_span(&mut self, root: &[u8], off: u32, len: u32) -> Result<(), ProtobufError> {
        self.bytes(&root[off as usize..off as usize + len as usize]);
        Ok(())
    }
    #[inline]
    fn bytes_slice(&mut self, bytes: &[u8]) -> Result<(), ProtobufError> {
        self.bytes(bytes);
        Ok(())
    }
}

struct DirectWireSink<'a, 'src> {
    sink: &'a mut TapeSink<'src>,
    regs: &'a mut <TapeSink<'src> as DemandSink>::Regs,
    interned: [u32; 33],
}

impl<'src> DirectWireSink<'_, 'src> {
    #[inline(always)]
    fn check(
        &mut self,
        (nr, act): (<TapeSink<'src> as DemandSink>::Regs, SinkAction),
    ) -> Result<(), ProtobufError> {
        *self.regs = nr;
        if act == SinkAction::Abort {
            return Err(ProtobufError::LimitExceeded(0, "tape node limit exceeded"));
        }
        Ok(())
    }
}

impl RawTapeOut for DirectWireSink<'_, '_> {
    #[inline]
    fn open(&mut self, k: NodeKind) -> Result<(), ProtobufError> {
        let r = self.sink.on_open(*self.regs, 0, k, NodeRole::Value);
        self.check(r)
    }
    #[inline]
    fn close(&mut self, k: NodeKind) -> Result<(), ProtobufError> {
        let r = self.sink.on_close(*self.regs, 0, k);
        self.check(r)
    }
    #[inline]
    fn key_u32(&mut self, fnum: u32) -> Result<(), ProtobufError> {
        if let Some(&off) = self.interned.get(fnum as usize)
            && off != u32::MAX
        {
            let len = if fnum < 10 { 1 } else { 2 };
            let r = self.sink.on_arena_span(
                *self.regs,
                off,
                len,
                NodeKind::String,
                NodeRole::Key,
                node_flags::PURE_ASCII,
            );
            return self.check(r);
        }
        let mut kb = [0u8; 10];
        let r = self.sink.on_scalar_bytes(
            *self.regs,
            write_u32_key_bytes(fnum, &mut kb),
            NodeKind::String,
            NodeRole::Key,
            node_flags::PURE_ASCII,
        );
        self.check(r)
    }
    #[inline]
    fn i64(&mut self, v: i64) -> Result<(), ProtobufError> {
        let r =
            self.sink
                .on_typed_scalar(*self.regs, v as u64, 0, NodeKind::Int, NodeRole::Value, 0);
        self.check(r)
    }
    #[inline]
    fn u64(&mut self, v: u64) -> Result<(), ProtobufError> {
        let r = self
            .sink
            .on_typed_scalar(*self.regs, v, 0, NodeKind::Uint, NodeRole::Value, 0);
        self.check(r)
    }
    #[inline]
    fn str_span(&mut self, _: &[u8], off: u32, len: u32, ascii: bool) -> Result<(), ProtobufError> {
        let fl = if ascii { node_flags::PURE_ASCII } else { 0 };
        let r = self.sink.on_scalar(
            *self.regs,
            u64::from(off),
            len,
            NodeKind::String,
            NodeRole::Value,
            fl,
        );
        self.check(r)
    }
    #[inline]
    fn bytes_span(&mut self, _: &[u8], off: u32, len: u32) -> Result<(), ProtobufError> {
        let r = self.sink.on_scalar(
            *self.regs,
            u64::from(off),
            len,
            NodeKind::Bytes,
            NodeRole::Value,
            0,
        );
        self.check(r)
    }
    #[inline]
    fn bytes_slice(&mut self, bytes: &[u8]) -> Result<(), ProtobufError> {
        let r = self
            .sink
            .on_scalar_bytes(*self.regs, bytes, NodeKind::Bytes, NodeRole::Value, 0);
        self.check(r)
    }
}

fn emit_raw_val_out<O: RawTapeOut>(
    arena: &[RawEntry<'_>],
    root: &[u8],
    v: RawVal<'_>,
    out: &mut O,
) -> Result<(), ProtobufError> {
    match v {
        RawVal::Varint(u) => {
            if let Ok(i) = i64::try_from(u) {
                out.i64(i)
            } else {
                out.u64(u)
            }
        }
        RawVal::Fixed64(u) => out.u64(u),
        RawVal::Fixed32(u) => out.u64(u64::from(u)),
        RawVal::String { off, len, ascii } => out.str_span(root, off, len, ascii),
        RawVal::Bytes { off, len } => out.bytes_span(root, off, len),
        RawVal::BytesSlice(b) => out.bytes_slice(b),
        RawVal::Msg { head, len, order } => {
            emit_raw_entries_out(arena, root, head, len, order, out)
        }
    }
}

fn write_u32_key_bytes(mut n: u32, buf: &mut [u8; 10]) -> &[u8] {
    let mut i = buf.len();
    if n == 0 {
        return b"0";
    }
    while n > 0 {
        i -= 1;
        buf[i] = b'0' + (n % 10) as u8;
        n /= 10;
    }
    &buf[i..]
}

fn emit_raw_entries_out<O: RawTapeOut>(
    arena: &[RawEntry<'_>],
    root: &[u8],
    head: u32,
    len: u32,
    order: u8,
    out: &mut O,
) -> Result<(), ProtobufError> {
    out.open(NodeKind::Object)?;
    if len == 0 {
        return out.close(NodeKind::Object);
    }
    let n = len as usize;
    if n == 1 || (order & ORD_STRICT_INC) != 0 {
        let mut c = head;
        while c != NONE {
            let e = &arena[c as usize];
            out.key_u32(e.field_num)?;
            emit_raw_val_out(arena, root, e.val, out)?;
            c = e.next;
        }
        return out.close(NodeKind::Object);
    }
    if (order & ORD_ALL_SAME) != 0 {
        out.key_u32(arena[head as usize].field_num)?;
        out.open(NodeKind::Array)?;
        let mut c = head;
        while c != NONE {
            emit_raw_val_out(arena, root, arena[c as usize].val, out)?;
            c = arena[c as usize].next;
        }
        out.close(NodeKind::Array)?;
        return out.close(NodeKind::Object);
    }
    let mut stack_buf = [(0u32, 0u32); 16];
    let mut heap_buf = Vec::new();
    let pairs: &mut [(u32, u32)] = if n <= 16 {
        &mut stack_buf[..n]
    } else {
        heap_buf.resize(n, (0, 0));
        &mut heap_buf
    };
    let mut c = head;
    for (ord, slot) in pairs.iter_mut().enumerate() {
        *slot = (c, ord as u32);
        c = arena[c as usize].next;
    }
    if (order & ORD_NON_DEC) == 0 {
        crate::model::sort_by_cold(pairs, &mut |&(a, oa), &(b, ob)| {
            arena[a as usize]
                .field_num
                .cmp(&arena[b as usize].field_num)
                .then_with(|| oa.cmp(&ob))
        });
    }
    let mut i = 0;
    while i < n {
        let fnum = arena[pairs[i].0 as usize].field_num;
        let mut j = i + 1;
        while j < n && arena[pairs[j].0 as usize].field_num == fnum {
            j += 1;
        }
        out.key_u32(fnum)?;
        if j - i == 1 {
            emit_raw_val_out(arena, root, arena[pairs[i].0 as usize].val, out)?;
        } else {
            out.open(NodeKind::Array)?;
            for &(idx, _) in &pairs[i..j] {
                emit_raw_val_out(arena, root, arena[idx as usize].val, out)?;
            }
            out.close(NodeKind::Array)?;
        }
        i = j;
    }
    out.close(NodeKind::Object)
}

fn emit_raw_val(arena: &[RawEntry<'_>], root: &[u8], v: RawVal<'_>, tb: &mut TapeBuilder) {
    let _ = emit_raw_val_out(arena, root, v, tb);
}

fn write_u32_key(n: u32, buf: &mut [u8; 10]) -> &str {
    core::str::from_utf8(write_u32_key_bytes(n, buf)).unwrap()
}

/// Decodes protobuf wire bytes into a typed [`TreeTape<'static>`] using `schema` and `msg_name`.
pub fn parse_wire_typed(
    bytes: &[u8],
    schema: &ProtoSchema,
    msg_name: &str,
) -> Result<TreeTape<'static>, ProtobufError> {
    parse_wire_typed_with_options(bytes, schema, msg_name, ProtobufOptions::default())
}

/// Decodes protobuf wire bytes into a typed [`TreeTape<'static>`] under `opts`.
pub fn parse_wire_typed_with_options(
    bytes: &[u8],
    schema: &ProtoSchema,
    msg_name: &str,
    opts: ProtobufOptions,
) -> Result<TreeTape<'static>, ProtobufError> {
    let msg_idx = schema
        .find_message(msg_name)
        .ok_or_else(|| ProtobufError::UnknownMessage(msg_name.to_string()))?;
    let mut nodes = 0usize;
    let mut arena_cap = (bytes.len() / 6).clamp(16, 65_536);
    if opts.max_nodes > 0 {
        arena_cap = arena_cap.min(opts.max_nodes);
    }
    let mut arena = TypedArena::with_capacity(arena_cap);
    let (decoded, _) = decode_typed_msg(
        bytes, schema, msg_idx, opts, 0, None, &mut nodes, 0, &mut arena,
    )?;
    validate_required_fields(&decoded, schema, msg_idx, 0, &arena)?;
    let mut tb = TapeBuilder::with_capacity(arena.fields.len().saturating_mul(2).saturating_add(2));
    emit_typed_msg(&decoded, bytes, schema, msg_idx, opts, &arena, &mut tb);
    Ok(tb.finish()?)
}

#[derive(Clone, Copy)]
enum TypedVal<'a> {
    Bool(bool),
    Int(i64),
    Uint(u64),
    Float(f64),
    String(&'a str),
    Bytes(&'a [u8]),
    Msg(TypedMsg),
}

#[derive(Clone, Copy)]
struct TypedEntry<'a> {
    field_idx: usize,
    next: u32,
    val: TypedVal<'a>,
}

/// Flat slab holding all decoded fields, map containers, and unknown fields for a single
/// `parse_wire_typed_with_options` call (zero per-message `Vec` allocations).
struct TypedArena<'a> {
    fields: Vec<TypedEntry<'a>>,
    maps: Vec<Vec<(usize, BTreeMap<String, TypedVal<'a>>)>>,
    raw: Vec<RawEntry<'a>>,
}

impl<'a> TypedArena<'a> {
    fn with_capacity(cap: usize) -> Self {
        Self {
            fields: Vec::with_capacity(cap),
            maps: Vec::new(),
            raw: Vec::new(),
        }
    }

    #[inline]
    fn alloc_field(&mut self, field_idx: usize, val: TypedVal<'a>) -> Result<u32, ProtobufError> {
        if self.fields.len() >= NONE as usize {
            return Err(ProtobufError::LimitExceeded(0, "typed arena overflow"));
        }
        let idx = self.fields.len() as u32;
        self.fields.push(TypedEntry {
            field_idx,
            next: NONE,
            val,
        });
        Ok(idx)
    }

    #[inline]
    fn alloc_raw(&mut self, field_num: u32, val: RawVal<'a>) -> Result<u32, ProtobufError> {
        if self.raw.len() >= NONE as usize {
            return Err(ProtobufError::LimitExceeded(0, "raw arena overflow"));
        }
        let idx = self.raw.len() as u32;
        self.raw.push(RawEntry {
            field_num,
            next: NONE,
            val,
        });
        Ok(idx)
    }
}

#[derive(Clone, Copy)]
struct TypedMsg {
    head: u32,
    tail: u32,
    maps_idx: u32,
    unknown_head: u32,
    unknown_tail: u32,
}

impl Default for TypedMsg {
    #[inline]
    fn default() -> Self {
        Self {
            head: NONE,
            tail: NONE,
            maps_idx: NONE,
            unknown_head: NONE,
            unknown_tail: NONE,
        }
    }
}

impl TypedMsg {
    #[inline]
    fn link_existing_field(&mut self, arena: &mut TypedArena<'_>, idx: u32) {
        arena.fields[idx as usize].next = NONE;
        if self.tail == NONE {
            self.head = idx;
        } else {
            arena.fields[self.tail as usize].next = idx;
        }
        self.tail = idx;
    }

    #[inline]
    fn push_field<'a>(
        &mut self,
        arena: &mut TypedArena<'a>,
        f_idx: usize,
        val: TypedVal<'a>,
    ) -> Result<(), ProtobufError> {
        let idx = arena.alloc_field(f_idx, val)?;
        self.link_existing_field(arena, idx);
        Ok(())
    }

    #[inline]
    fn push_unknown<'a>(
        &mut self,
        arena: &mut TypedArena<'a>,
        field_num: u32,
        val: RawVal<'a>,
    ) -> Result<(), ProtobufError> {
        let idx = arena.alloc_raw(field_num, val)?;
        if self.unknown_tail == NONE {
            self.unknown_head = idx;
        } else {
            arena.raw[self.unknown_tail as usize].next = idx;
        }
        self.unknown_tail = idx;
        Ok(())
    }

    #[inline]
    fn has_field(&self, arena: &TypedArena<'_>, f_idx: usize) -> bool {
        let mut cur = self.head;
        while cur != NONE {
            let e = &arena.fields[cur as usize];
            if e.field_idx == f_idx {
                return true;
            }
            cur = e.next;
        }
        false
    }

    #[inline]
    fn find_field_entry(&self, arena: &TypedArena<'_>, f_idx: usize) -> Option<u32> {
        let mut cur = self.head;
        while cur != NONE {
            let e = &arena.fields[cur as usize];
            if e.field_idx == f_idx {
                return Some(cur);
            }
            cur = e.next;
        }
        None
    }

    fn remove_field(&mut self, arena: &mut TypedArena<'_>, f_idx: usize) {
        let mut prev = NONE;
        let mut cur = self.head;
        while cur != NONE {
            let next = arena.fields[cur as usize].next;
            if arena.fields[cur as usize].field_idx == f_idx {
                if prev == NONE {
                    self.head = next;
                } else {
                    arena.fields[prev as usize].next = next;
                }
                if self.tail == cur {
                    self.tail = prev;
                }
            } else {
                prev = cur;
            }
            cur = next;
        }
    }

    #[inline]
    fn get_map_mut<'a, 'b>(
        &mut self,
        arena: &'b mut TypedArena<'a>,
        f_idx: usize,
    ) -> Result<&'b mut BTreeMap<String, TypedVal<'a>>, ProtobufError> {
        if self.maps_idx == NONE {
            if arena.maps.len() >= NONE as usize {
                return Err(ProtobufError::LimitExceeded(0, "map arena overflow"));
            }
            let mi = arena.maps.len() as u32;
            arena.maps.push(Vec::new());
            self.maps_idx = mi;
        }
        let list = &mut arena.maps[self.maps_idx as usize];
        if let Some(pos) = list.iter().position(|(i, _)| *i == f_idx) {
            return Ok(&mut list[pos].1);
        }
        list.push((f_idx, BTreeMap::new()));
        Ok(&mut list.last_mut().unwrap().1)
    }

    #[inline]
    fn get_map<'a, 'b>(
        &self,
        arena: &'b TypedArena<'a>,
        f_idx: usize,
    ) -> Option<&'b BTreeMap<String, TypedVal<'a>>> {
        if self.maps_idx == NONE {
            return None;
        }
        arena.maps[self.maps_idx as usize]
            .iter()
            .find(|(i, _)| *i == f_idx)
            .map(|(_, m)| m)
    }

    #[inline]
    fn set_singular<'a>(
        &mut self,
        arena: &mut TypedArena<'a>,
        f_idx: usize,
        val: TypedVal<'a>,
    ) -> Result<(), ProtobufError> {
        if let Some(idx) = self.find_field_entry(arena, f_idx) {
            arena.fields[idx as usize].val = val;
            Ok(())
        } else {
            self.push_field(arena, f_idx, val)
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn decode_typed_msg<'a>(
    buf: &'a [u8],
    schema: &'a ProtoSchema,
    msg_idx: usize,
    opts: ProtobufOptions,
    depth: usize,
    expected_end_group: Option<u32>,
    nodes: &mut usize,
    base_off: usize,
    arena: &mut TypedArena<'a>,
) -> Result<(TypedMsg, usize), ProtobufError> {
    if depth > opts.max_depth {
        return Err(ProtobufError::DepthExceeded(base_off as u64));
    }
    let msg = &schema.messages[msg_idx];
    let mut out = TypedMsg::default();
    let mut pos = 0usize;
    while pos < buf.len() {
        let abs_tag = base_off + pos;
        let (field_num, wt) = read_tag(buf, &mut pos, base_off)?;
        if wt == WIRE_END_GROUP {
            return if expected_end_group == Some(field_num) {
                Ok((out, pos))
            } else {
                Err(ProtobufError::InvalidGroup(abs_tag as u64))
            };
        }
        check_nodes(nodes, opts, abs_tag)?;
        let Some(f_idx) = msg.field_index_by_number(field_num) else {
            let rv = match wt {
                WIRE_VARINT => {
                    let v = read_varint(buf, &mut pos, base_off)?;
                    opts.preserve_unknown_fields.then_some(RawVal::Varint(v))
                }
                WIRE_I64 => {
                    let v = u64::from_le_bytes(read_fixed::<8>(buf, &mut pos, base_off)?);
                    opts.preserve_unknown_fields.then_some(RawVal::Fixed64(v))
                }
                WIRE_I32 => {
                    let v = u32::from_le_bytes(read_fixed::<4>(buf, &mut pos, base_off)?);
                    opts.preserve_unknown_fields.then_some(RawVal::Fixed32(v))
                }
                WIRE_LEN => {
                    let b = read_len_delimited(buf, &mut pos, opts, base_off)?;
                    opts.preserve_unknown_fields
                        .then_some(RawVal::BytesSlice(b))
                }
                WIRE_START_GROUP => {
                    if opts.preserve_unknown_fields {
                        let ((sh, sl, so), consumed) = decode_raw_fields(
                            &buf[pos..],
                            opts,
                            depth + 1,
                            Some(field_num),
                            nodes,
                            base_off + pos,
                            false,
                            &mut arena.raw,
                        )?;
                        pos += consumed;
                        Some(RawVal::Msg {
                            head: sh,
                            len: sl,
                            order: so,
                        })
                    } else {
                        let consumed = validate_fields(
                            &buf[pos..],
                            opts,
                            depth + 1,
                            Some(field_num),
                            nodes,
                            base_off + pos,
                        )?;
                        pos += consumed;
                        None
                    }
                }
                _ => return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt)),
            };
            if let Some(rv) = rv {
                out.push_unknown(arena, field_num, rv)?;
            }
            continue;
        };
        let field = &msg.fields[f_idx];

        if matches!(field.label, ProtoFieldLabel::Repeated)
            && wt == WIRE_LEN
            && field.ty.is_packable()
        {
            let pack_off = base_off + pos;
            let packed = read_len_delimited(buf, &mut pos, opts, base_off)?;
            let mut ppos = 0usize;
            while ppos < packed.len() {
                let elem_off = pack_off + ppos;
                check_nodes(nodes, opts, elem_off)?;
                let v =
                    decode_typed_scalar_or_enum(packed, &mut ppos, &field.ty, schema, elem_off)?;
                out.push_field(arena, f_idx, v)?;
            }
            continue;
        }

        if let ProtoFieldType::Map(key_sc, ref val_ty) = field.ty {
            if wt != WIRE_LEN {
                return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
            }
            let entry_off = base_off + pos;
            let entry = read_len_delimited(buf, &mut pos, opts, base_off)?;
            let (k_str, v_val) = decode_map_entry(
                entry,
                key_sc,
                val_ty,
                schema,
                opts,
                depth + 1,
                nodes,
                entry_off,
                arena,
            )?;
            // Per Protobuf spec, duplicate map keys REPLACE the previous value rather than merging.
            out.get_map_mut(arena, f_idx)?.insert(k_str, v_val);
            continue;
        }

        let val = decode_typed_field_value(
            buf, &mut pos, wt, field, schema, opts, depth, nodes, base_off, abs_tag, arena,
        )?;

        if let Some(oo_idx) = field.oneof_index {
            for &sibling in &msg.oneofs[oo_idx].fields {
                if sibling != f_idx {
                    out.remove_field(arena, sibling);
                }
            }
        }

        if matches!(field.label, ProtoFieldLabel::Repeated) {
            out.push_field(arena, f_idx, val)?;
        } else if let TypedVal::Msg(new_m) = val {
            let sub_idx = match field.ty {
                ProtoFieldType::Message(idx) => idx,
                _ => msg_idx,
            };
            if let Some(existing_idx) = out.find_field_entry(arena, f_idx) {
                if let TypedVal::Msg(mut old_m) = arena.fields[existing_idx as usize].val {
                    merge_typed_msg(&mut old_m, new_m, schema, sub_idx, arena)?;
                    arena.fields[existing_idx as usize].val = TypedVal::Msg(old_m);
                } else {
                    arena.fields[existing_idx as usize].val = TypedVal::Msg(new_m);
                }
            } else {
                out.push_field(arena, f_idx, TypedVal::Msg(new_m))?;
            }
        } else {
            out.set_singular(arena, f_idx, val)?;
        }
    }
    if expected_end_group.is_some() {
        return Err(ProtobufError::InvalidGroup((base_off + pos) as u64));
    }
    Ok((out, pos))
}

fn validate_required_fields(
    m: &TypedMsg,
    schema: &ProtoSchema,
    msg_idx: usize,
    base_off: usize,
    arena: &TypedArena<'_>,
) -> Result<(), ProtobufError> {
    let msg = &schema.messages[msg_idx];
    for (f_idx, f) in msg.fields.iter().enumerate() {
        if f.label == ProtoFieldLabel::Required && !m.has_field(arena, f_idx) {
            return Err(ProtobufError::SchemaSyntax(
                base_off as u64,
                format!("missing required field '{}'", f.name),
            ));
        }
        if let ProtoFieldType::Message(sub_idx) = f.ty {
            let mut cur = m.head;
            while cur != NONE {
                let e = &arena.fields[cur as usize];
                if e.field_idx == f_idx
                    && let TypedVal::Msg(sub_m) = e.val
                {
                    validate_required_fields(&sub_m, schema, sub_idx, base_off, arena)?;
                }
                cur = e.next;
            }
        }
        if let ProtoFieldType::Map(_, ref val_ty) = f.ty
            && let ProtoFieldType::Message(sub_idx) = **val_ty
            && let Some(entries) = m.get_map(arena, f_idx)
        {
            for v in entries.values() {
                if let TypedVal::Msg(sub_m) = v {
                    validate_required_fields(sub_m, schema, sub_idx, base_off, arena)?;
                }
            }
        }
    }
    Ok(())
}

fn merge_typed_msg<'a>(
    dst: &mut TypedMsg,
    src: TypedMsg,
    schema: &ProtoSchema,
    msg_idx: usize,
    arena: &mut TypedArena<'a>,
) -> Result<(), ProtobufError> {
    let msg = &schema.messages[msg_idx];
    let mut cur = src.head;
    while cur != NONE {
        let (f_idx, next, val) = {
            let e = &arena.fields[cur as usize];
            (e.field_idx, e.next, e.val)
        };
        let field = &msg.fields[f_idx];
        if let Some(oo_idx) = field.oneof_index {
            for &sibling in &msg.oneofs[oo_idx].fields {
                if sibling != f_idx {
                    dst.remove_field(arena, sibling);
                }
            }
        }
        if matches!(field.label, ProtoFieldLabel::Repeated) {
            dst.link_existing_field(arena, cur);
        } else if let ProtoFieldType::Message(sub_idx) = field.ty
            && let TypedVal::Msg(new_m) = val
        {
            if let Some(existing_idx) = dst.find_field_entry(arena, f_idx) {
                if let TypedVal::Msg(mut old_m) = arena.fields[existing_idx as usize].val {
                    merge_typed_msg(&mut old_m, new_m, schema, sub_idx, arena)?;
                    arena.fields[existing_idx as usize].val = TypedVal::Msg(old_m);
                } else {
                    arena.fields[existing_idx as usize].val = TypedVal::Msg(new_m);
                }
            } else {
                dst.link_existing_field(arena, cur);
            }
        } else if let Some(existing_idx) = dst.find_field_entry(arena, f_idx) {
            arena.fields[existing_idx as usize].val = val;
        } else {
            dst.link_existing_field(arena, cur);
        }
        cur = next;
    }
    if src.maps_idx != NONE {
        let src_maps = core::mem::take(&mut arena.maps[src.maps_idx as usize]);
        for (f_idx, kvs) in src_maps {
            let entry = dst.get_map_mut(arena, f_idx)?;
            for (k, v) in kvs {
                // Per Protobuf spec, duplicate map keys replace rather than merge.
                entry.insert(k, v);
            }
        }
    }
    if src.unknown_head != NONE {
        if dst.unknown_tail == NONE {
            dst.unknown_head = src.unknown_head;
        } else {
            arena.raw[dst.unknown_tail as usize].next = src.unknown_head;
        }
        dst.unknown_tail = src.unknown_tail;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn decode_typed_field_value<'a>(
    buf: &'a [u8],
    pos: &mut usize,
    wt: u8,
    field: &ProtoField,
    schema: &'a ProtoSchema,
    opts: ProtobufOptions,
    depth: usize,
    nodes: &mut usize,
    base_off: usize,
    abs_tag: usize,
    arena: &mut TypedArena<'a>,
) -> Result<TypedVal<'a>, ProtobufError> {
    if field.is_group {
        let ProtoFieldType::Message(sub_idx) = field.ty else {
            return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
        };
        if wt != WIRE_START_GROUP {
            return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
        }
        let (sub_msg, consumed) = decode_typed_msg(
            &buf[*pos..],
            schema,
            sub_idx,
            opts,
            depth + 1,
            Some(field.number),
            nodes,
            base_off + *pos,
            arena,
        )?;
        *pos += consumed;
        return Ok(TypedVal::Msg(sub_msg));
    }
    decode_typed_value_by_type(
        buf, pos, wt, &field.ty, schema, opts, depth, nodes, base_off, abs_tag, arena,
    )
}

#[allow(clippy::too_many_arguments)]
fn decode_typed_value_by_type<'a>(
    buf: &'a [u8],
    pos: &mut usize,
    wt: u8,
    ty: &ProtoFieldType,
    schema: &'a ProtoSchema,
    opts: ProtobufOptions,
    depth: usize,
    nodes: &mut usize,
    base_off: usize,
    abs_tag: usize,
    arena: &mut TypedArena<'a>,
) -> Result<TypedVal<'a>, ProtobufError> {
    match ty {
        ProtoFieldType::Scalar(ProtoScalarType::String) => {
            if wt != WIRE_LEN {
                return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
            }
            let bytes = read_len_delimited(buf, pos, opts, base_off)?;
            let s = core::str::from_utf8(bytes)
                .map_err(|_| ProtobufError::InvalidUtf8(abs_tag as u64))?;
            Ok(TypedVal::String(s))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Bytes) => {
            if wt != WIRE_LEN {
                return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
            }
            let bytes = read_len_delimited(buf, pos, opts, base_off)?;
            Ok(TypedVal::Bytes(bytes))
        }
        ProtoFieldType::Scalar(sc) => {
            if wt != sc.wire_type() {
                return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
            }
            decode_typed_scalar_or_enum(buf, pos, ty, schema, base_off)
        }
        ProtoFieldType::Enum(_) => {
            if wt != WIRE_VARINT {
                return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
            }
            decode_typed_scalar_or_enum(buf, pos, ty, schema, base_off)
        }
        ProtoFieldType::Message(sub_idx) => {
            if wt != WIRE_LEN {
                return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt));
            }
            let sub_off = base_off + *pos;
            let sub_bytes = read_len_delimited(buf, pos, opts, base_off)?;
            let (sub_msg, _) = decode_typed_msg(
                sub_bytes,
                schema,
                *sub_idx,
                opts,
                depth + 1,
                None,
                nodes,
                sub_off,
                arena,
            )?;
            Ok(TypedVal::Msg(sub_msg))
        }
        _ => Err(ProtobufError::InvalidWireType(abs_tag as u64, wt)),
    }
}

fn decode_typed_scalar_or_enum<'a>(
    buf: &'a [u8],
    pos: &mut usize,
    ty: &ProtoFieldType,
    schema: &'a ProtoSchema,
    base_off: usize,
) -> Result<TypedVal<'a>, ProtobufError> {
    match ty {
        ProtoFieldType::Scalar(ProtoScalarType::Int32) => Ok(TypedVal::Int(i64::from(
            read_varint(buf, pos, base_off)? as i32,
        ))),
        ProtoFieldType::Scalar(ProtoScalarType::Int64) => {
            Ok(TypedVal::Int(read_varint(buf, pos, base_off)? as i64))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Uint32) => Ok(TypedVal::Uint(u64::from(
            read_varint(buf, pos, base_off)? as u32,
        ))),
        ProtoFieldType::Scalar(ProtoScalarType::Uint64) => {
            Ok(TypedVal::Uint(read_varint(buf, pos, base_off)?))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Sint32) => Ok(TypedVal::Int(i64::from(
            zigzag_decode_32(read_varint(buf, pos, base_off)? as u32),
        ))),
        ProtoFieldType::Scalar(ProtoScalarType::Sint64) => Ok(TypedVal::Int(zigzag_decode_64(
            read_varint(buf, pos, base_off)?,
        ))),
        ProtoFieldType::Scalar(ProtoScalarType::Bool) => {
            Ok(TypedVal::Bool(read_varint(buf, pos, base_off)? != 0))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Fixed32) => {
            Ok(TypedVal::Uint(u64::from(u32::from_le_bytes(read_fixed::<
                4,
            >(
                buf, pos, base_off,
            )?))))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Fixed64) => Ok(TypedVal::Uint(u64::from_le_bytes(
            read_fixed::<8>(buf, pos, base_off)?,
        ))),
        ProtoFieldType::Scalar(ProtoScalarType::Sfixed32) => Ok(TypedVal::Int(i64::from(
            i32::from_le_bytes(read_fixed::<4>(buf, pos, base_off)?),
        ))),
        ProtoFieldType::Scalar(ProtoScalarType::Sfixed64) => Ok(TypedVal::Int(i64::from_le_bytes(
            read_fixed::<8>(buf, pos, base_off)?,
        ))),
        ProtoFieldType::Scalar(ProtoScalarType::Float) => Ok(TypedVal::Float(f64::from(
            f32::from_le_bytes(read_fixed::<4>(buf, pos, base_off)?),
        ))),
        ProtoFieldType::Scalar(ProtoScalarType::Double) => Ok(TypedVal::Float(f64::from_le_bytes(
            read_fixed::<8>(buf, pos, base_off)?,
        ))),
        ProtoFieldType::Enum(e_idx) => {
            let num = read_varint(buf, pos, base_off)? as i32;
            if let Some(name) = schema.enums[*e_idx].name_of(num) {
                Ok(TypedVal::String(name))
            } else {
                Ok(TypedVal::Int(i64::from(num)))
            }
        }
        _ => Err(ProtobufError::InvalidWireType((base_off + *pos) as u64, 0)),
    }
}

fn default_typed_val<'a>(ty: &ProtoFieldType, schema: &'a ProtoSchema) -> TypedVal<'a> {
    match ty {
        ProtoFieldType::Scalar(ProtoScalarType::Bool) => TypedVal::Bool(false),
        ProtoFieldType::Scalar(ProtoScalarType::Float | ProtoScalarType::Double) => {
            TypedVal::Float(0.0)
        }
        ProtoFieldType::Scalar(ProtoScalarType::String) => TypedVal::String(""),
        ProtoFieldType::Scalar(ProtoScalarType::Bytes) => TypedVal::Bytes(&[]),
        ProtoFieldType::Scalar(
            ProtoScalarType::Uint32
            | ProtoScalarType::Uint64
            | ProtoScalarType::Fixed32
            | ProtoScalarType::Fixed64,
        ) => TypedVal::Uint(0),
        ProtoFieldType::Scalar(_) => TypedVal::Int(0),
        ProtoFieldType::Enum(e_idx) => {
            if let Some(n) = schema.enums[*e_idx].name_of(0) {
                TypedVal::String(n)
            } else {
                TypedVal::Int(0)
            }
        }
        ProtoFieldType::Message(_) => TypedVal::Msg(TypedMsg::default()),
        _ => TypedVal::Int(0),
    }
}

fn field_default_val<'a>(field: &'a ProtoField, schema: &'a ProtoSchema) -> Option<TypedVal<'a>> {
    if matches!(field.label, ProtoFieldLabel::Repeated) || field.oneof_index.is_some() {
        return None;
    }
    if matches!(
        field.ty,
        ProtoFieldType::Message(_) | ProtoFieldType::Map(_, _)
    ) {
        return None;
    }
    if let Some(ref d) = field.default {
        return Some(match d {
            ProtoDefaultValue::Bool(b) => TypedVal::Bool(*b),
            ProtoDefaultValue::Int(i) => TypedVal::Int(*i),
            ProtoDefaultValue::Uint(u) => TypedVal::Uint(*u),
            ProtoDefaultValue::Float(f) => TypedVal::Float(*f),
            ProtoDefaultValue::String(s) => TypedVal::String(s.as_str()),
            ProtoDefaultValue::Bytes(b) => TypedVal::Bytes(b.as_slice()),
            ProtoDefaultValue::Enum(s) => TypedVal::String(s.as_str()),
        });
    }
    Some(default_typed_val(&field.ty, schema))
}

fn typed_val_to_map_key(v: &TypedVal<'_>) -> String {
    match v {
        TypedVal::Bool(b) => if *b { "true" } else { "false" }.to_string(),
        TypedVal::Int(i) => i.to_string(),
        TypedVal::Uint(u) => u.to_string(),
        TypedVal::String(s) => (*s).to_string(),
        _ => String::new(),
    }
}

#[allow(clippy::too_many_arguments)]
fn decode_map_entry<'a>(
    buf: &'a [u8],
    key_sc: ProtoScalarType,
    val_ty: &ProtoFieldType,
    schema: &'a ProtoSchema,
    opts: ProtobufOptions,
    depth: usize,
    nodes: &mut usize,
    base_off: usize,
    arena: &mut TypedArena<'a>,
) -> Result<(String, TypedVal<'a>), ProtobufError> {
    let key_ty = ProtoFieldType::Scalar(key_sc);
    let mut k = None;
    let mut v: Option<TypedVal<'a>> = None;
    let mut pos = 0usize;
    while pos < buf.len() {
        let abs_tag = base_off + pos;
        let (fn_num, wt) = read_tag(buf, &mut pos, base_off)?;
        if wt == WIRE_END_GROUP {
            return Err(ProtobufError::InvalidGroup(abs_tag as u64));
        }
        check_nodes(nodes, opts, abs_tag)?;
        match fn_num {
            1 => {
                k = Some(decode_typed_value_by_type(
                    buf, &mut pos, wt, &key_ty, schema, opts, depth, nodes, base_off, abs_tag,
                    arena,
                )?);
            }
            2 => {
                let new_v = decode_typed_value_by_type(
                    buf, &mut pos, wt, val_ty, schema, opts, depth, nodes, base_off, abs_tag, arena,
                )?;
                match (&mut v, new_v, val_ty) {
                    (
                        Some(TypedVal::Msg(old_m)),
                        TypedVal::Msg(new_m),
                        ProtoFieldType::Message(sub_idx),
                    ) => {
                        merge_typed_msg(old_m, new_m, schema, *sub_idx, arena)?;
                    }
                    (slot, nv, _) => *slot = Some(nv),
                }
            }
            _ => match wt {
                WIRE_VARINT => {
                    let _ = read_varint(buf, &mut pos, base_off)?;
                }
                WIRE_I64 => {
                    let _ = read_fixed::<8>(buf, &mut pos, base_off)?;
                }
                WIRE_I32 => {
                    let _ = read_fixed::<4>(buf, &mut pos, base_off)?;
                }
                WIRE_LEN => {
                    let _ = read_len_delimited(buf, &mut pos, opts, base_off)?;
                }
                WIRE_START_GROUP => {
                    let consumed = validate_fields(
                        &buf[pos..],
                        opts,
                        depth + 1,
                        Some(fn_num),
                        nodes,
                        base_off + pos,
                    )?;
                    pos += consumed;
                }
                _ => return Err(ProtobufError::InvalidWireType(abs_tag as u64, wt)),
            },
        }
    }
    let key_val = k.unwrap_or_else(|| default_typed_val(&key_ty, schema));
    let val_val = v.unwrap_or_else(|| default_typed_val(val_ty, schema));
    Ok((typed_val_to_map_key(&key_val), val_val))
}

fn emit_typed_val(
    v: &TypedVal<'_>,
    root: &[u8],
    ty: &ProtoFieldType,
    schema: &ProtoSchema,
    opts: ProtobufOptions,
    arena: &TypedArena<'_>,
    tb: &mut TapeBuilder,
) {
    match v {
        TypedVal::Bool(b) => tb.bool(*b),
        TypedVal::Int(i) => tb.i64(*i),
        TypedVal::Uint(u) => tb.u64(*u),
        TypedVal::Float(f) => tb.f64(*f),
        TypedVal::String(s) => tb.str(s),
        TypedVal::Bytes(b) => tb.bytes(b),
        TypedVal::Msg(m) => {
            if let ProtoFieldType::Message(sub_idx) = ty {
                emit_typed_msg(m, root, schema, *sub_idx, opts, arena, tb);
            } else {
                tb.begin_object();
                tb.end_object();
            }
        }
    }
}

fn emit_typed_msg(
    m: &TypedMsg,
    root: &[u8],
    schema: &ProtoSchema,
    msg_idx: usize,
    opts: ProtobufOptions,
    arena: &TypedArena<'_>,
    tb: &mut TapeBuilder,
) {
    let def: &ProtoMessage = &schema.messages[msg_idx];
    tb.begin_object();
    for (f_idx, field) in def.fields.iter().enumerate() {
        if let ProtoFieldType::Map(_, ref val_ty) = field.ty {
            if let Some(entries) = m.get_map(arena, f_idx) {
                tb.key(&field.name);
                tb.begin_object();
                for (k, v) in entries {
                    tb.key(k);
                    emit_typed_val(v, root, val_ty, schema, opts, arena, tb);
                }
                tb.end_object();
            }
            continue;
        }
        if matches!(field.label, ProtoFieldLabel::Repeated) {
            let mut any = false;
            let mut cur = m.head;
            while cur != NONE {
                let e = &arena.fields[cur as usize];
                if e.field_idx == f_idx {
                    if !any {
                        tb.key(&field.name);
                        tb.begin_array();
                        any = true;
                    }
                    emit_typed_val(&e.val, root, &field.ty, schema, opts, arena, tb);
                }
                cur = e.next;
            }
            if any {
                tb.end_array();
            }
        } else if let Some(first_idx) = m.find_field_entry(arena, f_idx) {
            tb.key(&field.name);
            emit_typed_val(
                &arena.fields[first_idx as usize].val,
                root,
                &field.ty,
                schema,
                opts,
                arena,
                tb,
            );
        } else if opts.emit_defaults
            && let Some(dv) = field_default_val(field, schema)
        {
            tb.key(&field.name);
            emit_typed_val(&dv, root, &field.ty, schema, opts, arena, tb);
        }
    }
    if m.unknown_head != NONE {
        let mut grouped: BTreeMap<u32, Vec<RawVal<'_>>> = BTreeMap::new();
        let mut cur = m.unknown_head;
        while cur != NONE {
            let e = &arena.raw[cur as usize];
            grouped.entry(e.field_num).or_default().push(e.val);
            cur = e.next;
        }
        let mut kbuf = [0u8; 10];
        for (k, vs) in grouped {
            let ks = write_u32_key(k, &mut kbuf);
            if def.field_by_name(ks).is_some() {
                continue;
            }
            tb.key(ks);
            if vs.len() == 1 {
                emit_raw_val(&arena.raw, root, vs[0], tb);
            } else {
                tb.begin_array();
                for v in vs {
                    emit_raw_val(&arena.raw, root, v, tb);
                }
                tb.end_array();
            }
        }
    }
    tb.end_object();
}

/// Encodes a [`TreeTape`] into protobuf wire binary bytes using `schema` and `msg_name`.
pub fn encode_wire_typed(
    tape: &TreeTape<'_>,
    schema: &ProtoSchema,
    msg_name: &str,
) -> Result<Vec<u8>, ProtobufError> {
    encode_wire_typed_with_options(tape, schema, msg_name, ProtobufOptions::default())
}

/// Encodes a [`TreeTape`] into protobuf wire binary bytes using `schema`, `msg_name`, and `opts`.
pub fn encode_wire_typed_with_options(
    tape: &TreeTape<'_>,
    schema: &ProtoSchema,
    msg_name: &str,
    opts: ProtobufOptions,
) -> Result<Vec<u8>, ProtobufError> {
    encode_wire_typed_inner(tape, schema, msg_name, opts, false)
}

fn encode_wire_typed_inner(
    tape: &TreeTape<'_>,
    schema: &ProtoSchema,
    msg_name: &str,
    opts: ProtobufOptions,
    raw_string_bytes: bool,
) -> Result<Vec<u8>, ProtobufError> {
    let msg_idx = schema
        .find_message(msg_name)
        .ok_or_else(|| ProtobufError::UnknownMessage(msg_name.to_string()))?;
    let mut out = Vec::new();
    let mut scratch = Vec::new();
    let mut buf_pool = Vec::new();
    encode_tape_msg(
        tape,
        0,
        schema,
        msg_idx,
        opts,
        raw_string_bytes,
        &mut out,
        &mut scratch,
        &mut buf_pool,
        0,
    )?;
    Ok(out)
}

/// Encodes a [`TreeTape`] with numeric field-number keys into protobuf wire bytes without a schema.
pub fn encode_wire_schemaless(tape: &TreeTape<'_>) -> Result<Vec<u8>, ProtobufError> {
    encode_wire_schemaless_with_options(tape, ProtobufOptions::default())
}

/// Encodes a [`TreeTape`] with numeric field-number keys into protobuf wire bytes under `opts`.
pub fn encode_wire_schemaless_with_options(
    tape: &TreeTape<'_>,
    opts: ProtobufOptions,
) -> Result<Vec<u8>, ProtobufError> {
    let mut out = Vec::new();
    let mut scratch = Vec::new();
    let mut buf_pool = Vec::new();
    encode_tape_schemaless(tape, 0, opts, &mut out, &mut scratch, &mut buf_pool, 0)?;
    Ok(out)
}

#[inline]
fn borrow_pool_buf(pool: &mut Vec<Vec<u8>>) -> Vec<u8> {
    let mut b = pool.pop().unwrap_or_default();
    b.clear();
    b
}

#[inline]
fn return_pool_buf(pool: &mut Vec<Vec<u8>>, buf: Vec<u8>) {
    if pool.len() < 128 {
        pool.push(buf);
    }
}

fn read_tape_str<'a>(
    tape: &'a TreeTape<'_>,
    idx: usize,
    scratch: &'a mut Vec<u8>,
) -> Result<&'a str, ProtobufError> {
    let n = tape.nodes()[idx];
    if (n.flags() & node_flags::NEEDS_DECODE) == 0 {
        let b = tape.raw_bytes(n).unwrap_or(&[]);
        core::str::from_utf8(b).map_err(|_| ProtobufError::InvalidUtf8(0))
    } else {
        scratch.clear();
        tape.decode_string(n, scratch)
            .ok_or_else(|| ProtobufError::EncodeError("missing string bytes".into()))?
            .map_err(|e| ProtobufError::EncodeError(format!("{e:?}")))?;
        core::str::from_utf8(scratch.as_slice()).map_err(|_| ProtobufError::InvalidUtf8(0))
    }
}

fn read_tape_i64(tape: &TreeTape<'_>, idx: usize) -> Result<i64, ProtobufError> {
    let n = tape.nodes()[idx];
    match n.kind() {
        Some(NodeKind::Int) => Ok(n.lo() as i64),
        Some(NodeKind::Uint) => i64::try_from(n.lo())
            .map_err(|_| ProtobufError::EncodeError("unsigned integer overflows i64".into())),
        Some(NodeKind::Number) => {
            let s = tape
                .raw_bytes(n)
                .and_then(|b| core::str::from_utf8(b).ok())
                .ok_or_else(|| ProtobufError::EncodeError("invalid number node".into()))?;
            s.parse::<i64>()
                .map_err(|_| ProtobufError::EncodeError(format!("cannot parse '{s}' as i64")))
        }
        Some(NodeKind::String) => {
            let mut scratch = Vec::new();
            let s = read_tape_str(tape, idx, &mut scratch)?;
            s.parse::<i64>()
                .map_err(|_| ProtobufError::EncodeError(format!("cannot parse '{s}' as i64")))
        }
        _ => Err(ProtobufError::EncodeError("expected integer value".into())),
    }
}

fn read_tape_u64(tape: &TreeTape<'_>, idx: usize) -> Result<u64, ProtobufError> {
    let n = tape.nodes()[idx];
    match n.kind() {
        Some(NodeKind::Uint) => Ok(n.lo()),
        Some(NodeKind::Int) => u64::try_from(n.lo() as i64)
            .map_err(|_| ProtobufError::EncodeError("negative value for unsigned field".into())),
        Some(NodeKind::Number) => {
            let s = tape
                .raw_bytes(n)
                .and_then(|b| core::str::from_utf8(b).ok())
                .ok_or_else(|| ProtobufError::EncodeError("invalid number node".into()))?;
            s.parse::<u64>()
                .map_err(|_| ProtobufError::EncodeError(format!("cannot parse '{s}' as u64")))
        }
        Some(NodeKind::String) => {
            let mut scratch = Vec::new();
            let s = read_tape_str(tape, idx, &mut scratch)?;
            s.parse::<u64>()
                .map_err(|_| ProtobufError::EncodeError(format!("cannot parse '{s}' as u64")))
        }
        _ => Err(ProtobufError::EncodeError(
            "expected unsigned integer".into(),
        )),
    }
}

fn read_tape_f64(tape: &TreeTape<'_>, idx: usize) -> Result<f64, ProtobufError> {
    let n = tape.nodes()[idx];
    match n.kind() {
        Some(NodeKind::Float) => Ok(f64::from_bits(n.lo())),
        Some(NodeKind::Int) => Ok((n.lo() as i64) as f64),
        Some(NodeKind::Uint) => Ok(n.lo() as f64),
        Some(NodeKind::Number) => {
            let s = tape
                .raw_bytes(n)
                .and_then(|b| core::str::from_utf8(b).ok())
                .ok_or_else(|| ProtobufError::EncodeError("invalid number node".into()))?;
            s.parse::<f64>()
                .map_err(|_| ProtobufError::EncodeError(format!("cannot parse '{s}' as f64")))
        }
        _ => Err(ProtobufError::EncodeError("expected float value".into())),
    }
}

/// Checks whether a singular proto3 implicit-presence scalar/enum value should be omitted on wire
/// encode (matches `protoc`: omits `0`, `false`, `""`, `b""`, enum `0`, and `+0.0`, while
/// **preserving** `-0.0`!).
fn is_proto3_default_value(
    tape: &TreeTape<'_>,
    vi: usize,
    ty: &ProtoFieldType,
    schema: &ProtoSchema,
    scratch: &mut Vec<u8>,
) -> Result<bool, ProtobufError> {
    let n = tape.nodes()[vi];
    match ty {
        ProtoFieldType::Scalar(ProtoScalarType::Bool) => Ok(n.kind() == Some(NodeKind::False)),
        ProtoFieldType::Scalar(ProtoScalarType::String) => {
            let s = read_tape_str(tape, vi, scratch)?;
            Ok(s.is_empty())
        }
        ProtoFieldType::Scalar(ProtoScalarType::Bytes) => match n.kind() {
            Some(NodeKind::Bytes) => Ok(tape.raw_bytes(n).unwrap_or(&[]).is_empty()),
            Some(NodeKind::String) => Ok(read_tape_str(tape, vi, scratch)?.is_empty()),
            _ => Ok(false),
        },
        ProtoFieldType::Scalar(ProtoScalarType::Float) => {
            let f = read_tape_f64(tape, vi)? as f32;
            Ok(f.to_bits() == 0)
        }
        ProtoFieldType::Scalar(ProtoScalarType::Double) => {
            let f = read_tape_f64(tape, vi)?;
            Ok(f.to_bits() == 0)
        }
        ProtoFieldType::Scalar(
            ProtoScalarType::Int32
            | ProtoScalarType::Int64
            | ProtoScalarType::Sint32
            | ProtoScalarType::Sint64
            | ProtoScalarType::Sfixed32
            | ProtoScalarType::Sfixed64,
        ) => Ok(read_tape_i64(tape, vi)? == 0),
        ProtoFieldType::Scalar(
            ProtoScalarType::Uint32
            | ProtoScalarType::Uint64
            | ProtoScalarType::Fixed32
            | ProtoScalarType::Fixed64,
        ) => Ok(read_tape_u64(tape, vi)? == 0),
        ProtoFieldType::Enum(e_idx) => {
            let is_zero = match n.kind() {
                Some(NodeKind::String) => {
                    let s = read_tape_str(tape, vi, scratch)?;
                    schema.enums[*e_idx].number_of(s) == Some(0)
                }
                _ => read_tape_i64(tape, vi).ok() == Some(0),
            };
            Ok(is_zero)
        }
        _ => Ok(false),
    }
}

#[allow(clippy::too_many_arguments)]
fn encode_tape_msg(
    tape: &TreeTape<'_>,
    root_idx: usize,
    schema: &ProtoSchema,
    msg_idx: usize,
    opts: ProtobufOptions,
    raw_string_bytes: bool,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
    buf_pool: &mut Vec<Vec<u8>>,
    depth: usize,
) -> Result<(), ProtobufError> {
    if depth > opts.max_depth {
        return Err(ProtobufError::DepthExceeded(root_idx as u64));
    }
    let nodes = tape.nodes();
    if nodes.get(root_idx).and_then(|n| n.kind()) != Some(NodeKind::Object) {
        return Err(ProtobufError::EncodeError(
            "protobuf message must be encoded from an object".into(),
        ));
    }
    let def = &schema.messages[msg_idx];
    let has_required = def
        .fields
        .iter()
        .any(|f| f.label == ProtoFieldLabel::Required);
    let has_oneofs = !def.oneofs.is_empty();
    let mut seen_bits = 0u64;
    let mut seen_overflow: Vec<u32> = Vec::new();

    // If a message declares `oneof` groups, resolve last-wins active field index per oneof.
    let active_oneof: Vec<Option<usize>> = if has_oneofs {
        let mut active = alloc::vec![None; def.oneofs.len()];
        let end = root_idx
            .saturating_add(nodes[root_idx].n() as usize)
            .min(nodes.len());
        let mut ki = root_idx + 1;
        while ki < end {
            let vi = tape.next_sibling(ki);
            if vi >= end {
                break;
            }
            if nodes[vi].kind() != Some(NodeKind::Null) {
                let key = read_tape_str(tape, ki, scratch)?;
                if let Some(f) = def.field_by_name(key)
                    && let Some(oo) = f.oneof_index
                {
                    active[oo] = Some(vi);
                }
            }
            ki = tape.next_sibling(vi);
        }
        active
    } else {
        Vec::new()
    };

    let end = root_idx
        .saturating_add(nodes[root_idx].n() as usize)
        .min(nodes.len());
    let mut ki = root_idx + 1;
    while ki < end {
        let vi = tape.next_sibling(ki);
        if vi >= end {
            break;
        }
        let field_or_unknown = {
            let key = read_tape_str(tape, ki, scratch)?;
            if let Some(f) = def.field_by_name(key) {
                Ok(Some(f))
            } else if opts.preserve_unknown_fields
                && let Ok(num) = key.parse::<u32>()
                && (1..=MAX_FIELD_NUMBER).contains(&num)
            {
                Err(num)
            } else {
                Ok(None)
            }
        };
        match field_or_unknown {
            Ok(Some(field)) => {
                if let Some(oo) = field.oneof_index
                    && active_oneof[oo] != Some(vi)
                {
                    ki = tape.next_sibling(vi);
                    continue;
                }
                if nodes[vi].kind() != Some(NodeKind::Null)
                    && has_required
                    && let Some(pos) = def.fields.iter().position(|f| f.number == field.number)
                {
                    if pos < 64 {
                        seen_bits |= 1u64 << pos;
                    } else {
                        seen_overflow.push(field.number);
                    }
                }
                encode_tape_field(
                    tape,
                    vi,
                    field,
                    schema,
                    opts,
                    raw_string_bytes,
                    out,
                    scratch,
                    buf_pool,
                    depth,
                )?;
            }
            Err(num) => {
                if nodes[vi].kind() == Some(NodeKind::Array) {
                    let aend = vi.saturating_add(nodes[vi].n() as usize).min(nodes.len());
                    let mut ei = vi + 1;
                    while ei < aend {
                        encode_schemaless_val(tape, ei, num, opts, out, scratch, buf_pool, depth)?;
                        ei = tape.next_sibling(ei);
                    }
                } else {
                    encode_schemaless_val(tape, vi, num, opts, out, scratch, buf_pool, depth)?;
                }
            }
            Ok(None) => {}
        }
        ki = tape.next_sibling(vi);
    }

    if has_required {
        for (i, f) in def.fields.iter().enumerate() {
            if f.label == ProtoFieldLabel::Required {
                let seen = if i < 64 {
                    (seen_bits & (1u64 << i)) != 0
                } else {
                    seen_overflow.contains(&f.number)
                };
                if !seen {
                    return Err(ProtobufError::EncodeError(format!(
                        "missing required field '{}'",
                        f.name
                    )));
                }
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn encode_tape_field(
    tape: &TreeTape<'_>,
    vi: usize,
    field: &ProtoField,
    schema: &ProtoSchema,
    opts: ProtobufOptions,
    raw_string_bytes: bool,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
    buf_pool: &mut Vec<Vec<u8>>,
    depth: usize,
) -> Result<(), ProtobufError> {
    let nodes = tape.nodes();
    let vnode = nodes[vi];
    if vnode.kind() == Some(NodeKind::Null) {
        return Ok(());
    }
    if let ProtoFieldType::Map(key_sc, ref val_ty) = field.ty {
        if vnode.kind() != Some(NodeKind::Object) {
            return Err(ProtobufError::EncodeError(format!(
                "map field '{}' expects object",
                field.name
            )));
        }
        let end = vi.saturating_add(vnode.n() as usize).min(nodes.len());
        let mut entry_buf = borrow_pool_buf(buf_pool);
        let mut ki = vi + 1;
        while ki < end {
            let evi = tape.next_sibling(ki);
            if evi >= end {
                break;
            }
            entry_buf.clear();
            {
                let k_str = read_tape_str(tape, ki, scratch)?;
                encode_map_key_str(k_str, key_sc, opts, &mut entry_buf)?;
            }
            encode_single_typed_value(
                tape,
                evi,
                2,
                false,
                val_ty,
                schema,
                opts,
                raw_string_bytes,
                &mut entry_buf,
                scratch,
                buf_pool,
                depth + 1,
            )?;
            write_tag(field.number, WIRE_LEN, out);
            write_len_bytes(&entry_buf, opts, out)?;
            ki = tape.next_sibling(evi);
        }
        return_pool_buf(buf_pool, entry_buf);
        return Ok(());
    }
    if matches!(field.label, ProtoFieldLabel::Repeated) && vnode.kind() == Some(NodeKind::Array) {
        let end = vi.saturating_add(vnode.n() as usize).min(nodes.len());
        if field.is_packed_default() {
            let mut packed = borrow_pool_buf(buf_pool);
            let mut ei = vi + 1;
            while ei < end {
                encode_packed_elem(tape, ei, &field.ty, schema, &mut packed, scratch)?;
                ei = tape.next_sibling(ei);
            }
            if !packed.is_empty() {
                write_tag(field.number, WIRE_LEN, out);
                write_len_bytes(&packed, opts, out)?;
            }
            return_pool_buf(buf_pool, packed);
        } else {
            let mut ei = vi + 1;
            while ei < end {
                encode_single_typed_value(
                    tape,
                    ei,
                    field.number,
                    field.is_group,
                    &field.ty,
                    schema,
                    opts,
                    raw_string_bytes,
                    out,
                    scratch,
                    buf_pool,
                    depth,
                )?;
                ei = tape.next_sibling(ei);
            }
        }
        return Ok(());
    }
    // Proto3 implicit-presence default omission (preserves `-0.0`, `optional`, `oneof`, messages, proto2).
    if !field.has_explicit_presence()
        && is_proto3_default_value(tape, vi, &field.ty, schema, scratch)?
    {
        return Ok(());
    }
    encode_single_typed_value(
        tape,
        vi,
        field.number,
        field.is_group,
        &field.ty,
        schema,
        opts,
        raw_string_bytes,
        out,
        scratch,
        buf_pool,
        depth,
    )
}

/// Scalar wire payload matching [`ProtoScalarType`].
enum ScalarWireVal {
    I64(i64),
    U64(u64),
    F64(f64),
    Bool(bool),
}

/// Encodes a validated scalar value onto `out` in its canonical protobuf wire representation.
fn write_scalar_wire(
    sc: ProtoScalarType,
    val: ScalarWireVal,
    out: &mut Vec<u8>,
) -> Result<(), ProtobufError> {
    let bad = |msg: &str| ProtobufError::EncodeError(msg.into());
    match (sc, val) {
        (ProtoScalarType::Int32, ScalarWireVal::I64(n)) => {
            let v = i32::try_from(n).map_err(|_| bad("value out of int32 range"))?;
            write_uleb128(out, i64::from(v) as u64);
        }
        (ProtoScalarType::Int64, ScalarWireVal::I64(n)) => {
            write_uleb128(out, n as u64);
        }
        (ProtoScalarType::Uint32, ScalarWireVal::U64(n)) => {
            let v = u32::try_from(n).map_err(|_| bad("value out of uint32 range"))?;
            write_uleb128(out, u64::from(v));
        }
        (ProtoScalarType::Uint64, ScalarWireVal::U64(n)) => {
            write_uleb128(out, n);
        }
        (ProtoScalarType::Sint32, ScalarWireVal::I64(n)) => {
            let v = i32::try_from(n).map_err(|_| bad("value out of sint32 range"))?;
            write_uleb128(out, u64::from(zigzag_encode_32(v)));
        }
        (ProtoScalarType::Sint64, ScalarWireVal::I64(n)) => {
            write_uleb128(out, zigzag_encode_64(n));
        }
        (ProtoScalarType::Bool, ScalarWireVal::Bool(b)) => {
            write_uleb128(out, u64::from(b));
        }
        (ProtoScalarType::Fixed32, ScalarWireVal::U64(n)) => {
            let v = u32::try_from(n).map_err(|_| bad("value out of fixed32 range"))?;
            out.extend_from_slice(&v.to_le_bytes());
        }
        (ProtoScalarType::Fixed64, ScalarWireVal::U64(n)) => {
            out.extend_from_slice(&n.to_le_bytes());
        }
        (ProtoScalarType::Sfixed32, ScalarWireVal::I64(n)) => {
            let v = i32::try_from(n).map_err(|_| bad("value out of sfixed32 range"))?;
            out.extend_from_slice(&v.to_le_bytes());
        }
        (ProtoScalarType::Sfixed64, ScalarWireVal::I64(n)) => {
            out.extend_from_slice(&n.to_le_bytes());
        }
        (ProtoScalarType::Float, ScalarWireVal::F64(f)) => {
            out.extend_from_slice(&(f as f32).to_le_bytes());
        }
        (ProtoScalarType::Double, ScalarWireVal::F64(f)) => {
            out.extend_from_slice(&f.to_le_bytes());
        }
        _ => return Err(bad("unsupported scalar wire type")),
    }
    Ok(())
}

fn encode_map_key_str(
    k: &str,
    sc: ProtoScalarType,
    opts: ProtobufOptions,
    out: &mut Vec<u8>,
) -> Result<(), ProtobufError> {
    write_tag(1, sc.wire_type(), out);
    match sc {
        ProtoScalarType::String => write_len_bytes(k.as_bytes(), opts, out),
        ProtoScalarType::Bool => {
            let b = match k {
                "true" => true,
                "false" => false,
                _ => {
                    return Err(ProtobufError::EncodeError(format!(
                        "bad bool map key '{k}'"
                    )));
                }
            };
            write_scalar_wire(sc, ScalarWireVal::Bool(b), out)
        }
        ProtoScalarType::Int32
        | ProtoScalarType::Int64
        | ProtoScalarType::Sint32
        | ProtoScalarType::Sint64
        | ProtoScalarType::Sfixed32
        | ProtoScalarType::Sfixed64 => {
            let v = k
                .parse::<i64>()
                .map_err(|_| ProtobufError::EncodeError(format!("bad signed map key '{k}'")))?;
            write_scalar_wire(sc, ScalarWireVal::I64(v), out)
        }
        ProtoScalarType::Uint32
        | ProtoScalarType::Uint64
        | ProtoScalarType::Fixed32
        | ProtoScalarType::Fixed64 => {
            let v = k
                .parse::<u64>()
                .map_err(|_| ProtobufError::EncodeError(format!("bad unsigned map key '{k}'")))?;
            write_scalar_wire(sc, ScalarWireVal::U64(v), out)
        }
        _ => Err(ProtobufError::EncodeError("invalid map key type".into())),
    }
}

#[allow(clippy::too_many_arguments)]
fn encode_single_typed_value(
    tape: &TreeTape<'_>,
    vi: usize,
    field_num: u32,
    is_group: bool,
    ty: &ProtoFieldType,
    schema: &ProtoSchema,
    opts: ProtobufOptions,
    raw_string_bytes: bool,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
    buf_pool: &mut Vec<Vec<u8>>,
    depth: usize,
) -> Result<(), ProtobufError> {
    match ty {
        ProtoFieldType::Scalar(ProtoScalarType::String) => {
            let s = read_tape_str(tape, vi, scratch)?;
            write_tag(field_num, WIRE_LEN, out);
            write_len_bytes(s.as_bytes(), opts, out)?;
        }
        ProtoFieldType::Scalar(ProtoScalarType::Bytes) => {
            let n = tape.nodes()[vi];
            write_tag(field_num, WIRE_LEN, out);
            match n.kind() {
                Some(NodeKind::Bytes) => {
                    let b = tape.raw_bytes(n).unwrap_or(&[]);
                    write_len_bytes(b, opts, out)?;
                }
                Some(NodeKind::String) => {
                    let s = read_tape_str(tape, vi, scratch)?;
                    if raw_string_bytes {
                        write_len_bytes(s.as_bytes(), opts, out)?;
                    } else {
                        let dec = crate::model::write::decode_base64_bytes(s.as_bytes(), false)
                            .ok_or_else(|| {
                                ProtobufError::EncodeError("invalid base64 for bytes field".into())
                            })?;
                        write_len_bytes(&dec, opts, out)?;
                    }
                }
                _ => {
                    return Err(ProtobufError::EncodeError(
                        "expected bytes or string".into(),
                    ));
                }
            }
        }
        ProtoFieldType::Scalar(sc) => {
            write_tag(field_num, sc.wire_type(), out);
            encode_packed_elem(tape, vi, ty, schema, out, scratch)?;
        }
        ProtoFieldType::Enum(_) => {
            write_tag(field_num, WIRE_VARINT, out);
            encode_packed_elem(tape, vi, ty, schema, out, scratch)?;
        }
        ProtoFieldType::Message(sub_idx) => {
            if is_group {
                write_tag(field_num, WIRE_START_GROUP, out);
                encode_tape_msg(
                    tape,
                    vi,
                    schema,
                    *sub_idx,
                    opts,
                    raw_string_bytes,
                    out,
                    scratch,
                    buf_pool,
                    depth + 1,
                )?;
                write_tag(field_num, WIRE_END_GROUP, out);
            } else {
                let mut sub_buf = borrow_pool_buf(buf_pool);
                encode_tape_msg(
                    tape,
                    vi,
                    schema,
                    *sub_idx,
                    opts,
                    raw_string_bytes,
                    &mut sub_buf,
                    scratch,
                    buf_pool,
                    depth + 1,
                )?;
                write_tag(field_num, WIRE_LEN, out);
                write_len_bytes(&sub_buf, opts, out)?;
                return_pool_buf(buf_pool, sub_buf);
            }
        }
        _ => return Err(ProtobufError::EncodeError("unsupported field type".into())),
    }
    Ok(())
}

fn encode_packed_elem(
    tape: &TreeTape<'_>,
    vi: usize,
    ty: &ProtoFieldType,
    schema: &ProtoSchema,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
) -> Result<(), ProtobufError> {
    match *ty {
        ProtoFieldType::Scalar(
            sc @ (ProtoScalarType::Int32
            | ProtoScalarType::Int64
            | ProtoScalarType::Sint32
            | ProtoScalarType::Sint64
            | ProtoScalarType::Sfixed32
            | ProtoScalarType::Sfixed64),
        ) => write_scalar_wire(sc, ScalarWireVal::I64(read_tape_i64(tape, vi)?), out),
        ProtoFieldType::Scalar(
            sc @ (ProtoScalarType::Uint32
            | ProtoScalarType::Uint64
            | ProtoScalarType::Fixed32
            | ProtoScalarType::Fixed64),
        ) => write_scalar_wire(sc, ScalarWireVal::U64(read_tape_u64(tape, vi)?), out),
        ProtoFieldType::Scalar(ProtoScalarType::Bool) => {
            let b = match tape.nodes()[vi].kind() {
                Some(NodeKind::True) => true,
                Some(NodeKind::False) => false,
                _ => return Err(ProtobufError::EncodeError("expected bool value".into())),
            };
            write_scalar_wire(ProtoScalarType::Bool, ScalarWireVal::Bool(b), out)
        }
        ProtoFieldType::Scalar(sc @ (ProtoScalarType::Float | ProtoScalarType::Double)) => {
            write_scalar_wire(sc, ScalarWireVal::F64(read_tape_f64(tape, vi)?), out)
        }
        ProtoFieldType::Enum(e_idx) => {
            let num = match tape.nodes()[vi].kind() {
                Some(NodeKind::String) => {
                    let s = read_tape_str(tape, vi, scratch)?;
                    schema.enums[e_idx].number_of(s).ok_or_else(|| {
                        ProtobufError::EncodeError(format!(
                            "unknown enum value '{s}' for '{}'",
                            schema.enums[e_idx].name
                        ))
                    })?
                }
                _ => i32::try_from(read_tape_i64(tape, vi)?)
                    .map_err(|_| ProtobufError::EncodeError("enum out of i32 range".into()))?,
            };
            write_uleb128(out, i64::from(num) as u64);
            Ok(())
        }
        _ => Err(ProtobufError::EncodeError("type cannot be packed".into())),
    }
}

fn encode_tape_schemaless(
    tape: &TreeTape<'_>,
    root_idx: usize,
    opts: ProtobufOptions,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
    buf_pool: &mut Vec<Vec<u8>>,
    depth: usize,
) -> Result<(), ProtobufError> {
    if depth > opts.max_depth {
        return Err(ProtobufError::DepthExceeded(root_idx as u64));
    }
    let nodes = tape.nodes();
    if nodes.get(root_idx).and_then(|n| n.kind()) != Some(NodeKind::Object) {
        return Err(ProtobufError::EncodeError(
            "schemaless protobuf encoding requires object with numeric field keys".into(),
        ));
    }
    let end = root_idx
        .saturating_add(nodes[root_idx].n() as usize)
        .min(nodes.len());
    let mut ki = root_idx + 1;
    while ki < end {
        let vi = tape.next_sibling(ki);
        if vi >= end {
            break;
        }
        let field_num = {
            let k_str = read_tape_str(tape, ki, scratch)?;
            k_str
                .parse::<u32>()
                .ok()
                .filter(|&n| (1..=MAX_FIELD_NUMBER).contains(&n))
                .ok_or_else(|| {
                    ProtobufError::EncodeError(format!(
                        "schemaless protobuf requires numeric field key, got '{k_str}'"
                    ))
                })?
        };
        if nodes[vi].kind() == Some(NodeKind::Array) {
            let aend = vi.saturating_add(nodes[vi].n() as usize).min(nodes.len());
            let mut ei = vi + 1;
            while ei < aend {
                encode_schemaless_val(tape, ei, field_num, opts, out, scratch, buf_pool, depth)?;
                ei = tape.next_sibling(ei);
            }
        } else {
            encode_schemaless_val(tape, vi, field_num, opts, out, scratch, buf_pool, depth)?;
        }
        ki = tape.next_sibling(vi);
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn encode_schemaless_val(
    tape: &TreeTape<'_>,
    vi: usize,
    field_num: u32,
    opts: ProtobufOptions,
    out: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
    buf_pool: &mut Vec<Vec<u8>>,
    depth: usize,
) -> Result<(), ProtobufError> {
    let n = tape.nodes()[vi];
    match n.kind() {
        Some(NodeKind::Null) => {}
        Some(NodeKind::False) => {
            write_tag(field_num, WIRE_VARINT, out);
            write_uleb128(out, 0);
        }
        Some(NodeKind::True) => {
            write_tag(field_num, WIRE_VARINT, out);
            write_uleb128(out, 1);
        }
        Some(NodeKind::Int) | Some(NodeKind::Uint) => {
            write_tag(field_num, WIRE_VARINT, out);
            write_uleb128(out, n.lo());
        }
        Some(NodeKind::Float) => {
            write_tag(field_num, WIRE_I64, out);
            out.extend_from_slice(&n.lo().to_le_bytes());
        }
        Some(NodeKind::Number) => {
            let raw = tape
                .raw_bytes(n)
                .and_then(|b| core::str::from_utf8(b).ok())
                .ok_or_else(|| ProtobufError::EncodeError("invalid number node".into()))?;
            if let Ok(i) = raw.parse::<i64>() {
                write_tag(field_num, WIRE_VARINT, out);
                write_uleb128(out, i as u64);
            } else if let Ok(u) = raw.parse::<u64>() {
                write_tag(field_num, WIRE_VARINT, out);
                write_uleb128(out, u);
            } else {
                let f = raw
                    .parse::<f64>()
                    .map_err(|_| ProtobufError::EncodeError("invalid number".into()))?;
                write_tag(field_num, WIRE_I64, out);
                out.extend_from_slice(&f.to_bits().to_le_bytes());
            }
        }
        Some(NodeKind::String) => {
            let s = read_tape_str(tape, vi, scratch)?;
            write_tag(field_num, WIRE_LEN, out);
            write_len_bytes(s.as_bytes(), opts, out)?;
        }
        Some(NodeKind::Bytes) => {
            let b = tape.raw_bytes(n).unwrap_or(&[]);
            write_tag(field_num, WIRE_LEN, out);
            write_len_bytes(b, opts, out)?;
        }
        Some(NodeKind::Object) => {
            let mut sub = borrow_pool_buf(buf_pool);
            encode_tape_schemaless(tape, vi, opts, &mut sub, scratch, buf_pool, depth + 1)?;
            write_tag(field_num, WIRE_LEN, out);
            write_len_bytes(&sub, opts, out)?;
            return_pool_buf(buf_pool, sub);
        }
        _ => {
            return Err(ProtobufError::EncodeError(
                "unsupported value in schemaless protobuf encoding".into(),
            ));
        }
    }
    Ok(())
}

/// Streaming [`FormatWriter`] serializing trees to binary protobuf wire format.
pub struct ProtobufWriter {
    schema: Option<(ProtoSchema, String)>,
    opts: ProtobufOptions,
    raw_string_bytes: bool,
}

impl ProtobufWriter {
    /// Creates a schemaless wire writer (requires numeric field-number object keys).
    #[must_use]
    pub fn new(_opts: WriteOptions) -> Self {
        Self {
            schema: None,
            opts: ProtobufOptions::default(),
            raw_string_bytes: false,
        }
    }

    /// Creates a schema-guided wire writer for `msg_name` inside `schema`.
    #[must_use]
    pub fn with_schema(schema: ProtoSchema, msg_name: String, _opts: WriteOptions) -> Self {
        Self {
            schema: Some((schema, msg_name)),
            opts: ProtobufOptions::default(),
            raw_string_bytes: false,
        }
    }

    /// Treat `NodeKind::String` payloads on `bytes` fields as raw UTF-8 bytes (for Textproto).
    #[doc(hidden)]
    #[must_use]
    pub fn with_raw_string_bytes(mut self, raw: bool) -> Self {
        self.raw_string_bytes = raw;
        self
    }
}

impl FormatWriter for ProtobufWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Protobuf
    }

    fn write_tree(
        &mut self,
        tape: &TreeTape<'_>,
        _facts: Option<&TreeFacts>,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let encoded = match &self.schema {
            Some((schema, msg_name)) => {
                encode_wire_typed_inner(tape, schema, msg_name, self.opts, self.raw_string_bytes)
            }
            None => encode_wire_schemaless_with_options(tape, self.opts),
        }
        .map_err(|e| match e {
            ProtobufError::DepthExceeded(_) => {
                WriteError::UnsupportedValue("protobuf nesting depth exceeded")
            }
            ProtobufError::LimitExceeded(_, msg) => WriteError::UnsupportedValue(msg),
            ProtobufError::InvalidUtf8(_) => {
                WriteError::UnsupportedValue("invalid UTF-8 in protobuf string")
            }
            ProtobufError::UnknownMessage(_) => {
                WriteError::BadOption("unknown protobuf message name")
            }
            ProtobufError::EncodeError(ref msg) if msg.contains("missing required field") => {
                WriteError::UnsupportedValue("missing required protobuf field")
            }
            ProtobufError::EncodeError(ref msg) if msg.contains("numeric field key") => {
                WriteError::UnsupportedValue("schemaless protobuf requires numeric field keys")
            }
            _ => WriteError::UnsupportedValue("failed to encode protobuf wire message"),
        })?;
        out.write_all(&encoded)?;
        Ok(WriteReport {
            bytes_written: encoded.len() as u64,
            ..WriteReport::default()
        })
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        out.flush()?;
        Ok(WriteReport::default())
    }

    #[cfg(feature = "__columnar")]
    fn write_scalar(
        &mut self,
        value: &crate::model::columnar::ScalarValue,
        out: &mut dyn ByteWrite,
    ) -> Result<WriteReport, WriteError> {
        let tape = crate::model::write::scalar_to_tape(value, true)?;
        self.write_tree(&tape, None, out)
    }
}
