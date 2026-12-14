pub mod local;

use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::config::{CASE_INSENSITIVE_FS, SourceKind};
use crate::ffi;

pub use local::{LocalSource, read_bounded_with_stamp, stamp_from_metadata};

pub const MAX_FILE_BYTES: u64 = 128 * 1024 * 1024; // 128 MiB per file read

pub const IGNORED_DIRS: &[&str] = &[
    ".git",
    ".hg",
    ".svn",
    ".stury-hub",
    "node_modules",
    "target",
    ".venv",
    "__pycache__",
];

#[derive(Debug)]
pub enum WorkspaceError {
    ForbiddenPath(String),
    NotFound(String),
    ReadOnly,
    AccessDenied(String),
    InvalidSource(String),
    TooLarge(u64),
    AlreadyExists(String),
    Conflict { current_etag: String },
    Io(std::io::Error),
}

impl std::fmt::Display for WorkspaceError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::ForbiddenPath(p) => write!(f, "path escapes workspace or is disallowed: {p}"),
            Self::NotFound(p) => write!(f, "file not found: {p}"),
            Self::ReadOnly => write!(f, "workspace is mounted in read-only mode"),
            Self::AccessDenied(msg) => write!(f, "{msg}"),
            Self::InvalidSource(msg) => write!(f, "{msg}"),
            Self::TooLarge(n) => write!(f, "file exceeds 128 MiB limit ({n} bytes)"),
            Self::AlreadyExists(p) => write!(f, "file already exists: {p}"),
            Self::Conflict { current_etag } => {
                write!(f, "file changed on disk (current etag: {current_etag})")
            }
            Self::Io(e) => write!(f, "I/O error: {e}"),
        }
    }
}

impl std::error::Error for WorkspaceError {}

/// Backend-agnostic object freshness stamp (replaces raw filesystem `(size, mtime_ns)`).
/// For local files, `version` encodes inode + nanosecond mtime; for S3/Git/DB connectors,
/// `version` can hold ETag, blob OID, or row version.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ObjectStamp {
    pub size: u64,
    pub version: String,
    pub modified_ms: u64,
}

impl ObjectStamp {
    pub fn modified_secs(&self) -> u64 {
        self.modified_ms / 1000
    }
}

/// Capabilities exposed by a `Source` backend.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct SourceCaps {
    pub writable: bool,
    pub watchable: bool,
}

#[derive(Debug, Clone)]
pub struct SourceFileMeta {
    pub source_id: String,
    pub rel_path: String,
    pub virtual_path: String,
    pub stamp: ObjectStamp,
    pub mtime_ns: u128,
}

#[derive(Debug, Clone)]
pub struct WriteOutcome {
    pub etag: String,
    pub stamp: ObjectStamp,
    pub canonical_rel: String,
    pub mtime_ns: u128,
}

#[derive(Debug, Clone)]
pub struct SaveOutcome {
    pub created: bool,
    pub etag: String,
    pub stamp: ObjectStamp,
    pub canonical_rel: String,
    pub mtime_ns: u128,
}

/// Pluggable backend source abstraction so Local, Git, S3, and future connectors share one interface.
pub trait Source: Send + Sync {
    fn id(&self) -> &str;
    fn name(&self) -> &str;
    fn kind(&self) -> SourceKind;
    fn caps(&self) -> SourceCaps;
    fn root_path(&self) -> Option<&Path>;
    fn display_path(&self) -> String;

    /// Validates an existing object and returns its canonical relative path inside this source.
    fn canonicalize_existing(&self, rel_path: &str) -> Result<String, WorkspaceError>;

    /// Validates a target path that may or may not exist yet by canonicalizing the deepest
    /// existing ancestor inside this source and appending any non-existent trailing segments.
    fn canonicalize_target(&self, rel_path: &str) -> Result<String, WorkspaceError>;

    /// Stats an existing object, returning `(canonical_rel, stamp, mtime_ns)`.
    fn stat_object(&self, rel_path: &str) -> Result<(String, ObjectStamp, u128), WorkspaceError>;

    /// Enumerates all allowed objects currently present in this source.
    fn walk_files(&self) -> Result<Vec<SourceFileMeta>, WorkspaceError>;

    /// Reads bounded bytes + atomic `ObjectStamp` from the open handle (never mixes V1 bytes with V2 metadata).
    fn read_object(
        &self,
        rel_path: &str,
    ) -> Result<(String, Vec<u8>, ObjectStamp, u128), WorkspaceError>;

    /// Atomically updates an existing object with optimistic ETag checking, returning the
    /// post-rename `ObjectStamp` while still holding the source write lock.
    fn write_checked(
        &self,
        rel_path: &str,
        expected_etag: Option<&str>,
        new_bytes: &[u8],
    ) -> Result<WriteOutcome, WorkspaceError>;

    /// Atomically creates or overwrites an object, preserving existing permissions when
    /// `overwrite` is true, returning the post-rename `ObjectStamp` while still holding the write lock.
    fn save_atomic(
        &self,
        rel_path: &str,
        bytes: &[u8],
        overwrite: bool,
    ) -> Result<SaveOutcome, WorkspaceError>;

    /// Builds a deduplication key for cross-file query resolution.
    fn canonical_dedup_key(&self, canonical_rel: &str) -> PathBuf {
        match self.root_path() {
            Some(root) => root.join(canonical_rel),
            None => PathBuf::from(format!("{}::{canonical_rel}", self.id())),
        }
    }
}

/// Strictly validates a virtual or relative path by splitting raw `/` segments BEFORE
/// `Path::components()`, rejecting empty segments (`//`, leading/trailing `/`), `.`, `..`,
/// NUL bytes, backslashes, and disallowed segments.
pub fn normalize_virtual_path(raw: &str) -> Result<String, WorkspaceError> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('/')
        || trimmed.ends_with('/')
        || trimmed.contains('\0')
        || trimmed.contains('\\')
    {
        return Err(WorkspaceError::ForbiddenPath(raw.to_string()));
    }
    let mut parts = Vec::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." || is_disallowed_segment(seg) {
            return Err(WorkspaceError::ForbiddenPath(raw.to_string()));
        }
        parts.push(seg);
    }
    if parts.is_empty() {
        return Err(WorkspaceError::ForbiddenPath(raw.to_string()));
    }
    Ok(parts.join("/"))
}

pub fn validate_virtual_path(raw: &str) -> Result<Vec<String>, WorkspaceError> {
    let norm = normalize_virtual_path(raw)?;
    Ok(norm.split('/').map(ToOwned::to_owned).collect())
}

pub fn compute_etag(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

pub fn detect_format_by_path(path: &str) -> Option<u32> {
    let by_path = ffi::format_of_path(path);
    if by_path != ffi::STURY_FORMAT_UNKNOWN {
        return Some(by_path);
    }
    let lower = path.to_ascii_lowercase();
    let file_name = lower.rsplit('/').next().unwrap_or(lower.as_str());
    if file_name == ".env" || file_name.starts_with(".env.") {
        return Some(ffi::STURY_FORMAT_DOTENV);
    }
    if lower.ends_with(".ndjson") || lower.ends_with(".jsonl") {
        return Some(ffi::STURY_FORMAT_JSON);
    }
    if lower.ends_with(".xsd") {
        return Some(ffi::STURY_FORMAT_XML);
    }
    if lower.ends_with(".sql") || lower.ends_with(".ddl") || lower.ends_with(".dtd") {
        return Some(ffi::STURY_FORMAT_PLAIN);
    }
    None
}

pub fn detect_format_for_file(path: &str, bytes: &[u8]) -> u32 {
    if let Some(id) = detect_format_by_path(path) {
        return id;
    }
    let detected = ffi::format_detect(bytes);
    if detected != ffi::STURY_FORMAT_UNKNOWN {
        return detected;
    }
    ffi::STURY_FORMAT_PLAIN
}

pub fn path_segments_allowed(rel: &Path) -> bool {
    let mut saw_any = false;
    for comp in rel.components() {
        match comp {
            Component::Normal(seg) => {
                saw_any = true;
                if is_disallowed_segment(&seg.to_string_lossy()) {
                    return false;
                }
            }
            _ => return false,
        }
    }
    saw_any
}

fn eq_fs_name(a: &str, b: &str) -> bool {
    if CASE_INSENSITIVE_FS {
        a.eq_ignore_ascii_case(b)
    } else {
        a == b
    }
}

fn starts_with_fs_name(s: &str, prefix: &str) -> bool {
    if CASE_INSENSITIVE_FS {
        s.len() >= prefix.len()
            && s.is_char_boundary(prefix.len())
            && s[..prefix.len()].eq_ignore_ascii_case(prefix)
    } else {
        s.starts_with(prefix)
    }
}

pub fn is_disallowed_segment(seg: &str) -> bool {
    if seg.is_empty() || seg == "." || seg == ".." {
        return true;
    }
    if IGNORED_DIRS.iter().any(|d| eq_fs_name(d, seg))
        || eq_fs_name(seg, ".DS_Store")
        || starts_with_fs_name(seg, ".stury-hub-tmp-")
    {
        return true;
    }
    // Block dotfiles except `.env` / `.env.*`
    if seg.starts_with('.')
        && !eq_fs_name(seg, ".env")
        && !starts_with_fs_name(seg, ".env.")
    {
        return true;
    }
    false
}

pub fn is_disallowed_mount_dir_name(dir: &Path) -> bool {
    let Some(name) = dir.file_name().map(|n| n.to_string_lossy()) else {
        return false;
    };
    name.starts_with('.') || IGNORED_DIRS.iter().any(|d| eq_fs_name(d, &name))
}

pub fn home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()))
        .map(PathBuf::from)
}

pub fn expand_tilde_with_home(raw: &str, home: Option<&Path>) -> PathBuf {
    let trimmed = raw.trim();
    if let Some(h) = home {
        if trimmed == "~" {
            return h.to_path_buf();
        }
        if let Some(rest) = trimmed
            .strip_prefix("~/")
            .or_else(|| cfg!(windows).then(|| trimmed.strip_prefix("~\\")).flatten())
        {
            return if rest.is_empty() {
                h.to_path_buf()
            } else {
                h.join(rest)
            };
        }
    }
    PathBuf::from(trimmed)
}

pub fn expand_tilde(raw: &str) -> PathBuf {
    expand_tilde_with_home(raw, home_dir().as_deref())
}

pub fn validate_source_id(id: &str) -> Result<(), WorkspaceError> {
    if id.is_empty() || id.len() > 64 {
        return Err(WorkspaceError::InvalidSource(
            "source id must be between 1 and 64 characters".to_string(),
        ));
    }
    if id == "primary" {
        return Err(WorkspaceError::InvalidSource(
            "source id 'primary' is reserved".to_string(),
        ));
    }
    if !id
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(WorkspaceError::InvalidSource(format!(
            "source id '{id}' may only contain ASCII letters, digits, '-' and '_'"
        )));
    }
    Ok(())
}

pub fn slugify_source_id(input: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for ch in input.trim().chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            out.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    let trimmed = out.trim_matches('-').to_string();
    if trimmed.is_empty() || trimmed == "primary" {
        "source".to_string()
    } else if trimmed.len() > 48 {
        trimmed[..48].trim_matches('-').to_string()
    } else {
        trimmed
    }
}
