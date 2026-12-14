use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::config::{atomic_write_file, ensure_state_dir};
use crate::ffi;
use crate::sources::{ObjectStamp, SourceFileMeta};

pub const INDEX_FILE_NAME: &str = "index.json";
pub const ACTIVITY_FILE_NAME: &str = "activity.jsonl";
pub const MAX_ACTIVITY_ENTRIES: usize = 200;
const ACTIVITY_COMPACT_THRESHOLD: usize = MAX_ACTIVITY_ENTRIES * 2;
pub const MAX_WARM_CACHE_BYTES: usize = 64 * 1024 * 1024; // 64 MiB
pub const MAX_SINGLE_CACHED_FILE_BYTES: usize = 16 * 1024 * 1024; // 16 MiB

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IndexedFile {
    pub path: String,
    pub source_id: String,
    pub rel_path: String,
    pub format: String,
    pub format_id: u32,
    pub size: u64,
    pub mtime: u64,
    pub mtime_ns: u128,
    #[serde(default)]
    pub stamp: ObjectStamp,
    pub etag: String,
    pub is_binary: bool,
    pub is_tabular: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inspect: Option<Value>,
    #[serde(default)]
    pub sheets: Vec<String>,
    #[serde(default)]
    pub tables: Vec<String>,
    #[serde(default)]
    pub columns: Vec<String>,
    #[serde(default)]
    pub keys: Vec<String>,
    #[serde(default)]
    pub has_formulas: bool,
    #[serde(default)]
    pub has_macros: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub row_count: Option<u64>,
    #[serde(default)]
    pub sheets_count: usize,
    #[serde(default)]
    pub tables_count: usize,
}

impl IndexedFile {
    pub fn matches_stamp(&self, stamp: &ObjectStamp, mtime_ns: u128) -> bool {
        if !self.stamp.version.is_empty() {
            self.stamp == *stamp
        } else {
            self.size == stamp.size && self.mtime_ns == mtime_ns
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SearchMatch {
    pub kind: String,
    pub path: String,
    pub source_id: String,
    pub format: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sheet: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub table: Option<String>,
    pub score: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActivityEntry {
    pub id: String,
    pub timestamp: u64,
    pub actor: String,
    pub tool: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    pub summary: String,
    pub status: String,
    pub elapsed_ms: f64,
}

pub fn now_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Pluggable index storage interface so embedded JSON/JSONL or future Postgres backends
/// work identically behind all HTTP API and MCP handlers.
pub trait IndexStore: Send + Sync {
    fn upsert_entry(&self, entry: IndexedFile);
    fn remove_entry_for_source(&self, source_id: &str, path: &str) -> bool;
    fn remove_prefix_entries_for_source(&self, source_id: &str, prefix: &str) -> Vec<String>;
    fn remove_source_entries(&self, source_id: &str) -> usize;
    fn list_entries(&self) -> Vec<IndexedFile>;
    fn visit_entries(&self, f: &mut dyn FnMut(&IndexedFile));
    fn get_entry(&self, path: &str) -> Option<IndexedFile>;
    fn search(&self, query: &str, limit: usize) -> Vec<SearchMatch>;
    fn search_filtered(
        &self,
        query: &str,
        limit: usize,
        allow: &mut dyn FnMut(&IndexedFile) -> bool,
    ) -> Vec<SearchMatch>;
    fn record_activity(&self, entry: ActivityEntry);
    fn list_activity(&self, limit: usize) -> Vec<ActivityEntry>;
    fn flush(&self) -> std::io::Result<()>;
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct PersistedIndexFile {
    version: u32,
    entries: BTreeMap<String, IndexedFile>,
}

struct LocalIndexState {
    entries: BTreeMap<String, IndexedFile>,
    activity: VecDeque<ActivityEntry>,
}

pub struct LocalIndexStore {
    state_dir: PathBuf,
    persist: bool,
    state: RwLock<LocalIndexState>,
    flush_lock: Mutex<()>,
    activity_disk_lines: Mutex<usize>,
}

impl LocalIndexStore {
    pub fn open_with_persistence(state_dir: &Path, persist: bool) -> std::io::Result<Self> {
        if persist {
            ensure_state_dir(state_dir)?;
        }

        let mut entries = BTreeMap::new();
        let index_path = state_dir.join(INDEX_FILE_NAME);
        if index_path.exists()
            && let Ok(bytes) = fs::read(&index_path)
            && let Ok(persisted) = serde_json::from_slice::<PersistedIndexFile>(&bytes)
            && persisted.version == 1
        {
            entries = persisted.entries;
        }

        let mut activity = VecDeque::new();
        let mut disk_lines = 0usize;
        let activity_path = state_dir.join(ACTIVITY_FILE_NAME);
        if activity_path.exists()
            && let Ok(text) = fs::read_to_string(&activity_path)
        {
            for line in text.lines() {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                disk_lines += 1;
                if let Ok(item) = serde_json::from_str::<ActivityEntry>(trimmed) {
                    activity.push_back(item);
                }
            }
            while activity.len() > MAX_ACTIVITY_ENTRIES {
                activity.pop_front();
            }
        }

        Ok(Self {
            state_dir: state_dir.to_path_buf(),
            persist,
            state: RwLock::new(LocalIndexState { entries, activity }),
            flush_lock: Mutex::new(()),
            activity_disk_lines: Mutex::new(disk_lines),
        })
    }

    fn compact_activity_file(&self, snapshot: &[ActivityEntry]) -> std::io::Result<()> {
        let mut buf = String::new();
        for item in snapshot {
            if let Ok(line) = serde_json::to_string(item) {
                buf.push_str(&line);
                buf.push('\n');
            }
        }
        atomic_write_file(&self.state_dir.join(ACTIVITY_FILE_NAME), buf.as_bytes())
    }
}

impl IndexStore for LocalIndexStore {
    fn upsert_entry(&self, entry: IndexedFile) {
        let mut st = self.state.write().unwrap_or_else(|e| e.into_inner());
        st.entries.insert(entry.path.clone(), entry);
    }

    fn remove_entry_for_source(&self, source_id: &str, path: &str) -> bool {
        let mut st = self.state.write().unwrap_or_else(|e| e.into_inner());
        if st
            .entries
            .get(path)
            .is_some_and(|v| v.source_id == source_id)
        {
            st.entries.remove(path);
            true
        } else {
            false
        }
    }

    fn remove_prefix_entries_for_source(&self, source_id: &str, prefix: &str) -> Vec<String> {
        let mut st = self.state.write().unwrap_or_else(|e| e.into_inner());
        let to_remove: Vec<String> = st
            .entries
            .iter()
            .filter(|(k, v)| v.source_id == source_id && k.starts_with(prefix))
            .map(|(k, _)| k.clone())
            .collect();
        for k in &to_remove {
            st.entries.remove(k);
        }
        to_remove
    }

    fn remove_source_entries(&self, source_id: &str) -> usize {
        let mut st = self.state.write().unwrap_or_else(|e| e.into_inner());
        let before = st.entries.len();
        st.entries.retain(|_, v| v.source_id != source_id);
        before.saturating_sub(st.entries.len())
    }

    fn list_entries(&self) -> Vec<IndexedFile> {
        let st = self.state.read().unwrap_or_else(|e| e.into_inner());
        st.entries.values().cloned().collect()
    }

    fn visit_entries(&self, f: &mut dyn FnMut(&IndexedFile)) {
        let st = self.state.read().unwrap_or_else(|e| e.into_inner());
        for entry in st.entries.values() {
            f(entry);
        }
    }

    fn get_entry(&self, path: &str) -> Option<IndexedFile> {
        let st = self.state.read().unwrap_or_else(|e| e.into_inner());
        st.entries.get(path).cloned()
    }

    fn search(&self, query: &str, limit: usize) -> Vec<SearchMatch> {
        self.search_filtered(query, limit, &mut |_| true)
    }

    fn search_filtered(
        &self,
        query: &str,
        limit: usize,
        allow: &mut dyn FnMut(&IndexedFile) -> bool,
    ) -> Vec<SearchMatch> {
        let q = query.trim().to_ascii_lowercase();
        if q.is_empty() || limit == 0 {
            return Vec::new();
        }
        let st = self.state.read().unwrap_or_else(|e| e.into_inner());
        let mut hits = Vec::new();

        for entry in st.entries.values() {
            if !allow(entry) {
                continue;
            }
            // 1. File path match
            if let Some(score) = match_score(&entry.path, &q, 100) {
                hits.push(SearchMatch {
                    kind: "file".to_string(),
                    path: entry.path.clone(),
                    source_id: entry.source_id.clone(),
                    format: entry.format.clone(),
                    name: entry.path.clone(),
                    sheet: None,
                    table: None,
                    score,
                });
            }

            // 2. Sheets
            for sheet in &entry.sheets {
                if let Some(score) = match_score(sheet, &q, 90) {
                    hits.push(SearchMatch {
                        kind: "sheet".to_string(),
                        path: entry.path.clone(),
                        source_id: entry.source_id.clone(),
                        format: entry.format.clone(),
                        name: sheet.clone(),
                        sheet: Some(sheet.clone()),
                        table: None,
                        score,
                    });
                }
            }

            // 3. Tables (parent sheet resolved after top-limit selection)
            for table in &entry.tables {
                if let Some(score) = match_score(table, &q, 92) {
                    hits.push(SearchMatch {
                        kind: "table".to_string(),
                        path: entry.path.clone(),
                        source_id: entry.source_id.clone(),
                        format: entry.format.clone(),
                        name: table.clone(),
                        sheet: None,
                        table: Some(table.clone()),
                        score,
                    });
                }
            }

            // 4. Columns (parent sheet resolved after top-limit selection)
            for col in &entry.columns {
                if let Some(score) = match_score(col, &q, 80) {
                    hits.push(SearchMatch {
                        kind: "column".to_string(),
                        path: entry.path.clone(),
                        source_id: entry.source_id.clone(),
                        format: entry.format.clone(),
                        name: col.clone(),
                        sheet: None,
                        table: None,
                        score,
                    });
                }
            }

            // 5. Top-level keys
            for key in &entry.keys {
                if let Some(score) = match_score(key, &q, 78) {
                    hits.push(SearchMatch {
                        kind: "key".to_string(),
                        path: entry.path.clone(),
                        source_id: entry.source_id.clone(),
                        format: entry.format.clone(),
                        name: key.clone(),
                        sheet: None,
                        table: None,
                        score,
                    });
                }
            }
        }

        hits.sort_by(|a, b| {
            b.score
                .cmp(&a.score)
                .then_with(|| a.path.cmp(&b.path))
                .then_with(|| a.name.cmp(&b.name))
        });
        hits.truncate(limit);

        // Defer inspect JSON lookups until after top-limit selection.
        for hit in &mut hits {
            if hit.kind == "table" {
                if let Some(entry) = st.entries.get(&hit.path) {
                    hit.sheet = find_sheet_for_table(entry.inspect.as_ref(), &hit.name);
                }
            } else if hit.kind == "column"
                && let Some(entry) = st.entries.get(&hit.path)
            {
                hit.sheet = find_sheet_for_column(entry.inspect.as_ref(), &hit.name);
            }
        }

        hits
    }

    fn record_activity(&self, entry: ActivityEntry) {
        if !self.persist {
            let mut st = self.state.write().unwrap_or_else(|e| e.into_inner());
            st.activity.push_back(entry);
            while st.activity.len() > MAX_ACTIVITY_ENTRIES {
                st.activity.pop_front();
            }
            return;
        }

        // Acquire disk-serialization lock BEFORE updating/snapshotting in-memory state
        // so on-disk activity.jsonl is strictly ordered and never races.
        let mut disk_lines = self
            .activity_disk_lines
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let compact_snapshot: Option<Vec<ActivityEntry>> = {
            let mut st = self.state.write().unwrap_or_else(|e| e.into_inner());
            st.activity.push_back(entry.clone());
            while st.activity.len() > MAX_ACTIVITY_ENTRIES {
                st.activity.pop_front();
            }
            if *disk_lines >= ACTIVITY_COMPACT_THRESHOLD {
                Some(st.activity.iter().cloned().collect())
            } else {
                None
            }
        };

        if let Some(snapshot) = compact_snapshot {
            if self.compact_activity_file(&snapshot).is_ok() {
                *disk_lines = snapshot.len();
            }
        } else if let Ok(mut line) = serde_json::to_string(&entry) {
            line.push('\n');
            let path = self.state_dir.join(ACTIVITY_FILE_NAME);
            if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&path)
                && f.write_all(line.as_bytes()).is_ok()
            {
                *disk_lines += 1;
            }
        }
    }

    fn list_activity(&self, limit: usize) -> Vec<ActivityEntry> {
        let st = self.state.read().unwrap_or_else(|e| e.into_inner());
        st.activity.iter().rev().take(limit).cloned().collect()
    }

    fn flush(&self) -> std::io::Result<()> {
        if !self.persist {
            return Ok(());
        }
        // Acquire flush_lock BEFORE reading state snapshot so concurrent flushes write in strict order.
        let _guard = self.flush_lock.lock().unwrap_or_else(|e| e.into_inner());
        let entries_snapshot = {
            let st = self.state.read().unwrap_or_else(|e| e.into_inner());
            st.entries.clone()
        };
        let persisted = PersistedIndexFile {
            version: 1,
            entries: entries_snapshot,
        };
        let bytes = serde_json::to_vec(&persisted)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        atomic_write_file(&self.state_dir.join(INDEX_FILE_NAME), &bytes)
    }
}

fn starts_with_ignore_ascii_case(haystack: &str, needle_lower: &str) -> bool {
    let hb = haystack.as_bytes();
    let nb = needle_lower.as_bytes();
    hb.len() >= nb.len() && hb[..nb.len()].eq_ignore_ascii_case(nb)
}

fn contains_ignore_ascii_case(haystack: &str, needle_lower: &str) -> bool {
    let hb = haystack.as_bytes();
    let nb = needle_lower.as_bytes();
    if nb.is_empty() {
        return true;
    }
    if nb.len() > hb.len() {
        return false;
    }
    let first = nb[0];
    hb.windows(nb.len())
        .any(|w| w[0].to_ascii_lowercase() == first && w.eq_ignore_ascii_case(nb))
}

fn match_score(candidate: &str, query_lower: &str, base: u32) -> Option<u32> {
    if candidate.eq_ignore_ascii_case(query_lower) {
        Some(base + 30)
    } else if starts_with_ignore_ascii_case(candidate, query_lower) {
        Some(base + 20)
    } else if contains_ignore_ascii_case(candidate, query_lower) {
        // Prefer basename matches over deep path substring matches
        let basename = candidate.rsplit('/').next().unwrap_or(candidate);
        if starts_with_ignore_ascii_case(basename, query_lower) {
            Some(base + 15)
        } else if contains_ignore_ascii_case(basename, query_lower) {
            Some(base + 8)
        } else {
            Some(base)
        }
    } else {
        None
    }
}

fn find_sheet_for_table(inspect: Option<&Value>, table_name: &str) -> Option<String> {
    let sheets = inspect?.get("sheets")?.as_array()?;
    for sh in sheets {
        let sh_name = sh.get("name").and_then(Value::as_str)?;
        if let Some(tables) = sh.get("tables").and_then(Value::as_array) {
            for t in tables {
                let n = t.get("name").and_then(Value::as_str).unwrap_or("");
                let dn = t.get("display_name").and_then(Value::as_str).unwrap_or("");
                if n == table_name || dn == table_name {
                    return Some(sh_name.to_string());
                }
            }
        }
    }
    None
}

fn find_sheet_for_column(inspect: Option<&Value>, col_name: &str) -> Option<String> {
    let sheets = inspect?.get("sheets")?.as_array()?;
    for sh in sheets {
        let sh_name = sh.get("name").and_then(Value::as_str)?;
        if let Some(headers) = sh.get("headers").and_then(Value::as_array)
            && headers.iter().any(|h| h.as_str() == Some(col_name))
        {
            return Some(sh_name.to_string());
        }
        if let Some(tables) = sh.get("tables").and_then(Value::as_array) {
            for t in tables {
                if let Some(cols) = t.get("columns").and_then(Value::as_array)
                    && cols.iter().any(|c| c.as_str() == Some(col_name))
                {
                    return Some(sh_name.to_string());
                }
            }
        }
    }
    None
}

/// Runs `libstury` inspection on bounded file bytes and extracts searchable symbols
/// (sheets, Excel tables, columns, top-level keys, formulas, macros, row counts).
pub fn build_indexed_file(
    meta: &SourceFileMeta,
    bytes: &[u8],
    etag: String,
    fmt_id: u32,
) -> IndexedFile {
    let is_ndjson = fmt_id == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(&meta.virtual_path);
    let format_str = if is_ndjson {
        "ndjson".to_string()
    } else {
        ffi::format_name(fmt_id).to_string()
    };

    let inspect_val = if fmt_id == ffi::STURY_FORMAT_PLAIN {
        Some(json!({
            "format": "plain",
            "size_bytes": bytes.len(),
            "lines": bytes.iter().filter(|&&b| b == b'\n').count() + usize::from(!bytes.is_empty()),
            "facts": [],
        }))
    } else if is_ndjson {
        let ndjson_arr = ffi::ndjson_as_json_array(bytes);
        ffi::inspect_json(&ndjson_arr, ffi::STURY_FORMAT_JSON)
            .ok()
            .map(|mut v| {
                if let Some(obj) = v.as_object_mut() {
                    obj.insert("format".into(), json!("ndjson"));
                    obj.insert("size_bytes".into(), json!(bytes.len()));
                }
                v
            })
    } else {
        ffi::inspect_json(bytes, fmt_id).ok()
    };

    let mut sheets = Vec::new();
    let mut sheets_seen: HashSet<String> = HashSet::new();
    let mut tables = Vec::new();
    let mut tables_seen: HashSet<String> = HashSet::new();
    let mut columns = Vec::new();
    let mut columns_seen: HashSet<String> = HashSet::new();
    let mut keys = Vec::new();
    let mut keys_seen: HashSet<String> = HashSet::new();
    let mut has_formulas = false;
    let mut has_macros = false;
    let mut row_count: Option<u64> = None;

    if let Some(ref info) = inspect_val {
        if info.get("has_macros").and_then(Value::as_bool) == Some(true) {
            has_macros = true;
        }
        if let Some(nr) = info.get("num_rows").and_then(Value::as_u64) {
            row_count = Some(nr);
        }

        if let Some(sh_arr) = info.get("sheets").and_then(Value::as_array) {
            let mut total_sheet_rows = 0u64;
            for sh in sh_arr {
                if let Some(name) = sh.get("name").and_then(Value::as_str)
                    && !name.is_empty()
                {
                    push_unique(&mut sheets, &mut sheets_seen, name);
                }
                if sh.get("has_formulas").and_then(Value::as_bool) == Some(true) {
                    has_formulas = true;
                }
                if let Some(rc) = sh.get("row_count").and_then(Value::as_u64) {
                    total_sheet_rows = total_sheet_rows.saturating_add(rc);
                }
                if let Some(hdrs) = sh.get("headers").and_then(Value::as_array) {
                    for h in hdrs {
                        if let Some(s) = h.as_str()
                            && !s.is_empty()
                        {
                            push_unique(&mut columns, &mut columns_seen, s);
                        }
                    }
                }
                if let Some(tbls) = sh.get("tables").and_then(Value::as_array) {
                    for t in tbls {
                        let primary_name = t
                            .get("display_name")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .or_else(|| {
                                t.get("name")
                                    .and_then(Value::as_str)
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty())
                            });
                        if let Some(tn) = primary_name {
                            push_unique(&mut tables, &mut tables_seen, tn);
                        }
                        if let Some(cols) = t.get("columns").and_then(Value::as_array) {
                            for c in cols {
                                if let Some(s) = c.as_str()
                                    && !s.is_empty()
                                {
                                    push_unique(&mut columns, &mut columns_seen, s);
                                }
                            }
                        }
                    }
                }
            }
            if row_count.is_none() && !sh_arr.is_empty() {
                row_count = Some(total_sheet_rows);
            }
        }

        if let Some(col_arr) = info.get("columns").and_then(Value::as_array) {
            for c in col_arr {
                if let Some(s) = c.as_str() {
                    if !s.is_empty() {
                        push_unique(&mut columns, &mut columns_seen, s);
                    }
                } else if let Some(s) = c.get("name").and_then(Value::as_str)
                    && !s.is_empty()
                {
                    push_unique(&mut columns, &mut columns_seen, s);
                }
            }
        }

        if let Some(key_arr) = info.get("keys").and_then(Value::as_array) {
            for k in key_arr {
                if let Some(s) = k.as_str()
                    && !s.is_empty()
                {
                    push_unique(&mut keys, &mut keys_seen, s);
                }
            }
        }
    }

    let sheets_count = sheets.len();
    let tables_count = tables.len();

    IndexedFile {
        path: meta.virtual_path.clone(),
        source_id: meta.source_id.clone(),
        rel_path: meta.rel_path.clone(),
        format: format_str,
        format_id: fmt_id,
        size: meta.stamp.size,
        mtime: meta.stamp.modified_secs(),
        mtime_ns: meta.mtime_ns,
        stamp: meta.stamp.clone(),
        etag,
        is_binary: ffi::is_binary_format(fmt_id),
        is_tabular: ffi::is_tabular_format(fmt_id),
        inspect: inspect_val,
        sheets,
        tables,
        columns,
        keys,
        has_formulas,
        has_macros,
        row_count,
        sheets_count,
        tables_count,
    }
}

fn push_unique(vec: &mut Vec<String>, seen: &mut HashSet<String>, item: &str) {
    if seen.insert(item.to_string()) {
        vec.push(item.to_string());
    }
}

// ---- Warm In-Memory LRU Byte Cache (64 MiB bounded, zero-copy Arc<[u8]>)

struct CacheEntry {
    etag: String,
    fmt: u32,
    stamp: ObjectStamp,
    dedup_key: PathBuf,
    bytes: Arc<[u8]>,
    last_used: u64,
}

struct WarmCacheInner {
    map: HashMap<String, CacheEntry>,
    total_bytes: usize,
    tick: u64,
}

pub struct WarmFileCache {
    max_bytes: usize,
    inner: Mutex<WarmCacheInner>,
}

impl WarmFileCache {
    pub fn new() -> Self {
        Self::with_capacity(MAX_WARM_CACHE_BYTES)
    }

    pub fn with_capacity(max_bytes: usize) -> Self {
        Self {
            max_bytes,
            inner: Mutex::new(WarmCacheInner {
                map: HashMap::new(),
                total_bytes: 0,
                tick: 0,
            }),
        }
    }

    pub fn get_if_fresh(
        &self,
        virtual_path: &str,
        stamp: &ObjectStamp,
    ) -> Option<(PathBuf, Arc<[u8]>, u32, String)> {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let stale = inner
            .map
            .get(virtual_path)
            .is_some_and(|e| e.stamp != *stamp);
        if stale {
            if let Some(removed) = inner.map.remove(virtual_path) {
                inner.total_bytes = inner.total_bytes.saturating_sub(removed.bytes.len());
            }
            return None;
        }
        inner.tick = inner.tick.wrapping_add(1);
        let tick = inner.tick;
        let entry = inner.map.get_mut(virtual_path)?;
        entry.last_used = tick;
        Some((
            entry.dedup_key.clone(),
            Arc::clone(&entry.bytes),
            entry.fmt,
            entry.etag.clone(),
        ))
    }

    pub fn put(
        &self,
        virtual_path: String,
        dedup_key: PathBuf,
        etag: String,
        fmt: u32,
        stamp: ObjectStamp,
        bytes: Arc<[u8]>,
    ) {
        let byte_len = bytes.len();
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(old) = inner.map.remove(&virtual_path) {
            inner.total_bytes = inner.total_bytes.saturating_sub(old.bytes.len());
        }
        if byte_len > MAX_SINGLE_CACHED_FILE_BYTES || byte_len > self.max_bytes {
            return;
        }
        while inner.total_bytes + byte_len > self.max_bytes {
            let lru_key = inner
                .map
                .iter()
                .min_by_key(|(_, v)| v.last_used)
                .map(|(k, _)| k.clone());
            let Some(key) = lru_key else {
                break;
            };
            if let Some(removed) = inner.map.remove(&key) {
                inner.total_bytes = inner.total_bytes.saturating_sub(removed.bytes.len());
            }
        }
        inner.tick = inner.tick.wrapping_add(1);
        let tick = inner.tick;
        inner.total_bytes += byte_len;
        inner.map.insert(
            virtual_path,
            CacheEntry {
                etag,
                fmt,
                stamp,
                dedup_key,
                bytes,
                last_used: tick,
            },
        );
    }

    /// Invalidates a cached entry ONLY when its stored `ObjectStamp` differs from `current_stamp`.
    /// Prevents filesystem watcher notifications from evicting freshly written cache entries.
    pub fn invalidate_if_stale(&self, virtual_path: &str, current_stamp: &ObjectStamp) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let stale = inner
            .map
            .get(virtual_path)
            .is_some_and(|e| e.stamp != *current_stamp);
        if stale && let Some(removed) = inner.map.remove(virtual_path) {
            inner.total_bytes = inner.total_bytes.saturating_sub(removed.bytes.len());
        }
    }

    pub fn invalidate(&self, virtual_path: &str) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(removed) = inner.map.remove(virtual_path) {
            inner.total_bytes = inner.total_bytes.saturating_sub(removed.bytes.len());
        }
    }

    pub fn invalidate_prefix(&self, prefix: &str) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let keys: Vec<String> = inner
            .map
            .keys()
            .filter(|k| k.starts_with(prefix))
            .cloned()
            .collect();
        for k in keys {
            if let Some(removed) = inner.map.remove(&k) {
                inner.total_bytes = inner.total_bytes.saturating_sub(removed.bytes.len());
            }
        }
    }
}

impl Default for WarmFileCache {
    fn default() -> Self {
        Self::new()
    }
}
