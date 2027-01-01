//! End-to-end CLI benchmark runner measuring wall time, per-child peak RSS (`wait4`),
//! and strict output parity between `stury` and installed external CLI peers:
//! `jq`, `jaq`, `duckdb`, `dasel`, `mlr`, `qsv`, `yq`, `taplo`, `xmllint`, `xmlstarlet`,
//! `htmlq`, `pandoc`, `protoc`, `rg`, and `sqlite3`.

use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

#[cfg(unix)]
use crate::counters::maxrss_to_bytes;
use crate::model::{CaseRecord, ToolMeasurement};
use crate::timing::{check_case_parity, summarize_ns};

/// Configuration for CLI peer benchmarks.
#[derive(Debug, Clone)]
pub struct CliBenchConfig {
    pub stury_bin: PathBuf,
    pub warmups: usize,
    pub rounds: usize,
    pub suites: Vec<String>,
}

/// Known CLI benchmark suite names.
pub const ALL_CLI_SUITES: &[&str] = &[
    "cli_json",
    "cli_tabular",
    "cli_markup_config",
    "cli_binary",
    "cli_regex_log",
    "cli_edit_diff",
    "cli_db",
];

/// How stdout is canonicalized into a parity digest for apples-to-apples comparison.
#[derive(Debug, Clone, Copy)]
enum ParityMode {
    TrimmedScalar,
    FirstInt,
    LineCount,
    SortedTableHash,
    SortedTableRoundedHash,
    Contains(&'static str),
    ExitOk,
}

struct CmdSpec {
    tool: &'static str,
    program: String,
    args: Vec<String>,
    stdin_file: Option<PathBuf>,
    parity_mode: ParityMode,
}

struct Cmds<'a> {
    stury: &'a str,
    parity: ParityMode,
    list: Vec<CmdSpec>,
}

impl<'a> Cmds<'a> {
    fn new(stury: &'a str, parity: ParityMode) -> Self {
        Self {
            stury,
            parity,
            list: Vec::new(),
        }
    }

    fn push(
        mut self,
        tool: &'static str,
        program: String,
        args: Vec<String>,
        stdin: Option<PathBuf>,
    ) -> Self {
        self.list.push(CmdSpec {
            tool,
            program,
            args,
            stdin_file: stdin,
            parity_mode: self.parity,
        });
        self
    }

    fn stury(self, tool: &'static str, args: &[&str]) -> Self {
        let prog = self.stury.to_owned();
        self.push(tool, prog, strs(args), None)
    }

    fn sql(self, sql: &str, file: &str) -> Self {
        self.stury("stury", &["--sql", sql, "--to", "csv", file])
    }

    fn sql_both(self, sql: &str, file: &str) -> Self {
        self.sql(sql, file).stury(
            "stury-1t",
            &["--threads", "1", "--sql", sql, "--to", "csv", file],
        )
    }

    fn sql_with(self, with_arg: &str, sql: &str, file: &str) -> Self {
        self.stury(
            "stury",
            &["--sql", "--with", with_arg, sql, "--to", "csv", file],
        )
    }

    fn peer(self, bin: &'static str, args: &[&str]) -> Self {
        if has_bin(bin) {
            self.push(bin, bin.to_owned(), strs(args), None)
        } else {
            self
        }
    }

    fn peer_in(self, bin: &'static str, args: &[&str], stdin_file: &Path) -> Self {
        if has_bin(bin) {
            self.push(
                bin,
                bin.to_owned(),
                strs(args),
                Some(stdin_file.to_path_buf()),
            )
        } else {
            self
        }
    }

    fn duckdb(self, noheader: bool, sql: String) -> Self {
        if noheader {
            self.peer("duckdb", &["-csv", "-noheader", "-c", &sql])
        } else {
            self.peer("duckdb", &["-csv", "-c", &sql])
        }
    }

    fn mlr(self, flags: &str, middle: &[&str], file: &str) -> Self {
        if !has_bin("mlr") {
            return self;
        }
        let mut args: Vec<String> = flags.split_ascii_whitespace().map(str::to_owned).collect();
        args.extend(middle.iter().map(|s| (*s).to_owned()));
        args.push(file.to_owned());
        self.push("mlr", "mlr".to_owned(), args, None)
    }
}

fn strs(args: &[&str]) -> Vec<String> {
    args.iter().map(|s| (*s).to_owned()).collect()
}

struct Suite<'a> {
    name: &'static str,
    stury: &'a str,
    cfg: &'a CliBenchConfig,
    cases: &'a mut Vec<CaseRecord>,
}

impl<'a> Suite<'a> {
    fn run(
        &mut self,
        id: &str,
        desc: &str,
        bytes: u64,
        parity: ParityMode,
        build: impl FnOnce(Cmds<'a>) -> Cmds<'a>,
    ) -> Result<(), String> {
        let cmds = build(Cmds::new(self.stury, parity));
        self.cases.push(run_cli_case(
            self.name, id, desc, bytes, &cmds.list, self.cfg,
        )?);
        Ok(())
    }
}

/// Run all selected CLI benchmark suites.
pub fn run_cli_suites(
    fixtures_dir: &Path,
    cfg: &CliBenchConfig,
) -> Result<Vec<CaseRecord>, String> {
    if !cfg.stury_bin.exists() {
        return Err(format!(
            "stury CLI binary not found at {} (pass --stury PATH or build with `cargo build --profile release-cli`)",
            cfg.stury_bin.display()
        ));
    }
    let stury = cfg.stury_bin.to_string_lossy().into_owned();
    let want = |name: &str| {
        cfg.suites.is_empty()
            || cfg
                .suites
                .iter()
                .any(|s| s.eq_ignore_ascii_case(name) || s.eq_ignore_ascii_case("all"))
    };

    let mut cases = Vec::new();
    let mut run_suite = |name: &'static str,
                         f: fn(&mut Suite<'_>, &Path) -> Result<(), String>|
     -> Result<(), String> {
        if want(name) {
            eprintln!("[cli] running suite: {name}");
            let mut suite = Suite {
                name,
                stury: &stury,
                cfg,
                cases: &mut cases,
            };
            f(&mut suite, fixtures_dir)?;
        }
        Ok(())
    };

    run_suite("cli_json", suite_json)?;
    run_suite("cli_tabular", suite_tabular)?;
    run_suite("cli_markup_config", suite_markup_config)?;
    run_suite("cli_binary", suite_binary)?;
    run_suite("cli_regex_log", suite_regex_log)?;
    run_suite("cli_edit_diff", suite_edit_diff)?;
    run_suite("cli_db", suite_db)?;
    // Opt-in 2M–10M large-scale analytical suite (run explicitly with `--suite cli_scale`
    // after `stury-bench fixtures --scale`).
    if cfg
        .suites
        .iter()
        .any(|s| s.eq_ignore_ascii_case("cli_scale"))
    {
        eprintln!("[cli] running suite: cli_scale");
        let mut suite = Suite {
            name: "cli_scale",
            stury: &stury,
            cfg,
            cases: &mut cases,
        };
        suite_scale(&mut suite, fixtures_dir)?;
    }

    Ok(cases)
}

fn suite_scale(s: &mut Suite<'_>, dir: &Path) -> Result<(), String> {
    use ParityMode::*;
    let sdir = dir.join("scale");
    let (csv2m, pq10m, d500i, d500s, d6s) = (
        sdir.join("table_2m.csv"),
        sdir.join("table_10m.parquet"),
        sdir.join("dim_500k_int.parquet"),
        sdir.join("dim_500k_str.parquet"),
        sdir.join("dim_6_str.parquet"),
    );
    for path in [&csv2m, &pq10m, &d500i, &d500s, &d6s] {
        if !path.exists() {
            return Err(format!(
                "missing scale fixture {} (run `stury-bench fixtures --scale` first)",
                path.display()
            ));
        }
    }
    let (csv2m_s, pq10m_s, d500i_s, d500s_s, d6s_s) = (
        p(&csv2m),
        p(&pq10m),
        p(&d500i),
        p(&d500s),
        p(&d6s),
    );
    let (csv2m_len, pq10m_len) = (file_len(&csv2m)?, file_len(&pq10m)?);

    s.run(
        "pq_groupby_10m",
        "GROUP BY region SUM(amount) over 10M Parquet rows",
        pq10m_len,
        SortedTableRoundedHash,
        |c| {
            c.stury(
                "stury",
                &[
                    "--sql",
                    "SELECT region, COUNT(*) AS n, SUM(amount) AS total FROM _ GROUP BY region ORDER BY region",
                    "--to",
                    "csv",
                    &pq10m_s,
                ],
            )
            .duckdb(
                false,
                format!(
                    "SELECT region, COUNT(*) AS n, SUM(amount) AS total FROM read_parquet('{pq10m_s}') GROUP BY region ORDER BY region"
                ),
            )
        },
    )?;

    s.run(
        "csv_groupby_2m",
        "GROUP BY region SUM(amount) over 2M CSV rows",
        csv2m_len,
        SortedTableRoundedHash,
        |c| {
            c.stury(
                "stury",
                &[
                    "--sql",
                    "SELECT region, COUNT(*) AS n, SUM(amount) AS total FROM _ GROUP BY region ORDER BY region",
                    "--to",
                    "csv",
                    &csv2m_s,
                ],
            )
            .duckdb(
                false,
                format!(
                    "SELECT region, COUNT(*) AS n, SUM(amount) AS total FROM read_csv_auto('{csv2m_s}') GROUP BY region ORDER BY region"
                ),
            )
        },
    )?;

    s.run(
        "pq_join_500k_int_10m",
        "Hash join 500k int dim x 10M Parquet fact + GROUP BY region",
        pq10m_len,
        SortedTableRoundedHash,
        |c| {
            c.stury(
                "stury",
                &[
                    "--sql",
                    "SELECT f.region, SUM(f.amount * d.weight) AS total FROM _ f JOIN d ON f.dim_int = d.dim_int GROUP BY f.region ORDER BY f.region",
                    "--with",
                    &format!("d={d500i_s}"),
                    "--to",
                    "csv",
                    &pq10m_s,
                ],
            )
            .duckdb(
                false,
                format!(
                    "SELECT f.region, SUM(f.amount * d.weight) AS total FROM read_parquet('{pq10m_s}') f JOIN read_parquet('{d500i_s}') d ON f.dim_int = d.dim_int GROUP BY f.region ORDER BY f.region"
                ),
            )
        },
    )?;

    s.run(
        "pq_join_dim6_str_10m",
        "Hash join 6-row dict string dim x 10M Parquet fact + GROUP BY region",
        pq10m_len,
        SortedTableRoundedHash,
        |c| {
            c.stury(
                "stury",
                &[
                    "--sql",
                    "SELECT f.region, SUM(f.amount * d.mult) AS total FROM _ f JOIN d ON f.region = d.region GROUP BY f.region ORDER BY f.region",
                    "--with",
                    &format!("d={d6s_s}"),
                    "--to",
                    "csv",
                    &pq10m_s,
                ],
            )
            .duckdb(
                false,
                format!(
                    "SELECT f.region, SUM(f.amount * d.mult) AS total FROM read_parquet('{pq10m_s}') f JOIN read_parquet('{d6s_s}') d ON f.region = d.region GROUP BY f.region ORDER BY f.region"
                ),
            )
        },
    )?;

    s.run(
        "pq_join_500k_str_10m",
        "Hash join 500k string dim x 10M Parquet fact + GROUP BY region",
        pq10m_len,
        SortedTableRoundedHash,
        |c| {
            c.stury(
                "stury",
                &[
                    "--sql",
                    "SELECT f.region, SUM(f.amount * d.weight) AS total FROM _ f JOIN d ON f.dim_str = d.dim_str GROUP BY f.region ORDER BY f.region",
                    "--with",
                    &format!("d={d500s_s}"),
                    "--to",
                    "csv",
                    &pq10m_s,
                ],
            )
            .duckdb(
                false,
                format!(
                    "SELECT f.region, SUM(f.amount * d.weight) AS total FROM read_parquet('{pq10m_s}') f JOIN read_parquet('{d500s_s}') d ON f.dim_str = d.dim_str GROUP BY f.region ORDER BY f.region"
                ),
            )
        },
    )?;

    Ok(())
}

fn suite_json(s: &mut Suite<'_>, dir: &Path) -> Result<(), String> {
    use ParityMode::*;
    let (logs_json, logs_ndjson) = (dir.join("logs.json"), dir.join("logs.ndjson"));
    let (json_s, ndjson_s) = (p(&logs_json), p(&logs_ndjson));
    let (json_len, ndjson_len) = (file_len(&logs_json)?, file_len(&logs_ndjson)?);

    let jq_5xx = "[.records[] | select(.status >= 500)] | length";
    s.run(
        "json_filter_count",
        "Count status>=500 records in logs.json (8k objects)",
        json_len,
        FirstInt,
        |c| {
            c.stury("stury", &["--jq", jq_5xx, &json_s])
                .stury(
                    "stury-sq",
                    &[
                        "--sq",
                        "count(for r in input.records where r.status >= 500 { yield r })",
                        &json_s,
                    ],
                )
                .peer("jq", &[jq_5xx, &json_s])
                .peer("jaq", &[jq_5xx, &json_s])
                .peer("yq", &["-p", "json", jq_5xx, &json_s])
        },
    )?;

    let jq_svc = ".records[5000].service";
    s.run(
        "json_extract_field",
        "Extract .records[5000].service from logs.json",
        json_len,
        TrimmedScalar,
        |c| {
            c.stury("stury", &["--jq", "-r", jq_svc, &json_s])
                .stury(
                    "stury-sq",
                    &["--sq", "-r", "input.records[5000].service", &json_s],
                )
                .peer("jq", &["-r", jq_svc, &json_s])
                .peer("jaq", &["-r", jq_svc, &json_s])
                .peer_in(
                    "dasel",
                    &["-i", "json", "-o", "json", "records[5000].service"],
                    &logs_json,
                )
        },
    )?;

    let jq_sum = "reduce inputs as $r (0; if $r.status == 503 then . + $r.bytes else . end)";
    s.run("ndjson_filter_sum", "NDJSON filtered SUM(bytes) WHERE status=503 over 20k records", ndjson_len, FirstInt, |c| {
        c.sql("SELECT SUM(bytes) FROM input WHERE status = 503", &ndjson_s)
            .stury("stury-jq", &["--jq", "-n", jq_sum, &ndjson_s])
            .peer("jq", &["-n", jq_sum, &ndjson_s])
            .peer("jaq", &["-n", jq_sum, &ndjson_s])
            .duckdb(true, format!("SELECT CAST(SUM(bytes) AS BIGINT) FROM read_ndjson_auto('{}') WHERE status = 503", sql_esc(&logs_ndjson)))
            .mlr("--ijsonl --ocsv --headerless-csv-output filter", &["$status == 503", "then", "stats1", "-a", "sum", "-f", "bytes"], &ndjson_s)
    })
}

fn suite_tabular(s: &mut Suite<'_>, dir: &Path) -> Result<(), String> {
    use ParityMode::*;
    let csv_p = dir.join("table.csv");
    let tsv_p = dir.join("table.tsv");
    let pq_p = dir.join("table.parquet");
    let dim_p = dir.join("dim_dept.csv");
    let (csv_s, tsv_s, pq_s, dim_s) = (p(&csv_p), p(&tsv_p), p(&pq_p), p(&dim_p));
    let (csv_len, tsv_len, pq_len) = (file_len(&csv_p)?, file_len(&tsv_p)?, file_len(&pq_p)?);

    s.run(
        "csv_count_50k",
        "CSV row count over 50,000 rows",
        csv_len,
        FirstInt,
        |c| {
            c.sql_both("SELECT COUNT(*) FROM input", &csv_s)
                .duckdb(
                    true,
                    format!("SELECT COUNT(*) FROM read_csv_auto('{}')", sql_esc(&csv_p)),
                )
                .peer("qsv", &["count", &csv_s])
                .mlr("--csv --headerless-csv-output count", &[], &csv_s)
        },
    )?;

    let q_score = "SELECT dept, SUM(score) AS s FROM input GROUP BY dept ORDER BY dept";
    s.run("csv_groupby_sum_50k", "CSV GROUP BY dept SUM(score) over 50,000 rows", csv_len, SortedTableHash, |c| {
        c.sql_both(q_score, &csv_s)
            .duckdb(false, format!("SELECT dept, CAST(SUM(score) AS BIGINT) AS s FROM read_csv_auto('{}') GROUP BY dept ORDER BY dept", sql_esc(&csv_p)))
            .mlr("--csv stats1 -a sum -f score -g dept then rename score_sum,s then sort -f dept", &[], &csv_s)
    })?;

    s.run("parquet_groupby_sum_50k", "Parquet GROUP BY dept SUM(score) over 50,000 rows", pq_len, SortedTableHash, |c| {
        c.sql_both(q_score, &pq_s)
            .duckdb(false, format!("SELECT dept, CAST(SUM(score) AS BIGINT) AS s FROM read_parquet('{}') GROUP BY dept ORDER BY dept", sql_esc(&pq_p)))
    })?;

    let dim_arg = format!("dim={dim_s}");
    s.run("parquet_join_dim", "Parquet x CSV Hash Join + GROUP BY (50k x 8)", pq_len, SortedTableHash, |c| {
        c.sql_with(&dim_arg, "SELECT i.dept, SUM(i.score) AS s, MAX(d.budget) AS b FROM input i JOIN dim d ON i.dept = d.dept GROUP BY i.dept ORDER BY i.dept", &pq_s)
            .duckdb(false, format!("SELECT i.dept, CAST(SUM(i.score) AS BIGINT) AS s, MAX(d.budget) AS b FROM read_parquet('{}') i JOIN read_csv_auto('{}') d ON i.dept = d.dept GROUP BY i.dept ORDER BY i.dept", sql_esc(&pq_p), sql_esc(&dim_p)))
    })?;

    s.run("parquet_window_top10", "Parquet Window ROW_NUMBER() top-10 per dept", pq_len, FirstInt, |c| {
        c.sql("SELECT COUNT(*) FROM (SELECT id, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY score DESC, id ASC) AS rn FROM input WHERE score > 900) t WHERE rn <= 10", &pq_s)
            .duckdb(true, format!("SELECT COUNT(*) FROM (SELECT id, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY score DESC, id ASC) AS rn FROM read_parquet('{}') WHERE score > 900) t WHERE rn <= 10", sql_esc(&pq_p)))
    })?;

    s.run(
        "tsv_filter_count_50k",
        "TSV filtered row count WHERE score > 900 over 50k rows",
        tsv_len,
        FirstInt,
        |c| {
            c.sql("SELECT COUNT(*) FROM input WHERE score > 900", &tsv_s)
                .duckdb(
                    true,
                    format!(
                        "SELECT COUNT(*) FROM read_csv_auto('{}', delim='\t') WHERE score > 900",
                        sql_esc(&tsv_p)
                    ),
                )
                .mlr(
                    "--tsv --headerless-csv-output filter",
                    &["$score > 900", "then", "count"],
                    &tsv_s,
                )
        },
    )?;

    // Steady-state 500,000-row analytical cases.
    let csv_500k_p = dir.join("table_500k.csv");
    let pq_500k_p = dir.join("table_500k.parquet");
    let dim_pq_p = dir.join("dim_dept.parquet");
    let (csv_500k_s, pq_500k_s, dim_pq_s) = (p(&csv_500k_p), p(&pq_500k_p), p(&dim_pq_p));
    let (csv_500k_len, pq_500k_len) = (file_len(&csv_500k_p)?, file_len(&pq_500k_p)?);
    let q_amt = "SELECT dept, SUM(amount) AS s FROM input GROUP BY dept ORDER BY dept";

    s.run("csv_groupby_sum_500k", "CSV GROUP BY dept SUM(amount) over 500,000 rows (~36 MiB)", csv_500k_len, SortedTableRoundedHash, |c| {
        c.sql_both(q_amt, &csv_500k_s)
            .duckdb(false, format!("SELECT dept, SUM(amount) AS s FROM read_csv_auto('{}') GROUP BY dept ORDER BY dept", sql_esc(&csv_500k_p)))
            .mlr("--csv stats1 -a sum -f amount -g dept then sort -f dept", &[], &csv_500k_s)
    })?;

    s.run("parquet_groupby_sum_500k", "Parquet GROUP BY dept SUM(amount) over 500,000 rows (~16 MiB)", pq_500k_len, SortedTableRoundedHash, |c| {
        c.sql_both(q_amt, &pq_500k_s)
            .duckdb(false, format!("SELECT dept, SUM(amount) AS s FROM read_parquet('{}') GROUP BY dept ORDER BY dept", sql_esc(&pq_500k_p)))
    })?;

    let dim_pq_arg = format!("dim={dim_pq_s}");
    s.run("parquet_join_500k", "Parquet x Parquet Hash Join + GROUP BY SUM(amount) (500k x 8)", pq_500k_len, SortedTableRoundedHash, |c| {
        c.sql_with(&dim_pq_arg, "SELECT i.dept, SUM(i.amount) AS s, MAX(d.budget) AS b FROM input i JOIN dim d ON i.dept = d.dept GROUP BY i.dept ORDER BY i.dept", &pq_500k_s)
            .duckdb(false, format!("SELECT i.dept, SUM(i.amount) AS s, MAX(d.budget) AS b FROM read_parquet('{}') i JOIN read_parquet('{}') d ON i.dept = d.dept GROUP BY i.dept ORDER BY i.dept", sql_esc(&pq_500k_p), sql_esc(&dim_pq_p)))
    })?;

    let nested_pq_p = dir.join("nested_10k.parquet");
    let nested_pq_s = p(&nested_pq_p);
    s.run(
        "parquet_nested_query",
        "Nested Parquet struct field filter COUNT(*) WHERE meta.score >= 500 (10k rows)",
        file_len(&nested_pq_p)?,
        FirstInt,
        |c| {
            c.sql(
                "SELECT COUNT(*) FROM input WHERE meta.score >= 500",
                &nested_pq_s,
            )
            .duckdb(
                true,
                format!(
                    "SELECT COUNT(*) FROM read_parquet('{}') WHERE meta.score >= 500",
                    sql_esc(&nested_pq_p)
                ),
            )
        },
    )?;

    let q_plain = "SELECT dept, SUM(score) FROM input GROUP BY dept ORDER BY dept";
    for (id, file, desc) in [
        (
            "orc_groupby_50k",
            "table.orc",
            "ORC v0.12 SQL GROUP BY dept SUM(score) over 50k rows",
        ),
        (
            "avro_groupby_50k",
            "table.avro",
            "Avro OCF SQL GROUP BY dept SUM(score) over 50k rows",
        ),
    ] {
        let fp = dir.join(file);
        let fs = p(&fp);
        s.run(id, desc, file_len(&fp)?, SortedTableHash, |c| {
            c.sql(q_plain, &fs)
        })?;
    }

    let sq_tbl = dir.join("table.sqlite");
    let sq_s = p(&sq_tbl);
    s.run(
        "sqlite_groupby_50k",
        "SQLite 3 SQL GROUP BY dept SUM(score) over 50k rows (stury vs sqlite3)",
        file_len(&sq_tbl)?,
        SortedTableHash,
        |c| {
            c.sql(
                "SELECT dept, SUM(score) FROM t GROUP BY dept ORDER BY dept",
                &sq_s,
            )
            .peer(
                "sqlite3",
                &[
                    "-csv",
                    "-header",
                    &sq_s,
                    "SELECT dept, SUM(score) FROM t GROUP BY dept ORDER BY dept;",
                ],
            )
        },
    )?;

    let lf_p = dir.join("app.logfmt");
    let lf_s = p(&lf_p);
    s.run(
        "logfmt_5xx_20k",
        "Native logfmt SQL COUNT(*) WHERE status >= 500 across 20k lines",
        file_len(&lf_p)?,
        FirstInt,
        |c| {
            c.stury(
                "stury",
                &[
                    "--from",
                    "logfmt",
                    "--sql",
                    "SELECT COUNT(*) FROM input WHERE status >= 500",
                    &lf_s,
                ],
            )
        },
    )
}

fn suite_markup_config(s: &mut Suite<'_>, dir: &Path) -> Result<(), String> {
    use ParityMode::*;
    let (yaml_p, toml_p, xml_p) = (
        dir.join("config.yaml"),
        dir.join("config.toml"),
        dir.join("catalog.xml"),
    );
    let (html_p, md_p, tp_p) = (
        dir.join("page.html"),
        dir.join("config.md"),
        dir.join("config.textproto"),
    );
    let (yaml_s, toml_s, xml_s) = (p(&yaml_p), p(&toml_p), p(&xml_p));
    let (html_s, md_s, tp_s) = (p(&html_p), p(&md_p), p(&tp_p));
    let (toml_len, md_len) = (file_len(&toml_p)?, file_len(&md_p)?);

    let yaml_q = "[.services[] | select(.replicas >= 5)] | length";
    s.run(
        "yaml_query_count",
        "YAML query: count services with replicas >= 5 (1,500 entries)",
        file_len(&yaml_p)?,
        FirstInt,
        |c| {
            c.stury("stury", &["--jq", yaml_q, &yaml_s])
                .peer("yq", &[yaml_q, &yaml_s])
        },
    )?;
    s.run(
        "toml_validate_1500",
        "TOML validation over 1,500 package tables",
        toml_len,
        ExitOk,
        |c| {
            c.stury("stury", &["validate", &toml_s])
                .peer("taplo", &["check", &toml_s])
        },
    )?;
    s.run(
        "toml_extract_scalar",
        "TOML scalar extraction (.cluster) on 1,500-table file",
        toml_len,
        TrimmedScalar,
        |c| {
            c.stury("stury", &["--jq", "-r", ".cluster", &toml_s])
                .peer("yq", &["-p", "toml", ".cluster", &toml_s])
                .peer_in("dasel", &["-i", "toml", "-o", "json", "cluster"], &toml_p)
        },
    )?;
    s.run(
        "xml_xpath_count_6000",
        "XML XPath count(//record) over 6,000 records",
        file_len(&xml_p)?,
        FirstInt,
        |c| {
            c.stury("stury", &["--xpath", "count(//record)", &xml_s])
                .peer(
                    "xmlstarlet",
                    &["sel", "-t", "-v", "count(//record)", &xml_s],
                )
                .peer("xmllint", &["--xpath", "count(//record)", &xml_s])
        },
    )?;
    s.run(
        "html_css_titles_3000",
        "HTML5 CSS selector `article.card h2.title` text extraction (3,000 cards)",
        file_len(&html_p)?,
        LineCount,
        |c| {
            c.stury(
                "stury",
                &["--css", "-r", "article.card h2.title text{}", &html_s],
            )
            .peer_in("htmlq", &["--text", "article.card h2.title"], &html_p)
        },
    )?;
    s.run(
        "markdown_headings_500",
        "Markdown CSS selector `h2 text{}` extraction (500 sections)",
        md_len,
        LineCount,
        |c| c.stury("stury", &["--css", "h2 text{}", &md_s]),
    )?;
    s.run(
        "markdown_to_html_500",
        "Markdown GFM to HTML conversion over 500 sections (stury fmt vs pandoc)",
        md_len,
        Contains("<h2"),
        |c| {
            c.stury("stury", &["fmt", "--to", "html", &md_s])
                .peer("pandoc", &["-f", "gfm", "-t", "html", &md_s])
        },
    )?;
    s.run(
        "textproto_extract_1500",
        "Textproto query `.services | length` (1,500 messages)",
        file_len(&tp_p)?,
        FirstInt,
        |c| c.stury("stury", &["--jq", ".services | length", &tp_s]),
    )
}

fn suite_binary(s: &mut Suite<'_>, dir: &Path) -> Result<(), String> {
    let pb_p = dir.join("logs.pb");
    let (proto_s, pb_s, dir_s) = (p(&dir.join("service.proto")), p(&pb_p), p(dir));
    s.run(
        "protobuf_decode_4000",
        "Typed Protobuf wire decode to TextFormat over 4,000 records (stury vs protoc)",
        file_len(&pb_p)?,
        ParityMode::LineCount,
        |c| {
            c.stury(
                "stury",
                &[
                    "fmt",
                    "--from",
                    "protobuf",
                    "--proto",
                    &proto_s,
                    "--proto-message",
                    "bench.LogBatch",
                    "--to",
                    "textproto",
                    &pb_s,
                ],
            )
            .peer_in(
                "protoc",
                &["--decode=bench.LogBatch", "-I", &dir_s, "service.proto"],
                &pb_p,
            )
        },
    )
}

fn suite_regex_log(s: &mut Suite<'_>, dir: &Path) -> Result<(), String> {
    let log_p = dir.join("access.log");
    let (log_s, log_len) = (p(&log_p), file_len(&log_p)?);
    s.run(
        "log_5xx_regex_count",
        "Filter status=5xx lines in 35k-line access.log (streaming stury -R -r --jq vs rg)",
        log_len,
        ParityMode::LineCount,
        |c| {
            c.stury(
                "stury",
                &[
                    "-R",
                    "-r",
                    "--jq",
                    "select(test(\"status=5[0-9]{2}\"))",
                    &log_s,
                ],
            )
            .peer("rg", &["status=5[0-9]{2}", &log_s])
        },
    )?;
    s.run(
        "log_peg_extract_35k",
        "Structured --peg extraction of status & latency_ms across 35k access.log lines",
        log_len,
        ParityMode::LineCount,
        |c| {
            c.stury(
                "stury",
                &[
                    "-R",
                    "--peg",
                    "line <- { [0-9T:\\-Z]+ ' ' [0-9.]+ ' ' [A-Z]+ ' ' [^ ]+ ' status=' status: num ' latency_ms=' lat: num }; num := [0-9]+ :int",
                    "-c",
                    &log_s,
                ],
            )
        },
    )
}

fn suite_edit_diff(s: &mut Suite<'_>, dir: &Path) -> Result<(), String> {
    let (edit_yaml, edit_json) = (dir.join("edit_a.yaml"), dir.join("edit_a.json"));
    let (yaml_s, json_s) = (p(&edit_yaml), p(&edit_json));
    s.run(
        "edit_yaml_scalar",
        "YAML scalar edit `.replicas = 99` (stury lossless CST edit vs yq)",
        file_len(&edit_yaml)?,
        ParityMode::Contains("replicas: 99"),
        |c| {
            c.stury("stury", &["edit", ".replicas = 99", &yaml_s])
                .peer("yq", &[".replicas = 99", &yaml_s])
        },
    )?;
    s.run(
        "edit_json_scalar",
        "JSON scalar edit `.version = 99` (stury lossless edit vs jq)",
        file_len(&edit_json)?,
        ParityMode::Contains("99"),
        |c| {
            c.stury("stury", &["edit", ".version = 99", &json_s])
                .peer("jq", &[".version = 99", &json_s])
        },
    )
}

fn suite_db(s: &mut Suite<'_>, dir: &Path) -> Result<(), String> {
    let seed_p = dir.join("dbsty_seed.ndjson");
    let seed_len = file_len(&seed_p)?;
    let tmp = std::env::temp_dir().join(format!("stury_cli_db_{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).map_err(|e| format!("mkdir tmp db: {e}"))?;
    let (db_dir, sq_file) = (tmp.join("bench.dbsty"), tmp.join("bench.sqlite"));
    let (db_s, sq_s, seed_s) = (p(&db_dir), p(&sq_file), p(&seed_p));

    for (label, args) in [
        ("stury db init", &["db", "init", &db_s][..]),
        (
            "stury db import",
            &["db", "import", &db_s, "docs", &seed_s, "--key", "id"][..],
        ),
    ] {
        let st = Command::new(s.stury)
            .args(args)
            .status()
            .map_err(|e| format!("{label}: {e}"))?;
        if !st.success() {
            return Err(format!("{label} failed"));
        }
    }

    {
        let conn =
            rusqlite::Connection::open(&sq_file).map_err(|e| format!("sqlite setup open: {e}"))?;
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE docs (id INTEGER PRIMARY KEY, category TEXT, score INTEGER, title TEXT, body TEXT);",
        )
        .map_err(|e| format!("sqlite ddl: {e}"))?;
        let raw = fs::read(&seed_p).map_err(|e| format!("read seed: {e}"))?;
        let tx = conn
            .unchecked_transaction()
            .map_err(|e| format!("tx: {e}"))?;
        let mut stmt = tx
            .prepare("INSERT INTO docs VALUES (?1, ?2, ?3, ?4, ?5)")
            .map_err(|e| format!("prep: {e}"))?;
        for line in raw.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
            let v: serde_json::Value = serde_json::from_slice(line).expect("json");
            stmt.execute(rusqlite::params![
                v["id"].as_i64().unwrap(),
                v["category"].as_str().unwrap(),
                v["score"].as_i64().unwrap(),
                v["title"].as_str().unwrap(),
                v["body"].as_str().unwrap(),
            ])
            .map_err(|e| format!("ins: {e}"))?;
        }
        drop(stmt);
        tx.commit().map_err(|e| format!("commit: {e}"))?;
    }

    s.run(
        "db_cli_sql_sum_5k",
        "CLI embedded DB SQL SUM(score) over 5,000 rows (.dbsty/ vs sqlite3)",
        seed_len,
        ParityMode::FirstInt,
        |c| {
            c.sql("SELECT SUM(score) FROM docs", &db_s)
                .peer("sqlite3", &[&sq_s, "SELECT SUM(score) FROM docs;"])
        },
    )?;

    let _ = fs::remove_dir_all(&tmp);
    Ok(())
}

fn run_cli_case(
    suite: &str,
    case_id: &str,
    desc: &str,
    input_bytes: u64,
    cmds: &[CmdSpec],
    cfg: &CliBenchConfig,
) -> Result<CaseRecord, String> {
    let mut parity_digests = Vec::with_capacity(cmds.len());
    let mut raw_stdouts: Vec<Vec<u8>> = Vec::with_capacity(cmds.len());
    let mut versions = Vec::with_capacity(cmds.len());
    for spec in cmds {
        let mut last_stdout = Vec::new();
        for _ in 0..cfg.warmups.max(1) {
            let (out, _) = run_once(spec, true)?;
            last_stdout = out;
        }
        parity_digests.push(canonical_parity(&last_stdout, spec.parity_mode));
        raw_stdouts.push(last_stdout);
        versions.push(detect_tool_version(&spec.program));
    }
    // For numeric tabular outputs, verify exact integer/string cells and relative 1e-6 float
    // agreement directly against the baseline (`cmds[0]`) instead of coarse 2-decimal rounding.
    if cmds
        .first()
        .is_some_and(|c| matches!(c.parity_mode, ParityMode::SortedTableRoundedHash))
    {
        let base_rows = parse_sorted_csv_rows(&raw_stdouts[0]);
        let base_tag = format!("table_tol1e-6 rows={}", base_rows.len());
        parity_digests[0] = base_tag.clone();
        for i in 1..cmds.len() {
            let peer_rows = parse_sorted_csv_rows(&raw_stdouts[i]);
            parity_digests[i] = match compare_csv_tables_tol(&base_rows, &peer_rows, 1e-6) {
                Ok(()) => base_tag.clone(),
                Err(diff) => format!("drift:{diff}"),
            };
        }
    }

    let mut all_round_ns: Vec<Vec<f64>> = vec![Vec::with_capacity(cfg.rounds); cmds.len()];
    let mut all_max_rss: Vec<u64> = vec![0; cmds.len()];
    for _ in 0..cfg.rounds {
        for (i, spec) in cmds.iter().enumerate() {
            let t0 = Instant::now();
            let (_, rss) = run_once(spec, false)?;
            all_round_ns[i].push(t0.elapsed().as_nanos().max(1) as f64);
            if let Some(r) = rss {
                all_max_rss[i] = all_max_rss[i].max(r);
            }
        }
    }

    let mut entries = Vec::with_capacity(cmds.len());
    for (i, spec) in cmds.iter().enumerate() {
        let round_ns = std::mem::take(&mut all_round_ns[i]);
        let (median_ns, min_ns, p95_ns) = summarize_ns(&round_ns);
        let sec = median_ns * 1e-9;
        let (throughput_mib_s, throughput_mb_s) = if sec > 0.0 && input_bytes > 0 {
            (
                (input_bytes as f64) / (1024.0 * 1024.0) / sec,
                (input_bytes as f64) / 1_000_000.0 / sec,
            )
        } else {
            (0.0, 0.0)
        };
        entries.push(ToolMeasurement {
            tool: spec.tool.to_owned(),
            version: versions[i].clone(),
            rounds: cfg.rounds,
            iters_per_round: 1,
            median_ns,
            min_ns,
            p95_ns,
            round_ns,
            throughput_mib_s,
            throughput_mb_s,
            peak_rss_bytes: (all_max_rss[i] > 0).then_some(all_max_rss[i]),
            insns_per_iter: None,
            insns_spread: None,
            cycles_per_iter: None,
            parity_digest: parity_digests[i].clone(),
            output_bytes: None,
        });
    }
    let parity = check_case_parity(&entries);
    Ok(CaseRecord {
        suite: suite.to_owned(),
        case_id: case_id.to_owned(),
        description: desc.to_owned(),
        input_bytes,
        parity,
        extra_note: None,
        entries,
    })
}

fn run_once(spec: &CmdSpec, capture_stdout: bool) -> Result<(Vec<u8>, Option<u64>), String> {
    let mut cmd = Command::new(&spec.program);
    cmd.args(&spec.args);
    cmd.stdout(if capture_stdout {
        Stdio::piped()
    } else {
        Stdio::null()
    });
    cmd.stderr(Stdio::piped());
    if let Some(ref f) = spec.stdin_file {
        let file = fs::File::open(f).map_err(|e| format!("open stdin {}: {e}", f.display()))?;
        cmd.stdin(Stdio::from(file));
    } else {
        cmd.stdin(Stdio::null());
    }

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("spawn {} {:?}: {e}", spec.program, spec.args))?;
    let (stdout_pipe, stderr_pipe) = (child.stdout.take(), child.stderr.take());
    let (stdout_buf, stderr_buf) = std::thread::scope(|s| {
        let err_handle = s.spawn(move || {
            let mut buf = Vec::new();
            if let Some(mut err) = stderr_pipe {
                let _ = err.read_to_end(&mut buf);
            }
            buf
        });
        let mut out_buf = Vec::new();
        if let Some(mut out) = stdout_pipe {
            let _ = out.read_to_end(&mut out_buf);
        }
        (out_buf, err_handle.join().unwrap_or_default())
    });

    #[cfg(unix)]
    let (success, rss) = {
        let pid = child.id() as libc::pid_t;
        let mut status: libc::c_int = 0;
        // SAFETY: `libc::rusage` is a plain C struct where all-zeroes is valid.
        let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
        let rc = loop {
            // SAFETY: Valid pid and pointers for `wait4`.
            let r = unsafe { libc::wait4(pid, &mut status, 0, &mut ru) };
            if r == -1 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted
            {
                continue;
            }
            break r;
        };
        let ok = rc == pid && libc::WIFEXITED(status) && libc::WEXITSTATUS(status) == 0;
        let rss_bytes = (rc == pid && ru.ru_maxrss > 0).then(|| maxrss_to_bytes(ru.ru_maxrss));
        (ok, rss_bytes)
    };
    #[cfg(not(unix))]
    let (success, rss) = {
        let st = child
            .wait()
            .map_err(|e| format!("wait {}: {e}", spec.program))?;
        (st.success(), None)
    };

    if !success {
        return Err(format!(
            "command `{}` {:?} failed:\n{}",
            spec.program,
            spec.args,
            String::from_utf8_lossy(&stderr_buf)
        ));
    }
    Ok((stdout_buf, rss))
}

fn detect_tool_version(program: &str) -> Option<String> {
    let out = Command::new(program)
        .arg("--version")
        .stdin(Stdio::null())
        .output()
        .ok()?;
    let raw = if out.stdout.is_empty() {
        String::from_utf8_lossy(&out.stderr)
    } else {
        String::from_utf8_lossy(&out.stdout)
    };
    let line = raw.lines().find(|l| !l.trim().is_empty())?.trim();
    (!line.is_empty()).then(|| line.chars().take(64).collect())
}

fn hash_sorted_rows(mut rows: Vec<String>) -> String {
    rows.sort();
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for r in &rows {
        for b in r.as_bytes() {
            h ^= u64::from(*b);
            h = h.wrapping_mul(0x0100_0000_01b3);
        }
        h ^= u64::from(b'\n');
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    format!("rows={} chk={h:016x}", rows.len())
}

fn canonical_parity(stdout: &[u8], mode: ParityMode) -> String {
    let s = String::from_utf8_lossy(stdout);
    match mode {
        ParityMode::ExitOk => "exit=0".to_owned(),
        ParityMode::Contains(needle) => {
            if !s.is_empty() && s.contains(needle) {
                format!("contains={needle}")
            } else {
                format!("missing={needle} len={}", stdout.len())
            }
        }
        ParityMode::TrimmedScalar => {
            format!("val={}", s.trim().trim_matches('"').trim_matches('\''))
        }
        ParityMode::LineCount => format!(
            "lines={}",
            s.lines().filter(|l| !l.trim().is_empty()).count()
        ),
        ParityMode::FirstInt => {
            let mut found = None;
            for line in s.lines() {
                let t = line.trim().trim_matches('"');
                if let Ok(v) = t.parse::<i64>() {
                    found = Some(v);
                } else if let Ok(f) = t.parse::<f64>()
                    && f.is_finite()
                {
                    found = Some(f.round() as i64);
                }
            }
            found.map_or_else(|| format!("raw={}", s.trim()), |v| format!("int={v}"))
        }
        ParityMode::SortedTableHash => {
            let rows = s
                .lines()
                .skip(1)
                .map(|l| l.trim().replace('"', ""))
                .filter(|l| !l.is_empty())
                .collect();
            hash_sorted_rows(rows)
        }
        ParityMode::SortedTableRoundedHash => {
            let rows = s
                .lines()
                .skip(1)
                .map(|l| l.trim().replace('"', ""))
                .filter(|l| !l.is_empty())
                .map(|line| {
                    line.split(',')
                        .map(|cell| {
                            let c = cell.trim();
                            if let Ok(iv) = c.parse::<i64>() {
                                iv.to_string()
                            } else if let Ok(f) = c.parse::<f64>()
                                && f.is_finite()
                            {
                                format!("{f:.6e}")
                            } else {
                                c.to_owned()
                            }
                        })
                        .collect::<Vec<_>>()
                        .join(",")
                })
                .collect();
            hash_sorted_rows(rows)
        }
    }
}

fn parse_sorted_csv_rows(stdout: &[u8]) -> Vec<Vec<String>> {
    let s = String::from_utf8_lossy(stdout);
    let mut rows: Vec<Vec<String>> = s
        .lines()
        .skip(1)
        .map(|l| l.trim().replace('"', ""))
        .filter(|l| !l.is_empty())
        .map(|line| line.split(',').map(|c| c.trim().to_owned()).collect())
        .collect();
    rows.sort();
    rows
}

fn compare_csv_tables_tol(
    base: &[Vec<String>],
    peer: &[Vec<String>],
    rel_tol: f64,
) -> Result<(), String> {
    if base.len() != peer.len() {
        return Err(format!("rows {}!={}", base.len(), peer.len()));
    }
    for (ri, (br, pr)) in base.iter().zip(peer).enumerate() {
        if br.len() != pr.len() {
            return Err(format!("r{ri} cols {}!={}", br.len(), pr.len()));
        }
        for (ci, (bc, pc)) in br.iter().zip(pr).enumerate() {
            if bc == pc {
                continue;
            }
            if let (Ok(bi), Ok(pi)) = (bc.parse::<i64>(), pc.parse::<i64>()) {
                if bi != pi {
                    return Err(format!("r{ri}c{ci} int {bi}!={pi}"));
                }
                continue;
            }
            if let (Ok(bf), Ok(pf)) = (bc.parse::<f64>(), pc.parse::<f64>())
                && bf.is_finite()
                && pf.is_finite()
            {
                let scale = 1.0_f64.max(bf.abs()).max(pf.abs());
                if (bf - pf).abs() <= rel_tol * scale {
                    continue;
                }
                return Err(format!("r{ri}c{ci} float {bf}!={pf}"));
            }
            return Err(format!("r{ri}c{ci} '{bc}'!='{pc}'"));
        }
    }
    Ok(())
}

#[cfg(unix)]
fn is_executable_file(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    fs::metadata(path)
        .map(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_executable_file(path: &Path) -> bool {
    path.is_file()
}

fn has_bin(name: &str) -> bool {
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    #[cfg(windows)]
    let exts: Vec<String> = std::env::var("PATHEXT")
        .unwrap_or_else(|_| ".EXE;.CMD;.BAT;.COM".to_owned())
        .split(';')
        .filter(|e| !e.is_empty())
        .map(str::to_owned)
        .collect();
    for dir in std::env::split_paths(&path_var) {
        if is_executable_file(&dir.join(name)) {
            return true;
        }
        #[cfg(windows)]
        for ext in &exts {
            if is_executable_file(&dir.join(format!("{name}{ext}"))) {
                return true;
            }
        }
    }
    false
}

fn file_len(path: &Path) -> Result<u64, String> {
    fs::metadata(path)
        .map(|m| m.len())
        .map_err(|e| format!("stat {}: {e}", path.display()))
}

fn p(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

fn sql_esc(path: &Path) -> String {
    path.to_string_lossy().replace('\'', "''")
}
