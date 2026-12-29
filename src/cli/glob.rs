//! Offline local SQL file glob expansion, symlink-loop / jail-root security enforcement,
//! cross-file Hive schema widening, and pre-open strict 3VL partition pruning.

#![forbid(unsafe_code)]

use std::collections::BTreeSet;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use stury::model::format::FormatId as F;
use stury::ops::query::hive::{
    GlobTarget, extract_glob_targets, glob_base_dir, has_glob_meta, infer_hive_schema, match_glob,
    parse_hive_segments, should_keep_partition,
};
use stury::ops::query::{BatchTableSource, QueryEngine, TableSource, UnionTableSource};

use super::args::CliOptions;
use super::cancel;
use super::diag::CliError as E;
use super::input::load_table;
use super::io::{
    detect_format_from_path, has_sensitive_component, has_uri_scheme, is_sensitive_dir_component,
    strip_win_verbatim_path,
};

/// Maximum number of local files matched by a single SQL glob pattern.
pub(crate) const MAX_GLOB_FILES: usize = 10_000;
/// Maximum directory recursion depth during glob expansion.
pub(crate) const MAX_GLOB_DEPTH: usize = 32;

#[cfg(unix)]
type DirId = (u64, u64);
#[cfg(not(unix))]
type DirId = PathBuf;

#[cfg(unix)]
fn dir_id_from_meta(meta: &fs::Metadata, _path: &Path) -> DirId {
    use std::os::unix::fs::MetadataExt;
    (meta.dev(), meta.ino())
}

#[cfg(not(unix))]
fn dir_id_from_meta(_meta: &fs::Metadata, path: &Path) -> DirId {
    strip_win_verbatim_path(path)
}

fn is_windows_drive_path(s: &str) -> bool {
    cfg!(windows)
        && s.len() >= 2
        && s.as_bytes()[0].is_ascii_alphabetic()
        && s.as_bytes()[1] == b':'
}

fn validate_offline_pattern(pat: &str) -> Result<(), E> {
    if pat.is_empty() {
        return Err(E::usage("stury: SQL file pattern must not be empty"));
    }
    if pat.as_bytes().contains(&0) {
        return Err(E::usage(
            "stury: SQL file pattern contains NUL byte (rejected)",
        ));
    }
    if pat.starts_with("\\\\") || pat.starts_with("//") {
        return Err(E::usage(format!(
            "stury: remote/UNC SQL file path '{pat}' is not supported offline"
        )));
    }
    if pat.contains("://") || (!is_windows_drive_path(pat) && has_uri_scheme(pat)) {
        return Err(E::usage(format!(
            "stury: URI SQL file path '{pat}' is not supported offline (only local paths allowed)"
        )));
    }
    Ok(())
}

fn is_supported_glob_format(fmt: F) -> bool {
    matches!(
        fmt,
        F::Parquet
            | F::ArrowIpc
            | F::Csv
            | F::Tsv
            | F::Ndjson
            | F::Avro
            | F::Orc
            | F::Sty
            | F::Logfmt
            | F::Sqlite
    )
}

/// Normalizes a candidate path lexically without hitting the filesystem (no symlink resolution).
fn lexical_join_and_clean(root: &Path, raw: &Path) -> Result<PathBuf, E> {
    let joined = if raw.is_absolute() {
        raw.to_path_buf()
    } else {
        root.join(raw)
    };
    let mut norm = PathBuf::new();
    for comp in joined.components() {
        match comp {
            Component::Prefix(p) => norm.push(p.as_os_str()),
            Component::RootDir => norm.push(comp.as_os_str()),
            Component::CurDir => {}
            Component::ParentDir => {
                if !norm.pop() {
                    return Err(E::usage(format!(
                        "stury: SQL file path '{}' escapes root '{}'",
                        raw.display(),
                        root.display()
                    )));
                }
            }
            Component::Normal(s) => norm.push(s),
        }
    }
    Ok(norm)
}

/// Checks `symlink_metadata` on every path component strictly beneath `canon_root` before
/// allowing any `canonicalize` or filesystem open/read.
fn check_jailed_no_symlink(canon_root: &Path, cand: &Path, raw_label: &str) -> Result<(), E> {
    let rel = cand.strip_prefix(canon_root).map_err(|_| {
        E::usage(format!(
            "stury: SQL file path '{raw_label}' escapes workspace root '{}'",
            canon_root.display()
        ))
    })?;
    let mut cur = canon_root.to_path_buf();
    for comp in rel.components() {
        cur.push(comp);
        let meta = match fs::symlink_metadata(&cur) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => break,
            Err(e) => {
                return Err(E::rt_at(raw_label, format!("cannot inspect path: {e}")));
            }
        };
        if meta.file_type().is_symlink() {
            match fs::canonicalize(&cur) {
                Ok(target) => {
                    let target = strip_win_verbatim_path(&target);
                    if !target.starts_with(canon_root) {
                        return Err(E::usage(format!(
                            "stury: SQL file path '{raw_label}' escapes workspace root via symlink"
                        )));
                    }
                }
                Err(_) => {
                    return Err(E::usage(format!(
                        "stury: SQL file path '{raw_label}' contains dangling symlink under workspace root"
                    )));
                }
            }
            // Refuse intra-jail symlinks as well so symlink loops and TOCTOU swaps cannot occur.
            return Err(E::usage(format!(
                "stury: SQL file path '{raw_label}' refuses symlink inside jailed workspace"
            )));
        }
    }
    Ok(())
}

struct WalkCtx<'a> {
    base_prefix_display: String,
    full_pattern: &'a str,
    canon_jail: Option<&'a Path>,
    active_dirs: BTreeSet<DirId>,
    active_canon: BTreeSet<PathBuf>,
    matched: Vec<String>,
}

fn check_jailed_sensitive_pattern(
    pattern: &str,
    raw_jail: Option<&Path>,
    canon_jail: &Path,
) -> Result<(), E> {
    let p = Path::new(pattern);
    let rel_to_check = if p.is_absolute() {
        p.strip_prefix(canon_jail)
            .ok()
            .or_else(|| raw_jail.and_then(|r| p.strip_prefix(r).ok()))
    } else {
        Some(p)
    };
    if let Some(rel) = rel_to_check
        && has_sensitive_component(rel)
    {
        return Err(E::usage(format!(
            "stury: SQL file path '{pattern}' references a blocked sensitive directory"
        )));
    }
    Ok(())
}

fn check_jailed_sensitive_rel(jail: &Path, path: &Path, label: &str) -> Result<(), E> {
    let rel = path.strip_prefix(jail).map_err(|_| {
        E::usage(format!(
            "stury: SQL file path '{label}' escapes workspace root '{}'",
            jail.display()
        ))
    })?;
    if has_sensitive_component(rel) {
        return Err(E::usage(format!(
            "stury: SQL file path '{label}' resolves into a blocked sensitive directory"
        )));
    }
    Ok(())
}

fn format_display_path(base_prefix: &str, rel: &Path) -> String {
    let rel_s = rel.to_string_lossy().replace('\\', "/");
    if base_prefix == "." {
        rel_s
    } else if base_prefix.ends_with('/') {
        format!("{base_prefix}{rel_s}")
    } else {
        format!("{base_prefix}/{rel_s}")
    }
}

fn walk_dir(ctx: &mut WalkCtx<'_>, dir: &Path, rel: &Path, depth: usize) -> Result<(), E> {
    cancel::check_cancelled()?;
    if depth > MAX_GLOB_DEPTH {
        return Err(E::runtime(format!(
            "stury: SQL glob '{}' exceeded maximum directory depth ({MAX_GLOB_DEPTH})",
            ctx.full_pattern
        )));
    }
    let sym_meta = match fs::symlink_metadata(dir) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(E::rt_at(ctx.full_pattern, e)),
    };
    if sym_meta.file_type().is_symlink() && ctx.canon_jail.is_some() {
        return Err(E::usage(format!(
            "stury: SQL glob '{}' refuses symlink inside jailed workspace",
            ctx.full_pattern
        )));
    }
    let real_meta = match fs::metadata(dir) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(E::rt_at(ctx.full_pattern, e)),
    };
    if !real_meta.is_dir() {
        return Ok(());
    }
    let canon = fs::canonicalize(dir)
        .map(|p| strip_win_verbatim_path(&p))
        .map_err(|e| E::rt_at(ctx.full_pattern, e))?;
    if let Some(jail) = ctx.canon_jail {
        check_jailed_sensitive_rel(jail, &canon, ctx.full_pattern)?;
    }
    let did = dir_id_from_meta(&real_meta, &canon);
    #[cfg(unix)]
    let inserted = ctx.active_dirs.insert(did);
    #[cfg(not(unix))]
    let inserted = ctx.active_dirs.insert(did.clone());
    if !inserted {
        return Err(E::usage(format!(
            "stury: SQL glob '{}' encountered symlink directory loop at '{}'",
            ctx.full_pattern,
            dir.display()
        )));
    }
    if !ctx.active_canon.insert(canon.clone()) {
        ctx.active_dirs.remove(&did);
        return Err(E::usage(format!(
            "stury: SQL glob '{}' encountered symlink directory loop at '{}'",
            ctx.full_pattern,
            dir.display()
        )));
    }

    let mut entries: Vec<(String, PathBuf)> = Vec::new();
    let rd = fs::read_dir(dir).map_err(|e| E::rt_at(ctx.full_pattern, e))?;
    for entry in rd {
        let entry = entry.map_err(|e| E::rt_at(ctx.full_pattern, e))?;
        let fname = entry.file_name().to_string_lossy().into_owned();
        entries.push((fname, entry.path()));
    }
    entries.sort_by(|a, b| a.0.cmp(&b.0));

    let walk_res = (|| -> Result<(), E> {
        for (fname, path) in entries {
            cancel::check_cancelled()?;
            let lmeta = match fs::symlink_metadata(&path) {
                Ok(m) => m,
                Err(_) => continue,
            };
            let child_rel = rel.join(&fname);
            let disp = format_display_path(&ctx.base_prefix_display, &child_rel);
            let is_symlink = lmeta.file_type().is_symlink();
            let is_dir = if is_symlink {
                match fs::metadata(&path) {
                    Ok(m) => m.is_dir(),
                    Err(_) => {
                        // Dangling symlink: refuse inside jail only if matched or descended into.
                        if ctx.canon_jail.is_some()
                            && (match_glob(ctx.full_pattern, &disp)
                                || should_descend(ctx.full_pattern, &disp))
                        {
                            return Err(E::usage(format!(
                                "stury: SQL glob '{}' refuses symlink inside jailed workspace",
                                ctx.full_pattern
                            )));
                        }
                        continue;
                    }
                }
            } else {
                lmeta.is_dir()
            };
            if is_dir {
                if should_descend(ctx.full_pattern, &disp) {
                    if ctx.canon_jail.is_some() {
                        if is_sensitive_dir_component(&fname) {
                            return Err(E::usage(format!(
                                "stury: SQL glob '{}' references a blocked sensitive directory",
                                ctx.full_pattern
                            )));
                        }
                        if is_symlink {
                            return Err(E::usage(format!(
                                "stury: SQL glob '{}' refuses symlink inside jailed workspace",
                                ctx.full_pattern
                            )));
                        }
                    }
                    walk_dir(ctx, &path, &child_rel, depth + 1)?;
                }
            } else if match_glob(ctx.full_pattern, &disp) {
                if ctx.canon_jail.is_some() {
                    if is_sensitive_dir_component(&fname) {
                        return Err(E::usage(format!(
                            "stury: SQL glob '{}' references a blocked sensitive directory",
                            ctx.full_pattern
                        )));
                    }
                    if is_symlink {
                        return Err(E::usage(format!(
                            "stury: SQL glob '{}' refuses symlink inside jailed workspace",
                            ctx.full_pattern
                        )));
                    }
                }
                // Reject non-regular files (FIFOs/sockets/devices).
                let fmeta = match fs::metadata(&path) {
                    Ok(m) => m,
                    Err(_) => continue,
                };
                if !fmeta.is_file() {
                    continue;
                }
                if let Some(jail) = ctx.canon_jail {
                    let fcanon = fs::canonicalize(&path)
                        .map(|p| strip_win_verbatim_path(&p))
                        .map_err(|e| E::rt_at(ctx.full_pattern, e))?;
                    check_jailed_sensitive_rel(jail, &fcanon, ctx.full_pattern)?;
                }
                if ctx.matched.len() >= MAX_GLOB_FILES {
                    return Err(E::runtime(format!(
                        "stury: SQL glob '{}' matched more than {MAX_GLOB_FILES} files",
                        ctx.full_pattern
                    )));
                }
                ctx.matched.push(disp);
            }
        }
        Ok(())
    })();

    ctx.active_canon.remove(&canon);
    ctx.active_dirs.remove(&did);
    walk_res
}

fn should_descend(full_pattern: &str, dir_display: &str) -> bool {
    let pat_segs: Vec<&str> = full_pattern
        .split(['/', '\\'])
        .filter(|s| !s.is_empty() && *s != ".")
        .collect();
    let dir_segs: Vec<&str> = dir_display
        .split(['/', '\\'])
        .filter(|s| !s.is_empty() && *s != ".")
        .collect();
    if let Some(dstar_idx) = pat_segs.iter().position(|&s| s == "**") {
        let check_len = dir_segs.len().min(dstar_idx);
        if check_len == 0 {
            return true;
        }
        let prefix = pat_segs[..check_len].join("/");
        let dir_prefix = dir_segs[..check_len].join("/");
        return match_glob(&prefix, &dir_prefix);
    }
    if dir_segs.len() >= pat_segs.len() {
        return false;
    }
    // Check prefix segments so we never unnecessarily traverse unrelated directories.
    let prefix = pat_segs[..dir_segs.len()].join("/");
    let dir_norm = dir_segs.join("/");
    match_glob(&prefix, &dir_norm)
}

fn expand_local_glob_inner(
    pattern: &str,
    raw_jail: Option<&Path>,
    canon_jail: Option<&Path>,
) -> Result<Vec<String>, E> {
    let base_for_lexical = |p: &Path, canon: &Path| -> Result<PathBuf, E> {
        let norm = lexical_join_and_clean(canon, p)?;
        if norm.starts_with(canon) {
            return Ok(norm);
        }
        if let Some(raw) = raw_jail
            && let Ok(rel) = norm.strip_prefix(raw)
        {
            return Ok(canon.join(rel));
        }
        Err(E::usage(format!(
            "stury: SQL file path '{}' escapes workspace root '{}'",
            p.display(),
            canon.display()
        )))
    };

    if let Some(jail) = canon_jail {
        check_jailed_sensitive_pattern(pattern, raw_jail, jail)?;
    }

    if !has_glob_meta(pattern) {
        let p = Path::new(pattern);
        if let Some(jail) = canon_jail {
            let cand = base_for_lexical(p, jail)?;
            check_jailed_sensitive_rel(jail, &cand, pattern)?;
            check_jailed_no_symlink(jail, &cand, pattern)?;
            let meta = fs::metadata(&cand).map_err(|e| E::rt_at(pattern, e))?;
            if !meta.is_file() {
                return Err(E::usage(format!(
                    "stury: SQL file path '{pattern}' is not a regular file"
                )));
            }
            let canon = fs::canonicalize(&cand)
                .map(|c| strip_win_verbatim_path(&c))
                .map_err(|e| E::rt_at(pattern, e))?;
            check_jailed_sensitive_rel(jail, &canon, pattern)?;
            return Ok(vec![canon.to_string_lossy().replace('\\', "/")]);
        }
        let meta = fs::metadata(p).map_err(|e| E::rt_at(pattern, e))?;
        if !meta.is_file() {
            return Err(E::usage(format!(
                "stury: SQL file path '{pattern}' is not a regular file"
            )));
        }
        return Ok(vec![pattern.replace('\\', "/")]);
    }

    let (base_str, rel_glob) = glob_base_dir(pattern);
    if canon_jail.is_some() && has_sensitive_component(Path::new(&rel_glob)) {
        return Err(E::usage(format!(
            "stury: SQL file path '{pattern}' references a blocked sensitive directory"
        )));
    }
    let base_path = if let Some(jail) = canon_jail {
        let cand = base_for_lexical(Path::new(&base_str), jail)?;
        check_jailed_sensitive_rel(jail, &cand, pattern)?;
        check_jailed_no_symlink(jail, &cand, pattern)?;
        cand
    } else {
        PathBuf::from(&base_str)
    };
    let full_pat_norm = if canon_jail.is_some() {
        let base_s = base_path.to_string_lossy().replace('\\', "/");
        if rel_glob.is_empty() {
            base_s
        } else if base_s.ends_with('/') {
            format!("{base_s}{rel_glob}")
        } else {
            format!("{base_s}/{rel_glob}")
        }
    } else {
        pattern.replace('\\', "/")
    };
    let base_prefix_display = if canon_jail.is_some() {
        base_path.to_string_lossy().replace('\\', "/")
    } else {
        base_str
    };

    let mut ctx = WalkCtx {
        base_prefix_display,
        full_pattern: &full_pat_norm,
        canon_jail,
        active_dirs: BTreeSet::new(),
        active_canon: BTreeSet::new(),
        matched: Vec::new(),
    };
    walk_dir(&mut ctx, &base_path, Path::new(""), 0)?;
    ctx.matched.sort();
    Ok(ctx.matched)
}

fn expand_local_glob_with_canon(
    pattern: &str,
    jail_root: Option<&Path>,
) -> Result<(Vec<String>, Option<PathBuf>), E> {
    validate_offline_pattern(pattern)?;
    let (clean_raw_jail, canon_jail) = match jail_root {
        Some(jr) => {
            let cwd =
                std::env::current_dir().map_err(|e| E::rt_at(&jr.display().to_string(), e))?;
            let clean_raw = lexical_join_and_clean(&cwd, jr)?;
            let canon = fs::canonicalize(jr)
                .map(|p| strip_win_verbatim_path(&p))
                .map_err(|e| E::rt_at(&jr.display().to_string(), e))?;
            if !canon.is_dir() {
                return Err(E::usage(format!(
                    "stury: jail root '{}' is not a directory",
                    jr.display()
                )));
            }
            (Some(clean_raw), Some(canon))
        }
        None => (None, None),
    };
    let matched =
        expand_local_glob_inner(pattern, clean_raw_jail.as_deref(), canon_jail.as_deref())?;
    Ok((matched, canon_jail))
}

#[cfg(test)]
fn expand_local_glob(pattern: &str, jail_root: Option<&Path>) -> Result<Vec<String>, E> {
    expand_local_glob_with_canon(pattern, jail_root).map(|(matched, _)| matched)
}

fn open_glob_file(path: &str, o: &CliOptions) -> Result<Arc<dyn TableSource>, E> {
    let safe_path = if path == "-" { "./-" } else { path };
    let fmt = o.from.or_else(|| detect_format_from_path(Some(safe_path)));
    if let Some(f) = fmt
        && !is_supported_glob_format(f)
    {
        return Err(E::usage(format!(
            "stury: SQL file glob does not support format '{}' for '{path}'",
            f.name()
        )));
    }
    load_table(safe_path, o.from, o)
}

fn build_target_source(
    target: &GlobTarget,
    o: &CliOptions,
    jail_root: Option<&Path>,
) -> Result<Arc<dyn TableSource>, E> {
    let (matched, canon_jail) = expand_local_glob_with_canon(&target.pattern, jail_root)?;
    if matched.is_empty() {
        return Err(E::runtime(format!(
            "stury: no local files matched SQL pattern '{}'",
            target.pattern
        )));
    }

    // Parse Hive `key=value` directory segments and infer widened types across ALL matched files
    // BEFORE applying partition pruning.
    // When jailed, strip the canonical jail root prefix first so ancestor host directories above
    // `workspace_root` (e.g. `/tmp/host_env=secret/ws/...`) never leak as Hive partition columns.
    let all_segs: Vec<Vec<(String, Option<String>)>> = matched
        .iter()
        .map(|p| {
            if let Some(cj) = canon_jail.as_deref() {
                let p_clean = strip_win_verbatim_path(Path::new(p));
                let rel = p_clean.strip_prefix(cj).unwrap_or(p_clean.as_path());
                parse_hive_segments(&rel.to_string_lossy())
            } else {
                parse_hive_segments(p)
            }
        })
        .collect();
    let hive_schema = infer_hive_schema(&all_segs);
    let hive_cols_lower = hive_schema.lower_col_set();

    let kept_indices: Vec<usize> = if target.single_table_prunable
        && !target.where_conjuncts.is_empty()
        && !hive_cols_lower.is_empty()
    {
        (0..matched.len())
            .filter(|&i| {
                let row = hive_schema.row_map(i);
                should_keep_partition(
                    &target.where_conjuncts,
                    target.alias.as_deref(),
                    &hive_cols_lower,
                    &row,
                )
            })
            .collect()
    } else {
        (0..matched.len()).collect()
    };

    // If pruning eliminated ALL matched files, probe schema metadata from the first readable
    // matched file and return an empty `TableSource` preserving the exact data + `_filename` +
    // Hive schema (do NOT error).
    if kept_indices.is_empty() {
        let mut first_err: Option<E> = None;
        let mut probe_src: Option<Arc<dyn TableSource>> = None;
        for path in &matched {
            cancel::check_cancelled()?;
            match open_glob_file(path, o) {
                Ok(src) => {
                    probe_src = Some(src);
                    break;
                }
                Err(err) => {
                    if first_err.is_none() {
                        first_err = Some(err);
                    }
                }
            }
        }
        let Some(probe_src) = probe_src else {
            return Err(first_err.unwrap_or_else(|| {
                E::runtime(format!(
                    "stury: failed to probe schema for SQL pattern '{}'",
                    target.pattern
                ))
            }));
        };
        let mut schema = probe_src.table_schema();
        if o.with_filename
            && !schema
                .columns
                .iter()
                .any(|c| c.name.eq_ignore_ascii_case("_filename"))
        {
            schema.columns.push(stury::lang::sql::ColumnDef::new(
                String::from("_filename"),
                stury::model::columnar::LogicalType::Utf8,
            ));
        }
        for (hname, hty) in &hive_schema.columns {
            if let Some(col) = schema
                .columns
                .iter_mut()
                .find(|c| c.name.eq_ignore_ascii_case(hname))
            {
                col.logical_type = hty.clone();
            } else {
                schema
                    .columns
                    .push(stury::lang::sql::ColumnDef::new(hname.clone(), hty.clone()));
            }
        }
        return Ok(Arc::new(BatchTableSource::new(schema, Vec::new())));
    }

    // Fast path: single literal file without Hive columns or `_filename`.
    if kept_indices.len() == 1 && hive_schema.columns.is_empty() && !o.with_filename {
        return open_glob_file(&matched[kept_indices[0]], o);
    }

    let mut sources: Vec<(String, Arc<dyn TableSource>)> = Vec::with_capacity(kept_indices.len());
    for &idx in &kept_indices {
        cancel::check_cancelled()?;
        let path = &matched[idx];
        let tbl = open_glob_file(path, o)?;
        sources.push((path.clone(), tbl));
    }

    let mut union =
        UnionTableSource::new(sources, o.with_filename, o.null_missing_columns).map_err(E::rt)?;
    if !hive_schema.columns.is_empty() {
        let hive_cols: Vec<_> = hive_schema
            .columns
            .iter()
            .enumerate()
            .map(|(ci, (name, ty))| {
                let vals = kept_indices
                    .iter()
                    .map(|&fi| hive_schema.per_file_values[fi][ci].clone())
                    .collect();
                (name.clone(), ty.clone(), vals)
            })
            .collect();
        union = union.with_hive_columns(hive_cols).map_err(E::rt)?;
    }
    Ok(Arc::new(union))
}

/// Discovers string-literal `FROM '<glob>'` targets in `sql`, expands them offline with Hive
/// partition discovery & pre-open pruning, and registers them on `eng`.
///
/// Parse failures are ignored here so `eng.compile_sql(sql)` produces the canonical syntax
/// diagnostic and hints.
pub(crate) fn resolve_sql_globs(
    sql: &str,
    mut eng: QueryEngine,
    o: &CliOptions,
    jail_root: Option<&Path>,
) -> Result<(QueryEngine, bool), E> {
    let Ok(targets) = extract_glob_targets(sql) else {
        return Ok((eng, false));
    };
    if targets.is_empty() {
        return Ok((eng, false));
    }
    for target in &targets {
        let src = build_target_source(target, o, jail_root)?;
        eng = eng.with_table(&target.pattern, src);
    }
    Ok((eng, true))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_tmp(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!(
            "stury_glob_{tag}_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&p).unwrap();
        p
    }

    #[test]
    fn reject_uri_unc_and_nul_patterns() {
        assert!(validate_offline_pattern("").is_err());
        assert!(validate_offline_pattern("a\0b.parquet").is_err());
        assert!(validate_offline_pattern("file:///etc/passwd").is_err());
        assert!(validate_offline_pattern("s3://bucket/a/*.parquet").is_err());
        assert!(validate_offline_pattern("https://example.com/a.csv").is_err());
        assert!(validate_offline_pattern("\\\\server\\share\\a.parquet").is_err());
        assert!(validate_offline_pattern("//server/share/a.parquet").is_err());
        assert!(validate_offline_pattern("logs/*.parquet").is_ok());
    }

    #[cfg(unix)]
    #[test]
    fn reject_symlink_loop_and_jail_escape() {
        let root = mk_tmp("sec");
        let outside = mk_tmp("outside");
        let data = root.join("data");
        fs::create_dir_all(&data).unwrap();
        fs::write(data.join("ok.csv"), "id,v\n1,10\n").unwrap();
        fs::write(outside.join("secret.csv"), "id,v\n9,99\n").unwrap();

        // Symlink loop inside data/
        std::os::unix::fs::symlink(&data, data.join("loop")).unwrap();
        let loop_pat = format!("{}/**/*.csv", data.display());
        let err = expand_local_glob(&loop_pat, None).unwrap_err();
        assert!(
            err.message.contains("loop"),
            "expected symlink loop error, got: {}",
            err.message
        );
        let _ = fs::remove_file(data.join("loop"));

        // Jail escape via .. and via symlink
        let escape_pat = format!(
            "{}/../{}/*.csv",
            root.display(),
            outside.file_name().unwrap().to_string_lossy()
        );
        assert!(expand_local_glob(&escape_pat, Some(&root)).is_err());

        std::os::unix::fs::symlink(outside.join("secret.csv"), data.join("link.csv")).unwrap();
        let sym_pat = format!("{}/*.csv", data.display());
        let err = expand_local_glob(&sym_pat, Some(&root)).unwrap_err();
        assert!(
            err.message.contains("symlink"),
            "expected jail symlink refusal, got: {}",
            err.message
        );

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&outside);
    }

    #[test]
    fn should_descend_respects_standalone_double_star_and_prefixes() {
        assert!(!should_descend("logs/a**b.parquet", "logs/sub"));
        assert!(!should_descend("logs/year=202*/**/*.parquet", "logs/other"));
        assert!(should_descend(
            "logs/year=202*/**/*.parquet",
            "logs/year=2024"
        ));
        assert!(should_descend(
            "logs/year=202*/**/*.parquet",
            "logs/year=2024/month=01"
        ));
        assert!(should_descend("**/*.parquet", "any/nested"));
        assert!(is_supported_glob_format(F::Sty));
    }

    #[cfg(unix)]
    #[test]
    fn jail_ignores_unrelated_symlinks_rebases_uncleaned_root_and_blocks_sensitive_dirs() {
        let root = mk_tmp("jail_fine");
        let outside = mk_tmp("jail_out");
        let data = root.join("data");
        let git_dir = root.join(".git");
        let ssh_dir = root.join("sub/.ssh");
        fs::create_dir_all(&data).unwrap();
        fs::create_dir_all(&git_dir).unwrap();
        fs::create_dir_all(&ssh_dir).unwrap();
        fs::write(data.join("ok.csv"), "id\n1\n").unwrap();
        fs::write(git_dir.join("secret.csv"), "id\n9\n").unwrap();
        fs::write(ssh_dir.join("key.csv"), "id\n8\n").unwrap();
        fs::write(outside.join("ext.csv"), "id\n7\n").unwrap();

        // Unrelated symlinks (live + dangling) in `data/` must NOT abort `data/*.csv`.
        std::os::unix::fs::symlink(outside.join("ext.csv"), data.join("README.lnk")).unwrap();
        std::os::unix::fs::symlink(outside.join("missing"), data.join("dangling.lnk")).unwrap();

        // Uncleaned `./` jail root rebases cleanly.
        let uncleaned_jail = root.join(".").join("data").join("..");
        let matched = expand_local_glob(
            &format!("{}/data/*.csv", root.display()),
            Some(&uncleaned_jail),
        )
        .unwrap();
        assert_eq!(matched.len(), 1);
        assert!(matched[0].ends_with("/data/ok.csv"), "got: {matched:?}");

        // Top-level `*.csv` does not descend into `.git/`, so it succeeds without error.
        fs::write(root.join("top.csv"), "id\n2\n").unwrap();
        let top = expand_local_glob("*.csv", Some(&root)).unwrap();
        assert_eq!(top.len(), 1);

        // Lexical, wildcard, recursive, and case-variant sensitive components are all rejected.
        for bad in [
            ".git/secret.csv",
            ".git/*.csv",
            ".g?t/*.csv",
            "sub/.ssh/*.csv",
            "**/*.csv",
            ".GIT/secret.csv",
        ] {
            let err = expand_local_glob(bad, Some(&root)).unwrap_err();
            assert!(
                err.message.contains("sensitive"),
                "expected sensitive directory rejection for '{bad}', got: {}",
                err.message
            );
        }

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&outside);
    }

    #[test]
    fn jail_strips_ancestor_host_hive_segments() {
        let base = mk_tmp("host_hive");
        let ws = base.join("host_env=secret").join("ws");
        let part_dir = ws.join("data").join("year=2024");
        fs::create_dir_all(&part_dir).unwrap();
        fs::write(part_dir.join("a.csv"), "id,v\n1,10\n").unwrap();
        fs::write(ws.join("flat.csv"), "id,v\n2,20\n").unwrap();

        let o = CliOptions::default();

        // Glob query inside jailed workspace: in-workspace `year=2024` is exposed, ancestor `host_env` is NOT.
        let sql_glob = "SELECT * FROM 'data/**/*.csv'";
        let (eng, attached) =
            resolve_sql_globs(sql_glob, QueryEngine::new(), &o, Some(&ws)).unwrap();
        assert!(attached);
        let res = eng.query_sql_serial(sql_glob).unwrap();
        assert!(
            res.column_names
                .iter()
                .all(|c| !c.eq_ignore_ascii_case("host_env")),
            "ancestor host_env leaked as Hive column: {:?}",
            res.column_names
        );
        assert_eq!(res.column_names, vec!["id", "v", "year"]);
        assert_eq!(
            res.rows(),
            vec![vec![
                stury::model::columnar::ScalarValue::Int64(1),
                stury::model::columnar::ScalarValue::Int64(10),
                stury::model::columnar::ScalarValue::Int64(2024),
            ]]
        );

        // Single literal file directly inside jailed workspace: must NOT inherit ancestor `host_env`.
        let sql_flat = "SELECT * FROM 'flat.csv'";
        let (eng_flat, attached_flat) =
            resolve_sql_globs(sql_flat, QueryEngine::new(), &o, Some(&ws)).unwrap();
        assert!(attached_flat);
        let res_flat = eng_flat.query_sql_serial(sql_flat).unwrap();
        assert_eq!(res_flat.column_names, vec!["id", "v"]);

        // Single literal file inside an in-workspace partition dir: exposes `year`, never `host_env`.
        let sql_lit = "SELECT * FROM 'data/year=2024/a.csv'";
        let (eng_lit, attached_lit) =
            resolve_sql_globs(sql_lit, QueryEngine::new(), &o, Some(&ws)).unwrap();
        assert!(attached_lit);
        let res_lit = eng_lit.query_sql_serial(sql_lit).unwrap();
        assert_eq!(res_lit.column_names, vec!["id", "v", "year"]);

        let _ = fs::remove_dir_all(&base);
    }
}
