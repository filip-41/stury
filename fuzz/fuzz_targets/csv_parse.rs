#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::formats::csv::{
    CsvError, CsvOptions, CsvReadAtSource, CsvSchema, CsvSource, read_csv_batches,
    read_csv_read_at_batches, sniff_csv, sniff_csv_read_at,
};
use stury::host::{InlineExecutor, NeverCancel, ReadAt};
use stury::model::columnar::{
    BudgetAccount, LogicalType, PredicateOp, ScalarValue, ScanPredicate, VectorBatch,
};
use stury_fuzz::{
    NonSliceReadAt, TrackingBudget, assert_row_tables_eq, batch_row_count, cmp_op_for_byte,
    flatten_rows, shared_pool,
};

fn assert_csv_parity(
    a: &Result<(CsvSchema, Vec<VectorBatch<'_>>), CsvError>,
    b: &Result<(CsvSchema, Vec<VectorBatch<'_>>), CsvError>,
    opts: &CsvOptions,
    label: &str,
) -> Option<(CsvSchema, usize)> {
    match (a, b) {
        (Ok((sa, ba)), Ok((sb, bb))) => {
            assert_eq!(sa, sb, "{label} schema mismatch (opts={opts:?})");
            let rows_a = batch_row_count(ba);
            assert_eq!(
                rows_a,
                batch_row_count(bb),
                "{label} row count mismatch (opts={opts:?})"
            );
            assert_row_tables_eq(
                &flatten_rows(ba, false),
                &flatten_rows(bb, false),
                true,
                label,
            );
            Some((sa.clone(), rows_a))
        }
        (Err(ea), Err(eb)) => {
            assert_eq!(ea, eb, "{label} error mismatch (opts={opts:?})");
            None
        }
        _ => panic!(
            "{label} Ok/Err mismatch (opts={opts:?}): a={:?}, b={:?}",
            a.as_ref().map(|(s, b)| (s.columns.len(), b.len())),
            b.as_ref().map(|(s, b)| (s.columns.len(), b.len()))
        ),
    }
}

fn make_col0_predicate(b1: u8, ty: &LogicalType) -> ScanPredicate {
    if (b1 & 1) == 0 {
        return ScanPredicate {
            col: 0,
            op: PredicateOp::IsNotNull,
        };
    }
    let cmp = cmp_op_for_byte(b1 >> 1);
    let val = match ty {
        LogicalType::Int64 => ScalarValue::Int64(i64::from((b1 as i8) >> 4)),
        LogicalType::Float64 => ScalarValue::Float64(f64::from((b1 as i8) >> 4) * 0.5),
        LogicalType::Bool => ScalarValue::Bool((b1 & 0x10) != 0),
        LogicalType::Date32 => ScalarValue::Int32(18_262 + i32::from((b1 as i8) >> 4)),
        LogicalType::Utf8 | LogicalType::Binary => ScalarValue::Utf8(String::from("a")),
        _ => ScalarValue::Int64(0),
    };
    ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(cmp, val),
    }
}

fuzz_target!(|data: &[u8]| {
    if data.len() < 2 || data.len() > 65_536 {
        return;
    }

    let b0 = data[0];
    let b1 = data[1];
    let src = &data[2..];

    let reject_errors = (b0 & 1) != 0;
    let chunk_size = match (b0 >> 1) & 3 {
        0 => 64,
        1 => 128,
        2 => 256,
        _ => 4096,
    };
    let delimiter = match (b0 >> 3) & 3 {
        0 => None,
        1 => Some(b','),
        2 => Some(b'\t'),
        _ => None,
    };
    let has_header = match (b0 >> 5) & 3 {
        0 => None,
        1 => Some(true),
        2 => Some(false),
        _ => None,
    };

    let opts = CsvOptions {
        delimiter,
        quote: b'"',
        has_header,
        reject_errors,
        chunk_size,
        ..CsvOptions::default()
    };

    let reader: Arc<dyn ReadAt> = Arc::new(NonSliceReadAt(src.to_vec()));

    // 1. Sniffer exact parity: slice vs non-slice ReadAt.
    let sniff_slice = sniff_csv(src, &opts);
    let sniff_read_at = sniff_csv_read_at(reader.as_ref(), &opts);
    assert_eq!(
        sniff_slice, sniff_read_at,
        "sniff_csv vs sniff_csv_read_at mismatch (opts={opts:?})"
    );

    // 2. Full batch reader parity: read_csv_batches vs read_csv_read_at_batches.
    let res_slice = read_csv_batches(
        src,
        None,
        opts.clone(),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    );
    let res_read_at = read_csv_read_at_batches(
        Arc::clone(&reader),
        opts.clone(),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    );

    let ok_schema_and_rows = assert_csv_parity(&res_slice, &res_read_at, &opts, "read_csv");

    // 2b. Multi-threaded 2-worker speculative slice chunking parity (`ThreadPoolExecutor` vs
    //     single-threaded `InlineExecutor`) on non-trivial inputs.
    if src.len() >= 16 {
        let res_mt = read_csv_batches(
            src,
            None,
            opts.clone(),
            None,
            Vec::new(),
            shared_pool(),
            &NeverCancel,
        );
        let _ = assert_csv_parity(&res_slice, &res_mt, &opts, "read_csv MT");
    }

    // 3. Exercise CsvSource::new with a ScanPredicate on column 0 when ncols > 0.
    if let Ok(schema) = sniff_slice {
        if !schema.columns.is_empty() {
            let pred = make_col0_predicate(b1, &schema.columns[0].logical_type);
            if let Ok(csv_src) = CsvSource::new(
                src,
                schema.clone(),
                opts.clone(),
                None,
                vec![pred],
                &InlineExecutor,
                &NeverCancel,
            ) {
                let mut st = csv_src.new_worker_state();
                let mut batch = csv_src.new_batch();
                let mut filtered_rows = 0usize;
                let mut filtered_ok = true;
                while let Some(mut m) = csv_src.claim_morsel() {
                    loop {
                        match csv_src.next_batch(&mut m, &mut st, &mut batch) {
                            Ok(true) => {
                                filtered_rows += batch.len();
                                if !batch.is_empty() {
                                    let phys = batch.sel.as_ref().map_or(0, |s| s[0] as usize);
                                    for c in &batch.columns {
                                        let _ = c.slice_row_scalar(phys);
                                    }
                                }
                            }
                            Ok(false) => break,
                            Err(_) => {
                                filtered_ok = false;
                                break;
                            }
                        }
                    }
                    if !filtered_ok {
                        break;
                    }
                }
                if filtered_ok && let Some((_, total_rows)) = &ok_schema_and_rows {
                    assert!(
                        filtered_rows <= *total_rows,
                        "filtered_rows ({filtered_rows}) > total_rows ({total_rows})"
                    );
                }
            }
        }

        // 4. Verify exact 1:1 BudgetAccount accounting on CsvReadAtSource.
        let budget_limit = match (b1 >> 6) & 3 {
            0 => 0,
            1 => 128,
            2 => 4096,
            _ => 256 * 1024,
        };
        let budget = Arc::new(TrackingBudget::new(budget_limit));
        {
            let budget_dyn: Arc<dyn BudgetAccount> = Arc::clone(&budget) as Arc<dyn BudgetAccount>;
            if let Ok(read_at_src) = CsvReadAtSource::new(
                Arc::clone(&reader),
                schema,
                opts,
                None,
                Vec::new(),
                &InlineExecutor,
                &NeverCancel,
            ) {
                let read_at_src = read_at_src.with_budget(budget_dyn);
                let mut st = read_at_src.new_worker_state();
                let mut batch = read_at_src.new_batch();
                while let Some(mut m) = read_at_src.claim_morsel() {
                    while let Ok(true) =
                        read_at_src.next_batch(&mut m, &mut st, &mut batch, &NeverCancel)
                    {
                        if !batch.is_empty() {
                            let phys = batch.sel.as_ref().map_or(0, |s| s[0] as usize);
                            for c in &batch.columns {
                                let _ = c.slice_row_scalar(phys);
                            }
                        }
                    }
                }
            }
        }
        assert_eq!(
            budget.net_reserved(),
            0,
            "CsvReadAtSource leaked budget bytes (limit={budget_limit})"
        );
    }
});
