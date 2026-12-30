#![no_main]

use std::io::Read;
use std::sync::Arc;

use arbitrary::Unstructured;
use libfuzzer_sys::fuzz_target;
use stury::formats::arrow::{
    ArrowBatchWriter, ArrowCompression, ArrowFileSource, ArrowFormat, ArrowReadOptions,
    ArrowWorkerState, ArrowWriteOptions, read_arrow_file, read_arrow_stream,
};
use stury::formats::cbor::{
    self, CborDocument, CborOptions, CborWriteOptions, CborWriter, parse as parse_cbor,
    parse_stream as parse_cbor_stream, validate as validate_cbor,
};
use stury::formats::detect::{DEFAULT_PEEK_BYTES, PeekReader, sniff_bytes, sniff_bytes_with_eof};
use stury::formats::msgpack::{
    self, MsgPackOptions, MsgPackWriteOptions, MsgPackWriter, parse as parse_msgpack,
    parse_stream as parse_msgpack_stream, validate as validate_msgpack,
};
use stury::host::{InlineExecutor, NeverCancel, OwnedReadAt};
use stury::model::columnar::{LogicalType, MorselSource, ScalarValue, VectorBatch};
use stury::model::write::{FormatBatchWriter, FormatWriter, WriteOptions};
use stury_fuzz::{ChunkedReader, FuzzBatchConfig, build_fuzz_batch, build_scalar};

const MAX_FUZZ_INPUT: usize = 32_768;
const MAX_DECODE_BYTES: usize = 128 * 1024;
const MAX_ARROW_BUFFER_BYTES: usize = 256 * 1024;

fn encode_cbor_doc(doc: &CborDocument<'_>, opts: CborWriteOptions) -> Option<Vec<u8>> {
    let mut w = CborWriter::new(opts);
    let mut out = Vec::new();
    (w.write_tree(&doc.tape, Some(&doc.facts), &mut out).is_ok() && w.finish(&mut out).is_ok())
        .then_some(out)
}

fn fuzz_cbor(payload: &[u8], flags: u8, scalar: &ScalarValue) {
    let opts = CborOptions {
        max_depth: 48,
        max_tag_chain: 8,
        max_empty_chunks: 32,
        max_bytes: MAX_DECODE_BYTES,
        max_nodes: 0,
        strict_utf8: (flags & 1) == 0,
        validate_tags: (flags & 2) == 0,
    };

    let val_default = validate_cbor(payload);
    let parsed_default = parse_cbor(payload);
    assert_eq!(
        val_default.is_ok(),
        parsed_default.is_ok(),
        "cbor::validate and cbor::parse disagreed"
    );

    let val_opts = cbor::validate_with_options(payload, opts);
    let parsed_opts = cbor::parse_with_options(payload, opts);
    assert_eq!(
        val_opts.is_ok(),
        parsed_opts.is_ok(),
        "cbor::validate_with_options and cbor::parse_with_options disagreed"
    );

    let stream_default = parse_cbor_stream(payload);
    let _ = cbor::parse_stream_with_options(payload, opts);

    if let Ok(doc) = parsed_default {
        let stream_docs =
            stream_default.expect("cbor::parse_stream must accept valid single CBOR doc");
        assert_eq!(
            stream_docs.len(),
            1,
            "single valid CBOR doc must yield 1 document in parse_stream"
        );

        // Non-deterministic CborWriter round-trip.
        let nd_opts = CborWriteOptions {
            deterministic: false,
            legacy_length_first_keys: false,
            max_depth: 64,
        };
        if let Some(nd_out) = encode_cbor_doc(&doc, nd_opts) {
            parse_cbor(&nd_out).expect("non-deterministic CborWriter output must re-parse");
        }

        // Deterministic CborWriter round-trip + idempotency check.
        let det_opts = CborWriteOptions {
            deterministic: true,
            legacy_length_first_keys: (flags & 4) != 0,
            max_depth: 64,
        };
        if let Some(det1) = encode_cbor_doc(&doc, det_opts) {
            let doc2 =
                parse_cbor(&det1).expect("deterministic CborWriter output must parse cleanly");
            if let Some(det2) = encode_cbor_doc(&doc2, det_opts) {
                assert_eq!(
                    det1, det2,
                    "deterministic CborWriter must be idempotent across parse -> write"
                );
            }
        }
    }

    // Structured ScalarValue round-trip through CborWriter (non-det & deterministic).
    let mut cbor_wo = WriteOptions::default();
    cbor_wo.sort_keys = (flags & 8) != 0;
    if let Ok(mut w) = CborWriter::from_write_options(cbor_wo) {
        let mut out = Vec::new();
        if w.write_scalar(scalar, &mut out).is_ok() && w.finish(&mut out).is_ok() {
            parse_cbor(&out).expect("CborWriter::write_scalar output must parse");
        }
    }

    let det_opts = CborWriteOptions {
        deterministic: true,
        legacy_length_first_keys: (flags & 16) != 0,
        max_depth: 64,
    };
    let mut det_w1 = CborWriter::new(det_opts);
    let mut det1 = Vec::new();
    if det_w1.write_scalar(scalar, &mut det1).is_ok() && det_w1.finish(&mut det1).is_ok() {
        let reparsed1 = parse_cbor(&det1)
            .expect("deterministic CborWriter::write_scalar output must parse cleanly");
        if let Some(det2) = encode_cbor_doc(&reparsed1, det_opts) {
            let reparsed2 = parse_cbor(&det2)
                .expect("second deterministic CBOR scalar re-encode must parse cleanly");
            if let Some(det3) = encode_cbor_doc(&reparsed2, det_opts) {
                assert_eq!(
                    det2, det3,
                    "deterministic CBOR tree re-encode after scalar round-trip must be idempotent"
                );
            }
        }
    }
}

fn fuzz_msgpack(payload: &[u8], flags: u8, scalar: &ScalarValue) {
    let opts = MsgPackOptions {
        max_depth: 48,
        max_bytes: MAX_DECODE_BYTES,
        max_nodes: 0,
        strict_utf8: (flags & 1) == 0,
        validate_timestamps: (flags & 2) == 0,
    };

    let val_default = validate_msgpack(payload);
    let parsed_default = parse_msgpack(payload);
    assert_eq!(
        val_default.is_ok(),
        parsed_default.is_ok(),
        "msgpack::validate and msgpack::parse disagreed"
    );

    let val_opts = msgpack::validate_with_options(payload, opts);
    let parsed_opts = msgpack::parse_with_options(payload, opts);
    assert_eq!(
        val_opts.is_ok(),
        parsed_opts.is_ok(),
        "msgpack::validate_with_options and msgpack::parse_with_options disagreed"
    );

    let stream_default = parse_msgpack_stream(payload);
    let _ = msgpack::parse_stream_with_options(payload, opts);

    if let Ok(doc) = parsed_default {
        let stream_docs =
            stream_default.expect("msgpack::parse_stream must accept valid single MsgPack doc");
        assert_eq!(
            stream_docs.len(),
            1,
            "single valid MsgPack doc must yield 1 document in parse_stream"
        );

        let wopts = MsgPackWriteOptions {
            sort_keys: (flags & 4) != 0,
            compact_floats: (flags & 8) != 0,
            max_depth: 64,
        };
        let mut writer = MsgPackWriter::new(wopts);
        let mut out = Vec::new();
        if writer
            .write_tree(&doc.tape, Some(&doc.facts), &mut out)
            .is_ok()
            && writer.finish(&mut out).is_ok()
        {
            parse_msgpack(&out).expect("MsgPackWriter::write_tree output must re-parse");
        }
    }

    // Structured ScalarValue round-trip through MsgPackWriter.
    let wopts = MsgPackWriteOptions {
        sort_keys: (flags & 16) != 0,
        compact_floats: (flags & 32) != 0,
        max_depth: 64,
    };
    let mut writer = MsgPackWriter::new(wopts);
    let mut out = Vec::new();
    if writer.write_scalar(scalar, &mut out).is_ok() && writer.finish(&mut out).is_ok() {
        parse_msgpack(&out).expect("MsgPackWriter::write_scalar output must parse");
    }

    let mut mp_wo = WriteOptions::default();
    mp_wo.sort_keys = (flags & 64) != 0;
    if let Ok(mut w) = MsgPackWriter::from_write_options(mp_wo) {
        let mut out2 = Vec::new();
        if w.write_scalar(scalar, &mut out2).is_ok() && w.finish(&mut out2).is_ok() {
            parse_msgpack(&out2).expect("MsgPackWriter::from_write_options output must parse");
        }
    }
}

fn drain_file_source(
    src: &ArrowFileSource,
    max_morsels: usize,
) -> Result<usize, stury::formats::arrow::ArrowError> {
    let _ = src.arrow_schema();
    let _ = src.projected_schema();
    let _ = src.num_batches();
    let mut state = ArrowWorkerState::default();
    let mut total_rows = 0usize;
    let mut count = 0usize;
    while count < max_morsels {
        let Some(mut morsel) = src.claim_morsel() else {
            break;
        };
        let mut out = VectorBatch::new_with_schema(src.projected_schema(), 0);
        while src.read_morsel(&mut morsel, &mut state, &mut out)? {
            total_rows += out.len();
        }
        count += 1;
    }
    Ok(total_rows)
}

fn write_arrow_batches(
    opts: ArrowWriteOptions,
    names: &[&str],
    schema: &[LogicalType],
    batch1: &VectorBatch<'_>,
    batch2: Option<&VectorBatch<'_>>,
) -> Option<Vec<u8>> {
    let mut w = ArrowBatchWriter::new(opts);
    let mut out = Vec::new();
    (w.begin(names, schema, &mut out).is_ok()
        && w.write_batch(batch1, &mut out).is_ok()
        && batch2.is_none_or(|b2| w.write_batch(b2, &mut out).is_ok())
        && w.finish(&mut out).is_ok())
    .then_some(out)
}

fn fuzz_arrow(payload: &[u8], b0: u8, b1: u8, b2: u8, u: &mut Unstructured<'_>) {
    let read_opts = ArrowReadOptions {
        projection: None,
        max_buffer_bytes: MAX_ARROW_BUFFER_BYTES,
        budget: None,
    };
    let proj_opts = ArrowReadOptions {
        projection: Some(vec![0]),
        max_buffer_bytes: MAX_ARROW_BUFFER_BYTES,
        budget: None,
    };
    let chunk_size = usize::from(b1 & 0x1F) + 1;

    // 1. Raw arbitrary bytes against Arrow IPC File, ArrowFileSource, and Stream readers.
    let shared_raw: Arc<[u8]> = Arc::from(payload);
    let _ = read_arrow_file(
        Arc::new(OwnedReadAt::new(Arc::clone(&shared_raw))),
        read_opts.clone(),
        &InlineExecutor,
        &NeverCancel,
    );
    if let Ok(src) = ArrowFileSource::from_shared(Arc::clone(&shared_raw), read_opts.clone()) {
        let _ = drain_file_source(&src, 16);
    }
    if let Ok(src) = ArrowFileSource::from_shared(shared_raw, proj_opts) {
        let _ = drain_file_source(&src, 16);
    }
    let _ = read_arrow_stream(ChunkedReader::new(payload, chunk_size), read_opts.clone());

    // 2. Structured ArrowBatchWriter round-trip (File + Stream, None/Lz4Frame/Zstd, dict/delta).
    let dict1: &[&[u8]] = &[b"alpha", b"beta", b"gamma_long_outline_dict_entry"];
    let dict2_grow: &[&[u8]] = &[
        b"alpha",
        b"beta",
        b"gamma_long_outline_dict_entry",
        b"delta",
        b"epsilon_outline_entry",
    ];
    let dict2_replace: &[&[u8]] = &[b"omega", b"sigma"];

    let (names, schema, batch1) = build_fuzz_batch(
        u,
        &FuzzBatchConfig {
            max_rows: 16,
            dict_words: dict1,
            extended: true,
            batch_seq: 0,
        },
    );
    let batch2 = ((b0 & 1) != 0).then(|| {
        let d2 = if (b0 & 2) != 0 {
            dict2_grow
        } else {
            dict2_replace
        };
        build_fuzz_batch(
            u,
            &FuzzBatchConfig {
                max_rows: 16,
                dict_words: d2,
                extended: true,
                batch_seq: 1,
            },
        )
        .2
    });

    let expected_rows = batch1.len() + batch2.as_ref().map_or(0, VectorBatch::len);
    let compression = match b0 % 3 {
        0 => ArrowCompression::None,
        1 => ArrowCompression::Lz4Frame,
        _ => ArrowCompression::Zstd,
    };
    let alignment = if (b0 & 4) != 0 { 64 } else { 8 };
    let use_string_view = (b0 & 8) != 0;

    // 2a. Arrow IPC File round-trip.
    let file_opts = ArrowWriteOptions {
        format: ArrowFormat::File,
        compression,
        alignment,
        use_string_view,
        ..ArrowWriteOptions::default()
    };
    if let Some(mut file_bytes) =
        write_arrow_batches(file_opts, &names, &schema, &batch1, batch2.as_ref())
    {
        let shared: Arc<[u8]> = Arc::from(file_bytes.as_slice());
        let (rd_schema, batches) = read_arrow_file(
            Arc::new(OwnedReadAt::new(Arc::clone(&shared))),
            read_opts.clone(),
            &InlineExecutor,
            &NeverCancel,
        )
        .expect("read_arrow_file must read back valid ArrowBatchWriter File output");
        assert_eq!(rd_schema.fields.len(), schema.len());
        let got_rows: usize = batches.iter().map(VectorBatch::len).sum();
        assert_eq!(
            got_rows, expected_rows,
            "Arrow File round-trip row count mismatch"
        );

        // Zero-copy ArrowFileSource with projection.
        let proj = vec![0usize, 5, 10, 12];
        let src = ArrowFileSource::from_shared(
            shared,
            ArrowReadOptions {
                projection: Some(proj.clone()),
                max_buffer_bytes: MAX_ARROW_BUFFER_BYTES,
                budget: None,
            },
        )
        .expect("ArrowFileSource::from_shared must open valid Arrow File");
        assert_eq!(src.projected_schema().len(), proj.len());
        let src_rows =
            drain_file_source(&src, 16).expect("ArrowFileSource morsel drain must succeed");
        assert_eq!(
            src_rows, expected_rows,
            "ArrowFileSource projected row count mismatch"
        );

        // Near-valid mutation stress: flip one byte in the serialized Arrow File.
        if !file_bytes.is_empty() {
            let idx = (usize::from(b2) * 31 + usize::from(b1)) % file_bytes.len();
            file_bytes[idx] ^= b2.max(1);
            let mut_shared: Arc<[u8]> = Arc::from(file_bytes.as_slice());
            let _ = read_arrow_file(
                Arc::new(OwnedReadAt::new(Arc::clone(&mut_shared))),
                read_opts.clone(),
                &InlineExecutor,
                &NeverCancel,
            );
            if let Ok(msrc) = ArrowFileSource::from_shared(mut_shared, read_opts.clone()) {
                let _ = drain_file_source(&msrc, 16);
            }
        }
    }

    // 2b. Arrow IPC Stream round-trip.
    let stream_opts = ArrowWriteOptions {
        format: ArrowFormat::Stream,
        compression,
        alignment,
        use_string_view,
        ..ArrowWriteOptions::default()
    };
    if let Some(mut stream_bytes) =
        write_arrow_batches(stream_opts, &names, &schema, &batch1, batch2.as_ref())
    {
        let (rd_schema, batches) = read_arrow_stream(
            ChunkedReader::new(&stream_bytes, chunk_size),
            read_opts.clone(),
        )
        .expect("read_arrow_stream must read back valid ArrowBatchWriter Stream output");
        assert_eq!(rd_schema.fields.len(), schema.len());
        let got_rows: usize = batches.iter().map(VectorBatch::len).sum();
        assert_eq!(
            got_rows, expected_rows,
            "Arrow Stream round-trip row count mismatch"
        );

        // Near-valid mutation stress on Arrow Stream.
        if !stream_bytes.is_empty() {
            let idx = (usize::from(b1) * 17 + usize::from(b2)) % stream_bytes.len();
            stream_bytes[idx] ^= b1.max(1);
            let _ = read_arrow_stream(ChunkedReader::new(&stream_bytes, chunk_size), read_opts);
        }
    }
}

fn fuzz_detect(payload: &[u8], b0: u8, b1: u8, b2: u8) {
    let full = sniff_bytes(payload);
    let full_eof = sniff_bytes_with_eof(payload, true);
    assert_eq!(
        full, full_eof,
        "sniff_bytes must match sniff_bytes_with_eof(_, true)"
    );
    let _ = sniff_bytes_with_eof(payload, false);

    // Exercise PeekReader with arbitrary limit, input chunking, peek targets, and output chunking.
    let max_peek = match b0 & 7 {
        0 => 0,
        1 => 64,
        2 => DEFAULT_PEEK_BYTES,
        3 => 100_000,
        _ => usize::from(b0) * 16 + usize::from(b1 & 0x0F),
    };
    let in_chunk = usize::from(b1 >> 4) + 1;
    let out_chunk = usize::from(b2 & 0x0F) + 1;
    let peek_a = usize::from(b2 >> 4) * 8 + 1;
    let peek_b = usize::from(b0) * 4 + usize::from(b1 & 3);

    let mut pr = PeekReader::with_limit(ChunkedReader::new(payload, in_chunk), max_peek);

    let p1 = pr.peek(peek_a).expect("in-memory PeekReader::peek failed");
    assert_eq!(
        p1,
        &payload[..p1.len()],
        "PeekReader initial peek must match payload prefix"
    );

    let p2 = pr.peek(peek_b).expect("second PeekReader::peek failed");
    assert_eq!(
        p2,
        &payload[..p2.len()],
        "PeekReader second peek must match payload prefix"
    );

    let _ = pr.sniff().expect("PeekReader::sniff failed");

    let mut replayed = Vec::with_capacity(payload.len());
    let mut tmp = vec![0u8; out_chunk];

    // Partial read followed by another peek to exercise internal buffer draining (`self.cur > 0`).
    let first_n = pr.read(&mut tmp).expect("PeekReader::read failed");
    replayed.extend_from_slice(&tmp[..first_n]);

    let p3 = pr
        .peek(peek_a)
        .expect("PeekReader::peek after partial read failed");
    assert_eq!(
        p3,
        &payload[replayed.len()..replayed.len() + p3.len()],
        "PeekReader peek after partial read must match remaining prefix"
    );

    loop {
        let n = pr.read(&mut tmp).expect("PeekReader::read drain failed");
        if n == 0 {
            break;
        }
        replayed.extend_from_slice(&tmp[..n]);
    }
    assert_eq!(
        replayed, payload,
        "PeekReader must replay exact bytes verbatim"
    );

    // Also test default PeekReader::new + sniff parity when strictly under DEFAULT_PEEK_BYTES.
    let mut pr_def = PeekReader::new(ChunkedReader::new(payload, in_chunk));
    let def_sniff = pr_def.sniff().expect("default PeekReader::sniff failed");
    if payload.len() < DEFAULT_PEEK_BYTES {
        assert_eq!(
            def_sniff, full,
            "PeekReader::sniff must match sniff_bytes when full input fits inside peek limit"
        );
    }
    let mut replayed_def = Vec::with_capacity(payload.len());
    pr_def
        .read_to_end(&mut replayed_def)
        .expect("default PeekReader::read_to_end failed");
    assert_eq!(
        replayed_def, payload,
        "default PeekReader must replay exact bytes verbatim"
    );
}

fuzz_target!(|data: &[u8]| {
    if data.len() < 4 || data.len() > MAX_FUZZ_INPUT {
        return;
    }

    let b0 = data[0];
    let b1 = data[1];
    let b2 = data[2];
    let payload = &data[3..];

    let mut u = Unstructured::new(payload);
    let mut scalar_budget = 40usize;
    let scalar = build_scalar(&mut u, 0, &mut scalar_budget, true);

    fuzz_cbor(payload, b0, &scalar);
    fuzz_msgpack(payload, b1, &scalar);
    fuzz_arrow(payload, b0, b1, b2, &mut u);
    fuzz_detect(payload, b0, b1, b2);
});
