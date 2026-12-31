//! Embedded ACID/MVCC `.dbsty/` directory database C ABI (`stury_db_*`).
//!
//! Uses owned `'static` `DbEngine`, `ReadTx`, and `WriteTx` handles (zero self-referential hacks)
//! and supports non-blocking `stury_db_try_begin_write` returning `STURY_ERR_BUSY`.

use std::ffi::c_char;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use stury::engine::vm::JqRunConfig;
use stury::host::{AtomicCancelToken, OsStoreVfs};
use stury::model::columnar::{LogicalType, ScalarValue, TimeUnit, TimezoneTable};
use stury::ops::query::{QueryEngine, QueryPlan, SqRunOptions};
use stury::ops::store::{
    ColumnSpec, DbEngine, DbOptions, IndexDef, IndexKind, ReadTx, SearchOptions, TableDef, TxError,
    WriteTx, attach_db_tables, decode_key_scalar,
};

use crate::arrow::ArrowArrayStream;
use crate::arrow::stream::stream_from_query_plan_with_cancel_with_tz;
use crate::bytes::{
    SturyBytes, check_out_ptr, opt_bytes, req_bytes, req_str, write_json_out, write_out,
};
use crate::error::{FfiError, PoisonableHandle, STURY_ERR_SYNTAX, SturyErr};
use crate::ops::{STURY_LANG_JQ, STURY_LANG_SQ, SturyLang, scalar_to_json_bytes};
use crate::{ffi_free_fn, ffi_guard, impl_poisonable, sv_obj};

/// Open flags for [`stury_db_open`].
pub const STURY_DB_CREATE: u32 = 1 << 0;
pub const STURY_DB_READ_ONLY: u32 = 1 << 1;

/// Secondary/search index kind selector (`stury_db_index_kind_t`) for [`stury_db_index_add`].
pub type SturyDbIndexKind = u32;
pub const STURY_DB_INDEX_UNIQUE: SturyDbIndexKind = 0;
pub const STURY_DB_INDEX_SECONDARY: SturyDbIndexKind = 1;
pub const STURY_DB_INDEX_SEARCH: SturyDbIndexKind = 2;

/// Opaque `.dbsty/` database engine handle (`stury_db_t`).
pub struct SturyDb {
    engine: Arc<DbEngine>,
    poisoned: AtomicBool,
}

/// Opaque Snapshot Isolation read transaction handle (`stury_db_read_t`).
pub struct SturyDbRead {
    tx: ReadTx,
    poisoned: AtomicBool,
}

/// Opaque exclusive write transaction handle (`stury_db_write_t`), owning `'static` [`WriteTx`].
pub struct SturyDbWrite {
    tx: WriteTx,
    poisoned: AtomicBool,
}

impl_poisonable!(SturyDb, SturyDbRead, SturyDbWrite);

fn parse_json_scalar(bytes: &[u8]) -> Result<ScalarValue, FfiError> {
    let tape = stury::formats::json::build(bytes)
        .map_err(|e| FfiError::new(STURY_ERR_SYNTAX, format!("invalid JSON argument: {e}")))?;
    Ok(tape.to_scalar(0))
}

pub fn decode_pk_scalar(def: &TableDef, raw: ScalarValue) -> Result<Vec<ScalarValue>, FfiError> {
    decode_key_scalar(def, &def.pk_cols, raw, true).map_err(FfiError::from)
}

fn decode_pk_values(def: &TableDef, pk_json: &[u8]) -> Result<Vec<ScalarValue>, FfiError> {
    decode_pk_scalar(def, parse_json_scalar(pk_json)?)
}

pub fn decode_index_key_scalar(
    def: &TableDef,
    idx: &IndexDef,
    raw: ScalarValue,
) -> Result<Vec<ScalarValue>, FfiError> {
    decode_key_scalar(def, &idx.cols, raw, true).map_err(FfiError::from)
}

pub fn decode_row_scalar(def: &TableDef, raw: ScalarValue) -> Result<Vec<ScalarValue>, FfiError> {
    stury::ops::store::decode_row_scalar(def, raw, true).map_err(FfiError::from)
}

fn decode_row_values(def: &TableDef, row_json: &[u8]) -> Result<Vec<ScalarValue>, FfiError> {
    decode_row_scalar(def, parse_json_scalar(row_json)?)
}

pub fn parse_logical_type_name(name: &str) -> Result<LogicalType, FfiError> {
    match name.to_ascii_lowercase().as_str() {
        "bool" | "boolean" => Ok(LogicalType::Bool),
        "i32" | "int32" | "int" => Ok(LogicalType::Int32),
        "i64" | "int64" | "bigint" => Ok(LogicalType::Int64),
        "u64" | "uint64" => Ok(LogicalType::UInt64),
        "f64" | "float64" | "double" | "float" => Ok(LogicalType::Float64),
        "utf8" | "string" | "text" | "str" => Ok(LogicalType::Utf8),
        "binary" | "bytes" | "blob" => Ok(LogicalType::Binary),
        "date32" | "date" => Ok(LogicalType::Date32),
        "timestamp" | "timestamp_us" => Ok(LogicalType::Timestamp64 {
            unit: TimeUnit::Microsecond,
            tz_id: 1,
        }),
        "decimal" => Ok(LogicalType::Decimal {
            precision: 38,
            scale: 6,
        }),
        "variant" | "json" => Ok(LogicalType::Variant),
        other => {
            if let Some(inner) = other
                .strip_prefix("decimal(")
                .and_then(|s| s.strip_suffix(')'))
                && let Some((p_str, s_str)) = inner.split_once(',')
                && let (Ok(precision), Ok(scale)) =
                    (p_str.trim().parse::<u8>(), s_str.trim().parse::<i8>())
                && (1..=38).contains(&precision)
            {
                return Ok(LogicalType::Decimal { precision, scale });
            }
            Err(FfiError::invalid_arg(format!(
                "unsupported column type `{other}`"
            )))
        }
    }
}

fn require_table(def: Option<TableDef>, name: &str) -> Result<TableDef, FfiError> {
    def.ok_or_else(|| FfiError::not_found(format!("table `{name}` not found")))
}

/// Parses a JSON/structured column specification array into `(Vec<ColumnSpec>, pk_cols)`.
pub fn parse_columns_spec_scalar(
    parsed: ScalarValue,
) -> Result<(Vec<ColumnSpec>, Vec<usize>), FfiError> {
    let ScalarValue::List(items) = parsed else {
        return Err(FfiError::invalid_arg(
            "cols_json must be a JSON array of column objects",
        ));
    };
    let mut cols = Vec::with_capacity(items.len());
    let mut pk_cols = Vec::new();
    for (idx, item) in items.into_iter().enumerate() {
        let ScalarValue::Struct(fields) = item else {
            return Err(FfiError::invalid_arg("each column spec must be an object"));
        };
        let (mut cname, mut ctype, mut nullable, mut is_pk) = (None, None, true, false);
        for (k, v) in fields {
            match k.as_ref() {
                "name" => match v {
                    ScalarValue::Utf8(s) => cname = Some(s),
                    _ => return Err(FfiError::invalid_arg("column `name` must be a string")),
                },
                "type" => match v {
                    ScalarValue::Utf8(s) => ctype = Some(s),
                    _ => return Err(FfiError::invalid_arg("column `type` must be a string")),
                },
                "nullable" => match v {
                    ScalarValue::Bool(b) => nullable = b,
                    _ => return Err(FfiError::invalid_arg("column `nullable` must be a bool")),
                },
                "pk" => match v {
                    ScalarValue::Bool(b) => is_pk = b,
                    _ => return Err(FfiError::invalid_arg("column `pk` must be a bool")),
                },
                _ => {}
            }
        }
        let name = cname.ok_or_else(|| FfiError::invalid_arg("column missing `name`"))?;
        let ty_str = ctype.ok_or_else(|| FfiError::invalid_arg("column missing `type`"))?;
        let logical_type = parse_logical_type_name(&ty_str)?;
        if is_pk {
            nullable = false;
            pk_cols.push(idx);
        }
        cols.push(ColumnSpec {
            name,
            logical_type,
            nullable,
        });
    }
    if pk_cols.is_empty() && !cols.is_empty() {
        cols[0].nullable = false;
        pk_cols.push(0);
    }
    Ok((cols, pk_cols))
}

/// Parses a human-readable `.dbsty/` index kind name (`unique`, `secondary`, `search`).
pub fn parse_index_kind(kind: &str) -> Result<IndexKind, FfiError> {
    match kind.to_ascii_lowercase().as_str() {
        "unique" => Ok(IndexKind::Unique),
        "secondary" => Ok(IndexKind::Secondary),
        "search" => Ok(IndexKind::Search),
        other => Err(FfiError::invalid_arg(format!(
            "unsupported index kind `{other}` (expected 'unique', 'secondary', or 'search')"
        ))),
    }
}

/// Resolves column names (exact match first, then ASCII case-insensitive) into unique column indices.
pub fn resolve_index_cols(def: &TableDef, cols: &[&str]) -> Result<Vec<usize>, FfiError> {
    if cols.is_empty() {
        return Err(FfiError::invalid_arg("cols must list at least 1 column"));
    }
    let mut out = Vec::with_capacity(cols.len());
    for &name in cols {
        let pos = def
            .columns
            .iter()
            .position(|c| c.name == name)
            .or_else(|| {
                def.columns
                    .iter()
                    .position(|c| c.name.eq_ignore_ascii_case(name))
            })
            .ok_or_else(|| {
                FfiError::not_found(format!("column `{name}` not found in table `{}`", def.name))
            })?;
        if out.contains(&pos) {
            return Err(FfiError::invalid_arg(format!(
                "duplicate index column `{name}`"
            )));
        }
        out.push(pos);
    }
    Ok(out)
}

/// Binds SQL query parameters onto `eng`, compiles `sql`, and verifies every referenced `$param`
/// has a binding.
pub fn compile_sql_with_params(
    mut eng: QueryEngine,
    sql: &str,
    params: Vec<(String, ScalarValue)>,
) -> Result<(QueryEngine, QueryPlan), FfiError> {
    let bound_names: Vec<String> = params.iter().map(|(k, _)| k.clone()).collect();
    for (name, val) in params {
        eng = eng.with_param(&name, val);
    }
    let plan = eng
        .compile_sql(sql)
        .map_err(|e| FfiError::query(e.to_string()))?;
    if let Some(missing) = plan
        .param_names
        .iter()
        .find(|n| !bound_names.iter().any(|b| b == *n))
    {
        return Err(FfiError::query(format!(
            "missing query parameter binding: '${missing}'"
        )));
    }
    Ok((eng, plan))
}

/// Opens (or creates if `STURY_DB_CREATE` is set) a `.dbsty/` directory database at `path`.
///
/// # Safety
/// `path` must point to `path_len` readable UTF-8 bytes; `out_db` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_open(
    path: *const c_char,
    path_len: usize,
    flags: u32,
    out_db: *mut *mut SturyDb,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_db, "out_db")?;
        // SAFETY: Caller guarantees `path` is readable for `path_len` bytes.
        let path_str = unsafe { req_str(path, path_len, "path")? };
        if path_str.is_empty() {
            return Err(FfiError::invalid_arg("database path must not be empty"));
        }
        let read_only = (flags & STURY_DB_READ_ONLY) != 0;
        let create_if_missing = (flags & STURY_DB_CREATE) != 0;
        if create_if_missing && !read_only {
            std::fs::create_dir_all(path_str)
                .map_err(|e| FfiError::new(crate::error::STURY_ERR_IO, e.to_string()))?;
        }
        let vfs = Arc::new(OsStoreVfs::new(PathBuf::from(path_str)));
        let engine = if read_only {
            DbEngine::open_read_only(vfs, DbOptions::read_only())?
        } else {
            let mut opts = DbOptions::read_write();
            opts.create_if_missing = create_if_missing;
            DbEngine::open(vfs, opts)?
        };
        let handle = Box::new(SturyDb {
            engine,
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_db` was validated non-NULL above.
        unsafe { write_out(out_db, Box::into_raw(handle), "out_db") }
    })
}

/// Cleanly closes and frees a `stury_db_t` handle. NULL-safe.
///
/// # Safety
/// `db` must be NULL or a live pointer returned by `stury_db_open`, closed at most once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_close(db: *mut SturyDb) -> SturyErr {
    ffi_guard!({
        if db.is_null() {
            return Ok(());
        }
        // SAFETY: `db` was allocated via `Box::into_raw` in `stury_db_open`.
        let handle = unsafe { Box::from_raw(db) };
        handle.engine.close()?;
        Ok(())
    })
}

/// Begins a lock-free MVCC Snapshot Isolation read transaction on `db`.
///
/// # Safety
/// `db` and `out_tx` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_begin_read(
    db: *const SturyDb,
    out_tx: *mut *mut SturyDbRead,
) -> SturyErr {
    ffi_guard!(ref db, |d| {
        check_out_ptr(out_tx, "out_tx")?;
        let tx = d.engine.begin_read()?;
        let handle = Box::new(SturyDbRead {
            tx,
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_tx` was validated non-NULL above.
        unsafe { write_out(out_tx, Box::into_raw(handle), "out_tx") }
    })
}

/// Point-fetches a row by primary key (`pk_json`: single JSON scalar or JSON array of PK values)
/// from `table` at `tx`'s MVCC snapshot.
///
/// Sets `*out_found` to `true` and writes a JSON object into `*out_row_json` (if non-NULL) when
/// present; sets `*out_found = false` and clears `*out_row_json` when absent.
///
/// # Safety
/// `tx`, `table`, `pk_json`, and `out_found` must be valid pointers; `out_row_json` may be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_read_get(
    tx: *const SturyDbRead,
    table: *const c_char,
    table_len: usize,
    pk_json: *const u8,
    pk_json_len: usize,
    out_found: *mut bool,
    out_row_json: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!(ref tx, |r| {
        check_out_ptr(out_found, "out_found")?;
        // SAFETY: Caller guarantees `table` and `pk_json` are readable for their lengths.
        let table_name = unsafe { req_str(table, table_len, "table")? };
        // SAFETY: Same as above.
        let pk_bytes = unsafe { req_bytes(pk_json, pk_json_len, "pk_json")? };
        let def = require_table(r.tx.table_def(table_name), table_name)?;
        let pk = decode_pk_values(&def, pk_bytes)?;
        match r.tx.get(table_name, &pk)? {
            Some(row) => {
                // Serialize row JSON before writing any out-param so errors leave outputs untouched.
                let json = if !out_row_json.is_null() {
                    Some(scalar_to_json_bytes(&row_to_struct(&def, row))?)
                } else {
                    None
                };
                // SAFETY: `out_found` was validated non-NULL above.
                unsafe { out_found.write(true) };
                if let Some(bytes) = json {
                    // SAFETY: Caller guarantees non-NULL `out_row_json` is writable.
                    unsafe { out_row_json.write(SturyBytes::from_vec(bytes)) };
                }
                Ok(())
            }
            None => {
                // SAFETY: `out_found` was validated non-NULL above.
                unsafe { out_found.write(false) };
                if !out_row_json.is_null() {
                    // SAFETY: Caller guarantees non-NULL `out_row_json` is writable.
                    unsafe { out_row_json.write(SturyBytes::empty()) };
                }
                Ok(())
            }
        }
    })
}

ffi_free_fn!(
    /// Releases a `stury_db_read_t` snapshot handle. NULL-safe.
    /// # Safety
    /// `ptr` must be NULL or returned by `stury_db_begin_read`, freed at most once.
    stury_db_read_free,
    SturyDbRead
);

unsafe fn begin_write_with(
    db: *const SturyDb,
    out_tx: *mut *mut SturyDbWrite,
    open_tx: impl FnOnce(&Arc<DbEngine>) -> Result<WriteTx, TxError>,
) -> SturyErr {
    ffi_guard!(ref db, |d| {
        check_out_ptr(out_tx, "out_tx")?;
        let tx = open_tx(&d.engine)?;
        let handle = Box::new(SturyDbWrite {
            tx,
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_tx` was validated non-NULL above.
        unsafe { write_out(out_tx, Box::into_raw(handle), "out_tx") }
    })
}

/// Begins an exclusive read-write transaction on `db` (blocks until any prior writer finishes).
///
/// # Safety
/// `db` and `out_tx` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_begin_write(
    db: *const SturyDb,
    out_tx: *mut *mut SturyDbWrite,
) -> SturyErr {
    // SAFETY: Forwarding pointer validity contract from caller.
    unsafe { begin_write_with(db, out_tx, DbEngine::begin_write) }
}

/// Non-blocking variant of [`stury_db_begin_write`]: returns `STURY_ERR_BUSY` immediately if
/// another exclusive write transaction is already active.
///
/// # Safety
/// `db` and `out_tx` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_try_begin_write(
    db: *const SturyDb,
    out_tx: *mut *mut SturyDbWrite,
) -> SturyErr {
    // SAFETY: Forwarding pointer validity contract from caller.
    unsafe { begin_write_with(db, out_tx, DbEngine::try_begin_write) }
}

/// Creates a table inside `tx` from a JSON column specification array:
/// `[{"name":"id","type":"int64","pk":true,"nullable":false}, ...]`.
///
/// # Safety
/// `tx`, `table`, and `cols_json` must be valid pointers for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_write_create_table(
    tx: *mut SturyDbWrite,
    table: *const c_char,
    table_len: usize,
    cols_json: *const u8,
    cols_json_len: usize,
) -> SturyErr {
    ffi_guard!(mut tx, |w| {
        // SAFETY: Caller guarantees `table` and `cols_json` are readable for their lengths.
        let table_name = unsafe { req_str(table, table_len, "table")? };
        // SAFETY: Same as above.
        let spec_bytes = unsafe { req_bytes(cols_json, cols_json_len, "cols_json")? };
        let (cols, pk_cols) = parse_columns_spec_scalar(parse_json_scalar(spec_bytes)?)?;
        let _table_id = w.tx.create_table(table_name, cols, pk_cols)?;
        Ok(())
    })
}

/// Inserts or replaces a row in `table` inside `tx` (`row_json`: JSON object or JSON array).
///
/// # Safety
/// `tx`, `table`, and `row_json` must be valid pointers for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_write_put(
    tx: *mut SturyDbWrite,
    table: *const c_char,
    table_len: usize,
    row_json: *const u8,
    row_json_len: usize,
) -> SturyErr {
    ffi_guard!(mut tx, |w| {
        // SAFETY: Caller guarantees `table` and `row_json` are readable for their lengths.
        let table_name = unsafe { req_str(table, table_len, "table")? };
        // SAFETY: Same as above.
        let row_bytes = unsafe { req_bytes(row_json, row_json_len, "row_json")? };
        let def = require_table(w.tx.table_def(table_name), table_name)?;
        let row = decode_row_values(&def, row_bytes)?;
        w.tx.put(table_name, row)?;
        Ok(())
    })
}

/// Deletes the row identified by `pk_json` from `table` inside `tx`.
///
/// # Safety
/// `tx`, `table`, and `pk_json` must be valid pointers for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_write_delete(
    tx: *mut SturyDbWrite,
    table: *const c_char,
    table_len: usize,
    pk_json: *const u8,
    pk_json_len: usize,
) -> SturyErr {
    ffi_guard!(mut tx, |w| {
        // SAFETY: Caller guarantees `table` and `pk_json` are readable for their lengths.
        let table_name = unsafe { req_str(table, table_len, "table")? };
        // SAFETY: Same as above.
        let pk_bytes = unsafe { req_bytes(pk_json, pk_json_len, "pk_json")? };
        let def = require_table(w.tx.table_def(table_name), table_name)?;
        let pk = decode_pk_values(&def, pk_bytes)?;
        w.tx.delete(table_name, &pk)?;
        Ok(())
    })
}

/// Commits and consumes `tx` (always frees `tx`, even if commit returns an error).
///
/// # Safety
/// `tx` must be a valid non-NULL pointer returned by `stury_db_begin_write` /
/// `stury_db_try_begin_write` and must not be used after this call. `out_commit_seq_opt` may be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_write_commit(
    tx: *mut SturyDbWrite,
    out_commit_seq_opt: *mut u64,
) -> SturyErr {
    ffi_guard!({
        if tx.is_null() {
            return Err(FfiError::invalid_arg("NULL write transaction handle"));
        }
        // SAFETY: Caller transfers sole ownership of `tx` to `stury_db_write_commit`.
        let handle = unsafe { Box::from_raw(tx) };
        if handle.is_poisoned() {
            return Err(FfiError::new(
                crate::error::STURY_ERR_POISONED,
                "write transaction handle is poisoned",
            ));
        }
        let seq = handle.tx.commit()?;
        if !out_commit_seq_opt.is_null() {
            // SAFETY: Caller guarantees non-NULL `out_commit_seq_opt` is writable.
            unsafe { out_commit_seq_opt.write(seq) };
        }
        Ok(())
    })
}

/// Aborts and frees `tx`, discarding all uncommitted mutations. NULL-safe.
///
/// # Safety
/// `tx` must be NULL or a live pointer returned by `stury_db_begin_write` /
/// `stury_db_try_begin_write`, freed at most once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_write_abort(tx: *mut SturyDbWrite) {
    ffi_guard!(ret: (), {
        if !tx.is_null() {
            // SAFETY: `tx` was allocated via `Box::into_raw` in `stury_db_*begin_write`.
            let handle = unsafe { Box::from_raw(tx) };
            handle.tx.abort();
        }
    })
}

/// Executes a SQL query against all visible tables in `db` (pinned to a single MVCC snapshot) and
/// streams results as a zero-copy Apache Arrow `ArrowArrayStream`.
///
/// # Safety
/// `db`, `sql`, and `out_stream` must be valid pointers for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_query_stream(
    db: *const SturyDb,
    sql: *const c_char,
    sql_len: usize,
    out_stream: *mut ArrowArrayStream,
) -> SturyErr {
    // SAFETY: Forwarding pointer validity contract from caller.
    unsafe { stury_db_query_stream_params(db, sql, sql_len, std::ptr::null(), 0, out_stream) }
}

/// Executes a parameterized SQL query against all visible tables in `db` (pinned to a single MVCC
/// snapshot) and streams results as a zero-copy Apache Arrow `ArrowArrayStream`.
///
/// When non-empty, `params_json` must be a JSON object mapping parameter names (without `$`) to
/// scalar values. Passing `(NULL, 0)` executes the query without bound parameters.
///
/// # Safety
/// `db`, `sql`, and `out_stream` must be valid pointers for their declared lengths; if
/// `params_json_len > 0`, `params_json` must be readable for `params_json_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_query_stream_params(
    db: *const SturyDb,
    sql: *const c_char,
    sql_len: usize,
    params_json: *const u8,
    params_json_len: usize,
    out_stream: *mut ArrowArrayStream,
) -> SturyErr {
    ffi_guard!(ref db, |d| {
        check_out_ptr(out_stream, "out_stream")?;
        // SAFETY: Caller guarantees `sql` is readable for `sql_len` bytes.
        let sql_str = unsafe { req_str(sql, sql_len, "sql")? };
        // SAFETY: Caller guarantees `params_json` is readable for `params_json_len` bytes (or NULL, 0).
        let params_bytes = unsafe { opt_bytes(params_json, params_json_len, "params_json")? };
        let eng = attach_db_tables(QueryEngine::new(), Arc::clone(&d.engine))?;
        let params = if params_bytes.is_empty() {
            Vec::new()
        } else {
            let ScalarValue::Struct(fields) = parse_json_scalar(params_bytes)? else {
                return Err(FfiError::invalid_arg(
                    "params_json must be a JSON object mapping parameter names to values",
                ));
            };
            fields
                .into_iter()
                .map(|(k, v)| (k.into_string(), v))
                .collect()
        };
        let (eng, plan) = compile_sql_with_params(eng, sql_str, params)?;
        let stream = stream_from_query_plan_with_cancel_with_tz(
            eng,
            plan,
            Arc::new(AtomicCancelToken::new()),
            TimezoneTable::new(),
        )?;
        // SAFETY: `out_stream` was validated non-NULL above.
        unsafe { write_out(out_stream, stream, "out_stream") }
    })
}

/// Looks up all visible rows in `table` matching `key_json` on secondary/unique index `index_name`
/// at `tx`'s MVCC snapshot, returning a JSON array of row objects in `*out_rows_json`.
///
/// # Safety
/// `tx`, `table`, `index_name`, `key_json`, and `out_rows_json` must be valid pointers for their
/// declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_read_get_by_index(
    tx: *const SturyDbRead,
    table: *const c_char,
    table_len: usize,
    index_name: *const c_char,
    index_name_len: usize,
    key_json: *const u8,
    key_json_len: usize,
    out_rows_json: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!(ref tx, |r| {
        check_out_ptr(out_rows_json, "out_rows_json")?;
        // SAFETY: Caller guarantees slices are readable for their declared lengths.
        let (table_name, idx_name, key_bytes) = unsafe {
            (
                req_str(table, table_len, "table")?,
                req_str(index_name, index_name_len, "index_name")?,
                req_bytes(key_json, key_json_len, "key_json")?,
            )
        };
        let def = require_table(r.tx.table_def(table_name), table_name)?;
        let idx =
            r.tx.table_indexes(def.table_id)
                .into_iter()
                .find(|i| i.name == idx_name)
                .ok_or_else(|| FfiError::not_found(format!("index `{idx_name}` not found")))?;
        if !matches!(idx.kind, IndexKind::Unique | IndexKind::Secondary) {
            return Err(FfiError::invalid_arg(
                "get_by_index requires Unique or Secondary index",
            ));
        }
        let key_vals = decode_index_key_scalar(&def, &idx, parse_json_scalar(key_bytes)?)?;
        let rows =
            r.tx.get_by_index(table_name, idx_name, &key_vals)?
                .into_iter()
                .map(|row| row_to_struct(&def, row))
                .collect();
        // SAFETY: `out_rows_json` was validated non-NULL above.
        unsafe { write_json_out(out_rows_json, &ScalarValue::List(rows), "out_rows_json") }
    })
}

/// Records a savepoint handle inside write transaction `tx` for [`stury_db_write_rollback_to`].
///
/// # Safety
/// `tx` and `out_sp` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_write_savepoint(
    tx: *mut SturyDbWrite,
    out_sp: *mut usize,
) -> SturyErr {
    ffi_guard!(mut tx, |w| {
        check_out_ptr(out_sp, "out_sp")?;
        let sp = w.tx.savepoint();
        // SAFETY: `out_sp` was validated non-NULL above.
        unsafe { write_out(out_sp, sp, "out_sp") }
    })
}

/// Discards all mutations made in `tx` after savepoint `sp`.
///
/// # Safety
/// `tx` must be a valid non-NULL pointer returned by `stury_db_begin_write` /
/// `stury_db_try_begin_write`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_db_write_rollback_to(tx: *mut SturyDbWrite, sp: usize) -> SturyErr {
    ffi_guard!(mut tx, |w| {
        w.tx.rollback_to(sp);
        Ok(())
    })
}

fn row_to_struct(def: &TableDef, row: Vec<ScalarValue>) -> ScalarValue {
    ScalarValue::Struct(
        def.columns
            .iter()
            .zip(row)
            .map(|(c, v)| (c.name.as_str().into(), v))
            .collect(),
    )
}

macro_rules! db_ref_fns {
    ($($f:ident($($a:ident: $t:ty),*) => |$d:ident| $b:expr;)*) => {$(
        /// # Safety
        /// `db` and pointer arguments must satisfy the C ABI validity contract.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(db: *const SturyDb $(, $a: $t)*) -> SturyErr {
            ffi_guard!(ref db, |$d| { $b })
        }
    )*};
}

db_ref_fns! {
    stury_db_edit(table: *const c_char, tlen: usize, pk_json: *const u8, plen: usize, lang: SturyLang, expr: *const c_char, elen: usize) => |d| {
        // SAFETY: Caller guarantees slices are readable for their declared lengths.
        let (tname, pkb, esrc) = unsafe { (req_str(table, tlen, "table")?, req_bytes(pk_json, plen, "pk_json")?, req_str(expr, elen, "expr")?) };
        let def = require_table(d.engine.table_def(tname), tname)?;
        let pk = decode_pk_values(&def, pkb)?;
        let mut w = d.engine.begin_write()?;
        let cur = w.get(tname, &pk)?.ok_or_else(|| FfiError::not_found("row not found"))?;
        let cur_obj = row_to_struct(&def, cur);
        let eng = QueryEngine::new();
        let vals = match lang {
            STURY_LANG_JQ => {
                let c = eng.compile_jq(esrc).map_err(|e| FfiError::syntax(e.to_string()))?;
                let res = eng.eval_jq_scalar(&c, &cur_obj, JqRunConfig::default());
                if let Some(err) = res.error { return Err(FfiError::query(err.to_string())); }
                res.values
            }
            STURY_LANG_SQ => eng.query_sq_value(esrc, cur_obj, &SqRunOptions::default()).map_err(|e| FfiError::query(e.to_string()))?.values,
            o => return Err(FfiError::invalid_arg(format!("unsupported edit lang {o}"))),
        };
        if vals.len() != 1 { return Err(FfiError::query(format!("db edit must yield 1 row, got {}", vals.len()))); }
        w.put(tname, decode_row_scalar(&def, vals.into_iter().next().expect("1"))?)?;
        w.commit()?;
        Ok(())
    };
    stury_db_index_add(table: *const c_char, tlen: usize, name: *const c_char, nlen: usize, cols_csv: *const c_char, clen: usize, kind: SturyDbIndexKind) => |d| {
        // SAFETY: Caller guarantees slices are readable for their declared lengths.
        let (tname, iname, cols) = unsafe { (req_str(table, tlen, "table")?, req_str(name, nlen, "name")?, req_str(cols_csv, clen, "cols_csv")?) };
        let ikind = match kind {
            STURY_DB_INDEX_UNIQUE => IndexKind::Unique,
            STURY_DB_INDEX_SECONDARY => IndexKind::Secondary,
            STURY_DB_INDEX_SEARCH => IndexKind::Search,
            o => return Err(FfiError::invalid_arg(format!("unknown db index kind {o}"))),
        };
        let def = require_table(d.engine.table_def(tname), tname)?;
        let col_names: Vec<&str> = cols.split(',').map(str::trim).filter(|s| !s.is_empty()).collect();
        let cids = resolve_index_cols(&def, &col_names)?;
        d.engine.create_index(&def.name, iname, cids, ikind)?;
        Ok(())
    };
    stury_db_index_rm(name: *const c_char, nlen: usize) => |d| {
        // SAFETY: Caller guarantees `name[..nlen]` is readable.
        d.engine.drop_index(unsafe { req_str(name, nlen, "name")? })?;
        Ok(())
    };
    stury_db_index_ls_json(out_json: *mut SturyBytes) => |d| {
        check_out_ptr(out_json, "out_json")?;
        let st = d.engine.status();
        let items: Vec<_> = st
            .indexes
            .iter()
            .map(|idx| {
                let tbl = st.tables.iter().find(|t| t.def.table_id == idx.table_id).map(|t| &t.def);
                idx.to_scalar_with_table(tbl)
            })
            .collect();
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_json_out(out_json, &ScalarValue::List(items), "out_json") }
    };
    stury_db_search_json(table: *const c_char, tlen: usize, idx_name: *const c_char, ilen: usize, query: *const c_char, qlen: usize, limit: u32, out_json: *mut SturyBytes) => |d| {
        check_out_ptr(out_json, "out_json")?;
        // SAFETY: Caller guarantees slices are readable for their declared lengths.
        let (tbl, idx, q) = unsafe { (req_str(table, tlen, "table")?, req_str(idx_name, ilen, "index_name")?, req_str(query, qlen, "query")?) };
        let rtx = d.engine.begin_read()?;
        let def = require_table(rtx.table_def(tbl), tbl)?;
        let lim = if limit == 0 { 20 } else { (limit as usize).min(10_000) };
        #[allow(clippy::field_reassign_with_default)]
        let opts = {
            let mut opts = SearchOptions::default();
            opts.limit = Some(lim);
            opts
        };
        let items: Vec<_> = rtx.search(tbl, idx, q, &opts)?
            .into_iter().map(|h| sv_obj!("score" => h.score, "pk" => h.pk, "row" => row_to_struct(&def, h.row))).collect();
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_json_out(out_json, &ScalarValue::List(items), "out_json") }
    };
    stury_db_compact(out_stats_opt: *mut SturyBytes) => |d| {
        let s = d.engine.compact_all()?;
        if !out_stats_opt.is_null() {
            // SAFETY: Caller guarantees non-NULL `out_stats_opt` is writable.
            unsafe { write_json_out(out_stats_opt, &s.to_scalar(), "out_stats_json_opt")? };
        }
        Ok(())
    };
    stury_db_stat_json(out_json: *mut SturyBytes) => |d| {
        check_out_ptr(out_json, "out_json")?;
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_json_out(out_json, &d.engine.status().to_scalar(), "out_json") }
    };
    stury_db_verify_json(out_json: *mut SturyBytes) => |d| {
        check_out_ptr(out_json, "out_json")?;
        let r = d.engine.verify()?;
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_json_out(out_json, &r.to_scalar(), "out_json") }
    };
}
