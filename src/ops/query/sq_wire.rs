//! Thin `sq` engine bridge wiring [`CompiledSq`] onto the unified vectorized [`PlanArena`]
//! (`PipelineGraph`), unified `JqSession` VM (`EvalDialect::Sq`, zero-copy `TreeTape` +
//! `TreeFacts`, multi-doc YAML iteration, streaming batch-driven input & output), and lossless
//! CST [`EditSession`] (delegated to [`super::sq_update`]).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::{vec, vec::Vec};

use crate::engine::auto::{PegLimits, RegexCache};
use crate::engine::vm::{
    DEFAULT_MAX_STEPS, JqRunConfig, JqRuntimeHooks, JqSession, SqHostHook, ValueHandle, ValueTag,
    VmConstWatermark, VmStore, handle_to_scalar, handle_to_scalar_checked,
};
use crate::engine::{BatchSink, EngineError, PipelineGraph, QueryProfile};
use crate::host::{CancelToken, Clock, Executor, InlineExecutor, NeverCancel, NoopClock};
use crate::ir::{
    CmpMode, FrameBound, FrameExclude, FrameKind, NullTreatment, Op, SortKey, WindowFrame,
    WindowOp, WindowSpec,
};
use crate::lang::sq::update::{UpdateIntent, validate_and_order_intents};
use crate::lang::sq::{
    CompiledSq, SqCompileOptions, SqTableSchema, SqWarning, compile_sq_with_options,
};
#[cfg(feature = "cst")]
use crate::lang::sq::{SqProgramMode, SqWrapMode};
#[cfg(feature = "cst")]
use crate::model::LineIndex;
use crate::model::columnar::{BATCH_SIZE, ColumnVector, LogicalType, OwnedBatch, ScalarValue};
use crate::model::{TreeTape, format::FormatId};
#[cfg(all(feature = "cst", feature = "fmt-json"))]
use crate::ops::edit::fast_json::{
    SurgicalJsonTapeEdit, decode_json_utf8, format_verified_json_scalar,
    try_apply_surgical_json_tape_edits,
};
#[cfg(feature = "cst")]
use crate::ops::edit::{CommitResult, EditOptions, EditSession};

use super::embed::{CachedPegRunner, RegistryEmbedHook};
use super::jq_wire::{batch_row_handle, default_json_parse_hook, intern_col_keys};
use super::sources::TableSource;
use super::sq_update::{apply_intent_in_memory, collect_existing_keys_scalar, record_intent};
#[cfg(feature = "cst")]
use super::sq_update::{apply_validated_intents, collect_existing_keys_for_intents};
use super::{
    QueryEngine, QueryError, QueryPlan, QueryStreamResult, scalars_to_column, single_col_batch,
};

/// Result of executing a `sq` query on [`QueryEngine`].
#[derive(Debug, Clone)]
pub struct SqQueryResult {
    /// Emitted values (top-level `absent` emits nothing).
    pub values: Vec<ScalarValue>,
    /// `true` when execution ran through the vectorized [`crate::ir::PlanArena`] pipeline.
    pub used_relational_plan: bool,
    /// `true` when execution ran directly on `JqVm` bytecode.
    pub used_vm_bytecode: bool,
    /// Non-fatal compiler warnings.
    pub warnings: Vec<SqWarning>,
}

pub use crate::model::diag::{SqCheckResult, SqFinding, SqLoc, SqSeverity};

/// Execution options for `sq` queries, checks, and document updates.
#[derive(Clone)]
pub struct SqRunOptions<'a> {
    /// Compiler options (module loader, search paths, shadowing policy, wrap mode).
    pub compile: SqCompileOptions<'a>,
    /// Maximum evaluation steps (default `10_000_000`).
    pub max_steps: u64,
    /// Maximum function/closure recursion depth (default `256`).
    pub max_call_depth: usize,
    /// Maximum memory footprint in bytes (default `64 MiB`).
    pub max_mem_bytes: usize,
    /// Streamed sequence items exposed via `inputs` (without requiring `-s`).
    pub extra_inputs: Vec<ScalarValue>,
    /// Optional explicit clock for `uuid_v7` / timestamps.
    pub clock: Option<&'a dyn Clock>,
    /// Optional per-run RNG seed mixed into `uuid_v4`/`uuid_v7` generation.
    pub uuid_seed: u64,
    /// Optional cooperative cancellation token.
    pub cancel: Option<&'a dyn CancelToken>,
    /// Optional parallel [`Executor`] used for vectorized [`crate::ir::PlanArena`] fast paths.
    pub executor: Option<&'a dyn Executor>,
}

impl<'a> SqRunOptions<'a> {
    /// Sets the [`Executor`] used for vectorized relational plan execution.
    #[must_use]
    pub fn with_executor(mut self, executor: &'a dyn Executor) -> Self {
        self.executor = Some(executor);
        self
    }
}

impl Default for SqRunOptions<'_> {
    fn default() -> Self {
        Self {
            compile: SqCompileOptions::default(),
            max_steps: DEFAULT_MAX_STEPS,
            max_call_depth: 256,
            max_mem_bytes: 64 * 1024 * 1024,
            extra_inputs: Vec::new(),
            clock: None,
            uuid_seed: 0,
            cancel: None,
            executor: None,
        }
    }
}

#[cfg(feature = "cst")]
#[inline]
fn fmt_err(e: impl core::fmt::Display) -> String {
    alloc::format!("{e}")
}

#[cfg(feature = "cst")]
#[inline]
fn sq_rt_err(ctx: &str, e: impl core::fmt::Display) -> QueryError {
    QueryError::SqRuntime(alloc::format!("{ctx}: {e}"))
}

#[inline]
fn sq_run_cfg(opts: &SqRunOptions<'_>) -> JqRunConfig {
    JqRunConfig {
        max_steps: opts.max_steps.max(1),
        max_mem_bytes: opts.max_mem_bytes,
        max_call_depth: opts.max_call_depth.max(4),
        ..JqRunConfig::default()
    }
}

#[inline]
fn sq_scalar_limits(opts: &SqRunOptions<'_>, floor_1mib: bool) -> (usize, usize) {
    let mem = if floor_1mib {
        opts.max_mem_bytes.max(1024 * 1024)
    } else if opts.max_mem_bytes == 0 {
        64 * 1024 * 1024
    } else {
        opts.max_mem_bytes
    };
    (mem, opts.max_steps.min(4_000_000) as usize)
}

pub(super) fn batches_to_scalars(
    batches: &[OwnedBatch],
    col_names: Option<&[String]>,
    omit_absent: bool,
    force_struct: bool,
) -> Vec<ScalarValue> {
    let mut out = Vec::new();
    for b in batches {
        let single = !force_struct
            && b.columns.len() == 1
            && col_names.is_none_or(|ns| ns.first().map(String::as_str) == Some("value"));
        for r in 0..b.len() {
            let p = b.sel.as_ref().map_or(r, |s| s[r] as usize);
            if single {
                let sv = b.columns[0].slice_row_typed_scalar(p);
                if !(omit_absent && matches!(sv, ScalarValue::Absent)) {
                    out.push(sv);
                }
                continue;
            }
            out.push(ScalarValue::Struct(
                b.columns
                    .iter()
                    .enumerate()
                    .filter_map(|(ci, c)| {
                        let sv = c.slice_row_typed_scalar(p);
                        (!(omit_absent && matches!(sv, ScalarValue::Absent))).then(|| {
                            let k = col_names
                                .and_then(|ns| ns.get(ci))
                                .cloned()
                                .unwrap_or_else(|| alloc::format!("col_{ci}"));
                            (k.into_boxed_str(), sv)
                        })
                    })
                    .collect(),
            ));
        }
    }
    out
}

/// Streams batches from `src` directly into `store` as an array of row objects without
/// materializing intermediate `Vec<OwnedBatch>` + `Vec<ScalarValue>` copies.
fn stream_table_source_to_handle(
    engine: &QueryEngine,
    src: &dyn TableSource,
    store: &mut VmStore<'_>,
    max_mem_bytes: usize,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<ValueHandle, QueryError> {
    let names: Vec<_> = src
        .table_schema()
        .columns
        .iter()
        .map(|c| c.name.clone())
        .collect();
    let col_keys = intern_col_keys(&names, names.len(), store);
    let budget = super::exec::resolve_budget(engine);
    let ms = src.open_source(
        None,
        &[],
        None,
        Some(Arc::clone(&budget) as Arc<dyn crate::model::columnar::BudgetAccount>),
        exec,
        cancel,
    )?;

    struct StoreRowSink<'a, 'src> {
        store: &'a mut VmStore<'src>,
        col_keys: &'a [ValueHandle],
        rows: Vec<ValueHandle>,
        max_mem_bytes: usize,
        cancel: &'a dyn CancelToken,
    }
    impl BatchSink for StoreRowSink<'_, '_> {
        fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
            self.rows.reserve(batch.len());
            for r in 0..batch.len() {
                if (r & 0xFF) == 0 && self.cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                self.rows
                    .push(batch_row_handle(&batch, r, true, self.col_keys, self.store));
            }
            if self.cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            if self.max_mem_bytes > 0 && self.store.scratch_bytes() > self.max_mem_bytes {
                return Err(EngineError::OutOfMemory);
            }
            Ok(())
        }
    }

    let mut sink = StoreRowSink {
        store,
        col_keys: &col_keys,
        rows: Vec::with_capacity(src.row_count_hint().unwrap_or(0).min(65_536)),
        max_mem_bytes,
        cancel,
    };
    let mut graph = PipelineGraph::empty(crate::engine::EngineConfig {
        budget_pool: Some(budget),
        ..engine.options_ref().engine.clone()
    });
    let sid = graph.add_source_stage(
        0,
        Vec::new(),
        crate::engine::PipelineStage::new().with_sink(crate::engine::Sink::Collect),
    );
    graph.with_output_stage(sid).execute_dag_into_sink(
        &[ms.as_ref()],
        exec,
        cancel,
        &NoopClock,
        &mut sink,
    )?;
    let rows = sink.rows;
    Ok(store.alloc_array(rows))
}

// ---------------------------------------------------------------------------
// Thin QueryEngine `sq` entry points
// ---------------------------------------------------------------------------

impl QueryEngine {
    /// Compiles a `sq` program against the tables currently registered on this [`QueryEngine`].
    pub fn compile_sq(&self, src: &str) -> Result<CompiledSq, QueryError> {
        self.compile_sq_with_options(src, &SqCompileOptions::default())
    }

    /// Compiles a `sq` program with explicit [`SqCompileOptions`], automatically populating
    /// relational `table_schemas` from this engine's registered sources.
    pub fn compile_sq_with_options(
        &self,
        src: &str,
        opts: &SqCompileOptions<'_>,
    ) -> Result<CompiledSq, QueryError> {
        let mut eff = opts.clone();
        let to_sq = |tbl: &dyn TableSource| {
            SqTableSchema::from_pairs(
                tbl.table_schema()
                    .columns
                    .iter()
                    .map(|c| (c.name.clone(), c.logical_type.clone())),
            )
        };
        if let Some(prim) = &self.primary {
            let sc = to_sq(prim.as_ref());
            for alias in ["input", "inputs"] {
                eff.table_schemas
                    .entry(String::from(alias))
                    .or_insert_with(|| sc.clone());
            }
        }
        for (name, tbl) in &self.tables {
            eff.table_schemas
                .entry(name.clone())
                .or_insert_with(|| to_sq(tbl.as_ref()));
        }
        compile_sq_with_options(src, &eff).map_err(QueryError::Sq)
    }

    /// Optimizes a lowered `sq` relational [`crate::ir::PlanArena`] into a runnable [`QueryPlan`].
    #[doc(hidden)]
    pub fn build_sq_query_plan(&self, plan: crate::ir::PlanArena) -> Result<QueryPlan, QueryError> {
        let (output_names, output_schema) = plan
            .root()
            .and_then(|rid| plan.node(rid))
            .map(|n| (n.output_names.clone(), n.output_schema.clone()))
            .unwrap_or_default();
        let (_, opt_cfg) = self.build_catalog_and_opt_cfg();
        let optimized = crate::engine::opt::optimize_plan(plan.clone(), &opt_cfg)?;
        Ok(QueryPlan {
            logical_plan: plan,
            optimized,
            output_names,
            output_schema,
            param_names: Vec::new(),
        })
    }

    /// Returns `true` when `compiled` can run on a reusable read-only [`JqSession`] without
    /// per-document CST metadata, edit intent buffers, embeds, or external `$sources`/`$args`.
    pub fn can_use_fast_sq_session(compiled: &CompiledSq) -> bool {
        let Some(prog) = (!compiled.uses_facts)
            .then_some(compiled.bytecode.as_ref())
            .flatten()
        else {
            return false;
        };
        !prog.globals.iter().any(|g| g == "sources" || g == "args")
            && !prog.code.iter().any(|ins| {
                ins.op == Op::Embed
                    || matches!(
                        prog.builtin_name(*ins),
                        Some(
                            "__sq_eval_window"
                                | "__sq_emit_intent"
                                | "__sq_begin_doc_update"
                                | "__sq_finish_doc_update"
                                | "__sq_finding"
                                | "__sq_check_tree_for"
                                | "loc"
                                | "raw"
                                | "source_format"
                        )
                    )
            })
    }

    /// Constructs a reusable read-only [`SqHostHook`] carrying regex/PEG caches, step budget, and
    /// vectorized window evaluation (with zero CST edit or finding-sink state).
    pub fn new_sq_eval_host(max_steps: u64) -> Box<dyn SqHostHook> {
        Box::new(SqDocHost::eval_only(max_steps))
    }

    #[allow(clippy::too_many_arguments)]
    fn stream_sq_session(
        &self,
        sess: &mut JqSession<'_>,
        input: ValueHandle,
        store: &mut VmStore<'_>,
        hooks: &mut JqRuntimeHooks<'_>,
        opts: &SqRunOptions<'_>,
        chunk_yield: usize,
        floor_1mib: bool,
        mut on_val: impl FnMut(ScalarValue) -> Result<(), QueryError>,
    ) -> Result<(), QueryError> {
        let (mem_lim, work_lim) = sq_scalar_limits(opts, floor_1mib);
        let (mut emitted, mut stop_err) = (0usize, None);
        let oc = self.eval_jq_stream(
            sess,
            input,
            store,
            sq_run_cfg(opts),
            hooks,
            chunk_yield,
            |vh, s| {
                if vh.tag() == ValueTag::Absent {
                    return Ok(());
                }
                let rem = if floor_1mib {
                    mem_lim
                } else {
                    mem_lim
                        .saturating_sub(emitted.saturating_mul(core::mem::size_of::<ScalarValue>()))
                };
                let res = handle_to_scalar_checked(vh, s, rem, work_lim, opts.cancel)
                    .map_err(QueryError::SqRuntime)
                    .and_then(|sv| {
                        emitted += 1;
                        on_val(sv)
                    });
                if let Err(e) = res {
                    stop_err = Some(e);
                    return Err(crate::model::write::WriteError::UnsupportedValue("sq stop"));
                }
                Ok(())
            },
        );
        if let Some(err) = stop_err {
            return Err(err);
        }
        oc.error.map_or(Ok(()), |e| {
            if e.kind == crate::engine::vm::JqEvalErrorKind::NestedSqInputs {
                Err(QueryError::NestedSqInputs)
            } else {
                Err(QueryError::SqRuntime(e.message))
            }
        })
    }

    /// Evaluates one `sq` input inside a caller-reused [`JqSession`], [`VmStore`], and
    /// [`SqHostHook`], enforcing output materialization memory and work limits.
    pub fn eval_sq_in_session(
        &self,
        sess: &mut JqSession<'_>,
        input: ValueHandle,
        extra: Vec<ValueHandle>,
        store: &mut VmStore<'_>,
        host: &mut dyn SqHostHook,
        opts: &SqRunOptions<'_>,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        let mut hooks = JqRuntimeHooks {
            extra_inputs: if extra.is_empty() { vec![input] } else { extra },
            clock: opts.clock,
            uuid_seed: opts.uuid_seed,
            cancel: opts.cancel,
            json_parse: default_json_parse_hook(),
            sq_host: Some(host),
            ..JqRuntimeHooks::default()
        };
        let mut vals = Vec::new();
        self.stream_sq_session(sess, input, store, &mut hooks, opts, 64, false, |sv| {
            vals.push(sv);
            Ok(())
        })?;
        Ok(vals)
    }

    /// Evaluates a `sq` program pulling `inputs` lazily from `next_input` and streaming emitted
    /// values into `on_val` in bounded memory.
    #[allow(clippy::too_many_arguments)]
    pub fn eval_sq_stream_with_inputs(
        &self,
        sess: &mut JqSession<'_>,
        input: ValueHandle,
        next_input: &mut dyn crate::engine::vm::JqInputSource,
        store: &mut VmStore<'_>,
        host: &mut dyn SqHostHook,
        opts: &SqRunOptions<'_>,
        on_val: impl FnMut(ScalarValue) -> Result<(), QueryError>,
    ) -> Result<(), QueryError> {
        let mut hooks = JqRuntimeHooks {
            next_input: Some(next_input),
            clock: opts.clock,
            uuid_seed: opts.uuid_seed,
            cancel: opts.cancel,
            json_parse: default_json_parse_hook(),
            sq_host: Some(host),
            ..JqRuntimeHooks::default()
        };
        self.stream_sq_session(sess, input, store, &mut hooks, opts, 64, true, on_val)
    }

    fn primary_to_handle(
        &self,
        store: &mut VmStore<'_>,
        opts: &SqRunOptions<'_>,
    ) -> Result<ValueHandle, QueryError> {
        match &self.primary {
            Some(p) => stream_table_source_to_handle(
                self,
                p.as_ref(),
                store,
                opts.max_mem_bytes,
                opts.executor.unwrap_or(&InlineExecutor),
                opts.cancel.unwrap_or(&NeverCancel),
            ),
            None => Ok(ValueHandle::NULL),
        }
    }

    /// Compiles and executes a `sq` query over this [`QueryEngine`]'s registered sources.
    pub fn query_sq(&self, src: &str) -> Result<SqQueryResult, QueryError> {
        self.query_sq_with_options(src, &SqRunOptions::default())
    }

    /// Compiles and executes a `sq` query with explicit [`SqRunOptions`].
    pub fn query_sq_with_options(
        &self,
        src: &str,
        opts: &SqRunOptions<'_>,
    ) -> Result<SqQueryResult, QueryError> {
        let compiled = self.compile_sq_with_options(src, &opts.compile)?;
        if let Some(plan) = compiled.plan.clone()
            && (self.primary.is_some() || !self.tables.is_empty())
        {
            let qp = self.build_sq_query_plan(plan)?;
            let res = self.execute(
                &qp,
                opts.executor.unwrap_or(&InlineExecutor),
                opts.cancel.unwrap_or(&NeverCancel),
                opts.clock.unwrap_or(&NoopClock),
            )?;
            return Ok(SqQueryResult {
                values: batches_to_scalars(
                    &res.batches,
                    Some(&qp.output_names),
                    true,
                    !compiled.is_scalar_yield,
                ),
                used_relational_plan: true,
                used_vm_bytecode: false,
                warnings: compiled.warnings,
            });
        }
        let mut store = Box::new(VmStore::new(b""));
        let input_h = self.primary_to_handle(&mut store, opts)?;
        let mut host = Box::new(SqDocHost::with_edit(opts.max_steps));
        self.run_vm_sq(&compiled, input_h, &mut store, &mut *host, opts, 0, 0)
    }

    /// Compiles and executes a `sq` query over this [`QueryEngine`]'s registered sources,
    /// streaming output batches directly into `sink` without buffering the full result in RAM.
    pub fn query_sq_into_sink(
        &self,
        src: &str,
        opts: &SqRunOptions<'_>,
        sink: &mut dyn BatchSink,
    ) -> Result<QueryStreamResult, QueryError> {
        let compiled = self.compile_sq_with_options(src, &opts.compile)?;
        let (exec, cancel, clock) = (
            opts.executor.unwrap_or(&InlineExecutor),
            opts.cancel.unwrap_or(&NeverCancel),
            opts.clock.unwrap_or(&NoopClock),
        );
        if let Some(plan) = compiled.plan.clone()
            && (self.primary.is_some() || !self.tables.is_empty())
        {
            return self.execute_into_sink(
                &self.build_sq_query_plan(plan)?,
                exec,
                cancel,
                clock,
                sink,
            );
        }
        let t0 = clock.now_ns();
        let mut store = Box::new(VmStore::new(b""));
        let input_h = self.primary_to_handle(&mut store, opts)?;
        let mut host = Box::new(SqDocHost::with_edit(opts.max_steps));
        let (mut buf, mut seq) = (Vec::with_capacity(BATCH_SIZE.min(256)), 0u64);
        let mut flush = |buf: &mut Vec<ScalarValue>| -> Result<(), QueryError> {
            for mut b in single_col_batch(LogicalType::Variant, buf)? {
                b.batch_seq = seq;
                seq += 1;
                sink.push_batch(b)?;
            }
            buf.clear();
            Ok(())
        };
        self.run_vm_sq_stream(
            &compiled,
            input_h,
            &mut store,
            &mut *host,
            None,
            opts,
            0,
            0,
            |sv| {
                buf.push(sv);
                if buf.len() >= BATCH_SIZE {
                    flush(&mut buf)?;
                }
                Ok(())
            },
        )?;
        if !buf.is_empty() {
            flush(&mut buf)?;
        }
        sink.finish()?;
        Ok(QueryStreamResult {
            column_names: vec![String::from("value")],
            schema: vec![LogicalType::Variant],
            profile: QueryProfile {
                ops: Vec::new(),
                total_ns: clock.now_ns().saturating_sub(t0),
            },
        })
    }

    /// Evaluates a `sq` query directly against an in-memory [`ScalarValue`] document.
    pub fn query_sq_value(
        &self,
        src: &str,
        input: ScalarValue,
        opts: &SqRunOptions<'_>,
    ) -> Result<SqQueryResult, QueryError> {
        let compiled = self.compile_sq_with_options(src, &opts.compile)?;
        self.eval_compiled_sq_value(&compiled, input, opts)
    }

    /// Evaluates a pre-compiled [`CompiledSq`] against an in-memory [`ScalarValue`] document.
    pub fn eval_compiled_sq_value(
        &self,
        compiled: &CompiledSq,
        input: ScalarValue,
        opts: &SqRunOptions<'_>,
    ) -> Result<SqQueryResult, QueryError> {
        self.eval_compiled_sq_scalar_at_depth(compiled, input, opts, 0)
    }

    /// Evaluates a pre-compiled [`CompiledSq`] directly against a borrowed [`TreeTape`] and its
    /// underlying UTF-8 source bytes without reparsing or materializing the document.
    pub fn eval_compiled_sq_tape(
        &self,
        compiled: &CompiledSq,
        src: &[u8],
        tape: &TreeTape<'_>,
        format: FormatId,
        opts: &SqRunOptions<'_>,
    ) -> Result<SqQueryResult, QueryError> {
        let mut store = VmStore::new(src);
        let tid = store.attach_tape(tape);
        let mut host = SqDocHost::with_edit(opts.max_steps);
        #[cfg(feature = "cst")]
        {
            let file = (!opts.compile.file_name.is_empty()).then_some(opts.compile.file_name);
            host = host.with_doc(src, format, file);
        }
        #[cfg(not(feature = "cst"))]
        let _ = format;
        self.run_vm_sq(
            compiled,
            ValueHandle::from_tree_node(tid, 0),
            &mut store,
            &mut host,
            opts,
            0,
            0,
        )
    }

    #[cfg(feature = "cst")]
    #[allow(clippy::too_many_arguments)]
    fn eval_tape_with_facts(
        &self,
        compiled: &CompiledSq,
        (bytes, format): (&[u8], FormatId),
        tape: &TreeTape<'_>,
        facts: Option<&crate::model::facts::TreeFacts>,
        opts: &SqRunOptions<'_>,
        collect_findings: bool,
        doc_index: i64,
    ) -> Result<(SqQueryResult, Vec<SqFinding>, Vec<UpdateIntent>), QueryError> {
        let mut store = VmStore::new(bytes);
        let tid = store.attach_tape_with_facts(tape, facts);
        let file = (!opts.compile.file_name.is_empty()).then_some(opts.compile.file_name);
        let mut host = SqDocHost::with_edit(opts.max_steps).with_doc(bytes, format, file);
        if collect_findings {
            host.findings = Some(Vec::new());
        }
        let res = self.run_vm_sq(
            compiled,
            ValueHandle::from_tree_node(tid, 0),
            &mut store,
            &mut host,
            opts,
            0,
            doc_index,
        )?;
        Ok((
            res,
            host.findings.unwrap_or_default(),
            host.intents.unwrap_or_default(),
        ))
    }

    #[cfg(feature = "cst")]
    fn eval_doc_with_facts(
        &self,
        compiled: &CompiledSq,
        bytes: &[u8],
        format: FormatId,
        opts: &SqRunOptions<'_>,
        collect_findings: bool,
    ) -> Result<(SqQueryResult, Vec<SqFinding>), QueryError> {
        let eval = |src: &[u8],
                    tape: &TreeTape<'_>,
                    facts: Option<&crate::model::facts::TreeFacts>,
                    idx: i64| {
            let (r, f, _) = self.eval_tape_with_facts(
                compiled,
                (src, format),
                tape,
                facts,
                opts,
                collect_findings,
                idx,
            )?;
            Ok((r, f))
        };
        #[cfg(feature = "fmt-json")]
        if format == FormatId::Json {
            let (src, _) =
                decode_json_utf8(bytes).map_err(|e| sq_rt_err("document parse error", e))?;
            let tape = crate::formats::json::build(src.as_ref())
                .map_err(|e| sq_rt_err("document parse error", e))?;
            return eval(src.as_ref(), &tape, None, 0);
        }
        #[cfg(feature = "fmt-markdown")]
        if format == FormatId::Markdown {
            let ro = crate::formats::dispatch::ReadOptions {
                preserve_facts: true,
                ..Default::default()
            };
            let mut out = None;
            crate::formats::dispatch::with_doc_tape::<(), crate::model::SourceError>(
                bytes,
                format,
                &ro,
                |tape, facts| {
                    out = Some(eval(bytes, tape, facts, 0));
                    Ok(())
                },
            )
            .map_err(|e| sq_rt_err("document parse error", e))?;
            return out.unwrap();
        }
        let session = EditSession::parse_encoded(bytes, None, format)
            .map_err(|e| sq_rt_err("document parse error", e))?;
        #[cfg(feature = "fmt-yaml")]
        if format == FormatId::Yaml {
            let tree = session.tree();
            let doc_count = crate::formats::yaml::cst::document_nodes(tree).len();
            if doc_count > 1 {
                let src = tree.source().as_bytes();
                let (mut vals, mut fnds) = (Vec::new(), Vec::new());
                for doc_idx in 0..doc_count {
                    if opts.cancel.is_some_and(CancelToken::is_cancelled) {
                        return Err(QueryError::Engine(EngineError::Cancelled));
                    }
                    let (tape, facts, _) = crate::formats::yaml::cst::project_yaml_document_tape(
                        tree,
                        doc_idx,
                        crate::formats::yaml::cst::DuplicateKeyPolicy::Last,
                    )
                    .map_err(|e| sq_rt_err("tape projection error", e))?;
                    let (r, f) = eval(src, &tape, facts.as_ref(), doc_idx as i64)?;
                    vals.extend(r.values);
                    fnds.extend(f);
                }
                return Ok((
                    SqQueryResult {
                        values: vals,
                        used_relational_plan: false,
                        used_vm_bytecode: true,
                        warnings: compiled.warnings.clone(),
                    },
                    fnds,
                ));
            }
        }
        let (tape, facts, _) = session
            .project_tape()
            .map_err(|e| sq_rt_err("tape projection error", e))?;
        eval(session.tree().source().as_bytes(), &tape, facts.as_ref(), 0)
    }

    /// Evaluates a `sq` query over a parsed document preserving zero-copy CST/tape provenance.
    #[cfg(feature = "cst")]
    pub fn query_sq_doc(
        &self,
        src: &str,
        bytes: &[u8],
        format: FormatId,
        opts: &SqRunOptions<'_>,
    ) -> Result<SqQueryResult, QueryError> {
        let compiled = self.compile_sq_with_options(src, &opts.compile)?;
        self.eval_compiled_sq_doc(&compiled, bytes, format, opts)
    }

    /// Evaluates a pre-compiled [`CompiledSq`] over a parsed document preserving zero-copy
    /// CST/tape provenance (auto-detecting UTF-8 BOM and UTF-16 encodings).
    #[cfg(feature = "cst")]
    pub fn eval_compiled_sq_doc(
        &self,
        compiled: &CompiledSq,
        bytes: &[u8],
        format: FormatId,
        opts: &SqRunOptions<'_>,
    ) -> Result<SqQueryResult, QueryError> {
        Ok(self
            .eval_doc_with_facts(compiled, bytes, format, opts, false)?
            .0)
    }

    /// Evaluates a `sq` `check { ... }` or `shape` validation program against a document.
    #[cfg(feature = "cst")]
    pub fn check_sq_doc(
        &self,
        src: &str,
        bytes: &[u8],
        format: FormatId,
        opts: &SqRunOptions<'_>,
    ) -> Result<SqCheckResult, QueryError> {
        let mut eff = opts.clone();
        eff.compile.wrap_mode = SqWrapMode::Check;
        let compiled = self.compile_sq_with_options(src, &eff.compile)?;
        self.check_compiled_sq_doc(&compiled, bytes, format, &eff)
    }

    /// Evaluates a pre-compiled [`CompiledSq`] validation program against a document.
    #[cfg(feature = "cst")]
    pub fn check_compiled_sq_doc(
        &self,
        compiled: &CompiledSq,
        bytes: &[u8],
        format: FormatId,
        opts: &SqRunOptions<'_>,
    ) -> Result<SqCheckResult, QueryError> {
        let (res, mut findings) = self.eval_doc_with_facts(compiled, bytes, format, opts, true)?;
        findings.extend(res.values.into_iter().filter_map(scalar_to_finding));
        Ok(SqCheckResult::from_findings(findings))
    }

    #[cfg(feature = "cst")]
    fn eval_and_order_update_intents(
        &self,
        compiled: &CompiledSq,
        src: (&[u8], FormatId),
        tape: &TreeTape<'_>,
        facts: Option<&crate::model::facts::TreeFacts>,
        opts: &SqRunOptions<'_>,
    ) -> Result<Vec<UpdateIntent>, QueryError> {
        let (res, _, recorded) =
            self.eval_tape_with_facts(compiled, src, tape, facts, opts, false, 0)?;
        let intents = if res.values.is_empty() {
            Vec::new()
        } else {
            recorded
        };
        let eks = collect_existing_keys_for_intents(tape, &intents);
        validate_and_order_intents(intents, &eks).map_err(QueryError::SqRuntime)
    }

    /// Evaluates a `sq` `update { ... }` (or unwrapped edit statements) against a document via
    /// lossless CST [`EditSession`].
    #[cfg(feature = "cst")]
    pub fn update_doc_sq(
        &self,
        src: &str,
        bytes: &[u8],
        format: FormatId,
        edit_opts: EditOptions,
        opts: &SqRunOptions<'_>,
    ) -> Result<CommitResult, QueryError> {
        let mut eff = opts.clone();
        eff.compile.wrap_mode = SqWrapMode::Edit;
        let compiled = self.compile_sq_with_options(src, &eff.compile)?;
        self.update_compiled_doc_sq(&compiled, bytes, format, edit_opts, &eff)
    }

    /// Evaluates a pre-compiled [`CompiledSq`] `update { ... }` program against a document via
    /// lossless CST [`EditSession`].
    #[cfg(feature = "cst")]
    pub fn update_compiled_doc_sq(
        &self,
        compiled: &CompiledSq,
        bytes: &[u8],
        format: FormatId,
        edit_opts: EditOptions,
        opts: &SqRunOptions<'_>,
    ) -> Result<CommitResult, QueryError> {
        if !matches!(compiled.mode, SqProgramMode::Update) {
            return Err(QueryError::SqRuntime(String::from(
                "update_doc_sq requires an `update { ... }` program",
            )));
        }

        #[cfg(feature = "fmt-json")]
        if let Some(c) = super::sq_update::try_static_root_fast_commit(
            compiled,
            bytes,
            format,
            edit_opts,
            opts.cancel,
        )? {
            return Ok(c);
        }

        #[cfg(feature = "fmt-json")]
        let precomputed = if format == FormatId::Json {
            let (src_utf8, enc) =
                decode_json_utf8(bytes).map_err(|e| sq_rt_err("document parse error", e))?;
            let src = src_utf8.as_ref();
            let tape = crate::formats::json::build(src)
                .map_err(|e| sq_rt_err("document parse error", e))?;
            let ordered =
                self.eval_and_order_update_intents(compiled, (src, format), &tape, None, opts)?;
            let edits: Option<Vec<_>> = ordered
                .iter()
                .map(|it| match it {
                    UpdateIntent::SetValue {
                        node_idx: Some(nidx),
                        value,
                        ..
                    } => Some(SurgicalJsonTapeEdit::SetScalar {
                        node_idx: *nidx,
                        raw_json: format_verified_json_scalar(value, edit_opts.verify)?,
                    }),
                    UpdateIntent::Rename {
                        node_idx, new_key, ..
                    } => Some(SurgicalJsonTapeEdit::RenameKey {
                        node_idx: *node_idx,
                        new_key: new_key.as_str(),
                    }),
                    _ => None,
                })
                .collect();
            if let Some(ref e) = edits
                && let Some(c) = try_apply_surgical_json_tape_edits(src, &tape, e, enc, edit_opts)
            {
                return Ok(c);
            }
            Some(ordered)
        } else {
            None
        };
        #[cfg(not(feature = "fmt-json"))]
        let precomputed: Option<Vec<UpdateIntent>> = None;

        let mut session = EditSession::parse_encoded(bytes, None, format)
            .map_err(|e| sq_rt_err("document parse error", e))?;
        #[cfg(feature = "fmt-yaml")]
        if format == FormatId::Yaml
            && crate::formats::yaml::cst::document_nodes(session.tree()).len() > 1
        {
            use crate::formats::yaml::cst::{join_document_slices_encoded, split_document_slices};
            let encoding = session.tree().source().encoding();
            let (slices, trailing) = split_document_slices(session.tree());
            let mut out_slices = Vec::with_capacity(slices.len());
            let mut dropped = crate::model::facts::FactMask::NONE;
            let mut unshared = Vec::new();
            for slice in &slices {
                let c =
                    self.update_compiled_doc_sq(compiled, slice, FormatId::Yaml, edit_opts, opts)?;
                out_slices.push(c.bytes);
                dropped |= c.dropped;
                unshared.extend(c.unshared);
            }
            return Ok(CommitResult {
                bytes: join_document_slices_encoded(&out_slices, &trailing, encoding),
                edits: Vec::new(),
                dropped,
                unshared,
                encoding,
            });
        }
        session.set_comment_policy(edit_opts.comment_policy);
        session.set_edit_anchors(edit_opts.edit_anchors);
        let (ordered, prov) = {
            let src_utf8 = session.tree().source().as_bytes();
            let (tape, facts, prov) = session
                .project_tape()
                .map_err(|e| sq_rt_err("tape projection error", e))?;
            let ordered = match precomputed {
                Some(ord) => ord,
                None => self.eval_and_order_update_intents(
                    compiled,
                    (src_utf8, format),
                    &tape,
                    facts.as_ref(),
                    opts,
                )?,
            };
            (ordered, prov)
        };
        apply_validated_intents(&mut session, &ordered, &prov, format)?;
        session
            .commit(edit_opts)
            .map_err(|e| sq_rt_err("CST commit failed", e))
    }

    pub(super) fn eval_compiled_sq_scalar_at_depth(
        &self,
        compiled: &CompiledSq,
        input_sv: ScalarValue,
        opts: &SqRunOptions<'_>,
        embed_depth: usize,
    ) -> Result<SqQueryResult, QueryError> {
        let mut store = Box::new(VmStore::new(b""));
        let wm = store.const_watermark();
        self.eval_compiled_sq_scalar_with_store(
            compiled,
            &input_sv,
            &mut store,
            wm,
            opts,
            embed_depth,
        )
    }

    pub(super) fn eval_compiled_sq_scalar_with_store(
        &self,
        compiled: &CompiledSq,
        input_sv: &ScalarValue,
        store: &mut VmStore<'static>,
        wm: VmConstWatermark,
        opts: &SqRunOptions<'_>,
        embed_depth: usize,
    ) -> Result<SqQueryResult, QueryError> {
        let input_h = store.from_scalar(input_sv);
        let mut host = Box::new(SqDocHost::with_edit(opts.max_steps));
        let res = self.run_vm_sq(compiled, input_h, store, &mut *host, opts, embed_depth, 0);
        if !store.reset_row_keeping_consts(wm) {
            *store = VmStore::new(b"");
        }
        res
    }

    fn build_sq_vm_vars(
        &self,
        prog: &crate::ir::JqProgram,
        store: &mut VmStore<'_>,
        opts: &SqRunOptions<'_>,
    ) -> Result<BTreeMap<String, ValueHandle>, QueryError> {
        let mut vars = BTreeMap::new();
        if prog.globals.iter().any(|g| g == "args") {
            let fs = self
                .params
                .iter()
                .map(|(k, v)| (k.clone().into_boxed_str(), v.clone()))
                .collect();
            vars.insert(
                String::from("args"),
                store.from_scalar(&ScalarValue::Struct(fs)),
            );
        }
        if prog.globals.iter().any(|g| g == "sources") {
            let (cancel, exec) = (
                opts.cancel.unwrap_or(&NeverCancel),
                opts.executor.unwrap_or(&InlineExecutor),
            );
            let mut entries = Vec::with_capacity(self.tables.len());
            for (n, s) in &self.tables {
                let kh = store.alloc_owned_str(n.as_bytes());
                let vh = stream_table_source_to_handle(
                    self,
                    s.as_ref(),
                    store,
                    opts.max_mem_bytes,
                    exec,
                    cancel,
                )?;
                entries.push((kh, vh));
            }
            vars.insert(String::from("sources"), store.alloc_object(entries));
        }
        Ok(vars)
    }

    /// Evaluates a pre-compiled [`CompiledSq`] pulling `inputs` lazily from `next_input`
    /// with full host capabilities (CST metadata, window eval, embeds), returning inputs consumed.
    pub fn eval_compiled_sq_stream_with_inputs(
        &self,
        compiled: &CompiledSq,
        next_input: &mut dyn crate::engine::vm::JqInputSource,
        opts: &SqRunOptions<'_>,
        on_val: impl FnMut(ScalarValue) -> Result<(), QueryError>,
    ) -> Result<u64, QueryError> {
        let mut store = Box::new(VmStore::new(b""));
        let mut host = Box::new(SqDocHost::with_edit(opts.max_steps));
        self.run_vm_sq_stream(
            compiled,
            ValueHandle::NULL,
            &mut store,
            &mut *host,
            Some(next_input),
            opts,
            0,
            0,
            on_val,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn run_vm_sq_stream<'src>(
        &self,
        compiled: &CompiledSq,
        input_h: ValueHandle,
        store: &mut VmStore<'src>,
        sq_host: &mut dyn SqHostHook,
        next_input: Option<&mut dyn crate::engine::vm::JqInputSource>,
        opts: &SqRunOptions<'_>,
        embed_depth: usize,
        doc_index: i64,
        on_val: impl FnMut(ScalarValue) -> Result<(), QueryError>,
    ) -> Result<u64, QueryError> {
        let prog = compiled.bytecode.as_ref().ok_or_else(|| {
            QueryError::SqRuntime(String::from("sq program did not lower to bytecode"))
        })?;
        let mut ni_wrap = next_input;
        let mut embed_hook = RegistryEmbedHook::from_engine(self)
            .with_runtime(sq_run_cfg(opts), opts.clock, opts.cancel)
            .with_embed_depth(embed_depth)
            .with_sq_opts(opts);
        let extra_inputs = if !opts.extra_inputs.is_empty() {
            opts.extra_inputs
                .iter()
                .map(|sv| store.from_scalar(sv))
                .collect()
        } else if ni_wrap.is_some() {
            Vec::new()
        } else {
            vec![input_h]
        };
        let mut hooks = JqRuntimeHooks {
            vars: self.build_sq_vm_vars(prog, store, opts)?,
            extra_inputs,
            next_input: ni_wrap
                .as_mut()
                .map(|s| s as &mut dyn crate::engine::vm::JqInputSource),
            doc_index,
            clock: opts.clock,
            uuid_seed: opts.uuid_seed,
            cancel: opts.cancel,
            embed_hook: Some(&mut embed_hook),
            json_parse: default_json_parse_hook(),
            sq_host: Some(sq_host),
            ..JqRuntimeHooks::default()
        };
        let mut sess = JqSession::new(prog);
        self.stream_sq_session(
            &mut sess, input_h, store, &mut hooks, opts, BATCH_SIZE, true, on_val,
        )?;
        Ok(sess.inputs_consumed() as u64)
    }

    #[allow(clippy::too_many_arguments)]
    fn run_vm_sq<'src>(
        &self,
        compiled: &CompiledSq,
        input_h: ValueHandle,
        store: &mut VmStore<'src>,
        sq_host: &mut dyn SqHostHook,
        opts: &SqRunOptions<'_>,
        embed_depth: usize,
        doc_index: i64,
    ) -> Result<SqQueryResult, QueryError> {
        let mut values = Vec::new();
        self.run_vm_sq_stream(
            compiled,
            input_h,
            store,
            sq_host,
            None,
            opts,
            embed_depth,
            doc_index,
            |sv| {
                values.push(sv);
                Ok(())
            },
        )?;
        Ok(SqQueryResult {
            values,
            used_relational_plan: false,
            used_vm_bytecode: true,
            warnings: compiled.warnings.clone(),
        })
    }
}

// ---------------------------------------------------------------------------
// Composable host components (Eval / Edit / Check)
// ---------------------------------------------------------------------------

struct SqEvalHostCore {
    max_steps: u64,
    regex_cache: RegexCache,
    peg: CachedPegRunner,
}

#[cfg(feature = "cst")]
struct SqDocMeta<'a> {
    raw: &'a [u8],
    format: FormatId,
    file: Option<&'a str>,
    line_index: Option<LineIndex>,
}

/// Composed `sq` host wiring [`SqEvalHostCore`] with optional CST document metadata, edit intent
/// buffer, and check finding sink. Read-only sessions leave optional capabilities as `None`.
struct SqDocHost<'a> {
    eval: SqEvalHostCore,
    intents: Option<Vec<UpdateIntent>>,
    #[cfg(feature = "cst")]
    doc: Option<SqDocMeta<'a>>,
    #[cfg(feature = "cst")]
    findings: Option<Vec<SqFinding>>,
    #[cfg(not(feature = "cst"))]
    _phantom: core::marker::PhantomData<&'a ()>,
}

impl<'a> SqDocHost<'a> {
    fn eval_only(max_steps: u64) -> Self {
        Self {
            eval: SqEvalHostCore {
                max_steps: max_steps.max(1),
                regex_cache: RegexCache::new(32),
                peg: CachedPegRunner::default(),
            },
            intents: None,
            #[cfg(feature = "cst")]
            doc: None,
            #[cfg(feature = "cst")]
            findings: None,
            #[cfg(not(feature = "cst"))]
            _phantom: core::marker::PhantomData,
        }
    }

    fn with_edit(max_steps: u64) -> Self {
        let mut h = Self::eval_only(max_steps);
        h.intents = Some(Vec::new());
        h
    }

    #[cfg(feature = "cst")]
    fn with_doc(mut self, raw: &'a [u8], format: FormatId, file: Option<&'a str>) -> Self {
        self.doc = Some(SqDocMeta {
            raw,
            format,
            file,
            line_index: None,
        });
        self
    }
}

impl SqHostHook for SqDocHost<'_> {
    fn max_steps(&self) -> u64 {
        self.eval.max_steps
    }
    fn regex_cache(&mut self) -> Option<&mut RegexCache> {
        Some(&mut self.eval.regex_cache)
    }

    fn eval_peg(
        &mut self,
        src: &str,
        input: &[u8],
        rule: Option<&str>,
        partial: bool,
        store: &mut VmStore<'_>,
    ) -> Result<Option<(ValueHandle, usize)>, String> {
        self.eval
            .peg
            .eval_to_handle(src, input, rule, partial, &PegLimits::default(), store)
    }

    fn eval_window(
        &mut self,
        (func, dirs, ignore_nulls, frame): (
            &str,
            &[(bool, Option<bool>)],
            bool,
            Option<WindowFrame>,
        ),
        cols: [&[ValueHandle]; 4],
        store: &mut VmStore<'_>,
        cancel: Option<&dyn CancelToken>,
    ) -> Result<Vec<ValueHandle>, String> {
        eval_window_via_engine(func, dirs, ignore_nulls, frame, cols, store, cancel)
    }

    fn record_update_intent(
        &mut self,
        op: u8,
        (path_h, node_idx): (ValueHandle, Option<u32>),
        (facet, extra): (Option<&str>, Option<&str>),
        value_h: ValueHandle,
        (src_path_h, src_node_idx): (ValueHandle, Option<u32>),
        store: &mut VmStore<'_>,
    ) -> Result<(), String> {
        let intents = self
            .intents
            .as_mut()
            .ok_or_else(|| String::from("update intent recording requires host bridge"))?;
        record_intent(
            intents,
            op,
            path_h,
            node_idx,
            facet,
            value_h,
            extra,
            src_path_h,
            src_node_idx,
            store,
        )
    }

    fn begin_doc_update(&mut self) -> usize {
        self.intents.as_ref().map_or(0, Vec::len)
    }

    fn finish_doc_update(
        &mut self,
        target: ValueHandle,
        mark: usize,
        store: &mut VmStore<'_>,
    ) -> Result<ValueHandle, String> {
        let buf = self
            .intents
            .as_mut()
            .ok_or_else(|| String::from("doc update requires CST host bridge"))?;
        let intents = buf.split_off(mark.min(buf.len()));
        #[cfg(feature = "cst")]
        if let Some(d) = self.doc.as_ref()
            && target.as_tree_node() == Some((0, 0))
        {
            let mut session = EditSession::parse(d.raw, d.format).map_err(fmt_err)?;
            let (prov, eks) = {
                let (tape, _, prov) = session.project_tape().map_err(fmt_err)?;
                (prov, collect_existing_keys_for_intents(&tape, &intents))
            };
            let ordered = validate_and_order_intents(intents, &eks)?;
            apply_validated_intents(&mut session, &ordered, &prov, d.format).map_err(fmt_err)?;
            let commit = session.commit(EditOptions::default()).map_err(fmt_err)?;
            let re = EditSession::parse(&commit.bytes, d.format).map_err(fmt_err)?;
            let (ntape, _, _) = re.project_tape().map_err(fmt_err)?;
            return Ok(store.from_scalar(&ntape.to_scalar(0)));
        }
        let (mut root_sv, mut eks) = (handle_to_scalar(target, store), BTreeMap::new());
        collect_existing_keys_scalar(&root_sv, &mut Vec::new(), &mut eks);
        for it in &validate_and_order_intents(intents, &eks)? {
            apply_intent_in_memory(&mut root_sv, it)?;
        }
        Ok(store.from_scalar(&root_sv))
    }

    #[cfg(feature = "cst")]
    fn doc_meta(&self) -> Option<(&[u8], &str, Option<&str>)> {
        self.doc.as_ref().map(|d| (d.raw, d.format.name(), d.file))
    }

    #[cfg(feature = "cst")]
    fn line_col(&mut self, src: &[u8], offset: usize) -> Option<(usize, usize)> {
        let d = self.doc.as_mut()?;
        (src.as_ptr() == d.raw.as_ptr() && src.len() == d.raw.len()).then(|| {
            d.line_index
                .get_or_insert_with(|| LineIndex::new(d.raw))
                .line_col(d.raw, offset)
        })
    }

    #[cfg(feature = "cst")]
    fn has_finding_sink(&self) -> bool {
        self.findings.is_some()
    }

    #[cfg(feature = "cst")]
    fn record_finding(
        &mut self,
        is_warning: bool,
        message: &str,
        loc: Option<(usize, usize, Option<usize>, Option<usize>)>,
        loc_format: Option<&str>,
        loc_file: Option<&str>,
    ) -> bool {
        let Some(findings) = self.findings.as_mut() else {
            return false;
        };
        let (format, file) = if loc_format.is_some() || loc_file.is_some() {
            (loc_format.map(String::from), loc_file.map(String::from))
        } else {
            self.doc.as_ref().map_or((None, None), |d| {
                (
                    Some(String::from(d.format.name())),
                    d.file.map(String::from),
                )
            })
        };
        findings.push(SqFinding {
            severity: if is_warning {
                SqSeverity::Warning
            } else {
                SqSeverity::Error
            },
            message: String::from(message),
            loc: loc.map(|(offset, length, line, column)| SqLoc {
                offset,
                length,
                line,
                column,
                format,
                file,
            }),
        });
        true
    }
}

// ---------------------------------------------------------------------------
// Vectorized `engine::window::eval_window` host bridge
// ---------------------------------------------------------------------------

fn push_win_col(
    scs: &[ScalarValue],
    cols: &mut Vec<ColumnVector<'static>>,
) -> Result<usize, String> {
    let mask = scs.iter().fold(0u8, |m, sv| {
        m | match sv {
            ScalarValue::Null | ScalarValue::Absent => 0,
            ScalarValue::Int64(_) | ScalarValue::Int32(_) => 1,
            ScalarValue::Float64(_) => 2,
            ScalarValue::Utf8(_) => 4,
            ScalarValue::Bool(_) => 8,
            _ => 16,
        }
    });
    let lt = match mask {
        0 | 1 => LogicalType::Int64,
        2 | 3 => LogicalType::Float64,
        4 => LogicalType::Utf8,
        8 => LogicalType::Bool,
        _ => LogicalType::Variant,
    };
    let ci = cols.len();
    cols.push(scalars_to_column(lt, scs).map_err(|e| alloc::format!("window col: {e}"))?);
    Ok(ci)
}

fn eval_window_via_engine(
    func: &str,
    dirs: &[(bool, Option<bool>)],
    ignore_nulls: bool,
    frame: Option<WindowFrame>,
    [part_rows, order_rows, arg0_vals, extra_vals]: [&[ValueHandle]; 4],
    st: &mut VmStore<'_>,
    cancel: Option<&dyn CancelToken>,
) -> Result<Vec<ValueHandle>, String> {
    let n = part_rows.len().max(order_rows.len()).max(arg0_vals.len());
    if n == 0 {
        return Ok(Vec::new());
    }
    let mut cols = Vec::new();
    let push_tuples = |rows: &[ValueHandle], cols: &mut Vec<ColumnVector<'static>>| {
        let lists: Vec<_> = rows
            .iter()
            .map(|&r| match handle_to_scalar(r, st) {
                ScalarValue::List(xs) => xs,
                _ => Vec::new(),
            })
            .collect();
        (0..lists.first().map_or(0, Vec::len))
            .map(|ci| {
                let scs: Vec<_> = lists
                    .iter()
                    .map(|r| r.get(ci).cloned().unwrap_or(ScalarValue::Null))
                    .collect();
                push_win_col(&scs, cols)
            })
            .collect::<Result<Vec<_>, _>>()
    };
    let part_idxs = push_tuples(part_rows, &mut cols)?;
    let order_keys: Vec<_> = push_tuples(order_rows, &mut cols)?
        .into_iter()
        .enumerate()
        .map(|(oi, col)| {
            let &(descending, nf) = dirs.get(oi).unwrap_or(&(false, None));
            SortKey {
                col,
                descending,
                nulls_first: nf.unwrap_or(false),
            }
        })
        .collect();
    let orig_scs: Vec<_> = (0..n).map(|i| ScalarValue::Int64(i as i64)).collect();
    let orig_col = push_win_col(&orig_scs, &mut cols)?;
    let arg0_col = if arg0_vals.is_empty() {
        None
    } else {
        let scs: Vec<_> = arg0_vals.iter().map(|&h| handle_to_scalar(h, st)).collect();
        Some(push_win_col(&scs, &mut cols)?)
    };
    let nt = if ignore_nulls {
        NullTreatment::IgnoreNulls
    } else {
        NullTreatment::RespectNulls
    };
    let off = extra_vals
        .first()
        .and_then(|&v| match handle_to_scalar(v, st) {
            ScalarValue::Int64(i) => Some(i),
            ScalarValue::UInt64(u) => i64::try_from(u).ok(),
            _ => None,
        })
        .unwrap_or(1)
        .max(0) as usize;
    let default = extra_vals.get(1).map(|&v| handle_to_scalar(v, st));
    let col = || arg0_col.ok_or_else(|| alloc::format!("{func}() requires arg"));
    let win_op = match func {
        "row_number" => WindowOp::RowNumber,
        "rank" => WindowOp::Rank,
        "dense_rank" => WindowOp::DenseRank,
        "percent_rank" => WindowOp::PercentRank,
        "cume_dist" => WindowOp::CumeDist,
        "count" => arg0_col.map_or(WindowOp::CountStar, WindowOp::Count),
        "sum" => WindowOp::Sum(col()?),
        "avg" | "mean" => WindowOp::Avg(col()?),
        "min" => WindowOp::Min(col()?),
        "max" => WindowOp::Max(col()?),
        "lag" => WindowOp::Lag {
            col: col()?,
            offset: off,
            default,
            null_treatment: nt,
        },
        "lead" => WindowOp::Lead {
            col: col()?,
            offset: off,
            default,
            null_treatment: nt,
        },
        "first_value" => WindowOp::FirstValue {
            col: col()?,
            null_treatment: nt,
        },
        "last_value" => WindowOp::LastValue {
            col: col()?,
            null_treatment: nt,
        },
        "nth_value" => WindowOp::NthValue {
            col: col()?,
            n: off.max(1),
            null_treatment: nt,
        },
        other => return Err(alloc::format!("unsupported window function '{other}'")),
    };
    let (kind, end) = if order_keys.is_empty() {
        (FrameKind::Rows, FrameBound::UnboundedFollowing)
    } else {
        (FrameKind::Range, FrameBound::CurrentRow)
    };
    let spec = WindowSpec {
        partition_by: part_idxs,
        order_by: order_keys,
        funcs: vec![win_op],
        frame: frame.unwrap_or(WindowFrame {
            kind,
            start: FrameBound::UnboundedPreceding,
            end,
            exclude: FrameExclude::NoOthers,
        }),
    };
    let out_batches = crate::engine::eval_window(
        &[super::make_batch(cols, n)],
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        cancel.unwrap_or(&NeverCancel),
    )
    .map_err(|e| alloc::format!("window execution error: {e}"))?;
    let mut result = vec![ValueHandle::NULL; n];
    for ob in out_batches {
        let vc = ob.columns.len().saturating_sub(1);
        for r in 0..ob.len() {
            let p = ob.sel.as_ref().map_or(r, |s| s[r] as usize);
            if let ScalarValue::Int64(orig) = ob.columns[orig_col].slice_row_typed_scalar(p)
                && (orig as usize) < n
            {
                result[orig as usize] = st.from_scalar(&ob.columns[vc].slice_row_typed_scalar(p));
            }
        }
    }
    Ok(result)
}

#[cfg(feature = "cst")]
fn scalar_to_finding(sv: ScalarValue) -> Option<SqFinding> {
    let ScalarValue::Struct(fs) = sv else {
        return None;
    };
    fn sget<'a>(es: &'a [(Box<str>, ScalarValue)], k: &str) -> Option<&'a ScalarValue> {
        es.iter().rfind(|(fk, _)| fk.as_ref() == k).map(|(_, v)| v)
    }
    fn sstr<'a>(es: &'a [(Box<str>, ScalarValue)], k: &str) -> Option<&'a str> {
        match sget(es, k) {
            Some(ScalarValue::Utf8(s)) => Some(s.as_str()),
            _ => None,
        }
    }
    let su = |es: &[(Box<str>, ScalarValue)], k: &str| match sget(es, k) {
        Some(ScalarValue::Int64(i)) if *i >= 0 => Some(*i as usize),
        _ => None,
    };
    Some(SqFinding {
        severity: if sstr(&fs, "severity") == Some("warning") {
            SqSeverity::Warning
        } else {
            SqSeverity::Error
        },
        message: String::from(sstr(&fs, "message").unwrap_or("")),
        loc: match sget(&fs, "loc") {
            Some(ScalarValue::Struct(lfs)) => Some(SqLoc {
                offset: su(lfs, "offset").unwrap_or(0),
                length: su(lfs, "length").unwrap_or(0),
                line: su(lfs, "line"),
                column: su(lfs, "column"),
                format: sstr(lfs, "format").map(String::from),
                file: sstr(lfs, "file").map(String::from),
            }),
            _ => None,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sq_builtin_table_100_percent_runtime_parity() {
        let eng = QueryEngine::new();
        let opts = SqRunOptions::default();
        let all: Vec<&'static str> = crate::lang::sq::check::all_builtin_names().collect();
        for &name in &all {
            assert!(
                crate::lang::sq::check::lookup_builtin_sig(name).is_some(),
                "missing sig for '{name}'"
            );
        }
        let step = if cfg!(miri) { 10 } else { 1 };
        for &name in all.iter().step_by(step) {
            let sig = crate::lang::sq::check::lookup_builtin_sig(name).unwrap();
            let args: Vec<&str> = (0..sig.min)
                .map(|i| {
                    if (sig.seq_mask & (1u32 << i.min(30))) != 0 || sig.seq_mask == (1u32 << 31) {
                        "[1][*]"
                    } else {
                        "null"
                    }
                })
                .collect();
            let call = alloc::format!("{name}({})", args.join(", "));
            let src = if sig.returns_seq {
                alloc::format!("[{call}]")
            } else {
                call
            };
            if let Err(QueryError::SqRuntime(msg)) =
                eng.query_sq_value(&src, ScalarValue::Null, &opts)
            {
                assert!(
                    !msg.starts_with("unknown sq builtin"),
                    "phantom builtin '{name}' in BUILTIN_TABLE failed with: {msg}"
                );
            }
        }
        for name in crate::lang::sq::check::all_std_builtin_names() {
            assert!(
                crate::lang::sq::check::lookup_builtin_sig(name).is_some(),
                "std builtin '{name}' missing from BUILTIN_TABLE"
            );
        }
    }

    #[cfg(all(feature = "cst", feature = "fmt-yaml"))]
    #[test]
    fn sq_multidoc_yaml_iterates_all_documents() {
        let eng = QueryEngine::new();
        let yaml = b"---\na: 10\n---\na: 20\n---\na: 30\n";
        let res = eng
            .query_sq_doc("input.a", yaml, FormatId::Yaml, &SqRunOptions::default())
            .unwrap();
        assert_eq!(
            res.values,
            vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
                ScalarValue::Int64(30),
            ]
        );
    }

    #[test]
    fn query_sq_into_sink_streams_relational_and_vm_paths() {
        use crate::engine::CollectBatchSink;
        use crate::lang::sql::TableSchema;
        use crate::ops::query::BatchTableSource;
        use alloc::sync::Arc;

        let schema =
            TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
        let src = Arc::new(
            BatchTableSource::from_rows(
                schema,
                &[
                    vec![ScalarValue::Int64(1), ScalarValue::Int64(10)],
                    vec![ScalarValue::Int64(2), ScalarValue::Int64(25)],
                ],
            )
            .unwrap(),
        );
        let eng = QueryEngine::new().with_primary(src);

        let mut rel_sink = CollectBatchSink::new();
        let rel_meta = eng
            .query_sq_into_sink(
                "for r in input { where r.v >= 10; yield r.id }",
                &SqRunOptions::default(),
                &mut rel_sink,
            )
            .unwrap();
        assert_eq!(rel_meta.column_names.len(), 1);
        assert_eq!(
            super::super::exec::batches_to_rows(&rel_sink.into_batches()),
            vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]]
        );

        let mut vm_sink = CollectBatchSink::new();
        let _ = eng
            .query_sq_into_sink("count(input)", &SqRunOptions::default(), &mut vm_sink)
            .unwrap();
        assert_eq!(
            super::super::exec::batches_to_rows(&vm_sink.into_batches()),
            vec![vec![ScalarValue::Int64(2)]]
        );
    }

    #[cfg(all(feature = "cst", feature = "fmt-markdown", feature = "fmt-yaml"))]
    #[test]
    fn sq_update_markdown_frontmatter_preserves_siblings_and_prose() {
        let md = concat!(
            "---\n",
            "# keep comment\n",
            "title: Original\n",
            "author: Ada\n",
            "draft: true\n",
            "---\n\n",
            "# Heading\n\nBody paragraph.\n",
        );
        let eng = QueryEngine::new();
        let compiled = eng
            .compile_sq_with_options(
                "update { set input.frontmatter.title = 'Updated'; drop input.frontmatter.draft }",
                &SqCompileOptions::default(),
            )
            .unwrap();
        let committed = eng
            .update_compiled_doc_sq(
                &compiled,
                md.as_bytes(),
                FormatId::Markdown,
                crate::ops::edit::EditOptions::default(),
                &SqRunOptions::default(),
            )
            .unwrap();
        let out = core::str::from_utf8(&committed.bytes).unwrap();
        assert!(out.contains("# keep comment"), "lost YAML comment:\n{out}");
        assert!(
            out.contains("title: Updated"),
            "missing updated title:\n{out}"
        );
        assert!(
            out.contains("author: Ada"),
            "corrupted sibling frontmatter key:\n{out}"
        );
        assert!(!out.contains("draft:"), "draft was not dropped:\n{out}");
        assert!(
            out.contains("# Heading\n\nBody paragraph.\n"),
            "lost prose:\n{out}"
        );
    }
}
