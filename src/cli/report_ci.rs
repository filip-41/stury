//! CI diagnostic reporters (`--report lines|json|sarif|github|gitlab|junit`) and
//! line-independent SHA-256 finding fingerprinting.

#![forbid(unsafe_code)]

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::path::{Component, Path, PathBuf};

use stury::VERSION;
use stury::io::checksum::Sha256;
use stury::model::columnar::ScalarValue as SV;

use super::args::ReportFormat;
use super::diag::{EXIT_FALSE_OR_DIRTY, EXIT_OK};
use super::input::Obj;
use super::io::{lexical_clean, strip_win_verbatim, strip_win_verbatim_path};
use super::out::pretty_json_scalar;

const SARIF_SCHEMA_URI: &str = "https://json.schemastore.org/sarif-2.1.0.json";
const SARIF_VERSION: &str = "2.1.0";
const STURY_INFO_URI: &str = "https://github.com/filip-41/stury";
const JSON_REPORT_VERSION: u64 = 1;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) enum CiLevel {
    #[default]
    Error,
    Warning,
}

impl CiLevel {
    const fn name(self) -> &'static str {
        match self {
            Self::Error => "error",
            Self::Warning => "warning",
        }
    }
    const fn github_cmd(self) -> &'static str {
        match self {
            Self::Error => "::error",
            Self::Warning => "::warning",
        }
    }
    const fn gitlab_severity(self) -> &'static str {
        match self {
            Self::Error => "major",
            Self::Warning => "minor",
        }
    }
}

#[derive(Debug, Clone, Default)]
pub(crate) struct CiFinding {
    pub(crate) code: String,
    pub(crate) rule_name: String,
    pub(crate) level: CiLevel,
    pub(crate) file: String,
    pub(crate) line: usize,
    pub(crate) col: usize,
    pub(crate) offset: Option<usize>,
    pub(crate) format: String,
    pub(crate) pointer: String,
    pub(crate) schema_path: String,
    pub(crate) detail_key: String,
    pub(crate) message: String,
    pub(crate) suggestion: String,
    pub(crate) fingerprint: String,
    pub(crate) record_id: Option<u64>,
    pub(crate) exit_code: u8,
    pub(crate) baselined: bool,
    pub(crate) truncated_out: bool,
}

impl CiFinding {
    pub(crate) fn visible(&self) -> bool {
        !self.baselined && !self.truncated_out
    }

    pub(crate) fn error(
        code: impl Into<String>,
        file: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        let code = code.into();
        Self {
            rule_name: code.clone(),
            code,
            file: file.into(),
            message: message.into(),
            exit_code: EXIT_FALSE_OR_DIRTY,
            ..Self::default()
        }
    }

    pub(crate) fn syntax_error(target: &str, raw_msg: &str, exit_code: u8) -> Self {
        let (line, col, detail) = parse_location_prefix(target, raw_msg);
        Self {
            line,
            col,
            detail_key: detail.to_owned(),
            exit_code,
            ..Self::error("parse.error", target, detail)
        }
    }
}

fn parse_uint(s: &str) -> Option<(usize, &str)> {
    let n = s.bytes().take_while(u8::is_ascii_digit).count();
    (n > 0)
        .then(|| s[..n].parse().ok().map(|v| (v, &s[n..])))
        .flatten()
}

fn parse_location_prefix<'a>(target: &str, raw: &'a str) -> (usize, usize, &'a str) {
    let s = raw.strip_prefix("stury: ").unwrap_or(raw);
    let rest = if !target.is_empty() && s.starts_with(target) {
        &s[target.len()..]
    } else if let Some(after) = s.strip_prefix("<stdin>") {
        after
    } else {
        return (0, 0, s);
    };
    if let Some(detail) = rest.strip_prefix(": ") {
        return (0, 0, detail);
    }
    if let Some((line, t1)) = rest.strip_prefix(':').and_then(parse_uint) {
        if let Some(detail) = t1.strip_prefix(": ") {
            return (line, 0, detail);
        }
        if let Some((col, t2)) = t1.strip_prefix(':').and_then(parse_uint)
            && let Some(detail) = t2.strip_prefix(": ")
        {
            return (line, col, detail);
        }
    }
    (0, 0, s)
}

#[derive(Debug, Default)]
pub(crate) struct CiReport {
    pub(crate) suite_name: String,
    pub(crate) base_dir: Option<PathBuf>,
    pub(crate) targets: Vec<String>,
    target_idx: BTreeMap<String, usize>,
    pub(crate) findings: Vec<CiFinding>,
    pub(crate) baselined_count: usize,
    pub(crate) resolved_count: usize,
    pub(crate) truncated: bool,
}

impl CiReport {
    pub(crate) fn new(suite_name: impl Into<String>, base_dir: Option<PathBuf>) -> Self {
        Self {
            suite_name: suite_name.into(),
            base_dir,
            ..Self::default()
        }
    }

    pub(crate) fn normalize_path(&self, raw: &str) -> String {
        normalize_report_path(raw, self.base_dir.as_deref())
    }

    fn ensure_target(&mut self, label: String) -> usize {
        if let Some(&idx) = self.target_idx.get(&label) {
            return idx;
        }
        let idx = self.targets.len();
        self.targets.push(label.clone());
        self.target_idx.insert(label, idx);
        idx
    }

    pub(crate) fn add_target(&mut self, raw: &str) {
        let norm = self.normalize_path(raw);
        let _ = self.ensure_target(if norm.is_empty() {
            "<stdin>".into()
        } else {
            norm
        });
    }

    pub(crate) fn push(&mut self, mut f: CiFinding) {
        f.file = self.normalize_path(&f.file);
        if f.line == 0 {
            f.col = 0;
        }
        if f.exit_code == EXIT_OK && f.level == CiLevel::Error {
            f.exit_code = EXIT_FALSE_OR_DIRTY;
        }
        if f.fingerprint.is_empty() {
            f.fingerprint = compute_fingerprint(&f);
        }
        self.findings.push(f);
    }

    pub(crate) fn apply_max_errors(&mut self, max_errors: Option<usize>) {
        let Some(limit) = max_errors.filter(|&n| n > 0) else {
            return;
        };
        let mut per_file: BTreeMap<String, usize> = BTreeMap::new();
        for f in self.findings.iter_mut().filter(|f| !f.baselined) {
            let cnt = per_file.entry(f.file.clone()).or_insert(0);
            if *cnt >= limit {
                (f.truncated_out, self.truncated) = (true, true);
            } else {
                *cnt += 1;
            }
        }
    }

    pub(crate) fn worst_active_exit_code(&self) -> u8 {
        self.findings
            .iter()
            .filter(|f| !f.baselined && f.level == CiLevel::Error)
            .fold(EXIT_OK, |w, f| w.max(f.exit_code.max(EXIT_FALSE_OR_DIRTY)))
    }

    pub(crate) fn format_report(&mut self, fmt: ReportFormat) -> String {
        match fmt {
            ReportFormat::Json => emit_json_report(self),
            ReportFormat::Sarif => emit_sarif_report(self),
            ReportFormat::Github => emit_github_report(self),
            ReportFormat::Gitlab => emit_gitlab_report(self),
            ReportFormat::Junit => emit_junit_report(self),
            ReportFormat::Lines => emit_lines_report(self),
        }
    }
}

pub(crate) fn canonicalize_best_effort(path: &Path) -> PathBuf {
    let abs = if path.is_absolute() {
        lexical_clean(path)
    } else {
        lexical_clean(&std::env::current_dir().unwrap_or_default().join(path))
    };
    if let Ok(c) = std::fs::canonicalize(&abs) {
        return strip_win_verbatim_path(&c);
    }
    let (mut cur, mut tail) = (abs.as_path(), Vec::new());
    while let (Some(name), Some(parent)) = (cur.file_name(), cur.parent()) {
        tail.push(name);
        cur = parent;
        if let Ok(c) = std::fs::canonicalize(cur) {
            let mut out = strip_win_verbatim_path(&c);
            out.extend(tail.into_iter().rev());
            return out;
        }
    }
    strip_win_verbatim_path(&abs)
}

fn normalize_report_path(raw: &str, base_dir: Option<&Path>) -> String {
    if raw.is_empty() || raw == "-" || raw == "<stdin>" {
        return String::new();
    }
    match base_dir {
        Some(bd) => rel_path(
            &canonicalize_best_effort(bd),
            &canonicalize_best_effort(Path::new(raw)),
        ),
        None => clean_slashes(raw),
    }
}

pub(crate) fn clean_slashes(raw: &str) -> String {
    let stripped = strip_win_verbatim(raw.to_owned());
    let mut s = stripped.replace('\\', "/");
    if s.is_empty() {
        return s;
    }
    let bytes = s.as_bytes();
    let is_unc = bytes.starts_with(b"//") && bytes.get(2).is_some_and(|&b| b != b'/');
    let is_abs = !is_unc && bytes.starts_with(b"/");
    let rest = if is_unc {
        &s[2..]
    } else if is_abs {
        &s[1..]
    } else {
        &s[..]
    };
    let mut out = String::with_capacity(s.len());
    if is_unc {
        out.push_str("//");
    } else if is_abs {
        out.push('/');
    }
    let prefix_len = out.len();
    for seg in rest.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if out.len() > prefix_len {
            out.push('/');
        }
        out.push_str(seg);
    }
    if out.len() == prefix_len && !is_abs && !is_unc && rest.ends_with('/') {
        // Preserve empty relative result for inputs like "./".
        return String::new();
    }
    if out.len() == prefix_len && !is_abs && !is_unc {
        return ".".to_owned();
    }
    if out.len() == 1 && is_abs && rest == "." {
        return "/.".to_owned();
    }
    s.clear();
    out
}

#[inline]
fn comp_eq(a: &Component<'_>, b: &Component<'_>) -> bool {
    #[cfg(windows)]
    {
        a.as_os_str()
            .to_string_lossy()
            .eq_ignore_ascii_case(&b.as_os_str().to_string_lossy())
    }
    #[cfg(not(windows))]
    {
        a == b
    }
}

pub(crate) fn rel_path(base: &Path, target: &Path) -> String {
    let (bc, tc) = (
        strip_win_verbatim_path(base),
        strip_win_verbatim_path(target),
    );
    let (b_comps, t_comps): (Vec<_>, Vec<_>) =
        (bc.components().collect(), tc.components().collect());
    if b_comps
        .first()
        .zip(t_comps.first())
        .is_some_and(|(a, b)| !comp_eq(a, b))
    {
        return clean_slashes(&tc.to_string_lossy());
    }
    let common = b_comps
        .iter()
        .zip(&t_comps)
        .take_while(|(a, b)| comp_eq(a, b))
        .count();
    let mut parts = vec!["..".to_owned(); b_comps.len() - common];
    parts.extend(
        t_comps[common..]
            .iter()
            .map(|c| c.as_os_str().to_string_lossy().into_owned()),
    );
    if parts.is_empty() {
        ".".into()
    } else {
        parts.join("/")
    }
}

fn compute_fingerprint(f: &CiFinding) -> String {
    let detail = if f.detail_key.is_empty() {
        &f.message
    } else {
        &f.detail_key
    };
    let stable_schema_path = if f.schema_path.starts_with("#node/") {
        ""
    } else {
        f.schema_path.as_str()
    };
    let mut h = Sha256::new();
    for (i, part) in [
        f.code.as_str(),
        &f.file,
        &f.pointer,
        stable_schema_path,
        detail,
    ]
    .into_iter()
    .enumerate()
    {
        if i > 0 {
            h.update(&[0]);
        }
        h.update(part.as_bytes());
    }
    let mut hex = String::with_capacity(64);
    for b in h.finalize() {
        let _ = write!(hex, "{b:02x}");
    }
    hex
}

fn emit_lines_report(r: &CiReport) -> String {
    let mut out = String::new();
    for f in r.findings.iter().filter(|f| f.visible()) {
        let disp = if f.file.is_empty() {
            "<stdin>"
        } else {
            &f.file
        };
        let _ = match (f.line, f.col) {
            (l, c) if l > 0 && c > 0 => writeln!(out, "{disp}:{l}:{c}: {}", f.message),
            (l, _) if l > 0 => writeln!(out, "{disp}:{l}: {}", f.message),
            _ => writeln!(out, "{disp}: {}", f.message),
        };
    }
    out
}

fn emit_json_report(r: &CiReport) -> String {
    let (mut errors, mut warnings, mut new_cnt) = (0u64, 0u64, 0u64);
    for f in r.findings.iter().filter(|f| !f.baselined) {
        new_cnt += 1;
        if f.level == CiLevel::Error {
            errors += 1;
        } else {
            warnings += 1;
        }
    }
    let sum = Obj::new()
        .u("total", new_cnt + r.baselined_count as u64)
        .u("errors", errors)
        .u("warnings", warnings)
        .u("baselined", r.baselined_count as u64)
        .u("new", new_cnt)
        .u("resolved", r.resolved_count as u64)
        .when(r.truncated, |o| o.b("truncated", true))
        .build();
    let diags = r
        .findings
        .iter()
        .filter(|f| f.visible())
        .map(|f| {
            Obj::new()
                .s("code", &f.code)
                .s("severity", f.level.name())
                .s("message", &f.message)
                .s("file", &f.file)
                .u("line", f.line as u64)
                .u("column", f.col as u64)
                .s("pointer", &f.pointer)
                .s("schema_path", &f.schema_path)
                .s("fingerprint", &f.fingerprint)
                .opt_u("offset", f.offset.map(|o| o as u64))
                .opt_u("record", f.record_id)
                .opt_s("format", &f.format)
                .opt_s("suggestion", &f.suggestion)
                .build()
        })
        .collect();
    pretty_json_scalar(
        &Obj::new()
            .u("version", JSON_REPORT_VERSION)
            .f("summary", sum)
            .list("diagnostics", diags)
            .build(),
    )
}

fn sarif_uri(path: &str) -> String {
    let is_win = path.len() >= 3
        && path.as_bytes()[0].is_ascii_alphabetic()
        && &path.as_bytes()[1..3] == b":/";
    let first_slash = path.find('/');
    let mut out = String::with_capacity(path.len() + 16);
    let start = if is_win {
        let _ = write!(out, "file:///{}", &path[..2]);
        2
    } else {
        0
    };
    for (i, &c) in path.as_bytes()[start..].iter().enumerate() {
        let colon_rel = !is_win && c == b':' && first_slash.is_none_or(|fs| i + start < fs);
        if !(c.is_ascii_alphanumeric() || b"-._~!$&'()*+,;=@/:".contains(&c)) || colon_rel {
            let _ = write!(out, "%{c:02X}");
        } else {
            out.push(c as char);
        }
    }
    out
}

fn emit_sarif_report(r: &CiReport) -> String {
    let (mut rules, mut rule_idx) = (Vec::new(), BTreeMap::new());
    for f in r.findings.iter().filter(|f| f.visible()) {
        if !rule_idx.contains_key(f.code.as_str()) {
            rule_idx.insert(f.code.as_str(), rules.len());
            let desc = if f.rule_name.is_empty() {
                &f.code
            } else {
                &f.rule_name
            };
            rules.push(
                Obj::new()
                    .s("id", &f.code)
                    .f("shortDescription", Obj::new().s("text", desc).build())
                    .build(),
            );
        }
    }
    let results = r
        .findings
        .iter()
        .filter(|f| f.visible())
        .map(|f| {
            let has_props =
                !f.pointer.is_empty() || !f.schema_path.is_empty() || !f.suggestion.is_empty();
            Obj::new()
                .s("ruleId", &f.code)
                .u("ruleIndex", rule_idx[f.code.as_str()] as u64)
                .s("level", f.level.name())
                .f("message", Obj::new().s("text", &f.message).build())
                .when(!f.fingerprint.is_empty(), |o| {
                    o.f(
                        "partialFingerprints",
                        Obj::new()
                            .s("primaryLocationLineHash", &f.fingerprint)
                            .s("stury/v1", &f.fingerprint)
                            .build(),
                    )
                })
                .when(!f.file.is_empty(), |o| {
                    let phys = Obj::new()
                        .f(
                            "artifactLocation",
                            Obj::new().s("uri", sarif_uri(&f.file)).build(),
                        )
                        .when(f.line > 0, |p| {
                            p.f(
                                "region",
                                Obj::new()
                                    .u("startLine", f.line as u64)
                                    .opt_u("startColumn", (f.col > 0).then_some(f.col as u64))
                                    .build(),
                            )
                        })
                        .build();
                    o.list(
                        "locations",
                        vec![Obj::new().f("physicalLocation", phys).build()],
                    )
                })
                .when(has_props, |o| {
                    o.f(
                        "properties",
                        Obj::new()
                            .opt_s("pointer", &f.pointer)
                            .opt_s("schemaPath", &f.schema_path)
                            .opt_s("suggestion", &f.suggestion)
                            .build(),
                    )
                })
                .build()
        })
        .collect();
    let driver = Obj::new()
        .s("name", "stury")
        .s("version", VERSION)
        .s("informationUri", STURY_INFO_URI)
        .list("rules", rules)
        .build();
    let run = Obj::new()
        .f("tool", Obj::new().f("driver", driver).build())
        .list("results", results)
        .build();
    pretty_json_scalar(
        &Obj::new()
            .s("$schema", SARIF_SCHEMA_URI)
            .s("version", SARIF_VERSION)
            .list("runs", vec![run])
            .build(),
    )
}

fn push_github_escaped(out: &mut String, s: &str, is_prop: bool) {
    for ch in s.chars() {
        match ch {
            '%' => out.push_str("%25"),
            '\r' => out.push_str("%0D"),
            '\n' => out.push_str("%0A"),
            ':' if is_prop => out.push_str("%3A"),
            ',' if is_prop => out.push_str("%2C"),
            c => out.push(c),
        }
    }
}

fn emit_github_report(r: &CiReport) -> String {
    let mut out = String::new();
    for f in r.findings.iter().filter(|f| f.visible()) {
        out.push_str(f.level.github_cmd());
        let has_file = !f.file.is_empty();
        if has_file {
            out.push_str(" file=");
            push_github_escaped(&mut out, &f.file, true);
            if f.line > 0 {
                let _ = write!(out, ",line={}", f.line);
                if f.col > 0 {
                    let _ = write!(out, ",col={}", f.col);
                }
            }
        }
        if !f.code.is_empty() {
            out.push_str(if has_file { ",title=" } else { " title=" });
            push_github_escaped(&mut out, &f.code, true);
        }
        out.push_str("::");
        push_github_escaped(&mut out, &f.message, false);
        out.push('\n');
    }
    out
}

fn emit_gitlab_report(r: &CiReport) -> String {
    let items = r
        .findings
        .iter()
        .filter(|f| f.visible())
        .map(|f| {
            let loc = Obj::new()
                .s(
                    "path",
                    if f.file.is_empty() {
                        "<stdin>"
                    } else {
                        &f.file
                    },
                )
                .f("lines", Obj::new().u("begin", f.line.max(1) as u64).build())
                .build();
            Obj::new()
                .s("description", &f.message)
                .s("check_name", &f.code)
                .s("fingerprint", &f.fingerprint)
                .s("severity", f.level.gitlab_severity())
                .f("location", loc)
                .build()
        })
        .collect();
    pretty_json_scalar(&SV::List(items))
}

fn push_xml_escaped(out: &mut String, s: &str, is_attr: bool) {
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            '\n' if is_attr => out.push_str("&#10;"),
            '\r' => out.push_str("&#13;"),
            '\t' if is_attr => out.push_str("&#9;"),
            c if ((c as u32) < 0x20 && !matches!(c, '\n' | '\r' | '\t'))
                || matches!(c, '\u{FFFE}' | '\u{FFFF}') =>
            {
                out.push('?')
            }
            c => out.push(c),
        }
    }
}

fn push_xml_attr(out: &mut String, key: &str, val: &str) {
    let _ = write!(out, " {key}=\"");
    push_xml_escaped(out, val, true);
    out.push('"');
}

fn emit_junit_report(r: &mut CiReport) -> String {
    let mut by_case = vec![Vec::new(); r.targets.len()];
    let mut empty_idx = r
        .targets
        .iter()
        .position(|t| matches!(t.as_str(), "<stdin>" | "<filter>" | "<schema>"));
    let (mut fail_cases, mut case_has_err) = (0usize, vec![false; r.targets.len()]);
    for fi in 0..r.findings.len() {
        if !r.findings[fi].visible() {
            continue;
        }
        let ci = if !r.findings[fi].file.is_empty() {
            let file = r.findings[fi].file.clone();
            r.ensure_target(file)
        } else {
            *empty_idx.get_or_insert_with(|| r.ensure_target("<stdin>".into()))
        };
        if ci >= by_case.len() {
            by_case.resize_with(ci + 1, Vec::new);
            case_has_err.resize(ci + 1, false);
        }
        by_case[ci].push(fi);
        if r.findings[fi].level == CiLevel::Error && !case_has_err[ci] {
            (case_has_err[ci], fail_cases) = (true, fail_cases + 1);
        }
    }

    let suite = if r.suite_name.is_empty() {
        "stury"
    } else {
        &r.suite_name
    };
    let n = r.targets.len();
    let mut out = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites tests=\"{n}\" failures=\"{fail_cases}\" errors=\"0\">\n  <testsuite"
    );
    push_xml_attr(&mut out, "name", suite);
    let _ = writeln!(
        out,
        " tests=\"{n}\" failures=\"{fail_cases}\" errors=\"0\">"
    );
    for (ci, target) in r.targets.iter().enumerate() {
        out.push_str("    <testcase");
        push_xml_attr(&mut out, "classname", suite);
        push_xml_attr(&mut out, "name", target);
        let idxs = &by_case[ci];
        if idxs.is_empty() {
            out.push_str("/>\n");
            continue;
        }
        out.push_str(">\n");
        let err_idxs: Vec<usize> = idxs
            .iter()
            .copied()
            .filter(|&fi| r.findings[fi].level == CiLevel::Error)
            .collect();
        if err_idxs.is_empty() {
            out.push_str("      <system-out>");
            write_junit_lines(&mut out, &r.findings, idxs);
            out.push_str("</system-out>\n    </testcase>\n");
            continue;
        }
        let first = &r.findings[err_idxs[0]];
        out.push_str("      <failure");
        push_xml_attr(&mut out, "type", &first.code);
        let msg = if err_idxs.len() > 1 {
            format!("{} failures (first: {})", err_idxs.len(), first.message)
        } else {
            first.message.clone()
        };
        push_xml_attr(&mut out, "message", &msg);
        out.push('>');
        write_junit_lines(&mut out, &r.findings, idxs);
        out.push_str("</failure>\n    </testcase>\n");
    }
    out.push_str("  </testsuite>\n</testsuites>\n");
    out
}

fn write_junit_lines(out: &mut String, findings: &[CiFinding], idxs: &[usize]) {
    for (pos, &fi) in idxs.iter().enumerate() {
        if pos > 0 {
            out.push('\n');
        }
        let f = &findings[fi];
        if !f.file.is_empty() {
            push_xml_escaped(out, &f.file, false);
            if f.line > 0 {
                let _ = write!(out, ":{}", f.line);
                if f.col > 0 {
                    let _ = write!(out, ":{}", f.col);
                }
            }
            out.push_str(": ");
        }
        if f.level == CiLevel::Warning {
            out.push_str("warning: ");
        }
        if idxs.len() > 1 && !f.code.is_empty() {
            out.push('[');
            push_xml_escaped(out, &f.code, false);
            out.push_str("] ");
        }
        push_xml_escaped(out, &f.message, false);
        if !f.schema_path.is_empty() {
            out.push_str(" (schema: ");
            push_xml_escaped(out, &f.schema_path, false);
            out.push(')');
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn syntax_finding_strips_line_col_for_stable_fingerprint() {
        let f1 = CiFinding::syntax_error(
            "bad.json",
            "stury: bad.json:2:5: parse error: unexpected token",
            5,
        );
        let f2 = CiFinding::syntax_error(
            "bad.json",
            "stury: bad.json:19:1: parse error: unexpected token",
            5,
        );
        assert_eq!((f1.line, f1.col), (2, 5));
        assert_eq!((f2.line, f2.col), (19, 1));
        assert_eq!(f1.message, "parse error: unexpected token");
        assert_eq!(compute_fingerprint(&f1), compute_fingerprint(&f2));
    }

    #[test]
    fn clean_slashes_strips_win_verbatim_prefix() {
        assert_eq!(clean_slashes(r"\\?\C:\repo\a.json"), "C:/repo/a.json");
    }

    #[test]
    fn clean_slashes_preserves_unc_and_collapses_dots() {
        assert_eq!(
            clean_slashes(r"\\server\share\dir\.\a.json"),
            "//server/share/dir/a.json"
        );
        assert_eq!(
            clean_slashes("//server/share//sub/./b.json"),
            "//server/share/sub/b.json"
        );
        assert_eq!(clean_slashes("///root//a/./b/."), "/root/a/b");
        assert_eq!(clean_slashes("././a/./b/."), "a/b");
        assert_eq!(clean_slashes("."), ".");
    }
}
