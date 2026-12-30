//! In-process `VectorBatch` schema validation stage reusing `crate::ops::schema` with `fail`
//! and zero-serialization `quarantine` splitting (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::engine::{BudgetPool, MemoryReservation};
use crate::host::CancelToken;
use crate::model::columnar::OwnedBatch;
use crate::ops::schema::{
    SchemaDoc, ValidateOptions, ValidateScratch, ValidationReport, validate_batch_named_with_cancel,
};

use super::PipelineError;
use super::spec::CheckOnError;

/// Result of validating one [`OwnedBatch`] in-process.
pub(crate) struct CheckBatchOutcome {
    /// Valid rows continuing downstream (`None` if every row failed validation).
    pub(crate) good: Option<OwnedBatch>,
    /// Quarantined invalid rows (`Some` only when `on_error == CheckOnError::Quarantine` and
    /// at least one row failed).
    pub(crate) quarantined: Option<OwnedBatch>,
    /// Budget reservation covering memory gathered into `quarantined`.
    pub(crate) quarantine_res: Option<MemoryReservation>,
    /// Number of valid rows.
    pub(crate) rows_valid: usize,
    /// Number of invalid rows.
    pub(crate) rows_failed: usize,
}

/// Validates `batch` against `doc` directly in-process without serializing rows to JSON.
///
/// - When `on_error == CheckOnError::Fail`, returns [`PipelineError::ValidationFailed`] on the
///   first failing batch.
/// - When `on_error == CheckOnError::Quarantine`, partitions `batch` into `(good, quarantined)`
///   columnar batches using selection-vector compaction so exact `Decimal128`, `Date32`,
///   `Timestamp64`, `Binary`, and `Variant` columns are preserved untouched.
#[allow(clippy::too_many_arguments)]
pub(crate) fn check_batch_in_process(
    stage_index: usize,
    mut batch: OwnedBatch,
    col_names: &[String],
    doc: &SchemaDoc,
    on_error: CheckOnError,
    budget: &Arc<BudgetPool>,
    scratch: &mut ValidateScratch,
    cancel: &dyn CancelToken,
) -> Result<CheckBatchOutcome, PipelineError> {
    if cancel.is_cancelled() {
        return Err(PipelineError::Cancelled);
    }
    if batch.is_empty() {
        return Ok(CheckBatchOutcome {
            good: Some(batch),
            quarantined: None,
            quarantine_res: None,
            rows_valid: 0,
            rows_failed: 0,
        });
    }
    // Compact any upstream selection vector so physical row indices == 0..n_rows cleanly.
    if batch.sel.is_some() {
        batch.compact();
    }
    let n_rows = batch.len();
    let col_refs: Vec<&str> = col_names.iter().map(String::as_str).collect();
    let mut opts = ValidateOptions::default();
    if on_error == CheckOnError::Quarantine {
        // Do not truncate errors before inspecting every row in the batch.
        opts.max_errors = usize::MAX;
    }

    let report: ValidationReport =
        validate_batch_named_with_cancel(doc, &batch, &col_refs, &opts, scratch, Some(cancel));
    if report.cancelled {
        return Err(PipelineError::Cancelled);
    }
    if report.valid {
        return Ok(CheckBatchOutcome {
            good: Some(batch),
            quarantined: None,
            quarantine_res: None,
            rows_valid: n_rows,
            rows_failed: 0,
        });
    }
    if on_error == CheckOnError::Fail {
        return Err(PipelineError::ValidationFailed {
            stage_index,
            error_count: report.result.error_count,
            first_message: report
                .result
                .findings
                .first()
                .map(|f| f.message.clone())
                .unwrap_or_else(|| String::from("schema validation failed")),
        });
    }

    // Quarantine mode: collect failing row indices from `detail.instance_path` (`/{row}...`).
    // If any error has an empty/non-row instance path (root-level failure), quarantine all rows
    // so per-row errors never mask a batch-wide root constraint violation.
    let mut bad_flags = vec![false; n_rows];
    let mut any_root_error = false;
    for detail in &report.details {
        if let Some(row_idx) = parse_row_index(&detail.instance_path)
            && row_idx < n_rows
        {
            bad_flags[row_idx] = true;
        } else {
            any_root_error = true;
        }
    }
    if any_root_error || report.details.is_empty() {
        bad_flags.fill(true);
    }

    let mut good_sel = Vec::with_capacity(n_rows);
    let mut bad_sel = Vec::new();
    for (i, &is_bad) in bad_flags.iter().enumerate() {
        if is_bad {
            bad_sel.push(i as u32);
        } else {
            good_sel.push(i as u32);
        }
    }

    let rows_valid = good_sel.len();
    let rows_failed = bad_sel.len();

    let (good, quarantined, quarantine_res) = if bad_sel.is_empty() {
        (Some(batch), None, None)
    } else if good_sel.is_empty() {
        // Every row failed: move the batch straight into quarantine with zero clone.
        (None, Some(batch), None)
    } else {
        // Mixed batch: gather only failing rows into quarantine under the shared BudgetPool.
        let q_res = budget.register_default_reservation();
        let limit_bytes = budget.limit();
        let mut q_cols = Vec::with_capacity(batch.columns.len());
        for col in &batch.columns {
            let gathered = col.try_gather_indices(
                &bad_sel,
                &mut |bytes| {
                    q_res
                        .try_reserve(bytes)
                        .map_err(|_| PipelineError::MemoryLimitExceeded { limit_bytes })
                },
                || PipelineError::MemoryLimitExceeded { limit_bytes },
                0,
                128,
                || PipelineError::Stage(String::from("quarantine gather failed")),
            )?;
            q_cols.push(gathered);
        }
        let mut q = OwnedBatch::dense(q_cols, rows_failed, batch.batch_seq);
        if let Some(bm) = &batch.outlier_mask {
            let c = bm.compact_by_sel(&bad_sel);
            q.outlier_mask = (c.count_valid() > 0).then_some(c);
        }
        if let Some(orows) = &batch.outlier_rows {
            q.outlier_rows = orows.compact_by_sel(&bad_sel);
        }
        batch.apply_selection(good_sel);
        batch.compact();
        (Some(batch), Some(q), Some(q_res))
    };

    Ok(CheckBatchOutcome {
        good,
        quarantined,
        quarantine_res,
        rows_valid,
        rows_failed,
    })
}

fn parse_row_index(instance_path: &str) -> Option<usize> {
    let rest = instance_path.strip_prefix('/')?;
    let seg = rest.split('/').next()?;
    seg.parse::<usize>().ok()
}
