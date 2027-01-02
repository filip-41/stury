//! Binary & spreadsheet library benchmarks (CBOR, MessagePack, Protobuf wire, XLSX, ODS)
//! comparing `stury` against `ciborium`, `rmp-serde`, `prost-reflect`, and `calamine`.

use std::fs;
use std::io::Cursor;
use std::path::Path;

use calamine::{Ods, Reader as _, Xlsx, open_workbook_from_rs};
use stury::formats::cbor;
use stury::formats::msgpack;
use stury::formats::sheet::{SheetReadOptions, SheetReader};

use super::{
    compile_proto_message, push_case, read_fixture, sum_batches_len, tape_object_field_array_len,
};
use crate::model::CaseRecord;
use crate::timing::{BenchConfig, ProbeOutcome, measure_lib};

fn bench_sheet_case<F>(
    cases: &mut Vec<CaseRecord>,
    fixtures_dir: &Path,
    file: &str,
    case_id: &str,
    desc: &str,
    cfg: BenchConfig,
    mut calamine_rows: F,
) -> Result<(), String>
where
    F: FnMut(&[u8]) -> u64,
{
    let data = read_fixture(fixtures_dir, file)?;
    let len = data.len() as u64;
    let entries = vec![
        measure_lib("stury", Some(stury::VERSION), len, cfg, || {
            let reader = SheetReader::open(&data).expect("stury sheet open");
            let (_, batches) = reader
                .read_batches(&SheetReadOptions::default())
                .expect("stury sheet batches");
            ProbeOutcome::count(sum_batches_len(&batches))
        }),
        measure_lib("calamine", Some("0.41"), len, cfg, || {
            ProbeOutcome::count(calamine_rows(&data))
        }),
    ];
    push_case(cases, "binary_sheet", case_id, desc, len, entries);
    Ok(())
}

pub fn run(fixtures_dir: &Path, cfg: BenchConfig) -> Result<Vec<CaseRecord>, String> {
    let mut cases = Vec::new();
    let stury_ver = stury::VERSION;

    // 1. CBOR decode: stury vs ciborium
    {
        let data = read_fixture(fixtures_dir, "logs.cbor")?;
        let len = data.len() as u64;

        let entries = vec![
            measure_lib("stury", Some(stury_ver), len, cfg, || {
                let doc = cbor::parse(&data, stury::formats::cbor::CborOptions::default())
                    .expect("stury cbor");
                ProbeOutcome::count(doc.tape.container_len(0).unwrap_or(0) as u64)
            }),
            measure_lib("ciborium", Some("0.2"), len, cfg, || {
                let val: ciborium::Value =
                    ciborium::from_reader(data.as_slice()).expect("ciborium parse");
                let top = match val {
                    ciborium::Value::Map(m) => m.len() as u64,
                    ciborium::Value::Array(a) => a.len() as u64,
                    _ => 0,
                };
                ProbeOutcome::count(top)
            }),
        ];
        push_case(
            &mut cases,
            "binary_sheet",
            "cbor_decode_4000",
            "RFC 8949 CBOR decode of 4,000 structured records (stury vs ciborium)",
            len,
            entries,
        );
    }

    // 2. MessagePack decode: stury vs rmp-serde
    {
        let data = read_fixture(fixtures_dir, "logs.msgpack")?;
        let len = data.len() as u64;

        let entries = vec![
            measure_lib("stury", Some(stury_ver), len, cfg, || {
                let doc = msgpack::parse(&data, stury::formats::msgpack::MsgPackOptions::default())
                    .expect("stury msgpack");
                ProbeOutcome::count(doc.tape.container_len(0).unwrap_or(0) as u64)
            }),
            measure_lib("rmp-serde", Some("1.3"), len, cfg, || {
                let val: serde_json::Value = rmp_serde::from_slice(&data).expect("rmp-serde parse");
                let top = match &val {
                    serde_json::Value::Object(m) => m.len() as u64,
                    serde_json::Value::Array(a) => a.len() as u64,
                    _ => 0,
                };
                ProbeOutcome::count(top)
            }),
        ];
        push_case(
            &mut cases,
            "binary_sheet",
            "msgpack_decode_4000",
            "MessagePack decode of 4,000 structured records (stury vs rmp-serde)",
            len,
            entries,
        );
    }

    // 3. XLSX & 4. ODS workbook read: stury vs calamine
    bench_sheet_case(
        &mut cases,
        fixtures_dir,
        "workbook.xlsx",
        "xlsx_read_4000",
        "OOXML .xlsx workbook read of 4,000 rows x 8 cols (stury vs calamine)",
        cfg,
        |data| {
            let mut wb: Xlsx<_> = open_workbook_from_rs(Cursor::new(data)).expect("calamine xlsx");
            let range = wb.worksheet_range_at(0).expect("sheet 0").expect("range");
            // Subtract header row to match typed table row count.
            range.height().saturating_sub(1) as u64
        },
    )?;
    bench_sheet_case(
        &mut cases,
        fixtures_dir,
        "workbook.ods",
        "ods_read_4000",
        "OpenDocument .ods workbook read of 4,000 rows x 8 cols (stury vs calamine)",
        cfg,
        |data| {
            let mut wb: Ods<_> = open_workbook_from_rs(Cursor::new(data)).expect("calamine ods");
            let range = wb.worksheet_range_at(0).expect("sheet 0").expect("range");
            range.height().saturating_sub(1) as u64
        },
    )?;

    // 5. Protobuf typed wire decode (4,000 log records): stury vs prost-reflect
    {
        let proto_src = fs::read_to_string(fixtures_dir.join("service.proto"))
            .map_err(|e| format!("read service.proto: {e}"))?;
        let schema = stury::formats::protobuf::parse_proto(&proto_src, None)
            .map_err(|e| format!("parse service.proto: {e}"))?;
        let batch_desc = compile_proto_message("service.proto", &proto_src, "bench.LogBatch")?;
        let records_field = batch_desc
            .get_field_by_name("records")
            .ok_or_else(|| "missing bench.LogBatch.records field".to_owned())?;
        let data = read_fixture(fixtures_dir, "logs.pb")?;
        let len = data.len() as u64;

        let entries = vec![
            measure_lib("stury", Some(stury_ver), len, cfg, || {
                let tape = stury::formats::protobuf::parse_wire_typed(
                    &data,
                    &schema,
                    "bench.LogBatch",
                    stury::formats::protobuf::ProtobufOptions::default(),
                )
                .expect("stury protobuf wire");
                ProbeOutcome::count(tape_object_field_array_len(&tape, b"records"))
            }),
            measure_lib("prost-reflect", Some("0.16"), len, cfg, || {
                let msg =
                    prost_reflect::DynamicMessage::decode(batch_desc.clone(), data.as_slice())
                        .expect("prost-reflect decode");
                let n = match msg.get_field(&records_field).as_ref() {
                    prost_reflect::Value::List(items) => items.len() as u64,
                    _ => 0,
                };
                ProbeOutcome::count(n)
            }),
        ];
        push_case(
            &mut cases,
            "binary_sheet",
            "protobuf_wire_4000",
            "Typed Protocol Buffers wire binary decode of 4,000 records (stury vs prost-reflect)",
            len,
            entries,
        );
    }

    Ok(cases)
}
