//! Unified single-pass TOML 1.0/1.1 parser (`TomlParser<P: TomlModePolicy>`) driving direct
//! zero-CST [`TreeTape`] construction (`TapePolicy`), strict validation (`ValidatePolicy`), and
//! lossless [`crate::model::cst::tree::CstTree`] construction (`CstPolicy` in `parse.rs`),
//! backed by a flat `DomArena` and explicit stacks (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::vec::Vec;
use core::marker::PhantomData;

use crate::model::diag::{CstLimitError, EditError as EE};
use crate::model::{
    DemandSink, NodeKind as NK, NodeRole as NR, SinkAction, TapeSink, TreeTape,
    node_flags as tape_flags,
};

use super::scalar::{
    TomlDateTimeKind, TomlNumber, decode_toml_string, looks_like_datetime, next_utf8_char,
    parse_toml_number, scan_toml_datetime, scan_toml_string,
};
use super::{TomlLimits, TomlParseOptions, TomlSpec};

pub(crate) const NIL: u32 = u32::MAX;
const INDEXED_AFTER: u8 = 16;
const MAX_PROBE: usize = 64;

pub(crate) const MODE_MASK: u8 = 0x03;
pub(crate) const MODE_IMPLICIT: u8 = 0;
pub(crate) const MODE_HEADER: u8 = 1;
pub(crate) const MODE_DOTTED: u8 = 2;
pub(crate) const MODE_SEALED: u8 = 3;
pub(crate) const F_KEY_OWNED: u8 = 1 << 2;
pub(crate) const F_KEY_ASCII: u8 = 1 << 3;
const F_VAL_ASCII: u8 = 1 << 4;

pub(crate) const K_TABLE: u8 = 0;
pub(crate) const K_ARRAY: u8 = 1;
pub(crate) const K_AOT: u8 = 2;
#[cfg(feature = "cst")]
pub(crate) const K_SCALAR_CST: u8 = 3;
const K_TRUE: u8 = 4;
const K_FALSE: u8 = 5;
const K_INT: u8 = 6;
const K_FLOAT: u8 = 7;
const K_STR_SRC: u8 = 8;
const K_STR_OWN: u8 = 9;
const K_DATE: u8 = 10;
const K_TS: u8 = 11;

const C_BARE: u8 = 1;
const C_BASIC: u8 = 2;
const C_LIT: u8 = 4;
const C_TERM: u8 = 8;

const BYTE_CLS: [u8; 256] = {
    let (mut t, mut i) = ([0u8; 256], 0usize);
    while i < 256 {
        let b = i as u8;
        let plain = (b >= 0x20 && b < 0x7F) || b == b'\t';
        t[i] = ((b.is_ascii_alphanumeric() || b == b'_' || b == b'-') as u8 * C_BARE)
            | ((plain && b != b'"' && b != b'\\') as u8 * C_BASIC)
            | ((plain && b != b'\'') as u8 * C_LIT)
            | (matches!(b, b' ' | b'\t' | b'\n' | b'\r' | b'#' | b',' | b']' | b'}') as u8
                * C_TERM);
        i += 1;
    }
    t
};

/// Parses a TOML 1.1 document directly into a zero-copy [`TreeTape`] without building a CST.
pub fn parse_toml_tape(src: &[u8]) -> Result<TreeTape<'_>, EE> {
    parse_toml_tape_with_options(src, &TomlParseOptions::default())
}

/// Parses a TOML document directly into a zero-copy [`TreeTape`] under explicit [`TomlParseOptions`].
pub fn parse_toml_tape_with_options<'a>(
    src: &'a [u8],
    opts: &TomlParseOptions,
) -> Result<TreeTape<'a>, EE> {
    parse_toml_tape_with_options_offset(src, opts).map_err(|(e, _)| e)
}

pub(crate) fn parse_toml_tape_with_options_offset<'a>(
    src: &'a [u8],
    opts: &TomlParseOptions,
) -> Result<TreeTape<'a>, (EE, usize)> {
    parse_toml_tape_with_options_and_seed_offset(src, opts, default_seed(src.len()))
}

/// Parses a TOML document directly into a zero-copy [`TreeTape`] under explicit
/// [`TomlParseOptions`] and a caller-supplied hash `seed`.
pub fn parse_toml_tape_with_options_and_seed<'a>(
    src: &'a [u8],
    opts: &TomlParseOptions,
    seed: u64,
) -> Result<TreeTape<'a>, EE> {
    parse_toml_tape_with_options_and_seed_offset(src, opts, seed).map_err(|(e, _)| e)
}

pub(crate) fn parse_toml_tape_with_options_and_seed_offset<'a>(
    src: &'a [u8],
    opts: &TomlParseOptions,
    seed: u64,
) -> Result<TreeTape<'a>, (EE, usize)> {
    if src.len() > u32::MAX as usize {
        return Err((EE::Limit(CstLimitError::SourceTooLarge), 0));
    }
    let (_, arena) = TomlParser::<TapePolicy<'a>>::new_with_seed(src, opts.spec, opts.limits, seed)
        .parse_with_offset()?;
    emit_tape(src, &arena).map_err(|e| (e, 0))
}

/// Strictly validates raw UTF-8 TOML bytes under explicit [`TomlParseOptions`] without building a CST.
pub fn validate_with_options(src: &[u8], opts: &TomlParseOptions) -> Result<(), EE> {
    validate_with_options_offset(src, opts).map_err(|(e, _)| e)
}

/// Strictly validates raw UTF-8 TOML bytes under explicit [`TomlParseOptions`] and a
/// caller-supplied hash `seed` without building a CST.
pub fn validate_with_options_and_seed(
    src: &[u8],
    opts: &TomlParseOptions,
    seed: u64,
) -> Result<(), EE> {
    validate_with_options_and_seed_offset(src, opts, seed).map_err(|(e, _)| e)
}

pub(crate) fn validate_with_options_offset(
    src: &[u8],
    opts: &TomlParseOptions,
) -> Result<(), (EE, usize)> {
    validate_with_options_and_seed_offset(src, opts, default_seed(src.len()))
}

pub(crate) fn validate_with_options_and_seed_offset(
    src: &[u8],
    opts: &TomlParseOptions,
    seed: u64,
) -> Result<(), (EE, usize)> {
    if src.len() > u32::MAX as usize {
        return Err((EE::Limit(CstLimitError::SourceTooLarge), 0));
    }
    TomlParser::<ValidatePolicy<'_>>::new_with_seed(src, opts.spec, opts.limits, seed)
        .parse_with_offset()
        .map(|_| ())
}

#[inline(always)]
pub(super) const fn default_seed(src_len: usize) -> u64 {
    let x = (src_len as u64) ^ 0x9e37_79b9_7f4a_7c15;
    let x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    let x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}

#[inline(always)]
const fn pack_span(lo: usize, len: usize) -> u64 {
    (lo as u64) | ((len as u64) << 32)
}

#[inline(always)]
const fn ascii_fl(a: bool) -> u16 {
    if a { tape_flags::PURE_ASCII } else { 0 }
}

#[inline(always)]
const fn bloom_mask_bytes(bytes: &[u8]) -> u64 {
    let len = bytes.len();
    if len == 0 {
        return 1;
    }
    let (b0, b1, bm) = (
        bytes[0] as usize,
        bytes[len - 1] as usize,
        bytes[len >> 1] as usize,
    );
    (1u64 << ((b0 ^ (len << 2) ^ (bm >> 1)) & 63))
        | (1u64 << ((b1.wrapping_mul(31) ^ bm ^ len) & 63))
}

#[inline(always)]
const fn slot_hash(p: u32, kh: u64) -> u64 {
    let h = kh ^ (p as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
    (h ^ (h >> 32)).wrapping_mul(0x9e37_79b9_7f4a_7c15)
}

#[inline(always)]
const fn dom_node(parent: u32, key_lo: u32, key_len: u32, kind: u8, flags: u8) -> DomNode {
    DomNode {
        val: 0,
        key_lo,
        key_len,
        parent,
        first: NIL,
        last: NIL,
        next: NIL,
        kind,
        flags,
        count: 0,
        _pad: 0,
    }
}

#[inline(always)]
fn hash_key(bytes: &[u8], seed: u64) -> u64 {
    const K: u64 = 0x517c_c1b7_2722_0a95;
    let mut h: u64 = 0xcbf2_9ce4_8422_2325 ^ seed ^ (bytes.len() as u64);
    let (chunks, rem) = bytes.as_chunks::<8>();
    for c in chunks {
        h = (h.rotate_left(5) ^ u64::from_le_bytes(*c)).wrapping_mul(K);
    }
    for &b in rem {
        h = (h.rotate_left(5) ^ u64::from(b)).wrapping_mul(K);
    }
    h ^= h >> 33;
    h = h.wrapping_mul(0xff51_afd7_ed55_8ccd);
    h ^ (h >> 33)
}

#[inline(always)]
fn place_slot(index: &mut [u64], sh: u64, cid: u32) -> bool {
    let mask = index.len() - 1;
    let mut i = (sh as usize) & mask;
    let mut probes = 0usize;
    while index[i] != 0 {
        probes += 1;
        if probes > MAX_PROBE {
            return false;
        }
        i = (i + 1) & mask;
    }
    index[i] = (sh & 0xFFFF_FFFF_0000_0000) | u64::from(cid + 1);
    true
}

/// Validates and scans a `# ...` TOML comment starting at `src[start] == b'#'`, returning
/// the byte index of the terminating `\n`, `\r\n`, or `src.len()`.
pub(crate) fn scan_comment_end(src: &[u8], start: usize) -> Result<usize, EE> {
    let mut i = start + 1;
    while i < src.len() {
        match src[i] {
            b'\n' => break,
            b'\r' if src.get(i + 1) == Some(&b'\n') => break,
            b if b >= 0x80 => i += next_utf8_char(src, i).ok_or(EE::SyntaxError)?.len_utf8(),
            b if (b >= 0x20 && b != 0x7F) || b == b'\t' => i += 1,
            _ => return Err(EE::SyntaxError),
        }
    }
    Ok(i)
}

#[inline(always)]
fn skip_hws_raw(src: &[u8], pos: &mut usize) {
    while *pos < src.len() && matches!(src[*pos], b' ' | b'\t') {
        *pos += 1;
    }
}

#[inline]
fn eat_eol_raw(src: &[u8], pos: &mut usize) -> Result<bool, EE> {
    match src.get(*pos) {
        Some(&b'\n') => {
            *pos += 1;
            Ok(true)
        }
        Some(&b'\r') if src.get(*pos + 1) == Some(&b'\n') => {
            *pos += 2;
            Ok(true)
        }
        Some(&b'\r') => Err(EE::SyntaxError),
        _ => Ok(false),
    }
}

#[inline]
fn skip_ws_raw(src: &[u8], pos: &mut usize, allow_nl: bool) -> Result<(), EE> {
    loop {
        skip_hws_raw(src, pos);
        if !allow_nl || *pos >= src.len() {
            return Ok(());
        }
        if src[*pos] == b'#' {
            *pos = scan_comment_end(src, *pos)?;
        } else if !eat_eol_raw(src, pos)? {
            return Ok(());
        }
    }
}

#[inline(never)]
fn expect_eol_slow(src: &[u8], pos: &mut usize) -> Result<(), EE> {
    skip_hws_raw(src, pos);
    if src.get(*pos) == Some(&b'#') {
        *pos = scan_comment_end(src, *pos)?;
    }
    (*pos >= src.len() || eat_eol_raw(src, pos)?)
        .then_some(())
        .ok_or(EE::SyntaxError)
}

#[inline(always)]
fn expect_eol_raw(src: &[u8], pos: &mut usize) -> Result<(), EE> {
    if src.get(*pos) == Some(&b'\n') {
        *pos += 1;
        return Ok(());
    }
    expect_eol_slow(src, pos)
}

#[derive(Clone, Copy)]
pub(crate) struct DomNode {
    pub(crate) val: u64,
    pub(crate) key_lo: u32,
    pub(crate) key_len: u32,
    pub(crate) parent: u32,
    pub(crate) first: u32,
    pub(crate) last: u32,
    pub(crate) next: u32,
    pub(crate) kind: u8,
    pub(crate) flags: u8,
    pub(crate) count: u8,
    _pad: u8,
}

#[derive(Clone, Copy)]
pub(crate) struct KeyRef {
    lo: u32,
    len: u32,
    owned: bool,
    ascii: bool,
    bloom: u64,
}

#[derive(Clone, Copy)]
struct ValFrame {
    node: u32,
    is_array: bool,
    expect_comma: bool,
    depth: usize,
}

type FallbackChildIndex = BTreeMap<u32, BTreeMap<Box<[u8]>, u32>>;

pub(crate) struct DomArena {
    pub(crate) nodes: Vec<DomNode>,
    pub(crate) str_buf: Vec<u8>,
    index: Vec<u64>,
    fallback: Option<FallbackChildIndex>,
    indexed: usize,
    hash_seed: u64,
    pub(crate) limits: TomlLimits,
}

impl DomArena {
    pub(crate) fn new_with_seed(src_len: usize, limits: TomlLimits, hash_seed: u64) -> Self {
        let mut cap = (src_len / 24).clamp(16, 1 << 20);
        if limits.max_nodes > 0 {
            cap = cap.min(limits.max_nodes.saturating_add(1));
        }
        let mut nodes = Vec::with_capacity(cap);
        nodes.push(dom_node(NIL, 0, 0, K_TABLE, MODE_HEADER));
        Self {
            nodes,
            str_buf: Vec::new(),
            index: Vec::new(),
            fallback: None,
            indexed: 0,
            hash_seed,
            limits,
        }
    }

    #[inline(always)]
    pub(crate) fn check_depth(&self, d: usize) -> Result<(), EE> {
        (d <= self.limits.max_depth)
            .then_some(())
            .ok_or(EE::Limit(CstLimitError::NodeLimitExceeded))
    }

    #[inline(always)]
    fn slice<'a>(&'a self, src: &'a [u8], lo: u32, len: u32, owned: bool) -> &'a [u8] {
        let (s, e) = (lo as usize, lo as usize + len as usize);
        if owned {
            &self.str_buf[s..e]
        } else {
            &src[s..e]
        }
    }

    #[inline(always)]
    pub(crate) fn key_bytes<'a>(&'a self, src: &'a [u8], nid: u32) -> &'a [u8] {
        let n = &self.nodes[nid as usize];
        self.slice(src, n.key_lo, n.key_len, (n.flags & F_KEY_OWNED) != 0)
    }

    #[cfg(feature = "cst")]
    pub(crate) fn push_owned_key(&mut self, bytes: &[u8]) -> Result<KeyRef, EE> {
        let lo = self.str_buf.len();
        if lo.saturating_add(bytes.len()) > u32::MAX as usize {
            return Err(EE::Limit(CstLimitError::SourceTooLarge));
        }
        self.str_buf.extend_from_slice(bytes);
        Ok(KeyRef {
            lo: lo as u32,
            len: bytes.len() as u32,
            owned: true,
            ascii: bytes.is_ascii(),
            bloom: bloom_mask_bytes(bytes),
        })
    }

    #[cold]
    fn promote_to_fallback(&mut self, src: &[u8]) {
        let mut map: BTreeMap<u32, BTreeMap<Box<[u8]>, u32>> = BTreeMap::new();
        for &slot in &self.index {
            if slot != 0 {
                let id = (slot as u32) - 1;
                let parent = self.nodes[id as usize].parent;
                let kb: Box<[u8]> = self.key_bytes(src, id).into();
                map.entry(parent).or_default().insert(kb, id);
            }
        }
        self.index = Vec::new();
        self.fallback = Some(map);
    }

    #[inline]
    fn insert_index(&mut self, src: &[u8], parent: u32, cid: u32, kh: u64) {
        if self.fallback.is_some() {
            let kb: Box<[u8]> = self.key_bytes(src, cid).into();
            if let Some(map) = &mut self.fallback {
                map.entry(parent).or_default().insert(kb, cid);
            }
            self.indexed += 1;
            return;
        }
        if (self.indexed + 1) * 10 >= self.index.len() * 7 {
            let new_len = if self.index.is_empty() {
                (src.len() / 64).next_power_of_two().clamp(64, 1 << 18)
            } else {
                self.index.len() * 2
            };
            let mut new_index = alloc::vec![0u64; new_len];
            let mut overflowed = false;
            for &slot in &self.index {
                if slot != 0 {
                    let id = (slot as u32) - 1;
                    let sh = slot_hash(
                        self.nodes[id as usize].parent,
                        hash_key(self.key_bytes(src, id), self.hash_seed),
                    );
                    if !place_slot(&mut new_index, sh, id) {
                        overflowed = true;
                        break;
                    }
                }
            }
            if overflowed {
                self.promote_to_fallback(src);
                let kb: Box<[u8]> = self.key_bytes(src, cid).into();
                self.fallback
                    .as_mut()
                    .unwrap()
                    .entry(parent)
                    .or_default()
                    .insert(kb, cid);
                self.indexed += 1;
                return;
            }
            self.index = new_index;
        }
        if !place_slot(&mut self.index, slot_hash(parent, kh), cid) {
            self.promote_to_fallback(src);
            let kb: Box<[u8]> = self.key_bytes(src, cid).into();
            self.fallback
                .as_mut()
                .unwrap()
                .entry(parent)
                .or_default()
                .insert(kb, cid);
        }
        self.indexed += 1;
    }

    pub(crate) fn seal_table(&mut self, root_tbl: u32, scratch: &mut Vec<u32>) {
        scratch.push(root_tbl);
        while let Some(tid) = scratch.pop() {
            let n = &mut self.nodes[tid as usize];
            n.flags = (n.flags & !MODE_MASK) | MODE_SEALED;
            let mut ch = n.first;
            while ch != NIL {
                let c = self.nodes[ch as usize];
                if c.kind == K_TABLE && (c.flags & MODE_MASK) != MODE_SEALED {
                    scratch.push(ch);
                }
                ch = c.next;
            }
        }
    }

    #[inline]
    fn find_child_with_hash(&mut self, src: &[u8], parent: u32, key: KeyRef) -> (Option<u32>, u64) {
        let p = &self.nodes[parent as usize];
        let kb = self.slice(src, key.lo, key.len, key.owned);
        if p.count <= INDEXED_AFTER {
            if (p.val & key.bloom) != key.bloom {
                return (None, 0);
            }
            let mut c = p.first;
            while c != NIL {
                if self.key_bytes(src, c) == kb {
                    return (Some(c), 0);
                }
                c = self.nodes[c as usize].next;
            }
            return (None, 0);
        }
        if let Some(map) = &self.fallback {
            let found = map.get(&parent).and_then(|inner| inner.get(kb).copied());
            return (found, 0);
        }
        let kh = hash_key(kb, self.hash_seed);
        let sh = slot_hash(parent, kh);
        let hi = sh & 0xFFFF_FFFF_0000_0000;
        let mask = self.index.len() - 1;
        let mut i = (sh as usize) & mask;
        let mut probes = 0usize;
        loop {
            let slot = self.index[i];
            if slot == 0 {
                return (None, kh);
            }
            if (slot & 0xFFFF_FFFF_0000_0000) == hi {
                let cid = (slot as u32) - 1;
                if self.nodes[cid as usize].parent == parent && self.key_bytes(src, cid) == kb {
                    return (Some(cid), kh);
                }
            }
            probes += 1;
            if probes > MAX_PROBE {
                self.promote_to_fallback(src);
                let kb2 = self.slice(src, key.lo, key.len, key.owned);
                let found = self
                    .fallback
                    .as_ref()
                    .unwrap()
                    .get(&parent)
                    .and_then(|inner| inner.get(kb2).copied());
                return (found, 0);
            }
            i = (i + 1) & mask;
        }
    }

    pub(crate) fn resolve_dotted(
        &mut self,
        src: &[u8],
        table: u32,
        path: &[KeyRef],
        base_d: usize,
    ) -> Result<(u32, usize), EE> {
        let (&leaf, parents) = path.split_last().ok_or(EE::SyntaxError)?;
        let depth = base_d + path.len();
        self.check_depth(depth)?;
        let mut cur = table;
        for &seg in parents {
            let (found, kh) = self.find_child_with_hash(src, cur, seg);
            cur = match found {
                Some(cid) => {
                    let n = self.nodes[cid as usize];
                    if n.kind != K_TABLE || (n.flags & MODE_MASK) != MODE_DOTTED {
                        return Err(EE::SyntaxError);
                    }
                    cid
                }
                None => self.alloc_node_hashed(src, cur, Some(seg), kh, K_TABLE, MODE_DOTTED)?,
            };
        }
        let (found, kh) = self.find_child_with_hash(src, cur, leaf);
        if found.is_some() {
            return Err(EE::SyntaxError);
        }
        let slot = self.alloc_node_hashed(src, cur, Some(leaf), kh, K_FALSE, 0)?;
        Ok((slot, depth))
    }

    #[inline]
    pub(crate) fn alloc_node(
        &mut self,
        src: &[u8],
        parent: u32,
        key: Option<KeyRef>,
        kind: u8,
        flags: u8,
    ) -> Result<u32, EE> {
        self.alloc_node_hashed(src, parent, key, 0, kind, flags)
    }

    #[inline]
    fn alloc_node_hashed(
        &mut self,
        src: &[u8],
        parent: u32,
        key: Option<KeyRef>,
        known_hash: u64,
        kind: u8,
        flags: u8,
    ) -> Result<u32, EE> {
        let id = self.nodes.len();
        if (self.limits.max_nodes > 0 && id >= self.limits.max_nodes) || id >= NIL as usize {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        let (klo, klen, kf) = key.map_or((0, 0, 0), |k| {
            (
                k.lo,
                k.len,
                (u8::from(k.owned) * F_KEY_OWNED) | (u8::from(k.ascii) * F_KEY_ASCII),
            )
        });
        let id = id as u32;
        self.nodes
            .push(dom_node(parent, klo, klen, kind, flags | kf));
        let p = &mut self.nodes[parent as usize];
        let prev = p.last;
        p.last = id;
        let cnt = p.count;
        if prev == NIL {
            p.first = id;
        } else {
            self.nodes[prev as usize].next = id;
        }
        if let Some(k) = key {
            if cnt < INDEXED_AFTER {
                let p = &mut self.nodes[parent as usize];
                p.count = cnt + 1;
                p.val |= k.bloom;
            } else if cnt == INDEXED_AFTER {
                self.nodes[parent as usize].count = INDEXED_AFTER + 1;
                let mut c = self.nodes[parent as usize].first;
                while c != NIL {
                    let kh = hash_key(self.key_bytes(src, c), self.hash_seed);
                    self.insert_index(src, parent, c, kh);
                    c = self.nodes[c as usize].next;
                }
            } else {
                let kh = if known_hash != 0 {
                    known_hash
                } else {
                    hash_key(self.key_bytes(src, id), self.hash_seed)
                };
                self.insert_index(src, parent, id, kh);
            }
        }
        Ok(id)
    }

    #[inline]
    fn open_table_child(
        &mut self,
        src: &[u8],
        parent: u32,
        leaf: KeyRef,
        depth: usize,
    ) -> Result<u32, EE> {
        self.check_depth(depth)?;
        let (found, kh) = self.find_child_with_hash(src, parent, leaf);
        if let Some(cid) = found {
            let n = &mut self.nodes[cid as usize];
            if n.kind != K_TABLE || (n.flags & MODE_MASK) != MODE_IMPLICIT {
                return Err(EE::SyntaxError);
            }
            n.flags = (n.flags & !MODE_MASK) | MODE_HEADER;
            return Ok(cid);
        }
        self.alloc_node_hashed(src, parent, Some(leaf), kh, K_TABLE, MODE_HEADER)
    }

    fn open_header_with_parent(
        &mut self,
        src: &[u8],
        path: &[KeyRef],
        is_arr: bool,
    ) -> Result<(u32, Option<u32>), EE> {
        let (&last, parents) = path.split_last().ok_or(EE::SyntaxError)?;
        self.check_depth(path.len())?;
        let (mut cur, mut all_tables) = (0u32, true);
        for &seg in parents {
            let (found, kh) = self.find_child_with_hash(src, cur, seg);
            cur = match found {
                Some(cid) => match self.nodes[cid as usize] {
                    n if n.kind == K_TABLE && (n.flags & MODE_MASK) != MODE_SEALED => cid,
                    n if n.kind == K_AOT && n.last != NIL => {
                        all_tables = false;
                        n.last
                    }
                    _ => return Err(EE::SyntaxError),
                },
                None => self.alloc_node_hashed(src, cur, Some(seg), kh, K_TABLE, MODE_IMPLICIT)?,
            };
        }
        if is_arr {
            let (found, kh) = self.find_child_with_hash(src, cur, last);
            let aot = match found {
                Some(cid) if self.nodes[cid as usize].kind == K_AOT => cid,
                Some(_) => return Err(EE::SyntaxError),
                None => self.alloc_node_hashed(src, cur, Some(last), kh, K_AOT, 0)?,
            };
            return Ok((self.alloc_node(src, aot, None, K_TABLE, MODE_HEADER)?, None));
        }
        let cache_parent = (all_tables && !parents.is_empty()).then_some(cur);
        Ok((
            self.open_table_child(src, cur, last, path.len())?,
            cache_parent,
        ))
    }

    #[cfg(feature = "cst")]
    pub(crate) fn open_header(
        &mut self,
        src: &[u8],
        path: &[KeyRef],
        is_arr: bool,
    ) -> Result<u32, EE> {
        self.open_header_with_parent(src, path, is_arr)
            .map(|(id, _)| id)
    }
}

/// Classification of a scanned TOML key segment token (CST-independent).
#[derive(Clone, Copy)]
pub(crate) enum KeyStyle {
    Bare,
    SingleQuoted,
    DoubleQuoted,
}

/// Classification of a scanned TOML scalar value token (CST-independent).
#[derive(Clone, Copy)]
pub(crate) enum ScalarStyle {
    String { lit: bool, multi: bool },
    Bool,
    Number,
    DateTime,
}

/// Structural CST node lifecycle event (no-op in non-CST policies).
#[derive(Clone, Copy)]
pub(crate) enum NodeEv {
    StartDoc(TomlSpec),
    StartEntry(bool),
    StartItem,
    StartKeyPath,
    Finish,
}

pub(crate) mod sealed {
    pub(crate) trait Sealed {}
}

/// Sealed ZST policy specializing [`TomlParser`] for direct [`TreeTape`] construction
/// (`TapePolicy`), strict validation (`ValidatePolicy`), or lossless CST construction (`CstPolicy`).
pub(crate) trait TomlModePolicy: sealed::Sealed + Sized {
    /// `true` when constructing a lossless CST (disables header prefix cache that skips key tokens).
    const IS_CST: bool;
    /// `true` when scalar values must be stored/decoded into `DomArena` for `TreeTape` emission.
    const STORE_SCALARS: bool;

    /// Policy-owned backing sink (`&'a [u8]` for tape/validate, `CstSink` for CST).
    type Sink;
    /// Leading trivia range carried from `collect_lead` to the next emitted token.
    type Lead: Copy;

    /// Returns the immutable UTF-8 source byte slice.
    fn bytes(s: &Self::Sink) -> &[u8];

    #[inline(always)]
    fn node(_s: &mut Self::Sink, _ev: NodeEv) -> Result<(), EE> {
        Ok(())
    }

    #[inline(always)]
    fn finish_doc(_s: &mut Self::Sink, _eof_pos: usize, _lead: Self::Lead) -> Result<(), EE> {
        Ok(())
    }

    fn collect_lead(s: &mut Self::Sink, pos: &mut usize, allow_nl: bool) -> Result<Self::Lead, EE>;

    fn skip_hws(s: &mut Self::Sink, pos: &mut usize) -> Result<(), EE>;

    fn expect_eol(s: &mut Self::Sink, pos: &mut usize) -> Result<(), EE>;

    #[inline(always)]
    fn open_header(
        s: &mut Self::Sink,
        pos: &mut usize,
        is_arr: bool,
        lead: Self::Lead,
    ) -> Result<Self::Lead, EE> {
        *pos += 1 + usize::from(is_arr);
        Self::skip_hws(s, pos)?;
        Ok(lead)
    }

    #[inline(always)]
    fn close_header(s: &mut Self::Sink, pos: &mut usize, is_arr: bool) -> Result<(), EE> {
        *pos += 1 + usize::from(is_arr);
        Self::expect_eol(s, pos)
    }

    #[inline(always)]
    fn emit_key_seg(
        _s: &mut Self::Sink,
        _seg_idx: u32,
        _style: KeyStyle,
        _start: usize,
        _end: usize,
        lead: Self::Lead,
    ) -> Result<Self::Lead, EE> {
        Ok(lead)
    }

    #[inline(always)]
    fn emit_dot(_s: &mut Self::Sink, _dot_pos: usize, lead: Self::Lead) -> Result<Self::Lead, EE> {
        Ok(lead)
    }

    #[inline(always)]
    fn emit_equals(
        s: &mut Self::Sink,
        pos: &mut usize,
        lead: Self::Lead,
    ) -> Result<Self::Lead, EE> {
        *pos += 1;
        Self::skip_hws(s, pos)?;
        Ok(lead)
    }

    #[inline(always)]
    fn finish_scalar(
        s: &mut Self::Sink,
        pos: &mut usize,
        _style: ScalarStyle,
        _start: usize,
        _end: usize,
        _lead: Self::Lead,
        inline_allow_nl: Option<bool>,
    ) -> Result<(), EE> {
        if inline_allow_nl.is_none() {
            Self::expect_eol(s, pos)
        } else {
            Ok(())
        }
    }

    #[inline(always)]
    fn open_container(
        _s: &mut Self::Sink,
        pos: &mut usize,
        _is_array: bool,
        _allow_nl: bool,
        _lead: Self::Lead,
    ) -> Result<(), EE> {
        *pos += 1;
        Ok(())
    }

    #[inline(always)]
    fn on_comma(
        _s: &mut Self::Sink,
        pos: &mut usize,
        _allow_nl: bool,
        _lead: Self::Lead,
    ) -> Result<(), EE> {
        *pos += 1;
        Ok(())
    }

    #[inline(always)]
    fn close_container(
        s: &mut Self::Sink,
        pos: &mut usize,
        _close_child: bool,
        _lead: Self::Lead,
        parent_allow_nl: Option<bool>,
    ) -> Result<(), EE> {
        *pos += 1;
        if parent_allow_nl.is_none() {
            Self::expect_eol(s, pos)
        } else {
            Ok(())
        }
    }
}

struct DirectPolicy<'a, const STORE_SCALARS: bool>(PhantomData<&'a [u8]>);
impl<const STORE_SCALARS: bool> sealed::Sealed for DirectPolicy<'_, STORE_SCALARS> {}

type TapePolicy<'a> = DirectPolicy<'a, true>;
type ValidatePolicy<'a> = DirectPolicy<'a, false>;

impl<'a, const STORE_SCALARS: bool> TomlModePolicy for DirectPolicy<'a, STORE_SCALARS> {
    const IS_CST: bool = false;
    const STORE_SCALARS: bool = STORE_SCALARS;
    type Sink = &'a [u8];
    type Lead = ();

    #[inline(always)]
    fn bytes(s: &Self::Sink) -> &[u8] {
        s
    }

    #[inline(always)]
    fn collect_lead(s: &mut Self::Sink, pos: &mut usize, allow_nl: bool) -> Result<(), EE> {
        if *pos < s.len() {
            let b = s[*pos];
            if b == b' ' || b == b'\t' || (allow_nl && matches!(b, b'\n' | b'\r' | b'#')) {
                skip_ws_raw(s, pos, allow_nl)?;
            }
        }
        Ok(())
    }

    #[inline(always)]
    fn skip_hws(s: &mut Self::Sink, pos: &mut usize) -> Result<(), EE> {
        skip_hws_raw(s, pos);
        Ok(())
    }

    #[inline(always)]
    fn expect_eol(s: &mut Self::Sink, pos: &mut usize) -> Result<(), EE> {
        expect_eol_raw(s, pos)
    }
}

/// Single-pass policy-parameterized TOML 1.0/1.1 parser.
pub(crate) struct TomlParser<P: TomlModePolicy> {
    sink: P::Sink,
    pos: usize,
    spec: TomlSpec,
    arena: DomArena,
    cur_table: u32,
    cur_depth: usize,
    hdr_cache: Option<(usize, usize, usize, u32)>,
    key_path: Vec<KeyRef>,
    stack: Vec<ValFrame>,
    seal_scratch: Vec<u32>,
}

impl<P: TomlModePolicy> TomlParser<P> {
    pub(crate) fn new_with_seed(
        sink: P::Sink,
        spec: TomlSpec,
        limits: TomlLimits,
        hash_seed: u64,
    ) -> Self {
        let src_len = P::bytes(&sink).len();
        Self {
            sink,
            pos: 0,
            spec,
            arena: DomArena::new_with_seed(src_len, limits, hash_seed),
            cur_table: 0,
            cur_depth: 0,
            hdr_cache: None,
            key_path: Vec::with_capacity(4),
            stack: Vec::with_capacity(8),
            seal_scratch: Vec::new(),
        }
    }

    pub(crate) fn parse_with_offset(mut self) -> Result<(P::Sink, DomArena), (EE, usize)> {
        self.parse_document().map_err(|e| (e, self.pos))?;
        Ok((self.sink, self.arena))
    }

    #[inline(never)]
    fn decode_to_buf(&mut self, start: usize, end: usize) -> Result<(u8, u64, u8), EE> {
        let dec = decode_toml_string(&P::bytes(&self.sink)[start..end], self.spec)?;
        let bytes = dec.as_bytes();
        if bytes.len() > crate::model::MAX_SCALAR_LEN {
            return Err(EE::Limit(CstLimitError::SourceTooLarge));
        }
        let lo = self.arena.str_buf.len();
        if lo.saturating_add(bytes.len()) > u32::MAX as usize {
            return Err(EE::Limit(CstLimitError::SourceTooLarge));
        }
        self.arena.str_buf.extend_from_slice(bytes);
        Ok((
            K_STR_OWN,
            pack_span(lo, bytes.len()),
            u8::from(bytes.is_ascii()) * F_VAL_ASCII,
        ))
    }

    #[inline(never)]
    fn scan_single_line_slow(
        &mut self,
        start: usize,
        mut i: usize,
        lit: bool,
        decode: bool,
    ) -> Result<(u8, u64, u8), EE> {
        let s = P::bytes(&self.sink);
        let cs = start + 1;
        let q = if lit { b'\'' } else { b'"' };
        let mask = if lit { C_LIT } else { C_BASIC };
        let mut ascii = true;
        while i < s.len() {
            match s[i] {
                b if b == q => {
                    if i - cs > crate::model::MAX_SCALAR_LEN {
                        return Err(EE::Limit(CstLimitError::SourceTooLarge));
                    }
                    self.pos = i + 1;
                    return Ok((
                        K_STR_SRC,
                        pack_span(cs, i - cs),
                        u8::from(ascii) * F_VAL_ASCII,
                    ));
                }
                b'\\' if !lit => {
                    let end = scan_toml_string(s, start, false, false, self.spec)?;
                    self.pos = end;
                    if decode {
                        return self.decode_to_buf(start, end);
                    }
                    if end.saturating_sub(cs + 1) > crate::model::MAX_SCALAR_LEN
                        && decode_toml_string(&s[start..end], self.spec)?.len()
                            > crate::model::MAX_SCALAR_LEN
                    {
                        return Err(EE::Limit(CstLimitError::SourceTooLarge));
                    }
                    return Ok((K_FALSE, 0, 0));
                }
                b if b >= 0x80 => {
                    ascii = false;
                    i += next_utf8_char(s, i).ok_or(EE::SyntaxError)?.len_utf8();
                }
                b if (BYTE_CLS[b as usize] & mask) != 0 => i += 1,
                _ => return Err(EE::SyntaxError),
            }
        }
        Err(EE::SyntaxError)
    }

    #[inline(always)]
    fn scan_single_line_string<const DECODE: bool>(
        &mut self,
        start: usize,
        lit: bool,
    ) -> Result<(u8, u64, u8), EE> {
        let s = P::bytes(&self.sink);
        let cs = start + 1;
        let q = if lit { b'\'' } else { b'"' };
        let mask = if lit { C_LIT } else { C_BASIC };
        let mut i = cs;
        if !lit {
            i = cs + crate::kern::write::find_json_escape_ascii(&s[cs..], b'"');
            if i < s.len() && s[i] == b'"' {
                if i - cs > crate::model::MAX_SCALAR_LEN {
                    return Err(EE::Limit(CstLimitError::SourceTooLarge));
                }
                self.pos = i + 1;
                return Ok((K_STR_SRC, pack_span(cs, i - cs), F_VAL_ASCII));
            }
            return self.scan_single_line_slow(start, i, false, DECODE);
        }
        while i < s.len() && (BYTE_CLS[s[i] as usize] & mask) != 0 {
            i += 1;
        }
        if i < s.len() && s[i] == q {
            if i - cs > crate::model::MAX_SCALAR_LEN {
                return Err(EE::Limit(CstLimitError::SourceTooLarge));
            }
            self.pos = i + 1;
            return Ok((K_STR_SRC, pack_span(cs, i - cs), F_VAL_ASCII));
        }
        self.scan_single_line_slow(start, i, lit, DECODE)
    }

    #[inline(always)]
    fn scan_key_seg(&mut self) -> Result<(KeyRef, KeyStyle, usize, usize), EE> {
        let s = P::bytes(&self.sink);
        let start = self.pos;
        let b = *s.get(start).ok_or(EE::SyntaxError)?;
        if (BYTE_CLS[b as usize] & C_BARE) != 0 {
            let mut i = start + 1;
            while i < s.len() && (BYTE_CLS[s[i] as usize] & C_BARE) != 0 {
                i += 1;
            }
            if i - start > crate::model::MAX_SCALAR_LEN {
                return Err(EE::Limit(CstLimitError::SourceTooLarge));
            }
            self.pos = i;
            let key = KeyRef {
                lo: start as u32,
                len: (i - start) as u32,
                owned: false,
                ascii: true,
                bloom: bloom_mask_bytes(&s[start..i]),
            };
            return Ok((key, KeyStyle::Bare, start, i));
        }
        if b == b'"' || b == b'\'' {
            let lit = b == b'\'';
            if s.get(start..start + 3) == Some(if lit { b"'''" } else { b"\"\"\"" }) {
                return Err(EE::SyntaxError);
            }
            let (kind, val, fl) = self.scan_single_line_string::<true>(start, lit)?;
            let end = self.pos;
            let (lo, len, owned) = (val as u32, (val >> 32) as u32, kind == K_STR_OWN);
            let bloom = bloom_mask_bytes(self.arena.slice(P::bytes(&self.sink), lo, len, owned));
            let key = KeyRef {
                lo,
                len,
                owned,
                ascii: (fl & F_VAL_ASCII) != 0,
                bloom,
            };
            let style = if lit {
                KeyStyle::SingleQuoted
            } else {
                KeyStyle::DoubleQuoted
            };
            return Ok((key, style, start, end));
        }
        Err(EE::SyntaxError)
    }

    fn scan_rest_key_path(
        &mut self,
        first: KeyRef,
        mut lead: P::Lead,
        base_d: usize,
    ) -> Result<usize, EE> {
        self.key_path.clear();
        self.key_path.push(first);
        let mut last_dot_end = 0usize;
        let mut seg_idx = 1u32;
        while P::bytes(&self.sink).get(self.pos) == Some(&b'.') {
            self.arena
                .check_depth(base_d.saturating_add(self.key_path.len() + 1))?;
            let dp = self.pos;
            self.pos += 1;
            P::skip_hws(&mut self.sink, &mut self.pos)?;
            lead = P::emit_dot(&mut self.sink, dp, lead)?;
            last_dot_end = self.pos;
            let (k, style, s, e) = self.scan_key_seg()?;
            P::skip_hws(&mut self.sink, &mut self.pos)?;
            lead = P::emit_key_seg(&mut self.sink, seg_idx, style, s, e, lead)?;
            self.key_path.push(k);
            seg_idx += 1;
        }
        Ok(last_dot_end)
    }

    #[inline(always)]
    fn parse_entry_head(
        &mut self,
        table: u32,
        base_d: usize,
        lead: P::Lead,
    ) -> Result<(u32, usize, P::Lead), EE> {
        P::node(&mut self.sink, NodeEv::StartKeyPath)?;
        let (first, first_style, s0, e0) = self.scan_key_seg()?;
        P::skip_hws(&mut self.sink, &mut self.pos)?;
        let lead = P::emit_key_seg(&mut self.sink, 0, first_style, s0, e0, lead)?;
        if P::bytes(&self.sink).get(self.pos) == Some(&b'=') {
            P::node(&mut self.sink, NodeEv::Finish)?;
            let val_lead = P::emit_equals(&mut self.sink, &mut self.pos, lead)?;
            let depth = base_d + 1;
            self.arena.check_depth(depth)?;
            let src = P::bytes(&self.sink);
            let (found, kh) = self.arena.find_child_with_hash(src, table, first);
            if found.is_some() {
                return Err(EE::SyntaxError);
            }
            let slot = self
                .arena
                .alloc_node_hashed(src, table, Some(first), kh, K_FALSE, 0)?;
            return Ok((slot, depth, val_lead));
        }
        let _ = self.scan_rest_key_path(first, lead, base_d)?;
        P::node(&mut self.sink, NodeEv::Finish)?;
        if P::bytes(&self.sink).get(self.pos) != Some(&b'=') {
            return Err(EE::SyntaxError);
        }
        let val_lead = P::emit_equals(&mut self.sink, &mut self.pos, lead)?;
        let (slot, depth) =
            self.arena
                .resolve_dotted(P::bytes(&self.sink), table, &self.key_path, base_d)?;
        Ok((slot, depth, val_lead))
    }

    fn scan_number_slow(&mut self, slot: u32, start: usize) -> Result<(), EE> {
        let s = P::bytes(&self.sink);
        let mut e = start;
        while e < s.len() && (BYTE_CLS[s[e] as usize] & C_TERM) == 0 {
            e += 1;
        }
        let num = parse_toml_number(&s[start..e])?;
        if P::STORE_SCALARS {
            let n = &mut self.arena.nodes[slot as usize];
            match num {
                TomlNumber::Int(v, _) => (n.kind, n.val) = (K_INT, v as u64),
                TomlNumber::Float(f) => (n.kind, n.val) = (K_FLOAT, f.to_bits()),
            }
        }
        self.pos = e;
        Ok(())
    }

    #[inline(never)]
    fn scan_datetime_into(&mut self, slot: u32, start: usize) -> Result<(), EE> {
        let (end, dt) = scan_toml_datetime(P::bytes(&self.sink), start, self.spec)?;
        self.pos = end;
        if matches!(dt.kind, TomlDateTimeKind::LocalTime)
            && end - start > crate::model::MAX_SCALAR_LEN
        {
            return Err(EE::Limit(CstLimitError::SourceTooLarge));
        }
        if P::STORE_SCALARS {
            let n = &mut self.arena.nodes[slot as usize];
            match dt.kind {
                TomlDateTimeKind::LocalDate => {
                    (n.kind, n.val) = (K_DATE, i64::from(dt.days) as u64)
                }
                TomlDateTimeKind::OffsetDateTime | TomlDateTimeKind::LocalDateTime => {
                    (n.kind, n.val, n.first) = (
                        K_TS,
                        dt.ticks as u64,
                        (u32::from(dt.unit) << 16) | u32::from(dt.tz_id),
                    );
                }
                TomlDateTimeKind::LocalTime => {
                    (n.kind, n.val) = (K_STR_SRC, pack_span(start, end - start));
                    n.flags |= F_VAL_ASCII;
                }
            }
        }
        Ok(())
    }

    #[inline(always)]
    fn scan_scalar_into<const TOP_LEVEL: bool>(
        &mut self,
        slot: u32,
        lead: P::Lead,
        inline_allow_nl: bool,
    ) -> Result<(), EE> {
        let s = P::bytes(&self.sink);
        let start = self.pos;
        let b = *s.get(start).ok_or(EE::SyntaxError)?;
        let style = match b {
            b'"' | b'\'' => {
                let lit = b == b'\'';
                let tri: &[u8] = if lit { b"'''" } else { b"\"\"\"" };
                let multi = s.get(start..start + 3) == Some(tri);
                if multi {
                    let end = scan_toml_string(s, start, lit, true, self.spec)?;
                    self.pos = end;
                    if P::STORE_SCALARS {
                        let (kind, val, fl) = self.decode_to_buf(start, end)?;
                        let n = &mut self.arena.nodes[slot as usize];
                        (n.kind, n.val) = (kind, val);
                        n.flags |= fl;
                    } else if end.saturating_sub(start + 6) > crate::model::MAX_SCALAR_LEN
                        && decode_toml_string(&s[start..end], self.spec)?.len()
                            > crate::model::MAX_SCALAR_LEN
                    {
                        return Err(EE::Limit(CstLimitError::SourceTooLarge));
                    }
                } else {
                    let (kind, val, fl) = if P::STORE_SCALARS {
                        self.scan_single_line_string::<true>(start, lit)?
                    } else {
                        self.scan_single_line_string::<false>(start, lit)?
                    };
                    if P::STORE_SCALARS {
                        let n = &mut self.arena.nodes[slot as usize];
                        (n.kind, n.val) = (kind, val);
                        n.flags |= fl;
                    }
                }
                let s = P::bytes(&self.sink);
                if self.pos < s.len() && (BYTE_CLS[s[self.pos] as usize] & C_TERM) == 0 {
                    return Err(EE::SyntaxError);
                }
                ScalarStyle::String { lit, multi }
            }
            b't' | b'f' => {
                let w: &[u8] = if b == b't' { b"true" } else { b"false" };
                let end = start + w.len();
                if s.get(start..end) != Some(w)
                    || (end < s.len() && (BYTE_CLS[s[end] as usize] & C_TERM) == 0)
                {
                    return Err(EE::SyntaxError);
                }
                self.pos = end;
                if P::STORE_SCALARS {
                    self.arena.nodes[slot as usize].kind = if b == b't' { K_TRUE } else { K_FALSE };
                }
                ScalarStyle::Bool
            }
            b'0'..=b'9' => {
                let (mut i, mut acc) = (start + 1, u64::from(b - b'0'));
                if b > b'0' {
                    while i < s.len() && s[i].is_ascii_digit() && i - start < 18 {
                        acc = acc * 10 + u64::from(s[i] - b'0');
                        i += 1;
                    }
                }
                if i >= s.len() || (BYTE_CLS[s[i] as usize] & C_TERM) != 0 {
                    self.pos = i;
                    if P::STORE_SCALARS {
                        let n = &mut self.arena.nodes[slot as usize];
                        (n.kind, n.val) = (K_INT, acc);
                    }
                    ScalarStyle::Number
                } else {
                    let mut fast_float = false;
                    if s[i] == b'.' && i - start <= 15 {
                        let (mut j, mut digits, mut mant) = (i + 1, i - start, acc);
                        while j < s.len() && s[j].is_ascii_digit() && digits < 15 {
                            mant = mant * 10 + u64::from(s[j] - b'0');
                            j += 1;
                            digits += 1;
                        }
                        let frac = j - (i + 1);
                        if frac > 0 && (j >= s.len() || (BYTE_CLS[s[j] as usize] & C_TERM) != 0) {
                            const POW10: [f64; 16] = [
                                1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12,
                                1e13, 1e14, 1e15,
                            ];
                            self.pos = j;
                            if P::STORE_SCALARS {
                                let n = &mut self.arena.nodes[slot as usize];
                                (n.kind, n.val) =
                                    (K_FLOAT, ((mant as f64) / POW10[frac]).to_bits());
                            }
                            fast_float = true;
                        }
                    }
                    if fast_float {
                        ScalarStyle::Number
                    } else if looks_like_datetime(s, start) {
                        self.scan_datetime_into(slot, start)?;
                        ScalarStyle::DateTime
                    } else {
                        self.scan_number_slow(slot, start)?;
                        ScalarStyle::Number
                    }
                }
            }
            b'+' | b'-' | b'i' | b'n' => {
                self.scan_number_slow(slot, start)?;
                ScalarStyle::Number
            }
            _ => return Err(EE::SyntaxError),
        };
        let end = self.pos;
        P::finish_scalar(
            &mut self.sink,
            &mut self.pos,
            style,
            start,
            end,
            lead,
            if TOP_LEVEL {
                None
            } else {
                Some(inline_allow_nl)
            },
        )
    }

    fn parse_document(&mut self) -> Result<(), EE> {
        P::node(&mut self.sink, NodeEv::StartDoc(self.spec))?;
        loop {
            let lead = P::collect_lead(&mut self.sink, &mut self.pos, true)?;
            let src = P::bytes(&self.sink);
            if self.pos >= src.len() {
                let eof = self.pos;
                P::finish_doc(&mut self.sink, eof, lead)?;
                return Ok(());
            }
            if src[self.pos] == b'[' {
                let is_arr = src.get(self.pos + 1) == Some(&b'[');
                let hdr_start = self.pos + 1 + usize::from(is_arr);
                if !P::IS_CST
                    && !is_arr
                    && let Some((plo, plen, pdepth, pid)) = self.hdr_cache
                    && src.get(hdr_start..hdr_start + plen) == Some(&src[plo..plo + plen])
                {
                    let seg_start = hdr_start + plen;
                    if let Some(&b0) = src.get(seg_start)
                        && (BYTE_CLS[b0 as usize] & C_BARE) != 0
                    {
                        let mut seg_end = seg_start + 1;
                        while seg_end < src.len() && (BYTE_CLS[src[seg_end] as usize] & C_BARE) != 0
                        {
                            seg_end += 1;
                        }
                        if src.get(seg_end) == Some(&b']') {
                            if seg_end - seg_start > crate::model::MAX_SCALAR_LEN {
                                return Err(EE::Limit(CstLimitError::SourceTooLarge));
                            }
                            let leaf = KeyRef {
                                lo: seg_start as u32,
                                len: (seg_end - seg_start) as u32,
                                owned: false,
                                ascii: true,
                                bloom: bloom_mask_bytes(&src[seg_start..seg_end]),
                            };
                            self.pos = seg_end + 1;
                            P::expect_eol(&mut self.sink, &mut self.pos)?;
                            self.cur_table = self.arena.open_table_child(
                                P::bytes(&self.sink),
                                pid,
                                leaf,
                                pdepth + 1,
                            )?;
                            self.cur_depth = pdepth + 1;
                            continue;
                        }
                    }
                }
                let lead = P::open_header(&mut self.sink, &mut self.pos, is_arr, lead)?;
                P::node(&mut self.sink, NodeEv::StartKeyPath)?;
                let (first, first_style, s0, e0) = self.scan_key_seg()?;
                P::skip_hws(&mut self.sink, &mut self.pos)?;
                let lead = P::emit_key_seg(&mut self.sink, 0, first_style, s0, e0, lead)?;
                let last_dot_end = self.scan_rest_key_path(first, lead, 0)?;
                P::node(&mut self.sink, NodeEv::Finish)?;
                let want: &[u8] = if is_arr { b"]]" } else { b"]" };
                if P::bytes(&self.sink).get(self.pos..self.pos + want.len()) != Some(want) {
                    return Err(EE::SyntaxError);
                }
                P::close_header(&mut self.sink, &mut self.pos, is_arr)?;
                let (tbl, cache_parent) = self.arena.open_header_with_parent(
                    P::bytes(&self.sink),
                    &self.key_path,
                    is_arr,
                )?;
                self.cur_table = tbl;
                self.cur_depth = self.key_path.len();
                if !P::IS_CST
                    && let Some(pid) = cache_parent
                    && last_dot_end > hdr_start
                {
                    self.hdr_cache = Some((
                        hdr_start,
                        last_dot_end - hdr_start,
                        self.key_path.len() - 1,
                        pid,
                    ));
                }
            } else {
                P::node(&mut self.sink, NodeEv::StartEntry(false))?;
                let (slot, depth, val_lead) =
                    self.parse_entry_head(self.cur_table, self.cur_depth, lead)?;
                let b = *P::bytes(&self.sink).get(self.pos).ok_or(EE::SyntaxError)?;
                if b != b'[' && b != b'{' {
                    self.scan_scalar_into::<true>(slot, val_lead, false)?;
                } else {
                    self.parse_container_value(slot, depth, val_lead)?;
                }
                P::node(&mut self.sink, NodeEv::Finish)?;
            }
        }
    }

    #[inline(always)]
    fn close_inline_frame(&mut self, close_child: bool, lead: P::Lead) -> Result<(), EE> {
        let top = self.stack.pop().unwrap();
        if !top.is_array {
            self.arena.seal_table(top.node, &mut self.seal_scratch);
        }
        let parent_allow_nl = self.stack.last().map(|p| p.is_array || self.spec.is_v11());
        P::close_container(
            &mut self.sink,
            &mut self.pos,
            close_child,
            lead,
            parent_allow_nl,
        )?;
        if let Some(p) = self.stack.last_mut() {
            p.expect_comma = true;
        }
        Ok(())
    }

    fn parse_container_value(
        &mut self,
        mut slot: u32,
        mut depth: usize,
        mut lead: P::Lead,
    ) -> Result<(), EE> {
        self.stack.clear();
        loop {
            let b = *P::bytes(&self.sink).get(self.pos).ok_or(EE::SyntaxError)?;
            if b == b'[' || b == b'{' {
                let is_array = b == b'[';
                self.arena.check_depth(depth.max(self.stack.len() + 1))?;
                let allow_nl = is_array || self.spec.is_v11();
                P::open_container(&mut self.sink, &mut self.pos, is_array, allow_nl, lead)?;
                let n = &mut self.arena.nodes[slot as usize];
                n.kind = if is_array { K_ARRAY } else { K_TABLE };
                if !is_array {
                    n.flags = (n.flags & !MODE_MASK) | MODE_HEADER;
                }
                self.stack.push(ValFrame {
                    node: slot,
                    is_array,
                    expect_comma: false,
                    depth,
                });
            } else {
                self.arena.check_depth(depth)?;
                let top = *self.stack.last().unwrap();
                let allow_nl = top.is_array || self.spec.is_v11();
                self.scan_scalar_into::<false>(slot, lead, allow_nl)?;
                self.stack.last_mut().unwrap().expect_comma = true;
            }
            loop {
                let Some(&top) = self.stack.last() else {
                    return Ok(());
                };
                let allow_nl = top.is_array || self.spec.is_v11();
                let close_ch = if top.is_array { b']' } else { b'}' };
                lead = P::collect_lead(&mut self.sink, &mut self.pos, allow_nl)?;
                let c = *P::bytes(&self.sink).get(self.pos).ok_or(EE::SyntaxError)?;
                if top.expect_comma {
                    if c == b',' {
                        P::on_comma(&mut self.sink, &mut self.pos, allow_nl, lead)?;
                        lead = P::collect_lead(&mut self.sink, &mut self.pos, allow_nl)?;
                        let nc = *P::bytes(&self.sink).get(self.pos).ok_or(EE::SyntaxError)?;
                        if nc == close_ch {
                            if !top.is_array && !self.spec.is_v11() {
                                return Err(EE::SyntaxError);
                            }
                            self.close_inline_frame(false, lead)?;
                            continue;
                        }
                        if nc == b',' {
                            return Err(EE::SyntaxError);
                        }
                    } else if c == close_ch {
                        self.close_inline_frame(true, lead)?;
                        continue;
                    } else {
                        return Err(EE::SyntaxError);
                    }
                } else if c == close_ch {
                    self.close_inline_frame(false, lead)?;
                    continue;
                } else if c == b',' {
                    return Err(EE::SyntaxError);
                }
                (slot, depth, lead) = if top.is_array {
                    P::node(&mut self.sink, NodeEv::StartItem)?;
                    (
                        self.arena
                            .alloc_node(P::bytes(&self.sink), top.node, None, K_FALSE, 0)?,
                        top.depth + 1,
                        lead,
                    )
                } else {
                    P::node(&mut self.sink, NodeEv::StartEntry(true))?;
                    self.parse_entry_head(top.node, top.depth, lead)?
                };
                break;
            }
        }
    }
}

fn emit_tape<'a>(src: &'a [u8], arena: &DomArena) -> Result<TreeTape<'a>, EE> {
    let (nodes, sb) = (&arena.nodes, &arena.str_buf);
    let mut sink = TapeSink::with_capacity(src, nodes.len().saturating_mul(2));
    let mut r = sink.init_regs();
    macro_rules! step {
        ($e:expr) => {{
            let (nr, a) = $e;
            r = nr;
            if a == SinkAction::Abort {
                return Err(EE::InvalidResult);
            }
        }};
    }
    step!(sink.on_open(r, 0, NK::Object, NR::Value));
    let mut st: Vec<(bool, u32)> = Vec::with_capacity(16);
    st.push((true, nodes[0].first));
    while let Some(&mut (is_tbl, ref mut next)) = st.last_mut() {
        let cur = *next;
        if cur == NIL {
            let nk = if is_tbl { NK::Object } else { NK::Array };
            st.pop();
            step!(sink.on_close(r, 0, nk));
            continue;
        }
        let n = &nodes[cur as usize];
        *next = n.next;
        if is_tbl {
            let (kf, lo, len) = (ascii_fl((n.flags & F_KEY_ASCII) != 0), n.key_lo, n.key_len);
            if (n.flags & F_KEY_OWNED) == 0 {
                step!(sink.on_scalar(r, u64::from(lo), len, NK::String, NR::Key, kf));
            } else {
                let ks = &sb[lo as usize..lo as usize + len as usize];
                step!(sink.on_scalar_bytes(r, ks, NK::String, NR::Key, kf));
            }
        }
        let vf = ascii_fl((n.flags & F_VAL_ASCII) != 0);
        match n.kind {
            K_TABLE => {
                step!(sink.on_open(r, 0, NK::Object, NR::Value));
                st.push((true, n.first));
            }
            K_ARRAY | K_AOT => {
                step!(sink.on_open(r, 0, NK::Array, NR::Value));
                st.push((false, n.first));
            }
            K_TRUE => step!(sink.on_scalar(r, 0, 0, NK::True, NR::Value, 0)),
            K_FALSE => step!(sink.on_scalar(r, 0, 0, NK::False, NR::Value, 0)),
            K_INT => step!(sink.on_typed_scalar(r, n.val, 0, NK::Int, NR::Value, 0)),
            K_FLOAT => step!(sink.on_typed_scalar(r, n.val, 0, NK::Float, NR::Value, 0)),
            K_STR_SRC => {
                let (lo, len) = (n.val & 0xFFFF_FFFF, (n.val >> 32) as u32);
                step!(sink.on_scalar(r, lo, len, NK::String, NR::Value, vf));
            }
            K_STR_OWN => {
                let (lo, len) = ((n.val & 0xFFFF_FFFF) as usize, (n.val >> 32) as usize);
                step!(sink.on_scalar_bytes(r, &sb[lo..lo + len], NK::String, NR::Value, vf));
            }
            K_DATE => step!(sink.on_typed_scalar(r, n.val, 0, NK::Date32, NR::Value, 0)),
            K_TS => step!(sink.on_typed_scalar(r, n.val, n.first, NK::Timestamp64, NR::Value, 0)),
            _ => return Err(EE::InvalidResult),
        }
    }
    sink.finish_regs(r);
    sink.finish(src.len() as u64).map_err(|_| EE::InvalidResult)
}
