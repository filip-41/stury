//! Unit and regression tests for `formats::logfmt::table`.

use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use super::super::clf::{DetectedLogFormat, sniff_log_format};
use super::super::parse::RawValSpan;
use super::super::{LogfmtMode, LogfmtOptions};
use super::morsel::*;
use super::project::*;
use super::schema::*;
use super::*;
use crate::host::{CancelToken, Executor, InlineExecutor, NeverCancel, ReadAt};
use crate::model::SourceErrorKind;
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, CmpOp, ColumnData, LogicalType, OwnedBatch, PredicateOp,
    ScalarValue, ScanPredicate,
};
use crate::model::format::Duplicates;

#[test]
fn adaptive_table_reordered_drift_dups_and_large_ints() {
    let input = concat!(
        "host=web-01 status=200 msg=short latency=1.5\n",
        "status=404 host=very-long-hostname-over-12-bytes.example.com msg=\"hello world from logfmt\"\n",
        "host=web-02 status=9007199254740993 latency=2\n",
        "host=web-03 status=200 status=500 extra=true\n",
        "host=web-04 status=bad latency=3.25\n",
    )
    .as_bytes();
    let res = read_logfmt_table_batches(input, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.names, vec!["host", "status", "msg", "latency", "extra"]);
    assert_eq!(res.schema[0], LogicalType::Utf8);
    assert_eq!(res.schema[1], LogicalType::Variant);
    assert_eq!(res.schema[2], LogicalType::Utf8);
    assert_eq!(res.schema[3], LogicalType::Float64);
    assert_eq!(res.schema[4], LogicalType::Bool);
    assert_eq!(res.batches.len(), 1);
    let b = &res.batches[0];
    assert_eq!(b.raw_len, 5);
    assert_eq!(
        b.columns[1].slice_row_typed_scalar(3),
        ScalarValue::Int64(500)
    );
    assert_eq!(
        b.columns[1].slice_row_typed_scalar(4),
        ScalarValue::Utf8(String::from("bad"))
    );
    assert_eq!(
        b.columns[2].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("hello world from logfmt"))
    );
    assert_eq!(b.columns[2].slice_row_typed_scalar(2), ScalarValue::Null);
    assert_eq!(
        b.columns[4].slice_row_typed_scalar(3),
        ScalarValue::Bool(true)
    );
}

#[test]
fn adaptive_table_cross_batch_reconciliation_and_gt_2p53() {
    let mut buf = Vec::new();
    for i in 0..BATCH_SIZE {
        let s = alloc::format!("k=row-{i:05} n=9007199254740993\n");
        buf.extend_from_slice(s.as_bytes());
    }
    buf.extend_from_slice(b"k=last n=1.5 extra=ok\n");
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.batches.len(), 2);
    assert_eq!(
        res.schema,
        vec![LogicalType::Utf8, LogicalType::Variant, LogicalType::Utf8]
    );
    assert_eq!(res.batches[0].columns.len(), 3);
    assert_eq!(res.batches[0].columns[1].logical_type, LogicalType::Variant);
    assert_eq!(
        res.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(9_007_199_254_740_993)
    );
    assert_eq!(
        res.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Null
    );
    assert_eq!(
        res.batches[1].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("ok"))
    );
}

#[test]
fn adaptive_table_cross_batch_gt_2p53_preserves_int64_in_next_batch() {
    let mut buf = Vec::new();
    for i in 0..BATCH_SIZE {
        let s = alloc::format!("k=row-{i:05} n=9007199254740993\n");
        buf.extend_from_slice(s.as_bytes());
    }
    buf.extend_from_slice(b"k=b1-0 n=1\nk=b1-1 n=1.5\n");
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.batches.len(), 2);
    assert_eq!(res.schema, vec![LogicalType::Utf8, LogicalType::Variant]);
    assert_eq!(
        res.batches[1].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        res.batches[1].columns[1].slice_row_typed_scalar(1),
        ScalarValue::Float64(1.5)
    );
}

#[test]
fn adaptive_table_within_batch_i64_f64_variant_preserves_exact_types() {
    let input_i64_first = b"n=1\nn=1.5\nn=bad\n";
    let res1 =
        read_logfmt_table_batches(input_i64_first, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res1.schema, vec![LogicalType::Variant]);
    assert_eq!(
        res1.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        res1.batches[0].columns[0].slice_row_typed_scalar(1),
        ScalarValue::Float64(1.5)
    );
    assert_eq!(
        res1.batches[0].columns[0].slice_row_typed_scalar(2),
        ScalarValue::Utf8(String::from("bad"))
    );

    let input_f64_first = b"n=1.5\nn=2\nn=bad\n";
    let res2 =
        read_logfmt_table_batches(input_f64_first, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res2.schema, vec![LogicalType::Variant]);
    assert_eq!(
        res2.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Float64(1.5)
    );
    assert_eq!(
        res2.batches[0].columns[0].slice_row_typed_scalar(1),
        ScalarValue::Int64(2)
    );
    assert_eq!(
        res2.batches[0].columns[0].slice_row_typed_scalar(2),
        ScalarValue::Utf8(String::from("bad"))
    );

    let input_dup = b"n=1 n=1.5\nn=1.5 n=2\nn=bad\n";
    let res3 =
        read_logfmt_table_batches(input_dup, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(
        res3.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Float64(1.5)
    );
    assert_eq!(
        res3.batches[0].columns[0].slice_row_typed_scalar(1),
        ScalarValue::Int64(2)
    );
}

#[test]
fn adaptive_table_row0_null_then_value_omits_validity_bitmap() {
    let input = b"a=null a=1\na=2\n";
    let res = read_logfmt_table_batches(input, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.schema, vec![LogicalType::Int64]);
    assert!(res.batches[0].columns[0].validity().is_none());
    assert_eq!(
        res.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        res.batches[0].columns[0].slice_row_typed_scalar(1),
        ScalarValue::Int64(2)
    );
}

#[test]
fn hoisted_auto_sniff_w3c_clf_and_logfmt() {
    // W3C `#Date:`/`#Version:` comment headers must be skipped so real CLF data lines sniff properly.
    let w3c_clf = concat!(
        "#Version: 1.0\n",
        "#Date: 2026-12-28\n",
        "192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] \"GET /index.html HTTP/1.1\" 200 123\n",
    )
    .as_bytes();
    assert_eq!(
        sniff_log_format(w3c_clf, LogfmtMode::Auto, true),
        DetectedLogFormat::ApacheClf
    );
    // Combined CLF with `=` inside quoted query string, referer, and user-agent MUST vote ApacheClf.
    let clf = br#"192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] "GET /search?q=a=b&status=500 HTTP/1.1" 200 4120 "https://example.com/?hl=en" "Mozilla/5.0 (bot=1)""#;
    assert_eq!(
        sniff_log_format(clf, LogfmtMode::Auto, true),
        DetectedLogFormat::ApacheClf
    );
    // Logfmt containing quoted CLF timestamp MUST vote Logfmt.
    let lf = br#"ts="[28/Dec/2026:21:18:05 +0100]" req="GET / HTTP/1.1" status=200"#;
    assert_eq!(
        sniff_log_format(lf, LogfmtMode::Auto, true),
        DetectedLogFormat::Logfmt
    );
}

#[cfg(feature = "std")]
#[test]
fn parallel_morsel_matches_single_thread_and_handles_drift() {
    let mut buf = Vec::new();
    let total_rows = 4000usize;
    for i in 0..total_rows {
        let st = if i % 10 == 0 { 502 } else { 200 };
        let extra = if i == 3500 { " extra=boom" } else { "" };
        // Cross-morsel drift columns:
        // - `f64_var`: early morsels have Int64 + Float64 (`FlatF64` with `was_int`), late morsel drifts to Utf8 -> Variant.
        // - `big_i64_f64`: early morsels have Int64(>2^53), late morsel drifts to Float64 -> Variant.
        // - `f64_big_i64`: early morsels have Int64(<=2^53) + Float64 (`FlatF64` with `was_int`), late morsel has Int64(>2^53) -> Variant.
        // - `iu_utf8`: early morsels have Int64 + UInt64 (`FlatI128 Decimal(20, 0)`), late morsel drifts to Utf8 -> Variant.
        // - `iu_f64`: early morsels have Int64 + UInt64 (`FlatI128 Decimal(20, 0)`), late morsel drifts to Float64 -> Variant.
        let f64_var = if i == 3800 {
            "bad"
        } else if i % 2 == 0 {
            "1"
        } else {
            "1.5"
        };
        let big_i64_f64 = if i == 3800 { "2.5" } else { "9007199254740993" };
        let f64_big_i64 = if i == 3800 {
            "9007199254740993"
        } else if i % 2 == 0 {
            "3"
        } else {
            "3.25"
        };
        let iu_utf8 = if i == 3800 {
            "oops"
        } else if i % 3 == 0 {
            "-7"
        } else if i % 3 == 1 {
            "18446744073709551615"
        } else {
            "null"
        };
        let iu_f64 = if i == 3800 {
            "4.5"
        } else if i % 2 == 0 {
            "-9"
        } else {
            "18446744073709551614"
        };
        let s = alloc::format!(
            "ts=2026-06-15T12:00:{:02}Z level=info service=gateway region=us-east status={st} ms={} f64_var={f64_var} big_i64_f64={big_i64_f64} f64_big_i64={f64_big_i64} iu_utf8={iu_utf8} iu_f64={iu_f64}{extra} msg=\"req {i}\"\n",
            i % 60,
            i % 950
        );
        buf.extend_from_slice(s.as_bytes());
    }
    assert!(
        build_morsel_ranges(&buf, 4).len() >= 3,
        "test input must span >=3 morsels"
    );
    let single = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    let pool = crate::host::ThreadPoolExecutor::new(4);
    let par =
        read_logfmt_table_batches_parallel(&buf, LogfmtOptions::default(), &pool, &NeverCancel)
            .unwrap();
    assert_eq!(single.names, par.names);
    assert_eq!(single.schema, par.schema);
    let sum_rows = |r: &LogfmtTableResult| r.batches.iter().map(|b| b.raw_len).sum::<usize>();
    assert_eq!(sum_rows(&single), total_rows);
    assert_eq!(sum_rows(&par), total_rows);

    let flatten_col = |r: &LogfmtTableResult, ci: usize| -> Vec<ScalarValue> {
        let mut out = Vec::new();
        for b in &r.batches {
            for row in 0..b.raw_len {
                out.push(b.columns[ci].slice_row_typed_scalar(row));
            }
        }
        out
    };
    for ci in 0..single.names.len() {
        assert_eq!(flatten_col(&single, ci), flatten_col(&par, ci), "col {ci}");
    }

    // Verify exact Variant tags for every cross-morsel drift column: `Int64` rows must decode
    // as `ScalarValue::Int64` (never `Decimal128`), and `UInt64 > i64::MAX` rows must match
    // Parquet VARIANT's `Decimal16` (`Decimal128 { precision: 38, scale: 0 }`) identically to
    // single-batch.
    for col_name in ["f64_var", "big_i64_f64", "f64_big_i64", "iu_utf8", "iu_f64"] {
        let ci = par.names.iter().position(|n| n == col_name).unwrap();
        assert_eq!(
            par.schema[ci],
            LogicalType::Variant,
            "column {col_name} must widen to Variant"
        );
        let vals = flatten_col(&par, ci);
        assert!(
            !vals.iter().any(|v| matches!(
                v,
                ScalarValue::Decimal128 { value, .. } if i64::try_from(*value).is_ok()
            )),
            "column {col_name} must never emit Decimal128 for i64-range integers in Variant"
        );
    }
    let ci_f64_var = par.names.iter().position(|n| n == "f64_var").unwrap();
    let v_f64_var = flatten_col(&par, ci_f64_var);
    assert_eq!(v_f64_var[0], ScalarValue::Int64(1));
    assert_eq!(v_f64_var[1], ScalarValue::Float64(1.5));
    assert_eq!(v_f64_var[3800], ScalarValue::Utf8(String::from("bad")));

    let ci_big = par.names.iter().position(|n| n == "big_i64_f64").unwrap();
    let v_big = flatten_col(&par, ci_big);
    assert_eq!(v_big[0], ScalarValue::Int64(9_007_199_254_740_993));
    assert_eq!(v_big[3800], ScalarValue::Float64(2.5));

    let ci_f64_big = par.names.iter().position(|n| n == "f64_big_i64").unwrap();
    let v_f64_big = flatten_col(&par, ci_f64_big);
    assert_eq!(v_f64_big[0], ScalarValue::Int64(3));
    assert_eq!(v_f64_big[1], ScalarValue::Float64(3.25));
    assert_eq!(v_f64_big[3800], ScalarValue::Int64(9_007_199_254_740_993));

    let ci_iu_utf8 = par.names.iter().position(|n| n == "iu_utf8").unwrap();
    let v_iu_utf8 = flatten_col(&par, ci_iu_utf8);
    assert_eq!(v_iu_utf8[0], ScalarValue::Int64(-7));
    assert_eq!(
        v_iu_utf8[1],
        ScalarValue::Decimal128 {
            value: i128::from(u64::MAX),
            precision: 38,
            scale: 0,
        }
    );
    assert_eq!(v_iu_utf8[2], ScalarValue::Null);
    assert_eq!(v_iu_utf8[3800], ScalarValue::Utf8(String::from("oops")));

    let ci_iu_f64 = par.names.iter().position(|n| n == "iu_f64").unwrap();
    let v_iu_f64 = flatten_col(&par, ci_iu_f64);
    assert_eq!(v_iu_f64[0], ScalarValue::Int64(-9));
    assert_eq!(
        v_iu_f64[1],
        ScalarValue::Decimal128 {
            value: i128::from(u64::MAX - 1),
            precision: 38,
            scale: 0,
        }
    );
    assert_eq!(v_iu_f64[3800], ScalarValue::Float64(4.5));
}

#[test]
fn raw_byte_projection_pushdown_dups_and_escaped_fallback() {
    struct SliceRa(Arc<[u8]>);
    impl ReadAt for SliceRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = off as usize;
            buf.copy_from_slice(&self.0[s..s + buf.len()]);
            Ok(())
        }
        fn as_slice(&self) -> Option<&[u8]> {
            Some(&self.0)
        }
    }
    let data = concat!(
        "host=a status=500 msg=\"ok\" status=200\n",
        "host=b status=200 msg=\"err \\\"quoted\\\"\" status=503\n",
        "host=c status=502 msg=\"escaped \\\"drop\\\"\" extra=1\n",
        "host=d status=200 msg=\"escaped \\\"skip\\\"\"\n",
    );
    let ra: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(data.as_bytes())));
    let pred = vec![ScanPredicate {
        col: 1,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    }];
    // Duplicates::Last: row 0 -> status=200 (drop), row 1 -> 503 (keep), row 2 -> 502 (keep), row 3 -> 200 (drop).
    let r_last = LogfmtProjectedReader::new(
        Arc::clone(&ra),
        LogfmtOptions::default(),
        vec![String::from("host"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        pred.clone(),
        None,
    );
    assert!(r_last.pushes_raw_predicates());
    let mut c = r_last.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
    assert_eq!(b.raw_len, 2);
    assert_eq!(
        b.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("b"))
    );
    assert_eq!(
        b.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(503)
    );
    assert_eq!(
        b.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("c"))
    );
    assert_eq!(
        b.columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int64(502)
    );
    assert!(!c.next_batch(&mut b, &NeverCancel).unwrap());

    // Duplicates::First: row 0 -> status=500 (keep), row 1 -> 200 (drop), row 2 -> 502 (keep), row 3 -> 200 (drop).
    let r_first = LogfmtProjectedReader::new(
        ra,
        LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        },
        vec![String::from("host"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        pred,
        None,
    );
    assert!(r_first.pushes_raw_predicates());
    let mut c2 = r_first.new_cursor();
    let mut b2 = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c2.next_batch(&mut b2, &NeverCancel).unwrap());
    assert_eq!(b2.raw_len, 2);
    assert_eq!(
        b2.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("a"))
    );
    assert_eq!(
        b2.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(500)
    );
    assert_eq!(
        b2.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("c"))
    );
    assert_eq!(
        b2.columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int64(502)
    );
    assert!(!c2.next_batch(&mut b2, &NeverCancel).unwrap());
}

struct VecRa(Arc<[u8]>, bool);
impl ReadAt for VecRa {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }
    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
        let s = off as usize;
        buf.copy_from_slice(&self.0[s..s + buf.len()]);
        Ok(())
    }
    fn as_slice(&self) -> Option<&[u8]> {
        self.1.then_some(&self.0)
    }
}

#[test]
fn dup_key_last_wins_type_and_clf_avoids_phantom_cols() {
    let dup1 = b"a=bad a=1\na=2\n";
    let r1 = read_logfmt_table_batches(dup1, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(r1.schema, vec![LogicalType::Int64]);
    assert_eq!(
        r1.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );

    let dup2 = b"a=9007199254740993 a=1\na=1.5\n";
    let r2 = read_logfmt_table_batches(dup2, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(r2.schema, vec![LogicalType::Float64]);

    let mixed = concat!(
        "host=web status=200\n",
        "127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] \"GET /a HTTP/1.1\" 200 100\n",
    )
    .as_bytes();
    let rm = read_logfmt_table_batches(mixed, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert!(!rm.names.iter().any(|n| n == "127.0.0.1" || n == "frank"));
    assert!(rm.names.iter().any(|n| n == "method"));
}

#[test]
fn cross_batch_i64_f64_variant_preserves_scalar_tags() {
    let mut buf = Vec::new();
    buf.extend_from_slice(b"n=1\nn=1.5\n");
    for _ in 2..BATCH_SIZE {
        buf.extend_from_slice(b"n=2\n");
    }
    buf.extend_from_slice(b"n=bad\n");
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.batches.len(), 2);
    assert_eq!(res.schema, vec![LogicalType::Variant]);
    assert_eq!(
        res.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        res.batches[0].columns[0].slice_row_typed_scalar(1),
        ScalarValue::Float64(1.5)
    );
    assert_eq!(
        res.batches[1].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("bad"))
    );
}

#[test]
fn duplicates_first_validates_malformed_tail_unvisited_drift_and_quoted_tab() {
    let pred = vec![ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    }];
    let opts_first = LogfmtOptions {
        duplicates: Duplicates::First,
        ..Default::default()
    };
    let bad_tails: &[&[u8]] = &[
        b"status=200 =bad\n",
        b"status=200 k=\"unterm\n",
        br#"status=200 k="bad\q""#,
        b"status=200 k=a\"b\n",
        b"status=200 k=\xFF\n",
        b"status=200 k=\"a\tb\"\n",
    ];
    for &input in bad_tails {
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(input), true));
        let r = LogfmtProjectedReader::new(
            ra,
            opts_first,
            vec![String::from("status")],
            vec![LogicalType::Int64],
            pred.clone(),
            None,
        );
        let mut c = r.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(
            c.next_batch(&mut b, &NeverCancel).is_err(),
            "expected error for {input:?}"
        );
    }

    // Unvisited projected key drift on a rejected row under Duplicates::First MUST error.
    let drift_on_reject = b"status=200 count=oops\n";
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(drift_on_reject.as_slice()), true));
    let r = LogfmtProjectedReader::new(
        ra,
        opts_first,
        vec![String::from("status"), String::from("count")],
        vec![LogicalType::Int64, LogicalType::Int64],
        pred.clone(),
        None,
    );
    let mut c = r.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert_eq!(
        c.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
        SourceErrorKind::TypeMismatch
    );

    // Early `validate_only` once `dropped && (seen_bits & typed_col_mask) == typed_col_mask`:
    // (a) `typed_col_mask == 0` (all Utf8): switches immediately on drop and still validates tail;
    // (b) partial `typed_col_mask`: waits for remaining typed cols (catching drift after Utf8)
    //     and still rejects malformed tails once all typed cols are seen.
    let utf8_pred = vec![ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8(String::from("error"))),
    }];
    let r_utf8_ok = LogfmtProjectedReader::new(
        Arc::new(VecRa(
            Arc::from(b"level=info msg=drop\nlevel=error msg=keep\n".as_slice()),
            true,
        )),
        opts_first,
        vec![String::from("level"), String::from("msg")],
        vec![LogicalType::Utf8, LogicalType::Utf8],
        utf8_pred.clone(),
        None,
    );
    let mut c = r_utf8_ok.new_cursor();
    assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
    assert_eq!(b.raw_len, 1);
    assert_eq!(
        b.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("keep"))
    );
    assert!(!c.next_batch(&mut b, &NeverCancel).unwrap());

    let r_utf8_bad = LogfmtProjectedReader::new(
        Arc::new(VecRa(
            Arc::from(br#"level=info msg="bad\q""#.as_slice()),
            true,
        )),
        opts_first,
        vec![String::from("level"), String::from("msg")],
        vec![LogicalType::Utf8, LogicalType::Utf8],
        utf8_pred,
        None,
    );
    let mut c = r_utf8_bad.new_cursor();
    assert!(c.next_batch(&mut b, &NeverCancel).is_err());

    let r_mixed_drift = LogfmtProjectedReader::new(
        Arc::new(VecRa(
            Arc::from(b"status=200 msg=ignored count=oops\n".as_slice()),
            true,
        )),
        opts_first,
        vec![
            String::from("status"),
            String::from("msg"),
            String::from("count"),
        ],
        vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Int64],
        pred.clone(),
        None,
    );
    let mut c = r_mixed_drift.new_cursor();
    assert_eq!(
        c.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
        SourceErrorKind::TypeMismatch
    );

    let r_mixed_bad = LogfmtProjectedReader::new(
        Arc::new(VecRa(
            Arc::from(br#"status=200 count=1 msg="bad\q""#.as_slice()),
            true,
        )),
        opts_first,
        vec![
            String::from("status"),
            String::from("count"),
            String::from("msg"),
        ],
        vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
        pred,
        None,
    );
    let mut c = r_mixed_bad.new_cursor();
    assert!(c.next_batch(&mut b, &NeverCancel).is_err());

    // Raw tab inside quotes must also fail full table decode.
    assert!(
        read_logfmt_table_batches(b"k=\"a\tb\"\n", LogfmtOptions::default(), &NeverCancel).is_err()
    );
}

#[test]
fn bare_utf8_pred_int64_drift_non_slice_clf_and_max_rows() {
    // Bare key must match Utf8 Eq/Prefix "true".
    let bare = b"flag host=a\nflag=false host=b\nflag=true host=c\n";
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(bare.as_slice()), true));
    let r_eq = LogfmtProjectedReader::new(
        Arc::clone(&ra),
        LogfmtOptions::default(),
        vec![String::from("flag"), String::from("host")],
        vec![LogicalType::Utf8, LogicalType::Utf8],
        vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8(String::from("true"))),
        }],
        None,
    );
    let mut c = r_eq.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
    assert_eq!(b.raw_len, 2);

    let r_pfx = LogfmtProjectedReader::new(
        ra,
        LogfmtOptions::default(),
        vec![String::from("flag"), String::from("host")],
        vec![LogicalType::Utf8, LogicalType::Utf8],
        vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Prefix(String::from("tr")),
        }],
        None,
    );
    let mut c = r_pfx.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
    assert_eq!(b.raw_len, 2);

    // Int64 drift under pushed predicate MUST raise TypeMismatch consistently.
    let i_pred = vec![ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    }];
    for bad_int in [
        b"status=+200\n".as_slice(),
        b"status=007\n",
        b"status=\"bad\"\n",
        b"status\n",
    ] {
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(bad_int), true));
        let r = LogfmtProjectedReader::new(
            ra,
            LogfmtOptions::default(),
            vec![String::from("status")],
            vec![LogicalType::Int64],
            i_pred.clone(),
            None,
        );
        let mut c = r.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert_eq!(
            c.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
            SourceErrorKind::TypeMismatch,
            "expected TypeMismatch for {bad_int:?}"
        );
    }

    // Non-slice ReadAt with >4 KiB '#' comment header followed by CLF data line.
    let mut clf_commented = Vec::new();
    while clf_commented.len() < 4500 {
        clf_commented.extend_from_slice(b"# comment header line padding for sniffing\n");
    }
    clf_commented.extend_from_slice(
        br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
    );
    clf_commented.push(b'\n');
    let ra_ns: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(clf_commented), false));
    let r_ns = LogfmtProjectedReader::new(
        ra_ns,
        LogfmtOptions::default(),
        vec![String::from("method"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        Vec::new(),
        None,
    );
    assert_eq!(r_ns.detected, DetectedLogFormat::ApacheClf);
    let mut c = r_ns.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
    assert_eq!(b.raw_len, 1);
    assert_eq!(
        b.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("GET"))
    );

    // `max_rows` caps pre-filter scanned rows identically with or without raw pushdown.
    let data = b"status=200\nstatus=200\nstatus=500\nstatus=503\n";
    let ra_m: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_slice()), true));
    let r_m = LogfmtProjectedReader::new(
        ra_m,
        LogfmtOptions::default(),
        vec![String::from("status")],
        vec![LogicalType::Int64],
        i_pred,
        Some(2),
    );
    assert!(r_m.pushes_raw_predicates());
    let mut cm = r_m.new_cursor();
    let mut bm = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(!cm.next_batch(&mut bm, &NeverCancel).unwrap());
}

#[test]
fn crlf_lines_succeed_and_standalone_cr_errors_through_funnel() {
    let mut crlf = Vec::new();
    for i in 0..100 {
        crlf.extend_from_slice(alloc::format!("a={i} b=ok\r\n").as_bytes());
    }
    let res = read_logfmt_table_batches(&crlf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.batches[0].raw_len, 100);
    for bad in [
        b"a=1\rb=2\n".as_slice(),
        b"\r \n",
        b"\r\r\n",
        b"\r# comment\n",
    ] {
        assert!(
            read_logfmt_table_batches(bad, LogfmtOptions::default(), &NeverCancel).is_err(),
            "expected error for {bad:?}"
        );
    }
    // `   \r` + 61 spaces + `a=1\n` crossing a 64-byte block boundary.
    let mut cross = Vec::new();
    cross.extend_from_slice(b"   \r");
    cross.extend_from_slice(&[b' '; 61]);
    cross.extend_from_slice(b"a=1\n");
    assert!(read_logfmt_table_batches(&cross, LogfmtOptions::default(), &NeverCancel).is_err());
}

#[test]
fn comment_odd_quote_ending_block_preserves_following_eof_record() {
    let mut buf = Vec::new();
    buf.extend_from_slice(b"# \"");
    buf.resize(63, b'x');
    buf.push(b'\n');
    buf.extend_from_slice(b"a=1 b=2");
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.names, vec!["a", "b"]);
    assert_eq!(res.batches[0].raw_len, 1);
    assert_eq!(
        res.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        res.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(2)
    );
}

#[test]
fn read_at_sniff_waits_for_complete_line_past_4kib() {
    let mut buf = Vec::new();
    while buf.len() + 49 < 4070 {
        buf.extend_from_slice(b"# comment header padding line for sniff boundary\n");
    }
    buf.push(b'#');
    while buf.len() < 4069 {
        buf.push(b' ');
    }
    buf.push(b'\n');
    assert_eq!(buf.len(), 4070);
    // CLF line starts at 4070 and straddles byte 4096.
    buf.extend_from_slice(
        br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
    );
    buf.push(b'\n');
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(buf), false));
    let r = LogfmtProjectedReader::new(
        ra,
        LogfmtOptions::default(),
        vec![String::from("method"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        Vec::new(),
        None,
    );
    assert_eq!(r.detected, DetectedLogFormat::ApacheClf);
}

#[test]
fn duplicates_null_overwrites_earlier_non_null_in_projected_reader() {
    let data = b"a=42 a=null\n";
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_slice()), true));
    for dup in [Duplicates::All, Duplicates::Last] {
        let r = LogfmtProjectedReader::new(
            Arc::clone(&ra),
            LogfmtOptions {
                duplicates: dup,
                ..Default::default()
            },
            vec![String::from("a")],
            vec![LogicalType::Int64],
            Vec::new(),
            None,
        );
        let mut c = r.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
        assert_eq!(b.columns[0].slice_row_typed_scalar(0), ScalarValue::Null);
    }
}

#[test]
fn budget_denial_returns_out_of_memory() {
    struct DenyBudget;
    impl BudgetAccount for DenyBudget {
        fn try_reserve(&self, _bytes: usize) -> bool {
            false
        }
        fn release(&self, _bytes: usize) {}
    }

    let input = b"msg=this_is_longer_than_twelve_bytes_for_pack\n";
    let budget: Arc<dyn BudgetAccount> = Arc::new(DenyBudget);

    let err = read_logfmt_table_batches_parallel_with_budget(
        input,
        LogfmtOptions::default(),
        Some(Arc::clone(&budget)),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap_err();
    assert_eq!(err.kind, SourceErrorKind::OutOfMemory);

    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(input.as_slice()), true));
    let r = LogfmtProjectedReader::new(
        ra,
        LogfmtOptions::default(),
        vec![String::from("msg")],
        vec![LogicalType::Utf8],
        Vec::new(),
        None,
    )
    .with_budget(Some(budget));
    let mut c = r.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert_eq!(
        c.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
        SourceErrorKind::OutOfMemory
    );
}

#[test]
fn projected_reader_parses_gt_u64_max_integer_as_f64() {
    let data = b"x=100000000000000000000\n";
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_slice()), true));
    let r = LogfmtProjectedReader::new(
        ra,
        LogfmtOptions::default(),
        vec![String::from("x")],
        vec![LogicalType::Float64],
        Vec::new(),
        None,
    );
    let mut c = r.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
    assert_eq!(
        b.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Float64(1e20)
    );
}

#[test]
fn double_bom_sniff_consistent_across_slice_and_read_at() {
    use crate::formats::logfmt::parse::stream_logfmt_zero_dom_with_bom;
    use crate::model::{DemandSink, NodeKind, NodeRole, SinkAction};

    // With a leading `#k=v` after double BOM, pre-stripping twice skips `#k=v` as a comment
    // and votes `ApacheClf`; stripping exactly once keeps `\xEF\xBB\xBF#k=v` as logfmt.
    let double_bom =
        b"\xEF\xBB\xBF\xEF\xBB\xBF#k=v\n192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] \"GET / HTTP/1.1\" 200 1\n";
    let opts = LogfmtOptions::default();

    // Both slice and ReadAt paths must strip exactly one BOM during sniffing.
    let r_slice = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(double_bom.as_slice()), true)),
        opts,
        Vec::new(),
        Vec::new(),
        Vec::new(),
        None,
    );
    let r_readat = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(double_bom.as_slice()), false)),
        opts,
        Vec::new(),
        Vec::new(),
        Vec::new(),
        None,
    );
    assert_eq!(r_slice.detected, DetectedLogFormat::Logfmt);
    assert_eq!(r_readat.detected, DetectedLogFormat::Logfmt);

    // `read_logfmt_table_batches_parallel` strips one BOM and matches `DetectedLogFormat::Logfmt`.
    let tbl = read_logfmt_table_batches_parallel(double_bom, opts, &InlineExecutor, &NeverCancel)
        .unwrap();
    assert_eq!(tbl.names[0], "\u{FEFF}#k");

    // `stream_logfmt_zero_dom_with_bom` strips one BOM (keeping the second BOM on the first key).
    struct FirstKey<'a> {
        src: &'a [u8],
        first: Option<Vec<u8>>,
    }
    impl DemandSink for FirstKey<'_> {
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, (): ()) {}
        fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            lo: u64,
            len: u32,
            _: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            if role == NodeRole::Key && self.first.is_none() {
                let s = lo as usize;
                self.first = Some(self.src[s..s + len as usize].to_vec());
            }
            ((), SinkAction::Continue)
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            bytes: &[u8],
            _: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            if role == NodeRole::Key && self.first.is_none() {
                self.first = Some(bytes.to_vec());
            }
            ((), SinkAction::Continue)
        }
    }
    let mut sink = FirstKey {
        src: double_bom,
        first: None,
    };
    stream_logfmt_zero_dom_with_bom(double_bom, opts, true, &mut sink).unwrap();
    assert_eq!(sink.first.as_deref(), Some(&b"\xEF\xBB\xBF#k"[..]));

    // Single-BOM input with `strip_bom = false` must NOT strip the BOM during sniffing.
    let single_bom = &double_bom[3..];
    assert_eq!(
        super::super::clf::sniff_log_format_with_bom(single_bom, opts.mode, true, false),
        DetectedLogFormat::Logfmt
    );
    assert_eq!(
        super::super::clf::sniff_log_format_with_bom(single_bom, opts.mode, true, true),
        DetectedLogFormat::ApacheClf
    );
}

#[cfg(feature = "std")]
#[test]
fn parallel_morsel_reports_earliest_error_deterministically() {
    let mut buf = Vec::new();
    while buf.len() < 220 * 1024 {
        let line = alloc::format!("k=val_{} status=200 msg=ok_padding_text\n", buf.len());
        buf.extend_from_slice(line.as_bytes());
    }
    let ranges = build_morsel_ranges(&buf, 4);
    assert!(
        ranges.len() >= 3,
        "expected >=3 morsels, got {}",
        ranges.len()
    );

    // Inject syntax errors (unterminated quoted values) inside multiple morsels.
    let mut first_err_line_start = 0usize;
    for (mi, &(s, e)) in ranges.iter().enumerate() {
        if mi == 1 || mi == 2 || mi == ranges.len() - 1 {
            let nl = memchr::memchr(b'\n', &buf[s..e]).unwrap();
            let err_line = b"bad=\"unterminated_value_padding_here_!\n";
            assert!(nl + 1 >= err_line.len());
            buf[s..s + err_line.len()].copy_from_slice(err_line);
            if mi == 1 {
                first_err_line_start = s;
            }
        }
    }
    let single_err =
        read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap_err();
    assert!(single_err.offset.is_some());
    assert!(single_err.offset.unwrap() >= first_err_line_start as u64);

    let pool = crate::host::ThreadPoolExecutor::new(4);
    for _ in 0..8 {
        let par_err =
            read_logfmt_table_batches_parallel(&buf, LogfmtOptions::default(), &pool, &NeverCancel)
                .unwrap_err();
        assert_eq!(par_err.kind, single_err.kind);
        assert_eq!(par_err.offset, single_err.offset);
    }
}

#[test]
fn projected_reader_zero_cols_gt64_cols_and_multibatch_read_at() {
    // 1. Zero projected columns (COUNT(*)): counts all content rows cleanly.
    let count_data = b"# header\na=1 b=2\n\nc=3 d=\"x y\"\n";
    let r0 = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(count_data.as_slice()), true)),
        LogfmtOptions::default(),
        Vec::new(),
        Vec::new(),
        Vec::new(),
        None,
    );
    let mut c0 = r0.new_cursor();
    let mut b0 = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c0.next_batch(&mut b0, &NeverCancel).unwrap());
    assert!(b0.columns.is_empty());
    assert_eq!(b0.raw_len, 2);
    assert!(!c0.next_batch(&mut b0, &NeverCancel).unwrap());

    // 2. >64 projected columns: exercises `drain_chunk_via_sink` fallback accurately.
    let ncols = 66usize;
    let names: Vec<String> = (0..ncols).map(|i| alloc::format!("c{i}")).collect();
    let schema = vec![LogicalType::Int64; ncols];
    let mut wide = Vec::new();
    for row in 0..3usize {
        for col in 0..ncols {
            if col > 0 {
                wide.push(b' ');
            }
            wide.extend_from_slice(alloc::format!("c{col}={}", row * 100 + col).as_bytes());
        }
        wide.push(b'\n');
    }
    let r_wide = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(wide), true)),
        LogfmtOptions::default(),
        names,
        schema,
        Vec::new(),
        None,
    );
    assert!(!r_wide.pushes_raw_predicates());
    let mut cw = r_wide.new_cursor();
    let mut bw = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(cw.next_batch(&mut bw, &NeverCancel).unwrap());
    assert_eq!(bw.raw_len, 3);
    assert_eq!(bw.columns.len(), ncols);
    assert_eq!(
        bw.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(0)
    );
    assert_eq!(
        bw.columns[65].slice_row_typed_scalar(0),
        ScalarValue::Int64(65)
    );
    assert_eq!(
        bw.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Int64(100)
    );
    assert_eq!(
        bw.columns[65].slice_row_typed_scalar(2),
        ScalarValue::Int64(265)
    );
    assert!(!cw.next_batch(&mut bw, &NeverCancel).unwrap());

    // 3. Multi-batch (>2048 rows, >64 KiB) non-slice ReadAt with BOM, raw predicate pushdown,
    //    and a line straddling the 64 KiB read boundary.
    let mut stream = Vec::with_capacity(96 * 1024);
    stream.extend_from_slice(b"\xEF\xBB\xBF");
    let mut expected = Vec::new();
    let mut straddled = false;
    for i in 0..2600usize {
        let status = if i % 5 == 0 { 503 } else { 200 };
        let line = alloc::format!("status={status} id={i} msg=row_payload_value_{i:04}_padding\n");
        if stream.len() < 65_536 && stream.len() + line.len() > 65_536 {
            straddled = true;
        }
        if status >= 500 {
            expected.push((status as i64, i as i64));
        }
        stream.extend_from_slice(line.as_bytes());
    }
    assert!(stream.len() > 65_536 && straddled);

    // Append extra matching rows so >2048 rows survive the predicate (>1 full batch).
    for i in 2600..10_500usize {
        let line = alloc::format!("status=502 id={i} msg=hi\n");
        expected.push((502, i as i64));
        stream.extend_from_slice(line.as_bytes());
    }
    assert!(expected.len() > BATCH_SIZE);

    let r_stream = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(stream), false)),
        LogfmtOptions::default(),
        vec![String::from("status"), String::from("id")],
        vec![LogicalType::Int64, LogicalType::Int64],
        vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }],
        None,
    );
    assert!(r_stream.pushes_raw_predicates());
    let mut cs = r_stream.new_cursor();
    let mut bs = OwnedBatch::dense(Vec::new(), 0, 0);
    let mut got = Vec::new();
    let mut batch_count = 0usize;
    while cs.next_batch(&mut bs, &NeverCancel).unwrap() {
        assert_eq!(bs.batch_seq, batch_count as u64);
        batch_count += 1;
        for r in 0..bs.raw_len {
            let ScalarValue::Int64(st) = bs.columns[0].slice_row_typed_scalar(r) else {
                panic!("expected Int64 status");
            };
            let ScalarValue::Int64(id) = bs.columns[1].slice_row_typed_scalar(r) else {
                panic!("expected Int64 id");
            };
            got.push((st, id));
        }
    }
    assert!(batch_count >= 2);
    assert_eq!(got, expected);
}

#[test]
fn eval_raw_predicate_untyped_null_and_negative_three_byte_int() {
    let buf = b"msg=null status=-50\n";
    let sp_null = RawValSpan::new(4, 4, 0);
    let sp_neg = RawValSpan::new(16, 3, 0);

    let pred_not_null = ScanPredicate {
        col: 0,
        op: PredicateOp::IsNotNull,
    };
    assert_eq!(
        eval_raw_predicate(buf, Some(sp_null), &pred_not_null, true),
        Some(false)
    );
    assert_eq!(
        eval_raw_predicate(buf, Some(sp_null), &pred_not_null, false),
        Some(true)
    );

    let pred_eq_null = ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8(String::from("null"))),
    };
    assert_eq!(
        eval_raw_predicate(buf, Some(sp_null), &pred_eq_null, true),
        Some(false)
    );
    assert_eq!(
        eval_raw_predicate(buf, Some(sp_null), &pred_eq_null, false),
        Some(true)
    );

    let pred_ge_500 = ScanPredicate {
        col: 1,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    };
    assert_eq!(
        eval_raw_predicate(buf, Some(sp_neg), &pred_ge_500, true),
        Some(false)
    );
}

#[test]
fn projected_reader_untyped_scalars_with_pushed_predicates() {
    let data = concat!(
        "msg=null id=1\n",
        "msg=hello id=2\n",
        "id=3\n",
        "msg=\"null\" id=4\n",
        "msg id=5\n",
        "msg=123 id=6\n",
        "msg=\"nu\\u006cl\" id=7\n",
    )
    .as_bytes();
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data), true));

    for dup in [Duplicates::Last, Duplicates::First] {
        let opts = LogfmtOptions {
            duplicates: dup,
            typed_scalars: false,
            ..Default::default()
        };
        let run = |preds: Vec<ScanPredicate>| -> Vec<(ScalarValue, ScalarValue)> {
            let reader = LogfmtProjectedReader::new(
                Arc::clone(&ra),
                opts,
                vec![String::from("msg"), String::from("id")],
                vec![LogicalType::Utf8, LogicalType::Utf8],
                preds,
                None,
            );
            assert!(reader.pushes_raw_predicates());
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            let mut out = Vec::new();
            while cur.next_batch(&mut batch, &NeverCancel).unwrap() {
                for r in 0..batch.raw_len {
                    out.push((
                        batch.columns[0].slice_row_typed_scalar(r),
                        batch.columns[1].slice_row_typed_scalar(r),
                    ));
                }
            }
            out
        };

        // Utf8 equality against literal "null" matches unquoted `msg=null`, quoted `msg="null"`,
        // and escaped `msg="nu\u006cl"`, but never absent `msg`.
        let eq_null = run(vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8(String::from("null"))),
        }]);
        assert_eq!(
            eq_null,
            vec![
                (
                    ScalarValue::Utf8(String::from("null")),
                    ScalarValue::Utf8(String::from("1")),
                ),
                (
                    ScalarValue::Utf8(String::from("null")),
                    ScalarValue::Utf8(String::from("4")),
                ),
                (
                    ScalarValue::Utf8(String::from("null")),
                    ScalarValue::Utf8(String::from("7")),
                ),
            ],
            "dup={dup:?}"
        );

        // Utf8 prefix matches the same three rows.
        let pfx_nu = run(vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Prefix(String::from("nu")),
        }]);
        assert_eq!(pfx_nu, eq_null, "dup={dup:?}");

        // IsNull matches ONLY absent `msg` (id=3), NOT literal `msg=null` (id=1).
        let only_null = run(vec![ScanPredicate {
            col: 0,
            op: PredicateOp::IsNull,
        }]);
        assert_eq!(
            only_null,
            vec![(ScalarValue::Null, ScalarValue::Utf8(String::from("3")))],
            "dup={dup:?}"
        );

        // IsNotNull matches every row where `msg` is present, preserving literal "null"/"true"/"123".
        let non_null = run(vec![ScanPredicate {
            col: 0,
            op: PredicateOp::IsNotNull,
        }]);
        assert_eq!(
            non_null,
            vec![
                (
                    ScalarValue::Utf8(String::from("null")),
                    ScalarValue::Utf8(String::from("1")),
                ),
                (
                    ScalarValue::Utf8(String::from("hello")),
                    ScalarValue::Utf8(String::from("2")),
                ),
                (
                    ScalarValue::Utf8(String::from("null")),
                    ScalarValue::Utf8(String::from("4")),
                ),
                (
                    ScalarValue::Utf8(String::from("true")),
                    ScalarValue::Utf8(String::from("5")),
                ),
                (
                    ScalarValue::Utf8(String::from("123")),
                    ScalarValue::Utf8(String::from("6")),
                ),
                (
                    ScalarValue::Utf8(String::from("null")),
                    ScalarValue::Utf8(String::from("7")),
                ),
            ],
            "dup={dup:?}"
        );
    }
}

#[test]
fn mid_stream_cancel_across_blank_comment_and_data_lines() {
    struct CancelAfter {
        polls: AtomicUsize,
        cancel_at: usize,
    }
    impl CancelAfter {
        fn new(cancel_at: usize) -> Self {
            Self {
                polls: AtomicUsize::new(0),
                cancel_at,
            }
        }
        fn count(&self) -> usize {
            self.polls.load(Ordering::Relaxed)
        }
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            self.polls.fetch_add(1, Ordering::Relaxed) >= self.cancel_at
        }
    }

    // > 256 blank & comment lines before any data row, followed by > 300 mixed lines.
    let mut input = Vec::new();
    for i in 0..160usize {
        input.extend_from_slice(b"   \n");
        input.extend_from_slice(alloc::format!("# comment {i}\n").as_bytes());
    }
    for i in 0..300usize {
        if i % 3 == 0 {
            input.push(b'\n');
        } else if i % 3 == 1 {
            input.extend_from_slice(b"# interleaved\n");
        } else {
            input.extend_from_slice(alloc::format!("id={i} msg=ok\n").as_bytes());
        }
    }

    // 1. `decode_morsel` via `read_logfmt_table_batches`:
    //    poll 0 = entry, poll 1 = line 0, poll 2 = line 256 (blank/comment run).
    let tok_morsel_bc = CancelAfter::new(2);
    let err =
        read_logfmt_table_batches(&input, LogfmtOptions::default(), &tok_morsel_bc).unwrap_err();
    assert_eq!(err.kind, SourceErrorKind::Cancelled);
    assert_eq!(tok_morsel_bc.count(), 3);

    // Cancel at line 512 (mixed blank/comment/data region) in `decode_morsel`.
    let tok_morsel_data = CancelAfter::new(3);
    let err =
        read_logfmt_table_batches(&input, LogfmtOptions::default(), &tok_morsel_data).unwrap_err();
    assert_eq!(err.kind, SourceErrorKind::Cancelled);
    assert_eq!(tok_morsel_data.count(), 4);

    // 2. `drain_chunk_raw_proj` via `LogfmtProjectedCursor` (slice-backed fast path):
    //    poll 0 = line 0, poll 1 = line 256 (blank/comment run), poll 2 = line 512 (mixed).
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(input), true));
    let reader = LogfmtProjectedReader::new(
        ra,
        LogfmtOptions::default(),
        vec![String::from("id"), String::from("msg")],
        vec![LogicalType::Int64, LogicalType::Utf8],
        Vec::new(),
        None,
    );
    assert!(reader.proj_map.is_empty());

    let tok_proj_bc = CancelAfter::new(1);
    let mut cur = reader.new_cursor();
    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
    let err = cur.next_batch(&mut batch, &tok_proj_bc).unwrap_err();
    assert_eq!(err.kind, SourceErrorKind::Cancelled);
    assert_eq!(tok_proj_bc.count(), 2);

    let tok_proj_data = CancelAfter::new(2);
    let mut cur2 = reader.new_cursor();
    let err = cur2.next_batch(&mut batch, &tok_proj_data).unwrap_err();
    assert_eq!(err.kind, SourceErrorKind::Cancelled);
    assert_eq!(tok_proj_data.count(), 3);
}

#[test]
fn projected_reader_17_to_64_cols_with_long_name_and_predicate() {
    // Verify `ProjectedKeySlot` avoids allocating `raw` for `<= 16`-byte keys.
    assert!(ProjectedKeySlot::new("k").raw.is_empty());
    assert!(ProjectedKeySlot::new("exactly16bytes!!").raw.is_empty());
    assert!(!ProjectedKeySlot::new("seventeen_bytes!!").raw.is_empty());

    let long_name = alloc::format!("long_col_{}", "x".repeat(60));
    assert!(long_name.len() >= 64);
    let long_idx = 17usize;

    for ncols in [20usize, 64usize] {
        let mut names = Vec::with_capacity(ncols);
        let mut schema = Vec::with_capacity(ncols);
        for c in 0..ncols {
            if c == long_idx {
                names.push(long_name.clone());
                schema.push(LogicalType::Utf8);
            } else {
                names.push(alloc::format!("c{c}"));
                schema.push(LogicalType::Int64);
            }
        }

        // Build 5 rows covering:
        // - Row 0: c0=60, includes >=64-byte key, duplicate c1 (first=10, last=11) & unprojected noise.
        // - Row 1: c0=70, omits >=64-byte key (pure raw_proj fast path via proj_map, sets bit `ncols-1`),
        //          duplicate c1 (first=20, last=21).
        // - Row 2: c0=10 (filtered out by c0 >= 50), includes >=64-byte key.
        // - Row 3: c0=10 then c0=100 (survives ONLY under Duplicates::Last), omits >=64-byte key.
        // - Row 4: c0=100 then c0=10 (survives ONLY under Duplicates::First), omits >=64-byte key.
        let mut buf = Vec::new();
        let push_row = |buf: &mut Vec<u8>,
                        c0_vals: &[i64],
                        c1_vals: &[i64],
                        long_val: Option<&str>,
                        base: i64| {
            buf.extend_from_slice(alloc::format!("c0={}", c0_vals[0]).as_bytes());
            buf.extend_from_slice(alloc::format!(" c1={}", c1_vals[0]).as_bytes());
            buf.extend_from_slice(b" unprojected=skip");
            for c in 2..ncols {
                if c == long_idx {
                    if let Some(lv) = long_val {
                        buf.extend_from_slice(alloc::format!(" {long_name}={lv}").as_bytes());
                    }
                } else {
                    buf.extend_from_slice(alloc::format!(" c{c}={}", base + c as i64).as_bytes());
                }
            }
            for &v in &c1_vals[1..] {
                buf.extend_from_slice(alloc::format!(" c1={v}").as_bytes());
            }
            for &v in &c0_vals[1..] {
                buf.extend_from_slice(alloc::format!(" c0={v}").as_bytes());
            }
            buf.push(b'\n');
        };

        push_row(&mut buf, &[60], &[10, 11], Some("wide_hit"), 1000);
        push_row(&mut buf, &[70], &[20, 21], None, 2000);
        push_row(&mut buf, &[10], &[30], Some("wide_drop"), 3000);
        push_row(&mut buf, &[10, 100], &[40, 41], None, 4000);
        push_row(&mut buf, &[100, 10], &[50, 51], None, 5000);

        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(buf.as_slice()), true));

        for dup in [Duplicates::Last, Duplicates::First] {
            let reader = LogfmtProjectedReader::new(
                Arc::clone(&ra),
                LogfmtOptions {
                    duplicates: dup,
                    ..Default::default()
                },
                names.clone(),
                schema.clone(),
                vec![ScanPredicate {
                    col: 0,
                    op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(50)),
                }],
                None,
            );
            assert!(
                !reader.proj_map.is_empty(),
                "ncols={ncols} dup={dup:?} must use proj_map"
            );
            assert!(
                reader.proj_slots.is_empty(),
                "ncols={ncols} dup={dup:?} must not populate proj_slots"
            );
            assert!(
                reader.pushes_raw_predicates(),
                "ncols={ncols} dup={dup:?} must push raw predicates"
            );

            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
            assert_eq!(batch.columns.len(), ncols);
            assert_eq!(batch.raw_len, 3, "ncols={ncols} dup={dup:?}");

            let expected_rows: [(i64, i64, Option<&str>, i64); 3] = match dup {
                Duplicates::Last => [
                    (60, 11, Some("wide_hit"), 1000),
                    (70, 21, None, 2000),
                    (100, 41, None, 4000),
                ],
                Duplicates::First => [
                    (60, 10, Some("wide_hit"), 1000),
                    (70, 20, None, 2000),
                    (100, 50, None, 5000),
                ],
                _ => unreachable!(),
            };

            for (r, &(exp_c0, exp_c1, exp_long, base)) in expected_rows.iter().enumerate() {
                assert_eq!(
                    batch.columns[0].slice_row_typed_scalar(r),
                    ScalarValue::Int64(exp_c0),
                    "ncols={ncols} dup={dup:?} row={r} col=0"
                );
                assert_eq!(
                    batch.columns[1].slice_row_typed_scalar(r),
                    ScalarValue::Int64(exp_c1),
                    "ncols={ncols} dup={dup:?} row={r} col=1"
                );
                for (c, col) in batch.columns.iter().enumerate().take(ncols).skip(2) {
                    let exp = if c == long_idx {
                        exp_long.map_or(ScalarValue::Null, |s| ScalarValue::Utf8(String::from(s)))
                    } else {
                        ScalarValue::Int64(base + c as i64)
                    };
                    assert_eq!(
                        col.slice_row_typed_scalar(r),
                        exp,
                        "ncols={ncols} dup={dup:?} row={r} col={c}"
                    );
                }
            }
            assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
        }
    }
}

#[test]
fn i64_u64_variant_reconciliation_matches_single_batch_across_batches() {
    // In Parquet VARIANT encoding, `Int64` encodes as `PRIM_INT64` (`ScalarValue::Int64`)
    // while `UInt64 > i64::MAX` encodes as `PRIM_DECIMAL16` (`Decimal128 { precision: 38,
    // scale: 0 }`). Multi-batch widening from `FlatI128 Decimal(20, 0)` must restore `Int64`
    // (never leaking `Decimal128` for `i64`-range values) and match single-batch identically.
    let u64_max_var = ScalarValue::Decimal128 {
        value: i128::from(u64::MAX),
        precision: 38,
        scale: 0,
    };
    let u64_max_m1_var = ScalarValue::Decimal128 {
        value: i128::from(u64::MAX - 1),
        precision: 38,
        scale: 0,
    };
    for (tail_val, expected_tail) in [
        ("bad", ScalarValue::Utf8(String::from("bad"))),
        ("1.5", ScalarValue::Float64(1.5)),
    ] {
        // 1. Single-batch reference.
        let single_in = alloc::format!(
            "n=-5\nn=18446744073709551615\nn=null\nn=42\nn={tail_val}\nn=18446744073709551614\n"
        );
        let single =
            read_logfmt_table_batches(single_in.as_bytes(), LogfmtOptions::default(), &NeverCancel)
                .unwrap();
        assert_eq!(single.schema, vec![LogicalType::Variant]);
        let expected_head = [
            ScalarValue::Int64(-5),
            u64_max_var.clone(),
            ScalarValue::Null,
            ScalarValue::Int64(42),
        ];
        for (r, exp) in expected_head.iter().enumerate() {
            assert_eq!(
                single.batches[0].columns[0].slice_row_typed_scalar(r),
                *exp,
                "single-batch tail={tail_val} row={r}"
            );
        }
        assert_eq!(
            single.batches[0].columns[0].slice_row_typed_scalar(4),
            expected_tail
        );
        assert_eq!(
            single.batches[0].columns[0].slice_row_typed_scalar(5),
            u64_max_m1_var
        );

        // 2. Multi-batch: Batch 0 flushes as `Decimal(20, 0)` (`FlatI128`), Batch 1 widens to `Variant`.
        let mut multi_in = Vec::new();
        multi_in.extend_from_slice(b"n=-5\nn=18446744073709551615\nn=null\n");
        for _ in 3..BATCH_SIZE {
            multi_in.extend_from_slice(b"n=42\n");
        }
        multi_in.extend_from_slice(
            alloc::format!("n={tail_val}\nn=18446744073709551614\nn=-99\n").as_bytes(),
        );
        let multi =
            read_logfmt_table_batches(&multi_in, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(multi.batches.len(), 2);
        assert_eq!(multi.schema, vec![LogicalType::Variant]);
        for (r, exp) in expected_head.iter().enumerate() {
            assert_eq!(
                multi.batches[0].columns[0].slice_row_typed_scalar(r),
                *exp,
                "multi-batch tail={tail_val} batch0 row={r}"
            );
        }
        assert_eq!(
            multi.batches[1].columns[0].slice_row_typed_scalar(0),
            expected_tail
        );
        assert_eq!(
            multi.batches[1].columns[0].slice_row_typed_scalar(1),
            u64_max_m1_var
        );
        assert_eq!(
            multi.batches[1].columns[0].slice_row_typed_scalar(2),
            ScalarValue::Int64(-99)
        );
        for b in &multi.batches {
            for r in 0..b.raw_len {
                assert!(
                    !matches!(
                        b.columns[0].slice_row_typed_scalar(r),
                        ScalarValue::Decimal128 { value, .. } if i64::try_from(value).is_ok()
                    ),
                    "i64-range Decimal128 must never leak into Variant (tail={tail_val})"
                );
            }
        }

        // 3. Three-batch split: Batch 0 = Int64, Batch 1 = UInt64 (Decimal(20, 0)), Batch 2 = tail_val.
        let mut split_in = Vec::new();
        for _ in 0..BATCH_SIZE {
            split_in.extend_from_slice(b"n=-5\n");
        }
        for _ in 0..BATCH_SIZE {
            split_in.extend_from_slice(b"n=18446744073709551615\n");
        }
        split_in.extend_from_slice(alloc::format!("n={tail_val}\n").as_bytes());
        let split =
            read_logfmt_table_batches(&split_in, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(split.batches.len(), 3);
        assert_eq!(split.schema, vec![LogicalType::Variant]);
        assert_eq!(
            split.batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(-5)
        );
        assert_eq!(
            split.batches[1].columns[0].slice_row_typed_scalar(0),
            u64_max_var
        );
        assert_eq!(
            split.batches[2].columns[0].slice_row_typed_scalar(0),
            expected_tail
        );
    }
}

#[test]
fn read_at_sniff_matches_slice_when_flag_precedes_straddling_clf() {
    let mut buf = Vec::new();
    while buf.len() + 49 < 4050 {
        buf.extend_from_slice(b"# comment header padding line for sniff boundary\n");
    }
    buf.push(b'#');
    while buf.len() < 4049 {
        buf.push(b' ');
    }
    buf.push(b'\n');
    assert_eq!(buf.len(), 4050);
    // Bare token `flag` is content line #1 (bytes 4050..4055, neutral vote).
    buf.extend_from_slice(b"flag\n");
    assert_eq!(buf.len(), 4055);
    // CLF line starts at byte 4055 (< 4096) and ends past byte 4096.
    buf.extend_from_slice(
        br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
    );
    buf.push(b'\n');
    assert!(buf.len() > 4096);
    // Append trailing CLF records past 8 KiB so chunk 1 has `off < total`.
    while buf.len() < 9000 {
        buf.extend_from_slice(
            br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /b HTTP/1.1" 200 200"#,
        );
        buf.push(b'\n');
    }

    let r_slice = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(buf.as_slice()), true)),
        LogfmtOptions::default(),
        vec![String::from("method"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        Vec::new(),
        None,
    );
    let r_readat = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(buf.as_slice()), false)),
        LogfmtOptions::default(),
        vec![String::from("method"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        Vec::new(),
        None,
    );
    assert_eq!(r_slice.detected, DetectedLogFormat::ApacheClf);
    assert_eq!(r_readat.detected, DetectedLogFormat::ApacheClf);
}

#[test]
fn parallel_morsel_degraded_executor_active_workers_one() {
    struct DegradedExecutor {
        calls: AtomicUsize,
    }
    impl Executor for DegradedExecutor {
        fn parallelism(&self) -> usize {
            4
        }
        fn run_parallel(&self, _workers: usize, task: &(dyn Fn(usize, usize) + Sync)) {
            self.calls.fetch_add(1, Ordering::Relaxed);
            task(0, 1);
        }
    }

    let mut buf = Vec::new();
    for i in 0..3200usize {
        let v = if i == 3100 {
            "drift"
        } else if i % 2 == 0 {
            "-3"
        } else {
            "18446744073709551615"
        };
        let s = alloc::format!(
            "k=row_{i:05} status={} v={v} msg=\"payload_padding_bytes_for_morsel_{i}\"\n",
            200 + (i % 5)
        );
        buf.extend_from_slice(s.as_bytes());
    }
    assert!(buf.len() >= MIN_MORSEL_BYTES * 2);
    assert!(build_morsel_ranges(&buf, 4).len() >= 2);

    let single = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    let exec = DegradedExecutor {
        calls: AtomicUsize::new(0),
    };
    let par =
        read_logfmt_table_batches_parallel(&buf, LogfmtOptions::default(), &exec, &NeverCancel)
            .unwrap();
    assert_eq!(exec.calls.load(Ordering::Relaxed), 1);
    assert_eq!(single.names, par.names);
    assert_eq!(single.schema, par.schema);
    let flatten = |r: &LogfmtTableResult, ci: usize| -> Vec<ScalarValue> {
        let mut out = Vec::new();
        for b in &r.batches {
            for row in 0..b.raw_len {
                out.push(b.columns[ci].slice_row_typed_scalar(row));
            }
        }
        out
    };
    for ci in 0..single.names.len() {
        assert_eq!(flatten(&single, ci), flatten(&par, ci), "col {ci}");
    }
}

#[test]
fn projected_reader_slots_long_name_and_all_refuse_predicate_bypass() {
    // 1. 1..=16 columns (`proj_slots` path) with a `>= 64`-byte column name.
    let long_name = alloc::format!("slot_long_col_{}", "z".repeat(55));
    assert!(long_name.len() >= 64);
    let noise_long = alloc::format!("unproj_long_key_{}", "q".repeat(55));
    let data = alloc::format!(
        "id=1 {noise_long}=ignored {long_name}=hit_a tag=ok\n\
         id=2 {long_name}=miss_b tag=ok\n\
         id=3 {noise_long}=ignored tag=ok\n\
         id=4 {long_name}=hit_first {long_name}=miss_last tag=ok\n"
    );
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_bytes()), true));
    let pred_long = vec![ScanPredicate {
        col: 1,
        op: PredicateOp::Prefix(String::from("hit_")),
    }];
    for dup in [Duplicates::Last, Duplicates::First] {
        let reader = LogfmtProjectedReader::new(
            Arc::clone(&ra),
            LogfmtOptions {
                duplicates: dup,
                ..Default::default()
            },
            vec![String::from("id"), long_name.clone(), String::from("tag")],
            vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8],
            pred_long.clone(),
            None,
        );
        assert!(
            !reader.proj_slots.is_empty() && reader.proj_map.is_empty(),
            "1..=16 cols must use proj_slots"
        );
        assert!(reader.pushes_raw_predicates());
        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
        let expected: Vec<(i64, &str)> = match dup {
            Duplicates::Last => vec![(1, "hit_a")],
            Duplicates::First => vec![(1, "hit_a"), (4, "hit_first")],
            _ => unreachable!(),
        };
        assert_eq!(batch.raw_len, expected.len(), "dup={dup:?}");
        for (r, &(eid, elong)) in expected.iter().enumerate() {
            assert_eq!(
                batch.columns[0].slice_row_typed_scalar(r),
                ScalarValue::Int64(eid)
            );
            assert_eq!(
                batch.columns[1].slice_row_typed_scalar(r),
                ScalarValue::Utf8(String::from(elong))
            );
            assert_eq!(
                batch.columns[2].slice_row_typed_scalar(r),
                ScalarValue::Utf8(String::from("ok"))
            );
        }
        assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
    }

    // 2. `Duplicates::All` and `Duplicates::Refuse` with non-empty predicates:
    //    `pushes_raw_predicates()` must be `false` and `ProjSink` must NOT drop rows
    //    (so an outer `FilteredDynSource` applies the predicate instead).
    let pred_ge_500 = vec![ScanPredicate {
        col: 1,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    }];
    let all_data = b"id=1 status=200\nid=2 status=503\nid=3 status=100 status=600\n";
    let r_all = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(all_data.as_slice()), true)),
        LogfmtOptions {
            duplicates: Duplicates::All,
            ..Default::default()
        },
        vec![String::from("id"), String::from("status")],
        vec![LogicalType::Int64, LogicalType::Int64],
        pred_ge_500.clone(),
        None,
    );
    assert!(!r_all.pushes_raw_predicates());
    let mut c_all = r_all.new_cursor();
    let mut b_all = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c_all.next_batch(&mut b_all, &NeverCancel).unwrap());
    assert_eq!(
        b_all.raw_len, 3,
        "Duplicates::All ProjSink must not drop rows when predicates are present"
    );
    assert_eq!(
        b_all.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(200)
    );
    assert_eq!(
        b_all.columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int64(503)
    );
    assert_eq!(
        b_all.columns[1].slice_row_typed_scalar(2),
        ScalarValue::Int64(600)
    );
    assert!(!c_all.next_batch(&mut b_all, &NeverCancel).unwrap());

    let refuse_ok = b"id=1 status=200\nid=2 status=503\n";
    let r_refuse = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(refuse_ok.as_slice()), true)),
        LogfmtOptions {
            duplicates: Duplicates::Refuse,
            ..Default::default()
        },
        vec![String::from("id"), String::from("status")],
        vec![LogicalType::Int64, LogicalType::Int64],
        pred_ge_500.clone(),
        None,
    );
    assert!(!r_refuse.pushes_raw_predicates());
    let mut c_ref = r_refuse.new_cursor();
    let mut b_ref = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c_ref.next_batch(&mut b_ref, &NeverCancel).unwrap());
    assert_eq!(
        b_ref.raw_len, 2,
        "Duplicates::Refuse ProjSink must not drop rows when predicates are present"
    );
    assert_eq!(
        b_ref.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(200)
    );
    assert_eq!(
        b_ref.columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int64(503)
    );
    assert!(!c_ref.next_batch(&mut b_ref, &NeverCancel).unwrap());

    // Duplicate key under `Duplicates::Refuse` with predicates still errors cleanly.
    let refuse_dup = b"id=1 status=200 status=500\n";
    let r_refuse_dup = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(refuse_dup.as_slice()), true)),
        LogfmtOptions {
            duplicates: Duplicates::Refuse,
            ..Default::default()
        },
        vec![String::from("id"), String::from("status")],
        vec![LogicalType::Int64, LogicalType::Int64],
        pred_ge_500,
        None,
    );
    assert!(!r_refuse_dup.pushes_raw_predicates());
    let mut c_dup = r_refuse_dup.new_cursor();
    assert!(c_dup.next_batch(&mut b_ref, &NeverCancel).is_err());
}

#[cfg(not(miri))]
#[test]
fn pack_limit_large_strings_empty_and_nonempty_pack() {
    let large_empty = alloc::format!("LARGE0_{}", "a".repeat(PACK_LIMIT + 17));
    let norm_mid = String::from("normal_outline_between_large_strings_01");
    let large_nonempty = alloc::format!("LARGE2_{}", "b".repeat(PACK_LIMIT + 31));
    let norm_after = String::from("normal_outline_after_second_large_02");
    let inline_tail = String::from("tiny");

    let mut buf = Vec::new();
    for (i, s) in [
        &large_empty,
        &norm_mid,
        &large_nonempty,
        &norm_after,
        &inline_tail,
    ]
    .iter()
    .enumerate()
    {
        buf.extend_from_slice(alloc::format!("id={i} payload={s}\n").as_bytes());
    }

    // 1. Adaptive table reader (`AdaptiveCol::Utf8` -> `pack_string_view_large`).
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.schema, vec![LogicalType::Int64, LogicalType::Utf8]);
    assert_eq!(res.batches.len(), 1);
    let b = &res.batches[0];
    assert_eq!(b.raw_len, 5);
    for (i, exp) in [
        &large_empty,
        &norm_mid,
        &large_nonempty,
        &norm_after,
        &inline_tail,
    ]
    .iter()
    .enumerate()
    {
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(i),
            ScalarValue::Int64(i as i64)
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(i),
            ScalarValue::Utf8((*exp).clone()),
            "adaptive row {i}"
        );
    }

    // 2. Projected reader (`ProjColBuilder::Utf8` -> `pack_string_view_large`).
    let reader = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(buf.as_slice()), true)),
        LogfmtOptions::default(),
        vec![String::from("id"), String::from("payload")],
        vec![LogicalType::Int64, LogicalType::Utf8],
        Vec::new(),
        None,
    );
    let mut cur = reader.new_cursor();
    let mut pb = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(cur.next_batch(&mut pb, &NeverCancel).unwrap());
    assert_eq!(pb.raw_len, 5);
    for (i, exp) in [
        &large_empty,
        &norm_mid,
        &large_nonempty,
        &norm_after,
        &inline_tail,
    ]
    .iter()
    .enumerate()
    {
        assert_eq!(
            pb.columns[1].slice_row_typed_scalar(i),
            ScalarValue::Utf8((*exp).clone()),
            "projected row {i}"
        );
    }
    assert!(!cur.next_batch(&mut pb, &NeverCancel).unwrap());
}

#[cfg(not(miri))]
#[test]
fn pack_limit_flush_pack_buf_then_drift_to_mixed() {
    // 19 strings of ~64 KiB each exceed `PACK_LIMIT` (1 MiB) mid-batch, forcing
    // `flush_pack_buf` so earlier views reference flushed `buffers` while newer views
    // reference active `pack`; then a numeric row triggers `AdaptiveCol::convert_to_mixed`.
    let mut expected: Vec<ScalarValue> = Vec::new();
    let mut buf = Vec::new();
    let chunk_len = 65_600usize;
    for i in 0..19usize {
        let fill = (b'a' + (i % 26) as u8) as char;
        let s = alloc::format!(
            "row{i:02}_{}",
            core::iter::repeat_n(fill, chunk_len).collect::<String>()
        );
        buf.extend_from_slice(alloc::format!("id={i} v={s}\n").as_bytes());
        expected.push(ScalarValue::Utf8(s));
    }
    // Inline string + null inside the same batch before drift.
    buf.extend_from_slice(b"id=19 v=short\n");
    expected.push(ScalarValue::Utf8(String::from("short")));
    buf.extend_from_slice(b"id=20 v=null\n");
    expected.push(ScalarValue::Null);
    // Drift to Int64 forces `Utf8 -> Mixed` across both flushed `buffers` and active `pack`.
    buf.extend_from_slice(b"id=21 v=42\n");
    expected.push(ScalarValue::Int64(42));
    // Subsequent string and bool rows in `Mixed`.
    let tail_s = String::from("post_drift_outline_string_value");
    buf.extend_from_slice(alloc::format!("id=22 v={tail_s}\n").as_bytes());
    expected.push(ScalarValue::Utf8(tail_s));
    buf.extend_from_slice(b"id=23 v=true\n");
    expected.push(ScalarValue::Bool(true));

    assert!(19 * chunk_len > PACK_LIMIT);
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.batches.len(), 1);
    assert_eq!(res.schema, vec![LogicalType::Int64, LogicalType::Variant]);
    let b = &res.batches[0];
    assert_eq!(b.raw_len, expected.len());
    for (i, exp) in expected.iter().enumerate() {
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(i),
            *exp,
            "row {i} mismatch after flush_pack_buf + convert_to_mixed"
        );
    }
}

#[cfg(not(miri))]
#[test]
fn proj_pop_last_after_flush_pack_buf_and_large_string_transitions() {
    let pred_ge_500 = vec![ScanPredicate {
        col: 1,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    }];

    // Case 1: `flush_pack_buf` triggered on a fallback (escaped) row that is then rejected by
    // `ProjSink::on_close` via `ProjColBuilder::pop_last`.
    let mut buf1 = Vec::new();
    let mut exp1: Vec<String> = Vec::new();
    let fill_len = 65_000usize;
    for i in 0..16usize {
        // 16 * ~65_006 = ~1,040,096 B (< PACK_LIMIT = 1,048,576 B), staying in `pack`.
        let s = alloc::format!("k{i:02}_{}", "x".repeat(fill_len));
        buf1.extend_from_slice(alloc::format!("msg={s} status=500\n").as_bytes());
        exp1.push(s);
    }
    // Fallback row (`\"` escape) adds ~20 KiB -> exceeds `PACK_LIMIT`, flushing `pack` to
    // `buffers[0]` (`buf_idx` becomes 1), writes into `pack`, then fails `status >= 500`.
    let rej_flush = alloc::format!("rej\\\"{}", "r".repeat(20_000));
    buf1.extend_from_slice(alloc::format!("msg=\"{rej_flush}\" status=200\n").as_bytes());
    // Kept rows after rejection must write cleanly into `pack` at `buf_idx = 1`.
    let kept_after_flush = String::from("kept_after_flush_reject_outline_01");
    buf1.extend_from_slice(alloc::format!("msg={kept_after_flush} status=503\n").as_bytes());
    exp1.push(kept_after_flush);

    let r1 = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(buf1.as_slice()), true)),
        LogfmtOptions::default(),
        vec![String::from("msg"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        pred_ge_500.clone(),
        None,
    );
    assert!(r1.pushes_raw_predicates());
    let mut c1 = r1.new_cursor();
    let mut b1 = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c1.next_batch(&mut b1, &NeverCancel).unwrap());
    assert_eq!(b1.raw_len, exp1.len());
    for (i, exp) in exp1.iter().enumerate() {
        assert_eq!(
            b1.columns[0].slice_row_typed_scalar(i),
            ScalarValue::Utf8(exp.clone()),
            "case1 row {i}"
        );
    }
    assert!(!c1.next_batch(&mut b1, &NeverCancel).unwrap());

    // Case 2: `pack_string_view_large` (`> PACK_LIMIT`) triggered on rejected fallback rows
    // both when `pack` is empty (row 0) and when `pack` is non-empty (row 2).
    let large_rej_esc = alloc::format!("large_rej\\\"{}", "z".repeat(PACK_LIMIT + 32));
    let kept_mid = String::from("kept_mid_outline_before_second_large");
    let kept_end = String::from("kept_end_outline_after_second_large");
    let kept_end_esc_raw = "kept_end_esc\\\"quote_value_outline";
    let kept_end_esc_decoded = String::from("kept_end_esc\"quote_value_outline");

    let mut buf2 = Vec::new();
    // Rejected large fallback row with empty `pack`.
    buf2.extend_from_slice(alloc::format!("msg=\"{large_rej_esc}\" status=200\n").as_bytes());
    // Kept row populating `pack`.
    buf2.extend_from_slice(alloc::format!("msg={kept_mid} status=501\n").as_bytes());
    // Rejected large fallback row with non-empty `pack` (flushes `kept_mid`, pushes large buf,
    // advances `buf_idx`, then `pop_last` drops it without touching `pack`).
    buf2.extend_from_slice(alloc::format!("msg=\"{large_rej_esc}\" status=204\n").as_bytes());
    // Subsequent kept normal + fallback rows.
    buf2.extend_from_slice(alloc::format!("msg={kept_end} status=502\n").as_bytes());
    buf2.extend_from_slice(alloc::format!("msg=\"{kept_end_esc_raw}\" status=504\n").as_bytes());

    let r2 = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(buf2.as_slice()), true)),
        LogfmtOptions::default(),
        vec![String::from("msg"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        pred_ge_500,
        None,
    );
    assert!(r2.pushes_raw_predicates());
    let mut c2 = r2.new_cursor();
    let mut b2 = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c2.next_batch(&mut b2, &NeverCancel).unwrap());
    assert_eq!(b2.raw_len, 3);
    assert_eq!(
        b2.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8(kept_mid)
    );
    assert_eq!(
        b2.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(501)
    );
    assert_eq!(
        b2.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Utf8(kept_end)
    );
    assert_eq!(
        b2.columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int64(502)
    );
    assert_eq!(
        b2.columns[0].slice_row_typed_scalar(2),
        ScalarValue::Utf8(kept_end_esc_decoded)
    );
    assert_eq!(
        b2.columns[1].slice_row_typed_scalar(2),
        ScalarValue::Int64(504)
    );
    assert!(!c2.next_batch(&mut b2, &NeverCancel).unwrap());
}

#[cfg(feature = "std")]
#[test]
fn parallel_multi_morsel_midstream_cancellation() {
    struct CancelAfter {
        checks: AtomicUsize,
        trigger_at: usize,
    }
    impl CancelToken for CancelAfter {
        fn is_cancelled(&self) -> bool {
            self.checks.fetch_add(1, Ordering::Relaxed) >= self.trigger_at
        }
    }

    let mut buf = Vec::new();
    for i in 0..8000usize {
        let line = alloc::format!(
            "ts=2026-06-15T12:00:{:02}Z level=info service=gateway status={} ms={} msg=\"morsel cancel payload {i}\"\n",
            i % 60,
            200 + (i % 5),
            i % 1000
        );
        buf.extend_from_slice(line.as_bytes());
    }
    assert!(
        build_morsel_ranges(&buf, 4).len() >= 4,
        "input must span at least 4 morsels"
    );
    let pool = crate::host::ThreadPoolExecutor::new(4);

    for dup in [Duplicates::Last, Duplicates::First] {
        let cancel = CancelAfter {
            checks: AtomicUsize::new(0),
            trigger_at: 4,
        };
        let err = read_logfmt_table_batches_parallel(
            &buf,
            LogfmtOptions {
                duplicates: dup,
                ..Default::default()
            },
            &pool,
            &cancel,
        )
        .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::Cancelled, "dup={dup:?}");
        assert!(
            cancel.checks.load(Ordering::Relaxed) > 4,
            "cancellation must trigger mid-stream across parallel morsels (dup={dup:?})"
        );
    }
}

#[test]
fn proj_other_decimal_drift_on_predicate_dropped_row() {
    let dec20 = LogicalType::Decimal {
        precision: 20,
        scale: 0,
    };
    let dec19 = LogicalType::Decimal {
        precision: 19,
        scale: 0,
    };
    let pred_ge_500 = vec![ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    }];

    // 1. Valid `Int64`, `UInt64`, and `Null` on predicate-dropped rows pass `check_typed`.
    let ok_data = concat!(
        "status=200 big_num=-42\n",
        "status=200 big_num=18446744073709551615\n",
        "status=200 big_num=null\n",
        "status=503 big_num=-7\n",
        "status=504 big_num=18446744073709551615\n",
    );
    let r_ok = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(ok_data.as_bytes()), true)),
        LogfmtOptions::default(),
        vec![String::from("status"), String::from("big_num")],
        vec![LogicalType::Int64, dec20.clone()],
        pred_ge_500.clone(),
        None,
    );
    assert!(r_ok.pushes_raw_predicates());
    let mut cur = r_ok.new_cursor();
    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
    assert_eq!(batch.raw_len, 2);
    assert_eq!(
        batch.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Decimal128 {
            value: -7,
            precision: 20,
            scale: 0,
        }
    );
    assert_eq!(
        batch.columns[1].slice_row_typed_scalar(1),
        ScalarValue::Decimal128 {
            value: i128::from(u64::MAX),
            precision: 20,
            scale: 0,
        }
    );
    assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());

    // 2. Drifted `Utf8`, `Float64`, and `Bool` values on a predicate-dropped row raise
    //    `TypeMismatch` at the exact byte offset under both `Duplicates::Last` and `First`.
    let head = "status=503 big_num=-7\n";
    for dup in [Duplicates::Last, Duplicates::First] {
        for bad_val in ["oops", "1.5", "true"] {
            let data = alloc::format!("{head}status=200 big_num={bad_val}\n");
            let reader = LogfmtProjectedReader::new(
                Arc::new(VecRa(Arc::from(data.as_bytes()), true)),
                LogfmtOptions {
                    duplicates: dup,
                    ..Default::default()
                },
                vec![String::from("status"), String::from("big_num")],
                vec![LogicalType::Int64, dec20.clone()],
                pred_ge_500.clone(),
                None,
            );
            assert!(reader.pushes_raw_predicates());
            let mut c = reader.new_cursor();
            let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
            let err = c.next_batch(&mut b, &NeverCancel).unwrap_err();
            assert_eq!(
                err.kind,
                SourceErrorKind::TypeMismatch,
                "dup={dup:?} bad_val={bad_val}"
            );
            assert_eq!(
                err.offset,
                Some(head.len() as u64),
                "dup={dup:?} bad_val={bad_val}"
            );
        }
    }

    // 3. `Decimal(19, 0)` rejects `UInt64` (`> i64::MAX`) on a predicate-dropped row.
    let data19 = alloc::format!("{head}status=200 big_num=18446744073709551615\n");
    let r19 = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(data19.as_bytes()), true)),
        LogfmtOptions::default(),
        vec![String::from("status"), String::from("big_num")],
        vec![LogicalType::Int64, dec19],
        pred_ge_500,
        None,
    );
    assert!(r19.pushes_raw_predicates());
    let mut c19 = r19.new_cursor();
    let mut b19 = OwnedBatch::dense(Vec::new(), 0, 0);
    let err19 = c19.next_batch(&mut b19, &NeverCancel).unwrap_err();
    assert_eq!(err19.kind, SourceErrorKind::TypeMismatch);
    assert_eq!(err19.offset, Some(head.len() as u64));
}

struct CappedBudget {
    limit: usize,
    used: AtomicUsize,
}

impl CappedBudget {
    fn new(limit: usize) -> Self {
        Self {
            limit,
            used: AtomicUsize::new(0),
        }
    }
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
            match self
                .used
                .compare_exchange_weak(cur, next, Ordering::AcqRel, Ordering::Relaxed)
            {
                Ok(_) => return true,
                Err(actual) => cur = actual,
            }
        }
    }

    fn release(&self, bytes: usize) {
        self.used.fetch_sub(bytes, Ordering::AcqRel);
    }
}

#[cfg(not(miri))]
#[test]
fn proj_pop_last_reclaims_large_rejected_buffers_under_budget() {
    let large_esc = alloc::format!("rej\\\"{}", "x".repeat(PACK_LIMIT + 64));
    let kept_msg = String::from("matching_row_outline_payload_kept");
    let mut buf = Vec::with_capacity(22 * (PACK_LIMIT + 128));
    // 10 rejected >1 MiB escaped rows before the matching row (empty `pack`).
    for _ in 0..10 {
        buf.extend_from_slice(alloc::format!("msg=\"{large_esc}\" status=200\n").as_bytes());
    }
    // 1 matching row populating `pack` so subsequent rejected large rows also exercise the
    // non-empty `pack` flush + reclaim path.
    buf.extend_from_slice(alloc::format!("msg={kept_msg} status=503\n").as_bytes());
    // 10 more rejected >1 MiB escaped rows (20 total >20 MiB > 8 MiB budget).
    for _ in 0..10 {
        buf.extend_from_slice(alloc::format!("msg=\"{large_esc}\" status=200\n").as_bytes());
    }

    let budget = Arc::new(CappedBudget::new(8 * 1024 * 1024));
    let acct: Arc<dyn BudgetAccount> = Arc::clone(&budget) as Arc<dyn BudgetAccount>;
    let reader = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(buf), true)),
        LogfmtOptions::default(),
        vec![String::from("msg"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        vec![ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }],
        None,
    )
    .with_budget(Some(acct));
    assert!(reader.pushes_raw_predicates());

    let mut cur = reader.new_cursor();
    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
    assert_eq!(batch.raw_len, 1);
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8(kept_msg)
    );
    assert_eq!(
        batch.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(503)
    );
    let ColumnData::StringView { buffers, .. } = &batch.columns[0].data else {
        panic!("expected StringView column");
    };
    assert!(
        buffers.len() <= 2,
        "reclaimed large rejected buffers must not accumulate (len={})",
        buffers.len()
    );
    assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
    drop(batch);
    assert_eq!(budget.used.load(Ordering::Acquire), 0);
}

#[test]
fn non_slice_read_at_bom_error_offsets_and_io_error_recovery() {
    // 1. Line-1 syntax error with BOM: non-slice ReadAt matches slice ReadAt offset exactly.
    let syn_line1 = b"\xEF\xBB\xBFid=1 msg=\"unterminated\n";
    let r_slice = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(syn_line1.as_slice()), true)),
        LogfmtOptions::default(),
        vec![String::from("id"), String::from("msg")],
        vec![LogicalType::Int64, LogicalType::Utf8],
        Vec::new(),
        None,
    );
    let r_ra = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(syn_line1.as_slice()), false)),
        LogfmtOptions::default(),
        vec![String::from("id"), String::from("msg")],
        vec![LogicalType::Int64, LogicalType::Utf8],
        Vec::new(),
        None,
    );
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    let e_slice = r_slice
        .new_cursor()
        .next_batch(&mut b, &NeverCancel)
        .unwrap_err();
    let e_ra = r_ra
        .new_cursor()
        .next_batch(&mut b, &NeverCancel)
        .unwrap_err();
    assert_eq!(e_ra.kind, e_slice.kind);
    assert_eq!(e_ra.offset, e_slice.offset);
    assert_eq!(e_ra.offset, Some(12));

    // 2. Line-1 type mismatch with BOM: `base_off == 3`, exact byte offset parity.
    let drift_line1 = b"\xEF\xBB\xBFid=bad\n";
    let rs_d1 = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(drift_line1.as_slice()), true)),
        LogfmtOptions::default(),
        vec![String::from("id")],
        vec![LogicalType::Int64],
        Vec::new(),
        None,
    );
    let rr_d1 = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(drift_line1.as_slice()), false)),
        LogfmtOptions::default(),
        vec![String::from("id")],
        vec![LogicalType::Int64],
        Vec::new(),
        None,
    );
    let es_d1 = rs_d1
        .new_cursor()
        .next_batch(&mut b, &NeverCancel)
        .unwrap_err();
    let er_d1 = rr_d1
        .new_cursor()
        .next_batch(&mut b, &NeverCancel)
        .unwrap_err();
    assert_eq!(er_d1.kind, SourceErrorKind::TypeMismatch);
    assert_eq!(er_d1.offset, es_d1.offset);
    assert_eq!(er_d1.offset, Some(3));

    // 3. Past-64 KiB boundary with BOM: both syntax and type errors match slice offsets.
    let mut big = Vec::with_capacity(72 * 1024);
    big.extend_from_slice(b"\xEF\xBB\xBF");
    while big.len() < 68 * 1024 {
        big.extend_from_slice(b"id=1 msg=padding_line_for_64k_boundary_check\n");
    }
    let err_line_off = big.len() as u64;
    big.extend_from_slice(b"id=oops msg=drift\n");
    let rs_big = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(big.as_slice()), true)),
        LogfmtOptions::default(),
        vec![String::from("id"), String::from("msg")],
        vec![LogicalType::Int64, LogicalType::Utf8],
        Vec::new(),
        None,
    );
    let rr_big = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(big.as_slice()), false)),
        LogfmtOptions::default(),
        vec![String::from("id"), String::from("msg")],
        vec![LogicalType::Int64, LogicalType::Utf8],
        Vec::new(),
        None,
    );
    let drain_err = |r: &LogfmtProjectedReader| {
        let mut c = r.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        loop {
            match c.next_batch(&mut batch, &NeverCancel) {
                Ok(true) => {}
                Ok(false) => panic!("expected error"),
                Err(e) => return e,
            }
        }
    };
    let es_big = drain_err(&rs_big);
    let er_big = drain_err(&rr_big);
    assert_eq!(er_big.kind, SourceErrorKind::TypeMismatch);
    assert_eq!(er_big.offset, es_big.offset);
    assert_eq!(er_big.offset, Some(err_line_off));

    // 4. Transient `read_exact_at` I/O error truncates `carry` cleanly so retry succeeds.
    struct FlakyRa {
        data: Arc<[u8]>,
        fail_once: AtomicBool,
    }
    impl ReadAt for FlakyRa {
        fn len(&self) -> u64 {
            self.data.len() as u64
        }
        fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
            if self.fail_once.swap(false, Ordering::AcqRel) {
                return Err(crate::host::IoError::Other);
            }
            let s = off as usize;
            buf.copy_from_slice(&self.data[s..s + buf.len()]);
            Ok(())
        }
    }
    let flaky_data = b"\xEF\xBB\xBFid=10\nid=20\n";
    let flaky = Arc::new(FlakyRa {
        data: Arc::from(flaky_data.as_slice()),
        fail_once: AtomicBool::new(false),
    });
    let rf = LogfmtProjectedReader::new(
        Arc::clone(&flaky) as Arc<dyn ReadAt>,
        LogfmtOptions::default(),
        vec![String::from("id")],
        vec![LogicalType::Int64],
        Vec::new(),
        None,
    );
    // Arm transient failure after construction sniffing.
    flaky.fail_once.store(true, Ordering::Release);
    let mut cf = rf.new_cursor();
    let err_io = cf.next_batch(&mut b, &NeverCancel).unwrap_err();
    assert!(matches!(err_io.kind, SourceErrorKind::Io(_)));
    // Retry must succeed cleanly with zero leftover zero bytes in `carry`.
    assert!(cf.next_batch(&mut b, &NeverCancel).unwrap());
    assert_eq!(b.raw_len, 2);
    assert_eq!(
        b.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(10)
    );
    assert_eq!(
        b.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Int64(20)
    );
    assert!(!cf.next_batch(&mut b, &NeverCancel).unwrap());
}

#[cfg(not(miri))]
#[test]
fn non_slice_read_at_enforces_exact_max_logfmt_line_bytes_bound() {
    /// Virtual non-slice [`ReadAt`] yielding `lead`, a second line `mid_prefix + 'a'* + optional
    /// '\n'` of exact buffered length `mid_len`, and optional `tail` without allocating 16 MiB.
    struct VirtualLongLineRa {
        lead: &'static [u8],
        mid_prefix: &'static [u8],
        mid_len: usize,
        mid_newline: bool,
        tail: &'static [u8],
        max_read_end: AtomicUsize,
    }
    impl ReadAt for VirtualLongLineRa {
        fn len(&self) -> u64 {
            (self.lead.len() + self.mid_len + self.tail.len()) as u64
        }
        fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
            let start = off as usize;
            let end = start + buf.len();
            self.max_read_end.fetch_max(end, Ordering::AcqRel);
            let lead_end = self.lead.len();
            let mid_end = lead_end + self.mid_len;
            let mid_pref_end = lead_end + self.mid_prefix.len();
            for (i, slot) in buf.iter_mut().enumerate() {
                let pos = start + i;
                *slot = if pos < lead_end {
                    self.lead[pos]
                } else if pos < mid_pref_end {
                    self.mid_prefix[pos - lead_end]
                } else if pos < mid_end {
                    if self.mid_newline && pos + 1 == mid_end {
                        b'\n'
                    } else {
                        b'a'
                    }
                } else {
                    self.tail[pos - mid_end]
                };
            }
            Ok(())
        }
    }

    let make_reader = |mid_len: usize, mid_newline: bool, tail: &'static [u8]| {
        let ra = Arc::new(VirtualLongLineRa {
            lead: b"id=1\n",
            mid_prefix: b"id=2 pad=",
            mid_len,
            mid_newline,
            tail,
            max_read_end: AtomicUsize::new(0),
        });
        let reader = LogfmtProjectedReader::new(
            Arc::clone(&ra) as Arc<dyn ReadAt>,
            LogfmtOptions::default(),
            vec![String::from("id")],
            vec![LogicalType::Int64],
            Vec::new(),
            None,
        );
        (ra, reader)
    };

    let drain_ids = |reader: &LogfmtProjectedReader| -> Result<Vec<i64>, SourceError> {
        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        let mut ids = Vec::new();
        while cur.next_batch(&mut batch, &NeverCancel)? {
            for r in 0..batch.raw_len {
                let ScalarValue::Int64(v) = batch.columns[0].slice_row_typed_scalar(r) else {
                    panic!("expected Int64");
                };
                ids.push(v);
            }
        }
        Ok(ids)
    };

    // 1. Exact `MAX_LOGFMT_LINE_BYTES` buffered line ending in `\n` (unaligned after `id=1\n`)
    //    followed by another line succeeds without exceeding the buffer bound.
    let (_, r_exact_nl) = make_reader(MAX_LOGFMT_LINE_BYTES, true, b"id=3\n");
    assert_eq!(drain_ids(&r_exact_nl).unwrap(), vec![1, 2, 3]);

    // 2. Exact `MAX_LOGFMT_LINE_BYTES` buffered line at EOF (no trailing `\n`) succeeds.
    let (_, r_exact_eof) = make_reader(MAX_LOGFMT_LINE_BYTES, false, b"");
    assert_eq!(drain_ids(&r_exact_eof).unwrap(), vec![1, 2]);

    // 3. `MAX_LOGFMT_LINE_BYTES + 1` bytes (both `\n`-terminated and EOF-terminated) fail
    //    strictly at the line start offset without reading past `lead.len() + MAX_LOGFMT_LINE_BYTES`.
    for (mid_newline, tail) in [(true, b"id=3\n".as_slice()), (false, b"".as_slice())] {
        let (ra, r_over) = make_reader(MAX_LOGFMT_LINE_BYTES + 1, mid_newline, tail);
        let err = drain_ids(&r_over).unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
        assert_eq!(err.offset, Some(5));
        assert!(
            ra.max_read_end.load(Ordering::Acquire) <= 5 + MAX_LOGFMT_LINE_BYTES,
            "carry read must never exceed MAX_LOGFMT_LINE_BYTES beyond line start"
        );
    }
}

#[test]
fn mixed_logfmt_and_clf_auto_with_pushed_raw_predicates() {
    // 8 leading logfmt lines ensure `LogfmtMode::Auto` sniffs `DetectedLogFormat::Logfmt`,
    // routing execution through `drain_chunk_raw_proj` -> `drain_fallback_line` ->
    // `parse_clf_line_into_sink` -> `ProjSink::on_close` + `pop_last` for the CLF lines.
    let mut data = String::new();
    for i in 0..8usize {
        let st = if i == 3 { 500 } else { 200 };
        data.push_str(&alloc::format!(
            "host=web-{i} status={st} path=/logfmt_leading_path_{i:02}\n"
        ));
    }
    // Rejected CLF line (status=200) and matching CLF line (status=503), both with >12 B paths.
    data.push_str(
        "127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] \"GET /clf_rejected_outline_path HTTP/1.1\" 200 100\n",
    );
    data.push_str(
        "10.0.0.2 - alice [10/Oct/2000:13:55:37 -0700] \"POST /clf_matching_outline_path HTTP/1.1\" 503 42\n",
    );
    // Trailing logfmt lines confirming `pack` stays coherent after CLF `pop_last`.
    data.push_str("host=web-9 status=204 path=/logfmt_dropped_tail\n");
    data.push_str("host=web-10 status=502 path=/logfmt_matching_tail_path\n");

    let pred = vec![ScanPredicate {
        col: 1,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    }];
    for dup in [Duplicates::Last, Duplicates::First] {
        let reader = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(data.as_bytes()), true)),
            LogfmtOptions {
                mode: LogfmtMode::Auto,
                duplicates: dup,
                ..Default::default()
            },
            vec![
                String::from("host"),
                String::from("status"),
                String::from("path"),
            ],
            vec![LogicalType::Utf8, LogicalType::Int64, LogicalType::Utf8],
            pred.clone(),
            None,
        );
        assert_eq!(reader.detected, DetectedLogFormat::Logfmt);
        assert!(reader.pushes_raw_predicates());
        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
        assert_eq!(batch.raw_len, 3, "dup={dup:?}");
        let expected = [
            ("web-3", 500i64, "/logfmt_leading_path_03"),
            ("10.0.0.2", 503i64, "/clf_matching_outline_path"),
            ("web-10", 502i64, "/logfmt_matching_tail_path"),
        ];
        for (r, &(eh, es, ep)) in expected.iter().enumerate() {
            assert_eq!(
                batch.columns[0].slice_row_typed_scalar(r),
                ScalarValue::Utf8(String::from(eh)),
                "dup={dup:?} row={r} host"
            );
            assert_eq!(
                batch.columns[1].slice_row_typed_scalar(r),
                ScalarValue::Int64(es),
                "dup={dup:?} row={r} status"
            );
            assert_eq!(
                batch.columns[2].slice_row_typed_scalar(r),
                ScalarValue::Utf8(String::from(ep)),
                "dup={dup:?} row={r} path"
            );
        }
        assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
    }
}

#[test]
fn utf8_pushed_predicates_null_vs_quoted_null_and_escaped_dups() {
    let data = concat!(
        "id=1 msg=null\n",
        "id=2 msg=\"null\"\n",
        "id=3\n",
        "id=4 msg=alpha\n",
        "id=5 msg=\"alpha\\nline\"\n",
        "id=6 msg=\"middle\"\n",
        "id=7 msg=\"zebra\"\n",
        "id=8 msg=null msg=\"null\"\n",
        "id=9 msg=\"alpha\" msg=null\n",
        "id=10 msg=\"zebra\" msg=\"beta\"\n",
        "id=11 msg=\"a\\\"b\" msg=\"zzz\"\n",
    );
    let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_bytes()), true));

    let run = |dup: Duplicates, op: PredicateOp| -> Vec<i64> {
        let reader = LogfmtProjectedReader::new(
            Arc::clone(&ra),
            LogfmtOptions {
                duplicates: dup,
                typed_scalars: true,
                ..Default::default()
            },
            vec![String::from("id"), String::from("msg")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![ScanPredicate { col: 1, op }],
            None,
        );
        assert!(reader.pushes_raw_predicates());
        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        let mut ids = Vec::new();
        while cur.next_batch(&mut batch, &NeverCancel).unwrap() {
            for r in 0..batch.raw_len {
                let ScalarValue::Int64(id) = batch.columns[0].slice_row_typed_scalar(r) else {
                    panic!("expected Int64 id");
                };
                ids.push(id);
            }
        }
        ids
    };

    // `msg != "null"` (SQL 3VL: NULL -> false, quoted `"null"` -> false, others -> true).
    assert_eq!(
        run(
            Duplicates::Last,
            PredicateOp::Cmp(CmpOp::Ne, ScalarValue::Utf8(String::from("null")))
        ),
        vec![4, 5, 6, 7, 10, 11]
    );
    assert_eq!(
        run(
            Duplicates::First,
            PredicateOp::Cmp(CmpOp::Ne, ScalarValue::Utf8(String::from("null")))
        ),
        vec![4, 5, 6, 7, 9, 10, 11]
    );

    // `msg < "middle"`.
    assert_eq!(
        run(
            Duplicates::Last,
            PredicateOp::Cmp(CmpOp::Lt, ScalarValue::Utf8(String::from("middle")))
        ),
        vec![4, 5, 10]
    );
    assert_eq!(
        run(
            Duplicates::First,
            PredicateOp::Cmp(CmpOp::Lt, ScalarValue::Utf8(String::from("middle")))
        ),
        vec![4, 5, 9, 11]
    );

    // `msg IS NULL` (unquoted `null` and absent match; quoted `"null"` does NOT).
    assert_eq!(run(Duplicates::Last, PredicateOp::IsNull), vec![1, 3, 9]);
    assert_eq!(run(Duplicates::First, PredicateOp::IsNull), vec![1, 3, 8]);

    // `msg IS NOT NULL`.
    assert_eq!(
        run(Duplicates::Last, PredicateOp::IsNotNull),
        vec![2, 4, 5, 6, 7, 8, 10, 11]
    );
    assert_eq!(
        run(Duplicates::First, PredicateOp::IsNotNull),
        vec![2, 4, 5, 6, 7, 9, 10, 11]
    );
}

#[cfg(feature = "std")]
#[test]
fn parallel_multi_morsel_budget_denial_returns_deterministic_oom() {
    let mut buf = Vec::with_capacity(420 * 1024);
    for i in 0..6000usize {
        let line = alloc::format!(
            "id={i} host=worker_node_outline_{i:05}.internal msg=\"budget_test_payload_value_{i:05}\"\n"
        );
        buf.extend_from_slice(line.as_bytes());
    }
    assert!(
        build_morsel_ranges(&buf, 4).len() >= 4,
        "input must span at least 4 morsels"
    );
    let pool = crate::host::ThreadPoolExecutor::new(4);

    for dup in [Duplicates::Last, Duplicates::First] {
        for cap in [0usize, 32 * 1024, 96 * 1024] {
            for _ in 0..4 {
                let budget = Arc::new(CappedBudget::new(cap));
                let acct: Arc<dyn BudgetAccount> = Arc::clone(&budget) as Arc<dyn BudgetAccount>;
                let err = read_logfmt_table_batches_parallel_with_budget(
                    &buf,
                    LogfmtOptions {
                        duplicates: dup,
                        ..Default::default()
                    },
                    Some(acct),
                    &pool,
                    &NeverCancel,
                )
                .unwrap_err();
                assert_eq!(
                    err.kind,
                    SourceErrorKind::OutOfMemory,
                    "dup={dup:?} cap={cap} must deterministically report OutOfMemory (not Cancelled)"
                );
                assert_eq!(
                    budget.used.load(Ordering::Acquire),
                    0,
                    "all reserved pack buffers must be released on parallel OOM"
                );
            }
        }
    }
}

#[test]
fn morsel_builder_releases_cols_on_eof_flush() {
    let mut exact_batch = Vec::with_capacity(BATCH_SIZE * 24);
    let mut exact_batch_fallback = Vec::with_capacity(BATCH_SIZE * 24);
    let mut partial_batch = Vec::with_capacity(32 * 24);
    for i in 0..BATCH_SIZE {
        let line = alloc::format!("id={i} msg=morsel_row_value_{i:04}\n");
        exact_batch.extend_from_slice(line.as_bytes());
        if i + 1 < BATCH_SIZE {
            exact_batch_fallback.extend_from_slice(line.as_bytes());
        } else {
            exact_batch_fallback
                .extend_from_slice(alloc::format!("id={i} msg=\"morsel_esc\\\"row\"\n").as_bytes());
        }
        if i < 32 {
            partial_batch.extend_from_slice(line.as_bytes());
        }
    }
    let exact_batch_no_nl = &exact_batch[..exact_batch.len() - 1];
    let exact_batch_fallback_no_nl = &exact_batch_fallback[..exact_batch_fallback.len() - 1];
    let mut exact_batch_fallback_plus_one = exact_batch_fallback.clone();
    exact_batch_fallback_plus_one
        .extend_from_slice(alloc::format!("id={BATCH_SIZE} msg=tail_row\n").as_bytes());

    for dup in [Duplicates::Last, Duplicates::First] {
        let opts = LogfmtOptions {
            duplicates: dup,
            ..Default::default()
        };
        for (label, input, expected_batches, expected_rows, expect_esc_last) in [
            ("empty", b"".as_slice(), 0usize, 0usize, false),
            (
                "bom_only",
                b"\xEF\xBB\xBF".as_slice(),
                0usize,
                0usize,
                false,
            ),
            ("blank_only", b"   \n\n".as_slice(), 0usize, 0usize, false),
            ("partial", partial_batch.as_slice(), 1usize, 32usize, false),
            (
                "exact_batch",
                exact_batch.as_slice(),
                1usize,
                BATCH_SIZE,
                false,
            ),
            (
                "exact_batch_no_nl",
                exact_batch_no_nl,
                1usize,
                BATCH_SIZE,
                false,
            ),
            (
                "exact_batch_fallback",
                exact_batch_fallback.as_slice(),
                1usize,
                BATCH_SIZE,
                true,
            ),
            (
                "exact_batch_fallback_no_nl",
                exact_batch_fallback_no_nl,
                1usize,
                BATCH_SIZE,
                true,
            ),
            (
                "exact_batch_fallback_plus_one",
                exact_batch_fallback_plus_one.as_slice(),
                2usize,
                BATCH_SIZE + 1,
                true,
            ),
        ] {
            let m = decode_morsel(
                input,
                0,
                DetectedLogFormat::Logfmt,
                opts,
                None,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(m.batches.len(), expected_batches, "{label} dup={dup:?}");
            assert_eq!(
                m.batches.iter().map(|b| b.raw_len).sum::<usize>(),
                expected_rows,
                "{label} dup={dup:?}"
            );
            if expect_esc_last {
                assert_eq!(
                    m.batches[0].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
                    ScalarValue::Utf8(String::from("morsel_esc\"row")),
                    "{label} dup={dup:?}"
                );
            }
            assert!(
                m.cols.is_empty() && m.cols.capacity() == 0,
                "{label} dup={dup:?} must hold zero AdaptiveCol buffers after EOF flush"
            );
        }
    }

    // Direct `decode_morsel_via_sink` (`Duplicates::First`) must defer flushing until a
    // subsequent `on_open` or trailing `flush_batch(false)`, never eagerly re-arming at EOF.
    let opts_first = LogfmtOptions {
        duplicates: Duplicates::First,
        ..Default::default()
    };
    for (label, input) in [
        ("via_sink_exact", exact_batch.as_slice()),
        ("via_sink_exact_no_nl", exact_batch_no_nl),
        ("via_sink_exact_fallback", exact_batch_fallback.as_slice()),
        ("via_sink_exact_fallback_no_nl", exact_batch_fallback_no_nl),
    ] {
        let mut b = MorselBuilder::new(None);
        decode_morsel_via_sink(input, 0, false, opts_first, &NeverCancel, &mut b).unwrap();
        assert!(
            b.batches.is_empty() && b.rows_in_batch == BATCH_SIZE,
            "{label}: on_close must not eagerly flush/rearm at EOF"
        );
        assert!(b.flush_batch(false), "{label}");
        assert_eq!(b.batches.len(), 1, "{label}");
        assert_eq!(b.batches[0].raw_len, BATCH_SIZE, "{label}");
        assert_eq!(b.rows_in_batch, 0, "{label}");
        assert!(
            b.cols.is_empty() && b.cols.capacity() == 0,
            "{label}: trailing flush_batch(false) must release cols"
        );
    }

    // `BATCH_SIZE + 1` rows via `decode_morsel_via_sink` flushes batch 1 on row `BATCH_SIZE + 1`
    // (`on_open`) without double-flushing and releases `cols` on trailing `flush_batch(false)`.
    let mut b = MorselBuilder::new(None);
    decode_morsel_via_sink(
        exact_batch_fallback_plus_one.as_slice(),
        0,
        false,
        opts_first,
        &NeverCancel,
        &mut b,
    )
    .unwrap();
    assert_eq!(b.batches.len(), 1);
    assert_eq!(b.batches[0].raw_len, BATCH_SIZE);
    assert_eq!(b.rows_in_batch, 1);
    assert!(b.flush_batch(false));
    assert_eq!(b.batches.len(), 2);
    assert_eq!(b.batches[1].raw_len, 1);
    assert_eq!(b.rows_in_batch, 0);
    assert!(b.cols.is_empty() && b.cols.capacity() == 0);

    // Exact-`BATCH_SIZE` morsel ending with trailing blank lines and `# comments` (including
    // an anomaly comment with quotes/UTF-8) must NOT eagerly call `flush_batch(true)` inside
    // the `decode_morsel` loop; only the trailing `flush_batch(false)` reserves batch 1.
    struct BudgetProbeCancel {
        budget: Arc<CappedBudget>,
        checks: AtomicUsize,
        max_used_during_loop: AtomicUsize,
    }
    impl CancelToken for BudgetProbeCancel {
        fn is_cancelled(&self) -> bool {
            self.checks.fetch_add(1, Ordering::Relaxed);
            let used = self.budget.used.load(Ordering::Acquire);
            self.max_used_during_loop.fetch_max(used, Ordering::AcqRel);
            false
        }
    }

    let mut trailing_junk = Vec::new();
    for _ in 0..128 {
        trailing_junk.extend_from_slice(b"   \n# trailing comment\r\n");
    }
    trailing_junk.extend_from_slice(b"# caf\xC3\xA9 \"unclosed quote in comment\n   \t  ");

    let mut exact_with_trailing = exact_batch.clone();
    exact_with_trailing.extend_from_slice(&trailing_junk);
    let mut exact_fallback_with_trailing = exact_batch_fallback.clone();
    exact_fallback_with_trailing.extend_from_slice(&trailing_junk);

    for (label, input, expect_esc_last) in [
        (
            "exact_trailing_blanks_comments",
            &exact_with_trailing,
            false,
        ),
        (
            "exact_fallback_trailing_blanks_comments",
            &exact_fallback_with_trailing,
            true,
        ),
    ] {
        let budget = Arc::new(CappedBudget::new(256 * 1024));
        let probe = BudgetProbeCancel {
            budget: Arc::clone(&budget),
            checks: AtomicUsize::new(0),
            max_used_during_loop: AtomicUsize::new(0),
        };
        let m = decode_morsel(
            input.as_slice(),
            0,
            DetectedLogFormat::Logfmt,
            LogfmtOptions::default(),
            Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>),
            &probe,
        )
        .unwrap();
        assert!(
            probe.checks.load(Ordering::Relaxed) >= 10,
            "{label}: probe must fire after row BATCH_SIZE and trailing blanks/comments"
        );
        assert_eq!(
            probe.max_used_during_loop.load(Ordering::Acquire),
            0,
            "{label}: decode_morsel must not eagerly flush/rearm before EOF on trailing blanks/comments"
        );
        assert_eq!(m.batches.len(), 1, "{label}");
        assert_eq!(m.batches[0].raw_len, BATCH_SIZE, "{label}");
        if expect_esc_last {
            assert_eq!(
                m.batches[0].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
                ScalarValue::Utf8(String::from("morsel_esc\"row")),
                "{label}"
            );
        }
        assert!(
            m.cols.is_empty() && m.cols.capacity() == 0,
            "{label}: trailing flush_batch(false) must release cols"
        );
        assert!(
            budget.used.load(Ordering::Acquire) > 0,
            "{label}: final flush_batch(false) must reserve batch 1"
        );
        drop(m);
        assert_eq!(
            budget.used.load(Ordering::Acquire),
            0,
            "{label}: dropping morsel must release all reserved bytes"
        );
    }
}

#[test]
fn morsel_sink_on_open_boundary_errors_and_budget() {
    let opts_first = LogfmtOptions {
        duplicates: Duplicates::First,
        ..Default::default()
    };

    // Build `BATCH_SIZE` rows with two >12 B outline string columns (~43 KiB each).
    let mut exact_two_cols = Vec::with_capacity(BATCH_SIZE * 56);
    for i in 0..BATCH_SIZE {
        exact_two_cols.extend_from_slice(
            alloc::format!("a=alpha_row_value_{i:04} b=bravo_row_value_{i:04}\n").as_bytes(),
        );
    }
    let col_pack_bytes = BATCH_SIZE * "alpha_row_value_0000".len();

    // 1. `MorselSink::on_open` hits budget denial inside `flush_batch(true)` on row
    // `BATCH_SIZE + 1` — both on column 0 (cap < 1 col) and mid-flush on column 1
    // (1 col < cap < 2 cols, verifying column 0's reservation is rolled back).
    let mut plus_one = exact_two_cols.clone();
    plus_one.extend_from_slice(b"a=alpha_tail_value_2048 b=bravo_tail_value_2048\n");
    for (label, cap) in [
        ("deny_col0", 1024usize),
        ("deny_col1_partial_flush", col_pack_bytes + 1024),
    ] {
        let budget = Arc::new(CappedBudget::new(cap));
        let mut b = MorselBuilder::new(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
        let err = decode_morsel_via_sink(
            plus_one.as_slice(),
            0,
            false,
            opts_first,
            &NeverCancel,
            &mut b,
        )
        .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::OutOfMemory, "{label}");
        assert!(b.oom, "{label}");
        assert!(b.batches.is_empty(), "{label}");
        assert_eq!(
            budget.used.load(Ordering::Acquire),
            0,
            "{label}: failed flush_batch(true) must leave zero bytes reserved"
        );
        drop(b);
        assert_eq!(budget.used.load(Ordering::Acquire), 0, "{label}");
    }

    // 2a. Row `BATCH_SIZE + 1` fails syntax validation AFTER `on_open` flushed batch 1.
    let mut bad_syntax = exact_two_cols.clone();
    let bad_line_start = bad_syntax.len();
    let bad_prefix = b"a=alpha_tail_value_2048 b=";
    bad_syntax.extend_from_slice(bad_prefix);
    bad_syntax.extend_from_slice(b"\"unterminated_quote\n");
    let base_off = 37usize;
    {
        let budget = Arc::new(CappedBudget::new(256 * 1024));
        let mut b = MorselBuilder::new(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
        let err = decode_morsel_via_sink(
            bad_syntax.as_slice(),
            base_off,
            false,
            opts_first,
            &NeverCancel,
            &mut b,
        )
        .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::Corrupt);
        assert_eq!(
            err.offset,
            Some((base_off + bad_line_start + bad_prefix.len()) as u64)
        );
        assert_eq!(b.batches.len(), 1);
        assert_eq!(b.batches[0].raw_len, BATCH_SIZE);
        assert_eq!(
            budget.used.load(Ordering::Acquire),
            col_pack_bytes * 2,
            "batch 1 must remain accounted until MorselBuilder is dropped"
        );
        drop(b);
        assert_eq!(
            budget.used.load(Ordering::Acquire),
            0,
            "dropping MorselBuilder after syntax error must release batch 1"
        );
    }

    // 2b. Row `BATCH_SIZE + 1` hits OOM inside `push_val` (> PACK_LIMIT outline string) AFTER
    // `on_open` flushed batch 1.
    #[cfg(not(miri))]
    {
        let mut oom_push_val = exact_two_cols;
        oom_push_val.extend_from_slice(b"a=");
        oom_push_val.resize(oom_push_val.len() + PACK_LIMIT + 64, b'x');
        oom_push_val.push(b'\n');
        let budget = Arc::new(CappedBudget::new(256 * 1024));
        let mut b = MorselBuilder::new(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
        let err = decode_morsel_via_sink(
            oom_push_val.as_slice(),
            0,
            false,
            opts_first,
            &NeverCancel,
            &mut b,
        )
        .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
        assert!(b.oom);
        assert_eq!(b.batches.len(), 1);
        assert_eq!(b.batches[0].raw_len, BATCH_SIZE);
        assert_eq!(
            budget.used.load(Ordering::Acquire),
            col_pack_bytes * 2,
            "batch 1 must remain accounted until MorselBuilder is dropped"
        );
        drop(b);
        assert_eq!(
            budget.used.load(Ordering::Acquire),
            0,
            "dropping MorselBuilder after push_val OOM must release batch 1"
        );
    }
}

#[test]
fn projected_cursor_empty_and_bom_only_eof() {
    for as_slice in [true, false] {
        for input in [b"".as_slice(), b"\xEF\xBB\xBF".as_slice()] {
            let reader = LogfmtProjectedReader::new(
                Arc::new(VecRa(Arc::from(input), as_slice)),
                LogfmtOptions::default(),
                vec![String::from("id"), String::from("msg")],
                vec![LogicalType::Int64, LogicalType::Utf8],
                Vec::new(),
                None,
            );
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
            assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
        }
    }
}

#[test]
fn projected_reader_disables_raw_predicates_on_mixed_unsupported_or_oob() {
    let data = concat!(
        "status=200 score=1.5 msg=normal_row\n",
        "status=500 score=2.5 msg=\"escaped\\\"fallback\"\n",
        "status=404 score=0.5 msg=\"another\\\"row\"\n",
    );
    let supported = ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    };
    let unsupported_f64 = ScanPredicate {
        col: 1,
        op: PredicateOp::Cmp(CmpOp::Gt, ScalarValue::Float64(1.0)),
    };
    let unsupported_in = ScanPredicate {
        col: 0,
        op: PredicateOp::InList(vec![ScalarValue::Int64(500)]),
    };
    let oob_eq = ScanPredicate {
        col: 3,
        op: PredicateOp::IsNotNull,
    };
    let oob_far = ScanPredicate {
        col: usize::MAX,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
    };
    let pred_cases: &[(&str, Vec<ScanPredicate>)] = &[
        (
            "mixed_supported_f64",
            vec![supported.clone(), unsupported_f64],
        ),
        (
            "mixed_supported_inlist",
            vec![supported.clone(), unsupported_in],
        ),
        ("oob_only", vec![oob_eq.clone()]),
        ("mixed_supported_oob_eq", vec![supported.clone(), oob_eq]),
        ("mixed_supported_oob_far", vec![supported, oob_far]),
    ];

    for dup in [Duplicates::Last, Duplicates::First] {
        for as_slice in [true, false] {
            for (label, preds) in pred_cases {
                let reader = LogfmtProjectedReader::new(
                    Arc::new(VecRa(Arc::from(data.as_bytes()), as_slice)),
                    LogfmtOptions {
                        duplicates: dup,
                        ..Default::default()
                    },
                    vec![
                        String::from("status"),
                        String::from("score"),
                        String::from("msg"),
                    ],
                    vec![LogicalType::Int64, LogicalType::Float64, LogicalType::Utf8],
                    preds.clone(),
                    None,
                );
                assert!(
                    !reader.pushes_raw_predicates(),
                    "{label} dup={dup:?} as_slice={as_slice} must disable raw predicates"
                );
                assert!(
                    reader.predicates.is_empty(),
                    "{label} dup={dup:?} as_slice={as_slice} must not retain unused predicates"
                );
                let mut cur = reader.new_cursor();
                let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
                assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
                assert_eq!(
                    batch.raw_len, 3,
                    "{label} dup={dup:?} as_slice={as_slice} must drop zero rows"
                );
                assert_eq!(
                    batch.columns[0].slice_row_typed_scalar(0),
                    ScalarValue::Int64(200)
                );
                assert_eq!(
                    batch.columns[0].slice_row_typed_scalar(1),
                    ScalarValue::Int64(500)
                );
                assert_eq!(
                    batch.columns[0].slice_row_typed_scalar(2),
                    ScalarValue::Int64(404)
                );
                assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
            }
        }
    }
}

#[cfg(not(miri))]
#[test]
fn proj_pop_last_preserves_kept_large_buffer_across_rejected_followups() {
    let kept_large_1 = alloc::format!("KEPT_LARGE_1_{}", "a".repeat(PACK_LIMIT + 48));
    let kept_large_2_raw = alloc::format!("KEPT_LARGE_2\\\"{}", "b".repeat(PACK_LIMIT + 64));
    let kept_large_2_decoded = alloc::format!("KEPT_LARGE_2\"{}", "b".repeat(PACK_LIMIT + 64));
    let rej_large_esc = alloc::format!("REJ_LARGE\\\"{}", "z".repeat(PACK_LIMIT + 32));
    let kept_tail = String::from("kept_tail_outline_after_large_pops");

    let mut buf = Vec::with_capacity(4 * (PACK_LIMIT + 128));
    // 1. Kept `> PACK_LIMIT` row -> allocates dedicated `buffers[0]`, `pack` stays empty.
    buf.extend_from_slice(alloc::format!("msg={kept_large_1} status=500\n").as_bytes());
    // 2. Rejected `> PACK_LIMIT` fallback row immediately after kept large row -> must pop
    //    only its own `buffers[1]` without touching `buffers[0]`.
    buf.extend_from_slice(alloc::format!("msg=\"{rej_large_esc}\" status=200\n").as_bytes());
    // 3. Rejected inline (`<= 12 B`) fallback row immediately after kept large row.
    buf.extend_from_slice(b"msg=\"hi\\\"x\" status=201\n");
    // 4. Rejected null / absent fallback rows immediately after kept large row.
    buf.extend_from_slice(b"other=\"a\\\"b\" status=202\n");
    buf.extend_from_slice(b"msg=null other=\"c\\\"d\" status=203\n");
    // 5. Second kept `> PACK_LIMIT` fallback row -> allocates `buffers[1]`.
    buf.extend_from_slice(alloc::format!("msg=\"{kept_large_2_raw}\" status=502\n").as_bytes());
    // 6. Another rejected `> PACK_LIMIT` fallback row -> must pop only `buffers[2]`.
    buf.extend_from_slice(alloc::format!("msg=\"{rej_large_esc}\" status=204\n").as_bytes());
    // 7. Trailing kept outline row written into `pack` at `buf_idx = 2`.
    buf.extend_from_slice(alloc::format!("msg={kept_tail} status=503\n").as_bytes());

    let budget = Arc::new(CappedBudget::new(6 * 1024 * 1024));
    let acct: Arc<dyn BudgetAccount> = Arc::clone(&budget) as Arc<dyn BudgetAccount>;
    let reader = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(buf), true)),
        LogfmtOptions::default(),
        vec![String::from("msg"), String::from("status")],
        vec![LogicalType::Utf8, LogicalType::Int64],
        vec![ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }],
        None,
    )
    .with_budget(Some(acct));
    assert!(reader.pushes_raw_predicates());

    let mut cur = reader.new_cursor();
    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
    assert_eq!(batch.raw_len, 3);
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8(kept_large_1)
    );
    assert_eq!(
        batch.columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(500)
    );
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Utf8(kept_large_2_decoded)
    );
    assert_eq!(
        batch.columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int64(502)
    );
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(2),
        ScalarValue::Utf8(kept_tail)
    );
    assert_eq!(
        batch.columns[1].slice_row_typed_scalar(2),
        ScalarValue::Int64(503)
    );
    let ColumnData::StringView { buffers, .. } = &batch.columns[0].data else {
        panic!("expected StringView column");
    };
    assert_eq!(
        buffers.len(),
        3,
        "expected exactly 2 kept large buffers + 1 pack buffer (got {})",
        buffers.len()
    );
    assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
    drop(batch);
    assert_eq!(budget.used.load(Ordering::Acquire), 0);
}

#[cfg(not(miri))]
#[test]
fn non_slice_read_at_bom_line1_enforces_exact_max_logfmt_line_bytes_bound() {
    /// Virtual non-slice [`ReadAt`] starting with a 3-byte UTF-8 BOM followed directly by
    /// line 1 (`line1_prefix + 'a'* + optional '\n'`) of exact post-BOM length `line1_len`,
    /// plus optional `tail`.
    struct VirtualBomLine1Ra {
        line1_prefix: &'static [u8],
        line1_len: usize,
        line1_newline: bool,
        tail: &'static [u8],
        max_read_end: AtomicUsize,
    }
    impl ReadAt for VirtualBomLine1Ra {
        fn len(&self) -> u64 {
            (3 + self.line1_len + self.tail.len()) as u64
        }
        fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
            const BOM: [u8; 3] = [0xEF, 0xBB, 0xBF];
            let start = off as usize;
            let end = start + buf.len();
            self.max_read_end.fetch_max(end, Ordering::AcqRel);
            let pref_end = 3 + self.line1_prefix.len();
            let line1_end = 3 + self.line1_len;
            for (i, slot) in buf.iter_mut().enumerate() {
                let pos = start + i;
                *slot = if pos < 3 {
                    BOM[pos]
                } else if pos < pref_end {
                    self.line1_prefix[pos - 3]
                } else if pos < line1_end {
                    if self.line1_newline && pos + 1 == line1_end {
                        b'\n'
                    } else {
                        b'a'
                    }
                } else {
                    self.tail[pos - line1_end]
                };
            }
            Ok(())
        }
    }

    let make_reader = |line1_len: usize, line1_newline: bool, tail: &'static [u8]| {
        let ra = Arc::new(VirtualBomLine1Ra {
            line1_prefix: b"id=1 pad=",
            line1_len,
            line1_newline,
            tail,
            max_read_end: AtomicUsize::new(0),
        });
        let reader = LogfmtProjectedReader::new(
            Arc::clone(&ra) as Arc<dyn ReadAt>,
            LogfmtOptions::default(),
            vec![String::from("id")],
            vec![LogicalType::Int64],
            Vec::new(),
            None,
        );
        (ra, reader)
    };

    let drain_ids = |reader: &LogfmtProjectedReader| -> Result<Vec<i64>, SourceError> {
        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        let mut ids = Vec::new();
        while cur.next_batch(&mut batch, &NeverCancel)? {
            for r in 0..batch.raw_len {
                let ScalarValue::Int64(v) = batch.columns[0].slice_row_typed_scalar(r) else {
                    panic!("expected Int64");
                };
                ids.push(v);
            }
        }
        Ok(ids)
    };

    // 1. BOM + exact `MAX_LOGFMT_LINE_BYTES` line 1 ending in `\n` + tail line succeeds.
    let (_, r_exact_nl) = make_reader(MAX_LOGFMT_LINE_BYTES, true, b"id=2\n");
    assert_eq!(drain_ids(&r_exact_nl).unwrap(), vec![1, 2]);

    // 2. BOM + exact `MAX_LOGFMT_LINE_BYTES` line 1 at EOF (no trailing `\n`) succeeds.
    let (_, r_exact_eof) = make_reader(MAX_LOGFMT_LINE_BYTES, false, b"");
    assert_eq!(drain_ids(&r_exact_eof).unwrap(), vec![1]);

    // 3. BOM + `MAX_LOGFMT_LINE_BYTES + 1` on line 1 (both `\n`- and EOF-terminated) fails
    //    with `OutOfMemory` at byte offset 3 (immediately after BOM) without reading past
    //    `3 + MAX_LOGFMT_LINE_BYTES`.
    for (line1_newline, tail) in [(true, b"id=2\n".as_slice()), (false, b"".as_slice())] {
        let (ra, r_over) = make_reader(MAX_LOGFMT_LINE_BYTES + 1, line1_newline, tail);
        let err = drain_ids(&r_over).unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
        assert_eq!(err.offset, Some(3));
        assert!(
            ra.max_read_end.load(Ordering::Acquire) <= 3 + MAX_LOGFMT_LINE_BYTES,
            "carry read must never exceed MAX_LOGFMT_LINE_BYTES beyond BOM"
        );
    }
}

#[test]
fn projected_reader_duplicate_names_select_first_slot_for_narrow_and_wide() {
    let input = b"dup=42 other=ok\n";
    // Narrow path (`<= 16` columns): `iter().position` picks index 0.
    let narrow_names = vec![
        String::from("dup"),
        String::from("other"),
        String::from("dup"),
    ];
    let narrow_schema = vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Int64];
    let r_narrow = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(input.as_slice()), true)),
        LogfmtOptions::default(),
        narrow_names,
        narrow_schema,
        Vec::new(),
        None,
    );
    assert_eq!(r_narrow.find_col_fast(b"dup", 0, 3), Some(0));

    // Wide path (`> 16` columns): `BTreeMap::entry().or_insert` must also pick the first slot.
    let mut wide_names: Vec<String> = (0..16).map(|i| alloc::format!("k{i}")).collect();
    wide_names.push(String::from("dup"));
    wide_names.push(String::from("other"));
    wide_names.push(String::from("dup"));
    let mut wide_schema = vec![LogicalType::Utf8; 16];
    wide_schema.extend([LogicalType::Int64, LogicalType::Utf8, LogicalType::Int64]);
    let r_wide = LogfmtProjectedReader::new(
        Arc::new(VecRa(Arc::from(input.as_slice()), true)),
        LogfmtOptions::default(),
        wide_names,
        wide_schema,
        Vec::new(),
        None,
    );
    assert_eq!(r_wide.find_col_fast(b"dup", 0, 3), Some(16));

    for (label, reader, first_slot, dup_slot) in [
        ("narrow", &r_narrow, 0usize, 2usize),
        ("wide", &r_wide, 16usize, 18usize),
    ] {
        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap(), "{label}");
        assert_eq!(batch.raw_len, 1, "{label}");
        assert_eq!(
            batch.columns[first_slot].slice_row_typed_scalar(0),
            ScalarValue::Int64(42),
            "{label}"
        );
        assert_eq!(
            batch.columns[dup_slot].slice_row_typed_scalar(0),
            ScalarValue::Null,
            "{label}"
        );
        assert!(
            !cur.next_batch(&mut batch, &NeverCancel).unwrap(),
            "{label}"
        );
    }
}

#[test]
fn projected_cursor_fallback_at_max_rows_and_batch_boundary() {
    let input = b"id=1 msg=\"a\\\"b\"\nid=2 msg=after\n";
    let mut multi = Vec::with_capacity((BATCH_SIZE + 2) * 24);
    for i in 0..BATCH_SIZE - 1 {
        multi.extend_from_slice(alloc::format!("id={i} msg=plain_{i}\n").as_bytes());
    }
    multi
        .extend_from_slice(alloc::format!("id={} msg=\"esc\\\"row\"\n", BATCH_SIZE - 1).as_bytes());
    multi.extend_from_slice(alloc::format!("id={BATCH_SIZE} msg=tail\n").as_bytes());

    for as_slice in [true, false] {
        // 1. Fallback line (escaped quote) hitting `max_rows` stops immediately at line end.
        let r_max = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(input.as_slice()), as_slice)),
            LogfmtOptions::default(),
            vec![String::from("id"), String::from("msg")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            Vec::new(),
            Some(1),
        );
        let mut cur = r_max.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(
            cur.next_batch(&mut batch, &NeverCancel).unwrap(),
            "as_slice={as_slice}"
        );
        assert_eq!(batch.raw_len, 1, "as_slice={as_slice}");
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(1),
            "as_slice={as_slice}"
        );
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("a\"b")),
            "as_slice={as_slice}"
        );
        assert!(
            !cur.next_batch(&mut batch, &NeverCancel).unwrap(),
            "as_slice={as_slice}"
        );

        // 2. Fallback line as row `BATCH_SIZE` completes batch 1 and resumes cleanly on batch 2.
        let r_batch = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(multi.as_slice()), as_slice)),
            LogfmtOptions::default(),
            vec![String::from("id"), String::from("msg")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            Vec::new(),
            None,
        );
        let mut cur = r_batch.new_cursor();
        assert!(
            cur.next_batch(&mut batch, &NeverCancel).unwrap(),
            "as_slice={as_slice}"
        );
        assert_eq!(batch.raw_len, BATCH_SIZE, "as_slice={as_slice}");
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(BATCH_SIZE - 1),
            ScalarValue::Int64((BATCH_SIZE - 1) as i64),
            "as_slice={as_slice}"
        );
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
            ScalarValue::Utf8(String::from("esc\"row")),
            "as_slice={as_slice}"
        );
        assert!(
            cur.next_batch(&mut batch, &NeverCancel).unwrap(),
            "as_slice={as_slice}"
        );
        assert_eq!(batch.raw_len, 1, "as_slice={as_slice}");
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(BATCH_SIZE as i64),
            "as_slice={as_slice}"
        );
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("tail")),
            "as_slice={as_slice}"
        );
        assert!(
            !cur.next_batch(&mut batch, &NeverCancel).unwrap(),
            "as_slice={as_slice}"
        );
    }
}
