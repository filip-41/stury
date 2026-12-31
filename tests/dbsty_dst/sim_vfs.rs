//! Deterministic in-memory virtual filesystem (`SimVfs`) and fault-injection engine for
//! Deterministic Simulation Testing (DST) of `.dbsty/` and `.sty` storage layers.
//!
//! - `#![forbid(unsafe_code)]`, zero ambient OS I/O, deterministic `BTreeMap` iteration.
//! - Separates durable on-disk state from volatile page-cache state + sector-granularity pending
//!   writes; models `sync_data`/`sync_all` independently from `sync_dir`.
//! - Models power loss with sector reordering, sub-sector torn writes, un-synced directory
//!   reversion, handle detachment (`IoError::Detached`), and clean advisory lock release.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use stury::host::{
    Clock, IoError, ReadAt, Rng, SplitMix64, StoreFile, StoreLock, StoreVfs, WriteAt,
};

/// Deterministic PRNG wrapping [`SplitMix64`].
#[derive(Debug, Clone)]
pub struct SimRng(SplitMix64);

impl SimRng {
    #[must_use]
    pub const fn new(seed: u64) -> Self {
        Self(SplitMix64::new(seed ^ 0xA076_1D64_78BD_642F))
    }
    #[inline]
    pub const fn next_u64(&mut self) -> u64 {
        self.0.next_word()
    }
    #[inline]
    pub fn gen_range(&mut self, upper: u64) -> u64 {
        assert!(upper > 0, "SimRng::gen_range called with upper == 0");
        if upper == 1 {
            return 0;
        }
        let zone = u64::MAX - (u64::MAX % upper);
        loop {
            let v = self.next_u64();
            if v < zone {
                return v % upper;
            }
        }
    }
    #[inline]
    pub fn gen_range_usize(&mut self, upper: usize) -> usize {
        self.gen_range(upper as u64) as usize
    }
    #[inline]
    pub fn chance_ppm(&mut self, ppm: u32) -> bool {
        ppm >= 1_000_000 || (ppm > 0 && self.gen_range(1_000_000) < u64::from(ppm))
    }
}

impl Rng for SimRng {
    #[inline]
    fn next_u64(&mut self) -> u64 {
        Self::next_u64(self)
    }
}

/// Deterministic thread-safe [`Clock`] supporting controlled skew injection.
#[derive(Debug)]
pub struct SimClock(AtomicU64);

impl SimClock {
    #[must_use]
    pub const fn new(initial_ns: u64) -> Self {
        Self(AtomicU64::new(initial_ns))
    }
    pub fn set_now_ns(&self, ns: u64) {
        self.0.store(ns, Ordering::Release);
    }
}

impl Clock for SimClock {
    #[inline]
    fn now_ns(&self) -> u64 {
        self.0.load(Ordering::Acquire)
    }
    #[inline]
    fn wall_ns(&self) -> u64 {
        self.0.load(Ordering::Acquire)
    }
}

/// Physical atomic sector size used to split un-fsynced writes for reordering and torn writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SectorSize {
    Bytes512 = 512,
    Bytes4096 = 4096,
}

impl SectorSize {
    #[inline]
    #[must_use]
    pub const fn bytes(self) -> u64 {
        self as u64
    }
}

/// Strategy governing how un-fsynced per-inode writes collapse during simulated power loss.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CrashPolicy {
    #[default]
    Randomized,
    DropAllUnsynced,
    TearAllUnsynced,
    ReorderSubset,
}

/// Automatic power-loss trigger evaluated during VFS and file operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CrashTrigger {
    #[default]
    Never,
    /// One-shot crash on the `k`-th write or `set_len` operation (1-indexed).
    OnWriteOp(u64),
    /// One-shot crash on the `k`-th `sync_data`, `sync_all`, or `sync_dir` operation (1-indexed).
    OnSyncOp(u64),
}

/// Crash trigger paired with its un-fsynced write collapse policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CrashSchedule {
    pub trigger: CrashTrigger,
    pub policy: CrashPolicy,
}

/// Category of VFS or file operation for fault matching and tracing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
#[repr(u8)]
pub enum OpKind {
    Read = 0,
    Write = 1,
    SetLen = 2,
    SyncData = 3,
    SyncAll = 4,
    SyncDir = 5,
    Open = 6,
    Create = 7,
    Rename = 8,
    Remove = 9,
    ReadDir = 10,
    TryLock = 11,
}

impl OpKind {
    const COUNT: usize = 12;
    #[inline]
    const fn index(self) -> usize {
        self as usize
    }
    #[inline]
    const fn is_write(self) -> bool {
        matches!(self, Self::Write | Self::SetLen)
    }
    #[inline]
    const fn is_sync(self) -> bool {
        matches!(self, Self::SyncData | Self::SyncAll | Self::SyncDir)
    }
}

/// Condition determining when a [`FaultRule`] fires.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FaultWhen {
    NextMatching { remaining: u32 },
    Probabilistic { ppm: u32 },
}

/// Concrete fault behavior applied when a [`FaultRule`] matches.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InjectedFault {
    /// Linux `fsyncgate`: fails sync with `IoError::Other` and evicts un-fsynced volatile state.
    FsyncGate,
    /// Caps a single `read_at`/`write_at` transfer to `max_bytes` (clamped to `1..len`).
    ShortIo { max_bytes: usize },
}

/// Targeted or probabilistic I/O fault rule.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FaultRule {
    pub op_filter: Option<OpKind>,
    pub file_prefix: Option<String>,
    pub when: FaultWhen,
    pub fault: InjectedFault,
}

impl FaultRule {
    #[must_use]
    pub const fn next_matching(op: OpKind, count: u32, fault: InjectedFault) -> Self {
        Self {
            op_filter: Some(op),
            file_prefix: None,
            when: FaultWhen::NextMatching { remaining: count },
            fault,
        }
    }
    #[must_use]
    pub const fn probabilistic(op: OpKind, ppm: u32, fault: InjectedFault) -> Self {
        Self {
            op_filter: Some(op),
            file_prefix: None,
            when: FaultWhen::Probabilistic { ppm },
            fault,
        }
    }
    #[must_use]
    pub fn with_file_prefix(mut self, prefix: impl Into<String>) -> Self {
        self.file_prefix = Some(prefix.into());
        self
    }
    fn matches_target(&self, op: OpKind, file: &str) -> bool {
        self.op_filter.is_none_or(|e| e == op)
            && self
                .file_prefix
                .as_deref()
                .is_none_or(|p| file.starts_with(p))
    }
}

/// Collection of I/O fault rules and optional ENOSPC byte quota.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FaultSchedule {
    pub rules: Vec<FaultRule>,
    pub max_total_bytes: Option<u64>,
}

impl FaultSchedule {
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }
    #[must_use]
    pub fn with_rule(mut self, rule: FaultRule) -> Self {
        self.rules.push(rule);
        self
    }
}

/// Complete configuration for [`SimVfs`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FaultConfig {
    pub sector_size: SectorSize,
    pub crash: CrashSchedule,
    pub faults: FaultSchedule,
    pub trace_enabled: bool,
}

impl Default for FaultConfig {
    fn default() -> Self {
        Self {
            sector_size: SectorSize::Bytes512,
            crash: CrashSchedule::default(),
            faults: FaultSchedule::default(),
            trace_enabled: false,
        }
    }
}

impl FaultConfig {
    #[must_use]
    pub const fn with_sector_size(mut self, sector_size: SectorSize) -> Self {
        self.sector_size = sector_size;
        self
    }
    #[must_use]
    pub const fn with_crash_trigger(mut self, trigger: CrashTrigger) -> Self {
        self.crash.trigger = trigger;
        self
    }
    #[must_use]
    pub const fn with_crash_policy(mut self, policy: CrashPolicy) -> Self {
        self.crash.policy = policy;
        self
    }
    #[must_use]
    pub fn with_fault_schedule(mut self, schedule: FaultSchedule) -> Self {
        self.faults = schedule;
        self
    }
}

/// Deterministic trace entry for verifying I/O counts (e.g. zero `.sty` reads on 0-hit queries).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IoOpRecord {
    pub op: OpKind,
    pub file: String,
}

#[derive(Debug, Clone)]
enum PendingOp {
    WriteSector { offset: u64, data: Vec<u8> },
    SetLen { new_len: u64 },
}

#[derive(Debug, Clone)]
struct Inode {
    durable: Vec<u8>,
    volatile: Vec<u8>,
    pending_writes: Vec<PendingOp>,
    open_handles: usize,
    last_name: String,
}

impl Inode {
    fn new(name: &str) -> Self {
        Self {
            durable: Vec::new(),
            volatile: Vec::new(),
            pending_writes: Vec::new(),
            open_handles: 0,
            last_name: String::from(name),
        }
    }

    fn apply_write_to_buf(buf: &mut Vec<u8>, offset: u64, data: &[u8]) {
        if data.is_empty() {
            return;
        }
        let start = offset as usize;
        let end = start + data.len();
        if buf.len() < end {
            buf.resize(end, 0);
        }
        buf[start..end].copy_from_slice(data);
    }

    fn record_sector_writes(&mut self, offset: u64, data: &[u8], sector_size: u64) {
        let mut cur_off = offset;
        let mut rem = data;
        while !rem.is_empty() {
            let take = rem
                .len()
                .min((sector_size - (cur_off % sector_size)) as usize);
            self.pending_writes.push(PendingOp::WriteSector {
                offset: cur_off,
                data: rem[..take].to_vec(),
            });
            cur_off += take as u64;
            rem = &rem[take..];
        }
    }

    fn apply_pending_op_durable(&mut self, op: &PendingOp) {
        match op {
            PendingOp::WriteSector { offset, data } => {
                Self::apply_write_to_buf(&mut self.durable, *offset, data);
            }
            PendingOp::SetLen { new_len } => self.durable.resize(*new_len as usize, 0),
        }
    }

    fn apply_torn_pending_op_durable(&mut self, op: &PendingOp, rng: &mut SimRng) {
        match op {
            PendingOp::WriteSector { offset, data } => {
                if data.len() >= 2 {
                    let prefix = 1 + rng.gen_range_usize(data.len() - 1);
                    Self::apply_write_to_buf(&mut self.durable, *offset, &data[..prefix]);
                } else if data.len() == 1 && rng.next_u64() & 1 == 0 {
                    Self::apply_write_to_buf(&mut self.durable, *offset, &[data[0] ^ 0x5A]);
                }
            }
            PendingOp::SetLen { new_len } => {
                let cur = self.durable.len() as u64;
                if *new_len != cur {
                    let mid = cur.min(*new_len) + cur.abs_diff(*new_len) / 2;
                    self.durable.resize(mid as usize, 0);
                }
            }
        }
    }

    fn collapse_on_power_loss(&mut self, policy: CrashPolicy, rng: &mut SimRng) {
        if self.pending_writes.is_empty() {
            self.volatile.clone_from(&self.durable);
            return;
        }
        let ops = core::mem::take(&mut self.pending_writes);
        let mode = match policy {
            CrashPolicy::Randomized => match rng.gen_range(100) {
                0..=24 => 0,
                25..=49 => 1,
                50..=74 => 2,
                75..=89 => 3,
                _ => 4,
            },
            CrashPolicy::DropAllUnsynced => 0,
            CrashPolicy::TearAllUnsynced => 1,
            CrashPolicy::ReorderSubset => 2,
        };
        match mode {
            0 => {}
            1 => {
                let tear_idx = rng.gen_range_usize(ops.len());
                for op in &ops[..tear_idx] {
                    self.apply_pending_op_durable(op);
                }
                self.apply_torn_pending_op_durable(&ops[tear_idx], rng);
            }
            2 => {
                for op in &ops {
                    match rng.gen_range(8) {
                        0..=3 => self.apply_pending_op_durable(op),
                        4 => self.apply_torn_pending_op_durable(op, rng),
                        _ => {}
                    }
                }
            }
            3 => {
                if ops.len() == 1 {
                    self.apply_torn_pending_op_durable(&ops[0], rng);
                } else {
                    let start = 1 + rng.gen_range_usize(ops.len() - 1);
                    for op in &ops[start..] {
                        self.apply_pending_op_durable(op);
                    }
                }
            }
            _ => {
                for op in &ops {
                    self.apply_pending_op_durable(op);
                }
            }
        }
        self.volatile.clone_from(&self.durable);
    }
}

#[derive(Debug)]
struct SimVfsInner {
    seed: u64,
    rng: SimRng,
    epoch: u64,
    next_inode_id: u64,
    next_lock_token: u64,
    durable_dir: BTreeMap<String, u64>,
    volatile_dir: BTreeMap<String, u64>,
    inodes: BTreeMap<u64, Inode>,
    locked_inodes: BTreeMap<u64, u64>,
    shared_locks: BTreeMap<u64, usize>,
    config: FaultConfig,
    kind_counts: [u64; OpKind::COUNT],
    crash_count: u64,
    trace: Vec<IoOpRecord>,
}

impl SimVfsInner {
    fn new(seed: u64, config: FaultConfig) -> Self {
        Self {
            seed,
            rng: SimRng::new(seed),
            epoch: 0,
            next_inode_id: 1,
            next_lock_token: 1,
            durable_dir: BTreeMap::new(),
            volatile_dir: BTreeMap::new(),
            inodes: BTreeMap::new(),
            locked_inodes: BTreeMap::new(),
            shared_locks: BTreeMap::new(),
            config,
            kind_counts: [0; OpKind::COUNT],
            crash_count: 0,
            trace: Vec::new(),
        }
    }

    fn record_op(&mut self, op: OpKind, file: &str) {
        self.kind_counts[op.index()] += 1;
        if self.config.trace_enabled {
            self.trace.push(IoOpRecord {
                op,
                file: String::from(file),
            });
        }
    }

    fn write_op_total(&self) -> u64 {
        self.kind_counts[OpKind::Write.index()] + self.kind_counts[OpKind::SetLen.index()]
    }

    fn sync_op_total(&self) -> u64 {
        self.kind_counts[OpKind::SyncData.index()]
            + self.kind_counts[OpKind::SyncAll.index()]
            + self.kind_counts[OpKind::SyncDir.index()]
    }

    fn check_crash_trigger(&mut self, op: OpKind) -> bool {
        let triggered = match self.config.crash.trigger {
            CrashTrigger::Never => false,
            CrashTrigger::OnWriteOp(k) => op.is_write() && self.write_op_total() == k,
            CrashTrigger::OnSyncOp(k) => op.is_sync() && self.sync_op_total() == k,
        };
        if triggered {
            self.config.crash.trigger = CrashTrigger::Never;
        }
        triggered
    }

    fn evaluate_fault_rule(&mut self, op: OpKind, file: &str) -> Option<InjectedFault> {
        for rule in &mut self.config.faults.rules {
            if !rule.matches_target(op, file) {
                continue;
            }
            let fires = match &mut rule.when {
                FaultWhen::NextMatching { remaining } => {
                    if *remaining > 0 {
                        *remaining -= 1;
                        true
                    } else {
                        false
                    }
                }
                FaultWhen::Probabilistic { ppm } => self.rng.chance_ppm(*ppm),
            };
            if fires {
                return Some(rule.fault);
            }
        }
        None
    }

    fn total_volatile_bytes(&self) -> u64 {
        self.inodes
            .iter()
            .filter(|&(id, inode)| {
                inode.open_handles > 0 || self.volatile_dir.values().any(|v| v == id)
            })
            .fold(0u64, |acc, (_, i)| {
                acc.saturating_add(i.volatile.len() as u64)
            })
    }

    fn check_quota(&self, inode_id: u64, new_end: u64) -> Result<(), IoError> {
        let Some(quota) = self.config.faults.max_total_bytes else {
            return Ok(());
        };
        let old_len = self
            .inodes
            .get(&inode_id)
            .map(|i| i.volatile.len() as u64)
            .ok_or(IoError::Detached)?;
        let growth = new_end.saturating_sub(old_len);
        if growth > 0 && self.total_volatile_bytes().saturating_add(growth) > quota {
            return Err(IoError::StorageFull);
        }
        Ok(())
    }

    fn gc_unreachable_inodes(&mut self) {
        let keep: Vec<u64> = self
            .inodes
            .iter()
            .filter_map(|(&id, inode)| {
                (inode.open_handles > 0
                    || self.volatile_dir.values().any(|&v| v == id)
                    || self.durable_dir.values().any(|&d| d == id))
                .then_some(id)
            })
            .collect();
        self.inodes.retain(|id, _| keep.binary_search(id).is_ok());
    }

    fn simulate_power_loss_locked(&mut self, crash_seed: u64, policy: CrashPolicy) {
        self.epoch = self.epoch.wrapping_add(1);
        self.crash_count += 1;
        self.locked_inodes.clear();
        self.shared_locks.clear();
        let mut crash_rng = SimRng::new(crash_seed);
        for inode in self.inodes.values_mut() {
            inode.collapse_on_power_loss(policy, &mut crash_rng);
            inode.open_handles = 0;
        }
        self.volatile_dir.clone_from(&self.durable_dir);
        self.gc_unreachable_inodes();
    }

    fn file_name_for_inode(&self, inode_id: u64) -> String {
        for (name, &id) in &self.volatile_dir {
            if id == inode_id {
                return name.clone();
            }
        }
        self.inodes
            .get(&inode_id)
            .map(|i| i.last_name.clone())
            .unwrap_or_default()
    }

    fn read_inode_at(
        &mut self,
        inode_id: u64,
        handle_epoch: u64,
        offset: u64,
        buf: &mut [u8],
    ) -> Result<usize, IoError> {
        if handle_epoch != self.epoch {
            return Err(IoError::Detached);
        }
        let name = self.file_name_for_inode(inode_id);
        self.record_op(OpKind::Read, &name);
        let mut max_read = buf.len();
        if let Some(InjectedFault::ShortIo { max_bytes }) =
            self.evaluate_fault_rule(OpKind::Read, &name)
            && buf.len() > 1
        {
            max_read = max_bytes.max(1).min(buf.len() - 1);
        }
        let Some(inode) = self.inodes.get(&inode_id) else {
            return Err(IoError::Detached);
        };
        let total = inode.volatile.len() as u64;
        if offset >= total || buf.is_empty() {
            return Ok(0);
        }
        let avail = (total - offset).min(max_read as u64) as usize;
        let start = offset as usize;
        buf[..avail].copy_from_slice(&inode.volatile[start..start + avail]);
        Ok(avail)
    }
}

fn validate_store_segment(name: &str) -> Result<&str, IoError> {
    if name.is_empty()
        || name == "."
        || name == ".."
        || name
            .bytes()
            .any(|b| matches!(b, b'/' | b'\\' | b'\0' | b':'))
    {
        return Err(IoError::InvalidInput);
    }
    Ok(name)
}

/// Deterministic in-memory [`StoreVfs`] with dual durable/volatile storage, sector-level
/// crash-consistency simulation, fault injection, and bit-rot injection.
pub struct SimVfs {
    inner: Arc<Mutex<SimVfsInner>>,
}

impl core::fmt::Debug for SimVfs {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        let g = self.lock_inner();
        f.debug_struct("SimVfs")
            .field("seed", &g.seed)
            .field("epoch", &g.epoch)
            .field("crash_count", &g.crash_count)
            .field("durable_files", &g.durable_dir.len())
            .field("volatile_files", &g.volatile_dir.len())
            .finish()
    }
}

impl SimVfs {
    #[must_use]
    pub fn new(seed: u64) -> Self {
        Self::with_config(seed, FaultConfig::default())
    }
    #[must_use]
    pub fn with_config(seed: u64, config: FaultConfig) -> Self {
        Self {
            inner: Arc::new(Mutex::new(SimVfsInner::new(seed, config))),
        }
    }
    fn lock_inner(&self) -> std::sync::MutexGuard<'_, SimVfsInner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn simulate_power_loss_with_policy(&self, seed: u64, policy: CrashPolicy) {
        let mut g = self.lock_inner();
        g.simulate_power_loss_locked(seed, policy);
    }
    pub fn set_fault_config(&self, config: FaultConfig) {
        self.lock_inner().config = config;
    }
    pub fn set_byte_quota(&self, max_total_bytes: Option<u64>) {
        self.lock_inner().config.faults.max_total_bytes = max_total_bytes;
    }
    pub fn push_fault_rule(&self, rule: FaultRule) {
        self.lock_inner().config.faults.rules.push(rule);
    }
    pub fn clear_faults(&self) {
        let mut g = self.lock_inner();
        g.config.crash.trigger = CrashTrigger::Never;
        g.config.faults.rules.clear();
        g.config.faults.max_total_bytes = None;
    }
    pub fn set_tracing(&self, enabled: bool) {
        self.lock_inner().config.trace_enabled = enabled;
    }

    pub fn corrupt_file_bit(
        &self,
        name: &str,
        byte_offset: u64,
        bit_mask: u8,
    ) -> Result<(), IoError> {
        self.corrupt_durable_bytes(name, byte_offset, &[bit_mask])
    }

    pub fn corrupt_durable_bytes(
        &self,
        name: &str,
        byte_offset: u64,
        xor_mask: &[u8],
    ) -> Result<(), IoError> {
        validate_store_segment(name)?;
        let mut g = self.lock_inner();
        let inode_id = g
            .volatile_dir
            .get(name)
            .copied()
            .or_else(|| g.durable_dir.get(name).copied())
            .ok_or(IoError::NotFound)?;
        let inode = g.inodes.get_mut(&inode_id).ok_or(IoError::NotFound)?;
        let start = usize::try_from(byte_offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = start
            .checked_add(xor_mask.len())
            .ok_or(IoError::UnexpectedEof)?;
        let (in_d, in_v) = (end <= inode.durable.len(), end <= inode.volatile.len());
        if !in_d && !in_v {
            return Err(IoError::UnexpectedEof);
        }
        if in_d {
            for (dst, &m) in inode.durable[start..end].iter_mut().zip(xor_mask) {
                *dst ^= m;
            }
        }
        if in_v {
            for (dst, &m) in inode.volatile[start..end].iter_mut().zip(xor_mask) {
                *dst ^= m;
            }
        }
        Ok(())
    }

    #[must_use]
    pub fn durable_file_names(&self) -> Vec<String> {
        self.lock_inner().durable_dir.keys().cloned().collect()
    }
    #[must_use]
    pub fn durable_bytes(&self, name: &str) -> Option<Vec<u8>> {
        let g = self.lock_inner();
        let &id = g.durable_dir.get(name)?;
        g.inodes.get(&id).map(|i| i.durable.clone())
    }
    #[must_use]
    pub fn write_op_count(&self) -> u64 {
        self.lock_inner().write_op_total()
    }
    #[must_use]
    pub fn sync_op_count(&self) -> u64 {
        self.lock_inner().sync_op_total()
    }
    #[must_use]
    pub fn crash_count(&self) -> u64 {
        self.lock_inner().crash_count
    }
    #[must_use]
    pub fn total_volatile_bytes(&self) -> u64 {
        self.lock_inner().total_volatile_bytes()
    }
    #[must_use]
    pub fn op_trace(&self) -> Vec<IoOpRecord> {
        self.lock_inner().trace.clone()
    }

    #[must_use]
    pub fn clone_durable_snapshot(&self) -> Self {
        let g = self.lock_inner();
        let mut snap = SimVfsInner::new(
            g.seed,
            FaultConfig::default().with_sector_size(g.config.sector_size),
        );
        snap.next_inode_id = g.next_inode_id;
        snap.durable_dir = g.durable_dir.clone();
        snap.volatile_dir = g.durable_dir.clone();
        for &id in g.durable_dir.values() {
            if let Some(src) = g.inodes.get(&id) {
                snap.inodes.insert(
                    id,
                    Inode {
                        durable: src.durable.clone(),
                        volatile: src.durable.clone(),
                        pending_writes: Vec::new(),
                        open_handles: 0,
                        last_name: src.last_name.clone(),
                    },
                );
            }
        }
        Self {
            inner: Arc::new(Mutex::new(snap)),
        }
    }

    fn open_file_inner(&self, name: &str) -> Result<SimFile, IoError> {
        validate_store_segment(name)?;
        let mut g = self.lock_inner();
        g.record_op(OpKind::Open, name);
        let &inode_id = g.volatile_dir.get(name).ok_or(IoError::NotFound)?;
        let inode = g.inodes.get_mut(&inode_id).ok_or(IoError::NotFound)?;
        inode.open_handles += 1;
        Ok(SimFile {
            inner: Arc::clone(&self.inner),
            inode_id,
            epoch: g.epoch,
        })
    }

    fn try_lock(&self, name: &str, exclusive: bool) -> Result<Box<dyn StoreLock>, IoError> {
        validate_store_segment(name)?;
        let mut g = self.lock_inner();
        g.record_op(OpKind::TryLock, name);
        let inode_id = match g.volatile_dir.get(name) {
            Some(&id) => id,
            None => {
                let id = g.next_inode_id;
                g.next_inode_id += 1;
                g.inodes.insert(id, Inode::new(name));
                g.volatile_dir.insert(String::from(name), id);
                id
            }
        };
        if g.locked_inodes.contains_key(&inode_id)
            || (exclusive && g.shared_locks.get(&inode_id).copied().unwrap_or(0) > 0)
        {
            return Err(IoError::WouldBlock);
        }
        let lock_token = if exclusive {
            let tok = g.next_lock_token;
            g.next_lock_token += 1;
            g.locked_inodes.insert(inode_id, tok);
            Some(tok)
        } else {
            *g.shared_locks.entry(inode_id).or_insert(0) += 1;
            None
        };
        if let Some(inode) = g.inodes.get_mut(&inode_id) {
            inode.open_handles += 1;
        }
        Ok(Box::new(SimLock {
            file: SimFile {
                inner: Arc::clone(&self.inner),
                inode_id,
                epoch: g.epoch,
            },
            lock_token,
        }))
    }
}

impl StoreVfs for SimVfs {
    fn open_file(&self, name: &str) -> Result<Box<dyn StoreFile>, IoError> {
        Ok(Box::new(self.open_file_inner(name)?))
    }
    fn open_read_only(&self, name: &str) -> Result<Box<dyn ReadAt>, IoError> {
        Ok(Box::new(self.open_file_inner(name)?))
    }
    fn create_file(&self, name: &str) -> Result<Box<dyn StoreFile>, IoError> {
        validate_store_segment(name)?;
        let mut g = self.lock_inner();
        g.record_op(OpKind::Create, name);
        if g.volatile_dir.contains_key(name) {
            return Err(IoError::AlreadyExists);
        }
        let inode_id = g.next_inode_id;
        g.next_inode_id += 1;
        let mut inode = Inode::new(name);
        inode.open_handles = 1;
        g.inodes.insert(inode_id, inode);
        g.volatile_dir.insert(String::from(name), inode_id);
        Ok(Box::new(SimFile {
            inner: Arc::clone(&self.inner),
            inode_id,
            epoch: g.epoch,
        }))
    }
    fn rename(&self, from: &str, to: &str) -> Result<(), IoError> {
        validate_store_segment(from)?;
        validate_store_segment(to)?;
        let mut g = self.lock_inner();
        g.record_op(OpKind::Rename, from);
        let inode_id = g.volatile_dir.remove(from).ok_or(IoError::NotFound)?;
        if let Some(inode) = g.inodes.get_mut(&inode_id) {
            inode.last_name = String::from(to);
        }
        g.volatile_dir.insert(String::from(to), inode_id);
        g.gc_unreachable_inodes();
        Ok(())
    }
    fn remove_file(&self, name: &str) -> Result<(), IoError> {
        validate_store_segment(name)?;
        let mut g = self.lock_inner();
        g.record_op(OpKind::Remove, name);
        g.volatile_dir.remove(name).ok_or(IoError::NotFound)?;
        g.gc_unreachable_inodes();
        Ok(())
    }
    fn read_dir_names(&self) -> Result<Vec<String>, IoError> {
        let mut g = self.lock_inner();
        g.record_op(OpKind::ReadDir, "");
        Ok(g.volatile_dir.keys().cloned().collect())
    }
    fn sync_dir(&self) -> Result<(), IoError> {
        let mut g = self.lock_inner();
        g.record_op(OpKind::SyncDir, "");
        if g.check_crash_trigger(OpKind::SyncDir) {
            let (cseed, policy) = (g.rng.next_u64(), g.config.crash.policy);
            g.simulate_power_loss_locked(cseed, policy);
            return Err(IoError::Detached);
        }
        if matches!(
            g.evaluate_fault_rule(OpKind::SyncDir, ""),
            Some(InjectedFault::FsyncGate)
        ) {
            g.volatile_dir = g.durable_dir.clone();
            g.gc_unreachable_inodes();
            return Err(IoError::Other);
        }
        g.durable_dir = g.volatile_dir.clone();
        g.gc_unreachable_inodes();
        Ok(())
    }
    fn try_lock_exclusive(&self, name: &str) -> Result<Box<dyn StoreLock>, IoError> {
        self.try_lock(name, true)
    }
    fn try_lock_shared(&self, name: &str) -> Result<Box<dyn StoreLock>, IoError> {
        self.try_lock(name, false)
    }
}

/// Positional file handle backed by [`SimVfs`]; detaches automatically on power loss.
#[derive(Debug)]
pub struct SimFile {
    inner: Arc<Mutex<SimVfsInner>>,
    inode_id: u64,
    epoch: u64,
}

impl SimFile {
    fn lock_inner(&self) -> std::sync::MutexGuard<'_, SimVfsInner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }
    fn sync_file_internal(&self, op: OpKind) -> Result<(), IoError> {
        let mut g = self.lock_inner();
        if self.epoch != g.epoch {
            return Err(IoError::Detached);
        }
        let name = g.file_name_for_inode(self.inode_id);
        g.record_op(op, &name);
        if g.check_crash_trigger(op) {
            let (cseed, policy) = (g.rng.next_u64(), g.config.crash.policy);
            g.simulate_power_loss_locked(cseed, policy);
            return Err(IoError::Detached);
        }
        if matches!(
            g.evaluate_fault_rule(op, &name),
            Some(InjectedFault::FsyncGate)
        ) {
            if let Some(inode) = g.inodes.get_mut(&self.inode_id) {
                inode.pending_writes.clear();
                inode.volatile.clone_from(&inode.durable);
            }
            return Err(IoError::Other);
        }
        let inode = g.inodes.get_mut(&self.inode_id).ok_or(IoError::Detached)?;
        inode.durable.clone_from(&inode.volatile);
        inode.pending_writes.clear();
        Ok(())
    }
}

impl Drop for SimFile {
    fn drop(&mut self) {
        let mut g = self.lock_inner();
        if self.epoch == g.epoch {
            if let Some(inode) = g.inodes.get_mut(&self.inode_id) {
                inode.open_handles = inode.open_handles.saturating_sub(1);
            }
            g.gc_unreachable_inodes();
        }
    }
}

impl ReadAt for SimFile {
    fn len(&self) -> u64 {
        self.file_len().unwrap_or(0)
    }
    fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize, IoError> {
        self.lock_inner()
            .read_inode_at(self.inode_id, self.epoch, offset, buf)
    }
    fn read_exact_at(&self, mut offset: u64, mut buf: &mut [u8]) -> Result<(), IoError> {
        if buf.is_empty() {
            return if offset <= self.file_len()? {
                Ok(())
            } else {
                Err(IoError::UnexpectedEof)
            };
        }
        while !buf.is_empty() {
            let n = self.read_at(offset, buf)?;
            if n == 0 {
                return Err(IoError::UnexpectedEof);
            }
            offset = offset.checked_add(n as u64).ok_or(IoError::InvalidInput)?;
            buf = &mut buf[n..];
        }
        Ok(())
    }
}

impl WriteAt for SimFile {
    fn write_at(&self, offset: u64, buf: &[u8]) -> Result<usize, IoError> {
        let mut g = self.lock_inner();
        if self.epoch != g.epoch {
            return Err(IoError::Detached);
        }
        if buf.is_empty() {
            return Ok(0);
        }
        let name = g.file_name_for_inode(self.inode_id);
        g.record_op(OpKind::Write, &name);
        let sector_size = g.config.sector_size.bytes();
        let req_end = offset
            .checked_add(buf.len() as u64)
            .ok_or(IoError::InvalidInput)?;
        let _ = usize::try_from(req_end).map_err(|_| IoError::OutOfMemory)?;

        if g.check_crash_trigger(OpKind::Write) {
            let (cseed, policy) = (g.rng.next_u64(), g.config.crash.policy);
            if let Some(inode) = g.inodes.get_mut(&self.inode_id) {
                inode.record_sector_writes(offset, buf, sector_size);
            }
            g.simulate_power_loss_locked(cseed, policy);
            return Err(IoError::Detached);
        }

        let mut write_len = buf.len();
        if let Some(InjectedFault::ShortIo { max_bytes }) =
            g.evaluate_fault_rule(OpKind::Write, &name)
            && buf.len() > 1
        {
            write_len = max_bytes.max(1).min(buf.len() - 1);
        }
        let slice = &buf[..write_len];
        let new_end = offset
            .checked_add(slice.len() as u64)
            .ok_or(IoError::InvalidInput)?;
        g.check_quota(self.inode_id, new_end)?;
        let inode = g.inodes.get_mut(&self.inode_id).ok_or(IoError::Detached)?;
        Inode::apply_write_to_buf(&mut inode.volatile, offset, slice);
        inode.record_sector_writes(offset, slice, sector_size);
        Ok(write_len)
    }

    fn write_all_at(&self, mut offset: u64, mut buf: &[u8]) -> Result<(), IoError> {
        if buf.is_empty() {
            return if self.epoch == self.lock_inner().epoch {
                Ok(())
            } else {
                Err(IoError::Detached)
            };
        }
        while !buf.is_empty() {
            let n = self.write_at(offset, buf)?;
            if n == 0 {
                return Err(IoError::Other);
            }
            offset = offset.checked_add(n as u64).ok_or(IoError::InvalidInput)?;
            buf = &buf[n..];
        }
        Ok(())
    }
}

impl StoreFile for SimFile {
    fn file_len(&self) -> Result<u64, IoError> {
        let g = self.lock_inner();
        if self.epoch != g.epoch {
            return Err(IoError::Detached);
        }
        Ok(g.inodes
            .get(&self.inode_id)
            .ok_or(IoError::Detached)?
            .volatile
            .len() as u64)
    }

    fn set_len(&self, new_len: u64) -> Result<(), IoError> {
        let mut g = self.lock_inner();
        if self.epoch != g.epoch {
            return Err(IoError::Detached);
        }
        let target = usize::try_from(new_len).map_err(|_| IoError::OutOfMemory)?;
        let name = g.file_name_for_inode(self.inode_id);
        g.record_op(OpKind::SetLen, &name);
        if g.check_crash_trigger(OpKind::SetLen) {
            let (cseed, policy) = (g.rng.next_u64(), g.config.crash.policy);
            if let Some(inode) = g.inodes.get_mut(&self.inode_id) {
                inode.pending_writes.push(PendingOp::SetLen { new_len });
            }
            g.simulate_power_loss_locked(cseed, policy);
            return Err(IoError::Detached);
        }
        g.check_quota(self.inode_id, new_len)?;
        let inode = g.inodes.get_mut(&self.inode_id).ok_or(IoError::Detached)?;
        inode.volatile.resize(target, 0);
        inode.pending_writes.push(PendingOp::SetLen { new_len });
        Ok(())
    }

    fn sync_data(&self) -> Result<(), IoError> {
        self.sync_file_internal(OpKind::SyncData)
    }
    fn sync_all(&self) -> Result<(), IoError> {
        self.sync_file_internal(OpKind::SyncAll)
    }
}

/// Advisory lock handle backed by [`SimFile`]; releases on drop unless detached by crash.
#[derive(Debug)]
pub struct SimLock {
    file: SimFile,
    lock_token: Option<u64>,
}

impl ReadAt for SimLock {
    fn len(&self) -> u64 {
        self.file.len()
    }
    fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize, IoError> {
        self.file.read_at(offset, buf)
    }
    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        self.file.read_exact_at(offset, buf)
    }
}

impl WriteAt for SimLock {
    fn write_at(&self, offset: u64, buf: &[u8]) -> Result<usize, IoError> {
        self.file.write_at(offset, buf)
    }
    fn write_all_at(&self, offset: u64, buf: &[u8]) -> Result<(), IoError> {
        self.file.write_all_at(offset, buf)
    }
}

impl StoreFile for SimLock {
    fn file_len(&self) -> Result<u64, IoError> {
        self.file.file_len()
    }
    fn set_len(&self, new_len: u64) -> Result<(), IoError> {
        self.file.set_len(new_len)
    }
    fn sync_data(&self) -> Result<(), IoError> {
        self.file.sync_data()
    }
    fn sync_all(&self) -> Result<(), IoError> {
        self.file.sync_all()
    }
}

impl StoreLock for SimLock {}

impl Drop for SimLock {
    fn drop(&mut self) {
        let mut g = self.file.lock_inner();
        if self.file.epoch == g.epoch {
            if let Some(token) = self.lock_token {
                if g.locked_inodes.get(&self.file.inode_id) == Some(&token) {
                    g.locked_inodes.remove(&self.file.inode_id);
                }
            } else if let Some(count) = g.shared_locks.get_mut(&self.file.inode_id) {
                *count = count.saturating_sub(1);
                if *count == 0 {
                    g.shared_locks.remove(&self.file.inode_id);
                }
            }
        }
    }
}
