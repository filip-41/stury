#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::formats::sty::{
    StyReadOptions, StyReader, StyWriteOptions, decode_raw_frame_stage, write_sty_batches,
};
use stury::host::{InlineExecutor, NeverCancel, OwnedReadAt, ReadAt};
use stury::model::columnar::{
    BudgetAccount, CmpOp, ColumnData, ColumnPredicate, ColumnVector, DynamicFilterSlot,
    LogicalType, PredicateOp, ScalarValue, StringView, TimeUnit, ValidityBitmap, VectorBatch,
    eval_column_predicate,
};
use stury::ops::query::{StyTableSource, TableSource};
use stury_fuzz::{
    TrackingBudget, assert_row_tables_eq, backing_from_vec, flatten_rows, push_string_view,
    seed_predicate,
};

const MAX_FUZZ_INPUT: usize = 65_536;
const FUZZ_BUDGET_BYTES: usize = 256 * 1024;
const FUZZ_MAX_PAGE_BYTES: usize = 64 * 1024;
const FUZZ_MAX_FOOTER_BYTES: usize = 128 * 1024;

fn fuzz_container_reader(data: &[u8]) {
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::new(data.to_vec().into()));
    let budget = Arc::new(TrackingBudget::new(FUZZ_BUDGET_BYTES));
    let base_opts = StyReadOptions {
        max_page_bytes: FUZZ_MAX_PAGE_BYTES,
        max_footer_bytes: FUZZ_MAX_FOOTER_BYTES,
        budget: Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>),
        verify_crc: true,
        ..StyReadOptions::default()
    };

    let Ok(reader) = StyReader::open(Arc::clone(&ra), &base_opts) else {
        assert_eq!(budget.net_reserved(), 0);
        return;
    };

    let _ = reader.validate(&InlineExecutor, &NeverCancel);
    assert_eq!(budget.net_reserved(), 0, "budget leak after validate");

    {
        let _ = reader.read_all_batches(base_opts.clone(), &InlineExecutor, &NeverCancel);
    }
    assert_eq!(budget.net_reserved(), 0, "budget leak after full decode");

    let types = reader.meta().logical_types();
    if let Some(ty0) = types.first() {
        let seed = data.last().copied().unwrap_or(0);
        let pred = seed_predicate(seed, 0, ty0);
        let proj_opts = StyReadOptions {
            projection: Some(vec![0]),
            predicates: vec![pred],
            ..base_opts.clone()
        };
        let _ = reader.read_all_batches(proj_opts, &InlineExecutor, &NeverCancel);
        assert_eq!(budget.net_reserved(), 0, "budget leak after projected scan");
    }

    if reader.meta().row_count() > 0 {
        let ord = u64::from(data.first().copied().unwrap_or(0)) % reader.meta().row_count();
        let _ = reader.fetch_rows(&[ord], None, &base_opts, &NeverCancel);
        assert_eq!(budget.net_reserved(), 0, "budget leak after fetch_rows");
    }

    // Exercise StyTableSource metadata, table_stats, and empty-projection COUNT(*) scan.
    if let Ok(tsrc) = StyTableSource::from_read_at(Arc::clone(&ra)) {
        let _ = tsrc.table_stats();
        let _ = tsrc.exact_row_count();
        let _ = tsrc.open_source(Some(&[]), &[], None, None, &InlineExecutor, &NeverCancel);
    }

    let _ = reader.read_aux_slab("sty.cst");
    let _ = reader.read_cst_tree();

    if reader.meta().has_shredded_variant() && reader.meta().stripe_count() > 0 {
        for (ci, ty) in types.iter().enumerate() {
            if matches!(ty, LogicalType::Variant) {
                let paths = reader.meta().variant_shred_paths(ci);
                if let Some((p, _)) = paths.iter().find(|(p, _)| !p.is_empty()) {
                    let segs: Vec<&str> = p.split('.').collect();
                    let _ = reader.variant_field_may_match(
                        ci,
                        0,
                        &segs,
                        &PredicateOp::Cmp(CmpOp::Gt, ScalarValue::Int64(100)),
                    );
                }
            }
        }
    }
}

fn fuzz_differential_pruning(data: &[u8]) {
    if data.len() < 8 {
        return;
    }
    let rows = ((data[0] as usize) % 96) + 1;
    let stripe_rows = ((data[1] as usize) % 24) + 4;
    let pred_seed0 = data[2];
    let pred_seed1 = data[3];
    let use_two_preds = (data[4] & 1) != 0;
    let use_dyn_filter = (data[4] & 2) != 0;
    let codec_sel = data[4] >> 2;
    let payload = &data[5..];

    let mut i64_vals = Vec::with_capacity(rows);
    let mut i64_bm = ValidityBitmap::all_valid(rows);
    let mut f64_vals = Vec::with_capacity(rows);
    let mut f64_bm = ValidityBitmap::all_valid(rows);
    let mut str_views = Vec::with_capacity(rows);
    let mut str_buf = Vec::new();
    let mut str_bm = ValidityBitmap::all_valid(rows);
    let mut dec_vals = Vec::with_capacity(rows);
    let mut ts_vals = Vec::with_capacity(rows);

    for r in 0..rows {
        let b = payload[r % payload.len()];
        let b2 = payload[(r * 3 + 1) % payload.len()];
        if (b & 0x07) == 0 {
            i64_bm.set_null(r);
            i64_vals.push(0);
        } else {
            i64_vals.push(i64::from(b as i8));
        }
        if (b2 & 0x0F) == 0 {
            f64_bm.set_null(r);
            f64_vals.push(0.0);
        } else if (b2 & 0x0F) == 1 {
            f64_vals.push(f64::NAN);
        } else if (b2 & 0x0F) == 2 {
            f64_vals.push(-0.0);
        } else {
            f64_vals.push(f64::from(b2 as i8) * 0.5);
        }
        if (b & 0x18) == 0x18 {
            str_bm.set_null(r);
            str_views.push(StringView::EMPTY);
        } else {
            let s = format!("k{}", b & 7);
            push_string_view(&mut str_views, &mut str_buf, s.as_bytes());
        }
        dec_vals.push(i64::from(b as i8) * 25);
        ts_vals.push(i64::from(b2 as i8) * 1_000);
    }

    let str_bufs = backing_from_vec(str_buf);
    let schema = [
        LogicalType::Int64,
        LogicalType::Float64,
        LogicalType::Utf8,
        LogicalType::Decimal {
            precision: 12,
            scale: 2,
        },
        LogicalType::Timestamp64 {
            unit: TimeUnit::Millisecond,
            tz_id: 0,
        },
    ];
    let batch = VectorBatch {
        columns: vec![
            ColumnVector::with_validity(
                schema[0].clone(),
                ColumnData::FlatI64(i64_vals),
                Some(i64_bm),
            ),
            ColumnVector::with_validity(
                schema[1].clone(),
                ColumnData::FlatF64(f64_vals),
                Some(f64_bm),
            ),
            ColumnVector::with_validity(
                schema[2].clone(),
                ColumnData::StringView {
                    views: str_views,
                    buffers: str_bufs,
                },
                Some(str_bm),
            ),
            ColumnVector::new(schema[3].clone(), ColumnData::FlatI64(dec_vals)),
            ColumnVector::new(schema[4].clone(), ColumnData::FlatI64(ts_vals)),
        ],
        sel: None,
        raw_len: rows,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let mut wopts = match codec_sel & 3 {
        0 => StyWriteOptions::default().with_uncompressed(),
        1 => StyWriteOptions::default().with_lz4(),
        2 => StyWriteOptions::default().with_snappy(),
        _ => StyWriteOptions::default().with_zstd(),
    };
    wopts.stripe_row_limit = stripe_rows;
    wopts.page_target_bytes = 4096;
    wopts.compress_footer = (codec_sel & 4) != 0;

    let Ok(bytes) = write_sty_batches(
        &["i", "f", "s", "d", "t"],
        &schema,
        &[batch],
        wopts,
        &InlineExecutor,
        &NeverCancel,
    ) else {
        return;
    };

    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::new(bytes.into()));
    let reader = StyReader::open(Arc::clone(&ra), &StyReadOptions::default())
        .expect("freshly written sty must open");
    reader
        .validate(&InlineExecutor, &NeverCancel)
        .expect("freshly written sty must validate");

    let full = reader
        .read_all_batches(StyReadOptions::default(), &InlineExecutor, &NeverCancel)
        .expect("full scan");
    let full_rows = flatten_rows(&full, true);
    assert_eq!(full_rows.len(), rows);

    // Build 1 or 2 predicates over distinct projected columns and compare pruned scan vs in-memory filter!
    let c0 = (pred_seed0 as usize) % schema.len();
    let c1 = (c0 + 1 + ((pred_seed1 as usize) % (schema.len() - 1))) % schema.len();
    let mut preds = vec![seed_predicate(pred_seed0, c0, &schema[c0])];
    if use_two_preds {
        preds.push(seed_predicate(pred_seed1, c1, &schema[c1]));
    }

    let dyn_slot = if use_dyn_filter {
        let slot = Arc::new(DynamicFilterSlot::new());
        slot.publish(Arc::new(ColumnPredicate::single(seed_predicate(
            pred_seed0.wrapping_add(7),
            0,
            &schema[0],
        ))));
        Some(slot)
    } else {
        None
    };

    let pruned = reader
        .read_all_batches(
            StyReadOptions {
                predicates: preds.clone(),
                dynamic_filter: dyn_slot.clone(),
                ..StyReadOptions::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .expect("pruned scan");
    let pruned_rows = flatten_rows(&pruned, true);

    // Compute ground truth by applying the exact same predicates in memory to `full`.
    let mut expected_rows = Vec::new();
    let mut scratch = Vec::new();
    let dyn_pred = dyn_slot
        .as_ref()
        .map(|_| seed_predicate(pred_seed0.wrapping_add(7), 0, &schema[0]));
    for b in &full {
        let mut sel: Option<Vec<u32>> = None;
        for p in preds.iter().chain(dyn_pred.iter()) {
            eval_column_predicate(
                &b.columns[p.col],
                &p.op,
                sel.as_deref(),
                b.raw_len,
                &mut scratch,
            );
            sel = Some(std::mem::take(&mut scratch));
        }
        for r in sel.unwrap_or_default() {
            expected_rows.push(
                b.columns
                    .iter()
                    .map(|c| c.slice_row_typed_scalar(r as usize))
                    .collect::<Vec<_>>(),
            );
        }
    }

    assert_row_tables_eq(
        &pruned_rows,
        &expected_rows,
        false,
        &format!("pruning mismatch (preds={preds:?})"),
    );

    // Verify `fetch_rows` point lookup parity (including unsorted + duplicate ordinals).
    let lookup_ords: Vec<u64> = payload
        .iter()
        .take(12)
        .map(|&b| u64::from(b) % (rows as u64))
        .collect();
    let fetched = reader
        .fetch_rows(&lookup_ords, None, &StyReadOptions::default(), &NeverCancel)
        .expect("fetch_rows");
    let fetched_rows = flatten_rows(&[fetched], true);
    let expected_fetched: Vec<Vec<ScalarValue>> = lookup_ords
        .iter()
        .map(|&ord| full_rows[ord as usize].clone())
        .collect();
    assert_row_tables_eq(&fetched_rows, &expected_fetched, false, "fetch_rows");
}

fuzz_target!(|data: &[u8]| {
    if data.is_empty() || data.len() > MAX_FUZZ_INPUT {
        return;
    }
    let mode = data[0] & 7;
    let body = &data[1..];
    match mode {
        0 => fuzz_container_reader(body),
        1..=5 => decode_raw_frame_stage(mode, body),
        _ => fuzz_differential_pruning(body),
    }
});
