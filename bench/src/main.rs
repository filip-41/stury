//! `stury-bench`: Unified, reproducible multi-format library & CLI benchmark harness for `stury`.
//!
//! Subcommands:
//! - `stury-bench fixtures [--check] [--generated-only] [--force] [--print-hashes]`
//! - `stury-bench lib [--suite NAME[,NAME...]] [--json OUT] [--md OUT] [--quick] [--rounds N]`
//! - `stury-bench cli [--suite NAME[,NAME...]] [--stury PATH] [--json OUT] [--md OUT] [--rounds N]`
//! - `stury-bench ab --base BASE.json --cand CAND.json [--md OUT]`
//! - `stury-bench report --in RUN.json [--md OUT]`

mod ab;
mod cli_bench;
mod counters;
mod r#gen;
mod lib_bench;
mod model;
mod report;
mod timing;

use std::fs;
use std::path::{Path, PathBuf};
use std::process;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::cli_bench::{ALL_CLI_SUITES, CliBenchConfig, run_cli_suites};
use crate::counters::read_hw_counters;
use crate::r#gen::{
    FixtureOpts, default_fixtures_dir, default_manifest_path, materialize_fixtures,
};
use crate::lib_bench::{ALL_SUITES, run_suites};
use crate::model::{HostInfo, RunReport};
use crate::timing::BenchConfig;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help" | "help") {
        print_usage();
        return;
    }

    let res = match args[0].as_str() {
        "fixtures" => cmd_fixtures(&args[1..]),
        "lib" => cmd_lib(&args[1..]),
        "cli" => cmd_cli(&args[1..]),
        "ab" => cmd_ab(&args[1..]),
        "report" => cmd_report(&args[1..]),
        other => {
            eprintln!("unknown subcommand `{other}`");
            print_usage();
            Err(2)
        }
    };
    process::exit(res.unwrap_or_else(|c| c));
}

fn print_usage() {
    eprintln!(
        "stury-bench — reproducible multi-format benchmark harness for stury\n\n\
USAGE:\n\
  stury-bench fixtures [--check] [--generated-only] [--force] [--print-hashes] [--scale] [--dir DIR]\n\
  stury-bench lib [--suite LIST] [--json OUT] [--md OUT] [--quick] [--rounds N] [--dir DIR]\n\
  stury-bench cli [--suite LIST] [--stury PATH] [--json OUT] [--md OUT] [--quick] [--rounds N] [--dir DIR]\n\
  stury-bench ab --base BASE.json --cand CAND.json [--md OUT]\n\
  stury-bench report --in RUN.json [--md OUT]\n\n\
LIB SUITES: {}\n\
CLI SUITES: {}",
        ALL_SUITES.join(", "),
        ALL_CLI_SUITES.join(", "),
    );
}

fn next_arg<'a>(args: &'a [String], i: &mut usize, flag: &str) -> Result<&'a str, i32> {
    *i += 1;
    args.get(*i).map(String::as_str).ok_or_else(|| {
        eprintln!("{flag} requires a value");
        2
    })
}

fn push_suites(suites: &mut Vec<String>, arg: &str) {
    suites.extend(arg.split(',').filter(|s| !s.is_empty()).map(str::to_owned));
}

fn read_run_report(path: &Path, label: &str) -> Result<RunReport, i32> {
    fs::read_to_string(path)
        .map_err(|e| e.to_string())
        .and_then(|s| serde_json::from_str(&s).map_err(|e| e.to_string()))
        .map_err(|e| {
            eprintln!("failed to read {label} {}: {e}", path.display());
            2
        })
}

struct CommonRunFlags {
    suites: Vec<String>,
    json_out: Option<PathBuf>,
    md_out: Option<PathBuf>,
    dir: PathBuf,
    quick: bool,
    rounds: Option<usize>,
}

impl CommonRunFlags {
    fn parse(
        args: &[String],
        mut on_extra: impl FnMut(&str, &[String], &mut usize) -> Result<bool, i32>,
    ) -> Result<Self, i32> {
        let mut f = Self {
            suites: Vec::new(),
            json_out: None,
            md_out: None,
            dir: default_fixtures_dir(),
            quick: false,
            rounds: None,
        };
        let mut i = 0;
        while i < args.len() {
            match args[i].as_str() {
                "--suite" => push_suites(&mut f.suites, next_arg(args, &mut i, "--suite")?),
                "--json" => f.json_out = Some(PathBuf::from(next_arg(args, &mut i, "--json")?)),
                "--md" => f.md_out = Some(PathBuf::from(next_arg(args, &mut i, "--md")?)),
                "--dir" => f.dir = PathBuf::from(next_arg(args, &mut i, "--dir")?),
                "--quick" => {
                    f.quick = true;
                    f.rounds = None;
                }
                "--rounds" => {
                    if let Ok(r) = next_arg(args, &mut i, "--rounds")?.parse::<usize>() {
                        f.rounds = Some(r.max(1));
                    }
                }
                other => {
                    if !on_extra(other, args, &mut i)? {
                        eprintln!("unknown flag `{other}`");
                        return Err(2);
                    }
                }
            }
            i += 1;
        }
        Ok(f)
    }
}

fn cmd_fixtures(args: &[String]) -> Result<i32, i32> {
    let mut opts = FixtureOpts::default();
    let mut dir = default_fixtures_dir();
    let mut manifest = default_manifest_path();

    let mut scale = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--check" => opts.check_only = true,
            "--generated-only" => opts.generated_only = true,
            "--force" => opts.force = true,
            "--print-hashes" => opts.print_hashes = true,
            "--require-downloads" => opts.require_downloads = true,
            "--scale" => scale = true,
            "--dir" => dir = PathBuf::from(next_arg(args, &mut i, "--dir")?),
            "--manifest" => manifest = PathBuf::from(next_arg(args, &mut i, "--manifest")?),
            other => {
                eprintln!("unknown flag `{other}`");
                return Err(2);
            }
        }
        i += 1;
    }

    if scale {
        crate::r#gen::materialize_scale_fixtures(&dir, opts.force).map_err(|e| {
            eprintln!("error: {e}");
            1
        })?;
        return Ok(0);
    }

    materialize_fixtures(&manifest, &dir, opts).map_err(|e| {
        eprintln!("error: {e}");
        1
    })?;
    Ok(0)
}

fn cmd_lib(args: &[String]) -> Result<i32, i32> {
    let f = CommonRunFlags::parse(args, |_, _, _| Ok(false))?;
    let mut cfg = if f.quick {
        BenchConfig::quick()
    } else {
        BenchConfig::default()
    };
    if let Some(r) = f.rounds {
        cfg.rounds = r;
    }

    let cases = run_suites(&f.dir, &f.suites, cfg).map_err(|e| {
        eprintln!("lib bench error: {e}");
        1
    })?;
    let rep = build_report("lib", cases);
    Ok(emit_report(
        &rep,
        f.json_out.as_deref(),
        f.md_out.as_deref(),
    ))
}

fn cmd_cli(args: &[String]) -> Result<i32, i32> {
    let mut stury_bin = discover_stury_bin();
    let f = CommonRunFlags::parse(args, |flag, args, i| match flag {
        "--stury" => {
            stury_bin = PathBuf::from(next_arg(args, i, "--stury")?);
            Ok(true)
        }
        _ => Ok(false),
    })?;

    let cfg = CliBenchConfig {
        stury_bin,
        warmups: 1,
        rounds: f.rounds.unwrap_or(if f.quick { 3 } else { 5 }),
        suites: f.suites,
    };
    let cases = run_cli_suites(&f.dir, &cfg).map_err(|e| {
        eprintln!("cli bench error: {e}");
        1
    })?;
    let rep = build_report("cli", cases);
    Ok(emit_report(
        &rep,
        f.json_out.as_deref(),
        f.md_out.as_deref(),
    ))
}

fn cmd_ab(args: &[String]) -> Result<i32, i32> {
    let mut base_path: Option<PathBuf> = None;
    let mut cand_path: Option<PathBuf> = None;
    let mut md_out: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--base" => base_path = Some(PathBuf::from(next_arg(args, &mut i, "--base")?)),
            "--cand" => cand_path = Some(PathBuf::from(next_arg(args, &mut i, "--cand")?)),
            "--md" => md_out = Some(PathBuf::from(next_arg(args, &mut i, "--md")?)),
            other => {
                eprintln!("unknown flag `{other}`");
                return Err(2);
            }
        }
        i += 1;
    }

    let (Some(bp), Some(cp)) = (base_path, cand_path) else {
        eprintln!("ab requires --base BASE.json and --cand CAND.json");
        return Err(2);
    };
    let base = read_run_report(&bp, "base")?;
    let cand = read_run_report(&cp, "cand")?;

    let verdicts = ab::compare_reports(&base, &cand);
    let (md, exit_code) = ab::format_ab_markdown(&verdicts);
    if let Some(p) = md_out
        && let Err(e) = write_file_ensuring_parent(&p, md.as_bytes())
    {
        eprintln!("write {}: {e}", p.display());
        return Err(1);
    }
    print!("{md}");
    Ok(exit_code)
}

fn cmd_report(args: &[String]) -> Result<i32, i32> {
    let mut in_path: Option<PathBuf> = None;
    let mut md_out: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--in" => in_path = Some(PathBuf::from(next_arg(args, &mut i, "--in")?)),
            "--md" => md_out = Some(PathBuf::from(next_arg(args, &mut i, "--md")?)),
            other => {
                eprintln!("unknown flag `{other}`");
                return Err(2);
            }
        }
        i += 1;
    }

    let Some(inp) = in_path else {
        eprintln!("report requires --in RUN.json");
        return Err(2);
    };
    let rep = read_run_report(&inp, "report")?;
    let md = report::render_markdown(&rep);
    if let Some(out) = md_out {
        if let Err(e) = write_file_ensuring_parent(&out, md.as_bytes()) {
            eprintln!("write {}: {e}", out.display());
            return Err(1);
        }
    } else {
        print!("{md}");
    }
    Ok(0)
}

fn build_report(kind: &str, cases: Vec<model::CaseRecord>) -> RunReport {
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| format!("unix:{}", d.as_secs()))
        .unwrap_or_else(|_| "unix:0".to_owned());
    let cpus = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1);

    RunReport {
        schema_version: 1,
        kind: kind.to_owned(),
        timestamp: ts,
        host: HostInfo {
            os: std::env::consts::OS.to_owned(),
            arch: std::env::consts::ARCH.to_owned(),
            isa_tier: stury::kern::detect_tier().as_str().to_owned(),
            logical_cpus: cpus,
            stury_version: stury::VERSION.to_owned(),
            hw_counters_available: read_hw_counters().is_some(),
        },
        cases,
    }
}

fn emit_report(rep: &RunReport, json_out: Option<&Path>, md_out: Option<&Path>) -> i32 {
    if let Some(jp) = json_out {
        let json = match serde_json::to_string_pretty(rep) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("serialize json: {e}");
                return 1;
            }
        };
        if let Err(e) = write_file_ensuring_parent(jp, json.as_bytes()) {
            eprintln!("write {}: {e}", jp.display());
            return 1;
        }
    }

    let md = report::render_markdown(rep);
    if let Some(mp) = md_out
        && let Err(e) = write_file_ensuring_parent(mp, md.as_bytes())
    {
        eprintln!("write {}: {e}", mp.display());
        return 1;
    }
    print!("{md}");

    let any_mismatch = rep.cases.iter().any(|c| c.parity.starts_with("mismatch"));
    if any_mismatch {
        eprintln!("ERROR: output parity mismatch detected in one or more benchmark cases!");
        return 2;
    }
    0
}

fn write_file_ensuring_parent(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    fs::write(path, bytes).map_err(|e| e.to_string())
}

fn discover_stury_bin() -> PathBuf {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let repo_root = manifest_dir.parent().unwrap_or(Path::new("."));
    let candidates = [
        repo_root.join("target/release-cli/stury"),
        repo_root.join("target/release/stury"),
        repo_root.join("target/debug/stury"),
    ];
    for c in candidates {
        if c.exists() {
            return c;
        }
    }
    repo_root.join("target/release-cli/stury")
}
