use std::collections::HashSet;
use std::fs::{self, File, Metadata};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::UNIX_EPOCH;

use crate::config::SourceKind;

use super::{
    MAX_FILE_BYTES, ObjectStamp, SaveOutcome, Source, SourceCaps, SourceFileMeta, WorkspaceError,
    WriteOutcome, compute_etag, is_disallowed_segment, normalize_virtual_path,
    path_segments_allowed,
};

pub fn stamp_from_metadata(meta: &Metadata) -> (ObjectStamp, u128) {
    let dur = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok());
    let modified_ms = dur.map(|d| d.as_millis() as u64).unwrap_or(0);
    let mtime_ns = dur.map(|d| d.as_nanos()).unwrap_or(0);
    let size = meta.len();

    #[cfg(unix)]
    let version = {
        use std::os::unix::fs::MetadataExt;
        format!("{}:{}:{mtime_ns}:{size}", meta.dev(), meta.ino())
    };
    #[cfg(not(unix))]
    let version = format!("{mtime_ns}:{size}");

    (
        ObjectStamp {
            size,
            version,
            modified_ms,
        },
        mtime_ns,
    )
}

/// Opens `abs`, stats the open file descriptor (preventing V1-bytes / V2-metadata races),
/// enforces `MAX_FILE_BYTES`, and returns `(bytes, stamp, mtime_ns)`.
pub fn read_bounded_with_stamp(abs: &Path) -> Result<(Vec<u8>, ObjectStamp, u128), WorkspaceError> {
    let f = File::open(abs).map_err(WorkspaceError::Io)?;
    let meta = f.metadata().map_err(WorkspaceError::Io)?;
    if meta.len() > MAX_FILE_BYTES {
        return Err(WorkspaceError::TooLarge(meta.len()));
    }
    let (mut stamp, mtime_ns) = stamp_from_metadata(&meta);
    let mut buf = Vec::with_capacity((meta.len() as usize).min(1024 * 1024));
    f.take(MAX_FILE_BYTES + 1)
        .read_to_end(&mut buf)
        .map_err(WorkspaceError::Io)?;
    if buf.len() as u64 > MAX_FILE_BYTES {
        return Err(WorkspaceError::TooLarge(buf.len() as u64));
    }
    stamp.size = buf.len() as u64;
    Ok((buf, stamp, mtime_ns))
}

pub(crate) fn walk_local_dir(
    root: &Path,
    dir: &Path,
    max_files: usize,
    mut on_file: impl FnMut(PathBuf, String),
) {
    let mut visited_dirs = HashSet::from([dir.to_path_buf()]);
    let mut seen_files = HashSet::new();
    let mut stack = vec![dir.to_path_buf()];
    let mut count = 0usize;

    while let Some(cur) = stack.pop() {
        if count >= max_files {
            break;
        }
        let Ok(entries) = fs::read_dir(&cur) else {
            continue;
        };
        for entry in entries.flatten() {
            if count >= max_files {
                break;
            }
            if is_disallowed_segment(&entry.file_name().to_string_lossy()) {
                continue;
            }
            let Ok(canon) = fs::canonicalize(entry.path()) else {
                continue;
            };
            let Ok(rel) = canon.strip_prefix(root) else {
                continue;
            };
            if !path_segments_allowed(rel) {
                continue;
            }
            if canon.is_dir() {
                if visited_dirs.insert(canon.clone()) {
                    stack.push(canon);
                }
            } else if canon.is_file() && seen_files.insert(canon.clone()) {
                count += 1;
                let rel_str = rel.to_string_lossy().replace('\\', "/");
                on_file(canon, rel_str);
            }
        }
    }
}

pub struct LocalSource {
    id: String,
    name: String,
    root: PathBuf,
    write_lock: Mutex<()>,
    tmp_seq: AtomicU64,
}

impl LocalSource {
    pub fn open(id: String, name: String, dir: &Path) -> Result<Self, WorkspaceError> {
        let root = fs::canonicalize(dir).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                WorkspaceError::InvalidSource(format!("directory not found: {}", dir.display()))
            } else {
                WorkspaceError::Io(e)
            }
        })?;
        if !root.is_dir() {
            return Err(WorkspaceError::InvalidSource(format!(
                "path is not a directory: {}",
                dir.display()
            )));
        }
        Ok(Self {
            id,
            name,
            root,
            write_lock: Mutex::new(()),
            tmp_seq: AtomicU64::new(1),
        })
    }

    pub fn make_virtual_path(&self, rel_path: &str) -> String {
        if self.id == "primary" {
            rel_path.to_string()
        } else {
            format!("{}/{rel_path}", self.id)
        }
    }

    fn verify_inside_root(
        &self,
        canon: &Path,
        rel_path: &str,
    ) -> Result<String, WorkspaceError> {
        let Ok(canon_rel) = canon.strip_prefix(&self.root) else {
            return Err(WorkspaceError::ForbiddenPath(rel_path.to_string()));
        };
        if !path_segments_allowed(canon_rel) {
            return Err(WorkspaceError::ForbiddenPath(rel_path.to_string()));
        }
        Ok(canon_rel.to_string_lossy().replace('\\', "/"))
    }

    fn walk_existing_ancestors(
        &self,
        parent_segs: &[&str],
        rel_path: &str,
    ) -> Result<(PathBuf, usize), WorkspaceError> {
        let mut cur_dir = self.root.clone();
        for (idx, seg) in parent_segs.iter().enumerate() {
            let next = cur_dir.join(seg);
            match fs::symlink_metadata(&next) {
                Ok(_) => {
                    let canon = fs::canonicalize(&next)
                        .map_err(|_| WorkspaceError::ForbiddenPath(rel_path.to_string()))?;
                    self.verify_inside_root(&canon, rel_path)?;
                    if !canon.is_dir() {
                        return Err(WorkspaceError::ForbiddenPath(rel_path.to_string()));
                    }
                    cur_dir = canon;
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((cur_dir, idx)),
                Err(e) => return Err(WorkspaceError::Io(e)),
            }
        }
        Ok((cur_dir, parent_segs.len()))
    }

    fn resolve_existing_abs(&self, rel_path: &str) -> Result<(PathBuf, String), WorkspaceError> {
        let norm = normalize_virtual_path(rel_path)?;
        let mut assembled = self.root.clone();
        for seg in norm.split('/') {
            assembled.push(seg);
        }
        if !assembled.exists() {
            return Err(WorkspaceError::NotFound(rel_path.to_string()));
        }
        let canon = fs::canonicalize(&assembled).map_err(WorkspaceError::Io)?;
        let canon_rel_str = self.verify_inside_root(&canon, rel_path)?;
        if !canon.is_file() {
            return Err(WorkspaceError::NotFound(rel_path.to_string()));
        }
        Ok((canon, canon_rel_str))
    }

    fn write_temp_and_rename(
        &self,
        rel_path: &str,
        target: &Path,
        perms: Option<fs::Permissions>,
        bytes: &[u8],
    ) -> Result<(), WorkspaceError> {
        let parent = target
            .parent()
            .ok_or_else(|| WorkspaceError::ForbiddenPath(rel_path.to_string()))?;
        let seq = self.tmp_seq.fetch_add(1, Ordering::Relaxed);
        let tmp_path = parent.join(format!(".stury-hub-tmp-{}-{seq}", std::process::id()));
        let write_res = (|| -> std::io::Result<()> {
            let mut f = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&tmp_path)?;
            if let Some(p) = perms {
                f.set_permissions(p)?;
            }
            f.write_all(bytes)?;
            f.sync_all()
        })();
        if let Err(e) = write_res.and_then(|()| fs::rename(&tmp_path, target)) {
            let _ = fs::remove_file(&tmp_path);
            return Err(WorkspaceError::Io(e));
        }
        Ok(())
    }
}

impl Source for LocalSource {
    fn id(&self) -> &str {
        &self.id
    }

    fn name(&self) -> &str {
        &self.name
    }

    fn kind(&self) -> SourceKind {
        SourceKind::Local
    }

    fn caps(&self) -> SourceCaps {
        SourceCaps {
            writable: true,
            watchable: true,
        }
    }

    fn root_path(&self) -> Option<&Path> {
        Some(&self.root)
    }

    fn display_path(&self) -> String {
        self.root.display().to_string()
    }

    fn canonicalize_existing(&self, rel_path: &str) -> Result<String, WorkspaceError> {
        let (_, canon_rel) = self.resolve_existing_abs(rel_path)?;
        Ok(canon_rel)
    }

    fn canonicalize_target(&self, rel_path: &str) -> Result<String, WorkspaceError> {
        let norm = normalize_virtual_path(rel_path)?;
        let segments: Vec<&str> = norm.split('/').collect();
        let (file_name, parent_segs) = segments
            .split_last()
            .ok_or_else(|| WorkspaceError::ForbiddenPath(rel_path.to_string()))?;

        let (cur_dir, missing_from) = self.walk_existing_ancestors(parent_segs, rel_path)?;

        if missing_from == parent_segs.len() {
            let target = cur_dir.join(file_name);
            match fs::symlink_metadata(&target) {
                Ok(meta) => {
                    let canon = if meta.file_type().is_symlink() {
                        let c = fs::canonicalize(&target)
                            .map_err(|_| WorkspaceError::ForbiddenPath(rel_path.to_string()))?;
                        if c.is_dir() {
                            return Err(WorkspaceError::ForbiddenPath(rel_path.to_string()));
                        }
                        c
                    } else if meta.is_dir() {
                        return Err(WorkspaceError::ForbiddenPath(rel_path.to_string()));
                    } else {
                        fs::canonicalize(&target).unwrap_or(target)
                    };
                    return self.verify_inside_root(&canon, rel_path);
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(WorkspaceError::Io(e)),
            }
        }

        let mut canonical_parts: Vec<String> = Vec::new();
        if let Ok(base_rel) = cur_dir.strip_prefix(&self.root) {
            for comp in base_rel.components() {
                if let std::path::Component::Normal(s) = comp {
                    canonical_parts.push(s.to_string_lossy().into_owned());
                }
            }
        }
        for seg in &parent_segs[missing_from..] {
            canonical_parts.push((*seg).to_string());
        }
        canonical_parts.push((*file_name).to_string());
        Ok(canonical_parts.join("/"))
    }

    fn stat_object(&self, rel_path: &str) -> Result<(String, ObjectStamp, u128), WorkspaceError> {
        let (abs, canon_rel) = self.resolve_existing_abs(rel_path)?;
        let meta = fs::metadata(&abs).map_err(WorkspaceError::Io)?;
        let (stamp, mtime_ns) = stamp_from_metadata(&meta);
        Ok((canon_rel, stamp, mtime_ns))
    }

    fn walk_files(&self) -> Result<Vec<SourceFileMeta>, WorkspaceError> {
        let mut out = Vec::new();
        walk_local_dir(&self.root, &self.root, usize::MAX, |canon, rel_str| {
            let Ok(fmeta) = fs::metadata(&canon) else {
                return;
            };
            let virtual_path = self.make_virtual_path(&rel_str);
            let (stamp, mtime_ns) = stamp_from_metadata(&fmeta);
            out.push(SourceFileMeta {
                source_id: self.id.clone(),
                rel_path: rel_str,
                virtual_path,
                stamp,
                mtime_ns,
            });
        });
        out.sort_by(|a, b| a.virtual_path.cmp(&b.virtual_path));
        Ok(out)
    }

    fn read_object(
        &self,
        rel_path: &str,
    ) -> Result<(String, Vec<u8>, ObjectStamp, u128), WorkspaceError> {
        let (abs, canon_rel) = self.resolve_existing_abs(rel_path)?;
        let (bytes, stamp, mtime_ns) = read_bounded_with_stamp(&abs)?;
        Ok((canon_rel, bytes, stamp, mtime_ns))
    }

    fn write_checked(
        &self,
        rel_path: &str,
        expected_etag: Option<&str>,
        new_bytes: &[u8],
    ) -> Result<WriteOutcome, WorkspaceError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let (abs, canon_rel) = self.resolve_existing_abs(rel_path)?;
        let orig_perms = fs::metadata(&abs).map_err(WorkspaceError::Io)?.permissions();
        let (current, _, _) = read_bounded_with_stamp(&abs)?;
        let current_etag = compute_etag(&current);
        if let Some(exp) = expected_etag
            && current_etag != exp
        {
            return Err(WorkspaceError::Conflict { current_etag });
        }

        self.write_temp_and_rename(rel_path, &abs, Some(orig_perms), new_bytes)?;

        let post_meta = fs::metadata(&abs).map_err(WorkspaceError::Io)?;
        let (stamp, mtime_ns) = stamp_from_metadata(&post_meta);

        Ok(WriteOutcome {
            etag: compute_etag(new_bytes),
            stamp,
            canonical_rel: canon_rel,
            mtime_ns,
        })
    }

    fn save_atomic(
        &self,
        rel_path: &str,
        bytes: &[u8],
        overwrite: bool,
    ) -> Result<SaveOutcome, WorkspaceError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let norm = normalize_virtual_path(rel_path)?;
        let segments: Vec<&str> = norm.split('/').collect();
        let (file_name, parent_segs) = segments
            .split_last()
            .ok_or_else(|| WorkspaceError::ForbiddenPath(rel_path.to_string()))?;

        // Walk existing ancestor directories and verify none escape root or traverse disallowed dirs.
        let (mut cur_dir, missing_from) = self.walk_existing_ancestors(parent_segs, rel_path)?;

        let mut created = true;
        let mut existing_perms: Option<fs::Permissions> = None;
        let mut write_target = cur_dir.join(file_name);

        if missing_from == parent_segs.len() {
            match fs::symlink_metadata(&write_target) {
                Ok(meta) => {
                    if meta.file_type().is_symlink() {
                        let canon = fs::canonicalize(&write_target)
                            .map_err(|_| WorkspaceError::ForbiddenPath(rel_path.to_string()))?;
                        self.verify_inside_root(&canon, rel_path)?;
                        if canon.is_dir() {
                            return Err(WorkspaceError::ForbiddenPath(rel_path.to_string()));
                        }
                        write_target = canon;
                    } else if meta.is_dir() {
                        return Err(WorkspaceError::ForbiddenPath(rel_path.to_string()));
                    }
                    if !overwrite {
                        return Err(WorkspaceError::AlreadyExists(rel_path.to_string()));
                    }
                    existing_perms = fs::metadata(&write_target).ok().map(|m| m.permissions());
                    created = false;
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(WorkspaceError::Io(e)),
            }
        } else {
            for seg in &parent_segs[missing_from..] {
                cur_dir = cur_dir.join(seg);
                fs::create_dir(&cur_dir).map_err(WorkspaceError::Io)?;
                let canon = fs::canonicalize(&cur_dir).map_err(WorkspaceError::Io)?;
                self.verify_inside_root(&canon, rel_path)?;
                cur_dir = canon;
            }
            write_target = cur_dir.join(file_name);
        }

        self.write_temp_and_rename(rel_path, &write_target, existing_perms, bytes)?;

        let canon_target = fs::canonicalize(&write_target).unwrap_or(write_target);
        let post_meta = fs::metadata(&canon_target).map_err(WorkspaceError::Io)?;
        let (stamp, mtime_ns) = stamp_from_metadata(&post_meta);
        let canonical_rel = canon_target
            .strip_prefix(&self.root)
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or(norm);

        Ok(SaveOutcome {
            created,
            etag: compute_etag(bytes),
            stamp,
            canonical_rel,
            mtime_ns,
        })
    }
}
