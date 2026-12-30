//! End-to-end CLI integration tests for directory walks, `stury.toml` config, CI reporters, and
//! safety guards:
//! directory walk/globs/.gitignore/symlink-loops, `stury.toml` config & policies,
//! CI reporters (SARIF 2.1.0, JUnit XML, GitHub Actions, GitLab, JSON) & baselines,
//! quarantine NDJSON & circuit breakers (`--max-bad-rows`, `--max-bad-ratio`),
//! sandboxed XML XInclude (`--xinclude`), and Unix SIGINT cancellation.

use std::fs;
use std::process::{Command, Stdio};

use crate::common::cli::{
    cli_err_code_in, cli_err_in, cli_expect_in, cli_expect_raw_in, cli_ok_in, cli_ok_raw_in,
    code_of, json_field as field, parse_json_scalar, run_cli_in as run_in, stderr_str, stdout_str,
    stury_bin as bin,
};
use crate::common::mocks::TempDir;
use stury::formats::xml as fxml;
use stury::model::columnar::ScalarValue;

// ============================================================================
// 1. Directory Walk, Globs, .gitignore / .sturyignore, --hidden, Symlink Loops
// ============================================================================

#[test]
fn walk_gitignore_globs_hidden_and_deterministic_order() {
    let tmp = TempDir::new("walk");
    tmp.mkdir(".git");
    tmp.write(
        ".gitignore",
        "ignored.json\nbuild/\n!keep.json\n/root_only.json\n",
    );
    tmp.write("a.json", r#"{"id":"a"}"#);
    tmp.write("ignored.json", "NOT VALID JSON");
    tmp.write("root_only.json", "NOT VALID JSON");
    tmp.write("build/gen.json", "NOT VALID JSON");
    tmp.write("sub/root_only.json", r#"{"id":"sub_root_only"}"#);
    tmp.write("sub/b.yaml", "id: b\n");
    tmp.write("sub/c.json", r#"{"id":"c"}"#);
    tmp.write(".hidden.json", r#"{"id":"hidden"}"#);
    tmp.write(".hidden_dir/nested.json", r#"{"id":"hidden_dir"}"#);
    tmp.write("notes.txt", "ignored by extension unless globbed");

    // 1. Default walk honors .gitignore, skips .git and hidden dotfiles/dotdirs,
    //    in deterministic sorted order.
    assert_eq!(
        cli_ok_in(&tmp.0, &["--no-config", "--jq", "-r", ".id", "."], None),
        "a\nb\nc\nsub_root_only\n"
    );

    // 2. --hidden includes dotfiles and dotdirectories while still skipping .git.
    assert_eq!(
        cli_ok_in(
            &tmp.0,
            &["--no-config", "--hidden", "--jq", "-r", ".id", "."],
            None
        ),
        "hidden\nhidden_dir\na\nb\nc\nsub_root_only\n"
    );

    // 2b. stury.toml [files] hidden = true enables hidden walk without --hidden.
    let cfg_dir = TempDir::new("walk_hidden_cfg");
    let cfg = cfg_dir.write("stury.toml", "[files]\nhidden = true\n");
    assert_eq!(
        cli_ok_in(
            &tmp.0,
            &["--config", cfg.to_str().unwrap(), "--jq", "-r", ".id", "."],
            None
        ),
        "hidden\nhidden_dir\na\nb\nc\nsub_root_only\n"
    );

    // 3. Globs with brace expansion `{json,yaml}`, `**`, `?`, `[abc]`, and `--exclude`.
    assert_eq!(
        cli_ok_in(
            &tmp.0,
            &[
                "--no-config",
                "--include",
                "sub/[bc].{json,yaml}",
                "--jq",
                "-r",
                ".id",
                ".",
            ],
            None
        ),
        "b\nc\n"
    );

    assert_eq!(
        cli_ok_in(
            &tmp.0,
            &[
                "--no-config",
                "--glob",
                "**/*.json",
                "--exclude",
                "sub/**",
                "--jq",
                "-r",
                ".id",
                ".",
            ],
            None
        ),
        "a\n"
    );

    // 4. --no-ignore picks up ignored.json (invalid JSON), so `check` fails!
    let out = run_in(
        Some(&tmp.0),
        &["check", "--no-config", "--no-ignore", "."],
        None,
    );
    assert_ne!(code_of(&out), 0);
    assert!(
        stderr_str(&out).contains("ignored.json"),
        "{}",
        stderr_str(&out)
    );
}

#[test]
fn walk_sturyignore_negation_and_files_from() {
    let tmp = TempDir::new("sturyignore");
    tmp.write(".sturyignore", "*.json\n!good.json\n");
    tmp.write("bad.json", "{broken");
    tmp.write("good.json", r#"{"ok":true}"#);

    cli_ok_raw_in(&tmp.0, &["check", "--no-config", "."], None);

    // --files-from reads explicit paths
    let list = tmp.write("list.txt", "good.json\n");
    cli_ok_raw_in(
        &tmp.0,
        &[
            "check",
            "--no-config",
            "--files-from",
            list.to_str().unwrap(),
        ],
        None,
    );
}

#[cfg(unix)]
#[test]
fn walk_symlink_loop_protection() {
    use std::os::unix::fs::symlink;
    let tmp = TempDir::new("symlink-loop");
    tmp.write("a/ok.json", r#"{"v":1}"#);
    symlink(&tmp.0, tmp.path("a/loop_back")).expect("create cyclic symlink");

    assert_eq!(
        cli_ok_in(&tmp.0, &["--no-config", "--jq", ".v", "."], None).trim(),
        "1"
    );
}

// ============================================================================
// 2. Project Config (`stury.toml`) Discovery, Validation & Policies
// ============================================================================

#[test]
fn config_discovery_show_validate_schema_and_policies() {
    let tmp = TempDir::new("config");
    tmp.mkdir(".git");
    tmp.write(
        "schemas/user.schema.json",
        r#"{"type":"object","required":["name"],"properties":{"name":{"type":"string"}}}"#,
    );
    tmp.write(
        "stury.toml",
        r#"version = 1

[files]
exclude = ["ignored/**"]

[fmt]
indent = 4
sort_keys = true

[[rules]]
files = ["configs/*.cfg"]
format = "jsonc"

[[rules]]
files = ["users/*.json"]
schema = "schemas/user.schema.json"
"#,
    );
    tmp.write(
        "configs/app.cfg",
        "{\n  // comment allowed by jsonc rule\n  \"a\": 1,\n}\n",
    );
    tmp.write("users/good.json", r#"{"name":"Alice"}"#);
    tmp.write("users/bad.json", r#"{"name":42}"#);
    tmp.write("ignored/broken.json", "{not valid json");
    let nested = tmp.mkdir("users/deep");

    // 1. Upward discovery from nested subdir (`stury config show --to json`).
    let j = parse_json_scalar(&cli_ok_in(
        &nested,
        &["config", "show", "--to", "json"],
        None,
    ));
    assert_eq!(*field(&j, "loaded"), ScalarValue::Bool(true));

    // 2. `stury config validate` passes on valid stury.toml & schemas.
    cli_ok_raw_in(&nested, &["config", "validate"], None);

    // 3. `stury config schema` emits valid JSON Schema.
    let sj = parse_json_scalar(&cli_ok_in(&tmp.0, &["config", "schema"], None));
    assert_eq!(*field(&sj, "title"), ScalarValue::Utf8("stury.toml".into()));

    // 4. Per-file format override (`configs/app.cfg` treated as jsonc) & `[files].exclude`.
    cli_ok_raw_in(&tmp.0, &["check", "configs/app.cfg"], None);

    // 5. Per-file schema mapping (`users/good.json` passes, `users/bad.json` fails!).
    cli_ok_raw_in(&tmp.0, &["check", "users/good.json"], None);

    cli_expect_raw_in(&tmp.0, &["check", "users/bad.json"], None, 1);

    // 6. `[fmt]` defaults (indent=4, sort_keys=true) applied, and CLI `--indent 2` wins!
    tmp.write("fmt_in.json", r#"{"b":1,"a":2}"#);
    assert_eq!(
        cli_ok_in(&tmp.0, &["fmt", "fmt_in.json"], None),
        "{\n    \"a\": 2,\n    \"b\": 1\n}\n"
    );

    assert_eq!(
        cli_ok_in(&tmp.0, &["fmt", "--indent", "2", "fmt_in.json"], None),
        "{\n  \"a\": 2,\n  \"b\": 1\n}\n"
    );

    // 7. --no-config disables stury.toml discovery.
    assert!(cli_ok_in(&nested, &["config", "--no-config", "show"], None).contains("config: none"));

    // 8. Invalid config key is rejected with did-you-mean suggestion.
    let bad_cfg = tmp.write("bad.toml", "[fmt]\nindnt = 2\n");
    let se = cli_err_code_in(
        &tmp.0,
        &["config", "validate", "--config", bad_cfg.to_str().unwrap()],
        None,
        2,
    );
    assert!(se.contains("did you mean 'indent'"), "{se}");
}

// ============================================================================
// 3. CI Reporters (SARIF 2.1.0, JUnit XML, GitHub, GitLab, JSON) & Baselines
// ============================================================================

#[test]
fn ci_reporters_sarif_junit_github_json_and_baseline_drift() {
    let tmp = TempDir::new("ci-reporters");
    tmp.write(
        "schema.json",
        r#"{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}"#,
    );
    tmp.write("ok.json", r#"{"id": 1}"#);
    tmp.write("bad.json", "{\n  \"id\": \"oops\"\n}\n");

    // 1. SARIF 2.1.0
    let sarif = parse_json_scalar(
        &cli_expect_in(
            &tmp.0,
            &[
                "check",
                "--no-config",
                "--schema",
                "schema.json",
                "--report",
                "sarif",
                "ok.json",
                "bad.json",
            ],
            None,
            1,
        )
        .0,
    );
    assert_eq!(*field(&sarif, "version"), ScalarValue::Utf8("2.1.0".into()));
    let ScalarValue::List(runs) = field(&sarif, "runs") else {
        panic!("expected runs array");
    };
    assert_eq!(runs.len(), 1);
    let driver = field(field(&runs[0], "tool"), "driver");
    assert_eq!(*field(driver, "name"), ScalarValue::Utf8("stury".into()));
    let ScalarValue::List(results) = field(&runs[0], "results") else {
        panic!("expected results array");
    };
    assert_eq!(results.len(), 1);
    assert!(matches!(
        field(&results[0], "partialFingerprints"),
        ScalarValue::Struct(_)
    ));

    // 2. JUnit XML (valid well-formed XML with passing + failing testcases)
    let xml = cli_expect_in(
        &tmp.0,
        &[
            "check",
            "--no-config",
            "--schema",
            "schema.json",
            "--report",
            "junit",
            "ok.json",
            "bad.json",
        ],
        None,
        1,
    )
    .0;
    fxml::validate(xml.as_bytes()).unwrap_or_else(|e| panic!("invalid JUnit XML ({e:?}):\n{xml}"));
    assert!(xml.contains("tests=\"2\" failures=\"1\""), "{xml}");
    assert!(xml.contains("name=\"ok.json\"/>"), "{xml}");
    assert!(xml.contains("<failure type="), "{xml}");

    // 3. GitHub Actions annotations
    let gh = cli_expect_in(
        &tmp.0,
        &[
            "check",
            "--no-config",
            "--schema",
            "schema.json",
            "--report",
            "github",
            "bad.json",
        ],
        None,
        1,
    )
    .0;
    assert!(
        gh.starts_with("::error file=bad.json,title=schema."),
        "{gh}"
    );

    // 4. Structured JSON via --ci-format alias
    let jr = parse_json_scalar(
        &cli_expect_in(
            &tmp.0,
            &[
                "check",
                "--no-config",
                "--schema",
                "schema.json",
                "--ci-format",
                "json",
                "bad.json",
            ],
            None,
            1,
        )
        .0,
    );
    assert_eq!(
        *field(field(&jr, "summary"), "errors"),
        ScalarValue::Int64(1)
    );

    // 5. Baseline workflow: create -> suppress (even after line shift!) -> fail on new -> report resolved
    cli_ok_raw_in(
        &tmp.0,
        &[
            "check",
            "--no-config",
            "--schema",
            "schema.json",
            "--update-baseline",
            "baseline.json",
            "ok.json",
            "bad.json",
        ],
        None,
    );
    assert!(tmp.path("baseline.json").is_file());

    // Shift lines in bad.json (fingerprint must stay stable!)
    tmp.write("bad.json", "\n\n\n{\n  \"id\": \"oops\"\n}\n");
    let out = run_in(
        Some(&tmp.0),
        &[
            "check",
            "--no-config",
            "--schema",
            "schema.json",
            "--baseline",
            "baseline.json",
            "ok.json",
            "bad.json",
        ],
        None,
    );
    assert_eq!(code_of(&out), 0, "stderr={}", stderr_str(&out));
    assert!(
        stderr_str(&out).contains("1 baselined, 0 new"),
        "{}",
        stderr_str(&out)
    );

    // Introduce a NEW failure -> fails with exit 1 and reports only 1 new error!
    tmp.write("bad2.json", r#"{"id": false}"#);
    let jr = parse_json_scalar(
        &cli_expect_in(
            &tmp.0,
            &[
                "check",
                "--no-config",
                "--schema",
                "schema.json",
                "--baseline",
                "baseline.json",
                "--report",
                "json",
                "ok.json",
                "bad.json",
                "bad2.json",
            ],
            None,
            1,
        )
        .0,
    );
    let sum = field(&jr, "summary");
    assert_eq!(*field(sum, "baselined"), ScalarValue::Int64(1));
    assert_eq!(*field(sum, "new"), ScalarValue::Int64(1));

    // Resolve bad.json -> baseline reports 1 resolved, exit 0!
    tmp.write("bad.json", r#"{"id": 99}"#);
    let out = run_in(
        Some(&tmp.0),
        &[
            "check",
            "--no-config",
            "--schema",
            "schema.json",
            "--baseline",
            "baseline.json",
            "ok.json",
            "bad.json",
        ],
        None,
    );
    assert_eq!(code_of(&out), 0, "stderr={}", stderr_str(&out));
    assert!(
        stderr_str(&out).contains("1 resolved"),
        "{}",
        stderr_str(&out)
    );
}

// ============================================================================
// 4. Quarantine NDJSON & Circuit Breakers (`--max-bad-rows`, `--max-bad-ratio`)
// ============================================================================

#[test]
fn quarantine_ndjson_csv_and_circuit_breakers() {
    let tmp = TempDir::new("quarantine");
    tmp.write(
        "events.ndjson",
        "{\"id\":1}\n{bad_one\n{\"id\":2}\n{bad_two\n{\"id\":3}\n",
    );

    // 1. Quarantine NDJSON within --max-bad-rows 2 succeeds and writes 2 NDJSON quarantine records.
    let qpath = tmp.path("q.ndjson");
    assert_eq!(
        cli_ok_in(
            &tmp.0,
            &[
                "--no-config",
                "--quarantine",
                qpath.to_str().unwrap(),
                "--max-bad-rows",
                "2",
                "--jq",
                ".id",
                "events.ndjson",
            ],
            None
        ),
        "1\n2\n3\n"
    );
    let q_lines: Vec<String> = fs::read_to_string(&qpath)
        .expect("read quarantine")
        .lines()
        .map(str::to_owned)
        .collect();
    assert_eq!(q_lines.len(), 2, "q={q_lines:?}");
    let q0 = parse_json_scalar(&q_lines[0]);
    assert_eq!(*field(&q0, "record"), ScalarValue::Int64(2));
    assert_eq!(*field(&q0, "text"), ScalarValue::Utf8("{bad_one".into()));

    // 2. --max-bad-rows 1 trips immediately on the 2nd bad row!
    let out = run_in(
        Some(&tmp.0),
        &[
            "check",
            "--no-config",
            "--quarantine",
            qpath.to_str().unwrap(),
            "--max-bad-rows",
            "1",
            "events.ndjson",
        ],
        None,
    );
    assert_eq!(code_of(&out), 5);
    assert!(
        stderr_str(&out).contains("--max-bad-rows 1"),
        "{}",
        stderr_str(&out)
    );

    // 3. --max-bad-ratio 0.25 trips on 2/5 = 0.40 > 0.25, passes on 0.50!
    let out = run_in(
        Some(&tmp.0),
        &[
            "check",
            "--no-config",
            "--skip-bad",
            "--max-bad-ratio",
            "0.25",
            "events.ndjson",
        ],
        None,
    );
    assert_eq!(code_of(&out), 5);
    assert!(
        stderr_str(&out).contains("--max-bad-ratio"),
        "{}",
        stderr_str(&out)
    );

    cli_ok_raw_in(
        &tmp.0,
        &[
            "check",
            "--no-config",
            "--skip-bad",
            "--max-bad-ratio",
            "0.50",
            "events.ndjson",
        ],
        None,
    );

    // 4. CSV quarantine filters malformed rows while valid rows flow through SQL!
    tmp.write("rows.csv", "id,name\n1,alice\n2,bob,extra_col\n3,carol\n");
    let qcsv = tmp.path("qcsv.ndjson");
    assert_eq!(
        cli_ok_in(
            &tmp.0,
            &[
                "--no-config",
                "--quarantine",
                qcsv.to_str().unwrap(),
                "--max-bad-rows",
                "1",
                "--sql",
                "SELECT name FROM _ ORDER BY id",
                "--to",
                "raw",
                "rows.csv",
            ],
            None
        ),
        "alice\ncarol\n"
    );
    let qcsv_txt = fs::read_to_string(&qcsv).expect("read qcsv");
    assert!(qcsv_txt.contains("extra_col"), "{qcsv_txt}");
}

// ============================================================================
// 5. XML XInclude (`--xinclude`, `--xinclude-base`): normal, text, fallback,
//    path traversal, URI schemes, cycles, symlink escape
// ============================================================================

#[test]
fn xml_xinclude_normal_text_fallback_and_security_guards() {
    let tmp = TempDir::new("xinclude");
    tmp.write("outside.xml", "<secret>NOPE</secret>");
    let root = tmp.mkdir("jail");
    tmp.write(
        "jail/child.xml",
        "<?xml version=\"1.0\"?><item>from-child</item>",
    );
    tmp.write("jail/note.txt", "1 < 2 & 3");
    tmp.write(
        "jail/main.xml",
        r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude">
  <!-- <xi:include href="../outside.xml"/> -->
  <xi:include href="child.xml"/>
  <raw><xi:include href="note.txt" parse="text"/></raw>
  <fb><xi:include href="missing.xml"><xi:fallback><ok>fallback-hit</ok></xi:fallback></xi:include></fb>
</doc>"#,
    );

    // 1. Normal XML include + parse="text" escaping + <xi:fallback> + ignored comment.
    assert_eq!(
        cli_ok_in(
            &root,
            &[
                "--no-config",
                "--xinclude",
                "--xpath",
                "concat(/doc/item, '|', /doc/raw, '|', /doc/fb/ok)",
                "-r",
                "main.xml",
            ],
            None
        )
        .trim(),
        "from-child|1 < 2 & 3|fallback-hit"
    );

    // 2. Path traversal (`../outside.xml`) is ALWAYS forbidden even with <xi:fallback>!
    tmp.write(
        "jail/traversal.xml",
        r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="../outside.xml"><xi:fallback><ok/></xi:fallback></xi:include></doc>"#,
    );
    let out = run_in(
        Some(&root),
        &["validate", "--no-config", "--xinclude", "traversal.xml"],
        None,
    );
    assert_ne!(code_of(&out), 0);
    assert!(
        stderr_str(&out).contains("escapes workspace root"),
        "{}",
        stderr_str(&out)
    );

    // 3. Forbidden URI scheme (`http://...`) rejected.
    tmp.write(
        "jail/http.xml",
        r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="http://example.com/a.xml"/></doc>"#,
    );
    let out = run_in(
        Some(&root),
        &["validate", "--no-config", "--xinclude", "http.xml"],
        None,
    );
    assert_ne!(code_of(&out), 0);
    assert!(
        stderr_str(&out).contains("forbidden"),
        "{}",
        stderr_str(&out)
    );

    // 4. Circular include (`a.xml -> b.xml -> a.xml`) rejected with cycle diagnostic.
    tmp.write(
        "jail/a.xml",
        r#"<a xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="b.xml"/></a>"#,
    );
    tmp.write(
        "jail/b.xml",
        r#"<b xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="a.xml"/></b>"#,
    );
    let (_, out) = cli_err_in(
        &root,
        &["validate", "--no-config", "--xinclude", "a.xml"],
        None,
    );
    assert!(out.contains("cycle"), "{}", out.as_str());

    // 5. Symlink escaping base directory is rejected on Unix.
    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        symlink(tmp.path("outside.xml"), root.join("escape.xml")).expect("symlink");
        tmp.write(
            "jail/sym.xml",
            r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="escape.xml"/></doc>"#,
        );
        let (_, out) = cli_err_in(
            &root,
            &["validate", "--no-config", "--xinclude", "sym.xml"],
            None,
        );
        assert!(out.contains("escapes"), "{}", out.as_str());
    }
}

// ============================================================================
// 6. SIGINT Cancellation (Unix)
// ============================================================================

#[cfg(unix)]
#[test]
fn sigint_cancels_long_running_query_with_exit_130() {
    use std::io::{BufRead, BufReader};
    // Emit a sentinel line first (--unbuffered) so we know stury installed its SIGINT handler
    // and entered the VM loop before sending SIGINT.
    let mut child = Command::new(bin())
        .args([
            "--no-config",
            "--unbuffered",
            "--jq",
            "-n",
            "1, until(false; . + 1)",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn stury");

    let mut reader = BufReader::new(child.stdout.take().expect("stdout pipe"));
    let mut first_line = String::new();
    let n = reader.read_line(&mut first_line).expect("read sentinel");
    assert!(n > 0 && first_line.trim() == "1", "got={first_line:?}");

    let pid = child.id().to_string();
    let kill_st = Command::new("kill")
        .args(["-INT", &pid])
        .status()
        .expect("send SIGINT");
    assert!(kill_st.success());

    let out = child.wait_with_output().expect("wait stury");
    assert_eq!(
        code_of(&out),
        130,
        "expected exit code 130 on SIGINT, got status={:?}, stderr={}",
        out.status,
        stderr_str(&out)
    );
    assert!(
        stderr_str(&out).contains("interrupted"),
        "expected interrupted diagnostic, got: {}",
        stderr_str(&out)
    );
}

// ============================================================================
// 7. Adversarial Security, DoS, and Correctness Tests
// ============================================================================

#[test]
fn untrusted_stury_toml_rejects_quarantine_and_path_escapes() {
    let tmp = TempDir::new("toml-jail");
    tmp.write("outside.schema.json", r#"{"type":"object"}"#);
    tmp.write("outside_bl.json", r#"{"version":1,"entries":[]}"#);
    let repo = tmp.mkdir("repo");
    tmp.write("repo/ok.json", r#"{"a":1}"#);

    // 1. `[check].quarantine` is disallowed in stury.toml (prevents arbitrary local file overwrite).
    tmp.write(
        "repo/stury.toml",
        "version = 1\n[check]\nquarantine = \"../pwned.ndjson\"\n",
    );
    cli_expect_raw_in(&repo, &["check", "ok.json"], None, 2);
    assert!(!tmp.path("pwned.ndjson").exists());

    // 2. `[check].baseline` escaping root via `..` is rejected when discovered automatically.
    tmp.write(
        "repo/stury.toml",
        "version = 1\n[check]\nbaseline = \"../outside_bl.json\"\n",
    );
    let out = cli_err_code_in(&repo, &["check", "ok.json"], None, 2);
    assert!(out.contains("escapes"), "{}", out.as_str());

    // 3. `[[rules]].schema` escaping root via `..` or absolute path is rejected.
    tmp.write(
        "repo/stury.toml",
        "version = 1\n[[rules]]\nfiles = [\"*.json\"]\nschema = \"../outside.schema.json\"\n",
    );
    let out = cli_err_code_in(&repo, &["check", "ok.json"], None, 2);
    assert!(out.contains("escapes"), "{}", out.as_str());

    // 4. `[defaults].lib_dirs` escaping root via `..` or absolute path is rejected.
    tmp.write(
        "repo/stury.toml",
        "version = 1\n[defaults]\nlib_dirs = [\"../outside_lib\"]\n",
    );
    let out = cli_err_code_in(&repo, &["check", "ok.json"], None, 2);
    assert!(out.contains("escapes"), "{}", out.as_str());

    // 5. Symlink inside repo pointing outside root is rejected for schema.
    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        symlink(
            tmp.path("outside.schema.json"),
            repo.join("sneaky.schema.json"),
        )
        .expect("symlink");
        tmp.write(
            "repo/stury.toml",
            "version = 1\n[[rules]]\nfiles = [\"*.json\"]\nschema = \"sneaky.schema.json\"\n",
        );
        let out = cli_err_code_in(&repo, &["check", "ok.json"], None, 2);
        assert!(out.contains("escapes"), "{}", out.as_str());
    }
}

#[cfg(unix)]
#[test]
fn walk_ignores_symlink_diamond_dos_and_out_of_repo_dir_symlinks() {
    use std::os::unix::fs::symlink;
    let tmp = TempDir::new("walk-symlink-dos");
    // Out-of-repo directory with broken JSON must NOT be walked via symlink.
    let outside = tmp.mkdir("outside");
    tmp.write("outside/broken.json", "{not json");

    let repo = tmp.mkdir("repo");
    tmp.write("repo/ok.json", r#"{"ok":1}"#);
    symlink(&outside, repo.join("sub_outside")).expect("symlink outside");

    // 22-level acyclic symlink diamond (would visit leaf 2^22 = 4M times if dir symlinks followed).
    for i in 0..=22 {
        tmp.mkdir(&format!("repo/d{i}"));
    }
    tmp.write("repo/d22/leaf.json", r#"{"leaf":true}"#);
    for i in 0..22 {
        let next = format!("../d{}", i + 1);
        symlink(&next, repo.join(format!("d{i}/a"))).expect("diamond a");
        symlink(&next, repo.join(format!("d{i}/b"))).expect("diamond b");
    }

    let t0 = std::time::Instant::now();
    cli_ok_raw_in(&repo, &["check", "--no-config", "."], None);
    assert!(
        t0.elapsed().as_secs() < 5,
        "walk should finish immediately without following dir symlinks"
    );
}

#[test]
fn xinclude_adversarial_dangling_symlink_budget_xpointer_fallback_doctype_prolog() {
    let tmp = TempDir::new("xinclude-adv");
    let root = tmp.mkdir("jail");
    tmp.write("jail/child.xml", "<item>ok</item>");

    // 1. Dangling symlink escaping jail MUST be Forbidden (never trigger <xi:fallback>).
    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        symlink("/nonexistent/outside/secret.xml", root.join("dangling.xml")).expect("symlink");
        tmp.write(
            "jail/use_dangling.xml",
            r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="dangling.xml"><xi:fallback><leaked/></xi:fallback></xi:include></doc>"#,
        );
        let out = run_in(
            Some(&root),
            &["validate", "--no-config", "--xinclude", "use_dangling.xml"],
            None,
        );
        assert_ne!(code_of(&out), 0);
        assert!(
            stderr_str(&out).contains("dangling symlink"),
            "stderr={}",
            stderr_str(&out)
        );
    }

    // 2. Nested chain memory budget cap (live stack + output must stay <= --max-memory).
    let pad = "a".repeat(12 * 1024);
    for i in 0..6 {
        let body = if i + 1 < 6 {
            format!(
                r#"<n{i} xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="c{}.xml"/><p>{pad}</p></n{i}>"#,
                i + 1
            )
        } else {
            format!("<n{i}><p>{pad}</p></n{i}>")
        };
        tmp.write(&format!("jail/c{i}.xml"), body);
    }
    let out = run_in(
        Some(&root),
        &[
            "validate",
            "--no-config",
            "--xinclude",
            "--max-memory",
            "40960",
            "c0.xml",
        ],
        None,
    );
    assert_ne!(code_of(&out), 0);
    assert!(
        stderr_str(&out).contains("limit exceeded"),
        "stderr={}",
        stderr_str(&out)
    );

    // 3. `xpointer` and non-UTF-8 `encoding` are rejected instead of silently ignored.
    tmp.write(
        "jail/xp.xml",
        r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="child.xml" xpointer="element(/1)"/></doc>"#,
    );
    let out = run_in(
        Some(&root),
        &["validate", "--no-config", "--xinclude", "xp.xml"],
        None,
    );
    assert_ne!(code_of(&out), 0);
    assert!(
        stderr_str(&out).contains("xpointer"),
        "stderr={}",
        stderr_str(&out)
    );

    tmp.write("jail/plain.txt", "hello");
    tmp.write(
        "jail/enc.xml",
        r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="plain.txt" parse="text" encoding="iso-8859-1"/></doc>"#,
    );
    let out = run_in(
        Some(&root),
        &["validate", "--no-config", "--xinclude", "enc.xml"],
        None,
    );
    assert_ne!(code_of(&out), 0);
    assert!(
        stderr_str(&out).contains("encoding"),
        "stderr={}",
        stderr_str(&out)
    );

    // 4. `<xi:fallback>` must ONLY match direct children of `<xi:include>`, never nested `<other><xi:fallback>`.
    tmp.write(
        "jail/nested_fb.xml",
        r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="missing.xml"><other><xi:fallback><wrong/></xi:fallback></other></xi:include></doc>"#,
    );
    cli_err_in(
        &root,
        &["validate", "--no-config", "--xinclude", "nested_fb.xml"],
        None,
    );

    // 5. DOCTYPE containing a comment with an apostrophe AND prolog comment before DOCTYPE.
    tmp.write(
        "jail/prolog_child.xml",
        "<?xml version=\"1.0\"?><!-- license: don't panic --><!DOCTYPE item [ <!-- don't latch --> ]><item>clean</item>",
    );
    tmp.write(
        "jail/prolog_main.xml",
        r#"<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="prolog_child.xml"/></doc>"#,
    );
    assert_eq!(
        cli_ok_in(
            &root,
            &[
                "--no-config",
                "--xinclude",
                "--xpath",
                "string(/doc/item)",
                "-r",
                "prolog_main.xml",
            ],
            None
        )
        .trim(),
        "clean"
    );
}

#[test]
fn quarantine_multifile_cumulative_csv_utf8_unterminated_and_schema() {
    let tmp = TempDir::new("quarantine-adv");
    tmp.write("f1.ndjson", "{\"id\":1}\n{bad_1\n");
    tmp.write("f2.ndjson", "{\"id\":2}\n{bad_2\n");
    let q = tmp.path("multi.ndjson");

    // 1. Multi-file --jq appends quarantined records from BOTH files without truncating.
    assert_eq!(
        cli_ok_in(
            &tmp.0,
            &[
                "--no-config",
                "--quarantine",
                q.to_str().unwrap(),
                "--max-bad-rows",
                "2",
                "--jq",
                ".id",
                "f1.ndjson",
                "f2.ndjson",
            ],
            None
        ),
        "1\n2\n"
    );
    let qlines: Vec<_> = fs::read_to_string(&q)
        .unwrap()
        .lines()
        .map(str::to_owned)
        .collect();
    assert_eq!(qlines.len(), 2, "both files must append: {qlines:?}");

    // 2. Cumulative --max-bad-rows 1 trips across files AND aborts CI `check --report json` immediately!
    let out = run_in(
        Some(&tmp.0),
        &[
            "check",
            "--no-config",
            "--report",
            "json",
            "--quarantine",
            q.to_str().unwrap(),
            "--max-bad-rows",
            "1",
            "f1.ndjson",
            "f2.ndjson",
        ],
        None,
    );
    assert_eq!(code_of(&out), 5, "stderr={}", stderr_str(&out));
    assert!(
        stderr_str(&out).contains("circuit breaker tripped"),
        "{}",
        stderr_str(&out)
    );

    // 3. CSV invalid UTF-8 row + unterminated quote row are quarantined cleanly without
    //    crashing or swallowing subsequent valid rows!
    let mut csv_bytes = b"id,name\n1,alice\n2,".to_vec();
    csv_bytes.extend_from_slice(&[0xFF, 0xFE]);
    csv_bytes.extend_from_slice(b"\n3,\"unterminated\n4,carol\n5,dave\n");
    tmp.write("tricky.csv", csv_bytes);
    let qcsv = tmp.path("tricky_q.ndjson");
    assert_eq!(
        cli_ok_in(
            &tmp.0,
            &[
                "--no-config",
                "--quarantine",
                qcsv.to_str().unwrap(),
                "--max-bad-rows",
                "2",
                "--sql",
                "SELECT name FROM _ ORDER BY id",
                "--to",
                "raw",
                "tricky.csv",
            ],
            None
        ),
        "alice\ncarol\ndave\n"
    );
    let qcsv_lines: Vec<_> = fs::read_to_string(&qcsv)
        .unwrap()
        .lines()
        .map(str::to_owned)
        .collect();
    assert_eq!(qcsv_lines.len(), 2, "qcsv={qcsv_lines:?}");

    // 4. `check --schema` on CSV quarantines both syntax-broken AND schema-failing rows in ONE file.
    tmp.write(
        "row.schema.json",
        r#"{"type":"object","required":["id","name"],"properties":{"id":{"type":"integer","minimum":1},"name":{"type":"string"}}}"#,
    );
    tmp.write(
        "mixed.csv",
        "id,name\n1,alice\n-5,bad_id\n2,bob,extra\n3,carol\n",
    );
    let qsch = tmp.path("qschema.ndjson");
    cli_ok_raw_in(
        &tmp.0,
        &[
            "check",
            "--no-config",
            "--schema",
            "row.schema.json",
            "--quarantine",
            qsch.to_str().unwrap(),
            "--max-bad-rows",
            "2",
            "mixed.csv",
        ],
        None,
    );
    let qsch_lines: Vec<_> = fs::read_to_string(&qsch)
        .unwrap()
        .lines()
        .map(str::to_owned)
        .collect();
    assert_eq!(qsch_lines.len(), 2, "qsch={qsch_lines:?}");
}

#[test]
fn empty_walk_ci_reports_dotfiles_gitignore_and_config_precedence() {
    let tmp = TempDir::new("ci-empty-walk");
    let empty = tmp.mkdir("empty");

    // 1. Empty directory walk emits valid empty SARIF 2.1.0 and JUnit XML.
    let sarif = parse_json_scalar(&cli_ok_in(
        &empty,
        &["check", "--no-config", "--report", "sarif", "."],
        None,
    ));
    assert_eq!(*field(&sarif, "version"), ScalarValue::Utf8("2.1.0".into()));

    let xml = cli_ok_in(
        &empty,
        &["check", "--no-config", "--report", "junit", "."],
        None,
    );
    fxml::validate(xml.as_bytes()).unwrap_or_else(|e| panic!("invalid JUnit XML: {e:?}\n{xml}"));
    assert!(xml.contains("tests=\"0\" failures=\"0\""), "{xml}");

    // 2. Hidden dotfiles/dotdirs like `.github/workflows/ci.yml` and `.eslintrc.json` are skipped
    //    by default until `--hidden` is passed, while `.gitignore` is NOT honored outside a git work tree.
    let nogit = tmp.mkdir("nogit");
    tmp.write("nogit/.gitignore", "ignored.json\n");
    tmp.write("nogit/ignored.json", r#"{"k":"not_ignored_outside_git"}"#);
    tmp.write("nogit/.github/workflows/ci.yml", "k: gh_ci\n");
    tmp.write("nogit/.eslintrc.json", r#"{"k":"eslint"}"#);
    let got = cli_ok_in(&nogit, &["--no-config", "--jq", "-r", ".k", "."], None);
    assert!(!got.contains("gh_ci"), "{got}");
    assert!(!got.contains("eslint"), "{got}");
    assert!(got.contains("not_ignored_outside_git"), "{got}");

    let got_hid = cli_ok_in(
        &nogit,
        &["--no-config", "--hidden", "--jq", "-r", ".k", "."],
        None,
    );
    assert!(got_hid.contains("gh_ci"), "{got_hid}");
    assert!(got_hid.contains("eslint"), "{got_hid}");
    assert!(got_hid.contains("not_ignored_outside_git"), "{got_hid}");

    // 3. `stury check --output out.sarif .` succeeds when `stury.toml` sets `[check] report = "sarif"`.
    let cfgdir = tmp.mkdir("cfgprec");
    tmp.write(
        "cfgprec/stury.toml",
        "version = 1\n[check]\nreport = \"sarif\"\n",
    );
    tmp.write("cfgprec/a.json", r#"{"ok":true}"#);
    let out_sarif = cfgdir.join("out.sarif");
    cli_ok_raw_in(
        &cfgdir,
        &["check", "--output", out_sarif.to_str().unwrap(), "."],
        None,
    );
    let s = parse_json_scalar(&fs::read_to_string(&out_sarif).unwrap());
    assert_eq!(*field(&s, "version"), ScalarValue::Utf8("2.1.0".into()));

    // 4. Extra positionals on `stury config show ...` and `--xinclude` on `edit`/`inspect`/`config` rejected.
    cli_expect_raw_in(&cfgdir, &["config", "show", "show"], None, 2);
    for args in [
        &["edit", "--no-config", "--xinclude", ".a = 1", "a.json"][..],
        &["inspect", "--no-config", "--xinclude", "a.json"][..],
        &["config", "--no-config", "--xinclude", "show"][..],
    ] {
        cli_expect_raw_in(&cfgdir, args, None, 2);
    }

    // 5. Syntax-error baseline fingerprints stay line-independent across line shifts!
    let syn = tmp.mkdir("synbl");
    tmp.write("synbl/bad.json", "{\n  \"a\": \n}\n");
    cli_ok_raw_in(
        &syn,
        &[
            "check",
            "--no-config",
            "--update-baseline",
            "bl.json",
            "bad.json",
        ],
        None,
    );
    // Shift lines down in bad.json!
    tmp.write("synbl/bad.json", "\n\n\n\n{\n  \"a\": \n}\n");
    let out = run_in(
        Some(&syn),
        &["check", "--no-config", "--baseline", "bl.json", "bad.json"],
        None,
    );
    assert_eq!(code_of(&out), 0, "stderr={}", stderr_str(&out));
    assert!(
        stderr_str(&out).contains("1 baselined, 0 new"),
        "stderr={}",
        stderr_str(&out)
    );
}

#[test]
fn stury_toml_default_query_lang_precedence_and_subcommands() {
    let tmp = TempDir::new("default-query-lang");
    let proj = tmp.mkdir("proj");
    tmp.write("proj/data.json", r#"{"a":41,"name":"ada"}"#);
    tmp.write("proj/filter.jq", ".a + 1\n");
    tmp.write("proj/filter.sq", "input.a + 1\n");

    // 1. Without stury.toml, bare query defaults to jq and hints `--sq` on sq syntax.
    assert_eq!(
        cli_ok_in(&proj, &[".a + 1", "data.json"], None).trim(),
        "42"
    );

    let bare_sq_hint = run_in(
        Some(&proj),
        &["for x in input { yield x }", "data.json"],
        None,
    );
    assert_eq!(code_of(&bare_sq_hint), 3);
    assert!(
        stderr_str(&bare_sq_hint).contains("--sq")
            && stderr_str(&bare_sq_hint).contains("defaults.query_lang"),
        "expected sq cross-dialect hint, got: {}",
        stderr_str(&bare_sq_hint)
    );

    // 2. With `defaults.query_lang = "sq"` in stury.toml, bare query, repl, and mcp default to sq.
    tmp.write(
        "proj/stury.toml",
        "version = 1\n[defaults]\nquery_lang = \"sq\"\n",
    );
    assert_eq!(
        cli_ok_in(&proj, &["input.a + 1", "data.json"], None).trim(),
        "42"
    );

    // Explicit `--jq` overrides `defaults.query_lang = "sq"`.
    assert_eq!(
        cli_ok_in(&proj, &["--jq", ".a + 1", "data.json"], None).trim(),
        "42"
    );

    // `-f filter.jq` extension auto-detection overrides `defaults.query_lang = "sq"`.
    assert_eq!(
        cli_ok_in(&proj, &["-f", "filter.jq", "data.json"], None).trim(),
        "42"
    );

    // `--no-config` ignores stury.toml and returns to jq default (while `-f filter.sq` still detects sq).
    assert_eq!(
        cli_ok_in(&proj, &["--no-config", ".a + 1", "data.json"], None).trim(),
        "42"
    );

    assert_eq!(
        cli_ok_in(
            &proj,
            &["--no-config", "-f", "filter.sq", "data.json"],
            None
        )
        .trim(),
        "42"
    );

    // `stury edit` keeps dot-path edit syntax even when `defaults.query_lang = "sq"`.
    assert!(cli_ok_in(&proj, &["edit", ".a = 99", "data.json"], None).contains("\"a\":99"));

    // `stury repl` inherits `defaults.query_lang = "sq"`.
    assert_eq!(
        cli_ok_in(&proj, &["repl", "data.json"], Some(b"input.name\n:quit\n")).trim(),
        "\"ada\""
    );

    // `stury --mcp` inherits `defaults.query_lang = "sq"` when `lang` is omitted.
    let mcp_msg = r#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"stury_query","arguments":{"filter":"input.a + 1","path":"data.json"}}}"#;
    let mcp_sq = run_in(
        Some(&proj),
        &["--mcp"],
        Some(format!("{mcp_msg}\n").as_bytes()),
    );
    assert_eq!(code_of(&mcp_sq), 0, "stderr={}", stderr_str(&mcp_sq));
    assert!(
        stdout_str(&mcp_sq).contains("42") && stdout_str(&mcp_sq).contains("\"isError\":false"),
        "stdout={}",
        stdout_str(&mcp_sq)
    );

    // `config show`, `config show --to json`, `config validate`, and `config schema` reflect `query_lang`.
    assert!(cli_ok_in(&proj, &["config", "show"], None).contains("defaults.query_lang: sq"));

    assert!(
        cli_ok_in(&proj, &["config", "show", "--to", "json"], None)
            .contains("\"query_lang\": \"sq\"")
    );

    cli_ok_raw_in(&proj, &["config", "validate"], None);

    assert!(cli_ok_in(&proj, &["config", "schema"], None).contains("\"query_lang\""));

    // Invalid `query_lang` in stury.toml fails with usage error exit 2.
    let bad_dir = tmp.mkdir("bad");
    tmp.write("bad/stury.toml", "[defaults]\nquery_lang = \"bogus\"\n");
    let bad_cfg = run_in(Some(&bad_dir), &["config", "show"], None);
    assert_eq!(code_of(&bad_cfg), 2);
    assert!(
        stderr_str(&bad_cfg).contains("invalid 'defaults.query_lang'"),
        "stderr={}",
        stderr_str(&bad_cfg)
    );
}
