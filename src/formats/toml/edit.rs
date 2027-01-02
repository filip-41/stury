//! TOML 1.1 byte-preserving CST edit driver (`CstEditDriver`) and high-level editing API
//! (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::{vec, vec::Vec};

use crate::model::TreeTape;
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit, FactSelector, InsertSpec, PatchPlan,
    PatchReq, Position, ValueSpec, patch_caps,
};
use crate::model::cst::editor::{BatchEditor, TapeProvenance};
use crate::model::cst::helpers::{
    build_flow_array, build_flow_object, check_depth_limit, clone_subtree, delete_flow_or_block,
    ensure_slot_nl, has_comment, has_nl, insert_body_kv, insert_flow_kv, mutate_hash_comment,
    node_outer_trivia, node_parent_and_slot, reorder_flow_container, replace_single_token,
    resolve_flow_index_val, slot_idx_where, synth_tok, validate_assign_raw_probe,
};
use crate::model::cst::layout::EditError as EE;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId, TriviaPiece, node_flags as NF};
use crate::model::cst::trivia::{
    CommentPolicy, detect_newline_style, is_multiline_interior, leading_indent_bytes,
};
use crate::model::cst::{SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::TreeFacts;

use super::parse::parse_toml_cst;
use super::project::{decode_key_path, entry_key_path_node, entry_value_node, project_toml_tape};
use super::scalar::{format_toml_key, format_toml_scalar, validate_comment_bytes};
use super::tape::validate;
use super::{
    SK_ARRAY_TABLE_SECTION, SK_HEADER, SK_KEY_PATH, SK_KEY_SEG, SK_TABLE_SECTION, TomlParseOptions,
};

/// TOML 1.1 CST adapter providing byte-preserving CST editing and path resolution.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TomlCstAdapter;

impl TomlCstAdapter {
    /// Creates a TOML 1.1 CST edit adapter.
    #[inline]
    #[must_use]
    pub const fn new() -> Self {
        Self
    }

    /// Appends a new item to an inline array or a new `[[array.of.tables]]` element section.
    pub fn append_at(
        self,
        tree: &mut CstTree,
        path: &[EditStep<'_>],
        value: ValueSpec,
    ) -> Result<NodeId, EE> {
        let t = CstEditDriver::resolve_path(&self, tree, path)?;
        match tree.kind_of(t) {
            Some(SK::ARRAY) => self.insert(
                tree,
                ChildId::node(t)?,
                Position::Last,
                InsertSpec::Item(value),
            ),
            Some(SK_ARRAY_TABLE_SECTION) => match value {
                ValueSpec::Object(ms) => {
                    self.append_array_table_at(tree, &section_path(tree, t)?, Some(t), &ms)
                }
                _ => Err(EE::UnspellableValue),
            },
            _ => Err(EE::InvalidTarget),
        }
    }

    fn append_array_table_at(
        self,
        tree: &mut CstTree,
        header_path: &[String],
        scope_start: Option<NodeId>,
        members: &[(String, ValueSpec)],
    ) -> Result<NodeId, EE> {
        if header_path.is_empty() {
            return Err(EE::BadName);
        }
        let (root, nl, kids) = (
            tree.root(),
            detect_newline_style(tree, tree.root()),
            tree.children_of(tree.root()),
        );
        let (start, parent_hp) = match scope_start {
            Some(t) => (
                kids.iter()
                    .position(|c| c.as_node() == Some(t))
                    .ok_or(EE::NotFound)?,
                encl_aot(tree, t).and_then(|a| section_path(tree, a).ok()),
            ),
            None => (0, None),
        };
        let mut last = None;
        for_each_scoped_sec(tree, start, parent_hp.as_deref(), |i, _, hp| {
            if hp.starts_with(header_path) {
                last = Some(i);
            }
            true
        });
        let ins = last.map_or(kids.len().saturating_sub(1), |i| i + 1);
        BatchEditor::run(tree, |ed| {
            if ins > 0 {
                ensure_slot_nl(ed, root, ins - 1, nl)?;
            }
            let lead = if ins > 0 {
                vec![ed.nl(nl)?]
            } else {
                Vec::new()
            };
            let (open, kp, cnl) = (
                synth_tok(ed, TK::PUNCT, 0, b"[[", &lead, &[])?,
                build_kp(ed, header_path, &[], &[])?,
                ed.nl(nl)?,
            );
            let close = synth_tok(ed, TK::PUNCT, 0, b"]]", &[], &[cnl])?;
            let mut sk = vec![ChildId::node(ed.alloc_synth_node(
                SK_HEADER,
                0,
                0,
                &[open, kp, close],
            )?)?];
            for (k, v) in members {
                sk.push(ChildId::node(build_entry(ed, k, v, &[], nl)?)?);
            }
            let sec = ed.alloc_synth_node(SK_ARRAY_TABLE_SECTION, 0, 0, &sk)?;
            ed.insert_child(root, ins, ChildId::node(sec)?);
            Ok(sec)
        })
    }

    fn resolve_step_ro(
        self,
        tree: &CstTree,
        cur: NodeId,
        step: EditStep<'_>,
    ) -> Result<NodeId, EE> {
        match (tree.kind_of(cur).ok_or(EE::InvalidTarget)?, step) {
            (SK::ROOT, EditStep::Key(k)) => {
                let w = [String::from(k)];
                find_entry(tree, cur, &w)
                    .or_else(|| find_sec(tree, None, &w))
                    .ok_or(EE::NotFound)
            }
            (SK_TABLE_SECTION | SK_ARRAY_TABLE_SECTION, EditStep::Key(k)) => {
                if let Some(f) = find_entry(tree, cur, &[String::from(k)]) {
                    return Ok(f);
                }
                let mut w = section_path(tree, cur)?;
                w.push(String::from(k));
                find_sec(tree, sec_scope(tree, cur), &w).ok_or(EE::NotFound)
            }
            (SK_ARRAY_TABLE_SECTION, EditStep::Index(i)) => collect_aot_sections(tree, cur)
                .get(i)
                .copied()
                .ok_or(EE::NotFound),
            (SK::OBJECT, EditStep::Key(k)) => {
                find_entry(tree, cur, &[String::from(k)]).ok_or(EE::NotFound)
            }
            (SK_KEY_SEG, EditStep::Key(k)) => {
                let (seg, kp) = (
                    tree.node(cur).ok_or(EE::InvalidTarget)?.meta as usize,
                    tree.parent_of(cur),
                );
                let mut w = decode_key_path(tree, kp)?;
                w.truncate(seg + 1);
                w.push(String::from(k));
                let kpp = tree.parent_of(kp);
                if tree.kind_of(kpp) == Some(SK_HEADER) {
                    let sc = encl_aot(tree, tree.parent_of(kpp));
                    return find_sec(tree, sc, &w)
                        .or_else(|| sc.is_none().then(|| find_entry(tree, tree.root(), &w))?)
                        .ok_or(EE::NotFound);
                }
                let ctr = tree.parent_of(kpp);
                if let Some(f) = find_entry(tree, ctr, &w) {
                    return Ok(f);
                }
                match tree.kind_of(ctr) {
                    Some(SK::ROOT) => find_sec(tree, None, &w).ok_or(EE::NotFound),
                    Some(SK_TABLE_SECTION | SK_ARRAY_TABLE_SECTION) => {
                        let mut full = section_path(tree, ctr)?;
                        full.extend(w);
                        find_sec(tree, sec_scope(tree, ctr), &full).ok_or(EE::NotFound)
                    }
                    _ => Err(EE::NotFound),
                }
            }
            (SK::ARRAY, EditStep::Index(i)) => {
                resolve_flow_index_val(tree, cur, i, entry_value_node)
            }
            _ => Err(EE::NotFound),
        }
    }
}

impl CstEditDriver for TomlCstAdapter {
    fn parse(&self, src: SourceBuf) -> Result<CstTree, EE> {
        parse_toml_cst(src, &TomlParseOptions::default())
    }
    fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EE> {
        validate(bytes, &TomlParseOptions::default())
    }
    fn project_tape<'t>(
        &self,
        tree: &'t CstTree,
    ) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
        project_toml_tape(tree)
    }
    fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> {
        Some(tree.root())
    }
    fn resolve_step(
        &self,
        tree: &mut CstTree,
        cur: NodeId,
        step: EditStep<'_>,
    ) -> Result<NodeId, EE> {
        self.resolve_step_ro(tree, cur, step)
    }
    fn block_to_flow(&self, _: &mut CstTree, _: ChildId) -> Result<(), EE> {
        Ok(())
    }
    fn reorder(&self, tree: &mut CstTree, c: ChildId, order: &[usize]) -> Result<(), EE> {
        reorder_flow_container(tree, c, order)
    }
    fn set_fact(&self, tree: &mut CstTree, t: ChildId, f: FactEdit) -> Result<(), EE> {
        let n = t.as_node().ok_or(EE::InvalidTarget)?;
        match f {
            FactEdit::HeadComment(s) => mutate_comment(tree, n, true, Some(&s)),
            FactEdit::InlineComment(s) => mutate_comment(tree, n, false, Some(&s)),
            _ => Err(EE::UnspellableValue),
        }
    }
    fn delete_fact(&self, tree: &mut CstTree, t: ChildId, s: FactSelector) -> Result<(), EE> {
        let n = t.as_node().ok_or(EE::InvalidTarget)?;
        match s {
            FactSelector::HeadComment => mutate_comment(tree, n, true, None),
            FactSelector::InlineComment => mutate_comment(tree, n, false, None),
            _ => Err(EE::InvalidTarget),
        }
    }
    fn set(&self, tree: &mut CstTree, target: ChildId, value: ValueSpec) -> Result<(), EE> {
        let vn = resolve_val(tree, target)?;
        if let ValueSpec::Raw(raw) = value {
            return self.replace_raw(tree, ChildId::node(vn)?, &raw);
        } else if tree.kind_of(vn) == Some(SK::SCALAR) && value.is_scalar() {
            let tid = tree.first_token(vn).ok_or(EE::InvalidTarget)?;
            let (old, ob) = (
                *tree.token(tid).ok_or(EE::InvalidTarget)?,
                tree.token_bytes(tid).to_vec(),
            );
            let (nk, nf, nb) = format_toml_scalar(&value, Some(&old), Some(&ob))?;
            return BatchEditor::run(tree, |ed| {
                replace_single_token(ed, vn, 0, tid, nk, nf, nb, None)
            });
        }
        let ((p, slot), (l, t)) = (node_parent_and_slot(tree, vn)?, node_outer_trivia(tree, vn));
        BatchEditor::run(tree, |ed| {
            let nv = build_val(ed, &value, &l, &t, 0)?;
            ed.replace_subtree(p, slot, ChildId::node(nv)?);
            Ok(())
        })
    }
    fn replace_raw(&self, tree: &mut CstTree, target: ChildId, raw: &str) -> Result<(), EE> {
        let vn = resolve_val(tree, target)?;
        let (parsed, pval) = validate_raw(raw)?;
        let ((p, slot), (l, t)) = (node_parent_and_slot(tree, vn)?, node_outer_trivia(tree, vn));
        BatchEditor::run(tree, |ed| {
            let nv = clone_subtree(ed, Some(&parsed), pval, None, &l, &t)?;
            ed.replace_subtree(p, slot, ChildId::node(nv)?);
            Ok(())
        })
    }
    fn delete(
        &self,
        tree: &mut CstTree,
        target: ChildId,
        policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EE> {
        let tn = target.as_node().ok_or(EE::InvalidTarget)?;
        let del = match tree.kind_of(tn).ok_or(EE::InvalidTarget)? {
            SK::ENTRY | SK::ITEM | SK_TABLE_SECTION | SK_ARRAY_TABLE_SECTION => tn,
            _ => {
                let p = tree.parent_of(tn);
                matches!(tree.kind_of(p), Some(SK::ENTRY | SK::ITEM))
                    .then_some(p)
                    .ok_or(EE::InvalidTarget)?
            }
        };
        let (ctr, idx) = node_parent_and_slot(tree, del)?;
        let mut extra = Vec::new();
        if tree.kind_of(del) == Some(SK_ARRAY_TABLE_SECTION)
            && let Ok(base) = section_path(tree, del)
        {
            for (i, &c) in tree.children_of(ctr).iter().enumerate().skip(idx + 1) {
                let Some(s) = c.as_node().filter(|&n| is_sec(tree, n)) else {
                    continue;
                };
                let Ok(hp) = section_path(tree, s) else {
                    continue;
                };
                if tree.kind_of(s) == Some(SK_ARRAY_TABLE_SECTION) && base.starts_with(&hp) {
                    break;
                } else if hp.len() > base.len() && hp.starts_with(&base) {
                    extra.push(i);
                }
            }
        }
        delete_flow_or_block(tree, ctr, idx, del, &extra, policy)
    }
    fn rename(&self, tree: &mut CstTree, target: ChildId, new_key: &str) -> Result<(), EE> {
        let nid = target.as_node().ok_or(EE::InvalidTarget)?;
        let (owner, kp) = match tree.kind_of(nid) {
            Some(SK::ENTRY) => (
                nid,
                entry_key_path_node(tree, nid).ok_or(EE::InvalidTarget)?,
            ),
            Some(SK_TABLE_SECTION | SK_ARRAY_TABLE_SECTION) => (nid, section_kp(tree, nid)?),
            _ => {
                let p = tree.parent_of(nid);
                (tree.kind_of(p) == Some(SK::ENTRY))
                    .then(|| entry_key_path_node(tree, p).map(|k| (p, k)))
                    .flatten()
                    .ok_or(EE::InvalidTarget)?
            }
        };
        let mut np = decode_key_path(tree, kp)?;
        if let Some(last) = np.last_mut() {
            *last = String::from(new_key);
        }
        let parent = tree.parent_of(owner);
        if tree.kind_of(owner) == Some(SK::ENTRY) {
            check_dup(tree, parent, &np, Some(owner))?;
        } else {
            check_sec_rename(tree, owner, &np)?;
        }
        let (to, slot, tid) = last_seg_tok(tree, kp).ok_or(EE::InvalidTarget)?;
        let old = *tree.token(tid).ok_or(EE::InvalidTarget)?;
        let mut out = Vec::new();
        let (nk, nf) = format_toml_key(new_key, Some(&old), false, &mut out);
        BatchEditor::run(tree, |ed| {
            replace_single_token(ed, to, slot, tid, nk, nf, out, None)
        })
    }
    fn patch_caps(&self) -> u8 {
        patch_caps::MULTI_STEP
    }
    fn is_mutable_map_container(&self, tree: &CstTree, nid: NodeId) -> bool {
        matches!(
            tree.kind_of(nid),
            Some(SK::ROOT | SK::OBJECT | SK_TABLE_SECTION | SK_ARRAY_TABLE_SECTION)
        )
    }
    fn is_array_container(
        &self,
        tree: &CstTree,
        nid: NodeId,
        last: Option<EditStep<'_>>,
        _: Option<&str>,
    ) -> bool {
        tree.kind_of(nid) == Some(SK::ARRAY) || is_aot_array(tree, nid, last)
    }
    fn plan_patch(&self, tree: &CstTree, nid: NodeId, req: PatchReq<'_>) -> Result<PatchPlan, EE> {
        Ok(match req {
            PatchReq::Replace { last, .. } if is_aot_array(tree, nid, last) => {
                PatchPlan::ReconcileAot {
                    nodes: collect_aot_sections(tree, nid),
                }
            }
            PatchReq::Replace { last, value } if is_section_obj(tree, nid, last) => {
                if matches!(value, ValueSpec::Object(_)) {
                    PatchPlan::ReconcileObject
                } else if !matches!(last, Some(EditStep::Index(_))) {
                    PatchPlan::DeleteNodes {
                        nodes: vec![nid],
                        then_add: true,
                    }
                } else {
                    PatchPlan::Default
                }
            }
            PatchReq::Add { last } if is_aot_array(tree, nid, last) => PatchPlan::ReconcileAot {
                nodes: collect_aot_sections(tree, nid),
            },
            PatchReq::Remove { last } if is_aot_array(tree, nid, last) => PatchPlan::DeleteNodes {
                nodes: collect_aot_sections(tree, nid)
                    .into_iter()
                    .filter(|&n| n != nid)
                    .collect(),
                then_add: false,
            },
            _ => PatchPlan::Default,
        })
    }
    fn extract_subtree_doc(
        &self,
        tree: &CstTree,
        nid: NodeId,
        _: Option<EditStep<'_>>,
    ) -> Option<(Vec<u8>, bool)> {
        matches!(tree.kind_of(nid), Some(SK::SCALAR | SK::ARRAY | SK::OBJECT)).then(|| {
            let mut buf = b"k = ".to_vec();
            tree.render_subtree_into(nid, &mut buf);
            (buf, true)
        })
    }

    fn insert(
        &self,
        tree: &mut CstTree,
        container: ChildId,
        pos: Position,
        spec: InsertSpec,
    ) -> Result<NodeId, EE> {
        let (c, nl) = (
            container.as_node().ok_or(EE::InvalidTarget)?,
            detect_newline_style(tree, tree.root()),
        );
        let ck = tree.kind_of(c).ok_or(EE::InvalidTarget)?;
        if matches!(ck, SK::ROOT | SK_TABLE_SECTION | SK_ARRAY_TABLE_SECTION) {
            let InsertSpec::Member { key, value } = spec else {
                return Err(EE::InvalidTarget);
            };
            check_dup(tree, c, core::slice::from_ref(&key), None)?;
            let kids = tree.children_of(c);
            let slots = slot_idx_where(tree, c, |k| k == SK::ENTRY);
            let first = if ck == SK::ROOT {
                0
            } else {
                slot_idx_where(tree, c, |k| k == SK_HEADER)
                    .first()
                    .map_or(0, |p| p + 1)
            };
            let end = if ck == SK::ROOT {
                kids.iter()
                    .position(|x| {
                        x.as_node().is_some_and(|n| is_sec(tree, n))
                            || x.as_token().is_some_and(|t| tree.is_tok_kind(t, TK::EOF))
                    })
                    .unwrap_or(kids.len())
            } else {
                kids.len()
            };
            let ind = slots
                .last()
                .and_then(|&s| tree.child_node(c, s))
                .map(|n| leading_indent_bytes(tree, n))
                .unwrap_or_default();
            return insert_body_kv(
                tree,
                c,
                (&slots, first, end),
                pos,
                ck == SK::ROOT,
                (&ind, nl),
                |ed, _, lead| build_entry(ed, &key, &value, &lead, nl),
            );
        }
        if !matches!(ck, SK::OBJECT | SK::ARRAY) {
            return Err(EE::InvalidTarget);
        }
        if let (SK::OBJECT, InsertSpec::Member { key, .. }) = (ck, &spec) {
            check_dup(tree, c, core::slice::from_ref(key), None)?;
        }
        insert_flow_kv(tree, c, pos, true, nl, |ed, l, t| match (ck, spec) {
            (SK::OBJECT, InsertSpec::Member { key, value }) => {
                let (s1, s2) = (ed.sp()?, ed.sp()?);
                let (kp, eq, vn) = (
                    build_kp(ed, &[key], &l, &[s1])?,
                    synth_tok(ed, TK::PUNCT, 0, b"=", &[], &[s2])?,
                    build_val(ed, &value, &[], &t, 0)?,
                );
                Ok(ed.alloc_synth_node(SK::ENTRY, NF::FLOW, 0, &[kp, eq, ChildId::node(vn)?])?)
            }
            (SK::ARRAY, InsertSpec::Item(value)) => {
                let vn = build_val(ed, &value, &l, &t, 0)?;
                Ok(ed.alloc_synth_node(SK::ITEM, NF::FLOW, 0, &[ChildId::node(vn)?])?)
            }
            _ => Err(EE::InvalidTarget),
        })
    }
}

fn is_sec(t: &CstTree, n: NodeId) -> bool {
    matches!(
        t.kind_of(n),
        Some(SK_TABLE_SECTION | SK_ARRAY_TABLE_SECTION)
    )
}
fn for_each_scoped_sec(
    t: &CstTree,
    start: usize,
    bound: Option<&[String]>,
    mut f: impl FnMut(usize, NodeId, &[String]) -> bool,
) {
    for (i, &c) in t.children_of(t.root()).iter().enumerate().skip(start) {
        let Some(s) = c.as_node().filter(|&n| is_sec(t, n)) else {
            continue;
        };
        let Ok(hp) = section_path(t, s) else { continue };
        if bound.is_some_and(|b| t.kind_of(s) == Some(SK_ARRAY_TABLE_SECTION) && b.starts_with(&hp))
            || !f(i, s, &hp)
        {
            break;
        }
    }
}
fn sec_scope(t: &CstTree, n: NodeId) -> Option<NodeId> {
    match t.kind_of(n) {
        Some(SK_ARRAY_TABLE_SECTION) => Some(n),
        Some(SK_TABLE_SECTION) => encl_aot(t, n),
        _ => None,
    }
}
fn is_aot_array(t: &CstTree, n: NodeId, last: Option<EditStep<'_>>) -> bool {
    t.kind_of(n) == Some(SK_ARRAY_TABLE_SECTION) && !matches!(last, Some(EditStep::Index(_)))
}
fn is_section_obj(t: &CstTree, n: NodeId, last: Option<EditStep<'_>>) -> bool {
    t.kind_of(n) == Some(SK_TABLE_SECTION)
        || (t.kind_of(n) == Some(SK_ARRAY_TABLE_SECTION)
            && matches!(last, Some(EditStep::Index(_))))
}
fn collect_aot_sections(t: &CstTree, first: NodeId) -> Vec<NodeId> {
    let (Ok(want), Some(pos)) = (
        section_path(t, first),
        t.children_of(t.root())
            .iter()
            .position(|c| c.as_node() == Some(first)),
    ) else {
        return vec![first];
    };
    let mut out = Vec::new();
    for_each_scoped_sec(t, pos, None, |_, s, hp| {
        if t.kind_of(s) != Some(SK_ARRAY_TABLE_SECTION) {
            return true;
        } else if hp.len() < want.len() && want.starts_with(hp) {
            return false;
        } else if hp == want {
            out.push(s);
        }
        true
    });
    out
}
fn section_kp(t: &CstTree, s: NodeId) -> Result<NodeId, EE> {
    let h = t
        .children_of(s)
        .iter()
        .find_map(|c| c.as_node().filter(|&n| t.kind_of(n) == Some(SK_HEADER)))
        .ok_or(EE::InvalidTarget)?;
    t.children_of(h)
        .iter()
        .find_map(|c| c.as_node().filter(|&n| t.kind_of(n) == Some(SK_KEY_PATH)))
        .ok_or(EE::InvalidTarget)
}
fn section_path(t: &CstTree, s: NodeId) -> Result<Vec<String>, EE> {
    decode_key_path(t, section_kp(t, s)?)
}
fn nth_seg(t: &CstTree, kp: NodeId, i: usize) -> Option<NodeId> {
    t.children_of(kp)
        .iter()
        .filter_map(|c| c.as_node().filter(|&n| t.kind_of(n) == Some(SK_KEY_SEG)))
        .nth(i)
}
fn resolve_val(t: &CstTree, c: ChildId) -> Result<NodeId, EE> {
    let n = c.as_node().ok_or(EE::InvalidTarget)?;
    match t.kind_of(n) {
        Some(SK::SCALAR | SK::ARRAY | SK::OBJECT) => Ok(n),
        Some(SK::ENTRY | SK::ITEM) => entry_value_node(t, n).ok_or(EE::InvalidTarget),
        _ => Err(EE::InvalidTarget),
    }
}
fn validate_raw(raw: &str) -> Result<(CstTree, NodeId), EE> {
    let mut probe = Vec::with_capacity(raw.len() + 4);
    probe.extend_from_slice(b"k = ");
    probe.extend_from_slice(raw.as_bytes());
    let tree = parse_toml_cst(SourceBuf::from_utf8(probe)?, &TomlParseOptions::default())?;
    let val = validate_assign_raw_probe(&tree, SK::ENTRY, entry_value_node)?;
    if tree.last_token(val).is_some_and(|t| {
        let tr = tree.trailing_trivia(t);
        has_comment(tr) || has_nl(tr)
    }) {
        return Err(EE::SyntaxError);
    }
    Ok((tree, val))
}
fn check_dup(tree: &CstTree, ctr: NodeId, np: &[String], skip: Option<NodeId>) -> Result<(), EE> {
    for &c in tree.children_of(ctr) {
        if let Some(en) = c
            .as_node()
            .filter(|&n| Some(n) != skip && tree.kind_of(n) == Some(SK::ENTRY))
            && let Some(kp) = entry_key_path_node(tree, en)
            && let Ok(d) = decode_key_path(tree, kp)
            && (d == np || d.starts_with(np) || np.starts_with(&d))
        {
            return Err(EE::BadName);
        }
    }
    if matches!(
        tree.kind_of(ctr),
        Some(SK::ROOT | SK_TABLE_SECTION | SK_ARRAY_TABLE_SECTION)
    ) {
        let mut full = if tree.kind_of(ctr) == Some(SK::ROOT) {
            Vec::new()
        } else {
            section_path(tree, ctr)?
        };
        full.extend(np.iter().cloned());
        if find_sec(tree, sec_scope(tree, ctr), &full).is_some() {
            return Err(EE::BadName);
        }
    }
    Ok(())
}
fn entries_conflict(tree: &CstTree, ctr: NodeId, prefix: &[String], np: &[String]) -> bool {
    for &c in tree.children_of(ctr) {
        if let Some(en) = c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::ENTRY))
            && let Some(kp) = entry_key_path_node(tree, en)
            && let Ok(d) = decode_key_path(tree, kp)
        {
            let mut full = prefix.to_vec();
            full.extend(d);
            if full == np || np.starts_with(&full) || full.starts_with(np) {
                return true;
            }
        }
    }
    false
}
fn check_sec_rename(tree: &CstTree, owner: NodeId, np: &[String]) -> Result<(), EE> {
    if section_path(tree, owner).ok().as_deref() == Some(np) {
        return Ok(());
    }
    let (root, scope) = (tree.root(), encl_aot(tree, owner));
    if scope.is_none() && entries_conflict(tree, root, &[], np) {
        return Err(EE::BadName);
    }
    let (is_aot, mut seen) = (tree.kind_of(owner) == Some(SK_ARRAY_TABLE_SECTION), false);
    for &c in tree.children_of(root) {
        let Some(s) = c.as_node().filter(|&n| is_sec(tree, n)) else {
            continue;
        };
        if s == owner {
            seen = true;
            continue;
        } else if Some(s) != scope && encl_aot(tree, s) != scope {
            continue;
        }
        let Ok(hp) = section_path(tree, s) else {
            continue;
        };
        if hp == np
            || (is_aot && !seen && hp.starts_with(np))
            || (np.starts_with(&hp) && entries_conflict(tree, s, &hp, np))
            || (hp.starts_with(np) && entries_conflict(tree, owner, np, &hp))
        {
            return Err(EE::BadName);
        }
    }
    Ok(())
}
fn mutate_comment(
    tree: &mut CstTree,
    raw: NodeId,
    head: bool,
    text: Option<&str>,
) -> Result<(), EE> {
    if matches!(
        tree.kind_of(raw),
        Some(SK_KEY_SEG | SK_KEY_PATH | SK_HEADER)
    ) {
        return Err(EE::InvalidTarget);
    }
    let nid = match tree.kind_of(raw) {
        Some(SK::SCALAR | SK::ARRAY | SK::OBJECT)
            if matches!(
                tree.kind_of(tree.parent_of(raw)),
                Some(SK::ENTRY | SK::ITEM)
            ) =>
        {
            tree.parent_of(raw)
        }
        _ => raw,
    };
    if text.is_some()
        && tree.kind_of(tree.parent_of(nid)) == Some(SK::OBJECT)
        && !is_multiline_interior(tree, tree.parent_of(nid))
    {
        return Err(EE::LayoutConflict);
    } else if let Some(t) = text {
        if !head && t.contains(['\n', '\r']) {
            return Err(EE::UnspellableValue);
        }
        for l in t.split('\n') {
            validate_comment_bytes(l.strip_suffix('\r').unwrap_or(l).as_bytes())?;
        }
    }
    let target = if !head && is_sec(tree, nid) {
        tree.children_of(nid)
            .iter()
            .find_map(|c| c.as_node().filter(|&n| tree.kind_of(n) == Some(SK_HEADER)))
            .ok_or(EE::InvalidTarget)?
    } else {
        nid
    };
    mutate_hash_comment(tree, nid, target, head, text, false)
}
fn last_seg_tok(tree: &CstTree, kp: NodeId) -> Option<(NodeId, usize, TokenId)> {
    for (i, c) in tree.children_of(kp).iter().enumerate().rev() {
        if let Some(s) = c.as_node().filter(|&n| tree.kind_of(n) == Some(SK_KEY_SEG))
            && let Some(t) = tree.first_token(s)
        {
            return Some((s, 0, t));
        } else if let Some(t) = c.as_token()
            && matches!(
                tree.token(t).map(|k| k.token_kind()),
                Some(TK::IDENT | TK::STRING)
            )
        {
            return Some((kp, i, t));
        }
    }
    None
}
fn find_entry(tree: &CstTree, ctr: NodeId, want: &[String]) -> Option<NodeId> {
    let mut pref = None;
    for &c in tree.children_of(ctr) {
        let Some(en) = c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::ENTRY)) else {
            continue;
        };
        let Some(kp) = entry_key_path_node(tree, en) else {
            continue;
        };
        let Ok(d) = decode_key_path(tree, kp) else {
            continue;
        };
        if d == want {
            return entry_value_node(tree, en);
        } else if pref.is_none() && d.len() > want.len() && d.starts_with(want) {
            pref = nth_seg(tree, kp, want.len() - 1);
        }
    }
    pref
}
fn encl_aot(tree: &CstTree, sec: NodeId) -> Option<NodeId> {
    let (cur, kids) = (section_path(tree, sec).ok()?, tree.children_of(tree.root()));
    let pos = kids.iter().position(|c| c.as_node() == Some(sec))?;
    kids[..pos]
        .iter()
        .rev()
        .filter_map(|c| {
            c.as_node()
                .filter(|&n| tree.kind_of(n) == Some(SK_ARRAY_TABLE_SECTION))
        })
        .find(|&s| {
            section_path(tree, s).is_ok_and(|hp| hp.len() < cur.len() && cur.starts_with(&hp))
        })
}
fn find_sec(tree: &CstTree, aot: Option<NodeId>, want: &[String]) -> Option<NodeId> {
    let (start, sh) = match aot {
        Some(a) => (
            tree.children_of(tree.root())
                .iter()
                .position(|c| c.as_node() == Some(a))?
                + 1,
            Some(section_path(tree, a).ok()?),
        ),
        None => (0, None),
    };
    let (mut found, mut pref) = (None, None);
    for_each_scoped_sec(tree, start, sh.as_deref(), |_, s, hp| {
        if hp == want {
            found = Some(s);
            return false;
        } else if pref.is_none()
            && hp.len() > want.len()
            && hp.starts_with(want)
            && let Ok(kp) = section_kp(tree, s)
        {
            pref = nth_seg(tree, kp, want.len() - 1);
        }
        true
    });
    found.or(pref)
}
fn build_kp(
    ed: &mut BatchEditor<'_>,
    segs: &[String],
    l: &[TriviaPiece],
    t: &[TriviaPiece],
) -> Result<ChildId, EE> {
    let mut kids = Vec::with_capacity(segs.len() * 2);
    for (i, seg) in segs.iter().enumerate() {
        let mut buf = Vec::new();
        let (tk, tf) = format_toml_key(seg, None, false, &mut buf);
        let x = synth_tok(
            ed,
            tk,
            tf,
            &buf,
            if i == 0 { l } else { &[] },
            if i + 1 == segs.len() { t } else { &[] },
        )?;
        kids.push(ChildId::node(ed.alloc_synth_node(
            SK_KEY_SEG,
            0,
            i as u32,
            &[x],
        )?)?);
        if i + 1 < segs.len() {
            kids.push(synth_tok(ed, TK::PUNCT, 0, b".", &[], &[])?);
        }
    }
    Ok(ChildId::node(ed.alloc_synth_node(
        SK_KEY_PATH,
        0,
        0,
        &kids,
    )?)?)
}
fn build_entry(
    ed: &mut BatchEditor<'_>,
    k: &str,
    v: &ValueSpec,
    lead: &[TriviaPiece],
    nl: &[u8],
) -> Result<NodeId, EE> {
    let (s1, s2, vnl) = (ed.sp()?, ed.sp()?, ed.nl(nl)?);
    let (kp, eq, vn) = (
        build_kp(ed, &[String::from(k)], lead, &[s1])?,
        synth_tok(ed, TK::PUNCT, 0, b"=", &[], &[s2])?,
        build_val(ed, v, &[], &[vnl], 0)?,
    );
    Ok(ed.alloc_synth_node(SK::ENTRY, 0, 0, &[kp, eq, ChildId::node(vn)?])?)
}
fn build_val(
    ed: &mut BatchEditor<'_>,
    v: &ValueSpec,
    l: &[TriviaPiece],
    t: &[TriviaPiece],
    d: usize,
) -> Result<NodeId, EE> {
    check_depth_limit(d, 256)?;
    match v {
        ValueSpec::Null => Err(EE::UnspellableValue),
        ValueSpec::Bool(_) | ValueSpec::Int(_) | ValueSpec::Float(_) | ValueSpec::String(_) => {
            let (tk, tf, b) = format_toml_scalar(v, None, None)?;
            let x = synth_tok(ed, tk, tf, &b, l, t)?;
            Ok(ed.alloc_synth_node(SK::SCALAR, 0, 0, &[x])?)
        }
        ValueSpec::Raw(r) => {
            let (parsed, pval) = validate_raw(r)?;
            clone_subtree(ed, Some(&parsed), pval, None, l, t)
        }
        ValueSpec::Array(it) => {
            build_flow_array(ed, it, l, t, |e, x| build_val(e, x, &[], &[], d + 1))
        }
        ValueSpec::Object(ms) => build_flow_object(
            ed,
            ms,
            SK::ENTRY,
            l,
            t,
            |e, k, s1| build_kp(e, &[String::from(k)], &[], &[s1]),
            |e, x| build_val(e, x, &[], &[], d + 1),
        ),
    }
}
