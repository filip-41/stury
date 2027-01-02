//! Verifies the public stability contract documented in `STABILITY.md`:
//! `'static + Send + Sync` handle bounds, `#[non_exhaustive]` guarantees, cleaned-up public API
//! contracts, and smoke calls across crate-root facade entry points.

use std::sync::Arc;

use stury::formats::arrow::ArrowError;
use stury::formats::avro::AvroError;
use stury::formats::logfmt::LogfmtMode;
use stury::formats::protobuf::parse_proto;
use stury::formats::sheet::SheetError;
use stury::formats::sty::StyError;
use stury::formats::yaml::YamlSchema;
use stury::model::cst::{CstLimitError, CstTree};
use stury::model::write::BinaryFormat;
use stury::ops::query::{DocTableSource, FileMetaMode, FileMetaTableSource};
use stury::ops::store::{
    DbEngine, Durability, EngineState, IndexKind, OptimisticTx, ReadTx, WriteTx,
};
use stury::{
    EditError, EditSession, Error, ErrorKind, FactsPolicy, FormatId, MergeResult, OutlineReport,
    PathStyle, ProtoReadOptions, QueryEngine, ReadOptions, SchemaDialect, SchemaDoc, WriteOptions,
    convert, diff_formats, edit, merge, parse_a1, patch, sniff, validate,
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
    assert_handle_bounds::<ProtoReadOptions>();
    assert_handle_bounds::<WriteOptions>();
    assert_handle_bounds::<OutlineReport>();
    assert_handle_bounds::<CstLimitError>();
    assert_handle_bounds::<EditError>();
    assert_handle_bounds::<ArrowError>();
    assert_handle_bounds::<AvroError>();
    assert_handle_bounds::<SheetError>();
    assert_handle_bounds::<StyError>();
    assert_handle_bounds::<FileMetaMode>();
    assert_handle_bounds::<FileMetaTableSource>();
    assert_handle_bounds::<DocTableSource>();
}

#[test]
fn crate_root_facade_contract_smoke() {
    let input = br#"{"a":1,"b":2}"#;
    assert_eq!(sniff(input).format, Some(FormatId::Json));
    validate(
        input,
        FormatId::Json,
        &ReadOptions::default(),
        &stury::host::InlineExecutor,
        &stury::host::NeverCancel,
    )
    .expect("validate");

    let wo = crate::common::sorted_compact_write_opts();
    let (formatted, _) = convert(
        input,
        FormatId::Json,
        FormatId::Json,
        None,
        &wo,
        &stury::host::InlineExecutor,
        &stury::host::NeverCancel,
    )
    .expect("format");
    assert_eq!(formatted, b"{\"a\":1,\"b\":2}\n");

    let (converted, _) = convert(
        input,
        FormatId::Json,
        FormatId::Json,
        None,
        &WriteOptions::default(),
        &stury::host::InlineExecutor,
        &stury::host::NeverCancel,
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

    let d = diff_formats(
        input,
        FormatId::Json,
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

    let coord = parse_a1("B12").expect("parse_a1");
    assert_eq!((coord.row, coord.col), (11, 1));
}

#[test]
fn non_exhaustive_and_proto_read_options_contract() {
    // Verify `#[non_exhaustive]` on public enums by matching every known variant plus a wildcard
    // under `#[deny(unreachable_patterns)]`: if any enum lost `#[non_exhaustive]`, the wildcard
    // would fail compilation as unreachable.
    #[deny(unreachable_patterns)]
    #[allow(clippy::too_many_arguments)]
    fn check_non_exhaustive(
        cl: CstLimitError,
        ee: EditError,
        fp: FactsPolicy,
        bf: BinaryFormat,
        ps: PathStyle,
        sd: SchemaDialect,
        lm: LogfmtMode,
        ys: YamlSchema,
        du: Durability,
        es: EngineState,
        ik: IndexKind,
        fmm: FileMetaMode,
    ) {
        match cl {
            CstLimitError::SourceTooLarge
            | CstLimitError::TokenTooLarge
            | CstLimitError::SyntheticArenaTooLarge
            | CstLimitError::NodeLimitExceeded
            | CstLimitError::TokenLimitExceeded
            | CstLimitError::ChildLimitExceeded
            | CstLimitError::TriviaLimitExceeded
            | CstLimitError::InvalidUtf16
            | CstLimitError::InvalidUtf8
            | CstLimitError::DepthExceeded
            | CstLimitError::UnbalancedTree => {}
            _ => {}
        }
        match ee {
            EditError::UnspellableValue
            | EditError::BadName
            | EditError::BadXmlComment
            | EditError::EmptyMarkupArray
            | EditError::RootShape
            | EditError::AliasUnshare
            | EditError::LayoutConflict
            | EditError::FormulaProtected
            | EditError::NotFound
            | EditError::InvalidTarget
            | EditError::Limit(_)
            | EditError::SyntaxError
            | EditError::ForbiddenXmlEntity
            | EditError::InvalidResult => {}
            _ => {}
        }
        match fp {
            FactsPolicy::Drop | FactsPolicy::Refuse => {}
            _ => {}
        }
        match bf {
            BinaryFormat::Base64 | BinaryFormat::Hex => {}
            _ => {}
        }
        match ps {
            PathStyle::Jq | PathStyle::Sq | PathStyle::JsonPointer => {}
            _ => {}
        }
        match sd {
            SchemaDialect::JsonDraft04
            | SchemaDialect::JsonDraft06
            | SchemaDialect::JsonDraft07
            | SchemaDialect::JsonDraft201909
            | SchemaDialect::JsonDraft202012
            | SchemaDialect::Xsd10
            | SchemaDialect::SqlDdl
            | SchemaDialect::StyMeta
            | SchemaDialect::XmlDtd => {}
            _ => {}
        }
        match lm {
            LogfmtMode::Auto | LogfmtMode::Logfmt | LogfmtMode::Clf => {}
            _ => {}
        }
        match ys {
            YamlSchema::Core | YamlSchema::Json | YamlSchema::Failsafe | YamlSchema::Yaml11 => {}
            _ => {}
        }
        match du {
            Durability::Immediate | Durability::Buffered => {}
            _ => {}
        }
        match es {
            EngineState::Ready
            | EngineState::ReadOnly
            | EngineState::IoPoisoned
            | EngineState::Closed => {}
            _ => {}
        }
        match ik {
            IndexKind::Unique | IndexKind::Secondary | IndexKind::Search => {}
            _ => {}
        }
        match fmm {
            FileMetaMode::None
            | FileMetaMode::Attach {
                show_file: _,
                show_format: _,
                meta_first: _,
                ..
            } => {}
            _ => {}
        }
    }

    check_non_exhaustive(
        CstLimitError::DepthExceeded,
        EditError::NotFound,
        FactsPolicy::Drop,
        BinaryFormat::Base64,
        PathStyle::Jq,
        SchemaDialect::JsonDraft202012,
        LogfmtMode::Auto,
        YamlSchema::Core,
        Durability::Immediate,
        EngineState::Ready,
        IndexKind::Secondary,
        FileMetaMode::attach(true, false, true),
    );

    // ProtoReadOptions attaches a pre-parsed ProtoSchema via public method without leaking
    // hidden CachedProtoSchema.
    let schema_src = "syntax = \"proto3\"; message Ping { string msg = 1; }";
    let parsed = Arc::new(parse_proto(schema_src, None).expect("parse proto"));
    let mut po = ProtoReadOptions::default();
    po.schema = schema_src.to_string();
    po.message = Some("Ping".to_string());
    let po = po.with_parsed_schema(Arc::clone(&parsed));
    assert!(po.parsed_schema().is_some());
    assert_eq!(po.resolve_schema().expect("resolve"), parsed);

    let mut ro = ReadOptions::default();
    ro.max_depth = Some(64);
    ro.proto = Some(Box::new(po));
    assert_eq!(ro.max_depth, Some(64));

    // Verify STABILITY.md reconciles §2 and §6 for experimental formats::sty and ops::store.
    let stability = include_str!("../../STABILITY.md");
    assert!(
        stability.contains("Experimental surfaces (exempt from `1.0.0` freeze)"),
        "STABILITY.md §2 must prominently mark experimental surfaces"
    );
    assert!(stability.contains("`formats::sty`") && stability.contains("`ops::store`"));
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
