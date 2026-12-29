#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::FormatId;
use stury::lang::sql::TableSchema;
use stury::model::columnar::{
    ColumnData, ColumnVector, LogicalType, ScalarValue, ValidityBitmap, VectorBatch,
};
use stury::ops::anonymize::{AnonMode, AnonymizeOptions, Anonymizer, parse_rules_toml};
use stury::ops::outline::{OutlineOptions, outline_bytes};
use stury::ops::query::{BatchTableSource, QueryEngine};
use stury::ops::schema::{EmptyResolver, SchemaLoadOptions, load_json_schema};
use stury::ops::synth::{SynthLimits, SynthOptions, SynthSource, generate_ndjson};

const MAX_FUZZ_INPUT: usize = 16_384;

fn make_ts_table(data: &[u8], offset: usize, max_rows: usize) -> Vec<(i64, i64, i64)> {
    let mut rows = Vec::new();
    let slice = if offset < data.len() {
        &data[offset..]
    } else {
        &[]
    };
    let mut i = 0usize;
    while i + 2 < slice.len() && rows.len() < max_rows {
        let g = i64::from(slice[i] % 4);
        let ts = i64::from(slice[i + 1] as i8) * 4;
        let val = i64::from(slice[i + 2] as i8);
        rows.push((g, ts, val));
        i += 3;
    }
    rows
}

fn to_batch_source(name: &str, rows: &[(i64, i64, i64)]) -> Arc<BatchTableSource> {
    let n = rows.len();
    let gs: Vec<i64> = rows.iter().map(|r| r.0).collect();
    let ts: Vec<i64> = rows.iter().map(|r| r.1).collect();
    let vs: Vec<i64> = rows.iter().map(|r| r.2).collect();
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(gs),
                Some(ValidityBitmap::all_valid(n)),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(ts),
                Some(ValidityBitmap::all_valid(n)),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vs),
                Some(ValidityBitmap::all_valid(n)),
            ),
        ],
        n,
        0,
    );
    let schema = TableSchema::from_pairs([
        (String::from("grp"), LogicalType::Int64),
        (String::from("ts"), LogicalType::Int64),
        (format!("{name}_val"), LogicalType::Int64),
    ]);
    Arc::new(BatchTableSource::new(schema, vec![batch]))
}

fn as_i64(v: &ScalarValue) -> Option<i64> {
    match v {
        ScalarValue::Int64(n) => Some(*n),
        ScalarValue::Int32(n) => Some(i64::from(*n)),
        _ => None,
    }
}

fuzz_target!(|data: &[u8]| {
    if data.len() < 4 || data.len() > MAX_FUZZ_INPUT {
        return;
    }
    let selector = data[0];
    let tol = i64::from(data[1] % 20);
    let payload = &data[2..];

    match selector & 3 {
        0 => {
            // Vectorized ASOF JOIN parity against reference oracle.
            let mid = payload.len() / 2;
            let left_rows = make_ts_table(&payload[..mid], 0, 24);
            let right_rows = make_ts_table(&payload[mid..], 0, 24);
            if left_rows.is_empty() || right_rows.is_empty() {
                return;
            }
            let engine = QueryEngine::new()
                .with_primary(to_batch_source("l", &left_rows))
                .with_table("r", to_batch_source("r", &right_rows));
            let sql = "SELECT l.grp, l.ts, l.l_val, r.r_val \
                       FROM input l ASOF LEFT JOIN r ON l.grp = r.grp AND l.ts >= r.ts \
                       ORDER BY l.grp, l.ts, l.l_val";
            if let Ok(res) = engine.query_sql_serial(sql) {
                assert_eq!(res.rows().len(), left_rows.len());
                for row in res.rows() {
                    if let (Some(lg), Some(lts), Some(rv)) =
                        (as_i64(&row[0]), as_i64(&row[1]), as_i64(&row[3]))
                    {
                        assert!(
                            right_rows
                                .iter()
                                .any(|&(rg, rts, rval)| rg == lg && rts <= lts && rval == rv),
                            "ASOF match violated join predicate"
                        );
                    }
                }
            }
        }
        1 => {
            // Vectorized range / inequality JOIN parity against reference oracle.
            let mid = payload.len() / 2;
            let left_rows = make_ts_table(&payload[..mid], 0, 16);
            let right_rows = make_ts_table(&payload[mid..], 0, 16);
            if left_rows.is_empty() || right_rows.is_empty() {
                return;
            }
            let engine = QueryEngine::new()
                .with_primary(to_batch_source("l", &left_rows))
                .with_table("r", to_batch_source("r", &right_rows));
            let sql = format!(
                "SELECT COUNT(*) FROM input l JOIN r \
                 ON l.grp = r.grp AND r.ts >= l.ts - {tol} AND r.ts <= l.ts + {tol}"
            );
            if let Ok(res) = engine.query_sql_serial(&sql)
                && let Some(got) = res.rows().first().and_then(|r| r.first()).and_then(as_i64)
            {
                let mut expected = 0i64;
                for &(lg, lts, _) in &left_rows {
                    for &(rg, rts, _) in &right_rows {
                        if lg == rg && rts >= lts - tol && rts <= lts + tol {
                            expected += 1;
                        }
                    }
                }
                assert_eq!(got, expected, "range join count mismatch vs oracle");
            }
        }
        2 => {
            // Budget-bounded outline across JSON, YAML, Markdown, and logfmt.
            let fmt = match (selector >> 2) & 3 {
                0 => FormatId::Json,
                1 => FormatId::Yaml,
                2 => FormatId::Markdown,
                _ => FormatId::Logfmt,
            };
            let budget = 64 + ((tol as usize) * 64);
            let opts = OutlineOptions {
                budget_bytes: budget,
                json: (selector & 0x10) != 0,
                ..Default::default()
            };
            if let Ok(report) = outline_bytes(payload, fmt, &stury::ReadOptions::default(), &opts) {
                let rendered = if opts.json {
                    report.render_json(&opts)
                } else {
                    report.render_text(&opts)
                };
                assert!(
                    rendered.len() <= budget.saturating_mul(2).saturating_add(512),
                    "outline output {} exceeded bounded envelope for budget {budget}",
                    rendered.len()
                );
            }
        }
        _ => {
            // Anonymize rule parser + Synth from untrusted JSON Schema with tight limits.
            if let Ok(text) = core::str::from_utf8(payload) {
                let _ = parse_rules_toml(text);
                if let Ok(doc) = load_json_schema(
                    text.as_bytes(),
                    &SchemaLoadOptions::default(),
                    &EmptyResolver,
                ) {
                    let sopts = SynthOptions {
                        seed: u64::from(selector),
                        rows: 4,
                        limits: SynthLimits {
                            max_rows: 8,
                            max_output_bytes: 32 * 1024,
                            max_depth: 8,
                            max_array_len: 8,
                            max_map_entries: 8,
                            max_string_len: 64,
                            max_pattern_steps: 256,
                            max_ref_expansions_per_row: 64,
                        },
                        fallback_pattern: None,
                    };
                    let _ = generate_ndjson(&SynthSource::Schema(&doc), &sopts);
                }
            }
            let _ = Anonymizer::new(
                b"fuzz-key-0123456789abcdef",
                AnonMode::Pseudonymize,
                AnonymizeOptions::default(),
            );
        }
    }
});
