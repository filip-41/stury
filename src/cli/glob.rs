//! Offline local SQL file glob expansion (including bounded `{a,b,c}` brace alternation),
//! parameterized `read_*` table-function resolution, symlink-loop / jail-root security
//! enforcement, cumulative byte caps, cross-file Hive schema widening, and sound pre-open
//! strict 3VL partition & metadata pruning.

#![forbid(unsafe_code)]

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use stury::host::{CancelToken, OwnedReadAt};
use stury::lang::sql::{ColumnDef, TableSchema};
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::model::format::FormatId as F;
use stury::ops::query::hive::{
    HiveSchema, MAX_BRACE_EXPANSIONS, SourceKind, TableExtractError, TableSourceTarget,
    expand_braces, extract_table_source_targets_ex, glob_base_dir, has_glob_meta,
    infer_hive_schema, match_glob, parse_hive_segments, should_keep_partition,
};
use stury::ops::query::table_func::{ReadMode, TableFuncSpec, canonical_tvf_arg_name};
use stury::ops::query::{
    BatchTableSource, FileMetaMode, FileMetaTableSource, QueryEngine, TableSource,
    UnionTableSource, doc_schema, is_reserved_doc_col,
};

use super::args::{CliDupsPolicy, CliOptions};
use super::cancel::{self, check_cancel_tok};
use super::diag::{CliError as E, line_col};
use super::input::{load_proto_read_options, table_source_for_mode};
use super::io::{
    InputCompression, InputSource, canonicalize_no_verbatim, detect_format_from_path_with_comp,
    has_sensitive_component, has_uri_scheme, is_sensitive_dir_component, open_input_from_file,
    open_input_with_compression_and_window, strip_win_verbatim_path,
};
use super::jail::{
    JailError, JailPolicy, JailedWorkspace, has_win_verbatim_or_device_prefix, normalize_lexical,
};

/// Maximum number of local files matched by a single SQL glob pattern or file list.
const MAX_GLOB_FILES: usize = 10_000;
/// Maximum directory recursion depth during glob expansion.
const MAX_GLOB_DEPTH: usize = 32;
/// Maximum total directories visited during glob expansion (guards against symlink diamond DAGs).
const MAX_GLOB_DIRS: usize = 10_000;

/// Result of resolving offline SQL `FROM '<glob>'` and `read_*` table sources.
pub(crate) struct SqlSourcesResolved {
    pub(crate) eng: QueryEngine,
    pub(crate) attached: bool,
    pub(crate) references_primary: bool,
}

fn dedup_os_key(os_path: &Path, jailed: bool) -> PathBuf {
    if jailed {
        os_path.to_path_buf()
    } else {
        canonicalize_no_verbatim(os_path).unwrap_or_else(|_| os_path.to_path_buf())
    }
}

/// Matched local file pairing its OS filesystem path with its sanitized display path.
///
/// Inside a [`JailedWorkspace`], `display_path` is strictly workspace-relative (`/`-normalized)
/// and is used for `_file`, Hive segment parsing, `InputSource.name`, and all error diagnostics.
#[derive(Debug, Clone, PartialEq, Eq)]
struct MatchedFile {
    pub(crate) os_path: PathBuf,
    pub(crate) display_path: String,
}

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
    cfg!(windows) && stury::model::glob::is_ascii_drive_prefix(s)
}

fn sanitize_with_ws(msg: String, jail_ws: Option<&JailedWorkspace>) -> String {
    match jail_ws {
        Some(ws) => ws.sanitize_msg(msg),
        None => msg,
    }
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
    if has_win_verbatim_or_device_prefix(pat) {
        return Err(E::usage(format!(
            "stury: verbatim/device SQL file path '{pat}' is not supported offline"
        )));
    }
    if matches!(
        pat.as_bytes().get(..2),
        Some(b"\\\\" | b"//" | b"\\/" | b"/\\")
    ) {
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

fn map_jail_err(e: JailError, jail_ws: Option<&JailedWorkspace>) -> E {
    let is_usage = e.is_usage();
    let msg = sanitize_with_ws(e.to_string(), jail_ws);
    if is_usage {
        E::usage(format!("stury: SQL file {msg}"))
    } else {
        E::runtime(format!("stury: {msg}"))
    }
}

fn jailed_display_path(os_path: &Path, canon_jail: &Path, label: &str) -> Result<String, E> {
    let clean = strip_win_verbatim_path(os_path);
    let rel = clean.strip_prefix(canon_jail).map_err(|_| {
        E::usage(format!(
            "stury: SQL file path '{label}' escapes workspace root"
        ))
    })?;
    Ok(rel.to_string_lossy().replace('\\', "/"))
}

struct WalkCtx<'a> {
    base_prefix_display: String,
    rel_patterns: &'a [String],
    label: &'a str,
    jail: Option<&'a JailedWorkspace>,
    active_dirs: BTreeSet<DirId>,
    active_canon: BTreeSet<PathBuf>,
    visited_dirs: &'a mut usize,
    seen_os: &'a mut BTreeSet<PathBuf>,
    matched: &'a mut Vec<MatchedFile>,
    cancel_tok: &'a dyn CancelToken,
}

fn check_jailed_sensitive_pattern(
    pattern: &str,
    raw_jail: Option<&Path>,
    jail_ws: &JailedWorkspace,
) -> Result<(), E> {
    let canon_jail = jail_ws.canon_root();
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
        let label = jail_ws.sanitize_msg(pattern.to_owned());
        return Err(E::usage(format!(
            "stury: SQL file path '{label}' references a blocked sensitive directory"
        )));
    }
    Ok(())
}

fn format_display_path(base_prefix: &str, rel: &Path) -> String {
    let rel_s = rel.to_string_lossy().replace('\\', "/");
    if base_prefix == "." || base_prefix.is_empty() {
        rel_s
    } else if base_prefix.ends_with('/') {
        format!("{base_prefix}{rel_s}")
    } else {
        format!("{base_prefix}/{rel_s}")
    }
}

fn check_jail_entry(ctx: &WalkCtx<'_>, fname: &str, is_symlink: bool) -> Result<(), E> {
    if ctx.jail.is_some() {
        if is_sensitive_dir_component(fname) {
            return Err(E::usage(format!(
                "stury: SQL glob '{}' references a blocked sensitive directory",
                ctx.label
            )));
        }
        if is_symlink {
            return Err(E::usage(format!(
                "stury: SQL glob '{}' refuses symlink inside jailed workspace",
                ctx.label
            )));
        }
    }
    Ok(())
}

fn ensure_regular_file(path: &Path, display_label: &str, jailed: bool) -> Result<(), E> {
    let meta = if jailed {
        let lmeta = fs::symlink_metadata(path).map_err(|e| E::rt_at(display_label, e))?;
        if lmeta.file_type().is_symlink() {
            return Err(E::usage(format!(
                "stury: SQL file path '{display_label}' refuses symlink inside jailed workspace"
            )));
        }
        lmeta
    } else {
        fs::metadata(path).map_err(|e| E::rt_at(display_label, e))?
    };
    if !meta.is_file() {
        let mut err = E::usage(format!(
            "stury: SQL file path '{display_label}' is not a regular file"
        ));
        if !jailed && super::db::is_dbsty_dir(&path.to_string_lossy()) {
            err = err.with_hint(format!(
                "pass '{display_label}' as a positional argument to attach .dbsty/ tables"
            ));
        }
        return Err(err);
    }
    Ok(())
}

fn walk_dir(ctx: &mut WalkCtx<'_>, dir: &Path, rel: &Path, depth: usize) -> Result<(), E> {
    check_cancel_tok(ctx.cancel_tok)?;
    if depth > MAX_GLOB_DEPTH {
        return Err(E::runtime(format!(
            "stury: SQL glob '{}' exceeded maximum directory depth ({MAX_GLOB_DEPTH})",
            ctx.label
        )));
    }
    let sym_meta = match fs::symlink_metadata(dir) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(E::rt_at(ctx.label, e)),
    };
    if sym_meta.file_type().is_symlink() && ctx.jail.is_some() {
        return Err(E::usage(format!(
            "stury: SQL glob '{}' refuses symlink inside jailed workspace",
            ctx.label
        )));
    }
    let real_meta = match fs::metadata(dir) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(E::rt_at(ctx.label, e)),
    };
    if !real_meta.is_dir() {
        return Ok(());
    }
    *ctx.visited_dirs = ctx.visited_dirs.saturating_add(1);
    if *ctx.visited_dirs > MAX_GLOB_DIRS {
        return Err(E::runtime(format!(
            "stury: SQL glob '{}' exceeded maximum visited directories ({MAX_GLOB_DIRS})",
            ctx.label
        )));
    }
    let canon = canonicalize_no_verbatim(dir).map_err(|e| E::rt_at(ctx.label, e))?;
    if let Some(jail) = ctx.jail {
        jail.check_sensitive_rel(&canon, ctx.label)
            .map_err(|e| map_jail_err(e, Some(jail)))?;
    }
    let dir_label = || {
        if let Some(jail) = ctx.jail {
            jailed_display_path(&canon, jail.canon_root(), ctx.label)
                .unwrap_or_else(|_| ctx.label.to_owned())
        } else {
            dir.display().to_string()
        }
    };
    let did = dir_id_from_meta(&real_meta, &canon);
    #[cfg(unix)]
    let inserted = ctx.active_dirs.insert(did);
    #[cfg(not(unix))]
    let inserted = ctx.active_dirs.insert(did.clone());
    if !inserted {
        return Err(E::usage(format!(
            "stury: SQL glob '{}' encountered symlink directory loop at '{}'",
            ctx.label,
            dir_label()
        )));
    }
    if !ctx.active_canon.insert(canon.clone()) {
        ctx.active_dirs.remove(&did);
        return Err(E::usage(format!(
            "stury: SQL glob '{}' encountered symlink directory loop at '{}'",
            ctx.label,
            dir_label()
        )));
    }

    let mut entries: Vec<(String, PathBuf)> = Vec::new();
    let rd = fs::read_dir(dir).map_err(|e| E::rt_at(ctx.label, e))?;
    for (idx, entry) in rd.enumerate() {
        if (idx & 255) == 0 {
            check_cancel_tok(ctx.cancel_tok)?;
        }
        let entry = entry.map_err(|e| E::rt_at(ctx.label, e))?;
        let fname = entry.file_name().to_string_lossy().into_owned();
        entries.push((fname, entry.path()));
    }
    stury::model::sort_by_cold(&mut entries, &mut |a, b| a.0.cmp(&b.0));

    let walk_res = (|| -> Result<(), E> {
        for (fname, path) in entries {
            check_cancel_tok(ctx.cancel_tok)?;
            let lmeta = match fs::symlink_metadata(&path) {
                Ok(m) => m,
                Err(_) => continue,
            };
            let child_rel = rel.join(&fname);
            let rel_str = child_rel.to_string_lossy().replace('\\', "/");
            let disp = format_display_path(&ctx.base_prefix_display, &child_rel);
            let is_symlink = lmeta.file_type().is_symlink();
            let matches_any = ctx.rel_patterns.iter().any(|p| match_glob(p, &rel_str));
            let descends_any = ctx.rel_patterns.iter().any(|p| should_descend(p, &rel_str));
            if ctx.jail.is_some() && is_symlink {
                if matches_any || descends_any {
                    return Err(E::usage(format!(
                        "stury: SQL glob '{}' refuses symlink inside jailed workspace",
                        ctx.label
                    )));
                }
                continue;
            }
            let is_dir = if is_symlink {
                match fs::metadata(&path) {
                    Ok(m) => m.is_dir(),
                    Err(_) => continue,
                }
            } else {
                lmeta.is_dir()
            };
            if is_dir {
                if descends_any {
                    check_jail_entry(ctx, &fname, is_symlink)?;
                    walk_dir(ctx, &path, &child_rel, depth + 1)?;
                }
            } else if matches_any {
                check_jail_entry(ctx, &fname, is_symlink)?;
                let fmeta = match fs::metadata(&path) {
                    Ok(m) => m,
                    Err(_) => continue,
                };
                if !fmeta.is_file() {
                    continue;
                }
                let (os_path, display_path) = if let Some(jail) = ctx.jail {
                    let fcanon =
                        canonicalize_no_verbatim(&path).map_err(|e| E::rt_at(ctx.label, e))?;
                    jail.check_sensitive_rel(&fcanon, ctx.label)
                        .map_err(|e| map_jail_err(e, Some(jail)))?;
                    let rel_disp = jailed_display_path(&fcanon, jail.canon_root(), ctx.label)?;
                    (fcanon, rel_disp)
                } else {
                    (path, disp)
                };
                let dedup_key = dedup_os_key(&os_path, ctx.jail.is_some());
                if ctx.seen_os.insert(dedup_key) {
                    if ctx.matched.len() >= MAX_GLOB_FILES {
                        return Err(E::runtime(format!(
                            "stury: SQL glob '{}' matched more than {MAX_GLOB_FILES} files",
                            ctx.label
                        )));
                    }
                    ctx.matched.push(MatchedFile {
                        os_path,
                        display_path,
                    });
                }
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
    let prefix = pat_segs[..dir_segs.len()].join("/");
    let dir_norm = dir_segs.join("/");
    match_glob(&prefix, &dir_norm)
}

struct JailCtx {
    raw: Option<PathBuf>,
    ws: Option<JailedWorkspace>,
}

fn resolve_jail_context(jail_root: Option<&Path>) -> Result<JailCtx, E> {
    match jail_root {
        Some(jr) => {
            let cwd = std::env::current_dir().map_err(|e| E::rt_at("<workspace>", e))?;
            let clean_raw = normalize_lexical(&cwd, jr);
            let canon = canonicalize_no_verbatim(jr).map_err(|e| E::rt_at("<workspace>", e))?;
            if !canon.is_dir() {
                return Err(E::usage(
                    "stury: jail root '<workspace>' is not a directory",
                ));
            }
            let ws = JailedWorkspace::from_canon_and_raw(canon, Some(clean_raw.clone()));
            Ok(JailCtx {
                raw: Some(clean_raw),
                ws: Some(ws),
            })
        }
        None => Ok(JailCtx {
            raw: None,
            ws: None,
        }),
    }
}

fn resolve_literal_branch(
    branch: &str,
    jail_ws: Option<&JailedWorkspace>,
    ignore_not_found: bool,
) -> Result<Option<MatchedFile>, E> {
    if let Some(ws) = jail_ws {
        match ws.resolve_existing(branch, JailPolicy::STRICT) {
            Ok(canon) => {
                let display_path = jailed_display_path(&canon, ws.canon_root(), branch)?;
                ensure_regular_file(&canon, &display_path, true)?;
                Ok(Some(MatchedFile {
                    os_path: canon,
                    display_path,
                }))
            }
            Err(JailError::NotFound(_)) if ignore_not_found => Ok(None),
            Err(e) => Err(map_jail_err(e, Some(ws))),
        }
    } else {
        let p = Path::new(branch);
        if ignore_not_found
            && let Err(e) = fs::metadata(p)
            && e.kind() == std::io::ErrorKind::NotFound
        {
            return Ok(None);
        }
        ensure_regular_file(p, branch, false)?;
        Ok(Some(MatchedFile {
            os_path: p.to_path_buf(),
            display_path: branch.replace('\\', "/"),
        }))
    }
}

struct WalkGroup {
    base_path: PathBuf,
    base_prefix_display: String,
    rel_patterns: Vec<String>,
    label: String,
}

fn expand_patterns_with_jail(
    patterns: &[String],
    raw_jail: Option<&Path>,
    jail_ws: Option<&JailedWorkspace>,
    cancel_tok: &dyn CancelToken,
) -> Result<Vec<MatchedFile>, E> {
    cancel::check_cancel_tok(cancel_tok)?;
    let mut remaining_budget = MAX_BRACE_EXPANSIONS;
    let mut expanded_items: Vec<(String, Vec<String>)> = Vec::with_capacity(patterns.len());
    for raw_pat in patterns {
        validate_offline_pattern(raw_pat)?;
        if remaining_budget == 0 {
            return Err(E::usage(format!(
                "stury: SQL file pattern list exceeds maximum of {MAX_BRACE_EXPANSIONS} expanded patterns"
            )));
        }
        let branches = expand_braces(raw_pat, remaining_budget)
            .map_err(|e| E::usage(format!("stury: {e}")))?;
        remaining_budget = remaining_budget.saturating_sub(branches.len());
        // Validate expanded branches before any filesystem access.
        let need_branch_validate = branches.len() > 1;
        for b in &branches {
            if need_branch_validate {
                validate_offline_pattern(b)?;
            }
            if let Some(ws) = jail_ws {
                check_jailed_sensitive_pattern(b, raw_jail, ws)?;
            }
        }
        expanded_items.push((raw_pat.clone(), branches));
    }

    let mut seen_os: BTreeSet<PathBuf> = BTreeSet::new();
    let mut matched: Vec<MatchedFile> = Vec::new();
    let mut walk_groups: BTreeMap<PathBuf, WalkGroup> = BTreeMap::new();

    for (raw_pat, branches) in &expanded_items {
        cancel::check_cancel_tok(cancel_tok)?;
        let is_brace_group = branches.len() > 1;
        let has_wildcard_in_item = branches.iter().any(|b| has_glob_meta(b));
        let mut item_literal_hits = 0usize;

        for branch in branches {
            if !has_glob_meta(branch) {
                // Single-pattern brace alternatives ignore `NotFound` on individual literal
                // branches (failing only if the item's combined match set is empty), while
                // explicit non-brace list entries keep strict `NotFound` per item.
                if let Some(mf) = resolve_literal_branch(branch, jail_ws, is_brace_group)? {
                    item_literal_hits += 1;
                    let dedup_key = dedup_os_key(&mf.os_path, jail_ws.is_some());
                    if seen_os.insert(dedup_key) {
                        if matched.len() >= MAX_GLOB_FILES {
                            return Err(E::runtime(format!(
                                "stury: SQL glob '{}' matched more than {MAX_GLOB_FILES} files",
                                sanitize_with_ws(raw_pat.clone(), jail_ws)
                            )));
                        }
                        matched.push(mf);
                    }
                }
                continue;
            }

            let (base_str, rel_glob) = glob_base_dir(branch);
            let sanitized_label = sanitize_with_ws(raw_pat.clone(), jail_ws);
            if jail_ws.is_some() && has_sensitive_component(Path::new(&rel_glob)) {
                return Err(E::usage(format!(
                    "stury: SQL file path '{sanitized_label}' references a blocked sensitive directory"
                )));
            }
            let (base_path, base_prefix_display) = if let Some(ws) = jail_ws {
                let cand = ws
                    .resolve_lexical(&base_str, JailPolicy::STRICT)
                    .map_err(|e| map_jail_err(e, Some(ws)))?;
                ws.check_components_no_escape(&cand, &sanitized_label, JailPolicy::STRICT)
                    .map_err(|e| map_jail_err(e, Some(ws)))?;
                let rel_base = jailed_display_path(&cand, ws.canon_root(), &sanitized_label)?;
                let base_disp = if rel_base.is_empty() {
                    String::from(".")
                } else {
                    rel_base
                };
                (cand, base_disp)
            } else {
                (PathBuf::from(&base_str), base_str)
            };

            let group_key = dedup_os_key(&base_path, jail_ws.is_some());
            let entry = walk_groups.entry(group_key).or_insert_with(|| WalkGroup {
                base_path,
                base_prefix_display,
                rel_patterns: Vec::new(),
                label: sanitized_label,
            });
            if !entry.rel_patterns.contains(&rel_glob) {
                entry.rel_patterns.push(rel_glob);
            }
        }

        // If a brace-expanded item contained ONLY literal branches and none existed, fail now.
        if is_brace_group && !has_wildcard_in_item && item_literal_hits == 0 {
            return Err(E::runtime(format!(
                "stury: no local files matched SQL pattern '{}'",
                sanitize_with_ws(raw_pat.clone(), jail_ws)
            )));
        }
    }

    let mut visited_dirs = 0usize;
    for group in walk_groups.values() {
        let mut ctx = WalkCtx {
            base_prefix_display: group.base_prefix_display.clone(),
            rel_patterns: &group.rel_patterns,
            label: &group.label,
            jail: jail_ws,
            active_dirs: BTreeSet::new(),
            active_canon: BTreeSet::new(),
            visited_dirs: &mut visited_dirs,
            seen_os: &mut seen_os,
            matched: &mut matched,
            cancel_tok,
        };
        walk_dir(&mut ctx, &group.base_path, Path::new(""), 0)?;
    }

    matched.sort_by(|a, b| {
        a.display_path
            .cmp(&b.display_path)
            .then_with(|| a.os_path.cmp(&b.os_path))
    });
    Ok(matched)
}

pub(crate) fn expand_local_glob(pattern: &str, jail_root: Option<&Path>) -> Result<Vec<String>, E> {
    let jctx = resolve_jail_context(jail_root)?;
    let matched = expand_patterns_with_jail(
        &[pattern.to_owned()],
        jctx.raw.as_deref(),
        jctx.ws.as_ref(),
        cancel::token(),
    )?;
    Ok(matched.into_iter().map(|m| m.display_path).collect())
}

struct TargetPlan {
    patterns: Vec<String>,
    display_label: String,
    mode: ReadMode,
    explicit_fmt: Option<F>,
    is_sheet_generic: bool,
    show_file: bool,
    show_format: bool,
    union_by_name: bool,
    hive_partitioning: bool,
    comp: InputCompression,
    multi_doc: bool,
    preloaded_proto: Option<stury::ProtoReadOptions>,
    sub_opts: CliOptions,
}

fn build_target_plan(
    sql: &str,
    target: &TableSourceTarget,
    o: &CliOptions,
    jail_ws: Option<&JailedWorkspace>,
    budget: &mut Option<ByteBudget>,
    cancel_tok: &dyn CancelToken,
) -> Result<TargetPlan, E> {
    check_cancel_tok(cancel_tok)?;
    match &target.kind {
        SourceKind::LiteralGlob(pat) => {
            let mut sub_opts = o.clone();
            if jail_ws.is_some() {
                sub_opts.xinclude = false;
                sub_opts.xinclude_base = None;
            }
            let display_label = sanitize_with_ws(pat.clone(), jail_ws);
            Ok(TargetPlan {
                patterns: vec![pat.clone()],
                display_label,
                mode: ReadMode::Rows,
                explicit_fmt: o.from,
                is_sheet_generic: false,
                show_file: o.with_filename,
                show_format: false,
                union_by_name: o.null_missing_columns,
                hive_partitioning: true,
                comp: InputCompression::Auto,
                multi_doc: true,
                preloaded_proto: None,
                sub_opts,
            })
        }
        SourceKind::TableFunc {
            name,
            positional,
            named,
            offset,
        } => {
            let spec = TableFuncSpec::parse(name, positional, named, *offset).map_err(|se| {
                let off = se.offset;
                let (l, c) = line_col(sql.as_bytes(), off);
                E::compile(
                    format!("stury: sql error at {l}:{c}: {se}"),
                    Some(sql),
                    Some(off),
                )
            })?;

            #[cfg(not(feature = "cst"))]
            if spec.expand_env {
                return Err(E::usage(
                    "stury: read_dotenv(..., expand_env = true) requires the 'cst' feature",
                ));
            }

            let explicit_filename = named
                .iter()
                .any(|(k, _)| canonical_tvf_arg_name(name, k) == "filename");
            let explicit_union = named
                .iter()
                .any(|(k, _)| canonical_tvf_arg_name(name, k) == "union_by_name");
            let show_file = if explicit_filename {
                spec.filename
            } else if spec.is_read_docs {
                true
            } else {
                o.with_filename
            };
            let show_format = spec.format_col;
            let union_by_name = if explicit_union {
                spec.union_by_name
            } else {
                o.null_missing_columns
            };

            let mut sub_opts = o.clone();
            // `--from` precedence: `read_<fmt>` / `format = '...'` > per-file detection for
            // `read_file`/`read_docs`; outer CLI `--from` NEVER overrides a `read_*` call.
            sub_opts.from = spec.format;
            sub_opts.null_missing_columns = union_by_name;
            // Reset format-scoped and quarantine options so outer CLI flags do not bleed into TVFs.
            sub_opts.delimiter = spec.delimiter;
            sub_opts.quote = spec.quote;
            sub_opts.header = spec.header;
            sub_opts.all_strings = spec.all_strings.unwrap_or(false);
            sub_opts.comment = spec.comment;
            sub_opts.ragged = spec.ragged.unwrap_or(false);
            sub_opts.md_view = spec
                .md_view
                .and_then(stury::formats::markdown::MarkdownView::from_u8);
            sub_opts.sheet = spec.sheet.clone();
            sub_opts.all_sheets = spec.all_sheets;
            sub_opts.eval_formulas = spec.eval_formulas.unwrap_or(false);
            sub_opts.header_row = None;
            sub_opts.values_only = false;
            sub_opts.fill_merged = false;
            sub_opts.skip_hidden_sheets = false;
            sub_opts.skip_hidden_rows = false;
            sub_opts.skip_hidden_cols = false;
            sub_opts.logfmt_mode = None;
            sub_opts.dups = CliDupsPolicy::Default;
            sub_opts.xml_arrays.clear();
            sub_opts.xml_mixed = None;
            sub_opts.xml_with_attrs = false;
            sub_opts.quarantine = None;
            sub_opts.skip_bad = false;
            sub_opts.max_bad_rows = None;
            sub_opts.max_bad_ratio = None;
            sub_opts.yaml_schema = spec
                .yaml_schema
                .map(stury::formats::yaml::YamlSchema::from_u8);
            sub_opts.expand_env = spec.expand_env;
            sub_opts.proto_message = spec.message.clone();
            sub_opts.proto_file = None;

            // Pre-load & parse `.proto` bundle ONCE per TargetPlan (charging root + imports against ByteBudget).
            let preloaded_proto = if let Some(ref proto_path) = spec.proto {
                let proto_cap = match budget.as_ref() {
                    Some(b) => {
                        let bcap = usize::try_from(b.remaining_bytes.min(b.max_file_bytes))
                            .unwrap_or(usize::MAX);
                        Some(sub_opts.max_memory.map_or(bcap, |m| m.min(bcap)))
                    }
                    None => sub_opts.max_memory,
                };
                let (po, total_bytes) = load_proto_read_options(
                    proto_path,
                    spec.message.clone(),
                    proto_cap,
                    jail_ws,
                    cancel_tok,
                )?;
                if let Some(b) = budget.as_mut() {
                    let label = sanitize_with_ws(proto_path.clone(), jail_ws);
                    b.charge(total_bytes as u64, "proto schema", &label)?;
                }
                Some(po)
            } else {
                None
            };

            if jail_ws.is_some() {
                sub_opts.xinclude = false;
                sub_opts.xinclude_base = None;
            }

            let display_label = if spec.patterns.len() == 1 {
                sanitize_with_ws(spec.patterns[0].clone(), jail_ws)
            } else {
                format!("{}(...)", spec.func_name)
            };

            Ok(TargetPlan {
                patterns: spec.patterns,
                display_label,
                mode: spec.mode,
                explicit_fmt: spec.format,
                is_sheet_generic: spec.is_sheet_generic,
                show_file,
                show_format,
                union_by_name,
                hive_partitioning: spec.hive_partitioning,
                comp: InputCompression::from(spec.compression),
                multi_doc: spec.multi_doc,
                preloaded_proto,
                sub_opts,
            })
        }
        _ => Err(E::usage("stury: unsupported SQL table source kind")),
    }
}

struct ByteBudget {
    max_file_bytes: u64,
    remaining_bytes: u64,
}

impl ByteBudget {
    fn remaining_cap(&self, existing: Option<usize>) -> usize {
        let cap =
            usize::try_from(self.remaining_bytes.min(self.max_file_bytes)).unwrap_or(usize::MAX);
        existing.map_or(cap, |m| m.min(cap))
    }

    fn check(&self, bytes: u64, kind: &str, label: &str) -> Result<(), E> {
        if bytes > self.max_file_bytes {
            return Err(E::runtime(format!(
                "stury: {kind} '{label}' exceeds max file size ({} bytes)",
                self.max_file_bytes
            )));
        }
        if bytes > self.remaining_bytes {
            return Err(E::runtime(format!(
                "stury: {kind} '{label}' exceeds cumulative byte limit ({} bytes)",
                self.max_file_bytes
            )));
        }
        Ok(())
    }

    fn charge(&mut self, bytes: u64, kind: &str, label: &str) -> Result<(), E> {
        self.check(bytes, kind, label)?;
        self.remaining_bytes -= bytes;
        Ok(())
    }
}

fn open_matched_file(
    mf: &MatchedFile,
    plan: &TargetPlan,
    jail_ws: Option<&JailedWorkspace>,
    budget: &mut Option<ByteBudget>,
    cancel_tok: &dyn CancelToken,
) -> Result<(Arc<dyn TableSource>, F), E> {
    cancel::check_cancel_tok(cancel_tok)?;
    let mut file_opts = plan.sub_opts.clone();
    // Use the outer per-file cap (not shrinking `remaining_bytes`) for Zstd window sizing so
    // later legitimate `.zst` files in a multi-file glob do not fail `window_log_max`, while
    // `file_opts.max_memory` keeps `LimitedRead` strictly bounded by `remaining_bytes`.
    let zstd_window_cap = match budget.as_ref() {
        Some(b) => {
            let max_f = usize::try_from(b.max_file_bytes).unwrap_or(usize::MAX);
            Some(file_opts.max_memory.map_or(max_f, |m| m.min(max_f)))
        }
        None => file_opts.max_memory,
    };
    if let Some(b) = budget.as_ref() {
        file_opts.max_memory = Some(b.remaining_cap(file_opts.max_memory));
    }

    let mut src = if let Some(ws) = jail_ws {
        let (file, post_meta) = ws
            .open_resolved_regular(&mf.os_path, &mf.display_path)
            .map_err(|e| map_jail_err(e, Some(ws)))?;
        if let Some(b) = budget.as_ref() {
            b.check(post_meta.len(), "SQL file", &mf.display_path)?;
        }
        open_input_from_file(
            file,
            mf.display_path.clone(),
            &file_opts,
            plan.comp,
            zstd_window_cap,
        )?
    } else {
        let os_str = mf.os_path.to_string_lossy();
        let safe_path = if os_str == "-" {
            "./-"
        } else {
            os_str.as_ref()
        };
        open_input_with_compression_and_window(
            Some(safe_path),
            &file_opts,
            plan.comp,
            zstd_window_cap,
        )?
    };

    let mut charged_raw: u64 = 0;
    if let Some(b) = budget.as_mut() {
        match src {
            InputSource::Random { len, .. } => {
                b.charge(len, "SQL file", &mf.display_path)?;
                charged_raw = len;
            }
            InputSource::Stream { .. } => {
                let comp_kind = src.compression();
                let sniff = src.sniff_info().cloned();
                let cap = b.remaining_cap(None);
                let bytes = src.read_all_bounded_with_cancel(Some(cap), cancel_tok)?;
                let n = bytes.len() as u64;
                b.charge(n, "SQL file", &mf.display_path)?;
                charged_raw = n;
                src = InputSource::Random {
                    reader: Arc::new(OwnedReadAt::from_vec(bytes)),
                    name: mf.display_path.clone(),
                    len: n,
                    compression: comp_kind,
                    sniff,
                };
            }
        }
    }

    let Some(fmt) = src.try_detect_format(
        plan.explicit_fmt,
        Some(&mf.display_path),
        plan.comp.strip_comp_ext(),
    ) else {
        return Err(E::usage(format!(
            "stury: could not detect format for SQL file '{}'",
            mf.display_path
        ))
        .with_hint(
            "specify format = '...' (e.g. read_file(..., format = 'json')) or narrow the glob pattern",
        ));
    };

    if plan.is_sheet_generic && !matches!(fmt, F::Xlsx | F::Ods) {
        return Err(E::usage(format!(
            "stury: read_sheet: file '{}' has format '{}', expected spreadsheet (.xlsx/.xlsm/.ods)",
            mf.display_path,
            fmt.name()
        )));
    }

    let tbl = table_source_for_mode(
        src,
        fmt,
        &file_opts,
        plan.mode,
        plan.multi_doc,
        jail_ws,
        plan.preloaded_proto.as_ref(),
        cancel_tok,
    )?;

    // Account for actual materialized batch footprint (e.g. compressed .xlsx/.ods expanding into
    // large in-memory batches) so many small spreadsheets cannot bypass `ByteBudget`.
    if let Some(b) = budget.as_mut() {
        let mat_bytes = tbl.estimated_memory_bytes() as u64;
        if mat_bytes > charged_raw {
            if mat_bytes > b.max_file_bytes {
                return Err(E::runtime(format!(
                    "stury: file '{}' materialized size ({mat_bytes} bytes) exceeds max file size ({} bytes)",
                    mf.display_path, b.max_file_bytes
                )));
            }
            b.charge(mat_bytes - charged_raw, "SQL file", &mf.display_path)?;
        }
    }

    Ok((tbl, fmt))
}

#[allow(clippy::too_many_arguments)]
fn build_target_source(
    sql: &str,
    target: &TableSourceTarget,
    o: &CliOptions,
    raw_jail: Option<&Path>,
    jail_ws: Option<&JailedWorkspace>,
    budget: &mut Option<ByteBudget>,
    cancel_tok: &dyn CancelToken,
) -> Result<Arc<dyn TableSource>, E> {
    let plan = build_target_plan(sql, target, o, jail_ws, budget, cancel_tok)?;
    let matched = expand_patterns_with_jail(&plan.patterns, raw_jail, jail_ws, cancel_tok)?;
    if matched.is_empty() {
        return Err(E::runtime(format!(
            "stury: no local files matched SQL pattern '{}'",
            plan.display_label
        )));
    }

    // Parse Hive `key=value` directory segments from `display_path` (which is already
    // `canon_jail`-stripped when jailed, preventing ancestor host directory leaks).
    let hive_schema: HiveSchema = if plan.hive_partitioning {
        let all_segs: Vec<Vec<(String, Option<String>)>> = matched
            .iter()
            .map(|mf| parse_hive_segments(&mf.display_path))
            .collect();
        infer_hive_schema(&all_segs)
    } else {
        infer_hive_schema(&[])
    };

    // In `mode = 'doc'`, reject any Hive segment colliding with reserved columns upfront.
    if plan.mode == ReadMode::Doc && plan.hive_partitioning {
        for (hname, _) in &hive_schema.columns {
            if is_reserved_doc_col(hname) {
                return Err(E::runtime(format!(
                    "stury: Hive partition column '{hname}' collides with reserved document-mode column (pass hive_partitioning = false to disable Hive partitioning)"
                )));
            }
        }
    }

    let mut prune_cols = hive_schema.lower_col_set();
    if plan.mode == ReadMode::Doc {
        prune_cols.insert(String::from("_file"));
        prune_cols.insert(String::from("_format"));
    }

    let kept_indices: Vec<usize> = if target.single_table_prunable
        && !target.where_conjuncts.is_empty()
        && !prune_cols.is_empty()
    {
        (0..matched.len())
            .filter(|&i| {
                let mut row = if plan.hive_partitioning && !hive_schema.columns.is_empty() {
                    hive_schema.row_map(i)
                } else {
                    BTreeMap::new()
                };
                if plan.mode == ReadMode::Doc {
                    row.insert(
                        String::from("_file"),
                        ScalarValue::Utf8(matched[i].display_path.clone()),
                    );
                    // Only populate `_format` pre-open when statically known from `spec.format`
                    // or path extension; omit for extensionless / `.log` files so `eval_part_expr`
                    // yields `TriBool::Indeterminate` instead of falsely pruning them.
                    if let Some(static_fmt) = plan.explicit_fmt.or_else(|| {
                        detect_format_from_path_with_comp(
                            Some(&matched[i].display_path),
                            plan.comp.strip_comp_ext(),
                        )
                    }) {
                        row.insert(
                            String::from("_format"),
                            ScalarValue::Utf8(static_fmt.name().to_owned()),
                        );
                    }
                }
                should_keep_partition(
                    &target.where_conjuncts,
                    target.alias.as_deref(),
                    &prune_cols,
                    &row,
                )
            })
            .collect()
    } else {
        (0..matched.len()).collect()
    };

    // Empty-after-pruning handling.
    if kept_indices.is_empty() {
        if plan.mode == ReadMode::Doc {
            // Fixed document-mode schema: construct directly without opening any file.
            let mut cols = doc_schema(plan.show_file, plan.show_format).columns;
            for (hname, hty) in &hive_schema.columns {
                cols.push(ColumnDef::new(hname.clone(), hty.clone()));
            }
            return Ok(Arc::new(BatchTableSource::new(
                TableSchema { columns: cols },
                Vec::new(),
            )));
        }

        // Row mode: probe schema from the first readable matched file.
        let mut first_err: Option<E> = None;
        let mut probe_src: Option<Arc<dyn TableSource>> = None;
        for mf in &matched {
            check_cancel_tok(cancel_tok)?;
            match open_matched_file(mf, &plan, jail_ws, budget, cancel_tok) {
                Ok((src, _)) => {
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
                    plan.display_label
                ))
            }));
        };
        let mut schema = probe_src.table_schema();
        if !schema
            .columns
            .iter()
            .any(|c| c.name.eq_ignore_ascii_case("_file"))
        {
            schema.columns.push(ColumnDef {
                name: String::from("_file"),
                logical_type: LogicalType::Utf8,
                hidden: !plan.show_file,
            });
        }
        if !schema
            .columns
            .iter()
            .any(|c| c.name.eq_ignore_ascii_case("_format"))
        {
            schema.columns.push(ColumnDef {
                name: String::from("_format"),
                logical_type: LogicalType::Utf8,
                hidden: !plan.show_format,
            });
        }
        for (hname, hty) in &hive_schema.columns {
            if let Some(col) = schema
                .columns
                .iter_mut()
                .find(|c| c.name.eq_ignore_ascii_case(hname))
            {
                col.logical_type = hty.clone();
                col.hidden = false;
            } else {
                schema
                    .columns
                    .push(ColumnDef::new(hname.clone(), hty.clone()));
            }
        }
        return Ok(Arc::new(BatchTableSource::new(schema, Vec::new())));
    }

    let meta_first = plan.mode == ReadMode::Doc;

    // Single-file without Hive columns: wrap in `FileMetaTableSource` to preserve `table_stats`,
    // `open_source_with_hint`, `RowLookup`, and zero-overhead passthrough.
    if kept_indices.len() == 1 && hive_schema.columns.is_empty() {
        let mf = &matched[kept_indices[0]];
        let (tbl, fmt) = open_matched_file(mf, &plan, jail_ws, budget, cancel_tok)?;
        return Ok(Arc::new(FileMetaTableSource::new(
            mf.display_path.clone(),
            fmt.name(),
            tbl,
            plan.show_file,
            plan.show_format,
            meta_first,
        )));
    }

    let mut sources: Vec<(String, &'static str, Arc<dyn TableSource>)> =
        Vec::with_capacity(kept_indices.len());
    for &idx in &kept_indices {
        cancel::check_cancel_tok(cancel_tok)?;
        let mf = &matched[idx];
        let (tbl, fmt) = open_matched_file(mf, &plan, jail_ws, budget, cancel_tok)?;
        sources.push((mf.display_path.clone(), fmt.name(), tbl));
    }

    let mut union = UnionTableSource::new_with_meta(
        sources,
        FileMetaMode::attach(plan.show_file, plan.show_format, meta_first),
        plan.union_by_name,
    )
    .map_err(|e| E::rt(sanitize_with_ws(e.to_string(), jail_ws)))?;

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
        union = union
            .with_hive_columns_checked(hive_cols, plan.mode == ReadMode::Doc)
            .map_err(|e| E::rt(sanitize_with_ws(e.to_string(), jail_ws)))?;
    }
    Ok(Arc::new(union))
}

/// Discovers string-literal `FROM '<glob>'` and `read_*` table-function targets in `sql`,
/// expands them offline (with bounded brace alternation, jail enforcement, byte caps, Hive
/// discovery, and sound pre-open pruning), and registers them on `eng`.
///
/// Syntax errors are deferred so `eng.compile_sql(sql)` produces the canonical syntax
/// diagnostic; unbound `$param` and semantic table-function argument errors are returned
/// immediately (never falling through to stdin probing).
pub(crate) fn resolve_sql_sources(
    sql: &str,
    mut eng: QueryEngine,
    o: &CliOptions,
    jail_root: Option<&Path>,
    max_total_bytes: Option<usize>,
    cancel_tok: &dyn CancelToken,
) -> Result<SqlSourcesResolved, E> {
    cancel::check_cancel_tok(cancel_tok)?;
    let extracted = match extract_table_source_targets_ex(sql, eng.params()) {
        Ok(t) => t,
        Err(TableExtractError::Syntax(_)) => {
            return Ok(SqlSourcesResolved {
                eng,
                attached: false,
                references_primary: false,
            });
        }
        Err(TableExtractError::MissingParam { name, offset }) => {
            let (l, c) = line_col(sql.as_bytes(), offset);
            return Err(E::compile(
                format!("stury: sql error at {l}:{c}: missing query parameter binding: '${name}'"),
                Some(sql),
                Some(offset),
            )
            .with_hint(format!(
                "bind '${name}' with --arg {name} VALUE or --argjson {name} JSON"
            )));
        }
        Err(TableExtractError::Semantic(se)) => {
            let off = se.offset;
            let (l, c) = line_col(sql.as_bytes(), off);
            return Err(E::compile(
                format!("stury: sql error at {l}:{c}: {se}"),
                Some(sql),
                Some(off),
            ));
        }
        Err(other) => {
            return Err(E::compile(
                format!("stury: sql error: {other}"),
                Some(sql),
                None,
            ));
        }
    };
    if extracted.targets.is_empty() {
        return Ok(SqlSourcesResolved {
            eng,
            attached: false,
            references_primary: extracted.references_primary,
        });
    }

    let jctx = resolve_jail_context(jail_root)?;
    let mut budget = max_total_bytes.map(|n| ByteBudget {
        max_file_bytes: n as u64,
        remaining_bytes: n as u64,
    });

    for target in &extracted.targets {
        let src = build_target_source(
            sql,
            target,
            o,
            jctx.raw.as_deref(),
            jctx.ws.as_ref(),
            &mut budget,
            cancel_tok,
        )?;
        eng = eng.with_table(&target.catalog_key, src);
    }
    Ok(SqlSourcesResolved {
        eng,
        attached: true,
        references_primary: extracted.references_primary,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::test_util::TempDir;

    #[test]
    fn reject_uri_unc_and_nul_patterns() {
        assert!(validate_offline_pattern("").is_err());
        assert!(validate_offline_pattern("a\0b.parquet").is_err());
        assert!(validate_offline_pattern("file:///etc/passwd").is_err());
        assert!(validate_offline_pattern("s3://bucket/a/*.parquet").is_err());
        assert!(validate_offline_pattern("https://example.com/a.csv").is_err());
        assert!(validate_offline_pattern("\\\\server\\share\\a.parquet").is_err());
        assert!(validate_offline_pattern("//server/share/a.parquet").is_err());
        assert!(validate_offline_pattern("\\/server/share/a.parquet").is_err());
        assert!(validate_offline_pattern("/\\server\\share\\a.parquet").is_err());
        assert!(validate_offline_pattern("logs/*.parquet").is_ok());
    }

    #[cfg(unix)]
    #[test]
    fn reject_symlink_loop_and_jail_escape() {
        let root = TempDir::new("glob_sec");
        let outside = TempDir::new("glob_outside");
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
        let esc_err = expand_local_glob(&escape_pat, Some(&root)).unwrap_err();
        assert!(
            !esc_err.message.contains(
                canonicalize_no_verbatim(&root)
                    .unwrap()
                    .to_string_lossy()
                    .as_ref()
            ),
            "must not leak host jail root: {}",
            esc_err.message
        );

        std::os::unix::fs::symlink(outside.join("secret.csv"), data.join("link.csv")).unwrap();
        let sym_pat = format!("{}/*.csv", data.display());
        let err = expand_local_glob(&sym_pat, Some(&root)).unwrap_err();
        assert!(
            err.message.contains("symlink"),
            "expected jail symlink refusal, got: {}",
            err.message
        );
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
    }

    #[cfg(unix)]
    #[test]
    fn jail_ignores_unrelated_symlinks_rebases_uncleaned_root_and_blocks_sensitive_dirs() {
        let root = TempDir::new("glob_jail_fine");
        let outside = TempDir::new("glob_jail_out");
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

        // Uncleaned `./` jail root rebases cleanly AND returns strictly workspace-relative display_path.
        let uncleaned_jail = root.join(".").join("data").join("..");
        let matched = expand_local_glob(
            &format!("{}/data/*.csv", root.display()),
            Some(&uncleaned_jail),
        )
        .unwrap();
        assert_eq!(matched.len(), 1);
        assert_eq!(matched[0], "data/ok.csv");

        // Top-level `*.csv` does not descend into `.git/`, so it succeeds without error.
        fs::write(root.join("top.csv"), "id\n2\n").unwrap();
        let top = expand_local_glob("*.csv", Some(&root)).unwrap();
        assert_eq!(top.len(), 1);
        assert_eq!(top[0], "top.csv");

        // Lexical, wildcard, recursive, brace, and case-variant sensitive components are all rejected.
        for bad in [
            ".git/secret.csv",
            ".git/*.csv",
            ".g?t/*.csv",
            "sub/.ssh/*.csv",
            "**/*.csv",
            ".GIT/secret.csv",
            "{data,.git}/*.csv",
            "{data,..}/ok.csv",
        ] {
            let err = expand_local_glob(bad, Some(&root)).unwrap_err();
            assert!(
                err.message.contains("sensitive") || err.message.contains("escapes"),
                "expected security rejection for '{bad}', got: {}",
                err.message
            );
        }
    }

    #[test]
    fn jail_strips_ancestor_host_hive_segments_and_hides_host_paths_in_file_and_errors() {
        let base = TempDir::new("glob_host_hive");
        let ws = base.join("host_env=secret").join("ws");
        let part_dir = ws.join("data").join("year=2024");
        fs::create_dir_all(&part_dir).unwrap();
        fs::write(part_dir.join("a.csv"), "id,v\n1,10\n").unwrap();
        fs::write(part_dir.join("b.csv"), "id,other\n2,20\n").unwrap();
        fs::write(ws.join("flat.csv"), "id,v\n2,20\n").unwrap();

        let o = CliOptions::default();
        let canon_ws = canonicalize_no_verbatim(&ws).unwrap();
        let canon_ws_str = canon_ws.to_string_lossy();

        // Glob query inside jailed workspace: `_file` is strictly workspace-relative,
        // `year=2024` is exposed, ancestor `host_env` is NOT.
        let sql_glob = "SELECT _file, _format, * FROM 'data/year=2024/a.csv'";
        let resolved = resolve_sql_sources(
            sql_glob,
            QueryEngine::new(),
            &o,
            Some(&ws),
            None,
            cancel::token(),
        )
        .unwrap();
        let (eng, attached) = (resolved.eng, resolved.attached);
        assert!(attached);
        let res = eng.query_sql_serial(sql_glob).unwrap();
        assert_eq!(
            res.column_names,
            vec!["_file", "_format", "id", "v", "year"]
        );
        let rows = res.rows();
        assert_eq!(
            rows,
            vec![vec![
                ScalarValue::Utf8("data/year=2024/a.csv".into()),
                ScalarValue::Utf8("csv".into()),
                ScalarValue::Int64(1),
                ScalarValue::Int64(10),
                ScalarValue::Int64(2024),
            ]]
        );

        // Schema-mismatch error in jail must NOT leak host workspace path.
        let sql_mismatch = "SELECT * FROM 'data/**/*.csv'";
        let err = resolve_sql_sources(
            sql_mismatch,
            QueryEngine::new(),
            &o,
            Some(&ws),
            None,
            cancel::token(),
        )
        .err()
        .expect("expected schema mismatch");
        assert!(
            !err.message.contains(canon_ws_str.as_ref()),
            "schema-mismatch error leaked host path: {}",
            err.message
        );
        assert!(
            err.message.contains("data/year=2024/b.csv"),
            "expected workspace-relative path in error: {}",
            err.message
        );

        // Single literal file directly inside jailed workspace: must NOT inherit ancestor `host_env`.
        let sql_flat = "SELECT * FROM 'flat.csv'";
        let resolved_flat = resolve_sql_sources(
            sql_flat,
            QueryEngine::new(),
            &o,
            Some(&ws),
            None,
            cancel::token(),
        )
        .unwrap();
        let (eng_flat, attached_flat) = (resolved_flat.eng, resolved_flat.attached);
        assert!(attached_flat);
        let res_flat = eng_flat.query_sql_serial(sql_flat).unwrap();
        assert_eq!(res_flat.column_names, vec!["id", "v"]);
    }

    #[test]
    fn brace_missing_alt_vs_strict_list_and_total_budget_cap() {
        let root = TempDir::new("glob_brace_rules");
        fs::write(root.join("app.yaml"), "k: 1\n").unwrap();
        fs::write(root.join("a.csv"), "id\n1\n").unwrap();

        let o = CliOptions::default();

        // Single pattern with brace alt: missing `app.yml` is ignored when `app.yaml` matches.
        let sql_ok = "SELECT _file, k FROM read_yaml('app.{yaml,yml}')";
        let eng = resolve_sql_sources(
            sql_ok,
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .expect("brace alt should ignore missing branch when another matches")
        .eng;
        let rows = eng.query_sql_serial(sql_ok).unwrap().rows();
        assert_eq!(
            rows,
            vec![vec![
                ScalarValue::Utf8("app.yaml".into()),
                ScalarValue::Int64(1),
            ]]
        );

        // Brace pattern containing a sensitive path MUST hard-fail even if sibling matches.
        let sql_sens_brace = "SELECT * FROM read_file('{app.yaml,.git/config}')";
        let err_sens = resolve_sql_sources(
            sql_sens_brace,
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .err()
        .expect("expected sensitive dir rejection for brace alt");
        assert!(
            err_sens.message.contains("sensitive"),
            "expected sensitive dir error, got: {}",
            err_sens.message
        );

        // Explicit list with missing literal entry MUST error.
        let sql_list_miss = "SELECT * FROM read_csv(['a.csv', 'missing.csv'])";
        assert!(
            resolve_sql_sources(
                sql_list_miss,
                QueryEngine::new(),
                &o,
                Some(&root),
                None,
                cancel::token(),
            )
            .is_err(),
            "explicit list must fail on missing item"
        );

        // Total list + brace expansion cap > 64 must fail.
        let many = (0..9)
            .map(|i| format!("'f{i}_{{1,2,3,4,5,6,7,8}}.csv'"))
            .collect::<Vec<_>>()
            .join(", ");
        let sql_bomb = format!("SELECT * FROM read_csv([{many}])");
        let err = resolve_sql_sources(
            &sql_bomb,
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .err()
        .expect("expected 64-expansion cap error");
        assert!(
            err.message.contains("64"),
            "expected 64-expansion cap error, got: {}",
            err.message
        );
    }

    #[test]
    fn jailed_byte_caps_enforce_per_file_and_cumulative_for_uncompressed_and_compressed() {
        let root = TempDir::new("glob_byte_caps");
        // Two uncompressed CSV files (~40 bytes each).
        let payload = "id,val\n1,aaaaaaaaaaaaaaaaaaaaaaaa\n";
        fs::write(root.join("f1.csv"), payload).unwrap();
        fs::write(root.join("f2.csv"), payload).unwrap();

        let o = CliOptions::default();

        // Per-file cap smaller than one uncompressed CSV file -> rejected before ReadAt.
        let sql1 = "SELECT * FROM read_csv('f1.csv')";
        let err1 = resolve_sql_sources(
            sql1,
            QueryEngine::new(),
            &o,
            Some(&root),
            Some(16),
            cancel::token(),
        )
        .err()
        .expect("expected per-file size error");
        assert!(
            err1.message.contains("max file size"),
            "expected per-file size error: {}",
            err1.message
        );

        // Cumulative cap fits 1 file (~33 bytes) but NOT 2 files (~66 bytes).
        let sql2 = "SELECT * FROM read_csv('f*.csv')";
        let err2 = resolve_sql_sources(
            sql2,
            QueryEngine::new(),
            &o,
            Some(&root),
            Some(50),
            cancel::token(),
        )
        .err()
        .expect("expected cumulative byte limit error");
        assert!(
            err2.message.contains("cumulative byte limit"),
            "expected cumulative byte limit error: {}",
            err2.message
        );

        // Fits both files when cap >= 100.
        let eng_ok = resolve_sql_sources(
            sql2,
            QueryEngine::new(),
            &o,
            Some(&root),
            Some(100),
            cancel::token(),
        )
        .unwrap()
        .eng;
        assert_eq!(eng_ok.query_sql_serial(sql2).unwrap().rows().len(), 2);

        // Compressed file exceeding decompressed budget must also be rejected.
        let big_plain = format!("id,val\n1,{}\n", "x".repeat(4096));
        let mut gz = Vec::new();
        stury::io::compress_bytes(
            stury::io::Compression::Gzip,
            None,
            big_plain.as_bytes(),
            &mut gz,
        )
        .unwrap();
        fs::write(root.join("big.csv.gz"), &gz).unwrap();
        let sql_gz = "SELECT * FROM read_csv('big.csv.gz')";
        assert!(
            resolve_sql_sources(
                sql_gz,
                QueryEngine::new(),
                &o,
                Some(&root),
                Some(512),
                cancel::token(),
            )
            .is_err(),
            "compressed file exceeding decompressed byte cap must fail"
        );
    }

    #[test]
    fn compression_none_and_wrong_codec_checks() {
        let root = TempDir::new("glob_comp_checks");
        let plain = b"id,v\n1,10\n";
        let mut gz = Vec::new();
        stury::io::compress_bytes(stury::io::Compression::Gzip, None, plain, &mut gz).unwrap();
        fs::write(root.join("data.csv.gz"), &gz).unwrap();
        fs::write(root.join("plain.csv"), plain).unwrap();

        let o = CliOptions::default();

        // Explicit gzip codec succeeds on gzip file.
        let sql_ok = "SELECT * FROM read_csv('data.csv.gz', compression = 'gzip')";
        let eng = resolve_sql_sources(
            sql_ok,
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .unwrap()
        .eng;
        assert_eq!(eng.query_sql_serial(sql_ok).unwrap().rows().len(), 1);

        // Wrong explicit codec on gzip file fails with magic mismatch.
        let sql_wrong = "SELECT * FROM read_csv('data.csv.gz', compression = 'zstd')";
        let err = resolve_sql_sources(
            sql_wrong,
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .err()
        .expect("expected magic mismatch");
        assert!(
            err.message.contains("magic header mismatch"),
            "expected magic mismatch, got: {}",
            err.message
        );

        // Explicit gzip codec on uncompressed file fails with magic mismatch.
        let sql_uncomp = "SELECT * FROM read_csv('plain.csv', compression = 'gzip')";
        assert!(
            resolve_sql_sources(
                sql_uncomp,
                QueryEngine::new(),
                &o,
                Some(&root),
                None,
                cancel::token(),
            )
            .is_err()
        );

        // `compression = 'none'` on `.csv.gz` disables extension stripping & auto-decomp.
        let sql_none = "SELECT * FROM read_file('data.csv.gz', compression = 'none')";
        let err_none = resolve_sql_sources(
            sql_none,
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .err()
        .expect("expected format detection failure");
        assert!(
            err_none.message.contains("could not detect format"),
            "expected format detection failure with compression='none', got: {}",
            err_none.message
        );

        // `compression = 'zstd'` accepts a leading Zstd skippable frame followed by a Zstd frame.
        let mut zst_payload = Vec::new();
        stury::io::compress_bytes(stury::io::Compression::Zstd, None, plain, &mut zst_payload)
            .unwrap();
        let mut skippable = Vec::new();
        skippable.extend_from_slice(&0x184D_2A50u32.to_le_bytes());
        skippable.extend_from_slice(&4u32.to_le_bytes());
        skippable.extend_from_slice(b"meta");
        skippable.extend_from_slice(&zst_payload);
        fs::write(root.join("skip.csv.zst"), &skippable).unwrap();
        let sql_zst = "SELECT id, v FROM read_csv('skip.csv.zst', compression = 'zstd')";
        let eng_zst = resolve_sql_sources(
            sql_zst,
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .unwrap()
        .eng;
        assert_eq!(
            eng_zst.query_sql_serial(sql_zst).unwrap().rows(),
            vec![vec![ScalarValue::Int64(1), ScalarValue::Int64(10)]]
        );
    }

    #[cfg(unix)]
    #[test]
    fn jailed_walk_dir_symlink_oracle_and_literal_symlink_refused() {
        let root = TempDir::new("glob_sym_oracle");
        let outside = TempDir::new("glob_sym_outside_dir");
        fs::write(root.join("ok.csv"), "id\n1\n").unwrap();
        fs::write(outside.join("secret.csv"), "id\n9\n").unwrap();

        // Symlink named `dir_link.csv` pointing to an OUTSIDE DIRECTORY must be REFUSED
        // by `*.csv` inside jail (never silently skipped via `fs::metadata` oracle!).
        std::os::unix::fs::symlink(&*outside, root.join("dir_link.csv")).unwrap();
        let err = expand_local_glob("*.csv", Some(&root)).unwrap_err();
        assert!(
            err.message.contains("symlink"),
            "expected symlink refusal for dir symlink matching *.csv, got: {}",
            err.message
        );

        // Literal symlink `read_csv('link.csv')` is also refused in jail.
        let _ = fs::remove_file(root.join("dir_link.csv"));
        std::os::unix::fs::symlink(root.join("ok.csv"), root.join("link.csv")).unwrap();
        let o = CliOptions::default();
        let err_lit = resolve_sql_sources(
            "SELECT * FROM read_csv('link.csv')",
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .err()
        .expect("expected literal symlink refusal");
        assert!(
            err_lit.message.contains("symlink"),
            "expected literal symlink refusal, got: {}",
            err_lit.message
        );
    }

    #[test]
    fn non_jailed_dedup_handles_dot_slash_and_overlapping_globs() {
        let root = TempDir::new("glob_nonjailed_dedup");
        fs::create_dir_all(root.join("sub")).unwrap();
        fs::write(root.join("a.csv"), "id\n1\n").unwrap();
        fs::write(root.join("sub/x.csv"), "id\n2\n").unwrap();

        let o = CliOptions::default();
        let p_a = root.join("a.csv");
        let p_dot_a = root.join("./a.csv");
        let p_star = format!("{}/*.csv", root.display());
        let p_dot_star = format!("{}/./*.csv", root.display());
        let p_dstar = format!("{}/**/*.csv", root.display());
        let p_sub = format!("{}/sub/*.csv", root.display());

        let sql1 = format!(
            "SELECT id FROM read_csv(['{}', '{}', '{}', '{}']) ORDER BY id",
            p_a.display(),
            p_dot_a.display(),
            p_star,
            p_dot_star
        );
        let eng1 = resolve_sql_sources(&sql1, QueryEngine::new(), &o, None, None, cancel::token())
            .unwrap()
            .eng;
        assert_eq!(
            eng1.query_sql_serial(&sql1).unwrap().rows(),
            vec![vec![ScalarValue::Int64(1)]]
        );

        let sql2 = format!("SELECT id FROM read_csv(['{p_dstar}', '{p_sub}']) ORDER BY id");
        let eng2 = resolve_sql_sources(&sql2, QueryEngine::new(), &o, None, None, cancel::token())
            .unwrap()
            .eng;
        assert_eq!(
            eng2.query_sql_serial(&sql2).unwrap().rows(),
            vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]]
        );
    }

    #[test]
    fn jailed_proto_transitive_sensitive_import_blocked() {
        let root = TempDir::new("glob_proto_sec");
        fs::create_dir_all(root.join(".git")).unwrap();
        fs::write(root.join(".git/config"), "syntax = \"proto3\";\n").unwrap();
        fs::write(
            root.join("a.proto"),
            "syntax = \"proto3\";\nimport \".git/config\";\nmessage M { int32 id = 1; }\n",
        )
        .unwrap();
        fs::write(root.join("m.pb"), b"\x08\x01").unwrap();

        let o = CliOptions::default();
        let sql = "SELECT * FROM read_protobuf('m.pb', proto = 'a.proto', message = 'M')";
        let err = resolve_sql_sources(
            sql,
            QueryEngine::new(),
            &o,
            Some(&root),
            None,
            cancel::token(),
        )
        .err()
        .expect("expected sensitive dir error");
        assert!(
            err.message.contains("sensitive"),
            "expected sensitive dir error on transitive proto import: {}",
            err.message
        );
        assert!(
            !err.message.contains(
                canonicalize_no_verbatim(&root)
                    .unwrap()
                    .to_string_lossy()
                    .as_ref()
            ),
            "proto error must not leak host path: {}",
            err.message
        );
    }
}
