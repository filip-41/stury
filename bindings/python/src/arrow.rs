//! Zero-copy Apache Arrow PyCapsule Interface (`__arrow_c_schema__`, `__arrow_c_array__`,
//! `__arrow_c_stream__`), `from_arrow()` importer, and lazy pushdown-aware
//! [`ArrowStreamTableSource`], reusing `stury_c::arrow` directly.

use std::ffi::{CStr, c_void};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use pyo3::exceptions::{PyNotImplementedError, PyTypeError};
use pyo3::ffi;
use pyo3::prelude::*;
use pyo3::sync::critical_section::with_critical_section;
use pyo3::types::{PyBytes, PyDict, PyList, PyTuple};
use stury::engine::EngineError;
use stury::formats::dispatch::{ReadOptions, serialize_batches};
use stury::host::{AtomicCancelToken, CancelToken, Executor, InlineExecutor, NeverCancel};
use stury::lang::sql::{ColumnDef, TableSchema};
use stury::model::columnar::{
    BudgetAccount, ColumnData, ColumnPredicate, ColumnVector, DynMorselSource, DynamicFilter,
    DynamicFilterSlot, LogicalType, MorselSource, OwnedBatch, ScalarValue, ScanPredicate,
    SelectivityGate, TimezoneTable, VectorBatch, apply_dynamic_filters_to_batch, concat_batches,
    eval_column_predicate,
};
use stury::model::{SourceError, SourceErrorKind};
use stury::ops::query::facade::{
    BatchStreamPlan, QueryEvalOptions, QueryLang, prepare_bytes_stream,
    prepare_table_batches_stream,
};
use stury::ops::query::{QueryEngine, SqRunOptions, TableSource};
use stury_c::arrow::export::{export_batch_schema_with_tz, export_batch_with_tz};
use stury_c::arrow::import::{
    import_batch_consuming_array_with_tz, import_batch_consuming_with_tz, parse_arrow_schema_type,
};
use stury_c::arrow::stream::{
    StreamNext, stream_from_batches, stream_from_batches_with_tz,
    stream_from_query_plan_with_cancel_with_tz, stream_from_sink_producer_with_cancel_with_tz,
};
use stury_c::arrow::{ArrowArray, ArrowArrayStream, ArrowSchema};

use crate::convert::{
    SIGNAL_POLL_INTERVAL, make_write_options, parse_format, resolve_format, scalar_to_py_with_tz,
};
use crate::error::{SturyError, SturyInvalidOptionError, arrow_err, query_err, stury_err_detached};

const ARROW_SCHEMA_NAME: &CStr = c"arrow_schema";
const ARROW_ARRAY_NAME: &CStr = c"arrow_array";
const ARROW_STREAM_NAME: &CStr = c"arrow_array_stream";

pub(crate) trait ArrowCapsuleItem: Sized {
    const NAME: &'static CStr;
    /// Whether `release()` may block/join a producer thread or invoke foreign callbacks
    /// that require the GIL, and therefore must detach the GIL before running.
    const RELEASE_DETACH_GIL: bool = false;
    fn release(&mut self);
}

/// Panic-safe RAII guard around `PyEval_SaveThread`/`PyEval_RestoreThread` for C destructors.
struct GilDetachGuard(*mut ffi::PyThreadState);

impl GilDetachGuard {
    /// # Safety
    /// Caller must currently hold an attached Python thread state (the GIL on GIL builds).
    unsafe fn new() -> Self {
        // SAFETY: Caller guarantees an attached Python thread state.
        Self(unsafe { ffi::PyEval_SaveThread() })
    }
}

impl Drop for GilDetachGuard {
    fn drop(&mut self) {
        // SAFETY: `self.0` was returned by `PyEval_SaveThread` on this thread.
        unsafe { ffi::PyEval_RestoreThread(self.0) };
    }
}

impl ArrowCapsuleItem for ArrowSchema {
    const NAME: &'static CStr = ARROW_SCHEMA_NAME;
    fn release(&mut self) {
        self.release_in_place();
    }
}

impl ArrowCapsuleItem for ArrowArray {
    const NAME: &'static CStr = ARROW_ARRAY_NAME;
    fn release(&mut self) {
        self.release_in_place();
    }
}

impl ArrowCapsuleItem for ArrowArrayStream {
    const NAME: &'static CStr = ARROW_STREAM_NAME;
    const RELEASE_DETACH_GIL: bool = true;
    fn release(&mut self) {
        self.release_in_place();
    }
}

/// Generic PyCapsule destructor calling `release` ONLY if the Arrow struct was not consumed.
///
/// Calls `PyErr_Fetch` strictly *before* `PyCapsule_GetName` and unconditionally restores any
/// pending exception via `PyErr_Restore` after dropping `Box<T>` and calling `release()`.
///
/// # Safety
/// Invoked by CPython when garbage-collecting a `PyCapsule` created by [`into_capsule`].
unsafe extern "C" fn capsule_destructor<T: ArrowCapsuleItem>(capsule: *mut ffi::PyObject) {
    let mut ptype: *mut ffi::PyObject = ptr::null_mut();
    let mut pvalue: *mut ffi::PyObject = ptr::null_mut();
    let mut ptb: *mut ffi::PyObject = ptr::null_mut();
    // SAFETY: Saving thread error state strictly before any CPython API call inside `tp_dealloc`.
    unsafe { ffi::PyErr_Fetch(&mut ptype, &mut pvalue, &mut ptb) };
    // SAFETY: CPython passes the live `PyCapsule` being finalized.
    let name = unsafe { ffi::PyCapsule_GetName(capsule) };
    // SAFETY: `name` matches the capsule's current name (including renamed `"used_arrow_*"`).
    let ptr = unsafe { ffi::PyCapsule_GetPointer(capsule, name) };
    if ptr.is_null() {
        // SAFETY: Clear any error set by `PyCapsule_GetPointer` before restoring the saved error.
        unsafe { ffi::PyErr_Clear() };
    } else {
        // SAFETY: `ptr` came from `Box::into_raw(Box::new(val))` in `into_capsule`.
        let mut boxed = unsafe { Box::from_raw(ptr.cast::<T>()) };
        if T::RELEASE_DETACH_GIL {
            // SAFETY: CPython invokes capsule destructors with the thread attached (GIL held).
            let _detach = unsafe { GilDetachGuard::new() };
            boxed.release();
        } else {
            boxed.release();
        }
    }
    if !ptype.is_null() || !pvalue.is_null() || !ptb.is_null() {
        // SAFETY: Restoring the exact exception fetched above preserves it across `tp_dealloc`.
        unsafe { ffi::PyErr_Restore(ptype, pvalue, ptb) };
    }
}

/// Wraps an owned Arrow C Data/Stream struct in a spec-compliant `PyCapsule`.
fn into_capsule<T: ArrowCapsuleItem>(py: Python<'_>, val: T) -> PyResult<Py<PyAny>> {
    let raw = Box::into_raw(Box::new(val));
    // SAFETY: `raw` is a valid heap allocation; on failure we reclaim and release it below.
    let cap_ptr = unsafe {
        ffi::PyCapsule_New(
            raw.cast::<c_void>(),
            T::NAME.as_ptr(),
            Some(capsule_destructor::<T>),
        )
    };
    if cap_ptr.is_null() {
        // SAFETY: `PyCapsule_New` failed, so ownership of `raw` remains with us.
        let mut boxed = unsafe { Box::from_raw(raw) };
        if T::RELEASE_DETACH_GIL {
            // SAFETY: `py` token proves the current thread is attached to Python.
            let _detach = unsafe { GilDetachGuard::new() };
            boxed.release();
        } else {
            boxed.release();
        }
        return Err(PyErr::fetch(py));
    }
    // SAFETY: `cap_ptr` is a newly created owned `PyCapsule` reference.
    Ok(unsafe { Bound::from_owned_ptr(py, cap_ptr) }.unbind())
}

/// `Send` RAII owner for Arrow C Data/Stream structs moved across `py.detach` or held in `Mutex`.
pub(crate) struct OwnedArrow<T: ArrowCapsuleItem>(pub(crate) T);

// SAFETY: Inner Arrow C struct is exclusively owned and never aliased concurrently.
unsafe impl<T: ArrowCapsuleItem> Send for OwnedArrow<T> {}
// SAFETY: Shared references are never used to mutate `T` without exclusive lock ownership.
unsafe impl<T: ArrowCapsuleItem> Sync for OwnedArrow<T> {}

impl<T: ArrowCapsuleItem> Drop for OwnedArrow<T> {
    fn drop(&mut self) {
        self.0.release();
    }
}

impl<T: ArrowCapsuleItem> OwnedArrow<T> {
    pub(crate) fn into_inner(mut self, empty: T) -> T {
        std::mem::replace(&mut self.0, empty)
    }
}

fn reject_requested_schema(requested_schema: Option<&Bound<'_, PyAny>>) -> PyResult<()> {
    if requested_schema.is_some() {
        return Err(PyNotImplementedError::new_err(
            "requested_schema casting is not supported",
        ));
    }
    Ok(())
}

fn export_schema_capsule(
    py: Python<'_>,
    names: &[String],
    schema: &[LogicalType],
    tz_table: &TimezoneTable,
) -> PyResult<Py<PyAny>> {
    into_capsule(
        py,
        export_batch_schema_with_tz(names, schema, tz_table).map_err(arrow_err)?,
    )
}

fn export_stream_capsule(
    py: Python<'_>,
    names: &[String],
    schema: &[LogicalType],
    batches: Vec<OwnedBatch>,
    tz_table: &TimezoneTable,
    requested_schema: Option<&Bound<'_, PyAny>>,
) -> PyResult<Py<PyAny>> {
    reject_requested_schema(requested_schema)?;
    let stream =
        stream_from_batches_with_tz(names.to_vec(), schema.to_vec(), batches, tz_table.clone())
            .map_err(arrow_err)?;
    into_capsule(py, stream)
}

#[allow(clippy::too_many_arguments)]
fn batches_to_bytes<'py>(
    py: Python<'py>,
    names: Arc<[String]>,
    schema: Arc<[LogicalType]>,
    batches: Arc<[OwnedBatch]>,
    tz_table: Arc<TimezoneTable>,
    format: &str,
    compact: bool,
    sort_keys: bool,
    ascii: bool,
    tab: bool,
    refuse_facts: bool,
) -> PyResult<Bound<'py, PyBytes>> {
    let to = parse_format(format)?;
    let opts = make_write_options(compact, sort_keys, ascii, tab, refuse_facts);
    let bytes = py.detach(|| {
        let mut buf = Vec::new();
        serialize_batches(
            &names,
            &schema,
            &batches,
            to,
            opts,
            Some((*tz_table).clone()),
            &mut buf,
        )
        .map_err(|e| stury_err_detached(stury::Error::from(e)))?;
        Ok::<_, PyErr>(buf)
    })?;
    Ok(PyBytes::new(py, &bytes))
}

fn plan_to_record_batch_stream(
    plan: BatchStreamPlan,
    tz_table: TimezoneTable,
) -> PyResult<RecordBatchStream> {
    match plan {
        BatchStreamPlan::Sql(engine, plan) => {
            RecordBatchStream::from_query_plan_with_tz(engine, plan, tz_table)
        }
        BatchStreamPlan::SqStream(engine, query) => {
            let cancel = Arc::new(AtomicCancelToken::new());
            let stream = stream_from_sink_producer_with_cancel_with_tz(
                Vec::new(),
                Vec::new(),
                Arc::clone(&cancel),
                tz_table.clone(),
                move |sink, tok| {
                    engine
                        .query_sq_into_sink(
                            &query,
                            &SqRunOptions {
                                cancel: Some(tok),
                                ..Default::default()
                            },
                            sink,
                        )
                        .map(|_| ())
                        .map_err(|e| e.to_string())
                },
            )
            .map_err(arrow_err)?;
            Ok(RecordBatchStream::new_with_tz(
                stream,
                Some(cancel),
                tz_table,
            ))
        }
        BatchStreamPlan::Batches(names, schema, batches) => Ok(RecordBatchStream::new(
            stream_from_batches(names, schema, batches).map_err(arrow_err)?,
            None,
        )),
    }
}

pub(crate) fn query_batches_arrow(
    py: Python<'_>,
    names: Arc<[String]>,
    schema: Arc<[LogicalType]>,
    batches: Arc<[OwnedBatch]>,
    tz_table: Arc<TimezoneTable>,
    expr: &str,
    lang: &str,
) -> PyResult<RecordBatchStream> {
    let q_lang = match QueryLang::from_name(lang) {
        Some(l @ (QueryLang::Sql | QueryLang::Sq | QueryLang::Jq)) => l,
        _ => {
            return Err(SturyInvalidOptionError::new_err(format!(
                "table query supports `sql`, `sq`, or `jq`, got `{}`",
                lang.to_ascii_lowercase()
            )));
        }
    };
    let expr_owned = expr.to_owned();
    py.detach(move || {
        let plan = prepare_table_batches_stream(
            &names,
            &schema,
            &batches,
            q_lang,
            &expr_owned,
            &InlineExecutor,
            &NeverCancel,
        )
        .map_err(query_err)?;
        plan_to_record_batch_stream(plan, (*tz_table).clone())
    })
}

pub(crate) fn query_bytes_arrow(
    py: Python<'_>,
    bytes: Vec<u8>,
    fmt_opt: Option<stury::FormatId>,
    lang: QueryLang,
    expr: &str,
) -> PyResult<RecordBatchStream> {
    let expr_owned = expr.to_owned();
    py.detach(move || {
        let fmt = if lang == QueryLang::Peg {
            stury::FormatId::Json
        } else {
            fmt_opt.map_or_else(|| resolve_format(&bytes, None), Ok)?
        };
        let plan = prepare_bytes_stream(
            bytes,
            fmt,
            lang,
            &expr_owned,
            &ReadOptions::default(),
            &QueryEvalOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .map_err(query_err)?;
        plan_to_record_batch_stream(plan, TimezoneTable::new())
    })
}

fn batches_to_pydict(
    py: Python<'_>,
    names: &[String],
    batches: &[OwnedBatch],
    tz_table: &TimezoneTable,
) -> PyResult<Py<PyAny>> {
    let dict = PyDict::new(py);
    for (ci, name) in names.iter().enumerate() {
        let col = PyList::empty(py);
        for b in batches {
            for i in 0..b.len() {
                let p = b.sel.as_ref().map_or(i, |s| s[i] as usize);
                col.append(scalar_to_py_with_tz(
                    py,
                    &b.columns[ci].slice_row_typed_scalar(p),
                    Some(tz_table),
                )?)?;
            }
        }
        dict.set_item(name.as_str(), col)?;
    }
    Ok(dict.into_any().unbind())
}

fn batches_to_pylist(
    py: Python<'_>,
    names: &[String],
    batches: &[OwnedBatch],
    tz_table: &TimezoneTable,
) -> PyResult<Py<PyAny>> {
    let out = PyList::empty(py);
    for b in batches {
        for i in 0..b.len() {
            let p = b.sel.as_ref().map_or(i, |s| s[i] as usize);
            let row = PyDict::new(py);
            for (ci, name) in names.iter().enumerate() {
                row.set_item(
                    name.as_str(),
                    scalar_to_py_with_tz(
                        py,
                        &b.columns[ci].slice_row_typed_scalar(p),
                        Some(tz_table),
                    )?,
                )?;
            }
            out.append(row)?;
        }
    }
    Ok(out.into_any().unbind())
}

fn build_empty_batch(schema: &[LogicalType]) -> OwnedBatch {
    let columns = schema
        .iter()
        .map(|ty| {
            ColumnVector::new(
                ty.clone(),
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len: 0,
                },
            )
        })
        .collect();
    OwnedBatch {
        columns,
        sel: None,
        raw_len: 0,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    }
}

/// Returns `true` if `obj` implements the Apache Arrow PyCapsule Interface.
fn is_arrow_obj(obj: &Bound<'_, PyAny>) -> bool {
    obj.hasattr("__arrow_c_stream__").unwrap_or(false)
        || obj.hasattr("__arrow_c_array__").unwrap_or(false)
}

/// Extracted owned Arrow table components shared across `outline`, `write`, `query_arrow`,
/// and `_validate_many` (`source_to_table_source` uses `ArrowStreamTableSource` directly).
pub(crate) struct ExtractedTableParts {
    pub names: Arc<[String]>,
    pub schema: Arc<[LogicalType]>,
    pub batches: Arc<[OwnedBatch]>,
    pub tz_table: Arc<TimezoneTable>,
}

/// Extracts `Table`, `RecordBatch`, `RecordBatchStream`, or any `__arrow_c_stream__`/
/// `__arrow_c_array__` object into owned [`ExtractedTableParts`].
pub(crate) fn try_extract_table_parts(
    py: Python<'_>,
    obj: &Bound<'_, PyAny>,
) -> PyResult<Option<ExtractedTableParts>> {
    if let Ok(tbl) = obj.extract::<PyRef<'_, Table>>() {
        return Ok(Some(ExtractedTableParts {
            names: Arc::clone(&tbl.names),
            schema: Arc::clone(&tbl.schema),
            batches: Arc::clone(&tbl.batches),
            tz_table: Arc::clone(&tbl.tz_table),
        }));
    }
    if let Ok(rb) = obj.extract::<PyRef<'_, RecordBatch>>() {
        return Ok(Some(ExtractedTableParts {
            names: Arc::clone(&rb.names),
            schema: Arc::clone(&rb.schema),
            batches: Arc::from([rb.batch.clone()]),
            tz_table: Arc::clone(&rb.tz_table),
        }));
    }
    if let Ok(rbs) = obj.extract::<PyRef<'_, RecordBatchStream>>() {
        let tbl = rbs.read_all(py)?;
        return Ok(Some(ExtractedTableParts {
            names: tbl.names,
            schema: tbl.schema,
            batches: tbl.batches,
            tz_table: tbl.tz_table,
        }));
    }
    if is_arrow_obj(obj) {
        let tbl = from_arrow(py, obj)?;
        return Ok(Some(ExtractedTableParts {
            names: tbl.names,
            schema: tbl.schema,
            batches: tbl.batches,
            tz_table: tbl.tz_table,
        }));
    }
    Ok(None)
}

struct StreamOwner {
    stream: OwnedArrow<ArrowArrayStream>,
    schema: OwnedArrow<ArrowSchema>,
}

// SAFETY: `StreamOwner` is accessed exclusively through `Mutex` or moved into a single serial
// `ArrowStreamCursor` (`suggested_parallelism() == 1`).
unsafe impl Send for StreamOwner {}
// SAFETY: Protected by `Mutex` on `ArrowStreamTableSource`.
unsafe impl Sync for StreamOwner {}

/// Lazy single-pass `TableSource` backed directly by a foreign Arrow C Stream (`ArrowArrayStream`).
///
/// Materializes `TableSchema` and `TimezoneTable` eagerly once (off-GIL) during construction,
/// enforces single-pass semantics on `open_source`, and inside `next_batch`:
/// 1. Polls `cancel.is_cancelled()` before and after `get_next_safe()`.
/// 2. Consumes each batch zero-copy via `import_batch_consuming_array_with_tz` with `budget`.
/// 3. **Projects/reorders FIRST** to `projection` (emitting 0-column `raw_len`-preserving batches
///    when `projection == Some(&[])` for `COUNT(*)`).
/// 4. **Then evaluates `predicates` (`eval_column_predicate`) and `DynamicFilterSlot`** against
///    the projected batch.
pub struct ArrowStreamTableSource {
    owner: Mutex<Option<StreamOwner>>,
    table_schema: TableSchema,
    tz_table: Arc<TimezoneTable>,
}

fn schema_to_names_types_tz_into(
    schema: &ArrowSchema,
    tz: &mut TimezoneTable,
) -> PyResult<(Vec<String>, Vec<LogicalType>)> {
    // SAFETY: `schema` is a live `ArrowSchema`.
    let root_ty = unsafe { parse_arrow_schema_type(schema, tz) }
        .map_err(|e| SturyError::new_err(format!("invalid Arrow stream schema: {e}")))?;
    match root_ty {
        LogicalType::Struct(fields) => {
            let (mut names, mut types) = (
                Vec::with_capacity(fields.len()),
                Vec::with_capacity(fields.len()),
            );
            for (i, (n, ty)) in fields.iter().enumerate() {
                let col_name = if n.is_empty() {
                    format!("col_{i}")
                } else {
                    n.as_ref().to_owned()
                };
                names.push(col_name);
                types.push(ty.clone());
            }
            Ok((names, types))
        }
        _ => Err(SturyError::new_err(
            "invalid Arrow stream schema: top-level schema must be a Struct",
        )),
    }
}

impl ArrowStreamTableSource {
    pub(crate) fn from_stream_with_tz(
        py: Python<'_>,
        stream: OwnedArrow<ArrowArrayStream>,
        initial_tz: TimezoneTable,
    ) -> PyResult<Self> {
        let (owner, table_schema, tz_table) = py.detach(move || {
            let mut stream = stream;
            let mut tz = initial_tz;
            let schema = OwnedArrow(stream.0.get_schema_safe().map_err(arrow_err)?);
            let (names, types) = schema_to_names_types_tz_into(&schema.0, &mut tz)?;
            let cols: Vec<ColumnDef> = names
                .into_iter()
                .zip(types)
                .map(|(n, ty)| ColumnDef::new(n, ty))
                .collect();
            Ok::<_, PyErr>((
                StreamOwner { stream, schema },
                TableSchema { columns: cols },
                Arc::new(tz),
            ))
        })?;
        Ok(Self {
            owner: Mutex::new(Some(owner)),
            table_schema,
            tz_table,
        })
    }

    pub(crate) fn timezone_table(&self) -> Arc<TimezoneTable> {
        Arc::clone(&self.tz_table)
    }
}

struct ArrowStreamMorsel {
    owner: StreamOwner,
    tz_table: TimezoneTable,
    seq: u64,
    dyn_gen: u64,
    dyn_pred: Option<Arc<ColumnPredicate>>,
    dyn_filters: Option<Arc<[Arc<DynamicFilter>]>>,
    dyn_gates: Vec<SelectivityGate>,
    sel_scratch: Vec<u32>,
}

struct ArrowStreamMorselSource {
    initial: Mutex<Option<StreamOwner>>,
    claimed: AtomicBool,
    proj_schema: Vec<LogicalType>,
    projection: Option<Vec<usize>>,
    predicates: Vec<ScanPredicate>,
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
    budget: Option<Arc<dyn BudgetAccount>>,
    base_tz: TimezoneTable,
}

#[inline]
fn apply_scan_predicates(
    preds: &[ScanPredicate],
    batch: &mut VectorBatch<'_>,
    sel_scratch: &mut Vec<u32>,
) {
    for pred in preds {
        if let Some(col) = batch.columns.get(pred.col) {
            eval_column_predicate(
                col,
                &pred.op,
                batch.sel.as_deref(),
                batch.raw_len,
                sel_scratch,
            );
            batch.apply_selection(sel_scratch.clone());
            if batch.is_empty() {
                break;
            }
        }
    }
}

impl MorselSource<'static> for ArrowStreamMorselSource {
    type Morsel = ArrowStreamMorsel;
    type WorkerState = ();

    fn schema(&self) -> &[LogicalType] {
        &self.proj_schema
    }

    fn suggested_parallelism(&self) -> usize {
        1
    }

    fn claim_morsel(&self) -> Option<Self::Morsel> {
        if self.claimed.swap(true, Ordering::AcqRel) {
            return None;
        }
        let owner = self.initial.lock().ok()?.take()?;
        Some(ArrowStreamMorsel {
            owner,
            tz_table: self.base_tz.clone(),
            seq: 0,
            dyn_gen: 0,
            dyn_pred: None,
            dyn_filters: None,
            dyn_gates: Vec::new(),
            sel_scratch: Vec::new(),
        })
    }

    fn new_worker_state(&self) -> Self::WorkerState {}

    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        _state: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        loop {
            if cancel.is_cancelled() {
                return Err(SourceError::new(
                    "arrow_stream",
                    SourceErrorKind::Cancelled,
                    "scan cancelled",
                ));
            }
            if self
                .dynamic_filter
                .as_ref()
                .is_some_and(|s| s.is_always_false())
            {
                return Ok(false);
            }
            let Some(raw_arr) = morsel.owner.stream.0.get_next_safe().map_err(|e| {
                SourceError::new("arrow_stream", SourceErrorKind::Corrupt, e.to_string())
            })?
            else {
                return Ok(false);
            };
            if cancel.is_cancelled() {
                let _drop_arr = OwnedArrow(raw_arr);
                return Err(SourceError::new(
                    "arrow_stream",
                    SourceErrorKind::Cancelled,
                    "scan cancelled",
                ));
            }
            let mut arr = OwnedArrow(raw_arr);
            // SAFETY: `morsel.owner.schema.0` stays live across batches while `arr.0` is consumed.
            let (_names, raw_batch) = unsafe {
                import_batch_consuming_array_with_tz(
                    &morsel.owner.schema.0,
                    &mut arr.0,
                    &mut morsel.tz_table,
                    self.budget.as_ref(),
                )
            }
            .map_err(|e| {
                SourceError::new("arrow_stream", SourceErrorKind::Corrupt, e.to_string())
            })?;

            // Step 1: Project/reorder FIRST so post-projection indices match predicates & dynamic filters.
            let mut batch = if let Some(proj) = &self.projection {
                let mut cols = Vec::with_capacity(proj.len());
                for &ci in proj {
                    let col = raw_batch.columns.get(ci).ok_or_else(|| {
                        SourceError::new(
                            "arrow_stream",
                            SourceErrorKind::Corrupt,
                            format!("projection column index {ci} out of bounds"),
                        )
                    })?;
                    cols.push(col.clone());
                }
                VectorBatch {
                    columns: cols,
                    sel: raw_batch.sel,
                    raw_len: raw_batch.raw_len,
                    batch_seq: morsel.seq,
                    batch_sub_seq: 0,
                    outlier_mask: raw_batch.outlier_mask,
                    outlier_rows: raw_batch.outlier_rows,
                }
            } else {
                let mut b = raw_batch;
                b.batch_seq = morsel.seq;
                b
            };
            morsel.seq += 1;

            if batch.is_empty() {
                continue;
            }

            // Step 2: Evaluate pushed ScanPredicates on the projected batch.
            apply_scan_predicates(&self.predicates, &mut batch, &mut morsel.sel_scratch);
            if batch.is_empty() {
                continue;
            }

            // Step 3: Evaluate DynamicFilterSlot keyed on `generation()`.
            if let Some(slot) = &self.dynamic_filter {
                if slot.is_always_false() {
                    return Ok(false);
                }
                let g = slot.generation();
                if g != 0 {
                    if g != morsel.dyn_gen {
                        morsel.dyn_filters = slot.filters_snapshot();
                        morsel.dyn_pred = slot.snapshot();
                        morsel.dyn_gen = g;
                        morsel.dyn_gates.clear();
                    }
                    if let Some(filters) = &morsel.dyn_filters {
                        apply_dynamic_filters_to_batch(
                            filters,
                            &mut batch,
                            &mut morsel.sel_scratch,
                            &mut morsel.dyn_gates,
                        );
                    } else if let Some(pred) = &morsel.dyn_pred {
                        apply_scan_predicates(
                            pred.predicates(),
                            &mut batch,
                            &mut morsel.sel_scratch,
                        );
                    }
                }
            }
            if batch.is_empty() {
                continue;
            }

            *out = batch;
            return Ok(true);
        }
    }
}

impl TableSource for ArrowStreamTableSource {
    fn table_schema(&self) -> TableSchema {
        self.table_schema.clone()
    }

    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        _exec: &dyn Executor,
        _cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        let owner = self
            .owner
            .lock()
            .map_err(|_| EngineError::InvalidPlan("Arrow stream lock poisoned"))?
            .take()
            .ok_or(EngineError::InvalidPlan(
                "Arrow stream input is single-pass; materialize with stury.from_arrow() for multi-reference queries",
            ))?;
        let proj_schema: Vec<LogicalType> = match projection {
            Some(proj) => proj
                .iter()
                .map(|&i| {
                    self.table_schema
                        .columns
                        .get(i)
                        .map(|c| c.logical_type.clone())
                        .ok_or(EngineError::InvalidPlan(
                            "projection column index out of range",
                        ))
                })
                .collect::<Result<Vec<_>, _>>()?,
            None => self
                .table_schema
                .columns
                .iter()
                .map(|c| c.logical_type.clone())
                .collect(),
        };
        Ok(Box::new(ArrowStreamMorselSource {
            initial: Mutex::new(Some(owner)),
            claimed: AtomicBool::new(false),
            proj_schema,
            projection: projection.map(<[usize]>::to_vec),
            predicates: predicates.to_vec(),
            dynamic_filter,
            budget,
            base_tz: (*self.tz_table).clone(),
        }))
    }
}

/// Immutable columnar record batch implementing the Apache Arrow PyCapsule Interface.
#[pyclass(frozen, module = "stury")]
pub struct RecordBatch {
    pub(crate) names: Arc<[String]>,
    pub(crate) schema: Arc<[LogicalType]>,
    pub(crate) batch: OwnedBatch,
    pub(crate) tz_table: Arc<TimezoneTable>,
}

impl RecordBatch {
    pub fn from_parts_with_tz(
        names: Vec<String>,
        batch: OwnedBatch,
        tz_table: Arc<TimezoneTable>,
    ) -> Self {
        let schema: Vec<LogicalType> = batch
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        Self {
            names: Arc::from(names),
            schema: Arc::from(schema),
            batch,
            tz_table,
        }
    }
}

impl RecordBatch {
    fn batches_slice(&self) -> &[OwnedBatch] {
        std::slice::from_ref(&self.batch)
    }
    fn batches_vec(&self) -> Vec<OwnedBatch> {
        vec![self.batch.clone()]
    }
    fn batches_arc(&self) -> Arc<[OwnedBatch]> {
        Arc::from([self.batch.clone()])
    }
}

macro_rules! impl_arrow_tabular_methods {
    ($ty:ty, { $($extra:item)* }) => {
        #[pymethods]
        impl $ty {
            #[getter]
            fn num_columns(&self) -> usize {
                self.names.len()
            }
            #[getter]
            fn column_names(&self) -> Vec<String> {
                self.names.to_vec()
            }
            fn __len__(&self) -> usize {
                self.num_rows()
            }
            fn __arrow_c_schema__(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
                export_schema_capsule(py, &self.names, &self.schema, &self.tz_table)
            }
            #[pyo3(signature = (requested_schema=None))]
            fn __arrow_c_stream__(
                &self,
                py: Python<'_>,
                requested_schema: Option<&Bound<'_, PyAny>>,
            ) -> PyResult<Py<PyAny>> {
                export_stream_capsule(
                    py,
                    &self.names,
                    &self.schema,
                    self.batches_vec(),
                    &self.tz_table,
                    requested_schema,
                )
            }
            fn to_pydict(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
                batches_to_pydict(py, &self.names, self.batches_slice(), &self.tz_table)
            }
            pub fn to_pylist(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
                batches_to_pylist(py, &self.names, self.batches_slice(), &self.tz_table)
            }
            #[pyo3(signature = (format, *, compact=false, sort_keys=false, ascii=false, tab=false, refuse_facts=false))]
            #[allow(clippy::too_many_arguments)]
            fn to_bytes<'py>(
                &self,
                py: Python<'py>,
                format: &str,
                compact: bool,
                sort_keys: bool,
                ascii: bool,
                tab: bool,
                refuse_facts: bool,
            ) -> PyResult<Bound<'py, PyBytes>> {
                batches_to_bytes(
                    py,
                    Arc::clone(&self.names),
                    Arc::clone(&self.schema),
                    self.batches_arc(),
                    Arc::clone(&self.tz_table),
                    format,
                    compact,
                    sort_keys,
                    ascii,
                    tab,
                    refuse_facts,
                )
            }
            #[pyo3(signature = (expr, lang="sql"))]
            fn query_arrow(&self, py: Python<'_>, expr: &str, lang: &str) -> PyResult<RecordBatchStream> {
                query_batches_arrow(
                    py,
                    Arc::clone(&self.names),
                    Arc::clone(&self.schema),
                    self.batches_arc(),
                    Arc::clone(&self.tz_table),
                    expr,
                    lang,
                )
            }
            $($extra)*
        }
    };
}

impl_arrow_tabular_methods!(RecordBatch, {
    #[getter]
    fn num_rows(&self) -> usize {
        self.batch.len()
    }
    fn __repr__(&self) -> String {
        format!(
            "RecordBatch(rows={}, columns={:?})",
            self.batch.len(),
            &*self.names
        )
    }
    #[pyo3(signature = (requested_schema=None))]
    fn __arrow_c_array__(
        &self,
        py: Python<'_>,
        requested_schema: Option<&Bound<'_, PyAny>>,
    ) -> PyResult<Py<PyAny>> {
        reject_requested_schema(requested_schema)?;
        let (schema, array) = export_batch_with_tz(&self.names, self.batch.clone(), &self.tz_table)
            .map_err(arrow_err)?;
        let (schema, array) = (OwnedArrow(schema), OwnedArrow(array));
        Ok(PyTuple::new(
            py,
            [
                into_capsule(py, schema.into_inner(ArrowSchema::empty()))?,
                into_capsule(py, array.into_inner(ArrowArray::empty()))?,
            ],
        )?
        .into_any()
        .unbind())
    }
});

/// Immutable multi-batch columnar table implementing the Apache Arrow PyCapsule Interface.
#[pyclass(frozen, module = "stury")]
pub struct Table {
    pub(crate) names: Arc<[String]>,
    pub(crate) schema: Arc<[LogicalType]>,
    pub(crate) batches: Arc<[OwnedBatch]>,
    pub(crate) tz_table: Arc<TimezoneTable>,
}

impl Table {
    pub fn from_parts_with_tz(
        names: Vec<String>,
        schema: Vec<LogicalType>,
        batches: Vec<OwnedBatch>,
        tz_table: Arc<TimezoneTable>,
    ) -> Self {
        Self {
            names: Arc::from(names),
            schema: Arc::from(schema),
            batches: Arc::from(batches),
            tz_table,
        }
    }
    fn batches_slice(&self) -> &[OwnedBatch] {
        &self.batches
    }
    fn batches_vec(&self) -> Vec<OwnedBatch> {
        self.batches.to_vec()
    }
    fn batches_arc(&self) -> Arc<[OwnedBatch]> {
        Arc::clone(&self.batches)
    }
}

impl_arrow_tabular_methods!(Table, {
    #[getter]
    fn num_rows(&self) -> usize {
        self.batches.iter().map(OwnedBatch::len).sum()
    }
    #[getter]
    fn num_batches(&self) -> usize {
        self.batches.len()
    }
    fn to_batches(&self) -> Vec<RecordBatch> {
        self.batches
            .iter()
            .map(|b| RecordBatch {
                names: Arc::clone(&self.names),
                schema: Arc::clone(&self.schema),
                batch: b.clone(),
                tz_table: Arc::clone(&self.tz_table),
            })
            .collect()
    }
    fn __repr__(&self) -> String {
        format!(
            "Table(rows={}, batches={}, columns={:?})",
            self.num_rows(),
            self.batches.len(),
            &*self.names
        )
    }
    #[pyo3(signature = (requested_schema=None))]
    fn __arrow_c_array__(
        &self,
        py: Python<'_>,
        requested_schema: Option<&Bound<'_, PyAny>>,
    ) -> PyResult<Py<PyAny>> {
        reject_requested_schema(requested_schema)?;
        let (names, schema, batches, tz_table) = (
            Arc::clone(&self.names),
            Arc::clone(&self.schema),
            Arc::clone(&self.batches),
            Arc::clone(&self.tz_table),
        );
        let (exp_schema, exp_array) = py.detach(move || {
            let single = match batches.len() {
                0 => build_empty_batch(&schema),
                1 => batches[0].clone(),
                _ => concat_batches(&names, &schema, &batches).map_err(SturyError::new_err)?,
            };
            let (s, a) = export_batch_with_tz(&names, single, &tz_table).map_err(arrow_err)?;
            Ok::<_, PyErr>((OwnedArrow(s), OwnedArrow(a)))
        })?;
        Ok(PyTuple::new(
            py,
            [
                into_capsule(py, exp_schema.into_inner(ArrowSchema::empty()))?,
                into_capsule(py, exp_array.into_inner(ArrowArray::empty()))?,
            ],
        )?
        .into_any()
        .unbind())
    }
    #[pyo3(signature = (expr, lang="sql"))]
    fn query(&self, py: Python<'_>, expr: &str, lang: &str) -> PyResult<Py<PyAny>> {
        self.query_arrow(py, expr, lang)?
            .read_all(py)?
            .to_pylist(py)
    }
});

struct StreamInner {
    stream: Option<OwnedArrow<ArrowArrayStream>>,
    cancel: Option<Arc<AtomicCancelToken>>,
    cached_schema: Option<OwnedArrow<ArrowSchema>>,
    tz_table: TimezoneTable,
    frozen_tz: Option<Arc<TimezoneTable>>,
}

enum PullStep {
    Batch(RecordBatch),
    Pending,
    Eos,
}

/// Streaming zero-copy Apache Arrow record batch stream (`__arrow_c_stream__`, iterator,
/// context manager, and cooperative Ctrl-C / `AtomicCancelToken` cancellation).
#[pyclass(frozen, module = "stury")]
pub struct RecordBatchStream {
    inner: Mutex<StreamInner>,
}

impl Drop for RecordBatchStream {
    fn drop(&mut self) {
        let inner = match self.inner.get_mut() {
            Ok(inner) => inner,
            Err(poisoned) => poisoned.into_inner(),
        };
        let cancel = inner.cancel.take();
        let old_stream = inner.stream.take();
        let old_schema = inner.cached_schema.take();
        if old_stream.is_none() && old_schema.is_none() {
            return;
        }
        let release = move || {
            if let Some(c) = cancel {
                c.cancel();
            }
            drop(old_stream);
            drop(old_schema);
        };
        // Detach the GIL before releasing/joining `ArrowArrayStream` (`StreamState`), preventing
        // deadlock if the producer thread or a foreign release callback needs the GIL.
        // SAFETY: `Py_IsInitialized` is safe to query from any thread.
        if unsafe { ffi::Py_IsInitialized() } != 0 {
            Python::attach(|py| py.detach(release));
        } else {
            release();
        }
    }
}

impl RecordBatchStream {
    pub fn new(stream: ArrowArrayStream, cancel: Option<Arc<AtomicCancelToken>>) -> Self {
        Self::new_with_tz(stream, cancel, TimezoneTable::new())
    }

    pub fn new_with_tz(
        stream: ArrowArrayStream,
        cancel: Option<Arc<AtomicCancelToken>>,
        tz_table: TimezoneTable,
    ) -> Self {
        Self {
            inner: Mutex::new(StreamInner {
                stream: Some(OwnedArrow(stream)),
                cancel,
                cached_schema: None,
                tz_table,
                frozen_tz: None,
            }),
        }
    }

    pub fn from_query_plan(
        engine: QueryEngine,
        plan: stury::ops::query::QueryPlan,
    ) -> PyResult<Self> {
        Self::from_query_plan_with_tz(engine, plan, TimezoneTable::new())
    }

    pub fn from_query_plan_with_tz(
        engine: QueryEngine,
        plan: stury::ops::query::QueryPlan,
        tz_table: TimezoneTable,
    ) -> PyResult<Self> {
        let cancel = Arc::new(AtomicCancelToken::new());
        let stream = stream_from_query_plan_with_cancel_with_tz(
            engine,
            plan,
            Arc::clone(&cancel),
            tz_table.clone(),
        )
        .map_err(arrow_err)?;
        Ok(Self::new_with_tz(stream, Some(cancel), tz_table))
    }

    /// Takes ownership of the underlying `ArrowArrayStream` if still open.
    pub(crate) fn take_stream(&self) -> PyResult<OwnedArrow<ArrowArrayStream>> {
        let (ss, old_schema) = {
            let mut guard = self
                .inner
                .lock()
                .map_err(|_| SturyError::new_err("Arrow stream lock poisoned"))?;
            let ss = guard
                .stream
                .take()
                .ok_or_else(|| SturyError::new_err("Arrow stream already consumed or closed"))?;
            // Detach cancel token so subsequent `close()` / `__exit__` never cancels the transferred stream.
            guard.cancel = None;
            let old_schema = guard.cached_schema.take();
            (ss, old_schema)
        };
        drop(old_schema);
        Ok(ss)
    }

    fn pull_next_batch(&self, py: Python<'_>) -> PyResult<Option<RecordBatch>> {
        loop {
            if let Err(sig_err) = py.check_signals() {
                self.cancel_and_close(py);
                return Err(sig_err);
            }
            let step = py.detach(|| -> PyResult<PullStep> {
                let mut guard = self
                    .inner
                    .lock()
                    .map_err(|_| SturyError::new_err("Arrow stream lock poisoned"))?;
                let inner = &mut *guard;
                let Some(ss) = inner.stream.as_mut() else {
                    return Ok(PullStep::Eos);
                };
                if inner.cached_schema.is_none() {
                    match ss
                        .0
                        .get_schema_timeout(SIGNAL_POLL_INTERVAL)
                        .map_err(arrow_err)?
                    {
                        Some(schema) => inner.cached_schema = Some(OwnedArrow(schema)),
                        None => return Ok(PullStep::Pending),
                    }
                }
                match ss
                    .0
                    .get_next_timeout(SIGNAL_POLL_INTERVAL)
                    .map_err(arrow_err)?
                {
                    StreamNext::Pending => Ok(PullStep::Pending),
                    StreamNext::Eos => {
                        let old_stream = inner.stream.take();
                        drop(guard);
                        drop(old_stream);
                        Ok(PullStep::Eos)
                    }
                    StreamNext::Batch(array) => {
                        let mut array_guard = OwnedArrow(array);
                        let schema_ref = &inner
                            .cached_schema
                            .as_ref()
                            .ok_or_else(|| SturyError::new_err("missing cached Arrow schema"))?
                            .0;
                        // SAFETY: `schema_ref` stays live across batches while `array_guard.0`
                        // is consumed zero-copy into `OwnedBatch`.
                        let (names, batch) = unsafe {
                            import_batch_consuming_array_with_tz(
                                schema_ref,
                                &mut array_guard.0,
                                &mut inner.tz_table,
                                None,
                            )
                        }
                        .map_err(arrow_err)?;
                        let tz_arc = match &inner.frozen_tz {
                            Some(arc) => Arc::clone(arc),
                            None => {
                                let arc = Arc::new(inner.tz_table.clone());
                                inner.frozen_tz = Some(Arc::clone(&arc));
                                arc
                            }
                        };
                        Ok(PullStep::Batch(RecordBatch::from_parts_with_tz(
                            names, batch, tz_arc,
                        )))
                    }
                }
            })?;
            match step {
                PullStep::Pending => continue,
                PullStep::Eos => return Ok(None),
                PullStep::Batch(rb) => {
                    if let Err(sig_err) = py.check_signals() {
                        self.cancel_and_close(py);
                        return Err(sig_err);
                    }
                    return Ok(Some(rb));
                }
            }
        }
    }

    fn cancel_and_close(&self, py: Python<'_>) {
        py.detach(|| {
            if let Ok(mut guard) = self.inner.lock() {
                if let Some(c) = &guard.cancel {
                    c.cancel();
                }
                let old_stream = guard.stream.take();
                let old_schema = guard.cached_schema.take();
                // Drop mutex guard BEFORE joining the producer thread inside `OwnedArrow::drop`.
                drop(guard);
                drop(old_stream);
                drop(old_schema);
            }
        });
    }
}

#[pymethods]
impl RecordBatchStream {
    fn __arrow_c_schema__(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
        loop {
            if let Err(sig_err) = py.check_signals() {
                self.cancel_and_close(py);
                return Err(sig_err);
            }
            let maybe = py.detach(|| -> PyResult<Option<OwnedArrow<ArrowSchema>>> {
                let mut guard = self
                    .inner
                    .lock()
                    .map_err(|_| SturyError::new_err("Arrow stream lock poisoned"))?;
                let ss = guard.stream.as_mut().ok_or_else(|| {
                    SturyError::new_err("Arrow stream already consumed or closed")
                })?;
                ss.0.get_schema_timeout(SIGNAL_POLL_INTERVAL)
                    .map(|opt| opt.map(OwnedArrow))
                    .map_err(arrow_err)
            })?;
            if let Some(schema) = maybe {
                return into_capsule(py, schema.into_inner(ArrowSchema::empty()));
            }
        }
    }

    #[pyo3(signature = (requested_schema=None))]
    fn __arrow_c_stream__(
        &self,
        py: Python<'_>,
        requested_schema: Option<&Bound<'_, PyAny>>,
    ) -> PyResult<Py<PyAny>> {
        reject_requested_schema(requested_schema)?;
        let owned = self.take_stream()?.into_inner(ArrowArrayStream::empty());
        into_capsule(py, owned)
    }

    pub fn read_all(&self, py: Python<'_>) -> PyResult<Table> {
        let is_open = self
            .inner
            .lock()
            .map_err(|_| SturyError::new_err("Arrow stream lock poisoned"))?
            .stream
            .is_some();
        if !is_open {
            return Err(SturyError::new_err(
                "Arrow stream already consumed or closed",
            ));
        }

        let (mut names, mut types, mut batches, mut tz_arc) = (None, None, Vec::new(), None);
        while let Some(rb) = self.pull_next_batch(py)? {
            if names.is_none() {
                names = Some(rb.names.to_vec());
                types = Some(rb.schema.to_vec());
                tz_arc = Some(rb.tz_table);
            }
            batches.push(rb.batch);
        }
        let (final_names, final_types, final_tz) = match (names, types, tz_arc) {
            (Some(n), Some(t), Some(tz)) => (n, t, tz),
            _ => {
                let guard = self
                    .inner
                    .lock()
                    .map_err(|_| SturyError::new_err("Arrow stream lock poisoned"))?;
                let mut tz = guard.tz_table.clone();
                if let Some(s) = guard.cached_schema.as_ref() {
                    let (n, t) = schema_to_names_types_tz_into(&s.0, &mut tz)?;
                    (n, t, Arc::new(tz))
                } else {
                    (Vec::new(), Vec::new(), Arc::new(tz))
                }
            }
        };
        Ok(Table::from_parts_with_tz(
            final_names,
            final_types,
            batches,
            final_tz,
        ))
    }

    fn cancel(&self, py: Python<'_>) {
        self.cancel_and_close(py);
    }
    fn close(&self, py: Python<'_>) {
        self.cancel_and_close(py);
    }
    #[getter]
    fn is_cancelled(&self) -> bool {
        self.inner
            .lock()
            .ok()
            .and_then(|g| g.cancel.as_ref().map(|c| c.is_cancelled()))
            .unwrap_or(false)
    }
    fn __iter__(slf: PyRef<'_, Self>) -> PyRef<'_, Self> {
        slf
    }
    fn __next__(&self, py: Python<'_>) -> PyResult<Option<RecordBatch>> {
        self.pull_next_batch(py)
    }
    fn __enter__(slf: PyRef<'_, Self>) -> PyRef<'_, Self> {
        slf
    }
    #[pyo3(signature = (exc_type=None, exc_val=None, exc_tb=None))]
    fn __exit__(
        &self,
        py: Python<'_>,
        exc_type: Option<&Bound<'_, PyAny>>,
        exc_val: Option<&Bound<'_, PyAny>>,
        exc_tb: Option<&Bound<'_, PyAny>>,
    ) -> bool {
        let _ = (exc_type, exc_val, exc_tb);
        self.cancel_and_close(py);
        false
    }
    fn __repr__(&self) -> String {
        let open = self
            .inner
            .lock()
            .map(|g| g.stream.is_some())
            .unwrap_or(false);
        format!("RecordBatchStream(open={open})")
    }
}

/// Atomically takes ownership of an Arrow C Data/Stream struct from a `PyCapsule` inside a
/// free-threaded PyO3 critical section so concurrent callers cannot double-consume/double-free.
fn take_from_capsule<T: ArrowCapsuleItem>(
    cap: &Bound<'_, PyAny>,
    empty: T,
    label: &str,
) -> PyResult<OwnedArrow<T>> {
    with_critical_section(cap, || {
        let raw_obj = cap.as_ptr();
        // SAFETY: `raw_obj` is a valid Python object owned by `cap`; `PyCapsule_IsValid` checks type & name.
        if unsafe { ffi::PyCapsule_IsValid(raw_obj, T::NAME.as_ptr()) } == 0 {
            return Err(PyTypeError::new_err(format!(
                "expected a valid PyCapsule named `{label}`"
            )));
        }
        // SAFETY: `PyCapsule_IsValid` succeeded above under `with_critical_section`.
        let ptr = unsafe { ffi::PyCapsule_GetPointer(raw_obj, T::NAME.as_ptr()) };
        if ptr.is_null() {
            // SAFETY: Clear any exception set by `PyCapsule_GetPointer` before returning our `PyErr`.
            unsafe { ffi::PyErr_Clear() };
            return Err(SturyError::new_err(format!(
                "Arrow PyCapsule `{label}` is NULL"
            )));
        }
        // SAFETY: `ptr` points to a valid `T` owned by `cap`; serialized by `with_critical_section`.
        Ok(OwnedArrow(unsafe { ptr::replace(ptr.cast::<T>(), empty) }))
    })
}

/// Extracts an owned [`OwnedArrow<ArrowArrayStream>`] from any Arrow PyCapsule object (preferring
/// `__arrow_c_stream__`).
pub(crate) fn extract_arrow_stream(
    obj: &Bound<'_, PyAny>,
) -> PyResult<OwnedArrow<ArrowArrayStream>> {
    let cap = obj.call_method0("__arrow_c_stream__")?;
    let owned = take_from_capsule(&cap, ArrowArrayStream::empty(), "arrow_array_stream")?;
    if owned.0.release.is_none() {
        return Err(SturyError::new_err(
            "Arrow stream capsule was already consumed",
        ));
    }
    Ok(owned)
}

/// Imports ANY Python object implementing the Apache Arrow PyCapsule Interface
/// (`__arrow_c_stream__` or `__arrow_c_array__`) into a zero-copy stury [`Table`].
#[pyfunction]
pub fn from_arrow(py: Python<'_>, obj: &Bound<'_, PyAny>) -> PyResult<Table> {
    if obj.hasattr("__arrow_c_stream__")? {
        let owned = extract_arrow_stream(obj)?;
        return RecordBatchStream::new(owned.into_inner(ArrowArrayStream::empty()), None)
            .read_all(py);
    }

    if obj.hasattr("__arrow_c_array__")? {
        let (schema_cap, array_cap): (Bound<'_, PyAny>, Bound<'_, PyAny>) =
            obj.call_method0("__arrow_c_array__")?.extract()?;
        let mut schema = take_from_capsule(&schema_cap, ArrowSchema::empty(), "arrow_schema")?;
        let mut array = take_from_capsule(&array_cap, ArrowArray::empty(), "arrow_array")?;

        let (names, batch, tz_table) = py.detach(move || {
            if schema.0.release.is_none() || array.0.release.is_none() {
                return Err(SturyError::new_err(
                    "Arrow schema or array capsule was already consumed",
                ));
            }
            let mut tz = TimezoneTable::new();
            // SAFETY: Both structs are valid live mutable Arrow C Data structures owned by us.
            let (names, batch) =
                unsafe { import_batch_consuming_with_tz(&mut schema.0, &mut array.0, &mut tz) }
                    .map_err(arrow_err)?;
            Ok::<_, PyErr>((names, batch, tz))
        })?;
        let types: Vec<LogicalType> = batch
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        return Ok(Table::from_parts_with_tz(
            names,
            types,
            vec![batch],
            Arc::new(tz_table),
        ));
    }

    Err(PyTypeError::new_err(
        "object does not implement the Arrow PyCapsule Interface (__arrow_c_stream__ or __arrow_c_array__)",
    ))
}
