//! Verifies the public stability contract documented in `STABILITY.md`:
//! `'static + Send + Sync` handle bounds and smoke calls across crate-root facade entry points.

use stury::model::cst::CstTree;
use stury::ops::store::{DbEngine, OptimisticTx, ReadTx, WriteTx};
use stury::{
    EditSession, Error, ErrorKind, FormatId, MergeResult, QueryEngine, ReadOptions, SchemaDoc,
    WriteOptions, convert, diff, edit, format, merge, patch, sniff, validate,
};

fn assert_handle_bounds<T: 'static + Send + Sync>() {}

#[test]
fn public_handles_are_static_send_sync() {
    assert_handle_bounds::<QueryEngine>();
    assert_handle_bounds::<EditSession>();
    assert_handle_bounds::<CstTree>();
    assert_handle_bounds::<SchemaDoc>();
    assert_handle_bounds::<DbEngine>();
    assert_handle_bounds::<ReadTx>();
    assert_handle_bounds::<WriteTx>();
    assert_handle_bounds::<OptimisticTx>();
    assert_handle_bounds::<Error>();
    assert_handle_bounds::<ErrorKind>();
    assert_handle_bounds::<FormatId>();
    assert_handle_bounds::<ReadOptions>();
    assert_handle_bounds::<WriteOptions>();
}

#[test]
fn crate_root_facade_contract_smoke() {
    let input = br#"{"a":1,"b":2}"#;
    assert_eq!(sniff(input).format, Some(FormatId::Json));
    validate(input, FormatId::Json).expect("validate");

    let formatted = format(
        input,
        FormatId::Json,
        &WriteOptions {
            compact: true,
            sort_keys: true,
            ..Default::default()
        },
    )
    .expect("format");
    assert_eq!(formatted, b"{\"a\":1,\"b\":2}\n");

    let converted = convert(
        input,
        FormatId::Json,
        FormatId::Json,
        &WriteOptions::default(),
    )
    .expect("convert");
    assert!(converted.contains(&b'1'));

    let mut sess = edit(input, FormatId::Json).expect("edit");
    sess.set(
        stury::EditTarget::Path(&[stury::EditStep::Key("a")]),
        stury::ValueSpec::Int(10),
    )
    .expect("set");
    let edited = sess.commit(stury::EditOptions::default()).expect("commit");
    assert!(String::from_utf8(edited.bytes).unwrap().contains("10"));

    let d = diff(
        input,
        br#"{"a":1,"b":3}"#,
        FormatId::Json,
        &stury::DiffOptions::default(),
    )
    .expect("diff");
    assert!(!d.ops.is_empty());

    let patched =
        patch(input, FormatId::Json, &d.ops, stury::EditOptions::default()).expect("patch");
    assert!(String::from_utf8(patched.bytes).unwrap().contains('3'));

    let merged = merge(
        input,
        br#"{"a":10,"b":2}"#,
        br#"{"a":1,"b":20}"#,
        FormatId::Json,
        &stury::MergeOptions::default(),
    )
    .expect("merge");
    assert!(matches!(merged, MergeResult::Clean(_)));
}

#[test]
fn all_thirty_format_ids_roundtrip_name() {
    assert_eq!(FormatId::ALL.len(), 30);
    for fmt in FormatId::ALL {
        let name = fmt.name();
        assert_eq!(
            FormatId::from_name(name),
            Some(fmt),
            "FormatId::from_name({name:?}) mismatch"
        );
    }
}
