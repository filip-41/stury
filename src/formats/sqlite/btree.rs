//! `ReadAt`-backed SQLite 3 B-tree page reader and overflow chain assembler (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::format;
use alloc::sync::Arc;
use alloc::vec::Vec;

use crate::host::{CancelToken, IoError, ReadAt};
use crate::model::MAX_SCALAR_LEN;

use super::SqliteError;
use super::header::{SQLITE_HEADER_LEN, SqliteHeader};
use super::varint::take_varint;

/// Maximum B-tree nesting depth permitted during traversal.
pub(crate) const MAX_BTREE_DEPTH: usize = 64;

/// Default cap on materialized `WITHOUT ROWID` `trailing_cell` payload bytes during
/// [`partition_root_subtrees`] (falls back cleanly to a single cursor when exceeded).
pub const MAX_PARTITION_TRAILING_BYTES: usize = 1024 * 1024;

/// Per-worker contiguous read-ahead window used when the backing [`ReadAt`] does not expose an
/// in-memory slice (cuts APFS `pread()` vnode-lock contention by 16x–32x on 4–8 KiB pages).
const READ_AHEAD_BYTES: usize = 128 * 1024;

struct ReadAheadSlab {
    buf: Vec<u8>,
    start_off: u64,
    valid_len: usize,
}

impl ReadAheadSlab {
    #[inline]
    const fn new() -> Self {
        Self {
            buf: Vec::new(),
            start_off: 0,
            valid_len: 0,
        }
    }

    #[inline]
    fn get_page(&self, off: u64, ps: usize) -> Option<&[u8]> {
        let rel_u64 = off.checked_sub(self.start_off)?;
        let rel = usize::try_from(rel_u64).ok()?;
        let end = rel.checked_add(ps)?;
        if end <= self.valid_len {
            Some(&self.buf[rel..end])
        } else {
            None
        }
    }

    #[inline]
    fn capacity_bytes(&self) -> usize {
        self.buf.capacity()
    }
}

/// B-tree page type: interior index B-tree page (`WITHOUT ROWID` / index).
pub const PAGE_INTERIOR_INDEX: u8 = 0x02;
/// B-tree page type: interior table B-tree page.
pub const PAGE_INTERIOR_TABLE: u8 = 0x05;
/// B-tree page type: leaf index B-tree page (`WITHOUT ROWID` / index).
pub const PAGE_LEAF_INDEX: u8 = 0x0A;
/// B-tree page type: leaf table B-tree page.
pub const PAGE_LEAF_TABLE: u8 = 0x0D;

/// Dense growable bitset for tracking visited SQLite page numbers in O(1) time and 1 bit/page.
#[derive(Debug, Clone, Default)]
pub(crate) struct PageBitset {
    words: Vec<u64>,
}

impl PageBitset {
    /// Creates an empty bitset.
    #[inline]
    pub(crate) const fn new() -> Self {
        Self { words: Vec::new() }
    }

    /// Returns `true` if `page_no` is already marked in the bitset.
    #[inline]
    pub(crate) fn contains(&self, page_no: u32) -> bool {
        let idx = (page_no as usize) >> 6;
        self.words
            .get(idx)
            .is_some_and(|w| (*w & (1u64 << (page_no & 63))) != 0)
    }

    /// Marks `page_no` as present. Returns `true` if it was newly inserted, `false` if already set.
    #[inline]
    pub(crate) fn insert(&mut self, page_no: u32) -> bool {
        let idx = (page_no as usize) >> 6;
        if idx >= self.words.len() {
            self.words.resize(idx + 1, 0);
        }
        let mask = 1u64 << (page_no & 63);
        let word = &mut self.words[idx];
        if (*word & mask) != 0 {
            false
        } else {
            *word |= mask;
            true
        }
    }

    /// Returns `true` if `self` and `other` share no set page numbers.
    #[inline]
    pub(crate) fn is_disjoint(&self, other: &PageBitset) -> bool {
        self.words
            .iter()
            .zip(other.words.iter())
            .all(|(&a, &b)| (a & b) == 0)
    }

    /// Merges `other` into `self` if and only if they share zero set pages.
    /// Returns `false` (leaving `self` unmodified) if any overlap exists.
    #[inline]
    pub(crate) fn merge_disjoint(&mut self, other: &PageBitset) -> bool {
        if !self.is_disjoint(other) {
            return false;
        }
        if other.words.len() > self.words.len() {
            self.words.resize(other.words.len(), 0);
        }
        for (dst, &src) in self.words.iter_mut().zip(other.words.iter()) {
            *dst |= src;
        }
        true
    }

    /// Approximate heap bytes occupied by this bitset.
    #[inline]
    pub(crate) fn capacity_bytes(&self) -> usize {
        self.words.capacity() * core::mem::size_of::<u64>()
    }
}

/// Zero-copy page storage: borrows directly from `ReadAt::as_slice()` when supported, or holds
/// a pooled owned `Vec<u8>` buffer for random-access file readers.
#[derive(Debug, Clone)]
enum PageStorage {
    Borrowed { offset: usize, len: usize },
    Owned(Vec<u8>),
}

#[inline(always)]
fn page_slice<'a, R: ReadAt + ?Sized>(storage: &'a PageStorage, reader: &'a R) -> &'a [u8] {
    match storage {
        PageStorage::Borrowed { offset, len } => {
            let all = reader
                .as_slice()
                .expect("borrowed SQLite page requires ReadAt::as_slice");
            &all[*offset..*offset + *len]
        }
        PageStorage::Owned(v) => v.as_slice(),
    }
}

/// Compact 16-byte validated metadata for a single leaf cell cached during page validation.
#[derive(Debug, Clone, Copy)]
struct LeafCellMeta {
    rowid: i64,
    pos: u16,
    local_len: u16,
    total_len: u32,
}

/// One disjoint child subtree produced by [`partition_root_subtrees`].
#[derive(Debug, Clone)]
pub struct BtreeSubtree {
    /// Root page number of this child subtree.
    pub root_page: u32,
    /// For `PAGE_INTERIOR_INDEX` (`WITHOUT ROWID`), the interior cell that logically follows
    /// `root_page` in sorted key order. Always `None` for table B-trees.
    pub trailing_cell: Option<BtreeCell>,
}

/// Result of partitioning a B-tree root into disjoint child subtrees for parallel scanning.
#[derive(Debug, Clone)]
pub struct BtreePartition {
    /// Interior pages already visited and validated while partitioning.
    pub(crate) visited_interior: PageBitset,
    /// Overflow pages referenced by `trailing_cell` payloads on interior index pages.
    pub(crate) seen_overflow: PageBitset,
    /// Ordered disjoint child subtrees.
    pub subtrees: Vec<BtreeSubtree>,
}

impl BtreePartition {
    /// Checks that a finished subtree's visited and overflow bitsets do not overlap `self`'s
    /// accumulated sets (or cross-collide between B-tree and overflow pages), then merges them.
    pub(crate) fn check_and_merge(
        &mut self,
        sub_visited: &PageBitset,
        sub_overflow: &PageBitset,
    ) -> Result<(), SqliteError> {
        if !self.visited_interior.is_disjoint(sub_visited)
            || !self.visited_interior.is_disjoint(sub_overflow)
            || !self.seen_overflow.is_disjoint(sub_visited)
            || !self.seen_overflow.is_disjoint(sub_overflow)
        {
            return Err(SqliteError::Corrupt(
                "cycle or shared page detected across SQLite B-tree subtrees".into(),
            ));
        }
        let _ = self.visited_interior.merge_disjoint(sub_visited);
        let _ = self.seen_overflow.merge_disjoint(sub_overflow);
        Ok(())
    }

    /// Returns shared immutable snapshots of the interior and overflow pages already visited
    /// during root partitioning so parallel workers reject back-edges and shared pages immediately.
    pub(crate) fn base_sets(&self) -> (Arc<PageBitset>, Arc<PageBitset>) {
        (
            Arc::new(self.visited_interior.clone()),
            Arc::new(self.seen_overflow.clone()),
        )
    }
}

/// Thin adapter allowing borrowed `&R` readers to share `BtreeCore<R>` with owned readers.
struct BorrowReadAt<'a, R: ReadAt + ?Sized>(&'a R);

impl<R: ReadAt + ?Sized> ReadAt for BorrowReadAt<'_, R> {
    #[inline]
    fn len(&self) -> u64 {
        self.0.len()
    }
    #[inline]
    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        self.0.read_exact_at(offset, buf)
    }
    #[inline]
    fn as_slice(&self) -> Option<&[u8]> {
        self.0.as_slice()
    }
}

/// Single owned cell yielded by a streaming B-tree scan.
#[derive(Debug, Clone)]
pub struct BtreeCell {
    /// Table rowid for table B-tree leaf cells (`None` for index / `WITHOUT ROWID` cells).
    pub rowid: Option<i64>,
    /// Fully assembled SQLite record payload bytes (including any overflow pages).
    pub payload: Vec<u8>,
}

/// Zero-copy borrowed cell yielded by [`BtreeCursor::next_cell_ref`] /
/// [`OwnedBtreeCursor::next_cell_ref`]. Local-only cells borrow directly from the cached page frame.
#[derive(Debug, Clone, Copy)]
pub struct BtreeCellRef<'a> {
    /// Table rowid for table B-tree leaf cells (`None` for index / `WITHOUT ROWID` cells).
    pub rowid: Option<i64>,
    /// Fully assembled SQLite record payload bytes (borrowed until the next cursor step).
    pub payload: &'a [u8],
}

#[derive(Debug, Clone, Copy)]
struct PageHeader {
    page_type: u8,
    cell_count: usize,
    cell_content_start: usize,
    ptr_array_start: usize,
    right_child: Option<u32>,
}

#[inline]
fn be_u16(b: &[u8], off: usize) -> u16 {
    u16::from_be_bytes([b[off], b[off + 1]])
}

#[inline]
fn be_u32(b: &[u8], off: usize) -> u32 {
    u32::from_be_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

fn parse_page_header(
    page_no: u32,
    page: &[u8],
    usable_size: usize,
) -> Result<PageHeader, SqliteError> {
    let hdr_off = if page_no == 1 { SQLITE_HEADER_LEN } else { 0 };
    if usable_size > page.len() || hdr_off + 8 > usable_size {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page {page_no} too small for B-tree header"
        )));
    }
    let page_type = page[hdr_off];
    let hdr_len = match page_type {
        PAGE_INTERIOR_INDEX | PAGE_INTERIOR_TABLE => 12usize,
        PAGE_LEAF_INDEX | PAGE_LEAF_TABLE => 8usize,
        other => {
            return Err(SqliteError::Corrupt(format!(
                "invalid SQLite B-tree page type 0x{other:02x} on page {page_no}"
            )));
        }
    };
    if hdr_off + hdr_len > usable_size {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page {page_no} truncated inside B-tree header"
        )));
    }
    let cell_count = usize::from(be_u16(page, hdr_off + 3));
    let raw_content_start = be_u16(page, hdr_off + 5);
    let cell_content_start = if raw_content_start == 0 {
        65_536usize
    } else {
        usize::from(raw_content_start)
    };
    let ptr_array_start = hdr_off + hdr_len;
    let ptr_array_bytes = cell_count
        .checked_mul(2)
        .ok_or_else(|| SqliteError::Corrupt("cell pointer array size overflow".into()))?;
    let ptr_array_end = ptr_array_start
        .checked_add(ptr_array_bytes)
        .ok_or_else(|| SqliteError::Corrupt("cell pointer array offset overflow".into()))?;
    if ptr_array_end > usable_size {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page {page_no} cell pointer array exceeds usable size"
        )));
    }
    if cell_content_start > usable_size {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page {page_no} cell content start {cell_content_start} exceeds usable size {usable_size}"
        )));
    }
    if cell_count > 0 && ptr_array_end > cell_content_start {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page {page_no} cell pointer array overlaps cell content area"
        )));
    }
    let right_child = if hdr_len == 12 {
        Some(be_u32(page, hdr_off + 8))
    } else {
        None
    };
    Ok(PageHeader {
        page_type,
        cell_count,
        cell_content_start,
        ptr_array_start,
        right_child,
    })
}

#[inline]
fn cell_ptr(
    page_no: u32,
    page: &[u8],
    hdr: PageHeader,
    idx: usize,
    usable_size: usize,
) -> Result<usize, SqliteError> {
    let off = hdr.ptr_array_start + idx * 2;
    let cp = usize::from(be_u16(page, off));
    let ptr_array_end = hdr.ptr_array_start + hdr.cell_count * 2;
    if cp < ptr_array_end || cp < hdr.cell_content_start || cp >= usable_size {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page {page_no} cell pointer {cp} out of valid bounds [{}, {usable_size})",
            ptr_array_end.max(hdr.cell_content_start)
        )));
    }
    Ok(cp)
}

/// Computes the number of payload bytes stored locally on the B-tree page (per SQLite §1.6).
#[inline]
pub(crate) const fn local_payload_len(
    payload_len: usize,
    usable_size: usize,
    is_table_leaf: bool,
) -> usize {
    let u = usable_size;
    let x = if is_table_leaf {
        u - 35
    } else {
        ((u - 12) * 64 / 255) - 23
    };
    if payload_len <= x {
        return payload_len;
    }
    let m = ((u - 12) * 32 / 255) - 23;
    let k = m + ((payload_len - m) % (u - 4));
    if k <= x { k } else { m }
}

#[inline]
fn validate_payload_bounds(
    page_no: u32,
    pos: usize,
    raw_payload_len: u64,
    usable: usize,
    max_pages: u32,
    is_table_leaf: bool,
) -> Result<(usize, usize, usize), SqliteError> {
    let total = usize::try_from(raw_payload_len)
        .map_err(|_| SqliteError::Corrupt("SQLite payload length overflows usize".into()))?;
    if total > MAX_SCALAR_LEN {
        return Err(SqliteError::Corrupt(format!(
            "SQLite payload length {total} exceeds MAX_SCALAR_LEN ({MAX_SCALAR_LEN})"
        )));
    }
    let local = local_payload_len(total, usable, is_table_leaf);
    let local_end = pos
        .checked_add(local)
        .ok_or_else(|| SqliteError::Corrupt("SQLite local payload offset overflow".into()))?;
    if local_end > usable {
        return Err(SqliteError::Corrupt(format!(
            "SQLite cell local payload overflows page {page_no}"
        )));
    }
    let cell_end = if local < total {
        let ovf_ptr_end = local_end.checked_add(4).ok_or_else(|| {
            SqliteError::Corrupt("SQLite overflow pointer offset overflow".into())
        })?;
        if ovf_ptr_end > usable {
            return Err(SqliteError::Corrupt(format!(
                "SQLite cell overflow pointer exceeds page {page_no}"
            )));
        }
        let remaining = total - local;
        let max_chunk = usable - 4;
        let max_overflow_bytes =
            u64::from(max_pages.saturating_sub(1)).saturating_mul(max_chunk as u64);
        if (remaining as u64) > max_overflow_bytes {
            return Err(SqliteError::Corrupt(format!(
                "SQLite overflow payload ({remaining} bytes) exceeds maximum possible database capacity ({max_overflow_bytes} bytes)"
            )));
        }
        ovf_ptr_end
    } else {
        local_end
    };
    Ok((total, local, cell_end))
}

/// Parses one cell on `page` starting at cell pointer `cp`, validates its bounds, and returns
/// its exclusive end offset on `page`. When `cells` is `Some` and the page is a leaf page,
/// appends validated [`LeafCellMeta`] metadata (rejecting `u16`/`u32` truncation on 64 KiB pages).
#[allow(clippy::too_many_arguments)]
fn parse_cell_end(
    page_no: u32,
    page: &[u8],
    page_type: u8,
    cp: usize,
    usable: usize,
    max_pages: u32,
    cells: Option<&mut Vec<LeafCellMeta>>,
) -> Result<usize, SqliteError> {
    let usable_slice = &page[..usable];
    match page_type {
        PAGE_LEAF_TABLE => {
            let mut pos = cp;
            let payload_len = take_varint(usable_slice, &mut pos)?;
            let rowid = take_varint(usable_slice, &mut pos)? as i64;
            let (total, local, end) =
                validate_payload_bounds(page_no, pos, payload_len, usable, max_pages, true)?;
            if let Some(out) = cells {
                let pos_u16 = if local == 0 && total == 0 {
                    0
                } else {
                    u16::try_from(pos).map_err(|_| {
                        SqliteError::Corrupt(format!(
                            "SQLite cell payload offset {pos} overflows u16 on page {page_no}"
                        ))
                    })?
                };
                let local_u16 = u16::try_from(local).map_err(|_| {
                    SqliteError::Corrupt(format!(
                        "SQLite cell local payload length {local} overflows u16 on page {page_no}"
                    ))
                })?;
                let total_u32 = u32::try_from(total).map_err(|_| {
                    SqliteError::Corrupt(format!(
                        "SQLite cell total payload length {total} overflows u32 on page {page_no}"
                    ))
                })?;
                out.push(LeafCellMeta {
                    rowid,
                    pos: pos_u16,
                    local_len: local_u16,
                    total_len: total_u32,
                });
            }
            Ok(end)
        }
        PAGE_LEAF_INDEX => {
            let mut pos = cp;
            let payload_len = take_varint(usable_slice, &mut pos)?;
            let (total, local, end) =
                validate_payload_bounds(page_no, pos, payload_len, usable, max_pages, false)?;
            if let Some(out) = cells {
                let pos_u16 = if local == 0 && total == 0 {
                    0
                } else {
                    u16::try_from(pos).map_err(|_| {
                        SqliteError::Corrupt(format!(
                            "SQLite cell payload offset {pos} overflows u16 on page {page_no}"
                        ))
                    })?
                };
                let local_u16 = u16::try_from(local).map_err(|_| {
                    SqliteError::Corrupt(format!(
                        "SQLite cell local payload length {local} overflows u16 on page {page_no}"
                    ))
                })?;
                let total_u32 = u32::try_from(total).map_err(|_| {
                    SqliteError::Corrupt(format!(
                        "SQLite cell total payload length {total} overflows u32 on page {page_no}"
                    ))
                })?;
                out.push(LeafCellMeta {
                    rowid: 0,
                    pos: pos_u16,
                    local_len: local_u16,
                    total_len: total_u32,
                });
            }
            Ok(end)
        }
        PAGE_INTERIOR_TABLE => {
            if cp + 4 > usable {
                return Err(SqliteError::Corrupt(format!(
                    "truncated interior table cell on page {page_no}"
                )));
            }
            let mut pos = cp + 4;
            let _key = take_varint(usable_slice, &mut pos)?;
            Ok(pos)
        }
        PAGE_INTERIOR_INDEX => {
            if cp + 4 > usable {
                return Err(SqliteError::Corrupt(format!(
                    "truncated interior index cell on page {page_no}"
                )));
            }
            let mut pos = cp + 4;
            let payload_len = take_varint(usable_slice, &mut pos)?;
            let (_, _, end) =
                validate_payload_bounds(page_no, pos, payload_len, usable, max_pages, false)?;
            Ok(end)
        }
        _ => unreachable!(),
    }
}

/// Validates that every cell pointer on `page` parses in-bounds and that no two cells overlap or
/// alias the same byte range (closing cell-overlap amplification bombs).
///
/// Uses an O(n) single-pass monotonicity check for the 99.9% SQLite layout (strictly decreasing or
/// strictly increasing cell offsets), falling back to sorting `spans` only when non-monotonic.
/// On leaf pages (`PAGE_LEAF_TABLE` / `PAGE_LEAF_INDEX`), populates `cells` (when `Some`) with
/// validated [`LeafCellMeta`] entries so `next_cell_ref` avoids re-parsing cell pointers/varints.
#[allow(clippy::too_many_arguments)]
fn validate_page_cells(
    page_no: u32,
    page: &[u8],
    hdr: PageHeader,
    usable: usize,
    max_pages: u32,
    spans: &mut Vec<(usize, usize)>,
    mut cells: Option<&mut Vec<LeafCellMeta>>,
) -> Result<(), SqliteError> {
    let is_leaf = matches!(hdr.page_type, PAGE_LEAF_TABLE | PAGE_LEAF_INDEX);
    if is_leaf && let Some(out) = cells.as_deref_mut() {
        out.clear();
        if hdr.cell_count > 0 {
            out.reserve(hdr.cell_count);
        }
    }
    if hdr.cell_count == 0 {
        return Ok(());
    }
    let mut prev_cp = usize::MAX;
    let mut prev_end = 0usize;
    let mut mono_dec = true;
    let mut mono_inc = true;

    for idx in 0..hdr.cell_count {
        let cp = cell_ptr(page_no, page, hdr, idx, usable)?;
        let cell_end = parse_cell_end(
            page_no,
            page,
            hdr.page_type,
            cp,
            usable,
            max_pages,
            cells.as_deref_mut(),
        )?;
        if cell_end <= cp || cell_end > usable {
            return Err(SqliteError::Corrupt(format!(
                "invalid SQLite cell span [{cp}, {cell_end}) on page {page_no}"
            )));
        }
        if idx > 0 {
            if cell_end > prev_cp {
                mono_dec = false;
            }
            if cp < prev_end {
                mono_inc = false;
            }
        }
        prev_cp = cp;
        prev_end = cell_end;
    }

    if !mono_dec && !mono_inc {
        spans.clear();
        spans.reserve(hdr.cell_count);
        for idx in 0..hdr.cell_count {
            let cp = cell_ptr(page_no, page, hdr, idx, usable)?;
            let cell_end =
                parse_cell_end(page_no, page, hdr.page_type, cp, usable, max_pages, None)?;
            spans.push((cp, cell_end));
        }
        spans.sort_unstable_by_key(|&(s, _)| s);
        for w in spans.windows(2) {
            if w[0].1 > w[1].0 {
                return Err(SqliteError::Corrupt(format!(
                    "overlapping or duplicate SQLite cell spans [{}, {}) and [{}, {}) on page {page_no}",
                    w[0].0, w[0].1, w[1].0, w[1].1
                )));
            }
        }
    }
    Ok(())
}

/// Reads a validated page into `buf`, optionally serving/refilling a contiguous read-ahead slab.
fn read_page_with_slab<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    page_no: u32,
    buf: &mut Vec<u8>,
    slab: Option<&mut ReadAheadSlab>,
) -> Result<(), SqliteError> {
    if page_no == 0 || page_no > max_pages {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page number {page_no} out of bounds (1..={max_pages})"
        )));
    }
    let ps = header.page_size as usize;
    if buf.len() != ps {
        buf.resize(ps, 0);
    }
    let off = u64::from(page_no - 1)
        .checked_mul(u64::from(header.page_size))
        .ok_or_else(|| SqliteError::Corrupt("SQLite page offset overflow".into()))?;
    if let Some(s) = slab {
        if let Some(hit) = s.get_page(off, ps) {
            buf.copy_from_slice(hit);
            return Ok(());
        }
        if ps < READ_AHEAD_BYTES {
            let avail = usize::try_from(reader.len().saturating_sub(off))
                .unwrap_or(READ_AHEAD_BYTES)
                .min(READ_AHEAD_BYTES);
            if avail >= ps {
                if s.buf.len() < avail {
                    s.buf.resize(avail, 0);
                }
                if let Err(e) = reader.read_exact_at(off, &mut s.buf[..avail]) {
                    s.valid_len = 0;
                    return Err(e.into());
                }
                s.start_off = off;
                s.valid_len = avail;
                buf.copy_from_slice(&s.buf[..ps]);
                return Ok(());
            }
        }
    }
    reader.read_exact_at(off, buf)?;
    Ok(())
}

/// Reads a validated page into `buf`.
pub(crate) fn read_page<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    page_no: u32,
    buf: &mut Vec<u8>,
) -> Result<(), SqliteError> {
    read_page_with_slab(reader, header, max_pages, page_no, buf, None)
}

/// Borrows a page directly from `ReadAt::as_slice()` when available, or reads into a pooled
/// `Vec<u8>` buffer (via the per-worker read-ahead slab) otherwise.
fn read_page_storage<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    page_no: u32,
    free_pages: &mut Vec<Vec<u8>>,
    slab: Option<&mut ReadAheadSlab>,
) -> Result<PageStorage, SqliteError> {
    if page_no == 0 || page_no > max_pages {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page number {page_no} out of bounds (1..={max_pages})"
        )));
    }
    let ps = header.page_size as usize;
    let off = u64::from(page_no - 1)
        .checked_mul(u64::from(header.page_size))
        .ok_or_else(|| SqliteError::Corrupt("SQLite page offset overflow".into()))?;
    if let Some(all) = reader.as_slice() {
        let start = usize::try_from(off)
            .map_err(|_| SqliteError::Corrupt("SQLite page offset overflow".into()))?;
        let end = start
            .checked_add(ps)
            .ok_or_else(|| SqliteError::Corrupt("SQLite page offset overflow".into()))?;
        if end > all.len() {
            return Err(SqliteError::Corrupt("unexpected end of SQLite file".into()));
        }
        return Ok(PageStorage::Borrowed {
            offset: start,
            len: ps,
        });
    }
    let mut buf = free_pages.pop().unwrap_or_default();
    read_page_with_slab(reader, header, max_pages, page_no, &mut buf, slab)?;
    Ok(PageStorage::Owned(buf))
}

/// Assembles a cell's overflow payload chain using already-validated `(pos, local, total)`.
#[allow(clippy::too_many_arguments)]
fn load_overflow_payload<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    page: &[u8],
    pos: usize,
    local: usize,
    total: usize,
    base_visited: Option<&PageBitset>,
    base_overflow: Option<&PageBitset>,
    visited_btree: &PageBitset,
    seen_overflow: &mut PageBitset,
    ovf_buf: &mut Vec<u8>,
    ovf_payload: &mut Vec<u8>,
    mut slab: Option<&mut ReadAheadSlab>,
) -> Result<(), SqliteError> {
    let usable = header.usable_size as usize;
    let ps = header.page_size as usize;
    let local_end = pos + local;
    let mut remaining = total - local;
    let max_chunk = usable - 4;
    let mut next_page = be_u32(page, local_end);
    if next_page == 0 || next_page > max_pages {
        return Err(SqliteError::Corrupt(format!(
            "invalid SQLite overflow page pointer {next_page} (1..={max_pages})"
        )));
    }

    ovf_payload.clear();
    ovf_payload
        .try_reserve_exact(local)
        .map_err(|_| SqliteError::OutOfMemory)?;
    ovf_payload.extend_from_slice(&page[pos..local_end]);

    let slice_opt = reader.as_slice();
    while remaining > 0 {
        if next_page == 0 || next_page > max_pages {
            return Err(SqliteError::Corrupt(format!(
                "invalid SQLite overflow page pointer {next_page} (1..={max_pages})"
            )));
        }
        if base_visited.is_some_and(|b| b.contains(next_page))
            || base_overflow.is_some_and(|b| b.contains(next_page))
            || visited_btree.contains(next_page)
        {
            return Err(SqliteError::Corrupt(format!(
                "cycle detected in SQLite overflow page chain at page {next_page}"
            )));
        }
        if !seen_overflow.insert(next_page) {
            return Err(SqliteError::Corrupt(format!(
                "shared SQLite overflow page {next_page} referenced more than once"
            )));
        }
        let take = remaining.min(max_chunk);
        ovf_payload
            .try_reserve(take)
            .map_err(|_| SqliteError::OutOfMemory)?;
        if let Some(all) = slice_opt {
            let off = (next_page as usize - 1)
                .checked_mul(ps)
                .ok_or_else(|| SqliteError::Corrupt("SQLite page offset overflow".into()))?;
            let end = off
                .checked_add(ps)
                .ok_or_else(|| SqliteError::Corrupt("SQLite page offset overflow".into()))?;
            let ovf_page = all
                .get(off..end)
                .ok_or_else(|| SqliteError::Corrupt("unexpected end of SQLite file".into()))?;
            ovf_payload.extend_from_slice(&ovf_page[4..4 + take]);
            next_page = be_u32(ovf_page, 0);
        } else {
            read_page_with_slab(
                reader,
                header,
                max_pages,
                next_page,
                ovf_buf,
                slab.as_deref_mut(),
            )?;
            ovf_payload.extend_from_slice(&ovf_buf[4..4 + take]);
            next_page = be_u32(ovf_buf, 0);
        }
        remaining -= take;
    }
    if next_page != 0 {
        return Err(SqliteError::Corrupt(format!(
            "SQLite overflow chain has trailing non-zero next page pointer {next_page}"
        )));
    }
    Ok(())
}

/// Reads a cell payload for interior index cells where `(local, total)` are not pre-cached.
#[allow(clippy::too_many_arguments)]
fn load_cell_payload<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    page_no: u32,
    page: &[u8],
    pos: usize,
    raw_payload_len: u64,
    is_table_leaf: bool,
    base_visited: Option<&PageBitset>,
    base_overflow: Option<&PageBitset>,
    visited_btree: &PageBitset,
    seen_overflow: &mut PageBitset,
    ovf_buf: &mut Vec<u8>,
    ovf_payload: &mut Vec<u8>,
    slab: Option<&mut ReadAheadSlab>,
) -> Result<(usize, bool), SqliteError> {
    let usable = header.usable_size as usize;
    let (total, local, _cell_end) = validate_payload_bounds(
        page_no,
        pos,
        raw_payload_len,
        usable,
        max_pages,
        is_table_leaf,
    )?;
    if local == total {
        return Ok((total, false));
    }
    load_overflow_payload(
        reader,
        header,
        max_pages,
        page,
        pos,
        local,
        total,
        base_visited,
        base_overflow,
        visited_btree,
        seen_overflow,
        ovf_buf,
        ovf_payload,
        slab,
    )?;
    Ok((total, true))
}

/// Partitions a B-tree root into disjoint ordered child subtrees for parallel scanning.
///
/// Expands at most 2 interior levels when the root alone has fewer than `target_subtrees`
/// children. Returns `Ok(None)` when the root is a leaf page, has fewer than 2 children, or
/// materializing `WITHOUT ROWID` `trailing_cell` payloads would exceed `max_trailing_bytes` (use a
/// single cursor instead).
#[allow(clippy::too_many_arguments)]
pub fn partition_root_subtrees<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    root_page: u32,
    is_index: bool,
    target_subtrees: usize,
    max_trailing_bytes: usize,
    cancel: &dyn CancelToken,
) -> Result<Option<BtreePartition>, SqliteError> {
    if root_page == 0 || root_page > max_pages {
        return Err(SqliteError::Corrupt(format!(
            "SQLite page number {root_page} out of range (1..={max_pages})"
        )));
    }
    let usable = header.usable_size as usize;
    let mut visited_interior = PageBitset::new();
    let mut seen_overflow = PageBitset::new();
    let mut free_pages = Vec::new();
    let mut spans = Vec::new();
    let mut ovf_buf = Vec::new();
    let mut ovf_payload = Vec::new();
    let mut trailing_bytes = 0usize;
    let mut trailing_exceeded = false;

    let extract_interior = |page_no: u32,
                            visited_int: &mut PageBitset,
                            seen_ovf: &mut PageBitset,
                            free_p: &mut Vec<Vec<u8>>,
                            sp: &mut Vec<(usize, usize)>,
                            ob: &mut Vec<u8>,
                            op: &mut Vec<u8>,
                            tb: &mut usize,
                            te: &mut bool|
     -> Result<Option<Vec<BtreeSubtree>>, SqliteError> {
        if cancel.is_cancelled() {
            return Err(SqliteError::Cancelled);
        }
        if page_no == 0 || page_no > max_pages {
            return Err(SqliteError::Corrupt(format!(
                "SQLite page number {page_no} out of range (1..={max_pages})"
            )));
        }
        if visited_int.contains(page_no) || seen_ovf.contains(page_no) {
            return Err(SqliteError::Corrupt(format!(
                "cycle detected in SQLite B-tree at page {page_no}"
            )));
        }
        let storage = read_page_storage(reader, header, max_pages, page_no, free_p, None)?;
        let page = page_slice(&storage, reader);
        let hdr = parse_page_header(page_no, page, usable)?;
        let ok_type = if is_index {
            matches!(hdr.page_type, PAGE_INTERIOR_INDEX | PAGE_LEAF_INDEX)
        } else {
            matches!(hdr.page_type, PAGE_INTERIOR_TABLE | PAGE_LEAF_TABLE)
        };
        if !ok_type {
            return Err(SqliteError::Corrupt(format!(
                "unexpected SQLite B-tree page type 0x{:02x} on page {page_no}",
                hdr.page_type
            )));
        }
        if matches!(hdr.page_type, PAGE_LEAF_TABLE | PAGE_LEAF_INDEX) {
            if let PageStorage::Owned(v) = storage {
                free_p.push(v);
            }
            return Ok(None);
        }
        validate_page_cells(page_no, page, hdr, usable, max_pages, sp, None)?;
        visited_int.insert(page_no);
        let mut out = Vec::with_capacity(hdr.cell_count + 1);
        for idx in 0..hdr.cell_count {
            if (idx & 63) == 0 && cancel.is_cancelled() {
                return Err(SqliteError::Cancelled);
            }
            let cp = cell_ptr(page_no, page, hdr, idx, usable)?;
            let left_child = be_u32(page, cp);
            if left_child == 0 || left_child > max_pages {
                return Err(SqliteError::Corrupt(format!(
                    "SQLite page number {left_child} out of range (1..={max_pages})"
                )));
            }
            let trailing_cell = if hdr.page_type == PAGE_INTERIOR_INDEX {
                let mut pos = cp + 4;
                let payload_len = take_varint(&page[..usable], &mut pos)?;
                let (total_est, _, _) =
                    validate_payload_bounds(page_no, pos, payload_len, usable, max_pages, false)?;
                let Some(next_tb) = tb.checked_add(total_est) else {
                    *te = true;
                    if let PageStorage::Owned(v) = storage {
                        free_p.push(v);
                    }
                    return Ok(None);
                };
                if next_tb > max_trailing_bytes {
                    *te = true;
                    if let PageStorage::Owned(v) = storage {
                        free_p.push(v);
                    }
                    return Ok(None);
                }
                *tb = next_tb;
                let (total, is_ovf) = load_cell_payload(
                    reader,
                    header,
                    max_pages,
                    page_no,
                    page,
                    pos,
                    payload_len,
                    false,
                    None,
                    None,
                    visited_int,
                    seen_ovf,
                    ob,
                    op,
                    None,
                )?;
                let payload = if is_ovf {
                    op[..total].to_vec()
                } else {
                    page[pos..pos + total].to_vec()
                };
                Some(BtreeCell {
                    rowid: None,
                    payload,
                })
            } else {
                None
            };
            out.push(BtreeSubtree {
                root_page: left_child,
                trailing_cell,
            });
        }
        if let Some(rc) = hdr.right_child {
            if rc == 0 || rc > max_pages {
                return Err(SqliteError::Corrupt(format!(
                    "SQLite page number {rc} out of range (1..={max_pages})"
                )));
            }
            out.push(BtreeSubtree {
                root_page: rc,
                trailing_cell: None,
            });
        }
        if let PageStorage::Owned(v) = storage {
            free_p.push(v);
        }
        Ok(Some(out))
    };

    let Some(mut subtrees) = extract_interior(
        root_page,
        &mut visited_interior,
        &mut seen_overflow,
        &mut free_pages,
        &mut spans,
        &mut ovf_buf,
        &mut ovf_payload,
        &mut trailing_bytes,
        &mut trailing_exceeded,
    )?
    else {
        return Ok(None);
    };

    // Expand one more interior level if the root has fewer than `target_subtrees` children.
    if subtrees.len() < target_subtrees.max(2) {
        let mut expanded = Vec::with_capacity(subtrees.len() * 8);
        for sub in subtrees {
            match extract_interior(
                sub.root_page,
                &mut visited_interior,
                &mut seen_overflow,
                &mut free_pages,
                &mut spans,
                &mut ovf_buf,
                &mut ovf_payload,
                &mut trailing_bytes,
                &mut trailing_exceeded,
            )? {
                Some(mut grandchildren) => {
                    if let Some(tc) = sub.trailing_cell
                        && let Some(last) = grandchildren.last_mut()
                    {
                        debug_assert!(last.trailing_cell.is_none());
                        last.trailing_cell = Some(tc);
                    }
                    expanded.extend(grandchildren);
                }
                None if trailing_exceeded => return Ok(None),
                None => expanded.push(sub),
            }
        }
        subtrees = expanded;
    }

    if subtrees.len() < 2 {
        return Ok(None);
    }

    // Verify no duplicate child roots or collisions with visited interior/overflow pages.
    let mut seen_children = PageBitset::new();
    for sub in &subtrees {
        if visited_interior.contains(sub.root_page)
            || seen_overflow.contains(sub.root_page)
            || !seen_children.insert(sub.root_page)
        {
            return Err(SqliteError::Corrupt(format!(
                "cycle or duplicate child page {} detected in SQLite B-tree root partition",
                sub.root_page
            )));
        }
    }

    Ok(Some(BtreePartition {
        visited_interior,
        seen_overflow,
        subtrees,
    }))
}

#[derive(Debug, Clone)]
struct StackFrame {
    page_no: u32,
    page_type: u8,
    page: PageStorage,
    hdr: PageHeader,
    /// Validated leaf cell metadata populated during `push_page` for leaf pages.
    cells: Vec<LeafCellMeta>,
    /// Next child/cell index to visit (`0..=cell_count`).
    next_idx: usize,
    /// For interior index pages (`0x02`), tracks whether the cell at `next_idx` should be emitted
    /// before descending to `next_idx + 1`.
    emit_cell: bool,
}

struct BtreeCore<R: ReadAt> {
    reader: R,
    header: SqliteHeader,
    max_pages: u32,
    is_index: bool,
    stack: Vec<StackFrame>,
    free_pages: Vec<Vec<u8>>,
    free_cells: Vec<Vec<LeafCellMeta>>,
    base_visited: Option<Arc<PageBitset>>,
    base_overflow: Option<Arc<PageBitset>>,
    visited: PageBitset,
    seen_overflow: PageBitset,
    read_ahead: Option<ReadAheadSlab>,
    ovf_buf: Vec<u8>,
    ovf_payload: Vec<u8>,
    spans_scratch: Vec<(usize, usize)>,
}

impl<R: ReadAt> BtreeCore<R> {
    #[allow(clippy::too_many_arguments)]
    fn open_with_base(
        reader: R,
        header: SqliteHeader,
        max_pages: u32,
        root_page: u32,
        is_index: bool,
        visited: PageBitset,
        seen_overflow: PageBitset,
        base_visited: Option<Arc<PageBitset>>,
        base_overflow: Option<Arc<PageBitset>>,
    ) -> Result<Self, SqliteError> {
        let read_ahead = if reader.as_slice().is_some() {
            None
        } else {
            Some(ReadAheadSlab::new())
        };
        let mut core = Self {
            reader,
            header,
            max_pages,
            is_index,
            stack: Vec::with_capacity(8),
            free_pages: Vec::new(),
            free_cells: Vec::new(),
            base_visited,
            base_overflow,
            visited,
            seen_overflow,
            read_ahead,
            ovf_buf: Vec::new(),
            ovf_payload: Vec::new(),
            spans_scratch: Vec::new(),
        };
        core.push_page(root_page)?;
        Ok(core)
    }

    fn push_page(&mut self, page_no: u32) -> Result<(), SqliteError> {
        if page_no == 0 || page_no > self.max_pages {
            return Err(SqliteError::Corrupt(format!(
                "SQLite page number {page_no} out of range (1..={})",
                self.max_pages
            )));
        }
        if self.stack.len() >= MAX_BTREE_DEPTH {
            return Err(SqliteError::Corrupt(format!(
                "SQLite B-tree exceeds maximum depth ({MAX_BTREE_DEPTH})"
            )));
        }
        if self
            .base_visited
            .as_ref()
            .is_some_and(|b| b.contains(page_no))
            || self
                .base_overflow
                .as_ref()
                .is_some_and(|b| b.contains(page_no))
            || !self.visited.insert(page_no)
            || self.seen_overflow.contains(page_no)
        {
            return Err(SqliteError::Corrupt(format!(
                "cycle detected in SQLite B-tree at page {page_no}"
            )));
        }
        let storage = read_page_storage(
            &self.reader,
            &self.header,
            self.max_pages,
            page_no,
            &mut self.free_pages,
            self.read_ahead.as_mut(),
        )?;
        let usable = self.header.usable_size as usize;
        let page = page_slice(&storage, &self.reader);
        let hdr = parse_page_header(page_no, page, usable)?;
        let ok_type = if self.is_index {
            matches!(hdr.page_type, PAGE_INTERIOR_INDEX | PAGE_LEAF_INDEX)
        } else {
            matches!(hdr.page_type, PAGE_INTERIOR_TABLE | PAGE_LEAF_TABLE)
        };
        if !ok_type {
            return Err(SqliteError::Corrupt(format!(
                "unexpected SQLite B-tree page type 0x{:02x} on page {page_no}",
                hdr.page_type
            )));
        }
        let mut cells = if matches!(hdr.page_type, PAGE_LEAF_TABLE | PAGE_LEAF_INDEX) {
            self.free_cells.pop().unwrap_or_default()
        } else {
            Vec::new()
        };
        validate_page_cells(
            page_no,
            page,
            hdr,
            usable,
            self.max_pages,
            &mut self.spans_scratch,
            if matches!(hdr.page_type, PAGE_LEAF_TABLE | PAGE_LEAF_INDEX) {
                Some(&mut cells)
            } else {
                None
            },
        )?;
        self.stack.push(StackFrame {
            page_no,
            page_type: hdr.page_type,
            page: storage,
            hdr,
            cells,
            next_idx: 0,
            emit_cell: false,
        });
        Ok(())
    }

    #[inline]
    fn pop_frame(&mut self) {
        if let Some(frame) = self.stack.pop() {
            if let PageStorage::Owned(v) = frame.page
                && self.free_pages.len() < MAX_BTREE_DEPTH
            {
                self.free_pages.push(v);
            }
            if frame.cells.capacity() > 0 && self.free_cells.len() < MAX_BTREE_DEPTH {
                self.free_cells.push(frame.cells);
            }
        }
    }

    fn next_cell_ref(&mut self) -> Result<Option<BtreeCellRef<'_>>, SqliteError> {
        let usable = self.header.usable_size as usize;
        loop {
            let (page_no, page_type, hdr, next_idx, emit_cell) = match self.stack.last() {
                Some(f) => (f.page_no, f.page_type, f.hdr, f.next_idx, f.emit_cell),
                None => return Ok(None),
            };
            match page_type {
                PAGE_LEAF_TABLE => {
                    if next_idx >= hdr.cell_count {
                        self.pop_frame();
                        continue;
                    }
                    let frame = self.stack.last_mut().unwrap();
                    frame.next_idx += 1;
                    let meta = frame.cells[next_idx];
                    let pos = meta.pos as usize;
                    let local = meta.local_len as usize;
                    let total = meta.total_len as usize;
                    let page = page_slice(&frame.page, &self.reader);
                    let payload = if local == total {
                        &page[pos..pos + total]
                    } else {
                        load_overflow_payload(
                            &self.reader,
                            &self.header,
                            self.max_pages,
                            page,
                            pos,
                            local,
                            total,
                            self.base_visited.as_deref(),
                            self.base_overflow.as_deref(),
                            &self.visited,
                            &mut self.seen_overflow,
                            &mut self.ovf_buf,
                            &mut self.ovf_payload,
                            self.read_ahead.as_mut(),
                        )?;
                        &self.ovf_payload[..total]
                    };
                    return Ok(Some(BtreeCellRef {
                        rowid: Some(meta.rowid),
                        payload,
                    }));
                }
                PAGE_LEAF_INDEX => {
                    if next_idx >= hdr.cell_count {
                        self.pop_frame();
                        continue;
                    }
                    let frame = self.stack.last_mut().unwrap();
                    frame.next_idx += 1;
                    let meta = frame.cells[next_idx];
                    let pos = meta.pos as usize;
                    let local = meta.local_len as usize;
                    let total = meta.total_len as usize;
                    let page = page_slice(&frame.page, &self.reader);
                    let payload = if local == total {
                        &page[pos..pos + total]
                    } else {
                        load_overflow_payload(
                            &self.reader,
                            &self.header,
                            self.max_pages,
                            page,
                            pos,
                            local,
                            total,
                            self.base_visited.as_deref(),
                            self.base_overflow.as_deref(),
                            &self.visited,
                            &mut self.seen_overflow,
                            &mut self.ovf_buf,
                            &mut self.ovf_payload,
                            self.read_ahead.as_mut(),
                        )?;
                        &self.ovf_payload[..total]
                    };
                    return Ok(Some(BtreeCellRef {
                        rowid: None,
                        payload,
                    }));
                }
                PAGE_INTERIOR_TABLE => {
                    if next_idx < hdr.cell_count {
                        let frame = self.stack.last_mut().unwrap();
                        frame.next_idx += 1;
                        let page = page_slice(&frame.page, &self.reader);
                        let cp = cell_ptr(page_no, page, hdr, next_idx, usable)?;
                        let left_child = be_u32(page, cp);
                        self.push_page(left_child)?;
                    } else if let Some(rc) = self.stack.last_mut().unwrap().hdr.right_child.take() {
                        self.push_page(rc)?;
                    } else {
                        self.pop_frame();
                    }
                }
                PAGE_INTERIOR_INDEX => {
                    if emit_cell {
                        let frame = self.stack.last_mut().unwrap();
                        frame.emit_cell = false;
                        frame.next_idx += 1;
                        let page = page_slice(&frame.page, &self.reader);
                        let cp = cell_ptr(page_no, page, hdr, next_idx, usable)?;
                        let mut pos = cp + 4;
                        let payload_len = take_varint(&page[..usable], &mut pos)?;
                        let (total, is_ovf) = load_cell_payload(
                            &self.reader,
                            &self.header,
                            self.max_pages,
                            page_no,
                            page,
                            pos,
                            payload_len,
                            false,
                            self.base_visited.as_deref(),
                            self.base_overflow.as_deref(),
                            &self.visited,
                            &mut self.seen_overflow,
                            &mut self.ovf_buf,
                            &mut self.ovf_payload,
                            self.read_ahead.as_mut(),
                        )?;
                        let payload = if is_ovf {
                            &self.ovf_payload[..total]
                        } else {
                            let f = self.stack.last().unwrap();
                            &page_slice(&f.page, &self.reader)[pos..pos + total]
                        };
                        return Ok(Some(BtreeCellRef {
                            rowid: None,
                            payload,
                        }));
                    }
                    if next_idx < hdr.cell_count {
                        let frame = self.stack.last_mut().unwrap();
                        frame.emit_cell = true;
                        let page = page_slice(&frame.page, &self.reader);
                        let cp = cell_ptr(page_no, page, hdr, next_idx, usable)?;
                        let left_child = be_u32(page, cp);
                        self.push_page(left_child)?;
                    } else if let Some(rc) = self.stack.last_mut().unwrap().hdr.right_child.take() {
                        self.push_page(rc)?;
                    } else {
                        self.pop_frame();
                    }
                }
                _ => unreachable!(),
            }
        }
    }
    /// Approximate bytes retained in page pool, cell cache, and overflow scratch buffers.
    #[inline]
    fn retained_bytes(&self) -> usize {
        let stack_b: usize = self
            .stack
            .iter()
            .map(|f| {
                let pb = match &f.page {
                    PageStorage::Borrowed { .. } => 0,
                    PageStorage::Owned(v) => v.capacity(),
                };
                pb + f.cells.capacity() * core::mem::size_of::<LeafCellMeta>()
            })
            .sum();
        let pool_b: usize = self.free_pages.iter().map(Vec::capacity).sum();
        let cell_pool_b: usize = self
            .free_cells
            .iter()
            .map(|c| c.capacity() * core::mem::size_of::<LeafCellMeta>())
            .sum();
        stack_b
            + pool_b
            + cell_pool_b
            + self
                .read_ahead
                .as_ref()
                .map_or(0, ReadAheadSlab::capacity_bytes)
            + self.ovf_buf.capacity()
            + self.ovf_payload.capacity()
            + self.visited.capacity_bytes()
            + self.seen_overflow.capacity_bytes()
    }
}

/// Iterative, streaming, cycle-checked B-tree cursor supporting both table B-trees (`0x05`/`0x0D`)
/// and index B-trees (`0x02`/`0x0A`, used by `WITHOUT ROWID` tables).
pub struct BtreeCursor<'a, R: ReadAt + ?Sized> {
    core: BtreeCore<BorrowReadAt<'a, R>>,
}

/// Owned, `'static`-compatible variant of [`BtreeCursor`] for streaming [`crate::model::columnar::MorselSource`]s.
pub struct OwnedBtreeCursor<R: ReadAt> {
    core: BtreeCore<R>,
}

impl<'a, R: ReadAt + ?Sized> BtreeCursor<'a, R> {
    /// Opens a streaming B-tree cursor rooted at `root_page`.
    pub fn open(
        reader: &'a R,
        header: SqliteHeader,
        max_pages: u32,
        root_page: u32,
        is_index: bool,
    ) -> Result<Self, SqliteError> {
        Self::open_with_sets(
            reader,
            header,
            max_pages,
            root_page,
            is_index,
            PageBitset::new(),
            PageBitset::new(),
        )
    }

    /// Opens a streaming B-tree cursor carrying pre-populated visited B-tree and overflow page
    /// bitsets (used by full-database validation to detect cross-table/index page reuse).
    pub(crate) fn open_with_sets(
        reader: &'a R,
        header: SqliteHeader,
        max_pages: u32,
        root_page: u32,
        is_index: bool,
        visited: PageBitset,
        seen_overflow: PageBitset,
    ) -> Result<Self, SqliteError> {
        Ok(Self {
            core: BtreeCore::open_with_base(
                BorrowReadAt(reader),
                header,
                max_pages,
                root_page,
                is_index,
                visited,
                seen_overflow,
                None,
                None,
            )?,
        })
    }

    /// Opens a streaming B-tree cursor checking immutable base visited/overflow sets (from root
    /// partitioning) while recording only newly visited pages into its own bitsets.
    pub(crate) fn open_with_base(
        reader: &'a R,
        header: SqliteHeader,
        max_pages: u32,
        root_page: u32,
        is_index: bool,
        base_visited: Option<Arc<PageBitset>>,
        base_overflow: Option<Arc<PageBitset>>,
    ) -> Result<Self, SqliteError> {
        Ok(Self {
            core: BtreeCore::open_with_base(
                BorrowReadAt(reader),
                header,
                max_pages,
                root_page,
                is_index,
                PageBitset::new(),
                PageBitset::new(),
                base_visited,
                base_overflow,
            )?,
        })
    }

    /// Re-roots this cursor at `root_page`, reusing pooled stack frames and cell caches while
    /// preserving accumulated `visited` / `seen_overflow` bitsets for cross-subtree cycle checks.
    pub(crate) fn reset_root(&mut self, root_page: u32) -> Result<(), SqliteError> {
        while !self.core.stack.is_empty() {
            self.core.pop_frame();
        }
        self.core.push_page(root_page)
    }

    /// Consumes this cursor and returns its accumulated visited B-tree and overflow page bitsets.
    pub(crate) fn into_sets(self) -> (PageBitset, PageBitset) {
        (self.core.visited, self.core.seen_overflow)
    }

    /// Returns the next B-tree cell borrowed from the cached page frame or overflow buffer.
    #[inline]
    pub fn next_cell_ref(&mut self) -> Result<Option<BtreeCellRef<'_>>, SqliteError> {
        self.core.next_cell_ref()
    }

    /// Returns the next B-tree cell as an owned payload in sorted key/rowid order, or `Ok(None)`.
    #[inline]
    pub fn next_cell(&mut self) -> Result<Option<BtreeCell>, SqliteError> {
        Ok(self.core.next_cell_ref()?.map(|c| BtreeCell {
            rowid: c.rowid,
            payload: c.payload.to_vec(),
        }))
    }
}

impl<R: ReadAt> OwnedBtreeCursor<R> {
    /// Opens an owned `'static`-compatible B-tree cursor rooted at `root_page`.
    pub fn open(
        reader: R,
        header: SqliteHeader,
        max_pages: u32,
        root_page: u32,
        is_index: bool,
    ) -> Result<Self, SqliteError> {
        Self::open_with_base(reader, header, max_pages, root_page, is_index, None, None)
    }

    /// Opens an owned B-tree cursor checking immutable base visited/overflow sets (from root
    /// partitioning) while recording only newly visited pages into its own bitsets.
    pub(crate) fn open_with_base(
        reader: R,
        header: SqliteHeader,
        max_pages: u32,
        root_page: u32,
        is_index: bool,
        base_visited: Option<Arc<PageBitset>>,
        base_overflow: Option<Arc<PageBitset>>,
    ) -> Result<Self, SqliteError> {
        Ok(Self {
            core: BtreeCore::open_with_base(
                reader,
                header,
                max_pages,
                root_page,
                is_index,
                PageBitset::new(),
                PageBitset::new(),
                base_visited,
                base_overflow,
            )?,
        })
    }

    /// Re-roots this cursor at `root_page`, reusing pooled stack frames and cell caches while
    /// preserving accumulated `visited` / `seen_overflow` bitsets for cross-subtree cycle checks.
    #[allow(dead_code)]
    pub(crate) fn reset_root(&mut self, root_page: u32) -> Result<(), SqliteError> {
        while !self.core.stack.is_empty() {
            self.core.pop_frame();
        }
        self.core.push_page(root_page)
    }

    /// Consumes this cursor and returns its accumulated visited B-tree and overflow page bitsets.
    #[allow(dead_code)]
    pub(crate) fn into_sets(self) -> (PageBitset, PageBitset) {
        (self.core.visited, self.core.seen_overflow)
    }

    /// Returns the next B-tree cell borrowed from the cached page frame or overflow buffer.
    #[inline]
    pub fn next_cell_ref(&mut self) -> Result<Option<BtreeCellRef<'_>>, SqliteError> {
        self.core.next_cell_ref()
    }

    /// Returns the next B-tree cell as an owned payload in sorted key/rowid order, or `Ok(None)`.
    #[inline]
    pub fn next_cell(&mut self) -> Result<Option<BtreeCell>, SqliteError> {
        Ok(self.core.next_cell_ref()?.map(|c| BtreeCell {
            rowid: c.rowid,
            payload: c.payload.to_vec(),
        }))
    }

    /// Approximate bytes retained in page pool, cell cache, and overflow scratch buffers.
    #[inline]
    pub(crate) fn retained_bytes(&self) -> usize {
        self.core.retained_bytes()
    }
}
