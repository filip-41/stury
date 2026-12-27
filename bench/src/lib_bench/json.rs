//! JSON, NDJSON, typed `#[derive(SturyDecode)]`, and zero-DOM serde library benchmarks
//! comparing `stury` against `yyjson` (C), `simd-json`, `sonic-rs`, and `serde_json`.

use std::fs;
use std::path::Path;
use std::sync::Arc;

use serde::Deserialize;
use stury::SturyDecode;
use stury::formats::json::jcs;
use stury::formats::json::partial::PartialJsonParser;
use stury::formats::json::{self, Framing, StreamOptions};
use stury::host::{InlineExecutor, NeverCancel, ThreadPoolExecutor};
use stury::model::columnar::ScalarValue;
use stury::ops::query::{NdjsonTableSource, QueryEngine};

use crate::model::CaseRecord;
use crate::timing::{BenchConfig, ProbeOutcome, check_case_parity, measure_lib};

#[derive(Debug, Deserialize, SturyDecode)]
struct LogDoc {
    cluster: String,
    records: Vec<LogRecord>,
}

#[derive(Debug, Deserialize, SturyDecode)]
struct LogRecord {
    id: i64,
    ts: i64,
    service: String,
    level: String,
    region: String,
    status: i64,
    latency_ms: f64,
    bytes: i64,
    ok: bool,
    tags: Vec<String>,
}

#[derive(Debug, Deserialize, SturyDecode)]
struct NdLogRecord {
    status: i64,
    bytes: i64,
}

fn digest_log_doc(doc: &LogDoc) -> u64 {
    let mut sum = doc.cluster.len() as u64 ^ (doc.records.len() as u64);
    for r in &doc.records {
        sum = sum
            .wrapping_add(r.id as u64)
            .wrapping_add(r.ts as u64)
            .wrapping_add(r.status as u64)
            .wrapping_add(r.bytes as u64)
            .wrapping_add(r.service.len() as u64)
            .wrapping_add(r.level.len() as u64)
            .wrapping_add(r.region.len() as u64)
            .wrapping_add(r.tags.len() as u64)
            .wrapping_add(u64::from(r.ok))
            .wrapping_add((r.latency_ms * 10.0) as u64);
    }
    sum
}

pub fn run(fixtures_dir: &Path, cfg: BenchConfig) -> Result<Vec<CaseRecord>, String> {
    let mut cases = Vec::new();
    let stury_ver = stury::VERSION;

    // 1. JSON validate & DOM build on logs.json + downloaded simdjson-data corpora if present
    let mut json_inputs: Vec<(&str, std::path::PathBuf)> =
        vec![("logs", fixtures_dir.join("logs.json"))];
    for (name, rel) in [
        ("twitter", "corpus/twitter.json"),
        ("citm_catalog", "corpus/citm_catalog.json"),
        ("canada", "corpus/canada.json"),
    ] {
        let p = fixtures_dir.join(rel);
        if p.exists() {
            json_inputs.push((name, p));
        }
    }

    for (name, path) in &json_inputs {
        let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
        let len = data.len() as u64;

        // 1a. Validate (strict RFC 8259)
        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            json::validate(&data).expect("stury validate");
            ProbeOutcome::count(len)
        }));
        entries.push(measure_lib("yyjson", Some("0.13.0"), len, cfg, || {
            yyjson_peer::read_root_len(&data).expect("yyjson validate");
            ProbeOutcome::count(len)
        }));
        {
            let mut simd_buf = vec![0u8; data.len()];
            entries.push(measure_lib("simd-json", Some("0.19"), len, cfg, || {
                simd_buf.copy_from_slice(&data);
                let _ = simd_json::to_tape(&mut simd_buf).expect("simd-json validate");
                ProbeOutcome::count(len)
            }));
        }
        entries.push(measure_lib("sonic-rs", Some("0.5"), len, cfg, || {
            let _: serde::de::IgnoredAny = sonic_rs::from_slice(&data).expect("sonic-rs validate");
            ProbeOutcome::count(len)
        }));
        entries.push(measure_lib("serde_json", Some("1"), len, cfg, || {
            let _: serde::de::IgnoredAny =
                serde_json::from_slice(&data).expect("serde_json validate");
            ProbeOutcome::count(len)
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "json".into(),
            case_id: format!("validate_{name}"),
            description: format!(
                "Strict JSON validation on {name}.json (simd-json copies immutable &[u8] into a reusable buffer for in-place parse; yyjson validates via yyjson_read+free)"
            ),
            input_bytes: len,
            parity,
            extra_note: Some(
                "simd-json mutates input in place so each timed call copies &[u8] into a pre-allocated buffer; yyjson has no DOM-less validator and runs yyjson_read(..., 0) + yyjson_doc_free on immutable &[u8]".into(),
            ),
            entries,
        });

        // 1b. DOM / Tape build (exact top-level element count parity)
        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let tape = json::build(&data).expect("stury build");
            let top = tape.container_len(0).unwrap_or(0) as u64;
            ProbeOutcome::count(top)
        }));
        entries.push(measure_lib("yyjson", Some("0.13.0"), len, cfg, || {
            let top = yyjson_peer::read_root_len(&data).expect("yyjson DOM");
            ProbeOutcome::count(top)
        }));
        {
            let mut simd_buf = vec![0u8; data.len()];
            entries.push(measure_lib("simd-json", Some("0.19"), len, cfg, || {
                simd_buf.copy_from_slice(&data);
                let tape = simd_json::to_tape(&mut simd_buf).expect("simd-json tape");
                let top = simd_tape_top_len(&tape);
                ProbeOutcome::count(top)
            }));
        }
        entries.push(measure_lib("sonic-rs", Some("0.5"), len, cfg, || {
            let v: sonic_rs::Value = sonic_rs::from_slice(&data).expect("sonic-rs DOM");
            let top = sonic_top_len(&v);
            ProbeOutcome::count(top)
        }));
        entries.push(measure_lib("serde_json", Some("1"), len, cfg, || {
            let v: serde_json::Value = serde_json::from_slice(&data).expect("serde_json DOM");
            let top = match &v {
                serde_json::Value::Object(m) => m.len() as u64,
                serde_json::Value::Array(a) => a.len() as u64,
                _ => 0,
            };
            ProbeOutcome::count(top)
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "json".into(),
            case_id: format!("dom_build_{name}"),
            description: format!(
                "JSON tape/DOM parse on {name}.json (simd-json copies immutable &[u8] into a reusable buffer for to_tape)"
            ),
            input_bytes: len,
            parity,
            extra_note: Some(
                "simd-json requires mutable input and copies &[u8] into a pre-allocated buffer before simd_json::to_tape; yyjson runs yyjson_read + yyjson_doc_free on immutable &[u8]".into(),
            ),
            entries,
        });
    }

    // 2. Typed Rust struct decode: #[derive(SturyDecode)], zero-DOM serde_bridge, sonic-rs, serde_json
    {
        let data =
            fs::read(fixtures_dir.join("logs.json")).map_err(|e| format!("read logs.json: {e}"))?;
        let len = data.len() as u64;
        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let doc: LogDoc = stury::from_json_slice(&data).expect("SturyDecode");
            ProbeOutcome::checksum(digest_log_doc(&doc))
        }));
        entries.push(measure_lib(
            "stury-serde-bridge",
            Some(stury_ver),
            len,
            cfg,
            || {
                let doc: LogDoc =
                    stury::serde_bridge::from_json_slice(&data).expect("stury serde_bridge");
                ProbeOutcome::checksum(digest_log_doc(&doc))
            },
        ));
        entries.push(measure_lib("sonic-rs", Some("0.5"), len, cfg, || {
            let doc: LogDoc = sonic_rs::from_slice(&data).expect("sonic-rs typed");
            ProbeOutcome::checksum(digest_log_doc(&doc))
        }));
        entries.push(measure_lib("serde_json", Some("1"), len, cfg, || {
            let doc: LogDoc = serde_json::from_slice(&data).expect("serde_json typed");
            ProbeOutcome::checksum(digest_log_doc(&doc))
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "json".into(),
            case_id: "typed_decode_logs".into(),
            description: "Typed struct decode of 8,000 log records (SturyDecode vs zero-DOM serde vs sonic-rs vs serde_json)".into(),
            input_bytes: len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 3. NDJSON stream validation (1t & mt) vs line-by-line sonic-rs & serde_json
    {
        let data = fs::read(fixtures_dir.join("logs.ndjson"))
            .map_err(|e| format!("read logs.ndjson: {e}"))?;
        let len = data.len() as u64;
        let pool = ThreadPoolExecutor::available();
        let mut entries = Vec::new();

        entries.push(measure_lib("stury-1t", Some(stury_ver), len, cfg, || {
            let stats = json::validate_stream(
                &data,
                Framing::Ndjson,
                StreamOptions::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .expect("stury ndjson validate 1t");
            ProbeOutcome::count(stats.emitted)
        }));
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let stats = json::validate_stream(
                &data,
                Framing::Ndjson,
                StreamOptions::default(),
                &pool,
                &NeverCancel,
            )
            .expect("stury ndjson validate mt");
            ProbeOutcome::count(stats.emitted)
        }));
        entries.push(measure_lib("sonic-rs", Some("0.5"), len, cfg, || {
            let mut n = 0u64;
            for line in data.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
                let _: serde::de::IgnoredAny = sonic_rs::from_slice(line).expect("sonic-rs line");
                n += 1;
            }
            ProbeOutcome::count(n)
        }));
        entries.push(measure_lib("serde_json", Some("1"), len, cfg, || {
            let mut n = 0u64;
            for line in data.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
                let _: serde::de::IgnoredAny =
                    serde_json::from_slice(line).expect("serde_json line");
                n += 1;
            }
            ProbeOutcome::count(n)
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "json".into(),
            case_id: "ndjson_validate_20k".into(),
            description: "NDJSON stream validation over 20,000 log lines (1t & parallel vs sonic-rs & serde_json)".into(),
            input_bytes: len,
            parity,
            extra_note: None,
            entries,
        });

        // 4. Columnar NDJSON aggregation (SUM(bytes) WHERE status = 503)
        let ndjson_ra: Arc<dyn stury::host::ReadAt> =
            Arc::new(stury::host::OwnedReadAt::new(Arc::from(data.as_slice())));
        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let src =
                NdjsonTableSource::from_read_at(Arc::clone(&ndjson_ra)).expect("ndjson source");
            let res = QueryEngine::new()
                .with_primary(Arc::new(src))
                .query_sql_serial("SELECT SUM(bytes) FROM input WHERE status = 503")
                .expect("ndjson sql");
            let sum = match res.rows().first().and_then(|r| r.first()) {
                Some(ScalarValue::Int64(v)) => *v as u64,
                Some(ScalarValue::Int128(v)) => *v as u64,
                Some(ScalarValue::UInt64(v)) => *v,
                Some(ScalarValue::Decimal128 {
                    value, scale: 0, ..
                }) => *value as u64,
                Some(ScalarValue::Float64(v)) => v.round() as u64,
                _ => 0,
            };
            ProbeOutcome::count(sum)
        }));
        entries.push(measure_lib("sonic-rs", Some("0.5"), len, cfg, || {
            let mut sum = 0i64;
            for line in data.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
                let r: NdLogRecord = sonic_rs::from_slice(line).expect("sonic-rs nd");
                if r.status == 503 {
                    sum += r.bytes;
                }
            }
            ProbeOutcome::count(sum as u64)
        }));
        entries.push(measure_lib("serde_json", Some("1"), len, cfg, || {
            let mut sum = 0i64;
            for line in data.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
                let r: NdLogRecord = serde_json::from_slice(line).expect("serde_json nd");
                if r.status == 503 {
                    sum += r.bytes;
                }
            }
            ProbeOutcome::count(sum as u64)
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "json".into(),
            case_id: "ndjson_columnar_sum".into(),
            description: "Columnar NDJSON filtered aggregation SUM(bytes) WHERE status=503".into(),
            input_bytes: len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 5. RFC 8785 JCS canonicalization on logs.json (8,000 records)
    {
        let data =
            fs::read(fixtures_dir.join("logs.json")).map_err(|e| format!("read logs.json: {e}"))?;
        let len = data.len() as u64;
        let sample = jcs::canonicalize_json(&data).map_err(|e| format!("jcs sample: {e}"))?;
        jcs::validate_jcs(&sample).map_err(|e| format!("jcs validate sample: {e}"))?;
        let expected_len = sample.len() as u64;
        let entries = vec![measure_lib("stury", Some(stury_ver), len, cfg, || {
            let out = jcs::canonicalize_json(&data).expect("stury jcs");
            debug_assert_eq!(out.len() as u64, expected_len);
            ProbeOutcome::count(out.len() as u64).with_bytes(out.len() as u64)
        })];
        cases.push(CaseRecord {
            suite: "json".into(),
            case_id: "json_jcs_canonicalize_logs".into(),
            description: "RFC 8785 JCS canonicalization of logs.json (8,000 objects)".into(),
            input_bytes: len,
            parity: "ok".into(),
            extra_note: Some("Output verified via jcs::validate_jcs".into()),
            entries,
        });
    }

    // 6. Incremental Partial JSON streaming (64 B chunks) over logs.json
    {
        let data =
            fs::read(fixtures_dir.join("logs.json")).map_err(|e| format!("read logs.json: {e}"))?;
        let len = data.len() as u64;
        let entries = vec![measure_lib("stury", Some(stury_ver), len, cfg, || {
            let mut parser = PartialJsonParser::new();
            for chunk in data.chunks(64) {
                parser.feed(chunk).expect("partial feed");
            }
            parser.finish().expect("partial finish");
            let snap = parser.snapshot_json().expect("partial snapshot");
            debug_assert_eq!(snap.len() as u64, len);
            ProbeOutcome::count(snap.len() as u64)
        })];
        cases.push(CaseRecord {
            suite: "json".into(),
            case_id: "json_partial_stream".into(),
            description:
                "Incremental PartialJsonParser streaming logs.json in 64 B chunks + snapshot_json"
                    .into(),
            input_bytes: len,
            parity: "ok".into(),
            extra_note: None,
            entries,
        });
    }

    Ok(cases)
}

fn sonic_top_len(v: &sonic_rs::Value) -> u64 {
    use sonic_rs::JsonContainerTrait as _;
    if let Some(o) = v.as_object() {
        o.len() as u64
    } else if let Some(a) = v.as_array() {
        a.len() as u64
    } else {
        0
    }
}

fn simd_tape_top_len(tape: &simd_json::Tape<'_>) -> u64 {
    match tape.0.first() {
        Some(simd_json::Node::Object { len, .. } | simd_json::Node::Array { len, .. }) => {
            *len as u64
        }
        _ => 0,
    }
}

mod yyjson_peer {
    use std::ffi::{c_char, c_int};

    unsafe extern "C" {
        fn stury_yyjson_read_root_len(dat: *const c_char, len: usize, out_len: *mut usize)
        -> c_int;
    }

    /// Parse immutable JSON bytes with `yyjson 0.13.0` (`yyjson_read(..., 0)` + `yyjson_doc_free`)
    /// and return the top-level container length (`0` for non-containers), or `None` on invalid JSON.
    pub(super) fn read_root_len(data: &[u8]) -> Option<u64> {
        let mut root_len = 0usize;
        // SAFETY: `data.as_ptr()` is valid for `data.len()` immutable bytes and `&mut root_len`
        // is a valid, aligned writable pointer; `stury_yyjson_read_root_len` does not retain
        // either pointer after returning.
        let ok = unsafe {
            stury_yyjson_read_root_len(data.as_ptr().cast::<c_char>(), data.len(), &mut root_len)
        };
        (ok != 0).then_some(root_len as u64)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_peers_agree_on_valid_and_reject_malformed() {
        let valid_obj = br#"{"a": 1, "b": [true, false, null, "hi\u0021"], "c": {"k": -3.5}}"#;
        let stury_tape = json::build(valid_obj).expect("stury valid");
        let stury_len = stury_tape.container_len(0).unwrap_or(0) as u64;
        assert_eq!(stury_len, 3);
        assert_eq!(yyjson_peer::read_root_len(valid_obj), Some(3));
        let mut buf = valid_obj.to_vec();
        let simd_tape = simd_json::to_tape(&mut buf).expect("simd-json valid");
        assert_eq!(simd_tape_top_len(&simd_tape), 3);
        let sonic_v: sonic_rs::Value = sonic_rs::from_slice(valid_obj).expect("sonic valid");
        assert_eq!(sonic_top_len(&sonic_v), 3);

        let valid_arr = br#"[1, 2, 3, 4]"#;
        assert_eq!(yyjson_peer::read_root_len(valid_arr), Some(4));
        let mut buf_arr = valid_arr.to_vec();
        assert_eq!(
            simd_tape_top_len(&simd_json::to_tape(&mut buf_arr).expect("simd arr")),
            4
        );

        let malformed_syntax: &[&[u8]] = &[
            br#"{"a": 01}"#,
            br#"{"a": [1, 2,]}"#,
            br#"{"a": "bad\xescape"}"#,
            b"{\"a\": \"\x01\"}",
            br#"{"a": 1} trailing"#,
            br#"{"a": {"nested": tru}}"#,
        ];
        for bad in malformed_syntax {
            assert!(
                json::validate(bad).is_err(),
                "stury should reject {:?}",
                bad
            );
            assert!(
                yyjson_peer::read_root_len(bad).is_none(),
                "yyjson should reject {:?}",
                bad
            );
            let mut b = bad.to_vec();
            assert!(
                simd_json::to_tape(&mut b).is_err(),
                "simd-json should reject {:?}",
                bad
            );
            assert!(
                sonic_rs::from_slice::<serde::de::IgnoredAny>(bad).is_err(),
                "sonic-rs IgnoredAny should reject {:?}",
                bad
            );
            assert!(
                serde_json::from_slice::<serde::de::IgnoredAny>(bad).is_err(),
                "serde_json should reject {:?}",
                bad
            );
        }

        // Strict UTF-8 validation check: stury, yyjson, simd-json, and sonic-rs IgnoredAny
        // all reject invalid UTF-8 bytes inside strings. (Note: `sonic_rs::LazyValue` panics
        // on invalid UTF-8 in debug builds, and `serde_json::IgnoredAny` skips UTF-8 checks.)
        let bad_utf8 = b"{\"a\": \"\xff\"}";
        assert!(json::validate(bad_utf8).is_err());
        assert!(yyjson_peer::read_root_len(bad_utf8).is_none());
        let mut b = bad_utf8.to_vec();
        assert!(simd_json::to_tape(&mut b).is_err());
        assert!(sonic_rs::from_slice::<serde::de::IgnoredAny>(bad_utf8).is_err());
    }

    #[test]
    fn jcs_and_partial_json_roundtrip() {
        let src = br#"{"z": 1.0, "a": [true, "hi\u0021"], "m": -0.0}"#;
        let canon = jcs::canonicalize_json(src).expect("jcs");
        assert_eq!(canon, br#"{"a":[true,"hi!"],"m":0,"z":1}"#);
        jcs::validate_jcs(&canon).expect("validate_jcs");
        let canon2 = jcs::canonicalize_json(&canon).expect("jcs idempotent");
        assert_eq!(canon, canon2);

        let mut p = PartialJsonParser::new();
        for ch in src.chunks(5) {
            p.feed(ch).expect("feed");
        }
        p.finish().expect("finish");
        assert_eq!(p.snapshot_json().expect("snap"), src);
    }
}
