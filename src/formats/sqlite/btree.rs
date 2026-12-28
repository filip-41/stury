//! `ReadAt`-backed SQLite 3 B-tree page reader and overflow chain assembler (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::format;
use alloc::vec::Vec;

use crate::host::{IoError, ReadAt};
use crate::model::MAX_SCALAR_LEN;

use super::SqliteError;
use super::header::{SQLITE_HEADER_LEN, SqliteHeader};
use super::varint::take_varint;

/// Maximum B-tree nesting depth permitted during traversal.
pub(crate) const MAX_BTREE_DEPTH: usize = 64;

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

    /// Approximate heap bytes occupied by this bitset.
    #[inline]
    #[allow(dead_code)]
    pub(crate) fn capacity_bytes(&self) -> usize {
        self.words.capacity() * core::mem::size_of::<u64>()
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
fn local_payload_len(payload_len: usize, usable_size: usize, is_table_leaf: bool) -> usize {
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

/// Validates that every cell pointer on `page` parses in-bounds and that no two cells overlap or
/// alias the same byte range (closing cell-overlap amplification bombs).
fn validate_page_cells(
    page_no: u32,
    page: &[u8],
    hdr: PageHeader,
    usable: usize,
    max_pages: u32,
    spans: &mut Vec<(usize, usize)>,
) -> Result<(), SqliteError> {
    if hdr.cell_count == 0 {
        return Ok(());
    }
    let usable_slice = &page[..usable];
    spans.clear();
    spans.reserve(hdr.cell_count);
    for idx in 0..hdr.cell_count {
        let cp = cell_ptr(page_no, page, hdr, idx, usable)?;
        let cell_end = match hdr.page_type {
            PAGE_LEAF_TABLE => {
                let mut pos = cp;
                let payload_len = take_varint(usable_slice, &mut pos)?;
                let _rowid = take_varint(usable_slice, &mut pos)?;
                let (_, _, end) =
                    validate_payload_bounds(page_no, pos, payload_len, usable, max_pages, true)?;
                end
            }
            PAGE_LEAF_INDEX => {
                let mut pos = cp;
                let payload_len = take_varint(usable_slice, &mut pos)?;
                let (_, _, end) =
                    validate_payload_bounds(page_no, pos, payload_len, usable, max_pages, false)?;
                end
            }
            PAGE_INTERIOR_TABLE => {
                if cp + 4 > usable {
                    return Err(SqliteError::Corrupt(format!(
                        "truncated interior table cell on page {page_no}"
                    )));
                }
                let mut pos = cp + 4;
                let _key = take_varint(usable_slice, &mut pos)?;
                pos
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
                end
            }
            _ => unreachable!(),
        };
        if cell_end <= cp || cell_end > usable {
            return Err(SqliteError::Corrupt(format!(
                "invalid SQLite cell span [{cp}, {cell_end}) on page {page_no}"
            )));
        }
        spans.push((cp, cell_end));
    }
    if spans.len() > 1 {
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

/// Reads a validated page into `buf`.
pub(crate) fn read_page<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    page_no: u32,
    buf: &mut Vec<u8>,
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
    reader.read_exact_at(off, buf)?;
    Ok(())
}

/// Reads a cell payload. When the cell fits completely locally, returns `Ok(None)` so the caller
/// can borrow `&page[pos..pos + total]`. When it overflows, assembles into `ovf_payload` and
/// returns `Ok(Some(total))`.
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
    visited_btree: &PageBitset,
    seen_overflow: &mut PageBitset,
    ovf_buf: &mut Vec<u8>,
    ovf_payload: &mut Vec<u8>,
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

    while remaining > 0 {
        if next_page == 0 || next_page > max_pages {
            return Err(SqliteError::Corrupt(format!(
                "invalid SQLite overflow page pointer {next_page} (1..={max_pages})"
            )));
        }
        if visited_btree.contains(next_page) {
            return Err(SqliteError::Corrupt(format!(
                "cycle detected in SQLite overflow page chain at page {next_page}"
            )));
        }
        if !seen_overflow.insert(next_page) {
            return Err(SqliteError::Corrupt(format!(
                "shared SQLite overflow page {next_page} referenced more than once"
            )));
        }
        read_page(reader, header, max_pages, next_page, ovf_buf)?;
        let take = remaining.min(max_chunk);
        ovf_payload
            .try_reserve(take)
            .map_err(|_| SqliteError::OutOfMemory)?;
        ovf_payload.extend_from_slice(&ovf_buf[4..4 + take]);
        remaining -= take;
        next_page = be_u32(ovf_buf, 0);
    }
    if next_page != 0 {
        return Err(SqliteError::Corrupt(format!(
            "SQLite overflow chain has trailing non-zero next page pointer {next_page}"
        )));
    }
    Ok((total, true))
}

#[derive(Debug, Clone)]
struct StackFrame {
    page_no: u32,
    page_type: u8,
    page: Vec<u8>,
    hdr: PageHeader,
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
    visited: PageBitset,
    seen_overflow: PageBitset,
    ovf_buf: Vec<u8>,
    ovf_payload: Vec<u8>,
    spans_scratch: Vec<(usize, usize)>,
}

impl<R: ReadAt> BtreeCore<R> {
    fn open_with_sets(
        reader: R,
        header: SqliteHeader,
        max_pages: u32,
        root_page: u32,
        is_index: bool,
        visited: PageBitset,
        seen_overflow: PageBitset,
    ) -> Result<Self, SqliteError> {
        let mut core = Self {
            reader,
            header,
            max_pages,
            is_index,
            stack: Vec::with_capacity(8),
            free_pages: Vec::new(),
            visited,
            seen_overflow,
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
        if !self.visited.insert(page_no) || self.seen_overflow.contains(page_no) {
            return Err(SqliteError::Corrupt(format!(
                "cycle detected in SQLite B-tree at page {page_no}"
            )));
        }
        let mut page = self.free_pages.pop().unwrap_or_default();
        read_page(
            &self.reader,
            &self.header,
            self.max_pages,
            page_no,
            &mut page,
        )?;
        let usable = self.header.usable_size as usize;
        let hdr = parse_page_header(page_no, &page, usable)?;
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
        validate_page_cells(
            page_no,
            &page,
            hdr,
            usable,
            self.max_pages,
            &mut self.spans_scratch,
        )?;
        self.stack.push(StackFrame {
            page_no,
            page_type: hdr.page_type,
            page,
            hdr,
            next_idx: 0,
            emit_cell: false,
        });
        Ok(())
    }

    #[inline]
    fn pop_frame(&mut self) {
        if let Some(frame) = self.stack.pop()
            && self.free_pages.len() < MAX_BTREE_DEPTH
        {
            self.free_pages.push(frame.page);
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
                    let cp = cell_ptr(page_no, &frame.page, hdr, next_idx, usable)?;
                    let mut pos = cp;
                    let payload_len = take_varint(&frame.page[..usable], &mut pos)?;
                    let rowid = take_varint(&frame.page[..usable], &mut pos)? as i64;
                    let (total, is_ovf) = load_cell_payload(
                        &self.reader,
                        &self.header,
                        self.max_pages,
                        page_no,
                        &frame.page,
                        pos,
                        payload_len,
                        true,
                        &self.visited,
                        &mut self.seen_overflow,
                        &mut self.ovf_buf,
                        &mut self.ovf_payload,
                    )?;
                    let payload = if is_ovf {
                        &self.ovf_payload[..total]
                    } else {
                        let f = self.stack.last().unwrap();
                        &f.page[pos..pos + total]
                    };
                    return Ok(Some(BtreeCellRef {
                        rowid: Some(rowid),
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
                    let cp = cell_ptr(page_no, &frame.page, hdr, next_idx, usable)?;
                    let mut pos = cp;
                    let payload_len = take_varint(&frame.page[..usable], &mut pos)?;
                    let (total, is_ovf) = load_cell_payload(
                        &self.reader,
                        &self.header,
                        self.max_pages,
                        page_no,
                        &frame.page,
                        pos,
                        payload_len,
                        false,
                        &self.visited,
                        &mut self.seen_overflow,
                        &mut self.ovf_buf,
                        &mut self.ovf_payload,
                    )?;
                    let payload = if is_ovf {
                        &self.ovf_payload[..total]
                    } else {
                        let f = self.stack.last().unwrap();
                        &f.page[pos..pos + total]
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
                        let cp = cell_ptr(page_no, &frame.page, hdr, next_idx, usable)?;
                        let left_child = be_u32(&frame.page, cp);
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
                        let cp = cell_ptr(page_no, &frame.page, hdr, next_idx, usable)?;
                        let mut pos = cp + 4;
                        let payload_len = take_varint(&frame.page[..usable], &mut pos)?;
                        let (total, is_ovf) = load_cell_payload(
                            &self.reader,
                            &self.header,
                            self.max_pages,
                            page_no,
                            &frame.page,
                            pos,
                            payload_len,
                            false,
                            &self.visited,
                            &mut self.seen_overflow,
                            &mut self.ovf_buf,
                            &mut self.ovf_payload,
                        )?;
                        let payload = if is_ovf {
                            &self.ovf_payload[..total]
                        } else {
                            let f = self.stack.last().unwrap();
                            &f.page[pos..pos + total]
                        };
                        return Ok(Some(BtreeCellRef {
                            rowid: None,
                            payload,
                        }));
                    }
                    if next_idx < hdr.cell_count {
                        let frame = self.stack.last_mut().unwrap();
                        frame.emit_cell = true;
                        let cp = cell_ptr(page_no, &frame.page, hdr, next_idx, usable)?;
                        let left_child = be_u32(&frame.page, cp);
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
            core: BtreeCore::open_with_sets(
                BorrowReadAt(reader),
                header,
                max_pages,
                root_page,
                is_index,
                visited,
                seen_overflow,
            )?,
        })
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
        Ok(Self {
            core: BtreeCore::open_with_sets(
                reader,
                header,
                max_pages,
                root_page,
                is_index,
                PageBitset::new(),
                PageBitset::new(),
            )?,
        })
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

    /// Approximate bytes retained in page pool and overflow scratch buffers.
    #[inline]
    pub(crate) fn retained_bytes(&self) -> usize {
        let stack_b: usize = self.core.stack.iter().map(|f| f.page.capacity()).sum();
        let pool_b: usize = self.core.free_pages.iter().map(Vec::capacity).sum();
        stack_b
            + pool_b
            + self.core.ovf_buf.capacity()
            + self.core.ovf_payload.capacity()
            + self.core.visited.capacity_bytes()
            + self.core.seen_overflow.capacity_bytes()
    }
}
