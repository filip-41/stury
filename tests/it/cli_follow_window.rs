//! End-to-end CLI integration tests for `--every` / `--follow --every` streaming window
//! aggregates and clean `SIGTERM` (exit 143) termination.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use stury::formats::json as fjson;
use stury::model::columnar::ScalarValue;

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_stury")
}

struct TempDir(PathBuf);

impl TempDir {
    fn new(tag: &str) -> Self {
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let id = SEQ.fetch_add(1, Ordering::Relaxed);
        let dir =
            std::env::temp_dir().join(format!("stury-cli-win-{tag}-{}-{id}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        Self(dir)
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.0.join(rel)
    }

    fn write(&self, rel: &str, data: impl AsRef<[u8]>) -> PathBuf {
        let p = self.path(rel);
        fs::write(&p, data).expect("write temp file");
        p
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn parse_json_line(line: &str) -> ScalarValue {
    let tape = fjson::build(line.as_bytes()).expect("valid JSON line");
    tape.to_scalar(0)
}

#[test]
fn every_piped_stdin_eof_flush_and_meta() {
    // Trailing record deliberately lacks newline to verify EOF flush.
    let mut child = Command::new(bin())
        .args(["--every", "10s", "{sum: (map(.v) | add), n: length}"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn stury");
    child
        .stdin
        .take()
        .unwrap()
        .write_all(b"{\"v\":2}\n{\"v\":3}\n{\"v\":5}")
        .unwrap();
    let out = child.wait_with_output().unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    let lines: Vec<&str> = stdout.lines().collect();
    assert_eq!(lines.len(), 1, "stdout: {stdout}");
    let val = parse_json_line(lines[0]);
    let ScalarValue::Struct(fields) = val else {
        panic!("expected object, got {val:?}");
    };
    let get = |k: &str| {
        fields
            .iter()
            .find(|(fk, _)| fk.as_ref() == k)
            .map(|(_, v)| v.clone())
    };
    assert_eq!(get("sum"), Some(ScalarValue::Int64(10)));
    assert_eq!(get("n"), Some(ScalarValue::Int64(3)));
    assert_eq!(get("_window_count"), Some(ScalarValue::Int64(3)));
    assert!(matches!(get("_window_start"), Some(ScalarValue::Utf8(_))));
    assert!(matches!(get("_window_end"), Some(ScalarValue::Utf8(_))));
}

#[test]
fn every_no_window_meta_and_follow_max_events_without_follow() {
    let mut child = Command::new(bin())
        .args([
            "--every",
            "10s",
            "--no-window-meta",
            "--follow-max-events",
            "1",
            "length",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(b"{\"a\":1}\n{\"a\":2}\n")
        .unwrap();
    let out = child.wait_with_output().unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(String::from_utf8(out.stdout).unwrap().trim(), "2");
}

#[test]
fn every_validation_rejects_bad_combos_and_durations() {
    let cases: &[&[&str]] = &[
        &["--every", "0s", "."],
        &["--every", "-5s", "."],
        &["--every", "500us", "."],
        &["--every", "5", "."],
        &["--every", "5s", "--null-input", "."],
        &["--every", "5s", "--diff", "."],
        &["--every", "5s", "--slurp", "."],
        &["--every", "5s", "--stream", "."],
        &["--every", "5s", "--in-place", "."],
        &["--every", "5s", "--check", "."],
        &["--every", "5s", "--to", "parquet", "."],
        &["--every", "5s", "--window", "4s", "."],
        &["--every", "5s", "--window", "12s", "."],
        &["--every", "1s", "--window", "361s", "."],
        &["--window", "10s", "."],
        &["--emit-empty", "."],
        &["--no-window-meta", "."],
    ];
    for args in cases {
        let out = Command::new(bin()).args(*args).output().unwrap();
        assert_eq!(
            out.status.code(),
            Some(2),
            "expected exit 2 for {args:?}, got {:?} stderr={}",
            out.status.code(),
            String::from_utf8_lossy(&out.stderr)
        );
    }
}

#[test]
fn every_unicode_microsecond_duration_accepted() {
    let mut child = Command::new(bin())
        .args(["--every", "5000\u{00B5}s", "--no-window-meta", "length"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(b"1\n").unwrap();
    let out = child.wait_with_output().unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(String::from_utf8(out.stdout).unwrap().trim(), "1");
}

#[test]
fn every_follow_partial_line_and_emit_empty_and_csv_dynamic_col() {
    let dir = TempDir::new("follow-win");
    let log = dir.write("events.ndjson", b"");

    // 1. Partial line preserved across idle tick, then flushed on completion.
    let child = Command::new(bin())
        .args([
            "--follow",
            "--from-start",
            "--follow-poll-ms",
            "10",
            "--every",
            "40ms",
            "--follow-max-events",
            "1",
            "--no-window-meta",
            "{sum: (map(.v) | add)}",
            log.to_str().unwrap(),
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();

    // Write half a JSON line; wait past one tick; then complete it.
    {
        let mut f = OpenOptions::new().append(true).open(&log).unwrap();
        f.write_all(b"{\"v\":").unwrap();
        f.flush().unwrap();
    }
    std::thread::sleep(Duration::from_millis(80));
    {
        let mut f = OpenOptions::new().append(true).open(&log).unwrap();
        f.write_all(b"7}\n").unwrap();
        f.flush().unwrap();
    }
    let out = child.wait_with_output().unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    assert_eq!(stdout.trim(), "{\"sum\":7}");

    // 2. --emit-empty emits idle window even with zero records.
    let empty_log = dir.write("empty.ndjson", b"");
    let out = Command::new(bin())
        .args([
            "--follow",
            "--from-start",
            "--follow-poll-ms",
            "10",
            "--every",
            "30ms",
            "--emit-empty",
            "--follow-max-events",
            "2",
            "--no-window-meta",
            "length",
            empty_log.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let lines: Vec<&str> = std::str::from_utf8(&out.stdout).unwrap().lines().collect();
    assert_eq!(lines, vec!["0", "0"]);

    // 3. CSV dynamic column drift after header lock returns EXIT_RUNTIME (5).
    let csv_log = dir.write("drift.ndjson", b"{\"a\":1}\n");
    let child = Command::new(bin())
        .args([
            "--follow",
            "--from-start",
            "--follow-poll-ms",
            "10",
            "--every",
            "40ms",
            "--to",
            "csv",
            "--no-window-meta",
            ".[]",
            csv_log.to_str().unwrap(),
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    std::thread::sleep(Duration::from_millis(90));
    {
        let mut f = OpenOptions::new().append(true).open(&csv_log).unwrap();
        f.write_all(b"{\"a\":2,\"b\":3}\n").unwrap();
        f.flush().unwrap();
    }
    let out = child.wait_with_output().unwrap();
    assert_eq!(
        out.status.code(),
        Some(5),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[cfg(unix)]
#[test]
fn sigterm_flushes_follow_window_and_exits_143() {
    use std::io::{BufRead, BufReader};

    let dir = TempDir::new("sigterm");
    let log = dir.write("events.ndjson", b"");
    let mut child = Command::new(bin())
        .args([
            "--follow",
            "--from-start",
            "--follow-poll-ms",
            "5",
            "--every",
            "600ms",
            "--emit-empty",
            "--no-window-meta",
            "length",
            log.to_str().unwrap(),
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    // Wait until the first empty tick prints `0` so we know signal handlers are installed.
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let mut first_line = String::new();
    stdout.read_line(&mut first_line).unwrap();
    assert_eq!(first_line.trim(), "0");

    // Append a record into the active window, let follow read it, then send SIGTERM.
    {
        let mut f = OpenOptions::new().append(true).open(&log).unwrap();
        f.write_all(b"{\"v\":9}\n").unwrap();
        f.flush().unwrap();
    }
    std::thread::sleep(Duration::from_millis(80));
    let pid = child.id().to_string();
    let kill_status = Command::new("kill")
        .args(["-TERM", &pid])
        .status()
        .expect("send SIGTERM");
    assert!(kill_status.success());

    let mut rest = String::new();
    std::io::Read::read_to_string(&mut stdout, &mut rest).unwrap();
    let status = child.wait().unwrap();
    assert_eq!(status.code(), Some(143));
    assert_eq!(rest.trim(), "1");
}

#[cfg(unix)]
#[test]
fn repl_exits_143_on_sigterm() {
    use std::io::{BufRead, BufReader};

    let mut child = Command::new(bin())
        .arg("repl")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    // Wait for REPL to evaluate one expression so we know signal handlers are installed.
    let mut stdin = child.stdin.take().unwrap();
    writeln!(stdin, "1").unwrap();
    stdin.flush().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let mut line = String::new();
    stdout.read_line(&mut line).unwrap();
    assert_eq!(line.trim(), "1");

    let pid = child.id().to_string();
    let kill_status = Command::new("kill")
        .args(["-TERM", &pid])
        .status()
        .expect("send SIGTERM");
    assert!(kill_status.success());
    let status = child.wait().unwrap();
    assert_eq!(status.code(), Some(143));
}
