#![no_main]

use libfuzzer_sys::fuzz_target;
use stury::formats::logfmt::{
    LogfmtMode, LogfmtOptions, LogfmtWriter, inspect_logfmt, parse_clf_line, parse_logfmt_tape,
    read_logfmt_table_batches, read_logfmt_table_batches_parallel, sniff_logfmt_schema,
    stream_logfmt_zero_dom, validate_logfmt_with_options,
};
use stury::host::{InlineExecutor, NeverCancel};
use stury::model::ValidateSink;
use stury::model::format::Duplicates;
use stury::model::write::{FormatWriter, WriteOptions};

const MAX_FUZZ_INPUT: usize = 32_768;

fuzz_target!(|data: &[u8]| {
    if data.is_empty() || data.len() > MAX_FUZZ_INPUT {
        return;
    }
    let flags = data[0];
    let bytes = &data[1..];

    let mode = match flags & 3 {
        0 => LogfmtMode::Auto,
        1 => LogfmtMode::Logfmt,
        _ => LogfmtMode::Clf,
    };
    let duplicates = match (flags >> 2) & 3 {
        0 => Duplicates::Last,
        1 => Duplicates::First,
        _ => Duplicates::Refuse,
    };
    let opts = LogfmtOptions {
        mode,
        duplicates,
        allow_comments: (flags & 0x10) != 0,
        typed_scalars: (flags & 0x20) != 0,
        max_depth: 32,
        max_nodes: 8_192,
    };

    // 1. Validate vs zero-DOM ValidateSink parity.
    let v_ok = validate_logfmt_with_options(bytes, opts).is_ok();
    let mut sink = ValidateSink;
    let s_ok = stream_logfmt_zero_dom(bytes, opts, &mut sink).is_ok();
    assert_eq!(v_ok, s_ok, "validate_logfmt vs ValidateSink disagreement");

    // 2. CLF single-line parser + inspect.
    if let Some(nl) = bytes.iter().position(|&b| b == b'\n') {
        let _ = parse_clf_line(&bytes[..nl]);
    } else {
        let _ = parse_clf_line(bytes);
    }
    let _ = inspect_logfmt(bytes, opts);

    // 3. TreeTape parse -> LogfmtWriter roundtrip.
    if let Ok(tape) = parse_logfmt_tape(bytes, opts)
        && let Ok(mut w) = LogfmtWriter::new(WriteOptions::default())
    {
        let mut out = Vec::new();
        let _ = w.write_tree(&tape, None, &mut out);
        let _ = w.finish(&mut out);
    }

    // 4. Schema sniff + serial & parallel columnar readers.
    let _ = sniff_logfmt_schema(bytes, opts);
    let _ = read_logfmt_table_batches(bytes, opts, &NeverCancel);
    let _ = read_logfmt_table_batches_parallel(bytes, opts, &InlineExecutor, &NeverCancel);
});
