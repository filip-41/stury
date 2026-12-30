//! Topological multi-input DAG execution [`PipelineGraph`] with open [`PipelineSink`],
//! spillable [`ArtifactStore`] / [`BatchSpool`], [`crate::model::columnar::DynamicFilterSlot`]
//! barrier publishing, cooperative [`super::StageCancel`], and global parallel [`LimitSink`].

#![forbid(unsafe_code)]

mod graph;
mod ops;
mod sinks;
mod spool;

pub use graph::{PipelineGraph, PipelineStage};
pub(crate) use ops::FilterOp;
pub use ops::{OpFactory, OpStatus, ProjectOp, PushOperator, VmPushOp};
pub use sinks::{LimitSink, PipelineSink, Sink, SinkContext, WorkerSink, WriterBatchSink};
#[cfg(test)]
pub(crate) use spool::SpoolBatchSink;
pub use spool::{ArtifactStore, BatchSink, StageArtifact};
pub(crate) use spool::{
    BatchSpool, CollectBatchSink, LockedSeqSink, SharedSeqSink, take_to_owned_batch,
};

/// Unique handle identifying a stage node inside a [`PipelineGraph`] DAG.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct StageId(pub u32);

#[cfg(test)]
mod tests {
    use super::spool::MultiSpoolSource;
    use super::*;
    use crate::engine::budget::estimate_batch_untracked_bytes;
    use crate::engine::test_util::make_outline_utf8_col;
    use crate::engine::{BudgetPool, EngineConfig, EngineError, StageCancel};
    use crate::host::{CancelToken, Executor, InlineExecutor, NeverCancel, NoopClock};
    use crate::ir::{
        AggOp, AggregateSpec, BinaryOp, CmpMode, ColId, EvalDialect, ExprArena, Instr, JqProgram,
        Op, SortKey, WindowSpec,
    };
    use crate::model::columnar::{
        BATCH_SIZE, BatchSliceSource, BudgetAccount, ColumnData, ColumnPredicate, ColumnVector,
        DynamicFilterSlot, LogicalType, MorselSource, OwnedBatch, PredicateOp, ScalarValue,
        ScanPredicate, StringView, VectorBatch,
    };
    use alloc::boxed::Box;
    use alloc::sync::Arc;
    use alloc::vec;
    use alloc::vec::Vec;
    use core::any::Any;
    use core::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

    fn i64_batch(vals: Vec<i64>, seq: u64) -> OwnedBatch {
        let len = vals.len();
        VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vals),
            )],
            len,
            seq,
        )
    }

    fn i64_f64_batch(ks: Vec<i64>, vs: Vec<f64>) -> OwnedBatch {
        let len = ks.len();
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ks)),
                ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(vs)),
            ],
            len,
            0,
        )
    }

    fn i64_col_vals(batches: &[OwnedBatch], col: usize) -> Vec<i64> {
        batches
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| match b.columns[col].slice_row_scalar(r) {
                    ScalarValue::Int64(v) => v,
                    other => panic!("expected i64, got {other:?}"),
                })
            })
            .collect()
    }

    fn i64_pair_vals(batches: &[OwnedBatch]) -> Vec<(i64, i64)> {
        batches
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    match (
                        b.columns[0].slice_row_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                    ) {
                        (ScalarValue::Int64(a), ScalarValue::Int64(c)) => (a, c),
                        other => panic!("unexpected row {other:?}"),
                    }
                })
            })
            .collect()
    }

    fn ge_i64_filter(col: u32, rhs: i64) -> (Arc<ExprArena>, crate::ir::ExprId) {
        let mut arena = ExprArena::new();
        let (c, l) = (
            arena.col(ColId(col)),
            arena.lit_expr(ScalarValue::Int64(rhs)),
        );
        let pred = arena.binary(BinaryOp::Ge, c, l);
        (Arc::new(arena), pred)
    }

    fn run_topk_workers(
        sink: &Sink,
        schema: &[LogicalType],
        limit: usize,
        worker_batches: &[Option<&OwnedBatch>],
        expected_pre_finalize_used: Option<usize>,
    ) -> (Vec<OwnedBatch>, usize) {
        let pool = Arc::new(BudgetPool::new(limit, None));
        let acct: Arc<dyn BudgetAccount> = Arc::clone(&pool) as _;
        let spilled = AtomicU64::new(0);
        let cancel = StageCancel::new();
        let ctx = SinkContext {
            cmp_mode: CmpMode::Sql3vl,
            hash_seed: 0,
            workers: worker_batches.len(),
            budget: &pool,
            budget_acct: &acct,
            spilled_bytes: &spilled,
            stage_cancel: &cancel,
        };
        let mut workers = Vec::with_capacity(worker_batches.len());
        for mb in worker_batches {
            let mut w = sink.new_worker(schema, &ctx).unwrap();
            if let Some(b) = mb {
                w.consume_borrowed(b, &ctx).unwrap();
            }
            workers.push(w);
        }
        if let Some(want_used) = expected_pre_finalize_used {
            assert_eq!(pool.used(), want_used);
        }
        let mut out = CollectBatchSink::new();
        sink.finalize(
            workers,
            schema,
            &ctx,
            &InlineExecutor,
            &NeverCancel,
            &mut out,
        )
        .unwrap();
        assert!(pool.peak() <= limit);
        assert_eq!(pool.used(), 0);
        (out.into_batches(), pool.peak())
    }

    #[test]
    fn pipeline_filter_project_hash_agg_and_profile() {
        let b = i64_f64_batch(
            vec![1, 1, 2, 2, 3, 3, 4, 4],
            vec![10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0],
        );

        let batches = [b];
        let src = BatchSliceSource::from_batches(&batches);
        let mut arena = ExprArena::new();
        let (c0, c1) = (arena.col(ColId(0)), arena.col(ColId(1)));
        let l2 = arena.lit_expr(ScalarValue::Int64(2));
        let lf2 = arena.lit_expr(ScalarValue::Float64(2.0));
        let filter = arena.binary(BinaryOp::Ge, c0, l2);
        let mul = arena.binary(BinaryOp::Mul, c1, lf2);
        let arena = Arc::new(arena);
        let agg = AggregateSpec {
            group_by: vec![0],
            aggs: vec![AggOp::CountStar, AggOp::Sum(1)],
            grouping_sets: Vec::new(),
        };

        let pipe = PipelineGraph::new()
            .with_filter_arena(Arc::clone(&arena), filter)
            .with_project_arena(arena, vec![c0, mul])
            .with_sink(Sink::HashAggregate(agg));

        let (out, profile) = pipe
            .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert_eq!(profile.ops.len(), 4);
        assert_eq!(profile.ops[0].rows_out, 8);
        assert_eq!(profile.ops[1].rows_out, 6);
        assert_eq!(profile.ops[2].rows_out, 6);
        assert_eq!(profile.ops[3].rows_out, 3);
        assert!(profile.format_explain_analyze().contains("HashAggregate"));

        let mut rows: Vec<_> = out
            .iter()
            .flat_map(|batch| {
                (0..batch.len()).map(|r| {
                    (
                        batch.columns[0].slice_row_scalar(r),
                        batch.columns[1].slice_row_scalar(r),
                        batch.columns[2].slice_row_scalar(r),
                    )
                })
            })
            .collect();
        rows.sort_by_key(|r| match r.0 {
            ScalarValue::Int64(k) => k,
            _ => 0,
        });
        assert_eq!(
            rows,
            vec![
                (
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(2),
                    ScalarValue::Float64(140.0)
                ),
                (
                    ScalarValue::Int64(3),
                    ScalarValue::Int64(2),
                    ScalarValue::Float64(220.0)
                ),
                (
                    ScalarValue::Int64(4),
                    ScalarValue::Int64(2),
                    ScalarValue::Float64(300.0)
                ),
            ]
        );
    }

    #[test]
    fn pipeline_graph_composes_filter_coalesce_vm_expansion_and_limit_sink() {
        let mut batches = Vec::new();
        for b_idx in 0..4i64 {
            let mut b = VectorBatch::new_with_schema(&[LogicalType::Int64, LogicalType::Utf8], 2);
            if let ColumnData::FlatI64(v) = &mut b.columns[0].data {
                v.extend_from_slice(&[b_idx * 2, b_idx * 2 + 1]);
            }
            if let ColumnData::StringView { views: v, .. } = &mut b.columns[1].data {
                v.push(StringView::new_inline(b"a"));
                v.push(StringView::new_inline(b"b"));
            }
            b.raw_len = 2;
            b.batch_seq = b_idx as u64;
            batches.push(b);
        }

        let program = Arc::new(JqProgram::new(
            vec![
                Instr::new(Op::Comma, 3),
                Instr::new(Op::LoadInput, 0),
                Instr::new(Op::Ret, 0),
                Instr::new(Op::LoadInput, 0),
                Instr::new(Op::Ret, 0),
            ],
            Vec::new(),
            Vec::new(),
            EvalDialect::Jq2vl,
        ));

        let cutoff = Arc::new(AtomicU64::new(u64::MAX));
        let mut arena = ExprArena::new();
        let c0 = arena.col(ColId(0));
        let l2 = arena.lit_expr(ScalarValue::Int64(2));
        let filter = arena.binary(BinaryOp::Ge, c0, l2);
        let prog_c = Arc::clone(&program);
        let graph = PipelineGraph::new()
            .with_operator_factory(Arc::new(move || {
                Box::new(FilterOp::from_arena(
                    arena.clone(),
                    filter,
                    EvalDialect::Sql3vl,
                ))
            }))
            .with_operator_factory(Arc::new(move || Box::new(VmPushOp::new(&prog_c, 0))))
            .with_pipeline_sink(Arc::new(LimitSink::with_cutoff_seq(5, Arc::clone(&cutoff))));

        let src = BatchSliceSource::from_batches(&batches);
        let (out, prof) = graph
            .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert_ne!(cutoff.load(Ordering::Acquire), u64::MAX);
        assert_eq!(prof.ops.len(), 4);

        let emitted_vals: Vec<_> = out
            .iter()
            .flat_map(|b| (0..b.len()).map(|r| b.columns[2].slice_row_scalar(r)))
            .collect();
        assert_eq!(
            emitted_vals,
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Int64(2),
                ScalarValue::Int64(3),
                ScalarValue::Int64(3),
                ScalarValue::Int64(4),
            ]
        );
    }

    #[test]
    fn pipeline_graph_multi_stage_barrier_runs_upstream_before_downstream() {
        let b = i64_f64_batch(
            vec![1, 1, 2, 2, 3, 3, 4, 4],
            vec![5.0, 15.0, 25.0, 35.0, 10.0, 20.0, 50.0, 50.0],
        );

        let mut arena = ExprArena::new();
        let c1 = arena.col(ColId(1));
        let l30 = arena.lit_expr(ScalarValue::Float64(30.0));
        let f30 = arena.binary(BinaryOp::Ge, c1, l30);
        let graph = PipelineGraph::new()
            .with_sink(Sink::HashAggregate(AggregateSpec {
                group_by: vec![0],
                aggs: vec![AggOp::Sum(1)],
                grouping_sets: Vec::new(),
            }))
            .then_stage(
                PipelineStage::new()
                    .with_filter_arena(Arc::new(arena), f30)
                    .with_sink(Sink::TopK {
                        keys: vec![SortKey::desc(1)],
                        limit: 2,
                    }),
            );

        let batches = [b];
        let src = BatchSliceSource::from_batches(&batches);
        let (out, _) = graph
            .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        let rows: Vec<_> = out
            .iter()
            .flat_map(|ob| {
                (0..ob.len()).map(|r| {
                    (
                        ob.columns[0].slice_row_scalar(r),
                        ob.columns[1].slice_row_scalar(r),
                    )
                })
            })
            .collect();
        assert_eq!(
            rows,
            vec![
                (ScalarValue::Int64(4), ScalarValue::Float64(100.0)),
                (ScalarValue::Int64(2), ScalarValue::Float64(60.0)),
            ]
        );
    }

    #[test]
    fn unpartitioned_window_over_half_budget_transfers_reservation_without_underflow() {
        use crate::ir::{FrameBound, FrameKind, SortKey, WindowFrame, WindowOp};

        let n = 4096usize;
        let b = i64_f64_batch(
            (0..n as i64).rev().collect(),
            (0..n).map(|i| i as f64).collect(),
        );

        let input_bytes = estimate_batch_untracked_bytes(&b);
        let limit = (input_bytes * 5) / 2 + 16 * 1024;
        let pool = Arc::new(BudgetPool::new(limit, None));
        let cfg = EngineConfig {
            budget_pool: Some(Arc::clone(&pool)),
            ..EngineConfig::default()
        };
        let spec = WindowSpec::new(
            Vec::new(),
            vec![SortKey::asc(0)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::Preceding(2),
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber],
        );

        let batches = [b];
        let src = BatchSliceSource::from_batches(&batches);
        let (out, _) = PipelineGraph::with_config(cfg)
            .with_sink(Sink::Window(spec))
            .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
        assert_eq!(pool.used(), 0);
        assert!(pool.peak() <= limit);
    }

    #[test]
    fn vm_push_op_compacts_store_across_streaming_batches_and_honors_cutoff_seq() {
        let program = JqProgram::new(
            vec![Instr::new(Op::LoadInput, 0), Instr::new(Op::Ret, 0)],
            Vec::new(),
            Vec::new(),
            EvalDialect::Jq2vl,
        );
        let n_batches = if cfg!(miri) { 8usize } else { 50usize };
        let rows_per_batch = 16usize;
        let payload = "streaming_vm_payload_longer_than_inline_twelve_bytes_0123456789";

        let pool = Arc::new(BudgetPool::new(1 << 20, None));
        let mut vm_op = VmPushOp::new(&program, 0).with_budget(Arc::clone(&pool));
        let mut max_store_bytes = 0usize;
        for seq in 0..n_batches {
            let batch = VectorBatch::dense(
                vec![make_outline_utf8_col(core::iter::repeat_n(
                    payload,
                    rows_per_batch,
                ))],
                rows_per_batch,
                seq as u64,
            );
            let mut out = None;
            assert_eq!(
                vm_op.execute(Some(batch), &mut out).unwrap(),
                OpStatus::HaveMoreOutput
            );
            assert_eq!(out.unwrap().len(), rows_per_batch);
            let mut done_out = None;
            assert_eq!(
                vm_op.execute(None, &mut done_out).unwrap(),
                OpStatus::NeedMoreInput
            );
            assert!(done_out.is_none());
            max_store_bytes = max_store_bytes.max(vm_op.vm().store.estimated_owned_bytes());
        }
        assert_eq!(max_store_bytes, 0);
        drop(vm_op);
        assert_eq!(pool.used(), 0);

        let batches: Vec<_> = (0..10u64)
            .map(|seq| i64_batch(vec![seq as i64 * 2, seq as i64 * 2 + 1], seq))
            .collect();
        let cutoff = Arc::new(AtomicU64::new(2));
        let graph = PipelineGraph::new()
            .with_pipeline_sink(Arc::new(LimitSink::with_cutoff_seq(100, cutoff)));
        let src = BatchSliceSource::from_batches(&batches);
        let (out, prof) = graph
            .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), 6);
        assert_eq!(prof.ops[0].batches, 3);
    }

    #[test]
    fn dag_multi_input_union_custom_artifact_and_dynamic_filter_slot() {
        let b0 = [i64_batch(vec![10, 20], 0)];
        let b1 = [i64_batch(vec![5, 15, 25], 0)];
        let src0 = BatchSliceSource::from_batches(&b0);
        let src1 = BatchSliceSource::from_batches(&b1);

        let mut g = PipelineGraph::empty(EngineConfig::default());
        let s0 = g.add_source_stage(0, Vec::new(), PipelineStage::new());
        let (arena, f15) = ge_i64_filter(0, 15);
        let s1 = g.add_source_stage(
            1,
            vec![s0],
            PipelineStage::new().with_filter_arena(arena, f15),
        );
        let s2 = g.add_stage(
            vec![s0, s1],
            PipelineStage::new().with_sink(Sink::Sort(vec![SortKey::asc(0)])),
        );
        let g = g.with_output_stage(s2);

        let (out, _artifacts, _prof) = g
            .execute_dag(&[&src0, &src1], &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert_eq!(i64_col_vals(&out, 0), vec![10, 15, 20, 25]);
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_global_limit_sink_and_composite_batch_seq_vm_order() {
        let exec = crate::host::ThreadPoolExecutor::new(8);
        let batches: Vec<_> = (0..64u64)
            .map(|seq| i64_batch((0..16i64).map(|i| (seq as i64) * 16 + i).collect(), seq))
            .collect();
        let src = BatchSliceSource::from_batches(&batches);
        let (out, _prof) = PipelineGraph::new()
            .with_sink(Sink::Limit(10))
            .execute(&src, &exec, &NeverCancel, &NoopClock)
            .unwrap();
        let total_rows: usize = out.iter().map(VectorBatch::len).sum();
        assert_eq!(total_rows, 10);

        // Parallel 1:N VM expansion preserves deterministic composite BatchSeq order.
        let vm_batches: Vec<_> = (0..16u64)
            .map(|seq| i64_batch((0..4i64).map(|i| (seq as i64) * 4 + i).collect(), seq))
            .collect();
        let prog = Arc::new(JqProgram::new(
            vec![
                Instr::new(Op::Comma, 3),
                Instr::new(Op::LoadInput, 0),
                Instr::new(Op::Ret, 0),
                Instr::new(Op::LoadInput, 0),
                Instr::new(Op::Ret, 0),
            ],
            Vec::new(),
            Vec::new(),
            EvalDialect::Jq2vl,
        ));
        let p_clone = Arc::clone(&prog);
        let graph = PipelineGraph::new()
            .with_operator_factory(Arc::new(move || Box::new(VmPushOp::new(&p_clone, 0))))
            .with_sink(Sink::Collect);
        let (par_out, _) = graph
            .execute(
                &BatchSliceSource::from_batches(&vm_batches),
                &exec,
                &NeverCancel,
                &NoopClock,
            )
            .unwrap();
        let (seq_out, _) = graph
            .execute(
                &BatchSliceSource::from_batches(&vm_batches),
                &InlineExecutor,
                &NeverCancel,
                &NoopClock,
            )
            .unwrap();
        let collect_vals = |bs: &[OwnedBatch]| -> Vec<ScalarValue> {
            bs.iter()
                .flat_map(|b| (0..b.len()).map(|r| b.columns[0].slice_row_scalar(r)))
                .collect()
        };
        assert_eq!(collect_vals(&par_out), collect_vals(&seq_out));
        for w in par_out.windows(2) {
            assert!(w[0].seq() < w[1].seq());
        }
    }

    #[test]
    fn dag_custom_artifact_and_csv_dynamic_filter_pushdown() {
        struct CountBuildSink(Arc<DynamicFilterSlot>);
        struct CountWorker(u64);
        impl WorkerSink for CountWorker {
            fn consume_borrowed(
                &mut self,
                batch: &VectorBatch<'_>,
                _: &SinkContext<'_>,
            ) -> Result<bool, EngineError> {
                self.0 += batch.len() as u64;
                Ok(false)
            }
            fn into_any(self: Box<Self>) -> Box<dyn Any + Send> {
                self
            }
        }
        impl PipelineSink for CountBuildSink {
            fn name(&self) -> &'static str {
                "CountBuild"
            }
            fn new_worker(
                &self,
                _: &[LogicalType],
                _: &SinkContext<'_>,
            ) -> Result<Box<dyn WorkerSink>, EngineError> {
                Ok(Box::new(CountWorker(0)))
            }
            fn finalize(
                &self,
                workers: Vec<Box<dyn WorkerSink>>,
                _: &[LogicalType],
                _: &SinkContext<'_>,
                _: &dyn Executor,
                _: &dyn CancelToken,
                _: &mut dyn BatchSink,
            ) -> Result<Option<StageArtifact>, EngineError> {
                let total: u64 = workers
                    .into_iter()
                    .filter_map(|w| w.into_any().downcast::<CountWorker>().ok())
                    .map(|w| w.0)
                    .sum();
                self.0
                    .publish(Arc::new(ColumnPredicate::single(ScanPredicate {
                        col: 0,
                        op: PredicateOp::Between {
                            lo: ScalarValue::Int64(10),
                            hi: ScalarValue::Int64(20),
                            lo_inclusive: true,
                            hi_inclusive: true,
                        },
                    })));
                Ok(Some(StageArtifact::Custom(Arc::new(total))))
            }
        }

        struct SlotFilteredSource {
            batches: Vec<OwnedBatch>,
            schema: [LogicalType; 1],
            slot: Arc<DynamicFilterSlot>,
            next: AtomicUsize,
        }
        impl MorselSource<'static> for SlotFilteredSource {
            type Morsel = Option<usize>;
            type WorkerState = Vec<u32>;
            fn schema(&self) -> &[LogicalType] {
                &self.schema
            }
            fn suggested_parallelism(&self) -> usize {
                1
            }
            fn claim_morsel(&self) -> Option<Self::Morsel> {
                let i = self.next.fetch_add(1, Ordering::Relaxed);
                (i < self.batches.len()).then_some(Some(i))
            }
            fn new_worker_state(&self) -> Self::WorkerState {
                Vec::new()
            }
            fn next_batch(
                &self,
                morsel: &mut Self::Morsel,
                sel: &mut Vec<u32>,
                out: &mut VectorBatch<'static>,
                _: &dyn CancelToken,
            ) -> Result<bool, crate::model::SourceError> {
                let Some(i) = morsel.take() else {
                    return Ok(false);
                };
                let mut b = self.batches[i].clone();
                if let Some(pred) = self.slot.snapshot() {
                    for p in pred.predicates() {
                        crate::model::columnar::eval_column_predicate(
                            &b.columns[p.col],
                            &p.op,
                            b.sel.as_deref(),
                            b.raw_len,
                            sel,
                        );
                        b.apply_selection(sel.clone());
                    }
                }
                *out = b;
                Ok(!out.is_empty())
            }
        }

        let dyn_slot = Arc::new(DynamicFilterSlot::new());
        let build_src = SlotFilteredSource {
            batches: vec![i64_batch(vec![10, 20], 0)],
            schema: [LogicalType::Int64],
            slot: Arc::new(DynamicFilterSlot::new()),
            next: AtomicUsize::new(0),
        };
        let probe_src = SlotFilteredSource {
            batches: vec![i64_batch(vec![5, 10, 15, 20, 25], 0)],
            schema: [LogicalType::Int64],
            slot: Arc::clone(&dyn_slot),
            next: AtomicUsize::new(0),
        };

        let mut g = PipelineGraph::empty(EngineConfig::default());
        let s_build = g.add_source_stage(
            0,
            Vec::new(),
            PipelineStage::new()
                .with_pipeline_sink(Arc::new(CountBuildSink(Arc::clone(&dyn_slot)))),
        );
        let s_probe = g.add_source_stage(1, vec![s_build], PipelineStage::new());
        let g = g.with_output_stage(s_probe);
        let (out, artifacts, _) = g
            .execute_dag(
                &[&build_src, &probe_src],
                &InlineExecutor,
                &NeverCancel,
                &NoopClock,
            )
            .unwrap();
        // Custom artifact of consumed upstream stage is released once its last consumer completes.
        assert!(artifacts.custom::<u64>(s_build).is_none());
        assert_eq!(dyn_slot.generation(), 1);
        assert_eq!(i64_col_vals(&out, 0), vec![10, 15, 20]);
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_limit_sink_preserves_batch_seq_order_and_resets_cleanly() {
        struct DelayedSeq0Source {
            schema: [LogicalType; 1],
            next: AtomicUsize,
            late_done: AtomicUsize,
        }
        impl MorselSource<'static> for DelayedSeq0Source {
            type Morsel = Option<u64>;
            type WorkerState = ();
            fn schema(&self) -> &[LogicalType] {
                &self.schema
            }
            fn suggested_parallelism(&self) -> usize {
                4
            }
            fn claim_morsel(&self) -> Option<Self::Morsel> {
                let seq = self.next.fetch_add(1, Ordering::Relaxed);
                (seq < 8).then_some(Some(seq as u64))
            }
            fn new_worker_state(&self) {}
            fn next_batch(
                &self,
                morsel: &mut Self::Morsel,
                _: &mut (),
                out: &mut VectorBatch<'static>,
                _: &dyn CancelToken,
            ) -> Result<bool, crate::model::SourceError> {
                let Some(seq) = morsel.take() else {
                    return Ok(false);
                };
                if seq == 0 {
                    // Let other workers reach LimitSink ahead of seq 0.
                    for _ in 0..10_000 {
                        if self.late_done.load(Ordering::Acquire) > 0 {
                            break;
                        }
                        core::hint::spin_loop();
                    }
                } else {
                    self.late_done.fetch_add(1, Ordering::Release);
                }
                let base = (seq as i64) * 10;
                *out = i64_batch((base..base + 5).collect(), seq);
                Ok(true)
            }
        }

        let exec = crate::host::ThreadPoolExecutor::new(4);
        let limit_sink = Arc::new(LimitSink::new(5));
        let (arena, filter) = ge_i64_filter(0, 0);
        let graph = PipelineGraph::new()
            .with_operator_factory(Arc::new(move || {
                Box::new(FilterOp::from_arena(
                    (*arena).clone(),
                    filter,
                    EvalDialect::Sql3vl,
                ))
            }))
            .with_pipeline_sink(Arc::clone(&limit_sink) as Arc<dyn PipelineSink>);

        for _ in 0..2 {
            let src = DelayedSeq0Source {
                schema: [LogicalType::Int64],
                next: AtomicUsize::new(0),
                late_done: AtomicUsize::new(0),
            };
            let (out, _) = graph
                .execute(&src, &exec, &NeverCancel, &NoopClock)
                .unwrap();
            assert_eq!(i64_col_vals(&out, 0), vec![0, 1, 2, 3, 4]);
        }
    }

    #[test]
    fn dag_spool_preserves_monotonic_order_tracks_spill_profile_and_validates_output_stage() {
        let spill_io = Arc::new(crate::host::MemSpillIo::new(4 << 20));
        // 1. Direct BatchSpool + MultiSpoolSource: spilled batches (0..k) and remaining
        //    in-memory batches (k..n) carry strictly monotonic BatchSeq with budget-tracked reads.
        let pool_sp = Arc::new(BudgetPool::new(4096, Some(Arc::clone(&spill_io) as _)));
        let mut spool = BatchSpool::new(vec![LogicalType::Int64], pool_sp.register_reservation(0));
        let spilled_cnt = AtomicU64::new(0);
        let mut next_val = 0i64;
        let mut n_batches = 0u64;
        while !spool.is_spilled() {
            // Deliberately pass duplicate input batch_seq=0 to prove BatchSpool assigns monotonic seqs.
            spool
                .push(
                    i64_batch((next_val..next_val + 128).collect(), 0),
                    Some(&spilled_cnt),
                )
                .unwrap();
            next_val += 128;
            n_batches += 1;
        }
        // Push one small trailing batch that remains in memory after the spill.
        spool
            .push(
                i64_batch((next_val..next_val + 4).collect(), 0),
                Some(&spilled_cnt),
            )
            .unwrap();
        next_val += 4;
        n_batches += 1;

        assert!(spool.is_spilled());
        assert!(!spool.in_memory.is_empty());
        assert!(spilled_cnt.load(Ordering::Relaxed) > 0);
        let acct: Arc<dyn BudgetAccount> = Arc::clone(&pool_sp) as Arc<dyn BudgetAccount>;
        let msrc = MultiSpoolSource::new(vec![&spool], acct);
        let mut seqs = Vec::new();
        let mut vals = Vec::new();
        while let Some(mut m) = msrc.claim_morsel() {
            let mut out = VectorBatch::new_with_schema(MorselSource::schema(&msrc), BATCH_SIZE);
            while msrc
                .next_batch(&mut m, &mut (), &mut out, &NeverCancel)
                .unwrap()
            {
                seqs.push(out.batch_seq);
                for r in 0..out.len() {
                    if let ScalarValue::Int64(v) = out.columns[0].slice_row_scalar(r) {
                        vals.push(v);
                    }
                }
            }
        }
        assert_eq!(seqs, (0..n_batches).collect::<Vec<_>>());
        assert_eq!(vals, (0..next_val).collect::<Vec<_>>());
        drop(spool);
        assert_eq!(pool_sp.used(), 0);

        // 2. End-to-end 2-stage DAG reports spool spill in QueryProfile and validates output_stage.
        let pool = Arc::new(BudgetPool::new(16 * 1024, Some(Arc::clone(&spill_io) as _)));
        let mut batches = Vec::new();
        for b_idx in 0..20u64 {
            let base = (b_idx as i64) * 32;
            let mut b = VectorBatch::new_with_schema(
                &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
                32,
            );
            for col in &mut b.columns {
                if let ColumnData::FlatI64(v) = &mut col.data {
                    v.extend(base..base + 32);
                }
            }
            b.raw_len = 32;
            b.batch_seq = b_idx;
            batches.push(b);
        }
        let src = BatchSliceSource::from_batches(&batches);
        let cfg = EngineConfig {
            budget_pool: Some(Arc::clone(&pool)),
            ..EngineConfig::default()
        };
        let mut g = PipelineGraph::empty(cfg.clone());
        let s0 = g.add_source_stage(
            0,
            Vec::new(),
            PipelineStage::new().with_sink(Sink::Sort(vec![SortKey::asc(0)])),
        );
        let mut pa = ExprArena::new();
        let pc0 = pa.col(ColId(0));
        let s1 = g.add_stage(
            vec![s0],
            PipelineStage::new().with_project_arena(Arc::new(pa), vec![pc0]),
        );
        let g = g.with_output_stage(s1);
        let (out, _, prof) = g
            .execute_dag(&[&src], &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert_eq!(i64_col_vals(&out, 0), (0..640i64).collect::<Vec<_>>());
        assert!(prof.ops.iter().any(|op| op.spilled_bytes > 0));
        assert_eq!(pool.used(), 0);

        let mut bad_g = PipelineGraph::empty(cfg);
        let _ = bad_g.add_source_stage(0, Vec::new(), PipelineStage::new());
        let bad_g = bad_g.with_output_stage(StageId(99));
        assert!(matches!(
            bad_g.execute_dag(&[&src], &InlineExecutor, &NeverCancel, &NoopClock),
            Err(EngineError::InvalidPlan(_))
        ));
    }

    #[test]
    fn limit_cutoff_still_flushes_coalesce_buffer_and_spool_spills_tracked_buffers() {
        let batches: Vec<_> = (0..4u64)
            .map(|seq| i64_batch(vec![(seq * 2) as i64, (seq * 2 + 1) as i64], seq))
            .collect();
        let src = BatchSliceSource::from_batches(&batches);
        let graph = PipelineGraph::new().with_sink(Sink::Custom(Arc::new(
            LimitSink::with_cutoff_seq(100, Arc::new(AtomicU64::new(2))),
        )));
        let (out, _) = graph
            .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), 6);

        // LIMIT 0 cancels before scanning any morsel, and batch_seq == u64::MAX is preserved.
        let max_arr = [i64_batch(vec![7, 8], u64::MAX)];
        let max_src = BatchSliceSource::from_batches(&max_arr);
        let (kept_max, _) = PipelineGraph::new()
            .with_sink(Sink::Limit(1))
            .execute(&max_src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert_eq!(kept_max.iter().map(VectorBatch::len).sum::<usize>(), 1);
        assert_eq!(
            kept_max[0].columns[0].slice_row_scalar(0),
            ScalarValue::Int64(7)
        );

        let (zero_out, zero_prof) = PipelineGraph::new()
            .with_sink(Sink::Limit(0))
            .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert!(zero_out.is_empty());
        assert_eq!(zero_prof.ops[0].batches, 0);

        let spill_io = Arc::new(crate::host::MemSpillIo::new(16 * 1024 * 1024));
        let pool = Arc::new(BudgetPool::new(512 * 1024, Some(spill_io)));
        let acct: Arc<dyn BudgetAccount> = Arc::clone(&pool) as Arc<dyn BudgetAccount>;
        let mut spool = BatchSpool::new(
            vec![LogicalType::Utf8],
            pool.register_reservation(64 * 1024),
        );
        let spilled = AtomicU64::new(0);
        let big = vec![b'x'; 4096];
        for _ in 0..5 {
            let mut bufs = crate::model::columnar::BufferBackingList::Empty;
            let mut views = Vec::with_capacity(32);
            let mut payload = Vec::with_capacity(32 * big.len());
            for _ in 0..32 {
                payload.extend_from_slice(&big);
            }
            let bk =
                crate::model::columnar::BufferBacking::from_vec_with_budget(payload, Some(&acct))
                    .expect("tracked buffer fits after spool flushes");
            let bi = bufs.push(bk);
            for i in 0..32 {
                views.push(StringView::new_outline(&big, bi, (i * big.len()) as u32));
            }
            let b = OwnedBatch {
                columns: vec![crate::model::columnar::ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: bufs,
                    },
                )],
                sel: None,
                raw_len: 32,
                batch_seq: 0,
                batch_sub_seq: 0,
                outlier_mask: None,
                outlier_rows: None,
            };
            spool.push(b, Some(&spilled)).unwrap();
        }
        assert!(spool.is_spilled() && spilled.load(Ordering::Relaxed) > 0);
        drop(spool);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn sink_topk_single_worker_finalize_reuses_worker_collector_over_half_budget() {
        // 8 Int64 columns (64 B/row + 4 B heap = 68 B/row) with limit = 64 -> 4,352 B in worker 0,
        // exceeding 50% of the 6 KiB budget so cloning into a fresh merged collector would OOM.
        let ncols = 8usize;
        let nrows = 96usize;
        let k = 64usize;
        let schema = vec![LogicalType::Int64; ncols];
        let mut batch = VectorBatch::new_with_schema(&schema, nrows);
        for (c, col) in batch.columns.iter_mut().enumerate() {
            if let ColumnData::FlatI64(v) = &mut col.data {
                for r in 0..nrows {
                    let key = (nrows - 1 - r) as i64;
                    v.push(if c == 0 { key } else { key * 10 + c as i64 });
                }
            }
        }
        batch.raw_len = nrows;
        let batches = [batch];
        let src = BatchSliceSource::from_batches(&batches);

        let budget_limit = 6 * 1024usize;
        let expected_worker_bytes = k * (ncols * 8 + 4);
        assert!(expected_worker_bytes > budget_limit / 2);
        assert!(expected_worker_bytes * 2 > budget_limit);

        let pool = Arc::new(BudgetPool::new(budget_limit, None));
        let graph = PipelineGraph::new()
            .with_budget(Arc::clone(&pool))
            .with_sink(Sink::TopK {
                keys: vec![SortKey::asc(0)],
                limit: k,
            });
        let (out, _) = graph
            .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap();
        assert!(pool.peak() > budget_limit / 2);
        assert!(pool.peak() <= budget_limit);
        assert_eq!(pool.used(), 0);
        assert_eq!(
            i64_pair_vals(&out),
            (0..k as i64).map(|i| (i, i * 10 + 1)).collect::<Vec<_>>()
        );
    }

    #[test]
    fn sink_topk_multi_worker_finalize_empty_worker0_and_largest_base_over_half_budget() {
        let (ncols, nrows, k) = (8usize, 96usize, 64usize);
        let schema = vec![LogicalType::Int64; ncols];
        let make_batch = |keys_in: &[i64]| -> OwnedBatch {
            let cols = (0..ncols)
                .map(|c| {
                    ColumnVector::new(
                        LogicalType::Int64,
                        ColumnData::FlatI64(
                            keys_in
                                .iter()
                                .map(|&key| if c == 0 { key } else { key * 10 + c as i64 })
                                .collect(),
                        ),
                    )
                })
                .collect();
            VectorBatch::dense(cols, keys_in.len(), 0)
        };

        let budget_limit = 6 * 1024usize;
        let expected_worker_bytes = k * (ncols * 8 + 4);
        assert!(expected_worker_bytes > budget_limit / 2);
        assert!(expected_worker_bytes * 2 > budget_limit);

        let sink = Sink::TopK {
            keys: vec![SortKey::asc(0)],
            limit: k,
        };
        let big_keys: Vec<i64> = (0..nrows as i64).rev().collect();
        let big_batch = make_batch(&big_keys);

        // 1. Worker 0 is empty while worker 1 holds >50% of the tight budget:
        //    `finalize` picks the largest worker as base and succeeds with zero OOM.
        let (out1, peak1) = run_topk_workers(
            &sink,
            &schema,
            budget_limit,
            &[None, Some(&big_batch)],
            None,
        );
        assert!(peak1 > budget_limit / 2);
        assert_eq!(
            i64_pair_vals(&out1),
            (0..k as i64).map(|i| (i, i * 10 + 1)).collect::<Vec<_>>()
        );

        // 2. Worker 0 has a small non-empty heap (2 rows) while worker 1 holds >50% of budget
        //    and worker 2 is empty: selecting worker 1 as base avoids copying >50% into worker 0.
        let small_batch = make_batch(&[-2, -1]);
        let (out2, peak2) = run_topk_workers(
            &sink,
            &schema,
            budget_limit,
            &[Some(&small_batch), Some(&big_batch), None],
            None,
        );
        assert!(peak2 > budget_limit / 2);
        assert_eq!(
            i64_pair_vals(&out2),
            (-2..(k as i64 - 2))
                .map(|i| (i, i * 10 + 1))
                .collect::<Vec<_>>()
        );
    }

    #[test]
    fn sink_topk_finalize_shrinks_source_slack_under_tight_budget() {
        // 32 Int64 columns -> 260 B/row (256 B cols + 4 B heap slot).
        let ncols = 32usize;
        let schema = vec![LogicalType::Int64; ncols];
        let make_batch = |start: i64, count: usize| -> OwnedBatch {
            let cols = (0..ncols)
                .map(|c| {
                    ColumnVector::new(
                        LogicalType::Int64,
                        ColumnData::FlatI64(
                            (0..count)
                                .map(|r| {
                                    let key = start + (count - 1 - r) as i64;
                                    if c == 0 { key } else { key + c as i64 }
                                })
                                .collect(),
                        ),
                    )
                })
                .collect();
            VectorBatch::dense(cols, count, 0)
        };
        let limit = 160 * 1024usize;
        let sink = Sink::TopK {
            keys: vec![SortKey::asc(0)],
            limit: 500,
        };

        // 1. Two workers under a 160 KiB tight budget: shrinking worker 1's slack before merging
        //    makes `finalize` succeed cleanly.
        let (b0, b1) = (make_batch(1000, 236), make_batch(0, 170));
        let (out1, _) = run_topk_workers(
            &sink,
            &schema,
            limit,
            &[Some(&b0), Some(&b1)],
            Some(120 * 1024),
        );
        assert_eq!(
            i64_col_vals(&out1, 0),
            (0..170).chain(1000..1236).collect::<Vec<_>>()
        );

        // 2. Three workers under a 160 KiB tight budget: shrinking all non-base `parts` before the
        //    merge loop frees worker 2's 20,160 B slack upfront so `finalize` succeeds cleanly.
        let (c0, c1, c2) = (
            make_batch(2000, 236),
            make_batch(1000, 156),
            make_batch(0, 80),
        );
        let (out2, _) = run_topk_workers(
            &sink,
            &schema,
            limit,
            &[Some(&c0), Some(&c1), Some(&c2)],
            Some(140 * 1024),
        );
        assert_eq!(
            i64_col_vals(&out2, 0),
            (0..80)
                .chain(1000..1156)
                .chain(2000..2236)
                .collect::<Vec<_>>()
        );
    }

    #[cfg(feature = "std")]
    #[test]
    fn pipeline_nested_thread_pool_active_workers_lt_workers_no_deadlock() {
        use crate::host::ThreadPoolExecutor;
        use core::sync::atomic::AtomicBool;

        let batches: Vec<OwnedBatch> = (0u64..40)
            .map(|seq| i64_batch(vec![seq as i64], seq))
            .collect();

        let pool = ThreadPoolExecutor::new(4);
        let ok = Arc::new(AtomicBool::new(false));
        let ok2 = Arc::clone(&ok);
        pool.run_parallel(2, &|wid, _| {
            if wid != 0 {
                return;
            }
            let src = BatchSliceSource::from_batches(&batches);
            let (out, _) = PipelineGraph::new()
                .with_sink(Sink::Collect)
                .execute(&src, &pool, &NeverCancel, &NoopClock)
                .unwrap();
            assert_eq!(i64_col_vals(&out, 0), (0i64..40).collect::<Vec<_>>());
            ok2.store(true, Ordering::Release);
        });
        assert!(ok.load(Ordering::Acquire));
    }
}
