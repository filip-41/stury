use std::collections::HashSet;
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use axum::Json;
use axum::extract::{Query, State};
use serde::{Deserialize, Serialize};

use crate::sources::{expand_tilde_with_home, home_dir};

use super::{ApiError, AppState, blocking};

const MAX_BROWSE_ENTRIES: usize = 250;

#[derive(Debug, Deserialize)]
pub(super) struct BrowseDirectoriesParams {
    path: Option<String>,
    show_hidden: Option<bool>,
}

#[derive(Debug, Serialize)]
pub(super) struct DirectoryBrowseEntry {
    name: String,
    path: String,
    is_mounted: bool,
}

#[derive(Debug, Serialize)]
pub(super) struct BrowseDirectoriesResponse {
    current: String,
    parent: Option<String>,
    home: Option<String>,
    workspace_root: String,
    workspace_parent: Option<String>,
    exists: bool,
    prefix_filter: Option<String>,
    truncated: bool,
    entries: Vec<DirectoryBrowseEntry>,
}

fn strip_trailing_dot_prefix(trimmed: &str) -> Option<&str> {
    let before_dot = trimmed.strip_suffix('.')?;
    let sep = before_dot
        .chars()
        .next_back()
        .filter(|&c| std::path::is_separator(c))?;
    let before = &before_dot[..before_dot.len() - sep.len_utf8()];
    Some(if before.is_empty() { before_dot } else { before })
}

fn has_trailing_separator(trimmed: &str) -> bool {
    trimmed != "/" && trimmed.chars().next_back().is_some_and(std::path::is_separator)
}

fn resolve_browse_target(
    raw_path: Option<&str>,
    workspace_root: &Path,
    workspace_parent: Option<&Path>,
    home: Option<&Path>,
) -> Result<(PathBuf, Option<String>, bool), ApiError> {
    let trimmed = raw_path.map(str::trim).unwrap_or("");
    if trimmed.contains('\0') {
        return Err(ApiError::bad_request("path must not contain NUL bytes"));
    }

    if trimmed.is_empty() {
        let default_dir = workspace_parent
            .filter(|p| p.is_dir())
            .or_else(|| home.filter(|p| p.is_dir()))
            .unwrap_or(workspace_root);
        return Ok((default_dir.to_path_buf(), None, true));
    }

    if let Some(parent_raw) = strip_trailing_dot_prefix(trimmed) {
        let expanded_parent = expand_tilde_with_home(parent_raw, home);
        if expanded_parent.is_dir() {
            return Ok((expanded_parent, Some(".".to_string()), false));
        }
        return Err(ApiError::not_found(format!(
            "directory not found: {trimmed}"
        )));
    }

    let expanded = expand_tilde_with_home(trimmed, home);
    if expanded.is_dir() {
        return Ok((expanded, None, true));
    }

    if !has_trailing_separator(trimmed)
        && let (Some(parent), Some(file_name)) = (expanded.parent(), expanded.file_name())
        && !parent.as_os_str().is_empty()
        && parent.is_dir()
    {
        let prefix = file_name.to_string_lossy().into_owned();
        if !prefix.is_empty() {
            return Ok((parent.to_path_buf(), Some(prefix), false));
        }
    }

    Err(ApiError::not_found(format!(
        "directory not found: {trimmed}"
    )))
}

fn browse_directories_blocking(
    raw_path: Option<String>,
    show_hidden: bool,
    workspace_root: PathBuf,
    mounted_roots: HashSet<PathBuf>,
) -> Result<BrowseDirectoriesResponse, ApiError> {
    let workspace_parent = workspace_root.parent().map(Path::to_path_buf);
    let home_raw = home_dir();
    let home_canon = home_raw
        .as_ref()
        .map(|h| fs::canonicalize(h).unwrap_or_else(|_| h.clone()));

    let (target_dir, prefix_filter, exists) = resolve_browse_target(
        raw_path.as_deref(),
        &workspace_root,
        workspace_parent.as_deref(),
        home_raw.as_deref(),
    )?;

    let current_dir = fs::canonicalize(&target_dir).unwrap_or(target_dir);
    let include_hidden =
        show_hidden || prefix_filter.as_deref().is_some_and(|p| p.starts_with('.'));
    let prefix_lower = prefix_filter.as_deref().map(str::to_lowercase);

    let read_dir = fs::read_dir(&current_dir).map_err(|e| match e.kind() {
        ErrorKind::NotFound => {
            ApiError::not_found(format!("directory not found: {}", current_dir.display()))
        }
        ErrorKind::PermissionDenied => ApiError::forbidden(
            "permission_denied",
            format!("permission denied reading directory: {}", current_dir.display()),
        ),
        _ => ApiError::internal(format!(
            "failed to read directory '{}': {e}",
            current_dir.display()
        )),
    })?;

    let mut matched: Vec<(String, String, PathBuf)> = Vec::new();
    for entry in read_dir.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !include_hidden && name.starts_with('.') {
            continue;
        }
        let name_lower = name.to_lowercase();
        if let Some(ref prefix) = prefix_lower
            && !name_lower.starts_with(prefix.as_str())
        {
            continue;
        }
        let entry_path = entry.path();
        let is_dir = match entry.file_type() {
            Ok(ft) if ft.is_dir() => true,
            Ok(ft) if !ft.is_symlink() => false,
            _ => entry_path.is_dir(),
        };
        if !is_dir {
            continue;
        }
        matched.push((name_lower, name, entry_path));
    }

    matched.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));

    let truncated = matched.len() > MAX_BROWSE_ENTRIES;
    matched.truncate(MAX_BROWSE_ENTRIES);

    let entries = matched
        .into_iter()
        .map(|(_, name, entry_path)| {
            let canon = fs::canonicalize(&entry_path).unwrap_or_else(|_| entry_path.clone());
            let is_mounted = mounted_roots.contains(&canon);
            DirectoryBrowseEntry {
                name,
                path: entry_path.display().to_string(),
                is_mounted,
            }
        })
        .collect();

    Ok(BrowseDirectoriesResponse {
        current: current_dir.display().to_string(),
        parent: current_dir.parent().map(|p| p.display().to_string()),
        home: home_canon.map(|h| h.display().to_string()),
        workspace_root: workspace_root.display().to_string(),
        workspace_parent: workspace_parent.map(|p| p.display().to_string()),
        exists,
        prefix_filter,
        truncated,
        entries,
    })
}

pub(super) async fn browse_directories(
    State(state): State<AppState>,
    Query(params): Query<BrowseDirectoriesParams>,
) -> Result<Json<BrowseDirectoriesResponse>, ApiError> {
    if state.workspace.is_read_only() {
        return Err(crate::workspace::WorkspaceError::ReadOnly.into());
    }
    let workspace_root = state.workspace.root_path().to_path_buf();
    let mounted_roots = state.workspace.mounted_canonical_roots();
    let show_hidden = params.show_hidden.unwrap_or(false);
    let resp = blocking(move || {
        browse_directories_blocking(params.path, show_hidden, workspace_root, mounted_roots)
    })
    .await?;
    Ok(Json(resp))
}
