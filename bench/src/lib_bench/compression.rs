//! Pure-Rust streaming compression & decompression codec benchmarks (`bz2`, `xz`, `gzip`,
//! `zstd`, `lz4` via `stury::io`).

use std::path::Path;

use stury::io::{
    Compression, OutputCodec, compress_bytes, decompress_bz2, decompress_stream, decompress_with,
    decompress_xz,
};

use super::{fnv1a, push_case_note, read_fixture};
use crate::model::CaseRecord;
use crate::timing::{BenchConfig, ProbeOutcome, measure_lib};

pub fn run(fixtures_dir: &Path, cfg: BenchConfig) -> Result<Vec<CaseRecord>, String> {
    let mut cases = Vec::new();
    let stury_ver = stury::VERSION;

    let raw = read_fixture(fixtures_dir, "config.yaml")?;
    let raw_len = raw.len() as u64;
    let bz2 = read_fixture(fixtures_dir, "config.yaml.bz2")?;
    let xz = read_fixture(fixtures_dir, "config.yaml.xz")?;
    let gz = read_fixture(fixtures_dir, "config.yaml.gz")?;
    let zst = read_fixture(fixtures_dir, "config.yaml.zst")?;
    let lz4 = read_fixture(fixtures_dir, "config.yaml.lz4")?;
    let max_out = raw.len() * 2 + 1024;

    // 1. Streaming decompression across bz2, xz, gzip, zstd, lz4
    {
        let mut entries = vec![
            measure_lib("stury-bz2", Some(stury_ver), raw_len, cfg, || {
                let mut out = Vec::with_capacity(raw.len());
                decompress_bz2(&bz2, &mut out, max_out).expect("decompress_bz2");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(bz2.len() as u64)
            }),
            measure_lib("stury-xz", Some(stury_ver), raw_len, cfg, || {
                let mut out = Vec::with_capacity(raw.len());
                decompress_xz(&xz, &mut out, max_out).expect("decompress_xz");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(xz.len() as u64)
            }),
        ];
        for (tool, codec, src) in [
            ("stury-gzip", Compression::Gzip, &gz),
            ("stury-zstd", Compression::Zstd, &zst),
            ("stury-lz4", Compression::Lz4, &lz4),
        ] {
            entries.push(measure_lib(tool, Some(stury_ver), raw_len, cfg, || {
                let mut out = Vec::with_capacity(raw.len());
                decompress_with(codec, src, &mut out, max_out).expect("decompress");
                ProbeOutcome::checksum(fnv1a(&out)).with_bytes(src.len() as u64)
            }));
        }
        push_case_note(
            &mut cases,
            "compression",
            "io_bz2_xz_decompress",
            "Streaming decompression throughput (uncompressed output MB/s) across bz2, xz, gzip, zstd, lz4 on config.yaml (181 KiB)",
            raw_len,
            Some("Tool label shows compressed stream size in KiB; bz2 & xz use pure-Rust decoders"),
            entries,
        );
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
        push_case_note(
            &mut cases,
            "compression",
            "io_compress_roundtrip",
            "Streaming compress + decompress round-trip (gzip, zstd, lz4) on config.yaml (181 KiB)",
            raw_len,
            Some("Tool label shows compressed stream size in KiB"),
            rt_entries,
        );
    }

    Ok(cases)
}
