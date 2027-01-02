//! Conformance, property, columnar, and lossless 3-way CST merge tests for `stury::ops::diff`.

use std::error::Error;

use crate::common::columnar::{col_bool, col_f64, col_i32, col_i64, col_u64, col_utf8};
use stury::formats::json;
use stury::model::columnar::{
    ColumnData, ColumnVector, LogicalType, NumericDriftMode, OwnedBatch, ScalarValue,
    ValidityBitmap, VectorBatch, merge_and_promote,
};
use stury::ops::diff::{
    ColumnarDiffOptions, ColumnarDiffResult, ConflictKind, ConflictStrategy, DiffError, DiffOp,
    DiffOptions, DiffValue, MergeError, MergeOptions, MergeResult, PatchError, PatchOptions,
    apply_patch_cst, apply_patch_scalar,
    apply_patch_to_session as apply_patch_to_session_with_options,
    apply_patch_value as apply_patch_value_with_options, diff_batches as diff_batches_with_options,
    diff_tapes, diff_to_json_patch, diff_values, merge_cst, merge_values, parse_json_patch,
};
use stury::ops::edit::{EditOptions, EditSession, FormatId};

fn apply_patch_value(base: &DiffValue, ops: &[DiffOp]) -> Result<DiffValue, PatchError> {
    apply_patch_value_with_options(base, ops, &PatchOptions::default())
}
fn apply_patch_to_session(session: &mut EditSession, ops: &[DiffOp]) -> Result<(), PatchError> {
    apply_patch_to_session_with_options(session, ops, &PatchOptions::default())
}
fn diff_batches(
    left: &[OwnedBatch],
    right: &[OwnedBatch],
    key_cols: &[usize],
) -> Result<ColumnarDiffResult, DiffError> {
    diff_batches_with_options(left, right, key_cols, &ColumnarDiffOptions::default())
}
fn diff_scalars(
    a: &ScalarValue,
    b: &ScalarValue,
    opts: &DiffOptions<'_>,
) -> Result<Vec<DiffOp>, DiffError> {
    let lhs = DiffValue::try_from_scalar(a, opts.max_depth)?;
    let rhs = DiffValue::try_from_scalar(b, opts.max_depth)?;
    diff_values(&lhs, &rhs, opts)
}

// ============================================================================
// Deterministic PRNG & random tree generator for round-trip property tests
// ============================================================================

struct Rng64(u64);

impl Rng64 {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn range(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound
    }
}

fn gen_value(rng: &mut Rng64, depth: usize, allow_nan: bool) -> DiffValue {
    let kind = if depth >= 3 {
        rng.range(6)
    } else {
        rng.range(8)
    };
    match kind {
        0 => DiffValue::Null,
        1 => DiffValue::Bool(rng.range(2) == 1),
        2 => DiffValue::Int((rng.range(41) as i64) - 20),
        3 => {
            if allow_nan && rng.range(8) == 0 {
                DiffValue::Float(f64::NAN)
            } else {
                let choices = [-0.0, 0.0, 1.5, -2.25, 3.75, 10.0];
                DiffValue::Float(choices[rng.range(choices.len())])
            }
        }
        4 | 5 => {
            let pool = ["alpha", "beta", "gamma", "a/b", "x~y", "", "héllo", "0"];
            DiffValue::String(pool[rng.range(pool.len())].to_owned())
        }
        6 => {
            let len = rng.range(6);
            let mut items = Vec::with_capacity(len);
            for _ in 0..len {
                items.push(gen_value(rng, depth + 1, allow_nan));
            }
            DiffValue::Array(items)
        }
        _ => {
            let keys = ["a", "b", "c", "d", "k/1", "t~0", "nested", "0"];
            let count = rng.range(5);
            let mut entries = Vec::with_capacity(count);
            for _ in 0..count {
                let k = keys[rng.range(keys.len())];
                if entries.iter().any(|(ek, _)| ek == k) {
                    continue;
                }
                entries.push((k.to_owned(), gen_value(rng, depth + 1, allow_nan)));
            }
            DiffValue::Object(entries)
        }
    }
}

fn parse_cst_value(bytes: &[u8], format: FormatId) -> DiffValue {
    let sess = EditSession::parse(bytes, format).expect("valid merged/patched document");
    let (tape, _, _) = sess.project_tape().expect("project tape");
    DiffValue::from_tape(&tape, 0)
}

fn op_add(path: &str, value: DiffValue) -> DiffOp {
    DiffOp::Add {
        path: path.into(),
        value,
    }
}

fn op_rm(path: &str) -> DiffOp {
    DiffOp::Remove { path: path.into() }
}

fn op_rep(path: &str, value: DiffValue) -> DiffOp {
    DiffOp::Replace {
        path: path.into(),
        old_value: None,
        value,
    }
}

fn op_mv(from: &str, path: &str) -> DiffOp {
    DiffOp::Move {
        from: from.into(),
        path: path.into(),
    }
}

fn op_cp(from: &str, path: &str) -> DiffOp {
    DiffOp::Copy {
        from: from.into(),
        path: path.into(),
    }
}

fn op_test(path: &str, value: DiffValue) -> DiffOp {
    DiffOp::Test {
        path: path.into(),
        value,
    }
}

fn patch_cst_str(src: &[u8], fmt: FormatId, ops: &[DiffOp]) -> String {
    let res = apply_patch_cst(src, fmt, ops, EditOptions::default()).expect("apply_patch_cst");
    String::from_utf8(res.bytes).expect("utf8 patch output")
}

fn patch_cst_err(src: &[u8], fmt: FormatId, ops: &[DiffOp]) -> PatchError {
    apply_patch_cst(src, fmt, ops, EditOptions::default()).unwrap_err()
}

fn merge_cst_with(
    base: &[u8],
    ours: &[u8],
    theirs: &[u8],
    fmt: FormatId,
    opts: &MergeOptions<'_>,
) -> Vec<u8> {
    match merge_cst(base, ours, theirs, fmt, opts).expect("merge_cst") {
        MergeResult::Clean(bytes) => bytes,
        other => panic!("expected MergeResult::Clean for {fmt:?}, got {other:?}"),
    }
}

fn merge_cst_clean(base: &[u8], ours: &[u8], theirs: &[u8], fmt: FormatId) -> String {
    let bytes = merge_cst_with(base, ours, theirs, fmt, &MergeOptions::default());
    String::from_utf8(bytes).expect("utf8 merge output")
}

// ============================================================================
// 1. Round-Trip Property Tests & Semantic/Cross-Format Diff
// ============================================================================

#[test]
fn round_trip_property_nested_values_and_rfc6902_json() {
    let mut rng = Rng64(0x9e37_79b9_7f4a_7c15);

    for case in 0..220 {
        let allow_nan = case % 5 == 0;
        let base = gen_value(&mut rng, 0, allow_nan);
        let target = gen_value(&mut rng, 0, allow_nan);

        for detect_moves in [true, false] {
            let opts = DiffOptions {
                detect_moves,
                ..DiffOptions::default()
            };
            let ops = diff_values(&base, &target, &opts).expect("diff_values");
            let patched = apply_patch_value(&base, &ops).expect("apply_patch_value");
            assert!(
                patched.semantically_eq(&target),
                "round-trip mismatch (case={case}, moves={detect_moves}):\nbase={base:?}\ntarget={target:?}\nops={ops:?}\npatched={patched:?}"
            );

            // Also verify ScalarValue round-trip.
            let base_sc = base.to_scalar();
            let target_sc = target.to_scalar();
            let ops_sc = diff_scalars(&base_sc, &target_sc, &opts).expect("diff_scalars");
            let patched_sc = apply_patch_scalar(&base_sc, &ops_sc).expect("apply_patch_scalar");
            assert!(
                DiffValue::from_scalar(&patched_sc).semantically_eq(&target),
                "ScalarValue round-trip mismatch at case={case}"
            );

            // Verify RFC 6902 JSON Patch serialization -> parse -> apply when finite.
            if !allow_nan {
                let json_patch = diff_to_json_patch(&ops).expect("serialize RFC 6902");
                let reparsed = parse_json_patch(json_patch.as_bytes()).expect("parse RFC 6902");
                let patched2 = apply_patch_value(&base, &reparsed).expect("apply reparsed patch");
                assert!(
                    patched2.semantically_eq(&target),
                    "RFC 6902 JSON round-trip mismatch at case={case}: {json_patch}"
                );
            }
        }
    }
}

#[test]
fn diff_special_values_null_nan_signed_zero_and_cross_numeric() {
    let opts = DiffOptions::default();

    // NaN == NaN -> empty diff.
    let nan = DiffValue::Float(f64::NAN);
    assert!(diff_values(&nan, &nan, &opts).unwrap().is_empty());

    // 1.0 -> NaN -> 1.0 round-trip.
    let one_f = DiffValue::Float(1.0);
    let to_nan = diff_values(&one_f, &nan, &opts).unwrap();
    assert_eq!(to_nan.len(), 1);
    assert!(
        apply_patch_value(&one_f, &to_nan)
            .unwrap()
            .semantically_eq(&nan)
    );

    let from_nan = diff_values(&nan, &one_f, &opts).unwrap();
    assert!(
        apply_patch_value(&nan, &from_nan)
            .unwrap()
            .semantically_eq(&one_f)
    );

    // -0.0 == +0.0 == Int(0) == UInt(0).
    let neg_zero = DiffValue::Float(-0.0);
    let pos_zero = DiffValue::Float(0.0);
    let int_zero = DiffValue::Int(0);
    let uint_zero = DiffValue::UInt(0);
    assert!(diff_values(&neg_zero, &pos_zero, &opts).unwrap().is_empty());
    assert!(diff_values(&neg_zero, &int_zero, &opts).unwrap().is_empty());
    assert!(
        diff_values(&int_zero, &uint_zero, &opts)
            .unwrap()
            .is_empty()
    );

    // Null -> object -> null.
    let obj = DiffValue::Object(vec![("k".into(), DiffValue::Null)]);
    let ops = diff_values(&DiffValue::Null, &obj, &opts).unwrap();
    assert!(
        apply_patch_value(&DiffValue::Null, &ops)
            .unwrap()
            .semantically_eq(&obj)
    );
    let ops_back = diff_values(&obj, &DiffValue::Null, &opts).unwrap();
    assert!(
        apply_patch_value(&obj, &ops_back)
            .unwrap()
            .semantically_eq(&DiffValue::Null)
    );

    // Strict JSON Patch refuses NaN serialization.
    assert!(matches!(
        diff_to_json_patch(&to_nan),
        Err(DiffError::UnspellableValue(_))
    ));
}

#[test]
fn diff_primary_key_object_array_matching_avoids_index_drift() {
    let make_row = |id: i64, name: &str, price: i64| {
        DiffValue::Object(vec![
            ("id".into(), DiffValue::Int(id)),
            ("name".into(), DiffValue::String(name.into())),
            ("price".into(), DiffValue::Int(price)),
        ])
    };
    let base = DiffValue::Object(vec![(
        "items".into(),
        DiffValue::Array(vec![
            make_row(1, "apple", 100),
            make_row(2, "banana", 200),
            make_row(3, "cherry", 300),
            make_row(4, "date", 400),
        ]),
    )]);
    // Delete id=2, reorder id=4 to front and change its price, edit id=1's price, add id=5.
    let target = DiffValue::Object(vec![(
        "items".into(),
        DiffValue::Array(vec![
            make_row(4, "date", 450),
            make_row(1, "apple", 110),
            make_row(3, "cherry", 300),
            make_row(5, "elderberry", 500),
        ]),
    )]);

    let opts = DiffOptions {
        array_key: Some("id"),
        detect_moves: true,
        ..DiffOptions::default()
    };
    let ops = diff_values(&base, &target, &opts).expect("keyed array diff");

    // Must emit targeted field-level replaces and move rather than replacing whole objects!
    assert!(
        ops.iter().any(|op| matches!(op, DiffOp::Move { .. })),
        "expected Move op for reordered keyed row, got: {ops:?}"
    );
    assert!(
        ops.iter()
            .any(|op| matches!(op, DiffOp::Replace { path, .. } if path.ends_with("/price"))),
        "expected field-level /price Replace, got: {ops:?}"
    );

    let patched = apply_patch_value(&base, &ops).expect("apply keyed patch");
    assert!(patched.semantically_eq(&target));
}

#[test]
fn diff_large_dense_array_patience_histogram_subquadratic() {
    // 600 elements with dense edits + reorders exceeding max_myers_edits (forces Patience/Histogram).
    let base_items: Vec<DiffValue> = (0..600).map(DiffValue::Int).collect();
    let mut target_items: Vec<DiffValue> = (0..600)
        .filter(|i| i % 5 != 0) // remove 120 items
        .map(|i| {
            if i % 7 == 0 {
                DiffValue::Int(i + 10_000) // modify ~85 items
            } else {
                DiffValue::Int(i)
            }
        })
        .collect();
    // Insert 80 new elements in the middle and reverse a slice.
    for k in 0..80 {
        target_items.insert(100 + k, DiffValue::Int(50_000 + k as i64));
    }
    target_items[250..310].reverse();

    let base = DiffValue::Array(base_items);
    let target = DiffValue::Array(target_items);
    let opts = DiffOptions {
        max_myers_edits: 32,
        detect_moves: true,
        ..DiffOptions::default()
    };
    let ops = diff_values(&base, &target, &opts).expect("large dense diff");
    let patched = apply_patch_value(&base, &ops).expect("apply large dense patch");
    assert!(patched.semantically_eq(&target));
}

#[test]
fn diff_cross_container_move_detection() {
    let payload = DiffValue::Object(vec![
        ("host".into(), DiffValue::String("db.internal".into())),
        ("port".into(), DiffValue::Int(5432)),
    ]);
    let base = DiffValue::Object(vec![
        ("old_db".into(), payload.clone()),
        ("keep".into(), DiffValue::Bool(true)),
    ]);
    let target = DiffValue::Object(vec![
        ("keep".into(), DiffValue::Bool(true)),
        ("primary_db".into(), payload),
    ]);

    let ops = diff_values(&base, &target, &DiffOptions::default()).unwrap();
    assert_eq!(ops, vec![op_mv("/old_db", "/primary_db")]);
    let patched = apply_patch_value(&base, &ops).unwrap();
    assert!(patched.semantically_eq(&target));
}

#[test]
fn diff_cross_format_json_and_yaml_tapes() {
    let json_bytes = br#"{"service":"api","port":8080,"tags":["v1","prod"],"debug":false}"#;
    let yaml_bytes =
        b"# service config\nservice: api\nport: 9090\ntags:\n  - v1\n  - staging\nretries: 3\n";

    let json_tape = json::build(json_bytes, stury::formats::json::ParseOptions::default())
        .expect("build json tape");
    let yaml_sess = EditSession::parse(yaml_bytes, FormatId::Yaml).expect("parse yaml cst");
    let (yaml_tape, _, _) = yaml_sess.project_tape().expect("project yaml tape");

    let ops = diff_tapes(&json_tape, &yaml_tape, &DiffOptions::default()).expect("cross diff");
    let json_val = DiffValue::from_tape(&json_tape, 0);
    let yaml_val = DiffValue::from_tape(&yaml_tape, 0);
    let patched = apply_patch_value(&json_val, &ops).expect("apply cross-format patch");
    assert!(patched.semantically_eq(&yaml_val));

    // Also lower the cross-format diff directly onto the JSON CST!
    let res = patch_cst_str(json_bytes, FormatId::Json, &ops);
    assert!(parse_cst_value(res.as_bytes(), FormatId::Json).semantically_eq(&yaml_val));
}

// ============================================================================
// 2. Atomic Semantic & Lossless CST Patch Application
// ============================================================================

#[test]
fn patch_application_is_atomic_and_handles_copy_test_and_errors() {
    let base = ScalarValue::Struct(vec![
        ("a".into(), ScalarValue::Int64(1)),
        (
            "b".into(),
            ScalarValue::List(vec![ScalarValue::Int64(10), ScalarValue::Int64(20)]),
        ),
    ]);

    // Valid copy + test + replace.
    let ok_ops = vec![
        op_test("/a", DiffValue::Int(1)),
        op_cp("/b/1", "/copied"),
        op_add("/b/-", DiffValue::Int(30)),
    ];
    let patched = apply_patch_scalar(&base, &ok_ops).expect("apply ok_ops");
    let expected = DiffValue::Object(vec![
        ("a".into(), DiffValue::Int(1)),
        (
            "b".into(),
            DiffValue::Array(vec![
                DiffValue::Int(10),
                DiffValue::Int(20),
                DiffValue::Int(30),
            ]),
        ),
        ("copied".into(), DiffValue::Int(20)),
    ]);
    assert!(DiffValue::from_scalar(&patched).semantically_eq(&expected));

    // Failing test rolls back CST session completely.
    let src = b"{\n  // keep comment\n  \"a\": 1,\n  \"b\": 2\n}\n";
    let mut sess = EditSession::parse(src, FormatId::Jsonc).unwrap();
    let bad_ops = vec![
        op_rep("/a", DiffValue::Int(999)),
        op_test("/b", DiffValue::Int(42)), // fails!
    ];
    let err = apply_patch_to_session(&mut sess, &bad_ops).unwrap_err();
    assert!(matches!(err, PatchError::TestFailed { .. }));
    let committed = sess.commit(EditOptions::default()).unwrap();
    assert_eq!(
        committed.bytes, src,
        "failed batch must leave CST session untouched"
    );

    // Reject move into own descendant and leading-zero index.
    let desc_err =
        apply_patch_value(&DiffValue::from_scalar(&base), &[op_mv("/b", "/b/0")]).unwrap_err();
    assert!(matches!(desc_err, PatchError::InvalidTarget { .. }));

    let zero_err =
        apply_patch_value(&DiffValue::from_scalar(&base), &[op_rm("/b/01")]).unwrap_err();
    assert!(matches!(zero_err, PatchError::IndexOutOfBounds { .. }));
}

#[test]
fn lossless_cst_patch_preserves_comments_in_jsonc_yaml_and_xml() {
    // JSONC
    let jsonc = br#"{
  // database settings
  "host": "localhost", // keep inline
  "port": 5432
}
"#;
    let ops = vec![
        op_rep("/port", DiffValue::Int(5433)),
        op_add("/ssl", DiffValue::Bool(true)),
    ];
    let text = patch_cst_str(jsonc, FormatId::Jsonc, &ops);
    for needle in [
        "// database settings",
        "// keep inline",
        "5433",
        "\"ssl\": true",
    ] {
        assert!(text.contains(needle), "missing {needle}: {text}");
    }

    // YAML
    let yaml = b"# top banner\n\nhost: localhost # inline note\nport: 5432\n";
    let ytext = patch_cst_str(yaml, FormatId::Yaml, &ops);
    for needle in ["# top banner", "# inline note", "5433", "ssl: true"] {
        assert!(ytext.contains(needle), "missing {needle}: {ytext}");
    }

    // XML
    let xml = b"<?xml version=\"1.0\"?>\n<config>\n  <!-- network -->\n  <host env=\"dev\">localhost</host>\n  <port>5432</port>\n</config>\n";
    let xops = vec![
        op_rep("/config/port", DiffValue::String("5433".into())),
        op_rep("/config/host/@env", DiffValue::String("prod".into())),
    ];
    let xtext = patch_cst_str(xml, FormatId::Xml, &xops);
    for needle in ["<!-- network -->", "env=\"prod\"", "<port>5433</port>"] {
        assert!(xtext.contains(needle), "missing {needle}: {xtext}");
    }
}

// ============================================================================
// 3. Columnar OwnedBatch Primary-Key Diff (10,000 rows)
// ============================================================================

fn build_test_batch(rows: &[(i64, &str, f64, Option<bool>)]) -> OwnedBatch {
    let ids: Vec<i64> = rows.iter().map(|r| r.0).collect();
    let names: Vec<&str> = rows.iter().map(|r| r.1).collect();
    let scores: Vec<f64> = rows.iter().map(|r| r.2).collect();
    let mut flags = Vec::with_capacity(rows.len());
    let mut bm = ValidityBitmap::all_valid(rows.len());
    for (i, &(_, _, _, flag)) in rows.iter().enumerate() {
        match flag {
            Some(b) => flags.push(u8::from(b)),
            None => {
                flags.push(0);
                bm.set_null(i);
            }
        }
    }
    let flag_col = ColumnVector::with_validity(
        LogicalType::Bool,
        ColumnData::FlatBool(flags),
        (!bm.all_are_valid()).then_some(bm),
    );
    VectorBatch::dense(
        vec![col_i64(ids), col_utf8(&names), col_f64(scores), flag_col],
        rows.len(),
        0,
    )
}

#[test]
fn columnar_diff_10k_rows_multi_batch_added_removed_modified_unchanged() {
    const N: usize = 10_000;
    const CHUNK: usize = 2_000;

    let mut left_names = Vec::with_capacity(N);
    let mut right_names = Vec::with_capacity(N);
    for i in 0..N {
        left_names.push(format!("user_payload_long_string_{i:05}"));
        right_names.push(if i % 100 == 1 {
            format!("user_payload_UPDATED_{i:05}")
        } else {
            format!("user_payload_long_string_{i:05}")
        });
    }

    let mut left_rows = Vec::with_capacity(N);
    for (i, name) in left_names.iter().enumerate() {
        let score = if i % 500 == 0 {
            f64::NAN
        } else if i == 42 {
            -0.0
        } else {
            (i as f64) * 0.5
        };
        let flag = if i % 10 == 0 { None } else { Some(i % 2 == 0) };
        left_rows.push((i as i64, name.as_str(), score, flag));
    }

    // Build right: remove rows 0..200, keep 200..N (with modifications), add 300 new rows.
    let added_names: Vec<String> = (N..N + 300)
        .map(|i| format!("brand_new_user_{i}"))
        .collect();
    let mut right_rows = Vec::with_capacity(N - 200 + 300);
    let mut expected_modified = 0usize;
    let mut expected_unchanged = 0usize;
    for (i, name) in right_names.iter().enumerate().skip(200) {
        let mut score = if i % 500 == 0 {
            f64::NAN
        } else if i == 42 {
            0.0
        } else {
            (i as f64) * 0.5
        };
        let mut flag = if i % 10 == 0 { None } else { Some(i % 2 == 0) };
        let name_changed = i % 100 == 1;
        let score_changed = i % 250 == 7;
        let flag_changed = i % 500 == 13;
        if score_changed {
            score += 99.0;
        }
        if flag_changed {
            flag = Some(true);
        }
        if name_changed || score_changed || flag_changed {
            expected_modified += 1;
        } else {
            expected_unchanged += 1;
        }
        right_rows.push((i as i64, name.as_str(), score, flag));
    }
    for (off, name) in added_names.iter().enumerate() {
        right_rows.push(((N + off) as i64, name.as_str(), 1.0, Some(true)));
    }

    let left_batches: Vec<OwnedBatch> = left_rows.chunks(CHUNK).map(build_test_batch).collect();
    let right_batches: Vec<OwnedBatch> = right_rows.chunks(CHUNK).map(build_test_batch).collect();

    let res = diff_batches(&left_batches, &right_batches, &[0]).expect("diff 10k batches");
    assert_eq!(res.removed.len(), 200);
    assert_eq!(res.removed[0], 0);
    assert_eq!(*res.removed.last().unwrap(), 199);
    assert_eq!(res.added.len(), 300);
    assert_eq!(res.added[0], N - 200);
    assert_eq!(res.modified.len(), expected_modified);
    assert_eq!(res.unchanged, expected_unchanged);

    // Spot-check exact changed columns on a modified row (i = 201 -> name changed -> col 1).
    let m201 = res
        .modified
        .iter()
        .find(|m| m.left_row == 201)
        .expect("row 201 modified");
    assert_eq!(m201.right_row, 1);
    assert_eq!(m201.changed_columns, vec![1]);

    // Spot-check duplicate-key rejection option & selection-vector support.
    let dup_batch = build_test_batch(&[(1, "a", 1.0, Some(true)), (1, "b", 2.0, Some(false))]);
    let dup_err = diff_batches_with_options(
        std::slice::from_ref(&dup_batch),
        std::slice::from_ref(&dup_batch),
        &[0],
        &ColumnarDiffOptions {
            reject_duplicate_keys: true,
            seed: 0,
        },
    )
    .unwrap_err();
    assert_eq!(dup_err, DiffError::DuplicateKey { row: 1 });

    // Selection vector filtering: keep only active rows.
    let mut sel_left = build_test_batch(&[
        (10, "x", 1.0, Some(true)),
        (20, "y", 2.0, Some(false)),
        (30, "z", 3.0, Some(true)),
    ]);
    sel_left.apply_selection(vec![0, 2]);
    let sel_right = build_test_batch(&[(10, "x", 1.0, Some(true)), (30, "z_mod", 3.0, Some(true))]);
    let sel_res = diff_batches(&[sel_left], &[sel_right], &[0]).unwrap();
    assert!(sel_res.added.is_empty());
    assert!(sel_res.removed.is_empty());
    assert_eq!(sel_res.unchanged, 1);
    assert_eq!(sel_res.modified.len(), 1);
    assert_eq!(sel_res.modified[0].left_row, 1);
    assert_eq!(sel_res.modified[0].changed_columns, vec![1]);
}

// ============================================================================
// 4. Guarded Semistructured 3-Way Lossless CST Merge (JSONC, YAML, XML)
// ============================================================================

#[test]
fn merge_jsonc_commutative_preserves_comments_and_auto_resolves_identical() {
    let base = br#"{
  // Application settings
  "name": "stury",
  "port": 8080, // default port
  "debug": false
}
"#;
    let ours = br#"{
  // Application settings
  "name": "stury-pro", // updated by ours
  "port": 8080, // default port
  "debug": true,
  "ours_only": 1
}
"#;
    let theirs = br#"{
  // Application settings
  "name": "stury",
  "port": 9090,
  "debug": true,
  "theirs_only": 2
}
"#;

    let text = merge_cst_clean(base, ours, theirs, FormatId::Jsonc);
    for needle in [
        "// Application settings",
        "// updated by ours",
        "// default port",
    ] {
        assert!(text.contains(needle), "missing {needle}: {text}");
    }

    let val = parse_cst_value(text.as_bytes(), FormatId::Jsonc);
    let expected = DiffValue::Object(vec![
        ("name".into(), DiffValue::String("stury-pro".into())),
        ("port".into(), DiffValue::Int(9090)),
        ("debug".into(), DiffValue::Bool(true)), // identical concurrent edit auto-resolved!
        ("ours_only".into(), DiffValue::Int(1)),
        ("theirs_only".into(), DiffValue::Int(2)),
    ]);
    assert!(
        val.semantically_eq(&expected),
        "merged value mismatch: {val:?}"
    );
}

#[test]
fn merge_jsonc_conflicts_strategies_and_git_markers() {
    let base = br#"{
  // keep me
  "host": "localhost",
  "port": 8080,
  "mode": "dev",
  "list": [1, 2, 3],
  "shape": {"a": 1}
}
"#;
    let ours = br#"{
  // keep me
  "host": "ours.local",
  "port": 8081,
  "mode": "dev",
  "list": [1, 2, 3, 4],
  "shape": "flattened"
}
"#;
    let theirs = br#"{
  // keep me
  "host": "theirs.local",
  "port": 8080,
  "mode": "prod",
  "list": [1, 9, 3],
  "shape": {"a": 2}
}
"#;

    // 1. Default Fail strategy reports exact conflict paths, kinds, and values.
    let run_merge = |strategy: ConflictStrategy| {
        merge_cst(
            base,
            ours,
            theirs,
            FormatId::Jsonc,
            &MergeOptions {
                strategy,
                ..MergeOptions::default()
            },
        )
        .unwrap()
    };
    let MergeResult::Conflicts { output, conflicts } = run_merge(ConflictStrategy::Fail) else {
        panic!("expected conflicts");
    };
    assert_eq!(conflicts.len(), 3, "expected 3 conflicts: {conflicts:?}");
    let c_host = conflicts.iter().find(|c| c.path == "/host").unwrap();
    assert_eq!(c_host.kind, ConflictKind::ModifyModify);
    assert_eq!(
        (&c_host.base, &c_host.ours, &c_host.theirs),
        (
            &Some(DiffValue::String("localhost".into())),
            &Some(DiffValue::String("ours.local".into())),
            &Some(DiffValue::String("theirs.local".into())),
        )
    );
    assert_eq!(
        conflicts.iter().find(|c| c.path == "/list").unwrap().kind,
        ConflictKind::ArrayConcurrentEdit
    );
    assert_eq!(
        conflicts.iter().find(|c| c.path == "/shape").unwrap().kind,
        ConflictKind::TypeChange
    );

    // Non-conflicting edit (/mode -> "prod") IS applied to output while preserving comment!
    let out_str = core::str::from_utf8(&output).unwrap();
    assert!(out_str.contains("// keep me") && out_str.contains("\"prod\""));

    // 2-3. Strategy::Ours & Strategy::Theirs resolve cleanly.
    for (strat, exp_host, extra_k, extra_v) in [
        (
            ConflictStrategy::Ours,
            "ours.local",
            "mode",
            DiffValue::String("prod".into()),
        ),
        (
            ConflictStrategy::Theirs,
            "theirs.local",
            "port",
            DiffValue::Int(8081),
        ),
    ] {
        let MergeResult::Clean(bytes) = run_merge(strat) else {
            panic!("expected clean with {strat:?}");
        };
        let val = parse_cst_value(&bytes, FormatId::Jsonc);
        assert_eq!(
            val.get_field("host"),
            Some(&DiffValue::String(exp_host.into()))
        );
        assert_eq!(val.get_field(extra_k), Some(&extra_v));
    }

    // 4. Strategy::Markers renders git-style conflict markers.
    let MergeResult::Conflicts {
        output: marked,
        conflicts: mconflicts,
    } = run_merge(ConflictStrategy::Markers)
    else {
        panic!("expected Conflicts with Strategy::Markers");
    };
    assert_eq!(mconflicts.len(), 3);
    let mtext = core::str::from_utf8(&marked).unwrap();
    for marker in ["<<<<<<< ours (/host)", "=======", ">>>>>>> theirs"] {
        assert!(mtext.contains(marker), "missing {marker}: {mtext}");
    }
}

#[test]
fn merge_keyed_array_merges_concurrent_row_edits_and_preserves_comments() {
    let base = br#"{
  "users": [
    // admin user
    {"id": 1, "name": "Alice", "role": "user"},
    {"id": 2, "name": "Bob", "role": "user"},
    {"id": 3, "name": "Carol", "role": "guest"}
  ]
}
"#;
    let ours = br#"{
  "users": [
    // admin user
    {"id": 1, "name": "Alice Smith", "role": "user"},
    {"id": 2, "name": "Bob", "role": "user"},
    {"id": 3, "name": "Carol", "role": "guest"}
  ]
}
"#;
    let theirs = br#"{
  "users": [
    {"id": 1, "name": "Alice", "role": "admin"},
    {"id": 3, "name": "Carol", "role": "guest"},
    {"id": 4, "name": "Dave", "role": "ops"}
  ]
}
"#;

    let opts = MergeOptions {
        array_key: Some("id"),
        ..MergeOptions::default()
    };
    let bytes = merge_cst_with(base, ours, theirs, FormatId::Jsonc, &opts);
    let text = core::str::from_utf8(&bytes).unwrap();
    assert!(
        text.contains("// admin user"),
        "lost comment on keyed row: {text}"
    );

    let val = parse_cst_value(&bytes, FormatId::Jsonc);
    let expected = DiffValue::Object(vec![(
        "users".into(),
        DiffValue::Array(vec![
            DiffValue::Object(vec![
                ("id".into(), DiffValue::Int(1)),
                ("name".into(), DiffValue::String("Alice Smith".into())),
                ("role".into(), DiffValue::String("admin".into())),
            ]),
            DiffValue::Object(vec![
                ("id".into(), DiffValue::Int(3)),
                ("name".into(), DiffValue::String("Carol".into())),
                ("role".into(), DiffValue::String("guest".into())),
            ]),
            DiffValue::Object(vec![
                ("id".into(), DiffValue::Int(4)),
                ("name".into(), DiffValue::String("Dave".into())),
                ("role".into(), DiffValue::String("ops".into())),
            ]),
        ]),
    )]);
    assert!(
        val.semantically_eq(&expected),
        "keyed merge mismatch: {val:?}"
    );
}

#[test]
fn merge_duplicate_key_guard_refuses_json_and_yaml_duplicates() {
    // JSON duplicate key (including escaped duplicate `\u0061` == `a`).
    let base = br#"{"a": 1, "b": 2}"#;
    let ours = br#"{"a": 1, "\u0061": 3, "b": 2}"#;
    let theirs = br#"{"a": 1, "b": 4}"#;
    let err = merge_cst(
        base,
        ours,
        theirs,
        FormatId::Jsonc,
        &MergeOptions::default(),
    )
    .unwrap_err();
    assert!(
        matches!(
            err,
            MergeError::DuplicateKey {
                revision: "ours",
                ref key,
                ..
            } if key == "a"
        ),
        "expected DuplicateKey guard error, got {err:?}"
    );

    // YAML duplicate key across plain & quoted spellings.
    let ybase = b"port: 80\nhost: a\n";
    let yours = b"port: 80\nhost: b\n";
    let ytheirs = b"port: 80\n\"port\": 443\nhost: a\n";
    let yerr = merge_cst(
        ybase,
        yours,
        ytheirs,
        FormatId::Yaml,
        &MergeOptions::default(),
    )
    .unwrap_err();
    assert!(
        matches!(
            yerr,
            MergeError::DuplicateKey {
                revision: "theirs",
                ref key,
                ..
            } if key == "port"
        ),
        "expected YAML DuplicateKey guard error, got {yerr:?}"
    );
}

#[test]
fn merge_yaml_preserves_comments_and_enforces_anchor_alias_guard() {
    // 1. Commutative YAML merge preserving banner, leading, and inline comments.
    let base = b"# Service manifest\n\n# network section\nhost: localhost # local bind\nport: 8080\nworkers: 2\n";
    let ours = b"# Service manifest\n\n# network section\nhost: 0.0.0.0 # updated bind\nport: 8080\nworkers: 4\n";
    let theirs = b"# Service manifest\n\n# network section\nhost: localhost\nport: 9090\nworkers: 4\ntls: true\n";

    let text = merge_cst_clean(base, ours, theirs, FormatId::Yaml);
    for needle in ["# Service manifest", "# network section", "# updated bind"] {
        assert!(text.contains(needle), "missing {needle}: {text}");
    }
    let val = parse_cst_value(text.as_bytes(), FormatId::Yaml);
    assert_eq!(
        val.get_field("host"),
        Some(&DiffValue::String("0.0.0.0".into()))
    );
    assert_eq!(val.get_field("port"), Some(&DiffValue::Int(9090)));
    assert_eq!(val.get_field("workers"), Some(&DiffValue::Int(4)));
    assert_eq!(val.get_field("tls"), Some(&DiffValue::Bool(true)));

    // 2. YAML anchor/alias guard: mutating an anchored/aliased subtree is REFUSED!
    let anchor_base = b"defaults: &def\n  timeout: 30\nservice:\n  cfg: *def\nother: 1\n";
    let anchor_ours = b"defaults: &def\n  timeout: 30\nservice:\n  cfg: *def\nother: 2\n";
    let anchor_theirs_mut_alias =
        b"defaults: &def\n  timeout: 30\nservice:\n  cfg:\n    timeout: 60\nother: 1\n";

    let guard_err = merge_cst(
        anchor_base,
        anchor_ours,
        anchor_theirs_mut_alias,
        FormatId::Yaml,
        &MergeOptions::default(),
    )
    .unwrap_err();
    assert!(
        matches!(guard_err, MergeError::YamlAnchorGuard { .. }),
        "expected YamlAnchorGuard, got {guard_err:?}"
    );

    // 3. Unrelated sibling edit outside the anchored/aliased subtree succeeds & keeps &def/*def!
    let anchor_theirs_safe =
        b"defaults: &def\n  timeout: 30\nservice:\n  cfg: *def\nother: 1\nextra: ok\n";
    let safe_text = merge_cst_clean(anchor_base, anchor_ours, anchor_theirs_safe, FormatId::Yaml);
    for needle in ["&def", "*def", "extra: ok", "other: 2"] {
        assert!(safe_text.contains(needle), "missing {needle}: {safe_text}");
    }
}

#[test]
fn merge_xml_commutative_element_and_attr_edits_preserve_comments() {
    let base = b"<?xml version=\"1.0\"?>\n<config env=\"dev\" region=\"us\">\n  <!-- service -->\n  <host>localhost</host>\n  <port>8080</port>\n</config>\n";
    let ours = b"<?xml version=\"1.0\"?>\n<config env=\"staging\" region=\"us\">\n  <!-- service -->\n  <host>api.internal</host>\n  <port>8080</port>\n</config>\n";
    let theirs = b"<?xml version=\"1.0\"?>\n<config env=\"dev\" region=\"eu\">\n  <!-- service -->\n  <host>localhost</host>\n  <port>9090</port>\n</config>\n";

    let text = merge_cst_clean(base, ours, theirs, FormatId::Xml);
    for needle in [
        "<!-- service -->",
        "env=\"staging\"",
        "region=\"eu\"",
        "<host>api.internal</host>",
        "<port>9090</port>",
    ] {
        assert!(text.contains(needle), "missing {needle}: {text}");
    }

    // Conflicting XML element edit reports exact path & values.
    let conflict_theirs = b"<?xml version=\"1.0\"?>\n<config env=\"dev\" region=\"us\">\n  <!-- service -->\n  <host>other.internal</host>\n  <port>8080</port>\n</config>\n";
    let cres = merge_cst(
        base,
        ours,
        conflict_theirs,
        FormatId::Xml,
        &MergeOptions::default(),
    )
    .unwrap();
    let MergeResult::Conflicts { conflicts, .. } = cres else {
        panic!("expected XML conflict");
    };
    assert_eq!(conflicts.len(), 1);
    assert_eq!(conflicts[0].path, "/config/host");
    assert_eq!(conflicts[0].kind, ConflictKind::ModifyModify);
    assert_eq!(
        conflicts[0].ours,
        Some(DiffValue::String("api.internal".into()))
    );
    assert_eq!(
        conflicts[0].theirs,
        Some(DiffValue::String("other.internal".into()))
    );
}

#[test]
fn merge_safety_laws_and_error_source_chains() {
    let base = br#"{"a": 1, "b": 2}"#;
    let rev = br#"{"a": 10, "b": 2}"#;
    let opts = MergeOptions::default();

    // Identity laws: merge(B, B, R) == R, merge(B, L, B) == L, merge(B, X, X) == X.
    assert_eq!(
        merge_cst(base, base, rev, FormatId::Json, &opts).unwrap(),
        MergeResult::Clean(rev.to_vec())
    );
    assert_eq!(
        merge_cst(base, rev, base, FormatId::Json, &opts).unwrap(),
        MergeResult::Clean(rev.to_vec())
    );
    assert_eq!(
        merge_cst(base, rev, rev, FormatId::Json, &opts).unwrap(),
        MergeResult::Clean(rev.to_vec())
    );

    // Semantic merge_values Delete/Modify & Add/Add.
    let bv = DiffValue::Object(vec![("x".into(), DiffValue::Int(1))]);
    let ov = DiffValue::Object(vec![("y".into(), DiffValue::Int(10))]);
    let tv = DiffValue::Object(vec![
        ("x".into(), DiffValue::Int(2)),
        ("y".into(), DiffValue::Int(20)),
    ]);
    let (_, conflicts) = merge_values(&bv, &ov, &tv, &opts).unwrap();
    assert_eq!(conflicts.len(), 2);
    assert!(
        conflicts
            .iter()
            .any(|c| c.path == "/x" && c.kind == ConflictKind::DeleteModify)
    );
    assert!(
        conflicts
            .iter()
            .any(|c| c.path == "/y" && c.kind == ConflictKind::AddAdd)
    );

    // Error::source() delegation checks.
    let pe = PatchError::CstEdit(stury::ops::edit::EditError::NotFound);
    assert!(pe.source().is_some());
    let me = MergeError::Patch(pe);
    assert!(me.source().is_some());
    let me2 = MergeError::CstEdit(stury::ops::edit::EditError::SyntaxError);
    assert!(me2.source().is_some());
}

#[test]
fn merge_yaml_anchor_definition_and_merge_key_guards_and_cst_moves() {
    // 1. Mutating an anchored definition itself (`defaults.timeout`) triggers YamlAnchorGuard!
    let anchor_base = b"defaults: &def\n  timeout: 30\nservice:\n  cfg: *def\nother: 1\n";
    let anchor_ours = b"defaults: &def\n  timeout: 30\nservice:\n  cfg: *def\nother: 2\n";
    let anchor_theirs_mut_def = b"defaults: &def\n  timeout: 45\nservice:\n  cfg: *def\nother: 1\n";
    let err = merge_cst(
        anchor_base,
        anchor_ours,
        anchor_theirs_mut_def,
        FormatId::Yaml,
        &MergeOptions::default(),
    )
    .unwrap_err();
    assert!(
        matches!(err, MergeError::YamlAnchorGuard { .. }),
        "expected YamlAnchorGuard when mutating anchor definition, got {err:?}"
    );

    // 2. Mutating a `<<` merge-key inherited field triggers YamlAnchorGuard!
    let mk_base = b"base: &b\n  retries: 3\napp:\n  <<: *b\n  name: web\n";
    let mk_ours = b"base: &b\n  retries: 3\napp:\n  <<: *b\n  name: api\n";
    let mk_theirs = b"base: &b\n  retries: 3\napp:\n  <<: *b\n  retries: 5\n  name: web\n";
    let mk_err = merge_cst(
        mk_base,
        mk_ours,
        mk_theirs,
        FormatId::Yaml,
        &MergeOptions::default(),
    )
    .unwrap_err();
    assert!(
        matches!(mk_err, MergeError::YamlAnchorGuard { .. }),
        "expected YamlAnchorGuard for merge-key mutation, got {mk_err:?}"
    );

    // 3. Lossless CST Move (same-object rename + array item reorder) preserves comments!
    let jsonc = br#"{
  // rename me
  "old_name": 42,
  "items": [
    // first item
    "a",
    // second item
    "b",
    "c"
  ]
}
"#;
    let move_ops = vec![
        op_mv("/old_name", "/new_name"),
        op_mv("/items/0", "/items/2"),
    ];
    let text = patch_cst_str(jsonc, FormatId::Jsonc, &move_ops);
    assert!(
        text.contains("// rename me"),
        "lost comment on renamed key: {text}"
    );
    assert!(
        text.contains("// first item"),
        "lost comment on moved array item: {text}"
    );
    let val = parse_cst_value(text.as_bytes(), FormatId::Jsonc);
    assert_eq!(val.get_field("new_name"), Some(&DiffValue::Int(42)));
    assert_eq!(val.get_field("old_name"), None);
    assert_eq!(
        val.get_field("items"),
        Some(&DiffValue::Array(vec![
            DiffValue::String("b".into()),
            DiffValue::String("c".into()),
            DiffValue::String("a".into()),
        ]))
    );
}

#[test]
fn columnar_diff_composite_keys_and_edge_cases() {
    let left = build_test_batch(&[
        (1, "us", 10.0, Some(true)),
        (1, "eu", 20.0, Some(false)),
        (2, "us", 30.0, Some(true)),
    ]);
    let right = build_test_batch(&[
        (1, "us", 10.0, Some(true)),
        (1, "eu", 25.0, Some(false)),
        (2, "ap", 40.0, Some(true)),
    ]);
    let res = diff_batches(&[left], &[right], &[0, 1]).unwrap();
    assert_eq!(res.unchanged, 1);
    assert_eq!(res.removed, vec![2]);
    assert_eq!(res.added, vec![2]);
    assert_eq!(res.modified.len(), 1);
    assert_eq!(res.modified[0].left_row, 1);
    assert_eq!(res.modified[0].right_row, 1);
    assert_eq!(res.modified[0].changed_columns, vec![2]);

    // Empty batches & invalid key column.
    let empty = diff_batches(&[], &[], &[0]).unwrap();
    assert!(empty.added.is_empty() && empty.removed.is_empty() && empty.modified.is_empty());
    assert!(matches!(
        diff_batches(&[], &[], &[]),
        Err(DiffError::InvalidColumn { .. })
    ));
}

// ============================================================================
// 5. Targeted Conformance & Regression Tests
// ============================================================================

#[test]
fn diff_cross_container_move_preserves_array_index_invariants() {
    let opts = DiffOptions {
        detect_moves: true,
        ..DiffOptions::default()
    };

    // Unkeyed: add at /0 shifts /1/sub -> /2/sub before remove executes.
    let base1 = DiffValue::Array(vec![
        DiffValue::Int(10),
        DiffValue::Object(vec![("sub".into(), DiffValue::Int(99))]),
    ]);
    let target1 = DiffValue::Array(vec![
        DiffValue::Int(99),
        DiffValue::Int(10),
        DiffValue::Object(vec![]),
    ]);
    let ops1 = diff_values(&base1, &target1, &opts).unwrap();
    assert!(
        apply_patch_value(&base1, &ops1)
            .unwrap()
            .semantically_eq(&target1),
        "ops1={ops1:?}"
    );

    // Unkeyed: must not move unrelated sibling sub-field (777) when indices shift.
    let base2 = DiffValue::Array(vec![
        DiffValue::Int(10),
        DiffValue::Object(vec![("sub".into(), DiffValue::Int(99))]),
        DiffValue::Object(vec![("sub".into(), DiffValue::Int(777))]),
    ]);
    let target2 = DiffValue::Array(vec![
        DiffValue::Int(99),
        DiffValue::Int(10),
        DiffValue::Object(vec![]),
        DiffValue::Object(vec![("sub".into(), DiffValue::Int(777))]),
    ]);
    let ops2 = diff_values(&base2, &target2, &opts).unwrap();
    assert!(
        apply_patch_value(&base2, &ops2)
            .unwrap()
            .semantically_eq(&target2),
        "ops2={ops2:?}"
    );

    // Keyed array variant: adding a nested object at /0 shifts existing row 0 -> row 1.
    let keyed_opts = DiffOptions {
        array_key: Some("id"),
        detect_moves: true,
        ..DiffOptions::default()
    };
    let kbase = DiffValue::Array(vec![DiffValue::Object(vec![
        ("id".into(), DiffValue::Int(1)),
        (
            "sub".into(),
            DiffValue::Object(vec![("id".into(), DiffValue::Int(2))]),
        ),
    ])]);
    let ktarget = DiffValue::Array(vec![
        DiffValue::Object(vec![("id".into(), DiffValue::Int(2))]),
        DiffValue::Object(vec![("id".into(), DiffValue::Int(1))]),
    ]);
    let kops = diff_values(&kbase, &ktarget, &keyed_opts).unwrap();
    assert!(
        apply_patch_value(&kbase, &kops)
            .unwrap()
            .semantically_eq(&ktarget),
        "kops={kops:?}"
    );
}

#[test]
fn merge_keyed_array_index_shifts_with_theirs_and_markers() {
    let base = br#"{
  "items": [
    {"id": 1, "v": 1},
    {"id": 2, "v": 2},
    {"id": 3, "v": 3}
  ]
}
"#;
    let ours = br#"{
  "items": [
    {"id": 1, "v": 1},
    {"id": 2, "v": 200},
    {"id": 3, "v": 3}
  ]
}
"#;
    let theirs = br#"{
  "items": [
    {"id": 2, "v": 201},
    {"id": 3, "v": 3}
  ]
}
"#;
    let theirs_opts = MergeOptions {
        array_key: Some("id"),
        strategy: ConflictStrategy::Theirs,
        ..MergeOptions::default()
    };

    // 1. 3-row Strategy::Theirs must apply id=2's update to id=2, not shift onto id=3.
    let bytes = merge_cst_with(base, ours, theirs, FormatId::Json, &theirs_opts);
    let expected = DiffValue::Object(vec![(
        "items".into(),
        DiffValue::Array(vec![
            DiffValue::Object(vec![
                ("id".into(), DiffValue::Int(2)),
                ("v".into(), DiffValue::Int(201)),
            ]),
            DiffValue::Object(vec![
                ("id".into(), DiffValue::Int(3)),
                ("v".into(), DiffValue::Int(3)),
            ]),
        ]),
    )]);
    assert!(
        parse_cst_value(&bytes, FormatId::Json).semantically_eq(&expected),
        "CST merged mismatch: {}",
        core::str::from_utf8(&bytes).unwrap()
    );

    let (mv, mconflicts) = merge_values(
        &parse_cst_value(base, FormatId::Json),
        &parse_cst_value(ours, FormatId::Json),
        &parse_cst_value(theirs, FormatId::Json),
        &theirs_opts,
    )
    .unwrap();
    assert!(mconflicts.is_empty());
    assert!(mv.semantically_eq(&expected));

    // 2. 2-row variant under Strategy::Theirs must not fail with NotFound.
    let b2 = br#"{"items":[{"id":1,"v":1},{"id":2,"v":2}]}"#;
    let o2 = br#"{"items":[{"id":1,"v":1},{"id":2,"v":200}]}"#;
    let t2 = br#"{"items":[{"id":2,"v":201}]}"#;
    let b2_out = merge_cst_with(b2, o2, t2, FormatId::Json, &theirs_opts);
    assert!(
        parse_cst_value(&b2_out, FormatId::Json)
            .semantically_eq(&parse_cst_value(t2, FormatId::Json))
    );

    // 3. Multiple DeleteModify conflicts under Strategy::Theirs must remove descending cleanly.
    let b3 = br#"{"items":[{"id":1,"v":1},{"id":2,"v":2}]}"#;
    let o3 = br#"{"items":[{"id":1,"v":10},{"id":2,"v":20}]}"#;
    let t3 = br#"{"items":[]}"#;
    let b3_out = merge_cst_with(b3, o3, t3, FormatId::Json, &theirs_opts);
    assert!(
        parse_cst_value(&b3_out, FormatId::Json)
            .semantically_eq(&parse_cst_value(t3, FormatId::Json))
    );

    // 4. Strategy::Markers must frame id=2's line after id=1's clean removal, not id=3's.
    let marker_opts = MergeOptions {
        array_key: Some("id"),
        strategy: ConflictStrategy::Markers,
        ..MergeOptions::default()
    };
    let MergeResult::Conflicts { output, conflicts } =
        merge_cst(base, ours, theirs, FormatId::Json, &marker_opts).unwrap()
    else {
        panic!("expected conflicts with Strategy::Markers");
    };
    assert_eq!(conflicts.len(), 1);
    assert_eq!(conflicts[0].path, "/items/0/v");
    let mtext = core::str::from_utf8(&output).unwrap();
    let marker_pos = mtext
        .find("<<<<<<< ours (/items/0/v)")
        .expect("marker header");
    let row3_pos = mtext.find("\"id\": 3").expect("row 3 preserved");
    assert!(
        marker_pos < row3_pos,
        "marker must precede row 3, got:\n{mtext}"
    );
    assert!(mtext.contains("200") && mtext.contains("201"));

    // 5. Ours deletes id=2 while theirs modifies it under Markers: id=1 stays intact!
    let o_del = br#"{"items":[{"id":1,"v":1}]}"#;
    let t_mod = br#"{"items":[{"id":1,"v":1},{"id":2,"v":99}]}"#;
    let MergeResult::Conflicts {
        output: del_out,
        conflicts: del_c,
    } = merge_cst(b2, o_del, t_mod, FormatId::Json, &marker_opts).unwrap()
    else {
        panic!("expected DeleteModify conflict");
    };
    assert_eq!(del_c.len(), 1);
    assert_eq!(del_c[0].path, "/items/1");
    let del_text = core::str::from_utf8(&del_out).unwrap();
    assert!(
        del_text.contains(r#"{"id":1,"v":1}"#),
        "row 0 must stay untouched: {del_text}"
    );
    assert!(
        del_text.contains("<<<<<<< ours (/items/1)"),
        "unplaced marker must be appended: {del_text}"
    );
}

#[test]
fn patch_copy_amplification_enforces_node_budget() {
    let base = DiffValue::Object(vec![("a".into(), DiffValue::Int(1))]);
    let ops: Vec<DiffOp> = (0..25).map(|i| op_cp("", &format!("/c{i}"))).collect();

    assert_eq!(
        apply_patch_value(&base, &ops),
        Err(PatchError::BudgetExceeded)
    );

    let src = br#"{"a": 1}"#;
    let mut sess = EditSession::parse(src, FormatId::Json).unwrap();
    assert_eq!(
        apply_patch_to_session(&mut sess, &ops),
        Err(PatchError::BudgetExceeded)
    );
    assert_eq!(sess.commit(EditOptions::default()).unwrap().bytes, src);

    // Explicit PatchOptions budget limit.
    let small_opts = PatchOptions {
        max_nodes: 4,
        max_depth: 16,
    };
    let big_add = [op_add(
        "/arr",
        DiffValue::Array(vec![
            DiffValue::Int(1),
            DiffValue::Int(2),
            DiffValue::Int(3),
            DiffValue::Int(4),
        ]),
    )];
    assert_eq!(
        apply_patch_value_with_options(&base, &big_add, &small_opts),
        Err(PatchError::BudgetExceeded)
    );
    assert_eq!(
        apply_patch_to_session_with_options(&mut sess, &big_add, &small_opts),
        Err(PatchError::BudgetExceeded)
    );
}

#[test]
fn xml_cst_patch_and_merge_preserves_mixed_content_attrs_and_text_removals() {
    // 1. Mixed-content #text update preserves sibling elements & comments.
    let base = b"<doc><!-- keep --><p>hello <b>world</b></p><x>1</x></doc>";
    let ours = b"<doc><!-- keep --><p>hello <b>world</b></p><x>2</x></doc>";
    let theirs = b"<doc><!-- keep --><p>hi <b>world</b></p><x>1</x></doc>";
    let mtext = merge_cst_clean(base, ours, theirs, FormatId::Xml);
    for needle in ["<!-- keep -->", "<b>world</b>", "<x>2</x>", "hi "] {
        assert!(mtext.contains(needle), "missing {needle}: {mtext}");
    }

    // 2. Adding & replacing elements containing @attr and #text via merge & patch.
    let abase = b"<config><port>8080</port></config>";
    let aours = b"<config><port>8081</port></config>";
    let atheirs = b"<config><port>8080</port><tls enabled=\"true\">yes</tls></config>";
    let atext = merge_cst_clean(abase, aours, atheirs, FormatId::Xml);
    assert!(
        atext.contains("<tls enabled=\"true\">yes</tls>"),
        "expected structured XML attr/text element, got: {atext}"
    );
    let aval = parse_cst_value(atext.as_bytes(), FormatId::Xml);
    let tls = aval.get_field("config").unwrap().get_field("tls").unwrap();
    assert_eq!(
        tls.get_field("@enabled"),
        Some(&DiffValue::String("true".into()))
    );
    assert_eq!(
        tls.get_field("#text"),
        Some(&DiffValue::String("yes".into()))
    );

    // 3. Remove on #text deletes only text while keeping @attr; removing again fails NotFound.
    let host_xml = b"<config><host env=\"dev\">localhost</host></config>";
    let rm_text = patch_cst_str(host_xml, FormatId::Xml, &[op_rm("/config/host/#text")]);
    assert!(
        rm_text.contains("env=\"dev\"") && !rm_text.contains("localhost"),
        "{rm_text}"
    );
    assert!(matches!(
        patch_cst_err(
            rm_text.as_bytes(),
            FormatId::Xml,
            &[op_rm("/config/host/#text")]
        ),
        PatchError::NotFound { .. }
    ));

    // 4. Replace on nonexistent @attr returns NotFound and leaves document unchanged.
    assert!(matches!(
        patch_cst_err(
            host_xml,
            FormatId::Xml,
            &[op_rep(
                "/config/host/@missing",
                DiffValue::String("x".into())
            )],
        ),
        PatchError::NotFound { .. }
    ));
}

#[test]
fn duplicate_object_keys_follow_last_wins_equivalence_and_diff() {
    let a = DiffValue::Object(vec![
        ("k".into(), DiffValue::Int(1)),
        ("k".into(), DiffValue::Int(2)),
        ("x".into(), DiffValue::Int(0)),
    ]);
    let b = DiffValue::Object(vec![
        ("k".into(), DiffValue::Int(99)),
        ("k".into(), DiffValue::Int(2)),
        ("x".into(), DiffValue::Int(0)),
    ]);
    let c = DiffValue::Object(vec![
        ("x".into(), DiffValue::Int(0)),
        ("k".into(), DiffValue::Int(99)),
        ("k".into(), DiffValue::Int(2)),
    ]);
    assert!(a.semantically_eq(&b));
    assert!(b.semantically_eq(&c));
    assert!(a.semantically_eq(&c));
    assert_eq!(a.content_hash(7), b.content_hash(7));
    assert_eq!(b.content_hash(7), c.content_hash(7));

    // Removing a duplicated key must prune all earlier shadowed entries.
    let dup_tape = json::build(
        br#"{"k":1,"k":2}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let empty_tape = json::build(br#"{}"#, stury::formats::json::ParseOptions::default()).unwrap();
    let ops = diff_tapes(&dup_tape, &empty_tape, &DiffOptions::default()).unwrap();
    let patched = apply_patch_value(&DiffValue::from_tape(&dup_tape, 0), &ops).unwrap();
    assert!(patched.semantically_eq(&DiffValue::Object(vec![])));

    // Replacing a duplicated key also prunes earlier shadowed entries.
    let replaced = apply_patch_value(
        &DiffValue::from_tape(&dup_tape, 0),
        &[op_rep("/k", DiffValue::Int(5)), op_rm("/k")],
    )
    .unwrap();
    assert!(replaced.semantically_eq(&DiffValue::Object(vec![])));
}

#[test]
fn cst_move_into_shifted_array_descendant_matches_rfc6902() {
    let src1 = br#"[10, [20, 30], [40, 50]]"#;
    let op = [op_mv("/0", "/1/0")];
    let expected = apply_patch_value(&parse_cst_value(src1, FormatId::Json), &op).unwrap();
    let cst_res = patch_cst_str(src1, FormatId::Json, &op);
    assert!(
        parse_cst_value(cst_res.as_bytes(), FormatId::Json).semantically_eq(&expected),
        "expected {expected:?}, got {cst_res}"
    );

    // Out-of-bounds post-removal destination must fail cleanly instead of mutating [20, 30].
    let src2 = br#"[10, [20, 30]]"#;
    assert!(matches!(
        apply_patch_value(&parse_cst_value(src2, FormatId::Json), &op),
        Err(PatchError::IndexOutOfBounds { .. })
    ));
    assert!(matches!(
        patch_cst_err(src2, FormatId::Json, &op),
        PatchError::IndexOutOfBounds { .. }
    ));
}

#[test]
fn diff_patience_peeling_input_stays_subquadratic_and_exact() {
    const K: i64 = 1_000;
    let mut xs = Vec::with_capacity((2 * K + 1) as usize);
    for i in 1..=K {
        xs.push(DiffValue::Int(i + 1));
        xs.push(DiffValue::Int(i));
    }
    xs.push(DiffValue::Int(K + 1));

    let mut ys = Vec::with_capacity((2 * K) as usize);
    for i in 1..=K {
        ys.push(DiffValue::Int(i));
    }
    for i in 1..=K {
        ys.push(DiffValue::Int(100_000 + i));
    }

    let (base, target) = (DiffValue::Array(xs), DiffValue::Array(ys));
    let opts = DiffOptions {
        max_myers_edits: 32,
        detect_moves: true,
        ..DiffOptions::default()
    };
    let ops = diff_values(&base, &target, &opts).unwrap();
    assert!(
        apply_patch_value(&base, &ops)
            .unwrap()
            .semantically_eq(&target)
    );
}

#[test]
fn columnar_diff_high_multiplicity_duplicate_and_null_keys_linear() {
    const N: usize = 4_000;
    let left_rows: Vec<(i64, &str, f64, Option<bool>)> =
        (0..N).map(|_| (42, "same", 1.0, Some(true))).collect();
    let right_rows: Vec<(i64, &str, f64, Option<bool>)> =
        (0..N + 5).map(|_| (42, "same", 1.0, Some(true))).collect();
    let res = diff_batches(
        &[build_test_batch(&left_rows)],
        &[build_test_batch(&right_rows)],
        &[0],
    )
    .unwrap();
    assert_eq!(res.unchanged, N);
    assert_eq!(res.added.len(), 5);
    assert!(res.removed.is_empty() && res.modified.is_empty());

    // All-NULL key column also runs in O(N) FIFO order.
    let left_null = VectorBatch::dense(
        vec![
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0; 2_000]),
                Some(ValidityBitmap::all_null(2_000)),
            ),
            col_i64((0..2_000i64).collect()),
        ],
        2_000,
        0,
    );
    let right_null = left_null.clone();
    let null_res = diff_batches(&[left_null], &[right_null], &[0]).unwrap();
    assert_eq!(null_res.unchanged, 2_000);
    assert!(
        null_res.added.is_empty() && null_res.removed.is_empty() && null_res.modified.is_empty()
    );
}

#[test]
fn merge_large_keyed_array_scales_linearly() {
    const N: i64 = 1_000;
    let mk = |id: i64, a: i64, b: i64| {
        DiffValue::Object(vec![
            ("id".into(), DiffValue::Int(id)),
            ("a".into(), DiffValue::Int(a)),
            ("b".into(), DiffValue::Int(b)),
        ])
    };
    let base = DiffValue::Array((0..N).map(|i| mk(i, i, i)).collect());
    let ours = DiffValue::Array((0..N).map(|i| mk(i, i + 1, i)).collect());
    let mut t_items: Vec<DiffValue> = (1..N).map(|i| mk(i, i, i + 2)).collect();
    t_items.push(mk(N, N, N));
    let theirs = DiffValue::Array(t_items);

    let opts = MergeOptions {
        array_key: Some("id"),
        strategy: ConflictStrategy::Theirs,
        ..MergeOptions::default()
    };
    let (merged, conflicts) = merge_values(&base, &ours, &theirs, &opts).unwrap();
    assert!(conflicts.is_empty());
    let DiffValue::Array(rows) = &merged else {
        panic!("expected merged array");
    };
    assert_eq!(rows.len(), N as usize);
    assert_eq!(rows[0].get_field("id"), Some(&DiffValue::Int(1)));
    assert_eq!(rows[0].get_field("a"), Some(&DiffValue::Int(2)));
    assert_eq!(rows[0].get_field("b"), Some(&DiffValue::Int(3)));
    assert_eq!(
        rows.last().unwrap().get_field("id"),
        Some(&DiffValue::Int(N))
    );
}

#[test]
fn merge_yaml_anchor_guard_covers_mapping_keys() {
    // 1. Aliased mapping key edited by theirs must be refused.
    let base1 = b"anchor: &k foo\n*k : 1\nother: 1\n";
    let ours1 = b"anchor: &k foo\n*k : 1\nother: 2\n";
    let theirs1 = b"anchor: &k foo\n*k : 99\nother: 1\n";
    assert!(matches!(
        merge_cst(
            base1,
            ours1,
            theirs1,
            FormatId::Yaml,
            &MergeOptions::default()
        ),
        Err(MergeError::YamlAnchorGuard { .. })
    ));

    // 2. Anchored mapping key deleted by theirs must be refused.
    let base2 = b"&k foo: 1\nother: 1\n";
    let ours2 = b"&k foo: 1\nother: 2\n";
    let theirs2 = b"other: 1\n";
    assert!(matches!(
        merge_cst(
            base2,
            ours2,
            theirs2,
            FormatId::Yaml,
            &MergeOptions::default()
        ),
        Err(MergeError::YamlAnchorGuard { .. })
    ));

    // 3. Disjoint sibling edit outside the anchored key merges cleanly and preserves `&k`.
    let theirs3 = b"&k foo: 1\nother: 1\nextra: 3\n";
    let ok_text = merge_cst_clean(base2, ours2, theirs3, FormatId::Yaml);
    assert!(ok_text.contains("&k"), "lost key anchor: {ok_text}");
    assert!(ok_text.contains("other: 2") && ok_text.contains("extra: 3"));
}

#[test]
fn merge_conflict_markers_locate_at_prefixed_json_keys() {
    let base = b"{\n  \"@type\": \"Thing\",\n  \"@context\": \"https://schema.org\"\n}\n";
    let ours = b"{\n  \"@type\": \"Person\",\n  \"@context\": \"https://schema.org\"\n}\n";
    let theirs = b"{\n  \"@type\": \"Organization\",\n  \"@context\": \"https://schema.org\"\n}\n";
    let opts = MergeOptions {
        strategy: ConflictStrategy::Markers,
        ..MergeOptions::default()
    };
    let MergeResult::Conflicts { output, conflicts } =
        merge_cst(base, ours, theirs, FormatId::Json, &opts).unwrap()
    else {
        panic!("expected JSON-LD conflict");
    };
    assert_eq!(conflicts.len(), 1);
    let text = core::str::from_utf8(&output).unwrap();
    let marker_pos = text
        .find("<<<<<<< ours (/@type)")
        .expect("inline @type marker");
    let ctx_pos = text.find("\"@context\"").expect("@context line");
    assert!(
        marker_pos < ctx_pos,
        "marker for /@type must be placed inline before @context, got:\n{text}"
    );
}

#[test]
fn columnar_diff_rejects_left_dups_when_right_empty_and_matches_cross_type_and_variant() {
    // 1. reject_duplicate_keys must catch duplicates in left when right is empty,
    //    and in right when left is empty or non-empty.
    let dup = build_test_batch(&[(1, "a", 1.0, Some(true)), (1, "b", 2.0, Some(false))]);
    let empty_right = build_test_batch(&[]);
    let err = diff_batches_with_options(
        std::slice::from_ref(&dup),
        std::slice::from_ref(&empty_right),
        &[0],
        &ColumnarDiffOptions {
            reject_duplicate_keys: true,
            seed: 0,
        },
    )
    .unwrap_err();
    assert_eq!(err, DiffError::DuplicateKey { row: 1 });

    let err = diff_batches_with_options(
        &[empty_right],
        std::slice::from_ref(&dup),
        &[0],
        &ColumnarDiffOptions {
            reject_duplicate_keys: true,
            seed: 0,
        },
    )
    .unwrap_err();
    assert_eq!(err, DiffError::DuplicateKey { row: 1 });

    let single_left = build_test_batch(&[(1, "a", 1.0, Some(true))]);
    let err = diff_batches_with_options(
        &[single_left],
        &[dup],
        &[0],
        &ColumnarDiffOptions {
            reject_duplicate_keys: true,
            seed: 0,
        },
    )
    .unwrap_err();
    assert_eq!(err, DiffError::DuplicateKey { row: 1 });

    // 2. Cross-type numeric key & value equality: Int32(5) == Int64(5) == UInt64(5) == Float64(5.0) == Decimal128(500, 2).
    let make_single = |c0: ColumnVector<'static>, c1: ColumnVector<'static>| {
        VectorBatch::dense(vec![c0, c1], 1, 0)
    };
    let b_i32 = make_single(col_i32(vec![5]), col_u64(vec![5]));
    let b_u64 = make_single(col_u64(vec![5]), col_f64(vec![5.0]));
    let b_dec = make_single(
        col_f64(vec![5.0]),
        ColumnVector::new(
            LogicalType::Decimal {
                precision: 10,
                scale: 2,
            },
            ColumnData::FlatI128(vec![500]),
        ),
    );
    for (l, r) in [(&b_i32, &b_u64), (&b_u64, &b_dec), (&b_i32, &b_dec)] {
        let res = diff_batches(std::slice::from_ref(l), std::slice::from_ref(r), &[0]).unwrap();
        assert_eq!(res.unchanged, 1);
        assert!(res.added.is_empty() && res.removed.is_empty() && res.modified.is_empty());
    }

    // 3. Semantic Variant equality: -0.0 == +0.0 and reordered object keys compare equal.
    let f_neg = col_f64(vec![-0.0]);
    let f_pos = col_f64(vec![0.0]);
    let dummy_bool = col_bool(vec![true]);
    let v_neg = merge_and_promote(&f_neg, &dummy_bool, NumericDriftMode::Sql3vl);
    let v_pos = merge_and_promote(&f_pos, &dummy_bool, NumericDriftMode::Sql3vl);
    // Keep only row 0 from each promoted 2-row Variant column via selection vector.
    let mut ob_l = VectorBatch::dense(vec![col_i64(vec![1, 2]), v_neg], 2, 0);
    ob_l.apply_selection(vec![0]);
    let mut ob_r = VectorBatch::dense(vec![col_i64(vec![1, 2]), v_pos], 2, 0);
    ob_r.apply_selection(vec![0]);

    let vres = diff_batches(&[ob_l], &[ob_r], &[0]).unwrap();
    assert_eq!(vres.unchanged, 1);
    assert!(vres.modified.is_empty());
}

#[test]
fn diff_merge_patch_edge_cases_depth_overflow_yaml_typed_keys_and_lossless_decimals() {
    // 1. diff_tapes enforces max_depth instead of silently truncating to Null.
    let deep_a = json::build(
        br#"{"a":{"b":{"c":1}}}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let deep_b = json::build(
        br#"{"a":{"b":{"c":2}}}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    assert_eq!(
        diff_tapes(
            &deep_a,
            &deep_b,
            &DiffOptions {
                max_depth: 2,
                ..DiffOptions::default()
            }
        ),
        Err(DiffError::DepthExceeded)
    );

    // Iterative PartialEq stays reflexive at depth > DEFAULT_MAX_DEPTH.
    let mut deep_val = DiffValue::Int(1);
    for _ in 0..1_100 {
        deep_val = DiffValue::Array(vec![deep_val]);
    }
    assert_eq!(deep_val, deep_val);

    // 2. Overflowing JSON float literal in RFC 6902 patch is rejected.
    assert!(matches!(
        parse_json_patch(br#"[{"op":"add","path":"/x","value":1e999999}]"#),
        Err(PatchError::InvalidPatchJson { .. })
    ));

    // 3. YAML distinct typed keys with colliding stringified pointers (`1` vs `"1"`) are refused.
    let ybase = b"1: int_val\n\"1\": str_val\nx: 1\n";
    let yours = b"1: int_val\n\"1\": str_val\nx: 2\n";
    let ytheirs = b"1: int_val\n\"1\": str_val\nx: 1\ny: 3\n";
    assert!(matches!(
        merge_cst(
            ybase,
            yours,
            ytheirs,
            FormatId::Yaml,
            &MergeOptions::default(),
        ),
        Err(MergeError::DuplicateKey {
            revision: "base",
            ref key,
            ..
        }) if key == "1"
    ));

    // 4. Keyed array where only theirs changed still preserves comments inside ours's array.
    let kbase = b"{\n  \"rows\": [\n    // keep row comment\n    {\"id\": 1, \"v\": 1},\n    {\"id\": 2, \"v\": 2}\n  ],\n  \"meta\": \"a\"\n}\n";
    let kours = b"{\n  \"rows\": [\n    // keep row comment\n    {\"id\": 1, \"v\": 1},\n    {\"id\": 2, \"v\": 2}\n  ],\n  \"meta\": \"b\"\n}\n";
    let ktheirs = b"{\n  \"rows\": [\n    {\"id\": 1, \"v\": 1},\n    {\"id\": 2, \"v\": 20}\n  ],\n  \"meta\": \"a\"\n}\n";
    let kmerged = merge_cst_with(
        kbase,
        kours,
        ktheirs,
        FormatId::Jsonc,
        &MergeOptions {
            array_key: Some("id"),
            ..MergeOptions::default()
        },
    );
    let ktext = core::str::from_utf8(&kmerged).unwrap();
    assert!(
        ktext.contains("// keep row comment"),
        "lost array comment: {ktext}"
    );
    assert!(ktext.contains("20") && ktext.contains("\"b\""));

    // 5. diff_tapes(non_empty, empty) produces an applicable root Replace patch.
    let non_empty =
        json::build(br#"{"a":1}"#, stury::formats::json::ParseOptions::default()).unwrap();
    let empty_sess = EditSession::parse(b"", FormatId::Yaml).unwrap();
    let (empty_tape, _, _) = empty_sess.project_tape().unwrap();
    let ops = diff_tapes(&non_empty, &empty_tape, &DiffOptions::default()).unwrap();
    let patched = apply_patch_value(&DiffValue::from_tape(&non_empty, 0), &ops).unwrap();
    assert!(patched.semantically_eq(&DiffValue::Null));

    // 6. apply_patch_scalar with empty patch preserves exact ScalarValue tag; Decimal128 is lossless.
    assert_eq!(
        apply_patch_scalar(&ScalarValue::Int32(7), &[]).unwrap(),
        ScalarValue::Int32(7)
    );
    assert_eq!(
        apply_patch_scalar(&ScalarValue::Date32(100), &[]).unwrap(),
        ScalarValue::Date32(100)
    );
    assert_eq!(
        apply_patch_scalar(&ScalarValue::Absent, &[]).unwrap(),
        ScalarValue::Absent
    );
    let d1 = ScalarValue::Decimal128 {
        value: 123_456_789_012_345_678_901,
        precision: 21,
        scale: 2,
    };
    let d2 = ScalarValue::Decimal128 {
        value: 123_456_789_012_345_678_902,
        precision: 21,
        scale: 2,
    };
    assert!(
        !diff_scalars(&d1, &d2, &DiffOptions::default())
            .unwrap()
            .is_empty()
    );
}

#[test]
fn merge_yaml_refuses_stringified_key_collisions_and_complex_key_aliases() {
    // 1. Distinct YAML key types that stringify to the same RFC 6901 segment (`1` vs `"1"`,
    // `true` vs `"true"`) must be refused rather than silently dropping/overwriting edits.
    let base_num = b"1: int_val\n\"1\": str_val\nx: 1\n";
    let ours_num = b"1: int_val\n\"1\": str_val\nx: 2\n";
    let theirs_int_edit = b"1: INT_EDITED\n\"1\": str_val\nx: 1\n";
    let theirs_str_edit = b"1: int_val\n\"1\": STR_EDITED\nx: 1\n";
    for theirs in [theirs_int_edit.as_slice(), theirs_str_edit.as_slice()] {
        assert!(matches!(
            merge_cst(
                base_num,
                ours_num,
                theirs,
                FormatId::Yaml,
                &MergeOptions::default()
            ),
            Err(MergeError::DuplicateKey { ref key, .. }) if key == "1"
        ));
    }

    let base_bool = b"true: bool_val\n\"true\": str_val\nx: 1\n";
    let ours_bool = b"true: bool_val\n\"true\": str_val\nx: 2\n";
    let theirs_bool = b"true: BOOL_EDITED\n\"true\": str_val\nx: 1\n";
    assert!(matches!(
        merge_cst(
            base_bool,
            ours_bool,
            theirs_bool,
            FormatId::Yaml,
            &MergeOptions::default()
        ),
        Err(MergeError::DuplicateKey { ref key, .. }) if key == "true"
    ));

    // 2. YAML alias nested inside a complex container key (`? [*a]: 1`) triggers YamlAnchorGuard.
    let ck_base = b"a: &a 1\n? [*a]\n: 1\nother: 1\n";
    let ck_ours = b"a: &a 1\n? [*a]\n: 1\nother: 2\n";
    let ck_theirs = b"a: &a 1\n? [*a]\n: 9\nother: 1\n";
    assert!(matches!(
        merge_cst(
            ck_base,
            ck_ours,
            ck_theirs,
            FormatId::Yaml,
            &MergeOptions::default()
        ),
        Err(MergeError::YamlAnchorGuard { .. })
    ));
}

#[test]
fn xml_cst_replace_and_remove_clean_up_repeated_same_name_siblings() {
    // 1-3. Merge reducing/removing repeated elements (with & without @attr) cleans up trailing siblings.
    let base_attr = b"<doc><item a=\"1\">x</item><item a=\"2\">y</item><k>1</k></doc>";
    let ours_attr = b"<doc><item a=\"1\">x</item><item a=\"2\">y</item><k>2</k></doc>";
    let theirs_attr = b"<doc><item a=\"1\">single</item><k>1</k></doc>";
    assert_eq!(
        merge_cst_clean(base_attr, ours_attr, theirs_attr, FormatId::Xml),
        "<doc><item a=\"1\">single</item><k>2</k></doc>"
    );

    let base_plain = b"<doc><item>x</item><item>y</item><k>1</k></doc>";
    let ours_plain = b"<doc><item>x</item><item>y</item><k>2</k></doc>";
    assert_eq!(
        merge_cst_clean(
            base_plain,
            ours_plain,
            b"<doc><item>single</item><k>1</k></doc>",
            FormatId::Xml
        ),
        "<doc><item>single</item><k>2</k></doc>"
    );
    assert_eq!(
        merge_cst_clean(
            base_plain,
            ours_plain,
            b"<doc><k>1</k></doc>",
            FormatId::Xml
        ),
        "<doc><k>2</k></doc>"
    );

    // 4. Indexed removal (`/doc/item/0`) still deletes only that single sibling.
    assert_eq!(
        patch_cst_str(base_plain, FormatId::Xml, &[op_rm("/doc/item/0")]),
        "<doc><item>y</item><k>1</k></doc>"
    );

    // 5. Replacing repeated elements with a 1-element DiffValue::Array carrying @attr and #text.
    let single_arr = patch_cst_str(
        b"<doc><item a=\"1\">x</item><item a=\"2\">y</item></doc>",
        FormatId::Xml,
        &[op_rep(
            "/doc/item",
            DiffValue::Array(vec![DiffValue::Object(vec![
                ("@a".into(), DiffValue::String("9".into())),
                ("#text".into(), DiffValue::String("only".into())),
            ])]),
        )],
    );
    assert_eq!(single_arr, "<doc><item a=\"9\">only</item></doc>");
}

#[test]
fn xml_cst_text_leaf_ops_and_moves_match_rfc6902_value_semantics() {
    // 1. Replace on nonexistent #text returns NotFound (self-closing with attr & child-only elem).
    for (src, path) in [
        (
            b"<config><host env=\"dev\"/></config>".as_slice(),
            "/config/host/#text",
        ),
        (
            b"<config><p><b>world</b></p></config>".as_slice(),
            "/config/p/#text",
        ),
    ] {
        let op = [op_rep(path, DiffValue::String("oops".into()))];
        assert!(matches!(
            apply_patch_value(&parse_cst_value(src, FormatId::Xml), &op),
            Err(PatchError::NotFound { .. })
        ));
        assert!(matches!(
            patch_cst_err(src, FormatId::Xml, &op),
            PatchError::NotFound { .. }
        ));
    }

    // Add on nonexistent #text on an element with attributes succeeds.
    assert_eq!(
        patch_cst_str(
            b"<config><host env=\"dev\"/></config>",
            FormatId::Xml,
            &[op_add("/config/host/#text", DiffValue::String("ok".into()))],
        ),
        "<config><host env=\"dev\">ok</host></config>"
    );

    // 2. #text leaf ops on plain-scalar elements (no attrs, no child elements) are rejected.
    for plain in [
        b"<doc><p>hello</p></doc>".as_slice(),
        b"<doc><p/></doc>".as_slice(),
    ] {
        assert!(matches!(
            patch_cst_err(plain, FormatId::Xml, &[op_rm("/doc/p/#text")]),
            PatchError::NotFound { .. }
        ));
        assert!(matches!(
            patch_cst_err(
                plain,
                FormatId::Xml,
                &[op_rep("/doc/p/#text", DiffValue::String("x".into()))]
            ),
            PatchError::NotFound { .. }
        ));
        assert!(matches!(
            patch_cst_err(
                plain,
                FormatId::Xml,
                &[op_add("/doc/p/#text", DiffValue::String("x".into()))]
            ),
            PatchError::InvalidTarget { .. }
        ));
    }

    // 3. XML #text Move and self-Move match apply_patch_value.
    let xml = b"<doc><a env=\"1\">hello</a><b env=\"2\">world</b></doc>";
    let mv_op = [op_mv("/doc/a/#text", "/doc/b/#text")];
    let expected = apply_patch_value(&parse_cst_value(xml, FormatId::Xml), &mv_op).unwrap();
    let mv_cst = patch_cst_str(xml, FormatId::Xml, &mv_op);
    assert!(parse_cst_value(mv_cst.as_bytes(), FormatId::Xml).semantically_eq(&expected));

    let self_mv = [op_mv("/doc/a/#text", "/doc/a/#text")];
    assert_eq!(patch_cst_str(xml, FormatId::Xml, &self_mv).as_bytes(), xml);

    // Self-move on absent #text returns NotFound.
    assert!(matches!(
        patch_cst_err(b"<doc><a env=\"1\"/></doc>", FormatId::Xml, &self_mv),
        PatchError::NotFound { .. }
    ));
}

#[test]
fn diff_value_iterative_drop_handles_30k_nesting_without_stack_overflow() {
    let handle = std::thread::Builder::new()
        .stack_size(2 * 1024 * 1024)
        .spawn(|| {
            let mut deep_arr = DiffValue::Int(1);
            for _ in 0..30_000 {
                deep_arr = DiffValue::Array(vec![deep_arr]);
            }
            assert_eq!(deep_arr, deep_arr);
            drop(deep_arr);

            let mut deep_obj = DiffValue::String("leaf".into());
            for _ in 0..30_000 {
                deep_obj = DiffValue::Object(vec![("k".into(), deep_obj)]);
            }
            assert_eq!(deep_obj, deep_obj);
            drop(deep_obj);
        })
        .expect("spawn 2 MiB stack thread");
    handle.join().expect("30k-deep DiffValue dropped cleanly");
}

#[test]
fn cst_move_enforces_patch_max_depth_on_fast_and_fallback_paths() {
    let src = br#"{"a": {"b": 1}, "dst": {"inner": {}}}"#;
    let mv_same_key = [DiffOp::Move {
        from: "/a".into(),
        path: "/dst/inner/a".into(),
    }];
    let opts = PatchOptions {
        max_nodes: 1024,
        max_depth: 3,
    };
    // Moving {"b": 1} to depth 3 puts leaf `1` at depth 4 > max_depth(3).
    assert_eq!(
        apply_patch_value_with_options(&parse_cst_value(src, FormatId::Json), &mv_same_key, &opts),
        Err(PatchError::DepthExceeded)
    );
    let mut sess = EditSession::parse(src, FormatId::Json).unwrap();
    assert_eq!(
        apply_patch_to_session_with_options(&mut sess, &mv_same_key, &opts),
        Err(PatchError::DepthExceeded)
    );
    assert_eq!(sess.commit(EditOptions::default()).unwrap().bytes, src);

    // Sequence fast path also enforces max_depth.
    let seq_src = br#"[[1], [[]]]"#;
    let seq_mv = [DiffOp::Move {
        from: "/0".into(),
        path: "/1/0/-".into(),
    }];
    let seq_opts = PatchOptions {
        max_nodes: 1024,
        max_depth: 3,
    };
    assert_eq!(
        apply_patch_value_with_options(
            &parse_cst_value(seq_src, FormatId::Json),
            &seq_mv,
            &seq_opts
        ),
        Err(PatchError::DepthExceeded)
    );
    let mut seq_sess = EditSession::parse(seq_src, FormatId::Json).unwrap();
    assert_eq!(
        apply_patch_to_session_with_options(&mut seq_sess, &seq_mv, &seq_opts),
        Err(PatchError::DepthExceeded)
    );
}

#[test]
fn diff_tapes_matches_diff_values_across_formats_and_options() {
    fn assert_tape_value_parity(
        ta: &stury::model::TreeTape<'_>,
        tb: &stury::model::TreeTape<'_>,
        opts: &DiffOptions<'_>,
        label: &str,
    ) -> Vec<DiffOp> {
        let va = DiffValue::from_tape(ta, 0);
        let vb = DiffValue::from_tape(tb, 0);
        let tape_ops = diff_tapes(ta, tb, opts).unwrap_or_else(|e| panic!("{label}: tape err {e}"));
        let val_ops =
            diff_values(&va, &vb, opts).unwrap_or_else(|e| panic!("{label}: val err {e}"));
        assert_eq!(
            tape_ops, val_ops,
            "{label}: diff_tapes diverged from diff_values"
        );
        if opts.max_ops.is_none() {
            let patched = apply_patch_value(&va, &tape_ops)
                .unwrap_or_else(|e| panic!("{label}: patch apply failed: {e}"));
            assert!(
                patched.semantically_eq(&vb),
                "{label}: patched != target\npatched={patched:?}\ntarget={vb:?}"
            );
        }
        tape_ops
    }

    // 1. Nested JSON: large (>16 keys) objects, escaped strings, reordered keys, moves, identical subtrees.
    let mut big_a = String::from(r#"{"same":{"x":[1,2,3],"u":"caf\u00e9\n"},"esc\"k":"v1","#);
    let mut big_b = String::from(r#"{"same":{"u":"café\n","x":[1,2,3]},"esc\"k":"v2","#);
    for i in 0..24 {
        big_a.push_str(&format!(r#""k{i}":{i},"#));
    }
    for i in (0..24).rev() {
        let v = if i == 19 { 999 } else { i };
        big_b.push_str(&format!(r#""k{i}":{v},"#));
    }
    big_a.push_str(r#""box_a":{"moved":[10,20,30]},"box_b":{},"arr":[1,2,3,4,5]}"#);
    big_b.push_str(r#""box_a":{},"box_b":{"moved":[10,20,30]},"arr":[4,1,2,99,5,3]}"#);
    let ta = json::build(
        big_a.as_bytes(),
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let tb = json::build(
        big_b.as_bytes(),
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    for detect_moves in [true, false] {
        for include_old_values in [true, false] {
            let opts = DiffOptions {
                detect_moves,
                include_old_values,
                ..DiffOptions::default()
            };
            let ops = assert_tape_value_parity(
                &ta,
                &tb,
                &opts,
                &format!("nested_json(moves={detect_moves},old={include_old_values})"),
            );
            let mut saw_replace = false;
            for op in &ops {
                if let DiffOp::Replace { old_value, .. } = op {
                    saw_replace = true;
                    assert_eq!(old_value.is_some(), include_old_values);
                }
            }
            assert!(saw_replace, "expected at least one Replace op");
        }
    }

    // 2. Duplicate object keys (small <=16 and large >16, last-wins).
    let dup_a = json::build(
        br#"{"a":1,"b":2,"a":3,"c":4}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let dup_b = json::build(
        br#"{"b":2,"a":3,"c":5,"c":4}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let dup_ops = assert_tape_value_parity(&dup_a, &dup_b, &DiffOptions::default(), "dup_small_eq");
    assert!(dup_ops.is_empty());

    let mut ldup_a = String::from("{");
    let mut ldup_b = String::from("{");
    for i in 0..20 {
        ldup_a.push_str(&format!(r#""k{i}":{i},"#));
        ldup_b.push_str(&format!(r#""k{i}":{i},"#));
    }
    ldup_a.push_str(r#""k0":100,"k5":200,"drop":1}"#);
    ldup_b.push_str(r#""k0":100,"k5":201,"add":2}"#);
    assert_tape_value_parity(
        &json::build(
            ldup_a.as_bytes(),
            stury::formats::json::ParseOptions::default(),
        )
        .unwrap(),
        &json::build(
            ldup_b.as_bytes(),
            stury::formats::json::ParseOptions::default(),
        )
        .unwrap(),
        &DiffOptions::default(),
        "dup_large",
    );

    // 3. Keyed arrays (reorders, edits, inserts, deletes, moves on/off).
    let ka = json::build(
        br#"{"rows":[{"id":1,"v":"a"},{"id":2,"v":"b"},{"id":3,"v":"c"},{"id":4,"v":"d"}]}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let kb = json::build(
        br#"{"rows":[{"id":3,"v":"c"},{"id":1,"v":"a2"},{"id":5,"v":"e"},{"id":2,"v":"b"}]}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    for detect_moves in [true, false] {
        let opts = DiffOptions {
            array_key: Some("id"),
            detect_moves,
            ..DiffOptions::default()
        };
        assert_tape_value_parity(&ka, &kb, &opts, &format!("keyed(moves={detect_moves})"));
    }

    // 4. Cross-format JSON <-> YAML & special numbers (NaN, Inf, -0.0, 1 == 1.0 == 1e0, i64::MIN, u64::MAX).
    let ys_a = EditSession::parse(
        b"nan: .nan\ninf: .inf\nninf: -.inf\nzero: -0.0\none: 1.0\nhundred: 1e2\nimin: -9223372036854775808\numax: 18446744073709551615\nchanged: old\n",
        FormatId::Yaml,
    )
    .unwrap();
    let (ya, _, _) = ys_a.project_tape().unwrap();
    let ys_b = EditSession::parse(
        b"nan: .nan\ninf: .inf\nninf: -.inf\nzero: 0\none: 1\nhundred: 100\nimin: -9223372036854775808\numax: 18446744073709551615\nchanged: new\n",
        FormatId::Yaml,
    )
    .unwrap();
    let (yb, _, _) = ys_b.project_tape().unwrap();
    let yops = assert_tape_value_parity(&ya, &yb, &DiffOptions::default(), "yaml_special_nums");
    assert_eq!(yops.len(), 1);
    let j_cross = json::build(br#"{"zero":0.0,"one":1e0,"hundred":100.0,"imin":-9223372036854775808,"umax":18446744073709551615,"changed":"new"}"#, stury::formats::json::ParseOptions::default())
    .unwrap();
    assert_tape_value_parity(&ya, &j_cross, &DiffOptions::default(), "yaml_to_json");

    // 5. XML tapes (fallback path parity).
    let xs_a = EditSession::parse(
        b"<root><item id=\"1\">a</item><item id=\"2\">b</item></root>",
        FormatId::Xml,
    )
    .unwrap();
    let (xa, _, _) = xs_a.project_tape().unwrap();
    let xs_b = EditSession::parse(
        b"<root><item id=\"1\">a2</item><item id=\"3\">c</item></root>",
        FormatId::Xml,
    )
    .unwrap();
    let (xb, _, _) = xs_b.project_tape().unwrap();
    assert_tape_value_parity(&xa, &xb, &DiffOptions::default(), "xml_tapes");

    // 6. max_ops and max_depth parity.
    assert_tape_value_parity(
        &ta,
        &tb,
        &DiffOptions {
            max_ops: Some(3),
            ..DiffOptions::default()
        },
        "max_ops",
    );
    let deep = json::build(
        br#"[[[[1]]]]"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let deep2 = json::build(
        br#"[[[[2]]]]"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let d_opts = DiffOptions {
        max_depth: 2,
        ..DiffOptions::default()
    };
    assert_eq!(
        diff_tapes(&deep, &deep2, &d_opts),
        Err(DiffError::DepthExceeded)
    );
}

#[test]
fn merge_cst_adds_keys_sections_and_blocks_across_config_formats() {
    // TOML: add root key, add key inside [s] table section, and add new [t] table.
    let toml_s = merge_cst_clean(
        b"# cfg\na = 1\n\n[s]\nx = 1\n",
        b"# cfg\na = 10 # keep\n\n[s]\nx = 1\n",
        b"# cfg\na = 1\nc = 3\n\n[s]\nx = 1\nk = 2\n\n[t]\nz = 9\n",
        FormatId::Toml,
    );
    for needle in ["# cfg", "# keep", "a = 10", "c = 3", "k = 2", "z = 9"] {
        assert!(toml_s.contains(needle), "missing {needle}: {toml_s}");
    }
    let ro = stury::ReadOptions::default();
    let (ex, nc) = (&stury::host::InlineExecutor, &stury::host::NeverCancel);
    stury::validate(toml_s.as_bytes(), FormatId::Toml, &ro, ex, nc).expect("merged TOML valid");

    // HCL: add root attribute and add attribute inside labeled block.
    let hcl_s = merge_cst_clean(
        b"# hcl\na = 1\nserver \"web\" {\n  host = \"localhost\"\n}\n",
        b"# hcl\na = 2\nserver \"web\" {\n  host = \"localhost\"\n}\n",
        b"# hcl\na = 1\nb = 3\nserver \"web\" {\n  host = \"localhost\"\n  port = 8080\n}\n",
        FormatId::Hcl,
    );
    for needle in ["# hcl", "a = 2", "b = 3", "port"] {
        assert!(hcl_s.contains(needle), "missing {needle}: {hcl_s}");
    }
    stury::validate(hcl_s.as_bytes(), FormatId::Hcl, &ro, ex, nc).expect("merged HCL valid");

    // INI, Dotenv, Properties, Lua: adding new keys merges cleanly.
    for (fmt, base, ours, theirs, expected_sub) in [
        (
            FormatId::Ini,
            b"[s]\na = 1\n".as_slice(),
            b"[s]\na = 2\n".as_slice(),
            b"[s]\na = 1\nb = 3\n".as_slice(),
            "b = 3",
        ),
        (
            FormatId::Dotenv,
            b"A=1\n".as_slice(),
            b"A=2\n".as_slice(),
            b"A=1\nB=3\n".as_slice(),
            "B=3",
        ),
        (
            FormatId::Properties,
            b"a=1\n".as_slice(),
            b"a=2\n".as_slice(),
            b"a=1\nb=3\n".as_slice(),
            "b=3",
        ),
        (
            FormatId::Lua,
            b"return { a = 1 }\n".as_slice(),
            b"return { a = 2 }\n".as_slice(),
            b"return { a = 1, b = 3 }\n".as_slice(),
            "b = 3",
        ),
    ] {
        let txt = merge_cst_clean(base, ours, theirs, fmt);
        assert!(txt.contains(expected_sub), "{fmt}: {txt}");
        stury::validate(txt.as_bytes(), fmt, &ro, ex, nc).unwrap();
    }
}

#[test]
fn xml_cst_patch_rejects_invalid_qname_element_and_attr_injection() {
    let xml = b"<doc><item a=\"1\">ok</item></doc>";

    for bad_op in [
        // Attribute name injection via `@a="1" evil`.
        op_add(
            "/doc/child",
            DiffValue::Object(vec![
                ("@a=\"1\" evil".into(), DiffValue::String("2".into())),
                ("#text".into(), DiffValue::String("x".into())),
            ]),
        ),
        // Tag name injection via `a b="injected"` with null child.
        op_add(
            "/doc/child",
            DiffValue::Object(vec![
                ("@ok".into(), DiffValue::String("1".into())),
                ("a b=\"injected\"".into(), DiffValue::Null),
            ]),
        ),
        // Replace with invalid attribute name is also rejected.
        op_rep(
            "/doc/item",
            DiffValue::Object(vec![("@bad attr".into(), DiffValue::String("2".into()))]),
        ),
    ] {
        assert!(matches!(
            patch_cst_err(xml, FormatId::Xml, &[bad_op]),
            PatchError::CstEdit(stury::ops::edit::EditError::BadName)
        ));
    }

    // Valid QName attribute & child tag still succeed.
    let valid_add = [op_add(
        "/doc/child",
        DiffValue::Object(vec![
            ("@xml:lang".into(), DiffValue::String("en".into())),
            ("#text".into(), DiffValue::String("hi".into())),
        ]),
    )];
    assert_eq!(
        patch_cst_str(xml, FormatId::Xml, &valid_add),
        "<doc><item a=\"1\">ok</item><child xml:lang=\"en\">hi</child></doc>"
    );
}

#[test]
fn edit_session_cross_spec_verify_accepts_xml_to_yaml_and_config_targets() {
    let mut xml_sess =
        EditSession::parse(b"<root><a>1</a><b>hi</b></root>", FormatId::Xml).unwrap();
    let yaml = xml_sess
        .commit(EditOptions {
            target_format: Some(FormatId::Yaml),
            verify: true,
            ..EditOptions::default()
        })
        .expect("Xml -> Yaml verify");
    let ro = stury::ReadOptions::default();
    let (ex, nc) = (&stury::host::InlineExecutor, &stury::host::NeverCancel);
    stury::validate(&yaml.bytes, FormatId::Yaml, &ro, ex, nc).expect("valid YAML output");
    let yaml_s = core::str::from_utf8(&yaml.bytes).unwrap();
    assert!(yaml_s.contains("a:") && yaml_s.contains("hi"), "{yaml_s}");

    let mut toml_sess = EditSession::parse(b"a = 1\nb = \"hi\"\n", FormatId::Toml).unwrap();
    let json = toml_sess
        .commit(EditOptions {
            target_format: Some(FormatId::Json),
            verify: true,
            ..EditOptions::default()
        })
        .expect("Toml -> Json verify");
    stury::validate(&json.bytes, FormatId::Json, &ro, ex, nc).expect("valid JSON output");

    let mut json_sess = EditSession::parse(br#"{"a": 1, "b": "hi"}"#, FormatId::Json).unwrap();
    let yaml2 = json_sess
        .commit(EditOptions {
            target_format: Some(FormatId::Yaml),
            verify: true,
            ..EditOptions::default()
        })
        .expect("Json -> Yaml verify");
    stury::validate(&yaml2.bytes, FormatId::Yaml, &ro, ex, nc).expect("valid YAML output");
}

#[test]
fn merge_toml_array_of_tables_keyed_and_unkeyed_edits() {
    // 1. Keyed merge adding a field inside an existing `[[items]]` table.
    let base = b"[[items]]\nid = 1\nv = 10\n";
    let ours = b"[[items]]\nid = 1\nv = 20\n";
    let theirs = b"[[items]]\nid = 1\nv = 10\nextra = 30\n";
    let opts = MergeOptions {
        array_key: Some("id"),
        ..MergeOptions::default()
    };
    let merged = merge_cst_with(base, ours, theirs, FormatId::Toml, &opts);
    let merged_s = core::str::from_utf8(&merged).unwrap();
    assert!(
        merged_s.contains("[[items]]")
            && merged_s.contains("v = 20")
            && merged_s.contains("extra = 30"),
        "unexpected keyed TOML AOT output:\n{merged_s}"
    );
    let parsed = parse_cst_value(&merged, FormatId::Toml);
    let expected = parse_cst_value(b"[[items]]\nid = 1\nv = 20\nextra = 30\n", FormatId::Toml);
    assert!(parsed.semantically_eq(&expected));

    // 2. Unkeyed merge with non-conflicting root + `[[items]]` edit preserves `[[items]]`.
    let u_s = merge_cst_clean(
        b"root = 1\n# item comment\n[[items]]\na = 1\n",
        b"root = 2\n# item comment\n[[items]]\na = 1\n",
        b"root = 1\n# item comment\n[[items]]\na = 1\nb = 2\n",
        FormatId::Toml,
    );
    for needle in ["root = 2", "# item comment", "[[items]]", "a = 1", "b = 2"] {
        assert!(u_s.contains(needle), "missing {needle}:\n{u_s}");
    }
    let u_parsed = parse_cst_value(u_s.as_bytes(), FormatId::Toml);
    let u_expected = parse_cst_value(b"root = 2\n[[items]]\na = 1\nb = 2\n", FormatId::Toml);
    assert!(u_parsed.semantically_eq(&u_expected));

    // 3. Keyed merge appending a second `[[items]]` entry + numeric key `"0"` inside `[[items]]`.
    let k2_theirs = b"[[items]]\nid = 1\nv = 10\nextra = 30\n\n[[items]]\nid = 2\nv = 40\n";
    let k2_merged = merge_cst_with(base, ours, k2_theirs, FormatId::Toml, &opts);
    let k2_val = parse_cst_value(&k2_merged, FormatId::Toml);
    let k2_want = parse_cst_value(
        b"[[items]]\nid = 1\nv = 20\nextra = 30\n\n[[items]]\nid = 2\nv = 40\n",
        FormatId::Toml,
    );
    assert!(k2_val.semantically_eq(&k2_want));

    assert_eq!(
        patch_cst_str(
            b"[[items]]\n0 = \"old\"\n",
            FormatId::Toml,
            &[op_rep("/items/0/0", DiffValue::String("new".into()))],
        ),
        "[[items]]\n0 = \"new\"\n"
    );
}

#[test]
fn fast_json_root_sets_single_pass_handles_nested_same_key_dups_escapes_and_syntax_errors() {
    use stury::model::cst::driver::ValueSpec;
    use stury::model::cst::layout::EditError;
    use stury::ops::edit::{BatchEditOp, EditOptions, EditSession, EditStep};

    let ops = [
        BatchEditOp::Set {
            path: &[EditStep::Key("version")],
            value: ValueSpec::Int(3),
        },
        BatchEditOp::Set {
            path: &[EditStep::Key("org")],
            value: ValueSpec::String("acme-v2".into()),
        },
    ];

    // 1. Nested object containing keys with the same names ("org", "version") must succeed in 1 pass.
    let nested_same =
        br#"{"org":"acme","version":2,"depts":[{"org":"nested","version":99,"s":"a\u0062c"}]}"#;
    let res = EditSession::try_fast_json_commit(nested_same, &ops, EditOptions::default())
        .expect("nested same-name keys")
        .expect("fast path should succeed");
    assert_eq!(
        core::str::from_utf8(&res.bytes).unwrap(),
        r#"{"org":"acme-v2","version":3,"depts":[{"org":"nested","version":99,"s":"a\u0062c"}]}"#
    );

    // 2. Duplicate root key AFTER a non-target subtree must fall back (`Ok(None)`), never corrupt.
    let dup_root = br#"{"org":"acme","version":2,"depts":[1,2,3],"org":"later"}"#;
    let dup_res = EditSession::try_fast_json_commit(dup_root, &ops, EditOptions::default())
        .expect("valid JSON");
    assert!(dup_res.is_none());

    // 3. Escaped root key (`\u006frg` == `org`) after target keys must fall back cleanly.
    let esc_root = br#"{"org":"acme","version":2,"depts":[1,2,3],"\u006frg":"later"}"#;
    let esc_res = EditSession::try_fast_json_commit(esc_root, &ops, EditOptions::default())
        .expect("valid JSON");
    assert!(esc_res.is_none());

    // 4. Invalid JSON inside a tail subtree or trailing garbage MUST still fail with SyntaxError.
    let bad_tail = br#"{"org":"acme","version":2,"depts":[1,2,tru]}"#;
    assert!(matches!(
        EditSession::try_fast_json_commit(bad_tail, &ops, EditOptions::default()),
        Err(EditError::SyntaxError)
    ));
    let trailing = br#"{"org":"acme","version":2,"depts":[]} garbage"#;
    assert!(matches!(
        EditSession::try_fast_json_commit(trailing, &ops, EditOptions::default()),
        Err(EditError::SyntaxError)
    ));
}

#[test]
fn merge_diff3_markers_render_native_yaml_and_toml() {
    let y_base = b"service:\n  image: api:v1\n  replicas: 2\n";
    let y_ours = b"service:\n  image: api:v2\n  replicas: 2\n";
    let y_theirs = b"service:\n  image: api:v3\n  replicas: 2\n";
    let opts = MergeOptions {
        strategy: ConflictStrategy::Markers,
        diff3: true,
        ..MergeOptions::default()
    };
    let MergeResult::Conflicts { output: y_out, .. } =
        merge_cst(y_base, y_ours, y_theirs, FormatId::Yaml, &opts).unwrap()
    else {
        panic!("expected YAML conflict");
    };
    let y_txt = core::str::from_utf8(&y_out).unwrap();
    assert!(
        y_txt.contains("<<<<<<< ours (/service/image)\n  image: api:v2\n||||||| base\n  image: api:v1\n=======\n  image: api:v3\n>>>>>>> theirs\n"),
        "expected native YAML conflict marker lines:\n{y_txt}"
    );

    let t_base = b"[server]\nport = 8080\n";
    let t_ours = b"[server]\nport = 8443\n";
    let t_theirs = b"[server]\nport = 9000\n";
    let MergeResult::Conflicts { output: t_out, .. } =
        merge_cst(t_base, t_ours, t_theirs, FormatId::Toml, &opts).unwrap()
    else {
        panic!("expected TOML conflict");
    };
    let t_txt = core::str::from_utf8(&t_out).unwrap();
    assert!(
        t_txt.contains("<<<<<<< ours (/server/port)\nport = 8443\n||||||| base\nport = 8080\n=======\nport = 9000\n>>>>>>> theirs\n"),
        "expected native TOML conflict marker lines:\n{t_txt}"
    );
}

#[test]
fn deep_diff_patch_merge_and_clone_survive_1mib_stack() {
    use stury::model::columnar::ScalarValue;
    use stury::ops::diff::{PatchOptions, diff_tapes, diff_values};

    fn build_nested_obj(depth: usize, leaf: DiffValue) -> DiffValue {
        let mut cur = leaf;
        for i in (0..depth).rev() {
            cur = DiffValue::Object(vec![(format!("k{}", i % 7), cur)]);
        }
        cur
    }

    fn build_nested_arr(depth: usize, leaf: DiffValue) -> DiffValue {
        let mut cur = leaf;
        for _ in 0..depth {
            cur = DiffValue::Array(vec![cur]);
        }
        cur
    }

    fn build_nested_scalar(depth: usize, leaf: ScalarValue) -> ScalarValue {
        let mut cur = leaf;
        for i in (0..depth).rev() {
            cur = ScalarValue::Struct(vec![(format!("k{}", i % 7).into_boxed_str(), cur)]);
        }
        cur
    }

    fn drop_scalar_iter(mut root: ScalarValue) {
        let mut stack = vec![core::mem::replace(&mut root, ScalarValue::Null)];
        while let Some(mut val) = stack.pop() {
            match &mut val {
                ScalarValue::List(xs) => stack.append(xs),
                ScalarValue::Struct(es) => stack.extend(es.drain(..).map(|(_, v)| v)),
                _ => {}
            }
        }
    }

    let depth = if cfg!(miri) { 128 } else { 5_500 };
    let res = std::thread::Builder::new()
        .stack_size(1024 * 1024)
        .spawn(move || {
            let a = build_nested_obj(depth, DiffValue::Int(1));
            let a_clone = a.clone();
            assert!(a.semantically_eq(&a_clone));
            drop(a_clone);

            let arr = build_nested_arr(depth, DiffValue::String(String::from("leaf")));
            let arr_clone = arr.clone();
            assert!(arr.semantically_eq(&arr_clone));
            drop(arr_clone);

            // Public `to_value_spec` enforces DEFAULT_MAX_DEPTH without overflowing stack.
            assert_eq!(a.to_value_spec(), Err(PatchError::DepthExceeded));

            let b = build_nested_obj(depth, DiffValue::Int(2));
            let dopts = DiffOptions {
                max_depth: depth + 16,
                detect_moves: false,
                ..DiffOptions::default()
            };
            let ops = diff_values(&a, &b, &dopts).unwrap();
            assert_eq!(ops.len(), 1);
            assert!(matches!(
                &ops[0],
                DiffOp::Replace {
                    value: DiffValue::Int(2),
                    ..
                }
            ));

            let popts = PatchOptions {
                max_depth: depth + 16,
                ..PatchOptions::default()
            };
            let patched = apply_patch_value_with_options(&a, &ops, &popts).unwrap();
            assert!(patched.semantically_eq(&b));

            let mopts = MergeOptions {
                max_depth: depth + 16,
                ..MergeOptions::default()
            };
            let (merged, conflicts) = merge_values(&a, &a, &b, &mopts).unwrap();
            assert!(conflicts.is_empty());
            assert!(merged.semantically_eq(&b));

            let mut tight = mopts;
            tight.max_depth = 16;
            assert_eq!(
                merge_values(&a, &a, &b, &tight),
                Err(MergeError::DepthExceeded)
            );

            drop_scalar_iter(a.to_scalar());
            let sv_a = build_nested_scalar(depth, ScalarValue::Int64(1));
            let sv_b = build_nested_scalar(depth, ScalarValue::Int64(2));
            let _ = DiffValue::from_scalar(&sv_a);
            let sops = diff_scalars(&sv_a, &sv_b, &dopts);
            drop_scalar_iter(sv_a);
            drop_scalar_iter(sv_b);
            assert_eq!(sops.unwrap().len(), 1);

            let mut ja = Vec::with_capacity(depth * 7 + 8);
            let mut jb = Vec::with_capacity(depth * 7 + 8);
            for i in 0..depth {
                let s = format!("{{\"k{}\":", i % 7);
                ja.extend_from_slice(s.as_bytes());
                jb.extend_from_slice(s.as_bytes());
            }
            ja.push(b'1');
            jb.push(b'2');
            for _ in 0..depth {
                ja.push(b'}');
                jb.push(b'}');
            }
            let po = stury::formats::json::ParseOptions {
                max_depth: depth + 16,
                ..Default::default()
            };
            let ta = stury::formats::json::build(&ja, po).unwrap();
            let tb = stury::formats::json::build(&jb, po).unwrap();
            let tops = diff_tapes(&ta, &tb, &dopts).unwrap();
            assert_eq!(tops.len(), 1);

            drop(a);
            drop(b);
            drop(arr);
            drop(patched);
            drop(merged);
        })
        .expect("spawn 1 MiB stack thread")
        .join();
    assert!(
        res.is_ok(),
        "deep diff/patch/merge/clone panicked or overflowed 1 MiB stack"
    );
}

#[test]
fn diff_scalars_enforces_max_depth_and_deep_merge_cst_survives_1mib_stack() {
    use stury::model::columnar::ScalarValue;

    // 1. `diff_scalars` must return DepthExceeded rather than truncating differing deep leaves.
    let s1 = ScalarValue::List(vec![ScalarValue::List(vec![ScalarValue::Int64(1)])]);
    let s2 = ScalarValue::List(vec![ScalarValue::List(vec![ScalarValue::Int64(2)])]);
    let tight_dopts = DiffOptions {
        max_depth: 1,
        ..DiffOptions::default()
    };
    assert_eq!(
        diff_scalars(&s1, &s2, &tight_dopts),
        Err(DiffError::DepthExceeded)
    );
    let ok_dopts = DiffOptions {
        max_depth: 2,
        ..DiffOptions::default()
    };
    assert_eq!(diff_scalars(&s1, &s2, &ok_dopts).unwrap().len(), 1);

    // 2. Deep `merge_cst` (exercising `CheckCtx::walk` duplicate-key/guard checks) + keyed-array
    //    merge + multi-conflict ordering on a 1 MiB stack.
    let depth = if cfg!(miri) { 32 } else { 5_000 };
    let res = std::thread::Builder::new()
        .stack_size(1024 * 1024)
        .spawn(move || {
            let wrap = |leaf: &str| {
                let mut out = String::with_capacity(depth * 7 + leaf.len());
                for _ in 0..depth {
                    out.push_str("{\"a\":");
                }
                out.push_str(leaf);
                for _ in 0..depth {
                    out.push('}');
                }
                out
            };
            let base = wrap("{\"x\":1,\"y\":2}");
            let ours = wrap("{\"x\":10,\"y\":2}");
            let theirs = wrap("{\"x\":1,\"y\":20}");
            let mopts = MergeOptions {
                max_depth: depth + 16,
                guard_duplicate_keys: true,
                guard_yaml_anchors: true,
                ..MergeOptions::default()
            };
            let MergeResult::Clean(out) = merge_cst(
                base.as_bytes(),
                ours.as_bytes(),
                theirs.as_bytes(),
                FormatId::Json,
                &mopts,
            )
            .unwrap() else {
                panic!("expected clean deep merge_cst");
            };
            let out_s = core::str::from_utf8(&out).unwrap();
            assert!(out_s.contains("\"x\":10") && out_s.contains("\"y\":20"));

            // Duplicate key at deep leaf triggers DuplicateKey guard via iterative `CheckCtx::walk`.
            let dup = wrap("{\"x\":1,\"x\":2}");
            assert!(matches!(
                merge_cst(
                    dup.as_bytes(),
                    ours.as_bytes(),
                    theirs.as_bytes(),
                    FormatId::Json,
                    &mopts
                ),
                Err(MergeError::DuplicateKey { .. })
            ));

            // Keyed-array merge preserves exact multi-conflict order across nested items and tail.
            let mk_arr = |items: Vec<DiffValue>| DiffValue::Array(items);
            let row = |id: i64, v: i64| {
                DiffValue::Object(vec![
                    ("id".into(), DiffValue::Int(id)),
                    ("v".into(), DiffValue::Int(v)),
                ])
            };
            let kb = mk_arr(vec![row(1, 10), row(2, 20), row(3, 30)]);
            let ko = mk_arr(vec![row(1, 11), row(2, 21), row(4, 40)]);
            let kt = mk_arr(vec![row(1, 12), row(3, 31), row(4, 41), row(5, 50)]);
            let kopts = MergeOptions {
                array_key: Some("id"),
                ..MergeOptions::default()
            };
            let (_, cs) = merge_values(&kb, &ko, &kt, &kopts).unwrap();
            let kinds: Vec<(String, ConflictKind)> =
                cs.into_iter().map(|c| (c.path, c.kind)).collect();
            assert_eq!(
                kinds,
                vec![
                    ("/0/v".into(), ConflictKind::ModifyModify),
                    ("/1".into(), ConflictKind::DeleteModify),
                    ("/2".into(), ConflictKind::AddAdd),
                    ("/2".into(), ConflictKind::DeleteModify),
                ]
            );
        })
        .expect("spawn 1 MiB stack thread")
        .join();
    assert!(
        res.is_ok(),
        "deep merge_cst/keyed test failed or overflowed 1 MiB stack"
    );
}

#[test]
fn columnar_diff_cross_unit_timestamps_and_reordered_duplicate_struct_fields() {
    use stury::model::columnar::TimeUnit;

    let make_batch = |c0: ColumnVector<'static>, c1: ColumnVector<'static>| {
        let len = c0.len();
        VectorBatch::dense(vec![c0, c1], len, 0)
    };
    let opts = ColumnarDiffOptions::default();

    // 1. Cross-unit Timestamp64 equality (Second vs Millisecond vs Nanosecond), both key and value.
    let ts_col = |unit: TimeUnit, v: i64| {
        ColumnVector::new(
            LogicalType::Timestamp64 { unit, tz_id: 0 },
            ColumnData::FlatI64(vec![v]),
        )
    };

    let b_s = make_batch(ts_col(TimeUnit::Second, 42), ts_col(TimeUnit::Second, 100));
    let b_ms = make_batch(
        ts_col(TimeUnit::Millisecond, 42_000),
        ts_col(TimeUnit::Millisecond, 100_000),
    );
    let b_ns = make_batch(
        ts_col(TimeUnit::Nanosecond, 42_000_000_000),
        ts_col(TimeUnit::Nanosecond, 100_000_000_000),
    );
    for (l, r) in [(&b_s, &b_ms), (&b_ms, &b_ns), (&b_s, &b_ns)] {
        let res = diff_batches_with_options(
            std::slice::from_ref(l),
            std::slice::from_ref(r),
            &[0],
            &opts,
        )
        .unwrap();
        assert_eq!(res.unchanged, 1);
        assert!(res.added.is_empty() && res.removed.is_empty() && res.modified.is_empty());
    }
    let b_ms_diff = make_batch(
        ts_col(TimeUnit::Millisecond, 42_000),
        ts_col(TimeUnit::Millisecond, 100_001),
    );
    let res =
        diff_batches_with_options(std::slice::from_ref(&b_s), &[b_ms_diff], &[0], &opts).unwrap();
    assert_eq!(res.unchanged, 0);
    assert_eq!(res.modified.len(), 1);
    assert_eq!(res.modified[0].changed_columns, vec![1]);

    // 2. Reordered Struct columns with duplicate field names compare value slices per key in order.
    let make_struct_col = |fields: Vec<(&str, i64)>| {
        let ty_fields: Vec<(Box<str>, LogicalType)> = fields
            .iter()
            .map(|(k, _)| (Box::from(*k), LogicalType::Int64))
            .collect();
        let data_fields: Vec<(Box<str>, ColumnVector<'static>)> = fields
            .into_iter()
            .map(|(k, v)| (Box::from(k), col_i64(vec![v])))
            .collect();
        ColumnVector::new(
            LogicalType::Struct(ty_fields.into()),
            ColumnData::Struct {
                fields: data_fields,
                len: 1,
            },
        )
    };

    let s_eq_l = make_batch(
        col_i64(vec![1]),
        make_struct_col(vec![("a", 10), ("b", 20), ("a", 30)]),
    );
    let s_eq_r = make_batch(
        col_i64(vec![1]),
        make_struct_col(vec![("b", 20), ("a", 10), ("a", 30)]),
    );
    let eq_res =
        diff_batches_with_options(std::slice::from_ref(&s_eq_l), &[s_eq_r], &[0], &opts).unwrap();
    assert_eq!(eq_res.unchanged, 1);
    assert!(eq_res.modified.is_empty());

    for bad_fields in [
        // Swapping the order of duplicate `"a"` values makes them unequal.
        vec![("b", 20), ("a", 30), ("a", 10)],
        // Same total length (3) but different per-key multiplicity (`a`: 2 vs 1, `b`: 1 vs 2).
        vec![("b", 20), ("a", 10), ("b", 30)],
        // Different total field count (3 vs 2).
        vec![("a", 10), ("b", 20)],
    ] {
        let r = make_batch(col_i64(vec![1]), make_struct_col(bad_fields));
        let diff_res =
            diff_batches_with_options(std::slice::from_ref(&s_eq_l), &[r], &[0], &opts).unwrap();
        assert_eq!(diff_res.unchanged, 0);
        assert_eq!(diff_res.modified.len(), 1);
        assert_eq!(diff_res.modified[0].changed_columns, vec![1]);
    }
}
