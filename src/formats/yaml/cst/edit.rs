//! YAML 1.2 [`CstEditDriver`] implementation: path resolution, style-preserving value edits,
//! insertions, comment-policy deletions, renames, reorders, Δ-indent `move_node`, and
//! `Flow <-> Block` layout conversions.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::BTreeMap;
use alloc::{format, string::String, vec, vec::Vec};

use super::anchors::{
    anchor_name_of, enclosing_anchor_name, find_anchor_for_alias, find_inherited_merge_entry,
    materialize_alias_site, materialize_inherited_entry, prepare_mutation, walk_preorder,
};
use super::build::{
    YamlBuildCtx, YamlValueBuilder, clone_node_decorations, format_scalar_value,
    is_block_scalar_node, shift_yaml_subtree_indent,
};
use super::facts::{
    check_scalar_tag_compat, doc_start_marker, empty_lead_needs_nl, ensure_doc_marker_sep,
    guard_yaml_root_bom, is_empty_null_scalar, mutate_yaml_comment, mutate_yaml_decoration,
    next_token_needs_nl, reconcile_prev_sep_trivia,
};
use super::format::{format_block_to_flow, format_flow_to_block};
use super::parse::{DEFAULT_YAML_MAX_DEPTH, parse_yaml_cst};
use super::project::{YamlReadOptions, decode_scalar_token, project_yaml_document_tape};
use super::scalar::{
    Chomping, ScalarFmtCtx, YamlScalarStyle as YSS, format_yaml_string_ctx,
    parse_block_scalar_header,
};
use super::{
    YamlCstAdapter, alias_bytes, anchor_bytes, block_indent_col, compact_next_entry,
    compact_old_first, detect_token_style, entry_colon_token, entry_key_node, entry_sep_token,
    entry_value_node, extract_same_line_comments, flow_item_trivia, flow_open_punct_index,
    has_nl_byte, is_block_container, is_compact_in_seq_item, is_delimited_flow_container,
    is_flow_container, is_node_missing_nl, is_punct, key_ends_with_unspaced_prop,
    node_base_indent_col, node_decorations, node_tag_token, pack_container_meta, parent_dash_token,
    prepend_first_token_indent, push_spaces_trivia, root_value_node, scalar_payload_token,
    spaces_trivia, style_from_flags, token_style,
};
use crate::model::TreeTape;
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit as FE, FactSelector as FS, InsertSpec as IS,
    MutationKind, Position, UnshareEvent, ValueSpec as VS, impl_driver_delegates, patch_caps,
};
use crate::model::cst::editor::{BatchEditor, TapeProvenance};
use crate::model::cst::helpers::{
    any_subtree_node, apply_hoisted_comment, check_depth_limit, clone_subtree,
    compute_hoisted_comment, delete_with_hoist, detect_newline_with_ancestors, ends_with_nl_byte,
    ensure_trailing_nl, has_comment, has_nl, is_noop_move, move_slot_in_parent, node_outer_trivia,
    node_parent_and_slot, pop_trailing_hws, render_subtree_doc, replace_single_token,
    resolve_container_entry_slot, resolve_entry_in_container, resolve_flow_index_val,
    resolve_value_node, splice_reordered_slots, tree_subtree_height, validate_cst_bytes,
    validate_move_pair, validate_permutation, value_spec_depth,
};
use crate::model::cst::layout::{DelimitedFlow as DF, EditError as EE, IndentedBlock as IB};
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{
    ChildId, CstTree, IndexKeyKind, NodeId, TokenId, TriviaKind as TrK, TriviaPiece,
    node_flags as NF, token_flags as TF,
};
use crate::model::cst::trivia::{CommentPolicy, classify_item_leading, is_multiline_interior};
use crate::model::cst::{SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::TreeFacts;

fn unshare_with(
    allow: bool,
    anchor: String,
    reason: &'static str,
    unshared: &mut Vec<UnshareEvent>,
    f: impl FnOnce() -> Result<NodeId, EE>,
) -> Result<NodeId, EE> {
    if !allow {
        return Err(EE::AliasUnshare);
    }
    let nid = f()?;
    unshared.push(UnshareEvent { anchor, reason });
    Ok(nid)
}

impl CstEditDriver for YamlCstAdapter {
    impl_driver_delegates!(
        fn parse(&self, src: SourceBuf) -> Result<CstTree, EE> = parse_yaml_cst(src, DEFAULT_YAML_MAX_DEPTH);
        fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EE> = validate_cst_bytes(bytes, |s| parse_yaml_cst(s, DEFAULT_YAML_MAX_DEPTH), |t| (0..super::document_nodes(t).len()).try_for_each(|i| project_yaml_document_tape(t, i, YamlReadOptions::for_source_len(t.source().len())).map(|_| ())));
        fn project_tape<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> = project_yaml_document_tape(tree, 0, YamlReadOptions::for_source_len(tree.source().len()));
        fn project_tape_all_keys<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> = project_yaml_document_tape(tree, 0, YamlReadOptions { dup_policy: super::DuplicateKeyPolicy::All, ..YamlReadOptions::for_source_len(tree.source().len()) });
        fn patch_caps(&self) -> u8 = patch_caps::MERGE_GUARDS;
        fn is_merge_guarded(&self, tree: &CstTree, prov: TapeProvenance, is_key: bool) -> bool = yaml_prov_is_guarded(tree, prov, is_key);
        fn extract_subtree_doc(&self, tree: &CstTree, nid: NodeId, _last: Option<EditStep<'_>>) -> Option<(Vec<u8>, bool)> = yaml_extract_subtree_doc(tree, nid);
        fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> = root_value_node(tree);
        fn prepare_mutation(&self, tree: &mut CstTree, target: ChildId, kind: MutationKind, allow_unshare: bool, unshared: &mut Vec<UnshareEvent>) -> Result<ChildId, EE> = prepare_mutation(tree, target, kind, allow_unshare, unshared);
        fn replace_raw(&self, tree: &mut CstTree, target: ChildId, raw: &str) -> Result<(), EE> = self.set(tree, target, VS::Raw(String::from(raw)));
        fn flow_to_block(&self, tree: &mut CstTree, target: ChildId, indent: usize, tab: bool) -> Result<(), EE> = { if tab { return Err(EE::LayoutConflict); } let nid = resolve_value_node(tree, target, entry_value_node)?; BatchEditor::run(tree, |ed| format_flow_to_block(ed, nid, indent.max(1))) };
        fn block_to_flow(&self, tree: &mut CstTree, target: ChildId) -> Result<(), EE> = { let nid = resolve_value_node(tree, target, entry_value_node)?; BatchEditor::run(tree, |ed| format_block_to_flow(ed, nid)) };
        fn reflow_root(&self, tree: &mut CstTree, indent: usize, tab: bool) -> Result<(), EE> = match root_value_node(tree) { Some(rv) if is_flow_container(tree, rv) => self.flow_to_block(tree, ChildId::node(rv)?, indent, tab), _ => Ok(()) };
    );

    fn resolve_step(
        &self,
        tree: &mut CstTree,
        cur: NodeId,
        step: EditStep<'_>,
    ) -> Result<NodeId, EE> {
        match (tree.kind_of(cur).ok_or(EE::InvalidTarget)?, step) {
            (SK::MAPPING, EditStep::Key(k)) => {
                let en = find_yaml_entry(tree, cur, k).ok_or(EE::NotFound)?;
                entry_value_node(tree, en).ok_or(EE::InvalidTarget)
            }
            (SK::SEQUENCE, EditStep::Index(i)) => {
                resolve_flow_index_val(tree, cur, i, entry_value_node)
            }
            _ => Err(EE::NotFound),
        }
    }

    fn resolve_step_mut(
        &self,
        tree: &mut CstTree,
        mut cur: NodeId,
        step: EditStep<'_>,
        allow: bool,
        unshared: &mut Vec<UnshareEvent>,
    ) -> Result<NodeId, EE> {
        if tree.is_kind(cur, SK::YAML_ALIAS) {
            let (name, anc) = find_anchor_for_alias(tree, cur)?;
            cur = unshare_with(
                allow,
                name,
                "unshared alias during path traversal",
                unshared,
                || materialize_alias_site(tree, cur, anc),
            )?;
        }
        match (self.resolve_step(tree, cur, step), step) {
            (Ok(next), _) => Ok(next),
            (Err(EE::NotFound), EditStep::Key(k))
                if tree.is_kind(cur, SK::MAPPING) && tree.node_has_flag(cur, NF::MERGED_MAP) =>
            {
                let (src_en, anc) =
                    find_inherited_merge_entry(tree, cur, k)?.ok_or(EE::NotFound)?;
                unshare_with(
                    allow,
                    anc,
                    "materialized inherited merge key",
                    unshared,
                    || {
                        let en = materialize_inherited_entry(tree, cur, src_en)?;
                        entry_value_node(tree, en).ok_or(EE::InvalidTarget)
                    },
                )
            }
            (Err(e), _) => Err(e),
        }
    }

    fn resolve_provenance_mut(
        &self,
        tree: &mut CstTree,
        prov: TapeProvenance,
        allow: bool,
        unshared: &mut Vec<UnshareEvent>,
    ) -> Result<ChildId, EE> {
        let nid = match prov {
            TapeProvenance::Direct(cid) => {
                return tree
                    .is_child_reachable_from_root(cid)
                    .then_some(cid)
                    .ok_or(EE::NotFound);
            }
            TapeProvenance::YamlAlias {
                alias_site: a,
                anchor_node: b,
            } => {
                if !tree.is_node_reachable_from_root(a) || !tree.is_node_reachable_from_root(b) {
                    return Err(EE::NotFound);
                }
                let name = anchor_name_of(tree, b).unwrap_or_default();
                unshare_with(allow, name, "unshared YAML alias target", unshared, || {
                    materialize_alias_site(tree, a, b)
                })?
            }
            TapeProvenance::YamlInherited {
                target_map: m,
                source_node: s,
            } => {
                if !tree.is_node_reachable_from_root(m) || !tree.is_node_reachable_from_root(s) {
                    return Err(EE::NotFound);
                }
                let anc = enclosing_anchor_name(tree, s).unwrap_or_default();
                unshare_with(
                    allow,
                    anc,
                    "materialized inherited merge key",
                    unshared,
                    || {
                        let en = materialize_inherited_entry(tree, m, s)?;
                        entry_value_node(tree, en).ok_or(EE::InvalidTarget)
                    },
                )?
            }
        };
        Ok(ChildId::node(nid)?)
    }

    fn set(&self, tree: &mut CstTree, target: ChildId, value: VS) -> Result<(), EE> {
        let val_nid = resolve_value_node(tree, target, entry_value_node)?;
        let (parent, child_idx) = node_parent_and_slot(tree, val_nid)?;
        let in_flow = tree.node_has_flag(parent, NF::FLOW);
        let missing_colon = matches!(tree.kind_of(parent), Some(SK::ENTRY | SK::YAML_MERGE_KEY))
            && entry_colon_token(tree, parent).is_none();

        if !missing_colon
            && tree.is_kind(val_nid, SK::SCALAR)
            && value.is_scalar()
            && let Some((slot, tid)) = scalar_payload_token(tree, val_nid)
        {
            return self
                .set_scalar_in_place(tree, val_nid, parent, child_idx, slot, tid, in_flow, &value);
        }

        let parsed_raw = match &value {
            VS::Raw(raw) => Some(self.validate_raw_value(raw)?),
            _ => None,
        };
        if let Some(ref parsed) = parsed_raw
            && let Some(rv) = root_value_node(parsed)
        {
            check_yaml_depth_for_subtree(tree, parent, parsed, rv)?;
        } else {
            check_yaml_depth_for_value(tree, parent, &value)?;
        }
        let raw_rv = parsed_raw
            .as_ref()
            .and_then(|p| root_value_node(p).map(|rv| (p, rv)));
        let raw_is_block = raw_rv.is_some_and(|(p, rv)| is_block_container(p, rv));
        if in_flow && (raw_is_block || raw_rv.is_some_and(|(p, rv)| is_block_scalar_node(p, rv))) {
            return Err(EE::LayoutConflict);
        }

        let decs = node_decorations(tree, val_nid);
        if let Some(tag_tid) = node_tag_token(tree, val_nid) {
            if let Some((parsed, rv)) = raw_rv
                && parsed.is_kind(rv, SK::SCALAR)
                && node_tag_token(parsed, rv).is_none()
                && let Some((_, pt)) = scalar_payload_token(parsed, rv)
            {
                check_scalar_tag_compat(
                    tree,
                    val_nid,
                    tree.token_bytes(tag_tid),
                    parsed.token_bytes(pt),
                    token_style(parsed, pt),
                    node_base_indent_col(parsed, rv),
                )?;
            } else if value.is_scalar() {
                let sctx = ScalarFmtCtx {
                    flow: in_flow,
                    policy: self.quoting_policy(),
                    block_indent: 0,
                    indent_step: Self::detect_indent_step(tree, val_nid),
                    nl: b"\n",
                };
                let (_, flags, bytes) = format_scalar_value(&value, None, None, sctx)?;
                check_node_tag_bytes(tree, val_nid, flags, &bytes, 0)?;
            }
        }
        let is_entry = tree.kind_of(parent).is_some_and(SK::is_entry_or_item);
        let replacing_block = !in_flow
            && match &value {
                VS::Array(a) => !a.is_empty(),
                VS::Object(o) => !o.is_empty(),
                VS::Raw(_) => raw_is_block,
                _ => false,
            };
        let (mut lead, mut trail) = node_outer_trivia(tree, val_nid);
        if is_block_container(tree, val_nid) && !replacing_block && is_entry {
            lead.clear();
        }
        if trail.is_empty()
            && is_empty_null_scalar(tree, val_nid)
            && let Some(&last_dec) = decs.last()
        {
            trail = tree.trailing_trivia(last_dec).to_vec();
        }
        let last_bs = tree
            .last_token(val_nid)
            .is_some_and(|t| ends_with_nl_byte(tree.token_bytes(t)));
        let next_needs_nl =
            !in_flow && !replacing_block && next_token_needs_nl(tree, parent, child_idx);
        let ctx = YamlBuildCtx::for_value_slot(tree, parent, *self);

        BatchEditor::run(tree, |ed| {
            ensure_empty_lead_nl(
                ed,
                &mut lead,
                in_flow,
                is_entry,
                ctx.indent_col + ctx.indent_step,
                ctx.nl,
            )?;
            if (last_bs || next_needs_nl) && !has_nl(&trail) {
                trail.push(ed.nl(ctx.nl)?);
            }
            if trail.first().is_some_and(|p| p.kind().is_comment()) {
                trail.insert(0, ed.sp()?);
            }
            if is_entry && let Some(sep) = entry_sep_token(ed.tree(), parent) {
                if replacing_block && decs.is_empty() {
                    ensure_trailing_nl(ed, parent, sep, ctx.nl, true)?;
                } else if !replacing_block
                    && let Some(old_tr) = reconcile_prev_sep_trivia(ed, parent, sep, true)?
                {
                    if let Some(np) = old_tr.iter().position(|p| p.kind() == TrK::Newline) {
                        if has_comment(&old_tr[..np]) {
                            trail = old_tr[..np].to_vec();
                            trail.push(ed.nl(ctx.nl)?);
                        }
                    } else if trail.is_empty() {
                        trail = old_tr;
                    }
                }
            } else if let Some(dm) = doc_start_marker(ed.tree(), parent, child_idx) {
                ensure_doc_marker_sep(ed, parent, dm, replacing_block, ctx.nl)?;
            }
            let synth_colon = if missing_colon {
                Some(if in_flow {
                    let c_lead = if entry_key_node(ed.tree(), parent)
                        .is_some_and(|kn| key_ends_with_unspaced_prop(ed.tree(), kn, true))
                    {
                        vec![ed.sp()?]
                    } else {
                        Vec::new()
                    };
                    let sp = ed.sp()?;
                    ed.synth_punct(b":", &c_lead, &[sp])?
                } else {
                    if let Some(key_nid) = entry_key_node(ed.tree(), parent) {
                        ensure_node_ends_with_nl(ed, key_nid, ctx.nl)?;
                    }
                    let c_lead = spaces_trivia(ed, ctx.indent_col, false)?;
                    let tr = if replacing_block && decs.is_empty() {
                        ed.nl(ctx.nl)?
                    } else {
                        ed.sp()?
                    };
                    ed.synth_punct(b":", &c_lead, &[tr])?
                })
            } else {
                None
            };
            let bctx = if replacing_block && is_entry {
                ctx.child_block()
            } else {
                ctx
            };
            let mut builder = YamlValueBuilder { ed, adapter: *self };
            let new_val = match parsed_raw {
                Some(parsed) => builder.build_parsed_raw(bctx, &parsed, decs, lead, trail)?,
                None => builder.build_value(bctx, 0, &value, decs, lead, trail)?,
            };
            let new_cid = ChildId::node(new_val)?;
            if let Some(colon_cid) = synth_colon {
                ed.splice_children(parent, child_idx..child_idx + 1, vec![colon_cid, new_cid]);
            } else {
                ed.replace_subtree(parent, child_idx, new_cid);
            }
            Ok(())
        })
    }

    fn insert(
        &self,
        tree: &mut CstTree,
        container: ChildId,
        pos: Position,
        spec: IS,
    ) -> Result<NodeId, EE> {
        let c_nid = container.as_node().ok_or(EE::InvalidTarget)?;
        let ckind = tree.kind_of(c_nid).ok_or(EE::InvalidTarget)?;
        if !matches!(ckind, SK::MAPPING | SK::SEQUENCE) {
            return Err(EE::InvalidTarget);
        }
        let is_flow = is_delimited_flow_container(tree, c_nid);
        if !is_flow && !is_block_container(tree, c_nid) {
            return Err(EE::InvalidTarget);
        }
        check_yaml_depth_for_insert(self, tree, c_nid, &spec)?;
        let new_en = if is_flow && DF::first_item_index(tree, c_nid).is_none() && {
            let p = tree.parent_of(c_nid);
            tree.kind_of(p).is_some_and(SK::is_entry_or_item) && !tree.node_has_flag(p, NF::FLOW)
        } {
            let (parent, step, nl, decs) = (
                tree.parent_of(c_nid),
                Self::detect_indent_step(tree, c_nid),
                detect_newline_with_ancestors(tree, c_nid),
                node_decorations(tree, c_nid),
            );
            let child_col = node_base_indent_col(tree, parent) + step;
            let tail_comment = tree
                .last_token(c_nid)
                .map(|lt| extract_same_line_comments(tree, lt))
                .unwrap_or_default();
            let ctx = YamlBuildCtx {
                flow: false,
                multiline_flow: false,
                indent_col: child_col,
                indent_step: step,
                nl,
                quoting: self.quoting_policy(),
            };
            BatchEditor::run(tree, |ed| {
                if let Some(sep) = entry_sep_token(ed.tree(), parent) {
                    let tr = if decs.is_empty() {
                        let mut v = tail_comment.clone();
                        v.push(ed.nl(nl)?);
                        v
                    } else {
                        vec![ed.sp()?]
                    };
                    ed.set_trail(parent, sep, tr);
                }
                let mut last_dec_tr = tail_comment;
                last_dec_tr.push(ed.nl(nl)?);
                let (_, mut new_kids) = clone_node_decorations(ed, &decs, &[], &last_dec_tr)?;
                let lead = spaces_trivia(ed, child_col, false)?;
                let en = YamlValueBuilder { ed, adapter: *self }.build_insert_entry(
                    ctx,
                    ckind,
                    spec,
                    lead,
                    Vec::new(),
                )?;
                new_kids.push(ChildId::node(en)?);
                let old_len = ed.tree().children_of(c_nid).len();
                ed.splice_children(c_nid, 0..old_len, new_kids);
                ed.set_node_kind_flags(c_nid, ckind, 0);
                ed.set_node_meta(c_nid, pack_container_meta(ckind, child_col, step));
                Ok(en)
            })?
        } else {
            let insert_idx = resolve_yaml_insert_index(tree, c_nid, pos)?;
            let ctx = YamlBuildCtx::for_container(tree, c_nid, *self);
            if is_flow {
                BatchEditor::run(tree, |ed| {
                    let (lead, trail) = flow_item_trivia(
                        ed,
                        ctx.multiline_flow,
                        ctx.indent_col + ctx.indent_step,
                        ctx.nl,
                    )?;
                    let en = YamlValueBuilder { ed, adapter: *self }
                        .build_insert_entry(ctx, ckind, spec, lead, trail)?;
                    DF::insert_item(ed, c_nid, insert_idx, en, true)?;
                    Ok(en)
                })?
            } else {
                let items = DF::item_indices(tree, c_nid);
                let old_first = compact_old_first(tree, c_nid, &items, insert_idx);
                let (prev, is_raw) = (
                    DF::prev_item_before(tree, c_nid, insert_idx),
                    matches!(spec, IS::Raw(_)),
                );
                BatchEditor::run(tree, |ed| {
                    let lead = if old_first.is_some() {
                        Vec::new()
                    } else {
                        spaces_trivia(ed, ctx.indent_col, false)?
                    };
                    let en = YamlValueBuilder { ed, adapter: *self }.build_insert_entry(
                        ctx,
                        ckind,
                        spec,
                        lead,
                        Vec::new(),
                    )?;
                    if old_first.is_some() && is_raw {
                        promote_compact_first_entry(ed, c_nid, en)?;
                    }
                    finish_block_insert(ed, prev, old_first, ctx.indent_col, ctx.nl)?;
                    ed.insert_child(c_nid, insert_idx, ChildId::node(en)?);
                    Ok(en)
                })?
            }
        };
        mark_merged_map_if_needed(tree, c_nid, new_en)?;
        Ok(new_en)
    }

    fn delete(
        &self,
        tree: &mut CstTree,
        target: ChildId,
        policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EE> {
        let (container, child_idx, entry_nid) = resolve_entry_in_container(tree, target)?;
        if is_delimited_flow_container(tree, container) {
            return delete_with_hoist(tree, container, child_idx, entry_nid, policy, |ed, _| {
                DF::delete_item(ed, container, child_idx, policy)
            });
        }
        if !is_block_container(tree, container) {
            return Err(EE::InvalidTarget);
        }
        let items = DF::item_indices(tree, container);
        if items.len() <= 1 {
            if !is_doc_root_container(tree, container) {
                return Err(EE::LayoutConflict);
            }
            let ckind = tree.kind_of(container).ok_or(EE::InvalidTarget)?;
            let (open, close) = if ckind == SK::MAPPING {
                (b"{", b"}")
            } else {
                (b"[", b"]")
            };
            let nl = detect_newline_with_ancestors(tree, container);
            return delete_with_hoist(tree, container, child_idx, entry_nid, policy, |ed, h| {
                apply_hoisted_comment(ed, h);
                let (ob, nl_p) = (ed.synth_punct(open, &[], &[])?, ed.nl(nl)?);
                let cb = ed.synth_punct(close, &[], &[nl_p])?;
                ed.splice_children(container, child_idx..child_idx + 1, vec![ob, cb]);
                ed.set_node_kind_flags(container, ckind, NF::FLOW);
                ed.set_node_meta(container, 0);
                Ok(())
            });
        }
        let next_compact = compact_next_entry(tree, container, &items, child_idx);
        let out = delete_with_hoist(tree, container, child_idx, entry_nid, policy, |ed, _| {
            IB::delete_item(ed, container, child_idx, policy)?;
            if let Some(next_en) = next_compact {
                promote_compact_first_entry(ed, container, next_en)?;
            }
            Ok(())
        })?;
        guard_yaml_root_bom(tree)?;
        Ok(out)
    }

    fn rename(&self, tree: &mut CstTree, target: ChildId, new_key: &str) -> Result<(), EE> {
        let (_, _, entry_nid) = resolve_entry_in_container(tree, target)?;
        let ek = tree.kind_of(entry_nid).ok_or(EE::InvalidTarget)?;
        if !matches!(ek, SK::ENTRY | SK::YAML_MERGE_KEY) {
            return Err(EE::InvalidTarget);
        }
        let key_nid = entry_key_node(tree, entry_nid)
            .filter(|&k| tree.is_kind(k, SK::SCALAR))
            .ok_or(EE::InvalidTarget)?;
        let (slot, tid) = scalar_payload_token(tree, key_nid).ok_or(EE::InvalidTarget)?;
        let old = *tree.token(tid).ok_or(EE::InvalidTarget)?;
        let in_flow = tree.node_has_flag(entry_nid, NF::FLOW);
        let (kind, flags, bytes) = format_yaml_string_ctx(
            new_key,
            detect_token_style(&old, Some(tree.token_bytes(tid))),
            true,
            ScalarFmtCtx {
                flow: in_flow,
                policy: self.quoting_policy(),
                block_indent: 0,
                indent_step: Self::detect_indent_step(tree, key_nid),
                nl: b"\n",
            },
        );
        check_node_tag_bytes(tree, key_nid, flags, &bytes, 0)?;
        let was_empty = old.token_kind() == TK::NULL && tree.token_bytes(tid).is_empty();
        BatchEditor::run(tree, |ed| {
            let trailing_override = if was_empty {
                let fallback = (!in_flow)
                    .then(|| {
                        ed.tree()
                            .child_tok(entry_nid, 0)
                            .filter(|&t| is_punct(ed.tree(), t, b"?"))
                    })
                    .flatten();
                reconcile_empty_or_block_trivia(ed, key_nid, slot, entry_nid, in_flow, fallback)?
            } else if old.has_flag(TF::BLOCK_SCALAR)
                && ends_with_nl_byte(ed.tree().token_bytes(tid))
            {
                let nl = detect_newline_with_ancestors(ed.tree(), key_nid);
                trail_with_missing_nl(ed, tid, nl)?
            } else {
                None
            };
            replace_single_token(
                ed,
                key_nid,
                slot,
                tid,
                kind,
                flags,
                bytes,
                trailing_override,
            )?;
            if ek == SK::YAML_MERGE_KEY {
                let fl = ed.tree().node(entry_nid).map_or(0, |n| n.flags);
                ed.set_node_kind_flags(entry_nid, SK::ENTRY, fl);
            }
            Ok(())
        })?;
        guard_yaml_root_bom(tree)
    }

    fn reorder(
        &self,
        tree: &mut CstTree,
        container: ChildId,
        new_order: &[usize],
    ) -> Result<(), EE> {
        let c_nid = container.as_node().ok_or(EE::InvalidTarget)?;
        let is_flow = is_delimited_flow_container(tree, c_nid);
        if !is_flow && !is_block_container(tree, c_nid) {
            return Err(EE::InvalidTarget);
        }
        let items = DF::item_indices(tree, c_nid);
        validate_permutation(items.len(), new_order)?;
        if items.is_empty() {
            return Ok(());
        }
        check_reorder_anchor_order(tree, c_nid, &items, new_order)?;
        if is_flow {
            return BatchEditor::run(tree, |ed| DF::reorder_items(ed, c_nid, new_order));
        }
        let reordered: Vec<NodeId> = new_order
            .iter()
            .map(|&ord| tree.child_node(c_nid, items[ord]).ok_or(EE::InvalidTarget))
            .collect::<Result<_, _>>()?;
        let (compact, col, nl) = (
            is_compact_in_seq_item(tree, c_nid),
            block_indent_col(tree, c_nid),
            detect_newline_with_ancestors(tree, c_nid),
        );
        let old_first = tree.child_node(c_nid, items[0]);
        BatchEditor::run(tree, |ed| {
            for (pos, &en) in reordered.iter().enumerate() {
                if pos + 1 < reordered.len() {
                    ensure_node_ends_with_nl(ed, en, nl)?;
                }
                if compact {
                    if pos == 0 && Some(en) != old_first {
                        promote_compact_first_entry(ed, c_nid, en)?;
                    } else if pos > 0 && Some(en) == old_first {
                        prepend_first_token_indent(ed, en, col)?;
                    }
                }
            }
            splice_reordered_slots(ed, c_nid, &items, &reordered)
        })?;
        guard_yaml_root_bom(tree)
    }

    fn move_node(
        &self,
        tree: &mut CstTree,
        src: ChildId,
        dst: ChildId,
        pos: Position,
        policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EE> {
        let (src_c, src_idx, entry_nid) = resolve_entry_in_container(tree, src)?;
        let dst_nid = dst.as_node().ok_or(EE::InvalidTarget)?;
        validate_move_pair(tree, src_c, entry_nid, dst_nid)?;
        check_yaml_depth_for_subtree(tree, dst_nid, tree, entry_nid)?;
        let insert_idx = resolve_yaml_insert_index(tree, dst_nid, pos)?;
        if is_noop_move(src_c, src_idx, dst_nid, insert_idx) {
            return Ok(DeleteOutcome::default());
        }
        let (src_block, dst_block) = (
            is_block_container(tree, src_c),
            is_block_container(tree, dst_nid),
        );
        if src_block != dst_block
            || (src_block
                && src_c != dst_nid
                && !is_doc_root_container(tree, src_c)
                && DF::item_indices(tree, src_c).len() <= 1)
        {
            return Err(EE::LayoutConflict);
        }
        let deleted_first_token = tree.first_token(entry_nid);
        let hoisted = compute_hoisted_comment(tree, src_c, src_idx, entry_nid, policy);
        let dst_nl = detect_newline_with_ancestors(tree, dst_nid);
        let cloned = if src_block {
            let (src_col, dst_col) = (
                block_indent_col(tree, src_c) as isize,
                block_indent_col(tree, dst_nid) as isize,
            );
            let (src_items, dst_items) = (
                DF::item_indices(tree, src_c),
                DF::item_indices(tree, dst_nid),
            );
            let src_compact_first =
                is_compact_in_seq_item(tree, src_c) && src_items.first().copied() == Some(src_idx);
            let src_next_compact = compact_next_entry(tree, src_c, &src_items, src_idx);
            let dst_old_first = compact_old_first(tree, dst_nid, &dst_items, insert_idx);
            let dst_compact_first = dst_old_first.is_some();
            let dst_prev = dst_items
                .iter()
                .copied()
                .rev()
                .find(|&i| i < insert_idx && (src_c != dst_nid || i != src_idx))
                .and_then(|i| tree.child_node(dst_nid, i));

            let mut norm_lead = deleted_first_token
                .map(|ft| {
                    let full = tree.leading_trivia(ft);
                    full[classify_item_leading(full).detached_end..].to_vec()
                })
                .unwrap_or_default();
            let (_, mut norm_trail) = node_outer_trivia(tree, entry_nid);
            let needs_nl = is_node_missing_nl(tree, entry_nid, &norm_trail);

            BatchEditor::run(tree, |ed| {
                if src_compact_first && !dst_compact_first {
                    push_spaces_trivia(ed, src_col.max(0) as usize, false, &mut norm_lead)?;
                } else if dst_compact_first {
                    strip_compact_first_lead(ed, dst_nid, &mut norm_lead)?;
                }
                if needs_nl {
                    norm_trail.push(ed.nl(dst_nl)?);
                }
                let cloned = clone_subtree(ed, None, entry_nid, None, &norm_lead, &norm_trail)?;
                shift_yaml_subtree_indent(
                    ed,
                    cloned,
                    dst_col - src_col,
                    (dst_col.max(0) as usize) + 1,
                    !dst_compact_first,
                )?;
                if src_c == dst_nid {
                    apply_hoisted_comment(ed, hoisted.as_ref());
                    move_slot_in_parent(ed, src_c, src_idx, insert_idx, ChildId::node(cloned)?);
                } else {
                    IB::delete_item(ed, src_c, src_idx, policy)?;
                    ed.insert_child(dst_nid, insert_idx, ChildId::node(cloned)?);
                }
                if let Some(n) = src_next_compact {
                    promote_compact_first_entry(ed, src_c, n)?;
                }
                finish_block_insert(ed, dst_prev, dst_old_first, dst_col.max(0) as usize, dst_nl)?;
                Ok(cloned)
            })?
        } else {
            let (skip_comma, dst_ml) = (
                DF::item_comma_token(tree, entry_nid),
                is_multiline_interior(tree, dst_nid),
            );
            let dst_col = node_base_indent_col(tree, dst_nid)
                + YamlCstAdapter::detect_indent_step(tree, dst_nid);
            let keep_tr = DF::detect_trailing_comma(tree, src_c);
            BatchEditor::run(tree, |ed| {
                let (lead, trail) = flow_item_trivia(ed, dst_ml, dst_col, dst_nl)?;
                let cloned = clone_subtree(ed, None, entry_nid, skip_comma, &lead, &trail)?;
                if src_c == dst_nid {
                    apply_hoisted_comment(ed, hoisted.as_ref());
                    DF::move_item_in_place(
                        ed, src_c, src_idx, insert_idx, cloned, dst_ml, keep_tr,
                    )?;
                } else {
                    DF::delete_item(ed, src_c, src_idx, policy)?;
                    DF::insert_item(ed, dst_nid, insert_idx, cloned, true)?;
                }
                Ok(cloned)
            })?
        };
        mark_merged_map_if_needed(tree, dst_nid, cloned)?;
        guard_yaml_root_bom(tree)?;
        Ok(DeleteOutcome {
            deleted_first_token,
            hoisted,
        })
    }

    fn set_fact(&self, tree: &mut CstTree, target: ChildId, fact: FE) -> Result<(), EE> {
        if let Some((sel, s)) = fact.as_comment_edit() {
            if !super::is_valid_yaml_comment_str(s)
                || (sel == FS::InlineComment && s.contains(['\n', '\r']))
            {
                return Err(EE::UnspellableValue);
            }
            return mutate_yaml_comment(tree, target, sel, Some(s));
        }
        match fact {
            FE::YamlTag(t) => {
                Self::validate_tag(&t)?;
                mutate_yaml_decoration(tree, target, TK::TAG, Some(&t))
            }
            FE::YamlAnchor(a) => {
                let bare = a.strip_prefix('&').unwrap_or(&a);
                Self::validate_anchor_name(bare)?;
                mutate_yaml_decoration(tree, target, TK::ANCHOR, Some(&format!("&{bare}")))
            }
            _ => Err(EE::UnspellableValue),
        }
    }

    fn delete_fact(&self, tree: &mut CstTree, target: ChildId, sel: FS) -> Result<(), EE> {
        match sel {
            FS::YamlTag => mutate_yaml_decoration(tree, target, TK::TAG, None)?,
            FS::YamlAnchor => mutate_yaml_decoration(tree, target, TK::ANCHOR, None)?,
            s if s.is_comment() => mutate_yaml_comment(tree, target, s, None)?,
            _ => return Err(EE::UnspellableValue),
        }
        guard_yaml_root_bom(tree)
    }
}

fn ensure_empty_lead_nl(
    ed: &mut BatchEditor<'_>,
    lead: &mut Vec<TriviaPiece>,
    in_flow: bool,
    is_entry: bool,
    block_ind: usize,
    nl: &[u8],
) -> Result<bool, EE> {
    if in_flow || !empty_lead_needs_nl(ed.tree(), lead) {
        return Ok(false);
    }
    lead.push(ed.nl(nl)?);
    if is_entry {
        push_spaces_trivia(ed, block_ind, false, lead)?;
    }
    Ok(true)
}

fn finish_block_insert(
    ed: &mut BatchEditor<'_>,
    prev: Option<NodeId>,
    old_first: Option<NodeId>,
    col: usize,
    nl: &[u8],
) -> Result<(), EE> {
    if let Some(p) = prev {
        ensure_node_ends_with_nl(ed, p, nl)?;
    }
    if let Some(of) = old_first {
        prepend_first_token_indent(ed, of, col)?;
    }
    Ok(())
}

fn trail_with_missing_nl(
    ed: &mut BatchEditor<'_>,
    tid: TokenId,
    nl: &[u8],
) -> Result<Option<Vec<TriviaPiece>>, EE> {
    let mut tr = ed.tree().trailing_trivia(tid).to_vec();
    if has_nl(&tr) {
        return Ok(None);
    }
    tr.push(ed.nl(nl)?);
    Ok(Some(tr))
}

fn check_node_tag_bytes(
    tree: &CstTree,
    nid: NodeId,
    flags: u8,
    bytes: &[u8],
    block_ind: usize,
) -> Result<(), EE> {
    if let Some(tag_tid) = node_tag_token(tree, nid) {
        check_scalar_tag_compat(
            tree,
            nid,
            tree.token_bytes(tag_tid),
            bytes,
            style_from_flags(flags, Some(bytes)),
            block_ind,
        )?;
    }
    Ok(())
}

impl YamlCstAdapter {
    #[allow(clippy::too_many_arguments)]
    fn set_scalar_in_place(
        &self,
        tree: &mut CstTree,
        val_nid: NodeId,
        parent: NodeId,
        child_idx: usize,
        slot: usize,
        tid: TokenId,
        in_flow: bool,
        value: &VS,
    ) -> Result<(), EE> {
        let old = *tree.token(tid).ok_or(EE::InvalidTarget)?;
        let old_bytes = tree.token_bytes(tid).to_vec();
        let (nl, step) = (
            detect_newline_with_ancestors(tree, val_nid),
            Self::detect_indent_step(tree, val_nid),
        );
        let block_ind = node_base_indent_col(tree, val_nid) + step;
        let (kind, flags, bytes) = format_scalar_value(
            value,
            detect_token_style(&old, Some(&old_bytes)),
            Some(&old_bytes),
            ScalarFmtCtx {
                flow: in_flow,
                policy: self.quoting_policy(),
                block_indent: block_ind,
                indent_step: step,
                nl,
            },
        )?;
        check_node_tag_bytes(tree, val_nid, flags, &bytes, block_ind)?;
        let was_empty = old.token_kind() == TK::NULL && old_bytes.is_empty();
        let (was_bs, now_bs) = (
            old.has_flag(TF::BLOCK_SCALAR),
            (flags & TF::BLOCK_SCALAR) != 0,
        );
        let next_needs_nl = !in_flow && !now_bs && next_token_needs_nl(tree, parent, child_idx);

        BatchEditor::run(tree, |ed| {
            let (mut lead_ov, mut trail_ov) = (None, None);
            if was_empty {
                let mut l = ed.tree().leading_trivia(tid).to_vec();
                let is_entry = ed.tree().kind_of(parent).is_some_and(SK::is_entry_or_item);
                if ensure_empty_lead_nl(ed, &mut l, in_flow, is_entry, block_ind, nl)? {
                    lead_ov = Some(l);
                }
                let (mut cur_tr, mut tr_changed) = (ed.tree().trailing_trivia(tid).to_vec(), false);
                let fallback = if slot == 0 {
                    entry_sep_token(ed.tree(), parent)
                } else {
                    None
                };
                let stolen =
                    reconcile_empty_or_block_trivia(ed, val_nid, slot, parent, in_flow, fallback)?;
                if slot == 0
                    && fallback.is_none()
                    && let Some(dm) = doc_start_marker(ed.tree(), parent, child_idx)
                {
                    ensure_doc_marker_sep(ed, parent, dm, false, nl)?;
                }
                if let Some(prev_tr) = stolen
                    && !has_nl(&cur_tr)
                    && !has_comment(&cur_tr)
                {
                    (cur_tr, tr_changed) = (prev_tr, true);
                }
                if next_needs_nl && !has_nl(&cur_tr) {
                    cur_tr.push(ed.nl(nl)?);
                    tr_changed = true;
                }
                if cur_tr.first().is_some_and(|p| p.kind().is_comment()) {
                    cur_tr.insert(0, ed.sp()?);
                    tr_changed = true;
                }
                if tr_changed {
                    trail_ov = Some(cur_tr);
                }
            } else if was_bs && !now_bs && ends_with_nl_byte(&old_bytes) {
                trail_ov = trail_with_missing_nl(ed, tid, nl)?;
            } else if !was_bs && now_bs && ends_with_nl_byte(&bytes) {
                let mut tr = ed.tree().trailing_trivia(tid).to_vec();
                if tr.last().is_some_and(|p| p.kind() == TrK::Newline) {
                    tr.pop();
                    trail_ov = Some(tr);
                }
            }
            if let Some(l) = lead_ov {
                let t = trail_ov.unwrap_or_else(|| ed.tree().trailing_trivia(tid).to_vec());
                let repl = ed.synth_tok(kind, flags, &bytes, &l, &t)?;
                ed.replace_subtree(val_nid, slot, repl);
            } else {
                replace_single_token(ed, val_nid, slot, tid, kind, flags, bytes, trail_ov)?;
            }
            Ok(())
        })
    }
}

fn mark_merged_map_if_needed(
    tree: &mut CstTree,
    map_nid: NodeId,
    entry_nid: NodeId,
) -> Result<(), EE> {
    if tree.is_kind(map_nid, SK::MAPPING)
        && tree.is_kind(entry_nid, SK::YAML_MERGE_KEY)
        && !tree.node_has_flag(map_nid, NF::MERGED_MAP)
        && let Some(fl) = tree.node(map_nid).map(|n| n.flags | NF::MERGED_MAP)
    {
        BatchEditor::run(tree, |ed| {
            ed.set_node_kind_flags(map_nid, SK::MAPPING, fl);
            Ok(())
        })?;
    }
    Ok(())
}

pub(super) fn check_yaml_depth_for_subtree(
    dst_tree: &CstTree,
    parent: NodeId,
    src_tree: &CstTree,
    root: NodeId,
) -> Result<(), EE> {
    let h = tree_subtree_height(src_tree, root, |k| matches!(k, SK::MAPPING | SK::SEQUENCE));
    check_depth_limit(
        yaml_ancestor_depth(dst_tree, parent).saturating_add(h),
        super::parse::DEFAULT_YAML_MAX_DEPTH,
    )
}

fn check_yaml_depth_for_value(tree: &CstTree, parent: NodeId, value: &VS) -> Result<(), EE> {
    check_depth_limit(
        yaml_ancestor_depth(tree, parent).saturating_add(value_spec_depth(value)),
        super::parse::DEFAULT_YAML_MAX_DEPTH,
    )
}

fn check_yaml_depth_for_insert(
    adapter: &YamlCstAdapter,
    tree: &CstTree,
    c_nid: NodeId,
    spec: &IS,
) -> Result<(), EE> {
    let raw = match spec {
        IS::Raw(r)
        | IS::Member {
            value: VS::Raw(r), ..
        }
        | IS::Item(VS::Raw(r)) => Some(r.as_str()),
        IS::Member { value, .. } | IS::Item(value) => {
            return check_yaml_depth_for_value(tree, c_nid, value);
        }
    };
    if let Some(raw) = raw {
        let parsed = adapter.validate_raw_value(raw)?;
        if let Some(rv) = root_value_node(&parsed) {
            return check_yaml_depth_for_subtree(tree, c_nid, &parsed, rv);
        }
    }
    Ok(())
}

fn yaml_ancestor_depth(tree: &CstTree, mut nid: NodeId) -> usize {
    let mut depth = 0usize;
    while !nid.is_none() && !tree.is_kind(nid, SK::YAML_DOCUMENT) {
        depth += usize::from(matches!(
            tree.kind_of(nid),
            Some(SK::MAPPING | SK::SEQUENCE)
        ));
        nid = tree.parent_of(nid);
    }
    depth
}

fn check_reorder_anchor_order(
    tree: &CstTree,
    c_nid: NodeId,
    items: &[usize],
    new_order: &[usize],
) -> Result<(), EE> {
    let mut new_pos = vec![0usize; items.len()];
    for (pos, &orig) in new_order.iter().enumerate() {
        new_pos[orig] = pos;
    }
    type AnchorSeen<'a> = BTreeMap<&'a [u8], (Option<usize>, Option<usize>)>;
    let (mut seen, mut defs, mut uses): (AnchorSeen<'_>, _, _) =
        (BTreeMap::new(), Vec::new(), Vec::new());
    for (orig_idx, &slot_idx) in items.iter().enumerate() {
        defs.clear();
        uses.clear();
        if let Some(root) = tree.child_node(c_nid, slot_idx) {
            walk_preorder(tree, vec![root], |nid| {
                if let Some(name) = anchor_bytes(tree, nid) {
                    defs.push(name);
                }
                if tree.is_kind(nid, SK::YAML_ALIAS)
                    && let Some(name) = alias_bytes(tree, nid)
                {
                    uses.push(name);
                }
                true
            });
        }
        let cp = new_pos[orig_idx];
        if defs.iter().any(|n| {
            seen.get(n)
                .is_some_and(|&(d, u)| d.is_some_and(|p| p > cp) || u.is_some_and(|p| p > cp))
        }) || uses
            .iter()
            .any(|n| seen.get(n).is_some_and(|&(d, _)| d.is_some_and(|p| p > cp)))
        {
            return Err(EE::AliasUnshare);
        }
        for &n in &defs {
            let e = seen.entry(n).or_insert((None, None));
            e.0 = Some(e.0.map_or(cp, |p| p.max(cp)));
        }
        for &n in &uses {
            let e = seen.entry(n).or_insert((None, None));
            e.1 = Some(e.1.map_or(cp, |p| p.max(cp)));
        }
    }
    Ok(())
}

fn is_doc_root_container(tree: &CstTree, nid: NodeId) -> bool {
    tree.is_kind(tree.parent_of(nid), SK::YAML_DOCUMENT)
}

pub(super) fn decoded_entry_key<'a>(tree: &'a CstTree, child: ChildId) -> Option<Cow<'a, [u8]>> {
    let kn = entry_key_node(tree, child.as_node()?)?;
    tree.is_kind(kn, SK::SCALAR).then_some(())?;
    let (_, tid) = scalar_payload_token(tree, kn)?;
    let raw = tree.token_bytes(tid);
    let style = token_style(tree, tid);
    if style == YSS::Plain && !has_nl_byte(raw) {
        return Some(Cow::Borrowed(raw));
    }
    decode_scalar_token(raw, style, 0).ok().map(Cow::Owned)
}

fn find_yaml_entry(tree: &mut CstTree, map_nid: NodeId, key: &str) -> Option<NodeId> {
    let idx = tree.find_child_indexed_cow(
        map_nid,
        IndexKeyKind::DecodedKey,
        key.as_bytes(),
        decoded_entry_key,
    )?;
    tree.child_node(map_nid, idx)
}

pub(super) fn resolve_yaml_insert_index(
    tree: &CstTree,
    container: NodeId,
    pos: Position,
) -> Result<usize, EE> {
    let (kids, items) = (
        tree.children_of(container),
        DF::item_indices(tree, container),
    );
    let (first_slot, end_slot) = if is_delimited_flow_container(tree, container) {
        (
            flow_open_punct_index(tree, container).ok_or(EE::InvalidTarget)? + 1,
            kids.len().checked_sub(1).ok_or(EE::InvalidTarget)?,
        )
    } else if is_block_container(tree, container) {
        (
            kids.iter()
                .position(|c| c.as_node().is_some())
                .unwrap_or(kids.len()),
            kids.len(),
        )
    } else {
        return Err(EE::InvalidTarget);
    };
    resolve_container_entry_slot(tree, container, &items, first_slot, end_slot, pos)
}

pub(super) fn ensure_node_ends_with_nl(
    ed: &mut BatchEditor<'_>,
    nid: NodeId,
    nl: &[u8],
) -> Result<(), EE> {
    let Some((owner, lt)) = ed.tree().last_token_with_owner(nid) else {
        return Ok(());
    };
    if is_node_missing_nl(ed.tree(), nid, ed.tree().trailing_trivia(lt)) {
        if ed.tree().token_has_flag(lt, TF::BLOCK_SCALAR) {
            let raw = ed.tree().token_bytes(lt).to_vec();
            match parse_block_scalar_header(&raw)?.chomp {
                Chomping::Strip => {}
                Chomping::Keep => return Err(EE::LayoutConflict),
                Chomping::Clip => {
                    let mut patched = Vec::with_capacity(raw.len() + 1);
                    patched.extend_from_slice(&[raw[0], b'-']);
                    patched.extend_from_slice(&raw[1..]);
                    ed.replace_token_bytes_in(owner, lt, patched);
                }
            }
        }
        ensure_trailing_nl(ed, owner, lt, nl, false)?;
    }
    Ok(())
}

fn strip_compact_first_lead(
    ed: &mut BatchEditor<'_>,
    container: NodeId,
    lead: &mut Vec<TriviaPiece>,
) -> Result<(), EE> {
    let first_nl = lead.iter().position(|p| p.kind() == TrK::Newline);
    let end = first_nl.unwrap_or(lead.len());
    let start = lead[..end]
        .iter()
        .position(|p| !p.kind().is_horizontal_ws())
        .unwrap_or(end);
    if let Some(nl_idx) = first_nl {
        let first_line = lead[start..=nl_idx].to_vec();
        lead.drain(..=nl_idx);
        if let Some((parent_item, dash)) = parent_dash_token(ed.tree(), container) {
            let mut dash_tr = ed.tree().trailing_trivia(dash).to_vec();
            if first_line.first().is_some_and(|p| p.kind().is_comment()) {
                if !dash_tr.last().is_some_and(|p| p.kind().is_horizontal_ws()) {
                    dash_tr.push(ed.sp()?);
                }
            } else {
                pop_trailing_hws(&mut dash_tr);
            }
            dash_tr.extend_from_slice(&first_line);
            ed.set_trail(parent_item, dash, dash_tr);
        }
    } else {
        lead.drain(..start);
    }
    Ok(())
}

pub(super) fn promote_compact_first_entry(
    ed: &mut BatchEditor<'_>,
    container: NodeId,
    nid: NodeId,
) -> Result<(), EE> {
    let Some((owner, ft)) = ed.tree().first_token_with_owner(nid) else {
        return Ok(());
    };
    let mut lead = ed.tree().leading_trivia(ft).to_vec();
    strip_compact_first_lead(ed, container, &mut lead)?;
    ed.set_lead(owner, ft, lead);
    Ok(())
}

fn yaml_node_has_guard(t: &CstTree, n: NodeId) -> bool {
    let is_y = |k| matches!(k, Some(SK::YAML_ALIAS | SK::YAML_MERGE_KEY));
    is_y(t.kind_of(n))
        || t.children_of(n).iter().any(|&c| {
            c.as_token()
                .is_some_and(|tk| matches!(t.token_kind_of(tk), Some(TK::ANCHOR | TK::ALIAS)))
                || c.as_node().is_some_and(|cn| is_y(t.kind_of(cn)))
        })
}

fn yaml_prov_is_guarded(t: &CstTree, p: TapeProvenance, complex_key: bool) -> bool {
    let TapeProvenance::Direct(cid) = p else {
        return true;
    };
    cid.as_node().is_some_and(|nid| {
        let par = t.parent_of(nid);
        if yaml_node_has_guard(t, nid)
            || (!par.is_none()
                && matches!(t.kind_of(par), Some(SK::ENTRY | SK::YAML_MERGE_KEY))
                && yaml_node_has_guard(t, par))
        {
            return true;
        }
        if !complex_key || !matches!(t.kind_of(nid), Some(SK::SEQUENCE | SK::MAPPING)) {
            return false;
        }
        any_subtree_node(t, nid, yaml_node_has_guard)
    })
}

fn yaml_extract_subtree_doc(t: &CstTree, nid: NodeId) -> Option<(Vec<u8>, bool)> {
    if !((t.is_kind(nid, SK::SCALAR) && !is_block_scalar_node(t, nid))
        || is_delimited_flow_container(t, nid))
    {
        return None;
    }
    let blocked = any_subtree_node(t, nid, |t, n| {
        matches!(t.kind_of(n), Some(SK::YAML_ALIAS | SK::YAML_MERGE_KEY))
            || t.node_has_flag(n, NF::MERGED_MAP)
            || t.children_of(n).iter().any(|c| {
                c.as_token().is_some_and(|tk| {
                    matches!(t.token_kind_of(tk), Some(TK::TAG | TK::ALIAS | TK::ANCHOR))
                })
            })
    });
    (!blocked).then(|| render_subtree_doc(t, nid, false))
}

fn reconcile_empty_or_block_trivia(
    ed: &mut BatchEditor<'_>,
    nid: NodeId,
    slot: usize,
    parent: NodeId,
    in_flow: bool,
    fallback_sep: Option<TokenId>,
) -> Result<Option<Vec<TriviaPiece>>, EE> {
    if slot > 0
        && let Some(prev_tid) = ed.tree().child_tok(nid, slot - 1)
    {
        reconcile_prev_sep_trivia(ed, nid, prev_tid, !in_flow)
    } else if slot == 0
        && let Some(sep) = fallback_sep
    {
        reconcile_prev_sep_trivia(ed, parent, sep, !in_flow)
    } else {
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_bytes_rejects_malformed_yaml_and_undefined_aliases() {
        let drv = YamlCstAdapter::default();
        assert!(drv.validate_bytes(b"a: 1\nb: [2, 3]\n").is_ok());
        assert!(drv.validate_bytes(b"---\na: 1\n---\nb: 2\n").is_ok());
        assert!(drv.validate_bytes(b"a: [1, 2").is_err());
        assert!(drv.validate_bytes(b"a: *missing\n").is_err());
        assert!(
            drv.validate_bytes(b"---\na: 1\n---\nb: *missing\n")
                .is_err()
        );
    }
}
