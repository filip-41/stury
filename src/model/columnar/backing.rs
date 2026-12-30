//! Owned, shared, foreign, and borrowed byte-buffer backings (`TrackedBuf`, `BufferBacking`,
//! `BufferBackingList`) with exact 1:1 memory-budget release on final [`Arc`] drop.

#![forbid(unsafe_code)]

use alloc::sync::Arc;
use alloc::vec::Vec;
use core::fmt;
use core::ops::Range;

use super::BudgetAccount;

enum TrackedData {
    Owned(Vec<u8>),
    Shared(Arc<[u8]>),
    Static(&'static [u8]),
    Foreign(Arc<dyn AsRef<[u8]> + Send + Sync>),
}

impl TrackedData {
    #[inline]
    fn as_slice(&self) -> &[u8] {
        match self {
            Self::Owned(v) => v.as_slice(),
            Self::Shared(s) => s,
            Self::Static(s) => s,
            Self::Foreign(f) => f.as_ref().as_ref(),
        }
    }
}

/// Owned, shared, or static byte buffer with optional exact 1:1 memory-budget release on final
/// [`Arc`] drop.
///
/// Stores a `Vec<u8>`, shared `Arc<[u8]>`, or `'static` slice directly (enabling zero-copy Arrow
/// IPC / mmap slicing without extra copies) and invokes [`BudgetAccount::release`] with the exact
/// `reserved` byte count when dropped.
pub struct TrackedBuf {
    data: TrackedData,
    reserved: usize,
    acct: Option<Arc<dyn BudgetAccount>>,
}

impl fmt::Debug for TrackedBuf {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TrackedBuf")
            .field("len", &self.data.as_slice().len())
            .field("reserved", &self.reserved)
            .field("tracked", &self.acct.is_some())
            .finish()
    }
}

impl TrackedBuf {
    /// Wraps `data` in an untracked [`TrackedBuf`] (`reserved == 0`).
    #[inline]
    #[must_use]
    pub const fn new(data: Vec<u8>) -> Self {
        Self {
            data: TrackedData::Owned(data),
            reserved: 0,
            acct: None,
        }
    }

    /// Wraps a shared `Arc<[u8]>` slice in an untracked [`TrackedBuf`] for zero-copy slicing.
    #[inline]
    #[must_use]
    pub const fn from_shared(data: Arc<[u8]>) -> Self {
        Self {
            data: TrackedData::Shared(data),
            reserved: 0,
            acct: None,
        }
    }

    /// Wraps a shared `Arc<[u8]>` slice together with an exact `reserved` byte count released to
    /// `acct` on final [`Arc`] drop (zero-copy with exact budget accounting).
    #[inline]
    #[must_use]
    pub const fn from_shared_with_budget(
        data: Arc<[u8]>,
        reserved: usize,
        acct: Arc<dyn BudgetAccount>,
    ) -> Self {
        Self {
            data: TrackedData::Shared(data),
            reserved,
            acct: Some(acct),
        }
    }

    /// Wraps a `'static` byte slice in an untracked [`TrackedBuf`] with zero heap allocation.
    #[inline]
    #[must_use]
    pub const fn from_static(data: &'static [u8]) -> Self {
        Self {
            data: TrackedData::Static(data),
            reserved: 0,
            acct: None,
        }
    }

    /// Wraps a foreign byte-buffer owner (e.g. an Arrow C-Data FFI release guard) in an
    /// untracked [`TrackedBuf`] without copying its bytes.
    #[inline]
    #[must_use]
    pub fn from_foreign(owner: Arc<dyn AsRef<[u8]> + Send + Sync>) -> Self {
        Self {
            data: TrackedData::Foreign(owner),
            reserved: 0,
            acct: None,
        }
    }

    /// Wraps a foreign byte-buffer owner together with an exact `reserved` byte count released to
    /// `acct` on final [`Arc`] drop.
    #[inline]
    #[must_use]
    pub fn from_foreign_with_budget(
        owner: Arc<dyn AsRef<[u8]> + Send + Sync>,
        reserved: usize,
        acct: Arc<dyn BudgetAccount>,
    ) -> Self {
        Self {
            data: TrackedData::Foreign(owner),
            reserved,
            acct: Some(acct),
        }
    }

    /// Wraps `data` together with an exact `reserved` byte count to be released to `acct` on drop.
    ///
    /// Shrinks excess vector capacity only when `data.capacity() > data.len() + data.len() / 4`
    /// so small over-allocations avoid unnecessary reallocation copies.
    #[inline]
    #[must_use]
    pub fn with_budget(mut data: Vec<u8>, reserved: usize, acct: Arc<dyn BudgetAccount>) -> Self {
        if data.capacity() > data.len().saturating_add(data.len() / 4) {
            data.shrink_to_fit();
        }
        Self {
            data: TrackedData::Owned(data),
            reserved,
            acct: Some(acct),
        }
    }

    crate::model::ref_getters! {
        /// Returns the underlying byte slice.
        fn as_slice -> &[u8] = |s| s.data.as_slice();
        /// Returns the byte length of the buffer.
        fn len -> usize = |s| s.data.as_slice().len();
        /// Returns `true` if the buffer has length `0`.
        fn is_empty -> bool = |s| s.data.as_slice().is_empty();
        /// Returns the byte count released to the attached [`BudgetAccount`] on drop.
        fn reserved_bytes -> usize = |s| s.reserved;
        /// Returns the attached [`BudgetAccount`], if any.
        fn budget_account -> Option<&Arc<dyn BudgetAccount>> = |s| s.acct.as_ref();
    }
}

impl Drop for TrackedBuf {
    fn drop(&mut self) {
        if let Some(acct) = &self.acct {
            acct.release(self.reserved);
        }
    }
}

/// Zero-copy borrowed or shared budget-tracked backing buffer for [`super::StringView`] columns.
#[derive(Debug, Clone)]
pub enum BufferBacking<'src> {
    /// Borrowed slice pointing directly into an immutable input buffer.
    Borrowed(&'src [u8]),
    /// Shared sub-slice of a budget-tracked owned [`TrackedBuf`].
    Owned {
        /// Shared owner keeping the underlying bytes alive.
        buf: Arc<TrackedBuf>,
        /// Byte start offset within `buf`.
        offset: usize,
        /// Byte length of this view within `buf`.
        len: usize,
    },
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync + 'static>() {}
    assert_send_sync::<TrackedBuf>();
    assert_send_sync::<BufferBacking<'static>>();
    assert_send_sync::<BufferBackingList<'static>>();
};

impl<'src> BufferBacking<'src> {
    /// Creates an owned backing buffer from a `Vec<u8>`.
    #[inline]
    #[must_use]
    pub fn from_vec(data: Vec<u8>) -> Self {
        let len = data.len();
        Self::Owned {
            buf: Arc::new(TrackedBuf::new(data)),
            offset: 0,
            len,
        }
    }

    /// Creates an owned backing buffer covering all of `buf`.
    #[inline]
    #[must_use]
    pub fn from_tracked(buf: Arc<TrackedBuf>) -> Self {
        let len = buf.len();
        Self::Owned {
            buf,
            offset: 0,
            len,
        }
    }

    /// Wraps a foreign byte-buffer `owner` (such as an Arrow C-Data release handle) zero-copy,
    /// reserving its byte length against `budget` when provided and non-empty.
    ///
    /// Returns `None` if `budget` denies the reservation.
    #[inline]
    #[must_use]
    pub fn from_foreign(
        owner: Arc<dyn AsRef<[u8]> + Send + Sync>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Option<Self> {
        let len = owner.as_ref().as_ref().len();
        if let Some(acct) = budget
            && len > 0
        {
            if !acct.try_reserve(len) {
                return None;
            }
            Some(Self::from_tracked(Arc::new(
                TrackedBuf::from_foreign_with_budget(owner, len, Arc::clone(acct)),
            )))
        } else {
            Some(Self::from_tracked(Arc::new(TrackedBuf::from_foreign(
                owner,
            ))))
        }
    }

    crate::model::ref_getters! {
        /// Returns the visible byte slice for this buffer.
        fn as_slice -> &[u8] = |s| match s {
            Self::Borrowed(b) => b,
            Self::Owned { buf, offset, len } => &buf.as_slice()[*offset..*offset + *len],
        };
        /// Returns the attached [`BudgetAccount`] for an owned tracked buffer, or `None` for
        /// borrowed or untracked buffers.
        fn budget_account -> Option<&Arc<dyn BudgetAccount>> = |s| match s {
            Self::Borrowed(_) => None,
            Self::Owned { buf, .. } => buf.budget_account(),
        };
    }

    /// Returns the byte length of this buffer view.
    #[inline]
    #[must_use]
    pub const fn len(&self) -> usize {
        match self {
            Self::Borrowed(s) => s.len(),
            Self::Owned { len, .. } => *len,
        }
    }

    /// Returns `true` if this buffer view has length `0`.
    #[inline]
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Returns an `O(1)` zero-copy sub-slice covering `range`.
    ///
    /// # Panics
    /// Panics if `range.start > range.end` or `range.end > self.len()`.
    #[inline]
    #[must_use]
    pub fn slice(&self, range: Range<usize>) -> BufferBacking<'src> {
        assert!(
            range.start <= range.end && range.end <= self.len(),
            "BufferBacking::slice range {}..{} out of bounds for len {}",
            range.start,
            range.end,
            self.len()
        );
        match self {
            Self::Borrowed(s) => Self::Borrowed(&s[range]),
            Self::Owned { buf, offset, .. } => Self::Owned {
                buf: Arc::clone(buf),
                offset: *offset + range.start,
                len: range.end - range.start,
            },
        }
    }

    /// Creates an owned backing buffer from `data`, reserving its byte length against `budget`
    /// when provided and non-empty. Returns `None` if `budget` denies the reservation.
    #[inline]
    #[must_use]
    pub fn from_vec_with_budget(
        data: Vec<u8>,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Option<Self> {
        let len = data.len();
        if let Some(acct) = budget
            && len > 0
        {
            if !acct.try_reserve(len) {
                return None;
            }
            Some(Self::from_tracked(Arc::new(TrackedBuf::with_budget(
                data,
                len,
                Arc::clone(acct),
            ))))
        } else {
            Some(Self::from_vec(data))
        }
    }

    /// Converts a borrowed backing buffer into an owned `'static` buffer, reserving its byte length
    /// against `budget` when provided; already-owned buffers transfer with zero copies and keep
    /// their existing tracking.
    ///
    /// Returns `None` if `budget` denies the reservation.
    #[must_use]
    pub fn into_owned_with_budget(
        self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Option<BufferBacking<'static>> {
        match self {
            Self::Borrowed(s) => {
                if let Some(acct) = budget
                    && !s.is_empty()
                {
                    if !acct.try_reserve(s.len()) {
                        return None;
                    }
                    let mut data = Vec::new();
                    if data.try_reserve_exact(s.len()).is_err() {
                        acct.release(s.len());
                        return None;
                    }
                    data.extend_from_slice(s);
                    Some(BufferBacking::from_tracked(Arc::new(
                        TrackedBuf::with_budget(data, s.len(), Arc::clone(acct)),
                    )))
                } else {
                    let mut data = Vec::new();
                    data.try_reserve_exact(s.len()).ok()?;
                    data.extend_from_slice(s);
                    Some(BufferBacking::from_vec(data))
                }
            }
            Self::Owned { buf, offset, len } => Some(BufferBacking::Owned { buf, offset, len }),
        }
    }

    /// Converts a borrowed backing buffer into an owned `'static` buffer; already-owned buffers
    /// transfer with zero copies.
    #[must_use]
    pub fn into_owned(self) -> BufferBacking<'static> {
        self.into_owned_with_budget(None).unwrap()
    }
}

/// Compact per-column backing-buffer list avoiding heap allocation for the 0- and 1-buffer cases.
#[derive(Debug, Clone, Default)]
pub enum BufferBackingList<'src> {
    /// Zero backing buffers (all values inline or empty).
    #[default]
    Empty,
    /// Single backing buffer stored inline without heap allocation.
    One(BufferBacking<'src>),
    /// Multiple backing buffers.
    Many(Vec<BufferBacking<'src>>),
}

impl<'src> BufferBackingList<'src> {
    /// Creates an empty backing-buffer list.
    #[inline]
    #[must_use]
    pub const fn new() -> Self {
        Self::Empty
    }

    crate::model::ref_getters! {
        /// Returns the stored backing buffers as a contiguous slice.
        fn as_slice -> &[BufferBacking<'src>] = |s| match s {
            Self::Empty => &[],
            Self::One(b) => core::slice::from_ref(b),
            Self::Many(v) => v.as_slice(),
        };
        /// Returns the number of backing buffers.
        fn len -> usize = |s| s.as_slice().len();
        /// Returns `true` when zero backing buffers are held.
        fn is_empty -> bool = |s| s.len() == 0;
    }

    /// Appends `buf` and returns its Arrow-compatible `u32` buffer index.
    #[inline]
    pub fn push(&mut self, buf: BufferBacking<'src>) -> u32 {
        match self {
            Self::Empty => {
                *self = Self::One(buf);
                0
            }
            Self::One(_) => {
                let Self::One(first) = core::mem::take(self) else {
                    unreachable!()
                };
                *self = Self::Many(alloc::vec![first, buf]);
                1
            }
            Self::Many(v) => {
                let idx = u32::try_from(v.len()).expect("buffer index exceeds u32::MAX");
                assert!(idx <= i32::MAX as u32, "buffer index exceeds i32::MAX");
                v.push(buf);
                idx
            }
        }
    }

    /// Removes and returns the last backing buffer, or `None` if empty.
    #[inline]
    pub fn pop(&mut self) -> Option<BufferBacking<'src>> {
        match self {
            Self::Empty => None,
            Self::One(_) => {
                let Self::One(buf) = core::mem::take(self) else {
                    unreachable!()
                };
                Some(buf)
            }
            Self::Many(v) => v.pop(),
        }
    }

    /// Appends every buffer from `iter`.
    #[inline]
    pub fn extend<I: IntoIterator<Item = BufferBacking<'src>>>(&mut self, iter: I) {
        for buf in iter {
            let _ = self.push(buf);
        }
    }

    /// Clears all buffers while preserving any existing `Many` vector capacity for reuse.
    #[inline]
    pub fn clear(&mut self) {
        match self {
            Self::Many(v) => v.clear(),
            _ => *self = Self::Empty,
        }
    }

    /// Returns the buffer index of `arc` if already registered (by `Arc::ptr_eq`), or pushes it.
    #[inline]
    pub fn ensure_tracked(&mut self, arc: &Arc<TrackedBuf>) -> u32 {
        if let Some(i) = self.as_slice().iter().position(|b| {
            matches!(b, BufferBacking::Owned { buf, offset: 0, len } if Arc::ptr_eq(buf, arc) && *len == arc.len())
        }) {
            return i as u32;
        }
        self.push(BufferBacking::from_tracked(Arc::clone(arc)))
    }

    /// Converts all borrowed buffers into owned `'static` buffers, reserving against `budget`.
    #[must_use]
    pub fn into_owned_with_budget(
        self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Option<BufferBackingList<'static>> {
        match self {
            Self::Empty => Some(BufferBackingList::Empty),
            Self::One(b) => Some(BufferBackingList::One(b.into_owned_with_budget(budget)?)),
            Self::Many(v) => Some(BufferBackingList::Many(
                v.into_iter()
                    .map(|b| b.into_owned_with_budget(budget))
                    .collect::<Option<Vec<_>>>()?,
            )),
        }
    }

    /// Converts all borrowed buffers into owned `'static` buffers.
    #[must_use]
    pub fn into_owned(self) -> BufferBackingList<'static> {
        self.into_owned_with_budget(None)
            .expect("unbounded into_owned cannot fail")
    }

    #[inline]
    fn owned_bytes(&self, tracked: bool) -> usize {
        self.as_slice()
            .iter()
            .filter_map(|b| match b {
                BufferBacking::Owned { buf, len, .. }
                    if buf.budget_account().is_some() == tracked =>
                {
                    Some(*len)
                }
                _ => None,
            })
            .fold(0usize, usize::saturating_add)
    }

    #[inline]
    #[must_use]
    pub(crate) fn untracked_bytes(&self) -> usize {
        self.owned_bytes(false)
    }

    #[allow(dead_code)]
    #[inline]
    #[must_use]
    pub(crate) fn tracked_bytes(&self) -> usize {
        self.owned_bytes(true)
    }
}

impl<'src> core::ops::Deref for BufferBackingList<'src> {
    type Target = [BufferBacking<'src>];

    #[inline]
    fn deref(&self) -> &Self::Target {
        self.as_slice()
    }
}

impl<'src> From<Vec<BufferBacking<'src>>> for BufferBackingList<'src> {
    #[inline]
    fn from(mut v: Vec<BufferBacking<'src>>) -> Self {
        match v.len() {
            0 => Self::Empty,
            1 => Self::One(v.pop().unwrap()),
            _ => Self::Many(v),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::sync::atomic::{AtomicUsize, Ordering};

    struct TestBudget {
        released: AtomicUsize,
        drops: AtomicUsize,
    }

    impl BudgetAccount for TestBudget {
        fn try_reserve(&self, _bytes: usize) -> bool {
            true
        }

        fn release(&self, bytes: usize) {
            self.released.fetch_add(bytes, Ordering::Relaxed);
            self.drops.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[test]
    fn tracked_buf_releases_exact_reserved_once_on_final_arc_drop() {
        let acct = Arc::new(TestBudget {
            released: AtomicUsize::new(0),
            drops: AtomicUsize::new(0),
        });
        let tracked = Arc::new(TrackedBuf::with_budget(
            alloc::vec![1u8, 2, 3, 4, 5, 6],
            4096,
            Arc::clone(&acct) as Arc<dyn BudgetAccount>,
        ));
        assert_eq!(tracked.len(), 6);
        assert_eq!(tracked.reserved_bytes(), 4096);

        let b1 = BufferBacking::from_tracked(Arc::clone(&tracked));
        let b2 = b1.slice(1..5);
        let b3 = b2.slice(1..3);
        assert_eq!(b1.as_slice(), &[1, 2, 3, 4, 5, 6]);
        assert_eq!(b2.as_slice(), &[2, 3, 4, 5]);
        assert_eq!(b3.as_slice(), &[3, 4]);

        drop(tracked);
        drop(b1);
        drop(b2);
        assert_eq!(acct.released.load(Ordering::Relaxed), 0);
        assert_eq!(acct.drops.load(Ordering::Relaxed), 0);

        drop(b3);
        assert_eq!(acct.released.load(Ordering::Relaxed), 4096);
        assert_eq!(acct.drops.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn buffer_backing_borrowed_slice_and_into_owned() {
        let src = b"abcdefghij";
        let borrowed = BufferBacking::Borrowed(src);
        let sub = borrowed.slice(2..7);
        assert_eq!(sub.as_slice(), b"cdefg");
        let owned = sub.into_owned();
        assert_eq!(owned.as_slice(), b"cdefg");
    }

    #[test]
    fn foreign_buffer_zero_copy_drop_and_budget_accounting() {
        struct ForeignOwner {
            bytes: Vec<u8>,
            dropped: Arc<AtomicUsize>,
        }
        impl AsRef<[u8]> for ForeignOwner {
            fn as_ref(&self) -> &[u8] {
                &self.bytes
            }
        }
        impl Drop for ForeignOwner {
            fn drop(&mut self) {
                self.dropped.fetch_add(1, Ordering::AcqRel);
            }
        }

        struct CappedBudget {
            limit: usize,
            used: AtomicUsize,
            releases: AtomicUsize,
        }
        impl BudgetAccount for CappedBudget {
            fn try_reserve(&self, bytes: usize) -> bool {
                let mut cur = self.used.load(Ordering::Relaxed);
                loop {
                    let Some(next) = cur.checked_add(bytes) else {
                        return false;
                    };
                    if next > self.limit {
                        return false;
                    }
                    match self.used.compare_exchange_weak(
                        cur,
                        next,
                        Ordering::AcqRel,
                        Ordering::Relaxed,
                    ) {
                        Ok(_) => return true,
                        Err(actual) => cur = actual,
                    }
                }
            }
            fn release(&self, bytes: usize) {
                self.used.fetch_sub(bytes, Ordering::AcqRel);
                self.releases.fetch_add(1, Ordering::AcqRel);
            }
        }

        let dropped = Arc::new(AtomicUsize::new(0));
        let owner = Arc::new(ForeignOwner {
            bytes: b"foreign_zero_copy_payload".to_vec(),
            dropped: Arc::clone(&dropped),
        });
        let raw_ptr = owner.bytes.as_ptr();
        let budget = Arc::new(CappedBudget {
            limit: 32,
            used: AtomicUsize::new(0),
            releases: AtomicUsize::new(0),
        });
        let acct: Arc<dyn BudgetAccount> = Arc::clone(&budget) as Arc<dyn BudgetAccount>;

        let backing = BufferBacking::from_foreign(owner, Some(&acct)).unwrap();
        assert_eq!(backing.as_slice().as_ptr(), raw_ptr);
        assert_eq!(backing.as_slice(), b"foreign_zero_copy_payload");
        assert_eq!(budget.used.load(Ordering::Acquire), 25);

        let sub = backing.slice(8..17);
        assert_eq!(sub.as_slice(), b"zero_copy");
        assert_eq!(sub.as_slice().as_ptr(), raw_ptr.wrapping_add(8));
        let owned = sub.into_owned();
        assert_eq!(owned.as_slice().as_ptr(), raw_ptr.wrapping_add(8));

        drop(backing);
        assert_eq!(dropped.load(Ordering::Acquire), 0);
        assert_eq!(budget.used.load(Ordering::Acquire), 25);

        drop(owned);
        assert_eq!(dropped.load(Ordering::Acquire), 1);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
        assert_eq!(budget.releases.load(Ordering::Acquire), 1);

        // Budget denial drops owner cleanly without reserving.
        let dropped2 = Arc::new(AtomicUsize::new(0));
        let too_big = Arc::new(ForeignOwner {
            bytes: alloc::vec![0u8; 64],
            dropped: Arc::clone(&dropped2),
        });
        assert!(BufferBacking::from_foreign(too_big, Some(&acct)).is_none());
        assert_eq!(dropped2.load(Ordering::Acquire), 1);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
    }

    #[test]
    fn buffer_backing_list_pop_and_budget_release() {
        let acct = Arc::new(TestBudget {
            released: AtomicUsize::new(0),
            drops: AtomicUsize::new(0),
        });
        let dyn_acct: Arc<dyn BudgetAccount> = Arc::clone(&acct) as Arc<dyn BudgetAccount>;

        let mut list = BufferBackingList::new();
        assert!(list.pop().is_none());

        // Single buffer (`One`) -> pop -> `Empty` and releases budget.
        let b0 = BufferBacking::from_vec_with_budget(alloc::vec![1u8; 16], Some(&dyn_acct))
            .expect("reserve 16");
        assert_eq!(list.push(b0), 0);
        assert_eq!(list.len(), 1);
        let popped0 = list.pop().expect("pop One");
        assert!(list.is_empty());
        assert!(list.pop().is_none());
        assert_eq!(acct.released.load(Ordering::Relaxed), 0);
        drop(popped0);
        assert_eq!(acct.released.load(Ordering::Relaxed), 16);

        // Multiple buffers (`Many`) -> pop back to 1 -> pop to 0 -> re-push cleanly.
        let b1 = BufferBacking::from_vec_with_budget(alloc::vec![2u8; 24], Some(&dyn_acct))
            .expect("reserve 24");
        let b2 = BufferBacking::from_vec_with_budget(alloc::vec![3u8; 40], Some(&dyn_acct))
            .expect("reserve 40");
        assert_eq!(list.push(b1), 0);
        assert_eq!(list.push(b2), 1);
        assert_eq!(list.len(), 2);

        let popped2 = list.pop().expect("pop Many[1]");
        assert_eq!(popped2.len(), 40);
        assert_eq!(list.len(), 1);
        drop(popped2);
        assert_eq!(acct.released.load(Ordering::Relaxed), 56);

        let b3 = BufferBacking::from_vec(alloc::vec![4u8; 8]);
        assert_eq!(list.push(b3), 1);
        assert_eq!(list.len(), 2);
        assert_eq!(list.pop().unwrap().len(), 8);
        assert_eq!(list.pop().unwrap().len(), 24);
        assert!(list.is_empty());
        assert!(list.pop().is_none());
        assert_eq!(acct.released.load(Ordering::Relaxed), 80);
    }

    #[test]
    fn into_owned_with_budget_reserves_before_copying() {
        struct CapBudget {
            cap: usize,
            used: AtomicUsize,
        }
        impl BudgetAccount for CapBudget {
            fn try_reserve(&self, bytes: usize) -> bool {
                let cur = self.used.load(Ordering::Acquire);
                if cur.saturating_add(bytes) > self.cap {
                    return false;
                }
                self.used.fetch_add(bytes, Ordering::AcqRel);
                true
            }
            fn release(&self, bytes: usize) {
                self.used.fetch_sub(bytes, Ordering::AcqRel);
            }
        }
        let budget = Arc::new(CapBudget {
            cap: 16,
            used: AtomicUsize::new(0),
        });
        let acct: Arc<dyn BudgetAccount> = Arc::clone(&budget) as Arc<dyn BudgetAccount>;
        let big = [0xABu8; 64];
        assert!(
            BufferBacking::Borrowed(&big)
                .into_owned_with_budget(Some(&acct))
                .is_none()
        );
        assert_eq!(budget.used.load(Ordering::Acquire), 0);

        let small = [0xCDu8; 16];
        let owned = BufferBacking::Borrowed(&small)
            .into_owned_with_budget(Some(&acct))
            .expect("exact fit succeeds");
        assert_eq!(owned.as_slice(), &small);
        assert_eq!(budget.used.load(Ordering::Acquire), 16);
        drop(owned);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
    }
}
