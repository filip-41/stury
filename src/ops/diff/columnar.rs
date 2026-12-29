//! `O(N)` primary-key columnar diff over [`crate::model::columnar::OwnedBatch`]
//! slices (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::format;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;

use crate::model::columnar::hash::{DEFAULT_HASH_SEED, hash_col_row, mix64};
use crate::model::columnar::{
    ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue, VariantRef, cmp_decimal_vs_f64,
    cmp_decimal128_exact, decode_variant_framed, timestamp_to_nanos,
};
use crate::ops::diff::{DEFAULT_MAX_DEPTH, DiffError, GOLDEN_SEED, IndexTable, eq_f64_canonical};

/// Options controlling primary-key columnar diffing via [`diff_batches_with_options`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ColumnarDiffOptions {
    /// Reject duplicate primary keys in `left` or `right` with [`DiffError::DuplicateKey`].
    pub reject_duplicate_keys: bool,
    /// Optional hash seed (`0` uses a deterministic built-in seed).
    pub seed: u64,
}

/// Single matched row whose non-key column values changed between `left` and `right`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ColumnarRowChange {
    /// Zero-based global active row index across `left` batches.
    pub left_row: usize,
    /// Zero-based global active row index across `right` batches.
    pub right_row: usize,
    /// Sorted column indices whose values differ between `left_row` and `right_row`.
    pub changed_columns: Vec<usize>,
}

/// Result of a primary-key diff across two [`OwnedBatch`] slices.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ColumnarDiffResult {
    /// Zero-based global active row indices present only in `right`.
    pub added: Vec<usize>,
    /// Zero-based global active row indices present only in `left`.
    pub removed: Vec<usize>,
    /// Matched rows where at least one non-key column changed.
    pub modified: Vec<ColumnarRowChange>,
    /// Number of matched rows where all columns are semantically equal.
    pub unchanged: usize,
}

/// Computes an `O(N)` primary-key diff between two [`OwnedBatch`] slices using default options.
pub fn diff_batches(
    left: &[OwnedBatch],
    right: &[OwnedBatch],
    key_cols: &[usize],
) -> Result<ColumnarDiffResult, DiffError> {
    diff_batches_with_options(left, right, key_cols, &ColumnarDiffOptions::default())
}

/// Computes an `O(N)` primary-key diff between two [`OwnedBatch`] slices with explicit options.
pub fn diff_batches_with_options(
    left: &[OwnedBatch],
    right: &[OwnedBatch],
    key_cols: &[usize],
    opts: &ColumnarDiffOptions,
) -> Result<ColumnarDiffResult, DiffError> {
    let bad = |message| DiffError::InvalidColumn { message };
    if key_cols.is_empty() {
        return Err(bad("key_cols must contain at least one column index".into()));
    }
    let check_side = |batches: &[OwnedBatch], side: &str| {
        batches.iter().enumerate().try_fold(None, |ncols, (bi, b)| {
            if b.is_empty() && b.columns.is_empty() {
                return Ok(ncols);
            }
            let n = b.columns.len();
            if ncols.is_some_and(|prev| prev != n) {
                return Err(bad(format!(
                    "{side} batch {bi} has {n} columns, expected {}",
                    ncols.unwrap()
                )));
            }
            Ok(Some(n))
        })
    };
    let ncols = match (check_side(left, "left")?, check_side(right, "right")?) {
        (Some(l), Some(r)) if l != r => {
            return Err(bad(format!(
                "column count mismatch: left has {l}, right has {r}"
            )));
        }
        (Some(n), _) | (_, Some(n)) => n,
        (None, None) => return Ok(ColumnarDiffResult::default()),
    };
    let mut is_key = vec![false; ncols];
    for &kc in key_cols {
        if kc >= ncols {
            return Err(bad(format!(
                "key column {kc} out of bounds for {ncols} columns"
            )));
        }
        is_key[kc] = true;
    }
    let value_cols: Vec<_> = (0..ncols).filter(|&c| !is_key[c]).collect();
    let (left_locs, right_locs) = (flatten_active_rows(left), flatten_active_rows(right));
    let seed = if opts.seed == 0 {
        DEFAULT_HASH_SEED
    } else {
        opts.seed
    };
    let check_right_dup = |rt: &mut IndexTable, r_idx: usize, loc: (u32, u32), h: u64| {
        if rt.insert_unique(r_idx, h, |p| {
            keys_equal(right, right_locs[p], right, loc, key_cols)
        }) {
            Ok(())
        } else {
            Err(DiffError::DuplicateKey { row: r_idx })
        }
    };
    if left_locs.is_empty() {
        if opts.reject_duplicate_keys && right_locs.len() > 1 {
            let mut rtable = IndexTable::new(right_locs.len(), 0);
            for (r_idx, &loc) in right_locs.iter().enumerate() {
                let h = hash_row_key(&right[loc.0 as usize], loc.1 as usize, key_cols, seed);
                check_right_dup(&mut rtable, r_idx, loc, h)?;
            }
        }
        return Ok(ColumnarDiffResult {
            added: (0..right_locs.len()).collect(),
            ..Default::default()
        });
    }
    if right_locs.is_empty() && !opts.reject_duplicate_keys {
        return Ok(ColumnarDiffResult {
            removed: (0..left_locs.len()).collect(),
            ..Default::default()
        });
    }
    let mut table = IndexTable::new(left_locs.len(), left_locs.len());
    for (l_idx, &loc) in left_locs.iter().enumerate() {
        let h = hash_row_key(&left[loc.0 as usize], loc.1 as usize, key_cols, seed);
        if !table.insert_fifo(l_idx, h, |p| {
            keys_equal(left, left_locs[p], left, loc, key_cols)
        }) && opts.reject_duplicate_keys
        {
            return Err(DiffError::DuplicateKey { row: l_idx });
        }
    }

    let mut right_table = (opts.reject_duplicate_keys && right_locs.len() > 1)
        .then(|| IndexTable::new(right_locs.len(), 0));
    let (mut matched_left, mut added, mut modified, mut unchanged) =
        (vec![false; left_locs.len()], Vec::new(), Vec::new(), 0usize);
    for (r_idx, &r_loc) in right_locs.iter().enumerate() {
        let rb = &right[r_loc.0 as usize];
        let h = hash_row_key(rb, r_loc.1 as usize, key_cols, seed);
        if let Some(rt) = right_table.as_mut() {
            check_right_dup(rt, r_idx, r_loc, h)?;
        }
        let Some(l_idx) = table.pop_fifo(h, |rep| {
            keys_equal(left, left_locs[rep], right, r_loc, key_cols)
        }) else {
            added.push(r_idx);
            continue;
        };
        matched_left[l_idx] = true;
        let l_loc = left_locs[l_idx];
        let lb = &left[l_loc.0 as usize];
        let changed: Vec<_> = value_cols
            .iter()
            .copied()
            .filter(|&c| {
                !cells_equal(
                    &lb.columns[c],
                    l_loc.1 as usize,
                    &rb.columns[c],
                    r_loc.1 as usize,
                )
            })
            .collect();
        if changed.is_empty() {
            unchanged += 1;
        } else {
            modified.push(ColumnarRowChange {
                left_row: l_idx,
                right_row: r_idx,
                changed_columns: changed,
            });
        }
    }
    Ok(ColumnarDiffResult {
        added,
        removed: matched_left
            .iter()
            .enumerate()
            .filter_map(|(i, &m)| (!m).then_some(i))
            .collect(),
        modified,
        unchanged,
    })
}

fn flatten_active_rows(batches: &[OwnedBatch]) -> Vec<(u32, u32)> {
    let mut locs = Vec::with_capacity(batches.iter().map(OwnedBatch::len).sum());
    for (bi, b) in batches.iter().enumerate() {
        match &b.sel {
            Some(sel) => locs.extend(sel.iter().map(|&r| (bi as u32, r))),
            None => locs.extend((0..b.raw_len() as u32).map(|r| (bi as u32, r))),
        }
    }
    locs
}

#[inline]
fn hash_row_key(batch: &OwnedBatch, row: usize, key_cols: &[usize], seed: u64) -> u64 {
    if let &[c] = key_cols {
        return hash_col_row(&batch.columns[c], row, seed);
    }
    key_cols.iter().enumerate().fold(seed, |acc, (i, &c)| {
        mix64(
            acc ^ hash_col_row(&batch.columns[c], row, seed) ^ (i as u64).wrapping_mul(GOLDEN_SEED),
        )
    })
}

#[inline]
fn keys_equal(
    left: &[OwnedBatch],
    l: (u32, u32),
    right: &[OwnedBatch],
    r: (u32, u32),
    key_cols: &[usize],
) -> bool {
    let (lb, rb) = (&left[l.0 as usize], &right[r.0 as usize]);
    key_cols
        .iter()
        .all(|&c| cells_equal(&lb.columns[c], l.1 as usize, &rb.columns[c], r.1 as usize))
}

fn cells_equal(a: &ColumnVector<'_>, ra: usize, b: &ColumnVector<'_>, rb: usize) -> bool {
    let (va, vb) = (a.is_valid(ra), b.is_valid(rb));
    if !va || !vb {
        return va == vb && a.is_absent(ra) == b.is_absent(rb);
    }
    if let ColumnData::Dictionary { keys, values } = &a.data {
        return cells_equal(values, keys.get(ra), b, rb);
    }
    if let ColumnData::Dictionary { keys, values } = &b.data {
        return cells_equal(a, ra, values, keys.get(rb));
    }
    let (ta, tb) = (&a.logical_type, &b.logical_type);
    match (&a.data, &b.data) {
        (ColumnData::FlatI64(xa), ColumnData::FlatI64(xb)) if ta == tb => xa[ra] == xb[rb],
        (ColumnData::FlatI32(xa), ColumnData::FlatI32(xb)) if ta == tb => xa[ra] == xb[rb],
        (ColumnData::FlatU64(xa), ColumnData::FlatU64(xb)) => xa[ra] == xb[rb],
        (ColumnData::FlatI128(xa), ColumnData::FlatI128(xb)) if ta == tb => xa[ra] == xb[rb],
        (ColumnData::FlatF64(xa), ColumnData::FlatF64(xb)) => eq_f64_canonical(xa[ra], xb[rb]),
        (ColumnData::FlatBool(xa), ColumnData::FlatBool(xb)) => (xa[ra] != 0) == (xb[rb] != 0),
        (
            ColumnData::StringView {
                views: xa,
                buffers: ba,
            },
            ColumnData::StringView {
                views: xb,
                buffers: bb,
            },
        ) if ta == tb && !matches!(ta, LogicalType::Variant) => {
            xa[ra].as_bytes(ba.as_slice()) == xb[rb].as_bytes(bb.as_slice())
        }
        _ => scalars_cell_equal(&a.slice_row_typed_scalar(ra), &b.slice_row_typed_scalar(rb)),
    }
}

#[inline]
fn scalar_as_decimal(s: &ScalarValue) -> Option<(i128, i8)> {
    match *s {
        ScalarValue::Int32(x) => Some((i128::from(x), 0)),
        ScalarValue::Int64(x) => Some((i128::from(x), 0)),
        ScalarValue::UInt64(x) => Some((i128::from(x), 0)),
        ScalarValue::Int128(x) => Some((x, 0)),
        ScalarValue::Decimal128 { value, scale, .. } => Some((value, scale)),
        _ => None,
    }
}

fn scalars_cell_equal(a: &ScalarValue, b: &ScalarValue) -> bool {
    use alloc::collections::BTreeMap;
    fn var(bytes: &[u8]) -> Option<VariantRef<'_>> {
        decode_variant_framed(bytes).and_then(|(m, v)| VariantRef::decode(m, v))
    }
    let (mut lhs, mut rhs, mut depth) = (a, b, 0usize);
    let mut stack = Vec::new();
    loop {
        if depth >= DEFAULT_MAX_DEPTH {
            return false;
        }
        match (lhs, rhs) {
            (ScalarValue::Null, ScalarValue::Null) | (ScalarValue::Absent, ScalarValue::Absent) => {
            }
            (ScalarValue::Bool(x), ScalarValue::Bool(y)) => {
                if x != y {
                    return false;
                }
            }
            (ScalarValue::Float64(x), ScalarValue::Float64(y)) => {
                if !eq_f64_canonical(*x, *y) {
                    return false;
                }
            }
            (ScalarValue::Utf8(x), ScalarValue::Utf8(y)) => {
                if x != y {
                    return false;
                }
            }
            (ScalarValue::Binary(x), ScalarValue::Binary(y)) => {
                if x != y {
                    return false;
                }
            }
            (ScalarValue::Date32(x), ScalarValue::Date32(y)) => {
                if x != y {
                    return false;
                }
            }
            (
                ScalarValue::Timestamp64 {
                    ticks: tx,
                    unit: ux,
                    ..
                },
                ScalarValue::Timestamp64 {
                    ticks: ty,
                    unit: uy,
                    ..
                },
            ) => {
                if timestamp_to_nanos(*tx, *ux) != timestamp_to_nanos(*ty, *uy) {
                    return false;
                }
            }
            (ScalarValue::Variant(x), ScalarValue::Variant(y)) => match (var(x), var(y)) {
                (Some(vx), Some(vy)) if vx.cmp_jq_total(&vy) == Ordering::Equal => {}
                (None, None) if x == y => {}
                _ => return false,
            },
            (ScalarValue::Variant(x), other) | (other, ScalarValue::Variant(x)) => {
                if var(x).is_none_or(|vx| vx.cmp_vs_scalar(other) != Some(Ordering::Equal)) {
                    return false;
                }
            }
            (ScalarValue::List(xs), ScalarValue::List(ys)) => {
                if xs.len() != ys.len() {
                    return false;
                }
                stack.extend(xs.iter().zip(ys).map(|(x, y)| (x, y, depth + 1)));
            }
            (ScalarValue::Struct(xs), ScalarValue::Struct(ys)) => {
                if xs.len() != ys.len() {
                    return false;
                }
                if xs.iter().zip(ys).all(|((kx, _), (ky, _))| kx == ky) {
                    stack.extend(
                        xs.iter()
                            .zip(ys)
                            .map(|((_, vx), (_, vy))| (vx, vy, depth + 1)),
                    );
                } else {
                    let mut mx: BTreeMap<&str, Vec<&ScalarValue>> = BTreeMap::new();
                    let mut my: BTreeMap<&str, Vec<&ScalarValue>> = BTreeMap::new();
                    for (k, v) in xs {
                        mx.entry(k.as_ref()).or_default().push(v);
                    }
                    for (k, v) in ys {
                        my.entry(k.as_ref()).or_default().push(v);
                    }
                    if mx.len() != my.len() {
                        return false;
                    }
                    for (k, vxs) in mx {
                        let Some(vys) = my.get(k) else {
                            return false;
                        };
                        if vxs.len() != vys.len() {
                            return false;
                        }
                        stack.extend(
                            vxs.into_iter()
                                .zip(vys)
                                .map(|(vx, &vy)| (vx, vy, depth + 1)),
                        );
                    }
                }
            }
            (ScalarValue::Float64(f), other) | (other, ScalarValue::Float64(f)) => {
                if scalar_as_decimal(other)
                    .is_none_or(|(v, s)| cmp_decimal_vs_f64(v, s, *f) != Some(Ordering::Equal))
                {
                    return false;
                }
            }
            _ => match (scalar_as_decimal(lhs), scalar_as_decimal(rhs)) {
                (Some((va, sa)), Some((vb, sb)))
                    if cmp_decimal128_exact(va, sa, vb, sb) == Ordering::Equal => {}
                (Some(_), Some(_)) => return false,
                _ if lhs == rhs => {}
                _ => return false,
            },
        }
        let Some(next) = stack.pop() else {
            return true;
        };
        (lhs, rhs, depth) = next;
    }
}
