//! Crate-internal `TreeTape` builder implementing `DemandSink`.

#[cfg(feature = "fmt-xml")]
use alloc::sync::Arc;
use alloc::vec::Vec;
use core::mem::{MaybeUninit, size_of};

use super::{
    ChildCount, DemandSink, INLINE_DEPTH, MAX_SCALAR_LEN, Node, NodeKind, NodeRole, ParseError,
    ParseErrorKind, SinkAction, TreeTape, default_close_array_run, default_close_inline_run,
    default_open_array_run, node_flags,
};

/// Register-resident cursor state for `TapeSink`, passed by value so raw `Node` stores do not
/// alias cursor fields.
///
/// `top` packs `(open_idx << 32) | children`:
/// - `children` (low 32 bits) counts direct values in the active container.
/// - `wrapping_add(1)` cannot carry into `open_idx` because every emitted child allocates a node
///   and total nodes are bounded by `MAX_TAPE_NODES <= u32::MAX`.
#[derive(Clone, Copy)]
pub(crate) struct TapeRegs {
    out: *mut Node,
    top: u64,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TapeFailure {
    None,
    NodeLimit,
    OutOfMemory,
}

/// Format-agnostic `TreeTape<'src>` builder supporting source-backed spans, arena-backed
/// `on_scalar_bytes`, inline `on_typed_scalar`, and stack-allocated depth up to `INLINE_DEPTH`
/// with cold heap spill for deeper nesting.
pub(crate) struct TapeSink<'src> {
    base: *mut Node,
    out_end: *mut Node,
    len: usize,
    max_nodes: usize,
    depth: usize,
    failure: TapeFailure,
    tape: TreeTape<'src>,
    frames: [MaybeUninit<u64>; INLINE_DEPTH],
    frames_overflow: Vec<u64>,
}

// Maximum nodes addressable by both `u32` `NodeIdx` and `Vec<Node>` (`isize::MAX` bytes on 32-bit).
pub(super) const MAX_TAPE_NODES: usize = {
    let by_u32 = u32::MAX as usize;
    let by_isize = (isize::MAX as usize) / size_of::<Node>();
    if by_u32 < by_isize { by_u32 } else { by_isize }
};

impl<'src> TapeSink<'src> {
    #[inline]
    #[must_use]
    pub(crate) fn new(src: &'src [u8]) -> Self {
        // Reserve ~1x input size (`src.len() / 16` 16-byte nodes, clamped to `[16, 4 Mi]`).
        Self::with_capacity(src, src.len() >> 4)
    }

    #[inline]
    #[must_use]
    pub(crate) fn with_max_nodes(src: &'src [u8], max_nodes: usize) -> Self {
        let limit = max_nodes.min(MAX_TAPE_NODES);
        let upper = limit.min(4 << 20);
        let cap = (src.len() >> 4).clamp(16.min(upper), upper);
        let mut tape = TreeTape::new(src);
        let _ = tape.nodes.try_reserve(cap);
        Self {
            base: core::ptr::null_mut(),
            out_end: core::ptr::null_mut(),
            len: 0,
            max_nodes: limit,
            depth: 0,
            failure: TapeFailure::None,
            tape,
            frames: [const { MaybeUninit::uninit() }; INLINE_DEPTH],
            frames_overflow: Vec::new(),
        }
    }

    #[inline]
    #[must_use]
    pub(crate) fn with_capacity(src: &'src [u8], cap: usize) -> Self {
        let cap = cap.clamp(16, MAX_TAPE_NODES.min(4 << 20));
        let mut tape = TreeTape::new(src);
        let _ = tape.nodes.try_reserve(cap);
        Self {
            base: core::ptr::null_mut(),
            out_end: core::ptr::null_mut(),
            len: 0,
            max_nodes: MAX_TAPE_NODES,
            depth: 0,
            failure: TapeFailure::None,
            tape,
            frames: [const { MaybeUninit::uninit() }; INLINE_DEPTH],
            frames_overflow: Vec::new(),
        }
    }

    #[inline]
    pub(crate) fn reset(&mut self) {
        self.tape.nodes.clear();
        self.tape.arena.clear();
        self.tape.counts.clear();
        self.tape.ns_scopes = None;
        self.frames_overflow.clear();
        (self.len, self.depth, self.failure) = (0, 0, TapeFailure::None);
    }

    #[inline]
    #[must_use]
    pub(crate) fn failure_kind(&self) -> Option<ParseErrorKind> {
        match self.failure {
            TapeFailure::None => None,
            TapeFailure::NodeLimit => Some(ParseErrorKind::NodeLimitExceeded),
            TapeFailure::OutOfMemory => Some(ParseErrorKind::OutOfMemory),
        }
    }

    #[inline]
    pub(crate) fn finish_in_place(
        &mut self,
        root_close: u64,
    ) -> Result<&TreeTape<'src>, ParseError> {
        if let Some(kind) = self.failure_kind() {
            return Err(ParseError::from_u64(root_close, kind));
        }
        assert!(self.len <= self.tape.nodes.capacity());
        // SAFETY: `finish_regs` recorded `self.len <= capacity` nodes initialized through `regs.out`.
        unsafe { self.tape.nodes.set_len(self.len) };
        if self.tape.counts.len() > 1 {
            self.tape.counts.sort_unstable_by_key(|c| c.node);
        }
        self.tape.root_close = root_close;
        Ok(&self.tape)
    }

    #[inline]
    pub(crate) fn finish(mut self, root_close: u64) -> Result<TreeTape<'src>, ParseError> {
        self.finish_in_place(root_close)?;
        Ok(self.tape)
    }

    #[cold]
    #[inline(never)]
    fn grow_cold_for(&mut self, out: *mut Node, need: usize, byte_off: u64) -> *mut Node {
        // SAFETY: `self.base..out` was initialized since last grow/init and `tape.nodes` has not been touched.
        let len = unsafe { out.offset_from(self.base) as usize };
        if len >= self.max_nodes || need > self.max_nodes - len {
            self.failure = TapeFailure::NodeLimit;
            self.out_end = out;
            return out;
        }
        // SAFETY: `len <= capacity`.
        unsafe {
            self.tape.nodes.set_len(len);
        }
        let src_len = self.tape.src().len();
        let off = (byte_off & super::SPAN_OFFSET_MASK) as usize;
        let target_total = if off > 0 && off < src_len && len >= 64 {
            // Rate-extrapolated total nodes with +12.5% headroom (`* 9 / 8`), clamped to
            // `[1.25x, 4x]` so uniform dense trees (e.g. `nested.json`) grow once without
            // doubling past final size.
            let est = ((len as u128) * (src_len as u128) / (off as u128)) * 9 / 8;
            let est = est.min(self.max_nodes as u128) as usize;
            est.clamp(len.saturating_add(len >> 2), len.saturating_mul(4))
        } else {
            len.saturating_mul(2)
        };
        let want = target_total
            .saturating_sub(len)
            .max(16)
            .max(need)
            .min(self.max_nodes - len);
        if self.tape.nodes.try_reserve_exact(want).is_err()
            && (want <= need || self.tape.nodes.try_reserve(need).is_err())
        {
            self.failure = TapeFailure::OutOfMemory;
            let base = self.tape.nodes.as_mut_ptr();
            self.base = base;
            // SAFETY: `len <= tape.nodes.capacity()`.
            let cur = unsafe { base.add(len) };
            self.out_end = cur;
            return cur;
        }
        let new_cap = self.tape.nodes.capacity().min(self.max_nodes);
        let new_base = self.tape.nodes.as_mut_ptr();
        self.base = new_base;
        // SAFETY: `len <= new_cap <= tape.nodes.capacity()`.
        unsafe {
            self.out_end = new_base.add(new_cap);
            new_base.add(len)
        }
    }

    #[cold]
    #[inline(never)]
    fn push_overflow_count_fields(
        counts: &mut Vec<ChildCount>,
        failure: &mut TapeFailure,
        node: u32,
        count: u32,
    ) -> bool {
        if counts.try_reserve(1).is_err() {
            *failure = TapeFailure::OutOfMemory;
            return false;
        }
        counts.push(ChildCount { node, count });
        true
    }

    #[cold]
    #[inline(never)]
    fn push_overflow_count(&mut self, node: u32, count: u32) -> bool {
        Self::push_overflow_count_fields(&mut self.tape.counts, &mut self.failure, node, count)
    }

    #[cold]
    #[inline(never)]
    fn push_overflow_frame(&mut self, top: u64) -> bool {
        if self.frames_overflow.try_reserve(1).is_err() {
            self.failure = TapeFailure::OutOfMemory;
            return false;
        }
        self.frames_overflow.push(top);
        true
    }

    #[cold]
    #[inline(never)]
    fn pop_overflow_frame(&mut self) -> u64 {
        self.frames_overflow.pop().unwrap_or(0)
    }

    #[inline(always)]
    fn write_node(
        &mut self,
        mut regs: TapeRegs,
        lo: u64,
        hi: u64,
        byte_off: u64,
    ) -> (TapeRegs, SinkAction) {
        if regs.out == self.out_end {
            regs.out = self.grow_cold_for(regs.out, 1, byte_off);
            if regs.out == self.out_end {
                return (regs, SinkAction::Abort);
            }
        }
        // SAFETY: `regs.out < self.out_end` guarantees 16 writable 8-byte-aligned bytes.
        unsafe {
            let dst = regs.out.cast::<u64>();
            dst.write(lo);
            dst.add(1).write(hi);
            regs.out = regs.out.add(1);
        }
        (regs, SinkAction::Continue)
    }

    #[cfg(any(feature = "fmt-xml", feature = "fmt-markdown"))]
    #[inline]
    pub(crate) fn set_node_meta(&mut self, regs: TapeRegs, idx: u32, ns_id: u8, name_hash16: u16) {
        // SAFETY: `self.base <= regs.out` within one allocation; `idx` is a previously written node.
        unsafe {
            let cur = regs.out.offset_from(self.base) as usize;
            let i = idx as usize;
            if i < cur {
                let node = &mut *self.base.add(i);
                let off = node.lo & super::SPAN_OFFSET_MASK;
                node.lo = super::pack_span_meta(off, ns_id, name_hash16);
            }
        }
    }

    #[cfg(feature = "fmt-xml")]
    #[inline]
    pub(crate) fn set_ns_scopes(&mut self, scopes: Arc<super::facts::NsScopeTable>) {
        self.tape.ns_scopes = Some(scopes);
    }

    /// Appends `bytes` into `self.tape.arena` once and returns its `u32` byte offset for reuse
    /// via [`Self::on_arena_span`], or `None` on overflow / OOM.
    #[cfg(feature = "fmt-markdown")]
    #[inline]
    pub(crate) fn intern_arena_bytes(&mut self, bytes: &[u8]) -> Option<u32> {
        if bytes.len() > MAX_SCALAR_LEN {
            self.failure = TapeFailure::NodeLimit;
            return None;
        }
        let Ok(off) = u32::try_from(self.tape.arena.len()) else {
            self.failure = TapeFailure::NodeLimit;
            return None;
        };
        if off.checked_add(bytes.len() as u32).is_none() {
            self.failure = TapeFailure::NodeLimit;
            return None;
        }
        if self.tape.arena.try_reserve(bytes.len()).is_err() {
            self.failure = TapeFailure::OutOfMemory;
            return None;
        }
        self.tape.arena.extend_from_slice(bytes);
        Some(off)
    }

    /// Emits a scalar referencing an already-interned byte range `arena_off..arena_off + len`
    /// in `self.tape.arena` without re-copying bytes.
    #[cfg(feature = "fmt-markdown")]
    #[inline(always)]
    pub(crate) fn on_arena_span(
        &mut self,
        regs: TapeRegs,
        arena_off: u32,
        len: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (TapeRegs, SinkAction) {
        debug_assert_eq!(
            flags & node_flags::NEEDS_DECODE,
            0,
            "arena-backed strings must be decoded (NEEDS_DECODE == 0)"
        );
        debug_assert!((arena_off as usize).saturating_add(len as usize) <= self.tape.arena.len());
        self.write_scalar(
            regs,
            u64::from(arena_off),
            len,
            kind,
            role,
            flags | node_flags::IN_ARENA,
        )
    }

    #[inline(always)]
    fn write_scalar(
        &mut self,
        mut regs: TapeRegs,
        lo: u64,
        n: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (TapeRegs, SinkAction) {
        if role == NodeRole::Value {
            regs.top = regs.top.wrapping_add(1);
        }
        let hi = u64::from(n)
            | (u64::from(kind as u8) << 32)
            | (u64::from(role as u8) << 40)
            | (u64::from(flags) << 48);
        let byte_off = if (flags & node_flags::IN_ARENA) != 0 || kind.is_inline_typed() {
            0
        } else {
            lo
        };
        self.write_node(regs, lo, hi, byte_off)
    }
}

impl DemandSink for TapeSink<'_> {
    const CAN_SKIP: bool = false;
    type Regs = TapeRegs;

    #[inline(always)]
    fn init_regs(&mut self) -> TapeRegs {
        let cap = self.tape.nodes.capacity().min(self.max_nodes);
        let base = self.tape.nodes.as_mut_ptr();
        self.base = base;
        // SAFETY: `cap <= tape.nodes.capacity()`.
        self.out_end = unsafe { base.add(cap) };
        self.depth = 0;
        TapeRegs { out: base, top: 0 }
    }

    #[inline(always)]
    fn finish_regs(&mut self, regs: TapeRegs) {
        // SAFETY: `self.base <= regs.out` in one allocation.
        self.len = unsafe { regs.out.offset_from(self.base) as usize };
    }

    #[inline(always)]
    fn on_scalar(
        &mut self,
        regs: TapeRegs,
        lo: u64,
        len: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (TapeRegs, SinkAction) {
        self.write_scalar(regs, lo, len, kind, role, flags)
    }

    #[cold]
    fn on_scalar_bytes(
        &mut self,
        regs: TapeRegs,
        bytes: &[u8],
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (TapeRegs, SinkAction) {
        debug_assert_eq!(
            flags & node_flags::NEEDS_DECODE,
            0,
            "arena-backed strings must be decoded (NEEDS_DECODE == 0)"
        );
        if bytes.len() > MAX_SCALAR_LEN {
            self.failure = TapeFailure::NodeLimit;
            return (regs, SinkAction::Abort);
        }
        let lo = self.tape.arena.len() as u64;
        if self.tape.arena.try_reserve(bytes.len()).is_err() {
            self.failure = TapeFailure::OutOfMemory;
            return (regs, SinkAction::Abort);
        }
        self.tape.arena.extend_from_slice(bytes);
        self.write_scalar(
            regs,
            lo,
            bytes.len() as u32,
            kind,
            role,
            flags | node_flags::IN_ARENA,
        )
    }

    #[inline(always)]
    fn on_typed_scalar(
        &mut self,
        regs: TapeRegs,
        payload: u64,
        meta: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (TapeRegs, SinkAction) {
        self.write_scalar(regs, payload, meta, kind, role, flags)
    }

    #[inline(always)]
    fn on_open(
        &mut self,
        mut regs: TapeRegs,
        lo: u64,
        kind: NodeKind,
        role: NodeRole,
    ) -> (TapeRegs, SinkAction) {
        if regs.out == self.out_end {
            let byte_off = if kind == NodeKind::Element { 0 } else { lo };
            regs.out = self.grow_cold_for(regs.out, 1, byte_off);
            if regs.out == self.out_end {
                return (regs, SinkAction::Abort);
            }
        }
        if role == NodeRole::Value {
            regs.top = regs.top.wrapping_add(1);
        }
        let d = self.depth;
        if d < INLINE_DEPTH {
            // SAFETY: Checked `d < INLINE_DEPTH`.
            unsafe {
                self.frames.get_unchecked_mut(d).write(regs.top);
            }
        } else if !self.push_overflow_frame(regs.top) {
            return (regs, SinkAction::Abort);
        }
        self.depth = d + 1;
        // SAFETY: `self.base <= regs.out` in one allocation; `out_end <= base + u32::MAX`.
        let idx = unsafe { regs.out.offset_from(self.base) as u32 };
        regs.top = u64::from(idx) << 32;
        let hi = 1u64 | (u64::from(kind as u8) << 32) | (u64::from(role as u8) << 40);
        // SAFETY: `regs.out < self.out_end`.
        unsafe {
            let dst = regs.out.cast::<u64>();
            dst.write(lo);
            dst.add(1).write(hi);
            regs.out = regs.out.add(1);
        }
        (regs, SinkAction::Continue)
    }

    #[inline(always)]
    fn on_close(
        &mut self,
        mut regs: TapeRegs,
        _close_offset: u64,
        kind: NodeKind,
    ) -> (TapeRegs, SinkAction) {
        debug_assert!(self.depth > 0, "unbalanced TapeSink::on_close");
        let open_idx = (regs.top >> 32) as u32;
        let children = regs.top as u32;
        // SAFETY: `TapeSink` is crate-internal and callers strictly balance `on_open`/`on_close`,
        // so `self.depth > 0` and `open_idx < cur_idx` within `self.base..regs.out`.
        // Preserve the `NodeRole` byte written by `on_open` (e.g. `NodeRole::Key` for CBOR/MsgPack
        // container map keys).
        unsafe {
            let cur_idx = regs.out.offset_from(self.base) as u32;
            let flags = if children < u32::from(node_flags::CONTAINER_MAX_CHILDREN) {
                children as u16
            } else {
                if !self.push_overflow_count(open_idx, children) {
                    return (regs, SinkAction::Abort);
                }
                node_flags::CONTAINER_MAX_CHILDREN
            };
            let hi_slot = self.base.add(open_idx as usize).cast::<u64>().add(1);
            let role_bits = hi_slot.read() & (0xFFu64 << 40);
            let hi = u64::from(cur_idx - open_idx)
                | (u64::from(kind as u8) << 32)
                | role_bits
                | (u64::from(flags) << 48);
            hi_slot.write(hi);
            let d = self.depth - 1;
            self.depth = d;
            regs.top = if d < INLINE_DEPTH {
                self.frames.get_unchecked(d).assume_init()
            } else {
                self.pop_overflow_frame()
            };
        }
        (regs, SinkAction::Continue)
    }

    #[inline(always)]
    fn open_array_run(
        &mut self,
        regs: TapeRegs,
        start_off: u64,
        count: usize,
    ) -> (TapeRegs, SinkAction, usize) {
        if count == 0 || self.depth.saturating_add(count) > INLINE_DEPTH {
            return default_open_array_run(self, regs, start_off, count);
        }
        let mut out = regs.out;
        // SAFETY: `out <= self.out_end` in one allocation.
        if unsafe { self.out_end.offset_from(out) as usize } < count {
            // SAFETY: `self.base <= out` in one allocation.
            let len = unsafe { out.offset_from(self.base) as usize };
            if self.max_nodes.saturating_sub(len) < count {
                // Fall back to scalar so `NodeLimit` reports at the exact node without
                // leaving `self.failure` stuck before the scalar calls run.
                return default_open_array_run(self, regs, start_off, count);
            }
            out = self.grow_cold_for(out, count, start_off);
            // SAFETY: `out <= self.out_end` after `grow_cold_for`.
            if unsafe { self.out_end.offset_from(out) as usize } < count {
                // Fall back to scalar so `OutOfMemory` reports at the exact node.
                self.failure = TapeFailure::None;
                return default_open_array_run(
                    self,
                    TapeRegs { out, top: regs.top },
                    start_off,
                    count,
                );
            }
        }
        let depth = self.depth;
        // SAFETY: `self.base <= out`, `out + count <= self.out_end`, `depth + count <= INLINE_DEPTH`.
        unsafe {
            let idx = out.offset_from(self.base) as u32;
            let frames = self.frames.as_mut_ptr().add(depth);
            let hi = 1u64
                | (u64::from(NodeKind::Array as u8) << 32)
                | (u64::from(NodeRole::Value as u8) << 40);

            // First open increments parent's child count and saves parent frame.
            (*frames).write(regs.top.wrapping_add(1));
            let mut dst = out.cast::<u64>();
            dst.write(start_off);
            dst.add(1).write(hi);
            dst = dst.add(2);

            // Remaining `count - 1` opens each have the preceding array as parent with 1 child.
            let mut i = 1usize;
            while i + 4 <= count {
                let f0 = (u64::from(idx.wrapping_add(i as u32 - 1)) << 32) | 1;
                let f1 = (u64::from(idx.wrapping_add(i as u32)) << 32) | 1;
                let f2 = (u64::from(idx.wrapping_add(i as u32 + 1)) << 32) | 1;
                let f3 = (u64::from(idx.wrapping_add(i as u32 + 2)) << 32) | 1;
                (*frames.add(i)).write(f0);
                (*frames.add(i + 1)).write(f1);
                (*frames.add(i + 2)).write(f2);
                (*frames.add(i + 3)).write(f3);

                let lo = start_off + i as u64;
                dst.write(lo);
                dst.add(1).write(hi);
                dst.add(2).write(lo + 1);
                dst.add(3).write(hi);
                dst.add(4).write(lo + 2);
                dst.add(5).write(hi);
                dst.add(6).write(lo + 3);
                dst.add(7).write(hi);
                dst = dst.add(8);
                i += 4;
            }
            while i < count {
                (*frames.add(i)).write((u64::from(idx.wrapping_add(i as u32 - 1)) << 32) | 1);
                dst.write(start_off + i as u64);
                dst.add(1).write(hi);
                dst = dst.add(2);
                i += 1;
            }

            self.depth = depth + count;
            let new_top = u64::from(idx.wrapping_add(count as u32 - 1)) << 32;
            (
                TapeRegs {
                    out: out.add(count),
                    top: new_top,
                },
                SinkAction::Continue,
                count,
            )
        }
    }

    #[inline(always)]
    fn close_array_run(
        &mut self,
        regs: TapeRegs,
        start_off: u64,
        count: usize,
    ) -> (TapeRegs, SinkAction, usize) {
        if count == 0 || self.depth < count || self.depth > INLINE_DEPTH {
            return default_close_array_run(self, regs, start_off, count);
        }
        let (out, mut top, mut depth, base) = (regs.out, regs.top, self.depth, self.base);
        // SAFETY: `base <= out` in one allocation; `count <= depth <= INLINE_DEPTH`.
        unsafe {
            let cur_idx = out.offset_from(base) as u32;
            let frames = self.frames.as_ptr();
            let counts = &mut self.tape.counts;
            let failure = &mut self.failure;
            let hi_base =
                (u64::from(NodeKind::Array as u8) << 32) | (u64::from(NodeRole::Value as u8) << 40);
            let max_ch = u32::from(node_flags::CONTAINER_MAX_CHILDREN);
            let mut rem = count;

            while rem >= 4 {
                let t0 = top;
                let t1 = (*frames.add(depth - 1)).assume_init();
                let t2 = (*frames.add(depth - 2)).assume_init();
                let t3 = (*frames.add(depth - 3)).assume_init();
                let (c0, c1, c2, c3) = (t0 as u32, t1 as u32, t2 as u32, t3 as u32);
                if (c0 | c1 | c2 | c3) >= max_ch {
                    break;
                }
                let (o0, o1, o2, o3) = (
                    (t0 >> 32) as u32,
                    (t1 >> 32) as u32,
                    (t2 >> 32) as u32,
                    (t3 >> 32) as u32,
                );
                base.add(o0 as usize)
                    .cast::<u64>()
                    .add(1)
                    .write(u64::from(cur_idx - o0) | hi_base | (u64::from(c0) << 48));
                base.add(o1 as usize)
                    .cast::<u64>()
                    .add(1)
                    .write(u64::from(cur_idx - o1) | hi_base | (u64::from(c1) << 48));
                base.add(o2 as usize)
                    .cast::<u64>()
                    .add(1)
                    .write(u64::from(cur_idx - o2) | hi_base | (u64::from(c2) << 48));
                base.add(o3 as usize)
                    .cast::<u64>()
                    .add(1)
                    .write(u64::from(cur_idx - o3) | hi_base | (u64::from(c3) << 48));
                depth -= 4;
                top = (*frames.add(depth)).assume_init();
                rem -= 4;
            }
            while rem > 0 {
                let open_idx = (top >> 32) as u32;
                let children = top as u32;
                let flags = if children < max_ch {
                    children as u16
                } else {
                    if !Self::push_overflow_count_fields(counts, failure, open_idx, children) {
                        self.depth = depth;
                        return (TapeRegs { out, top }, SinkAction::Abort, count - rem + 1);
                    }
                    node_flags::CONTAINER_MAX_CHILDREN
                };
                base.add(open_idx as usize)
                    .cast::<u64>()
                    .add(1)
                    .write(u64::from(cur_idx - open_idx) | hi_base | (u64::from(flags) << 48));
                depth -= 1;
                top = (*frames.add(depth)).assume_init();
                rem -= 1;
            }
            self.depth = depth;
            (TapeRegs { out, top }, SinkAction::Continue, count)
        }
    }

    #[inline(always)]
    fn close_inline_run<F>(&mut self, regs: TapeRegs, mut step_close: F) -> (TapeRegs, SinkAction)
    where
        F: FnMut() -> (u64, NodeKind, bool),
    {
        if self.depth == 0 || self.depth > INLINE_DEPTH {
            return default_close_inline_run(self, regs, step_close);
        }
        let (out, mut top, mut depth, base) = (regs.out, regs.top, self.depth, self.base);
        // SAFETY: `base <= out` in one allocation.
        let cur_idx = unsafe { out.offset_from(base) as u32 };
        let frames = self.frames.as_ptr();
        let counts = &mut self.tape.counts;
        let failure = &mut self.failure;
        loop {
            let (_, kind, more) = step_close();
            let (open_idx, children) = ((top >> 32) as u32, top as u32);
            // SAFETY: `open_idx < cur_idx` within `base..out`; `depth - 1 < INLINE_DEPTH`.
            unsafe {
                let flags = if children < u32::from(node_flags::CONTAINER_MAX_CHILDREN) {
                    children as u16
                } else {
                    if !Self::push_overflow_count_fields(counts, failure, open_idx, children) {
                        self.depth = depth;
                        return (TapeRegs { out, top }, SinkAction::Abort);
                    }
                    node_flags::CONTAINER_MAX_CHILDREN
                };
                let hi = u64::from(cur_idx - open_idx)
                    | (u64::from(kind as u8) << 32)
                    | (u64::from(NodeRole::Value as u8) << 40)
                    | (u64::from(flags) << 48);
                base.add(open_idx as usize).cast::<u64>().add(1).write(hi);
                depth -= 1;
                top = (*frames.add(depth)).assume_init();
            }
            if !more || depth == 0 {
                self.depth = depth;
                return (TapeRegs { out, top }, SinkAction::Continue);
            }
        }
    }

    #[inline(always)]
    #[allow(clippy::too_many_arguments)]
    unsafe fn emit_number_block_unchecked(
        &mut self,
        _seal: crate::model::InternalToken,
        regs: TapeRegs,
        base: *const u8,
        q: *const u8,
        start: *const u8,
        mut has_dot: bool,
        ends: u64,
        mut dots: u64,
        seps: u64,
        opens: u64,
        closes: u64,
        opens_count: usize,
    ) -> Option<(TapeRegs, SinkAction)> {
        if self.depth == 0 || self.depth.saturating_add(opens_count) > INLINE_DEPTH {
            return None;
        }
        let mut out = regs.out;
        // SAFETY: `self.base <= out <= self.out_end` in one allocation; caller guarantees all
        // block masks are strictly validated, `q` has 64 readable bytes, and depth stays `>= 1`.
        unsafe {
            if (self.out_end.offset_from(out) as usize) < 64 {
                let len = out.offset_from(self.base) as usize;
                if self.max_nodes.saturating_sub(len) < 64 {
                    return None;
                }
                out = self.grow_cold_for(out, 64, q.offset_from(base) as u64);
                if (self.out_end.offset_from(out) as usize) < 64 {
                    // `max_nodes` was pre-checked above, so this can only be `OutOfMemory`; keep
                    // `self.failure` and return the refreshed `out` pointer rather than `None`
                    // (which would leave the caller with a stale `regs.out` after `grow_cold_for`
                    // retagged `tape.nodes`).
                    debug_assert!(self.failure == TapeFailure::OutOfMemory);
                    return Some((TapeRegs { out, top: regs.top }, SinkAction::Abort));
                }
            }
            let base_nodes = self.base;
            let frames = self.frames.as_mut_ptr();
            let counts = &mut self.tape.counts;
            let failure = &mut self.failure;
            let mut cur_idx = out.offset_from(base_nodes) as u32;
            let mut top = regs.top;
            let mut depth = self.depth;
            let mut num_p = start;
            let hi_num_base = (u64::from(NodeKind::Number as u8) << 32)
                | (u64::from(NodeRole::Value as u8) << 40);
            let hi_arr_open = 1u64
                | (u64::from(NodeKind::Array as u8) << 32)
                | (u64::from(NodeRole::Value as u8) << 40);
            let hi_arr_close_base =
                (u64::from(NodeKind::Array as u8) << 32) | (u64::from(NodeRole::Value as u8) << 40);
            let max_ch = u32::from(node_flags::CONTAINER_MAX_CHILDREN);
            let mut ev = ends | opens | closes;

            while ev != 0 {
                let bit = ev & ev.wrapping_neg();
                let x = q.add(ev.trailing_zeros() as usize);
                if (ends & bit) != 0 {
                    let low_mask = bit.wrapping_sub(1);
                    let is_frac = has_dot || (dots & low_mask) != 0;
                    dots &= !low_mask;
                    let lo = num_p.offset_from(base) as u64;
                    let nlen_usize = x.offset_from(num_p) as usize;
                    if nlen_usize > MAX_SCALAR_LEN {
                        *failure = TapeFailure::NodeLimit;
                        self.depth = depth;
                        return Some((TapeRegs { out, top }, SinkAction::Abort));
                    }
                    let nlen = nlen_usize as u32;
                    let flags = if is_frac {
                        node_flags::HAS_FRAC_OR_EXP
                    } else {
                        let dlen = (nlen as usize) - usize::from(*num_p == b'-');
                        if dlen <= 18 { node_flags::INT_FAST } else { 0 }
                    };
                    let dst = out.cast::<u64>();
                    dst.write(lo);
                    dst.add(1)
                        .write(u64::from(nlen) | hi_num_base | (u64::from(flags) << 48));
                    out = out.add(1);
                    cur_idx = cur_idx.wrapping_add(1);
                    top = top.wrapping_add(1);
                    has_dot = false;
                    if (seps & bit) != 0 {
                        num_p = x.add(1);
                        ev &= ev - 1;
                        continue;
                    }
                } else if (opens & bit) != 0 {
                    num_p = x.add(1);
                    has_dot = false;
                    (*frames.add(depth)).write(top.wrapping_add(1));
                    depth += 1;
                    top = u64::from(cur_idx) << 32;
                    let dst = out.cast::<u64>();
                    dst.write(x.offset_from(base) as u64);
                    dst.add(1).write(hi_arr_open);
                    out = out.add(1);
                    cur_idx = cur_idx.wrapping_add(1);
                    ev &= ev - 1;
                    continue;
                }
                if (seps & (bit << 1)) != 0 {
                    num_p = x.add(2);
                    has_dot = false;
                }
                let open_idx = (top >> 32) as u32;
                let children = top as u32;
                let flags = if children < max_ch {
                    children as u16
                } else {
                    if !Self::push_overflow_count_fields(counts, failure, open_idx, children) {
                        self.depth = depth;
                        return Some((TapeRegs { out, top }, SinkAction::Abort));
                    }
                    node_flags::CONTAINER_MAX_CHILDREN
                };
                let hi =
                    u64::from(cur_idx - open_idx) | hi_arr_close_base | (u64::from(flags) << 48);
                base_nodes
                    .add(open_idx as usize)
                    .cast::<u64>()
                    .add(1)
                    .write(hi);
                depth -= 1;
                top = (*frames.add(depth)).assume_init();
                ev &= ev - 1;
            }
            self.depth = depth;
            Some((TapeRegs { out, top }, SinkAction::Continue))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tree_tape_node_arena_and_container_len() {
        let mut sink = TapeSink::new(br#"["hi"]"#);
        let mut regs = sink.init_regs();
        let (r, act) = sink.on_open(regs, 0, NodeKind::Array, NodeRole::Value);
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            2,
            2,
            NodeKind::String,
            NodeRole::Value,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar_bytes(
            regs,
            b"decoded",
            NodeKind::String,
            NodeRole::Value,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let ts_meta = 42u32 | (1u32 << 16);
        let (r, act) = sink.on_typed_scalar(
            regs,
            1_700_000_000,
            ts_meta,
            NodeKind::Timestamp64,
            NodeRole::Value,
            0,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_close(regs, 5, NodeKind::Array);
        assert_eq!(act, SinkAction::Continue);
        sink.finish_regs(r);
        let tape = sink.finish(6).expect("tape finish");

        assert_eq!(tape.nodes().len(), 4);
        assert_eq!(tape.root_close(), 6);
        assert!(tape.nodes()[0].is_container());
        assert_eq!(tape.container_len(0), Some(3));
        assert_eq!(tape.container_len(1), None);
        assert_eq!(tape.raw_bytes(tape.nodes()[0]), None);
        assert_eq!(tape.raw_bytes(tape.nodes()[1]), Some(b"hi".as_slice()));
        assert_eq!(tape.src_bytes(tape.nodes()[1]), Some(b"hi".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[2]), Some(b"decoded".as_slice()));
        assert_eq!(tape.src_bytes(tape.nodes()[2]), None);
        assert_eq!(tape.nodes()[3].kind(), Some(NodeKind::Timestamp64));
        assert_eq!(tape.nodes()[3].n(), ts_meta);
        assert_eq!(tape.raw_bytes(tape.nodes()[3]), None);
        assert_eq!(tape.src_bytes(tape.nodes()[3]), None);

        for v in 0..=16u8 {
            let k = ParseErrorKind::from_u8(v).expect("valid error kind");
            assert_eq!(k as u8, v);
        }
        assert_eq!(ParseErrorKind::from_u8(17), None);

        let corrupt = Node {
            lo: 0,
            n: 1,
            kind: 99,
            role: 99,
            flags: 0,
        };
        assert_eq!(corrupt.kind(), None);
        assert_eq!(corrupt.role(), None);
        assert_eq!(tape.raw_bytes(corrupt), None);
    }

    #[test]
    fn tree_tape_ordered_markup_nodes() {
        let src = br#"<!--pre--><p id="1">hi<!--c--><?pi ok?><b/></p>"#;
        let mut sink = TapeSink::new(src);
        let mut regs = sink.init_regs();
        let (r, act) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            4,
            3,
            NodeKind::Comment,
            NodeRole::Value,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_open(regs, 10, NodeKind::Element, NodeRole::Value);
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            11,
            1,
            NodeKind::String,
            NodeRole::Key,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            13,
            2,
            NodeKind::String,
            NodeRole::Key,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            17,
            1,
            NodeKind::Attr,
            NodeRole::Value,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            20,
            2,
            NodeKind::Text,
            NodeRole::Value,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            26,
            1,
            NodeKind::Comment,
            NodeRole::Value,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            32,
            2,
            NodeKind::String,
            NodeRole::Key,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            35,
            2,
            NodeKind::Pi,
            NodeRole::Value,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_open(regs, 39, NodeKind::Element, NodeRole::Value);
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_scalar(
            regs,
            40,
            1,
            NodeKind::String,
            NodeRole::Key,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_close(regs, 43, NodeKind::Element);
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_close(regs, 47, NodeKind::Element);
        assert_eq!(act, SinkAction::Continue);
        regs = r;
        let (r, act) = sink.on_close(regs, src.len() as u64, NodeKind::Document);
        assert_eq!(act, SinkAction::Continue);
        sink.finish_regs(r);
        let tape = sink.finish(src.len() as u64).expect("markup tape");

        assert_eq!(tape.nodes().len(), 12);
        assert!(tape.nodes()[0].is_container());
        assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Document));
        assert_eq!(tape.nodes()[0].n(), 12);
        assert_eq!(tape.container_len(0), Some(2));
        assert_eq!(tape.nodes()[1].kind(), Some(NodeKind::Comment));
        assert_eq!(tape.raw_bytes(tape.nodes()[1]), Some(b"pre".as_slice()));
        assert!(tape.nodes()[2].is_container());
        assert_eq!(tape.nodes()[2].kind(), Some(NodeKind::Element));
        assert_eq!(tape.nodes()[2].n(), 10);
        assert_eq!(tape.container_len(2), Some(5));
        assert_eq!(tape.raw_bytes(tape.nodes()[3]), Some(b"p".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[4]), Some(b"id".as_slice()));
        assert_eq!(tape.nodes()[5].kind(), Some(NodeKind::Attr));
        assert_eq!(tape.raw_bytes(tape.nodes()[5]), Some(b"1".as_slice()));
        assert_eq!(tape.nodes()[6].kind(), Some(NodeKind::Text));
        assert_eq!(tape.raw_bytes(tape.nodes()[6]), Some(b"hi".as_slice()));
        assert_eq!(tape.nodes()[7].kind(), Some(NodeKind::Comment));
        assert_eq!(tape.raw_bytes(tape.nodes()[7]), Some(b"c".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[8]), Some(b"pi".as_slice()));
        assert_eq!(tape.nodes()[9].kind(), Some(NodeKind::Pi));
        assert_eq!(tape.raw_bytes(tape.nodes()[9]), Some(b"ok".as_slice()));
        assert_eq!(tape.nodes()[10].kind(), Some(NodeKind::Element));
        assert_eq!(tape.nodes()[10].n(), 2);
        assert_eq!(tape.container_len(10), Some(0));
        assert_eq!(tape.raw_bytes(tape.nodes()[11]), Some(b"b".as_slice()));
    }

    #[test]
    fn close_array_run_and_close_inline_run_handle_overflow_child_counts() {
        const COUNT: usize = 65_536;
        let src = b"0";

        // 1. Exercise `close_array_run` with >= 65,535 children in the innermost array followed by
        //    8 nested array closes (stacked-borrows safety across `push_overflow_count_fields`).
        let mut sink = TapeSink::with_capacity(src, COUNT + 16);
        let mut regs = sink.init_regs();
        let (r, act, done) = sink.open_array_run(regs, 0, 8);
        assert_eq!((act, done), (SinkAction::Continue, 8));
        regs = r;
        for _ in 0..COUNT {
            let (r, act) = sink.on_scalar(
                regs,
                0,
                1,
                NodeKind::Number,
                NodeRole::Value,
                node_flags::INT_FAST,
            );
            assert_eq!(act, SinkAction::Continue);
            regs = r;
        }
        let (r, act, closed) = sink.close_array_run(regs, 0, 8);
        assert_eq!((act, closed), (SinkAction::Continue, 8));
        sink.finish_regs(r);
        let tape = sink.finish(1).expect("tape finish close_array_run");
        assert_eq!(tape.container_len(0), Some(1));
        assert_eq!(tape.container_len(7), Some(COUNT as u32));

        // 2. Exercise `close_inline_run` with >= 65,535 children in the inner array and an outer
        //    object close.
        let mut sink2 = TapeSink::with_capacity(src, COUNT + 8);
        let mut regs2 = sink2.init_regs();
        let (r, act) = sink2.on_open(regs2, 0, NodeKind::Object, NodeRole::Value);
        assert_eq!(act, SinkAction::Continue);
        regs2 = r;
        let (r, act) = sink2.on_scalar(
            regs2,
            0,
            1,
            NodeKind::String,
            NodeRole::Key,
            node_flags::PURE_ASCII,
        );
        assert_eq!(act, SinkAction::Continue);
        regs2 = r;
        let (r, act) = sink2.on_open(regs2, 0, NodeKind::Array, NodeRole::Value);
        assert_eq!(act, SinkAction::Continue);
        regs2 = r;
        for _ in 0..COUNT {
            let (r, act) = sink2.on_scalar(
                regs2,
                0,
                1,
                NodeKind::Number,
                NodeRole::Value,
                node_flags::INT_FAST,
            );
            assert_eq!(act, SinkAction::Continue);
            regs2 = r;
        }
        let mut step = 0usize;
        let (r, act) = sink2.close_inline_run(regs2, || {
            step += 1;
            if step == 1 {
                (0, NodeKind::Array, true)
            } else {
                (0, NodeKind::Object, false)
            }
        });
        assert_eq!(act, SinkAction::Continue);
        sink2.finish_regs(r);
        let tape2 = sink2.finish(1).expect("tape finish close_inline_run");
        assert_eq!(tape2.container_len(0), Some(1));
        assert_eq!(tape2.container_len(2), Some(COUNT as u32));
    }

    #[test]
    fn open_array_run_respects_max_nodes_via_scalar_fallback() {
        let src = b"[[[[[]]]]]";
        let mut sink = TapeSink::with_max_nodes(src, 3);
        let regs = sink.init_regs();
        let (r, act, opened) = sink.open_array_run(regs, 0, 5);
        assert_eq!(act, SinkAction::Abort);
        assert_eq!(opened, 4);
        sink.finish_regs(r);
        let err = sink.finish(src.len() as u64).unwrap_err();
        assert_eq!(err.kind, ParseErrorKind::NodeLimitExceeded);
    }

    #[test]
    fn emit_number_block_unchecked_respects_max_nodes_mid_stream() {
        use alloc::format;
        use alloc::string::String;

        // Build a flat JSON array of 100 numbers: `[0,1,2,...,99]`.
        let mut json = String::from("[");
        for i in 0..100 {
            if i > 0 {
                json.push(',');
            }
            json.push_str(&format!("{i}"));
        }
        json.push(']');
        let src = json.as_bytes();
        assert!(src.len() > 192);

        // Drive `emit_number_block_unchecked` across 64-byte blocks with scalar fallback on `None`.
        let run = |max_nodes: usize| {
            let mut sink = TapeSink::with_max_nodes(src, max_nodes);
            let mut regs = sink.init_regs();
            let (r, act) = sink.on_open(regs, 0, NodeKind::Array, NodeRole::Value);
            assert_eq!(act, SinkAction::Continue);
            regs = r;

            let base = src.as_ptr();
            let mut off = 1usize;
            let mut num_start = 1usize;
            let mut fast_blocks = 0usize;
            let mut fallback_blocks = 0usize;
            let mut emitted_nodes = 1usize; // root Array open
            let mut aborted_at_node = None;

            while off + 64 < src.len() {
                let mut comma_mask = 0u64;
                for i in 0..64 {
                    if src[off + i] == b',' {
                        comma_mask |= 1u64 << i;
                    }
                }
                assert_ne!(comma_mask, 0);
                let top = 63 - comma_mask.leading_zeros() as usize;
                let block_nums = comma_mask.count_ones() as usize;

                // SAFETY: `base` points to `src`, `off + 64 <= src.len() - 1`, `num_start <= off`,
                // every byte in `src[off..off + 64]` is an ASCII digit or `,`, and `depth == 1`.
                let fast = unsafe {
                    sink.emit_number_block_unchecked(
                        crate::model::InternalToken(()),
                        regs,
                        base,
                        base.add(off),
                        base.add(num_start),
                        false,
                        comma_mask,
                        0,
                        comma_mask,
                        0,
                        0,
                        0,
                    )
                };
                if let Some((r2, act)) = fast {
                    assert_eq!(act, SinkAction::Continue);
                    regs = r2;
                    fast_blocks += 1;
                    emitted_nodes += block_nums;
                } else {
                    // Fallback must leave `failure_kind()` clean so scalar calls report exact node.
                    assert_eq!(sink.failure_kind(), None);
                    fallback_blocks += 1;
                    let mut m = comma_mask;
                    let mut cur_start = num_start;
                    while m != 0 {
                        let bit_idx = m.trailing_zeros() as usize;
                        let end = off + bit_idx;
                        let (r2, act) = sink.on_scalar(
                            regs,
                            cur_start as u64,
                            (end - cur_start) as u32,
                            NodeKind::Number,
                            NodeRole::Value,
                            node_flags::INT_FAST,
                        );
                        regs = r2;
                        if act == SinkAction::Abort {
                            aborted_at_node = Some(emitted_nodes + 1);
                            break;
                        }
                        assert_eq!(act, SinkAction::Continue);
                        emitted_nodes += 1;
                        cur_start = end + 1;
                        m &= m - 1;
                    }
                    if aborted_at_node.is_some() {
                        break;
                    }
                }
                num_start = off + top + 1;
                off += 64;
            }

            if aborted_at_node.is_none() {
                let mut cur_start = num_start;
                for (pos, &b) in src.iter().enumerate().skip(off) {
                    if b == b',' || b == b']' {
                        let (r2, act) = sink.on_scalar(
                            regs,
                            cur_start as u64,
                            (pos - cur_start) as u32,
                            NodeKind::Number,
                            NodeRole::Value,
                            node_flags::INT_FAST,
                        );
                        regs = r2;
                        if act == SinkAction::Abort {
                            aborted_at_node = Some(emitted_nodes + 1);
                            break;
                        }
                        assert_eq!(act, SinkAction::Continue);
                        emitted_nodes += 1;
                        cur_start = pos + 1;
                    }
                }
                if aborted_at_node.is_none() {
                    let (r2, act) = sink.on_close(regs, (src.len() - 1) as u64, NodeKind::Array);
                    assert_eq!(act, SinkAction::Continue);
                    regs = r2;
                }
            }

            sink.finish_regs(regs);
            let res = sink.finish(src.len() as u64);
            (
                fast_blocks,
                fallback_blocks,
                emitted_nodes,
                aborted_at_node,
                res,
            )
        };

        // 1. With max_nodes = 80: block 1 uses `emit_number_block_unchecked`, subsequent blocks
        //    fall back cleanly to scalar and abort at the exact 81st node with NodeLimitExceeded.
        let (fast, fallback, emitted, aborted_at, res) = run(80);
        assert_eq!(
            fast, 1,
            "block 1 should run through emit_number_block_unchecked"
        );
        assert!(
            fallback >= 1,
            "later blocks should fall back cleanly to scalar"
        );
        assert_eq!(emitted, 80);
        assert_eq!(aborted_at, Some(81));
        assert_eq!(res.unwrap_err().kind, ParseErrorKind::NodeLimitExceeded);

        // 2. With max_nodes = 101 (exact fit: 1 array + 100 numbers): fast-path + fallback
        //    handoff preserves every number in order.
        let (fast_ok, fallback_ok, emitted_ok, aborted_ok, res_ok) = run(101);
        assert!(fast_ok >= 1);
        assert!(fallback_ok >= 1);
        assert_eq!(emitted_ok, 101);
        assert_eq!(aborted_ok, None);
        let tape = res_ok.expect("exact max_nodes=101 should succeed");
        assert_eq!(tape.nodes().len(), 101);
        assert_eq!(tape.container_len(0), Some(100));
        for i in 0..100 {
            let expected = format!("{i}");
            assert_eq!(
                tape.raw_bytes(tape.nodes()[i + 1]),
                Some(expected.as_bytes())
            );
        }
    }

    #[test]
    fn container_key_role_preserved_on_open_and_close() {
        let mut sink = TapeSink::new(&[]);
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Object, NodeRole::Value);
        // Key is an array `[1, 2]` with NodeRole::Key.
        (regs, _) = sink.on_open(regs, 0, NodeKind::Array, NodeRole::Key);
        (regs, _) = sink.on_typed_scalar(regs, 1, 0, NodeKind::Int, NodeRole::Value, 0);
        (regs, _) = sink.on_typed_scalar(regs, 2, 0, NodeKind::Int, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Array);
        // Value is `42` with NodeRole::Value.
        (regs, _) = sink.on_typed_scalar(regs, 42, 0, NodeKind::Int, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Object);
        sink.finish_regs(regs);
        let tape = sink.finish(0).unwrap();

        assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Object));
        assert_eq!(tape.container_len(0), Some(1));
        assert_eq!(tape.nodes()[1].kind(), Some(NodeKind::Array));
        assert_eq!(tape.nodes()[1].role(), Some(NodeRole::Key));
        assert_eq!(tape.container_len(1), Some(2));
        assert_eq!(tape.next_sibling(1), 4);
        assert_eq!(tape.nodes()[4].kind(), Some(NodeKind::Int));
        assert_eq!(tape.nodes()[4].role(), Some(NodeRole::Value));
    }
}
