//! `stury anonymize` thin CLI shell (`#![forbid(unsafe_code)]`).
//!
//! Handles secret key loading (`--key-env`, `--key-file`, `--secret-key`, `--seed`),
//! Unix permission warnings on `--key-file`, 4 KiB key-file ceiling, CST-preserving edits
//! for `HAS_CST` formats, streaming rewrite for NDJSON/CSV/TSV, opt-in `--detect`/`--detect-only`,
//! and `--report-file <PATH | ->` audit report output (zero raw secrets or values).

#![forbid(unsafe_code)]

use std::io::{self as stdio, Write};

use stury::host::ByteWrite;
use stury::model::format::{CapFlags, FormatId};
use stury::model::write::WriteError;
use stury::ops::anonymize::{
    AnonMode, AnonRule, AnonymizeError, AnonymizeOptions, AnonymizeReport, Anonymizer,
    derive_seed_key, format_rule_path, parse_key_spec, parse_rules_toml, rules_from_schema,
};
use stury::ops::schema::{EmptyResolver, SchemaLoadOptions, parse_json_schema};

use super::RunExit;
use super::args::{CliDupsPolicy, CliOptions, OutputFormat};
use super::diag::{CliError, EXIT_OK, EXIT_RUNTIME};
use super::input::{Res, map_write_err};
use super::io::{open_input_cli, read_file_bounded};
use super::out::OutWriter;

const MAX_KEY_FILE_BYTES: usize = 4_096;

/// Executes `stury anonymize`.
pub(crate) fn run_anonymize(o: &CliOptions) -> Res {
    if o.anon_emit_map {
        return Err(CliError::usage(
            "stury: --emit-map is refused: reversible mapping vaults are not supported by stury anonymize",
        ));
    }
    if o.files.len() > 1 {
        return Err(CliError::usage(
            "stury: anonymize accepts at most one input file",
        ));
    }

    let path = o.files.first().map(String::as_str);
    let mut src = open_input_cli(path, o)?;
    let fmt = src.detect_format(o.from, path);
    let input_bytes = src.read_all_bounded(o.max_memory)?;

    // Opt-in `--detect-only` does not require a secret key and emits zero raw values.
    if o.anon_detect_only {
        let findings = if fmt == FormatId::Json {
            Anonymizer::detect_json(&input_bytes).map_err(map_anon_err)?
        } else if fmt == FormatId::Ndjson {
            Anonymizer::detect_line_stream(&input_bytes, false).map_err(map_anon_err)?
        } else if fmt == FormatId::Rfc7464 {
            Anonymizer::detect_line_stream(&input_bytes, true).map_err(map_anon_err)?
        } else {
            return Err(CliError::usage(format!(
                "stury: --detect-only supports json, ndjson, or json-seq input (got {})",
                fmt.name()
            )));
        };
        let mut json = String::from("{\"findings\":[");
        for (i, f) in findings.iter().enumerate() {
            if i > 0 {
                json.push(',');
            }
            json.push_str("{\"path\":");
            push_json_str(&mut json, &f.path);
            json.push_str(",\"class\":");
            push_json_str(&mut json, f.suggested_class.name());
            json.push_str(&format!(
                ",\"inspected\":{},\"matched\":{},\"name_hint\":{}}}",
                f.inspected, f.matched, f.name_hint
            ));
        }
        json.push_str("]}\n");
        let mut out = OutWriter::for_options(o)?;
        if let Err(e) = out.write_all(json.as_bytes()) {
            return map_write_err(WriteError::Io(e));
        }
        if let Err(e) = out.flush_final() {
            return map_write_err(WriteError::Io(e));
        }
        return Ok(RunExit::Code(EXIT_OK));
    }

    let (key, mode) = load_key(o)?;
    let mut rules = load_rules(o, fmt, &input_bytes)?;
    for r in &mut rules {
        if o.anon_per_field {
            r.per_field = true;
        }
    }

    let anon_opts = AnonymizeOptions {
        rules,
        per_field: o.anon_per_field,
        preserve_ipv4_prefix: o.anon_preserve_prefix,
        full_ip_space: o.anon_full_ip_space,
        phone_full_hash: o.anon_phone_full_hash,
        per_entity_shift: o.anon_per_entity_shift.clone(),
        max_memory_bytes: o.max_memory.unwrap_or(64 * 1024 * 1024),
        salt_tag: o.anon_salt_key.clone(),
    };
    let mut anon = Anonymizer::new(&key, mode, anon_opts).map_err(map_anon_err)?;
    let dups_refuse = o.dups == CliDupsPolicy::Refuse;

    let (out_bytes, report) = match o.to {
        Some(OutputFormat::Format(FormatId::Ndjson)) => match fmt {
            FormatId::Rfc7464 => anon
                .anonymize_rfc7464_as(&input_bytes, dups_refuse, false)
                .map_err(map_anon_err)?,
            FormatId::Ndjson => anon
                .anonymize_ndjson(&input_bytes, dups_refuse)
                .map_err(map_anon_err)?,
            _ => {
                return Err(CliError::usage(format!(
                    "stury: anonymize does not support converting {} to ndjson",
                    fmt.name()
                )));
            }
        },
        Some(OutputFormat::Format(FormatId::Rfc7464)) => match fmt {
            FormatId::Rfc7464 => anon
                .anonymize_rfc7464(&input_bytes, dups_refuse)
                .map_err(map_anon_err)?,
            FormatId::Ndjson => anon
                .anonymize_ndjson_as(&input_bytes, dups_refuse, true)
                .map_err(map_anon_err)?,
            _ => {
                return Err(CliError::usage(format!(
                    "stury: anonymize does not support converting {} to json-seq",
                    fmt.name()
                )));
            }
        },
        Some(OutputFormat::Format(to_fmt)) if to_fmt != fmt => {
            return Err(CliError::usage(format!(
                "stury: anonymize does not support cross-format conversion ({} to {})",
                fmt.name(),
                to_fmt.name()
            )));
        }
        Some(OutputFormat::Raw | OutputFormat::Table | OutputFormat::Markdown) => {
            return Err(CliError::usage(
                "stury: anonymize does not support raw/table/markdown output format",
            ));
        }
        _ if fmt == FormatId::Rfc7464 => anon
            .anonymize_rfc7464(&input_bytes, dups_refuse)
            .map_err(map_anon_err)?,
        _ if fmt == FormatId::Ndjson => anon
            .anonymize_ndjson(&input_bytes, dups_refuse)
            .map_err(map_anon_err)?,
        _ if matches!(fmt, FormatId::Csv | FormatId::Tsv) => {
            anonymize_delimited(&mut anon, &input_bytes, fmt, dups_refuse)?
        }
        _ if fmt.caps().flags.contains(CapFlags::HAS_CST) => anon
            .anonymize_cst(&input_bytes, fmt, dups_refuse)
            .map_err(map_anon_err)?,
        _ => {
            return Err(map_anon_err(AnonymizeError::UnsupportedFormat(format!(
                "{} is not supported by stury anonymize (expected CST format, ndjson, json-seq, csv, or tsv)",
                fmt.name()
            ))));
        }
    };

    // Emit warnings on stderr (zero raw values or keys).
    for w in &report.warnings {
        let _ = writeln!(stdio::stderr().lock(), "stury: warning: {w}");
    }

    let mut out = OutWriter::for_options(o)?;
    if let Err(e) = out.write_all(&out_bytes) {
        return map_write_err(WriteError::Io(e));
    }
    if let Err(e) = out.flush_final() {
        return map_write_err(WriteError::Io(e));
    }

    if let Some(ref rep_dest) = o.anon_report_file {
        write_report(rep_dest, &report)?;
    }

    Ok(RunExit::Code(EXIT_OK))
}

fn load_key(o: &CliOptions) -> Result<(Vec<u8>, AnonMode), CliError> {
    let sources = usize::from(o.anon_key_env.is_some())
        + usize::from(o.anon_key_file.is_some())
        + usize::from(o.anon_secret_key.is_some())
        + usize::from(o.seed.is_some());
    if sources > 1 {
        return Err(CliError::usage(
            "stury: specify only one key source (--key-env, --key-file, --secret-key, or --seed)",
        ));
    }
    if let Some(ref var) = o.anon_key_env {
        let val = std::env::var(var).map_err(|_| {
            CliError::usage(format!(
                "stury: --key-env: environment variable '{var}' is not set or invalid UTF-8"
            ))
        })?;
        let key = parse_key_spec(&val).map_err(map_anon_err)?;
        warn_short_key(&key);
        return Ok((key, AnonMode::Pseudonymize));
    }
    if let Some(ref kf) = o.anon_key_file {
        use std::io::Read;
        let file = std::fs::File::open(kf)
            .map_err(|e| CliError::usage(format!("stury: --key-file: cannot open '{kf}': {e}")))?;
        let meta = file
            .metadata()
            .map_err(|e| CliError::usage(format!("stury: --key-file: cannot stat '{kf}': {e}")))?;
        if meta.is_file() && meta.len() > MAX_KEY_FILE_BYTES as u64 {
            return Err(CliError::usage(format!(
                "stury: --key-file: '{kf}' is {} bytes, exceeding maximum {MAX_KEY_FILE_BYTES} bytes",
                meta.len()
            )));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = meta.permissions().mode();
            if meta.is_file() && (mode & 0o077) != 0 {
                let _ = writeln!(
                    stdio::stderr().lock(),
                    "stury: warning: --key-file '{kf}' is accessible by group/other (mode {:04o}); recommend chmod 600",
                    mode & 0o777
                );
            }
        }
        // Bounded FIFO-safe read: reads at most MAX_KEY_FILE_BYTES + 1 bytes.
        let mut raw = Vec::with_capacity(64);
        file.take((MAX_KEY_FILE_BYTES as u64) + 1)
            .read_to_end(&mut raw)
            .map_err(|e| CliError::usage(format!("stury: --key-file: cannot read '{kf}': {e}")))?;
        if raw.len() > MAX_KEY_FILE_BYTES {
            return Err(CliError::usage(format!(
                "stury: --key-file: '{kf}' exceeds maximum {MAX_KEY_FILE_BYTES} bytes"
            )));
        }
        let s = std::str::from_utf8(&raw).map_err(|_| {
            CliError::usage(format!("stury: --key-file: '{kf}' is not valid UTF-8"))
        })?;
        // Trim at most one trailing `\r?\n`.
        let trimmed = s
            .strip_suffix("\r\n")
            .or_else(|| s.strip_suffix('\n'))
            .unwrap_or(s);
        let key = parse_key_spec(trimmed).map_err(map_anon_err)?;
        warn_short_key(&key);
        return Ok((key, AnonMode::Pseudonymize));
    }
    if let Some(ref sk) = o.anon_secret_key {
        let _ = writeln!(
            stdio::stderr().lock(),
            "stury: warning: --secret-key exposes key material in shell history and process listings; prefer --key-env or --key-file"
        );
        let key = parse_key_spec(sk).map_err(map_anon_err)?;
        warn_short_key(&key);
        return Ok((key, AnonMode::Pseudonymize));
    }
    if let Some(seed) = o.seed {
        let _ = writeln!(
            stdio::stderr().lock(),
            "stury: warning: --seed runs in non-secret 'seeded-test' mode; do not use for production data"
        );
        return Ok((derive_seed_key(seed).to_vec(), AnonMode::SeededTest));
    }
    Err(CliError::usage(
        "stury: anonymize requires an explicit key source (--key-env, --key-file, --secret-key, or --seed)",
    )
    .with_hint(
        "export STURY_ANON_KEY=\"hex:$(openssl rand -hex 32)\" && stury anonymize --key-env STURY_ANON_KEY ...",
    ))
}

fn warn_short_key(key: &[u8]) {
    if key.len() < 32 {
        let _ = writeln!(
            stdio::stderr().lock(),
            "stury: warning: anonymization key is {} bytes (< 32 recommended)",
            key.len()
        );
    }
}

fn load_rules(
    o: &CliOptions,
    fmt: FormatId,
    input_bytes: &[u8],
) -> Result<Vec<AnonRule>, CliError> {
    let mut rules = Vec::new();
    // Highest precedence: inline --rule flags.
    for r in &o.anon_rules {
        rules.push(AnonRule::parse_cli(r).map_err(map_anon_err)?);
    }
    // Next: --rules <toml>.
    if let Some(ref rf) = o.anon_rules_file {
        let bytes = read_file_bounded(rf, o.max_memory)?;
        let txt = std::str::from_utf8(&bytes)
            .map_err(|_| CliError::usage(format!("stury: --rules '{rf}' is not valid UTF-8")))?;
        rules.extend(parse_rules_toml(txt).map_err(map_anon_err)?);
    }
    // Next: --schema <file> (if schema-validate compiled).
    if let Some(ref sp) = o.schema_path {
        let bytes = read_file_bounded(sp, o.max_memory)?;
        let doc = parse_json_schema(&bytes, &SchemaLoadOptions::default(), &EmptyResolver)
            .map_err(|e| CliError::usage(format!("stury: --schema '{sp}' failed to parse: {e}")))?;
        rules.extend(rules_from_schema(&doc));
    }
    // Lowest precedence (strictly opt-in): --detect.
    if o.anon_detect {
        let findings = if fmt == FormatId::Json {
            Anonymizer::detect_json(input_bytes).map_err(map_anon_err)?
        } else if fmt == FormatId::Ndjson {
            Anonymizer::detect_line_stream(input_bytes, false).map_err(map_anon_err)?
        } else if fmt == FormatId::Rfc7464 {
            Anonymizer::detect_line_stream(input_bytes, true).map_err(map_anon_err)?
        } else {
            return Err(CliError::usage(format!(
                "stury: --detect supports json, ndjson, or json-seq input (got {})",
                fmt.name()
            )));
        };
        for f in findings {
            if !rules.iter().any(|r| r.pattern == f.path) {
                rules.push(AnonRule {
                    pattern: f.path,
                    class: f.suggested_class,
                    per_field: false,
                });
            }
        }
    }
    Ok(rules)
}

fn anonymize_delimited(
    anon: &mut Anonymizer,
    input: &[u8],
    fmt: FormatId,
    dups_refuse: bool,
) -> Result<(Vec<u8>, AnonymizeReport), CliError> {
    let delim_byte = if fmt == FormatId::Tsv { b'\t' } else { b',' };
    let delim = delim_byte as char;
    if input.iter().all(|b| b.is_ascii_whitespace()) {
        return Ok((Vec::new(), anon.empty_report()));
    }
    // Use the crate's RFC 4180 SIMD CSV/TSV parser (handles quoted commas, escaped quotes, CRLF, BOM).
    let opts = stury::formats::csv::CsvOptions {
        delimiter: Some(delim_byte),
        quote: b'"',
        has_header: Some(true),
        reject_errors: true,
        all_strings: true,
        ..Default::default()
    };
    let (schema, batches) = stury::formats::csv::read_csv_batches(
        input,
        opts,
        None,
        Vec::new(),
        &stury::host::InlineExecutor,
        super::cancel::token(),
    )
    .map_err(|e| match e {
        stury::formats::csv::CsvError::Cancelled => super::cancel::cancelled_error(),
        other => CliError::with_code(EXIT_RUNTIME, format!("stury: anonymize CSV error: {other}")),
    })?;
    let headers: Vec<String> = schema.columns.iter().map(|c| c.name.clone()).collect();
    if dups_refuse {
        let mut seen = std::collections::BTreeSet::new();
        for h in &headers {
            if !seen.insert(h.as_str()) {
                return Err(map_anon_err(AnonymizeError::DuplicateKey(
                    format_rule_path(std::slice::from_ref(h)),
                )));
            }
        }
    }
    let mut rows: Vec<Vec<String>> = Vec::new();
    for batch in &batches {
        let num_cols = batch.columns.len();
        for r in 0..batch.len() {
            let mut row = Vec::with_capacity(num_cols);
            for c in &batch.columns {
                let val = match c.slice_row_scalar(r) {
                    stury::model::columnar::ScalarValue::Null
                    | stury::model::columnar::ScalarValue::Absent => String::new(),
                    stury::model::columnar::ScalarValue::Utf8(s) => s,
                    other => format!("{other:?}"),
                };
                row.push(val);
            }
            rows.push(row);
        }
    }
    let (new_rows, report) = anon
        .anonymize_records(&headers, &rows)
        .map_err(map_anon_err)?;
    let drop_mask: Vec<bool> = headers
        .iter()
        .map(|h| {
            anon.match_rule(std::slice::from_ref(h))
                .is_some_and(|r| r.class == stury::ops::anonymize::AnonClass::Drop)
        })
        .collect();
    let mut out = String::new();
    let kept_headers: Vec<&str> = headers
        .iter()
        .enumerate()
        .filter_map(|(i, h)| (!drop_mask[i]).then_some(h.as_str()))
        .collect();
    push_csv_line(&mut out, kept_headers.into_iter(), delim);
    for row in &new_rows {
        push_csv_line(&mut out, row.iter().map(String::as_str), delim);
    }
    Ok((out.into_bytes(), report))
}

fn push_csv_line<'a>(out: &mut String, fields: impl Iterator<Item = &'a str>, delim: char) {
    for (i, f) in fields.enumerate() {
        if i > 0 {
            out.push(delim);
        }
        if f.contains(delim) || f.contains('"') || f.contains('\n') || f.contains('\r') {
            out.push('"');
            for ch in f.chars() {
                if ch == '"' {
                    out.push('"');
                }
                out.push(ch);
            }
            out.push('"');
        } else {
            out.push_str(f);
        }
    }
    out.push('\n');
}

fn write_report(dest: &str, report: &AnonymizeReport) -> Result<(), CliError> {
    let mut bytes = report.to_json().into_bytes();
    bytes.push(b'\n');
    if dest == "-" {
        let mut stderr = stdio::stderr().lock();
        stderr
            .write_all(&bytes)
            .and_then(|()| stderr.flush())
            .map_err(|e| CliError::runtime(format!("stury: failed to write report: {e}")))?;
        return Ok(());
    }
    std::fs::write(dest, &bytes)
        .map_err(|e| CliError::runtime(format!("stury: failed to write report '{dest}': {e}")))
}

fn map_anon_err(e: AnonymizeError) -> CliError {
    match e {
        AnonymizeError::InvalidKey(_)
        | AnonymizeError::InvalidRule(_)
        | AnonymizeError::UnsupportedFormat(_) => CliError::usage(format!("stury: {e}")),
        AnonymizeError::DuplicateKey(_)
        | AnonymizeError::Parse(_)
        | AnonymizeError::Edit(_)
        | AnonymizeError::BudgetExceeded(_) => {
            CliError::with_code(EXIT_RUNTIME, format!("stury: {e}"))
        }
    }
}

fn push_json_str(out: &mut String, s: &str) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}
