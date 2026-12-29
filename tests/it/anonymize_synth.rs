//! Integration tests for `stury anonymize`, `stury synth`, and hardened sketch profiles.

use std::fs;
use std::path::PathBuf;
use std::process::{Command, Output};
use std::sync::atomic::{AtomicU64, Ordering};

use stury::model::sketches::DdSketch;
use stury::ops::anonymize::{AnonMode, AnonRule, AnonymizeOptions, Anonymizer, derive_tag};
use stury::ops::schema::{InferOptions, SchemaInferrer};
use stury::ops::synth::SynthProfile;

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

fn stury_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_stury"))
}

fn temp_dir(label: &str) -> PathBuf {
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "stury_anon_synth_{}_{}_{}",
        label,
        std::process::id(),
        id
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn run_stury(args: &[&str]) -> Output {
    Command::new(stury_bin()).args(args).output().unwrap()
}

#[test]
fn anonymize_hmac_referential_preservation_and_per_field_isolation() {
    let key = b"0123456789abcdef0123456789abcdef";
    let t1 = derive_tag(key, "email", "", b"alice@example.com");
    let t2 = derive_tag(key, "email", "", b"alice@example.com");
    assert_eq!(t1, t2);
    // Length-prefixed domain separation prevents delimiter collisions.
    assert_ne!(
        derive_tag(key, "a\0b", "c", b"d"),
        derive_tag(key, "a", "b\0c", b"d")
    );

    let opts = AnonymizeOptions {
        rules: vec![
            AnonRule::parse_cli("primary_email=email").unwrap(),
            AnonRule::parse_cli("backup_email=email").unwrap(),
        ],
        per_field: false,
        ..Default::default()
    };
    let mut anon = Anonymizer::new(key, AnonMode::Pseudonymize, opts.clone()).unwrap();
    let src = br#"{"primary_email":"alice@secret.org","backup_email":"alice@secret.org"}"#;
    let (out, _) = anon.anonymize_ndjson(src, false).unwrap();
    let parsed: String = String::from_utf8(out).unwrap();
    // Both fields share the same pseudonym when per_field == false.
    let v1 = parsed
        .split("\"primary_email\":\"")
        .nth(1)
        .unwrap()
        .split('"')
        .next()
        .unwrap();
    let v2 = parsed
        .split("\"backup_email\":\"")
        .nth(1)
        .unwrap()
        .split('"')
        .next()
        .unwrap();
    assert_eq!(v1, v2);
    assert!(v1.ends_with(".invalid"));

    let mut opts_pf = opts;
    opts_pf.per_field = true;
    let mut anon_pf = Anonymizer::new(key, AnonMode::Pseudonymize, opts_pf).unwrap();
    let (out_pf, _) = anon_pf.anonymize_ndjson(src, false).unwrap();
    let parsed_pf = String::from_utf8(out_pf).unwrap();
    let pv1 = parsed_pf
        .split("\"primary_email\":\"")
        .nth(1)
        .unwrap()
        .split('"')
        .next()
        .unwrap();
    let pv2 = parsed_pf
        .split("\"backup_email\":\"")
        .nth(1)
        .unwrap()
        .split('"')
        .next()
        .unwrap();
    assert_ne!(pv1, pv2);
}

#[test]
fn anonymize_preserves_comments_in_jsonc_yaml_and_toml() {
    let dir = temp_dir("cst_comments");
    let key_hex = "hex:0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20";

    // JSONC
    let jsonc = dir.join("cfg.jsonc");
    fs::write(
        &jsonc,
        "{\n  // operator contact comment\n  \"email\": \"ops@secret.example\"\n}\n",
    )
    .unwrap();
    let res = run_stury(&[
        "anonymize",
        "--secret-key",
        key_hex,
        "--rule",
        "email=email",
        jsonc.to_str().unwrap(),
    ]);
    assert!(
        res.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&res.stderr)
    );
    let out = String::from_utf8(res.stdout).unwrap();
    assert!(out.contains("// operator contact comment"), "{out}");
    assert!(out.contains(".invalid"), "{out}");
    assert!(!out.contains("ops@secret.example"), "{out}");

    // YAML
    let yaml = dir.join("cfg.yaml");
    fs::write(
        &yaml,
        "# keep yaml comment\nuser:\n  email: alice@secret.example # inline note\n",
    )
    .unwrap();
    let res_y = run_stury(&[
        "anonymize",
        "--secret-key",
        key_hex,
        "--rule",
        "user.email=email",
        yaml.to_str().unwrap(),
    ]);
    assert!(
        res_y.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&res_y.stderr)
    );
    let out_y = String::from_utf8(res_y.stdout).unwrap();
    assert!(out_y.contains("# keep yaml comment"), "{out_y}");
    assert!(out_y.contains("# inline note"), "{out_y}");
    assert!(!out_y.contains("alice@secret.example"), "{out_y}");

    // TOML
    let toml = dir.join("cfg.toml");
    fs::write(
        &toml,
        "# keep toml comment\n[owner]\nemail = \"bob@secret.example\"\n",
    )
    .unwrap();
    let res_t = run_stury(&[
        "anonymize",
        "--secret-key",
        key_hex,
        "--rule",
        "owner.email=email",
        toml.to_str().unwrap(),
    ]);
    assert!(
        res_t.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&res_t.stderr)
    );
    let out_t = String::from_utf8(res_t.stdout).unwrap();
    assert!(out_t.contains("# keep toml comment"), "{out_t}");
    assert!(!out_t.contains("bob@secret.example"), "{out_t}");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn anonymize_key_file_size_perms_hex_ws_seed_report_and_emit_map_refusal() {
    let dir = temp_dir("key_checks");
    let data = dir.join("in.ndjson");
    fs::write(&data, "{\"email\":\"secret@corp.example\"}\n").unwrap();

    // > 4 KiB key file rejected with exit 2.
    let big_key = dir.join("big.key");
    fs::write(&big_key, vec![b'a'; 4_097]).unwrap();
    let r_big = run_stury(&[
        "anonymize",
        "--key-file",
        big_key.to_str().unwrap(),
        "--rule",
        "email=email",
        data.to_str().unwrap(),
    ]);
    assert_eq!(r_big.status.code(), Some(2));

    // hex: key with internal whitespace rejected with exit 2.
    let ws_key = dir.join("ws.key");
    fs::write(&ws_key, "hex:0102 0304").unwrap();
    let r_ws = run_stury(&[
        "anonymize",
        "--key-file",
        ws_key.to_str().unwrap(),
        "--rule",
        "email=email",
        data.to_str().unwrap(),
    ]);
    assert_eq!(r_ws.status.code(), Some(2));

    // World/group-readable key file emits Unix mode warning on stderr.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let open_key = dir.join("open.key");
        fs::write(&open_key, "0123456789abcdef0123456789abcdef\n").unwrap();
        let mut perms = fs::metadata(&open_key).unwrap().permissions();
        perms.set_mode(0o644);
        fs::set_permissions(&open_key, perms).unwrap();
        let r_perm = run_stury(&[
            "anonymize",
            "--key-file",
            open_key.to_str().unwrap(),
            "--rule",
            "email=email",
            data.to_str().unwrap(),
        ]);
        assert!(r_perm.status.success());
        let stderr = String::from_utf8_lossy(&r_perm.stderr);
        assert!(stderr.contains("chmod 600"), "{stderr}");
    }

    // --seed emits mode="seeded-test" in --report-file and never leaks raw PII.
    let report = dir.join("audit.json");
    let r_seed = run_stury(&[
        "anonymize",
        "--seed",
        "42",
        "--rule",
        "email=email",
        "--report-file",
        report.to_str().unwrap(),
        data.to_str().unwrap(),
    ]);
    assert!(r_seed.status.success());
    let rep_text = fs::read_to_string(&report).unwrap();
    assert!(rep_text.contains("\"mode\":\"seeded-test\""), "{rep_text}");
    assert!(!rep_text.contains("secret@corp.example"), "{rep_text}");

    // --emit-map is refused with exit 2.
    let r_map = run_stury(&[
        "anonymize",
        "--seed",
        "42",
        "--emit-map",
        data.to_str().unwrap(),
    ]);
    assert_eq!(r_map.status.code(), Some(2));

    // --dups refuse rejects duplicate object keys.
    let dup_file = dir.join("dups.ndjson");
    fs::write(&dup_file, "{\"email\":\"a@b.com\",\"email\":\"c@d.com\"}\n").unwrap();
    let r_dup = run_stury(&[
        "anonymize",
        "--seed",
        "42",
        "--dups",
        "refuse",
        "--rule",
        "email=email",
        dup_file.to_str().unwrap(),
    ]);
    assert!(!r_dup.status.success());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn synth_deterministic_single_vs_multi_thread_and_sketch_privacy() {
    let dir = temp_dir("synth");
    let sample = dir.join("sample.ndjson");
    fs::write(
        &sample,
        "{\"id\":1,\"cat\":\"ULTRA_SECRET_CATEGORY\",\"score\":123.45}\n\
         {\"id\":2,\"cat\":\"OTHER_PRIVATE_TAG\",\"score\":678.90}\n",
    )
    .unwrap();

    // --emit-sketch omits raw KLL samples and str_top_k categories by default.
    let sketch = dir.join("profile.stsp");
    let r_emit = run_stury(&[
        "synth",
        "--sample",
        sample.to_str().unwrap(),
        "--emit-sketch",
        sketch.to_str().unwrap(),
    ]);
    assert!(
        r_emit.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r_emit.stderr)
    );
    let raw_sketch = fs::read(&sketch).unwrap();
    let raw_lossy = String::from_utf8_lossy(&raw_sketch);
    assert!(!raw_lossy.contains("ULTRA_SECRET_CATEGORY"));
    assert!(!raw_lossy.contains("OTHER_PRIVATE_TAG"));
    let prof = SynthProfile::decode(&raw_sketch).unwrap();
    assert!(!prof.includes_kll);
    assert!(!prof.includes_categories);
    assert!(
        prof.paths
            .iter()
            .all(|p| p.kll_samples.is_none() && p.categories.is_none())
    );

    // Opt-in --include-kll / --include-categories emit stderr warnings.
    let sketch_full = dir.join("profile_full.stsp");
    let r_full = run_stury(&[
        "synth",
        "--sample",
        sample.to_str().unwrap(),
        "--emit-sketch",
        sketch_full.to_str().unwrap(),
        "--include-kll",
        "--include-categories",
    ]);
    assert!(r_full.status.success());
    let stderr_full = String::from_utf8_lossy(&r_full.stderr);
    assert!(stderr_full.contains("--include-kll"), "{stderr_full}");
    assert!(
        stderr_full.contains("--include-categories"),
        "{stderr_full}"
    );

    // Byte-identical output between --threads 1 and --threads 4 across >1 morsel.
    let schema = dir.join("schema.json");
    fs::write(
        &schema,
        r#"{"type":"object","required":["id","code"],"properties":{"id":{"type":"integer","minimum":1,"maximum":10000},"code":{"type":"string","pattern":"[A-Z]{2}-[0-9]{4}"}}}"#,
    )
    .unwrap();
    let r1 = run_stury(&[
        "synth",
        "--schema",
        schema.to_str().unwrap(),
        "--seed",
        "777",
        "--rows",
        "2500",
        "--threads",
        "1",
    ]);
    let r4 = run_stury(&[
        "synth",
        "--schema",
        schema.to_str().unwrap(),
        "--seed",
        "777",
        "--rows",
        "2500",
        "--threads",
        "4",
    ]);
    assert!(
        r1.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r1.stderr)
    );
    assert!(
        r4.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r4.stderr)
    );
    assert_eq!(r1.stdout, r4.stdout);
    assert_eq!(r1.stdout.iter().filter(|&&b| b == b'\n').count(), 2500);

    // Amplification caps enforced.
    let r_cap = run_stury(&[
        "synth",
        "--schema",
        schema.to_str().unwrap(),
        "--rows",
        "50",
        "--max-rows",
        "10",
    ]);
    assert_eq!(r_cap.status.code(), Some(2));

    let r_bytes = run_stury(&[
        "synth",
        "--schema",
        schema.to_str().unwrap(),
        "--rows",
        "100",
        "--max-output-bytes",
        "128",
    ]);
    assert_eq!(r_bytes.status.code(), Some(5));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn ddsketch_decode_and_synth_profile_reject_adversarial_inputs() {
    let mut inf = SchemaInferrer::new(InferOptions::default());
    inf.observe_ndjson(br#"{"x":10.5}"#).unwrap();
    let prof = SynthProfile::from_inferrer(&inf, false, false);
    assert!(SynthProfile::decode(&prof.encode()).is_ok());

    // Craft DdSketch with max_bins = u32::MAX (OOM bomb).
    let mut bomb = Vec::new();
    bomb.extend_from_slice(&0.01f64.to_bits().to_le_bytes());
    bomb.extend_from_slice(&0u64.to_le_bytes());
    bomb.extend_from_slice(&u32::MAX.to_le_bytes());
    bomb.extend_from_slice(&0i32.to_le_bytes());
    bomb.extend_from_slice(&0u32.to_le_bytes());
    bomb.extend_from_slice(&8u32.to_le_bytes());
    bomb.extend_from_slice(&0i32.to_le_bytes());
    bomb.extend_from_slice(&0u32.to_le_bytes());
    assert!(DdSketch::decode(&bomb).is_none());

    // Craft DdSketch with invalid alpha = NaN.
    let mut bad_alpha = bomb.clone();
    bad_alpha[..8].copy_from_slice(&f64::NAN.to_bits().to_le_bytes());
    bad_alpha[16..20].copy_from_slice(&8u32.to_le_bytes());
    assert!(DdSketch::decode(&bad_alpha).is_none());
}

#[test]
fn review_regressions_detect_json_csv_rfc4180_ipv6_drop_redact_and_debug_redact() {
    let dir = temp_dir("review_regs");

    // 1. Pretty-printed multi-line JSON works with --detect-only.
    let pretty = dir.join("pretty.json");
    fs::write(&pretty, "{\n  \"email\": \"alice@example.org\"\n}\n").unwrap();
    let r_det = run_stury(&["anonymize", "--detect-only", pretty.to_str().unwrap()]);
    assert!(
        r_det.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r_det.stderr)
    );
    let det_out = String::from_utf8(r_det.stdout).unwrap();
    assert!(det_out.contains("\"class\":\"email\""), "{det_out}");
    assert!(!det_out.contains("alice@example.org"), "{det_out}");

    // 2. RFC 4180 CSV with quoted comma + escaped quotes, plus --dups refuse on dup headers.
    let csv = dir.join("users.csv");
    fs::write(
        &csv,
        "name,email,note\n\"Doe, Alice\",alice@secret.org,\"quoted \"\"hi\"\"\"\n",
    )
    .unwrap();
    let r_csv = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--rule",
        "email=email",
        csv.to_str().unwrap(),
    ]);
    assert!(
        r_csv.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r_csv.stderr)
    );
    let csv_out = String::from_utf8(r_csv.stdout).unwrap();
    assert!(csv_out.contains("\"Doe, Alice\""), "{csv_out}");
    assert!(csv_out.contains(".invalid"), "{csv_out}");
    assert!(!csv_out.contains("alice@secret.org"), "{csv_out}");

    let dup_csv = dir.join("dup.csv");
    fs::write(&dup_csv, "email,email\na@b.com,c@d.com\n").unwrap();
    let r_dup_csv = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--dups",
        "refuse",
        "--rule",
        "email=email",
        dup_csv.to_str().unwrap(),
    ]);
    assert!(!r_dup_csv.status.success());

    // 3. CST Drop/Redact on object, array, null, bool.
    let key = b"0123456789abcdef0123456789abcdef";
    let mut anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![
                AnonRule::parse_cli("meta=redact").unwrap(),
                AnonRule::parse_cli("flag=redact").unwrap(),
                AnonRule::parse_cli("secret=drop").unwrap(),
            ],
            ..Default::default()
        },
    )
    .unwrap();
    // Debug output redacts key material.
    let dbg = format!("{anon:?}");
    assert!(dbg.contains("<redacted>"), "{dbg}");
    assert!(!dbg.contains("0123456789abcdef"), "{dbg}");

    let (cst_out, _) = anon
        .anonymize_cst(
            br#"{"meta":{"a":1},"flag":true,"secret":[1,2],"keep":"ok"}"#,
            stury::model::cst::FormatId::Json,
            false,
        )
        .unwrap();
    let cst_str = String::from_utf8(cst_out).unwrap();
    assert!(cst_str.contains("[REDACTED]"), "{cst_str}");
    assert!(!cst_str.contains("secret"), "{cst_str}");
    assert!(cst_str.contains("\"keep\":\"ok\""), "{cst_str}");

    // 4. synth rejects unsupported --to format and emits valid 8-group IPv6.
    let ip_schema = dir.join("ipv6.json");
    fs::write(
        &ip_schema,
        r#"{"type":"object","required":["addr"],"properties":{"addr":{"type":"string","format":"ipv6"}}}"#,
    )
    .unwrap();
    let r_bad_to = run_stury(&[
        "synth",
        "--schema",
        ip_schema.to_str().unwrap(),
        "--to",
        "yaml",
    ]);
    assert_eq!(r_bad_to.status.code(), Some(2));

    let r_ip6 = run_stury(&[
        "synth",
        "--schema",
        ip_schema.to_str().unwrap(),
        "--seed",
        "9",
        "--rows",
        "3",
    ]);
    assert!(r_ip6.status.success());
    let ip6_out = String::from_utf8(r_ip6.stdout).unwrap();
    for line in ip6_out.lines() {
        let addr = line
            .split("\"addr\":\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap();
        assert_eq!(addr.split(':').count(), 8, "expected 8 IPv6 groups: {addr}");
    }

    // 5. Subcommand-scoped flag validation rejects --rule on synth and --rows on anonymize.
    let r_bad_flag1 = run_stury(&["synth", "--rule", "a=email"]);
    assert_eq!(r_bad_flag1.status.code(), Some(2));
    let r_bad_flag2 = run_stury(&["anonymize", "--rows", "5"]);
    assert_eq!(r_bad_flag2.status.code(), Some(2));

    // 6. Mutually exclusive synth sources rejected with exit 2.
    let r_excl = run_stury(&[
        "synth",
        "--schema",
        ip_schema.to_str().unwrap(),
        "--sketch",
        ip_schema.to_str().unwrap(),
    ]);
    assert_eq!(r_excl.status.code(), Some(2));

    // 7. RFC 7464 json-seq preserves 0x1e RS prefix on read/write.
    let mut seq_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("email=email").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    let (seq_out, seq_rep) = seq_anon
        .anonymize_rfc7464(b"\x1e{\"email\":\"a@secret.org\"}\n", false)
        .unwrap();
    assert_eq!(seq_out.first().copied(), Some(0x1e));
    assert_eq!(seq_rep.records_processed, 1);
    let seq_s = String::from_utf8(seq_out).unwrap();
    assert!(seq_s.contains(".invalid"), "{seq_s}");
    assert!(!seq_s.contains("a@secret.org"), "{seq_s}");

    // 8. NDJSON array-element Drop omits dropped items and counts them.
    let mut arr_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("tags.*=drop").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    let (arr_out, arr_rep) = arr_anon
        .anonymize_ndjson(br#"{"tags":["a","b"]}"#, false)
        .unwrap();
    assert_eq!(String::from_utf8(arr_out).unwrap(), "{\"tags\":[]}\n");
    assert!(arr_rep.fields.iter().any(|f| f.dropped == 2));

    // 9. Fail-closed Token on Object/Array container in both CST and NDJSON.
    let mut tok_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("obj=token").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    assert!(
        tok_anon
            .anonymize_ndjson(br#"{"obj":{"a":1}}"#, false)
            .is_err()
    );
    assert!(
        tok_anon
            .anonymize_cst(
                br#"{"obj":{"a":1}}"#,
                stury::model::cst::FormatId::Json,
                false
            )
            .is_err()
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn wave2_polish_regressions() {
    let dir = temp_dir("wave2");
    let key = b"0123456789abcdef0123456789abcdef";

    // 1. synth pattern range-end escape mapping & rejection.
    let mut rng = stury::host::SplitMix64::new(42);
    assert!(stury::ops::synth::generate_pattern(r"[a-\d]", &mut rng, 1024, 64).is_err());
    let mapped = stury::ops::synth::generate_pattern(r"[\t-\n]{4}", &mut rng, 1024, 64).unwrap();
    assert_eq!(mapped.len(), 4);
    assert!(mapped.chars().all(|c| c == '\t' || c == '\n'), "{mapped:?}");

    // 2. SynthProfile rejects unknown flags bits.
    let mut inf = SchemaInferrer::new(InferOptions::default());
    inf.observe_ndjson(br#"{"x":1}"#).unwrap();
    let mut enc = SynthProfile::from_inferrer(&inf, false, false).encode();
    enc[6] = 0x04;
    assert!(SynthProfile::decode(&enc).is_err());

    // 3. synth CSV/TSV nested object/array serialization + union/optional schema headers.
    let nested_schema = dir.join("nested.json");
    fs::write(
        &nested_schema,
        r#"{"type":"object","required":["meta"],"properties":{"id":{"type":"integer"},"meta":{"type":"object","required":["tag"],"properties":{"tag":{"const":"v1"}}},"tags":{"type":"array","minItems":1,"maxItems":1,"items":{"const":"x"}}}}"#,
    )
    .unwrap();
    let r_csv = run_stury(&[
        "synth",
        "--schema",
        nested_schema.to_str().unwrap(),
        "--seed",
        "11",
        "--rows",
        "5",
        "--to",
        "csv",
    ]);
    assert!(
        r_csv.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r_csv.stderr)
    );
    let csv_out = String::from_utf8(r_csv.stdout).unwrap();
    let first_line = csv_out.lines().next().unwrap();
    assert_eq!(first_line, "id,meta,tags", "{csv_out}");
    assert!(
        csv_out.contains("\"{\"\"tag\"\":\"\"v1\"\"}\""),
        "{csv_out}"
    );

    // 4. --emit-sketch combined with --schema or --sketch rejected with exit 2.
    let r_es1 = run_stury(&[
        "synth",
        "--emit-sketch",
        dir.join("o.stsp").to_str().unwrap(),
        "--schema",
        nested_schema.to_str().unwrap(),
    ]);
    assert_eq!(r_es1.status.code(), Some(2));
    let r_es2 = run_stury(&[
        "synth",
        "--emit-sketch",
        dir.join("o.stsp").to_str().unwrap(),
        "--sketch",
        nested_schema.to_str().unwrap(),
    ]);
    assert_eq!(r_es2.status.code(), Some(2));

    // 5. Multi-line RFC 7464 splitting & --to ndjson / --to json-seq conversion.
    let seq_file = dir.join("multi.seq");
    fs::write(
        &seq_file,
        "\x1e{\n  \"email\": \"alice@secret.org\"\n}\n\x1e{\n  \"email\": \"bob@secret.org\"\n}\n",
    )
    .unwrap();
    let r_seq_nd = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--rule",
        "email=email",
        "--to",
        "ndjson",
        seq_file.to_str().unwrap(),
    ]);
    assert!(
        r_seq_nd.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r_seq_nd.stderr)
    );
    assert!(!r_seq_nd.stdout.contains(&0x1e));
    let seq_nd_s = String::from_utf8(r_seq_nd.stdout).unwrap();
    assert_eq!(seq_nd_s.lines().count(), 2, "{seq_nd_s}");
    assert!(!seq_nd_s.contains("secret.org"), "{seq_nd_s}");

    let nd_file = dir.join("in.ndjson");
    fs::write(&nd_file, "{\"email\":\"a@secret.org\"}\n").unwrap();
    let r_nd_seq = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--rule",
        "email=email",
        "--to",
        "json-seq",
        nd_file.to_str().unwrap(),
    ]);
    assert!(r_nd_seq.status.success());
    assert_eq!(r_nd_seq.stdout.first().copied(), Some(0x1e));

    // Cross-format --to and extra positional file rejected with exit 2.
    let r_bad_to = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--to",
        "yaml",
        nd_file.to_str().unwrap(),
    ]);
    assert_eq!(r_bad_to.status.code(), Some(2));
    let r_extra = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        nd_file.to_str().unwrap(),
        seq_file.to_str().unwrap(),
    ]);
    assert_eq!(r_extra.status.code(), Some(2));

    // 6. salt_tag warning emitted on CSV/TSV.
    let csv_file = dir.join("s.csv");
    fs::write(&csv_file, "email\na@secret.org\n").unwrap();
    let r_salt_csv = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--salt-key",
        "rot-2026",
        "--rule",
        "email=email",
        csv_file.to_str().unwrap(),
    ]);
    assert!(r_salt_csv.status.success());
    let salt_err = String::from_utf8_lossy(&r_salt_csv.stderr);
    assert!(salt_err.contains("salt tag configured"), "{salt_err}");

    // 7. Native TOML Date32 / Timestamp64 date-shift and token.
    let mut toml_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![
                AnonRule::parse_cli("d=date-shift:30").unwrap(),
                AnonRule::parse_cli("ts=token").unwrap(),
            ],
            ..Default::default()
        },
    )
    .unwrap();
    let toml_src = b"d = 2024-05-10\nts = 2024-05-10T12:30:00Z\n";
    let (toml_out, toml_rep) = toml_anon
        .anonymize_cst(toml_src, stury::model::cst::FormatId::Toml, false)
        .unwrap();
    let toml_s = String::from_utf8(toml_out).unwrap();
    assert!(!toml_s.contains("2024-05-10T12:30:00Z"), "{toml_s}");
    assert!(toml_s.contains("anon_"), "{toml_s}");
    assert!(
        toml_rep
            .fields
            .iter()
            .any(|f| f.path == "d" && f.transformed == 1)
    );
    assert!(
        toml_rep
            .fields
            .iter()
            .any(|f| f.path == "ts" && f.transformed == 1)
    );

    // 8. --dups refuse still validates duplicate keys inside Keep containers.
    let mut keep_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("meta=keep").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    assert!(
        keep_anon
            .anonymize_ndjson(br#"{"meta":{"a":1,"a":2}}"#, true)
            .is_err()
    );
    assert!(
        keep_anon
            .anonymize_cst(
                br#"{"meta":{"a":1,"a":2}}"#,
                stury::model::cst::FormatId::Json,
                true
            )
            .is_err()
    );

    // 9. Nested entity path in find_entity_in_tape (dotted & pointer) gives consistent shift.
    let mut ent_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("dt=date-shift:100").unwrap()],
            per_entity_shift: Some(String::from("user.id")),
            ..Default::default()
        },
    )
    .unwrap();
    let mut ent_anon_ptr = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("dt=date-shift:100").unwrap()],
            per_entity_shift: Some(String::from("/user/id")),
            ..Default::default()
        },
    )
    .unwrap();
    let rec_a = br#"{"user":{"id":"u1"},"dt":"2024-06-01"}"#;
    let rec_b = br#"{"user":{"id":"u2"},"dt":"2024-06-01"}"#;
    let (out_a, _) = ent_anon.anonymize_ndjson(rec_a, false).unwrap();
    let (out_a_ptr, _) = ent_anon_ptr.anonymize_ndjson(rec_a, false).unwrap();
    let (out_b, _) = ent_anon.anonymize_ndjson(rec_b, false).unwrap();
    assert_eq!(out_a, out_a_ptr);
    assert_ne!(
        String::from_utf8_lossy(&out_a)
            .split("\"dt\":\"")
            .nth(1)
            .unwrap(),
        String::from_utf8_lossy(&out_b)
            .split("\"dt\":\"")
            .nth(1)
            .unwrap()
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn neon_review_regressions_rfc7464_limits_pointer_dups_toml_pattern_and_rules() {
    use stury::host::SplitMix64;
    use stury::model::cst::FormatId;
    use stury::ops::anonymize::parse_rules_toml;
    use stury::ops::synth::{
        SynthLimits, SynthOptions, SynthSource, generate_ndjson, generate_pattern,
    };

    let dir = temp_dir("neon_review");
    let key = b"0123456789abcdef0123456789abcdef";

    // 1. Multi-line RFC 7464 --detect-only and --detect.
    let seq_ml = dir.join("multi.jsonseq");
    fs::write(
        &seq_ml,
        "\x1e{\n  \"email\": \"alice@example.org\"\n}\n\x1e{\n  \"email\": \"bob@example.org\"\n}\n",
    )
    .unwrap();
    let r_det_only = run_stury(&[
        "anonymize",
        "--from",
        "json-seq",
        "--detect-only",
        seq_ml.to_str().unwrap(),
    ]);
    assert!(
        r_det_only.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r_det_only.stderr)
    );
    let det_out = String::from_utf8(r_det_only.stdout).unwrap();
    assert!(det_out.contains("\"email\""), "{det_out}");
    assert!(!det_out.contains("alice@example.org"), "{det_out}");

    let r_det = run_stury(&[
        "anonymize",
        "--from",
        "json-seq",
        "--seed",
        "1",
        "--detect",
        seq_ml.to_str().unwrap(),
    ]);
    assert!(
        r_det.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r_det.stderr)
    );
    let r_det_out = String::from_utf8(r_det.stdout).unwrap();
    assert!(r_det_out.contains(".invalid"), "{r_det_out}");
    assert!(!r_det_out.contains("alice@example.org"), "{r_det_out}");

    // 2. SynthLimits max_array_len = 0, max_string_len = 2, and --to json byte cap.
    let mut inf = SchemaInferrer::new(InferOptions::default());
    inf.observe_ndjson(br#"{"arr":[1,2,3],"s":"abcdefghij"}"#)
        .unwrap();
    let prof = SynthProfile::from_inferrer(&inf, false, false);
    let (s_out, _) = generate_ndjson(
        &SynthSource::Profile(&prof),
        &SynthOptions {
            seed: 9,
            rows: 5,
            limits: SynthLimits {
                max_array_len: 0,
                max_string_len: 2,
                ..Default::default()
            },
            ..Default::default()
        },
    )
    .unwrap();
    let s_txt = String::from_utf8(s_out).unwrap();
    assert!(s_txt.contains("\"arr\":[]"), "{s_txt}");
    for line in s_txt.lines() {
        let after = line.split("\"s\":\"").nth(1).unwrap();
        let val = after.split('"').next().unwrap();
        assert!(val.len() <= 2, "string exceeded max_string_len=2: {val:?}");
    }
    let schema_file = dir.join("tiny.schema.json");
    fs::write(
        &schema_file,
        r#"{"type":"object","properties":{"x":{"type":"integer"}}}"#,
    )
    .unwrap();
    // Empty JSON array output "[]\n" is 3 bytes, so --max-output-bytes 2 must fail.
    let r_cap = run_stury(&[
        "synth",
        "--schema",
        schema_file.to_str().unwrap(),
        "--rows",
        "0",
        "--to",
        "json",
        "--max-output-bytes",
        "2",
    ]);
    assert!(!r_cap.status.success());
    assert_eq!(r_cap.status.code(), Some(5));

    // Reject extra positional args in synth --emit-sketch (with --sample) and generation mode.
    let sample_file = dir.join("samp.ndjson");
    fs::write(&sample_file, "{\"x\":1}\n").unwrap();
    let out_sk = dir.join("out.stsp");
    let r_pos1 = run_stury(&[
        "synth",
        "--sample",
        sample_file.to_str().unwrap(),
        "--emit-sketch",
        out_sk.to_str().unwrap(),
        sample_file.to_str().unwrap(),
    ]);
    assert_eq!(r_pos1.status.code(), Some(2));
    let r_pos2 = run_stury(&[
        "synth",
        "--schema",
        schema_file.to_str().unwrap(),
        sample_file.to_str().unwrap(),
    ]);
    assert_eq!(r_pos2.status.code(), Some(2));

    // 3. RFC 6901 ~1 / ~0 pointer unescaping in AnonRule::matches.
    let rule_ptr = AnonRule::parse_cli("/a~1b/c~0d=redact").unwrap();
    assert!(rule_ptr.matches(&[String::from("a/b"), String::from("c~d")]));
    assert!(!rule_ptr.matches(&[String::from("a"), String::from("b")]));
    let mut ptr_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![rule_ptr],
            ..Default::default()
        },
    )
    .unwrap();
    let (ptr_out, _) = ptr_anon
        .anonymize_ndjson(br#"{"a/b":{"c~d":"secret"}}"#, false)
        .unwrap();
    assert!(
        String::from_utf8(ptr_out)
            .unwrap()
            .contains("\"[REDACTED]\""),
    );

    // 4. --dups refuse inside Drop and Redact container rules (NDJSON and CST).
    let dup_payload = br#"{"dropme":{"k":1,"k":2},"ok":true}"#;
    let mut drop_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("dropme=drop").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    assert!(drop_anon.anonymize_ndjson(dup_payload, true).is_err());
    assert!(
        drop_anon
            .anonymize_cst(dup_payload, FormatId::Json, true)
            .is_err()
    );
    let mut redact_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("dropme=redact").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    assert!(redact_anon.anonymize_ndjson(dup_payload, true).is_err());
    assert!(
        redact_anon
            .anonymize_cst(dup_payload, FormatId::Json, true)
            .is_err()
    );

    // 5. TOML native date-shift emits unquoted native TOML date/datetime literal.
    let mut toml_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![
                AnonRule::parse_cli("d=date-shift:30").unwrap(),
                AnonRule::parse_cli("ts=date-shift:30").unwrap(),
            ],
            ..Default::default()
        },
    )
    .unwrap();
    let (toml_out, _) = toml_anon
        .anonymize_cst(
            b"d = 2024-05-10\nts = 2024-05-10T12:30:00Z\n",
            FormatId::Toml,
            false,
        )
        .unwrap();
    let toml_s = String::from_utf8(toml_out).unwrap();
    assert!(
        !toml_s.contains('"'),
        "TOML date-shift should stay unquoted: {toml_s}"
    );
    assert!(toml_s.contains("d = 2024-"), "{toml_s}");
    assert!(toml_s.contains("ts = 2024-"), "{toml_s}");

    // 6. Shorthand class ranges rejected consistently on both sides; trailing '-' allowed.
    let mut rng = SplitMix64::new(42);
    assert!(generate_pattern(r"[\d-9]", &mut rng, 128, 16).is_err());
    assert!(generate_pattern(r"[\w-z]", &mut rng, 128, 16).is_err());
    assert!(generate_pattern(r"[\s-z]", &mut rng, 128, 16).is_err());
    assert!(generate_pattern(r"[a-\s]", &mut rng, 128, 16).is_err());
    assert!(generate_pattern(r"[a-\d]", &mut rng, 128, 16).is_err());
    assert!(generate_pattern(r"[a-\w]", &mut rng, 128, 16).is_err());
    assert!(generate_pattern(r"[\d-]", &mut rng, 128, 16).is_ok());
    assert!(generate_pattern(r"[\s-]", &mut rng, 128, 16).is_ok());

    // 7. parse_rules_toml rejects empty path and trailing junk; handles basic escapes.
    assert!(parse_rules_toml("[[rule]]\npath = \"\"\nclass = \"redact\"\n").is_err());
    assert!(parse_rules_toml("[[rule]]\npath = \"a\" + \"b\"\nclass = \"redact\"\n").is_err());
    assert!(parse_rules_toml("[[rule]]\npath = 'a' extra\nclass = \"redact\"\n").is_err());
    let parsed_rules =
        parse_rules_toml("[[rule]]\npath = \"a\\\"b\\\\c\"\nclass = \"redact\"\n").unwrap();
    assert_eq!(parsed_rules[0].pattern, "a\"b\\c");

    // 8. Empty CSV emits salt_tag warning on stderr.
    let empty_csv = dir.join("empty.csv");
    fs::write(&empty_csv, "").unwrap();
    let r_empty = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--salt-key",
        "rot-2026",
        empty_csv.to_str().unwrap(),
    ]);
    assert!(r_empty.status.success());
    let empty_err = String::from_utf8_lossy(&r_empty.stderr);
    assert!(empty_err.contains("salt tag configured"), "{empty_err}");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn neon_r2_regressions_dup_cst_detect_ptr_synth_bounds_privacy_flags_and_strict_params() {
    use stury::model::cst::FormatId;
    use stury::ops::anonymize::{AnonClass, parse_rules_toml};
    use stury::ops::schema::{EmptyResolver, SchemaLoadOptions, parse_json_schema};
    use stury::ops::synth::{SynthOptions, SynthSource, generate_ndjson};

    let dir = temp_dir("neon_r2");
    let key = b"0123456789abcdef0123456789abcdef";

    // 1. Duplicate YAML (and INI/Dotenv/Properties) keys in anonymize_cst:
    //    --dups refuse rejects, and non-refuse anonymizes ALL occurrences.
    let mut dup_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("email=email").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    let yaml_dup = b"email: first@secret.example\nemail: second@secret.example\n";
    assert!(
        dup_anon
            .anonymize_cst(yaml_dup, FormatId::Yaml, true)
            .is_err()
    );
    let (yaml_out, yaml_rep) = dup_anon
        .anonymize_cst(yaml_dup, FormatId::Yaml, false)
        .unwrap();
    let yaml_s = String::from_utf8(yaml_out).unwrap();
    assert!(!yaml_s.contains("first@secret.example"), "{yaml_s}");
    assert!(!yaml_s.contains("second@secret.example"), "{yaml_s}");
    assert_eq!(yaml_s.matches(".invalid").count(), 2, "{yaml_s}");
    assert!(
        yaml_rep
            .fields
            .iter()
            .any(|f| f.path == "email" && f.transformed == 2),
        "{yaml_rep:?}"
    );

    let ini_dup = b"email = one@secret.example\nemail = two@secret.example\n";
    assert!(
        dup_anon
            .anonymize_cst(ini_dup, FormatId::Ini, true)
            .is_err()
    );
    let (ini_out, _) = dup_anon
        .anonymize_cst(ini_dup, FormatId::Ini, false)
        .unwrap();
    let ini_s = String::from_utf8(ini_out).unwrap();
    assert!(!ini_s.contains("one@secret.example"), "{ini_s}");
    assert!(!ini_s.contains("two@secret.example"), "{ini_s}");

    let env_dup = b"email=one@secret.example\nemail=two@secret.example\n";
    assert!(
        dup_anon
            .anonymize_cst(env_dup, FormatId::Dotenv, true)
            .is_err()
    );
    let (env_out, _) = dup_anon
        .anonymize_cst(env_dup, FormatId::Dotenv, false)
        .unwrap();
    let env_s = String::from_utf8(env_out).unwrap();
    assert!(!env_s.contains("one@secret.example"), "{env_s}");
    assert!(!env_s.contains("two@secret.example"), "{env_s}");

    let prop_dup = b"email=one@secret.example\nemail=two@secret.example\n";
    assert!(
        dup_anon
            .anonymize_cst(prop_dup, FormatId::Properties, true)
            .is_err()
    );
    let (prop_out, _) = dup_anon
        .anonymize_cst(prop_dup, FormatId::Properties, false)
        .unwrap();
    let prop_s = String::from_utf8(prop_out).unwrap();
    assert!(!prop_s.contains("one@secret.example"), "{prop_s}");
    assert!(!prop_s.contains("two@secret.example"), "{prop_s}");

    // 2. --detect handles keys containing '.', '/', and '~' via RFC 6901 pointers.
    let dotted_file = dir.join("dotted.json");
    fs::write(
        &dotted_file,
        r#"{"user.email":"alice@corp.com","example.com/email":"placeholder"}"#,
    )
    .unwrap();
    let r_det = run_stury(&[
        "anonymize",
        "--seed",
        "42",
        "--detect",
        dotted_file.to_str().unwrap(),
    ]);
    assert!(
        r_det.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r_det.stderr)
    );
    let det_out = String::from_utf8(r_det.stdout).unwrap();
    assert!(!det_out.contains("alice@corp.com"), "{det_out}");
    assert!(!det_out.contains("\"placeholder\""), "{det_out}");
    assert_eq!(det_out.matches(".invalid").count(), 2, "{det_out}");

    // 3. --detect fails closed with exit 2 on unsupported formats (e.g., CSV).
    let csv_file = dir.join("pii.csv");
    fs::write(&csv_file, "email\nalice@corp.com\n").unwrap();
    let r_det_csv = run_stury(&[
        "anonymize",
        "--seed",
        "42",
        "--detect",
        csv_file.to_str().unwrap(),
    ]);
    assert_eq!(r_det_csv.status.code(), Some(2));
    assert!(!String::from_utf8_lossy(&r_det_csv.stdout).contains("alice@corp.com"));

    // 4. Constraint::Numeric with maximum < 0 and omitted minimum generates values <= maximum.
    let neg_schema = parse_json_schema(
        br#"{"type":"object","required":["n","f"],"properties":{"n":{"type":"integer","maximum":-5},"f":{"type":"number","maximum":-1.5}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let (neg_bytes, _) = generate_ndjson(
        &SynthSource::Schema(&neg_schema),
        &SynthOptions {
            seed: 123,
            rows: 10,
            ..Default::default()
        },
    )
    .unwrap();
    let neg_txt = String::from_utf8(neg_bytes).unwrap();
    for line in neg_txt.lines() {
        let n: i64 = line
            .split("\"n\":")
            .nth(1)
            .unwrap()
            .split([',', '}'])
            .next()
            .unwrap()
            .parse()
            .unwrap();
        let f: f64 = line
            .split("\"f\":")
            .nth(1)
            .unwrap()
            .split([',', '}'])
            .next()
            .unwrap()
            .parse()
            .unwrap();
        assert!(n <= -5, "expected n <= -5, got {n} in {line}");
        assert!(f <= -1.5, "expected f <= -1.5, got {f} in {line}");
    }

    // 5. SynthProfile::decode rejects kll_samples/categories tag=1 when header flag is clear.
    let mut inf = SchemaInferrer::new(InferOptions::default());
    inf.observe_ndjson(br#"{"cat":"secret","v":1.5}"#).unwrap();
    let mut prof_kll_bytes = SynthProfile::from_inferrer(&inf, false, true).encode();
    assert!(SynthProfile::decode(&prof_kll_bytes).is_ok());
    prof_kll_bytes[6] &= !1; // clear includes_kll bit while kll_samples payload remains
    assert!(SynthProfile::decode(&prof_kll_bytes).is_err());

    let mut prof_cat_bytes = SynthProfile::from_inferrer(&inf, true, false).encode();
    assert!(SynthProfile::decode(&prof_cat_bytes).is_ok());
    prof_cat_bytes[6] &= !2; // clear includes_categories bit while categories payload remains
    assert!(SynthProfile::decode(&prof_cat_bytes).is_err());

    // 6. AnonClass::parse rejects parameters on parameterless classes; parse_rules_toml rejects unused options.
    assert!(AnonClass::parse("email:foo").is_err());
    assert!(AnonClass::parse("redact:123").is_err());
    assert!(AnonClass::parse("keep:yes").is_err());
    assert!(AnonClass::parse("token:abc").is_err());
    assert!(AnonClass::parse("ipv4:24").is_err());
    assert!(parse_rules_toml("[[rule]]\npath = \"a\"\nclass = \"email\"\nwidth = 10\n").is_err());
    assert!(parse_rules_toml("[[rule]]\npath = \"a\"\nclass = \"email\"\nrel = 0.1\n").is_err());
    assert!(
        parse_rules_toml("[[rule]]\npath = \"a\"\nclass = \"redact\"\nmax_days = 7\n").is_err()
    );
    assert!(
        parse_rules_toml("[[rule]]\npath = \"a\"\nclass = \"email\"\npreserve_prefix = 16\n")
            .is_err()
    );
    assert!(
        parse_rules_toml("[[rule]]\npath = \"a\"\nclass = \"email\"\nfull_ip_space = true\n")
            .is_err()
    );
    assert!(
        parse_rules_toml("[[rule]]\npath = \"a\"\nclass = \"email\"\nphone_full_hash = true\n")
            .is_err()
    );
    // Single-quoted literal TOML string rejects unescaped control characters.
    assert!(parse_rules_toml("[[rule]]\npath = 'a\x01b'\nclass = \"redact\"\n").is_err());

    // 7. RFC 6901 empty-key pointer segments ("/" -> [""], "/a//b" -> ["a", "", "b"]).
    let root_empty = AnonRule::parse_cli("/=redact").unwrap();
    assert!(root_empty.matches(&[String::from("")]));
    assert!(!root_empty.matches(&[String::from("a")]));
    let mid_empty = AnonRule::parse_cli("/a//b=redact").unwrap();
    assert!(mid_empty.matches(&[String::from("a"), String::from(""), String::from("b")]));
    assert!(!mid_empty.matches(&[String::from("a"), String::from("b")]));

    let mut empty_ptr_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![root_empty, mid_empty],
            ..Default::default()
        },
    )
    .unwrap();
    let (ep_out, _) = empty_ptr_anon
        .anonymize_ndjson(br#"{"":"s1","a":{"":{"b":"s2"}}}"#, false)
        .unwrap();
    let ep_s = String::from_utf8(ep_out).unwrap();
    assert!(!ep_s.contains("s1"), "{ep_s}");
    assert!(!ep_s.contains("s2"), "{ep_s}");
    assert_eq!(ep_s.matches("[REDACTED]").count(), 2, "{ep_s}");

    // 8. Length-prefixed scope prevents delimiter ambiguity in per-field/salt tags.
    let mut s_anon1 = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("/*=token").unwrap()],
            per_field: true,
            salt_tag: Some(String::from("a|b")),
            ..Default::default()
        },
    )
    .unwrap();
    let mut s_anon2 = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("/*=token").unwrap()],
            per_field: true,
            salt_tag: Some(String::from("a")),
            ..Default::default()
        },
    )
    .unwrap();
    let (o1, _) = s_anon1.anonymize_ndjson(br#"{"c":"v"}"#, false).unwrap();
    let (o2, _) = s_anon2.anonymize_ndjson(br#"{"b|c":"v"}"#, false).unwrap();
    let t1 = String::from_utf8(o1).unwrap();
    let t2 = String::from_utf8(o2).unwrap();
    assert_ne!(
        t1.split("anon_").nth(1).unwrap().split('"').next(),
        t2.split("anon_").nth(1).unwrap().split('"').next(),
    );

    // 9. anonymize --help documents exit code 130.
    let r_help = run_stury(&["anonymize", "--help"]);
    assert!(r_help.status.success());
    let help_s = String::from_utf8(r_help.stdout).unwrap();
    assert!(help_s.contains("130"), "{help_s}");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn neon_r3_regressions_lua_dups_toml_bool_overrides_zero_exclusive_max_ipv6_and_paths() {
    use stury::model::cst::FormatId;
    use stury::ops::anonymize::{AnonClass, AnonymizeError, Detector, parse_rules_toml};
    use stury::ops::schema::{EmptyResolver, SchemaLoadOptions, parse_json_schema};
    use stury::ops::synth::{SynthOptions, SynthSource, generate_ndjson};

    let key = b"0123456789abcdef0123456789abcdef";

    // 1. Duplicate Lua table keys in anonymize_cst:
    //    --dups refuse rejects, and non-refuse rewrites ALL occurrences.
    let mut dup_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("email=email").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    let lua_dup =
        b"return { email = \"first@secret.example\", email = \"second@secret.example\" }\n";
    assert_eq!(
        dup_anon.anonymize_cst(lua_dup, FormatId::Lua, true),
        Err(AnonymizeError::DuplicateKey(String::from("email")))
    );
    let (lua_out, lua_rep) = dup_anon
        .anonymize_cst(lua_dup, FormatId::Lua, false)
        .unwrap();
    let lua_s = String::from_utf8(lua_out).unwrap();
    assert!(!lua_s.contains("first@secret.example"), "{lua_s}");
    assert!(!lua_s.contains("second@secret.example"), "{lua_s}");
    assert_eq!(lua_s.matches(".invalid").count(), 2, "{lua_s}");
    assert!(
        lua_rep
            .fields
            .iter()
            .any(|f| f.path == "email" && f.transformed == 2),
        "{lua_rep:?}"
    );

    // 2. parse_rules_toml tracks full_ip_space / phone_full_hash as Option<bool>
    //    and unquote_toml_str rejects DEL (0x7f).
    assert!(
        parse_rules_toml("[[rule]]\npath = \"a\"\nclass = \"email\"\nfull_ip_space = false\n")
            .is_err()
    );
    assert!(
        parse_rules_toml("[[rule]]\npath = \"a\"\nclass = \"email\"\nphone_full_hash = false\n")
            .is_err()
    );
    let phone_rules = parse_rules_toml(
        "[[rule]]\npath = \"tel\"\nclass = \"phone-full\"\nphone_full_hash = false\n",
    )
    .unwrap();
    assert_eq!(phone_rules[0].class, AnonClass::Phone { full_hash: false });
    let ip_rules =
        parse_rules_toml("[[rule]]\npath = \"ip\"\nclass = \"ipv4\"\nfull_ip_space = false\n")
            .unwrap();
    assert_eq!(
        ip_rules[0].class,
        AnonClass::Ipv4 {
            preserve_prefix: None,
            full_ip_space: false,
        }
    );
    assert!(parse_rules_toml("[[rule]]\npath = 'a\x7fb'\nclass = \"redact\"\n").is_err());
    assert!(parse_rules_toml("[[rule]]\npath = \"a\x7fb\"\nclass = \"redact\"\n").is_err());

    // 3. Constraint::Numeric with exclusiveMaximum: 0 and omitted minimum never emits 0 / 0.00.
    let zero_exc_schema = parse_json_schema(
        br#"{"type":"object","required":["n","f"],"properties":{"n":{"type":"integer","exclusiveMaximum":0},"f":{"type":"number","exclusiveMaximum":0}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .unwrap();
    let (z_bytes, _) = generate_ndjson(
        &SynthSource::Schema(&zero_exc_schema),
        &SynthOptions {
            seed: 99,
            rows: 20,
            ..Default::default()
        },
    )
    .unwrap();
    let z_txt = String::from_utf8(z_bytes).unwrap();
    for line in z_txt.lines() {
        let n: i64 = line
            .split("\"n\":")
            .nth(1)
            .unwrap()
            .split([',', '}'])
            .next()
            .unwrap()
            .parse()
            .unwrap();
        let f: f64 = line
            .split("\"f\":")
            .nth(1)
            .unwrap()
            .split([',', '}'])
            .next()
            .unwrap()
            .parse()
            .unwrap();
        assert!(n < 0, "expected n < 0, got {n} in {line}");
        assert!(f < 0.0, "expected f < 0.0, got {f} in {line}");
    }

    // 4. looks_like_ipv6 rejects times/short colon strings/triple colons and accepts valid RFC 4291 IPv6.
    let mut det = Detector::new();
    for bad in ["12:34:56", "09:15:00.123", "1:2:3", ":::"] {
        det.observe_str("t_bad", bad);
    }
    det.observe_str("bad_time", "12:34:56");
    det.observe_str("bad_ts", "09:15:00.123");
    det.observe_str("bad_short", "1:2:3");
    det.observe_str("bad_triple", ":::");
    det.observe_str("bad_two_comp", "1:2::3::4");
    det.observe_str("bad_long_grp", "12345::1");
    det.observe_str("good_comp", "2001:db8::1");
    det.observe_str("good_loop", "::1");
    det.observe_str("good_v4map", "::ffff:192.0.2.1");
    det.observe_str("good_full", "2001:0db8:0000:0000:0000:0000:0000:0001");
    let findings = det.findings();
    for f in &findings {
        assert!(
            !f.path.starts_with("bad_") && f.path != "t_bad",
            "unexpected false positive IPv6 finding: {f:?}"
        );
    }
    for ok_path in ["good_comp", "good_loop", "good_v4map", "good_full"] {
        assert!(
            findings
                .iter()
                .any(|f| f.path == ok_path && f.suggested_class == AnonClass::Ipv6),
            "expected IPv6 finding for {ok_path}, got {findings:?}"
        );
    }

    // 5. format_rule_path used consistently for FieldReport and DuplicateKey paths.
    let mut ptr_anon = Anonymizer::new(
        key,
        AnonMode::Pseudonymize,
        AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("/a.b=email").unwrap()],
            ..Default::default()
        },
    )
    .unwrap();
    let (_, rep_nd) = ptr_anon
        .anonymize_ndjson(br#"{"a.b":"alice@corp.com"}"#, false)
        .unwrap();
    assert_eq!(rep_nd.fields[0].path, "/a.b");
    let (_, rep_cst) = ptr_anon
        .anonymize_cst(br#"{"a.b":"alice@corp.com"}"#, FormatId::Json, false)
        .unwrap();
    assert_eq!(rep_cst.fields[0].path, "/a.b");
    assert_eq!(
        ptr_anon.anonymize_ndjson(br#"{"a.b":"x@y.com","a.b":"z@w.com"}"#, true),
        Err(AnonymizeError::DuplicateKey(String::from("/a.b")))
    );
    assert_eq!(
        ptr_anon.anonymize_cst(
            br#"{"a.b":"x@y.com","a.b":"z@w.com"}"#,
            FormatId::Json,
            true
        ),
        Err(AnonymizeError::DuplicateKey(String::from("/a.b")))
    );
}

#[test]
fn neon_r4_csv_rule_paths_and_entity_pointer() {
    let dir = temp_dir("neon_r4_csv");
    let csv = dir.join("data.csv");
    fs::write(
        &csv,
        "user.id,a.b,dt,drop.me\nu1,alice@corp.com,2024-06-01,x\nu2,bob@corp.com,2024-06-01,y\n",
    )
    .unwrap();
    let report = dir.join("report.json");
    let r = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--per-entity-shift",
        "/user.id",
        "--rule",
        "/a.b=email",
        "--rule",
        "dt=date-shift:100",
        "--rule",
        "/drop.me=drop",
        "--report-file",
        report.to_str().unwrap(),
        csv.to_str().unwrap(),
    ]);
    assert!(
        r.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&r.stderr)
    );
    let out = String::from_utf8(r.stdout).unwrap();
    let mut lines = out.lines();
    assert_eq!(lines.next(), Some("user.id,a.b,dt"), "{out}");
    let row1_dt = lines.next().unwrap().split(',').nth(2).unwrap();
    let row2_dt = lines.next().unwrap().split(',').nth(2).unwrap();
    assert_ne!(
        row1_dt, row2_dt,
        "expected per-entity shift via /user.id: {out}"
    );
    assert_ne!(row1_dt, "2024-06-01");
    assert_ne!(row2_dt, "2024-06-01");
    let rep_text = fs::read_to_string(&report).unwrap();
    assert!(rep_text.contains("\"path\":\"/a.b\""), "{rep_text}");
    assert!(rep_text.contains("\"path\":\"/drop.me\""), "{rep_text}");

    let dup_csv = dir.join("dup.csv");
    fs::write(&dup_csv, "a.b,a.b\nx@y.com,z@w.com\n").unwrap();
    let r_dup = run_stury(&[
        "anonymize",
        "--seed",
        "7",
        "--dups",
        "refuse",
        "--rule",
        "/a.b=email",
        dup_csv.to_str().unwrap(),
    ]);
    assert!(!r_dup.status.success());
    let dup_err = String::from_utf8_lossy(&r_dup.stderr);
    assert!(
        dup_err.contains("duplicate key refused at /a.b"),
        "{dup_err}"
    );

    let _ = fs::remove_dir_all(&dir);
}
