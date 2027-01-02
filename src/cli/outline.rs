//! Agent-native `stury outline [FILE...]` subcommand producing budget-bounded structural
//! summaries of tree, stream, and columnar formats with exact copyable paths.

#![forbid(unsafe_code)]

use std::io::{self, IsTerminal};

use stury::model::format::FormatId as F;
use stury::ops::outline::{
    BYTES_PER_TOKEN, DEFAULT_BUDGET_BYTES, DEFAULT_MAX_SAMPLE_ROWS, OutlineOptions, PathStyle,
    outline_bytes, outline_read_at, outline_table_source, truncate_to_utf8_budget,
};
use stury::ops::store::DbTableSource;

use super::RunExit;
use super::args::{CliOptions, OutputFormat};
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_OK};
use super::input::{Res, emit_bytes, input_files, into_ra, read_opts_from_cli};
use super::io::open_input_cli;
use super::out::OutWriter;

/// Builds [`OutlineOptions`] from resolved budget, depth, sampling, path style, and output format.
pub(crate) fn build_outline_options(
    budget_bytes: Option<usize>,
    budget_tokens: Option<usize>,
    max_depth: Option<usize>,
    sample_values: Option<usize>,
    path_style: Option<PathStyle>,
    json: bool,
) -> OutlineOptions {
    let budget_bytes = match (budget_bytes, budget_tokens) {
        (Some(b), _) => b,
        (None, Some(t)) => t.saturating_mul(BYTES_PER_TOKEN),
        (None, None) => DEFAULT_BUDGET_BYTES,
    };
    OutlineOptions {
        budget_bytes,
        budget_tokens,
        max_depth,
        sample_values: sample_values.unwrap_or(0),
        max_sample_rows: DEFAULT_MAX_SAMPLE_ROWS,
        max_preview_bytes: 48,
        path_style: path_style.unwrap_or(PathStyle::Jq),
        json,
    }
}

/// Builds [`OutlineOptions`] from CLI flags or MCP arguments.
fn outline_options_from_cli(o: &CliOptions) -> OutlineOptions {
    let want_json = matches!(o.to, Some(OutputFormat::Format(F::Json)));
    build_outline_options(
        o.budget_bytes,
        o.budget_tokens,
        o.max_depth,
        None,
        o.outline_path_style,
        want_json,
    )
}

fn fit_multi_output(mut out: String, budget: usize, json: bool) -> String {
    if out.len() <= budget {
        return out;
    }
    if json {
        let tiny = "{\"truncated\":true}";
        if tiny.len() <= budget {
            return tiny.to_owned();
        }
        return if budget >= 2 { "{}" } else { "" }.to_owned();
    }
    let suffix = "\n... truncated";
    if budget <= suffix.len() {
        return truncate_to_utf8_budget(&out, budget);
    }
    out = truncate_to_utf8_budget(&out, budget - suffix.len());
    out.push_str(suffix);
    out
}

/// Outlines a single file, stdin, or `.dbsty/` directory, returning `(rendered, truncated)`.
pub(crate) fn outline_single_with_meta(
    fp: Option<&str>,
    o: &CliOptions,
    opts: &OutlineOptions,
) -> Result<(String, bool), E> {
    cancel::check_cancelled()?;
    if let Some(path) = fp
        && super::db::is_dbsty_dir(path)
    {
        let db = super::db::open_db(path, false, false)?;
        let tables = db.status().tables;
        let budget = opts.effective_budget_bytes();
        if tables.is_empty() {
            let body = if opts.json {
                format!(
                    "{{\"format\":\"dbsty\",\"path\":{},\"tables\":[]}}",
                    super::io::json_quote(path)
                )
            } else {
                format!("dbsty ({path}, 0 tables)")
            };
            let out = fit_multi_output(body.clone(), budget, opts.json);
            let trunc = out.len() < body.len();
            return Ok((out, trunc));
        }
        if tables.len() == 1 {
            let tbl_name = &tables[0].def.name;
            let src = DbTableSource::new(db, tbl_name).map_err(|e| E::rt_at(path, e))?;
            let rep = outline_table_source("dbsty", &src, opts).map_err(|e| E::rt_at(path, e))?;
            return Ok(rep.render_with_meta(opts));
        }
        let overhead = if opts.json {
            2 + tables.len()
        } else {
            tables.len()
        };
        if tables.len().saturating_mul(24) > budget {
            let summary = if opts.json {
                format!(
                    "{{\"format\":\"dbsty\",\"tables_count\":{},\"truncated\":true}}",
                    tables.len()
                )
            } else {
                format!("dbsty ({} tables) [truncated]", tables.len())
            };
            return Ok((fit_multi_output(summary, budget, opts.json), true));
        }
        let per_tbl = (budget.saturating_sub(overhead) / tables.len()).max(24);
        let mut parts = Vec::with_capacity(tables.len());
        let mut any_trunc = false;
        for t in &tables {
            let tbl_name = &t.def.name;
            let src = DbTableSource::new(db.clone(), tbl_name).map_err(|e| E::rt_at(path, e))?;
            let mut sub_opts = opts.clone();
            sub_opts.budget_bytes = per_tbl;
            sub_opts.budget_tokens = None;
            let rep = outline_table_source(&format!("dbsty:{tbl_name}"), &src, &sub_opts)
                .map_err(|e| E::rt_at(path, e))?;
            let (part, part_trunc) = rep.render_with_meta(&sub_opts);
            any_trunc |= part_trunc;
            parts.push(part);
        }
        let joined = if opts.json {
            format!("[{}]", parts.join(","))
        } else {
            parts.join("\n")
        };
        let out = fit_multi_output(joined.clone(), budget, opts.json);
        let trunc = any_trunc || out.len() < joined.len();
        return Ok((out, trunc));
    }

    let mut src = open_input_cli(fp, o)?;
    let name = src.name().to_owned();
    let fmt = src.detect_format(o.from, fp);
    let ro = read_opts_from_cli(o)?;
    let rep = if matches!(
        fmt,
        F::Parquet | F::Orc | F::ArrowIpc | F::Avro | F::Sty | F::Sqlite | F::Csv | F::Tsv
    ) {
        let ra = into_ra(src, o.max_memory)?;
        outline_read_at(ra, fmt, &ro, opts).map_err(|e| E::rt_at(&name, e))?
    } else {
        let raw = src.read_all_bounded(o.max_memory)?;
        outline_bytes(&raw, fmt, &ro, opts).map_err(|e| E::rt_at(&name, e))?
    };
    Ok(rep.render_with_meta(opts))
}

/// Outlines a single file, stdin, or `.dbsty/` directory with an explicit byte budget.
#[cfg(test)]
fn outline_single(fp: Option<&str>, o: &CliOptions, opts: &OutlineOptions) -> Result<String, E> {
    outline_single_with_meta(fp, o, opts).map(|(s, _)| s)
}

pub(crate) fn run_outline(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    if o.walked && o.files.is_empty() {
        return Err(E::usage("stury: no supported files found in directory"));
    }
    if o.files.is_empty() && io::stdin().is_terminal() {
        return Err(E::usage(
            "stury: outline requires input file(s) or piped stdin",
        ));
    }
    let opts = outline_options_from_cli(o);
    let total_budget = opts.effective_budget_bytes();
    let files = input_files(o);
    let mut out_w = OutWriter::for_options(o)?;

    let body = if files.len() <= 1 {
        let fp = files.first().copied().flatten();
        let eff = resolve_opt_for_file(o, cfg, fp);
        outline_single_with_meta(fp, &eff, &opts)?.0
    } else if files.len().saturating_mul(24) > total_budget {
        let summary = if opts.json {
            format!("{{\"file_count\":{},\"truncated\":true}}", files.len())
        } else {
            format!("{} files [truncated]", files.len())
        };
        fit_multi_output(summary, total_budget, opts.json)
    } else {
        let overhead = if opts.json {
            2 + files.len()
        } else {
            files.iter().map(|f| f.map_or(10, str::len) + 12).sum()
        };
        let avail = total_budget.saturating_sub(overhead);
        let per_file = (avail / files.len()).max(24);
        let mut parts = Vec::with_capacity(files.len());
        for fp in &files {
            let eff = resolve_opt_for_file(o, cfg, *fp);
            let mut sub_opts = opts.clone();
            sub_opts.budget_bytes = per_file;
            sub_opts.budget_tokens = None;
            let (rendered, _) = outline_single_with_meta(*fp, &eff, &sub_opts)?;
            if opts.json {
                parts.push(rendered);
            } else {
                let lbl = fp.unwrap_or("<stdin>");
                parts.push(format!("==> {lbl} <==\n{rendered}"));
            }
        }
        let joined = if opts.json {
            format!("[{}]", parts.join(","))
        } else {
            parts.join("\n\n")
        };
        fit_multi_output(joined, total_budget, opts.json)
    };

    let mut payload = body;
    if !payload.is_empty() && !payload.ends_with('\n') && payload.len() < total_budget {
        payload.push('\n');
    }
    if let Some(ex) = emit_bytes(o, None, payload.as_bytes(), &mut out_w)? {
        return Ok(ex);
    }
    out_w.flush_final().map_err(|e| E::rt_at("outline", e))?;
    Ok(RunExit::Code(EXIT_OK))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::test_util::TempDir;
    use std::fs;

    #[test]
    fn outline_cli_handles_json_ndjson_csv_parquet_and_budgets() {
        let dir = TempDir::new("outline_formats");
        let jpath = dir.join("doc.json");
        let ndpath = dir.join("events.ndjson");
        let cpath = dir.join("users.csv");
        let pqpath = dir.join("metrics.parquet");

        fs::write(
            &jpath,
            r#"{"service":{"name":"api","port":8080,"tags":["v1","prod"]},"items":[{"id":1,"ok":true}]}"#,
        )
        .unwrap();
        fs::write(
            &ndpath,
            "{\"id\":1,\"msg\":\"ok\"}\n{\"id\":2,\"msg\":\"warn\",\"code\":429}\n",
        )
        .unwrap();
        fs::write(&cpath, "id,name,score\n1,ada,95\n2,,80\n3,bob,70\n").unwrap();

        let (pq_bytes, _) = stury::convert(
            b"team,cost\ninfra,120\nml,340\n",
            F::Csv,
            F::Parquet,
            None,
            &stury::model::write::WriteOptions::default(),
            &stury::host::InlineExecutor,
            &stury::host::NeverCancel,
        )
        .unwrap();
        fs::write(&pqpath, pq_bytes).unwrap();

        let o_json = CliOptions {
            budget_bytes: Some(160),
            to: Some(OutputFormat::Format(F::Json)),
            ..Default::default()
        };
        let opts_json = outline_options_from_cli(&o_json);
        let out_j = outline_single(Some(&jpath.to_string_lossy()), &o_json, &opts_json).unwrap();
        assert!(
            out_j.len() <= 160,
            "json len {} > 160: {out_j}",
            out_j.len()
        );
        stury::formats::json::validate(
            out_j.as_bytes(),
            stury::formats::json::ParseOptions::default(),
        )
        .expect("valid JSON outline");

        let o_nd = CliOptions {
            budget_tokens: Some(128),
            ..Default::default()
        };
        let opts_nd = outline_options_from_cli(&o_nd);
        assert_eq!(opts_nd.effective_budget_bytes(), 512);
        let out_nd = outline_single(Some(&ndpath.to_string_lossy()), &o_nd, &opts_nd).unwrap();
        assert!(out_nd.contains(".code"), "{out_nd}");
        assert!(out_nd.len() <= 512);

        let o_csv = CliOptions::default();
        let opts_csv = outline_options_from_cli(&o_csv);
        let out_c = outline_single(Some(&cpath.to_string_lossy()), &o_csv, &opts_csv).unwrap();
        assert!(
            out_c.contains("name") && out_c.contains("null=1/3"),
            "{out_c}"
        );

        let out_pq = outline_single(Some(&pqpath.to_string_lossy()), &o_csv, &opts_csv).unwrap();
        assert!(
            out_pq.contains("parquet") && out_pq.contains("team") && out_pq.contains("2 rows"),
            "{out_pq}"
        );
    }

    #[test]
    fn outline_dbsty_escapes_special_paths_and_enforces_valid_json_budget() {
        let dir = TempDir::new("outline_dbsty");
        #[cfg(not(windows))]
        let db_dir = dir.join("q\"uote\\db.dbsty");
        #[cfg(windows)]
        let db_dir = dir.join("q'uote\\sub.dbsty");
        fs::create_dir_all(&db_dir).unwrap();
        let db_s = db_dir.to_string_lossy().into_owned();
        let vfs = std::sync::Arc::new(stury::host::OsStoreVfs::new(db_dir.clone()));
        let mut opts_db = stury::ops::store::DbOptions::read_write();
        opts_db.create_if_missing = true;
        let db = stury::ops::store::DbEngine::open(vfs, opts_db).unwrap();

        // Empty dbsty with quote/backslash in path -> valid escaped JSON.
        db.close().unwrap();
        let o_empty = CliOptions {
            to: Some(OutputFormat::Format(F::Json)),
            budget_bytes: Some(256),
            ..Default::default()
        };
        let empty_out =
            outline_single(Some(&db_s), &o_empty, &outline_options_from_cli(&o_empty)).unwrap();
        assert!(empty_out.len() <= 256, "{empty_out}");
        stury::formats::json::validate(
            empty_out.as_bytes(),
            stury::formats::json::ParseOptions::default(),
        )
        .expect("valid escaped dbsty JSON");

        // Multi-table dbsty under tight budget -> valid JSON and <= budget.
        let vfs2 = std::sync::Arc::new(stury::host::OsStoreVfs::new(db_dir.clone()));
        let db2 =
            stury::ops::store::DbEngine::open(vfs2, stury::ops::store::DbOptions::read_write())
                .unwrap();
        let cols = vec![stury::ops::store::ColumnSpec {
            name: "id".into(),
            logical_type: stury::model::columnar::LogicalType::Int64,
            nullable: false,
        }];
        let mut tx = db2.begin_write().unwrap();
        tx.create_table("alpha_table", cols.clone(), vec![0])
            .unwrap();
        tx.create_table("beta_table", cols, vec![0]).unwrap();
        tx.commit().unwrap();
        db2.close().unwrap();

        for budget in [30usize, 80, 256] {
            let o_tight = CliOptions {
                to: Some(OutputFormat::Format(F::Json)),
                budget_bytes: Some(budget),
                ..Default::default()
            };
            let out =
                outline_single(Some(&db_s), &o_tight, &outline_options_from_cli(&o_tight)).unwrap();
            assert!(out.len() <= budget, "len {} > {budget}: {out}", out.len());
            stury::formats::json::validate(
                out.as_bytes(),
                stury::formats::json::ParseOptions::default(),
            )
            .expect("valid multi-table dbsty JSON");
        }
    }
}
