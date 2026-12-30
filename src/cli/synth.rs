//! `stury synth` thin CLI shell (`#![forbid(unsafe_code)]`).
//!
//! Generates deterministic synthetic datasets from JSON Schema (`--schema`), privacy-aware
//! sketch profiles (`--sketch`), or sampled data (`--sample`). `--emit-sketch` omits raw
//! `FlatKll<f64>` samples and `str_top_k` strings unless `--include-kll` / `--include-categories`
//! are explicitly opted in (printing warnings on stderr).

#![forbid(unsafe_code)]

use std::collections::HashMap;
use std::io::{self as stdio, Write};
use std::sync::Mutex;

use stury::host::{ByteWrite, Executor, ThreadPoolExecutor};
use stury::model::format::FormatId;
use stury::model::write::{WriteError, WriteOptions, write_tape_json_at};
use stury::ops::schema::{EmptyResolver, InferOptions, SchemaInferrer, SchemaLoadOptions};
use stury::ops::synth::{
    PreparedSynthSource, SYNTH_MORSEL_ROWS, SynthError, SynthLimits, SynthOptions, SynthProfile,
    SynthSource, generate_row_json_prepared,
};

use super::RunExit;
use super::args::{CliOptions, OutputFormat};
use super::diag::{CliError, EXIT_OK, EXIT_RUNTIME};
use super::input::{Res, map_write_err};
use super::io::{open_input_cli, read_file_bounded};
use super::out::{OutWriter, push_csv_field};

fn infer_profile_from_sample(
    o: &CliOptions,
    sample_path: Option<&str>,
    seed: u64,
    include_categories: bool,
    include_kll: bool,
    ctx: &str,
) -> Result<SynthProfile, CliError> {
    let mut src = open_input_cli(sample_path, o)?;
    let fmt = src.detect_format(o.from, sample_path);
    let bytes = src.read_all_bounded(o.max_memory)?;
    let mut infer_opts = InferOptions::default();
    infer_opts.seed = seed;
    let mut inf = SchemaInferrer::new(infer_opts);
    if fmt == FormatId::Ndjson {
        inf.observe_ndjson(&bytes)
            .map_err(|e| CliError::runtime(format!("stury: synth {ctx} failed: {e}")))?;
    } else {
        inf.observe_json(&bytes)
            .map_err(|e| CliError::runtime(format!("stury: synth {ctx} failed: {e}")))?;
    }
    Ok(SynthProfile::from_inferrer(
        &inf,
        include_categories,
        include_kll,
    ))
}

/// Executes `stury synth`.
pub(crate) fn run_synth(o: &CliOptions) -> Res {
    // Handle `--emit-sketch` mode (infer from --sample or single positional file).
    if let Some(ref emit_path) = o.synth_emit_sketch {
        if o.synth_sample.is_some() && !o.files.is_empty() {
            return Err(CliError::usage(
                "stury: synth --emit-sketch does not accept positional input files when --sample is set",
            ));
        }
        if o.synth_sample.is_none() && o.files.len() > 1 {
            return Err(CliError::usage(
                "stury: synth --emit-sketch accepts at most one input file",
            ));
        }
        let sample_path = o
            .synth_sample
            .as_deref()
            .or_else(|| o.files.first().map(String::as_str));
        let seed = o.seed.unwrap_or(0x57_55_52_59);
        if o.synth_include_kll {
            let _ = writeln!(
                stdio::stderr().lock(),
                "stury: warning: --include-kll embeds raw numeric sample values in the sketch file"
            );
        }
        if o.synth_include_categories {
            let _ = writeln!(
                stdio::stderr().lock(),
                "stury: warning: --include-categories embeds raw string values in the sketch file"
            );
        }
        let prof = infer_profile_from_sample(
            o,
            sample_path,
            seed,
            o.synth_include_categories,
            o.synth_include_kll,
            "infer",
        )?;
        let encoded = prof.encode();
        std::fs::write(emit_path, &encoded).map_err(|e| {
            CliError::runtime(format!("stury: failed to write sketch '{emit_path}': {e}"))
        })?;
        return Ok(RunExit::Code(EXIT_OK));
    }

    if !o.files.is_empty() {
        return Err(CliError::usage(
            "stury: synth does not accept positional input files in generation mode",
        ));
    }
    let out_fmt = match o.to {
        None | Some(OutputFormat::Format(FormatId::Ndjson)) => FormatId::Ndjson,
        Some(OutputFormat::Format(f @ (FormatId::Json | FormatId::Csv | FormatId::Tsv))) => f,
        Some(_) => {
            return Err(CliError::usage(
                "stury: synth supports --to ndjson, json, csv, or tsv",
            ));
        }
    };

    let limits = SynthLimits {
        max_rows: o.synth_max_rows.unwrap_or(10_000_000),
        max_output_bytes: o.synth_max_output_bytes.unwrap_or(1024 * 1024 * 1024),
        max_depth: o.max_depth.unwrap_or(32),
        max_array_len: o.synth_max_array_len.unwrap_or(64),
        max_map_entries: o.synth_max_map_entries.unwrap_or(64),
        max_string_len: o.synth_max_string_len.unwrap_or(256),
        max_pattern_steps: o.synth_max_pattern_steps.unwrap_or(1_024),
        max_ref_expansions_per_row: o.synth_max_ref_expansions.unwrap_or(512),
    }
    .clamped();

    let rows = o.synth_rows.unwrap_or(10);
    if rows > limits.max_rows {
        return Err(CliError::usage(format!(
            "stury: --rows {rows} exceeds --max-rows {}",
            limits.max_rows
        )));
    }
    let opts = SynthOptions {
        seed: o.seed.unwrap_or(0x517c_c1b7_2722_0a95),
        rows,
        limits,
        fallback_pattern: o.synth_fallback_pattern.clone(),
    };

    let schema_doc;
    let profile;
    let source = if let Some(ref sp) = o.schema_path {
        let bytes = read_file_bounded(sp, o.max_memory)?;
        #[allow(clippy::field_reassign_with_default)]
        let load_opts = {
            let mut load_opts = SchemaLoadOptions::default();
            load_opts.dialect = o.schema_draft;
            load_opts.root_name = o.proto_message.clone();
            load_opts
        };
        let dialect =
            super::schema::detect_schema_dialect(sp, &bytes, o.schema_draft, o.schema_dtd);
        schema_doc = super::schema::load_schema_bytes(&bytes, dialect, &load_opts, &EmptyResolver)
            .map_err(|e| CliError::usage(format!("stury: --schema '{sp}' failed to parse: {e}")))?;
        SynthSource::Schema(&schema_doc)
    } else if let Some(ref skp) = o.synth_sketch {
        let bytes = read_file_bounded(skp, o.max_memory)?;
        profile = SynthProfile::decode(&bytes)
            .map_err(|e| CliError::usage(format!("stury: --sketch '{skp}': {e}")))?;
        SynthSource::Profile(&profile)
    } else if let Some(ref smp) = o.synth_sample {
        profile = infer_profile_from_sample(
            o,
            Some(smp),
            opts.seed,
            o.synth_include_categories,
            o.synth_include_kll,
            "sample",
        )?;
        SynthSource::Profile(&profile)
    } else {
        return Err(CliError::usage(
            "stury: synth requires one of --schema, --sketch, or --sample (or --emit-sketch)",
        ));
    };

    let threads = o.threads.unwrap_or(1).max(1);
    let prepared = source.prepare();
    let pool = (threads > 1 && rows >= 64).then(|| ThreadPoolExecutor::new(threads));

    let mut out = OutWriter::for_options(o)?;
    let mut emitted_bytes = 0u64;
    let mut total_fallbacks = 0u64;

    if out_fmt == FormatId::Json {
        emitted_bytes = emitted_bytes.saturating_add(1);
        if emitted_bytes > limits.max_output_bytes {
            return Err(CliError::with_code(
                EXIT_RUNTIME,
                format!(
                    "stury: synth output exceeded --max-output-bytes ({})",
                    limits.max_output_bytes
                ),
            ));
        }
        if let Err(e) = out.write_all(b"[") {
            return map_write_err(WriteError::Io(e));
        }
    }

    let delim = if out_fmt == FormatId::Tsv {
        b'\t'
    } else {
        b','
    };
    let initial_headers = matches!(out_fmt, FormatId::Csv | FormatId::Tsv)
        .then(|| prepared.csv_headers())
        .flatten();
    let mut csv_state = CsvRowScratch::new(initial_headers);
    if csv_state.headers.is_some() {
        csv_state.write_header(delim);
        emitted_bytes = emitted_bytes.saturating_add(csv_state.line_buf.len() as u64);
        if emitted_bytes > limits.max_output_bytes {
            return Err(CliError::with_code(
                EXIT_RUNTIME,
                format!(
                    "stury: synth output exceeded --max-output-bytes ({})",
                    limits.max_output_bytes
                ),
            ));
        }
        if let Err(e) = out.write_all(&csv_state.line_buf) {
            return map_write_err(WriteError::Io(e));
        }
        csv_state.header_emitted = true;
    }

    let check_cap = |emitted: u64, limit: u64| -> Result<(), CliError> {
        if emitted > limit {
            Err(CliError::with_code(
                EXIT_RUNTIME,
                format!("stury: synth output exceeded --max-output-bytes ({limit})"),
            ))
        } else {
            Ok(())
        }
    };

    let mut row_start = 0u64;
    while row_start < rows {
        super::cancel::check_cancelled()?;
        let count = (rows - row_start).min(SYNTH_MORSEL_ROWS as u64) as usize;
        let (morsel_rows, morsel_fallbacks) =
            generate_morsel(&prepared, &opts, row_start, count, threads, pool.as_ref())?;
        total_fallbacks = total_fallbacks.saturating_add(morsel_fallbacks);

        for (i, row_bytes) in morsel_rows.into_iter().enumerate() {
            let global_idx = row_start + i as u64;
            match out_fmt {
                FormatId::Json => {
                    let prefix_len = u64::from(global_idx > 0);
                    emitted_bytes =
                        emitted_bytes.saturating_add(prefix_len + row_bytes.len() as u64);
                    check_cap(emitted_bytes, limits.max_output_bytes)?;
                    if global_idx > 0
                        && let Err(e) = out.write_all(b",")
                    {
                        return map_write_err(WriteError::Io(e));
                    }
                    if let Err(e) = out.write_all(&row_bytes) {
                        return map_write_err(WriteError::Io(e));
                    }
                }
                FormatId::Csv | FormatId::Tsv => {
                    csv_state.format_row(&row_bytes, delim)?;
                    emitted_bytes = emitted_bytes.saturating_add(csv_state.line_buf.len() as u64);
                    check_cap(emitted_bytes, limits.max_output_bytes)?;
                    if let Err(e) = out.write_all(&csv_state.line_buf) {
                        return map_write_err(WriteError::Io(e));
                    }
                }
                _ => {
                    emitted_bytes = emitted_bytes.saturating_add(row_bytes.len() as u64 + 1);
                    check_cap(emitted_bytes, limits.max_output_bytes)?;
                    if let Err(e) = out
                        .write_all(&row_bytes)
                        .and_then(|()| out.write_all(b"\n"))
                    {
                        return map_write_err(WriteError::Io(e));
                    }
                }
            }
        }
        row_start += count as u64;
    }

    if out_fmt == FormatId::Json {
        emitted_bytes = emitted_bytes.saturating_add(2);
        if emitted_bytes > limits.max_output_bytes {
            return Err(CliError::with_code(
                EXIT_RUNTIME,
                format!(
                    "stury: synth output exceeded --max-output-bytes ({})",
                    limits.max_output_bytes
                ),
            ));
        }
        if let Err(e) = out.write_all(b"]\n") {
            return map_write_err(WriteError::Io(e));
        }
    }
    if let Err(e) = out.flush_final() {
        return map_write_err(WriteError::Io(e));
    }

    if total_fallbacks > 0 {
        let _ = writeln!(
            stdio::stderr().lock(),
            "stury: warning: used --fallback-pattern {total_fallbacks} time(s)"
        );
    }

    Ok(RunExit::Code(EXIT_OK))
}

fn generate_morsel(
    source: &PreparedSynthSource<'_>,
    opts: &SynthOptions,
    row_start: u64,
    count: usize,
    threads: usize,
    pool: Option<&ThreadPoolExecutor>,
) -> Result<(Vec<Vec<u8>>, u64), CliError> {
    let Some(exec) = pool.filter(|_| threads > 1 && count >= 64) else {
        let mut rows = Vec::with_capacity(count);
        let mut fb = 0u64;
        for i in 0..count {
            if (i & 63) == 0 {
                super::cancel::check_cancelled()?;
            }
            let r = generate_row_json_prepared(source, opts, row_start + i as u64, &mut fb)
                .map_err(map_synth_err)?;
            rows.push(r);
        }
        return Ok((rows, fb));
    };
    // Bounded parallel morsel generation via reusable ThreadPoolExecutor, preserving exact row order.
    let workers = threads.min(count);
    type MorselOut = (usize, Result<(Vec<Vec<u8>>, u64), SynthError>);
    let collected: Mutex<Vec<MorselOut>> = Mutex::new(Vec::with_capacity(workers));
    let cancelled = std::sync::atomic::AtomicBool::new(false);
    exec.run_parallel(workers, &|worker_id, active_workers| {
        if super::cancel::is_cancelled() {
            cancelled.store(true, std::sync::atomic::Ordering::Release);
            return;
        }
        let chunk = count.div_ceil(active_workers);
        let lo = worker_id.saturating_mul(chunk);
        if lo >= count {
            return;
        }
        let hi = lo.saturating_add(chunk).min(count);
        let res = (|| {
            let mut rows = Vec::with_capacity(hi - lo);
            let mut fb = 0u64;
            for i in lo..hi {
                if ((i - lo) & 63) == 0 && super::cancel::is_cancelled() {
                    cancelled.store(true, std::sync::atomic::Ordering::Release);
                    break;
                }
                let r = generate_row_json_prepared(source, opts, row_start + i as u64, &mut fb)?;
                rows.push(r);
            }
            Ok((rows, fb))
        })();
        if let Ok(mut guard) = collected.lock() {
            guard.push((lo, res));
        }
    });
    if cancelled.load(std::sync::atomic::Ordering::Acquire) || super::cancel::is_cancelled() {
        return Err(super::cancel::cancelled_error());
    }
    let mut results = collected.into_inner().unwrap_or_else(|e| e.into_inner());
    stury::model::sort_by_cold(&mut results, &mut |a, b| a.0.cmp(&b.0));
    let mut all_rows = Vec::with_capacity(count);
    let mut total_fb = 0u64;
    for (_, res) in results {
        let (rows, fb) = res.map_err(map_synth_err)?;
        total_fb = total_fb.saturating_add(fb);
        all_rows.extend(rows);
    }
    Ok((all_rows, total_fb))
}

struct CsvRowScratch {
    headers: Option<Vec<String>>,
    header_idx: HashMap<String, usize>,
    header_emitted: bool,
    key_buf: Vec<u8>,
    cell_arena: Vec<u8>,
    cells: Vec<Option<(usize, usize)>>,
    line_buf: Vec<u8>,
}

impl CsvRowScratch {
    fn new(headers: Option<Vec<String>>) -> Self {
        let (header_idx, cells) = match headers {
            Some(ref h) => (
                h.iter().enumerate().map(|(i, k)| (k.clone(), i)).collect(),
                vec![None; h.len()],
            ),
            None => (HashMap::new(), Vec::new()),
        };
        Self {
            headers,
            header_idx,
            header_emitted: false,
            key_buf: Vec::new(),
            cell_arena: Vec::new(),
            cells,
            line_buf: Vec::new(),
        }
    }

    fn write_header(&mut self, delim: u8) {
        self.line_buf.clear();
        if let Some(ref hdr) = self.headers {
            for (i, k) in hdr.iter().enumerate() {
                if i > 0 {
                    self.line_buf.push(delim);
                }
                push_csv_field(k, delim, &mut self.line_buf);
            }
        }
        self.line_buf.push(b'\n');
    }

    fn decode_val_into_arena(
        tape: &stury::model::TreeTape<'_>,
        idx: usize,
        json_opts: &WriteOptions,
        arena: &mut Vec<u8>,
    ) -> Result<(usize, usize), CliError> {
        let start = arena.len();
        let vn = tape.nodes()[idx];
        match vn.kind() {
            Some(stury::model::NodeKind::Null) => {}
            Some(stury::model::NodeKind::False) => arena.extend_from_slice(b"false"),
            Some(stury::model::NodeKind::True) => arena.extend_from_slice(b"true"),
            Some(stury::model::NodeKind::String) => {
                if let Some(raw) = tape.raw_bytes(vn) {
                    if (vn.flags() & stury::model::node_flags::NEEDS_DECODE) != 0 {
                        if stury::model::unescape_json_string_append(raw, arena).is_err() {
                            arena.truncate(start);
                            arena.extend_from_slice(raw);
                        }
                    } else {
                        arena.extend_from_slice(raw);
                    }
                }
            }
            Some(stury::model::NodeKind::Object | stury::model::NodeKind::Array) => {
                write_tape_json_at(tape, idx, json_opts, arena).map_err(map_write_err_to_cli)?;
            }
            _ => {
                if let Some(b) = tape.raw_bytes(vn) {
                    arena.extend_from_slice(b);
                }
            }
        }
        Ok((start, arena.len()))
    }

    fn format_row(&mut self, row_bytes: &[u8], delim: u8) -> Result<(), CliError> {
        let tape = stury::formats::json::build(row_bytes)
            .map_err(|e| CliError::runtime(format!("stury: synth internal JSON error: {e}")))?;
        let mut json_opts = WriteOptions::default();
        json_opts.compact = true;
        json_opts.join_output = true;
        self.cell_arena.clear();
        self.line_buf.clear();

        let is_obj = tape
            .nodes()
            .first()
            .is_some_and(|r| r.kind() == Some(stury::model::NodeKind::Object));

        if self.headers.is_none() {
            let mut entries: Vec<(String, (usize, usize))> = Vec::new();
            if is_obj {
                let end = tape.next_sibling(0);
                let mut cur = 1usize;
                while cur < end {
                    let kn = tape.nodes()[cur];
                    let key = decode_tape_key_str(&tape, kn, &mut self.key_buf).to_owned();
                    let span = Self::decode_val_into_arena(
                        &tape,
                        cur + 1,
                        &json_opts,
                        &mut self.cell_arena,
                    )?;
                    entries.push((key, span));
                    cur = tape.next_sibling(cur + 1);
                }
            }
            stury::model::sort_by_cold(&mut entries, &mut |a, b| a.0.cmp(&b.0));
            entries.dedup_by(|a, b| {
                if a.0 == b.0 {
                    b.1 = a.1;
                    true
                } else {
                    false
                }
            });
            let mut hdr = Vec::with_capacity(entries.len());
            self.cells.clear();
            self.cells.reserve(entries.len());
            for (i, (k, span)) in entries.into_iter().enumerate() {
                self.header_idx.insert(k.clone(), i);
                hdr.push(k);
                self.cells.push(Some(span));
            }
            self.headers = Some(hdr);
        } else {
            self.cells.fill(None);
            if is_obj {
                let end = tape.next_sibling(0);
                let mut cur = 1usize;
                while cur < end {
                    let kn = tape.nodes()[cur];
                    let key = decode_tape_key_str(&tape, kn, &mut self.key_buf);
                    if let Some(&col) = self.header_idx.get(key) {
                        let span = Self::decode_val_into_arena(
                            &tape,
                            cur + 1,
                            &json_opts,
                            &mut self.cell_arena,
                        )?;
                        self.cells[col] = Some(span);
                    }
                    cur = tape.next_sibling(cur + 1);
                }
            }
        }

        if !self.header_emitted {
            self.write_header(delim);
            self.header_emitted = true;
        }
        for (i, cell) in self.cells.iter().enumerate() {
            if i > 0 {
                self.line_buf.push(delim);
            }
            if let Some(&(lo, hi)) = cell.as_ref()
                && let Ok(s) = std::str::from_utf8(&self.cell_arena[lo..hi])
            {
                push_csv_field(s, delim, &mut self.line_buf);
            }
        }
        self.line_buf.push(b'\n');
        Ok(())
    }
}

fn decode_tape_key_str<'a>(
    tape: &'a stury::model::TreeTape<'_>,
    node: stury::model::Node,
    scratch: &'a mut Vec<u8>,
) -> &'a str {
    let Some(raw) = tape.raw_bytes(node) else {
        return "";
    };
    if (node.flags() & stury::model::node_flags::NEEDS_DECODE) != 0 {
        scratch.clear();
        if stury::model::unescape_json_string(raw, scratch).is_ok()
            && let Ok(s) = std::str::from_utf8(scratch)
        {
            return s;
        }
    }
    std::str::from_utf8(raw).unwrap_or("")
}

fn map_write_err_to_cli(e: WriteError) -> CliError {
    CliError::runtime(format!("stury: synth CSV serialization error: {e}"))
}

fn map_synth_err(e: SynthError) -> CliError {
    match e {
        SynthError::MaxRowsExceeded { .. }
        | SynthError::InvalidProfile(_)
        | SynthError::InvalidSchema(_) => CliError::usage(format!("stury: {e}")),
        SynthError::MaxOutputBytesExceeded { .. }
        | SynthError::MaxRefExpansionsExceeded
        | SynthError::UnsupportedPattern(_) => {
            CliError::with_code(EXIT_RUNTIME, format!("stury: {e}"))
        }
        _ => CliError::with_code(EXIT_RUNTIME, format!("stury: {e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn csv_row_scratch_preserves_prior_cells_across_escaped_strings() {
        let mut scratch = CsvRowScratch::new(None);
        let row1 = br#"{"a":"alpha","b":"line1\nline2","c":"say \"hi\" \u0041"}"#;
        scratch.format_row(row1, b',').expect("row 1");
        let s1 = std::str::from_utf8(&scratch.line_buf).unwrap();
        assert_eq!(s1, "a,b,c\nalpha,\"line1\nline2\",\"say \"\"hi\"\" A\"\n");

        let row2 = br#"{"a":"first","b":"tab\there","c":"plain"}"#;
        scratch.format_row(row2, b'\t').expect("row 2");
        let s2 = std::str::from_utf8(&scratch.line_buf).unwrap();
        assert_eq!(s2, "first\t\"tab\there\"\tplain\n");
    }
}
