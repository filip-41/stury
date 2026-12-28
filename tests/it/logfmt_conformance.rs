//! Integration & CLI conformance tests for `FormatId::Logfmt` and Apache/Nginx CLF/Combined logs.

use stury::formats::logfmt::{
    LogfmtMode, LogfmtOptions, is_clf_line, parse_clf_line, parse_logfmt_tape,
    stream_logfmt_zero_dom, stream_logfmt_zero_dom_with_bom, validate_logfmt_with_bom,
};
use stury::model::format::Duplicates;
use stury::model::{DemandSink, NodeKind, NodeRole, ParseErrorKind, SinkAction};

#[test]
fn sink_action_key_before_value_and_skip_subtree_dedup_max_nodes() {
    struct KeyAbortOnMalformed;
    impl DemandSink for KeyAbortOnMalformed {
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
            if role == NodeRole::Key {
                ((), SinkAction::Abort)
            } else {
                ((), SinkAction::Continue)
            }
        }
    }
    // `on_scalar(Key)` MUST fire before scanning/validating the malformed value `"unterminated`.
    let err = stream_logfmt_zero_dom(
        br#"a="unterminated"#,
        LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        },
        &mut KeyAbortOnMalformed,
    )
    .unwrap_err();
    assert_eq!(err.kind, ParseErrorKind::SinkAborted);

    // SkipSubtree on on_open MUST deduplicate `max_nodes` under Duplicates::First and ::Last.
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
    for dup in [Duplicates::First, Duplicates::Last] {
        // Surviving nodes: 1 Object + 2 unique keys (a, b) * 2 = 5.
        let ok = stream_logfmt_zero_dom(
            b"a=1 b=2 a=3 b=4",
            LogfmtOptions {
                duplicates: dup,
                max_nodes: 5,
                ..Default::default()
            },
            &mut SkipOpen,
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
        &mut SkipOpen,
    );
    assert_eq!(err_all.unwrap_err().kind, ParseErrorKind::NodeLimitExceeded);
}

#[test]
fn clf_requires_horizontal_whitespace_separators() {
    let glued = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700]"GET /a HTTP/1.1" 200 100"#;
    assert!(!is_clf_line(glued));
    assert!(parse_clf_line(glued).is_err());

    let glued_ref_ua =
        br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100 "https://a""ua""#;
    assert!(!is_clf_line(glued_ref_ua));
    assert!(parse_clf_line(glued_ref_ua).is_err());

    let ok = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100 "https://a" "ua""#;
    assert!(is_clf_line(ok));
    let rec = parse_clf_line(ok).unwrap();
    assert_eq!(rec.method.as_deref(), Some("GET"));
    assert_eq!(rec.status, Some(200));
    assert_eq!(rec.user_agent, Some(Some(String::from("ua"))));
}

#[test]
fn strip_bom_only_at_offset_zero() {
    let bom_line = b"\xEF\xBB\xBFa=1 b=2\n";
    assert!(validate_logfmt_with_bom(bom_line, LogfmtOptions::default(), true).is_ok());

    // When `strip_bom = false` (chunk 1+), the BOM bytes are kept as part of the key.
    let mut keys = Vec::new();
    struct KeyGrab<'a> {
        src: &'a [u8],
        keys: &'a mut Vec<Vec<u8>>,
    }
    impl DemandSink for KeyGrab<'_> {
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
            if role == NodeRole::Key {
                let s = lo as usize;
                self.keys.push(self.src[s..s + len as usize].to_vec());
            }
            ((), SinkAction::Continue)
        }
    }
    let mut grab = KeyGrab {
        src: bom_line,
        keys: &mut keys,
    };
    stream_logfmt_zero_dom_with_bom(bom_line, LogfmtOptions::default(), false, &mut grab).unwrap();
    assert_eq!(keys[0], b"\xEF\xBB\xBFa");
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
    use std::process::Command;
    let bin = env!("CARGO_BIN_EXE_stury");
    let dir = std::env::temp_dir().join(format!("stury_logfmt_e2e_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    // Heterogeneous >64-line log: new key `extra` appears at row 70 and `val` drifts from int to string.
    let mut log_buf = String::new();
    for i in 0..70 {
        log_buf.push_str(&format!("id={i} val={i} level=info\n"));
    }
    log_buf.push_str("id=70 val=oops level=warn extra=hello\n");
    let log_path = dir.join("het.log");
    std::fs::write(&log_path, &log_buf).unwrap();

    // jq MUST keep `extra` and drifted `val` on row 70 (since Logfmt is excluded from `is_table`).
    let out = Command::new(bin)
        .args([
            "--from",
            "logfmt",
            "select(.id == 70) | {val, extra}",
            log_path.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8(out.stdout).unwrap();
    assert!(s.contains("\"oops\"") && s.contains("\"hello\""), "{s}");

    // validate
    let v = Command::new(bin)
        .args(["validate", "--from", "logfmt", log_path.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(v.status.success(), "{}", String::from_utf8_lossy(&v.stderr));

    // inspect
    let ins = Command::new(bin)
        .args(["inspect", "--from", "logfmt", log_path.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(
        ins.status.success(),
        "{}",
        String::from_utf8_lossy(&ins.stderr)
    );
    let is = String::from_utf8(ins.stdout).unwrap();
    assert!(
        is.contains("\"dialect\": \"logfmt\"") && is.contains("\"records\": 71"),
        "{is}"
    );

    // Explicit --from clf / combined-log / access-log / logfmt:clf
    let clf_path = dir.join("access.log");
    std::fs::write(
        &clf_path,
        concat!(
            "127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] \"GET /a HTTP/1.1\" 200 100\n",
            "10.0.0.2 - - [10/Oct/2000:13:55:37 -0700] \"POST /b HTTP/1.1\" 404 50 \"https://ex.com\" \"curl/8\"\n",
        ),
    )
    .unwrap();
    for flag in ["clf", "combined-log", "access-log", "logfmt:clf"] {
        let out = Command::new(bin)
            .args([
                "--from",
                flag,
                "--sql",
                "SELECT method, status FROM input WHERE status >= 400",
                clf_path.to_str().unwrap(),
            ])
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "flag={flag}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        let s = String::from_utf8(out.stdout).unwrap();
        assert!(s.contains("POST") && s.contains("404"), "flag={flag}: {s}");
    }

    // --from clf MUST reject plain logfmt lines.
    let bad = Command::new(bin)
        .args(["validate", "--from", "clf", log_path.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(
        !bad.status.success(),
        "expected --from clf to reject logfmt"
    );

    // --stream & fmt roundtrip
    let st = Command::new(bin)
        .args([
            "fmt",
            "--from",
            "logfmt",
            "--to",
            "json",
            log_path.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        st.status.success(),
        "{}",
        String::from_utf8_lossy(&st.stderr)
    );

    let ins_clf = Command::new(bin)
        .args(["inspect", "--from", "clf", clf_path.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(ins_clf.status.success());
    let ic = String::from_utf8(ins_clf.stdout).unwrap();
    assert!(
        ic.contains("\"dialect\": \"clf\"") && ic.contains("\"clf_records\": 2"),
        "{ic}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}
