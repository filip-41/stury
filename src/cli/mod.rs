//! Thin `lexopt`-powered CLI shell routing queries, validation, inspection, formatting,
//! diff/merge, and lossless edits into `stury`.

pub(crate) mod anonymize;
pub(crate) mod args;
pub(crate) mod baseline;
#[cfg_attr(target_family = "wasm", allow(dead_code))]
pub(crate) mod cancel;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod completions;
pub(crate) mod config;
pub(crate) mod db;
pub(crate) mod diag;
#[cfg_attr(target_family = "wasm", allow(dead_code))]
pub(crate) mod edit;
#[cfg_attr(target_family = "wasm", allow(dead_code))]
pub(crate) mod eval;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod follow;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod follow_window;
pub(crate) mod glob;
pub(crate) mod highlight;
pub(crate) mod input;
pub(crate) mod inspect;
#[cfg_attr(target_family = "wasm", allow(dead_code))]
pub(crate) mod io;
pub(crate) mod jail;
pub(crate) mod jq;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod jsonrpc;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod line_edit;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod lsp;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod merge_git;
pub(crate) mod nav_peg;
pub(crate) mod out;
pub(crate) mod outline;
pub(crate) mod partition_write;
pub(crate) mod pipeline;
pub(crate) mod quarantine;
pub(crate) mod render;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod repl;
pub(crate) mod report_ci;
pub(crate) mod rewrite;
pub(crate) mod schema;
#[cfg(not(target_family = "wasm"))]
pub(crate) mod serve;
pub(crate) mod sq;
pub(crate) mod sql;
pub(crate) mod subcmd;
pub(crate) mod synth;
pub(crate) mod table;
pub(crate) mod transform;
pub(crate) mod walk;
pub(crate) mod xinclude;

#[cfg(target_family = "wasm")]
pub(crate) fn wasm_unsupported(feature: &str) -> diag::CliError {
    diag::CliError::usage(format!(
        "stury: '{feature}' is not supported in WebAssembly/WASI builds"
    ))
}

use std::io::{self as stdio, Write};

use stury::{VERSION, kern};

use args::{CliOptions, ColorMode, OutputFormat, QueryLang, Subcommand};
use diag::{CliError, EXIT_OK, print_error};

/// Terminal outcome returned by [`run`] so `main` can map `BrokenPipe` cleanly to Unix `SIGPIPE`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RunExit {
    Code(u8),
    BrokenPipe,
}

pub(crate) fn write_stdout_str(s: &str) -> RunExit {
    let mut out = stdio::stdout().lock();
    match out.write_all(s.as_bytes()).and_then(|()| out.flush()) {
        Ok(()) => RunExit::Code(EXIT_OK),
        Err(e) if e.kind() == stdio::ErrorKind::BrokenPipe => RunExit::BrokenPipe,
        Err(e) => {
            let _ = writeln!(stdio::stderr().lock(), "stury: write failed: {e}");
            RunExit::Code(diag::EXIT_RUNTIME)
        }
    }
}

fn run_edit_dispatch(o: &CliOptions, cfg: Option<&config::ProjectConfig>) -> input::Res {
    if o.merge_patch.is_some() {
        return edit::run_merge_patch(o, cfg);
    }
    let (script, lbl) = edit::validate_edit_lang(o)?;
    if edit::is_sq_edit_script(o, &script) {
        sq::run_edit_sq(o, &script, &lbl, cfg)
    } else {
        edit::run_edit_cst_ops(o, &script, cfg)
    }
}

fn run_query(o: &CliOptions, cfg: Option<&config::ProjectConfig>) -> input::Res {
    if o.follow || o.every_ns.is_some() {
        #[cfg(not(target_family = "wasm"))]
        return follow::run_follow(o);
        #[cfg(target_family = "wasm")]
        return Err(wasm_unsupported("--follow / --every"));
    }
    if o.in_place || o.check {
        return run_edit_dispatch(o, cfg);
    }
    if o.each && !o.files.is_empty() {
        let mut worst = EXIT_OK;
        let color = out::resolve_stdout_color(o, false);
        for (idx, fp) in o.files.iter().enumerate() {
            cancel::check_cancelled()?;
            let mut sub = o.clone();
            sub.files = vec![fp.clone()];
            sub.each = false;
            sub.each_append_output = idx > 0;
            if !o.no_filename {
                sub.each_line_prefix = Some(if color {
                    format!("\x1b[35m{fp}\x1b[0m:")
                } else {
                    format!("{fp}:")
                });
            }
            match run_query(&sub, cfg)? {
                RunExit::BrokenPipe => return Ok(RunExit::BrokenPipe),
                RunExit::Code(code) if code != EXIT_OK => {
                    worst = worst.max(code);
                }
                RunExit::Code(_) => {}
            }
        }
        return Ok(RunExit::Code(worst));
    }
    if let Some(OutputFormat::Format(out_f)) = o.to {
        out::check_binary_stdout_tty(o, out_f)?;
    }
    if o.lang == QueryLang::Jq
        && let Some(dir) = o.files.iter().find(|f| db::is_dbsty_dir(f))
    {
        return Err(CliError::usage(format!(
            "stury: {dir}: --jq does not read .dbsty/ database directories directly"
        ))
        .with_hint(
            "use --sql 'SELECT ... FROM <table>' or pipe 'stury db export <DB_DIR> <TABLE>' into 'stury --jq'",
        ));
    }
    if o.stream {
        if o.lang != QueryLang::Jq {
            return Err(CliError::usage(format!(
                "stury: --stream requires --jq (cannot be used with --{})",
                o.lang.name()
            )));
        }
        if !o.raw_input {
            return jq::run_json_stream(o);
        }
    }
    match o.lang {
        QueryLang::Sq => sq::run_sq(o, cfg),
        QueryLang::Jq => jq::run_jq(o, cfg),
        QueryLang::Sql => sql::run_sql(o, cfg),
        QueryLang::JsonPath | QueryLang::XPath | QueryLang::Css => nav_peg::run_nav(o, cfg),
        QueryLang::Peg => nav_peg::run_peg(o, cfg),
    }
}

pub(crate) fn run() -> RunExit {
    cancel::install_signal_handler();

    let mut opts = match args::parse_args_raw() {
        Ok(o) => o,
        Err(e) => {
            print_error(&e, ColorMode::Auto);
            return RunExit::Code(e.exit_code);
        }
    };

    if opts.show_version {
        let msg = format!("stury {VERSION} (isa={})\n", kern::detect_tier().as_str());
        return write_stdout_str(&msg);
    }
    if let Subcommand::Help(topic) = opts.subcommand {
        return write_stdout_str(args::subcommand_help(topic));
    }

    let cfg = match config::discover_and_load(&opts) {
        Ok(c) => c,
        Err(e) => {
            print_error(&e, opts.color);
            return RunExit::Code(e.exit_code);
        }
    };
    if let Some(ref c) = cfg {
        config::apply_config_to_options(&mut opts, c);
    }
    if let Err(e) = args::validate_option_matrix(&mut opts) {
        print_error(&e, opts.color);
        return RunExit::Code(e.exit_code);
    }
    if opts.explain_config {
        config::explain_config_header(cfg.as_ref());
    }
    if let Err(e) = walk::resolve_input_files(&mut opts, cfg.as_ref()) {
        print_error(&e, opts.color);
        return RunExit::Code(e.exit_code);
    }

    let res = match opts.subcommand {
        Subcommand::Help(_) => unreachable!("handled above"),
        Subcommand::Config(sub) => config::run_config(&opts, sub, cfg.as_ref()),
        Subcommand::Validate => {
            if opts.schema_path.is_some()
                || opts.schema_dtd
                || cfg
                    .as_ref()
                    .is_some_and(config::ProjectConfig::has_any_rule_schema)
                    && !((opts.filter_file.is_some() || opts.explicit_lang)
                        && opts.lang == QueryLang::Sq)
            {
                schema::run_check_schema(&opts, cfg.as_ref())
            } else if (opts.filter_file.is_some() || opts.explicit_lang)
                && opts.lang == QueryLang::Sq
            {
                sq::run_check_sq(&opts, cfg.as_ref())
            } else {
                input::run_validate(&opts, cfg.as_ref())
            }
        }
        Subcommand::Edit => run_edit_dispatch(&opts, cfg.as_ref()),
        Subcommand::Patch => edit::run_patch(&opts, cfg.as_ref()),
        Subcommand::Rewrite => rewrite::run_rewrite(&opts),
        Subcommand::Fmt => subcmd::run_fmt(&opts, cfg.as_ref()),
        Subcommand::Diff => subcmd::run_diff(&opts),
        Subcommand::Merge => subcmd::run_merge(&opts),
        Subcommand::Inspect => inspect::run_inspect(&opts, cfg.as_ref()),
        Subcommand::Outline => outline::run_outline(&opts, cfg.as_ref()),
        Subcommand::Anonymize => anonymize::run_anonymize(&opts),
        Subcommand::Synth => synth::run_synth(&opts),
        Subcommand::Pipeline => pipeline::run_pipeline(&opts, cfg.as_ref()),
        Subcommand::Db(Some(db_sub)) => db::run_db(&opts, db_sub),
        Subcommand::Db(None) => unreachable!("validated in args::validate_option_matrix"),
        Subcommand::Schema(Some(schema_sub)) => schema::run_schema(&opts, schema_sub),
        Subcommand::Schema(None) => unreachable!("validated in args::validate_option_matrix"),
        #[cfg(not(target_family = "wasm"))]
        Subcommand::Completions(Some(shell)) => completions::run_completions(&opts, shell),
        #[cfg(target_family = "wasm")]
        Subcommand::Completions(Some(_)) => Err(wasm_unsupported("completions")),
        Subcommand::Completions(None) => unreachable!("validated in args::validate_option_matrix"),
        #[cfg(not(target_family = "wasm"))]
        Subcommand::Repl => repl::run_repl(&opts),
        #[cfg(target_family = "wasm")]
        Subcommand::Repl => Err(wasm_unsupported("repl")),
        #[cfg(not(target_family = "wasm"))]
        Subcommand::Serve => serve::run_serve(&opts),
        #[cfg(target_family = "wasm")]
        Subcommand::Serve => Err(wasm_unsupported("serve")),
        #[cfg(not(target_family = "wasm"))]
        Subcommand::Mcp => serve::run_mcp(&opts),
        #[cfg(target_family = "wasm")]
        Subcommand::Mcp => Err(wasm_unsupported("mcp")),
        #[cfg(not(target_family = "wasm"))]
        Subcommand::Lsp => lsp::run_lsp(&opts),
        #[cfg(target_family = "wasm")]
        Subcommand::Lsp => Err(wasm_unsupported("lsp")),
        Subcommand::Query => run_query(&opts, cfg.as_ref()),
    };

    match res {
        Ok(exit) => exit,
        Err(mut e) => {
            if !opts.redact.is_empty() {
                e.snippet = None;
            }
            if opts.no_filename {
                e.message = strip_diag_filename(&e.message, &opts.files);
            }
            print_error(&e, opts.color);
            RunExit::Code(e.exit_code)
        }
    }
}

pub(crate) fn strip_diag_filename(msg: &str, files: &[String]) -> String {
    let Some(rest) = msg.strip_prefix("stury: ") else {
        return msg.to_owned();
    };
    for fp in files.iter().map(String::as_str).chain(["<stdin>"]) {
        if let Some(after) = rest.strip_prefix(fp) {
            if let Some(tail) = after.strip_prefix(": ") {
                return format!("stury: {tail}");
            }
            if let Some(after_colon) = after.strip_prefix(':') {
                let mut parts = after_colon.splitn(3, ':');
                if let (Some(a), Some(b)) = (parts.next(), parts.next())
                    && !a.is_empty()
                    && a.bytes().all(|c| c.is_ascii_digit())
                {
                    if let Some(rest2) = parts.next()
                        && !b.is_empty()
                        && b.bytes().all(|c| c.is_ascii_digit())
                    {
                        return format!("stury: {a}:{b}:{rest2}");
                    }
                    return format!("stury: {a}:{b}");
                }
            }
        }
    }
    msg.to_owned()
}

#[cfg(test)]
pub(crate) mod test_util {
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};

    use super::RunExit;
    use super::args::{CliOptions, parse_args_from};
    use super::diag::CliError;

    pub(crate) struct TempDir(pub(crate) PathBuf);

    impl TempDir {
        pub(crate) fn new(tag: &str) -> Self {
            static SEQ: AtomicU64 = AtomicU64::new(0);
            let dir = std::env::temp_dir().join(format!(
                "stury-cli-test-{tag}-{}-{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).expect("create temp test dir");
            Self(dir)
        }

        pub(crate) fn write(&self, rel: &str, content: impl AsRef<[u8]>) -> PathBuf {
            let p = self.0.join(rel);
            if let Some(parent) = p.parent() {
                std::fs::create_dir_all(parent).expect("create parent dir");
            }
            std::fs::write(&p, content).expect("write test fixture");
            p
        }

        pub(crate) fn path_str(&self, rel: &str) -> String {
            self.0.join(rel).to_string_lossy().into_owned()
        }
    }

    impl std::ops::Deref for TempDir {
        type Target = Path;
        fn deref(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    pub(crate) fn parse_cli_res(args: &[&str]) -> Result<CliOptions, CliError> {
        parse_args_from(lexopt::Parser::from_args(args.iter().copied()))
    }

    pub(crate) fn parse_cli(args: &[&str]) -> CliOptions {
        parse_cli_res(args).expect("valid CLI args")
    }

    pub(crate) const fn exit_code(r: RunExit) -> u8 {
        match r {
            RunExit::Code(c) => c,
            RunExit::BrokenPipe => 255,
        }
    }
}
