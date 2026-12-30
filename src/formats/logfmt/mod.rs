//! Streaming `logfmt` (Brandur/Heroku) and Apache/Nginx Common & Combined access log (CLF/ELF)
//! parser, zero-DOM [`crate::model::DemandSink`] driver, [`crate::model::TreeTape`]
//! reader, and streaming tree/batch writer (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

pub(crate) mod clf;
pub(crate) mod parse;
#[cfg(feature = "__columnar")]
pub(crate) mod table;
pub(crate) mod write;

pub use clf::is_clf_line;
pub use parse::{
    LogfmtSummary, for_each_logfmt_tape, inspect_logfmt, parse_logfmt_tape, stream_logfmt_zero_dom,
    validate_logfmt, validate_logfmt_with_options,
};
#[allow(unused_imports)]
pub(crate) use parse::{for_each_logfmt_tape_with_bom, is_strict_json_number, is_valid_logfmt_key};
#[doc(hidden)]
pub use parse::{stream_logfmt_zero_dom_with_bom, validate_logfmt_with_bom};
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use table::supports_raw_byte_predicate;
#[cfg(feature = "__columnar")]
pub use table::{
    LogfmtProjectedCursor, LogfmtProjectedReader, LogfmtTableResult, read_logfmt_table_batches,
    read_logfmt_table_batches_parallel, read_logfmt_table_batches_parallel_with_budget,
    sniff_logfmt_schema,
};
#[cfg(feature = "__columnar")]
pub use write::LogfmtBatchWriter;
pub use write::LogfmtWriter;
#[doc(hidden)]
pub use write::needs_quoting;

use crate::model::format::Duplicates;

/// Line-parsing dialect selector for `FormatId::Logfmt`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum LogfmtMode {
    /// Detect Apache/Nginx CLF/Combined lines automatically; otherwise parse as `logfmt`.
    #[default]
    Auto,
    /// Parse every non-blank line strictly as `logfmt` (`key=val` / bare keys).
    Logfmt,
    /// Parse every non-blank line strictly as Apache/Nginx CLF or Combined access log.
    Clf,
}

/// Configuration options for `logfmt` and CLF/ELF parsing and validation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LogfmtOptions {
    /// Dialect mode (`Auto`, `Logfmt`, or `Clf`).
    pub mode: LogfmtMode,
    /// Duplicate key handling policy within each record line.
    pub duplicates: Duplicates,
    /// Skip lines whose first non-horizontal-whitespace byte is `#`.
    pub allow_comments: bool,
    /// Infer strict RFC 8259 numbers, `true`, `false`, and `null` on unquoted `logfmt` values.
    /// Quoted values are always preserved as strings. Bare keys always evaluate to `true`.
    pub typed_scalars: bool,
    /// Maximum container nesting depth (`0` rejects any record object).
    pub max_depth: usize,
    /// Optional maximum tape node count per record (`0` = unbounded).
    pub max_nodes: usize,
}

impl Default for LogfmtOptions {
    fn default() -> Self {
        Self {
            mode: LogfmtMode::Auto,
            duplicates: Duplicates::Last,
            allow_comments: true,
            typed_scalars: true,
            max_depth: crate::model::DEFAULT_MAX_DEPTH,
            max_nodes: 0,
        }
    }
}

#[cfg(test)]
mod tests {
    use alloc::string::String;
    use alloc::vec;
    use alloc::vec::Vec;

    use super::*;
    #[cfg(feature = "__columnar")]
    use crate::model::write::{FormatBatchWriter, FormatWriter, WriteOptions};
    use crate::model::{DemandSink, NodeKind, NodeRole, SinkAction, TreeTape};

    fn tape_to_json(tape: &TreeTape<'_>) -> String {
        let mut out = Vec::new();
        crate::model::write::write_tape_json_compact_at(tape, 0, &mut out);
        String::from_utf8(out).unwrap()
    }

    #[derive(Default)]
    struct TestSink<'a> {
        src: &'a [u8],
        finished: usize,
        closes: usize,
        on_open_act: Option<SinkAction>,
        on_key: Option<(Option<&'static str>, SinkAction)>,
        on_val_act: Option<SinkAction>,
        stop_after_closes: usize,
    }
    impl TestSink<'_> {
        fn check_key(&self, k: &str) -> SinkAction {
            match self.on_key {
                Some((None, act)) => act,
                Some((Some(t), act)) if k == t => act,
                _ => SinkAction::Continue,
            }
        }
    }
    impl DemandSink for TestSink<'_> {
        type Regs = usize;
        fn init_regs(&mut self) -> usize {
            0
        }
        fn finish_regs(&mut self, regs: usize) {
            self.finished = regs + 1;
        }
        fn on_scalar(
            &mut self,
            regs: usize,
            lo: u64,
            len: u32,
            _: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> (usize, SinkAction) {
            let act = if role == NodeRole::Key {
                let k = self
                    .src
                    .get(lo as usize..lo as usize + len as usize)
                    .and_then(|s| core::str::from_utf8(s).ok())
                    .unwrap_or("");
                self.check_key(k)
            } else {
                self.on_val_act.unwrap_or(SinkAction::Continue)
            };
            (regs + 1, act)
        }
        fn on_scalar_bytes(
            &mut self,
            regs: usize,
            bytes: &[u8],
            _: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> (usize, SinkAction) {
            let act = if role == NodeRole::Key {
                self.check_key(core::str::from_utf8(bytes).unwrap_or(""))
            } else {
                self.on_val_act.unwrap_or(SinkAction::Continue)
            };
            (regs + 1, act)
        }
        fn on_open(
            &mut self,
            regs: usize,
            _: u64,
            _: NodeKind,
            _: NodeRole,
        ) -> (usize, SinkAction) {
            (regs + 1, self.on_open_act.unwrap_or(SinkAction::Continue))
        }
        fn on_close(&mut self, regs: usize, _: u64, _: NodeKind) -> (usize, SinkAction) {
            self.closes += 1;
            let act = if self.stop_after_closes > 0 && self.closes >= self.stop_after_closes {
                SinkAction::Stop
            } else {
                SinkAction::Continue
            };
            (regs + 1, act)
        }
    }

    #[test]
    fn parse_bare_quoted_escaped_and_typed_scalars() {
        let line = br#"ts=2026-01-02T03:04:05Z level=info msg="hello \"world\"\nline2" debug status=200 latency=12.5 ok=true err=false note=null empty="" zip=007 raw_num="42" raw_bool="true" raw_null="null" url=https://example.com?a=1&b=2"#;
        assert_eq!(
            tape_to_json(&parse_logfmt_tape(line, LogfmtOptions::default()).unwrap()),
            r#"{"ts":"2026-01-02T03:04:05Z","level":"info","msg":"hello \"world\"\nline2","debug":true,"status":200,"latency":12.5,"ok":true,"err":false,"note":null,"empty":"","zip":"007","raw_num":"42","raw_bool":"true","raw_null":"null","url":"https://example.com?a=1&b=2"}"#
        );
    }

    #[test]
    fn parse_unicode_escapes_and_surrogates() {
        let line = br#"a="\u0041\u00e9" emoji="\uD83D\uDE00""#;
        assert_eq!(
            tape_to_json(&parse_logfmt_tape(line, LogfmtOptions::default()).unwrap()),
            "{\"a\":\"A\u{e9}\",\"emoji\":\"\u{1f600}\"}"
        );
    }

    #[test]
    fn parse_string_only_mode_preserves_unquoted_scalars() {
        let opts = LogfmtOptions {
            typed_scalars: false,
            ..Default::default()
        };
        assert_eq!(
            tape_to_json(&parse_logfmt_tape(b"status=200 ok=true note=null debug", opts).unwrap()),
            r#"{"status":"200","ok":"true","note":"null","debug":true}"#
        );
    }

    #[test]
    fn parse_skips_blank_and_comment_lines() {
        let src = b"\n   \n# header comment\n  # indented\na=1 b=2\n\na=3 b=4\n# trailing\n";
        let mut docs = Vec::new();
        for_each_logfmt_tape(src, LogfmtOptions::default(), |t| {
            docs.push(tape_to_json(t));
            Ok::<_, crate::model::SourceError>(())
        })
        .unwrap();
        assert_eq!(docs, vec![r#"{"a":1,"b":2}"#, r#"{"a":3,"b":4}"#]);
    }

    #[test]
    fn parse_comment_disabled_rejects_bare_or_parses() {
        let opts = LogfmtOptions {
            allow_comments: false,
            ..Default::default()
        };
        assert_eq!(
            tape_to_json(&parse_logfmt_tape(b"#foo=bar", opts).unwrap()),
            r##"{"#foo":"bar"}"##
        );
    }

    #[test]
    fn parse_duplicate_policies() {
        let src = b"a=1 b=2 a=3";
        let opts = |duplicates| LogfmtOptions {
            duplicates,
            ..Default::default()
        };
        assert_eq!(
            tape_to_json(&parse_logfmt_tape(src, opts(Duplicates::Last)).unwrap()),
            r#"{"a":3,"b":2}"#
        );
        assert_eq!(
            tape_to_json(&parse_logfmt_tape(src, opts(Duplicates::First)).unwrap()),
            r#"{"a":1,"b":2}"#
        );
        let all = parse_logfmt_tape(src, opts(Duplicates::All)).unwrap();
        assert_eq!(all.nodes().len(), 7);
        assert_eq!(all.raw_bytes(all.nodes()[2]), Some(b"1".as_slice()));
        assert_eq!(all.raw_bytes(all.nodes()[6]), Some(b"3".as_slice()));
        assert_eq!(
            parse_logfmt_tape(src, opts(Duplicates::Refuse))
                .unwrap_err()
                .offset,
            Some(8)
        );
    }

    #[test]
    fn parse_malformed_inputs_return_byte_offsets() {
        for &(input, expected_off) in &[
            (br#"msg="unterminated"#.as_slice(), 4u64),
            (br#"msg="\q""#, 6),
            (br#"msg="a"garbage"#, 7),
            (b"=empty_key", 0),
            (b"a=foo\"bar", 5),
            (b"a=\xff", 2),
            (b"a=\"\n\"", 2),
            (b"a=1\nb=2\n", 4),
        ] {
            let err = parse_logfmt_tape(input, LogfmtOptions::default()).unwrap_err();
            assert_eq!(err.offset, Some(expected_off), "{input:?}: {err:?}");
        }
    }

    #[test]
    fn parse_enforces_max_depth_and_max_nodes() {
        assert!(
            parse_logfmt_tape(
                b"a=1",
                LogfmtOptions {
                    max_depth: 0,
                    ..Default::default()
                }
            )
            .is_err()
        );
        assert!(
            parse_logfmt_tape(
                b"a=1 b=2 c=3",
                LogfmtOptions {
                    max_nodes: 5,
                    ..Default::default()
                }
            )
            .is_err()
        );
    }

    #[test]
    fn clf_common_and_combined_logs() {
        for (line, want) in [
            (
                br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /apache_pb.gif HTTP/1.0" 200 2326"#.as_slice(),
                r#"{"host":"127.0.0.1","ident":null,"user":"frank","time":"10/Oct/2000:13:55:36 -0700","method":"GET","path":"/apache_pb.gif","protocol":"HTTP/1.0","status":200,"bytes":2326}"#,
            ),
            (
                br#"192.168.1.10 - - [10/Oct/2000:13:55:36 -0700] "POST /api/items?a=1 HTTP/1.1" 201 - "https://example.com/" "curl/8.0 \"test\"""#,
                r#"{"host":"192.168.1.10","ident":null,"user":null,"time":"10/Oct/2000:13:55:36 -0700","method":"POST","path":"/api/items?a=1","protocol":"HTTP/1.1","status":201,"bytes":null,"referer":"https://example.com/","user_agent":"curl/8.0 \"test\""}"#,
            ),
        ] {
            assert!(is_clf_line(line));
            assert_eq!(
                tape_to_json(&parse_logfmt_tape(line, LogfmtOptions::default()).unwrap()),
                want
            );
        }
        for non in [
            b"level=info msg=ok".as_slice(),
            b"a,b,c",
            b"[section]",
            b"{\"a\":1}",
        ] {
            assert!(!is_clf_line(non));
        }
    }

    #[test]
    fn demand_sink_actions_and_finish_regs() {
        let src = b"a=1 b=2\nc=3 d=4\n";
        let mut s1 = TestSink {
            src,
            stop_after_closes: 1,
            ..Default::default()
        };
        assert_eq!(
            stream_logfmt_zero_dom(src, LogfmtOptions::default(), &mut s1).unwrap(),
            7
        );
        assert!(s1.closes == 1 && s1.finished > 0);

        let abort_src = b"a=\"x\\n\"";
        let mut s2 = TestSink {
            src: abort_src,
            on_key: Some((Some("a"), SinkAction::Abort)),
            ..Default::default()
        };
        assert!(stream_logfmt_zero_dom(abort_src, LogfmtOptions::default(), &mut s2).is_err());
        assert!(s2.finished > 0);
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn writer_roundtrip_sort_keys_and_nested_flattening() {
        use crate::model::columnar::ScalarValue;
        let kv = |k: &str, v| (String::from(k).into(), v);
        let rec = ScalarValue::Struct(vec![
            kv("z", ScalarValue::Int64(1)),
            kv("a", ScalarValue::Utf8(String::from("hello world"))),
            kv(
                "b",
                ScalarValue::Struct(vec![
                    kv("c", ScalarValue::Int64(2)),
                    kv("d", ScalarValue::Utf8(String::from("x=y"))),
                ]),
            ),
            kv(
                "arr",
                ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]),
            ),
            kv("flag", ScalarValue::Bool(true)),
            kv("n", ScalarValue::Null),
            kv("empty", ScalarValue::Utf8(String::new())),
        ]);
        let mut out = Vec::new();
        let mut w = LogfmtWriter::new(WriteOptions {
            sort_keys: true,
            ..Default::default()
        })
        .unwrap();
        w.write_scalar(&rec, &mut out).unwrap();
        w.finish(&mut out).unwrap();
        let expected_line =
            "a=\"hello world\" arr=[1,2] b.c=2 b.d=\"x=y\" empty=\"\" flag=true n=null z=1\n";
        assert_eq!(core::str::from_utf8(&out).unwrap(), expected_line);

        let reparsed = parse_logfmt_tape(&out, LogfmtOptions::default()).unwrap();
        assert_eq!(
            tape_to_json(&reparsed),
            r#"{"a":"hello world","arr":"[1,2]","b.c":2,"b.d":"x=y","empty":"","flag":true,"n":null,"z":1}"#
        );

        let mut out2 = Vec::new();
        w.write_tree(&reparsed, None, &mut out2).unwrap();
        w.finish(&mut out2).unwrap();
        assert_eq!(core::str::from_utf8(&out2).unwrap(), expected_line);
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn batch_writer_emits_logfmt_rows() {
        use crate::model::columnar::{
            ColumnData, ColumnVector, LogicalType, ScalarValue, VectorBatch,
        };
        let mut bw = LogfmtBatchWriter::new(WriteOptions {
            sort_keys: true,
            ..Default::default()
        })
        .unwrap();
        let mut out = Vec::new();
        bw.begin(
            &["status", "msg"],
            &[LogicalType::Int64, LogicalType::Utf8],
            &mut out,
        )
        .unwrap();
        let c0 = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![200, 404]));
        let c1 = ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8(String::from("ok")),
                ScalarValue::Utf8(String::from("not found")),
            ],
        )
        .unwrap();
        let batch = VectorBatch::dense(vec![c0, c1], 2, 0);
        bw.write_batch(&batch, &mut out).unwrap();
        bw.finish(&mut out).unwrap();
        assert_eq!(
            core::str::from_utf8(&out).unwrap(),
            "msg=ok status=200\nmsg=\"not found\" status=404\n"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn writer_quotes_ambiguous_strings_and_non_finite_floats() {
        use crate::model::columnar::ScalarValue;
        let kv = |k: &str, v| (String::from(k).into(), v);
        let rec = ScalarValue::Struct(vec![
            kv("num_s", ScalarValue::Utf8(String::from("42"))),
            kv("bool_t", ScalarValue::Utf8(String::from("true"))),
            kv("bool_f", ScalarValue::Utf8(String::from("false"))),
            kv("null_s", ScalarValue::Utf8(String::from("null"))),
            kv("nan", ScalarValue::Float64(f64::NAN)),
            kv("pos_inf", ScalarValue::Float64(f64::INFINITY)),
            kv("neg_inf", ScalarValue::Float64(f64::NEG_INFINITY)),
        ]);
        let mut out = Vec::new();
        let mut w = LogfmtWriter::new(WriteOptions::default()).unwrap();
        w.write_scalar(&rec, &mut out).unwrap();
        w.finish(&mut out).unwrap();
        assert_eq!(
            core::str::from_utf8(&out).unwrap(),
            "num_s=\"42\" bool_t=\"true\" bool_f=\"false\" null_s=\"null\" nan=\"NaN\" pos_inf=\"inf\" neg_inf=\"-inf\"\n"
        );
        assert_eq!(
            tape_to_json(&parse_logfmt_tape(&out, LogfmtOptions::default()).unwrap()),
            r#"{"num_s":"42","bool_t":"true","bool_f":"false","null_s":"null","nan":"NaN","pos_inf":"inf","neg_inf":"-inf"}"#
        );
    }

    #[test]
    fn demand_sink_abort_stops_before_later_malformed_token() {
        let mut sink = TestSink {
            on_key: Some((None, SinkAction::Abort)),
            ..Default::default()
        };
        let err = stream_logfmt_zero_dom(
            br#"a=1 b="unterminated"#,
            LogfmtOptions {
                duplicates: Duplicates::All,
                ..Default::default()
            },
            &mut sink,
        )
        .unwrap_err();
        assert_eq!(err.kind, crate::model::ParseErrorKind::SinkAborted);
        assert!(sink.finished > 0);
    }

    #[test]
    fn clf_explicit_mode_validation_and_error_offsets() {
        let clf_opts = LogfmtOptions {
            mode: LogfmtMode::Clf,
            ..Default::default()
        };
        for bad in [
            br#"127.0.0.1 - - [not-a-timestamp] "GET / HTTP/1.1" 200 10"#.as_slice(),
            br#"127.0.0.1 - - [10/Oct/2000:13:55:36 -0700] "GET / HTTP/1.1" 200 10 "https://a""#,
            b"127.0.0.1 - - [10/Oct/2000:13:55:36 -0700] \"GET /\x7f HTTP/1.1\" 200 10",
        ] {
            assert!(parse_logfmt_tape(bad, clf_opts).is_err());
        }
        assert_eq!(
            inspect_logfmt(b"\xEF\xBB\xBFa=1 b=2", LogfmtOptions::default())
                .unwrap()
                .columns
                .len(),
            2
        );
        assert_eq!(
            inspect_logfmt(
                b"a=1",
                LogfmtOptions {
                    max_depth: 0,
                    ..Default::default()
                }
            )
            .unwrap_err()
            .offset,
            Some(0)
        );
        assert_eq!(
            inspect_logfmt(b"a=\"\xff\"", LogfmtOptions::default())
                .unwrap_err()
                .offset,
            Some(3)
        );
    }

    #[test]
    fn stop_offsets_skip_refuse_clf_max_nodes_and_empty_struct_write() {
        let mut stop_val = TestSink {
            on_val_act: Some(SinkAction::Stop),
            ..Default::default()
        };
        assert_eq!(
            stream_logfmt_zero_dom(b"a=12 b=34\n", LogfmtOptions::default(), &mut stop_val)
                .unwrap(),
            4
        );

        let mut skip_open = TestSink {
            on_open_act: Some(SinkAction::SkipSubtree),
            ..Default::default()
        };
        assert_eq!(
            stream_logfmt_zero_dom(
                b"a=1 a=2",
                LogfmtOptions {
                    duplicates: Duplicates::Refuse,
                    ..Default::default()
                },
                &mut skip_open,
            )
            .unwrap_err()
            .kind,
            crate::model::ParseErrorKind::DuplicateKey
        );

        let clf = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#;
        assert_eq!(
            stream_logfmt_zero_dom(
                clf,
                LogfmtOptions {
                    max_nodes: 5,
                    ..Default::default()
                },
                &mut skip_open,
            )
            .unwrap_err()
            .kind,
            crate::model::ParseErrorKind::NodeLimitExceeded
        );

        #[cfg(feature = "__columnar")]
        {
            let mut out = Vec::new();
            let mut w = LogfmtWriter::new(WriteOptions::default()).unwrap();
            w.write_scalar(
                &crate::model::columnar::ScalarValue::Struct(vec![]),
                &mut out,
            )
            .unwrap();
            w.finish(&mut out).unwrap();
            assert_eq!(out, b"\n");
        }
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn batch_writer_logical_type_matches_constant_and_variant() {
        use crate::model::columnar::{
            ColumnData, ColumnVector, LogicalType, ScalarValue, TimeUnit, VectorBatch,
        };
        let cases = [
            ("d", LogicalType::Date32, ScalarValue::Date32(19_000)),
            (
                "ts",
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Second,
                    tz_id: 0,
                },
                ScalarValue::Timestamp64 {
                    ticks: 1_700_000_000,
                    unit: TimeUnit::Second,
                    tz_id: 0,
                },
            ),
            (
                "dec",
                LogicalType::Decimal {
                    precision: 10,
                    scale: 2,
                },
                ScalarValue::Decimal128 {
                    value: 12345,
                    precision: 10,
                    scale: 2,
                },
            ),
            (
                "bin",
                LogicalType::Binary,
                ScalarValue::Binary(vec![0xDE, 0xAD, 0xBE, 0xEF]),
            ),
        ];
        let emit_batch = |col: ColumnVector<'static>, name: &str| -> String {
            let ty = col.logical_type.clone();
            let mut bw = LogfmtBatchWriter::new(WriteOptions::default()).unwrap();
            let mut out = Vec::new();
            bw.begin(&[name], &[ty], &mut out).unwrap();
            bw.write_batch(&VectorBatch::dense(vec![col], 1, 0), &mut out)
                .unwrap();
            bw.finish(&mut out).unwrap();
            String::from_utf8(out).unwrap()
        };
        for (name, ty, sv) in cases {
            let flat = ColumnVector::try_from_scalars(ty.clone(), core::slice::from_ref(&sv))
                .expect("flat column");
            let constant = ColumnVector::new(ty, ColumnData::Constant { value: sv, len: 1 });
            assert_eq!(emit_batch(flat, name), emit_batch(constant, name), "{name}");
        }
    }
}
