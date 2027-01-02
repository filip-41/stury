//! Integration & CLI conformance tests for `FormatId::Logfmt` and Apache/Nginx CLF/Combined logs.

use stury::formats::logfmt::{
    LogfmtMode, LogfmtOptions, inspect_logfmt, is_clf_line, parse_logfmt_tape,
    stream_logfmt_zero_dom, validate_logfmt,
};
use stury::model::format::Duplicates;
use stury::model::{DemandSink, NodeKind, NodeRole, ParseErrorKind, SinkAction};

struct RecordSink<'a> {
    src: &'a [u8],
    records: Vec<Vec<(Vec<u8>, Vec<u8>)>>,
    cur_key: Option<Vec<u8>>,
}

impl<'a> RecordSink<'a> {
    fn new(src: &'a [u8]) -> Self {
        Self {
            src,
            records: Vec::new(),
            cur_key: None,
        }
    }
    fn push_raw(&mut self, role: NodeRole, raw: Vec<u8>) {
        if role == NodeRole::Key {
            self.cur_key = Some(raw);
        } else if let Some(k) = self.cur_key.take() {
            self.records.last_mut().unwrap().push((k, raw));
        }
    }
}

impl DemandSink for RecordSink<'_> {
    type Regs = ();
    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, (): ()) {}
    fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
        self.records.push(Vec::new());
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
        let s = lo as usize;
        self.push_raw(role, self.src[s..s + len as usize].to_vec());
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
        self.push_raw(role, bytes.to_vec());
        ((), SinkAction::Continue)
    }
}

struct ActionSink {
    on_open_action: SinkAction,
    on_key_action: SinkAction,
    on_val_action: SinkAction,
    depth: i32,
    opens: usize,
    abort_on_open: Option<usize>,
    check_balance: bool,
}

impl ActionSink {
    fn new() -> Self {
        Self {
            on_open_action: SinkAction::Continue,
            on_key_action: SinkAction::Continue,
            on_val_action: SinkAction::Continue,
            depth: 0,
            opens: 0,
            abort_on_open: None,
            check_balance: false,
        }
    }
}

impl DemandSink for ActionSink {
    type Regs = ();
    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, (): ()) {}
    fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
        self.opens += 1;
        if self.abort_on_open == Some(self.opens) {
            return ((), SinkAction::Abort);
        }
        if self.check_balance {
            self.depth += 1;
            assert_eq!(self.depth, 1, "double on_open on mixed line!");
        }
        ((), self.on_open_action)
    }
    fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
        if self.check_balance {
            self.depth -= 1;
            assert_eq!(self.depth, 0);
        }
        ((), SinkAction::Continue)
    }
    fn on_scalar(
        &mut self,
        (): (),
        _: u64,
        _: u32,
        _: NodeKind,
        role: NodeRole,
        _: u16,
    ) -> ((), SinkAction) {
        (
            (),
            if role == NodeRole::Key {
                self.on_key_action
            } else {
                self.on_val_action
            },
        )
    }
    fn on_scalar_bytes(
        &mut self,
        (): (),
        _: &[u8],
        _: NodeKind,
        role: NodeRole,
        _: u16,
    ) -> ((), SinkAction) {
        (
            (),
            if role == NodeRole::Key {
                self.on_key_action
            } else {
                self.on_val_action
            },
        )
    }
}

#[test]
fn sink_action_key_before_value_and_skip_subtree_dedup_max_nodes() {
    // `on_scalar(Key)` MUST fire before scanning/validating the malformed value `"unterminated`.
    let mut key_abort = ActionSink {
        on_key_action: SinkAction::Abort,
        ..ActionSink::new()
    };
    let err = stream_logfmt_zero_dom(
        br#"a="unterminated"#,
        LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        },
        &mut key_abort,
    )
    .unwrap_err();
    assert_eq!(err.kind, ParseErrorKind::SinkAborted);

    // SkipSubtree on on_open MUST deduplicate `max_nodes` under Duplicates::First and ::Last.
    let mut skip_open = ActionSink {
        on_open_action: SinkAction::SkipSubtree,
        ..ActionSink::new()
    };
    for dup in [Duplicates::First, Duplicates::Last] {
        let ok = stream_logfmt_zero_dom(
            b"a=1 b=2 a=3 b=4",
            LogfmtOptions {
                duplicates: dup,
                max_nodes: 5,
                ..Default::default()
            },
            &mut skip_open,
        );
        assert!(ok.is_ok(), "dup={dup:?}: {ok:?}");
    }
    let err_all = stream_logfmt_zero_dom(
        b"a=1 b=2 a=3 b=4",
        LogfmtOptions {
            duplicates: Duplicates::All,
            max_nodes: 5,
            ..Default::default()
        },
        &mut skip_open,
    );
    assert_eq!(err_all.unwrap_err().kind, ParseErrorKind::NodeLimitExceeded);
}

#[test]
fn clf_requires_horizontal_whitespace_separators() {
    let clf_opts = LogfmtOptions {
        mode: LogfmtMode::Clf,
        ..Default::default()
    };
    let glued = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700]"GET /a HTTP/1.1" 200 100"#;
    assert!(!is_clf_line(glued));
    assert!(parse_logfmt_tape(glued, clf_opts).is_err());

    let glued_ref_ua =
        br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100 "https://a""ua""#;
    assert!(!is_clf_line(glued_ref_ua));
    assert!(parse_logfmt_tape(glued_ref_ua, clf_opts).is_err());

    let ok = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100 "https://a" "ua""#;
    assert!(is_clf_line(ok));
    let tape = parse_logfmt_tape(ok, clf_opts).unwrap();
    assert_eq!(tape.container_len(0), Some(11));
}

#[test]
fn strip_bom_only_at_offset_zero() {
    let bom_line = b"\xEF\xBB\xBFa=1 b=2\n";
    assert!(
        validate_logfmt(
            bom_line,
            stury::formats::logfmt::LogfmtOptions {
                strip_bom: true,
                ..(LogfmtOptions::default())
            }
        )
        .is_ok()
    );

    // When `strip_bom = false` (chunk 1+), the BOM bytes are kept as part of the key.
    let mut grab = RecordSink::new(bom_line);
    stream_logfmt_zero_dom(
        bom_line,
        stury::formats::logfmt::LogfmtOptions {
            strip_bom: false,
            ..(LogfmtOptions::default())
        },
        &mut grab,
    )
    .unwrap();
    assert_eq!(grab.records[0][0].0, b"\xEF\xBB\xBFa");
}

#[test]
fn inspect_logfmt_double_bom_strips_only_one_leading_bom() {
    let input = b"\xEF\xBB\xBF\xEF\xBB\xBFa=1\n\xEF\xBB\xBFa=2\n";
    let sum = inspect_logfmt(input, LogfmtOptions::default()).unwrap();
    assert_eq!(sum.records, 2);
    assert_eq!(sum.logfmt_records, 2);
    assert_eq!(sum.clf_records, 0);
    assert_eq!(sum.comments, 0);
    assert_eq!(sum.columns, vec![(String::from("\u{FEFF}a"), "number")]);
}

#[test]
fn stream_zero_dom_with_bom_false_preserves_bom_comment_key_and_sniff() {
    let input =
        b"\xEF\xBB\xBF#k=v\n192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] \"GET / HTTP/1.1\" 200 1\n";

    // With `strip_bom = false`, sniffing must NOT strip the BOM (so line 1 stays logfmt,
    // not a `#` comment) and the emitted first key preserves `\u{FEFF}#k`.
    let mut no_strip = RecordSink::new(input);
    stream_logfmt_zero_dom(
        input,
        stury::formats::logfmt::LogfmtOptions {
            strip_bom: false,
            ..(LogfmtOptions::default())
        },
        &mut no_strip,
    )
    .unwrap();
    assert_eq!(no_strip.records.len(), 2);
    assert_eq!(
        no_strip.records[0],
        vec![(b"\xEF\xBB\xBF#k".to_vec(), b"v".to_vec())]
    );
    assert_eq!(no_strip.records[1][0].0, b"host");

    // Contrast: with `strip_bom = true`, the BOM is stripped, `#k=v` is treated as a comment,
    // and only the CLF record is emitted.
    let mut with_strip = RecordSink::new(input);
    stream_logfmt_zero_dom(
        input,
        stury::formats::logfmt::LogfmtOptions {
            strip_bom: true,
            ..(LogfmtOptions::default())
        },
        &mut with_strip,
    )
    .unwrap();
    assert_eq!(with_strip.records.len(), 1);
    assert_eq!(with_strip.records[0][0].0, b"host");
}

#[test]
fn explicit_clf_mode_rejects_logfmt() {
    let res = parse_logfmt_tape(
        b"level=info msg=ok",
        LogfmtOptions {
            mode: LogfmtMode::Clf,
            ..Default::default()
        },
    );
    assert!(res.is_err());
}

#[cfg(feature = "cli")]
#[test]
fn cli_logfmt_and_clf_end_to_end() {
    use crate::common::cli::{cli_err, cli_ok, cli_ok_contains};
    use crate::common::mocks::TempDir;

    let dir = TempDir::new("logfmt-e2e");

    // Heterogeneous >64-line log: new key `extra` appears at row 70 and `val` drifts from int to string.
    let mut log_buf = String::new();
    for i in 0..70 {
        log_buf.push_str(&format!("id={i} val={i} level=info\n"));
    }
    log_buf.push_str("id=70 val=oops level=warn extra=hello\n");
    let log_s = dir.write_s("het.log", &log_buf);

    cli_ok_contains(
        &[
            "--from",
            "logfmt",
            "select(.id == 70) | {val, extra}",
            &log_s,
        ],
        None,
        &["\"oops\"", "\"hello\""],
    );
    cli_ok(&["validate", "--from", "logfmt", &log_s], None);
    cli_ok_contains(
        &["inspect", "--from", "logfmt", &log_s],
        None,
        &["\"dialect\": \"logfmt\"", "\"records\": 71"],
    );

    // Explicit --from clf / combined-log / access-log / logfmt:clf
    let clf_s = dir.write_s(
        "access.log",
        concat!(
            "127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] \"GET /a HTTP/1.1\" 200 100\n",
            "10.0.0.2 - - [10/Oct/2000:13:55:37 -0700] \"POST /b HTTP/1.1\" 404 50 \"https://ex.com\" \"curl/8\"\n",
        ),
    );
    cli_ok_contains(
        &[
            "--from",
            "logfmt:clf",
            "--sql",
            "SELECT method, status FROM _ WHERE status >= 400",
            &clf_s,
        ],
        None,
        &["POST", "404"],
    );

    cli_err(&["validate", "--from", "logfmt:clf", &log_s], None);
    cli_ok(&["fmt", "--from", "logfmt", "--to", "json", &log_s], None);
    cli_ok_contains(
        &["inspect", "--from", "logfmt:clf", &clf_s],
        None,
        &["\"dialect\": \"clf\"", "\"clf_records\": 2"],
    );
}

#[test]
fn exact_1024_eof_with_leading_newline_and_raw_tab() {
    let mut buf = vec![b'\n'];
    while buf.len() + 6 < 1024 {
        buf.extend_from_slice(b"a=12\n");
    }
    buf.resize(1024, b' ');
    buf[1023] = b'\n';
    let mut sink = stury::model::ValidateSink;
    let consumed = stream_logfmt_zero_dom(&buf, LogfmtOptions::default(), &mut sink).unwrap();
    assert_eq!(consumed, 1024);

    // Raw tab inside quotes must be rejected identically on fast and slow paths.
    let err =
        stream_logfmt_zero_dom(b"a=\"x\ty\"\n", LogfmtOptions::default(), &mut sink).unwrap_err();
    assert_eq!(err.kind, ParseErrorKind::InvalidControlChar);
}

#[test]
fn mixed_logfmt_clf_single_open_and_abort_not_swallowed() {
    let mixed = concat!(
        "host=web status=200\n",
        "127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] \"GET /a HTTP/1.1\" 200 100\n",
        "host=api status=500\n",
    )
    .as_bytes();
    let mut bs = ActionSink {
        check_balance: true,
        ..ActionSink::new()
    };
    stream_logfmt_zero_dom(mixed, LogfmtOptions::default(), &mut bs).unwrap();
    assert_eq!(bs.opens, 3);
    assert_eq!(bs.depth, 0);

    let mut ab = ActionSink {
        check_balance: true,
        abort_on_open: Some(2),
        ..ActionSink::new()
    };
    let err = stream_logfmt_zero_dom(mixed, LogfmtOptions::default(), &mut ab).unwrap_err();
    assert_eq!(err.kind, ParseErrorKind::SinkAborted);
}

#[test]
fn bare_key_stop_offset_in_stream_fast_last() {
    let mut stop_val = ActionSink {
        on_val_action: SinkAction::Stop,
        ..ActionSink::new()
    };
    let off =
        stream_logfmt_zero_dom(b"flag next=1\n", LogfmtOptions::default(), &mut stop_val).unwrap();
    assert_eq!(off, 4, "bare key 'flag' Stop offset must be 4");
}

#[test]
fn funnel_skip_ws_does_not_skip_past_bare_cr_anomaly() {
    use crate::common::mocks::NoopDemandSink;

    // Case 1: 128 spaces + bare `\r` at EOF (matches non-fast-path `strip_suffix(b"\r")`).
    let mut c1 = vec![b' '; 128];
    c1.push(b'\r');
    let last_c1 = stream_logfmt_zero_dom(&c1, LogfmtOptions::default(), &mut NoopDemandSink::new());
    let first_c1 = stream_logfmt_zero_dom(
        &c1,
        LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        },
        &mut NoopDemandSink::new(),
    );
    assert_eq!(last_c1.is_ok(), first_c1.is_ok(), "case 1 parity");
    assert_eq!(last_c1.unwrap(), c1.len());

    // Case 2: 128 spaces + bare `\r` + 128 spaces + `a=1\n`.
    let mut c2 = vec![b' '; 128];
    c2.push(b'\r');
    c2.extend(core::iter::repeat_n(b' ', 128));
    c2.extend_from_slice(b"a=1\n");
    let err2 = stream_logfmt_zero_dom(&c2, LogfmtOptions::default(), &mut NoopDemandSink::new())
        .unwrap_err();
    assert_eq!(err2.kind, ParseErrorKind::UnexpectedByte);

    // Case 3: `a=1` + 128 spaces + bare `\r` + 128 spaces + `b=2\n`.
    let mut c3 = b"a=1".to_vec();
    c3.extend(core::iter::repeat_n(b' ', 128));
    c3.push(b'\r');
    c3.extend(core::iter::repeat_n(b' ', 128));
    c3.extend_from_slice(b"b=2\n");
    let err3 = stream_logfmt_zero_dom(&c3, LogfmtOptions::default(), &mut NoopDemandSink::new())
        .unwrap_err();
    assert_eq!(err3.kind, ParseErrorKind::UnexpectedByte);

    // Also verify columnar table decode & projected reader reject cases 2 & 3 consistently.
    #[cfg(feature = "__columnar")]
    {
        use crate::common::mocks::SliceReadAt as SliceRa;
        use std::sync::Arc;
        use stury::formats::logfmt::{LogfmtProjectedReader, read_logfmt_table_batches};
        use stury::host::{InlineExecutor, NeverCancel, ReadAt};
        use stury::model::columnar::{LogicalType, OwnedBatch};

        for (label, data) in [("leading-cr", &c2), ("mid-cr", &c3)] {
            assert!(
                read_logfmt_table_batches(
                    data,
                    LogfmtOptions::default(),
                    None,
                    &InlineExecutor,
                    &NeverCancel
                )
                .is_err(),
                "table decode must reject {label}"
            );
            let ra: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(data.as_slice())));
            let reader = LogfmtProjectedReader::new(
                ra,
                LogfmtOptions::default(),
                vec![String::from("a")],
                vec![LogicalType::Utf8],
                Vec::new(),
                None,
            );
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(
                cur.next_batch(&mut batch, &NeverCancel).is_err(),
                "projected reader must reject {label}"
            );
        }

        assert!(
            read_logfmt_table_batches(
                &c1,
                LogfmtOptions::default(),
                None,
                &InlineExecutor,
                &NeverCancel
            )
            .is_ok(),
            "table decode must match line parser on trailing CR at EOF"
        );
        let ra1: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(c1.as_slice())));
        let reader1 = LogfmtProjectedReader::new(
            ra1,
            LogfmtOptions::default(),
            vec![String::from("a")],
            vec![LogicalType::Utf8],
            Vec::new(),
            None,
        );
        let mut cur1 = reader1.new_cursor();
        let mut batch1 = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur1.next_batch(&mut batch1, &NeverCancel).is_ok());
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn funnel_lexer_rejects_anomalies_at_byte_140_across_all_paths() {
    use crate::common::mocks::{NoopDemandSink, SliceReadAt as SliceRa};
    use std::sync::Arc;
    use stury::formats::logfmt::{
        LogfmtProjectedReader, read_logfmt_table_batches, validate_logfmt,
    };
    use stury::host::{NeverCancel, ReadAt};
    use stury::model::columnar::{LogicalType, OwnedBatch};

    let cases: [(&str, &[u8]); 5] = [
        ("nul", b"abc=\x00"),
        ("soh", b"abc=\x01"),
        ("del", b"abc=\x7F"),
        ("quoted-tab", b"abc=\"x\ty\""),
        ("quoted-cr", b"abc=\"x\ry\""),
    ];

    for dup in [Duplicates::Last, Duplicates::First] {
        let opts = LogfmtOptions {
            duplicates: dup,
            ..Default::default()
        };
        for (label, payload) in cases {
            // Place `payload` inside block 2 at byte offset 140 after clean blocks 0 & 1.
            // Also include a whitespace-spanning jump into block 2 before the payload.
            let mut data = Vec::with_capacity(200);
            data.extend_from_slice(b"a=1 ");
            while data.len() < 140 {
                data.push(b' ');
            }
            assert_eq!(data.len(), 140);
            data.extend_from_slice(payload);
            data.extend_from_slice(b" z=ok\n");

            assert!(
                validate_logfmt(&data, stury::formats::logfmt::LogfmtOptions::default()).is_err(),
                "validate_logfmt must reject {label} ({dup:?})"
            );
            let mut sink = NoopDemandSink::new();
            assert!(
                stream_logfmt_zero_dom(&data, opts, &mut sink).is_err(),
                "stream_logfmt_zero_dom must reject {label} ({dup:?})"
            );
            assert!(
                read_logfmt_table_batches(
                    &data,
                    opts,
                    None,
                    &stury::host::InlineExecutor,
                    &NeverCancel
                )
                .is_err(),
                "read_logfmt_table_batches must reject {label} ({dup:?})"
            );

            let ra: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(data.as_slice())));
            for proj_col in ["abc", "a"] {
                let reader = LogfmtProjectedReader::new(
                    Arc::clone(&ra),
                    opts,
                    vec![String::from(proj_col)],
                    vec![LogicalType::Utf8],
                    Vec::new(),
                    None,
                );
                let mut cur = reader.new_cursor();
                let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
                assert!(
                    cur.next_batch(&mut batch, &NeverCancel).is_err(),
                    "LogfmtProjectedReader(proj={proj_col}) must reject {label} ({dup:?})"
                );
            }

            // Also test `key=value` spanning straight from block 1 into block 2 with anomaly at 140.
            let mut dense = Vec::with_capacity(200);
            dense.extend_from_slice(b"a=");
            dense.extend(std::iter::repeat_n(b'x', 130));
            dense.extend_from_slice(b" ");
            while dense.len() < 140 {
                dense.push(b' ');
            }
            dense.extend_from_slice(payload);
            dense.extend_from_slice(b"\n");
            let ra_dense: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(dense.as_slice())));
            for proj_col in ["abc", "a"] {
                let reader = LogfmtProjectedReader::new(
                    Arc::clone(&ra_dense),
                    opts,
                    vec![String::from(proj_col)],
                    vec![LogicalType::Utf8],
                    Vec::new(),
                    None,
                );
                let mut cur = reader.new_cursor();
                let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
                assert!(
                    cur.next_batch(&mut batch, &NeverCancel).is_err(),
                    "LogfmtProjectedReader(dense, proj={proj_col}) must reject {label} ({dup:?})"
                );
            }
        }
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn sniff_and_projected_reader_strip_only_one_leading_bom() {
    use crate::common::mocks::SliceReadAt as SliceRa;
    use std::sync::Arc;
    use stury::formats::logfmt::{LogfmtProjectedReader, sniff_logfmt_schema};
    use stury::host::{NeverCancel, ReadAt};
    use stury::model::columnar::{OwnedBatch, ScalarValue};

    let input = b"\xEF\xBB\xBF\xEF\xBB\xBFa=1 b=2\n\xEF\xBB\xBFa=3 b=4\n";
    let opts = LogfmtOptions::default();
    let (names, tys) = sniff_logfmt_schema(input, opts).unwrap();
    assert_eq!(names, vec![String::from("\u{FEFF}a"), String::from("b")]);

    let ra: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(input.as_slice())));
    let reader = LogfmtProjectedReader::new(ra, opts, names, tys, Vec::new(), None);
    let mut cur = reader.new_cursor();
    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
    assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
    assert_eq!(batch.raw_len, 2);
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(1),
        ScalarValue::Int64(3)
    );
    assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
}

#[cfg(feature = "__columnar")]
#[test]
fn projected_reader_multi_batch_via_sink_and_validate_only_edge_cases() {
    use crate::common::mocks::SliceReadAt as SliceRa;
    use std::sync::Arc;
    use stury::formats::logfmt::LogfmtProjectedReader;
    use stury::host::{NeverCancel, ReadAt};
    use stury::model::columnar::{LogicalType, OwnedBatch, ScalarValue};

    // Multi-batch (> 2048 rows) on drain_chunk_via_sink via Duplicates::Refuse.
    let mut many = Vec::new();
    for i in 0..2500usize {
        many.extend_from_slice(format!("id={i} msg=ok\n").as_bytes());
    }
    let ra_many: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(many.as_slice())));
    let reader_refuse = LogfmtProjectedReader::new(
        ra_many,
        LogfmtOptions {
            duplicates: Duplicates::Refuse,
            ..Default::default()
        },
        vec![String::from("id")],
        vec![LogicalType::Int64],
        Vec::new(),
        None,
    );
    let mut cur = reader_refuse.new_cursor();
    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
    let mut total = 0usize;
    let mut batches = 0usize;
    while cur.next_batch(&mut batch, &NeverCancel).unwrap() {
        total += batch.raw_len;
        batches += 1;
    }
    assert_eq!(total, 2500);
    assert!(batches >= 2);

    // Duplicates::First + preds.is_empty(): saturates validate_only, ignores drifted duplicate,
    // and still rejects malformed trailing tokens.
    let dup_ok = b"code=200 code=notanint other=val\n";
    let ra_ok: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(dup_ok.as_slice())));
    let r_ok = LogfmtProjectedReader::new(
        ra_ok,
        LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        },
        vec![String::from("code")],
        vec![LogicalType::Int64],
        Vec::new(),
        None,
    );
    let mut c_ok = r_ok.new_cursor();
    assert!(c_ok.next_batch(&mut batch, &NeverCancel).unwrap());
    assert_eq!(batch.raw_len, 1);
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(200)
    );

    let dup_bad = b"code=200 trailing=\"unterminated\n";
    let ra_bad: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(dup_bad.as_slice())));
    let r_bad = LogfmtProjectedReader::new(
        ra_bad,
        LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        },
        vec![String::from("code")],
        vec![LogicalType::Int64],
        Vec::new(),
        None,
    );
    let mut c_bad = r_bad.new_cursor();
    assert!(c_bad.next_batch(&mut batch, &NeverCancel).is_err());
}

#[cfg(feature = "__columnar")]
#[test]
fn non_slice_read_at_error_offset_with_leading_bom_across_64k() {
    use crate::common::mocks::{NonSliceReadAt, SliceReadAt as SliceRa};
    use std::sync::Arc;
    use stury::formats::logfmt::LogfmtProjectedReader;
    use stury::host::{NeverCancel, ReadAt};
    use stury::model::columnar::{LogicalType, OwnedBatch};

    let mut data = Vec::with_capacity(70 * 1024);
    data.extend_from_slice(b"\xEF\xBB\xBF");
    let line = b"a=1 b=ok\n";
    while data.len() < 66 * 1024 {
        data.extend_from_slice(line);
    }
    let err_line_start = data.len() as u64;
    data.extend_from_slice(b"a=\"unterminated\n");
    let expected_off = err_line_start + 2; // opening quote of unterminated string

    let buf: Arc<[u8]> = Arc::from(data.as_slice());
    let ra_non_slice: Arc<dyn ReadAt> = Arc::new(NonSliceReadAt(data));
    let ra_slice: Arc<dyn ReadAt> = Arc::new(SliceRa(buf));
    let mut offsets = Vec::new();
    for ra in [ra_non_slice, ra_slice] {
        let reader = LogfmtProjectedReader::new(
            ra,
            LogfmtOptions::default(),
            vec![String::from("a")],
            vec![LogicalType::Utf8],
            Vec::new(),
            None,
        );
        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        let err = loop {
            match cur.next_batch(&mut batch, &NeverCancel) {
                Ok(true) => continue,
                Ok(false) => panic!("expected parse error across 64 KiB boundary"),
                Err(e) => break e,
            }
        };
        offsets.push(err.offset);
    }
    assert_eq!(offsets, vec![Some(expected_off), Some(expected_off)]);
}

#[test]
fn funnel_next_pair_fast_64_byte_window_boundaries() {
    let val60 = "a".repeat(60);
    let key62 = "k".repeat(62);

    // 1. Quoted value with `end_off == 64` (`k="` + 60 ASCII bytes + `"`, closing quote at 63).
    let q_end64_nl = format!("k=\"{val60}\"\n");
    assert_eq!(q_end64_nl.len(), 65);
    let q_end64_sp = format!("k=\"{val60}\" z=ok\n");
    let q_end64_bad = format!("k=\"{val60}\"x\n");

    // 2. `v_off == 63` (`klen == 62` key + `=` + quoted value starting at offset 63).
    let voff63_ok_nl = format!("{key62}=\"hello\"\n");
    let voff63_ok_sp = format!("{key62}=\"hello\" z=7\n");
    let voff63_bad_trail = format!("{key62}=\"hello\"x\n");
    let voff63_bad_unterm = format!("{key62}=\"unterminated\n");

    // 3. Unquoted value with `end_off >= 64` containing an embedded `"` at offset 60.
    let unq_prefix58 = "a".repeat(58);
    let unq_emb_quote_unterm = format!("k={unq_prefix58}\"bar\n");
    let unq_emb_quote_paired = format!("k={unq_prefix58}\"bar\"\n");

    for dup in [Duplicates::Last, Duplicates::First] {
        let opts = LogfmtOptions {
            duplicates: dup,
            ..Default::default()
        };

        for (label, input, expected) in [
            (
                "end_off==64+nl",
                q_end64_nl.as_bytes(),
                vec![(b"k".to_vec(), val60.as_bytes().to_vec())],
            ),
            (
                "end_off==64+space",
                q_end64_sp.as_bytes(),
                vec![
                    (b"k".to_vec(), val60.as_bytes().to_vec()),
                    (b"z".to_vec(), b"ok".to_vec()),
                ],
            ),
            (
                "v_off==63+nl",
                voff63_ok_nl.as_bytes(),
                vec![(key62.as_bytes().to_vec(), b"hello".to_vec())],
            ),
            (
                "v_off==63+space",
                voff63_ok_sp.as_bytes(),
                vec![
                    (key62.as_bytes().to_vec(), b"hello".to_vec()),
                    (b"z".to_vec(), b"7".to_vec()),
                ],
            ),
        ] {
            let mut cap = RecordSink::new(input);
            let consumed = stream_logfmt_zero_dom(input, opts, &mut cap)
                .unwrap_or_else(|e| panic!("{label} ({dup:?}) failed: {e:?}"));
            assert_eq!(consumed, input.len(), "{label} ({dup:?})");
            assert_eq!(cap.records, vec![expected], "{label} ({dup:?})");
        }

        let bad_cases = [
            (
                "end_off==64+trailing",
                q_end64_bad.as_bytes(),
                ParseErrorKind::TrailingBytes,
                64u64,
            ),
            (
                "v_off==63+trailing",
                voff63_bad_trail.as_bytes(),
                ParseErrorKind::TrailingBytes,
                70u64,
            ),
            (
                "v_off==63+unterm",
                voff63_bad_unterm.as_bytes(),
                ParseErrorKind::UnexpectedEof,
                63u64,
            ),
            (
                "unq_end>=64+emb_quote_unterm",
                unq_emb_quote_unterm.as_bytes(),
                ParseErrorKind::UnexpectedByte,
                60u64,
            ),
            (
                "unq_end>=64+emb_quote_paired",
                unq_emb_quote_paired.as_bytes(),
                ParseErrorKind::UnexpectedByte,
                60u64,
            ),
        ];
        for (label, input, exp_kind, exp_off) in bad_cases {
            let mut cap = RecordSink::new(input);
            let err = stream_logfmt_zero_dom(input, opts, &mut cap)
                .expect_err(&format!("{label} ({dup:?}) must fail"));
            assert_eq!(
                (err.kind, err.offset),
                (exp_kind, exp_off),
                "{label} ({dup:?})"
            );
        }

        #[cfg(feature = "__columnar")]
        {
            use stury::formats::logfmt::read_logfmt_table_batches;
            use stury::host::NeverCancel;
            use stury::model::SourceErrorKind;
            use stury::model::columnar::ScalarValue;

            for (label, input, exp_names, exp_vals) in [
                (
                    "end_off==64+nl",
                    q_end64_nl.as_bytes(),
                    vec!["k".to_string()],
                    vec![ScalarValue::Utf8(val60.clone())],
                ),
                (
                    "end_off==64+space",
                    q_end64_sp.as_bytes(),
                    vec!["k".to_string(), "z".to_string()],
                    vec![
                        ScalarValue::Utf8(val60.clone()),
                        ScalarValue::Utf8("ok".into()),
                    ],
                ),
                (
                    "v_off==63+nl",
                    voff63_ok_nl.as_bytes(),
                    vec![key62.clone()],
                    vec![ScalarValue::Utf8("hello".into())],
                ),
                (
                    "v_off==63+space",
                    voff63_ok_sp.as_bytes(),
                    vec![key62.clone(), "z".to_string()],
                    vec![ScalarValue::Utf8("hello".into()), ScalarValue::Int64(7)],
                ),
            ] {
                let t = read_logfmt_table_batches(
                    input,
                    opts,
                    None,
                    &stury::host::InlineExecutor,
                    &NeverCancel,
                )
                .unwrap();
                assert_eq!(t.names, exp_names, "{label} ({dup:?}) names");
                for (ci, want) in exp_vals.iter().enumerate() {
                    assert_eq!(
                        t.batches[0].columns[ci].slice_row_typed_scalar(0),
                        *want,
                        "{label} ({dup:?}) col {ci}"
                    );
                }
            }
            for (label, input, _, exp_off) in bad_cases {
                let err = read_logfmt_table_batches(
                    input,
                    opts,
                    None,
                    &stury::host::InlineExecutor,
                    &NeverCancel,
                )
                .expect_err(&format!("table {label} ({dup:?}) must fail"));
                assert_eq!(
                    (err.kind, err.offset),
                    (SourceErrorKind::Corrupt, Some(exp_off)),
                    "table {label} ({dup:?})"
                );
            }
        }
    }
}
