//! Zero-scan `stury inspect [FILE...]` subcommand and shared `serve`/`mcp` shape inspection.

#![forbid(unsafe_code)]

use std::io::{self, IsTerminal};
use std::sync::Arc;

use stury::host::{CancelToken, ReadAt};
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::model::format::FormatId;
use stury::ops::inspect::{
    InspectError, InspectOptions, InspectScalarStyle, format_has_detail, inspect_header,
    inspect_read_at,
};
#[cfg(not(target_family = "wasm"))]
use stury::ops::inspect::{inspect_bytes, inspect_scalar_shape};

pub(crate) fn logical_type_str(ty: &LogicalType) -> String {
    stury::ops::format_logical_type(ty, false, true)
}

use super::args::CliOptions;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::CliError as E;
use super::input::{
    Res, emit_scalar_report, input_files, into_ra, map_source_err, read_opts_from_cli, ss, su,
};
use super::io::open_input_cli;

const CSV_EXACT_LEN_MAX_BYTES: u64 = 32 * 1024;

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

fn augment_tabular_shape(
    sv: &mut ScalarValue,
    fmt: FormatId,
    small_csv: Option<&[u8]>,
    o: &CliOptions,
) {
    let ScalarValue::Struct(fs) = sv else { return };
    if let Some(n) = fs.iter().find_map(|(k, v)| match (k.as_ref(), v) {
        ("rows", ScalarValue::UInt64(n)) => Some(*n),
        _ => None,
    }) {
        fs.extend([ss("root_kind", "array"), su("len", n)]);
    } else if matches!(fmt, FormatId::Csv | FormatId::Tsv) {
        fs.push(ss("root_kind", "array"));
        if let Some(b) = small_csv
            && let Ok((ScalarValue::List(rows), _)) = super::eval::decode_doc_bytes(b, fmt, o)
        {
            fs.push(su("len", rows.len() as u64));
        }
    }
}

fn inspect_detail_ra(
    ra: Arc<dyn ReadAt>,
    fmt: FormatId,
    iopts: &InspectOptions,
    augment: Option<&CliOptions>,
    tok: &dyn CancelToken,
) -> Result<ScalarValue, InspectError> {
    let mut sv = inspect_read_at(Arc::clone(&ra), fmt, iopts, InspectScalarStyle::Full, tok)?;
    if let Some(o) = augment {
        let small = (matches!(fmt, FormatId::Csv | FormatId::Tsv)
            && ra.len() <= CSV_EXACT_LEN_MAX_BYTES)
            .then(|| {
                let mut buf = vec![0u8; ra.len() as usize];
                (buf.is_empty() || ra.read_exact_at(0, &mut buf).is_ok()).then_some(buf)
            })
            .flatten();
        augment_tabular_shape(&mut sv, fmt, small.as_deref(), o);
    }
    Ok(sv)
}

fn inspect_one(fp: Option<&str>, o: &CliOptions) -> Result<ScalarValue, E> {
    cancel::check_cancelled()?;
    if let Some(path) = fp
        && super::db::is_dbsty_dir(path)
    {
        return super::db::inspect_dbsty(path);
    }
    let mut src = open_input_cli(fp, o)?;
    let (name, byte_len, comp) = (src.name().to_owned(), src.byte_len(), src.compression());
    let fmt = src.detect_format(o.from, fp);
    let iopts = InspectOptions {
        read: read_opts_from_cli(o)?,
        compression: Some(comp),
        sniff: src.sniff_info().cloned(),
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
    inspect_detail_ra(ra, fmt, &iopts, None, cancel::token()).map_err(|e| map_inspect_err(&name, e))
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
        .map(|fp| inspect_one(fp, &resolve_opt_for_file(o, cfg, fp)))
        .collect::<Result<_, _>>()?;
    emit_scalar_report(o, &vals)
}

#[cfg(not(target_family = "wasm"))]
pub(crate) enum InspectShapeError {
    Cancelled,
    Message(String),
}

#[cfg(not(target_family = "wasm"))]
fn map_shape_err(err: InspectError) -> InspectShapeError {
    match err {
        InspectError::Cancelled => InspectShapeError::Cancelled,
        other => InspectShapeError::Message(other.to_string()),
    }
}

/// Shared inspect helper for inline bytes used by `serve`/`mcp`.
#[cfg(not(target_family = "wasm"))]
pub(crate) fn inspect_bytes_shape(
    raw: &[u8],
    fmt: FormatId,
    iopts: &InspectOptions,
    o: &CliOptions,
    tok: &dyn CancelToken,
) -> Result<ScalarValue, InspectShapeError> {
    if format_has_detail(fmt) {
        let mut sv = inspect_bytes(raw, fmt, iopts, InspectScalarStyle::Full, tok, None)
            .map_err(map_shape_err)?;
        let small = (matches!(fmt, FormatId::Csv | FormatId::Tsv)
            && (raw.len() as u64) <= CSV_EXACT_LEN_MAX_BYTES)
            .then_some(raw);
        augment_tabular_shape(&mut sv, fmt, small, o);
        return Ok(sv);
    }
    let (sc, _) = super::eval::decode_doc_bytes(raw, fmt, o).map_err(InspectShapeError::Message)?;
    Ok(inspect_scalar_shape(&sc, fmt, raw.len() as u64))
}

/// Shared inspect helper for random-access files used by `serve`/`mcp`.
#[cfg(not(target_family = "wasm"))]
pub(crate) fn inspect_read_at_shape(
    ra: Arc<dyn ReadAt>,
    label: &str,
    fmt: FormatId,
    iopts: &InspectOptions,
    max_file_bytes: usize,
    o: &CliOptions,
    tok: &dyn CancelToken,
) -> Result<ScalarValue, InspectShapeError> {
    if format_has_detail(fmt) {
        return inspect_detail_ra(ra, fmt, iopts, Some(o), tok).map_err(map_shape_err);
    }
    if ra.len() > max_file_bytes as u64 {
        return Err(InspectShapeError::Message(format!(
            "file '{label}' exceeds max file size ({max_file_bytes} bytes)"
        )));
    }
    let len = usize::try_from(ra.len())
        .map_err(|_| InspectShapeError::Message(String::from("file exceeds addressable memory")))?;
    let mut raw = vec![0u8; len];
    if len > 0 {
        ra.read_exact_at(0, &mut raw)
            .map_err(|e| InspectShapeError::Message(e.to_string()))?;
    }
    inspect_bytes_shape(&raw, fmt, iopts, o, tok)
}
