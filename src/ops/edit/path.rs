//! Unified [`EditTarget`] path, live CST node, and tape-provenance resolution.

#![forbid(unsafe_code)]

use alloc::string::{String, ToString as _};
use alloc::vec::Vec;

use crate::model::cst::driver::{CstEditDriver, UnshareEvent};
use crate::model::cst::editor::TapeProvenance;
use crate::model::cst::layout::EditError;
use crate::model::cst::tree::{ChildId, CstTree, NodeId};

pub use crate::model::cst::driver::EditStep;

/// Identifies a target node or token inside an [`crate::ops::edit::EditSession`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EditTarget<'a> {
    /// Direct CST child reference (branch node or leaf token).
    Node(ChildId),
    /// Logical path from the document root value.
    Path(&'a [EditStep<'a>]),
}

/// Owned RFC 6901 JSON Pointer path segment convertible into borrowed [`EditStep`] slices.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OwnedStep {
    /// Object or mapping key segment.
    Key(String),
    /// Non-negative array index segment.
    Index(usize),
}

/// Parses an RFC 6901 JSON Pointer (`""` or `"/..."`) into owned path segments.
///
/// Returns [`EditError::InvalidTarget`] if `ptr_str` is neither empty nor `/`-prefixed or
/// contains an invalid RFC 6901 `~` escape sequence.
pub fn parse_json_pointer(ptr_str: &str) -> Result<Vec<OwnedStep>, EditError> {
    if !ptr_str.is_empty() && !ptr_str.starts_with('/') {
        return Err(EditError::InvalidTarget);
    }
    let segs = crate::model::pointer::parse_segments(ptr_str).ok_or(EditError::InvalidTarget)?;
    Ok(segs
        .into_iter()
        .map(|s| match crate::model::pointer::parse_array_index(&s) {
            Some(idx) => OwnedStep::Index(idx),
            None => OwnedStep::Key(s),
        })
        .collect())
}

/// Converts owned pointer segments into borrowed [`EditStep`]s.
#[must_use]
pub fn as_edit_steps(owned: &[OwnedStep]) -> Vec<EditStep<'_>> {
    owned
        .iter()
        .map(|s| match s {
            OwnedStep::Key(k) => EditStep::Key(k.as_str()),
            OwnedStep::Index(i) => EditStep::Index(*i),
        })
        .collect()
}

fn as_key_only_steps<'a>(owned: &'a [OwnedStep], key_bufs: &'a [String]) -> Vec<EditStep<'a>> {
    owned
        .iter()
        .zip(key_bufs.iter())
        .map(|(s, kb)| match s {
            OwnedStep::Key(k) => EditStep::Key(k.as_str()),
            OwnedStep::Index(_) => EditStep::Key(kb.as_str()),
        })
        .collect()
}

/// Runs an edit operation along already-parsed RFC 6901 JSON Pointer steps, retrying with numeric
/// segments treated as string object keys (e.g. `{"0": {}}` via `"/0"`) when the index-typed path
/// fails.
pub fn with_owned_pointer_retry<T>(
    owned: &[OwnedStep],
    mut op: impl FnMut(&[EditStep<'_>]) -> Result<T, EditError>,
) -> Result<T, EditError> {
    let steps = as_edit_steps(owned);
    match op(&steps) {
        Ok(v) => Ok(v),
        Err(err) if owned.iter().any(|s| matches!(s, OwnedStep::Index(_))) => {
            let key_bufs: Vec<String> = owned
                .iter()
                .map(|s| match s {
                    OwnedStep::Index(i) => i.to_string(),
                    OwnedStep::Key(_) => String::new(),
                })
                .collect();
            let ksteps = as_key_only_steps(owned, &key_bufs);
            op(&ksteps).map_err(|_| err)
        }
        Err(err) => Err(err),
    }
}

/// Parses an RFC 6901 JSON Pointer and runs `op` via [`with_owned_pointer_retry`].
pub fn with_pointer_retry<T>(
    ptr_str: &str,
    op: impl FnMut(&[EditStep<'_>]) -> Result<T, EditError>,
) -> Result<T, EditError> {
    let owned = parse_json_pointer(ptr_str)?;
    with_owned_pointer_retry(&owned, op)
}

/// Returns `true` if `nid` is live and reachable from `tree.root()`.
#[inline]
#[must_use]
pub fn is_node_reachable_from_root(tree: &CstTree, nid: NodeId) -> bool {
    tree.is_node_reachable_from_root(nid)
}

pub(crate) enum ResolveMode<'a> {
    Read,
    Mutate {
        allow_unshare: bool,
        unshared: &'a mut Vec<UnshareEvent>,
    },
}

pub(crate) fn resolve_provenance_read(
    tree: &CstTree,
    entry: TapeProvenance,
) -> Result<ChildId, EditError> {
    match entry {
        TapeProvenance::Direct(cid) => tree
            .is_child_reachable_from_root(cid)
            .then_some(cid)
            .ok_or(EditError::NotFound),
        TapeProvenance::YamlAlias { .. } | TapeProvenance::YamlInherited { .. } => {
            Err(EditError::AliasUnshare)
        }
    }
}

pub(crate) fn resolve_target_with_driver(
    tree: &mut CstTree,
    driver: &dyn CstEditDriver,
    target: EditTarget<'_>,
    mut mode: ResolveMode<'_>,
) -> Result<ChildId, EditError> {
    match target {
        EditTarget::Node(cid) => tree
            .is_child_reachable_from_root(cid)
            .then_some(cid)
            .ok_or(EditError::NotFound),
        EditTarget::Path(steps) => {
            let mut cur = driver
                .root_value_node(tree)
                .ok_or(EditError::InvalidTarget)?;
            for &step in steps {
                cur = match &mut mode {
                    ResolveMode::Read => driver.resolve_step(tree, cur, step)?,
                    ResolveMode::Mutate {
                        allow_unshare,
                        unshared,
                    } => driver.resolve_step_mut(tree, cur, step, *allow_unshare, unshared)?,
                };
            }
            Ok(ChildId::node(cur)?)
        }
    }
}
