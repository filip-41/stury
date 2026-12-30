//! Streaming `logfmt` (Brandur/Heroku) and Apache/Nginx Common & Combined access log (CLF/ELF)
//! parser, zero-DOM [`crate::model::DemandSink`] driver, [`crate::model::TreeTape`]
//! reader, and streaming tree/batch writer (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

pub(crate) mod clf;
pub(crate) mod parse;
#[cfg(feature = "__columnar")]
pub(crate) mod table;
pub(crate) mod write;

pub use clf::{ClfRecord, is_clf_line, parse_clf_line};
pub use parse::{
    LogfmtPair, LogfmtSummary, LogfmtValue, for_each_logfmt_tape, inspect_logfmt,
    parse_logfmt_record_pairs, parse_logfmt_tape, stream_logfmt_zero_dom, validate_logfmt,
    validate_logfmt_with_options,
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
    use crate::model::{DemandSink, NodeKind, NodeRole, SinkAction, TreeTape, node_flags};

    fn tape_to_json(tape: &TreeTape<'_>) -> String {
        fn write_node(tape: &TreeTape<'_>, idx: usize, out: &mut String) {
            let n = tape.nodes()[idx];
            match n.kind() {
                Some(NodeKind::Null) => out.push_str("null"),
                Some(NodeKind::True) => out.push_str("true"),
                Some(NodeKind::False) => out.push_str("false"),
                Some(NodeKind::Number) => {
                    if let Some(raw) = tape.raw_bytes(n) {
                        out.push_str(core::str::from_utf8(raw).unwrap());
                    }
                }
                Some(NodeKind::String) => {
                    out.push('"');
                    let mut buf = Vec::new();
                    let s = if n.flags() & crate::model::node_flags::NEEDS_DECODE != 0 {
                        tape.decode_string(n, &mut buf).unwrap().unwrap();
                        core::str::from_utf8(&buf).unwrap()
                    } else {
                        core::str::from_utf8(tape.raw_bytes(n).unwrap()).unwrap()
                    };
                    for ch in s.chars() {
                        match ch {
                            '"' => out.push_str("\\\""),
                            '\\' => out.push_str("\\\\"),
                            '\n' => out.push_str("\\n"),
                            '\r' => out.push_str("\\r"),
                            '\t' => out.push_str("\\t"),
                            c => out.push(c),
                        }
                    }
                    out.push('"');
                }
                Some(NodeKind::Object) => {
                    out.push('{');
                    let end = tape.next_sibling(idx);
                    let mut cur = idx + 1;
                    let mut first = true;
                    while cur < end {
                        if !first {
                            out.push(',');
                        }
                        first = false;
                        write_node(tape, cur, out);
                        out.push(':');
                        write_node(tape, cur + 1, out);
                        cur = tape.next_sibling(cur + 1);
                    }
                    out.push('}');
                }
                _ => out.push_str("null"),
            }
        }
        let mut s = String::new();
        write_node(tape, 0, &mut s);
        s
    }

    #[test]
    fn parse_bare_quoted_escaped_and_typed_scalars() {
        let line = br#"ts=2026-01-02T03:04:05Z level=info msg="hello \"world\"\nline2" debug status=200 latency=12.5 ok=true err=false note=null empty="" zip=007 raw_num="42" raw_bool="true" raw_null="null" url=https://example.com?a=1&b=2"#;
        let tape = parse_logfmt_tape(line, LogfmtOptions::default()).unwrap();
        assert_eq!(
            tape_to_json(&tape),
            r#"{"ts":"2026-01-02T03:04:05Z","level":"info","msg":"hello \"world\"\nline2","debug":true,"status":200,"latency":12.5,"ok":true,"err":false,"note":null,"empty":"","zip":"007","raw_num":"42","raw_bool":"true","raw_null":"null","url":"https://example.com?a=1&b=2"}"#
        );
    }

    #[test]
    fn parse_unicode_escapes_and_surrogates() {
        let line = br#"a="\u0041\u00e9" emoji="\uD83D\uDE00""#;
        let tape = parse_logfmt_tape(line, LogfmtOptions::default()).unwrap();
        assert_eq!(
            tape_to_json(&tape),
            "{\"a\":\"A\u{e9}\",\"emoji\":\"\u{1f600}\"}"
        );
    }

    #[test]
    fn parse_string_only_mode_preserves_unquoted_scalars() {
        let opts = LogfmtOptions {
            typed_scalars: false,
            ..Default::default()
        };
        let line = b"status=200 ok=true note=null debug";
        let tape = parse_logfmt_tape(line, opts).unwrap();
        assert_eq!(
            tape_to_json(&tape),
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
        let src = b"#foo=bar";
        let tape = parse_logfmt_tape(src, opts).unwrap();
        assert_eq!(tape_to_json(&tape), r##"{"#foo":"bar"}"##);
    }

    #[test]
    fn parse_duplicate_policies() {
        let src = b"a=1 b=2 a=3";
        let last = parse_logfmt_tape(
            src,
            LogfmtOptions {
                duplicates: Duplicates::Last,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(tape_to_json(&last), r#"{"a":3,"b":2}"#);

        let first = parse_logfmt_tape(
            src,
            LogfmtOptions {
                duplicates: Duplicates::First,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(tape_to_json(&first), r#"{"a":1,"b":2}"#);

        let all = parse_logfmt_tape(
            src,
            LogfmtOptions {
                duplicates: Duplicates::All,
                ..Default::default()
            },
        )
        .unwrap();
        // TreeTape retains all 3 key/value pairs (1 Object + 6 scalar nodes) under Duplicates::All.
        assert_eq!(all.nodes().len(), 7);
        assert_eq!(all.raw_bytes(all.nodes()[2]), Some(b"1".as_slice()));
        assert_eq!(all.raw_bytes(all.nodes()[6]), Some(b"3".as_slice()));

        let refuse = parse_logfmt_tape(
            src,
            LogfmtOptions {
                duplicates: Duplicates::Refuse,
                ..Default::default()
            },
        );
        assert!(refuse.is_err());
        assert_eq!(refuse.unwrap_err().offset, Some(8));
    }

    #[test]
    fn parse_malformed_inputs_return_byte_offsets() {
        let cases: &[(&[u8], u64)] = &[
            (br#"msg="unterminated"#, 4),
            (br#"msg="\q""#, 6),
            (br#"msg="a"garbage"#, 7),
            (b"=empty_key", 0),
            (b"a=foo\"bar", 5),
            (b"a=\xff", 2),
            (b"a=\"\n\"", 2),
            (b"a=1\nb=2\n", 4),
        ];
        for &(input, expected_off) in cases {
            let err = parse_logfmt_tape(input, LogfmtOptions::default()).unwrap_err();
            assert_eq!(
                err.offset,
                Some(expected_off),
                "unexpected offset for {:?}: {:?}",
                core::str::from_utf8(input),
                err
            );
        }
    }

    #[test]
    fn parse_enforces_max_depth_and_max_nodes() {
        let err_depth = parse_logfmt_tape(
            b"a=1",
            LogfmtOptions {
                max_depth: 0,
                ..Default::default()
            },
        );
        assert!(err_depth.is_err());

        let err_nodes = parse_logfmt_tape(
            b"a=1 b=2 c=3",
            LogfmtOptions {
                max_nodes: 5,
                ..Default::default()
            },
        );
        assert!(err_nodes.is_err());
    }

    #[test]
    fn clf_common_and_combined_logs() {
        let common = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /apache_pb.gif HTTP/1.0" 200 2326"#;
        assert!(is_clf_line(common));
        let tape = parse_logfmt_tape(common, LogfmtOptions::default()).unwrap();
        assert_eq!(
            tape_to_json(&tape),
            r#"{"host":"127.0.0.1","ident":null,"user":"frank","time":"10/Oct/2000:13:55:36 -0700","method":"GET","path":"/apache_pb.gif","protocol":"HTTP/1.0","status":200,"bytes":2326}"#
        );

        let combined = br#"192.168.1.10 - - [10/Oct/2000:13:55:36 -0700] "POST /api/items?a=1 HTTP/1.1" 201 - "https://example.com/" "curl/8.0 \"test\"""#;
        assert!(is_clf_line(combined));
        let tape2 = parse_logfmt_tape(combined, LogfmtOptions::default()).unwrap();
        assert_eq!(
            tape_to_json(&tape2),
            r#"{"host":"192.168.1.10","ident":null,"user":null,"time":"10/Oct/2000:13:55:36 -0700","method":"POST","path":"/api/items?a=1","protocol":"HTTP/1.1","status":201,"bytes":null,"referer":"https://example.com/","user_agent":"curl/8.0 \"test\""}"#
        );

        // Non-CLF lines must not match.
        assert!(!is_clf_line(b"level=info msg=ok"));
        assert!(!is_clf_line(b"a,b,c"));
        assert!(!is_clf_line(b"[section]"));
        assert!(!is_clf_line(b"{\"a\":1}"));
    }

    #[test]
    fn demand_sink_actions_and_finish_regs() {
        struct ActionSink<'a> {
            src: &'a [u8],
            finished: usize,
            keys: Vec<String>,
            closes: usize,
            action_on_key: Option<(&'static str, SinkAction)>,
            stop_after_closes: usize,
        }
        impl DemandSink for ActionSink<'_> {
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
                _kind: NodeKind,
                role: NodeRole,
                _flags: u16,
            ) -> (usize, SinkAction) {
                if role == NodeRole::Key {
                    let s = &self.src[lo as usize..lo as usize + len as usize];
                    let k = core::str::from_utf8(s).unwrap();
                    self.keys.push(String::from(k));
                    if let Some((target, act)) = self.action_on_key
                        && k == target
                    {
                        return (regs + 1, act);
                    }
                }
                (regs + 1, SinkAction::Continue)
            }
            fn on_scalar_bytes(
                &mut self,
                regs: usize,
                bytes: &[u8],
                _kind: NodeKind,
                role: NodeRole,
                _flags: u16,
            ) -> (usize, SinkAction) {
                if role == NodeRole::Key {
                    let k = core::str::from_utf8(bytes).unwrap();
                    self.keys.push(String::from(k));
                    if let Some((target, act)) = self.action_on_key
                        && k == target
                    {
                        return (regs + 1, act);
                    }
                }
                (regs + 1, SinkAction::Continue)
            }
            fn on_open(
                &mut self,
                regs: usize,
                _lo: u64,
                _kind: NodeKind,
                _role: NodeRole,
            ) -> (usize, SinkAction) {
                (regs + 1, SinkAction::Continue)
            }
            fn on_close(
                &mut self,
                regs: usize,
                _close_offset: u64,
                _kind: NodeKind,
            ) -> (usize, SinkAction) {
                self.closes += 1;
                let act = if self.stop_after_closes > 0 && self.closes >= self.stop_after_closes {
                    SinkAction::Stop
                } else {
                    SinkAction::Continue
                };
                (regs + 1, act)
            }
        }

        // Stop after first line.
        let src = b"a=1 b=2\nc=3 d=4\n";
        let mut s1 = ActionSink {
            src,
            finished: 0,
            keys: Vec::new(),
            closes: 0,
            action_on_key: None,
            stop_after_closes: 1,
        };
        let consumed = stream_logfmt_zero_dom(src, LogfmtOptions::default(), &mut s1).unwrap();
        assert_eq!(consumed, 7);
        assert_eq!(s1.closes, 1);
        assert!(s1.finished > 0);

        // Abort still invokes finish_regs.
        let abort_src = b"a=\"x\\n\"";
        let mut s2 = ActionSink {
            src: abort_src,
            finished: 0,
            keys: Vec::new(),
            closes: 0,
            action_on_key: Some(("a", SinkAction::Abort)),
            stop_after_closes: 0,
        };
        let err = stream_logfmt_zero_dom(abort_src, LogfmtOptions::default(), &mut s2);
        assert!(err.is_err());
        assert!(s2.finished > 0);
        // Unused import guard for node_flags.
        let _ = node_flags::PURE_ASCII;
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn writer_roundtrip_sort_keys_and_nested_flattening() {
        use crate::model::columnar::ScalarValue;
        let rec = ScalarValue::Struct(vec![
            (String::from("z").into(), ScalarValue::Int64(1)),
            (
                String::from("a").into(),
                ScalarValue::Utf8(String::from("hello world")),
            ),
            (
                String::from("b").into(),
                ScalarValue::Struct(vec![
                    (String::from("c").into(), ScalarValue::Int64(2)),
                    (
                        String::from("d").into(),
                        ScalarValue::Utf8(String::from("x=y")),
                    ),
                ]),
            ),
            (
                String::from("arr").into(),
                ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]),
            ),
            (String::from("flag").into(), ScalarValue::Bool(true)),
            (String::from("n").into(), ScalarValue::Null),
            (
                String::from("empty").into(),
                ScalarValue::Utf8(String::new()),
            ),
        ]);
        let mut out = Vec::new();
        let mut w = LogfmtWriter::new(WriteOptions {
            sort_keys: true,
            ..Default::default()
        })
        .unwrap();
        w.write_scalar(&rec, &mut out).unwrap();
        w.finish(&mut out).unwrap();
        let text = String::from_utf8(out.clone()).unwrap();
        assert_eq!(
            text,
            "a=\"hello world\" arr=[1,2] b.c=2 b.d=\"x=y\" empty=\"\" flag=true n=null z=1\n"
        );

        let reparsed = parse_logfmt_tape(&out, LogfmtOptions::default()).unwrap();
        assert_eq!(
            tape_to_json(&reparsed),
            r#"{"a":"hello world","arr":"[1,2]","b.c":2,"b.d":"x=y","empty":"","flag":true,"n":null,"z":1}"#
        );

        let mut out2 = Vec::new();
        w.write_tree(&reparsed, None, &mut out2).unwrap();
        w.finish(&mut out2).unwrap();
        assert_eq!(
            String::from_utf8(out2).unwrap(),
            "a=\"hello world\" arr=[1,2] b.c=2 b.d=\"x=y\" empty=\"\" flag=true n=null z=1\n"
        );
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn batch_writer_emits_logfmt_rows() {
        use crate::model::columnar::{ColumnData, ColumnVector, LogicalType, VectorBatch};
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
                crate::model::columnar::ScalarValue::Utf8(String::from("ok")),
                crate::model::columnar::ScalarValue::Utf8(String::from("not found")),
            ],
        )
        .unwrap();
        let batch = VectorBatch {
            columns: vec![c0, c1],
            sel: None,
            raw_len: 2,
            batch_seq: 0,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        };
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
        let rec = ScalarValue::Struct(vec![
            (
                String::from("num_s").into(),
                ScalarValue::Utf8(String::from("42")),
            ),
            (
                String::from("bool_t").into(),
                ScalarValue::Utf8(String::from("true")),
            ),
            (
                String::from("bool_f").into(),
                ScalarValue::Utf8(String::from("false")),
            ),
            (
                String::from("null_s").into(),
                ScalarValue::Utf8(String::from("null")),
            ),
            (String::from("nan").into(), ScalarValue::Float64(f64::NAN)),
            (
                String::from("pos_inf").into(),
                ScalarValue::Float64(f64::INFINITY),
            ),
            (
                String::from("neg_inf").into(),
                ScalarValue::Float64(f64::NEG_INFINITY),
            ),
        ]);
        let mut out = Vec::new();
        // Also exercises the direct-to-buf (!sort_keys) fast path.
        let mut w = LogfmtWriter::new(WriteOptions::default()).unwrap();
        w.write_scalar(&rec, &mut out).unwrap();
        w.finish(&mut out).unwrap();
        assert_eq!(
            core::str::from_utf8(&out).unwrap(),
            "num_s=\"42\" bool_t=\"true\" bool_f=\"false\" null_s=\"null\" nan=\"NaN\" pos_inf=\"inf\" neg_inf=\"-inf\"\n"
        );
        let reparsed = parse_logfmt_tape(&out, LogfmtOptions::default()).unwrap();
        assert_eq!(
            tape_to_json(&reparsed),
            r#"{"num_s":"42","bool_t":"true","bool_f":"false","null_s":"null","nan":"NaN","pos_inf":"inf","neg_inf":"-inf"}"#
        );
    }

    #[test]
    fn demand_sink_abort_stops_before_later_malformed_token() {
        struct EarlyAbortSink {
            finished: bool,
        }
        impl DemandSink for EarlyAbortSink {
            type Regs = ();
            fn init_regs(&mut self) {}
            fn finish_regs(&mut self, (): ()) {
                self.finished = true;
            }
            fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
                ((), SinkAction::Continue)
            }
            fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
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
                if role == NodeRole::Key {
                    ((), SinkAction::Abort)
                } else {
                    ((), SinkAction::Continue)
                }
            }
        }
        let mut sink = EarlyAbortSink { finished: false };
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
        assert!(sink.finished);
    }

    #[test]
    fn clf_explicit_mode_validation_and_record_pairs_offsets() {
        // Explicit CLF mode rejects invalid timestamp.
        let bad_ts = br#"127.0.0.1 - - [not-a-timestamp] "GET / HTTP/1.1" 200 10"#;
        assert!(
            parse_logfmt_tape(
                bad_ts,
                LogfmtOptions {
                    mode: LogfmtMode::Clf,
                    ..Default::default()
                },
            )
            .is_err()
        );
        // Truncated 8-field Combined line returns UnexpectedEof.
        let trunc =
            br#"127.0.0.1 - - [10/Oct/2000:13:55:36 -0700] "GET / HTTP/1.1" 200 10 "https://a""#;
        let err = parse_clf_line(trunc).unwrap_err();
        assert_eq!(err.kind, crate::model::ParseErrorKind::UnexpectedEof);
        // Overflowing status returns InvalidNumber instead of silently turning into None.
        let ovf = br#"127.0.0.1 - - [10/Oct/2000:13:55:36 -0700] "GET / HTTP/1.1" 99999999999999999999999 10"#;
        assert_eq!(
            parse_clf_line(ovf).unwrap_err().kind,
            crate::model::ParseErrorKind::InvalidNumber
        );
        // Raw DEL inside quoted field is rejected.
        let del = b"127.0.0.1 - - [10/Oct/2000:13:55:36 -0700] \"GET /\x7f HTTP/1.1\" 200 10";
        assert_eq!(
            parse_clf_line(del).unwrap_err().kind,
            crate::model::ParseErrorKind::InvalidControlChar
        );
        // parse_logfmt_record_pairs honors BOM, max_depth == 0, and base_off error offsets.
        let ok_bom = b"\xEF\xBB\xBFa=1 b=2";
        let pairs = parse_logfmt_record_pairs(ok_bom, 100, LogfmtOptions::default()).unwrap();
        assert_eq!(pairs.len(), 2);
        let depth_err = parse_logfmt_record_pairs(
            b"a=1",
            50,
            LogfmtOptions {
                max_depth: 0,
                ..Default::default()
            },
        )
        .unwrap_err();
        assert_eq!(depth_err.offset, Some(50));
        let off_err =
            parse_logfmt_record_pairs(b"a=\"\xff\"", 200, LogfmtOptions::default()).unwrap_err();
        assert_eq!(off_err.offset, Some(203));
    }

    #[test]
    fn stop_offsets_skip_refuse_clf_max_nodes_and_empty_struct_write() {
        // 1. Stop on on_scalar(Value) returns exact value end offset (not line end).
        struct StopOnFirstVal;
        impl DemandSink for StopOnFirstVal {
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
                _: u64,
                _: u32,
                _: NodeKind,
                role: NodeRole,
                _: u16,
            ) -> ((), SinkAction) {
                (
                    (),
                    if role == NodeRole::Value {
                        SinkAction::Stop
                    } else {
                        SinkAction::Continue
                    },
                )
            }
        }
        let consumed = stream_logfmt_zero_dom(
            b"a=12 b=34\n",
            LogfmtOptions::default(),
            &mut StopOnFirstVal,
        )
        .unwrap();
        assert_eq!(consumed, 4);

        // 2. SkipSubtree on on_open still enforces DuplicateKey under Duplicates::Refuse, and
        //    max_nodes on CLF.
        struct SkipOpen;
        impl DemandSink for SkipOpen {
            type Regs = ();
            fn init_regs(&mut self) {}
            fn finish_regs(&mut self, (): ()) {}
            fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
                ((), SinkAction::SkipSubtree)
            }
            fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
                ((), SinkAction::Continue)
            }
            fn on_scalar(
                &mut self,
                (): (),
                _: u64,
                _: u32,
                _: NodeKind,
                _: NodeRole,
                _: u16,
            ) -> ((), SinkAction) {
                ((), SinkAction::Continue)
            }
        }
        let dup_err = stream_logfmt_zero_dom(
            b"a=1 a=2",
            LogfmtOptions {
                duplicates: Duplicates::Refuse,
                ..Default::default()
            },
            &mut SkipOpen,
        )
        .unwrap_err();
        assert_eq!(dup_err.kind, crate::model::ParseErrorKind::DuplicateKey);

        let clf = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#;
        let clf_lim = stream_logfmt_zero_dom(
            clf,
            LogfmtOptions {
                max_nodes: 5,
                ..Default::default()
            },
            &mut SkipOpen,
        )
        .unwrap_err();
        assert_eq!(
            clf_lim.kind,
            crate::model::ParseErrorKind::NodeLimitExceeded
        );

        #[cfg(feature = "__columnar")]
        {
            // 3. Empty ScalarValue::Struct emits `\n` (matching write_tree).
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
        let cases: Vec<(&str, LogicalType, ScalarValue)> = vec![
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
            let batch = VectorBatch {
                columns: vec![col],
                sel: None,
                raw_len: 1,
                batch_seq: 0,
                batch_sub_seq: 0,
                outlier_mask: None,
                outlier_rows: None,
            };
            bw.write_batch(&batch, &mut out).unwrap();
            bw.finish(&mut out).unwrap();
            String::from_utf8(out).unwrap()
        };
        for (name, ty, sv) in cases {
            let flat = ColumnVector::try_from_scalars(ty.clone(), core::slice::from_ref(&sv))
                .expect("flat column");
            let constant = ColumnVector::new(ty, ColumnData::Constant { value: sv, len: 1 });
            assert_eq!(
                emit_batch(flat, name),
                emit_batch(constant, name),
                "encoding mismatch for {name}"
            );
        }
    }
}
