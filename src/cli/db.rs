//! First-class `.dbsty/` directory database CLI integration (`stury db <subcmd>`,
//! `stury inspect <DB_DIR>`, and automatic catalog attachment for SQL/`sq` queries).

#![forbid(unsafe_code)]

use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use stury::host::{IoError, OsStoreVfs};
use stury::lang::sql::TableSchema;
use stury::model::columnar::{LogicalType, ScalarValue, VectorBatch};
use stury::ops::query::TableSource;
use stury::ops::store::{
    ColumnSpec, DbEngine, DbError, DbOptions, DbStatus, DbTableSource, IndexKind, SearchOptions,
    TableDef, coerce_scalar_to_col, decode_pk_scalar, format_uuid_hex, quantize_index_weights,
};

use super::args::{CliOptions, DbIndexKindArg, DbIndexSubcmd, DbSubcmd, OutputFormat};
use super::cancel;
use super::diag::CliError as E;
use super::input::{
    Obj, Res, batch_phys, emit_scalar_report, load_table, map_engine_err, map_source_err,
};
use super::inspect::logical_type_str;
use super::io::LazyExecutor;
use super::out::{OutWriter, check_binary_stdout_tty};
use super::render::CliBatchSink;

const SUPERBLOCK_MAGIC: [u8; 8] = *b"DBSTYSB1";
const SUPERBLOCK_SLOT_LEN: u64 = 4096;
const SUPERBLOCK_FILE_LEN: u64 = 8192;
const IMPORT_CHUNK_MAX_ROWS: usize = 4_096;
const IMPORT_CHUNK_MAX_BYTES: usize = 8 * 1024 * 1024;

fn db_err<D: std::fmt::Display>(path: &str) -> impl Fn(D) -> E + '_ {
    move |e| E::rt_at(path, e)
}

fn has_dbsty_superblock(current: &Path) -> bool {
    let Ok(mut f) = fs::File::open(current) else {
        return false;
    };
    if !f
        .metadata()
        .is_ok_and(|m| m.is_file() && m.len() == SUPERBLOCK_FILE_LEN)
    {
        return false;
    }
    let mut magic = [0u8; 8];
    (f.read_exact(&mut magic).is_ok() && magic == SUPERBLOCK_MAGIC)
        || (f.seek(SeekFrom::Start(SUPERBLOCK_SLOT_LEN)).is_ok()
            && f.read_exact(&mut magic).is_ok()
            && magic == SUPERBLOCK_MAGIC)
}

/// Returns `true` when `path` points to a `.dbsty/` database directory.
pub(crate) fn is_dbsty_dir(path: &str) -> bool {
    let p = Path::new(path);
    p.is_dir()
        && (path
            .trim_end_matches(['/', '\\'])
            .rsplit_once('.')
            .is_some_and(|(_, ext)| ext.eq_ignore_ascii_case("dbsty"))
            || has_dbsty_superblock(&p.join("CURRENT")))
}

/// Opens a `.dbsty/` directory read-only (`rw == false`) or read-write (`rw == true`).
pub(crate) fn open_db(path: &str, rw: bool, create_if_missing: bool) -> Result<Arc<DbEngine>, E> {
    if !create_if_missing {
        let p = Path::new(path);
        if !p.is_dir() {
            let msg = if p.exists() {
                "not a .dbsty database directory"
            } else {
                "no such database directory"
            };
            return Err(E::usage(format!("stury: {path}: {msg}")));
        }
    }
    let vfs = Arc::new(OsStoreVfs::new(PathBuf::from(path)));
    let res = if rw {
        let mut opts = DbOptions::read_write();
        opts.create_if_missing = create_if_missing;
        opts.busy_timeout_ms = 5_000;
        DbEngine::open(vfs, opts)
    } else {
        let mut opts = DbOptions::read_only();
        opts.busy_timeout_ms = 5_000;
        DbEngine::open(vfs, opts)
    };
    res.map_err(|e| match e {
        DbError::Io(IoError::NotFound) => E::usage(format!("stury: {path}: {e}")),
        other => E::rt_at(path, other),
    })
}

fn with_db_rw<T>(
    path: &str,
    create_if_missing: bool,
    f: impl FnOnce(&Arc<DbEngine>) -> Result<T, E>,
) -> Result<T, E> {
    let db = open_db(path, true, create_if_missing)?;
    let out = f(&db)?;
    db.close().map_err(db_err(path))?;
    Ok(out)
}

/// Loads a single table from a `.dbsty/` directory for `--with NAME=DB_DIR` or `load_table`.
pub(crate) fn load_dbsty_table(
    path: &str,
    preferred: Option<&str>,
) -> Result<Arc<dyn TableSource>, E> {
    let db = open_db(path, false, false)?;
    let tables = db.status().tables;
    let chosen = preferred
        .and_then(|w| tables.iter().find(|t| t.def.name.eq_ignore_ascii_case(w)))
        .map(|t| t.def.name.as_str())
        .or_else(|| (tables.len() == 1).then(|| tables[0].def.name.as_str()));
    if let Some(tbl) = chosen {
        return Ok(Arc::new(DbTableSource::new(db, tbl).map_err(db_err(path))?));
    }
    if tables.is_empty() {
        return Err(E::usage(format!(
            "stury: {path}: .dbsty/ database contains no tables"
        )));
    }
    let names: Vec<&str> = tables.iter().map(|t| t.def.name.as_str()).collect();
    Err(E::usage(format!("stury: {path}: .dbsty/ database has multiple tables [{}]", names.join(", ")))
        .with_hint(format!("pass '{path}' as a positional argument to attach all tables, or match --with <TABLE>={path}")))
}

fn with_weights(obj: Obj, ws: &[u16]) -> Obj {
    obj.when(!ws.is_empty(), |o| {
        o.list(
            "weights",
            ws.iter()
                .map(|&w| ScalarValue::Float64(f64::from(w) / 16.0))
                .collect(),
        )
    })
}

fn col_names_by_idx(cols: &[ColumnSpec], idxs: &[usize]) -> Vec<String> {
    idxs.iter()
        .filter_map(|&i| cols.get(i).map(|c| c.name.clone()))
        .collect()
}

fn prepend_struct_fields(head: Obj, body: ScalarValue) -> ScalarValue {
    let ScalarValue::Struct(mut fields) = head.build() else {
        unreachable!()
    };
    if let ScalarValue::Struct(rest) = body {
        fields.extend(rest);
    }
    ScalarValue::Struct(fields)
}

fn status_indexes_to_scalars(st: &DbStatus, filter_tid: Option<u32>) -> Vec<ScalarValue> {
    st.indexes
        .iter()
        .filter(|idx| filter_tid.is_none_or(|tid| idx.table_id == tid))
        .map(|idx| {
            let tbl = st
                .tables
                .iter()
                .find(|t| t.def.table_id == idx.table_id)
                .map(|t| &t.def);
            idx.to_scalar(tbl)
        })
        .collect()
}

pub(crate) fn status_to_scalar(path: &str, st: &DbStatus, inspect: bool) -> ScalarValue {
    let head = if inspect {
        Obj::new().s("file", path).s("format", "dbsty")
    } else {
        Obj::new().s("path", path)
    };
    prepend_struct_fields(head, st.to_scalar())
}

/// Zero-scan O(1) metadata report for `stury inspect <DB_DIR>`.
pub(crate) fn inspect_dbsty(path: &str) -> Result<ScalarValue, E> {
    Ok(status_to_scalar(
        path,
        &open_db(path, false, false)?.status(),
        true,
    ))
}

fn emit_obj(o: &CliOptions, obj: Obj) -> Res {
    emit_scalar_report(o, &[obj.build()])
}

/// Dispatches `stury db <subcmd>`.
pub(crate) fn run_db(o: &CliOptions, sub: DbSubcmd) -> Res {
    match sub {
        DbSubcmd::Init => run_db_init(o),
        DbSubcmd::Import => run_db_import(o),
        DbSubcmd::Export => run_db_export(o),
        DbSubcmd::Search => run_db_search(o),
        DbSubcmd::Get => run_db_get(o),
        DbSubcmd::Delete => run_db_delete(o),
        DbSubcmd::Drop => run_db_drop(o),
        DbSubcmd::Compact => run_db_compact(o),
        DbSubcmd::Verify => run_db_verify(o),
        DbSubcmd::Status => run_db_status(o),
        DbSubcmd::Index(Some(DbIndexSubcmd::Create)) => run_db_index_create(o),
        DbSubcmd::Index(Some(DbIndexSubcmd::List)) => run_db_index_list(o),
        DbSubcmd::Index(Some(DbIndexSubcmd::Drop)) => run_db_index_drop(o),
        DbSubcmd::Index(None) => unreachable!("validated in args::validate_option_matrix"),
    }
}

fn run_db_init(o: &CliOptions) -> Res {
    let [db_dir] = o.files.as_slice() else {
        return Err(E::usage("stury: usage: stury db init <DB_DIR>"));
    };
    let p = Path::new(db_dir);
    if p.exists() && !p.is_dir() {
        return Err(E::usage(format!(
            "stury: {db_dir}: path exists and is not a directory"
        )));
    }
    if p.join("CURRENT").exists() {
        return Err(E::rt_at(db_dir, "database is already initialized"));
    }
    fs::create_dir_all(p).map_err(|e| E::usage(format!("stury: {db_dir}: {e}")))?;
    let st = with_db_rw(db_dir, true, |db| Ok(db.status()))?;
    emit_obj(
        o,
        Obj::new()
            .s("path", db_dir)
            .s("status", "initialized")
            .s("db_uuid", format_uuid_hex(&st.db_uuid))
            .u("generation", st.generation),
    )
}

fn infer_columns_and_pk(
    schema: &TableSchema,
    keys: &[String],
) -> Result<(Vec<ColumnSpec>, Vec<usize>), E> {
    if schema.columns.is_empty() {
        return Err(E::runtime("stury: cannot import input with 0 columns"));
    }
    let mut cols: Vec<ColumnSpec> = schema
        .columns
        .iter()
        .map(|c| ColumnSpec {
            name: c.name.clone(),
            logical_type: match c.logical_type.unwrap_dict() {
                LogicalType::Null => LogicalType::Utf8,
                other => other.clone(),
            },
            nullable: true,
        })
        .collect();
    let pk_cols = if keys.is_empty() {
        vec![0]
    } else {
        let tmp = TableDef {
            table_id: 0,
            name: String::from("<input>"),
            columns: cols,
            pk_cols: Vec::new(),
        };
        let req: Vec<&str> = keys.iter().map(String::as_str).collect();
        let idxs = tmp
            .resolve_column_indices(&req)
            .map_err(|m| E::usage(format!("stury: --key: {m}")))?;
        cols = tmp.columns;
        idxs
    };
    for &pk in &pk_cols {
        cols[pk].nullable = false;
    }
    Ok((cols, pk_cols))
}

fn prepare_existing_import(
    src_schema: &TableSchema,
    def: &TableDef,
    keys: &[String],
    no_header: bool,
) -> Result<Vec<usize>, E> {
    if !keys.is_empty() {
        let existing_pk = col_names_by_idx(&def.columns, &def.pk_cols);
        if existing_pk.len() != keys.len()
            || !existing_pk
                .iter()
                .zip(keys)
                .all(|(a, b)| a.eq_ignore_ascii_case(b))
        {
            return Err(E::usage(format!(
                "stury: --key [{}] does not match existing table '{}' primary key [{}]",
                keys.join(", "),
                def.name,
                existing_pk.join(", ")
            )));
        }
    }
    if src_schema.columns.len() != def.columns.len() {
        return Err(E::runtime(format!(
            "stury: import column count ({}) does not match existing table '{}' ({})",
            src_schema.columns.len(),
            def.name,
            def.columns.len()
        )));
    }
    let src_names: Vec<&str> = src_schema.columns.iter().map(|c| c.name.as_str()).collect();
    let find_pos = |target: &str| {
        src_names.iter().position(|&n| n == target).or_else(|| {
            src_names
                .iter()
                .position(|&n| n.eq_ignore_ascii_case(target))
        })
    };
    let order = if let Some(by_name) = def
        .columns
        .iter()
        .map(|tc| find_pos(&tc.name))
        .collect::<Option<Vec<_>>>()
    {
        by_name
    } else if no_header {
        (0..def.columns.len()).collect()
    } else {
        let missing: Vec<&str> = def
            .columns
            .iter()
            .filter(|tc| find_pos(&tc.name).is_none())
            .map(|tc| tc.name.as_str())
            .collect();
        return Err(E::runtime(format!(
            "stury: import column mismatch for existing table '{}': missing column(s) [{}] (input has [{}])",
            def.name,
            missing.join(", "),
            src_names.join(", ")
        ))
        .with_hint("pass --no-header to map columns by position"));
    };
    use LogicalType as LT;
    for (di, &si) in order.iter().enumerate() {
        let (sc, dc) = (&src_schema.columns[si], &def.columns[di]);
        let (s, d) = (sc.logical_type.unwrap_dict(), dc.logical_type.unwrap_dict());
        let compat = s == d
            || matches!(s, LT::Null)
            || matches!(
                (s, d),
                (
                    LT::Int32 | LT::Int64 | LT::UInt64,
                    LT::Int32 | LT::Int64 | LT::UInt64 | LT::Float64 | LT::Decimal { .. }
                ) | (LT::Decimal { .. }, LT::Decimal { .. })
            );
        if !compat {
            return Err(E::runtime(format!(
                "stury: import column '{}' has type '{}', incompatible with existing table '{}' column '{}' type '{}'",
                sc.name,
                logical_type_str(&sc.logical_type),
                def.name,
                dc.name,
                logical_type_str(&dc.logical_type),
            )));
        }
    }
    Ok(order)
}

fn encode_scalar_key(vals: &[ScalarValue]) -> Vec<u8> {
    let mut out = Vec::with_capacity(vals.len() * 12);
    for v in vals {
        match v {
            ScalarValue::Null | ScalarValue::Absent => out.push(0),
            ScalarValue::Bool(b) => {
                out.push(1);
                out.push(u8::from(*b));
            }
            ScalarValue::Int32(n) => {
                out.push(2);
                out.extend_from_slice(&n.to_le_bytes());
            }
            ScalarValue::Int64(n) => {
                out.push(3);
                out.extend_from_slice(&n.to_le_bytes());
            }
            ScalarValue::UInt64(n) => {
                out.push(4);
                out.extend_from_slice(&n.to_le_bytes());
            }
            ScalarValue::Int128(n) => {
                out.push(5);
                out.extend_from_slice(&n.to_le_bytes());
            }
            ScalarValue::Float64(f) => {
                out.push(6);
                let bits = if *f == 0.0 {
                    0.0f64.to_bits()
                } else if f.is_nan() {
                    f64::NAN.to_bits()
                } else {
                    f.to_bits()
                };
                out.extend_from_slice(&bits.to_le_bytes());
            }
            ScalarValue::Utf8(s) => {
                out.push(7);
                out.extend_from_slice(&(s.len() as u32).to_le_bytes());
                out.extend_from_slice(s.as_bytes());
            }
            ScalarValue::Binary(b) => {
                out.push(8);
                out.extend_from_slice(&(b.len() as u32).to_le_bytes());
                out.extend_from_slice(b);
            }
            ScalarValue::Date32(d) => {
                out.push(9);
                out.extend_from_slice(&d.to_le_bytes());
            }
            ScalarValue::Timestamp64 { ticks, unit, tz_id } => {
                out.push(10);
                out.extend_from_slice(&ticks.to_le_bytes());
                out.push(*unit as u8);
                out.extend_from_slice(&tz_id.to_le_bytes());
            }
            ScalarValue::Decimal128 {
                value,
                precision,
                scale,
            } => {
                out.push(11);
                out.extend_from_slice(&value.to_le_bytes());
                out.push(*precision);
                out.push(*scale as u8);
            }
            other => {
                let s = format!("{other:?}");
                out.push(12);
                out.extend_from_slice(&(s.len() as u32).to_le_bytes());
                out.extend_from_slice(s.as_bytes());
            }
        }
    }
    out
}

fn estimate_row_bytes(row: &[ScalarValue]) -> usize {
    32 + row.iter().map(ScalarValue::heap_size).sum::<usize>()
}

fn run_db_import(o: &CliOptions) -> Res {
    let [db_dir, table, file_path] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury db import <DB_DIR> <TABLE> <FILE> [--key COL[,COL...]] [--from FORMAT]",
        ));
    };
    if table.is_empty() {
        return Err(E::usage("stury: table name cannot be empty"));
    }
    let src = load_table(file_path, o.from, o)?;
    let (src_schema, rt) = (src.table_schema(), db_err(db_dir));
    let (rows_imported, commit_seq, created_table) = with_db_rw(db_dir, false, |db| {
        let (created_table, target_def, col_order) = if let Some(def) = db.table_def(table) {
            let order = prepare_existing_import(&src_schema, &def, &o.keys, o.no_header())?;
            (false, def, order)
        } else {
            let (cols, pk_cols) = infer_columns_and_pk(&src_schema, &o.keys)?;
            let order = (0..cols.len()).collect();
            (
                true,
                TableDef {
                    table_id: 0,
                    name: table.clone(),
                    columns: cols,
                    pk_cols,
                },
                order,
            )
        };
        let coerce_row = |batch: &VectorBatch<'_>, phys: usize| -> Result<Vec<ScalarValue>, E> {
            let mut row = Vec::with_capacity(col_order.len());
            for (di, &si) in col_order.iter().enumerate() {
                let mut val = batch.columns[si].slice_row_typed_scalar(phys);
                if matches!(
                    target_def.columns[di].logical_type.unwrap_dict(),
                    LogicalType::Decimal { .. }
                ) && let Some(n) = match val {
                    ScalarValue::Int32(x) => Some(i128::from(x)),
                    ScalarValue::Int64(x) => Some(i128::from(x)),
                    ScalarValue::UInt64(x) => Some(i128::from(x)),
                    ScalarValue::Int128(x) => Some(x),
                    _ => None,
                } {
                    val = ScalarValue::Decimal128 {
                        value: n,
                        precision: 38,
                        scale: 0,
                    };
                }
                row.push(
                    coerce_scalar_to_col(val, &target_def.columns[di], true)
                        .map_err(db_err(db_dir))?,
                );
            }
            for &pk_i in &target_def.pk_cols {
                if matches!(row.get(pk_i), None | Some(ScalarValue::Null)) {
                    return Err(E::rt_at(db_dir, "primary key column cannot be null"));
                }
            }
            Ok(row)
        };
        let ex = LazyExecutor::new(o.threads);
        // Atomic validation pre-pass: verify every batch/row parses and satisfies column
        // coercion, primary-key, and unique secondary index constraints (both intra-import and
        // against existing rows) before creating the table or committing any chunk.
        {
            let snap = (!created_table)
                .then(|| db.begin_read())
                .transpose()
                .map_err(db_err(db_dir))?;
            let uniq_idxs: Vec<_> = snap
                .as_ref()
                .map(|rtx| {
                    rtx.table_indexes(target_def.table_id)
                        .into_iter()
                        .filter(|i| i.kind == IndexKind::Unique)
                        .collect()
                })
                .unwrap_or_default();
            let mut pk_to_uk: Vec<std::collections::HashMap<Vec<u8>, Option<Vec<u8>>>> = (0
                ..uniq_idxs.len())
                .map(|_| std::collections::HashMap::new())
                .collect();
            type UniqOwnerMap = std::collections::HashMap<Vec<u8>, (Vec<u8>, Vec<ScalarValue>)>;
            let mut uk_to_owner: Vec<UniqOwnerMap> =
                (0..uniq_idxs.len()).map(|_| UniqOwnerMap::new()).collect();

            let ms_chk = src
                .open_source(None, &[], None, None, ex.select(None), cancel::token())
                .map_err(|e| map_engine_err(file_path, e))?;
            let (mut cursor, mut batch) = (
                ms_chk.new_cursor(),
                VectorBatch::new_with_schema(ms_chk.schema(), 0),
            );
            while cursor
                .next_batch(&mut batch, cancel::token())
                .map_err(|e| map_source_err(file_path, e))?
            {
                for r in 0..batch.len() {
                    let row = coerce_row(&batch, batch_phys(&batch, r))?;
                    if !uniq_idxs.is_empty() {
                        let pk_vals: Vec<ScalarValue> = target_def
                            .pk_cols
                            .iter()
                            .map(|&pi| row[pi].clone())
                            .collect();
                        let pk_bytes = encode_scalar_key(&pk_vals);
                        for (ui, idx) in uniq_idxs.iter().enumerate() {
                            let uk_vals: Vec<ScalarValue> =
                                idx.cols.iter().map(|&ci| row[ci].clone()).collect();
                            let new_uk = if uk_vals.iter().any(ScalarValue::is_null_or_absent) {
                                None
                            } else {
                                Some(encode_scalar_key(&uk_vals))
                            };
                            if let Some(Some(prev_uk)) = pk_to_uk[ui].get(&pk_bytes) {
                                uk_to_owner[ui].remove(prev_uk);
                            }
                            if let Some(uk_bytes) = new_uk {
                                if let Some((existing_pk, _)) = uk_to_owner[ui].get(&uk_bytes)
                                    && existing_pk != &pk_bytes
                                {
                                    return Err(E::rt_at(
                                        db_dir,
                                        format!(
                                            "unique constraint violation on index `{}`",
                                            idx.name
                                        ),
                                    ));
                                }
                                uk_to_owner[ui]
                                    .insert(uk_bytes.clone(), (pk_bytes.clone(), uk_vals));
                                pk_to_uk[ui].insert(pk_bytes.clone(), Some(uk_bytes));
                            } else {
                                pk_to_uk[ui].insert(pk_bytes.clone(), None);
                            }
                        }
                    }
                }
            }
            if let Some(ref rtx) = snap {
                for (ui, idx) in uniq_idxs.iter().enumerate() {
                    for (owner_pk, uk_vals) in uk_to_owner[ui].values() {
                        let existing_rows = rtx
                            .get_by_index(table, &idx.name, uk_vals)
                            .map_err(db_err(db_dir))?;
                        for db_row in existing_rows {
                            let db_pk_vals: Vec<ScalarValue> = target_def
                                .pk_cols
                                .iter()
                                .map(|&pi| db_row[pi].clone())
                                .collect();
                            let db_pk_bytes = encode_scalar_key(&db_pk_vals);
                            if &db_pk_bytes != owner_pk && !pk_to_uk[ui].contains_key(&db_pk_bytes)
                            {
                                return Err(E::rt_at(
                                    db_dir,
                                    format!("unique constraint violation on index `{}`", idx.name),
                                ));
                            }
                        }
                    }
                }
            }
        }
        let load_res: Result<(u64, u64), E> = (|| {
            let mut tx = db.begin_write().map_err(&rt)?;
            if created_table {
                tx.create_table(
                    table,
                    target_def.columns.clone(),
                    target_def.pk_cols.clone(),
                )
                .map_err(&rt)?;
            }
            let ms = src
                .open_source(None, &[], None, None, ex.select(None), cancel::token())
                .map_err(|e| map_engine_err(file_path, e))?;
            let (mut cursor, mut batch) = (
                ms.new_cursor(),
                VectorBatch::new_with_schema(ms.schema(), 0),
            );
            let (mut rows_imported, mut chunk_rows, mut chunk_bytes) = (0u64, 0usize, 0usize);
            while cursor
                .next_batch(&mut batch, cancel::token())
                .map_err(|e| map_source_err(file_path, e))?
            {
                for r in 0..batch.len() {
                    let row = coerce_row(&batch, batch_phys(&batch, r))?;
                    let est = estimate_row_bytes(&row);
                    if chunk_rows > 0
                        && (chunk_rows >= IMPORT_CHUNK_MAX_ROWS
                            || chunk_bytes.saturating_add(est) > IMPORT_CHUNK_MAX_BYTES)
                    {
                        tx.commit().map_err(&rt)?;
                        tx = db.begin_write().map_err(&rt)?;
                        (chunk_rows, chunk_bytes) = (0, 0);
                    }
                    tx.put(table, row).map_err(&rt)?;
                    rows_imported = rows_imported.saturating_add(1);
                    chunk_rows += 1;
                    chunk_bytes = chunk_bytes.saturating_add(est);
                }
            }
            Ok((rows_imported, tx.commit().map_err(&rt)?))
        })();
        match load_res {
            Ok((rows_imported, commit_seq)) => Ok((rows_imported, commit_seq, created_table)),
            Err(err) => {
                if created_table && let Ok(mut cleanup) = db.begin_write() {
                    let _ = cleanup.drop_table(table);
                    let _ = cleanup.commit();
                }
                Err(err)
            }
        }
    })?;
    emit_obj(
        o,
        Obj::new()
            .s("path", db_dir)
            .s("table", table)
            .u("rows_imported", rows_imported)
            .u("commit_seq", commit_seq)
            .b("created_table", created_table),
    )
}

fn run_db_export(o: &CliOptions) -> Res {
    let [db_dir, table] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury db export <DB_DIR> <TABLE> [-o FILE] [--to FORMAT]",
        ));
    };
    if let Some(OutputFormat::Format(out_f)) = o.to {
        check_binary_stdout_tty(o, out_f)?;
    }
    let src = DbTableSource::new(open_db(db_dir, false, false)?, table).map_err(db_err(db_dir))?;
    let (names, types): (Vec<_>, Vec<_>) = src
        .table_schema()
        .columns
        .into_iter()
        .map(|c| (c.name, c.logical_type))
        .unzip();
    let sink = CliBatchSink::new(o, OutWriter::for_options(o)?, names, types, false)
        .map_err(E::use_err)?;
    sink.drain_source(
        &src,
        LazyExecutor::new(o.threads).select(None),
        db_dir,
        o.exit_status,
    )
}

fn run_db_compact(o: &CliOptions) -> Res {
    let [db_dir] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury db compact <DB_DIR> [--budget-bytes N]",
        ));
    };
    let s = with_db_rw(db_dir, false, |db| {
        match o.budget_bytes {
            Some(b) => db.step_maintenance(b),
            None => db.compact_all(),
        }
        .map_err(db_err(db_dir))
    })?;
    emit_scalar_report(
        o,
        &[prepend_struct_fields(
            Obj::new().s("path", db_dir),
            s.to_scalar(),
        )],
    )
}

fn run_db_verify(o: &CliOptions) -> Res {
    let [db_dir] = o.files.as_slice() else {
        return Err(E::usage("stury: usage: stury db verify <DB_DIR>"));
    };
    let r = open_db(db_dir, false, false)?
        .verify()
        .map_err(db_err(db_dir))?;
    emit_scalar_report(
        o,
        &[prepend_struct_fields(
            Obj::new().s("path", db_dir),
            r.to_scalar(),
        )],
    )
}

fn run_db_status(o: &CliOptions) -> Res {
    let [db_dir] = o.files.as_slice() else {
        return Err(E::usage("stury: usage: stury db status <DB_DIR>"));
    };
    emit_scalar_report(
        o,
        &[status_to_scalar(
            db_dir,
            &open_db(db_dir, false, false)?.status(),
            false,
        )],
    )
}

fn run_db_index_create(o: &CliOptions) -> Res {
    let [db_dir, table, name] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury db index create <DB_DIR> <TABLE> <NAME> --cols COL[,COL...] [--unique | --secondary | --search] [--weights W[,W...]]",
        ));
    };
    if table.is_empty() || name.is_empty() {
        return Err(E::usage("stury: table and index name cannot be empty"));
    }
    if o.index_cols.is_empty() {
        return Err(E::usage(
            "stury: 'db index create' requires --cols COL[,COL...]",
        ));
    }
    let kind = match o.index_kind {
        None | Some(DbIndexKindArg::Unique) => IndexKind::Unique,
        Some(DbIndexKindArg::Secondary) => IndexKind::Secondary,
        Some(DbIndexKindArg::Search) => IndexKind::Search,
    };
    let weights = quantize_index_weights(kind, o.index_cols.len(), &o.index_weights)
        .map_err(|e| E::usage(format!("stury: {e}")))?;
    let (id, tbl_name, col_names) = with_db_rw(db_dir, false, |db| {
        let def = db
            .table_def(table)
            .ok_or_else(|| E::rt_at(db_dir, DbError::NotFound(format!("table '{table}'"))))?;
        let req: Vec<&str> = o.index_cols.iter().map(String::as_str).collect();
        let col_ids = def
            .resolve_column_indices(&req)
            .map_err(|m| E::usage(format!("stury: --cols: {m}")))?;
        let col_names = col_names_by_idx(&def.columns, &col_ids);
        let id = db
            .create_index_with_weights(&def.name, name, col_ids, kind, weights.clone())
            .map_err(db_err(db_dir))?;
        Ok((id, def.name, col_names))
    })?;
    emit_obj(
        o,
        with_weights(
            Obj::new()
                .s("path", db_dir)
                .s("status", "created")
                .u("index_id", u64::from(id))
                .s("table", tbl_name)
                .s("name", name)
                .s("kind", kind.as_str())
                .strs("columns", col_names),
            &weights,
        ),
    )
}

fn run_db_index_list(o: &CliOptions) -> Res {
    let (db_dir, table_filter) = match o.files.as_slice() {
        [db_dir] => (db_dir.as_str(), None),
        [db_dir, table] => (db_dir.as_str(), Some(table.as_str())),
        _ => {
            return Err(E::usage(
                "stury: usage: stury db index list <DB_DIR> [TABLE]",
            ));
        }
    };
    let st = open_db(db_dir, false, false)?.status();
    let filter_tid = table_filter
        .map(|tbl| {
            st.tables
                .iter()
                .find(|t| t.def.name == tbl)
                .map(|t| t.def.table_id)
                .ok_or_else(|| E::rt_at(db_dir, DbError::NotFound(format!("table '{tbl}'"))))
        })
        .transpose()?;
    emit_obj(
        o,
        Obj::new()
            .s("path", db_dir)
            .opt_s("table", table_filter.unwrap_or(""))
            .list("indexes", status_indexes_to_scalars(&st, filter_tid)),
    )
}

fn run_db_index_drop(o: &CliOptions) -> Res {
    let [db_dir, name] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury db index drop <DB_DIR> <NAME>",
        ));
    };
    if name.is_empty() {
        return Err(E::usage("stury: index name cannot be empty"));
    }
    with_db_rw(db_dir, false, |db| {
        db.drop_index(name).map_err(db_err(db_dir))
    })?;
    emit_obj(
        o,
        Obj::new()
            .s("path", db_dir)
            .s("name", name)
            .s("status", "dropped"),
    )
}

fn decode_cli_pk(def: &TableDef, pk_json: &str) -> Result<Vec<ScalarValue>, E> {
    let tape = stury::formats::json::build(
        pk_json.as_bytes(),
        stury::formats::json::ParseOptions::default(),
    )
    .map_err(|e| E::usage(format!("stury: invalid PK JSON '{pk_json}': {e}")))?;
    decode_pk_scalar(def, &tape.to_scalar(0)).map_err(|e| E::usage(format!("stury: {e}")))
}

fn run_db_search(o: &CliOptions) -> Res {
    let [db_dir, table, index, query] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury db search <DB_DIR> <TABLE> <INDEX> <QUERY> [--limit N] [--require-all]",
        ));
    };
    if table.is_empty() || index.is_empty() {
        return Err(E::usage("stury: table and index name cannot be empty"));
    }
    let db = open_db(db_dir, false, false)?;
    let rtx = db.begin_read().map_err(db_err(db_dir))?;
    let def = rtx
        .table_def(table)
        .ok_or_else(|| E::rt_at(db_dir, DbError::NotFound(format!("table '{table}'"))))?;
    #[allow(clippy::field_reassign_with_default)]
    let opts = {
        let mut opts = SearchOptions::default();
        opts.limit = Some(o.search_limit.unwrap_or(20));
        opts.require_all_terms = o.search_require_all;
        opts
    };
    let hits = rtx
        .search(table, index, query, &opts)
        .map_err(db_err(db_dir))?;
    let rows: Vec<ScalarValue> = hits
        .into_iter()
        .map(|h| def.row_to_scalar_obj(h.row, Some(h.score)))
        .collect();
    emit_scalar_report(o, &rows)
}

fn run_db_get(o: &CliOptions) -> Res {
    let [db_dir, table, pk_json] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury db get <DB_DIR> <TABLE> <PK_JSON>",
        ));
    };
    if table.is_empty() {
        return Err(E::usage("stury: table name cannot be empty"));
    }
    let db = open_db(db_dir, false, false)?;
    let rtx = db.begin_read().map_err(db_err(db_dir))?;
    let def = rtx
        .table_def(table)
        .ok_or_else(|| E::rt_at(db_dir, DbError::NotFound(format!("table '{table}'"))))?;
    let pk = decode_cli_pk(&def, pk_json)?;
    let rows: Vec<ScalarValue> = rtx
        .get(table, &pk)
        .map_err(db_err(db_dir))?
        .into_iter()
        .map(|r| def.row_to_scalar_obj(r, None))
        .collect();
    emit_scalar_report(o, &rows)
}

fn run_db_delete(o: &CliOptions) -> Res {
    let [db_dir, table, pk_json] = o.files.as_slice() else {
        return Err(E::usage(
            "stury: usage: stury db delete <DB_DIR> <TABLE> <PK_JSON>",
        ));
    };
    if table.is_empty() {
        return Err(E::usage("stury: table name cannot be empty"));
    }
    let (deleted, commit_seq) = with_db_rw(db_dir, false, |db| {
        let mut tx = db.begin_write().map_err(db_err(db_dir))?;
        let def = tx
            .table_def(table)
            .ok_or_else(|| E::rt_at(db_dir, DbError::NotFound(format!("table '{table}'"))))?;
        let pk = decode_cli_pk(&def, pk_json)?;
        let existed = tx.get(table, &pk).map_err(db_err(db_dir))?.is_some();
        if !existed {
            tx.abort();
            return Ok((false, db.status().published_commit_seq));
        }
        tx.delete(table, &pk).map_err(db_err(db_dir))?;
        let seq = tx.commit().map_err(db_err(db_dir))?;
        Ok((true, seq))
    })?;
    emit_obj(
        o,
        Obj::new()
            .s("path", db_dir)
            .s("table", table)
            .b("deleted", deleted)
            .u("commit_seq", commit_seq),
    )
}

fn run_db_drop(o: &CliOptions) -> Res {
    let [db_dir, table] = o.files.as_slice() else {
        return Err(E::usage("stury: usage: stury db drop <DB_DIR> <TABLE>"));
    };
    if table.is_empty() {
        return Err(E::usage("stury: table name cannot be empty"));
    }
    let commit_seq = with_db_rw(db_dir, false, |db| {
        let mut tx = db.begin_write().map_err(db_err(db_dir))?;
        tx.drop_table(table).map_err(db_err(db_dir))?;
        tx.commit().map_err(db_err(db_dir))
    })?;
    emit_obj(
        o,
        Obj::new()
            .s("path", db_dir)
            .s("table", table)
            .s("status", "dropped")
            .u("commit_seq", commit_seq),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::args::{Subcommand, parse_args_from};
    use crate::cli::diag::{EXIT_NO_OUTPUT, EXIT_OK};
    use crate::cli::test_util::TempDir;

    #[test]
    fn db_search_get_delete_drop_lifecycle() {
        let root = TempDir::new("db_lifecycle");
        let dir = root.join("db");
        let db = dir.to_string_lossy().into_owned();
        let csv = root.join("docs.csv");
        fs::write(
            &csv,
            "id,title,body\n1,Rust Engine,fast columnar arrow\n2,Python API,pycapsule bindings arrow\n",
        )
        .unwrap();
        let csv_s = csv.to_string_lossy().into_owned();

        let run = |args: &[&str]| {
            let o = parse_args_from(lexopt::Parser::from_args(args.iter().copied())).unwrap();
            let Subcommand::Db(Some(sub)) = o.subcommand else {
                panic!("expected db subcommand");
            };
            run_db(&o, sub)
        };

        assert!(matches!(
            run(&["db", "init", &db]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        assert!(matches!(
            run(&["db", "import", &db, "docs", &csv_s, "--key", "id"]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        assert!(matches!(
            run(&[
                "db",
                "index",
                "create",
                &db,
                "docs",
                "idx_fts",
                "--cols",
                "title,body",
                "--search",
            ]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));

        let out_search = root.join("search.json");
        let out_search_s = out_search.to_string_lossy().into_owned();
        assert!(matches!(
            run(&[
                "db",
                "search",
                &db,
                "docs",
                "idx_fts",
                "arrow columnar",
                "--limit",
                "5",
                "--require-all",
                "-o",
                &out_search_s,
            ]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        let txt = fs::read_to_string(&out_search).unwrap();
        assert!(
            txt.contains("_score") && txt.contains("Rust Engine"),
            "{txt}"
        );
        assert!(!txt.contains("Python API"), "{txt}");

        let out_get = root.join("get.json");
        let out_get_s = out_get.to_string_lossy().into_owned();
        assert!(matches!(
            run(&["db", "get", &db, "docs", "1", "-o", &out_get_s]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        assert!(
            fs::read_to_string(&out_get)
                .unwrap()
                .contains("Rust Engine")
        );
        assert!(matches!(
            run(&["db", "get", &db, "docs", "999", "-e"]),
            Ok(crate::cli::RunExit::Code(EXIT_NO_OUTPUT))
        ));

        assert!(matches!(
            run(&["db", "delete", &db, "docs", "1"]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        assert!(matches!(
            run(&["db", "get", &db, "docs", "1", "-e"]),
            Ok(crate::cli::RunExit::Code(EXIT_NO_OUTPUT))
        ));

        assert!(matches!(
            run(&["db", "drop", &db, "docs"]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        assert!(run(&["db", "get", &db, "docs", "2"]).is_err());

        // Verify indexes on dropped table are removed
        let out_idx = root.join("indexes.json");
        let out_idx_s = out_idx.to_string_lossy().into_owned();
        assert!(matches!(
            run(&["db", "index", "list", &db, "-o", &out_idx_s]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        let idx_txt = fs::read_to_string(&out_idx).unwrap();
        assert!(!idx_txt.contains("idx_fts"), "{idx_txt}");

        // Composite PK get/delete, missing delete preserves commit_seq, empty table, invalid JSON
        let comp_csv = root.join("comp.csv");
        fs::write(&comp_csv, "a,b,val\n1,x,first\n1,y,second\n").unwrap();
        let comp_s = comp_csv.to_string_lossy().into_owned();
        assert!(matches!(
            run(&["db", "import", &db, "comp", &comp_s, "--key", "a,b"]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        let out_comp = root.join("comp.json");
        let out_comp_s = out_comp.to_string_lossy().into_owned();
        assert!(matches!(
            run(&["db", "get", &db, "comp", r#"[1,"y"]"#, "-o", &out_comp_s]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        assert!(fs::read_to_string(&out_comp).unwrap().contains("second"));

        let seq_before = open_db(&db, false, false)
            .unwrap()
            .status()
            .published_commit_seq;
        let out_del_miss = root.join("del_miss.json");
        let out_del_miss_s = out_del_miss.to_string_lossy().into_owned();
        assert!(matches!(
            run(&[
                "db",
                "delete",
                &db,
                "comp",
                r#"[1,"nope"]"#,
                "-o",
                &out_del_miss_s
            ]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        let del_miss_txt = fs::read_to_string(&out_del_miss).unwrap();
        assert!(
            del_miss_txt.contains("\"deleted\": false"),
            "{del_miss_txt}"
        );
        assert_eq!(
            open_db(&db, false, false)
                .unwrap()
                .status()
                .published_commit_seq,
            seq_before
        );

        assert!(matches!(
            run(&["db", "delete", &db, "comp", r#"[1,"x"]"#]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        assert!(matches!(
            run(&["db", "get", &db, "comp", r#"[1,"x"]"#, "-e"]),
            Ok(crate::cli::RunExit::Code(EXIT_NO_OUTPUT))
        ));

        // Invalid PK JSON and empty table name are usage errors (exit code 2)
        assert_eq!(
            run(&["db", "get", &db, "comp", "{bad"])
                .unwrap_err()
                .exit_code,
            crate::cli::diag::EXIT_USAGE
        );
        assert_eq!(
            run(&["db", "get", &db, "", "1"]).unwrap_err().exit_code,
            crate::cli::diag::EXIT_USAGE
        );
        assert_eq!(
            run(&["db", "delete", &db, "", "1"]).unwrap_err().exit_code,
            crate::cli::diag::EXIT_USAGE
        );
        assert_eq!(
            run(&["db", "search", &db, "", "idx", "q"])
                .unwrap_err()
                .exit_code,
            crate::cli::diag::EXIT_USAGE
        );

        // --limit 0 is rejected as usage error
        let bad_lim = parse_args_from(lexopt::Parser::from_args([
            "db", "search", &db, "comp", "idx", "q", "--limit", "0",
        ]));
        assert_eq!(bad_lim.unwrap_err().exit_code, crate::cli::diag::EXIT_USAGE);

        // 0 search hits with -e exits 4
        assert!(matches!(
            run(&[
                "db",
                "index",
                "create",
                &db,
                "comp",
                "idx_val_fts",
                "--cols",
                "val",
                "--search",
            ]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        assert!(matches!(
            run(&[
                "db",
                "search",
                &db,
                "comp",
                "idx_val_fts",
                "nonexistent_token_xyz",
                "-e",
            ]),
            Ok(crate::cli::RunExit::Code(EXIT_NO_OUTPUT))
        ));
    }
}
