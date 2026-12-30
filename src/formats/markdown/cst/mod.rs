//! Span-indexed lossless CommonMark / GFM Concrete Syntax Tree (CST) and [`CstEditDriver`]
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).
//!
//! Partitions the original Markdown source bytes into exact, non-overlapping spans (frontmatter,
//! headings/sections, GFM pipe tables/cells, lists/task checkboxes, paragraphs, inline links,
//! code blocks, and verbatim raw gaps) so untouched prose is preserved byte-for-byte across
//! edits and zero-edit round-trips are byte-identical.

#![forbid(unsafe_code)]

mod edit;
mod parse;
mod path;

use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::NeverCancel;
use crate::model::TreeTape;
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit, FactSelector, InsertSpec, PatchPlan,
    PatchReq, PatchStep, Position, ValueSpec, parse_canonical_index, patch_caps,
};
use crate::model::cst::editor::{BatchEditor, TapeProvenance};
use crate::model::cst::layout::EditError;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId};
use crate::model::cst::trivia::CommentPolicy;
use crate::model::cst::{CstLimitError, SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::TreeFacts;

use super::{DEFAULT_MARKDOWN_MAX_DEPTH, MarkdownError, MarkdownOptions};

pub(crate) use edit::{
    apply_md_delete, apply_md_delete_fact, apply_md_insert, apply_md_set, apply_md_set_fact,
    set_frontmatter_lang,
};
#[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
pub(crate) use edit::{
    surgical_fm_delete, surgical_fm_has_key, surgical_fm_insert, surgical_fm_set,
};
pub(crate) use parse::{
    build_markdown_tape_provenance, parse_markdown_cst, project_markdown_tape,
    project_markdown_tape_owned,
};
pub(crate) use path::{md_target_node, resolve_md_path};

// ---------------------------------------------------------------------------
// Private Markdown SyntaxKind tags (`300..=321`)
// ---------------------------------------------------------------------------

pub(super) const SK_MD_DOC: SK = SK::XML_DOCUMENT;
pub(crate) const SK_FRONTMATTER: SK = SK(300);
pub(super) const SK_FM_BODY: SK = SK(301);
pub(crate) const SK_SECTION: SK = SK(302);
pub(super) const SK_HEADING: SK = SK(303);
pub(super) const SK_HEADING_TEXT: SK = SK(304);
pub(super) const SK_SECTION_BODY: SK = SK(305);
pub(super) const SK_TABLE: SK = SK(306);
pub(super) const SK_TABLE_HEAD: SK = SK(307);
pub(super) const SK_TABLE_BODY: SK = SK(308);
pub(super) const SK_TABLE_ROW: SK = SK(309);
pub(super) const SK_TABLE_CELL: SK = SK(310);
pub(super) const SK_LIST: SK = SK(311);
pub(super) const SK_LIST_ITEM: SK = SK(312);
pub(super) const SK_TASK_CHECK: SK = SK(313);
pub(super) const SK_PARAGRAPH: SK = SK(314);
pub(super) const SK_LINK: SK = SK(315);
pub(super) const SK_LINK_TEXT: SK = SK(316);
pub(super) const SK_LINK_HREF: SK = SK(317);
pub(super) const SK_LINK_TITLE: SK = SK(318);
pub(super) const SK_CODE_BLOCK: SK = SK(319);
pub(super) const SK_CODE_LANG: SK = SK(320);
pub(super) const SK_CODE_BODY: SK = SK(321);

pub(super) const FM_YAML: u32 = 0;
pub(super) const FM_TOML: u32 = 1;
pub(super) const FM_JSON: u32 = 2;

pub(super) const LIST_UL: u32 = 0;
pub(super) const LIST_OL: u32 = 1;

pub(super) const ITEM_PLAIN: u32 = 0;
pub(super) const ITEM_TASK_UNCHECKED: u32 = 1;
pub(super) const ITEM_TASK_CHECKED: u32 = 2;

/// Live frontmatter token metadata exposed to Layer-9 `ops::edit` for YAML/TOML/JSON CST delegation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FrontmatterInfo {
    pub(crate) fm_node: NodeId,
    pub(crate) body_node: NodeId,
    pub(crate) body_tok: TokenId,
    pub(crate) lang: &'static str,
    pub(crate) eol: &'static [u8],
}

/// Resolved target for full-path Markdown navigation (`resolve_md_path`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum MdTarget {
    Node(NodeId),
    /// Virtual document/section-scoped collection (`sections`, `tables`, `tasks`, `links`).
    Sections(NodeId),
    Tables(NodeId),
    Tasks(NodeId),
    Links(NodeId),
    /// Frontmatter `@lang` attribute.
    FmLang(NodeId),
    /// Virtual link attribute (`href` / `title` / `#text`) on `SK_LINK`.
    LinkAttr {
        link: NodeId,
        attr: &'static str,
    },
    /// Virtual task attribute (`data-task` / `checked`) on `SK_LIST_ITEM` / `SK_TASK_CHECK`.
    TaskAttr {
        check: NodeId,
        attr: &'static str,
    },
    /// Explicit list item text target (`.tasks[i].text` / `.ul.li[i].#text`).
    ListItemText(NodeId),
}

/// Markdown lossless CST driver registered in `formats::dispatch::cst_driver`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct MarkdownCstAdapter;

const MARKDOWN_DRIVER: MarkdownCstAdapter = MarkdownCstAdapter;

#[inline]
pub(crate) fn markdown_driver() -> &'static dyn CstEditDriver {
    &MARKDOWN_DRIVER
}

pub(super) fn map_md_err(err: MarkdownError) -> EditError {
    match err {
        MarkdownError::InvalidUtf8 => EditError::Limit(CstLimitError::InvalidUtf8),
        MarkdownError::DepthLimitExceeded => EditError::Limit(CstLimitError::DepthExceeded),
        MarkdownError::ByteLimitExceeded => EditError::Limit(CstLimitError::SourceTooLarge),
        MarkdownError::NodeLimitExceeded | MarkdownError::OutOfMemory => {
            EditError::Limit(CstLimitError::NodeLimitExceeded)
        }
        MarkdownError::ScalarTooLong => EditError::Limit(CstLimitError::TokenTooLarge),
        MarkdownError::Cancelled | MarkdownError::Io(_) | MarkdownError::SinkAborted => {
            EditError::SyntaxError
        }
    }
}

#[inline]
pub(super) fn fm_lang_to_meta(lang: &str) -> u32 {
    match lang {
        "toml" => FM_TOML,
        "json" => FM_JSON,
        _ => FM_YAML,
    }
}

#[inline]
pub(super) fn fm_meta_to_lang(meta: u32) -> &'static str {
    match meta {
        FM_TOML => "toml",
        FM_JSON => "json",
        _ => "yaml",
    }
}

#[inline]
pub(super) fn fm_delims(lang: &str) -> (&'static [u8], &'static [u8]) {
    match lang {
        "toml" => (b"+++", b"+++"),
        "json" => (b"---json", b"---"),
        _ => (b"---", b"---"),
    }
}

#[inline]
pub(crate) fn detect_eol(bytes: &[u8]) -> &'static [u8] {
    if bytes.windows(2).any(|w| w == b"\r\n") {
        b"\r\n"
    } else {
        b"\n"
    }
}

#[inline]
pub(super) fn is_kind(tree: &CstTree, nid: NodeId, k: SK) -> bool {
    tree.kind_of(nid) == Some(k)
}

#[inline]
pub(super) fn first_direct_child_of_kind(
    tree: &CstTree,
    parent: NodeId,
    kind: SK,
) -> Option<NodeId> {
    tree.children_of(parent)
        .iter()
        .find_map(|c| c.as_node().filter(|&n| is_kind(tree, n, kind)))
}

#[inline]
pub(super) fn doc_node(tree: &CstTree) -> Option<NodeId> {
    first_direct_child_of_kind(tree, tree.root(), SK_MD_DOC)
}

pub(super) fn collect_node_bytes(tree: &CstTree, nid: NodeId, out: &mut Vec<u8>) {
    let mut stack = vec![ChildId::node(nid).unwrap_or_else(|_| unreachable!())];
    while let Some(c) = stack.pop() {
        if let Some(tid) = c.as_token() {
            out.extend_from_slice(tree.token_bytes(tid));
        } else if let Some(cn) = c.as_node() {
            for &ch in tree.children_of(cn).iter().rev() {
                stack.push(ch);
            }
        }
    }
}

pub(super) fn node_text_string(tree: &CstTree, nid: NodeId) -> String {
    let mut buf = Vec::new();
    collect_node_bytes(tree, nid, &mut buf);
    String::from_utf8_lossy(&buf).into_owned()
}

pub(super) fn parent_and_slot(tree: &CstTree, nid: NodeId) -> Option<(NodeId, usize)> {
    let parent = tree.parent_of(nid);
    if parent.is_none() {
        return None;
    }
    let target = ChildId::node(nid).ok()?;
    let slot = tree.children_of(parent).iter().position(|&c| c == target)?;
    Some((parent, slot))
}

/// Locates the live frontmatter node and body token in `tree`, if present.
pub(crate) fn frontmatter_info(tree: &CstTree) -> Option<FrontmatterInfo> {
    let doc = doc_node(tree)?;
    let fm_node = first_direct_child_of_kind(tree, doc, SK_FRONTMATTER)?;
    let meta = tree.node(fm_node)?.meta;
    let body_node = first_direct_child_of_kind(tree, fm_node, SK_FM_BODY)?;
    let body_tok = tree.first_token(body_node)?;
    let eol = tree
        .first_token(fm_node)
        .map_or(b"\n".as_slice(), |t| detect_eol(tree.token_bytes(t)));
    Some(FrontmatterInfo {
        fm_node,
        body_node,
        body_tok,
        lang: fm_meta_to_lang(meta),
        eol,
    })
}

/// Returns the live frontmatter body bytes from `tree`.
pub(crate) fn frontmatter_body_bytes(tree: &CstTree, info: FrontmatterInfo) -> Vec<u8> {
    tree.token_bytes(info.body_tok).to_vec()
}

/// Checks that `body` does not contain a line that would prematurely terminate the frontmatter block.
pub(crate) fn validate_frontmatter_body(lang: &str, body: &[u8]) -> Result<(), EditError> {
    let Ok(s) = core::str::from_utf8(body) else {
        return Err(EditError::Limit(CstLimitError::InvalidUtf8));
    };
    let (close_a, close_b) = match lang {
        "toml" => ("+++", "+++"),
        "json" => (";;;", "---"),
        _ => ("---", "..."),
    };
    for line in s.split('\n') {
        let trimmed = line
            .strip_suffix('\r')
            .unwrap_or(line)
            .trim_end_matches([' ', '\t']);
        if trimmed == close_a || trimmed == close_b {
            return Err(EditError::UnspellableValue);
        }
    }
    Ok(())
}

/// Replaces the live frontmatter body token bytes in `tree` cleanly.
pub(crate) fn set_frontmatter_body(
    tree: &mut CstTree,
    info: FrontmatterInfo,
    mut new_body: Vec<u8>,
) -> Result<(), EditError> {
    if !new_body.is_empty() && !new_body.ends_with(b"\n") && !new_body.ends_with(b"\r") {
        new_body.extend_from_slice(info.eol);
    }
    validate_frontmatter_body(info.lang, &new_body)?;
    if tree.token_bytes(info.body_tok) == new_body.as_slice() {
        return Ok(());
    }
    BatchEditor::run(tree, |ed| {
        ed.replace_token_bytes_in(info.body_node, info.body_tok, new_body);
        Ok(())
    })
}

/// Inserts a new frontmatter block at the start of `doc` (preserving any leading BOM and document EOL).
pub(crate) fn insert_new_frontmatter(
    tree: &mut CstTree,
    lang: &str,
    mut body: Vec<u8>,
) -> Result<NodeId, EditError> {
    let doc = doc_node(tree).ok_or(EditError::InvalidTarget)?;
    if frontmatter_info(tree).is_some() {
        return Err(EditError::InvalidTarget);
    }
    let eol = detect_eol(tree.source().as_bytes());
    if !body.is_empty() && !body.ends_with(b"\n") && !body.ends_with(b"\r") {
        body.extend_from_slice(eol);
    }
    validate_frontmatter_body(lang, &body)?;
    let (open_delim, close_delim) = fm_delims(lang);
    let mut open_bytes = Vec::with_capacity(open_delim.len() + eol.len());
    open_bytes.extend_from_slice(open_delim);
    open_bytes.extend_from_slice(eol);
    let mut close_bytes = Vec::with_capacity(close_delim.len() + eol.len() * 2);
    close_bytes.extend_from_slice(close_delim);
    close_bytes.extend_from_slice(eol);
    if !tree.children_of(doc).is_empty() {
        close_bytes.extend_from_slice(eol);
    }
    let insert_idx = tree
        .children_of(doc)
        .first()
        .and_then(|c| c.as_token())
        .filter(|&t| tree.token_bytes(t) == b"\xEF\xBB\xBF")
        .map_or(0, |_| 1);
    BatchEditor::run(tree, |ed| {
        let open_tok =
            ChildId::token(ed.alloc_synth_token(TK::PUNCT, 0, &open_bytes, &[], &[])?)?;
        let body_tok = ChildId::token(ed.alloc_synth_token(TK::TEXT, 0, &body, &[], &[])?)?;
        let body_nid = ed.alloc_synth_node(SK_FM_BODY, 0, 0, &[body_tok])?;
        let close_tok =
            ChildId::token(ed.alloc_synth_token(TK::PUNCT, 0, &close_bytes, &[], &[])?)?;
        let fm_nid = ed.alloc_synth_node(
            SK_FRONTMATTER,
            0,
            fm_lang_to_meta(lang),
            &[open_tok, ChildId::node(body_nid)?, close_tok],
        )?;
        ed.insert_child(doc, insert_idx, ChildId::node(fm_nid)?);
        Ok(fm_nid)
    })
}

// ---------------------------------------------------------------------------
// CstEditDriver Implementation
// ---------------------------------------------------------------------------

impl CstEditDriver for MarkdownCstAdapter {
    fn parse(&self, src: SourceBuf) -> Result<CstTree, EditError> {
        parse_markdown_cst(src)
    }

    fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EditError> {
        super::validate_markdown(bytes, &MarkdownOptions::default(), &NeverCancel)
            .map_err(map_md_err)
    }

    fn project_tape<'t>(
        &self,
        tree: &'t CstTree,
    ) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
        project_markdown_tape(tree)
    }

    fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> {
        doc_node(tree).or_else(|| Some(tree.root()))
    }

    fn resolve_step(
        &self,
        tree: &mut CstTree,
        cur: NodeId,
        step: EditStep<'_>,
    ) -> Result<NodeId, EditError> {
        let target = path::resolve_single_node_step(tree, cur, step)?;
        md_target_node(tree, target)
    }

    fn set(&self, tree: &mut CstTree, target: ChildId, value: ValueSpec) -> Result<(), EditError> {
        let nid = target.as_node().ok_or(EditError::InvalidTarget)?;
        edit::set_node_value(tree, nid, value)
    }

    fn replace_raw(&self, tree: &mut CstTree, target: ChildId, raw: &str) -> Result<(), EditError> {
        let nid = target.as_node().ok_or(EditError::InvalidTarget)?;
        edit::replace_node_raw(tree, nid, raw)
    }

    fn insert(
        &self,
        tree: &mut CstTree,
        container: ChildId,
        pos: Position,
        spec: InsertSpec,
    ) -> Result<NodeId, EditError> {
        let nid = container.as_node().ok_or(EditError::InvalidTarget)?;
        apply_md_insert(tree, MdTarget::Node(nid), pos, spec)
    }

    fn delete(
        &self,
        tree: &mut CstTree,
        target: ChildId,
        _policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EditError> {
        let nid = target.as_node().ok_or(EditError::InvalidTarget)?;
        edit::delete_node(tree, nid)?;
        Ok(DeleteOutcome::default())
    }

    fn rename(&self, tree: &mut CstTree, target: ChildId, new_key: &str) -> Result<(), EditError> {
        let nid = target.as_node().ok_or(EditError::InvalidTarget)?;
        if is_kind(tree, nid, SK_SECTION) {
            let ht = path::section_heading_text_node(tree, nid).ok_or(EditError::InvalidTarget)?;
            return edit::set_node_value(tree, ht, ValueSpec::String(String::from(new_key)));
        }
        Err(EditError::InvalidTarget)
    }

    fn reorder(
        &self,
        _tree: &mut CstTree,
        _container: ChildId,
        _new_order: &[usize],
    ) -> Result<(), EditError> {
        Err(EditError::LayoutConflict)
    }

    fn set_fact(
        &self,
        tree: &mut CstTree,
        target: ChildId,
        fact: FactEdit,
    ) -> Result<(), EditError> {
        let nid = target.as_node().ok_or(EditError::InvalidTarget)?;
        apply_md_set_fact(tree, MdTarget::Node(nid), fact)
    }

    fn delete_fact(
        &self,
        tree: &mut CstTree,
        target: ChildId,
        selector: FactSelector,
    ) -> Result<(), EditError> {
        let nid = target.as_node().ok_or(EditError::InvalidTarget)?;
        apply_md_delete_fact(tree, MdTarget::Node(nid), selector)
    }

    fn flow_to_block(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _indent: usize,
        _tab: bool,
    ) -> Result<(), EditError> {
        Err(EditError::LayoutConflict)
    }

    fn block_to_flow(&self, _tree: &mut CstTree, _target: ChildId) -> Result<(), EditError> {
        Err(EditError::LayoutConflict)
    }

    fn patch_caps(&self) -> u8 {
        patch_caps::SPECIAL_SEG | patch_caps::MULTI_STEP
    }

    fn is_virtual_leaf_seg(&self, seg: &str) -> bool {
        seg.starts_with('@') || seg == "#text"
    }

    fn is_mutable_map_container(&self, tree: &CstTree, nid: NodeId) -> bool {
        matches!(
            tree.kind_of(nid),
            Some(
                SK::ROOT
                    | SK_MD_DOC
                    | SK_FRONTMATTER
                    | SK_SECTION
                    | SK_LINK
                    | SK_LIST_ITEM
                    | SK_TASK_CHECK
                    | SK_CODE_BLOCK
            )
        )
    }

    fn is_array_container(
        &self,
        tree: &CstTree,
        nid: NodeId,
        last: Option<EditStep<'_>>,
        add_key: Option<&str>,
    ) -> bool {
        let kind = tree.kind_of(nid);
        if matches!(
            last,
            Some(EditStep::Key("sections" | "tables" | "tasks" | "links"))
        ) && matches!(kind, Some(SK_MD_DOC | SK_SECTION))
        {
            return true;
        }
        if matches!(kind, Some(SK_TABLE_HEAD | SK_TABLE_BODY))
            && matches!(last, Some(EditStep::Key("rows" | "headers")))
        {
            return true;
        }
        if add_key.is_none()
            && matches!(
                kind,
                Some(
                    SK_SECTION
                        | SK_TABLE
                        | SK_TABLE_ROW
                        | SK_TABLE_CELL
                        | SK_LIST
                        | SK_LIST_ITEM
                        | SK_PARAGRAPH
                        | SK_LINK
                        | SK_CODE_BLOCK
                )
            )
        {
            return matches!(
                last,
                Some(EditStep::Key(
                    "section"
                        | "table"
                        | "tr"
                        | "td"
                        | "th"
                        | "cell"
                        | "li"
                        | "p"
                        | "a"
                        | "ul"
                        | "ol"
                        | "pre"
                ))
            );
        }
        false
    }

    fn patch_step_override<'s>(
        &self,
        tree: &CstTree,
        cur: NodeId,
        seg: &'s str,
    ) -> Option<PatchStep<'s>> {
        if is_kind(tree, cur, SK_FRONTMATTER)
            && let Some(idx) = parse_canonical_index(seg)
        {
            return Some(PatchStep::IndexOrKey(idx));
        }
        None
    }

    fn plan_patch(
        &self,
        tree: &CstTree,
        nid: NodeId,
        req: PatchReq<'_>,
    ) -> Result<PatchPlan, EditError> {
        let PatchReq::Leaf { seg, value } = req else {
            return Ok(PatchPlan::Default);
        };
        if let Some(attr) = seg.strip_prefix('@') {
            return match value {
                Some((v, _)) => {
                    let s = match (attr, v) {
                        ("checked", ValueSpec::Bool(true)) => String::new(),
                        ("checked", ValueSpec::Bool(false)) => {
                            return Ok(PatchPlan::DeleteFact(FactSelector::XmlAttr(String::from(
                                "checked",
                            ))));
                        }
                        ("data-task", ValueSpec::Bool(b)) => {
                            String::from(if *b { "checked" } else { "unchecked" })
                        }
                        _ => edit::value_spec_to_string(v)?,
                    };
                    Ok(PatchPlan::SetFact(FactEdit::XmlAttr {
                        name: String::from(attr),
                        value: s,
                    }))
                }
                None => Ok(PatchPlan::DeleteFact(FactSelector::XmlAttr(String::from(
                    attr,
                )))),
            };
        }
        if seg == "#text" && is_kind(tree, nid, SK_FRONTMATTER) {
            return Ok(PatchPlan::Default);
        }
        Ok(PatchPlan::Default)
    }
}

/// Ensures `DEFAULT_MARKDOWN_MAX_DEPTH` is referenced cleanly.
const _: usize = DEFAULT_MARKDOWN_MAX_DEPTH;

#[cfg(test)]
mod tests {
    use alloc::format;

    use super::*;
    use crate::model::cst::editor::apply_edits;

    fn parse_tree(md: &str) -> CstTree {
        let src = SourceBuf::from_utf8(md.as_bytes().to_vec()).expect("utf8");
        parse_markdown_cst(src).expect("parse_markdown_cst")
    }

    #[test]
    fn zero_edit_roundtrip_byte_identity() {
        let samples = [
            "",
            "Just a paragraph with *italic* and **bold**.\n",
            "---\ntitle: Hello\ndraft: false\n---\n\n# Intro\n\nBody.\n",
            "+++\ntitle = \"Toml\"\n+++\n\n# One\n\n- [ ] Task A\n- [x] Task B\n\n| A | B |\n| :--- | ---: |\n| 1 | 2 |\n",
            "\u{FEFF}---\r\nk: v\r\n---\r\n\r\nSetext Heading\r\n==============\r\n\r\nSee [site](https://example.com \"Title\") & <https://auto.example>.\r\n",
            "# One\n\n```rust\nfn main() {}\n```\n\n## Sub\n\nUntouched prose!\n",
        ];
        for md in samples {
            let tree = parse_tree(md);
            assert!(tree.is_clean(), "fresh CST must be clean");
            assert!(tree.render_edits().is_empty());
            assert_eq!(
                tree.render(),
                md.as_bytes(),
                "roundtrip mismatch for:\n{md}"
            );
            let (tape, _, prov) = markdown_driver().project_tape(&tree).expect("project");
            assert_eq!(tape.nodes().len(), prov.len());
        }
    }

    #[test]
    fn surgical_gfm_table_cell_edit_preserves_prose_byte_for_byte() {
        let md = concat!(
            "# Report\n\n",
            "Intro prose with *odd*   spacing.\n\n",
            "| Name | Status | Notes |\n",
            "| :--- | :---: | ---: |\n",
            "| Alpha | Pending | keep me |\n",
            "| Beta | Done | untouched |\n\n",
            "Trailing prose untouched!\n",
        );
        let mut tree = parse_tree(md);
        let target = resolve_md_path(
            &tree,
            &[
                EditStep::Key("tables"),
                EditStep::Index(0),
                EditStep::Key("rows"),
                EditStep::Index(0),
                EditStep::Key("Status"),
            ],
        )
        .expect("resolve table cell");
        apply_md_set(
            &mut tree,
            target,
            ValueSpec::String(String::from("Shipped|v2")),
        )
        .unwrap();
        let edits = tree.render_edits();
        assert_eq!(edits.len(), 1, "expected 1 minimal splice: {edits:?}");
        let out = apply_edits(md.as_bytes(), &edits);
        let out_s = core::str::from_utf8(&out).unwrap();
        let expected = md.replace(
            "| Alpha | Pending | keep me |",
            "| Alpha | Shipped\\|v2 | keep me |",
        );
        assert_eq!(out_s, expected);
    }

    #[test]
    fn surgical_task_checkbox_toggle_single_byte_edit() {
        let md = concat!(
            "# Checklist\n\n",
            "  * [ ] First item with [link](https://a.example)\n",
            "  * [x] Second item\n",
            "  1. [ ] Numbered task\n\n",
            "Keep this paragraph verbatim.\n",
        );
        let mut tree = parse_tree(md);
        let t0 = resolve_md_path(&tree, &[EditStep::Key("tasks"), EditStep::Index(0)]).unwrap();
        let t1 = resolve_md_path(&tree, &[EditStep::Key("tasks"), EditStep::Index(1)]).unwrap();
        let t2 = resolve_md_path(&tree, &[EditStep::Key("tasks"), EditStep::Index(2)]).unwrap();
        apply_md_set(&mut tree, t0, ValueSpec::Bool(true)).unwrap();
        apply_md_set(&mut tree, t1, ValueSpec::Bool(false)).unwrap();
        apply_md_set(&mut tree, t2, ValueSpec::String(String::from("checked"))).unwrap();
        let edits = tree.render_edits();
        assert_eq!(
            edits.len(),
            3,
            "each checkbox should be a 1-byte edit: {edits:?}"
        );
        for e in &edits {
            assert_eq!(e.end - e.start, 1);
            assert_eq!(e.replacement.len(), 1);
        }
        let out = String::from_utf8(tree.render()).unwrap();
        assert_eq!(
            out,
            concat!(
                "# Checklist\n\n",
                "  * [x] First item with [link](https://a.example)\n",
                "  * [ ] Second item\n",
                "  1. [x] Numbered task\n\n",
                "Keep this paragraph verbatim.\n",
            )
        );
    }

    #[test]
    fn surgical_link_href_text_and_title_edits() {
        let md = "Prefix prose. Visit [Old Docs](https://old.example \"v1\") and [FAQ](https://faq.example). Suffix.\n";
        let mut tree = parse_tree(md);
        let href = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(0),
                EditStep::Key("href"),
            ],
        )
        .unwrap();
        apply_md_set(
            &mut tree,
            href,
            ValueSpec::String(String::from("https://new.example/v2")),
        )
        .unwrap();
        let text = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(0),
                EditStep::Key("text"),
            ],
        )
        .unwrap();
        apply_md_set(&mut tree, text, ValueSpec::String(String::from("New Docs"))).unwrap();
        let title = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(0),
                EditStep::Key("title"),
            ],
        )
        .unwrap();
        apply_md_set(&mut tree, title, ValueSpec::String(String::from("v2"))).unwrap();

        let out = String::from_utf8(tree.render()).unwrap();
        assert_eq!(
            out,
            "Prefix prose. Visit [New Docs](https://new.example/v2 \"v2\") and [FAQ](https://faq.example). Suffix.\n"
        );
    }

    #[test]
    fn section_heading_body_insert_and_delete_by_slug() {
        let md = concat!(
            "# Overview\n\n",
            "Untouched overview prose.\n\n",
            "## Install\n\n",
            "Old install instructions.\n\n",
            "## Legacy\n\n",
            "Remove this section.\n\n",
            "## FAQ\n\n",
            "Untouched FAQ prose.\n",
        );
        let mut tree = parse_tree(md);
        let body = resolve_md_path(
            &tree,
            &[
                EditStep::Key("sections"),
                EditStep::Key("install"),
                EditStep::Key("body"),
            ],
        )
        .unwrap();
        apply_md_set(
            &mut tree,
            body,
            ValueSpec::String(String::from("Run `cargo install stury`.")),
        )
        .unwrap();

        let faq_h = resolve_md_path(
            &tree,
            &[
                EditStep::Key("sections"),
                EditStep::Key("faq"),
                EditStep::Key("heading"),
            ],
        )
        .unwrap();
        apply_md_set(
            &mut tree,
            faq_h,
            ValueSpec::String(String::from("Questions")),
        )
        .unwrap();

        let legacy =
            resolve_md_path(&tree, &[EditStep::Key("sections"), EditStep::Key("legacy")]).unwrap();
        apply_md_delete(&mut tree, legacy).unwrap();

        let overview = resolve_md_path(
            &tree,
            &[EditStep::Key("sections"), EditStep::Key("overview")],
        )
        .unwrap();
        apply_md_insert(
            &mut tree,
            overview,
            Position::Last,
            InsertSpec::Member {
                key: String::from("Changelog"),
                value: ValueSpec::String(String::from("Added lossless Markdown CST.")),
            },
        )
        .unwrap();

        let out = String::from_utf8(tree.render()).unwrap();
        assert_eq!(
            out,
            concat!(
                "# Overview\n\n",
                "Untouched overview prose.\n\n",
                "## Install\n\n",
                "Run `cargo install stury`.\n\n",
                "## Questions\n\n",
                "Untouched FAQ prose.\n\n",
                "## Changelog\n\n",
                "Added lossless Markdown CST.\n",
            )
        );
    }

    #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
    #[test]
    fn surgical_yaml_and_toml_frontmatter_fallback() {
        let yaml_md = "---\ntitle: Old\ndraft: true\n---\n\n# Keep\n\nProse untouched.\n";
        let mut ytree = parse_tree(yaml_md);
        let yinfo = frontmatter_info(&ytree).unwrap();
        surgical_fm_set(
            &mut ytree,
            yinfo,
            "title",
            &ValueSpec::String(String::from("New")),
        )
        .unwrap();
        surgical_fm_insert(
            &mut ytree,
            yinfo,
            "author",
            &ValueSpec::String(String::from("Ada")),
        )
        .unwrap();
        surgical_fm_delete(&mut ytree, yinfo, "draft").unwrap();
        assert_eq!(
            String::from_utf8(ytree.render()).unwrap(),
            "---\ntitle: New\nauthor: Ada\n---\n\n# Keep\n\nProse untouched.\n"
        );

        let toml_md = "+++\ntitle = \"Old\"\ndraft = true\n+++\n\n# Keep\n\nProse untouched.\n";
        let mut ttree = parse_tree(toml_md);
        let tinfo = frontmatter_info(&ttree).unwrap();
        surgical_fm_set(
            &mut ttree,
            tinfo,
            "title",
            &ValueSpec::String(String::from("New")),
        )
        .unwrap();
        surgical_fm_delete(&mut ttree, tinfo, "draft").unwrap();
        assert_eq!(
            String::from_utf8(ttree.render()).unwrap(),
            "+++\ntitle = \"New\"\n+++\n\n# Keep\n\nProse untouched.\n"
        );
    }

    #[test]
    fn duplicate_slugs_setext_autolinks_url_spaces_and_code_blocks() {
        let md = concat!(
            "Title\r\n=====\r\n\r\n",
            "## Notes\r\n\r\nFirst note with [a](https://old.example) and <https://auto.old>.\r\n\r\n",
            "## Notes\r\n\r\nSecond note.\r\n\r\n",
            "```python\r\nprint(1)\r\n```\r\n",
        );
        let mut tree = parse_tree(md);

        let h = resolve_md_path(
            &tree,
            &[
                EditStep::Key("sections"),
                EditStep::Index(0),
                EditStep::Key("heading"),
            ],
        )
        .unwrap();
        apply_md_set(&mut tree, h, ValueSpec::String(String::from("Renamed"))).unwrap();

        let notes2 = resolve_md_path(
            &tree,
            &[
                EditStep::Key("sections"),
                EditStep::Key("notes-1"),
                EditStep::Key("body"),
            ],
        )
        .unwrap();
        apply_md_set(
            &mut tree,
            notes2,
            ValueSpec::String(String::from("Updated second.")),
        )
        .unwrap();

        let l0_href = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(0),
                EditStep::Key("href"),
            ],
        )
        .unwrap();
        apply_md_set(
            &mut tree,
            l0_href,
            ValueSpec::String(String::from("https://example.com/my page")),
        )
        .unwrap();
        let l0 = resolve_md_path(&tree, &[EditStep::Key("links"), EditStep::Index(0)]).unwrap();
        apply_md_set_fact(
            &mut tree,
            l0,
            FactEdit::XmlAttr {
                name: String::from("title"),
                value: String::from("My Page"),
            },
        )
        .unwrap();
        let l1_href = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(1),
                EditStep::Key("href"),
            ],
        )
        .unwrap();
        apply_md_set(
            &mut tree,
            l1_href,
            ValueSpec::String(String::from("https://auto.new")),
        )
        .unwrap();

        let lang = resolve_md_path(
            &tree,
            &[
                EditStep::Key("sections"),
                EditStep::Key("notes-1"),
                EditStep::Key("pre"),
            ],
        );
        assert!(lang.is_err());

        let out = String::from_utf8(tree.render()).unwrap();
        assert!(out.starts_with("Renamed\r\n=====\r\n\r\n"), "{out:?}");
        assert!(
            out.contains("[a](<https://example.com/my page> \"My Page\")"),
            "{out:?}"
        );
        assert!(out.contains("<https://auto.new>"), "{out:?}");
        assert!(
            out.contains("## Notes\r\n\r\nUpdated second.\r\n"),
            "{out:?}"
        );

        let l0_again =
            resolve_md_path(&tree, &[EditStep::Key("links"), EditStep::Index(0)]).unwrap();
        apply_md_delete_fact(
            &mut tree,
            l0_again,
            FactSelector::XmlAttr(String::from("title")),
        )
        .unwrap();
        let out2 = String::from_utf8(tree.render()).unwrap();
        assert!(
            out2.contains("[a](<https://example.com/my page>)"),
            "{out2:?}"
        );

        let code_md = "# Code\n\n```js\nconst x = 1;\n```\n\nFooter.\n";
        let mut ctree = parse_tree(code_md);
        let clang = resolve_md_path(
            &ctree,
            &[
                EditStep::Key("section"),
                EditStep::Key("pre"),
                EditStep::Key("lang"),
            ],
        )
        .unwrap();
        apply_md_set(&mut ctree, clang, ValueSpec::String(String::from("ts"))).unwrap();
        let cbody = resolve_md_path(
            &ctree,
            &[
                EditStep::Key("section"),
                EditStep::Key("pre"),
                EditStep::Key("body"),
            ],
        )
        .unwrap();
        apply_md_set(
            &mut ctree,
            cbody,
            ValueSpec::String(String::from("const x: number = 2;")),
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(ctree.render()).unwrap(),
            "# Code\n\n```ts\nconst x: number = 2;\n```\n\nFooter.\n"
        );
    }

    #[test]
    fn links_inside_nested_list_code_blocks_are_not_misparsed_as_links() {
        let md = concat!(
            "- item with [real](https://real.example)\n",
            "  ```rust\n",
            "  [fake_fenced](https://fake.example)\n",
            "  <https://fake-auto.example>\n",
            "  ```\n",
            "- second item\n\n",
            "      [fake_indented](https://indented.example)\n",
            "      <https://indented-auto.example>\n",
        );
        let mut tree = parse_tree(md);
        assert_eq!(tree.render(), md.as_bytes());
        // Only the 1 real link should be resolved under `links`.
        let l0 = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(0),
                EditStep::Key("href"),
            ],
        )
        .expect("real link");
        assert!(
            resolve_md_path(&tree, &[EditStep::Key("links"), EditStep::Index(1)]).is_err(),
            "links inside fenced/indented code blocks in list items must not be SK_LINK"
        );
        apply_md_set(
            &mut tree,
            l0,
            ValueSpec::String(String::from("https://updated.example")),
        )
        .unwrap();
        let out = String::from_utf8(tree.render()).unwrap();
        assert!(out.contains("[real](https://updated.example)"), "{out}");
        assert!(out.contains("[fake_fenced](https://fake.example)"), "{out}");
        assert!(
            out.contains("[fake_indented](https://indented.example)"),
            "{out}"
        );
    }

    #[test]
    fn same_line_nested_task_list_toggle_and_roundtrip() {
        let md = "- - [ ] Task\n- - [x] Done\n";
        let mut tree = parse_tree(md);
        assert_eq!(tree.render(), md.as_bytes());

        let t0 = resolve_md_path(&tree, &[EditStep::Key("tasks"), EditStep::Index(0)]).unwrap();
        let t1 = resolve_md_path(&tree, &[EditStep::Key("tasks"), EditStep::Index(1)]).unwrap();
        apply_md_set(&mut tree, t0, ValueSpec::Bool(true)).unwrap();
        apply_md_set(&mut tree, t1, ValueSpec::Bool(false)).unwrap();
        assert_eq!(
            String::from_utf8(tree.render()).unwrap(),
            "- - [x] Task\n- - [ ] Done\n"
        );
    }

    #[test]
    fn empty_atx_heading_prepends_space_on_set() {
        let md = "#\n\nBody.\n";
        let mut tree = parse_tree(md);
        assert_eq!(tree.render(), md.as_bytes());

        let h = resolve_md_path(
            &tree,
            &[
                EditStep::Key("sections"),
                EditStep::Index(0),
                EditStep::Key("heading"),
            ],
        )
        .unwrap();
        apply_md_set(&mut tree, h, ValueSpec::String(String::from("Hello"))).unwrap();
        assert_eq!(
            String::from_utf8(tree.render()).unwrap(),
            "# Hello\n\nBody.\n"
        );

        // Subsequent update remains `# World\n` without doubling spaces.
        apply_md_set(&mut tree, h, ValueSpec::String(String::from("World"))).unwrap();
        assert_eq!(
            String::from_utf8(tree.render()).unwrap(),
            "# World\n\nBody.\n"
        );
    }

    #[test]
    fn link_href_validation_and_trailing_backslash_escaping() {
        let md =
            "See [a](https://a.example) and [b](<https://b.example>) and <https://c.example>.\n";
        let mut tree = parse_tree(md);

        let a_href = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(0),
                EditStep::Key("href"),
            ],
        )
        .unwrap();
        let b_href = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(1),
                EditStep::Key("href"),
            ],
        )
        .unwrap();
        let c_href = resolve_md_path(
            &tree,
            &[
                EditStep::Key("links"),
                EditStep::Index(2),
                EditStep::Key("href"),
            ],
        )
        .unwrap();

        // Reject CR/LF in inline and angle-bracketed links.
        assert_eq!(
            apply_md_set(
                &mut tree,
                a_href,
                ValueSpec::String(String::from("https://a.example\nbad")),
            ),
            Err(EditError::UnspellableValue)
        );
        assert_eq!(
            apply_md_set(
                &mut tree,
                b_href,
                ValueSpec::String(String::from("https://b.example\rbad")),
            ),
            Err(EditError::UnspellableValue)
        );
        // Reject whitespace/controls/empty in autolinks.
        assert_eq!(
            apply_md_set(
                &mut tree,
                c_href,
                ValueSpec::String(String::from("https://c.example/has space")),
            ),
            Err(EditError::UnspellableValue)
        );
        assert_eq!(
            apply_md_set(
                &mut tree,
                c_href,
                ValueSpec::String(String::from("https://c.example/\x01")),
            ),
            Err(EditError::UnspellableValue)
        );
        assert_eq!(
            apply_md_set(&mut tree, c_href, ValueSpec::String(String::new())),
            Err(EditError::UnspellableValue)
        );

        // Trailing backslash before `>` is escaped cleanly (and wraps bare link in `<...>`).
        apply_md_set(
            &mut tree,
            a_href,
            ValueSpec::String(String::from("https://a.example/dir\\")),
        )
        .unwrap();
        apply_md_set(
            &mut tree,
            b_href,
            ValueSpec::String(String::from("https://b.example/dir\\")),
        )
        .unwrap();
        let out = String::from_utf8(tree.render()).unwrap();
        assert_eq!(
            out,
            "See [a](<https://a.example/dir\\\\>) and [b](<https://b.example/dir\\\\>) and <https://c.example>.\n"
        );
    }

    #[test]
    fn set_list_item_text_preserves_nested_sublist() {
        let md = concat!(
            "- [ ] Parent item\n",
            "  - Child one\n",
            "  - Child two\n",
            "- Second top\n",
        );
        let mut tree = parse_tree(md);
        let txt = resolve_md_path(
            &tree,
            &[
                EditStep::Key("tasks"),
                EditStep::Index(0),
                EditStep::Key("text"),
            ],
        )
        .unwrap();
        apply_md_set(
            &mut tree,
            txt,
            ValueSpec::String(String::from("Updated parent")),
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(tree.render()).unwrap(),
            concat!(
                "- [ ] Updated parent\n",
                "  - Child one\n",
                "  - Child two\n",
                "- Second top\n",
            )
        );
    }

    #[test]
    fn frontmatter_lang_mutation_updates_delimiters_and_rejects_invalid() {
        let md = "---\ntitle: Hi\n---\n\n# Body\n";
        let mut tree = parse_tree(md);
        let lang = resolve_md_path(
            &tree,
            &[EditStep::Key("frontmatter"), EditStep::Attr("lang")],
        )
        .unwrap();
        assert_eq!(
            apply_md_set(&mut tree, lang, ValueSpec::String(String::from("xml"))),
            Err(EditError::UnspellableValue)
        );
        apply_md_set(&mut tree, lang, ValueSpec::String(String::from("toml"))).unwrap();
        assert_eq!(
            String::from_utf8(tree.render()).unwrap(),
            "+++\ntitle: Hi\n+++\n\n# Body\n"
        );
        assert_eq!(frontmatter_info(&tree).unwrap().lang, "toml");
    }

    #[test]
    fn adversarial_100kib_inline_link_scans_run_in_linear_time() {
        let n = 100 * 1024;
        let cases = [
            "[".repeat(n),
            format!("{}{}", "[".repeat(n / 2), "]".repeat(n / 2)),
            format!("{}[ok](https://ok.example)", "[".repeat(n)),
            "<".repeat(n),
            "<a".repeat(n / 2),
            "` ".repeat(n / 2),
            "[a](".repeat(n / 4),
            "[a](u \"".repeat(n / 7),
        ];
        for (idx, input) in cases.iter().enumerate() {
            let tree = parse_tree(input);
            assert_eq!(
                tree.render(),
                input.as_bytes(),
                "roundtrip mismatch on adversarial case {idx}"
            );
        }
        // Verify the trailing valid link in `[[[...[ok](https://ok.example)` was still found!
        let nested_with_valid = format!("{}[ok](https://ok.example)\n", "[".repeat(n));
        let tree = parse_tree(&nested_with_valid);
        assert!(
            resolve_md_path(&tree, &[EditStep::Key("links"), EditStep::Index(0)]).is_ok(),
            "valid trailing link after 100 KiB unmatched `[` must still be indexed"
        );
    }

    #[test]
    fn provenance_does_not_steal_later_cst_nodes_across_blockquote_loose_list_or_reflink() {
        use crate::model::NodeKind as NK;
        use crate::model::cst::editor::TapeProvenance;

        // 1. Heading inside blockquote must NOT steal the real top-level SK_HEADING.
        let md_bq = "> # Quoted\n\n# Real\n";
        let tree_bq = parse_tree(md_bq);
        let (tape_bq, _, prov_bq) = parse::project_markdown_tape(&tree_bq).unwrap();
        let mut h1_mapped = Vec::new();
        for (i, n) in tape_bq.nodes().iter().enumerate() {
            if n.kind() == Some(NK::Element)
                && tape_bq
                    .nodes()
                    .get(i + 1)
                    .and_then(|&t| tape_bq.raw_bytes(t))
                    == Some(b"h1")
                && let TapeProvenance::Direct(cid) = prov_bq[i]
                && let Some(nid) = cid.as_node()
            {
                h1_mapped.push((tree_bq.kind_of(nid), node_text_string(&tree_bq, nid)));
            }
        }
        assert_eq!(h1_mapped.len(), 2);
        assert_ne!(
            h1_mapped[0].0,
            Some(SK_HEADING),
            "blockquote heading must not steal real SK_HEADING"
        );
        assert_eq!(h1_mapped[1].0, Some(SK_HEADING));
        assert!(h1_mapped[1].1.contains("Real"));

        // 2. `<p>` inside loose list items must NOT steal a later top-level SK_PARAGRAPH.
        let md_list = "- one\n\n- two\n\nAfter list.\n";
        let tree_list = parse_tree(md_list);
        let (tape_list, _, prov_list) = parse::project_markdown_tape(&tree_list).unwrap();
        let mut p_mapped = Vec::new();
        for (i, n) in tape_list.nodes().iter().enumerate() {
            if n.kind() == Some(NK::Element)
                && tape_list
                    .nodes()
                    .get(i + 1)
                    .and_then(|&t| tape_list.raw_bytes(t))
                    == Some(b"p")
                && let TapeProvenance::Direct(cid) = prov_list[i]
                && let Some(nid) = cid.as_node()
            {
                p_mapped.push((tree_list.kind_of(nid), node_text_string(&tree_list, nid)));
            }
        }
        assert_eq!(p_mapped.len(), 3);
        assert_eq!(p_mapped[0].0, Some(SK_LIST_ITEM));
        assert_eq!(p_mapped[1].0, Some(SK_LIST_ITEM));
        assert_eq!(p_mapped[2].0, Some(SK_PARAGRAPH));
        assert!(p_mapped[2].1.contains("After list."));

        // 3. Reference link before inline link must NOT steal the inline SK_LINK.
        let md_ref = "See [r][ref] and [i](https://i.test).\n\n[ref]: https://r.test\n";
        let tree_ref = parse_tree(md_ref);
        let (tape_ref, _, prov_ref) = parse::project_markdown_tape(&tree_ref).unwrap();
        let mut a_mapped = Vec::new();
        for (i, n) in tape_ref.nodes().iter().enumerate() {
            if n.kind() == Some(NK::Element)
                && tape_ref
                    .nodes()
                    .get(i + 1)
                    .and_then(|&t| tape_ref.raw_bytes(t))
                    == Some(b"a")
                && let TapeProvenance::Direct(cid) = prov_ref[i]
                && let Some(nid) = cid.as_node()
            {
                a_mapped.push((tree_ref.kind_of(nid), node_text_string(&tree_ref, nid)));
            }
        }
        assert_eq!(a_mapped.len(), 2);
        assert_ne!(
            a_mapped[0].0,
            Some(SK_LINK),
            "ref-link must not steal inline SK_LINK"
        );
        assert_eq!(a_mapped[1].0, Some(SK_LINK));
        assert!(a_mapped[1].1.contains("https://i.test"));
    }

    #[test]
    fn code_lang_code_body_and_link_text_breakout_guards() {
        // 1. Backtick in SK_CODE_LANG rejected on backtick fences, allowed on tilde fences.
        let mut bt = parse_tree("```rust\nlet x = 1;\n```\n");
        let lang_bt = resolve_md_path(&bt, &[EditStep::Key("pre"), EditStep::Key("lang")]).unwrap();
        assert_eq!(
            apply_md_set(&mut bt, lang_bt, ValueSpec::String(String::from("rs`bad"))),
            Err(EditError::UnspellableValue)
        );
        let mut tilde = parse_tree("~~~rust\nlet x = 1;\n~~~\n");
        let lang_t =
            resolve_md_path(&tilde, &[EditStep::Key("pre"), EditStep::Key("lang")]).unwrap();
        apply_md_set(&mut tilde, lang_t, ValueSpec::String(String::from("rs`ok"))).unwrap();
        assert!(
            String::from_utf8(tilde.render())
                .unwrap()
                .starts_with("~~~rs`ok\n")
        );

        // 2. SK_CODE_BODY on fenced block widens fences when body contains closing fence run.
        let body_bt = resolve_md_path(&bt, &[EditStep::Key("pre"), EditStep::Key("body")]).unwrap();
        apply_md_set(
            &mut bt,
            body_bt,
            ValueSpec::String(String::from("before\n```\nafter")),
        )
        .unwrap();
        let rendered_bt = String::from_utf8(bt.render()).unwrap();
        assert!(rendered_bt.starts_with("````rust\n"), "{rendered_bt}");
        assert!(rendered_bt.ends_with("\n````\n"), "{rendered_bt}");

        // 3. SK_CODE_BODY on indented code block indents every line by 4 spaces.
        let mut ind = parse_tree("    old()\n");
        let body_ind =
            resolve_md_path(&ind, &[EditStep::Key("pre"), EditStep::Key("body")]).unwrap();
        apply_md_set(
            &mut ind,
            body_ind,
            ValueSpec::String(String::from("line1\nline2")),
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(ind.render()).unwrap(),
            "    line1\n    line2\n"
        );

        // 4. SK_LINK_TEXT escapes `\`, `[`, `]`, trailing `\` and rejects `\n\n`.
        let mut lnk = parse_tree("[old](https://example.com)\n");
        let txt_tgt = resolve_md_path(
            &lnk,
            &[
                EditStep::Key("links"),
                EditStep::Index(0),
                EditStep::Key("text"),
            ],
        )
        .unwrap();
        assert_eq!(
            apply_md_set(&mut lnk, txt_tgt, ValueSpec::String(String::from("a\n\nb")),),
            Err(EditError::UnspellableValue)
        );
        apply_md_set(
            &mut lnk,
            txt_tgt,
            ValueSpec::String(String::from(r"a[b]c\]d\")),
        )
        .unwrap();
        let out_lnk = String::from_utf8(lnk.render()).unwrap();
        assert_eq!(
            out_lnk,
            r"[a\[b\]c\\\]d\\](https://example.com)".to_owned() + "\n"
        );
        // Verify re-parsing preserves a single valid link whose text matches the literal string.
        let (reparsed, _) = super::super::parse_markdown(out_lnk.as_bytes()).unwrap();
        let mut saw_a = 0usize;
        for (i, n) in reparsed.nodes().iter().enumerate() {
            if n.kind() == Some(crate::model::NodeKind::Element)
                && reparsed
                    .nodes()
                    .get(i + 1)
                    .and_then(|&t| reparsed.raw_bytes(t))
                    == Some(b"a")
            {
                saw_a += 1;
            }
        }
        assert_eq!(saw_a, 1);
    }
}
