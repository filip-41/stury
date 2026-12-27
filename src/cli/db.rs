//! First-class `.dbsty/` directory database CLI integration (`stury db <subcmd>`,
//! `stury inspect <DB_DIR>`, and automatic catalog attachment for SQL/`sq` queries).

#![forbid(unsafe_code)]

use std::fmt::Write as _;
use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use stury::host::{IoError, OsStoreVfs};
use stury::lang::sql::TableSchema;
use stury::model::columnar::{LogicalType, ScalarValue, VectorBatch};
use stury::ops::query::TableSource;
use stury::ops::store::{
    ColumnSpec, DbEngine, DbError, DbOptions, DbStatus, DbTableSource, EngineState, IndexDef,
    IndexKind, SearchOptions, TableDef, decode_key_scalar, quantize_index_weights, rescale_decimal,
};

use super::args::{CliOptions, DbIndexKindArg, DbIndexSubcmd, DbSubcmd, OutputFormat};
use super::cancel;
use super::diag::CliError as E;
use super::input::{
    Obj, Res, batch_phys, emit_scalar_report, load_table, map_engine_err, map_source_err,
};
use super::inspect::{col_meta_scalar, logical_type_str};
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
        DbEngine::open_read_only(vfs, opts)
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

fn format_uuid_hex(uuid: &[u8; 16]) -> String {
    let mut out = String::with_capacity(32);
    for b in uuid {
        let _ = write!(out, "{b:02x}");
    }
    out
}

const fn state_name(state: EngineState) -> &'static str {
    match state {
        EngineState::Ready => "ready",
        EngineState::ReadOnly => "read_only",
        EngineState::IoPoisoned => "io_poisoned",
        EngineState::Closed => "closed",
    }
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

fn index_def_to_scalar(idx: &IndexDef, table: Option<&TableDef>) -> ScalarValue {
    let cols = table.map_or_else(Vec::new, |t| col_names_by_idx(&t.columns, &idx.cols));
    with_weights(
        Obj::new()
            .u("index_id", u64::from(idx.index_id))
            .u("table_id", u64::from(idx.table_id))
            .s("table", table.map_or("", |t| t.name.as_str()))
            .s("name", &idx.name)
            .s("kind", idx.kind.as_str())
            .strs("columns", cols),
        &idx.col_weights,
    )
    .build()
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
            index_def_to_scalar(idx, tbl)
        })
        .collect()
}

pub(crate) fn status_to_scalar(path: &str, st: &DbStatus, inspect: bool) -> ScalarValue {
    let tables = st
        .tables
        .iter()
        .map(|ts| {
            let cols = ts
                .def
                .columns
                .iter()
                .map(|c| col_meta_scalar(&c.name, &c.logical_type, Some(c.nullable)))
                .collect();
            Obj::new()
                .u("table_id", u64::from(ts.def.table_id))
                .s("name", &ts.def.name)
                .strs(
                    "primary_key",
                    col_names_by_idx(&ts.def.columns, &ts.def.pk_cols),
                )
                .u("segment_count", ts.segment_count as u64)
                .u("row_count_estimate", ts.row_count_estimate)
                .list("columns", cols)
                .build()
        })
        .collect();
    let head = if inspect {
        Obj::new().s("file", path).s("format", "dbsty")
    } else {
        Obj::new().s("path", path)
    };
    head.s("db_uuid", format_uuid_hex(&st.db_uuid))
        .s("state", state_name(st.state))
        .u("generation", st.generation)
        .u("checkpoint_commit_seq", st.checkpoint_commit_seq)
        .u("published_commit_seq", st.published_commit_seq)
        .u("active_snapshots", st.active_snapshots as u64)
        .opt_u("min_active_snapshot_seq", st.min_active_snapshot_seq)
        .u("live_rows_estimate", st.live_rows_estimate)
        .u("live_sty_segments", st.live_sty_segments as u64)
        .u("live_sidx_segments", st.live_sidx_segments as u64)
        .u("live_wal_segments", st.live_wal_segments as u64)
        .u("live_vlog_segments", st.live_vlog_segments as u64)
        .u("index_allocated_pages", st.index_allocated_pages)
        .u("vlog_total_bytes", st.vlog_total_bytes)
        .u("vlog_dead_bytes", st.vlog_dead_bytes)
        .list("tables", tables)
        .list("indexes", status_indexes_to_scalars(st, None))
        .build()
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

pub(crate) fn coerce_import_scalar(
    val: ScalarValue,
    target: &LogicalType,
    col: &str,
) -> Result<ScalarValue, E> {
    if val.is_null_or_absent() {
        return Ok(ScalarValue::Null);
    }
    use LogicalType as LT;
    use ScalarValue as SV;
    let int_val = match val {
        SV::Int32(n) => Some(i128::from(n)),
        SV::Int64(n) => Some(i128::from(n)),
        SV::UInt64(n) => Some(i128::from(n)),
        SV::Int128(n) => Some(n),
        _ => None,
    };
    if let Some(n) = int_val {
        return Ok(match *target.unwrap_dict() {
            LT::Int32 => i32::try_from(n).map_or(val, SV::Int32),
            LT::Int64 => i64::try_from(n).map_or(val, SV::Int64),
            LT::UInt64 => u64::try_from(n).map_or(val, SV::UInt64),
            LT::Float64 => SV::Float64(n as f64),
            LT::Decimal { precision, scale } => rescale_decimal(n, 0, precision, scale)
                .ok_or_else(|| {
                    E::runtime(format!(
                        "stury: column '{col}': value overflows decimal({precision},{scale})"
                    ))
                })?,
            _ => val,
        });
    }
    if let (
        LT::Decimal { precision, scale },
        SV::Decimal128 {
            value,
            scale: src_scale,
            ..
        },
    ) = (target.unwrap_dict(), &val)
    {
        return rescale_decimal(*value, *src_scale, *precision, *scale).ok_or_else(|| {
            E::runtime(format!("stury: column '{col}': value cannot be losslessly coerced to decimal({precision},{scale})"))
        });
    }
    Ok(val)
}

fn find_name_pos(names: &[&str], target: &str) -> Option<usize> {
    names
        .iter()
        .position(|&n| n == target)
        .or_else(|| names.iter().position(|&n| n.eq_ignore_ascii_case(target)))
}

fn resolve_col_indices(
    avail: &[&str],
    requested: &[String],
    flag: &str,
    in_table: Option<&str>,
) -> Result<Vec<usize>, E> {
    let mut idx = Vec::with_capacity(requested.len());
    for col in requested {
        let pos = find_name_pos(avail, col).ok_or_else(|| {
            let scope = in_table.map_or(String::new(), |t| format!(" in table '{t}'"));
            E::usage(format!(
                "stury: {flag} column '{col}' not found{scope} (available: {})",
                avail.join(", ")
            ))
        })?;
        if idx.contains(&pos) {
            return Err(E::usage(format!("stury: duplicate {flag} column '{col}'")));
        }
        idx.push(pos);
    }
    Ok(idx)
}

fn infer_columns_and_pk(
    schema: &TableSchema,
    keys: &[String],
) -> Result<(Vec<ColumnSpec>, Vec<usize>), E> {
    if schema.columns.is_empty() {
        return Err(E::runtime("stury: cannot import input with 0 columns"));
    }
    let avail: Vec<&str> = schema.columns.iter().map(|c| c.name.as_str()).collect();
    let pk_cols = if keys.is_empty() {
        vec![0]
    } else {
        resolve_col_indices(&avail, keys, "--key", None)?
    };
    let cols = schema
        .columns
        .iter()
        .enumerate()
        .map(|(i, c)| ColumnSpec {
            name: c.name.clone(),
            logical_type: match c.logical_type.unwrap_dict() {
                LogicalType::Null => LogicalType::Utf8,
                other => other.clone(),
            },
            nullable: !pk_cols.contains(&i),
        })
        .collect();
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
    let order = if let Some(by_name) = def
        .columns
        .iter()
        .map(|tc| find_name_pos(&src_names, &tc.name))
        .collect::<Option<Vec<_>>>()
    {
        by_name
    } else if no_header {
        (0..def.columns.len()).collect()
    } else {
        let missing: Vec<&str> = def
            .columns
            .iter()
            .filter(|tc| find_name_pos(&src_names, &tc.name).is_none())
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

fn estimate_row_bytes(row: &[ScalarValue]) -> usize {
    fn scalar_bytes(v: &ScalarValue) -> usize {
        match v {
            ScalarValue::Utf8(s) => 16 + s.len(),
            ScalarValue::Binary(b) | ScalarValue::Variant(b) => 16 + b.len(),
            ScalarValue::List(xs) => 16 + xs.iter().map(scalar_bytes).sum::<usize>(),
            ScalarValue::Struct(fs) => {
                16 + fs
                    .iter()
                    .map(|(k, v)| k.len() + scalar_bytes(v))
                    .sum::<usize>()
            }
            _ => 16,
        }
    }
    32 + row.iter().map(scalar_bytes).sum::<usize>()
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
        let (created_table, target_def, col_order, mut tx) = if let Some(def) = db.table_def(table)
        {
            let order = prepare_existing_import(&src_schema, &def, &o.keys, o.no_header)?;
            (false, def, order, db.begin_write().map_err(&rt)?)
        } else {
            let (cols, pk_cols) = infer_columns_and_pk(&src_schema, &o.keys)?;
            let mut tx = db.begin_write().map_err(&rt)?;
            let tid = tx
                .create_table(table, cols.clone(), pk_cols.clone())
                .map_err(&rt)?;
            let order = (0..cols.len()).collect();
            (
                true,
                TableDef {
                    table_id: tid,
                    name: table.clone(),
                    columns: cols,
                    pk_cols,
                },
                order,
                tx,
            )
        };
        let ex = LazyExecutor::new(o.threads);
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
                let phys = batch_phys(&batch, r);
                let mut row = Vec::with_capacity(col_order.len());
                for (di, &si) in col_order.iter().enumerate() {
                    row.push(coerce_import_scalar(
                        batch.columns[si].slice_row_typed_scalar(phys),
                        &target_def.columns[di].logical_type,
                        &target_def.columns[di].name,
                    )?);
                }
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
        Ok((rows_imported, tx.commit().map_err(&rt)?, created_table))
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
    emit_obj(
        o,
        Obj::new()
            .s("path", db_dir)
            .u("flushed_rows", s.flushed_rows)
            .u("merged_segments", s.merged_segments as u64)
            .u("reclaimed_pages", s.reclaimed_pages)
            .u("vlog_relocated_bytes", s.vlog_relocated_bytes)
            .u("unlinked_files", s.unlinked_files as u64),
    )
}

fn run_db_verify(o: &CliOptions) -> Res {
    let [db_dir] = o.files.as_slice() else {
        return Err(E::usage("stury: usage: stury db verify <DB_DIR>"));
    };
    let r = open_db(db_dir, false, false)?
        .verify()
        .map_err(db_err(db_dir))?;
    emit_obj(
        o,
        Obj::new()
            .s("path", db_dir)
            .s("status", "ok")
            .u("generation", r.generation)
            .u("verified_sty_segments", r.verified_sty_segments as u64)
            .u("verified_sidx_segments", r.verified_sidx_segments as u64)
            .u("verified_vlog_segments", r.verified_vlog_segments as u64)
            .u("verified_index_pages", r.verified_index_pages)
            .u("free_index_pages", r.free_index_pages)
            .u("live_tables", r.live_tables as u64),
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
        let avail: Vec<&str> = def.columns.iter().map(|c| c.name.as_str()).collect();
        let col_ids = resolve_col_indices(&avail, &o.index_cols, "--cols", Some(&def.name))?;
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
    let tape = stury::formats::json::build(pk_json.as_bytes())
        .map_err(|e| E::usage(format!("stury: invalid PK JSON '{pk_json}': {e}")))?;
    decode_key_scalar(def, &def.pk_cols, tape.to_scalar(0), true)
        .map_err(|e| E::usage(format!("stury: {e}")))
}

fn row_to_scalar_obj(def: &TableDef, row: Vec<ScalarValue>, score: Option<f64>) -> ScalarValue {
    let mut fields = Vec::with_capacity(def.columns.len() + usize::from(score.is_some()));
    if let Some(s) = score {
        fields.push((Box::from("_score"), ScalarValue::Float64(s)));
    }
    for (col, val) in def.columns.iter().zip(row) {
        fields.push((col.name.clone().into_boxed_str(), val));
    }
    ScalarValue::Struct(fields)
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
    let opts = SearchOptions {
        limit: Some(o.search_limit.unwrap_or(20)),
        require_all_terms: o.search_require_all,
        ..Default::default()
    };
    let hits = rtx
        .search(table, index, query, &opts)
        .map_err(db_err(db_dir))?;
    let rows: Vec<ScalarValue> = hits
        .into_iter()
        .map(|h| row_to_scalar_obj(&def, h.row, Some(h.score)))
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
        .map(|r| row_to_scalar_obj(&def, r, None))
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
    use std::sync::atomic::{AtomicU64, Ordering};

    fn tmp_dir(tag: &str) -> PathBuf {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let d = std::env::temp_dir().join(format!(
            "stury_cli_db_{tag}_{}_{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn db_search_get_delete_drop_lifecycle() {
        let dir = tmp_dir("lifecycle");
        let db = dir.to_string_lossy().into_owned();
        let csv = dir.with_extension("csv");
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

        let out_search = dir.with_extension("search.json");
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

        let out_get = dir.with_extension("get.json");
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
        let out_idx = dir.with_extension("indexes.json");
        let out_idx_s = out_idx.to_string_lossy().into_owned();
        assert!(matches!(
            run(&["db", "index", "list", &db, "-o", &out_idx_s]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        let idx_txt = fs::read_to_string(&out_idx).unwrap();
        assert!(!idx_txt.contains("idx_fts"), "{idx_txt}");

        // Composite PK get/delete, missing delete preserves commit_seq, empty table, invalid JSON
        let comp_csv = dir.with_extension("comp.csv");
        fs::write(&comp_csv, "a,b,val\n1,x,first\n1,y,second\n").unwrap();
        let comp_s = comp_csv.to_string_lossy().into_owned();
        assert!(matches!(
            run(&["db", "import", &db, "comp", &comp_s, "--key", "a,b"]),
            Ok(crate::cli::RunExit::Code(EXIT_OK))
        ));
        let out_comp = dir.with_extension("comp.json");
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
        let out_del_miss = dir.with_extension("del_miss.json");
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

        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_file(&csv);
        let _ = fs::remove_file(&comp_csv);
        let _ = fs::remove_file(&out_search);
        let _ = fs::remove_file(&out_get);
        let _ = fs::remove_file(&out_idx);
        let _ = fs::remove_file(&out_comp);
        let _ = fs::remove_file(&out_del_miss);
    }
}
