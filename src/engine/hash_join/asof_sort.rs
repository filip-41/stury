//! Single-histogram pass-skipping LSD radix sorts for [`AsOfEntry16`], [`AsOfEntry24`], and
//! [`AsOfEntry32`], plus `pdqsort` wrapper for [`AsOfGenericEntry24`] and write-combining
//! equality-key hash partitioning.

use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;

use super::asof_keys::{AsOfEntry16, AsOfEntry24, AsOfEntry32, AsOfGenericEntry24};

/// Matches ClickHouse's `INSERTION_SORT_THRESHOLD = 64` for L1D-resident small buckets.
const SMALL_SORT_THRESHOLD: usize = 64;

/// Picks power-of-two partition count sized so each partition's sort + scratch fits in L1D cache
/// (`P = 64` at 50k rows, `P = 1024` at 1M rows, `P = 1` when ungrouped or tiny).
#[inline]
pub(crate) fn choose_partition_count(total_rows: usize, has_eq: bool) -> usize {
    if !has_eq || total_rows <= 4_096 {
        return 1;
    }
    let target = (total_rows / 800).max(16);
    let p = target.next_power_of_two();
    p.clamp(16, 1024)
}

/// Computes worst-case simultaneous radix-sort scratch bytes across `workers` concurrent
/// partitions: `max(part_lens) * entry_sz` when single-threaded, or the sum of the `workers`
/// largest partition lengths times `entry_sz` when running in parallel.
#[inline]
pub(crate) fn worst_case_scratch_bytes(
    part_lens: impl Iterator<Item = usize>,
    workers: usize,
    entry_sz: usize,
) -> usize {
    if workers <= 1 {
        return part_lens.max().unwrap_or(0).saturating_mul(entry_sz);
    }
    let mut lens: Vec<usize> = part_lens.collect();
    if lens.len() > workers {
        let nth = lens.len() - workers;
        lens.select_nth_unstable(nth);
        lens[nth..]
            .iter()
            .copied()
            .fold(0usize, usize::saturating_add)
            .saturating_mul(entry_sz)
    } else {
        lens.into_iter()
            .fold(0usize, usize::saturating_add)
            .saturating_mul(entry_sz)
    }
}

/// Fast seeded 1-multiply `wymix` partitioner (single `mul`+`umulh`+`eor` on ARM64).
#[inline(always)]
pub(crate) const fn part_hash_u64(x: u64, seed: u64) -> u64 {
    let wide = (x ^ seed) as u128 * 0xa076_1d64_78bd_642f_u128;
    (wide as u64) ^ ((wide >> 64) as u64)
}

#[inline(always)]
pub(crate) const fn part_hash_u32(x: u32, seed: u64) -> u64 {
    part_hash_u64(x as u64, seed)
}

/// 16-entry per-partition software write-combining scatter buffer flushing contiguous runs into
/// destination partition vectors (avoids cross-partition cache-line thrashing).
pub(crate) struct ScatterBufs<T: Copy> {
    bufs: Vec<[T; 16]>,
    lens: Vec<u8>,
    pub(crate) parts: Vec<Vec<T>>,
    shift: u32,
}

impl<T: Copy> ScatterBufs<T> {
    #[inline]
    pub(crate) fn new(num_parts: usize, zero: T, capacity_hint: usize) -> Self {
        debug_assert!(num_parts.is_power_of_two() && num_parts >= 1);
        let mut parts = Vec::with_capacity(num_parts);
        if num_parts == 1 {
            let mut single = Vec::new();
            if capacity_hint > 0 {
                single.reserve(capacity_hint);
            }
            parts.push(single);
            return Self {
                bufs: Vec::new(),
                lens: Vec::new(),
                parts,
                shift: 0,
            };
        }
        // Only reserve eagerly on the single-partition path; skewed/low-cardinality multi-way
        // partitioning leaves many buckets empty, so growing on flush avoids wasted allocation.
        for _ in 0..num_parts {
            parts.push(Vec::new());
        }
        let shift = 64 - num_parts.trailing_zeros();
        Self {
            bufs: vec![[zero; 16]; num_parts],
            lens: vec![0u8; num_parts],
            parts,
            shift,
        }
    }

    #[inline(always)]
    pub(crate) fn push(&mut self, hash: u64, entry: T) {
        if self.parts.len() == 1 {
            self.parts[0].push(entry);
            return;
        }
        let p = (hash >> self.shift) as usize;
        let len = self.lens[p] as usize;
        self.bufs[p][len] = entry;
        let next = len + 1;
        if next == 16 {
            self.parts[p].extend_from_slice(&self.bufs[p]);
            self.lens[p] = 0;
        } else {
            self.lens[p] = next as u8;
        }
    }

    pub(crate) fn finish(mut self) -> Vec<Vec<T>> {
        if self.lens.is_empty() {
            return self.parts;
        }
        for p in 0..self.parts.len() {
            let len = self.lens[p] as usize;
            if len > 0 {
                self.parts[p].extend_from_slice(&self.bufs[p][..len]);
            }
        }
        self.parts
    }
}

// ---------------------------------------------------------------------------
// Unified pass-skipping LSD radix sort macros
// ---------------------------------------------------------------------------

macro_rules! impl_lsd_radix_u64_pair {
    ($sort_fn:ident, $entry:ty, $eq_field:ident, $ord_field:ident, $passes:expr) => {
        /// Stable pass-skipping LSD radix sort by `(eq ASC, order ASC)`. Because every radix pass
        /// is stable, inputs initially ordered by ascending `row_ref.0` preserve ascending
        /// `row_ref.0` on all `(eq, order)` ties.
        pub(crate) fn $sort_fn(data: &mut [$entry], scratch: &mut Vec<$entry>) {
            let n = data.len();
            if n <= 1 {
                return;
            }
            if n <= SMALL_SORT_THRESHOLD {
                data.sort_unstable_by_key(|e| (e.$eq_field, e.$ord_field, e.row_ref.0));
                return;
            }
            // Zero-allocation pre-sorted fast check (avoids zeroing the stack histogram).
            let mut prev = (data[0].$eq_field, data[0].$ord_field, data[0].row_ref.0);
            let mut sorted = true;
            for e in &data[1..] {
                let cur = (e.$eq_field, e.$ord_field, e.row_ref.0);
                if prev > cur {
                    sorted = false;
                    break;
                }
                prev = cur;
            }
            if sorted {
                return;
            }
            debug_assert!(
                data.len() <= u32::MAX as usize,
                "LSD radix sort requires data.len() <= u32::MAX for in-place u32 prefix offsets"
            );
            debug_assert!(
                data.windows(2).all(|w| w[0].row_ref.0 <= w[1].row_ref.0),
                "LSD radix sort requires non-decreasing input row_ref.0 to break ties stably"
            );
            let mut hists = [[0u32; 256]; $passes];
            for e in data.iter() {
                let ok = e.$ord_field;
                let ek = e.$eq_field;
                for b in 0..8 {
                    hists[b][((ok >> (b * 8)) & 0xFF) as usize] += 1;
                }
                for b in 0..($passes - 8) {
                    hists[8 + b][((ek >> (b * 8)) & 0xFF) as usize] += 1;
                }
            }
            let first_ok = data[0].$ord_field;
            let first_ek = data[0].$eq_field;
            scratch.resize(n, data[0]);
            let mut src_is_data = true;
            let n_u32 = n as u32;
            for (pass, hist) in hists.iter_mut().enumerate() {
                let shift = (pass & 7) * 8;
                let first_byte = if pass < 8 {
                    ((first_ok >> shift) & 0xFF) as usize
                } else {
                    ((first_ek >> shift) & 0xFF) as usize
                };
                if hist[first_byte] == n_u32 {
                    continue;
                }
                let mut sum = 0u32;
                for slot in hist.iter_mut() {
                    let cnt = *slot;
                    *slot = sum;
                    sum += cnt;
                }
                let (src, dst): (&[$entry], &mut [$entry]) = if src_is_data {
                    (data, scratch.as_mut_slice())
                } else {
                    (scratch.as_slice(), data)
                };
                if pass < 8 {
                    for &e in src {
                        let b = ((e.$ord_field >> shift) & 0xFF) as usize;
                        let pos = hist[b] as usize;
                        hist[b] += 1;
                        dst[pos] = e;
                    }
                } else {
                    for &e in src {
                        let b = ((e.$eq_field >> shift) & 0xFF) as usize;
                        let pos = hist[b] as usize;
                        hist[b] += 1;
                        dst[pos] = e;
                    }
                }
                src_is_data = !src_is_data;
            }
            if !src_is_data {
                data.copy_from_slice(&scratch[..n]);
            }
        }
    };
}

impl_lsd_radix_u64_pair!(lsd_radix_sort_16, AsOfEntry16, eq_key32, order_key, 12);
impl_lsd_radix_u64_pair!(
    lsd_radix_sort_24,
    AsOfEntry24,
    eq_key_or_hash,
    order_key,
    16
);

// ---------------------------------------------------------------------------
// Tier 3: AsOfEntry32 (24 key bytes: 8 order_lo + 8 order_hi + 8 eq_u64)
// ---------------------------------------------------------------------------

/// Stable pass-skipping LSD radix sort by `(eq_u64 ASC, order_hi ASC, order_lo ASC)`. Because
/// every radix pass is stable, inputs initially ordered by ascending `row_ref.0` preserve
/// ascending `row_ref.0` on all ties.
pub(crate) fn lsd_radix_sort_32(data: &mut [AsOfEntry32], scratch: &mut Vec<AsOfEntry32>) {
    let n = data.len();
    if n <= 1 {
        return;
    }
    if n <= SMALL_SORT_THRESHOLD {
        data.sort_unstable_by_key(|e| (e.eq_u64, e.order_hi, e.order_lo, e.row_ref.0));
        return;
    }
    // Zero-allocation pre-sorted fast check (avoids zeroing the 24 KB histogram).
    let mut prev = (
        data[0].eq_u64,
        data[0].order_hi,
        data[0].order_lo,
        data[0].row_ref.0,
    );
    let mut sorted = true;
    for e in &data[1..] {
        let cur = (e.eq_u64, e.order_hi, e.order_lo, e.row_ref.0);
        if prev > cur {
            sorted = false;
            break;
        }
        prev = cur;
    }
    if sorted {
        return;
    }
    debug_assert!(
        data.len() <= u32::MAX as usize,
        "LSD radix sort requires data.len() <= u32::MAX for in-place u32 prefix offsets"
    );
    debug_assert!(
        data.windows(2).all(|w| w[0].row_ref.0 <= w[1].row_ref.0),
        "LSD radix sort requires non-decreasing input row_ref.0 to break ties stably"
    );
    let mut hists = [[0u32; 256]; 24];
    for e in data.iter() {
        let lo = e.order_lo;
        let hi = e.order_hi;
        let ek = e.eq_u64;
        for b in 0..8 {
            hists[b][((lo >> (b * 8)) & 0xFF) as usize] += 1;
            hists[8 + b][((hi >> (b * 8)) & 0xFF) as usize] += 1;
            hists[16 + b][((ek >> (b * 8)) & 0xFF) as usize] += 1;
        }
    }
    let (f_lo, f_hi, f_ek) = (data[0].order_lo, data[0].order_hi, data[0].eq_u64);
    scratch.resize(n, data[0]);
    let mut src_is_data = true;
    let n_u32 = n as u32;
    for (pass, hist) in hists.iter_mut().enumerate() {
        let shift = (pass & 7) * 8;
        let first_word = if pass < 8 {
            f_lo
        } else if pass < 16 {
            f_hi
        } else {
            f_ek
        };
        let first_byte = ((first_word >> shift) & 0xFF) as usize;
        if hist[first_byte] == n_u32 {
            continue;
        }
        let mut sum = 0u32;
        for slot in hist.iter_mut() {
            let cnt = *slot;
            *slot = sum;
            sum += cnt;
        }
        let (src, dst): (&[AsOfEntry32], &mut [AsOfEntry32]) = if src_is_data {
            (data, scratch.as_mut_slice())
        } else {
            (scratch.as_slice(), data)
        };
        if pass < 8 {
            for &e in src {
                let b = ((e.order_lo >> shift) & 0xFF) as usize;
                let pos = hist[b] as usize;
                hist[b] += 1;
                dst[pos] = e;
            }
        } else if pass < 16 {
            for &e in src {
                let b = ((e.order_hi >> shift) & 0xFF) as usize;
                let pos = hist[b] as usize;
                hist[b] += 1;
                dst[pos] = e;
            }
        } else {
            for &e in src {
                let b = ((e.eq_u64 >> shift) & 0xFF) as usize;
                let pos = hist[b] as usize;
                hist[b] += 1;
                dst[pos] = e;
            }
        }
        src_is_data = !src_is_data;
    }
    if !src_is_data {
        data.copy_from_slice(&scratch[..n]);
    }
}

// ---------------------------------------------------------------------------
// Tier 4: AsOfGenericEntry24 (8-byte prefix + pdqsort fallback)
// ---------------------------------------------------------------------------

/// Sorts generic entries by `(eq_hash, eq_cmp_on_tie, order_prefix, order_cmp_on_tie, row_ref.0)`.
pub(crate) fn sort_generic_24<FEq, FOrd>(
    data: &mut [AsOfGenericEntry24],
    cmp_eq: FEq,
    cmp_ord: FOrd,
) where
    FEq: Fn(&AsOfGenericEntry24, &AsOfGenericEntry24) -> Ordering,
    FOrd: Fn(&AsOfGenericEntry24, &AsOfGenericEntry24) -> Ordering,
{
    data.sort_unstable_by(|a, b| {
        a.eq_hash
            .cmp(&b.eq_hash)
            .then_with(|| cmp_eq(a, b))
            .then_with(|| a.order_prefix.cmp(&b.order_prefix))
            .then_with(|| cmp_ord(a, b))
            .then_with(|| a.row_ref.0.cmp(&b.row_ref.0))
    });
}
