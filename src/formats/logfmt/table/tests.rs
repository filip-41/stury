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

// ---------------------------------------------------------------------------
// Shared test mocks & helpers
// ---------------------------------------------------------------------------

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
struct VirtualLongLineRa {
    lead: &'static [u8],
    mid_prefix: &'static [u8],
    mid_len: usize,
    mid_newline: bool,
    tail: &'static [u8],
    max_read_end: AtomicUsize,
}
#[cfg(not(miri))]
impl ReadAt for VirtualLongLineRa {
    fn len(&self) -> u64 {
        (self.lead.len() + self.mid_len + self.tail.len()) as u64
    }
    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
        let start = off as usize;
        self.max_read_end
            .fetch_max(start + buf.len(), Ordering::AcqRel);
        let (lead_end, mid_end) = (self.lead.len(), self.lead.len() + self.mid_len);
        let pref_end = lead_end + self.mid_prefix.len();
        for (i, slot) in buf.iter_mut().enumerate() {
            let pos = start + i;
            *slot = if pos < lead_end {
                self.lead[pos]
            } else if pos < pref_end {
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

fn sv_u(x: &str) -> ScalarValue {
    ScalarValue::Utf8(String::from(x))
}
fn sv_i(x: i64) -> ScalarValue {
    ScalarValue::Int64(x)
}
fn sv_f(x: f64) -> ScalarValue {
    ScalarValue::Float64(x)
}
fn sv_d(value: i128, precision: u8) -> ScalarValue {
    ScalarValue::Decimal128 {
        value,
        precision,
        scale: 0,
    }
}
fn opts_dup(duplicates: Duplicates) -> LogfmtOptions {
    LogfmtOptions {
        duplicates,
        ..Default::default()
    }
}
fn pred_ge(col: usize, v: i64) -> ScanPredicate {
    ScanPredicate {
        col,
        op: PredicateOp::Cmp(CmpOp::Ge, sv_i(v)),
    }
}
fn vec_ra(data: &[u8], as_slice: bool) -> Arc<dyn ReadAt> {
    Arc::new(VecRa(Arc::from(data), as_slice))
}
fn mk_proj(
    ra: Arc<dyn ReadAt>,
    opts: LogfmtOptions,
    cols: &[(&str, LogicalType)],
    preds: Vec<ScanPredicate>,
    max_rows: Option<usize>,
) -> LogfmtProjectedReader {
    let names = cols.iter().map(|(n, _)| String::from(*n)).collect();
    let schema = cols.iter().map(|(_, t)| t.clone()).collect();
    LogfmtProjectedReader::new(ra, opts, names, schema, preds, max_rows)
}
fn drain_one(r: &LogfmtProjectedReader) -> OwnedBatch {
    let mut c = r.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
    let mut extra = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(!c.next_batch(&mut extra, &NeverCancel).unwrap());
    b
}
fn drain_err(r: &LogfmtProjectedReader) -> SourceError {
    let mut c = r.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    loop {
        match c.next_batch(&mut b, &NeverCancel) {
            Ok(true) => {}
            Ok(false) => panic!("expected error"),
            Err(e) => return e,
        }
    }
}
fn drain_col0_i64(r: &LogfmtProjectedReader) -> Result<Vec<i64>, SourceError> {
    let mut c = r.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    let mut out = Vec::new();
    while c.next_batch(&mut b, &NeverCancel)? {
        for row in 0..b.raw_len {
            let ScalarValue::Int64(v) = b.columns[0].slice_row_typed_scalar(row) else {
                panic!("expected Int64");
            };
            out.push(v);
        }
    }
    Ok(out)
}
fn flatten_col(r: &LogfmtTableResult, ci: usize) -> Vec<ScalarValue> {
    let mut out = Vec::new();
    for b in &r.batches {
        for row in 0..b.raw_len {
            out.push(b.columns[ci].slice_row_typed_scalar(row));
        }
    }
    out
}
fn cell(b: &OwnedBatch, col: usize, row: usize) -> ScalarValue {
    b.columns[col].slice_row_typed_scalar(row)
}
fn pad_comments_to(target: usize) -> Vec<u8> {
    let mut buf = Vec::new();
    while buf.len() + 49 < target {
        buf.extend_from_slice(b"# comment header padding line for sniff boundary\n");
    }
    buf.push(b'#');
    buf.resize(target - 1, b' ');
    buf.push(b'\n');
    assert_eq!(buf.len(), target);
    buf
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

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
    assert_eq!(
        res.schema,
        vec![
            LogicalType::Utf8,
            LogicalType::Variant,
            LogicalType::Utf8,
            LogicalType::Float64,
            LogicalType::Bool,
        ]
    );
    assert_eq!(res.batches.len(), 1);
    let b = &res.batches[0];
    assert_eq!(b.raw_len, 5);
    assert_eq!(cell(b, 1, 3), sv_i(500));
    assert_eq!(cell(b, 1, 4), sv_u("bad"));
    assert_eq!(cell(b, 2, 1), sv_u("hello world from logfmt"));
    assert_eq!(cell(b, 2, 2), ScalarValue::Null);
    assert_eq!(cell(b, 4, 3), ScalarValue::Bool(true));
}

#[test]
fn adaptive_table_cross_batch_reconciliation_and_gt_2p53() {
    let mut buf = Vec::new();
    for i in 0..BATCH_SIZE {
        buf.extend_from_slice(alloc::format!("k=row-{i:05} n=9007199254740993\n").as_bytes());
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
    assert_eq!(cell(&res.batches[0], 1, 0), sv_i(9_007_199_254_740_993));
    assert_eq!(cell(&res.batches[0], 2, 0), ScalarValue::Null);
    assert_eq!(cell(&res.batches[1], 2, 0), sv_u("ok"));
}

#[test]
fn adaptive_table_cross_batch_gt_2p53_preserves_int64_in_next_batch() {
    let mut buf = Vec::new();
    for i in 0..BATCH_SIZE {
        buf.extend_from_slice(alloc::format!("k=row-{i:05} n=9007199254740993\n").as_bytes());
    }
    buf.extend_from_slice(b"k=b1-0 n=1\nk=b1-1 n=1.5\n");
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.batches.len(), 2);
    assert_eq!(res.schema, vec![LogicalType::Utf8, LogicalType::Variant]);
    assert_eq!(cell(&res.batches[1], 1, 0), sv_i(1));
    assert_eq!(cell(&res.batches[1], 1, 1), sv_f(1.5));
}

#[test]
fn adaptive_table_within_batch_i64_f64_variant_preserves_exact_types() {
    let r1 = read_logfmt_table_batches(
        b"n=1\nn=1.5\nn=bad\n",
        LogfmtOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(r1.schema, vec![LogicalType::Variant]);
    assert_eq!(flatten_col(&r1, 0), vec![sv_i(1), sv_f(1.5), sv_u("bad")]);

    let r2 = read_logfmt_table_batches(
        b"n=1.5\nn=2\nn=bad\n",
        LogfmtOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(r2.schema, vec![LogicalType::Variant]);
    assert_eq!(flatten_col(&r2, 0), vec![sv_f(1.5), sv_i(2), sv_u("bad")]);

    let r3 = read_logfmt_table_batches(
        b"n=1 n=1.5\nn=1.5 n=2\nn=bad\n",
        LogfmtOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(cell(&r3.batches[0], 0, 0), sv_f(1.5));
    assert_eq!(cell(&r3.batches[0], 0, 1), sv_i(2));
}

#[test]
fn adaptive_table_row0_null_then_value_omits_validity_bitmap() {
    let res =
        read_logfmt_table_batches(b"a=null a=1\na=2\n", LogfmtOptions::default(), &NeverCancel)
            .unwrap();
    assert_eq!(res.schema, vec![LogicalType::Int64]);
    assert!(res.batches[0].columns[0].validity().is_none());
    assert_eq!(flatten_col(&res, 0), vec![sv_i(1), sv_i(2)]);
}

#[test]
fn hoisted_auto_sniff_w3c_clf_and_logfmt() {
    let w3c_clf = concat!(
        "#Version: 1.0\n#Date: 2026-12-28\n",
        "192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] \"GET /index.html HTTP/1.1\" 200 123\n",
    )
    .as_bytes();
    assert_eq!(
        sniff_log_format(w3c_clf, LogfmtMode::Auto, true),
        DetectedLogFormat::ApacheClf
    );
    let clf = br#"192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] "GET /search?q=a=b&status=500 HTTP/1.1" 200 4120 "https://example.com/?hl=en" "Mozilla/5.0 (bot=1)""#;
    assert_eq!(
        sniff_log_format(clf, LogfmtMode::Auto, true),
        DetectedLogFormat::ApacheClf
    );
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
        let iu_utf8 = match (i == 3800, i % 3) {
            (true, _) => "oops",
            (_, 0) => "-7",
            (_, 1) => "18446744073709551615",
            _ => "null",
        };
        let iu_f64 = if i == 3800 {
            "4.5"
        } else if i % 2 == 0 {
            "-9"
        } else {
            "18446744073709551614"
        };
        buf.extend_from_slice(
            alloc::format!(
                "ts=2026-06-15T12:00:{:02}Z level=info service=gateway region=us-east status={st} ms={} f64_var={f64_var} big_i64_f64={big_i64_f64} f64_big_i64={f64_big_i64} iu_utf8={iu_utf8} iu_f64={iu_f64}{extra} msg=\"req {i}\"\n",
                i % 60,
                i % 950
            )
            .as_bytes(),
        );
    }
    assert!(build_morsel_ranges(&buf, 4).len() >= 3);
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
    for ci in 0..single.names.len() {
        assert_eq!(flatten_col(&single, ci), flatten_col(&par, ci), "col {ci}");
    }

    for col_name in ["f64_var", "big_i64_f64", "f64_big_i64", "iu_utf8", "iu_f64"] {
        let ci = par.names.iter().position(|n| n == col_name).unwrap();
        assert_eq!(par.schema[ci], LogicalType::Variant, "{col_name}");
        assert!(
            !flatten_col(&par, ci).iter().any(|v| matches!(
                v,
                ScalarValue::Decimal128 { value, .. } if i64::try_from(*value).is_ok()
            )),
            "column {col_name} must never emit Decimal128 for i64-range integers in Variant"
        );
    }
    let col_by = |name: &str| flatten_col(&par, par.names.iter().position(|n| n == name).unwrap());
    let v = col_by("f64_var");
    assert_eq!(
        (&v[0], &v[1], &v[3800]),
        (&sv_i(1), &sv_f(1.5), &sv_u("bad"))
    );
    let v = col_by("big_i64_f64");
    assert_eq!(
        (&v[0], &v[3800]),
        (&sv_i(9_007_199_254_740_993), &sv_f(2.5))
    );
    let v = col_by("f64_big_i64");
    assert_eq!(
        (&v[0], &v[1], &v[3800]),
        (&sv_i(3), &sv_f(3.25), &sv_i(9_007_199_254_740_993))
    );
    let v = col_by("iu_utf8");
    assert_eq!(
        (&v[0], &v[1], &v[2], &v[3800]),
        (
            &sv_i(-7),
            &sv_d(i128::from(u64::MAX), 38),
            &ScalarValue::Null,
            &sv_u("oops")
        )
    );
    let v = col_by("iu_f64");
    assert_eq!(
        (&v[0], &v[1], &v[3800]),
        (&sv_i(-9), &sv_d(i128::from(u64::MAX - 1), 38), &sv_f(4.5))
    );
}

#[test]
fn raw_byte_projection_pushdown_dups_and_escaped_fallback() {
    let data = concat!(
        "host=a status=500 msg=\"ok\" status=200\n",
        "host=b status=200 msg=\"err \\\"quoted\\\"\" status=503\n",
        "host=c status=502 msg=\"escaped \\\"drop\\\"\" extra=1\n",
        "host=d status=200 msg=\"escaped \\\"skip\\\"\"\n",
    );
    let ra = vec_ra(data.as_bytes(), true);
    let cols = [("host", LogicalType::Utf8), ("status", LogicalType::Int64)];
    for (dup, exp) in [
        (Duplicates::Last, [("b", 503i64), ("c", 502)]),
        (Duplicates::First, [("a", 500i64), ("c", 502)]),
    ] {
        let r = mk_proj(
            Arc::clone(&ra),
            opts_dup(dup),
            &cols,
            vec![pred_ge(1, 500)],
            None,
        );
        assert!(r.pushes_raw_predicates());
        let b = drain_one(&r);
        assert_eq!(b.raw_len, 2);
        for (row, (h, st)) in exp.into_iter().enumerate() {
            assert_eq!(cell(&b, 0, row), sv_u(h));
            assert_eq!(cell(&b, 1, row), sv_i(st));
        }
    }
}

#[test]
fn dup_key_last_wins_type_and_clf_avoids_phantom_cols() {
    let r1 = read_logfmt_table_batches(b"a=bad a=1\na=2\n", LogfmtOptions::default(), &NeverCancel)
        .unwrap();
    assert_eq!(r1.schema, vec![LogicalType::Int64]);
    assert_eq!(cell(&r1.batches[0], 0, 0), sv_i(1));

    let r2 = read_logfmt_table_batches(
        b"a=9007199254740993 a=1\na=1.5\n",
        LogfmtOptions::default(),
        &NeverCancel,
    )
    .unwrap();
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
    let mut buf = b"n=1\nn=1.5\n".to_vec();
    for _ in 2..BATCH_SIZE {
        buf.extend_from_slice(b"n=2\n");
    }
    buf.extend_from_slice(b"n=bad\n");
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.batches.len(), 2);
    assert_eq!(res.schema, vec![LogicalType::Variant]);
    assert_eq!(cell(&res.batches[0], 0, 0), sv_i(1));
    assert_eq!(cell(&res.batches[0], 0, 1), sv_f(1.5));
    assert_eq!(cell(&res.batches[1], 0, 0), sv_u("bad"));
}

#[test]
fn duplicates_first_validates_malformed_tail_unvisited_drift_and_quoted_tab() {
    let pred = vec![pred_ge(0, 500)];
    let first = opts_dup(Duplicates::First);
    for &input in &[
        b"status=200 =bad\n".as_slice(),
        b"status=200 k=\"unterm\n",
        br#"status=200 k="bad\q""#,
        b"status=200 k=a\"b\n",
        b"status=200 k=\xFF\n",
        b"status=200 k=\"a\tb\"\n",
    ] {
        let r = mk_proj(
            vec_ra(input, true),
            first,
            &[("status", LogicalType::Int64)],
            pred.clone(),
            None,
        );
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(
            r.new_cursor().next_batch(&mut b, &NeverCancel).is_err(),
            "{input:?}"
        );
    }

    let r = mk_proj(
        vec_ra(b"status=200 count=oops\n", true),
        first,
        &[
            ("status", LogicalType::Int64),
            ("count", LogicalType::Int64),
        ],
        pred.clone(),
        None,
    );
    assert_eq!(drain_err(&r).kind, SourceErrorKind::TypeMismatch);

    let utf8_pred = vec![ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Eq, sv_u("error")),
    }];
    let utf8_cols = [("level", LogicalType::Utf8), ("msg", LogicalType::Utf8)];
    let b = drain_one(&mk_proj(
        vec_ra(b"level=info msg=drop\nlevel=error msg=keep\n", true),
        first,
        &utf8_cols,
        utf8_pred.clone(),
        None,
    ));
    assert_eq!(b.raw_len, 1);
    assert_eq!(cell(&b, 1, 0), sv_u("keep"));

    let mut tmp = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(
        mk_proj(
            vec_ra(br#"level=info msg="bad\q""#, true),
            first,
            &utf8_cols,
            utf8_pred,
            None
        )
        .new_cursor()
        .next_batch(&mut tmp, &NeverCancel)
        .is_err()
    );
    assert_eq!(
        drain_err(&mk_proj(
            vec_ra(b"status=200 msg=ignored count=oops\n", true),
            first,
            &[
                ("status", LogicalType::Int64),
                ("msg", LogicalType::Utf8),
                ("count", LogicalType::Int64)
            ],
            pred.clone(),
            None,
        ))
        .kind,
        SourceErrorKind::TypeMismatch
    );
    assert!(
        mk_proj(
            vec_ra(br#"status=200 count=1 msg="bad\q""#, true),
            first,
            &[
                ("status", LogicalType::Int64),
                ("count", LogicalType::Int64),
                ("msg", LogicalType::Utf8)
            ],
            pred,
            None,
        )
        .new_cursor()
        .next_batch(&mut tmp, &NeverCancel)
        .is_err()
    );
    assert!(
        read_logfmt_table_batches(b"k=\"a\tb\"\n", LogfmtOptions::default(), &NeverCancel).is_err()
    );
}

#[test]
fn bare_utf8_pred_int64_drift_non_slice_clf_and_max_rows() {
    let bare = vec_ra(b"flag host=a\nflag=false host=b\nflag=true host=c\n", true);
    let cols = [("flag", LogicalType::Utf8), ("host", LogicalType::Utf8)];
    for op in [
        PredicateOp::Cmp(CmpOp::Eq, sv_u("true")),
        PredicateOp::Prefix(String::from("tr")),
    ] {
        let r = mk_proj(
            Arc::clone(&bare),
            LogfmtOptions::default(),
            &cols,
            vec![ScanPredicate { col: 0, op }],
            None,
        );
        assert_eq!(drain_one(&r).raw_len, 2);
    }

    let i_pred = vec![pred_ge(0, 500)];
    for bad_int in [
        b"status=+200\n".as_slice(),
        b"status=007\n",
        b"status=\"bad\"\n",
        b"status\n",
    ] {
        let r = mk_proj(
            vec_ra(bad_int, true),
            LogfmtOptions::default(),
            &[("status", LogicalType::Int64)],
            i_pred.clone(),
            None,
        );
        assert_eq!(
            drain_err(&r).kind,
            SourceErrorKind::TypeMismatch,
            "{bad_int:?}"
        );
    }

    let mut clf_commented = pad_comments_to(4500);
    clf_commented.extend_from_slice(
        br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
    );
    clf_commented.push(b'\n');
    let r_ns = mk_proj(
        vec_ra(&clf_commented, false),
        LogfmtOptions::default(),
        &[
            ("method", LogicalType::Utf8),
            ("status", LogicalType::Int64),
        ],
        Vec::new(),
        None,
    );
    assert_eq!(r_ns.detected, DetectedLogFormat::ApacheClf);
    let b = drain_one(&r_ns);
    assert_eq!(b.raw_len, 1);
    assert_eq!(cell(&b, 0, 0), sv_u("GET"));

    let r_m = mk_proj(
        vec_ra(b"status=200\nstatus=200\nstatus=500\nstatus=503\n", true),
        LogfmtOptions::default(),
        &[("status", LogicalType::Int64)],
        i_pred,
        Some(2),
    );
    assert!(r_m.pushes_raw_predicates());
    let mut bm = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(!r_m.new_cursor().next_batch(&mut bm, &NeverCancel).unwrap());
}

#[test]
fn crlf_lines_succeed_and_standalone_cr_errors_through_funnel() {
    let mut crlf = Vec::new();
    for i in 0..100 {
        crlf.extend_from_slice(alloc::format!("a={i} b=ok\r\n").as_bytes());
    }
    assert_eq!(
        read_logfmt_table_batches(&crlf, LogfmtOptions::default(), &NeverCancel)
            .unwrap()
            .batches[0]
            .raw_len,
        100
    );
    for bad in [
        b"a=1\rb=2\n".as_slice(),
        b"\r \n",
        b"\r\r\n",
        b"\r# comment\n",
    ] {
        assert!(
            read_logfmt_table_batches(bad, LogfmtOptions::default(), &NeverCancel).is_err(),
            "{bad:?}"
        );
    }
    let mut cross = b"   \r".to_vec();
    cross.extend_from_slice(&[b' '; 61]);
    cross.extend_from_slice(b"a=1\n");
    assert!(read_logfmt_table_batches(&cross, LogfmtOptions::default(), &NeverCancel).is_err());
}

#[test]
fn comment_odd_quote_ending_block_preserves_following_eof_record() {
    let mut buf = b"# \"".to_vec();
    buf.resize(63, b'x');
    buf.extend_from_slice(b"\na=1 b=2");
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.names, vec!["a", "b"]);
    assert_eq!(res.batches[0].raw_len, 1);
    assert_eq!(cell(&res.batches[0], 0, 0), sv_i(1));
    assert_eq!(cell(&res.batches[0], 1, 0), sv_i(2));
}

#[test]
fn read_at_sniff_waits_for_complete_line_past_4kib() {
    let mut buf = pad_comments_to(4070);
    buf.extend_from_slice(
        br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
    );
    buf.push(b'\n');
    let r = mk_proj(
        vec_ra(&buf, false),
        LogfmtOptions::default(),
        &[
            ("method", LogicalType::Utf8),
            ("status", LogicalType::Int64),
        ],
        Vec::new(),
        None,
    );
    assert_eq!(r.detected, DetectedLogFormat::ApacheClf);
}

#[test]
fn duplicates_null_overwrites_earlier_non_null_in_projected_reader() {
    let ra = vec_ra(b"a=42 a=null\n", true);
    for dup in [Duplicates::All, Duplicates::Last] {
        let b = drain_one(&mk_proj(
            Arc::clone(&ra),
            opts_dup(dup),
            &[("a", LogicalType::Int64)],
            Vec::new(),
            None,
        ));
        assert_eq!(cell(&b, 0, 0), ScalarValue::Null);
    }
}

#[test]
fn budget_denial_returns_out_of_memory() {
    let input = b"msg=this_is_longer_than_twelve_bytes_for_pack\n";
    let budget: Arc<dyn BudgetAccount> = Arc::new(CappedBudget::new(0));
    let err = read_logfmt_table_batches_parallel_with_budget(
        input,
        LogfmtOptions::default(),
        Some(Arc::clone(&budget)),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap_err();
    assert_eq!(err.kind, SourceErrorKind::OutOfMemory);

    let r = mk_proj(
        vec_ra(input, true),
        LogfmtOptions::default(),
        &[("msg", LogicalType::Utf8)],
        Vec::new(),
        None,
    )
    .with_budget(Some(budget));
    assert_eq!(drain_err(&r).kind, SourceErrorKind::OutOfMemory);
}

#[test]
fn projected_reader_parses_gt_u64_max_integer_as_f64() {
    let b = drain_one(&mk_proj(
        vec_ra(b"x=100000000000000000000\n", true),
        LogfmtOptions::default(),
        &[("x", LogicalType::Float64)],
        Vec::new(),
        None,
    ));
    assert_eq!(cell(&b, 0, 0), sv_f(1e20));
}

#[test]
fn double_bom_sniff_consistent_across_slice_and_read_at() {
    use crate::formats::logfmt::parse::stream_logfmt_zero_dom_with_bom;
    use crate::model::{DemandSink, NodeKind, NodeRole, SinkAction};

    let double_bom =
        b"\xEF\xBB\xBF\xEF\xBB\xBF#k=v\n192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] \"GET / HTTP/1.1\" 200 1\n";
    let opts = LogfmtOptions::default();
    for as_slice in [true, false] {
        assert_eq!(
            mk_proj(vec_ra(double_bom, as_slice), opts, &[], Vec::new(), None).detected,
            DetectedLogFormat::Logfmt
        );
    }
    let tbl = read_logfmt_table_batches_parallel(double_bom, opts, &InlineExecutor, &NeverCancel)
        .unwrap();
    assert_eq!(tbl.names[0], "\u{FEFF}#k");

    struct FirstKey<'a>(&'a [u8], Option<Vec<u8>>);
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
            if role == NodeRole::Key && self.1.is_none() {
                self.1 = Some(self.0[lo as usize..lo as usize + len as usize].to_vec());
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
            if role == NodeRole::Key && self.1.is_none() {
                self.1 = Some(bytes.to_vec());
            }
            ((), SinkAction::Continue)
        }
    }
    let mut sink = FirstKey(double_bom, None);
    stream_logfmt_zero_dom_with_bom(double_bom, opts, true, &mut sink).unwrap();
    assert_eq!(sink.1.as_deref(), Some(&b"\xEF\xBB\xBF#k"[..]));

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
        buf.extend_from_slice(
            alloc::format!("k=val_{} status=200 msg=ok_padding_text\n", buf.len()).as_bytes(),
        );
    }
    let ranges = build_morsel_ranges(&buf, 4);
    assert!(ranges.len() >= 3);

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
    assert!(single_err.offset.unwrap() >= first_err_line_start as u64);

    let pool = crate::host::ThreadPoolExecutor::new(4);
    for _ in 0..8 {
        let par_err =
            read_logfmt_table_batches_parallel(&buf, LogfmtOptions::default(), &pool, &NeverCancel)
                .unwrap_err();
        assert_eq!(
            (par_err.kind, par_err.offset),
            (single_err.kind, single_err.offset)
        );
    }
}

#[test]
fn projected_reader_zero_cols_gt64_cols_and_multibatch_read_at() {
    // 1. Zero projected columns (COUNT(*)).
    let b0 = drain_one(&mk_proj(
        vec_ra(b"# header\na=1 b=2\n\nc=3 d=\"x y\"\n", true),
        LogfmtOptions::default(),
        &[],
        Vec::new(),
        None,
    ));
    assert!(b0.columns.is_empty() && b0.raw_len == 2);

    // 2. >64 projected columns (`drain_chunk_via_sink` fallback).
    let ncols = 66usize;
    let names: Vec<String> = (0..ncols).map(|i| alloc::format!("c{i}")).collect();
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
        vec_ra(&wide, true),
        LogfmtOptions::default(),
        names,
        vec![LogicalType::Int64; ncols],
        Vec::new(),
        None,
    );
    assert!(!r_wide.pushes_raw_predicates());
    let bw = drain_one(&r_wide);
    assert_eq!((bw.raw_len, bw.columns.len()), (3, ncols));
    assert_eq!(cell(&bw, 0, 0), sv_i(0));
    assert_eq!(cell(&bw, 65, 0), sv_i(65));
    assert_eq!(cell(&bw, 0, 1), sv_i(100));
    assert_eq!(cell(&bw, 65, 2), sv_i(265));

    // 3. Multi-batch (>2048 rows, >64 KiB) non-slice ReadAt with BOM & boundary-straddling line.
    let mut stream = Vec::with_capacity(96 * 1024);
    stream.extend_from_slice(b"\xEF\xBB\xBF");
    let (mut expected, mut straddled) = (Vec::new(), false);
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
    for i in 2600..10_500usize {
        expected.push((502, i as i64));
        stream.extend_from_slice(alloc::format!("status=502 id={i} msg=hi\n").as_bytes());
    }
    assert!(expected.len() > BATCH_SIZE);

    let r_stream = mk_proj(
        vec_ra(&stream, false),
        LogfmtOptions::default(),
        &[("status", LogicalType::Int64), ("id", LogicalType::Int64)],
        vec![pred_ge(0, 500)],
        None,
    );
    assert!(r_stream.pushes_raw_predicates());
    let mut cs = r_stream.new_cursor();
    let mut bs = OwnedBatch::dense(Vec::new(), 0, 0);
    let (mut got, mut batch_count) = (Vec::new(), 0usize);
    while cs.next_batch(&mut bs, &NeverCancel).unwrap() {
        assert_eq!(bs.batch_seq, batch_count as u64);
        batch_count += 1;
        for r in 0..bs.raw_len {
            let (ScalarValue::Int64(st), ScalarValue::Int64(id)) =
                (cell(&bs, 0, r), cell(&bs, 1, r))
            else {
                panic!("expected Int64");
            };
            got.push((st, id));
        }
    }
    assert!(batch_count >= 2 && got == expected);
}

#[test]
fn eval_raw_predicate_untyped_null_and_negative_three_byte_int() {
    let buf = b"msg=null status=-50\n";
    let (sp_null, sp_neg) = (RawValSpan::new(4, 4, 0), RawValSpan::new(16, 3, 0));
    for pred in [
        ScanPredicate {
            col: 0,
            op: PredicateOp::IsNotNull,
        },
        ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Eq, sv_u("null")),
        },
    ] {
        assert_eq!(
            eval_raw_predicate(buf, Some(sp_null), &pred, true),
            Some(false)
        );
        assert_eq!(
            eval_raw_predicate(buf, Some(sp_null), &pred, false),
            Some(true)
        );
    }
    assert_eq!(
        eval_raw_predicate(buf, Some(sp_neg), &pred_ge(1, 500), true),
        Some(false)
    );
}

#[test]
fn projected_reader_untyped_scalars_with_pushed_predicates() {
    let data = concat!(
        "msg=null id=1\nmsg=hello id=2\nid=3\nmsg=\"null\" id=4\n",
        "msg id=5\nmsg=123 id=6\nmsg=\"nu\\u006cl\" id=7\n",
    );
    let ra = vec_ra(data.as_bytes(), true);
    let cols = [("msg", LogicalType::Utf8), ("id", LogicalType::Utf8)];

    for dup in [Duplicates::Last, Duplicates::First] {
        let opts = LogfmtOptions {
            duplicates: dup,
            typed_scalars: false,
            ..Default::default()
        };
        let run = |op: PredicateOp| -> Vec<(ScalarValue, ScalarValue)> {
            let r = mk_proj(
                Arc::clone(&ra),
                opts,
                &cols,
                vec![ScanPredicate { col: 0, op }],
                None,
            );
            assert!(r.pushes_raw_predicates());
            let b = drain_one(&r);
            (0..b.raw_len)
                .map(|i| (cell(&b, 0, i), cell(&b, 1, i)))
                .collect()
        };
        let eq_null = run(PredicateOp::Cmp(CmpOp::Eq, sv_u("null")));
        assert_eq!(
            eq_null,
            vec![
                (sv_u("null"), sv_u("1")),
                (sv_u("null"), sv_u("4")),
                (sv_u("null"), sv_u("7"))
            ],
            "dup={dup:?}"
        );
        assert_eq!(
            run(PredicateOp::Prefix(String::from("nu"))),
            eq_null,
            "dup={dup:?}"
        );
        assert_eq!(
            run(PredicateOp::IsNull),
            vec![(ScalarValue::Null, sv_u("3"))],
            "dup={dup:?}"
        );
        assert_eq!(
            run(PredicateOp::IsNotNull),
            vec![
                (sv_u("null"), sv_u("1")),
                (sv_u("hello"), sv_u("2")),
                (sv_u("null"), sv_u("4")),
                (sv_u("true"), sv_u("5")),
                (sv_u("123"), sv_u("6")),
                (sv_u("null"), sv_u("7")),
            ],
            "dup={dup:?}"
        );
    }
}

#[test]
fn mid_stream_cancel_across_blank_comment_and_data_lines() {
    let mut input = Vec::new();
    for i in 0..160usize {
        input.extend_from_slice(alloc::format!("   \n# comment {i}\n").as_bytes());
    }
    for i in 0..300usize {
        match i % 3 {
            0 => input.push(b'\n'),
            1 => input.extend_from_slice(b"# interleaved\n"),
            _ => input.extend_from_slice(alloc::format!("id={i} msg=ok\n").as_bytes()),
        }
    }
    for (at, want_polls) in [(2, 3), (3, 4)] {
        let tok = CancelAfter::new(at);
        let err = read_logfmt_table_batches(&input, LogfmtOptions::default(), &tok).unwrap_err();
        assert_eq!(
            (err.kind, tok.count()),
            (SourceErrorKind::Cancelled, want_polls)
        );
    }

    let reader = mk_proj(
        vec_ra(&input, true),
        LogfmtOptions::default(),
        &[("id", LogicalType::Int64), ("msg", LogicalType::Utf8)],
        Vec::new(),
        None,
    );
    assert!(reader.proj_map.is_empty());
    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
    for (at, want_polls) in [(1, 2), (2, 3)] {
        let tok = CancelAfter::new(at);
        let err = reader
            .new_cursor()
            .next_batch(&mut batch, &tok)
            .unwrap_err();
        assert_eq!(
            (err.kind, tok.count()),
            (SourceErrorKind::Cancelled, want_polls)
        );
    }
}

#[test]
fn projected_reader_17_to_64_cols_with_long_name_and_predicate() {
    assert!(ProjectedKeySlot::new("k").raw.is_empty());
    assert!(ProjectedKeySlot::new("exactly16bytes!!").raw.is_empty());
    assert!(!ProjectedKeySlot::new("seventeen_bytes!!").raw.is_empty());

    let long_name = alloc::format!("long_col_{}", "x".repeat(60));
    assert!(long_name.len() >= 64);
    let long_idx = 17usize;

    for ncols in [20usize, 64usize] {
        let (mut names, mut schema) = (Vec::with_capacity(ncols), Vec::with_capacity(ncols));
        for c in 0..ncols {
            if c == long_idx {
                names.push(long_name.clone());
                schema.push(LogicalType::Utf8);
            } else {
                names.push(alloc::format!("c{c}"));
                schema.push(LogicalType::Int64);
            }
        }
        let mut buf = Vec::new();
        let push_row = |buf: &mut Vec<u8>, c0: &[i64], c1: &[i64], lv: Option<&str>, base: i64| {
            buf.extend_from_slice(
                alloc::format!("c0={} c1={} unprojected=skip", c0[0], c1[0]).as_bytes(),
            );
            for c in 2..ncols {
                if c == long_idx {
                    if let Some(s) = lv {
                        buf.extend_from_slice(alloc::format!(" {long_name}={s}").as_bytes());
                    }
                } else {
                    buf.extend_from_slice(alloc::format!(" c{c}={}", base + c as i64).as_bytes());
                }
            }
            for &v in &c1[1..] {
                buf.extend_from_slice(alloc::format!(" c1={v}").as_bytes());
            }
            for &v in &c0[1..] {
                buf.extend_from_slice(alloc::format!(" c0={v}").as_bytes());
            }
            buf.push(b'\n');
        };
        push_row(&mut buf, &[60], &[10, 11], Some("wide_hit"), 1000);
        push_row(&mut buf, &[70], &[20, 21], None, 2000);
        push_row(&mut buf, &[10], &[30], Some("wide_drop"), 3000);
        push_row(&mut buf, &[10, 100], &[40, 41], None, 4000);
        push_row(&mut buf, &[100, 10], &[50, 51], None, 5000);

        let ra = vec_ra(&buf, true);
        for (dup, expected_rows) in [
            (
                Duplicates::Last,
                [
                    (60, 11, Some("wide_hit"), 1000),
                    (70, 21, None, 2000),
                    (100, 41, None, 4000),
                ],
            ),
            (
                Duplicates::First,
                [
                    (60, 10, Some("wide_hit"), 1000),
                    (70, 20, None, 2000),
                    (100, 50, None, 5000),
                ],
            ),
        ] {
            let reader = LogfmtProjectedReader::new(
                Arc::clone(&ra),
                opts_dup(dup),
                names.clone(),
                schema.clone(),
                vec![pred_ge(0, 50)],
                None,
            );
            assert!(
                !reader.proj_map.is_empty()
                    && reader.proj_slots.is_empty()
                    && reader.pushes_raw_predicates()
            );
            let batch = drain_one(&reader);
            assert_eq!((batch.columns.len(), batch.raw_len), (ncols, 3));
            for (r, (ec0, ec1, elong, base)) in expected_rows.into_iter().enumerate() {
                assert_eq!(
                    (cell(&batch, 0, r), cell(&batch, 1, r)),
                    (sv_i(ec0), sv_i(ec1))
                );
                for c in 2..ncols {
                    let exp = if c == long_idx {
                        elong.map_or(ScalarValue::Null, sv_u)
                    } else {
                        sv_i(base + c as i64)
                    };
                    assert_eq!(
                        cell(&batch, c, r),
                        exp,
                        "ncols={ncols} dup={dup:?} r={r} c={c}"
                    );
                }
            }
        }
    }
}

#[test]
fn i64_u64_variant_reconciliation_matches_single_batch_across_batches() {
    let u64_max = sv_d(i128::from(u64::MAX), 38);
    let u64_max_m1 = sv_d(i128::from(u64::MAX - 1), 38);
    for (tail_val, expected_tail) in [("bad", sv_u("bad")), ("1.5", sv_f(1.5))] {
        let single_in = alloc::format!(
            "n=-5\nn=18446744073709551615\nn=null\nn=42\nn={tail_val}\nn=18446744073709551614\n"
        );
        let single =
            read_logfmt_table_batches(single_in.as_bytes(), LogfmtOptions::default(), &NeverCancel)
                .unwrap();
        assert_eq!(single.schema, vec![LogicalType::Variant]);
        assert_eq!(
            flatten_col(&single, 0),
            vec![
                sv_i(-5),
                u64_max.clone(),
                ScalarValue::Null,
                sv_i(42),
                expected_tail.clone(),
                u64_max_m1.clone()
            ]
        );

        let mut multi_in = b"n=-5\nn=18446744073709551615\nn=null\n".to_vec();
        for _ in 3..BATCH_SIZE {
            multi_in.extend_from_slice(b"n=42\n");
        }
        multi_in.extend_from_slice(
            alloc::format!("n={tail_val}\nn=18446744073709551614\nn=-99\n").as_bytes(),
        );
        let multi =
            read_logfmt_table_batches(&multi_in, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(
            (multi.batches.len(), &multi.schema),
            (2, &vec![LogicalType::Variant])
        );
        for (r, exp) in [sv_i(-5), u64_max.clone(), ScalarValue::Null, sv_i(42)]
            .into_iter()
            .enumerate()
        {
            assert_eq!(cell(&multi.batches[0], 0, r), exp);
        }
        assert_eq!(
            (
                cell(&multi.batches[1], 0, 0),
                cell(&multi.batches[1], 0, 1),
                cell(&multi.batches[1], 0, 2)
            ),
            (expected_tail.clone(), u64_max_m1.clone(), sv_i(-99))
        );
        assert!(!flatten_col(&multi, 0).iter().any(|v| matches!(
            v,
            ScalarValue::Decimal128 { value, .. } if i64::try_from(*value).is_ok()
        )));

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
        assert_eq!(
            (split.batches.len(), &split.schema),
            (3, &vec![LogicalType::Variant])
        );
        assert_eq!(
            (
                cell(&split.batches[0], 0, 0),
                cell(&split.batches[1], 0, 0),
                cell(&split.batches[2], 0, 0)
            ),
            (sv_i(-5), u64_max.clone(), expected_tail)
        );
    }
}

#[test]
fn read_at_sniff_matches_slice_when_flag_precedes_straddling_clf() {
    let mut buf = pad_comments_to(4050);
    buf.extend_from_slice(b"flag\n");
    buf.extend_from_slice(
        br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
    );
    buf.push(b'\n');
    assert!(buf.len() > 4096);
    while buf.len() < 9000 {
        buf.extend_from_slice(
            br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /b HTTP/1.1" 200 200"#,
        );
        buf.push(b'\n');
    }
    let cols = [
        ("method", LogicalType::Utf8),
        ("status", LogicalType::Int64),
    ];
    for as_slice in [true, false] {
        assert_eq!(
            mk_proj(
                vec_ra(&buf, as_slice),
                LogfmtOptions::default(),
                &cols,
                Vec::new(),
                None
            )
            .detected,
            DetectedLogFormat::ApacheClf
        );
    }
}

#[test]
fn parallel_morsel_degraded_executor_active_workers_one() {
    struct DegradedExecutor(AtomicUsize);
    impl Executor for DegradedExecutor {
        fn parallelism(&self) -> usize {
            4
        }
        fn run_parallel(&self, _workers: usize, task: &(dyn Fn(usize, usize) + Sync)) {
            self.0.fetch_add(1, Ordering::Relaxed);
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
        buf.extend_from_slice(
            alloc::format!(
                "k=row_{i:05} status={} v={v} msg=\"payload_padding_bytes_for_morsel_{i}\"\n",
                200 + (i % 5)
            )
            .as_bytes(),
        );
    }
    assert!(buf.len() >= MIN_MORSEL_BYTES * 2 && build_morsel_ranges(&buf, 4).len() >= 2);
    let single = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    let exec = DegradedExecutor(AtomicUsize::new(0));
    let par =
        read_logfmt_table_batches_parallel(&buf, LogfmtOptions::default(), &exec, &NeverCancel)
            .unwrap();
    assert_eq!(exec.0.load(Ordering::Relaxed), 1);
    assert_eq!((&single.names, &single.schema), (&par.names, &par.schema));
    for ci in 0..single.names.len() {
        assert_eq!(flatten_col(&single, ci), flatten_col(&par, ci), "col {ci}");
    }
}

#[test]
fn projected_reader_slots_long_name_and_all_refuse_predicate_bypass() {
    let long_name = alloc::format!("slot_long_col_{}", "z".repeat(55));
    let noise_long = alloc::format!("unproj_long_key_{}", "q".repeat(55));
    assert!(long_name.len() >= 64);
    let data = alloc::format!(
        "id=1 {noise_long}=ignored {long_name}=hit_a tag=ok\n\
         id=2 {long_name}=miss_b tag=ok\n\
         id=3 {noise_long}=ignored tag=ok\n\
         id=4 {long_name}=hit_first {long_name}=miss_last tag=ok\n"
    );
    let ra = vec_ra(data.as_bytes(), true);
    let cols = [
        ("id", LogicalType::Int64),
        (long_name.as_str(), LogicalType::Utf8),
        ("tag", LogicalType::Utf8),
    ];
    let pred_long = vec![ScanPredicate {
        col: 1,
        op: PredicateOp::Prefix(String::from("hit_")),
    }];
    for (dup, expected) in [
        (Duplicates::Last, vec![(1i64, "hit_a")]),
        (Duplicates::First, vec![(1i64, "hit_a"), (4, "hit_first")]),
    ] {
        let r = mk_proj(
            Arc::clone(&ra),
            opts_dup(dup),
            &cols,
            pred_long.clone(),
            None,
        );
        assert!(!r.proj_slots.is_empty() && r.proj_map.is_empty() && r.pushes_raw_predicates());
        let b = drain_one(&r);
        assert_eq!(b.raw_len, expected.len(), "dup={dup:?}");
        for (row, (eid, elong)) in expected.into_iter().enumerate() {
            assert_eq!(
                (cell(&b, 0, row), cell(&b, 1, row), cell(&b, 2, row)),
                (sv_i(eid), sv_u(elong), sv_u("ok"))
            );
        }
    }

    let c2 = [("id", LogicalType::Int64), ("status", LogicalType::Int64)];
    let p500 = vec![pred_ge(1, 500)];
    for (dup, raw, want) in [
        (
            Duplicates::All,
            b"id=1 status=200\nid=2 status=503\nid=3 status=100 status=600\n".as_slice(),
            vec![200i64, 503, 600],
        ),
        (
            Duplicates::Refuse,
            b"id=1 status=200\nid=2 status=503\n".as_slice(),
            vec![200i64, 503],
        ),
    ] {
        let r = mk_proj(vec_ra(raw, true), opts_dup(dup), &c2, p500.clone(), None);
        assert!(!r.pushes_raw_predicates());
        let b = drain_one(&r);
        assert_eq!(b.raw_len, want.len());
        for (row, st) in want.into_iter().enumerate() {
            assert_eq!(cell(&b, 1, row), sv_i(st));
        }
    }
    let r_dup = mk_proj(
        vec_ra(b"id=1 status=200 status=500\n", true),
        opts_dup(Duplicates::Refuse),
        &c2,
        p500,
        None,
    );
    assert!(!r_dup.pushes_raw_predicates());
    let mut b_ref = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(
        r_dup
            .new_cursor()
            .next_batch(&mut b_ref, &NeverCancel)
            .is_err()
    );
}

#[cfg(not(miri))]
#[test]
fn pack_limit_large_strings_empty_and_nonempty_pack() {
    let vals = [
        alloc::format!("LARGE0_{}", "a".repeat(PACK_LIMIT + 17)),
        String::from("normal_outline_between_large_strings_01"),
        alloc::format!("LARGE2_{}", "b".repeat(PACK_LIMIT + 31)),
        String::from("normal_outline_after_second_large_02"),
        String::from("tiny"),
    ];
    let mut buf = Vec::new();
    for (i, s) in vals.iter().enumerate() {
        buf.extend_from_slice(alloc::format!("id={i} payload={s}\n").as_bytes());
    }
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(res.schema, vec![LogicalType::Int64, LogicalType::Utf8]);
    assert_eq!(res.batches.len(), 1);
    let pb = drain_one(&mk_proj(
        vec_ra(&buf, true),
        LogfmtOptions::default(),
        &[("id", LogicalType::Int64), ("payload", LogicalType::Utf8)],
        Vec::new(),
        None,
    ));
    for b in [&res.batches[0], &pb] {
        assert_eq!(b.raw_len, vals.len());
        for (i, exp) in vals.iter().enumerate() {
            assert_eq!(cell(b, 0, i), sv_i(i as i64));
            assert_eq!(cell(b, 1, i), sv_u(exp));
        }
    }
}

#[cfg(not(miri))]
#[test]
fn pack_limit_flush_pack_buf_then_drift_to_mixed() {
    let (mut expected, mut buf, chunk_len) = (Vec::new(), Vec::new(), 65_600usize);
    for i in 0..19usize {
        let fill = (b'a' + (i % 26) as u8) as char;
        let s = alloc::format!(
            "row{i:02}_{}",
            core::iter::repeat_n(fill, chunk_len).collect::<String>()
        );
        buf.extend_from_slice(alloc::format!("id={i} v={s}\n").as_bytes());
        expected.push(sv_u(&s));
    }
    buf.extend_from_slice(b"id=19 v=short\nid=20 v=null\nid=21 v=42\nid=22 v=post_drift_outline_string_value\nid=23 v=true\n");
    expected.extend([
        sv_u("short"),
        ScalarValue::Null,
        sv_i(42),
        sv_u("post_drift_outline_string_value"),
        ScalarValue::Bool(true),
    ]);
    assert!(19 * chunk_len > PACK_LIMIT);
    let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
    assert_eq!(
        (res.batches.len(), &res.schema),
        (1, &vec![LogicalType::Int64, LogicalType::Variant])
    );
    assert_eq!(flatten_col(&res, 1), expected);
}

#[cfg(not(miri))]
#[test]
fn proj_pop_last_after_flush_pack_buf_and_large_string_transitions() {
    let cols = [("msg", LogicalType::Utf8), ("status", LogicalType::Int64)];
    let pred = vec![pred_ge(1, 500)];

    // Case 1: `flush_pack_buf` on a rejected escaped fallback row.
    let (mut buf1, mut exp1) = (Vec::new(), Vec::new());
    for i in 0..16usize {
        let s = alloc::format!("k{i:02}_{}", "x".repeat(65_000));
        buf1.extend_from_slice(alloc::format!("msg={s} status=500\n").as_bytes());
        exp1.push(s);
    }
    buf1.extend_from_slice(
        alloc::format!("msg=\"rej\\\"{}\" status=200\n", "r".repeat(20_000)).as_bytes(),
    );
    let kept_after = String::from("kept_after_flush_reject_outline_01");
    buf1.extend_from_slice(alloc::format!("msg={kept_after} status=503\n").as_bytes());
    exp1.push(kept_after);
    let r1 = mk_proj(
        vec_ra(&buf1, true),
        LogfmtOptions::default(),
        &cols,
        pred.clone(),
        None,
    );
    assert!(r1.pushes_raw_predicates());
    let b1 = drain_one(&r1);
    assert_eq!(b1.raw_len, exp1.len());
    for (i, exp) in exp1.iter().enumerate() {
        assert_eq!(cell(&b1, 0, i), sv_u(exp), "case1 row {i}");
    }

    // Case 2: `pack_string_view_large` (`> PACK_LIMIT`) on rejected fallback rows (empty & non-empty pack).
    let large_rej_esc = alloc::format!("large_rej\\\"{}", "z".repeat(PACK_LIMIT + 32));
    let mut buf2 = Vec::new();
    buf2.extend_from_slice(alloc::format!("msg=\"{large_rej_esc}\" status=200\n").as_bytes());
    buf2.extend_from_slice(b"msg=kept_mid_outline_before_second_large status=501\n");
    buf2.extend_from_slice(alloc::format!("msg=\"{large_rej_esc}\" status=204\n").as_bytes());
    buf2.extend_from_slice(b"msg=kept_end_outline_after_second_large status=502\n");
    buf2.extend_from_slice(b"msg=\"kept_end_esc\\\"quote_value_outline\" status=504\n");
    let r2 = mk_proj(
        vec_ra(&buf2, true),
        LogfmtOptions::default(),
        &cols,
        pred,
        None,
    );
    assert!(r2.pushes_raw_predicates());
    let b2 = drain_one(&r2);
    assert_eq!(b2.raw_len, 3);
    for (row, (m, st)) in [
        ("kept_mid_outline_before_second_large", 501i64),
        ("kept_end_outline_after_second_large", 502),
        ("kept_end_esc\"quote_value_outline", 504),
    ]
    .into_iter()
    .enumerate()
    {
        assert_eq!((cell(&b2, 0, row), cell(&b2, 1, row)), (sv_u(m), sv_i(st)));
    }
}

#[cfg(feature = "std")]
#[test]
fn parallel_multi_morsel_midstream_cancellation() {
    let mut buf = Vec::new();
    for i in 0..8000usize {
        buf.extend_from_slice(
            alloc::format!(
                "ts=2026-06-15T12:00:{:02}Z level=info service=gateway status={} ms={} msg=\"morsel cancel payload {i}\"\n",
                i % 60,
                200 + (i % 5),
                i % 1000
            )
            .as_bytes(),
        );
    }
    assert!(build_morsel_ranges(&buf, 4).len() >= 4);
    let pool = crate::host::ThreadPoolExecutor::new(4);
    for dup in [Duplicates::Last, Duplicates::First] {
        let cancel = CancelAfter::new(4);
        let err =
            read_logfmt_table_batches_parallel(&buf, opts_dup(dup), &pool, &cancel).unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::Cancelled, "dup={dup:?}");
        assert!(cancel.count() > 4, "dup={dup:?}");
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
    let pred = vec![pred_ge(0, 500)];
    let ok_data = concat!(
        "status=200 big_num=-42\nstatus=200 big_num=18446744073709551615\nstatus=200 big_num=null\n",
        "status=503 big_num=-7\nstatus=504 big_num=18446744073709551615\n",
    );
    let r_ok = mk_proj(
        vec_ra(ok_data.as_bytes(), true),
        LogfmtOptions::default(),
        &[("status", LogicalType::Int64), ("big_num", dec20.clone())],
        pred.clone(),
        None,
    );
    assert!(r_ok.pushes_raw_predicates());
    let b = drain_one(&r_ok);
    assert_eq!(b.raw_len, 2);
    assert_eq!(cell(&b, 1, 0), sv_d(-7, 20));
    assert_eq!(cell(&b, 1, 1), sv_d(i128::from(u64::MAX), 20));

    let head = "status=503 big_num=-7\n";
    for dup in [Duplicates::Last, Duplicates::First] {
        for bad_val in ["oops", "1.5", "true"] {
            let data = alloc::format!("{head}status=200 big_num={bad_val}\n");
            let r = mk_proj(
                vec_ra(data.as_bytes(), true),
                opts_dup(dup),
                &[("status", LogicalType::Int64), ("big_num", dec20.clone())],
                pred.clone(),
                None,
            );
            assert!(r.pushes_raw_predicates());
            let err = drain_err(&r);
            assert_eq!(
                (err.kind, err.offset),
                (SourceErrorKind::TypeMismatch, Some(head.len() as u64))
            );
        }
    }

    let data19 = alloc::format!("{head}status=200 big_num=18446744073709551615\n");
    let r19 = mk_proj(
        vec_ra(data19.as_bytes(), true),
        LogfmtOptions::default(),
        &[("status", LogicalType::Int64), ("big_num", dec19)],
        pred,
        None,
    );
    assert!(r19.pushes_raw_predicates());
    let err19 = drain_err(&r19);
    assert_eq!(
        (err19.kind, err19.offset),
        (SourceErrorKind::TypeMismatch, Some(head.len() as u64))
    );
}

#[cfg(not(miri))]
#[test]
fn proj_pop_last_reclaims_large_rejected_buffers_under_budget() {
    let large_esc = alloc::format!("rej\\\"{}", "x".repeat(PACK_LIMIT + 64));
    let kept_msg = "matching_row_outline_payload_kept";
    let mut buf = Vec::with_capacity(22 * (PACK_LIMIT + 128));
    for _ in 0..10 {
        buf.extend_from_slice(alloc::format!("msg=\"{large_esc}\" status=200\n").as_bytes());
    }
    buf.extend_from_slice(alloc::format!("msg={kept_msg} status=503\n").as_bytes());
    for _ in 0..10 {
        buf.extend_from_slice(alloc::format!("msg=\"{large_esc}\" status=200\n").as_bytes());
    }
    let budget = Arc::new(CappedBudget::new(8 * 1024 * 1024));
    let reader = mk_proj(
        vec_ra(&buf, true),
        LogfmtOptions::default(),
        &[("msg", LogicalType::Utf8), ("status", LogicalType::Int64)],
        vec![pred_ge(1, 500)],
        None,
    )
    .with_budget(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
    assert!(reader.pushes_raw_predicates());
    let batch = drain_one(&reader);
    assert_eq!(batch.raw_len, 1);
    assert_eq!(
        (cell(&batch, 0, 0), cell(&batch, 1, 0)),
        (sv_u(kept_msg), sv_i(503))
    );
    let ColumnData::StringView { buffers, .. } = &batch.columns[0].data else {
        panic!("expected StringView column");
    };
    assert!(buffers.len() <= 2);
    drop(batch);
    assert_eq!(budget.used.load(Ordering::Acquire), 0);
}

#[test]
fn non_slice_read_at_bom_error_offsets_and_io_error_recovery() {
    let id_msg = [("id", LogicalType::Int64), ("msg", LogicalType::Utf8)];
    let id_only = [("id", LogicalType::Int64)];

    let syn = b"\xEF\xBB\xBFid=1 msg=\"unterminated\n";
    let es = drain_err(&mk_proj(
        vec_ra(syn, true),
        LogfmtOptions::default(),
        &id_msg,
        Vec::new(),
        None,
    ));
    let er = drain_err(&mk_proj(
        vec_ra(syn, false),
        LogfmtOptions::default(),
        &id_msg,
        Vec::new(),
        None,
    ));
    assert_eq!((er.kind, er.offset), (es.kind, es.offset));
    assert_eq!(er.offset, Some(12));

    let drift = b"\xEF\xBB\xBFid=bad\n";
    let es = drain_err(&mk_proj(
        vec_ra(drift, true),
        LogfmtOptions::default(),
        &id_only,
        Vec::new(),
        None,
    ));
    let er = drain_err(&mk_proj(
        vec_ra(drift, false),
        LogfmtOptions::default(),
        &id_only,
        Vec::new(),
        None,
    ));
    assert_eq!(
        (er.kind, er.offset),
        (SourceErrorKind::TypeMismatch, es.offset)
    );
    assert_eq!(er.offset, Some(3));

    let mut big = Vec::with_capacity(72 * 1024);
    big.extend_from_slice(b"\xEF\xBB\xBF");
    while big.len() < 68 * 1024 {
        big.extend_from_slice(b"id=1 msg=padding_line_for_64k_boundary_check\n");
    }
    let err_off = big.len() as u64;
    big.extend_from_slice(b"id=oops msg=drift\n");
    let es = drain_err(&mk_proj(
        vec_ra(&big, true),
        LogfmtOptions::default(),
        &id_msg,
        Vec::new(),
        None,
    ));
    let er = drain_err(&mk_proj(
        vec_ra(&big, false),
        LogfmtOptions::default(),
        &id_msg,
        Vec::new(),
        None,
    ));
    assert_eq!(
        (er.kind, er.offset),
        (SourceErrorKind::TypeMismatch, es.offset)
    );
    assert_eq!(er.offset, Some(err_off));

    struct FlakyRa(Arc<[u8]>, AtomicBool);
    impl ReadAt for FlakyRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
            if self.1.swap(false, Ordering::AcqRel) {
                return Err(crate::host::IoError::Other);
            }
            let s = off as usize;
            buf.copy_from_slice(&self.0[s..s + buf.len()]);
            Ok(())
        }
    }
    let flaky = Arc::new(FlakyRa(
        Arc::from(b"\xEF\xBB\xBFid=10\nid=20\n".as_slice()),
        AtomicBool::new(false),
    ));
    let rf = mk_proj(
        Arc::clone(&flaky) as Arc<dyn ReadAt>,
        LogfmtOptions::default(),
        &id_only,
        Vec::new(),
        None,
    );
    flaky.1.store(true, Ordering::Release);
    let mut cf = rf.new_cursor();
    let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(matches!(
        cf.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
        SourceErrorKind::Io(_)
    ));
    assert!(cf.next_batch(&mut b, &NeverCancel).unwrap());
    assert_eq!(
        (b.raw_len, cell(&b, 0, 0), cell(&b, 0, 1)),
        (2, sv_i(10), sv_i(20))
    );
    assert!(!cf.next_batch(&mut b, &NeverCancel).unwrap());
}

#[cfg(not(miri))]
fn assert_virtual_line_bound(
    lead: &'static [u8],
    mid_prefix: &'static [u8],
    tail: &'static [u8],
    want_nl: &[i64],
    want_eof: &[i64],
) {
    let mk = |mid_len: usize, mid_newline: bool, tail: &'static [u8]| {
        let ra = Arc::new(VirtualLongLineRa {
            lead,
            mid_prefix,
            mid_len,
            mid_newline,
            tail,
            max_read_end: AtomicUsize::new(0),
        });
        let r = mk_proj(
            Arc::clone(&ra) as Arc<dyn ReadAt>,
            LogfmtOptions::default(),
            &[("id", LogicalType::Int64)],
            Vec::new(),
            None,
        );
        (ra, r)
    };
    assert_eq!(
        drain_col0_i64(&mk(MAX_LOGFMT_LINE_BYTES, true, tail).1).unwrap(),
        want_nl
    );
    assert_eq!(
        drain_col0_i64(&mk(MAX_LOGFMT_LINE_BYTES, false, b"").1).unwrap(),
        want_eof
    );
    for (nl, tl) in [(true, tail), (false, b"".as_slice())] {
        let (ra, r_over) = mk(MAX_LOGFMT_LINE_BYTES + 1, nl, tl);
        let err = drain_col0_i64(&r_over).unwrap_err();
        assert_eq!(
            (err.kind, err.offset),
            (SourceErrorKind::OutOfMemory, Some(lead.len() as u64))
        );
        assert!(ra.max_read_end.load(Ordering::Acquire) <= lead.len() + MAX_LOGFMT_LINE_BYTES);
    }
}

#[cfg(not(miri))]
#[test]
fn non_slice_read_at_enforces_exact_max_logfmt_line_bytes_bound() {
    assert_virtual_line_bound(b"id=1\n", b"id=2 pad=", b"id=3\n", &[1, 2, 3], &[1, 2]);
}

#[test]
fn mixed_logfmt_and_clf_auto_with_pushed_raw_predicates() {
    let mut data = String::new();
    for i in 0..8usize {
        let st = if i == 3 { 500 } else { 200 };
        data.push_str(&alloc::format!(
            "host=web-{i} status={st} path=/logfmt_leading_path_{i:02}\n"
        ));
    }
    data.push_str(
        "127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] \"GET /clf_rejected_outline_path HTTP/1.1\" 200 100\n\
         10.0.0.2 - alice [10/Oct/2000:13:55:37 -0700] \"POST /clf_matching_outline_path HTTP/1.1\" 503 42\n\
         host=web-9 status=204 path=/logfmt_dropped_tail\n\
         host=web-10 status=502 path=/logfmt_matching_tail_path\n",
    );
    let cols = [
        ("host", LogicalType::Utf8),
        ("status", LogicalType::Int64),
        ("path", LogicalType::Utf8),
    ];
    let expected = [
        ("web-3", 500i64, "/logfmt_leading_path_03"),
        ("10.0.0.2", 503, "/clf_matching_outline_path"),
        ("web-10", 502, "/logfmt_matching_tail_path"),
    ];
    for dup in [Duplicates::Last, Duplicates::First] {
        let r = mk_proj(
            vec_ra(data.as_bytes(), true),
            opts_dup(dup),
            &cols,
            vec![pred_ge(1, 500)],
            None,
        );
        assert_eq!(r.detected, DetectedLogFormat::Logfmt);
        assert!(r.pushes_raw_predicates());
        let b = drain_one(&r);
        assert_eq!(b.raw_len, 3, "dup={dup:?}");
        for (row, (eh, es, ep)) in expected.into_iter().enumerate() {
            assert_eq!(
                (cell(&b, 0, row), cell(&b, 1, row), cell(&b, 2, row)),
                (sv_u(eh), sv_i(es), sv_u(ep))
            );
        }
    }
}

#[test]
fn utf8_pushed_predicates_null_vs_quoted_null_and_escaped_dups() {
    let data = concat!(
        "id=1 msg=null\nid=2 msg=\"null\"\nid=3\nid=4 msg=alpha\nid=5 msg=\"alpha\\nline\"\n",
        "id=6 msg=\"middle\"\nid=7 msg=\"zebra\"\nid=8 msg=null msg=\"null\"\n",
        "id=9 msg=\"alpha\" msg=null\nid=10 msg=\"zebra\" msg=\"beta\"\nid=11 msg=\"a\\\"b\" msg=\"zzz\"\n",
    );
    let ra = vec_ra(data.as_bytes(), true);
    let cols = [("id", LogicalType::Int64), ("msg", LogicalType::Utf8)];
    let run = |dup: Duplicates, op: PredicateOp| -> Vec<i64> {
        let r = mk_proj(
            Arc::clone(&ra),
            opts_dup(dup),
            &cols,
            vec![ScanPredicate { col: 1, op }],
            None,
        );
        assert!(r.pushes_raw_predicates());
        drain_col0_i64(&r).unwrap()
    };
    let ne_null = PredicateOp::Cmp(CmpOp::Ne, sv_u("null"));
    let lt_mid = PredicateOp::Cmp(CmpOp::Lt, sv_u("middle"));
    assert_eq!(
        run(Duplicates::Last, ne_null.clone()),
        vec![4, 5, 6, 7, 10, 11]
    );
    assert_eq!(run(Duplicates::First, ne_null), vec![4, 5, 6, 7, 9, 10, 11]);
    assert_eq!(run(Duplicates::Last, lt_mid.clone()), vec![4, 5, 10]);
    assert_eq!(run(Duplicates::First, lt_mid), vec![4, 5, 9, 11]);
    assert_eq!(run(Duplicates::Last, PredicateOp::IsNull), vec![1, 3, 9]);
    assert_eq!(run(Duplicates::First, PredicateOp::IsNull), vec![1, 3, 8]);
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
        buf.extend_from_slice(
            alloc::format!("id={i} host=worker_node_outline_{i:05}.internal msg=\"budget_test_payload_value_{i:05}\"\n").as_bytes(),
        );
    }
    assert!(build_morsel_ranges(&buf, 4).len() >= 4);
    let pool = crate::host::ThreadPoolExecutor::new(4);
    for dup in [Duplicates::Last, Duplicates::First] {
        for cap in [0usize, 32 * 1024, 96 * 1024] {
            for _ in 0..4 {
                let budget = Arc::new(CappedBudget::new(cap));
                let err = read_logfmt_table_batches_parallel_with_budget(
                    &buf,
                    opts_dup(dup),
                    Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>),
                    &pool,
                    &NeverCancel,
                )
                .unwrap_err();
                assert_eq!(
                    err.kind,
                    SourceErrorKind::OutOfMemory,
                    "dup={dup:?} cap={cap}"
                );
                assert_eq!(budget.used.load(Ordering::Acquire), 0);
            }
        }
    }
}

#[test]
fn morsel_builder_releases_cols_on_eof_flush() {
    let (mut exact_batch, mut exact_fb, mut partial) = (Vec::new(), Vec::new(), Vec::new());
    for i in 0..BATCH_SIZE {
        let line = alloc::format!("id={i} msg=morsel_row_value_{i:04}\n");
        exact_batch.extend_from_slice(line.as_bytes());
        if i + 1 < BATCH_SIZE {
            exact_fb.extend_from_slice(line.as_bytes());
        } else {
            exact_fb
                .extend_from_slice(alloc::format!("id={i} msg=\"morsel_esc\\\"row\"\n").as_bytes());
        }
        if i < 32 {
            partial.extend_from_slice(line.as_bytes());
        }
    }
    let exact_no_nl = &exact_batch[..exact_batch.len() - 1];
    let exact_fb_no_nl = &exact_fb[..exact_fb.len() - 1];
    let mut exact_fb_p1 = exact_fb.clone();
    exact_fb_p1.extend_from_slice(alloc::format!("id={BATCH_SIZE} msg=tail_row\n").as_bytes());

    for dup in [Duplicates::Last, Duplicates::First] {
        let opts = opts_dup(dup);
        for (label, input, exp_b, exp_r, esc_last) in [
            ("empty", b"".as_slice(), 0, 0, false),
            ("bom_only", b"\xEF\xBB\xBF", 0, 0, false),
            ("blank_only", b"   \n\n", 0, 0, false),
            ("partial", partial.as_slice(), 1, 32, false),
            ("exact_batch", exact_batch.as_slice(), 1, BATCH_SIZE, false),
            ("exact_batch_no_nl", exact_no_nl, 1, BATCH_SIZE, false),
            (
                "exact_batch_fallback",
                exact_fb.as_slice(),
                1,
                BATCH_SIZE,
                true,
            ),
            (
                "exact_batch_fallback_no_nl",
                exact_fb_no_nl,
                1,
                BATCH_SIZE,
                true,
            ),
            (
                "exact_batch_fallback_plus_one",
                exact_fb_p1.as_slice(),
                2,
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
            assert_eq!(m.batches.len(), exp_b, "{label} dup={dup:?}");
            assert_eq!(
                m.batches.iter().map(|b| b.raw_len).sum::<usize>(),
                exp_r,
                "{label} dup={dup:?}"
            );
            if esc_last {
                assert_eq!(
                    cell(&m.batches[0], 1, BATCH_SIZE - 1),
                    sv_u("morsel_esc\"row")
                );
            }
            assert!(m.cols.is_empty() && m.cols.capacity() == 0, "{label}");
        }
    }

    let opts_first = opts_dup(Duplicates::First);
    for input in [
        exact_batch.as_slice(),
        exact_no_nl,
        exact_fb.as_slice(),
        exact_fb_no_nl,
    ] {
        let mut b = MorselBuilder::new(None);
        decode_morsel_via_sink(input, 0, false, opts_first, &NeverCancel, &mut b).unwrap();
        assert!(b.batches.is_empty() && b.rows_in_batch == BATCH_SIZE);
        assert!(b.flush_batch(false));
        assert_eq!(
            (b.batches.len(), b.batches[0].raw_len, b.rows_in_batch),
            (1, BATCH_SIZE, 0)
        );
        assert!(b.cols.is_empty() && b.cols.capacity() == 0);
    }

    let mut b = MorselBuilder::new(None);
    decode_morsel_via_sink(&exact_fb_p1, 0, false, opts_first, &NeverCancel, &mut b).unwrap();
    assert_eq!(
        (b.batches.len(), b.batches[0].raw_len, b.rows_in_batch),
        (1, BATCH_SIZE, 1)
    );
    assert!(b.flush_batch(false));
    assert_eq!(
        (b.batches.len(), b.batches[1].raw_len, b.rows_in_batch),
        (2, 1, 0)
    );
    assert!(b.cols.is_empty() && b.cols.capacity() == 0);

    struct BudgetProbeCancel {
        budget: Arc<CappedBudget>,
        checks: AtomicUsize,
        max_used: AtomicUsize,
    }
    impl CancelToken for BudgetProbeCancel {
        fn is_cancelled(&self) -> bool {
            self.checks.fetch_add(1, Ordering::Relaxed);
            self.max_used
                .fetch_max(self.budget.used.load(Ordering::Acquire), Ordering::AcqRel);
            false
        }
    }
    let mut junk = Vec::new();
    for _ in 0..128 {
        junk.extend_from_slice(b"   \n# trailing comment\r\n");
    }
    junk.extend_from_slice(b"# caf\xC3\xA9 \"unclosed quote in comment\n   \t  ");

    for (base, esc_last) in [(&exact_batch, false), (&exact_fb, true)] {
        let mut inp = base.clone();
        inp.extend_from_slice(&junk);
        let budget = Arc::new(CappedBudget::new(256 * 1024));
        let probe = BudgetProbeCancel {
            budget: Arc::clone(&budget),
            checks: AtomicUsize::new(0),
            max_used: AtomicUsize::new(0),
        };
        let m = decode_morsel(
            &inp,
            0,
            DetectedLogFormat::Logfmt,
            LogfmtOptions::default(),
            Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>),
            &probe,
        )
        .unwrap();
        assert!(probe.checks.load(Ordering::Relaxed) >= 10);
        assert_eq!(probe.max_used.load(Ordering::Acquire), 0);
        assert_eq!((m.batches.len(), m.batches[0].raw_len), (1, BATCH_SIZE));
        if esc_last {
            assert_eq!(
                cell(&m.batches[0], 1, BATCH_SIZE - 1),
                sv_u("morsel_esc\"row")
            );
        }
        assert!(m.cols.is_empty() && m.cols.capacity() == 0);
        assert!(budget.used.load(Ordering::Acquire) > 0);
        drop(m);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
    }
}

#[test]
fn morsel_sink_on_open_boundary_errors_and_budget() {
    let opts_first = opts_dup(Duplicates::First);
    let mut exact_two_cols = Vec::with_capacity(BATCH_SIZE * 56);
    for i in 0..BATCH_SIZE {
        exact_two_cols.extend_from_slice(
            alloc::format!("a=alpha_row_value_{i:04} b=bravo_row_value_{i:04}\n").as_bytes(),
        );
    }
    let col_pack_bytes = BATCH_SIZE * "alpha_row_value_0000".len();

    let mut plus_one = exact_two_cols.clone();
    plus_one.extend_from_slice(b"a=alpha_tail_value_2048 b=bravo_tail_value_2048\n");
    for cap in [1024usize, col_pack_bytes + 1024] {
        let budget = Arc::new(CappedBudget::new(cap));
        let mut b = MorselBuilder::new(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
        let err = decode_morsel_via_sink(&plus_one, 0, false, opts_first, &NeverCancel, &mut b)
            .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
        assert!(b.oom && b.batches.is_empty());
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
        drop(b);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
    }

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
            &bad_syntax,
            base_off,
            false,
            opts_first,
            &NeverCancel,
            &mut b,
        )
        .unwrap_err();
        assert_eq!(
            (err.kind, err.offset),
            (
                SourceErrorKind::Corrupt,
                Some((base_off + bad_line_start + bad_prefix.len()) as u64)
            )
        );
        assert_eq!((b.batches.len(), b.batches[0].raw_len), (1, BATCH_SIZE));
        assert_eq!(budget.used.load(Ordering::Acquire), col_pack_bytes * 2);
        drop(b);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
    }

    #[cfg(not(miri))]
    {
        let mut oom_push = exact_two_cols;
        oom_push.extend_from_slice(b"a=");
        oom_push.resize(oom_push.len() + PACK_LIMIT + 64, b'x');
        oom_push.push(b'\n');
        let budget = Arc::new(CappedBudget::new(256 * 1024));
        let mut b = MorselBuilder::new(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
        let err = decode_morsel_via_sink(&oom_push, 0, false, opts_first, &NeverCancel, &mut b)
            .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
        assert!(b.oom && b.batches.len() == 1 && b.batches[0].raw_len == BATCH_SIZE);
        assert_eq!(budget.used.load(Ordering::Acquire), col_pack_bytes * 2);
        drop(b);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
    }
}

#[test]
fn projected_cursor_empty_and_bom_only_eof() {
    let cols = [("id", LogicalType::Int64), ("msg", LogicalType::Utf8)];
    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
    for as_slice in [true, false] {
        for input in [b"".as_slice(), b"\xEF\xBB\xBF"] {
            let r = mk_proj(
                vec_ra(input, as_slice),
                LogfmtOptions::default(),
                &cols,
                Vec::new(),
                None,
            );
            let mut cur = r.new_cursor();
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
    let cols = [
        ("status", LogicalType::Int64),
        ("score", LogicalType::Float64),
        ("msg", LogicalType::Utf8),
    ];
    let sup = pred_ge(0, 500);
    let oob_eq = ScanPredicate {
        col: 3,
        op: PredicateOp::IsNotNull,
    };
    let pred_cases: &[Vec<ScanPredicate>] = &[
        vec![
            sup.clone(),
            ScanPredicate {
                col: 1,
                op: PredicateOp::Cmp(CmpOp::Gt, sv_f(1.0)),
            },
        ],
        vec![
            sup.clone(),
            ScanPredicate {
                col: 0,
                op: PredicateOp::InList(vec![sv_i(500)]),
            },
        ],
        vec![oob_eq.clone()],
        vec![sup.clone(), oob_eq],
        vec![sup, pred_ge(usize::MAX, 500)],
    ];
    for dup in [Duplicates::Last, Duplicates::First] {
        for as_slice in [true, false] {
            for preds in pred_cases {
                let r = mk_proj(
                    vec_ra(data.as_bytes(), as_slice),
                    opts_dup(dup),
                    &cols,
                    preds.clone(),
                    None,
                );
                assert!(!r.pushes_raw_predicates() && r.predicates.is_empty());
                let b = drain_one(&r);
                assert_eq!(
                    (b.raw_len, cell(&b, 0, 0), cell(&b, 0, 1), cell(&b, 0, 2)),
                    (3, sv_i(200), sv_i(500), sv_i(404))
                );
            }
        }
    }
}

#[cfg(not(miri))]
#[test]
fn proj_pop_last_preserves_kept_large_buffer_across_rejected_followups() {
    let kept_1 = alloc::format!("KEPT_LARGE_1_{}", "a".repeat(PACK_LIMIT + 48));
    let kept_2_raw = alloc::format!("KEPT_LARGE_2\\\"{}", "b".repeat(PACK_LIMIT + 64));
    let kept_2_dec = alloc::format!("KEPT_LARGE_2\"{}", "b".repeat(PACK_LIMIT + 64));
    let rej_esc = alloc::format!("REJ_LARGE\\\"{}", "z".repeat(PACK_LIMIT + 32));
    let kept_tail = "kept_tail_outline_after_large_pops";

    let mut buf = Vec::with_capacity(4 * (PACK_LIMIT + 128));
    buf.extend_from_slice(alloc::format!("msg={kept_1} status=500\n").as_bytes());
    buf.extend_from_slice(alloc::format!("msg=\"{rej_esc}\" status=200\n").as_bytes());
    buf.extend_from_slice(b"msg=\"hi\\\"x\" status=201\nother=\"a\\\"b\" status=202\nmsg=null other=\"c\\\"d\" status=203\n");
    buf.extend_from_slice(alloc::format!("msg=\"{kept_2_raw}\" status=502\n").as_bytes());
    buf.extend_from_slice(alloc::format!("msg=\"{rej_esc}\" status=204\n").as_bytes());
    buf.extend_from_slice(alloc::format!("msg={kept_tail} status=503\n").as_bytes());

    let budget = Arc::new(CappedBudget::new(6 * 1024 * 1024));
    let reader = mk_proj(
        vec_ra(&buf, true),
        LogfmtOptions::default(),
        &[("msg", LogicalType::Utf8), ("status", LogicalType::Int64)],
        vec![pred_ge(1, 500)],
        None,
    )
    .with_budget(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
    assert!(reader.pushes_raw_predicates());
    let batch = drain_one(&reader);
    assert_eq!(batch.raw_len, 3);
    assert_eq!(
        (cell(&batch, 0, 0), cell(&batch, 1, 0)),
        (sv_u(&kept_1), sv_i(500))
    );
    assert_eq!(
        (cell(&batch, 0, 1), cell(&batch, 1, 1)),
        (sv_u(&kept_2_dec), sv_i(502))
    );
    assert_eq!(
        (cell(&batch, 0, 2), cell(&batch, 1, 2)),
        (sv_u(kept_tail), sv_i(503))
    );
    let ColumnData::StringView { buffers, .. } = &batch.columns[0].data else {
        panic!("expected StringView column");
    };
    assert_eq!(buffers.len(), 3);
    drop(batch);
    assert_eq!(budget.used.load(Ordering::Acquire), 0);
}

#[cfg(not(miri))]
#[test]
fn non_slice_read_at_bom_line1_enforces_exact_max_logfmt_line_bytes_bound() {
    assert_virtual_line_bound(b"\xEF\xBB\xBF", b"id=1 pad=", b"id=2\n", &[1, 2], &[1]);
}

#[test]
fn projected_reader_duplicate_names_select_first_slot_for_narrow_and_wide() {
    let input = b"dup=42 other=ok\n";
    let r_narrow = mk_proj(
        vec_ra(input, true),
        LogfmtOptions::default(),
        &[
            ("dup", LogicalType::Int64),
            ("other", LogicalType::Utf8),
            ("dup", LogicalType::Int64),
        ],
        Vec::new(),
        None,
    );
    assert_eq!(r_narrow.find_col_fast(b"dup", 0, 3), Some(0));

    let mut wide_names: Vec<String> = (0..16).map(|i| alloc::format!("k{i}")).collect();
    wide_names.extend([
        String::from("dup"),
        String::from("other"),
        String::from("dup"),
    ]);
    let mut wide_schema = vec![LogicalType::Utf8; 16];
    wide_schema.extend([LogicalType::Int64, LogicalType::Utf8, LogicalType::Int64]);
    let r_wide = LogfmtProjectedReader::new(
        vec_ra(input, true),
        LogfmtOptions::default(),
        wide_names,
        wide_schema,
        Vec::new(),
        None,
    );
    assert_eq!(r_wide.find_col_fast(b"dup", 0, 3), Some(16));

    for (reader, first_slot, dup_slot) in [(&r_narrow, 0usize, 2usize), (&r_wide, 16, 18)] {
        let b = drain_one(reader);
        assert_eq!(
            (b.raw_len, cell(&b, first_slot, 0), cell(&b, dup_slot, 0)),
            (1, sv_i(42), ScalarValue::Null)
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

    let cols = [("id", LogicalType::Int64), ("msg", LogicalType::Utf8)];
    for as_slice in [true, false] {
        let b = drain_one(&mk_proj(
            vec_ra(input, as_slice),
            LogfmtOptions::default(),
            &cols,
            Vec::new(),
            Some(1),
        ));
        assert_eq!(
            (b.raw_len, cell(&b, 0, 0), cell(&b, 1, 0)),
            (1, sv_i(1), sv_u("a\"b"))
        );

        let r_batch = mk_proj(
            vec_ra(&multi, as_slice),
            LogfmtOptions::default(),
            &cols,
            Vec::new(),
            None,
        );
        let mut cur = r_batch.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
        assert_eq!(
            (
                batch.raw_len,
                cell(&batch, 0, BATCH_SIZE - 1),
                cell(&batch, 1, BATCH_SIZE - 1)
            ),
            (BATCH_SIZE, sv_i((BATCH_SIZE - 1) as i64), sv_u("esc\"row"))
        );
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
        assert_eq!(
            (batch.raw_len, cell(&batch, 0, 0), cell(&batch, 1, 0)),
            (1, sv_i(BATCH_SIZE as i64), sv_u("tail"))
        );
        assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
    }
}
