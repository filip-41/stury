//! Cross-option compatibility matrix and validation rules for CLI arguments.

#![forbid(unsafe_code)]

use std::path::Path;

use stury::model::format::FormatId;

use super::{
    CliOptions, DbIndexKindArg, DbIndexSubcmd, DbSubcmd, OutputFormat, QueryLang, SchemaSubcmd,
    Subcommand, uerr,
};
use crate::cli::diag::CliError;

macro_rules! deny {
    ($($cond:expr => $msg:expr;)+) => {{
        $(if $cond { return Err(uerr($msg)); })+
    }};
}

macro_rules! conflicts {
    ($($cond:expr => ($a:literal, $b:literal);)+) => {{
        $(if $cond {
            return Err(uerr(concat!($a, " and ", $b, " cannot be combined")));
        })+
    }};
}

macro_rules! ban {
    ($sub:literal: $($cond:expr => $flag:literal;)+) => {{
        $(if $cond {
            return Err(uerr(concat!($flag, " is not supported with ", $sub)));
        })+
    }};
}

fn promote_mode(
    active: bool,
    target: Subcommand,
    flag: &str,
    sub: &mut Subcommand,
) -> Result<(), CliError> {
    if active {
        if *sub == Subcommand::Query {
            *sub = target;
        } else if *sub != target {
            return Err(uerr(format!(
                "{flag} cannot be combined with another subcommand"
            )));
        }
    }
    Ok(())
}

pub(crate) fn validate_option_matrix(o: &mut CliOptions) -> Result<(), CliError> {
    promote_mode(o.repl, Subcommand::Repl, "--repl", &mut o.subcommand)?;
    promote_mode(o.mcp, Subcommand::Mcp, "--mcp", &mut o.subcommand)?;

    conflicts! {
        o.in_place && o.check => ("--in-place", "--check");
        o.in_place && o.output_file.is_some() => ("--in-place", "--output");
        o.check && o.output_file.is_some() && o.report.is_none() => ("--check", "--output");
        o.in_place && o.diff_preview => ("--in-place", "--diff");
        o.check && o.diff_preview => ("--check", "--diff");
    }

    match o.subcommand {
        Subcommand::Validate => {
            let sq_check = (o.filter_file.is_some() || o.explicit_lang) && o.lang == QueryLang::Sq;
            ban!("'validate'/'check'":
                o.in_place => "--in-place";
                o.check => "--check";
                o.output_file.is_some() && o.schema_path.is_none() && o.report.is_none() => "--output";
            );
            deny! {
                sq_check && o.schema_path.is_some() => "--schema cannot be combined with 'check --sq'";
                o.null_input && o.schema_path.is_some() => "-n/--null-input is not supported with 'check --schema'";
                o.cli_set.max_steps && !sq_check && o.schema_path.is_none() => "--max-steps is only supported with 'check --sq'";
            }
        }
        Subcommand::Diff => ban!("'diff'":
            o.in_place => "--in-place";
            o.check => "--check";
        ),
        Subcommand::Rewrite => ban!("'rewrite'":
            o.check => "--check";
            o.diff_preview => "--diff";
        ),
        Subcommand::Merge => {
            ban!("'merge'":
                o.check => "--check";
                o.diff_preview => "--diff";
                o.keys.len() > 1 => "composite --key with multiple columns";
            );
            deny! {
                o.merge_install_git && o.merge_uninstall_git => "--install-git and --uninstall-git cannot be combined";
                o.merge_global && o.merge_repo_attributes => "--global and --repo-attributes cannot be combined";
                (o.merge_install_git || o.merge_uninstall_git) && o.merge_git => "--install-git/--uninstall-git cannot be combined with --git";
                (o.merge_install_git || o.merge_uninstall_git) && !o.files.is_empty() => "--install-git/--uninstall-git does not accept BASE OURS THEIRS inputs";
                !o.merge_install_git && (o.merge_enable_xml || o.merge_enable_lua || o.merge_formats.is_some() || o.merge_stury_bin.is_some())
                    => "--enable-xml/--enable-lua/--formats/--stury-bin require --install-git";
                !(o.merge_install_git || o.merge_uninstall_git) && (o.merge_global || o.merge_repo_attributes || o.merge_dry_run || o.merge_driver_name.is_some())
                    => "--global/--repo-attributes/--dry-run/--driver-name require --install-git or --uninstall-git";
            }
        }
        Subcommand::Fmt => {
            if o.files.len() > 1
                && let Some(OutputFormat::Format(
                    f @ (FormatId::Parquet
                    | FormatId::Orc
                    | FormatId::ArrowIpc
                    | FormatId::Avro
                    | FormatId::Xlsx
                    | FormatId::Ods
                    | FormatId::Sty),
                )) = o.to
            {
                return Err(uerr(format!(
                    "fmt --to {} does not support multiple input files (use --sql 'SELECT * FROM _' to union files)",
                    f.name()
                )));
            }
        }
        Subcommand::Inspect => ban!("'inspect'":
            o.sheet.is_some() => "--sheet";
            o.explain || o.explain_analyze => "--explain";
        ),
        Subcommand::Outline => {
            ban!("'outline'":
                o.in_place => "--in-place";
                o.check => "--check";
                o.diff_preview => "--diff";
                o.explain || o.explain_analyze => "--explain";
            );
            if let Some(to) = o.to
                && to != OutputFormat::Format(FormatId::Json)
            {
                return Err(uerr(
                    "outline only supports '--to json' (or omit '--to' for text output)",
                ));
            }
        }
        Subcommand::Anonymize => {
            ban!("'anonymize'":
                o.in_place => "--in-place";
                o.check => "--check";
                o.diff_preview => "--diff";
            );
            deny! {
                o.anon_emit_map => "--emit-map is refused: reversible mapping vaults are not supported by stury anonymize";
            }
        }
        Subcommand::Synth => {
            ban!("'synth'":
                o.in_place => "--in-place";
                o.check => "--check";
                o.diff_preview => "--diff";
            );
            conflicts! {
                o.schema_path.is_some() && o.synth_sketch.is_some() => ("--schema", "--sketch");
                o.schema_path.is_some() && o.synth_sample.is_some() => ("--schema", "--sample");
                o.synth_sketch.is_some() && o.synth_sample.is_some() => ("--sketch", "--sample");
                o.synth_emit_sketch.is_some() && o.schema_path.is_some() => ("--emit-sketch", "--schema");
                o.synth_emit_sketch.is_some() && o.synth_sketch.is_some() => ("--emit-sketch", "--sketch");
            }
        }
        Subcommand::Pipeline => ban!("'pipeline'":
            o.in_place => "--in-place";
            o.check => "--check";
            o.diff_preview => "--diff";
        ),
        Subcommand::Db(None) => {
            return Err(uerr(
                "db requires a subcommand (init, import, export, search, get, delete, drop, compact, verify, status, index)",
            ));
        }
        Subcommand::Db(Some(DbSubcmd::Index(None))) => {
            return Err(uerr("db index requires a subcommand (create, list, drop)"));
        }
        Subcommand::Db(Some(_)) => ban!("'db'":
            o.in_place => "--in-place";
            o.check => "--check";
            o.diff_preview => "--diff";
        ),
        Subcommand::Schema(None) => {
            return Err(uerr(
                "schema requires: infer, impact, migrate, codegen, or convert",
            ));
        }
        Subcommand::Schema(Some(sub)) => {
            deny! {
                o.in_place || o.check || o.diff_preview => "--in-place/--check/--diff not supported with 'schema'";
            }
            let (name, is_inf, is_imp, is_cg, is_cvt) = (
                match sub {
                    SchemaSubcmd::Infer => "infer",
                    SchemaSubcmd::Impact => "impact",
                    SchemaSubcmd::Migrate => "migrate",
                    SchemaSubcmd::Codegen => "codegen",
                    SchemaSubcmd::Convert => "convert",
                },
                sub == SchemaSubcmd::Infer,
                sub == SchemaSubcmd::Impact,
                sub == SchemaSubcmd::Codegen,
                sub == SchemaSubcmd::Convert,
            );
            let rules = [
                (o.schema_dialect.is_some(), "--dialect", is_inf),
                (o.schema_two_pass, "--two-pass", is_inf),
                (o.schema_mode.is_some(), "--mode", is_imp),
                (o.schema_table.is_some(), "--table", !is_imp),
                (o.schema_target.is_some(), "--target", is_cg),
                (o.schema_name.is_some(), "--name", is_inf || is_cg || is_cvt),
                (o.schema_serde.is_some(), "--serde/--no-serde", is_cg),
                (o.schema_python_style.is_some(), "--python-style", is_cg),
                (
                    o.schema_json.is_some(),
                    "--format",
                    !is_inf && !is_cg && !is_cvt,
                ),
            ];
            if let Some(&(_, flag, _)) = rules.iter().find(|&&(set, _, ok)| set && !ok) {
                return Err(uerr(format!(
                    "{flag} is not supported with 'schema {name}'"
                )));
            }
        }
        Subcommand::Completions(None) => {
            return Err(uerr(
                "completions requires a shell argument (bash, zsh, fish, powershell, elvish)",
            ));
        }
        Subcommand::Serve => deny! {
            o.in_place || o.check || o.diff_preview => "--in-place/--check/--diff not supported with 'serve'";
            o.serve_stdio && o.serve_socket.is_some() => "--stdio and --socket cannot be combined";
            !o.serve_stdio && o.serve_socket.is_none() => "serve requires either --stdio or --socket PATH";
        },
        Subcommand::Mcp => deny! {
            o.in_place || o.check || o.diff_preview || o.follow || o.every_ns.is_some() || o.repl => "--in-place/--check/--diff/--follow/--every/--repl not supported with 'mcp'";
            o.serve_socket.is_some() => "--socket is not supported with 'mcp' (use stdio or --http ADDR)";
            o.serve_db.is_some() => "--db is not supported with 'mcp'";
            o.serve_stdio && o.serve_http.is_some() => "--stdio and --http cannot be combined";
        },
        Subcommand::Lsp => deny! {
            o.in_place || o.check || o.diff_preview || o.follow || o.repl || o.mcp => "--in-place/--check/--diff/--follow/--repl/--mcp not supported with 'lsp'";
            o.serve_socket.is_some() || o.serve_http.is_some() || o.serve_db.is_some() => "--socket/--http/--db not supported with 'lsp' (use --stdio)";
        },
        Subcommand::Repl => deny! {
            o.in_place || o.check || o.diff_preview || o.follow || o.every_ns.is_some() || o.mcp => "--in-place/--check/--diff/--follow/--every/--mcp not supported with 'repl'";
            o.files.len() > 1 => "repl accepts at most one initial FILE (use :load inside REPL to switch files)";
        },
        _ => {}
    }

    let is_serve_or_mcp = matches!(o.subcommand, Subcommand::Serve | Subcommand::Mcp);
    let is_stdio_subcmd = matches!(
        o.subcommand,
        Subcommand::Serve | Subcommand::Mcp | Subcommand::Lsp
    );
    deny! {
        o.subcommand != Subcommand::Serve && o.serve_db.is_some()
            => "--db requires 'serve'";
        o.subcommand != Subcommand::Mcp && o.serve_http.is_some()
            => "--http requires 'mcp'";
        !is_stdio_subcmd && (o.serve_stdio || o.serve_max_request_bytes.is_some())
            => "--stdio/--max-request-bytes require 'serve', 'mcp', or 'lsp'";
        !is_serve_or_mcp && (o.serve_socket.is_some() || o.serve_max_cache.is_some()
            || o.serve_conn_timeout.is_some() || o.serve_idle_timeout.is_some()
            || o.serve_request_timeout.is_some() || o.serve_max_conns.is_some())
            => "--socket/--max-cache/--conn-timeout/--idle-timeout/--request-timeout/--max-conns require 'serve' or 'mcp'";
        o.subcommand != Subcommand::Lsp && (o.lsp_no_formatting || o.lsp_max_doc_bytes.is_some() || o.lsp_max_docs.is_some())
            => "--no-formatting/--max-doc-bytes/--max-docs require 'lsp'";
        !o.follow && (o.follow_poll_ms.is_some() || o.from_start)
            => "--follow-poll-ms/--from-start require -F/--follow";
        !o.follow && o.every_ns.is_none() && o.follow_max_events.is_some()
            => "--follow-max-events requires -F/--follow or --every";
        o.every_ns.is_none() && (o.window_ns.is_some() || o.emit_empty || o.no_window_meta)
            => "--window/--emit-empty/--no-window-meta require --every";
        o.subcommand != Subcommand::Rewrite && (o.rewrite_html || !o.rewrite_rules.is_empty())
            => "--html and rewrite action flags require 'rewrite'";
        o.subcommand == Subcommand::Rewrite && !o.rewrite_html
            => "rewrite requires --html";
        !o.ignore_paths.is_empty() && o.subcommand != Subcommand::Diff
            => "--ignore-path is only supported with 'diff'";
        o.subcommand != Subcommand::Merge && (o.merge_diff3 || o.merge_base_label.is_some()
            || o.merge_ours_label.is_some() || o.merge_theirs_label.is_some()
            || o.merge_marker_size.is_some() || o.merge_favor.is_some() || o.merge_git
            || o.merge_install_git || o.merge_uninstall_git || o.merge_global
            || o.merge_repo_attributes || (o.merge_dry_run && o.subcommand != Subcommand::Pipeline) || o.merge_enable_xml
            || o.merge_enable_lua || o.merge_formats.is_some() || o.merge_driver_name.is_some()
            || o.merge_stury_bin.is_some())
            => "--diff3/--base-label/--ours-label/--theirs-label/--marker-size/--ours/--theirs/--git/--install-git/--uninstall-git/--global/--repo-attributes/--dry-run/--enable-xml/--enable-lua/--formats/--driver-name/--stury-bin are only supported with 'merge'";
        o.subcommand != Subcommand::Anonymize && (o.anon_key_env.is_some()
            || o.anon_key_file.is_some() || o.anon_secret_key.is_some()
            || o.anon_salt_key.is_some() || !o.anon_rules.is_empty()
            || o.anon_rules_file.is_some() || o.anon_per_field
            || o.anon_preserve_prefix.is_some() || o.anon_full_ip_space
            || o.anon_phone_full_hash || o.anon_per_entity_shift.is_some()
            || o.anon_detect || o.anon_detect_only || o.anon_emit_map
            || o.anon_report_file.is_some())
            => "--key-env/--key-file/--secret-key/--salt-key/--rule/--rules/--per-field/--preserve-prefix/--full-ip-space/--phone-full-hash/--per-entity-shift/--detect/--detect-only/--emit-map/--report-file are only supported with 'anonymize'";
        o.subcommand != Subcommand::Synth && (o.synth_sample.is_some()
            || o.synth_sketch.is_some() || o.synth_emit_sketch.is_some()
            || o.synth_include_kll || o.synth_include_categories
            || o.synth_rows.is_some() || o.synth_max_rows.is_some()
            || o.synth_max_output_bytes.is_some() || o.synth_max_array_len.is_some()
            || o.synth_max_map_entries.is_some() || o.synth_max_string_len.is_some()
            || o.synth_max_pattern_steps.is_some() || o.synth_max_ref_expansions.is_some()
            || o.synth_fallback_pattern.is_some())
            => "--sample/--sketch/--emit-sketch/--include-kll/--include-categories/--rows/--max-rows/--max-output-bytes/--max-array-len/--max-map-entries/--max-string-len/--max-pattern-steps/--max-ref-expansions/--fallback-pattern are only supported with 'synth'";
        !matches!(o.subcommand, Subcommand::Anonymize | Subcommand::Synth)
            && o.seed.is_some()
            => "--seed is only supported with 'anonymize' or 'synth'";
        o.canonical_jcs && o.to.is_some_and(|t| t != OutputFormat::Format(FormatId::Json))
            => "--canonical-jcs requires JSON output (--to json or --to json:jcs)";
        o.all_sheets && o.sheet.is_some() => "--all-sheets and --sheet cannot be combined";
        o.compress_level.is_some() && o.compress.is_none() => "--compress-level requires --compress";
        o.compress.is_some() && (o.writes_in_place() || o.check || o.diff_preview)
            => "--compress cannot be combined with --in-place, --atomic, --check, or --diff";
        o.schema_dtd && o.subcommand != Subcommand::Validate
            => "--dtd is only supported with 'check'/'validate'";
        o.schema_draft.is_some() && !matches!(o.subcommand, Subcommand::Validate | Subcommand::Schema(Some(_)))
            => "--schema-draft requires 'check --schema' or 'schema'";
        o.proto_message.is_some()
            && o.proto_file.is_none()
            && o.schema_path.is_none()
            && !matches!(o.subcommand, Subcommand::Schema(Some(_)))
            => "--proto-message requires --proto <FILE>, --schema <FILE>, or 'schema'";
        o.md_view.is_some() && !matches!(o.subcommand, Subcommand::Query | Subcommand::Fmt)
            => "--md-view is only supported with query or 'fmt'";
        o.md_view.is_some() && matches!(o.lang, QueryLang::XPath | QueryLang::Css)
            => "--md-view cannot be combined with --xpath or --css";
        o.md_view.is_some_and(|v| v != stury::formats::markdown::MarkdownView::Tables)
            && (o.sheet.is_some() || o.all_sheets)
            && o.with_tables.is_empty()
            => "--sheet/--all-sheets with --md-view requires '--md-view tables'";
    }

    let is_non_streamable_container = |f: FormatId| {
        matches!(
            f,
            FormatId::Parquet
                | FormatId::Orc
                | FormatId::ArrowIpc
                | FormatId::Avro
                | FormatId::Sty
                | FormatId::Xlsx
                | FormatId::Ods
                | FormatId::Sqlite
                | FormatId::Protobuf
        )
    };

    if let Some(every_ns) = o.every_ns {
        deny! {
            o.subcommand != Subcommand::Query => "--every cannot be combined with subcommands";
            o.slurp || o.null_input || o.stream || o.in_place || o.check || o.diff_preview
                => "--every cannot be combined with --slurp, --null-input, --stream, --in-place, --check, or --diff";
            o.files.len() > 1 && o.files.iter().any(|p| p == "-")
                => "--every cannot mix stdin ('-') with named files";
        }
        if let Some(window_ns) = o.window_ns {
            #[cfg(not(target_family = "wasm"))]
            let max_panes = crate::cli::follow_window::MAX_PANES as u64;
            #[cfg(target_family = "wasm")]
            let max_panes = 360u64;
            deny! {
                window_ns < every_ns => "--window must be >= --every";
                !window_ns.is_multiple_of(every_ns) => "--window must be an integer multiple of --every";
                (window_ns / every_ns) > max_panes
                    => "--window/--every pane count exceeds maximum (360)";
            }
        }
        if let Some(OutputFormat::Format(f)) = o.to
            && is_non_streamable_container(f)
        {
            return Err(uerr(format!(
                "--every does not support non-streamable/container binary output format '{}'",
                f.name()
            )));
        }
        if !o.follow
            && o.files.is_empty()
            && o.filter_file.is_none()
            && let Some(ref f) = o.filter
        {
            let p = Path::new(f);
            let looks_like_path = !p.is_dir()
                && !f.starts_with('.')
                && (f.contains('/')
                    || f.contains('\\')
                    || crate::cli::io::detect_format_from_path(Some(f)).is_some()
                    || f.ends_with(".log")
                    || f.ends_with(".txt"));
            if o.lang.default_identity().is_some() && (p.is_file() || looks_like_path) {
                o.files.push(f.clone());
                o.filter = None;
            }
        }
    }

    if o.follow {
        deny! {
            o.subcommand != Subcommand::Query => "--follow cannot be combined with subcommands";
            o.slurp || o.null_input || o.stream || o.in_place || o.check || o.diff_preview
                => "--follow cannot be combined with --slurp, --null-input, --stream, --in-place, --check, or --diff";
        }
        if let Some(OutputFormat::Format(f)) = o.to
            && is_non_streamable_container(f)
        {
            return Err(uerr(format!(
                "--follow does not support non-streamable/container binary output format '{}'",
                f.name()
            )));
        }
        if o.files.is_empty()
            && o.filter_file.is_none()
            && let Some(ref f) = o.filter
        {
            deny! { f == "-" => "--follow follows named files, not stdin ('-')"; }
            let p = Path::new(f);
            let looks_like_path = !p.is_dir()
                && !f.starts_with('.')
                && (f.contains('/')
                    || f.contains('\\')
                    || crate::cli::io::detect_format_from_path(Some(f)).is_some()
                    || f.ends_with(".log")
                    || f.ends_with(".txt"));
            if o.lang.default_identity().is_some() && (p.is_file() || looks_like_path) {
                o.files.push(f.clone());
                o.filter = None;
            }
        }
        deny! {
            o.files.is_empty() => "--follow requires at least one file path";
            o.files.iter().any(|p| p == "-") => "--follow follows named files, not stdin ('-')";
        }
    }

    let is_schema = matches!(o.subcommand, Subcommand::Schema(Some(_)));
    let has_sf = o.schema_dialect.is_some()
        || o.schema_two_pass
        || o.schema_mode.is_some()
        || o.schema_table.is_some()
        || o.schema_target.is_some()
        || o.schema_name.is_some()
        || o.schema_serde.is_some()
        || o.schema_python_style.is_some();
    let is_idx_create = matches!(
        o.subcommand,
        Subcommand::Db(Some(DbSubcmd::Index(Some(DbIndexSubcmd::Create))))
    );
    deny! {
        o.schema_path.is_some()
            && !matches!(o.subcommand, Subcommand::Validate | Subcommand::Lsp | Subcommand::Anonymize | Subcommand::Synth)
            => "--schema is only supported with 'check'/'validate', 'lsp', 'anonymize', or 'synth'";
        !is_schema && has_sf => "schema option requires 'stury schema <subcmd>'";
        o.schema_json.is_some()
            && !(is_schema || (o.subcommand == Subcommand::Validate && o.schema_path.is_some()))
            => "--format requires 'check --schema' or 'schema'";
        o.budget_bytes.is_some() && !matches!(o.subcommand, Subcommand::Db(Some(DbSubcmd::Compact)) | Subcommand::Outline) => "--budget/--budget-bytes is only supported with 'outline' or 'db compact'";
        (o.search_limit.is_some() || o.search_require_all) && !matches!(o.subcommand, Subcommand::Db(Some(DbSubcmd::Search))) => "--limit/--require-all are only supported with 'db search'";
        o.budget_tokens.is_some() && o.subcommand != Subcommand::Outline => "--budget-tokens is only supported with 'outline'";
        o.outline_json && o.subcommand != Subcommand::Outline => "--json is only supported with 'outline'";
        o.outline_path_style.is_some() && o.subcommand != Subcommand::Outline => "--path-style is only supported with 'outline'";
        (o.atomic || o.verify_schema.is_some() || o.verify_query.is_some() || o.verify_lang.is_some())
            && !matches!(o.subcommand, Subcommand::Edit | Subcommand::Patch)
            => "--atomic/--verify-schema/--verify-query/--verify-lang require 'edit' or 'patch'";
        o.verify_lang.is_some() && o.verify_query.is_none() => "--verify-lang requires --verify-query";
        o.atomic && o.check => "--atomic and --check cannot be combined";
        o.atomic && o.output_file.is_some() => "--atomic and --output cannot be combined";
        !is_idx_create && (!o.index_cols.is_empty() || o.index_kind.is_some() || !o.index_weights.is_empty())
            => "--cols/--unique/--secondary/--search/--weights are only supported with 'db index create'";
        !o.index_weights.is_empty() && o.index_kind != Some(DbIndexKindArg::Search) => "--weights is only supported with 'db index create --search'";
    }
    if let Some(OutputFormat::Format(fmt @ (FormatId::Ndjson | FormatId::Rfc7464))) = o.to
        && (o.tab || o.explicit_indent.is_some_and(|n| n > 0))
    {
        return Err(uerr(format!(
            "--to {} cannot be combined with --tab or --indent > 0",
            fmt.name()
        )));
    }
    conflicts! {
        o.baseline.is_some() && o.update_baseline.is_some() => ("--baseline", "--update-baseline");
        o.no_config && o.config_file.is_some() => ("--no-config", "--config");
        o.emit_merge_patch && o.emit_patch => ("--emit-merge-patch", "--emit-patch");
    }
    deny! {
        o.xinclude_base.is_some() && !o.xinclude => "--xinclude-base requires --xinclude";
        o.xinclude && matches!(
            o.subcommand,
            Subcommand::Edit
                | Subcommand::Patch
                | Subcommand::Diff
                | Subcommand::Merge
                | Subcommand::Inspect
                | Subcommand::Config(_)
        ) => "--xinclude is not supported with 'edit', 'patch', 'diff', 'merge', 'inspect', or 'config'";
        o.emit_merge_patch && o.subcommand != Subcommand::Diff => "--emit-merge-patch is only supported with 'diff'";
    }

    if o.merge_patch.is_some() {
        deny! {
            !matches!(o.subcommand, Subcommand::Edit | Subcommand::Patch) => "--merge-patch is only supported with 'edit' or 'patch'";
            o.filter_file.is_some() => "--merge-patch cannot be combined with -f/--from-file";
        }
        // If a positional FILE appeared before `--merge-patch`, treat it as an input file.
        if let Some(f) = o.filter.take() {
            o.files.insert(0, f);
        }
    }
    if o.each {
        let needs_no_filename = !o.no_filename
            && match o.to {
                Some(OutputFormat::Table | OutputFormat::Markdown) => true,
                Some(OutputFormat::Format(f)) => {
                    crate::cli::io::is_binary_format(f)
                        || matches!(f, FormatId::Csv | FormatId::Tsv)
                }
                _ => false,
            };
        deny! {
            o.subcommand != Subcommand::Query => "--each is only supported in query mode";
            needs_no_filename => "--each with binary, CSV/TSV, table, or markdown output requires --no-filename";
        }
    }
    if !o.partition_by.is_empty() {
        deny! {
            o.subcommand != Subcommand::Query => "--partition-by is only supported in query mode";
            o.lang != QueryLang::Sql => "--partition-by is only supported with --sql";
            o.compress.is_some() => "--partition-by cannot be combined with --compress";
            o.in_place => "--partition-by cannot be combined with --in-place";
            o.check => "--partition-by cannot be combined with --check";
            o.each => "--partition-by cannot be combined with --each";
            o.stream => "--partition-by cannot be combined with --stream";
            o.follow || o.every_ns.is_some() => "--partition-by cannot be combined with --follow";
        }
        let mut seen = Vec::with_capacity(o.partition_by.len());
        for col in &o.partition_by {
            let low = col.to_ascii_lowercase();
            if seen.contains(&low) {
                return Err(uerr(format!("duplicate column '{col}' in --partition-by")));
            }
            seen.push(low);
        }
        match o.to {
            Some(OutputFormat::Format(FormatId::Parquet | FormatId::ArrowIpc)) => {}
            Some(other) => {
                let name = match other {
                    OutputFormat::Format(f) => f.name(),
                    OutputFormat::Raw => "raw",
                    OutputFormat::Table => "table",
                    OutputFormat::Markdown => "markdown",
                };
                return Err(uerr(format!(
                    "--partition-by only supports '--to parquet' or '--to arrow' (got '--to {name}')"
                )));
            }
            None => {
                return Err(uerr(
                    "--partition-by requires '--to parquet' or '--to arrow'",
                ));
            }
        }
        match o.output_file.as_deref() {
            None | Some("-") => {
                return Err(uerr(
                    "--partition-by requires '-o <dir>' (cannot write partitioned output to stdout)",
                ));
            }
            Some(_) => {}
        }
    }
    if o.seq {
        o.from.get_or_insert(FormatId::Rfc7464);
        o.to.get_or_insert(OutputFormat::Format(FormatId::Rfc7464));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::args::OutputCodec;

    #[test]
    fn validate_rejects_atomic_compress_follow_container_and_xinclude_diff_merge() {
        // --atomic + --compress must be rejected.
        let mut o = CliOptions {
            subcommand: Subcommand::Edit,
            atomic: true,
            compress: Some(OutputCodec::Gzip),
            ..CliOptions::default()
        };
        let e = validate_option_matrix(&mut o).expect_err("--atomic + --compress must fail");
        assert!(e.message.contains("--compress"), "{}", e.message);

        // --follow + container format (--to parquet) must be rejected.
        let mut f = CliOptions {
            follow: true,
            to: Some(OutputFormat::Format(FormatId::Parquet)),
            files: vec!["events.ndjson".into()],
            ..CliOptions::default()
        };
        let ef = validate_option_matrix(&mut f).expect_err("--follow --to parquet must fail");
        assert!(ef.message.contains("--follow"), "{}", ef.message);

        // --xinclude on diff and merge must be rejected.
        for sub in [Subcommand::Diff, Subcommand::Merge] {
            let mut x = CliOptions {
                subcommand: sub,
                xinclude: true,
                ..CliOptions::default()
            };
            let ex =
                validate_option_matrix(&mut x).expect_err("--xinclude must fail on diff/merge");
            assert!(ex.message.contains("--xinclude"), "{}", ex.message);
        }
    }
}
