//! Hive-partitioned streaming writer (`--partition-by col1,col2 --to parquet|arrow -o <dir>`).
//!
//! Features:
//! - Strips partition columns from written files (standard Hive layout for clean round-trips).
//! - Persistent globally monotonic file sequence counter (`part-00000.parquet`, ...) so LRU
//!   eviction + reopening a partition NEVER overwrites earlier files.
//! - `MAX_OPEN_PART_WRITERS = 64` LRU cap with `BudgetPool` accounting.
//! - Symlink checks on every directory component AND target file before `AtomicFileWriter`.
//! - Temp files inside the target partition directory (same filesystem, zero `EXDEV`).
//! - Clean empty-input handling (creates `<out_dir>` and exits `0`).

#![forbid(unsafe_code)]

use std::collections::{BTreeMap, VecDeque};
use std::fs;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};

use stury::engine::{BatchSink, BudgetPool, EngineError};
use stury::host::{ByteWrite, CancelToken, IoError};
use stury::model::columnar::{BudgetAccount, LogicalType, OwnedBatch, VectorBatch};
use stury::model::format::FormatId;
use stury::model::write::{FormatBatchWriter, WriteError, WriteOptions};
use stury::model::{SourceError, SourceErrorKind};
use stury::ops::query::hive::{MAX_HIVE_SEGMENT_BYTES, encode_hive_segment};

use super::args::CliOptions;
use super::cancel;
use super::diag::CliError as E;
use super::io::AtomicFileWriter;
use super::out::{build_write_options_for, make_cli_batch_writer};

/// Maximum simultaneously open partition file writers before LRU flush/commit.
pub(crate) const MAX_OPEN_PART_WRITERS: usize = 64;
/// Approximate buffered bytes charged per open partition writer.
const EST_WRITER_BUF_BYTES: usize = 256 * 1024;
const DEFAULT_BUDGET_BYTES: usize = 256 * 1024 * 1024;

type PartKey = Vec<String>;

struct AtomicByteWriter(BufWriter<AtomicFileWriter>);

impl AtomicByteWriter {
    fn new(aw: AtomicFileWriter) -> Self {
        Self(BufWriter::with_capacity(EST_WRITER_BUF_BYTES, aw))
    }

    fn commit(mut self) -> Result<(), WriteError> {
        self.0.flush().map_err(map_std_io)?;
        let mut inner = self
            .0
            .into_inner()
            .map_err(|e| WriteError::Io(IoError::from(e.into_error())))?;
        inner.commit().map_err(map_std_io)
    }
}

impl ByteWrite for AtomicByteWriter {
    #[inline]
    fn write(&mut self, buf: &[u8]) -> Result<usize, IoError> {
        self.0.write(buf).map_err(IoError::from)
    }

    #[inline]
    fn write_all(&mut self, buf: &[u8]) -> Result<(), IoError> {
        self.0.write_all(buf).map_err(IoError::from)
    }

    #[inline]
    fn flush(&mut self) -> Result<(), IoError> {
        self.0.flush().map_err(IoError::from)
    }
}

#[inline]
fn map_std_io(e: std::io::Error) -> WriteError {
    WriteError::Io(IoError::from(e))
}

struct WriterMemGuard {
    budget: BudgetPool,
    bytes: usize,
}

impl Drop for WriterMemGuard {
    fn drop(&mut self) {
        if self.bytes > 0 {
            self.budget.release(self.bytes);
        }
    }
}

struct OpenPartWriter {
    writer: Box<dyn FormatBatchWriter>,
    out: AtomicByteWriter,
    _mem: WriterMemGuard,
}

impl OpenPartWriter {
    fn finish(mut self) -> Result<(), WriteError> {
        self.writer.finish(&mut self.out)?;
        self.out.commit()
    }
}

fn strip_trailing_separators(raw: &str) -> PathBuf {
    let is_sep = |b: u8| b == b'/' || (cfg!(windows) && b == b'\\');
    let bytes = raw.as_bytes();
    let mut end = bytes.len();
    while end > 0 && is_sep(bytes[end - 1]) {
        if end == 1 {
            break;
        }
        if cfg!(windows) && end == 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
            break;
        }
        end -= 1;
    }
    PathBuf::from(&raw[..end])
}

fn ensure_root_dir(raw: &str) -> Result<PathBuf, E> {
    if raw.is_empty() || raw.as_bytes().contains(&0) {
        return Err(E::usage("stury: invalid --output directory path"));
    }
    let path = strip_trailing_separators(raw);
    match fs::symlink_metadata(&path) {
        Ok(m) if m.file_type().is_symlink() => {
            return Err(E::usage(format!(
                "stury: --partition-by refuses symlink output directory '{raw}'"
            )));
        }
        Ok(m) if !m.is_dir() => {
            return Err(E::usage(format!(
                "stury: --partition-by output '{raw}' exists and is not a directory"
            )));
        }
        Ok(_) => return Ok(path),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(E::rt_at(raw, e)),
    }
    fs::create_dir_all(&path).map_err(|e| E::rt_at(raw, e))?;
    let meta = fs::symlink_metadata(&path).map_err(|e| E::rt_at(raw, e))?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err(E::usage(format!(
            "stury: --partition-by output '{raw}' is not a regular directory"
        )));
    }
    Ok(path)
}

fn ensure_partition_dir(root: &Path, segments: &[String]) -> Result<PathBuf, EngineError> {
    let mut cur = root.to_path_buf();
    for seg in segments {
        if seg.len() > MAX_HIVE_SEGMENT_BYTES {
            return Err(EngineError::Source(SourceError::new(
                "partition-by",
                SourceErrorKind::InvalidArgument,
                format!(
                    "--partition-by directory segment is {} bytes (exceeds filesystem limit of {MAX_HIVE_SEGMENT_BYTES} bytes)",
                    seg.len()
                ),
            )));
        }
        cur.push(seg);
        match fs::symlink_metadata(&cur) {
            Ok(m) if m.file_type().is_symlink() => {
                return Err(EngineError::Source(SourceError::new(
                    "partition-by",
                    SourceErrorKind::InvalidArgument,
                    format!(
                        "--partition-by refuses symlink directory component '{}'",
                        cur.display()
                    ),
                )));
            }
            Ok(m) if !m.is_dir() => {
                return Err(EngineError::Source(SourceError::new(
                    "partition-by",
                    SourceErrorKind::InvalidArgument,
                    format!(
                        "--partition-by path component '{}' is not a directory",
                        cur.display()
                    ),
                )));
            }
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                fs::create_dir(&cur).map_err(|ioe| EngineError::Io(IoError::from(ioe)))?;
            }
            Err(e) => return Err(EngineError::Io(IoError::from(e))),
        }
    }
    Ok(cur)
}

/// Checks `target` via `symlink_metadata`. Rejects symlinks and non-regular files immediately;
/// returns `Ok(true)` if an existing regular file occupies `target`, or `Ok(false)` if free.
fn verify_target_not_symlink(target: &Path) -> Result<bool, EngineError> {
    match fs::symlink_metadata(target) {
        Ok(m) if m.file_type().is_symlink() => Err(EngineError::Source(SourceError::new(
            "partition-by",
            SourceErrorKind::InvalidArgument,
            format!(
                "--partition-by refuses symlink target file '{}'",
                target.display()
            ),
        ))),
        Ok(m) if !m.is_file() => Err(EngineError::Source(SourceError::new(
            "partition-by",
            SourceErrorKind::InvalidArgument,
            format!(
                "--partition-by target '{}' is not a regular file",
                target.display()
            ),
        ))),
        Ok(_) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(EngineError::Io(IoError::from(e))),
    }
}

struct PartitionLayout {
    part_cols: Vec<(usize, String)>,
    data_col_indices: Vec<usize>,
    data_names: Vec<String>,
    data_schema: Vec<LogicalType>,
}

fn resolve_partition_layout(
    partition_by: &[String],
    output_names: &[String],
    output_schema: &[LogicalType],
) -> Result<PartitionLayout, String> {
    if output_names.len() != output_schema.len() {
        return Err(format!(
            "--partition-by output metadata mismatch ({} column names vs {} column types)",
            output_names.len(),
            output_schema.len()
        ));
    }
    let mut part_cols = Vec::with_capacity(partition_by.len());
    let mut part_idx_set = Vec::with_capacity(partition_by.len());
    for pcol in partition_by {
        let Some(pos) = output_names
            .iter()
            .position(|n| n.eq_ignore_ascii_case(pcol))
        else {
            return Err(format!(
                "--partition-by column '{pcol}' not found in query output columns [{}]",
                output_names.join(", ")
            ));
        };
        let base_ty = output_schema[pos].unwrap_dict();
        if matches!(
            base_ty,
            LogicalType::List(_) | LogicalType::Struct(_) | LogicalType::Binary
        ) {
            return Err(format!(
                "--partition-by column '{}' has unsupported type {base_ty:?} (lists, structs, and binary columns cannot be partition keys)",
                output_names[pos]
            ));
        }
        part_cols.push((pos, output_names[pos].clone()));
        part_idx_set.push(pos);
    }
    let mut data_col_indices = Vec::new();
    let mut data_names = Vec::new();
    let mut data_schema = Vec::new();
    for (i, (name, ty)) in output_names.iter().zip(output_schema.iter()).enumerate() {
        if !part_idx_set.contains(&i) {
            data_col_indices.push(i);
            data_names.push(name.clone());
            data_schema.push(ty.clone());
        }
    }
    if data_col_indices.is_empty() {
        return Err(String::from(
            "--partition-by cannot strip every output column; keep at least one data column",
        ));
    }
    Ok(PartitionLayout {
        part_cols,
        data_col_indices,
        data_names,
        data_schema,
    })
}

/// Streaming Hive-partitioned [`BatchSink`] writing Parquet or Arrow IPC files atomically under
/// `<out_dir>/<k1=v1>/<k2=v2>/part-NNNNN.<ext>`.
pub(crate) struct PartitionBatchSink {
    out_dir: PathBuf,
    fmt: FormatId,
    ext: &'static str,
    wo: WriteOptions,
    cli_opts: CliOptions,
    partition_by: Vec<String>,
    part_cols: Vec<(usize, String)>,
    data_col_indices: Vec<usize>,
    data_names: Vec<String>,
    data_schema: Vec<LogicalType>,
    meta_err: Option<EngineError>,
    open_writers: BTreeMap<PartKey, OpenPartWriter>,
    lru: VecDeque<PartKey>,
    next_file_seq: u64,
    budget: BudgetPool,
    emitted: u64,
}

impl PartitionBatchSink {
    pub(crate) fn new(
        out_dir: &str,
        fmt: FormatId,
        partition_by: &[String],
        output_names: &[String],
        output_schema: &[LogicalType],
        o: &CliOptions,
    ) -> Result<Self, E> {
        let ext = match fmt {
            FormatId::Parquet => "parquet",
            FormatId::ArrowIpc => "arrow",
            other => {
                return Err(E::usage(format!(
                    "stury: --partition-by only supports --to parquet or --to arrow (got '{}')",
                    other.name()
                )));
            }
        };
        if out_dir == "-" {
            return Err(E::usage(
                "stury: --partition-by requires -o <dir> (cannot write to stdout '-')",
            ));
        }
        let layout = resolve_partition_layout(partition_by, output_names, output_schema)
            .map_err(|msg| E::usage(format!("stury: {msg}")))?;

        let wo = build_write_options_for(o, fmt);
        // Validate writer options upfront before creating the output directory on disk.
        let _ = make_cli_batch_writer(fmt, wo.clone(), o).map_err(E::use_err)?;
        let out_path = ensure_root_dir(out_dir)?;
        let limit = o.max_memory.unwrap_or(DEFAULT_BUDGET_BYTES);
        let budget = BudgetPool::new(limit, None);

        Ok(Self {
            out_dir: out_path,
            fmt,
            ext,
            wo,
            cli_opts: o.clone(),
            partition_by: partition_by.to_vec(),
            part_cols: layout.part_cols,
            data_col_indices: layout.data_col_indices,
            data_names: layout.data_names,
            data_schema: layout.data_schema,
            meta_err: None,
            open_writers: BTreeMap::new(),
            lru: VecDeque::new(),
            next_file_seq: 0,
            budget,
            emitted: 0,
        })
    }

    pub(crate) const fn emitted(&self) -> u64 {
        self.emitted
    }

    fn touch_lru(&mut self, key: &PartKey) {
        if let Some(pos) = self.lru.iter().position(|k| k == key) {
            self.lru.remove(pos);
        }
        self.lru.push_back(key.clone());
    }

    fn evict_lru_one(&mut self) -> Result<(), EngineError> {
        let Some(victim_key) = self.lru.pop_front() else {
            return Ok(());
        };
        if let Some(pw) = self.open_writers.remove(&victim_key) {
            pw.finish()?;
        }
        Ok(())
    }

    fn ensure_writer(&mut self, key: &PartKey) -> Result<&mut OpenPartWriter, EngineError> {
        if self.open_writers.contains_key(key) {
            self.touch_lru(key);
            return Ok(self.open_writers.get_mut(key).expect("writer exists"));
        }
        while self.open_writers.len() >= MAX_OPEN_PART_WRITERS
            || (!self.open_writers.is_empty()
                && self.budget.used().saturating_add(EST_WRITER_BUF_BYTES) > self.budget.limit())
        {
            self.evict_lru_one()?;
        }
        let dir = ensure_partition_dir(&self.out_dir, key)?;
        let target_path = loop {
            if cancel::token().is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let seq = self.next_file_seq;
            self.next_file_seq = self.next_file_seq.checked_add(1).ok_or_else(|| {
                EngineError::Source(SourceError::new(
                    "partition-by",
                    SourceErrorKind::InvalidArgument,
                    "--partition-by file sequence counter overflow",
                ))
            })?;
            let cand = dir.join(format!("part-{seq:05}.{}", self.ext));
            if !verify_target_not_symlink(&cand)? {
                break cand;
            }
        };
        let target_str = target_path.to_string_lossy().into_owned();
        let aw = AtomicFileWriter::create_with_label(&target_str, true, true, "--partition-by")
            .map_err(|e| {
                EngineError::Source(SourceError::new(
                    "partition-by",
                    SourceErrorKind::InvalidArgument,
                    e.message,
                ))
            })?;
        let mut out = AtomicByteWriter::new(aw);
        let mut writer = make_cli_batch_writer(self.fmt, self.wo.clone(), &self.cli_opts)?;
        let name_refs: Vec<&str> = self.data_names.iter().map(String::as_str).collect();
        writer.begin(&name_refs, &self.data_schema, &mut out)?;
        let reserved = if self.budget.try_reserve(EST_WRITER_BUF_BYTES) {
            EST_WRITER_BUF_BYTES
        } else if self.open_writers.is_empty() {
            // Allow a single active writer even when --max-memory is smaller than one buffer.
            0
        } else {
            return Err(EngineError::OutOfMemory);
        };
        let mem = WriterMemGuard {
            budget: self.budget.clone(),
            bytes: reserved,
        };
        self.open_writers.insert(
            key.clone(),
            OpenPartWriter {
                writer,
                out,
                _mem: mem,
            },
        );
        self.lru.push_back(key.clone());
        Ok(self.open_writers.get_mut(key).expect("writer inserted"))
    }
}

impl BatchSink for PartitionBatchSink {
    fn set_output_meta(&mut self, names: &[String], schema: &[LogicalType]) {
        if !self.open_writers.is_empty()
            || self.emitted != 0
            || names.is_empty()
            || names.len() != schema.len()
        {
            return;
        }
        match resolve_partition_layout(&self.partition_by, names, schema) {
            Ok(layout) => {
                self.part_cols = layout.part_cols;
                self.data_col_indices = layout.data_col_indices;
                self.data_names = layout.data_names;
                self.data_schema = layout.data_schema;
                self.meta_err = None;
            }
            Err(msg) => {
                self.meta_err = Some(EngineError::Source(SourceError::new(
                    "partition-by",
                    SourceErrorKind::InvalidArgument,
                    msg,
                )));
            }
        }
    }

    fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
        if let Some(err) = &self.meta_err {
            return Err(err.clone());
        }
        if cancel::token().is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        if batch.is_empty() {
            return Ok(());
        }
        let mut groups: BTreeMap<PartKey, Vec<u32>> = BTreeMap::new();
        for logical_r in 0..batch.len() {
            let phys_r = batch
                .sel
                .as_ref()
                .map_or(logical_r, |s| s[logical_r] as usize);
            let mut key = Vec::with_capacity(self.part_cols.len());
            for (ci, col_name) in &self.part_cols {
                let sv = batch.columns[*ci].slice_row_typed_scalar(phys_r);
                let seg = encode_hive_segment(col_name, &sv).map_err(|msg| {
                    EngineError::Source(SourceError::new(
                        "partition-by",
                        SourceErrorKind::InvalidArgument,
                        format!("--partition-by: {msg}"),
                    ))
                })?;
                key.push(seg);
            }
            groups.entry(key).or_default().push(phys_r as u32);
        }

        let data_cols: Vec<_> = self
            .data_col_indices
            .iter()
            .map(|&ci| batch.columns[ci].clone())
            .collect();
        for (key, sel_rows) in groups {
            if cancel::token().is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let n = sel_rows.len() as u64;
            let sub = VectorBatch {
                columns: data_cols.clone(),
                sel: Some(sel_rows),
                raw_len: batch.raw_len,
                batch_seq: batch.batch_seq,
                batch_sub_seq: batch.batch_sub_seq,
                outlier_mask: None,
                outlier_rows: None,
            };
            let pw = self.ensure_writer(&key)?;
            pw.writer.write_batch(&sub, &mut pw.out)?;
            self.emitted += n;
        }
        Ok(())
    }

    fn finish(&mut self) -> Result<(), EngineError> {
        if let Some(err) = &self.meta_err {
            return Err(err.clone());
        }
        while !self.lru.is_empty() {
            if cancel::token().is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            self.evict_lru_one()?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use stury::model::columnar::{ColumnData, ColumnVector, ScalarValue};
    use stury::ops::query::hive::parse_hive_segments;

    fn mk_tmp(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!(
            "stury_partw_{tag}_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _ = fs::remove_dir_all(&p);
        p
    }

    #[test]
    fn empty_input_creates_dir_and_exits_cleanly() {
        let dir = mk_tmp("empty");
        let o = CliOptions::default();
        let mut sink = PartitionBatchSink::new(
            &dir.to_string_lossy(),
            FormatId::Parquet,
            &[String::from("yr")],
            &[String::from("yr"), String::from("val")],
            &[LogicalType::Int64, LogicalType::Int64],
            &o,
        )
        .unwrap();
        sink.finish().unwrap();
        assert!(dir.is_dir());
        assert_eq!(sink.emitted(), 0);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn lru_eviction_over_64_partitions_never_overwrites() {
        let dir = mk_tmp("lru");
        let o = CliOptions::default();
        let mut sink = PartitionBatchSink::new(
            &dir.to_string_lossy(),
            FormatId::Parquet,
            &[String::from("p")],
            &[String::from("p"), String::from("v")],
            &[LogicalType::Int64, LogicalType::Int64],
            &o,
        )
        .unwrap();
        // First batch writes partitions 0..70 (forces eviction of 0..6).
        let p1: Vec<i64> = (0..70).collect();
        let v1: Vec<i64> = (1000..1070).collect();
        sink.push_batch(VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(p1)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(v1)),
            ],
            70,
            0,
        ))
        .unwrap();
        // Second batch revisits evicted partition 0.
        sink.push_batch(VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![9999])),
            ],
            1,
            1,
        ))
        .unwrap();
        sink.finish().unwrap();

        let p0_dir = dir.join("p=0");
        let mut files: Vec<String> = fs::read_dir(&p0_dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        files.sort();
        assert_eq!(files.len(), 2, "partition 0 must have 2 files: {files:?}");
        assert_ne!(files[0], files[1]);
        assert!(
            parse_hive_segments(&format!("{}/p=0/{}", dir.display(), files[0]))[0].1
                == Some(String::from("0"))
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn float_nan_and_neg_zero_canonicalize_to_same_bucket() {
        let dir = mk_tmp("float");
        let o = CliOptions::default();
        let mut sink = PartitionBatchSink::new(
            &dir.to_string_lossy(),
            FormatId::ArrowIpc,
            &[String::from("k")],
            &[String::from("k"), String::from("v")],
            &[LogicalType::Float64, LogicalType::Int64],
            &o,
        )
        .unwrap();
        let qnan = f64::from_bits(0x7FF8_0000_0000_0001);
        let snan = f64::from_bits(0x7FF8_0000_0000_0099);
        sink.push_batch(VectorBatch::dense(
            vec![
                ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vec![-0.0, 0.0, qnan, snan]),
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3, 4])),
            ],
            4,
            0,
        ))
        .unwrap();
        sink.finish().unwrap();

        let mut dirs: Vec<String> = fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        dirs.sort();
        assert_eq!(dirs, vec!["k=0.0", "k=NaN"]);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rejects_symlink_partition_dir_and_bad_format() {
        let dir = mk_tmp("sym");
        fs::create_dir_all(&dir).unwrap();
        let o = CliOptions::default();
        assert!(
            PartitionBatchSink::new(
                &dir.to_string_lossy(),
                FormatId::Csv,
                &[String::from("k")],
                &[String::from("k"), String::from("v")],
                &[LogicalType::Utf8, LogicalType::Int64],
                &o,
            )
            .is_err()
        );
        #[cfg(unix)]
        {
            let target = mk_tmp("sym_target");
            fs::create_dir_all(&target).unwrap();
            std::os::unix::fs::symlink(&target, dir.join("k=evil")).unwrap();
            let mut sink = PartitionBatchSink::new(
                &dir.to_string_lossy(),
                FormatId::Parquet,
                &[String::from("k")],
                &[String::from("k"), String::from("v")],
                &[LogicalType::Utf8, LogicalType::Int64],
                &o,
            )
            .unwrap();
            let err = sink
                .push_batch(VectorBatch::dense(
                    vec![
                        ColumnVector::try_from_scalars(
                            LogicalType::Utf8,
                            &[ScalarValue::Utf8(String::from("evil"))],
                        )
                        .unwrap(),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
                    ],
                    1,
                    0,
                ))
                .unwrap_err();
            assert!(
                err.to_string().contains("symlink"),
                "expected symlink refusal, got: {err}"
            );
            let _ = fs::remove_dir_all(&target);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn rejects_symlink_output_root_even_with_trailing_slashes() {
        let base = mk_tmp("sym_root");
        let target = base.join("real_target");
        let link = base.join("evil_link");
        fs::create_dir_all(&target).unwrap();
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let o = CliOptions::default();
        for suffix in ["", "/", "///"] {
            let p = format!("{}{suffix}", link.display());
            let err = PartitionBatchSink::new(
                &p,
                FormatId::Parquet,
                &[String::from("k")],
                &[String::from("k"), String::from("v")],
                &[LogicalType::Utf8, LogicalType::Int64],
                &o,
            )
            .err()
            .expect("must reject symlink root");
            assert!(
                err.message.contains("symlink"),
                "suffix='{suffix}' got: {}",
                err.message
            );
            assert_eq!(err.exit_code, super::super::diag::EXIT_USAGE);
        }
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn rejects_complex_partition_types_and_oversized_segments_and_decodes_variant_scalars() {
        let dir = mk_tmp("types_var");
        let o = CliOptions::default();

        // List / Struct / Binary partition columns are rejected upfront with exit 2.
        for bad_ty in [
            LogicalType::List(Box::new(LogicalType::Int64)),
            LogicalType::Struct(std::sync::Arc::from([(Box::from("a"), LogicalType::Int64)])),
            LogicalType::Binary,
        ] {
            let err = PartitionBatchSink::new(
                &dir.to_string_lossy(),
                FormatId::Parquet,
                &[String::from("k")],
                &[String::from("k"), String::from("v")],
                &[bad_ty, LogicalType::Int64],
                &o,
            )
            .err()
            .expect("must reject complex/binary partition type");
            assert_eq!(err.exit_code, super::super::diag::EXIT_USAGE);
        }

        // Variant scalar partitioning decodes underlying scalars cleanly (no Debug fallback).
        let var_dir = dir.join("variant_ok");
        let mut sink = PartitionBatchSink::new(
            &var_dir.to_string_lossy(),
            FormatId::Parquet,
            &[String::from("k")],
            &[String::from("k"), String::from("v")],
            &[LogicalType::Variant, LogicalType::Int64],
            &o,
        )
        .unwrap();
        let mut vb_str = Vec::new();
        stury::model::columnar::variant_enc::encode_str(&mut vb_str, b"us/west");
        let mut vb_int = Vec::new();
        stury::model::columnar::variant_enc::encode_i64(&mut vb_int, 42);
        let var_col = ColumnVector::try_from_scalars(
            LogicalType::Variant,
            &[
                ScalarValue::variant(&stury::model::columnar::VARIANT_EMPTY_METADATA, &vb_str),
                ScalarValue::variant(&stury::model::columnar::VARIANT_EMPTY_METADATA, &vb_int),
                ScalarValue::Null,
            ],
        )
        .unwrap();
        sink.push_batch(VectorBatch::dense(
            vec![
                var_col,
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3])),
            ],
            3,
            0,
        ))
        .unwrap();
        sink.finish().unwrap();
        let mut pdirs: Vec<String> = fs::read_dir(&var_dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        pdirs.sort();
        assert_eq!(
            pdirs,
            vec!["k=42", "k=__HIVE_DEFAULT_PARTITION__", "k=us%2Fwest"]
        );

        // Nested array inside Variant is rejected cleanly.
        let mut vb_arr = Vec::new();
        stury::model::columnar::variant_enc::encode_array(&mut vb_arr, &[&[0x00u8]]);
        let bad_var_col = ColumnVector::try_from_scalars(
            LogicalType::Variant,
            &[ScalarValue::variant(
                &stury::model::columnar::VARIANT_EMPTY_METADATA,
                &vb_arr,
            )],
        )
        .unwrap();
        let mut sink_bad_var = PartitionBatchSink::new(
            &dir.join("variant_bad").to_string_lossy(),
            FormatId::Parquet,
            &[String::from("k")],
            &[String::from("k"), String::from("v")],
            &[LogicalType::Variant, LogicalType::Int64],
            &o,
        )
        .unwrap();
        let err = sink_bad_var
            .push_batch(VectorBatch::dense(
                vec![
                    bad_var_col,
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
                ],
                1,
                0,
            ))
            .unwrap_err();
        assert!(err.to_string().contains("array"), "got: {err}");

        // Encoded segment exceeding 255 bytes is rejected before create_dir.
        let long_dir = dir.join("long_seg");
        let mut sink_long = PartitionBatchSink::new(
            &long_dir.to_string_lossy(),
            FormatId::Parquet,
            &[String::from("k")],
            &[String::from("k"), String::from("v")],
            &[LogicalType::Utf8, LogicalType::Int64],
            &o,
        )
        .unwrap();
        let err = sink_long
            .push_batch(VectorBatch::dense(
                vec![
                    ColumnVector::try_from_scalars(
                        LogicalType::Utf8,
                        &[ScalarValue::Utf8("a".repeat(254))],
                    )
                    .unwrap(),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
                ],
                1,
                0,
            ))
            .unwrap_err();
        assert!(err.to_string().contains("255"), "got: {err}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rerun_into_non_empty_partition_dir_does_not_overwrite_existing_part_00000() {
        let dir = mk_tmp("rerun");
        let o = CliOptions::default();
        let write_one = |val: i64| {
            let mut sink = PartitionBatchSink::new(
                &dir.to_string_lossy(),
                FormatId::Parquet,
                &[String::from("p")],
                &[String::from("p"), String::from("v")],
                &[LogicalType::Int64, LogicalType::Int64],
                &o,
            )
            .unwrap();
            sink.push_batch(VectorBatch::dense(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![val])),
                ],
                1,
                0,
            ))
            .unwrap();
            sink.finish().unwrap();
        };
        write_one(100);
        let p0 = dir.join("p=1/part-00000.parquet");
        let orig_bytes = fs::read(&p0).unwrap();

        // Second run into the same directory must allocate part-00001.parquet and leave part-00000 untouched.
        write_one(200);
        assert_eq!(fs::read(&p0).unwrap(), orig_bytes);
        assert!(dir.join("p=1/part-00001.parquet").is_file());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn set_output_meta_updates_layout_and_rejects_invalid_partition_columns() {
        let dir = mk_tmp("set_meta");
        let o = CliOptions::default();

        // Start with placeholder pre-execution metadata (e.g. Null types before PIVOT resolves).
        let ok_dir = dir.join("ok");
        let mut sink = PartitionBatchSink::new(
            &ok_dir.to_string_lossy(),
            FormatId::Parquet,
            &[String::from("p")],
            &[String::from("p"), String::from("placeholder")],
            &[LogicalType::Null, LogicalType::Null],
            &o,
        )
        .unwrap();

        // Update metadata before the first batch: reorder `p`, add pivoted column, refine Null -> Int64/Utf8.
        sink.set_output_meta(
            &[String::from("q1"), String::from("p"), String::from("q2")],
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
        );
        sink.push_batch(VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7, 7])),
                ColumnVector::try_from_scalars(
                    LogicalType::Utf8,
                    &[
                        ScalarValue::Utf8(String::from("alpha")),
                        ScalarValue::Utf8(String::from("beta")),
                    ],
                )
                .unwrap(),
            ],
            2,
            0,
        ))
        .unwrap();
        // Once writers are open / rows emitted, subsequent set_output_meta calls are ignored.
        sink.set_output_meta(
            &[String::from("p"), String::from("v")],
            &[
                LogicalType::List(Box::new(LogicalType::Int64)),
                LogicalType::Int64,
            ],
        );
        sink.finish().unwrap();

        let written = ok_dir.join("p=7/part-00000.parquet");
        assert!(written.is_file());
        let tbl = super::super::input::load_table(
            &written.to_string_lossy(),
            Some(FormatId::Parquet),
            &o,
        )
        .unwrap();
        let schema = tbl.table_schema();
        let names: Vec<&str> = schema.columns.iter().map(|c| c.name.as_str()).collect();
        let types: Vec<LogicalType> = schema
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        assert_eq!(names, vec!["q1", "q2"]);
        assert_eq!(types, vec![LogicalType::Int64, LogicalType::Utf8]);
        let eng = stury::ops::query::QueryEngine::new().with_table("t", tbl);
        let res = eng
            .query_sql_serial("SELECT q1, q2 FROM t ORDER BY q1")
            .unwrap();
        assert_eq!(
            res.rows(),
            vec![
                vec![
                    ScalarValue::Int64(10),
                    ScalarValue::Utf8(String::from("alpha")),
                ],
                vec![
                    ScalarValue::Int64(20),
                    ScalarValue::Utf8(String::from("beta")),
                ],
            ]
        );

        // Complex partition column introduced via set_output_meta is rejected on push_batch and finish.
        let bad_ty_dir = dir.join("bad_ty");
        let mut bad_ty_sink = PartitionBatchSink::new(
            &bad_ty_dir.to_string_lossy(),
            FormatId::Parquet,
            &[String::from("p")],
            &[String::from("p"), String::from("v")],
            &[LogicalType::Null, LogicalType::Int64],
            &o,
        )
        .unwrap();
        bad_ty_sink.set_output_meta(
            &[String::from("p"), String::from("v")],
            &[
                LogicalType::List(Box::new(LogicalType::Int64)),
                LogicalType::Int64,
            ],
        );
        let err_push = bad_ty_sink
            .push_batch(VectorBatch::dense(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![2])),
                ],
                1,
                0,
            ))
            .unwrap_err();
        assert!(
            err_push.to_string().contains("unsupported type"),
            "got: {err_push}"
        );
        let err_fin = bad_ty_sink.finish().unwrap_err();
        assert!(
            err_fin.to_string().contains("unsupported type"),
            "got: {err_fin}"
        );

        // Missing partition column introduced via set_output_meta is rejected even on empty finish.
        let missing_dir = dir.join("missing");
        let mut missing_sink = PartitionBatchSink::new(
            &missing_dir.to_string_lossy(),
            FormatId::Parquet,
            &[String::from("p")],
            &[String::from("p"), String::from("v")],
            &[LogicalType::Int64, LogicalType::Int64],
            &o,
        )
        .unwrap();
        missing_sink.set_output_meta(
            &[String::from("other"), String::from("v")],
            &[LogicalType::Int64, LogicalType::Int64],
        );
        let err_miss = missing_sink.finish().unwrap_err();
        assert!(
            err_miss.to_string().contains("not found"),
            "got: {err_miss}"
        );

        let _ = fs::remove_dir_all(&dir);
    }
}
