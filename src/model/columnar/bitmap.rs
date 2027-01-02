//! LSB-ordered validity bitmap for nullable columnar vectors.
//!
//! Bit `i` lives at `(words[i >> 6] >> (i & 63)) & 1`, matching Apache Arrow's validity buffer bit
//! ordering. Unused high bits in the final `u64` word are always kept `0` so `count_valid()` is a
//! plain popcount sum.

use alloc::vec;
use alloc::vec::Vec;

/// Compact LSB-ordered bitset tracking non-null rows (`1` = valid, `0` = null).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidityBitmap {
    words: Vec<u64>,
    len: usize,
}

impl ValidityBitmap {
    /// Creates an empty bitmap with capacity for at least `bit_cap` rows.
    #[inline]
    #[must_use]
    pub fn with_capacity(bit_cap: usize) -> Self {
        Self {
            words: Vec::with_capacity(bit_cap.div_ceil(64)),
            len: 0,
        }
    }

    /// Creates a bitmap of length `len` with every row marked valid (`1`).
    #[must_use]
    pub fn all_valid(len: usize) -> Self {
        let mut bm = Self::with_capacity(len);
        bm.clear_and_resize(len, true);
        bm
    }

    /// Creates a bitmap of length `len` with every row marked null (`0`).
    #[must_use]
    pub fn all_null(len: usize) -> Self {
        Self {
            words: vec![0u64; len.div_ceil(64)],
            len,
        }
    }

    /// Creates a bitmap of length `len` from LSB-ordered 64-bit `words`, masking any unused tail
    /// bits in the final word to `0`.
    ///
    /// # Panics
    /// Panics if `words.len() < len.div_ceil(64)`.
    #[must_use]
    pub fn from_words(mut words: Vec<u64>, len: usize) -> Self {
        let n_words = len.div_ceil(64);
        assert!(
            words.len() >= n_words,
            "ValidityBitmap::from_words requires at least {n_words} words for len {len}, got {}",
            words.len()
        );
        words.truncate(n_words);
        let rem = len & 63;
        if rem != 0
            && let Some(last) = words.last_mut()
        {
            *last &= (1u64 << rem) - 1;
        }
        Self { words, len }
    }

    /// Returns the logical number of rows covered by this bitmap.
    #[inline]
    #[must_use]
    pub const fn len(&self) -> usize {
        self.len
    }

    /// Returns `true` if `self.len() == 0`.
    #[inline]
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.len == 0
    }

    crate::model::ref_getters! {
        /// Returns the underlying LSB-ordered 64-bit words.
        fn words -> &[u64] = |s| &s.words;
        /// Counts the total number of valid (`1`) rows in this bitmap.
        fn count_valid -> usize = |s| s.words.iter().map(|w| w.count_ones() as usize).sum();
        /// Counts the total number of null (`0`) rows in this bitmap.
        fn count_nulls -> usize = |s| s.len - s.count_valid();
        /// Returns `true` if every row in `0..self.len()` is valid.
        fn all_are_valid -> bool = |s| s.count_valid() == s.len;
    }

    /// Returns `true` if row `idx` is valid (`1`), or `false` if null (`0`).
    ///
    /// # Panics
    /// Panics if `idx >= self.len()`.
    #[inline(always)]
    #[must_use]
    pub fn is_valid(&self, idx: usize) -> bool {
        assert!(
            idx < self.len,
            "ValidityBitmap::is_valid index {idx} out of bounds for len {}",
            self.len
        );
        ((self.words[idx >> 6] >> (idx & 63)) & 1) != 0
    }

    /// Marks row `idx` as valid (`1`).
    ///
    /// # Panics
    /// Panics if `idx >= self.len()`.
    #[inline(always)]
    pub fn set_valid(&mut self, idx: usize) {
        assert!(
            idx < self.len,
            "ValidityBitmap::set_valid index {idx} out of bounds for len {}",
            self.len
        );
        self.words[idx >> 6] |= 1u64 << (idx & 63);
    }

    /// Marks row `idx` as null (`0`).
    ///
    /// # Panics
    /// Panics if `idx >= self.len()`.
    #[inline(always)]
    pub fn set_null(&mut self, idx: usize) {
        assert!(
            idx < self.len,
            "ValidityBitmap::set_null index {idx} out of bounds for len {}",
            self.len
        );
        self.words[idx >> 6] &= !(1u64 << (idx & 63));
    }

    /// Sets row `idx` to `valid` (`true` = valid, `false` = null).
    #[inline(always)]
    pub fn set(&mut self, idx: usize, valid: bool) {
        if valid {
            self.set_valid(idx);
        } else {
            self.set_null(idx);
        }
    }

    /// Appends one row validity bit.
    #[inline(always)]
    pub fn push(&mut self, valid: bool) {
        let bit = self.len & 63;
        if bit == 0 {
            self.words.push(u64::from(valid));
        } else if valid {
            let last = self.words.len() - 1;
            self.words[last] |= 1u64 << bit;
        }
        self.len += 1;
    }

    /// Removes the last row validity bit, keeping unused tail bits zeroed.
    #[inline]
    pub fn pop(&mut self) {
        if self.len == 0 {
            return;
        }
        self.len -= 1;
        let bit = self.len & 63;
        if bit == 0 {
            self.words.pop();
        } else {
            let last = self.words.len() - 1;
            self.words[last] &= !(1u64 << bit);
        }
    }

    /// Resets the bitmap length to `0` while retaining allocated word capacity.
    #[inline]
    pub fn clear(&mut self) {
        self.words.clear();
        self.len = 0;
    }

    /// Clears and resizes the bitmap to `len` rows filled with `fill`, reusing capacity.
    pub fn clear_and_resize(&mut self, len: usize, fill: bool) {
        let n_words = len.div_ceil(64);
        self.words.clear();
        let word = if fill { u64::MAX } else { 0 };
        self.words.resize(n_words, word);
        let rem = len & 63;
        if fill
            && rem != 0
            && let Some(last) = self.words.last_mut()
        {
            *last = (1u64 << rem) - 1;
        }
        self.len = len;
    }

    /// Builds a validity bitmap from a byte slice (`valid_when_nonzero` chooses `x != 0` vs `x == 0`),
    /// returning `None` when every row is valid.
    #[allow(dead_code)]
    #[inline]
    #[must_use]
    pub(crate) fn from_byte_flags(flags: &[u8], valid_when_nonzero: bool) -> Option<Self> {
        let is_ok = |b: u8| (b != 0) == valid_when_nonzero;
        if flags.iter().all(|&b| is_ok(b)) {
            return None;
        }
        let mut bm = Self::with_capacity(flags.len());
        for &b in flags {
            bm.push(is_ok(b));
        }
        Some(bm)
    }

    /// Concatenates two optional bitmaps of lengths `a_len` and `b_len`, filling absent sides or
    /// short tails with `default_bit`, and eliding the result to `None` when every bit equals
    /// `default_bit`.
    #[must_use]
    pub(crate) fn concat(
        a: Option<&Self>,
        a_len: usize,
        b: Option<&Self>,
        b_len: usize,
        default_bit: bool,
    ) -> Option<Self> {
        if a.is_none() && b.is_none() {
            return None;
        }
        let total = a_len + b_len;
        let mut words = vec![0u64; total.div_ceil(64)];
        let set_fill = |dst: &mut [u64], start: usize, count: usize| {
            if !default_bit || count == 0 {
                return;
            }
            let end = start + count;
            let (ws, we) = (start >> 6, (end - 1) >> 6);
            let lo = u64::MAX << (start & 63);
            let hi = u64::MAX >> ((64 - (end & 63)) & 63);
            if ws == we {
                dst[ws] |= lo & hi;
            } else {
                dst[ws] |= lo;
                dst[ws + 1..we].fill(u64::MAX);
                dst[we] |= hi;
            }
        };
        let mut pos = 0usize;
        for (side, len) in [(a, a_len), (b, b_len)] {
            let Some(src) = side else {
                set_fill(&mut words, pos, len);
                pos += len;
                continue;
            };
            let take = src.len().min(len);
            if take > 0 {
                let shift = pos & 63;
                let base = pos >> 6;
                let full_words = take >> 6;
                let tail_bits = take & 63;
                if shift == 0 {
                    words[base..base + full_words].copy_from_slice(&src.words[..full_words]);
                    if tail_bits != 0 {
                        let mask = (1u64 << tail_bits) - 1;
                        words[base + full_words] = src.words[full_words] & mask;
                    }
                } else {
                    for wi in 0..full_words {
                        let w = src.words[wi];
                        words[base + wi] |= w << shift;
                        words[base + wi + 1] |= w >> (64 - shift);
                    }
                    if tail_bits != 0 {
                        let w = src.words[full_words] & ((1u64 << tail_bits) - 1);
                        words[base + full_words] |= w << shift;
                        if shift + tail_bits > 64 {
                            words[base + full_words + 1] |= w >> (64 - shift);
                        }
                    }
                }
            }
            if len > take {
                set_fill(&mut words, pos + take, len - take);
            }
            pos += len;
        }
        let bm = Self { words, len: total };
        let keep = if default_bit {
            !bm.all_are_valid()
        } else {
            bm.count_valid() > 0
        };
        keep.then_some(bm)
    }

    /// Produces a new bitmap containing the validity bits at the row indices in `sel` (treating
    /// out-of-range indices on short bitmaps as `false`).
    #[must_use]
    pub fn compact_by_sel(&self, sel: &[u32]) -> Self {
        let mut out = Self::with_capacity(sel.len());
        for &idx in sel {
            let i = idx as usize;
            out.push(i < self.len && self.is_valid(i));
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bitmap_constructors_mutations_and_word_boundaries() {
        for len in [0, 1, 63, 64, 65, 128, 130] {
            let mut bm = ValidityBitmap::all_valid(len);
            assert_eq!(bm.len(), len);
            assert_eq!(bm.count_valid(), len);
            assert_eq!(bm.count_nulls(), 0);
            assert!(bm.all_are_valid());
            if len > 0 {
                bm.set_null(0);
                bm.set_null(len - 1);
                let expected_nulls = if len == 1 { 1 } else { 2 };
                assert_eq!(bm.count_nulls(), expected_nulls);
                assert!(!bm.is_valid(0));
                assert!(!bm.is_valid(len - 1));
                bm.set_valid(0);
                assert!(bm.is_valid(0));
            }
        }

        let mut bm = ValidityBitmap::all_null(5);
        assert_eq!(bm.count_valid(), 0);
        bm.set_valid(2);
        bm.push(true);
        bm.push(false);
        assert_eq!(bm.len(), 7);
        assert_eq!(bm.count_valid(), 2);
        assert!(bm.is_valid(2));
        assert!(bm.is_valid(5));
        assert!(!bm.is_valid(6));

        bm.clear_and_resize(70, true);
        assert_eq!(bm.len(), 70);
        assert_eq!(bm.count_valid(), 70);
        bm.set_null(64);
        bm.set_null(69);
        assert_eq!(bm.count_valid(), 68);
        let compacted = bm.compact_by_sel(&[0, 64, 65, 69]);
        assert_eq!(compacted.len(), 4);
        assert_eq!(compacted.count_valid(), 2);
        assert!(compacted.is_valid(0));
        assert!(!compacted.is_valid(1));
        assert!(compacted.is_valid(2));
        assert!(!compacted.is_valid(3));
    }

    #[test]
    fn bitmap_pop_word_boundaries() {
        let mut bm = ValidityBitmap::all_valid(0);
        bm.pop();
        assert_eq!(bm.len(), 0);
        assert_eq!(bm.words().len(), 0);

        for target in [1usize, 63, 64, 65] {
            let mut bm = ValidityBitmap::all_valid(target);
            if target > 1 {
                bm.set_null(target - 2);
            }
            for expected_len in (0..target).rev() {
                bm.pop();
                assert_eq!(bm.len(), expected_len);
                assert_eq!(bm.words().len(), expected_len.div_ceil(64));
                if let Some(&last) = bm.words().last() {
                    let rem = expected_len & 63;
                    if rem != 0 {
                        assert_eq!(last & !((1u64 << rem) - 1), 0);
                    }
                }
            }
            bm.pop();
            assert_eq!(bm.len(), 0);
            assert_eq!(bm.words().len(), 0);
        }
    }
}
