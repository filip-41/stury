//! Tabular/columnar summarizer for [`VectorBatch`] slices and [`TableSource`] inputs.

use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::model::columnar::{LogicalType, ScalarValue, VectorBatch};
use crate::model::write::format_decimal128;

use super::{OutlineColumn, OutlineKind, OutlineOptions, OutlineReport, sanitize_preview};

/// Formats a [`LogicalType`] into a concise human/agent-readable type label.
pub(crate) fn format_logical_type(ty: &LogicalType) -> String {
    match ty {
        LogicalType::Null => String::from("null"),
        LogicalType::Bool => String::from("bool"),
        LogicalType::Int32 => String::from("int32"),
        LogicalType::Int64 => String::from("int64"),
        LogicalType::UInt64 => String::from("uint64"),
        LogicalType::Float64 => String::from("float64"),
        LogicalType::Decimal { precision, scale } => format!("decimal({precision},{scale})"),
        LogicalType::Date32 => String::from("date32"),
        LogicalType::Timestamp64 { .. } => String::from("timestamp64"),
        LogicalType::Utf8 => String::from("utf8"),
        LogicalType::Binary => String::from("binary"),
        LogicalType::Dict { value_type, .. } => {
            format!("dict({})", format_logical_type(value_type))
        }
        LogicalType::List(inner) => format!("list({})", format_logical_type(inner)),
        LogicalType::Struct(fs) => format!("struct({})", fs.len()),
        LogicalType::Variant => String::from("variant"),
    }
}

fn format_scalar_preview(sv: &ScalarValue, max_bytes: usize) -> Option<String> {
    Some(match sv {
        ScalarValue::Null | ScalarValue::Absent => return None,
        ScalarValue::Bool(b) => String::from(if *b { "true" } else { "false" }),
        ScalarValue::Int32(n) => format!("{n}"),
        ScalarValue::Int64(n) => format!("{n}"),
        ScalarValue::UInt64(n) => format!("{n}"),
        ScalarValue::Int128(n) => format!("{n}"),
        ScalarValue::Float64(f) => sanitize_preview(&format!("{f}"), max_bytes),
        ScalarValue::Decimal128 { value, scale, .. } => {
            let mut s = String::new();
            format_decimal128(*value, *scale, &mut s);
            sanitize_preview(&s, max_bytes)
        }
        ScalarValue::Date32(d) => format!("date({d})"),
        ScalarValue::Timestamp64 { ticks, .. } => format!("ts({ticks})"),
        ScalarValue::Utf8(s) => format!("\"{}\"", sanitize_preview(s, max_bytes.saturating_sub(2))),
        ScalarValue::Binary(b) => format!("<{} bytes>", b.len()),
        ScalarValue::Variant(b) => format!("<variant {}B>", b.len()),
        ScalarValue::List(xs) => format!("[{}]", xs.len()),
        ScalarValue::Struct(fs) => format!("{{{}}}", fs.len()),
    })
}

struct TableAccum {
    kept_cols: usize,
    max_rows: u64,
    null_counts: Vec<u64>,
    samples: Vec<Vec<String>>,
    scanned_rows: u64,
    hit_row_limit: bool,
}

impl TableAccum {
    fn new(kept_cols: usize, max_sample_rows: usize) -> Self {
        Self {
            kept_cols,
            max_rows: max_sample_rows.max(1) as u64,
            null_counts: alloc::vec![0u64; kept_cols],
            samples: (0..kept_cols).map(|_| Vec::new()).collect(),
            scanned_rows: 0,
            hit_row_limit: false,
        }
    }

    fn ingest(&mut self, batch: &VectorBatch<'_>, opts: &OutlineOptions) -> bool {
        let blen = batch.len();
        for row in 0..blen {
            if self.scanned_rows >= self.max_rows {
                self.hit_row_limit = true;
                return false;
            }
            let phys = batch.sel.as_ref().map_or(row, |s| s[row] as usize);
            for col_idx in 0..self.kept_cols {
                let Some(col) = batch.columns.get(col_idx) else {
                    self.null_counts[col_idx] += 1;
                    continue;
                };
                if col.is_null(phys) {
                    self.null_counts[col_idx] += 1;
                    continue;
                }
                if self.samples[col_idx].len() < opts.sample_values {
                    let sv = col.slice_row_typed_scalar(phys);
                    if let Some(pv) = format_scalar_preview(&sv, opts.max_preview_bytes)
                        && !self.samples[col_idx].contains(&pv)
                    {
                        self.samples[col_idx].push(pv);
                    }
                }
            }
            self.scanned_rows = self.scanned_rows.saturating_add(1);
        }
        true
    }

    fn finish(
        self,
        format: &str,
        names: &[String],
        schema: &[LogicalType],
        exact_rows: Option<u64>,
    ) -> OutlineReport {
        let ncols = names.len().max(schema.len());
        let omitted_cols = ncols.saturating_sub(self.kept_cols) as u64;
        let mut samples = self.samples;
        let columns: Vec<OutlineColumn> = (0..self.kept_cols)
            .map(|i| {
                let name = names.get(i).cloned().unwrap_or_else(|| format!("col_{i}"));
                let col_type = schema
                    .get(i)
                    .map_or_else(|| String::from("unknown"), format_logical_type);
                OutlineColumn {
                    name,
                    col_type,
                    null_count: self.null_counts[i],
                    samples: core::mem::take(&mut samples[i]),
                }
            })
            .collect();

        let (record_count, record_count_partial, sampled_rows) = match exact_rows {
            Some(total) => (
                Some(total),
                false,
                (self.scanned_rows < total).then_some(self.scanned_rows),
            ),
            None => (
                Some(self.scanned_rows),
                self.hit_row_limit,
                self.hit_row_limit.then_some(self.scanned_rows),
            ),
        };
        OutlineReport {
            format: String::from(format),
            kind: OutlineKind::Table,
            byte_len: None,
            record_count,
            record_count_partial,
            sampled_rows,
            root_type: None,
            column_count: Some(ncols as u64),
            entries: Vec::new(),
            columns,
            omitted: omitted_cols,
            truncated: omitted_cols > 0 || self.hit_row_limit,
        }
    }
}

/// Summarizes materialized columnar batches into an [`OutlineReport`], bounding scanned rows by
/// [`OutlineOptions::max_sample_rows`].
#[must_use]
pub fn outline_batches<'a>(
    format: &str,
    names: &[String],
    schema: &[LogicalType],
    batches: &[VectorBatch<'a>],
    opts: &OutlineOptions,
) -> OutlineReport {
    let ncols = names.len().max(schema.len());
    let max_cols = (opts.effective_budget_bytes() / 16).clamp(8, 512);
    let kept_cols = ncols.min(max_cols);
    let mut acc = TableAccum::new(kept_cols, opts.max_sample_rows);
    for batch in batches {
        if !acc.ingest(batch, opts) {
            break;
        }
    }
    acc.finish(format, names, schema, None)
}

/// Streams a `TableSource` with column projection and bounded row sampling (never materializing
/// entire multi-million-row tables into memory).
#[cfg(feature = "query-core")]
pub fn outline_table_source(
    format: &str,
    src: &dyn crate::ops::query::TableSource,
    opts: &OutlineOptions,
) -> Result<OutlineReport, crate::engine::EngineError> {
    use crate::host::{InlineExecutor, NeverCancel};

    let ts = src.table_schema();
    let names: Vec<String> = ts.columns.iter().map(|c| c.name.clone()).collect();
    let schema: Vec<LogicalType> = ts.columns.iter().map(|c| c.logical_type.clone()).collect();
    let ncols = names.len().max(schema.len());
    let max_cols = (opts.effective_budget_bytes() / 16).clamp(8, 512);
    let kept_cols = ncols.min(max_cols);
    let proj: Vec<usize> = (0..kept_cols).collect();
    let exact_rows = src.exact_row_count();

    let ms = src.open_source(Some(&proj), &[], None, None, &InlineExecutor, &NeverCancel)?;
    let mut cur = ms.new_cursor();
    let mut batch = VectorBatch::new_with_schema(ms.schema(), 2048);
    let mut acc = TableAccum::new(kept_cols, opts.max_sample_rows);
    while cur.next_batch(&mut batch, &NeverCancel)? {
        if !acc.ingest(&batch, opts) {
            break;
        }
    }
    Ok(acc.finish(format, &names, &schema, exact_rows))
}
