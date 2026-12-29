//! Pure-Rust streaming compression & decompression codec benchmarks (`bz2`, `xz`, `gzip`,
//! `zstd`, `lz4` via `stury::io`).

use std::fs;
use std::path::Path;

use stury::io::{
    Compression, OutputCodec, compress_bytes, decompress_bz2, decompress_stream, decompress_with,
    decompress_xz,
};

use super::fnv1a;
use crate::model::CaseRecord;
use crate::timing::{BenchConfig, ProbeOutcome, check_case_parity, measure_lib};

pub fn run(fixtures_dir: &Path, cfg: BenchConfig) -> Result<Vec<CaseRecord>, String> {
    let mut cases = Vec::new();
    let stury_ver = stury::VERSION;

    let raw =
        fs::read(fixtures_dir.join("config.yaml")).map_err(|e| format!("read config.yaml: {e}"))?;
    let raw_len = raw.len() as u64;
    let bz2 = fs::read(fixtures_dir.join("config.yaml.bz2"))
        .map_err(|e| format!("read config.yaml.bz2: {e}"))?;
    let xz = fs::read(fixtures_dir.join("config.yaml.xz"))
        .map_err(|e| format!("read config.yaml.xz: {e}"))?;
    let gz = fs::read(fixtures_dir.join("config.yaml.gz"))
        .map_err(|e| format!("read config.yaml.gz: {e}"))?;
    let zst = fs::read(fixtures_dir.join("config.yaml.zst"))
        .map_err(|e| format!("read config.yaml.zst: {e}"))?;
    let lz4 = fs::read(fixtures_dir.join("config.yaml.lz4"))
        .map_err(|e| format!("read config.yaml.lz4: {e}"))?;
    let max_out = raw.len() * 2 + 1024;

    // 1. Streaming decompression across bz2, xz, gzip, zstd, lz4
    {
        let mut entries = Vec::new();
        entries.push(measure_lib(
            "stury-bz2",
            Some(stury_ver),
            raw_len,
            cfg,
            || {
                let mut out = Vec::with_capacity(raw.len());
                decompress_bz2(&bz2, &mut out, max_out).expect("decompress_bz2");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(bz2.len() as u64)
            },
        ));
        entries.push(measure_lib(
            "stury-xz",
            Some(stury_ver),
            raw_len,
            cfg,
            || {
                let mut out = Vec::with_capacity(raw.len());
                decompress_xz(&xz, &mut out, max_out).expect("decompress_xz");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(xz.len() as u64)
            },
        ));
        entries.push(measure_lib(
            "stury-gzip",
            Some(stury_ver),
            raw_len,
            cfg,
            || {
                let mut out = Vec::with_capacity(raw.len());
                decompress_with(Compression::Gzip, &gz, &mut out, max_out)
                    .expect("decompress_gzip");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(gz.len() as u64)
            },
        ));
        entries.push(measure_lib(
            "stury-zstd",
            Some(stury_ver),
            raw_len,
            cfg,
            || {
                let mut out = Vec::with_capacity(raw.len());
                decompress_with(Compression::Zstd, &zst, &mut out, max_out)
                    .expect("decompress_zstd");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(zst.len() as u64)
            },
        ));
        entries.push(measure_lib(
            "stury-lz4",
            Some(stury_ver),
            raw_len,
            cfg,
            || {
                let mut out = Vec::with_capacity(raw.len());
                decompress_with(Compression::Lz4, &lz4, &mut out, max_out).expect("decompress_lz4");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(lz4.len() as u64)
            },
        ));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "compression".into(),
            case_id: "io_bz2_xz_decompress".into(),
            description: "Streaming decompression throughput (uncompressed output MB/s) across bz2, xz, gzip, zstd, lz4 on config.yaml (181 KiB)".into(),
            input_bytes: raw_len,
            parity,
            extra_note: Some("Tool label shows compressed stream size in KiB; bz2 & xz use pure-Rust decoders".into()),
            entries,
        });
    }

    // 2. Streaming compress + decompress round-trip across gzip, zstd, lz4
    {
        let mut rt_entries = Vec::new();
        for (tool, codec) in [
            ("stury-gzip", OutputCodec::Gzip),
            ("stury-zstd", OutputCodec::Zstd),
            ("stury-lz4", OutputCodec::Lz4),
        ] {
            rt_entries.push(measure_lib(tool, Some(stury_ver), raw_len, cfg, || {
                let mut comp = Vec::with_capacity(raw.len() / 4);
                compress_bytes(codec, None, &raw, &mut comp).expect("compress");
                let mut out = Vec::with_capacity(raw.len());
                decompress_stream(codec, &comp, &mut out, max_out).expect("decompress");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(comp.len() as u64)
            }));
        }
        let rt_parity = check_case_parity(&rt_entries);
        cases.push(CaseRecord {
            suite: "compression".into(),
            case_id: "io_compress_roundtrip".into(),
            description: "Streaming compress + decompress round-trip (gzip, zstd, lz4) on config.yaml (181 KiB)".into(),
            input_bytes: raw_len,
            parity: rt_parity,
            extra_note: Some("Tool label shows compressed stream size in KiB".into()),
            entries: rt_entries,
        });
    }

    Ok(cases)
}
