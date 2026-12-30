#![no_main]

use std::sync::Arc;

use arbitrary::Unstructured;
use libfuzzer_sys::fuzz_target;
use stury::formats::json;
use stury::formats::parquet::write::{ParquetBatchWriter, ParquetWriteOptions};
use stury::formats::parquet::{CompressionCodec, read_parquet_batches};
use stury::formats::xml::cst::{parse_xml_cst, project_xml_tape};
use stury::formats::xml::write::{XmlBatchWriter, XmlWriteOptions, XmlWriter};
use stury::formats::yaml::cst::{QuotingPolicy, parse_yaml_cst, project_yaml_tape};
use stury::formats::yaml::write::{FactsPolicy, YamlBatchWriter, YamlWriteOptions, YamlWriter};
use stury::host::{ByteRead, InlineExecutor, IoError, NeverCancel, OwnedReadAt};
use stury::io::stream::{ChunkTranscoder, TextEncoding, TranscodePolicy, TranscodingReader};
use stury::model::columnar::VectorBatch;
use stury::model::cst::SourceBuf;
use stury::model::write::{FormatBatchWriter, FormatWriter, WriteOptions};
use stury_fuzz::{ChunkedReader, FuzzBatchConfig, build_fuzz_batch, build_scalar};

const MAX_FUZZ_INPUT: usize = 16_384;

const ALL_ENCODINGS: [TextEncoding; 7] = [
    TextEncoding::Auto,
    TextEncoding::Utf8,
    TextEncoding::Utf16Le,
    TextEncoding::Utf16Be,
    TextEncoding::Utf32Le,
    TextEncoding::Utf32Be,
    TextEncoding::Windows1252,
];

fn transcode_chunked(
    encoding: TextEncoding,
    strip_bom: bool,
    policy: TranscodePolicy,
    input: &[u8],
    chunk_size: usize,
) -> Result<Vec<u8>, stury::io::stream::TranscodeError> {
    let mut tx = ChunkTranscoder::new(encoding)
        .with_strip_bom(strip_bom)
        .with_policy(policy);
    let mut out = Vec::with_capacity(input.len());
    for chunk in input.chunks(chunk_size.max(1)) {
        tx.push_chunk(chunk, &mut out)?;
    }
    tx.finish(&mut out)?;
    Ok(out)
}

fn read_via_transcoding_reader(
    encoding: TextEncoding,
    strip_bom: bool,
    policy: TranscodePolicy,
    input: &[u8],
    in_chunk: usize,
    out_chunk: usize,
) -> Result<Vec<u8>, IoError> {
    let tx = ChunkTranscoder::new(encoding)
        .with_strip_bom(strip_bom)
        .with_policy(policy);
    let src = ChunkedReader::new(input, in_chunk);
    let mut reader = TranscodingReader::with_chunk_size(src, tx, in_chunk);
    let mut out = Vec::with_capacity(input.len());
    let mut tmp = vec![0u8; out_chunk.max(1)];
    loop {
        let n = reader.read(&mut tmp)?;
        if n == 0 {
            break;
        }
        out.extend_from_slice(&tmp[..n]);
    }
    let _ = reader.detected_encoding();
    Ok(out)
}

fn fuzz_transcoders(payload: &[u8], b0: u8, b1: u8) {
    let encoding = ALL_ENCODINGS[usize::from(b0) % ALL_ENCODINGS.len()];
    let strip_bom = (b0 & 8) != 0;
    let policy = if (b0 & 16) == 0 {
        TranscodePolicy::Strict
    } else {
        TranscodePolicy::Lossy
    };
    let chunk_size = usize::from(b1 % 17) + 1;
    let out_chunk = usize::from((b1 >> 4) % 17) + 1;

    let whole = transcode_chunked(encoding, strip_bom, policy, payload, payload.len().max(1));
    let chunked = transcode_chunked(encoding, strip_bom, policy, payload, chunk_size);
    assert_eq!(
        whole, chunked,
        "ChunkTranscoder diverged for enc={encoding:?} strip={strip_bom} policy={policy:?} chunk={chunk_size}"
    );
    if let Ok(ref bytes) = whole {
        assert!(
            core::str::from_utf8(bytes).is_ok(),
            "ChunkTranscoder produced invalid UTF-8"
        );
    }

    // Also verify 1-byte chunks on shorter slices to split every BOM / multi-byte / surrogate boundary.
    if payload.len() <= 256 && chunk_size != 1 {
        let one = transcode_chunked(encoding, strip_bom, policy, payload, 1);
        assert_eq!(whole, one, "ChunkTranscoder diverged at chunk_size=1");
    }

    let reader_res =
        read_via_transcoding_reader(encoding, strip_bom, policy, payload, chunk_size, out_chunk);
    match (&whole, &reader_res) {
        (Ok(expected), Ok(actual)) => {
            assert_eq!(
                expected, actual,
                "TranscodingReader diverged from whole-buffer ChunkTranscoder"
            );
        }
        (Err(_), Err(IoError::Corrupt)) => {}
        (w, r) => {
            panic!("TranscodingReader result mismatch: whole={w:?}, reader={r:?}");
        }
    }
}

fuzz_target!(|data: &[u8]| {
    if data.len() < 4 || data.len() > MAX_FUZZ_INPUT {
        return;
    }

    let b0 = data[0];
    let b1 = data[1];
    let b2 = data[2];
    let payload = &data[3..];

    // 1. ChunkTranscoder + TranscodingReader across all encodings and chunk sizes 1..=17.
    fuzz_transcoders(payload, b0, b1);

    let mut base_opts = WriteOptions::default();
    base_opts.indent = (b2 & 7).min(4);
    base_opts.compact = (b2 & 8) != 0;
    base_opts.sort_keys = (b2 & 16) != 0;
    base_opts.ascii = (b2 & 32) != 0;

    let mut u = Unstructured::new(payload);
    let mut scalar_budget = 48usize;
    let scalar = build_scalar(&mut u, 0, &mut scalar_budget, false);
    let (col_names, schema, batch) = build_fuzz_batch(
        &mut u,
        &FuzzBatchConfig {
            max_rows: 24,
            dict_words: &[b"alpha", b"beta", b"gamma"],
            extended: false,
            batch_seq: 0,
        },
    );
    let expected_rows = batch.len();

    // 2. YamlWriter + YamlBatchWriter.
    let yaml_opts = YamlWriteOptions {
        base: base_opts.clone(),
        quoting: if (b2 & 64) == 0 {
            QuotingPolicy::Yaml11Safe
        } else {
            QuotingPolicy::Yaml12Strict
        },
        explicit_doc_start: (b2 & 128) != 0,
        facts_policy: if (b0 & 32) == 0 {
            FactsPolicy::Drop
        } else {
            FactsPolicy::Refuse
        },
        ..YamlWriteOptions::default()
    };
    if let Ok(mut yw) = YamlWriter::with_options(yaml_opts.clone()) {
        let mut out = Vec::new();
        if yw.write_scalar(&scalar, &mut out).is_ok()
            && yw.finish(&mut out).is_ok()
            && let Ok(src) = SourceBuf::from_utf8(out)
        {
            let _ = parse_yaml_cst(src);
        }
    }
    if let Ok(tape) = json::build(payload)
        && let Ok(mut yw) = YamlWriter::with_options(yaml_opts.clone())
    {
        let mut out = Vec::new();
        let _ = yw.write_tree(&tape, None, &mut out);
        let _ = yw.finish(&mut out);
    } else if let Ok(src) = SourceBuf::from_utf8(payload.to_vec())
        && let Ok(tree) = parse_yaml_cst(src)
        && let Ok((tape, facts, _)) = project_yaml_tape(&tree)
        && let Ok(mut yw) = YamlWriter::with_options(yaml_opts.clone())
    {
        let mut out = Vec::new();
        let _ = yw.write_tree(&tape, facts.as_ref(), &mut out);
        let _ = yw.finish(&mut out);
    }
    if let Ok(mut ybw) = YamlBatchWriter::with_options(yaml_opts) {
        let mut out = Vec::new();
        if ybw.begin(&col_names, &schema, &mut out).is_ok()
            && ybw.write_batch(&batch, &mut out).is_ok()
        {
            let _ = ybw.finish(&mut out);
        }
    }

    // 3. XmlWriter + XmlBatchWriter.
    let mut xml_base = base_opts;
    xml_base.tab = (b0 & 64) != 0;
    let xml_opts = XmlWriteOptions {
        base: xml_base,
        xml_declaration: (b0 & 128) != 0,
        root_tag: String::from("root"),
        row_tag: String::from("row"),
        wrap_multi_root: false,
    };
    if let Ok(mut xw) = XmlWriter::with_options(xml_opts.clone()) {
        let mut out = Vec::new();
        if xw.write_scalar(&scalar, &mut out).is_ok()
            && xw.finish(&mut out).is_ok()
            && let Ok(src) = SourceBuf::from_utf8(out)
        {
            let _ = parse_xml_cst(src);
        }
    }
    if let Ok(src) = SourceBuf::from_utf8(payload.to_vec())
        && let Ok(tree) = parse_xml_cst(src)
        && let Ok((tape, facts, _)) = project_xml_tape(&tree)
        && let Ok(mut xw) = XmlWriter::with_options(xml_opts.clone())
    {
        let mut out = Vec::new();
        let _ = xw.write_tree(&tape, facts.as_ref(), &mut out);
        let _ = xw.finish(&mut out);
    }
    if let Ok(mut xbw) = XmlBatchWriter::with_options(xml_opts) {
        let mut out = Vec::new();
        if xbw.begin(&col_names, &schema, &mut out).is_ok()
            && xbw.write_batch(&batch, &mut out).is_ok()
        {
            let _ = xbw.finish(&mut out);
        }
    }

    // 4. ParquetBatchWriter + ParquetReader read-back verification.
    let compression = match b1 % 4 {
        0 => CompressionCodec::Uncompressed,
        1 => CompressionCodec::Snappy,
        2 => CompressionCodec::Gzip,
        _ => CompressionCodec::Zstd,
    };
    let pq_opts = ParquetWriteOptions {
        row_group_rows: usize::from((b1 >> 2) % 12) + 1,
        page_rows: usize::from((b2 >> 1) % 8) + 1,
        compression,
        dictionary_encoding: (b1 & 64) != 0,
        write_page_index: (b1 & 128) != 0,
        max_row_group_bytes: 256 * 1024,
        float32_columns: if (b2 & 1) != 0 { vec![3] } else { Vec::new() },
        ..ParquetWriteOptions::default()
    };
    if let Ok(mut pw) = ParquetBatchWriter::with_options(pq_opts) {
        let mut pq_bytes = Vec::new();
        if pw.begin(&col_names, &schema, &mut pq_bytes).is_ok()
            && pw.write_batch(&batch, &mut pq_bytes).is_ok()
            && pw.finish(&mut pq_bytes).is_ok()
        {
            let reader = Arc::new(OwnedReadAt::from_vec(pq_bytes));
            let read_back =
                read_parquet_batches(reader, None, Vec::new(), &InlineExecutor, &NeverCancel)
                    .expect("ParquetReader must read back valid ParquetBatchWriter output");
            let read_rows: usize = read_back.iter().map(VectorBatch::len).sum();
            assert_eq!(
                read_rows, expected_rows,
                "ParquetBatchWriter -> ParquetReader row count mismatch"
            );
        }
    }
});
