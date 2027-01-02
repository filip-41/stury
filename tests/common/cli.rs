//! Shared CLI test runner & assertion helpers for `stury` binary integration suites.

#![allow(dead_code)]

use std::io::{BufRead, BufReader, Read, Write};
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Output, Stdio};

use stury::formats::json as fjson;
use stury::model::columnar::ScalarValue;

pub fn stury_bin() -> &'static str {
    env!("CARGO_BIN_EXE_stury")
}

fn run_cli_full(
    cwd: Option<&Path>,
    args: &[&str],
    stdin: Option<&[u8]>,
    envs: &[(&str, &str)],
) -> Output {
    let mut cmd = Command::new(stury_bin());
    cmd.args(args)
        .env_remove("STURY_CONFIG")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if let Some(dir) = cwd {
        cmd.current_dir(dir);
    }
    for &(k, v) in envs {
        cmd.env(k, v);
    }
    if stdin.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }
    let mut child = cmd.spawn().expect("spawn stury");
    if let Some(input) = stdin {
        let mut sin = child.stdin.take().expect("stdin pipe");
        if let Err(err) = sin.write_all(input)
            && err.kind() != std::io::ErrorKind::BrokenPipe
        {
            panic!("write stdin: {err}");
        }
    }
    child.wait_with_output().expect("wait stury")
}

pub fn run_cli_in(cwd: Option<&Path>, args: &[&str], stdin: Option<&[u8]>) -> Output {
    run_cli_full(cwd, args, stdin, &[])
}

pub fn run_cli(args: &[&str], stdin: Option<&[u8]>) -> Output {
    run_cli_in(None, args, stdin)
}

pub fn stdout_str(out: &Output) -> String {
    String::from_utf8(out.stdout.clone()).expect("utf8 stdout")
}

pub fn stderr_str(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}

pub fn code_of(out: &Output) -> i32 {
    out.status.code().unwrap_or(-1)
}

/// Runs `stury` and asserts exit code 0, returning UTF-8 stdout.
pub fn cli_ok(args: &[&str], stdin: Option<&[u8]>) -> String {
    stdout_str(&cli_ok_raw(args, stdin))
}

/// Runs `stury` in `cwd` and asserts exit code 0, returning UTF-8 stdout.
pub fn cli_ok_in(cwd: &Path, args: &[&str], stdin: Option<&[u8]>) -> String {
    stdout_str(&cli_ok_raw_in(cwd, args, stdin))
}

/// Binary-safe variant of [`cli_ok`]: asserts exit code 0 and returns raw [`Output`].
pub fn cli_ok_raw(args: &[&str], stdin: Option<&[u8]>) -> Output {
    let out = run_cli(args, stdin);
    assert_eq!(
        code_of(&out),
        0,
        "stury {args:?} failed (code={}):\nstderr: {}\nstdout: {}",
        code_of(&out),
        stderr_str(&out),
        String::from_utf8_lossy(&out.stdout)
    );
    out
}

/// Binary-safe variant of [`cli_ok_in`]: asserts exit code 0 and returns raw [`Output`].
pub fn cli_ok_raw_in(cwd: &Path, args: &[&str], stdin: Option<&[u8]>) -> Output {
    let out = run_cli_in(Some(cwd), args, stdin);
    assert_eq!(
        code_of(&out),
        0,
        "stury {args:?} in {} failed (code={}):\nstderr: {}\nstdout: {}",
        cwd.display(),
        code_of(&out),
        stderr_str(&out),
        String::from_utf8_lossy(&out.stdout)
    );
    out
}

/// Binary-safe exit-code assertion returning raw [`Output`].
pub fn cli_expect_raw(args: &[&str], stdin: Option<&[u8]>, expected: i32) -> Output {
    let out = run_cli(args, stdin);
    assert_eq!(
        code_of(&out),
        expected,
        "stury {args:?}: expected exit {expected}, got {}:\nstderr: {}\nstdout: {}",
        code_of(&out),
        stderr_str(&out),
        String::from_utf8_lossy(&out.stdout)
    );
    out
}

/// Binary-safe exit-code assertion in `cwd` returning raw [`Output`].
pub fn cli_expect_raw_in(cwd: &Path, args: &[&str], stdin: Option<&[u8]>, expected: i32) -> Output {
    let out = run_cli_in(Some(cwd), args, stdin);
    assert_eq!(
        code_of(&out),
        expected,
        "stury {args:?} in {}: expected exit {expected}, got {}:\nstderr: {}\nstdout: {}",
        cwd.display(),
        code_of(&out),
        stderr_str(&out),
        String::from_utf8_lossy(&out.stdout)
    );
    out
}

/// Asserts exit code `expected` and returns `(stdout, stderr)`.
pub fn cli_expect(args: &[&str], stdin: Option<&[u8]>, expected: i32) -> (String, String) {
    let out = cli_expect_raw(args, stdin, expected);
    (stdout_str(&out), stderr_str(&out))
}

/// Asserts exit code `expected` in `cwd` and returns `(stdout, stderr)`.
pub fn cli_expect_in(
    cwd: &Path,
    args: &[&str],
    stdin: Option<&[u8]>,
    expected: i32,
) -> (String, String) {
    let out = cli_expect_raw_in(cwd, args, stdin, expected);
    (stdout_str(&out), stderr_str(&out))
}

/// Asserts exit code `expected` and returns stderr (binary-safe on stdout).
pub fn cli_err_code(args: &[&str], stdin: Option<&[u8]>, expected: i32) -> String {
    stderr_str(&cli_expect_raw(args, stdin, expected))
}

/// Asserts exit code `expected` in `cwd` and returns stderr (binary-safe on stdout).
fn cli_err_code_in(cwd: &Path, args: &[&str], stdin: Option<&[u8]>, expected: i32) -> String {
    stderr_str(&cli_expect_raw_in(cwd, args, stdin, expected))
}

/// Asserts non-zero exit code and returns `(code, stderr)`.
pub fn cli_err(args: &[&str], stdin: Option<&[u8]>) -> (i32, String) {
    let out = run_cli(args, stdin);
    let c = code_of(&out);
    assert_ne!(
        c,
        0,
        "stury {args:?} unexpectedly succeeded:\nstdout: {}",
        String::from_utf8_lossy(&out.stdout)
    );
    (c, stderr_str(&out))
}

/// Asserts non-zero exit code in `cwd` and returns `(code, stderr)`.
pub fn cli_err_in(cwd: &Path, args: &[&str], stdin: Option<&[u8]>) -> (i32, String) {
    let out = run_cli_in(Some(cwd), args, stdin);
    let c = code_of(&out);
    assert_ne!(
        c,
        0,
        "stury {args:?} in {} unexpectedly succeeded:\nstdout: {}",
        cwd.display(),
        String::from_utf8_lossy(&out.stdout)
    );
    (c, stderr_str(&out))
}

pub fn parse_json_scalar(s: &str) -> ScalarValue {
    let tape = fjson::build(s.as_bytes(), fjson::ParseOptions::default())
        .unwrap_or_else(|e| panic!("invalid JSON ({e:?}):\n{s}"));
    tape.to_scalar(0)
}

pub fn json_field<'a>(v: &'a ScalarValue, key: &str) -> &'a ScalarValue {
    let ScalarValue::Struct(fs) = v else {
        panic!("expected JSON object, got {v:?}");
    };
    &fs.iter()
        .find(|(k, _)| k.as_ref() == key)
        .unwrap_or_else(|| panic!("missing key '{key}' in {v:?}"))
        .1
}

pub fn json_path<'a>(mut v: &'a ScalarValue, path: &[&str]) -> &'a ScalarValue {
    for &key in path {
        v = json_field(v, key);
    }
    v
}

pub struct LspClient {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
}

impl LspClient {
    pub fn spawn(args: &[&str]) -> Self {
        let mut child = Command::new(stury_bin())
            .args(args)
            .env_remove("STURY_CONFIG")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn stury lsp");
        let stdin = child.stdin.take().unwrap();
        let stdout = BufReader::new(child.stdout.take().unwrap());
        Self {
            child,
            stdin,
            stdout,
        }
    }

    pub fn send(&mut self, json: &str) {
        write!(self.stdin, "Content-Length: {}\r\n\r\n{json}", json.len()).unwrap();
        self.stdin.flush().unwrap();
    }

    pub fn recv(&mut self) -> ScalarValue {
        let mut clen = None;
        loop {
            let mut line = String::new();
            let n = self.stdout.read_line(&mut line).expect("read header line");
            assert!(n > 0, "unexpected EOF from stury lsp");
            let trimmed = line.trim_end_matches(['\r', '\n']);
            if trimmed.is_empty() {
                break;
            }
            if let Some(rest) = trimmed.strip_prefix("Content-Length:") {
                clen = Some(rest.trim().parse::<usize>().unwrap());
            }
        }
        let len = clen.expect("missing Content-Length header");
        let mut body = vec![0u8; len];
        self.stdout.read_exact(&mut body).expect("read body");
        let body_str = String::from_utf8(body).expect("utf8 lsp body");
        parse_json_scalar(&body_str)
    }

    pub fn wait_code(mut self) -> i32 {
        drop(self.stdin);
        self.child.wait().unwrap().code().unwrap_or(-1)
    }

    pub fn shutdown_and_exit(mut self, shutdown_id: i64) {
        self.send(&format!(
            r#"{{"jsonrpc":"2.0","id":{shutdown_id},"method":"shutdown","params":null}}"#
        ));
        let sd = self.recv();
        assert_eq!(json_field(&sd, "result"), &ScalarValue::Null);
        self.send(r#"{"jsonrpc":"2.0","method":"exit","params":null}"#);
        assert_eq!(self.wait_code(), 0);
    }
}

pub fn cli_json(args: &[&str], stdin: Option<&[u8]>) -> ScalarValue {
    parse_json_scalar(&cli_ok(args, stdin))
}

pub fn cli_json_in(cwd: &Path, args: &[&str], stdin: Option<&[u8]>) -> ScalarValue {
    parse_json_scalar(&cli_ok_in(cwd, args, stdin))
}

#[track_caller]
pub fn cli_json_expect(args: &[&str], stdin: Option<&[u8]>, code: i32) -> ScalarValue {
    let (stdout, _) = cli_expect(args, stdin, code);
    parse_json_scalar(&stdout)
}

pub fn spawn_follow(args: &[&str]) -> Child {
    Command::new(stury_bin())
        .args(args)
        .env_remove("STURY_CONFIG")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap_or_else(|e| panic!("spawn stury {args:?}: {e}"))
}

#[cfg(unix)]
pub fn send_signal(pid: u32, sig: &str) -> bool {
    let flag = format!("-{sig}");
    let pid_s = pid.to_string();
    Command::new("kill")
        .args([flag.as_str(), pid_s.as_str()])
        .status()
        .is_ok_and(|s| s.success())
}

/// Runs `stury` with extra environment variables set (still removing `STURY_CONFIG`).
pub fn run_cli_env(args: &[&str], stdin: Option<&[u8]>, envs: &[(&str, &str)]) -> Output {
    run_cli_full(None, args, stdin, envs)
}

type CliOkCase<'a> = (&'a [&'a str], Option<&'a [u8]>, &'a str);
type CliExitCase<'a> = (&'a [&'a str], Option<&'a [u8]>, i32);

#[track_caller]
pub fn cli_ok_cases(cases: &[CliOkCase<'_>]) {
    for &(args, stdin, want) in cases {
        assert_eq!(cli_ok(args, stdin), want, "args={args:?}");
    }
}

#[track_caller]
pub fn cli_ok_cases_in(cwd: &Path, cases: &[CliOkCase<'_>]) {
    for &(args, stdin, want) in cases {
        assert_eq!(cli_ok_in(cwd, args, stdin), want, "args={args:?}");
    }
}

#[track_caller]
pub fn cli_exit_cases(cases: &[CliExitCase<'_>]) {
    for &(args, stdin, code) in cases {
        cli_expect_raw(args, stdin, code);
    }
}

#[track_caller]
pub fn cli_exit_cases_in(cwd: &Path, cases: &[CliExitCase<'_>]) {
    for &(args, stdin, code) in cases {
        cli_expect_raw_in(cwd, args, stdin, code);
    }
}

#[track_caller]
pub fn cli_ok_contains(args: &[&str], stdin: Option<&[u8]>, needles: &[&str]) -> String {
    let out = cli_ok(args, stdin);
    for &n in needles {
        assert!(
            out.contains(n),
            "expected {n:?} in stdout for {args:?}:\n{out}"
        );
    }
    out
}

#[track_caller]
pub fn cli_ok_contains_in(
    cwd: &Path,
    args: &[&str],
    stdin: Option<&[u8]>,
    needles: &[&str],
) -> String {
    let out = cli_ok_in(cwd, args, stdin);
    for &n in needles {
        assert!(
            out.contains(n),
            "expected {n:?} in stdout for {args:?} in {}:\n{out}",
            cwd.display()
        );
    }
    out
}

#[track_caller]
pub fn cli_err_contains(
    args: &[&str],
    stdin: Option<&[u8]>,
    code: i32,
    needles: &[&str],
) -> String {
    let err = cli_err_code(args, stdin, code);
    for &n in needles {
        assert!(
            err.contains(n),
            "expected {n:?} in stderr for {args:?}:\n{err}"
        );
    }
    err
}

#[track_caller]
pub fn cli_err_contains_in(
    cwd: &Path,
    args: &[&str],
    stdin: Option<&[u8]>,
    code: i32,
    needles: &[&str],
) -> String {
    let err = cli_err_code_in(cwd, args, stdin, code);
    for &n in needles {
        assert!(
            err.contains(n),
            "expected {n:?} in stderr for {args:?} in {}:\n{err}",
            cwd.display()
        );
    }
    err
}
