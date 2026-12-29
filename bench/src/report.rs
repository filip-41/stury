//! Renders honest, reproducible Markdown benchmark tables directly from `RunReport` JSON.

use std::collections::BTreeMap;

use crate::model::{CaseRecord, RunReport, ToolMeasurement};

/// Render a complete Markdown report directly from a measured `RunReport`.
pub fn render_markdown(report: &RunReport) -> String {
    let mut md = String::new();
    md.push_str(&format!(
        "# stury {} Benchmark Report\n\n",
        report.kind.to_uppercase()
    ));
    md.push_str(&format!(
        "- **stury version**: `{}`\n- **Host**: `{}` (`{}` / ISA `{}`), {} logical CPUs\n- **Hardware counters**: {}\n- **Measured cases**: {}\n- **Timestamp**: `{}`\n\n",
        report.host.stury_version,
        report.host.os,
        report.host.arch,
        report.host.isa_tier,
        report.host.logical_cpus,
        if report.host.hw_counters_available {
            "enabled (instructions + cycles)"
        } else {
            "unavailable"
        },
        report.cases.len(),
        report.timestamp,
    ));

    // Group cases by suite preserving order of first appearance.
    let mut suites: Vec<String> = Vec::new();
    let mut by_suite: BTreeMap<String, Vec<&CaseRecord>> = BTreeMap::new();
    for c in &report.cases {
        if !by_suite.contains_key(&c.suite) {
            suites.push(c.suite.clone());
        }
        by_suite.entry(c.suite.clone()).or_default().push(c);
    }

    // Highlight trailing or close lanes upfront for engineering honesty.
    let trailing = find_trailing_lanes(report);
    if !trailing.is_empty() {
        md.push_str("## Trailing / Close Lanes (stury vs fastest peer)\n\n");
        md.push_str("| Suite | Case | stury | Fastest Peer | Ratio (peer/stury) |\n");
        md.push_str("| --- | --- | ---: | --- | ---: |\n");
        for (suite, case_id, stury_ns, peer_name, peer_ns, ratio) in &trailing {
            md.push_str(&format!(
                "| {} | `{}` | {} | {} ({}) | {:.2}x |\n",
                suite,
                case_id,
                fmt_ns(*stury_ns),
                peer_name,
                fmt_ns(*peer_ns),
                ratio,
            ));
        }
        md.push('\n');
    }

    let all_small_rounds = report
        .cases
        .iter()
        .flat_map(|c| &c.entries)
        .all(|e| e.rounds < 20);
    let tail_col = if all_small_rounds { "Max" } else { "P95" };

    for suite in suites {
        let cases = &by_suite[&suite];
        md.push_str(&format!("## Suite: `{suite}`\n\n"));
        md.push_str(&format!(
            "| Case | Tool | Median | Min | {tail_col} | Throughput | Peak RSS | Insns/iter | vs stury | Parity |\n"
        ));
        md.push_str("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |\n");

        for c in cases {
            let stury_ns = find_stury_baseline(&c.entries).map(|m| m.median_ns);
            for (idx, e) in c.entries.iter().enumerate() {
                let case_col = if idx == 0 {
                    format!("`{}`", c.case_id)
                } else {
                    String::new()
                };
                let tp = if e.throughput_mb_s > 0.0 {
                    if e.throughput_mb_s >= 1000.0 {
                        format!("{:.2} GB/s", e.throughput_mb_s / 1000.0)
                    } else {
                        format!("{:.1} MB/s", e.throughput_mb_s)
                    }
                } else {
                    "—".to_owned()
                };
                let rss = match e.peak_rss_bytes {
                    Some(b) if b > 0 => format!("{:.1} MiB", b as f64 / (1024.0 * 1024.0)),
                    _ => "—".to_owned(),
                };
                let insns = match e.insns_per_iter {
                    Some(n) => fmt_count(n),
                    None => "—".to_owned(),
                };
                let ratio = match stury_ns {
                    Some(s_ns) if s_ns > 0.0 && e.median_ns > 0.0 => {
                        if e.tool.starts_with("stury") {
                            let r = e.median_ns / s_ns;
                            if (e.median_ns - s_ns).abs() < 1e-9 {
                                "1.00x".to_owned()
                            } else {
                                format!("{r:.2}x")
                            }
                        } else {
                            let r = e.median_ns / s_ns;
                            if r >= 1.0 {
                                format!("**{r:.2}x faster**")
                            } else {
                                format!("{r:.2}x (peer faster)")
                            }
                        }
                    }
                    _ => "—".to_owned(),
                };
                let parity_col = if idx == 0 { c.parity.as_str() } else { "" };
                let tool_label = match &e.output_bytes {
                    Some(ob) => format!("{} ({:.1} KiB)", e.tool, *ob as f64 / 1024.0),
                    None => e.tool.clone(),
                };
                md.push_str(&format!(
                    "| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} |\n",
                    case_col,
                    tool_label,
                    fmt_ns(e.median_ns),
                    fmt_ns(e.min_ns),
                    fmt_ns(e.p95_ns),
                    tp,
                    rss,
                    insns,
                    ratio,
                    parity_col,
                ));
            }
        }
        md.push('\n');
    }

    md
}

fn find_stury_baseline(entries: &[ToolMeasurement]) -> Option<&ToolMeasurement> {
    entries
        .iter()
        .find(|e| e.tool == "stury")
        .or_else(|| entries.iter().find(|e| e.tool.starts_with("stury")))
}

/// Find cases where `stury` is slower than or within 15% of the fastest external peer.
pub fn find_trailing_lanes(report: &RunReport) -> Vec<(String, String, f64, String, f64, f64)> {
    let mut out = Vec::new();
    for c in &report.cases {
        let Some(stury_m) = find_stury_baseline(&c.entries) else {
            continue;
        };
        let fastest_peer = c
            .entries
            .iter()
            .filter(|e| !e.tool.starts_with("stury"))
            .min_by(|a, b| a.median_ns.total_cmp(&b.median_ns));
        if let Some(peer) = fastest_peer {
            let ratio = peer.median_ns / stury_m.median_ns.max(1.0);
            if ratio < 1.15 {
                out.push((
                    c.suite.clone(),
                    c.case_id.clone(),
                    stury_m.median_ns,
                    peer.tool.clone(),
                    peer.median_ns,
                    ratio,
                ));
            }
        }
    }
    out.sort_by(|a, b| a.5.total_cmp(&b.5));
    out
}

fn fmt_ns(ns: f64) -> String {
    if ns >= 1_000_000_000.0 {
        format!("{:.3} s", ns / 1e9)
    } else if ns >= 1_000_000.0 {
        format!("{:.2} ms", ns / 1e6)
    } else if ns >= 1_000.0 {
        format!("{:.1} us", ns / 1e3)
    } else {
        format!("{:.0} ns", ns)
    }
}

fn fmt_count(n: f64) -> String {
    if n >= 1e9 {
        format!("{:.2}B", n / 1e9)
    } else if n >= 1e6 {
        format!("{:.2}M", n / 1e6)
    } else if n >= 1e3 {
        format!("{:.1}K", n / 1e3)
    } else {
        format!("{:.0}", n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::HostInfo;

    fn entry(tool: &str, median_ns: f64) -> ToolMeasurement {
        ToolMeasurement {
            tool: tool.to_owned(),
            version: None,
            rounds: 5,
            iters_per_round: 1,
            median_ns,
            min_ns: median_ns,
            p95_ns: median_ns,
            round_ns: vec![median_ns],
            throughput_mib_s: 0.0,
            throughput_mb_s: 0.0,
            peak_rss_bytes: None,
            insns_per_iter: None,
            insns_spread: None,
            cycles_per_iter: None,
            parity_digest: "ok".to_owned(),
            output_bytes: None,
        }
    }

    #[test]
    fn stury_variants_never_labeled_peer_faster() {
        let report = RunReport {
            schema_version: 1,
            kind: "cli".to_owned(),
            timestamp: "unix:0".to_owned(),
            host: HostInfo {
                os: "linux".to_owned(),
                arch: "x86_64".to_owned(),
                isa_tier: "x86-v3".to_owned(),
                logical_cpus: 4,
                stury_version: "0.6.0".to_owned(),
                hw_counters_available: false,
            },
            cases: vec![CaseRecord {
                suite: "cli_json".to_owned(),
                case_id: "sample".to_owned(),
                description: "sample".to_owned(),
                input_bytes: 100,
                parity: "ok".to_owned(),
                extra_note: None,
                entries: vec![
                    entry("stury", 100.0),
                    entry("stury-sq", 94.0),
                    entry("stury-1t", 180.0),
                    entry("jq", 80.0),
                    entry("yq", 200.0),
                ],
            }],
        };

        let md = render_markdown(&report);
        assert!(md.contains("|  | stury-sq | 94 ns | 94 ns | 94 ns | — | — | — | 0.94x |  |"));
        assert!(md.contains("|  | stury-1t | 180 ns | 180 ns | 180 ns | — | — | — | 1.80x |  |"));
        assert!(
            md.contains("|  | jq | 80 ns | 80 ns | 80 ns | — | — | — | 0.80x (peer faster) |  |")
        );
        assert!(
            md.contains("|  | yq | 200 ns | 200 ns | 200 ns | — | — | — | **2.00x faster** |  |")
        );
    }
}
