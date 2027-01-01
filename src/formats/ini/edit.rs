//! INI [`CstEditDriver`] and public byte-preserving CST edit operations.

#![forbid(unsafe_code)]

use alloc::{vec, vec::Vec};

use super::parse::{
    decode_ini_value, member_key_token, member_sep_token, member_val_node, section_name_token,
};
use super::write::{fmt_ini_f64_body, fmt_ini_str_body, is_valid_ini_name};
use super::{IniCstAdapter, root_value_node};
use crate::model::TreeTape;
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit, FactSelector, InsertSpec, Position,
    ValueSpec, impl_kv_cst_adapter,
};
use crate::model::cst::editor::{BatchEditor, TapeProvenance};
use crate::model::cst::helpers::{
    apply_hoisted_comment, build_kv_member_node, capture_file_prefix, compute_hoisted_comment,
    delete_with_hoist, detect_kv_comment_style, detect_kv_sep_style, detect_newline_with_ancestors,
    format_kv_primitive, has_nl, kv_find_member_val, kv_replace_scalar_tok, kv_set_fact,
    move_within_container, mutate_kv_comment, probe_kv_raw, reorder_slot_nodes, resolve_child_slot,
    resolve_entry_by_kind, resolve_member_scalar_val, slot_idx_where, splice_reordered_slots,
    synth_tok, transfer_file_prefix, unwrap_kv_comment_entry,
};
use crate::model::cst::layout::{EditError as EE, EditError};
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId, token_flags as TF};
use crate::model::cst::trivia::{CommentPolicy, CommentStyle};
use crate::model::cst::{SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::{FactStyle, TreeFacts};

const SEMI_STYLE: CommentStyle = CommentStyle {
    line_prefix: Some("; "),
    block_delims: None,
    block_forbidden: None,
    pad_block_spaces: false,
};

struct SepStyle {
    sep: &'static [u8],
    pre: Vec<u8>,
    post: Vec<u8>,
    nl: &'static [u8],
}

macro_rules! ini_fns { ($($i:item)*) => { $($i)* }; }
ini_fns! {
    fn item_slots(tree: &CstTree, c: NodeId) -> Vec<usize> { slot_idx_where(tree, c, |k| matches!(k, SK::MEMBER | SK::MAPPING)) }
    fn root_has_named(tree: &CstTree, root: NodeId, kind: SK, name: &[u8]) -> bool { tree.children_of(root).iter().any(|c| c.as_node().filter(|&n| tree.kind_of(n) == Some(kind)).and_then(|n| if kind == SK::MAPPING { section_name_token(tree, n) } else { member_key_token(tree, n) }).is_some_and(|t| tree.token_bytes(t) == name)) }
    fn root_order_valid(tree: &CstTree, nodes: &[NodeId]) -> bool { let mut sec = false; nodes.iter().all(|&n| match tree.kind_of(n) { Some(SK::MAPPING) => { sec = true; true } Some(SK::MEMBER) => !sec, _ => true }) }
    fn same_section_blocks(tree: &CstTree, root: NodeId, sec: NodeId) -> Vec<(usize, NodeId)> { section_name_token(tree, sec).map(|t| tree.token_bytes(t)).map_or_else(Vec::new, |name| tree.children_of(root).iter().enumerate().filter_map(|(i, c)| c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::MAPPING) && section_name_token(tree, n).map(|t| tree.token_bytes(t)) == Some(name)).map(|n| (i, n))).collect()) }
    fn resolve_entry(tree: &CstTree, target: ChildId) -> Result<(NodeId, usize, NodeId), EE> { resolve_entry_by_kind(tree, target, |k| matches!(k, SK::MEMBER | SK::MAPPING), |k| k == SK::SCALAR) }
    fn resolve_slot(tree: &CstTree, c: NodeId, pos: Position) -> Result<usize, EE> { let (slots, end) = (item_slots(tree, c), tree.children_of(c).len()); resolve_child_slot(tree, c, &slots, slots.first().copied().unwrap_or(end), end, pos) }
    fn ensure_node_nl_ini(ed: &mut BatchEditor<'_>, node: NodeId, nl: &[u8]) -> Result<(), EE> { if let Some((o, lt)) = ed.tree().last_token_with_owner(node) { ensure_tok_nl(ed, o, lt, nl)?; } Ok(()) }
    fn ensure_nonfinal_ini(ed: &mut BatchEditor<'_>, nodes: &[NodeId], nl: &[u8]) -> Result<(), EE> { for &n in &nodes[..nodes.len().saturating_sub(1)] { ensure_node_nl_ini(ed, n, nl)?; } Ok(()) }
    fn ensure_prev_nl_ini(ed: &mut BatchEditor<'_>, c: NodeId, slot: usize, nl: &[u8]) -> Result<(), EE> { if let Some((o, lt)) = ed.tree().children_of(c)[..slot].iter().rev().find_map(|x| x.as_token().map(|t| (c, t)).or_else(|| x.as_node().and_then(|n| ed.tree().last_token_with_owner(n)))) { ensure_tok_nl(ed, o, lt, nl)?; } Ok(()) }
}

fn detect_style(tree: &CstTree, c: NodeId) -> SepStyle {
    let scan = |nid: NodeId| {
        detect_kv_sep_style(tree, nid, member_key_token, member_sep_token)
            .and_then(|(s, pre, post)| Some((s?, pre, post)))
    };
    let (sep, pre, post) = scan(c)
        .or_else(|| root_value_node(tree).and_then(scan))
        .unwrap_or((b"=", b" ".to_vec(), b" ".to_vec()));
    SepStyle {
        sep,
        pre,
        post,
        nl: detect_newline_with_ancestors(tree, c),
    }
}

fn format_ini_scalar(value: &ValueSpec, old_flags: u8) -> Result<(TK, u8, Vec<u8>), EE> {
    let mut b = Vec::new();
    match value {
        ValueSpec::Bool(_) | ValueSpec::Int(_) => {
            Ok((format_kv_primitive(value, false, &mut b).unwrap()?, 0, b))
        }
        ValueSpec::Float(f) => Ok((
            TK::NUMBER,
            0,
            fmt_ini_f64_body(*f).ok_or(EE::UnspellableValue)?,
        )),
        ValueSpec::String(s) => {
            let st = if (old_flags & TF::SINGLE_QUOTED) != 0 {
                Some(FactStyle::Single)
            } else if (old_flags & TF::DOUBLE_QUOTED) != 0 {
                Some(FactStyle::Double)
            } else {
                None
            };
            let (fl, out) = fmt_ini_str_body(s, st, false);
            Ok((if fl != 0 { TK::STRING } else { TK::SCALAR }, fl, out))
        }
        ValueSpec::Raw(raw) => {
            if raw.ends_with(['\r', '\n']) {
                return Err(EE::SyntaxError);
            }
            let (tree, _, vt, tk, fl) = probe_kv_raw(
                (b"k = ", raw, b"\nz = 1\n"),
                super::parse_ini_cst,
                root_value_node,
                2,
                member_val_node,
                true,
            )?;
            if (fl & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED)) == 0 && raw.ends_with('\\') {
                return Err(EE::SyntaxError);
            }
            Ok((tk, fl, tree.token_bytes(vt).to_vec()))
        }
        _ => Err(EE::UnspellableValue),
    }
}

fn ensure_tok_nl(ed: &mut BatchEditor<'_>, o: NodeId, lt: TokenId, nl: &[u8]) -> Result<(), EE> {
    if has_nl(ed.tree().trailing_trivia(lt)) {
        return Ok(());
    }
    let mut tr = ed.tree().trailing_trivia(lt).to_vec();
    tr.push(ed.nl(nl)?);
    let tok_opt = ed.tree().token(lt).copied();
    let unq_bs = ed.tree().kind_of(o) == Some(SK::SCALAR)
        && tok_opt.is_some_and(|t| (t.flags & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED)) == 0)
        && ed.tree().token_bytes(lt).ends_with(b"\\");
    if unq_bs {
        let dec = decode_ini_value(ed.tree().token_bytes(lt), tok_opt.map_or(0, |t| t.flags))?;
        let (fl, quoted) = fmt_ini_str_body(
            core::str::from_utf8(&dec).map_err(|_| EE::SyntaxError)?,
            Some(FactStyle::Double),
            false,
        );
        let lead = ed.tree().leading_trivia(lt).to_vec();
        let nt = synth_tok(ed, TK::STRING, fl, &quoted, &lead, &tr)?;
        ed.replace_subtree(o, 0, nt);
    } else {
        ed.set_trail(o, lt, tr);
    }
    Ok(())
}

fn build_member(
    ed: &mut BatchEditor<'_>,
    key: &str,
    val: &ValueSpec,
    st: &SepStyle,
) -> Result<NodeId, EE> {
    if !is_valid_ini_name(key, false) {
        return Err(EE::BadName);
    }
    let (vk, vf, vb) = format_ini_scalar(val, 0)?;
    let post = if vb.is_empty() { &[][..] } else { &st.post };
    build_kv_member_node(
        ed,
        (TK::SCALAR, key.as_bytes()),
        &st.pre,
        Some((st.sep, post)),
        (vk, vf, &vb),
        st.nl,
    )
}

fn mutate_comment(
    tree: &mut CstTree,
    target: ChildId,
    sel: FactSelector,
    body: Option<&str>,
) -> Result<(), EE> {
    let style = detect_kv_comment_style(tree, true, b'#', CommentStyle::HASH_LINE, SEMI_STYLE);
    let inline = if sel == FactSelector::InlineComment {
        let entry = unwrap_kv_comment_entry(tree, target)?;
        Some(if tree.kind_of(entry) == Some(SK::MAPPING) {
            (
                entry,
                tree.children_of(entry)
                    .get(2)
                    .and_then(|c| c.as_token())
                    .ok_or(EE::InvalidTarget)?,
            )
        } else {
            tree.last_token_with_owner(entry).ok_or(EE::InvalidTarget)?
        })
    } else {
        None
    };
    let last_tok = root_value_node(tree).and_then(|n| tree.last_token_with_owner(n));
    mutate_kv_comment(tree, target, sel, body, style, inline, |ed, nl, _| {
        if let Some((o, lt)) = last_tok {
            ensure_tok_nl(ed, o, lt, nl)?;
        }
        Ok(())
    })
}

impl_kv_cst_adapter!(IniCstAdapter, move_node);

impl CstEditDriver for IniCstAdapter {
    ini_fns! {
        fn parse(&self, src: SourceBuf) -> Result<CstTree, EE> { super::parse_ini_cst_with_options(src, self.options()) }
        fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EE> { super::validate_with_options(bytes, self.options()) }
        fn project_tape<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> { super::project_ini_tape_with_options(tree, self.options()) }
        fn project_tape_all_keys<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EE> { let mut opts = self.options(); opts.duplicates = crate::model::format::Duplicates::All; super::project_ini_tape_with_options(tree, opts) }
        fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> { root_value_node(tree) }
        fn delete_fact(&self, tree: &mut CstTree, target: ChildId, selector: FactSelector) -> Result<(), EE> { mutate_comment(tree, target, selector, None) }
        fn set_fact(&self, tree: &mut CstTree, target: ChildId, fact: FactEdit) -> Result<(), EE> { kv_set_fact(tree, target, fact, true, mutate_comment) }
        fn delete(&self, tree: &mut CstTree, target: ChildId, policy: CommentPolicy) -> Result<DeleteOutcome, EE> { let (parent, slot, entry) = resolve_entry(tree, target)?; let old_pfx = capture_file_prefix(tree, false); let targets = if tree.kind_of(entry) == Some(SK::MAPPING) { same_section_blocks(tree, parent, entry) } else { vec![(slot, entry)] }; let out = delete_with_hoist(tree, parent, slot, entry, policy, |ed, _| { for (s, e) in targets.into_iter().rev() { let h = compute_hoisted_comment(ed.tree(), parent, s, e, policy); apply_hoisted_comment(ed, h.as_ref()); ed.remove_child(parent, s); } Ok(()) })?; transfer_file_prefix(tree, old_pfx, false, b"\n")?; Ok(out) }
        fn rename(&self, tree: &mut CstTree, target: ChildId, new_key: &str) -> Result<(), EE> { let (parent, _, e) = resolve_entry(tree, target)?; let sec = tree.kind_of(e) == Some(SK::MAPPING); if !is_valid_ini_name(new_key, sec) || (tree.kind_of(parent) == Some(SK::OBJECT) && root_has_named(tree, parent, if sec { SK::MEMBER } else { SK::MAPPING }, new_key.as_bytes())) { return Err(EE::BadName); } let edits: Vec<(NodeId, TokenId)> = if sec { same_section_blocks(tree, parent, e).into_iter().map(|(_, sn)| Ok((sn, section_name_token(tree, sn).ok_or(EE::InvalidTarget)?))).collect::<Result<_, EE>>()? } else { vec![(e, member_key_token(tree, e).ok_or(EE::InvalidTarget)?)] }; BatchEditor::run(tree, |ed| { for (node, tid) in edits { ed.replace_token_bytes_in(node, tid, new_key.as_bytes().to_vec()); } Ok(()) }) }
        fn reorder(&self, tree: &mut CstTree, container: ChildId, new_order: &[usize]) -> Result<(), EE> { let c = container.as_node().ok_or(EE::InvalidTarget)?; let slots = item_slots(tree, c); let reord = reorder_slot_nodes(tree, c, &slots, new_order)?; if tree.kind_of(c) == Some(SK::OBJECT) && !root_order_valid(tree, &reord) { return Err(EE::LayoutConflict); } let (nl, old_pfx) = (detect_newline_with_ancestors(tree, c), capture_file_prefix(tree, false)); BatchEditor::run(tree, |ed| { ensure_nonfinal_ini(ed, &reord, nl)?; splice_reordered_slots(ed, c, &slots, &reord) })?; transfer_file_prefix(tree, old_pfx, false, nl) }
        fn set(&self, tree: &mut CstTree, target: ChildId, value: ValueSpec) -> Result<(), EE> { let vn = resolve_member_scalar_val(tree, target, member_val_node)?; let tid = tree.first_token(vn).ok_or(EE::InvalidTarget)?; let (mut nk, mut nf, mut nb) = format_ini_scalar(&value, tree.token(tid).ok_or(EE::InvalidTarget)?.flags)?; let (trail, pm) = (tree.trailing_trivia(tid), tree.parent_of(vn)); if (nf & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED)) == 0 && nb.is_empty() && trail.iter().find(|p| !p.kind().is_horizontal_ws()).is_some_and(|p| p.kind().is_comment() && tree.trivia_bytes(*p).starts_with(b"#")) { (nk, nf, nb) = (TK::STRING, TF::DOUBLE_QUOTED, b"\"\"".to_vec()); } let need_sp = (nf & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED)) == 0 && trail.first().is_some_and(|p| p.kind().is_comment()); let pad = !nb.is_empty() && tree.kind_of(pm) == Some(SK::MEMBER) && member_sep_token(tree, pm).is_some_and(|st| tree.trailing_trivia(st).is_empty()); kv_replace_scalar_tok(tree, vn, (tid, nk, nf, &nb), need_sp, |ed| { if pad && let Some(st) = member_sep_token(ed.tree(), pm) { let sp = ed.sp()?; ed.set_trail(pm, st, vec![sp]); } Ok(()) }) }
        fn insert(&self, tree: &mut CstTree, container: ChildId, pos: Position, spec: InsertSpec) -> Result<NodeId, EE> { let (c, InsertSpec::Member { key, value }) = (container.as_node().ok_or(EE::InvalidTarget)?, spec) else { return Err(EE::InvalidTarget); }; let ck = tree.kind_of(c).filter(|&k| matches!(k, SK::OBJECT | SK::MAPPING)).ok_or(EE::InvalidTarget)?; let (mut slot, st, old_pfx) = (resolve_slot(tree, c, pos)?, detect_style(tree, c), capture_file_prefix(tree, false)); if ck == SK::OBJECT { let is_sec = matches!(value, ValueSpec::Object(_)); if root_has_named(tree, c, if is_sec { SK::MEMBER } else { SK::MAPPING }, key.as_bytes()) { return Err(EE::BadName); } else if is_sec { if tree.children_of(c).iter().rposition(|ch| ch.as_node().is_some_and(|n| tree.kind_of(n) == Some(SK::MEMBER))).is_some_and(|lg| slot <= lg) { return Err(EE::LayoutConflict); } } else if let Some(fs) = tree.children_of(c).iter().position(|ch| ch.as_node().is_some_and(|n| tree.kind_of(n) == Some(SK::MAPPING))) && slot > fs { if matches!(pos, Position::Last) { slot = fs; } else { return Err(EE::LayoutConflict); } } } let node = BatchEditor::run(tree, |ed| { ensure_prev_nl_ini(ed, c, slot, st.nl)?; let node = match (ck, value) { (SK::OBJECT, ValueSpec::Object(es)) => { if !is_valid_ini_name(&key, true) { return Err(EE::BadName); } let lead = if slot > 0 { vec![ed.nl(st.nl)?] } else { Vec::new() }; let nl = ed.nl(st.nl)?; let mut kids = vec![synth_tok(ed, TK::PUNCT, 0, b"[", &lead, &[])?, synth_tok(ed, TK::SCALAR, 0, key.as_bytes(), &[], &[])?, synth_tok(ed, TK::PUNCT, 0, b"]", &[], &[nl])?]; for (k, v) in &es { kids.push(ChildId::node(build_member(ed, k, v, &st)?)?); } ed.alloc_synth_node(SK::MAPPING, 0, 0, &kids)? } (_, val) => build_member(ed, &key, &val, &st)? }; ed.insert_child(c, slot, ChildId::node(node)?); Ok(node) })?; transfer_file_prefix(tree, old_pfx, false, st.nl)?; Ok(node) }
        fn move_node(&self, tree: &mut CstTree, src: ChildId, dst: ChildId, pos: Position, policy: CommentPolicy) -> Result<DeleteOutcome, EE> { let ((sp, sslot, entry), dn) = (resolve_entry(tree, src)?, dst.as_node().ok_or(EE::InvalidTarget)?); if !matches!(tree.kind_of(dn), Some(SK::OBJECT | SK::MAPPING)) || (tree.kind_of(entry) == Some(SK::MAPPING) && tree.kind_of(dn) != Some(SK::OBJECT)) { return Err(EE::InvalidTarget); } let (mut dslot, nl, old_pfx) = (resolve_slot(tree, dn, pos)?, detect_newline_with_ancestors(tree, dn), capture_file_prefix(tree, false)); if tree.kind_of(dn) == Some(SK::OBJECT) { if sp == dn { let mut kids: Vec<NodeId> = tree.children_of(sp).iter().filter_map(|c| c.as_node()).collect(); let s_pos = kids.iter().position(|&n| n == entry).ok_or(EE::InvalidTarget)?; let ins = dslot - usize::from(sslot < dslot); let it = kids.remove(s_pos); kids.insert(ins.min(kids.len()), it); if !root_order_valid(tree, &kids) { return Err(EE::LayoutConflict); } } else { let kb = member_key_token(tree, entry).map(|t| tree.token_bytes(t)).ok_or(EE::InvalidTarget)?; if root_has_named(tree, dn, SK::MAPPING, kb) { return Err(EE::BadName); } else if let Some(fs) = tree.children_of(dn).iter().position(|ch| ch.as_node().is_some_and(|n| tree.kind_of(n) == Some(SK::MAPPING))) && dslot > fs { if matches!(pos, Position::Last) { dslot = fs; } else { return Err(EE::LayoutConflict); } } } } let out = delete_with_hoist(tree, sp, sslot, entry, policy, |ed, hoisted| { if sp == dn { let kids = move_within_container(ed, sp, sslot, dslot, hoisted); let len = kids.len(); let items: Vec<NodeId> = kids.iter().filter_map(|c| c.as_node().filter(|&n| matches!(ed.tree().kind_of(n), Some(SK::MEMBER | SK::MAPPING)))).collect(); ensure_nonfinal_ini(ed, &items, nl)?; ed.splice_children(sp, 0..len, kids); } else { apply_hoisted_comment(ed, hoisted); ensure_prev_nl_ini(ed, dn, dslot, nl)?; ensure_node_nl_ini(ed, entry, nl)?; ed.remove_child(sp, sslot); ed.insert_child(dn, dslot, ChildId::node(entry)?); } Ok(()) })?; transfer_file_prefix(tree, old_pfx, false, nl)?; Ok(out) }
        fn resolve_step(&self, tree: &mut CstTree, cur: NodeId, step: EditStep<'_>) -> Result<NodeId, EE> { let EditStep::Key(k) = step else { return Err(EE::NotFound); }; let kb = k.as_bytes(); match tree.kind_of(cur) { Some(SK::OBJECT) => kv_find_member_val(tree, cur, kb, member_key_token, member_val_node).or_else(|| tree.children_of(cur).iter().rev().find_map(|c| c.as_node().filter(|&n| tree.kind_of(n) == Some(SK::MAPPING) && section_name_token(tree, n).is_some_and(|t| tree.token_bytes(t) == kb)))).ok_or(EE::NotFound), Some(SK::MAPPING) => { let sec = section_name_token(tree, cur).map(|t| tree.token_bytes(t).to_vec()).ok_or(EE::InvalidTarget)?; tree.children_of(tree.parent_of(cur)).iter().rev().find_map(|sc| { let sn = sc.as_node().filter(|&n| tree.kind_of(n) == Some(SK::MAPPING) && section_name_token(tree, n).is_some_and(|t| tree.token_bytes(t) == sec.as_slice()))?; kv_find_member_val(tree, sn, kb, member_key_token, member_val_node) }).ok_or(EE::NotFound) }, _ => Err(EE::NotFound) } }
    }
}
