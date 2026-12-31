//! Shared test mocks (`TempDir`, `TempFileGuard`, `ReadAt`, `BudgetAccount`, `DemandSink`,
//! and DuckDB CLI oracle helpers) used across integration suites.

#![allow(dead_code)]

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

use stury::host::{IoError, OwnedReadAt, ReadAt};
#[cfg(feature = "__columnar")]
use stury::model::columnar::BudgetAccount;
use stury::model::{DemandSink, NodeKind, NodeRole, SinkAction};

// ---------------------------------------------------------------------------
// Temporary Directory & File Guards
// ---------------------------------------------------------------------------

pub struct TempDir(pub PathBuf);

impl TempDir {
    pub fn new(tag: &str) -> Self {
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let id = SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("stury-it-{tag}-{}-{id}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        Self(dir)
    }

    pub fn root(&self) -> &Path {
        &self.0
    }

    pub fn root_s(&self) -> String {
        self.0.to_str().expect("utf8 temp dir").to_owned()
    }

    pub fn path(&self, rel: &str) -> PathBuf {
        self.0.join(rel)
    }

    pub fn path_s(&self, rel: &str) -> String {
        self.path(rel).to_str().expect("utf8 temp path").to_owned()
    }

    pub fn mkdir(&self, rel: &str) -> PathBuf {
        let p = self.path(rel);
        fs::create_dir_all(&p).expect("create dir");
        p
    }

    pub fn write(&self, rel: &str, data: impl AsRef<[u8]>) -> PathBuf {
        let p = self.path(rel);
        if let Some(parent) = p.parent() {
            fs::create_dir_all(parent).expect("create parent dirs");
        }
        fs::write(&p, data.as_ref()).expect("write fixture");
        p
    }

    pub fn write_s(&self, rel: &str, data: impl AsRef<[u8]>) -> String {
        self.write(rel, data)
            .to_str()
            .expect("utf8 temp path")
            .to_owned()
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub struct TempFileGuard(pub PathBuf);

impl TempFileGuard {
    pub fn new(tag: &str, ext: &str) -> Self {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let id = SEQ.fetch_add(1, Ordering::Relaxed);
        let path =
            std::env::temp_dir().join(format!("stury-it-{tag}-{}-{id}.{ext}", std::process::id()));
        let _ = fs::remove_file(&path);
        Self(path)
    }

    pub fn parquet(tag: &str) -> Self {
        Self::new(tag, "parquet")
    }

    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

// ---------------------------------------------------------------------------
// DuckDB CLI Oracle Helpers
// ---------------------------------------------------------------------------

pub fn duckdb_bin() -> Option<PathBuf> {
    let brew = Path::new("/opt/homebrew/bin/duckdb");
    if brew.is_file() {
        return Some(brew.to_path_buf());
    }
    if Command::new("duckdb")
        .arg("--version")
        .output()
        .is_ok_and(|out| out.status.success())
    {
        return Some(PathBuf::from("duckdb"));
    }
    assert!(
        std::env::var("STURY_REQUIRE_DUCKDB").as_deref() != Ok("1"),
        "STURY_REQUIRE_DUCKDB=1 set, but `duckdb` CLI was not found on PATH"
    );
    None
}

pub fn run_duckdb_csv(sql: &str, null_value: Option<&str>) -> String {
    let bin = duckdb_bin().expect("duckdb binary must be present");
    let mut cmd = Command::new(bin);
    cmd.arg("-csv").arg("-noheader");
    if let Some(nv) = null_value {
        cmd.arg("-nullvalue").arg(nv);
    }
    let out = cmd.arg("-c").arg(sql).output().expect("execute duckdb");
    assert!(
        out.status.success(),
        "duckdb failed:\nSQL: {sql}\nstderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8(out.stdout).expect("duckdb utf8 stdout")
}

pub fn run_duckdb(sql: &str) -> String {
    run_duckdb_csv(sql, None)
}

pub fn run_duckdb_null(sql: &str, null_value: &str) -> String {
    run_duckdb_csv(sql, Some(null_value))
}

// ---------------------------------------------------------------------------
// Reference Odin `stury` Binary Oracle (`STURY_ODIN_BIN`)
// ---------------------------------------------------------------------------

pub fn run_ref_stury(args: &[&str], input: &[u8]) -> Option<Vec<u8>> {
    let bin = std::env::var_os("STURY_ODIN_BIN")?;
    if !Path::new(&bin).exists() {
        return None;
    }
    let mut child = Command::new(&bin)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn reference stury");
    child.stdin.as_mut().unwrap().write_all(input).unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(
        out.status.success(),
        "reference stury {args:?} failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    Some(out.stdout)
}

pub fn run_ref_stury_json(fmt: &str, input: &str) -> Option<String> {
    let bin = std::env::var_os("STURY_ODIN_BIN")?;
    if !Path::new(&bin).exists() {
        return None;
    }
    let mut child = Command::new(&bin)
        .args(["--from", fmt, "-c"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .ok()?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(input.as_bytes()).ok()?;
    }
    let out = child.wait_with_output().ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8(out.stdout).ok()?.trim_end().to_owned())
}

// ---------------------------------------------------------------------------
// ReadAt Mocks
// ---------------------------------------------------------------------------

/// Non-slice `ReadAt` wrapper (`as_slice() == None`) forcing chunked/streaming reads.
pub struct NonSliceReadAt(pub Vec<u8>);

impl NonSliceReadAt {
    pub fn from_slice(data: &[u8]) -> Self {
        Self(data.to_vec())
    }
}

impl ReadAt for NonSliceReadAt {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
        let slice = self.0.get(start..end).ok_or(IoError::UnexpectedEof)?;
        buf.copy_from_slice(slice);
        Ok(())
    }
}

/// Slice-backed `ReadAt` wrapper (`as_slice() == Some(...)`).
pub struct SliceReadAt(pub Arc<[u8]>);

impl SliceReadAt {
    pub fn from_slice(data: &[u8]) -> Self {
        Self(Arc::from(data))
    }
}

impl ReadAt for SliceReadAt {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
        let slice = self.0.get(start..end).ok_or(IoError::UnexpectedEof)?;
        buf.copy_from_slice(slice);
        Ok(())
    }

    fn as_slice(&self) -> Option<&[u8]> {
        Some(&self.0)
    }
}

/// Non-slice `ReadAt` wrapper counting total `read_exact_at` calls and bytes read.
pub struct CountingReadAt {
    inner: OwnedReadAt,
    pub reads: AtomicUsize,
    pub bytes_read: AtomicUsize,
}

impl CountingReadAt {
    pub fn new(data: Vec<u8>) -> Self {
        Self::from_arc(Arc::from(data))
    }

    pub fn from_arc(data: Arc<[u8]>) -> Self {
        Self {
            inner: OwnedReadAt::new(data),
            reads: AtomicUsize::new(0),
            bytes_read: AtomicUsize::new(0),
        }
    }

    pub fn reset(&self) {
        self.reads.store(0, Ordering::SeqCst);
        self.bytes_read.store(0, Ordering::SeqCst);
    }

    pub fn reads(&self) -> usize {
        self.reads.load(Ordering::SeqCst)
    }

    pub fn bytes(&self) -> usize {
        self.bytes_read.load(Ordering::SeqCst)
    }
}

impl ReadAt for CountingReadAt {
    fn len(&self) -> u64 {
        self.inner.len()
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        self.reads.fetch_add(1, Ordering::SeqCst);
        self.bytes_read.fetch_add(buf.len(), Ordering::SeqCst);
        self.inner.read_exact_at(offset, buf)
    }
}

// ---------------------------------------------------------------------------
// BudgetAccount Mock
// ---------------------------------------------------------------------------

/// Thread-safe `BudgetAccount` mock supporting both unlimited tracking and strict byte caps.
#[cfg(feature = "__columnar")]
pub struct TrackBudget {
    pub limit: usize,
    pub used: AtomicUsize,
    pub peak: AtomicUsize,
    pub reserved: AtomicUsize,
    pub released: AtomicUsize,
}

#[cfg(feature = "__columnar")]
impl TrackBudget {
    pub fn unlimited() -> Self {
        Self::capped(usize::MAX)
    }

    pub fn capped(limit: usize) -> Self {
        Self {
            limit,
            used: AtomicUsize::new(0),
            peak: AtomicUsize::new(0),
            reserved: AtomicUsize::new(0),
            released: AtomicUsize::new(0),
        }
    }

    pub fn used(&self) -> usize {
        self.used.load(Ordering::SeqCst)
    }

    pub fn peak(&self) -> usize {
        self.peak.load(Ordering::SeqCst)
    }

    pub fn reserved(&self) -> usize {
        self.reserved.load(Ordering::SeqCst)
    }

    pub fn released(&self) -> usize {
        self.released.load(Ordering::SeqCst)
    }
}

#[cfg(feature = "__columnar")]
impl BudgetAccount for TrackBudget {
    fn try_reserve(&self, bytes: usize) -> bool {
        let mut cur = self.used.load(Ordering::SeqCst);
        loop {
            let Some(next) = cur.checked_add(bytes) else {
                return false;
            };
            if next > self.limit {
                return false;
            }
            match self
                .used
                .compare_exchange_weak(cur, next, Ordering::SeqCst, Ordering::SeqCst)
            {
                Ok(_) => {
                    self.peak.fetch_max(next, Ordering::SeqCst);
                    self.reserved.fetch_add(bytes, Ordering::SeqCst);
                    return true;
                }
                Err(actual) => cur = actual,
            }
        }
    }

    fn release(&self, bytes: usize) {
        self.used.fetch_sub(bytes, Ordering::SeqCst);
        self.released.fetch_add(bytes, Ordering::SeqCst);
    }
}

// ---------------------------------------------------------------------------
// DemandSink & CancelToken Mocks
// ---------------------------------------------------------------------------

/// No-op `DemandSink` that records whether `finish_regs` was invoked.
pub struct NoopDemandSink {
    pub finished: bool,
}

impl NoopDemandSink {
    pub const fn new() -> Self {
        Self { finished: false }
    }
}

impl DemandSink for NoopDemandSink {
    const IS_NOOP: bool = true;
    type Regs = ();

    fn init_regs(&mut self) {}

    fn finish_regs(&mut self, (): ()) {
        self.finished = true;
    }

    fn on_scalar(
        &mut self,
        (): (),
        _: u64,
        _: u32,
        _: NodeKind,
        _: NodeRole,
        _: u16,
    ) -> ((), SinkAction) {
        ((), SinkAction::Continue)
    }

    fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
        ((), SinkAction::Continue)
    }

    fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
        ((), SinkAction::Continue)
    }
}

#[allow(unused_imports)]
pub use crate::common::FlagCancel;
