#![no_main]

use libfuzzer_sys::fuzz_target;
use stury::formats::protobuf::{
    ProtobufOptions, encode_wire_schemaless_with_options, encode_wire_typed_with_options,
    extract_proto_imports, parse_proto, parse_textproto_cst_with_options,
    parse_textproto_with_options, parse_wire_typed_with_options, parse_wire_with_options,
    project_textproto_tape_with_options, validate_textproto, validate_wire_with_options,
};
use stury::model::cst::SourceBuf;

const MAX_FUZZ_INPUT: usize = 32_768;

fuzz_target!(|data: &[u8]| {
    if data.is_empty() || data.len() > MAX_FUZZ_INPUT {
        return;
    }
    let opts = ProtobufOptions {
        max_depth: 32,
        max_nodes: 8_192,
        max_bytes: 256 * 1024,
        preserve_unknown_fields: (data[0] & 1) != 0,
        emit_defaults: (data[0] & 2) != 0,
    };
    let payload = &data[1..];

    match data[0] & 0x0C {
        0x00 => {
            // Schemaless binary wire validation, parse, and re-encode.
            let _ = validate_wire_with_options(payload, opts);
            if let Ok(tape) = parse_wire_with_options(payload, opts) {
                let _ = encode_wire_schemaless_with_options(&tape, opts);
            }
        }
        0x04 => {
            // `.proto` schema parsing + optional typed wire decoding if a NUL splits schema/wire.
            if let Some(nul) = payload.iter().position(|&b| b == 0) {
                if let Ok(schema_src) = core::str::from_utf8(&payload[..nul]) {
                    let _ = extract_proto_imports(schema_src, 64);
                    if let Ok(schema) = parse_proto(schema_src)
                        && let Some(msg) = schema.messages.first()
                    {
                        let wire = &payload[nul + 1..];
                        if let Ok(tape) =
                            parse_wire_typed_with_options(wire, &schema, &msg.full_name, opts)
                        {
                            let _ = encode_wire_typed_with_options(
                                &tape,
                                &schema,
                                &msg.full_name,
                                opts,
                            );
                        }
                    }
                }
            } else if let Ok(schema_src) = core::str::from_utf8(payload) {
                let _ = extract_proto_imports(schema_src, 64);
                let _ = parse_proto(schema_src);
            }
        }
        _ => {
            // `.textproto` validation, tape parse, and lossless CST roundtrip.
            let _ = validate_textproto(payload);
            let _ = parse_textproto_with_options(payload, opts);
            if let Ok(src) = SourceBuf::from_utf8(payload.to_vec())
                && let Ok(cst) = parse_textproto_cst_with_options(src, opts)
            {
                let rendered = cst.render();
                assert_eq!(
                    rendered, payload,
                    "textproto CST render must reproduce original bytes verbatim"
                );
                let _ = project_textproto_tape_with_options(&cst, opts);
            }
        }
    }
});
