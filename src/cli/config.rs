//! Project configuration (`stury.toml`) upward discovery, zero-dependency TOML parsing via
//! `stury::formats::toml`, strict root-jail path security, `did_you_mean` diagnostics,
//! per-file policy resolution, and `stury config [show|validate|schema]` subcommand.

#![forbid(unsafe_code)]

use std::env;
use std::fmt::Write as _;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use stury::formats::toml::parse_toml_tape;
use stury::host::ByteWrite;
use stury::lang::did_you_mean;
use stury::lang::sq::ShadowingPolicy;
use stury::model::columnar::ScalarValue as SV;
use stury::model::format::FormatId;

use super::RunExit;
use super::args::{
    CliFactsPolicy, CliFlagsSet, CliOptions, ColorMode, ConfigSubcmd, OutputFormat, QueryLang,
    ReportFormat, Subcommand,
};
use super::baseline::load_baseline;
use super::diag::{CliError as E, EXIT_OK};
use super::input::{Res, map_write_err, s_obj, sb, sf, ss, su};
use super::jail::{JailPolicy, JailedWorkspace};
use super::out::{OutWriter, pretty_json_scalar};
use super::report_ci::{canonicalize_best_effort, clean_slashes, rel_path};
use super::walk::{CompiledGlob, glob_list_matches, has_positive_glob};

const MAX_CONFIG_BYTES: u64 = 16 * 1024 * 1024;

#[derive(Debug, Default, Clone)]
pub(crate) struct DsvConfig {
    pub(crate) delimiter: Option<u8>,
    pub(crate) comment: Option<u8>,
    pub(crate) quote: Option<u8>,
    pub(crate) no_header: Option<bool>,
    pub(crate) ragged: Option<bool>,
    pub(crate) all_strings: Option<bool>,
}

fn set_opt<T>(dst: &mut Option<T>, v: Option<T>, cli: bool) {
    if !cli && v.is_some() {
        *dst = v;
    }
}
fn set_val<T>(dst: &mut T, v: Option<T>, cli: bool) {
    if !cli && let Some(x) = v {
        *dst = x;
    }
}

impl DsvConfig {
    fn parse_field(&mut self, cx: CfgParser<'_>, sc: &str, k: &str, v: &SV) -> Result<bool, E> {
        let fq = format!("{sc}.{k}");
        match k {
            "delimiter" => self.delimiter = Some(cx.ascii_char(&fq, v)?),
            "comment" => self.comment = Some(cx.ascii_char(&fq, v)?),
            "quote" => self.quote = Some(cx.ascii_char(&fq, v)?),
            "no_header" => self.no_header = Some(cx.bool(&fq, v)?),
            "ragged" => self.ragged = Some(cx.bool(&fq, v)?),
            "all_strings" => self.all_strings = Some(cx.bool(&fq, v)?),
            _ => return Ok(false),
        }
        Ok(true)
    }
    fn apply(&self, d: &mut CliOptions, s: CliFlagsSet) {
        set_opt(&mut d.delimiter, self.delimiter, s.delimiter);
        set_opt(&mut d.comment, self.comment, s.comment);
        set_opt(&mut d.quote, self.quote, s.quote);
        if let Some(nh) = self.no_header
            && !s.header
        {
            (d.no_header, d.header) = (nh, Some(!nh));
        }
        set_val(&mut d.ragged, self.ragged, s.ragged);
        set_val(&mut d.all_strings, self.all_strings, s.all_strings);
    }
}

#[derive(Debug, Default, Clone)]
pub(crate) struct FmtConfig {
    pub(crate) indent: Option<i8>,
    pub(crate) tab: Option<bool>,
    pub(crate) compact: Option<bool>,
    pub(crate) sort_keys: Option<bool>,
    pub(crate) ascii: Option<bool>,
    pub(crate) facts_policy: Option<CliFactsPolicy>,
}

impl FmtConfig {
    fn parse_field(&mut self, cx: CfgParser<'_>, sc: &str, k: &str, v: &SV) -> Result<bool, E> {
        let fq = format!("{sc}.{k}");
        match k {
            "indent" => {
                let n = cx.i64(&fq, v)?;
                if !(0..=7).contains(&n) {
                    return Err(cx.err(format!("'{fq}' must be in 0..=7")));
                }
                self.indent = Some(n as i8);
            }
            "tab" => self.tab = Some(cx.bool(&fq, v)?),
            "compact" => self.compact = Some(cx.bool(&fq, v)?),
            "sort_keys" => self.sort_keys = Some(cx.bool(&fq, v)?),
            "ascii" => self.ascii = Some(cx.bool(&fq, v)?),
            "facts_policy" => self.facts_policy = Some(cx.facts(&fq, v)?),
            _ => return Ok(false),
        }
        Ok(true)
    }
    fn validate(&self, cx: CfgParser<'_>, sc: &str) -> Result<(), E> {
        if self.tab == Some(true) && self.indent.is_some() {
            return Err(cx.err(format!("'tab' and 'indent' cannot both be set in {sc}")));
        }
        if self.compact == Some(true) && (self.indent.is_some() || self.tab == Some(true)) {
            return Err(cx.err(format!(
                "'compact' cannot be combined with 'indent' or 'tab' in {sc}"
            )));
        }
        Ok(())
    }
    fn apply_layout(&self, d: &mut CliOptions, s: CliFlagsSet) {
        if !s.layout {
            if let Some(c) = self.compact {
                d.compact = c;
                if c {
                    (d.tab, d.explicit_indent) = (false, None);
                }
            }
            if let Some(t) = self.tab {
                d.tab = t;
                if t {
                    (d.compact, d.explicit_indent) = (false, Some(-1));
                }
            }
            if let Some(n) = self.indent {
                (d.compact, d.tab, d.explicit_indent) = (false, false, Some(n));
            }
        }
        set_val(&mut d.sort_keys, self.sort_keys, s.sort_keys);
        set_val(&mut d.ascii_output, self.ascii, s.ascii);
    }
    fn apply_facts(&self, d: &mut CliOptions, s: CliFlagsSet) {
        set_val(&mut d.facts_policy, self.facts_policy, s.facts_policy);
    }
}

#[derive(Debug, Default, Clone)]
pub(crate) struct ConfigDefaults {
    pub(crate) query_lang: Option<QueryLang>,
    pub(crate) color: Option<ColorMode>,
    pub(crate) lib_dirs: Vec<String>,
    pub(crate) threads: Option<usize>,
    pub(crate) max_depth: Option<usize>,
    pub(crate) max_memory: Option<usize>,
    pub(crate) max_steps: Option<u64>,
    pub(crate) max_nodes: Option<usize>,
    pub(crate) dsv: DsvConfig,
    pub(crate) facts_policy: Option<CliFactsPolicy>,
    pub(crate) sq_shadowing: Option<ShadowingPolicy>,
}

#[derive(Debug, Default, Clone)]
pub(crate) struct ConfigFiles {
    pub(crate) include: Vec<CompiledGlob>,
    pub(crate) include_raw: Vec<String>,
    pub(crate) exclude: Vec<CompiledGlob>,
    pub(crate) exclude_raw: Vec<String>,
    pub(crate) respect_gitignore: Option<bool>,
    pub(crate) hidden: Option<bool>,
}

#[derive(Debug, Default, Clone)]
pub(crate) struct ConfigCheck {
    pub(crate) report: Option<ReportFormat>,
    pub(crate) baseline: Option<String>,
    pub(crate) max_errors: Option<usize>,
    pub(crate) skip_bad: Option<bool>,
    pub(crate) max_bad_rows: Option<u64>,
    pub(crate) max_bad_ratio: Option<f64>,
}

#[derive(Debug, Default, Clone)]
pub(crate) struct ConfigFmt {
    pub(crate) layout: FmtConfig,
    pub(crate) report: Option<ReportFormat>,
}

#[derive(Debug, Default, Clone)]
pub(crate) struct ConfigRule {
    pub(crate) index: usize,
    pub(crate) files: Vec<CompiledGlob>,
    pub(crate) files_raw: Vec<String>,
    pub(crate) exclude: Vec<CompiledGlob>,
    pub(crate) exclude_raw: Vec<String>,
    pub(crate) format: Option<(FormatId, String)>,
    pub(crate) schema: Option<(String, String)>,
    pub(crate) layout: FmtConfig,
    pub(crate) dsv: DsvConfig,
    pub(crate) sheet: Option<String>,
    pub(crate) eval_formulas: Option<bool>,
    pub(crate) expand_env: Option<bool>,
}

#[derive(Debug, Clone)]
pub(crate) struct ProjectConfig {
    pub(crate) explicit: bool,
    pub(crate) version: i64,
    pub(crate) path: PathBuf,
    pub(crate) root_dir: PathBuf,
    pub(crate) defaults: ConfigDefaults,
    pub(crate) files: ConfigFiles,
    pub(crate) check: ConfigCheck,
    pub(crate) fmt: ConfigFmt,
    pub(crate) rules: Vec<ConfigRule>,
}

impl ProjectConfig {
    pub(crate) fn path_rel(&self, path: &Path) -> Option<(String, bool)> {
        let s = path.to_string_lossy();
        if matches!(s.as_ref(), "" | "-" | "<stdin>") {
            return None;
        }
        let r = rel_path(&self.root_dir, &canonicalize_best_effort(path));
        let out = r == ".." || r.starts_with("../") || Path::new(&r).is_absolute();
        Some((r, out))
    }
    pub(crate) fn rule_format_for_rel(&self, rel: &str) -> Option<FormatId> {
        self.rules.iter().rev().find_map(|r| {
            r.format
                .as_ref()
                .filter(|_| r.matches(rel))
                .map(|(f, _)| *f)
        })
    }
    pub(crate) fn resolve_for_file(
        &self,
        base: &CliOptions,
        path: &str,
    ) -> (CliOptions, Vec<usize>) {
        let (mut eff, mut matched) = (base.clone(), Vec::new());
        let Some((rel, outside)) = (!self.rules.is_empty())
            .then(|| self.path_rel(Path::new(path)))
            .flatten()
        else {
            return (eff, matched);
        };
        if outside && !self.explicit {
            return (eff, matched);
        }
        let (set, is_fe) = (
            base.cli_set,
            matches!(base.subcommand, Subcommand::Fmt | Subcommand::Edit),
        );
        for r in self.rules.iter().filter(|r| r.matches(&rel)) {
            matched.push(r.index);
            set_opt(&mut eff.from, r.format.as_ref().map(|(f, _)| *f), set.from);
            if let Some((ref sp, _)) = r.schema
                && !set.schema
            {
                eff.schema_path = (!sp.is_empty()).then(|| sp.clone());
            }
            r.dsv.apply(&mut eff, set);
            r.layout.apply_facts(&mut eff, set);
            set_opt(&mut eff.sheet, r.sheet.clone(), set.sheet);
            set_val(&mut eff.eval_formulas, r.eval_formulas, set.eval_formulas);
            set_val(&mut eff.expand_env, r.expand_env, set.expand_env);
            if is_fe {
                r.layout.apply_layout(&mut eff, set);
            }
        }
        (eff, matched)
    }
    pub(crate) fn has_any_rule_schema(&self) -> bool {
        self.rules
            .iter()
            .any(|r| r.schema.as_ref().is_some_and(|(p, _)| !p.is_empty()))
    }
}

impl ConfigRule {
    fn matches(&self, rel: &str) -> bool {
        let fb = !self.files.is_empty() && !has_positive_glob(&self.files);
        glob_list_matches(&self.files, rel, fb) && !glob_list_matches(&self.exclude, rel, false)
    }
}

pub(crate) fn resolve_opt_for_file(
    o: &CliOptions,
    cfg: Option<&ProjectConfig>,
    fp: Option<&str>,
) -> CliOptions {
    let (eff, m) = cfg.zip(fp).map_or_else(
        || (o.clone(), Vec::new()),
        |(c, p)| c.resolve_for_file(o, p),
    );
    if o.explain_config {
        explain_file_policy(fp.unwrap_or("<stdin>"), &eff, &m);
    }
    eff
}

fn find_stury_toml_upward() -> Option<PathBuf> {
    let cwd = env::current_dir().ok()?;
    for dir in std::iter::successors(Some(cwd.as_path()), |d| d.parent()) {
        let cand = dir.join("stury.toml");
        if cand.is_file() {
            return Some(cand);
        }
        if dir.join(".git").exists() {
            break;
        }
    }
    None
}

pub(crate) fn find_stury_toml(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Option<PathBuf> {
    if let Some(c) = cfg {
        return Some(c.path.clone());
    }
    if let Some(ref p) = o.config_file {
        return Some(PathBuf::from(p));
    }
    if let Ok(p) = env::var("STURY_CONFIG")
        && !p.is_empty()
    {
        return Some(PathBuf::from(p));
    }
    find_stury_toml_upward()
}

pub(crate) fn discover_and_load(o: &CliOptions) -> Result<Option<ProjectConfig>, E> {
    if o.no_config {
        return Ok(None);
    }
    if let Some(ref p) = o.config_file {
        return load_config_file(Path::new(p), true).map(Some);
    }
    if let Ok(p) = env::var("STURY_CONFIG")
        && !p.is_empty()
    {
        return load_config_file(Path::new(&p), true).map(Some);
    }
    match find_stury_toml_upward() {
        Some(cand) => load_config_file(&cand, false).map(Some),
        None => Ok(None),
    }
}

pub(crate) fn apply_config_to_options(o: &mut CliOptions, cfg: &ProjectConfig) {
    let (set, d) = (o.cli_set, &cfg.defaults);
    set_val(&mut o.lang, d.query_lang, set.lang);
    set_val(&mut o.color, d.color, set.color);
    o.lib_paths.extend(d.lib_dirs.iter().cloned());
    set_opt(&mut o.threads, d.threads, set.threads);
    set_opt(&mut o.max_depth, d.max_depth, set.max_depth);
    set_opt(&mut o.max_memory, d.max_memory, set.max_memory);
    set_opt(&mut o.max_steps, d.max_steps, set.max_steps);
    set_opt(&mut o.max_nodes, d.max_nodes, set.max_nodes);
    d.dsv.apply(o, set);
    set_val(&mut o.facts_policy, d.facts_policy, set.facts_policy);
    set_val(&mut o.sq_shadowing, d.sq_shadowing, set.sq_shadowing);
    if cfg.files.respect_gitignore == Some(false) && !set.no_ignore {
        o.no_ignore = true;
    }
    if cfg.files.hidden == Some(true) && !set.hidden {
        o.hidden = true;
    }
    if o.subcommand == Subcommand::Validate {
        let ck = &cfg.check;
        set_opt(
            &mut o.report,
            ck.report,
            set.report || o.update_baseline.is_some(),
        );
        let bl_off =
            set.baseline || o.no_baseline || o.update_baseline.is_some() || o.quarantine.is_some();
        set_opt(&mut o.baseline, ck.baseline.clone(), bl_off);
        set_opt(&mut o.max_errors, ck.max_errors, set.max_errors);
        set_val(&mut o.skip_bad, ck.skip_bad, set.skip_bad);
        set_opt(&mut o.max_bad_rows, ck.max_bad_rows, set.max_bad_rows);
        set_opt(&mut o.max_bad_ratio, ck.max_bad_ratio, set.max_bad_ratio);
    }
    if matches!(o.subcommand, Subcommand::Fmt | Subcommand::Edit) {
        cfg.fmt.layout.apply_layout(o, set);
        cfg.fmt.layout.apply_facts(o, set);
        if o.check {
            set_opt(&mut o.report, cfg.fmt.report, set.report || o.diff_preview);
        }
    }
}

pub(crate) fn explain_config_header(cfg: Option<&ProjectConfig>) {
    let mut se = io::stderr().lock();
    let _ = match cfg {
        Some(c) => writeln!(
            se,
            "config: {} (root: {})",
            clean_slashes(&c.path.to_string_lossy()),
            clean_slashes(&c.root_dir.to_string_lossy())
        ),
        None => writeln!(se, "config: none"),
    };
}

pub(crate) fn explain_file_policy(path: &str, eff: &CliOptions, matched: &[usize]) {
    let mut se = io::stderr().lock();
    let disp = if path == "-" || path.is_empty() {
        "<stdin>"
    } else {
        path
    };
    let (fmt, sp) = (
        eff.from.map_or("auto", FormatId::name),
        eff.schema_path.as_deref().unwrap_or("none"),
    );
    let _ = write!(se, "{disp}: format={fmt}, schema={sp}");
    if eff.compact {
        let _ = write!(se, ", compact=true");
    } else if eff.tab {
        let _ = write!(se, ", tab=true");
    } else if let Some(n) = eff.explicit_indent {
        let _ = write!(se, ", indent={n}");
    }
    if !matched.is_empty() {
        let rs: Vec<_> = matched.iter().map(|r| format!("#{r}")).collect();
        let _ = write!(se, " (rules {})", rs.join(", "));
    }
    let _ = writeln!(se);
}

// ============================================================================
// TOML loader & strict validator (using stury::formats::toml)
// ============================================================================

#[rustfmt::skip]
const TOP_KEYS: &[&str] = &["version", "defaults", "files", "check", "fmt", "rules", "pipeline"];
#[rustfmt::skip]
const DEFAULTS_KEYS: &[&str] = &["query_lang", "color", "lib_dirs", "threads", "max_depth", "max_memory", "max_steps", "max_nodes", "delimiter", "comment", "quote", "no_header", "ragged", "all_strings", "facts_policy", "sq_shadowing_keywords"];
#[rustfmt::skip]
const FILES_KEYS: &[&str] = &["include", "exclude", "respect_gitignore", "hidden"];
#[rustfmt::skip]
const CHECK_KEYS: &[&str] = &["report", "baseline", "max_errors", "skip_bad", "max_bad_rows", "max_bad_ratio"];
#[rustfmt::skip]
const FMT_KEYS: &[&str] = &["indent", "tab", "compact", "sort_keys", "ascii", "facts_policy", "report"];
#[rustfmt::skip]
const RULE_KEYS: &[&str] = &["files", "exclude", "format", "schema", "indent", "tab", "compact", "sort_keys", "ascii", "facts_policy", "delimiter", "comment", "quote", "no_header", "ragged", "all_strings", "sheet", "eval_formulas", "expand_env"];
#[rustfmt::skip]
const FACTS_MAP: &[(&str, CliFactsPolicy)] = &[("preserve", CliFactsPolicy::Preserve), ("drop", CliFactsPolicy::Drop), ("strict", CliFactsPolicy::Strict), ("warn", CliFactsPolicy::Warn)];
#[rustfmt::skip]
const COLOR_MAP: &[(&str, ColorMode)] = &[("auto", ColorMode::Auto), ("always", ColorMode::Always), ("never", ColorMode::Never)];
#[rustfmt::skip]
const SHADOW_MAP: &[(&str, ShadowingPolicy)] = &[("warn", ShadowingPolicy::Warn), ("disabled", ShadowingPolicy::Disabled), ("enforce", ShadowingPolicy::Enforce), ("strict-enforce", ShadowingPolicy::StrictEnforce), ("strict_enforce", ShadowingPolicy::StrictEnforce)];
#[rustfmt::skip]
const QUERY_LANG_MAP: &[(&str, QueryLang)] = &[("jq", QueryLang::Jq), ("sq", QueryLang::Sq), ("sql", QueryLang::Sql), ("jsonpath", QueryLang::JsonPath), ("jp", QueryLang::JsonPath), ("xpath", QueryLang::XPath), ("xp", QueryLang::XPath), ("css", QueryLang::Css)];

#[derive(Clone, Copy)]
struct CfgParser<'a> {
    path: &'a str,
    root_dir: &'a Path,
    explicit: bool,
}

impl<'a> CfgParser<'a> {
    fn err(&self, msg: impl std::fmt::Display) -> E {
        E::usage(format!("stury: config error ({}): {msg}", self.path))
    }
    fn check_keys(&self, sec: &str, fs: &[(Box<str>, SV)], allowed: &[&str]) -> Result<(), E> {
        for (k, _) in fs {
            if !allowed.contains(&k.as_ref()) {
                let h = did_you_mean(k, allowed.iter().copied())
                    .map_or_else(String::new, |s| format!("; did you mean '{s}'?"));
                return Err(self.err(format!("unknown key '{k}' in {sec}{h}")));
            }
        }
        Ok(())
    }
    fn table<'v>(&self, k: &str, v: &'v SV) -> Result<&'v [(Box<str>, SV)], E> {
        if let SV::Struct(fs) = v {
            Ok(fs)
        } else {
            Err(self.err(format!("'{k}' must be a table")))
        }
    }
    fn str<'v>(&self, k: &str, v: &'v SV) -> Result<&'v str, E> {
        if let SV::Utf8(s) = v {
            Ok(s)
        } else {
            Err(self.err(format!("'{k}' must be a string")))
        }
    }
    fn bool(&self, k: &str, v: &SV) -> Result<bool, E> {
        if let SV::Bool(b) = v {
            Ok(*b)
        } else {
            Err(self.err(format!("'{k}' must be a boolean")))
        }
    }
    fn i64(&self, k: &str, v: &SV) -> Result<i64, E> {
        match v {
            SV::Int64(n) => Ok(*n),
            SV::UInt64(n) => i64::try_from(*n).map_err(|_| self.err(format!("'{k}' out of range"))),
            _ => Err(self.err(format!("'{k}' must be an integer"))),
        }
    }
    fn pos_usize(&self, k: &str, v: &SV) -> Result<usize, E> {
        usize::try_from(self.i64(k, v)?)
            .ok()
            .filter(|&x| x >= 1)
            .ok_or_else(|| self.err(format!("'{k}' must be >= 1")))
    }
    fn str_list(&self, k: &str, v: &SV) -> Result<Vec<String>, E> {
        let SV::List(xs) = v else {
            return Err(self.err(format!("'{k}' must be an array of strings")));
        };
        xs.iter()
            .map(|it| self.str(k, it).map(str::to_owned))
            .collect()
    }
    fn globs_pair(&self, k: &str, v: &SV) -> Result<(Vec<CompiledGlob>, Vec<String>), E> {
        let raws = self.str_list(k, v)?;
        let gs = raws
            .iter()
            .map(|r| {
                CompiledGlob::parse(r)
                    .map_err(|m| self.err(format!("invalid glob '{r}' in '{k}': {m}")))
            })
            .collect::<Result<_, _>>()?;
        Ok((gs, raws))
    }
    fn ascii_char(&self, k: &str, v: &SV) -> Result<u8, E> {
        match self.str(k, v)? {
            "\\t" | "tab" => Ok(b'\t'),
            "\\n" => Ok(b'\n'),
            "\\r" => Ok(b'\r'),
            s if s.len() == 1 => Ok(s.as_bytes()[0]),
            _ => Err(self.err(format!("'{k}' must be a single ASCII byte (or \\t)"))),
        }
    }
    fn enum_str<T: Copy>(&self, k: &str, v: &SV, map: &[(&str, T)], hint: &str) -> Result<T, E> {
        let s = self.str(k, v)?;
        let low = s.to_ascii_lowercase();
        map.iter()
            .find_map(|&(n, val)| (n == low).then_some(val))
            .ok_or_else(|| self.err(format!("invalid '{k}' value '{s}'{hint}")))
    }
    fn facts(&self, k: &str, v: &SV) -> Result<CliFactsPolicy, E> {
        self.enum_str(
            k,
            v,
            FACTS_MAP,
            " (expected preserve, drop, strict, or warn)",
        )
    }
    fn report_fmt(&self, k: &str, v: &SV) -> Result<ReportFormat, E> {
        let s = self.str(k, v)?;
        ReportFormat::parse(s).ok_or_else(|| {
            self.err(format!(
                "invalid '{k}' value '{s}' (expected lines, json, sarif, github, gitlab, or junit)"
            ))
        })
    }

    /// Resolves a config path relative to `root_dir`, enforcing a strict `root_dir` jail when
    /// `stury.toml` was discovered automatically (`!explicit`) so untrusted repositories cannot
    /// escape via absolute paths, `..`, `$ORIGIN`, or symlinks (even dangling ones).
    fn resolve_path(&self, key: &str, raw: &str) -> Result<String, E> {
        if raw.is_empty() || raw.as_bytes().contains(&0) {
            return Err(self.err(format!("'{key}' must be a non-empty local path")));
        }
        let (p, root) = (Path::new(raw), self.root_dir);
        if !self.explicit {
            if raw.starts_with("$ORIGIN") {
                return Err(self.err(format!(
                    "'{key}' path '{raw}' escapes config root directory"
                )));
            }
            let jail = JailedWorkspace::from_root(root);
            let map_je = |je| {
                self.err(format!(
                    "'{key}' path '{raw}' escapes config root directory: {je}"
                ))
            };
            let cand = jail
                .resolve_lexical(raw, JailPolicy::SCHEMA_REF)
                .map_err(map_je)?;
            jail.check_components_no_escape(&cand, raw, JailPolicy::SCHEMA_REF)
                .map_err(map_je)?;
            let res = canonicalize_best_effort(&cand);
            if !res.starts_with(jail.canon_root()) {
                return Err(self.err(format!(
                    "'{key}' path '{raw}' escapes config root directory"
                )));
            }
            return Ok(clean_slashes(&res.to_string_lossy()));
        }
        let joined = if p.is_absolute() {
            p.to_path_buf()
        } else {
            root.join(p)
        };
        Ok(clean_slashes(
            &canonicalize_best_effort(&joined).to_string_lossy(),
        ))
    }

    fn parse_defaults(&self, v: &SV, out: &mut ConfigDefaults) -> Result<(), E> {
        let fs = self.table("defaults", v)?;
        self.check_keys("[defaults]", fs, DEFAULTS_KEYS)?;
        for (k, dv) in fs {
            if out.dsv.parse_field(*self, "defaults", k, dv)? {
                continue;
            }
            let fq = format!("defaults.{k}");
            match k.as_ref() {
                "query_lang" => {
                    out.query_lang = Some(self.enum_str(
                        &fq,
                        dv,
                        QUERY_LANG_MAP,
                        " (expected jq, sq, sql, jsonpath, xpath, or css)",
                    )?)
                }
                "color" => out.color = Some(self.enum_str(&fq, dv, COLOR_MAP, "")?),
                "lib_dirs" => {
                    for d in self.str_list(&fq, dv)? {
                        out.lib_dirs.push(self.resolve_path(&fq, &d)?);
                    }
                }
                "threads" => out.threads = Some(self.pos_usize(&fq, dv)?),
                "max_depth" => out.max_depth = Some(self.pos_usize(&fq, dv)?),
                "max_memory" => out.max_memory = Some(self.pos_usize(&fq, dv)?),
                "max_nodes" => out.max_nodes = Some(self.pos_usize(&fq, dv)?),
                "max_steps" => {
                    let n = self.i64(&fq, dv)?;
                    if n < 1 {
                        return Err(self.err("defaults.max_steps must be >= 1"));
                    }
                    out.max_steps = Some(n as u64);
                }
                "facts_policy" => out.facts_policy = Some(self.facts(&fq, dv)?),
                "sq_shadowing_keywords" => {
                    out.sq_shadowing = Some(self.enum_str(&fq, dv, SHADOW_MAP, "")?)
                }
                _ => {}
            }
        }
        Ok(())
    }

    fn parse_files(&self, v: &SV, out: &mut ConfigFiles) -> Result<(), E> {
        let fs = self.table("files", v)?;
        self.check_keys("[files]", fs, FILES_KEYS)?;
        for (k, fv) in fs {
            let fq = format!("files.{k}");
            match k.as_ref() {
                "include" => (out.include, out.include_raw) = self.globs_pair(&fq, fv)?,
                "exclude" => (out.exclude, out.exclude_raw) = self.globs_pair(&fq, fv)?,
                "respect_gitignore" => out.respect_gitignore = Some(self.bool(&fq, fv)?),
                "hidden" => out.hidden = Some(self.bool(&fq, fv)?),
                _ => {}
            }
        }
        Ok(())
    }

    fn parse_check(&self, v: &SV, out: &mut ConfigCheck) -> Result<(), E> {
        let fs = self.table("check", v)?;
        self.check_keys("[check]", fs, CHECK_KEYS)?;
        for (k, cv) in fs {
            let fq = format!("check.{k}");
            match k.as_ref() {
                "report" => out.report = Some(self.report_fmt(&fq, cv)?),
                "baseline" => {
                    let raw = self.str(&fq, cv)?;
                    if raw.is_empty() || raw.contains("://") {
                        return Err(self.err("check.baseline must be a non-empty local file path"));
                    }
                    out.baseline = Some(self.resolve_path(&fq, raw)?);
                }
                "max_errors" => out.max_errors = Some(self.pos_usize(&fq, cv)?),
                "skip_bad" => out.skip_bad = Some(self.bool(&fq, cv)?),
                "max_bad_rows" => {
                    let n = self.i64(&fq, cv)?;
                    if n < 0 {
                        return Err(self.err("'check.max_bad_rows' must be >= 0"));
                    }
                    out.max_bad_rows = Some(n as u64);
                }
                "max_bad_ratio" => {
                    let r = match cv {
                        SV::Float64(f) => *f,
                        SV::Int64(n) => *n as f64,
                        SV::UInt64(n) => *n as f64,
                        _ => f64::NAN,
                    };
                    if !r.is_finite() || !(0.0..=1.0).contains(&r) {
                        return Err(self.err("'check.max_bad_ratio' must be in 0.0..=1.0"));
                    }
                    out.max_bad_ratio = Some(r);
                }
                _ => {}
            }
        }
        Ok(())
    }

    fn parse_fmt(&self, v: &SV, out: &mut ConfigFmt) -> Result<(), E> {
        let fs = self.table("fmt", v)?;
        self.check_keys("[fmt]", fs, FMT_KEYS)?;
        for (k, fv) in fs {
            if !out.layout.parse_field(*self, "fmt", k, fv)? && k.as_ref() == "report" {
                out.report = Some(self.report_fmt("fmt.report", fv)?);
            }
        }
        out.layout.validate(*self, "[fmt]")
    }

    fn parse_rules(&self, v: &SV, out: &mut Vec<ConfigRule>) -> Result<(), E> {
        let SV::List(items) = v else {
            return Err(self.err("'rules' must be an array of tables"));
        };
        for (ri, item) in items.iter().enumerate() {
            let (rfs, sc) = (
                self.table(&format!("rules[{ri}]"), item)?,
                format!("[[rules]] #{}", ri + 1),
            );
            self.check_keys(&sc, rfs, RULE_KEYS)?;
            let mut rule = ConfigRule {
                index: ri + 1,
                ..Default::default()
            };
            for (rk, rv) in rfs {
                if rule.layout.parse_field(*self, "rules", rk, rv)?
                    || rule.dsv.parse_field(*self, "rules", rk, rv)?
                {
                    continue;
                }
                let fq = format!("rules.{rk}");
                match rk.as_ref() {
                    "files" => (rule.files, rule.files_raw) = self.globs_pair(&fq, rv)?,
                    "exclude" => (rule.exclude, rule.exclude_raw) = self.globs_pair(&fq, rv)?,
                    "format" => {
                        let rf = self.str(&fq, rv)?;
                        let fid = FormatId::from_name(rf)
                            .ok_or_else(|| self.err(format!("unknown format '{rf}' in {sc}")))?;
                        rule.format = Some((fid, rf.to_owned()));
                    }
                    "schema" => {
                        let rs = self.str(&fq, rv)?;
                        if rs.is_empty() {
                            rule.schema = Some((String::new(), String::new()));
                        } else if rs.contains("://") {
                            return Err(
                                self.err(format!("remote schema URIs are not enabled in {sc}"))
                            );
                        } else {
                            let res = self.resolve_path(&fq, rs)?;
                            if !Path::new(&res).is_file() {
                                return Err(self.err(format!(
                                    "schema file '{rs}' not found (resolved to {res}) in {sc}"
                                )));
                            }
                            rule.schema = Some((res, rs.to_owned()));
                        }
                    }
                    "sheet" => rule.sheet = Some(self.str(&fq, rv)?.to_owned()),
                    "eval_formulas" => rule.eval_formulas = Some(self.bool(&fq, rv)?),
                    "expand_env" => rule.expand_env = Some(self.bool(&fq, rv)?),
                    _ => {}
                }
            }
            if rule.files.is_empty() {
                return Err(self.err(format!("missing required non-empty 'files' array in {sc}")));
            }
            rule.layout.validate(*self, &sc)?;
            out.push(rule);
        }
        Ok(())
    }
}

pub(crate) fn load_config_file(path: &Path, explicit: bool) -> Result<ProjectConfig, E> {
    let (p_disp, abs) = (path.to_string_lossy(), canonicalize_best_effort(path));
    let root_dir = abs
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .map_or_else(|| PathBuf::from("."), Path::to_path_buf);
    let cx = CfgParser {
        path: &p_disp,
        root_dir: &root_dir,
        explicit,
    };
    let meta = fs::metadata(path).map_err(|e| cx.err(format!("Could not open {p_disp}: {e}")))?;
    if !meta.is_file() {
        return Err(cx.err("config must be a regular file"));
    }
    if meta.len() > MAX_CONFIG_BYTES {
        return Err(cx.err("exceeds config size limit (16 MiB)"));
    }
    let raw = fs::read(path).map_err(|e| cx.err(format!("Could not read {p_disp}: {e}")))?;
    let root = parse_toml_tape(&raw)
        .map_err(|e| cx.err(format!("TOML parse error: {e}")))?
        .to_scalar(0);
    let top = cx.table("root", &root)?;
    cx.check_keys("stury.toml", top, TOP_KEYS)?;

    let mut cfg = ProjectConfig {
        explicit,
        version: 1,
        path: abs,
        root_dir: root_dir.clone(),
        defaults: ConfigDefaults::default(),
        files: ConfigFiles::default(),
        check: ConfigCheck::default(),
        fmt: ConfigFmt::default(),
        rules: Vec::new(),
    };
    for (k, v) in top {
        match k.as_ref() {
            "version" => {
                let ver = cx.i64("version", v)?;
                if ver != 1 {
                    return Err(cx.err(format!("unsupported config version {ver} (expected 1)")));
                }
                cfg.version = ver;
            }
            "defaults" => cx.parse_defaults(v, &mut cfg.defaults)?,
            "files" => cx.parse_files(v, &mut cfg.files)?,
            "check" => cx.parse_check(v, &mut cfg.check)?,
            "fmt" => cx.parse_fmt(v, &mut cfg.fmt)?,
            "rules" => cx.parse_rules(v, &mut cfg.rules)?,
            "pipeline" => {
                let _ = cx.table("pipeline", v)?;
            }
            _ => {}
        }
    }
    Ok(cfg)
}

// ============================================================================
// `stury config [show|validate|schema]` subcommand
// ============================================================================

pub(crate) fn run_config(o: &CliOptions, sub: ConfigSubcmd, cfg: Option<&ProjectConfig>) -> Res {
    match sub {
        ConfigSubcmd::Schema => write_config_out(o, CONFIG_SCHEMA_JSON),
        ConfigSubcmd::Validate => {
            let c = cfg.ok_or_else(|| E::usage("stury: config error: no stury.toml found"))?;
            if let Some(ref bl) = c.check.baseline {
                let _ = load_baseline(bl, false, o.max_memory)?;
            }
            for r in &c.rules {
                if let Some((ref sp, _)) = r.schema
                    && !sp.is_empty()
                {
                    super::schema::validate_schema_file(sp, o)?;
                }
            }
            Ok(RunExit::Code(EXIT_OK))
        }
        ConfigSubcmd::Show if o.check => run_config(o, ConfigSubcmd::Validate, cfg),
        ConfigSubcmd::Show => {
            let text = if matches!(o.to, Some(OutputFormat::Format(FormatId::Json))) {
                format_config_json(cfg)
            } else {
                format_config_text(cfg)
            };
            write_config_out(o, &text)
        }
    }
}

fn write_config_out(o: &CliOptions, text: &str) -> Res {
    let mut out = OutWriter::for_options(o)?;
    out.write_all(text.as_bytes())
        .and_then(|()| out.flush_final())
        .map_or_else(
            |e| map_write_err(stury::model::write::WriteError::Io(e)),
            |()| Ok(RunExit::Code(EXIT_OK)),
        )
}

fn format_config_text(cfg: Option<&ProjectConfig>) -> String {
    let Some(c) = cfg else {
        return "config: none\n".to_owned();
    };
    let (f, ck, fm) = (&c.files, &c.check, &c.fmt.layout);
    let mut s = format!(
        "config: {}\nroot: {}\nversion: {}\nfiles.respect_gitignore: {}\n",
        clean_slashes(&c.path.to_string_lossy()),
        clean_slashes(&c.root_dir.to_string_lossy()),
        c.version,
        f.respect_gitignore.unwrap_or(true),
    );
    if let Some(ql) = c.defaults.query_lang {
        let _ = writeln!(s, "defaults.query_lang: {}", ql.name());
    }
    if !f.include_raw.is_empty() {
        let _ = writeln!(s, "files.include: {}", f.include_raw.join(", "));
    }
    if !f.exclude_raw.is_empty() {
        let _ = writeln!(s, "files.exclude: {}", f.exclude_raw.join(", "));
    }
    if let Some(r) = ck.report {
        let _ = writeln!(s, "check.report: {}", r.name());
    }
    if let Some(ref b) = ck.baseline {
        let _ = writeln!(s, "check.baseline: {b}");
    }
    if let Some(n) = fm.indent {
        let _ = writeln!(s, "fmt.indent: {n}");
    }
    if let Some(sk) = fm.sort_keys {
        let _ = writeln!(s, "fmt.sort_keys: {sk}");
    }
    let _ = writeln!(s, "rules: {}", c.rules.len());
    for r in &c.rules {
        let _ = write!(s, "  rule #{}: files=[{}]", r.index, r.files_raw.join(", "));
        if !r.exclude_raw.is_empty() {
            let _ = write!(s, " exclude=[{}]", r.exclude_raw.join(", "));
        }
        if let Some((_, ref fnm)) = r.format {
            let _ = write!(s, " format={fnm}");
        }
        if let Some((ref sp, ref raw)) = r.schema {
            let disp = if sp.is_empty() {
                "<cleared>"
            } else {
                raw.as_str()
            };
            let _ = write!(s, " schema={disp}");
        }
        if let Some(n) = r.layout.indent {
            let _ = write!(s, " indent={n}");
        }
        s.push('\n');
    }
    s
}

fn sv_list(xs: &[String]) -> SV {
    SV::List(xs.iter().cloned().map(SV::Utf8).collect())
}

fn format_config_json(cfg: Option<&ProjectConfig>) -> String {
    let doc = match cfg {
        None => s_obj(vec![
            sb("loaded", false),
            sf("path", SV::Null),
            sf("root", SV::Null),
        ]),
        Some(c) => {
            let f = &c.files;
            let rules = c
                .rules
                .iter()
                .map(|r| {
                    let mut fs = vec![sf("files", sv_list(&r.files_raw))];
                    if let Some((_, ref fnm)) = r.format {
                        fs.push(ss("format", fnm));
                    }
                    if let Some((ref sp, _)) = r.schema {
                        fs.push(ss("schema", sp));
                    }
                    s_obj(fs)
                })
                .collect();
            let files = s_obj(vec![
                sb("respect_gitignore", f.respect_gitignore.unwrap_or(true)),
                sf("include", sv_list(&f.include_raw)),
                sf("exclude", sv_list(&f.exclude_raw)),
            ]);
            let mut top = vec![
                sb("loaded", true),
                ss("path", clean_slashes(&c.path.to_string_lossy())),
                ss("root", clean_slashes(&c.root_dir.to_string_lossy())),
                su("version", c.version as u64),
                sb("explicit", c.explicit),
            ];
            if let Some(ql) = c.defaults.query_lang {
                top.push(ss("query_lang", ql.name()));
            }
            top.push(sf("files", files));
            top.push(sf("rules", SV::List(rules)));
            s_obj(top)
        }
    };
    pretty_json_scalar(&doc)
}

const CONFIG_SCHEMA_JSON: &str = concat!(
    r#"{"$schema":"https://json-schema.org/draft/2020-12/schema","title":"stury.toml","type":"object","additionalProperties":false,"properties":{"#,
    r#""version":{"type":"integer","const":1},"#,
    r#""defaults":{"type":"object","additionalProperties":false,"properties":{"query_lang":{"enum":["jq","sq","sql","jsonpath","xpath","css"]},"color":{"enum":["auto","always","never"]},"lib_dirs":{"type":"array","items":{"type":"string"}},"threads":{"type":"integer","minimum":1},"max_depth":{"type":"integer","minimum":1},"max_memory":{"type":"integer","minimum":1},"max_steps":{"type":"integer","minimum":1},"max_nodes":{"type":"integer","minimum":1},"delimiter":{"type":"string"},"comment":{"type":"string"},"quote":{"type":"string"},"no_header":{"type":"boolean"},"ragged":{"type":"boolean"},"all_strings":{"type":"boolean"},"facts_policy":{"enum":["preserve","drop","strict","warn"]},"sq_shadowing_keywords":{"enum":["warn","disabled","enforce","strict-enforce"]}}},"#,
    r#""files":{"type":"object","additionalProperties":false,"properties":{"include":{"type":"array","items":{"type":"string"}},"exclude":{"type":"array","items":{"type":"string"}},"respect_gitignore":{"type":"boolean"},"hidden":{"type":"boolean"}}},"#,
    r#""check":{"type":"object","additionalProperties":false,"properties":{"report":{"enum":["lines","json","sarif","github","gitlab","junit"]},"baseline":{"type":"string"},"max_errors":{"type":"integer","minimum":1},"skip_bad":{"type":"boolean"},"max_bad_rows":{"type":"integer","minimum":0},"max_bad_ratio":{"type":"number","minimum":0.0,"maximum":1.0}}},"#,
    r#""fmt":{"type":"object","additionalProperties":false,"properties":{"indent":{"type":"integer","minimum":0,"maximum":7},"tab":{"type":"boolean"},"compact":{"type":"boolean"},"sort_keys":{"type":"boolean"},"ascii":{"type":"boolean"},"facts_policy":{"enum":["preserve","drop","strict","warn"]},"report":{"enum":["lines","json","sarif","github","gitlab","junit"]}}},"#,
    r#""rules":{"type":"array","items":{"type":"object","required":["files"],"additionalProperties":false,"properties":{"files":{"type":"array","minItems":1,"items":{"type":"string"}},"exclude":{"type":"array","items":{"type":"string"}},"format":{"type":"string"},"schema":{"type":"string"},"indent":{"type":"integer","minimum":0,"maximum":7},"tab":{"type":"boolean"},"compact":{"type":"boolean"},"sort_keys":{"type":"boolean"},"ascii":{"type":"boolean"},"facts_policy":{"enum":["preserve","drop","strict","warn"]},"delimiter":{"type":"string"},"comment":{"type":"string"},"quote":{"type":"string"},"no_header":{"type":"boolean"},"ragged":{"type":"boolean"},"all_strings":{"type":"boolean"},"sheet":{"type":"string"},"eval_formulas":{"type":"boolean"},"expand_env":{"type":"boolean"}}}},"#,
    r#""pipeline":{"type":"object"}"#,
    "}}\n"
);

#[cfg(test)]
mod tests {
    use super::*;
    use stury::host::os_seed;

    #[test]
    fn auto_discovered_config_uses_jail_and_schema_allows_pipeline() {
        let dir = std::env::temp_dir().join(format!("stury-cfg-jail-{:016x}", os_seed()));
        std::fs::create_dir_all(&dir).unwrap();
        let cfg_path = dir.join("stury.toml");
        let cfg_path_s = cfg_path.to_string_lossy();
        let p = CfgParser {
            path: &cfg_path_s,
            root_dir: &dir,
            explicit: false,
        };
        assert!(p.resolve_path("check.baseline", "baseline.json").is_ok());
        assert!(p.resolve_path("check.baseline", "../escape.json").is_err());
        assert!(p.resolve_path("defaults.lib_dirs", "$ORIGIN/lib").is_err());
        assert!(p.resolve_path("rules[0].schema", ".ssh/id_rsa").is_err());
        assert!(p.resolve_path("rules[0].schema", ".git/config").is_err());

        // CONFIG_SCHEMA_JSON must include `"pipeline":{"type":"object"}`.
        assert!(CONFIG_SCHEMA_JSON.contains(r#""pipeline":{"type":"object"}"#));

        let _ = std::fs::remove_dir_all(&dir);
    }
}
