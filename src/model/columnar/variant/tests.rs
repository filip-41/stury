use super::super::hash::{hash_col_row, hash_scalar};
use super::super::{
    BufferBacking, BufferBackingList, ColumnData, ColumnVector, DictKeys, LogicalType, ScalarValue,
    StringView, TimeUnit, ValidityBitmap,
};
use super::promote::try_append_same_type;
use super::*;
use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;

fn i64_col(v: Vec<i64>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(v))
}

fn const_col(lt: LogicalType, value: ScalarValue, len: usize) -> ColumnVector<'static> {
    ColumnVector::new(lt, ColumnData::Constant { value, len })
}

fn view_for(bytes: &[u8], bufs: &mut BufferBackingList<'static>) -> StringView {
    StringView::try_new_inline(bytes).unwrap_or_else(|| {
        let idx = bufs.push(BufferBacking::from_vec(bytes.to_vec()));
        StringView::new_outline(bytes, idx, 0)
    })
}

fn encode_kv_obj(seed: u64, key: &[u8], val: i64) -> (Vec<u8>, Vec<u8>) {
    let mut mb = VariantMetadataBuilder::with_seed(seed);
    let kid = mb.intern(key);
    let (meta, rm) = mb.finish();
    let mut iv = Vec::new();
    variant_enc::encode_i64(&mut iv, val);
    let mut obj = Vec::new();
    variant_enc::encode_object(&mut obj, &[(rm[kid as usize], &iv)]);
    (meta, obj)
}

fn framed_kv_obj(seed: u64, key: &[u8], val: i64) -> Vec<u8> {
    let (meta, obj) = encode_kv_obj(seed, key, val);
    let mut framed = Vec::with_capacity(4 + meta.len() + obj.len());
    framed.extend_from_slice(&(meta.len() as u32).to_le_bytes());
    framed.extend_from_slice(&meta);
    framed.extend_from_slice(&obj);
    framed
}

fn dict_u16_col(
    val_ty: LogicalType,
    keys: Vec<u16>,
    values: ColumnVector<'static>,
) -> ColumnVector<'static> {
    ColumnVector::new(
        LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(val_ty),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U16(keys),
            values: Arc::new(values),
        },
    )
}

#[test]
fn variant_hash_commutes_unsorted_objects_and_normalizes_timestamp_units() {
    let seed = 0x1234_5678_9abc_def0u64;

    // Build two unsorted metadata dictionaries with reversed key orders: ["beta", "alpha"] vs ["alpha", "beta"].
    let build_unsorted_meta = |keys: &[&[u8]]| -> Vec<u8> {
        let mut out = vec![0x01, keys.len() as u8, 0]; // version=1, sorted=0, offset_size=1
        let mut off = 0u8;
        for k in keys {
            off += k.len() as u8;
            out.push(off);
        }
        for k in keys {
            out.extend_from_slice(k);
        }
        out
    };

    let (meta_ab, meta_ba) = (
        build_unsorted_meta(&[b"alpha", b"beta"]),
        build_unsorted_meta(&[b"beta", b"alpha"]),
    );
    let (mut v1, mut v2, mut obj_ab, mut obj_ba) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    variant_enc::encode_i64(&mut v1, 10);
    variant_enc::encode_str(&mut v2, b"hello");
    variant_enc::encode_object(&mut obj_ab, &[(0, &v1), (1, &v2)]);
    variant_enc::encode_object(&mut obj_ba, &[(0, &v2), (1, &v1)]);

    let ref_ab = VariantRef::decode(&meta_ab, &obj_ab).unwrap();
    let ref_ba = VariantRef::decode(&meta_ba, &obj_ba).unwrap();
    assert_eq!(ref_ab.cmp_jq_total(&ref_ba), Ordering::Equal);
    assert_eq!(ref_ab.hash(seed), ref_ba.hash(seed));

    // Cross-unit equal Timestamp64 instants must hash identically.
    let ts_ref = |ticks, unit| VariantRef::Timestamp64 {
        ticks,
        unit,
        tz_id: 0,
    };
    let (ts_us, ts_ns, ts_ms) = (
        ts_ref(1_000, TimeUnit::Microsecond),
        ts_ref(1_000_000, TimeUnit::Nanosecond),
        ts_ref(1, TimeUnit::Millisecond),
    );
    assert_eq!(ts_us.cmp_jq_total(&ts_ns), Ordering::Equal);
    assert_eq!(ts_ms.cmp_jq_total(&ts_ns), Ordering::Equal);
    assert_eq!(ts_us.hash(seed), ts_ns.hash(seed));
    assert_eq!(ts_ms.hash(seed), ts_ns.hash(seed));

    // Temporal VariantRef must not compare numerically against Int32 / Int64 scalars.
    assert_eq!(
        VariantRef::Date32(10).cmp_vs_scalar(&ScalarValue::Int32(10)),
        None
    );
    assert_eq!(
        VariantRef::Date32(10).cmp_vs_scalar(&ScalarValue::Int64(10)),
        None
    );
    assert_eq!(ts_ns.cmp_vs_scalar(&ScalarValue::Int64(1_000_000)), None);
    assert_eq!(
        ts_us.cmp_vs_scalar(&ScalarValue::Timestamp64 {
            ticks: 1_000_000,
            tz_id: 0,
            unit: TimeUnit::Nanosecond,
        }),
        Some(Ordering::Equal)
    );
}

#[test]
fn dictionary_variant_promote_framing_timestamp_hash_and_validity_invariants() {
    // 1. Strict decode_variant_framed rejects unframed bytes.
    assert!(decode_variant_framed(&[0x00]).is_none());
    assert!(decode_variant_framed(&[0xFF, 0xFF, 0xFF, 0x7F]).is_none());

    // 2. encode_timestamp64 checked overflow returns false instead of saturating.
    let mut raw_ts = Vec::new();
    assert!(!variant_enc::encode_timestamp64(
        &mut raw_ts,
        i64::MAX,
        0,
        TimeUnit::Second,
    ));

    // 2b. Non-strict encode_scalar and encode_col_row_into fall back to i64 ticks for
    // overflowing Timestamp64 (flat, Constant, Dictionary, Struct, List), while strict_decode fails.
    let ov_ts = ScalarValue::Timestamp64 {
        ticks: i64::MAX,
        tz_id: 0,
        unit: TimeUnit::Second,
    };
    variant_enc::encode_scalar(&mut raw_ts, &ov_ts);
    assert!(matches!(
        VariantRef::decode(&VARIANT_EMPTY_METADATA, &raw_ts),
        Some(VariantRef::Int64(i64::MAX))
    ));

    let ts_lt = LogicalType::Timestamp64 {
        unit: TimeUnit::Second,
        tz_id: 0,
    };
    let flat_ts = ColumnVector::new(ts_lt.clone(), ColumnData::FlatI64(vec![i64::MAX]));
    let const_ts = const_col(ts_lt.clone(), ov_ts, 1);
    let dict_ts = dict_u16_col(ts_lt.clone(), vec![0], flat_ts.clone());
    let list_ts = ColumnVector::new(
        LogicalType::List(Box::new(ts_lt.clone())),
        ColumnData::List {
            offsets: vec![0, 1],
            values: Box::new(flat_ts.clone()),
        },
    );
    let struct_ts = ColumnVector::new(
        LogicalType::Struct(Arc::from([(Box::from("t"), ts_lt)])),
        ColumnData::Struct {
            fields: vec![(Box::from("t"), flat_ts.clone())],
            len: 1,
        },
    );
    let mut enc = VariantSubtreeEncoder::new();
    let (mut meta_out, mut val_out) = (Vec::new(), Vec::new());
    let mut enc_row =
        |col: &ColumnVector<'_>, strict: bool, meta: &mut Vec<u8>, val: &mut Vec<u8>| -> bool {
            enc.reset(false);
            encode_col_row_into(&mut enc, col, 0, 0, MAX_VARIANT_DEPTH, strict);
            enc.finish_into(meta, val)
        };
    for col in [&flat_ts, &const_ts, &dict_ts] {
        assert!(enc_row(col, false, &mut meta_out, &mut val_out));
        assert!(matches!(
            VariantRef::decode(&meta_out, &val_out),
            Some(VariantRef::Int64(i64::MAX))
        ));
        assert!(!enc_row(col, true, &mut meta_out, &mut val_out));
    }
    assert!(enc_row(&list_ts, false, &mut meta_out, &mut val_out));
    assert!(matches!(
        VariantRef::decode(&meta_out, &val_out),
        Some(VariantRef::Array(a)) if a.len() == 1 && matches!(a.get(0), Some(VariantRef::Int64(i64::MAX)))
    ));
    assert!(enc_row(&struct_ts, false, &mut meta_out, &mut val_out));
    assert!(matches!(
        VariantRef::decode(&meta_out, &val_out),
        Some(VariantRef::Object(o)) if matches!(o.get(b"t"), Some(VariantRef::Int64(i64::MAX)))
    ));

    // 3. Dictionary validity/absent lifting + Constant Null/Absent predicates never lie.
    let mut inner = i64_col(vec![10, 0, 0]);
    let mut vbm = ValidityBitmap::all_valid(3);
    vbm.set_null(1);
    vbm.set_null(2);
    let mut abm = ValidityBitmap::all_null(3);
    abm.set_valid(2);
    inner.set_validity_and_absent(Some(vbm), Some(Box::new(abm)));
    let dict = ColumnVector::wrap_dictionary_arc(vec![0, 1, 2, 0], Arc::new(inner));
    assert!(!dict.is_fast_all_valid() && dict.is_valid(0) && dict.is_valid(3));
    assert!(dict.is_null(1) && !dict.is_absent(1));
    assert!(dict.is_absent(2) && !dict.is_null(2));

    let c_null = const_col(LogicalType::Null, ScalarValue::Null, 2);
    assert!(!c_null.is_fast_all_valid() && c_null.is_null(0) && !c_null.is_valid(0));
    let c_abs = const_col(LogicalType::Null, ScalarValue::Absent, 2);
    assert!(!c_abs.is_fast_all_valid() && c_abs.is_absent(0) && !c_abs.is_null(0));

    // 4. hash_col_row and hash_scalar normalize Timestamp64 across units to match VariantRef::hash.
    let seed = 0xCAFE_BABEu64;
    let mk_ts_col = |unit, v| {
        ColumnVector::new(
            LogicalType::Timestamp64 { unit, tz_id: 0 },
            ColumnData::FlatI64(vec![v]),
        )
    };
    let h_s = hash_col_row(&mk_ts_col(TimeUnit::Second, 1), 0, seed);
    let h_ns = hash_col_row(&mk_ts_col(TimeUnit::Nanosecond, 1_000_000_000), 0, seed);
    let h_var = VariantRef::Timestamp64 {
        ticks: 1_000,
        unit: TimeUnit::Millisecond,
        tz_id: 0,
    }
    .hash(seed);
    assert_eq!(h_s, h_ns);
    assert_eq!(h_s, h_var);
    assert_eq!(
        hash_scalar(
            &ScalarValue::Timestamp64 {
                ticks: 1,
                tz_id: 0,
                unit: TimeUnit::Second,
            },
            seed,
        ),
        h_ns
    );

    // 5. merge_and_promote_into with Dictionary<Variant> transitions metadata cleanly.
    let make_dict_var = |key: &[u8], val: i64| -> ColumnVector<'static> {
        let (meta, obj) = encode_kv_obj(11, key, val);
        let mut bufs = BufferBackingList::Empty;
        let sv = view_for(&obj, &mut bufs);
        let inner_v = ColumnVector::new(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(VariantColumn::from_parts(meta, vec![sv], bufs))),
        );
        ColumnVector::wrap_dictionary_arc(vec![0, 0], Arc::new(inner_v))
    };
    let dst_col = make_dict_var(b"first_key", 11);
    let src_col = make_dict_var(b"second_key", 22);
    let merged_dict = merge_and_promote(&dst_col, &src_col, NumericDriftMode::Sql3vl);
    let ColumnData::Dictionary { keys, values } = &merged_dict.data else {
        panic!("expected Dictionary<Variant>");
    };
    let ColumnData::Variant(vc) = &values.data else {
        panic!("expected inner Variant column");
    };
    assert!(!vc.metadata.is_shared());
    let VariantRef::Object(o0) = vc.value_ref(keys.get(0)).unwrap() else {
        panic!("expected Object at row 0");
    };
    let VariantRef::Object(o2) = vc.value_ref(keys.get(2)).unwrap() else {
        panic!("expected Object at row 2");
    };
    assert!(matches!(
        o0.get(b"first_key"),
        Some(VariantRef::Int8(11) | VariantRef::Int64(11))
    ));
    assert!(matches!(
        o2.get(b"second_key"),
        Some(VariantRef::Int8(22) | VariantRef::Int64(22))
    ));

    let promoted = merge_and_promote(&dst_col, &i64_col(vec![77]), NumericDriftMode::Sql3vl);
    let ColumnData::Variant(vc2) = &promoted.data else {
        panic!("expected promoted flat Variant column");
    };
    let VariantRef::Object(p0) = vc2.value_ref(0).unwrap() else {
        panic!("expected Object at row 0");
    };
    assert!(matches!(
        p0.get(b"first_key"),
        Some(VariantRef::Int8(11) | VariantRef::Int64(11))
    ));
    assert!(matches!(
        vc2.value_ref(2),
        Some(VariantRef::Int8(77) | VariantRef::Int64(77))
    ));
}

#[test]
fn try_append_same_type_is_atomic_on_struct_and_list_failure() {
    let struct_ty = LogicalType::Struct(Arc::from([
        (Box::from("a"), LogicalType::Int64),
        (
            Box::from("b"),
            LogicalType::Dict {
                key_bits: 16,
                value_type: Box::new(LogicalType::Int64),
            },
        ),
    ]));
    let make_struct = |a: Vec<i64>, b_vals: Vec<i64>, b_keys: Vec<u16>| {
        let len = a.len();
        ColumnVector::new(
            struct_ty.clone(),
            ColumnData::Struct {
                fields: vec![
                    (Box::from("a"), i64_col(a)),
                    (
                        Box::from("b"),
                        dict_u16_col(LogicalType::Int64, b_keys, i64_col(b_vals)),
                    ),
                ],
                len,
            },
        )
    };
    let mut dst = make_struct(vec![1, 2], vec![10], vec![0, 0]);
    let src = make_struct(vec![3], vec![20], vec![0]);
    // Distinct dictionary Arcs force failure on field 1; field 0 must stay untouched.
    assert!(!try_append_same_type(&mut dst, &src));
    assert_eq!(dst.len(), 2);
    let ColumnData::Struct { fields, .. } = &dst.data else {
        panic!("expected Struct");
    };
    assert_eq!((fields[0].1.len(), fields[1].1.len()), (2, 2));

    // Same atomicity for List<Struct>.
    let list_ty = LogicalType::List(Box::new(struct_ty));
    let mk_list = |off, v| {
        ColumnVector::new(
            list_ty.clone(),
            ColumnData::List {
                offsets: off,
                values: Box::new(v),
            },
        )
    };
    let mut ldst = mk_list(vec![0, 2], dst.clone());
    let lsrc = mk_list(vec![0, 1], src);
    assert!(!try_append_same_type(&mut ldst, &lsrc));
    assert_eq!(ldst.len(), 1);
    let ColumnData::List { offsets, values } = &ldst.data else {
        panic!("expected List");
    };
    assert_eq!(offsets, &[0, 2]);
    let ColumnData::Struct { fields, .. } = &values.data else {
        panic!("expected inner Struct");
    };
    assert_eq!(fields[0].1.len(), 2);
}

#[test]
fn null_merge_and_variant_promotion_preserve_struct_list_and_nested_variant_meta() {
    let struct_ty = LogicalType::Struct(Arc::from([
        (Box::from("x"), LogicalType::Int64),
        (Box::from("y"), LogicalType::Utf8),
    ]));
    let s_col = ColumnVector::new(
        struct_ty.clone(),
        ColumnData::Struct {
            fields: vec![
                (Box::from("x"), i64_col(vec![10, 20])),
                (
                    Box::from("y"),
                    ColumnVector::new(
                        LogicalType::Utf8,
                        ColumnData::StringView {
                            views: vec![
                                StringView::new_inline(b"hi"),
                                StringView::new_inline(b"yo"),
                            ],
                            buffers: BufferBackingList::Empty,
                        },
                    ),
                ),
            ],
            len: 2,
        },
    );
    let null_col = const_col(LogicalType::Null, ScalarValue::Null, 2);

    // Null + Struct and Struct + Null both preserve typed Struct columns.
    let ns = merge_and_promote(&null_col, &s_col, NumericDriftMode::Sql3vl);
    assert_eq!(ns.logical_type, struct_ty);
    assert!(ns.is_null(0) && ns.is_null(1) && ns.is_valid(2) && ns.is_valid(3));
    assert_eq!(
        ns.slice_row_typed_scalar(2),
        s_col.slice_row_typed_scalar(0)
    );
    let sn = merge_and_promote(&s_col, &null_col, NumericDriftMode::Sql3vl);
    assert_eq!(sn.logical_type, struct_ty);
    assert!(sn.is_valid(0) && sn.is_valid(1) && sn.is_null(2) && sn.is_null(3));
    assert_eq!(
        sn.slice_row_typed_scalar(1),
        s_col.slice_row_typed_scalar(1)
    );

    // Null + List and List + Null preserve typed List columns.
    let l_col = ColumnVector::new(
        LogicalType::List(Box::new(LogicalType::Int64)),
        ColumnData::List {
            offsets: vec![0, 2, 3],
            values: Box::new(i64_col(vec![1, 2, 3])),
        },
    );
    let nl = merge_and_promote(&null_col, &l_col, NumericDriftMode::Sql3vl);
    assert_eq!(nl.logical_type, l_col.logical_type);
    assert!(nl.is_null(0) && nl.is_null(1));
    assert_eq!(
        nl.slice_row_typed_scalar(2),
        ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Int64(2)])
    );
    let ln = merge_and_promote(&l_col, &null_col, NumericDriftMode::Sql3vl);
    assert_eq!(ln.logical_type, l_col.logical_type);
    assert_eq!(
        ln.slice_row_typed_scalar(1),
        ScalarValue::List(vec![ScalarValue::Int64(3)])
    );
    assert!(ln.is_null(2) && ln.is_null(3));

    // Struct promoted to Variant encodes objects with full metadata and matches hash_col_row.
    let int_col = i64_col(vec![99]);
    let promoted_s = merge_and_promote(&s_col, &int_col, NumericDriftMode::Sql3vl);
    let ColumnData::Variant(vc_s) = &promoted_s.data else {
        panic!("expected Variant");
    };
    let VariantRef::Object(o0) = vc_s.value_ref(0).unwrap() else {
        panic!("expected Object at row 0");
    };
    assert!(matches!(o0.get(b"x"), Some(VariantRef::Int64(10))));
    assert!(matches!(o0.get(b"y"), Some(VariantRef::Str(b"hi"))));

    // Hash parity across typed Struct/List, ScalarValue::Struct/List, and promoted Variant.
    let seed = 0x517c_c1b7_2722_0a95u64;
    assert_eq!(
        hash_col_row(&s_col, 0, seed),
        hash_col_row(&promoted_s, 0, seed)
    );
    assert_eq!(
        hash_col_row(&s_col, 0, seed),
        hash_scalar(&s_col.slice_row_typed_scalar(0), seed)
    );
    let s_rev = ScalarValue::Struct(vec![
        (Box::from("y"), ScalarValue::Utf8(String::from("hi"))),
        (Box::from("x"), ScalarValue::Int64(10)),
    ]);
    assert_eq!(
        hash_scalar(&s_rev, seed),
        hash_col_row(&promoted_s, 0, seed)
    );

    // Nested List<Struct> hash parity with promoted Variant.
    let ls_col = ColumnVector::new(
        LogicalType::List(Box::new(struct_ty)),
        ColumnData::List {
            offsets: vec![0, 2],
            values: Box::new(s_col),
        },
    );
    let promoted_ls = merge_and_promote(&ls_col, &int_col, NumericDriftMode::Sql3vl);
    assert_eq!(
        hash_col_row(&ls_col, 0, seed),
        hash_col_row(&promoted_ls, 0, seed)
    );
    assert_eq!(
        hash_col_row(&ls_col, 0, seed),
        hash_scalar(&ls_col.slice_row_typed_scalar(0), seed)
    );

    // List<Variant> and Constant(List<Variant>) preserve nested object metadata.
    let (framed_a, framed_b) = (framed_kv_obj(5, b"alpha", 1), framed_kv_obj(5, b"beta", 2));
    let mut inner_vc = VariantColumn::with_capacity(2);
    let mut b0 = BufferBackingList::Empty;
    for (row, framed) in [&framed_a, &framed_b].into_iter().enumerate() {
        let (m, r) = decode_variant_framed(framed).unwrap();
        inner_vc.metadata.push_row_meta(row, m);
        inner_vc.values.push(view_for(r, &mut b0));
    }
    inner_vc.buffers = b0;
    let list_var = ColumnVector::new(
        LogicalType::List(Box::new(LogicalType::Variant)),
        ColumnData::List {
            offsets: vec![0, 2],
            values: Box::new(ColumnVector::new(
                LogicalType::Variant,
                ColumnData::Variant(Box::new(inner_vc)),
            )),
        },
    );
    let prom_lv = merge_and_promote(&list_var, &int_col, NumericDriftMode::Sql3vl);
    let ColumnData::Variant(vc_lv) = &prom_lv.data else {
        panic!("expected Variant");
    };
    let VariantRef::Array(arr) = vc_lv.value_ref(0).unwrap() else {
        panic!("expected Array");
    };
    assert!(matches!(
        arr.get(0),
        Some(VariantRef::Object(e0)) if matches!(e0.get(b"alpha"), Some(VariantRef::Int64(1)))
    ));
    assert!(matches!(
        arr.get(1),
        Some(VariantRef::Object(e1)) if matches!(e1.get(b"beta"), Some(VariantRef::Int64(2)))
    ));

    let const_lv = const_col(
        LogicalType::List(Box::new(LogicalType::Variant)),
        ScalarValue::List(vec![
            ScalarValue::Variant(framed_a),
            ScalarValue::Variant(framed_b),
        ]),
        2,
    );
    let prom_clv = merge_and_promote(&const_lv, &int_col, NumericDriftMode::Sql3vl);
    let ColumnData::Variant(vc_clv) = &prom_clv.data else {
        panic!("expected Variant");
    };
    assert!(matches!(
        vc_clv.value_ref(1),
        Some(VariantRef::Array(carr))
            if matches!(carr.get(1), Some(VariantRef::Object(ce1)) if matches!(ce1.get(b"beta"), Some(VariantRef::Int64(2))))
    ));
}

#[test]
fn dict_outer_null_stays_null_and_empty_dict_null_merge_is_safe() {
    // Inner dict entry 0 is Absent; outer row 0 is explicit Null with dummy key 0.
    let mut inner = i64_col(vec![0, 42]);
    inner.set_absent(0);
    let mut bm = ValidityBitmap::all_valid(3);
    bm.set_null(0);
    let dict = ColumnVector::with_validity_and_absent(
        LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(LogicalType::Int64),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U16(vec![0, 0, 1]),
            values: Arc::new(inner),
        },
        Some(bm),
        None,
    );
    assert!(dict.is_null(0) && !dict.is_absent(0));
    assert!(dict.is_absent(1) && !dict.is_null(1));
    assert!(dict.is_valid(2));

    // Merging non-empty Null batch with 0-row empty Dictionary must not emit OOB key 0.
    let empty_dict = dict_u16_col(LogicalType::Int64, Vec::new(), i64_col(Vec::new()));
    let nulls = const_col(LogicalType::Null, ScalarValue::Null, 2);
    let merged = merge_and_promote(&nulls, &empty_dict, NumericDriftMode::Sql3vl);
    assert_eq!(merged.len(), 2);
    assert!(merged.is_null(0) && merged.is_null(1));
    assert_eq!(merged.slice_row_typed_scalar(0), ScalarValue::Null);
}

#[test]
fn subtree_encoder_wide_dedup_and_dead_subtree_skip() {
    let mut enc = VariantSubtreeEncoder::with_seed(99);
    for keep_first in [false, true] {
        enc.reset(keep_first);
        assert!(enc.open_container(true));
        for i in 0..32u32 {
            let k = alloc::format!("k{i:02}");
            enc.push_key(k.as_bytes());
            if i == 5 {
                assert!(enc.open_container(false));
                for j in 0..20i64 {
                    enc.push_i64(j);
                }
                assert!(!enc.close_container());
            } else {
                enc.push_i64(i64::from(i));
            }
        }
        enc.push_key(b"k05");
        enc.push_i64(777);
        assert!(enc.close_container());

        let (mut meta, mut val) = (Vec::new(), Vec::new());
        assert!(enc.finish_into(&mut meta, &mut val));
        let VariantRef::Object(obj) = VariantRef::decode(&meta, &val).unwrap() else {
            panic!("expected Object");
        };
        assert_eq!(obj.len(), 32);
        if keep_first {
            assert!(matches!(obj.get(b"k05"), Some(VariantRef::Array(a)) if a.len() == 20));
        } else {
            assert!(matches!(obj.get(b"k05"), Some(VariantRef::Int16(777))));
            assert!(enc.val_slab.len() <= val.len() + 4);
        }
    }
}
