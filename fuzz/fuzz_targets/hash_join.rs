#![no_main]

use std::cmp::Ordering;
use std::sync::Arc;

use arbitrary::{Arbitrary, Unstructured};
use libfuzzer_sys::fuzz_target;
use stury::engine::{BudgetPool, EngineError, JoinBuildArtifact, JoinTableKind, hash_join_batches};
use stury::host::{InlineExecutor, MemSpillIo, NeverCancel, SpillIo};
use stury::ir::{DynamicFilterPushdown, JoinKind, JoinSpec};
use stury::model::columnar::{
    ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue, StringView, TimeUnit,
    VARIANT_EMPTY_METADATA, ValidityBitmap, VariantColumn, VariantRef, VectorBatch,
};
use stury_fuzz::{backing_from_vec, encode_variant_scalar, flatten_rows, push_string_view};

fn decode_variant_framed(framed: &[u8]) -> Option<(&[u8], &[u8])> {
    if framed.len() < 4 {
        return None;
    }
    let meta_len = u32::from_le_bytes([framed[0], framed[1], framed[2], framed[3]]) as usize;
    let rest = framed.get(4..)?;
    if meta_len > rest.len() {
        return None;
    }
    Some(rest.split_at(meta_len))
}

#[derive(Arbitrary, Clone, Copy, Debug)]
enum FuzzKeyType {
    Int64,
    Float64,
    Decimal,
    Timestamp64,
    Utf8,
    Variant,
}

#[derive(Arbitrary, Debug)]
struct FuzzJoinInput {
    kind_idx: u8,
    key_type: FuzzKeyType,
    two_keys: bool,
    null_eq_0: bool,
    null_eq_1: bool,
    enable_df: bool,
    high_penalty_df: bool,
    tight_spill: bool,
    heavy_skew: bool,
    domain: u8,
    left_raw: Vec<(u8, u8)>,
    right_raw: Vec<(u8, u8)>,
}

fn key_logical_type(kt: FuzzKeyType) -> LogicalType {
    match kt {
        FuzzKeyType::Int64 => LogicalType::Int64,
        FuzzKeyType::Float64 => LogicalType::Float64,
        FuzzKeyType::Decimal => LogicalType::Decimal {
            precision: 10,
            scale: 2,
        },
        FuzzKeyType::Timestamp64 => LogicalType::Timestamp64 {
            unit: TimeUnit::Microsecond,
            tz_id: 0,
        },
        FuzzKeyType::Utf8 => LogicalType::Utf8,
        FuzzKeyType::Variant => LogicalType::Variant,
    }
}

fn decode_key(b: u8, domain: i64, kt: FuzzKeyType) -> ScalarValue {
    if b.is_multiple_of(7) {
        return ScalarValue::Null;
    }
    let v = (b as i64) % domain - domain / 2;
    match kt {
        FuzzKeyType::Int64 => ScalarValue::Int64(v),
        FuzzKeyType::Float64 => match b % 11 {
            0 => ScalarValue::Float64(-0.0),
            1 => ScalarValue::Float64(0.0),
            2 => ScalarValue::Float64(f64::NAN),
            _ => ScalarValue::Float64(v as f64 * 0.5),
        },
        FuzzKeyType::Decimal => ScalarValue::Decimal128 {
            value: i128::from(v) * 25,
            precision: 10,
            scale: 2,
        },
        FuzzKeyType::Timestamp64 => ScalarValue::Timestamp64 {
            ticks: v * 1_000_000,
            unit: TimeUnit::Microsecond,
            tz_id: 0,
        },
        FuzzKeyType::Utf8 => ScalarValue::Utf8(format!("k{v}")),
        FuzzKeyType::Variant => match b % 4 {
            0 => encode_variant_scalar(&ScalarValue::Int64(v)),
            1 => encode_variant_scalar(&ScalarValue::Utf8(format!("v{v}"))),
            2 => encode_variant_scalar(&ScalarValue::Float64(v as f64 * 0.5)),
            _ => encode_variant_scalar(&ScalarValue::Bool((v & 1) == 0)),
        },
    }
}

fn build_col_from_scalars(ty: &LogicalType, vals: &[ScalarValue]) -> ColumnVector<'static> {
    let n = vals.len();
    let mut bm = ValidityBitmap::all_valid(n);
    let mut any_null = false;
    for (i, v) in vals.iter().enumerate() {
        if v.is_null_or_absent() {
            bm.set_null(i);
            any_null = true;
        }
    }
    let validity = any_null.then_some(bm);
    let data = match ty {
        LogicalType::Int64 => ColumnData::FlatI64(
            vals.iter()
                .map(|v| if let ScalarValue::Int64(x) = v { *x } else { 0 })
                .collect(),
        ),
        LogicalType::Float64 => ColumnData::FlatF64(
            vals.iter()
                .map(|v| {
                    if let ScalarValue::Float64(x) = v {
                        *x
                    } else {
                        0.0
                    }
                })
                .collect(),
        ),
        LogicalType::Decimal { .. } => ColumnData::FlatI128(
            vals.iter()
                .map(|v| {
                    if let ScalarValue::Decimal128 { value, .. } = v {
                        *value
                    } else {
                        0
                    }
                })
                .collect(),
        ),
        LogicalType::Timestamp64 { .. } => ColumnData::FlatI64(
            vals.iter()
                .map(|v| {
                    if let ScalarValue::Timestamp64 { ticks, .. } = v {
                        *ticks
                    } else {
                        0
                    }
                })
                .collect(),
        ),
        LogicalType::Utf8 => {
            let (mut views, mut arena) = (Vec::with_capacity(n), Vec::new());
            for v in vals {
                if let ScalarValue::Utf8(s) = v {
                    push_string_view(&mut views, &mut arena, s.as_bytes());
                } else {
                    views.push(StringView::EMPTY);
                }
            }
            ColumnData::StringView {
                views,
                buffers: backing_from_vec(arena),
            }
        }
        LogicalType::Variant => {
            let (mut views, mut arena) = (Vec::with_capacity(n), Vec::new());
            for v in vals {
                if let ScalarValue::Variant(framed) = v
                    && let Some((_, raw)) = decode_variant_framed(framed)
                {
                    push_string_view(&mut views, &mut arena, raw);
                } else {
                    views.push(VariantColumn::null_view());
                }
            }
            ColumnData::Variant(Box::new(VariantColumn::from_parts(
                VARIANT_EMPTY_METADATA.to_vec(),
                views,
                backing_from_vec(arena),
            )))
        }
        _ => unreachable!(),
    };
    ColumnVector::with_validity(ty.clone(), data, validity)
}

fn build_batch(schema: &[LogicalType; 3], rows: &[(ScalarValue, ScalarValue, i64)]) -> OwnedBatch {
    let k0: Vec<ScalarValue> = rows.iter().map(|r| r.0.clone()).collect();
    let k1: Vec<ScalarValue> = rows.iter().map(|r| r.1.clone()).collect();
    let payload: Vec<i64> = rows.iter().map(|r| r.2).collect();
    VectorBatch {
        columns: vec![
            build_col_from_scalars(&schema[0], &k0),
            build_col_from_scalars(&schema[1], &k1),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(payload)),
        ],
        sel: None,
        raw_len: rows.len(),
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    }
}

fn scalar_key_eq(a: &ScalarValue, b: &ScalarValue, null_eq: bool) -> Option<bool> {
    match (a.is_null_or_absent(), b.is_null_or_absent()) {
        (true, true) => null_eq.then_some(true),
        (true, false) | (false, true) => null_eq.then_some(false),
        (false, false) => Some(match (a, b) {
            (ScalarValue::Float64(x), ScalarValue::Float64(y)) => {
                if x.is_nan() && y.is_nan() {
                    true
                } else {
                    x == y
                }
            }
            (ScalarValue::Variant(fa), ScalarValue::Variant(fb)) => {
                match (
                    decode_variant_framed(fa).and_then(|(m, r)| VariantRef::decode(m, r)),
                    decode_variant_framed(fb).and_then(|(m, r)| VariantRef::decode(m, r)),
                ) {
                    (Some(va), Some(vb)) => va.cmp_jq_total(&vb) == Ordering::Equal,
                    _ => fa == fb,
                }
            }
            _ => a == b,
        }),
    }
}

fn row_pair_match(
    l: &(ScalarValue, ScalarValue, i64),
    r: &(ScalarValue, ScalarValue, i64),
    n_keys: usize,
    null_eq: &[bool],
) -> Option<bool> {
    let mut any_unknown = false;
    let pairs = [(&l.0, &r.0), (&l.1, &r.1)];
    for i in 0..n_keys {
        match scalar_key_eq(pairs[i].0, pairs[i].1, null_eq[i]) {
            Some(false) => return Some(false),
            None => any_unknown = true,
            Some(true) => {}
        }
    }
    if any_unknown { None } else { Some(true) }
}

fn canonicalize_scalar(s: &ScalarValue, variant_delim: bool) -> String {
    let decoded;
    let s = if let ScalarValue::Variant(framed) = s
        && let Some((m, r)) = decode_variant_framed(framed)
        && let Some(v) = VariantRef::decode(m, r)
    {
        decoded = v.to_scalar(r, true);
        &decoded
    } else {
        s
    };
    match s {
        ScalarValue::Float64(f) if f.is_nan() => String::from("Float64(NaN)"),
        ScalarValue::Float64(f) if *f == 0.0 => {
            if variant_delim {
                String::from("Int64(0)")
            } else {
                String::from("Float64(0.0)")
            }
        }
        ScalarValue::Float64(f) if variant_delim && f.is_finite() && f.fract() == 0.0 => {
            format!("Int64({})", *f as i64)
        }
        _ => format!("{s:?}"),
    }
}

fn collect_sorted_rows(
    batches: &[VectorBatch<'_>],
    kind: JoinKind,
    n_keys: usize,
) -> Vec<Vec<String>> {
    let mut rows = flatten_rows(batches, true);
    normalize_and_sort_rows(&mut rows, kind, n_keys)
}

fn decode_rows(
    raw: &[(u8, u8)],
    limit: usize,
    id_base: i64,
    domain: i64,
    kt: FuzzKeyType,
) -> Vec<(ScalarValue, ScalarValue, i64)> {
    raw.iter()
        .take(limit)
        .enumerate()
        .map(|(i, &(a, b))| {
            (
                decode_key(a, domain, kt),
                decode_key(b, domain, kt),
                id_base + i as i64,
            )
        })
        .collect()
}

fn assert_join_parity<S: std::fmt::Debug>(
    expected: Result<&Vec<Vec<String>>, &()>,
    actual: Result<(Vec<VectorBatch<'_>>, S), EngineError>,
    kind: JoinKind,
    kt: FuzzKeyType,
    n_keys: usize,
    allow_oom: bool,
    label: &str,
) {
    match (expected, actual) {
        (Err(()), Err(EngineError::CardinalityViolation(_))) => {}
        (Ok(exp), Ok((batches, _))) => {
            assert_eq!(
                collect_sorted_rows(&batches, kind, n_keys),
                *exp,
                "{label} mismatch for {kind:?} {kt:?}"
            );
        }
        (_, Err(EngineError::OutOfMemory)) if allow_oom => {}
        (exp, act) => panic!("unexpected {label} parity: exp={exp:?}, act={act:?}"),
    }
}

fn normalize_and_sort_rows(
    rows: &mut [Vec<ScalarValue>],
    kind: JoinKind,
    n_keys: usize,
) -> Vec<Vec<String>> {
    let variant_delim = matches!(kind, JoinKind::LeftDelim | JoinKind::RightDelim);
    if kind == JoinKind::LeftDelim {
        for r in rows.iter_mut() {
            for col in &mut r[n_keys..3] {
                *col = ScalarValue::Null;
            }
        }
    } else if kind == JoinKind::RightDelim {
        for r in rows.iter_mut() {
            for col in &mut r[3 + n_keys..6] {
                *col = ScalarValue::Null;
            }
        }
    }
    let mut out: Vec<Vec<String>> = rows
        .iter()
        .map(|r| {
            r.iter()
                .map(|v| canonicalize_scalar(v, variant_delim))
                .collect()
        })
        .collect();
    out.sort();
    out
}

fn reference_nested_loop(
    left: &[(ScalarValue, ScalarValue, i64)],
    right: &[(ScalarValue, ScalarValue, i64)],
    kind: JoinKind,
    n_keys: usize,
    null_eq: &[bool],
) -> Result<Vec<Vec<String>>, ()> {
    let mut out = Vec::new();
    let mut eff_right = right.to_vec();
    if kind == JoinKind::RightDelim {
        let mut deduped = Vec::new();
        for r in right {
            let exists = deduped
                .iter()
                .any(|prev| row_pair_match(prev, r, n_keys, null_eq) == Some(true));
            if !exists {
                deduped.push(r.clone());
            }
        }
        eff_right = deduped;
    }
    let mut right_matched = vec![false; eff_right.len()];
    let mut seen_left: Vec<(ScalarValue, ScalarValue)> = Vec::new();

    let row_cols =
        |r: &(ScalarValue, ScalarValue, i64)| [r.0.clone(), r.1.clone(), ScalarValue::Int64(r.2)];
    let null3 = [ScalarValue::Null, ScalarValue::Null, ScalarValue::Null];

    for l in left {
        if kind == JoinKind::LeftDelim {
            let k = (
                l.0.clone(),
                if n_keys > 1 {
                    l.1.clone()
                } else {
                    ScalarValue::Null
                },
            );
            let exists = seen_left.iter().any(|prev| {
                scalar_key_eq(&prev.0, &k.0, true) == Some(true)
                    && (n_keys == 1 || scalar_key_eq(&prev.1, &k.1, true) == Some(true))
            });
            if exists {
                continue;
            }
            seen_left.push(k);
        }
        let mut matches = Vec::new();
        let mut saw_unknown = false;
        for (ri, r) in eff_right.iter().enumerate() {
            match row_pair_match(l, r, n_keys, null_eq) {
                Some(true) => matches.push(ri),
                None => saw_unknown = true,
                Some(false) => {}
            }
        }
        let l_cols = row_cols(l).to_vec();
        match kind {
            JoinKind::Semi if !matches.is_empty() => out.push(l_cols),
            JoinKind::Anti if matches.is_empty() => out.push(l_cols),
            JoinKind::Semi | JoinKind::Anti => {}
            JoinKind::Mark => {
                let mut row = l_cols;
                row.push(if !matches.is_empty() {
                    ScalarValue::Bool(true)
                } else if saw_unknown {
                    ScalarValue::Null
                } else {
                    ScalarValue::Bool(false)
                });
                out.push(row);
            }
            JoinKind::Single => {
                if matches.len() > 1 {
                    return Err(());
                }
                let mut row = l_cols;
                row.extend(
                    matches
                        .first()
                        .map_or_else(|| null3.clone(), |&ri| row_cols(&eff_right[ri])),
                );
                out.push(row);
            }
            JoinKind::Inner
            | JoinKind::Left
            | JoinKind::Right
            | JoinKind::Full
            | JoinKind::LeftDelim
            | JoinKind::RightDelim => {
                if matches.is_empty() {
                    if matches!(kind, JoinKind::Left | JoinKind::Full) {
                        let mut row = l_cols;
                        row.extend(null3.clone());
                        out.push(row);
                    }
                } else {
                    for &ri in &matches {
                        right_matched[ri] = true;
                        let mut row = l_cols.clone();
                        row.extend(row_cols(&eff_right[ri]));
                        out.push(row);
                    }
                }
            }
            _ => unreachable!(),
        }
    }

    if matches!(kind, JoinKind::Right | JoinKind::Full) {
        for (ri, &matched) in right_matched.iter().enumerate() {
            if !matched {
                let mut row = null3.to_vec();
                row.extend(row_cols(&eff_right[ri]));
                out.push(row);
            }
        }
    }
    Ok(normalize_and_sort_rows(&mut out, kind, n_keys))
}

fuzz_target!(|data: &[u8]| {
    let mut u = Unstructured::new(data);
    let Ok(inp) = FuzzJoinInput::arbitrary(&mut u) else {
        return;
    };

    const KINDS: [JoinKind; 10] = [
        JoinKind::Inner,
        JoinKind::Left,
        JoinKind::Right,
        JoinKind::Full,
        JoinKind::Semi,
        JoinKind::Anti,
        JoinKind::Mark,
        JoinKind::Single,
        JoinKind::LeftDelim,
        JoinKind::RightDelim,
    ];
    let kind = KINDS[usize::from(inp.kind_idx % 10)];
    let n_keys = if inp.two_keys { 2 } else { 1 };
    let default_neq = matches!(kind, JoinKind::LeftDelim | JoinKind::RightDelim);
    let null_eq = if default_neq {
        vec![true; n_keys]
    } else if n_keys == 1 {
        vec![inp.null_eq_0]
    } else {
        vec![inp.null_eq_0, inp.null_eq_1]
    };
    let domain = ((inp.domain % 12) + 2) as i64;
    let kt = inp.key_type;

    let mut left_rows = decode_rows(&inp.left_raw, 36, 0, domain, kt);
    let mut right_rows = decode_rows(&inp.right_raw, 40, 1000, domain, kt);

    // Heavy skew mode (`>= 85%` duplicate hot key) to trigger horizontal chunk-sliced spill.
    if inp.heavy_skew && !matches!(kind, JoinKind::Single) {
        let hot = decode_key(1, domain, kt);
        let n_hot = 48;
        for i in 0..n_hot {
            right_rows.push((hot.clone(), hot.clone(), 5000 + i as i64));
        }
        for i in 0..12 {
            left_rows.push((hot.clone(), hot.clone(), 9000 + i as i64));
        }
    }

    let kty = key_logical_type(kt);
    let schema = [kty.clone(), kty, LogicalType::Int64];
    let lb = build_batch(&schema, &left_rows);
    let rb = build_batch(&schema, &right_rows);
    let keys: Vec<usize> = (0..n_keys).collect();
    let spec = JoinSpec::new(kind, keys.clone(), keys.clone())
        .with_null_eq(null_eq.clone())
        .with_dynamic_filter(DynamicFilterPushdown {
            enabled: inp.enable_df,
            high_penalty_pushdown: inp.high_penalty_df,
        });

    let expected = reference_nested_loop(&left_rows, &right_rows, kind, n_keys, &null_eq);

    // 1. In-memory hash join parity against nested-loop oracle.
    let mem_pool = BudgetPool::new(usize::MAX, None);
    let actual = hash_join_batches(
        std::slice::from_ref(&lb),
        &schema,
        std::slice::from_ref(&rb),
        &schema,
        &spec,
        &mem_pool,
        0x1234_5678,
        &InlineExecutor,
        &NeverCancel,
    );
    assert_join_parity(
        expected.as_ref(),
        actual,
        kind,
        kt,
        n_keys,
        false,
        "hash_join",
    );

    // 2. DynamicFilter zero-false-negative check + PerfectArray vs Unchained parity.
    if let Ok(art) = JoinBuildArtifact::build_from_batches(
        std::slice::from_ref(&rb),
        &schema,
        &spec,
        0x1234_5678,
        &mem_pool,
        Some(&InlineExecutor),
    ) {
        if let Some(df) = art.dynamic_filter() {
            for (k0, k1, _) in &right_rows {
                if k0.is_null_or_absent()
                    || matches!(k0, ScalarValue::Float64(f) if f.is_nan())
                    || (n_keys > 1 && !null_eq[1] && k1.is_null_or_absent())
                {
                    continue;
                }
                assert!(
                    df.may_match_scalar(k0),
                    "DynamicFilter false negative on build key {k0:?} ({kt:?})"
                );
                if let ScalarValue::Int64(v) = k0 {
                    assert!(
                        df.may_match_i64(*v),
                        "DynamicFilter may_match_i64 FN on {v}"
                    );
                } else if let ScalarValue::Utf8(s) = k0 {
                    assert!(
                        df.may_match_bytes(s.as_bytes()),
                        "DynamicFilter may_match_bytes FN on {s}"
                    );
                }
            }
        }

        // PerfectArray vs Unchained parity: append one unreachable sentinel key (`i64::MAX - 1`)
        // to exceed `PERFECT_ARRAY_MAX_SPAN` and force `JoinTableKind::Unchained`.
        if matches!(kt, FuzzKeyType::Int64)
            && n_keys == 1
            && art.table_kind() == JoinTableKind::PerfectArray
            && let Ok(exp) = expected.as_ref()
        {
            let mut wide_right = right_rows.clone();
            wide_right.push((
                ScalarValue::Int64(i64::MAX - 1),
                ScalarValue::Int64(0),
                -9999,
            ));
            let rb_wide = build_batch(&schema, &wide_right);
            let art_u = JoinBuildArtifact::build_from_batches(
                std::slice::from_ref(&rb_wide),
                &schema,
                &spec,
                0x1234_5678,
                &mem_pool,
                Some(&InlineExecutor),
            )
            .unwrap();
            assert_eq!(art_u.table_kind(), JoinTableKind::Unchained);
            if let Ok((batches_u, _)) = hash_join_batches(
                std::slice::from_ref(&lb),
                &schema,
                std::slice::from_ref(&rb_wide),
                &schema,
                &spec,
                &mem_pool,
                0x1234_5678,
                &InlineExecutor,
                &NeverCancel,
            ) {
                let mut got = collect_sorted_rows(&batches_u, kind, n_keys);
                got.retain(|row| {
                    !row.iter()
                        .any(|c| c == "Int64(-9999)" || c == "Int64(9223372036854775806)")
                });
                assert_eq!(got, *exp, "PerfectArray vs Unchained mismatch for {kind:?}");
            }
        }
    }

    // 3. Grace spill (including >= 85% skew horizontal spill) under tight BudgetPool.
    if (inp.tight_spill || inp.heavy_skew) && !(kind == JoinKind::Mark && n_keys > 1) {
        let spill_io = Arc::new(MemSpillIo::new(64 * 1024 * 1024));
        let tight_pool = BudgetPool::new(4096, Some(Arc::clone(&spill_io) as Arc<dyn SpillIo>));
        let spilled = hash_join_batches(
            std::slice::from_ref(&lb),
            &schema,
            std::slice::from_ref(&rb),
            &schema,
            &spec,
            &tight_pool,
            0x1234_5678,
            &InlineExecutor,
            &NeverCancel,
        );
        assert_join_parity(
            expected.as_ref(),
            spilled,
            kind,
            kt,
            n_keys,
            true,
            "grace_spill",
        );
        assert_eq!(spill_io.spill_bytes(), 0, "spill handle leaked");
    }
});
