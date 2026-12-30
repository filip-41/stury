//! Declarative pipeline specification (`PipelineSpec`) and pure TOML / YAML / JSON / `stury.toml`
//! parsers (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt::Write as _;

use crate::model::columnar::ScalarValue;
use crate::model::format::FormatId;

use super::PipelineError;

/// Query language supported by a `query` pipeline stage.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum PipelineLang {
    /// Stateless SQL over columnar batches (`input` / `_`).
    #[default]
    Sql,
    /// Stury Query (`sq`) relational / VM pipeline.
    Sq,
    /// jq 1.8.2 filter evaluated in-process over columnar rows.
    Jq,
}

impl PipelineLang {
    /// Canonical lowercase name of this query language.
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Sql => "sql",
            Self::Sq => "sq",
            Self::Jq => "jq",
        }
    }

    /// Parses `"sql"`, `"sq"`, or `"jq"` (case-insensitive).
    pub fn parse(raw: &str) -> Result<Self, PipelineError> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "sql" => Ok(Self::Sql),
            "sq" => Ok(Self::Sq),
            "jq" => Ok(Self::Jq),
            other => Err(PipelineError::Spec(format!(
                "unsupported pipeline query language '{other}' (expected sql, sq, or jq)"
            ))),
        }
    }
}

/// Error policy for a `check` schema validation stage.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum CheckOnError {
    /// Abort the pipeline immediately when any row fails validation.
    #[default]
    Fail,
    /// Route invalid rows to the quarantine sink while valid rows continue downstream.
    Quarantine,
}

impl CheckOnError {
    /// Canonical lowercase name of this policy.
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Fail => "fail",
            Self::Quarantine => "quarantine",
        }
    }

    /// Parses `"fail"` or `"quarantine"` (case-insensitive).
    pub fn parse(raw: &str) -> Result<Self, PipelineError> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "fail" | "error" | "abort" => Ok(Self::Fail),
            "quarantine" | "skip" => Ok(Self::Quarantine),
            other => Err(PipelineError::Spec(format!(
                "invalid check on_error policy '{other}' (expected fail or quarantine)"
            ))),
        }
    }
}

/// Declarative input source specification.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SourceSpec {
    /// Input file path or glob pattern (empty when driven purely in-memory).
    pub path: String,
    /// Optional explicit input format override (`None` = auto-detect from extension/bytes).
    pub format: Option<FormatId>,
    /// Optional SQLite table name or spreadsheet sheet selector.
    pub table: Option<String>,
    /// Optional spreadsheet sheet selector (alias for `table`).
    pub sheet: Option<String>,
    /// Optional Markdown tabular view (`"sections"`, `"tables"`, `"code"`, `"links"`).
    pub md_view: Option<String>,
}

impl SourceSpec {
    /// Returns the effective table / sheet selector (`table` takes precedence over `sheet`).
    #[inline]
    #[must_use]
    pub fn effective_table(&self) -> Option<&str> {
        self.table.as_deref().or(self.sheet.as_deref())
    }
}

/// Extra `--with` table binding for a `query` stage.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WithTableSpec {
    /// Input file path or glob pattern.
    pub path: String,
    /// Optional explicit format override.
    pub format: Option<FormatId>,
    /// Optional table or sheet selector.
    pub table: Option<String>,
}

/// Declarative `query` stage specification (`sql` | `sq` | `jq`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueryStageSpec {
    /// Query language (`sql`, `sq`, or `jq`).
    pub lang: PipelineLang,
    /// Query expression / SQL statement.
    pub expr: String,
    /// Optional extra named tables (`alias -> source`) bound for joins.
    pub with_tables: BTreeMap<String, WithTableSpec>,
}

/// Single anonymization rule entry inside an `anonymize` stage.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AnonRuleSpec {
    /// Column name or dotted/pointer path pattern.
    pub path: String,
    /// Class specification (e.g. `"email"`, `"redact"`, `"drop"`, `"numeric-bucket:10"`, `"date-shift:30"`).
    pub class: String,
    /// Scope HMAC tag to this field path.
    pub per_field: bool,
}

/// Declarative `anonymize` stage specification.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AnonymizeStageSpec {
    /// Deterministic non-secret test seed (used when `key` / `key_env` are absent).
    pub seed: Option<u64>,
    /// Inline key specification (`hex:<digits>` or raw UTF-8).
    pub key: Option<String>,
    /// Environment variable name holding the secret key (resolved by CLI/host).
    pub key_env: Option<String>,
    /// Optional path to a TOML rules file (`[[rule]]`).
    pub rules_file: Option<String>,
    /// Inline anonymization rules evaluated in order (first match wins).
    pub rules: Vec<AnonRuleSpec>,
    /// Default all rules to per-field HMAC scoping.
    pub per_field: bool,
    /// Optional salt tag mixed into the HMAC scope.
    pub salt_tag: Option<String>,
    /// Optional entity column name used to scope per-entity date shifts.
    pub per_entity_shift: Option<String>,
    /// Optional IPv4 CIDR prefix length preserved.
    pub preserve_ipv4_prefix: Option<u8>,
    /// Map IPv4 values across the full IPv4 address space.
    pub full_ip_space: bool,
    /// Hash all non-country-code phone digits.
    pub phone_full_hash: bool,
}

/// Declarative `check` (schema validation) stage specification.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CheckStageSpec {
    /// Path to schema file (JSON Schema, SQL DDL, XSD, `.sty`) resolved by host/CLI.
    pub schema: Option<String>,
    /// Inline schema text (JSON Schema or SQL DDL) for self-contained specs.
    pub schema_inline: Option<String>,
    /// Optional schema dialect hint (e.g. `"json-draft-2020-12"`, `"sql-ddl"`).
    pub dialect: Option<String>,
    /// Behavior when validation fails (`Fail` or `Quarantine`).
    pub on_error: CheckOnError,
    /// Optional output path for quarantined bad rows when `on_error == Quarantine`.
    pub quarantine: Option<String>,
    /// Optional explicit output format for quarantined rows (`None` = infer or NDJSON).
    pub quarantine_format: Option<FormatId>,
}

/// One ordered transformation/validation stage in a [`PipelineSpec`].
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum StageSpec {
    /// In-process `sql` / `sq` / `jq` query stage over `VectorBatch`es.
    Query(QueryStageSpec),
    /// In-process `VectorBatch` column pseudonymization / redaction / masking stage.
    Anonymize(AnonymizeStageSpec),
    /// In-process `SchemaDoc` batch validation stage with fail or quarantine routing.
    Check(CheckStageSpec),
}

impl StageSpec {
    /// Short lowercase stage kind label.
    #[inline]
    #[must_use]
    pub const fn kind_name(&self) -> &'static str {
        match self {
            Self::Query(_) => "query",
            Self::Anonymize(_) => "anonymize",
            Self::Check(_) => "check",
        }
    }
}

/// Declarative output sink specification (`[sink]` or `[write]`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SinkSpec {
    /// Output file path (or output directory when `partition_by` is non-empty).
    pub path: String,
    /// Optional explicit output format (`None` = inferred from `path` extension).
    pub format: Option<FormatId>,
    /// Optional target table/sheet name (e.g. SQLite table name or XLSX/ODS sheet).
    pub table: Option<String>,
    /// Optional Hive partition columns (`partition_by = ["col1", "col2"]`).
    pub partition_by: Vec<String>,
}

/// Complete declarative zero-serialization pipeline specification.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct PipelineSpec {
    /// Optional pipeline name (for diagnostics and `[pipeline.<name>]` lookup).
    pub name: Option<String>,
    /// Optional shared [`crate::engine::BudgetPool`] memory ceiling in bytes.
    pub max_memory: Option<usize>,
    /// Input source specification.
    pub source: SourceSpec,
    /// Ordered list of in-process stages.
    pub stages: Vec<StageSpec>,
    /// Output sink specification.
    pub sink: SinkSpec,
}

impl PipelineSpec {
    /// Formats a clean human-readable execution plan for `--explain` and `--dry-run`.
    #[must_use]
    pub fn format_explain(&self) -> String {
        let mut out = String::new();
        let name = self.name.as_deref().unwrap_or("<unnamed>");
        let _ = writeln!(out, "== Pipeline Plan: {name} ==");
        if let Some(mem) = self.max_memory {
            let _ = writeln!(out, "budget: {mem} bytes");
        }
        let src_fmt = self.source.format.map_or("auto", FormatId::name);
        let _ = write!(
            out,
            "source: path={} format={src_fmt}",
            if self.source.path.is_empty() {
                "<in-memory>"
            } else {
                self.source.path.as_str()
            }
        );
        if let Some(tbl) = self.source.effective_table() {
            let _ = write!(out, " table={tbl}");
        }
        if let Some(ref mv) = self.source.md_view {
            let _ = write!(out, " md_view={mv}");
        }
        out.push('\n');
        for (idx, st) in self.stages.iter().enumerate() {
            match st {
                StageSpec::Query(q) => {
                    let _ = write!(
                        out,
                        "stage[{idx}]: query lang={} expr={:?}",
                        q.lang.as_str(),
                        q.expr
                    );
                    if !q.with_tables.is_empty() {
                        let keys: Vec<&str> = q.with_tables.keys().map(String::as_str).collect();
                        let _ = write!(out, " with=[{}]", keys.join(", "));
                    }
                    out.push('\n');
                }
                StageSpec::Anonymize(a) => {
                    let _ = write!(out, "stage[{idx}]: anonymize rules={}", a.rules.len());
                    if a.rules_file.is_some() {
                        out.push_str(" +rules_file");
                    }
                    if a.seed.is_some() {
                        out.push_str(" mode=seeded-test");
                    } else if a.key.is_some() || a.key_env.is_some() {
                        out.push_str(" mode=pseudonymize");
                    }
                    out.push('\n');
                }
                StageSpec::Check(c) => {
                    let schema_lbl = c
                        .schema
                        .as_deref()
                        .or(c.schema_inline.as_deref().map(|_| "<inline>"))
                        .unwrap_or("<none>");
                    let _ = write!(
                        out,
                        "stage[{idx}]: check schema={schema_lbl} on_error={}",
                        c.on_error.as_str()
                    );
                    if let Some(ref q) = c.quarantine {
                        let _ = write!(out, " quarantine={q}");
                    }
                    out.push('\n');
                }
            }
        }
        let sink_fmt = self.sink.format.map_or("auto", FormatId::name);
        let _ = write!(
            out,
            "sink: path={} format={sink_fmt}",
            if self.sink.path.is_empty() {
                "<stdout>"
            } else {
                self.sink.path.as_str()
            }
        );
        if let Some(ref tbl) = self.sink.table {
            let _ = write!(out, " table={tbl}");
        }
        if !self.sink.partition_by.is_empty() {
            let _ = write!(out, " partition_by=[{}]", self.sink.partition_by.join(", "));
        }
        out.push('\n');
        out
    }
}

/// Parses a human-readable byte size string (e.g. `"64M"`, `"1GiB"`, `"4096"`) or integer.
fn parse_byte_size(v: &ScalarValue, field: &str) -> Result<usize, PipelineError> {
    match v {
        ScalarValue::Int64(n) if *n > 0 => usize::try_from(*n)
            .map_err(|_| PipelineError::Spec(format!("'{field}' overflows usize"))),
        ScalarValue::UInt64(n) if *n > 0 => usize::try_from(*n)
            .map_err(|_| PipelineError::Spec(format!("'{field}' overflows usize"))),
        ScalarValue::Utf8(s) => {
            let trimmed = s.trim();
            let split = trimmed
                .find(|c: char| !c.is_ascii_digit())
                .unwrap_or(trimmed.len());
            let (num_s, unit_s) = trimmed.split_at(split);
            let num: u64 = num_s.parse().map_err(|_| {
                PipelineError::Spec(format!("invalid byte size '{s}' for '{field}'"))
            })?;
            let mult: u64 = match unit_s.trim().to_ascii_lowercase().as_str() {
                "" | "b" => 1,
                "k" | "kb" | "kib" => 1024,
                "m" | "mb" | "mib" => 1024 * 1024,
                "g" | "gb" | "gib" => 1024 * 1024 * 1024,
                other => {
                    return Err(PipelineError::Spec(format!(
                        "unknown size unit '{other}' in '{field}'"
                    )));
                }
            };
            let total = num
                .checked_mul(mult)
                .ok_or_else(|| PipelineError::Spec(format!("'{field}' size overflow")))?;
            if total == 0 {
                return Err(PipelineError::Spec(format!("'{field}' must be > 0")));
            }
            usize::try_from(total)
                .map_err(|_| PipelineError::Spec(format!("'{field}' overflows usize")))
        }
        _ => Err(PipelineError::Spec(format!(
            "'{field}' must be a positive integer or size string (e.g. '64M')"
        ))),
    }
}

fn expect_table<'a>(
    v: &'a ScalarValue,
    ctx: &str,
) -> Result<&'a [(Box<str>, ScalarValue)], PipelineError> {
    match v {
        ScalarValue::Struct(fields) => Ok(fields.as_slice()),
        _ => Err(PipelineError::Spec(format!(
            "'{ctx}' must be a table/object"
        ))),
    }
}

fn expect_str<'a>(v: &'a ScalarValue, ctx: &str) -> Result<&'a str, PipelineError> {
    match v {
        ScalarValue::Utf8(s) => Ok(s.as_str()),
        _ => Err(PipelineError::Spec(format!("'{ctx}' must be a string"))),
    }
}

fn expect_bool(v: &ScalarValue, ctx: &str) -> Result<bool, PipelineError> {
    match v {
        ScalarValue::Bool(b) => Ok(*b),
        _ => Err(PipelineError::Spec(format!("'{ctx}' must be a boolean"))),
    }
}

fn expect_u64(v: &ScalarValue, ctx: &str) -> Result<u64, PipelineError> {
    match v {
        ScalarValue::Int64(n) if *n >= 0 => Ok(*n as u64),
        ScalarValue::UInt64(n) => Ok(*n),
        _ => Err(PipelineError::Spec(format!(
            "'{ctx}' must be a non-negative integer"
        ))),
    }
}

fn parse_format_opt(v: &ScalarValue, ctx: &str) -> Result<FormatId, PipelineError> {
    let s = expect_str(v, ctx)?;
    FormatId::from_name(s)
        .ok_or_else(|| PipelineError::Spec(format!("unknown format '{s}' in '{ctx}'")))
}

fn parse_source(v: &ScalarValue) -> Result<SourceSpec, PipelineError> {
    if let ScalarValue::Utf8(path) = v {
        return Ok(SourceSpec {
            path: path.clone(),
            ..SourceSpec::default()
        });
    }
    let fields = expect_table(v, "source")?;
    let mut out = SourceSpec::default();
    for (k, fv) in fields {
        match k.as_ref() {
            "path" | "file" | "glob" | "input" => {
                out.path = String::from(expect_str(fv, "source.path")?);
            }
            "format" | "from" => out.format = Some(parse_format_opt(fv, "source.format")?),
            "table" => out.table = Some(String::from(expect_str(fv, "source.table")?)),
            "sheet" => out.sheet = Some(String::from(expect_str(fv, "source.sheet")?)),
            "md_view" => out.md_view = Some(String::from(expect_str(fv, "source.md_view")?)),
            other => {
                return Err(PipelineError::Spec(format!(
                    "unknown key '{other}' in [source]"
                )));
            }
        }
    }
    Ok(out)
}

fn parse_sink(v: &ScalarValue) -> Result<SinkSpec, PipelineError> {
    if let ScalarValue::Utf8(path) = v {
        return Ok(SinkSpec {
            path: path.clone(),
            ..SinkSpec::default()
        });
    }
    let fields = expect_table(v, "sink")?;
    let mut out = SinkSpec::default();
    for (k, fv) in fields {
        match k.as_ref() {
            "path" | "file" | "output" => out.path = String::from(expect_str(fv, "sink.path")?),
            "format" | "to" => out.format = Some(parse_format_opt(fv, "sink.format")?),
            "table" | "sheet" => out.table = Some(String::from(expect_str(fv, "sink.table")?)),
            "partition_by" => {
                let ScalarValue::List(items) = fv else {
                    return Err(PipelineError::Spec(String::from(
                        "'sink.partition_by' must be an array of column names",
                    )));
                };
                for item in items {
                    out.partition_by
                        .push(String::from(expect_str(item, "sink.partition_by[]")?));
                }
            }
            other => {
                return Err(PipelineError::Spec(format!(
                    "unknown key '{other}' in [sink]"
                )));
            }
        }
    }
    Ok(out)
}

fn parse_with_tables(v: &ScalarValue) -> Result<BTreeMap<String, WithTableSpec>, PipelineError> {
    let fields = expect_table(v, "stage.with")?;
    let mut out = BTreeMap::new();
    for (alias, tv) in fields {
        let spec = match tv {
            ScalarValue::Utf8(path) => WithTableSpec {
                path: path.clone(),
                format: None,
                table: None,
            },
            ScalarValue::Struct(sub) => {
                let mut path = String::new();
                let mut format = None;
                let mut table = None;
                for (sk, sv) in sub {
                    match sk.as_ref() {
                        "path" | "file" => {
                            path = String::from(expect_str(sv, "stage.with.path")?);
                        }
                        "format" | "from" => {
                            format = Some(parse_format_opt(sv, "stage.with.format")?);
                        }
                        "table" | "sheet" => {
                            table = Some(String::from(expect_str(sv, "stage.with.table")?));
                        }
                        other => {
                            return Err(PipelineError::Spec(format!(
                                "unknown key '{other}' in stage.with.{alias}"
                            )));
                        }
                    }
                }
                if path.is_empty() {
                    return Err(PipelineError::Spec(format!(
                        "stage.with.{alias} missing 'path'"
                    )));
                }
                WithTableSpec {
                    path,
                    format,
                    table,
                }
            }
            _ => {
                return Err(PipelineError::Spec(format!(
                    "stage.with.{alias} must be a path string or table"
                )));
            }
        };
        out.insert(String::from(alias.as_ref()), spec);
    }
    Ok(out)
}

fn parse_anon_rule(v: &ScalarValue) -> Result<AnonRuleSpec, PipelineError> {
    if let ScalarValue::Utf8(shorthand) = v {
        let (p, c) = shorthand.split_once('=').ok_or_else(|| {
            PipelineError::Spec(format!(
                "anonymize rule shorthand must be 'PATH=CLASS', got '{shorthand}'"
            ))
        })?;
        return Ok(AnonRuleSpec {
            path: String::from(p.trim()),
            class: String::from(c.trim()),
            per_field: false,
        });
    }
    let fields = expect_table(v, "anonymize.rules[]")?;
    let mut path = None;
    let mut class = None;
    let mut per_field = false;
    for (k, fv) in fields {
        match k.as_ref() {
            "path" | "field" | "column" => {
                path = Some(String::from(expect_str(fv, "anonymize.rules[].path")?));
            }
            "class" | "action" => {
                class = Some(String::from(expect_str(fv, "anonymize.rules[].class")?));
            }
            "per_field" => per_field = expect_bool(fv, "anonymize.rules[].per_field")?,
            other => {
                return Err(PipelineError::Spec(format!(
                    "unknown key '{other}' in anonymize rule"
                )));
            }
        }
    }
    let path = path.ok_or_else(|| {
        PipelineError::Spec(String::from("anonymize rule missing 'path'/'column'"))
    })?;
    let class = class
        .ok_or_else(|| PipelineError::Spec(format!("anonymize rule '{path}' missing 'class'")))?;
    Ok(AnonRuleSpec {
        path,
        class,
        per_field,
    })
}

fn parse_stage(v: &ScalarValue, idx: usize) -> Result<StageSpec, PipelineError> {
    let fields = expect_table(v, &format!("stages[{idx}]"))?;
    let mut explicit_kind: Option<&str> = None;
    let mut has_expr = false;
    let mut has_schema = false;
    let mut has_anon = false;
    for (k, fv) in fields {
        match k.as_ref() {
            "kind" | "type" | "op" => {
                explicit_kind = Some(expect_str(fv, &format!("stages[{idx}].kind"))?);
            }
            "expr" | "sql" | "sq" | "jq" => has_expr = true,
            "schema" | "schema_inline" => has_schema = true,
            "rules" | "rules_file" | "seed" | "key" | "key_env" => has_anon = true,
            _ => {}
        }
    }
    let kind = match explicit_kind {
        Some(k) => k.trim().to_ascii_lowercase(),
        None if has_expr => String::from("query"),
        None if has_schema => String::from("check"),
        None if has_anon => String::from("anonymize"),
        None => {
            return Err(PipelineError::Spec(format!(
                "stages[{idx}] missing 'kind' (expected query, anonymize, or check)"
            )));
        }
    };

    match kind.as_str() {
        "query" | "sql" | "sq" | "jq" => {
            let mut lang = match kind.as_str() {
                "sq" => PipelineLang::Sq,
                "jq" => PipelineLang::Jq,
                _ => PipelineLang::Sql,
            };
            let mut expr: Option<String> = None;
            let mut with_tables = BTreeMap::new();
            for (k, fv) in fields {
                match k.as_ref() {
                    "kind" | "type" | "op" => {}
                    "lang" => lang = PipelineLang::parse(expect_str(fv, "query.lang")?)?,
                    "expr" => expr = Some(String::from(expect_str(fv, "query.expr")?)),
                    "sql" => {
                        lang = PipelineLang::Sql;
                        expr = Some(String::from(expect_str(fv, "query.sql")?));
                    }
                    "sq" => {
                        lang = PipelineLang::Sq;
                        expr = Some(String::from(expect_str(fv, "query.sq")?));
                    }
                    "jq" => {
                        lang = PipelineLang::Jq;
                        expr = Some(String::from(expect_str(fv, "query.jq")?));
                    }
                    "with" => with_tables = parse_with_tables(fv)?,
                    other => {
                        return Err(PipelineError::Spec(format!(
                            "unknown key '{other}' in query stage #{idx}"
                        )));
                    }
                }
            }
            let expr = expr.filter(|s| !s.trim().is_empty()).ok_or_else(|| {
                PipelineError::Spec(format!("query stage #{idx} missing non-empty 'expr'"))
            })?;
            Ok(StageSpec::Query(QueryStageSpec {
                lang,
                expr,
                with_tables,
            }))
        }
        "anonymize" | "anon" => {
            let mut spec = AnonymizeStageSpec::default();
            for (k, fv) in fields {
                match k.as_ref() {
                    "kind" | "type" | "op" => {}
                    "seed" => spec.seed = Some(expect_u64(fv, "anonymize.seed")?),
                    "key" => spec.key = Some(String::from(expect_str(fv, "anonymize.key")?)),
                    "key_env" => {
                        spec.key_env = Some(String::from(expect_str(fv, "anonymize.key_env")?));
                    }
                    "rules_file" => {
                        spec.rules_file =
                            Some(String::from(expect_str(fv, "anonymize.rules_file")?));
                    }
                    "rules" => {
                        let ScalarValue::List(items) = fv else {
                            return Err(PipelineError::Spec(String::from(
                                "'anonymize.rules' must be an array",
                            )));
                        };
                        for item in items {
                            spec.rules.push(parse_anon_rule(item)?);
                        }
                    }
                    "per_field" => spec.per_field = expect_bool(fv, "anonymize.per_field")?,
                    "salt_tag" => {
                        spec.salt_tag = Some(String::from(expect_str(fv, "anonymize.salt_tag")?));
                    }
                    "per_entity_shift" => {
                        spec.per_entity_shift =
                            Some(String::from(expect_str(fv, "anonymize.per_entity_shift")?));
                    }
                    "preserve_ipv4_prefix" => {
                        let p = expect_u64(fv, "anonymize.preserve_ipv4_prefix")?;
                        if p > 32 {
                            return Err(PipelineError::Spec(String::from(
                                "anonymize.preserve_ipv4_prefix must be in 0..=32",
                            )));
                        }
                        spec.preserve_ipv4_prefix = Some(p as u8);
                    }
                    "full_ip_space" => {
                        spec.full_ip_space = expect_bool(fv, "anonymize.full_ip_space")?;
                    }
                    "phone_full_hash" => {
                        spec.phone_full_hash = expect_bool(fv, "anonymize.phone_full_hash")?;
                    }
                    other => {
                        return Err(PipelineError::Spec(format!(
                            "unknown key '{other}' in anonymize stage #{idx}"
                        )));
                    }
                }
            }
            Ok(StageSpec::Anonymize(spec))
        }
        "check" | "validate" => {
            let mut spec = CheckStageSpec::default();
            for (k, fv) in fields {
                match k.as_ref() {
                    "kind" | "type" | "op" => {}
                    "schema" => spec.schema = Some(String::from(expect_str(fv, "check.schema")?)),
                    "schema_inline" => {
                        spec.schema_inline =
                            Some(String::from(expect_str(fv, "check.schema_inline")?));
                    }
                    "dialect" => {
                        spec.dialect = Some(String::from(expect_str(fv, "check.dialect")?));
                    }
                    "on_error" => {
                        spec.on_error = CheckOnError::parse(expect_str(fv, "check.on_error")?)?;
                    }
                    "quarantine" => {
                        spec.quarantine = Some(String::from(expect_str(fv, "check.quarantine")?));
                    }
                    "quarantine_format" => {
                        spec.quarantine_format =
                            Some(parse_format_opt(fv, "check.quarantine_format")?);
                    }
                    other => {
                        return Err(PipelineError::Spec(format!(
                            "unknown key '{other}' in check stage #{idx}"
                        )));
                    }
                }
            }
            if spec.schema.is_none() && spec.schema_inline.is_none() {
                return Err(PipelineError::Spec(format!(
                    "check stage #{idx} requires 'schema' or 'schema_inline'"
                )));
            }
            Ok(StageSpec::Check(spec))
        }
        other => Err(PipelineError::Spec(format!(
            "unknown stage kind '{other}' in stages[{idx}] (expected query, anonymize, or check)"
        ))),
    }
}

/// Parses a [`PipelineSpec`] from a decoded [`ScalarValue`] object/table.
pub fn parse_pipeline_scalar(
    val: &ScalarValue,
    default_name: Option<&str>,
) -> Result<PipelineSpec, PipelineError> {
    let fields = expect_table(val, "pipeline")?;
    let mut spec = PipelineSpec {
        name: default_name.map(String::from),
        ..PipelineSpec::default()
    };
    let mut has_sink = false;
    for (k, fv) in fields {
        match k.as_ref() {
            "name" => spec.name = Some(String::from(expect_str(fv, "name")?)),
            "max_memory" | "budget" => {
                spec.max_memory = Some(parse_byte_size(fv, k.as_ref())?);
            }
            "source" | "read" => spec.source = parse_source(fv)?,
            "stages" | "stage" => {
                let ScalarValue::List(items) = fv else {
                    return Err(PipelineError::Spec(String::from(
                        "'stages' must be an array of stage tables",
                    )));
                };
                for (i, item) in items.iter().enumerate() {
                    spec.stages.push(parse_stage(item, i)?);
                }
            }
            "sink" | "write" => {
                if has_sink {
                    return Err(PipelineError::Spec(String::from(
                        "pipeline cannot specify both 'sink' and 'write'",
                    )));
                }
                spec.sink = parse_sink(fv)?;
                has_sink = true;
            }
            other => {
                return Err(PipelineError::Spec(format!(
                    "unknown top-level key '{other}' in pipeline spec"
                )));
            }
        }
    }
    Ok(spec)
}

/// Parses a standalone TOML, YAML, or JSON pipeline specification document.
pub fn parse_pipeline_spec(
    bytes: &[u8],
    format: Option<FormatId>,
) -> Result<PipelineSpec, PipelineError> {
    let fmt = format.unwrap_or_else(|| {
        let trimmed = bytes
            .iter()
            .copied()
            .find(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'));
        if trimmed == Some(b'{') {
            FormatId::Json
        } else {
            FormatId::Toml
        }
    });
    let scalar = parse_config_doc_scalar(bytes, fmt)?;
    parse_pipeline_scalar(&scalar, None)
}

/// Extracts a named `[pipeline.<name>]` section from a `stury.toml` configuration file.
pub fn parse_pipeline_from_config(
    toml_bytes: &[u8],
    name: &str,
) -> Result<PipelineSpec, PipelineError> {
    let root = parse_config_doc_scalar(toml_bytes, FormatId::Toml)?;
    let top = expect_table(&root, "stury.toml")?;
    let Some((_, pipelines_val)) = top.iter().find(|(k, _)| k.as_ref() == "pipeline") else {
        return Err(PipelineError::Spec(format!(
            "no [pipeline.{name}] section found in stury.toml"
        )));
    };
    let pmap = expect_table(pipelines_val, "pipeline")?;
    if let Some((_, entry)) = pmap.iter().find(|(k, _)| k.as_ref() == name) {
        return parse_pipeline_scalar(entry, Some(name));
    }
    let avail: Vec<&str> = pmap.iter().map(|(k, _)| k.as_ref()).collect();
    if avail.is_empty() {
        Err(PipelineError::Spec(format!(
            "pipeline '{name}' not found in stury.toml (no pipelines defined)"
        )))
    } else {
        Err(PipelineError::Spec(format!(
            "pipeline '{name}' not found in stury.toml (available: {})",
            avail.join(", ")
        )))
    }
}

#[cfg_attr(
    not(any(feature = "fmt-config", feature = "fmt-json", feature = "fmt-yaml")),
    allow(unused_variables)
)]
fn parse_config_doc_scalar(bytes: &[u8], fmt: FormatId) -> Result<ScalarValue, PipelineError> {
    match fmt {
        #[cfg(feature = "fmt-config")]
        FormatId::Toml => crate::formats::toml::parse_toml_tape(bytes)
            .map(|t| t.to_scalar(0))
            .map_err(|e| PipelineError::Spec(format!("TOML parse error: {e}"))),
        #[cfg(feature = "fmt-json")]
        FormatId::Json => crate::formats::json::build(bytes)
            .map(|t| t.to_scalar(0))
            .map_err(|e| PipelineError::Spec(format!("JSON parse error: {e}"))),
        #[cfg(all(feature = "fmt-json", feature = "cst"))]
        FormatId::Jsonc | FormatId::Json5 => {
            let dialect = crate::formats::json::cst::JsonDialect::from_format_id(fmt).unwrap();
            let src = crate::model::cst::SourceBuf::from_utf8(bytes.to_vec())
                .map_err(|e| PipelineError::Spec(format!("{} UTF-8 error: {e:?}", fmt.name())))?;
            let tree = crate::formats::json::cst::parse_json_cst(src, dialect)
                .map_err(|e| PipelineError::Spec(format!("{} parse error: {e:?}", fmt.name())))?;
            let (tape, _, _) = crate::formats::json::cst::project_json_tape(&tree)
                .map_err(|e| PipelineError::Spec(format!("{} project error: {e:?}", fmt.name())))?;
            Ok(tape.to_scalar(0))
        }
        #[cfg(feature = "fmt-yaml")]
        FormatId::Yaml => crate::formats::yaml::parse_yaml_to_tape(bytes)
            .map(|t| t.to_scalar(0))
            .map_err(|e| PipelineError::Spec(format!("YAML parse error: {e}"))),
        other => Err(PipelineError::Unsupported(format!(
            "unsupported pipeline spec format '{}' (expected toml, yaml, or json)",
            other.name()
        ))),
    }
}
