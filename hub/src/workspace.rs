use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock, mpsc};
use std::time::{Duration, Instant};

use notify::{Event, RecommendedWatcher, RecursiveMode, Watcher};
use serde::Serialize;
use serde_json::{Value, json};
use tokio::sync::broadcast;

use crate::config::{
    AccessLevel, ExposureRule, HubConfig, STATE_DIR_NAME, SavedQuery, SourceConfig, SourceKind,
    format_iso8601_millis, is_exact_path_pattern, is_known_mcp_tool, is_valid_query_lang,
    now_iso8601, validate_glob_pattern,
};
use crate::ffi;
use crate::index::{
    ActivityEntry, IndexStore, IndexedFile, LocalIndexStore, MAX_SINGLE_CACHED_FILE_BYTES,
    MAX_WARM_CACHE_BYTES, WarmFileCache, build_indexed_file, now_millis,
};
use crate::sources::{
    LocalSource, MAX_FILE_BYTES, ObjectStamp, Source, SourceFileMeta, detect_format_for_file,
    expand_tilde, is_disallowed_mount_dir_name, is_disallowed_segment, normalize_virtual_path,
    path_segments_allowed, read_bounded_with_stamp, slugify_source_id, stamp_from_metadata,
    validate_source_id,
};

pub use crate::sources::{WorkspaceError, compute_etag};

#[derive(Debug, Clone, Serialize)]
pub struct FileEntry {
    pub path: String,
    pub source_id: String,
    pub format: String,
    pub format_id: u32,
    pub size: u64,
    pub mtime: u64,
    pub editable: bool,
    pub access: AccessLevel,
    pub is_binary: bool,
    pub is_tabular: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub row_count: Option<u64>,
    pub sheets_count: usize,
    pub tables_count: usize,
    pub has_formulas: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct SourceInfo {
    pub id: String,
    pub name: String,
    pub kind: SourceKind,
    pub path: String,
    pub paused: bool,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub schema: Option<String>,
    pub is_primary: bool,
    pub file_count: usize,
    pub formats: Vec<String>,
    pub last_synced_at: Option<u64>,
    pub watching: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct SearchResultItem {
    pub kind: String,
    pub path: String,
    pub source_id: String,
    pub format: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sheet: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub table: Option<String>,
    pub access: AccessLevel,
}

#[derive(Debug, Clone)]
pub struct FileAccessDecision {
    pub source_id: String,
    pub rel_path: String,
    pub virtual_path: String,
    pub canonical_virtual_path: String,
    pub access: AccessLevel,
    pub schema: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct FsEvent {
    pub kind: String,
    pub paths: Vec<String>,
}

#[derive(Debug, Clone)]
pub enum HubEvent {
    Fs(FsEvent),
    Activity(ActivityEntry),
}

struct WatcherTask {
    kind: String,
    source_id: String,
    virtual_paths: Vec<String>,
}

struct WatcherShared {
    watched_roots: RwLock<Vec<(String, PathBuf)>>,
    auto_sync: AtomicBool,
}

struct CachedFileRead {
    dedup_key: PathBuf,
    bytes: Arc<[u8]>,
    fmt: u32,
    etag: String,
}

struct PendingCacheEntry {
    virtual_path: String,
    dedup_key: PathBuf,
    etag: String,
    fmt: u32,
    stamp: ObjectStamp,
    bytes: Arc<[u8]>,
}

fn push_bounded_cache_entry(
    queue: &mut VecDeque<PendingCacheEntry>,
    total_bytes: &mut usize,
    entry: PendingCacheEntry,
    max_single_bytes: usize,
    max_total_bytes: usize,
) {
    let byte_len = entry.bytes.len();
    if byte_len > max_single_bytes || byte_len > max_total_bytes {
        return;
    }
    while *total_bytes + byte_len > max_total_bytes {
        let Some(evicted) = queue.pop_front() else {
            break;
        };
        *total_bytes = total_bytes.saturating_sub(evicted.bytes.len());
    }
    *total_bytes += byte_len;
    queue.push_back(entry);
}

pub struct Workspace {
    primary_root: PathBuf,
    root_name: String,
    state_dir: PathBuf,
    read_only: bool,
    config: RwLock<HubConfig>,
    sources: Arc<RwLock<Vec<Arc<dyn Source>>>>,
    source_sync_times: RwLock<HashMap<String, u64>>,
    index: Arc<dyn IndexStore>,
    cache: Arc<WarmFileCache>,
    events_tx: broadcast::Sender<HubEvent>,
    watcher: Mutex<Option<RecommendedWatcher>>,
    watcher_shared: Arc<WatcherShared>,
    _watcher_worker_tx: Option<mpsc::Sender<WatcherTask>>,
    watcher_active: bool,
    config_write_lock: Mutex<()>,
    sync_lock: Arc<Mutex<()>>,
    inspect_runs: Arc<AtomicU64>,
    activity_seq: AtomicU64,
}

impl Workspace {
    pub fn open(dir: &Path, read_only: bool) -> Result<Self, WorkspaceError> {
        Self::open_with_state_dir(dir, None, read_only)
    }

    pub fn open_with_state_dir(
        dir: &Path,
        state_dir_override: Option<&Path>,
        read_only: bool,
    ) -> Result<Self, WorkspaceError> {
        let primary_root = fs::canonicalize(dir).map_err(WorkspaceError::Io)?;
        if !primary_root.is_dir() {
            return Err(WorkspaceError::NotFound(dir.display().to_string()));
        }
        let root_name = primary_root
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| primary_root.display().to_string());

        let state_dir = match state_dir_override {
            Some(p) => p.to_path_buf(),
            None => primary_root.join(STATE_DIR_NAME),
        };
        let persist_state = !read_only || state_dir_override.is_some();

        let cfg = if persist_state {
            HubConfig::load_or_init(&state_dir, &root_name, read_only)
        } else {
            HubConfig::load_read_only(&state_dir, &root_name, read_only)
        }
        .map_err(WorkspaceError::Io)?;
        let index: Arc<dyn IndexStore> = Arc::new(
            LocalIndexStore::open_with_persistence(&state_dir, persist_state)
                .map_err(WorkspaceError::Io)?,
        );
        let cache = Arc::new(WarmFileCache::new());

        // Mount primary + any configured local sources
        let primary_name = cfg
            .sources
            .iter()
            .find(|s| s.id == "primary")
            .map(|s| s.name.clone())
            .unwrap_or_else(|| root_name.clone());
        let primary_src: Arc<dyn Source> =
            Arc::new(LocalSource::open("primary".into(), primary_name, &primary_root)?);
        let mut mounted: Vec<Arc<dyn Source>> = vec![primary_src];

        for sc in &cfg.sources {
            if sc.id == "primary" || sc.kind != SourceKind::Local {
                continue;
            }
            let target = expand_tilde(&sc.path);
            match LocalSource::open(sc.id.clone(), sc.name.clone(), &target) {
                Ok(src) => mounted.push(Arc::new(src)),
                Err(e) => {
                    eprintln!(
                        "stury-hub: warning: skipping configured source '{}' ({}): {e}",
                        sc.id, sc.path
                    );
                }
            }
        }

        let (events_tx, _) = broadcast::channel(256);
        let inspect_runs = Arc::new(AtomicU64::new(0));
        let sync_lock = Arc::new(Mutex::new(()));
        let sources = Arc::new(RwLock::new(mounted));
        let watcher_shared = Arc::new(WatcherShared {
            watched_roots: RwLock::new(Vec::new()),
            auto_sync: AtomicBool::new(cfg.auto_sync),
        });

        let (work_tx, work_rx) = mpsc::channel::<WatcherTask>();
        let watcher = match create_multi_watcher(
            Arc::clone(&watcher_shared),
            Arc::clone(&sources),
            work_tx.clone(),
        ) {
            Ok(w) => Some(w),
            Err(e) => {
                eprintln!("stury-hub: warning: filesystem watcher unavailable: {e}");
                None
            }
        };
        let watcher_active = watcher.is_some();

        let ws = Self {
            primary_root,
            root_name,
            state_dir,
            read_only,
            config: RwLock::new(cfg),
            sources: Arc::clone(&sources),
            source_sync_times: RwLock::new(HashMap::new()),
            index,
            cache,
            events_tx,
            watcher: Mutex::new(watcher),
            watcher_shared,
            _watcher_worker_tx: Some(work_tx),
            watcher_active,
            config_write_lock: Mutex::new(()),
            sync_lock: Arc::clone(&sync_lock),
            inspect_runs,
            activity_seq: AtomicU64::new(1),
        };

        // Prune index entries from removed sources, then incrementally sync active sources
        ws.prune_orphaned_index_entries();
        let _ = ws.sync_all_sources();
        ws.refresh_watched_roots();

        // Spawn lightweight background watcher worker to incrementally re-index changed files
        if watcher_active {
            spawn_watcher_worker(
                work_rx,
                Arc::clone(&ws.index),
                Arc::clone(&ws.cache),
                Arc::clone(&ws.sources),
                ws.events_tx.clone(),
                Arc::clone(&ws.inspect_runs),
                Arc::clone(&ws.sync_lock),
                Arc::clone(&ws.watcher_shared),
            );
        }

        Ok(ws)
    }

    fn is_source_active(&self, source_id: &str) -> bool {
        self.sources
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .any(|s| s.id() == source_id)
    }

    fn is_same_source_active(&self, src: &Arc<dyn Source>) -> bool {
        is_same_source_in(&self.sources, src)
    }

    fn mutate_config<R, F>(&self, f: F) -> Result<R, WorkspaceError>
    where
        F: FnOnce(&mut HubConfig) -> Result<R, WorkspaceError>,
    {
        if self.read_only {
            return Err(WorkspaceError::ReadOnly);
        }
        let _cfg_guard = self
            .config_write_lock
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let mut next_cfg = self.config.read().unwrap_or_else(|e| e.into_inner()).clone();
        let result = f(&mut next_cfg)?;
        next_cfg.save(&self.state_dir).map_err(WorkspaceError::Io)?;
        {
            let mut cfg = self.config.write().unwrap_or_else(|e| e.into_inner());
            *cfg = next_cfg;
        }
        Ok(result)
    }

    fn prune_orphaned_index_entries(&self) {
        let active_ids: HashSet<String> = {
            let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
            srcs.iter().map(|s| s.id().to_string()).collect()
        };
        let existing = self.index.list_entries();
        let mut removed = false;
        for entry in existing {
            if !active_ids.contains(&entry.source_id) {
                self.index
                    .remove_entry_for_source(&entry.source_id, &entry.path);
                removed = true;
            }
        }
        if removed {
            let _ = self.index.flush();
        }
    }

    /// Recomputes and applies watched roots strictly serialized under `self.watcher` lock
    /// so concurrent add/remove/pause operations can never leave `watched_roots` desynced.
    fn refresh_watched_roots(&self) {
        let mut watcher_guard = self.watcher.lock().unwrap_or_else(|e| e.into_inner());
        let desired: Vec<(String, PathBuf)> = {
            let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
            let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
            let mut list = Vec::new();
            for s in srcs.iter() {
                if !s.caps().watchable {
                    continue;
                }
                let paused = cfg
                    .sources
                    .iter()
                    .find(|c| c.id == s.id())
                    .is_some_and(|c| c.paused);
                if !paused
                    && let Some(root) = s.root_path()
                {
                    list.push((s.id().to_string(), root.to_path_buf()));
                }
            }
            list
        };

        // Read current roots, then release the RwLock BEFORE calling notify's
        // watch()/unwatch() — on macOS FSEvents, unwatch() waits synchronously
        // for any in-flight callback, which acquires watched_roots.read().
        let prev = self
            .watcher_shared
            .watched_roots
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone();

        {
            let mut current = self
                .watcher_shared
                .watched_roots
                .write()
                .unwrap_or_else(|e| e.into_inner());
            *current = desired.clone();
        }

        if let Some(ref mut w) = *watcher_guard {
            for (_, old_root) in &prev {
                if !desired.iter().any(|(_, r)| r == old_root) {
                    let _ = w.unwatch(old_root);
                }
            }
            for (_, new_root) in &desired {
                if !prev.iter().any(|(_, r)| r == new_root)
                    && let Err(e) = w.watch(new_root, RecursiveMode::Recursive)
                {
                    eprintln!(
                        "stury-hub: warning: failed to watch {}: {e}",
                        new_root.display()
                    );
                }
            }
        }
    }

    pub fn root_name(&self) -> &str {
        &self.root_name
    }

    pub fn root_path(&self) -> &Path {
        &self.primary_root
    }

    pub fn mounted_canonical_roots(&self) -> HashSet<PathBuf> {
        let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
        srcs.iter()
            .filter_map(|s| s.root_path().map(Path::to_path_buf))
            .collect()
    }

    pub fn state_dir(&self) -> &Path {
        &self.state_dir
    }

    pub fn is_read_only(&self) -> bool {
        self.read_only
    }

    pub fn inspect_runs(&self) -> u64 {
        self.inspect_runs.load(Ordering::Relaxed)
    }

    pub fn subscribe(&self) -> broadcast::Receiver<HubEvent> {
        self.events_tx.subscribe()
    }

    pub fn config_snapshot(&self) -> HubConfig {
        self.config.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn last_synced_at_iso(&self) -> Option<String> {
        let times = self
            .source_sync_times
            .read()
            .unwrap_or_else(|e| e.into_inner());
        times.values().copied().max().map(format_iso8601_millis)
    }

    pub fn index(&self) -> &Arc<dyn IndexStore> {
        &self.index
    }

    // ---- Virtual path routing & exposure evaluation

    fn make_virtual_path(source_id: &str, rel_path: &str) -> String {
        if source_id == "primary" {
            rel_path.to_string()
        } else {
            format!("{source_id}/{rel_path}")
        }
    }

    fn resolve_source_and_rel(
        &self,
        virtual_path: &str,
    ) -> Result<(Arc<dyn Source>, String, String), WorkspaceError> {
        let norm = normalize_virtual_path(virtual_path)?;

        let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
        if let Some((first, rest)) = norm.split_once('/')
            && first != "primary"
            && let Some(src) = srcs.iter().find(|s| s.id() == first)
        {
            return Ok((Arc::clone(src), rest.to_string(), norm));
        }
        // If path equals a mounted non-primary source id with no file under it
        if norm != "primary" && srcs.iter().any(|s| s.id() == norm) {
            return Err(WorkspaceError::NotFound(virtual_path.to_string()));
        }
        let primary = srcs
            .iter()
            .find(|s| s.id() == "primary")
            .ok_or_else(|| WorkspaceError::NotFound(virtual_path.to_string()))?;
        Ok((Arc::clone(primary), norm.clone(), norm))
    }

    /// Evaluates exposure rules for an existing file (canonicalizing symlinks & case variants).
    /// Releases `config.read()` BEFORE performing disk syscalls.
    pub fn evaluate_file_access(
        &self,
        virtual_path: &str,
    ) -> Result<FileAccessDecision, WorkspaceError> {
        self.evaluate_file_access_inner(virtual_path, false)
    }

    /// Evaluates exposure rules for a write/save target that may not exist yet:
    /// canonicalizes the deepest existing ancestor BEFORE evaluating exposure rules on BOTH
    /// the requested virtual path and the canonicalized ancestor + remaining segments.
    pub fn evaluate_file_access_for_write(
        &self,
        virtual_path: &str,
    ) -> Result<FileAccessDecision, WorkspaceError> {
        self.evaluate_file_access_inner(virtual_path, true)
    }

    fn evaluate_file_access_inner(
        &self,
        virtual_path: &str,
        allow_nonexistent: bool,
    ) -> Result<FileAccessDecision, WorkspaceError> {
        let (src, rel, norm_vpath) = self.resolve_source_and_rel(virtual_path)?;

        // Fast-path check under brief config read lock; drop lock BEFORE any disk syscalls.
        {
            let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
            let (acc_req, sch_req) =
                cfg.evaluate_access(&norm_vpath, src.id(), &rel, self.read_only);
            if acc_req == AccessLevel::Excluded {
                return Ok(FileAccessDecision {
                    source_id: src.id().to_string(),
                    rel_path: rel,
                    virtual_path: norm_vpath.clone(),
                    canonical_virtual_path: norm_vpath,
                    access: AccessLevel::Excluded,
                    schema: sch_req,
                });
            }
        }

        // Disk canonicalization with NO config lock held.
        let canon_rel = if allow_nonexistent {
            src.canonicalize_target(&rel)?
        } else {
            src.canonicalize_existing(&rel)?
        };
        let canon_vpath = Self::make_virtual_path(src.id(), &canon_rel);

        // Evaluate BOTH requested and canonical virtual paths against a single consistent config snapshot.
        let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
        let (acc_req, sch_req) =
            cfg.evaluate_access(&norm_vpath, src.id(), &rel, self.read_only);
        let (acc_can, sch_can) =
            cfg.evaluate_access(&canon_vpath, src.id(), &canon_rel, self.read_only);
        drop(cfg);

        let effective = AccessLevel::stricter(acc_req, acc_can);
        let schema = if acc_can.strictness_rank() >= acc_req.strictness_rank() {
            sch_can.or(sch_req)
        } else {
            sch_req.or(sch_can)
        };

        Ok(FileAccessDecision {
            source_id: src.id().to_string(),
            rel_path: rel,
            virtual_path: norm_vpath,
            canonical_virtual_path: canon_vpath,
            access: effective,
            schema,
        })
    }

    // ---- Cached zero-copy reading & inspection

    fn read_file_cached_internal(
        &self,
        virtual_path: &str,
    ) -> Result<CachedFileRead, WorkspaceError> {
        let (src, rel, _norm_vpath) = self.resolve_source_and_rel(virtual_path)?;
        let (canon_rel, stat_stamp, _stat_mtime_ns) = src.stat_object(&rel)?;
        let canon_vpath = Self::make_virtual_path(src.id(), &canon_rel);

        if let Some((dedup_key, c_bytes, c_fmt, c_etag)) =
            self.cache.get_if_fresh(&canon_vpath, &stat_stamp)
        {
            return Ok(CachedFileRead {
                dedup_key,
                bytes: c_bytes,
                fmt: c_fmt,
                etag: c_etag,
            });
        }

        // Atomically open + stat fd + read bounded bytes so stamp always matches bytes.
        let (read_canon_rel, bytes, stamp, _mtime_ns) = src.read_object(&rel)?;
        let read_canon_vpath = Self::make_virtual_path(src.id(), &read_canon_rel);
        let dedup_key = src.canonical_dedup_key(&read_canon_rel);
        let etag = compute_etag(&bytes);
        let fmt = detect_format_for_file(&read_canon_vpath, &bytes);
        let arc_bytes: Arc<[u8]> = Arc::from(bytes);
        if self.is_same_source_active(&src) {
            self.cache.put(
                read_canon_vpath,
                dedup_key.clone(),
                etag.clone(),
                fmt,
                stamp,
                Arc::clone(&arc_bytes),
            );
        }
        Ok(CachedFileRead {
            dedup_key,
            bytes: arc_bytes,
            fmt,
            etag,
        })
    }

    pub fn read_file_with_meta(
        &self,
        virtual_path: &str,
    ) -> Result<(Arc<[u8]>, u32, String), WorkspaceError> {
        let r = self.read_file_cached_internal(virtual_path)?;
        Ok((r.bytes, r.fmt, r.etag))
    }

    /// Reads a workspace file returning `(canonical_dedup_key, zero-copy bytes, format_id)`.
    pub fn read_file_canonical(
        &self,
        virtual_path: &str,
    ) -> Result<(PathBuf, Arc<[u8]>, u32), WorkspaceError> {
        let r = self.read_file_cached_internal(virtual_path)?;
        Ok((r.dedup_key, r.bytes, r.fmt))
    }

    /// Reads a workspace file for query resolution, refusing any file excluded by exposure rules.
    pub fn read_file_canonical_checked(
        &self,
        virtual_path: &str,
    ) -> Result<(PathBuf, Arc<[u8]>, u32), WorkspaceError> {
        let decision = self.evaluate_file_access(virtual_path)?;
        if decision.access == AccessLevel::Excluded {
            return Err(WorkspaceError::AccessDenied(format!(
                "file '{virtual_path}' is excluded by exposure rules"
            )));
        }
        self.read_file_canonical(&decision.virtual_path)
    }

    /// Returns cached inspect JSON from `IndexStore` when `ObjectStamp` is unchanged;
    /// otherwise refreshes the file's index entry on demand.
    pub fn inspect_file_cached(&self, virtual_path: &str) -> Result<Value, WorkspaceError> {
        let (src, rel, norm_vpath) = self.resolve_source_and_rel(virtual_path)?;
        let (canon_rel, stat_stamp, stat_mtime_ns) = src.stat_object(&rel)?;
        let canon_vpath = Self::make_virtual_path(src.id(), &canon_rel);

        let entry = if let Some(cached) = self.index.get_entry(&canon_vpath)
            && cached.source_id == src.id()
            && cached.matches_stamp(&stat_stamp, stat_mtime_ns)
            && cached.inspect.is_some()
        {
            cached
        } else {
            let (dedup_key, arc_bytes, fmt, etag, read_canon_rel, read_canon_vpath, stamp, mtime_ns) =
                if let Some((c_dedup, c_bytes, c_fmt, c_etag)) =
                    self.cache.get_if_fresh(&canon_vpath, &stat_stamp)
                {
                    (
                        c_dedup,
                        c_bytes,
                        c_fmt,
                        c_etag,
                        canon_rel,
                        canon_vpath,
                        stat_stamp,
                        stat_mtime_ns,
                    )
                } else {
                    let (r_canon_rel, bytes, r_stamp, r_mtime_ns) = src.read_object(&rel)?;
                    let r_canon_vpath = Self::make_virtual_path(src.id(), &r_canon_rel);
                    let r_dedup = src.canonical_dedup_key(&r_canon_rel);
                    let r_etag = compute_etag(&bytes);
                    let r_fmt = detect_format_for_file(&r_canon_vpath, &bytes);
                    let r_arc: Arc<[u8]> = Arc::from(bytes);
                    (
                        r_dedup,
                        r_arc,
                        r_fmt,
                        r_etag,
                        r_canon_rel,
                        r_canon_vpath,
                        r_stamp,
                        r_mtime_ns,
                    )
                };

            let meta = SourceFileMeta {
                source_id: src.id().to_string(),
                rel_path: read_canon_rel,
                virtual_path: read_canon_vpath.clone(),
                stamp: stamp.clone(),
                mtime_ns,
            };
            self.inspect_runs.fetch_add(1, Ordering::Relaxed);
            let built = build_indexed_file(&meta, &arc_bytes, etag.clone(), fmt);
            {
                let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
                if self.is_same_source_active(&src) {
                    let superseded = self.index.get_entry(&built.path).is_some_and(|existing| {
                        existing.source_id == built.source_id
                            && existing.stamp != built.stamp
                            && existing.mtime_ns > built.mtime_ns
                    });
                    if !superseded {
                        self.cache.put(
                            read_canon_vpath,
                            dedup_key,
                            etag,
                            fmt,
                            stamp,
                            arc_bytes,
                        );
                        self.index.upsert_entry(built.clone());
                        let _ = self.index.flush();
                    }
                }
            }
            built
        };

        let mut info = entry.inspect.unwrap_or_else(|| {
            json!({
                "format": entry.format,
                "size_bytes": entry.size,
                "facts": [],
            })
        });
        let access = {
            let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
            let (acc_req, _) = cfg.evaluate_access(&norm_vpath, src.id(), &rel, self.read_only);
            let (acc_can, _) =
                cfg.evaluate_access(&entry.path, &entry.source_id, &entry.rel_path, self.read_only);
            AccessLevel::stricter(acc_req, acc_can)
        };
        if let Some(obj) = info.as_object_mut() {
            obj.insert("path".into(), json!(entry.path));
            obj.insert("source_id".into(), json!(entry.source_id));
            obj.insert("etag".into(), json!(entry.etag));
            obj.insert("access".into(), json!(access));
            obj.insert("is_binary".into(), json!(entry.is_binary));
            obj.insert("is_tabular".into(), json!(entry.is_tabular));
        }
        Ok(info)
    }

    pub fn atomic_write_checked(
        &self,
        virtual_path: &str,
        expected_etag: Option<&str>,
        new_bytes: &[u8],
    ) -> Result<String, WorkspaceError> {
        if self.read_only {
            return Err(WorkspaceError::ReadOnly);
        }
        if new_bytes.len() as u64 > MAX_FILE_BYTES {
            return Err(WorkspaceError::TooLarge(new_bytes.len() as u64));
        }
        let (src, rel, norm_vpath) = self.resolve_source_and_rel(virtual_path)?;
        if !src.caps().writable {
            return Err(WorkspaceError::AccessDenied(format!(
                "source '{}' is read-only",
                src.id()
            )));
        }

        // Write + post-rename stamp are returned atomically under source write_lock.
        let outcome = src.write_checked(&rel, expected_etag, new_bytes)?;
        let canon_vpath = Self::make_virtual_path(src.id(), &outcome.canonical_rel);
        let fmt = detect_format_for_file(&canon_vpath, new_bytes);
        let dedup_key = src.canonical_dedup_key(&outcome.canonical_rel);
        let arc_bytes: Arc<[u8]> = Arc::from(new_bytes.to_vec());

        let meta = SourceFileMeta {
            source_id: src.id().to_string(),
            rel_path: outcome.canonical_rel,
            virtual_path: canon_vpath.clone(),
            stamp: outcome.stamp.clone(),
            mtime_ns: outcome.mtime_ns,
        };
        self.inspect_runs.fetch_add(1, Ordering::Relaxed);
        let indexed = build_indexed_file(&meta, new_bytes, outcome.etag.clone(), fmt);

        {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
            if self.is_same_source_active(&src) {
                if norm_vpath != canon_vpath {
                    self.cache.invalidate(&norm_vpath);
                }
                self.cache.put(
                    canon_vpath.clone(),
                    dedup_key,
                    outcome.etag.clone(),
                    fmt,
                    outcome.stamp,
                    arc_bytes,
                );
                self.index.upsert_entry(indexed);
                let _ = self.index.flush();
            }
        }

        let _ = self.events_tx.send(HubEvent::Fs(FsEvent {
            kind: "modified".to_string(),
            paths: vec![canon_vpath],
        }));

        Ok(outcome.etag)
    }

    /// Low-level atomic save after exposure + schema-on-write + MutationGate checks have passed.
    /// Callers should route through `ops::mutate::execute` rather than calling this directly.
    pub(crate) fn save_file_checked(
        &self,
        virtual_path: &str,
        bytes: &[u8],
        overwrite: bool,
    ) -> Result<(String, bool, String, String), WorkspaceError> {
        if self.read_only {
            return Err(WorkspaceError::ReadOnly);
        }
        if bytes.len() as u64 > MAX_FILE_BYTES {
            return Err(WorkspaceError::TooLarge(bytes.len() as u64));
        }
        let (src, rel, norm_vpath) = self.resolve_source_and_rel(virtual_path)?;
        if !src.caps().writable {
            return Err(WorkspaceError::AccessDenied(format!(
                "source '{}' is read-only",
                src.id()
            )));
        }

        // Write + post-rename stamp returned atomically under source write_lock.
        let outcome = src.save_atomic(&rel, bytes, overwrite)?;
        let canon_vpath = Self::make_virtual_path(src.id(), &outcome.canonical_rel);

        let fmt = detect_format_for_file(&canon_vpath, bytes);
        let fmt_str = if fmt == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(&canon_vpath) {
            "ndjson".to_string()
        } else {
            ffi::format_name(fmt).to_string()
        };

        let dedup_key = src.canonical_dedup_key(&outcome.canonical_rel);
        let arc_bytes: Arc<[u8]> = Arc::from(bytes.to_vec());
        let meta = SourceFileMeta {
            source_id: src.id().to_string(),
            rel_path: outcome.canonical_rel,
            virtual_path: canon_vpath.clone(),
            stamp: outcome.stamp.clone(),
            mtime_ns: outcome.mtime_ns,
        };
        self.inspect_runs.fetch_add(1, Ordering::Relaxed);
        let indexed = build_indexed_file(&meta, bytes, outcome.etag.clone(), fmt);

        {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
            if self.is_same_source_active(&src) {
                if norm_vpath != canon_vpath {
                    self.cache.invalidate(&norm_vpath);
                }
                self.cache.put(
                    canon_vpath.clone(),
                    dedup_key,
                    outcome.etag.clone(),
                    fmt,
                    outcome.stamp,
                    arc_bytes,
                );
                self.index.upsert_entry(indexed);
                let _ = self.index.flush();
            }
        }

        let _ = self.events_tx.send(HubEvent::Fs(FsEvent {
            kind: if outcome.created { "created" } else { "modified" }.to_string(),
            paths: vec![canon_vpath.clone()],
        }));

        Ok((canon_vpath, outcome.created, fmt_str, outcome.etag))
    }

    // ---- Catalog, Search, and Indexing

    pub fn list_files(&self) -> Result<Vec<FileEntry>, WorkspaceError> {
        let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
        let mut out = Vec::new();
        self.index.visit_entries(&mut |e| {
            let (access, _) =
                cfg.evaluate_access(&e.path, &e.source_id, &e.rel_path, self.read_only);
            let editable = !self.read_only
                && access == AccessLevel::ReadWrite
                && e.format_id != ffi::STURY_FORMAT_UNKNOWN;
            out.push(FileEntry {
                path: e.path.clone(),
                source_id: e.source_id.clone(),
                format: e.format.clone(),
                format_id: e.format_id,
                size: e.size,
                mtime: e.mtime,
                editable,
                access,
                is_binary: e.is_binary,
                is_tabular: e.is_tabular,
                row_count: e.row_count,
                sheets_count: e.sheets_count,
                tables_count: e.tables_count,
                has_formulas: e.has_formulas,
            });
        });
        out.sort_by(|a, b| a.path.cmp(&b.path));
        Ok(out)
    }

    pub fn search(
        &self,
        query: &str,
        limit: usize,
        include_excluded: bool,
    ) -> Vec<SearchResultItem> {
        let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
        let mut access_by_path: HashMap<String, AccessLevel> = HashMap::new();
        let raw = self.index.search_filtered(query, limit, &mut |entry| {
            let (access, _) =
                cfg.evaluate_access(&entry.path, &entry.source_id, &entry.rel_path, self.read_only);
            if !include_excluded && access == AccessLevel::Excluded {
                return false;
            }
            access_by_path.insert(entry.path.clone(), access);
            true
        });
        raw.into_iter()
            .map(|hit| {
                let access = access_by_path
                    .get(&hit.path)
                    .copied()
                    .unwrap_or(AccessLevel::ReadOnly);
                SearchResultItem {
                    kind: hit.kind,
                    path: hit.path,
                    source_id: hit.source_id,
                    format: hit.format,
                    name: hit.name,
                    sheet: hit.sheet,
                    table: hit.table,
                    access,
                }
            })
            .collect()
    }

    pub fn sync_source(&self, source_id: &str) -> Result<SourceInfo, WorkspaceError> {
        let src = {
            let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
            srcs.iter()
                .find(|s| s.id() == source_id)
                .cloned()
                .ok_or_else(|| {
                    WorkspaceError::NotFound(format!("source '{source_id}' not found"))
                })?
        };

        // Perform filesystem walk, bounded reads, and FFI inspections OUTSIDE sync_lock so
        // remove_source and watcher updates do not stall behind slow walks.
        let walked = src.walk_files()?;
        let mut live_paths = HashSet::with_capacity(walked.len());
        let mut to_upsert = Vec::new();
        let mut to_cache: VecDeque<PendingCacheEntry> = VecDeque::new();
        let mut to_cache_bytes: usize = 0;

        for meta in walked {
            if !self.is_same_source_active(&src) {
                return Err(WorkspaceError::NotFound(format!(
                    "source '{source_id}' not found"
                )));
            }
            if is_shadowed_by_secondary_source(&self.sources, source_id, &meta.rel_path) {
                continue;
            }
            let existing_pre = self
                .index
                .get_entry(&meta.virtual_path)
                .filter(|e| e.source_id == source_id);
            if let Some(existing) = existing_pre.as_ref()
                && existing.matches_stamp(&meta.stamp, meta.mtime_ns)
                && existing.inspect.is_some()
            {
                // Unchanged — mark live and skip disk read / re-inspect!
                live_paths.insert(meta.virtual_path);
                continue;
            }
            let mut pre_stamp = existing_pre.map(|e| e.stamp);

            let Ok((canon_rel, bytes, stamp, mtime_ns)) = src.read_object(&meta.rel_path) else {
                continue;
            };
            if is_shadowed_by_secondary_source(&self.sources, source_id, &canon_rel) {
                continue;
            }
            let canon_vpath = Self::make_virtual_path(&meta.source_id, &canon_rel);
            if canon_vpath != meta.virtual_path {
                pre_stamp = self
                    .index
                    .get_entry(&canon_vpath)
                    .filter(|e| e.source_id == source_id)
                    .map(|e| e.stamp);
            }
            live_paths.insert(canon_vpath.clone());
            let etag = compute_etag(&bytes);
            let fmt = detect_format_for_file(&canon_vpath, &bytes);
            let effective_meta = SourceFileMeta {
                source_id: meta.source_id,
                rel_path: canon_rel.clone(),
                virtual_path: canon_vpath.clone(),
                stamp: stamp.clone(),
                mtime_ns,
            };
            self.inspect_runs.fetch_add(1, Ordering::Relaxed);
            let indexed = build_indexed_file(&effective_meta, &bytes, etag.clone(), fmt);
            if bytes.len() <= MAX_SINGLE_CACHED_FILE_BYTES {
                let dedup_key = src.canonical_dedup_key(&canon_rel);
                push_bounded_cache_entry(
                    &mut to_cache,
                    &mut to_cache_bytes,
                    PendingCacheEntry {
                        virtual_path: canon_vpath,
                        dedup_key,
                        etag,
                        fmt,
                        stamp,
                        bytes: Arc::<[u8]>::from(bytes),
                    },
                    MAX_SINGLE_CACHED_FILE_BYTES,
                    MAX_WARM_CACHE_BYTES,
                );
            }
            to_upsert.push((indexed, pre_stamp));
        }

        // Hold sync_lock only for the brief commit + stale-entry prune + flush.
        {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
            // Guard against resurrection / ABA remount if source was removed or replaced before committing.
            if !self.is_same_source_active(&src) {
                return Err(WorkspaceError::NotFound(format!(
                    "source '{source_id}' not found"
                )));
            }

            let mut superseded = HashSet::new();
            for (indexed, pre_stamp) in to_upsert {
                if let Some(existing) = self.index.get_entry(&indexed.path)
                    && existing.stamp != indexed.stamp
                    && (existing.mtime_ns > indexed.mtime_ns
                        || (existing.mtime_ns == indexed.mtime_ns
                            && pre_stamp.as_ref() != Some(&existing.stamp)))
                {
                    superseded.insert(indexed.path);
                    continue;
                }
                self.index.upsert_entry(indexed);
            }
            for item in to_cache {
                if !superseded.contains(&item.virtual_path) {
                    self.cache.put(
                        item.virtual_path,
                        item.dedup_key,
                        item.etag,
                        item.fmt,
                        item.stamp,
                        item.bytes,
                    );
                }
            }

            // Remove deleted files belonging to this source (verifying absence on disk so
            // concurrently saved files created during the unlocked walk are never purged).
            let mut stale_candidates = Vec::new();
            self.index.visit_entries(&mut |entry| {
                if entry.source_id == source_id && !live_paths.contains(&entry.path) {
                    stale_candidates.push((entry.path.clone(), entry.rel_path.clone()));
                }
            });
            for (p, rel_p) in stale_candidates {
                if src.stat_object(&rel_p).is_err()
                    && self.index.remove_entry_for_source(source_id, &p)
                {
                    self.cache.invalidate(&p);
                }
            }

            let _ = self.index.flush();
            let synced_at = now_millis();
            {
                let mut times = self
                    .source_sync_times
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                times.insert(source_id.to_string(), synced_at);
            }
        }

        let _ = self.events_tx.send(HubEvent::Fs(FsEvent {
            kind: "sync".to_string(),
            paths: vec![source_id.to_string()],
        }));

        self.get_source_info(source_id)
            .ok_or_else(|| WorkspaceError::NotFound(format!("source '{source_id}' not found")))
    }

    pub fn sync_all_sources(&self) -> Result<Vec<SourceInfo>, WorkspaceError> {
        let ids: Vec<String> = {
            let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
            let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
            srcs.iter()
                .filter(|s| {
                    !cfg.sources
                        .iter()
                        .find(|c| c.id == s.id())
                        .is_some_and(|c| c.paused)
                })
                .map(|s| s.id().to_string())
                .collect()
        };

        for id in ids {
            let _ = self.sync_source(&id)?;
        }
        Ok(self.list_sources_info())
    }

    // ---- Source Management

    fn build_source_info(
        &self,
        sc: &SourceConfig,
        mounted: Option<&Arc<dyn Source>>,
        auto_sync: bool,
        file_count: usize,
        fmt_map: Option<HashMap<String, usize>>,
        last_synced_at: Option<u64>,
    ) -> SourceInfo {
        let mut fmts: Vec<(String, usize)> = fmt_map
            .map(|m| m.into_iter().collect())
            .unwrap_or_default();
        fmts.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        let top_formats: Vec<String> = fmts.into_iter().take(5).map(|(k, _)| k).collect();

        SourceInfo {
            id: sc.id.clone(),
            name: mounted
                .map(|m| m.name().to_string())
                .unwrap_or_else(|| sc.name.clone()),
            kind: mounted.map(|m| m.kind()).unwrap_or(sc.kind),
            path: mounted
                .map(|m| m.display_path())
                .unwrap_or_else(|| sc.path.clone()),
            paused: sc.paused,
            status: if sc.paused { "paused" } else { "active" }.to_string(),
            schema: sc.schema.clone(),
            is_primary: sc.id == "primary",
            file_count,
            formats: top_formats,
            last_synced_at,
            watching: self.watcher_active
                && auto_sync
                && !sc.paused
                && mounted.is_some_and(|m| m.caps().watchable),
        }
    }

    pub fn get_source_info(&self, id: &str) -> Option<SourceInfo> {
        let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
        let sc = cfg.sources.iter().find(|s| s.id == id)?.clone();
        let auto_sync = cfg.auto_sync;
        drop(cfg);

        let mounted = {
            let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
            srcs.iter().find(|s| s.id() == id).cloned()
        };
        let last_synced_at = {
            let times = self
                .source_sync_times
                .read()
                .unwrap_or_else(|e| e.into_inner());
            times.get(id).copied()
        };

        let mut count = 0usize;
        let mut fmt_counts: HashMap<String, usize> = HashMap::new();
        self.index.visit_entries(&mut |e| {
            if e.source_id == id {
                count += 1;
                let base = e
                    .format
                    .split(':')
                    .next()
                    .unwrap_or(&e.format)
                    .to_ascii_uppercase();
                *fmt_counts.entry(base).or_insert(0) += 1;
            }
        });

        Some(self.build_source_info(
            &sc,
            mounted.as_ref(),
            auto_sync,
            count,
            Some(fmt_counts),
            last_synced_at,
        ))
    }

    fn list_sources_info_filtered(&self, exclude_excluded: bool) -> Vec<SourceInfo> {
        let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
        let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
        let times = self
            .source_sync_times
            .read()
            .unwrap_or_else(|e| e.into_inner());

        let mut counts: HashMap<String, usize> = HashMap::new();
        let mut fmt_counts: HashMap<String, HashMap<String, usize>> = HashMap::new();
        self.index.visit_entries(&mut |e| {
            if exclude_excluded {
                let (access, _) =
                    cfg.evaluate_access(&e.path, &e.source_id, &e.rel_path, self.read_only);
                if access == AccessLevel::Excluded {
                    return;
                }
            }
            *counts.entry(e.source_id.clone()).or_insert(0) += 1;
            let base = e
                .format
                .split(':')
                .next()
                .unwrap_or(&e.format)
                .to_ascii_uppercase();
            *fmt_counts
                .entry(e.source_id.clone())
                .or_default()
                .entry(base)
                .or_insert(0) += 1;
        });

        cfg.sources
            .iter()
            .map(|sc| {
                let mounted = srcs.iter().find(|s| s.id() == sc.id);
                self.build_source_info(
                    sc,
                    mounted,
                    cfg.auto_sync,
                    counts.get(&sc.id).copied().unwrap_or(0),
                    fmt_counts.remove(&sc.id),
                    times.get(&sc.id).copied(),
                )
            })
            .collect()
    }

    pub fn list_sources_info(&self) -> Vec<SourceInfo> {
        self.list_sources_info_filtered(false)
    }

    pub fn list_sources_info_for_mcp(&self) -> Vec<SourceInfo> {
        self.list_sources_info_filtered(true)
    }

    fn canonical_state_dir(&self) -> PathBuf {
        if let Ok(c) = fs::canonicalize(&self.state_dir) {
            return c;
        }
        if let Some(parent) = self.state_dir.parent()
            && let Some(name) = self.state_dir.file_name()
            && let Ok(cp) = fs::canonicalize(parent)
        {
            return cp.join(name);
        }
        self.state_dir.clone()
    }

    pub fn add_local_source(
        &self,
        raw_path: &str,
        name: Option<String>,
        requested_id: Option<String>,
        schema: Option<String>,
    ) -> Result<SourceInfo, WorkspaceError> {
        if self.read_only {
            return Err(WorkspaceError::ReadOnly);
        }
        let trimmed_path = raw_path.trim();
        if trimmed_path.is_empty() {
            return Err(WorkspaceError::InvalidSource(
                "directory path cannot be empty".to_string(),
            ));
        }

        let expanded = expand_tilde(trimmed_path);
        let canon = fs::canonicalize(&expanded).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                WorkspaceError::InvalidSource(format!("directory not found: {trimmed_path}"))
            } else {
                WorkspaceError::InvalidSource(format!(
                    "cannot access directory '{trimmed_path}': {e}"
                ))
            }
        })?;
        if !canon.is_dir() {
            return Err(WorkspaceError::InvalidSource(format!(
                "path is not a directory: {trimmed_path}"
            )));
        }
        if is_disallowed_mount_dir_name(&canon) {
            return Err(WorkspaceError::InvalidSource(format!(
                "refusing to mount hidden or ignored directory: {}",
                canon.display()
            )));
        }

        let canon_state = self.canonical_state_dir();
        if canon.starts_with(&canon_state) || canon_state.starts_with(&canon) {
            return Err(WorkspaceError::InvalidSource(
                "cannot mount a directory overlapping the workspace state directory".to_string(),
            ));
        }

        let dir_basename = canon
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "folder".to_string());
        let display_name = name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| dir_basename.clone());

        let id = {
            let _cfg_guard = self
                .config_write_lock
                .lock()
                .unwrap_or_else(|e| e.into_inner());

            let id = match requested_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(explicit) => {
                    validate_source_id(explicit)?;
                    explicit.to_string()
                }
                None => {
                    let base_slug = slugify_source_id(&display_name);
                    self.pick_unique_slug(&base_slug)
                }
            };

            let mut next_cfg = self.config.read().unwrap_or_else(|e| e.into_inner()).clone();
            if next_cfg.sources.iter().any(|s| s.id == id) {
                return Err(WorkspaceError::InvalidSource(format!(
                    "source id '{id}' already exists"
                )));
            }
            {
                let srcs = self.sources.read().unwrap_or_else(|e| e.into_inner());
                for s in srcs.iter() {
                    if let Some(existing_root) = s.root_path()
                        && (canon.starts_with(existing_root) || existing_root.starts_with(&canon))
                    {
                        return Err(WorkspaceError::InvalidSource(format!(
                            "directory '{}' overlaps already mounted source '{}'",
                            canon.display(),
                            s.id()
                        )));
                    }
                }
            }
            if self.primary_root.join(&id).exists() {
                return Err(WorkspaceError::InvalidSource(format!(
                    "source id '{id}' collides with an existing entry in the primary workspace"
                )));
            }

            let local_src: Arc<dyn Source> =
                Arc::new(LocalSource::open(id.clone(), display_name.clone(), &canon)?);
            let source_cfg = SourceConfig {
                id: id.clone(),
                name: display_name,
                kind: SourceKind::Local,
                path: canon.display().to_string(),
                paused: false,
                schema: schema
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty()),
                options: Value::Null,
            };

            next_cfg.sources.push(source_cfg);
            next_cfg.save(&self.state_dir).map_err(WorkspaceError::Io)?;

            {
                let mut srcs = self.sources.write().unwrap_or_else(|e| e.into_inner());
                srcs.push(local_src);
            }
            {
                let mut cfg = self.config.write().unwrap_or_else(|e| e.into_inner());
                *cfg = next_cfg;
            }
            self.refresh_watched_roots();
            id
        };

        self.sync_source(&id)
    }

    fn pick_unique_slug(&self, base: &str) -> String {
        let cfg = self.config.read().unwrap_or_else(|e| e.into_inner());
        let is_taken = |cand: &str| {
            cand == "primary"
                || cfg.sources.iter().any(|s| s.id == cand)
                || self.primary_root.join(cand).exists()
        };
        if !is_taken(base) {
            return base.to_string();
        }
        for i in 2..=999 {
            let cand = format!("{base}-{i}");
            if !is_taken(&cand) {
                return cand;
            }
        }
        format!("{base}-{}", now_millis() % 100_000)
    }

    pub fn remove_source(&self, id: &str) -> Result<(), WorkspaceError> {
        if self.read_only {
            return Err(WorkspaceError::ReadOnly);
        }
        if id == "primary" {
            return Err(WorkspaceError::InvalidSource(
                "cannot remove the primary workspace source".to_string(),
            ));
        }

        {
            let _cfg_guard = self
                .config_write_lock
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let mut next_cfg = self.config.read().unwrap_or_else(|e| e.into_inner()).clone();
            let before = next_cfg.sources.len();
            next_cfg.sources.retain(|s| s.id != id);
            if next_cfg.sources.len() == before {
                return Err(WorkspaceError::NotFound(format!("source '{id}' not found")));
            }
            next_cfg.save(&self.state_dir).map_err(WorkspaceError::Io)?;
            {
                let mut cfg = self.config.write().unwrap_or_else(|e| e.into_inner());
                *cfg = next_cfg;
            }
            {
                let mut srcs = self.sources.write().unwrap_or_else(|e| e.into_inner());
                srcs.retain(|s| s.id() != id);
            }
            {
                let mut times = self
                    .source_sync_times
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                times.remove(id);
            }
            self.refresh_watched_roots();
        }

        // Purge index and warm cache under sync_lock so concurrent sync_source / watcher
        // cannot resurrect entries from a removed source.
        {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
            if !self.is_source_active(id) {
                self.index.remove_source_entries(id);
                let _ = self.index.flush();
                self.cache.invalidate_prefix(&format!("{id}/"));
            }
        }

        let _ = self.events_tx.send(HubEvent::Fs(FsEvent {
            kind: "source_removed".to_string(),
            paths: vec![id.to_string()],
        }));
        Ok(())
    }

    pub fn set_source_paused(
        &self,
        id: &str,
        paused: Option<bool>,
    ) -> Result<SourceInfo, WorkspaceError> {
        self.mutate_config(|next_cfg| {
            let Some(src) = next_cfg.sources.iter_mut().find(|s| s.id == id) else {
                return Err(WorkspaceError::NotFound(format!("source '{id}' not found")));
            };
            src.paused = paused.unwrap_or(!src.paused);
            Ok(())
        })?;
        self.refresh_watched_roots();
        self.get_source_info(id)
            .ok_or_else(|| WorkspaceError::NotFound(format!("source '{id}' not found")))
    }

    // ---- Exposure Rules Management

    pub fn list_rules(&self) -> Vec<ExposureRule> {
        self.config
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .rules
            .clone()
    }

    pub fn add_rule(
        &self,
        pattern: String,
        source: Option<String>,
        access: AccessLevel,
        schema: Option<String>,
    ) -> Result<ExposureRule, WorkspaceError> {
        if self.read_only {
            return Err(WorkspaceError::ReadOnly);
        }
        let pat = pattern.trim().to_string();
        validate_glob_pattern(&pat).map_err(WorkspaceError::InvalidSource)?;
        let src_scope = source
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "*")
            .map(ToOwned::to_owned);
        let rule = ExposureRule::new(
            format!(
                "rule-{}-{}",
                now_millis(),
                self.activity_seq.fetch_add(1, Ordering::Relaxed)
            ),
            pat.clone(),
            src_scope,
            access,
            schema
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
        );

        self.mutate_config(|next_cfg| {
            if is_exact_path_pattern(&pat) {
                next_cfg.rules.insert(0, rule.clone());
            } else if !(pat == "**/*" && rule.source_id.is_none())
                && let Some(pos) = next_cfg
                    .rules
                    .iter()
                    .position(|r| r.pattern.trim() == "**/*" && r.effective_source_id().is_none())
            {
                next_cfg.rules.insert(pos, rule.clone());
            } else {
                next_cfg.rules.push(rule.clone());
            }
            Ok(rule)
        })
    }

    pub fn update_rule(
        &self,
        id: &str,
        pattern: Option<String>,
        source: Option<Option<String>>,
        access: Option<AccessLevel>,
        schema: Option<Option<String>>,
    ) -> Result<ExposureRule, WorkspaceError> {
        self.mutate_config(|next_cfg| {
            let Some(rule) = next_cfg.rules.iter_mut().find(|r| r.id == id) else {
                return Err(WorkspaceError::NotFound(format!("rule '{id}' not found")));
            };
            if let Some(p) = pattern {
                let trimmed = p.trim();
                validate_glob_pattern(trimmed).map_err(WorkspaceError::InvalidSource)?;
                rule.pattern = trimmed.to_string();
            }
            if let Some(opt_src) = source {
                rule.source_id = opt_src
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty() && *s != "*")
                    .map(ToOwned::to_owned);
            }
            if let Some(a) = access {
                rule.access = a;
            }
            if let Some(sch) = schema {
                rule.schema = sch.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            }
            rule.normalize_source_fields();
            rule.recompile();
            Ok(rule.clone())
        })
    }

    pub fn delete_rule(&self, id: &str) -> Result<(), WorkspaceError> {
        self.mutate_config(|next_cfg| {
            if !next_cfg.rules.iter().any(|r| r.id == id) {
                return Err(WorkspaceError::NotFound(format!("rule '{id}' not found")));
            }
            if next_cfg.rules.len() <= 1 {
                return Err(WorkspaceError::InvalidSource(
                    "cannot delete the last remaining exposure rule".to_string(),
                ));
            }
            next_cfg.rules.retain(|r| r.id != id);
            Ok(())
        })
    }

    // ---- Saved Queries Management

    pub fn list_saved_queries(&self) -> Vec<SavedQuery> {
        self.config
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .saved_queries
            .clone()
    }

    pub fn create_saved_query(
        &self,
        name: String,
        lang: String,
        expr: String,
        file: Option<String>,
        description: Option<String>,
    ) -> Result<SavedQuery, WorkspaceError> {
        if self.read_only {
            return Err(WorkspaceError::ReadOnly);
        }
        let trimmed_name = name.trim();
        if trimmed_name.is_empty() {
            return Err(WorkspaceError::InvalidSource(
                "query name cannot be empty".to_string(),
            ));
        }
        let norm_lang = lang.trim().to_ascii_lowercase();
        if !is_valid_query_lang(&norm_lang) {
            return Err(WorkspaceError::InvalidSource(format!(
                "invalid query lang '{lang}' (expected jq, sql, jsonpath, xpath, or css)"
            )));
        }
        if expr.trim().is_empty() {
            return Err(WorkspaceError::InvalidSource(
                "query expr cannot be empty".to_string(),
            ));
        }
        let query = SavedQuery {
            id: format!(
                "query-{}-{}",
                now_millis(),
                self.activity_seq.fetch_add(1, Ordering::Relaxed)
            ),
            name: trimmed_name.to_string(),
            lang: norm_lang,
            expr,
            file: file
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
            description: description.unwrap_or_default().trim().to_string(),
            updated_at: now_iso8601(),
        };

        self.mutate_config(|next_cfg| {
            next_cfg.saved_queries.push(query.clone());
            Ok(query)
        })
    }

    pub fn update_saved_query(
        &self,
        id: &str,
        name: Option<String>,
        lang: Option<String>,
        expr: Option<String>,
        file: Option<Option<String>>,
        description: Option<String>,
    ) -> Result<SavedQuery, WorkspaceError> {
        self.mutate_config(|next_cfg| {
            let Some(q) = next_cfg.saved_queries.iter_mut().find(|q| q.id == id) else {
                return Err(WorkspaceError::NotFound(format!(
                    "saved query '{id}' not found"
                )));
            };
            if let Some(n) = name {
                let trimmed = n.trim();
                if trimmed.is_empty() {
                    return Err(WorkspaceError::InvalidSource(
                        "query name cannot be empty".to_string(),
                    ));
                }
                q.name = trimmed.to_string();
            }
            if let Some(l) = lang {
                let norm = l.trim().to_ascii_lowercase();
                if !is_valid_query_lang(&norm) {
                    return Err(WorkspaceError::InvalidSource(format!(
                        "invalid query lang '{l}' (expected jq, sql, jsonpath, xpath, or css)"
                    )));
                }
                q.lang = norm;
            }
            if let Some(e) = expr {
                if e.trim().is_empty() {
                    return Err(WorkspaceError::InvalidSource(
                        "query expr cannot be empty".to_string(),
                    ));
                }
                q.expr = e;
            }
            if let Some(f) = file {
                q.file = f.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            }
            if let Some(d) = description {
                q.description = d.trim().to_string();
            }
            q.updated_at = now_iso8601();
            Ok(q.clone())
        })
    }

    pub fn delete_saved_query(&self, id: &str) -> Result<(), WorkspaceError> {
        self.mutate_config(|next_cfg| {
            let before = next_cfg.saved_queries.len();
            next_cfg.saved_queries.retain(|q| q.id != id);
            if next_cfg.saved_queries.len() == before {
                return Err(WorkspaceError::NotFound(format!(
                    "saved query '{id}' not found"
                )));
            }
            Ok(())
        })
    }

    // ---- MCP Config Management

    pub fn update_mcp_config(
        &self,
        auto_sync: Option<bool>,
        enabled_tools: Option<Vec<String>>,
    ) -> Result<HubConfig, WorkspaceError> {
        let updated = self.mutate_config(|next_cfg| {
            if let Some(as_flag) = auto_sync {
                next_cfg.auto_sync = as_flag;
            }
            if let Some(tools) = enabled_tools {
                let mut valid = Vec::new();
                for t in tools {
                    if !is_known_mcp_tool(&t) {
                        return Err(WorkspaceError::InvalidSource(format!(
                            "unknown MCP tool: {t}"
                        )));
                    }
                    if !valid.contains(&t) {
                        valid.push(t);
                    }
                }
                next_cfg.mcp.enabled_tools = valid;
            }
            Ok(next_cfg.clone())
        })?;
        if let Some(as_flag) = auto_sync {
            self.watcher_shared
                .auto_sync
                .store(as_flag, Ordering::Relaxed);
        }
        Ok(updated)
    }

    // ---- Activity Logging

    pub fn record_activity(
        &self,
        actor: impl Into<String>,
        tool: impl Into<String>,
        target: Option<String>,
        summary: impl Into<String>,
        status: impl Into<String>,
        elapsed_ms: f64,
    ) -> ActivityEntry {
        let ts = now_millis();
        let seq = self.activity_seq.fetch_add(1, Ordering::Relaxed);
        let entry = ActivityEntry {
            id: format!("act-{ts}-{seq}"),
            timestamp: ts,
            actor: actor.into(),
            tool: tool.into(),
            target,
            summary: summary.into(),
            status: status.into(),
            elapsed_ms: (elapsed_ms * 100.0).round() / 100.0,
        };
        self.index.record_activity(entry.clone());
        let _ = self.events_tx.send(HubEvent::Activity(entry.clone()));
        entry
    }

    pub fn list_activity(&self, limit: usize) -> Vec<ActivityEntry> {
        self.index.list_activity(limit)
    }
}

fn is_same_source_in(
    sources: &Arc<RwLock<Vec<Arc<dyn Source>>>>,
    src: &Arc<dyn Source>,
) -> bool {
    sources
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .any(|s| Arc::ptr_eq(s, src))
}

fn is_shadowed_by_secondary_source(
    sources: &Arc<RwLock<Vec<Arc<dyn Source>>>>,
    source_id: &str,
    rel_path: &str,
) -> bool {
    if source_id != "primary" {
        return false;
    }
    let first_seg = rel_path.split('/').next().unwrap_or("");
    if first_seg.is_empty() || first_seg == "primary" {
        return false;
    }
    sources
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .any(|s| s.id() == first_seg)
}

fn create_multi_watcher(
    shared: Arc<WatcherShared>,
    sources: Arc<RwLock<Vec<Arc<dyn Source>>>>,
    work_tx: mpsc::Sender<WatcherTask>,
) -> notify::Result<RecommendedWatcher> {
    notify::recommended_watcher(move |res: notify::Result<Event>| {
        if !shared.auto_sync.load(Ordering::Relaxed) {
            return;
        }
        let Ok(ev) = res else {
            return;
        };
        let roots = shared
            .watched_roots
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let kind = format!("{:?}", ev.kind).to_ascii_lowercase();

        let mut by_source: HashMap<String, Vec<String>> = HashMap::new();
        for p in &ev.paths {
            for (src_id, root) in &roots {
                if let Ok(rel) = p.strip_prefix(root) {
                    let rel_str = rel.to_string_lossy().replace('\\', "/");
                    if rel_str.is_empty() || rel_str.split('/').any(is_disallowed_segment) {
                        continue;
                    }
                    if is_shadowed_by_secondary_source(&sources, src_id, &rel_str) {
                        continue;
                    }
                    let vpath = if src_id == "primary" {
                        rel_str
                    } else {
                        format!("{src_id}/{rel_str}")
                    };
                    let list = by_source.entry(src_id.clone()).or_default();
                    if !list.contains(&vpath) {
                        list.push(vpath);
                    }
                    break;
                }
            }
        }

        for (source_id, virtual_paths) in by_source {
            if !virtual_paths.is_empty() {
                let _ = work_tx.send(WatcherTask {
                    kind: kind.clone(),
                    source_id,
                    virtual_paths,
                });
            }
        }
    })
}

const WATCHER_COALESCE_WINDOW: Duration = Duration::from_millis(60);
const WATCHER_MAX_BATCH_WAIT: Duration = Duration::from_millis(250);
const MAX_WATCHER_DIR_WALK_FILES: usize = 10_000;

fn walk_moved_in_dir(
    root: &Path,
    dir: &Path,
    visited_dirs: &mut HashSet<PathBuf>,
    out: &mut Vec<(PathBuf, String)>,
) {
    if out.len() >= MAX_WATCHER_DIR_WALK_FILES {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        if out.len() >= MAX_WATCHER_DIR_WALK_FILES {
            break;
        }
        let name = entry.file_name();
        if is_disallowed_segment(&name.to_string_lossy()) {
            continue;
        }
        let Ok(canon) = fs::canonicalize(entry.path()) else {
            continue;
        };
        let Ok(canon_rel) = canon.strip_prefix(root) else {
            continue;
        };
        if !path_segments_allowed(canon_rel) {
            continue;
        }
        if canon.is_dir() {
            if visited_dirs.insert(canon.clone()) {
                walk_moved_in_dir(root, &canon, visited_dirs, out);
            }
        } else if canon.is_file() {
            let rel_str = canon_rel.to_string_lossy().replace('\\', "/");
            out.push((canon, rel_str));
        }
    }
}

struct PreparedWatcherFile {
    requested_vpath: Option<String>,
    canon_vpath: String,
    stamp: ObjectStamp,
    pre_stamp: Option<ObjectStamp>,
    indexed: Option<IndexedFile>,
}

struct PreparedSourceBatch {
    src: Arc<dyn Source>,
    source_id: String,
    kind: String,
    deleted_paths: Vec<(String, PathBuf)>,
    remove_exact: Vec<String>,
    remove_prefixes: Vec<String>,
    files: Vec<PreparedWatcherFile>,
}

#[allow(clippy::too_many_arguments)]
fn prepare_watcher_file(
    src: &Arc<dyn Source>,
    source_id: &str,
    requested_vpath: Option<String>,
    canon: &Path,
    canon_rel_str: String,
    index: &Arc<dyn IndexStore>,
    sources: &Arc<RwLock<Vec<Arc<dyn Source>>>>,
    inspect_runs: &Arc<AtomicU64>,
) -> Option<PreparedWatcherFile> {
    if !is_same_source_in(sources, src) {
        return None;
    }
    let canon_vpath = Workspace::make_virtual_path(source_id, &canon_rel_str);
    let Ok(fmeta) = fs::metadata(canon) else {
        return None;
    };
    let (stamp, mtime_ns) = stamp_from_metadata(&fmeta);

    let existing_before = index.get_entry(&canon_vpath);
    if let Some(ref existing) = existing_before
        && existing.source_id == source_id
        && existing.matches_stamp(&stamp, mtime_ns)
        && existing.inspect.is_some()
    {
        return Some(PreparedWatcherFile {
            requested_vpath,
            canon_vpath,
            stamp,
            pre_stamp: Some(existing.stamp.clone()),
            indexed: None,
        });
    }
    let pre_stamp = existing_before
        .filter(|e| e.source_id == source_id)
        .map(|e| e.stamp);

    let Ok((bytes, read_stamp, read_mtime_ns)) = read_bounded_with_stamp(canon) else {
        return None;
    };
    if !is_same_source_in(sources, src) {
        return None;
    }
    let etag = compute_etag(&bytes);
    let fmt = detect_format_for_file(&canon_vpath, &bytes);
    let meta = SourceFileMeta {
        source_id: source_id.to_string(),
        rel_path: canon_rel_str,
        virtual_path: canon_vpath.clone(),
        stamp: read_stamp.clone(),
        mtime_ns: read_mtime_ns,
    };
    inspect_runs.fetch_add(1, Ordering::Relaxed);
    let built = build_indexed_file(&meta, &bytes, etag, fmt);
    Some(PreparedWatcherFile {
        requested_vpath,
        canon_vpath,
        stamp: read_stamp,
        pre_stamp,
        indexed: Some(built),
    })
}

#[allow(clippy::too_many_arguments)]
fn process_watcher_batch(
    pending: HashMap<String, (String, HashSet<String>)>,
    index: &Arc<dyn IndexStore>,
    cache: &Arc<WarmFileCache>,
    sources: &Arc<RwLock<Vec<Arc<dyn Source>>>>,
    inspect_runs: &Arc<AtomicU64>,
    sync_lock: &Arc<Mutex<()>>,
    shared: &Arc<WatcherShared>,
) -> Vec<(String, Vec<String>)> {
    // Phase 1 (OUTSIDE sync_lock): walk directories, read bounded bytes, and run FFI inspections.
    let mut prepared_batches: Vec<PreparedSourceBatch> = Vec::new();

    for (source_id, (kind, vpaths)) in pending {
        let Some(src) = sources
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .find(|s| s.id() == source_id)
            .cloned()
        else {
            continue;
        };
        let Some(root) = src.root_path().map(Path::to_path_buf) else {
            continue;
        };
        let is_watched = shared
            .watched_roots
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .any(|(id, p)| id == &source_id && p == &root);
        if !is_watched {
            continue;
        }

        let mut deleted_paths = Vec::new();
        let mut remove_exact = Vec::new();
        let mut remove_prefixes = Vec::new();
        let mut files = Vec::new();
        let mut aborted = false;

        for vpath in vpaths {
            if !is_same_source_in(sources, &src) {
                aborted = true;
                break;
            }
            let rel = if source_id == "primary" {
                vpath.as_str()
            } else {
                let Some(stripped) = vpath.strip_prefix(&format!("{source_id}/")) else {
                    continue;
                };
                stripped
            };
            if is_shadowed_by_secondary_source(sources, &source_id, rel) {
                continue;
            }

            let abs_candidate = root.join(rel);
            if !abs_candidate.exists() {
                deleted_paths.push((vpath, abs_candidate));
                continue;
            }
            let Ok(canon) = fs::canonicalize(&abs_candidate) else {
                deleted_paths.push((vpath, abs_candidate));
                continue;
            };
            let Ok(canon_rel) = canon.strip_prefix(&root) else {
                continue;
            };
            if !path_segments_allowed(canon_rel) {
                continue;
            }
            let canon_rel_str = canon_rel.to_string_lossy().replace('\\', "/");
            if is_shadowed_by_secondary_source(sources, &source_id, &canon_rel_str) {
                continue;
            }
            let canon_vpath = Workspace::make_virtual_path(&source_id, &canon_rel_str);

            if canon.is_dir() {
                // File -> directory replacement: remove any stale exact file entry for this source.
                remove_exact.push(vpath.clone());
                if canon_vpath != vpath {
                    remove_exact.push(canon_vpath);
                }

                // Moved-in or newly created directory: walk bounded files inside it outside sync_lock.
                let mut visited_dirs = HashSet::new();
                visited_dirs.insert(canon.clone());
                let mut discovered = Vec::new();
                walk_moved_in_dir(&root, &canon, &mut visited_dirs, &mut discovered);
                for (file_canon, file_rel_str) in discovered {
                    if !is_same_source_in(sources, &src) {
                        aborted = true;
                        break;
                    }
                    if is_shadowed_by_secondary_source(sources, &source_id, &file_rel_str) {
                        continue;
                    }
                    if let Some(prepared) = prepare_watcher_file(
                        &src,
                        &source_id,
                        None,
                        &file_canon,
                        file_rel_str,
                        index,
                        sources,
                        inspect_runs,
                    ) {
                        files.push(prepared);
                    }
                }
                if aborted {
                    break;
                }
                continue;
            }
            if !canon.is_file() {
                continue;
            }

            // Directory -> file replacement: prune any stale child entries under `vpath/` for this source.
            remove_prefixes.push(format!("{vpath}/"));
            if canon_vpath != vpath {
                remove_prefixes.push(format!("{canon_vpath}/"));
            }

            if let Some(prepared) = prepare_watcher_file(
                &src,
                &source_id,
                Some(vpath),
                &canon,
                canon_rel_str,
                index,
                sources,
                inspect_runs,
            ) {
                files.push(prepared);
            }
        }

        if !aborted
            && (!deleted_paths.is_empty()
                || !remove_exact.is_empty()
                || !remove_prefixes.is_empty()
                || !files.is_empty())
        {
            prepared_batches.push(PreparedSourceBatch {
                src,
                source_id,
                kind,
                deleted_paths,
                remove_exact,
                remove_prefixes,
                files,
            });
        }
    }

    // Phase 2 (INSIDE sync_lock): brief commit / prune / flush ONLY, checking Arc::ptr_eq.
    let mut any_index_changed = false;
    let mut events_to_emit: Vec<(String, Vec<String>)> = Vec::new();

    if !prepared_batches.is_empty() {
        let _sync_guard = sync_lock.lock().unwrap_or_else(|e| e.into_inner());
        for batch in prepared_batches {
            if !is_same_source_in(sources, &batch.src) {
                continue;
            }
            let source_id = batch.source_id.as_str();
            let mut changed_paths: HashSet<String> = HashSet::new();

            for (vpath, abs_candidate) in batch.deleted_paths {
                if abs_candidate.exists() {
                    continue;
                }
                let mut removed_any = false;
                if index.remove_entry_for_source(source_id, &vpath) {
                    cache.invalidate(&vpath);
                    any_index_changed = true;
                    removed_any = true;
                }
                let prefix = format!("{vpath}/");
                let removed_keys = index.remove_prefix_entries_for_source(source_id, &prefix);
                if !removed_keys.is_empty() {
                    for k in &removed_keys {
                        cache.invalidate(k);
                    }
                    any_index_changed = true;
                    removed_any = true;
                }
                if removed_any {
                    changed_paths.insert(vpath);
                }
            }

            for vpath in batch.remove_exact {
                if index.remove_entry_for_source(source_id, &vpath) {
                    cache.invalidate(&vpath);
                    any_index_changed = true;
                    changed_paths.insert(vpath);
                }
            }

            for prefix in batch.remove_prefixes {
                let removed_keys = index.remove_prefix_entries_for_source(source_id, &prefix);
                if !removed_keys.is_empty() {
                    for k in removed_keys {
                        cache.invalidate(&k);
                        changed_paths.insert(k);
                    }
                    any_index_changed = true;
                }
            }

            for file in batch.files {
                if let Some(indexed) = file.indexed {
                    if let Some(existing) = index.get_entry(&indexed.path)
                        && existing.stamp != indexed.stamp
                        && (existing.mtime_ns > indexed.mtime_ns
                            || (existing.mtime_ns == indexed.mtime_ns
                                && file.pre_stamp.as_ref() != Some(&existing.stamp)))
                    {
                        continue;
                    }
                    if let Some(ref req_vp) = file.requested_vpath
                        && req_vp != &file.canon_vpath
                    {
                        cache.invalidate_if_stale(req_vp, &file.stamp);
                    }
                    cache.invalidate_if_stale(&file.canon_vpath, &file.stamp);
                    index.upsert_entry(indexed);
                    any_index_changed = true;
                    changed_paths.insert(file.canon_vpath);
                } else {
                    if let Some(ref req_vp) = file.requested_vpath {
                        cache.invalidate_if_stale(req_vp, &file.stamp);
                    }
                    cache.invalidate_if_stale(&file.canon_vpath, &file.stamp);
                }
            }

            if !changed_paths.is_empty() {
                let mut paths: Vec<String> = changed_paths.into_iter().collect();
                paths.sort();
                events_to_emit.push((batch.kind, paths));
            }
        }

        // Flush index at most ONCE per coalesced batch.
        if any_index_changed {
            let _ = index.flush();
        }
    }

    events_to_emit
}

#[allow(clippy::too_many_arguments)]
fn spawn_watcher_worker(
    rx: mpsc::Receiver<WatcherTask>,
    index: Arc<dyn IndexStore>,
    cache: Arc<WarmFileCache>,
    sources: Arc<RwLock<Vec<Arc<dyn Source>>>>,
    events_tx: broadcast::Sender<HubEvent>,
    inspect_runs: Arc<AtomicU64>,
    sync_lock: Arc<Mutex<()>>,
    shared: Arc<WatcherShared>,
) {
    let _ = std::thread::Builder::new()
        .name("stury-hub-watcher".into())
        .spawn(move || {
            while let Ok(first) = rx.recv() {
                // Coalesce bursty filesystem events over a short window into deduplicated per-source sets.
                let mut pending: HashMap<String, (String, HashSet<String>)> = HashMap::new();
                {
                    let entry = pending
                        .entry(first.source_id)
                        .or_insert_with(|| (first.kind, HashSet::new()));
                    entry.1.extend(first.virtual_paths);
                }

                let batch_start = Instant::now();
                let mut disconnected = false;
                while batch_start.elapsed() < WATCHER_MAX_BATCH_WAIT {
                    match rx.recv_timeout(WATCHER_COALESCE_WINDOW) {
                        Ok(next) => {
                            let entry = pending
                                .entry(next.source_id)
                                .or_insert_with(|| (next.kind.clone(), HashSet::new()));
                            entry.0 = next.kind;
                            entry.1.extend(next.virtual_paths);
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => break,
                        Err(mpsc::RecvTimeoutError::Disconnected) => {
                            disconnected = true;
                            break;
                        }
                    }
                }

                if !shared.auto_sync.load(Ordering::Relaxed) {
                    if disconnected {
                        break;
                    }
                    continue;
                }

                let events_to_emit = process_watcher_batch(
                    pending,
                    &index,
                    &cache,
                    &sources,
                    &inspect_runs,
                    &sync_lock,
                    &shared,
                );

                // Only broadcast HubEvent::Fs when at least one path actually changed or was removed.
                for (kind, paths) in events_to_emit {
                    let _ = events_tx.send(HubEvent::Fs(FsEvent { kind, paths }));
                }

                if disconnected {
                    break;
                }
            }
        });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_pending(name: &str, size: usize) -> PendingCacheEntry {
        PendingCacheEntry {
            virtual_path: name.to_string(),
            dedup_key: PathBuf::from(name),
            etag: "e".to_string(),
            fmt: ffi::STURY_FORMAT_JSON,
            stamp: ObjectStamp::default(),
            bytes: Arc::from(vec![b'x'; size]),
        }
    }

    #[test]
    fn sync_cache_buffer_caps_single_and_total_bytes() {
        let mut q = VecDeque::new();
        let mut total = 0usize;

        // Oversized single file (> 40 bytes) is skipped
        push_bounded_cache_entry(&mut q, &mut total, mk_pending("huge.json", 41), 40, 100);
        assert!(q.is_empty());
        assert_eq!(total, 0);

        // Fill up to 100 bytes: 40 + 40 + 30 -> evicts oldest (40) leaving 40 + 30 = 70
        push_bounded_cache_entry(&mut q, &mut total, mk_pending("a.json", 40), 40, 100);
        push_bounded_cache_entry(&mut q, &mut total, mk_pending("b.json", 40), 40, 100);
        push_bounded_cache_entry(&mut q, &mut total, mk_pending("c.json", 30), 40, 100);
        assert_eq!(total, 70);
        let names: Vec<&str> = q.iter().map(|e| e.virtual_path.as_str()).collect();
        assert_eq!(names, vec!["b.json", "c.json"]);
    }

    #[test]
    fn watcher_protects_secondary_source_and_handles_file_dir_replacements() {
        let primary_dir = tempfile::TempDir::new().unwrap();
        let sec_parent = tempfile::TempDir::new().unwrap();
        let sec_dir = sec_parent.path().join("finance_src");
        fs::create_dir_all(&sec_dir).unwrap();
        fs::write(primary_dir.path().join("swap"), "{\"kind\":\"file\"}\n").unwrap();
        fs::create_dir_all(primary_dir.path().join("dirswap")).unwrap();
        fs::write(
            primary_dir.path().join("dirswap/child.json"),
            "{\"child\":1}\n",
        )
        .unwrap();
        fs::write(sec_dir.join("report.json"), "{\"sec\":true}\n").unwrap();

        let ws = Workspace::open(primary_dir.path(), false).unwrap();
        ws.add_local_source(
            &sec_dir.display().to_string(),
            Some("Finance".into()),
            Some("finance".into()),
            None,
        )
        .unwrap();

        // Warm the secondary source cache entry
        let (_, _, _) = ws.read_file_with_meta("finance/report.json").unwrap();
        assert!(ws.index.get_entry("finance/report.json").is_some());

        // 1. Direct source-scoped removal from "primary" must NOT delete "finance" entries
        assert!(!ws.index.remove_entry_for_source("primary", "finance/report.json"));
        assert!(
            ws.index
                .remove_prefix_entries_for_source("primary", "finance/")
                .is_empty()
        );
        assert!(ws.index.get_entry("finance/report.json").is_some());

        // 2. Creating and deleting primary/finance (and primary/finance/report.json) must be
        //    ignored by watcher batch processing and sync_source("primary")
        let colliding = primary_dir.path().join("finance");
        fs::create_dir_all(&colliding).unwrap();
        fs::write(colliding.join("report.json"), "{\"fake\":true}\n").unwrap();

        let mut pending: HashMap<String, (String, HashSet<String>)> = HashMap::new();
        pending.insert(
            "primary".to_string(),
            (
                "create".to_string(),
                ["finance", "finance/report.json"]
                    .into_iter()
                    .map(String::from)
                    .collect(),
            ),
        );
        let events = process_watcher_batch(
            pending,
            &ws.index,
            &ws.cache,
            &ws.sources,
            &ws.inspect_runs,
            &ws.sync_lock,
            &ws.watcher_shared,
        );
        assert!(events.is_empty(), "shadowed primary create must be ignored");

        // Now delete primary/finance and simulate watcher remove event
        fs::remove_dir_all(&colliding).unwrap();
        let mut pending_del: HashMap<String, (String, HashSet<String>)> = HashMap::new();
        pending_del.insert(
            "primary".to_string(),
            (
                "remove".to_string(),
                ["finance", "finance/report.json"]
                    .into_iter()
                    .map(String::from)
                    .collect(),
            ),
        );
        let events_del = process_watcher_batch(
            pending_del,
            &ws.index,
            &ws.cache,
            &ws.sources,
            &ws.inspect_runs,
            &ws.sync_lock,
            &ws.watcher_shared,
        );
        assert!(events_del.is_empty(), "shadowed primary delete must be ignored");
        let sec_entry = ws.index.get_entry("finance/report.json").unwrap();
        assert_eq!(sec_entry.source_id, "finance");
        assert!(
            ws.cache
                .get_if_fresh("finance/report.json", &sec_entry.stamp)
                .is_some(),
            "secondary warm cache entry must not be invalidated by primary/finance deletion"
        );

        // 3. File -> directory replacement removes exact stale file entry and indexes nested file
        assert!(ws.index.get_entry("swap").is_some());
        fs::remove_file(primary_dir.path().join("swap")).unwrap();
        fs::create_dir_all(primary_dir.path().join("swap")).unwrap();
        fs::write(
            primary_dir.path().join("swap/inside.json"),
            "{\"nested\":true}\n",
        )
        .unwrap();
        let mut pending_f2d: HashMap<String, (String, HashSet<String>)> = HashMap::new();
        pending_f2d.insert(
            "primary".to_string(),
            ("modify".to_string(), ["swap".to_string()].into_iter().collect()),
        );
        let _ = process_watcher_batch(
            pending_f2d,
            &ws.index,
            &ws.cache,
            &ws.sources,
            &ws.inspect_runs,
            &ws.sync_lock,
            &ws.watcher_shared,
        );
        assert!(
            ws.index.get_entry("swap").is_none(),
            "file replaced by directory must remove exact vpath"
        );
        assert!(
            ws.index.get_entry("swap/inside.json").is_some(),
            "nested file inside replacement directory must be indexed"
        );

        // 4. Directory -> file replacement removes source-scoped prefix entries and indexes file
        assert!(ws.index.get_entry("dirswap/child.json").is_some());
        fs::remove_dir_all(primary_dir.path().join("dirswap")).unwrap();
        fs::write(
            primary_dir.path().join("dirswap"),
            "{\"now_file\":true}\n",
        )
        .unwrap();
        let mut pending_d2f: HashMap<String, (String, HashSet<String>)> = HashMap::new();
        pending_d2f.insert(
            "primary".to_string(),
            (
                "modify".to_string(),
                ["dirswap".to_string()].into_iter().collect(),
            ),
        );
        let _ = process_watcher_batch(
            pending_d2f,
            &ws.index,
            &ws.cache,
            &ws.sources,
            &ws.inspect_runs,
            &ws.sync_lock,
            &ws.watcher_shared,
        );
        assert!(
            ws.index.get_entry("dirswap/child.json").is_none(),
            "directory replaced by file must prune child prefix entries"
        );
        assert!(
            ws.index.get_entry("dirswap").is_some(),
            "replacement file must be indexed"
        );

        // 5. ABA check: removing & re-adding a source with the same ID produces a distinct Arc
        let old_src = ws
            .sources
            .read()
            .unwrap()
            .iter()
            .find(|s| s.id() == "finance")
            .cloned()
            .unwrap();
        assert!(ws.is_same_source_active(&old_src));
        ws.remove_source("finance").unwrap();
        ws.add_local_source(
            &sec_dir.display().to_string(),
            Some("Finance".into()),
            Some("finance".into()),
            None,
        )
        .unwrap();
        assert!(
            !ws.is_same_source_active(&old_src),
            "old Arc<dyn Source> must not match newly remounted source with same ID"
        );
    }

    #[test]
    fn sync_source_updates_same_mtime_tick_edits() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("data.json");
        fs::write(&path, "{\"v\":1}\n").unwrap();
        let orig_mtime = fs::metadata(&path).unwrap().modified().unwrap();

        let ws = Workspace::open(dir.path(), false).unwrap();
        let entry1 = ws.index.get_entry("data.json").unwrap();
        assert_eq!(entry1.size, 8);

        // Overwrite with different size while preserving exact same mtime tick.
        fs::write(&path, "{\"v\":123456}\n").unwrap();
        fs::OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .set_modified(orig_mtime)
            .unwrap();

        ws.sync_source("primary").unwrap();
        let entry2 = ws.index.get_entry("data.json").unwrap();
        assert_eq!(entry2.size, 13, "same-mtime edit must update index");
        assert_ne!(entry1.etag, entry2.etag, "same-mtime edit must update etag");
    }
}
