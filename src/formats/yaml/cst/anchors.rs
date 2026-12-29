//! YAML 1.2 alias, anchor, and merge-key (`<<`) unsharing and materialization helpers.

#![forbid(unsafe_code)]

use alloc::{
    collections::{BTreeMap, BTreeSet},
    string::String,
    vec,
    vec::Vec,
};

use super::build::{clone_and_patch_block_scalar, is_block_scalar_node, shift_yaml_subtree_indent};
use super::edit::{
    check_yaml_depth_for_subtree, decoded_entry_key, ensure_node_ends_with_nl,
    promote_compact_first_entry, resolve_yaml_insert_index,
};
use super::facts::is_inside_implicit_block_key;
use super::format::build_flow_from_node;
use super::{
    YamlCstAdapter, alias_bytes, anchor_bytes, block_indent_col, compact_next_entry,
    ensure_sep_nl_with_inline, entry_key_node, entry_sep_token, entry_value_node,
    extract_same_line_comments, flow_item_trivia, is_block_container, is_delimited_flow_container,
    is_node_missing_nl, key_ends_with_unspaced_prop, node_anchor_token, node_base_indent_col,
    node_decorations, scalar_payload_token, spaces_trivia, synth_mapping_entry,
};
use crate::model::cst::driver::{MutationKind as MK, Position, UnshareEvent};
use crate::model::cst::editor::BatchEditor;
use crate::model::cst::helpers::{
    clone_subtree, detect_newline_with_ancestors, ensure_trailing_nl, has_nl, node_outer_trivia,
    node_parent_and_slot, resolve_value_node,
};
use crate::model::cst::layout::{DelimitedFlow as DF, EditError as EE, IndentedBlock as IB};
use crate::model::cst::tree::{ChildId, CstTree, NodeId, node_flags as NF};
use crate::model::cst::trivia::{CommentPolicy, is_multiline_interior};
use crate::model::cst::{CstLimitError, SyntaxKind as SK};

const MAX_UNSHARE_CLONED_NODES: usize = 65_536;
const MAX_UNSHARE_CLONED_BYTES: usize = 16 * 1024 * 1024;

#[derive(Default)]
pub(super) struct CloneBudget {
    nodes: usize,
    bytes: usize,
}

impl CloneBudget {
    fn charge_subtree(&mut self, tree: &CstTree, root: NodeId) -> Result<(), EE> {
        let mut stack = vec![ChildId::node(root)?];
        while let Some(cid) = stack.pop() {
            if let Some(tid) = cid.as_token() {
                self.nodes = self.nodes.saturating_add(1);
                self.bytes = self
                    .bytes
                    .saturating_add(super::token_total_bytes(tree, tid));
            } else if let Some(nid) = cid.as_node() {
                self.nodes = self.nodes.saturating_add(1);
                stack.extend(tree.children_of(nid).iter().rev().copied());
            }
            if self.nodes > MAX_UNSHARE_CLONED_NODES || self.bytes > MAX_UNSHARE_CLONED_BYTES {
                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
            }
        }
        Ok(())
    }
}

/// Walks branch nodes in postorder from `roots` (left-to-right children before parents).
fn walk_postorder(tree: &CstTree, roots: Vec<NodeId>, mut visit: impl FnMut(NodeId)) {
    let mut stack: Vec<(NodeId, bool)> = roots.into_iter().rev().map(|n| (n, false)).collect();
    while let Some((nid, done)) = stack.pop() {
        if done {
            visit(nid);
        } else {
            stack.push((nid, true));
            stack.extend(
                tree.children_of(nid)
                    .iter()
                    .rev()
                    .filter_map(|c| c.as_node().map(|n| (n, false))),
            );
        }
    }
}

/// Walks branch nodes in preorder from `roots`, stopping early when `visit` returns `false`.
pub(super) fn walk_preorder(
    tree: &CstTree,
    mut stack: Vec<NodeId>,
    mut visit: impl FnMut(NodeId) -> bool,
) {
    while let Some(nid) = stack.pop() {
        if !visit(nid) {
            break;
        }
        stack.extend(
            tree.children_of(nid)
                .iter()
                .rev()
                .filter_map(|c| c.as_node()),
        );
    }
}

/// Walks every `ENTRY` reachable through `map_nid`'s `<<` merge keys in precedence order.
fn walk_merge_entries(
    tree: &CstTree,
    map_nid: NodeId,
    mut on_entry: impl FnMut(NodeId, ChildId, &str) -> bool,
) -> Result<(), EE> {
    enum MergeWalk {
        Visit(NodeId, String),
        Pop,
    }

    let mut stack: Vec<MergeWalk> = tree
        .children_of(map_nid)
        .iter()
        .rev()
        .filter_map(|c| {
            let en = c
                .as_node()
                .filter(|&n| tree.is_kind(n, SK::YAML_MERGE_KEY))?;
            Some(MergeWalk::Visit(entry_value_node(tree, en)?, String::new()))
        })
        .collect();
    let mut visited = Vec::new();
    let mut active = vec![map_nid];
    while let Some(task) = stack.pop() {
        let (cur, mut anc) = match task {
            MergeWalk::Pop => {
                active.pop();
                continue;
            }
            MergeWalk::Visit(cur, anc) => (cur, anc),
        };
        if active.contains(&cur) {
            return Err(EE::SyntaxError);
        }
        if visited.contains(&cur) {
            continue;
        }
        visited.push(cur);
        if visited.len() > 64 {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        match tree.kind_of(cur) {
            Some(SK::YAML_ALIAS) => {
                let (name, target) = find_anchor_for_alias(tree, cur)?;
                if tree.is_ancestor_of(target, cur)
                    || tree.is_ancestor_of(target, map_nid)
                    || active.contains(&target)
                {
                    return Err(EE::SyntaxError);
                }
                if anc.is_empty() {
                    anc = name;
                }
                active.push(cur);
                stack.push(MergeWalk::Pop);
                stack.push(MergeWalk::Visit(target, anc));
            }
            Some(SK::SEQUENCE) => {
                active.push(cur);
                stack.push(MergeWalk::Pop);
                for &c in tree.children_of(cur).iter().rev() {
                    if let Some(el) = c.as_node().and_then(|item| entry_value_node(tree, item)) {
                        stack.push(MergeWalk::Visit(el, anc.clone()));
                    }
                }
            }
            Some(SK::MAPPING) => {
                active.push(cur);
                stack.push(MergeWalk::Pop);
                let mut nested = Vec::new();
                for &c in tree.children_of(cur) {
                    let Some(en) = c.as_node() else { continue };
                    match tree.kind_of(en) {
                        Some(SK::ENTRY) => {
                            if !on_entry(en, c, &anc) {
                                return Ok(());
                            }
                        }
                        Some(SK::YAML_MERGE_KEY) => {
                            if let Some(mv) = entry_value_node(tree, en) {
                                nested.push(mv);
                            }
                        }
                        _ => {}
                    }
                }
                for mv in nested.into_iter().rev() {
                    stack.push(MergeWalk::Visit(mv, anc.clone()));
                }
            }
            _ => {}
        }
    }
    Ok(())
}

fn collect_anchored_nodes(
    tree: &CstTree,
    anchor_root: NodeId,
    parent: NodeId,
    kind: MK,
) -> Vec<(NodeId, String)> {
    let mut seen_anchored: BTreeSet<NodeId> = BTreeSet::new();
    let mut anchored: Vec<(NodeId, String)> = Vec::new();
    let mut push_anc = |t: &CstTree, nid: NodeId| {
        if let Some(name) = anchor_name_of(t, nid)
            && seen_anchored.insert(nid)
        {
            anchored.push((nid, name));
        }
    };
    let entry_key = matches!(tree.kind_of(parent), Some(SK::ENTRY | SK::YAML_MERGE_KEY))
        .then(|| entry_key_node(tree, parent))
        .flatten();
    let mut roots = Vec::new();
    if matches!(kind, MK::DeleteEntry | MK::RenameKey)
        && let Some(kn) = entry_key.filter(|&k| k != anchor_root || matches!(kind, MK::RenameKey))
    {
        roots.push(kn);
    }
    if matches!(kind, MK::ValueReplace | MK::DeleteEntry | MK::LayoutConvert) {
        roots.push(anchor_root);
    }
    walk_postorder(tree, roots, |nid| push_anc(tree, nid));
    push_anc(tree, anchor_root);
    if !matches!(
        kind,
        MK::FactMutate {
            is_yaml_anchor: true
        }
    ) {
        let mut cur = parent;
        while !cur.is_none() && !tree.is_kind(cur, SK::YAML_DOCUMENT) {
            push_anc(tree, cur);
            cur = tree.parent_of(cur);
        }
    }
    anchored
}

pub(super) fn prepare_mutation(
    tree: &mut CstTree,
    mut target: ChildId,
    kind: MK,
    allow_unshare: bool,
    unshared: &mut Vec<UnshareEvent>,
) -> Result<ChildId, EE> {
    let target_alias = if let Ok(val_nid) = resolve_value_node(tree, target, entry_value_node)
        && tree.is_kind(val_nid, SK::YAML_ALIAS)
    {
        let (name, anchor_node) = find_anchor_for_alias(tree, val_nid)?;
        if !allow_unshare {
            return Err(EE::AliasUnshare);
        }
        if tree.is_ancestor_of(anchor_node, val_nid) {
            return Err(EE::SyntaxError);
        }
        Some((
            val_nid,
            name,
            anchor_node,
            target.as_node() == Some(val_nid),
        ))
    } else {
        None
    };

    let Ok(initial_anchor_root) = resolve_value_node(tree, target, entry_value_node)
        .or_else(|_| target.as_node().ok_or(EE::InvalidTarget))
    else {
        return Ok(target);
    };
    if !matches!(kind, MK::RenameKey) && is_inside_implicit_block_key(tree, initial_anchor_root) {
        return Err(EE::LayoutConflict);
    }

    let parent = tree.parent_of(initial_anchor_root);
    let pending_merge_map =
        if matches!(kind, MK::DeleteEntry | MK::RenameKey) && tree.is_kind(parent, SK::ENTRY) {
            let map_nid = tree.parent_of(parent);
            if tree.is_kind(map_nid, SK::MAPPING)
                && tree.node_has_flag(map_nid, NF::MERGED_MAP)
                && let Some(kb) =
                    decoded_entry_key(tree, ChildId::node(parent)?).map(|c| c.into_owned())
                && let Ok(key_str) = core::str::from_utf8(&kb)
                && find_inherited_merge_entry(tree, map_nid, key_str)?.is_some()
            {
                if !allow_unshare {
                    return Err(EE::AliasUnshare);
                }
                Some(map_nid)
            } else {
                None
            }
        } else {
            None
        };

    let precomputed_anchored = if target_alias.is_none() {
        let anchored = collect_anchored_nodes(tree, initial_anchor_root, parent, kind);
        let refs_by_target = if !anchored.is_empty()
            && let Some(doc) = enclosing_document(tree, initial_anchor_root)
        {
            find_live_aliases_for_anchors(tree, doc, &anchored)
        } else {
            Vec::new()
        };
        let mut has_live_anchored_refs = false;
        for ((anc_nid, _), refs) in anchored.iter().zip(&refs_by_target) {
            if refs.is_empty() {
                continue;
            }
            if !allow_unshare {
                return Err(EE::AliasUnshare);
            }
            if refs.iter().any(|&alias_site| {
                tree.is_node_reachable_from_root(alias_site)
                    && !tree.is_ancestor_of(*anc_nid, alias_site)
            }) {
                has_live_anchored_refs = true;
            }
        }
        if pending_merge_map.is_none() && !has_live_anchored_refs {
            return Ok(target);
        }
        Some((anchored, refs_by_target))
    } else {
        None
    };

    let mut staged = tree.clone();
    let mut staged_unshared = Vec::new();
    let mut budget = CloneBudget::default();

    let (anchored, refs_by_target) =
        if let Some((val_nid, name, anchor_node, was_direct)) = target_alias {
            let new_nid =
                materialize_alias_site_budgeted(&mut staged, val_nid, anchor_node, &mut budget)?;
            staged_unshared.push(UnshareEvent {
                anchor: name,
                reason: "unshared YAML alias target",
            });
            if was_direct {
                target = ChildId::node(new_nid)?;
            }
            let anchored = collect_anchored_nodes(&staged, new_nid, parent, kind);
            let refs_by_target = if !anchored.is_empty()
                && let Some(doc) = enclosing_document(&staged, new_nid)
            {
                find_live_aliases_for_anchors(&staged, doc, &anchored)
            } else {
                Vec::new()
            };
            (anchored, refs_by_target)
        } else {
            precomputed_anchored.unwrap_or_default()
        };

    for ((anc_nid, anc_name), refs) in anchored.into_iter().zip(refs_by_target) {
        if refs.is_empty() {
            continue;
        }
        let mut unshared_any = false;
        for alias_site in refs.into_iter().rev() {
            if staged.is_node_reachable_from_root(alias_site)
                && !staged.is_ancestor_of(anc_nid, alias_site)
            {
                materialize_alias_site_budgeted(&mut staged, alias_site, anc_nid, &mut budget)?;
                unshared_any = true;
            }
        }
        if unshared_any {
            staged_unshared.push(UnshareEvent {
                anchor: anc_name,
                reason: "unshared aliases referencing mutated anchor",
            });
        }
    }

    if let Some(map_nid) = pending_merge_map {
        expand_and_remove_merge_keys(&mut staged, map_nid, &mut staged_unshared, &mut budget)?;
    }

    *tree = staged;
    unshared.extend(staged_unshared);
    Ok(target)
}

fn collect_merge_materializations(
    tree: &CstTree,
    map_nid: NodeId,
) -> Result<Vec<(NodeId, String)>, EE> {
    let mut seen_keys: BTreeSet<Vec<u8>> = tree
        .children_of(map_nid)
        .iter()
        .filter_map(|&c| {
            let en = c.as_node().filter(|&n| tree.is_kind(n, SK::ENTRY))?;
            Some(decoded_entry_key(tree, ChildId::node(en).ok()?)?.into_owned())
        })
        .collect();
    let mut to_materialize = Vec::new();
    let mut cyclic = false;
    walk_merge_entries(tree, map_nid, |en, cid, anc| {
        if tree.is_ancestor_of(en, map_nid) || tree.is_ancestor_of(tree.parent_of(en), map_nid) {
            cyclic = true;
            return false;
        }
        if let Some(kb) = decoded_entry_key(tree, cid).map(|k| k.into_owned())
            && seen_keys.insert(kb)
        {
            to_materialize.push((en, String::from(anc)));
        }
        true
    })?;
    if cyclic {
        return Err(EE::SyntaxError);
    }
    Ok(to_materialize)
}

fn expand_and_remove_merge_keys(
    tree: &mut CstTree,
    map_nid: NodeId,
    unshared: &mut Vec<UnshareEvent>,
    budget: &mut CloneBudget,
) -> Result<(), EE> {
    let to_materialize = collect_merge_materializations(tree, map_nid)?;
    for (src_entry, anchor) in to_materialize {
        materialize_inherited_entry_budgeted(tree, map_nid, src_entry, budget)?;
        unshared.push(UnshareEvent {
            anchor,
            reason: "expanded YAML merge key before delete/rename",
        });
    }
    let merge_indices: Vec<usize> = tree
        .children_of(map_nid)
        .iter()
        .enumerate()
        .filter_map(|(i, c)| {
            c.as_node()
                .filter(|&n| tree.is_kind(n, SK::YAML_MERGE_KEY))
                .map(|_| i)
        })
        .collect();
    let is_flow = is_delimited_flow_container(tree, map_nid);
    for idx in merge_indices.into_iter().rev() {
        BatchEditor::run(tree, |ed| {
            if is_flow {
                DF::delete_item(ed, map_nid, idx, CommentPolicy::PreserveDetached)
            } else {
                let items = DF::item_indices(ed.tree(), map_nid);
                let next_compact = compact_next_entry(ed.tree(), map_nid, &items, idx);
                IB::delete_item(ed, map_nid, idx, CommentPolicy::PreserveDetached)?;
                if let Some(next_en) = next_compact {
                    promote_compact_first_entry(ed, map_nid, next_en)?;
                }
                Ok(())
            }
        })?;
    }
    if let Some(fl) = tree.node(map_nid).map(|n| n.flags & !NF::MERGED_MAP) {
        BatchEditor::run(tree, |ed| {
            ed.set_node_kind_flags(map_nid, SK::MAPPING, fl);
            Ok(())
        })?;
    }
    Ok(())
}

pub(super) fn enclosing_document(tree: &CstTree, mut nid: NodeId) -> Option<NodeId> {
    while !nid.is_none() {
        if tree.is_kind(nid, SK::YAML_DOCUMENT) {
            return Some(nid);
        }
        nid = tree.parent_of(nid);
    }
    None
}

pub(super) fn anchor_name_of(tree: &CstTree, nid: NodeId) -> Option<String> {
    core::str::from_utf8(anchor_bytes(tree, nid)?)
        .ok()
        .map(String::from)
}

pub(super) fn enclosing_anchor_name(tree: &CstTree, mut nid: NodeId) -> Option<String> {
    while !nid.is_none() && !tree.is_kind(nid, SK::YAML_DOCUMENT) {
        if let Some(name) = anchor_name_of(tree, nid) {
            return Some(name);
        }
        nid = tree.parent_of(nid);
    }
    None
}

fn has_anchor(tree: &CstTree, nid: NodeId, name: &[u8]) -> bool {
    anchor_bytes(tree, nid) == Some(name)
}

pub(super) fn find_anchor_for_alias(
    tree: &CstTree,
    alias_nid: NodeId,
) -> Result<(String, NodeId), EE> {
    let tid = tree.first_token(alias_nid).ok_or(EE::InvalidTarget)?;
    let name_bytes = tree
        .token_bytes(tid)
        .strip_prefix(b"*")
        .ok_or(EE::SyntaxError)?;
    let name = String::from(core::str::from_utf8(name_bytes).map_err(|_| EE::SyntaxError)?);
    let doc = enclosing_document(tree, alias_nid).ok_or(EE::InvalidTarget)?;
    let mut latest = None;
    walk_preorder(tree, vec![doc], |cur| {
        if cur == alias_nid {
            return false;
        }
        if has_anchor(tree, cur, name_bytes) {
            latest = Some(cur);
        }
        true
    });
    Ok((name, latest.ok_or(EE::SyntaxError)?))
}

fn find_live_aliases_for_anchors(
    tree: &CstTree,
    doc: NodeId,
    targets: &[(NodeId, String)],
) -> Vec<Vec<NodeId>> {
    let mut target_by_nid: BTreeMap<NodeId, usize> = BTreeMap::new();
    let mut active: BTreeMap<&[u8], Option<usize>> = BTreeMap::new();
    for (idx, (nid, name)) in targets.iter().enumerate() {
        target_by_nid.insert(*nid, idx);
        active.insert(name.as_bytes(), None);
    }
    let mut refs_by_target: Vec<Vec<NodeId>> = vec![Vec::new(); targets.len()];
    walk_preorder(tree, vec![doc], |cur| {
        if let Some(name) = anchor_bytes(tree, cur)
            && let Some(slot) = active.get_mut(name)
        {
            *slot = target_by_nid.get(&cur).copied();
        } else if tree.is_kind(cur, SK::YAML_ALIAS)
            && let Some(name) = alias_bytes(tree, cur)
            && let Some(&Some(idx)) = active.get(name)
        {
            refs_by_target[idx].push(cur);
        }
        true
    });
    refs_by_target
}

pub(super) fn find_inherited_merge_entry(
    tree: &CstTree,
    map_nid: NodeId,
    key: &str,
) -> Result<Option<(NodeId, String)>, EE> {
    let mut found = None;
    walk_merge_entries(tree, map_nid, |en, cid, anc| {
        if decoded_entry_key(tree, cid).is_some_and(|k| k.as_ref() == key.as_bytes()) {
            found = Some((en, String::from(anc)));
            return false;
        }
        true
    })?;
    Ok(found)
}

pub(super) fn materialize_alias_site(
    tree: &mut CstTree,
    alias_site: NodeId,
    anchor_node: NodeId,
) -> Result<NodeId, EE> {
    let mut budget = CloneBudget::default();
    materialize_alias_site_budgeted(tree, alias_site, anchor_node, &mut budget)
}

fn materialize_alias_site_budgeted(
    tree: &mut CstTree,
    alias_site: NodeId,
    anchor_node: NodeId,
    budget: &mut CloneBudget,
) -> Result<NodeId, EE> {
    if tree.is_ancestor_of(anchor_node, alias_site) {
        return Err(EE::SyntaxError);
    }
    budget.charge_subtree(tree, anchor_node)?;
    let (parent, slot) = node_parent_and_slot(tree, alias_site)?;
    check_yaml_depth_for_subtree(tree, parent, tree, anchor_node)?;
    let (in_flow, is_entry) = (
        tree.node_has_flag(parent, NF::FLOW),
        tree.kind_of(parent).is_some_and(SK::is_entry_or_item),
    );
    let (nl, step, skip_anc) = (
        detect_newline_with_ancestors(tree, alias_site),
        YamlCstAdapter::detect_indent_step(tree, alias_site),
        node_anchor_token(tree, anchor_node),
    );
    let (alias_lead, alias_trail) = node_outer_trivia(tree, alias_site);
    let alias_inline = tree
        .last_token(alias_site)
        .map(|t| extract_same_line_comments(tree, t))
        .unwrap_or_default();
    let (anc_is_block, anc_is_bs) = (
        is_block_container(tree, anchor_node),
        is_block_scalar_node(tree, anchor_node),
    );

    BatchEditor::run(tree, |ed| {
        let new_nid = if in_flow && (anc_is_block || anc_is_bs) {
            build_flow_from_node(ed, anchor_node, &alias_lead, &alias_trail, true, 0)?
        } else if anc_is_block {
            let src_col = block_indent_col(ed.tree(), anchor_node) as isize;
            let dst_col = if is_entry {
                ensure_sep_nl_with_inline(ed, parent, alias_inline, nl)?;
                node_base_indent_col(ed.tree(), parent) + step
            } else {
                node_base_indent_col(ed.tree(), alias_site)
            };
            let first_body_lead = ed
                .tree()
                .children_of(anchor_node)
                .iter()
                .find_map(|c| {
                    c.as_token()
                        .filter(|&t| Some(t) != skip_anc)
                        .or_else(|| c.as_node().and_then(|n| ed.tree().first_token(n)))
                })
                .map(|t| ed.tree().leading_trivia(t).to_vec())
                .unwrap_or_default();
            let (_, mut last_body_trail) = node_outer_trivia(ed.tree(), anchor_node);
            if is_node_missing_nl(ed.tree(), anchor_node, &last_body_trail) {
                last_body_trail.push(ed.nl(nl)?);
            }
            let cloned = clone_subtree(
                ed,
                None,
                anchor_node,
                skip_anc,
                &first_body_lead,
                &last_body_trail,
            )?;
            shift_yaml_subtree_indent(ed, cloned, dst_col as isize - src_col, dst_col + 1, true)?;
            cloned
        } else {
            let mut out_trail = alias_trail;
            let cloned = if anc_is_bs {
                clone_and_patch_block_scalar(
                    ed,
                    None,
                    anchor_node,
                    skip_anc,
                    &alias_lead,
                    &mut out_trail,
                )?
            } else {
                clone_subtree(ed, None, anchor_node, skip_anc, &alias_lead, &out_trail)?
            };
            if !in_flow {
                let (sb, db) = (
                    node_base_indent_col(ed.tree(), anchor_node) as isize,
                    node_base_indent_col(ed.tree(), parent) as isize,
                );
                shift_yaml_subtree_indent(ed, cloned, db - sb, (db.max(0) as usize) + 1, false)?;
            }
            cloned
        };
        ed.replace_subtree(parent, slot, ChildId::node(new_nid)?);
        Ok(new_nid)
    })
}

pub(super) fn materialize_inherited_entry(
    tree: &mut CstTree,
    target_map: NodeId,
    source_entry: NodeId,
) -> Result<NodeId, EE> {
    let mut budget = CloneBudget::default();
    materialize_inherited_entry_budgeted(tree, target_map, source_entry, &mut budget)
}

fn materialize_inherited_entry_budgeted(
    tree: &mut CstTree,
    target_map: NodeId,
    source_entry: NodeId,
    budget: &mut CloneBudget,
) -> Result<NodeId, EE> {
    if tree.is_ancestor_of(source_entry, target_map) {
        return Err(EE::SyntaxError);
    }
    budget.charge_subtree(tree, source_entry)?;
    check_yaml_depth_for_subtree(tree, target_map, tree, source_entry)?;
    let (src_map, nl) = (
        tree.parent_of(source_entry),
        detect_newline_with_ancestors(tree, target_map),
    );
    let skip_val_anc =
        entry_value_node(tree, source_entry).and_then(|vn| node_anchor_token(tree, vn));
    if is_delimited_flow_container(tree, target_map) {
        let insert_idx = resolve_yaml_insert_index(tree, target_map, Position::Last)?;
        let ml = is_multiline_interior(tree, target_map);
        let dst_col = node_base_indent_col(tree, target_map)
            + YamlCstAdapter::detect_indent_step(tree, target_map);
        return BatchEditor::run(tree, |ed| {
            let (lead, trail) = flow_item_trivia(ed, ml, dst_col, nl)?;
            let kn = entry_key_node(ed.tree(), source_entry).ok_or(EE::InvalidTarget)?;
            let vn = entry_value_node(ed.tree(), source_entry).ok_or(EE::InvalidTarget)?;
            let fk = build_flow_from_node(ed, kn, &lead, &[], true, 0)?;
            let cl = if ed.tree().is_kind(kn, SK::YAML_ALIAS) {
                vec![ed.sp()?]
            } else {
                Vec::new()
            };
            let fv = build_flow_from_node(ed, vn, &[], &trail, true, 0)?;
            let sp = ed.sp()?;
            let new_en = synth_mapping_entry(ed, SK::ENTRY, NF::FLOW, fk, &cl, &[sp], fv)?;
            DF::insert_item(ed, target_map, insert_idx, new_en, true)?;
            Ok(new_en)
        });
    }
    let dst_col = block_indent_col(tree, target_map) as isize;
    let prev = DF::last_item_index(tree, target_map).and_then(|i| tree.child_node(target_map, i));
    let src_is_flow = is_delimited_flow_container(tree, src_map);
    BatchEditor::run(tree, |ed| {
        let new_en = if src_is_flow {
            let kn = entry_key_node(ed.tree(), source_entry).ok_or(EE::InvalidTarget)?;
            let vn = entry_value_node(ed.tree(), source_entry).ok_or(EE::InvalidTarget)?;
            let skip_key_anc = node_anchor_token(ed.tree(), kn);
            let val_empty = ed.tree().is_kind(vn, SK::SCALAR)
                && scalar_payload_token(ed.tree(), vn)
                    .is_some_and(|(_, t)| ed.tree().token_bytes(t).is_empty())
                && node_decorations(ed.tree(), vn)
                    .into_iter()
                    .all(|t| Some(t) == skip_val_anc);
            let colon_sp = key_ends_with_unspaced_prop(ed.tree(), kn, false)
                || ed.tree().is_kind(kn, SK::YAML_ALIAS);
            let (lead, trail) = (
                spaces_trivia(ed, dst_col.max(0) as usize, false)?,
                vec![ed.nl(nl)?],
            );
            let new_k = clone_subtree(ed, None, kn, skip_key_anc, &lead, &[])?;
            let cl = if colon_sp { vec![ed.sp()?] } else { Vec::new() };
            let ct = if val_empty {
                Vec::new()
            } else {
                vec![ed.sp()?]
            };
            let new_v = clone_subtree(ed, None, vn, skip_val_anc, &[], &trail)?;
            synth_mapping_entry(ed, SK::ENTRY, 0, new_k, &cl, &ct, new_v)?
        } else {
            let src_col = if is_block_container(ed.tree(), src_map) {
                block_indent_col(ed.tree(), src_map) as isize
            } else {
                0
            };
            let skip_anc_had_nl =
                skip_val_anc.is_some_and(|t| has_nl(ed.tree().trailing_trivia(t)));
            let lead = spaces_trivia(ed, src_col.max(0) as usize, false)?;
            let trail = if is_node_missing_nl(ed.tree(), source_entry, &[]) {
                vec![ed.nl(nl)?]
            } else {
                Vec::new()
            };
            let skip = DF::item_comma_token(ed.tree(), source_entry).or(skip_val_anc);
            let cloned = clone_subtree(ed, None, source_entry, skip, &lead, &trail)?;
            if skip_anc_had_nl && let Some(sep) = entry_sep_token(ed.tree(), cloned) {
                ensure_trailing_nl(ed, cloned, sep, nl, true)?;
            }
            shift_yaml_subtree_indent(
                ed,
                cloned,
                dst_col - src_col,
                (dst_col.max(0) as usize) + 1,
                true,
            )?;
            cloned
        };
        if let Some(p) = prev {
            ensure_node_ends_with_nl(ed, p, nl)?;
        }
        ed.push_child(target_map, ChildId::node(new_en)?);
        Ok(new_en)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::formats::yaml::cst::parse::DEFAULT_YAML_MAX_DEPTH;
    use crate::formats::yaml::cst::parse_yaml_cst;
    use crate::model::cst::source::SourceBuf;

    fn find_entry_by_key(tree: &CstTree, key: &[u8]) -> NodeId {
        (0..tree.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| {
                tree.is_kind(n, SK::ENTRY)
                    && ChildId::node(n)
                        .ok()
                        .and_then(|cid| decoded_entry_key(tree, cid))
                        .is_some_and(|k| k.as_ref() == key)
            })
            .expect("entry with key present")
    }

    fn nested_flow_seq(depth: usize, inner: &str) -> String {
        let mut s = String::with_capacity(depth * 2 + inner.len());
        for _ in 0..depth {
            s.push('[');
        }
        s.push_str(inner);
        for _ in 0..depth {
            s.push(']');
        }
        s
    }

    fn assert_prepare_fails_atomically(
        src: &[u8],
        find_target: impl FnOnce(&CstTree) -> ChildId,
        kind: MK,
        expected: EE,
    ) {
        let mut tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap())
            .expect("test YAML must parse into CST");
        let orig_bytes = tree.render();
        let orig_nodes = tree.nodes().len();
        let target = find_target(&tree);
        let mut unshared = Vec::new();
        assert_eq!(
            prepare_mutation(&mut tree, target, kind, true, &mut unshared),
            Err(expected),
        );
        assert!(unshared.is_empty(), "expected no unshare events on failure");
        assert_eq!(
            tree.render(),
            orig_bytes,
            "CST output must remain completely untouched on failure"
        );
        assert_eq!(
            tree.nodes().len(),
            orig_nodes,
            "CST node slab must remain completely untouched on failure"
        );
    }

    #[test]
    fn prepare_mutation_atomic_when_target_alias_succeeds_and_enclosing_anchor_fails() {
        // 1. Cascading height growth: materializing `*leaf` inside `&outer` raises `outer`'s
        //    height from 1 to 2, causing `*outer` at depth `DEFAULT_YAML_MAX_DEPTH - 1` to fail
        //    depth validation even though it passed prior to `*leaf` materialization.
        let deep_ref = nested_flow_seq(DEFAULT_YAML_MAX_DEPTH - 2, "*outer");
        let cascading =
            alloc::format!("leaf: &leaf [1]\nouter: &outer {{ a: *leaf }}\nd: {deep_ref}\n");
        let pre = parse_yaml_cst(SourceBuf::from_utf8(cascading.as_bytes().to_vec()).unwrap())
            .expect("cascading YAML parses");
        let outer_node = entry_value_node(&pre, find_entry_by_key(&pre, b"outer")).unwrap();
        let outer_alias = (0..pre.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| {
                pre.is_kind(n, SK::YAML_ALIAS) && alias_bytes(&pre, n) == Some(b"outer".as_slice())
            })
            .expect("`*outer` alias present");
        let (alias_parent, _) = node_parent_and_slot(&pre, outer_alias).unwrap();
        assert!(
            check_yaml_depth_for_subtree(&pre, alias_parent, &pre, outer_node).is_ok(),
            "pre-mutation depth must pass so failure is strictly due to cascading growth"
        );
        assert_prepare_fails_atomically(
            cascading.as_bytes(),
            |t| {
                let en = find_entry_by_key(t, b"a");
                ChildId::node(entry_value_node(t, en).unwrap()).unwrap()
            },
            MK::ValueReplace,
            EE::Limit(CstLimitError::NodeLimitExceeded),
        );

        // 2. Enclosing `&outer` already exceeds depth at `*outer` while `target_alias` succeeds.
        let static_overflow =
            alloc::format!("leaf: &leaf 1\nouter: &outer {{ a: *leaf, b: [1] }}\nd: {deep_ref}\n");
        assert_prepare_fails_atomically(
            static_overflow.as_bytes(),
            |t| {
                let en = find_entry_by_key(t, b"a");
                ChildId::node(entry_value_node(t, en).unwrap()).unwrap()
            },
            MK::ValueReplace,
            EE::Limit(CstLimitError::NodeLimitExceeded),
        );
    }

    #[test]
    fn prepare_mutation_atomic_on_nested_anchor_and_merge_cascading_failures() {
        // 1. Nested-anchor cascading growth: unsharing `*inner` inside `nest: [*inner]` grows
        //    `&outer` from height 2 to height 3, pushing `*outer` over `DEFAULT_YAML_MAX_DEPTH`.
        let deep_outer = nested_flow_seq(DEFAULT_YAML_MAX_DEPTH - 3, "*outer");
        let nested_growth = alloc::format!(
            "outer: &outer {{ inner: &inner [1], nest: [*inner] }}\nd: {deep_outer}\n"
        );
        let pre = parse_yaml_cst(SourceBuf::from_utf8(nested_growth.as_bytes().to_vec()).unwrap())
            .expect("nested-growth YAML parses");
        let outer_node = entry_value_node(&pre, find_entry_by_key(&pre, b"outer")).unwrap();
        let outer_alias = (0..pre.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| {
                pre.is_kind(n, SK::YAML_ALIAS) && alias_bytes(&pre, n) == Some(b"outer".as_slice())
            })
            .expect("`*outer` alias present");
        let (alias_parent, _) = node_parent_and_slot(&pre, outer_alias).unwrap();
        assert!(
            check_yaml_depth_for_subtree(&pre, alias_parent, &pre, outer_node).is_ok(),
            "pre-mutation depth must pass so failure is strictly due to inner->outer growth"
        );
        assert_prepare_fails_atomically(
            nested_growth.as_bytes(),
            |t| {
                let en = find_entry_by_key(t, b"inner");
                ChildId::node(entry_value_node(t, en).unwrap()).unwrap()
            },
            MK::ValueReplace,
            EE::Limit(CstLimitError::NodeLimitExceeded),
        );

        // 2. `target_alias` (`*leaf`) and `anchored` (`copy: *outer`) both succeed, then
        //    `pending_merge_map` expansion into deeply nested `&outer` exceeds depth limit.
        let deep_merged = nested_flow_seq(
            DEFAULT_YAML_MAX_DEPTH - 3,
            "&outer { <<: *base, target_key: *leaf }",
        );
        let anchored_into_merge = alloc::format!(
            "leaf: &leaf 2\nbase: &base {{ target_key: 1, z: [[1]] }}\nd: {deep_merged}\ncopy: *outer\n"
        );
        assert_prepare_fails_atomically(
            anchored_into_merge.as_bytes(),
            |t| {
                let m_map = (0..t.nodes().len() as u32)
                    .map(NodeId)
                    .find(|&n| t.is_kind(n, SK::MAPPING) && t.node_has_flag(n, NF::MERGED_MAP))
                    .expect("merged mapping `outer` present");
                let en = t
                    .children_of(m_map)
                    .iter()
                    .filter_map(|c| c.as_node())
                    .find(|&n| t.is_kind(n, SK::ENTRY))
                    .expect("direct `target_key` entry present in `outer`");
                ChildId::node(en).unwrap()
            },
            MK::DeleteEntry,
            EE::Limit(CstLimitError::NodeLimitExceeded),
        );
    }

    #[test]
    fn prepare_mutation_rejects_cyclic_and_oversized_merge_walks_atomically() {
        let cyclic_cases: &[&[u8]] = &[
            b"a: &a { x: 1 }\nm: { x: 2, <<: &s [*a, *s] }\n",
            b"a: &a { x: 1 }\nm: &m { x: 2, <<: &s [*a, *s] }\nr: *m\n",
            b"a: &a { x: 1 }\nm: { x: 2, <<: [*a, &c { <<: *c }] }\n",
            b"a: &a { x: 1 }\nm: &m { x: 2, <<: [*a, &c { <<: *c }] }\nr: *m\n",
        ];
        for &src in cyclic_cases {
            assert_prepare_fails_atomically(
                src,
                |t| {
                    let m_map = (0..t.nodes().len() as u32)
                        .map(NodeId)
                        .find(|&n| t.is_kind(n, SK::MAPPING) && t.node_has_flag(n, NF::MERGED_MAP))
                        .expect("merged mapping `m` present");
                    let x_entry = t
                        .children_of(m_map)
                        .iter()
                        .filter_map(|c| c.as_node())
                        .find(|&n| t.is_kind(n, SK::ENTRY))
                        .expect("direct `x` entry present in `m`");
                    ChildId::node(x_entry).unwrap()
                },
                MK::DeleteEntry,
                EE::SyntaxError,
            );
        }

        // More than 64 visited merge nodes must fail with `NodeLimitExceeded` instead of
        // silently truncating.
        let mut oversized = String::from("a: &a { x: 1 }\nm: { x: 2, <<: [*a");
        for _ in 0..64 {
            oversized.push_str(", {}");
        }
        oversized.push_str("] }\n");
        assert_prepare_fails_atomically(
            oversized.as_bytes(),
            |t| {
                let m_map = (0..t.nodes().len() as u32)
                    .map(NodeId)
                    .find(|&n| t.is_kind(n, SK::MAPPING) && t.node_has_flag(n, NF::MERGED_MAP))
                    .expect("merged mapping `m` present");
                let x_entry = t
                    .children_of(m_map)
                    .iter()
                    .filter_map(|c| c.as_node())
                    .find(|&n| t.is_kind(n, SK::ENTRY))
                    .expect("direct `x` entry present in `m`");
                ChildId::node(x_entry).unwrap()
            },
            MK::DeleteEntry,
            EE::Limit(CstLimitError::NodeLimitExceeded),
        );
    }
}
