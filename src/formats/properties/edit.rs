//! Java `.properties` [`CstEditDriver`] and public byte-preserving CST edit operations.

#![forbid(unsafe_code)]

use alloc::vec::Vec;

use super::parse::{decode_properties_text, member_key_token, member_sep_token, member_val_node};
use super::write::escape_prop_bytes;
use super::{PropertiesCstAdapter, root_value_node};
use crate::model::TreeTape;
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit, FactSelector, InsertSpec, Position,
    ValueSpec, impl_kv_cst_adapter,
};
use crate::model::cst::editor::{BatchEditor, TapeProvenance};
use crate::model::cst::helpers::{
    build_kv_member_node, capture_file_prefix, detect_kv_comment_style, detect_kv_sep_style,
    detect_newline_with_ancestors, format_kv_primitive, has_nl, kv_delete_member, kv_member_slots,
    kv_move_member_same, kv_reorder_members, kv_replace_scalar_tok, kv_set_fact, mutate_kv_comment,
    probe_kv_raw, resolve_child_slot, resolve_entry_by_kind, resolve_member_scalar_val, synth_tok,
    transfer_file_prefix,
};
use crate::model::cst::layout::{EditError as EE, EditError};
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree, NodeId};
use crate::model::cst::trivia::{CommentPolicy, CommentStyle};
use crate::model::cst::{SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::TreeFacts;

const BANG_STYLE: CommentStyle = CommentStyle {
    line_prefix: Some("! "),
    block_delims: None,
    block_forbidden: None,
    pad_block_spaces: false,
};

fn ensure_node_nl_prop(ed: &mut BatchEditor<'_>, node: NodeId, nl: &[u8]) -> Result<(), EE> {
    let Some((o, lt)) = ed.tree().last_token_with_owner(node) else {
        return Ok(());
    };
    if has_nl(ed.tree().trailing_trivia(lt)) {
        return Ok(());
    }
    let raw = ed.tree().token_bytes(lt);
    if raw.iter().rev().take_while(|&&b| b == b'\\').count() % 2 == 1 {
        let trimmed = raw[..raw.len() - 1].to_vec();
        ed.replace_token_bytes_in(o, lt, trimmed);
    } else if raw.is_empty()
        && ed.tree().trailing_trivia(lt).is_empty()
        && ed.tree().kind_of(node) == Some(SK::MEMBER)
        && member_sep_token(ed.tree(), node).is_none()
        && let Some(kt) = member_key_token(ed.tree(), node)
        && ed.tree().trailing_trivia(kt).is_empty()
    {
        let kraw = ed.tree().token_bytes(kt);
        if kraw.iter().rev().take_while(|&&b| b == b'\\').count() % 2 == 1 {
            let trimmed = kraw[..kraw.len() - 1].to_vec();
            ed.replace_token_bytes_in(node, kt, trimmed);
        }
    }
    let mut nt = ed.tree().trailing_trivia(lt).to_vec();
    nt.push(ed.nl(nl)?);
    ed.set_trail(o, lt, nt);
    Ok(())
}

fn format_prop_value(value: &ValueSpec) -> Result<Vec<u8>, EE> {
    let mut out = Vec::new();
    if let Some(res) = format_kv_primitive(value, true, &mut out) {
        res?;
    } else if let ValueSpec::String(s) = value {
        escape_prop_bytes(s, false, false, &mut out);
    } else if let ValueSpec::Raw(raw) = value {
        if raw.ends_with(['\r', '\n'])
            || raw.bytes().rev().take_while(|&c| c == b'\\').count() % 2 == 1
        {
            return Err(EE::SyntaxError);
        }
        let (tree, root, _, _, _) = probe_kv_raw(
            (b"k=", raw, b"\nz=1\n"),
            super::parse_properties_cst,
            root_value_node,
            2,
            member_val_node,
            true,
        )?;
        let mn = tree.child_node(root, 0).ok_or(EE::SyntaxError)?;
        if !member_sep_token(&tree, mn).is_some_and(|st| tree.trailing_trivia(st).is_empty()) {
            return Err(EE::SyntaxError);
        }
        out.extend_from_slice(raw.as_bytes());
    } else {
        return Err(EE::UnspellableValue);
    }
    Ok(out)
}

fn mutate_comment(
    tree: &mut CstTree,
    target: ChildId,
    sel: FactSelector,
    body: Option<&str>,
) -> Result<(), EE> {
    let style = detect_kv_comment_style(tree, false, b'!', BANG_STYLE, CommentStyle::HASH_LINE);
    let last_m = root_value_node(tree)
        .and_then(|r| tree.children_of(r).iter().rev().find_map(|c| c.as_node()));
    mutate_kv_comment(tree, target, sel, body, style, None, |ed, nl, _| {
        if let Some(m) = last_m {
            ensure_node_nl_prop(ed, m, nl)?;
        }
        Ok(())
    })
}

impl_kv_cst_adapter!(PropertiesCstAdapter);

macro_rules! drv { ($($i:item)*) => { $($i)* }; }
impl CstEditDriver for PropertiesCstAdapter {
    drv! {
        fn parse(&self, src: SourceBuf) -> Result<CstTree, EE> { super::parse_properties_cst_with_options(src, self.options()) }
        fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EE> { super::validate_with_options(bytes, self.options()) }
        fn project_tape<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> { super::project_properties_tape_with_options(tree, self.options()) }
        fn project_tape_all_keys<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> { let mut opts = self.options(); opts.duplicates = crate::model::format::Duplicates::All; super::project_properties_tape_with_options(tree, opts) }
        fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> { root_value_node(tree) }
        fn delete(&self, tree: &mut CstTree, target: ChildId, policy: CommentPolicy) -> Result<DeleteOutcome, EE> { kv_delete_member(tree, target, policy) }
        fn reorder(&self, tree: &mut CstTree, container: ChildId, new_order: &[usize]) -> Result<(), EE> { kv_reorder_members(tree, container, new_order, ensure_node_nl_prop) }
        fn move_node(&self, tree: &mut CstTree, src: ChildId, dst: ChildId, pos: Position, policy: CommentPolicy) -> Result<DeleteOutcome, EE> { kv_move_member_same(tree, src, dst, pos, policy, ensure_node_nl_prop) }
        fn delete_fact(&self, tree: &mut CstTree, target: ChildId, selector: FactSelector) -> Result<(), EE> { mutate_comment(tree, target, selector, None) }
        fn set_fact(&self, tree: &mut CstTree, target: ChildId, fact: FactEdit) -> Result<(), EE> { kv_set_fact(tree, target, fact, false, mutate_comment) }
        fn rename(&self, tree: &mut CstTree, target: ChildId, new_key: &str) -> Result<(), EE> { if new_key.is_empty() { return Err(EE::BadName); } let (_, _, mn) = resolve_entry_by_kind(tree, target, |k| k == SK::MEMBER, |k| k == SK::SCALAR)?; let kt = member_key_token(tree, mn).ok_or(EE::InvalidTarget)?; let mut ek = Vec::new(); escape_prop_bytes(new_key, true, false, &mut ek); BatchEditor::run(tree, |ed| { ed.replace_token_bytes_in(mn, kt, ek); Ok(()) }) }
        fn resolve_step(&self, tree: &mut CstTree, cur: NodeId, step: EditStep<'_>) -> Result<NodeId, EE> { let (Some(SK::OBJECT), EditStep::Key(k)) = (tree.kind_of(cur), step) else { return Err(EE::NotFound); }; let kb = k.as_bytes(); tree.children_of(cur).iter().rev().find_map(|c| { let mn = c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::MEMBER))?; let kt = member_key_token(tree, mn)?; decode_properties_text(tree.token_bytes(kt)).is_ok_and(|dk| dk.as_ref() == kb).then(|| member_val_node(tree, mn)).flatten() }).ok_or(EE::NotFound) }
        fn set(&self, tree: &mut CstTree, target: ChildId, value: ValueSpec) -> Result<(), EE> { let vn = resolve_member_scalar_val(tree, target, member_val_node)?; let (vt, mut nb) = (tree.first_token(vn).ok_or(EE::InvalidTarget)?, format_prop_value(&value)?); let mn = tree.parent_of(vn); let no_sep = member_sep_token(tree, mn).is_none(); let need_sep = !nb.is_empty() && no_sep && member_key_token(tree, mn).is_some_and(|kt| tree.trailing_trivia(kt).is_empty()); if no_sep && !need_sep && matches!(nb.first(), Some(b'=' | b':')) { nb.insert(0, b'\\'); } kv_replace_scalar_tok(tree, vn, (vt, TK::SCALAR, 0, &nb), false, |ed| { if need_sep { let eq = synth_tok(ed, TK::PUNCT, 0, b"=", &[], &[])?; ed.insert_child(mn, 1, eq); } Ok(()) }) }
        fn insert(&self, tree: &mut CstTree, container: ChildId, pos: Position, spec: InsertSpec) -> Result<NodeId, EE> { let (c, InsertSpec::Member { key, value }) = (container.as_node().ok_or(EE::InvalidTarget)?, spec) else { return Err(EE::InvalidTarget); }; if tree.kind_of(c) != Some(SK::OBJECT) { return Err(EE::InvalidTarget); } else if key.is_empty() { return Err(EE::BadName); } let (slots, end) = (kv_member_slots(tree, c), tree.children_of(c).len()); let (slot, nl, (sep_opt, pre, post), mut vb, old_pfx) = (resolve_child_slot(tree, c, &slots, slots.first().copied().unwrap_or(end), end, pos)?, detect_newline_with_ancestors(tree, c), detect_kv_sep_style(tree, c, member_key_token, member_sep_token).unwrap_or((Some(b"="), Vec::new(), Vec::new())), format_prop_value(&value)?, capture_file_prefix(tree, false)); if sep_opt.is_none() && matches!(vb.first(), Some(b'=' | b':')) { vb.insert(0, b'\\'); } let mut ek = Vec::new(); escape_prop_bytes(&key, true, false, &mut ek); let mn = BatchEditor::run(tree, |ed| { if let Some(prev) = ed.tree().children_of(c)[..slot].iter().rev().find_map(|x| x.as_node()) { ensure_node_nl_prop(ed, prev, nl)?; } let mn = build_kv_member_node(ed, (TK::SCALAR, &ek), &pre, sep_opt.map(|s| (s, post.as_slice())), (TK::SCALAR, 0, &vb), nl)?; ed.insert_child(c, slot, ChildId::node(mn)?); Ok(mn) })?; transfer_file_prefix(tree, old_pfx, false, nl)?; Ok(mn) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn move_node_strips_eof_bs_adds_nl_and_preserves_bom() {
        let props = PropertiesCstAdapter::default();
        let mut t = props
            .parse(SourceBuf::from_utf8("\u{FEFF}a=1\nb=foo\\".as_bytes().to_vec()).unwrap())
            .unwrap();
        let (r, b) = (
            root_value_node(&t).unwrap(),
            props.resolve_path(&mut t, &[EditStep::Key("b")]).unwrap(),
        );
        CstEditDriver::move_node(
            &props,
            &mut t,
            ChildId::node(b).unwrap(),
            ChildId::node(r).unwrap(),
            Position::First,
            CommentPolicy::DeleteAttached,
        )
        .unwrap();
        assert_eq!(t.render(), "\u{FEFF}b=foo\na=1\n".as_bytes());
    }
}
