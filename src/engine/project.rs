//! Vectorized column projection with zero-copy pass-through and arithmetic/cast evaluation.

use alloc::vec::Vec;

use crate::ir::{EvalDialect, ExprArena, ExprId, ExprNode, ExprTypeError, ExprTypeInfo};
use crate::model::columnar::{ColumnVector, LogicalType, OutlierRows, ValidityBitmap, VectorBatch};

use super::EngineError;
use super::filter::{decimal_binop_type, eval_expr_arena, eval_expr_arena_capturing};

/// Computes the output schema produced by applying arena-indexed `exprs` to an `input_schema`.
pub fn project_schema_arena(
    input_schema: &[LogicalType],
    arena: &ExprArena,
    exprs: &[ExprId],
) -> Result<Vec<LogicalType>, EngineError> {
    exprs
        .iter()
        .map(|&e| {
            infer_expr_type_info(input_schema, arena, e, EvalDialect::Sql3vl).map(|info| info.ty)
        })
        .collect()
}

pub(crate) fn infer_expr_type_info(
    input_schema: &[LogicalType],
    arena: &ExprArena,
    expr: ExprId,
    dialect: EvalDialect,
) -> Result<ExprTypeInfo, EngineError> {
    arena
        .infer_expr_type_with(
            expr,
            input_schema,
            dialect,
            &mut |builtin, arg_types, args| {
                super::stdlib::infer_builtin_type(builtin, arg_types, arena, args).map_err(|e| {
                    match e {
                        EngineError::ColumnOutOfBounds { index, num_columns } => {
                            ExprTypeError::ColumnOutOfBounds(index, num_columns)
                        }
                        EngineError::TypeMismatch(m) => ExprTypeError::TypeMismatch(m),
                        EngineError::InvalidPlan(m) => ExprTypeError::InvalidPlan(m),
                        _ => ExprTypeError::InvalidPlan("builtin type inference failed"),
                    }
                })
            },
            &mut super::stdlib::common_type,
            &mut |op, lt, rt| decimal_binop_type(op, lt, rt).map(|(p, s, _, _)| (p, s)),
        )
        .map_err(|e| match e {
            ExprTypeError::ColumnOutOfBounds(index, num_columns) => {
                EngineError::ColumnOutOfBounds { index, num_columns }
            }
            ExprTypeError::TypeMismatch(m) => EngineError::TypeMismatch(m),
            ExprTypeError::InvalidPlan(m) => EngineError::InvalidPlan(m),
        })
}

pub(crate) fn compact_outliers_by_sel<'src>(
    mask: Option<&ValidityBitmap>,
    rows: Option<&OutlierRows<'src>>,
    sel: &[u32],
) -> (Option<ValidityBitmap>, Option<OutlierRows<'src>>) {
    let outlier_mask = mask.and_then(|bm| {
        let c = bm.compact_by_sel(sel);
        (c.count_valid() > 0).then_some(c)
    });
    let outlier_rows = rows.and_then(|rs| rs.compact_by_sel(sel));
    (outlier_mask, outlier_rows)
}

type Outliers<'src> = (Option<ValidityBitmap>, Option<OutlierRows<'src>>);

enum ProjectCols<'a, 'src> {
    Borrowed(&'a VectorBatch<'src>),
    Owned(VectorBatch<'src>),
}

impl<'src> ProjectCols<'_, 'src> {
    #[inline(always)]
    fn batch(&self) -> &VectorBatch<'src> {
        match self {
            Self::Borrowed(b) => b,
            Self::Owned(b) => b,
        }
    }
}

#[inline(always)]
fn apply_project_impl<'src>(
    src: ProjectCols<'_, 'src>,
    arena: &ExprArena,
    exprs: &[ExprId],
    dialect: EvalDialect,
) -> Result<VectorBatch<'src>, EngineError> {
    let batch = src.batch();
    let preserve_outliers =
        batch.has_outliers() && matches!(dialect, EvalDialect::Jq2vl | EvalDialect::Sq);
    let (raw_len, batch_seq, batch_sub_seq, ncols) = (
        batch.len(),
        batch.batch_seq,
        batch.batch_sub_seq,
        batch.columns.len(),
    );
    let mut refs = Vec::new();
    let (mut columns, mut has_pass) = (Vec::with_capacity(exprs.len()), false);
    for &expr in exprs {
        columns.push(match arena.node(expr) {
            Some(ExprNode::Col(col_id)) => {
                let idx = col_id.0 as usize;
                super::check_col(idx, ncols)?;
                if matches!(src, ProjectCols::Owned(_)) {
                    if refs.is_empty() {
                        refs.resize(ncols, 0u32);
                    }
                    refs[idx] += 1;
                }
                has_pass = true;
                ColumnVector::new_empty(LogicalType::Null, 0)
            }
            Some(_) => eval_project_expr(batch, arena, expr, dialect, preserve_outliers)?,
            None => return Err(EngineError::InvalidPlan("ExprId out of bounds")),
        });
    }
    let (sel, (outlier_mask, outlier_rows), mut slots, borrowed_cols) = match src {
        ProjectCols::Borrowed(b) => {
            let sel = b.sel.as_deref().map(alloc::borrow::Cow::Borrowed);
            let out: Outliers<'src> = match sel.as_deref() {
                Some(s) => {
                    compact_outliers_by_sel(b.outlier_mask.as_ref(), b.outlier_rows.as_ref(), s)
                }
                None => (b.outlier_mask.clone(), b.outlier_rows.clone()),
            };
            (sel, out, Vec::new(), Some(b.columns.as_slice()))
        }
        ProjectCols::Owned(mut b) => {
            let sel = b.sel.take().map(alloc::borrow::Cow::Owned);
            let out: Outliers<'src> = match sel.as_deref() {
                Some(s) => {
                    compact_outliers_by_sel(b.outlier_mask.as_ref(), b.outlier_rows.as_ref(), s)
                }
                None => (b.outlier_mask.take(), b.outlier_rows.take()),
            };
            let slots = if has_pass {
                b.columns.into_iter().map(Some).collect()
            } else {
                Vec::new()
            };
            (sel, out, slots, None)
        }
    };
    if has_pass {
        for (&expr, slot) in exprs.iter().zip(&mut columns) {
            if let Some(ExprNode::Col(col_id)) = arena.node(expr) {
                let idx = col_id.0 as usize;
                let mut c = if let Some(cols) = borrowed_cols {
                    cols[idx].clone()
                } else {
                    refs[idx] -= 1;
                    if refs[idx] == 0 {
                        slots[idx].take().expect("passthrough column slot")
                    } else {
                        slots[idx]
                            .as_ref()
                            .expect("passthrough column slot")
                            .clone()
                    }
                };
                if let Some(s) = sel.as_deref() {
                    c.compact_by_sel(s);
                }
                *slot = c;
            }
        }
    }
    let mut out = VectorBatch {
        columns,
        sel: None,
        raw_len,
        batch_seq,
        batch_sub_seq,
        outlier_mask,
        outlier_rows,
    };
    out.compact_dead_buffers(None);
    Ok(out)
}

/// Evaluates arena-indexed projection `exprs` inside `arena` over `batch`, emitting a dense
/// projected [`VectorBatch`].
///
/// [`ExprNode::Col`] entries pass columns through directly (zero-copy for backing buffers) when no
/// selection vector is active, and materialize arithmetic/cast expressions via vectorized loops.
/// Backing buffers are owned per column and compacted when dead buffer memory dominates.
pub fn apply_project_arena<'src>(
    batch: &VectorBatch<'src>,
    arena: &ExprArena,
    exprs: &[ExprId],
    dialect: EvalDialect,
) -> Result<VectorBatch<'src>, EngineError> {
    apply_project_impl(ProjectCols::Borrowed(batch), arena, exprs, dialect)
}

/// Evaluates arena-indexed projection `exprs` over an owned `batch`, moving passthrough columns
/// directly without cloning whenever each source column is referenced at most once.
pub(crate) fn apply_project_arena_owned<'src>(
    batch: VectorBatch<'src>,
    arena: &ExprArena,
    exprs: &[ExprId],
    dialect: EvalDialect,
) -> Result<VectorBatch<'src>, EngineError> {
    apply_project_impl(ProjectCols::Owned(batch), arena, exprs, dialect)
}

fn eval_project_expr<'src>(
    batch: &VectorBatch<'src>,
    arena: &ExprArena,
    expr: ExprId,
    dialect: EvalDialect,
    preserve_outliers: bool,
) -> Result<ColumnVector<'src>, EngineError> {
    if preserve_outliers {
        let (col, err_mask) = eval_expr_arena_capturing(batch, arena, expr, dialect)?;
        for &(r, code) in err_mask.entries() {
            let phys = batch
                .sel
                .as_ref()
                .map_or(r as usize, |s| s[r as usize] as usize);
            if !batch.is_outlier(phys) {
                return Err(code.into_engine_error());
            }
        }
        Ok(col)
    } else {
        eval_expr_arena(batch, arena, expr, dialect)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ir::{BinaryOp, ColId, UnaryOp};
    use crate::model::columnar::{ColumnData, ScalarValue};
    use alloc::vec;

    #[test]
    fn project_passthrough_arithmetic_and_cast() {
        let mut batch =
            VectorBatch::new_with_schema(&[LogicalType::Int64, LogicalType::Float64], 4);
        if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
            v.extend_from_slice(&[2, 4, 6]);
        }
        if let ColumnData::FlatF64(v) = &mut batch.columns[1].data {
            v.extend_from_slice(&[1.5, 2.5, 3.5]);
        }
        batch.raw_len = 3;

        let mut arena = ExprArena::new();
        let (c0, c1) = (arena.col(ColId(0)), arena.col(ColId(1)));
        let exprs = vec![
            c0,
            arena.binary(BinaryOp::Mul, c0, c1),
            arena.cast(c0, LogicalType::Utf8),
        ];
        let schema =
            project_schema_arena(&[LogicalType::Int64, LogicalType::Float64], &arena, &exprs)
                .unwrap();
        assert_eq!(
            schema,
            vec![LogicalType::Int64, LogicalType::Float64, LogicalType::Utf8]
        );

        let out = apply_project_arena(&batch, &arena, &exprs, EvalDialect::Sql3vl).unwrap();
        assert_eq!(out.len(), 3);
        assert_eq!(
            out.columns[1].slice_row_scalar(0),
            ScalarValue::Float64(3.0)
        );
        assert_eq!(
            out.columns[1].slice_row_scalar(2),
            ScalarValue::Float64(21.0)
        );
        assert_eq!(
            out.columns[2].slice_row_scalar(1),
            ScalarValue::Utf8(alloc::string::String::from("4"))
        );
    }

    #[test]
    fn project_decimal_10_to_18_preserves_scale_and_feeds_topk() {
        use crate::ir::{CmpMode, SortKey};

        let dec_ty = LogicalType::Decimal {
            precision: 12,
            scale: 2,
        };
        let dec_out = LogicalType::Decimal {
            precision: 13,
            scale: 2,
        };
        let mut batch = VectorBatch::new_with_schema(&[dec_ty.clone(), dec_ty.clone()], 4);
        if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
            v.extend_from_slice(&[100_000_000_000, 250_000_000_000, 50_000_000_000]);
        }
        if let ColumnData::FlatI64(v) = &mut batch.columns[1].data {
            v.extend_from_slice(&[25_000_000_000, 75_000_000_000, 10_000_000_000]);
        }
        batch.raw_len = 3;

        let mut arena = ExprArena::new();
        let (c0, c1) = (arena.col(ColId(0)), arena.col(ColId(1)));
        let exprs = vec![arena.binary(BinaryOp::Add, c0, c1)];
        let out_schema = project_schema_arena(&[dec_ty.clone(), dec_ty], &arena, &exprs).unwrap();
        assert_eq!(out_schema, vec![dec_out.clone()]);

        let projected = apply_project_arena(&batch, &arena, &exprs, EvalDialect::Sql3vl).unwrap();
        assert_eq!(projected.columns[0].logical_type, dec_out);
        let mut topk = super::super::TopKCollector::new(
            out_schema,
            vec![SortKey::desc(0)],
            2,
            CmpMode::Sql3vl,
        )
        .unwrap();
        topk.push_batch(&projected).unwrap();
        let top = topk.finish(None).unwrap();
        assert_eq!(top.len(), 1);
        assert_eq!(top[0].len(), 2);
        assert_eq!(
            top[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Decimal128 {
                value: 325_000_000_000,
                precision: 13,
                scale: 2,
            }
        );
        assert_eq!(
            top[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Decimal128 {
                value: 125_000_000_000,
                precision: 13,
                scale: 2,
            }
        );

        // Mixed-scale Decimal(10, 2) + Decimal(10, 4) infers Decimal(13, 4) and matches apply_project.
        let d2 = LogicalType::Decimal {
            precision: 10,
            scale: 2,
        };
        let d4 = LogicalType::Decimal {
            precision: 10,
            scale: 4,
        };
        let mixed_batch = VectorBatch {
            columns: vec![
                ColumnVector::new(d2.clone(), ColumnData::FlatI128(vec![1050])),
                ColumnVector::new(d4.clone(), ColumnData::FlatI128(vec![12500])),
            ],
            sel: None,
            raw_len: 1,
            batch_seq: 0,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        };
        let mixed_schema = project_schema_arena(&[d2, d4], &arena, &exprs).unwrap();
        let mixed_proj =
            apply_project_arena(&mixed_batch, &arena, &exprs, EvalDialect::Sql3vl).unwrap();
        assert_eq!(
            mixed_schema,
            vec![LogicalType::Decimal {
                precision: 13,
                scale: 4,
            }]
        );
        assert_eq!(mixed_proj.columns[0].logical_type, mixed_schema[0]);
        assert_eq!(
            mixed_proj.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Decimal128 {
                value: 117_500,
                precision: 13,
                scale: 4,
            }
        );
    }

    #[test]
    fn infer_expr_type_handles_variant_and_utf8_and_project_sink_avoids_dead_buffers() {
        use crate::model::columnar::{
            BufferBacking, ColSpec, ColumnarProjectSink, ColumnarProjectState, Duplicates,
            NumericDriftMode, ProjectionPlan, TrackedBuf,
        };
        use crate::model::{DemandSink, NodeKind, NodeRole};

        // 1. infer_expr_type returns Variant for Variant arithmetic and Utf8 for Utf8 + Utf8.
        let mut arena = ExprArena::new();
        let (c0, c1) = (arena.col(ColId(0)), arena.col(ColId(1)));
        let add01 = arena.binary(BinaryOp::Add, c0, c1);
        let sub01 = arena.binary(BinaryOp::Sub, c0, c1);
        let s_var = [LogicalType::Variant, LogicalType::Int64];
        assert_eq!(
            project_schema_arena(&s_var, &arena, &[add01]).unwrap(),
            vec![LogicalType::Variant]
        );
        let s_str = [LogicalType::Utf8, LogicalType::Utf8];
        assert_eq!(
            project_schema_arena(&s_str, &arena, &[add01]).unwrap(),
            vec![LogicalType::Utf8]
        );
        assert!(project_schema_arena(&s_str, &arena, &[sub01]).is_err());

        // 2. ColumnarProjectSink drops unused chunk buffers on pure-numeric batches and supports
        //    on_scalar_bytes / on_typed_scalar without aborting.
        let plan = ProjectionPlan::compile(
            &[(&["n"], ColSpec::Int64), (&["v"], ColSpec::AdaptiveNumeric)],
            Duplicates::First,
            NumericDriftMode::Sql3vl,
            None,
        )
        .unwrap();
        let mut batch = VectorBatch::new_with_schema(plan.schema(), 4);
        let dummy_chunk = BufferBacking::from_tracked(alloc::sync::Arc::new(TrackedBuf::new(
            alloc::vec![0u8; 4096],
            None,
        )));
        let mut state = ColumnarProjectState::new(&plan);
        {
            let mut sink = ColumnarProjectSink::new(
                &plan,
                &mut batch,
                &mut state,
                b"",
                None,
                Some(&dummy_chunk),
                0,
            );
            let mut regs = sink.init_regs();
            (regs, _) = sink.on_open(regs, 0, NodeKind::Object, NodeRole::Value);
            (regs, _) = sink.on_scalar_bytes(regs, b"n", NodeKind::String, NodeRole::Key, 0);
            (regs, _) = sink.on_typed_scalar(regs, 42, 0, NodeKind::Int, NodeRole::Value, 0);
            (regs, _) = sink.on_scalar_bytes(regs, b"v", NodeKind::String, NodeRole::Key, 0);
            (regs, _) = sink.on_scalar_bytes(
                regs,
                b"variant_string_longer_than_inline_twelve_bytes",
                NodeKind::String,
                NodeRole::Value,
                0,
            );
            let _ = sink.on_close(regs, 0, NodeKind::Object);
        }
        state.finish_batch(&mut batch, None).unwrap();
        assert_eq!(batch.len(), 1);
        assert_eq!(batch.columns[0].slice_row_scalar(0), ScalarValue::Int64(42));
        // Only the variant pack buffer should be attached — not the unused 4 KiB raw chunk!
        if let ColumnData::Variant(vc) = &batch.columns[1].data {
            assert!(vc.buffers.iter().all(|b| b.len() < 4096));
        }
    }

    #[test]
    fn project_schema_matches_apply_project_for_neg_u64_utf8_add_and_variant_arith() {
        use crate::model::columnar::{
            BufferBackingList, ColumnData, ScalarValue, StringView, VARIANT_EMPTY_METADATA,
            VariantColumn, variant_enc,
        };

        let mut vraw = Vec::new();
        variant_enc::encode_i64(&mut vraw, 30);
        let vc = VariantColumn::from_parts(
            VARIANT_EMPTY_METADATA.to_vec(),
            vec![StringView::new_inline(&vraw)],
            BufferBackingList::Empty,
        );
        let schema = [LogicalType::UInt64, LogicalType::Utf8, LogicalType::Variant];
        let batch = VectorBatch {
            columns: vec![
                ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(vec![10])),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views: vec![StringView::new_inline(b"hi")],
                        buffers: BufferBackingList::Empty,
                    },
                ),
                ColumnVector::new(
                    LogicalType::Variant,
                    ColumnData::Variant(alloc::boxed::Box::new(vc)),
                ),
            ],
            sel: None,
            raw_len: 1,
            batch_seq: 0,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        };
        let mut arena = ExprArena::new();
        let (c0, c1, c2) = (
            arena.col(ColId(0)),
            arena.col(ColId(1)),
            arena.col(ColId(2)),
        );
        let l12 = arena.lit_expr(ScalarValue::Int64(12));
        let exprs = [
            arena.unary(UnaryOp::Neg, c0),
            arena.binary(BinaryOp::Add, c1, c1),
            arena.binary(BinaryOp::Add, c2, l12),
        ];
        let inferred = project_schema_arena(&schema, &arena, &exprs).unwrap();
        let projected = apply_project_arena(&batch, &arena, &exprs, EvalDialect::Sql3vl).unwrap();
        let actual: Vec<LogicalType> = projected
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        assert_eq!(inferred, actual);
        assert_eq!(
            projected.columns[0].slice_row_scalar(0),
            ScalarValue::Int128(-10)
        );
        assert_eq!(
            projected.columns[1].slice_row_scalar(0),
            ScalarValue::Utf8(alloc::string::String::from("hihi"))
        );
        assert_eq!(
            projected.columns[2].slice_row_scalar(0),
            ScalarValue::Int64(42)
        );
    }
}
