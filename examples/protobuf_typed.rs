//! Typed Protocol Buffers `.proto` load, binary wire encode/decode, and lossless Textproto edit.
//!
//! Run with: `cargo run --example protobuf_typed`

use stury::formats::protobuf::{
    ProtobufOptions, encode_wire_typed, parse_proto, parse_textproto, parse_wire_typed,
};
use stury::{EditOptions, EditStep, EditTarget, FormatId, ValueSpec, edit};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let proto_src = r#"
        syntax = "proto3";
        package demo;
        message ServiceConfig {
            string name = 1;
            int32 port = 2;
            bool tls = 3;
        }
    "#;
    let schema = parse_proto(proto_src, None)?;

    let textproto = b"# primary API config\nname: \"api\"\nport: 8080 # HTTP\ntls: false\n";

    // 1. Parse Textproto, encode to typed protobuf wire bytes, and decode back.
    let opts = ProtobufOptions::default();
    let tp_tape = parse_textproto(textproto, opts)?;
    let wire = encode_wire_typed(&tp_tape, &schema, "demo.ServiceConfig", opts)?;
    let decoded = parse_wire_typed(&wire, &schema, "demo.ServiceConfig", opts)?;
    println!("wire bytes ({} B): {wire:02x?}", wire.len());
    println!(
        "decoded tape: {} nodes, root children = {:?}",
        decoded.nodes().len(),
        decoded.container_len(0)
    );

    // 2. Losslessly edit Textproto via CST, preserving comments and formatting.
    let mut sess = edit(textproto, FormatId::Textproto)?;
    sess.set(
        EditTarget::Path(&[EditStep::Key("port")]),
        ValueSpec::Int(9090),
    )?;
    sess.set(
        EditTarget::Path(&[EditStep::Key("tls")]),
        ValueSpec::Bool(true),
    )?;
    let committed = sess.commit(EditOptions::default())?;
    println!(
        "edited textproto:\n{}",
        String::from_utf8_lossy(&committed.bytes)
    );

    Ok(())
}
