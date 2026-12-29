//! Enforces one canonical implementation per unified primitive across the crate and bindings.
//!
//! Reuses `crate::scan_util` so comments, raw strings, char/byte literals, UTF-8 code points,
//! and `#[cfg(test)]` blocks are handled identically to `tests/it/layers.rs`.

use std::fs;
use std::path::Path;

use crate::scan_util::{
    collect_rs, compute_test_mask, line_at, strip_comments, strip_comments_and_strings,
};

struct CanonicalRule {
    name: &'static str,
    owners: &'static [&'static str],
    banned_tokens: &'static [&'static str],
    raw_banned_tokens: &'static [&'static str],
    hint: &'static str,
}

const CANONICAL_RULES: &[CanonicalRule] = &[
    CanonicalRule {
        name: "workspace-jail",
        owners: &["src/cli/jail.rs"],
        banned_tokens: &[
            "fn check_jailed_no_symlink(",
            "fn check_no_escaping_symlink(",
            "fn lexical_join_and_clean(",
            "struct JailedWorkspace",
        ],
        raw_banned_tokens: &[],
        hint: "use crate::cli::jail::JailedWorkspace",
    },
    CanonicalRule {
        name: "decimal-rescale-and-f64",
        owners: &["src/model/decimal.rs"],
        banned_tokens: &[
            "const POW10_I128",
            "fn decimal_to_f64(",
            "fn decimal_to_f64_wide(",
            "fn decimal_to_f64_lossy(",
            "fn rescale_decimal128_checked(",
            "fn rescale_decimal128_round_half_away(",
            "fn rescale_decimal128_sat(",
            "fn scale_f64_pow10(",
        ],
        raw_banned_tokens: &[],
        hint: "use crate::model::decimal",
    },
    CanonicalRule {
        name: "scalar-heap-size",
        owners: &["src/model/columnar/scalar.rs"],
        banned_tokens: &[
            "fn scalar_bytes(",
            "fn heap_size_and_nodes(",
            "fn heap_size(",
        ],
        raw_banned_tokens: &[],
        hint: "use ScalarValue::heap_size / heap_size_and_nodes",
    },
    CanonicalRule {
        name: "iso-date-formatter",
        owners: &["src/model/write.rs"],
        banned_tokens: &["fn format_ymd("],
        raw_banned_tokens: &[],
        hint: "use crate::model::write::{format_date32, format_timestamp_us_sep, format_timestamp_ns_fixed}",
    },
    CanonicalRule {
        name: "cli-flag-registry",
        owners: &["src/cli/args/flags_def.rs"],
        banned_tokens: &[
            "const KNOWN_FLAGS: &[&str]",
            "macro_rules! for_each_cli_flag",
        ],
        raw_banned_tokens: &["flag!(\"help\""],
        hint: "declare CLI flags exclusively in src/cli/args/flags_def.rs::for_each_cli_flag!",
    },
    CanonicalRule {
        name: "budget-lease",
        owners: &["src/model/columnar/mod.rs"],
        banned_tokens: &["struct BudgetGuard"],
        raw_banned_tokens: &[],
        hint: "use crate::model::columnar::BudgetLease",
    },
    CanonicalRule {
        name: "schema-loader",
        owners: &["src/cli/schema.rs"],
        banned_tokens: &[
            "fn detect_schema_dialect(",
            "fn load_schema_bytes(",
            "fn validate_doc_bytes(",
        ],
        raw_banned_tokens: &[],
        hint: "use src/cli/schema.rs::{detect_schema_dialect, load_schema_bytes, validate_doc_bytes}",
    },
    CanonicalRule {
        name: "order-key-category",
        owners: &["src/ir/plan/mod.rs"],
        banned_tokens: &["enum OrderKeyCategory", "fn validate_asof_order_types("],
        raw_banned_tokens: &[],
        hint: "use crate::ir::{OrderKeyCategory, validate_order_key_types, AsofTolerance}",
    },
    CanonicalRule {
        name: "hive-part-expr",
        owners: &["src/lang/sql/glob_extract.rs"],
        banned_tokens: &["enum PartExpr", "enum PartUnaryOp", "fn convert_part_expr("],
        raw_banned_tokens: &[],
        hint: "re-export RawPartExpr/RawPartUnaryOp from crate::lang::sql::glob_extract",
    },
    CanonicalRule {
        name: "dead-vm-opcodes",
        owners: &[],
        banned_tokens: &["Op::CheckPath", "Op::SetField", "fn exec_set_field("],
        raw_banned_tokens: &[],
        hint: "these VM opcodes were removed as dead code; use Op::SetPath",
    },
];

fn scan_banned(
    rel_norm: &str,
    haystack: &str,
    test_mask: &[bool],
    rule: &CanonicalRule,
    tokens: &[&str],
    violations: &mut Vec<String>,
) {
    for &tok in tokens {
        let mut pos = 0;
        while let Some(off) = haystack[pos..].find(tok) {
            let abs = pos + off;
            if !test_mask.get(abs).copied().unwrap_or(false) {
                violations.push(format!(
                    "{rel_norm}:{}: duplicate `{}` token `{tok}`; {}",
                    line_at(haystack, abs),
                    rule.name,
                    rule.hint
                ));
            }
            pos = abs + tok.len();
        }
    }
}

fn check_file(rel_norm: &str, raw: &str, violations: &mut Vec<String>) {
    let clean = strip_comments_and_strings(raw);
    let test_mask = compute_test_mask(&clean);
    let no_comments = strip_comments(raw, false);
    debug_assert_eq!(clean.len(), no_comments.len());
    for rule in CANONICAL_RULES {
        if rule.owners.contains(&rel_norm) {
            continue;
        }
        scan_banned(
            rel_norm,
            &clean,
            &test_mask,
            rule,
            rule.banned_tokens,
            violations,
        );
        if !rule.raw_banned_tokens.is_empty() {
            scan_banned(
                rel_norm,
                &no_comments,
                &test_mask,
                rule,
                rule.raw_banned_tokens,
                violations,
            );
        }
    }
    // Enforce snake_case canonical JSON formatting for ImpactReport across bindings.
    if rel_norm.starts_with("bindings/") && rel_norm.ends_with(".rs") {
        for needle in ["rep.verdict", "rep.mode", "f.classification"] {
            let mut pos = 0;
            while let Some(off) = no_comments[pos..].find(needle) {
                let abs = pos + off;
                if !test_mask.get(abs).copied().unwrap_or(false) {
                    let before = &no_comments[..abs];
                    if let Some(fmt_off) = before.rfind("format!(") {
                        let span = &before[fmt_off..];
                        if span.contains(":?") && !span.contains(';') {
                            violations.push(format!(
                                "{rel_norm}:{}: format ImpactReport via rep.to_json_string(...) instead of Debug",
                                line_at(&no_comments, abs)
                            ));
                        }
                    }
                }
                pos = abs + needle.len();
            }
        }
    }
}

#[test]
fn enforce_canonical_primitives() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut files = Vec::new();
    collect_rs(&root.join("src"), &mut files);
    collect_rs(&root.join("bindings/c/src"), &mut files);
    collect_rs(&root.join("bindings/python/src"), &mut files);
    collect_rs(&root.join("bindings/wasm/src"), &mut files);
    files.sort();
    assert!(!files.is_empty());

    let mut violations = Vec::new();
    for path in files {
        let rel = path.strip_prefix(root).unwrap();
        let rel_norm = rel.to_string_lossy().replace('\\', "/");
        let raw = fs::read_to_string(&path).expect("read source file");
        check_file(&rel_norm, &raw, &mut violations);
    }

    assert!(
        violations.is_empty(),
        "canonical-primitive tidy gate failed ({} violations):\n{}",
        violations.len(),
        violations.join("\n")
    );
}

#[test]
fn tidy_gate_catches_duplicates_and_ignores_comments_and_tests() {
    let mut v = Vec::new();
    check_file(
        "src/cli/example.rs",
        "// fn check_jailed_no_symlink(\n#[cfg(test)]\nmod tests { fn scalar_bytes() {} }\n",
        &mut v,
    );
    assert!(v.is_empty(), "false positives: {v:?}");

    check_file(
        "src/engine/bad.rs",
        "pub fn decimal_to_f64(x: i128, s: i8) -> f64 { 0.0 }\n",
        &mut v,
    );
    assert_eq!(v.len(), 1, "expected duplicate decimal catch: {v:?}");

    let mut v_flag = Vec::new();
    check_file(
        "src/cli/completions.rs",
        "let x = flag!(\"help\", None);\n",
        &mut v_flag,
    );
    assert_eq!(v_flag.len(), 1, "expected raw flag! catch: {v_flag:?}");

    let mut v_fmt = Vec::new();
    check_file(
        "bindings/wasm/src/bad.rs",
        "let _ = \"safe\"; // ééé\nlet s = format!(\"{:?}\", rep.verdict); // ééé\n",
        &mut v_fmt,
    );
    assert_eq!(v_fmt.len(), 1, "expected Debug verdict catch: {v_fmt:?}");

    let mut v_own = Vec::new();
    check_file(
        "src/model/decimal.rs",
        "pub fn decimal_to_f64(x: i128, s: i8) -> f64 { 0.0 }\n",
        &mut v_own,
    );
    assert!(v_own.is_empty(), "owner should be allowed: {v_own:?}");

    // Unbalanced `}` inside test strings must not end the test mask early.
    let mut v_unbal = Vec::new();
    check_file(
        "src/cli/example.rs",
        "#[cfg(test)]\nmod t { const S: &str = \"}\"; fn scalar_bytes() {} }\n",
        &mut v_unbal,
    );
    assert!(
        v_unbal.is_empty(),
        "unbalanced brace in test string: {v_unbal:?}"
    );

    // `#[cfg(test)]` inside a production string must NOT mask subsequent prod code.
    let mut v_str = Vec::new();
    check_file(
        "src/cli/completions.rs",
        "const S: &str = \"#[cfg(test)]\";\nlet x = flag!(\"help\", None);\n",
        &mut v_str,
    );
    assert_eq!(
        v_str.len(),
        1,
        "expected raw flag! catch after fake cfg string: {v_str:?}"
    );

    // `#[cfg(all(test, ...))]` and whitespace variants mask test code; `cfg(not(test))` does not.
    let mut v_cfg = Vec::new();
    check_file(
        "src/cli/example.rs",
        "#[cfg( test )]\nmod a { fn scalar_bytes() {} }\n#[cfg(all(unix, test))]\nmod b { fn heap_size() {} }\n",
        &mut v_cfg,
    );
    assert!(
        v_cfg.is_empty(),
        "cfg(test) variants should be masked: {v_cfg:?}"
    );

    let mut v_not = Vec::new();
    check_file(
        "src/cli/example.rs",
        "#[cfg(not(test))]\nfn scalar_bytes() {}\n",
        &mut v_not,
    );
    assert_eq!(
        v_not.len(),
        1,
        "cfg(not(test)) must NOT be masked: {v_not:?}"
    );

    // Nested `cfg(all(all(test, ...), ...))` masks test code, while `all(not(test), ...)`
    // and `any(test, ...)` remain active.
    let mut v_nested = Vec::new();
    check_file(
        "src/cli/example.rs",
        "#[cfg(all(all(test, unix), feature = \"std\"))]\nmod c { fn scalar_bytes() {} }\n",
        &mut v_nested,
    );
    assert!(
        v_nested.is_empty(),
        "nested cfg(all(all(test, ...), ...)) should be masked: {v_nested:?}"
    );

    let mut v_non_test = Vec::new();
    check_file(
        "src/cli/example.rs",
        "#[cfg(all(not(test), unix))]\nfn scalar_bytes() {}\n#[cfg(any(test, unix))]\nfn heap_size() {}\n",
        &mut v_non_test,
    );
    assert_eq!(
        v_non_test.len(),
        2,
        "cfg(all(not(test), ...)) and cfg(any(test, ...)) must NOT be masked: {v_non_test:?}"
    );
}
