//! Zero-bloat `lexopt` CLI argument parser with jq 1.8.2 flag parity and stury options.

#![forbid(unsafe_code)]

mod help;
mod parse;
mod validate;

use std::fmt::Display;

use stury::formats::xml::XmlMixedMode;
use stury::formats::yaml::YamlSchema;
use stury::io::{OutputCodec, StreamEncoding};
use stury::model::format::FormatId;
use stury::model::write::BinaryFormat;
use stury::ops::diff::MergeFavor;
use stury::ops::schema::SchemaDialect;

use super::completions::Shell;
use super::diag::CliError;

pub(crate) use help::{HELP_TEXT, HELP_TOPICS, HelpTopic, parse_help_topic, subcommand_help};
#[cfg(test)]
pub(crate) use parse::parse_args_from;
pub(crate) use parse::parse_args_raw;
pub(crate) use validate::validate_option_matrix;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SchemaSubcmd {
    Infer,
    Impact,
    Migrate,
    Codegen,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DbIndexSubcmd {
    Create,
    List,
    Drop,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DbIndexKindArg {
    Unique,
    Secondary,
    Search,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DbSubcmd {
    Init,
    Import,
    Export,
    Search,
    Get,
    Delete,
    Drop,
    Compact,
    Verify,
    Status,
    Index(Option<DbIndexSubcmd>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum ConfigSubcmd {
    #[default]
    Show,
    Validate,
    Schema,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ReportFormat {
    Lines,
    Json,
    Sarif,
    Github,
    Gitlab,
    Junit,
}

impl ReportFormat {
    pub(crate) fn parse(s: &str) -> Option<Self> {
        match s.to_ascii_lowercase().as_str() {
            "lines" | "text" => Some(Self::Lines),
            "json" => Some(Self::Json),
            "sarif" => Some(Self::Sarif),
            "github" | "github-actions" => Some(Self::Github),
            "gitlab" => Some(Self::Gitlab),
            "junit" | "junit-xml" => Some(Self::Junit),
            _ => None,
        }
    }

    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Lines => "lines",
            Self::Json => "json",
            Self::Sarif => "sarif",
            Self::Github => "github",
            Self::Gitlab => "gitlab",
            Self::Junit => "junit",
        }
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct CliFlagsSet {
    pub(crate) from: bool,
    pub(crate) lang: bool,
    pub(crate) schema: bool,
    pub(crate) color: bool,
    pub(crate) layout: bool,
    pub(crate) sort_keys: bool,
    pub(crate) ascii: bool,
    pub(crate) facts_policy: bool,
    pub(crate) sq_shadowing: bool,
    pub(crate) threads: bool,
    pub(crate) max_depth: bool,
    pub(crate) max_memory: bool,
    pub(crate) max_steps: bool,
    pub(crate) max_nodes: bool,
    pub(crate) delimiter: bool,
    pub(crate) comment: bool,
    pub(crate) quote: bool,
    pub(crate) header: bool,
    pub(crate) ragged: bool,
    pub(crate) all_strings: bool,
    pub(crate) sheet: bool,
    pub(crate) eval_formulas: bool,
    pub(crate) expand_env: bool,
    pub(crate) no_ignore: bool,
    pub(crate) hidden: bool,
    pub(crate) report: bool,
    pub(crate) baseline: bool,
    pub(crate) max_errors: bool,
    pub(crate) quarantine: bool,
    pub(crate) skip_bad: bool,
    pub(crate) max_bad_rows: bool,
    pub(crate) max_bad_ratio: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RewriteContentKind {
    Html,
    Text,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RewriteAction {
    Remove,
    RemoveKeep,
    SetAttr(String, String),
    RemoveAttr(String),
    SetText(String),
    Replace(String, RewriteContentKind),
    Before(String, RewriteContentKind),
    After(String, RewriteContentKind),
    Prepend(String, RewriteContentKind),
    Append(String, RewriteContentKind),
    Rename(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RewriteRule {
    pub(crate) selector: String,
    pub(crate) action: RewriteAction,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum Subcommand {
    #[default]
    Query,
    Validate,
    Edit,
    Patch,
    Rewrite,
    Fmt,
    Diff,
    Merge,
    Inspect,
    Outline,
    Anonymize,
    Synth,
    Config(ConfigSubcmd),
    Db(Option<DbSubcmd>),
    Schema(Option<SchemaSubcmd>),
    Repl,
    Serve,
    Mcp,
    Lsp,
    Completions(Option<Shell>),
    Help(Option<HelpTopic>),
}

impl Subcommand {
    pub(super) const fn help_topic(self) -> Option<HelpTopic> {
        match self {
            Self::Validate => Some(HelpTopic::Validate),
            Self::Edit => Some(HelpTopic::Edit),
            Self::Patch => Some(HelpTopic::Patch),
            Self::Rewrite => Some(HelpTopic::Rewrite),
            Self::Fmt => Some(HelpTopic::Fmt),
            Self::Diff => Some(HelpTopic::Diff),
            Self::Merge => Some(HelpTopic::Merge),
            Self::Inspect => Some(HelpTopic::Inspect),
            Self::Outline => Some(HelpTopic::Outline),
            Self::Anonymize => Some(HelpTopic::Anonymize),
            Self::Synth => Some(HelpTopic::Synth),
            Self::Config(_) => Some(HelpTopic::Config),
            Self::Db(None) => Some(HelpTopic::Db),
            Self::Db(Some(DbSubcmd::Search)) => Some(HelpTopic::DbSearch),
            Self::Db(Some(DbSubcmd::Get)) => Some(HelpTopic::DbGet),
            Self::Db(Some(DbSubcmd::Delete)) => Some(HelpTopic::DbDelete),
            Self::Db(Some(DbSubcmd::Drop)) => Some(HelpTopic::DbDrop),
            Self::Db(Some(DbSubcmd::Init)) => Some(HelpTopic::DbInit),
            Self::Db(Some(DbSubcmd::Import)) => Some(HelpTopic::DbImport),
            Self::Db(Some(DbSubcmd::Export)) => Some(HelpTopic::DbExport),
            Self::Db(Some(DbSubcmd::Compact)) => Some(HelpTopic::DbCompact),
            Self::Db(Some(DbSubcmd::Verify)) => Some(HelpTopic::DbVerify),
            Self::Db(Some(DbSubcmd::Status)) => Some(HelpTopic::DbStatus),
            Self::Db(Some(DbSubcmd::Index(_))) => Some(HelpTopic::DbIndex),
            Self::Schema(None) => Some(HelpTopic::Schema),
            Self::Schema(Some(SchemaSubcmd::Infer)) => Some(HelpTopic::SchemaInfer),
            Self::Schema(Some(SchemaSubcmd::Impact)) => Some(HelpTopic::SchemaImpact),
            Self::Schema(Some(SchemaSubcmd::Migrate)) => Some(HelpTopic::SchemaMigrate),
            Self::Schema(Some(SchemaSubcmd::Codegen)) => Some(HelpTopic::SchemaCodegen),
            Self::Repl => Some(HelpTopic::Repl),
            Self::Serve => Some(HelpTopic::Serve),
            Self::Mcp => Some(HelpTopic::Mcp),
            Self::Lsp => Some(HelpTopic::Lsp),
            Self::Completions(_) => Some(HelpTopic::Completions),
            Self::Query | Self::Help(_) => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum CliFactsPolicy {
    #[default]
    Preserve,
    Drop,
    Strict,
    Warn,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum MergeStrategyArg {
    #[default]
    Strict,
    Ours,
    Theirs,
    ConflictMarkers,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum QueryLang {
    Sq,
    #[default]
    Jq,
    Sql,
    JsonPath,
    XPath,
    Css,
    Peg,
}

impl QueryLang {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Sq => "sq",
            Self::Jq => "jq",
            Self::Sql => "sql",
            Self::JsonPath => "jsonpath",
            Self::XPath => "xpath",
            Self::Css => "css",
            Self::Peg => "peg",
        }
    }

    pub(crate) const fn default_identity(self) -> Option<&'static str> {
        match self {
            Self::Sq => Some("input"),
            Self::Jq => Some("."),
            Self::Sql => Some("SELECT * FROM _"),
            Self::JsonPath => Some("$"),
            Self::XPath => Some("/*"),
            Self::Css => Some("*"),
            Self::Peg => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum CliDupsPolicy {
    #[default]
    Default,
    Last,
    First,
    All,
    Refuse,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OutputFormat {
    Format(FormatId),
    Raw,
    Table,
    Markdown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum ColorMode {
    #[default]
    Auto,
    Always,
    Never,
}

#[derive(Debug, Clone)]
pub(crate) enum ArgBinding {
    Str(String, String),
    Json(String, String),
    RawFile(String, String),
    SlurpFile(String, String),
}

#[derive(Debug, Clone)]
pub(crate) struct WithSpec {
    pub(crate) name: String,
    pub(crate) format: Option<FormatId>,
    pub(crate) path: String,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct CliOptions {
    pub(crate) subcommand: Subcommand,
    pub(crate) show_version: bool,
    pub(crate) lang: QueryLang,
    pub(crate) explicit_lang: bool,
    pub(crate) sq_shadowing: stury::lang::sq::ShadowingPolicy,
    pub(crate) filter: Option<String>,
    pub(crate) filter_file: Option<String>,
    pub(crate) files: Vec<String>,
    pub(crate) from: Option<FormatId>,
    pub(crate) toml_spec: Option<u8>,
    pub(crate) logfmt_mode: Option<stury::formats::logfmt::LogfmtMode>,
    pub(crate) to: Option<OutputFormat>,
    pub(crate) max_width: Option<usize>,
    pub(crate) dups: CliDupsPolicy,
    pub(crate) each: bool,
    pub(crate) no_filename: bool,
    pub(crate) each_line_prefix: Option<String>,
    pub(crate) each_append_output: bool,
    pub(crate) redact: Vec<String>,
    pub(crate) xml_root: Option<String>,
    pub(crate) out_delimiter: Option<u8>,
    pub(crate) out_no_header: bool,
    pub(crate) crlf: bool,
    pub(crate) schema_file_refs: Option<bool>,
    pub(crate) schema_format_assert: Option<bool>,
    pub(crate) emit_merge_patch: bool,
    pub(crate) merge_patch: Option<String>,
    pub(crate) arrow_stream: bool,
    pub(crate) output_file: Option<String>,
    pub(crate) force: bool,
    pub(crate) facts_policy: CliFactsPolicy,
    pub(crate) binary_format: BinaryFormat,
    pub(crate) show_tags: bool,
    pub(crate) sheet: Option<String>,
    pub(crate) eval_formulas: bool,
    pub(crate) expand_env: bool,
    pub(crate) emit_patch: bool,
    pub(crate) stat: bool,
    pub(crate) no_moves: bool,
    pub(crate) keys: Vec<String>,
    pub(crate) merge_strategy: MergeStrategyArg,
    pub(crate) diff_preview: bool,
    pub(crate) create: bool,
    pub(crate) verify: bool,
    pub(crate) edit_anchors: bool,
    pub(crate) compact: bool,
    pub(crate) explicit_indent: Option<i8>,
    pub(crate) tab: bool,
    pub(crate) raw_output: bool,
    pub(crate) join_output: bool,
    pub(crate) raw_output0: bool,
    pub(crate) sort_keys: bool,
    pub(crate) ascii_output: bool,
    pub(crate) color: ColorMode,
    pub(crate) unbuffered: bool,
    pub(crate) null_input: bool,
    pub(crate) raw_input: bool,
    pub(crate) slurp: bool,
    pub(crate) exit_status: bool,
    pub(crate) seq: bool,
    pub(crate) stream: bool,
    pub(crate) stream_errors: bool,
    pub(crate) lib_paths: Vec<String>,
    pub(crate) bindings: Vec<ArgBinding>,
    pub(crate) args_mode_used: bool,
    pub(crate) positional_args: Vec<String>,
    pub(crate) positional_jsonargs: Vec<String>,
    pub(crate) xpath_ns: Vec<(String, String)>,
    pub(crate) with_tables: Vec<WithSpec>,
    pub(crate) with_filename: bool,
    pub(crate) null_missing_columns: bool,
    pub(crate) partition_by: Vec<String>,
    pub(crate) explain: bool,
    pub(crate) explain_analyze: bool,
    pub(crate) in_place: bool,
    pub(crate) check: bool,
    pub(crate) delimiter: Option<u8>,
    pub(crate) header: Option<bool>,
    pub(crate) no_header: bool,
    pub(crate) quote: Option<u8>,
    pub(crate) all_strings: bool,
    pub(crate) comment: Option<u8>,
    pub(crate) ragged: bool,
    pub(crate) threads: Option<usize>,
    pub(crate) max_depth: Option<usize>,
    pub(crate) max_memory: Option<usize>,
    pub(crate) max_steps: Option<u64>,
    pub(crate) max_nodes: Option<usize>,
    pub(crate) budget_bytes: Option<usize>,
    pub(crate) search_limit: Option<usize>,
    pub(crate) search_require_all: bool,
    pub(crate) budget_tokens: Option<usize>,
    pub(crate) outline_json: bool,
    pub(crate) outline_path_style: Option<stury::ops::outline::PathStyle>,
    pub(crate) atomic: bool,
    pub(crate) verify_schema: Option<String>,
    pub(crate) verify_query: Option<String>,
    pub(crate) verify_lang: Option<QueryLang>,
    pub(crate) index_cols: Vec<String>,
    pub(crate) index_kind: Option<DbIndexKindArg>,
    pub(crate) index_weights: Vec<f64>,
    pub(crate) schema_path: Option<String>,
    pub(crate) schema_dialect: Option<String>,
    pub(crate) schema_two_pass: bool,
    pub(crate) schema_mode: Option<String>,
    pub(crate) schema_json: Option<bool>,
    pub(crate) schema_table: Option<String>,
    pub(crate) schema_target: Option<String>,
    pub(crate) schema_name: Option<String>,
    pub(crate) schema_serde: Option<bool>,
    pub(crate) schema_python_style: Option<stury::ops::schema::PythonStyle>,
    pub(crate) globs: Vec<String>,
    pub(crate) no_ignore: bool,
    pub(crate) hidden: bool,
    pub(crate) recursive: bool,
    pub(crate) files_from: Option<String>,
    pub(crate) walked: bool,
    pub(crate) config_file: Option<String>,
    pub(crate) no_config: bool,
    pub(crate) explain_config: bool,
    pub(crate) report: Option<ReportFormat>,
    pub(crate) baseline: Option<String>,
    pub(crate) update_baseline: Option<String>,
    pub(crate) baseline_root: Option<String>,
    pub(crate) no_baseline: bool,
    pub(crate) max_errors: Option<usize>,
    pub(crate) quarantine: Option<String>,
    pub(crate) skip_bad: bool,
    pub(crate) max_bad_rows: Option<u64>,
    pub(crate) max_bad_ratio: Option<f64>,
    pub(crate) xinclude: bool,
    pub(crate) xinclude_base: Option<String>,
    pub(crate) repl: bool,
    pub(crate) follow: bool,
    pub(crate) follow_poll_ms: Option<u64>,
    pub(crate) from_start: bool,
    pub(crate) follow_max_events: Option<u64>,
    pub(crate) every_ns: Option<u64>,
    pub(crate) window_ns: Option<u64>,
    pub(crate) emit_empty: bool,
    pub(crate) no_window_meta: bool,
    pub(crate) serve_stdio: bool,
    pub(crate) serve_socket: Option<String>,
    pub(crate) serve_db: Option<String>,
    pub(crate) serve_http: Option<String>,
    pub(crate) serve_max_cache: Option<usize>,
    pub(crate) serve_max_request_bytes: Option<usize>,
    pub(crate) serve_conn_timeout: Option<u64>,
    pub(crate) serve_idle_timeout: Option<u64>,
    pub(crate) serve_request_timeout: Option<u64>,
    pub(crate) serve_max_conns: Option<usize>,
    pub(crate) mcp: bool,
    pub(crate) canonical_jcs: bool,
    pub(crate) encoding: Option<StreamEncoding>,
    pub(crate) encoding_lossy: bool,
    pub(crate) decompress: bool,
    pub(crate) compress: Option<OutputCodec>,
    pub(crate) compress_level: Option<i32>,
    pub(crate) rewrite_html: bool,
    pub(crate) rewrite_rules: Vec<RewriteRule>,
    pub(crate) schema_draft: Option<SchemaDialect>,
    pub(crate) schema_dtd: bool,
    pub(crate) xml_arrays: Vec<String>,
    pub(crate) xml_mixed: Option<XmlMixedMode>,
    pub(crate) xml_with_attrs: bool,
    pub(crate) yaml_schema: Option<YamlSchema>,
    pub(crate) out_yaml_schema: Option<YamlSchema>,
    pub(crate) proto_file: Option<String>,
    pub(crate) proto_message: Option<String>,
    pub(crate) all_sheets: bool,
    pub(crate) header_row: Option<u32>,
    pub(crate) values_only: bool,
    pub(crate) fill_merged: bool,
    pub(crate) skip_hidden_sheets: bool,
    pub(crate) skip_hidden_rows: bool,
    pub(crate) skip_hidden_cols: bool,
    pub(crate) out_sheet: Option<String>,
    pub(crate) xlsx_auto_width: bool,
    pub(crate) xlsx_autofilter: bool,
    pub(crate) xlsx_freeze_header: bool,
    pub(crate) xlsx_shared_strings: bool,
    pub(crate) ignore_paths: Vec<String>,
    pub(crate) merge_diff3: bool,
    pub(crate) merge_base_label: Option<String>,
    pub(crate) merge_ours_label: Option<String>,
    pub(crate) merge_theirs_label: Option<String>,
    pub(crate) merge_marker_size: Option<usize>,
    pub(crate) merge_favor: Option<MergeFavor>,
    pub(crate) merge_git: bool,
    pub(crate) merge_install_git: bool,
    pub(crate) merge_uninstall_git: bool,
    pub(crate) merge_global: bool,
    pub(crate) merge_repo_attributes: bool,
    pub(crate) merge_dry_run: bool,
    pub(crate) merge_enable_xml: bool,
    pub(crate) merge_enable_lua: bool,
    pub(crate) merge_formats: Option<String>,
    pub(crate) merge_driver_name: Option<String>,
    pub(crate) merge_stury_bin: Option<String>,
    pub(crate) lsp_no_formatting: bool,
    pub(crate) lsp_max_doc_bytes: Option<usize>,
    pub(crate) lsp_max_docs: Option<usize>,
    pub(crate) anon_key_env: Option<String>,
    pub(crate) anon_key_file: Option<String>,
    pub(crate) anon_secret_key: Option<String>,
    pub(crate) seed: Option<u64>,
    pub(crate) anon_salt_key: Option<String>,
    pub(crate) anon_rules: Vec<String>,
    pub(crate) anon_rules_file: Option<String>,
    pub(crate) anon_per_field: bool,
    pub(crate) anon_preserve_prefix: Option<u8>,
    pub(crate) anon_full_ip_space: bool,
    pub(crate) anon_phone_full_hash: bool,
    pub(crate) anon_per_entity_shift: Option<String>,
    pub(crate) anon_detect: bool,
    pub(crate) anon_detect_only: bool,
    pub(crate) anon_emit_map: bool,
    pub(crate) anon_report_file: Option<String>,
    pub(crate) synth_sample: Option<String>,
    pub(crate) synth_sketch: Option<String>,
    pub(crate) synth_emit_sketch: Option<String>,
    pub(crate) synth_include_kll: bool,
    pub(crate) synth_include_categories: bool,
    pub(crate) synth_rows: Option<u64>,
    pub(crate) synth_max_rows: Option<u64>,
    pub(crate) synth_max_output_bytes: Option<u64>,
    pub(crate) synth_max_array_len: Option<usize>,
    pub(crate) synth_max_map_entries: Option<usize>,
    pub(crate) synth_max_string_len: Option<usize>,
    pub(crate) synth_max_pattern_steps: Option<usize>,
    pub(crate) synth_max_ref_expansions: Option<usize>,
    pub(crate) synth_fallback_pattern: Option<String>,
    pub(crate) cli_set: CliFlagsSet,
}

pub(crate) const KNOWN_FLAGS: &[&str] = &[
    "help",
    "version",
    "sq",
    "jq",
    "sql",
    "jsonpath",
    "xpath",
    "css",
    "peg",
    "sq-shadowing-keywords",
    "xpath-ns",
    "compact-output",
    "raw-output",
    "join-output",
    "raw-output0",
    "sort-keys",
    "ascii-output",
    "color-output",
    "monochrome-output",
    "color",
    "tab",
    "indent",
    "unbuffered",
    "null-input",
    "raw-input",
    "slurp",
    "exit-status",
    "from-file",
    "library-path",
    "arg",
    "argjson",
    "rawfile",
    "slurpfile",
    "args",
    "jsonargs",
    "seq",
    "stream",
    "stream-errors",
    "from",
    "to",
    "table",
    "max-width",
    "dups",
    "each",
    "no-filename",
    "redact",
    "root",
    "out-delimiter",
    "out-no-header",
    "crlf",
    "allow-files",
    "no-file-refs",
    "format-assert",
    "no-format",
    "emit-merge-patch",
    "merge-patch",
    "output",
    "force",
    "facts-policy",
    "binary-format",
    "show-tags",
    "sheet",
    "eval-formulas",
    "expand-env",
    "emit-patch",
    "stat",
    "no-moves",
    "key",
    "strategy",
    "diff",
    "create",
    "upsert",
    "verify",
    "verify-schema",
    "verify-query",
    "verify-lang",
    "atomic",
    "edit-anchors",
    "with",
    "with-filename",
    "null-missing-columns",
    "partition-by",
    "explain",
    "explain-analyze",
    "in-place",
    "check",
    "delimiter",
    "header",
    "no-header",
    "quote",
    "all-strings",
    "comment",
    "ragged",
    "threads",
    "max-depth",
    "max-memory",
    "max-steps",
    "max-nodes",
    "budget-bytes",
    "limit",
    "require-all",
    "budget",
    "budget-tokens",
    "json",
    "path-style",
    "cols",
    "unique",
    "secondary",
    "search",
    "weights",
    "schema",
    "dialect",
    "two-pass",
    "out",
    "mode",
    "format",
    "target",
    "name",
    "serde",
    "no-serde",
    "python-style",
    "glob",
    "include",
    "exclude",
    "no-ignore",
    "hidden",
    "recursive",
    "files-from",
    "config",
    "no-config",
    "explain-config",
    "report",
    "ci-format",
    "baseline",
    "update-baseline",
    "write-baseline",
    "baseline-root",
    "no-baseline",
    "max-errors",
    "quarantine",
    "skip-bad",
    "max-bad-rows",
    "max-bad-ratio",
    "xinclude",
    "xinclude-base",
    "repl",
    "follow",
    "follow-poll-ms",
    "from-start",
    "follow-max-events",
    "every",
    "window",
    "emit-empty",
    "no-window-meta",
    "stdio",
    "socket",
    "http",
    "max-cache",
    "max-request-bytes",
    "conn-timeout",
    "idle-timeout",
    "request-timeout",
    "max-conns",
    "mcp",
    "canonical-jcs",
    "encoding",
    "encoding-lossy",
    "decompress",
    "compress",
    "compress-level",
    "html",
    "remove",
    "remove-keep",
    "set-attr",
    "remove-attr",
    "set-text",
    "replace",
    "before",
    "after",
    "prepend",
    "append",
    "rename",
    "schema-draft",
    "dtd",
    "xml-arrays",
    "xml-mixed",
    "with-attrs",
    "yaml-schema",
    "out-yaml-schema",
    "proto",
    "proto-message",
    "all-sheets",
    "header-row",
    "values-only",
    "fill-merged",
    "skip-hidden-sheets",
    "skip-hidden-rows",
    "skip-hidden-cols",
    "out-sheet",
    "xlsx-auto-width",
    "xlsx-autofilter",
    "xlsx-freeze-header",
    "xlsx-shared-strings",
    "ignore-path",
    "diff3",
    "base-label",
    "ours-label",
    "theirs-label",
    "marker-size",
    "ours",
    "theirs",
    "git",
    "install-git",
    "uninstall-git",
    "global",
    "repo-attributes",
    "dry-run",
    "enable-xml",
    "enable-lua",
    "formats",
    "driver-name",
    "stury-bin",
    "no-formatting",
    "max-doc-bytes",
    "max-docs",
    "key-env",
    "key-file",
    "secret-key",
    "seed",
    "salt-key",
    "rule",
    "rules",
    "per-field",
    "preserve-prefix",
    "full-ip-space",
    "phone-full-hash",
    "per-entity-shift",
    "detect",
    "detect-only",
    "emit-map",
    "report-file",
    "sample",
    "sketch",
    "emit-sketch",
    "include-kll",
    "include-categories",
    "rows",
    "max-rows",
    "max-output-bytes",
    "max-array-len",
    "max-map-entries",
    "max-string-len",
    "max-pattern-steps",
    "max-ref-expansions",
    "fallback-pattern",
];

pub(crate) const KNOWN_FORMATS: &[&str] = &[
    "json",
    "json:jcs",
    "jsonc",
    "json5",
    "ndjson",
    "jsonl",
    "json-seq",
    "csv",
    "tsv",
    "yaml",
    "yml",
    "toml",
    "toml:1.0",
    "toml:1.1",
    "hcl",
    "xml",
    "html",
    "ini",
    "dotenv",
    "properties",
    "lua",
    "cbor",
    "msgpack",
    "protobuf",
    "pb",
    "proto-wire",
    "binpb",
    "textproto",
    "txtpb",
    "pbtxt",
    "ascii-proto",
    "parquet",
    "orc",
    "arrow",
    "arrow:stream",
    "arrow:file",
    "avro",
    "sty",
    "logfmt",
    "clf",
    "combined-log",
    "access-log",
    "logfmt:clf",
    "logfmt:logfmt",
    "logfmt:auto",
    "sqlite",
    "sqlite3",
    "sqlite-db",
    "db",
    "xlsx",
    "ods",
    "raw",
    "table",
    "markdown",
    "md",
];

pub(crate) const CONFIG_SUBCMDS: &[&str] = &["show", "validate", "schema"];
pub(crate) const SCHEMA_SUBCMDS: &[&str] = &["infer", "impact", "migrate", "codegen"];
pub(crate) const DB_SUBCMDS: &[&str] = &[
    "init", "import", "export", "search", "get", "delete", "drop", "compact", "verify", "status",
    "index",
];
pub(super) const DB_INDEX_SUBCMDS: &[&str] = &["create", "list", "drop"];

pub(super) fn uerr(m: impl Display) -> CliError {
    CliError::usage(format!("stury: {m}"))
}

#[cfg(test)]
mod tests {
    use super::help::parse_help_topic;
    use super::*;
    use crate::cli::diag::EXIT_USAGE;

    fn parse(args: &[&str]) -> Result<CliOptions, CliError> {
        parse_args_from(lexopt::Parser::from_args(args.iter().copied()))
    }

    fn usage_err(args: &[&str]) -> String {
        let e = parse(args).expect_err("expected usage error");
        assert_eq!(e.exit_code, EXIT_USAGE, "{}", e.message);
        e.message
    }

    #[test]
    fn help_topics() {
        assert_eq!(parse(&["help"]).unwrap().subcommand, Subcommand::Help(None));
        assert_eq!(
            parse(&["help", "check"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::Validate))
        );
        assert_eq!(
            parse(&["help", "db"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::Db))
        );
        assert_eq!(
            parse(&["help", "db", "index"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::DbIndex))
        );
        assert_eq!(
            parse(&["db", "index", "--help"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::DbIndex))
        );
        assert_eq!(
            parse(&["db", "index", "create", "--help"])
                .unwrap()
                .subcommand,
            Subcommand::Help(Some(HelpTopic::DbIndex))
        );
        assert_eq!(
            parse(&["help", "schema"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::Schema))
        );
        assert_eq!(
            parse(&["help", "schema", "infer"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::SchemaInfer))
        );
        assert_eq!(
            parse(&["schema", "infer", "--help"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::SchemaInfer))
        );
        assert_eq!(
            parse(&["help", "ci"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::Ci))
        );
        assert_eq!(
            parse(&["help", "streaming"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::Streaming))
        );
        assert_eq!(
            parse(&["help", "joins"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::Joins))
        );
        for t in HELP_TOPICS {
            assert!(parse_help_topic(t).is_some(), "{t}");
        }
        for sub in DB_SUBCMDS {
            assert!(
                parse(&["help", "db", sub]).unwrap().subcommand
                    != Subcommand::Help(Some(HelpTopic::Db)),
                "help db {sub}"
            );
            assert!(
                parse(&["db", sub, "--help"]).unwrap().subcommand
                    != Subcommand::Help(Some(HelpTopic::Db)),
                "db {sub} --help"
            );
        }
        for sub in SCHEMA_SUBCMDS {
            assert!(
                parse(&["help", "schema", sub]).unwrap().subcommand
                    != Subcommand::Help(Some(HelpTopic::Schema)),
                "help schema {sub}"
            );
            assert!(
                parse(&["schema", sub, "--help"]).unwrap().subcommand
                    != Subcommand::Help(Some(HelpTopic::Schema)),
                "schema {sub} --help"
            );
        }
    }

    #[test]
    fn help_unknown_sub_topic_is_usage_error() {
        let m = usage_err(&["help", "db", "stauts"]);
        assert!(m.contains("unknown db subcommand 'stauts'"), "{m}");
        assert!(m.contains("did you mean 'status'?"), "{m}");
        let m = usage_err(&["help", "schema", "infr"]);
        assert!(m.contains("unknown schema subcommand 'infr'"), "{m}");
        assert!(m.contains("did you mean 'infer'?"), "{m}");
        let m = usage_err(&["help", "db", "index", "bogus"]);
        assert!(m.contains("unknown db index subcommand 'bogus'"), "{m}");
        assert_eq!(
            parse(&["help", "db", "index", "create"])
                .unwrap()
                .subcommand,
            Subcommand::Help(Some(HelpTopic::DbIndex))
        );
        let m = usage_err(&["help", "db", "index", "create", "extra"]);
        assert!(
            m.contains("unexpected argument 'extra' in help command"),
            "{m}"
        );
        let m = usage_err(&["help", "ci", "bogus"]);
        assert!(
            m.contains("unexpected argument 'bogus' in help command"),
            "{m}"
        );
        let m = usage_err(&["help", "--bogus"]);
        assert!(
            m.contains("invalid option '--bogus' in help command"),
            "{m}"
        );
        assert_eq!(
            parse(&["help", "db", "--help"]).unwrap().subcommand,
            Subcommand::Help(Some(HelpTopic::Db))
        );
        assert_eq!(
            parse(&["help", "db", "index", "--help"])
                .unwrap()
                .subcommand,
            Subcommand::Help(Some(HelpTopic::DbIndex))
        );
    }

    #[test]
    fn help_unknown_topic_is_usage_error() {
        let m = usage_err(&["help", "mege"]);
        assert!(m.contains("unknown help topic 'mege'"), "{m}");
        assert!(m.contains("did you mean 'merge'?"), "{m}");
        let m = usage_err(&["help", "zzzzzzzz"]);
        assert!(!m.contains("did you mean"), "{m}");
    }

    #[test]
    fn rejects_ignored_flag_combinations() {
        let m = usage_err(&["merge", "--diff", "a", "b", "c"]);
        assert!(m.contains("--diff is not supported with 'merge'"), "{m}");
        let m = usage_err(&["inspect", "--sheet", "1", "a.xlsx"]);
        assert!(m.contains("--sheet is not supported with 'inspect'"), "{m}");
        let m = usage_err(&["inspect", "--explain", "a.csv"]);
        assert!(
            m.contains("--explain is not supported with 'inspect'"),
            "{m}"
        );
        let m = usage_err(&["validate", "--max-steps", "5", "a.json"]);
        assert!(
            m.contains("--max-steps is only supported with 'check --sq'"),
            "{m}"
        );
    }

    #[test]
    fn check_with_report_allows_output_file() {
        let o = parse(&[
            "fmt",
            "--check",
            "--report",
            "sarif",
            "-o",
            "out.sarif",
            "a.json",
        ])
        .unwrap();
        assert!(o.check);
        assert_eq!(o.report, Some(ReportFormat::Sarif));
        assert_eq!(o.output_file.as_deref(), Some("out.sarif"));

        let o2 = parse(&[
            "edit",
            "--check",
            "--report",
            "sarif",
            "-o",
            "out.sarif",
            ".a = 1",
            "a.json",
        ])
        .unwrap();
        assert!(o2.check);
        assert_eq!(o2.report, Some(ReportFormat::Sarif));
        assert_eq!(o2.output_file.as_deref(), Some("out.sarif"));

        let m = usage_err(&["fmt", "--check", "-o", "out.json", "a.json"]);
        assert!(m.contains("--check and --output cannot be combined"), "{m}");
    }

    #[test]
    fn accepts_supported_flag_combinations() {
        parse(&["check", "--sq", "--max-steps", "5", "true", "a.json"]).unwrap();
        parse(&["check", "-f", "rules.sq", "--max-steps", "5", "a.json"]).unwrap();
        parse(&["validate", "--sheet", "1", "a.xlsx"]).unwrap();
        parse(&["fmt", "--diff", "a.json"]).unwrap();
        parse(&["inspect", "--max-memory", "1024", "a.csv"]).unwrap();
        parse(&[
            "schema",
            "infer",
            "--dialect",
            "sql-ddl",
            "--two-pass",
            "--table",
            "events",
            "--name",
            "Event",
            "--out",
            "out.sql",
            "a.ndjson",
        ])
        .unwrap();
        parse(&[
            "schema", "impact", "old.json", "new.json", "--mode", "full", "--format", "json",
            "--out", "out.json",
        ])
        .unwrap();
        parse(&[
            "schema", "migrate", "old.json", "new.json", "--table", "users", "--format", "json",
            "--out", "m.json",
        ])
        .unwrap();
        parse(&[
            "schema",
            "codegen",
            "s.json",
            "--target",
            "rust",
            "--name",
            "User",
            "--table",
            "users",
            "--no-serde",
            "--python-style",
            "typeddict",
            "--out",
            "u.rs",
        ])
        .unwrap();
    }

    #[test]
    fn rejects_invalid_schema_flag_combinations() {
        assert!(
            usage_err(&["check", "--schema", "s.json", "-n"])
                .contains("-n/--null-input is not supported with 'check --schema'")
        );
        for (args, expected) in [
            (
                &["schema", "migrate", "a.json", "b.json", "--mode", "forward"][..],
                "--mode is not supported with 'schema migrate'",
            ),
            (
                &["schema", "infer", "a.json", "--mode", "backward"][..],
                "--mode is not supported with 'schema infer'",
            ),
            (
                &["schema", "infer", "a.json", "--target", "rust"][..],
                "--target is not supported with 'schema infer'",
            ),
            (
                &["schema", "infer", "a.json", "--serde"][..],
                "--serde/--no-serde is not supported with 'schema infer'",
            ),
            (
                &["schema", "infer", "a.json", "--format", "json"][..],
                "--format is not supported with 'schema infer'",
            ),
            (
                &["schema", "impact", "a.json", "b.json", "--two-pass"][..],
                "--two-pass is not supported with 'schema impact'",
            ),
            (
                &[
                    "schema",
                    "impact",
                    "a.json",
                    "b.json",
                    "--dialect",
                    "sql-ddl",
                ][..],
                "--dialect is not supported with 'schema impact'",
            ),
            (
                &["schema", "impact", "a.json", "b.json", "--table", "t"][..],
                "--table is not supported with 'schema impact'",
            ),
            (
                &["schema", "impact", "a.json", "b.json", "--name", "N"][..],
                "--name is not supported with 'schema impact'",
            ),
            (
                &["schema", "impact", "a.json", "b.json", "--serde"][..],
                "--serde/--no-serde is not supported with 'schema impact'",
            ),
            (
                &[
                    "schema", "codegen", "a.json", "--target", "rust", "--format", "json",
                ][..],
                "--format is not supported with 'schema codegen'",
            ),
            (
                &[
                    "schema", "codegen", "a.json", "--target", "rust", "--mode", "backward",
                ][..],
                "--mode is not supported with 'schema codegen'",
            ),
            (
                &[
                    "schema",
                    "codegen",
                    "a.json",
                    "--target",
                    "rust",
                    "--two-pass",
                ][..],
                "--two-pass is not supported with 'schema codegen'",
            ),
        ] {
            let m = usage_err(args);
            assert!(m.contains(expected), "args={args:?} got={m}");
        }
    }

    #[test]
    fn parses_051_parity_flags_and_rejects_bad_combos() {
        let o = parse(&[
            "--jq",
            "--dups",
            "refuse",
            "--to",
            "md",
            "--max-width",
            "60",
            "--each",
            "--no-filename",
            "--redact",
            "/secret",
            "--redact",
            "/auth/token",
            ".",
            "a.json",
            "b.json",
        ])
        .unwrap();
        assert_eq!(o.dups, CliDupsPolicy::Refuse);
        assert_eq!(o.to, Some(OutputFormat::Markdown));
        assert_eq!(o.max_width, Some(60));
        assert!(o.each);
        assert!(o.no_filename);
        assert_eq!(o.redact, vec!["/secret", "/auth/token"]);
        assert_eq!(o.files, vec!["a.json", "b.json"]);

        let o2 = parse(&[
            "fmt",
            "--to",
            "csv",
            "--out-delimiter",
            ";",
            "--out-no-header",
            "--crlf",
            "a.csv",
        ])
        .unwrap();
        assert_eq!(o2.out_delimiter, Some(b';'));
        assert!(o2.out_no_header);
        assert!(o2.crlf);

        let o3 = parse(&[
            "check",
            "--schema",
            "s.json",
            "--allow-files",
            "--format-assert",
            "a.json",
        ])
        .unwrap();
        assert_eq!(o3.schema_file_refs, Some(true));
        assert_eq!(o3.schema_format_assert, Some(true));

        let o4 = parse(&[
            "check",
            "--schema",
            "s.json",
            "--no-file-refs",
            "--no-format",
            "a.json",
        ])
        .unwrap();
        assert_eq!(o4.schema_file_refs, Some(false));
        assert_eq!(o4.schema_format_assert, Some(false));

        let o5 = parse(&["diff", "--emit-merge-patch", "old.json", "new.json"]).unwrap();
        assert!(o5.emit_merge_patch);

        let o6 = parse(&["edit", "--merge-patch", "p.json", "target.json"]).unwrap();
        assert_eq!(o6.merge_patch.as_deref(), Some("p.json"));
        assert_eq!(o6.files, vec!["target.json"]);

        let o7 = parse(&["fmt", "--to", "xml", "--root", "items", "a.json"]).unwrap();
        assert_eq!(o7.xml_root.as_deref(), Some("items"));

        let o8 = parse(&[
            "fmt",
            "--from",
            "protobuf",
            "--to",
            "json",
            "--proto",
            "schema.proto",
            "--proto-message",
            "User",
            "user.pb",
        ])
        .unwrap();
        assert_eq!(o8.proto_file.as_deref(), Some("schema.proto"));
        assert_eq!(o8.proto_message.as_deref(), Some("User"));
        assert!(
            usage_err(&["--proto-message", "User", "a.pb"])
                .contains("--proto-message requires --proto")
        );

        assert!(usage_err(&["--dups", "bogus", "."]).contains("--dups"));
        assert!(usage_err(&["--redact", "noslash", "."]).contains("--redact"));
        assert!(usage_err(&["--max-width", "0", "."]).contains("--max-width"));
        assert!(
            usage_err(&["--each", "--to", "markdown", ".", "a.json"])
                .contains("requires --no-filename")
        );
        assert!(
            usage_err(&["diff", "--emit-patch", "--emit-merge-patch", "a", "b"])
                .contains("cannot be combined")
        );
        assert!(
            usage_err(&["outline", "--to", "yaml", "a.json"]).contains("only supports '--to json'")
        );
        assert!(usage_err(&["outline", "--budget", "0", "a.json"]).contains("--budget"));
        for flag in [
            &["merge", "--uninstall-git", "--enable-xml"][..],
            &["merge", "--uninstall-git", "--enable-lua"][..],
            &["merge", "--uninstall-git", "--formats", "json"][..],
            &["merge", "--uninstall-git", "--stury-bin", "/bin/stury"][..],
        ] {
            assert!(
                usage_err(flag).contains("require --install-git"),
                "args={flag:?}"
            );
        }
        assert!(usage_err(&["--every", "1s", "--to", "protobuf", "."]).contains("protobuf"));
    }

    #[test]
    fn partition_by_requires_sql_and_rejects_compress() {
        let ok = parse(&[
            "--sql",
            "SELECT a, b FROM _",
            "--partition-by",
            "a",
            "--to",
            "parquet",
            "-o",
            "out_dir",
            "in.csv",
        ])
        .unwrap();
        assert_eq!(ok.partition_by, vec!["a"]);

        assert!(
            usage_err(&[
                "--jq",
                ".",
                "--partition-by",
                "a",
                "--to",
                "parquet",
                "-o",
                "out_dir",
                "in.json",
            ])
            .contains("--sql")
        );
        assert!(
            usage_err(&[
                "--sq",
                "input",
                "--partition-by",
                "a",
                "--to",
                "parquet",
                "-o",
                "out_dir",
                "in.csv",
            ])
            .contains("--sql")
        );
        assert!(
            usage_err(&[
                "--sql",
                "SELECT a, b FROM _",
                "--partition-by",
                "a",
                "--to",
                "parquet",
                "--compress",
                "gzip",
                "-o",
                "out_dir",
                "in.csv",
            ])
            .contains("--compress")
        );
        assert!(
            usage_err(&[
                "--sql",
                "SELECT a, b FROM _",
                "--partition-by",
                "a",
                "--to",
                "arrow",
                "--compress",
                "none",
                "-o",
                "out_dir",
                "in.csv",
            ])
            .contains("--compress")
        );
    }
}
