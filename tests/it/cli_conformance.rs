//! End-to-end real-binary CLI conformance, cold-start latency, SIGPIPE, jq 1.8.2 flag matrix,
//! multi-language query, validate/check, lossless edit, and streaming seam tests.

use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

use crate::common::cli::{
    cli_err, cli_err_code, cli_expect, cli_expect_raw, cli_ok, cli_ok_raw, code_of, run_cli,
    stderr_str, stdout_str, stury_bin as bin,
};
use crate::common::mocks::{TempDir, duckdb_bin};

fn parquet_fixture() -> PathBuf {
    let p = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    // Locate any shipped parquet fixture, or synthesize a tiny valid Parquet file if absent.
    for cand in [
        p.join("sample.parquet"),
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/parquet/sample.parquet"),
    ] {
        if cand.exists() {
            return cand;
        }
    }
    PathBuf::new()
}

#[test]
fn cold_start_latency_gate() {
    let measure = |args: &[&str], stdin: Option<&[u8]>| -> f64 {
        // Warmup once to avoid cold filesystem/dyld page-fault skew.
        cli_ok_raw(args, stdin);
        let mut times_ms = Vec::with_capacity(20);
        for _ in 0..20 {
            let t0 = Instant::now();
            let out = run_cli(args, stdin);
            let dt = t0.elapsed().as_secs_f64() * 1000.0;
            assert_eq!(code_of(&out), 0);
            times_ms.push(dt);
        }
        times_ms.sort_by(f64::total_cmp);
        times_ms[times_ms.len() / 2]
    };

    let v_med = measure(&["--version"], None);
    let h_med = measure(&["--help"], None);
    let q_med = measure(&["."], Some(b"1"));
    let sq_med = measure(&["--sq", "input"], Some(b"1"));

    let v_out = run_cli(&["--version"], None);
    assert!(stdout_str(&v_out).starts_with("stury "));
    assert!(stdout_str(&v_out).contains("(isa="));

    let h_out = run_cli(&["--help"], None);
    assert!(stdout_str(&h_out).contains("USAGE:"));

    let q_out = run_cli(&["."], Some(b"1"));
    assert_eq!(stdout_str(&q_out), "1\n");

    let sq_out = run_cli(&["--sq", "input"], Some(b"1"));
    assert_eq!(stdout_str(&sq_out), "1\n");

    #[cfg(not(debug_assertions))]
    {
        assert!(
            v_med < 2.5,
            "stury --version cold start median {v_med:.3} ms >= 2.5 ms"
        );
        assert!(
            h_med < 2.5,
            "stury --help cold start median {h_med:.3} ms >= 2.5 ms"
        );
        assert!(
            q_med < 2.5,
            "stury --jq '.' <<< '1' cold start median {q_med:.3} ms >= 2.5 ms"
        );
        assert!(
            sq_med < 2.5,
            "stury 'input' <<< '1' cold start median {sq_med:.3} ms >= 2.5 ms"
        );
    }
    #[cfg(debug_assertions)]
    let _ = (v_med, h_med, q_med, sq_med);
}

#[test]
fn exit_codes_0_to_5_and_halt_error() {
    let dir = TempDir::new("exits");
    let good_json = dir.write("good.json", r#"{"a": 1}"#);
    let bad_json = dir.write("bad.json", r#"{"a": 01}"#);

    // Exit 0
    cli_expect_raw(&["--jq", ".a"], Some(b"{\"a\":1}"), 0);
    cli_expect_raw(&["--jq", "."], Some(b""), 0);
    cli_expect_raw(&["validate", good_json.to_str().unwrap()], None, 0);
    cli_expect_raw(&["--jq", "-ne", "true"], None, 0);

    // Exit 1
    cli_expect_raw(&["--jq", "-ne", "false"], None, 1);
    cli_expect_raw(&["--jq", "-ne", "null"], None, 1);

    // Exit 2 (usage / flag errors)
    for bad_args in [
        &["--no-such-flag"][..],
        &["--jq", "--sql", "."][..],
        &["--jq", "--indent", "9", "."][..],
        &["--jq", "--to", "ndjson", "--tab", "."][..],
        &["--jq", "--to", "ndjson", "--indent", "2", "."][..],
        &["--jq", ".", "/nonexistent/stury_missing_file_xyz.json"][..],
        &["--jq", "-n", "--argjson", "x", "notjson", "$x"][..],
        &["--jq", "--threads", "0", "-n", "1"][..],
        &["--jq", "--argfile", "a", "b", "-n", "1"][..],
        &["--peg"][..],
        &[
            "edit",
            "--in-place",
            "--check",
            ".a = 1",
            good_json.to_str().unwrap(),
        ][..],
    ] {
        cli_expect_raw(bad_args, Some(b"{}"), 2);
    }

    // Duplicate --with -> exit 2
    let p = good_json.to_str().unwrap();
    let w1 = format!("t={p}");
    cli_expect_raw(
        &["--sql", "--with", &w1, "--with", &w1, "SELECT 1"],
        None,
        2,
    );

    // Exit 3 (compile errors across languages + caret snippet on stderr)
    for (lang, bad_q) in [
        ("--sq", "input |> count()"),
        ("--jq", "1 + * 2"),
        ("--sql", "SELECT FROM WHERE"),
        ("--jsonpath", "$[bad???]"),
        ("--xpath", "//*[unclosed"),
        ("--css", "div > > span"),
        ("--peg", "broken ==="),
    ] {
        let out = cli_err_code(&[lang, bad_q], Some(b"{}"), 3);
        assert!(
            out.as_str().contains('^'),
            "expected caret snippet on stderr for {lang}: {}",
            out.as_str()
        );
    }

    // Exit 4 (-e with zero outputs)
    cli_expect_raw(&["--jq", "-ne", "empty"], None, 4);

    // Exit 5 (parse / runtime errors)
    cli_expect_raw(&["--jq", "."], Some(b"{bad"), 5);
    cli_expect_raw(&["validate", bad_json.to_str().unwrap()], None, 5);
    cli_expect_raw(&["--jq", "-n", r#"error("boom")"#], None, 5);
    // --stream --stream-errors: 0 valid events -> exit 5; >=1 valid event -> exit 0
    cli_expect_raw(&["--jq", "--stream-errors"], Some(b"x"), 5);
    let partial_stream = cli_ok(&["--jq", "--stream-errors"], Some(b"[1,x]"));
    assert!(partial_stream.contains("[[0],1]") || partial_stream.contains("[\n"));

    // halt_error(N) -> exact jq 1.8.2 exit code and stderr parity
    assert_eq!(
        cli_expect_raw(&["--jq", "-n", "halt_error(7)"], None, 7).stderr,
        b""
    );

    assert_eq!(
        cli_expect_raw(&["--jq", "-c", "halt_error(7)"], Some(br#""boom""#), 7).stderr,
        b"boom"
    );

    assert_eq!(
        cli_expect_raw(&["--jq", "-c", "halt_error(7)"], Some(br#""boom\n""#), 7).stderr,
        b"boom\n"
    );

    assert_eq!(
        cli_expect_raw(&["--jq", "-c", "halt_error(7)"], Some(b"42"), 7).stderr,
        b"42\n"
    );

    assert_eq!(
        cli_expect_raw(&["--jq", "-c", "halt_error(7)"], Some(br#"{"a":1}"#), 7).stderr,
        b"{\"a\":1}\n"
    );

    assert_eq!(
        cli_ok_raw(&["--jq", "-c", "halt"], Some(br#""hi""#)).stderr,
        b""
    );

    assert_eq!(
        cli_ok_raw(&["--jq", "-c", "halt_error(0)"], Some(br#""hi""#)).stderr,
        b"hi"
    );

    assert_eq!(
        cli_ok_raw(&["--jq", "-n", "halt_error(-1)"], None).stderr,
        b""
    );

    assert_eq!(
        cli_ok_raw(&["--jq", "-c", "halt_error(-1)"], Some(br#""msg""#)).stderr,
        b"msg"
    );
}

#[test]
fn fmt_empty_stdin_usage_vs_explicit_dash() {
    // Implicit empty stdin (non-TTY /dev/null or empty pipe) returns usage error (exit 2).
    let no_args = cli_err_code(&["fmt"], None, 2);
    assert!(
        no_args.as_str().contains("fmt requires input"),
        "stderr={}",
        no_args.as_str()
    );
    cli_expect_raw(&["fmt"], Some(b""), 2);

    // Piped valid JSON still formats cleanly (exit 0).
    assert_eq!(cli_ok(&["fmt"], Some(b"{}")), "{}\n");

    // Explicit `-` with empty stdin returns parse error (exit 5).
    cli_expect_raw(&["fmt", "-"], Some(b""), 5);
}

#[test]
fn sq_multi_inputs_streaming_and_buffered_mem_cap() {
    let dir = TempDir::new("sq-multi-in");
    let mut big = String::new();
    for i in 0..5000 {
        big.push_str(&format!(
            "{{\"id\":{i},\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n"
        ));
    }
    let path = dir.write("big.ndjson", big.as_bytes());

    // Multi-pass `inputs` over a regular file streams in bounded memory by rewinding.
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "--max-memory",
                "1048576",
                "[count(inputs), count(inputs)]",
                path.to_str().unwrap(),
            ],
            None
        )
        .trim(),
        "[\n  5000,\n  5000\n]"
    );

    // Nested `inputs` falls back to bounded buffering and still produces the exact result on small input.
    let small = dir.write("small.ndjson", b"1\n2\n3\n");
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "for a in inputs { yield [a, count(inputs)] }",
                small.to_str().unwrap(),
            ],
            None
        ),
        "[1,3]\n[2,3]\n[3,3]\n"
    );

    // Nested `inputs` after output has already been emitted returns a clean error without internal tokens.
    let nae_err = cli_err_code(
        &[
            "--sq",
            "-c",
            "for a in inputs { yield if a == 1 then a else count(inputs) }",
            small.to_str().unwrap(),
        ],
        None,
        5,
    );
    assert!(
        nae_err.contains("nested sq inputs") && !nae_err.contains("__stury_"),
        "stderr={nae_err}"
    );

    // Unseekable multi-pass stdin enforces --max-memory incrementally while buffering.
    let oom_err = cli_err_code(
        &[
            "--sq",
            "--max-memory",
            "65536",
            "[count(inputs), count(inputs)]",
        ],
        Some(big.as_bytes()),
        5,
    );
    assert!(
        oom_err.contains("memory limit exceeded") && !oom_err.contains("--max-memory 0"),
        "stderr={oom_err}"
    );
}

#[test]
fn sigpipe_and_pipe_streaming() {
    let mut child = Command::new(bin())
        .args(["--jq", "-n", "range(1000000)"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn stury");

    {
        let stdout = child.stdout.take().expect("stdout");
        let mut reader = BufReader::new(stdout);
        let mut first_line = String::new();
        reader.read_line(&mut first_line).expect("read first line");
        assert_eq!(first_line, "0\n");
        // Drop `reader` and stdout pipe immediately to trigger BrokenPipe/SIGPIPE.
    }

    let out = child.wait_with_output().expect("wait");
    let err = stderr_str(&out);
    assert!(
        !err.contains("Broken pipe") && !err.contains("panic"),
        "unexpected stderr spam on SIGPIPE: {err}"
    );
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        assert!(
            out.status.signal() == Some(13) || out.status.code() == Some(141),
            "expected SIGPIPE (13) or exit 141, got {:?}",
            out.status
        );
    }

    // Piped stdin, explicit `-`, multi-file concat, -R, -R -s, -s, -n, --seq
    let dir = TempDir::new("pipes");
    let f1 = dir.write("f1.json", "1\n2\n");
    let f2 = dir.write("f2.json", "3\n");
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                ".",
                f1.to_str().unwrap(),
                f2.to_str().unwrap(),
            ],
            None
        ),
        "1\n2\n3\n"
    );

    assert_eq!(cli_ok(&["--jq", "-c", ".", "-"], Some(b"42")), "42\n");

    assert_eq!(
        cli_ok(&["--jq", "-Rc", "."], Some(b"alpha\nbeta\n")),
        "\"alpha\"\n\"beta\"\n"
    );

    assert_eq!(
        cli_ok(&["--jq", "-Rsc", "."], Some(b"a\nb\n")),
        "\"a\\nb\\n\"\n"
    );

    assert_eq!(
        cli_ok(&["--jq", "-sc", "."], Some(b"1\n2\n3\n")),
        "[1,2,3]\n"
    );

    // --seq in query mode skips corrupt record and warns on stderr; exit 0 (with 0x1E RS prefix)
    let seq_in = b"\x1e{\"a\":1}\n\x1e{bad\n\x1e{\"a\":2}\n";
    let (seq_q_stdout, seq_q_stderr) = cli_expect(&["--jq", "--seq", "-c", ".a"], Some(seq_in), 0);
    assert_eq!(seq_q_stdout.as_str(), "\x1e1\n\x1e2\n");
    assert!(!seq_q_stderr.is_empty());

    // --seq in validate mode fails exit 5 on corrupt record
    cli_expect_raw(&["validate", "--seq"], Some(seq_in), 5);
}

#[test]
fn jq_182_full_flag_matrix() {
    let dir = TempDir::new("jq_flags");

    // -c, -r, -j, --raw-output0 (and NUL refusal -> exit 5)
    assert_eq!(
        cli_ok(&["--jq", "-c", "."], Some(b"{\"b\": 1, \"a\": 2}")),
        "{\"b\":1,\"a\":2}\n"
    );
    assert_eq!(cli_ok(&["--jq", "-r", "."], Some(b"\"hello\"")), "hello\n");
    assert_eq!(cli_ok(&["--jq", "-j", ".[]"], Some(b"[\"a\",\"b\"]")), "ab");
    assert_eq!(
        cli_ok_raw(&["--jq", "--raw-output0", ".[]"], Some(b"[\"a\",\"b\"]")).stdout,
        b"a\0b\0"
    );
    cli_expect_raw(&["--jq", "--raw-output0", "."], Some(br#""a\u0000b""#), 5);

    // -S, -a, --tab, --indent -1|0|2|4, last-wins with -c
    assert_eq!(
        cli_ok(&["--jq", "-cS", "."], Some(b"{\"z\":1,\"a\":2}")),
        "{\"a\":2,\"z\":1}\n"
    );
    assert_eq!(
        cli_ok(&["--jq", "-ca", "."], Some("\"café\"".as_bytes())),
        "\"caf\\u00e9\"\n"
    );
    assert_eq!(cli_ok(&["--jq", "--tab", "."], Some(b"[1]")), "[\n\t1\n]\n");
    assert_eq!(
        cli_ok(&["--jq", "--indent", "4", "."], Some(b"[1]")),
        "[\n    1\n]\n"
    );
    assert_eq!(
        cli_ok(&["--jq", "--indent", "0", "."], Some(b"[1]")),
        "[\n1\n]\n"
    );
    // Last-wins: --indent 4 -c -> compact; -c --indent 2 -> pretty
    assert_eq!(
        cli_ok(&["--jq", "--indent", "4", "-c", "."], Some(b"[1]")),
        "[1]\n"
    );
    assert_eq!(
        cli_ok(&["--jq", "-c", "--indent", "2", "."], Some(b"[1]")),
        "[\n  1\n]\n"
    );

    // -C / -M / $JQ_COLORS
    let colored = Command::new(bin())
        .args(["--jq", "-C", "-n", "1"])
        .env("JQ_COLORS", "1;30:0;39:0;39:1;35:0;32:1;39:1;39:1;34")
        .output()
        .expect("run -C");
    assert_eq!(code_of(&colored), 0);
    assert!(stdout_str(&colored).contains("\x1b[1;35m1\x1b[0m"));

    let mono = run_cli(&["--jq", "-C", "-M", "-n", "1"], None);
    assert_eq!(stdout_str(&mono), "1\n");

    // -f extension auto-select (.jq)
    let flt_file = dir.write("pick.jq", ".x + 1");
    assert_eq!(
        cli_ok(&["-f", flt_file.to_str().unwrap()], Some(b"{\"x\":41}")),
        "42\n"
    );

    // -L module import
    let mod_dir = dir.path("mods");
    fs::create_dir_all(&mod_dir).unwrap();
    fs::write(mod_dir.join("math.jq"), "def double: . * 2;\n").unwrap();
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-L",
                mod_dir.to_str().unwrap(),
                r#"import "math" as m; m::double"#,
            ],
            Some(b"21")
        ),
        "42\n"
    );

    // --arg, --argjson (with `-` values!), --rawfile, --slurpfile, --args, --jsonargs
    let raw_f = dir.write("raw.txt", "hello-raw");
    let slurp_f = dir.write("slurp.json", "10\n20\n");
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-nc",
                "--arg",
                "s",
                "-dash-val",
                "--argjson",
                "n",
                "-42",
                "--rawfile",
                "rf",
                raw_f.to_str().unwrap(),
                "--slurpfile",
                "sf",
                slurp_f.to_str().unwrap(),
                "{s: $s, n: $n, rf: $rf, sf: $sf, named_n: $ARGS.named.n, pos: $ARGS.positional}",
                "--args",
                "first",
                "-second",
            ],
            None
        ),
        "{\"s\":\"-dash-val\",\"n\":-42,\"rf\":\"hello-raw\",\"sf\":[10,20],\"named_n\":-42,\"pos\":[\"first\",\"-second\"]}\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-nc",
                "$ARGS.positional",
                "--jsonargs",
                "1",
                "-2",
                "\"ok\"",
            ],
            None
        ),
        "[1,-2,\"ok\"]\n"
    );

    // --indent -1 (equivalent to --tab)
    assert_eq!(
        cli_ok(&["--jq", "--indent", "-1", "."], Some(b"[1]")),
        "[\n\t1\n]\n"
    );

    // $ENV, $FILENAME, $DOCINDEX, $FILEINDEX, and `inputs`
    let env_out = Command::new(bin())
        .args(["--jq", "-nr", "$ENV.STURY_CLI_ENV_TEST"])
        .env("STURY_CLI_ENV_TEST", "hello_env")
        .output()
        .expect("run $ENV");
    assert_eq!(code_of(&env_out), 0);
    assert_eq!(stdout_str(&env_out), "hello_env\n");

    let mf1 = dir.write("m1.json", "10\n20\n");
    let mf2 = dir.write("m2.json", "30\n");
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "[., $DOCINDEX, $FILEINDEX]",
                mf1.to_str().unwrap(),
                mf2.to_str().unwrap(),
            ],
            None
        ),
        "[10,0,0]\n[20,1,0]\n[30,2,1]\n"
    );

    assert_eq!(
        cli_ok(&["--jq", "-nc", "[inputs]"], Some(b"1\n2\n3\n")),
        "[1,2,3]\n"
    );
}

#[test]
fn all_query_languages_and_cross_format_streaming() {
    let dir = TempDir::new("langs");

    // Default positional `jq` runs without an explicit language flag
    assert_eq!(
        cli_ok(&["-c", "."], Some(b"{\"ok\":true}")),
        "{\"ok\":true}\n"
    );

    assert_eq!(
        cli_ok(&["--sq", "-c", "input"], Some(b"{\"ok\":true}")),
        "{\"ok\":true}\n"
    );

    // Multi-format SQL join (--with CSV x JSON) + --to csv / tsv / ndjson + --explain / --explain-analyze
    let users_csv = dir.write("users.csv", "id,name\n1,Alice\n2,Bob\n3,Carol\n");
    let scores_ndjson = dir.write(
        "scores.ndjson",
        "{\"id\":1,\"score\":95}\n{\"id\":2,\"score\":88}\n",
    );
    let with_scores = format!("scores={}", scores_ndjson.to_str().unwrap());

    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "--with",
                &with_scores,
                "--to",
                "csv",
                "SELECT u.name, s.score FROM input AS u JOIN scores AS s ON u.id = s.id ORDER BY u.id",
                users_csv.to_str().unwrap(),
            ],
            None
        ),
        "name,score\nAlice,95\nBob,88\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "--to",
                "tsv",
                "SELECT name FROM input WHERE id = 2",
                users_csv.to_str().unwrap(),
            ],
            None
        ),
        "name\nBob\n"
    );

    // --explain & --explain-analyze on stderr
    let (exp_stdout, exp_stderr) = cli_expect(
        &[
            "--sql",
            "--explain",
            "SELECT id FROM input WHERE id > 1",
            users_csv.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert!(exp_stdout.is_empty());
    assert!(exp_stderr.contains("Optimized Physical Plan"));

    let (exp_an_stdout, exp_an_stderr) = cli_expect(
        &[
            "--sql",
            "--explain-analyze",
            "--to",
            "ndjson",
            "SELECT id FROM input WHERE id > 1 ORDER BY id",
            users_csv.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert_eq!(exp_an_stdout.as_str(), "{\"id\":2}\n{\"id\":3}\n");
    assert!(exp_an_stderr.contains("Execution Profile"));

    // --null-missing-columns
    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "--null-missing-columns",
                "--to",
                "ndjson",
                "SELECT id, missing_col FROM input WHERE id = 1",
                users_csv.to_str().unwrap(),
            ],
            None
        ),
        "{\"id\":1,\"missing_col\":null}\n"
    );

    // --threads 1 vs --threads 4 byte-identical output determinism
    let mut big_csv = String::from("id,val\n");
    for i in 0..5000 {
        big_csv.push_str(&format!("{i},{}\n", i * 3));
    }
    let big_path = dir.write("big.csv", big_csv);
    let t1 = run_cli(
        &[
            "--sql",
            "--threads",
            "1",
            "--to",
            "csv",
            "SELECT id, val FROM input WHERE id < 50 ORDER BY id",
            big_path.to_str().unwrap(),
        ],
        None,
    );
    let t4 = run_cli(
        &[
            "--sql",
            "--threads",
            "4",
            "--to",
            "csv",
            "SELECT id, val FROM input WHERE id < 50 ORDER BY id",
            big_path.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&t1), 0);
    assert_eq!(code_of(&t4), 0);
    assert_eq!(t1.stdout, t4.stdout);

    // --jsonpath
    assert_eq!(
        cli_ok(
            &["--jsonpath", "-c", "$.items[?@.n > 5].name"],
            Some(br#"{"items":[{"name":"a","n":2},{"name":"b","n":8}]}"#)
        ),
        "\"b\"\n"
    );

    // --xpath + --xpath-ns
    let xml = br#"<feed xmlns:a="http://example.com/atom"><a:entry><a:title>Hello</a:title></a:entry></feed>"#;
    assert_eq!(
        cli_ok(
            &[
                "--xpath",
                "--xpath-ns",
                "a=http://example.com/atom",
                "-r",
                "string(//a:entry/a:title)",
            ],
            Some(xml)
        ),
        "Hello\n"
    );

    // --css (pup text{}, attr{}, json{})
    let html_xml = br#"<div><a class="story" href="https://stury.dev">Read</a></div>"#;
    assert_eq!(
        cli_ok(&["--css", "a.story text{}"], Some(html_xml)),
        "Read\n"
    );

    assert_eq!(
        cli_ok(&["--css", "a.story attr{href}"], Some(html_xml)),
        "https://stury.dev\n"
    );

    let css_json = cli_ok(&["--css", "-c", "a.story json{}"], Some(html_xml));
    assert!(css_json.contains("\"tag\":\"a\""));
    assert!(css_json.contains("\"text\":\"Read\""));

    // --peg
    assert_eq!(
        cli_ok(
            &["--peg", "-c", "main <- [a-z]+ '=' [0-9]+"],
            Some(b"port=8080")
        ),
        "\"port=8080\"\n"
    );

    // CSV --delimiter, --no-header, --ragged
    let semi_csv = dir.write("semi.csv", "1;alpha\n2;beta\n");
    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "--delimiter",
                ";",
                "--no-header",
                "--to",
                "ndjson",
                "SELECT column0, column1 FROM input ORDER BY column0",
                semi_csv.to_str().unwrap(),
            ],
            None
        ),
        "{\"column0\":1,\"column1\":\"alpha\"}\n{\"column0\":2,\"column1\":\"beta\"}\n"
    );

    let ragged_csv = dir.write("ragged.csv", "a,b\n1,2\n3\n");
    cli_expect_raw(
        &["validate", "--ragged", ragged_csv.to_str().unwrap()],
        None,
        0,
    );

    // Optional Parquet check if fixture exists or duckdb can synthesize one
    let pq = parquet_fixture();
    if !pq.as_os_str().is_empty() {
        cli_ok_raw(&["validate", pq.to_str().unwrap()], None);
    } else if let Some(duckdb) = duckdb_bin() {
        let pq_path = dir.path("gen.parquet");
        let gen_ok = Command::new(&duckdb)
            .args([
                "-c",
                &format!(
                    "COPY (SELECT 1 AS id, 'alice' AS name UNION ALL SELECT 2, 'bob') TO '{}' (FORMAT PARQUET)",
                    pq_path.display()
                ),
            ])
            .status()
            .is_ok_and(|s| s.success());
        if gen_ok {
            cli_ok_raw(&["validate", pq_path.to_str().unwrap()], None);
            assert_eq!(
                cli_ok(
                    &[
                        "--sql",
                        "--to",
                        "csv",
                        "SELECT name FROM input WHERE id = 2",
                        pq_path.to_str().unwrap(),
                    ],
                    None
                ),
                "name\nbob\n"
            );
        }
    }
}

#[test]
fn validate_check_and_lossless_edit() {
    let dir = TempDir::new("edit_val");

    // Validate across JSON, NDJSON (empty ok), JSON (empty fails), CSV, YAML, XML
    cli_expect_raw(&["validate"], Some(b"{\"a\":1}"), 0);
    cli_expect_raw(&["check"], Some(b""), 5);
    cli_expect_raw(&["validate", "--from", "ndjson"], Some(b""), 0);
    cli_expect_raw(
        &["validate", "--from", "ndjson"],
        Some(b"{\"a\":1}\n{\"b\":2}\n"),
        0,
    );
    cli_expect_raw(
        &["validate", "--from", "ndjson"],
        Some(b"{\"a\":1}\n{bad}\n"),
        5,
    );
    let csv_ok = dir.write("ok.csv", "a,b\n1,2\n3,4\n");
    let csv_bad = dir.write("bad.csv", "a,b\n1,\"unclosed\n");
    cli_expect_raw(&["check", csv_ok.to_str().unwrap()], None, 0);
    cli_expect_raw(&["check", csv_bad.to_str().unwrap()], None, 5);
    let yaml_ok = dir.write("ok.yaml", "name: stury\nport: 8080\n");
    let xml_ok = dir.write("ok.xml", "<root><item id=\"1\">ok</item></root>");
    let xml_bad = dir.write("bad.xml", "<root><unclosed></root>");
    cli_expect_raw(&["validate", yaml_ok.to_str().unwrap()], None, 0);
    cli_expect_raw(&["validate", xml_ok.to_str().unwrap()], None, 0);
    cli_expect_raw(&["validate", xml_bad.to_str().unwrap()], None, 5);

    // Lossless JSONC edit with --check and --in-place preserving comments & untouched bytes
    let jsonc_src = "{\n  // keep this comment\n  \"port\": 8080,\n  \"host\": \"localhost\",\n}\n";
    let jsonc_file = dir.write("cfg.jsonc", jsonc_src);

    // --check when dirty -> exit 1, file untouched
    cli_expect_raw(
        &[
            "edit",
            "--check",
            ".port = 9090",
            jsonc_file.to_str().unwrap(),
        ],
        None,
        1,
    );
    assert_eq!(fs::read_to_string(&jsonc_file).unwrap(), jsonc_src);

    // --check when clean -> exit 0
    cli_ok_raw(
        &[
            "edit",
            "--check",
            ".port = 8080",
            jsonc_file.to_str().unwrap(),
        ],
        None,
    );

    // --in-place atomic write preserves comment & trailing comma
    cli_ok_raw(
        &["edit", "-i", ".port = 9090", jsonc_file.to_str().unwrap()],
        None,
    );
    let updated = fs::read_to_string(&jsonc_file).unwrap();
    assert!(updated.contains("// keep this comment"));
    assert!(updated.contains("\"port\": 9090,"));
    assert!(updated.contains("\"host\": \"localhost\","));

    // --in-place refuses `-` (exit 2)
    cli_expect_raw(&["edit", "-i", ".port = 1", "-"], Some(b"{}"), 2);

    // --in-place refuses symlinks (exit 5)
    #[cfg(unix)]
    {
        let link_path = dir.path("link.jsonc");
        std::os::unix::fs::symlink(&jsonc_file, &link_path).unwrap();
        cli_expect_raw(
            &["edit", "-i", ".port = 1234", link_path.to_str().unwrap()],
            None,
            5,
        );
    }

    // YAML lossless edit preserving comments
    let yaml_src = "# service config\nname: api\nreplicas: 2 # old\n";
    let yaml_file = dir.write("svc.yaml", yaml_src);
    cli_ok_raw(
        &["edit", "-i", ".replicas = 5", yaml_file.to_str().unwrap()],
        None,
    );
    let y_updated = fs::read_to_string(&yaml_file).unwrap();
    assert!(y_updated.contains("# service config"));
    assert!(y_updated.contains("replicas: 5"));

    // RFC 6902 JSON Patch edit on JSONC
    let patch_out = cli_ok(
        &[
            "edit",
            r#"[{"op":"replace","path":"/port","value":7070}]"#,
            jsonc_file.to_str().unwrap(),
        ],
        None,
    );
    assert!(patch_out.contains("// keep this comment"));
    assert!(patch_out.contains("\"port\": 7070,"));
}

#[test]
fn library_streaming_writers_and_execute_into_sink() {
    use std::sync::Arc;
    use stury::engine::WriterBatchSink;
    use stury::formats::{make_batch_writer, make_tree_writer};
    use stury::host::{
        ByteRead, ByteWrite, InlineExecutor, IoError, NeverCancel, NoopClock, ReadAtByteRead,
        SliceReadAt,
    };
    use stury::model::columnar::ScalarValue;
    use stury::model::format::{CapFlags, FormatId};
    use stury::model::write::{WriteError, WriteOptions};
    use stury::ops::query::{CsvTableSource, QueryEngine};

    // ByteRead / ReadAtByteRead / ByteWrite round-trip
    let ra = SliceReadAt::new(b"abcdef");
    let mut cursor = ReadAtByteRead::new(ra);
    let mut buf = [0u8; 4];
    assert_eq!(cursor.read(&mut buf).unwrap(), 4);
    assert_eq!(&buf, b"abcd");
    assert_eq!(cursor.read(&mut buf).unwrap(), 2);
    assert_eq!(&buf[..2], b"ef");
    assert_eq!(cursor.read(&mut buf).unwrap(), 0);

    // FormatCaps & make_tree_writer
    assert!(FormatId::Json.caps().flags.contains(CapFlags::WRITE_TREE));
    assert!(FormatId::Json.is_strict_subset_of(FormatId::Json5));
    let mut w = make_tree_writer(FormatId::Json, {
        let mut __o = WriteOptions::default();
        __o.compact = true;
        __o.sort_keys = true;
        __o
    })
    .unwrap();
    let mut out_bytes = Vec::new();
    let tape = stury::formats::json::build(br#"{"b":1,"a":2}"#).unwrap();
    let rep = w.write_tree(&tape, None, &mut out_bytes).unwrap();
    assert_eq!(out_bytes, b"{\"a\":2,\"b\":1}\n");
    assert_eq!(rep.bytes_written as usize, out_bytes.len());

    // execute_into_sink + WriterBatchSink (zero Vec<OwnedBatch> materialization)
    let csv = CsvTableSource::from_bytes(b"k,v\na,10\nb,20\n".to_vec()).unwrap();
    let engine = QueryEngine::new().with_primary(Arc::new(csv));
    let plan = engine
        .compile_sql("SELECT k, v * 2 AS doubled FROM input ORDER BY k")
        .unwrap();
    let bw = make_batch_writer(FormatId::Ndjson, WriteOptions::default()).unwrap();
    let mut sink = WriterBatchSink::new(
        bw,
        Vec::<u8>::new(),
        plan.output_names.clone(),
        plan.output_schema.clone(),
    );
    let _stream_res = engine
        .execute_into_sink(&plan, &InlineExecutor, &NeverCancel, &NoopClock, &mut sink)
        .unwrap();
    assert_eq!(sink.rows_written(), 2);
    let (_, emitted_bytes) = sink.into_inner();
    assert_eq!(
        String::from_utf8(emitted_bytes).unwrap(),
        "{\"k\":\"a\",\"doubled\":20}\n{\"k\":\"b\",\"doubled\":40}\n"
    );

    // eval_jq_stream early exit on BrokenPipe
    let compiled = engine.compile_jq("range(100000)").unwrap();
    let mut store = stury::engine::vm::VmStore::new(b"");
    let mut session = stury::engine::vm::JqSession::new(&compiled.program);
    let mut hooks = stury::engine::vm::JqRuntimeHooks::default();
    let mut seen = 0u64;
    let outcome = engine.eval_jq_stream(
        &mut session,
        stury::engine::vm::ValueHandle::NULL,
        &mut store,
        stury::engine::vm::JqRunConfig::default(),
        &mut hooks,
        8,
        |_h, _st| {
            seen += 1;
            if seen >= 3 {
                Err(WriteError::Io(IoError::BrokenPipe))
            } else {
                Ok(())
            }
        },
    );
    assert!(outcome.broken_pipe);
    assert_eq!(seen, 3);

    // WriteScalar via ByteWrite Vec<u8>
    let mut out2 = Vec::new();
    let mut jw2 = make_tree_writer(FormatId::Json, {
        let mut __o = WriteOptions::default();
        __o.compact = true;
        __o
    })
    .unwrap();
    jw2.write_scalar(&ScalarValue::Int64(99), &mut out2)
        .unwrap();
    assert_eq!(out2, b"99\n");
    ByteWrite::flush(&mut out2).unwrap();
}

#[test]
fn cli_jq_hybrid_xml_scalar_and_explain_edge_cases() {
    let dir = TempDir::new("cli_jq_hybrid_edge_cases");

    // Nested JSON object/array in NDJSON must not stack-overflow.
    let nested_f = dir.write("nested.ndjson", "{\"a\":1,\"n\":{\"k\":1},\"arr\":[1,2]}\n");
    assert_eq!(
        cli_ok(
            &["--jq", "-c", "select(.a == 1)", nested_f.to_str().unwrap()],
            None
        ),
        "{\"a\":1,\"n\":{\"k\":1},\"arr\":[1,2]}\n"
    );

    // NDJSON late fields, late type changes, and non-object rows fall back losslessly.
    let mut late_field = String::new();
    for _ in 0..200 {
        late_field.push_str("{\"a\":1}\n");
    }
    late_field.push_str("{\"a\":2,\"b\":42}\n");
    let lf_path = dir.write("late_field.ndjson", &late_field);
    let lf_b_text = cli_ok(&["--jq", "-c", ".b", lf_path.to_str().unwrap()], None);
    let lf_b_lines: Vec<&str> = lf_b_text.lines().collect();
    assert_eq!(lf_b_lines.len(), 201);
    assert_eq!(lf_b_lines[0], "null");
    assert_eq!(lf_b_lines[200], "42");
    assert_eq!(
        cli_ok(
            &["--jq", "-c", "select(.a == 2)", lf_path.to_str().unwrap()],
            None
        ),
        "{\"a\":2,\"b\":42}\n"
    );

    let mut late_type = String::new();
    for _ in 0..200 {
        late_type.push_str("{\"a\":1}\n");
    }
    late_type.push_str("{\"a\":\"str\"}\n");
    let lt_path = dir.write("late_type.ndjson", &late_type);
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "select(.a == \"str\")",
                lt_path.to_str().unwrap(),
            ],
            None
        ),
        "{\"a\":\"str\"}\n"
    );
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "select(.a == \"str\") | {a}",
                lt_path.to_str().unwrap(),
            ],
            None
        ),
        "{\"a\":\"str\"}\n"
    );

    let mut non_obj = String::new();
    for _ in 0..200 {
        non_obj.push_str("{\"a\":1}\n");
    }
    non_obj.push_str("[1,2,3]\n");
    let no_path = dir.write("non_obj.ndjson", &non_obj);
    cli_expect_raw(
        &["--jq", "-c", "select(.a == 1)", no_path.to_str().unwrap()],
        None,
        5,
    );
    cli_expect_raw(&["--jq", "-c", ".a", no_path.to_str().unwrap()], None, 5);

    // Absent keys not fabricated, key order preserved, >i64::MAX integers exact.
    let abs_f = dir.write("abs.ndjson", "{\"a\":1,\"b\":2}\n{\"a\":3}\n");
    assert_eq!(
        cli_ok(
            &["--jq", "-c", "select(.a == 3)", abs_f.to_str().unwrap()],
            None
        ),
        "{\"a\":3}\n"
    );

    let ord_f = dir.write("ord.ndjson", "{\"a\":1,\"b\":2}\n{\"b\":4,\"a\":3}\n");
    assert_eq!(
        cli_ok(
            &["--jq", "-c", "select(.a == 3)", ord_f.to_str().unwrap()],
            None
        ),
        "{\"b\":4,\"a\":3}\n"
    );

    let u64_f = dir.write(
        "u64.ndjson",
        "{\"a\":18446744073709551615}\n{\"a\":18446744073709551614}\n",
    );
    assert_eq!(
        cli_ok(&["--jq", "-c", ".a", u64_f.to_str().unwrap()], None),
        "18446744073709551615\n18446744073709551614\n"
    );

    // `--jq --from xml` and `--sql --from xml` return structured XML document.
    assert_eq!(
        cli_ok(
            &["--jq", "--from", "xml", "-c", "."],
            Some(br#"<root a="1"><b>hi</b></root>"#)
        ),
        "{\"@a\":\"1\",\"b\":\"hi\"}\n"
    );

    assert_eq!(
        cli_ok(
            &["--sql", "--from", "xml", "-c", "SELECT b FROM _"],
            Some(br#"<root a="1"><b>hi</b></root>"#)
        ),
        "{\"b\":\"hi\"}\n"
    );

    // `--jq -c --max-memory 262144` streams large NDJSON in O(1) RAM without OOM.
    let mut mem_ndjson = String::with_capacity(30_000 * 20);
    for _ in 0..30_000 {
        mem_ndjson.push_str("{\"a\":1234567890}\n");
    }
    let mem_f = dir.write("mem.ndjson", &mem_ndjson);
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "--max-memory",
                "262144",
                ".a",
                mem_f.to_str().unwrap(),
            ],
            None
        )
        .lines()
        .count(),
        30_000
    );

    // `input` loops over remaining unconsumed inputs matching `jq 1.8.2`.
    assert_eq!(
        cli_ok(&["--jq", "-c", "[., input]"], Some(b"1\n2\n3\n4\n")),
        "[1,2]\n[3,4]\n"
    );

    assert_eq!(
        cli_expect(&["--jq", "-c", "[., input]"], Some(b"1\n2\n3\n"), 5).0,
        "[1,2]\n"
    );

    assert_eq!(
        cli_ok(
            &["--jq", "-c", "if . == 1 then [., input] else [.] end"],
            Some(b"1\n2\n3\n")
        ),
        "[1,2]\n[3]\n"
    );

    // `--stream` honors `-f`, `--arg`, `-L`, `-s`, and `halt_error(N)`.
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "--stream",
                "-c",
                "--arg",
                "k",
                "a",
                "select(.[0][0] == $k)",
            ],
            Some(b"{\"a\":1,\"b\":2}\n")
        ),
        "[[\"a\"],1]\n"
    );

    cli_expect_raw(
        &["--jq", "--stream", "-c", "halt_error(7)"],
        Some(b"{\"a\":1,\"b\":2}\n"),
        7,
    );

    assert_eq!(
        cli_ok(
            &["--jq", "--stream", "-cs", "."],
            Some(b"{\"a\":1,\"b\":2}\n")
        ),
        "[[[\"a\"],1],[[\"b\"],2],[[\"b\"]]]\n"
    );

    let flt_f = dir.write("st_flt.jq", "select(length == 2 and .[0][0] == \"b\")");
    assert_eq!(
        cli_ok(
            &["--jq", "--stream", "-c", "-f", flt_f.to_str().unwrap()],
            Some(b"{\"a\":1,\"b\":2}\n")
        ),
        "[[\"b\"],2]\n"
    );

    // Invalid UTF-8 in `-R` / `validate --from ndjson`, `\r` preservation, bounded `read_text_file`.
    assert_eq!(
        cli_ok(&["--jq", "-R", "-c", "."], Some(b"ok\n\xff\xfe\n")),
        "\"ok\"\n\"\u{fffd}\u{fffd}\"\n"
    );

    assert_eq!(
        cli_ok(&["--jq", "-R", "-c", "."], Some(b"abc\r\n")),
        "\"abc\"\n"
    );

    cli_expect_raw(
        &["validate", "--from", "ndjson"],
        Some(b"{\"a\":\"\xff\"}\n"),
        5,
    );

    let big_raw = dir.write("big_raw.txt", "x".repeat(128));
    cli_expect_raw(
        &[
            "--jq",
            "--max-memory",
            "32",
            "--rawfile",
            "big",
            big_raw.to_str().unwrap(),
            "-n",
            "$big",
        ],
        None,
        5,
    );

    // `stury edit` handles `|` in strings, `=` in keys, and RFC 6902 numeric object keys.
    assert_eq!(
        cli_ok(
            &["edit", ".a = \"foo|bar\" | .b = 2"],
            Some(b"{\"a\":\"old\",\"b\":1}")
        ),
        "{\"a\":\"foo|bar\",\"b\":2}"
    );

    assert_eq!(
        cli_ok(&["edit", ".[\"a=b\"] = 1"], Some(b"{\"a=b\":0}")),
        "{\"a=b\":1}"
    );

    // `rename()` JSON-unescapes quoted new keys (e.g. `\"`, `\n`) without double-escaping.
    assert_eq!(
        cli_ok(&["edit", "rename(.a; \"foo\\\"bar\")"], Some(b"{\"a\":1}")),
        "{\"foo\\\"bar\":1}"
    );

    assert_eq!(
        cli_ok(
            &["edit", "rename(.a; \"line1\\nline2\")"],
            Some(b"{\"a\":1}")
        ),
        "{\"line1\\nline2\":1}"
    );

    cli_err(&["edit", "rename(.a; \"bad\\q\")"], Some(b"{\"a\":1}"));

    assert_eq!(
        cli_ok(
            &[
                "edit",
                "[{\"op\":\"replace\",\"path\":\"/0\",\"value\":\"one\"}]",
            ],
            Some(b"{\"0\":\"zero\"}")
        ),
        "{\"0\":\"one\"}"
    );

    assert_eq!(
        cli_ok(
            &[
                "edit",
                "[{\"op\":\"replace\",\"path\":\"/0\",\"value\":\"one\"}]",
            ],
            Some(b"[\"zero\"]")
        ),
        "[\"one\"]"
    );

    // `--from html`, `--seq` 0x1E framing + pre-RS drop, SQL `--slurpfile` multi-doc.
    {
        assert_eq!(
            cli_ok(
                &["--css", "--from", "html", "p text{}"],
                Some(b"<div><p>hi</p></div>")
            ),
            "hi\n"
        );
    }

    // RFC 7464 allows leading whitespace before 0x1E, but rejects unframed garbage and truncated numbers.
    assert_eq!(
        cli_ok_raw(&["--jq", "--seq", "-c", "."], Some(b"  \n\x1e{\"a\":1}\n")).stdout,
        b"\x1e{\"a\":1}\n"
    );

    cli_expect_raw(
        &["--jq", "--seq", "-c", "."],
        Some(b"junk-before-rs\x1e{\"a\":1}\n"),
        5,
    );

    // RFC 7464: `validate --seq` rejects truncated numbers (exit 5), while query `--seq`
    // recovers and skips the truncated record (RFC 7464 §2.3 / jq `--seq` parity).
    cli_expect_raw(&["validate", "--seq"], Some(b"\x1e123\x1e456\n"), 5);
    let seq_trunc = run_cli(&["--jq", "--seq", "-c", "."], Some(b"\x1e123\x1e456\n"));
    assert_eq!(code_of(&seq_trunc), 0, "stderr={}", stderr_str(&seq_trunc));
    assert_eq!(seq_trunc.stdout, b"\x1e456\n");
    assert!(
        stderr_str(&seq_trunc).contains("skipping corrupt RFC 7464 record"),
        "stderr={}",
        stderr_str(&seq_trunc)
    );

    let slurp_nd = dir.write("multi.ndjson", "1\n2\n3\n");
    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "--slurpfile",
                "x",
                slurp_nd.to_str().unwrap(),
                "-c",
                "SELECT $x AS vals",
            ],
            None
        ),
        "{\"vals\":[1,2,3]}\n"
    );

    // Bonus: `--explain` & `--explain-analyze` for `jq`, `nav`, and `peg`.
    let clean_nd = dir.write("clean.ndjson", "{\"a\":1,\"b\":2}\n{\"a\":3,\"b\":4}\n");
    let jq_ex_err = cli_err_code(
        &[
            "--jq",
            "--explain",
            "-c",
            "select(.a > 0) | {b}",
            clean_nd.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert!(jq_ex_err.contains("== jq Route =="), "{jq_ex_err}");
    assert!(
        jq_ex_err.contains("== jq Columnar Prefix =="),
        "{jq_ex_err}"
    );
    assert!(jq_ex_err.contains("Scan["), "{jq_ex_err}");

    let jq_ea_err = cli_err_code(
        &[
            "--jq",
            "--explain-analyze",
            "-c",
            "select(.a > 0) | {b}",
            clean_nd.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert!(jq_ea_err.contains("== jq Analyze =="), "{jq_ea_err}");
    assert!(
        jq_ea_err.contains("route=hybrid-columnar-prefix"),
        "{jq_ea_err}"
    );
    assert!(jq_ea_err.contains("wall_ms="), "{jq_ea_err}");

    let nav_err = cli_err_code(
        &["--jsonpath", "--explain-analyze", "-c", "$.items[*]"],
        Some(b"{\"items\":[10,20]}"),
        0,
    );
    assert!(nav_err.contains("== jsonpath NavPlan =="), "{nav_err}");
    assert!(nav_err.contains("== jsonpath Analyze =="), "{nav_err}");
    assert!(nav_err.contains("docs=1 matched=2"), "{nav_err}");

    let peg_err = cli_err_code(
        &[
            "--peg",
            "--explain-analyze",
            "-c",
            "main <- { k: [a-z]+ '=' v: [0-9]+:int }",
        ],
        Some(b"age=42"),
        0,
    );
    assert!(peg_err.contains("== peg Program =="), "{peg_err}");
    assert!(peg_err.contains("captures=["), "{peg_err}");
    assert!(peg_err.contains("== peg Analyze =="), "{peg_err}");
    assert!(peg_err.contains("matches=1"), "{peg_err}");
}

#[test]
fn sq_cli_queries_formats_and_peg_embed() {
    let dir = TempDir::new("sq_cli");

    // Explicit `--sq`, `-n`, `-c`, `-r`, `-e`, `--arg`, `--argjson`
    assert_eq!(
        cli_ok(&["--sq", "input.a + 1"], Some(b"{\"a\":41}")),
        "42\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-r",
                "--arg",
                "suffix",
                "!",
                "--argjson",
                "n",
                "2",
                "f\"{input.name}:{input.x + args.n}{args.suffix}\"",
            ],
            Some(br#"{"name":"ada","x":40}"#)
        ),
        "ada:42!\n"
    );

    assert_eq!(cli_ok(&["--sq", "-n", "2 * 21"], None), "42\n");
    cli_expect_raw(&["--sq", "-ne", "false"], None, 1);
    cli_expect_raw(&["--sq", "-ne", "absent"], None, 4);
    cli_expect_raw(&["--sq", "-ne", "true"], None, 0);

    // `-f script.sq` with relative `import` and `-L` module search path
    let mod_dir = dir.path("sq_mods");
    fs::create_dir_all(&mod_dir).unwrap();
    fs::write(mod_dir.join("math.sq"), "def dbl(x) = x * 2;\n").unwrap();
    let script = dir.write("calc.sq", "import \"math\" as m;\nm.dbl(input.v)\n");
    assert_eq!(
        cli_ok(
            &[
                "-L",
                mod_dir.to_str().unwrap(),
                "-f",
                script.to_str().unwrap(),
            ],
            Some(br#"{"v":21}"#)
        ),
        "42\n"
    );

    // `--sq-shadowing-keywords enforce` rejects builtin shadow with exit 3
    cli_expect_raw(
        &[
            "--sq",
            "--sq-shadowing-keywords",
            "enforce",
            "-n",
            "let lower = 1; lower",
        ],
        None,
        3,
    );

    // NDJSON streaming per-record and `inputs` / `-s` aggregation
    let nd = dir.write("recs.ndjson", "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n");
    assert_eq!(
        cli_ok(&["--sq", "input.a * 10", nd.to_str().unwrap()], None),
        "10\n20\n30\n"
    );

    assert_eq!(
        cli_ok(&["--sq", "-s", "count(inputs)", nd.to_str().unwrap()], None),
        "3\n"
    );

    // CSV relational query (both scalar yield and object yield + `--to csv`) and `--with` join
    let users = dir.write(
        "users.csv",
        "id,name,score\n1,Alice,95\n2,Bob,70\n3,Carol,88\n",
    );
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-r",
                "for u in input { where u.score >= 80; order by u.id; yield u.name }",
                users.to_str().unwrap(),
            ],
            None
        ),
        "Alice\nCarol\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "--to",
                "csv",
                "for u in input { where u.score >= 80; order by u.score desc; yield { name: u.name, score: u.score } }",
                users.to_str().unwrap(),
            ],
            None
        ),
        "name,score\nAlice,95\nCarol,88\n"
    );

    let with_users = format!("users={}", users.to_str().unwrap());
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-n",
                "-c",
                "--with",
                &with_users,
                "[sources.users[*].name]",
            ],
            None
        ),
        "[\"Alice\",\"Bob\",\"Carol\"]\n"
    );

    // YAML & XML documents with CST provenance (attributes & text)
    let yaml_f = dir.write(
        "services.yaml",
        "services:\n  - name: api\n    replicas: 3\n  - name: worker\n    replicas: 1\n",
    );
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "for s in input.services { where s.replicas > 1; yield { name: s.name, replicas: s.replicas } }",
                yaml_f.to_str().unwrap(),
            ],
            None
        ),
        "{\"name\":\"api\",\"replicas\":3}\n"
    );

    let xml_f = dir.write(
        "cfg.xml",
        r#"<root><db host="db1" port="5432"/><name>stury</name></root>"#,
    );
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "[input.root.db.&host, input.root.db.&port, text(input.root.name)]",
                xml_f.to_str().unwrap(),
            ],
            None
        ),
        "[\"db1\",\"5432\",\"stury\"]\n"
    );

    // `sq` `~peg` embed (`parse` and `search`)
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-nc",
                "let kv = ~peg{ pair <- { k: [a-z]+, '=', v: [0-9]+ :int } }; [for m in search('host=1 port=8080', kv) { yield { k: m.value.k, v: m.value.v } }]",
            ],
            None
        ),
        "[{\"k\":\"host\",\"v\":1},{\"k\":\"port\",\"v\":8080}]\n"
    );

    // Parquet via `sq` when fixture or duckdb is available
    let pq = parquet_fixture();
    let pq_path = if !pq.as_os_str().is_empty() {
        Some(pq)
    } else if let Some(duckdb) = duckdb_bin() {
        let gen_p = dir.path("sq.parquet");
        let ok = Command::new(&duckdb)
            .args([
                "-c",
                &format!(
                    "COPY (SELECT 1 AS id, 'alice' AS name UNION ALL SELECT 2, 'bob') TO '{}' (FORMAT PARQUET)",
                    gen_p.display()
                ),
            ])
            .status()
            .is_ok_and(|s| s.success());
        ok.then_some(gen_p)
    } else {
        None
    };
    if let Some(pq_file) = pq_path {
        assert_eq!(
            cli_ok(
                &[
                    "--sq",
                    "-c",
                    "for r in input { where r.id == 2; yield { name: r.name } }",
                    pq_file.to_str().unwrap(),
                ],
                None
            ),
            "{\"name\":\"bob\"}\n"
        );
    }
}

#[test]
fn sq_cli_explain_and_explain_analyze() {
    let dir = TempDir::new("sq_explain");
    let csv = dir.write("sales.csv", "id,amt\n1,10\n2,25\n3,5\n");

    // Relational `PlanArena` lowering on CSV
    let (rel_ex_out, rel_ex_err) = cli_expect(
        &[
            "--sq",
            "--explain",
            "for r in input { where r.amt >= 10; order by r.amt desc; yield { id: r.id, amt: r.amt } }",
            csv.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert!(rel_ex_out.is_empty());
    let rel_err = rel_ex_err;
    assert!(rel_err.contains("== sq Route =="), "{rel_err}");
    assert!(rel_err.contains("mode=relational-plan"), "{rel_err}");
    assert!(rel_err.contains("== Logical Plan =="), "{rel_err}");
    assert!(
        rel_err.contains("== Optimized Physical Plan =="),
        "{rel_err}"
    );

    let rel_ea = run_cli(
        &[
            "--sq",
            "--explain-analyze",
            "-c",
            "for r in input { where r.amt >= 10; order by r.amt desc; yield { id: r.id, amt: r.amt } }",
            csv.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&rel_ea), 0, "stderr: {}", stderr_str(&rel_ea));
    assert_eq!(
        stdout_str(&rel_ea),
        "{\"id\":2,\"amt\":25}\n{\"id\":1,\"amt\":10}\n"
    );
    let rel_ea_err = stderr_str(&rel_ea);
    assert!(rel_ea_err.contains("mode=relational-plan"), "{rel_ea_err}");
    assert!(
        rel_ea_err.contains("== Execution Profile =="),
        "{rel_ea_err}"
    );
    assert!(rel_ea_err.contains("== sq Analyze =="), "{rel_ea_err}");
    assert!(
        rel_ea_err.contains("route=relational-plan outputs=2"),
        "{rel_ea_err}"
    );

    // Unified `JqSession` VM path on JSON
    let (vm_ex_out, vm_ex_err) = cli_expect(
        &["--sq", "--explain", "input.x + 1"],
        Some(br#"{"x":41}"#),
        0,
    );
    assert!(vm_ex_out.is_empty());
    let vm_err = vm_ex_err;
    assert!(vm_err.contains("== sq Route =="), "{vm_err}");
    assert!(vm_err.contains("mode=jq-vm"), "{vm_err}");
    assert!(vm_err.contains("instructions="), "{vm_err}");

    let vm_ea = run_cli(
        &["--sq", "--explain-analyze", "input.x + 1"],
        Some(br#"{"x":41}"#),
    );
    assert_eq!(code_of(&vm_ea), 0, "stderr: {}", stderr_str(&vm_ea));
    assert_eq!(stdout_str(&vm_ea), "42\n");
    let vm_ea_err = stderr_str(&vm_ea);
    assert!(vm_ea_err.contains("mode=jq-vm"), "{vm_ea_err}");
    assert!(vm_ea_err.contains("== sq Analyze =="), "{vm_ea_err}");
    assert!(
        vm_ea_err.contains("route=jq-vm inputs=1 outputs=1"),
        "{vm_ea_err}"
    );
}

#[test]
fn sq_cli_check_findings_and_lossless_doc_update() {
    let dir = TempDir::new("sq_check_edit");

    // `stury check --sq` with `assert` errors + `loc` provenance -> exit 1
    let bad_json = dir.write(
        "bad.json",
        "{\n  \"name\": \"\",\n  \"services\": [\n    {\"name\": \"api\", \"replicas\": 0}\n  ]\n}\n",
    );
    let fail_err = cli_err_code(
        &[
            "check",
            "--sq",
            "check { assert on input.name: input.name != '' else 'name empty'; for s in input.services { assert on s: s.replicas >= 1 else 'bad replicas' } }",
            bad_json.to_str().unwrap(),
        ],
        None,
        1,
    );
    assert!(fail_err.contains(": error: name empty"), "{fail_err}");
    assert!(fail_err.contains(": error: bad replicas"), "{fail_err}");
    assert!(fail_err.contains(":2:"), "{fail_err}");
    assert!(fail_err.contains(bad_json.to_str().unwrap()), "{fail_err}");

    // Standalone `stury --sq 'check { ... }'` also works
    cli_expect_raw(
        &[
            "--sq",
            "check { assert input.name != '' else 'name empty' }",
            bad_json.to_str().unwrap(),
        ],
        None,
        1,
    );

    // Warning-only findings exit 0
    let chk_warn = cli_err_code(
        &[
            "check",
            "--sq",
            "check { warn on input.name: input.name != '' else 'just a warning' }",
            bad_json.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert!(
        chk_warn.as_str().contains(": warning: just a warning"),
        "{}",
        chk_warn.as_str()
    );

    // Passing check exits 0 with silent stderr
    assert!(
        cli_err_code(
            &[
                "check",
                "--sq",
                "check { assert 1 + 1 == 2 }",
                bad_json.to_str().unwrap(),
            ],
            None,
            0
        )
        .is_empty()
    );

    // `stury check -f rules.sq` on NDJSON reports line-adjusted provenance
    let rules_sq = dir.write(
        "rules.sq",
        "assert on input.v: input.v > 0 else 'non-positive'\n",
    );
    let nd = dir.write("vals.ndjson", "{\"v\":1}\n{\"v\":0}\n");
    let nd_chk = run_cli(
        &[
            "check",
            "-f",
            rules_sq.to_str().unwrap(),
            nd.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&nd_chk), 1, "stderr: {}", stderr_str(&nd_chk));
    assert!(
        stderr_str(&nd_chk).contains(":2:") && stderr_str(&nd_chk).contains("non-positive"),
        "{}",
        stderr_str(&nd_chk)
    );

    // Lossless CST `doc update` on JSONC (stdout, --check, and --in-place)
    let jsonc_src =
        "{\n  // keep header comment\n  \"port\": 8080,\n  \"host\": \"localhost\",\n}\n";
    let jsonc_f = dir.write("app.jsonc", jsonc_src);

    let jsonc_txt = cli_ok(
        &[
            "edit",
            "--sq",
            "update { set input.port = 9090 }",
            jsonc_f.to_str().unwrap(),
        ],
        None,
    );
    assert!(jsonc_txt.contains("// keep header comment"), "{jsonc_txt}");
    assert!(jsonc_txt.contains("\"port\": 9090,"), "{jsonc_txt}");
    assert_eq!(fs::read_to_string(&jsonc_f).unwrap(), jsonc_src);

    // `--check` exits 1 when dirty, 0 when clean
    cli_expect_raw(
        &[
            "edit",
            "--sq",
            "--check",
            "set input.port = 9090",
            jsonc_f.to_str().unwrap(),
        ],
        None,
        1,
    );
    cli_expect_raw(
        &[
            "edit",
            "--sq",
            "--check",
            "set input.port = 8080",
            jsonc_f.to_str().unwrap(),
        ],
        None,
        0,
    );

    // `--in-place` with unwrapped `sq` edit statement preserves comments & trailing comma
    cli_ok_raw(
        &[
            "edit",
            "--sq",
            "-i",
            "set input.port = 9090",
            jsonc_f.to_str().unwrap(),
        ],
        None,
    );
    let jsonc_saved = fs::read_to_string(&jsonc_f).unwrap();
    assert!(jsonc_saved.contains("// keep header comment"));
    assert!(jsonc_saved.contains("\"port\": 9090,"));

    // YAML lossless `update { ... }` preserving comments via default `stury` invocation
    let yaml_src = "# service config\nname: api\nreplicas: 2\n";
    let yaml_f = dir.write("svc.yaml", yaml_src);
    cli_ok_raw(
        &[
            "--sq",
            "-i",
            "update { set input.replicas = 5 }",
            yaml_f.to_str().unwrap(),
        ],
        None,
    );
    let yaml_saved = fs::read_to_string(&yaml_f).unwrap();
    assert!(yaml_saved.contains("# service config"), "{yaml_saved}");
    assert!(yaml_saved.contains("replicas: 5"), "{yaml_saved}");

    // XML lossless `input update { ... }` preserving comments & attributes
    let xml_src = "<!-- cfg --><root><port>80</port></root>";
    let xml_f = dir.write("srv.xml", xml_src);
    let xml_out = cli_ok(
        &[
            "edit",
            "--sq",
            "input update { set input.root.port = '443' }",
            xml_f.to_str().unwrap(),
        ],
        None,
    );
    assert!(xml_out.contains("<!-- cfg -->"), "{xml_out}");
    assert!(xml_out.contains("443"), "{xml_out}");
}

#[test]
fn sq_cli_edge_cases_tabular_vm_fallback_rfc7464_and_flags() {
    let dir = TempDir::new("sq_cli_edges");
    let simple = dir.write("simple.json", r#"{"a":1,"b":"hi"}"#);
    let ab_csv = dir.write("ab.csv", "a,b\n1,x\n2,y\n");

    // 1. `stury check '<expr>' --sq <file>` and `--sq-shadowing-keywords` without `--sq`.
    let chk_after = cli_err_code(
        &[
            "check",
            "assert on input.a: input.a == 2 else 'bad'",
            "--sq",
            simple.to_str().unwrap(),
        ],
        None,
        1,
    );
    assert!(
        chk_after.as_str().contains(": error: bad"),
        "stderr: {}",
        chk_after.as_str()
    );

    cli_expect_raw(
        &[
            "check",
            "--sq-shadowing-keywords",
            "enforce",
            "let lower = 1; assert input.a == lower",
            simple.to_str().unwrap(),
        ],
        None,
        3,
    );
    assert!(
        cli_err_code(
            &[
                "check",
                "--sq-shadowing-keywords",
                "enforce",
                "assert on input.a: input.a == 2 else 'bad'",
                simple.to_str().unwrap(),
            ],
            None,
            1
        )
        .contains(": error: bad")
    );

    // 2. Tabular `for r in input` VM fallback on CSV, NDJSON, multi-file CSV, and Parquet.
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "for r in input { yield f\"{r.a}:{r.b}\" }",
                ab_csv.to_str().unwrap(),
            ],
            None
        ),
        "\"1:x\"\n\"2:y\"\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "let prefix = 'hi:'; for r in input { yield f\"{prefix}{r.a}\" }",
                ab_csv.to_str().unwrap(),
            ],
            None
        ),
        "\"hi:1\"\n\"hi:2\"\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "for r in input { yield r.a }",
                ab_csv.to_str().unwrap(),
                ab_csv.to_str().unwrap(),
            ],
            None
        ),
        "1\n2\n1\n2\n"
    );

    let recs_nd = dir.write("recs.ndjson", "{\"a\":1}\n{\"a\":2}\n");
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "for r in input { yield f\"{r.a}\" }",
                recs_nd.to_str().unwrap(),
            ],
            None
        ),
        "\"1\"\n\"2\"\n"
    );

    let nd_arr = dir.write("arrs.ndjson", "[1,2]\n[3,4]\n");
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "for x in input { yield x * 2 }",
                nd_arr.to_str().unwrap(),
            ],
            None
        ),
        "2\n4\n6\n8\n"
    );

    if let Some(duckdb) = duckdb_bin() {
        let pq_file = dir.path("vm_fallback.parquet");
        if Command::new(&duckdb)
            .args([
                "-c",
                &format!(
                    "COPY (SELECT 1 AS id, 'alice' AS name UNION ALL SELECT 2, 'bob') TO '{}' (FORMAT PARQUET)",
                    pq_file.display()
                ),
            ])
            .status()
            .is_ok_and(|s| s.success())
        {
            assert_eq!(cli_ok(&[
                    "--sq",
                    "-c",
                    "for r in input { yield f\"{r.id}:{r.name}\" }",
                    pq_file.to_str().unwrap(),
                ], None), "\"1:alice\"\n\"2:bob\"\n");
        }
    }

    // 3. `sq` RFC 7464 skips JSON parse errors only, propagating runtime errors (exit 5).
    let seq_ok = dir.write("seq.json-seq", "\x1e{\"a\":1}\n\x1e{\"a\":2}\n");
    cli_expect_raw(
        &[
            "--sq",
            "--from",
            "json-seq",
            "input.a + \"x\"",
            seq_ok.to_str().unwrap(),
        ],
        None,
        5,
    );

    let seq_corrupt = dir.write(
        "seq_bad.json-seq",
        "\x1e{\"a\":1}\n\x1e{bad\n\x1e{\"a\":3}\n",
    );
    let (seq_skip_stdout, seq_skip_stderr) = cli_expect(
        &[
            "--sq",
            "--from",
            "json-seq",
            "input.a",
            seq_corrupt.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert_eq!(seq_skip_stdout.as_str(), "1\n3\n");
    assert!(seq_skip_stderr.contains("skipping corrupt RFC 7464 record"));

    // 4. `stury check --sq` accurate RFC 7464 line numbers and multi-doc JSON support.
    let seq_lines = dir.write(
        "check_lines.json-seq",
        "\x1e{\"a\":1}\n\x1e{\"a\":2}\n\x1e{\"a\":3}\n",
    );
    let chk_seq = cli_err_code(
        &[
            "check",
            "--sq",
            "assert on input.a: input.a != 3 else 'no threes'",
            seq_lines.to_str().unwrap(),
        ],
        None,
        1,
    );
    assert!(
        chk_seq.as_str().contains(":3:6: error: no threes"),
        "stderr: {}",
        chk_seq.as_str()
    );

    let multi_json = dir.write("multi.json", "{\"a\":1}\n{\"a\":2}\n");
    let chk_multi = cli_err_code(
        &[
            "check",
            "--sq",
            "assert on input.a: input.a != 2 else 'no twos'",
            multi_json.to_str().unwrap(),
        ],
        None,
        1,
    );
    assert!(
        chk_multi.as_str().contains(":2:6: error: no twos"),
        "stderr: {}",
        chk_multi.as_str()
    );

    // 5. Reject `--stream` under non-jq languages (exit 2) while keeping default/`--jq --stream` working.
    for args in [
        &["--sq", "--stream", "input", simple.to_str().unwrap()][..],
        &[
            "--sql",
            "--stream",
            "SELECT * FROM _",
            simple.to_str().unwrap(),
        ][..],
    ] {
        let out = cli_err_code(args, None, 2);
        assert!(
            out.as_str().contains("--stream requires --jq"),
            "stderr: {}",
            out.as_str()
        );
    }
    cli_ok_raw(&["--stream", "-c", ".", simple.to_str().unwrap()], None);

    // 6. `--to csv`/`--to tsv` on `sq` VM output AND `-e` on relational `yield false` with `--to csv`.
    assert_eq!(
        cli_ok(
            &["--sq", "--to", "csv", "input", simple.to_str().unwrap()],
            None
        ),
        "a,b\n1,hi\n"
    );

    assert_eq!(
        cli_ok(
            &["--sq", "--to", "tsv", "input", simple.to_str().unwrap()],
            None
        ),
        "a\tb\n1\thi\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "--to",
                "csv",
                "for r in input { yield { tag: f\"{r.a}:{r.b}\" } }",
                ab_csv.to_str().unwrap(),
            ],
            None
        ),
        "tag\n1:x\n2:y\n"
    );

    cli_expect_raw(
        &[
            "--sq",
            "--to",
            "csv",
            "-e",
            "for r in input { yield false }",
            ab_csv.to_str().unwrap(),
        ],
        None,
        1,
    );
    cli_ok_raw(
        &[
            "--sq",
            "--to",
            "csv",
            "-e",
            "for r in input { yield true }",
            ab_csv.to_str().unwrap(),
        ],
        None,
    );
    cli_expect_raw(
        &[
            "--sq",
            "--to",
            "csv",
            "-e",
            "for r in input { where false; yield true }",
            ab_csv.to_str().unwrap(),
        ],
        None,
        4,
    );

    // 7. `--args` / `--jsonargs` wired into `sq` `args.positional`.
    assert_eq!(
        cli_ok(&["--sq", "-n", "-c", "--args", "args", "foo", "bar"], None),
        "{\"positional\":[\"foo\",\"bar\"]}\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-n",
                "-c",
                "--jsonargs",
                "args.positional",
                "1",
                "\"hi\"",
                "true",
            ],
            None
        ),
        "[1,\"hi\",true]\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq", "-n", "-c", "--arg", "k", "v", "--args", "args", "a", "b",
            ],
            None
        ),
        "{\"k\":\"v\",\"positional\":[\"a\",\"b\"]}\n"
    );

    // 8. YAML non-finite float keys in `JsonWriter::write_tree` preserve distinct names.
    let sb =
        stury::model::cst::SourceBuf::from_utf8(b".nan: 1\n.inf: 2\n-.inf: 3\nnull: 4\n".to_vec())
            .unwrap();
    let tree = stury::formats::yaml::cst::parse_yaml_cst(sb).unwrap();
    let (tape, _, _) = stury::formats::yaml::cst::project_yaml_tape(&tree).unwrap();
    let mut jw =
        stury::formats::json::write::JsonWriter::new(stury::model::format::FormatId::Json, {
            let mut __o = stury::model::write::WriteOptions::default();
            __o.compact = true;
            __o
        })
        .unwrap();
    let mut json_out = Vec::new();
    stury::model::write::FormatWriter::write_tree(&mut jw, &tape, None, &mut json_out).unwrap();
    assert_eq!(
        std::str::from_utf8(&json_out).unwrap(),
        "{\"NaN\":1,\"Infinity\":2,\"-Infinity\":3,\"null\":4}\n"
    );
}

#[test]
fn cli_jq_stream_null_input_and_fused_fromstream() {
    let arr = br#"[{"a":1,"b":"x"},{"a":2,"b":[3,4]}]"#;
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "-n",
                "--stream",
                "fromstream(1|truncate_stream(inputs))",
            ],
            Some(arr)
        ),
        "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":[3,4]}\n"
    );

    // Depth 2 truncation and empty-array emission parity with jq 1.8.2.
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "-n",
                "--stream",
                "fromstream( 2 | truncate_stream( inputs ) )",
            ],
            Some(br#"[[{"a":1},{"a":2}],[{"b":3}]]"#)
        ),
        "{\"a\":1}\n{\"a\":2}\n{\"b\":3}\n"
    );

    assert_eq!(
        cli_expect(
            &[
                "--jq",
                "-c",
                "-n",
                "-e",
                "--stream",
                "fromstream(1|truncate_stream(inputs))",
            ],
            Some(b"[]\n"),
            4
        )
        .0,
        ""
    );

    assert_eq!(
        cli_ok(
            &["--jq", "-c", "-n", "--stream", "fromstream(inputs)"],
            Some(b"42\n")
        ),
        "42\n"
    );

    // Non-fused `-n --stream` with `inputs`, `input`, piped `fromstream`, and `-s`.
    assert_eq!(
        cli_ok(
            &["--jq", "-c", "-n", "--stream", "[inputs]"],
            Some(b"{\"a\":1,\"b\":[2,3]}\n")
        ),
        "[[[\"a\"],1],[[\"b\",0],2],[[\"b\",1],3],[[\"b\",1]],[[\"b\"]]]\n"
    );

    assert_eq!(
        cli_ok(
            &["--jq", "-c", "-n", "--stream", "input"],
            Some(b"{\"a\":1,\"b\":2}\n")
        ),
        "[[\"a\"],1]\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "-n",
                "--stream",
                "fromstream(1|truncate_stream(inputs)) | .a",
            ],
            Some(arr)
        ),
        "1\n2\n"
    );

    assert_eq!(
        cli_ok(
            &["--jq", "-c", "--stream", "[., inputs]"],
            Some(b"{\"a\":1,\"b\":2}\n")
        ),
        "[[[\"a\"],1],[[\"b\"],2],[[\"b\"]]]\n"
    );
}

#[test]
fn cli_streaming_validate_nonroot_tape_pretty_incremental_lines_and_table_jq() {
    let dir = TempDir::new("m1m2-perf-bugs");

    // 1. Streaming `stury validate` for CSV, TSV, and Parquet (valid + malformed + --max-memory).
    let csv_ok = dir.write("ok.csv", "id,name,val\n1,alice,10\n2,bob,20\n");
    let tsv_ok = dir.write("ok.tsv", "id\tname\tval\n1\talice\t10\n2\tbob\t20\n");
    let csv_bad = dir.write("bad.csv", "id,name\n1,alice\n2,bob,extra\n");
    let pq_ok = dir.path("ok.parquet");
    std::fs::write(
        &pq_ok,
        &cli_ok_raw(
            &[
                "--sql",
                "--to",
                "parquet",
                "SELECT * FROM input",
                csv_ok.to_str().unwrap(),
            ],
            None,
        )
        .stdout,
    )
    .unwrap();

    for p in [&csv_ok, &tsv_ok, &pq_ok] {
        cli_ok_raw(
            &["validate", "--max-memory", "67108864", p.to_str().unwrap()],
            None,
        );
    }
    cli_err(&["validate", csv_bad.to_str().unwrap()], None);
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "select(.id == 2) | .name",
                pq_ok.to_str().unwrap(),
            ],
            None
        ),
        "\"bob\"\n"
    );

    // 2. Incremental line counting in `for_each_json_doc` matches exact 1-based line numbers
    //    across blank lines, multi-line objects, and many concatenated docs.
    let mut multi = String::from("{\"i\":0}\n\n{\n  \"i\": 1\n}\n");
    for i in 2..600 {
        multi.push_str(&format!("{{\"i\":{i}}}\n"));
    }
    let ln_text = cli_ok(
        &["--jq", "-c", "[.i, input_line_number]"],
        Some(multi.as_bytes()),
    );
    let lines: Vec<&str> = ln_text.lines().collect();
    assert_eq!(lines.len(), 600);
    assert_eq!(lines[0], "[0,1]");
    assert_eq!(lines[1], "[1,3]");
    assert_eq!(lines[2], "[2,6]");
    assert_eq!(lines[599], "[599,603]");

    // 3. Non-root TreeNode streaming via `write_tape_json_at` under pretty-print, -S, -r, --raw-output0.
    let nested = br#"{"items":[{"b":1,"a":"hi"},{"b":2,"a":"ok"}]}"#;
    assert_eq!(
        cli_ok(&["--jq", "-S", ".items[]"], Some(nested)),
        "{\n  \"a\": \"hi\",\n  \"b\": 1\n}\n{\n  \"a\": \"ok\",\n  \"b\": 2\n}\n"
    );
    assert_eq!(
        cli_ok(&["--jq", "-r", ".items[].a"], Some(nested)),
        "hi\nok\n"
    );

    // 4. CLI `run_jq` on CSV / TSV / Parquet routed through `query_jq_table_into_json` with full parity.
    let (jq_csv_out, jq_csv_err) = cli_expect(
        &[
            "--jq",
            "--explain-analyze",
            "-c",
            "select(.id > 1) | {name, doubled: (.val * 2)}",
            csv_ok.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert_eq!(jq_csv_out, "{\"name\":\"bob\",\"doubled\":40}\n");
    assert!(
        jq_csv_err.as_str().contains("route=hybrid-columnar-prefix"),
        "expected tabular CSV jq to take hybrid-columnar-prefix route, got stderr:\n{}",
        jq_csv_err.as_str()
    );

    let (jq_tsv_nd_out, jq_tsv_nd_err) = cli_expect(
        &[
            "--jq",
            "--explain-analyze",
            "--to",
            "ndjson",
            ".name",
            tsv_ok.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert_eq!(jq_tsv_nd_out, "\"alice\"\n\"bob\"\n");
    assert!(
        jq_tsv_nd_err
            .as_str()
            .contains("route=hybrid-columnar-prefix"),
        "expected tabular TSV jq to take hybrid-columnar-prefix route, got stderr:\n{}",
        jq_tsv_nd_err.as_str()
    );

    // `-e` exit status on empty filter output over CSV must return exit code 4.
    cli_expect_raw(
        &[
            "--jq",
            "-c",
            "-e",
            "select(.id > 99)",
            csv_ok.to_str().unwrap(),
        ],
        None,
        4,
    );

    // Non-compatible CLI hooks (`--argjson`, `$ARGS`, `--with`, `input_line_number`) still fall
    // back cleanly to jq-vm with exact parity.
    let (jq_csv_arg_out, jq_csv_arg_err) = cli_expect(
        &[
            "--jq",
            "--explain-analyze",
            "-c",
            "--argjson",
            "k",
            "5",
            "[input_line_number, .val + $k]",
            csv_ok.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert_eq!(jq_csv_arg_out, "[1,15]\n[2,25]\n");
    assert!(
        jq_csv_arg_err.as_str().contains("route=jq-vm"),
        "expected CLI-hook query to fall back to jq-vm, got stderr:\n{}",
        jq_csv_arg_err.as_str()
    );

    let (jq_csv_arg_only_out, jq_csv_arg_only_err) = cli_expect(
        &[
            "--jq",
            "--explain-analyze",
            "-c",
            "--argjson",
            "k",
            "5",
            "{name, shifted: (.val + $k)}",
            csv_ok.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert_eq!(
        jq_csv_arg_only_out,
        "{\"name\":\"alice\",\"shifted\":15}\n{\"name\":\"bob\",\"shifted\":25}\n"
    );
    assert!(
        jq_csv_arg_only_err.as_str().contains("route=jq-vm"),
        "expected $k LoadGlobal query to fall back to jq-vm, got stderr:\n{}",
        jq_csv_arg_only_err.as_str()
    );

    let (jq_csv_with_out, jq_csv_with_err) = cli_expect(
        &[
            "--jq",
            "--explain-analyze",
            "-c",
            "--with",
            &format!("other={}", csv_ok.to_str().unwrap()),
            "{name, n: ($other | length)}",
            csv_ok.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert_eq!(
        jq_csv_with_out,
        "{\"name\":\"alice\",\"n\":2}\n{\"name\":\"bob\",\"n\":2}\n"
    );
    assert!(
        jq_csv_with_err.as_str().contains("route=jq-vm"),
        "expected --with query to fall back to jq-vm, got stderr:\n{}",
        jq_csv_with_err.as_str()
    );

    // Parquet `--jq --explain-analyze -c` routes through hybrid-columnar-prefix and emits compact JSON.
    let (jq_pq_hybrid_out, jq_pq_hybrid_err) = cli_expect(
        &[
            "--jq",
            "--explain-analyze",
            "-c",
            "select(.id > 1) | {name}",
            pq_ok.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert_eq!(jq_pq_hybrid_out, "{\"name\":\"bob\"}\n");
    assert!(
        jq_pq_hybrid_err
            .as_str()
            .contains("route=hybrid-columnar-prefix"),
        "expected tabular Parquet jq to take hybrid-columnar-prefix route, got stderr:\n{}",
        jq_pq_hybrid_err.as_str()
    );

    assert!(
        !cli_ok(&["--jq", "-c", ".", pq_ok.to_str().unwrap()], None)
            .trim()
            .is_empty()
    );
}

#[test]
fn cli_all_formats_query_convert_and_sniff() {
    let dir = TempDir::new("all-formats");

    // TOML: jq, sq, validate, fmt --to json, and stdin auto-sniffing.
    let toml_src = "[server]\nhost = \"localhost\"\nport = 8080\n";
    let toml_file = dir.write("cfg.toml", toml_src);
    assert_eq!(
        cli_ok(
            &["--jq", "-c", ".server.port", toml_file.to_str().unwrap()],
            None
        ),
        "8080\n"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "input.server.host",
                toml_file.to_str().unwrap(),
            ],
            None
        ),
        "\"localhost\"\n"
    );

    cli_ok_raw(&["validate", toml_file.to_str().unwrap()], None);

    assert_eq!(
        cli_ok(&["--jq", "-c", ".server.port"], Some(toml_src.as_bytes())),
        "8080\n"
    );

    // HCL: jq, validate, fmt --to json.
    let hcl_file = dir.write("main.hcl", "region = \"us-east-1\"\nreplicas = 3\n");
    assert_eq!(
        cli_ok(
            &["--jq", "-c", ".replicas", hcl_file.to_str().unwrap()],
            None
        ),
        "3\n"
    );
    cli_expect_raw(&["validate", hcl_file.to_str().unwrap()], None, 0);

    // HTML5: WHATWG tolerant parsing (unclosed <p>, void <br>/<img> that strict XML rejects) + stdin sniff.
    let html_src = "<!DOCTYPE html><html><body><div class=\"card\"><p>hello<br><img src=\"a.png\"><p>world</div></body></html>";
    assert_eq!(
        cli_ok(
            &["--from", "html", "--css", "p text{}"],
            Some(html_src.as_bytes())
        ),
        "hello\nworld\n"
    );

    assert_eq!(
        cli_ok(&["--css", "div.card p text{}"], Some(html_src.as_bytes())),
        "hello\nworld\n"
    );

    // INI: jq, validate, fmt --to json.
    let ini_file = dir.write("app.ini", "[db]\nhost = pg.local\nport = 5432\n");
    assert_eq!(
        cli_ok(
            &["--jq", "-r", ".db.host", ini_file.to_str().unwrap()],
            None
        ),
        "pg.local\n"
    );
    cli_expect_raw(&["validate", ini_file.to_str().unwrap()], None, 0);

    // Dotenv: `.env` basename auto-detection without `--from`.
    let env_file = dir.write(".env", "APP_ENV=prod\nPORT=9000\n");
    assert_eq!(
        cli_ok(
            &["--jq", "-r", ".APP_ENV", env_file.to_str().unwrap()],
            None
        ),
        "prod\n"
    );
    cli_expect_raw(&["validate", env_file.to_str().unwrap()], None, 0);

    // Java Properties: jq, validate, fmt --to json.
    let prop_file = dir.write(
        "app.properties",
        "service.name = billing\nservice.port = 7070\n",
    );
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-r",
                ".\"service.name\"",
                prop_file.to_str().unwrap(),
            ],
            None
        ),
        "billing\n"
    );
    cli_expect_raw(&["validate", prop_file.to_str().unwrap()], None, 0);

    // Lua table: jq, validate, fmt --to json.
    let lua_file = dir.write("cfg.lua", "return { name = \"stury\", workers = 4 }\n");
    assert_eq!(
        cli_ok(
            &["--jq", "-c", ".workers", lua_file.to_str().unwrap()],
            None
        ),
        "4\n"
    );
    cli_expect_raw(&["validate", lua_file.to_str().unwrap()], None, 0);

    // CBOR: JSON -> CBOR -> NDJSON + jq + validate.
    let cbor_bytes = cli_ok_raw(
        &["fmt", "--from", "json", "--to", "cbor"],
        Some(b"{\"k\":\"v\",\"n\":42}"),
    )
    .stdout;
    assert!(!cbor_bytes.is_empty());

    assert_eq!(
        cli_ok(
            &["fmt", "--from", "cbor", "--to", "ndjson"],
            Some(&cbor_bytes)
        )
        .trim(),
        "{\"k\":\"v\",\"n\":42}"
    );

    assert_eq!(
        cli_ok(&["--jq", "-c", "--from", "cbor", ".n"], Some(&cbor_bytes)),
        "42\n"
    );
    cli_expect_raw(&["validate", "--from", "cbor"], Some(&cbor_bytes), 0);

    // MessagePack: JSON -> MsgPack -> JSON + jq + validate.
    let mp_bytes = cli_ok_raw(
        &["fmt", "--from", "json", "--to", "msgpack"],
        Some(b"{\"flag\":true,\"score\":99}"),
    )
    .stdout;
    assert_eq!(
        cli_ok(
            &["--jq", "-c", "--from", "msgpack", ".score"],
            Some(&mp_bytes)
        ),
        "99\n"
    );
    cli_expect_raw(&["validate", "--from", "msgpack"], Some(&mp_bytes), 0);

    // Tabular seed CSV -> Arrow IPC, XLSX, ODS -> query via --sql, --jq, --sq, validate, fmt.
    let csv_file = dir.write(
        "sales.csv",
        "id,name,amt\n1,alice,10\n2,bob,25\n3,carol,15\n",
    );

    // Arrow IPC round-trip + SQL + jq + stdin magic sniff (`ARROW1`).
    let arrow_out = run_cli(
        &[
            "--sql",
            "--to",
            "arrow",
            "SELECT * FROM _",
            csv_file.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&arrow_out), 0, "stderr: {}", stderr_str(&arrow_out));
    let arrow_file = dir.write("sales.arrow", &arrow_out.stdout);
    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "--to",
                "csv",
                "SELECT name, amt FROM _ WHERE amt >= 15 ORDER BY id",
                arrow_file.to_str().unwrap(),
            ],
            None
        ),
        "name,amt\nbob,25\ncarol,15\n"
    );

    assert_eq!(
        cli_ok(
            &["--sql", "-c", "SELECT SUM(amt) AS total FROM _"],
            Some(&arrow_out.stdout)
        ),
        "{\"total\":50}\n"
    );
    cli_expect_raw(&["validate", arrow_file.to_str().unwrap()], None, 0);

    // XLSX & ODS round-trip + SQL + fmt --to csv / --to json + jq + validate.
    for (ext, fmt_name) in [("xlsx", "xlsx"), ("ods", "ods")] {
        let sheet_file = dir.write(
            &format!("sales.{ext}"),
            &cli_ok_raw(
                &[
                    "--sql",
                    "--to",
                    fmt_name,
                    "SELECT * FROM _",
                    csv_file.to_str().unwrap(),
                ],
                None,
            )
            .stdout,
        );

        assert_eq!(
            cli_ok(
                &[
                    "--sql",
                    "--to",
                    "csv",
                    "SELECT name FROM _ WHERE amt > 12 ORDER BY id",
                    sheet_file.to_str().unwrap(),
                ],
                None
            ),
            "name\nbob\ncarol\n"
        );

        assert!(
            cli_ok(&["fmt", "--to", "csv", sheet_file.to_str().unwrap()], None).contains("alice")
        );

        assert!(
            cli_ok(
                &["fmt", "-c", "--to", "json", sheet_file.to_str().unwrap()],
                None
            )
            .contains("\"bob\"")
        );

        cli_expect_raw(&["validate", sheet_file.to_str().unwrap()], None, 0);
    }
}

#[test]
fn cli_lossless_edit_all_cst_formats() {
    let dir = TempDir::new("cst-edit-all");
    let cases: &[(&str, &str, &str, &str, &str)] = &[
        (
            "cfg.toml",
            "# keep header\n[server]\nport = 8080 # keep inline\n",
            ".server.port = 9090",
            "# keep header",
            "9090",
        ),
        (
            "main.hcl",
            "# hcl comment\nreplicas = 2\n",
            ".replicas = 5",
            "# hcl comment",
            "5",
        ),
        (
            "app.ini",
            "; ini comment\n[db]\nport = 5432\n",
            ".db.port = \"5433\"",
            "; ini comment",
            "5433",
        ),
        (
            ".env",
            "# env comment\nPORT=3000\n",
            ".PORT = \"4000\"",
            "# env comment",
            "4000",
        ),
        (
            "app.properties",
            "# prop comment\nport = 7000\n",
            ".port = \"7001\"",
            "# prop comment",
            "7001",
        ),
        (
            "cfg.lua",
            "-- lua comment\nreturn { workers = 2 }\n",
            ".workers = 8",
            "-- lua comment",
            "8",
        ),
    ];

    for &(fname, src, expr, comment, updated) in cases {
        let p = dir.write(fname, src);
        let rendered = cli_ok(&["edit", expr, p.to_str().unwrap()], None);
        assert!(
            rendered.contains(comment),
            "{fname} lost comment:\n{rendered}"
        );
        assert!(
            rendered.contains(updated),
            "{fname} missing edit:\n{rendered}"
        );

        // `--check` reports dirty (exit 1), then `-i` applies cleanly and re-checking reports clean (exit 0).
        cli_expect_raw(&["edit", "--check", expr, p.to_str().unwrap()], None, 1);

        cli_ok_raw(&["edit", "-i", expr, p.to_str().unwrap()], None);
        let on_disk = fs::read_to_string(&p).expect("read edited file");
        assert!(on_disk.contains(comment) && on_disk.contains(updated));

        cli_ok_raw(&["edit", "--check", expr, p.to_str().unwrap()], None);
    }
}

#[test]
fn cli_diff_and_merge_subcommands() {
    let dir = TempDir::new("diff-merge");

    // 1. Semantic diff: equal -> exit 0, different -> exit 1, cross-format JSON vs YAML.
    let j1 = dir.write("old.json", "{\"a\":1,\"b\":2}\n");
    let j2 = dir.write("new.json", "{\"a\":1,\"b\":3,\"c\":4}\n");
    let y1 = dir.write("old.yaml", "a: 1\nb: 2\n");

    assert!(cli_ok(&["diff", j1.to_str().unwrap(), y1.to_str().unwrap()], None).is_empty());

    let diff_txt = cli_expect(
        &["diff", j1.to_str().unwrap(), j2.to_str().unwrap()],
        None,
        1,
    )
    .0;
    assert!(
        diff_txt.contains("/b") && diff_txt.contains("/c"),
        "{diff_txt}"
    );

    // 1b. Tape fast-path removals resolve old values via RFC 6901 pointers (incl. escaped keys & arrays).
    let r_old = dir.write(
        "rem_old.json",
        "{\"a/b~c\":{\"arr\":[10,20,30]},\"keep\":1}\n",
    );
    let r_new = dir.write("rem_new.json", "{\"a/b~c\":{\"arr\":[10,30]}}\n");
    let r_txt_s = cli_expect(
        &["diff", r_old.to_str().unwrap(), r_new.to_str().unwrap()],
        None,
        1,
    )
    .0;
    assert!(
        r_txt_s.contains("- /keep: 1") && r_txt_s.contains("- /a~1b~0c/arr/1: 20"),
        "expected tape-resolved old values in text diff:\n{r_txt_s}"
    );
    let r_json_s = cli_expect(
        &[
            "diff",
            "--to",
            "json",
            r_old.to_str().unwrap(),
            r_new.to_str().unwrap(),
        ],
        None,
        1,
    )
    .0;
    assert!(
        r_json_s.contains("\"old_value\":1") && r_json_s.contains("\"old_value\":20"),
        "expected old_value in --to json diff:\n{r_json_s}"
    );

    // 2. `--emit-patch`: valid RFC 6902 JSON Patch that round-trips through `stury edit`.
    let patch_json = cli_expect(
        &[
            "diff",
            "--emit-patch",
            j1.to_str().unwrap(),
            j2.to_str().unwrap(),
        ],
        None,
        1,
    )
    .0;
    assert!(patch_json.trim().starts_with('['), "{patch_json}");

    let patched_file = dir.write(
        "patched.json",
        &cli_ok_raw(&["edit", patch_json.trim(), j1.to_str().unwrap()], None).stdout,
    );
    cli_ok_raw(
        &["diff", patched_file.to_str().unwrap(), j2.to_str().unwrap()],
        None,
    );

    // 3. Columnar `--key` diff on CSV.
    let c1 = dir.write(
        "left.csv",
        "id,name,val\n1,alice,10\n2,bob,20\n3,carol,30\n",
    );
    let c2 = dir.write(
        "right.csv",
        "id,name,val\n1,alice,10\n2,bob,99\n4,dave,40\n",
    );
    let cjson = cli_expect(
        &[
            "diff",
            "--key",
            "id",
            c1.to_str().unwrap(),
            c2.to_str().unwrap(),
        ],
        None,
        1,
    )
    .0;
    assert!(
        cjson.contains("\"added\":[2]") && cjson.contains("\"removed\":[2]"),
        "{cjson}"
    );
    assert!(
        cjson.contains("\"changed_columns\":[\"val\"]") && cjson.contains("\"unchanged\":1"),
        "{cjson}"
    );

    cli_ok_raw(
        &[
            "diff",
            "--key",
            "id",
            c1.to_str().unwrap(),
            c1.to_str().unwrap(),
        ],
        None,
    );

    // 4. Lossless 3-way CST `stury merge`: clean merge preserves comments on TOML & JSONC.
    let base_t = dir.write("base.toml", "# cfg\na = 1\nb = 2\n");
    let ours_t = dir.write("ours.toml", "# cfg\na = 10 # ours edit\nb = 2\n");
    let theirs_t = dir.write("theirs.toml", "# cfg\na = 1\nb = 20\n");
    let merged = cli_ok(
        &[
            "merge",
            base_t.to_str().unwrap(),
            ours_t.to_str().unwrap(),
            theirs_t.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        merged.contains("# cfg") && merged.contains("# ours edit"),
        "{merged}"
    );
    assert!(
        merged.contains("a = 10") && merged.contains("b = 20"),
        "{merged}"
    );

    // 5. Conflicting merge strategies: strict (exit 1), ours (exit 0), theirs (exit 0), conflict-markers (exit 1).
    let base_j = dir.write("base.jsonc", "{\n  // keep\n  \"x\": 1\n}\n");
    let ours_j = dir.write("ours.jsonc", "{\n  // keep\n  \"x\": 2\n}\n");
    let theirs_j = dir.write("theirs.jsonc", "{\n  // keep\n  \"x\": 3\n}\n");

    let m_strict = cli_err_code(
        &[
            "merge",
            "--strategy",
            "strict",
            base_j.to_str().unwrap(),
            ours_j.to_str().unwrap(),
            theirs_j.to_str().unwrap(),
        ],
        None,
        1,
    );
    assert!(
        m_strict.as_str().contains("conflict"),
        "stderr: {}",
        m_strict.as_str()
    );

    let m_ours = cli_ok(
        &[
            "merge",
            "--strategy",
            "ours",
            base_j.to_str().unwrap(),
            ours_j.to_str().unwrap(),
            theirs_j.to_str().unwrap(),
        ],
        None,
    );
    assert!(m_ours.contains("// keep") && m_ours.contains("\"x\": 2"));

    let m_theirs = cli_ok(
        &[
            "merge",
            "--strategy",
            "theirs",
            base_j.to_str().unwrap(),
            ours_j.to_str().unwrap(),
            theirs_j.to_str().unwrap(),
        ],
        None,
    );
    assert!(m_theirs.contains("// keep") && m_theirs.contains("\"x\": 3"));

    let mark_out = cli_expect(
        &[
            "merge",
            "--strategy",
            "conflict-markers",
            base_j.to_str().unwrap(),
            ours_j.to_str().unwrap(),
            theirs_j.to_str().unwrap(),
        ],
        None,
        1,
    )
    .0;
    assert!(
        mark_out.contains("<<<<<<<")
            && mark_out.contains("=======")
            && mark_out.contains(">>>>>>>"),
        "{mark_out}"
    );
}

#[test]
fn cli_facts_policy_preserve_drop_strict() {
    let dir = TempDir::new("facts-policy");
    let y_comment = dir.write("with_comment.yaml", "# top comment\na: 1\n");
    let y_plain = dir.write("plain.yaml", "a: 1\n");
    let jc_comment = dir.write("c.jsonc", "{\n  // note\n  \"a\": 1\n}\n");

    let keep = cli_ok(
        &[
            "fmt",
            "--facts-policy",
            "preserve",
            "--to",
            "yaml",
            y_comment.to_str().unwrap(),
        ],
        None,
    );
    assert!(keep.as_str().contains("# top comment"), "{}", keep.as_str());

    let drop_y = cli_ok(
        &[
            "fmt",
            "--facts-policy",
            "drop",
            "--to",
            "yaml",
            y_comment.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        !drop_y.as_str().contains("# top comment"),
        "{}",
        drop_y.as_str()
    );

    assert_eq!(
        cli_ok(
            &[
                "fmt",
                "--facts-policy",
                "drop",
                "--to",
                "json",
                "-c",
                y_comment.to_str().unwrap(),
            ],
            None
        ),
        "{\"a\":1}\n"
    );

    let strict_fail = run_cli(
        &[
            "fmt",
            "--facts-policy",
            "strict",
            "--to",
            "json",
            y_comment.to_str().unwrap(),
        ],
        None,
    );
    assert_ne!(
        code_of(&strict_fail),
        0,
        "strict should reject dropped comment"
    );
    assert!(
        stderr_str(&strict_fail).contains("--facts-policy strict"),
        "{}",
        stderr_str(&strict_fail)
    );

    cli_ok_raw(
        &[
            "fmt",
            "--facts-policy",
            "strict",
            "--to",
            "yaml",
            y_plain.to_str().unwrap(),
        ],
        None,
    );

    let plain_json = dir.write("plain.json", "{\"a\":1}\n");
    assert_eq!(
        cli_ok(
            &[
                "fmt",
                "--facts-policy",
                "strict",
                "--to",
                "json",
                "-c",
                plain_json.to_str().unwrap(),
            ],
            None
        ),
        "{\"a\":1}\n"
    );

    let edit_strict = run_cli(
        &[
            "edit",
            "--facts-policy",
            "strict",
            "--to",
            "json",
            ".a = 2",
            jc_comment.to_str().unwrap(),
        ],
        None,
    );
    assert_ne!(
        code_of(&edit_strict),
        0,
        "edit strict should reject dropped JSONC comment"
    );
    assert!(
        stderr_str(&edit_strict).contains("--facts-policy strict"),
        "{}",
        stderr_str(&edit_strict)
    );
}

#[test]
fn ndjson_large_u64_table_conversion_and_tsv_error_format() {
    use stury::{FormatId, WriteOptions};

    let ndjson = b"{\"a\":18446744073709551615}\n{\"a\":1}\n";
    let wo = WriteOptions::default();

    let csv = stury::convert(ndjson, FormatId::Ndjson, FormatId::Csv, &wo).expect("ndjson->csv");
    assert_eq!(
        std::str::from_utf8(&csv).unwrap(),
        "a\n18446744073709551615\n1\n"
    );

    for target in [
        FormatId::Parquet,
        FormatId::ArrowIpc,
        FormatId::Xlsx,
        FormatId::Ods,
    ] {
        let out = stury::convert(ndjson, FormatId::Ndjson, target, &wo)
            .unwrap_or_else(|e| panic!("ndjson->{target}: {e}"));
        stury::validate(&out, target).unwrap_or_else(|e| panic!("validate {target}: {e}"));
        if matches!(target, FormatId::Parquet | FormatId::ArrowIpc) {
            let round = stury::convert(&out, target, FormatId::Csv, &wo).expect("roundtrip csv");
            assert_eq!(
                std::str::from_utf8(&round).unwrap(),
                "a\n18446744073709551615\n1\n",
                "roundtrip via {target}"
            );
        }
    }

    let tsv_err = stury::validate(b"a\tb\n\"unterminated", FormatId::Tsv).unwrap_err();
    assert_eq!(tsv_err.format(), Some(FormatId::Tsv));
}

#[test]
fn facts_policy_refuse_enforced_across_tree_writers_and_tree_to_batch() {
    use stury::formats::dispatch::{ReadOptions, with_doc_tape};
    use stury::formats::make_tree_writer;
    use stury::model::SourceError;
    use stury::{FactsPolicy, FormatId, WriteOptions};

    let refuse = {
        let mut __o = WriteOptions::default();
        __o.facts_policy = FactsPolicy::Refuse;
        __o
    };

    assert!(
        stury::convert(b"# cmt\na = 1\n", FormatId::Toml, FormatId::Csv, &refuse).is_err(),
        "Toml(comment) -> Csv under FactsPolicy::Refuse must fail"
    );
    assert!(
        stury::convert(b"# cmt\na: 1\n", FormatId::Yaml, FormatId::Parquet, &refuse).is_err(),
        "Yaml(comment) -> Parquet under FactsPolicy::Refuse must fail"
    );

    // Direct make_tree_writer enforces FactsPolicy::Refuse across all tree writers.
    let ro = {
        let mut __o = ReadOptions::default();
        __o.preserve_facts = true;
        __o
    };
    for target in [
        FormatId::Json,
        FormatId::Ndjson,
        FormatId::Cbor,
        FormatId::MsgPack,
    ] {
        let res =
            with_doc_tape::<(), SourceError>(b"# cmt\na = 1\n", FormatId::Toml, &ro, |t, fa| {
                let mut w = make_tree_writer(target, refuse.clone()).unwrap();
                let mut out = Vec::new();
                assert!(
                    w.write_tree(t, fa, &mut out).is_err(),
                    "direct make_tree_writer({target}) must refuse dropped comments"
                );
                Ok(())
            });
        assert!(res.is_ok());
    }

    // Native comment targets still succeed when comments are supported.
    with_doc_tape::<(), SourceError>(b"# cmt\na = 1\n", FormatId::Toml, &ro, |t, fa| {
        let mut w = make_tree_writer(FormatId::Toml, refuse.clone()).unwrap();
        let mut out = Vec::new();
        w.write_tree(t, fa, &mut out).unwrap();
        w.finish(&mut out).unwrap();
        assert!(std::str::from_utf8(&out).unwrap().contains("# cmt"));
        Ok(())
    })
    .unwrap();
}

#[test]
fn cli_fmt_tabular_streaming_and_typed_scalar_tables() {
    let dir = TempDir::new("fmt-tabular");
    let csv_bytes = "id,name,amt\n1,alice,10\n2,bob,20\n";
    let csv_f = dir.write("sales.csv", csv_bytes);

    // 1. Streaming CSV -> Parquet -> CSV preserves exact tabular output.
    let pq_f = dir.write(
        "sales.parquet",
        &cli_ok_raw(&["fmt", "--to", "parquet", csv_f.to_str().unwrap()], None).stdout,
    );
    assert_eq!(
        cli_ok(&["fmt", "--to", "csv", pq_f.to_str().unwrap()], None),
        csv_bytes
    );

    // 2. XLSX & ODS -> CSV route through native READ_TABLE, never JSON blob.
    for (ext, fmt_name) in [("xlsx", "xlsx"), ("ods", "ods")] {
        let sh_f = dir.write(
            &format!("sales.{ext}"),
            &cli_ok_raw(&["fmt", "--to", fmt_name, csv_f.to_str().unwrap()], None).stdout,
        );
        assert_eq!(
            cli_ok(&["fmt", "--to", "csv", sh_f.to_str().unwrap()], None),
            csv_bytes,
            "{ext} -> csv corrupted"
        );
    }

    // 3. JSON array -> Parquet/Arrow/Xlsx/Ods via fmt, --jq, and --sq preserves real column types.
    let rows_f = dir.write(
        "rows.json",
        r#"[{"id":1,"name":"alice"},{"id":2,"name":"bob"}]"#,
    );
    for (ext, target) in [
        ("parquet", "parquet"),
        ("arrow", "arrow"),
        ("xlsx", "xlsx"),
        ("ods", "ods"),
    ] {
        let out_f = dir.write(
            &format!("fmt_rows.{ext}"),
            &cli_ok_raw(&["fmt", "--to", target, rows_f.to_str().unwrap()], None).stdout,
        );
        assert_eq!(
            cli_ok(
                &[
                    "--sql",
                    "SELECT id, name FROM _ ORDER BY id",
                    "--to",
                    "csv",
                    out_f.to_str().unwrap(),
                ],
                None
            ),
            "id,name\n1,alice\n2,bob\n",
            "fmt->{target}"
        );

        let jq_f = dir.write(
            &format!("jq_rows.{ext}"),
            &cli_ok_raw(
                &["--jq", "--to", target, ".[]", rows_f.to_str().unwrap()],
                None,
            )
            .stdout,
        );
        assert_eq!(
            cli_ok(
                &[
                    "--sql",
                    "SELECT id, name FROM _ ORDER BY id",
                    "--to",
                    "csv",
                    jq_f.to_str().unwrap(),
                ],
                None
            ),
            "id,name\n1,alice\n2,bob\n",
            "jq->{target}"
        );
    }
}

#[test]
fn cli_facts_policy_multi_doc_guard_and_multi_doc_diff() {
    let dir = TempDir::new("multidoc-guards");
    let nd1 = dir.write("a.ndjson", "{\"a\":1}\n{\"a\":2}\n");
    let nd2 = dir.write("b.ndjson", "{\"a\":1}\n{\"a\":3}\n");

    // 1. MULTI_DOC guard rejects single-doc non-JSON targets uniformly, while `--to json` wraps into an array.
    for policy in ["preserve", "drop", "strict"] {
        cli_err(
            &[
                "fmt",
                "--facts-policy",
                policy,
                "--from",
                "ndjson",
                "--to",
                "toml",
                nd1.to_str().unwrap(),
            ],
            None,
        );

        assert_eq!(
            cli_ok(
                &[
                    "fmt",
                    "-c",
                    "--facts-policy",
                    policy,
                    "--from",
                    "ndjson",
                    "--to",
                    "json",
                    nd1.to_str().unwrap(),
                ],
                None
            ),
            "[{\"a\":1},{\"a\":2}]\n"
        );
    }

    // 2. --facts-policy strict rejects TOML comments -> CSV.
    let toml_cmt = dir.write("cmt.toml", "# header\na = 1\n");
    let strict_csv = cli_err_code(
        &[
            "fmt",
            "--facts-policy",
            "strict",
            "--to",
            "csv",
            toml_cmt.to_str().unwrap(),
        ],
        None,
        5,
    );
    assert!(
        strict_csv.as_str().contains("--facts-policy strict"),
        "{}",
        strict_csv.as_str()
    );

    // 3. Multi-doc `stury diff` works on NDJSON, YAML, RFC 7464, CBOR, and MsgPack.
    let nd_diff = cli_expect(
        &["diff", nd1.to_str().unwrap(), nd2.to_str().unwrap()],
        None,
        1,
    )
    .0;
    assert!(nd_diff.as_str().contains("/1/a"), "{}", nd_diff.as_str());

    let nd_patch = cli_expect(
        &[
            "diff",
            "--emit-patch",
            nd1.to_str().unwrap(),
            nd2.to_str().unwrap(),
        ],
        None,
        1,
    )
    .0;
    assert!(
        nd_patch.as_str().contains("\"/1/a\""),
        "{}",
        nd_patch.as_str()
    );

    cli_ok_raw(
        &["diff", nd1.to_str().unwrap(), nd1.to_str().unwrap()],
        None,
    );

    let y1 = dir.write("a.yaml", "---\na: 1\n---\nb: 2\n");
    let y2 = dir.write("b.yaml", "---\na: 1\n---\nb: 9\n");
    cli_expect_raw(
        &["diff", y1.to_str().unwrap(), y2.to_str().unwrap()],
        None,
        1,
    );

    let r1 = dir.write("a.json-seq", "\x1e{\"k\":1}\n\x1e{\"k\":2}\n");
    let r2 = dir.write("b.json-seq", "\x1e{\"k\":1}\n\x1e{\"k\":9}\n");
    cli_expect_raw(
        &[
            "diff",
            "--from",
            "json-seq",
            r1.to_str().unwrap(),
            r2.to_str().unwrap(),
        ],
        None,
        1,
    );

    for fmt_name in ["cbor", "msgpack"] {
        let b1 = run_cli(&["fmt", "--to", fmt_name, nd1.to_str().unwrap()], None);
        let b2 = run_cli(&["fmt", "--to", fmt_name, nd2.to_str().unwrap()], None);
        assert_eq!(code_of(&b1), 0);
        assert_eq!(code_of(&b2), 0);
        let f1 = dir.write(&format!("a.{fmt_name}"), &b1.stdout);
        let f2 = dir.write(&format!("b.{fmt_name}"), &b2.stdout);
        cli_expect_raw(
            &[
                "diff",
                "--from",
                fmt_name,
                f1.to_str().unwrap(),
                f2.to_str().unwrap(),
            ],
            None,
            1,
        );
    }

    // 4. `stury edit . --to yaml ed.xml` succeeds cleanly.
    let ed_xml = dir.write("ed.xml", "<root><a>1</a><b>hi</b></root>");
    let xml_yaml = cli_ok(
        &["edit", ".", "--to", "yaml", ed_xml.to_str().unwrap()],
        None,
    );
    assert!(xml_yaml.as_str().contains("hi"), "{}", xml_yaml.as_str());
}

#[test]
fn cli_html_css_raw_output_toml_jq_and_config_merge_add() {
    let dir = TempDir::new("html-toml-merge");

    // 1. `-r --from html --css` unwraps elements to raw text matching explicit `text{}`.
    let html = dir.write(
        "page.html",
        "<!doctype html><html><body><article class=\"card\"><h3>Service Card 00000</h3></article><article class=\"card\"><h3>Service Card 00001</h3></article></body></html>",
    );
    assert_eq!(
        cli_ok(
            &[
                "-r",
                "--from",
                "html",
                "--css",
                "article.card > h3",
                html.to_str().unwrap(),
            ],
            None
        ),
        "Service Card 00000\nService Card 00001\n"
    );

    let json_css = cli_ok(
        &[
            "--from",
            "html",
            "--css",
            "article.card > h3",
            html.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        json_css.as_str().contains("\"tag\": \"h3\""),
        "{}",
        json_css.as_str()
    );

    // 2. Zero-copy TOML `--jq -c` query.
    let toml_f = dir.write(
        "items.toml",
        "[[items]]\nname = \"alpha\"\nactive = true\n[[items]]\nname = \"beta\"\nactive = false\n[[items]]\nname = \"gamma\"\nactive = true\n",
    );
    assert_eq!(
        cli_ok(
            &[
                "--from",
                "toml",
                "--jq",
                "-c",
                ".items[] | select(.active) | .name",
                toml_f.to_str().unwrap(),
            ],
            None
        ),
        "\"alpha\"\n\"gamma\"\n"
    );

    // 3. `stury merge` adding keys on TOML & HCL via CLI.
    let bt = dir.write("b.toml", "a = 1\n");
    let ot = dir.write("o.toml", "a = 10\n");
    let tt = dir.write("t.toml", "a = 1\nc = 3\n");
    let mt = run_cli(
        &[
            "merge",
            bt.to_str().unwrap(),
            ot.to_str().unwrap(),
            tt.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&mt), 0, "toml merge stderr: {}", stderr_str(&mt));
    assert!(
        stdout_str(&mt).contains("a = 10") && stdout_str(&mt).contains("c = 3"),
        "{}",
        stdout_str(&mt)
    );

    let bh = dir.write("b.hcl", "a = 1\n");
    let oh = dir.write("o.hcl", "a = 10\n");
    let th = dir.write("t.hcl", "a = 1\nc = 3\n");
    let mh = run_cli(
        &[
            "merge",
            bh.to_str().unwrap(),
            oh.to_str().unwrap(),
            th.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&mh), 0, "hcl merge stderr: {}", stderr_str(&mh));
    assert!(
        stdout_str(&mh).contains("a = 10") && stdout_str(&mh).contains("c = 3"),
        "{}",
        stdout_str(&mh)
    );
}

#[test]
fn cli_strict_root_comments_toml_aot_merge_and_wide_uint_conversion() {
    let dir = TempDir::new("polish_cfg_ops");

    // 1. `--facts-policy strict --to toml|hcl` preserves root comments from Lua and JSONC.
    let lua_f = dir.write("root.lua", "-- leading comment\nreturn { a = 1 }\n");
    let jsonc_f = dir.write("root.jsonc", "// leading comment\n{\"a\": 1}\n");
    for src in [&lua_f, &jsonc_f] {
        for to in ["toml", "hcl"] {
            let s = cli_ok(
                &[
                    "fmt",
                    "--facts-policy",
                    "strict",
                    "--to",
                    to,
                    src.to_str().unwrap(),
                ],
                None,
            );
            assert!(
                s.contains("leading comment") && s.contains("a = 1"),
                "missing root comment in {to}:\n{s}"
            );
        }
    }

    // 2. `stury merge` on TOML `[[items]]` (keyed and unkeyed).
    let kb = dir.write("kb.toml", "[[items]]\nid = 1\nv = 10\n");
    let ko = dir.write("ko.toml", "[[items]]\nid = 1\nv = 20\n");
    let kt = dir.write("kt.toml", "[[items]]\nid = 1\nv = 10\nextra = 30\n");
    let kms = cli_ok(
        &[
            "merge",
            "--key",
            "id",
            kb.to_str().unwrap(),
            ko.to_str().unwrap(),
            kt.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        kms.contains("v = 20") && kms.contains("extra = 30"),
        "keyed merge output:\n{kms}"
    );

    let ub = dir.write("ub.toml", "root = 1\n[[items]]\na = 1\n");
    let uo = dir.write("uo.toml", "root = 2\n[[items]]\na = 1\n");
    let ut = dir.write("ut.toml", "root = 1\n[[items]]\na = 1\nb = 2\n");
    let ums = cli_ok(
        &[
            "merge",
            ub.to_str().unwrap(),
            uo.to_str().unwrap(),
            ut.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        ums.contains("root = 2") && ums.contains("a = 1") && ums.contains("b = 2"),
        "unkeyed merge output:\n{ums}"
    );

    // 3. JSON array mixing `u64 > i64::MAX` and `i64` converts losslessly to tabular targets.
    let u64_json = dir.write(
        "u64_arr.json",
        "[{\"a\":18446744073709551615},{\"a\":1},{\"a\":-5}]\n",
    );
    assert_eq!(
        cli_ok(&["fmt", "--to", "csv", u64_json.to_str().unwrap()], None),
        "a\n18446744073709551615\n1\n-5\n"
    );

    for target in ["parquet", "arrow", "xlsx", "ods"] {
        let out_file = dir.write(
            &format!("out.{target}"),
            &cli_ok_raw(&["fmt", "--to", target, u64_json.to_str().unwrap()], None).stdout,
        );
        let csv_out = cli_ok(&["fmt", "--to", "csv", out_file.to_str().unwrap()], None);
        if matches!(target, "parquet" | "arrow") {
            assert_eq!(
                csv_out, "a\n18446744073709551615\n1\n-5\n",
                "lossy {target} round-trip:\n{csv_out}"
            );
        } else {
            let lines: Vec<&str> = csv_out.lines().collect();
            assert_eq!(lines.len(), 4, "dropped rows in {target}:\n{csv_out}");
            assert_eq!(lines[0], "a");
            assert!(
                lines[1].starts_with("1844674407370955"),
                "bad u64 in {target}:\n{csv_out}"
            );
            assert_eq!(lines[2], "1");
            assert_eq!(lines[3], "-5");
        }
    }

    // Mixed `u64 > i64::MAX` + `f64` widens cleanly to float without dropping rows.
    let u64_f64_json = dir.write(
        "u64_f64.json",
        "[{\"a\":18446744073709551615},{\"a\":1.5}]\n",
    );
    let pq_f64 = dir.write(
        "u64_f64.parquet",
        &cli_ok_raw(
            &["fmt", "--to", "parquet", u64_f64_json.to_str().unwrap()],
            None,
        )
        .stdout,
    );
    let b2 = cli_ok(&["fmt", "--to", "csv", pq_f64.to_str().unwrap()], None);
    assert!(b2.contains("1.5"), "{}", b2.as_str());
}

#[test]
fn cli_diff_rejects_in_place_with_usage_error() {
    let dir = TempDir::new("diff-in-place");
    let a = dir.write("a.json", "{\"x\":1}\n");
    let b = dir.write("b.json", "{\"x\":2}\n");
    for flag in ["-i", "--in-place"] {
        let out = cli_err_code(
            &["diff", flag, a.to_str().unwrap(), b.to_str().unwrap()],
            None,
            2,
        );
        assert!(
            out.as_str().contains("--in-place"),
            "stderr: {}",
            out.as_str()
        );
    }
    assert_eq!(fs::read_to_string(&a).unwrap(), "{\"x\":1}\n");
    assert_eq!(fs::read_to_string(&b).unwrap(), "{\"x\":2}\n");
}

fn make_gzip(raw: &[u8]) -> Vec<u8> {
    let mut out = vec![0u8; zlib_rs::compress_bound(raw.len()).saturating_add(64)];
    let (written, rc) = zlib_rs::compress_slice(
        &mut out,
        raw,
        zlib_rs::DeflateConfig {
            window_bits: 16 + 15,
            ..zlib_rs::DeflateConfig::default()
        },
    );
    assert_eq!(rc, zlib_rs::ReturnCode::Ok);
    written.to_vec()
}

fn make_lz4_frame_uncompressed_and_compressed(raw: &[u8]) -> Vec<u8> {
    // Valid LZ4 Frame: magic + FLG(v01, B.Indep=1) + BD(64KB) + HC + compressed block + EndMark.
    let mut frame = vec![0x04, 0x22, 0x4D, 0x18, 0x60, 0x40, 0x82];
    if !raw.is_empty() {
        // Encode raw as a single literal-only LZ4 block (works for any small payload).
        let mut blk = Vec::new();
        let mut rem = raw.len();
        if rem < 15 {
            blk.push((rem as u8) << 4);
        } else {
            blk.push(0xF0);
            rem -= 15;
            while rem >= 255 {
                blk.push(255);
                rem -= 255;
            }
            blk.push(rem as u8);
        }
        blk.extend_from_slice(raw);
        frame.extend_from_slice(&(blk.len() as u32).to_le_bytes());
        frame.extend_from_slice(&blk);
    }
    frame.extend_from_slice(&0u32.to_le_bytes());
    frame
}

fn encode_utf16(s: &str, be: bool, bom: bool) -> Vec<u8> {
    let mut out = Vec::new();
    if bom {
        out.extend_from_slice(if be { &[0xFE, 0xFF] } else { &[0xFF, 0xFE] });
    }
    for u in s.encode_utf16() {
        out.extend_from_slice(&if be { u.to_be_bytes() } else { u.to_le_bytes() });
    }
    out
}

fn encode_utf32(s: &str, be: bool, bom: bool) -> Vec<u8> {
    let mut out = Vec::new();
    if bom {
        out.extend_from_slice(if be {
            &[0x00, 0x00, 0xFE, 0xFF]
        } else {
            &[0xFF, 0xFE, 0x00, 0x00]
        });
    }
    for ch in s.chars() {
        let cp = ch as u32;
        out.extend_from_slice(&if be {
            cp.to_be_bytes()
        } else {
            cp.to_le_bytes()
        });
    }
    out
}

#[test]
fn cli_transparent_decompression_and_utf16_utf32_transcoding() {
    let dir = TempDir::new("decomp-tx");
    let json_bytes = br#"{"user":"ada","score":42}"#;
    let ndjson_bytes = b"{\"k\":1}\n{\"k\":2}\n";

    // Gzip file (.json.gz + .ndjson.gz suffix stripping) and piped gzip stdin.
    let gz_json = dir.write("sample.json.gz", make_gzip(json_bytes));
    assert_eq!(
        cli_ok(&["--jq", "-r", ".user", gz_json.to_str().unwrap()], None),
        "ada\n"
    );

    let gz_nd = dir.write("rows.ndjson.gz", make_gzip(ndjson_bytes));
    assert_eq!(
        cli_ok(&["--jq", ".k", gz_nd.to_str().unwrap()], None),
        "1\n2\n"
    );

    assert_eq!(
        cli_ok(&["--jq", ".score"], Some(&make_gzip(json_bytes))),
        "42\n"
    );

    // Zstd file (.json.zst) and piped zstd stdin.
    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm")))]
    {
        let zst_bytes = zstd::bulk::compress(json_bytes, 1).unwrap();
        let zst_file = dir.write("sample.json.zst", &zst_bytes);
        assert_eq!(
            cli_ok(&["--jq", "-r", ".user", zst_file.to_str().unwrap()], None),
            "ada\n"
        );

        assert_eq!(cli_ok(&["--jq", ".score"], Some(&zst_bytes)), "42\n");
    }

    // LZ4 frame file (.json.lz4) and piped lz4 stdin.
    let lz4_bytes = make_lz4_frame_uncompressed_and_compressed(json_bytes);
    let lz4_file = dir.write("sample.json.lz4", &lz4_bytes);
    assert_eq!(
        cli_ok(&["--jq", "-r", ".user", lz4_file.to_str().unwrap()], None),
        "ada\n"
    );

    assert_eq!(cli_ok(&["--jq", ".score"], Some(&lz4_bytes)), "42\n");

    // Decompression memory cap rejects oversized expanded payload cleanly with exit 5.
    let big_json = format!("{{\"s\":\"{}\"}}", "a".repeat(32_768));
    let bomb_gz = dir.write("bomb.json.gz", make_gzip(big_json.as_bytes()));
    cli_expect_raw(
        &[
            "--max-memory",
            "1024",
            "--jq",
            ".",
            bomb_gz.to_str().unwrap(),
        ],
        None,
        5,
    );

    // UTF-16LE/BE & UTF-32LE/BE transparent transcoding (files, stdin, and gzipped UTF-16LE).
    let text = "{\"city\":\"Zürich\",\"n\":7}\n";
    for (name, bytes) in [
        ("u16le.json", encode_utf16(text, false, true)),
        ("u16be.json", encode_utf16(text, true, true)),
        ("u32le.json", encode_utf32(text, false, true)),
        ("u32be.json", encode_utf32(text, true, true)),
    ] {
        let p = dir.write(name, &bytes);
        assert_eq!(
            cli_ok(&["--jq", "-r", ".city", p.to_str().unwrap()], None),
            "Zürich\n",
            "{name}"
        );

        assert_eq!(cli_ok(&["--jq", ".n"], Some(&bytes)), "7\n", "{name} stdin");
    }

    let gz_u16 = dir.write("combo.json.gz", make_gzip(&encode_utf16(text, false, true)));
    assert_eq!(
        cli_ok(&["--jq", "-r", ".city", gz_u16.to_str().unwrap()], None),
        "Zürich\n"
    );
}

#[test]
fn cli_fmt_jsonc_json5_preserves_comments_and_multidoc_to_json_array() {
    let dir = TempDir::new("fmt-jsonc-multi");

    // `stury fmt` and `stury fmt -i` preserve comments in JSONC & JSON5.
    let jc = dir.write(
        "cfg.jsonc",
        "// top comment\n{\"a\":1,/* inline */\"b\":2}\n",
    );
    let s_jc = cli_ok(&["fmt", jc.to_str().unwrap()], None);
    assert!(
        s_jc.contains("// top comment") && s_jc.contains("/* inline */"),
        "{s_jc}"
    );

    cli_ok_raw(&["fmt", "-i", jc.to_str().unwrap()], None);
    let on_disk = fs::read_to_string(&jc).unwrap();
    assert!(
        on_disk.contains("// top comment") && on_disk.contains("/* inline */"),
        "{on_disk}"
    );
    // Formatted file passes `stury fmt --check` idempotently.
    cli_ok_raw(&["fmt", "--check", jc.to_str().unwrap()], None);

    let j5 = dir.write("cfg.json5", "// header\n{key: 'val', num: 0x10,}\n");
    let s_j5 = cli_ok(&["fmt", j5.to_str().unwrap()], None);
    assert!(
        s_j5.contains("// header") && s_j5.contains("'val'"),
        "{s_j5}"
    );

    // Multi-doc streams convert cleanly to a valid JSON array under `stury fmt --to json`.
    let nd = dir.write("docs.ndjson", "{\"a\":1}\n{\"a\":2}\n");
    assert_eq!(
        cli_ok(&["fmt", "-c", "--to", "json", nd.to_str().unwrap()], None),
        "[{\"a\":1},{\"a\":2}]\n"
    );

    let ym = dir.write("docs.yaml", "---\na: 1\n---\na: 2\n");
    assert_eq!(
        cli_ok(&["fmt", "-c", "--to", "json", ym.to_str().unwrap()], None),
        "[{\"a\":1},{\"a\":2}]\n"
    );

    // INI supports `--tab` via `CapFlags::WRITE_PRETTY`.
    let ini = dir.write("a.ini", "[sec]\nk = v\n");
    cli_ok_raw(&["fmt", "--tab", ini.to_str().unwrap()], None);
}

#[test]
fn cli_nav_peg_batch_outputs_and_empty_stream_tables() {
    let dir = TempDir::new("nav-peg-batch");
    let items = dir.write(
        "items.json",
        r#"{"items":[{"id":1,"name":"a"},{"id":2,"name":"b"}]}"#,
    );

    // JSONPath -> CSV and Parquet.
    assert_eq!(
        cli_ok(
            &[
                "--jsonpath",
                "--to",
                "csv",
                "$.items[*]",
                items.to_str().unwrap(),
            ],
            None
        ),
        "id,name\n1,a\n2,b\n"
    );

    let pq_path = dir.path("nav.parquet");
    cli_ok_raw(
        &[
            "--jsonpath",
            "--to",
            "parquet",
            "-o",
            pq_path.to_str().unwrap(),
            "$.items[*]",
            items.to_str().unwrap(),
        ],
        None,
    );
    assert!(fs::read(&pq_path).unwrap().starts_with(b"PAR1"));

    // XPath -> CSV and CSS -> Arrow IPC.
    let xml = dir.write("doc.xml", "<root><item>x</item><item>y</item></root>");
    assert_eq!(
        cli_ok(
            &[
                "--xpath",
                "--to",
                "csv",
                "//item/text()",
                xml.to_str().unwrap(),
            ],
            None
        ),
        "value\nx\ny\n"
    );

    let html = dir.write("p.html", "<div><p>one</p><p>two</p></div>");
    assert!(
        cli_ok_raw(
            &["--css", "--to", "arrow", "p text{}", html.to_str().unwrap()],
            None
        )
        .stdout
        .starts_with(b"ARROW1\0\0")
    );

    // PEG -> CSV.
    let peg_in = dir.write("kv.txt", "host=db01");
    assert_eq!(
        cli_ok(
            &[
                "--peg",
                "--to",
                "csv",
                "main <- { k: [a-z]+ '=' v: [a-z0-9]+ }",
                peg_in.to_str().unwrap(),
            ],
            None
        ),
        "k,v\nhost,db01\n"
    );

    // Empty streams emit valid Arrow/XLSX/ODS/CSV and cleanly error (exit 5) on 0-column Parquet.
    let empty_arrow = run_cli(&["--jq", "-n", "--to", "arrow", "empty"], None);
    assert_eq!(
        code_of(&empty_arrow),
        0,
        "stderr: {}",
        stderr_str(&empty_arrow)
    );
    assert!(empty_arrow.stdout.starts_with(b"ARROW1\0\0"));
    assert!(empty_arrow.stdout.ends_with(b"ARROW1"));

    for fmt in ["xlsx", "ods"] {
        assert!(
            cli_ok_raw(&["--jq", "-n", "--to", fmt, "empty"], None)
                .stdout
                .starts_with(b"PK\x03\x04"),
            "{fmt} must emit valid ZIP"
        );
    }

    assert!(
        cli_ok_raw(&["--jq", "-n", "--to", "csv", "empty"], None)
            .stdout
            .is_empty()
    );

    assert!(
        cli_expect_raw(&["--jq", "-n", "--to", "parquet", "empty"], None, 5)
            .stdout
            .is_empty()
    );
}

#[test]
fn cli_ux_limits_crlf_raw_input_and_tty_guards() {
    let dir = TempDir::new("ux-guards");

    // `-R` strips both `\r\n` and `\n`.
    assert_eq!(
        cli_ok(
            &["--jq", "-R", "-c", "."],
            Some(b"alpha\r\nbeta\r\ngamma\n")
        ),
        "\"alpha\"\n\"beta\"\n\"gamma\"\n"
    );

    // `--max-depth` and `--max-nodes` enforced consistently across validate, fmt, and query.
    let deep_yaml = dir.write("deep.yaml", "a:\n  b:\n    c: 1\n");
    cli_expect_raw(
        &["validate", "--max-depth", "2", deep_yaml.to_str().unwrap()],
        None,
        5,
    );
    cli_expect_raw(
        &["fmt", "--max-depth", "2", deep_yaml.to_str().unwrap()],
        None,
        5,
    );
    cli_expect_raw(
        &["--jq", "--max-depth", "2", ".", deep_yaml.to_str().unwrap()],
        None,
        5,
    );

    let many_json = dir.write("many.json", r#"{"a":1,"b":2,"c":3,"d":4}"#);
    cli_expect_raw(
        &["validate", "--max-nodes", "4", many_json.to_str().unwrap()],
        None,
        5,
    );
    cli_expect_raw(
        &["fmt", "--max-nodes", "4", many_json.to_str().unwrap()],
        None,
        5,
    );
    cli_expect_raw(
        &["--jq", "--max-nodes", "4", ".", many_json.to_str().unwrap()],
        None,
        5,
    );

    // Real PTY tests on Unix: binary stdout refusal (exit 2) + `--force` override + TTY stdin refusal on `check`/`fmt`.
    #[cfg(unix)]
    if Command::new("python3")
        .arg("--version")
        .output()
        .is_ok_and(|o| o.status.success())
    {
        let py_pty = |args: &[&str]| -> (i32, String) {
            let py = r#"
import os, pty, select, subprocess, sys
m, s = pty.openpty()
p = subprocess.Popen(sys.argv[1:], stdin=s, stdout=s, stderr=s, close_fds=True)
os.close(s)
buf = bytearray()
while True:
    r, _, _ = select.select([m], [], [], 5.0)
    if not r:
        p.kill()
        break
    try:
        chunk = os.read(m, 4096)
        if not chunk:
            break
        buf.extend(chunk)
    except OSError:
        break
os.close(m)
rc = p.wait(timeout=5)
sys.stdout.buffer.write(f"{rc}\n".encode() + buf)
"#;
            let mut cmd = Command::new("python3");
            cmd.arg("-c").arg(py).arg(bin()).args(args);
            let out = cmd.output().expect("python3 pty harness");
            let text = String::from_utf8_lossy(&out.stdout).into_owned();
            let (code_s, body) = text.split_once('\n').unwrap_or(("-1", ""));
            (code_s.trim().parse().unwrap_or(-1), body.to_owned())
        };

        let sample = dir.write("s.json", "{\"a\":1}\n");
        let (rc_bin, msg_bin) = py_pty(&["fmt", "--to", "cbor", sample.to_str().unwrap()]);
        assert_eq!(rc_bin, 2, "binary stdout to TTY must exit 2: {msg_bin}");
        assert!(
            msg_bin.contains("--output") && msg_bin.contains("--force"),
            "{msg_bin}"
        );

        let (rc_force, msg_force) =
            py_pty(&["fmt", "--force", "--to", "cbor", sample.to_str().unwrap()]);
        assert_eq!(
            rc_force, 0,
            "binary stdout with --force must succeed: {msg_force}"
        );

        let (rc_chk, msg_chk) = py_pty(&["check"]);
        assert_eq!(
            rc_chk, 2,
            "check with no files on TTY stdin must exit 2: {msg_chk}"
        );

        let (rc_fmt, msg_fmt) = py_pty(&["fmt"]);
        assert_eq!(
            rc_fmt, 2,
            "fmt with no files on TTY stdin must exit 2: {msg_fmt}"
        );
    }
}

#[test]
fn explain_ux_polish_contracts() {
    let dir = TempDir::new("explain_ux_polish");
    let nd = dir.write("a.ndjson", "{\"a\":1,\"b\":2}\n{\"a\":3,\"b\":4}\n");
    let nd2 = dir.write("b.ndjson", "{\"a\":5,\"b\":6}\n");
    let js = dir.write("doc.json", "{\"a\":1,\"b\":2}\n");
    let csv = dir.write("sales.csv", "id,amt,dept\n1,10,eng\n2,25,ops\n");
    let nd_s = nd.to_str().unwrap();
    let nd2_s = nd2.to_str().unwrap();
    let js_s = js.to_str().unwrap();
    let csv_s = csv.to_str().unwrap();

    // 1. `--jq --explain` reports ACTUAL runtime route & exact `hybrid_skipped=` reason.
    for (args, expected_skip) in [
        (
            vec![
                "--jq",
                "--explain",
                "-c",
                "-s",
                "select(.a > 0) | {b}",
                nd_s,
            ],
            "slurp",
        ),
        (
            vec![
                "--jq",
                "--explain",
                "-c",
                "-R",
                "select(.a > 0) | {b}",
                nd_s,
            ],
            "raw-input",
        ),
        (
            vec![
                "--jq",
                "--explain",
                "-c",
                "--stream",
                "select(.a > 0) | {b}",
                nd_s,
            ],
            "stream",
        ),
        (
            vec!["--jq", "--explain", "select(.a > 0) | {b}", nd_s],
            "pretty-output",
        ),
        (
            vec!["--jq", "--explain", "-c", "-r", ".a", nd_s],
            "raw-output",
        ),
        (
            vec![
                "--jq",
                "--explain",
                "-c",
                "-C",
                "select(.a > 0) | {b}",
                nd_s,
            ],
            "color-output",
        ),
        (
            vec![
                "--jq",
                "--explain",
                "-c",
                "select(.a > 0) | {b}",
                nd_s,
                nd2_s,
            ],
            "multi-file",
        ),
        (
            vec!["--jq", "--explain", "-c", "select(.a > 0) | {b}", js_s],
            "non-tabular-format",
        ),
    ] {
        let err = cli_err_code(&args, None, 0);
        assert!(err.contains("mode=jq-vm"), "args={args:?} err={err}");
        assert!(
            err.contains(&format!("hybrid_skipped={expected_skip}")),
            "expected hybrid_skipped={expected_skip} for {args:?}, got:\n{err}"
        );
        assert!(
            !err.contains("mode=hybrid-columnar-prefix")
                && !err.contains("== jq Columnar Prefix =="),
            "must not claim hybrid route when skipped for {args:?}:\n{err}"
        );
    }

    // 2. Columnar-lowering decline reasons on `--jq` and `--sq`.
    for (flt, why) in [
        ("..", "recursive-descent"),
        ("def f: .; f", "closure-or-def"),
        (".a = 1", "update-assignment"),
        ("{(.k): .v}", "dynamic-key"),
    ] {
        let err = cli_err_code(&["--jq", "--explain", "-c", flt, nd_s], None, 0);
        assert!(
            err.contains(&format!("mode=jq-vm reason={why} instructions=")),
            "expected reason={why} for `{flt}`, got:\n{err}"
        );
    }
    let sq_doc = run_cli(&["--sq", "--explain", "input.x + 1"], Some(br#"{"x":1}"#));
    assert!(
        stderr_str(&sq_doc).contains("mode=jq-vm reason=document-root"),
        "{}",
        stderr_str(&sq_doc)
    );
    let sq_no_tbl = run_cli(
        &["--sq", "--explain", "for r in input { yield r.x }"],
        Some(br#"{"x":1}"#),
    );
    assert!(
        stderr_str(&sq_no_tbl).contains("mode=jq-vm reason=no-tabular-schema"),
        "{}",
        stderr_str(&sq_no_tbl)
    );
    let sq_def = run_cli(
        &[
            "--sq",
            "--explain",
            "def f(x) = x + 1; for r in input { yield r.id }",
            csv_s,
        ],
        None,
    );
    assert!(
        stderr_str(&sq_def).contains("mode=jq-vm reason=closure-or-def"),
        "{}",
        stderr_str(&sq_def)
    );

    // 3. `--sql --explain` and relational `--sq --explain` print `== Optimizer Stats ==`.
    let sql_err = cli_err_code(
        &[
            "--sql",
            "--explain",
            "SELECT id FROM input WHERE amt >= 10",
            csv_s,
        ],
        None,
        0,
    );
    assert!(sql_err.contains("== Logical Plan =="), "{sql_err}");
    assert!(
        sql_err.contains("== Optimized Physical Plan =="),
        "{sql_err}"
    );
    assert!(sql_err.contains("== Optimizer Stats =="), "{sql_err}");
    assert!(sql_err.contains("predicates_pushed="), "{sql_err}");

    let sq_rel = cli_err_code(
        &[
            "--sq",
            "--explain",
            "for r in input { where r.amt >= 10; yield { id: r.id } }",
            csv_s,
        ],
        None,
        0,
    );
    assert!(
        sq_rel.as_str().contains("== Optimizer Stats =="),
        "{}",
        sq_rel.as_str()
    );

    // 4. Readable `NavPlan` formatting (`--css`, `--jsonpath`, `--xpath`) without raw Debug dumps.
    for (flag, query, expected_strategy, expected_step) in [
        (
            "--css",
            "div > p.intro",
            "strategy=BitParallelAsta",
            "Descendant::div",
        ),
        (
            "--css",
            "div:has(> span)",
            "strategy=SiblingFold",
            "has(Child:",
        ),
        (
            "--xpath",
            "//a/ancestor::b",
            "strategy=GrustStaircase",
            "Ancestor::b",
        ),
        (
            "--jsonpath",
            "$.items[*]",
            "strategy=Eval",
            "Child::key(\"items\")",
        ),
    ] {
        let err = cli_err_code(&[flag, "--explain", query], None, 0);
        assert!(
            err.contains(expected_strategy),
            "expected {expected_strategy} for {flag} `{query}`:\n{err}"
        );
        assert!(
            err.contains(expected_step),
            "expected {expected_step} for {flag} `{query}`:\n{err}"
        );
        assert!(
            !err.contains("NavPlan {")
                && !err.contains("NameTest {")
                && !err.contains("Step { axis:"),
            "raw Debug dump leaked for {flag} `{query}`:\n{err}"
        );
    }

    // 5. `--sql --explain-analyze` clearly distinguishes per-operator CPU time vs total wall time.
    let ea_err = cli_err_code(
        &[
            "--sql",
            "--explain-analyze",
            "--to",
            "ndjson",
            "SELECT id FROM input WHERE amt >= 10",
            csv_s,
        ],
        None,
        0,
    );
    assert!(ea_err.contains("== Execution Profile =="), "{ea_err}");
    assert!(ea_err.contains("CPU Time"), "{ea_err}");
    assert!(
        ea_err.contains("(wall; summed operator CPU time:"),
        "{ea_err}"
    );
}

#[test]
fn cli_safety_atomic_output_color_guard_compressed_in_place_and_flag_matrix() {
    let dir = TempDir::new("cli-safety");

    // 1. Lazy atomic `-o a.json a.json` overwrites safely without 0-byte wipe.
    let f = dir.write("a.json", "{\"b\":2,\"a\":1}\n");
    let fs = f.to_str().unwrap();
    cli_ok_raw(&["fmt", "-S", "-c", "-o", fs, fs], None);
    assert_eq!(std::fs::read_to_string(&f).unwrap(), "{\"a\":1,\"b\":2}\n");

    // 2. Parse error with `-o existing.json` must NOT truncate `existing.json`.
    let keep = dir.write("keep.json", "{\"preserved\":true}\n");
    let bad = dir.write("bad.json", "{broken");
    cli_expect_raw(
        &["fmt", "-o", keep.to_str().unwrap(), bad.to_str().unwrap()],
        None,
        5,
    );
    assert_eq!(
        std::fs::read_to_string(&keep).unwrap(),
        "{\"preserved\":true}\n"
    );

    // 3. Strict merge conflict with `-o existing.json` must NOT truncate target.
    let base = dir.write("base.json", "{\"x\":1}\n");
    let ours = dir.write("ours.json", "{\"x\":2}\n");
    let theirs = dir.write("theirs.json", "{\"x\":3}\n");
    let m_err = cli_err_code(
        &[
            "merge",
            "-o",
            keep.to_str().unwrap(),
            base.to_str().unwrap(),
            ours.to_str().unwrap(),
            theirs.to_str().unwrap(),
        ],
        None,
        1,
    );
    assert!(m_err.contains("modify/modify"), "{m_err}");
    assert!(
        m_err.contains("base:") && m_err.contains("ours:") && m_err.contains("theirs:"),
        "{m_err}"
    );
    assert_eq!(
        std::fs::read_to_string(&keep).unwrap(),
        "{\"preserved\":true}\n"
    );

    // 4. `fmt -i -C` and `fmt --check -C` force color=false (no ANSI written; clean exits 0).
    let clean = dir.write("clean.json", "{\n  \"a\": 1\n}\n");
    cli_ok_raw(&["fmt", "--check", "-C", clean.to_str().unwrap()], None);
    let dirty = dir.write("dirty.json", "{\"a\":1}\n");
    let chk_d = cli_err_code(&["fmt", "--check", "-C", dirty.to_str().unwrap()], None, 1);
    assert!(
        chk_d.as_str().contains("would reformat:"),
        "{}",
        chk_d.as_str()
    );
    cli_ok_raw(&["fmt", "-i", "-C", dirty.to_str().unwrap()], None);
    let after = std::fs::read_to_string(&dirty).unwrap();
    assert!(
        !after.contains('\x1b'),
        "ANSI leaked into -i file: {after:?}"
    );
    assert_eq!(after, "{\n  \"a\": 1\n}\n");

    // 5. Refuse `--in-place` on compressed `.gz` files in fmt/edit/patch/merge (exit 2 + hint).
    let gz_bytes = make_gzip(b"{\"a\":1}\n");
    let gz_path = dir.write("comp.json.gz", &gz_bytes);
    let gzs = gz_path.to_str().unwrap();
    for argv in [
        vec!["fmt", "-i", gzs],
        vec!["edit", "-i", ".a = 2", gzs],
        vec![
            "patch",
            "-i",
            "[{\"op\":\"replace\",\"path\":\"/a\",\"value\":2}]",
            gzs,
        ],
        vec!["merge", "-i", gzs, gzs, gzs],
    ] {
        let out = cli_err_code(&argv, None, 2);
        assert!(
            out.as_str().contains("(use -o FILE)"),
            "argv={argv:?} stderr={}",
            out.as_str()
        );
    }

    // 6. Flag-vs-subcommand validation matrix (exit 2).
    let csv_a = dir.write("a.csv", "id,v\n1,a\n");
    let csv_b = dir.write("b.csv", "id,v\n1,b\n");
    let csv_c = dir.write("c.csv", "id,v\n1,c\n");
    for argv in [
        vec![
            "merge",
            "--check",
            base.to_str().unwrap(),
            ours.to_str().unwrap(),
            theirs.to_str().unwrap(),
        ],
        vec![
            "diff",
            "--check",
            base.to_str().unwrap(),
            ours.to_str().unwrap(),
        ],
        vec!["validate", "-i", base.to_str().unwrap()],
        vec![
            "validate",
            "-o",
            keep.to_str().unwrap(),
            base.to_str().unwrap(),
        ],
        vec!["validate", "--check", base.to_str().unwrap()],
        vec![
            "fmt",
            "--to",
            "parquet",
            csv_a.to_str().unwrap(),
            csv_b.to_str().unwrap(),
        ],
        vec![
            "diff",
            "--key",
            "a,b",
            base.to_str().unwrap(),
            ours.to_str().unwrap(),
        ],
        vec![
            "merge",
            "--key",
            "a,b",
            base.to_str().unwrap(),
            ours.to_str().unwrap(),
            theirs.to_str().unwrap(),
        ],
        vec![
            "merge",
            "--strategy",
            "conflict-markers",
            csv_a.to_str().unwrap(),
            csv_b.to_str().unwrap(),
            csv_c.to_str().unwrap(),
        ],
    ] {
        cli_expect_raw(&argv, None, 2);
    }

    // 7. Fast-fail with hints on unsupported containers (bzip2, xz, OLE2 .xls, generic ZIP).
    let bz = dir.write("x.bz2", b"BZh91AY&SY\x00\x00\x00\x01");
    cli_expect_raw(&["validate", bz.to_str().unwrap()], None, 5);
    let xz = dir.write("x.xz", b"\xFD7zXZ\x00\x00\x04\xE6\xD6\xB4F");
    cli_expect_raw(&["validate", xz.to_str().unwrap()], None, 5);
    let xls = dir.write(
        "old.xls",
        b"\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1\x00\x00\x00\x00",
    );
    let xls_out = cli_err_code(&["validate", xls.to_str().unwrap()], None, 5);
    assert!(xls_out.as_str().contains(".xls"), "{}", xls_out.as_str());
}

#[test]
fn cli_streaming_patch_union_sql_inspect_table_and_ux_polish() {
    let dir = TempDir::new("cli-ux");

    // 1. `diff --emit-patch` -> `stury patch` round-trip preserving comments on JSONC.
    let jc_old = dir.write("cfg.jsonc", "// keep comment\n{\"a\": 1, \"b\": 2}\n");
    let jc_new = dir.write("cfg_new.json", "{\"a\": 10, \"c\": 3}\n");
    let patch_file = dir.write(
        "changes.patch.json",
        &cli_expect_raw(
            &[
                "diff",
                "--emit-patch",
                jc_old.to_str().unwrap(),
                jc_new.to_str().unwrap(),
            ],
            None,
            1,
        )
        .stdout,
    );
    let ps = cli_ok(
        &[
            "patch",
            patch_file.to_str().unwrap(),
            jc_old.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        ps.contains("// keep comment") && ps.contains("10") && ps.contains("\"c\""),
        "{ps}"
    );

    // 2. Multi-file `--sql` with `--with-filename` and `--sql -r` 1-col scalar unwrapping.
    let c1 = dir.write("p1.csv", "id,name\n1,alice\n");
    let c2 = dir.write("p2.csv", "id,name\n2,bob\n");
    let msql_s = cli_ok(
        &[
            "--sql",
            "--with-filename",
            "-c",
            "SELECT id, name, _filename FROM _ ORDER BY id",
            c1.to_str().unwrap(),
            c2.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        msql_s.contains("alice") && msql_s.contains("p1.csv"),
        "{msql_s}"
    );
    assert!(
        msql_s.contains("bob") && msql_s.contains("p2.csv"),
        "{msql_s}"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "-r",
                "SELECT name FROM _ ORDER BY id",
                c1.to_str().unwrap(),
            ],
            None
        ),
        "alice\n"
    );

    // 3. `--table` aligned rendering + `stury inspect` on Parquet & CSV.
    let ts = cli_ok(
        &[
            "--sql",
            "--table",
            "SELECT id, name FROM _ ORDER BY id",
            c1.to_str().unwrap(),
            c2.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        ts.contains("alice") && ts.contains("bob") && ts.contains("(2 rows)"),
        "{ts}"
    );

    let pq = dir.path("out.parquet");
    let nd = dir.write(
        "rows.ndjson",
        "{\"id\":1,\"k\":\"a\"}\n{\"id\":2,\"k\":\"b\"}\n",
    );
    cli_ok_raw(
        &[
            "fmt",
            "--to",
            "parquet",
            "-o",
            pq.to_str().unwrap(),
            nd.to_str().unwrap(),
        ],
        None,
    );
    let ins = cli_ok(&["inspect", "-c", pq.to_str().unwrap()], None);
    assert!(
        ins.contains("\"format\":\"parquet\"")
            && ins.contains("\"rows\":2")
            && ins.contains("\"row_groups\":1"),
        "{ins}"
    );

    // 4. `--sheet` and `--eval-formulas` on XLSX.
    use stury::formats::sheet::{
        CellData, CellValue, SheetData, SheetFormat, WorkbookData, write_xlsx_workbook,
    };
    let mut s1 = SheetData::new("Summary");
    s1.set(0, 0, CellData::value(CellValue::Str("k".into())));
    s1.set(1, 0, CellData::value(CellValue::Int(1)));
    let mut s2 = SheetData::new("Calc");
    s2.set(0, 0, CellData::value(CellValue::Str("val".into())));
    s2.set(1, 0, CellData::formula("6*7", CellValue::Int(0)));
    let wb = WorkbookData {
        format: SheetFormat::Xlsx,
        sheets: vec![s1, s2],
        date_1904: false,
    };
    let xlsx_p = dir.write("book.xlsx", write_xlsx_workbook(&wb).unwrap());
    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "-r",
                "--sheet",
                "Calc",
                "--eval-formulas",
                "SELECT val FROM _",
                xlsx_p.to_str().unwrap(),
            ],
            None
        )
        .trim(),
        "42"
    );
    assert!(
        cli_ok(&["inspect", "-c", xlsx_p.to_str().unwrap()], None).contains("\"sheet_count\":2")
    );

    // 5. `--expand-env` on Dotenv, CSV `--comment` & `--all-strings`, `--from toml:1.0`, `--to arrow:stream`.
    let env_f = dir.write("app.env", "BASE=hello\nGREET=${BASE}_world\n");
    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-r",
                "--expand-env",
                ".GREET",
                env_f.to_str().unwrap(),
            ],
            None
        ),
        "hello_world\n"
    );

    let csv_cm = dir.write("cm.csv", "# comment\nid,zip\n1,00123\n");
    let csv_out = cli_ok(
        &[
            "--sql",
            "-c",
            "--comment",
            "#",
            "--all-strings",
            "SELECT zip FROM _",
            csv_cm.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        csv_out.as_str().contains("\"00123\""),
        "{}",
        csv_out.as_str()
    );

    // TOML 1.0 rejects multiline inline tables, while default 1.1 accepts them.
    let toml11 = dir.write("t11.toml", "a = {\n  x = 1,\n}\n");
    cli_expect_raw(&["validate", toml11.to_str().unwrap()], None, 0);
    cli_expect_raw(
        &["validate", "--from", "toml:1.0", toml11.to_str().unwrap()],
        None,
        5,
    );

    assert!(
        !cli_ok_raw(&["fmt", "--to", "arrow:stream", c1.to_str().unwrap()], None)
            .stdout
            .starts_with(b"ARROW1"),
        "stream framing must not start with ARROW1"
    );

    // 6. `--peg -R` line-by-line streaming.
    assert_eq!(
        cli_ok(
            &["--peg", "-R", "-c", "main <- k:[a-z]+ '=' v:[0-9]+:int"],
            Some(b"foo=1\nbar=2\n")
        ),
        "{\"k\":\"foo\",\"v\":1}\n{\"k\":\"bar\",\"v\":2}\n"
    );

    // 7. CSS `table{}` HTML table-to-rows extraction.
    let html_tbl = b"<table><thead><tr><th>Name</th><th>Age</th></tr></thead><tbody><tr><td>Ada</td><td>36</td></tr><tr><td>Bob</td><td>40</td></tr></tbody></table>";
    let ctbl_s = cli_ok(
        &["--css", "--from", "html", "-c", "table table{}"],
        Some(html_tbl),
    );
    assert!(
        ctbl_s.contains("{\"Name\":\"Ada\",\"Age\":\"36\"}")
            && ctbl_s.contains("{\"Name\":\"Bob\",\"Age\":\"40\"}"),
        "{ctbl_s}"
    );

    // 8. `edit --diff`, `."quoted"`, negative index `[-1]`, `--create`, and path-aware `did_you_mean`.
    let ed_f = dir.write("ed.json", "{\"a.b\": [1, 2], \"name\": \"old\"}\n");
    let eds = cli_expect(
        &[
            "edit",
            "--diff",
            ".\"a.b\"[-1] = 99",
            ed_f.to_str().unwrap(),
        ],
        None,
        1,
    )
    .0;
    assert!(
        eds.contains("---") && eds.contains("+++") && eds.contains("99"),
        "{eds}"
    );

    assert!(
        cli_ok(
            &["edit", "--create", ".extra = true", ed_f.to_str().unwrap()],
            None
        )
        .contains("\"extra\": true")
    );

    let ed_typo = cli_err_code(&["edit", ".naem = \"x\"", ed_f.to_str().unwrap()], None, 5);
    assert!(
        ed_typo.as_str().contains("did you mean 'name'"),
        "{}",
        ed_typo.as_str()
    );

    // 9. `--facts-policy warn`, `diff --stat` + removed values, batch `validate`, cross-dialect hints, XML xmlns hint, per-subcommand `--help`.
    let jc_warn = dir.write("w.jsonc", "// hi\n{\"a\": 1}\n");
    let fw_stderr = cli_err_code(
        &[
            "fmt",
            "--to",
            "json",
            "--facts-policy",
            "warn",
            jc_warn.to_str().unwrap(),
        ],
        None,
        0,
    );
    assert!(fw_stderr.contains("comment"), "{fw_stderr}");

    let d1 = dir.write("d1.json", "{\"keep\":1,\"gone\":42}\n");
    let d2 = dir.write("d2.json", "{\"keep\":1,\"added\":9}\n");
    let ds = cli_expect(
        &["diff", "--stat", d1.to_str().unwrap(), d2.to_str().unwrap()],
        None,
        1,
    )
    .0;
    assert!(
        ds.contains("- /gone: 42") && ds.contains("+1 added, -1 removed"),
        "{ds}"
    );

    let bad1 = dir.write("bad1.json", "{\"a\": bad}");
    let bad2 = dir.write("bad2.json", "{\"b\": [1,]}");
    let bv_err = cli_err_code(
        &["validate", bad1.to_str().unwrap(), bad2.to_str().unwrap()],
        None,
        5,
    );
    assert!(
        bv_err.contains("bad1.json") && bv_err.contains("bad2.json") && bv_err.contains(" | "),
        "{bv_err}"
    );

    let sq_hint = cli_err_code(&["SELECT * FROM _", c1.to_str().unwrap()], None, 3);
    assert!(sq_hint.as_str().contains("--sql"), "{}", sq_hint.as_str());

    let xml_ns = b"<root xmlns=\"http://example.com/ns\"><item>hi</item></root>";
    let x_zero = cli_err_code(&["--xpath", "--from", "xml", "//item"], Some(xml_ns), 0);
    assert!(
        x_zero.as_str().contains("--xpath-ns"),
        "{}",
        x_zero.as_str()
    );

    let sub_h = cli_ok(&["edit", "--help"], None);
    assert!(
        sub_h.as_str().contains("EDIT GRAMMAR"),
        "{}",
        sub_h.as_str()
    );

    let bad_flag = cli_err_code(&["--compct-output"], None, 2);
    assert!(
        bad_flag.as_str().contains("--compact-output"),
        "{}",
        bad_flag.as_str()
    );
}

#[test]
fn cli_atomic_output_symlinks_decompression_and_diff_guards() {
    let dir = TempDir::new("cli-atomic-guards");

    // `--sql` / relational `sq` writing `-o` to an EXISTING file must flush & commit atomically.
    let src_csv = dir.write("in.csv", "id,name\n1,alice\n2,bob\n");
    let existing_csv = dir.write("out.csv", "stale,data\n");
    cli_ok_raw(
        &[
            "--sql",
            "--to",
            "csv",
            "-o",
            existing_csv.to_str().unwrap(),
            "SELECT id, name FROM _ ORDER BY id",
            src_csv.to_str().unwrap(),
        ],
        None,
    );
    let written_csv = fs::read_to_string(&existing_csv).unwrap();
    assert!(
        written_csv.contains("1,alice")
            && written_csv.contains("2,bob")
            && !written_csv.contains("stale"),
        "stale output: {written_csv}"
    );

    let existing_nd = dir.write("out.ndjson", "{\"stale\":true}\n");
    cli_ok_raw(
        &[
            "--sq",
            "--to",
            "ndjson",
            "-o",
            existing_nd.to_str().unwrap(),
            "for r in input { where r.id == 2; yield { id: r.id, name: r.name } }",
            src_csv.to_str().unwrap(),
        ],
        None,
    );
    let written_nd = fs::read_to_string(&existing_nd).unwrap();
    assert!(
        written_nd.contains("\"bob\"") && !written_nd.contains("stale"),
        "sq stale output: {written_nd}"
    );

    // Multi-file `-o` must NOT clobber earlier files (and must not commit on later parse failure).
    let j1 = dir.write("m1.json", "{\"k\":1}\n");
    let j2 = dir.write("m2.json", "{\"k\":2}\n");
    let jbad = dir.write("mbad.json", "{bad");
    let multi_out = dir.write("multi.json", "ORIGINAL");
    cli_ok_raw(
        &[
            "fmt",
            "-c",
            "-o",
            multi_out.to_str().unwrap(),
            j1.to_str().unwrap(),
            j2.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(
        fs::read_to_string(&multi_out).unwrap(),
        "{\"k\":1}\n{\"k\":2}\n"
    );

    cli_expect_raw(
        &[
            "fmt",
            "-c",
            "-o",
            multi_out.to_str().unwrap(),
            j1.to_str().unwrap(),
            jbad.to_str().unwrap(),
        ],
        None,
        5,
    );
    assert_eq!(
        fs::read_to_string(&multi_out).unwrap(),
        "{\"k\":1}\n{\"k\":2}\n",
        "atomic rollback failed"
    );

    let edit_multi_out = dir.path("edit_multi.json");
    cli_ok_raw(
        &[
            "edit",
            ".k = 9",
            "-o",
            edit_multi_out.to_str().unwrap(),
            j1.to_str().unwrap(),
            j2.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(
        fs::read_to_string(&edit_multi_out).unwrap(),
        "{\"k\":9}\n{\"k\":9}\n"
    );

    // `-o /dev/null` succeeds, and `-o symlink` preserves symlink & target permissions.
    #[cfg(unix)]
    {
        use std::os::unix::fs::{PermissionsExt, symlink};
        cli_ok_raw(
            &["--jq", "-c", "-o", "/dev/null", "."],
            Some(b"{\"a\":1}\n"),
        );

        let real_f = dir.write("real_target.json", "{\"old\":1}\n");
        fs::set_permissions(&real_f, fs::Permissions::from_mode(0o600)).unwrap();
        let sym_f = dir.path("link_out.json");
        symlink(&real_f, &sym_f).unwrap();
        cli_ok_raw(
            &["--jq", "-c", "-o", sym_f.to_str().unwrap(), "."],
            Some(b"{\"new\":2}\n"),
        );
        assert!(
            fs::symlink_metadata(&sym_f)
                .unwrap()
                .file_type()
                .is_symlink(),
            "symlink was replaced with regular file"
        );
        assert_eq!(fs::read_to_string(&real_f).unwrap(), "{\"new\":2}\n");
        assert_eq!(
            fs::metadata(&real_f).unwrap().permissions().mode() & 0o777,
            0o600,
            "target permissions corrupted"
        );
    }

    // Streaming `.ndjson.gz` / `.ndjson.zst` / `.ndjson.lz4` enforce `--max-memory`
    // and report exit 5 on corrupt compressed streams.
    let big_nd: Vec<u8> = "{\"a\":1}\n".repeat(4096).into_bytes();
    let gz_p = dir.write("big.ndjson.gz", make_gzip(&big_nd));
    cli_expect_raw(
        &[
            "--jq",
            "--max-memory",
            "1024",
            "-c",
            ".a",
            gz_p.to_str().unwrap(),
        ],
        None,
        5,
    );

    let zst_bytes = zstd::stream::encode_all(big_nd.as_slice(), 1).unwrap();
    let zst_p = dir.write("big.ndjson.zst", &zst_bytes);
    cli_expect_raw(
        &[
            "--jq",
            "--max-memory",
            "1024",
            "-c",
            ".a",
            zst_p.to_str().unwrap(),
        ],
        None,
        5,
    );

    let mut lz4_bytes = Vec::new();
    stury::io::compress::compress_lz4_frame(&big_nd, &mut lz4_bytes).unwrap();
    let lz4_p = dir.write("big.ndjson.lz4", &lz4_bytes);
    cli_expect_raw(
        &[
            "--jq",
            "--max-memory",
            "1024",
            "-c",
            ".a",
            lz4_p.to_str().unwrap(),
        ],
        None,
        5,
    );

    // Corrupt `.ndjson.gz` / `.ndjson.zst` must exit 5 (runtime), not 2 (usage).
    let bad_gz = dir.write(
        "bad.ndjson.gz",
        b"\x1F\x8B\x08\x00\x00\x00\x00\x00\x00\xFFbad!",
    );
    cli_expect_raw(&["--jq", "-c", ".", bad_gz.to_str().unwrap()], None, 5);
    let bad_zst = dir.write("bad.ndjson.zst", b"\x28\xB5\x2F\xFD\x00\x00\xFF\xFFbad!");
    cli_expect_raw(&["--jq", "-c", ".", bad_zst.to_str().unwrap()], None, 5);

    // `fmt --diff -C` must NOT inject ANSI escapes into JSON before diffing.
    let clean_j = dir.write("clean.json", "{\n  \"a\": 1\n}\n");
    assert!(cli_ok(&["fmt", "--diff", "-C", clean_j.to_str().unwrap()], None).is_empty());

    // `--sq` & `check --sq` honor `--expand-env` (Dotenv) and `--from toml:1.0`.
    let env_f = dir.write("sq.env", "A=hello\nB=${A}_sq\n");
    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-r",
                "--expand-env",
                "input.B",
                env_f.to_str().unwrap(),
            ],
            None
        ),
        "hello_sq\n"
    );

    cli_ok_raw(
        &[
            "check",
            "--sq",
            "--expand-env",
            "assert input.B == 'hello_sq'",
            env_f.to_str().unwrap(),
        ],
        None,
    );

    let t11 = dir.write("sq_t11.toml", "a = {\n  x = 1,\n}\n");
    cli_expect_raw(
        &[
            "--sq",
            "--from",
            "toml:1.0",
            "input.a.x",
            t11.to_str().unwrap(),
        ],
        None,
        5,
    );
    cli_expect_raw(
        &[
            "check",
            "--sq",
            "--from",
            "toml:1.0",
            "assert input.a.x == 1",
            t11.to_str().unwrap(),
        ],
        None,
        5,
    );

    // `--sheet` honored on `fmt --to json`, `validate`, and `--jsonpath` for XLSX.
    use stury::formats::sheet::{
        CellData, CellValue, SheetData, SheetFormat, WorkbookData, write_xlsx_workbook,
    };
    let mut sh1 = SheetData::new("First");
    sh1.set(0, 0, CellData::value(CellValue::Str("k".into())));
    sh1.set(1, 0, CellData::value(CellValue::Int(1)));
    let mut sh2 = SheetData::new("Second");
    sh2.set(0, 0, CellData::value(CellValue::Str("v".into())));
    sh2.set(1, 0, CellData::formula("6*7", CellValue::Int(0)));
    let book = dir.write(
        "sheets.xlsx",
        write_xlsx_workbook(&WorkbookData {
            format: SheetFormat::Xlsx,
            sheets: vec![sh1, sh2],
            date_1904: false,
        })
        .unwrap(),
    );
    let fmt_sh2_s = cli_ok(
        &[
            "fmt",
            "--sheet",
            "Second",
            "--eval-formulas",
            "--to",
            "json",
            "-c",
            book.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        fmt_sh2_s.contains("42") && !fmt_sh2_s.contains("\"k\""),
        "{fmt_sh2_s}"
    );
    cli_expect_raw(
        &["validate", "--sheet", "Missing", book.to_str().unwrap()],
        None,
        5,
    );
    assert_eq!(
        cli_ok(
            &[
                "--jsonpath",
                "--sheet",
                "Second",
                "--eval-formulas",
                "-c",
                "$.Second[0].v",
                book.to_str().unwrap(),
            ],
            None
        )
        .trim(),
        "42"
    );

    // `diff --key --stat` piped, `diff --table` without `--key`, `diff -o` equal case,
    // `add()` array insert, `--to json --table` conflict, `--peg -R` line number, `inspect` Arrow IPC stream.
    let c1 = dir.write("dk1.csv", "id,v\n1,10\n2,20\n");
    let c2 = dir.write("dk2.csv", "id,v\n1,10\n2,99\n");
    let dk_stat = cli_expect(
        &[
            "diff",
            "--key",
            "id",
            "--stat",
            c1.to_str().unwrap(),
            c2.to_str().unwrap(),
        ],
        None,
        1,
    )
    .0;
    assert!(
        dk_stat.as_str().contains("~1 modified"),
        "{}",
        dk_stat.as_str()
    );

    let dtbl = run_cli(
        &[
            "diff",
            "--table",
            j1.to_str().unwrap(),
            j2.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&dtbl), 1);
    assert!(
        stdout_str(&dtbl).contains("replace") && stdout_str(&dtbl).contains("(1 row)"),
        "{}",
        stdout_str(&dtbl)
    );

    let diff_stale = dir.write("diff_eq.txt", "STALE");
    cli_ok_raw(
        &[
            "diff",
            "-o",
            diff_stale.to_str().unwrap(),
            j1.to_str().unwrap(),
            j1.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(fs::read_to_string(&diff_stale).unwrap(), "");

    // `add()` array insert vs overwrite.
    assert_eq!(
        cli_ok(&["edit", "add(.[0]; \"x\")"], Some(b"[\"a\", \"b\"]")),
        "[\"x\", \"a\", \"b\"]"
    );
    assert_eq!(
        cli_ok(&["edit", "add(.[2]; \"c\")"], Some(b"[\"a\", \"b\"]")),
        "[\"a\", \"b\", \"c\"]"
    );

    // `--to json --table` conflict rejected with exit 2.
    cli_expect_raw(&["--to", "json", "--table", "."], Some(b"{}"), 2);
    cli_expect_raw(&["--table", "--to", "json", "."], Some(b"{}"), 2);

    // `--peg -R` NoMatch reports accurate file line number.
    let peg_log = dir.write("lines.log", "k=1\nk=2\nbadline\n");
    let peg_err = run_cli(
        &[
            "--peg",
            "-R",
            "main <- { k: [a-z]+ '=' v: [0-9]+:int }",
            peg_log.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&peg_err), 5);
    assert!(
        stderr_str(&peg_err).contains(":3:") && stderr_str(&peg_err).contains(" 3 | badline"),
        "{}",
        stderr_str(&peg_err)
    );

    // `inspect` Arrow IPC stream includes schema columns.
    let arrows_p = dir.path("stream.arrows");
    cli_ok_raw(
        &[
            "fmt",
            "--to",
            "arrow:stream",
            "-o",
            arrows_p.to_str().unwrap(),
            src_csv.to_str().unwrap(),
        ],
        None,
    );
    let insp_s = cli_ok(&["inspect", "-c", arrows_p.to_str().unwrap()], None);
    assert!(
        insp_s.contains("\"arrow_framing\":\"stream\"")
            && insp_s.contains("\"columns\"")
            && !insp_s.contains("\"name\":\"alice\"")
            && insp_s.contains("\"name\":\"id\""),
        "{insp_s}"
    );
}

#[test]
fn dbsty_cli_lifecycle_sql_sq_inspect_export_and_verify() {
    let dir = TempDir::new("dbsty");
    let db_dir = dir.path("app.dbsty");
    let db_arg = db_dir.to_str().unwrap();
    let db_arg_slash = format!("{db_arg}/");

    // 1. Help & usage error checks.
    assert!(cli_ok(&["help", "db"], None).contains("stury db init"));
    assert!(cli_ok(&["db", "--help"], None).contains("stury db verify"));
    cli_expect_raw(&["db"], None, 2);
    let bad_sub = cli_err_code(&["db", "stauts", db_arg], None, 2);
    assert!(
        bad_sub.as_str().contains("status"),
        "expected did-you-mean hint: {}",
        bad_sub.as_str()
    );
    cli_expect_raw(&["--budget-bytes", "4096", "--jq", "."], Some(b"1"), 2);

    // 2. Init + duplicate init rejection.
    assert!(cli_ok(&["db", "init", "-c", db_arg], None).contains("\"status\":\"initialized\""));
    assert!(db_dir.join("CURRENT").is_file());
    cli_expect_raw(&["db", "init", db_arg], None, 5);

    // 3. Import CSV -> `users` (creates table) + upsert NDJSON into existing `users`.
    let users_csv = dir.write(
        "users.csv",
        "id,name,dept\n1,alice,eng\n2,bob,ops\n3,carol,eng\n",
    );
    let imp1_s = cli_ok(
        &[
            "db",
            "import",
            "-c",
            db_arg,
            "users",
            users_csv.to_str().unwrap(),
            "--key",
            "id",
        ],
        None,
    );
    assert!(
        imp1_s.contains("\"rows_imported\":3") && imp1_s.contains("\"created_table\":true"),
        "{imp1_s}"
    );

    // Single-table DB supports primary `_` in SQL AND default `sq`!
    assert_eq!(
        cli_ok(
            &["--sql", "-c", "SELECT COUNT(*) AS n FROM _", &db_arg_slash],
            None
        )
        .trim(),
        "{\"n\":3}"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sq",
                "-c",
                "for r in input { where r.id == 2; yield { name: r.name } }",
                &db_arg_slash,
            ],
            None
        )
        .trim(),
        "{\"name\":\"bob\"}"
    );

    // Upsert/append NDJSON into existing `users`.
    let users_ndj = dir.write(
        "more_users.ndjson",
        "{\"id\":2,\"name\":\"bobby\",\"dept\":\"ops\"}\n{\"id\":4,\"name\":\"dave\",\"dept\":\"sec\"}\n",
    );
    let imp2 = run_cli(
        &[
            "db",
            "import",
            "-c",
            db_arg,
            "users",
            users_ndj.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(code_of(&imp2), 0, "stderr={}", stderr_str(&imp2));
    assert!(
        stdout_str(&imp2).contains("\"rows_imported\":2")
            && stdout_str(&imp2).contains("\"created_table\":false"),
        "{}",
        stdout_str(&imp2)
    );

    // 4. Import Parquet into second table `orders`.
    let orders_csv = dir.write("orders.csv", "oid,uid,total\n10,1,100\n11,2,250\n12,4,50\n");
    let orders_pq = dir.path("orders.parquet");
    cli_ok_raw(
        &[
            "fmt",
            "--to",
            "parquet",
            "-o",
            orders_pq.to_str().unwrap(),
            orders_csv.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        cli_ok(
            &[
                "db",
                "import",
                "-c",
                db_arg,
                "orders",
                orders_pq.to_str().unwrap(),
                "--key",
                "oid",
            ],
            None
        )
        .contains("\"rows_imported\":3")
    );

    // 5. SQL queries directly against `.dbsty/` directory (point lookup + multi-table JOIN).
    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "-c",
                "SELECT name, dept FROM users WHERE id = 2",
                &db_arg_slash,
            ],
            None
        )
        .trim(),
        "{\"name\":\"bobby\",\"dept\":\"ops\"}"
    );

    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "-c",
                "SELECT u.name, o.total FROM users u JOIN orders o ON u.id = o.uid ORDER BY o.oid",
                &db_arg_slash,
            ],
            None
        ),
        "{\"name\":\"alice\",\"total\":100}\n{\"name\":\"bobby\",\"total\":250}\n{\"name\":\"dave\",\"total\":50}\n"
    );

    // 6. Export to CSV, Parquet, STY, and terminal table.
    let csv_s = cli_ok(&["db", "export", db_arg, "users", "--to", "csv"], None);
    assert!(
        csv_s.starts_with("id,name,dept\n")
            && csv_s.contains("1,alice,eng")
            && csv_s.contains("2,bobby,ops")
            && csv_s.contains("4,dave,sec"),
        "{csv_s}"
    );

    let exp_pq_path = dir.path("exported_users.parquet");
    cli_ok_raw(
        &[
            "db",
            "export",
            db_arg,
            "users",
            "--to",
            "parquet",
            "-o",
            exp_pq_path.to_str().unwrap(),
        ],
        None,
    );
    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "-c",
                "SELECT COUNT(*) AS n FROM _",
                exp_pq_path.to_str().unwrap(),
            ],
            None
        )
        .trim(),
        "{\"n\":4}"
    );

    assert!(cli_ok(&["db", "export", db_arg, "orders", "--table"], None).contains("(3 rows)"));

    // 7. `stury inspect my.dbsty/` and `stury db status` (JSON + YAML).
    let insp_s = cli_ok(&["inspect", "-c", &db_arg_slash], None);
    assert!(
        insp_s.contains("\"format\":\"dbsty\"")
            && insp_s.contains("\"published_commit_seq\":3")
            && insp_s.contains("\"name\":\"users\"")
            && insp_s.contains("\"name\":\"orders\"")
            && insp_s.contains("\"primary_key\":[\"id\"]")
            && insp_s.contains("\"segment_count\":"),
        "{insp_s}"
    );

    let st_yaml = cli_ok(&["db", "status", db_arg, "--to", "yaml"], None);
    assert!(
        st_yaml.as_str().contains("published_commit_seq: 3"),
        "{}",
        st_yaml.as_str()
    );

    // 8. Compact (budgeted + full) and verify clean -> corrupt detection (exit 5).
    cli_ok_raw(
        &["db", "compact", "-c", db_arg, "--budget-bytes", "8192"],
        None,
    );
    assert!(cli_ok(&["db", "compact", "-c", db_arg], None).contains("\"merged_segments\":"));

    let ver_ok = run_cli(&["db", "verify", "-c", db_arg], None);
    assert_eq!(code_of(&ver_ok), 0, "stderr={}", stderr_str(&ver_ok));
    assert!(
        stdout_str(&ver_ok).contains("\"status\":\"ok\"")
            && stdout_str(&ver_ok).contains("\"live_tables\":2"),
        "{}",
        stdout_str(&ver_ok)
    );

    // Corrupt a live SEG-*.sty file -> `db verify` must exit 5!
    let seg_file = fs::read_dir(&db_dir)
        .unwrap()
        .filter_map(Result::ok)
        .map(|e| e.path())
        .find(|p| p.extension().is_some_and(|e| e == "sty"))
        .expect("live .sty segment");
    let mut raw = fs::read(&seg_file).unwrap();
    let mid = raw.len() / 2;
    raw[mid] ^= 0xFF;
    fs::write(&seg_file, &raw).unwrap();
    cli_expect_raw(&["db", "verify", db_arg], None, 5);
}

#[test]
fn dbsty_cli_import_safety_chunking_decimal_and_zero_row_validation() {
    use std::fmt::Write as _;
    use std::sync::Arc;
    use stury::host::OsStoreVfs;
    use stury::model::columnar::{LogicalType, ScalarValue};
    use stury::ops::store::{ColumnSpec, DbEngine, DbOptions};

    let dir = TempDir::new("dbsty_import_safety");
    let db_dir = dir.path("safety.dbsty");
    let db_arg = db_dir.to_str().unwrap();

    cli_expect_raw(&["db", "init", db_arg], None, 0);

    // 1. Seed `users (id, email, name)`.
    let seed = dir.write(
        "seed.csv",
        "id,email,name\n1,a@ex.com,alice\n2,b@ex.com,bob\n",
    );
    cli_ok_raw(
        &[
            "db",
            "import",
            db_arg,
            "users",
            seed.to_str().unwrap(),
            "--key",
            "id",
        ],
        None,
    );

    // 2. Column-name mismatch MUST fail loudly naming missing columns unless `--no-header` is set.
    let mismatch = dir.write("mismatch.csv", "id,name,dept\n3,carol,eng\n");
    let err_cols = cli_err_code(
        &["db", "import", db_arg, "users", mismatch.to_str().unwrap()],
        None,
        5,
    );
    assert!(
        err_cols.contains("email") && err_cols.contains("--no-header"),
        "expected missing column name and --no-header hint: {err_cols}"
    );

    // With `--no-header`, positional mapping is explicitly allowed.
    let no_hdr = dir.write("no_hdr.csv", "3,c@ex.com,carol\n");
    cli_ok_raw(
        &[
            "db",
            "import",
            db_arg,
            "users",
            no_hdr.to_str().unwrap(),
            "--no-header",
        ],
        None,
    );

    // 3. `--key` mismatch on existing table MUST reject with exit 2.
    let extra = dir.write("extra.csv", "id,email,name\n4,d@ex.com,dave\n");
    let r_bad_key = cli_err_code(
        &[
            "db",
            "import",
            db_arg,
            "users",
            extra.to_str().unwrap(),
            "--key",
            "email",
        ],
        None,
        2,
    );
    assert!(
        r_bad_key.as_str().contains("primary key"),
        "{}",
        r_bad_key.as_str()
    );
    // Matching `--key` succeeds (also via stdin `-`).
    cli_ok_raw(
        &[
            "db", "import", db_arg, "users", "-", "--from", "csv", "--key", "id",
        ],
        Some(b"id,email,name\n4,d@ex.com,dave\n"),
    );

    // 4. 0-row import still validates schema compatibility (wrong type rejected!).
    let bad_zero_csv = dir.write("bad_zero.csv", "id,email,name\n");
    let r_bad_zero = cli_err_code(
        &[
            "db",
            "import",
            db_arg,
            "users",
            bad_zero_csv.to_str().unwrap(),
            "--header",
        ],
        None,
        5,
    );
    assert!(
        r_bad_zero.as_str().contains("incompatible"),
        "{}",
        r_bad_zero.as_str()
    );

    // 5. Arbitrary Decimal scale coercion (Int64 -> Decimal(10, 2) rescaled by 10^2).
    {
        let vfs = Arc::new(OsStoreVfs::new(db_dir.clone()));
        let db = DbEngine::open(vfs, DbOptions::read_write()).unwrap();
        let mut tx = db.begin_write().unwrap();
        tx.create_table(
            "ledger",
            vec![
                ColumnSpec {
                    name: "id".into(),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: "amount".into(),
                    logical_type: LogicalType::Decimal {
                        precision: 10,
                        scale: 2,
                    },
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        tx.commit().unwrap();
        db.close().unwrap();
    }
    let ledger_csv = dir.write("ledger.csv", "id,amount\n1,42\n2,-7\n");
    cli_ok_raw(
        &[
            "db",
            "import",
            db_arg,
            "ledger",
            ledger_csv.to_str().unwrap(),
        ],
        None,
    );
    {
        let vfs = Arc::new(OsStoreVfs::new(db_dir.clone()));
        let db = DbEngine::open_read_only(vfs, DbOptions::read_only()).unwrap();
        let rtx = db.begin_read().unwrap();
        assert_eq!(
            rtx.get("ledger", &[ScalarValue::Int64(1)]).unwrap(),
            Some(vec![
                ScalarValue::Int64(1),
                ScalarValue::Decimal128 {
                    value: 4200,
                    precision: 10,
                    scale: 2,
                },
            ])
        );
        assert_eq!(
            rtx.get("ledger", &[ScalarValue::Int64(2)]).unwrap(),
            Some(vec![
                ScalarValue::Int64(2),
                ScalarValue::Decimal128 {
                    value: -700,
                    precision: 10,
                    scale: 2,
                },
            ])
        );
    }

    // 6. Chunked multi-thousand-row import (> 4_096 rows splits across multiple WriteTx commits).
    let mut big_csv = String::from("id,v\n");
    for i in 0..5_000u64 {
        let _ = writeln!(big_csv, "{i},row_{i}");
    }
    let big_path = dir.write("big.csv", &big_csv);
    let before_seq: u64 = {
        let vfs = Arc::new(OsStoreVfs::new(db_dir.clone()));
        DbEngine::open_read_only(vfs, DbOptions::read_only())
            .unwrap()
            .status()
            .published_commit_seq
    };
    let r_big = cli_ok(
        &[
            "db",
            "import",
            "-c",
            db_arg,
            "big",
            big_path.to_str().unwrap(),
            "--key",
            "id",
        ],
        None,
    );
    assert!(
        r_big.as_str().contains("\"rows_imported\":5000"),
        "{}",
        r_big.as_str()
    );
    let after_seq: u64 = {
        let vfs = Arc::new(OsStoreVfs::new(db_dir.clone()));
        DbEngine::open_read_only(vfs, DbOptions::read_only())
            .unwrap()
            .status()
            .published_commit_seq
    };
    assert!(
        after_seq >= before_seq + 2,
        "expected chunked import to commit across >=2 transactions (before={before_seq}, after={after_seq})"
    );
    assert_eq!(
        cli_ok(
            &["--sql", "-c", "SELECT COUNT(*) AS n FROM big", db_arg],
            None
        )
        .trim(),
        "{\"n\":5000}"
    );
    cli_expect_raw(&["db", "verify", db_arg], None, 0);
}

#[test]
fn dbsty_cli_routing_exit_codes_rocksdb_guard_and_flag_validation() {
    use std::sync::Arc;
    use stury::host::OsStoreVfs;
    use stury::model::columnar::LogicalType;
    use stury::ops::store::{ColumnSpec, DbEngine, DbOptions};

    let dir = TempDir::new("routing");

    // 1. Missing <DB_DIR> returns exit 2 across db subcommands.
    let missing = dir.path("does_not_exist.dbsty");
    let missing_s = missing.to_str().unwrap();
    for args in [
        vec!["db", "status", missing_s],
        vec!["db", "verify", missing_s],
        vec!["db", "compact", missing_s],
        vec!["db", "export", missing_s, "users"],
    ] {
        cli_expect_raw(&args, None, 2);
    }

    // 2. Flag validation: empty `--key` component, inapplicable `--in-place`/`--check` on `db`,
    //    and top-level `--help` documents `db import` on `--key` and `--budget-bytes`.
    cli_expect_raw(
        &["db", "import", missing_s, "t", "f.csv", "--key", "a,,b"],
        None,
        2,
    );
    cli_expect_raw(&["db", "status", "--in-place", missing_s], None, 2);
    cli_expect_raw(&["db", "status", "--check", missing_s], None, 2);
    let help_s = cli_ok(&["--help"], None);
    assert!(
        help_s.contains("db import") && help_s.contains("--budget-bytes"),
        "expected --help to document db import --key & --budget-bytes"
    );

    // 3. RocksDB-like `CURRENT` non-dbsty dir MUST NOT be misclassified as `.dbsty/`.
    let rocks_dir = dir.path("rocksdb_like");
    fs::create_dir_all(&rocks_dir).unwrap();
    fs::write(rocks_dir.join("CURRENT"), b"MANIFEST-000001\n").unwrap();
    let rocks_err = cli_err(&["inspect", rocks_dir.to_str().unwrap()], None)
        .1
        .to_ascii_lowercase();
    assert!(
        !rocks_err.contains("dbsty") && !rocks_err.contains("superblock"),
        "RocksDB-like dir was misclassified as dbsty: {rocks_err}"
    );

    // Non-`.dbsty`-named dir with an 8 KiB non-magic CURRENT is also rejected.
    let fake8k_dir = dir.path("fake8k");
    fs::create_dir_all(&fake8k_dir).unwrap();
    fs::write(fake8k_dir.join("CURRENT"), vec![0u8; 8192]).unwrap();
    let insp_fake = run_cli(&["inspect", fake8k_dir.to_str().unwrap()], None);
    assert_ne!(code_of(&insp_fake), 0);
    assert!(
        !stderr_str(&insp_fake)
            .to_ascii_lowercase()
            .contains("superblock"),
        "fake 8KiB CURRENT was misclassified as dbsty: {}",
        stderr_str(&insp_fake)
    );

    // Valid `.dbsty` dir renamed without `.dbsty` suffix + uppercase `.DBSTY/` ARE detected!
    let renamed_dir = dir.path("renamed_store");
    cli_expect_raw(&["db", "init", renamed_dir.to_str().unwrap()], None, 0);
    let insp_ren = cli_ok(&["inspect", "-c", renamed_dir.to_str().unwrap()], None);
    assert!(
        insp_ren.as_str().contains("\"format\":\"dbsty\""),
        "{}",
        insp_ren.as_str()
    );

    let upper_dir = dir.path("UPPER.DBSTY");
    cli_expect_raw(&["db", "init", upper_dir.to_str().unwrap()], None, 0);
    assert!(
        cli_ok(&["inspect", "-c", upper_dir.to_str().unwrap()], None)
            .contains("\"format\":\"dbsty\"")
    );

    // 4. `-e`/`--exit-status` on `db export`: exit 4 on 0 rows, exit 0 on non-empty table.
    let db_dir = dir.path("multi.dbsty");
    let db_arg = db_dir.to_str().unwrap();
    cli_expect_raw(&["db", "init", db_arg], None, 0);
    {
        let vfs = Arc::new(OsStoreVfs::new(db_dir.clone()));
        let db = DbEngine::open(vfs, DbOptions::read_write()).unwrap();
        let mut tx = db.begin_write().unwrap();
        tx.create_table(
            "empty_t",
            vec![ColumnSpec {
                name: "id".into(),
                logical_type: LogicalType::Int64,
                nullable: false,
            }],
            vec![0],
        )
        .unwrap();
        tx.commit().unwrap();
        db.close().unwrap();
    }
    cli_expect_raw(&["db", "export", "-e", db_arg, "empty_t"], None, 4);

    let u_csv = dir.write("u.csv", "id,name\n1,alice\n2,bob\n");
    let o_csv = dir.write("o.csv", "oid,uid\n10,1\n");
    cli_expect_raw(
        &["db", "import", db_arg, "users", u_csv.to_str().unwrap()],
        None,
        0,
    );
    cli_expect_raw(
        &["db", "import", db_arg, "orders", o_csv.to_str().unwrap()],
        None,
        0,
    );
    cli_ok_raw(&["db", "export", "-e", db_arg, "users"], None);

    // 5. `sq` fallback error on multi-table `.dbsty/` (NOT raw `Is a directory`!) + `--jq` hint.
    let sq_err = cli_err_code(&["input", db_arg], None, 2);
    assert!(
        !sq_err.contains("Is a directory") && sq_err.contains("--sql"),
        "expected actionable hint without OS Is a directory: {sq_err}"
    );

    let jq_fb = run_cli(&["--jq", ".", db_arg], None);
    assert_eq!(
        code_of(&jq_fb),
        2,
        "expected exit 2 on --jq against .dbsty/; stderr={}",
        stderr_str(&jq_fb)
    );
    assert!(
        !stderr_str(&jq_fb).contains("Is a directory") && stderr_str(&jq_fb).contains("--sql"),
        "{}",
        stderr_str(&jq_fb)
    );

    // 6. `--with users=multi.dbsty/` resolves matching table; colliding table names across two
    //    `.dbsty/` dirs fail loudly with exit 2 instead of silently overwriting.
    assert_eq!(
        cli_ok(
            &[
                "--sql",
                "-c",
                "--with",
                &format!("users={db_arg}"),
                "SELECT COUNT(*) AS n FROM users",
            ],
            None
        )
        .trim(),
        "{\"n\":2}"
    );

    let db2_dir = dir.path("collide.dbsty");
    let db2_arg = db2_dir.to_str().unwrap();
    cli_expect_raw(&["db", "init", db2_arg], None, 0);
    cli_expect_raw(
        &["db", "import", db2_arg, "users", u_csv.to_str().unwrap()],
        None,
        0,
    );
    let collide = cli_err_code(&["--sql", "SELECT * FROM users", db_arg, db2_arg], None, 2);
    assert!(
        collide.as_str().contains("duplicate table 'users'"),
        "{}",
        collide.as_str()
    );
}

#[test]
fn dbsty_cli_index_create_list_drop() {
    let dir = TempDir::new("dbsty_idx_cli");
    let db_dir = dir.path("idx.dbsty");
    let db_arg = db_dir.to_str().unwrap();
    let docs_csv = dir.write(
        "docs.csv",
        b"id,email,tag,title,body\n1,a@x.io,rust,Rust Engine,fast storage\n2,b@x.io,rust,SQL Guide,query engine\n",
    );
    let users_csv = dir.write("users.csv", b"id,name\n1,alice\n");

    cli_expect_raw(&["db", "init", db_arg], None, 0);
    cli_expect_raw(
        &["db", "import", db_arg, "docs", docs_csv.to_str().unwrap()],
        None,
        0,
    );
    cli_expect_raw(
        &["db", "import", db_arg, "users", users_csv.to_str().unwrap()],
        None,
        0,
    );

    // 1. Default `--unique` index, explicit `--secondary`, and weighted `--search`.
    let u_out = cli_ok(
        &[
            "db",
            "index",
            "create",
            "-c",
            db_arg,
            "docs",
            "idx_email",
            "--cols",
            "email",
        ],
        None,
    );
    assert!(
        u_out.contains("\"status\":\"created\"")
            && u_out.contains("\"kind\":\"unique\"")
            && u_out.contains("\"columns\":[\"email\"]"),
        "{u_out}"
    );

    assert!(
        cli_ok(
            &[
                "db",
                "index",
                "create",
                "-c",
                db_arg,
                "docs",
                "idx_tag",
                "--cols",
                "tag",
                "--secondary",
            ],
            None
        )
        .contains("\"kind\":\"secondary\"")
    );

    let s_out = cli_ok(
        &[
            "db",
            "index",
            "create",
            "-c",
            db_arg,
            "docs",
            "idx_ft",
            "--cols",
            "title,body",
            "--search",
            "--weights",
            "2.5,1.0",
        ],
        None,
    );
    assert!(
        s_out.contains("\"kind\":\"search\"")
            && s_out.contains("\"columns\":[\"title\",\"body\"]")
            && s_out.contains("\"weights\":[2.5,1"),
        "{s_out}"
    );

    // 2. `db index list` (all tables + filtered by table).
    let la_s = cli_ok(&["db", "index", "list", "-c", db_arg], None);
    assert!(
        la_s.contains("\"name\":\"idx_email\"")
            && la_s.contains("\"name\":\"idx_tag\"")
            && la_s.contains("\"name\":\"idx_ft\""),
        "{la_s}"
    );

    let list_users = cli_ok(&["db", "index", "list", "-c", db_arg, "users"], None);
    assert!(
        list_users.as_str().contains("\"indexes\":[]"),
        "{}",
        list_users.as_str()
    );

    // 3. `db status`, `inspect`, and `db verify` surface `indexes`, `live_sidx_segments`,
    //    and `verified_sidx_segments`.
    for args in [
        vec!["db", "status", "-c", db_arg],
        vec!["inspect", "-c", db_arg],
    ] {
        let out = cli_ok(&args, None);
        assert!(
            out.contains("\"live_sidx_segments\":")
                && out.contains("\"indexes\":[")
                && out.contains("\"name\":\"idx_ft\""),
            "{out}"
        );
    }
    let ver = cli_ok(&["db", "verify", "-c", db_arg], None);
    assert!(
        ver.as_str().contains("\"verified_sidx_segments\":"),
        "{}",
        ver.as_str()
    );

    // 4. Usage error guards (missing subcommand, conflicting kinds, --weights without --search).
    cli_expect_raw(&["db", "index"], None, 2);
    cli_expect_raw(
        &[
            "db", "index", "create", db_arg, "docs", "bad", "--cols", "email", "--unique",
            "--search",
        ],
        None,
        2,
    );
    cli_expect_raw(
        &[
            "db",
            "index",
            "create",
            db_arg,
            "docs",
            "badw",
            "--cols",
            "email",
            "--weights",
            "2.0",
        ],
        None,
        2,
    );

    // 5. `db index drop` removes index cleanly and updates `db index list`.
    assert!(
        cli_ok(&["db", "index", "drop", "-c", db_arg, "idx_tag"], None)
            .contains("\"status\":\"dropped\"")
    );
    let after_s = cli_ok(&["db", "index", "list", "-c", db_arg, "docs"], None);
    assert!(
        after_s.contains("\"name\":\"idx_email\"")
            && after_s.contains("\"name\":\"idx_ft\"")
            && !after_s.contains("\"name\":\"idx_tag\""),
        "{after_s}"
    );
}

#[test]
fn cli_edit_markup_root_hint_and_spreadsheet_patch_workbook() {
    let dir = TempDir::new("edit-markup-sheet");

    // 1. XML/HTML edit error hint on unwrapped path suggests root element prefix instead of unwrapped keys.
    let html = dir.write(
        "doc.html",
        "<html><head><title>Old</title></head><body><p>Hi</p></body></html>",
    );
    let (_, se) = cli_err(
        &["edit", ".head.title = \"New\"", html.to_str().unwrap()],
        None,
    );
    assert!(
        se.contains(".html.head.title"),
        "expected root-tag hint for unwrapped HTML path, got:\n{se}"
    );

    let xml = dir.write("order.xml", "<order><id>1</id></order>");
    let (_, se_xml) = cli_err(&["edit", ".id = 2", xml.to_str().unwrap()], None);
    assert!(
        se_xml.contains(".order.id"),
        "expected root-tag hint for unwrapped XML path, got:\n{se_xml}"
    );

    // 2. CLI `stury edit` and `stury patch` surgically patch XLSX & ODS preserving formulas + recalculating.
    let csv = dir.write("book.csv", "item,qty\nwidgets,10\ngadgets,20\n");
    for ext in ["xlsx", "ods"] {
        let wb_path = dir.write(
            &format!("book.{ext}"),
            &cli_ok_raw(&["fmt", "--to", ext, csv.to_str().unwrap()], None).stdout,
        );
        let wb_arg = wb_path.to_str().unwrap();

        // Add a SUM formula in B4 and update B2 in one surgical edit --in-place.
        cli_ok_raw(
            &["edit", "-i", ".B2 = 15 | .B4 = \"=SUM(B2:B3)\"", wb_arg],
            None,
        );

        // Preview diff for changing B3 from 20 -> 25 without modifying file.
        let ds = cli_expect(&["edit", "--diff", ".B3 = 25", wb_arg], None, 1).0;
        assert!(ds.contains("B3") && ds.contains("B4"), "{ext} diff:\n{ds}");

        // Verify formula recalculation cached value (`15 + 20 = 35`) via SheetReader.
        let raw_after = fs::read(&wb_path).unwrap();
        let reader = stury::formats::sheet::SheetReader::open(&raw_after).unwrap();
        let wb = reader
            .read_workbook(&stury::formats::sheet::SheetReadOptions::default())
            .unwrap();
        let sh = &wb.sheets[0];
        let b2 = sh
            .cells
            .get(&stury::formats::sheet::CellCoord::new(1, 1))
            .unwrap();
        let b4 = sh
            .cells
            .get(&stury::formats::sheet::CellCoord::new(3, 1))
            .unwrap();
        assert_eq!(b2.value, stury::formats::sheet::CellValue::Int(15));
        assert!(b4.formula.is_some(), "{ext} lost formula in B4");
        let is_num_eq = |v: &stury::formats::sheet::CellValue, want: i64| match *v {
            stury::formats::sheet::CellValue::Int(i) => i == want,
            stury::formats::sheet::CellValue::Float(f) => (f - want as f64).abs() < 1e-9,
            _ => false,
        };
        assert!(
            is_num_eq(&b4.value, 35),
            "{ext} expected recalculated B4=35, got {:?}",
            b4.value
        );

        // Apply RFC 6902 patch via CLI `stury patch -i`.
        cli_ok_raw(
            &[
                "patch",
                "-i",
                r#"[{"op":"replace","path":"/B3","value":25}]"#,
                wb_arg,
            ],
            None,
        );
        let raw_patched = fs::read(&wb_path).unwrap();
        let wb2 = stury::formats::sheet::SheetReader::open(&raw_patched)
            .unwrap()
            .read_workbook(&stury::formats::sheet::SheetReadOptions::default())
            .unwrap();
        let b4_2 = wb2.sheets[0]
            .cells
            .get(&stury::formats::sheet::CellCoord::new(3, 1))
            .unwrap();
        assert!(
            is_num_eq(&b4_2.value, 40),
            "{ext} expected recalculated B4=40 after patch, got {:?}",
            b4_2.value
        );
    }
}

#[test]
fn cli_merge_git_refuses_compressed_ours_file() {
    let dir = TempDir::new("merge_git_gz");
    let base = dir.write("base.json", br#"{"a":1}"#);
    let theirs = dir.write("theirs.json", br#"{"a":2}"#);
    let mut gz_bytes = Vec::new();
    stury::io::compress::compress_bytes(
        stury::io::OutputCodec::Gzip,
        None,
        br#"{"a":1}"#,
        &mut gz_bytes,
    )
    .expect("gzip compress");
    let ours = dir.write("ours.json.gz", &gz_bytes);

    let out = cli_err_code(
        &[
            "merge",
            "--git",
            base.to_str().unwrap(),
            ours.to_str().unwrap(),
            theirs.to_str().unwrap(),
        ],
        None,
        2,
    );
    assert!(
        out.as_str()
            .contains("--git is not supported on compressed files"),
        "unexpected stderr: {}",
        out.as_str()
    );
    assert_eq!(
        fs::read(&ours).unwrap(),
        gz_bytes,
        "compressed ours file must remain untouched"
    );
}

#[test]
fn cli_jq_reads_comments_tags_and_xml_attrs() {
    let dir = TempDir::new("jq_facts");
    let yaml = dir.write(
        "cfg.yaml",
        b"# top\nhost: api.internal # primary\nsecret: !vault ENC_123\nitems:\n  - a # first\n  - b # second\n",
    );
    let toml = dir.write(
        "srv.toml",
        b"[server]\n# bind host\nhost = \"127.0.0.1\" # loopback\n",
    );
    let xml = dir.write(
        "book.xml",
        br#"<catalog><book id="42"><title>Stury</title></book></catalog>"#,
    );

    assert_eq!(
        cli_ok(&[
            "--jq",
            "-c",
            "{note: .host.@comment_inline[0], tag: .secret.@tag, notes: [.items[] | .@comment_inline[0]]}",
            yaml.to_str().unwrap(),
        ], None).trim(),
        r##"{"note":"# primary","tag":"!vault","notes":["# first","# second"]}"##
    );

    assert_eq!(
        cli_ok(
            &[
                "--jq",
                "-c",
                "{head: .server.host.@comment[0], inline: .server.host.@comment_inline[0]}",
                toml.to_str().unwrap(),
            ],
            None
        )
        .trim(),
        r##"{"head":"# bind host","inline":"# loopback"}"##
    );

    assert_eq!(
        cli_ok(
            &["--jq", "-r", ".catalog.book.&id", xml.to_str().unwrap()],
            None
        )
        .trim(),
        "42"
    );
}

#[test]
fn cli_parse_snippets_yaml_dups_dynamic_pivot_and_diagnostic_polish() {
    let dir = TempDir::new("diag-polish");

    // 1. YAML / TOML / XML / JSONC / JSON5 parse errors include line:col and caret snippet,
    //    and `validate` does not duplicate `stury: <file>:` in its message.
    let bad_yaml = dir.write("bad.yaml", "a: [1, 2\n");
    let bad_toml = dir.write("bad.toml", "a = [1, 2\n");
    let bad_xml = dir.write("bad.xml", "<a><b></a>");
    let bad_jsonc = dir.write("bad.jsonc", "{ /* ok */ \"a\": [1, 2 }");
    let bad_json5 = dir.write("bad.json5", "{ a: [1, 2 }");

    for (path, extra) in [
        (&bad_yaml, &[] as &[&str]),
        (&bad_toml, &[]),
        (&bad_xml, &[]),
        (&bad_jsonc, &["--from", "jsonc"]),
        (&bad_json5, &["--from", "json5"]),
    ] {
        let mut args = extra.to_vec();
        args.push(".");
        args.push(path.to_str().unwrap());
        let se = cli_err_code(&args, None, 5);
        assert!(
            se.contains(":1:") && se.contains('^'),
            "expected line:col + caret snippet for {args:?}, got:\n{se}"
        );
    }

    let val_se = cli_err_code(&["validate", bad_toml.to_str().unwrap()], None, 5);
    assert!(
        val_se.contains(":1:") && val_se.contains('^'),
        "validate should show line:col + caret:\n{val_se}"
    );
    let _dummy_schema = dir.write("dummy.schema.json", r#"{"type":"object"}"#);
    let rule_cfg = dir.write(
        "rule.toml",
        "version = 1\n[[rules]]\nfiles = [\"*.json\"]\nschema = \"dummy.schema.json\"\n",
    );
    let val_cfg_se = cli_err_code(
        &[
            "validate",
            "--config",
            rule_cfg.to_str().unwrap(),
            bad_toml.to_str().unwrap(),
        ],
        None,
        1,
    );
    assert!(
        !val_cfg_se.contains("stury: ") && val_cfg_se.contains("[syntax]"),
        "schema-mode validate should not double 'stury: ' prefix:\n{val_cfg_se}"
    );

    // 2. YAML duplicate keys refused by default in CLI queries & validate; `--dups last` overrides.
    let dup_yaml = dir.write("dup.yaml", "a: 1\na: 2\n");
    let dup_q = run_cli(&["-c", ".", dup_yaml.to_str().unwrap()], None);
    assert_eq!(code_of(&dup_q), 5, "stderr: {}", stderr_str(&dup_q));
    assert!(
        stderr_str(&dup_q).contains("duplicate key") && stderr_str(&dup_q).contains(":2:"),
        "stderr: {}",
        stderr_str(&dup_q)
    );
    let dup_v = cli_err_code(&["validate", dup_yaml.to_str().unwrap()], None, 5);
    assert!(
        dup_v.as_str().contains("duplicate key"),
        "stderr: {}",
        dup_v.as_str()
    );
    assert_eq!(
        cli_ok(
            &["--dups", "last", "-c", ".", dup_yaml.to_str().unwrap()],
            None
        )
        .trim(),
        r#"{"a":2}"#
    );

    // 3. Dynamic PIVOT preserves pivoted column names in CSV, JSON, and table output.
    let cities = dir.write(
        "cities.csv",
        "city,country,population\nOslo,NO,709000\nStockholm,SE,984000\nBergen,NO,286000\n",
    );
    let piv_out = cli_ok(
        &[
            "--sql",
            "PIVOT _ ON country USING SUM(population) GROUP BY city",
            "--to",
            "csv",
            cities.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        piv_out.starts_with("city,NO,SE\n"),
        "expected real dynamic PIVOT headers, got:\n{piv_out}"
    );

    // 4. `stury edit` with no expression returns a usage error (exit 2) even on piped empty stdin.
    cli_expect_raw(&["edit"], Some(b""), 2);

    // 5. HTML missing attribute blames `@class` at `.ul.li[0]`, not `'ul'`.
    let page = dir.write(
        "page.html",
        "<html><body><ul><li>hi</li></ul></body></html>",
    );
    let html_se = cli_err_code(
        &[
            "edit",
            ".ul.li[0].\"@class\" = \"x\"",
            page.to_str().unwrap(),
        ],
        None,
        5,
    );
    assert!(
        html_se.contains("@class") && html_se.contains(".ul.li[0]"),
        "HTML attr diagnostic should blame @class at .ul.li[0]:\n{html_se}"
    );

    // 6. XML `."#text"` edit suggests setting the element directly without `."#text"`.
    let books = dir.write(
        "books.xml",
        "<catalog><book>Alpha</book><book>Beta</book></catalog>",
    );
    let xt1_se = cli_err_code(
        &[
            "edit",
            ".book[0].\"#text\" = \"Alpha2\"",
            books.to_str().unwrap(),
        ],
        None,
        5,
    );
    assert!(
        xt1_se.contains(".catalog.book[0] ="),
        "XML #text hint should omit #text:\n{xt1_se}"
    );
    let xt2_se = cli_err_code(
        &[
            "edit",
            ".catalog.book[0].\"#text\" = \"Alpha2\"",
            books.to_str().unwrap(),
        ],
        None,
        5,
    );
    assert!(
        xt2_se.contains(".catalog.book[0] ="),
        "rooted XML #text hint should suggest direct assignment:\n{xt2_se}"
    );

    // 7. `edit --sq` on XLSX returns a clear usage error mentioning dot-path edits.
    let xlsx_path = dir.write(
        "cities.xlsx",
        &cli_ok_raw(&["fmt", "--to", "xlsx", cities.to_str().unwrap()], None).stdout,
    );
    let sq_xlsx = cli_err_code(
        &[
            "edit",
            "--sq",
            "set input.A1 = \"x\"",
            xlsx_path.to_str().unwrap(),
        ],
        None,
        2,
    );
    assert!(
        sq_xlsx.as_str().contains("dot-path"),
        "stderr: {}",
        sq_xlsx.as_str()
    );

    // 8. SQL `SELECT * FROM _.items` emits a clean SQL compile error (exit 3), not plan crash.
    let nested_json = dir.write("nested.json", r#"{"items":[1,2,3]}"#);
    let bad_from = cli_err_code(
        &[
            "--sql",
            "SELECT * FROM _.items",
            nested_json.to_str().unwrap(),
        ],
        None,
        3,
    );
    assert!(
        bad_from.as_str().contains("UNNEST"),
        "stderr: {}",
        bad_from.as_str()
    );

    // 9. CLI typo/arg polish: `stury chek <file>`, `--jsn`, `--version extra`.
    let chek = cli_err_code(&["chek", nested_json.to_str().unwrap()], None, 3);
    assert!(
        chek.as_str()
            .contains("did you mean the 'check' subcommand"),
        "stderr: {}",
        chek.as_str()
    );

    let jsn_se = cli_err_code(&["--jsn", ".", nested_json.to_str().unwrap()], None, 2);
    assert!(
        !jsn_se.contains("--sq") && jsn_se.contains("--from/--to"),
        "stderr: {jsn_se}"
    );

    cli_expect_raw(&["--version", "extra"], None, 2);

    // 10. OOM error names configured limit and suggests `--max-memory`.
    let oom_se = cli_err_code(&["--max-memory", "65536", "-n", "[range(100000)]"], None, 5);
    assert!(
        oom_se.contains("--max-memory") && oom_se.contains("65536"),
        "OOM error should mention cap and --max-memory:\n{oom_se}"
    );
}

#[test]
fn cli_cross_language_embeds_all_hosts() {
    let dir = TempDir::new("cli_cross_embeds");
    let log = dir.0.join("access.log");
    std::fs::write(&log, "1.1.1.1 200\n2.2.2.2 503\n3.3.3.3 503\n").unwrap();

    // `-R --peg` with trailing `~sql{...}` aggregates across all matched lines.
    let ps_out = cli_ok(
        &[
            "-c",
            "-R",
            "--peg",
            "line <- { ip: [0-9.]+, ' ', status: [0-9]+ :int } ~sql{ SELECT status, COUNT(*) AS n FROM input GROUP BY status ORDER BY status }",
            log.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        ps_out.contains("200") && ps_out.contains("503") && ps_out.contains("\"n\":2"),
        "stdout: {ps_out}"
    );

    // `--css` with trailing `~sq{...}`.
    let html = dir.0.join("page.html");
    std::fs::write(&html, r#"<a class="story" href="/x">hello</a>"#).unwrap();
    assert_eq!(
        cli_ok(
            &[
                "--css",
                "-r",
                "a.story text{} ~sq{ upper(input) }",
                html.to_str().unwrap(),
            ],
            None
        )
        .trim(),
        "HELLO"
    );

    // `--jsonpath` with inline predicate `~jq`.
    let jp = dir.0.join("items.json");
    std::fs::write(
        &jp,
        r#"{"items":[{"name":"a","x":2,"y":3},{"name":"b","x":1,"y":1}]}"#,
    )
    .unwrap();
    assert_eq!(
        cli_ok(
            &[
                "--jsonpath",
                "-r",
                "$.items[? ~jq(@){ .x + .y } == 5].name",
                jp.to_str().unwrap(),
            ],
            None
        )
        .trim(),
        "a"
    );

    // `--sql` with per-row scalar `~jq`.
    let nd = dir.0.join("rows.ndjson");
    std::fs::write(&nd, "{\"id\":1,\"p\":\"{\\\"k\\\":\\\"ada\\\"}\"}\n").unwrap();
    let sql_jq = cli_ok(
        &[
            "-c",
            "--sql",
            "SELECT id, ~jq(p){ fromjson | .k } AS k FROM _",
            nd.to_str().unwrap(),
        ],
        None,
    );
    assert!(
        sql_jq.as_str().contains("\"k\":\"ada\""),
        "stdout: {}",
        sql_jq.as_str()
    );
}

#[test]
fn check_sql_ddl_multi_row_pk_unique_and_nulls() {
    let dir = TempDir::new("sql-ddl-check");
    let ddl = dir.write(
        "items.sql",
        "CREATE TABLE items (\n\
           id INTEGER PRIMARY KEY,\n\
           qty INTEGER NOT NULL CHECK (qty >= 0 AND qty <= 100),\n\
           max_qty INTEGER DEFAULT 100 CHECK (max_qty >= 0),\n\
           name TEXT NOT NULL UNIQUE,\n\
           code TEXT UNIQUE\n\
         ) STRICT;\n",
    );
    let sp = ddl.to_str().unwrap();

    // Single JSON object with omitted DEFAULT column succeeds.
    cli_ok_raw(
        &["check", "--from", "json", "--schema", sp],
        Some(br#"{"id":10,"qty":5,"name":"def"}"#),
    );

    // JSON array: distinct PK/UNIQUE + multiple NULLs in nullable UNIQUE succeeds.
    cli_ok_raw(&["check", "--from", "json", "--schema", sp], Some(
            br#"[{"id":1,"qty":5,"name":"a","code":null},{"id":2,"qty":10,"name":"b","code":null}]"#,
        ));

    // JSON array duplicate PRIMARY KEY fails with exit 1 and row/pointer diagnostic.
    let arr_pk_dup = run_cli(
        &["check", "--from", "json", "--schema", sp],
        Some(br#"[{"id":1,"qty":5,"name":"a"},{"id":1,"qty":6,"name":"b"}]"#),
    );
    assert_eq!(code_of(&arr_pk_dup), 1);
    assert!(
        stderr_str(&arr_pk_dup).contains("[primary-key]")
            && stderr_str(&arr_pk_dup).contains("/1/id"),
        "stderr: {}",
        stderr_str(&arr_pk_dup)
    );

    // JSON array duplicate UNIQUE fails with exit 1.
    let arr_uniq_dup = run_cli(
        &["check", "--from", "json", "--schema", sp],
        Some(br#"[{"id":1,"qty":5,"name":"same"},{"id":2,"qty":6,"name":"same"}]"#),
    );
    assert_eq!(code_of(&arr_uniq_dup), 1);
    assert!(
        stderr_str(&arr_uniq_dup).contains("[unique]")
            && stderr_str(&arr_uniq_dup).contains("/1/name"),
        "stderr: {}",
        stderr_str(&arr_uniq_dup)
    );

    // CSV: ok, PK dup, UNIQUE dup.
    cli_ok_raw(
        &["check", "--from", "csv", "--schema", sp],
        Some(b"id,qty,max_qty,name,code\n1,5,10,a,\n2,3,10,b,\n"),
    );

    let csv_pk_dup = cli_err_code(
        &["check", "--from", "csv", "--schema", sp],
        Some(b"id,qty,max_qty,name,code\n1,5,10,a,x\n1,3,10,b,y\n"),
        1,
    );
    assert!(
        csv_pk_dup.as_str().contains("[primary-key]"),
        "stderr: {}",
        csv_pk_dup.as_str()
    );

    let csv_uniq_dup = cli_err_code(
        &["check", "--from", "csv", "--schema", sp],
        Some(b"id,qty,max_qty,name,code\n1,5,10,same,x\n2,3,10,same,y\n"),
        1,
    );
    assert!(
        csv_uniq_dup.as_str().contains("[unique]"),
        "stderr: {}",
        csv_uniq_dup.as_str()
    );

    // NDJSON: duplicate PK fails, NULL UNIQUE passes.
    cli_ok_raw(&["check", "--from", "ndjson", "--schema", sp], Some(b"{\"id\":1,\"qty\":5,\"name\":\"a\",\"code\":null}\n{\"id\":2,\"qty\":6,\"name\":\"b\",\"code\":null}\n"));

    let nd_dup = cli_err_code(
        &["check", "--from", "ndjson", "--schema", sp],
        Some(b"{\"id\":1,\"qty\":5,\"name\":\"a\"}\n{\"id\":1,\"qty\":6,\"name\":\"b\"}\n"),
        1,
    );
    assert!(
        nd_dup.as_str().contains("[primary-key]"),
        "stderr: {}",
        nd_dup.as_str()
    );

    // Quarantine with >64 duplicate rows quarantines row #65+ (never silently accepted as GOOD).
    let q_file = dir.path("quarantine.ndjson");
    let nd_70: String = (0..70)
        .map(|i| format!(r#"{{"id":1,"qty":5,"name":"n{i}"}}"#))
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    cli_ok_raw(
        &[
            "check",
            "--from",
            "ndjson",
            "--schema",
            sp,
            "--quarantine",
            q_file.to_str().unwrap(),
        ],
        Some(nd_70.as_bytes()),
    );
    let q_count = std::fs::read_to_string(&q_file)
        .unwrap()
        .lines()
        .filter(|l| !l.trim().is_empty())
        .count();
    assert_eq!(q_count, 69, "all 69 duplicate rows must be quarantined");

    // Multi-constraint transactionality: failing UNIQUE on row 2 must not poison PK for row 3.
    let tx = cli_err_code(&["check", "--from", "json", "--schema", sp],
        Some(
            br#"[{"id":1,"qty":5,"name":"dup"},{"id":2,"qty":5,"name":"dup"},{"id":2,"qty":5,"name":"ok"}]"#,
        ), 1);
    assert!(
        tx.as_str().contains("[unique]") && !tx.as_str().contains("[primary-key]"),
        "stderr: {}",
        tx.as_str()
    );

    // --dups first respects first occurrence of key within a row.
    cli_ok_raw(
        &["check", "--from", "json", "--dups", "first", "--schema", sp],
        Some(br#"[{"id":1,"id":2,"qty":5,"name":"a"},{"id":2,"qty":6,"name":"b"}]"#),
    );
}
