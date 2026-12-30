//! Embedded ACID/MVCC `.dbsty/` directory database bindings (`Database`, `ReadTx`, `WriteTx`,
//! `OptimisticTx`, `open_db`).

use std::fmt::Write as _;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use pyo3::prelude::*;
use pyo3::types::{PyDict, PyList};
use stury::host::OsStoreVfs;
use stury::model::columnar::ScalarValue;
use stury::ops::query::QueryEngine;
use stury::ops::store::{
    ColumnSpec, CompactStats, DbEngine, DbOptions, DbStatus, EngineState, IndexDef, IndexKind,
    SearchHit, SearchOptions, TableDef, VerifyReport, attach_db_tables, attach_read_tx_tables,
    quantize_index_weights,
};
use stury_c::db::{
    decode_index_key_scalar, decode_pk_scalar, decode_row_scalar, parse_logical_type_name,
};

use crate::arrow::RecordBatchStream;
use crate::convert::{py_to_scalar, scalar_to_py};
use crate::error::{SturyError, SturyIoError, SturyQueryError, db_err, ffi_err, tx_err};

/// Acquires `mu`, checks that it has not been closed/finished, and invokes `f` on the inner handle.
pub(crate) fn with_locked_mut<S, T>(
    mu: &Mutex<Option<S>>,
    poison: &'static str,
    closed: &'static str,
    f: impl FnOnce(&mut S) -> PyResult<T>,
) -> PyResult<T> {
    let mut guard = mu.lock().map_err(|_| SturyError::new_err(poison))?;
    f(guard.as_mut().ok_or_else(|| SturyError::new_err(closed))?)
}

/// Drops the `Option<T>` inside `mu` outside the lock while releasing the Python GIL.
pub(crate) fn close_locked<S: Send>(py: Python<'_>, mu: &Mutex<Option<S>>) {
    py.detach(|| {
        if let Ok(mut guard) = mu.lock() {
            let old = guard.take();
            drop(guard);
            drop(old);
        }
    });
}

/// Generates `#[pymethods]` with shared Python context-manager (`__enter__` / `__exit__`) and
/// `Mutex<Option<_>>` `close()` boilerplate across `Database`, `ReadTx`, `WriteTx`, `OptimisticTx`,
/// and `EditSession`.
macro_rules! pymethods_with_ctx {
    (closeable $ty:ty { $($body:tt)* }) => {
        pymethods_with_ctx!(exit(self, py, _exc) $ty => { self.close(py); } {
            $($body)*
            fn close(&self, py: Python<'_>) { crate::db::close_locked(py, &self.inner); }
        });
    };
    (exit($self:ident, $py:ident, $exc:ident) $ty:ty => $exit:block { $($body:tt)* }) => {
        #[pymethods]
        impl $ty {
            $($body)*
            fn __enter__(slf: PyRef<'_, Self>) -> PyRef<'_, Self> { slf }
            #[pyo3(signature = (exc_type=None, exc_val=None, exc_tb=None))]
            fn __exit__(
                &$self,
                $py: Python<'_>,
                exc_type: Option<&Bound<'_, PyAny>>,
                exc_val: Option<&Bound<'_, PyAny>>,
                exc_tb: Option<&Bound<'_, PyAny>>,
            ) -> PyResult<bool> {
                let ($exc, _, _) = (exc_type, exc_val, exc_tb);
                $exit;
                Ok(false)
            }
        }
    };
}
pub(crate) use pymethods_with_ctx;

fn format_uuid_hex(uuid: &[u8; 16]) -> String {
    let mut out = String::with_capacity(32);
    for b in uuid {
        let _ = write!(out, "{b:02x}");
    }
    out
}

fn parse_index_kind(kind: &str) -> PyResult<IndexKind> {
    match kind.to_ascii_lowercase().as_str() {
        "unique" => Ok(IndexKind::Unique),
        "secondary" => Ok(IndexKind::Secondary),
        "search" => Ok(IndexKind::Search),
        other => Err(SturyError::new_err(format!(
            "unsupported index kind `{other}` (expected 'unique', 'secondary', or 'search')"
        ))),
    }
}

fn resolve_index_cols(def: &TableDef, cols: &[String]) -> PyResult<Vec<usize>> {
    if cols.is_empty() {
        return Err(SturyError::new_err("cols must list at least 1 column"));
    }
    let mut out = Vec::with_capacity(cols.len());
    for name in cols {
        let pos = def
            .columns
            .iter()
            .position(|c| c.name == *name)
            .or_else(|| {
                def.columns
                    .iter()
                    .position(|c| c.name.eq_ignore_ascii_case(name))
            })
            .ok_or_else(|| {
                SturyError::new_err(format!("column `{name}` not found in table `{}`", def.name))
            })?;
        if out.contains(&pos) {
            return Err(SturyError::new_err(format!(
                "duplicate index column `{name}`"
            )));
        }
        out.push(pos);
    }
    Ok(out)
}

fn parse_columns_spec(columns: &Bound<'_, PyList>) -> PyResult<(Vec<ColumnSpec>, Vec<usize>)> {
    let (mut specs, mut pk_cols) = (Vec::with_capacity(columns.len()), Vec::new());
    for (idx, item) in columns.iter().enumerate() {
        let dict = item.cast::<PyDict>()?;
        let req = |k| -> PyResult<String> {
            dict.get_item(k)?
                .ok_or_else(|| SturyError::new_err(format!("column missing `{k}`")))?
                .extract()
        };
        let opt = |k, def| -> PyResult<bool> {
            Ok(dict
                .get_item(k)?
                .map(|v| v.extract())
                .transpose()?
                .unwrap_or(def))
        };
        let (name, ty_str, is_pk) = (req("name")?, req("type")?, opt("pk", false)?);
        let mut nullable = opt("nullable", true)?;
        if is_pk {
            nullable = false;
            pk_cols.push(idx);
        }
        specs.push(ColumnSpec {
            name,
            logical_type: parse_logical_type_name(&ty_str).map_err(ffi_err)?,
            nullable,
        });
    }
    if pk_cols.is_empty() && !specs.is_empty() {
        specs[0].nullable = false;
        pk_cols.push(0);
    }
    Ok((specs, pk_cols))
}

fn extract_params(params: Option<&Bound<'_, PyDict>>) -> PyResult<Vec<(String, ScalarValue)>> {
    let Some(dict) = params else {
        return Ok(Vec::new());
    };
    let mut out = Vec::with_capacity(dict.len());
    for (k, v) in dict.iter() {
        let name: String = k.extract()?;
        let val = py_to_scalar(&v)?;
        out.push((name, val));
    }
    Ok(out)
}

fn compile_stream_with_params(
    mut qeng: QueryEngine,
    sql: &str,
    params: Vec<(String, ScalarValue)>,
) -> PyResult<RecordBatchStream> {
    let bound_names: Vec<String> = params.iter().map(|(k, _)| k.clone()).collect();
    for (name, val) in params {
        qeng = qeng.with_param(&name, val);
    }
    let plan = qeng
        .compile_sql(sql)
        .map_err(|e| SturyQueryError::new_err(e.to_string()))?;
    if let Some(missing) = plan
        .param_names
        .iter()
        .find(|n| !bound_names.iter().any(|b| b == *n))
    {
        return Err(SturyQueryError::new_err(format!(
            "missing query parameter binding: '${missing}'"
        )));
    }
    RecordBatchStream::from_query_plan(qeng, plan)
}

fn row_to_pydict(py: Python<'_>, def: &TableDef, row: &[ScalarValue]) -> PyResult<Py<PyAny>> {
    let d = PyDict::new(py);
    for (col, val) in def.columns.iter().zip(row) {
        d.set_item(col.name.as_str(), scalar_to_py(py, val)?)?;
    }
    Ok(d.into_any().unbind())
}

fn rows_to_pylist(
    py: Python<'_>,
    def: &TableDef,
    rows: &[Vec<ScalarValue>],
) -> PyResult<Py<PyAny>> {
    let list = PyList::empty(py);
    for row in rows {
        list.append(row_to_pydict(py, def, row)?)?;
    }
    Ok(list.into_any().unbind())
}

fn search_hits_to_pylist(
    py: Python<'_>,
    def: &TableDef,
    hits: Vec<SearchHit>,
) -> PyResult<Py<PyAny>> {
    let list = PyList::empty(py);
    for hit in hits {
        let d = PyDict::new(py);
        let pk_list = PyList::empty(py);
        for val in &hit.pk {
            pk_list.append(scalar_to_py(py, val)?)?;
        }
        d.set_item("pk", pk_list)?;
        d.set_item("row", row_to_pydict(py, def, &hit.row)?)?;
        d.set_item("score", hit.score)?;
        list.append(d)?;
    }
    Ok(list.into_any().unbind())
}

fn index_def_to_pydict(
    py: Python<'_>,
    idx: &IndexDef,
    table: Option<&TableDef>,
) -> PyResult<Py<PyAny>> {
    let d = PyDict::new(py);
    d.set_item("index_id", idx.index_id)?;
    d.set_item("table_id", idx.table_id)?;
    d.set_item("table", table.map_or("", |t| t.name.as_str()))?;
    d.set_item("name", idx.name.as_str())?;
    d.set_item("kind", idx.kind.as_str())?;
    let cols: Vec<&str> = table.map_or_else(Vec::new, |t| {
        idx.cols
            .iter()
            .filter_map(|&i| t.columns.get(i).map(|c| c.name.as_str()))
            .collect()
    });
    d.set_item("columns", cols)?;
    if !idx.col_weights.is_empty() {
        let ws: Vec<f64> = idx
            .col_weights
            .iter()
            .map(|&w| f64::from(w) / 16.0)
            .collect();
        d.set_item("weights", ws)?;
    }
    Ok(d.into_any().unbind())
}

fn indexes_to_pylist(
    py: Python<'_>,
    indexes: &[IndexDef],
    tables: &[&TableDef],
    filter_table: Option<&str>,
) -> PyResult<Py<PyAny>> {
    let filter_tid = match filter_table {
        Some(name) => Some(
            tables
                .iter()
                .find(|t| t.name == name)
                .map(|t| t.table_id)
                .ok_or_else(|| SturyError::new_err(format!("table `{name}` not found")))?,
        ),
        None => None,
    };
    let list = PyList::empty(py);
    for idx in indexes {
        if filter_tid.is_some_and(|tid| idx.table_id != tid) {
            continue;
        }
        let tbl = tables.iter().copied().find(|t| t.table_id == idx.table_id);
        list.append(index_def_to_pydict(py, idx, tbl)?)?;
    }
    Ok(list.into_any().unbind())
}

fn status_to_pydict(py: Python<'_>, st: &DbStatus) -> PyResult<Py<PyAny>> {
    let d = PyDict::new(py);
    let state = match st.state {
        EngineState::Ready => "ready",
        EngineState::ReadOnly => "read_only",
        EngineState::IoPoisoned => "io_poisoned",
        EngineState::Closed => "closed",
        _ => "unknown",
    };
    d.set_item("db_uuid", format_uuid_hex(&st.db_uuid))?;
    d.set_item("state", state)?;
    d.set_item("generation", st.generation)?;
    d.set_item("checkpoint_commit_seq", st.checkpoint_commit_seq)?;
    d.set_item("published_commit_seq", st.published_commit_seq)?;
    d.set_item("active_snapshots", st.active_snapshots)?;
    d.set_item("min_active_snapshot_seq", st.min_active_snapshot_seq)?;
    d.set_item("live_rows_estimate", st.live_rows_estimate)?;
    d.set_item("live_sty_segments", st.live_sty_segments)?;
    d.set_item("live_sidx_segments", st.live_sidx_segments)?;
    d.set_item("live_wal_segments", st.live_wal_segments)?;
    d.set_item("live_vlog_segments", st.live_vlog_segments)?;
    d.set_item("index_allocated_pages", st.index_allocated_pages)?;
    d.set_item("vlog_total_bytes", st.vlog_total_bytes)?;
    d.set_item("vlog_dead_bytes", st.vlog_dead_bytes)?;

    let tables_list = PyList::empty(py);
    let table_refs: Vec<&TableDef> = st.tables.iter().map(|t| &t.def).collect();
    for ts in &st.tables {
        let td = PyDict::new(py);
        td.set_item("table_id", ts.def.table_id)?;
        td.set_item("name", ts.def.name.as_str())?;
        let pk_names: Vec<&str> = ts
            .def
            .pk_cols
            .iter()
            .filter_map(|&i| ts.def.columns.get(i).map(|c| c.name.as_str()))
            .collect();
        td.set_item("primary_key", pk_names)?;
        td.set_item("segment_count", ts.segment_count)?;
        td.set_item("row_count_estimate", ts.row_count_estimate)?;
        let cols_list = PyList::empty(py);
        for c in &ts.def.columns {
            let cd = PyDict::new(py);
            cd.set_item("name", c.name.as_str())?;
            cd.set_item("type", format!("{:?}", c.logical_type))?;
            cd.set_item("nullable", c.nullable)?;
            cols_list.append(cd)?;
        }
        td.set_item("columns", cols_list)?;
        tables_list.append(td)?;
    }
    d.set_item("tables", tables_list)?;
    d.set_item(
        "indexes",
        indexes_to_pylist(py, &st.indexes, &table_refs, None)?,
    )?;
    Ok(d.into_any().unbind())
}

fn compact_stats_to_pydict(py: Python<'_>, s: &CompactStats) -> PyResult<Py<PyAny>> {
    let d = PyDict::new(py);
    d.set_item("flushed_rows", s.flushed_rows)?;
    d.set_item("merged_segments", s.merged_segments)?;
    d.set_item("reclaimed_pages", s.reclaimed_pages)?;
    d.set_item("vlog_relocated_bytes", s.vlog_relocated_bytes)?;
    d.set_item("unlinked_files", s.unlinked_files)?;
    Ok(d.into_any().unbind())
}

fn verify_report_to_pydict(py: Python<'_>, r: &VerifyReport) -> PyResult<Py<PyAny>> {
    let d = PyDict::new(py);
    d.set_item("status", "ok")?;
    d.set_item("generation", r.generation)?;
    d.set_item("verified_sty_segments", r.verified_sty_segments)?;
    d.set_item("verified_sidx_segments", r.verified_sidx_segments)?;
    d.set_item("verified_vlog_segments", r.verified_vlog_segments)?;
    d.set_item("verified_index_pages", r.verified_index_pages)?;
    d.set_item("free_index_pages", r.free_index_pages)?;
    d.set_item("live_tables", r.live_tables)?;
    Ok(d.into_any().unbind())
}

fn validate_search_args(
    idx: &IndexDef,
    limit: usize,
    require_all_terms: bool,
    k1: f64,
    b: f64,
    weights: Option<Vec<f64>>,
) -> PyResult<SearchOptions> {
    if idx.kind != IndexKind::Search {
        return Err(SturyError::new_err(format!(
            "index `{}` is not a search index",
            idx.name
        )));
    }
    if !k1.is_finite() || k1 < 0.0 {
        return Err(SturyError::new_err(format!(
            "k1 must be finite and >= 0.0, got {k1}"
        )));
    }
    if !b.is_finite() || !(0.0..=1.0).contains(&b) {
        return Err(SturyError::new_err(format!(
            "b must be finite and in [0.0, 1.0], got {b}"
        )));
    }
    let field_weights = match weights {
        Some(ws) if !ws.is_empty() => {
            if ws.len() != idx.cols.len() {
                return Err(SturyError::new_err(format!(
                    "weights count ({}) must match index column count ({})",
                    ws.len(),
                    idx.cols.len()
                )));
            }
            for &w in &ws {
                if !w.is_finite() || w < 0.0 {
                    return Err(SturyError::new_err(format!(
                        "search weight must be finite and >= 0.0, got {w}"
                    )));
                }
            }
            ws
        }
        _ => Vec::new(),
    };
    #[allow(clippy::field_reassign_with_default)]
    let opts = {
        let mut opts = SearchOptions::default();
        opts.limit = Some(limit);
        opts.require_all_terms = require_all_terms;
        opts.k1 = k1;
        opts.b = b;
        opts.field_weights = field_weights;
        opts.field_b = Vec::new();
        opts
    };
    Ok(opts)
}

/// Embedded `.dbsty/` ACID/MVCC database handle (`Send + Sync`, thread-safe).
#[pyclass(frozen, module = "stury")]
pub struct Database {
    engine: Arc<DbEngine>,
}

/// Opens (or creates when `create=True`) a `.dbsty/` directory database at `path`.
#[pyfunction]
#[pyo3(signature = (path, *, create=true, read_only=false, busy_timeout_ms=0))]
pub fn open_db(
    py: Python<'_>,
    path: &Bound<'_, PyAny>,
    create: bool,
    read_only: bool,
    busy_timeout_ms: u64,
) -> PyResult<Database> {
    let path_buf: PathBuf = path.extract()?;
    let engine = py.detach(move || {
        if create && !read_only {
            std::fs::create_dir_all(&path_buf).map_err(|e| SturyIoError::new_err(e.to_string()))?;
        }
        let vfs = Arc::new(OsStoreVfs::new(path_buf));
        if read_only {
            let mut opts = DbOptions::read_only();
            opts.busy_timeout_ms = busy_timeout_ms;
            DbEngine::open_read_only(vfs, opts).map_err(db_err)
        } else {
            let mut opts = DbOptions::read_write();
            opts.create_if_missing = create;
            opts.busy_timeout_ms = busy_timeout_ms;
            DbEngine::open(vfs, opts).map_err(db_err)
        }
    })?;
    Ok(Database { engine })
}

impl Database {
    fn write_tx(&self, py: Python<'_>, try_only: bool) -> PyResult<WriteTx> {
        let eng = Arc::clone(&self.engine);
        let tx = py.detach(move || {
            if try_only {
                eng.try_begin_write()
            } else {
                eng.begin_write()
            }
            .map_err(tx_err)
        })?;
        Ok(WriteTx::new(tx))
    }
}

pymethods_with_ctx!(exit(self, py, _exc) Database => { self.close(py)?; } {
    fn read(&self, py: Python<'_>) -> PyResult<ReadTx> {
        let eng = Arc::clone(&self.engine);
        Ok(ReadTx {
            inner: Mutex::new(Some(Arc::new(
                py.detach(move || eng.begin_read().map_err(db_err))?,
            ))),
        })
    }
    fn write(&self, py: Python<'_>) -> PyResult<WriteTx> {
        self.write_tx(py, false)
    }
    fn try_write(&self, py: Python<'_>) -> PyResult<WriteTx> {
        self.write_tx(py, true)
    }
    fn optimistic(&self, py: Python<'_>) -> PyResult<OptimisticTx> {
        let eng = Arc::clone(&self.engine);
        let tx = py.detach(move || eng.begin_optimistic_tx().map_err(tx_err))?;
        Ok(OptimisticTx::new(tx))
    }

    fn tables(&self, py: Python<'_>) -> Vec<String> {
        let eng = Arc::clone(&self.engine);
        py.detach(move || eng.list_tables().into_iter().map(|t| t.name).collect())
    }

    #[pyo3(signature = (table=None))]
    fn indexes(&self, py: Python<'_>, table: Option<&str>) -> PyResult<Py<PyAny>> {
        let eng = Arc::clone(&self.engine);
        let (indexes, tables) = py.detach(move || (eng.list_indexes(), eng.list_tables()));
        let table_refs: Vec<&TableDef> = tables.iter().collect();
        indexes_to_pylist(py, &indexes, &table_refs, table)
    }

    fn status(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
        let eng = Arc::clone(&self.engine);
        let st = py.detach(move || eng.status());
        status_to_pydict(py, &st)
    }

    #[pyo3(signature = (*, budget_bytes=None))]
    fn compact(&self, py: Python<'_>, budget_bytes: Option<usize>) -> PyResult<Py<PyAny>> {
        let eng = Arc::clone(&self.engine);
        let stats = py.detach(move || {
            match budget_bytes {
                Some(b) => eng.step_maintenance(b),
                None => eng.compact_all(),
            }
            .map_err(db_err)
        })?;
        compact_stats_to_pydict(py, &stats)
    }

    fn verify(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
        let eng = Arc::clone(&self.engine);
        let report = py.detach(move || eng.verify().map_err(db_err))?;
        verify_report_to_pydict(py, &report)
    }

    fn refresh(&self, py: Python<'_>) -> PyResult<bool> {
        let eng = Arc::clone(&self.engine);
        py.detach(move || eng.refresh().map_err(db_err))
    }

    #[pyo3(signature = (table, name, cols, *, kind="unique", weights=None))]
    fn create_index(
        &self,
        py: Python<'_>,
        table: &str,
        name: &str,
        cols: Vec<String>,
        kind: &str,
        weights: Option<Vec<f64>>,
    ) -> PyResult<u32> {
        let ikind = parse_index_kind(kind)?;
        let ws = quantize_index_weights(ikind, cols.len(), weights.as_deref().unwrap_or(&[]))
            .map_err(db_err)?;
        let (eng, table_owned, name_owned) =
            (Arc::clone(&self.engine), table.to_owned(), name.to_owned());
        py.detach(move || {
            let def = eng
                .table_def(&table_owned)
                .ok_or_else(|| SturyError::new_err(format!("table `{table_owned}` not found")))?;
            let col_ids = resolve_index_cols(&def, &cols)?;
            eng.create_index_with_weights(&def.name, &name_owned, col_ids, ikind, ws)
                .map_err(tx_err)
        })
    }

    fn drop_index(&self, py: Python<'_>, name: &str) -> PyResult<()> {
        let (eng, name_owned) = (Arc::clone(&self.engine), name.to_owned());
        py.detach(move || eng.drop_index(&name_owned).map_err(tx_err))
    }

    #[pyo3(signature = (table, index, query, *, limit=20, require_all_terms=false, k1=1.2, b=0.75, weights=None))]
    #[allow(clippy::too_many_arguments)]
    fn search(
        &self,
        py: Python<'_>,
        table: &str,
        index: &str,
        query: &str,
        limit: usize,
        require_all_terms: bool,
        k1: f64,
        b: f64,
        weights: Option<Vec<f64>>,
    ) -> PyResult<Py<PyAny>> {
        let (eng, tbl, idx_name, q) = (
            Arc::clone(&self.engine),
            table.to_owned(),
            index.to_owned(),
            query.to_owned(),
        );
        let (def, hits) = py.detach(move || {
            let rtx = eng.begin_read().map_err(db_err)?;
            let def = rtx
                .table_def(&tbl)
                .ok_or_else(|| SturyError::new_err(format!("table `{tbl}` not found")))?;
            let idx = rtx
                .table_indexes(def.table_id)
                .into_iter()
                .find(|i| i.name == idx_name)
                .ok_or_else(|| SturyError::new_err(format!("index `{idx_name}` not found")))?;
            let opts = validate_search_args(&idx, limit, require_all_terms, k1, b, weights)?;
            let hits = rtx.search(&tbl, &idx_name, &q, &opts).map_err(db_err)?;
            Ok::<_, PyErr>((def, hits))
        })?;
        search_hits_to_pylist(py, &def, hits)
    }

    #[pyo3(signature = (sql, *, params=None))]
    fn query_arrow(
        &self,
        py: Python<'_>,
        sql: &str,
        params: Option<&Bound<'_, PyDict>>,
    ) -> PyResult<RecordBatchStream> {
        let bound_params = extract_params(params)?;
        let (eng, sql_owned) = (Arc::clone(&self.engine), sql.to_owned());
        py.detach(move || {
            let qeng = attach_db_tables(QueryEngine::new(), eng).map_err(db_err)?;
            compile_stream_with_params(qeng, &sql_owned, bound_params)
        })
    }

    #[pyo3(signature = (sql, *, params=None))]
    fn query(
        &self,
        py: Python<'_>,
        sql: &str,
        params: Option<&Bound<'_, PyDict>>,
    ) -> PyResult<Py<PyAny>> {
        self.query_arrow(py, sql, params)?
            .read_all(py)?
            .to_pylist(py)
    }

    fn close(&self, py: Python<'_>) -> PyResult<()> {
        let eng = Arc::clone(&self.engine);
        py.detach(move || eng.close().map_err(db_err))
    }
});

/// Snapshot Isolation MVCC read transaction (`with db.read() as r:`).
#[pyclass(frozen, module = "stury")]
pub struct ReadTx {
    inner: Mutex<Option<Arc<stury::ops::store::ReadTx>>>,
}

impl ReadTx {
    fn clone_arc(&self) -> PyResult<Arc<stury::ops::store::ReadTx>> {
        let guard = self
            .inner
            .lock()
            .map_err(|_| SturyError::new_err("ReadTx lock poisoned"))?;
        guard
            .as_ref()
            .map(Arc::clone)
            .ok_or_else(|| SturyError::new_err("ReadTx is closed"))
    }

    fn with_table<T>(
        &self,
        table: &str,
        f: impl FnOnce(&stury::ops::store::ReadTx, TableDef) -> PyResult<T>,
    ) -> PyResult<T> {
        let tx = self.clone_arc()?;
        let def = tx
            .table_def(table)
            .ok_or_else(|| SturyError::new_err(format!("table `{table}` not found")))?;
        f(&tx, def)
    }
}

pymethods_with_ctx!(closeable ReadTx {
    #[getter]
    fn read_seq(&self) -> PyResult<u64> {
        Ok(self.clone_arc()?.read_seq())
    }

    fn tables(&self, py: Python<'_>) -> PyResult<Vec<String>> {
        let tx = self.clone_arc()?;
        Ok(py.detach(move || tx.tables().into_iter().map(|t| t.name).collect()))
    }

    #[pyo3(signature = (table=None))]
    fn indexes(&self, py: Python<'_>, table: Option<&str>) -> PyResult<Py<PyAny>> {
        let tx = self.clone_arc()?;
        let (indexes, tables) = py.detach(move || (tx.indexes(), tx.tables()));
        let table_refs: Vec<&TableDef> = tables.iter().collect();
        indexes_to_pylist(py, &indexes, &table_refs, table)
    }

    fn get(
        &self,
        py: Python<'_>,
        table: &str,
        pk: &Bound<'_, PyAny>,
    ) -> PyResult<Option<Py<PyAny>>> {
        let (pk_raw, table_owned) = (py_to_scalar(pk)?, table.to_owned());
        let res = py.detach(move || {
            self.with_table(&table_owned, |tx, def| {
                let row = tx
                    .get(&table_owned, &decode_pk_scalar(&def, pk_raw).map_err(ffi_err)?)
                    .map_err(db_err)?;
                Ok(row.map(|r| (def, r)))
            })
        })?;
        res.map(|(def, row)| row_to_pydict(py, &def, &row)).transpose()
    }

    fn get_by_index(
        &self,
        py: Python<'_>,
        table: &str,
        index: &str,
        key: &Bound<'_, PyAny>,
    ) -> PyResult<Py<PyAny>> {
        let (key_raw, table_owned, index_owned) =
            (py_to_scalar(key)?, table.to_owned(), index.to_owned());
        let (def, rows) = py.detach(move || {
            self.with_table(&table_owned, |tx, def| {
                let idx = tx
                    .table_indexes(def.table_id)
                    .into_iter()
                    .find(|i| i.name == index_owned)
                    .ok_or_else(|| {
                        SturyError::new_err(format!("index `{index_owned}` not found"))
                    })?;
                if !matches!(idx.kind, IndexKind::Unique | IndexKind::Secondary) {
                    return Err(SturyError::new_err(
                        "get_by_index requires a unique or secondary index",
                    ));
                }
                let key_vals = decode_index_key_scalar(&def, &idx, key_raw).map_err(ffi_err)?;
                let rows = tx
                    .get_by_index(&table_owned, &index_owned, &key_vals)
                    .map_err(db_err)?;
                Ok((def, rows))
            })
        })?;
        rows_to_pylist(py, &def, &rows)
    }

    fn scan(&self, py: Python<'_>, table: &str) -> PyResult<Py<PyAny>> {
        let table_owned = table.to_owned();
        let (def, rows) = py.detach(move || {
            self.with_table(&table_owned, |tx, def| {
                Ok((def, tx.scan_rows(&table_owned).map_err(db_err)?.collect::<Vec<_>>()))
            })
        })?;
        rows_to_pylist(py, &def, &rows)
    }

    #[pyo3(signature = (table, index, query, *, limit=20, require_all_terms=false, k1=1.2, b=0.75, weights=None))]
    #[allow(clippy::too_many_arguments)]
    fn search(
        &self,
        py: Python<'_>,
        table: &str,
        index: &str,
        query: &str,
        limit: usize,
        require_all_terms: bool,
        k1: f64,
        b: f64,
        weights: Option<Vec<f64>>,
    ) -> PyResult<Py<PyAny>> {
        let (tbl, idx_name, q) = (table.to_owned(), index.to_owned(), query.to_owned());
        let (def, hits) = py.detach(move || {
            self.with_table(&tbl, |tx, def| {
                let idx = tx
                    .table_indexes(def.table_id)
                    .into_iter()
                    .find(|i| i.name == idx_name)
                    .ok_or_else(|| SturyError::new_err(format!("index `{idx_name}` not found")))?;
                let opts = validate_search_args(&idx, limit, require_all_terms, k1, b, weights)?;
                let hits = tx.search(&tbl, &idx_name, &q, &opts).map_err(db_err)?;
                Ok((def, hits))
            })
        })?;
        search_hits_to_pylist(py, &def, hits)
    }

    #[pyo3(signature = (sql, *, params=None))]
    fn query_arrow(
        &self,
        py: Python<'_>,
        sql: &str,
        params: Option<&Bound<'_, PyDict>>,
    ) -> PyResult<RecordBatchStream> {
        let tx = self.clone_arc()?;
        let bound_params = extract_params(params)?;
        let sql_owned = sql.to_owned();
        py.detach(move || {
            let qeng = attach_read_tx_tables(QueryEngine::new(), tx).map_err(db_err)?;
            compile_stream_with_params(qeng, &sql_owned, bound_params)
        })
    }

    #[pyo3(signature = (sql, *, params=None))]
    fn query(
        &self,
        py: Python<'_>,
        sql: &str,
        params: Option<&Bound<'_, PyDict>>,
    ) -> PyResult<Py<PyAny>> {
        self.query_arrow(py, sql, params)?
            .read_all(py)?
            .to_pylist(py)
    }
});

macro_rules! impl_rw_tx {
    ($py_ty:ident, $inner_ty:ty, $poison:literal, $closed:literal $(; $($extra:tt)*)?) => {
        impl $py_ty {
            fn new(tx: $inner_ty) -> Self {
                Self {
                    inner: Mutex::new(Some(tx)),
                }
            }

            fn with_tx<R>(&self, f: impl FnOnce(&mut $inner_ty) -> PyResult<R>) -> PyResult<R> {
                with_locked_mut(&self.inner, $poison, $closed, f)
            }

            fn with_table<R>(
                &self,
                table: &str,
                f: impl FnOnce(&mut $inner_ty, TableDef) -> PyResult<R>,
            ) -> PyResult<R> {
                self.with_tx(|tx| {
                    let def = tx
                        .table_def(table)
                        .ok_or_else(|| SturyError::new_err(format!("table `{table}` not found")))?;
                    f(tx, def)
                })
            }

            fn take_tx(&self) -> PyResult<Option<$inner_ty>> {
                Ok(self
                    .inner
                    .lock()
                    .map_err(|_| SturyError::new_err($poison))?
                    .take())
            }
        }

        pymethods_with_ctx!(exit(self, py, exc_type) $py_ty => {
            let has_exc = exc_type.is_some();
            py.detach(|| -> PyResult<()> {
                if let Some(tx) = self.take_tx()? {
                    if has_exc { tx.abort(); } else { tx.commit().map_err(tx_err)?; }
                }
                Ok(())
            })?;
        } {
            $($($extra)*)?

            fn create_table(
                &self,
                py: Python<'_>,
                table: &str,
                columns: &Bound<'_, PyList>,
            ) -> PyResult<()> {
                let (specs, pk_cols) = parse_columns_spec(columns)?;
                let table_owned = table.to_owned();
                py.detach(move || {
                    self.with_tx(|tx| {
                        tx.create_table(&table_owned, specs, pk_cols).map_err(tx_err)?;
                        Ok(())
                    })
                })
            }

            fn drop_table(&self, py: Python<'_>, table: &str) -> PyResult<()> {
                let table_owned = table.to_owned();
                py.detach(move || self.with_tx(|tx| tx.drop_table(&table_owned).map_err(tx_err)))
            }

            #[pyo3(signature = (table, name, cols, *, kind="unique", weights=None))]
            fn create_index(
                &self,
                py: Python<'_>,
                table: &str,
                name: &str,
                cols: Vec<String>,
                kind: &str,
                weights: Option<Vec<f64>>,
            ) -> PyResult<u32> {
                let ikind = parse_index_kind(kind)?;
                let ws = quantize_index_weights(ikind, cols.len(), weights.as_deref().unwrap_or(&[]))
                    .map_err(db_err)?;
                let (table_owned, name_owned) = (table.to_owned(), name.to_owned());
                py.detach(move || {
                    self.with_table(&table_owned, |tx, def| {
                        let col_ids = resolve_index_cols(&def, &cols)?;
                        tx.create_index_with_weights(&def.name, &name_owned, col_ids, ikind, ws)
                            .map_err(tx_err)
                    })
                })
            }

            fn drop_index(&self, py: Python<'_>, name: &str) -> PyResult<()> {
                let name_owned = name.to_owned();
                py.detach(move || self.with_tx(|tx| tx.drop_index(&name_owned).map_err(tx_err)))
            }

            fn put(&self, py: Python<'_>, table: &str, row: &Bound<'_, PyAny>) -> PyResult<()> {
                let (raw, table_owned) = (py_to_scalar(row)?, table.to_owned());
                py.detach(move || {
                    self.with_table(&table_owned, |tx, def| {
                        tx.put(&table_owned, decode_row_scalar(&def, raw).map_err(ffi_err)?)
                            .map_err(tx_err)
                    })
                })
            }

            fn delete(&self, py: Python<'_>, table: &str, pk: &Bound<'_, PyAny>) -> PyResult<()> {
                let (pk_raw, table_owned) = (py_to_scalar(pk)?, table.to_owned());
                py.detach(move || {
                    self.with_table(&table_owned, |tx, def| {
                        tx.delete(&table_owned, &decode_pk_scalar(&def, pk_raw).map_err(ffi_err)?)
                            .map_err(tx_err)
                    })
                })
            }

            fn get(
                &self,
                py: Python<'_>,
                table: &str,
                pk: &Bound<'_, PyAny>,
            ) -> PyResult<Option<Py<PyAny>>> {
                let (pk_raw, table_owned) = (py_to_scalar(pk)?, table.to_owned());
                let res = py.detach(move || {
                    self.with_table(&table_owned, |tx, def| {
                        let row = tx
                            .get(&table_owned, &decode_pk_scalar(&def, pk_raw).map_err(ffi_err)?)
                            .map_err(db_err)?;
                        Ok(row.map(|r| (def, r)))
                    })
                })?;
                res.map(|(def, row)| row_to_pydict(py, &def, &row)).transpose()
            }

            fn savepoint(&self) -> PyResult<usize> {
                self.with_tx(|tx| Ok(tx.savepoint()))
            }

            fn rollback_to(&self, py: Python<'_>, sp: usize) -> PyResult<()> {
                py.detach(|| {
                    self.with_tx(|tx| {
                        tx.rollback_to(sp);
                        Ok(())
                    })
                })
            }

            fn commit(&self, py: Python<'_>) -> PyResult<u64> {
                py.detach(|| {
                    self.take_tx()?
                        .ok_or_else(|| SturyError::new_err($closed))?
                        .commit()
                        .map_err(tx_err)
                })
            }

            fn abort(&self, py: Python<'_>) {
                py.detach(|| {
                    if let Ok(Some(tx)) = self.take_tx() {
                        tx.abort();
                    }
                });
            }
        });
    };
}

/// Exclusive read-write transaction (`with db.write() as w:` / `with db.try_write() as w:`).
#[pyclass(frozen, module = "stury")]
pub struct WriteTx {
    inner: Mutex<Option<stury::ops::store::WriteTx>>,
}

impl_rw_tx!(
    WriteTx,
    stury::ops::store::WriteTx,
    "WriteTx lock poisoned",
    "WriteTx already finished"
);

/// Optimistic Snapshot Isolation transaction (`with db.optimistic() as tx:`) enforcing
/// First-Committer-Wins at `commit()`. Conflicts raise `SturyConflictError`.
#[pyclass(frozen, module = "stury")]
pub struct OptimisticTx {
    inner: Mutex<Option<stury::ops::store::OptimisticTx>>,
}

impl_rw_tx!(
    OptimisticTx,
    stury::ops::store::OptimisticTx,
    "OptimisticTx lock poisoned",
    "OptimisticTx already finished";

    #[getter]
    fn read_seq(&self) -> PyResult<u64> {
        self.with_tx(|tx| Ok(tx.read_seq()))
    }

    fn get_for_update(
        &self,
        py: Python<'_>,
        table: &str,
        pk: &Bound<'_, PyAny>,
    ) -> PyResult<Option<Py<PyAny>>> {
        let (pk_raw, table_owned) = (py_to_scalar(pk)?, table.to_owned());
        let res = py.detach(move || {
            self.with_table(&table_owned, |tx, def| {
                let row = tx
                    .get_for_update(
                        &table_owned,
                        &decode_pk_scalar(&def, pk_raw).map_err(ffi_err)?,
                    )
                    .map_err(db_err)?;
                Ok(row.map(|r| (def, r)))
            })
        })?;
        res.map(|(def, row)| row_to_pydict(py, &def, &row)).transpose()
    }
);
