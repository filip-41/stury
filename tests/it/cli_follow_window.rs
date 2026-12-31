//! End-to-end CLI integration tests for `--every` / `--follow --every` streaming window
//! aggregates and clean `SIGTERM` (exit 143) termination.

use std::fs::OpenOptions;
use std::io::Write;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use stury::model::columnar::ScalarValue;

use crate::common::cli::{
    cli_exit_cases, cli_ok, code_of, json_field, parse_json_scalar, stderr_str, stdout_str,
    stury_bin as bin,
};
use crate::common::mocks::TempDir;

fn spawn_follow(args: &[&str]) -> Child {
    Command::new(bin())
        .args(args)
        .env_remove("STURY_CONFIG")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap_or_else(|e| panic!("spawn stury {args:?}: {e}"))
}

#[test]
fn every_piped_stdin_eof_flush_and_meta() {
    // Trailing record deliberately lacks newline to verify EOF flush.
    let stdout = cli_ok(
        &["--every", "10s", "{sum: (map(.v) | add), n: length}"],
        Some(b"{\"v\":2}\n{\"v\":3}\n{\"v\":5}"),
    );
    let lines: Vec<&str> = stdout.lines().collect();
    assert_eq!(lines.len(), 1, "stdout: {stdout}");
    let val = parse_json_scalar(lines[0]);
    assert_eq!(json_field(&val, "sum"), &ScalarValue::Int64(10));
    assert_eq!(json_field(&val, "n"), &ScalarValue::Int64(3));
    assert_eq!(json_field(&val, "_window_count"), &ScalarValue::Int64(3));
    assert!(matches!(
        json_field(&val, "_window_start"),
        ScalarValue::Utf8(_)
    ));
    assert!(matches!(
        json_field(&val, "_window_end"),
        ScalarValue::Utf8(_)
    ));
}

#[test]
fn every_no_window_meta_and_follow_max_events_without_follow() {
    let stdout = cli_ok(
        &[
            "--every",
            "10s",
            "--no-window-meta",
            "--follow-max-events",
            "1",
            "length",
        ],
        Some(b"{\"a\":1}\n{\"a\":2}\n"),
    );
    assert_eq!(stdout.trim(), "2");
}

#[test]
fn every_validation_rejects_bad_combos_and_durations() {
    cli_exit_cases(&[
        (&["--every", "0s", "."], None, 2),
        (&["--every", "-5s", "."], None, 2),
        (&["--every", "500us", "."], None, 2),
        (&["--every", "5", "."], None, 2),
        (&["--every", "5s", "--null-input", "."], None, 2),
        (&["--every", "5s", "--diff", "."], None, 2),
        (&["--every", "5s", "--slurp", "."], None, 2),
        (&["--every", "5s", "--stream", "."], None, 2),
        (&["--every", "5s", "--in-place", "."], None, 2),
        (&["--every", "5s", "--check", "."], None, 2),
        (&["--every", "5s", "--to", "parquet", "."], None, 2),
        (&["--every", "5s", "--window", "4s", "."], None, 2),
        (&["--every", "5s", "--window", "12s", "."], None, 2),
        (&["--every", "1s", "--window", "361s", "."], None, 2),
        (&["--window", "10s", "."], None, 2),
        (&["--emit-empty", "."], None, 2),
        (&["--no-window-meta", "."], None, 2),
    ]);
}

#[test]
fn every_unicode_microsecond_duration_accepted() {
    let stdout = cli_ok(
        &["--every", "5000\u{00B5}s", "--no-window-meta", "length"],
        Some(b"1\n"),
    );
    assert_eq!(stdout.trim(), "1");
}

#[test]
fn every_follow_partial_line_and_emit_empty_and_csv_dynamic_col() {
    let dir = TempDir::new("follow-win");
    let log = dir.write("events.ndjson", b"");

    // 1. Partial line preserved across idle tick, then flushed on completion.
    let child = spawn_follow(&[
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
    ]);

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
    assert_eq!(code_of(&out), 0, "stderr: {}", stderr_str(&out));
    assert_eq!(stdout_str(&out).trim(), "{\"sum\":7}");

    // 2. --emit-empty emits idle window even with zero records.
    let empty_log = dir.write("empty.ndjson", b"");
    let stdout = cli_ok(
        &[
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
        ],
        None,
    );
    let lines: Vec<&str> = stdout.lines().collect();
    assert_eq!(lines, vec!["0", "0"]);

    // 3. CSV dynamic column drift after header lock returns EXIT_RUNTIME (5).
    let csv_log = dir.write("drift.ndjson", b"{\"a\":1}\n");
    let child = spawn_follow(&[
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
    ]);
    std::thread::sleep(Duration::from_millis(90));
    {
        let mut f = OpenOptions::new().append(true).open(&csv_log).unwrap();
        f.write_all(b"{\"a\":2,\"b\":3}\n").unwrap();
        f.flush().unwrap();
    }
    let out = child.wait_with_output().unwrap();
    assert_eq!(code_of(&out), 5, "stderr: {}", stderr_str(&out));
}

#[cfg(unix)]
#[test]
fn sigterm_flushes_follow_window_and_exits_143() {
    use std::io::{BufRead, BufReader};

    let dir = TempDir::new("sigterm");
    let log = dir.write("events.ndjson", b"");
    let mut child = spawn_follow(&[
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
    ]);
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
