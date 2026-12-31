//! Dotenv [`CstEditDriver`] and public byte-preserving CST edit operations.

#![forbid(unsafe_code)]

use alloc::{string::String, vec::Vec};

use super::parse::{
    FLAG_BACKTICK, is_valid_key, member_has_export, member_key_token, member_val_node,
};
use super::write::{can_literal_quote, is_safe_bare_value};
use super::{DotenvCstAdapter, root_value_node};
use crate::model::TreeTape;
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit, FactSelector, InsertSpec, Position,
    ValueSpec, impl_kv_cst_adapter,
};
use crate::model::cst::editor::{BatchEditor, TapeProvenance};
use crate::model::cst::helpers::{
    build_kv_member_node, capture_file_prefix, detect_newline_with_ancestors, ensure_node_nl,
    ensure_prev_newline, format_kv_primitive, has_nl, kv_delete_member, kv_find_member_val,
    kv_member_slots, kv_move_member_same, kv_reorder_members, kv_replace_scalar_tok, kv_set_fact,
    mutate_kv_comment, probe_kv_raw, resolve_child_slot, resolve_entry_by_kind,
    resolve_member_scalar_val, transfer_file_prefix, unwrap_kv_comment_entry,
};
use crate::model::cst::layout::{EditError as EE, EditError};
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId, token_flags as TF};
use crate::model::cst::trivia::{CommentPolicy, CommentStyle};
use crate::model::cst::{SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::TreeFacts;
use crate::model::write::write_quoted_escaped_str_sink;

fn member_eq_token(tree: &CstTree, m: NodeId) -> Option<TokenId> {
    tree.children_of(m)
        .get(1 + usize::from(member_has_export(tree, m)))?
        .as_token()
}

fn format_dotenv_scalar(
    value: &ValueSpec,
    old_flags: u8,
    eq_has_ws: bool,
) -> Result<(TK, u8, Vec<u8>), EE> {
    let mut b = Vec::new();
    let text = if let Some(res) = format_kv_primitive(value, true, &mut b) {
        res?;
        String::from_utf8(b).map_err(|_| EE::UnspellableValue)?
    } else if let ValueSpec::String(s) = value {
        s.clone()
    } else if let ValueSpec::Raw(raw) = value {
        let pfx: &[u8] = if eq_has_ws { b"K= " } else { b"K=" };
        let (tree, _, vt, tk, fl) = probe_kv_raw(
            (pfx, raw, b""),
            super::parse_dotenv_cst,
            root_value_node,
            1,
            member_val_node,
            false,
        )?;
        return Ok((tk, fl, tree.token_bytes(vt).to_vec()));
    } else {
        return Err(EE::UnspellableValue);
    };
    let mut out = Vec::with_capacity(text.len() + 2);
    for (fl, q) in [(TF::SINGLE_QUOTED, b'\''), (FLAG_BACKTICK, b'`')] {
        if (old_flags & fl) != 0 && can_literal_quote(&text, q, false) {
            out.push(q);
            out.extend_from_slice(text.as_bytes());
            out.push(q);
            return Ok((TK::STRING, fl, out));
        }
    }
    if (old_flags & TF::DOUBLE_QUOTED) != 0 || !is_safe_bare_value(&text, false) {
        write_quoted_escaped_str_sink(text.as_bytes(), b'"', false, &mut out);
        return Ok((TK::STRING, TF::DOUBLE_QUOTED, out));
    }
    Ok((TK::SCALAR, 0, text.into_bytes()))
}

fn mutate_comment(
    tree: &mut CstTree,
    target: ChildId,
    sel: FactSelector,
    body: Option<&str>,
) -> Result<(), EE> {
    let inline = if sel == FactSelector::InlineComment {
        let entry = unwrap_kv_comment_entry(tree, target)?;
        Some(tree.last_token_with_owner(entry).ok_or(EE::InvalidTarget)?)
    } else {
        None
    };
    let need_nl = root_value_node(tree)
        .and_then(|n| tree.last_token(n))
        .is_some_and(|lt| !has_nl(tree.trailing_trivia(lt)));
    mutate_kv_comment(
        tree,
        target,
        sel,
        body,
        CommentStyle::HASH_LINE,
        inline,
        |ed, nl, lead| {
            if need_nl {
                lead.push(ed.nl(nl)?);
            }
            Ok(())
        },
    )
}

impl_kv_cst_adapter!(DotenvCstAdapter);

macro_rules! drv { ($($i:item)*) => { $($i)* }; }
impl CstEditDriver for DotenvCstAdapter {
    drv! {
        fn parse(&self, src: SourceBuf) -> Result<CstTree, EE> { super::parse_dotenv_cst_with_options(src, self.options()) }
        fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EE> { super::validate_with_options(bytes, self.options()) }
        fn project_tape<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> { super::project_dotenv_tape_with_options(tree, self.options()) }
        fn project_tape_all_keys<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> { let mut opts = self.options(); opts.duplicates = crate::model::format::Duplicates::All; super::project_dotenv_tape_with_options(tree, opts) }
        fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> { root_value_node(tree) }
        fn delete(&self, tree: &mut CstTree, target: ChildId, policy: CommentPolicy) -> Result<DeleteOutcome, EE> { kv_delete_member(tree, target, policy) }
        fn reorder(&self, tree: &mut CstTree, container: ChildId, new_order: &[usize]) -> Result<(), EE> { kv_reorder_members(tree, container, new_order, ensure_node_nl) }
        fn move_node(&self, tree: &mut CstTree, src: ChildId, dst: ChildId, pos: Position, policy: CommentPolicy) -> Result<DeleteOutcome, EE> { kv_move_member_same(tree, src, dst, pos, policy, ensure_node_nl) }
        fn delete_fact(&self, tree: &mut CstTree, target: ChildId, selector: FactSelector) -> Result<(), EE> { mutate_comment(tree, target, selector, None) }
        fn set_fact(&self, tree: &mut CstTree, target: ChildId, fact: FactEdit) -> Result<(), EE> { kv_set_fact(tree, target, fact, true, mutate_comment) }
        fn rename(&self, tree: &mut CstTree, target: ChildId, new_key: &str) -> Result<(), EE> { if !is_valid_key(new_key) { return Err(EE::BadName); } let (_, _, mn) = resolve_entry_by_kind(tree, target, |k| k == SK::MEMBER, |k| k == SK::SCALAR)?; let kt = member_key_token(tree, mn).ok_or(EE::InvalidTarget)?; BatchEditor::run(tree, |ed| { ed.replace_token_bytes_in(mn, kt, new_key.as_bytes().to_vec()); Ok(()) }) }
        fn resolve_step(&self, tree: &mut CstTree, cur: NodeId, step: EditStep<'_>) -> Result<NodeId, EE> { let (Some(SK::OBJECT), EditStep::Key(k)) = (tree.kind_of(cur), step) else { return Err(EE::NotFound); }; kv_find_member_val(tree, cur, k.as_bytes(), member_key_token, member_val_node).ok_or(EE::NotFound) }
        fn set(&self, tree: &mut CstTree, target: ChildId, value: ValueSpec) -> Result<(), EE> { let vn = resolve_member_scalar_val(tree, target, member_val_node)?; let vt = tree.first_token(vn).ok_or(EE::InvalidTarget)?; let pm = tree.parent_of(vn); let eq_ws = tree.kind_of(pm) == Some(SK::MEMBER) && member_eq_token(tree, pm).is_some_and(|t| !tree.trailing_trivia(t).is_empty()); let (nk, nf, nb) = format_dotenv_scalar(&value, tree.token(vt).ok_or(EE::InvalidTarget)?.flags, eq_ws)?; let need_sp = (nf & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED | FLAG_BACKTICK)) == 0 && tree.trailing_trivia(vt).first().is_some_and(|p| p.kind().is_comment()); kv_replace_scalar_tok(tree, vn, (vt, nk, nf, &nb), need_sp, |_| Ok(())) }
        fn insert(&self, tree: &mut CstTree, container: ChildId, pos: Position, spec: InsertSpec) -> Result<NodeId, EE> { let (c, InsertSpec::Member { key, value }) = (container.as_node().ok_or(EE::InvalidTarget)?, spec) else { return Err(EE::InvalidTarget); }; if tree.kind_of(c) != Some(SK::OBJECT) { return Err(EE::InvalidTarget); } else if !is_valid_key(&key) { return Err(EE::BadName); } let (slots, end) = (kv_member_slots(tree, c), tree.children_of(c).len()); let (slot, nl, (vk, vf, vb), old_pfx) = (resolve_child_slot(tree, c, &slots, slots.first().copied().unwrap_or(end), end, pos)?, detect_newline_with_ancestors(tree, c), format_dotenv_scalar(&value, 0, false)?, capture_file_prefix(tree, false)); let mn = BatchEditor::run(tree, |ed| { ensure_prev_newline(ed, c, slot, nl)?; let mn = build_kv_member_node(ed, (TK::IDENT, key.as_bytes()), &[], Some((b"=", &[])), (vk, vf, &vb), nl)?; ed.insert_child(c, slot, ChildId::node(mn)?); Ok(mn) })?; transfer_file_prefix(tree, old_pfx, false, nl)?; Ok(mn) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn move_node_adds_nl_and_preserves_bom() {
        let env = DotenvCstAdapter::default();
        let mut t = env
            .parse(SourceBuf::from_utf8("\u{FEFF}A=1\nB=2 # note".as_bytes().to_vec()).unwrap())
            .unwrap();
        let (r, b) = (
            root_value_node(&t).unwrap(),
            env.resolve_path(&mut t, &[EditStep::Key("B")]).unwrap(),
        );
        CstEditDriver::move_node(
            &env,
            &mut t,
            ChildId::node(b).unwrap(),
            ChildId::node(r).unwrap(),
            Position::First,
            CommentPolicy::DeleteAttached,
        )
        .unwrap();
        assert_eq!(t.render(), "\u{FEFF}B=2 # note\nA=1\n".as_bytes());
    }
}
