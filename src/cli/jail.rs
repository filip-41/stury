//! Canonical zero-dependency workspace root jail for CLI servers, globbing, XInclude, and schemas.

#![forbid(unsafe_code)]

use std::fmt;
use std::fs;
use std::path::{Component, Path, PathBuf};

use super::io::{
    RegularReadErr, canonicalize_no_verbatim, has_sensitive_component, lexical_clean,
    read_open_file_capped_with_meta, strip_win_verbatim_path,
};

/// Security policy governing path resolution inside a [`JailedWorkspace`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct JailPolicy {
    /// Whether symlinks whose resolved target stays strictly inside the workspace are permitted.
    pub(crate) allow_intra_symlinks: bool,
    /// Whether sensitive dotfiles/directories (`.ssh`, `.git`, etc.) are blocked.
    pub(crate) block_sensitive: bool,
    /// Whether absolute paths are unconditionally rejected.
    pub(crate) require_relative: bool,
}

impl JailPolicy {
    /// Strict jail policy used by `serve`/`mcp` and jailed SQL file globs.
    pub(crate) const STRICT: Self = Self {
        allow_intra_symlinks: false,
        block_sensitive: true,
        require_relative: false,
    };

    /// Policy for W3C XInclude expansion (blocks escapes, dangling symlinks, and sensitive dirs).
    pub(crate) const XINCLUDE: Self = Self {
        allow_intra_symlinks: true,
        block_sensitive: true,
        require_relative: true,
    };

    /// Policy for external schema `$ref` / `xs:include` resolution.
    pub(crate) const SCHEMA_REF: Self = Self {
        allow_intra_symlinks: false,
        block_sensitive: true,
        require_relative: true,
    };
}

/// Failure modes returned by [`JailedWorkspace`] checks and bounded reads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum JailError {
    InvalidPath(String),
    EscapesRoot(String),
    SensitivePath(String),
    SymlinkViolation(String),
    NotFound(String),
    NotRegular(String),
    TooLarge(String),
    Io(String),
}

impl JailError {
    /// Returns `true` for caller/policy violations mapped to usage errors rather than runtime I/O.
    #[inline]
    pub(crate) const fn is_usage(&self) -> bool {
        matches!(
            self,
            Self::InvalidPath(_)
                | Self::EscapesRoot(_)
                | Self::SensitivePath(_)
                | Self::SymlinkViolation(_)
                | Self::NotRegular(_)
        )
    }
}

impl fmt::Display for JailError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidPath(m)
            | Self::EscapesRoot(m)
            | Self::SensitivePath(m)
            | Self::SymlinkViolation(m)
            | Self::NotFound(m)
            | Self::NotRegular(m)
            | Self::TooLarge(m)
            | Self::Io(m) => f.write_str(m),
        }
    }
}

/// Returns `true` for Windows verbatim or device namespace prefixes (`\\?\`, `\\.\`, `//?/`,
/// `//./`, mixed-slash variants, and NT `\??\` / `/??/` / `\??/` / `/??\`).
#[inline]
pub(crate) fn has_win_verbatim_or_device_prefix(raw: &str) -> bool {
    let b = raw.as_bytes();
    b.len() >= 4
        && matches!(b[0], b'\\' | b'/')
        && ((matches!(b[1], b'\\' | b'/')
            && matches!(b[2], b'?' | b'.')
            && matches!(b[3], b'\\' | b'/'))
            || (b[1] == b'?' && b[2] == b'?' && matches!(b[3], b'\\' | b'/')))
}

/// Joins `raw` onto `root` (when relative) and applies lexical normalization without hitting disk.
pub(crate) fn normalize_lexical(root: &Path, raw: &Path) -> PathBuf {
    let clean_raw = strip_win_verbatim_path(raw);
    let clean_root = strip_win_verbatim_path(root);
    let joined = if clean_raw.is_absolute() {
        clean_raw
    } else {
        clean_root.join(clean_raw)
    };
    lexical_clean(&joined)
}

/// Immutable root-jailed workspace handle enforcing lexical containment, Windows verbatim checks,
/// sensitive-component blocking, component-by-component symlink inspection, and bounded reads.
#[derive(Debug, Clone)]
pub(crate) struct JailedWorkspace {
    canon_root: PathBuf,
    raw_root: Option<PathBuf>,
}

impl JailedWorkspace {
    /// Creates a jail rooted at `root`, canonicalizing it if it exists on disk.
    ///
    /// An empty `root` yields a fail-closed jail whose root is empty and rejects every path.
    pub(crate) fn from_root(root: &Path) -> Self {
        if root.as_os_str().is_empty() {
            return Self {
                canon_root: PathBuf::new(),
                raw_root: None,
            };
        }
        let abs_root = if root.is_relative() {
            std::env::current_dir()
                .map(|cwd| cwd.join(root))
                .unwrap_or_else(|_| root.to_path_buf())
        } else {
            root.to_path_buf()
        };
        let raw_clean = lexical_clean(&strip_win_verbatim_path(&abs_root));
        let canon = canonicalize_no_verbatim(&abs_root).unwrap_or_else(|_| raw_clean.clone());
        let raw_root =
            (raw_clean.is_absolute() && !raw_clean.as_os_str().is_empty() && raw_clean != canon)
                .then_some(raw_clean);
        Self {
            canon_root: canon,
            raw_root,
        }
    }

    /// Creates a jail from a pre-canonicalized root and optional uncanonicalized alias root.
    #[inline]
    pub(crate) fn from_canon_and_raw(canon_root: PathBuf, raw_root: Option<PathBuf>) -> Self {
        let canon = strip_win_verbatim_path(&canon_root);
        debug_assert!(!canon.as_os_str().is_empty());
        let raw_root = raw_root
            .map(|p| lexical_clean(&strip_win_verbatim_path(&p)))
            .filter(|p| p.is_absolute() && !p.as_os_str().is_empty() && *p != canon);
        Self {
            canon_root: canon,
            raw_root,
        }
    }

    #[inline]
    pub(crate) fn canon_root(&self) -> &Path {
        &self.canon_root
    }

    /// Replaces workspace root paths (including canonicalized alias and Windows verbatim form)
    /// inside diagnostic messages with `<workspace>`.
    pub(crate) fn sanitize_msg(&self, mut msg: String) -> String {
        let replace_one = |m: &mut String, root: &Path| {
            let s = root.to_string_lossy();
            if !s.is_empty() && m.contains(s.as_ref()) {
                *m = m.replace(s.as_ref(), "<workspace>");
            }
            let clean = strip_win_verbatim_path(root);
            let cs = clean.to_string_lossy();
            if !cs.is_empty() && cs != s && m.contains(cs.as_ref()) {
                *m = m.replace(cs.as_ref(), "<workspace>");
            }
        };
        if let Some(ref raw) = self.raw_root {
            replace_one(&mut msg, raw);
        }
        replace_one(&mut msg, &self.canon_root);
        let canon_s = self.canon_root.to_string_lossy();
        if !canon_s.is_empty() {
            let verbatim = format!(r"\\?\{canon_s}");
            if msg.contains(&verbatim) {
                msg = msg.replace(&verbatim, "<workspace>");
            }
        }
        msg
    }

    /// Rejects empty, NUL-containing, or Windows verbatim/device-prefixed inputs, joins relative
    /// paths against `base_dir` (defaulting to `canon_root`), and enforces lexical containment.
    fn resolve_lexical_from(
        &self,
        base_dir: &Path,
        raw: &str,
        policy: JailPolicy,
    ) -> Result<PathBuf, JailError> {
        if self.canon_root.as_os_str().is_empty() {
            return Err(JailError::EscapesRoot(format!(
                "path '{raw}' escapes empty workspace root"
            )));
        }
        if raw.is_empty() || raw.contains('\0') {
            return Err(JailError::InvalidPath(
                "invalid empty or NUL file path".into(),
            ));
        }
        if has_win_verbatim_or_device_prefix(raw) {
            return Err(JailError::EscapesRoot(format!(
                "path '{raw}' uses a disallowed verbatim or device prefix"
            )));
        }
        let req = Path::new(raw);
        if policy.require_relative
            && (req.is_absolute()
                || raw.starts_with(['/', '\\'])
                || req
                    .components()
                    .any(|c| matches!(c, Component::RootDir | Component::Prefix(_))))
        {
            return Err(JailError::EscapesRoot(format!(
                "path '{raw}' must be relative to workspace root"
            )));
        }
        let clean_req = strip_win_verbatim_path(req);
        let contained: PathBuf = if clean_req.is_absolute() {
            let raw_rel = if let Ok(r) = clean_req.strip_prefix(&self.canon_root)
                && !r.is_absolute()
            {
                r
            } else if let Some(ref raw_root) = self.raw_root
                && let Ok(r) = clean_req.strip_prefix(raw_root)
                && !r.is_absolute()
            {
                r
            } else {
                return Err(JailError::EscapesRoot(format!(
                    "path '{raw}' escapes workspace root '{}'",
                    self.canon_root.display()
                )));
            };
            if policy.block_sensitive && has_sensitive_component(raw_rel) {
                return Err(JailError::SensitivePath(format!(
                    "path '{raw}' references a blocked sensitive directory"
                )));
            }
            let mut rel_stack: Vec<Component<'_>> = Vec::new();
            for c in raw_rel.components() {
                match c {
                    Component::CurDir => {}
                    Component::ParentDir => {
                        if rel_stack.pop().is_none() {
                            return Err(JailError::EscapesRoot(format!(
                                "path '{raw}' escapes workspace root '{}'",
                                self.canon_root.display()
                            )));
                        }
                    }
                    Component::RootDir | Component::Prefix(_) => {
                        return Err(JailError::EscapesRoot(format!(
                            "path '{raw}' escapes workspace root '{}'",
                            self.canon_root.display()
                        )));
                    }
                    Component::Normal(_) => rel_stack.push(c),
                }
            }
            let rel_norm: PathBuf = rel_stack.iter().collect();
            self.canon_root.join(rel_norm)
        } else {
            if policy.block_sensitive && has_sensitive_component(req) {
                return Err(JailError::SensitivePath(format!(
                    "path '{raw}' references a blocked sensitive directory"
                )));
            }
            let clean_base = lexical_clean(&strip_win_verbatim_path(base_dir));
            let active_root = if clean_base
                .strip_prefix(&self.canon_root)
                .is_ok_and(|rel| !rel.is_absolute())
            {
                &self.canon_root
            } else if let Some(ref rr) = self.raw_root
                && clean_base
                    .strip_prefix(rr)
                    .is_ok_and(|rel| !rel.is_absolute())
            {
                rr
            } else {
                return Err(JailError::EscapesRoot(format!(
                    "path '{raw}' escapes workspace root '{}'",
                    self.canon_root.display()
                )));
            };
            let root_depth = active_root.components().count();
            let norm = walk_rel_components(
                clean_base.components(),
                clean_req.components(),
                root_depth,
                raw,
                &self.canon_root,
            )?;
            if norm
                .strip_prefix(&self.canon_root)
                .is_ok_and(|rel| !rel.is_absolute())
            {
                norm
            } else if let Some(ref raw_root) = self.raw_root
                && let Ok(rel) = norm.strip_prefix(raw_root)
                && !rel.is_absolute()
            {
                self.canon_root.join(rel)
            } else {
                return Err(JailError::EscapesRoot(format!(
                    "path '{raw}' escapes workspace root '{}'",
                    self.canon_root.display()
                )));
            }
        };
        if policy.block_sensitive
            && let Ok(rel) = contained.strip_prefix(&self.canon_root)
            && has_sensitive_component(rel)
        {
            return Err(JailError::SensitivePath(format!(
                "path '{raw}' references a blocked sensitive directory"
            )));
        }
        Ok(contained)
    }

    #[inline]
    pub(crate) fn resolve_lexical(
        &self,
        raw: &str,
        policy: JailPolicy,
    ) -> Result<PathBuf, JailError> {
        self.resolve_lexical_from(&self.canon_root, raw, policy)
    }

    /// Walks every path component strictly beneath `canon_root` using `symlink_metadata`,
    /// rejecting escaping symlinks, dangling symlinks, and (when `!policy.allow_intra_symlinks`)
    /// any intra-jail symlink.
    pub(crate) fn check_components_no_escape(
        &self,
        cand: &Path,
        raw_label: &str,
        policy: JailPolicy,
    ) -> Result<(), JailError> {
        if self.canon_root.as_os_str().is_empty() {
            return Err(JailError::EscapesRoot(format!(
                "path '{raw_label}' escapes empty workspace root"
            )));
        }
        let rel = cand.strip_prefix(&self.canon_root).map_err(|_| {
            JailError::EscapesRoot(format!(
                "path '{raw_label}' escapes workspace root '{}'",
                self.canon_root.display()
            ))
        })?;
        if policy.block_sensitive && has_sensitive_component(rel) {
            return Err(JailError::SensitivePath(format!(
                "path '{raw_label}' references a blocked sensitive directory"
            )));
        }
        let mut cur = self.canon_root.clone();
        for comp in rel.components() {
            if matches!(
                comp,
                Component::ParentDir | Component::RootDir | Component::Prefix(_)
            ) {
                return Err(JailError::EscapesRoot(format!(
                    "path '{raw_label}' escapes workspace root '{}'",
                    self.canon_root.display()
                )));
            }
            cur.push(comp);
            let meta = match fs::symlink_metadata(&cur) {
                Ok(m) => m,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => break,
                Err(e) => {
                    return Err(JailError::Io(format!("cannot inspect '{raw_label}': {e}")));
                }
            };
            if meta.file_type().is_symlink() {
                match canonicalize_no_verbatim(&cur) {
                    Ok(target) => {
                        let trel = target
                            .strip_prefix(&self.canon_root)
                            .ok()
                            .filter(|r| !r.is_absolute())
                            .ok_or_else(|| {
                                JailError::SymlinkViolation(format!(
                                    "path '{raw_label}' escapes workspace root via symlink"
                                ))
                            })?;
                        if policy.block_sensitive && has_sensitive_component(trel) {
                            return Err(JailError::SensitivePath(format!(
                                "path '{raw_label}' resolves via symlink into a blocked sensitive directory"
                            )));
                        }
                    }
                    Err(_) => {
                        return Err(JailError::SymlinkViolation(format!(
                            "path '{raw_label}' contains dangling symlink under workspace root"
                        )));
                    }
                }
                if !policy.allow_intra_symlinks {
                    return Err(JailError::SymlinkViolation(format!(
                        "path '{raw_label}' refuses symlink inside jailed workspace"
                    )));
                }
            }
        }
        Ok(())
    }

    /// Resolves `raw` relative to `base_dir` to a verified canonical path inside the jail.
    pub(crate) fn resolve_existing_from(
        &self,
        base_dir: &Path,
        raw: &str,
        policy: JailPolicy,
    ) -> Result<PathBuf, JailError> {
        let cand = self.resolve_lexical_from(base_dir, raw, policy)?;
        self.check_components_no_escape(&cand, raw, policy)?;
        let canon = match canonicalize_no_verbatim(&cand) {
            Ok(c) => c,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(JailError::NotFound(format!("path '{raw}' not found")));
            }
            Err(e) => return Err(JailError::Io(format!("cannot resolve path '{raw}': {e}"))),
        };
        let rel = canon
            .strip_prefix(&self.canon_root)
            .ok()
            .filter(|r| !r.is_absolute())
            .ok_or_else(|| {
                JailError::EscapesRoot(format!(
                    "path '{raw}' escapes workspace root '{}'",
                    self.canon_root.display()
                ))
            })?;
        if policy.block_sensitive && has_sensitive_component(rel) {
            return Err(JailError::SensitivePath(format!(
                "path '{raw}' resolves into a blocked sensitive directory"
            )));
        }
        Ok(canon)
    }

    #[inline]
    pub(crate) fn resolve_existing(
        &self,
        raw: &str,
        policy: JailPolicy,
    ) -> Result<PathBuf, JailError> {
        self.resolve_existing_from(&self.canon_root, raw, policy)
    }

    fn check_normal_rel<'a>(&self, path: &'a Path, label: &str) -> Result<&'a Path, JailError> {
        let escaped = || {
            Err(JailError::EscapesRoot(format!(
                "path '{label}' escapes workspace root '{}'",
                self.canon_root.display()
            )))
        };
        if self.canon_root.as_os_str().is_empty() {
            return Err(JailError::EscapesRoot(format!(
                "path '{label}' escapes empty workspace root"
            )));
        }
        let Ok(rel) = path.strip_prefix(&self.canon_root) else {
            return escaped();
        };
        if rel.components().any(|c| !matches!(c, Component::Normal(_))) {
            return escaped();
        }
        Ok(rel)
    }

    /// Verifies that an already-resolved path stays within `canon_root` and avoids sensitive dirs.
    pub(crate) fn check_sensitive_rel(&self, path: &Path, label: &str) -> Result<(), JailError> {
        let rel = self.check_normal_rel(path, label)?;
        if has_sensitive_component(rel) {
            return Err(JailError::SensitivePath(format!(
                "path '{label}' resolves into a blocked sensitive directory"
            )));
        }
        Ok(())
    }

    /// Opens an already-resolved canonical regular file inside `canon_root` under
    /// [`JailPolicy::STRICT`] with TOCTOU symlink/inode verification, returning the open handle
    /// and verified metadata.
    pub(crate) fn open_resolved_regular(
        &self,
        canon: &Path,
        label: &str,
    ) -> Result<(fs::File, fs::Metadata), JailError> {
        self.open_resolved_regular_with_policy(canon, label, JailPolicy::STRICT)
    }

    /// Opens an already-resolved canonical regular file inside `canon_root` under `policy` with
    /// pre- and post-open TOCTOU symlink/inode verification.
    fn open_resolved_regular_with_policy(
        &self,
        canon: &Path,
        label: &str,
        policy: JailPolicy,
    ) -> Result<(fs::File, fs::Metadata), JailError> {
        self.check_normal_rel(canon, label)?;
        self.check_components_no_escape(canon, label, policy)?;
        let re_canon = match canonicalize_no_verbatim(canon) {
            Ok(c) => c,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(JailError::NotFound(format!("path '{label}' not found")));
            }
            Err(e) => return Err(JailError::Io(format!("cannot resolve '{label}': {e}"))),
        };
        if re_canon != canon {
            return Err(JailError::SymlinkViolation(format!(
                "path '{label}' changed canonical target before open"
            )));
        }
        let pre_meta = match fs::symlink_metadata(canon) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(JailError::NotFound(format!("path '{label}' not found")));
            }
            Err(e) => return Err(JailError::Io(format!("cannot stat '{label}': {e}"))),
        };
        if pre_meta.file_type().is_symlink() {
            return Err(JailError::SymlinkViolation(format!(
                "path '{label}' changed to a symlink before open"
            )));
        }
        if !pre_meta.is_file() {
            return Err(JailError::NotRegular(format!(
                "path '{label}' is not a regular file"
            )));
        }
        let f = match fs::File::open(canon) {
            Ok(f) => f,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(JailError::NotFound(format!("path '{label}' not found")));
            }
            Err(e) => return Err(JailError::Io(format!("cannot open '{label}': {e}"))),
        };
        let post_meta = f
            .metadata()
            .map_err(|e| JailError::Io(format!("cannot stat '{label}': {e}")))?;
        if !post_meta.is_file() {
            return Err(JailError::NotRegular(format!(
                "path '{label}' is not a regular file"
            )));
        }
        let post_lmeta = match fs::symlink_metadata(canon) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(JailError::SymlinkViolation(format!(
                    "path '{label}' disappeared during open"
                )));
            }
            Err(e) => return Err(JailError::Io(format!("cannot stat '{label}': {e}"))),
        };
        if post_lmeta.file_type().is_symlink() {
            return Err(JailError::SymlinkViolation(format!(
                "path '{label}' changed to a symlink during open"
            )));
        }
        if !post_lmeta.is_file() {
            return Err(JailError::NotRegular(format!(
                "path '{label}' is no longer a regular file after open"
            )));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if post_meta.dev() != pre_meta.dev()
                || post_meta.ino() != pre_meta.ino()
                || post_lmeta.dev() != post_meta.dev()
                || post_lmeta.ino() != post_meta.ino()
            {
                return Err(JailError::SymlinkViolation(format!(
                    "path '{label}' changed during open (possible symlink swap)"
                )));
            }
        }
        #[cfg(not(unix))]
        {
            let post_canon = canonicalize_no_verbatim(canon)
                .map_err(|e| JailError::Io(format!("cannot verify '{label}' after open: {e}")))?;
            if post_canon != canon {
                return Err(JailError::SymlinkViolation(format!(
                    "path '{label}' changed canonical target during open"
                )));
            }
        }
        if let Some(parent) = canon.parent() {
            let post_parent = canonicalize_no_verbatim(parent)
                .map_err(|e| JailError::Io(format!("cannot verify parent for '{label}': {e}")))?;
            if post_parent != parent || post_parent.strip_prefix(&self.canon_root).is_err() {
                return Err(JailError::SymlinkViolation(format!(
                    "parent directory of '{label}' changed during open"
                )));
            }
        }
        Ok((f, post_meta))
    }

    /// Reads an already-resolved canonical regular file bounded by `max_bytes` under `policy`.
    pub(crate) fn read_resolved_capped_with_policy(
        &self,
        canon: &Path,
        label: &str,
        max_bytes: u64,
        policy: JailPolicy,
    ) -> Result<Vec<u8>, JailError> {
        let (f, post_meta) = self.open_resolved_regular_with_policy(canon, label, policy)?;
        read_open_file_capped_with_meta(f, &post_meta, max_bytes).map_err(|e| match e {
            RegularReadErr::Io(op, e) if e.kind() == std::io::ErrorKind::NotFound => {
                JailError::NotFound(format!("path '{label}' not found ({op})"))
            }
            RegularReadErr::Io(op, e) => JailError::Io(format!("cannot {op} '{label}': {e}")),
            RegularReadErr::NotRegular => {
                JailError::NotRegular(format!("path '{label}' is not a regular file"))
            }
            RegularReadErr::TooLarge => JailError::TooLarge(format!(
                "file '{label}' exceeds max file size ({max_bytes} bytes)"
            )),
        })
    }

    /// Reads an already-resolved canonical regular file bounded by `max_bytes` under
    /// [`JailPolicy::STRICT`] (enforcing containment, no symlinks, and blocked sensitive dirs).
    pub(crate) fn read_resolved_capped(
        &self,
        canon: &Path,
        label: &str,
        max_bytes: u64,
    ) -> Result<Vec<u8>, JailError> {
        self.read_resolved_capped_with_policy(canon, label, max_bytes, JailPolicy::STRICT)
    }

    /// Resolves `raw` from the workspace root and reads a regular file bounded by `max_bytes`.
    pub(crate) fn read_file_capped(
        &self,
        raw: &str,
        max_bytes: u64,
        policy: JailPolicy,
    ) -> Result<(PathBuf, Vec<u8>), JailError> {
        let canon = self.resolve_existing(raw, policy)?;
        let bytes = self.read_resolved_capped_with_policy(&canon, raw, max_bytes, policy)?;
        Ok((canon, bytes))
    }
}

/// Walks relative request components onto `base`, rejecting `..` above `root_depth` and any
/// root/prefix component (`Component::RootDir` / `Component::Prefix`) that could inflate depth.
fn walk_rel_components<'a>(
    base: impl Iterator<Item = Component<'a>>,
    req: impl Iterator<Item = Component<'a>>,
    root_depth: usize,
    raw: &str,
    canon_root: &Path,
) -> Result<PathBuf, JailError> {
    let mut stack: Vec<Component<'a>> = base.collect();
    for c in req {
        match c {
            Component::CurDir => {}
            Component::ParentDir => {
                if stack.len() <= root_depth {
                    return Err(JailError::EscapesRoot(format!(
                        "path '{raw}' escapes workspace root '{}'",
                        canon_root.display()
                    )));
                }
                stack.pop();
            }
            Component::RootDir | Component::Prefix(_) => {
                return Err(JailError::EscapesRoot(format!(
                    "path '{raw}' escapes workspace root '{}'",
                    canon_root.display()
                )));
            }
            Component::Normal(_) => stack.push(c),
        }
    }
    Ok(stack.iter().collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::test_util::TempDir;

    #[test]
    fn blocks_traversal_and_sensitive_dotfiles() {
        let root = TempDir::new("jail_sens");
        let jail = JailedWorkspace::from_root(&root);
        root.write("ok.json", b"{}");
        root.write(".ssh/id_rsa", b"secret");
        root.write("sub/.git/config", b"secret");

        assert!(
            jail.read_file_capped("ok.json", 1024, JailPolicy::STRICT)
                .is_ok()
        );
        assert!(matches!(
            jail.resolve_lexical("../outside.json", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            jail.resolve_lexical(".ssh/id_rsa", JailPolicy::STRICT),
            Err(JailError::SensitivePath(_))
        ));
        assert!(matches!(
            jail.resolve_lexical("sub/.git/config", JailPolicy::SCHEMA_REF),
            Err(JailError::SensitivePath(_))
        ));
        assert!(matches!(
            jail.resolve_lexical("/etc/passwd", JailPolicy::SCHEMA_REF),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            jail.resolve_lexical("a\0b", JailPolicy::STRICT),
            Err(JailError::InvalidPath(_))
        ));
        let ws_name = jail.canon_root().file_name().unwrap().to_string_lossy();
        let reenter = format!("../{ws_name}/ok.json");
        assert!(matches!(
            jail.resolve_lexical(&reenter, JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        let deep_reenter = format!(
            "../../../../{}/ok.json",
            jail.canon_root().to_string_lossy().trim_start_matches('/')
        );
        assert!(matches!(
            jail.resolve_lexical(&deep_reenter, JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            jail.resolve_lexical("/../../../../etc/passwd", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(
            jail.resolve_lexical("sub/../ok.json", JailPolicy::STRICT)
                .is_ok()
        );
    }

    #[test]
    fn blocks_windows_verbatim_and_device_prefixes() {
        assert!(has_win_verbatim_or_device_prefix(r"\\?\C:\foo\bar"));
        assert!(has_win_verbatim_or_device_prefix(r"\\?\UNC\srv\share\a"));
        assert!(has_win_verbatim_or_device_prefix(r"\\.\pipe\stury"));
        assert!(has_win_verbatim_or_device_prefix("//?/C:/foo"));
        assert!(has_win_verbatim_or_device_prefix(r"\/?\C:\foo"));
        assert!(has_win_verbatim_or_device_prefix(r"/\.\pipe\stury"));
        assert!(has_win_verbatim_or_device_prefix(r"\??\C:\foo"));
        assert!(has_win_verbatim_or_device_prefix("/??/C:/foo"));
        assert!(has_win_verbatim_or_device_prefix(r"\??/C:/foo"));
        assert!(has_win_verbatim_or_device_prefix(r"/??\C:\foo"));
        assert!(!has_win_verbatim_or_device_prefix("sub/file.json"));

        let root = TempDir::new("jail_win");
        let jail = JailedWorkspace::from_root(&root);
        for bad in [
            r"\\?\C:\Windows\System32\drivers\etc\hosts",
            r"\\?\UNC\evil\share\file.json",
            r"\\.\CON",
            "//?/etc/passwd",
            r"\/?\etc\passwd",
            r"/\.\pipe\evil",
            r"\??\C:\Windows\System32",
            "/??/etc/passwd",
            r"\??/etc/passwd",
            r"/??\etc\passwd",
        ] {
            assert!(
                matches!(
                    jail.resolve_lexical(bad, JailPolicy::STRICT),
                    Err(JailError::EscapesRoot(_))
                ),
                "expected verbatim rejection for {bad}"
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn blocks_escaping_dangling_and_strict_intra_symlinks() {
        use std::os::unix::fs::symlink;

        let base = TempDir::new("jail_sym");
        let root = base.join("ws");
        let outside = base.write("out.json", b"{}");
        fs::create_dir_all(root.join("sub")).unwrap();
        base.write("ws/real.json", b"{}");
        base.write("ws/.ssh/key", b"secret");

        symlink(&outside, root.join("esc.json")).unwrap();
        symlink(root.join("missing.json"), root.join("dangling.json")).unwrap();
        symlink(root.join("real.json"), root.join("intra.json")).unwrap();
        symlink(root.join(".ssh/key"), root.join("sneaky.json")).unwrap();
        symlink(&*base, root.join("esc_dir")).unwrap();

        let jail = JailedWorkspace::from_root(&root);
        assert!(matches!(
            jail.resolve_existing("esc.json", JailPolicy::STRICT),
            Err(JailError::SymlinkViolation(_))
        ));
        assert!(matches!(
            jail.resolve_existing("esc_dir/out.json", JailPolicy::STRICT),
            Err(JailError::SymlinkViolation(_))
        ));
        assert!(matches!(
            jail.resolve_existing("dangling.json", JailPolicy::XINCLUDE),
            Err(JailError::SymlinkViolation(_))
        ));
        assert!(matches!(
            jail.resolve_existing("sneaky.json", JailPolicy::XINCLUDE),
            Err(JailError::SensitivePath(_))
        ));
        assert!(matches!(
            jail.resolve_existing("intra.json", JailPolicy::STRICT),
            Err(JailError::SymlinkViolation(_))
        ));
        assert!(
            jail.resolve_existing("intra.json", JailPolicy::XINCLUDE)
                .is_ok()
        );
        // Intra-jail directory symlink containing an escaping child symlink must still fail under XINCLUDE.
        symlink(root.join("sub"), root.join("intra_dir")).unwrap();
        symlink(&outside, root.join("sub/escape_child.json")).unwrap();
        assert!(matches!(
            jail.resolve_existing("intra_dir/escape_child.json", JailPolicy::XINCLUDE),
            Err(JailError::SymlinkViolation(_))
        ));
    }

    #[test]
    fn relative_roots_empty_raw_root_and_dotgit_ancestor_work_safely() {
        let dot = JailedWorkspace::from_root(Path::new("."));
        assert!(dot.canon_root().is_absolute());
        assert!(matches!(
            dot.resolve_lexical("/etc/passwd", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));

        let empty_root = JailedWorkspace::from_root(Path::new(""));
        assert!(empty_root.canon_root().as_os_str().is_empty());
        assert!(matches!(
            empty_root.resolve_lexical("ok.json", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            empty_root.resolve_lexical("/etc/passwd", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            empty_root.check_components_no_escape(Path::new("ok.json"), "ok", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            empty_root.check_sensitive_rel(Path::new("ok.json"), "ok"),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            empty_root.read_resolved_capped(Path::new("ok.json"), "ok", 1024),
            Err(JailError::EscapesRoot(_))
        ));

        let cwd = std::env::current_dir().unwrap();
        let sub_name = "__stury_nonexistent_jail_sub__";
        let sub = JailedWorkspace::from_root(Path::new(sub_name));
        assert_eq!(
            sub.canon_root(),
            strip_win_verbatim_path(&cwd.join(sub_name))
        );
        assert!(matches!(
            sub.resolve_lexical("/etc/passwd", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));

        let empty_raw = JailedWorkspace::from_canon_and_raw(
            PathBuf::from("/tmp/stury_empty_raw_ws"),
            Some(PathBuf::new()),
        );
        assert!(matches!(
            empty_raw.resolve_lexical_from(Path::new("/etc"), "passwd", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            empty_raw.resolve_lexical("/etc/passwd", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));

        let dotgit_base = TempDir::new("jail_dotgit");
        let dotgit_ws = dotgit_base.join(".git/ws");
        dotgit_base.write(".git/ws/ok.json", b"{}");
        let git_jail = JailedWorkspace::from_root(&dotgit_ws);
        let abs_ok = git_jail.canon_root().join("ok.json");
        assert_eq!(
            git_jail
                .resolve_lexical(abs_ok.to_str().unwrap(), JailPolicy::STRICT)
                .unwrap(),
            abs_ok
        );
        let abs_esc_reenter = format!("{}/../ws/ok.json", git_jail.canon_root().display());
        assert!(matches!(
            git_jail.resolve_lexical(&abs_esc_reenter, JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            git_jail.resolve_lexical("/etc/../tmp/ws/ok.json", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
        let abs_sens = git_jail.canon_root().join(".ssh/id_rsa");
        assert!(matches!(
            git_jail.resolve_lexical(abs_sens.to_str().unwrap(), JailPolicy::STRICT),
            Err(JailError::SensitivePath(_))
        ));

        // read_resolved_capped rejects paths outside canon_root and returns NotFound cleanly.
        let outside = TempDir::new("jail_outside_read");
        let outside_file = outside.write("secret.txt", b"nope");
        assert!(matches!(
            dot.read_resolved_capped(&outside_file, "secret.txt", 1024),
            Err(JailError::EscapesRoot(_))
        ));
        let missing = dot.canon_root().join("__stury_missing_file_xyz__");
        assert!(matches!(
            dot.read_resolved_capped(&missing, "missing", 1024),
            Err(JailError::NotFound(_))
        ));
        let dotdot_under_root = dot.canon_root().join("../etc/passwd");
        assert!(matches!(
            dot.read_resolved_capped(&dotdot_under_root, "dotdot", 1024),
            Err(JailError::EscapesRoot(_))
        ));
    }

    #[test]
    fn rejects_root_dir_and_windows_root_relative_components_in_relative_walk() {
        let root = Path::new("/ws");
        // Simulates Windows `\etc\..\ws\ok.json`, where `is_absolute()` is false on Windows
        // yet `components()` emits `Component::RootDir` before `..`.
        let win_root_rel = [
            Component::RootDir,
            Component::Normal("etc".as_ref()),
            Component::ParentDir,
            Component::Normal("ws".as_ref()),
            Component::Normal("ok.json".as_ref()),
        ];
        assert!(matches!(
            walk_rel_components(
                root.components(),
                win_root_rel.into_iter(),
                root.components().count(),
                r"\etc\..\ws\ok.json",
                root,
            ),
            Err(JailError::EscapesRoot(_))
        ));
        #[cfg(windows)]
        {
            let jail = JailedWorkspace::from_canon_and_raw(PathBuf::from(r"C:\ws"), None);
            for bad in [r"\etc\..\ws\ok.json", "C:foo"] {
                assert!(
                    matches!(
                        jail.resolve_lexical(bad, JailPolicy::STRICT),
                        Err(JailError::EscapesRoot(_))
                    ),
                    "expected rejection for {bad}"
                );
            }
        }
        // Also verify `check_sensitive_rel` and `read_resolved_capped` reject `/ws/../etc/passwd` directly.
        let jail = JailedWorkspace::from_canon_and_raw(PathBuf::from("/ws"), None);
        assert!(matches!(
            jail.check_sensitive_rel(Path::new("/ws/../etc/passwd"), "esc"),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            jail.read_resolved_capped(Path::new("/ws/../etc/passwd"), "esc", 1024),
            Err(JailError::EscapesRoot(_))
        ));
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_workspace_root_supports_lexical_existing_and_from() {
        use std::os::unix::fs::symlink;

        let base = TempDir::new("jail_sym_root");
        let real_ws = base.join("real_ws");
        let link_ws = base.join("link_ws");
        base.write("real_ws/sub/a.json", b"{}");
        base.write("real_ws/sub/b.json", b"{}");
        base.write("real_ws/.ssh/key", b"secret");
        base.write("outside.json", b"{}");
        symlink(&real_ws, &link_ws).unwrap();

        let jail = JailedWorkspace::from_root(&link_ws);
        assert!(
            jail.raw_root.is_some(),
            "expected raw_root for symlinked ws"
        );
        let canon_a = jail.canon_root().join("sub/a.json");
        let canon_b = jail.canon_root().join("sub/b.json");
        let link_a = link_ws.join("sub/a.json");

        // resolve_lexical accepts both symlinked and canonical absolute paths, plus relative.
        assert_eq!(
            jail.resolve_lexical(link_a.to_str().unwrap(), JailPolicy::STRICT)
                .unwrap(),
            canon_a
        );
        assert_eq!(
            jail.resolve_lexical(canon_a.to_str().unwrap(), JailPolicy::STRICT)
                .unwrap(),
            canon_a
        );
        assert_eq!(
            jail.resolve_lexical("sub/a.json", JailPolicy::STRICT)
                .unwrap(),
            canon_a
        );
        assert!(matches!(
            jail.resolve_lexical(
                link_ws.join("../outside.json").to_str().unwrap(),
                JailPolicy::STRICT
            ),
            Err(JailError::EscapesRoot(_))
        ));
        assert!(matches!(
            jail.resolve_lexical(
                link_ws.join(".ssh/key").to_str().unwrap(),
                JailPolicy::STRICT
            ),
            Err(JailError::SensitivePath(_))
        ));

        // resolve_existing resolves symlinked-root paths without treating the root alias as an intra-jail symlink.
        assert_eq!(
            jail.resolve_existing("sub/a.json", JailPolicy::STRICT)
                .unwrap(),
            canon_a
        );
        assert_eq!(
            jail.resolve_existing(link_a.to_str().unwrap(), JailPolicy::STRICT)
                .unwrap(),
            canon_a
        );
        assert_eq!(
            jail.resolve_existing(canon_a.to_str().unwrap(), JailPolicy::STRICT)
                .unwrap(),
            canon_a
        );

        // resolve_lexical_from accepts a base_dir under raw_root and rejects escapes above it.
        let link_sub = link_ws.join("sub");
        assert_eq!(
            jail.resolve_lexical_from(&link_sub, "b.json", JailPolicy::STRICT)
                .unwrap(),
            canon_b
        );
        assert_eq!(
            jail.resolve_lexical_from(&link_sub, "../sub/a.json", JailPolicy::STRICT)
                .unwrap(),
            canon_a
        );
        assert!(matches!(
            jail.resolve_lexical_from(&link_sub, "../../outside.json", JailPolicy::STRICT),
            Err(JailError::EscapesRoot(_))
        ));
    }
}
