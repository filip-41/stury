//! `lexopt` CLI flag and positional argument parser.

#![forbid(unsafe_code)]

use std::ffi::OsString;
use std::path::Path;

use lexopt::prelude::*;
use stury::formats::xml::XmlMixedMode;
use stury::formats::yaml::YamlSchema;
use stury::io::{OutputCodec, StreamEncoding};
use stury::lang::did_you_mean;
use stury::lang::sq::ShadowingPolicy as SP;
use stury::model::format::{CapFlags, FormatId};
use stury::model::write::BinaryFormat as BF;
use stury::ops::diff::MergeFavor;
use stury::ops::schema::{PythonStyle as PS, SchemaDialect};

use super::help::{
    HELP_TOPICS, HelpTopic, parse_db_help_topic, parse_help_topic, parse_schema_help_topic,
};
use super::{
    ArgBinding, CONFIG_SUBCMDS, CliDupsPolicy as DP, CliFactsPolicy as FP, CliOptions,
    ColorMode as CM, ConfigSubcmd, DB_INDEX_SUBCMDS, DB_SUBCMDS, DbIndexKindArg, DbIndexSubcmd,
    DbSubcmd, KNOWN_FLAGS, KNOWN_FORMATS, MergeStrategyArg as MS, OutputFormat, QueryLang,
    ReportFormat, RewriteAction, RewriteContentKind, RewriteRule, SCHEMA_SUBCMDS, SchemaSubcmd,
    Subcommand, WithSpec, uerr, validate_shell_or_err,
};
use crate::cli::diag::CliError;

fn os_str(os: OsString, ctx: &str) -> Result<String, CliError> {
    os.into_string()
        .map_err(|_| uerr(format!("{ctx}: invalid UTF-8 argument")))
}

fn next_val(p: &mut lexopt::Parser, flag: &str) -> Result<String, CliError> {
    os_str(p.value().map_err(|e| uerr(format!("{flag}: {e}")))?, flag)
}

fn hint_suffix(got: &str, candidates: &[&str], pfx: &str) -> String {
    did_you_mean(got, candidates.iter().copied())
        .map(|s| format!(" (did you mean '{pfx}{s}'?)"))
        .unwrap_or_default()
}

fn unknown_err(kind: &str, got: &str, candidates: &[&str], pfx: &str) -> CliError {
    uerr(format!(
        "{kind} '{got}'{}",
        hint_suffix(got, candidates, pfx)
    ))
}

fn parse_ascii(p: &mut lexopt::Parser, flag: &str) -> Result<u8, CliError> {
    let raw = next_val(p, flag)?;
    match raw.as_str() {
        "\\t" | "tab" => Ok(b'\t'),
        _ if raw.len() == 1 => Ok(raw.as_bytes()[0]),
        _ => Err(uerr(format!(
            "{flag}: expected single ASCII byte, got '{raw}'"
        ))),
    }
}

fn parse_pos<T: core::str::FromStr + PartialEq + From<u8>>(
    p: &mut lexopt::Parser,
    flag: &str,
) -> Result<T, CliError> {
    let raw = next_val(p, flag)?;
    let v: T = raw
        .parse()
        .map_err(|_| uerr(format!("{flag}: expected positive integer, got '{raw}'")))?;
    if v == T::from(0) {
        return Err(uerr(format!("{flag}: must be >= 1, got 0")));
    }
    Ok(v)
}

fn parse_nonneg<T: core::str::FromStr>(p: &mut lexopt::Parser, flag: &str) -> Result<T, CliError> {
    let raw = next_val(p, flag)?;
    raw.parse().map_err(|_| {
        uerr(format!(
            "{flag}: expected non-negative integer, got '{raw}'"
        ))
    })
}

fn parse_csv_cols(
    p: &mut lexopt::Parser,
    flag: &str,
    dst: &mut Vec<String>,
) -> Result<(), CliError> {
    let raw = next_val(p, flag)?;
    let mut cols = Vec::new();
    for part in raw.split(',') {
        let trimmed = part.trim();
        if trimmed.is_empty() {
            return Err(uerr(format!(
                "{flag} expects non-empty column name(s), got '{raw}'"
            )));
        }
        cols.push(trimmed.to_owned());
    }
    dst.extend(cols);
    Ok(())
}

fn parse_content_arg(raw: String) -> (String, RewriteContentKind) {
    if let Some(s) = raw.strip_prefix("text:") {
        (s.to_owned(), RewriteContentKind::Text)
    } else if let Some(s) = raw.strip_prefix("html:") {
        (s.to_owned(), RewriteContentKind::Html)
    } else {
        (raw, RewriteContentKind::Html)
    }
}

fn parse_yaml_schema(raw: &str) -> Result<YamlSchema, CliError> {
    match raw.to_ascii_lowercase().as_str() {
        "core" | "1.2" | "yaml12" => Ok(YamlSchema::Core),
        "json" => Ok(YamlSchema::Json),
        "failsafe" => Ok(YamlSchema::Failsafe),
        "1.1" | "yaml11" | "yaml-1.1" => Ok(YamlSchema::Yaml11),
        _ => Err(uerr(format!(
            "invalid YAML schema '{raw}' (expected core, json, failsafe, or 1.1)"
        ))),
    }
}

fn parse_schema_draft(raw: &str) -> Result<SchemaDialect, CliError> {
    match raw.to_ascii_lowercase().as_str() {
        "4" | "04" | "draft-04" | "draft4" => Ok(SchemaDialect::JsonDraft04),
        "6" | "06" | "draft-06" | "draft6" => Ok(SchemaDialect::JsonDraft06),
        "7" | "07" | "draft-07" | "draft7" => Ok(SchemaDialect::JsonDraft07),
        "2019-09" | "201909" | "draft-2019-09" => Ok(SchemaDialect::JsonDraft201909),
        "2020-12" | "202012" | "draft-2020-12" => Ok(SchemaDialect::JsonDraft202012),
        _ => Err(uerr(format!(
            "--schema-draft: expected 4, 6, 7, 2019-09, or 2020-12, got '{raw}'"
        ))),
    }
}

fn parse_pattern(p: &mut lexopt::Parser, flag: &str) -> Result<String, CliError> {
    let pat = next_val(p, flag)?;
    if pat.is_empty() {
        return Err(uerr(format!("{flag} takes a non-empty pattern")));
    }
    Ok(pat)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ArgsMode {
    None,
    Strings,
    Json,
}

fn drain_pos(p: &mut lexopt::Parser, mode: ArgsMode, o: &mut CliOptions) -> Result<(), CliError> {
    let (flag, dst) = match mode {
        ArgsMode::Strings => ("--args", &mut o.positional_args),
        ArgsMode::Json => ("--jsonargs", &mut o.positional_jsonargs),
        ArgsMode::None => return Ok(()),
    };
    if let Ok(raw) = p.raw_args() {
        for item in raw {
            dst.push(os_str(item, flag)?);
        }
    }
    Ok(())
}

fn parse_with(raw: &str) -> Result<WithSpec, CliError> {
    let (name, rest) = raw
        .split_once('=')
        .ok_or_else(|| uerr(format!("--with expects NAME=[FORMAT:]PATH, got '{raw}'")))?;
    if name.is_empty() || rest.is_empty() {
        return Err(uerr("--with name and path cannot be empty"));
    }
    let (format, path) = if let Some((pfx, tail)) = rest.split_once(':')
        && pfx.len() > 1
        && !tail.is_empty()
        && let Some(f) = FormatId::from_name(pfx)
    {
        (Some(f), tail)
    } else {
        (None, rest)
    };
    Ok(WithSpec {
        name: name.into(),
        format,
        path: path.into(),
    })
}

fn parse_fmt(raw: &str, flag: &str, caps: CapFlags) -> Result<FormatId, CliError> {
    let Some(f) = FormatId::from_name(raw) else {
        let hint = hint_suffix(&raw.to_ascii_lowercase(), KNOWN_FORMATS, "");
        return Err(uerr(format!("unknown {flag} format '{raw}'{hint}")));
    };
    if !f.caps().flags.intersects(caps) {
        return Err(uerr(format!("format '{flag} {raw}' is not supported")));
    }
    Ok(f)
}

fn set_lang(o: &mut CliOptions, l: QueryLang) -> Result<(), CliError> {
    if o.explicit_lang && o.lang != l {
        return Err(uerr(format!(
            "conflicting query language flags (--{} and --{})",
            o.lang.name(),
            l.name()
        )));
    }
    o.lang = l;
    o.explicit_lang = true;
    o.cli_set.lang = true;
    Ok(())
}

fn lang_from_name(s: &str) -> Option<QueryLang> {
    match s {
        "sq" => Some(QueryLang::Sq),
        "jq" => Some(QueryLang::Jq),
        "sql" => Some(QueryLang::Sql),
        "jsonpath" | "jp" => Some(QueryLang::JsonPath),
        "xpath" | "xp" => Some(QueryLang::XPath),
        "css" => Some(QueryLang::Css),
        "peg" => Some(QueryLang::Peg),
        _ => None,
    }
}

enum PosFlow {
    Continue,
    Break,
    Return,
}

fn handle_positional(
    s: String,
    p: &mut lexopt::Parser,
    o: &mut CliOptions,
    seen_pos: &mut bool,
    config_sub_set: &mut bool,
    amode: ArgsMode,
) -> Result<PosFlow, CliError> {
    if !*seen_pos
        && o.filter_file.is_none()
        && !o.explicit_lang
        && o.filter.is_none()
        && amode == ArgsMode::None
    {
        if s == "help" {
            let reject_extra = |extra: lexopt::Arg| -> Result<(), CliError> {
                match extra {
                    Short('h') | Long("help") => Ok(()),
                    Value(v) => {
                        let txt = os_str(v, "help")?;
                        Err(uerr(format!("unexpected argument '{txt}' in help command")))
                    }
                    Short(c) => Err(uerr(format!("invalid option '-{c}' in help command"))),
                    Long(l) => Err(uerr(format!("invalid option '--{l}' in help command"))),
                }
            };
            let topic = match p.next().map_err(uerr)? {
                Some(Value(v)) => {
                    let t = os_str(v, "help")?;
                    let first = parse_help_topic(&t)
                        .ok_or_else(|| unknown_err("unknown help topic", &t, HELP_TOPICS, ""))?;
                    let resolved = if let Some(arg2) = p.next().map_err(uerr)? {
                        if matches!(first, HelpTopic::Db | HelpTopic::Schema)
                            && let Value(sub_v) = arg2
                        {
                            let st = os_str(sub_v, "help")?;
                            let sub = match first {
                                HelpTopic::Db => parse_db_help_topic(&st).ok_or_else(|| {
                                    unknown_err("unknown db subcommand", &st, DB_SUBCMDS, "")
                                })?,
                                HelpTopic::Schema => {
                                    parse_schema_help_topic(&st).ok_or_else(|| {
                                        unknown_err(
                                            "unknown schema subcommand",
                                            &st,
                                            SCHEMA_SUBCMDS,
                                            "",
                                        )
                                    })?
                                }
                                _ => unreachable!(),
                            };
                            if let Some(arg3) = p.next().map_err(uerr)? {
                                if sub == HelpTopic::DbIndex
                                    && let Value(idx_v) = arg3
                                {
                                    let idx_s = os_str(idx_v, "help")?;
                                    if !DB_INDEX_SUBCMDS.contains(&idx_s.as_str()) {
                                        return Err(unknown_err(
                                            "unknown db index subcommand",
                                            &idx_s,
                                            DB_INDEX_SUBCMDS,
                                            "",
                                        ));
                                    }
                                    if let Some(extra) = p.next().map_err(uerr)? {
                                        reject_extra(extra)?;
                                    }
                                } else {
                                    reject_extra(arg3)?;
                                }
                            }
                            sub
                        } else {
                            reject_extra(arg2)?;
                            first
                        }
                    } else {
                        first
                    };
                    Some(resolved)
                }
                Some(other) => {
                    reject_extra(other)?;
                    None
                }
                None => None,
            };
            o.subcommand = Subcommand::Help(topic);
            return Ok(PosFlow::Return);
        }
        let sub = match s.as_str() {
            "validate" | "check" => Some(Subcommand::Validate),
            "edit" => Some(Subcommand::Edit),
            "patch" => Some(Subcommand::Patch),
            "rewrite" => Some(Subcommand::Rewrite),
            "fmt" => Some(Subcommand::Fmt),
            "diff" => Some(Subcommand::Diff),
            "merge" => Some(Subcommand::Merge),
            "inspect" => Some(Subcommand::Inspect),
            "outline" => Some(Subcommand::Outline),
            "anonymize" => Some(Subcommand::Anonymize),
            "synth" => Some(Subcommand::Synth),
            "pipeline" => Some(Subcommand::Pipeline),
            "config" => Some(Subcommand::Config(ConfigSubcmd::Show)),
            "db" => Some(Subcommand::Db(None)),
            "schema" => Some(Subcommand::Schema(None)),
            "repl" => Some(Subcommand::Repl),
            "serve" => Some(Subcommand::Serve),
            "mcp" => Some(Subcommand::Mcp),
            "lsp" => Some(Subcommand::Lsp),
            "completions" => Some(Subcommand::Completions(None)),
            _ => None,
        };
        if let Some(sc) = sub {
            o.subcommand = sc;
            *seen_pos = true;
            return Ok(PosFlow::Continue);
        }
    }
    *seen_pos = true;
    match o.subcommand {
        Subcommand::Completions(None) => {
            o.subcommand = Subcommand::Completions(Some(validate_shell_or_err(&s)?));
        }
        Subcommand::Completions(Some(_)) => {
            return Err(uerr(format!(
                "completions takes a single shell argument, unexpected '{s}'"
            )));
        }
        Subcommand::Serve | Subcommand::Mcp | Subcommand::Lsp => {
            return Err(uerr(format!("unexpected positional argument '{s}'")));
        }
        Subcommand::Db(None) => {
            let sub = match s.as_str() {
                "init" => DbSubcmd::Init,
                "import" => DbSubcmd::Import,
                "export" => DbSubcmd::Export,
                "search" => DbSubcmd::Search,
                "get" => DbSubcmd::Get,
                "delete" => DbSubcmd::Delete,
                "drop" => DbSubcmd::Drop,
                "compact" => DbSubcmd::Compact,
                "verify" => DbSubcmd::Verify,
                "status" => DbSubcmd::Status,
                "index" => DbSubcmd::Index(None),
                _ => return Err(unknown_err("unknown db subcommand", &s, DB_SUBCMDS, "")),
            };
            o.subcommand = Subcommand::Db(Some(sub));
        }
        Subcommand::Db(Some(DbSubcmd::Index(None))) => {
            let sub = match s.as_str() {
                "create" => DbIndexSubcmd::Create,
                "list" => DbIndexSubcmd::List,
                "drop" => DbIndexSubcmd::Drop,
                _ => {
                    return Err(unknown_err(
                        "unknown db index subcommand",
                        &s,
                        DB_INDEX_SUBCMDS,
                        "",
                    ));
                }
            };
            o.subcommand = Subcommand::Db(Some(DbSubcmd::Index(Some(sub))));
        }
        Subcommand::Schema(None) => {
            let sc = match s.as_str() {
                "infer" => SchemaSubcmd::Infer,
                "impact" => SchemaSubcmd::Impact,
                "migrate" => SchemaSubcmd::Migrate,
                "codegen" => SchemaSubcmd::Codegen,
                "convert" => SchemaSubcmd::Convert,
                _ => {
                    return Err(unknown_err(
                        "unknown schema subcommand",
                        &s,
                        SCHEMA_SUBCMDS,
                        "",
                    ));
                }
            };
            o.subcommand = Subcommand::Schema(Some(sc));
        }
        Subcommand::Config(_) => {
            if *config_sub_set {
                return Err(uerr(format!(
                    "config takes no positional arguments, got '{s}'"
                )));
            }
            let next = match s.as_str() {
                "show" => ConfigSubcmd::Show,
                "validate" | "check" => ConfigSubcmd::Validate,
                "schema" => ConfigSubcmd::Schema,
                _ => {
                    return Err(unknown_err(
                        "unknown config subcommand",
                        &s,
                        CONFIG_SUBCMDS,
                        "",
                    ));
                }
            };
            o.subcommand = Subcommand::Config(next);
            *config_sub_set = true;
        }
        Subcommand::Repl
        | Subcommand::Db(Some(_))
        | Subcommand::Schema(Some(_))
        | Subcommand::Validate
        | Subcommand::Rewrite
        | Subcommand::Fmt
        | Subcommand::Diff
        | Subcommand::Merge
        | Subcommand::Inspect
        | Subcommand::Outline
        | Subcommand::Anonymize
        | Subcommand::Synth
        | Subcommand::Pipeline => o.files.push(s),
        Subcommand::Query | Subcommand::Edit | Subcommand::Patch => {
            if o.subcommand == Subcommand::Query && o.repl {
                o.files.push(s);
            } else if o.filter.is_none() && o.filter_file.is_none() && o.merge_patch.is_none() {
                o.filter = Some(s);
                if amode != ArgsMode::None {
                    drain_pos(p, amode, o)?;
                    return Ok(PosFlow::Break);
                }
            } else {
                match amode {
                    ArgsMode::Strings => o.positional_args.push(s),
                    ArgsMode::Json => o.positional_jsonargs.push(s),
                    ArgsMode::None => o.files.push(s),
                }
            }
        }
        Subcommand::Help(_) => {}
    }
    Ok(PosFlow::Continue)
}

pub(crate) fn parse_args_raw() -> Result<CliOptions, CliError> {
    parse_args_from_raw(lexopt::Parser::from_env())
}

#[cfg(test)]
pub(crate) fn parse_args_from(p: lexopt::Parser) -> Result<CliOptions, CliError> {
    let mut o = parse_args_from_raw(p)?;
    super::validate_option_matrix(&mut o)?;
    Ok(o)
}

fn parse_args_from_raw(mut p: lexopt::Parser) -> Result<CliOptions, CliError> {
    let mut o = CliOptions::default();
    let mut seen_pos = false;
    let mut config_sub_set = false;
    let mut amode = ArgsMode::None;

    macro_rules! set_pos {
        ($field:ident, $flag:literal) => {{
            o.$field = Some(parse_pos(&mut p, $flag)?);
        }};
        ($field:ident, $cli:ident, $flag:literal) => {{
            o.$field = Some(parse_pos(&mut p, $flag)?);
            o.cli_set.$cli = true;
        }};
    }
    macro_rules! set_bool {
        ($field:ident, $cli:ident) => {{
            o.$field = true;
            o.cli_set.$cli = true;
        }};
    }
    macro_rules! set_str {
        ($field:ident, $flag:expr) => {{
            o.$field = Some(next_val(&mut p, $flag)?);
        }};
        ($field:ident, $cli:ident, $flag:literal) => {{
            o.$field = Some(next_val(&mut p, $flag)?);
            o.cli_set.$cli = true;
        }};
    }
    macro_rules! set_ascii {
        ($field:ident, $cli:ident, $flag:literal) => {{
            o.$field = Some(parse_ascii(&mut p, $flag)?);
            o.cli_set.$cli = true;
        }};
    }
    macro_rules! choice {
        ($flag:literal, $exp:expr, { $($pat:pat => $val:expr),+ $(,)? }) => {{
            let v = next_val(&mut p, $flag)?;
            match v.to_ascii_lowercase().as_str() {
                $($pat => $val,)+
                _ => return Err(match $exp {
                    Some(e) => uerr(format!("{}: expected {e}, got '{v}'", $flag)),
                    None => uerr(format!("{}: invalid '{v}'", $flag)),
                }),
            }
        }};
    }

    while let Some(arg) = p.next().map_err(uerr)? {
        match arg {
            Short('h') | Long("help") => {
                let topic = o.subcommand.help_topic().or(if o.repl {
                    Some(HelpTopic::Repl)
                } else if o.mcp {
                    Some(HelpTopic::Mcp)
                } else if o.follow {
                    Some(HelpTopic::Follow)
                } else {
                    None
                });
                o.subcommand = Subcommand::Help(topic);
                return Ok(o);
            }
            Short('V') | Long("version") => {
                if let Some(extra) = p.next().map_err(uerr)? {
                    return Err(uerr(format!(
                        "unexpected argument after --version: {}",
                        extra.unexpected()
                    )));
                }
                o.show_version = true;
                return Ok(o);
            }
            Long(l @ ("sq" | "jq" | "sql" | "jsonpath" | "xpath" | "css" | "peg")) => {
                set_lang(&mut o, lang_from_name(l).unwrap())?;
            }
            Long("sq-shadowing-keywords") => {
                set_lang(&mut o, QueryLang::Sq)?;
                o.sq_shadowing = choice!("--sq-shadowing-keywords", None::<&str>, {
                    "warn" => SP::Warn,
                    "disabled" => SP::Disabled,
                    "enforce" => SP::Enforce,
                    "strict-enforce" | "strict_enforce" => SP::StrictEnforce,
                });
                o.cli_set.sq_shadowing = true;
            }
            Long("xpath-ns") => {
                let raw = next_val(&mut p, "--xpath-ns")?;
                let (pfx, uri) = raw
                    .split_once('=')
                    .ok_or_else(|| uerr(format!("--xpath-ns expects PREFIX=URI, got '{raw}'")))?;
                o.xpath_ns.push((pfx.into(), uri.into()));
            }
            Short('c') | Long("compact-output") => {
                (o.compact, o.tab, o.explicit_indent, o.cli_set.layout) = (true, false, None, true);
            }
            Short('r') if matches!(o.subcommand, Subcommand::Fmt | Subcommand::Edit) => {
                o.recursive = true;
            }
            Short('r') | Long("raw-output") => o.raw_output = true,
            Short('j') | Long("join-output") => (o.raw_output, o.join_output) = (true, true),
            Long("raw-output0") => {
                (o.raw_output, o.join_output, o.raw_output0) = (true, true, true)
            }
            Short('S') | Long("sort-keys") => set_bool!(sort_keys, sort_keys),
            Short('a') | Long("ascii-output") => set_bool!(ascii_output, ascii),
            Short('C') | Long("color-output") => (o.color, o.cli_set.color) = (CM::Always, true),
            Short('M') | Long("monochrome-output") => {
                (o.color, o.cli_set.color) = (CM::Never, true)
            }
            Long("color") => {
                o.color = choice!("--color", Some("auto, always, or never"), {
                    "auto" => CM::Auto,
                    "always" | "true" | "1" => CM::Always,
                    "never" | "false" | "0" => CM::Never,
                });
                o.cli_set.color = true;
            }
            Long("tab") => {
                (o.tab, o.compact, o.explicit_indent, o.cli_set.layout) =
                    (true, false, Some(-1), true);
            }
            Long("indent") => {
                let raw = next_val(&mut p, "--indent")?;
                let n: i8 = raw
                    .parse()
                    .ok()
                    .filter(|n| (-1..=7).contains(n))
                    .ok_or_else(|| {
                        uerr(format!("--indent: must be between -1 and 7, got '{raw}'"))
                    })?;
                (o.compact, o.tab, o.explicit_indent, o.cli_set.layout) =
                    (false, n == -1, Some(n), true);
            }
            Long("unbuffered") => o.unbuffered = true,
            Short('n') | Long("null-input") => o.null_input = true,
            Short('R') | Long("raw-input") => o.raw_input = true,
            Short('s') | Long("slurp") => o.slurp = true,
            Short('e') | Long("exit-status") => o.exit_status = true,
            Short('f') | Long("from-file") => set_str!(filter_file, "-f"),
            Short('L') | Long("library-path") => o.lib_paths.push(next_val(&mut p, "-L")?),
            Long(f @ ("arg" | "argjson" | "rawfile" | "slurpfile")) => {
                let (fl, ctor): (&str, fn(String, String) -> ArgBinding) = match f {
                    "arg" => ("--arg", ArgBinding::Str),
                    "argjson" => ("--argjson", ArgBinding::Json),
                    "rawfile" => ("--rawfile", ArgBinding::RawFile),
                    _ => ("--slurpfile", ArgBinding::SlurpFile),
                };
                o.bindings
                    .push(ctor(next_val(&mut p, fl)?, next_val(&mut p, fl)?));
            }
            Long(f @ ("args" | "jsonargs")) => {
                o.args_mode_used = true;
                amode = if f == "jsonargs" {
                    ArgsMode::Json
                } else {
                    ArgsMode::Strings
                };
                if o.filter.is_some() || o.filter_file.is_some() {
                    drain_pos(&mut p, amode, &mut o)?;
                    break;
                }
            }
            Long("seq") => o.seq = true,
            Long("stream") => o.stream = true,
            Long("stream-errors") => (o.stream, o.stream_errors) = (true, true),
            Long("from") => {
                let raw = next_val(&mut p, "--from")?;
                match raw.to_ascii_lowercase().as_str() {
                    "toml:1.0" | "toml1.0" => o.toml_spec = Some(0),
                    "toml:1.1" | "toml1.1" => o.toml_spec = Some(1),
                    "clf" | "combined-log" | "access-log" | "logfmt:clf" => {
                        o.logfmt_mode = Some(stury::formats::logfmt::LogfmtMode::Clf);
                    }
                    "logfmt:logfmt" => {
                        o.logfmt_mode = Some(stury::formats::logfmt::LogfmtMode::Logfmt);
                    }
                    "logfmt:auto" => {
                        o.logfmt_mode = Some(stury::formats::logfmt::LogfmtMode::Auto);
                    }
                    _ => o.logfmt_mode = None,
                }
                o.from = Some(parse_fmt(
                    &raw,
                    "--from",
                    CapFlags::READ_TREE | CapFlags::READ_TABLE,
                )?);
                o.cli_set.from = true;
            }
            Long("to") => {
                if matches!(
                    o.subcommand,
                    Subcommand::Schema(Some(SchemaSubcmd::Convert))
                ) {
                    set_str!(schema_convert_to, "--to");
                    continue;
                }
                let raw = next_val(&mut p, "--to")?;
                let next_to = match raw.to_ascii_lowercase().as_str() {
                    "raw" => OutputFormat::Raw,
                    "table" => OutputFormat::Table,
                    "markdown" | "md" => OutputFormat::Markdown,
                    "json:jcs" | "jcs" => {
                        o.canonical_jcs = true;
                        OutputFormat::Format(FormatId::Json)
                    }
                    low => {
                        if matches!(low, "arrow:stream" | "arrows") {
                            o.arrow_stream = true;
                        } else if matches!(low, "arrow:file" | "arrow") {
                            o.arrow_stream = false;
                        }
                        OutputFormat::Format(parse_fmt(
                            &raw,
                            "--to",
                            CapFlags::WRITE_TREE | CapFlags::WRITE_BATCH,
                        )?)
                    }
                };
                if o.to == Some(OutputFormat::Table) && next_to != OutputFormat::Table {
                    return Err(uerr("--table cannot be combined with --to"));
                }
                o.to = Some(next_to);
            }
            Long("max-width") => set_pos!(max_width, "--max-width"),
            Long("dups") => {
                o.dups = choice!("--dups", Some("default, last, first, all, or refuse"), {
                    "default" => DP::Default,
                    "last" => DP::Last,
                    "first" => DP::First,
                    "all" => DP::All,
                    "refuse" => DP::Refuse,
                });
            }
            Long("each") => o.each = true,
            Long("no-filename") => o.no_filename = true,
            Long("redact") => {
                let raw = next_val(&mut p, "--redact")?;
                let _ = crate::cli::transform::parse_redact_pointer(&raw)?;
                o.redact.push(raw);
            }
            Long("root") => {
                let raw = next_val(&mut p, "--root")?;
                if raw.is_empty() {
                    return Err(uerr("--root requires a non-empty XML element name"));
                }
                o.xml_root = Some(raw);
            }
            Long("out-delimiter") => {
                o.out_delimiter = Some(parse_ascii(&mut p, "--out-delimiter")?)
            }
            Long("out-no-header") => o.out_no_header = true,
            Long("crlf") => o.crlf = true,
            Long("allow-files") => o.schema_file_refs = Some(true),
            Long("no-file-refs") => o.schema_file_refs = Some(false),
            Long("format-assert") => o.schema_format_assert = Some(true),
            Long("no-format") => o.schema_format_assert = Some(false),
            Long("emit-merge-patch") => o.emit_merge_patch = true,
            Long("merge-patch") => set_str!(merge_patch, "--merge-patch"),
            Long("table") => {
                if matches!(o.subcommand, Subcommand::Schema(_)) {
                    set_str!(schema_table, "--table");
                } else {
                    if o.to.is_some_and(|t| t != OutputFormat::Table) {
                        return Err(uerr("--table cannot be combined with --to"));
                    }
                    o.to = Some(OutputFormat::Table);
                }
            }
            Short('o') | Long("output") | Long("out") => set_str!(output_file, "-o/--output"),
            Long("schema") => set_str!(schema_path, schema, "--schema"),
            Long("dialect") => set_str!(schema_dialect, "--dialect"),
            Long("two-pass") => o.schema_two_pass = true,
            Long("mode") => set_str!(schema_mode, "--mode"),
            Long("format") => {
                o.schema_json = Some(choice!("--format", Some("text or json"), {
                    "text" => false,
                    "json" => true,
                }));
            }
            Long("target") => set_str!(schema_target, "--target"),
            Long("name") => set_str!(schema_name, "--name"),
            Long("serde") => o.schema_serde = Some(true),
            Long("no-serde") => o.schema_serde = Some(false),
            Long("python-style") => {
                o.schema_python_style = Some(choice!("--python-style", None::<&str>, {
                    "dataclass" => PS::Dataclass,
                    "typeddict" | "typed-dict" | "typed_dict" => PS::TypedDict,
                }));
            }
            Long("force") => o.force = true,
            Long("facts-policy") => {
                o.facts_policy = choice!("--facts-policy", Some("preserve, drop, strict, or warn"), {
                    "preserve" => FP::Preserve,
                    "drop" => FP::Drop,
                    "strict" => FP::Strict,
                    "warn" => FP::Warn,
                });
                o.cli_set.facts_policy = true;
            }
            Long("binary-format") => {
                o.binary_format = choice!("--binary-format", Some("base64 or hex"), {
                    "base64" => BF::Base64,
                    "hex" => BF::Hex,
                });
            }
            Long("show-tags") => o.show_tags = true,
            Long("sheet") => set_str!(sheet, sheet, "--sheet"),
            Long("eval-formulas") => set_bool!(eval_formulas, eval_formulas),
            Long("expand-env") => set_bool!(expand_env, expand_env),
            Long("emit-patch") => o.emit_patch = true,
            Long("stat") => o.stat = true,
            Long("no-moves") => o.no_moves = true,
            Long("key") => parse_csv_cols(&mut p, "--key", &mut o.keys)?,
            Long("strategy") => {
                o.merge_strategy = choice!("--strategy", None::<&str>, {
                    "ours" => MS::Ours,
                    "theirs" => MS::Theirs,
                    "strict" | "fail" => MS::Strict,
                    "conflict-markers" | "markers" => MS::ConflictMarkers,
                });
            }
            Long("diff") => o.diff_preview = true,
            Long("create") | Long("upsert") => o.create = true,
            Long("verify") => o.verify = true,
            Long("verify-schema") => set_str!(verify_schema, "--verify-schema"),
            Long("verify-query") => set_str!(verify_query, "--verify-query"),
            Long("verify-lang") => {
                let raw = next_val(&mut p, "--verify-lang")?;
                o.verify_lang = Some(lang_from_name(&raw.to_ascii_lowercase()).ok_or_else(|| {
                    uerr(format!(
                        "--verify-lang: unsupported language '{raw}' (expected jq, sq, sql, jsonpath, xpath, or css)"
                    ))
                })?);
            }
            Long("atomic") => o.atomic = true,
            Long("edit-anchors") => o.edit_anchors = true,
            Long("with") => {
                let spec = parse_with(&next_val(&mut p, "--with")?)?;
                if o.with_tables
                    .iter()
                    .any(|w| w.name.eq_ignore_ascii_case(&spec.name))
                {
                    return Err(uerr(format!("duplicate --with table name '{}'", spec.name)));
                }
                o.with_tables.push(spec);
            }
            Long("with-filename") => o.with_filename = true,
            Long("null-missing-columns") => o.null_missing_columns = true,
            Long("partition-by") => parse_csv_cols(&mut p, "--partition-by", &mut o.partition_by)?,
            Long("explain") => o.explain = true,
            Long("explain-analyze") => o.explain_analyze = true,
            Short('i') | Long("in-place") => o.in_place = true,
            Long("check") => o.check = true,
            Long("delimiter") => set_ascii!(delimiter, delimiter, "--delimiter"),
            Long("header") => (o.header, o.no_header, o.cli_set.header) = (Some(true), false, true),
            Long("no-header") => {
                (o.header, o.no_header, o.cli_set.header) = (Some(false), true, true)
            }
            Long("quote") => set_ascii!(quote, quote, "--quote"),
            Long("all-strings") => set_bool!(all_strings, all_strings),
            Long("comment") => set_ascii!(comment, comment, "--comment"),
            Long("ragged") => set_bool!(ragged, ragged),
            Long("threads") => set_pos!(threads, threads, "--threads"),
            Long("max-depth") => set_pos!(max_depth, max_depth, "--max-depth"),
            Long("max-memory") => set_pos!(max_memory, max_memory, "--max-memory"),
            Long("max-steps") => set_pos!(max_steps, max_steps, "--max-steps"),
            Long("max-nodes") => set_pos!(max_nodes, max_nodes, "--max-nodes"),
            Short('g') | Long("glob") => o.globs.push(parse_pattern(&mut p, "--glob")?),
            Long("include") => o.globs.push(parse_pattern(&mut p, "--include")?),
            Long("exclude") => {
                let pat = parse_pattern(&mut p, "--exclude")?;
                o.globs.push(if pat.starts_with('!') {
                    pat
                } else {
                    format!("!{pat}")
                });
            }
            Long("no-ignore") => set_bool!(no_ignore, no_ignore),
            Long("hidden") => set_bool!(hidden, hidden),
            Long("recursive") => o.recursive = true,
            Long("files-from") => set_str!(files_from, "--files-from"),
            Long("config") => set_str!(config_file, "--config"),
            Long("no-config") => o.no_config = true,
            Long("explain-config") => o.explain_config = true,
            Long(f @ ("report" | "ci-format")) => {
                let flag = format!("--{f}");
                let raw = next_val(&mut p, &flag)?;
                o.report = Some(ReportFormat::parse(&raw).ok_or_else(|| {
                    uerr(format!(
                        "invalid {flag} '{raw}' (expected lines, json, sarif, github, gitlab, or junit)"
                    ))
                })?);
                o.cli_set.report = true;
            }
            Long("baseline") => set_str!(baseline, baseline, "--baseline"),
            Long(f @ ("update-baseline" | "write-baseline")) => {
                let flag = format!("--{f}");
                set_str!(update_baseline, &flag);
            }
            Long("baseline-root") => set_str!(baseline_root, "--baseline-root"),
            Long("no-baseline") => o.no_baseline = true,
            Long("max-errors") => set_pos!(max_errors, max_errors, "--max-errors"),
            Long("quarantine") => {
                set_str!(quarantine, quarantine, "--quarantine");
                set_bool!(skip_bad, skip_bad);
            }
            Long("skip-bad") => set_bool!(skip_bad, skip_bad),
            Long("max-bad-rows") => {
                o.max_bad_rows = Some(parse_nonneg(&mut p, "--max-bad-rows")?);
                o.cli_set.max_bad_rows = true;
            }
            Long("max-bad-ratio") => {
                let raw = next_val(&mut p, "--max-bad-ratio")?;
                let r: f64 = raw.parse().map_err(|_| {
                    uerr(format!(
                        "--max-bad-ratio: expected number in 0.0..=1.0, got '{raw}'"
                    ))
                })?;
                if !r.is_finite() || !(0.0..=1.0).contains(&r) {
                    return Err(uerr(format!(
                        "--max-bad-ratio: must be in 0.0..=1.0, got '{raw}'"
                    )));
                }
                o.max_bad_ratio = Some(r);
                o.cli_set.max_bad_ratio = true;
            }
            Long("xinclude") => o.xinclude = true,
            Long("xinclude-base") => set_str!(xinclude_base, "--xinclude-base"),
            Long("repl") => o.repl = true,
            Short('F') | Long("follow") => o.follow = true,
            Long("follow-poll-ms") => set_pos!(follow_poll_ms, "--follow-poll-ms"),
            Long("from-start") => o.from_start = true,
            Long("follow-max-events") => set_pos!(follow_max_events, "--follow-max-events"),
            Long("every") => {
                #[cfg(not(target_family = "wasm"))]
                {
                    let raw = next_val(&mut p, "--every")?;
                    o.every_ns = Some(
                        crate::cli::follow_window::parse_duration_ns(&raw)
                            .map_err(|m| uerr(format!("--every: {m}")))?,
                    );
                }
                #[cfg(target_family = "wasm")]
                {
                    let _ = next_val(&mut p, "--every")?;
                    return Err(crate::cli::wasm_unsupported("--every"));
                }
            }
            Long("window") => {
                #[cfg(not(target_family = "wasm"))]
                {
                    let raw = next_val(&mut p, "--window")?;
                    o.window_ns = Some(
                        crate::cli::follow_window::parse_duration_ns(&raw)
                            .map_err(|m| uerr(format!("--window: {m}")))?,
                    );
                }
                #[cfg(target_family = "wasm")]
                {
                    let _ = next_val(&mut p, "--window")?;
                    return Err(crate::cli::wasm_unsupported("--window"));
                }
            }
            Long("emit-empty") => o.emit_empty = true,
            Long("no-window-meta") => o.no_window_meta = true,
            Long("stdio") => o.serve_stdio = true,
            Long("socket") => set_str!(serve_socket, "--socket"),
            Long("db") => set_str!(serve_db, "--db"),
            Long("http") => set_str!(serve_http, "--http"),
            Long("max-cache") => o.serve_max_cache = Some(parse_nonneg(&mut p, "--max-cache")?),
            Long("max-request-bytes") => set_pos!(serve_max_request_bytes, "--max-request-bytes"),
            Long("conn-timeout") => set_pos!(serve_conn_timeout, "--conn-timeout"),
            Long("idle-timeout") => {
                o.serve_idle_timeout = Some(parse_nonneg(&mut p, "--idle-timeout")?)
            }
            Long("request-timeout") => set_pos!(serve_request_timeout, "--request-timeout"),
            Long("max-conns") => set_pos!(serve_max_conns, "--max-conns"),
            Long("mcp") => o.mcp = true,
            Long("canonical-jcs") => o.canonical_jcs = true,
            Long("encoding") => {
                let raw = next_val(&mut p, "--encoding")?;
                o.encoding = Some(StreamEncoding::parse(&raw).ok_or_else(|| {
                    uerr(format!(
                        "--encoding: invalid '{raw}' (expected auto, utf-8, utf-16le, utf-16be, utf-32le, utf-32be, latin1, or windows-1252)"
                    ))
                })?);
            }
            Long("encoding-lossy") => o.encoding_lossy = true,
            Long("decompress") => o.decompress = true,
            Long("compress") => {
                let raw = next_val(&mut p, "--compress")?;
                o.compress = Some(OutputCodec::parse(&raw).ok_or_else(|| {
                    uerr(format!(
                        "--compress: invalid '{raw}' (expected none, gzip, zstd, or lz4)"
                    ))
                })?);
            }
            Long("compress-level") => {
                let raw = next_val(&mut p, "--compress-level")?;
                o.compress_level = Some(
                    raw.parse()
                        .map_err(|_| uerr(format!("--compress-level: invalid integer '{raw}'")))?,
                );
            }
            Long("html") => o.rewrite_html = true,
            Long(f @ ("remove" | "remove-keep")) => {
                let is_remove = f == "remove";
                let sel = next_val(
                    &mut p,
                    if is_remove {
                        "--remove"
                    } else {
                        "--remove-keep"
                    },
                )?;
                let action = if is_remove {
                    RewriteAction::Remove
                } else {
                    RewriteAction::RemoveKeep
                };
                o.rewrite_rules.push(RewriteRule {
                    selector: sel,
                    action,
                });
            }
            Long(
                f @ ("set-attr" | "remove-attr" | "set-text" | "rename" | "replace" | "before"
                | "after" | "prepend" | "append"),
            ) => {
                let (flag, kind) = match f {
                    "set-attr" => ("--set-attr", 0u8),
                    "remove-attr" => ("--remove-attr", 1),
                    "set-text" => ("--set-text", 2),
                    "rename" => ("--rename", 3),
                    "replace" => ("--replace", 4),
                    "before" => ("--before", 5),
                    "after" => ("--after", 6),
                    "prepend" => ("--prepend", 7),
                    _ => ("--append", 8),
                };
                let selector = next_val(&mut p, flag)?;
                let val = next_val(&mut p, flag)?;
                let action = match kind {
                    0 => {
                        let (k, v) = val.split_once('=').ok_or_else(|| {
                            uerr(format!("--set-attr expects NAME=VALUE, got '{val}'"))
                        })?;
                        RewriteAction::SetAttr(k.to_owned(), v.to_owned())
                    }
                    1 => RewriteAction::RemoveAttr(val),
                    2 => RewriteAction::SetText(val),
                    3 => RewriteAction::Rename(val),
                    4 => {
                        let (c, k) = parse_content_arg(val);
                        RewriteAction::Replace(c, k)
                    }
                    5 => {
                        let (c, k) = parse_content_arg(val);
                        RewriteAction::Before(c, k)
                    }
                    6 => {
                        let (c, k) = parse_content_arg(val);
                        RewriteAction::After(c, k)
                    }
                    7 => {
                        let (c, k) = parse_content_arg(val);
                        RewriteAction::Prepend(c, k)
                    }
                    _ => {
                        let (c, k) = parse_content_arg(val);
                        RewriteAction::Append(c, k)
                    }
                };
                o.rewrite_rules.push(RewriteRule { selector, action });
            }
            Long("schema-draft") => {
                o.schema_draft = Some(parse_schema_draft(&next_val(&mut p, "--schema-draft")?)?);
            }
            Long("dtd") => o.schema_dtd = true,
            Long("xml-arrays") => parse_csv_cols(&mut p, "--xml-arrays", &mut o.xml_arrays)?,
            Long("xml-mixed") => {
                o.xml_mixed = Some(
                    choice!("--xml-mixed", Some("preserve, text, or structured"), {
                        "preserve" => XmlMixedMode::Preserve,
                        "text" => XmlMixedMode::Text,
                        "structured" => XmlMixedMode::Structured,
                    }),
                );
            }
            Long("with-attrs") => o.xml_with_attrs = true,
            Long("yaml-schema") => {
                o.yaml_schema = Some(parse_yaml_schema(&next_val(&mut p, "--yaml-schema")?)?);
            }
            Long("out-yaml-schema") => {
                o.out_yaml_schema =
                    Some(parse_yaml_schema(&next_val(&mut p, "--out-yaml-schema")?)?);
            }
            Long("md-view") => {
                let raw = next_val(&mut p, "--md-view")?;
                o.md_view = Some(
                    stury::formats::markdown::MarkdownView::from_name(&raw).ok_or_else(|| {
                        uerr(format!(
                            "--md-view: expected sections, tables, code, or links, got '{raw}'"
                        ))
                    })?,
                );
            }
            Long("proto") => set_str!(proto_file, "--proto"),
            Long("proto-message") => set_str!(proto_message, "--proto-message"),
            Long("all-sheets") => o.all_sheets = true,
            Long("header-row") => o.header_row = Some(parse_nonneg(&mut p, "--header-row")?),
            Long("values-only") => o.values_only = true,
            Long("fill-merged") => o.fill_merged = true,
            Long("skip-hidden-sheets") => o.skip_hidden_sheets = true,
            Long("skip-hidden-rows") => o.skip_hidden_rows = true,
            Long("skip-hidden-cols") => o.skip_hidden_cols = true,
            Long("out-sheet") => set_str!(out_sheet, "--out-sheet"),
            Long("xlsx-auto-width") => o.xlsx_auto_width = true,
            Long("xlsx-autofilter") => o.xlsx_autofilter = true,
            Long("xlsx-freeze-header") => o.xlsx_freeze_header = true,
            Long("xlsx-shared-strings") => o.xlsx_shared_strings = true,
            Long("ignore-path") => o.ignore_paths.push(next_val(&mut p, "--ignore-path")?),
            Long("diff3") => o.merge_diff3 = true,
            Long("base-label") => set_str!(merge_base_label, "--base-label"),
            Long("ours-label") => set_str!(merge_ours_label, "--ours-label"),
            Long("theirs-label") => set_str!(merge_theirs_label, "--theirs-label"),
            Long("marker-size") => {
                let n: usize = parse_pos(&mut p, "--marker-size")?;
                if n > 64 {
                    return Err(uerr(format!("--marker-size: must be in 1..=64, got {n}")));
                }
                o.merge_marker_size = Some(n);
            }
            Long(f @ ("ours" | "theirs")) => {
                let next = if f == "ours" {
                    MergeFavor::Ours
                } else {
                    MergeFavor::Theirs
                };
                if o.merge_favor.is_some_and(|prev| prev != next) {
                    return Err(uerr("--ours and --theirs cannot be combined"));
                }
                o.merge_favor = Some(next);
            }
            Long("git") => o.merge_git = true,
            Long("install-git") => o.merge_install_git = true,
            Long("uninstall-git") => o.merge_uninstall_git = true,
            Long("global") => o.merge_global = true,
            Long("repo-attributes") => o.merge_repo_attributes = true,
            Long("dry-run") => o.merge_dry_run = true,
            Long("enable-xml") => o.merge_enable_xml = true,
            Long("enable-lua") => o.merge_enable_lua = true,
            Long("formats") => set_str!(merge_formats, "--formats"),
            Long("driver-name") => set_str!(merge_driver_name, "--driver-name"),
            Long("stury-bin") => set_str!(merge_stury_bin, "--stury-bin"),
            Long("no-formatting") => o.lsp_no_formatting = true,
            Long("max-doc-bytes") => set_pos!(lsp_max_doc_bytes, "--max-doc-bytes"),
            Long("max-docs") => set_pos!(lsp_max_docs, "--max-docs"),
            Long("key-env") => set_str!(anon_key_env, "--key-env"),
            Long("key-file") => set_str!(anon_key_file, "--key-file"),
            Long("secret-key") => set_str!(anon_secret_key, "--secret-key"),
            Long("seed") => {
                let s: u64 = parse_nonneg(&mut p, "--seed")?;
                o.seed = Some(s);
            }
            Long("salt-key") => set_str!(anon_salt_key, "--salt-key"),
            Long("rule") => o.anon_rules.push(next_val(&mut p, "--rule")?),
            Long("rules") => set_str!(anon_rules_file, "--rules"),
            Long("per-field") => o.anon_per_field = true,
            Long("preserve-prefix") => {
                let bits: u8 = parse_nonneg(&mut p, "--preserve-prefix")?;
                if bits > 32 {
                    return Err(uerr(format!(
                        "--preserve-prefix: must be in 0..=32, got {bits}"
                    )));
                }
                o.anon_preserve_prefix = Some(bits);
            }
            Long("full-ip-space") => o.anon_full_ip_space = true,
            Long("phone-full-hash") => o.anon_phone_full_hash = true,
            Long("per-entity-shift") => set_str!(anon_per_entity_shift, "--per-entity-shift"),
            Long("detect") => o.anon_detect = true,
            Long("detect-only") => o.anon_detect_only = true,
            Long("emit-map") => o.anon_emit_map = true,
            Long("report-file") => set_str!(anon_report_file, "--report-file"),
            Long("sample") => set_str!(synth_sample, "--sample"),
            Long("sketch") => set_str!(synth_sketch, "--sketch"),
            Long("emit-sketch") => set_str!(synth_emit_sketch, "--emit-sketch"),
            Long("include-kll") => o.synth_include_kll = true,
            Long("include-categories") => o.synth_include_categories = true,
            Long("rows") => o.synth_rows = Some(parse_nonneg(&mut p, "--rows")?),
            Long("max-rows") => o.synth_max_rows = Some(parse_nonneg(&mut p, "--max-rows")?),
            Long("max-output-bytes") => {
                o.synth_max_output_bytes = Some(parse_pos(&mut p, "--max-output-bytes")?);
            }
            Long("max-array-len") => {
                o.synth_max_array_len = Some(parse_nonneg(&mut p, "--max-array-len")?);
            }
            Long("max-map-entries") => {
                o.synth_max_map_entries = Some(parse_nonneg(&mut p, "--max-map-entries")?);
            }
            Long("max-string-len") => {
                o.synth_max_string_len = Some(parse_nonneg(&mut p, "--max-string-len")?);
            }
            Long("max-pattern-steps") => {
                o.synth_max_pattern_steps = Some(parse_pos(&mut p, "--max-pattern-steps")?);
            }
            Long("max-ref-expansions") => {
                o.synth_max_ref_expansions = Some(parse_pos(&mut p, "--max-ref-expansions")?);
            }
            Long("fallback-pattern") => set_str!(synth_fallback_pattern, "--fallback-pattern"),
            Long(f @ ("budget-bytes" | "budget")) => {
                let flag = if f == "budget" {
                    "--budget"
                } else {
                    "--budget-bytes"
                };
                o.budget_bytes = Some(parse_pos(&mut p, flag)?);
            }
            Long("limit") => set_pos!(search_limit, "--limit"),
            Long("require-all") => o.search_require_all = true,
            Long("budget-tokens") => set_pos!(budget_tokens, "--budget-tokens"),
            Long("json") => o.outline_json = true,
            Long("path-style") => {
                let raw = next_val(&mut p, "--path-style")?;
                o.outline_path_style = Some(
                    stury::ops::outline::PathStyle::from_name(&raw).ok_or_else(|| {
                        uerr(format!(
                            "--path-style: expected jq, sq, or json-pointer, got '{raw}'"
                        ))
                    })?,
                );
            }
            Long("cols") => parse_csv_cols(&mut p, "--cols", &mut o.index_cols)?,
            Long(k @ ("unique" | "secondary" | "search")) => {
                let next = match k {
                    "unique" => DbIndexKindArg::Unique,
                    "secondary" => DbIndexKindArg::Secondary,
                    _ => DbIndexKindArg::Search,
                };
                if o.index_kind.is_some_and(|prev| prev != next) {
                    return Err(uerr(
                        "conflicting index kind flags (--unique, --secondary, --search)",
                    ));
                }
                o.index_kind = Some(next);
            }
            Long("weights") => {
                let raw = next_val(&mut p, "--weights")?;
                for part in raw.split(',') {
                    let trimmed = part.trim();
                    let w: f64 = trimmed.parse().map_err(|_| {
                        uerr(format!(
                            "--weights expects positive finite numbers, got '{trimmed}'"
                        ))
                    })?;
                    if !w.is_finite() || w <= 0.0 || w > 4095.0 {
                        return Err(uerr(format!(
                            "--weights value must be in (0, 4095], got '{trimmed}'"
                        )));
                    }
                    o.index_weights.push(w);
                }
            }
            Long(l @ ("argfile" | "run-tests" | "debug-dump-disasm" | "debug-trace")) => {
                return Err(uerr(format!("unsupported legacy flag '--{l}'")));
            }
            Long(unknown) => {
                let hint = if matches!(
                    unknown,
                    "json"
                        | "jsn"
                        | "yaml"
                        | "yml"
                        | "toml"
                        | "xml"
                        | "csv"
                        | "tsv"
                        | "parquet"
                        | "orc"
                ) {
                    " (use --from/--to to specify a format)".to_owned()
                } else {
                    hint_suffix(unknown, KNOWN_FLAGS, "--")
                };
                return Err(uerr(format!("invalid option '--{unknown}'{hint}")));
            }
            Value(val) => {
                let s = os_str(val, "argument")?;
                match handle_positional(
                    s,
                    &mut p,
                    &mut o,
                    &mut seen_pos,
                    &mut config_sub_set,
                    amode,
                )? {
                    PosFlow::Continue => {}
                    PosFlow::Break => break,
                    PosFlow::Return => return Ok(o),
                }
            }
            other => return Err(uerr(other.unexpected())),
        }
    }

    if !o.explicit_lang
        && let Some(ref fp) = o.filter_file
        && let Some(ext) = Path::new(fp).extension().and_then(|e| e.to_str())
        && let Some(lang) = lang_from_name(&ext.to_ascii_lowercase())
    {
        o.lang = lang;
        o.cli_set.lang = true;
    }
    if o.subcommand == Subcommand::Validate
        && o.explicit_lang
        && o.lang == QueryLang::Sq
        && o.filter.is_none()
        && o.filter_file.is_none()
        && !o.files.is_empty()
    {
        o.filter = Some(o.files.remove(0));
    }
    if o.no_config && o.config_file.is_some() {
        return Err(uerr("--no-config and --config cannot be combined"));
    }
    Ok(o)
}
