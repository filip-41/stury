//! Zero-scan `stury inspect [FILE...]` subcommand reporting O(1) container metadata,
//! schema, compression, encoding, and sniffer diagnostics across all formats.

#![forbid(unsafe_code)]

use std::io::{self, IsTerminal};

use stury::model::columnar::ScalarValue;
pub(crate) use stury::ops::inspect::format_logical_type_inspect as logical_type_str;
use stury::ops::inspect::{
    InspectError, InspectOptions, InspectScalarStyle, format_has_detail, inspect_header,
    inspect_read_at,
};

use super::args::CliOptions;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::CliError as E;
use super::input::{
    Res, emit_scalar_report, input_files, into_ra, map_source_err, read_opts_from_cli,
};
use super::io::open_input_cli;

fn map_inspect_err(name: &str, err: InspectError) -> E {
    match err {
        InspectError::Cancelled => cancel::cancelled_error(),
        InspectError::SizeLimitExceeded { actual, limit } => E::runtime(format!(
            "stury: {name}: input size ({actual} bytes) exceeds --max-memory ({limit})"
        )),
        InspectError::Source(e) => map_source_err(name, e),
        other => E::rt_at(name, other),
    }
}

fn inspect_one(fp: Option<&str>, o: &CliOptions) -> Result<ScalarValue, E> {
    cancel::check_cancelled()?;
    if let Some(path) = fp
        && super::db::is_dbsty_dir(path)
    {
        return super::db::inspect_dbsty(path);
    }
    let mut src = open_input_cli(fp, o)?;
    let name = src.name().to_owned();
    let byte_len = src.byte_len();
    let comp = src.compression();
    let fmt = src.detect_format(o.from, fp);
    let sniff = src.sniff_info().cloned();
    let iopts = InspectOptions {
        read: read_opts_from_cli(o)?,
        compression: Some(comp),
        sniff,
        file_label: Some(name.clone()),
        max_bytes: o.max_memory,
        omit_bytes: byte_len.is_none(),
    };
    if !format_has_detail(fmt) {
        return Ok(inspect_header(
            fmt,
            byte_len,
            &iopts,
            InspectScalarStyle::Full,
        ));
    }
    let ra = into_ra(src, o.max_memory)?;
    inspect_read_at(ra, fmt, &iopts, InspectScalarStyle::Full, cancel::token())
        .map_err(|e| map_inspect_err(&name, e))
}

pub(crate) fn run_inspect(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    if o.walked && o.files.is_empty() {
        return Err(E::usage("stury: no supported files found in directory"));
    }
    if o.files.is_empty() && io::stdin().is_terminal() {
        return Err(E::usage(
            "stury: inspect requires input file(s) or piped stdin",
        ));
    }
    let vals: Vec<ScalarValue> = input_files(o)
        .into_iter()
        .map(|fp| {
            let eff = resolve_opt_for_file(o, cfg, fp);
            inspect_one(fp, &eff)
        })
        .collect::<Result<_, _>>()?;
    emit_scalar_report(o, &vals)
}
