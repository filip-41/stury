//! Tabular/columnar summarizer for [`VectorBatch`] slices and [`TableSource`] inputs.

use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::model::columnar::{LogicalType, ScalarValue, VectorBatch};
use crate::model::write::format_decimal128;

use super::{OutlineColumn, OutlineKind, OutlineOptions, OutlineReport, sanitize_preview};

const MAX_TYPE_DEPTH: usize = 32;

/// Formats a [`LogicalType`] into a concise human/agent-readable type label.
pub(crate) fn format_logical_type(ty: &LogicalType) -> String {
    format_logical_type_depth(ty, 0, false)
}

/// Formats a [`LogicalType`] into an uppercase SQL `DESCRIBE`/`typeof` label with bounded depth.
#[allow(dead_code)]
pub(crate) fn format_logical_type_sql(ty: &LogicalType) -> String {
    format_logical_type_depth(ty, 0, true)
}

fn format_logical_type_depth(ty: &LogicalType, depth: usize, sql: bool) -> String {
    if depth >= MAX_TYPE_DEPTH {
        return String::from("...");
    }
    let ty = if sql { ty.unwrap_dict() } else { ty };
    match (ty, sql) {
        (LogicalType::Null, false) => String::from("null"),
        (LogicalType::Null, true) => String::from("NULL"),
        (LogicalType::Bool, false) => String::from("bool"),
        (LogicalType::Bool, true) => String::from("BOOLEAN"),
        (LogicalType::Int32, false) => String::from("int32"),
        (LogicalType::Int32, true) => String::from("INTEGER"),
        (LogicalType::Int64, false) => String::from("int64"),
        (LogicalType::Int64, true) => String::from("BIGINT"),
        (LogicalType::UInt64, false) => String::from("uint64"),
        (LogicalType::UInt64, true) => String::from("UBIGINT"),
        (LogicalType::Float64, false) => String::from("float64"),
        (LogicalType::Float64, true) => String::from("DOUBLE"),
        (LogicalType::Decimal { precision, scale }, false) => {
            format!("decimal({precision},{scale})")
        }
        (LogicalType::Decimal { precision, scale }, true) => {
            format!("DECIMAL({precision},{scale})")
        }
        (LogicalType::Date32, false) => String::from("date32"),
        (LogicalType::Date32, true) => String::from("DATE"),
        (LogicalType::Timestamp64 { .. }, false) => String::from("timestamp64"),
        (LogicalType::Timestamp64 { .. }, true) => String::from("TIMESTAMP"),
        (LogicalType::Utf8, false) => String::from("utf8"),
        (LogicalType::Utf8, true) => String::from("VARCHAR"),
        (LogicalType::Binary, false) => String::from("binary"),
        (LogicalType::Binary, true) => String::from("BLOB"),
        (LogicalType::Dict { value_type, .. }, false) => {
            format!(
                "dict({})",
                format_logical_type_depth(value_type, depth + 1, false)
            )
        }
        (LogicalType::List(inner), false) => {
            format!(
                "list({})",
                format_logical_type_depth(inner, depth + 1, false)
            )
        }
        (LogicalType::List(inner), true) => {
            format!("{}[]", format_logical_type_depth(inner, depth + 1, true))
        }
        (LogicalType::Struct(fs), false) => format!("struct({})", fs.len()),
        (LogicalType::Struct(_), true) => String::from("STRUCT"),
        (LogicalType::Variant, false) => String::from("variant"),
        (LogicalType::Variant, true) => String::from("VARIANT"),
        (LogicalType::Dict { .. }, true) => unreachable!(),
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
            max_rows: max_sample_rows as u64,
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
            #[cfg(feature = "fmt-markdown")]
            md_outline: None,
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
    let exact_rows: u64 = batches.iter().map(|b| b.len() as u64).sum();
    acc.finish(format, names, schema, Some(exact_rows))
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

#[cfg(test)]
mod tests {
    use alloc::boxed::Box;
    use alloc::vec;

    use crate::model::columnar::{ColumnData, StringView, ValidityBitmap};

    use super::*;

    #[test]
    fn format_logical_type_truncates_beyond_max_depth() {
        let mut list_31 = LogicalType::Int64;
        for _ in 0..31 {
            list_31 = LogicalType::List(Box::new(list_31));
        }
        let s31 = format_logical_type(&list_31);
        assert!(s31.contains("int64"), "{s31}");
        assert!(!s31.contains("..."), "{s31}");

        let mut list_35 = LogicalType::Int64;
        for _ in 0..35 {
            list_35 = LogicalType::List(Box::new(list_35));
        }
        let s35 = format_logical_type(&list_35);
        let expected_list = format!("{}...{}", "list(".repeat(32), ")".repeat(32));
        assert_eq!(s35, expected_list);

        let mut dict_35 = LogicalType::Utf8;
        for _ in 0..35 {
            dict_35 = LogicalType::Dict {
                key_bits: 16,
                value_type: Box::new(dict_35),
            };
        }
        let d35 = format_logical_type(&dict_35);
        let expected_dict = format!("{}...{}", "dict(".repeat(32), ")".repeat(32));
        assert_eq!(d35, expected_dict);

        assert_eq!(
            format_logical_type_depth(&LogicalType::Int64, 33, false),
            "..."
        );
        assert_eq!(
            format_logical_type_sql(&list_35),
            format!("...{}", "[]".repeat(32))
        );
    }

    #[test]
    fn outline_batches_reports_exact_record_count_and_sampled_rows() {
        let names = vec![String::from("id"), String::from("label")];
        let schema = [LogicalType::Int64, LogicalType::Utf8];

        let mut b1 = VectorBatch::new_with_schema(&schema, 4);
        if let ColumnData::FlatI64(v) = &mut b1.columns[0].data {
            v.extend_from_slice(&[10, 20, 30, 40]);
        }
        if let ColumnData::StringView { views, .. } = &mut b1.columns[1].data {
            views.push(StringView::try_new_inline(b"a").unwrap());
            views.push(StringView::try_new_inline(b"").unwrap());
            views.push(StringView::try_new_inline(b"b").unwrap());
            views.push(StringView::try_new_inline(b"c").unwrap());
        }
        let mut bm = ValidityBitmap::all_valid(4);
        bm.set_null(1);
        b1.columns[1].set_arrow_validity(Some(bm));
        b1.raw_len = 4;

        let mut b2 = VectorBatch::new_with_schema(&schema, 3);
        if let ColumnData::FlatI64(v) = &mut b2.columns[0].data {
            v.extend_from_slice(&[50, 60, 70]);
        }
        if let ColumnData::StringView { views, .. } = &mut b2.columns[1].data {
            views.push(StringView::try_new_inline(b"d").unwrap());
            views.push(StringView::try_new_inline(b"e").unwrap());
            views.push(StringView::try_new_inline(b"f").unwrap());
        }
        b2.raw_len = 3;
        // Selection vector leaves 2 logical rows in `b2` (total = 4 + 2 = 6).
        b2.sel = Some(vec![0, 2]);

        let batches = [b1, b2];

        let sampled_opts = OutlineOptions {
            max_sample_rows: 3,
            sample_values: 3,
            ..Default::default()
        };
        let rep = outline_batches("parquet", &names, &schema, &batches, &sampled_opts);
        assert_eq!(rep.kind, OutlineKind::Table);
        assert_eq!(rep.record_count, Some(6));
        assert!(!rep.record_count_partial);
        assert_eq!(rep.sampled_rows, Some(3));
        assert_eq!(rep.column_count, Some(2));
        assert!(rep.truncated);
        assert_eq!(rep.columns[0].null_count, 0);
        assert_eq!(rep.columns[0].samples, vec!["10", "20", "30"]);
        assert_eq!(rep.columns[1].null_count, 1);
        assert_eq!(rep.columns[1].samples, vec!["\"a\"", "\"b\""]);

        let full_opts = OutlineOptions {
            max_sample_rows: 10,
            sample_values: 3,
            ..Default::default()
        };
        let full = outline_batches("parquet", &names, &schema, &batches, &full_opts);
        assert_eq!(full.record_count, Some(6));
        assert!(!full.record_count_partial);
        assert_eq!(full.sampled_rows, None);
        assert!(!full.truncated);
    }
}
